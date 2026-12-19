/*
The coordinator gives clients a consistent answer while source revisions, work, and shutdown overlap.
Its contract is about which observations were admitted or published, not the timing with which jobs happen to finish.

Operations pin the session and serialize state changes through its gate.
Work that can block or call back out is prepared independently and revalidated before publication, so a stale result or failed allocation cannot overwrite live state.
*/

// The fifteen `jai-cache-interface/1` operations share a pinned session gate; worker computation and recursive cleanup run outside it.

// Describes the session phases that govern admission, drain, and shutdown.
Lifecycle :: enum u8 {
	OPEN;		// Accepts new session work.
	QUIESCING;	// Admission is closed and outstanding work is being stopped.
	DRAINING;	// Waiting for outstanding producers and cleanup to finish.
	STOPPED;	// Shutdown has completed.
}

// Selects which observation the coordinator should produce from an acquired world.
Query_Kind :: enum u8 {
	SYNTAX_SNAPSHOT;			// Return the syntax projection for a world member.
	SYNTAX_DIAGNOSTICS;			// Return the parser diagnostics for a world member.
	SYNTAX_DECLARATION_INDEX;	// Return the syntax-only declaration index.
	SEMANTIC_QUERY;				// Select semantic analysis, currently unsupported.
	COMPILER_EVALUATION;		// Select compiler evaluation, currently unsupported.
}

// Records why work stopped so callers can distinguish explicit cancellation from lifecycle effects.
Cancellation_Reason :: enum u8 {
	CALLER;				// An observer explicitly cancelled its waiter.
	WORLD_SUPERSEDED;	// A newer world replaced the candidate.
	SHUTDOWN;			// Session shutdown cancelled the work.
	PRESSURE;			// Resource pressure caused the cancellation.
}

// Returns structured failure information across coordinator calls that cannot produce their normal result.
Failure :: struct {
	// Locates the failure in the operation pipeline independently of its cause.
	stage: enum u8 {
		ADMISSION;		// Validating or reserving resources for the request.
		PROVIDER;		// Obtaining source or capture evidence from the provider.
		PARSER;			// Parsing the captured source.
		CONVERSION;		// Converting parser output into service observations.
		PUBLICATION;	// Making a completed candidate observable.
		SERVICE;		// Running the coordinator itself.
	};
	// Classifies the cause without making clients interpret the stage or message text.
	code: enum u8 {
		IO;						// A required I/O operation failed.
		PERMISSION;				// Access to a required resource was denied.
		REVISION_UNAVAILABLE;	// The requested source revision cannot be supplied.
		INVALID_EVIDENCE;		// Producer evidence did not satisfy its contract.
		INVALID_REFERENCE;		// A reference does not resolve in the expected backing.
		INVALID_TEXT;			// Text does not satisfy its encoding or range contract.
		RESOURCE_LIMIT;			// A configured bound or allocation prevented completion.
		INTERNAL;				// An unexpected service failure prevented completion.
	};
}

// Captures the final ticket outcome independently of the execution state that produced it.
Ticket_Terminal :: struct {
	// Identifies how an admitted update finished, independently of submission success.
	kind: enum u8 {
		PUBLISHED;	// The update published an acquirable world.
		SUPERSEDED;	// A successor replaced this update before publication.
		CANCELLED;	// The update stopped without publishing.
		FAILED;		// The update ended with structured failure evidence.
	};
	world_identity:		World_ID;
	budget_pressure:	Budget_Pressure;

	// Empty means null:
	successor:			Operation_ID;

	cancellation:		Cancellation_Reason;
	failure:			Failure;
}

// Captures a final query outcome for observation after the underlying task stops running.
Query_Terminal :: struct {
	budget_pressure:	Budget_Pressure;
	// Selects the terminal query outcome and determines which accompanying fields apply.
	kind: enum u8 {
		AVAILABLE;		// The query produced an acquirable result.
		UNAVAILABLE;	// The requested source or observation was unavailable.
		UNSUPPORTED;	// The requested query kind is not implemented.
		CANCELLED;		// The query stopped without publishing a result.
		FAILED;			// The query ended with structured failure evidence.
	};
	result_identity:	Result_ID;
	unavailable:		Unavailable_Reason;
	unsupported:		Query_Kind;
	cancellation:		Cancellation_Reason;
	failure:			Failure;
}

// Flattened `Observation`: only the fields of the arm selected by `kind` are meaningful.
// Identity bytes are immutable session-owned values that outlive every registration that can observe them.
// Presents coordinator state to callers without handing them mutable worker records.
Observation :: struct {
	// Selects the observation payload for the operation that was observed.
	kind: enum u8 {
		UPDATE;		// Terminal update evidence.
		QUERY;		// Terminal query evidence.
		SHUTDOWN;	// Terminal shutdown and cleanup evidence.
		PENDING;	// Work has not yet reached a terminal observation.
	};
	operation_identity:		Operation_ID;
	provider_frontier:		[]u8;
	documents:				[][]u8;
	update:					Ticket_Terminal;
	world_identity:			World_ID;
	document:				[]u8;
	context_identity:		[]u8;
	query_kind:				Query_Kind;
	query:					Query_Terminal;
	persistence_status:		Store_Status;
	cleanup_diagnostics:	Store_Diagnostics;
	phase:					Pending_Phase;
}

// Collects optional settings applied together when admitting a new session.
Session_Options :: struct {
	version:				string;
	workspace:				[]u8;
	provider_namespace:		[]u8;
	host_authority:			[]u8;
	provider_capabilities:	Provider_Adapter_Descriptor;
	supported_tuples:		[]Schema_Tuple;
	contexts:				[]Context_Registration;
	requested_limits:		Limit_Request;
	store_policy:			Store_Policy_Selector;
}

// Identifies a document the session includes in its tracked source set.
Tracked_Document :: struct {
	document:						[]u8;
	provider_revision:				[]u8;
	binding:						Document_Binding;
	disk_kind:						type_of(Disk_State.kind);
	disk_source_revision:			[]u8;
	disk_context:					[]u8;
	has_overlay:					bool;
	overlay_installation_revision:	[]u8;
	overlay_source_revision:		[]u8;
	overlay_context:				[]u8;
	overlay_origin:					Overlay_Origin;
	selection:						type_of(Selected_Document.selection);
}

// Declares the implemented provider and syntax capabilities for this session.
Capabilities :: struct {
	interface_version:	string;
	provider:			Provider_Adapter_Descriptor;
	tuples:				[]Schema_Tuple;
	syntax_adapters:	[][]u8;
	queries:			[]Query_Kind;
	clock_identity:		[]u8;
}

// Exports an observation of session configuration and state without exposing session-owned internals.
Session_Description :: struct {
	capabilities:				Capabilities;
	session_identity:			Session_ID;
	workspace:					[]u8;
	provider_namespace:			[]u8;
	lifecycle:					Lifecycle;
	accepted_frontier:			[]u8;
	tracked_document_states:	[]Tracked_Document;
	clock_identity:				[]u8;
	effective_limits:			Limits;

	store_mode:					Store_Mode;
	store_status:				Store_Status;
}

// Reports what store integration is active for a session and how it is operating.
Store_Status :: struct {
	mode:					Store_Mode;
	acknowledged_frontier:	*[]u8;
	diagnostics:			Store_Diagnostics;
}

// Identifies store conditions the coordinator can surface without exposing backend-specific errors.
Store_Diagnostic :: enum u8 {
	NONE;					// No store diagnostic is recorded.
	UNAVAILABLE;			// The configured store cannot be used.
	INITIALISING;			// Store initialisation has not yet completed.
	WORKER_UNAVAILABLE;		// The persistence worker could not be started or used.
	PRESSURE;				// A store capacity bound prevented further progress.
	CAPTURE_FAILED;			// Evidence needed to persist source state could not be captured.
	WRITE_FAILED;			// A write failed without a confirmed publication.
	PUBLICATION_UNCERTAIN;	// The store could not establish the authoritative head.
	CLEANUP_INCOMPLETE;		// Some store cleanup work could not be completed.
	OVERSIZED_ADMISSION;	// A publication used the configured disk byte exception.
}

// Groups store diagnostic evidence for a session-level description.
Store_Diagnostics :: struct {
	count:	s64;
	codes:	[1]Store_Diagnostic;
}

// Returns the identities and handles made available by successful session admission.
Opened :: struct {
	session:		Handle(.SESSION);
	description:	Session_Description;
}

// Returns the receipt for accepted work so callers can observe it separately from submission.
Accepted :: struct {
	ticket:				Handle(.TICKET);
	frontier:			[]u8;
	budget_pressure:	Budget_Pressure;
}

// Specifies the source and context selection to analyze before the coordinator creates or joins work.
Analysis_Request :: struct {
	version:			string;
	expected_frontier:	[]u8;
	documents:			[][]u8;
}

// Reports a ticket's observed state without granting ownership of its world.
Ticket_Observation :: struct {
	terminal:		bool;
	observation:	Observation;
	waiter:			Handle(.WAITER);
}

// Selects a world by the caller's available evidence, such as a head or ticket reference.
World_Selector :: struct {
	using payload: union kind: enum u8 {
		PUBLISHED_UPDATE;	// Select the world published by a ticket or waiter.
		HEAD;				// Select the current head subject to a frontier check.
	} {
		.PUBLISHED_UPDATE,,	update: struct {
			ticket:		Handle(.TICKET);
			waiter:		Handle(.WAITER);
			use_waiter:	bool;
		};

		.HEAD,,				head: struct {
			session:			Handle(.SESSION);
			workspace:			[]u8;
			expected_frontier:	[]u8;
		};
	};
}

// Reports the outcome of converting a world selection into a retained handle.
World_Acquisition :: struct {
	// Distinguishes a registration from a valid selection that produced no world handle.
	kind: enum u8 {
		ACQUIRED;		// A retained world registration was returned.
		PENDING;		// The selected update is not yet terminal.
		UNAVAILABLE;	// The selection did not identify an acquirable world.
	};
	world:				Handle(.WORLD);
	operation_identity:	Operation_ID;
	// Explains why an unavailable selection could not produce a world.
	unavailable: enum u8 {
		NO_HEAD;			// The session has no published head.
		FRONTIER_MISMATCH;	// The head is not at the requested frontier.
		UPDATE_TERMINAL;	// The update finished without an acquirable world.
	};
	published_frontier:	[]u8;
	observation:		Observation;
}

// Identifies which observation to compute and the target to query.
Query_Request :: struct {
	version:	string;
	world:		Handle(.WORLD);
	document:	[]u8;
	kind:		Query_Kind;
}

// Reports how a query started so callers can observe immediate or deferred completion appropriately.
Query_Start :: struct {
	// Tells the caller whether to read a result, wait, or handle an immediate outcome.
	kind: enum u8 {
		AVAILABLE;	// A result registration is immediately available.
		PENDING;	// A waiter observes the outstanding query.
		TERMINAL;	// The query is already terminal without an acquired result.
	};
	result:			Handle(.RESULT);
	waiter:			Handle(.WAITER);
	observation:	Observation;
}

// Represents the deadline applied to a wait without pooling it into the lifetime of the underlying work.
Deadline :: struct {
	clock_identity:	[]u8;
	nanoseconds:	u64;
}

// Reports what a waiter observed, distinguishing completion from the wait ending first.
Wait_Observation :: struct {
	timed_out:		bool;
	observation:	Observation;
}

// Reports whether a query result can be acquired as a retained registration.
Result_Acquisition :: struct {
	// Distinguishes issuing a result registration from reporting why it is unavailable.
	kind: enum u8 {
		ACQUIRED;	// A retained query result registration was returned.
		PENDING;	// The query has not produced a terminal observation.
		TERMINAL;	// The query ended without an acquirable result.
	};
	result:			Handle(.RESULT);
	observation:	Observation;
}

// Reports the effect of attempting cancellation without assuming the work was still pending.
Cancel_Outcome :: struct {
	already_terminal:	bool;
	observation:		Observation;
}

// Publishes terminal work evidence for delivery to observers after the worker finishes.
Completion_Record :: struct {
	registration:	Handle(.WAITER);
	observation:	Observation;
}

// Qualifies diagnostics from a world so callers know when the observation is incomplete.
Diagnostics_Status :: struct {
	parse_status:	Parse_Status_Observation;
	error_count:	u64;
	warning_count:	u64;
}

// Records which document state a world member represents, including selection provenance.
Selected_Member :: struct {
	document:			[]u8;
	provider_revision:	[]u8;
	context_identity:	[]u8;
	state:				Member_State;
	source:				*Source_Backing;
	filename:			string;
}

// Associates a selected world member with its syntax or the reason syntax is unavailable.
Member_Syntax :: struct {
	budget_pressure:	Budget_Pressure;
	owner:				*Owned_Syntax;
	snapshot:			*Syntax_Snapshot;
	index:				*Declaration_Index;
	status:				Diagnostics_Status;

	// Filled by the first published diagnostics query task:
	diagnostics:		*Diagnostics_Projection;
}

// Binds queries to one source frontier and its retained syntax instead of the provider's changing head.
// Identity and capture evidence distinguish the view from a later world, even when some documents are unchanged.
// Canonical document order keeps observations independent of job completion order.
World :: struct {
	identity:		World_ID;
	frontier:		[]u8;
	capture_key:	[]u8;

	// Canonical `DocumentID` order.
	members:		[]Selected_Member;
	// Captured members do not imply a complete import or search closure.
	membership_completeness: enum u8 {
		FINITE_EXPLICIT_CAPTURE; // Membership is limited to the explicitly captured inputs.
	};

	syntax:			[]Member_Syntax;

	// Coherent only when every member is a disk observation under one attested capture token:
	consistency:	Consistency;

	// Separates the candidate's visibility from the lifetime of its backing.
	state: enum u8 {
		PENDING;	// The candidate is not yet visible as a published world.
		PUBLISHED;	// The world completed publication.
		FAILED;		// The candidate failed before publication.
		CANCELLED;	// The candidate was retired without publication.
	};
	references:		s64;
	next_retired:	*World;
}

// Retains produced query data independently of the worker task that built it.
Query_Result :: struct {
	next_retired:	*Query_Result;
	identity:		Result_ID;
	world:			*World;
	member:			s64;
	kind:			Query_Kind;
	references:		s64;
}

// Exposes result metadata and observations without handing callers the mutable result record.
Result_Description :: struct {
	result_identity:	Result_ID;
	world_identity:		World_ID;
	document:			[]u8;
	source_revision:	[]u8;
	context_identity:	[]u8;
	kind:				Query_Kind;
	diagnostics_status:	Diagnostics_Status;

	// The protected syntax backing every query kind's references resolve against:
	backing:			*Syntax_Snapshot;

	snapshot:			*Syntax_Snapshot;
	diagnostics:		*Diagnostics_Projection;
	index:				*Declaration_Index;
}

// Tracks the coordinator-visible lifetime of submitted work and its terminal observation.
Operation :: struct {
	next_retired:	*Operation;
	identity:		Operation_ID;
	using payload: union kind: enum u8 {
		UPDATE;		// A source analysis and world publication operation.
		QUERY;		// A query against an already published world.
		SHUTDOWN;	// A session shutdown operation with no update or query payload.
	} {
		.UPDATE,,	update_data: struct {
			frontier:	[]u8;
			documents:	[][]u8;
			update:		Ticket_Terminal;
		};

		.QUERY,,	query_data: struct {
			member:		s64;
			query_kind:	Query_Kind;
			query:		Query_Terminal;
			result:		*Query_Result;
			task:		*Task;
		};
	};

	terminal: bool;

	// `.UPDATE` candidate or `.QUERY` world; held until the operation is reaped:
	world: *World;

	registrations:	s64;
	waiters:		[..]Slot_Reference;
}

// Carries what a worker needs to compute without holding the session gate throughout the job.
// Task completion supplies a candidate result; it does not, by itself, make that result publishable against the session state that exists when the worker returns.
Task :: struct {
	optional: bool;
	// Selects the work the worker must perform for the captured member or world.
	kind: enum u8 {
		PARSE_INDEX;	// Parse captured sources and build their declaration indexes.
		QUERY_PAYLOAD;	// Materialise the requested observation from world syntax.
	};
	key:	[]u8;
	world:	*World;
	member:	s64;
	// Tracks where computation stands so scheduling and publication use the same task state.
	phase: enum u8 {
		READY;			// Admitted for dispatch but not yet running.
		RUNNING;		// A producer is responsible for returning the mailbox.
		STOP_REQUESTED;	// Publication is cancelled, but the producer can still own output.
		TERMINAL;		// No further work or publication is expected from this task.
	};
	attempt:	u64;
	operations:	[..]*Operation;
	mailbox:	*Mailbox;
	reusable:	bool;
}

// One per dispatch; the producer fills it once and the coordinator consumes it once:
// Holds pending delivery state so waiters can observe completions independently of the worker.
Mailbox :: struct {
	prepared_result:	Immediate_Result_Backing;
	budget_pressure:	Budget_Pressure;
	session:			*Session;
	task:				*Task;
	attempt:			u64;
	producer_returned:	bool;
	consumed:			bool;
	ok:					bool;
	failure:			Failure;
	syntax:				[]Member_Syntax;
	diagnostics:		*Diagnostics_Projection;
	retired_output:		Retired_Output;
	next_retained:		*Mailbox;
	#if TEST_HOOKS {
		measure_worker:				bool;
		worker_timing:				Worker_Test_Timing;
		reuse_world:				*World;
		parse_members_selected:		s64;
		parse_members_acknowledged:	s64;
	}
}

#if TEST_HOOKS {
	// Separates worker stages from publication and counts deliveries for the timing harness.
	Worker_Test_Timing :: struct {
		parse:			Apollo_Time;
		snapshot:		Apollo_Time;
		index:			Apollo_Time;
		publication:	Apollo_Time;
		deliveries:		s64;
	}
}

// Identifies a slot and its generation so internal references can detect reuse.
Slot_Reference :: struct {
	slot:		u64;
	generation:	u64;
}

// Associates a live handle registration with the resource or observation it keeps available.
Registration :: struct {
	kind:			Handle_Kind;
	operation:		*Operation;
	world:			*World;
	result:			*Query_Result;

	// `.WAITER`: its own terminal observation; waiters own prepared bytes while pending:
	terminal:		bool;

	observation:	Observation;
	observation_pins: *Waiter_Observation_Pin;
	delivered:		bool;
}

// Keeps a waiter observation live across work performed without the session gate.
Waiter_Observation_Pin :: struct {
	previous: *Waiter_Observation_Pin;
	next:		*Waiter_Observation_Pin;
	retired:	bool;
}

// Carries detached output backing to cleanup after it can no longer be looked up through the session.
Retired_Output :: struct {
	syntax:			[]Member_Syntax;
	diagnostics:	*Diagnostics_Projection;
	next_retired:	*Retired_Output;
}

// Defines the lifetime and serialization boundary for one admitted provider and its operations.
// The directory can stop admitting calls before in-flight calls, jobs, and cleanup are done, so registration validity and the pins protecting session storage are tracked separately.
Session :: struct {
	// Owning service and allocator state for session-owned storage:
	service:					*Service;
	heap:						Owned_Heap;
	source_quota:				Source_Byte_Quota;

	// Session state lock, change notification, and native worker handles:
	gate:						Mutex;
	changed:					Condition_Variable;
	compute:					Thread;
	reaper:						Thread;
	threaded:					bool;
	worker_joined:				bool;

	// Directory-protected pins held by calls using this session:
	call_pins:					s64;

	// Admissions and retired-object cleanup still in progress:
	active_admissions:			s64;
	cleanup_pins:				s64;

	// Session retirement decision and its directory-side counterpart:
	retiring:					bool;
	directory_retiring:			bool;

	// Identity issuance, workspace binding, and accepted provider state:
	identities:					Session_Identities;
	workspace:					[]u8;
	lifecycle:					Lifecycle;
	provider:					*Provider_Model;
	store_mode:					Store_Mode = .DISABLED;
	store_diagnostic:			Store_Diagnostic;
	store_cleanup_diagnostic:	Store_Diagnostic;
	#if OS == .WINDOWS {
		store:						*Session_Store;
	}

	// Resource accounting, public handle slots and registrations, and owned work records:
	ledger:						Resource_Ledger;
	registry:					Handle_Registry;
	registrations:				[..]*Registration;
	operations:					[..]*Operation;
	worlds:						[..]*World;
	tasks:						[..]*Task;

	// Required and optional runnable work, and observation delivery storage:
	ready:						[..]*Task;
	optional_ready:				[..]*Task;
	last_dispatched_mailbox:	*Mailbox;
	retained_task_mailboxes:	*Mailbox;

	// Retirement queues detached under `gate` for destruction outside it:
	retired_world_head:			*World;
	retired_world_tail:			*World;
	retired_output_head:		*Retired_Output;
	retired_output_tail:		*Retired_Output;
	retired_source_head:		*Source_Backing;
	retired_source_tail:		*Source_Backing;
	retired_operations:			*Operation;
	retired_results:			*Query_Result;

	// References queued for completion delivery:
	completions:				[..]Slot_Reference;

	// Published head and the world selected to become head when ready:
	head:						*World;
	head_target:				*World;
	// Active shutdown operation and preallocated control storage and registration:
	shutdown:					*Operation;
	shutdown_control:			*Operation;
	shutdown_registration:		Handle(.SHUTDOWN);
	// The public session handle has been released:
	session_released:			bool;

	// Deterministic monotonic clock, advanced only by `wait`:
	now:						u64;

	#if TEST_HOOKS {
		// == Per-session controls and deterministic barriers ==
		// Behaviour switches and allocator callbacks; worker failure/interleaving controls and coordinator negative controls:
		faults:							Test_Faults;
		measure_worker:					bool;
		worker_timing:					Worker_Test_Timing;
		reuse_unchanged_members:		bool;
		capture_all_batch_documents:	bool;
		// One barrier per `Test_Boundary`; worker lifecycle/wait races and native service trace tests:
		pauses:							[#run enum_names(Test_Boundary).count]Test_Pause;
	}
}

