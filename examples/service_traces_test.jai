/*
Local operation tests cannot show that a series of valid actions produces the right editor-visible history.
These traces assert which selections and results should remain observable when updates, work, and lifecycle events compose.

The harness drives authored sequences and compares published syntax against fresh parses of the expected inputs.
Deterministic execution makes failures reproducible; the native-worker configuration checks the same contract there.
*/

// Phase-4 acceptance traces T1-T8 and V1-V8 through the harness host and the deterministic executor.
// Each trace authors its expected selections and outcomes; published syntax is compared with an independent fresh parse of the authored bytes.
// Store-dependent branches (T5 eviction and rehydration, T8 store denial) belong to phase 6, and the X traces to phase 5.
// Run from this directory: jai service_traces_test.jai -x64 -quiet && ./service_traces_test.exe
#import "Basic";
#import "Compiler";
#import "File";
#import "File_Utilities";
#import "Pool";
#import "String";
#import "Thread"(LOAD_THREAD_GROUP = false);

Service :: #import "Jai_Parser/service"(TEST_HOOKS = true, REAL_WORKER = REAL_WORKER, CHECK_WORKER_SCRATCH = REAL_WORKER);
#load "snapshot_oracle.jai";

REAL_WORKER :: #run -> bool {
	arguments := get_build_options().compile_time_command_line;
	assert(!arguments.count || arguments.count == 1 && arguments[0] == "real-worker");
	return !!arguments.count;
};

Parser :: Service.Parser;
VERIFY_ONLY :: false;

FOREVER :: 0xFFFF_FFFF_FFFF_FFFF;

// Accumulates observed service events so tests can check lifecycle and failure ordering.
Trace :: struct {
	name:		string;
	root:		string;
	host:		*Service.Harness_Host;
	session:	*Service.Session;
}

// Records the exact frees of two payload allocations across worker and consumer threads.
Payload_Free_Probe :: struct {
	delegate:	Allocator;
	gate:		Mutex;
	blocks:		[2]*void;
	sizes:		[2]s64;
	frees:		[2]s64;
}

track_payload_free :: (mode: Allocator_Mode, size: s64, old_size: s64, old_memory: *void, data: *void) -> *void {
	probe := data.(*Payload_Free_Probe);
	tracked := false;
	if mode == .FREE && old_memory {
		Service.with_lock(*probe.gate, #code {
			for probe.blocks {
				if it == old_memory {
					assert(old_size == probe.sizes[it_index]);
					probe.frees[it_index] += 1;
					tracked = true;
				}
			}
		});
	}

	return ifx tracked
		then null
		else probe.delegate.proc(mode, size, old_size, old_memory, probe.delegate.data);
}

expect_payload_frees :: (probe: *Payload_Free_Probe, expected: s64) {
	Service.with_lock(*probe.gate, #code {
		for probe.frees {
			assert(it == expected, "Unexpected release count for B payload block %: % (expected %).", it_index, it, expected);
		}
	});
}

// Injects startup allocation failure and tracks backing to verify partial startup cleanup.
Startup_Allocation_Probe :: struct {
	delegate:				Allocator;
	live:					s64;
	scratch_allocations:	s64;
}

	// Measures live and peak bytes delegated upstream by the owner allocator.
	Upstream_Peak_Probe :: struct {
	delegate:	Allocator;
	gate:		Mutex;
	live:		s64;
	peak:		s64;
}

#if OS == .WINDOWS {
	#import "Windows";
	#import "Windows_Utf8";
	trace_kernel32 :: #system_library "kernel32";
	// Windows process-wide counters, separate from the tracked owner backing.
	Process_Memory_Counters :: struct {
		size:						u32;
		page_faults:				u32;
		peak_working_set:			u64;
		working_set:				u64;
		quota_peak_paged_pool:		u64;
		quota_paged_pool:			u64;
		quota_peak_nonpaged_pool:	u64;
		quota_nonpaged_pool:		u64;
		pagefile_usage:				u64;
		peak_pagefile_usage:		u64;
	}
	K32GetProcessMemoryInfo :: (process: HANDLE, counters: *Process_Memory_Counters, size: u32) -> BOOL #foreign trace_kernel32;
	SetFileTime :: (file: HANDLE, creation: *FILETIME, access: *FILETIME, write: *FILETIME) -> BOOL #foreign trace_kernel32;
}

phase7_w5_configured: bool;

main :: () {
	arguments := get_command_line_arguments();
	phase7_w5_configured = arguments.count == 2 && arguments[1] == "--phase7-w5-configured";
	if phase7_w5_configured {
		print("W5 trace quotas: configured; real worker: %\n", REAL_WORKER);
	}
	#if REAL_WORKER {
		if arguments.count == 3 && arguments[1] == "--phase7-p2-batch-smoke" {
			assert(arguments[2] == "reuse" || arguments[2] == "fresh");
			phase7_p2_reuse_trace(arguments[2] == "fresh", pause_free = true);
			return;
		}


		#if OS == .WINDOWS {
			if arguments.count == 3 && arguments[1] == "--phase7-p4-smoke" {
				assert(arguments[2] == "reuse" || arguments[2] == "fresh");
				phase7_p4_trial(arguments[2] == "fresh", 0, false);
				return;
			}


			if arguments.count == 4 && arguments[1] == "--phase7-p4-stress" {
				assert(arguments[2] == "reuse" || arguments[2] == "fresh");
				assert(arguments[3] == "current" || arguments[3] == "two-older");
				phase7_p4_trial(arguments[2] == "fresh", 64, arguments[3] == "two-older");
				return;
			}
		}


		if arguments.count == 2 && arguments[1] == "--phase7-p1-smoke" {
			phase7_p1_smoke(false);
			phase7_p1_smoke(true);
			return;
		}


		if arguments.count > 1 && arguments[1] == "--phase7-p1-trial" {
			assert(arguments.count >= 6 && (arguments[2] == "resident" || arguments[2] == "fresh"));
			trace := Trace.{name = "P1-trial", root = arguments[3]};
			reopen(*trace, owned_bytes = 2 << 30, retained_bytes = 32 << 20);
			files := ([]string).{arguments.count - 5, arguments.data + 5};
			phase7_p1_trial(*trace, arguments[4], files, arguments[2] == "fresh");
			return;
		}


		if arguments.count > 1 && arguments[1] == "--phase7-p2-trial" {
			assert(arguments.count >= 7 && (arguments[2] == "reuse" || arguments[2] == "fresh"));
			trace := Trace.{name = "P2-trial", root = arguments[3]};
			reopen(*trace, owned_bytes = 2 << 30, retained_bytes = 32 << 20);
			files := ([]string).{arguments.count - 5, arguments.data + 5};
			phase7_p2_trial(*trace, arguments[4], files, arguments[2] == "fresh");
			return;
		}

		if arguments.count > 1 && arguments[1] == "--phase7-w4-trial" {
			assert(arguments.count >= 8 && (arguments[2] == "reuse" || arguments[2] == "fresh"));
			assert(arguments[3] == "current" || arguments[3] == "two-older");
			trace := Trace.{name = "W4-trial", root = arguments[4]};
			reopen(*trace, owned_bytes = 4 << 30, retained_bytes = 32 << 20);
			files := ([]string).{arguments.count - 6, arguments.data + 6};
			phase7_p2_trial(*trace, arguments[5], files, arguments[2] == "fresh", w4 = true, two_older = arguments[3] == "two-older");
			return;
		}


		if !phase7_w5_configured {
			trace_owned_startup_budget();
			phase7_p2_reuse_trace(false);
			phase7_p2_reuse_trace(true);
		}
	}

	trace_t1();
	trace_t2();
	trace_t3();
	trace_t4();
	trace_t5();
	trace_t6();
	trace_t7();
	trace_t7(negative_control = true);
	trace_t7(premature_release = true);
	trace_t7(skip_stop = true);
	trace_x2_completion_first();
	trace_t8();
	trace_v1();
	trace_v2();
	trace_v3();
	trace_v4();
	trace_v5();
	trace_v6(false);
	trace_v6(true);
	#if REAL_WORKER {
		trace_v6_independent_members(false);
		trace_v6_independent_members(true);
		trace_v6_independent_members(false, supersede = true);
	}
	trace_v7();
	trace_v8();
	print("Service traces \e[92mPASS\e[0m.\n");
}

start :: (name: string, persistence := false) -> Trace {
	trace: Trace;
	trace.name = name;
	trace.root = sprint("%.build/traces/%", #filepath, name);
	if file_exists(trace.root) {
		delete_directory(trace.root);
	}

	make_directory_if_it_does_not_exist(trace.root, recursive = true);
	reopen(*trace, persistence = persistence);
	return trace;
}

open_trace_host :: (root: string, owned_bytes: s64, retained_bytes: s64 = 1 << 20, persistence := false) -> (failure: Service.Host_Failure, host: *Service.Harness_Host, error: Service.Operation_Error) {
	ceilings: Service.Limits;
	for * ceilings.values {
		it.* = 1 << 20;
	}
	ceilings.values[Service.Limit_Name.OWNED_BYTES] = owned_bytes;
	ceilings.values[Service.Limit_Name.RETAINED_SOURCE_BYTES] = retained_bytes;

	minima: Service.Limits;
	minima.values[Service.Limit_Name.LIVE_HANDLES] = 2;
	minima.values[Service.Limit_Name.IN_FLIGHT_OPERATIONS] = 1;
	request: Service.Limit_Request;
	if phase7_w5_configured {
		request.values[Service.Limit_Name.LIVE_HANDLES] = 128;
		request.values[Service.Limit_Name.IN_FLIGHT_OPERATIONS] = 32;
		request.values[Service.Limit_Name.PENDING_REGISTRATIONS] = 32;
		request.values[Service.Limit_Name.COMPLETION_RECORDS] = 32;
	}
	failure, host, error := Service.open_harness_host(root, ceilings, minima, request, persistence = persistence, store_placement_confirmed = persistence);
	return failure, host, error;
}

reopen :: (trace: *Trace, owned_bytes: s64 = 64 << 20, retained_bytes: s64 = 1 << 20, persistence := false) {
	failure, host, error := open_trace_host(trace.root, owned_bytes, retained_bytes, persistence);
	assert(failure == .NONE, "\e[91m%: host failed to open: % %.\e[0m", trace.name, failure, error);
	trace.host = host;
	trace.session = Service.session_of(host.service, host.session);
}

count_startup_allocation :: (mode: Allocator_Mode, size: s64, old_size: s64, old_memory: *void, data: *void) -> *void {
	probe := data.(*Startup_Allocation_Probe);
	result := probe.delegate.proc(mode, size, old_size, old_memory, probe.delegate.data);
	if mode == .ALLOCATE && result {
		probe.live += 1;
		if size == 2 * 16384 + size_of(Service.Owned_Allocation) {
			probe.scratch_allocations += 1;
		}
	}

	if mode == .FREE && old_memory {
		probe.live -= 1;
	}

	return result;
}

trace_owned_startup_budget :: () {
	probe := Startup_Allocation_Probe.{delegate = context.default_allocator};
	Service.service_test_allocator = {proc = count_startup_allocation, data = *probe};
	defer Service.service_test_allocator = {};

	trace := start("X5-owned-startup-budget");
	startup_bytes := trace.session.heap.charged_bytes;
	compute := trace.session.compute.starting_temporary_storage;
	reaper := trace.session.reaper.starting_temporary_storage;
	assert(trace.session.threaded && compute.data && reaper.data && compute.size == 16384 && reaper.size == 16384);
	assert(compute.data + compute.size == reaper.data);
	scratch_header := (compute.data - size_of(Service.Owned_Allocation)).(*Service.Owned_Allocation);
	assert(scratch_header.heap == *trace.session.heap && scratch_header.size == compute.size + reaper.size);
	closed := Service.close_harness_host(trace.host);
	assert(closed && !trace.host.service.owned_allocations && !trace.host.service.owned_bytes);
	assert(!probe.live && probe.scratch_allocations == 1);

	failure, rejected, error := open_trace_host(trace.root, startup_bytes - 1);
	assert(failure == .SESSION_REJECTED && !rejected);
	assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
	assert(!probe.live && probe.scratch_allocations == 1);

	reopen(*trace, startup_bytes);
	assert(trace.session.heap.charged_bytes == startup_bytes && trace.session.heap.byte_limit == startup_bytes);
	finish(*trace);
	assert(!trace.host.service.owned_allocations && !trace.host.service.owned_bytes);
	assert(!probe.live && probe.scratch_allocations == 2);
}

// Every child registration has been released: only the `.SESSION` handle and, before shutdown, the shutdown reservation remain charged.
finish :: (trace: *Trace) {
	Service.with_lock(
		*trace.session.gate,
		#code {
			ledger := trace.session.ledger;
			stopped := trace.session.lifecycle == .STOPPED;
			for ledger.live {
				name := it_index.(Service.Limit_Name);
				live_expected := ifx name == .LIVE_HANDLES then 1;
				reserved_expected := ifx !stopped && (name == .LIVE_HANDLES || name == .IN_FLIGHT_OPERATIONS) then 1;
				assert(it == live_expected && ledger.reserved[it_index] == reserved_expected, "\e[91m%: ledger % holds % live, % reserved.\e[0m", trace.name, name, it, ledger.reserved[it_index]);
			}
		}
	);

	service := trace.host.service;
	handle := trace.host.session;
	closed, error := Service.close_harness_host(trace.host);
	assert(closed, "\e[91m%: close failed: %.\e[0m", trace.name, error);
	assert(!Service.session_of(service, handle), "\e[91m%: the session survived its final release.\e[0m", trace.name);
	print("% \e[92mPASS\e[0m\n", trace.name);
}

