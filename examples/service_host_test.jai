/*
The host supplies observations the service cannot derive itself.
A mistake in project binding, disk confirmation, or callback ordering can therefore break a correct coordinator when the interface is exercised from outside.

This suite drives the harness host with the default service and native workers.
It verifies how disk and overlay events enter the service and how completions are dispatched, without using test hooks to bypass the integration boundary.
*/

// Phase-4 harness host tests: project root and epoch binding, disk and overlay events, host confirmations and serial completion dispatch.
// Uses the default service import and native workers, with no test hooks.
// Run from this directory: jai service_host_test.jai -x64 -quiet && ./service_host_test.exe
#import "Basic";
#import "File";
#import "File_Utilities";

Service :: #import "Jai_Parser/service";

// Targets host opening allocations to observe rollback before a usable session exists.
Host_Open_Probe :: struct {
	allocator:		Allocator;
	reject_size:	s64;
	reject_at:		s64;
	attempts:		s64;
	rejected:		bool;
	live:			s64;
}

FOREVER :: 0xFFFF_FFFF_FFFF_FFFF;

// Records host dispatch observations so tests can compare ordering and rejected delivery behavior.
Dispatch_Log :: struct {
	host:				*Service.Harness_Host;
	delivered:			s64;
	nested_returned:	s64;
}

main :: () {
	root := tprint("%.build/host_test", #filepath);
	if file_exists(root) {
		delete_directory(root);
	}

	make_directory_if_it_does_not_exist(root, recursive = true);

	test_open(root);
	test_open_backing_failures(root);
	test_batch_capture_failure(root);
	test_host_event_allocation_sweep(root);
	test_batch_backing_failures(root);
	test_host_retained_backing_failures(root);
	test_disk_and_overlay(root);
	test_absence_and_unavailability(root);
	test_dispatch(root);
	print("Service host \e[92mPASS\e[0m.\n");
}

probe_host_open :: (mode: Allocator_Mode, size: s64, old_size: s64, memory: *void, data: *void) -> *void {
	probe := data.(*Host_Open_Probe);
	if mode == .ALLOCATE {
		probe.attempts += 1;
		if !probe.rejected && (size == probe.reject_size || probe.attempts == probe.reject_at) {
			probe.rejected = true;
			return null;
		}
	}


	result := probe.allocator.proc(mode, size, old_size, memory, probe.allocator.data);
	if (mode == .ALLOCATE || mode == .RESIZE && !memory) && result {
		probe.live += 1;
	} else if (mode == .FREE || mode == .RESIZE && !size) && memory {
		probe.live -= 1;
	}

	return result;
}

test_open_backing_failures :: (root: string) {
	project := tprint("%/allocation_failures", root);
	make_directory_if_it_does_not_exist(project, recursive = true);
	epoch_path := tprint("%/%", project, Service.EPOCH_FILE_NAME);
	authority := tprint("%1%2", Service.HARNESS_AUTHORITY_PREFIX, project);
	epoch_bytes: [8]u8;
	workspace := Service.make_key("workspace", xx Service.HARNESS_AUTHORITY_PREFIX, xx project);
	provider := Service.make_key("harness-provider", xx authority);
	host_key := Service.make_key("harness-host", xx authority, epoch_bytes);
	incarnation := Service.make_service_incarnation(xx authority, 0);
	clock := Service.clock_identity(incarnation);
	defer free(workspace.data);
	defer free(provider.data);
	defer free(host_key.data);
	defer free(incarnation.namespace.data);
	defer free(clock.data);

	ceilings, minima := limits();
	#if OS == .WINDOWS {
		LAST_EPOCH_ALLOCATION :: 11;
	} else {
		LAST_EPOCH_ALLOCATION :: 12;
	}

	for reject_at: 2..LAST_EPOCH_ALLOCATION {
		if reject_at != 2 && reject_at < 6 {
			continue;
		}

		probe := Host_Open_Probe.{allocator = context.allocator, reject_at = reject_at};
		{
			push_allocator(probe_host_open, *probe);
			failure, host, error := Service.open_harness_host(project, ceilings, minima, persistence = false);
			assert(failure == .SESSION_REJECTED && !host, "allocation % returned %", reject_at, failure);
			assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
		}

		assert(probe.rejected && probe.attempts == reject_at && !probe.live);
		assert(!file_exists(epoch_path));
	}

	requests := s64.[
		project.count,
		authority.count,
		workspace.count,
		provider.count,
		host_key.count,
		size_of(Service.Harness_Host),
		size_of(Service.Service),
		incarnation.namespace.count,
		clock.count,
	];
	for reject_size: requests {
		probe := Host_Open_Probe.{allocator = context.allocator, reject_size = reject_size};
		{
			push_allocator(probe_host_open, *probe);
			failure, host, error := Service.open_harness_host(project, ceilings, minima, persistence = false);
			assert(failure == .SESSION_REJECTED && !host, "request % returned %", reject_size, failure);
			assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
		}

		assert(probe.rejected && !probe.live, "request % retained % allocations", reject_size, probe.live);
		assert(file_exists(epoch_path) == (it_index >= 4));
	}

	host := open(project);
	assert(host.epoch == 6 && Service.close_harness_host(host));
	print("Host and service startup allocation failure/cleanup/retry \e[92mPASS\e[0m\n");
}