// Owns the directory and identity authority shared by sessions. Directory synchronization protects
// lookup and retirement, not the session's work itself; a lookup transfers lifetime responsibility
// to a call pin so unrelated sessions need not share a gate for normal operations.
Service :: struct {
	directory:	Mutex;
	clock_base:	Apollo_Time;
	allocator:	Allocator;
	#if TEST_HOOKS {
		// == Owned-memory accounting ==
		// Atomic live session/owner allocation count; worker rollback, retirement and final-zero-ledger checks:
		owned_allocations: s64;
		// Atomic live session/owner byte count; the same leak and cleanup checks, excluding caller-owned output:
		owned_bytes: s64;

		// == Worker startup and shutdown reservation ==
		// Reject worker startup during session open; `test_open_output_failures` verifies output/owner rollback:
		fail_worker_startup: bool;
		// Reject the named native initialisation after scratch reservation; `test_open_output_failures` verifies partial startup rollback:
		fail_worker_init: enum {
			NONE;		// Start workers normally.
			COMPUTE;	// Fail startup of the compute worker.
			REAPER;		// Fail startup of the cleanup worker.
		};
		// Reject this one-based shutdown-reserve allocation attempt (zero disables); `test_shutdown_reserve_failures`:
		fail_shutdown_reserve_at: s64;
		// Atomic count of reserve allocation attempts; the same test resets it and sweeps every failure point:
		shutdown_reserve_attempts: s64;

		// == Session-open output and argument controls ==
		// Ignore open-description/context-error copy failure; `test_open_context_failures` negative control:
		allow_failed_open_output: bool;
		// Return `INVALID_ARGUMENT` despite argument-path copy failure; `test_open_argument_failures` control:
		allow_failed_open_argument: bool;
		// Use cached `output_allocator()` instead of current `context.allocator` for open errors; same allocator-routing control:
		cached_open_argument_allocator: bool;

		// == Session-directory backing ==
		// Charge shared directory backing to a session owner; `test_directory_backing`/`test_directory_retirement_reentry` controls:
		session_owned_directory: bool;
		// Override directory backing allocator when `proc` is set; directory allocation failure/interleaving probes:
		directory_allocator: Allocator;
		// Retry rejected directory backing rather than fail open; `test_directory_allocation_failures` control:
		retry_failed_directory_allocation: bool;
		// Reject changed directory membership after unlocked allocation instead of refreshing; `test_directory_allocation_interleavings`:
		reject_changed_directory: bool;
	}
	incarnation:	Service_Incarnation;
	clock_identity:	[]u8;
	ceilings:		Limits;
	minima:			Limits;
	sessions:		[..]*Session;
	store_policies:	Store_Policy_Registry;
}

// Distinguishes the coordinator phases of work that has not reached a terminal state.
Pending_Phase :: enum u8 {
	QUEUED;		// Admitted work has not started running.
	RUNNING;	// A producer is working on the operation.
	QUIESCING;	// Shutdown is closing admission and requesting stops.
	DRAINING;	// Shutdown is waiting for producers and cleanup.
}

// Selects how a session uses persistent storage without changing the source submission interface.
Store_Mode :: enum u8 {
	ENABLED;	// Persistence is configured and available.
	DISABLED;	// Persistence was not requested.
	DEGRADED;	// The session continues despite a persistence problem.
}

// Describes the availability and processing outcome of an individual world member.
Member_State :: enum u8 {
	PRESENT;		// The member has captured source bytes.
	ABSENT;			// There is affirmative evidence that the source is absent.
	UNKNOWN;		// No usable presence or absence evidence was recorded.
	UNAVAILABLE;	// The source could not be obtained for this world.
}

supported_query_kinds :: () -> [3]Query_Kind {
	return .[.SYNTAX_SNAPSHOT, .SYNTAX_DIAGNOSTICS, .SYNTAX_DECLARATION_INDEX];
}

query_kind_supported :: (kind: Query_Kind) -> bool {
	for supported_query_kinds() {
		if it == kind {
			return true;
		}
	}


	return false;
}

store_diagnostics :: (code: Store_Diagnostic) -> Store_Diagnostics {
	return ifx code != .NONE
		then Store_Diagnostics.{1, [code]}
		else .{};
}

is_terminal :: (observation: Observation) -> bool {
	return observation.kind != .PENDING;
}

// `epoch` must come from the trusted issuer (phase 2 `reserve_epoch`).
open_service :: (authority_namespace: []u8, epoch: u64, ceilings: Limits, minima: Limits, store_policies: Store_Policy_Registry = {}) -> *Service {
	service := try_open_service(authority_namespace, epoch_bytes_le(epoch), ceilings, minima, store_policies);
	assert(!!service);
	return service;
}

try_open_service :: (
	authority_namespace: []u8,
	epoch_bytes: [8]u8,
	ceilings: Limits,
	minima: Limits,
	store_policies: Store_Policy_Registry = {}
) -> *Service {
	allocator := context.allocator;
	service_ok, services := try_output_array(allocator, 1, Service);
	if !service_ok {
		return null;
	}


	service := services.data;
	incarnation_ok, incarnation := try_output_key(allocator, "service-incarnation", authority_namespace, epoch_bytes);
	if !incarnation_ok {
		free(service);
		return null;
	}


	clock_ok, clock := try_output_key(allocator, "service-clock", incarnation);
	if !clock_ok {
		free(incarnation.data);
		free(service);
		return null;
	}


	service.* = {};
	service.allocator = context.default_allocator;
	#if TEST_HOOKS {
		if service_test_allocator.proc {
			service.allocator = service_test_allocator;
		}
	}
	init(*service.directory);
	service.clock_base = current_time_monotonic();
	service.incarnation.namespace = incarnation;
	service.clock_identity = clock;
	service.ceilings = ceilings;
	service.minima = minima;
	service.store_policies = store_policies;
	return service;
}

open_session :: (service: *Service, options: Session_Options) -> (ok: bool, opened: Opened, error: Operation_Error) {
	if options.version != INTERFACE_VERSION {
		return false, {}, {code = .INVALID_VERSION};
	}


	if !options.workspace.count || !options.provider_namespace.count || !options.host_authority.count {
		name := ifx options.workspace.count
			then ifx options.provider_namespace.count
				then "host_authority"
				else "provider_namespace"
			else "workspace";

		return false, {}, open_argument_error(service, .MISSING, name);
	}


	if validate_provider_descriptor(options.provider_capabilities) != .NONE {
		return false, {}, capability(SOURCE_PROVIDER_SCHEMA);
	}


	// Only the implemented tuple is admitted; there is no fallback to a neighbouring schema.
	tuples_ok := options.supported_tuples.count == 1;
	for options.supported_tuples {
		tuples_ok &&= it == IMPLEMENTED_SCHEMA_TUPLE;
	}

	if !tuples_ok {
		return false, {}, capability(SYNTAX_CONTEXT_SCHEMA);
	}


	selector := options.store_policy;
	if !selector.policy_schema.count || !selector.policy_key.count {
		return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .CONFIGURATION_REQUIRED}};
	}


	if selector.policy_schema != STORE_POLICY_SCHEMA {
		return false, {}, capability(STORE_POLICY_SCHEMA);
	}


	store_configuration: Store_Policy_Registration;
	enable_store := false;
	if !bytes_equal(selector.policy_key, xx "disabled") {
		registry := service.store_policies;
		if !registry.resolve {
			return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .CONFIGURATION_REQUIRED}};
		}


		found, configuration := registry.resolve(selector.policy_key, registry.data);
		if !found {
			return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .CONFIGURATION_REQUIRED}};
		}


		if configuration.policy.enabled {
			if (
				!configuration.reserve_writer_epoch || !bytes_equal(configuration.policy.workspace, options.workspace)
				|| !bytes_equal(configuration.policy.provider_namespace, options.provider_namespace)
			) {
				return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .CONFIGURATION_REQUIRED}};
			}


			#if OS != .WINDOWS {
				return false, {}, capability(STORE_LOCAL_BINDING);
			}
			enable_store = true;
			store_configuration = configuration;
		} else {
			status, _, _ := resolve_store_policy(configuration.policy, configuration.project_root, options.provider_capabilities.document_policy_version);
			if status != .DISABLED {
				return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .CONFIGURATION_REQUIRED}};
			}
		}
	}


	limit_failure, limits, limit_name := negotiate_limits(options.requested_limits, service.ceilings, service.minima);
	if limit_failure == .INVALID_ARGUMENT {
		return false, {}, open_argument_error(service, .OUT_OF_RANGE, "requested_limits");
	}


	if limit_failure == .LIMIT {
		return false, {}, limit(limit_name);
	}


	token_ok: bool;
	owner_token: u64;
	lock(
		*service.directory,
		#code {
			token_ok, owner_token = issue_token(*service.incarnation.session_counter);
		}
	);

	if !token_ok {
		return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	}


	owned_limit := limits.values[Limit_Name.OWNED_BYTES];
	if owned_limit < size_of(Session) {
		return false, {}, limit(.OWNED_BYTES);
	}


	storage_ok, storage := try_output_array(service.allocator, 1, Session);
	if !storage_ok {
		return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	}


	session := storage.data;
	session.* = {};
	session.heap.service = service;
	session.heap.delegate = service.allocator;
	#if TEST_HOOKS {
		if owner_heap_test_allocator.proc {
			session.heap.delegate = owner_heap_test_allocator;
		}
	}
	session.heap.byte_limit = owned_limit;
	session.heap.technical_limit = service.ceilings.values[Limit_Name.OWNED_BYTES];
	session.heap.payload_exceptions = options.requested_limits.values[Limit_Name.OWNED_BYTES] > 0 && owned_limit < session.heap.technical_limit;
	session.heap.charged_bytes = size_of(Session);
	init(*session.heap.gate);
	identity_ok, identity := try_session_identity(owner_allocator(session), service.incarnation.namespace, owner_token);
	if !identity_ok {
		destroy(*session.heap.gate);
		free(session,, service.allocator);
		return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	}


	#if TEST_HOOKS {
		atomic_add(*service.owned_allocations, 1);
		atomic_add(*service.owned_bytes, size_of(Session));
	}
	use_owner_memory(session);
	init(*session.gate);
	init(*session.changed);
	init(*session.source_quota.gate);
	session.source_quota.limit = service.ceilings.values[Limit_Name.RETAINED_SOURCE_BYTES];
	session.source_quota.budget = options.requested_limits.values[Limit_Name.RETAINED_SOURCE_BYTES];
	#if TEST_HOOKS {
		for * session.pauses {
			init(*it.arrived);
			init(*it.proceed);
		}
	}
	session.service = service;
	session.identities.session = identity;
	workspace_ok, workspace := try_output_bytes(owner_allocator(session), options.workspace);
	if !workspace_ok {
		destroy_session(session);
		return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	}


	session.workspace = workspace;
	session.ledger.limits = limits;
	session.registry.session = session.identities.session;
	session.registry.owner_service = service;
	session.registry.owner_token = owner_token;
	session.provider = try_open_provider_model(
		options.provider_capabilities,
		options.provider_namespace,
		session.identities.session,
		options.host_authority,
		limits
	);
	if !session.provider {
		destroy_session(session);
		return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	}


	contexts_ok, context_error := register_contexts(session.provider, options.contexts);
	if !contexts_ok {
		error_ok, output_error := try_output_operation_error(output_allocator(), context_error);
		#if TEST_HOOKS {
			if !error_ok && service.allow_failed_open_output {
				output_error = {code = context_error.code, rule = context_error.rule};
			}
		}

		free(context_error.path.data);
		destroy_session(session);
		return false, {}, output_error;
	}


	// The `.SESSION` slot, the first `.SHUTDOWN` slot and the shutdown operation are reserved before anything else can use them.
	if !reserve(*session.ledger, {.LIVE_HANDLES, 2}, {.IN_FLIGHT_OPERATIONS, 1}) {
		destroy_session(session);
		return false, {}, limit(ifx limits.values[Limit_Name.LIVE_HANDLES] < 2 then .LIVE_HANDLES else .IN_FLIGHT_OPERATIONS);
	}


	if !prepare_shutdown_backing(session) {
		destroy_session(session);
		return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	}


	#if OS == .WINDOWS {
		if enable_store {
			store_ok, store_error := prepare_session_store(session, store_configuration);
			if !store_ok {
				destroy_session(session);
				return false, {}, store_error;
			}
		}
	}


	output_ok, description := try_describe(session, output_allocator());
	#if TEST_HOOKS {
		output_ok ||= service.allow_failed_open_output;
	}

	if !output_ok {
		destroy_session(session);
		return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	}


	commit_reserved(*session.ledger, .LIVE_HANDLES, 1);
	handle := Handle(.SESSION).{
		session = session.identities.session,
		slot = 0,
		generation = 1,
		owner_service = service,
		owner_token = owner_token,
	};

	session.registry.slots[0].live = true;
	session.registrations[0].kind = .SESSION;
	if !start_workers(session) {
		session.registrations[handle.slot].* = {};
		release_handle(*session.registry, handle);
		free_description(*description,, output_allocator());
		destroy_session(session);
		return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	}


	if !admit_directory(session) {
		lock(
			*session.gate,
			#code {
				session.lifecycle = .DRAINING;
				session.shutdown = session.shutdown_control;
				session.shutdown_control = null;
				wake_all(*session.changed);
			}
		);

		if session.threaded {
			thread_is_done(*session.reaper, -1);
			thread_deinit(*session.reaper);
		}

		session.registrations[handle.slot].* = {};
		release_handle(*session.registry, handle);
		free_description(*description,, output_allocator());
		destroy_session(session);
		return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	}


	#if OS == .WINDOWS {
		if session.store {
			if !start_session_store(session) {
				destroy_session_store(session);
				session.store_diagnostic = .WORKER_UNAVAILABLE;
			}
			lock(
				*session.gate,
				#code {
					description.store_mode = session.store_mode;
					description.store_status = session_store_status(session);
				}
			);
		}
	}

	return true, {session = handle, description = description}, {};
}

describe_session :: (service: *Service, handle: Handle(.SESSION)) -> (ok: bool, description: Session_Description, error: Operation_Error) {
	call := use_call(service, handle);

	session := validate_session(call, handle);
	if !session {
		return false, {}, stale(.SESSION);
	}


	use_owner_memory(session);

	owner := context.allocator;
	allocator := output_allocator();
	storage: Description_Storage;
	snapshot: Session_Description;
	ok: bool;
	output: Session_Description;
	while true {
		storage.used = 0;
		measured := try_describe(session, {}, *storage);
		required := storage.used;
		if measured && required <= storage.bytes.count {
			storage.used = 0;
			scratch := Allocator.{proc = description_storage_allocate, data = *storage};
			ok, snapshot = try_describe(session, scratch);
			assert(ok && storage.used == required);
			break;
		}


		unlock(
			*session.gate,
			#code {
				free(storage.bytes.data,, owner);
				storage.bytes = [];
				ok = false;
				if measured {
					ok, storage.bytes = try_output_array(owner, required, u8);
				}
			}
		);

		if !validate_session(session, handle) || !ok {
			unlock(
				*session.gate,
				#code {
					free(storage.bytes.data,, owner);
				}
			);
			if !validate_session(session, handle) {
				return false, {}, stale(.SESSION);
			}


			return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		}
	}


	unlock(
		*session.gate,
		#code {
			ok, output = try_output_description(allocator, snapshot);
			free(storage.bytes.data,, owner);
		}
	);

	live := !!validate_session(session, handle);
	#if TEST_HOOKS {
		live ||= session.faults.allow_retired_description;
	}

	if !live {
		unlock(
			*session.gate,
			#code {
				free_description(*output,, allocator);
			}
		);

		return false, {}, stale(.SESSION);
	}


	if !ok {
		return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	}


	return true, output, {};
}

submit_source_batch :: (service: *Service, handle: Handle(.SESSION), batch: Source_Batch) -> (ok: bool, accepted: Accepted, error: Operation_Error) {
	call := use_call(service, handle);

	session := validate_session(call, handle);
	if !session {
		return false, {}, stale(.SESSION);
	}


	use_owner_memory(session);

	backing: Source_Update_Backing;
	defer finish_source_update_backing(session, *backing);

	provider_backing: Source_Provider_Backing;
	defer finish_source_provider_backing(session, *provider_backing);

	while true {
		ready, preparation_error := prepare_source_ticket_registration(session, handle, batch.expected_frontier);
		if !ready {
			return false, {}, preparation_error;
		}

		if session.identities.operation_counter.next == U64_MAX {
			return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		}


		if !source_operation_backing_ready(session) {
			prepared := prepare_source_operation_backing(session);
			current := validate_session(session, handle);
			#if TEST_HOOKS {
				if !current && session.faults.allow_stale_source_operation {
					current = session;
				}
			}

			if !current {
				return false, {}, stale(.SESSION);
			}


			if session.lifecycle != .OPEN {
				return false, {}, {code = .SERVICE_CLOSED};
			}


			if !bytes_equal(batch.expected_frontier, session.provider.accepted_frontier) {
				return false, {}, {code = .BASE_MISMATCH, scope = .FRONTIER};
			}


			if !prepared {
				#if TEST_HOOKS {
					if session.faults.retry_failed_source_operation {
						continue;
					}
				}


				return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
			}


			continue;
		}


		if !backing.operation {
			prepared := prepare_source_update_backing(session, batch.events.count, *backing);
			if !prepared {
				finish_source_update_backing(session, *backing);
				#if TEST_HOOKS {
					if session.faults.prefer_stale_source_frontier && !bytes_equal(batch.expected_frontier, session.provider.accepted_frontier) {
						return false, {}, {code = .BASE_MISMATCH, scope = .FRONTIER};
					}


					if session.faults.prefer_failed_source_preparation {
						return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
					}
				}
			}


			if !validate_session(session, handle) {
				return false, {}, stale(.SESSION);
			}


			if session.lifecycle != .OPEN {
				return false, {}, {code = .SERVICE_CLOSED};
			}


			if !bytes_equal(batch.expected_frontier, session.provider.accepted_frontier) {
				return false, {}, {code = .BASE_MISMATCH, scope = .FRONTIER};
			}


			if !prepared {
				#if TEST_HOOKS {
					if session.faults.retry_failed_source_update {
						continue;
					}
				}


				return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
			}


			continue;
		}


		if !provider_backing.model {
			prepared := prepare_source_provider_backing(session, *provider_backing);
			current := validate_session(session, handle);
			#if TEST_HOOKS {
				if !current && session.faults.allow_stale_source_provider {
					current = session;
				}
			}

			if !current {
				return false, {}, stale(.SESSION);
			}


			if session.lifecycle != .OPEN {
				return false, {}, {code = .SERVICE_CLOSED};
			}


			if !bytes_equal(batch.expected_frontier, session.provider.accepted_frontier) {
				return false, {}, {code = .BASE_MISMATCH, scope = .FRONTIER};
			}


			if !prepared {
				#if TEST_HOOKS {
					if session.faults.retry_failed_source_provider {
						continue;
					}
				}


				return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
			}


			continue;
		}


		if !source_provider_arrays_ready(session, *provider_backing) {
			prepared := prepare_source_provider_arrays(session, *provider_backing);
			#if TEST_HOOKS {
				if !prepared && session.faults.prefer_stale_source_frontier && !bytes_equal(batch.expected_frontier, session.provider.accepted_frontier) {
					return false, {}, {code = .BASE_MISMATCH, scope = .FRONTIER};
				}


				if !prepared && session.faults.prefer_failed_source_preparation {
					return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
				}
			}


			current := validate_session(session, handle);
			#if TEST_HOOKS {
				if !current && session.faults.allow_stale_source_provider_arrays {
					current = session;
				}
			}

			if !current {
				return false, {}, stale(.SESSION);
			}


			if session.lifecycle != .OPEN {
				return false, {}, {code = .SERVICE_CLOSED};
			}


			if !bytes_equal(batch.expected_frontier, session.provider.accepted_frontier) {
				return false, {}, {code = .BASE_MISMATCH, scope = .FRONTIER};
			}


			if !prepared {
				#if TEST_HOOKS {
					if session.faults.retry_failed_source_provider_arrays {
						continue;
					}
				}


				return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
			}


			continue;
		}


		if !source_provider_states_ready(session, *provider_backing) {
			prepared := prepare_source_provider_states(session, *provider_backing);
			current := validate_session(session, handle);
			#if TEST_HOOKS {
				if !current && session.faults.allow_stale_source_provider_states {
					current = session;
				}
			}

			if !current {
				return false, {}, stale(.SESSION);
			}


			if session.lifecycle != .OPEN {
				return false, {}, {code = .SERVICE_CLOSED};
			}


			if !bytes_equal(batch.expected_frontier, session.provider.accepted_frontier) {
				return false, {}, {code = .BASE_MISMATCH, scope = .FRONTIER};
			}


			if !prepared {
				#if TEST_HOOKS {
					if session.faults.retry_failed_source_provider_states {
						continue;
					}
				}


				return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
			}


			continue;
		}


		if !source_provider_revisions_ready(session, *provider_backing) {
			prepared := prepare_source_provider_revisions(session, *provider_backing);
			#if TEST_HOOKS {
				if !prepared && session.faults.prefer_stale_source_frontier && !bytes_equal(batch.expected_frontier, session.provider.accepted_frontier) {
					return false, {}, {code = .BASE_MISMATCH, scope = .FRONTIER};
				}


				if !prepared && session.faults.prefer_failed_source_preparation {
					return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
				}
			}


			current := validate_session(session, handle);
			#if TEST_HOOKS {
				if !current && session.faults.allow_stale_source_provider_revisions {
					current = session;
				}
			}

			if !current {
				return false, {}, stale(.SESSION);
			}


			if session.lifecycle != .OPEN {
				return false, {}, {code = .SERVICE_CLOSED};
			}


			if !bytes_equal(batch.expected_frontier, session.provider.accepted_frontier) {
				return false, {}, {code = .BASE_MISMATCH, scope = .FRONTIER};
			}


			if !prepared {
				#if TEST_HOOKS {
					if session.faults.retry_failed_source_provider_revisions {
						continue;
					}
				}


				return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
			}


			continue;
		}


		ok, accepted, error, retry := submit_source_batch_attempt(session, handle, batch, *backing, *provider_backing);
		if !retry {
			return ok, accepted, error;
		}
	}


	return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
}