write :: (trace: *Trace, relative: string, text: string) {
	assert(write_entire_file(tprint("%/%", trace.root, relative), text));
}

submit :: (batch: *Service.Host_Batch) -> Service.Handle(.TICKET), []u8 {
	ok, accepted, error := Service.submit_batch(batch);
	assert(ok, "\e[91mSubmit failed: %.\e[0m", error);
	return accepted.ticket, accepted.frontier;
}

reject :: (batch: *Service.Host_Batch, code: Service.Operation_Error_Code) -> Service.Operation_Error {
	ok, _, error := Service.submit_batch(batch);
	assert(!ok && error.code == code, "\e[91mExpected %, got % (accepted %).\e[0m", code, error.code, ok);
	return error;
}

await :: (trace: *Trace, ticket: Service.Handle(.TICKET)) -> Service.Observation {
	ok, waited := Service.wait(trace.host.service, ticket, {clock_identity = trace.host.service.clock_identity, nanoseconds = FOREVER});
	assert(ok && !waited.timed_out);
	return waited.observation;
}

world_of :: (trace: *Trace, ticket: Service.Handle(.TICKET)) -> Service.Handle(.WORLD) {
	observation := await(trace, ticket);
	defer Service.free_observation(*observation);

	if observation.update.kind != .PUBLISHED {
		Service.with_lock(*trace.session.gate, #code {
			assert(false, "\e[91m%: update ended % (failure %, owner bytes %/%).\e[0m", trace.name, observation.update.kind, observation.update.failure, trace.session.heap.charged_bytes, trace.session.heap.byte_limit);
		});
	}
	ok, acquisition := Service.acquire_world(trace.host.service, {kind = .PUBLISHED_UPDATE, update = {ticket = ticket}});
	assert(ok && acquisition.kind == .ACQUIRED);
	return acquisition.world;
}

query :: (trace: *Trace, world: Service.Handle(.WORLD), relative: string, kind: Service.Query_Kind) -> Service.Query_Start {
	ok, start := Service.query(trace.host.service, {version = Service.INTERFACE_VERSION, world = world, document = Service.harness_document(trace.host, relative), kind = kind});
	assert(ok, "\e[91mQuery failed.\e[0m");
	return start;
}

// Independent oracle: the published snapshot equals a fresh parse of the authored bytes under the same filename.
expect_text :: (trace: *Trace, world: Service.Handle(.WORLD), relative: string, text: string) {
	start := query(trace, world, relative, .SYNTAX_SNAPSHOT);
	assert(start.kind == .AVAILABLE, "\e[91m%: % is not available.\e[0m", trace.name, relative);
	expect_result(trace, start.result, relative, text);
	release(trace, start.result);
}

expect_result :: (trace: *Trace, result: Service.Handle(.RESULT), relative: string, text: string) {
	ok, description := Service.read_result(trace.host.service, result);
	assert(ok);
	fresh := Parser.parse_file(copy_string(text), tprint("%/%", trace.root, relative), resolve_identifiers = false);
	check_snapshot(*description.backing.owner.parsed, *fresh);
	status := description.diagnostics_status;
	assert(xx (status.error_count + status.warning_count) == fresh.diagnostics.count, "\e[91m%: diagnostic summary disagrees with the fresh parse.\e[0m", trace.name);
}

release :: (trace: *Trace, handle: Service.Handle($K)) {
	ok, error := Service.release(trace.host.service, handle);
	assert(ok, "\e[91mRelease failed: %.\e[0m", error);
}

selection :: (trace: *Trace, relative: string) -> Service.Tracked_Document {
	described, description := Service.describe_session(trace.host.service, trace.host.session);
	assert(described);
	for description.tracked_document_states {
		if Service.bytes_equal(it.document, Service.harness_document(trace.host, relative)) {
			return it;
		}
	}


	assert(false, "\e[91m% is not tracked.\e[0m", relative);
	return {};
}

frontier :: (trace: *Trace) -> []u8 {
	described, description := Service.describe_session(trace.host.service, trace.host.session);
	assert(described);
	return description.accepted_frontier;
}

disk :: (trace: *Trace, relatives: .. string) -> Service.Handle(.TICKET) {
	batch := Service.begin_batch(trace.host);
	for relatives {
		assert(Service.observe_disk(*batch, it));
	}

	ticket := submit(*batch);
	return ticket;
}

overlay :: (trace: *Trace, relative: string, text: string) -> Service.Handle(.TICKET) {
	batch := Service.begin_batch(trace.host);
	assert(Service.set_overlay(*batch, relative, text));
	ticket := submit(*batch);
	return ticket;
}

phase7_track_upstream :: (mode: Allocator_Mode, size: s64, old_size: s64, old_memory: *void, data: *void) -> *void {
	probe := data.(*Upstream_Peak_Probe);
	result: *void;
	Service.with_lock(*probe.gate, #code {
		result = probe.delegate.proc(mode, size, old_size, old_memory, probe.delegate.data);
		if mode == .ALLOCATE && result {
			probe.live += size;
		} else if mode == .RESIZE && result {
			probe.live += size - old_size;
		} else if mode == .FREE && old_memory {
			probe.live -= old_size;
		}
		assert(probe.live >= 0);
		probe.peak = max(probe.peak, probe.live);
	});
	return result;
}

#if OS == .WINDOWS {
	phase7_check_upstream_probe :: (probe: *Upstream_Peak_Probe) {
		service: Service.Service;
		heap: Service.Owned_Heap;
		heap.service = *service;
		heap.delegate = {proc = phase7_track_upstream, data = probe};
		init(*heap.gate);
		header :: size_of(Service.Owned_Allocation);
		heap.byte_limit = 2 * header + 48;
		memory := Service.owned_allocate(.ALLOCATE, 16, 0, null, *heap);
		assert(memory && probe.live == header + 16);
		rejected := Service.owned_allocate(.RESIZE, 33, 16, memory, *heap);
		assert(!rejected && probe.peak == header + 16);
		memory = Service.owned_allocate(.RESIZE, 32, 16, memory, *heap);
		assert(memory && probe.peak == heap.byte_limit && probe.live == header + 32);
		Service.release_owner_heap(*heap);
		assert(!probe.live && !service.owned_allocations && !service.owned_bytes);
		probe.peak = 0;
	}

	phase7_p4_trial :: (force_fresh: bool, cycles: int, pin_older: bool) {
		probe := Upstream_Peak_Probe.{delegate = context.default_allocator};
		init(*probe.gate);
		defer destroy(*probe.gate);

		phase7_check_upstream_probe(*probe);
		Service.owner_heap_test_allocator = {proc = phase7_track_upstream, data = *probe};
		defer Service.owner_heap_test_allocator = {};

		if cycles {
			phase7_p4_edit_trace(force_fresh, cycles, pin_older);
		} else {
			phase7_p2_reuse_trace(force_fresh);
		}
		assert(!probe.live && probe.peak > 0);
		counters := Process_Memory_Counters.{size = size_of(Process_Memory_Counters)};
		assert(!!K32GetProcessMemoryInfo(GetCurrentProcess(), *counters, counters.size));
		assert(counters.peak_working_set >= counters.working_set && counters.peak_pagefile_usage >= counters.pagefile_usage);
		print(
			"P4 mode=% cycles=% older_leases=% upstream_peak_bytes=% process_peak_working_set_bytes=% process_peak_pagefile_bytes=% final_upstream_bytes=%\n",
			ifx force_fresh
				then "fresh"
				else "reuse",
			cycles,
			ifx pin_older
				then 2
				else 0,
			probe.peak,
			counters.peak_working_set,
			counters.peak_pagefile_usage,
			probe.live
		);
	}
}

phase7_p4_edit_trace :: (force_fresh: bool, cycles: int, pin_older: bool) {
	trace := start("P4-stress");
	main_file :: "main.jai";
	files := string.[main_file, "steady_1.jai", "steady_2.jai", "steady_3.jai", "steady_4.jai", "steady_5.jai", "steady_6.jai", "steady_7.jai"];
	documents: [files.count][]u8;
	seed_batch := Service.begin_batch(trace.host);
	for files {
		write(*trace, it, ifx it_index == 0 then "value :: 0;" else "steady :: 7;");
		assert(Service.observe_disk(*seed_batch, it));
		documents[it_index] = Service.harness_document(trace.host, it);
	}
	seed_ticket, seed_frontier := submit(*seed_batch);
	free(seed_frontier.data);
	seed := world_of(*trace, seed_ticket);
	release(*trace, seed_ticket);
	if !pin_older {
		release(*trace, seed);
	}
	Service.with_lock(*trace.session.gate, #code {
		trace.session.reuse_unchanged_members = true;
		trace.session.faults.force_fresh_analysis = force_fresh;
	});

	first_edit: Service.Handle(.WORLD);
	for 1..cycles {
		mark := get_temporary_storage_mark();
		defer set_temporary_storage_mark(mark);

		text := tprint("value :: %;", it);
		current, ticket := phase7_publish_edit(*trace, main_file, text, documents);
		for files {
			phase7_check_p4_syntax(*trace, current, documents[it_index], it, ifx it_index == 0 then text else "steady :: 7;");
		}
		release(*trace, ticket);
		if pin_older && it == 1 {
			first_edit = current;
		} else {
			release(*trace, current);
		}
	}

	if pin_older {
		phase7_check_p4_syntax(*trace, seed, documents[0], main_file, "value :: 0;");
		phase7_check_p4_syntax(*trace, first_edit, documents[0], main_file, "value :: 1;");
		release(*trace, first_edit);
		release(*trace, seed);
	}
	finish(*trace);
	assert(!trace.host.service.owned_allocations && !trace.host.service.owned_bytes);
	for documents {
		free(it.data);
	}
}

phase7_check_p4_syntax :: (trace: *Trace, world: Service.Handle(.WORLD), document: []u8, relative: string, text: string) {
	ok, start := Service.query(trace.host.service, {version = Service.INTERFACE_VERSION, world = world, document = document, kind = .SYNTAX_SNAPSHOT});
	assert(ok && start.kind == .AVAILABLE);
	defer release(trace, start.result);

	read_ok, result := Service.read_result(trace.host.service, start.result);
	assert(read_ok);
	marked_revision := Service.source_revision_of(xx text);
	defer free(marked_revision.data);

	assert(Service.bytes_equal(result.source_revision, marked_revision));
	fresh := Service.try_own_parse(text, tprint("%/%", trace.root, relative));
	assert(fresh != null);
	defer Service.release_owned_syntax(fresh);

	check_snapshot(*result.backing.owner.parsed, *fresh.parsed);
}

phase7_p2_reuse_trace :: (force_fresh: bool, pause_free := false) {
	trace := start(ifx force_fresh then "P2-fresh" else "P2-reuse");
	write(*trace, "main.jai", "before :: 1;");
	write(*trace, "steady.jai", "steady :: 7;");
	seed_ticket := disk(*trace, "main.jai", "steady.jai");
	seed := world_of(*trace, seed_ticket);
	steady := query(*trace, seed, "steady.jai", .SYNTAX_DECLARATION_INDEX);
	assert(steady.kind == .AVAILABLE);
	read_ok, old := Service.read_result(trace.host.service, steady.result);
	assert(read_ok && old.index.entries.count == 1);
	Service.with_lock(*trace.session.gate, #code {
		trace.session.reuse_unchanged_members = true;
		trace.session.faults.force_fresh_analysis = force_fresh;
		trace.session.capture_all_batch_documents = pause_free;
	});

	current: Service.Handle(.WORLD);
	ticket: Service.Handle(.TICKET);
	if pause_free {
		batch := Service.begin_batch(trace.host);
		assert(Service.set_overlay(*batch, "main.jai", "after :: 2;"));
		submitted, frontier := submit(*batch);
		free(frontier.data);
		ticket = submitted;
		current = world_of(*trace, ticket);
	} else {
		documents := ([]u8).[Service.harness_document(trace.host, "main.jai"), Service.harness_document(trace.host, "steady.jai")];
		current, ticket = phase7_publish_edit(*trace, "main.jai", "after :: 2;", documents);
	}
	changed := query(*trace, current, "main.jai", .SYNTAX_SNAPSHOT);
	unchanged := query(*trace, current, "steady.jai", .SYNTAX_DECLARATION_INDEX);
	assert(changed.kind == .AVAILABLE && unchanged.kind == .AVAILABLE);
	expect_result(*trace, changed.result, "main.jai", "after :: 2;");
	next_ok, next := Service.read_result(trace.host.service, unchanged.result);
	assert(next_ok && (next.index == old.index) == !force_fresh);
	assert(!Service.bytes_equal(next.world_identity.([]u8), old.world_identity.([]u8)) && Service.bytes_equal(next.source_revision, old.source_revision));
	release(*trace, steady.result);
	release(*trace, seed);
	release(*trace, seed_ticket);
	expect_result(*trace, unchanged.result, "steady.jai", "steady :: 7;");
	release(*trace, changed.result);
	release(*trace, unchanged.result);
	release(*trace, current);
	release(*trace, ticket);
	finish(*trace);
	assert(!trace.host.service.owned_allocations && !trace.host.service.owned_bytes);
}