test_batch_capture_failure :: (root: string) {
	host := open(root);
	defer assert(Service.close_harness_host(host));

	probe := Host_Open_Probe.{allocator = context.allocator, reject_size = host.session_identity.count};
	token := host.revisions.next;
	{
		push_allocator(probe_host_open, *probe);
		batch := Service.begin_batch(host);
		assert(!Service.set_overlay(*batch, "retry.jai", "value :: 1;"));
		ok, accepted, error := Service.submit_batch(*batch);
		assert(!ok && !accepted.ticket.owner_token && !accepted.frontier.count);
		assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
	}

	assert(probe.rejected && !probe.live && host.revisions.next == token);
	retry := Service.begin_batch(host);
	assert(Service.set_overlay(*retry, "retry.jai", "value :: 1;"));
}

test_host_event_allocation_sweep :: (root: string) {
	host := open(root);
	defer assert(Service.close_harness_host(host));

	valid_before := context.temporary_storage.high_water_mark;
	assert(Service.valid_relative("nested/sub/file.jai"));
	assert(!Service.valid_relative("nested/") && !Service.valid_relative("nested//file.jai"));
	assert(context.temporary_storage.high_water_mark == valid_before);
	captured := Service.begin_batch(host);
	defer Service.free_description(*captured.description);

	for reject_at: 1..64 {
		batch := captured;
		probe := Host_Open_Probe.{allocator = context.allocator, reject_at = reject_at};
		{
			push_allocator(probe_host_open, *probe);
			ok := Service.set_overlay(*batch, "nested/swept.jai", "value :: 1;");
			if probe.rejected {
				assert(!ok && !batch.events.data && !batch.contexts.data && !probe.live);
				continue;
			}


			assert(ok && probe.attempts == reject_at - 1 && probe.attempts == 13);
			assert(batch.events.count == 1 && batch.contexts.count == 1);
			event := batch.events[0];
			free(event.document.data);
			free(event.resulting_provider_revision.data);
			free(event.binding.absolute_path.code_units.data);
			free(event.binding);
			free(batch.contexts[0].identity.data);
			free(batch.contexts[0].descriptor.data);
			array_free(batch.events);
			array_free(batch.contexts);
			assert(!probe.live);
			print("Host event allocation sweep (% rejection positions) \e[92mPASS\e[0m\n", probe.attempts);
			allocation_count := probe.attempts;
			probe = {allocator = probe.allocator, reject_at = allocation_count + 2};
			batch = captured;
			assert(!Service.observe_disk(*batch, "nested/swept.jai"));
			assert(probe.rejected && probe.attempts == allocation_count + 2);
			assert(!batch.events.count && !batch.contexts.count);
			array_free(batch.events);
			array_free(batch.contexts);
			assert(!probe.live);
			return;
		}
	}

	assert(false, "Host event allocation sweep did not reach success.");
}