prepare_source_ticket_registration :: (session: *Session, handle: Handle(.SESSION), frontier: []u8) -> (ok: bool, error: Operation_Error) {
	while !registration_backing_ready(session) {
		if !validate_session(session, handle) {
			return false, stale(.SESSION);
		}


		if session.lifecycle != .OPEN {
			return false, {code = .SERVICE_CLOSED};
		}


		for Limit_Name.[.LIVE_HANDLES, .IN_FLIGHT_OPERATIONS, .CONCURRENT_ACQUISITIONS] {
			if session.ledger.live[it] >= session.ledger.limits.values[it] - session.ledger.reserved[it] {
				return false, limit(it);
			}
		}


		prepared := prepare_registration_backing(session);
		#if TEST_HOOKS {
			if !prepared && session.faults.prefer_stale_source_frontier && !bytes_equal(frontier, session.provider.accepted_frontier) {
				return false, {code = .BASE_MISMATCH, scope = .FRONTIER};
			}


			if !prepared && session.faults.prefer_failed_source_preparation {
				return false, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
			}
		}


		current := validate_session(session, handle);
		#if TEST_HOOKS {
			if !current && session.faults.allow_stale_source_registration {
				current = session;
			}
		}

		if !current {
			return false, stale(.SESSION);
		}


		if session.lifecycle != .OPEN {
			return false, {code = .SERVICE_CLOSED};
		}


		if !bytes_equal(frontier, session.provider.accepted_frontier) {
			return false, {code = .BASE_MISMATCH, scope = .FRONTIER};
		}


		if !prepared {
			#if TEST_HOOKS {
				if session.faults.retry_failed_source_registration {
					continue;
				}
			}


			return false, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		}
	}


	if !validate_session(session, handle) {
		return false, stale(.SESSION);
	}


	if session.lifecycle != .OPEN {
		return false, {code = .SERVICE_CLOSED};
	}


	if !bytes_equal(frontier, session.provider.accepted_frontier) {
		return false, {code = .BASE_MISMATCH, scope = .FRONTIER};
	}

	for Limit_Name.[.LIVE_HANDLES, .IN_FLIGHT_OPERATIONS, .CONCURRENT_ACQUISITIONS] {
		if session.ledger.live[it] >= session.ledger.limits.values[it] - session.ledger.reserved[it] {
			return false, limit(it);
		}
	}


	return true, {};
}

submit_source_batch_attempt :: (
	session: *Session,
	handle: Handle(.SESSION),
	batch: Source_Batch,
	backing: *Source_Update_Backing,
	provider_backing: *Source_Provider_Backing
) -> (ok: bool, accepted: Accepted, error: Operation_Error, retry: bool) {
	if session.lifecycle != .OPEN {
		return false, {}, {code = .SERVICE_CLOSED}, false;
	}


	taken, missing := take(session, .LIVE_HANDLES, .IN_FLIGHT_OPERATIONS, .CONCURRENT_ACQUISITIONS);
	if !taken {
		return false, {}, limit(missing), false;
	}


	staged := provider_backing.model;
	transfer_count := session.provider.batch_storage.count;
	need_transfer := transfer_count >= session.provider.batch_storage.allocated;
	transfer: [..]*Pool;
	transfer.allocator = owner_allocator(session);
	stage_provider_copy(session.provider, provider_backing);
	provider_backing.* = {};
	session.active_admissions += 1;
	ok: bool;
	frontier: []u8;
	candidate_capture: Source_Candidate_Capture;
	candidate_world: Source_Candidate_World_Backing;
	candidate_task: Source_Candidate_Task_Backing;
	candidate_join: Source_Candidate_Join_Backing;
	world_capacity: s64;
	if session.worlds.count >= session.worlds.allocated {
		world_capacity = ifx session.worlds.count <= S64_MAX / 2 - 1
			then max(8, (session.worlds.count + 1) * 2)
			else -1;
	}

	tasks_capacity := ifx session.tasks.count < session.tasks.allocated
		then 0
		else ifx session.tasks.count <= S64_MAX / 2 - 1
			then max(8, (session.tasks.count + 1) * 2)
			else -1;
	ready_capacity := ifx session.ready.count < session.ready.allocated
		then 0
		else ifx session.ready.count <= S64_MAX / 2 - 1
			then max(8, (session.ready.count + 1) * 2)
			else -1;

	allocator := output_allocator();
	output_ok: bool;
	output: []u8;
	error: Operation_Error;
	#if OS == .WINDOWS {
		capture_for_store := session.store && session.store.accepting;
		store_node: *Store_Intent_Node;
	}
	unlock(
		*session.gate,
		#code {
			#if TEST_HOOKS {
				worker_pause(session, .SOURCE_STAGING);
			}

			#if OS == .WINDOWS {
				store_changes_ok: bool;
				store_changes: []Store_Slot_Changes;
				if capture_for_store {
					store_changes_ok, store_changes = make_store_event_changes(session, staged, batch);
				}
				defer free(store_changes.data);
			}

			pool_allocator := owner_allocator(session);
			#if TEST_HOOKS {
				pool_allocator = {proc = source_batch_pool_allocate, data = session};
			}

			storage := try_source_batch_pool(pool_allocator);
			#if TEST_HOOKS {
				if !storage && session.faults.retry_failed_source_batch_pool {
					storage = try_source_batch_pool(pool_allocator);
				}
			}

			if storage {
				storage_allocator := owner_allocator(session);
				#if TEST_HOOKS {
					storage_allocator = {proc = source_batch_storage_allocate, data = session};
				}

				state_allocator := owner_allocator(session);
				#if TEST_HOOKS {
					state_allocator = {proc = source_batch_state_allocate, data = session};
				}

				revision_allocator := owner_allocator(session);
				#if TEST_HOOKS {
					revision_allocator = {proc = source_batch_revisions_allocate, data = session};
				}

				source_allocator := owner_allocator(session);
				#if TEST_HOOKS {
					source_allocator = {proc = source_batch_source_allocate, data = session};
				}

				source_bytes_allocator := owner_allocator(session);
				#if TEST_HOOKS {
					source_bytes_allocator = {proc = source_batch_source_bytes_allocate, data = session};
				}

				source_identity_allocator := owner_allocator(session);
				#if TEST_HOOKS {
					source_identity_allocator = {proc = source_batch_source_identity_allocate, data = session};
				}

				edit_allocator := owner_allocator(session);
				#if TEST_HOOKS {
					edit_allocator = {proc = source_batch_edit_allocate, data = session};
				}

				state_list_allocator := owner_allocator(session);
				#if TEST_HOOKS {
					state_list_allocator = {proc = source_batch_state_list_allocate, data = session};
				}

				reference_list_allocator := owner_allocator(session);
				#if TEST_HOOKS {
					reference_list_allocator = {proc = source_batch_reference_list_allocate, data = session};
				}

				context_list_allocator := owner_allocator(session);
				#if TEST_HOOKS {
					context_list_allocator = {proc = source_batch_context_list_allocate, data = session};
				}

				path_allocator := owner_allocator(session);
				#if TEST_HOOKS {
					path_allocator = {proc = source_batch_path_allocate, data = session};
				}

				commit_allocator := owner_allocator(session);
				#if TEST_HOOKS {
					commit_allocator = {proc = source_batch_commit_allocate, data = session};
				}

				frontier_allocator := owner_allocator(session);
				#if TEST_HOOKS {
					frontier_allocator = {proc = source_batch_frontier_allocate, data = session};
				}

				metadata_data: Source_Batch_Metadata_Allocation;
				metadata_allocator: Allocator;
				#if TEST_HOOKS {
					metadata_data = {session = session, storage = storage};
					metadata_allocator = {proc = source_batch_metadata_allocate, data = *metadata_data};
				}

				ok, frontier, error = apply_source_batch_with_storage(
					staged,
					batch,
					storage,
					storage_allocator,
					state_allocator,
					revision_allocator,
					source_allocator,
					source_bytes_allocator,
					source_identity_allocator,
					edit_allocator,
					state_list_allocator,
					reference_list_allocator,
					context_list_allocator,
					path_allocator,
					commit_allocator,
					frontier_allocator,
					metadata_allocator,
					*session.source_quota
				);

				if ok && need_transfer {
					if transfer_count > S64_MAX / 2 - 1 {
						ok = false;
					} else {
						capacity := max(8, (transfer_count + 1) * 2);
						prepared, candidate := try_output_array(storage_allocator, capacity, *Pool);
						ok = prepared;
						transfer.data = candidate.data;
						transfer.allocated = candidate.count;
					}

					if !ok {
						error = {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
					}
				}
			} else {
				error = {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
			}

			#if OS == .WINDOWS {
				if ok && store_changes_ok {
					store_node = make_session_store_intent(session, staged, batch, store_changes, xx backing.identity);
				}
			}

			if ok {
				documents := backing.documents;
				for batch.events {
					documents[it_index] = find_document(staged, it.document).document;
				}

				sort_canonical(documents);
				capture_allocator := owner_allocator(session);
				#if TEST_HOOKS {
					capture_allocator = {proc = source_candidate_capture_allocate, data = session};
					if session.capture_all_batch_documents {
						ok, documents = try_output_array(capture_allocator, staged.documents.count, []u8);
						if ok {
							for staged.documents {
								documents[it_index] = it.document;
							}
							sort_canonical(documents);
						}
					}
				}

				#if TEST_HOOKS {
					defer {
						if session.capture_all_batch_documents {
							free(documents.data,, capture_allocator);
						}
					}
				}

				if ok {
					ok, candidate_capture = try_source_candidate_capture(staged, session.identities.session, frontier, documents, capture_allocator);
				}
				if !ok {
					error = {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
				}
			}

			if ok {
				world_allocator := owner_allocator(session);
				#if TEST_HOOKS {
					world_allocator = {proc = source_candidate_world_allocate, data = session};
				}

				ok, candidate_world = try_source_candidate_world_backing(session.identities.session, world_capacity, world_allocator);
				if !ok {
					error = {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
				}
			}

			if ok && candidate_capture.capturable {
				task_allocator := owner_allocator(session);
				#if TEST_HOOKS {
					task_allocator = {proc = source_candidate_task_allocate, data = session};
				}

				ok, candidate_task = try_source_candidate_task_backing(
					session.identities.session,
					xx candidate_world.identity,
					tasks_capacity,
					ready_capacity,
					task_allocator
				);

				if !ok {
					error = {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
				}
			}

			if ok {
				lock(
					*session.gate,
					#code {
						ok, candidate_join = prepare_source_candidate_join_backing(session, candidate_capture.key);
					}
				);
				if !ok {
					error = {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
				}
			}

			if ok {
				output_ok, output = try_output_bytes(allocator, frontier);
			} else {
				staged_error := error;
				error_ok, copied_error := try_output_operation_error(allocator, staged_error);
				#if TEST_HOOKS {
					if !error_ok && session.faults.allow_failed_argument_error {
						copied_error = {code = staged_error.code, rule = staged_error.rule, scope = staged_error.scope};
					}
				}

				free(staged_error.path.data);
				error = copied_error;
			}
		}
	);

	defer finish_source_admission(
		session,
		staged,
		*transfer,
		*frontier,
		*candidate_capture,
		*candidate_world,
		*candidate_task,
		*candidate_join,
		*output,
		*error,
		allocator
	);

	#if OS == .WINDOWS {
		defer {
			if store_node {
				unlock(*session.gate, #code free_session_store_intent(store_node));
			}
		}
	}

	current := validate_session(session, handle);
	#if TEST_HOOKS {
		if !current && session.faults.allow_stale_source_batch_pool {
			current = session;
		}
	}

	if !current {
		give(session, .LIVE_HANDLES, .IN_FLIGHT_OPERATIONS);
		return false, {}, stale(.SESSION), false;
	}


	if session.lifecycle != .OPEN {
		give(session, .LIVE_HANDLES, .IN_FLIGHT_OPERATIONS);
		#if TEST_HOOKS {
			if session.faults.prefer_failed_source_batch_storage && !ok {
				output_error := error;
				error = {};
				return false, {}, output_error, false;
			}
		}


		return false, {}, {code = .SERVICE_CLOSED}, false;
	}


	frontier_current := bytes_equal(batch.expected_frontier, session.provider.accepted_frontier);
	#if TEST_HOOKS {
		frontier_current ||= session.faults.allow_stale_source_batch_storage;
	}

	if !frontier_current {
		give(session, .LIVE_HANDLES, .IN_FLIGHT_OPERATIONS);
		return false, {}, {code = .BASE_MISMATCH, scope = .FRONTIER}, false;
	}


	if !ok {
		give(session, .LIVE_HANDLES, .IN_FLIGHT_OPERATIONS);
		#if TEST_HOOKS {
			if session.faults.retry_failed_source_batch_storage && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED {
				return false, {}, {}, true;
			}
		}


		output_error := error;
		error = {};
		return false, {}, output_error, false;
	}


	#if TEST_HOOKS {
		output_ok ||= session.faults.allow_failed_submit_output;
	}

	if !output_ok {
		give(session, .LIVE_HANDLES, .IN_FLIGHT_OPERATIONS);
		return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}}, false;
	}

	if !registration_backing_ready(session) || !source_operation_backing_ready(session) {
		give(session, .LIVE_HANDLES, .IN_FLIGHT_OPERATIONS);
		return false, {}, {}, true;
	}


	if !source_candidate_join_backing_ready(session, candidate_capture.key, *candidate_join) {
		give(session, .LIVE_HANDLES, .IN_FLIGHT_OPERATIONS);
		return false, {}, {}, true;
	}


	if !find_candidate_world(session, candidate_capture.key) {
		if !source_candidate_world_backing_ready(session, *candidate_world) {
			give(session, .LIVE_HANDLES, .IN_FLIGHT_OPERATIONS);
			return false, {}, {}, true;
		}


		if candidate_capture.capturable && !source_candidate_task_backing_ready(session, *candidate_task) {
			give(session, .LIVE_HANDLES, .IN_FLIGHT_OPERATIONS);
			return false, {}, {}, true;
		}


		if session.identities.world_counter.next == U64_MAX {
			give(session, .LIVE_HANDLES, .IN_FLIGHT_OPERATIONS);
			return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}}, false;
		}
	}


	if session.identities.operation_counter.next == U64_MAX {
		give(session, .LIVE_HANDLES, .IN_FLIGHT_OPERATIONS);
		return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}}, false;
	}


	ok_token, token := issue_token(*session.identities.operation_counter);
	assert(ok_token);
	for 0..7 {
		backing.identity[backing.identity.count - 8 + it] = xx ((token >> (it * 8)) & 0xFF);
	}

	operation := backing.operation;
	operation.* = {
		identity = xx backing.identity,
		kind = .UPDATE,
		registrations = 1,
		update_data = {
			frontier = frontier,
			documents = backing.documents,
		},
	};

	ticket := register(session, .TICKET, {operation = operation});
	budget_pressure: Budget_Pressure;
	for batch.events {
		before := find_document(session.provider, it.document);
		after := find_document(staged, it.document);
		if (
			(after.disk.source && after.disk.source.oversized && (!before || after.disk.source != before.disk.source))
			|| (after.overlay.source && after.overlay.source.oversized && (!before || after.overlay.source != before.overlay.source))
		) {
			budget_pressure = .RETAINED_SOURCE_BYTES;
			break;
		}
	}

	commit_provider_copy(session.provider, staged, *transfer);
	#if OS == .WINDOWS {
		if capture_for_store && enqueue_session_store_intent(session, store_node, operation.identity) {
			store_node = null;
		}
	}
	append_reserved_candidate_entry(*session.operations, operation);
	backing.* = {};
	supersede_obsolete(session);
	start_candidate(session, operation, token, *candidate_capture, *candidate_world, *candidate_task, *candidate_join);
	accepted := Accepted.{ticket = ticket, frontier = output, budget_pressure = budget_pressure};
	frontier = [];
	output = [];
	return true, accepted, {}, false;
}

request_analysis :: (service: *Service, handle: Handle(.SESSION), request: Analysis_Request) -> (ok: bool, accepted: Accepted, error: Operation_Error) {
	// Validate the requested capture against the current session and provider frontier before preparing any ticket or candidate storage:
	call := use_call(service, handle);
	session := validate_session(call, handle);
	if !session {
		return false, {}, stale(.SESSION);
	}


	use_owner_memory(session);

	if request.version != INTERFACE_VERSION {
		return false, {}, {code = .INVALID_VERSION};
	}


	if session.lifecycle != .OPEN {
		return false, {}, {code = .SERVICE_CLOSED};
	}


	if !bytes_equal(request.expected_frontier, session.provider.accepted_frontier) {
		return false, {}, {code = .BASE_MISMATCH, scope = .FRONTIER};
	}


	if !request.documents.count {
		return false, {}, export_argument_error(session, handle, .MISSING, "documents");
	}


	if !within_limit(session.ledger.limits, .CAPTURE_DOCUMENTS, request.documents.count) {
		return false, {}, limit(.CAPTURE_DOCUMENTS);
	}


	for request.documents {
		state := find_document(session.provider, it);
		if !state {
			return false, {}, export_argument_error(session, handle, .INCONSISTENT_BINDING, "documents", it_index);
		}


		for 0..it_index - 1 {
			if bytes_equal(request.documents[it], state.document) {
				return false, {}, export_argument_error(session, handle, .DUPLICATE, "documents", it_index);
			}
		}

	}

	backing: Source_Update_Backing;
	defer finish_source_update_backing(session, *backing);

	documents: [][]u8;
	frontier: []u8;
	allocator := output_allocator();
	output: []u8;
	output_ok := true;
	output_attempted := false;
	defer finish_analysis_receipt(session, *frontier, *documents, *output, allocator);

	preparation_ok := prepare_source_update_backing(session, request.documents.count, *backing);
	documents = backing.documents;
	backing.documents = [];
	if preparation_ok {
		preparation_ok = prepare_analysis_document_backing(session, request, documents, *frontier);
	}

	registration_ok := true;
	operation_ok := true;
	candidate_ok := true;
	capture_prepared := false;
	candidate_snapshot: Analysis_Candidate_Snapshot;
	candidate_capture: Source_Candidate_Capture;
	defer finish_analysis_candidate_capture(session, *candidate_snapshot, *candidate_capture);

	candidate_world: Source_Candidate_World_Backing;
	defer finish_analysis_candidate_world_backing(session, *candidate_world);

	candidate_task: Source_Candidate_Task_Backing;
	defer finish_analysis_candidate_task_backing(session, *candidate_task);

	candidate_join: Source_Candidate_Join_Backing;
	defer finish_analysis_candidate_join_backing(session, *candidate_join);

	while true {
		if !validate_session(session, handle) {
			return false, {}, stale(.SESSION);
		}


		if session.lifecycle != .OPEN {
			return false, {}, {code = .SERVICE_CLOSED};
		}


		frontier_matches := bytes_equal(request.expected_frontier, session.provider.accepted_frontier);
		#if TEST_HOOKS {
			frontier_matches ||= session.faults.skip_analysis_frontier_check;
		}

		if !frontier_matches {
			return false, {}, {code = .BASE_MISMATCH, scope = .FRONTIER};
		}


		#if TEST_HOOKS {
			output_ok ||= session.faults.allow_failed_analysis_output;
		}

		if !preparation_ok || !output_ok || !registration_ok || !operation_ok || !candidate_ok {
			return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		}


		if !output_attempted {
			for request.documents {
				state := find_document(session.provider, it);
				assert(state && state.document.count == documents[it_index].count);
				memcpy(documents[it_index].data, state.document.data, state.document.count);
			}

			memcpy(frontier.data, request.expected_frontier.data, frontier.count);
			sort_canonical(documents);
			output_attempted = true;
			unlock(
				*session.gate,
				#code {
					output_ok, output = try_output_bytes(allocator, frontier);
				}
			);
			continue;
		}


		for Limit_Name.[.LIVE_HANDLES, .IN_FLIGHT_OPERATIONS] {
			if session.ledger.live[it] >= session.ledger.limits.values[it] - session.ledger.reserved[it] {
				return false, {}, limit(it);
			}
		}


		if session.identities.operation_counter.next == U64_MAX {
			return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		}


		if !registration_backing_ready(session) {
			registration_ok = prepare_registration_backing(session);
			continue;
		}


		if !source_operation_backing_ready(session) {
			operation_ok = prepare_source_operation_backing(session);
			continue;
		}


		// Size the capture under the gate, then prepare its backing outside it.
		// Re-enter the admission loop after allocation so the earlier checks are not treated as a reservation:
		if !candidate_snapshot.states.count {
			sized, metadata_count := analysis_candidate_metadata_count(session.provider, documents);
			if !sized {
				return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
			}


			candidate_allocator := owner_allocator(session);
			#if TEST_HOOKS {
				candidate_allocator = {proc = source_candidate_capture_allocate, data = session};
			}

			unlock(
				*session.gate,
				#code {
					candidate_ok, candidate_snapshot = try_analysis_candidate_snapshot(documents.count, metadata_count, candidate_allocator);
				}
			);
			continue;
		}


		// Copy the selection evidence while the provider is stable; derive the candidate capture from that snapshot outside the gate rather than reading mutable provider state there:
		if !capture_prepared {
			stage_analysis_candidate_snapshot(session.provider, documents, *candidate_snapshot);
			capture_prepared = true;
			candidate_allocator := owner_allocator(session);
			#if TEST_HOOKS {
				candidate_allocator = {proc = source_candidate_capture_allocate, data = session};
			}

			unlock(
				*session.gate,
				#code {
					candidate_ok, candidate_capture = try_source_candidate_capture(
						*candidate_snapshot.model,
						session.identities.session,
						frontier,
						documents,
						candidate_allocator
					);
				}
			);
			continue;
		}


		// The capture key determines whether we need storage for a new world and task or can use the existing candidate.
		// Recheck after each unlocked preparation step:
		if !find_candidate_world(session, candidate_capture.key) {
			if session.identities.world_counter.next == U64_MAX {
				return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
			}


			if !candidate_world.world || !source_candidate_world_backing_ready(session, *candidate_world) {
				capacity: s64;
				if session.worlds.count >= session.worlds.allocated {
					capacity = ifx session.worlds.count <= S64_MAX / 2 - 1
						then max(8, (session.worlds.count + 1) * 2)
						else -1;
				}

				world_allocator := owner_allocator(session);
				#if TEST_HOOKS {
					world_allocator = {proc = source_candidate_world_allocate, data = session};
				}

				unlock(
					*session.gate,
					#code {
						free_source_candidate_world_backing(*candidate_world, world_allocator);
						candidate_ok, candidate_world = try_source_candidate_world_backing(session.identities.session, capacity, world_allocator);
					}
				);
				continue;
			}

			if candidate_capture.capturable && (!candidate_task.task || !source_candidate_task_backing_ready(session, *candidate_task)) {
				tasks_capacity := ifx session.tasks.count < session.tasks.allocated
					then 0
					else ifx session.tasks.count <= S64_MAX / 2 - 1
						then max(8, (session.tasks.count + 1) * 2)
						else -1;
				ready_capacity := ifx session.ready.count < session.ready.allocated
					then 0
					else ifx session.ready.count <= S64_MAX / 2 - 1
						then max(8, (session.ready.count + 1) * 2)
						else -1;
				task_allocator := owner_allocator(session);
				#if TEST_HOOKS {
					task_allocator = {proc = source_candidate_task_allocate, data = session};
				}

				unlock(
					*session.gate,
					#code {
						free_source_candidate_task_backing(*candidate_task, task_allocator);
						candidate_ok, candidate_task = try_source_candidate_task_backing(
							session.identities.session,
							xx candidate_world.identity,
							tasks_capacity,
							ready_capacity,
							task_allocator
						);
					}
				);
				continue;
			}
		} else if !source_candidate_join_backing_ready(session, candidate_capture.key, *candidate_join) {
			if candidate_join.task {
				finish_analysis_candidate_join_backing(session, *candidate_join);
				continue;
			}


			candidate_ok, candidate_join = prepare_source_candidate_join_backing(session, candidate_capture.key);
			continue;
		}


		break;
	}


	taken, missing := take(session, .LIVE_HANDLES, .IN_FLIGHT_OPERATIONS);
	if !taken {
		return false, {}, limit(missing);
	}


	ok_token, token := issue_token(*session.identities.operation_counter);
	assert(ok_token);
	for 0..7 {
		backing.identity[backing.identity.count - 8 + it] = xx ((token >> (it * 8)) & 0xFF);
	}

	operation := backing.operation;
	operation.* = {
		identity = xx backing.identity,
		kind = .UPDATE,
		update_data = {
			frontier = frontier,
			documents = documents,
		},
	};
	append_reserved_candidate_entry(*session.operations, operation);
	backing = {};

	// Commit: bind the prepared capture to live source backing before starting or joining work.
	// Only then expose the accepted operation through its ticket registration:
	bind_analysis_candidate_capture(session.provider, documents, *candidate_capture);
	start_candidate(session, operation, token, *candidate_capture, *candidate_world, *candidate_task, *candidate_join);
	ticket := register(session, .TICKET, {operation = operation});
	operation.registrations += 1;
	accepted := Accepted.{ticket = ticket, frontier = output};
	frontier = [];
	documents = [];
	output = [];
	return true, accepted, {};
}

