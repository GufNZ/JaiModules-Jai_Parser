# Jai_Parser API Reference

Use the [onboarding guide](ONBOARDING.md) for the reasoning behind the two entry points and for diagrams.
This reference pairs the common calls with their ownership and error rules.
The [contracts](CACHE_CONTRACTS.md) cover state transitions and concurrency in detail.

## Standalone Parser

| Call | Result and lifetime |
| --- | --- |
| [`parse_file`](parser.jai) | Returns a `Parsed_Source` for a whole source buffer.  Keep the source and filename alive.  Inspect parse status and diagnostics before assuming the tree is complete. |
| [`parse_expression`, `parse_declaration`, `parse_block`, `parse_declaration_block`](parser.jai) | Parse a specific grammar fragment rather than a whole file.  Return the same `Parsed_Source` ownership split. |
| [`parse_file_edit`](parser.jai) | Takes the old snapshot, a half-open byte range, and the full replacement buffer.  The Boolean reports whether the edit could be applied, not whether the replacement is syntactically valid.  Keep both buffers alive while their snapshots are in use. |
| [`render_diagnostic_line`](parser.jai) | Pairs a displayed line with carets expanded to the same tab stops.  Use structured diagnostics for decisions rather than matching rendered prose. |
| [`release_parser_tree`](parser.jai) | Releases the node pool and invalidates tree and scope references.  The token and diagnostic arrays are separate allocations. |
| [`release_parser_names`](parser.jai) | Releases interned identifier storage after the tree is gone.  Retain it until any token inspection requiring those names is complete. |