phase7_publish_edit :: (trace: *Trace, relative: string, text: string, documents: [][]u8) -> Service.Handle(.WORLD), Service.Handle(.TICKET) {
	Service.arm_pause(trace.session, .PUBLICATION);
	batch := Service.begin_batch(trace.host);
	assert(Service.set_overlay(*batch, relative, text));
	edit_ticket, edited_frontier := submit(*batch);
	assert(Service.await_pause(trace.session, .PUBLICATION));
	accepted_ok, accepted := Service.request_analysis(
		trace.host.service,
		trace.host.session,
		{
			version = Service.INTERFACE_VERSION,
			expected_frontier = edited_frontier,
			documents = documents,
		}
	);
	assert(accepted_ok);
	free(accepted.frontier.data);
	free(edited_frontier.data);
	Service.resume_pause(trace.session, .PUBLICATION);
	current := world_of(trace, accepted.ticket);
	release(trace, edit_ticket);
	return current, accepted.ticket;
}

phase7_p2_trial :: (trace: *Trace, active: string, files: []string, force_fresh: bool, w4 := false, two_older := false) {
	filename := tprint("%/%", trace.root, active);
	base, read_ok := read_entire_file(filename);
	assert(read_ok);
	defer free(base.data);

	seed_batch := Service.begin_batch(trace.host);
	steady: string;
	for files {
		assert(Service.observe_disk(*seed_batch, it));
		if it != active && !steady {
			steady = it;
		}
	}
	assert(!!steady);
	seed_ticket, seed_frontier := submit(*seed_batch);
	seed := world_of(trace, seed_ticket);
	free(seed_frontier.data);
	release(trace, seed);
	release(trace, seed_ticket);
	Service.with_lock(*trace.session.gate, #code {
		trace.session.capture_all_batch_documents = true;
		trace.session.reuse_unchanged_members = true;
		trace.session.faults.force_fresh_analysis = force_fresh;
	});

	stages := string.["setup", "body", "interface", "layout", "malformed", "repair"];
	suffixes := string.[
		"phase7_probe_68e2 :: (input: s32) -> s32 { return input + 1; }",
		"phase7_probe_68e2 :: (input: s32) -> s32 { return input + 2; }",
		"phase7_probe_68e2 :: (input: s64) -> s64 { return input + 2; }",
		"phase7_probe_68e2 :: (input: s64) -> s64 {\n\treturn input + 2;\n}",
		"phase7_probe_68e2 :: (input: s64) -> s64 {\n\treturn input + ;\n}",
		"phase7_probe_68e2 :: (input: s64) -> s64 {\n\treturn input + 3;\n}",
	];
	previous_world: Service.Handle(.WORLD);
	previous_index: Service.Handle(.RESULT);
	older: [2] Service.Handle(.WORLD);
	layout_errors: u64;
	for suffixes {
		mark := get_temporary_storage_mark();
		defer set_temporary_storage_mark(mark);

		text := tprint("%\n%\n", base, it);
		batch := Service.begin_batch(trace.host);
		assert(Service.set_overlay(*batch, active, text));
		Service.with_lock(*trace.session.gate, #code {
			trace.session.measure_worker = true;
			trace.session.worker_timing = {};
		});

		started := current_time_monotonic();
		ticket, frontier := submit(*batch);
		world := world_of(trace, ticket);
		syntax := query(trace, world, active, .SYNTAX_SNAPSHOT);
		index := query(trace, world, active, .SYNTAX_DECLARATION_INDEX);
		assert(syntax.kind == .AVAILABLE && index.kind == .AVAILABLE);
		syntax_ok, syntax_result := Service.read_result(trace.host.service, syntax.result);
		index_ok, index_result := Service.read_result(trace.host.service, index.result);
		elapsed := phase7_time_ns(current_time_monotonic() - started);
		assert(syntax_ok && index_ok);

		timing: Service.Worker_Test_Timing;
		Service.with_lock(*trace.session.gate, #code {
			timing = trace.session.worker_timing;
		});

		assert(timing.deliveries == 1);
		phase7_p2_check_edit(text, filename, *syntax_result, *index_result);
		errors := syntax_result.diagnostics_status.error_count;
		if stages[it_index] == {
			case "layout";
				layout_errors = errors;
			case "malformed";
				assert(errors > layout_errors);
			case "repair";
				assert(errors == layout_errors);
		}

		if w4 {
			print("W4 stage=% active=% revision=% suffix=%\n", stages[it_index], active, syntax_result.source_revision, it);
			release(trace, syntax.result);
			release(trace, index.result);
			release(trace, ticket);
			free(frontier.data);
			if two_older && it_index < older.count {
				older[it_index] = world;
			} else {
				release(trace, world);
			}
			continue;
		}


		steady_index := query(trace, world, steady, .SYNTAX_DECLARATION_INDEX);
		assert(steady_index.kind == .AVAILABLE);
		if it_index {
			old_ok, old := Service.read_result(trace.host.service, previous_index);
			new_ok, current := Service.read_result(trace.host.service, steady_index.result);
			assert(old_ok && new_ok && (old.index == current.index) == !force_fresh);
			assert(Service.bytes_equal(old.source_revision, current.source_revision));
			assert(!Service.bytes_equal(old.world_identity.([]u8), current.world_identity.([]u8)));
			release(trace, previous_index);
			release(trace, previous_world);
			print(
				"P2 sample mode=% stage=% elapsed_ns=% parse_ns=% snapshot_ns=% index_ns=% publication_ns=%\n",
				ifx force_fresh
					then "fresh"
					else "reuse",
				stages[it_index],
				elapsed,
				phase7_time_ns(timing.parse),
				phase7_time_ns(timing.snapshot),
				phase7_time_ns(timing.index),
				phase7_time_ns(timing.publication)
			);
		}

		previous_world = world;
		previous_index = steady_index.result;
		release(trace, syntax.result);
		release(trace, index.result);
		release(trace, ticket);
		free(frontier.data);
	}

	if w4 {
		phase7_w4_extra_edits(trace, active, steady, base, suffixes[suffixes.count - 1]);
		if two_older {
			for older {
				expect_text(trace, it, active, tprint("%\n%\n", base, suffixes[it_index]));
				release(trace, it);
			}
		}
		finish(trace);
		assert(!trace.host.service.owned_allocations && !trace.host.service.owned_bytes);
		return;
	}


	teardown_started := current_time_monotonic();
	release(trace, previous_index);
	release(trace, previous_world);
	finish(trace);
	assert(!trace.host.service.owned_allocations && !trace.host.service.owned_bytes);
	print("P2 teardown_ns=%\n", phase7_time_ns(current_time_monotonic() - teardown_started));
}

phase7_w4_extra_edits :: (trace: *Trace, active: string, steady: string, base: string, repaired_suffix: string) {
	steady_path := tprint("%/%", trace.root, steady);
	steady_base, read_ok := read_entire_file(steady_path);
	assert(read_ok);
	defer free(steady_base);

	SAVED_TRIVIA :: "// phase7 saved trivia";
	LIVE_TRIVIA :: "// phase7 newer trivia";
	STEADY_TRIVIA :: "// phase7 batch trivia";
	saved := tprint("%\n%\n%\n", base, repaired_suffix, SAVED_TRIVIA);
	live := tprint("%\n%\n%\n", base, LIVE_TRIVIA, repaired_suffix);
	steady_edit := tprint("%\n%\n", steady_base, STEADY_TRIVIA);

	batch := Service.begin_batch(trace.host);
	assert(Service.set_overlay(*batch, active, saved));
	assert(Service.set_overlay(*batch, steady, steady_edit));
	ticket, frontier := submit(*batch);
	world := world_of(trace, ticket);
	expect_text(trace, world, active, saved);
	expect_text(trace, world, steady, steady_edit);
	installation := selection(trace, active).overlay_installation_revision;
	release(trace, world);
	release(trace, ticket);
	free(frontier.data);
	print("W4 stage=trivia-batch active=% append-after-repair=% steady=% append-after-base=%\n", active, SAVED_TRIVIA, steady, STEADY_TRIVIA);

	assert(write_entire_file(tprint("%/%", trace.root, active), saved));
	defer assert(write_entire_file(tprint("%/%", trace.root, active), base));

	batch = Service.begin_batch(trace.host);
	assert(Service.set_overlay(*batch, active, live));
	ticket, frontier = submit(*batch);
	updated := await(trace, ticket);
	assert(updated.update.kind == .PUBLISHED);
	Service.free_observation(*updated);
	live_installation := selection(trace, active).overlay_installation_revision;
	assert(!Service.bytes_equal(installation, live_installation));
	release(trace, ticket);
	free(frontier.data);

	batch = Service.begin_batch(trace.host);
	assert(Service.ack_save(*batch, active, installation));
	ticket, frontier = submit(*batch);
	world = world_of(trace, ticket);
	state := selection(trace, active);
	disk_revision := Service.source_revision_of(xx saved);
	defer free(disk_revision.data);

	assert(state.selection == .OVERLAY && Service.bytes_equal(state.disk_source_revision, disk_revision));
	assert(Service.bytes_equal(state.overlay_installation_revision, live_installation));
	for 1..3 {
		expect_text(trace, world, active, live);
		expect_text(trace, world, steady, steady_edit);
	}
	release(trace, world);
	release(trace, ticket);
	free(frontier.data);
	print("W4 stage=save-race-and-unchanged active=% insert-before-repair=% ack=prior-installation repeat=3\n", active, LIVE_TRIVIA);

	batch = Service.begin_batch(trace.host);
	assert(Service.reset_overlay(*batch, active));
	assert(Service.reset_overlay(*batch, steady));
	ticket, frontier = submit(*batch);
	world = world_of(trace, ticket);
	expect_text(trace, world, active, saved);
	expect_text(trace, world, steady, steady_base);
	assert(selection(trace, active).selection == .DISK && selection(trace, steady).selection == .DISK);
	release(trace, world);
	release(trace, ticket);
	free(frontier.data);
	print("W4 stage=reset active=% steady=%\n", active, steady);
}

phase7_p2_check_edit :: (text: string, filename: string, syntax: *Service.Result_Description, index: *Service.Result_Description) {
	revision := Service.source_revision_of(xx text);
	defer free(revision.data);

	assert(Service.bytes_equal(syntax.source_revision, revision) && Service.bytes_equal(index.source_revision, revision));
	assert(Service.bytes_equal(syntax.world_identity.([]u8), index.world_identity.([]u8)));
	fresh := Service.try_own_parse(text, filename);
	assert(fresh != null);
	defer Service.release_owned_syntax(fresh);

	check_snapshot(*syntax.backing.owner.parsed, *fresh.parsed);
	snapshot_fault, snapshot := Service.project_snapshot(fresh);
	assert(snapshot_fault.failure == .NONE);
	defer Service.release_snapshot(snapshot);

	index_fault, expected := Service.project_declaration_index(snapshot);
	assert(index_fault.failure == .NONE);
	defer Service.release_declaration_index(expected);

	phase7_check_index(index.index, expected);
}

phase7_p1_smoke :: (force_fresh: bool) {
	RELATIVE :: "main.jai";
	TEXT :: "value :: 42;";
	trace := start("P1-smoke");
	write(*trace, RELATIVE, TEXT);
	phase7_p1_trial(*trace, RELATIVE, string.[RELATIVE], force_fresh, authored_name = "value");
}

phase7_p1_trial :: (trace: *Trace, active: string, files: []string, force_fresh: bool, authored_name := "") {
	filename := tprint("%/%", trace.root, active);
	text, read_ok := read_entire_file(filename);
	assert(read_ok);
	defer free(text.data);

	batch := Service.begin_batch(trace.host);
	documents := NewArray(files.count, []u8,, temp);
	for files {
		assert(Service.observe_disk(*batch, it));
		documents[it_index] = Service.harness_document(trace.host, it);
	}
	seed_ticket := submit(*batch);
	seed := await(trace, seed_ticket);
	assert(seed.update.kind == .PUBLISHED);
	release(trace, seed_ticket);
	Service.with_lock(*trace.session.gate, #code {
		trace.session.faults.force_fresh_analysis = force_fresh;
		trace.session.measure_worker = true;
	});

	started_at := current_time_monotonic();
	ok, accepted, error := Service.request_analysis(
		trace.host.service,
		trace.host.session,
		{
			version = Service.INTERFACE_VERSION,
			expected_frontier = seed.provider_frontier,
			documents = documents,
		}
	);
	assert(ok, "P1 analysis submission rejected: %", error);
	completed := await(trace, accepted.ticket);
	assert(completed.kind == .UPDATE && completed.update.kind == .PUBLISHED, "P1 publication failed: % %", completed.kind, completed.update);
	acquired, acquisition := Service.acquire_world(trace.host.service, {kind = .PUBLISHED_UPDATE, update = {ticket = accepted.ticket}});
	assert(acquired && acquisition.kind == .ACQUIRED);
	world := acquisition.world;
	snapshot := query(trace, world, active, .SYNTAX_SNAPSHOT);
	index := query(trace, world, active, .SYNTAX_DECLARATION_INDEX);
	assert(snapshot.kind == .AVAILABLE && index.kind == .AVAILABLE);
	snapshot_ok, syntax_result := Service.read_result(trace.host.service, snapshot.result);
	index_ok, index_result := Service.read_result(trace.host.service, index.result);
	elapsed, clock_ok := to_nanoseconds(current_time_monotonic() - started_at);
	assert(clock_ok && elapsed >= 0 && snapshot_ok && index_ok);
	timing: Service.Worker_Test_Timing;
	Service.with_lock(*trace.session.gate, #code {
		timing = trace.session.worker_timing;
	});
	assert(timing.deliveries == (ifx force_fresh then 1 else 0));

	assert(Service.bytes_equal(accepted.frontier, seed.provider_frontier));
	assert(Service.bytes_equal(syntax_result.world_identity.([]u8), seed.update.world_identity.([]u8)) != force_fresh);
	assert(Service.bytes_equal(syntax_result.world_identity.([]u8), completed.update.world_identity.([]u8)));
	assert(Service.bytes_equal(syntax_result.world_identity.([]u8), index_result.world_identity.([]u8)));
	revision := Service.source_revision_of(xx text);
	defer free(revision.data);

	assert(Service.bytes_equal(syntax_result.source_revision, revision) && Service.bytes_equal(index_result.source_revision, revision));
	fresh := Service.try_own_parse(text, filename);
	assert(fresh != null);
	check_snapshot(*syntax_result.backing.owner.parsed, *fresh.parsed);
	projection_fault, fresh_snapshot := Service.project_snapshot(fresh);
	assert(projection_fault.failure == .NONE);
	index_fault, fresh_index := Service.project_declaration_index(fresh_snapshot);
	assert(index_fault.failure == .NONE);
	phase7_check_index(index_result.index, fresh_index);
	Service.release_declaration_index(fresh_index);
	Service.release_snapshot(fresh_snapshot);
	Service.release_owned_syntax(fresh);
	if authored_name {
		assert(index_result.index.entries.count == 1);
		name := index_result.index.entries[0].name;
		assert(name.kind == .SPELLED && Service.bytes_equal(name.spelled.spelling_bytes, xx authored_name));
	}

	teardown_started := current_time_monotonic();
	release(trace, index.result);
	release(trace, snapshot.result);
	release(trace, world);
	release(trace, accepted.ticket);
	Service.free_observation(*completed);
	Service.free_observation(*seed);
	finish(trace);
	teardown := phase7_time_ns(current_time_monotonic() - teardown_started);
	print(
		"P1 sample mode=% elapsed_ns=% parse_ns=% snapshot_ns=% index_ns=% publication_ns=% teardown_ns=%\n",
		ifx force_fresh
			then "fresh"
			else "resident",
		elapsed,
		phase7_time_ns(timing.parse),
		phase7_time_ns(timing.snapshot),
		phase7_time_ns(timing.index),
		phase7_time_ns(timing.publication),
		teardown
	);
}