observe_ticket :: (service: *Service, handle: Handle(.TICKET)) -> (ok: bool, observation: Ticket_Observation, error: Operation_Error) {
	call := use_call(service, handle);

	session, registration := lookup_pinned(call, handle);
	if !session {
		return false, {}, stale(.TICKET);
	}


	use_owner_memory(session);

	operation := registration.operation;
	if operation.terminal {
		ok, output, error := export_observation(session, handle, update_observation(operation));
		if !ok {
			return false, {}, error;
		}


		return true, {terminal = true, observation = output}, {};
	}


	if session.lifecycle != .OPEN {
		return false, {}, {code = .SERVICE_CLOSED};
	}


	waiter, error, terminal_winner := new_waiter(session, handle, operation);
	if !waiter.generation {
		if terminal_winner {
			_, current := lookup_pinned(session, handle);
			ok, output, terminal_error := export_observation(session, handle, update_observation(current.operation));
			if !ok {
				return false, {}, terminal_error;
			}


			return true, {terminal = true, observation = output}, {};
		}


		return false, {}, error;
	}


	#if TEST_HOOKS {
		pause_locked(session, .WAITER_ATTACHED);
	}

	return true, {waiter = waiter}, {};
}

acquire_world :: (service: *Service, selector: World_Selector) -> (ok: bool, acquisition: World_Acquisition, error: Operation_Error) {
	owner_service := ifx selector.kind == .HEAD
		then selector.head.session.owner_service
		else ifx selector.update.use_waiter
			then selector.update.waiter.owner_service
			else selector.update.ticket.owner_service;
	owner_token := ifx selector.kind == .HEAD
		then selector.head.session.owner_token
		else ifx selector.update.use_waiter
			then selector.update.waiter.owner_token
			else selector.update.ticket.owner_token;
	call := use_owner(service, owner_service, owner_token);

	if !call {
		return
			false,
			{},
			stale(
				ifx selector.kind == .HEAD
					then .SESSION
					else ifx selector.update.use_waiter
						then .WAITER
						else .TICKET
			);
	}


	use_owner_memory(call);

	if selector.kind == .HEAD {
		session := validate_session(call, selector.head.session);
		if !session {
			return false, {}, stale(.SESSION);
		}


		if !bytes_equal(selector.head.workspace, session.workspace) {
			return false, {}, export_argument_error(session, selector.head.session, .INCONSISTENT_BINDING, "workspace");
		}


		head := session.head;
		if head && bytes_equal(head.frontier, selector.head.expected_frontier) {
			ok, acquisition, error := acquire_world_handle(session, selector.head.session, head);
			return ok, acquisition, error;
		}


		for session.operations {
			if it.kind == .UPDATE && !it.terminal && bytes_equal(it.update_data.frontier, selector.head.expected_frontier) {
				ok, acquisition, error := export_world_observation(session, selector.head.session, pending_observation(it), it);
				return ok, acquisition, error;
			}
		}


		if head {
			ok, frontier, error := export_bytes(session, selector.head.session, head.frontier, head);
			if !ok {
				return false, {}, error;
			}


			return true, {kind = .UNAVAILABLE, unavailable = .FRONTIER_MISMATCH, published_frontier = frontier}, {};
		}


		return true, {kind = .UNAVAILABLE, unavailable = .NO_HEAD}, {};
	}


	session: *Session;
	registration: *Registration;
	observation: Observation;
	if selector.update.use_waiter {
		session, registration = lookup_pinned(call, selector.update.waiter);
		if !session || registration.operation.kind != .UPDATE {
			return false, {}, stale(.WAITER);
		}


		observation = waiter_observation(session, registration);
	} else {
		session, registration = lookup_pinned(call, selector.update.ticket);
		if !session {
			return false, {}, stale(.TICKET);
		}


		observation = ifx registration.operation.terminal
			then update_observation(registration.operation)
			else pending_observation(registration.operation);
	}


	operation := registration.operation;
	if observation.kind == .PENDING || observation.update.kind != .PUBLISHED {
		if selector.update.use_waiter {
			ok, acquisition, error := export_world_observation(session, selector.update.waiter, observation, operation);
			return ok, acquisition, error;
		}


		ok, acquisition, error := export_world_observation(session, selector.update.ticket, observation, operation);
		return ok, acquisition, error;
	}


	if selector.update.use_waiter {
		ok, acquisition, error := acquire_world_handle(session, selector.update.waiter, operation.world);
		return ok, acquisition, error;
	}


	ok, acquisition, error := acquire_world_handle(session, selector.update.ticket, operation.world);
	return ok, acquisition, error;
}

query :: (service: *Service, request: Query_Request) -> (ok: bool, started: Query_Start, error: Operation_Error) {
	if request.version != INTERFACE_VERSION {
		return false, {}, {code = .INVALID_VERSION};
	}


	call := use_call(service, request.world);

	session, registration := lookup_pinned(call, request.world);
	if !session {
		return false, {}, stale(.WORLD);
	}


	use_owner_memory(session);

	if session.lifecycle != .OPEN {
		return false, {}, {code = .SERVICE_CLOSED};
	}


	world := registration.world;
	supported := query_kind_supported(request.kind);
	member := -1;
	for world.members {
		if bytes_equal(it.document, request.document) {
			member = it_index;
		}
	}

	if (
		member >= 0
		&& supported
		&& world.members[member].state == .PRESENT
		&& (request.kind != .SYNTAX_DIAGNOSTICS || world.syntax[member].diagnostics)
	) {
		ok, started, error := start_immediate_result(session, request.world, world, member, request.kind);
		return ok, started, error;
	}


	// Every query gets its own operation identity, even when it is answered at once or shares a task.
	pending := member >= 0
		&& supported
		&& world.members[member].state == .PRESENT
		&& bytes_equal(world.frontier, session.provider.accepted_frontier);
	backing: Source_Update_Backing;
	world.references += 1;

	defer {
		release_world(session, world);
	}

	defer {
		if backing.operation || backing.identity.data {
			finish_query_operation_backing(session, *backing);
		}
	}

	task_backing: Source_Candidate_Task_Backing;
	defer {
		if pending {
			finish_analysis_candidate_task_backing(session, *task_backing);
		}
	}

	join_backing: Source_Candidate_Join_Backing;
	defer {
		if pending {
			finish_analysis_candidate_join_backing(session, *join_backing);
		}
	}

	prepared := false;
	backing_ok := true;
	while pending {
		if !lookup_pinned(session, request.world) {
			return false, {}, stale(.WORLD);
		}


		if session.lifecycle != .OPEN {
			return false, {}, {code = .SERVICE_CLOSED};
		}


		if !bytes_equal(world.frontier, session.provider.accepted_frontier) {
			break;
		}


		if !backing_ok || session.identities.operation_counter.next == U64_MAX {
			return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		}


		for Limit_Name.[.IN_FLIGHT_OPERATIONS, .LIVE_HANDLES, .PENDING_REGISTRATIONS, .COMPLETION_RECORDS] {
			if session.ledger.live[it] >= session.ledger.limits.values[it] - session.ledger.reserved[it] {
				return false, {}, limit(it);
			}
		}

		if !prepared {
			prepared = true;
			backing_ok = prepare_source_update_backing(session, 0, *backing);
			continue;
		}


		if !source_operation_backing_ready(session) {
			backing_ok = prepare_source_operation_backing(session);
			continue;
		}


		if !task_backing.key.data {
			backing_ok = prepare_query_task_key(session, world, member, *task_backing);
			continue;
		}


		if !query_task_backing_ready(session, *task_backing, *join_backing) {
			backing_ok = prepare_query_task_backing(session, *task_backing, *join_backing);
			continue;
		}


		break;
	}


	identity: Operation_ID;
	if !pending || !bytes_equal(world.frontier, session.provider.accepted_frontier) {
		if session.identities.operation_counter.next == U64_MAX {
			return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		}


		if !backing.identity.data {
			prepared := prepare_query_operation_identity(session, *backing);
			if !lookup_pinned(session, request.world) {
				return false, {}, stale(.WORLD);
			}


			if session.lifecycle != .OPEN {
				return false, {}, {code = .SERVICE_CLOSED};
			}


			if !prepared {
				return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
			}
		}


		ok, token := issue_token(*session.identities.operation_counter);
		if !ok {
			return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		}


		for 0..7 {
			backing.identity[backing.identity.count - 8 + it] = xx ((token >> (it * 8)) & 0xFF);
		}

		identity = xx backing.identity;
	}


	if !supported {
		unsupported := Observation.{
			kind = .QUERY,
			operation_identity = identity,
			world_identity = world.identity,
			document = request.document,
			query_kind = request.kind,
			query = {
				kind = .UNSUPPORTED,
				unsupported = request.kind
			},
		};
		if member >= 0 {
			unsupported.document = world.members[member].document;
			unsupported.context_identity = world.members[member].context_identity;
		}

		exported, output, error := export_query_terminal(session, request.world, unsupported);
		return exported, output, error;
	}


	// A document this world never captured is unavailable, never read from current source.
	if member < 0 {
		uncaptured := Observation.{
			kind = .QUERY,
			operation_identity = identity,
			world_identity = world.identity,
			document = request.document,
			query_kind = request.kind,
			query = {kind = .UNAVAILABLE, unavailable = .NOT_CAPTURED},
		};
		exported, output, error := export_query_terminal(session, request.world, uncaptured);
		return exported, output, error;
	}


	terminal := Query_Terminal.{kind = .UNSUPPORTED};
	immediate := query_observation(identity, world, member, request.kind, terminal);
	if world.members[member].state != .PRESENT {
		immediate.query = {kind = .UNAVAILABLE, unavailable = .SOURCE_ABSENT};
		exported, output, error := export_query_terminal(session, request.world, immediate);
		return exported, output, error;
	}


	// An obsolete world can still serve published results but never starts fresh work.
	if !bytes_equal(world.frontier, session.provider.accepted_frontier) {
		immediate.query = {kind = .CANCELLED, cancellation = .WORLD_SUPERSEDED};
		exported, output, error := export_query_terminal(session, request.world, immediate);
		return exported, output, error;
	}


	operation := backing.operation;
	operation.* = {
		kind = .QUERY,
		world = world,
		query_data = {
			member = member,
			query_kind = request.kind,
		},
	};

	world.references += 1;
	waiter, error, terminal_winner := new_waiter(session, request.world, operation, *task_backing, *join_backing);
	if !waiter.generation {
		release_world(session, world);
		if !terminal_winner {
			return false, {}, error;
		}
	}


	issued, token := issue_token(*session.identities.operation_counter);
	assert(!waiter.generation || issued);
	if !issued {
		return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	}


	for 0..7 {
		backing.identity[backing.identity.count - 8 + it] = xx ((token >> (it * 8)) & 0xFF);
	}

	operation.identity = xx backing.identity;
	if terminal_winner {
		immediate.operation_identity = operation.identity;
		immediate.query = {kind = .CANCELLED, cancellation = .WORLD_SUPERSEDED};
		exported, output, terminal_error := export_query_terminal(session, request.world, immediate);
		return exported, output, terminal_error;
	}


	backing.operation = null;
	backing.identity = [];
	append_reserved_candidate_entry(*session.operations, operation);
	key := task_backing.key;
	task := find_query_task(session, key);
	if !task {
		assert(query_new_task_backing_ready(session, *task_backing));
		allocator := owner_allocator(session);
		adopt_source_candidate_task_list(*session.tasks, *task_backing.tasks, allocator);
		adopt_source_candidate_task_list(*session.ready, *task_backing.ready, allocator);
		operations: [..]*Operation;
		operations.data = task_backing.operations.data;
		operations.allocated = task_backing.operations.count;
		operations.allocator = allocator;
		task = adopt_task_slot(
			session,
			*task_backing,
			{
				kind = .QUERY_PAYLOAD,
				key = key,
				world = world,
				member = member,
				attempt = token,
				operations = operations,
			}
		);

		world.references += 1;
		append_reserved_candidate_entry(*session.ready, task);
	} else if task.operations.count >= task.operations.allocated {
		assert(join_backing.task == task && join_backing.operations.count > task.operations.count);
		adopt_source_candidate_join_backing(session, *join_backing);
	}

	append_reserved_candidate_entry(*task.operations, operation);
	operation.query_data.task = task;
	return true, {kind = .PENDING, waiter = waiter}, {};
}

poll :: (service: *Service, handle: Handle($K)) -> (ok: bool, observation: Observation, error: Operation_Error) {
	#assert K == .TICKET || K == .WAITER || K == .SHUTDOWN;
	call := use_call(service, handle);
	if !call {
		return false, {}, stale(K);
	}


	use_owner_memory(call);

	ok, observation, error := poll_pinned(call, handle);
	if !ok {
		return false, {}, error;
	}


	ok, observation, error = export_observation(call, handle, observation);
	return ok, observation, error;
}

#scope_module

poll_pinned :: (call: *Session, handle: Handle($K)) -> bool, Observation, Operation_Error {
	session, registration := lookup_pinned(call, handle);
	if !session {
		return false, {}, stale(K);
	}


	#if K == .TICKET {
		operation := registration.operation;
		return
			true,
			ifx operation.terminal
				then update_observation(operation)
				else pending_observation(operation),
			{};
	} else #if K == .WAITER {
		return true, waiter_observation(session, registration), {};
	} else {
		return true, shutdown_observation(session), {};
	}
}

#scope_export

// Determines how completion evidence is delivered to the observer of an operation.
Delivery :: enum u8 {
	PUBLISHED;	// The mailbox output became observable.
	FAILED;		// An accepted delivery reported a terminal failure.
	DISCARDED;	// A returned output was no longer eligible for publication.
	REJECTED;	// The delivery could not be accepted for this task attempt.
}

// Native waits release the state gate atomically; deterministic tests retain the stepped clock.
wait :: (service: *Service, handle: Handle($K), deadline: Deadline) -> (ok: bool, waited: Wait_Observation, error: Operation_Error) {
	#assert K == .TICKET || K == .WAITER || K == .SHUTDOWN;
	session := use_call(service, handle);

	if !session {
		return false, {}, stale(K);
	}


	use_owner_memory(session);

	if !bytes_equal(deadline.clock_identity, service.clock_identity) {
		return false, {}, export_argument_error(session, handle, .INCONSISTENT_BINDING, "deadline", nested_field = "clock_identity");
	}


	ok, observation, error := poll_pinned(session, handle);
	while ok && !is_terminal(observation) {
		if session.threaded {
			#if TEST_HOOKS {
				if session.pauses[Test_Boundary.WAIT_ARMING].enabled {
					pause_locked(session, .WAIT_ARMING);
					if !session.faults.skip_wait_arming_repoll {
						ok, observation, error = poll_pinned(session, handle);
						continue;
					}
				}
			}


			now := monotonic_now(service);
			#if TEST_HOOKS {
				if session.faults.step_wait_clock {
					now = session.faults.wait_clock_ns;
					session.faults.wait_clock_ns += 1;
				}
			}
			if now >= deadline.nanoseconds {
				break;
			}


			#if TEST_HOOKS {
				pause := *session.pauses[Test_Boundary.WAIT_SLEEP];
				if pause.enabled {
					pause.enabled = false;
					signal(*pause.arrived);
				}
			}

			wait_changed(session, deadline.nanoseconds - now);
		} else {
			if session.now >= deadline.nanoseconds {
				break;
			}


			mailbox := dispatch_task(session);
			if !mailbox {
				session.now = deadline.nanoseconds;
				break;
			}

			deliver_mailbox(session, mailbox);
		}

		ok, observation, error = poll_pinned(session, handle);
	}

	if !ok {
		return false, {}, error;
	}


	ok, observation, error = export_observation(session, handle, observation);
	if !ok {
		return false, {}, error;
	}


	return true, {timed_out = !is_terminal(observation), observation = observation}, {};
}

acquire_result :: (service: *Service, handle: Handle(.WAITER)) -> (ok: bool, acquisition: Result_Acquisition, error: Operation_Error) {
	call := use_call(service, handle);

	session, registration := lookup_pinned(call, handle);
	if !session || registration.operation.kind != .QUERY {
		return false, {}, stale(.WAITER);
	}


	use_owner_memory(session);

	observation := waiter_observation(session, registration);
	if observation.kind == .PENDING {
		ok, output, error := export_observation(session, handle, observation);
		if !ok {
			return false, {}, error;
		}


		return true, {kind = .PENDING, observation = output}, {};
	}


	if observation.query.kind != .AVAILABLE {
		ok, output, error := export_observation(session, handle, observation);
		if !ok {
			return false, {}, error;
		}


		return true, {kind = .TERMINAL, observation = output}, {};
	}


	result := registration.operation.query_data.result;
	result.references += 1;
	admitted := false;
	defer {
		if !admitted {
			release_result(session, result);
		}
	}

	while !registration_backing_ready(session) {
		if session.ledger.live[Limit_Name.LIVE_HANDLES] >= session.ledger.limits.values[Limit_Name.LIVE_HANDLES] - session.ledger.reserved[Limit_Name.LIVE_HANDLES] {
			return false, {}, limit(.LIVE_HANDLES);
		}


		backing_ok := prepare_registration_backing(session);
		current := lookup_pinned(session, handle);
		#if TEST_HOOKS {
			if !current && session.faults.allow_stale_result_registration {
				current = session;
			}
		}

		if !current {
			return false, {}, stale(.WAITER);
		}


		if !backing_ok {
			#if TEST_HOOKS {
				if session.faults.retry_failed_result_registration {
					continue;
				}
			}


			return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		}
	}


	if !take(session, .LIVE_HANDLES) {
		return false, {}, limit(.LIVE_HANDLES);
	}


	admitted = true;
	return true, {kind = .ACQUIRED, result = register(session, .RESULT, {result = result})}, {};
}