test_batch_backing_failures :: (root: string) {
	RELATIVE :: "fault_target.jai";

	host := open(root);
	defer {
		assert(Service.close_harness_host(host));
	}

	document := Service.harness_document(host, RELATIVE,, temp);
	token: [8]u8;
	revision := Service.provider_revision_id(host.provider_namespace, host.session_identity, document, token,, temp);
	descriptor_size, identity_size, binding_path_size: s64;
	{
		push_allocator(temp);
		sample := Service.begin_batch(host);
		assert(Service.set_overlay(*sample, RELATIVE, "target :: 0;"));
		descriptor_size = sample.contexts[0].descriptor.count;
		identity_size = sample.contexts[0].identity.count;
		binding_path_size = sample.events[0].binding.absolute_path.code_units.count;
	}

	requests := s64.[
		document.count,
		revision.count,
		4 * size_of(Service.Document_Event),
		4 * size_of(Service.Context_Registration),
		8 * size_of(Service.Document_Event),
		8 * size_of(Service.Context_Registration),
		descriptor_size,
		identity_size,
		binding_path_size,
		size_of(Service.Document_Binding),
	];
	for reject_size: requests {
		batch := Service.begin_batch(host);
		if it_index >= 4 {
			for 0..3 {
				assert(Service.set_overlay(*batch, tprint("prefix_%.jai", it), "prefix :: 0;"));
			}
		}

		defer {
			for batch.events {
				free(it.document.data);
				free(it.resulting_provider_revision.data);
				if it.binding {
					free(it.binding.absolute_path.code_units.data);
					free(it.binding);
				}
			}
			for batch.contexts {
				free(it.identity.data);
				free(it.descriptor.data);
			}
			array_free(batch.events);
			array_free(batch.contexts);
		}

		events := batch.events;
		contexts := batch.contexts;
		probe := Host_Open_Probe.{allocator = context.allocator, reject_size = reject_size};
		{
			push_allocator(probe_host_open, *probe);
			batch.events.allocator = context.allocator;
			batch.contexts.allocator = context.allocator;
			assert(!Service.set_overlay(*batch, RELATIVE, "target :: 0;"), "request % was not rejected", reject_size);
			batch.events.allocator = events.allocator;
			batch.contexts.allocator = contexts.allocator;
		}

		assert(probe.rejected && !probe.live, "request % retained % allocations", reject_size, probe.live);
		assert(batch.events.count == events.count && batch.events.data == events.data);
		assert(batch.contexts.count == contexts.count && batch.contexts.data == contexts.data);
		assert(Service.set_overlay(*batch, RELATIVE, "target :: 0;"));
		assert(batch.events.count == events.count + 1 && batch.contexts.count == contexts.count + 1);
		assert(Service.bytes_equal(batch.events[events.count].document, document));
		assert(Service.bytes_equal(batch.events[events.count].source_context, batch.contexts[contexts.count].identity));
	}

	print("Host batch keys, context descriptor and list growth allocation failure/cleanup/retry \e[92mPASS\e[0m\n");
}