phase7_time_ns :: (duration: Apollo_Time) -> s64 {
	nanoseconds, ok := to_nanoseconds(duration);
	assert(ok && nanoseconds >= 0);
	return nanoseconds;
}

phase7_check_index :: (actual: *Service.Declaration_Index, expected: *Service.Declaration_Index) {
	storage: Pool;
	set_allocators(*storage);
	defer release(*storage);

	push_allocator({proc = pool_allocator_proc, data = *storage});
	state := Oracle_State.{compare_extension = phase7_check_origin};
	assert(actual.entries.count == expected.entries.count);
	matched := oracle_field(*state, *actual.coverage, *expected.coverage, "index.coverage")
		&& oracle_field(*state, *actual.shared_regions, *expected.shared_regions, "index.shared_regions");
	for * actual.entries {
		if !matched {
			break;
		}


		other := *expected.entries[it_index];
		entry_path := tprint("index.entries[%]", it_index);
		matched = phase7_check_index_entry(*state, it, other, entry_path);
	}

	cursor: s64;
	while matched && cursor < state.pending.count {
		entry := state.pending[cursor];
		matched = oracle_value(*state, entry.info, entry.actual, entry.expected, entry.path);
		cursor += 1;
	}

	assert(matched, "Declaration index disagrees with fresh projection: %", state.error);
}

phase7_check_origin :: (state: *Oracle_State, info: *Type_Info, actual: *void, expected: *void, path: string) -> bool, bool {
	if info != type_info(Service.Origin) {
		return false, false;
	}


	left := actual.(*Service.Origin);
	right := expected.(*Service.Origin);
	if left.kind != right.kind {
		return true, oracle_fail(state, path, "origin tag differs");
	}


	if left.kind == {
		case .SOURCE;		return true, oracle_field(state, *left.span, *right.span, path);
		case .INSERTED;		return true, oracle_field(state, *left.inserted, *right.inserted, path);
		case .UNLOCATED;	return true, oracle_field(state, *left.reason, *right.reason, path);
	}


	return true, oracle_fail(state, path, "unknown origin tag");
}

phase7_check_index_entry :: (state: *Oracle_State, actual: *Service.Index_Entry, expected: *Service.Index_Entry, path: string) -> bool {
	if (actual.local_entry_id != expected.local_entry_id || actual.declaration_node_id != expected.declaration_node_id
		|| actual.syntax_kind != expected.syntax_kind || actual.name.kind != expected.name.kind || actual.recovery_status.kind != expected.recovery_status.kind
	) {
		return oracle_fail(state, path, "entry identity or tag differs");
	}


	if actual.name.kind == {
		case .SPELLED;
			if !oracle_field(state, *actual.name.spelled, *expected.name.spelled, path) {
				return false;
			}

		case .MISSING;
			if !oracle_field(state, *actual.name.missing_origin, *expected.name.missing_origin, path) {
				return false;
			}

		case .UNMAPPED;
			if !oracle_field(state, *actual.name.unmapped, *expected.name.unmapped, path) {
				return false;
			}
	}


	if actual.recovery_status.kind == .UNCLASSIFIED && !oracle_field(state, *actual.recovery_status.reason, *expected.recovery_status.reason, path) {
		return false;
	}


	return oracle_field(state, *actual.declaration_origin, *expected.declaration_origin, path)
		&& oracle_field(state, *actual.container, *expected.container, path)
		&& oracle_field(state, *actual.visibility_syntax, *expected.visibility_syntax, path)
		&& oracle_field(state, *actual.program_export_syntax, *expected.program_export_syntax, path);
}

// T1: capture disk A, notify overlay B, await B and query it; no semantic promise, and A's leased results stay exact.
trace_t1 :: () {
	trace := start("T1");
	write(*trace, "a.jai", "a :: 1;");
	ticket_a := disk(*trace, "a.jai");
	world_a := world_of(*trace, ticket_a);
	leased_a := query(*trace, world_a, "a.jai", .SYNTAX_SNAPSHOT);

	ticket_b := overlay(*trace, "a.jai", "b :: (x: int) -> int { return x; }");
	world_b := world_of(*trace, ticket_b);
	expect_text(*trace, world_b, "a.jai", "b :: (x: int) -> int { return x; }");
	semantic := query(*trace, world_b, "a.jai", .SEMANTIC_QUERY);
	assert(semantic.kind == .TERMINAL && semantic.observation.query.kind == .UNSUPPORTED);
	reusable_task: *Service.Task;
	retired_mailbox: *Service.Mailbox;
	Service.with_lock(*trace.session.gate, #code {
		for < trace.session.tasks {
			if it.phase != .TERMINAL {
				continue;
			}


			if !reusable_task && it.reusable {
				reusable_task = it;
				retired_mailbox = it.mailbox;
			}

			it.world = null;
		}

		assert(reusable_task && retired_mailbox && retired_mailbox.consumed);
	});
	ticket_c := overlay(*trace, "a.jai", "c :: 3;");
	world_c := world_of(*trace, ticket_c);
	Service.with_lock(*trace.session.gate, #code {
		assert(reusable_task.world && reusable_task.kind == .PARSE_INDEX);
		assert(reusable_task.mailbox && reusable_task.mailbox != retired_mailbox);
	});
	expect_text(*trace, world_c, "a.jai", "c :: 3;");
	expect_result(*trace, leased_a.result, "a.jai", "a :: 1;");

	release(*trace, leased_a.result);
	for Service.Handle(.WORLD).[world_a, world_b, world_c] {
		release(*trace, it);
	}

	for Service.Handle(.TICKET).[ticket_a, ticket_b, ticket_c] {
		release(*trace, it);
	}

	finish(*trace);
}

// T2: a stale source base and an invalid range each reject atomically with B unchanged; a full replacement then succeeds.
trace_t2 :: () {
	trace := start("T2");
	ticket_a := overlay(*trace, "a.jai", "a :: 1;");
	await(*trace, ticket_a);
	ticket_b := overlay(*trace, "a.jai", "b :: 2;");
	world_b := world_of(*trace, ticket_b);
	before := frontier(*trace);

	stale := Service.begin_batch(trace.host);
	assert(Service.edit_overlay(*stale, "a.jai", [{start_byte = 0, end_byte = 1, replacement = xx "x"}]));
	stale.events[0].edit_overlay.base_source_revision = Service.source_revision_of(xx "a :: 1;");
	error := reject(*stale, .BASE_MISMATCH);
	assert(error.scope == .SOURCE);

	invalid := Service.begin_batch(trace.host);
	assert(Service.edit_overlay(*invalid, "a.jai", [{start_byte = 0, end_byte = 1, replacement = xx "c"}, {start_byte = 5, end_byte = 100}]));
	error = reject(*invalid, .INVALID_ARGUMENT);
	assert(error.rule == .OUT_OF_RANGE);

	assert(Service.bytes_equal(frontier(*trace), before), "\e[91mA rejected batch advanced the frontier.\e[0m");
	assert(Service.bytes_equal(selection(*trace, "a.jai").overlay_source_revision, Service.source_revision_of(xx "b :: 2;")));
	expect_text(*trace, world_b, "a.jai", "b :: 2;");

	ticket_c := overlay(*trace, "a.jai", "c :: 3;");
	world_c := world_of(*trace, ticket_c);
	expect_text(*trace, world_c, "a.jai", "c :: 3;");

	for Service.Handle(.WORLD).[world_b, world_c] {
		release(*trace, it);
	}

	for Service.Handle(.TICKET).[ticket_a, ticket_b, ticket_c] {
		release(*trace, it);
	}

	finish(*trace);
}

// T3: B's save is acknowledged after a newer byte-identical overlay C: disk points at B and C stays selected.
trace_t3 :: () {
	trace := start("T3");
	ticket_b := overlay(*trace, "a.jai", "b :: 2;");
	await(*trace, ticket_b);
	installation_b := selection(*trace, "a.jai").overlay_installation_revision;
	write(*trace, "a.jai", "b :: 2;");

	ticket_c := overlay(*trace, "a.jai", "b :: 2;");
	await(*trace, ticket_c);
	installation_c := selection(*trace, "a.jai").overlay_installation_revision;
	assert(!Service.bytes_equal(installation_b, installation_c), "\e[91mEqual bytes reused the installation stamp.\e[0m");

	batch := Service.begin_batch(trace.host);
	assert(Service.ack_save(*batch, "a.jai", installation_b));
	ticket_save := submit(*batch);
	world := world_of(*trace, ticket_save);
	state := selection(*trace, "a.jai");
	assert(state.selection == .OVERLAY && Service.bytes_equal(state.overlay_installation_revision, installation_c), "\e[91mThe late acknowledgement discarded C.\e[0m");
	assert(Service.bytes_equal(state.disk_source_revision, Service.source_revision_of(xx "b :: 2;")));
	expect_text(*trace, world, "a.jai", "b :: 2;");

	release(*trace, world);
	for Service.Handle(.TICKET).[ticket_b, ticket_c, ticket_save] {
		release(*trace, it);
	}

	finish(*trace);
}

// T4: confirmed reset selects disk A; after a restart B is not selected merely because it existed, and restoring it is a new confirmed event.
trace_t4 :: () {
	PERSISTENCE :: OS == .WINDOWS && REAL_WORKER;
	trace := start("T4 before restart", persistence = PERSISTENCE);
	write(*trace, "a.jai", "a :: 1;");
	ticket_a := disk(*trace, "a.jai");
	await(*trace, ticket_a);
	ticket_b := overlay(*trace, "a.jai", "b :: 2;");
	await(*trace, ticket_b);

	batch := Service.begin_batch(trace.host);
	assert(Service.reset_overlay(*batch, "a.jai"));
	ticket_reset, reset_frontier := submit(*batch);
	defer free(reset_frontier.data);

	world_reset := world_of(*trace, ticket_reset);
	expect_text(*trace, world_reset, "a.jai", "a :: 1;");
	assert(selection(*trace, "a.jai").selection == .DISK);
	release(*trace, world_reset);
	for Service.Handle(.TICKET).[ticket_a, ticket_b, ticket_reset] {
		release(*trace, it);
	}

	#if PERSISTENCE {
		requested, shutdown := Service.request_shutdown(trace.host.service, trace.host.session);
		assert(requested);
		stopped, terminal := Service.wait(trace.host.service, shutdown, .{clock_identity = trace.host.service.clock_identity, nanoseconds = FOREVER});
		assert(stopped && terminal.observation.kind == .SHUTDOWN && terminal.observation.persistence_status.mode == .ENABLED);
		assert(!terminal.observation.persistence_status.diagnostics.count && !terminal.observation.persistence_status.acknowledged_frontier);
		Service.free_observation(*terminal.observation);
		release(*trace, shutdown);
		root_ok, root_path := Service.windows_path_value(tprint("%/.jaiParserCache", trace.root));
		assert(root_ok);
		defer free(root_path.code_units.data);

		root: Service.Store_Windows_Root;
		assert(Service.test_store_admit_windows_root({root_path.code_units.count / 2, xx root_path.code_units.data}, *root) == .NONE);
		store_binding := trace.session.store.binding;
		failure, manifest := Service.test_store_read_committed_manifest(*root, *store_binding, {});
		assert(failure == .NONE && manifest.values[10].number == 3 && manifest.values[12].number == 1);
		assert(Service.bytes_equal(manifest.values[11].bytes, reset_frontier));
		Service.free_store_wire_decoded(*manifest);
		document := Service.document_id(store_binding.provider_namespace, store_binding.document_policy_version, xx "a.jai");
		defer free(document.data);

		path_ok, path := Service.windows_path_value(tprint("%/a.jai", trace.root));
		assert(path_ok);
		defer free(path.code_units.data);

		binding := Service.Document_Binding.{
			document = document,
			absolute_path = path,
			provider_policy_version = store_binding.document_policy_version,
		};
		assert(Service.test_store_read_recovery(*root, *store_binding, *binding, {}) == .NOT_FOUND);
		assert(Service.test_store_close_windows_root(*root));
	}

	finish(*trace);

	trace.name = "T4 after restart";
	reopen(*trace, persistence = PERSISTENCE);
	assert(trace.session.store_mode == ifx PERSISTENCE then .ENABLED else .DISABLED);
	ticket_restart := disk(*trace, "a.jai");
	world_restart := world_of(*trace, ticket_restart);
	expect_text(*trace, world_restart, "a.jai", "a :: 1;");
	assert(!selection(*trace, "a.jai").has_overlay, "\e[91mThe discarded overlay came back after restart.\e[0m");

	batch = Service.begin_batch(trace.host);
	assert(Service.restore_overlay(*batch, "a.jai", "b :: 2;", xx "recovered-b"));
	ticket_restore := submit(*batch);
	world_restore := world_of(*trace, ticket_restore);
	expect_text(*trace, world_restore, "a.jai", "b :: 2;");
	assert(selection(*trace, "a.jai").selection == .RESTORED_OVERLAY);

	for Service.Handle(.WORLD).[world_restart, world_restore] {
		release(*trace, it);
	}

	for Service.Handle(.TICKET).[ticket_restart, ticket_restore] {
		release(*trace, it);
	}

	finish(*trace);
}