The [materialised token notes](README.md#materialised-parser-tokens) and [edit snapshot lifetime](README.md#edit-snapshot-lifetime) describe the independently retained allocations.
Each example here is a complete Jai program; the [example catalogue](examples/README.md) gives the standard SDK build setup.
The standalone example uses a caller pool so token and diagnostic storage can be released together.

```jai
#import "Basic";
#import "Pool";
Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);

main :: () {
	storage: Pool;
	set_allocators(*storage);
	defer release(*storage);
	previous_allocator := context.allocator;
	context.allocator = {proc = pool_allocator_proc, data = *storage};
	defer context.allocator = previous_allocator;

	parsed := Parser.parse_file("value :: 42;", "example.jai", resolve_identifiers = false);
	defer Parser.release_parser_names(*parsed);
	defer Parser.release_parser_tree(*parsed);
	assert(parsed.root && parsed.status == .COMPLETE);
	assert(!parsed.diagnostics.count);
}
```

## Cache Service Lifecycle

| Stage | Calls and checks |
| --- | --- |
| Open | [`open_harness_host`](service/host.jai) takes a root, limit ceilings and minima, optional requested limits, and persistence settings.  Check `Host_Failure` before using the host.  Pass `persistence = false` for an in-memory example. |
| Submit | [`begin_batch`, `set_overlay`, `observe_disk`, `submit_batch`](service/host.jai) construct and submit source events.  Check both event capture and submission.  An accepted ticket is not a promise that the update will publish. |
| Observe | [`poll`, `wait`, `drain_completions`](service/coordinator.jai) report operation progress.  `wait` takes a deadline for the service clock; a successful call can still time out.  Free owned observations with `free_observation`. |
| Select | [`acquire_world`](service/coordinator.jai) selects a world, for example with `.PUBLISHED_UPDATE` and a ticket.  Check the acquisition kind separately from the call Boolean. |
| Query | [`query`, `read_result`](service/coordinator.jai) request an interface-versioned result for a document and world.  Check the query outcome separately from call success.  Keep the result handle live while using borrowed backing; copy data to keep it longer. |
| Close | [`release`, `request_shutdown`](service/coordinator.jai) manage registrations and shutdown.  Release client handles when done.  [`close_harness_host`](service/host.jai) performs harness shutdown and returns a checked outcome. |

### Choose And Inspect A Result

Use [`describe_session`](service/coordinator.jai) to inspect negotiated capabilities, limits and accepted frontier; release the caller-owned description with [`free_description`](service/ownership.jai).
An accepted frontier is the provider's last committed revision, not necessarily the world currently visible to queries.
When building a batch, keep the input text and edit ranges valid through submission.
The core [`submit_source_batch`](service/coordinator.jai) API checks the expected frontier against the session rather than silently rebasing stale input.

`Query_Start.kind` determines the next step:

| Outcome | Next step |
| --- | --- |
| `.AVAILABLE` | Read the returned result registration, then release it. |
| `.PENDING` | Observe the waiter with `poll` or `wait`; after it completes, call [`acquire_result`](service/coordinator.jai) and require `.ACQUIRED` before reading a result.  Release both registrations when done. |
| `.TERMINAL` | Inspect the observation and release its owned fields.  There is no result registration to read. |

For a deferred query, [`cancel_waiter`](service/coordinator.jai) cancels that participant rather than guaranteeing that shared work will stop.
A timeout is also not cancellation.
For direct completion drains, free each record's observation and the record array; [`dispatch_completions`](service/host.jai) does that for harness handlers.
Free owned output with the allocator used to produce it, normally `context.allocator` or the explicitly configured `context.cache_service_output_allocator`.

The implemented result kinds are `.SYNTAX_SNAPSHOT`, `.SYNTAX_DIAGNOSTICS`, and `.SYNTAX_DECLARATION_INDEX`.
Use [`read_source`, `resolve_node`, `resolve_token`, `resolve_recovery`](service/coordinator.jai) for a half-open source-byte range or an ID in the selected result's projection.
These accessors borrow backing: do not free the returned bytes or records, use them after the last protecting registration is released, or resolve an ID against a different result.
Use [`retain`](service/coordinator.jai) when a second client needs its own registration, and release each registration separately.

### Example: Read Published Syntax

The example opens a non-persistent harness in an existing directory.
The [executable host test](examples/service_host_test.jai) exercises the same lifecycle with additional failure and recovery cases.

```jai
#import "Basic";
#import "File";
#import "File_Utilities";
Service :: #import "Jai_Parser/service";
FOREVER :: 0xFFFF_FFFF_FFFF_FFFF;

main :: () {
	root, absolute := get_absolute_path(".");
	assert(absolute);
	ceilings: Service.Limits;
	for * ceilings.values {
		it.* = 1 << 20;
	}

	ceilings.values[Service.Limit_Name.OWNED_BYTES] = 64 << 20;
	minima: Service.Limits;
	minima.values[Service.Limit_Name.LIVE_HANDLES] = 2;
	minima.values[Service.Limit_Name.IN_FLIGHT_OPERATIONS] = 1;
	failure, host, open_error := Service.open_harness_host(root, ceilings, minima, persistence = false);
	assert(failure == .NONE, "% %", failure, open_error);
	defer assert(Service.close_harness_host(host));

	batch := Service.begin_batch(host);
	assert(Service.set_overlay(*batch, "example.jai", "value :: 42;"));
	submitted, accepted, submit_error := Service.submit_batch(*batch);
	assert(submitted, "%", submit_error);
	defer assert(Service.release(host.service, accepted.ticket));

	wait_ok, waited, wait_error := Service.wait(host.service, accepted.ticket, {
		clock_identity = host.service.clock_identity,
		nanoseconds = FOREVER
	});
	assert(wait_ok && !waited.timed_out, "%", wait_error);
	defer Service.free_observation(*waited.observation);
	assert(waited.observation.update.kind == .PUBLISHED);

	acquired, selection := Service.acquire_world(host.service, {
		kind = .PUBLISHED_UPDATE,
		update = {ticket = accepted.ticket}
	});
	assert(acquired && selection.kind == .ACQUIRED);
	defer assert(Service.release(host.service, selection.world));

	queried, started := Service.query(host.service, {
		version = Service.INTERFACE_VERSION,
		world = selection.world,
		document = Service.harness_document(host, "example.jai"),
		kind = .SYNTAX_SNAPSHOT
	});
	assert(queried && started.kind == .AVAILABLE);
	defer assert(Service.release(host.service, started.result));
	read_ok, result := Service.read_result(host.service, started.result);
	assert(read_ok && result.snapshot.source == "value :: 42;");
}
```

The `defer` statements release the result, world, observation, and ticket before closing the host.
A missing document, superseded update, unavailable capability, or exhausted quota is not a successful syntax snapshot.
In particular, do not use the harness as evidence that semantic queries, evaluator requests, automatic discovery, or persisted AST reload are supported.
See the [initial acceptance scope](CACHE_MIGRATION_PLAN.md) for the tested platform and quota profiles.