cancel_waiter :: (service: *Service, handle: Handle(.WAITER)) -> (ok: bool, outcome: Cancel_Outcome, error: Operation_Error) {
	call := use_call(service, handle);

	if !call {
		return false, {}, stale(.WAITER);
	}


	use_owner_memory(call);

	while true {
		session, registration := lookup_pinned(call, handle);
		if !session {
			return false, {}, stale(.WAITER);
		}


		if registration.terminal {
			ok, output, error := export_observation(session, handle, registration.observation);
			if !ok {
				return false, {}, error;
			}


			#if TEST_HOOKS {
				if session.faults.report_caller_after_completion && output.kind == .QUERY {
					output.query.kind = .CANCELLED;
					output.query.cancellation = .CALLER;
					return true, {observation = output}, {};
				}
			}


			return true, {already_terminal = true, observation = output}, {};
		}


		operation := registration.operation;
		observation: Observation;
		if operation.kind == .QUERY {
			observation = query_observation(
				operation.identity,
				operation.world,
				operation.query_data.member,
				operation.query_data.query_kind,
				{kind = .CANCELLED, cancellation = .CALLER}
			);
		} else {
			observation = pending_observation(operation);
			observation.kind = .UPDATE;
			observation.provider_frontier = operation.update_data.frontier;
			observation.documents = operation.update_data.documents;
			observation.update = {kind = .CANCELLED, cancellation = .CALLER};
		}

		#if TEST_HOOKS {
			if session.faults.cancel_before_output {
				if operation.kind == .QUERY {
					finish_query(session, operation, observation.query);
				} else {
					resolve_waiter(session, operation, handle.slot, observation);
				}
			}
		}

		ok, output, error := export_observation(session, handle, observation, waiter_operation = operation);
		if !ok {
			return false, {}, error;
		}


		registration = session.registrations[handle.slot];
		if registration.terminal {
			unlock(
				*session.gate,
				#code {
					free_observation(*output,, output_allocator());
				}
			);

			continue;
		}


		operation = registration.operation;
		if operation.kind == .QUERY {
			finish_query(session, operation, output.query);
		} else {
			resolve_waiter(session, operation, handle.slot, output);
		}

		return true, {observation = output}, {};
	}
}

drain_completions :: (service: *Service, handle: Handle(.SESSION), maximum: u64) -> (ok: bool, records: []Completion_Record, error: Operation_Error) {
	call := use_call(service, handle);

	session := validate_session(call, handle);
	if !session {
		return false, [], stale(.SESSION);
	}


	use_owner_memory(session);

	if maximum > xx session.ledger.limits.values[Limit_Name.ELEMENTS_PER_LIST] {
		return false, [], export_argument_error(session, handle, .OUT_OF_RANGE, "maximum");
	}


	owner := owner_allocator(session);
	storage: Description_Storage;
	snapshots: []Completion_Record;
	allocator := output_allocator();
	records: []Completion_Record;
	returned: s64;
	defer {
		release_drain_copies(session, storage.bytes, records, returned, allocator);
	}

	while true {
		ready: s64;
		for session.completions {
			if ready == xx maximum {
				break;
			}


			registration := live_registration(session, it);
			if registration && !registration.delivered {
				ready += 1;
			}
		}

		storage.used = 0;
		snapshot_ok := fill_drain_snapshot(session, ready, *storage, measuring = true);
		if !snapshot_ok {
			return false, [], {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		}


		required := storage.used;
		if required <= storage.bytes.count {
			storage.used = 0;
			snapshot_ok, snapshots = fill_drain_snapshot(session, ready, *storage);
			assert(snapshot_ok && storage.used == required);
			break;
		}


		unlock(
			*session.gate,
			#code {
				free(storage.bytes.data,, owner);
				snapshot_ok, storage.bytes = try_output_array(owner, required, u8);
			}
		);

		if !validate_session(session, handle) {
			return false, [], stale(.SESSION);
		}


		if !snapshot_ok {
			return false, [], {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		}
	}

	ok: bool;
	keep_failed_snapshot := false;
	#if TEST_HOOKS {
		keep_failed_snapshot = session.faults.consume_failed_drain;
	}

	unlock(
		*session.gate,
		#code {
			ok, records = try_output_records(allocator, snapshots);
			if ok || !keep_failed_snapshot {
				free(storage.bytes.data,, owner);
				storage.bytes = [];
			}
		}
	);

	if !validate_session(session, handle) {
		return false, [], stale(.SESSION);
	}


	if !ok {
		#if TEST_HOOKS {
			if keep_failed_snapshot {
				for snapshots {
					registration := live_registration(session, {slot = it.registration.slot, generation = it.registration.generation});
					if registration && !registration.delivered {
						registration.delivered = true;
						give(session, .COMPLETION_RECORDS);
					}
				}
			}
		}

		return false, [], {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	}

	count := 0;
	for records {
		reference := Slot_Reference.{slot = it.registration.slot, generation = it.registration.generation};
		registration := live_registration(session, reference);
		if !registration || registration.delivered {
			#if TEST_HOOKS {
				if session.faults.allow_stale_drain_output {
					records[count], records[it_index] = records[it_index], records[count];
					count += 1;
					continue;
				}
			}


			continue;
		}


		records[count], records[it_index] = records[it_index], records[count];
		count += 1;
		registration.delivered = true;
		give(session, .COMPLETION_RECORDS);
	}

	for session.completions {
		registration := live_registration(session, it);
		if !registration || registration.delivered {
			remove it;
		}
	}

	if !count {
		return true, [], {};
	}

	returned = count;
	return true, {data = records.data, count = count}, {};
}

fill_drain_snapshot :: (
	session: *Session,
	ready: s64,
	storage: *Description_Storage,
	measuring := false
) -> (ok: bool, snapshots: []Completion_Record) {
	if !ready {
		return true, [];
	}


	scratch := Allocator.{proc = description_storage_allocate, data = storage};
	snapshots: []Completion_Record;
	if measuring {
		if ready > S64_MAX / size_of(Completion_Record) || reserve_description_storage(storage, ready * size_of(Completion_Record)) < 0 {
			return false, [];
		}
	} else {
		allocated: bool;
		allocated, snapshots = try_output_array(scratch, ready, Completion_Record);
		if !allocated {
			return false, [];
		}
	}


	filled: s64;
	for session.completions {
		if filled == ready {
			break;
		}


		registration := live_registration(session, it);
		if !registration || registration.delivered {
			continue;
		}


		ok, observation := try_output_observation(scratch, registration.observation, ifx measuring then storage);
		if !ok {
			return false, [];
		}


		if !measuring {
			snapshots[filled] = {
				registration = {
					session = session.identities.session,
					slot = it.slot,
					generation = it.generation,
					owner_service = session.service,
					owner_token = session.registry.owner_token,
				},
				observation = observation,
			};
		}

		filled += 1;
	}


	return true, snapshots;
}

retain :: (service: *Service, handle: Handle($K)) -> (ok: bool, retained: Handle(K), error: Operation_Error) {
	#assert K == .WORLD || K == .RESULT;
	call := use_call(service, handle);

	session, registration := lookup_pinned(call, handle);
	if !session {
		return false, {}, stale(K);
	}


	use_owner_memory(session);

	while !registration_backing_ready(session) {
		if session.ledger.live[Limit_Name.LIVE_HANDLES] >= session.ledger.limits.values[Limit_Name.LIVE_HANDLES] - session.ledger.reserved[Limit_Name.LIVE_HANDLES] {
			return false, {}, limit(.LIVE_HANDLES);
		}


		backing_ok := prepare_registration_backing(session);
		session, registration = lookup_pinned(call, handle);
		#if TEST_HOOKS {
			if !session && call.faults.allow_stale_retain_registration {
				session = call;
				registration = session.registrations[handle.slot];
			}
		}

		if !session {
			return false, {}, stale(K);
		}


		if !backing_ok {
			return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		}
	}


	if !take(session, .LIVE_HANDLES) {
		return false, {}, limit(.LIVE_HANDLES);
	}


	#if K == .WORLD {
		registration.world.references += 1;
		return true, register(session, .WORLD, {world = registration.world}), {};
	} else {
		registration.result.references += 1;
		return true, register(session, .RESULT, {result = registration.result}), {};
	}
}

release :: (service: *Service, handle: Handle($K)) -> bool, Operation_Error {
	call := use_call(service, handle);

	session, registration := lookup_pinned(call, handle);
	if !session {
		return false, stale(K);
	}


	use_owner_memory(session);

	observation_backing: Observation;
	defer {
		if observation_backing.operation_identity.data {
			finish_waiter_observation_backing(session, *observation_backing);
		}
	}

	#if K == .SESSION {
		stopped := session.lifecycle == .STOPPED;
		#if TEST_HOOKS {
			stopped ||= session.faults.allow_active_session_release;
		}

		if !stopped {
			return false, {code = .ACTIVE_SESSION};
		}


		session.session_released = true;
		if session.head {
			release_world(session, session.head);
			session.head = null;
		}

		for session.provider.documents {
			if it.disk.source {
				retire_source(session, it.disk.source);
				it.disk.source = null;
			}

			if it.has_overlay && it.overlay.source {
				retire_source(session, it.overlay.source);
				it.overlay.source = null;
				it.has_overlay = false;
			}
		}
	} else #if K == .WORLD {
		release_world(session, registration.world);
	} else #if K == .RESULT {
		release_result(session, registration.result);
	} else #if K == .TICKET {
		registration.operation.registrations -= 1;
		reap(session, registration.operation);
	} else #if K == .WAITER {
		operation := registration.operation;
		if !registration.terminal {
			// Releasing a pending waiter detaches its interest; a query waiter is its operation's only consumer.
			if operation.kind == .QUERY {
				finish_query(session, operation, {kind = .CANCELLED, cancellation = .CALLER}, notify = false);
			} else {
				detach_waiter(session, operation, handle.slot);
				give(session, .PENDING_REGISTRATIONS);
			}
		}

		if !registration.delivered {
			give(session, .COMPLETION_RECORDS);
		}

		if registration.observation_pins {
			registration.observation_pins.retired = true;
		} else {
			observation_backing = registration.observation;
		}

		operation.registrations -= 1;
		reap(session, operation);
	} else #if K == .SHUTDOWN {
		registration.operation.registrations -= 1;
	}

	registration.* = {};
	release_handle(*session.registry, handle);
	give(session, .LIVE_HANDLES);
	maybe_destroy(session);
	return true, {};
}

request_shutdown :: (service: *Service, handle: Handle(.SESSION)) -> (ok: bool, shutdown: Handle(.SHUTDOWN), error: Operation_Error) {
	call := use_call(service, handle);

	session := validate_session(call, handle);
	if !session {
		return false, {}, stale(.SESSION);
	}


	use_owner_memory(session);

	if session.shutdown {
		while !registration_backing_ready(session) {
			if (
				session.ledger.live[Limit_Name.LIVE_HANDLES] >= session.ledger.limits.values[Limit_Name.LIVE_HANDLES]
					- session.ledger.reserved[Limit_Name.LIVE_HANDLES]
			) {
				return false, {}, limit(.LIVE_HANDLES);
			}


			backing_ok := prepare_registration_backing(session);
			session = validate_session(call, handle);
			#if TEST_HOOKS {
				if !session && call.faults.allow_stale_shutdown_registration {
					session = call;
				}
			}

			if !session {
				return false, {}, stale(.SESSION);
			}


			if !backing_ok {
				return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
			}
		}


		if !take(session, .LIVE_HANDLES) {
			return false, {}, limit(.LIVE_HANDLES);
		}


		session.shutdown.registrations += 1;
		return true, register(session, .SHUTDOWN, {operation = session.shutdown}), {};
	}


	// The first request uses the slot and operation reserved at open, so it succeeds even at full capacity.
	#if TEST_HOOKS {
		if session.faults.shutdown_from_ordinary_capacity && !take(session, .LIVE_HANDLES) {
			return false, {}, limit(.LIVE_HANDLES);
		}
	}


	identity_ok: bool;
	identity: Operation_ID;
	#if TEST_HOOKS {
		if session.faults.allocate_shutdown_backing {
			identity_ok, identity = issue_operation(*session.identities);
		} else {
			identity_ok, identity = issue_shutdown_identity(session);
		}
	} else {
		identity_ok, identity = issue_shutdown_identity(session);
	}

	if !identity_ok {
		return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	}


	commit_reserved(*session.ledger, .LIVE_HANDLES, 1);
	operation := session.shutdown_control;
	operation.identity = identity;
	operation.kind = .SHUTDOWN;
	operation.registrations = 1;
	session.shutdown = operation;
	shutdown_handle := session.shutdown_registration;
	#if TEST_HOOKS {
		if session.faults.allocate_shutdown_backing {
			shutdown_handle = register(session, .SHUTDOWN, {operation = operation}, allow_unprepared = true);
		} else {
			session.registry.slots[shutdown_handle.slot].live = true;
			session.registrations[shutdown_handle.slot].* = {kind = .SHUTDOWN, operation = operation};
		}
	} else {
		session.registry.slots[shutdown_handle.slot].live = true;
		session.registrations[shutdown_handle.slot].* = {kind = .SHUTDOWN, operation = operation};
	}

	session.lifecycle = .QUIESCING;
	for session.operations {
		if it.terminal {
			continue;
		}


		if it.kind == .UPDATE {
			finish_update(session, it, {kind = .CANCELLED, cancellation = .SHUTDOWN});
		} else {
			finish_query(session, it, {kind = .CANCELLED, cancellation = .SHUTDOWN});
		}
	}

	for session.tasks {
		stop_task(session, it);
	}

	session.lifecycle = .DRAINING;
	check_stopped(session);
	reap_all(session);
	return true, shutdown_handle, {};
}

read_world :: (service: *Service, handle: Handle(.WORLD)) -> bool, *World, Operation_Error {
	call := use_call(service, handle);

	session, registration := lookup_pinned(call, handle);
	if !session {
		return false, null, stale(.WORLD);
	}


	return true, registration.world, {};
}

read_result :: (service: *Service, handle: Handle(.RESULT)) -> (ok: bool, description: Result_Description, error: Operation_Error) {
	call := use_call(service, handle);

	session, registration := lookup_pinned(call, handle);
	if !session {
		return false, {}, stale(.RESULT);
	}


	result := registration.result;
	world := result.world;
	member := world.members[result.member];
	syntax := world.syntax[result.member];
	description := Result_Description.{
		result_identity = result.identity,
		world_identity = world.identity,
		document = member.document,
		source_revision = member.source.revision,
		context_identity = member.context_identity,
		kind = result.kind,
		diagnostics_status = syntax.status,
		backing = syntax.snapshot,
	};
	if result.kind == {
		case .SYNTAX_SNAPSHOT;
			description.snapshot = syntax.snapshot;

		case .SYNTAX_DIAGNOSTICS;
			description.diagnostics = syntax.diagnostics;

		case .SYNTAX_DECLARATION_INDEX;
			description.index = syntax.index;
	}

	return true, description, {};
}

read_source :: (service: *Service, handle: Handle(.RESULT), start_byte: u64, end_byte: u64) -> bool, []u8, Operation_Error {
	call := use_call(service, handle);

	session, registration := lookup_pinned(call, handle);
	if !session {
		return false, [], stale(.RESULT);
	}


	use_owner_memory(session);

	bytes := registration.result.world.members[registration.result.member].source.bytes;
	if start_byte > end_byte || end_byte > xx bytes.count {
		return false, [], export_argument_error(session, handle, .OUT_OF_RANGE, "end_byte");
	}


	return true, {count = xx (end_byte - start_byte), data = bytes.data + start_byte}, {};
}

// The three resolvers borrow from the result's protected syntax backing, whatever the query kind.
resolve_node :: (service: *Service, handle: Handle(.RESULT), node_id: u64) -> bool, *Node_Record, Operation_Error {
	call := use_call(service, handle);
	session, registration := lookup_pinned(call, handle);
	if !session {
		return false, null, stale(.RESULT);
	}


	use_owner_memory(session);

	result := registration.result;
	snapshot := result.world.syntax[result.member].snapshot;
	if node_id >= xx snapshot.nodes.count {
		return false, null, export_argument_error(session, handle, .OUT_OF_RANGE, "node_id");
	}


	return true, *snapshot.nodes[node_id], {};
}

resolve_token :: (service: *Service, handle: Handle(.RESULT), token_id: u64) -> bool, *Token_Record, Operation_Error {
	call := use_call(service, handle);
	session, registration := lookup_pinned(call, handle);
	if !session {
		return false, null, stale(.RESULT);
	}


	use_owner_memory(session);

	result := registration.result;
	snapshot := result.world.syntax[result.member].snapshot;
	if token_id >= xx snapshot.tokens.count {
		return false, null, export_argument_error(session, handle, .OUT_OF_RANGE, "token_id");
	}


	return true, *snapshot.tokens[token_id], {};
}

resolve_recovery :: (service: *Service, handle: Handle(.RESULT), recovery_id: u64) -> bool, *Recovery_Observation, Operation_Error {
	call := use_call(service, handle);
	session, registration := lookup_pinned(call, handle);
	if !session {
		return false, null, stale(.RESULT);
	}


	use_owner_memory(session);

	result := registration.result;
	snapshot := result.world.syntax[result.member].snapshot;
	if recovery_id >= xx snapshot.recoveries.count {
		return false, null, export_argument_error(session, handle, .OUT_OF_RANGE, "recovery_id");
	}


	return true, *snapshot.recoveries[recovery_id], {};
}

// Releases an observation copy returned by this module; copies made under `,, temp` need no release.
free_observation :: (observation: *Observation) {
	free(observation.operation_identity.data);
	free(observation.provider_frontier.data);
	for observation.documents {
		free(it.data);
	}

	array_free(observation.documents);
	free(observation.update.world_identity.data);
	free(observation.update.successor.data);
	free(observation.world_identity.data);
	free(observation.document.data);
	free(observation.context_identity.data);
	free(observation.query.result_identity.data);
	observation.* = {};
}