// T5: a leased A result stays exact after B is published and A's world and ticket are released; its released handle then rejects, even once its slot is reused.
trace_t5 :: () {
	trace := start("T5");
	ticket_a := overlay(*trace, "a.jai", "a :: 1;");
	world_a := world_of(*trace, ticket_a);
	leased := query(*trace, world_a, "a.jai", .SYNTAX_DECLARATION_INDEX);
	ticket_b := overlay(*trace, "a.jai", "b :: 2;");
	world_b := world_of(*trace, ticket_b);
	leased_b := query(*trace, world_b, "a.jai", .SYNTAX_SNAPSHOT);
	release(*trace, world_a);
	release(*trace, ticket_a);

	expect_result(*trace, leased.result, "a.jai", "a :: 1;");
	expect_result(*trace, leased_b.result, "a.jai", "b :: 2;");
	release(*trace, leased.result);
	stale_ok, _, stale_error := Service.read_result(trace.host.service, leased.result);
	assert(!stale_ok && stale_error.code == .INVALID_HANDLE);

	reused := query(*trace, world_b, "a.jai", .SYNTAX_SNAPSHOT);
	assert(reused.result.slot == leased.result.slot && reused.result.generation == leased.result.generation + 1, "\e[91mThe freed slot was not reused with a new generation.\e[0m");
	stale_ok = Service.read_result(trace.host.service, leased.result);
	assert(!stale_ok, "\e[91mA stale handle reached the reused slot.\e[0m");

	release(*trace, world_b);
	release(*trace, ticket_b);
	expect_result(*trace, leased_b.result, "a.jai", "b :: 2;");
	expect_result(*trace, reused.result, "a.jai", "b :: 2;");
	release(*trace, reused.result);
	release(*trace, leased_b.result);
	stale_b_ok, _, stale_b_error := Service.read_result(trace.host.service, leased_b.result);
	assert(!stale_b_ok && stale_b_error.code == .INVALID_HANDLE);
	finish(*trace);
}

// T6: two waiters share one task; the caller-cancelled one gets no payload, a duplicate completion is rejected and one task ran.
trace_t6 :: () {
	text :: "a :: ;\nb :: 1";

	trace := start("T6");
	ticket := overlay(*trace, "a.jai", text);
	world := world_of(*trace, ticket);
	#if REAL_WORKER {
		Service.arm_pause(trace.session, .PUBLICATION);
	}

	first := query(*trace, world, "a.jai", .SYNTAX_DIAGNOSTICS);
	#if REAL_WORKER {
		assert(Service.await_pause(trace.session, .PUBLICATION));
	}

	second := query(*trace, world, "a.jai", .SYNTAX_DIAGNOSTICS);
	assert(first.kind == .PENDING && second.kind == .PENDING);

	_, cancelled := Service.cancel_waiter(trace.host.service, first.waiter);
	assert(!cancelled.already_terminal && cancelled.observation.query.cancellation == .CALLER);
	#if REAL_WORKER {
		mailbox := Service.last_mailbox(trace.session);
		Service.resume_pause(trace.session, .PUBLICATION);
		_, waited := Service.wait(trace.host.service, second.waiter, {clock_identity = trace.host.service.clock_identity, nanoseconds = FOREVER});
		assert(!waited.timed_out && waited.observation.query.kind == .AVAILABLE);
		Service.free_observation(*waited.observation);
		assert(Service.executor_deliver(trace.session, mailbox) == .REJECTED);
	} else {
		assert(trace.session.ready.count == 1);
		mailbox := Service.executor_dispatch(trace.session);
		assert(!Service.executor_dispatch(trace.session), "\e[91mEquivalent queries dispatched twice.\e[0m");
		assert(Service.executor_deliver(trace.session, mailbox) == .PUBLISHED);
		assert(Service.executor_deliver(trace.session, mailbox) == .REJECTED);
	}

	_, survivor := Service.acquire_result(trace.host.service, second.waiter);
	assert(survivor.kind == .ACQUIRED);
	_, description := Service.read_result(trace.host.service, survivor.result);
	fresh := Parser.parse_file(copy_string(text), tprint("%/a.jai", trace.root), resolve_identifiers = false);
	assert(description.diagnostics.records.count == fresh.diagnostics.count && fresh.diagnostics.count > 0);
	_, late := Service.acquire_result(trace.host.service, first.waiter);
	assert(late.kind == .TERMINAL, "\e[91mThe cancelled waiter received a payload.\e[0m");

	release(*trace, survivor.result);
	for Service.Handle(.WAITER).[first.waiter, second.waiter] {
		release(*trace, it);
	}

	release(*trace, world);
	release(*trace, ticket);
	finish(*trace);
}

expect_x2_completions :: (trace: *Trace, waiters: []Service.Handle(.WAITER), expected: []Service.Observation) {
	assert(waiters.count == expected.count && waiters.count <= 5);
	ok, records := Service.drain_completions(trace.host.service, trace.host.session, 16);
	assert(ok && records.count == waiters.count);
	defer array_free(records);

	seen: [5]bool;
	for * records {
		record := it;
		matched := false;
		for waiters {
			if record.registration.slot != it.slot || record.registration.generation != it.generation {
				continue;
			}


			assert(record.registration.owner_token == it.owner_token && !seen[it_index]);
			seen[it_index] = true;
			matched = true;
			prior := *expected[it_index];
			observation := *record.observation;
			assert(observation.kind == prior.kind);
			assert(Service.bytes_equal(observation.operation_identity.([]u8), prior.operation_identity.([]u8)));
			if prior.kind == .QUERY {
				assert(observation.query.kind == prior.query.kind);
				assert(observation.query.cancellation == prior.query.cancellation);
				assert(Service.bytes_equal(observation.query.result_identity.([]u8), prior.query.result_identity.([]u8)));
			} else {
				assert(prior.kind == .UPDATE && observation.update.kind == prior.update.kind);
			}

			break;
		}

		assert(matched);
		Service.free_observation(*record.observation);
	}
}

trace_x2_completion_first :: () {
	TEXT_B :: "b :: ;";
	trace := start("X2 completion before supersession");
	ticket_b := overlay(*trace, "a.jai", TEXT_B);
	world_b := world_of(*trace, ticket_b);
	#if REAL_WORKER {
		Service.arm_pause(trace.session, .PUBLICATION);
	}
	first := query(*trace, world_b, "a.jai", .SYNTAX_DIAGNOSTICS);
	#if REAL_WORKER {
		assert(Service.await_pause(trace.session, .PUBLICATION));
	}
	second := query(*trace, world_b, "a.jai", .SYNTAX_DIAGNOSTICS);
	assert(first.kind == .PENDING && second.kind == .PENDING);
	#if REAL_WORKER {
		Service.resume_pause(trace.session, .PUBLICATION);
	} else {
		mailbox := Service.executor_dispatch(trace.session);
		assert(mailbox && !Service.executor_dispatch(trace.session));
		assert(Service.executor_deliver(trace.session, mailbox) == .PUBLISHED);
	}

	waiters := Service.Handle(.WAITER).[first.waiter, second.waiter];
	completed: [2]Service.Observation;
	for waiters {
		ok, waited := Service.wait(trace.host.service, it, {clock_identity = trace.host.service.clock_identity, nanoseconds = FOREVER});
		assert(ok && !waited.timed_out && waited.observation.query.kind == .AVAILABLE);
		completed[it_index] = waited.observation;
	}

	ticket_c := overlay(*trace, "a.jai", "c :: 3;");
	world_c := world_of(*trace, ticket_c);
	expect_x2_completions(*trace, waiters, completed);
	expect_x2_completions(*trace, {}, {});
	for waiters {
		prior := *completed[it_index];
		ok, cancelled := Service.cancel_waiter(trace.host.service, it);
		assert(ok && cancelled.already_terminal && cancelled.observation.query.kind == .AVAILABLE);
		assert(Service.bytes_equal(cancelled.observation.operation_identity.([]u8), prior.operation_identity.([]u8)));
		assert(Service.bytes_equal(cancelled.observation.query.result_identity.([]u8), prior.query.result_identity.([]u8)));
		Service.free_observation(*cancelled.observation);
		Service.free_observation(prior);
		acquired_ok, acquired := Service.acquire_result(trace.host.service, it);
		assert(acquired_ok && acquired.kind == .ACQUIRED);
		expect_result(*trace, acquired.result, "a.jai", TEXT_B);
		release(*trace, acquired.result);
		release(*trace, it);
	}
	expect_text(*trace, world_c, "a.jai", "c :: 3;");
	release(*trace, world_c);
	release(*trace, ticket_c);
	release(*trace, world_b);
	release(*trace, ticket_b);
	finish(*trace);
}