test_host_retained_backing_failures :: (root: string) {
	RELATIVE :: "retained_fault.jai";
	BODY :: "retained_fault :: 123456789;";

	host := open(root);
	defer {
		assert(Service.close_harness_host(host));
	}

	assert(write_entire_file(tprint("%/%", root, RELATIVE), BODY));

	batch: Service.Host_Batch;
	{
		push_allocator(temp);
		batch = Service.begin_batch(host);
		assert(Service.set_overlay(*batch, "prefix.jai", "prefix :: 0;"));
	}

	batch.events.allocator = temp;
	batch.contexts.allocator = temp;
	revision := Service.source_revision_of(xx BODY,, temp);
	encoded: [8]u8;
	confirmation_key := Service.make_key("harness-confirmation", host.host_authority, encoded,, temp);
	path_count := root.count + 1 + RELATIVE.count;
	native_bytes := (path_count + 1) * (ifx OS == .WINDOWS then 2 else 1);
	for reject_size: s64.[encoded.count, native_bytes, BODY.count, revision.count, confirmation_key.count] {
		probe := Host_Open_Probe.{allocator = context.allocator, reject_size = reject_size};
		{
			push_allocator(probe_host_open, *probe);
			ok := ifx reject_size == confirmation_key.count
				then Service.restore_overlay(*batch, RELATIVE, BODY, xx "candidate")
				else Service.observe_disk(*batch, RELATIVE);

			assert(!ok, "request % was not rejected", reject_size);
		}

		assert(probe.rejected && !probe.live, "request % retained % allocations", reject_size, probe.live);
		assert(batch.events.count == 1 && batch.contexts.count == 1);
		assert(batch.events[0].kind == .SET_OVERLAY);
	}

	{
		push_allocator(temp);
		assert(Service.observe_disk(*batch, RELATIVE));
	}

	for reject_size: s64.[4 * size_of([]u8), batch.contexts[0].identity.count] {
		probe := Host_Open_Probe.{allocator = context.allocator, reject_size = reject_size};
		{
			push_allocator(probe_host_open, *probe);
			ok, accepted, error := Service.submit_batch(*batch);
			assert(!ok && !accepted.ticket.generation);
			assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
		}

		assert(probe.rejected && !probe.live && !host.registered.count && !host.registered.data);
		ok, description := Service.describe_session(host.service, host.session,, temp);
		assert(ok && Service.bytes_equal(description.accepted_frontier, batch.description.accepted_frontier));
	}

	ticket := submit(*batch);
	world := world_of(host, ticket);
	assert(host.registered.count == 2 && snapshot_text(host, world, RELATIVE) == BODY);
	disk_only := Service.begin_batch(host);
	lookup_key := Service.harness_document(host, RELATIVE,, temp);
	lookup_probe := Host_Open_Probe.{allocator = context.allocator, reject_size = lookup_key.count};
	{
		push_allocator(probe_host_open, *lookup_probe);
		assert(!Service.edit_overlay(*disk_only, RELATIVE, []));
	}
	assert(!lookup_probe.rejected && !lookup_probe.live && !disk_only.events.count);
	assert(Service.release(host.service, world) && Service.release(host.service, ticket));
	print("Host registry, binding and observation backing failure/cleanup/retry \e[92mPASS\e[0m\n");
}

limits :: () -> Service.Limits, Service.Limits {
	ceilings: Service.Limits;
	for * ceilings.values {
		it.* = 1 << 20;
	}
	ceilings.values[Service.Limit_Name.OWNED_BYTES] = 64 << 20;

	minima: Service.Limits;
	minima.values[Service.Limit_Name.LIVE_HANDLES] = 2;
	minima.values[Service.Limit_Name.IN_FLIGHT_OPERATIONS] = 1;
	return ceilings, minima;
}

open :: (root: string) -> *Service.Harness_Host {
	ceilings, minima := limits();
	failure, host, error := Service.open_harness_host(root, ceilings, minima, persistence = false);
	assert(failure == .NONE, "\e[91mHost failed to open: % %.\e[0m", failure, error);
	return host;
}

// Waits for the ticket's milestone through the public condition-variable wait.
await :: (host: *Service.Harness_Host, ticket: Service.Handle(.TICKET)) -> Service.Observation {
	ok, waited := Service.wait(host.service, ticket, {clock_identity = host.service.clock_identity, nanoseconds = FOREVER});
	assert(ok && !waited.timed_out);
	return waited.observation;
}