// Compiled only for `TEST_HOOKS`: tests choose when the step executor dispatches and delivers, and may inspect session state.
#if TEST_HOOKS {
	// Identifies coordinator transition points at which tests can control interleavings.
	Test_Boundary :: enum {
		CLEANUP;			// The worker is processing retired resources.
		SOURCE_STAGING;		// Captured source is being staged for use.
		SELECTED;			// Work has been selected for dispatch.
		PARSED;				// The parser returned its output.
		PARSE_TAIL_DONE;	// Work following the parser call has finished.
		PUBLICATION;		// The candidate is at the publication boundary.
		QUERY_RESULT;		// Query output has been materialised.
		WAITER_ATTACHED;	// The waiter registration has been attached.
		WAIT_ARMING;		// The wait is preparing to observe a notification.
		WAIT_SLEEP;			// The wait is entering its blocking path.
	}

	// Holds one test-controlled pause so the harness can overlap a competing action with a transition.
	Test_Pause :: struct {
		// == One-shot worker and trace barriers ==
		// Armed by `arm_pause`, cleared at the boundary; worker interleaving and native trace tests:
		enabled: bool;
		// Signalled on arrival with the session gate released; `await_pause` lets those tests observe the boundary:
		arrived: Semaphore;
		// Waited on at the boundary; `resume_pause` releases the worker after the test's intervening action:
		proceed: Semaphore;
	}

	// Per-session instrumentation, compiled only with `TEST_HOOKS`; zero initialization preserves normal behaviour.
	// Boolean controls deliberately remove safeguards so the corresponding tests can detect their loss.
	// Allocation hooks run before owner-delegated `ALLOCATE`/`RESIZE`; returning false rejects the request.
	// Cleanup hooks run before owner-delegated `FREE`; their return value is ignored.
	// Each `*_data` field is borrowed opaque callback state, not owned or freed by the service.
	// Callbacks may inject failures or reenter the service at the allocator boundary; they are not payload options.
	// Test categories below refer to `service_worker_test.jai` unless another suite is named:
	// - source admission = `test_source_registration_failures`, `test_source_registration_failure_control`,
	//    `test_source_registration_interleavings`, `test_source_registration_quota`, `test_source_registration_receipt_retry`.
	// - construction = `test_source_batch_storage_admission`, `test_source_batch_pool_cleanup`,
	//    `test_source_registration_failures`, `test_source_registration_receipt_retry` (isolated backing modes).
	// - storage = `test_source_batch_storage_admission`, `test_source_batch_storage_cleanup`,
	//    `test_source_registration_receipt_retry` (private pool-transfer backing).
	// Carries fault injection controls separately from production coordinator state.
	Test_Faults :: struct {
		// X8 deadline control: use the stepped clock in pending threaded waits for this session.  Clear after the timed wait.
		step_wait_clock: bool;
		// Next synthetic time in nanoseconds (initially zero); each sample advances it by one.  Set or inspect under the session gate.
		wait_clock_ns: u64;
		// Allocation hooks reject the attempted allocation when they return `false`; `null` disables interception.
		// Hook data pointers borrow test-owned probe state; installing a hook does not transfer ownership.
		// == Output copying and revalidation ==
		// Ignore terminal query copy failure; `test_terminal_query_failures` negative control:
		allow_failed_terminal_query: bool;
		// Skip post-copy query observation revalidation; `test_terminal_query_interleavings` control:
		allow_stale_terminal_query: bool;
		// Return an argument error despite copy failure; coordinator/analysis/result argument and provider-error failure tests:
		allow_failed_argument_error: bool;
		// Keep an argument error after its source becomes stale; coordinator/analysis/result argument interleaving tests:
		allow_stale_argument_error: bool;
		// Accept analysis despite receipt-copy failure; `test_analysis_receipt_failures` control:
		allow_failed_analysis_output: bool;
		// Ignore frontier changes during analysis receipt allocation; `test_analysis_receipt_interleavings` control:
		skip_analysis_frontier_check: bool;
		// Accept a source batch despite receipt-copy failure; `test_source_receipt_failures` control:
		allow_failed_submit_output: bool;
		// Export bytes despite post-copy source revalidation failure; `test_world_output_revalidation_control`:
		allow_stale_byte_export: bool;
		// Return a description after session retirement; `test_description_retirement_negative_control`:
		allow_retired_description: bool;
		// Commit cancellation before copying its observation; `test_cancellation_output_negative_control`:
		cancel_before_output: bool;
		// Report caller cancellation over an existing terminal query; `test_cancel_and_completion` precedence control:
		report_caller_after_completion: bool;
		// Mark completions delivered even when output allocation fails; `test_drain_output_negative_controls`:
		consume_failed_drain: bool;
		// Keep copied completions whose registrations became stale/already delivered; `test_drain_output_negative_controls`:
		allow_stale_drain_output: bool;

		// == Scheduling, task stopping and publication ==
		// Skip the observation repoll after `WAIT_ARMING`; `test_registration_and_wait` lost-wake control:
		skip_wait_arming_repoll: bool;
		// Select optional work ahead of required work; `test_optional_fifo` scheduling control:
		optional_first: bool;
		// Do not stop running tasks; `service_coordinator_test:jai` `test_negative_controls` late-delivery cases:
		skip_running_stop: bool;
		// Ignore publication frontier mismatch; same late-delivery cases isolate this from the stop safeguard:
		skip_publication_frontier_check: bool;
		// Leave a joined published candidate's update pending; `trace_t7` verifies immediate resolution:
		leave_published_join_pending: bool;
		// Negative control for shutdown draining: releases query payload output at stop request instead of awaiting producer return.
		retire_stopped_payload_early: bool;

		// Benchmark control: ignore published captures while still joining equal pending work.
		force_fresh_analysis: bool;
		// Keep work/output without consumers; same late-delivery and queued-last-consumer controls:
		keep_unconsumed_work: bool;

		// == Shutdown reserves and session retirement ==
		// Publish shutdown despite staged source admission; `test_provider_stall_and_shutdown` premature-stop control:
		ignore_shutdown_admission: bool;
		// Publish shutdown despite detached cleanup; `test_cleanup_pin` premature-stop control:
		ignore_shutdown_cleanup_pin: bool;
		// Charge ordinary handle capacity for first shutdown; pressure/reserved-shutdown tests and coordinator negative controls:
		shutdown_from_ordinary_capacity: bool;
		// Allocate first-shutdown identity/registration instead of activating reserves; `test_shutdown_reserved_activation`:
		allocate_shutdown_backing: bool;
		// Allow release before the session stops, enabling retirement/reuse during source admission and construction callbacks:
		allow_active_session_release: bool;

		// == Shared registration backing and handle revalidation ==
		// Registration-slot/list/object allocation; retain, waiter, world, result, source, analysis and repeated-shutdown tests:
		registration_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `registration_allocation_hook` in those backing failure/quota/interleaving/retry tests:
		registration_allocation_data: *void;
		// Private asynchronous result object/identity allocation; query publication failure and interleaving tests:
		query_result_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `query_result_allocation_hook` during worker result preparation:
		query_result_allocation_data: *void;
		// Reuse a stale retained-handle source after backing allocation; `test_retain_backing_interleavings` control:
		allow_stale_retain_registration: bool;
		// Accept the current generation for a stale waiter handle; `test_retirement_while_waiting` reuse control:
		allow_reused_waiter_generation: bool;
		// Reuse a stale session after repeated-shutdown backing allocation; `test_repeated_shutdown_interleavings` control:
		allow_stale_shutdown_registration: bool;
		// Retry waiter creation after rejected backing; `test_waiter_failed_backing_control` detects the extra attempt:
		allow_failed_waiter_backing: bool;
		// Ignore waiter-source revalidation failure; `test_waiter_backing_interleavings` control:
		allow_stale_waiter_source: bool;
		// Ignore world-source revalidation after backing allocation; `test_world_registration_interleavings` control:
		allow_stale_world_registration: bool;
		// Retry rejected world backing; `test_world_registration_failure_control` detects incorrect retry:
		retry_failed_world_registration: bool;
		// Ignore result-source revalidation after backing allocation; `test_result_registration_interleavings` control:
		allow_stale_result_registration: bool;
		// Retry rejected result backing; `test_result_registration_quota_and_control`:
		retry_failed_result_registration: bool;
		// Ignore immediate-result source revalidation; `test_immediate_result_interleavings` control:
		allow_stale_immediate_result: bool;
		// Retry rejected immediate-result backing; `test_immediate_result_failure_control`:
		retry_failed_immediate_result: bool;

		// == Source-ticket registration ==
		// Ignore session revalidation after source-ticket backing allocation; source admission interleaving controls:
		allow_stale_source_registration: bool;
		// Retry rejected source-ticket backing; source admission incorrect-retry control:
		retry_failed_source_registration: bool;
		// Prefer rejected registration, source-update or provider array/revision backing over post-cleanup revalidation:
		prefer_failed_source_preparation: bool;
		// Report a stale frontier after backing denial before lifecycle or quota revalidation; source admission precedence control:
		prefer_stale_source_frontier: bool;

		// == Ticket waiter observation backing ==
		// Private update observation bytes prepared before ticket waiter admission; allocation and interleaving tests:
		ticket_waiter_observation_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `ticket_waiter_observation_allocation_hook`:
		ticket_waiter_observation_allocation_data: *void;

		// == Query waiter observation backing ==
		// Private terminal observation bytes prepared before query waiter admission; allocation and interleaving tests:
		query_waiter_observation_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `query_waiter_observation_allocation_hook`:
		query_waiter_observation_allocation_data: *void;

		// == Waiter completion backing ==
		// Completion-list capacity preparation before waiter admission; allocation failure and interleaving tests:
		completion_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `completion_allocation_hook`:
		completion_allocation_data: *void;

		// == Source-update backing ==
		// Private update/query operation/identity backing and analysis document/frontier copies; failure and interleaving tests:
		source_update_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_update_allocation_hook`:
		source_update_allocation_data: *void;
		// Retry rejected source-update backing; source admission incorrect-retry control:
		retry_failed_source_update: bool;

		// == Source-operation backing ==
		// Session operation-list growth; source/analysis admission failure/interleaving and source receipt-retry tests:
		source_operation_allocation_hook: (size: s64, data: *void) -> bool;
		// State for `source_operation_allocation_hook` and `source_operation_cleanup_hook`:
		source_operation_allocation_data: *void;
		// Observe source-operation backing frees; source admission interleaving cleanup callbacks:
		source_operation_cleanup_hook: (size: s64, data: *void) -> bool;
		// Retry rejected source-operation backing; source admission incorrect-retry control:
		retry_failed_source_operation: bool;
		// Ignore session revalidation after source-operation allocation; source admission interleaving control:
		allow_stale_source_operation: bool;

		// == Private provider model ==
		// Private `Provider_Model` allocation; source admission failure/quota/interleaving and receipt-retry tests:
		source_provider_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_provider_allocation_hook`:
		source_provider_allocation_data: *void;
		// Retry rejected provider-model backing; source admission incorrect-retry control:
		retry_failed_source_provider: bool;
		// Ignore session revalidation after provider-model allocation; source admission interleaving control:
		allow_stale_source_provider: bool;

		// == Private provider document/context arrays ==
		// Private provider document/context arrays; source admission and `test_source_provider_arrays_refresh`:
		source_provider_arrays_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_provider_arrays_allocation_hook`:
		source_provider_arrays_allocation_data: *void;
		// Observe private provider-array frees; source admission interleaving cleanup callbacks:
		source_provider_arrays_cleanup_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_provider_arrays_cleanup_hook`:
		source_provider_arrays_cleanup_data: *void;
		// Retry rejected provider-array backing; source admission incorrect-retry control:
		retry_failed_source_provider_arrays: bool;
		// Ignore session revalidation after provider-array allocation; source admission interleaving control:
		allow_stale_source_provider_arrays: bool;

		// == Private provider states ==
		// Private provider-state backing; source admission and `test_source_provider_arrays_refresh`:
		source_provider_states_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_provider_states_allocation_hook`:
		source_provider_states_allocation_data: *void;
		// Observe private provider-state frees; source admission interleaving cleanup callbacks:
		source_provider_states_cleanup_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_provider_states_cleanup_hook`:
		source_provider_states_cleanup_data: *void;
		// Retry rejected provider-state backing; source admission incorrect-retry control:
		retry_failed_source_provider_states: bool;
		// Ignore session revalidation after provider-state allocation; source admission interleaving control:
		allow_stale_source_provider_states: bool;

		// == Private provider revision arrays ==
		// Private revision-pointer backing; source admission and `test_source_provider_revisions_empty`/`test_source_provider_revisions_refresh`:
		source_provider_revisions_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_provider_revisions_allocation_hook`:
		source_provider_revisions_allocation_data: *void;
		// Observe private revision-array frees; source interleaving and revision-refresh cleanup tests:
		source_provider_revisions_cleanup_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_provider_revisions_cleanup_hook`:
		source_provider_revisions_cleanup_data: *void;
		// Retry rejected revision-array backing; source admission incorrect-retry control:
		retry_failed_source_provider_revisions: bool;
		// Ignore session revalidation after revision-array allocation; source admission interleaving control:
		allow_stale_source_provider_revisions: bool;

		// == Batch pool root and session revalidation ==
		// Batch pool root allocation; source admission rejection/quota/retry/interleaving and actual-free reentry tests:
		source_batch_pool_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_batch_pool_allocation_hook` in source admission/pool cleanup tests:
		source_batch_pool_allocation_data: *void;
		// Retry rejected pool-root allocation; source admission incorrect-retry control:
		retry_failed_source_batch_pool: bool;
		// Ignore post-staging session revalidation; source admission and construction retirement/reuse controls:
		allow_stale_source_batch_pool: bool;

		// == Batch source construction and edit scratch ==
		// Batch document-state object allocation; construction callbacks, rejection, retries and actual-free controls:
		source_batch_state_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_batch_state_allocation_hook` in construction tests:
		source_batch_state_allocation_data: *void;
		// Batch `Source_Backing` object allocation; construction callbacks, rejection, retries and actual-free controls:
		source_batch_source_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_batch_source_allocation_hook` in construction tests:
		source_batch_source_allocation_data: *void;
		// Batch source-byte copies; construction callbacks, rejection, retries and actual-free controls:
		source_batch_source_bytes_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_batch_source_bytes_allocation_hook` in construction tests:
		source_batch_source_bytes_allocation_data: *void;
		// Batch source revision-identity copies; construction callbacks, rejection, retries and actual-free controls:
		source_batch_source_identity_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_batch_source_identity_allocation_hook` in construction tests:
		source_batch_source_identity_allocation_data: *void;
		// Batch state revision-pointer arrays; construction callbacks, rejection, retries and actual-free controls:
		source_batch_revisions_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_batch_revisions_allocation_hook` in construction tests:
		source_batch_revisions_allocation_data: *void;
		// Intermediate edit scratch; construction tests include sequential/later-event edits and replaced/final actual frees:
		source_batch_edit_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_batch_edit_allocation_hook` in construction tests:
		source_batch_edit_allocation_data: *void;

		// == Batch staging lists and diagnostic paths ==
		// Staging state-pointer list; currently isolated source admission rejection sweeps:
		source_batch_state_list_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_batch_state_list_allocation_hook` in isolated rejection sweeps:
		source_batch_state_list_allocation_data: *void;
		// Staging context-reference list; currently isolated source admission rejection sweeps:
		source_batch_reference_list_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_batch_reference_list_allocation_hook` in isolated rejection sweeps:
		source_batch_reference_list_allocation_data: *void;
		// Staging admitted-context list; currently isolated source admission rejection sweeps:
		source_batch_context_list_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_batch_context_list_allocation_hook` in isolated rejection sweeps:
		source_batch_context_list_allocation_data: *void;
		// Staging diagnostic path reservation; currently isolated source admission rejection sweeps:
		source_batch_path_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_batch_path_allocation_hook` in isolated rejection sweeps:
		source_batch_path_allocation_data: *void;

		// == Batch commit, frontier and pooled metadata ==
		// Final provider document/context commit arrays; currently isolated source admission rejection sweeps:
		source_batch_commit_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_batch_commit_allocation_hook` in isolated rejection sweeps:
		source_batch_commit_allocation_data: *void;
		// Accepted-frontier key backing; currently isolated source admission rejection sweeps:
		source_batch_frontier_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_batch_frontier_allocation_hook` in isolated rejection sweeps:
		source_batch_frontier_allocation_data: *void;
		// Pooled copied metadata, including admitted-context payloads; currently isolated source admission rejection sweeps:
		source_batch_metadata_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_batch_metadata_allocation_hook` in isolated rejection sweeps:
		source_batch_metadata_allocation_data: *void;

		// == Batch pool transfer and admission winners ==
		// Private pool-transfer list backing; storage rejection/retry/interleaving and cleanup controls:
		source_batch_storage_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_batch_storage_allocation_hook` in storage tests:
		source_batch_storage_allocation_data: *void;
		// Ignore post-staging frontier mismatch; storage/construction admission winner controls:
		allow_stale_source_batch_storage: bool;
		// Retry rejected private staging backing; storage/construction incorrect-retry controls:
		retry_failed_source_batch_storage: bool;
		// Prefer staging failure over concurrent shutdown; storage/construction lifecycle-winner controls:
		prefer_failed_source_batch_storage: bool;

		// == Discarded-attempt source-reference rollback ==
		// Deliberately keep an extra source reference during discarded-attempt cleanup; source receipt-retry retained-sentinel control:
		retain_source_batch_reference: *Source_Backing;

		// == Candidate capture, world, task and join backing ==
		// Selected-member, filename and capture-key backing, including protected analysis snapshots; source/analysis candidate tests:
		source_candidate_capture_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_candidate_capture_allocation_hook` for rejection, callback, retry and cleanup probes:
		source_candidate_capture_allocation_data: *void;
		// Candidate `World`, canonical world key and world-list growth; source/analysis admission and actual-free tests:
		source_candidate_world_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_candidate_world_allocation_hook` for rejection, capacity-loss and cleanup probes:
		source_candidate_world_allocation_data: *void;
		// Candidate/query `Task`, key, initial operation buffer and task/ready growth; source/analysis/query backing tests:
		source_candidate_task_allocation_hook: (size: s64, data: *void) -> bool;
		// Existing-task operation-list growth and optional-ready promotion; source/analysis/query join and winner tests:
		source_candidate_join_allocation_hook: (size: s64, data: *void) -> bool;
		// State passed to `source_candidate_join_allocation_hook` for rejection, capacity/publication races and cleanup probes:
		source_candidate_join_allocation_data: *void;
		// State passed to `source_candidate_task_allocation_hook` for rejection, queue-capacity retries and cleanup probes:
		source_candidate_task_allocation_data: *void;

		// == Parse failure containment ==
		// Fail conversion of the named member in its candidate parse task; `service_traces_test.jai` `trace_v6` failure containment:
		fail_parse_document: []u8;
		// Process candidate members in reverse canonical order without changing their output slots.
		reverse_parse_members: bool;
		// Count completed members in the failing lane before the injected conversion failure.
		completed_before_parse_fault: s64;
	}

	pause_locked :: (session: *Session, boundary: Test_Boundary) {
		pause := *session.pauses[boundary];
		if !pause.enabled {
			return;
		}


		pause.enabled = false;
		unlock(
			*session.gate,
			#code {
				signal(*pause.arrived);
				wait_for(*pause.proceed);
			}
		);
	}

	worker_pause :: (session: *Session, boundary: Test_Boundary) {
		if session.threaded {
			lock(
				*session.gate,
				#code {
					pause_locked(session, boundary);
				}
			);
		}
	}

	arm_pause :: (session: *Session, boundary: Test_Boundary) {
		lock(
			*session.gate,
			#code {
				session.pauses[boundary].enabled = true;
			}
		);
	}

	await_pause :: (session: *Session, boundary: Test_Boundary) -> bool {
		return wait_for(*session.pauses[boundary].arrived, 10_000) == .SUCCESS;
	}

	resume_pause :: (session: *Session, boundary: Test_Boundary) {
		signal(*session.pauses[boundary].proceed);
	}

	wake_test_waiters :: (session: *Session) {
		lock(
			*session.gate,
			#code {
				wake_all(*session.changed);
			}
		);
	}

	session_of :: (service: *Service, handle: Handle(.SESSION)) -> *Session {
		call := use_call(service, handle);

		return validate_session(call, handle);
	}

	executor_dispatch :: (session: *Session) -> *Mailbox {
		push_allocator(owner_allocator(session));
		return dispatch_task(session);
	}

	executor_deliver :: (session: *Session, mailbox: *Mailbox) -> Delivery {
		push_allocator(owner_allocator(session));
		delivery: Delivery;
		lock(
			*session.gate,
			#code {
				delivery = deliver_mailbox(session, mailbox);
			},
			enabled = session.threaded
		);

		cleanup_owned(session);
		return delivery;
	}

	last_mailbox :: (session: *Session) -> *Mailbox {
		mailbox: *Mailbox;
		lock(
			*session.gate,
			#code {
				mailbox = session.last_dispatched_mailbox;
			}
		);

		return mailbox;
	}

	// Dispatches and delivers until the required FIFO is empty; returns the number of tasks run.
	executor_run :: (session: *Session) -> s64 {
		push_allocator(owner_allocator(session));
		count := 0;
		mailbox := dispatch_task(session);
		while mailbox {
			deliver_mailbox(session, mailbox);
			count += 1;
			mailbox = dispatch_task(session);
		}

		cleanup_owned(session);
		return count;
	}
}

#scope_module

validate_session :: (call: *Session, handle: Handle(.SESSION)) -> *Session {
	session, registration := lookup_pinned(call, handle);
	return session;
}

// Runs the head of the required FIFO to completion into a fresh mailbox without publishing it.
dispatch_task :: (session: *Session) -> *Mailbox {
	mailbox := select_task(session);
	if mailbox {
		compute_task(session, mailbox);
		mailbox.producer_returned = true;
	}

	return mailbox;
}

select_task :: (session: *Session) -> *Mailbox {
	if !session.ready.count && !session.optional_ready.count {
		return null;
	}


	required := !!session.ready.count;
	#if TEST_HOOKS {
		if session.faults.optional_first && session.optional_ready.count {
			required = false;
		}
	}

	queue := ifx required
		then *session.ready
		else *session.optional_ready;

	task := queue.*[0];
	array_ordered_remove_by_index(queue, 0);
	task.phase = .RUNNING;
	mailbox := task.mailbox;
	mailbox.session = session;
	mailbox.task = task;
	mailbox.attempt = task.attempt;
	#if TEST_HOOKS {
		mailbox.measure_worker = session.measure_worker;
		mailbox.worker_timing = {};
		if task.kind == .PARSE_INDEX && session.reuse_unchanged_members && !session.faults.force_fresh_analysis && session.head {
			mailbox.reuse_world = session.head;
			mailbox.reuse_world.references += 1;
		}
	}
	session.last_dispatched_mailbox = mailbox;
	return mailbox;
}

compute_parse_member :: (
	session: *Session,
	task: *Task,
	member: *Selected_Member,
	syntax: *Member_Syntax,
	mailbox: *Mailbox
) -> bool, Projection_Fault {
	payload: *Owned_Payload;
	if session.heap.payload_exceptions {
		ok, storage := try_output_array(owner_allocator(session), 1, Owned_Payload);
		if !ok {
			return true, {};
		}


		payload = storage.data;
		payload.* = {heap = *session.heap};
	}
	defer {
		if payload && release_owned_payload(payload) && syntax.owner {
			syntax.budget_pressure = .OWNED_BYTES;
		}
	}

	allocator := ifx payload
		then Allocator.{proc = owned_payload_allocate, data = payload}
		else context.allocator;

	push_allocator(allocator);
	phase_start: Apollo_Time;
	#if TEST_HOOKS {
		if mailbox.measure_worker {
			phase_start = current_time_monotonic();
		}
	}

	syntax.owner = try_own_parse(xx member.source.bytes, member.filename);
	#if TEST_HOOKS {
		if mailbox.measure_worker {
			mailbox.worker_timing.parse += current_time_monotonic() - phase_start;
		}
	}
	if !syntax.owner {
		return true, {};
	}


	#if TEST_HOOKS {
		syntax.owner.member_references = 1;
		worker_pause(session, .PARSED);
	}

	if stop_requested(session, task) {
		return false, {};
	}


	#if TEST_HOOKS {
		if mailbox.measure_worker {
			phase_start = current_time_monotonic();
		}
	}
	fault: Projection_Fault;
	fault, syntax.snapshot = project_snapshot(syntax.owner);
	#if TEST_HOOKS {
		if mailbox.measure_worker {
			mailbox.worker_timing.snapshot += current_time_monotonic() - phase_start;
		}
	}
	if stop_requested(session, task) {
		return false, {};
	}


	if fault.failure == .NONE {
		#if TEST_HOOKS {
			if mailbox.measure_worker {
				phase_start = current_time_monotonic();
			}
		}
		fault, syntax.index = project_declaration_index(syntax.snapshot);
		#if TEST_HOOKS {
			if mailbox.measure_worker {
				mailbox.worker_timing.index += current_time_monotonic() - phase_start;
			}
		}
	}

	return true, fault;
}

compute_selected_parse_member :: (session: *Session, mailbox: *Mailbox, member_index: s64) -> bool {
	task := mailbox.task;
	member := *task.world.members[member_index];
	syntax := *mailbox.syntax[member_index];
	#if TEST_HOOKS {
		if mailbox.reuse_world && try_reuse_member_syntax(mailbox.reuse_world, member, syntax) {
			return true;
		}
	}


	finished, fault := compute_parse_member(session, task, member, syntax, mailbox);
	if !finished {
		return false;
	}


	if !syntax.owner {
		mailbox.ok = false;
		mailbox.failure = {stage = .PARSER, code = .RESOURCE_LIMIT};
		return false;
	}


	#if TEST_HOOKS {
		if bytes_equal(member.document, session.faults.fail_parse_document) {
			session.faults.completed_before_parse_fault = mailbox.parse_members_acknowledged;
			fault.failure = .CONFLICTING_EVIDENCE;
		}
	}

	if fault.failure != .NONE {
		mailbox.ok = false;
		mailbox.failure = conversion_failure(fault.failure);
		return false;
	}


	syntax.status.parse_status = syntax.snapshot.parse_status;
	for diagnostic: syntax.snapshot.diagnostics {
		if diagnostic.severity == .ERROR {
			syntax.status.error_count += 1;
		} else {
			syntax.status.warning_count += 1;
		}
	}

	return true;
}

select_parse_member :: (task: *Task, ordinal: *s64, reverse: bool) -> s64 {
	if task.phase != .RUNNING {
		return -1;
	}


	members := task.world.members;
	while ordinal.* < members.count {
		member_index := ifx reverse
			then members.count - 1 - ordinal.*
			else ordinal.*;
		ordinal.* += 1;
		if members[member_index].state == .PRESENT {
			return member_index;
		}
	}


	return -1;
}

compute_parse_task :: (session: *Session, mailbox: *Mailbox) {
	world := mailbox.task.world;
	syntax_ok, syntax_table := try_output_array(context.allocator, world.members.count, Member_Syntax);
	if !syntax_ok {
		mailbox.ok = false;
		mailbox.failure = {stage = .PARSER, code = .RESOURCE_LIMIT};
		return;
	}


	mailbox.syntax = syntax_table;
	mailbox.ok = true;
	first_member := -1;
	deferred_member := -1;
	ordinal: s64;
	reverse := false;
	#if TEST_HOOKS {
		reverse = session.faults.reverse_parse_members;
	}
	if session.threaded && !reverse {
		for world.members {
			if it.state != .PRESENT {
				continue;
			}


			if first_member >= 0 {
				deferred_member = first_member;
				ordinal = it_index;
				break;
			}


			first_member = it_index;
		}
	}

	while true {
		member_index := -1;
		lock(
			*session.gate,
			#code {
				member_index = select_parse_member(mailbox.task, *ordinal, reverse);
				if member_index < 0 && deferred_member >= 0 && mailbox.task.phase == .RUNNING {
					#if TEST_HOOKS {
						pause_locked(session, .PARSE_TAIL_DONE);
					}
					if mailbox.task.phase == .RUNNING {
						member_index = deferred_member;
					}
					deferred_member = -1;
				}

				#if TEST_HOOKS {
					if member_index >= 0 {
						mailbox.parse_members_selected += 1;
					}
				}
			},
			enabled = session.threaded
		);
		if member_index < 0 {
			return;
		}


		finished := compute_selected_parse_member(session, mailbox, member_index);
		lock(
			*session.gate,
			#code {
				finished &&= mailbox.task.phase == .RUNNING;
				#if TEST_HOOKS {
					if finished {
						mailbox.parse_members_acknowledged += 1;
					}
				}
			},
			enabled = session.threaded
		);
		if !finished {
			return;
		}
	}
}

compute_task :: (session: *Session, mailbox: *Mailbox) {
	task := mailbox.task;
	if task.kind == .PARSE_INDEX {
		compute_parse_task(session, mailbox);
	} else {
		if stop_requested(session, task) {
			return;
		}


		payload: *Owned_Payload;
		if session.heap.payload_exceptions {
			prepared := false;
			lock(*session.gate, #code {
				prepared = prepare_immediate_result_backing(session, *mailbox.prepared_result, asynchronous = true);
			});
			if !prepared {
				mailbox.failure = {stage = .PUBLICATION, code = .RESOURCE_LIMIT};
				return;
			}


			ok, storage := try_output_array(owner_allocator(session), 1, Owned_Payload);
			if !ok {
				mailbox.failure = {stage = .CONVERSION, code = .RESOURCE_LIMIT};
				return;
			}


			payload = storage.data;
			payload.* = {heap = *session.heap};
		}


		defer {
			if payload && release_owned_payload(payload) && mailbox.ok {
				mailbox.budget_pressure = .OWNED_BYTES;
			}
		}

		allocator := ifx payload
			then Allocator.{proc = owned_payload_allocate, data = payload}
			else context.allocator;

		push_allocator(allocator);
		fault: Projection_Fault;
		fault, mailbox.diagnostics = project_diagnostics(task.world.syntax[task.member].owner);
		mailbox.ok = fault.failure == .NONE;
		mailbox.failure = conversion_failure(fault.failure);
	}

}

#if TEST_HOOKS {
	try_reuse_member_syntax :: (previous: *World, selected: *Selected_Member, output: *Member_Syntax) -> bool {
		first: s64;
		end := previous.members.count;
		while first < end {
			middle := first + (end - first) / 2;
			candidate := *previous.members[middle];
			order := compare_canonical(candidate.document, selected.document);
			if order < 0 {
				first = middle + 1;
			} else if order > 0 {
				end = middle;
			} else {
				if (candidate.state != .PRESENT || candidate.source != selected.source || candidate.filename != selected.filename
					|| !bytes_equal(candidate.context_identity, selected.context_identity)
				) {
					return false;
				}


				syntax := *previous.syntax[middle];
				assert(syntax.owner != null);
				atomic_add(*syntax.owner.member_references, 1);
				output.* = {owner = syntax.owner, snapshot = syntax.snapshot, index = syntax.index, status = syntax.status};
				return true;
			}
		}


		return false;
	}
}

conversion_failure :: (failure: Projection_Failure) -> Failure {
	if failure == {
		case .INVALID_TEXT;
			return {stage = .CONVERSION, code = .INVALID_TEXT};
		case .RESOURCE_LIMIT;
			return {stage = .CONVERSION, code = .RESOURCE_LIMIT};
	}


	return {stage = .CONVERSION, code = .INVALID_EVIDENCE};
}

// Consumes a mailbox once; a duplicate or stale delivery is rejected without touching published state.
deliver_mailbox :: (session: *Session, mailbox: *Mailbox) -> Delivery {
	// Claim this delivery once and match it to the active task attempt.
	// A late mailbox must not complete a newer attempt, even if it still points at the same task:
	if mailbox.session != session || mailbox.consumed || !mailbox.producer_returned {
		return .REJECTED;
	}


	mailbox.consumed = true;
	defer {
		if mailbox.prepared_result.result || mailbox.prepared_result.identity.data {
			finish_immediate_result_backing(session, *mailbox.prepared_result);
		}

		#if TEST_HOOKS {
			if mailbox.reuse_world {
				release_world(session, mailbox.reuse_world);
				mailbox.reuse_world = null;
			}
		}
	}

	task := mailbox.task;
	world := task.world;
	if task.attempt != mailbox.attempt || (task.phase != .RUNNING && task.phase != .STOP_REQUESTED) {
		release_mailbox_output(mailbox);
		return .REJECTED;
	}


	stopped := task.phase == .STOP_REQUESTED || !bytes_equal(world.frontier, session.provider.accepted_frontier);
	#if TEST_HOOKS {
		if session.faults.skip_publication_frontier_check {
			stopped = task.phase == .STOP_REQUESTED;
		}
	}

	result_backing: Immediate_Result_Backing;
	result_prepared := true;
	consumed := !!task.operations.count;
	#if TEST_HOOKS {
		consumed ||= session.faults.keep_unconsumed_work;
	}

	if task.kind == .QUERY_PAYLOAD && mailbox.ok && !stopped && consumed {
		// Result backing preparation can yield the gate.
		// Recheck both the attempt and its publication authority before turning the mailbox output into a result:
		result_prepared = session.identities.result_counter.next != U64_MAX;
		if result_prepared {
			if mailbox.prepared_result.result {
				result_backing = mailbox.prepared_result;
				mailbox.prepared_result = {};
			} else {
				result_prepared = prepare_immediate_result_backing(session, *result_backing, asynchronous = true);
			}
		}

		if task.attempt != mailbox.attempt || (task.phase != .RUNNING && task.phase != .STOP_REQUESTED) {
			release_mailbox_output(mailbox);
			finish_immediate_result_backing(session, *result_backing);
			return .REJECTED;
		}


		stopped = task.phase == .STOP_REQUESTED || session.lifecycle != .OPEN || !bytes_equal(world.frontier, session.provider.accepted_frontier);
		#if TEST_HOOKS {
			if session.faults.skip_publication_frontier_check {
				stopped = task.phase == .STOP_REQUESTED || session.lifecycle != .OPEN;
			}
		}
	}

	task.phase = .TERMINAL;
	defer {
		release_world(session, world);
		reap_all(session);
		check_stopped(session);
		task.reusable = true;
	}

	defer {
		if result_backing.result || result_backing.identity.data {
			finish_immediate_result_backing(session, *result_backing);
		}

		#if TEST_HOOKS {
			if task.kind == .QUERY_PAYLOAD {
				pause_locked(session, .QUERY_RESULT);
			}
		}
	}

	if stopped {
		release_mailbox_output(mailbox);
		return .DISCARDED;
	}


	if task.kind == .PARSE_INDEX {
		if !mailbox.ok {
			release_mailbox_output(mailbox);
			world.state = .FAILED;
			for task.operations {
				finish_update(session, it, {kind = .FAILED, failure = mailbox.failure});
			}

			return .FAILED;
		}


		// Head installation is a separate decision because a published world need not be the head.
		// Transfer syntax ownership to the world before completing update operations:
		world.syntax = mailbox.syntax;
		mailbox.syntax = [];
		world.state = .PUBLISHED;
		budget_pressure: Budget_Pressure;
		for world.syntax {
			budget_pressure |= it.budget_pressure;
		}
		for task.operations {
			finish_update(session, it, {kind = .PUBLISHED, world_identity = world.identity, budget_pressure = budget_pressure});
		}

		install_head(session, world);
		return .PUBLISHED;
	}


	operations: []*Operation = task.operations;
	task.operations.count = 0;
	if !mailbox.ok {
		release_mailbox_output(mailbox);
		for operations {
			finish_query(session, it, {kind = .FAILED, failure = mailbox.failure});
		}

		return .FAILED;
	}


	unconsumed := !operations.count;
	#if TEST_HOOKS {
		unconsumed &&= !session.faults.keep_unconsumed_work;
	}

	if unconsumed {
		release_mailbox_output(mailbox);
		return .DISCARDED;
	}


	if !result_prepared || session.identities.result_counter.next == U64_MAX {
		release_mailbox_output(mailbox);
		for operations {
			finish_query(session, it, {kind = .FAILED, failure = {stage = .PUBLICATION, code = .RESOURCE_LIMIT}});
		}

		return .FAILED;
	}


	result := new_result(session, world, task.member, .SYNTAX_DIAGNOSTICS, *result_backing);
	world.syntax[task.member].diagnostics = mailbox.diagnostics;
	mailbox.diagnostics = null;
	for operations {
		if !it.terminal {
			it.query_data.result = result;
			result.references += 1;
			finish_query(session, it, {kind = .AVAILABLE, result_identity = result.identity, budget_pressure = mailbox.budget_pressure});
		}
	}

	if !result.references {
		result.references = 1;
		release_result(session, result);
	}

	return .PUBLISHED;
}

invalid :: (rule: Argument_Rule, names: .. string) -> Operation_Error {
	push_allocator(output_allocator());
	error := Operation_Error.{code = .INVALID_ARGUMENT, rule = rule};
	error.path = NewArray(names.count, Path_Step);
	for names {
		error.path[it_index] = {kind = .FIELD, name = it};
	}

	return error;
}

// Caller-owned copy from the context allocator; the original keeps borrowing session-owned identities.
copy_observation :: (observation: Observation) -> Observation {
	push_allocator(output_allocator());
	return owned_observation(observation);
}

owned_observation :: (observation: Observation) -> Observation {
	result := observation;
	result.operation_identity = xx array_copy(xx observation.operation_identity.([]u8));
	result.provider_frontier = array_copy(observation.provider_frontier);
	result.documents = NewArray(observation.documents.count, []u8);
	for observation.documents {
		result.documents[it_index] = array_copy(it);
	}

	result.update.world_identity = xx array_copy(observation.update.world_identity.([]u8));
	result.update.successor = xx array_copy(observation.update.successor.([]u8));
	result.world_identity = xx array_copy(observation.world_identity.([]u8));
	result.document = array_copy(observation.document);
	result.context_identity = array_copy(observation.context_identity);
	result.query.result_identity = xx array_copy(observation.query.result_identity.([]u8));
	return result;
}

result_snapshot :: (service: *Service, handle: Handle(.RESULT)) -> bool, *Syntax_Snapshot, Operation_Error {
	call := use_call(service, handle);

	session, registration := lookup_pinned(call, handle);
	if !session {
		return false, null, stale(.RESULT);
	}


	return true, registration.result.world.syntax[registration.result.member].snapshot, {};
}

invalid_element :: (rule: Argument_Rule, name: string, index: s64) -> Operation_Error {
	push_allocator(output_allocator());
	error := Operation_Error.{code = .INVALID_ARGUMENT, rule = rule};
	error.path = NewArray(2, Path_Step);
	error.path[0] = {kind = .FIELD, name = name};
	error.path[1] = {kind = .ELEMENT, index = index};
	return error;
}

stale :: (kind: Handle_Kind) -> Operation_Error {
	return {code = .INVALID_HANDLE, handle_kind = kind};
}

limit :: (name: Limit_Name) -> Operation_Error {
	return {code = .ADMISSION_DENIED, admission = {kind = .LIMIT, limit = name}};
}

capability :: (schema: string) -> Operation_Error {
	return {code = .ADMISSION_DENIED, admission = {kind = .CAPABILITY, schema = schema}};
}

// One unit of each name, all or nothing; reports the first name without room.
take :: (session: *Session, names: .. Limit_Name) -> bool, Limit_Name {
	ledger := *session.ledger;
	pending: [LIMIT_COUNT]s64;
	for names {
		if ledger.live[it] + ledger.reserved[it] >= ledger.limits.values[it] {
			return false, it;
		}


		pending[it] += 1;
	}


	for pending {
		available := ledger.limits.values[it_index] - ledger.live[it_index] - ledger.reserved[it_index];
		if it > available {
			return false, names[0];
		}


	}


	for pending {
		ledger.live[it_index] += it;
	}

	return true, .VALUE_BYTES;
}

give :: (session: *Session, names: .. Limit_Name) {
	for names {
		release_live(*session.ledger, it, 1);
	}
}

find_session :: (service: *Service, identity: Session_ID) -> *Session {
	for service.sessions {
		if bytes_equal(xx it.identities.session, xx identity) {
			return it;
		}
	}


	return null;
}

lookup_pinned :: (session: *Session, handle: Handle($K)) -> *Session, *Registration {
	#if TEST_HOOKS && K == .WAITER {
		if session && session.faults.allow_reused_waiter_generation && handle.slot < xx session.registry.slots.count {
			reused := handle;
			reused.generation = session.registry.slots[handle.slot].generation;
			if handle_is_live(*session.registry, reused) {
				return session, session.registrations[handle.slot];
			}
		}
	}


	if !session || !handle_is_live(*session.registry, handle) {
		return null, null;
	}


	return session, session.registrations[handle.slot];
}

live_registration :: (session: *Session, reference: Slot_Reference) -> *Registration {
	if reference.slot >= xx session.registry.slots.count {
		return null;
	}


	slot := session.registry.slots[reference.slot];
	return ifx slot.live && slot.generation == reference.generation then session.registrations[reference.slot];
}

register :: (
	session: *Session,
	$kind: Handle_Kind,
	registration: Registration,
	$allow_unprepared := false
) -> Handle(kind) {
	#if allow_unprepared {
		#assert TEST_HOOKS;
	} else {
		assert(registration_backing_ready(session));
	}

	ok, handle := register_handle(*session.registry, kind);
	assert(ok);
	#if allow_unprepared {
		while session.registrations.count <= xx handle.slot {
			array_add(*session.registrations, New(Registration));
		}
	}

	session.registrations[handle.slot].* = registration;
	session.registrations[handle.slot].kind = kind;
	return handle;
}

try_describe :: (session: *Session, allocator: Allocator, measure: *Description_Storage = null) -> (bool, Session_Description) {
	tuples := Schema_Tuple.[IMPLEMENTED_SCHEMA_TUPLE];
	adapters := ([]u8).[registered_syntax_adapter()];
	queries := supported_query_kinds();
	source := Session_Description.{
		capabilities = {
			interface_version = INTERFACE_VERSION,
			provider = session.provider.descriptor,
			tuples = tuples,
			syntax_adapters = adapters,
			queries = queries,
			clock_identity = session.service.clock_identity,
		},
		session_identity = session.identities.session,
		workspace = session.workspace,
		provider_namespace = session.provider.provider_namespace,
		lifecycle = session.lifecycle,
		accepted_frontier = session.provider.accepted_frontier,
		clock_identity = session.service.clock_identity,
		effective_limits = session.ledger.limits,
		store_mode = session.store_mode,
		store_status = session_store_status(session),
	};

	ok, description := try_output_description(allocator, source, session.provider.documents, measure);
	return ok, description;
}

// The session-owned copy of an accepted document identity.
accepted_document :: (session: *Session, document: []u8) -> []u8 {
	return find_document(session.provider, document).document;
}

sort_canonical :: (values: [][]u8) {
	for i: 1..values.count - 1 {
		j := i;
		while j > 0 && compare_canonical(values[j - 1], values[j]) > 0 {
			values[j - 1], values[j] = values[j], values[j - 1];
			j -= 1;
		}
	}
}

find_candidate_world :: (session: *Session, key: []u8) -> *World {
	for session.worlds {
		#if TEST_HOOKS {
			if session.faults.force_fresh_analysis && it.state == .PUBLISHED {
				continue;
			}
		}


		if (it.state == .PENDING || it.state == .PUBLISHED) && bytes_equal(it.capture_key, key) {
			return it;
		}
	}


	return null;
}

find_candidate_task :: (session: *Session, world: *World) -> *Task {
	for session.tasks {
		if it.world == world && it.kind == .PARSE_INDEX && it.phase != .TERMINAL {
			return it;
		}
	}


	return null;
}

// Captures the selected state of `operation.update_data.documents`, joining an equal pending or published candidate, and makes it the head target.
start_candidate :: (
	session: *Session,
	operation: *Operation,
	operation_token: u64,
	prepared: *Source_Candidate_Capture,
	prepared_world: *Source_Candidate_World_Backing = null,
	prepared_task: *Source_Candidate_Task_Backing = null,
	prepared_join: *Source_Candidate_Join_Backing = null
) {
	capture := prepared.*;
	prepared.* = {};
	defer prepared.* = capture;

	members := capture.members;
	key := capture.key;
	existing := find_candidate_world(session, key);
	if existing {
		operation.world = existing;
		existing.references += 1;
		session.head_target = existing;
		if existing.state == .PUBLISHED {
			resolve_join := true;
			#if TEST_HOOKS {
				resolve_join = !session.faults.leave_published_join_pending;
			}

			if resolve_join {
				finish_update(session, operation, {kind = .PUBLISHED, world_identity = existing.identity});
			}

			install_head(session, existing);
		} else {
			task := find_candidate_task(session, existing);
			if task {
				assert(prepared_join && source_candidate_join_backing_ready(session, key, prepared_join));
				adopt_source_candidate_join_backing(session, prepared_join);

				require_task(session, task);
				append_reserved_candidate_entry(*task.operations, operation);
			}
		}

		return;
	}


	for * members {
		if it.source {
			retain_source(it.source);
		}
	}

	assert(prepared_world && prepared_world.world && source_candidate_world_backing_ready(session, prepared_world));
	ok, token := issue_token(*session.identities.world_counter);
	assert(ok);
	for 0..7 {
		prepared_world.identity[prepared_world.identity.count - 8 + it] = xx ((token >> (it * 8)) & 0xFF);
	}

	world := prepared_world.world;
	identity := prepared_world.identity.(World_ID);
	prepared_world.world = null;
	prepared_world.identity = [];
	if session.worlds.count >= session.worlds.allocated {
		previous := session.worlds;
		memcpy(prepared_world.worlds.data, previous.data, previous.count * size_of(*World));
		session.worlds.data = prepared_world.worlds.data;
		session.worlds.allocated = prepared_world.worlds.count;
		session.worlds.allocator = owner_allocator(session);
		prepared_world.worlds = {data = previous.data, count = previous.allocated};
	}

	world.* = {
		identity = identity,
		frontier = operation.update_data.frontier,
		capture_key = key,
		members = members,
		membership_completeness = .FINITE_EXPLICIT_CAPTURE,
		consistency = capture.consistency,
		references = 2,
	};

	capture.members = [];
	capture.key = [];
	append_reserved_candidate_entry(*session.worlds, world);
	operation.world = world;
	session.head_target = world;
	if !capture.capturable {
		world.state = .FAILED;
		world.references -= 1;
		finish_update(session, operation, {kind = .FAILED, failure = {stage = .PROVIDER, code = .REVISION_UNAVAILABLE}});
		return;
	}


	assert(prepared_task && prepared_task.task && source_candidate_task_backing_ready(session, prepared_task));
	set_source_candidate_task_world(prepared_task, world.identity);
	adopt_source_candidate_task_list(*session.tasks, *prepared_task.tasks, owner_allocator(session));
	adopt_source_candidate_task_list(*session.ready, *prepared_task.ready, owner_allocator(session));
	operations: [..]*Operation;
	operations.data = prepared_task.operations.data;
	operations.allocated = prepared_task.operations.count;
	operations.allocator = owner_allocator(session);
	task := adopt_task_slot(
		session,
		prepared_task, .{
			kind = .PARSE_INDEX,
			key = prepared_task.key,
			world = world,
			attempt = operation_token,
			operations = operations,
		}
	);

	append_reserved_candidate_entry(*task.operations, operation);
	append_reserved_candidate_entry(*session.ready, task);
}

adopt_task_slot :: (session: *Session, backing: *Source_Candidate_Task_Backing, new_task: Task) -> *Task {
	fresh := backing.task;
	initialised := new_task;
	initialised.mailbox = fresh.mailbox;
	fresh.mailbox = null;
	for < session.tasks {
		if !it.reusable {
			continue;
		}


		assert(it.phase == .TERMINAL && it.mailbox.consumed);
		it.mailbox.next_retained = session.retained_task_mailboxes;
		session.retained_task_mailboxes = it.mailbox;
		backing.key = it.key;
		backing.operations = {data = it.operations.data, count = it.operations.allocated};
		it.* = initialised;
		return it;
	}


	backing.task = null;
	backing.key = [];
	backing.operations = [];
	fresh.* = initialised;
	append_reserved_candidate_entry(*session.tasks, fresh);
	return fresh;
}

// A new accepted frontier supersedes pending older updates and cancels every unfinished task and query on older worlds.
// Pending work cannot satisfy the newer frontier, even if it finishes before its replacement.
supersede_obsolete :: (session: *Session) {
	successor := session.operations[session.operations.count - 1].identity;
	for session.operations {
		if it.terminal || (it.kind == .UPDATE && bytes_equal(it.update_data.frontier, session.provider.accepted_frontier)) {
			continue;
		}


		if it.kind == .UPDATE {
			finish_update(session, it, {kind = .SUPERSEDED, successor = successor});
		} else if it.kind == .QUERY && !bytes_equal(it.world.frontier, session.provider.accepted_frontier) {
			finish_query(session, it, {kind = .CANCELLED, cancellation = .WORLD_SUPERSEDED});
		}
	}

	for session.tasks {
		if it.phase != .TERMINAL && !bytes_equal(it.world.frontier, session.provider.accepted_frontier) {
			stop_task(session, it);
		}
	}

	reap_all(session);
}

stop_task :: (session: *Session, task: *Task) {
	if task.phase == .READY {
		for session.ready {
			if it == task {
				remove it;
			}
		}

		for session.optional_ready {
			if it == task {
				remove it;
			}
		}

		task.phase = .TERMINAL;
		if task.kind == .PARSE_INDEX && task.world.state == .PENDING {
			task.world.state = .CANCELLED;
		}

		release_world(session, task.world);
	} else if task.phase == .RUNNING {
		#if TEST_HOOKS {
			if session.faults.skip_running_stop {
				return;
			}


			if session.faults.retire_stopped_payload_early && task.kind == .QUERY_PAYLOAD {
				release_mailbox_output(task.mailbox);
			}
		}


		task.phase = .STOP_REQUESTED;
		if task.kind == .PARSE_INDEX && task.world.state == .PENDING {
			task.world.state = .CANCELLED;
		}
	}
}

finish_update :: (session: *Session, operation: *Operation, outcome: Ticket_Terminal) {
	if operation.terminal {
		return;
	}


	operation.terminal = true;
	operation.update_data.update = outcome;
	give(session, .IN_FLIGHT_OPERATIONS);
	observation := update_observation(operation);
	while operation.waiters.count {
		resolve_waiter(session, operation, operation.waiters[0].slot, observation);
	}
}

// Completes a query operation, its waiter and its claim on the shared task; the last consumer of a queued task removes it.
finish_query :: (session: *Session, operation: *Operation, outcome: Query_Terminal, notify := true) {
	if operation.terminal {
		return;
	}


	operation.terminal = true;
	operation.query_data.query = outcome;
	give(session, .IN_FLIGHT_OPERATIONS);
	task := operation.query_data.task;
	operation.query_data.task = null;
	if task {
		for task.operations {
			if it == operation {
				remove it;
			}
		}

		unconsumed := task.phase == .READY && !task.operations.count;
		#if TEST_HOOKS {
			unconsumed &&= !session.faults.keep_unconsumed_work;
		}

		if unconsumed {
			stop_task(session, task);
		}
	}

	observation := query_observation(operation.identity, operation.world, operation.query_data.member, operation.query_data.query_kind, outcome);
	while operation.waiters.count {
		if notify {
			resolve_waiter(session, operation, operation.waiters[0].slot, observation);
		} else {
			detach_waiter(session, operation, operation.waiters[0].slot);
			give(session, .PENDING_REGISTRATIONS);
		}
	}
}

new_waiter :: (
	session: *Session,
	source: Handle($K),
	operation: *Operation,
	task_backing: *Source_Candidate_Task_Backing = null,
	join_backing: *Source_Candidate_Join_Backing = null
) -> (waiter: Handle(.WAITER), error: Operation_Error, terminal_winner: bool) {
	#assert K == .TICKET || K == .WORLD;
	observation: Observation;
	defer {
		if observation.operation_identity.data {
			finish_waiter_observation_backing(session, *observation);
		}
	}

	while (
		!registration_backing_ready(session)
		|| operation.waiters.count >= operation.waiters.allocated
		|| !completion_backing_ready(session)
		|| (K == .WORLD && !source_operation_backing_ready(session))
		|| !observation.operation_identity.data
		|| (task_backing && !query_task_backing_ready(session, task_backing, join_backing))
	) {
		#if K == .WORLD {
			if session.identities.operation_counter.next == U64_MAX {
				return {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}}, false;
			}


			name := Limit_Name.IN_FLIGHT_OPERATIONS;
			if session.ledger.live[name] >= session.ledger.limits.values[name] - session.ledger.reserved[name] {
				return {}, limit(name), false;
			}
		}


		for Limit_Name.[.LIVE_HANDLES, .PENDING_REGISTRATIONS, .COMPLETION_RECORDS] {
			if session.ledger.live[it] >= session.ledger.limits.values[it] - session.ledger.reserved[it] {
				return {}, limit(it), false;
			}
		}


		backing_ok: bool;
		if !registration_backing_ready(session) {
			backing_ok = prepare_registration_backing(session);
		} else if K == .WORLD && !source_operation_backing_ready(session) {
			backing_ok = prepare_source_operation_backing(session);
		} else if task_backing && !query_task_backing_ready(session, task_backing, join_backing) {
			backing_ok = prepare_query_task_backing(session, task_backing, join_backing);
		} else if operation.waiters.count >= operation.waiters.allocated {
			backing_ok = prepare_waiter_backing(session, source, operation);
		} else if !completion_backing_ready(session) {
			backing_ok = prepare_completion_backing(session);
		} else #if K == .WORLD {
			backing_ok = prepare_query_waiter_observation(session, operation, *observation);
		} else {
			backing_ok = prepare_ticket_waiter_observation(session, operation, *observation);
		}

		current, registration := lookup_waiter_source(session, source);
		if !current {
			return {}, stale(K), false;
		}


		#if K == .TICKET {
			operation = registration.operation;
			if operation.terminal {
				return {}, {}, true;
			}
		}


		if session.lifecycle != .OPEN {
			return {}, {code = .SERVICE_CLOSED}, false;
		}


		#if K == .WORLD {
			if !bytes_equal(operation.world.frontier, session.provider.accepted_frontier) {
				return {}, {}, true;
			}
		}

		if !backing_ok {
			#if TEST_HOOKS {
				if session.faults.allow_failed_waiter_backing {
					continue;
				}
			}


			return {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}}, false;
		}
	}


	#if K == .WORLD {
		if session.identities.operation_counter.next == U64_MAX {
			return {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}}, false;
		}
	}

	taken: bool;
	missing: Limit_Name;
	#if K == .WORLD {
		taken, missing = take(session, .IN_FLIGHT_OPERATIONS, .LIVE_HANDLES, .PENDING_REGISTRATIONS, .COMPLETION_RECORDS);
	} else {
		taken, missing = take(session, .LIVE_HANDLES, .PENDING_REGISTRATIONS, .COMPLETION_RECORDS);
	}

	if !taken {
		return {}, limit(missing), false;
	}


	handle := register(session, .WAITER, {operation = operation, observation = observation});
	observation = {};
	append_reserved_candidate_entry(*operation.waiters, {slot = handle.slot, generation = handle.generation});
	operation.registrations += 1;
	return handle, {}, false;
}

detach_waiter :: (session: *Session, operation: *Operation, slot: u64) {
	for operation.waiters {
		if it.slot == slot {
			remove it;
		}
	}
}

// One terminal transition per waiter, appended to the completion order.
resolve_waiter :: (session: *Session, operation: *Operation, slot: u64, observation: Observation) {
	assert(session.completions.count < session.completions.allocated);
	reference: Slot_Reference;
	for operation.waiters {
		if it.slot == slot {
			reference = it;
		}
	}

	detach_waiter(session, operation, slot);
	registration := session.registrations[slot];
	registration.terminal = true;
	if operation.kind == .QUERY {
		backing := *registration.observation;
		assert(backing.operation_identity.count == observation.operation_identity.count);
		assert(bytes_equal(xx backing.world_identity, xx observation.world_identity));
		assert(bytes_equal(backing.document, observation.document) && bytes_equal(backing.context_identity, observation.context_identity));
		memcpy(backing.operation_identity.data, observation.operation_identity.data, observation.operation_identity.count);
		result_identity := backing.query.result_identity;
		assert(observation.query.result_identity.count <= result_identity.count);
		result_identity.count = observation.query.result_identity.count;
		memcpy(result_identity.data, observation.query.result_identity.data, result_identity.count);
		backing.query = observation.query;
		backing.query.result_identity = result_identity;
	} else {
		assert(operation.kind == .UPDATE);
		backing := *registration.observation;
		assert(bytes_equal(xx backing.operation_identity, xx observation.operation_identity));
		assert(bytes_equal(backing.provider_frontier, observation.provider_frontier));
		assert(backing.documents.count == observation.documents.count);
		for backing.documents {
			assert(bytes_equal(it, observation.documents[it_index]));
		}

		world_identity := backing.update.world_identity;
		successor := backing.update.successor;
		assert(observation.update.world_identity.count <= world_identity.count && observation.update.successor.count <= successor.count);
		world_identity.count = observation.update.world_identity.count;
		successor.count = observation.update.successor.count;
		memcpy(world_identity.data, observation.update.world_identity.data, world_identity.count);
		memcpy(successor.data, observation.update.successor.data, successor.count);
		backing.update = observation.update;
		backing.update.world_identity = world_identity;
		backing.update.successor = successor;
	}

	give(session, .PENDING_REGISTRATIONS);
	append_reserved_candidate_entry(*session.completions, reference);
}

pending_observation :: (operation: *Operation) -> Observation {
	phase := Pending_Phase.QUEUED;
	task := ifx operation.kind == .QUERY then operation.query_data.task;

	if task && task.phase == .RUNNING {
		phase = .RUNNING;
	}

	return {kind = .PENDING, operation_identity = operation.identity, phase = phase};
}

update_observation :: (operation: *Operation) -> Observation {
	return {
		kind = .UPDATE,
		operation_identity = operation.identity,
		provider_frontier = operation.update_data.frontier,
		documents = operation.update_data.documents,
		update = operation.update_data.update,
	};
}

query_observation :: (identity: Operation_ID, world: *World, member: s64, kind: Query_Kind, outcome: Query_Terminal) -> Observation {
	return {
		kind = .QUERY,
		operation_identity = identity,
		world_identity = world.identity,
		document = world.members[member].document,
		context_identity = world.members[member].context_identity,
		query_kind = kind,
		query = outcome,
	};
}

waiter_observation :: (session: *Session, registration: *Registration) -> Observation {
	return ifx registration.terminal
		then registration.observation
		else pending_observation(registration.operation);
}

session_store_status :: (session: *Session) -> Store_Status {
	return {mode = session.store_mode, diagnostics = store_diagnostics(session.store_diagnostic)};
}

shutdown_observation :: (session: *Session) -> Observation {
	if session.lifecycle == .STOPPED {
		return {
			kind = .SHUTDOWN,
			operation_identity = session.shutdown.identity,
			persistence_status = session_store_status(session),
			cleanup_diagnostics = store_diagnostics(session.store_cleanup_diagnostic),
		};
	}


	return {
		kind = .PENDING,
		operation_identity = session.shutdown.identity,
		phase = ifx session.lifecycle == .QUIESCING
			then .QUIESCING
			else .DRAINING,
	};
}

acquire_world_handle :: (session: *Session, source: Handle($K), world: *World) -> bool, World_Acquisition, Operation_Error {
	#assert K == .SESSION || K == .TICKET || K == .WAITER;
	world.references += 1;
	admitted := false;
	defer {
		if !admitted {
			release_world(session, world);
		}
	}

	while !registration_backing_ready(session) {
		if session.ledger.live[Limit_Name.LIVE_HANDLES] >= session.ledger.limits.values[Limit_Name.LIVE_HANDLES] - session.ledger.reserved[Limit_Name.LIVE_HANDLES] {
			return false, {}, limit(.LIVE_HANDLES);
		}


		backing_ok := prepare_registration_backing(session);
		current, registration := lookup_pinned(session, source);
		#if TEST_HOOKS {
			if !current && session.faults.allow_stale_world_registration {
				current = session;
			}
		}

		if !current {
			return false, {}, stale(K);
		}


		if !backing_ok {
			#if TEST_HOOKS {
				if session.faults.retry_failed_world_registration {
					continue;
				}
			}


			return false, {}, {code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
		}
	}


	if !take(session, .LIVE_HANDLES) {
		return false, {}, limit(.LIVE_HANDLES);
	}


	admitted = true;
	return true, {kind = .ACQUIRED, world = register(session, .WORLD, {world = world})}, {};
}

// Only the head target at the current frontier replaces the head.
// A world becoming ready is not itself publication authority: later admission may have selected
// a different target while its tasks were running.
install_head :: (session: *Session, world: *World) {
	if world != session.head_target || !bytes_equal(world.frontier, session.provider.accepted_frontier) || world == session.head {
		return;
	}


	world.references += 1;
	if session.head {
		release_world(session, session.head);
	}

	session.head = world;
}

start_immediate_result :: (session: *Session, source: Handle(.WORLD), world: *World, member: s64, kind: Query_Kind) -> (ok: bool, started: Query_Start, error: Operation_Error) {
	world.references += 1;
	admitted := false;
	defer {
		if !admitted {
			release_world(session, world);
		}
	}

	backing: Immediate_Result_Backing;
	error := Operation_Error.{code = .ADMISSION_DENIED, admission = {kind = .RESOURCE_EXHAUSTED}};
	while true {
		current := lookup_pinned(session, source);
		#if TEST_HOOKS {
			if !current && session.faults.allow_stale_immediate_result {
				current = session;
			}
		}

		if !current {
			error = stale(.WORLD);
			break;
		}


		if session.lifecycle != .OPEN {
			error = {code = .SERVICE_CLOSED};
			break;
		}


		if session.ledger.live[Limit_Name.LIVE_HANDLES] >= session.ledger.limits.values[Limit_Name.LIVE_HANDLES] - session.ledger.reserved[Limit_Name.LIVE_HANDLES] {
			error = limit(.LIVE_HANDLES);
			break;
		}


		if session.identities.operation_counter.next == U64_MAX || session.identities.result_counter.next == U64_MAX {
			break;
		}


		if !registration_backing_ready(session) {
			prepared := prepare_registration_backing(session);
			if !prepared {
				#if TEST_HOOKS {
					if session.faults.retry_failed_immediate_result {
						continue;
					}
				}


				break;
			}


			continue;
		}


		if !backing.result {
			prepared := prepare_immediate_result_backing(session, *backing);
			if !prepared {
				#if TEST_HOOKS {
					if session.faults.retry_failed_immediate_result {
						finish_immediate_result_backing(session, *backing);
						continue;
					}
				}


				break;
			}


			continue;
		}

		operation_ok, operation_token := issue_token(*session.identities.operation_counter);
		result_ok, result_token := issue_token(*session.identities.result_counter);
		assert(operation_ok && result_ok);
		assert(take(session, .LIVE_HANDLES));
		for 0..7 {
			backing.identity[backing.identity.count - 8 + it] = xx ((result_token >> (it * 8)) & 0xFF);
		}

		backing.result.* = {
			identity = xx backing.identity,
			world = world,
			member = member,
			kind = kind,
			references = 1,
		};

		admitted = true;
		return true, {kind = .AVAILABLE, result = register(session, .RESULT, {result = backing.result})}, {};
	}

	finish_immediate_result_backing(session, *backing);
	if !lookup_pinned(session, source) {
		return false, {}, stale(.WORLD);
	}


	return false, {}, error;
}

new_result :: (
	session: *Session,
	world: *World,
	member: s64,
	kind: Query_Kind,
	backing: *Immediate_Result_Backing
) -> *Query_Result {
	ok, token := issue_token(*session.identities.result_counter);
	assert(ok && backing.result && backing.identity.count);
	for 0..7 {
		backing.identity[backing.identity.count - 8 + it] = xx ((token >> (it * 8)) & 0xFF);
	}

	result := backing.result;
	result.* = {
		identity = xx backing.identity,
		world = world,
		member = member,
		kind = kind,
	};

	backing.* = {};
	world.references += 1;
	return result;
}

release_result :: (session: *Session, result: *Query_Result) {
	result.references -= 1;
	if !result.references {
		release_world(session, result.world);
		result.next_retired = session.retired_results;
		session.retired_results = result;
	}
}

release_member_syntax :: (syntax: *Member_Syntax) {
	if syntax.diagnostics {
		release_diagnostics_projection(syntax.diagnostics);
	}
	#if TEST_HOOKS {
		if syntax.owner && atomic_add(*syntax.owner.member_references, -1) > 1 {
			syntax.* = {};
			return;
		}
	}


	if syntax.index {
		release_declaration_index(syntax.index);
	}

	if syntax.snapshot {
		release_snapshot(syntax.snapshot);
	}

	if syntax.owner {
		release_owned_syntax(syntax.owner);
	}

	syntax.* = {};
}

release_mailbox_output :: (mailbox: *Mailbox) {
	if mailbox.syntax.count || mailbox.diagnostics {
		output := *mailbox.retired_output;
		output.syntax = mailbox.syntax;
		output.diagnostics = mailbox.diagnostics;
		session := mailbox.session;
		if session.retired_output_tail {
			session.retired_output_tail.next_retired = output;
		} else {
			session.retired_output_head = output;
		}

		session.retired_output_tail = output;
	}

	mailbox.syntax = [];
	mailbox.diagnostics = null;
}

release_world :: (session: *Session, world: *World) {
	world.references -= 1;
	if world.references {
		return;
	}


	for session.worlds {
		if it == world {
			remove it;
		}
	}

	if session.retired_world_tail {
		session.retired_world_tail.next_retired = world;
	} else {
		session.retired_world_head = world;
	}

	session.retired_world_tail = world;
}

retire_source :: (session: *Session, source: *Source_Backing) {
	source.retired_references += 1;
	if source.retired_references != 1 {
		return;
	}


	if session.retired_source_tail {
		session.retired_source_tail.next_retired = source;
	} else {
		session.retired_source_head = source;
	}

	session.retired_source_tail = source;
}

// Frees terminal operations no registration can observe any more.
// Shutdown is session state as well as an operation; retirement owns its lifetime.
reap :: (session: *Session, operation: *Operation) {
	if !operation.terminal || operation.registrations || operation.kind == .SHUTDOWN {
		return;
	}


	for session.operations {
		if it == operation {
			remove it;
		}
	}

	if operation.kind == .QUERY && operation.query_data.result {
		release_result(session, operation.query_data.result);
	}

	if operation.world {
		release_world(session, operation.world);
	}

	operation.next_retired = session.retired_operations;
	session.retired_operations = operation;
}

reap_all :: (session: *Session) {
	for < session.operations {
		reap(session, it);
	}
}

shutdown_admission_pending :: (session: *Session) -> bool {
	#if TEST_HOOKS {
		if session.faults.ignore_shutdown_admission {
			return false;
		}
	}


	return !!session.active_admissions;
}

shutdown_cleanup_pending :: (session: *Session) -> bool {
	#if TEST_HOOKS {
		if session.faults.ignore_shutdown_cleanup_pin {
			return false;
		}
	}


	return !!session.cleanup_pins;
}

// `.STOPPED` needs every dispatched producer's mailbox consumed; the reserved shutdown operation then completes.
check_stopped :: (session: *Session) {
	#if OS == .WINDOWS {
		if session.store && session.store.started && !session.store.done {
			return;
		}
	}


	if (session.lifecycle != .DRAINING
		|| session.threaded && !session.worker_joined
		|| shutdown_admission_pending(session)
		|| shutdown_cleanup_pending(session)
		|| session.retired_world_head
		|| session.retired_output_head
		|| session.retired_source_head
		|| session.retired_operations
		|| session.retired_results
	) {
		return;
	}



	for session.tasks {
		if it.phase == .RUNNING || it.phase == .STOP_REQUESTED {
			return;
		}
	}


	session.lifecycle = .STOPPED;
	session.shutdown.terminal = true;
	release_reserved(*session.ledger, .IN_FLIGHT_OPERATIONS, 1);
}

maybe_destroy :: (session: *Session) {
	if !session.session_released {
		return;
	}


	for session.registry.slots {
		if it.live {
			return;
		}
	}


	session.retiring = true;
}

destroy_session :: (session: *Session) {
	push_allocator(owner_allocator(session));
	#if OS == .WINDOWS {
		destroy_session_store(session);
	}

	if session.head {
		release_world(session, session.head);
	}

	for session.tasks {
		release_mailbox_output(it.mailbox);
	}

	cleanup_owned(session);

	for session.tasks {
		array_free(it.operations);
		free(it.mailbox);
		free(it);
	}

	while session.retained_task_mailboxes {
		mailbox := session.retained_task_mailboxes;
		session.retained_task_mailboxes = mailbox.next_retained;
		free(mailbox);
	}

	for session.registrations {
		free(it);
	}

	if session.shutdown {
		free(session.shutdown);
	}

	assert(!session.operations.count && !session.worlds.count, "Destroyed a session with live operations or worlds.");
	if session.provider {
		close_provider_model(session.provider);
	}
	array_free(session.registrations);
	array_free(session.operations);
	array_free(session.worlds);
	array_free(session.tasks);
	array_free(session.ready);
	array_free(session.optional_ready);
	array_free(session.completions);
	array_free(session.registry.slots);
	destroy(*session.changed);
	destroy(*session.gate);
	#if TEST_HOOKS {
		for * session.pauses {
			destroy(*it.arrived);
			destroy(*it.proceed);
		}
	}

	if session.shutdown_control && !session.shutdown {
		free(session.shutdown_control);
	}

	release_owner_heap(*session.heap);
	destroy(*session.source_quota.gate);
	#if TEST_HOOKS {
		atomic_add(*session.service.owned_allocations, -1);
		atomic_add(*session.service.owned_bytes, -size_of(Session));
	}
	free(session,, session.service.allocator);
}