// T7: newer source C supersedes B's pending update and its waiters and cancels B's running query work; nothing late publishes and nothing is reissued.
trace_t7 :: (negative_control := false, premature_release := false, skip_stop := false) {
	probe := Payload_Free_Probe.{delegate = context.default_allocator};
	init(*probe.gate);
	defer destroy(*probe.gate);

	Service.service_test_allocator = {proc = track_payload_free, data = *probe};
	defer {
		Service.service_test_allocator = {};
		for probe.blocks {
			if it {
				probe.delegate.proc(.FREE, 0, probe.sizes[it_index], it, probe.delegate.data);
			}
		}
	}

	name :=
		ifx premature_release
			then "X2 premature release control"
			else ifx negative_control
				then "T7 published join control"
				else "T7"
	;
	trace := start(ifx skip_stop then "X2 skipped stop control" else name);
	ticket_b := overlay(*trace, "a.jai", "b :: 1;");
	world_b := world_of(*trace, ticket_b);
	retained_b := query(*trace, world_b, "a.jai", .SYNTAX_SNAPSHOT);
	assert(retained_b.kind == .AVAILABLE);
	#if REAL_WORKER {
		Service.arm_pause(trace.session, .PUBLICATION);
	}

	queries: [2]Service.Query_Start;
	for * queries {
		it.* = query(*trace, world_b, "a.jai", .SYNTAX_DIAGNOSTICS);
		assert(it.kind == .PENDING);
	}

	running: *Service.Mailbox;
	#if REAL_WORKER {
		assert(Service.await_pause(trace.session, .PUBLICATION));
		running = Service.last_mailbox(trace.session);
	} else {
		running = Service.executor_dispatch(trace.session);
	}
	projection := running.diagnostics;
	assert(projection && projection.tokens);
	payloads: [2]*void = .[projection, projection.tokens];
	Service.with_lock(*probe.gate, #code {
		for payloads {
			header := (it.(*u8) - size_of(Service.Owned_Allocation)).(*Service.Owned_Allocation);
			assert(header.heap == *trace.session.heap);
			probe.blocks[it_index] = header;
			probe.sizes[it_index] = header.size + size_of(Service.Owned_Allocation);
		}
		assert(probe.blocks[0] != probe.blocks[1]);
	});
	expect_payload_frees(*probe, 0);
	caller_query := query(*trace, world_b, "a.jai", .SYNTAX_DIAGNOSTICS);
	assert(caller_query.kind == .PENDING);
	cancelled_ok, cancelled := Service.cancel_waiter(trace.host.service, caller_query.waiter);
	assert(cancelled_ok && !cancelled.already_terminal && cancelled.observation.query.cancellation == .CALLER);
	Service.with_lock(*trace.session.gate, #code {
		trace.session.faults.retire_stopped_payload_early = premature_release;
		trace.session.faults.skip_running_stop = skip_stop;
	});
	ticket_pending := overlay(*trace, "a.jai", "b :: 2;");
	Service.with_lock(*trace.session.gate, #code {
		trace.session.faults.retire_stopped_payload_early = false;
	});
	update_waiters: [2]Service.Handle(.WAITER);
	for * update_waiters {
		_, observed := Service.observe_ticket(trace.host.service, ticket_pending);
		it.* = observed.waiter;
	}

	ticket_c := overlay(*trace, "a.jai", "c :: 3;");
	Service.with_lock(*trace.session.gate, #code {
		trace.session.faults.skip_running_stop = false;
		assert(!running.consumed && running.task.phase == ifx skip_stop then .RUNNING else .STOP_REQUESTED);
		assert(Service.bytes_equal(running.task.world.members[0].source.bytes, xx "b :: 1;"));
		assert(trace.session.ready.count == 1 && trace.session.ready[0].kind == .PARSE_INDEX);
	});
	obsolete_while_held := query(*trace, world_b, "a.jai", .SYNTAX_DIAGNOSTICS);
	assert(obsolete_while_held.kind == .TERMINAL && obsolete_while_held.observation.query.kind == .CANCELLED);
	assert(obsolete_while_held.observation.query.cancellation == .WORLD_SUPERSEDED && !obsolete_while_held.waiter.owner_token);
	Service.free_observation(*obsolete_while_held.observation);
	completed_waiters := Service.Handle(.WAITER).[caller_query.waiter, queries[0].waiter, queries[1].waiter, update_waiters[0], update_waiters[1]];
	completed: [5]Service.Observation;
	completed[0] = cancelled.observation;
	for queries {
		ok, observation := Service.poll(trace.host.service, it.waiter);
		assert(ok && observation.kind == .QUERY && observation.query.kind == .CANCELLED);
		assert(observation.query.cancellation == .WORLD_SUPERSEDED && !observation.query.result_identity.([]u8).count);
		completed[1 + it_index] = observation;
	}

	for update_waiters {
		_, observation := Service.poll(trace.host.service, it);
		assert(observation.kind == .UPDATE && observation.update.kind == .SUPERSEDED);
		completed[3 + it_index] = observation;
	}
	expect_x2_completions(*trace, completed_waiters, completed);
	expect_x2_completions(*trace, {}, {});
	for 1..completed.count - 1 {
		Service.free_observation(*completed[it]);
	}
	expect_payload_frees(*probe, ifx premature_release then 1 else 0);

	#if REAL_WORKER {
		Service.resume_pause(trace.session, .PUBLICATION);
	} else {
		assert(Service.executor_deliver(trace.session, running) == .DISCARDED, "\e[91mB published a late result.\e[0m");
		assert(trace.session.ready.count == 1, "\e[91mSuperseded work was reissued.\e[0m");
	}
	world_c := world_of(*trace, ticket_c);
	expect_result(*trace, retained_b.result, "a.jai", "b :: 1;");
	release(*trace, retained_b.result);
	Service.with_lock(*trace.session.gate, #code {
		assert(!trace.session.head.syntax[0].diagnostics && !trace.session.ready.count);
	});
	expect_payload_frees(*probe, 1);
	assert(Service.executor_deliver(trace.session, running) == .REJECTED);
	expect_payload_frees(*probe, 1);
	expect_x2_completions(*trace, {}, {});
	obsolete_after_return := query(*trace, world_b, "a.jai", .SYNTAX_DIAGNOSTICS);
	assert(obsolete_after_return.kind == .TERMINAL && obsolete_after_return.observation.query.kind == .CANCELLED);
	assert(obsolete_after_return.observation.query.cancellation == .WORLD_SUPERSEDED && !obsolete_after_return.waiter.owner_token);
	Service.free_observation(*obsolete_after_return.observation);
	for queries {
		poll_ok, late_outcome := Service.poll(trace.host.service, it.waiter);
		assert(poll_ok && late_outcome.query.kind == .CANCELLED && late_outcome.query.cancellation == .WORLD_SUPERSEDED);
		Service.free_observation(*late_outcome);
		acquire_ok, late_payload := Service.acquire_result(trace.host.service, it.waiter);
		assert(acquire_ok && late_payload.kind == .TERMINAL && !late_payload.result.owner_token);
		assert(late_payload.observation.query.cancellation == .WORLD_SUPERSEDED);
		Service.free_observation(*late_payload.observation);
	}
	caller_ok, caller_outcome := Service.poll(trace.host.service, caller_query.waiter);
	assert(caller_ok && caller_outcome.query.kind == .CANCELLED && caller_outcome.query.cancellation == .CALLER);
	assert(Service.bytes_equal(caller_outcome.operation_identity.([]u8), cancelled.observation.operation_identity.([]u8)));
	Service.free_observation(*caller_outcome);
	Service.free_observation(*cancelled.observation);
	caller_acquire_ok, caller_payload := Service.acquire_result(trace.host.service, caller_query.waiter);
	assert(caller_acquire_ok && caller_payload.kind == .TERMINAL && !caller_payload.result.owner_token);
	assert(caller_payload.observation.query.cancellation == .CALLER);
	Service.free_observation(*caller_payload.observation);
	recancel_ok, recancelled := Service.cancel_waiter(trace.host.service, caller_query.waiter);
	assert(recancel_ok && recancelled.already_terminal && recancelled.observation.query.cancellation == .CALLER);
	Service.free_observation(*recancelled.observation);
	release(*trace, caller_query.waiter);
	expect_text(*trace, world_c, "a.jai", "c :: 3;");
	#if REAL_WORKER {
		Service.arm_pause(trace.session, .PUBLICATION);
	}
	first_c := query(*trace, world_c, "a.jai", .SYNTAX_DIAGNOSTICS);
	assert(first_c.kind == .PENDING);
	#if REAL_WORKER {
		assert(Service.await_pause(trace.session, .PUBLICATION));
	}
	second_c := query(*trace, world_c, "a.jai", .SYNTAX_DIAGNOSTICS);
	assert(second_c.kind == .PENDING);
	Service.with_lock(*trace.session.gate, #code {
		active_tasks: s64;
		for trace.session.tasks {
			if it.phase != .TERMINAL {
				active_tasks += 1;
				assert(it.kind == .QUERY_PAYLOAD && it.operations.count == 2 && it.world == trace.session.head);
			}
		}
		assert(active_tasks == 1);
	});
	#if REAL_WORKER {
		Service.resume_pause(trace.session, .PUBLICATION);
	}
	for Service.Handle(.WAITER).[first_c.waiter, second_c.waiter] {
		waited_ok, waited := Service.wait(trace.host.service, it, {clock_identity = trace.host.service.clock_identity, nanoseconds = FOREVER});
		assert(waited_ok && !waited.timed_out && waited.observation.query.kind == .AVAILABLE);
		Service.free_observation(*waited.observation);
		acquired_ok, acquired := Service.acquire_result(trace.host.service, it);
		assert(acquired_ok && acquired.kind == .ACQUIRED);
		expect_result(*trace, acquired.result, "a.jai", "c :: 3;");
		release(*trace, acquired.result);
		release(*trace, it);
	}

	_, published := Service.poll(trace.host.service, ticket_c);
	mailbox_before_join := Service.last_mailbox(trace.session);
	Service.with_lock(*trace.session.gate, #code {
		trace.session.faults.leave_published_join_pending = negative_control;
	});
	ok, joined := Service.request_analysis(trace.host.service, trace.host.session, {
		version = Service.INTERFACE_VERSION,
		expected_frontier = published.provider_frontier,
		documents = [Service.harness_document(trace.host, "a.jai")],
	});
	assert(ok && Service.bytes_equal(joined.frontier, published.provider_frontier));
	_, joined_observation := Service.poll(trace.host.service, joined.ticket);
	resolved := joined_observation.kind == .UPDATE && joined_observation.update.kind == .PUBLISHED;
	assert(resolved == !negative_control);
	if resolved {
		assert(Service.bytes_equal(joined_observation.update.world_identity.([]u8), published.update.world_identity.([]u8)));
	} else {
		assert(joined_observation.kind == .PENDING);
		shutdown_ok, shutdown := Service.request_shutdown(trace.host.service, trace.host.session);
		assert(shutdown_ok);
		cancelled := await(*trace, joined.ticket);
		assert(cancelled.update.kind == .CANCELLED && cancelled.update.cancellation == .SHUTDOWN);
		assert(Service.bytes_equal(cancelled.operation_identity.([]u8), joined_observation.operation_identity.([]u8)));
		Service.free_observation(*cancelled);
		waited_ok, waited := Service.wait(trace.host.service, shutdown, {clock_identity = trace.host.service.clock_identity, nanoseconds = FOREVER});
		assert(waited_ok && !waited.timed_out && waited.observation.kind == .SHUTDOWN);
		Service.free_observation(*waited.observation);
		release(*trace, shutdown);
	}

	assert(!Service.bytes_equal(joined_observation.operation_identity.([]u8), published.operation_identity.([]u8)));
	Service.with_lock(*trace.session.gate, #code {
		assert(!trace.session.ready.count && trace.session.last_dispatched_mailbox == mailbox_before_join);
	});
	Service.free_observation(*joined_observation);
	Service.free_observation(*published);
	release(*trace, joined.ticket);

	for queries {
		release(*trace, it.waiter);
	}

	for update_waiters {
		release(*trace, it);
	}

	for Service.Handle(.WORLD).[world_b, world_c] {
		release(*trace, it);
	}

	for Service.Handle(.TICKET).[ticket_b, ticket_pending, ticket_c] {
		release(*trace, it);
	}

	finish(*trace);
}

// T8 (capability branch): semantic and evaluation requests are terminal and unsupported, create no task, and leave syntax usable.
trace_t8 :: () {
	trace := start("T8");
	described, description := Service.describe_session(trace.host.service, trace.host.session);
	assert(described);
	defer Service.free_description(*description);
	capabilities := description.capabilities;
	assert(capabilities.interface_version == Service.INTERFACE_VERSION);
	assert(capabilities.provider.adapter_schema == Service.SOURCE_PROVIDER_SCHEMA);
	assert(Service.bytes_equal(capabilities.provider.authority_identity, trace.session.provider.descriptor.authority_identity));
	assert(capabilities.tuples.count == 1 && Service.operator ==(capabilities.tuples[0], Service.IMPLEMENTED_SCHEMA_TUPLE));
	adapter := Service.syntax_adapter_descriptor();
	defer free(adapter.data);

	assert(capabilities.syntax_adapters.count == 1 && Service.bytes_equal(capabilities.syntax_adapters[0], adapter));
	assert(Service.bytes_equal(capabilities.clock_identity, trace.host.service.clock_identity));
	supported := Service.supported_query_kinds();
	expected := Service.Query_Kind.[.SYNTAX_SNAPSHOT, .SYNTAX_DIAGNOSTICS, .SYNTAX_DECLARATION_INDEX];
	assert(supported.count == expected.count && capabilities.queries.count == expected.count);
	for expected {
		assert(supported[it_index] == it && capabilities.queries[it_index] == it);
	}

	capabilities.provider.authority_identity[0] ^= 0x7F;
	capabilities.syntax_adapters[0][0] ^= 0x7F;
	capabilities.clock_identity[0] ^= 0x7F;
	capabilities.queries[0] = .SEMANTIC_QUERY;
	read_again, current := Service.describe_session(trace.host.service, trace.host.session);
	assert(read_again);
	defer Service.free_description(*current);

	assert(Service.bytes_equal(current.capabilities.provider.authority_identity, trace.session.provider.descriptor.authority_identity));
	assert(Service.bytes_equal(current.capabilities.syntax_adapters[0], adapter));
	assert(Service.bytes_equal(current.capabilities.clock_identity, trace.host.service.clock_identity));
	assert(current.capabilities.queries[0] == .SYNTAX_SNAPSHOT);

	disk_source :: "a :: 17;";
	write(*trace, "a.jai", disk_source);
	ticket := overlay(*trace, "a.jai", "a :: #run 1 + 1;");
	world := world_of(*trace, ticket);

	#if OS == .WINDOWS {
		trace_host_source_path = tprint("%/a.jai", trace.host.root);
		trace_host_source_opens = 0;
		assert(!Service.test_host_file_attempt);
		Service.test_host_file_attempt = observe_trace_host_source;
		defer {
			Service.test_host_file_attempt = null;
			trace_host_source_path = "";
		}
	}

	tasks := trace.session.tasks.count;
	last_dispatch := trace.session.last_dispatched_mailbox;
	unknown_kind := (255).(Service.Query_Kind);
	for Service.Query_Kind.[.SEMANTIC_QUERY, .COMPILER_EVALUATION, unknown_kind] {
		started := query(*trace, world, "a.jai", it);
		defer Service.free_observation(*started.observation);

		assert(started.kind == .TERMINAL && started.observation.query.kind == .UNSUPPORTED && started.observation.query.unsupported == it);
		assert(!started.waiter.owner_token && !started.result.owner_token);
		assert(trace.session.tasks.count == tasks && !trace.session.ready.count);
		assert(trace.session.last_dispatched_mailbox == last_dispatch);
	}

	rejection_sources := string.[
		"first :: #import \"Example\"; second :: #import \"Example\"; #load \"member.jai\"; #load \"member.jai\";",
		"pick :: (value: s64) -> s64 { return value; } pick :: (value: s64) -> s64 { return value + 1; }",
		"resolved :: missing_name;",
		"pick :: (value: s64) -> s64 { return value; } pick :: (value: u64) -> u64 { return value; } selected :: pick(1);",
		"compute :: (value := 2) -> s64 { return value + 1; } observed :: #run compute();",
		"SIZE :: 4; Layout :: struct { entries: [SIZE]s64; }",
		"upstream :: 2 + 2; observed :: upstream;",
		"Node :: struct { next: *Node; } Cycle :: struct { next: Cycle; }",
	];
	for source: rejection_sources {
		candidate := overlay(*trace, "a.jai", source);
		defer release(*trace, candidate);

		candidate_world := world_of(*trace, candidate);
		defer release(*trace, candidate_world);

		tasks = trace.session.tasks.count;
		last_dispatch = trace.session.last_dispatched_mailbox;
		for Service.Query_Kind.[.SEMANTIC_QUERY, .COMPILER_EVALUATION] {
			started := query(*trace, candidate_world, "a.jai", it);
			defer Service.free_observation(*started.observation);

			assert(started.kind == .TERMINAL && started.observation.query.kind == .UNSUPPORTED && started.observation.query.unsupported == it);
			assert(!started.waiter.owner_token && !started.result.owner_token);
			assert(trace.session.tasks.count == tasks && !trace.session.ready.count && trace.session.last_dispatched_mailbox == last_dispatch);
		}

		expect_text(*trace, candidate_world, "a.jai", source);
	}

	#if OS == .WINDOWS {
		assert(!trace_host_source_opens);
		disk_probe := Service.begin_batch(trace.host);
		assert(Service.observe_disk(*disk_probe, "a.jai"));
		assert(trace_host_source_opens == 1);
		print("T8 unsupported queries leave host source unopened; source-open control \e[92mPASS\e[0m\n");
	}
	contents, read := read_entire_file(tprint("%/a.jai", trace.root));
	assert(read && contents == disk_source);
	expect_text(*trace, world, "a.jai", "a :: #run 1 + 1;");
	release(*trace, world);
	release(*trace, ticket);
	finish(*trace);
}