submit :: (batch: *Service.Host_Batch) -> Service.Handle(.TICKET) {
	ok, accepted, error := Service.submit_batch(batch);
	assert(ok, "\e[91mSubmit failed: %.\e[0m", error);
	return accepted.ticket;
}

world_of :: (host: *Service.Harness_Host, ticket: Service.Handle(.TICKET)) -> Service.Handle(.WORLD) {
	observation := await(host, ticket);
	assert(observation.update.kind == .PUBLISHED, "\e[91mUpdate ended %.\e[0m", observation.update.kind);
	ok, acquisition := Service.acquire_world(host.service, {kind = .PUBLISHED_UPDATE, update = {ticket = ticket}});
	assert(ok && acquisition.kind == .ACQUIRED);
	return acquisition.world;
}

snapshot_text :: (host: *Service.Harness_Host, world: Service.Handle(.WORLD), relative: string) -> string {
	ok, start := Service.query(host.service, {version = Service.INTERFACE_VERSION, world = world, document = Service.harness_document(host, relative), kind = .SYNTAX_SNAPSHOT});
	assert(ok && start.kind == .AVAILABLE);
	_, description := Service.read_result(host.service, start.result);
	text := copy_string(description.snapshot.source,, temp);
	Service.release(host.service, start.result);
	return text;
}

tracked :: (host: *Service.Harness_Host, relative: string) -> Service.Tracked_Document {
	_, description := Service.describe_session(host.service, host.session);
	for description.tracked_document_states {
		if Service.bytes_equal(it.document, Service.harness_document(host, relative)) {
			return it;
		}
	}


	assert(false, "\e[91m% is not tracked.\e[0m", relative);
	return {};
}

test_open :: (root: string) {
	ceilings, minima := limits();
	failure := Service.open_harness_host(tprint("%/missing", root), ceilings, minima);
	assert(failure == .INVALID_ROOT);

	// Each host reserves a fresh epoch in the root, so its incarnation and session identities never repeat.
	first := open(root);
	second := open(root);
	assert(second.epoch == first.epoch + 1 && !Service.bytes_equal(xx first.session_identity, xx second.session_identity));
	assert(file_exists(tprint("%/%", root, Service.EPOCH_FILE_NAME)));

	for string.["", "/a.jai", "../a.jai", "a/../b.jai", "a//b.jai", "./a.jai", "a\\b.jai", "C:a.jai"] {
		assert(!Service.valid_relative(it), "\e[91mRelative path '%' was accepted.\e[0m", it);
	}

	batch := Service.begin_batch(first);
	assert(!Service.set_overlay(*batch, "../escape.jai", "x"), "\e[91mA path outside the root was accepted.\e[0m");
	assert(!Service.set_overlay(*batch, "nested\x00/sentinel.jai", "x"));
	assert(!Service.observe_disk(*batch, "nested\x00/sentinel.jai"));
	#if OS == .WINDOWS {
		for string.["nested./sentinel.jai", "nested/.. /sentinel.jai", "nested/sentinel.jai "] {
			assert(!Service.set_overlay(*batch, it, "x"));
			assert(!Service.observe_disk(*batch, it));
		}
	}
	assert(!batch.events.count);

	for (*Service.Harness_Host).[first, second] {
		closed := Service.close_harness_host(it);
		assert(closed);
	}

	print("Open \e[92mPASS\e[0m\n");
}

