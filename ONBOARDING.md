# Jai_Parser Onboarding

This guide follows one source file from input bytes to a result.
It separates the standalone parser from the cache service so you can adopt only the lifetime and coordination machinery your tool needs.

## Choose Your Entry Point

- Use [`Jai_Parser`](module.jai) for a file, buffer, or controlled incremental edit when your caller can retain the input and dispose of parser allocations.
Start with [`parse_file`](parser.jai) and inspect the status and diagnostics even if a root is present.
- Use [`Jai_Parser/service`](service/module.jai) when edits, queries, and readers can overlap, or when clients need owned, versioned syntax snapshots.
Start with the harness lifecycle in the [API reference](API_REFERENCE.md).
The harness supplies test host behaviour; it is not a production editor or language-server adapter.

## From Bytes To Syntax

```mermaid
flowchart TD
	Bytes[Caller source and filename] --> Lexer[Lexer and materialised tokens]
	Lexer --> Parser[Parser and recovery]
	Parser --> Tree[Tree and diagnostics]
	Tree --> Names[Optional lexical name resolution]
	Tree --> Owned[Service-owned parse]
	Owned --> Snapshot[Tokens, nodes, diagnostics and declaration index]
```

[`lexer.jai`](lexer.jai) assigns token kinds and source locations.
[`parser.jai`](parser.jai) builds syntax, recording inserted tokens and skipped regions rather than silently discarding malformed input.
[`resolution.jai`](resolution.jai) provides resolution helpers; neither a recoverable tree nor lexical name resolution implies compiler semantic analysis.
In the service, [`snapshot.jai`](service/snapshot.jai), [`nodes.jai`](service/nodes.jai), [`diagnostics.jai`](service/diagnostics.jai), and [`index.jai`](service/index.jai) project the owned parse into records.
The [syntax registry](CACHE_SYNTAX_REGISTRY.md) documents how projection fields map back to the underlying syntax.

## Follow An Edit Through The Service

```mermaid
sequenceDiagram
	participant H as Host
	participant P as Provider
	participant C as Coordinator
	participant W as Worker
	H->>C: Submit batch against accepted frontier
	C->>P: Validate and stage source and context changes
	P-->>C: Commit or reject the entire batch
	C-->>H: Accepted frontier and update ticket
	C->>W: Compute for captured world
	W-->>C: Mailbox output
	C->>C: Reconcile output with current head target
	H->>C: Wait, acquire world, query its syntax
	C-->>H: Outcome and handle-backed result when available
```

1. [`host.jai`](service/host.jai) builds a batch of disk or overlay events.
[`provider.jai`](service/provider.jai) stages the entire batch before committing it.
Overlay and disk branches remain distinct, so recording disk changes does not silently replace the overlay selected by the caller.
2. [`context.jai`](service/context.jai), [`canonical.jai`](service/canonical.jai), and [`identity.jai`](service/identity.jai) describe the inputs that make a revision reusable.
A world captures selected sources and retains their backing; later provider edits cannot change that world.
3. [`coordinator.jai`](service/coordinator.jai) separates caller operations and tickets from reusable tasks.
[`worker.jai`](service/worker.jai) computes outside the session gate and returns its output via a mailbox.
The coordinator reconciles delivery against the current target; finishing first does not let a stale task replace the head.
4. A client acquires a world and queries that world rather than reading mutable provider state.
[`ownership.jai`](service/ownership.jai) and the coordinator keep public registrations separate from backing lifetime.
Release observations and handles at their respective boundaries, then shut down.
Retained historical worlds do not become the head again.

To follow the details, read the [provider view and capture contract](CACHE_CONTRACTS.md#provider-view-and-capture-contents) first, then [ownership and publication](CACHE_CONTRACTS.md#ownership-and-publication), [ticket and query outcomes](CACHE_CONTRACTS.md#update-tickets-and-query-outcomes), and [shutdown with retained results](CACHE_CONTRACTS.md#service-shutdown-and-retained-results).
The [architecture notes](CACHE_ARCHITECTURE.md) explain the design trade-offs and distinguish current implementation from intended extensions.
The [trace tests](examples/service_traces_test.jai) show multi-edit histories, stale work, and shutdown together.

## Understand The Optional Store

```mermaid
flowchart LR
	Host[Host placement confirmation] --> Policy[Store policy and admission]
	Policy --> Lane[Store lane publication]
	Lane --> Wire[Canonical framed records]
	Wire --> Windows[Verified Windows store placement]
	Windows --> Recovery[Inspect and select recovery offer]
	Recovery --> Source[Reparse recovered source when applicable]
```

[`store_policy.jai`](service/store_policy.jai) gates use of the store; [`store_lane.jai`](service/store_lane.jai) coordinates publication; [`store_wire.jai`](service/store_wire.jai) validates framed records; and [`store_windows.jai`](service/store_windows.jai) handles native placement and metadata checks.
[`store_maintenance.jai`](service/store_maintenance.jai) handles cleanup separately from parse publication.
See the [commit protocol](CACHE_CONTRACTS.md#milestone-5-layout-ownership-and-commit-protocol) for durable ordering and the [store tests](examples/service_store_wire_test.jai) for what happens when one of those steps fails.

The initial Windows evidence covers source and recovery, not successful persisted AST reload.
A production host must establish watcher/source exclusion and VCS exclusion or explicit acknowledgement before creating the store.
See the [migration plan](CACHE_MIGRATION_PLAN.md) for acceptance boundaries and [experiments](CACHE_EXPERIMENTS.md) for measurements.
The subsequent cutover is a separate decision.