// V1: a captured overlay world stays exact while disk events, a save and a reset arrive; the disk branch advances truthfully.
trace_v1 :: () {
	trace := start("V1");
	write(*trace, "a.jai", "a :: 1;");
	ticket_disk := disk(*trace, "a.jai");
	await(*trace, ticket_disk);
	ticket_b := overlay(*trace, "a.jai", "b :: 2;");
	world_b := world_of(*trace, ticket_b);

	write(*trace, "a.jai", "x :: 9;");
	ticket_external := disk(*trace, "a.jai");
	await(*trace, ticket_external);
	assert(Service.bytes_equal(selection(*trace, "a.jai").disk_source_revision, Service.source_revision_of(xx "x :: 9;")));
	expect_text(*trace, world_b, "a.jai", "b :: 2;");

	write(*trace, "a.jai", "b :: 2;");
	batch := Service.begin_batch(trace.host);
	assert(Service.ack_save(*batch, "a.jai"));
	ticket_save := submit(*batch);
	await(*trace, ticket_save);
	assert(selection(*trace, "a.jai").selection == .DISK);
	expect_text(*trace, world_b, "a.jai", "b :: 2;");

	ticket_c := overlay(*trace, "a.jai", "c :: 3;");
	await(*trace, ticket_c);
	batch = Service.begin_batch(trace.host);
	assert(Service.reset_overlay(*batch, "a.jai"));
	ticket_reset := submit(*batch);
	await(*trace, ticket_reset);
	expect_text(*trace, world_b, "a.jai", "b :: 2;");

	release(*trace, world_b);
	for Service.Handle(.TICKET).[ticket_disk, ticket_b, ticket_external, ticket_save, ticket_c, ticket_reset] {
		release(*trace, it);
	}

	finish(*trace);
}

// V2: an uncaptured document is unavailable as not captured, distinct from a provider-confirmed absent member.
trace_v2 :: () {
	trace := start("V2");
	write(*trace, "a.jai", "a :: 1;");
	ticket := disk(*trace, "a.jai", "missing.jai");
	world := world_of(*trace, ticket);
	uncaptured := query(*trace, world, "elsewhere.jai", .SYNTAX_DECLARATION_INDEX);
	absent := query(*trace, world, "missing.jai", .SYNTAX_DECLARATION_INDEX);
	assert(uncaptured.kind == .TERMINAL && uncaptured.observation.query.unavailable == .NOT_CAPTURED);
	assert(absent.kind == .TERMINAL && absent.observation.query.unavailable == .SOURCE_ABSENT);
	tasks := trace.session.tasks.count;
	last_dispatch := trace.session.last_dispatched_mailbox;
	for relative: string.["elsewhere.jai", "missing.jai"] {
		for kind: Service.Query_Kind.[.SEMANTIC_QUERY, .COMPILER_EVALUATION] {
			unsupported := query(*trace, world, relative, kind);
			defer Service.free_observation(*unsupported.observation);

			assert(unsupported.kind == .TERMINAL && unsupported.observation.query.kind == .UNSUPPORTED);
			assert(unsupported.observation.query.unsupported == kind);
			assert(!unsupported.waiter.owner_token && !unsupported.result.owner_token);
		}
	}

	assert(trace.session.tasks.count == tasks && trace.session.last_dispatched_mailbox == last_dispatch);
	assert(!trace.session.ready.count);
	release(*trace, world);
	release(*trace, ticket);
	finish(*trace);
}

// V3: a document first observed at a later frontier is not attached to an older world; analysis must name the current frontier.
trace_v3 :: () {
	trace := start("V3");
	write(*trace, "a.jai", "a :: 1;");
	ticket_one := disk(*trace, "a.jai");
	world_one := world_of(*trace, ticket_one);
	first_frontier := frontier(*trace);

	write(*trace, "b.jai", "b :: 2;");
	ticket_two := disk(*trace, "b.jai");
	await(*trace, ticket_two);
	described, description := Service.read_world(trace.host.service, world_one);
	assert(described && description.membership_completeness == .FINITE_EXPLICIT_CAPTURE);
	assert(description.members.count == 1 && Service.bytes_equal(description.members[0].document, Service.harness_document(trace.host, "a.jai")));
	late := query(*trace, world_one, "b.jai", .SYNTAX_SNAPSHOT);
	defer Service.free_observation(*late.observation);

	assert(late.kind == .TERMINAL && late.observation.query.unavailable == .NOT_CAPTURED, "\e[91mLater bytes were attached to the old world.\e[0m");
	tasks := trace.session.tasks.count;
	last_dispatch := trace.session.last_dispatched_mailbox;
	for kind: Service.Query_Kind.[.SEMANTIC_QUERY, .COMPILER_EVALUATION] {
		unsupported := query(*trace, world_one, "b.jai", kind);
		defer Service.free_observation(*unsupported.observation);

		assert(unsupported.kind == .TERMINAL && unsupported.observation.query.kind == .UNSUPPORTED);
		assert(unsupported.observation.query.unsupported == kind);
		assert(!unsupported.waiter.owner_token && !unsupported.result.owner_token);
	}

	assert(trace.session.tasks.count == tasks && trace.session.last_dispatched_mailbox == last_dispatch);
	assert(!trace.session.ready.count);

	members := ([]u8).[Service.harness_document(trace.host, "a.jai"), Service.harness_document(trace.host, "b.jai")];
	ok, _, error := Service.request_analysis(trace.host.service, trace.host.session, {version = Service.INTERFACE_VERSION, expected_frontier = first_frontier, documents = members});
	assert(!ok && error.code == .BASE_MISMATCH);
	analysed: Service.Accepted;
	ok, analysed = Service.request_analysis(trace.host.service, trace.host.session, {version = Service.INTERFACE_VERSION, expected_frontier = frontier(*trace), documents = members});
	assert(ok);
	world_both := world_of(*trace, analysed.ticket);
	expect_text(*trace, world_both, "a.jai", "a :: 1;");
	expect_text(*trace, world_both, "b.jai", "b :: 2;");

	for Service.Handle(.WORLD).[world_one, world_both] {
		release(*trace, it);
	}

	for Service.Handle(.TICKET).[ticket_one, ticket_two, analysed.ticket] {
		release(*trace, it);
	}

	print("V3 reserved queries reject on older worlds without work \e[92mPASS\e[0m\n");
	finish(*trace);
}

// V4: a file changed during sequential acquisition keeps the bytes read for the capture, and no coherent snapshot is claimed.
trace_v4 :: () {
	trace := start("V4");
	write(*trace, "a.jai", "a :: 1;");
	write(*trace, "b.jai", "b :: 2;");
	filename := tprint("%/a.jai", trace.root);
	#if OS == .WINDOWS {
		original: FILETIME;
		{
			file := CreateFileW(xx utf8_to_wide(filename,, temp), FILE_READ_ATTRIBUTES);
			assert(file != INVALID_HANDLE_VALUE);
			defer CloseHandle(file);

			assert(GetFileTime(file, null, null, *original) != 0);
		}
	}

	batch := Service.begin_batch(trace.host);
	assert(Service.observe_disk(*batch, "a.jai"));
	write(*trace, "a.jai", "a :: 9;");
	#if OS == .WINDOWS {
		FILE_WRITE_ATTRIBUTES :: 0x100;
		file := CreateFileW(xx utf8_to_wide(filename,, temp), FILE_READ_ATTRIBUTES | FILE_WRITE_ATTRIBUTES);
		assert(file != INVALID_HANDLE_VALUE);
		defer CloseHandle(file);

		assert(SetFileTime(file, null, null, *original) != 0);
		observed: FILETIME;
		assert(GetFileTime(file, null, null, *observed) != 0);
		assert(observed.dwLowDateTime == original.dwLowDateTime && observed.dwHighDateTime == original.dwHighDateTime);
	}

	changed, read_ok := read_entire_file(filename);
	assert(read_ok && changed == "a :: 9;");
	free(changed);
	assert(Service.observe_disk(*batch, "b.jai"));
	ticket := submit(*batch);
	world := world_of(*trace, ticket);
	_, described := Service.read_world(trace.host.service, world);
	assert(described.consistency.kind == .IMMUTABLE_CAPTURE, "\e[91mSequential reads were labelled coherent.\e[0m");
	expect_text(*trace, world, "a.jai", "a :: 1;");
	expect_text(*trace, world, "b.jai", "b :: 2;");
	release(*trace, world);
	release(*trace, ticket);
	finish(*trace);
}

// V5: one stale member and an unsupported rename each reject the whole batch; a valid replacement then commits one frontier.
trace_v5 :: () {
	trace := start("V5");
	ticket_a := overlay(*trace, "a.jai", "a :: 1;");
	old_world := world_of(*trace, ticket_a);
	before := frontier(*trace);
	old_revision := Service.source_revision_of(xx "a :: 1;");
	defer free(old_revision.data);

	stale_revision := Service.source_revision_of(xx "stale");
	defer free(stale_revision.data);

	for stale_member: 0..2 {
		batch := Service.begin_batch(trace.host);
		for member: 0..2 {
			if member == stale_member {
				assert(Service.edit_overlay(*batch, "a.jai", [{start_byte = 0, end_byte = 1, replacement = xx "z"}]));
				batch.events[member].edit_overlay.base_source_revision = stale_revision;
			} else {
				assert(Service.set_overlay(*batch, tprint("new-%.jai", member), "n :: 1;"));
			}
		}
		reject(*batch, .BASE_MISMATCH);
		described, description := Service.describe_session(trace.host.service, trace.host.session);
		assert(described && description.tracked_document_states.count == 1);
		assert(Service.bytes_equal(description.accepted_frontier, before));
		assert(Service.bytes_equal(description.tracked_document_states[0].overlay_source_revision, old_revision));
	}
	expect_text(*trace, old_world, "a.jai", "a :: 1;");

	batch := Service.begin_batch(trace.host);
	assert(Service.set_overlay(*batch, "new.jai", "n :: 1;"));
	assert(Service.set_overlay(*batch, "a.jai", "a :: 2;"));
	batch.events[1].kind = .RENAME;
	disk_source :: "a :: 19;";
	write(*trace, "a.jai", disk_source);
	tasks := trace.session.tasks.count;
	ready := trace.session.ready.count;
	last_dispatch := trace.session.last_dispatched_mailbox;
	reject(*batch, .UNSUPPORTED_EVENT);
	assert(trace.session.tasks.count == tasks && trace.session.ready.count == ready);
	assert(trace.session.last_dispatched_mailbox == last_dispatch);
	disk_after, disk_found := read_entire_file(tprint("%/a.jai", trace.root));
	defer free(disk_after.data);

	assert(disk_found && disk_after == disk_source);

	described, description := Service.describe_session(trace.host.service, trace.host.session);
	assert(described);
	assert(Service.bytes_equal(description.accepted_frontier, before) && description.tracked_document_states.count == 1, "\e[91mA rejected batch committed a member.\e[0m");
	assert(Service.bytes_equal(description.tracked_document_states[0].overlay_source_revision, old_revision));

	batch = Service.begin_batch(trace.host);
	assert(Service.set_overlay(*batch, "new-0.jai", "n :: 1;"));
	assert(Service.set_overlay(*batch, "a.jai", "a :: 2;"));
	assert(Service.set_overlay(*batch, "new-2.jai", "m :: 2;"));
	ticket, accepted_frontier := submit(*batch);
	world := world_of(*trace, ticket);
	expect_text(*trace, world, "new-0.jai", "n :: 1;");
	expect_text(*trace, world, "a.jai", "a :: 2;");
	expect_text(*trace, world, "new-2.jai", "m :: 2;");
	assert(!Service.bytes_equal(accepted_frontier, before));

	release(*trace, old_world);
	release(*trace, world);
	release(*trace, ticket_a);
	release(*trace, ticket);
	finish(*trace);
}