// V1/T3/T4 through the host: overlays stay selected over disk changes, saves clear only matching bytes, and reset/restore need confirmations.
test_disk_and_overlay :: (root: string) {
	host := open(root);
	path := tprint("%/a.jai", root);
	write_entire_file(path, "a :: 1;");

	batch := Service.begin_batch(host);
	assert(Service.observe_disk(*batch, "a.jai"));
	ticket_a := submit(*batch);
	world_a := world_of(host, ticket_a);
	assert(snapshot_text(host, world_a, "a.jai") == "a :: 1;");

	batch = Service.begin_batch(host);
	assert(Service.set_overlay(*batch, "a.jai", "b :: 2;"));
	ticket_b := submit(*batch);
	world_b := world_of(host, ticket_b);
	assert(snapshot_text(host, world_b, "a.jai") == "b :: 2;");

	// An external disk change advances the disk branch only; the overlay stays selected and A's world is unchanged.
	write_entire_file(path, "c :: 3;");
	batch = Service.begin_batch(host);
	assert(Service.observe_disk(*batch, "a.jai"));
	ticket_c := submit(*batch);
	world_c := world_of(host, ticket_c);
	state := tracked(host, "a.jai");
	assert(state.selection == .OVERLAY && Service.bytes_equal(state.disk_source_revision, Service.source_revision_of(xx "c :: 3;")));
	assert(snapshot_text(host, world_c, "a.jai") == "b :: 2;" && snapshot_text(host, world_a, "a.jai") == "a :: 1;");

	// The host writes the overlay's bytes and acknowledges the save; the overlay is cleared and disk selected.
	write_entire_file(path, "b :: 2;");
	batch = Service.begin_batch(host);
	assert(Service.ack_save(*batch, "a.jai"));
	ticket_save := submit(*batch);
	await(host, ticket_save);
	assert(tracked(host, "a.jai").selection == .DISK && !tracked(host, "a.jai").has_overlay);

	// A save of different bytes keeps the overlay.
	batch = Service.begin_batch(host);
	assert(Service.set_overlay(*batch, "a.jai", "d :: 4;"));
	ticket_d := submit(*batch);
	batch = Service.begin_batch(host);
	assert(Service.ack_save(*batch, "a.jai"));
	ok, _, error := Service.submit_batch(*batch);
	assert(!ok && error.code == .INVALID_ARGUMENT, "\e[91mA save of different bytes was accepted.\e[0m");
	assert(tracked(host, "a.jai").selection == .OVERLAY);

	// T4: reset selects the current disk bytes; restoring the discarded overlay is a separate confirmed event.
	batch = Service.begin_batch(host);
	assert(Service.reset_overlay(*batch, "a.jai"));
	ticket_reset := submit(*batch);
	world_reset := world_of(host, ticket_reset);
	assert(snapshot_text(host, world_reset, "a.jai") == "b :: 2;" && tracked(host, "a.jai").selection == .DISK);

	batch = Service.begin_batch(host);
	assert(Service.restore_overlay(*batch, "a.jai", "d :: 4;", xx "candidate-1"));
	ticket_restore := submit(*batch);
	world_restore := world_of(host, ticket_restore);
	assert(snapshot_text(host, world_restore, "a.jai") == "d :: 4;" && tracked(host, "a.jai").selection == .RESTORED_OVERLAY);

	for Service.Handle(.WORLD).[world_a, world_b, world_c, world_reset, world_restore] {
		Service.release(host.service, it);
	}

	for Service.Handle(.TICKET).[ticket_a, ticket_b, ticket_c, ticket_save, ticket_d, ticket_reset, ticket_restore] {
		Service.release(host.service, it);
	}

	closed := Service.close_harness_host(host);
	assert(closed);
	print("Disk and overlay \e[92mPASS\e[0m\n");
}

// A deleted file is confirmed absence with no syntax; an unreadable path is not absence and produces no event.
test_absence_and_unavailability :: (root: string) {
	EXHAUSTED :: 0xFFFF_FFFF_FFFF_FFFF;

	host := open(root);
	path := tprint("%/gone.jai", root);
	write_entire_file(path, "x :: 1;");
	batch := Service.begin_batch(host);
	assert(Service.observe_disk(*batch, "gone.jai"));
	ticket := submit(*batch);
	await(host, ticket);

	file_delete(path);
	batch = Service.begin_batch(host);
	assert(Service.observe_disk(*batch, "gone.jai"));
	ticket_absent := submit(*batch);
	world := world_of(host, ticket_absent);
	ok, start := Service.query(host.service, {version = Service.INTERFACE_VERSION, world = world, document = Service.harness_document(host, "gone.jai"), kind = .SYNTAX_SNAPSHOT});
	assert(ok && start.kind == .TERMINAL && start.observation.query.unavailable == .SOURCE_ABSENT);

	make_directory_if_it_does_not_exist(tprint("%/folder.jai", root));
	batch = Service.begin_batch(host);
	assert(!Service.observe_disk(*batch, "folder.jai"), "\e[91mAn unreadable path was reported.\e[0m");
	#if OS == .WINDOWS {
		assert(!Service.observe_disk(*batch, "invalid<name.jai"));
	}

	assert(!batch.events.count && !batch.contexts.count);

	host.confirmations.next = EXHAUSTED;
	assert(!Service.restore_overlay(*batch, "new.jai", "a :: 1;", xx "candidate"));
	assert(!batch.events.count && !batch.contexts.count);

	host.observations.next = EXHAUSTED;
	assert(!Service.observe_disk(*batch, "new.jai"));
	assert(!batch.events.count && !batch.contexts.count);

	host.revisions.next = EXHAUSTED;
	assert(!Service.set_overlay(*batch, "new.jai", "a :: 1;"));
	assert(!batch.events.count && !batch.contexts.count);

	Service.release(host.service, world);
	Service.release(host.service, ticket);
	Service.release(host.service, ticket_absent);
	closed := Service.close_harness_host(host);
	assert(closed);
	print("Absence and unavailability \e[92mPASS\e[0m\n");
}

dispatch_log: Dispatch_Log;

// Re-enters dispatch from inside a handler and fails every second record.
log_completion :: (host: *Service.Harness_Host, record: Service.Completion_Record) -> bool {
	dispatch_log.delivered += 1;
	dispatch_log.nested_returned += Service.dispatch_completions(host, log_completion);
	return dispatch_log.delivered % 2 == 1;
}

test_dispatch :: (root: string) {
	host := open(root);
	waiters: [3]Service.Handle(.WAITER);
	tickets: [3]Service.Handle(.TICKET);
	attached_count: s64;
	for 0..2 {
		write_entire_file(tprint("%/d%.jai", root, it), tprint("d% :: %;", it, it));
		batch := Service.begin_batch(host);
		assert(Service.observe_disk(*batch, tprint("d%.jai", it)));
		tickets[it] = submit(*batch);
		ok, observed := Service.observe_ticket(host.service, tickets[it]);
		assert(ok);
		if observed.terminal {
			assert(observed.observation.update.kind == .PUBLISHED);
			Service.free_observation(*observed.observation);
		} else {
			waiters[attached_count] = observed.waiter;
			attached_count += 1;
		}
	}

	// The last ticket publishes; the two earlier ones were superseded at once when the next batch was accepted.
	await(host, tickets[2]);
	delivered := Service.dispatch_completions(host, log_completion, batch_size = 1);
	assert(delivered == attached_count && dispatch_log.delivered == attached_count && !dispatch_log.nested_returned, "\e[91mDispatch was not serial.\e[0m");
	assert(host.dispatch_failures == attached_count / 2);
	assert(!Service.dispatch_completions(host, log_completion), "\e[91mA delivered record was dispatched again.\e[0m");

	for array_view(waiters, 0, attached_count) {
		Service.release(host.service, it);
	}

	for tickets {
		Service.release(host.service, it);
	}

	closed := Service.close_harness_host(host);
	assert(closed);
	print("Dispatch \e[92mPASS\e[0m\n");
}