// V6: one failed member fails the whole milestone; no mixed world is published, the accepted source stays, and the old head stays labelled old.
trace_v6 :: (reverse_order: bool) {
	trace := start("V6");
	ticket_old := overlay(*trace, "a.jai", "a :: 1;");
	old_world := world_of(*trace, ticket_old);
	old_head := trace.session.head;

	trace.session.faults.reverse_parse_members = reverse_order;
	trace.session.faults.fail_parse_document = Service.harness_document(trace.host, "a.jai");
	batch := Service.begin_batch(trace.host);
	assert(Service.set_overlay(*batch, "a.jai", "a :: 2;"));
	assert(Service.set_overlay(*batch, "b.jai", "b :: 2;"));
	ticket, accepted_frontier := submit(*batch);
	observation := await(*trace, ticket);
	defer Service.free_observation(*observation);

	assert(observation.update.kind == .FAILED && observation.update.failure.stage == .CONVERSION);
	assert(trace.session.faults.completed_before_parse_fault == (ifx reverse_order || REAL_WORKER then 1 else 0));
	assert(trace.session.head == old_head && !Service.bytes_equal(old_head.frontier, accepted_frontier), "\e[91mA mixed or failed world became the head.\e[0m");
	assert(Service.bytes_equal(frontier(*trace), accepted_frontier));
	assert(Service.bytes_equal(selection(*trace, "a.jai").overlay_source_revision, Service.source_revision_of(xx "a :: 2;")));
	assert(Service.bytes_equal(selection(*trace, "b.jai").overlay_source_revision, Service.source_revision_of(xx "b :: 2;")), "\e[91mFailed analysis rolled back accepted source.\e[0m");
	expect_text(*trace, old_world, "a.jai", "a :: 1;");

	// Retrying analysis needs no replayed edit.
	trace.session.faults.fail_parse_document = [];
	members := ([]u8).[Service.harness_document(trace.host, "a.jai"), Service.harness_document(trace.host, "b.jai")];
	ok, retry := Service.request_analysis(trace.host.service, trace.host.session, {version = Service.INTERFACE_VERSION, expected_frontier = accepted_frontier, documents = members});
	assert(ok);
	world := world_of(*trace, retry.ticket);
	expect_text(*trace, world, "a.jai", "a :: 2;");
	expect_text(*trace, world, "b.jai", "b :: 2;");
	expect_text(*trace, old_world, "a.jai", "a :: 1;");

	release(*trace, old_world);
	release(*trace, world);
	for Service.Handle(.TICKET).[ticket_old, ticket, retry.ticket] {
		release(*trace, it);
	}

	finish(*trace);
}

#if REAL_WORKER {
	trace_v6_independent_members :: (fail_first: bool, supersede := false) {
		trace := start("V6 independently acknowledged members");
		old_ticket := overlay(*trace, "a.jai", "a :: 1;");
		old_world := world_of(*trace, old_ticket);
		old_head := trace.session.head;
		if fail_first {
			trace.session.faults.fail_parse_document = Service.harness_document(trace.host, "a.jai");
		}
		Service.arm_pause(trace.session, .PARSE_TAIL_DONE);

		batch := Service.begin_batch(trace.host);
		assert(Service.set_overlay(*batch, "a.jai", "a :: 2;"));
		assert(Service.set_overlay(*batch, "b.jai", "b :: 2;"));
		ticket, accepted_frontier := submit(*batch);
		assert(Service.await_pause(trace.session, .PARSE_TAIL_DONE));
		mailbox := Service.last_mailbox(trace.session);
		assert(Service.executor_deliver(trace.session, mailbox) == .REJECTED);
		Service.with_lock(*trace.session.gate, #code {
			world := mailbox.task.world;
			assert(!mailbox.consumed && !mailbox.producer_returned);
			assert(mailbox.parse_members_selected == 1 && mailbox.parse_members_acknowledged == 1);
			assert(world.state == .PENDING && !world.syntax.count && trace.session.head == old_head);
			assert(!mailbox.syntax[0].owner && mailbox.syntax[1].owner && mailbox.syntax[1].index && mailbox.ok);
		});
		found, pending := Service.poll(trace.host.service, ticket);
		assert(found && pending.kind == .PENDING);
		Service.free_observation(*pending);
		expected_a := "a :: 2;";
		if supersede {
			expected_a = "a :: 3;";
			batch = Service.begin_batch(trace.host);
			assert(Service.set_overlay(*batch, "a.jai", expected_a));
			assert(Service.set_overlay(*batch, "b.jai", "b :: 2;"));
			new_ticket, _ := submit(*batch);
			observation := await(*trace, ticket);
			assert(observation.update.kind == .SUPERSEDED && trace.session.head == old_head);
			Service.free_observation(*observation);
			release(*trace, ticket);
			ticket = new_ticket;
		}
		if !fail_first && !supersede {
			Service.arm_pause(trace.session, .PUBLICATION);
		}
		Service.resume_pause(trace.session, .PARSE_TAIL_DONE);

		if !fail_first && !supersede {
			assert(Service.await_pause(trace.session, .PUBLICATION));
			Service.with_lock(*trace.session.gate, #code {
				assert(mailbox.producer_returned && !mailbox.consumed);
				assert(mailbox.parse_members_selected == 2 && mailbox.parse_members_acknowledged == 2);
				assert(mailbox.task.world.state == .PENDING && trace.session.head == old_head);
			});
			Service.resume_pause(trace.session, .PUBLICATION);
		}

		if fail_first {
			observation := await(*trace, ticket);
			assert(observation.update.kind == .FAILED && observation.update.failure.stage == .CONVERSION);
			assert(trace.session.head == old_head);
			Service.free_observation(*observation);
			trace.session.faults.fail_parse_document = [];
			members := ([]u8).[Service.harness_document(trace.host, "a.jai"), Service.harness_document(trace.host, "b.jai")];
			ok, retry := Service.request_analysis(trace.host.service, trace.host.session, {version = Service.INTERFACE_VERSION, expected_frontier = accepted_frontier, documents = members});
			assert(ok);
			release(*trace, ticket);
			ticket = retry.ticket;
		}

		world := world_of(*trace, ticket);
		expect_text(*trace, world, "a.jai", expected_a);
		expect_text(*trace, world, "b.jai", "b :: 2;");
		expect_text(*trace, old_world, "a.jai", "a :: 1;");
		release(*trace, world);
		release(*trace, old_world);
		release(*trace, ticket);
		release(*trace, old_ticket);
		finish(*trace);
	}
}

// V7: accepted bytes are copied, so releasing the caller's buffers and resetting the buffer leave a leased world exact.
trace_v7 :: () {
	trace := start("V7");
	text := sprint("v :: %;", 7);
	ticket := overlay(*trace, "a.jai", text);
	memset(text.data, "?", text.count);
	free(text);
	world := world_of(*trace, ticket);

	batch := Service.begin_batch(trace.host);
	assert(Service.reset_overlay(*batch, "a.jai"));
	ticket_reset := submit(*batch);
	await(*trace, ticket_reset);
	expect_text(*trace, world, "a.jai", "v :: 7;");

	release(*trace, world);
	release(*trace, ticket);
	release(*trace, ticket_reset);
	finish(*trace);
}

#if OS == .WINDOWS {
	trace_host_source_path: string;
	trace_host_source_opens: s64;

	observe_trace_host_source :: (operation: Service.Host_File_Attempt, path: string) {
		assert(operation == .SOURCE_OPEN && path == trace_host_source_path);
		trace_host_source_opens += 1;
	}
}

// V8: an unreadable provider path submits nothing; shutdown waits for a running producer, rejects its repeated completion and never writes source.
trace_v8 :: () {
	trace := start("V8");
	make_directory_if_it_does_not_exist(tprint("%/folder.jai", trace.root));
	batch := Service.begin_batch(trace.host);
	assert(!Service.observe_disk(*batch, "folder.jai"));

	write(*trace, "a.jai", "a :: 0;");
	delayed_disk := Service.begin_batch(trace.host);
	assert(Service.observe_disk(*delayed_disk, "a.jai"));
	write(*trace, "a.jai", "a :: 1;");
	#if REAL_WORKER {
		Service.arm_pause(trace.session, .PARSED);
	}

	ticket := disk(*trace, "a.jai");
	deferred_batch := Service.begin_batch(trace.host);
	assert(Service.set_overlay(*deferred_batch, "a.jai", "a :: 2;"));
	accepted_frontier := deferred_batch.description.accepted_frontier;
	running: *Service.Mailbox;
	#if REAL_WORKER {
		assert(Service.await_pause(trace.session, .PARSED));
		running = Service.last_mailbox(trace.session);
	} else {
		running = Service.executor_dispatch(trace.session);
	}

	#if OS == .WINDOWS {
		trace_host_source_path = tprint("%/a.jai", trace.host.root);
		trace_host_source_opens = 0;
		assert(!Service.test_host_file_attempt);
		Service.test_host_file_attempt = observe_trace_host_source;
		defer {
			Service.test_host_file_attempt = null;
			trace_host_source_path = "";
		}
	}

	assert(!Service.bytes_equal(delayed_disk.description.accepted_frontier, accepted_frontier));
	late_ok, late_update, late_error := Service.submit_batch(*delayed_disk);
	assert(!late_ok && !late_update.ticket.owner_token);
	assert(late_error.code == .BASE_MISMATCH && late_error.scope == .FRONTIER);
	assert(Service.bytes_equal(frontier(*trace), accepted_frontier));
	print("V8 delayed disk capture rejected at the accepted frontier \e[92mPASS\e[0m\n");
	#if OS == .WINDOWS {
		assert(!trace_host_source_opens);
		filename := tprint("%/a.jai", trace.root);
		locked_file := CreateFileW(xx utf8_to_wide(filename,, temp), FILE_GENERIC_READ, 0, null, OPEN_EXISTING, 0, null);
		assert(locked_file != INVALID_HANDLE_VALUE);
		denied_batch := Service.begin_batch(trace.host);
		event_count := denied_batch.events.count;
		context_count := denied_batch.contexts.count;
		assert(!Service.observe_disk(*denied_batch, "a.jai"));
		assert(denied_batch.events.count == event_count && denied_batch.contexts.count == context_count);
		assert(trace_host_source_opens == 1);
		assert(!!CloseHandle(locked_file));
		assert(Service.observe_disk(*denied_batch, "a.jai"));
		assert(denied_batch.events.count == event_count + 1);
		assert(trace_host_source_opens == 2);
		assert(Service.bytes_equal(frontier(*trace), accepted_frontier));
	}
	ok, shutdown := Service.request_shutdown(trace.host.service, trace.host.session);
	assert(ok);
	draining_ok, draining := Service.poll(trace.host.service, shutdown);
	assert(draining_ok && draining.kind == .PENDING && draining.phase == .DRAINING, "\e[91mShutdown stopped before its producer returned.\e[0m");
	Service.with_lock(*trace.session.gate, #code {
		assert(!running.consumed && running.task.phase == .STOP_REQUESTED);
		assert(Service.bytes_equal(running.task.world.members[0].source.bytes, xx "a :: 1;"));
	});
	repeated_ok, repeated_shutdown := Service.request_shutdown(trace.host.service, trace.host.session);
	assert(repeated_ok);
	repeated_draining_ok, repeated_draining := Service.poll(trace.host.service, repeated_shutdown);
	assert(repeated_draining_ok && repeated_draining.kind == .PENDING && repeated_draining.phase == .DRAINING);
	assert(draining.operation_identity.count > 0);
	assert(Service.bytes_equal(repeated_draining.operation_identity.([]u8), draining.operation_identity.([]u8)));
	accepted_while_draining, draining_update, draining_error := Service.submit_batch(*deferred_batch);
	assert(!accepted_while_draining && draining_error.code == .SERVICE_CLOSED && !draining_update.ticket.owner_token);
	#if REAL_WORKER {
		Service.resume_pause(trace.session, .PARSED);
		waited_ok, waited := Service.wait(trace.host.service, shutdown, {clock_identity = trace.host.service.clock_identity, nanoseconds = FOREVER});
		assert(waited_ok && !waited.timed_out && waited.observation.kind == .SHUTDOWN);
		Service.free_observation(*waited.observation);
	} else {
		assert(Service.executor_deliver(trace.session, running) == .DISCARDED);
	}
	assert(Service.executor_deliver(trace.session, running) == .REJECTED);
	stopped_poll_ok, stopped := Service.poll(trace.host.service, shutdown);
	assert(stopped_poll_ok && stopped.kind == .SHUTDOWN);
	assert(Service.bytes_equal(stopped.operation_identity.([]u8), draining.operation_identity.([]u8)));
	repeated_stopped_ok, repeated_stopped := Service.poll(trace.host.service, repeated_shutdown);
	assert(repeated_stopped_ok && repeated_stopped.kind == .SHUTDOWN);
	assert(Service.bytes_equal(repeated_stopped.operation_identity.([]u8), draining.operation_identity.([]u8)));
	stopped_ok, stopped_shutdown := Service.request_shutdown(trace.host.service, trace.host.session);
	assert(stopped_ok);
	stopped_again_ok, stopped_again := Service.poll(trace.host.service, stopped_shutdown);
	assert(stopped_again_ok && stopped_again.kind == .SHUTDOWN);
	assert(Service.bytes_equal(stopped_again.operation_identity.([]u8), draining.operation_identity.([]u8)));
	accepted_after_stop, stopped_update, stopped_error := Service.submit_batch(*deferred_batch);
	assert(!accepted_after_stop && stopped_error.code == .SERVICE_CLOSED && !stopped_update.ticket.owner_token);
	assert(Service.bytes_equal(frontier(*trace), accepted_frontier));
	observed_ok, observation := Service.poll(trace.host.service, ticket);
	assert(observed_ok && observation.kind == .UPDATE && observation.update.kind == .CANCELLED && observation.update.cancellation == .SHUTDOWN);
	contents := read_entire_file(tprint("%/a.jai", trace.root));
	assert(contents == "a :: 1;", "\e[91mSource was written.\e[0m");
	#if OS == .WINDOWS {
		assert(trace_host_source_opens == 2);
		print("V8 provider denial and retry match authored source-open attempts \e[92mPASS\e[0m\n");
	}

	release(*trace, stopped_shutdown);
	release(*trace, repeated_shutdown);
	release(*trace, shutdown);
	release(*trace, ticket);
	finish(*trace);
}
