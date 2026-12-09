#import "Basic";
#import "String";
#import "Pool";
#import "Compiler";
#import "File";
#import "File_Utilities";
#import "Hash_Table";
#import "Pool";
#import "Thread"(LOAD_THREAD_GROUP = false);

#if OS == .WINDOWS {
	Windows :: #import "Windows";
	kernel32 :: #library,system "kernel32";
	TryEnterCriticalSection :: (section: *Windows.CRITICAL_SECTION) -> Windows.BOOL #foreign kernel32;
} else {
	POSIX :: #import "POSIX";
}

Service :: #import "Jai_Parser/service"(TEST_HOOKS = true, REAL_WORKER = true);

FOREVER :: 0xFFFF_FFFF_FFFF_FFFF;

WORKER_TEST_MODE :: #run -> string {
	arguments := get_build_options().compile_time_command_line;
	assert(!arguments.count || arguments.count == 1 && (arguments[0] == "batch-pool" || arguments[0] == "analysis-ticket" || arguments[0] == "query-operation"));
	return (ifx arguments.count then arguments[0] else "");
}

BATCH_POOL_ONLY :: WORKER_TEST_MODE == "batch-pool";
ANALYSIS_TICKET_ONLY :: WORKER_TEST_MODE == "analysis-ticket";
QUERY_OPERATION_ONLY :: WORKER_TEST_MODE == "query-operation";

Allocation_Ledger :: struct {
	source_cleanup_order:			*Source_Cleanup_Order;
	gate:							Mutex;
	delegate:						Allocator;
	sizes:							Table(*void, s64);
	live_bytes:						s64;
	allocation_attempts:			s64;
	fail_allocation_at:				s64;
	fail_allocation_size:			s64;
	skip_allocation_size_matches:	s64;
	reject_allocations:				bool;
	directory_retirement:			*Directory_Retirement;
	pool_cleanup:					*Pool_Cleanup_Probe;
	node_block_probe:				*Node_Block_Probe;
}

Source_Cleanup_Order :: struct {
	quota_job:				*Output_Interleaving;
	quota_limit:			s64 = -1;
	quota:					Service.Limit_Name;
	quota_restored:			bool;
	expected_frontier:		[]u8;
	registration_needed:	s64;
	frontier_job:			*Output_Interleaving;
	job:					*Output_Interleaving;
	job_on_thread:			bool;
	allocation_probe:		*Registration_Probe;
	session:				*Service.Session;
	hold_gate:				bool;
	checked_frees:			s64;
	blocks:					[2]*void;
	count:					s64;
	pending_size:			s64;
	freed:					s64;
	retried:				bool;
}

#add_context source_cleanup_order: *Source_Cleanup_Order;

Node_Block_Probe :: struct {
	Entry :: struct {
		memory: *void;
		ordinal: s64;
	}
	entries: [64]Entry;
	count: s64;
}

allocation_ledger: Allocation_Ledger;

spy_allocate :: (mode: Allocator_Mode, size: s64, old_size: s64, old_memory: *void, data: *void) -> *void {
	ledger := data.(*Allocation_Ledger);
	if mode != .ALLOCATE && mode != .RESIZE && mode != .FREE {
		return ledger.delegate.proc(mode, size, old_size, old_memory, ledger.delegate.data);
	}


	pool_cleanup: *Pool_Cleanup_Probe;
	if mode == .FREE {
		retirement: *Directory_Retirement;
		source_cleanup: *Source_Cleanup_Order;
		Service.with_lock(
			*ledger.gate,
			#code {
				if old_memory && ledger.source_cleanup_order {
					for ledger.source_cleanup_order.blocks {
						if it == old_memory {
							source_cleanup = ledger.source_cleanup_order;
							break;
						}
					}
				}

				if ledger.directory_retirement && ledger.directory_retirement.memory == old_memory {
					retirement = ledger.directory_retirement;
					ledger.directory_retirement = null;
				}
				if ledger.pool_cleanup && ledger.pool_cleanup.memory == old_memory {
					assert(table_contains(*ledger.sizes, old_memory));
					pool_cleanup = ledger.pool_cleanup;
					ledger.pool_cleanup = null;
				}
			}
		);

		if source_cleanup && source_cleanup.session {
			assert(source_cleanup == context.source_cleanup_order);
			check_source_cleanup_gate(source_cleanup, old_size);
		}

		if retirement && !retirement.suppress_callback {
			push_allocator(context.default_allocator);

			thread := Thread.{data = retirement};
			if retirement.direct {
				directory_retirement_job(*thread);
				retirement.gate_progress = true;
			} else {
				assert(thread_init(*thread, directory_retirement_job));
				thread_start(*thread);
				retirement.gate_progress = thread_is_done(*thread, 10_000);
				assert(retirement.gate_progress, "\e[91mDirectory backing was freed while its gate was held.\e[0m");
				thread_deinit(*thread);
			}
		}

		if pool_cleanup && !pool_cleanup.suppress_callback {
			push_allocator(context.default_allocator);

			heap := old_memory.(*Service.Owned_Allocation).heap;
			if pool_cleanup.hold_heap_gate {
				assert(!pool_cleanup.direct && pool_cleanup.allocate);
				init(*pool_cleanup.heap_continue);
				init(*pool_cleanup.heap_attempted);
			}

			thread := Thread.{data = pool_cleanup};
			if pool_cleanup.direct {
				pool_cleanup_job(*thread);
				pool_cleanup.gate_progress = true;
			} else {
				assert(thread_init(*thread, pool_cleanup_job));
				thread_start(*thread);
				heap_ready := true;
				heap_attempted := true;
				if pool_cleanup.hold_heap_gate {
					heap_ready = wait_for(*pool_cleanup.heap_entered, 10_000) == .SUCCESS;
					if heap_ready {
						lock(*heap.gate);
						signal(*pool_cleanup.heap_continue);
						heap_attempted = wait_for(*pool_cleanup.heap_attempted, 10_000) == .SUCCESS;
						if heap_attempted {
							pool_cleanup.heap_blocked = !thread_is_done(*thread, 100);
						}

						unlock(*heap.gate);
					} else {
						signal(*pool_cleanup.heap_continue);
					}
				}

				pool_cleanup.gate_progress = thread_is_done(*thread, 10_000);
				assert(heap_ready, "\e[91mCleanup callback did not finish observations before the heap hold.\e[0m");
				assert(heap_attempted, "\e[91mCleanup callback did not reach the held-heap allocation attempt.\e[0m");
				if pool_cleanup.hold_heap_gate {
					assert(pool_cleanup.heap_blocked, "\e[91mHeld heap-gate cleanup control was not detected.\e[0m");
				}

				assert(pool_cleanup.gate_progress, "\e[91mPool-root free blocked session-gate progress.\e[0m");
				thread_deinit(*thread);
				if pool_cleanup.hold_heap_gate {
					destroy(*pool_cleanup.heap_continue);
					destroy(*pool_cleanup.heap_attempted);
				}
			}
		}
	}

	result: *void;
	Service.with_lock(
		*ledger.gate,
		#code {
			if mode == .ALLOCATE || mode == .RESIZE {
				ledger.allocation_attempts += 1;
				matches_size := ledger.fail_allocation_size && size == ledger.fail_allocation_size;
				if matches_size && ledger.skip_allocation_size_matches {
					ledger.skip_allocation_size_matches -= 1;
					matches_size = false;
				}

				if (ledger.reject_allocations
					|| ledger.allocation_attempts == ledger.fail_allocation_at
					|| matches_size
				) {
					return null;
				}
			}


			push_allocator(ledger.delegate);

			result = ledger.delegate.proc(mode, size, old_size, old_memory, ledger.delegate.data);
			cleanup_order := ledger.source_cleanup_order;
			if cleanup_order && mode == .FREE && old_memory {
				for * cleanup_order.blocks {
					if it.* == old_memory {
						it.* = null;
						cleanup_order.freed += 1;
						break;
					}
				}
			}

			if cleanup_order && cleanup_order == context.source_cleanup_order && cleanup_order.pending_size {
				assert(mode == .ALLOCATE && size == cleanup_order.pending_size && result);
				assert(cleanup_order.count < cleanup_order.blocks.count);
				cleanup_order.blocks[cleanup_order.count] = result;
				cleanup_order.count += 1;
				cleanup_order.pending_size = 0;
			}

			probe := ledger.node_block_probe;
			if probe && mode == .ALLOCATE && result && size == POOL_BUCKET_SIZE_DEFAULT + size_of(Service.Owned_Allocation) {
				assert(probe.count < probe.entries.count);
				probe.entries[probe.count] = .{memory = result, ordinal = ledger.allocation_attempts};
				probe.count += 1;
			}
			if ledger.pool_cleanup && ledger.pool_cleanup.allocation_pending {
				assert(mode == .ALLOCATE && size == ledger.pool_cleanup.allocation_size + size_of(Service.Owned_Allocation) && result);
				ledger.pool_cleanup.memory = result;
				ledger.pool_cleanup.allocation_pending = false;
			}

			if old_memory && (mode == .FREE || mode == .RESIZE && result) {
				found, previous_size := table_remove(*ledger.sizes, old_memory);
				assert(found, "\e[91mAn allocation was freed twice or by the wrong owner.\e[0m");
				ledger.live_bytes -= previous_size;
				if pool_cleanup {
					pool_cleanup.frees += 1;
				}
			}

			if result && (mode == .ALLOCATE || mode == .RESIZE) {
				assert(!table_contains(*ledger.sizes, result));
				table_add(*ledger.sizes, result, size);
				ledger.live_bytes += size;
			}
		}
	);

	return result;
}

assert_no_owned_allocations :: () {
	Service.with_lock(
		*allocation_ledger.gate,
		#code {
			assert(!allocation_ledger.live_bytes && !allocation_ledger.sizes.count, "\e[91mIndependent allocation ledger retained % bytes.\e[0m", allocation_ledger.live_bytes);
		}
	);
}

Fixture :: struct {
	host: *Service.Harness_Host;
	session: *Service.Session;
}

Waiting :: struct {
	service: *Service.Service;
	handle: Service.Handle(.WAITER);
	ok: bool;
	error: Service.Operation_Error;
	outcome: Service.Wait_Observation;
}

Submitting :: struct {
	batch: Service.Host_Batch;
	ok: bool;
	accepted: Service.Accepted;
	error: Service.Operation_Error;
}

Releasing :: struct {
	fixture: Fixture;
	handle: Service.Handle(.WORLD);
	ok: bool;
}

release_job :: (thread: *Thread) -> s64 {
	releasing := thread.data.(*Releasing);
	releasing.ok = Service.release(releasing.fixture.host.service, releasing.handle);
	return 0;
}

open :: (name: string, max_handles: s64 = 1 << 20, retained_source_bytes: s64 = 1 << 20) -> Fixture {
	root := tprint("%.build/worker/%", #filepath, name);
	make_directory_if_it_does_not_exist(root, recursive = true);
	ceilings: Service.Limits;
	for * ceilings.values {
		it.* = 1 << 20;
	}

	ceilings.values[Service.Limit_Name.LIVE_HANDLES] = max_handles;
	ceilings.values[Service.Limit_Name.RETAINED_SOURCE_BYTES] = retained_source_bytes;
	ceilings.values[Service.Limit_Name.OWNED_BYTES] = 64 << 20;

	minima: Service.Limits;
	minima.values[Service.Limit_Name.LIVE_HANDLES] = 2;
	minima.values[Service.Limit_Name.IN_FLIGHT_OPERATIONS] = 1;
	failure, host, error := Service.open_harness_host(root, ceilings, minima);
	assert(failure == .NONE, "Cannot open worker fixture %: % (%).", root, failure, error);
	return .{host = host, session = Service.session_of(host.service, host.session)};
}

submit :: (fixture: Fixture, text: string) -> Service.Handle(.TICKET) {
	batch := Service.begin_batch(fixture.host);
	assert(Service.set_overlay(*batch, "a.jai", text));
	ok, accepted, error := Service.submit_batch(*batch);
	assert(ok, "\e[91mSubmission failed: %.\e[0m", error);
	return accepted.ticket;
}

await :: (fixture: Fixture, handle: Service.Handle($K)) -> Service.Observation {
	ok, waited, error := Service.wait(fixture.host.service, handle, .{
		clock_identity = fixture.host.service.clock_identity,
		nanoseconds = FOREVER,
	});
	assert(ok && !waited.timed_out, "\e[91mWait failed: %.\e[0m", error);
	return waited.observation;
}

world_of :: (fixture: Fixture, ticket: Service.Handle(.TICKET)) -> Service.Handle(.WORLD) {
	observation := await(fixture, ticket);
	assert(observation.update.kind == .PUBLISHED);
	Service.free_observation(*observation);
	ok, acquired := Service.acquire_world(fixture.host.service, .{
		kind = .PUBLISHED_UPDATE,
		update = .{
			ticket = ticket,
		},
	});
	assert(ok && acquired.kind == .ACQUIRED);
	return acquired.world;
}

query :: (fixture: Fixture, world: Service.Handle(.WORLD), kind: Service.Query_Kind) -> Service.Query_Start {
	ok, started := Service.query(fixture.host.service, .{
		version = Service.INTERFACE_VERSION,
		world = world,
		document = Service.harness_document(fixture.host, "a.jai"),
		kind = kind,
	});
	assert(ok);
	return started;
}

release :: (fixture: Fixture, handle: Service.Handle($K)) {
	ok, error := Service.release(fixture.host.service, handle);
	assert(ok, "\e[91mRelease failed: %.\e[0m", error);
}

close :: (fixture: Fixture) {
	assert(Service.close_harness_host(fixture.host));
	assert(!Service.session_of(fixture.host.service, fixture.host.session));
	assert(!fixture.host.service.owned_allocations && !fixture.host.service.owned_bytes, "\e[91mFinal release retained session allocations.\e[0m");
	assert_no_owned_allocations();
}

wait_job :: (thread: *Thread) -> s64 {
	waiting := thread.data.(*Waiting);
	waiting.ok, waiting.outcome, waiting.error = Service.wait(
		waiting.service,
		waiting.handle,
		.{
			clock_identity = waiting.service.clock_identity,
			nanoseconds = FOREVER,
		}
	);

	return 0;
}

start_wait :: (thread: *Thread, waiting: *Waiting) {
	thread.data = waiting;
	assert(thread_init(thread, wait_job));
	thread_start(thread);
}

join :: (thread: *Thread) {
	assert(thread_is_done(thread, 10_000), "\e[91mA concurrent call did not finish.\e[0m");
	thread_deinit(thread);
}

submit_job :: (thread: *Thread) -> s64 {
	submitting := thread.data.(*Submitting);
	submitting.ok, submitting.accepted, submitting.error = Service.submit_batch(*submitting.batch);
	return 0;
}

start_submit :: (thread: *Thread, submitting: *Submitting) {
	thread.data = submitting;
	assert(thread_init(thread, submit_job));
	thread_start(thread);
}

test_provider_stall_and_shutdown :: (submission_first := false, negative_control := false) {
	assert(!submission_first || !negative_control);
	fixture := open(ifx negative_control then "X8-provider-stop-control" else "X6-provider");
	fixture.session.faults.ignore_shutdown_admission = negative_control;
	ticket := submit(fixture, "old :: 1;");
	world := world_of(fixture, ticket);
	submitting := Submitting.{batch = Service.begin_batch(fixture.host)};
	assert(Service.set_overlay(*submitting.batch, "a.jai", "new :: 2;"));
	Service.arm_pause(fixture.session, .SOURCE_STAGING);
	thread: Thread;
	start_submit(*thread, *submitting);
	assert(Service.await_pause(fixture.session, .SOURCE_STAGING));
	started := query(fixture, world, .SYNTAX_DIAGNOSTICS);
	assert(started.kind == .PENDING);
	observation := await(fixture, started.waiter);
	assert(observation.query.kind == .AVAILABLE, "\e[91mHeld source acquisition blocked unrelated compute.\e[0m");
	Service.free_observation(*observation);
	if submission_first {
		Service.resume_pause(fixture.session, .SOURCE_STAGING);
		join(*thread);
		assert(submitting.ok);
		published := await(fixture, submitting.accepted.ticket);
		assert(published.update.kind == .PUBLISHED);
		Service.free_observation(*published);
	}

	_, shutdown := Service.request_shutdown(fixture.host.service, fixture.host.session);
	if !submission_first {
		if negative_control {
			assert(thread_is_done(*fixture.session.reaper, 10_000));
		}

		_, waited := Service.wait(
			fixture.host.service,
			shutdown,
			.{
				clock_identity = fixture.host.service.clock_identity,
				nanoseconds = 0,
			}
		);
		if negative_control {
			assert(!waited.timed_out && waited.observation.kind == .SHUTDOWN);
			Service.with_lock(*fixture.session.gate, #code {
				assert(fixture.session.worker_joined && fixture.session.active_admissions == 1);
			});
		} else {
			assert(waited.timed_out && waited.observation.phase == .DRAINING);
		}

		Service.free_observation(*waited.observation);
		Service.resume_pause(fixture.session, .SOURCE_STAGING);
		join(*thread);
		assert(!submitting.ok && submitting.error.code == .SERVICE_CLOSED && !submitting.accepted.ticket.owner_token);
		assert(thread_is_done(*fixture.session.reaper, 10_000));
	}

	observation = await(fixture, shutdown);
	assert(observation.kind == .SHUTDOWN);
	Service.free_observation(*observation);
	if submission_first {
		published := await(fixture, submitting.accepted.ticket);
		assert(published.update.kind == .PUBLISHED);
		Service.free_observation(*published);
		release(fixture, submitting.accepted.ticket);
	}

	release(fixture, started.waiter);
	release(fixture, world);
	release(fixture, ticket);
	release(fixture, shutdown);
	close(fixture);
	print("X6/X7/X8 held provider/independent compute (submission first: %) \e[92mPASS\e[0m\n", submission_first);
}

test_cleanup_pin :: (negative_control := false) {
	fixture := open("X8-cleanup");
	fixture.session.faults.ignore_shutdown_cleanup_pin = negative_control;
	old_ticket := submit(fixture, "old :: 1;");
	old_world := world_of(fixture, old_ticket);
	new_ticket := submit(fixture, "new :: 2;");
	new_world := world_of(fixture, new_ticket);
	release(fixture, old_ticket);
	Service.arm_pause(fixture.session, .CLEANUP);
	releasing := Releasing.{fixture = fixture, handle = old_world};
	thread: Thread;
	thread.data = *releasing;
	assert(thread_init(*thread, release_job));
	thread_start(*thread);
	assert(Service.await_pause(fixture.session, .CLEANUP));
	_, shutdown := Service.request_shutdown(fixture.host.service, fixture.host.session);
	if negative_control {
		assert(thread_is_done(*fixture.session.reaper, 10_000));
	}

	session := fixture.session;
	Service.with_lock(
		*session.gate,
		#code {
			for 0..99 {
				if session.worker_joined {
					break;
				}


				Service.wait_changed(session, 100_000_000);
			}

			assert(session.worker_joined && session.cleanup_pins == 1);
		}
	);
	_, waited := Service.wait(
		fixture.host.service,
		shutdown,
		.{
			clock_identity = fixture.host.service.clock_identity,
			nanoseconds = 0,
		}
	);
	if negative_control {
		assert(!waited.timed_out && waited.observation.kind == .SHUTDOWN);
	} else {
		assert(waited.timed_out && waited.observation.phase == .DRAINING);
	}
	Service.free_observation(*waited.observation);
	Service.resume_pause(fixture.session, .CLEANUP);
	join(*thread);
	assert(releasing.ok);
	observation := await(fixture, shutdown);
	assert(observation.kind == .SHUTDOWN);
	Service.free_observation(*observation);
	release(fixture, shutdown);
	release(fixture, new_world);
	release(fixture, new_ticket);
	close(fixture);
	print("X8 cleanup pin (premature-stop control: %) \e[92mPASS\e[0m\n", negative_control);
}

analysis :: (fixture: Fixture, relative: string) -> Service.Handle(.TICKET) {
	_, description := Service.describe_session(fixture.host.service, fixture.host.session);
	ok, accepted := Service.request_analysis(
		fixture.host.service,
		fixture.host.session,
		.{
			version = Service.INTERFACE_VERSION,
			expected_frontier = description.accepted_frontier,
			documents = .[Service.harness_document(fixture.host, relative)],
		}
	);
	assert(ok);
	return accepted.ticket;
}

demote_for_test :: (fixture: Fixture, ticket: Service.Handle(.TICKET)) {
	Service.with_lock(
		*fixture.session.gate,
		#code {
			world := fixture.session.registrations[ticket.slot].operation.world;
			for fixture.session.ready {
				if it.world == world {
					task := it;
					remove it;

					task.optional = true;
					push_allocator(fixture.session.compute.starting_context.allocator);
					array_add(*fixture.session.optional_ready, task);
					return;
				}
			}


			assert(false, "\e[91mNo queued task was available for the optional scheduling control.\e[0m");
		}
	);
}

test_optional_fifo :: () {
	for 0..2 {
		mode := it;
		fixture := open(tprint("X6-optional-%", mode));
		batch := Service.begin_batch(fixture.host);
		for string.["a.jai", "b.jai", "c.jai", "d.jai"] {
			assert(Service.set_overlay(*batch, it, "value :: 1;"));
		}

		_, accepted := Service.submit_batch(*batch);
		world := world_of(fixture, accepted.ticket);
		Service.arm_pause(fixture.session, .SELECTED);
		first := analysis(fixture, "a.jai");
		assert(Service.await_pause(fixture.session, .SELECTED));
		second := analysis(fixture, "b.jai");
		optional := analysis(fixture, "c.jai");
		demote_for_test(fixture, optional);
		third := analysis(fixture, "d.jai");
		promoted: Service.Handle(.TICKET);
		if mode == 1 {
			promoted = analysis(fixture, "c.jai");
		}

		if mode == 2 {
			Service.with_lock(
				*fixture.session.gate,
				#code {
					fixture.session.faults.optional_first = true;
				}
			);
		}

		correct_order := true;
		for string.["a.jai", "b.jai", "d.jai", "c.jai"] {
			mailbox := Service.last_mailbox(fixture.session);
			correct_order &&= Service.bytes_equal(mailbox.task.world.members[0].document, Service.harness_document(fixture.host, it));
			if mode == 1 && it_index == 3 {
				assert(!mailbox.task.optional, "\e[91mA shared optional prerequisite was not promoted.\e[0m");
			}

			if it_index < 3 {
				Service.arm_pause(fixture.session, .SELECTED);
			}

			Service.resume_pause(fixture.session, .SELECTED);
			if it_index < 3 {
				assert(Service.await_pause(fixture.session, .SELECTED));
			}
		}

		assert(correct_order == (mode != 2), "\e[91mOptional priority control was not detected.\e[0m");
		for Service.Handle(.TICKET).[first, second, third, optional] {
			observation := await(fixture, it);
			assert(observation.update.kind == .PUBLISHED);
			Service.free_observation(*observation);
			release(fixture, it);
		}

		if mode == 1 {
			release(fixture, promoted);
		}

		release(fixture, accepted.ticket);
		release(fixture, world);
		close(fixture);
	}

	print("X6 optional fallback/promotion/priority negative control \e[92mPASS\e[0m\n");
}

test_required_fifo :: () {
	fixture := open("X6-fifo");
	batch := Service.begin_batch(fixture.host);
	for string.["a.jai", "b.jai", "c.jai"] {
		assert(Service.set_overlay(*batch, it, "value :: 1;"));
	}

	_, accepted := Service.submit_batch(*batch);
	world := world_of(fixture, accepted.ticket);
	Service.arm_pause(fixture.session, .SELECTED);
	first := analysis(fixture, "a.jai");
	assert(Service.await_pause(fixture.session, .SELECTED));
	second := analysis(fixture, "b.jai");
	third := analysis(fixture, "c.jai");
	joined: [8]Service.Handle(.TICKET);
	for * joined {
		it.* = analysis(fixture, "c.jai");
	}

	for string.["a.jai", "b.jai", "c.jai"] {
		mailbox := Service.last_mailbox(fixture.session);
		assert(Service.bytes_equal(mailbox.task.world.members[0].document, Service.harness_document(fixture.host, it)), "\e[91mLater required work overtook the FIFO.\e[0m");
		if it_index < 2 {
			Service.arm_pause(fixture.session, .SELECTED);
		}

		Service.resume_pause(fixture.session, .SELECTED);
		if it_index < 2 {
			assert(Service.await_pause(fixture.session, .SELECTED));
		}
	}

	for joined {
		observation := await(fixture, it);
		assert(observation.update.kind == .PUBLISHED);
		Service.free_observation(*observation);
		release(fixture, it);
	}

	for Service.Handle(.TICKET).[first, second, third, accepted.ticket] {
		release(fixture, it);
	}

	release(fixture, world);
	close(fixture);
	print("X6 required FIFO/shared later demand \e[92mPASS\e[0m\n");
}

dispatch_world: Service.Handle(.WORLD);
dispatch_shutdown: Service.Handle(.SHUTDOWN);
dispatch_count: s64;
dispatch_nested_count: s64;
dispatch_bypass_guard: bool;

count_nested_dispatch :: (host: *Service.Harness_Host, record: Service.Completion_Record) -> bool {
	assert(record.observation.update.kind == .PUBLISHED);
	dispatch_nested_count += 1;
	return true;
}

reenter_dispatch :: (host: *Service.Harness_Host, record: Service.Completion_Record) -> bool {
	dispatch_count += 1;
	if dispatch_count > 1 {
		return true;
	}


	if dispatch_bypass_guard {
		host.dispatching = false;
	}

	nested := Service.dispatch_completions(host, count_nested_dispatch, batch_size = 1);
	host.dispatching = true;
	assert(nested == ifx dispatch_bypass_guard then 1 else 0);
	ok, started := Service.query(
		host.service,
		.{
			version = Service.INTERFACE_VERSION,
			world = dispatch_world,
			document = Service.harness_document(host, "a.jai"),
			kind = .SYNTAX_SNAPSHOT,
		}
	);
	assert(ok && started.kind == .AVAILABLE);
	_, retained := Service.retain(host.service, started.result);
	assert(Service.release(host.service, started.result));
	_, description := Service.read_result(host.service, retained);
	assert(description.snapshot.source == "answer :: 42;");
	assert(Service.release(host.service, retained));
	_, cancelled := Service.cancel_waiter(host.service, record.registration);
	assert(cancelled.already_terminal);
	Service.free_observation(*cancelled.observation);
	ok, dispatch_shutdown = Service.request_shutdown(host.service, host.session);
	assert(ok);
	return false;
}

test_reentrant_dispatch :: (negative_control := false) {
	fixture := open("X4");
	dispatch_count = 0;
	dispatch_nested_count = 0;
	dispatch_bypass_guard = negative_control;
	Service.arm_pause(fixture.session, .PUBLICATION);
	ticket := submit(fixture, "answer :: 42;");
	assert(Service.await_pause(fixture.session, .PUBLICATION));
	_, attached := Service.observe_ticket(fixture.host.service, ticket);
	_, second := Service.observe_ticket(fixture.host.service, ticket);
	assert(!attached.terminal && !second.terminal && attached.waiter.slot != second.waiter.slot);
	Service.resume_pause(fixture.session, .PUBLICATION);
	dispatch_world = world_of(fixture, ticket);
	outer := Service.dispatch_completions(fixture.host, reenter_dispatch, batch_size = 1);
	assert(outer == dispatch_count && outer + dispatch_nested_count == 2);
	assert(dispatch_nested_count == ifx negative_control then 1 else 0);
	assert(fixture.host.dispatch_failures == 1);
	assert(!Service.dispatch_completions(fixture.host, reenter_dispatch));
	observation := await(fixture, dispatch_shutdown);
	Service.free_observation(*observation);
	release(fixture, dispatch_shutdown);
	release(fixture, dispatch_world);
	release(fixture, attached.waiter);
	release(fixture, second.waiter);
	release(fixture, ticket);
	close(fixture);
	print("X4 reentrant dispatch (guard bypass: %) \e[92mPASS\e[0m\n", negative_control);
}

test_pressure_and_reserved_shutdown :: () {
	fixture := open("X5", 4);
	Service.arm_pause(fixture.session, .SELECTED);
	ticket := submit(fixture, "answer :: 42;");
	assert(Service.await_pause(fixture.session, .SELECTED));
	_, attached := Service.observe_ticket(fixture.host.service, ticket);
	ok, _, error := Service.observe_ticket(fixture.host.service, ticket);
	assert(!ok && error.admission.limit == .LIVE_HANDLES);
	fixture.session.faults.shutdown_from_ordinary_capacity = true;
	ok, _, error = Service.request_shutdown(fixture.host.service, fixture.host.session);
	assert(!ok && error.admission.limit == .LIVE_HANDLES, "\e[91mShutdown reservation negative control was not detected.\e[0m");
	fixture.session.faults.shutdown_from_ordinary_capacity = false;
	_, shutdown := Service.request_shutdown(fixture.host.service, fixture.host.session);
	Service.resume_pause(fixture.session, .SELECTED);
	observation := await(fixture, shutdown);
	Service.free_observation(*observation);
	_, pending_records := Service.drain_completions(fixture.host.service, fixture.host.session, 0);
	assert(!pending_records.count);
	_, records := Service.drain_completions(fixture.host.service, fixture.host.session, 8);
	assert(records.count == 1 && records[0].observation.update.cancellation == .SHUTDOWN);
	Service.free_observation(*records[0].observation);
	array_free(records);
	_, records = Service.drain_completions(fixture.host.service, fixture.host.session, 8);
	assert(!records.count);
	release(fixture, attached.waiter);
	release(fixture, ticket);
	release(fixture, shutdown);
	close(fixture);
	print("X5 delayed drain/full capacity/reservation negative control \e[92mPASS\e[0m\n");
}

test_combined_retirement_at_capacity :: () {
	max_handles :: 4;
	fixture := open("X5-combined-retirement", max_handles);
	service := fixture.host.service;
	session := fixture.session;
	handle := fixture.host.session;

	old_ticket := submit(fixture, "old :: 1;");
	observation := await(fixture, old_ticket);
	assert(observation.update.kind == .PUBLISHED);
	Service.free_observation(*observation);
	release(fixture, old_ticket);

	Service.arm_pause(session, .PUBLICATION);
	ticket := submit(fixture, "replacement :: 2;");
	assert(Service.await_pause(session, .PUBLICATION));
	attached_ok, attached := Service.observe_ticket(service, ticket);
	assert(attached_ok && !attached.terminal);
	overflow_ok, _, overflow_error := Service.observe_ticket(service, ticket);
	assert(!overflow_ok && overflow_error.admission.limit == .LIVE_HANDLES);

	mailbox := Service.last_mailbox(session);
	assert(mailbox.ok && mailbox.syntax.count == 1 && mailbox.syntax[0].snapshot);
	head := session.head;
	assert(head && head.references == 1 && head.members.count == 1);
	head_source := head.members[0].source;
	provider_source := session.provider.documents[0].overlay.source;
	assert(head_source && provider_source && head_source != provider_source);
	assert(!session.registry.free_slots.count && session.registry.slots.count == max_handles);
	assert(session.registrations.count == max_handles);
	slots := session.registry.slots.data;
	registrations := session.registrations.data;
	completions := session.completions.data;
	completion_count := session.completions.count;
	queued_world: *Service.World;
	{
		push_allocator(Service.owner_allocator(session));
		queued_world = New(Service.World);
		queued_world.references = 1;
	}

	// The ledger tracks the delegate addresses, which include the owner headers.
	output_memory := mailbox.syntax.data.(*u8) - size_of(Service.Owned_Allocation);
	queued_world_memory := queued_world.(*u8) - size_of(Service.Owned_Allocation);
	head_memory := head.(*u8) - size_of(Service.Owned_Allocation);
	head_source_memory := head_source.(*u8) - size_of(Service.Owned_Allocation);
	provider_source_memory := provider_source.(*u8) - size_of(Service.Owned_Allocation);
	release_targets: [3]*void = .[head_memory, head_source_memory, provider_source_memory];
	before_allocations: s64;
	Service.with_lock(
		*allocation_ledger.gate,
		#code {
			assert(table_contains(*allocation_ledger.sizes, output_memory));
			assert(table_contains(*allocation_ledger.sizes, queued_world_memory));
			for release_targets {
				assert(table_contains(*allocation_ledger.sizes, it));
			}
			before_allocations = allocation_ledger.allocation_attempts;
			allocation_ledger.reject_allocations = true;
		}
	);

	Service.with_lock(
		*session.gate,
		#code {
			Service.release_world(session, queued_world);
			assert(session.retired_world_head == queued_world && session.retired_world_tail == queued_world);
			assert(!session.registrations[attached.waiter.slot].terminal);
		}
	);
	shutdown_ok, shutdown, shutdown_error := Service.request_shutdown(service, handle);
	assert(shutdown_ok, "Reserved shutdown failed at full capacity: %.", shutdown_error);
	assert(shutdown.slot == session.shutdown_registration.slot && shutdown.generation == session.shutdown_registration.generation);
	Service.with_lock(
		*session.gate,
		#code {
			assert(session.lifecycle == .DRAINING && !session.shutdown.terminal);
			assert(!session.retired_world_head && !session.retired_world_tail && !session.cleanup_pins);
			assert(session.completions.data == completions && session.completions.count == completion_count + 1);
		}
	);
	Service.with_lock(
		*allocation_ledger.gate,
		#code {
			assert(allocation_ledger.allocation_attempts == before_allocations);
			assert(!table_contains(*allocation_ledger.sizes, queued_world_memory));
		}
	);
	Service.arm_pause(session, .CLEANUP);
	Service.resume_pause(session, .PUBLICATION);
	assert(Service.await_pause(session, .CLEANUP));
	Service.with_lock(
		*session.gate,
		#code {
			assert(mailbox.consumed && !mailbox.syntax.data && mailbox.retired_output.syntax.count == 1);
			assert(session.cleanup_pins == 1 && !session.retired_output_head && !session.retired_output_tail);
			assert(session.lifecycle == .DRAINING);
		}
	);
	wait_ok, waited := Service.wait(service, shutdown, .{
		clock_identity = service.clock_identity,
		nanoseconds = 0,
	});
	assert(wait_ok && waited.timed_out && waited.observation.kind == .PENDING && waited.observation.phase == .DRAINING);
	assert(Service.bytes_equal(waited.observation.operation_identity.([]u8), session.shutdown.identity.([]u8)));
	Service.free_observation(*waited.observation);

	Service.resume_pause(session, .CLEANUP);
	Service.with_lock(
		*session.gate,
		#code {
			for 1..10 {
				if session.lifecycle == .STOPPED {
					break;
				}

				Service.wait_changed(session, 1_000_000_000);
			}

			assert(session.lifecycle == .STOPPED && session.shutdown.terminal);
			assert(Service.handle_is_live(*session.registry, attached.waiter));
			registration := session.registrations[attached.waiter.slot];
			assert(registration.terminal && registration.observation.kind == .UPDATE);
			assert(registration.observation.update.kind == .CANCELLED && registration.observation.update.cancellation == .SHUTDOWN);
		}
	);
	poll_ok, stopped := Service.poll(service, shutdown);
	assert(poll_ok && stopped.kind == .SHUTDOWN);
	assert(Service.bytes_equal(stopped.operation_identity.([]u8), session.shutdown.identity.([]u8)));
	Service.free_observation(*stopped);

	Service.with_lock(
		*allocation_ledger.gate,
		#code {
			assert(allocation_ledger.allocation_attempts == before_allocations, "Shutdown or output retirement attempted allocation.");
			assert(!table_contains(*allocation_ledger.sizes, output_memory), "Shutdown did not reclaim the discarded mailbox output.");
			for release_targets {
				assert(table_contains(*allocation_ledger.sizes, it));
			}
		}
	);

	// The cancelled update still owns its candidate world. Session release must drop the provider's reference, not the candidate's.
	assert(session.ledger.live[Service.Limit_Name.LIVE_HANDLES] == max_handles && !session.registry.free_slots.count);
	source_references := provider_source.references;
	assert(source_references == 2 && head_source.references == 1);
	release(fixture, handle);
	assert(!Service.handle_is_live(*session.registry, handle) && session.registry.free_slots.count == 1);
	assert(session.registry.free_slots.head == handle.slot && session.ledger.live[Service.Limit_Name.LIVE_HANDLES] == max_handles - 1);
	assert(session.registry.slots.data == slots && session.registry.slots.count == max_handles);
	assert(session.registrations.data == registrations && session.registrations.count == max_handles);
	assert(!session.head && !session.provider.documents[0].overlay.source && !session.provider.documents[0].has_overlay);
	assert(!session.retired_world_head && !session.retired_world_tail && !session.retired_source_head && !session.retired_source_tail && !session.cleanup_pins);
	assert(!provider_source.retired_references && !provider_source.next_retired && provider_source.references == source_references - 1);
	Service.with_lock(
		*allocation_ledger.gate,
		#code {
			assert(allocation_ledger.allocation_attempts == before_allocations, "Session release or its retirement cleanup attempted allocation.");
			assert(!table_contains(*allocation_ledger.sizes, head_memory) && !table_contains(*allocation_ledger.sizes, head_source_memory));
			assert(table_contains(*allocation_ledger.sizes, provider_source_memory));
			allocation_ledger.reject_allocations = false;
		}
	);

	release(fixture, attached.waiter);
	release(fixture, ticket);
	Service.with_lock(
		*allocation_ledger.gate,
		#code {
			assert(!table_contains(*allocation_ledger.sizes, provider_source_memory), "The cancelled update retained source backing after release.");
		}
	);
	release(fixture, shutdown);
	assert(!Service.session_of(service, handle) && !service.owned_allocations && !service.owned_bytes);
	assert_no_owned_allocations();
	print("X5/X8 combined world/output/source retirement at full handle capacity \e[92mPASS\e[0m\n");
}

Attaching_Ticket_Waiter :: struct {
	fixture: Fixture;
	ticket: Service.Handle(.TICKET);
	ok: bool;
	observation: Service.Ticket_Observation;
}

attach_ticket_waiter_job :: (thread: *Thread) -> s64 {
	attaching := thread.data.(*Attaching_Ticket_Waiter);
	attaching.ok, attaching.observation = Service.observe_ticket(attaching.fixture.host.service, attaching.ticket);
	return 0;
}

test_completion_before_waiter_return :: () {
	fixture := open("X1-before-pending-return");
	Service.arm_pause(fixture.session, .PUBLICATION);
	ticket := submit(fixture, "answer :: 42;");
	assert(Service.await_pause(fixture.session, .PUBLICATION));

	Service.arm_pause(fixture.session, .WAITER_ATTACHED);
	attaching := Attaching_Ticket_Waiter.{fixture = fixture, ticket = ticket};
	thread := Thread.{data = *attaching};
	assert(thread_init(*thread, attach_ticket_waiter_job));
	thread_start(*thread);
	assert(Service.await_pause(fixture.session, .WAITER_ATTACHED));

	Service.resume_pause(fixture.session, .PUBLICATION);
	published := await(fixture, ticket);
	assert(published.update.kind == .PUBLISHED);
	Service.free_observation(*published);
	Service.resume_pause(fixture.session, .WAITER_ATTACHED);
	join(*thread);

	waiter := attaching.observation.waiter;
	assert(attaching.ok && !attaching.observation.terminal && !!waiter.generation);
	observed := await(fixture, waiter);
	assert(observed.update.kind == .PUBLISHED);
	Service.free_observation(*observed);

	ok, records := Service.drain_completions(fixture.host.service, fixture.host.session, 8);
	assert(ok && records.count == 1);
	assert(records[0].registration.slot == waiter.slot && records[0].registration.generation == waiter.generation);
	assert(records[0].observation.update.kind == .PUBLISHED);
	Service.free_observation(*records[0].observation);
	array_free(records);

	release(fixture, waiter);
	release(fixture, ticket);
	close(fixture);
	print("X1 completion before pending return \e[92mPASS\e[0m\n");
}

test_registration_and_wait :: () {
	test_completion_before_waiter_return();
	for 0..3 {
		fixture := open(tprint("X1-%", it));
		skip_repoll := it == 3;
		publication_during_arming := it == 1 || skip_repoll;
		fixture.session.faults.skip_wait_arming_repoll = skip_repoll;
		Service.arm_pause(fixture.session, .PUBLICATION);
		ticket := submit(fixture, "answer :: 42;");
		assert(Service.await_pause(fixture.session, .PUBLICATION));
		if !it {
			Service.resume_pause(fixture.session, .PUBLICATION);
			observation := await(fixture, ticket);
			Service.free_observation(*observation);
		}

		ok, attached := Service.observe_ticket(fixture.host.service, ticket);
		assert(ok);
		if it {
			assert(!attached.terminal);
			waiting := Waiting.{service = fixture.host.service, handle = attached.waiter};
			thread: Thread;
			Service.arm_pause(fixture.session, .WAIT_ARMING);
			start_wait(*thread, *waiting);
			assert(Service.await_pause(fixture.session, .WAIT_ARMING));
			published: Service.Observation;
			if publication_during_arming {
				Service.resume_pause(fixture.session, .PUBLICATION);
				published = await(fixture, ticket);
				assert(published.update.kind == .PUBLISHED);
				Service.arm_pause(fixture.session, .WAIT_SLEEP);
				Service.resume_pause(fixture.session, .WAIT_ARMING);
				if skip_repoll {
					assert(Service.await_pause(fixture.session, .WAIT_SLEEP));
					Service.wake_test_waiters(fixture.session);
				}
			} else {
				Service.arm_pause(fixture.session, .WAIT_SLEEP);
				Service.resume_pause(fixture.session, .WAIT_ARMING);
				assert(Service.await_pause(fixture.session, .WAIT_SLEEP));
				Service.resume_pause(fixture.session, .PUBLICATION);
			}

			join(*thread);
			assert(waiting.ok && !waiting.outcome.timed_out && waiting.outcome.observation.update.kind == .PUBLISHED);
			if publication_during_arming {
				assert(fixture.session.pauses[Service.Test_Boundary.WAIT_SLEEP].enabled == !skip_repoll);
				assert(Service.bytes_equal(waiting.outcome.observation.operation_identity.([]u8), published.operation_identity.([]u8)));
				Service.free_observation(*published);
			}

			Service.free_observation(*waiting.outcome.observation);
			release(fixture, attached.waiter);
		} else {
			assert(attached.terminal && attached.observation.update.kind == .PUBLISHED);
			Service.free_observation(*attached.observation);
		}

		world := world_of(fixture, ticket);
		result := query(fixture, world, .SYNTAX_SNAPSHOT);
		_, description := Service.read_result(fixture.host.service, result.result);
		assert(description.snapshot.source == "answer :: 42;");
		tampered := result.result;
		tampered.session = xx "foreign session".([]u8);
		valid := Service.read_result(fixture.host.service, tampered);
		assert(!valid, "\e[91mInline routing bypassed the live handle's session binding.\e[0m");
		release(fixture, result.result);
		release(fixture, world);
		release(fixture, ticket);
		close(fixture);
	}

	print("X1 registration/wait orderings and lost-wake control \e[92mPASS\e[0m\n");
}

test_cancel_and_completion :: () {
	for 0..2 {
		fixture := open(tprint("X2-%", it));
		completion_first := it != 0;
		negative_control := it == 2;
		fixture.session.faults.report_caller_after_completion = negative_control;
		ticket := submit(fixture, "answer :: 42;");
		world := world_of(fixture, ticket);
		Service.arm_pause(fixture.session, .PUBLICATION);
		first := query(fixture, world, .SYNTAX_DIAGNOSTICS);
		assert(first.kind == .PENDING);
		assert(Service.await_pause(fixture.session, .PUBLICATION));
		second := query(fixture, world, .SYNTAX_DIAGNOSTICS);
		assert(second.kind == .PENDING);
		if completion_first {
			Service.resume_pause(fixture.session, .PUBLICATION);
			observation := await(fixture, second.waiter);
			Service.free_observation(*observation);
		}

		ok, cancelled := Service.cancel_waiter(fixture.host.service, first.waiter);
		reports_completion := cancelled.already_terminal && cancelled.observation.query.kind == .AVAILABLE;
		assert(ok && reports_completion == (completion_first && !negative_control));
		if !reports_completion {
			assert(!cancelled.already_terminal && cancelled.observation.query.kind == .CANCELLED);
			assert(cancelled.observation.query.cancellation == .CALLER);
		}

		if !it {
			Service.resume_pause(fixture.session, .PUBLICATION);
		}

		Service.free_observation(*cancelled.observation);
		observation := await(fixture, second.waiter);
		assert(observation.query.kind == .AVAILABLE);
		Service.free_observation(*observation);
		first_outcome := await(fixture, first.waiter);
		assert(first_outcome.query.kind == ifx completion_first then .AVAILABLE else .CANCELLED);
		Service.free_observation(*first_outcome);
		_, records := Service.drain_completions(fixture.host.service, fixture.host.session, 8);
		assert(records.count == 2);
		for * records {
			Service.free_observation(*it.observation);
		}

		array_free(records);
		release(fixture, first.waiter);
		release(fixture, second.waiter);
		release(fixture, world);
		release(fixture, ticket);
		close(fixture);
	}

	print("X2 caller/completion orderings and precedence control \e[92mPASS\e[0m\n");
}

test_retirement_while_waiting :: (negative_control := false) {
	fixture := open("X3");
	fixture.session.faults.allow_reused_waiter_generation = negative_control;
	Service.arm_pause(fixture.session, .PUBLICATION);
	ticket := submit(fixture, "answer :: 42;");
	assert(Service.await_pause(fixture.session, .PUBLICATION));
	_, attached := Service.observe_ticket(fixture.host.service, ticket);
	waiting := Waiting.{service = fixture.host.service, handle = attached.waiter};
	thread: Thread;
	Service.arm_pause(fixture.session, .WAIT_ARMING);
	start_wait(*thread, *waiting);
	assert(Service.await_pause(fixture.session, .WAIT_ARMING));
	release(fixture, attached.waiter);
	_, replacement := Service.observe_ticket(fixture.host.service, ticket);
	assert(replacement.waiter.slot == attached.waiter.slot && replacement.waiter.generation != attached.waiter.generation);
	if negative_control {
		Service.resume_pause(fixture.session, .PUBLICATION);
		published := await(fixture, ticket);
		assert(published.update.kind == .PUBLISHED);
		Service.free_observation(*published);
	}

	Service.resume_pause(fixture.session, .WAIT_ARMING);
	join(*thread);
	if negative_control {
		assert(waiting.ok && !waiting.outcome.timed_out && waiting.outcome.observation.update.kind == .PUBLISHED);
		Service.free_observation(*waiting.outcome.observation);
	} else {
		assert(!waiting.ok && waiting.error.code == .INVALID_HANDLE);
		Service.resume_pause(fixture.session, .PUBLICATION);
	}

	observation := await(fixture, replacement.waiter);
	assert(observation.update.kind == .PUBLISHED);
	Service.free_observation(*observation);
	drained, records := Service.drain_completions(fixture.host.service, fixture.host.session, 8);
	assert(drained && records.count == 1);
	assert(records[0].registration.slot == replacement.waiter.slot && records[0].registration.generation == replacement.waiter.generation);
	Service.free_observation(*records[0].observation);
	array_free(records);
	release(fixture, replacement.waiter);
	release(fixture, ticket);
	close(fixture);
	ok, _, error := Service.poll(fixture.host.service, attached.waiter);
	assert(!ok && error.code == .INVALID_HANDLE);
	print("X3 retirement/reuse/stale lookup (generation control: %) \e[92mPASS\e[0m\n", negative_control);
}

test_shutdown_deadline_and_owners :: () {
	for 0..1 {
		fixture := open(tprint("X8-%", it));
		ticket := submit(fixture, "old :: 1;");
		world := world_of(fixture, ticket);
		published := await(fixture, ticket);
		assert(published.update.kind == .PUBLISHED);
		result := query(fixture, world, .SYNTAX_SNAPSHOT);
		Service.arm_pause(fixture.session, ifx it then .PUBLICATION else .PARSED);
		new_ticket := submit(fixture, "new :: 2;");
		boundary := ifx it then Service.Test_Boundary.PUBLICATION else .PARSED;
		assert(Service.await_pause(fixture.session, boundary));
		ok, shutdown := Service.request_shutdown(fixture.host.service, fixture.host.session);
		assert(ok);
		_, repeated := Service.request_shutdown(fixture.host.service, fixture.host.session);
		_, first_observation := Service.poll(fixture.host.service, shutdown);
		_, repeated_observation := Service.poll(fixture.host.service, repeated);
		assert(Service.bytes_equal(first_observation.operation_identity.([]u8), repeated_observation.operation_identity.([]u8)));
		Service.free_observation(*first_observation);
		Service.free_observation(*repeated_observation);
		_, waited := Service.wait(
			fixture.host.service,
			shutdown,
			.{
				clock_identity = fixture.host.service.clock_identity,
				nanoseconds = 0,
			}
		);
		assert(waited.timed_out && waited.observation.phase == .DRAINING);
		Service.free_observation(*waited.observation);
		batch := Service.begin_batch(fixture.host);
		assert(Service.set_overlay(*batch, "\e[91a.jai\e[0m", "forbidden :: 3;"));
		accepted, _, error := Service.submit_batch(*batch);
		assert(!accepted && error.code == .SERVICE_CLOSED);
		cancelled := await(fixture, new_ticket);
		assert(cancelled.update.kind == .CANCELLED && cancelled.update.cancellation == .SHUTDOWN);
		Service.resume_pause(fixture.session, boundary);
		assert(thread_is_done(*fixture.session.reaper, 10_000), "\e[91mShutdown depended on host polling.\e[0m");
		observation := await(fixture, shutdown);
		assert(observation.kind == .SHUTDOWN);
		Service.free_observation(*observation);
		after_return := await(fixture, new_ticket);
		assert(after_return.update.kind == .CANCELLED && after_return.update.cancellation == .SHUTDOWN);
		assert(Service.bytes_equal(after_return.operation_identity.([]u8), cancelled.operation_identity.([]u8)));
		assert(Service.bytes_equal(after_return.provider_frontier, cancelled.provider_frontier));
		Service.free_observation(*after_return);
		Service.free_observation(*cancelled);
		release(fixture, shutdown);
		release(fixture, repeated);
		release(fixture, new_ticket);
		release(fixture, fixture.host.session);
		session_readable, _, session_error := Service.describe_session(fixture.host.service, fixture.host.session);
		assert(!session_readable && session_error.code == .INVALID_HANDLE);
		retained_ticket := await(fixture, ticket);
		assert(retained_ticket.update.kind == .PUBLISHED);
		assert(Service.bytes_equal(retained_ticket.operation_identity.([]u8), published.operation_identity.([]u8)));
		assert(Service.bytes_equal(retained_ticket.update.world_identity.([]u8), published.update.world_identity.([]u8)));
		Service.free_observation(*retained_ticket);

		if it {
			release(fixture, result.result);
			world_readable, retained_world := Service.read_world(fixture.host.service, world);
			assert(world_readable && Service.bytes_equal(retained_world.identity.([]u8), published.update.world_identity.([]u8)));
			release(fixture, world);
			retained_ticket = await(fixture, ticket);
			assert(retained_ticket.update.kind == .PUBLISHED);
			assert(Service.bytes_equal(retained_ticket.update.world_identity.([]u8), published.update.world_identity.([]u8)));
			Service.free_observation(*retained_ticket);
			release(fixture, ticket);
		} else {
			release(fixture, ticket);
			release(fixture, world);
			result_readable, description := Service.read_result(fixture.host.service, result.result);
			assert(result_readable && description.snapshot.source == "old :: 1;");
			assert(Service.bytes_equal(description.world_identity.([]u8), published.update.world_identity.([]u8)));
			release(fixture, result.result);
		}

		Service.free_observation(*published);
		assert(!Service.session_of(fixture.host.service, fixture.host.session));
		assert(!fixture.host.service.owned_allocations && !fixture.host.service.owned_bytes);
		assert_no_owned_allocations();
	}

	print("X7/X8 shutdown/deadline/surviving owner \e[92mPASS\e[0m\n");
}

Drain_Fixture :: struct {
	fixture: Fixture;
	ticket: Service.Handle(.TICKET);
	world: Service.Handle(.WORLD);
	first: Service.Handle(.WAITER);
	second: Service.Handle(.WAITER);
}

prepared_drain :: (name: string, held := false) -> Drain_Fixture {
	fixture := open(name);
	ticket := submit(fixture, "answer :: 42;");
	world := world_of(fixture, ticket);
	Service.arm_pause(fixture.session, .PUBLICATION);
	first := query(fixture, world, .SYNTAX_DIAGNOSTICS);
	assert(Service.await_pause(fixture.session, .PUBLICATION));
	second := query(fixture, world, .SYNTAX_DIAGNOSTICS);
	assert(first.kind == .PENDING && second.kind == .PENDING);
	if !held {
		Service.resume_pause(fixture.session, .PUBLICATION);
		observation := await(fixture, second.waiter);
		assert(observation.query.kind == .AVAILABLE);
		Service.free_observation(*observation);
	}

	return .{
		fixture = fixture,
		ticket = ticket,
		world = world,
		first = first.waiter,
		second = second.waiter,
	};
}

finish_drain :: (
	drain: Drain_Fixture,
	first_released := false,
	session_released := false,
	ticket_released := false,
	held := false
) {
	if held {
		Service.resume_pause(drain.fixture.session, .PUBLICATION);
	}

	if !first_released {
		release(drain.fixture, drain.first);
	}

	release(drain.fixture, drain.second);
	release(drain.fixture, drain.world);
	if !ticket_released {
		release(drain.fixture, drain.ticket);
	}

	if session_released {
		assert(!Service.session_of(drain.fixture.host.service, drain.fixture.host.session));
		assert_no_owned_allocations();
	} else {
		close(drain.fixture);
	}
}

free_records :: (records: []Service.Completion_Record, allocator: Allocator = context.allocator) {
	for * records {
		Service.free_observation(*it.observation,, allocator);
	}

	free(records.data,, allocator);
}

Output_Action :: enum {
	NONE;
	RELEASE_WAITER;
	POLL_WAITER;
	RELEASE_TICKET;
	OTHER_DRAIN;
	RELEASE_SESSION;
	COMPLETE_WORK;
	CANCEL_WAITER;
	REQUEST_SHUTDOWN;
	REPLACE_SOURCE;
	STOP_AND_RELEASE_SESSION;
	RETIRE_AND_REUSE_SESSION;
	RELEASE_QUERY_WORLD;
	RETIRE_QUERY_OWNER;
	RELEASE_ACCESS_RESULT;
	RETIRE_ACCESS_OWNER;
	RETIRE_COORDINATOR_HANDLE;
	RETIRE_COORDINATOR_OWNER;
	REPLACE_HELD_SOURCE;
	CHECK_PRIVATE_OPEN;
	REJECT_ACTIVE_RELEASE;
	CHECK_STAGING_SHUTDOWN;
	TAKE_ANALYSIS_CAPACITY;
	FILL_REGISTRATION_CAPACITY;
	FILL_OPERATION_CAPACITY;
	GROW_PROVIDER_CLONE_COUNTS;
	GROW_PROVIDER_REVISION_COUNTS;
	FILL_SHUTDOWN_CAPACITY;
	COMPLETE_SHUTDOWN;
	TAKE_RETAIN_CAPACITY;
	TAKE_OPERATION_CAPACITY;
	RETIRE_RETAIN_OWNER;
	COMPLETE_WAITER_TICKET;
	REPLACE_WAITER_TICKET;
	FILL_WAITER_CAPACITY;
	START_QUERY_TASK;
	FILL_QUERY_TASK_OPERATIONS;
	JOIN_QUERY_PUBLICATION;
	CANCEL_QUERY_PUBLICATION;
	REPLACE_QUERY_PUBLICATION;
	FILL_QUERY_OPERATION_CAPACITY;
	SPARE_QUERY_OPERATION_CAPACITY;
	TAKE_PENDING_CAPACITY;
	TAKE_COMPLETION_CAPACITY;
	RETIRE_SELECTED_WORLD;
	RETIRE_SELECTED_RESULT;
	ISSUE_COMPETING_RESULT;
	EXHAUST_RESULT_COUNTER;
	EXHAUST_OPERATION_COUNTER;
	EXHAUST_WORLD_COUNTER;
	RETIRE_IMMEDIATE_WORLD;
	FILL_SOURCE_WORLD_CAPACITY;
	FILL_SOURCE_TASK_CAPACITY;
	FILL_SOURCE_READY_CAPACITY;
	SPARE_SOURCE_WORLD_CAPACITY;
	SPARE_SOURCE_TASK_CAPACITY;
	SPARE_SOURCE_READY_CAPACITY;
}

Output_Interleaving :: struct {
	drain: Drain_Fixture;
	action: Output_Action;
	waiter_allocator: Allocator;
	waiter_backing_memory: *void;
	ok: bool;
	replacement: Service.Handle(.RESULT);
	replacement_world: Service.Handle(.WORLD);
	surviving_world: Service.Handle(.WORLD);
	access_result: Service.Handle(.RESULT);
	surviving_result: Service.Handle(.RESULT);
	coordinator_case: Coordinator_Argument_Case;
	coordinator_shutdown: Service.Handle(.SHUTDOWN);
	active_source_retirement: bool;
	await_shutdown: bool;
	retirement_ticket: Service.Handle(.TICKET);
	retirement_waiter: Service.Handle(.WAITER);
	retirement_world: Service.Handle(.WORLD);
	analysis_ticket: Service.Handle(.TICKET);
	records: []Service.Completion_Record;
	retained_worlds: []Service.Handle(.WORLD);
	retained_results: []Service.Handle(.RESULT);
	competing_worlds: [..]Service.Handle(.WORLD);
	competing_shutdowns: [..]Service.Handle(.SHUTDOWN);
	competing_waiters: [..]Service.Handle(.WAITER);
	competing_tickets: [..]Service.Handle(.TICKET);
	replacement_ticket: Service.Handle(.TICKET);
	source_capacity: s64;
}

output_interleaving_job :: (thread: *Thread) -> s64 {
	job := thread.data.(*Output_Interleaving);
	fixture := job.drain.fixture;
	if job.action == {
		case .ISSUE_COMPETING_RESULT;
			started := query(fixture, job.drain.world, .SYNTAX_SNAPSHOT);
			assert(started.kind == .AVAILABLE);
			job.replacement = started.result;
			job.ok = true;

		case .EXHAUST_OPERATION_COUNTER;
			Service.with_lock(
				*fixture.session.gate,
				#code {
					fixture.session.identities.operation_counter.next = Service.U64_MAX;
				}
			);

			job.ok = true;

		case .EXHAUST_WORLD_COUNTER;
			Service.with_lock(
				*fixture.session.gate,
				#code {
					fixture.session.identities.world_counter.next = Service.U64_MAX;
				}
			);

			job.ok = true;

		case .EXHAUST_RESULT_COUNTER;
			Service.with_lock(
				*fixture.session.gate,
				#code {
					fixture.session.identities.result_counter.next = Service.U64_MAX;
				}
			);

			job.ok = true;

		case .RETIRE_IMMEDIATE_WORLD;
			ticket := submit(fixture, "answer :: 99;");
			observation := await(fixture, ticket);
			assert(observation.update.kind == .PUBLISHED);
			Service.free_observation(*observation);
			release(fixture, ticket);
			release(fixture, job.drain.first);
			release(fixture, job.drain.second);
			release(fixture, job.drain.world);
			release(fixture, job.drain.ticket);
			for job.retained_worlds {
				release(fixture, it);
			}

			job.ok = true;

		case .RETIRE_SELECTED_RESULT;
			release(fixture, job.drain.first);
			release(fixture, job.drain.second);
			job.ok = true;

		case .RELEASE_WAITER;
			job.ok = Service.release(fixture.host.service, job.drain.first);
			if job.ok {
				started := query(fixture, job.drain.world, .SYNTAX_SNAPSHOT);
				assert(started.kind == .AVAILABLE);
				job.replacement = started.result;
			}

		case .POLL_WAITER;
			ok, observation, error := Service.poll(fixture.host.service, job.drain.first,, job.waiter_allocator);
			job.ok = !ok && error.code == .INVALID_HANDLE;
			Service.free_observation(*observation,, job.waiter_allocator);
			Service.with_lock(
				*allocation_ledger.gate,
				#code {
					assert(table_contains(*allocation_ledger.sizes, job.waiter_backing_memory));
				}
			);

		case .OTHER_DRAIN;
			job.ok, job.records = Service.drain_completions(fixture.host.service, fixture.host.session, 8);

		case .RELEASE_TICKET;
			job.ok = Service.release(fixture.host.service, job.drain.ticket);
			if job.ok {
				started := query(fixture, job.drain.world, .SYNTAX_SNAPSHOT);
				assert(started.kind == .AVAILABLE);
				job.replacement = started.result;
			}

		case .COMPLETE_WAITER_TICKET;
			Service.resume_pause(fixture.session, .PUBLICATION);
			observation := await(fixture, job.drain.ticket);
			job.ok = observation.kind == .UPDATE;
			Service.free_observation(*observation);

		case .REPLACE_WAITER_TICKET;
			job.ok = Service.release(fixture.host.service, job.drain.ticket);
			assert(job.ok);
			job.replacement_ticket = submit(fixture, "answer :: 44;");
			assert(job.replacement_ticket.slot == job.drain.ticket.slot && job.replacement_ticket.generation != job.drain.ticket.generation);

		case .FILL_WAITER_CAPACITY;
			target: s64;
			Service.with_lock(
				*fixture.session.gate,
				#code {
					operation := fixture.session.registrations[job.drain.ticket.slot].operation;
					target = max(job.source_capacity, max(8, (operation.waiters.count + 1) * 2));
				}
			);

			while true {
				filled: bool;
				Service.with_lock(
					*fixture.session.gate,
					#code {
						filled = fixture.session.registrations[job.drain.ticket.slot].operation.waiters.count >= target;
					}
				);

				if filled {
					break;
				}


				ok, observed := Service.observe_ticket(fixture.host.service, job.drain.ticket);
				assert(ok && !observed.terminal && observed.waiter.generation);
				array_add(*job.competing_waiters, observed.waiter);
			}

			job.ok = true;

		case .RELEASE_SESSION;
			job.ok = Service.release(fixture.host.service, fixture.host.session);

		case .COMPLETE_WORK;
			Service.resume_pause(fixture.session, .PUBLICATION);
			observation := await(fixture, job.drain.second);
			job.ok = (
				observation.kind == .QUERY && observation.query.kind == .AVAILABLE
				|| observation.kind == .UPDATE && observation.update.kind == .PUBLISHED
			);
			Service.free_observation(*observation);

		case .CANCEL_WAITER;
			ok, cancelled := Service.cancel_waiter(fixture.host.service, job.drain.first);
			job.ok = ok && !cancelled.already_terminal;
			Service.free_observation(*cancelled.observation);

		case .REQUEST_SHUTDOWN;
			ok, shutdown := Service.request_shutdown(fixture.host.service, fixture.host.session);
			job.ok = ok;
			if ok {
				if job.await_shutdown {
					observation := await(fixture, shutdown);
					Service.free_observation(*observation);
				}

				release(fixture, shutdown);
			}

		case .RETIRE_SELECTED_WORLD;
			ticket := submit(fixture, "answer :: 99;");
			observation := await(fixture, ticket);
			assert(observation.update.kind == .PUBLISHED);
			Service.free_observation(*observation);
			release(fixture, ticket);
			release(fixture, job.retirement_world);
			release(fixture, job.retirement_ticket);
			release(fixture, job.retirement_waiter);
			job.ok = true;

		case .REPLACE_SOURCE;
			ticket := submit(fixture, "answer :: 99;");
			observation := await(fixture, ticket);
			job.ok = observation.update.kind == .PUBLISHED;
			Service.free_observation(*observation);
			release(fixture, ticket);

		case .STOP_AND_RELEASE_SESSION;		#through;
		case .RETIRE_AND_REUSE_SESSION;
			ok, shutdown := Service.request_shutdown(fixture.host.service, fixture.host.session);
			assert(ok);
			if job.active_source_retirement {
				job.coordinator_shutdown = shutdown;
			} else {
				Service.resume_pause(fixture.session, .PUBLICATION);
				observation := await(fixture, shutdown);
				Service.free_observation(*observation);
				release(fixture, shutdown);
			}

			job.ok = Service.release(fixture.host.service, fixture.host.session);
			if job.ok && job.action == .RETIRE_AND_REUSE_SESSION {
				retained, replacement := Service.retain(fixture.host.service, job.drain.world);
				assert(retained);
				job.replacement_world = replacement;
				assert(replacement.slot == fixture.host.session.slot && replacement.generation != fixture.host.session.generation);
			}

		case .REPLACE_HELD_SOURCE;
			ticket := submit(fixture, "answer :: 99;");
			Service.resume_pause(fixture.session, .PUBLICATION);
			observation := await(fixture, ticket);
			job.ok = observation.update.kind == .PUBLISHED;
			Service.free_observation(*observation);
			release(fixture, ticket);

		case .RELEASE_QUERY_WORLD;
			job.ok = Service.release(fixture.host.service, job.drain.world);
			retained, replacement := Service.retain(fixture.host.service, job.surviving_world);
			assert(retained && replacement.slot == job.drain.world.slot && replacement.generation != job.drain.world.generation);
			job.replacement_world = replacement;

		case .RELEASE_ACCESS_RESULT;
			job.ok = Service.release(fixture.host.service, job.access_result);
			retained, replacement := Service.retain(fixture.host.service, job.surviving_result);
			assert(retained && replacement.slot == job.access_result.slot && replacement.generation != job.access_result.generation);
			job.replacement = replacement;

		case .RETIRE_QUERY_OWNER;	#through;
		case .RETIRE_ACCESS_OWNER;
			ok, shutdown := Service.request_shutdown(fixture.host.service, fixture.host.session);
			assert(ok);
			observation := await(fixture, shutdown);
			Service.free_observation(*observation);
			release(fixture, shutdown);
			job.ok = Service.release(fixture.host.service, fixture.host.session);
			if job.access_result.owner_token {
				release(fixture, job.access_result);
			}

			if job.drain.first.owner_token {
				release(fixture, job.drain.first);
				release(fixture, job.drain.second);
			}

			release(fixture, job.drain.world);
			release(fixture, job.drain.ticket);
			if job.retirement_ticket.owner_token {
				release(fixture, job.retirement_ticket);
			}

		case .RETIRE_COORDINATOR_HANDLE;
			retire_coordinator_argument(job, false);

		case .RETIRE_COORDINATOR_OWNER;
			retire_coordinator_argument(job, true);

		case .CHECK_PRIVATE_OPEN;
			unpublished: bool;
			Service.with_lock(
				*fixture.host.service.directory,
				#code {
					unpublished = fixture.host.service.sessions.count == 1 && fixture.host.service.sessions[0] == fixture.session;
				}
			);

			drained, records := Service.drain_completions(fixture.host.service, fixture.host.session, 8);
			job.records = records;
			job.ok = unpublished && drained && records.count == 2;

		case .REJECT_ACTIVE_RELEASE;
			released, error := Service.release(fixture.host.service, fixture.host.session);
			job.ok = !released && error.code == .ACTIVE_SESSION;

		case .CHECK_STAGING_SHUTDOWN;
			released, error := Service.release(fixture.host.service, fixture.host.session);
			assert(!released && error.code == .ACTIVE_SESSION);
			ok, shutdown := Service.request_shutdown(fixture.host.service, fixture.host.session);
			assert(ok);
			wait_ok, waited := Service.wait(
				fixture.host.service,
				shutdown,
				.{
					clock_identity = fixture.host.service.clock_identity,
					nanoseconds = 0,
				}
			);

			assert(wait_ok && waited.timed_out && waited.observation.phase == .DRAINING);
			Service.free_observation(*waited.observation);
			released, error = Service.release(fixture.host.service, fixture.host.session);
			assert(!released && error.code == .ACTIVE_SESSION);
			described, description := Service.describe_session(fixture.host.service, fixture.host.session);
			assert(described && Service.bytes_equal(description.session_identity.([]u8), fixture.host.session_identity.([]u8)));
			Service.free_description(*description);
			read_ok := Service.read_world(fixture.host.service, job.drain.world);
			assert(read_ok);
			release(fixture, shutdown);
			job.ok = true;

		case .TAKE_ANALYSIS_CAPACITY;
			_, description := Service.describe_session(fixture.host.service, fixture.host.session);
			ok, accepted := Service.request_analysis(
				fixture.host.service,
				fixture.host.session,
				.{
					version = Service.INTERFACE_VERSION,
					expected_frontier = description.accepted_frontier,
					documents = .[Service.harness_document(fixture.host, "a.jai")],
				}
			);

			job.ok = ok;
			job.analysis_ticket = accepted.ticket;
			free(accepted.frontier.data);
			Service.free_description(*description);

		case .COMPLETE_SHUTDOWN;
			Service.resume_pause(fixture.session, .PUBLICATION);
			observation := await(fixture, job.coordinator_shutdown);
			job.ok = observation.kind == .SHUTDOWN;
			Service.free_observation(*observation);

		case .GROW_PROVIDER_CLONE_COUNTS;
			Service.with_lock(
				*fixture.session.gate,
				#code {
					push_allocator(Service.owner_allocator(fixture.session));
					array_add(*fixture.session.provider.documents, fixture.session.provider.documents[0]);
					array_add(*fixture.session.provider.contexts, fixture.session.provider.contexts[0]);
				}
			);

			job.ok = true;

		case .GROW_PROVIDER_REVISION_COUNTS;
			Service.with_lock(
				*fixture.session.gate,
				#code {
					push_allocator(Service.owner_allocator(fixture.session));
					array_add(*fixture.session.provider.documents[0].used_revisions, fixture.session.provider.documents[0].used_revisions[0]);
				}
			);

			job.ok = true;

		case .FILL_QUERY_OPERATION_CAPACITY; #through;
		case .FILL_QUERY_TASK_OPERATIONS;
			target: s64;
			Service.with_lock(
				*fixture.session.gate,
				#code {
					operation := fixture.session.registrations[job.drain.first.slot].operation;
					target = max(job.source_capacity, max(8, (operation.query_data.task.operations.count + 1) * 2));
				}
			);

			while true {
				filled: bool;
				Service.with_lock(
					*fixture.session.gate,
					#code {
						operation := fixture.session.registrations[job.drain.first.slot].operation;
						filled = operation.query_data.task.operations.count >= target;
					}
				);

				if filled {
					break;
				}


				started := query(fixture, job.drain.world, .SYNTAX_DIAGNOSTICS);
				assert(started.kind == .PENDING);
				array_add(*job.competing_waiters, started.waiter);
			}

			if job.action == .FILL_QUERY_OPERATION_CAPACITY {
				Service.with_lock(
					*fixture.session.gate,
					#code {
						fixture.session.operations.allocated = fixture.session.operations.count;
					}
				);
			}

			job.ok = true;

		case .SPARE_QUERY_OPERATION_CAPACITY;
			Service.with_lock(
				*fixture.session.gate,
				#code {
					assert(job.source_capacity > fixture.session.operations.count);
					fixture.session.operations.allocated = job.source_capacity;
				}
			);
			job.ok = true;

		case .JOIN_QUERY_PUBLICATION;
			started := query(fixture, job.drain.world, .SYNTAX_DIAGNOSTICS);
			assert(started.kind == .PENDING);
			array_add(*job.competing_waiters, started.waiter);
			job.ok = true;

		case .CANCEL_QUERY_PUBLICATION;
			for Service.Handle(.WAITER).[job.drain.first, job.drain.second] {
				ok, cancelled := Service.cancel_waiter(fixture.host.service, it);
				assert(ok && !cancelled.already_terminal && cancelled.observation.query.kind == .CANCELLED);
				Service.free_observation(*cancelled.observation);
			}

			job.ok = true;

		case .REPLACE_QUERY_PUBLICATION;
			job.replacement_ticket = submit(fixture, "answer :: 99;");
			job.ok = true;

		case .START_QUERY_TASK;
			Service.arm_pause(fixture.session, .SELECTED);
			started := query(fixture, job.drain.world, .SYNTAX_DIAGNOSTICS);
			assert(started.kind == .PENDING && Service.await_pause(fixture.session, .SELECTED));
			array_add(*job.competing_waiters, started.waiter);
			job.ok = true;

		case .SPARE_SOURCE_WORLD_CAPACITY; #through;
		case .SPARE_SOURCE_TASK_CAPACITY; #through;
		case .SPARE_SOURCE_READY_CAPACITY;
			Service.with_lock(
				*fixture.session.gate,
				#code {
					if job.action == {
						case .SPARE_SOURCE_WORLD_CAPACITY;
							fixture.session.worlds.allocated = job.source_capacity;
						case .SPARE_SOURCE_TASK_CAPACITY;
							fixture.session.tasks.allocated = job.source_capacity;
						case .SPARE_SOURCE_READY_CAPACITY;
							fixture.session.ready.allocated = job.source_capacity;
					}
				}
			);
			job.ok = true;

		case .FILL_SOURCE_WORLD_CAPACITY; #through;
		case .FILL_SOURCE_TASK_CAPACITY; #through;
		case .FILL_SOURCE_READY_CAPACITY;
			Service.with_lock(
				*fixture.session.gate,
				#code {
					if job.action == {
						case .FILL_SOURCE_WORLD_CAPACITY;
							fixture.session.worlds.allocated = fixture.session.worlds.count;
						case .FILL_SOURCE_TASK_CAPACITY;
							fixture.session.tasks.allocated = fixture.session.tasks.count;
						case .FILL_SOURCE_READY_CAPACITY;
							fixture.session.ready.allocated = fixture.session.ready.count;
					}
				}
			);
			job.ok = true;

		case .FILL_OPERATION_CAPACITY;
			target: s64;
			Service.with_lock(
				*fixture.session.gate,
				#code {
					target = max(8, (fixture.session.operations.count + 1) * 2);
				}
			);

			_, description := Service.describe_session(fixture.host.service, fixture.host.session);
			while true {
				filled: bool;
				Service.with_lock(
					*fixture.session.gate,
					#code {
						filled = fixture.session.operations.count >= target;
						}
				);

				if filled {
					break;
				}


				ok, accepted := Service.request_analysis(
					fixture.host.service,
					fixture.host.session,
					.{
						version = Service.INTERFACE_VERSION,
						expected_frontier = description.accepted_frontier,
						documents = .[Service.harness_document(fixture.host, "a.jai")],
					}
				);

				assert(ok);
				array_add(*job.competing_tickets, accepted.ticket);
				free(accepted.frontier.data);
				observation := await(fixture, accepted.ticket);
				assert(observation.update.kind == .PUBLISHED);
				Service.free_observation(*observation);
			}

			Service.free_description(*description);
			job.ok = true;

		case .FILL_REGISTRATION_CAPACITY; #through;
		case .FILL_SHUTDOWN_CAPACITY;
			target: s64;
			Service.with_lock(
				*fixture.session.gate,
				#code {
					target = max(8, (fixture.session.registry.slots.count + 1) * 2);
				}
			);

			while true {
				filled: bool;
				Service.with_lock(
					*fixture.session.gate,
					#code {
						filled = fixture.session.registry.slots.count >= target;
					}
				);

				if filled {
					break;
				}


				if job.action == .FILL_SHUTDOWN_CAPACITY {
					ok, duplicate := Service.request_shutdown(fixture.host.service, fixture.host.session);
					assert(ok);
					array_add(*job.competing_shutdowns, duplicate);
				} else {
					ok, duplicate := Service.retain(fixture.host.service, job.drain.world);
					assert(ok);
					array_add(*job.competing_worlds, duplicate);
				}
			}

			job.ok = true;

		case .TAKE_RETAIN_CAPACITY;		#through;
		case .TAKE_OPERATION_CAPACITY;	#through;
		case .TAKE_PENDING_CAPACITY;	#through;
		case .TAKE_COMPLETION_CAPACITY;
			name := Service.Limit_Name.LIVE_HANDLES;
			if job.action == {
				case .TAKE_OPERATION_CAPACITY;
					name = .IN_FLIGHT_OPERATIONS;
				case .TAKE_PENDING_CAPACITY;
					name = .PENDING_REGISTRATIONS;
				case .TAKE_COMPLETION_CAPACITY;
					name = .COMPLETION_RECORDS;
			}

			Service.with_lock(
				*fixture.session.gate,
				#code {
					fixture.session.ledger.limits.values[name] = fixture.session.ledger.live[name] + fixture.session.ledger.reserved[name];
				}
			);

			job.ok = true;

		case .RETIRE_RETAIN_OWNER;
			ok, shutdown := Service.request_shutdown(fixture.host.service, fixture.host.session);
			assert(ok);
			Service.resume_pause(fixture.session, .PUBLICATION);
			observation := await(fixture, shutdown);
			Service.free_observation(*observation);
			release(fixture, shutdown);
			release(fixture, fixture.host.session);
			release(fixture, job.drain.first);
			release(fixture, job.drain.second);
			release(fixture, job.drain.world);
			release(fixture, job.drain.ticket);
			for job.retained_worlds {
				release(fixture, it);
			}

			for job.retained_results {
				release(fixture, it);
			}

			if job.coordinator_shutdown.owner_token {
				release(fixture, job.coordinator_shutdown);
			}

			if job.retirement_ticket.owner_token {
				release(fixture, job.retirement_ticket);
			}

			if job.retirement_waiter.owner_token {
				release(fixture, job.retirement_waiter);
			}

			job.ok = !Service.session_of(fixture.host.service, fixture.host.session);
	}


	return 0;
}

Source_Revalidation_Snapshot :: struct {
	identities: Service.Session_Identities;
	ledger: Service.Resource_Ledger;
	frontier_next: u64;
	documents: s64;
	contexts: s64;
	next_allocations: s64;
	preparation_allocations: [2]s64;
	protected_source: *Service.Source_Backing;
	protected_references: s64;
}

Output_Probe :: struct {
	backing: Allocation_Ledger;
	allocations: s64;
	fail_at: s64;
	direct: bool;
	job: Output_Interleaving;
	gate_progress: bool;
	registration_probe: *Registration_Probe;
	source_document: []u8;
	source_references: [2]s64;
	source_active_admissions: [2]s64;
	source_revalidation: *Source_Revalidation_Snapshot;
}

output_probe_allocate :: (mode: Allocator_Mode, size: s64, old_size: s64, old_memory: *void, data: *void) -> *void {
	probe := data.(*Output_Probe);
	if mode == .ALLOCATE || mode == .RESIZE {
		probe.allocations += 1;
		if probe.allocations == 1 && probe.job.action != .NONE {
			push_allocator(context.default_allocator);
			if probe.registration_probe {
				probe.registration_probe.running = true;
			}

			thread := Thread.{data = *probe.job};
			if probe.direct {
				output_interleaving_job(*thread);
				probe.gate_progress = true;
			} else {
				assert(thread_init(*thread, output_interleaving_job));
				thread_start(*thread);
				probe.gate_progress = thread_is_done(*thread, 10_000);
				assert(probe.gate_progress, "\e[91mA caller allocator ran while the service state gate was held.\e[0m");
				thread_deinit(*thread);
			}

			if probe.registration_probe {
				probe.registration_probe.running = false;
			}
		}

		if probe.source_document.count {
			session := probe.job.drain.fixture.session;
			Service.with_lock(
				*session.gate,
				#code {
					state := Service.find_document(session.provider, probe.source_document);
					assert(probe.allocations <= probe.source_references.count);
					if probe.source_revalidation && session.session_released {
						probe.source_references[probe.allocations - 1] = probe.source_revalidation.protected_source.references;
					} else {
						assert(state && state.has_overlay && state.overlay.source);
						probe.source_references[probe.allocations - 1] = state.overlay.source.references;
					}

					probe.source_active_admissions[probe.allocations - 1] = session.active_admissions;
					if probe.source_revalidation {
						snapshot := probe.source_revalidation;
						snapshot.preparation_allocations[probe.allocations - 1] = probe.registration_probe.allocations;
						if probe.allocations == 1 {
							snapshot.identities = session.identities;
							snapshot.ledger = session.ledger;
							snapshot.frontier_next = session.provider.frontier_counter.next;
							snapshot.documents = session.provider.documents.count;
							snapshot.contexts = session.provider.contexts.count;
							snapshot.protected_references = snapshot.protected_source.references;
							snapshot.next_allocations = 11 + xx (session.worlds.count >= session.worlds.allocated)
								+ xx (session.tasks.count >= session.tasks.allocated) + xx (session.ready.count >= session.ready.allocated);
						}
					}
				}
			);
		}

		if probe.allocations == probe.fail_at {
			return null;
		}
	}


	return spy_allocate(mode, size, old_size, old_memory, *probe.backing);
}

open_output_probe :: (probe: *Output_Probe) -> Allocator {
	init(*probe.backing.gate);
	probe.backing.delegate = context.default_allocator;
	return .{proc = output_probe_allocate, data = probe};
}

close_output_probe :: (probe: *Output_Probe) {
	assert(!probe.backing.live_bytes && !probe.backing.sizes.count, "\e[91mA failed or retired caller copy leaked.\e[0m");
	deinit(*probe.backing.sizes);
	destroy(*probe.backing.gate);
}

test_drain_allocation_failures :: (owner_snapshot := false) {
	drain := prepared_drain("X5-output-failures");
	probe: Output_Probe;
	allocator := open_output_probe(*probe);
	fail_at: s64 = 1;
	while true {
		probe.fail_at = ifx !owner_snapshot then fail_at;
		probe.allocations = 0;
		before_attempts: s64;
		before_bytes: s64;
		before_count: s64;
		if owner_snapshot {
			Service.with_lock(
				*allocation_ledger.gate,
				#code {
					before_attempts = allocation_ledger.allocation_attempts;
					before_bytes = allocation_ledger.live_bytes;
					before_count = allocation_ledger.sizes.count;
					allocation_ledger.fail_allocation_at = before_attempts + fail_at;
				}
			);
		}

		ok, records, error := Service.drain_completions(
			drain.fixture.host.service,
			drain.fixture.host.session,
			8
			,, allocator
		);
		if owner_snapshot {
			Service.with_lock(
				*allocation_ledger.gate,
				#code {
					allocation_ledger.fail_allocation_at = 0;
					assert(allocation_ledger.allocation_attempts - before_attempts == fail_at - xx ok);
					assert(allocation_ledger.live_bytes == before_bytes && allocation_ledger.sizes.count == before_count);
				}
			);

			assert(ok == !!probe.allocations);
		}

		if ok {
			assert(records.count == 2);
			assert(ifx owner_snapshot then fail_at == 2 && !!probe.allocations else probe.allocations == fail_at - 1);
			assert(records[0].registration.slot == drain.first.slot && records[1].registration.slot == drain.second.slot);
			free_records(records, allocator);
			break;
		}


		assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
		assert(!records.count && !probe.backing.live_bytes && !probe.backing.sizes.count);
		Service.with_lock(
			*drain.fixture.session.gate,
			#code {
				assert(drain.fixture.session.ledger.live[Service.Limit_Name.COMPLETION_RECORDS] == 2, "\e[91mA failed drain consumed reserved completions.\e[0m");
			}
		);

		for Service.Handle(.WAITER).[drain.first, drain.second] {
			_, observation := Service.poll(drain.fixture.host.service, it);
			assert(observation.query.kind == .AVAILABLE);
			Service.free_observation(*observation);
		}

		fail_at += 1;
		assert(fail_at < 100, "\e[91mOutput failure injection did not reach a successful drain.\e[0m");
	}

	close_output_probe(*probe);
	finish_drain(drain);
	print("X5 every drain allocation failure preserves readiness (owner snapshot = %) \e[92mPASS\e[0m\n", owner_snapshot);
}

test_drain_output_interleavings :: (direct := false) {
	for Output_Action.[.RELEASE_WAITER, .OTHER_DRAIN, .RELEASE_SESSION] {
		action := it;
		drain := prepared_drain(tprint("X3-X5-output-%", action));
		if action == .RELEASE_SESSION {
			_, shutdown := Service.request_shutdown(drain.fixture.host.service, drain.fixture.host.session);
			observation := await(drain.fixture, shutdown);
			Service.free_observation(*observation);
			release(drain.fixture, shutdown);
		}

		probe := Output_Probe.{direct = direct, job = .{drain = drain, action = action}};
		allocator := open_output_probe(*probe);
		ok, records, error := Service.drain_completions(
			drain.fixture.host.service,
			drain.fixture.host.session,
			8
			,, allocator
		);
		assert(probe.gate_progress && probe.job.ok);
		if action == {
			case .RELEASE_WAITER;
				assert(ok && records.count == 1 && records[0].registration.slot == drain.second.slot);
				assert(probe.job.replacement.slot == drain.first.slot && probe.job.replacement.generation != drain.first.generation);
				_, description := Service.read_result(drain.fixture.host.service, probe.job.replacement);
				assert(description.snapshot.source == "answer :: 42;");
				release(drain.fixture, probe.job.replacement);

			case .OTHER_DRAIN;
				assert(ok && !records.count && probe.job.records.count == 2);
				free_records(probe.job.records);

			case .RELEASE_SESSION;
				assert(!ok && !records.count && error.code == .INVALID_HANDLE);
		}

		free_records(records, allocator);
		close_output_probe(*probe);
		finish_drain(drain, first_released = action == .RELEASE_WAITER, session_released = action == .RELEASE_SESSION);
	}

	print("X3/X5 off-gate caller allocation/reuse/concurrent drain/session retirement (direct = %) \e[92mPASS\e[0m\n", direct);
}

test_observer_output_failures :: () {
	for bool.[false, true] {
		use_wait := it;
		drain := prepared_drain(tprint("X1-observer-failure-%", use_wait));
		probe: Output_Probe;
		allocator := open_output_probe(*probe);
		before_attempts: s64;
		Service.with_lock(
			*allocation_ledger.gate,
			#code {
				before_attempts = allocation_ledger.allocation_attempts;
				allocation_ledger.reject_allocations = true;
			}
		);

		fail_at: s64 = 1;
		while true {
			probe.fail_at = fail_at;
			probe.allocations = 0;

			ok: bool;
			observation: Service.Observation;
			error: Service.Operation_Error;
			if use_wait {
				waited: Service.Wait_Observation;
				ok, waited, error = Service.wait(
					drain.fixture.host.service,
					drain.first,
					.{clock_identity = drain.fixture.host.service.clock_identity, nanoseconds = FOREVER}
					,, allocator
				);
				observation = waited.observation;
			} else {
				ok, observation, error = Service.poll(drain.fixture.host.service, drain.first,, allocator);
			}

			if ok {
				assert(observation.query.kind == .AVAILABLE && probe.allocations == fail_at - 1);
				Service.free_observation(*observation,, allocator);
				break;
			}


			assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
			assert(!probe.backing.live_bytes && !probe.backing.sizes.count);
			Service.with_lock(
				*drain.fixture.session.gate,
				#code {
					assert(drain.fixture.session.ledger.live[Service.Limit_Name.COMPLETION_RECORDS] == 2);
				}
			);

			fail_at += 1;
			assert(fail_at < 100);
		}

		Service.with_lock(
			*allocation_ledger.gate,
			#code {
				allocation_ledger.reject_allocations = false;
				assert(allocation_ledger.allocation_attempts == before_attempts);
			}
		);

		close_output_probe(*probe);
		finish_drain(drain);
	}

	print("X1 waiter poll/wait caller allocation failures preserve terminal state without owner allocations \e[92mPASS\e[0m\n");
}

test_ticket_observation_without_owner_copy :: () {
	drain := prepared_output_read(.TERMINAL_TICKET);
	service := drain.fixture.host.service;
	before_attempts: s64;
	Service.with_lock(
		*allocation_ledger.gate,
		#code {
			before_attempts = allocation_ledger.allocation_attempts;
			allocation_ledger.reject_allocations = true;
		}
	);

	poll_ok, polled := Service.poll(service, drain.ticket);
	assert(poll_ok && polled.kind == .UPDATE && polled.update.kind == .PUBLISHED);
	waited := await(drain.fixture, drain.ticket);
	assert(waited.kind == .UPDATE && waited.update.kind == .PUBLISHED);
	observe_ok, observed := Service.observe_ticket(service, drain.ticket);
	assert(observe_ok && observed.terminal && observed.observation.update.kind == .PUBLISHED);
	assert(Service.bytes_equal(polled.operation_identity.([]u8), waited.operation_identity.([]u8)));
	assert(Service.bytes_equal(polled.operation_identity.([]u8), observed.observation.operation_identity.([]u8)));
	assert(Service.bytes_equal(polled.provider_frontier, observed.observation.provider_frontier));
	assert(polled.documents.count == 1 && observed.observation.documents.count == 1);
	assert(Service.bytes_equal(polled.documents[0], observed.observation.documents[0]));
	Service.free_observation(*polled);
	Service.free_observation(*waited);
	Service.free_observation(*observed.observation);
	Service.with_lock(
		*allocation_ledger.gate,
		#code {
			allocation_ledger.reject_allocations = false;
			assert(allocation_ledger.allocation_attempts == before_attempts);
		}
	);

	finish_drain(drain);
	print("X1 terminal ticket exports need no owner snapshot \e[92mPASS\e[0m\n");
}

test_observer_output_retirement :: (direct := false) {
	for bool.[false, true] {
		use_wait := it;
		drain := prepared_drain(tprint("X3-observer-retirement-%", use_wait));
		probe := Output_Probe.{direct = direct, job = .{drain = drain, action = .RELEASE_WAITER}};
		allocator := open_output_probe(*probe);
		ok: bool;
		observation: Service.Observation;
		error: Service.Operation_Error;
		if use_wait {
			waited: Service.Wait_Observation;
			ok, waited, error = Service.wait(
				drain.fixture.host.service,
				drain.first,
				.{clock_identity = drain.fixture.host.service.clock_identity, nanoseconds = FOREVER}
				,, allocator
			);
			observation = waited.observation;
		} else {
			ok, observation, error = Service.poll(drain.fixture.host.service, drain.first,, allocator);
		}

		assert(probe.gate_progress && probe.job.ok && !ok && error.code == .INVALID_HANDLE);
		Service.free_observation(*observation,, allocator);
		assert(probe.job.replacement.slot == drain.first.slot && probe.job.replacement.generation != drain.first.generation);
		release(drain.fixture, probe.job.replacement);
		close_output_probe(*probe);
		finish_drain(drain, first_released = true);
	}

	print("X3 poll/wait caller allocation permits retirement and reuse (direct = %) \e[92mPASS\e[0m\n", direct);
}

test_nested_waiter_output_retirement :: () {
	drain := prepared_drain("X3-nested-waiter-retirement");
	backing_memory: *void;
	Service.with_lock(
		*drain.fixture.session.gate,
		#code {
			registration := drain.fixture.session.registrations[drain.first.slot];
			assert(registration.terminal);
			backing_memory = registration.observation.operation_identity.data - size_of(Service.Owned_Allocation);
		}
	);

	inner := Output_Probe.{direct = true, job = .{drain = drain, action = .RELEASE_WAITER}};
	inner_allocator := open_output_probe(*inner);
	outer := Output_Probe.{
		direct = true,
		job = .{
			drain = drain,
			action = .POLL_WAITER,
			waiter_allocator = inner_allocator,
			waiter_backing_memory = backing_memory,
		},
	};

	outer_allocator := open_output_probe(*outer);
	ok, observation, error := Service.poll(drain.fixture.host.service, drain.first,, outer_allocator);
	assert(outer.gate_progress && outer.job.ok && !ok && error.code == .INVALID_HANDLE);
	assert(inner.gate_progress && inner.job.ok);
	assert(inner.job.replacement.slot == drain.first.slot && inner.job.replacement.generation != drain.first.generation);
	Service.with_lock(
		*allocation_ledger.gate,
		#code {
			assert(!table_contains(*allocation_ledger.sizes, backing_memory));
		}
	);

	Service.free_observation(*observation,, outer_allocator);
	close_output_probe(*outer);
	close_output_probe(*inner);
	release(drain.fixture, inner.job.replacement);
	finish_drain(drain, first_released = true);
	print("X3 overlapping waiter exports survive retirement and slot reuse \e[92mPASS\e[0m\n");
}

test_drain_output_negative_controls :: () {
	drain := prepared_drain("X5-failed-drain-control");
	drain.fixture.session.faults.consume_failed_drain = true;
	probe := Output_Probe.{fail_at = 1};
	allocator := open_output_probe(*probe);
	ok, records := Service.drain_completions(drain.fixture.host.service, drain.fixture.host.session, 8,, allocator);
	assert(!ok && !records.count);
	readiness_intact: bool;
	Service.with_lock(
		*drain.fixture.session.gate,
		#code {
			readiness_intact = drain.fixture.session.ledger.live[Service.Limit_Name.COMPLETION_RECORDS] == 2;
		}
	);

	assert(!readiness_intact, "\e[91mPremature drain-consumption control was not detected.\e[0m");
	close_output_probe(*probe);
	finish_drain(drain);

	drain = prepared_drain("X3-stale-drain-control");
	drain.fixture.session.faults.allow_stale_drain_output = true;
	probe = .{job = .{drain = drain, action = .RELEASE_WAITER}};
	allocator = open_output_probe(*probe);
	ok, records = Service.drain_completions(drain.fixture.host.service, drain.fixture.host.session, 8,, allocator);
	retired_delivered := false;
	for records {
		retired_delivered ||= it.registration.slot == drain.first.slot && it.registration.generation == drain.first.generation;
	}

	assert(ok && retired_delivered, "\e[91mStale-generation drain control was not detected.\e[0m");
	free_records(records, allocator);
	release(drain.fixture, probe.job.replacement);
	close_output_probe(*probe);
	finish_drain(drain, first_released = true);
	print("X3/X5 premature consumption and stale-output negative controls \e[92mPASS\e[0m\n");
}

Output_Read :: enum {
	PENDING_RESULT;
	CANCELLED_RESULT;
	TERMINAL_CANCELLATION;
	TERMINAL_TICKET;
	QUERY_CANCELLATION;
	UPDATE_CANCELLATION;
}

prepared_output_read :: (kind: Output_Read) -> Drain_Fixture {
	if kind == .UPDATE_CANCELLATION {
		fixture := open("X2-update-cancellation-output");
		previous := submit(fixture, "answer :: 42;");
		world := world_of(fixture, previous);
		release(fixture, previous);
		Service.arm_pause(fixture.session, .PUBLICATION);
		ticket := submit(fixture, "answer :: 84;");
		assert(Service.await_pause(fixture.session, .PUBLICATION));
		ok, first := Service.observe_ticket(fixture.host.service, ticket);
		assert(ok && !first.terminal);
		second_ok, second := Service.observe_ticket(fixture.host.service, ticket);
		assert(second_ok && !second.terminal);
		return .{
			fixture = fixture,
			ticket = ticket,
			world = world,
			first = first.waiter,
			second = second.waiter,
		};
	}


	drain := prepared_drain(tprint("X3-output-read-%", kind), held = kind != .TERMINAL_TICKET);
	if kind == .CANCELLED_RESULT || kind == .TERMINAL_CANCELLATION {
		ok, cancelled := Service.cancel_waiter(drain.fixture.host.service, drain.first);
		assert(ok && cancelled.observation.query.cancellation == .CALLER);
		Service.free_observation(*cancelled.observation);
	}

	return drain;
}

read_fixture_output :: (drain: Drain_Fixture, kind: Output_Read, allocator: Allocator) -> bool, Service.Observation, Service.Operation_Error {
	if (
		kind == .TERMINAL_CANCELLATION
		|| kind == .QUERY_CANCELLATION
		|| kind == .UPDATE_CANCELLATION
	) {
		ok, cancelled, error := Service.cancel_waiter(drain.fixture.host.service, drain.first,, allocator);
		if ok {
			assert(cancelled.already_terminal == (kind == .TERMINAL_CANCELLATION));
			if kind == .UPDATE_CANCELLATION {
				assert(cancelled.observation.kind == .UPDATE && cancelled.observation.update.kind == .CANCELLED);
				assert(cancelled.observation.update.cancellation == .CALLER);
			} else {
				assert(cancelled.observation.query.kind == .CANCELLED);
				assert(cancelled.observation.query.cancellation == .CALLER);
			}
		}

		return ok, cancelled.observation, error;
	}


	if kind == .TERMINAL_TICKET {
		ok, observed, error := Service.observe_ticket(drain.fixture.host.service, drain.ticket,, allocator);
		if ok {
			assert(observed.terminal && observed.observation.update.kind == .PUBLISHED);
			assert(observed.observation.documents.count == 1);
		}

		return ok, observed.observation, error;
	}


	ok, acquired, error := Service.acquire_result(drain.fixture.host.service, drain.first,, allocator);
	if ok {
		assert(!acquired.result.generation, "\e[91mAn observational acquisition created a payload handle.\e[0m");
		if kind == .PENDING_RESULT {
			assert(acquired.kind == .PENDING && acquired.observation.kind == .PENDING);
		} else {
			assert(acquired.kind == .TERMINAL && acquired.observation.query.kind == .CANCELLED);
			assert(acquired.observation.query.cancellation == .CALLER);
		}
	}

	return ok, acquired.observation, error;
}

test_acquisition_output_failures :: () {
	for Output_Read.[
		.PENDING_RESULT,
		.CANCELLED_RESULT,
		.TERMINAL_CANCELLATION,
		.TERMINAL_TICKET,
		.QUERY_CANCELLATION,
		.UPDATE_CANCELLATION,
	] {
		kind := it;
		drain := prepared_output_read(kind);
		live_handles := drain.fixture.session.ledger.live[Service.Limit_Name.LIVE_HANDLES];
		completions := drain.fixture.session.ledger.live[Service.Limit_Name.COMPLETION_RECORDS];
		probe: Output_Probe;
		allocator := open_output_probe(*probe);
		fail_at: s64 = 1;
		while true {
			probe.fail_at = fail_at;
			probe.allocations = 0;
			ok, observation, error := read_fixture_output(drain, kind, allocator);
			assert(drain.fixture.session.ledger.live[Service.Limit_Name.LIVE_HANDLES] == live_handles);
			assert(drain.fixture.session.ledger.live[Service.Limit_Name.COMPLETION_RECORDS] == completions);
			if ok {
				assert(fail_at > 1 && probe.allocations == fail_at - 1);
				Service.free_observation(*observation,, allocator);
				break;
			}


			assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
			assert(!probe.backing.live_bytes && !probe.backing.sizes.count);
			if kind == .QUERY_CANCELLATION || kind == .UPDATE_CANCELLATION {
				_, pending := Service.poll(drain.fixture.host.service, drain.first);
				assert(pending.kind == .PENDING, "\e[91mFailed output allocation committed cancellation.\e[0m");
				Service.free_observation(*pending);
			}

			fail_at += 1;
			assert(fail_at < 100);
		}


		close_output_probe(*probe);
		finish_drain(drain, held = kind != .TERMINAL_TICKET);
	}

	print("X1/X5 acquisition/ticket/cancellation allocation failures preserve state \e[92mPASS\e[0m\n");
}

test_acquisition_output_retirement :: (direct := false) {
	for Output_Read.[
		.PENDING_RESULT,
		.CANCELLED_RESULT,
		.TERMINAL_CANCELLATION,
		.TERMINAL_TICKET,
		.QUERY_CANCELLATION,
		.UPDATE_CANCELLATION,
	] {
		kind := it;
		drain := prepared_output_read(kind);
		probe := Output_Probe.{
			direct = direct,
			job = .{
				drain = drain,
				action = ifx kind == .TERMINAL_TICKET
					then .RELEASE_TICKET
					else .RELEASE_WAITER,
			},
		};

		allocator := open_output_probe(*probe);
		ok, observation, error := read_fixture_output(drain, kind, allocator);
		assert(probe.gate_progress && probe.job.ok && !ok && error.code == .INVALID_HANDLE);
		if kind == .TERMINAL_TICKET {
			assert(probe.job.replacement.slot == drain.ticket.slot && probe.job.replacement.generation != drain.ticket.generation);
		} else {
			assert(probe.job.replacement.slot == drain.first.slot && probe.job.replacement.generation != drain.first.generation);
		}

		Service.free_observation(*observation,, allocator);
		release(drain.fixture, probe.job.replacement);
		close_output_probe(*probe);
		finish_drain(
			drain,
			first_released = kind != .TERMINAL_TICKET,
			ticket_released = kind == .TERMINAL_TICKET,
			held = kind != .TERMINAL_TICKET
		);
	}

	print("X3 acquisition/ticket/cancellation output retirement and reuse (direct = %) \e[92mPASS\e[0m\n", direct);
}

test_cancellation_output_winners :: (direct := false) {
	for Output_Read.[.QUERY_CANCELLATION, .UPDATE_CANCELLATION] {
		kind := it;
		for Output_Action.[.COMPLETE_WORK, .CANCEL_WAITER, .REQUEST_SHUTDOWN] {
			action := it;
			drain := prepared_output_read(kind);
			probe := Output_Probe.{
				direct = direct,
				job = .{drain = drain, action = action},
			};

			allocator := open_output_probe(*probe);
			ok, cancelled := Service.cancel_waiter(drain.fixture.host.service, drain.first,, allocator);
			assert(probe.gate_progress && probe.job.ok && ok && cancelled.already_terminal);
			observation := cancelled.observation;
			if action == .COMPLETE_WORK {
				if kind == .QUERY_CANCELLATION {
					assert(observation.query.kind == .AVAILABLE);
				} else {
					assert(observation.update.kind == .PUBLISHED);
				}
			} else {
				cause := ifx kind == .QUERY_CANCELLATION
					then observation.query.cancellation
					else observation.update.cancellation;
				assert(cause == (ifx action == .CANCEL_WAITER then .CALLER else .SHUTDOWN));
			}

			Service.free_observation(*cancelled.observation,, allocator);
			close_output_probe(*probe);
			if action != .REQUEST_SHUTDOWN {
				if action != .COMPLETE_WORK {
					Service.resume_pause(drain.fixture.session, .PUBLICATION);
				}

				observation = await(drain.fixture, drain.second);
				if kind == .QUERY_CANCELLATION {
					assert(observation.query.kind == .AVAILABLE);
				} else {
					assert(observation.update.kind == .PUBLISHED);
				}

				Service.free_observation(*observation);
			}

			_, records := Service.drain_completions(drain.fixture.host.service, drain.fixture.host.session, 8);
			assert(records.count == 2, "\e[91mCancellation staging duplicated or lost a terminal completion.\e[0m");
			assert(records[0].registration.slot != records[1].registration.slot);
			free_records(records);
			finish_drain(drain, held = action == .REQUEST_SHUTDOWN);
		}
	}

	print("X2 cancellation output completion/cancel/shutdown winners (direct = %) \e[92mPASS\e[0m\n", direct);
}

test_cancellation_output_negative_control :: () {
	for Output_Read.[.QUERY_CANCELLATION, .UPDATE_CANCELLATION] {
		drain := prepared_output_read(it);
		drain.fixture.session.faults.cancel_before_output = true;
		probe := Output_Probe.{fail_at = 1};
		allocator := open_output_probe(*probe);
		ok, cancelled, error := Service.cancel_waiter(drain.fixture.host.service, drain.first,, allocator);
		assert(!ok && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
		Service.free_observation(*cancelled.observation,, allocator);
		_, observation := Service.poll(drain.fixture.host.service, drain.first);
		assert(observation.kind != .PENDING, "\e[91mPremature cancellation negative control was not detected.\e[0m");
		Service.free_observation(*observation);
		close_output_probe(*probe);
		finish_drain(drain, held = true);
	}

	print("X5 cancellation-before-copy negative control \e[92mPASS\e[0m\n");
}

test_cancellation_retry_output_failures :: (direct := false) {
	for Output_Read.[.QUERY_CANCELLATION, .UPDATE_CANCELLATION] {
		kind := it;
		fail_at: s64 = 1;
		while true {
			drain := prepared_output_read(kind);
			probe := Output_Probe.{
				fail_at = fail_at,
				direct = direct,
				job = .{drain = drain, action = .COMPLETE_WORK},
			};

			allocator := open_output_probe(*probe);
			ok, cancelled, error := Service.cancel_waiter(drain.fixture.host.service, drain.first,, allocator);
			assert(probe.gate_progress && probe.job.ok);
			if ok {
				assert(cancelled.already_terminal && probe.allocations == fail_at - 1);
				if kind == .QUERY_CANCELLATION {
					assert(cancelled.observation.query.kind == .AVAILABLE);
				} else {
					assert(cancelled.observation.update.kind == .PUBLISHED);
				}
			} else {
				assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
			}

			Service.free_observation(*cancelled.observation,, allocator);
			close_output_probe(*probe);
			_, observation := Service.poll(drain.fixture.host.service, drain.first);
			if kind == .QUERY_CANCELLATION {
				assert(observation.query.kind == .AVAILABLE);
			} else {
				assert(observation.update.kind == .PUBLISHED);
			}

			Service.free_observation(*observation);
			_, records := Service.drain_completions(drain.fixture.host.service, drain.fixture.host.session, 8);
			assert(records.count == 2);
			free_records(records);
			finish_drain(drain);
			if ok {
				break;
			}


			fail_at += 1;
			assert(fail_at < 100);
		}
	}

	print("X2/X5 cancellation completion-winner retry allocation failures (direct = %) \e[92mPASS\e[0m\n", direct);
}

prepared_description :: () -> Drain_Fixture {
	drain := prepared_drain("X5-description-output");
	write_entire_file(tprint("%/a.jai", drain.fixture.host.root), "disk :: 7;");
	write_entire_file(tprint("%/b.jai", drain.fixture.host.root), "other :: 8;");
	batch := Service.begin_batch(drain.fixture.host);
	assert(Service.observe_disk(*batch, "a.jai"));
	assert(Service.observe_disk(*batch, "b.jai"));
	ok, accepted := Service.submit_batch(*batch);
	assert(ok);
	observation := await(drain.fixture, accepted.ticket);
	assert(observation.update.kind == .PUBLISHED);
	Service.free_observation(*observation);
	release(drain.fixture, accepted.ticket);
	return drain;
}

assert_description_bytes :: (copy: []u8, expected: []u8) {
	assert(Service.bytes_equal(copy, expected));
	assert(!copy.count || copy.data != expected.data, "\e[91mDescription exports alias another owner's bytes.\e[0m");
}

assert_description_copy :: (copy: Service.Session_Description, expected: Service.Session_Description) {
	assert_description_bytes(copy.session_identity.([]u8), expected.session_identity.([]u8));
	assert_description_bytes(copy.workspace, expected.workspace);
	assert_description_bytes(copy.provider_namespace, expected.provider_namespace);
	assert_description_bytes(copy.accepted_frontier, expected.accepted_frontier);
	assert_description_bytes(copy.clock_identity, expected.clock_identity);
	assert(copy.lifecycle == expected.lifecycle && copy.store_mode == expected.store_mode);
	for expected.effective_limits.values {
		assert(copy.effective_limits.values[it_index] == it);
	}

	assert(copy.tracked_document_states.count == expected.tracked_document_states.count);
	assert(!copy.tracked_document_states.count || copy.tracked_document_states.data != expected.tracked_document_states.data);
	for expected.tracked_document_states {
		actual := copy.tracked_document_states[it_index];
		assert_description_bytes(actual.document, it.document);
		assert_description_bytes(actual.provider_revision, it.provider_revision);
		assert_description_bytes(actual.binding.document, it.binding.document);
		assert_description_bytes(actual.binding.absolute_path.code_units, it.binding.absolute_path.code_units);
		assert_description_bytes(actual.disk_source_revision, it.disk_source_revision);
		assert_description_bytes(actual.disk_context, it.disk_context);
		assert_description_bytes(actual.overlay_installation_revision, it.overlay_installation_revision);
		assert_description_bytes(actual.overlay_source_revision, it.overlay_source_revision);
		assert_description_bytes(actual.overlay_context, it.overlay_context);
		assert(actual.binding.absolute_path.encoding == it.binding.absolute_path.encoding);
		assert(actual.binding.provider_policy_version == it.binding.provider_policy_version);
		assert(actual.disk_kind == it.disk_kind && actual.has_overlay == it.has_overlay);
		assert(actual.overlay_origin == it.overlay_origin && actual.selection == it.selection);
	}
}

test_description_output_failures :: () {
	drain := prepared_description();
	_, expected := Service.describe_session(drain.fixture.host.service, drain.fixture.host.session);
	assert(expected.tracked_document_states.count == 2);
	for expected.tracked_document_states {
		assert(it.disk_kind == .PRESENT && it.disk_source_revision.count && it.disk_context.count);
		if Service.bytes_equal(it.document, Service.harness_document(drain.fixture.host, "a.jai")) {
			assert(it.has_overlay && it.overlay_installation_revision.count && it.overlay_source_revision.count && it.overlay_context.count);
		} else {
			assert(!it.has_overlay && !it.overlay_source_revision.count);
		}
	}

	probe: Output_Probe;
	allocator := open_output_probe(*probe);
	owner_fail_at: s64 = 1;
	while true {
		before_attempts: s64;
		before_bytes: s64;
		before_count: s64;
		Service.with_lock(
			*allocation_ledger.gate,
			#code {
				before_attempts = allocation_ledger.allocation_attempts;
				before_bytes = allocation_ledger.live_bytes;
				before_count = allocation_ledger.sizes.count;
				allocation_ledger.fail_allocation_at = before_attempts + owner_fail_at;
			}
		);

		ok, description, error := Service.describe_session(drain.fixture.host.service, drain.fixture.host.session,, allocator);
		Service.with_lock(
			*allocation_ledger.gate,
			#code {
				allocation_ledger.fail_allocation_at = 0;
				assert(allocation_ledger.allocation_attempts - before_attempts == owner_fail_at - xx ok);
				assert(allocation_ledger.live_bytes == before_bytes && allocation_ledger.sizes.count == before_count);
			}
		);

		if ok {
			assert(owner_fail_at == 2 && !!probe.allocations);
			assert_description_copy(description, expected);
			Service.free_description(*description,, allocator);
			break;
		}


		assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
		assert(!description.session_identity.count && !description.tracked_document_states.count);
		assert(!probe.allocations && !probe.backing.live_bytes && !probe.backing.sizes.count);
		owner_fail_at += 1;
		assert(owner_fail_at < 100);
	}

	fail_at: s64 = 1;
	while true {
		probe.fail_at = fail_at;
		probe.allocations = 0;
		ok, description, error := Service.describe_session(drain.fixture.host.service, drain.fixture.host.session,, allocator);
		if ok {
			assert(probe.allocations == fail_at - 1 && fail_at > 15);
			assert_description_copy(description, expected);
			description.workspace[0] ^= 0x7F;
			description.tracked_document_states[0].binding.absolute_path.code_units[0] ^= 0x7F;
			Service.free_description(*description,, allocator);
			break;
		}


		assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
		assert(!description.tracked_document_states.count && !description.accepted_frontier.count);
		Service.free_description(*description,, allocator);
		assert(!probe.backing.live_bytes && !probe.backing.sizes.count);
		fail_at += 1;
		assert(fail_at < 100);
	}

	_, current := Service.describe_session(drain.fixture.host.service, drain.fixture.host.session);
	assert_description_copy(current, expected);
	Service.free_description(*current);
	Service.free_description(*expected);
	close_output_probe(*probe);
	finish_drain(drain);
	print("X5 every owner and caller description allocation failure and deep-copy isolation \e[92mPASS\e[0m\n");
}

test_description_output_interleavings :: (direct := false) {
	for Output_Action.[.REPLACE_SOURCE, .REQUEST_SHUTDOWN, .RELEASE_SESSION] {
		action := it;
		drain := prepared_description();
		if action == .RELEASE_SESSION {
			_, shutdown := Service.request_shutdown(drain.fixture.host.service, drain.fixture.host.session);
			observation := await(drain.fixture, shutdown);
			Service.free_observation(*observation);
			release(drain.fixture, shutdown);
		}

		_, expected := Service.describe_session(drain.fixture.host.service, drain.fixture.host.session);
		probe := Output_Probe.{
			direct = direct,
			job = .{drain = drain, action = action},
		};

		allocator := open_output_probe(*probe);
		ok, description, error := Service.describe_session(drain.fixture.host.service, drain.fixture.host.session,, allocator);
		assert(probe.gate_progress && probe.job.ok);
		if action == .RELEASE_SESSION {
			assert(!ok && error.code == .INVALID_HANDLE);
		} else {
			assert(ok);
			assert_description_copy(description, expected);
			_, current := Service.describe_session(drain.fixture.host.service, drain.fixture.host.session);
			if action == .REPLACE_SOURCE {
				assert(!Service.bytes_equal(current.accepted_frontier, description.accepted_frontier));
			} else {
				assert(current.lifecycle != .OPEN && description.lifecycle == .OPEN);
			}

			Service.free_description(*current);
		}

		Service.free_description(*description,, allocator);
		Service.free_description(*expected);
		close_output_probe(*probe);
		finish_drain(drain, session_released = action == .RELEASE_SESSION);
	}

	print("X3/X5 description snapshot/frontier/shutdown/retirement (direct = %) \e[92mPASS\e[0m\n", direct);
}

Description_Delegate_Probe :: struct {
	delegate: Allocator;
	caller: Allocator;
	job: Output_Interleaving;
	direct: bool;
	on_free: bool;
	reject_owner: bool;
	armed: bool;
	exporting: bool;
	fired: bool;
}

description_delegate_probe :: (mode: Allocator_Mode, size: s64, old_size: s64, old_memory: *void, data: *void) -> *void {
	probe := data.(*Description_Delegate_Probe);
	if compare_and_swap(*probe.armed, true, true) {
		target := ifx probe.on_free
			then mode == .FREE && old_memory && compare_and_swap(*probe.exporting, true, true)
			else mode == .ALLOCATE;

		if target && compare_and_swap(*probe.fired, false, true) {
			push_allocator(context.default_allocator);
			thread := Thread.{data = *probe.job};
			if probe.direct {
				output_interleaving_job(*thread);
			} else {
				assert(thread_init(*thread, output_interleaving_job));
				thread_start(*thread);
				assert(thread_is_done(*thread, 10_000), "Snapshot owner callback held the session gate.");
				thread_deinit(*thread);
			}

			if probe.reject_owner {
				assert(mode == .ALLOCATE);
				return null;
			}
		}
	}


	return probe.delegate.proc(mode, size, old_size, old_memory, probe.delegate.data);
}

description_caller_probe :: (mode: Allocator_Mode, size: s64, old_size: s64, old_memory: *void, data: *void) -> *void {
	probe := data.(*Description_Delegate_Probe);
	if mode == .ALLOCATE {
		compare_and_swap(*probe.exporting, false, true);
	}

	return probe.caller.proc(mode, size, old_size, old_memory, probe.caller.data);
}

test_description_owner_interleavings :: (negative_control := false, reject := false) {
	for bool.[false, true] {
		on_free := it;
		for Output_Action.[.REPLACE_SOURCE, .RELEASE_SESSION, .REQUEST_SHUTDOWN, .OTHER_DRAIN, .RELEASE_WAITER] {
			action := it;
			retired := action == .RELEASE_SESSION;
			reused := action == .RELEASE_WAITER;
			if negative_control && (!on_free || !retired) {
				continue;
			}


			for bool.[false, true] {
				direct := it;
				saved_allocator := Service.service_test_allocator;
				probe := Description_Delegate_Probe.{
					delegate = saved_allocator,
					direct = direct,
					on_free = on_free,
					reject_owner = reject && !on_free,
				};
				Service.service_test_allocator = .{proc = description_delegate_probe, data = *probe};
				drain := prepared_description();
				Service.service_test_allocator = saved_allocator;
				fixture := drain.fixture;
				service := fixture.host.service;
				handle := fixture.host.session;
				if retired {
					_, shutdown := Service.request_shutdown(service, handle);
					observation := await(fixture, shutdown);
					Service.free_observation(*observation);
					release(fixture, shutdown);
				}

				described, before := Service.describe_session(service, handle);
				assert(described);
				caller_probe := Output_Probe.{fail_at = ifx reject && on_free then 3};
				probe.caller = open_output_probe(*caller_probe);
				probe.job = .{drain = drain, action = action, await_shutdown = true};
				fixture.session.faults.allow_retired_description = negative_control;
				assert(compare_and_swap(*probe.armed, false, true));
				caller := Allocator.{proc = description_caller_probe, data = *probe};
				ok, description, error := Service.describe_session(service, handle,, caller);
				assert(compare_and_swap(*probe.armed, true, false));
				assert(probe.fired && probe.job.ok && ok == ((!retired && !reject) || negative_control));
				assert(probe.exporting == (on_free || (!retired && !reject)));
				if reject {
					assert(!description.session_identity.count && !description.tracked_document_states.count);
					assert(caller_probe.allocations == (ifx on_free then 3 else 0));
				}

				if negative_control {
					assert(!Service.session_of(service, handle));
					assert_description_copy(description, before);
				} else if retired {
					assert(error.code == .INVALID_HANDLE && !description.session_identity.count);
				} else {
					current_ok, current := Service.describe_session(service, handle);
					assert(current_ok);
					same_frontier := Service.bytes_equal(current.accepted_frontier, before.accepted_frontier);
					assert(same_frontier == (action != .REPLACE_SOURCE));
					assert(current.lifecycle == (ifx action == .REQUEST_SHUTDOWN then .STOPPED else .OPEN));
					if reject {
						assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
					} else {
						assert_description_copy(description, ifx on_free then before else current);
					}

					Service.free_description(*current);
				}

				if action == .OTHER_DRAIN || reused {
					drained, remaining := Service.drain_completions(service, handle, 8);
					assert(drained);
					if reused {
						assert(probe.job.replacement.slot == drain.first.slot && probe.job.replacement.generation != drain.first.generation);
						assert(remaining.count == 1 && remaining[0].registration.slot == drain.second.slot);
						assert(remaining[0].registration.generation == drain.second.generation);
						release(fixture, probe.job.replacement);
					} else {
						assert(!remaining.count && probe.job.records.count == 2);
						assert(probe.job.records[0].registration.slot == drain.first.slot);
						assert(probe.job.records[1].registration.slot == drain.second.slot);
						free_records(probe.job.records);
					}

					free_records(remaining);
				}

				Service.free_description(*description,, caller);
				Service.free_description(*before);
				close_output_probe(*caller_probe);
				finish_drain(drain, first_released = reused, session_released = retired);
			}
		}
	}

	print("X3/X5 description owner allocation/free reentry (control = %, reject = %) \e[92mPASS\e[0m\n", negative_control, reject);
}

test_drain_owner_interleavings :: (negative_control := false, reject := false) {
	for bool.[false, true] {
		on_free := it;
		for Output_Action.[.OTHER_DRAIN, .RELEASE_SESSION, .RELEASE_WAITER] {
			action := it;
			retired := action == .RELEASE_SESSION;
			reused := action == .RELEASE_WAITER;
			if negative_control && (!on_free || retired) {
				continue;
			}


			for bool.[false, true] {
				direct := it;
				saved_allocator := Service.service_test_allocator;
				probe := Description_Delegate_Probe.{
					delegate = saved_allocator,
					direct = direct,
					on_free = on_free,
					reject_owner = reject && !on_free,
				};
				Service.service_test_allocator = .{proc = description_delegate_probe, data = *probe};
				drain := prepared_drain("X3-X5-drain-owner");
				Service.service_test_allocator = saved_allocator;
				fixture := drain.fixture;
				service := fixture.host.service;
				handle := fixture.host.session;
				if retired {
					_, shutdown := Service.request_shutdown(service, handle);
					observation := await(fixture, shutdown);
					Service.free_observation(*observation);
					release(fixture, shutdown);
				}

				caller_probe := Output_Probe.{fail_at = ifx reject && on_free then 1};
				probe.caller = open_output_probe(*caller_probe);
				probe.job = .{drain = drain, action = action};
				fixture.session.faults.allow_stale_drain_output = negative_control;
				assert(compare_and_swap(*probe.armed, false, true));
				caller := Allocator.{proc = description_caller_probe, data = *probe};
				ok, records, error := Service.drain_completions(service, handle, 8,, caller);
				assert(compare_and_swap(*probe.armed, true, false));
				assert(probe.fired && probe.job.ok && probe.exporting == (on_free || reused && !reject));
				if retired {
					assert(!ok && !records.count && error.code == .INVALID_HANDLE);
				} else {
					assert(ok == !reject);
					if reject {
						assert(!records.count && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
					}

					if reused {
						assert(probe.job.replacement.slot == drain.first.slot && probe.job.replacement.generation != drain.first.generation);
						assert(records.count == (ifx reject then 0 else ifx negative_control then 2 else 1));
					} else {
						assert(probe.job.records.count == 2);
						assert(probe.job.records[0].registration.slot == drain.first.slot);
						assert(probe.job.records[1].registration.slot == drain.second.slot);
						assert(records.count == (ifx negative_control then 2 else 0));
					}

					again_ok, again := Service.drain_completions(service, handle, 8);
					assert(again_ok && again.count == (ifx reused && reject then 1 else 0));
					for records {
						if it.registration.slot == drain.first.slot {
							assert(negative_control && it.registration.generation == drain.first.generation);
						} else {
							assert(it.registration.slot == drain.second.slot && it.registration.generation == drain.second.generation);
						}
					}

					if again.count {
						assert(again[0].registration.slot == drain.second.slot && again[0].registration.generation == drain.second.generation);
					}

					free_records(again);
					free_records(probe.job.records);
				}

				free_records(records, caller);
				close_output_probe(*caller_probe);
				if reused {
					release(fixture, probe.job.replacement);
				}

				finish_drain(drain, first_released = reused, session_released = retired);
			}
		}
	}

	print("X3/X5 drain owner allocation/free callback interleavings (control = %, reject = %) \e[92mPASS\e[0m\n", negative_control, reject);
}

test_description_retirement_negative_control :: () {
	drain := prepared_description();
	_, shutdown := Service.request_shutdown(drain.fixture.host.service, drain.fixture.host.session);
	observation := await(drain.fixture, shutdown);
	Service.free_observation(*observation);
	release(drain.fixture, shutdown);
	drain.fixture.session.faults.allow_retired_description = true;
	probe := Output_Probe.{
		direct = true,
		job = .{drain = drain, action = .RELEASE_SESSION},
	};

	allocator := open_output_probe(*probe);
	ok, description := Service.describe_session(drain.fixture.host.service, drain.fixture.host.session,, allocator);
	assert(probe.gate_progress && probe.job.ok && ok, "\e[91mRetired-description negative control was not detected.\e[0m");
	assert(!Service.session_of(drain.fixture.host.service, drain.fixture.host.session));
	Service.free_description(*description,, allocator);
	close_output_probe(*probe);
	finish_drain(drain, session_released = true);
	print("X3 retired-description revalidation negative control \e[92mPASS\e[0m\n");
}

open_output_options :: () -> Service.Session_Options {
	return .{
		version = Service.INTERFACE_VERSION,
		workspace = xx "open-output-workspace",
		provider_namespace = xx "open-output-provider",
		host_authority = xx "open-output-host",
		provider_capabilities = .{
			adapter_schema = Service.SOURCE_PROVIDER_SCHEMA,
			authority_identity = xx "open-output-host",
			document_policy_version = 1,
			path_platform = .WINDOWS_UTF16LE,
			consistency_capabilities = .IMMUTABLE_CAPTURE,
		},
		supported_tuples = .[Service.IMPLEMENTED_SCHEMA_TUPLE],
	};
}

close_output_session :: (service: *Service.Service, handle: Service.Handle(.SESSION)) {
	ok, shutdown := Service.request_shutdown(service, handle);
	assert(ok);
	waited_ok, waited := Service.wait(
		service,
		shutdown,
		.{
			clock_identity = service.clock_identity,
			nanoseconds = FOREVER,
		}
	);

	assert(waited_ok && !waited.timed_out && waited.observation.kind == .SHUTDOWN);
	Service.free_observation(*waited.observation);
	assert(Service.release(service, shutdown));
	assert(Service.release(service, handle));
}

directory_service_owned :: (service: *Service.Service) -> bool {
	service_owned: bool;
	Service.with_lock(
		*allocation_ledger.gate,
		#code {
			service_owned = table_contains(*allocation_ledger.sizes, service.sessions.data);
		}
	);

	return service_owned;
}

Directory_Retirement :: struct {
	service: *Service.Service;
	memory: *void;
	retired: Service.Handle(.SESSION);
	direct: bool;
	suppress_callback: bool;
	gate_progress: bool;
	reopened: Service.Handle(.SESSION);
}

directory_retirement_job :: (thread: *Thread) -> s64 {
	retirement := thread.data.(*Directory_Retirement);
	assert(!retirement.service.sessions.count && !retirement.service.sessions.data);
	valid, _, error := Service.describe_session(retirement.service, retirement.retired);
	assert(!valid && error.code == .INVALID_HANDLE);
	ok, opened := Service.open_session(retirement.service, open_output_options());
	assert(ok && retirement.service.sessions.data != retirement.memory);
	assert(opened.session.owner_token != retirement.retired.owner_token);
	Service.free_description(*opened.description);
	retirement.reopened = opened.session;
	return 0;
}

test_directory_backing :: () {
	for bool.[false, true] {
		first_retires_early := it;
		fixture := open("X3-directory-backing");
		service := fixture.host.service;
		assert(directory_service_owned(service), "\e[91mThe shared directory backing belongs to a session heap.\e[0m");
		capacity := service.sessions.allocated;
		extra: [..]Service.Handle(.SESSION);
		ok, survivor := Service.open_session(service, open_output_options());
		assert(ok);
		Service.free_description(*survivor.description);
		if first_retires_early {
			close_output_session(service, fixture.host.session);
		}

		for 0..capacity {
			admitted, opened := Service.open_session(service, open_output_options());
			assert(admitted && opened.session.owner_token != fixture.host.session.owner_token);
			Service.free_description(*opened.description);
			array_add(*extra, opened.session);
		}

		assert(service.sessions.allocated > capacity && directory_service_owned(service));
		for extra {
			described, description := Service.describe_session(service, it);
			assert(described && description.lifecycle == .OPEN);
			Service.free_description(*description);
			close_output_session(service, it);
		}

		array_free(extra);
		survived, description := Service.describe_session(service, survivor.session);
		assert(survived && description.lifecycle == .OPEN);
		Service.free_description(*description);
		close_output_session(service, survivor.session);
		if !first_retires_early {
			close_output_session(service, fixture.host.session);
		}

		assert(!service.sessions.count && !service.sessions.data && !service.sessions.allocated && !service.sessions.allocator.proc);
		assert(!service.owned_allocations && !service.owned_bytes);
		assert_no_owned_allocations();
		retired_ok, retired, error := Service.describe_session(service, fixture.host.session);
		assert(!retired_ok && error.code == .INVALID_HANDLE);
		Service.free_description(*retired);
		for 0..2 {
			reopened_ok, reopened := Service.open_session(service, open_output_options());
			assert(reopened_ok && reopened.session.owner_token != fixture.host.session.owner_token);
			assert(directory_service_owned(service));
			Service.free_description(*reopened.description);
			close_output_session(service, reopened.session);
			assert(!service.sessions.data && !service.owned_allocations && !service.owned_bytes);
			assert_no_owned_allocations();
		}

		service.session_owned_directory = true;
		control_ok, control := Service.open_session(service, open_output_options());
		assert(control_ok && !directory_service_owned(service), "\e[91mSession-owned directory negative control was not detected.\e[0m");
		Service.free_description(*control.description);
		close_output_session(service, control.session);
		assert(!service.sessions.data && !service.owned_allocations && !service.owned_bytes);
		assert_no_owned_allocations();
	}

	print("X3 shared directory growth/retirement/reopen and owner negative control \e[92mPASS\e[0m\n");
}

Retirement_Target :: enum {
	DIRECTORY;
	SESSION;
	HEAP_SWEEP;
}

test_directory_retirement_reentry :: (direct := false, negative_control := false, target := Retirement_Target.DIRECTORY) {
	fixture := open("X3-directory-retirement-reentry");
	service := fixture.host.service;
	handle := fixture.host.session;
	if negative_control && target == .DIRECTORY {
		close_output_session(service, handle);
		service.session_owned_directory = true;
		ok, opened := Service.open_session(service, open_output_options());
		assert(ok);
		handle = opened.session;
		Service.free_description(*opened.description);
	}

	memory: *void = service.sessions.data.(*void);
	if target == {
		case .SESSION;
			memory = fixture.session.(*void);
		case .HEAP_SWEEP;
			push_allocator(Service.owner_allocator(fixture.session));
			payload := New(u64);
			memory = (payload.(*u8) - size_of(Service.Owned_Allocation)).(*void);
	}

	retirement := Directory_Retirement.{
		service = service,
		memory = memory,
		retired = handle,
		direct = direct,
		suppress_callback = negative_control && target != .DIRECTORY,
	};

	Service.with_lock(
		*allocation_ledger.gate,
		#code {
			allocation_ledger.directory_retirement = *retirement;
		}
	);

	close_output_session(service, handle);
	if negative_control {
		detected: bool;
		Service.with_lock(
			*allocation_ledger.gate,
			#code {
				detected = allocation_ledger.directory_retirement == *retirement;
				allocation_ledger.directory_retirement = null;
				assert(!table_contains(*allocation_ledger.sizes, memory));
			}
		);

		assert(detected == (target == .DIRECTORY) && !retirement.gate_progress && !retirement.reopened.generation);
		assert(!service.sessions.data && !service.owned_allocations && !service.owned_bytes);
		assert_no_owned_allocations();
		print("X3 retirement free negative control (direct = %, target = %) \e[92mPASS\e[0m\n", direct, target);
		return;
	}


	assert(retirement.gate_progress && retirement.reopened.generation);
	assert(service.sessions.count == 1 && directory_service_owned(service));
	described, description := Service.describe_session(service, retirement.reopened);
	assert(described && description.lifecycle == .OPEN);
	Service.free_description(*description);
	close_output_session(service, retirement.reopened);
	assert(!service.sessions.data && !service.owned_allocations && !service.owned_bytes);
	assert_no_owned_allocations();
	print("X3 retirement permits reopen before free (direct = %, target = %) \e[92mPASS\e[0m\n", direct, target);
}

Directory_Allocation :: struct {
	delegate: Allocator;
	fail_next: bool;
	attempts: s64;
	failures: s64;
	service: *Service.Service;
	armed: bool;
	direct: bool;
	gate_progress: bool;
	expected_count: s64;
	retire: []Service.Handle(.SESSION);
	open_count: s64;
	opened: [..]Service.Handle(.SESSION);
	deny_after_callback: bool;
	allocation_size: s64;
	allocation_ordinal: s64;
}

directory_allocate :: (mode: Allocator_Mode, size: s64, old_size: s64, old_memory: *void, data: *void) -> *void {
	probe := data.(*Directory_Allocation);
	if mode == .ALLOCATE {
		probe.attempts += 1;
		if probe.fail_next {
			probe.fail_next = false;
			probe.failures += 1;
			return null;
		}


		if (probe.armed
			&& (!probe.allocation_size || size == probe.allocation_size)
			&& (!probe.allocation_ordinal || probe.attempts == probe.allocation_ordinal)
		) {
			probe.armed = false;
			push_allocator(context.default_allocator);

			thread := Thread.{data = probe};
			if probe.direct {
				directory_allocation_job(*thread);
				probe.gate_progress = true;
			} else {
				assert(thread_init(*thread, directory_allocation_job));
				thread_start(*thread);
				probe.gate_progress = thread_is_done(*thread, 10_000);
				assert(probe.gate_progress, "\e[91mDirectory backing allocation held its gate.\e[0m");
				thread_deinit(*thread);
			}

			if probe.deny_after_callback {
				probe.failures += 1;
				return null;
			}
		}
	}


	return probe.delegate.proc(mode, size, old_size, old_memory, probe.delegate.data);
}

directory_allocation_job :: (thread: *Thread) -> s64 {
	probe := thread.data.(*Directory_Allocation);
	Service.with_lock(
		*probe.service.directory,
		#code {
			assert(probe.service.sessions.count == probe.expected_count, "\e[91mThe allocating session was published before admission.\e[0m");
		}
	);

	for probe.retire {
		close_output_session(probe.service, it);
	}

	if probe.retire.count {
		assert(!probe.service.sessions.data && !probe.service.sessions.count);
	}

	while probe.opened.count < probe.open_count {
		ok, opened := Service.open_session(probe.service, open_output_options());
		assert(ok);
		Service.free_description(*opened.description);
		array_add(*probe.opened, opened.session);
	}

	return 0;
}

test_session_record_allocation_interleavings :: (worker_scratch := false, private_allocation_at: s64 = 0) {
	for bool.[false, true] {
		direct := it;
		for bool.[false, true] {
			denied := it;
			fixture := open("X3-session-record-allocation");
			service := fixture.host.service;
			old_handle := fixture.host.session;
			first_token := service.incarnation.session_counter.next;
			retiring := Service.Handle(.SESSION).[old_handle];
			probe := Directory_Allocation.{
				delegate = service.allocator,
				service = service,
				armed = true,
				direct = direct,
				expected_count = 1,
				retire = retiring,
				open_count = 1,
				deny_after_callback = denied,
				allocation_size = ifx private_allocation_at then 0
					else ifx worker_scratch then 32768 + size_of(Service.Owned_Allocation)
					else size_of(Service.Session),
				allocation_ordinal = private_allocation_at,
			};

			caller := Allocation_Ledger.{delegate = context.default_allocator};
			init(*caller.gate);
			caller_allocator := Allocator.{proc = spy_allocate, data = *caller};
			service.allocator = .{proc = directory_allocate, data = *probe};
			ok, opened, error := Service.open_session(service, open_output_options(),, caller_allocator);
			assert(probe.gate_progress && probe.opened.count == 1 && ok != denied);
			assert(service.incarnation.session_counter.next == first_token + 2);
			assert(probe.opened[0].owner_token == first_token + 1);
			if denied {
				assert(probe.failures == 1 && !opened.session.owner_token);
				assert(!opened.description.session_identity.count);
				assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
				assert(service.sessions.count == 1);
			} else {
				assert(!probe.failures && opened.session.owner_token == first_token && service.sessions.count == 2);
				Service.free_description(*opened.description,, caller_allocator);
				close_output_session(service, opened.session);
			}

			valid, description := Service.describe_session(service, probe.opened[0]);
			assert(valid && description.lifecycle == .OPEN);
			Service.free_description(*description);
			close_output_session(service, probe.opened[0]);
			array_free(probe.opened);
			service.allocator = probe.delegate;
			assert(!caller.sizes.count && !caller.live_bytes);
			deinit(*caller.sizes);
			destroy(*caller.gate);
			assert(!service.sessions.data && !service.owned_allocations && !service.owned_bytes);
			assert_no_owned_allocations();
		}
	}

	print("X3 session allocation reentry and denial (worker scratch = %, ordinal = %) \e[92mPASS\e[0m\n", worker_scratch, private_allocation_at);
}

test_directory_allocation_interleavings :: (direct := false) {
	for bool.[false, true] {
		retire_directory := it;
		for bool.[false, true] {
			negative_control := it;
			fixture := open("X3-directory-allocation-interleaving");
			service := fixture.host.service;
			handles: [..]Service.Handle(.SESSION);
			array_add(*handles, fixture.host.session);
			while service.sessions.count < service.sessions.allocated {
				ok, opened := Service.open_session(service, open_output_options());
				assert(ok);
				Service.free_description(*opened.description);
				array_add(*handles, opened.session);
			}

			capacity := service.sessions.allocated;
			probe := Directory_Allocation.{
				delegate = service.allocator,
				service = service,
				armed = true,
				direct = direct,
				expected_count = service.sessions.count,
				open_count = (ifx retire_directory then 1 else capacity),
			};

			if retire_directory {
				probe.retire = handles;
			}

			service.directory_allocator = .{proc = directory_allocate, data = *probe};
			service.reject_changed_directory = negative_control;
			ok, opened, error := Service.open_session(service, open_output_options());
			assert(probe.gate_progress && !probe.armed && !probe.failures);
			assert(ok != negative_control, "\e[91mChanged-directory rejection negative control was not detected.\e[0m");
			if ok {
				Service.free_description(*opened.description);
			} else {
				assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
			}

			service.reject_changed_directory = false;
			expected_count := (ifx retire_directory then 0 else handles.count) + probe.opened.count + ok.(s64);
			assert(service.sessions.count == expected_count && directory_service_owned(service));
			if retire_directory {
				assert(probe.attempts == 2 && service.sessions.allocated == capacity);
			} else {
				assert(probe.attempts == (ifx negative_control then 2 else 3));
				assert(service.sessions.allocated == capacity * (ifx negative_control then 2 else 4));
			}

			for handles {
				described, description, describe_error := Service.describe_session(service, it);
				if retire_directory {
					assert(!described && describe_error.code == .INVALID_HANDLE);
				} else {
					assert(described && description.lifecycle == .OPEN);
					close_output_session(service, it);
				}

				Service.free_description(*description);
			}

			for probe.opened {
				described, description := Service.describe_session(service, it);
				assert(described && description.lifecycle == .OPEN);
				Service.free_description(*description);
				close_output_session(service, it);
			}

			if ok {
				close_output_session(service, opened.session);
			}

			array_free(handles);
			array_free(probe.opened);
			assert(!service.sessions.data && !service.owned_allocations && !service.owned_bytes);
			assert_no_owned_allocations();
		}
	}

	print("X3 directory allocation/retry/concurrent open/retirement and negative controls (direct = %) \e[92mPASS\e[0m\n", direct);
}

test_directory_allocation_failures :: () {
	for bool.[false, true] {
		empty_directory := it;
		for bool.[false, true] {
			negative_control := it;
			fixture := open("X3-directory-allocation-failure");
			service := fixture.host.service;
			handles: [..]Service.Handle(.SESSION);
			if empty_directory {
				close_output_session(service, fixture.host.session);
			} else {
				array_add(*handles, fixture.host.session);
				while service.sessions.count < service.sessions.allocated {
					ok, opened := Service.open_session(service, open_output_options());
					assert(ok);
					Service.free_description(*opened.description);
					array_add(*handles, opened.session);
				}
			}

			backing := service.sessions.data;
			count := service.sessions.count;
			owned_bytes := service.owned_bytes;
			owned_allocations := service.owned_allocations;
			next_identity := service.incarnation.session_counter.next;
			probe := Directory_Allocation.{delegate = service.allocator, fail_next = true};
			service.directory_allocator = .{proc = directory_allocate, data = *probe};
			service.retry_failed_directory_allocation = negative_control;
			caller := Allocation_Ledger.{delegate = context.default_allocator};
			init(*caller.gate);
			caller_allocator := Allocator.{proc = spy_allocate, data = *caller};
			ok, opened, error := Service.open_session(service, open_output_options(),, caller_allocator);
			rejected := !ok && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED;
			assert(probe.failures == 1 && rejected != negative_control, "\e[91mDirectory allocation failure/admission negative control was not detected.\e[0m");
			assert(service.incarnation.session_counter.next == next_identity + 1);
			if ok {
				Service.free_description(*opened.description,, caller_allocator);
				close_output_session(service, opened.session);
			} else {
				assert(!opened.session.owner_token && !opened.description.workspace.count);
				assert(probe.attempts == 1 && service.sessions.data == backing && service.sessions.count == count);
			}

			assert(service.owned_bytes == owned_bytes && service.owned_allocations == owned_allocations);
			assert(!caller.live_bytes && !caller.sizes.count, "\e[91mRejected directory admission leaked caller output.\e[0m");
			deinit(*caller.sizes);
			destroy(*caller.gate);
			service.retry_failed_directory_allocation = false;
			retried, retry := Service.open_session(service, open_output_options());
			assert(retried && retry.session.owner_token >= next_identity + 1);
			Service.free_description(*retry.description);
			close_output_session(service, retry.session);
			for handles {
				described, description := Service.describe_session(service, it);
				assert(described && description.lifecycle == .OPEN);
				Service.free_description(*description);
				close_output_session(service, it);
			}

			array_free(handles);
			assert(!service.sessions.data && !service.owned_allocations && !service.owned_bytes);
			assert_no_owned_allocations();
		}
	}

	print("X3 directory allocation failure/private worker cleanup/admission negative control \e[92mPASS\e[0m\n");
}

receipt_source_batch :: (batch: Service.Host_Batch) -> Service.Source_Batch {
	return .{
		version = Service.INTERFACE_VERSION,
		session = batch.host.session_identity,
		expected_frontier = batch.description.accepted_frontier,
		contexts = batch.contexts,
		events = batch.events,
	};
}

test_source_registration_failures :: (
	update := false,
	list := false,
	provider := false,
	arrays := false,
	states := false,
	revisions := false,
	pool := false,
	batch_states := false,
	batch_revisions := false,
	batch_pair := false,
	batch_sources := false,
	batch_source_bytes := false,
	batch_source_identities := false,
	batch_edits := false,
	batch_state_list := false,
	batch_reference_list := false,
	batch_context_list := false,
	batch_paths := false,
	batch_commit := false,
	batch_frontier := false,
	batch_metadata := false,
	frontier_exhausted := false,
	path_error := false,
	edit_pair := false,
	empty_source := false,
	event_kind: Service.Event_Kind = .SET_OVERLAY,
	$source_gate_check := false,
	$registration_gate_check := false,
	$hold_gate := false
) {
	source_backing := batch_sources || batch_source_bytes || batch_source_identities;
	#if source_gate_check {
		assert(
			batch_source_identities || batch_source_bytes && !empty_source || batch_sources || batch_revisions
			|| batch_states || batch_state_list || batch_reference_list || batch_context_list || batch_paths || batch_edits && !empty_source
			|| batch_metadata || batch_commit && batch_pair || batch_frontier && !frontier_exhausted || pool
		);
	}

	is_overlay := event_kind == .SET_OVERLAY;
	if !is_overlay {
		assert(source_gate_check || source_backing || batch_edits || batch_reference_list || batch_paths || batch_metadata);
		assert(!batch_pair || source_gate_check);
		assert(!empty_source || batch_edits);
	}

	later_source_event := source_gate_check && batch_pair && !is_overlay;
	assert(!path_error || batch_paths && event_kind == .OBSERVE_DISK);
	assert(!frontier_exhausted || batch_frontier);
	assert(!batch_edits || event_kind == .EDIT_OVERLAY);
	assert(!edit_pair || batch_edits && !empty_source);
	assert(!empty_source || (batch_source_bytes || batch_source_identities || batch_edits) && !batch_pair);
	assert(
		!batch_pair || source_backing || batch_states || batch_revisions
		|| batch_state_list || batch_reference_list || batch_context_list
		|| batch_paths || batch_commit || batch_frontier || batch_metadata
	);
	for Retain_Backing_Case.[.ARRAYS, .OBJECT, .REUSE] {
		scenario := it;
		allocation_count: s64;
		if batch_metadata {
			if batch_pair {
				allocation_count = 13;
			} else if event_kind == .OBSERVE_DISK {
				allocation_count = 4;
			} else {
				allocation_count = 3;
			}
		} else if frontier_exhausted {
			allocation_count = 0;
		} else if batch_frontier {
			allocation_count = 1;
		} else if batch_commit {
			allocation_count = ifx batch_pair
				then 2
				else 0;
		} else if batch_paths {
			allocation_count = ifx path_error
				then 2
				else 1;
		} else if batch_context_list {
			allocation_count = ifx batch_pair
				then 1
				else 0;
		} else if empty_source && (batch_source_bytes || batch_edits) {
			allocation_count = 0;
		} else if batch_edits {
			allocation_count = ifx edit_pair
				then 2
				else 1;
		} else if batch_state_list || batch_reference_list {
			allocation_count = 1;
		} else if arrays {
			allocation_count = 2;
		} else if source_backing || batch_states || batch_revisions {
			allocation_count = ifx batch_pair
				then 2
				else 1;
		} else if list || provider || states || revisions || pool {
			allocation_count = 1;
		} else if update || scenario == .ARRAYS {
			allocation_count = 3;
		} else if scenario == .OBJECT {
			allocation_count = 1;
		} else {
			allocation_count = 0;
		}

		for 1..allocation_count + 1 {
			fail_at := it;
			#if source_gate_check || registration_gate_check {
				if fail_at != allocation_count {
					if !registration_gate_check || fail_at > allocation_count {
						continue;
					}
				}
			}


			test := prepared_retain(.WORLD, scenario);
			fixture := test.drain.fixture;
			gate_probe := Source_Join_Gate_Probe.{session = fixture.session, reject_at = fail_at};
			#if source_gate_check || registration_gate_check {
				init(*gate_probe.completed);
			}

			batch := Service.begin_batch(fixture.host);
			submitted := ifx empty_source then "" else "answer :: 77;";
			expected_world := submitted;
			if later_source_event {
				assert(Service.set_overlay(*batch, "added.jai", "second :: 2;"));
			}

			assert(Service.set_overlay(*batch, "a.jai", submitted));
			if batch_pair && !later_source_event {
				assert(Service.set_overlay(*batch, "added.jai", "second :: 2;"));
			}

			event_index := ifx later_source_event then 1 else 0;
			edits: [2]Service.Range_Edit;
			disk_revision: []u8;
			if event_kind == .OBSERVE_DISK {
				disk_revision = Service.source_revision_of(xx submitted);
			}

			before: Service.Resource_Ledger;
			identities: Service.Session_Identities;
			frontier_counter: Service.Identity_Counter;
			slots: []Service.Registration_Slot;
			free_count: s64;
			operations: s64;
			documents: s64;
			provider_contexts: s64;
			source: *Service.Source_Backing;
			source_references: s64;
			probe := Registration_Probe.{fail_at = fail_at};
			byte_probe: Registration_Probe;
			output_probe := Output_Probe.{};
			allocator := open_output_probe(*output_probe);
			Service.with_lock(
				*fixture.session.gate,
				#code {
					before = fixture.session.ledger;
					identities = fixture.session.identities;
					if frontier_exhausted {
						fixture.session.provider.frontier_counter.next = 0xFFFFFFFFFFFFFFFF;
					}

					frontier_counter = fixture.session.provider.frontier_counter;
					slots = array_copy(fixture.session.registry.slots);
					free_count = fixture.session.registry.free_slots.count;
					operations = fixture.session.operations.count;
					documents = fixture.session.provider.documents.count;
					provider_contexts = fixture.session.provider.contexts.count;
					event := *batch.events[event_index];
					source = Service.selected_source(Service.selected_document(Service.find_document(fixture.session.provider, event.document)));
					assert(!!source);
					source_references = source.references;
					event_source := event.source;
					event.kind = event_kind;
					if event_kind == {
						case .EDIT_OVERLAY;
							event.edit_overlay.base_source_revision = source.revision;
							first := ifx edit_pair
								then "x :: 1;"
								else submitted;
							edits[0] = .{
								end_byte = xx source.bytes.count,
								replacement = xx first,
							};

							edits[1] = .{
								end_byte = xx first.count,
								replacement = xx submitted,
							};

							event.edit_overlay.edits = edits;
							event.edit_overlay.edits.count = ifx edit_pair
								then 2
								else 1;

						case .OBSERVE_DISK;
							expected_world = source.bytes.(string);
							event.disk = Service.disk_present(
								event.source_context,
								.{
									provider_identity = fixture.session.provider.provider_namespace,
									observation_token = xx "source-construction-test",
								},
								event_source,
								disk_revision
							);
					}

					if path_error {
						event.disk.syntax_context = xx "unknown-context";
					}

					if batch_metadata {
						fixture.session.faults.source_batch_metadata_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_batch_metadata_allocation_data = *probe;
					} else if batch_frontier {
						fixture.session.faults.source_batch_frontier_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_batch_frontier_allocation_data = *probe;
					} else if batch_commit {
						fixture.session.faults.source_batch_commit_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_batch_commit_allocation_data = *probe;
					} else if batch_paths {
						fixture.session.faults.source_batch_path_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_batch_path_allocation_data = *probe;
					} else if batch_context_list {
						fixture.session.faults.source_batch_context_list_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_batch_context_list_allocation_data = *probe;
					} else if batch_reference_list {
						fixture.session.faults.source_batch_reference_list_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_batch_reference_list_allocation_data = *probe;
					} else if batch_state_list {
						fixture.session.faults.source_batch_state_list_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_batch_state_list_allocation_data = *probe;
					} else if batch_edits {
						fixture.session.faults.source_batch_edit_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_batch_edit_allocation_data = *probe;
					} else if batch_source_identities {
						fixture.session.faults.source_batch_source_identity_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_batch_source_identity_allocation_data = *probe;
					} else if batch_source_bytes {
						fixture.session.faults.source_batch_source_bytes_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_batch_source_bytes_allocation_data = *probe;
					} else if batch_sources {
						fixture.session.faults.source_batch_source_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_batch_source_allocation_data = *probe;
					} else if batch_revisions {
						fixture.session.faults.source_batch_revisions_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_batch_revisions_allocation_data = *probe;
					} else if batch_states {
						fixture.session.faults.source_batch_state_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_batch_state_allocation_data = *probe;
					} else if pool {
						fixture.session.faults.source_batch_pool_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_batch_pool_allocation_data = *probe;
					} else if revisions {
						fixture.session.faults.source_provider_revisions_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_provider_revisions_allocation_data = *probe;
					} else if states {
						fixture.session.faults.source_provider_states_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_provider_states_allocation_data = *probe;
					} else if arrays {
						fixture.session.faults.source_provider_arrays_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_provider_arrays_allocation_data = *probe;
					} else if provider {
						fixture.session.faults.source_provider_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_provider_allocation_data = *probe;
					} else if list {
						fixture.session.operations.allocated = operations;
						fixture.session.faults.source_operation_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_operation_allocation_data = *probe;
					} else if update {
						fixture.session.faults.source_update_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_update_allocation_data = *probe;
					} else {
						fixture.session.faults.registration_allocation_hook = registration_allocation_probe;
						fixture.session.faults.registration_allocation_data = *probe;
					}

					#if registration_gate_check {
						hook := ifx hold_gate
							then probe_source_candidate_with_gate_held
							else reject_source_join_after_gate_probe;
						if revisions {
							fixture.session.faults.source_provider_revisions_allocation_hook = hook;
							fixture.session.faults.source_provider_revisions_allocation_data = *gate_probe;
						} else if states {
							fixture.session.faults.source_provider_states_allocation_hook = hook;
							fixture.session.faults.source_provider_states_allocation_data = *gate_probe;
						} else if arrays {
							fixture.session.faults.source_provider_arrays_allocation_hook = hook;
							fixture.session.faults.source_provider_arrays_allocation_data = *gate_probe;
						} else if provider {
							fixture.session.faults.source_provider_allocation_hook = hook;
							fixture.session.faults.source_provider_allocation_data = *gate_probe;
						} else if list {
							fixture.session.faults.source_operation_allocation_hook = hook;
							fixture.session.faults.source_operation_allocation_data = *gate_probe;
						} else if update {
							fixture.session.faults.source_update_allocation_hook = hook;
							fixture.session.faults.source_update_allocation_data = *gate_probe;
						} else {
							fixture.session.faults.registration_allocation_hook = hook;
							fixture.session.faults.registration_allocation_data = *gate_probe;
						}
					} else #if source_gate_check {
						hook := ifx hold_gate
							then probe_source_candidate_with_gate_held
							else reject_source_join_after_gate_probe;
						if pool {
							fixture.session.faults.source_batch_pool_allocation_hook = hook;
							fixture.session.faults.source_batch_pool_allocation_data = *gate_probe;
						} else if batch_frontier {
							fixture.session.faults.source_batch_frontier_allocation_hook = hook;
							fixture.session.faults.source_batch_frontier_allocation_data = *gate_probe;
						} else if batch_commit {
							fixture.session.faults.source_batch_commit_allocation_hook = hook;
							fixture.session.faults.source_batch_commit_allocation_data = *gate_probe;
						} else if batch_metadata {
							fixture.session.faults.source_batch_metadata_allocation_hook = hook;
							fixture.session.faults.source_batch_metadata_allocation_data = *gate_probe;
						} else if batch_paths {
							fixture.session.faults.source_batch_path_allocation_hook = hook;
							fixture.session.faults.source_batch_path_allocation_data = *gate_probe;
						} else if batch_context_list {
							fixture.session.faults.source_batch_context_list_allocation_hook = hook;
							fixture.session.faults.source_batch_context_list_allocation_data = *gate_probe;
						} else if batch_edits {
							fixture.session.faults.source_batch_edit_allocation_hook = hook;
							fixture.session.faults.source_batch_edit_allocation_data = *gate_probe;
						} else if batch_reference_list {
							fixture.session.faults.source_batch_reference_list_allocation_hook = hook;
							fixture.session.faults.source_batch_reference_list_allocation_data = *gate_probe;
						} else if batch_state_list {
							fixture.session.faults.source_batch_state_list_allocation_hook = hook;
							fixture.session.faults.source_batch_state_list_allocation_data = *gate_probe;
						} else if batch_states {
							fixture.session.faults.source_batch_state_allocation_hook = hook;
							fixture.session.faults.source_batch_state_allocation_data = *gate_probe;
						} else if batch_revisions {
							fixture.session.faults.source_batch_revisions_allocation_hook = hook;
							fixture.session.faults.source_batch_revisions_allocation_data = *gate_probe;
						} else if batch_sources {
							probe.fail_at = 0;
							fixture.session.faults.source_batch_source_allocation_hook = hook;
							fixture.session.faults.source_batch_source_allocation_data = *gate_probe;
							fixture.session.faults.source_batch_source_bytes_allocation_hook = registration_allocation_probe;
							fixture.session.faults.source_batch_source_bytes_allocation_data = *byte_probe;
							fixture.session.faults.source_batch_source_identity_allocation_hook = registration_allocation_probe;
							fixture.session.faults.source_batch_source_identity_allocation_data = *probe;
						} else if batch_source_bytes {
							fixture.session.faults.source_batch_source_bytes_allocation_hook = hook;
							fixture.session.faults.source_batch_source_bytes_allocation_data = *gate_probe;
							fixture.session.faults.source_batch_source_identity_allocation_hook = registration_allocation_probe;
							fixture.session.faults.source_batch_source_identity_allocation_data = *probe;
						} else {
							fixture.session.faults.source_batch_source_identity_allocation_hook = hook;
							fixture.session.faults.source_batch_source_identity_allocation_data = *gate_probe;
						}
					}
				}
			);

			ok, accepted, error := Service.submit_source_batch(
				fixture.host.service,
				fixture.host.session,
				receipt_source_batch(batch)
				,, allocator
			);

			#if source_gate_check || registration_gate_check {
				assert(gate_probe.callbacks == fail_at && gate_probe.progress == !hold_gate);
				expected_identity_calls := ifx batch_sources || batch_source_bytes then fail_at - 1 else 0;
				assert(probe.allocations == expected_identity_calls);
				if batch_sources {
					assert(byte_probe.allocations == fail_at - 1);
				}

				assert(thread_is_done(*gate_probe.thread, 10_000));
				thread_deinit(*gate_probe.thread);
				destroy(*gate_probe.completed);
			} else {
				assert(probe.allocations == min(fail_at, allocation_count));
			}

			Service.with_lock(
				*fixture.session.gate,
				#code {
					fixture.session.faults.registration_allocation_hook = null;
					fixture.session.faults.registration_allocation_data = null;
					fixture.session.faults.source_update_allocation_hook = null;
					fixture.session.faults.source_update_allocation_data = null;
					fixture.session.faults.source_operation_allocation_hook = null;
					fixture.session.faults.source_operation_allocation_data = null;
					fixture.session.faults.source_provider_allocation_hook = null;
					fixture.session.faults.source_provider_allocation_data = null;
					fixture.session.faults.source_provider_arrays_allocation_hook = null;
					fixture.session.faults.source_provider_arrays_allocation_data = null;
					fixture.session.faults.source_provider_states_allocation_hook = null;
					fixture.session.faults.source_provider_states_allocation_data = null;
					fixture.session.faults.source_provider_revisions_allocation_hook = null;
					fixture.session.faults.source_provider_revisions_allocation_data = null;
					fixture.session.faults.source_batch_pool_allocation_hook = null;
					fixture.session.faults.source_batch_pool_allocation_data = null;
					fixture.session.faults.source_batch_state_allocation_hook = null;
					fixture.session.faults.source_batch_state_allocation_data = null;
					fixture.session.faults.source_batch_revisions_allocation_hook = null;
					fixture.session.faults.source_batch_revisions_allocation_data = null;
					fixture.session.faults.source_batch_source_allocation_hook = null;
					fixture.session.faults.source_batch_source_allocation_data = null;
					fixture.session.faults.source_batch_source_bytes_allocation_hook = null;
					fixture.session.faults.source_batch_source_bytes_allocation_data = null;
					fixture.session.faults.source_batch_source_identity_allocation_hook = null;
					fixture.session.faults.source_batch_source_identity_allocation_data = null;
					fixture.session.faults.source_batch_edit_allocation_hook = null;
					fixture.session.faults.source_batch_edit_allocation_data = null;
					fixture.session.faults.source_batch_state_list_allocation_hook = null;
					fixture.session.faults.source_batch_state_list_allocation_data = null;
					fixture.session.faults.source_batch_reference_list_allocation_hook = null;
					fixture.session.faults.source_batch_reference_list_allocation_data = null;
					fixture.session.faults.source_batch_context_list_allocation_hook = null;
					fixture.session.faults.source_batch_context_list_allocation_data = null;
					fixture.session.faults.source_batch_path_allocation_hook = null;
					fixture.session.faults.source_batch_path_allocation_data = null;
					fixture.session.faults.source_batch_commit_allocation_hook = null;
					fixture.session.faults.source_batch_commit_allocation_data = null;
					fixture.session.faults.source_batch_frontier_allocation_hook = null;
					fixture.session.faults.source_batch_frontier_allocation_data = null;
					fixture.session.faults.source_batch_metadata_allocation_hook = null;
					fixture.session.faults.source_batch_metadata_allocation_data = null;
					assert(!fixture.session.active_admissions);
					if fail_at <= allocation_count || path_error || frontier_exhausted {
						assert(!ok && !accepted.ticket.owner_token && !accepted.frontier.count);
						if fail_at <= allocation_count || frontier_exhausted {
							assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
							assert(!error.path.count && !output_probe.allocations);
						} else {
							assert(error.code == .INVALID_ARGUMENT && error.rule == .INCONSISTENT_BINDING && output_probe.allocations == 1);
							assert(error.path.count == 4);
							assert(error.path[0].kind == .FIELD && error.path[0].name == "events");
							assert(error.path[1].kind == .ELEMENT && !error.path[1].index);
							assert(error.path[2].kind == .FIELD && error.path[2].name == "disk");
							assert(error.path[3].kind == .FIELD && error.path[3].name == "context");
						}

						assert(Service.bytes_equal(fixture.session.provider.accepted_frontier, batch.description.accepted_frontier));
						assert(fixture.session.provider.frontier_counter.next == frontier_counter.next);
						assert(fixture.session.provider.documents.count == documents);
						assert(fixture.session.provider.contexts.count == provider_contexts);
						current := Service.find_document(fixture.session.provider, batch.events[event_index].document);
						assert(Service.selected_source(Service.selected_document(current)) == source);
						if source_gate_check && batch_pair {
							new_document_index := 1 - event_index;
							assert(!Service.find_document(fixture.session.provider, batch.events[new_document_index].document));
						}

						assert(source.references == source_references);
						assert(fixture.session.operations.count == operations && fixture.session.registry.slots.count == slots.count && fixture.session.registry.free_slots.count == free_count);
						for slots {
							current := fixture.session.registry.slots[it_index];
							assert(current.generation == it.generation && current.kind == it.kind && current.live == it.live && current.retired == it.retired);
						}

						for before.live {
							assert(fixture.session.ledger.live[it_index] == it && fixture.session.ledger.reserved[it_index] == before.reserved[it_index]);
						}

						assert(fixture.session.identities.operation_counter.next == identities.operation_counter.next);
						assert(fixture.session.identities.world_counter.next == identities.world_counter.next);
					} else {
						assert(ok && accepted.ticket.owner_token && output_probe.allocations == 1);
						assert(Service.handle_is_live(*fixture.session.registry, accepted.ticket));
						assert(Service.bytes_equal(fixture.session.provider.accepted_frontier, accepted.frontier));
						assert(fixture.session.provider.frontier_counter.next == frontier_counter.next + 1);
						if event_kind == .OBSERVE_DISK {
							state := Service.find_document(fixture.session.provider, batch.events[0].document);
							assert(state.disk.source && Service.bytes_equal(state.disk.source.bytes, xx submitted));
						}

						if batch_pair {
							assert(fixture.session.provider.documents.count == documents + 1);
							added := Service.find_document(fixture.session.provider, batch.events[1].document);
							assert(!!added);
							assert(Service.bytes_equal(Service.selected_source(Service.selected_document(added)).bytes, xx "second :: 2;"));
							assert(fixture.session.provider.contexts.count == provider_contexts + 1);
							registration := batch.contexts[0];
							admitted := Service.find_context(fixture.session.provider, registration.identity);
							assert(!!admitted);
							assert(Service.bytes_equal(admitted.identity, registration.identity) && admitted.identity.data != registration.identity.data);
							assert(Service.bytes_equal(admitted.descriptor, registration.descriptor) && admitted.descriptor.data != registration.descriptor.data);
							failure, borrowed := Service.validate_context_registration(registration.identity, registration.descriptor);
							assert(failure == .NONE);
							assert(Service.bytes_equal(admitted.paths.visible_filename.code_units, borrowed.paths.visible_filename.code_units));
							assert(Service.bytes_equal(admitted.paths.visible_directory.code_units, borrowed.paths.visible_directory.code_units));
							assert(Service.bytes_equal(admitted.paths.relative_base.code_units, borrowed.paths.relative_base.code_units));
							assert(admitted.paths.visible_filename.code_units.data != borrowed.paths.visible_filename.code_units.data);
							assert(admitted.paths.visible_directory.code_units.data != borrowed.paths.visible_directory.code_units.data);
							assert(admitted.paths.relative_base.code_units.data != borrowed.paths.relative_base.code_units.data);
						}

						assert(fixture.session.ledger.live[Service.Limit_Name.LIVE_HANDLES] == before.live[Service.Limit_Name.LIVE_HANDLES] + 1);
						if scenario == .REUSE {
							assert(accepted.ticket.slot < xx slots.count && accepted.ticket.generation == slots[accepted.ticket.slot].generation + 1);
						} else {
							assert(accepted.ticket.slot == xx slots.count && accepted.ticket.generation == 1);
						}
					}

					assert(fixture.session.identities.result_counter.next == identities.result_counter.next);
				}
			);

			if ok {
				polled, receipt := Service.poll(fixture.host.service, accepted.ticket);
				assert(polled);
				token_bytes := Service.little_endian(identities.operation_counter.next, 8);
				expected_identity := Service.make_key("operation", fixture.host.session_identity.([]u8), token_bytes);
				assert(Service.bytes_equal(receipt.operation_identity.([]u8), expected_identity));
				free(token_bytes.data);
				free(expected_identity.data);
				Service.free_observation(*receipt);

				observation := await(fixture, accepted.ticket);
				assert(observation.update.kind == .PUBLISHED);
				Service.free_observation(*observation);
				acquired := world_of(fixture, accepted.ticket);
				world_ok, description := Service.read_world(fixture.host.service, acquired);
				assert(world_ok && Service.bytes_equal(description.members[0].source.bytes, xx expected_world));
				release(fixture, acquired);
				release(fixture, accepted.ticket);
			}

			free(accepted.frontier.data,, allocator);
			free(error.path.data,, allocator);
			close_output_probe(*output_probe);
			free(disk_revision.data);
			free(slots.data);
			finish_retain(test);
		}
	}

	print(
		#run join(
			"X5 source ticket/update/list/provider backing array/object/reuse failures/provider commit/charges/generations/canonical identities",
			" (update = %, list = %, provider = %, arrays = %, states = %, revisions = %, pool = %,",
			" batch states = %, batch revisions = %, batch pair = %, batch sources = %, batch source bytes = %,",
			" batch source identities = %, batch edits = %, batch state list = %, batch reference list = %, batch context list = %,",
			" batch paths = %, batch commit = %, batch frontier = %, batch metadata = %, frontier exhausted = %,",
			" path error = %, edit pair = %, empty source = %, event = %) \e[92mPASS\e[0m\n"
		),
		update,
		list,
		provider,
		arrays,
		states,
		revisions,
		pool,
		batch_states,
		batch_revisions,
		batch_pair,
		batch_sources,
		batch_source_bytes,
		batch_source_identities,
		batch_edits,
		batch_state_list,
		batch_reference_list,
		batch_context_list,
		batch_paths,
		batch_commit,
		batch_frontier,
		batch_metadata,
		frontier_exhausted,
		path_error,
		edit_pair,
		empty_source,
		event_kind
	);
}

test_source_batch_state_gate_failures :: () {
	for Service.Event_Kind.[.SET_OVERLAY, .EDIT_OVERLAY, .OBSERVE_DISK] {
		event_kind := it;
		for bool.[false, true] {
			test_source_registration_failures(batch_states = true, batch_pair = it, event_kind = event_kind, source_gate_check = true);
			test_source_registration_failures(
				batch_states = true,
				batch_pair = it,
				event_kind = event_kind,
				source_gate_check = true,
				hold_gate = true
			);
		}
	}
}

test_source_batch_source_event_failures :: () {
	test_source_batch_state_gate_failures();
	for Service.Event_Kind.[.EDIT_OVERLAY, .OBSERVE_DISK] {
		event_kind := it;
		for bool.[false, true] {
			test_source_registration_failures(batch_revisions = true, batch_pair = it, event_kind = event_kind, source_gate_check = true);
			test_source_registration_failures(
				batch_revisions = true,
				batch_pair = it,
				event_kind = event_kind,
				source_gate_check = true,
				hold_gate = true
			);
		}

		test_source_registration_failures(batch_sources = true, event_kind = it);
		test_source_registration_failures(batch_sources = true, event_kind = it, source_gate_check = true);
		test_source_registration_failures(batch_sources = true, event_kind = it, source_gate_check = true, hold_gate = true);
		test_source_registration_failures(batch_sources = true, batch_pair = true, event_kind = it, source_gate_check = true);
		test_source_registration_failures(batch_sources = true, batch_pair = true, event_kind = it, source_gate_check = true, hold_gate = true);
		test_source_registration_failures(batch_source_bytes = true, event_kind = it);
		test_source_registration_failures(batch_source_identities = true, event_kind = it);
		test_source_registration_failures(batch_source_bytes = true, event_kind = it, source_gate_check = true);
		test_source_registration_failures(batch_source_bytes = true, event_kind = it, source_gate_check = true, hold_gate = true);
		test_source_registration_failures(batch_source_bytes = true, batch_pair = true, event_kind = it, source_gate_check = true);
		test_source_registration_failures(
			batch_source_bytes = true,
			batch_pair = true,
			event_kind = it,
			source_gate_check = true,
			hold_gate = true
		);
		test_source_registration_failures(batch_source_identities = true, event_kind = it, source_gate_check = true);
		test_source_registration_failures(batch_source_identities = true, event_kind = it, source_gate_check = true, hold_gate = true);
		test_source_registration_failures(batch_source_identities = true, batch_pair = true, event_kind = it, source_gate_check = true);
		test_source_registration_failures(
			batch_source_identities = true,
			batch_pair = true,
			event_kind = it,
			   source_gate_check = true,
			hold_gate = true
		);
	}

	print("X5 checked source construction edit/disk rejection routes \e[92mPASS\e[0m\n");
}

test_source_batch_edit_failures :: () {
	maximum :: 0x7FFFFFFFFFFFFFFF;
	ok, size := Service.try_source_edit_size(maximum, 1, 1, maximum);
	assert(ok && size == maximum);
	ok, size = Service.try_source_edit_size(maximum, 0, 1, maximum);
	assert(!ok && !size);
	ok, size = Service.try_source_edit_size(12, 12, 0, 0);
	assert(ok && !size);
	ok, size = Service.try_source_edit_size(12, 3, 5, 14);
	assert(ok && size == 14);
	ok, size = Service.try_source_edit_size(12, 3, 5, 13);
	assert(!ok && !size);
	ok, size = Service.try_source_edit_size(12, 12, maximum, 12);
	assert(!ok && !size);
	ok, size = Service.try_source_edit_size(12, 13, 0, maximum);
	assert(!ok && !size);
	ok, size = Service.try_source_edit_size(12, 0, -1, maximum);
	assert(!ok && !size);

	test_source_registration_failures(batch_edits = true, event_kind = .EDIT_OVERLAY);
	test_source_registration_failures(batch_edits = true, edit_pair = true, event_kind = .EDIT_OVERLAY);
	test_source_registration_failures(batch_edits = true, empty_source = true, event_kind = .EDIT_OVERLAY);
	for bool.[false, true] {
		test_source_registration_failures(batch_edits = true, edit_pair = it, event_kind = .EDIT_OVERLAY, source_gate_check = true);
		test_source_registration_failures(
			batch_edits = true,
			edit_pair = it,
			event_kind = .EDIT_OVERLAY,
			source_gate_check = true,
			hold_gate = true
		);
	}

	print("X5 checked edit intermediate backing/size limits/overflow/empty result \e[92mPASS\e[0m\n");
}

test_source_batch_metadata_storage :: () {
	probe := Output_Probe.{fail_at = 1};
	allocator := open_output_probe(*probe);
	pool := Service.try_source_batch_pool();
	assert(!!pool);
	pool.memblock_size = 64;
	pool.oversized_size = 48;
	pool.block_allocator = allocator;
	pool.overwrite_memory = true;
	text := "0123456789ABCDEFGHIJKLMN".([]u8);
	assert(text.count == 24);
	ok, bytes := Service.try_source_batch_metadata(pool, .[]);
	assert(ok && !bytes.count && !probe.allocations);
	ok, bytes = Service.try_source_batch_metadata(pool, text);
	assert(!ok && !bytes.count && probe.allocations == 1 && !pool.current_memblock && !pool.unused_memblocks);
	probe.fail_at = 0;
	first_ok, first := Service.try_source_batch_metadata(pool, text);
	second_ok, second := Service.try_source_batch_metadata(pool, text);
	assert(first_ok && second_ok && probe.allocations == 2);
	position := pool.current_pos;
	remaining := pool.bytes_left;
	probe.fail_at = 3;
	ok, bytes = Service.try_source_batch_metadata(pool, text);
	assert(!ok && !bytes.count && probe.allocations == 3 && pool.current_pos == position && pool.bytes_left == remaining);
	assert(Service.bytes_equal(first, text) && Service.bytes_equal(second, text));
	probe.fail_at = 0;
	ok, bytes = Service.try_source_batch_metadata(pool, text);
	assert(ok && Service.bytes_equal(bytes, text) && probe.allocations == 4);
	reset(pool);
	ok, bytes = Service.try_source_batch_metadata(pool, text);
	assert(ok && Service.bytes_equal(bytes, text) && probe.allocations == 4);
	large: [80]u8;
	for * large {
		it.* = xx it_index;
	}

	probe.fail_at = 5;
	ok, bytes = Service.try_source_batch_metadata(pool, large);
	assert(!ok && !bytes.count && !pool.out_of_band_allocations && probe.allocations == 5);
	probe.fail_at = 0;
	ok, bytes = Service.try_source_batch_metadata(pool, large);
	assert(ok && Service.bytes_equal(bytes, large) && pool.out_of_band_allocations && probe.allocations == 6);
	huge: []u8;
	huge.count = 0x7FFFFFFFFFFFFFFF;
	ok, bytes = Service.try_source_batch_metadata(pool, huge);
	assert(!ok && !bytes.count && probe.allocations == 6);
	release(pool);
	free(pool);
	close_output_probe(*probe);
	test_source_registration_failures(batch_metadata = true);
	test_source_registration_failures(batch_metadata = true, batch_pair = true);
	test_source_registration_failures(batch_metadata = true, event_kind = .EDIT_OVERLAY);
	test_source_registration_failures(batch_metadata = true, event_kind = .OBSERVE_DISK);
	for Service.Event_Kind.[.SET_OVERLAY, .EDIT_OVERLAY, .OBSERVE_DISK] {
		test_source_registration_failures(batch_metadata = true, event_kind = it, source_gate_check = true);
		test_source_registration_failures(batch_metadata = true, event_kind = it, source_gate_check = true, hold_gate = true);
	}

	test_source_registration_failures(batch_metadata = true, batch_pair = true, source_gate_check = true);
	test_source_registration_failures(batch_metadata = true, batch_pair = true, source_gate_check = true, hold_gate = true);
	print("X5 checked metadata pool initial/growth/reuse/oversized rejection/overflow \e[92mPASS\e[0m\n");
}

test_source_batch_frontier_storage :: () {
	model := Service.Provider_Model.{
		provider_namespace = xx "commit-provider",
		session = xx "commit-session",
	};

	probe: Output_Probe;
	allocator := open_output_probe(*probe);
	for u64.[1, 0xFFFFFFFFFFFFFFFE] {
		model.frontier_counter.next = it;
		for 1..2 {
			probe.fail_at = it;
			probe.allocations = 0;
			before := model.frontier_counter;
			ok, identity, counter := Service.try_source_batch_frontier(*model, allocator);
			assert(probe.allocations == 1 && model.frontier_counter.next == before.next);
			if it == 1 {
				assert(!ok && !identity.count && counter.next == before.next);
			} else {
				expected := Service.provider_frontier_id(model.provider_namespace, model.session, before.next,, temp);
				assert(ok && counter.next == before.next + 1 && Service.bytes_equal(identity, expected));
			}

			free(identity.data,, allocator);
			assert(!probe.backing.live_bytes);
		}
	}

	model.frontier_counter.next = 0xFFFFFFFFFFFFFFFF;
	probe.allocations = 0;
	ok, identity, counter := Service.try_source_batch_frontier(*model, allocator);
	assert(!ok && !identity.count && !probe.allocations && counter.next == model.frontier_counter.next);
	close_output_probe(*probe);
	test_source_registration_failures(batch_frontier = true);
	test_source_registration_failures(batch_frontier = true, batch_pair = true);
	test_source_registration_failures(batch_frontier = true, frontier_exhausted = true, batch_pair = true);
	for Service.Event_Kind.[.SET_OVERLAY, .EDIT_OVERLAY, .OBSERVE_DISK] {
		event_kind := it;
		for bool.[false, true] {
			test_source_registration_failures(batch_frontier = true, batch_pair = it, event_kind = event_kind, source_gate_check = true);
			test_source_registration_failures(
				batch_frontier = true,
				batch_pair = it,
				event_kind = event_kind,
				source_gate_check = true,
				hold_gate = true
			);
		}
	}
	print("X5 checked final provider frontier/canonical identity/token rollback/exhaustion \e[92mPASS\e[0m\n");
}

Source_Candidate_Join_Case :: enum {
	REQUIRED;
	OPTIONAL;
	RUNNING;
	PUBLISHED;
}

Source_Candidate_Join_Race :: enum {
	NONE;
	OPERATIONS_CAPACITY;
	READY_CAPACITY;
	PUBLISHED;
}

Source_Candidate_Join_Probe :: struct {
	probe: *Registration_Probe;
	// Shared allocation ordinal of the first join backing allocation; earlier combined stages may precede it.
	join_at: s64 = 1;
	cleanup: *Pool_Cleanup_Probe;
	task: *Service.Task;
	target: Service.Handle(.TICKET);
	race: Source_Candidate_Join_Race;
	restore_operations_capacity: s64;
	restore_ready_capacity: s64;
}

source_candidate_join_race_probe :: (size: s64, data: *void) -> bool {
	probe := data.(*Source_Candidate_Join_Probe);
	if probe.probe.running || (probe.cleanup && cleanup_callback_running(probe.cleanup)) {
		return true;
	}


	allowed := registration_allocation_probe(size, probe.probe);
	if probe.race != .NONE && probe.probe.allocations == probe.join_at {
		fixture := probe.probe.job.drain.fixture;
		if probe.race == .PUBLISHED {
			push_allocator(context.default_allocator);
			Service.resume_pause(fixture.session, .SELECTED);
			observation := await(fixture, probe.target);
			assert(observation.update.kind == .PUBLISHED);
			Service.free_observation(*observation);
		} else {
			Service.with_lock(
				*fixture.session.gate,
				#code {
					if probe.race == .OPERATIONS_CAPACITY {
						probe.task.operations.allocated = probe.task.operations.count;
					} else {
						fixture.session.ready.allocated = fixture.session.ready.count;
					}
				}
			);
		}
	}

	if probe.probe.allocations == probe.join_at && (probe.restore_operations_capacity || probe.restore_ready_capacity) {
		session := probe.probe.job.drain.fixture.session;
		Service.with_lock(
			*session.gate,
			#code {
				if probe.restore_operations_capacity {
					probe.task.operations.allocated = probe.restore_operations_capacity;
				}

				if probe.restore_ready_capacity {
					session.ready.allocated = probe.restore_ready_capacity;
				}
			}
		);
	}

	if probe.cleanup {
		assert(storage_cleanup_allocation_probe(size, probe.cleanup));
	}

	return allowed;
}

Source_Candidate_Join_Cleanup :: enum {
	NONE;
	REPLACED_OPERATIONS;
	REPLACED_READY;
	UNUSED_OPERATIONS;
	UNUSED_READY;
	PARTIAL_OPERATIONS;
	RETRY_OPERATIONS;
	RETRY_READY;
	PUBLISHED_OPERATIONS;
	PUBLISHED_READY;
}

Source_Candidate_Capacity_Race :: enum {
	NONE;
	WORLD_LIST;
	TASK_LIST;
	READY_QUEUE;
}

Source_Join_Gate_Probe :: struct {
	session: *Service.Session;
	thread: Thread;
	completed: Semaphore;
	callbacks: s64;
	reject_at: s64 = 1;
	capacity_race: Source_Candidate_Capacity_Race;
	progress: bool;
	check_call_pin: bool;
	call_pins: s64;
}

source_join_gate_waiter :: (thread: *Thread) -> s64 {
	probe := thread.data.(*Source_Join_Gate_Probe);
	if probe.check_call_pin {
		probe.call_pins = source_call_pins(probe.session);
	}

	section := *probe.session.gate.csection;
	#if OS == .WINDOWS {
		probe.progress = !!TryEnterCriticalSection(section);
		if probe.progress {
			Windows.LeaveCriticalSection(section);
		}
	} else {
		status := POSIX.pthread_mutex_trylock(section);
		assert(!status || status == POSIX.EBUSY);
		probe.progress = !status;
		if probe.progress {
			assert(!POSIX.pthread_mutex_unlock(section));
		}
	}

	signal(*probe.completed);
	return 0;
}

reject_source_join_after_gate_probe :: (size: s64, data: *void) -> bool {
	probe := data.(*Source_Join_Gate_Probe);
	probe.callbacks += 1;
	assert(probe.callbacks <= probe.reject_at && size > 0);
	if probe.capacity_race != .NONE && probe.callbacks == 1 {
		Service.with_lock(
			*probe.session.gate,
			#code {
				if probe.capacity_race == {
					case .WORLD_LIST;
						probe.session.worlds.allocated = probe.session.worlds.count;
					case .TASK_LIST;
						probe.session.tasks.allocated = probe.session.tasks.count;
					case .READY_QUEUE;
						probe.session.ready.allocated = probe.session.ready.count;
				}
			}
		);
	}

	if probe.callbacks < probe.reject_at {
		return true;
	}


	probe.thread.data = probe;
	assert(thread_init(*probe.thread, source_join_gate_waiter));
	thread_start(*probe.thread);
	assert(wait_for(*probe.completed, 10_000) == .SUCCESS);
	return false;
}

probe_source_candidate_with_gate_held :: (size: s64, data: *void) -> bool {
	probe := data.(*Source_Join_Gate_Probe);
	if probe.callbacks + 1 < probe.reject_at {
		return reject_source_join_after_gate_probe(size, data);
	}


	accepted: bool;
	Service.with_lock(
		*probe.session.gate,
		#code {
			accepted = reject_source_join_after_gate_probe(size, data);
		}
	);

	return accepted;
}

source_call_pins :: (session: *Service.Session) -> s64 {
	call_pins: s64;
	Service.with_lock(
		*session.service.directory,
		#code {
			call_pins = session.call_pins;
		}
	);

	return call_pins;
}

check_source_cleanup_gate :: (cleanup: *Source_Cleanup_Order, size: s64) {
	push_allocator(context.default_allocator);
	gate := Source_Join_Gate_Probe.{session = cleanup.session, check_call_pin = true};
	init(*gate.completed);
	defer destroy(*gate.completed);

	check := ifx cleanup.hold_gate
		then probe_source_candidate_with_gate_held
		else reject_source_join_after_gate_probe;
	assert(!check(size, *gate));
	assert(thread_is_done(*gate.thread, 10_000));
	thread_deinit(*gate.thread);
	assert(gate.callbacks == 1 && gate.progress == !cleanup.hold_gate);
	assert(gate.call_pins == 1);
	if cleanup.job && !cleanup.checked_frees {
		assert(gate.progress);
		cleanup.allocation_probe.running = true;
		context.source_cleanup_order = null;
		for job: (*Output_Interleaving).[cleanup.frontier_job, cleanup.job, cleanup.quota_job] {
			if !job {
				continue;
			}


			thread := Thread.{data = job};
			if cleanup.job_on_thread {
				assert(thread_init(*thread, output_interleaving_job));
				thread_start(*thread);
				assert(thread_is_done(*thread, 10_000));
				thread_deinit(*thread);
			} else {
				output_interleaving_job(*thread);
			}

			assert(job.ok && source_call_pins(cleanup.session) == 1);
		}

		context.source_cleanup_order = cleanup;
		cleanup.allocation_probe.running = false;
		if cleanup.expected_frontier.count {
			session := cleanup.session;
			Service.with_lock(
				*session.gate,
				#code {
					assert(Service.bytes_equal(session.provider.accepted_frontier, cleanup.expected_frontier) == !cleanup.frontier_job);
					if cleanup.quota_limit >= 0 {
						quota := cleanup.quota;
						used := session.ledger.live[quota] + session.ledger.reserved[quota];
						assert(session.ledger.limits.values[quota] == used && used < cleanup.quota_limit);
						session.ledger.limits.values[quota] = cleanup.quota_limit;
						cleanup.quota_restored = true;
					}
					if !Service.registration_backing_ready(session) {
						count := session.registry.slots.count;
						cleanup.registration_needed = (count >= session.registry.slots.allocated).(s64)
							+ xx (count >= session.registrations.allocated)
							+ xx (count >= session.registrations.count);
					}
				}
			);
		}
	}

	cleanup.checked_frees += 1;
}

test_source_candidate_join_admission :: (
	direct := false,
	race: Source_Candidate_Join_Race = .NONE,
	cleanup: Source_Candidate_Join_Cleanup = .NONE,
	control: s64 = 0,
	$gate_check := false,
	$hold_gate := false
) {
	assert(control >= 0 && control <= 2);
	replaced := cleanup == .REPLACED_OPERATIONS || cleanup == .REPLACED_READY;
	unused := cleanup == .UNUSED_OPERATIONS || cleanup == .UNUSED_READY;
	if cleanup == .RETRY_OPERATIONS {
		race = .READY_CAPACITY;
	} else if cleanup == .RETRY_READY {
		race = .OPERATIONS_CAPACITY;
	} else if cleanup == .PUBLISHED_OPERATIONS || cleanup == .PUBLISHED_READY {
		race = .PUBLISHED;
	}

	gate_cases: s64;
	defer {
		#if gate_check {
			assert(gate_cases == (ifx race == .NONE then 4 else 1));
		}
	}

	for Source_Candidate_Join_Case.[.REQUIRED, .OPTIONAL, .RUNNING, .PUBLISHED] {
		scenario := it;
		if (race != .NONE || cleanup != .NONE) && scenario != .OPTIONAL {
			continue;
		}


		allocations := ifx scenario == .OPTIONAL
			then 2
			else ifx scenario == .PUBLISHED
				then 0
				else 1;
		capacity_race := race == .OPERATIONS_CAPACITY || race == .READY_CAPACITY;
		if capacity_race {
			allocations = 3;
		}

		for 0..allocations {
			#if gate_check {
				if (capacity_race && it) || (!capacity_race && !it) {
					continue;
				}
			}


			if cleanup != .NONE && it {
				continue;
			}


			fail_at := ifx cleanup == .PARTIAL_OPERATIONS then 2 else it;
			if race != .NONE && fail_at {
				continue;
			}


			fixture := open("X5-prepared-candidate-join");
			session := fixture.session;
			batch := Service.begin_batch(fixture.host);
			for string.["a.jai", "b.jai"] {
				assert(Service.set_overlay(*batch, it, "answer :: 77;"));
			}

			initial_ok, accepted := Service.submit_batch(*batch);
			assert(initial_ok);
			retained := world_of(fixture, accepted.ticket);
			Service.arm_pause(session, .SELECTED);
			running := analysis(fixture, "a.jai");
			assert(Service.await_pause(session, .SELECTED));
			target := ifx scenario == .RUNNING
				then running
				else ifx scenario == .PUBLISHED
					then accepted.ticket
					else analysis(fixture, "b.jai");
			if scenario == .OPTIONAL {
				demote_for_test(fixture, target);
			}

			probe := Registration_Probe.{
				fail_at = fail_at,
				direct = direct,
				track_source = true,
				job = .{drain = .{fixture = fixture}, action = .OTHER_DRAIN},
			};
			race_probe := Source_Candidate_Join_Probe.{probe = *probe, target = target, race = race};
			cleanup_probe := Pool_Cleanup_Probe.{
				fixture = fixture,
				world = retained,
				source_bytes = xx "answer :: 77;",
				capture_at = ifx replaced
					then 0
					else ifx cleanup == .UNUSED_READY || cleanup == .PUBLISHED_READY
						then 2
						else 1,
				direct = direct,
				suppress_callback = control == 1,
				hold_heap_gate = control == 2,
				allocate = true,
				mutate = true,
			};
			if cleanup != .NONE {
				race_probe.cleanup = *cleanup_probe;
				if cleanup_probe.hold_heap_gate {
					init(*cleanup_probe.heap_entered);
				}
			}

			capture: Service.Source_Candidate_Capture;
			backing: Service.Source_Candidate_Join_Backing;
			joined: Service.Handle(.TICKET);
			gate_probe: Source_Join_Gate_Probe;
			cleanup_source_references: s64;
			cleanup_ledger: Service.Resource_Ledger;
			Service.with_lock(
				*session.gate,
				#code {
					push_allocator(Service.owner_allocator(session));
					original := session.registrations[target.slot].operation;
					world := original.world;
					task := Service.find_candidate_task(session, world);
					if task {
						array_reserve(*task.operations, task.operations.count + 1);
					}

					if scenario == .OPTIONAL {
						array_reserve(*session.ready, session.ready.count + 1);
					}

					operations_capacity := ifx task then task.operations.allocated else 0;
					ready_capacity := session.ready.allocated;
					capture_ok: bool;
					capture_ok, capture = Service.try_source_candidate_capture(session.provider, session.identities.session, world.frontier, original.update_data.documents);
					assert(capture_ok && Service.bytes_equal(capture.key, world.capture_key));
					if task {
						if race == .OPERATIONS_CAPACITY {
							assert(task.operations.count < task.operations.allocated);
						} else {
							task.operations.allocated = task.operations.count;
						}
					}

					if scenario == .OPTIONAL {
						if race == .READY_CAPACITY {
							assert(session.ready.count < session.ready.allocated);
						} else {
							session.ready.allocated = session.ready.count;
						}
					}

					operations: [..]*Service.Operation;
					if task {
						operations = task.operations;
					}

					ready := session.ready;
					optional_ready := session.optional_ready;
					identities := session.identities;
					frontier_next := session.provider.frontier_counter.next;
					worlds := session.worlds.count;
					references := world.references;
					source_references := world.members[0].source.references;
					before := session.ledger;
					if cleanup != .NONE {
						cleanup_ledger = before;
						cleanup_probe.source = world.members[0].source;
						cleanup_source_references = cleanup_probe.source.references;
						if replaced {
							memory := ifx cleanup == .REPLACED_OPERATIONS
								then task.operations.data.(*void)
								else session.ready.data.(*void);
							cleanup_probe.memory = memory.(*u8) - size_of(Service.Owned_Allocation);
							Service.with_lock(
								*allocation_ledger.gate,
								#code {
									assert(!allocation_ledger.pool_cleanup && table_contains(*allocation_ledger.sizes, cleanup_probe.memory));
									allocation_ledger.pool_cleanup = *cleanup_probe;
								}
							);
							assert(operations_capacity > task.operations.count && ready_capacity > session.ready.count);
						}
					}

					assert(Service.take(session, .CONCURRENT_ACQUISITIONS));
					session.active_admissions += 1;
					session.faults.source_candidate_join_allocation_hook = registration_allocation_probe;
					session.faults.source_candidate_join_allocation_data = *probe;
					if race != .NONE || cleanup != .NONE {
						race_probe.task = task;
						session.faults.source_candidate_join_allocation_hook = source_candidate_join_race_probe;
						session.faults.source_candidate_join_allocation_data = *race_probe;
					}

					ok: bool;
					#if gate_check {
						gate_probe.session = session;
						init(*gate_probe.completed);
						if capacity_race {
							gate_probe.reject_at = ifx race == .READY_CAPACITY then 2 else 1;
							ok, backing = Service.prepare_source_candidate_join_backing(session, capture.key);
						} else {
							gate_probe.reject_at = fail_at;
							session.faults.source_candidate_join_allocation_hook = reject_source_join_after_gate_probe;
							session.faults.source_candidate_join_allocation_data = *gate_probe;
							ok, backing = Service.prepare_source_candidate_join_backing(session, capture.key, hold_gate_for_test = hold_gate);
						}
					} else {
						ok, backing = Service.prepare_source_candidate_join_backing(session, capture.key);
					}
					if capacity_race {
						assert(ok && probe.allocations == 1);
						assert(!Service.source_candidate_join_backing_ready(session, capture.key, *backing));
						Service.unlock(
							*session.gate,
							#code {
								Service.free_source_candidate_join_backing(*backing, Service.owner_allocator(session));
							}
						);
						#if gate_check {
							session.faults.source_candidate_join_allocation_hook = reject_source_join_after_gate_probe;
							session.faults.source_candidate_join_allocation_data = *gate_probe;
							ok, backing = Service.prepare_source_candidate_join_backing(session, capture.key, hold_gate_for_test = hold_gate);
						} else {
							ok, backing = Service.prepare_source_candidate_join_backing(session, capture.key);
						}
					}

					session.faults.source_candidate_join_allocation_hook = null;
					session.faults.source_candidate_join_allocation_data = null;
					#if gate_check {
						assert(!ok && gate_probe.callbacks == gate_probe.reject_at && gate_probe.progress == !hold_gate);
						assert(!backing.operations.data && !backing.ready.data);
						gate_cases += 1;
					} else {
						assert(ok == !fail_at && probe.allocations == (ifx fail_at then fail_at else allocations));
						if allocations {
							assert(probe.gate_progress && probe.job.ok && probe.source_active_admissions == 1);
							assert(probe.waiter_ledger.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] == before.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] + 1);
						}
					}

					assert(session.identities.operation_counter.next == identities.operation_counter.next);
					assert(session.identities.world_counter.next == identities.world_counter.next);
					assert(session.provider.frontier_counter.next == frontier_next && session.worlds.count == worlds);
					if race != .PUBLISHED {
						assert(world.references == references);
						assert(world.members[0].source.references == source_references);
						assert(session.ledger.live[Service.Limit_Name.LIVE_HANDLES] == before.live[Service.Limit_Name.LIVE_HANDLES]);
						assert(session.ledger.live[Service.Limit_Name.IN_FLIGHT_OPERATIONS] == before.live[Service.Limit_Name.IN_FLIGHT_OPERATIONS]);
						assert(session.ready.data == ready.data && session.ready.count == ready.count);
						expected_ready := ifx race == .READY_CAPACITY then ready.count else ready.allocated;
						assert(session.ready.allocated == expected_ready);
						assert(session.optional_ready.data == optional_ready.data && session.optional_ready.count == optional_ready.count);
						if task {
							assert(task.operations.data == operations.data && task.operations.count == operations.count);
							expected_operations := ifx race == .OPERATIONS_CAPACITY then operations.count else operations.allocated;
							assert(task.operations.allocated == expected_operations);
							assert(task.optional == (scenario == .OPTIONAL));
						}
					}

					if ok {
						if unused {
							if cleanup == .UNUSED_OPERATIONS {
								assert(operations_capacity > task.operations.count);
								task.operations.allocated = operations_capacity;
							} else {
								assert(ready_capacity > session.ready.count);
								session.ready.allocated = ready_capacity;
							}
						}

						assert(Service.source_candidate_join_backing_ready(session, capture.key, *backing));
						if race == .PUBLISHED {
							assert(world.state == .PUBLISHED && backing.operations.data && backing.ready.data);
							published_probe := Registration_Probe.{fail_at = 1};
							session.faults.source_candidate_join_allocation_hook = registration_allocation_probe;
							session.faults.source_candidate_join_allocation_data = *published_probe;
							published_ok, published_backing := Service.prepare_source_candidate_join_backing(session, capture.key);
							session.faults.source_candidate_join_allocation_hook = null;
							session.faults.source_candidate_join_allocation_data = null;
							assert(published_ok && !published_probe.allocations);
							assert(!published_backing.task && !published_backing.operations.data && !published_backing.ready.data);
						}

						if task && race != .PUBLISHED {
							backing.task = null;
							assert(!Service.source_candidate_join_backing_ready(session, capture.key, *backing));
							backing.task = task;
						}

						assert(Service.take(session, .LIVE_HANDLES, .IN_FLIGHT_OPERATIONS));
						issued, identity := Service.issue_operation(*session.identities);
						assert(issued);
						operation := New(Service.Operation);
						operation.* = .{identity = identity, kind = .UPDATE};
						operation.update_data.frontier = world.frontier;
						operation.update_data.documents = array_copy(original.update_data.documents);
						array_add(*session.operations, operation);
						joined = Service.register(session, .TICKET, .{operation = operation}, allow_unprepared = true);
						operation.registrations += 1;
						Service.with_lock(
							*allocation_ledger.gate,
							#code {
								allocation_ledger.reject_allocations = true;
							}
						);
						Service.start_candidate(session, operation, *capture, prepared_join = *backing);
						Service.with_lock(
							*allocation_ledger.gate,
							#code {
								allocation_ledger.reject_allocations = false;
							}
						);
						assert(operation.world == world && session.worlds.count == worlds);
						assert(session.identities.world_counter.next == identities.world_counter.next);
						if task && race != .PUBLISHED {
							assert(task.operations.count == operations.count + 1 && task.operations[operations.count] == operation);
							assert(!task.optional);
							if scenario == .OPTIONAL {
								assert(session.ready.count == ready.count + 1 && session.ready[ready.count] == task);
								assert(session.optional_ready.count == optional_ready.count - 1);
							}
						}
					}
				}
			);

			Service.free_source_candidate_join_backing(*backing, Service.owner_allocator(session));
			Service.free_source_candidate_capture(*capture, Service.owner_allocator(session));
			if cleanup != .NONE {
				assert(cleanup_probe.memory && !cleanup_probe.allocation_pending && cleanup_probe.frees == 1);
				assert(cleanup_probe.allocations == (ifx fail_at then fail_at else allocations));
				if control == 1 {
					assert(!cleanup_probe.callbacks && !cleanup_probe.gate_progress && !cleanup_probe.allocated && !cleanup_probe.mutated);
				} else {
					assert(cleanup_probe.callbacks == 1 && cleanup_probe.gate_progress && cleanup_probe.readable);
					assert(cleanup_probe.allocated && cleanup_probe.mutated && cleanup_probe.active_admissions == 1);
					assert(cleanup_probe.heap_blocked == cleanup_probe.hold_heap_gate);
					assert(cleanup_probe.source_readable && cleanup_probe.source_references == cleanup_source_references);
					assert(cleanup_probe.ledger.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] == cleanup_ledger.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] + 1);
					joined_charge := (replaced || unused || race == .PUBLISHED).(s64);
					assert(cleanup_probe.ledger.live[Service.Limit_Name.LIVE_HANDLES] == cleanup_ledger.live[Service.Limit_Name.LIVE_HANDLES] + joined_charge);
				}

				Service.with_lock(
					*allocation_ledger.gate,
					#code {
						assert(allocation_ledger.pool_cleanup != *cleanup_probe);
					}
				);
				if cleanup_probe.hold_heap_gate {
					destroy(*cleanup_probe.heap_entered);
				}
			}

			#if gate_check {
				assert(thread_is_done(*gate_probe.thread, 10_000));
				thread_deinit(*gate_probe.thread);
				destroy(*gate_probe.completed);
			}

			Service.with_lock(
				*session.gate,
				#code {
					session.active_admissions -= 1;
					Service.give(session, .CONCURRENT_ACQUISITIONS);
				}
			);
			if race != .PUBLISHED {
				Service.resume_pause(session, .SELECTED);
			}

			observation := await(fixture, target);
			assert(observation.update.kind == .PUBLISHED);
			Service.free_observation(*observation);
			if joined.owner_token {
				observation = await(fixture, joined);
				assert(observation.update.kind == .PUBLISHED);
				Service.free_observation(*observation);
				release(fixture, joined);
			}

			assert(Service.read_world(fixture.host.service, retained));
			if cleanup != .NONE {
				Service.with_lock(
					*session.gate,
					#code {
						assert(cleanup_probe.source.references == cleanup_source_references);
						assert(Service.bytes_equal(cleanup_probe.source.bytes, xx "answer :: 77;"));
						assert(!session.active_admissions);
						assert(session.ledger.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] == cleanup_ledger.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS]);
						assert(session.ledger.live[Service.Limit_Name.LIVE_HANDLES] == cleanup_ledger.live[Service.Limit_Name.LIVE_HANDLES]);
					}
				);
			}

			if scenario == .REQUIRED || scenario == .OPTIONAL {
				release(fixture, target);
			}

			release(fixture, running);
			release(fixture, retained);
			release(fixture, accepted.ticket);
			free(accepted.frontier.data);
			free_records(probe.job.records);
			close(fixture);
		}
	}

	print(
		"X5 checked source candidate prepared join rejection/promotion/publication (direct = %, race = %, cleanup = %, control = %) \e[92mPASS\e[0m\n",
		direct,
		race,
		cleanup,
		control
	);
}

test_analysis_candidate_join :: (
	direct := false,
	race: Source_Candidate_Join_Race = .NONE,
	cleanup: Source_Candidate_Join_Cleanup = .NONE,
	control: s64 = 0,
	combined := false,
	receipt := false,
	callback: Output_Action = .NONE
) {
	assert(control >= 0 && control <= 2 && !(direct && control == 2));
	assert(cleanup == .NONE || !receipt && callback == .NONE);
	assert(!receipt || combined && race == .NONE);
	assert(callback == .NONE || combined && !receipt && race == .NONE);
	replaced := cleanup == .REPLACED_OPERATIONS || cleanup == .REPLACED_READY;
	unused := cleanup == .UNUSED_OPERATIONS || cleanup == .UNUSED_READY;
	if cleanup == .RETRY_OPERATIONS {
		race = .READY_CAPACITY;
	} else if cleanup == .RETRY_READY {
		race = .OPERATIONS_CAPACITY;
	} else if cleanup == .PUBLISHED_OPERATIONS || cleanup == .PUBLISHED_READY {
		race = .PUBLISHED;
	}

	for Source_Candidate_Join_Case.[.REQUIRED, .OPTIONAL, .RUNNING, .PUBLISHED] {
		scenario := it;
		if (race != .NONE || cleanup != .NONE || callback != .NONE) && scenario != .OPTIONAL {
			continue;
		}


		allocations := ifx race == .OPERATIONS_CAPACITY || race == .READY_CAPACITY
			then 3
			else ifx scenario == .OPTIONAL
				then 2
				else ifx scenario == .PUBLISHED
					then 0
					else 1;
		if combined {
			allocations += 19 + (scenario == .PUBLISHED).(s64) * 3;
		}

		for 0..allocations {
			if callback != .NONE && it && it != allocations {
				continue;
			}


			if receipt && it {
				continue;
			}


			if cleanup != .NONE && it {
				continue;
			}


			fail_at := ifx cleanup == .PARTIAL_OPERATIONS
				then 2 + (ifx combined then 19 else 0)
				else it;
			if race != .NONE && fail_at && (!combined || race == .PUBLISHED || fail_at <= 20) {
				continue;
			}


			fixture := open("X5-analysis-candidate-join");
			session := fixture.session;
			batch := Service.begin_batch(fixture.host);
			for string.["a.jai", "b.jai"] {
				assert(Service.set_overlay(*batch, it, "answer :: 77;"));
			}

			seeded, seed := Service.submit_batch(*batch);
			assert(seeded);
			retained := world_of(fixture, seed.ticket);
			Service.arm_pause(session, .SELECTED);
			running := analysis(fixture, "a.jai");
			assert(Service.await_pause(session, .SELECTED));
			target := ifx scenario == .RUNNING
				then running
				else ifx scenario == .PUBLISHED
					then seed.ticket
					else analysis(fixture, "b.jai");
			if scenario == .OPTIONAL {
				demote_for_test(fixture, target);
			}

			held: [..]Service.Handle(.WORLD);
			if combined {
				while true {
					room: bool;
					Service.with_lock(
						*session.gate,
						#code {
							room = !!session.registry.free_slots.count || session.registry.slots.count < session.registry.slots.allocated;
						}
					);

					if !room {
						break;
					}


					retained_ok, duplicate := Service.retain(fixture.host.service, retained);
					assert(retained_ok);
					array_add(*held, duplicate);
				}
			}

			_, description := Service.describe_session(fixture.host.service, fixture.host.session);
			probe := Registration_Probe.{
				fail_at = fail_at,
				job_at = ifx callback != .NONE then allocations else 1,
				direct = direct,
				track_source = true,
				job = .{drain = .{fixture = fixture}, action = ifx callback != .NONE then callback else .REJECT_ACTIVE_RELEASE},
			};
			race_probe := Source_Candidate_Join_Probe.{
				probe = *probe,
				join_at = ifx combined then 20 else 1,
				target = target,
				race = race,
			};
			cleanup_probe := Pool_Cleanup_Probe.{
				fixture = fixture,
				world = retained,
				source_bytes = xx "answer :: 77;",
				capture_at = ifx replaced
					then 0
					else ifx cleanup == .UNUSED_READY || cleanup == .PUBLISHED_READY
						then 2
						else 1,
				direct = direct,
				suppress_callback = control == 1,
				hold_heap_gate = control == 2,
				allocate = true,
				mutate = true,
			};
			if cleanup != .NONE {
				race_probe.cleanup = *cleanup_probe;
				probe.cleanup = *cleanup_probe;
				if cleanup_probe.hold_heap_gate {
					init(*cleanup_probe.heap_entered);
				}
			}

			request := Service.Analysis_Request.{version = Service.INTERFACE_VERSION, expected_frontier = description.accepted_frontier};
			world: *Service.World;
			task: *Service.Task;
			operations: [..]*Service.Operation;
			ready: [..]*Service.Task;
			optional_count: s64;
			worlds: s64;
			operation_count: s64;
			registrations: s64;
			free_slots: s64;
			slots: []Service.Registration_Slot;
			frontier_next: u64;
			identities: Service.Session_Identities;
			before: Service.Resource_Ledger;
			references: s64;
			second_source: *Service.Source_Backing;
			second_references: s64;
			Service.with_lock(
				*session.gate,
				#code {
					world = session.registrations[target.slot].operation.world;
					request.documents = session.registrations[target.slot].operation.update_data.documents;
					task = Service.find_candidate_task(session, world);
					if task {
						push_allocator(Service.owner_allocator(session));
						array_reserve(*task.operations, task.operations.count + 1);
						if cleanup == .UNUSED_OPERATIONS {
							race_probe.restore_operations_capacity = task.operations.allocated;
						}

						if race != .OPERATIONS_CAPACITY {
							task.operations.allocated = task.operations.count;
						}

						operations = task.operations;
					}

					if scenario == .OPTIONAL {
						push_allocator(Service.owner_allocator(session));
						array_reserve(*session.ready, session.ready.count + 1);
						if cleanup == .UNUSED_READY {
							race_probe.restore_ready_capacity = session.ready.allocated;
						}

						if race != .READY_CAPACITY {
							session.ready.allocated = session.ready.count;
						}
					}

					ready = session.ready;
					optional_count = session.optional_ready.count;
					worlds = session.worlds.count;
					identities = session.identities;
					before = session.ledger;
					references = world.members[0].source.references;
					if world.members.count > 1 {
						second_source = world.members[1].source;
						second_references = second_source.references;
					}

					operation_count = session.operations.count;
					registrations = session.registrations.count;
					free_slots = session.registry.free_slots.count;
					slots = array_copy(session.registry.slots);
					frontier_next = session.provider.frontier_counter.next;
					if combined {
						assert(!Service.registration_backing_ready(session));
						assert(session.registrations.count == session.registry.slots.count);
						assert(session.registrations.allocated == session.registrations.count);
						session.operations.allocated = session.operations.count;
						session.faults.source_update_allocation_hook = registration_allocation_probe;
						session.faults.source_update_allocation_data = *probe;
						session.faults.registration_allocation_hook = registration_allocation_probe;
						session.faults.registration_allocation_data = *probe;
						session.faults.source_operation_allocation_hook = registration_allocation_probe;
						session.faults.source_operation_allocation_data = *probe;
						session.faults.source_candidate_capture_allocation_hook = registration_allocation_probe;
						session.faults.source_candidate_capture_allocation_data = *probe;
						session.faults.source_candidate_world_allocation_hook = registration_allocation_probe;
						session.faults.source_candidate_world_allocation_data = *probe;
						session.faults.source_candidate_task_allocation_hook = registration_allocation_probe;
						session.faults.source_candidate_task_allocation_data = *probe;
					}

					probe.track_source_backing = world.members[0].source;
					race_probe.task = task;
					cleanup_probe.source = world.members[0].source;
					if replaced {
						memory := ifx cleanup == .REPLACED_OPERATIONS
							then task.operations.data.(*void)
							else session.ready.data.(*void);
						cleanup_probe.memory = memory.(*u8) - size_of(Service.Owned_Allocation);
						Service.with_lock(
							*allocation_ledger.gate,
							#code {
								assert(!allocation_ledger.pool_cleanup && table_contains(*allocation_ledger.sizes, cleanup_probe.memory));
								allocation_ledger.pool_cleanup = *cleanup_probe;
							}
						);
					}

					session.faults.source_candidate_join_allocation_hook = source_candidate_join_race_probe;
					session.faults.source_candidate_join_allocation_data = *race_probe;
				}
			);
			output_probe := Output_Probe.{fail_at = ifx receipt then 1};
			allocator := open_output_probe(*output_probe);
			ok, accepted, error := Service.request_analysis(fixture.host.service, fixture.host.session, request,, allocator);
			private_allocations := 5 + xx (scenario == .PUBLISHED);
			before_output := combined && fail_at && fail_at <= private_allocations;
			quota := callback == .TAKE_RETAIN_CAPACITY || callback == .TAKE_OPERATION_CAPACITY;
			rejected := receipt || fail_at || quota || callback == .EXHAUST_OPERATION_COUNTER;
			assert(ok == !rejected && output_probe.allocations == (ifx before_output then 0 else 1));
			expected_allocations := ifx receipt then private_allocations else ifx fail_at then fail_at else allocations;
			assert(probe.allocations == expected_allocations);
			if allocations {
				assert(probe.gate_progress && probe.job.ok && !probe.source_active_admissions);
				assert(probe.source_references == references + xx (!combined || callback != .NONE));
			}

			if cleanup != .NONE {
				assert(cleanup_probe.memory && !cleanup_probe.allocation_pending && cleanup_probe.frees == 1);
				assert(cleanup_probe.allocations == expected_allocations - (ifx combined then 19 else 0));
				if control == 1 {
					assert(!cleanup_probe.callbacks && !cleanup_probe.gate_progress && !cleanup_probe.allocated && !cleanup_probe.mutated);
				} else {
					assert(cleanup_probe.callbacks == 1 && cleanup_probe.gate_progress && cleanup_probe.readable);
					assert(cleanup_probe.allocated && cleanup_probe.mutated && !cleanup_probe.active_admissions);
					assert(cleanup_probe.heap_blocked == cleanup_probe.hold_heap_gate);
					assert(cleanup_probe.source_readable && cleanup_probe.source_references == references + 1);
					charge := (replaced || unused || race == .PUBLISHED).(s64);
					assert(cleanup_probe.ledger.live[Service.Limit_Name.LIVE_HANDLES] == before.live[Service.Limit_Name.LIVE_HANDLES] + charge);
					assert(cleanup_probe.ledger.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] == before.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS]);
				}

				Service.with_lock(
					*allocation_ledger.gate,
					#code {
						assert(allocation_ledger.pool_cleanup != *cleanup_probe);
					}
				);
				if cleanup_probe.hold_heap_gate {
					destroy(*cleanup_probe.heap_entered);
				}
			}

			expected_identities := ifx callback != .NONE then probe.callback_identities else identities;
			Service.with_lock(
				*session.gate,
				#code {
					session.faults.source_candidate_join_allocation_hook = null;
					session.faults.source_candidate_join_allocation_data = null;
					if combined {
						session.faults.source_update_allocation_hook = null;
						session.faults.source_update_allocation_data = null;
						session.faults.registration_allocation_hook = null;
						session.faults.registration_allocation_data = null;
						session.faults.source_operation_allocation_hook = null;
						session.faults.source_operation_allocation_data = null;
						session.faults.source_candidate_capture_allocation_hook = null;
						session.faults.source_candidate_capture_allocation_data = null;
						session.faults.source_candidate_world_allocation_hook = null;
						session.faults.source_candidate_world_allocation_data = null;
						session.faults.source_candidate_task_allocation_hook = null;
						session.faults.source_candidate_task_allocation_data = null;
					}

					assert(session.identities.operation_counter.next == expected_identities.operation_counter.next + xx ok);
					assert(session.identities.world_counter.next == expected_identities.world_counter.next && session.worlds.count == worlds);
					assert(world.members[0].source.references == references);
					if second_source {
						assert(second_source.references == second_references);
					}

					if combined {
						assert(session.operations.count == operation_count + xx ok);
						assert(session.provider.frontier_counter.next == frontier_next);
						assert(Service.bytes_equal(session.provider.accepted_frontier, request.expected_frontier));
					}

					if ok {
						assert(session.registrations[accepted.ticket.slot].operation.world == world);
					} else {
						assert(error.code == .ADMISSION_DENIED);
						if quota && !fail_at {
							limit := ifx callback == .TAKE_RETAIN_CAPACITY then Service.Limit_Name.LIVE_HANDLES else .IN_FLIGHT_OPERATIONS;
							assert(error.admission.kind == .LIMIT && error.admission.limit == limit);
						} else {
							assert(error.admission.kind == .RESOURCE_EXHAUSTED);
						}

						assert(!accepted.ticket.owner_token && !accepted.frontier.count);
						if task {
							assert(task.operations.data == operations.data && task.operations.count == operations.count);
						}

						assert(session.ready.data == ready.data && session.ready.count == ready.count);
						if combined {
							registration_prepared := !receipt && (!fail_at || fail_at > private_allocations + 3);
							assert(session.registrations.count == registrations + xx registration_prepared);
							cleanup_mutation := cleanup != .NONE && control != 1;
							assert(session.registry.slots.count == slots.count + xx cleanup_mutation);
							assert(session.registry.free_slots.count == free_slots + xx cleanup_mutation);
							for slots {
								current := session.registry.slots[it_index];
								assert(current.live == it.live && current.generation == it.generation && current.kind == it.kind);
							}
						}

						for before.live {
							assert(session.ledger.live[it_index] == it && session.ledger.reserved[it_index] == before.reserved[it_index]);
						}
					}

					if task && race != .PUBLISHED {
						assert(task.operations.count == operations.count + xx ok);
						assert(task.optional == (scenario == .OPTIONAL && !ok));
						assert(session.ready.count == ready.count + xx (ok && scenario == .OPTIONAL));
						assert(session.optional_ready.count == optional_count - xx (ok && scenario == .OPTIONAL));
					}

					if callback == .EXHAUST_OPERATION_COUNTER {
						session.identities.operation_counter.next = identities.operation_counter.next;
					}

					if callback == .EXHAUST_WORLD_COUNTER {
						session.identities.world_counter.next = identities.world_counter.next;
					}
				}
			);
			if race != .PUBLISHED {
				Service.resume_pause(session, .SELECTED);
			}

			observation := await(fixture, target);
			assert(observation.update.kind == .PUBLISHED);
			Service.free_observation(*observation);
			if ok {
				observation = await(fixture, accepted.ticket);
				assert(observation.update.kind == .PUBLISHED);
				Service.free_observation(*observation);
				release(fixture, accepted.ticket);
			}

			assert(Service.read_world(fixture.host.service, retained));
			if scenario == .REQUIRED || scenario == .OPTIONAL {
				release(fixture, target);
			}

			release(fixture, running);
			for held {
				release(fixture, it);
			}

			array_free(held);
			release(fixture, retained);
			release(fixture, seed.ticket);
			free(seed.frontier.data);
			free(accepted.frontier.data,, allocator);
			free(error.path.data,, allocator);
			free(error.document.data,, allocator);
			free(slots.data);
			close_output_probe(*output_probe);
			Service.free_description(*description);
			close(fixture);
		}
	}

	print(
		#run join(
			"X5 analysis candidate checked joins/promotion/publication",
			" (direct %, race %, cleanup %, control %, combined %, receipt %, callback %) \e[92mPASS\e[0m\n"
		),
		direct,
		race,
		cleanup,
		control,
		combined,
		receipt,
		callback
	);
}

test_source_candidate_join_backing :: () {
	probe: Output_Probe;
	allocator := open_output_probe(*probe);
	for s64.[0, 8] {
		operations_capacity := it;
		for s64.[0, 8] {
			ready_capacity := it;
			allocations := (!!operations_capacity).(s64) + xx !!ready_capacity;
			for 1..allocations + 1 {
				probe.fail_at = it;
				probe.allocations = 0;
				ok, backing := Service.try_source_candidate_join_backing(operations_capacity, ready_capacity, allocator);
				assert(ok == (it > allocations) && probe.allocations == min(it, allocations));
				if ok {
					assert(backing.operations.count == operations_capacity && backing.ready.count == ready_capacity);
				}

				Service.free_source_candidate_join_backing(*backing, allocator);
				assert(!probe.backing.live_bytes);
			}
		}
	}

	probe.allocations = 0;
	ok, backing := Service.try_source_candidate_join_backing(-1, 0, allocator);
	assert(!ok && !probe.allocations && !backing.task);
	ok, backing = Service.try_source_candidate_join_backing(0, -1, allocator);
	assert(!ok && !probe.allocations && !backing.task);
	close_output_probe(*probe);
	print("X5 checked source candidate join backing rejection cleanup \e[92mPASS\e[0m\n");
}

test_source_candidate_task_backing :: () {
	probe: Output_Probe;
	allocator := open_output_probe(*probe);
	identity: Service.Session_ID = xx "candidate-task-test";
	world: Service.World_ID = xx "candidate-world-test";
	expected := Service.make_key("execution-task", identity.([]u8), world.([]u8), xx "PARSE_INDEX",, temp);
	replacement: Service.World_ID = xx "candidate-world-last";
	replaced := Service.make_key("execution-task", identity.([]u8), replacement.([]u8), xx "PARSE_INDEX",, temp);
	assert(replacement.count == world.count);
	for s64.[0, 8] {
		tasks_capacity := it;
		for s64.[0, 8] {
			ready_capacity := it;
			allocations := 3 + xx !!tasks_capacity + xx !!ready_capacity;
			for 1..allocations + 1 {
				probe.fail_at = it;
				probe.allocations = 0;
				ok, backing := Service.try_source_candidate_task_backing(identity, world, tasks_capacity, ready_capacity, allocator);
				assert(ok == (it > allocations) && probe.allocations == min(it, allocations));
				if ok {
					assert(backing.task && backing.operations.count == 1);
					assert(backing.tasks.count == tasks_capacity && backing.ready.count == ready_capacity);
					assert(Service.bytes_equal(backing.key, expected));
					Service.set_source_candidate_task_world(*backing, replacement);
					assert(Service.bytes_equal(backing.key, replaced));
				}

				Service.free_source_candidate_task_backing(*backing, allocator);
				assert(!probe.backing.live_bytes);
			}
		}
	}

	probe.allocations = 0;
	ok, backing := Service.try_source_candidate_task_backing(identity, world, -1, 0, allocator);
	assert(!ok && !probe.allocations && !backing.task);
	ok, backing = Service.try_source_candidate_task_backing(identity, world, 0, -1, allocator);
	assert(!ok && !probe.allocations && !backing.task);
	close_output_probe(*probe);
	print("X5 checked source candidate task/key/operation/queue backing rejection cleanup \e[92mPASS\e[0m\n");
}

test_source_candidate_world_backing :: () {
	probe: Output_Probe;
	allocator := open_output_probe(*probe);
	identity: Service.Session_ID = xx "candidate-world-test";
	token: [8]u8;
	expected := Service.make_key("world", identity.([]u8), token,, temp);
	for s64.[0, 8] {
		capacity := it;
		allocations := 2 + xx !!capacity;
		for 1..allocations + 1 {
			probe.fail_at = it;
			probe.allocations = 0;
			ok, backing := Service.try_source_candidate_world_backing(identity, capacity, allocator);
			assert(ok == (it > allocations) && probe.allocations == min(it, allocations));
			if ok {
				assert(backing.world && !backing.world.references);
				assert(backing.worlds.count == capacity);
				assert(Service.bytes_equal(backing.identity, expected));
			}

			Service.free_source_candidate_world_backing(*backing, allocator);
			assert(!probe.backing.live_bytes);
		}
	}

	probe.allocations = 0;
	ok, backing := Service.try_source_candidate_world_backing(identity, -1, allocator);
	assert(!ok && !probe.allocations && !backing.world);
	close_output_probe(*probe);
	print("X5 checked source candidate world backing/rejection/canonical identity \e[92mPASS\e[0m\n");
}

test_source_candidate_capture :: () {
	test := prepared_retain(.WORLD, .ARRAYS);
	fixture := test.drain.fixture;
	probe: Output_Probe;
	allocator := open_output_probe(*probe);
	Service.with_lock(
		*fixture.session.gate,
		#code {
			world := fixture.session.head;
			assert(world && world.members.count == 1);
			documents := ([]u8).[world.members[0].document];
			source := world.members[0].source;
			references := source.references;
			for 1..7 {
				probe.fail_at = it;
				probe.allocations = 0;
				ok, capture := Service.try_source_candidate_capture(
					fixture.session.provider,
					fixture.session.identities.session,
					world.frontier,
					documents,
					allocator
				);

				assert(ok == (it == 7) && probe.allocations == min(it, 6));
				assert(source.references == references);
				if ok {
					assert(capture.capturable && capture.members.count == 1);
					assert(capture.members[0].source == source);
					assert(capture.members[0].filename == world.members[0].filename);
					assert(Service.bytes_equal(capture.key, world.capture_key));
					assert(capture.consistency.kind == world.consistency.kind);
				}

				Service.free_source_candidate_capture(*capture, allocator);
				assert(!probe.backing.live_bytes);
			}
		}
	);

	utf16_units := u8.[0x41, 0x00, 0xE9, 0x00, 0x3D, 0xD8, 0x00, 0xDE];
	utf8_spelling := u8.[0x41, 0xC3, 0xA9, 0xF0, 0x9F, 0x98, 0x80];
	paths := Service.Path_Value.[
		.{encoding = .POSIX_BYTES, code_units = xx "path.jai"},
		.{encoding = .WINDOWS_UTF16LE, code_units = utf16_units},
	];

	expected := ([]u8).[
		xx "path.jai",
		utf8_spelling,
	];

	for paths {
		path := it;
		spelling := expected[it_index];
		for 1..2 {
			probe.fail_at = it;
			probe.allocations = 0;
			ok, filename := Service.try_path_spelling(path, allocator);
			assert(ok == (it == 2) && probe.allocations == 1);
			if ok {
				assert(
					Service.bytes_equal(filename.([]u8), spelling),
					"Path spelling mismatch for %: actual count %, expected count %.",
					path.encoding,
					filename.count,
					spelling.count
				);
			}

			free(filename.data,, allocator);
			assert(!probe.backing.live_bytes);
		}
	}

	close_output_probe(*probe);
	finish_retain(test);
	print("X5 checked source candidate member/key capture/rejection cleanup \e[92mPASS\e[0m\n");
}

source_candidate_world_capacity_probe :: (size: s64, data: *void) -> bool {
	allowed := registration_allocation_probe(size, data);
	probe := data.(*Registration_Probe);
	if probe.allocations == 1 {
		session := probe.job.drain.fixture.session;
		Service.with_lock(
			*session.gate,
			#code {
				session.worlds.allocated = session.worlds.count;
			}
		);
	}

	return allowed;
}

source_candidate_task_capacity_probe :: (size: s64, data: *void) -> bool {
	allowed := registration_allocation_probe(size, data);
	probe := data.(*Registration_Probe);
	if probe.allocations == 1 {
		session := probe.job.drain.fixture.session;
		Service.with_lock(
			*session.gate,
			#code {
				if probe.ready_capacity_control {
					session.ready.allocated = session.ready.count;
				} else {
					session.tasks.allocated = session.tasks.count;
				}
			}
		);
	}

	return allowed;
}

Source_Candidate_Cleanup_Kind :: enum {
	CAPTURE;
	WORLD;
	TASK;
}

Source_Candidate_Cleanup_Case :: enum {
	RECEIPT_REJECT;
	PARTIAL_REJECT;
	RETRY_DISCARD;
	REPLACED_LIST;
	UNUSED_LIST;
}

test_source_candidate_discard_cleanup :: (scenario: Source_Candidate_Cleanup_Case = .RECEIPT_REJECT, control: s64 = 0) {
	assert(control >= 0 && control <= 2);
	retry := scenario == .RETRY_DISCARD;
	partial := scenario == .PARTIAL_REJECT;
	replaced := scenario == .REPLACED_LIST;
	unused := scenario == .UNUSED_LIST;
	accepted_case := retry || replaced || unused;
	for Source_Candidate_Cleanup_Kind.[.CAPTURE, .WORLD, .TASK] {
		kind := it;
		allocations := ifx kind == .CAPTURE
			then 6
			else ifx kind == .WORLD
				then 3
				else 5;
		for 1..allocations {
			capture_at := it;
			if (replaced || unused) && !(kind == .WORLD && capture_at == 3 || kind == .TASK && capture_at >= 4) {
				continue;
			}


			if partial && capture_at == allocations {
				continue;
			}


			for bool.[false, true] {
				direct := it;
				if control == 2 && direct {
					continue;
				}


				test := prepared_retain(.WORLD, .ARRAYS);
				fixture := test.drain.fixture;
				batch := Service.begin_batch(fixture.host);
				assert(Service.set_overlay(*batch, "a.jai", "answer :: 77;"));
				probe := Pool_Cleanup_Probe.{
					fixture = fixture,
					world = test.drain.world,
					source_bytes = xx "answer :: 42;",
					capture_at = ifx replaced
						then 0
						else capture_at,
					reject_at = ifx partial
						then capture_at + 1
						else 0,
					direct = direct,
					suppress_callback = control == 1,
					hold_heap_gate = control == 2,
					allocate = true,
					mutate = true,
				};
				if probe.hold_heap_gate {
					init(*probe.heap_entered);
				}

				output_probe := Output_Probe.{
					fail_at = ifx scenario == .RECEIPT_REJECT
						then 1
						else 0,
					direct = direct,
					job = .{
						drain = test.drain,
						action = ifx retry
							then .FILL_REGISTRATION_CAPACITY
							else .NONE
					},
				};
				allocator := open_output_probe(*output_probe);
				before: Service.Resource_Ledger;
				identities: Service.Session_Identities;
				frontier_next: u64;
				source_references: s64;
				Service.with_lock(
					*fixture.session.gate,
					#code {
						before = fixture.session.ledger;
						identities = fixture.session.identities;
						frontier_next = fixture.session.provider.frontier_counter.next;
						probe.source = Service.find_document(fixture.session.provider, batch.events[0].document).overlay.source;
						source_references = probe.source.references;
						if replaced || unused {
							memory: *void;
							if kind == .WORLD {
								memory = fixture.session.worlds.data;
								output_probe.job.source_capacity = fixture.session.worlds.allocated;
								output_probe.job.action = ifx unused
									then .SPARE_SOURCE_WORLD_CAPACITY
									else .NONE;
								assert(fixture.session.worlds.count < fixture.session.worlds.allocated);
							} else if capture_at == 4 {
								memory = fixture.session.tasks.data;
								output_probe.job.source_capacity = fixture.session.tasks.allocated;
								output_probe.job.action = ifx unused
									then .SPARE_SOURCE_TASK_CAPACITY
									else .NONE;
								assert(fixture.session.tasks.count < fixture.session.tasks.allocated);
							} else {
								memory = fixture.session.ready.data;
								output_probe.job.source_capacity = fixture.session.ready.allocated;
								output_probe.job.action = ifx unused
									then .SPARE_SOURCE_READY_CAPACITY
									else .NONE;
								assert(fixture.session.ready.count < fixture.session.ready.allocated);
							}

							if replaced {
								probe.memory = memory.(*u8) - size_of(Service.Owned_Allocation);
							}
						}

						fixture.session.worlds.allocated = fixture.session.worlds.count;
						fixture.session.tasks.allocated = fixture.session.tasks.count;
						fixture.session.ready.allocated = fixture.session.ready.count;
						if kind == {
							case .CAPTURE;
								fixture.session.faults.source_candidate_capture_allocation_hook = storage_cleanup_allocation_probe;
								fixture.session.faults.source_candidate_capture_allocation_data = *probe;
							case .WORLD;
								fixture.session.faults.source_candidate_world_allocation_hook = storage_cleanup_allocation_probe;
								fixture.session.faults.source_candidate_world_allocation_data = *probe;
							case .TASK;
								fixture.session.faults.source_candidate_task_allocation_hook = storage_cleanup_allocation_probe;
								fixture.session.faults.source_candidate_task_allocation_data = *probe;
						}
					}
				);

				if replaced {
					Service.with_lock(
						*allocation_ledger.gate,
						#code {
							assert(!allocation_ledger.pool_cleanup && table_contains(*allocation_ledger.sizes, probe.memory));
							allocation_ledger.pool_cleanup = *probe;
						}
					);
				}

				ok, accepted, error := Service.submit_source_batch(
					fixture.host.service,
					fixture.host.session,
					receipt_source_batch(batch)
					,, allocator
				);
				assert(ok == accepted_case);
				if !ok {
					assert(!accepted.ticket.owner_token && !accepted.frontier.count);
					assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
				}

				assert(output_probe.allocations == (ifx partial then 0 else ifx retry then 2 else 1));
				expected_allocations := ifx partial then capture_at + 1 else ifx retry then allocations * 2 else allocations;
				assert(probe.allocations == expected_allocations);
				assert(probe.memory && !probe.allocation_pending && probe.frees == 1);
				if control == 1 {
					assert(!probe.callbacks && !probe.gate_progress && !probe.allocated && !probe.mutated);
				} else {
					assert(probe.callbacks == 1 && probe.gate_progress && probe.readable && probe.allocated && probe.mutated);
					assert(probe.active_admissions == 1 && probe.heap_blocked == probe.hold_heap_gate);
					early := kind == .CAPTURE && (capture_at == 2 || capture_at == 4 || capture_at == 5);
					private_charge := (partial || early).(s64);
					if retry && !early {
						private_charge += output_probe.job.competing_worlds.count;
					} else if replaced || unused {
						private_charge += 1;
					}

					assert(probe.source_readable && probe.source_references == source_references);
					assert(probe.ledger.live[Service.Limit_Name.LIVE_HANDLES] == before.live[Service.Limit_Name.LIVE_HANDLES] + private_charge);
					assert(probe.ledger.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] == before.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] + 1);
				}

				Service.with_lock(
					*allocation_ledger.gate,
					#code {
						assert(allocation_ledger.pool_cleanup != *probe);
					}
				);
				Service.with_lock(
					*fixture.session.gate,
					#code {
						fixture.session.faults.source_candidate_capture_allocation_hook = null;
						fixture.session.faults.source_candidate_capture_allocation_data = null;
						fixture.session.faults.source_candidate_world_allocation_hook = null;
						fixture.session.faults.source_candidate_world_allocation_data = null;
						fixture.session.faults.source_candidate_task_allocation_hook = null;
						fixture.session.faults.source_candidate_task_allocation_data = null;
						assert(!fixture.session.active_admissions);
						assert(probe.source.references == source_references - xx ok);
						assert(Service.bytes_equal(probe.source.bytes, xx "answer :: 42;"));
						assert(fixture.session.identities.operation_counter.next == identities.operation_counter.next + xx ok);
						assert(fixture.session.identities.world_counter.next == identities.world_counter.next + xx ok);
						assert(fixture.session.provider.frontier_counter.next == frontier_next + xx ok);
						assert(fixture.session.ledger.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] == before.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS]);
						if !ok {
							assert(Service.bytes_equal(fixture.session.provider.accepted_frontier, batch.description.accepted_frontier));
						}
					}
				);

				assert(Service.read_world(fixture.host.service, test.drain.world));
				if ok {
					if retry || unused {
						assert(output_probe.gate_progress && output_probe.job.ok);
					}

					world := world_of(fixture, accepted.ticket);
					read_ok, description := Service.read_world(fixture.host.service, world);
					assert(read_ok && description.members.count == 1);
					assert(Service.bytes_equal(description.members[0].source.bytes, xx "answer :: 77;"));
					release(fixture, world);
					release(fixture, accepted.ticket);
				}

				for output_probe.job.competing_worlds {
					assert(Service.read_world(fixture.host.service, it));
					release(fixture, it);
				}

				array_free(output_probe.job.competing_worlds);
				free(accepted.frontier.data,, allocator);
				free(error.path.data,, allocator);
				free(error.document.data,, allocator);
				if probe.hold_heap_gate {
					destroy(*probe.heap_entered);
				}

				close_output_probe(*output_probe);
				finish_retain(test);
			}
		}
	}

	print("X5 checked source candidate backing actual frees/reentry (case = %, control = %) \e[92mPASS\e[0m\n", scenario, control);
}

test_source_candidate_final_revalidation :: (direct := false) {
	for Output_Action.[
		.FILL_SOURCE_WORLD_CAPACITY,
		.FILL_SOURCE_TASK_CAPACITY,
		.FILL_SOURCE_READY_CAPACITY,
		.FILL_REGISTRATION_CAPACITY,
		.FILL_OPERATION_CAPACITY,
		.REQUEST_SHUTDOWN,
		.CHECK_STAGING_SHUTDOWN,
		.REPLACE_SOURCE,
		.RETIRE_AND_REUSE_SESSION
	] {
		action := it;
		rejected := action == .REQUEST_SHUTDOWN || action == .CHECK_STAGING_SHUTDOWN
			|| action == .REPLACE_SOURCE || action == .RETIRE_AND_REUSE_SESSION;
		retired := action == .RETIRE_AND_REUSE_SESSION;
		for bool.[false, true] {
			new_document := it;
			test := prepared_retain(.WORLD, .ARRAYS);
			fixture := test.drain.fixture;
			session := fixture.session;
			batch := Service.begin_batch(fixture.host);
			assert(Service.set_overlay(*batch, ifx new_document then "added.jai" else "a.jai", "answer :: 77;"));
			probe := Registration_Probe.{};
			snapshot: Source_Revalidation_Snapshot;
			output_probe := Output_Probe.{
				direct = direct,
				job = .{drain = test.drain, action = action, active_source_retirement = true},
				registration_probe = *probe,
				source_document = Service.harness_document(fixture.host, "a.jai").([]u8),
				source_revalidation = *snapshot,
			};
			allocator := open_output_probe(*output_probe);
			identities: Service.Session_Identities;
			before: Service.Resource_Ledger;
			frontier_next: u64;
			documents: s64;
			contexts: s64;
			source: *Service.Source_Backing;
			references: s64;
			Service.with_lock(
				*session.gate,
				#code {
					assert(session.worlds.count < session.worlds.allocated);
					assert(session.tasks.count < session.tasks.allocated);
					assert(session.ready.count < session.ready.allocated);
					identities = session.identities;
					before = session.ledger;
					frontier_next = session.provider.frontier_counter.next;
					documents = session.provider.documents.count;
					contexts = session.provider.contexts.count;
					source = Service.find_document(session.provider, output_probe.source_document).overlay.source;
					references = source.references;
					snapshot.protected_source = source;
					session.faults.allow_active_session_release = retired;
					session.faults.source_candidate_capture_allocation_hook = registration_allocation_probe;
					session.faults.source_candidate_capture_allocation_data = *probe;
					session.faults.source_candidate_world_allocation_hook = registration_allocation_probe;
					session.faults.source_candidate_world_allocation_data = *probe;
					session.faults.source_candidate_task_allocation_hook = registration_allocation_probe;
					session.faults.source_candidate_task_allocation_data = *probe;
				}
			);

			ok, accepted, error := Service.submit_source_batch(
				fixture.host.service,
				fixture.host.session,
				receipt_source_batch(batch)
				,, allocator
			);
			assert(output_probe.gate_progress && output_probe.job.ok);
			assert(ok == !rejected && output_probe.allocations == (ifx rejected then 1 else 2));
			assert(snapshot.preparation_allocations[0] == 11);
			expected_allocations := ifx rejected then 11 else 11 + snapshot.next_allocations;
			assert(probe.allocations == expected_allocations);
			if ok {
				assert(snapshot.preparation_allocations[1] == expected_allocations);
			} else {
				assert(!accepted.ticket.owner_token && !accepted.frontier.count);
				if action == {
					case .REQUEST_SHUTDOWN; #through;
					case .CHECK_STAGING_SHUTDOWN;
						assert(error.code == .SERVICE_CLOSED);
					case .REPLACE_SOURCE;
						assert(error.code == .BASE_MISMATCH && error.scope == .FRONTIER);
					case .RETIRE_AND_REUSE_SESSION;
						assert(error.code == .INVALID_HANDLE && error.handle_kind == .SESSION, "Unexpected retired-session result: %", error);
				}
			}

			for 0..output_probe.allocations - 1 {
				assert(output_probe.source_active_admissions[it] == 1);
				if action != .REPLACE_SOURCE && !retired {
					assert(output_probe.source_references[it] == references + xx new_document);
				}
			}

			Service.with_lock(
				*session.gate,
				#code {
					session.faults.allow_active_session_release = false;
					session.faults.source_candidate_capture_allocation_hook = null;
					session.faults.source_candidate_capture_allocation_data = null;
					session.faults.source_candidate_world_allocation_hook = null;
					session.faults.source_candidate_world_allocation_data = null;
					session.faults.source_candidate_task_allocation_hook = null;
					session.faults.source_candidate_task_allocation_data = null;
					assert(!session.active_admissions);
					if retired {
						assert(session.session_released && !Service.handle_is_live(*session.registry, fixture.host.session));
						assert(Service.handle_is_live(*session.registry, output_probe.job.replacement_world));
						assert(output_probe.job.replacement_world.slot == fixture.host.session.slot);
						assert(output_probe.job.replacement_world.generation != fixture.host.session.generation);
					}

					assert(session.identities.operation_counter.next == snapshot.identities.operation_counter.next + xx ok);
					assert(session.identities.world_counter.next == snapshot.identities.world_counter.next + xx ok);
					assert(session.provider.frontier_counter.next == snapshot.frontier_next + xx ok);
					assert(session.provider.documents.count == snapshot.documents + xx (ok && new_document));
					assert(session.provider.contexts.count == snapshot.contexts + xx (ok && new_document));
					assert(session.ledger.live[Service.Limit_Name.LIVE_HANDLES] == snapshot.ledger.live[Service.Limit_Name.LIVE_HANDLES] - 1 + xx ok);
					assert(session.ledger.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] == before.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS]);
					assert(source.references == snapshot.protected_references - xx (ok || new_document));
					if !ok {
						assert(session.ledger.live[Service.Limit_Name.IN_FLIGHT_OPERATIONS] == snapshot.ledger.live[Service.Limit_Name.IN_FLIGHT_OPERATIONS] - 1);
						if new_document {
							assert(!Service.find_document(session.provider, batch.events[0].document));
							assert(!Service.find_context(session.provider, batch.contexts[0].identity));
						}
					}
				}
			);

			if ok {
				observation := await(fixture, accepted.ticket);
				assert(observation.update.kind == .PUBLISHED);
				Service.free_observation(*observation);
				world := world_of(fixture, accepted.ticket);
				read_ok, description := Service.read_world(fixture.host.service, world);
				assert(read_ok && description.members.count == 1);
				assert(Service.bytes_equal(description.members[0].source.bytes, xx "answer :: 77;"));
				release(fixture, world);
				release(fixture, accepted.ticket);
			}

			assert(Service.read_world(fixture.host.service, test.drain.world));
			for output_probe.job.competing_worlds {
				assert(Service.read_world(fixture.host.service, it));
				release(fixture, it);
			}

			array_free(output_probe.job.competing_worlds);
			for output_probe.job.competing_tickets {
				observation := await(fixture, it);
				assert(observation.update.kind == .PUBLISHED);
				Service.free_observation(*observation);
				release(fixture, it);
			}

			array_free(output_probe.job.competing_tickets);
			if retired {
				observation := await(fixture, output_probe.job.coordinator_shutdown);
				assert(observation.kind == .SHUTDOWN);
				Service.free_observation(*observation);
				release(fixture, output_probe.job.coordinator_shutdown);
				assert(Service.read_world(fixture.host.service, output_probe.job.replacement_world));
				release(fixture, output_probe.job.replacement_world);
			}

			free(accepted.frontier.data,, allocator);
			free(error.path.data,, allocator);
			free(error.document.data,, allocator);
			free_records(output_probe.job.records);
			close_output_probe(*output_probe);
			if retired {
				for test.held {
					release(fixture, it);
				}

				array_free(test.held);
				release(fixture, test.source);
				finish_drain(test.drain, session_released = true);
			} else {
				finish_retain(test);
			}
		}
	}

	print("X5 checked source candidate final preparation revalidation (direct = %) \e[92mPASS\e[0m\n", direct);
}

test_source_candidate_capture_admission :: (
	direct := false,
	world_backing := false,
	world_token: u64 = 0,
	capacity_retry := false,
	task_backing := false,
	ready_retry := false,
	combined := false,
	paired := false,
	event_kind: Service.Event_Kind = .SET_OVERLAY,
	reject_receipt := false,
	reference_control := false,
	$gate_check := false,
	$hold_gate := false
) {
	#if gate_check {
		assert(!combined && !world_token);
	}

	assert(!combined || !world_backing && !task_backing && !world_token && !capacity_retry && !ready_retry);
	assert(!paired || combined);
	assert(!reject_receipt || combined);
	assert(!reference_control || reject_receipt);
	assert(event_kind == .SET_OVERLAY || paired && (event_kind == .EDIT_OVERLAY || event_kind == .OBSERVE_DISK));
	assert(!(world_backing && task_backing));
	assert(!world_token || world_backing);
	assert(!capacity_retry || (world_backing || task_backing) && !world_token);
	assert(!ready_retry || task_backing && capacity_retry);
	allocations := ifx combined
		then ifx paired
			then 16
			else 14
		else ifx task_backing
			then ifx capacity_retry
				then 7
				else 5
			else ifx world_backing
				then ifx capacity_retry
					then 5
					else 3
				else 6;
	for bool.[false, true] {
		new_document := it;
		if paired && new_document {
			continue;
		}


		for 0..allocations {
			fail_at := it;
			#if gate_check {
				if new_document || !fail_at || (capacity_retry && fail_at != allocations) || (!world_backing && !task_backing && fail_at != 1) {
					continue;
				}
			}


			if (world_token || (capacity_retry && !gate_check) || reject_receipt) && fail_at {
				continue;
			}


			test := prepared_retain(.WORLD, .ARRAYS);
			fixture := test.drain.fixture;
			sentinel_world: Service.Handle(.WORLD);
			sentinel_document: []u8;
			if combined {
				extra := Service.begin_batch(fixture.host);
				assert(Service.set_overlay(*extra, "b.jai", "sentinel :: 2;"));
				extra_ok, extra_accepted := Service.submit_batch(*extra);
				assert(extra_ok);
				sentinel_world = world_of(fixture, extra_accepted.ticket);
				sentinel_document = Service.harness_document(fixture.host, "b.jai").([]u8);
				release(fixture, extra_accepted.ticket);
				free(extra_accepted.frontier.data);
			}

			batch := Service.begin_batch(fixture.host);
			if paired {
				assert(Service.set_overlay(*batch, "added.jai", "second :: 2;"));
			}

			assert(Service.set_overlay(*batch, ifx new_document then "added.jai" else "a.jai", "answer :: 77;"));
			adds_document := new_document || paired;
			expected_world := "answer :: 77;";
			edit: [1]Service.Range_Edit;
			disk_revision := ifx event_kind == .OBSERVE_DISK
				then Service.source_revision_of(xx "answer :: 77;");
			probe := Registration_Probe.{
				fail_at = fail_at,
				direct = direct,
				ready_capacity_control = ready_retry,
				track_source = true,
				source_document = ifx combined then sentinel_document else Service.harness_document(fixture.host, "a.jai").([]u8),
				job = .{drain = test.drain, action = .OTHER_DRAIN},
			};
			output_probe := Output_Probe.{
				fail_at = ifx reject_receipt then 1 else 0,
				direct = direct,
				job = .{
					drain = test.drain,
					action = ifx combined
						then .OTHER_DRAIN
						else .NONE
				},
				source_document = sentinel_document,
			};
			allocator := open_output_probe(*output_probe);
			gate_probe := Source_Join_Gate_Probe.{
				session = fixture.session,
				reject_at = fail_at,
				capacity_race = ifx !capacity_retry
					then .NONE
					else ifx world_backing
						then .WORLD_LIST
						else ifx ready_retry
							then .READY_QUEUE
							else .TASK_LIST,
			};
			before: Service.Resource_Ledger;
			identities: Service.Session_Identities;
			frontier_next: u64;
			documents: s64;
			contexts: s64;
			source: *Service.Source_Backing;
			references: s64;
			original: Service.Document_State;
			sentinel: Service.Document_State;
			sentinel_references: s64;
			provider: Service.Provider_Model;
			worlds: [..]*Service.World;
			tasks: [..]*Service.Task;
			ready: [..]*Service.Task;
			operations: s64;
			head: *Service.World;
			head_target: *Service.World;
			Service.with_lock(
				*fixture.session.gate,
				#code {
					original = Service.find_document(fixture.session.provider, Service.harness_document(fixture.host, "a.jai")).*;
					if event_kind == .EDIT_OVERLAY {
						edit[0] = .{end_byte = xx original.overlay.source.bytes.count, replacement = xx "answer :: 77;"};
						event := *batch.events[1];
						event.kind = .EDIT_OVERLAY;
						event.edit_overlay = .{base_source_revision = original.overlay.source.revision, edits = edit};
					} else if event_kind == .OBSERVE_DISK {
						expected_world = original.overlay.source.bytes.(string);
						event := *batch.events[1];
						event_source := event.source;
						event.kind = .OBSERVE_DISK;
						event.disk = Service.disk_present(
							event.source_context,
							.{
								provider_identity = fixture.session.provider.provider_namespace,
								observation_token = xx "combined-candidate-test",
							},
							event_source,
							disk_revision
						);
					}

					if combined {
						sentinel = Service.find_document(fixture.session.provider, sentinel_document).*;
						sentinel_references = sentinel.overlay.source.references;
						if reference_control {
							fixture.session.faults.retain_source_batch_reference = sentinel.overlay.source;
						}
					}

					if combined {
						fixture.session.worlds.allocated = fixture.session.worlds.count;
						fixture.session.tasks.allocated = fixture.session.tasks.count;
						fixture.session.ready.allocated = fixture.session.ready.count;
					} else if task_backing {
						if capacity_retry {
							assert(fixture.session.tasks.count < fixture.session.tasks.allocated);
							assert(fixture.session.ready.count < fixture.session.ready.allocated);
						} else {
							fixture.session.tasks.allocated = fixture.session.tasks.count;
							fixture.session.ready.allocated = fixture.session.ready.count;
						}
					} else if capacity_retry {
						assert(fixture.session.worlds.count < fixture.session.worlds.allocated);
					} else if world_backing {
						fixture.session.worlds.allocated = fixture.session.worlds.count;
					}

					if world_token {
						fixture.session.identities.world_counter.next = world_token;
					}

					before = fixture.session.ledger;
					identities = fixture.session.identities;
					frontier_next = fixture.session.provider.frontier_counter.next;
					documents = fixture.session.provider.documents.count;
					contexts = fixture.session.provider.contexts.count;
					source = original.overlay.source;
					references = source.references;
					worlds = fixture.session.worlds;
					tasks = fixture.session.tasks;
					ready = fixture.session.ready;
					operations = fixture.session.operations.count;
					head = fixture.session.head;
					head_target = fixture.session.head_target;
					provider = fixture.session.provider.*;
					if combined {
						fixture.session.faults.source_candidate_capture_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_candidate_capture_allocation_data = *probe;
						fixture.session.faults.source_candidate_world_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_candidate_world_allocation_data = *probe;
						fixture.session.faults.source_candidate_task_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_candidate_task_allocation_data = *probe;
					} else if task_backing {
						fixture.session.faults.source_candidate_task_allocation_hook = ifx capacity_retry
							then source_candidate_task_capacity_probe
							else registration_allocation_probe;
						fixture.session.faults.source_candidate_task_allocation_data = *probe;
					} else if world_backing {
						fixture.session.faults.source_candidate_world_allocation_hook = ifx capacity_retry
							then source_candidate_world_capacity_probe
							else registration_allocation_probe;
						fixture.session.faults.source_candidate_world_allocation_data = *probe;
					} else {
						fixture.session.faults.source_candidate_capture_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_candidate_capture_allocation_data = *probe;
					}

					#if gate_check {
						init(*gate_probe.completed);
						hook := ifx hold_gate
							then probe_source_candidate_with_gate_held
							else reject_source_join_after_gate_probe;
						if task_backing {
							fixture.session.faults.source_candidate_task_allocation_hook = hook;
							fixture.session.faults.source_candidate_task_allocation_data = *gate_probe;
						} else if world_backing {
							fixture.session.faults.source_candidate_world_allocation_hook = hook;
							fixture.session.faults.source_candidate_world_allocation_data = *gate_probe;
						} else {
							fixture.session.faults.source_candidate_capture_allocation_hook = hook;
							fixture.session.faults.source_candidate_capture_allocation_data = *gate_probe;
						}
					}
				}
			);

			ok, accepted, error := Service.submit_source_batch(
				fixture.host.service,
				fixture.host.session,
				receipt_source_batch(batch)
				,, allocator
			);
			assert(ok == (!fail_at && !reject_receipt && world_token != 0xFFFFFFFFFFFFFFFF));
			#if gate_check {
				assert(gate_probe.callbacks == fail_at && gate_probe.progress == !hold_gate);
				assert(thread_is_done(*gate_probe.thread, 10_000));
				thread_deinit(*gate_probe.thread);
				destroy(*gate_probe.completed);
			} else {
				assert(probe.allocations == (ifx fail_at then fail_at else allocations));
				assert(probe.gate_progress && probe.job.ok && probe.source_active_admissions == 1);
				if combined {
					assert(probe.source_references == sentinel_references + 1);
					assert(output_probe.allocations == xx !fail_at);
					if output_probe.allocations {
						assert(output_probe.source_references[0] == sentinel_references + 1 && output_probe.source_active_admissions[0] == 1);
						assert(output_probe.gate_progress && output_probe.job.ok);
					}
				} else {
					assert(probe.source_references == references + xx new_document);
				}

				assert(probe.waiter_ledger.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] == before.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] + 1);
				assert(probe.waiter_ledger.live[Service.Limit_Name.LIVE_HANDLES] == before.live[Service.Limit_Name.LIVE_HANDLES] + 1);
			}
			Service.with_lock(
				*fixture.session.gate,
				#code {
					fixture.session.faults.source_candidate_capture_allocation_hook = null;
					fixture.session.faults.source_candidate_capture_allocation_data = null;
					fixture.session.faults.source_candidate_world_allocation_hook = null;
					fixture.session.faults.source_candidate_world_allocation_data = null;
					fixture.session.faults.source_candidate_task_allocation_hook = null;
					fixture.session.faults.source_candidate_task_allocation_data = null;
					assert(!fixture.session.active_admissions);
					assert(fixture.session.ledger.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] == before.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS]);
					assert(fixture.session.ledger.live[Service.Limit_Name.LIVE_HANDLES] == before.live[Service.Limit_Name.LIVE_HANDLES] + xx ok);
					assert(fixture.session.provider.frontier_counter.next == frontier_next + xx ok);
					assert(fixture.session.provider.documents.count == documents + xx (ok && adds_document));
					assert(fixture.session.provider.contexts.count == contexts + xx (ok && adds_document));
					assert(fixture.session.identities.operation_counter.next == identities.operation_counter.next + xx ok);
					assert(fixture.session.identities.world_counter.next == identities.world_counter.next + xx ok);
					if combined {
						current := Service.find_document(fixture.session.provider, sentinel_document);
						assert(current && current.overlay.source == sentinel.overlay.source && current.disk.source == sentinel.disk.source);
						assert(Service.bytes_equal(current.provider_revision, sentinel.provider_revision));
						assert(Service.bytes_equal(current.overlay.installation_revision, sentinel.overlay.installation_revision));
						assert(Service.bytes_equal(current.overlay.syntax_context, sentinel.overlay.syntax_context));
						assert(sentinel.overlay.source.references == sentinel_references + xx reference_control);
						if reference_control {
							assert(!fixture.session.faults.retain_source_batch_reference);
							Service.release_source(sentinel.overlay.source);
							assert(sentinel.overlay.source.references == sentinel_references);
						}
					}

					if !ok {
						if task_backing || combined {
							assert(fixture.session.tasks.data == tasks.data && fixture.session.ready.data == ready.data);
							expected_task_capacity := ifx gate_check && capacity_retry && !ready_retry then tasks.count else tasks.allocated;
							assert(fixture.session.tasks.count == tasks.count && fixture.session.tasks.allocated == expected_task_capacity);
							expected_ready_capacity := ifx gate_check && ready_retry then ready.count else ready.allocated;
							assert(fixture.session.ready.count == ready.count && fixture.session.ready.allocated == expected_ready_capacity);
							fixture.session.tasks.allocated = tasks.allocated;
							fixture.session.ready.allocated = ready.allocated;
						}

						if combined {
							assert(fixture.session.operations.count == operations);
							assert(fixture.session.head == head && fixture.session.head_target == head_target);
							assert(fixture.session.provider.documents.data == provider.documents.data);
							assert(fixture.session.provider.documents.allocated == provider.documents.allocated);
							assert(fixture.session.provider.contexts.data == provider.contexts.data);
							assert(fixture.session.provider.contexts.allocated == provider.contexts.allocated);
							assert(fixture.session.provider.batch_storage.data == provider.batch_storage.data);
							assert(fixture.session.provider.batch_storage.count == provider.batch_storage.count);
							assert(fixture.session.provider.batch_storage.allocated == provider.batch_storage.allocated);
							current := Service.find_document(fixture.session.provider, original.document);
							assert(current && current.overlay.source == source && current.disk.source == original.disk.source);
							assert(current.disk.kind == original.disk.kind && current.has_overlay == original.has_overlay);
							assert(current.used_revisions.data == original.used_revisions.data && current.used_revisions.count == original.used_revisions.count);
							assert(Service.bytes_equal(current.provider_revision, original.provider_revision));
							assert(Service.bytes_equal(current.overlay.installation_revision, original.overlay.installation_revision));
							assert(Service.bytes_equal(current.overlay.syntax_context, original.overlay.syntax_context));
						}

						assert(fixture.session.worlds.data == worlds.data);
						expected_world_capacity := ifx gate_check && capacity_retry && world_backing then worlds.count else worlds.allocated;
						assert(fixture.session.worlds.count == worlds.count && fixture.session.worlds.allocated == expected_world_capacity);
						if gate_check && capacity_retry && world_backing {
							assert(fixture.session.tasks.data == tasks.data && fixture.session.ready.data == ready.data);
							assert(fixture.session.tasks.count == tasks.count && fixture.session.tasks.allocated == tasks.allocated);
							assert(fixture.session.ready.count == ready.count && fixture.session.ready.allocated == ready.allocated);
							fixture.session.worlds.allocated = worlds.allocated;
						}
						assert(!accepted.ticket.owner_token && !accepted.frontier.count);
						assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
						assert(Service.bytes_equal(fixture.session.provider.accepted_frontier, batch.description.accepted_frontier));
						assert(source.references == references);
						assert(fixture.session.ledger.live[Service.Limit_Name.IN_FLIGHT_OPERATIONS] == before.live[Service.Limit_Name.IN_FLIGHT_OPERATIONS]);
						if adds_document {
							assert(!Service.find_document(fixture.session.provider, batch.events[0].document));
							assert(!Service.find_context(fixture.session.provider, batch.contexts[0].identity));
						}
					} else if event_kind == .OBSERVE_DISK {
						current := Service.find_document(fixture.session.provider, original.document);
						assert(current.has_overlay && current.overlay.source == source && current.disk.kind == .PRESENT);
						assert(current.disk.source && current.disk.source != original.disk.source);
						assert(Service.bytes_equal(current.disk.source.bytes, xx "answer :: 77;"));
						assert(Service.bytes_equal(current.disk.source.revision, disk_revision));
						assert(Service.bytes_equal(current.disk.syntax_context, batch.events[1].disk.syntax_context));
						assert(Service.bytes_equal(current.disk.provenance.observation_token, xx "combined-candidate-test"));
					}
				}
			);

			if ok {
				token_bytes: [8]u8;
				for 0..7 {
					token_bytes[it] = xx ((identities.world_counter.next >> (it * 8)) & 0xFF);
				}

				expected := Service.make_key("world", identities.session.([]u8), token_bytes,, temp);
				observation := await(fixture, accepted.ticket);
				assert(observation.update.kind == .PUBLISHED);
				assert(Service.bytes_equal(observation.update.world_identity.([]u8), expected));
				if task_backing || combined {
					expected_task := Service.make_key("execution-task", identities.session.([]u8), expected, xx "PARSE_INDEX",, temp);
					matched := false;
					Service.with_lock(
						*fixture.session.gate,
						#code {
							for fixture.session.tasks {
								if it.kind == .PARSE_INDEX && Service.bytes_equal(it.world.identity.([]u8), expected) {
									assert(Service.bytes_equal(it.key, expected_task));
									assert(it.operations.count == 1 && it.operations.allocated == 1);
									assert(it.operations[0].world == it.world);
									matched = true;
								}
							}
						}
					);
					assert(matched);
				}

				Service.free_observation(*observation);
				world := world_of(fixture, accepted.ticket);
				read_ok, description := Service.read_world(fixture.host.service, world);
				assert(read_ok && description.members.count == 1 + xx paired);
				for description.members {
					expected_bytes := ifx paired && Service.bytes_equal(it.document.([]u8), batch.events[0].document)
						then "second :: 2;"
						else expected_world;
					assert(Service.bytes_equal(it.source.bytes, expected_bytes.([]u8)));
				}

				release(fixture, world);
				release(fixture, accepted.ticket);
			}

			assert(Service.read_world(fixture.host.service, test.drain.world));
			if combined {
				assert(Service.read_world(fixture.host.service, sentinel_world));
				release(fixture, sentinel_world);
			}

			free(accepted.frontier.data,, allocator);
			free(error.path.data,, allocator);
			free(error.document.data,, allocator);
			close_output_probe(*output_probe);
			free_records(probe.job.records);
			free_records(output_probe.job.records);
			finish_retain(test);
		}
	}

	print(
		#run join(
			"X5 checked source candidate capture admission/rejection/provider atomicity",
			" (direct = %, world backing = %, world token = %, capacity retry = %, task backing = %, ready retry = %,",
			" combined = %, paired = %, event = %, receipt rejection = %, reference control = %) \e[92mPASS\e[0m\n"
		),
		direct,
		world_backing,
		world_token,
		capacity_retry,
		task_backing,
		ready_retry,
		combined,
		paired,
		event_kind,
		reject_receipt,
		reference_control
	);
}

test_source_batch_commit_storage :: () {
	state: Service.Document_State;
	documents: [1]*Service.Document_State = .[*state];
	contexts: [1]Service.Admitted_Context;
	contexts[0].identity = xx "commit-context";
	model: Service.Provider_Model;
	model.documents.data = documents.data;
	model.documents.count = 1;
	model.documents.allocated = 1;
	model.contexts.data = contexts.data;
	model.contexts.count = 1;
	model.contexts.allocated = 1;
	probe: Output_Probe;
	allocator := open_output_probe(*probe);
	for 1..3 {
		probe.fail_at = it;
		probe.allocations = 0;
		ok, backing := Service.try_source_batch_commit(*model, 1, 1, allocator);
		assert(probe.allocations == min(it, 2));
		assert(model.documents.data == documents.data && model.documents.count == 1 && model.documents.allocated == 1);
		assert(model.contexts.data == contexts.data && model.contexts.count == 1 && model.contexts.allocated == 1);
		if it <= 2 {
			assert(!ok && !backing.documents.count && !backing.contexts.count);
		} else {
			assert(ok && backing.documents.count >= 2 && backing.contexts.count >= 2);
			assert(backing.documents[0] == *state && Service.bytes_equal(backing.contexts[0].identity, contexts[0].identity));
		}

		free(backing.documents.data,, allocator);
		free(backing.contexts.data,, allocator);
		assert(!probe.backing.live_bytes);
	}

	probe.allocations = 0;
	ok, unused := Service.try_source_batch_commit(*model, 0, 0, allocator);
	assert(ok && !unused.documents.count && !unused.contexts.count && !probe.allocations);
	maximum :: 0x7FFFFFFFFFFFFFFF;
	for s64.[-1, maximum, maximum - 1] {
		ok, unused = Service.try_source_batch_commit(*model, it, 0, allocator);
		assert(!ok && !unused.documents.count && !unused.contexts.count && !probe.allocations);
		ok, unused = Service.try_source_batch_commit(*model, 0, it, allocator);
		assert(!ok && !unused.documents.count && !unused.contexts.count && !probe.allocations);
	}

	close_output_probe(*probe);
	test_source_registration_failures(batch_commit = true);
	test_source_registration_failures(batch_commit = true, batch_pair = true);
	for Service.Event_Kind.[.SET_OVERLAY, .EDIT_OVERLAY, .OBSERVE_DISK] {
		test_source_registration_failures(batch_commit = true, batch_pair = true, event_kind = it, source_gate_check = true);
		test_source_registration_failures(
			batch_commit = true,
			batch_pair = true,
			event_kind = it,
			source_gate_check = true,
			hold_gate = true
		);
	}
	print("X5 checked final provider array preparation/rollback/spare capacity/overflow \e[92mPASS\e[0m\n");
}

test_source_batch_reference_storage :: () {
	probe := Output_Probe.{fail_at = 1};
	allocator := open_output_probe(*probe);
	maximum :: 0x7FFFFFFFFFFFFFFF;
	for s64.[-1, maximum, maximum / 2 + 1, maximum / 2] {
		ok, storage := Service.try_source_batch_references(it, allocator);
		assert(!ok && !storage.count && !storage.allocated && !probe.allocations);
	}

	empty_ok, empty := Service.try_source_batch_references(0, allocator);
	assert(empty_ok && !empty.count && !empty.allocated && !probe.allocations);
	array_free(empty);
	rejected, rejected_storage := Service.try_source_batch_references(1, allocator);
	assert(!rejected && !rejected_storage.count && !rejected_storage.allocated && probe.allocations == 1);
	probe.fail_at = 0;
	ok, storage := Service.try_source_batch_references(2, allocator);
	assert(ok && !storage.count && storage.allocated == 4 && probe.allocations == 2);
	for 0..3 {
		array_add(*storage, "known-context".([]u8));
	}

	assert(storage.count == 4 && probe.allocations == 2);
	array_free(storage);
	close_output_probe(*probe);
	test_source_registration_failures(batch_reference_list = true);
	test_source_registration_failures(batch_reference_list = true, batch_pair = true);
	test_source_registration_failures(batch_reference_list = true, event_kind = .OBSERVE_DISK);
	for bool.[false, true] {
		test_source_registration_failures(batch_reference_list = true, batch_pair = it, source_gate_check = true);
		test_source_registration_failures(batch_reference_list = true, batch_pair = it, source_gate_check = true, hold_gate = true);
	}

	test_source_registration_failures(batch_reference_list = true, event_kind = .OBSERVE_DISK, source_gate_check = true);
	test_source_registration_failures(batch_reference_list = true, event_kind = .OBSERVE_DISK, source_gate_check = true, hold_gate = true);
	print("X5 checked batch context-reference capacity/overflow/rejection/disk capacity \e[92mPASS\e[0m\n");
}

test_source_batch_pool_defaults :: () {
	probe := Output_Probe.{fail_at = 1};
	allocator := open_output_probe(*probe);
	rejected := Service.try_source_batch_pool(allocator);
	assert(!rejected && probe.allocations == 1 && !probe.backing.live_bytes);
	probe.fail_at = 0;
	storage := Service.try_source_batch_pool(allocator);
	assert(storage && probe.allocations == 2);
	defaults: type_of(storage.*);
	assert(storage.memblock_size == defaults.memblock_size);
	assert(storage.oversized_size == defaults.oversized_size);
	assert(storage.alignment == defaults.alignment);
	assert(!storage.current_memblock && !storage.block_allocator.proc);
	free(storage,, allocator);
	close_output_probe(*probe);
	print("X5 checked batch Pool object/defaults/rejection/cleanup \e[92mPASS\e[0m\n");
}

test_source_batch_revision_storage :: () {
	probe := Output_Probe.{fail_at = 1};
	allocator := open_output_probe(*probe);
	ok, revisions := Service.try_source_batch_revisions(null, allocator);
	assert(!ok && !revisions.data && !probe.backing.live_bytes);
	probe.fail_at = 0;
	ok, revisions = Service.try_source_batch_revisions(null, allocator);
	assert(ok && !revisions.count && revisions.allocated == 1);
	array_add(*revisions, xx "first");
	assert(probe.allocations == 2);
	array_free(revisions);
	state: Service.Document_State;
	array_add(*state.used_revisions, xx "first");
	array_add(*state.used_revisions, xx "second");
	previous := state.used_revisions;
	probe.fail_at = 3;
	ok, revisions = Service.try_source_batch_revisions(*state, allocator);
	assert(!ok && !revisions.data && state.used_revisions.data == previous.data && state.used_revisions.count == previous.count);
	probe.fail_at = 0;
	ok, revisions = Service.try_source_batch_revisions(*state, allocator);
	assert(ok && revisions.count == previous.count && revisions.allocated == previous.count + 1 && revisions.data != previous.data);
	for previous {
		assert(revisions[it_index].data == it.data && revisions[it_index].count == it.count);
	}

	array_add(*revisions, xx "third");
	assert(probe.allocations == 4 && state.used_revisions.count == previous.count);
	array_free(revisions);
	array_free(state.used_revisions);
	MAX_COUNT :: 0x7FFFFFFFFFFFFFFF;
	overflow: Service.Document_State;
	overflow.used_revisions.count = MAX_COUNT;
	ok, revisions = Service.try_source_batch_revisions(*overflow, allocator);
	assert(!ok && !revisions.data && probe.allocations == 4);
	overflow.used_revisions.count = MAX_COUNT / size_of([]u8);
	ok, revisions = Service.try_source_batch_revisions(*overflow, allocator);
	assert(!ok && !revisions.data && probe.allocations == 4);
	close_output_probe(*probe);
	print("X5 checked batch revision storage/empty/copy/rejection/allocation-free append \e[92mPASS\e[0m\n");
}

test_source_batch_storage_growth :: () {
	model: Service.Provider_Model;
	sentinel: Pool;
	probe := Output_Probe.{fail_at = 1};
	allocator := open_output_probe(*probe);
	assert(!Service.try_source_batch_storage(*model, allocator));
	assert(!model.batch_storage.data && !model.batch_storage.count && !model.batch_storage.allocated);
	probe.fail_at = 0;
	assert(Service.try_source_batch_storage(*model, allocator));
	capacity := model.batch_storage.allocated;
	for 0..capacity - 1 {
		array_add(*model.batch_storage, *sentinel);
	}

	previous := model.batch_storage;
	probe.fail_at = 3;
	assert(!Service.try_source_batch_storage(*model, allocator));
	assert(model.batch_storage.data == previous.data && model.batch_storage.count == capacity && model.batch_storage.allocated == capacity);
	assert(model.batch_storage[capacity - 1] == *sentinel);
	probe.fail_at = 0;
	assert(Service.try_source_batch_storage(*model, allocator));
	assert(model.batch_storage.count == capacity && model.batch_storage.allocated > capacity && probe.allocations == 4);
	for model.batch_storage {
		assert(it == *sentinel);
	}

	assert(Service.try_source_batch_storage(*model, allocator) && probe.allocations == 4);
	array_free(model.batch_storage);
	close_output_probe(*probe);
	print("X5 checked batch pool-list empty/full growth/rejection/pointer preservation/retry \e[92mPASS\e[0m\n");
}

test_source_batch_storage_admission :: (
	direct := false,
	$source_retry_gate_check := false,
	$source_block_gate_check := false,
	$source_root_gate_check := false,
	$hold_gate := false,
	replace := false,
	negative_control := false,
	shutdown := false,
	receipt_retry := false,
	list := false,
	retry_rejection := false,
	retire := false,
	batch_states := false,
	batch_revisions := false,
	batch_sources := false,
	batch_source_bytes := false,
	batch_source_identities := false,
	batch_edits := false,
	batch_metadata := false,
	metadata_callback_at: s64 = 0,
	sequential_edits := false,
	later_event := false,
	batch_pair := false,
	shutdown_guard := false,
	event_kind: Service.Event_Kind = .SET_OVERLAY,
	batch_state_list := false,
	batch_reference_list := false,
	batch_context_list := false,
	batch_paths := false,
	new_document := false,
	path_error := false,
	batch_commit := false,
	commit_callback_at: s64 = 0,
	batch_frontier := false
) {
	overlay := event_kind == .SET_OVERLAY;
	edit := event_kind == .EDIT_OVERLAY;
	disk := event_kind == .OBSERVE_DISK;
	source_backing := batch_sources || batch_source_bytes || batch_source_identities;
	document_backing := batch_states || batch_revisions || source_backing;
	event_backing := document_backing || batch_edits || batch_metadata;
	state_or_reference_list := batch_state_list || batch_reference_list;
	list_or_path_backing := state_or_reference_list || batch_context_list || batch_paths;
	commit_preparation := batch_commit || batch_frontier;
	adds_document := batch_pair || new_document;
	retry_mode := receipt_retry || retry_rejection;
	construction := event_backing || list_or_path_backing || commit_preparation;

	assert(overlay || edit || disk);
	assert(
		overlay || batch_edits || source_backing || batch_metadata || list_or_path_backing || commit_preparation
		|| source_retry_gate_check && (batch_states || batch_revisions)
	);
	assert(!(batch_commit && batch_frontier));
	assert(!commit_preparation || !event_backing && !list_or_path_backing && !later_event);
	assert(!batch_commit || adds_document);
	assert(!path_error || batch_paths && !batch_pair && disk);
	assert(
		!new_document
		|| (batch_context_list || commit_preparation) && !batch_pair && (commit_preparation || !retry_mode) && overlay
	);
	assert(!list_or_path_backing || !event_backing && !later_event);
	assert(!batch_paths || !batch_context_list && !state_or_reference_list);
	assert(!batch_context_list || !state_or_reference_list && adds_document);
	assert(!(batch_state_list && batch_reference_list));
	allocations_per_attempt := ifx construction || source_root_gate_check then 1 else 2;
	if path_error || batch_commit {
		allocations_per_attempt = 2;
	}

	if batch_metadata {
		allocations_per_attempt = ifx event_kind == .OBSERVE_DISK
			then 4
			else 3;
		if later_event {
			allocations_per_attempt += 10;
		}
	}

	if batch_pair && !list_or_path_backing && !batch_frontier || sequential_edits {
		allocations_per_attempt = 2;
	}

	assert(!metadata_callback_at || batch_metadata && metadata_callback_at >= 1 && metadata_callback_at <= allocations_per_attempt);
	assert(!commit_callback_at || batch_commit && commit_callback_at >= 1 && commit_callback_at <= allocations_per_attempt);
	callback_at := ifx commit_callback_at
		then commit_callback_at
		else ifx metadata_callback_at
			then metadata_callback_at
			else allocations_per_attempt;

	assert(!sequential_edits || batch_edits);
	assert(!batch_metadata || !document_backing && !batch_edits && !batch_pair);
	assert(
		!later_event
		|| !sequential_edits && (batch_metadata || batch_edits && !retry_mode)
	);
	assert(
		!batch_pair
		|| batch_context_list || commit_preparation || !retry_mode && (source_backing || state_or_reference_list || batch_paths)
	);
	assert(!batch_edits || !document_backing && !batch_pair && edit);
	assert(!source_backing || !batch_states && !batch_revisions);
	assert(!batch_states || !batch_revisions);
	assert(!batch_sources || !batch_source_bytes);
	assert(!batch_source_identities || !batch_sources && !batch_source_bytes);
	assert(!shutdown_guard || shutdown);
	assert(!negative_control || replace || shutdown || retire);
	assert(!shutdown || !replace);
	assert(!retire || !replace && !shutdown && !receipt_retry && !retry_rejection);
	assert(!list || receipt_retry);
	assert(!retry_mode || !replace && !shutdown);
	for 0..(ifx receipt_retry && !path_error then allocations_per_attempt * 2 + 1 else allocations_per_attempt + 1) {
		fail_at := it;
		if (
			replace && fail_at && (!construction || negative_control)
			|| (replace || shutdown || retire) && fail_at < callback_at && fail_at
		) {
			continue;
		}


		if shutdown && negative_control && fail_at != callback_at {
			continue;
		}


		#if source_retry_gate_check || source_block_gate_check || source_root_gate_check {
			assert(
				(ifx source_root_gate_check || source_block_gate_check then !construction else receipt_retry && construction)
					&& !retry_rejection && !path_error
			);
			if fail_at < 1 || fail_at > allocations_per_attempt * (ifx receipt_retry then 2 else 1) {
				continue;
			}
		}


		if (retry_rejection
			&& (fail_at < (
				ifx receipt_retry && !path_error
					then allocations_per_attempt + 1
					else 1
				) || fail_at > (
					ifx receipt_retry && !path_error
						then allocations_per_attempt * 2
						else allocations_per_attempt
				)
			)
		) {
			continue;
		}


		test := prepared_retain(.WORLD, .ARRAYS);
		fixture := test.drain.fixture;
		while !construction {
			full: bool;
			count: s64;
			Service.with_lock(
				*fixture.session.gate,
				#code {
					count = fixture.session.provider.batch_storage.count;
					full = count == fixture.session.provider.batch_storage.allocated;
				}
			);

			if full {
				break;
			}


			ticket := submit(fixture, tprint("answer :: %;", 100 + count));
			observation := await(fixture, ticket);
			assert(observation.update.kind == .PUBLISHED);
			Service.free_observation(*observation);
			release(fixture, ticket);
		}

		batch := Service.begin_batch(fixture.host);
		if later_event {
			assert(Service.set_overlay(*batch, "added.jai", "second :: 2;"));
		}

		assert(Service.set_overlay(*batch, ifx new_document then "added.jai" else "a.jai", "answer :: 77;"));
		if batch_pair {
			assert(Service.set_overlay(*batch, "added.jai", "second :: 2;"));
		}

		expected_world := "answer :: 77;";
		original_source: []u8;
		if new_document {
			retained_ok, retained := Service.read_world(fixture.host.service, test.drain.world);
			assert(retained_ok && retained.members.count == 1);
			original_source = retained.members[0].source.bytes;
		}

		disk_revision: []u8;
		disk_source: *Service.Source_Backing;
		if event_kind == .OBSERVE_DISK {
			disk_revision = Service.source_revision_of(xx "answer :: 77;");
		}

		probe := Registration_Probe.{
			fail_at = fail_at,
			job_at = callback_at,
			direct = direct,
			track_source = replace || shutdown || retire,
			job = .{
				drain = test.drain,
				action = ifx replace
					then .REPLACE_SOURCE
					else ifx shutdown
						then ifx shutdown_guard
							then .CHECK_STAGING_SHUTDOWN
							else .REQUEST_SHUTDOWN
						else ifx retire
							then .RETIRE_AND_REUSE_SESSION
							else .NONE,
				active_source_retirement = retire,
			},
		};

		output_probe := Output_Probe.{
			direct = direct,
			job = .{
				drain = test.drain,
				action = ifx receipt_retry
					then ifx list
						then .FILL_OPERATION_CAPACITY
						else .FILL_REGISTRATION_CAPACITY
					else .NONE,
			},
		};

		gate_probe := Source_Join_Gate_Probe.{session = fixture.session, reject_at = fail_at};
		byte_probe: Registration_Probe;
		allocator := open_output_probe(*output_probe);
		before: Service.Resource_Ledger;
		storage: [..]*Pool;
		identities: Service.Session_Identities;
		frontier_counter: Service.Identity_Counter;
		edits: [2]Service.Range_Edit;
		documents: s64;
		contexts: s64;
		event_index := ifx later_event then 1;
		Service.with_lock(
			*fixture.session.gate,
			#code {
				before = fixture.session.ledger;
				storage = fixture.session.provider.batch_storage;
				identities = fixture.session.identities;
				frontier_counter = fixture.session.provider.frontier_counter;
				documents = fixture.session.provider.documents.count;
				contexts = fixture.session.provider.contexts.count;
				event := *batch.events[event_index];
				event_source := event.source;
				event.kind = event_kind;
				if event_kind == .EDIT_OVERLAY {
					source := Service.selected_source(Service.selected_document(Service.find_document(fixture.session.provider, event.document)));
					assert(!!source);
					edits[0] = .{
						end_byte = xx source.bytes.count,
						replacement = xx (ifx sequential_edits then "intermediate :: 1;" else "answer :: 77;"),
					};

					if sequential_edits {
						edits[1] = .{
							end_byte = xx edits[0].replacement.count,
							replacement = xx "answer :: 77;",
						};
					}

					event.edit_overlay = .{base_source_revision = source.revision, edits = edits};
					event.edit_overlay.edits.count = ifx sequential_edits then 2 else 1;
				} else if event_kind == .OBSERVE_DISK {
					state := Service.find_document(fixture.session.provider, event.document);
					assert(state && state.has_overlay && state.overlay.source);
					expected_world = state.overlay.source.bytes.(string);
					disk_source = state.disk.source;
					event.disk = Service.disk_present(
						event.source_context,
						.{
							provider_identity = fixture.session.provider.provider_namespace,
							observation_token = xx "source-callback-test",
						},
						event_source,
						disk_revision
					);
				}

				if path_error {
					event.disk.syntax_context = xx "unknown-context";
				}

				if batch_frontier {
					fixture.session.faults.source_batch_frontier_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_frontier_allocation_data = *probe;
				} else if batch_commit {
					fixture.session.faults.source_batch_commit_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_commit_allocation_data = *probe;
				} else if batch_paths {
					fixture.session.faults.source_batch_path_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_path_allocation_data = *probe;
				} else if batch_context_list {
					fixture.session.faults.source_batch_context_list_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_context_list_allocation_data = *probe;
				} else if batch_state_list {
					fixture.session.faults.source_batch_state_list_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_state_list_allocation_data = *probe;
				} else if batch_reference_list {
					fixture.session.faults.source_batch_reference_list_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_reference_list_allocation_data = *probe;
				} else if batch_metadata {
					fixture.session.faults.source_batch_metadata_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_metadata_allocation_data = *probe;
				} else if batch_edits {
					fixture.session.faults.source_batch_edit_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_edit_allocation_data = *probe;
				} else if batch_source_identities {
					fixture.session.faults.source_batch_source_identity_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_source_identity_allocation_data = *probe;
				} else if batch_source_bytes {
					fixture.session.faults.source_batch_source_bytes_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_source_bytes_allocation_data = *probe;
				} else if batch_sources {
					fixture.session.faults.source_batch_source_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_source_allocation_data = *probe;
				} else if batch_revisions {
					fixture.session.faults.source_batch_revisions_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_revisions_allocation_data = *probe;
				} else if batch_states {
					fixture.session.faults.source_batch_state_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_state_allocation_data = *probe;
				} else if !source_root_gate_check {
					fixture.session.faults.source_batch_storage_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_storage_allocation_data = *probe;
				}

				#if source_retry_gate_check || source_block_gate_check || source_root_gate_check {
					init(*gate_probe.completed);
					hook := ifx hold_gate
						then probe_source_candidate_with_gate_held
						else reject_source_join_after_gate_probe;
					if source_root_gate_check {
						fixture.session.faults.source_batch_pool_allocation_hook = hook;
						fixture.session.faults.source_batch_pool_allocation_data = *gate_probe;
					} else if source_block_gate_check {
						fixture.session.faults.source_batch_storage_allocation_hook = hook;
						fixture.session.faults.source_batch_storage_allocation_data = *gate_probe;
					} else if batch_sources {
						probe.fail_at = 0;
						fixture.session.faults.source_batch_source_allocation_hook = hook;
						fixture.session.faults.source_batch_source_allocation_data = *gate_probe;
						fixture.session.faults.source_batch_source_bytes_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_batch_source_bytes_allocation_data = *byte_probe;
						fixture.session.faults.source_batch_source_identity_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_batch_source_identity_allocation_data = *probe;
					} else if batch_source_bytes {
						probe.fail_at = 0;
						fixture.session.faults.source_batch_source_bytes_allocation_hook = hook;
						fixture.session.faults.source_batch_source_bytes_allocation_data = *gate_probe;
						fixture.session.faults.source_batch_source_identity_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_batch_source_identity_allocation_data = *probe;
					} else if batch_revisions {
						fixture.session.faults.source_batch_revisions_allocation_hook = hook;
						fixture.session.faults.source_batch_revisions_allocation_data = *gate_probe;
					} else if batch_states {
						fixture.session.faults.source_batch_state_allocation_hook = hook;
						fixture.session.faults.source_batch_state_allocation_data = *gate_probe;
					} else if batch_state_list {
						fixture.session.faults.source_batch_state_list_allocation_hook = hook;
						fixture.session.faults.source_batch_state_list_allocation_data = *gate_probe;
					} else if batch_reference_list {
						fixture.session.faults.source_batch_reference_list_allocation_hook = hook;
						fixture.session.faults.source_batch_reference_list_allocation_data = *gate_probe;
					} else if batch_paths {
						fixture.session.faults.source_batch_path_allocation_hook = hook;
						fixture.session.faults.source_batch_path_allocation_data = *gate_probe;
					} else if batch_context_list {
						fixture.session.faults.source_batch_context_list_allocation_hook = hook;
						fixture.session.faults.source_batch_context_list_allocation_data = *gate_probe;
					} else if batch_edits {
						fixture.session.faults.source_batch_edit_allocation_hook = hook;
						fixture.session.faults.source_batch_edit_allocation_data = *gate_probe;
					} else if batch_metadata {
						fixture.session.faults.source_batch_metadata_allocation_hook = hook;
						fixture.session.faults.source_batch_metadata_allocation_data = *gate_probe;
					} else if batch_commit {
						fixture.session.faults.source_batch_commit_allocation_hook = hook;
						fixture.session.faults.source_batch_commit_allocation_data = *gate_probe;
					} else if batch_frontier {
						fixture.session.faults.source_batch_frontier_allocation_hook = hook;
						fixture.session.faults.source_batch_frontier_allocation_data = *gate_probe;
					} else {
						fixture.session.faults.source_batch_source_identity_allocation_hook = hook;
						fixture.session.faults.source_batch_source_identity_allocation_data = *gate_probe;
					}
				}

				fixture.session.faults.allow_stale_source_batch_storage = negative_control && replace;
				fixture.session.faults.retry_failed_source_batch_storage = retry_rejection;
				fixture.session.faults.prefer_failed_source_batch_storage = negative_control && shutdown;
				fixture.session.faults.allow_active_session_release = retire;
				fixture.session.faults.allow_stale_source_batch_pool = negative_control && retire;
			}
		);

		ok, accepted, error := Service.submit_source_batch(
			fixture.host.service,
			fixture.host.session,
			receipt_source_batch(batch)
			,, allocator
		);

		allocation_count := allocations_per_attempt * (ifx receipt_retry && !path_error then 2 else 1);
		expected_success := !path_error && ((!replace && !shutdown && !retire && (!fail_at || fail_at > allocation_count)) || negative_control && replace || retry_rejection);
		assert(ok == expected_success, "\e[91mBatch pool-list allocation/revalidation oracle failed.\e[0m");
		expected_allocations := ifx retry_rejection
			then fail_at + allocations_per_attempt
			else ifx fail_at && fail_at <= allocation_count
				then fail_at
				else allocation_count;
		#if source_retry_gate_check || source_block_gate_check || source_root_gate_check {
			assert(gate_probe.callbacks == fail_at && gate_probe.progress == !hold_gate);
			expected_identity_calls := ifx batch_sources || batch_source_bytes then fail_at - 1 else 0;
			assert(probe.allocations == expected_identity_calls);
			if batch_sources {
				assert(byte_probe.allocations == fail_at - 1);
			}

			if fail_at <= allocations_per_attempt {
				assert(!output_probe.allocations && !output_probe.job.ok && !output_probe.gate_progress);
			}

			assert(thread_is_done(*gate_probe.thread, 10_000));
			thread_deinit(*gate_probe.thread);
			destroy(*gate_probe.completed);
		} else {
			assert(probe.allocations == expected_allocations);
		}

		if receipt_retry && (!fail_at || fail_at > allocations_per_attempt || path_error && retry_rejection) {
			assert(output_probe.gate_progress && output_probe.job.ok);
			assert(output_probe.allocations == (ifx ok then 2 else 1));
		}

		if replace || shutdown || retire {
			assert(probe.gate_progress && probe.job.ok && probe.source_active_admissions == 1);
		}

		Service.with_lock(
			*fixture.session.gate,
			#code {
				fixture.session.faults.source_batch_storage_allocation_hook = null;
				fixture.session.faults.source_batch_storage_allocation_data = null;
				fixture.session.faults.source_batch_pool_allocation_hook = null;
				fixture.session.faults.source_batch_pool_allocation_data = null;
				fixture.session.faults.source_batch_commit_allocation_hook = null;
				fixture.session.faults.source_batch_commit_allocation_data = null;
				fixture.session.faults.source_batch_frontier_allocation_hook = null;
				fixture.session.faults.source_batch_frontier_allocation_data = null;
				fixture.session.faults.source_batch_context_list_allocation_hook = null;
				fixture.session.faults.source_batch_context_list_allocation_data = null;
				fixture.session.faults.source_batch_path_allocation_hook = null;
				fixture.session.faults.source_batch_path_allocation_data = null;
				fixture.session.faults.source_batch_state_list_allocation_hook = null;
				fixture.session.faults.source_batch_state_list_allocation_data = null;
				fixture.session.faults.source_batch_reference_list_allocation_hook = null;
				fixture.session.faults.source_batch_reference_list_allocation_data = null;
				fixture.session.faults.source_batch_state_allocation_hook = null;
				fixture.session.faults.source_batch_state_allocation_data = null;
				fixture.session.faults.source_batch_revisions_allocation_hook = null;
				fixture.session.faults.source_batch_revisions_allocation_data = null;
				fixture.session.faults.source_batch_source_allocation_hook = null;
				fixture.session.faults.source_batch_source_allocation_data = null;
				fixture.session.faults.source_batch_source_bytes_allocation_hook = null;
				fixture.session.faults.source_batch_source_bytes_allocation_data = null;
				fixture.session.faults.source_batch_source_identity_allocation_hook = null;
				fixture.session.faults.source_batch_source_identity_allocation_data = null;
				fixture.session.faults.allow_stale_source_batch_storage = false;
				fixture.session.faults.source_batch_edit_allocation_hook = null;
				fixture.session.faults.source_batch_edit_allocation_data = null;
				fixture.session.faults.source_batch_metadata_allocation_hook = null;
				fixture.session.faults.source_batch_metadata_allocation_data = null;
				fixture.session.faults.retry_failed_source_batch_storage = false;
				fixture.session.faults.prefer_failed_source_batch_storage = false;
				fixture.session.faults.allow_active_session_release = false;
				fixture.session.faults.allow_stale_source_batch_pool = false;
				assert(!fixture.session.active_admissions);
				assert(
					fixture.session.ledger.live[Service.Limit_Name.LIVE_HANDLES]
					== before.live[Service.Limit_Name.LIVE_HANDLES] + output_probe.job.competing_worlds.count + output_probe.job.competing_tickets.count + xx ok + xx retire
				);
				assert(fixture.session.ledger.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] == before.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS]);
				if batch_pair || later_event || new_document {
					assert(fixture.session.provider.documents.count == documents + xx ok);
					assert(fixture.session.provider.contexts.count == contexts + xx ok);
					added := Service.find_document(fixture.session.provider, batch.events[ifx new_document then event_index else 1 - event_index].document);
					if ok {
						assert(added && added.has_overlay && Service.bytes_equal(added.overlay.source.bytes, xx (ifx new_document then expected_world else "second :: 2;")));
						if batch_metadata {
							added_event := batch.events[1 - event_index];
							assert(Service.bytes_equal(added.document, added_event.document) && added.document.data != added_event.document.data);
							assert(Service.bytes_equal(added.binding.document, added_event.binding.document));
							assert(added.binding.absolute_path.encoding == added_event.binding.absolute_path.encoding);
							assert(Service.bytes_equal(added.binding.absolute_path.code_units, added_event.binding.absolute_path.code_units));
							assert(added.binding.provider_policy_version == added_event.binding.provider_policy_version);
							assert(added.binding.document.data == added.document.data);
							assert(added.binding.absolute_path.code_units.data != added_event.binding.absolute_path.code_units.data);
							assert(Service.bytes_equal(added.overlay.installation_revision, added_event.resulting_provider_revision));
							assert(added.overlay.installation_revision.data != added_event.resulting_provider_revision.data);
							assert(Service.bytes_equal(added.overlay.syntax_context, added_event.source_context));
							assert(added.overlay.syntax_context.data != added_event.source_context.data);
							assert(Service.bytes_equal(added.provider_revision, added_event.resulting_provider_revision));
							assert(added.provider_revision.data != added_event.resulting_provider_revision.data);
							assert(added.provider_revision.data != added.overlay.installation_revision.data);
							assert(batch.contexts.count == 1);
							registration := batch.contexts[0];
							admitted := Service.find_context(fixture.session.provider, registration.identity);
							assert(!!admitted);
							assert(Service.bytes_equal(admitted.identity, registration.identity) && admitted.identity.data != registration.identity.data);
							assert(Service.bytes_equal(admitted.descriptor, registration.descriptor) && admitted.descriptor.data != registration.descriptor.data);
							failure, borrowed := Service.validate_context_registration(registration.identity, registration.descriptor);
							assert(failure == .NONE);
							assert(Service.bytes_equal(admitted.paths.visible_filename.code_units, borrowed.paths.visible_filename.code_units));
							assert(Service.bytes_equal(admitted.paths.visible_directory.code_units, borrowed.paths.visible_directory.code_units));
							assert(Service.bytes_equal(admitted.paths.relative_base.code_units, borrowed.paths.relative_base.code_units));
							assert(admitted.paths.visible_filename.code_units.data != borrowed.paths.visible_filename.code_units.data);
							assert(admitted.paths.visible_directory.code_units.data != borrowed.paths.visible_directory.code_units.data);
							assert(admitted.paths.relative_base.code_units.data != borrowed.paths.relative_base.code_units.data);
						}

					} else {
						assert(!added);
					}
				}

				if !ok && !replace {
					assert(fixture.session.provider.batch_storage.data == storage.data && fixture.session.provider.batch_storage.count == storage.count);
					assert(Service.bytes_equal(fixture.session.provider.accepted_frontier, batch.description.accepted_frontier));
					assert(
						fixture.session.identities.operation_counter.next
							== identities.operation_counter.next + xx (shutdown || retire) + xx output_probe.job.competing_tickets.count
					);
					if !shutdown && !retire {
						assert(fixture.session.ledger.live[Service.Limit_Name.IN_FLIGHT_OPERATIONS] == before.live[Service.Limit_Name.IN_FLIGHT_OPERATIONS]);
					}
				}

				if batch_frontier && !retire {
					assert(fixture.session.provider.frontier_counter.next == frontier_counter.next + xx (ok || replace));
				}

				if replace && !new_document {
					state := Service.find_document(fixture.session.provider, Service.harness_document(fixture.host, "a.jai"));
					assert(state && state.has_overlay && Service.bytes_equal(state.overlay.source.bytes, xx (ifx negative_control && !path_error then expected_world else "answer :: 99;")));
				}

				if new_document && !retire {
					state := Service.find_document(fixture.session.provider, Service.harness_document(fixture.host, "a.jai"));
					assert(
						state && state.has_overlay
						&& Service.bytes_equal(state.overlay.source.bytes, ifx replace && !negative_control then xx "answer :: 99;" else original_source)
					);
				}

				if event_kind == .OBSERVE_DISK {
					state := Service.find_document(fixture.session.provider, batch.events[event_index].document);
					assert(!!state);
					if retire {
						assert(!state.has_overlay && !state.overlay.source && !state.disk.source);
					} else if ok {
						assert(state.has_overlay);
						assert(state.disk.kind == .PRESENT && state.disk.source);
						assert(Service.bytes_equal(state.disk.source.bytes, xx "answer :: 77;"));
						assert(Service.bytes_equal(state.disk.source.revision, disk_revision));
					} else {
						assert(state.has_overlay && state.disk.source == disk_source);
					}
				}
			}
		);

		if ok {
			observation := await(fixture, accepted.ticket);
			assert(observation.update.kind == .PUBLISHED);
			Service.free_observation(*observation);
			world := world_of(fixture, accepted.ticket);
			read_ok, description := Service.read_world(fixture.host.service, world);
			assert(read_ok);
			if batch_pair || later_event {
				assert(description.members.count == 2);
				first_found: bool;
				second_found: bool;
				for description.members {
					if Service.bytes_equal(it.document, batch.events[event_index].document) {
						assert(Service.bytes_equal(it.source.bytes, xx expected_world));
						first_found = true;
					} else if Service.bytes_equal(it.document, batch.events[1 - event_index].document) {
						assert(Service.bytes_equal(it.source.bytes, xx "second :: 2;"));
						second_found = true;
					}
				}

				assert(first_found && second_found);
			} else {
				assert(description.members.count == 1 && Service.bytes_equal(description.members[0].source.bytes, xx expected_world));
				if new_document {
					assert(Service.bytes_equal(description.members[0].document, batch.events[event_index].document));
				}
			}

			release(fixture, world);
			release(fixture, accepted.ticket);
		} else {
			assert(!accepted.ticket.owner_token && !accepted.frontier.count);
			if retire {
				if negative_control {
					assert(error.code == .SERVICE_CLOSED, "\e[91mTransfer stale-session control was not detected.\e[0m");
				} else {
					assert(error.code == .INVALID_HANDLE && error.handle_kind == .SESSION);
				}
			} else if shutdown {
				if negative_control {
					assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED, "\e[91mTransfer shutdown precedence control was not detected.\e[0m");
				} else {
					assert(error.code == .SERVICE_CLOSED);
				}
			} else if replace && !negative_control {
				assert(error.code == .BASE_MISMATCH && error.scope == .FRONTIER);
			} else if path_error && (!fail_at || fail_at > allocation_count || retry_rejection) {
				assert(error.code == .INVALID_ARGUMENT && error.rule == .INCONSISTENT_BINDING);
				assert(output_probe.allocations == 1 && error.path.count == 4);
				assert(error.path[0].kind == .FIELD && error.path[0].name == "events");
				assert(error.path[1].kind == .ELEMENT && !error.path[1].index);
				assert(error.path[2].kind == .FIELD && error.path[2].name == "disk");
				assert(error.path[3].kind == .FIELD && error.path[3].name == "context");
			} else {
				assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
			}
		}

		assert(Service.read_world(fixture.host.service, test.drain.world));
		if event_kind == .OBSERVE_DISK {
			read_ok, description := Service.read_world(fixture.host.service, test.drain.world);
			assert(read_ok && description.members.count == 1 && Service.bytes_equal(description.members[0].source.bytes, xx expected_world));
		}

		if retire {
			observation := await(fixture, probe.job.coordinator_shutdown);
			assert(observation.kind == .SHUTDOWN);
			Service.free_observation(*observation);
			release(fixture, probe.job.coordinator_shutdown);
			assert(Service.read_world(fixture.host.service, probe.job.replacement_world));
			release(fixture, probe.job.replacement_world);
		}

		for output_probe.job.competing_worlds {
			assert(Service.read_world(fixture.host.service, it));
			release(fixture, it);
		}

		array_free(output_probe.job.competing_worlds);
		for output_probe.job.competing_tickets {
			release(fixture, it);
		}

		array_free(output_probe.job.competing_tickets);
		free(accepted.frontier.data,, allocator);
		free(error.path.data,, allocator);
		free(error.document.data,, allocator);
		close_output_probe(*output_probe);
		free(disk_revision.data);
		if retire {
			for test.held {
				release(fixture, it);
			}

			array_free(test.held);
			release(fixture, test.source);
			finish_drain(test.drain, session_released = true);
		} else {
			finish_retain(test);
		}
	}

	print(
		#run join(
			"X5 checked batch transfer/construction allocation rejection/frontier reentry",
			" (direct = %, replace = %, negative control = %, shutdown = %, receipt retry = %, list = %, rejection control = %, retire = %,",
			" batch states = %, batch revisions = %, batch sources = %, batch source bytes = %, batch source identities = %,",
			" batch edits = %, batch metadata = %, metadata callback at = %, sequential edits = %, later event = %, batch pair = %,",
			" shutdown guard = %, event = %, state list = %, reference list = %, context list = %, path reservation = %,",
			" new document = %, path copy = %, commit arrays = %, commit callback at = %, prepared frontier = %) \e[92mPASS\e[0m\n"
		),
		direct,
		replace,
		negative_control,
		shutdown,
		receipt_retry,
		list,
		retry_rejection,
		retire,
		batch_states,
		batch_revisions,
		batch_sources,
		batch_source_bytes,
		batch_source_identities,
		batch_edits,
		batch_metadata,
		metadata_callback_at,
		sequential_edits,
		later_event,
		batch_pair,
		shutdown_guard,
		event_kind,
		batch_state_list,
		batch_reference_list,
		batch_context_list,
		batch_paths,
		new_document,
		path_error,
		batch_commit,
		commit_callback_at,
		batch_frontier
	);
}

test_source_batch_construction_reference_rollback :: (
	sources := false,
	source_bytes := false,
	source_identities := false,
	edits := false,
	sequential_edits := false,
	metadata := false,
	event_kind: Service.Event_Kind = .SET_OVERLAY,
	later_event := false,
	state_list := false,
	reference_list := false,
	context_list := false,
	paths := false,
	path_error := false,
	commit := false,
	commit_callback_at: s64 = 1,
	new_document := false,
	frontier := false,
	batch_pair := false
) {
	source_backing := sources || source_bytes || source_identities;
	event_backing := source_backing || edits || metadata;
	state_or_reference_list := state_list || reference_list;
	list_or_path_backing := state_or_reference_list || context_list || paths;
	commit_preparation := commit || frontier;
	overlay := event_kind == .SET_OVERLAY;
	disk := event_kind == .OBSERVE_DISK;
	explicit_backing := event_backing || list_or_path_backing || commit_preparation;

	assert(!(commit && frontier));
	assert(!batch_pair || frontier && !new_document);
	assert(!commit_preparation || !event_backing && !list_or_path_backing);
	assert(commit_callback_at >= 1 && commit_callback_at <= 2);
	assert(!new_document || commit_preparation && overlay);
	assert(!path_error || paths && disk);
	assert(!list_or_path_backing || !event_backing);
	assert(!paths || !context_list && !state_or_reference_list);
	assert(!context_list || !state_or_reference_list);
	assert(!(state_list && reference_list));
	assert(!source_bytes || !sources);
	assert(!source_identities || !sources && !source_bytes);
	assert(!edits || !source_backing);
	assert(!sequential_edits || edits);
	assert(!metadata || !source_backing && !edits);
	assert(overlay || path_error || (metadata || commit_preparation) && (event_kind == .EDIT_OVERLAY || disk));
	assert(!later_event || metadata);
	for bool.[false, true] {
		revisions := it;
		if revisions && explicit_backing {
			continue;
		}


		for bool.[false, true] {
			direct := it;
			for bool.[false, true] {
				reference_control := it;
				for 0..2 {
					test_source_registration_receipt_retry(
						direct = direct,
						list = it == 1,
						reject_receipt = it == 2,
						reference_control = reference_control,
						batch_states = !revisions && !explicit_backing,
						batch_revisions = revisions,
						batch_sources = sources,
						batch_source_bytes = source_bytes,
						batch_source_identities = source_identities,
						batch_edits = edits,
						sequential_edits = sequential_edits,
						batch_metadata = metadata,
						event_kind = event_kind,
						later_event = later_event,
						batch_state_list = state_list,
						batch_reference_list = reference_list,
						batch_context_list = context_list,
						batch_paths = paths,
						path_error = path_error,
						batch_commit = commit,
						commit_callback_at = commit_callback_at,
						new_document = new_document,
						batch_frontier = frontier,
						batch_pair = batch_pair
					);
				}
			}
		}
	}

	print(
		#run join(
			"X5 construction retained-sentinel source-reference rollback/controls",
			" (sources = %, source bytes = %, source identities = %, edits = %, sequential edits = %, metadata = %,",
			" event = %, later event = %, state list = %, reference list = %, context list = %, path reservation = %, path copy = %,",
			" commit arrays = %, commit callback at = %, new document = %, frontier = %, paired = %)",
			" \e[92mPASS\e[0m\n"
		),
		sources,
		source_bytes,
		source_identities,
		edits,
		sequential_edits,
		metadata,
		event_kind,
		later_event,
		state_list,
		reference_list,
		context_list,
		paths,
		path_error,
		commit,
		commit_callback_at,
		new_document,
		frontier,
		batch_pair
	);
}

test_source_batch_construction_receipt_retry :: (
	revisions := false,
	sources := false,
	source_bytes := false,
	source_identities := false,
	edits := false,
	sequential_edits := false,
	state_list := false,
	reference_list := false,
	context_list := false,
	paths := false,
	path_error := false,
	commit := false,
	commit_callback_at: s64 = 0,
	event_kind: Service.Event_Kind = .SET_OVERLAY,
	new_document := false,
	frontier := false,
	batch_pair := false
) {
	assert(
		!frontier
		|| !commit && !revisions && !sources && !source_bytes && !source_identities && !edits && !sequential_edits
			&& !state_list && !reference_list && !context_list && !paths
			&& (event_kind == .SET_OVERLAY || event_kind == .EDIT_OVERLAY || event_kind == .OBSERVE_DISK)
	);
	assert(
		!commit
		|| !revisions && !sources && !source_bytes && !source_identities && !edits && !sequential_edits
			&& !state_list && !reference_list && !context_list && !paths
	);
	assert(!commit_callback_at || commit && commit_callback_at >= 1 && commit_callback_at <= 2);
	assert(!batch_pair || frontier && !new_document);
	assert(event_kind == .SET_OVERLAY || (commit || frontier) && (event_kind == .EDIT_OVERLAY || event_kind == .OBSERVE_DISK));
	assert(!new_document || (commit || frontier) && event_kind == .SET_OVERLAY);
	assert(!path_error || paths);
	assert(!paths || !context_list && !state_list && !reference_list && !revisions && !sources && !source_bytes && !source_identities && !edits);
	assert(!context_list || !state_list && !reference_list && !revisions && !sources && !source_bytes && !source_identities && !edits);
	assert(!(state_list && reference_list));
	assert(!(state_list || reference_list) || !revisions && !sources && !source_bytes && !source_identities && !edits);
	assert(!sources || !revisions);
	assert(!source_bytes || !sources && !revisions);
	assert(!source_identities || !sources && !revisions && !source_bytes);
	assert(!edits || !sources && !revisions && !source_bytes && !source_identities);
	assert(!sequential_edits || edits);
	batch_states := !revisions
		&& !sources
		&& !source_bytes
		&& !source_identities
		&& !edits
		&& !state_list
		&& !reference_list
		&& !context_list
		&& !paths
		&& !commit
		&& !frontier;
	paired_batch := batch_pair || context_list || commit && !new_document;
	batch_event_kind := ifx path_error
		then .OBSERVE_DISK
		else ifx edits
			then .EDIT_OVERLAY
			else event_kind;
	test_source_batch_storage_admission(
		retry_rejection = true,
		batch_states = batch_states,
		batch_revisions = revisions,
		batch_sources = sources,
		batch_source_bytes = source_bytes,
		batch_source_identities = source_identities,
		batch_edits = edits,
		sequential_edits = sequential_edits,
		event_kind = batch_event_kind,
		batch_state_list = state_list,
		batch_reference_list = reference_list,
		batch_context_list = context_list,
		batch_pair = paired_batch,
		batch_paths = paths,
		path_error = path_error,
		batch_commit = commit,
		commit_callback_at = commit_callback_at,
		new_document = new_document,
		batch_frontier = frontier
	);

	for bool.[false, true] {
		direct := it;
		for bool.[false, true] {
			list := it;
			for bool.[false, true] {
				test_source_batch_storage_admission(
					direct = direct,
					receipt_retry = true,
					list = list,
					retry_rejection = it,
					batch_states = batch_states,
					batch_revisions = revisions,
					batch_sources = sources,
					batch_source_bytes = source_bytes,
					batch_source_identities = source_identities,
					batch_edits = edits,
					sequential_edits = sequential_edits,
					event_kind = batch_event_kind,
					batch_state_list = state_list,
					batch_reference_list = reference_list,
					batch_context_list = context_list,
					batch_pair = paired_batch,
					batch_paths = paths,
					path_error = path_error,
					batch_commit = commit,
					commit_callback_at = commit_callback_at,
					new_document = new_document,
					batch_frontier = frontier
				);
			}
		}
	}
}

test_source_batch_construction_callbacks :: (
	revisions := false,
	sources := false,
	source_bytes := false,
	source_identities := false,
	edits := false,
	metadata := false,
	metadata_callback_at: s64 = 0,
	sequential_edits := false,
	later_event := false,
	batch_pair := false,
	event_kind: Service.Event_Kind = .SET_OVERLAY,
	state_list := false,
	reference_list := false,
	context_list := false,
	paths := false,
	new_document := false,
	path_error := false,
	commit := false,
	commit_callback_at: s64 = 0,
	frontier := false
) {
	assert(
		!frontier
		|| !commit && !revisions && !sources && !source_bytes && !source_identities && !edits && !metadata
			&& !state_list && !reference_list && !context_list && !paths
			&& !later_event
			&& (event_kind == .SET_OVERLAY || event_kind == .EDIT_OVERLAY || event_kind == .OBSERVE_DISK)
	);
	assert(
		!commit
		|| !revisions && !sources && !source_bytes && !source_identities && !edits && !metadata
			&& !state_list && !reference_list && !context_list && !paths
			&& (batch_pair || new_document) && !later_event
			&& (event_kind == .SET_OVERLAY || event_kind == .EDIT_OVERLAY || event_kind == .OBSERVE_DISK)
	);
	assert(!commit_callback_at || commit && commit_callback_at >= 1 && commit_callback_at <= 2);
	assert(!path_error || paths && !batch_pair && !later_event && event_kind == .OBSERVE_DISK);
	assert(!new_document || (context_list || commit || frontier) && !batch_pair && !later_event && event_kind == .SET_OVERLAY);
	assert(
		!paths
		|| !context_list && !state_list && !reference_list && !revisions && !sources && !source_bytes
			&& !source_identities && !edits && !metadata && !later_event
			&& (event_kind == .SET_OVERLAY || event_kind == .EDIT_OVERLAY || event_kind == .OBSERVE_DISK)
	);
	assert(
		!context_list
		|| !state_list && !reference_list && !revisions && !sources && !source_bytes && !source_identities
			&& !edits && !metadata && (batch_pair || new_document) && !later_event
			&& (event_kind == .SET_OVERLAY || event_kind == .EDIT_OVERLAY || event_kind == .OBSERVE_DISK)
	);
	assert(!(state_list && reference_list));
	assert(
		!(state_list || reference_list)
		|| !revisions && !sources && !source_bytes && !source_identities && !edits && !metadata
			&& !later_event
			&& (event_kind == .SET_OVERLAY || event_kind == .EDIT_OVERLAY || event_kind == .OBSERVE_DISK)
	);
	assert(!sources || !revisions);
	assert(
		!metadata
		|| !sources && !revisions && !source_bytes && !source_identities && !edits && !batch_pair
			&& (event_kind == .SET_OVERLAY || event_kind == .EDIT_OVERLAY || event_kind == .OBSERVE_DISK)
	);
	assert(
		!metadata_callback_at
		|| metadata && metadata_callback_at >= 1
			&& metadata_callback_at <= (ifx later_event then 10 else 0) + (ifx event_kind == .OBSERVE_DISK then 4 else 3)
	);
	assert(!sequential_edits || edits);
	assert(
		!later_event
		|| (edits || metadata) && !sequential_edits
			&& (event_kind == .EDIT_OVERLAY || metadata && (event_kind == .SET_OVERLAY || event_kind == .OBSERVE_DISK))
	);
	assert(!edits || !sources && !revisions && !source_bytes && !source_identities && !batch_pair && event_kind == .EDIT_OVERLAY);
	assert(
		!source_identities
		|| !sources && !revisions && !source_bytes
			&& (event_kind == .SET_OVERLAY || event_kind == .EDIT_OVERLAY || event_kind == .OBSERVE_DISK)
	);
	assert(
		!source_bytes
		|| !sources && !revisions
			&& (event_kind == .SET_OVERLAY || event_kind == .EDIT_OVERLAY || event_kind == .OBSERVE_DISK)
	);
	if (event_kind == .OBSERVE_DISK
		|| batch_pair
		|| source_bytes || source_identities
		|| edits || metadata
		|| state_list
		|| reference_list || context_list
		|| paths || commit || frontier
	) {
		test_source_batch_storage_admission(
			batch_sources = sources,
			batch_source_bytes = source_bytes,
			batch_source_identities = source_identities,
			batch_edits = edits,
			batch_metadata = metadata,
			metadata_callback_at = metadata_callback_at,
			sequential_edits = sequential_edits,
			later_event = later_event,
			batch_pair = batch_pair,
			event_kind = event_kind,
			batch_state_list = state_list,
			batch_reference_list = reference_list,
			batch_context_list = context_list,
			batch_paths = paths,
			new_document = new_document,
			path_error = path_error,
			batch_commit = commit,
			commit_callback_at = commit_callback_at,
			batch_frontier = frontier
		);
	}

	for bool.[false, true] {
		direct := it;
		for Output_Action.[.REPLACE_SOURCE, .REQUEST_SHUTDOWN, .CHECK_STAGING_SHUTDOWN, .RETIRE_AND_REUSE_SESSION] {
			action := it;
			for bool.[false, true] {
				test_source_batch_storage_admission(
					direct = direct,
					replace = action == .REPLACE_SOURCE,
					shutdown = action == .REQUEST_SHUTDOWN || action == .CHECK_STAGING_SHUTDOWN,
					retire = action == .RETIRE_AND_REUSE_SESSION,
					negative_control = it,
					batch_states = !revisions
						&& !sources
						&& !source_bytes
						&& !source_identities
						&& !edits
						&& !metadata
						&& !state_list
						&& !reference_list
						&& !context_list
						&& !paths
						&& !commit
						&& !frontier,
					batch_revisions = revisions,
					batch_sources = sources,
					batch_source_bytes = source_bytes,
					batch_source_identities = source_identities,
					batch_edits = edits,
					batch_metadata = metadata,
					metadata_callback_at = metadata_callback_at,
					sequential_edits = sequential_edits,
					later_event = later_event,
					batch_pair = batch_pair,
					shutdown_guard = action == .CHECK_STAGING_SHUTDOWN,
					event_kind = event_kind,
					batch_state_list = state_list,
					batch_reference_list = reference_list,
					batch_context_list = context_list,
					batch_paths = paths,
					new_document = new_document,
					path_error = path_error,
					batch_commit = commit,
					commit_callback_at = commit_callback_at,
					batch_frontier = frontier
				);
			}
		}
	}
}

Pool_Cleanup_Probe :: struct {
	released_world: Service.Handle(.WORLD);
	retained_source_bytes_at_free: s64;
	// Borrowed service/session fixture whose owner allocation is being freed.
	fixture: Fixture;
	// Fixture-retained world used to verify reentrant reads and handle mutations.
	world: Service.Handle(.WORLD);
	// Optional released waiter whose stale handle must be observable before its backing delegate free.
	released_waiter: Service.Handle(.WAITER);
	released_ticket: Service.Handle(.TICKET);
	released_result: Service.Handle(.RESULT);
	terminal_retirement: *Drain_Fixture;
	historical_world_retirement: bool;
	reuse_retired_session_slot: bool;
	shutdown_during_free: bool;
	shutdown_before_free: bool;
	shutdown: Service.Handle(.SHUTDOWN);
	// Whether the cleanup callback confirmed `released_waiter` was already invalidated.
	waiter_invalidated: bool;
	// Optional protected source whose bytes and reference count are inspected by the callback.
	source: *Service.Source_Backing;
	// Observed `source.references` before the callback's allocation and mutation steps.
	source_references: s64;
	// Expected bytes for the optional `source` readability check; borrowed from the fixture.
	source_bytes: []u8;
	// Whether the callback found `source.bytes` equal to `source_bytes`.
	source_readable: bool;

	// Exact delegate allocation address, including its `Owned_Allocation` header, targeted by the free spy.
	memory: *void;
	// Arm the delegate spy to capture the next owner allocation into `memory`.
	allocation_pending: bool;
	// Expected owner payload size, excluding the `Owned_Allocation` header.
	allocation_size: s64 = size_of(Pool);
	// One-based hook allocation ordinal to capture; zero leaves targeting to fixture setup.
	capture_at: s64;
	// One-based hook allocation ordinal to reject; zero disables injected rejection.
	reject_at: s64;
	// Allocation-hook invocations observed for the selected backing stage.
	allocations: s64;
	// Cleanup callbacks that completed all enabled observations and actions.
	callbacks: s64;
	// Frees of the exact `memory` allocation, counted only after the delegate returns.
	frees: s64;

	// Run the cleanup callback inline instead of on a separate progress-checking thread.
	direct: bool;
	// Negative control that skips callback execution while retaining exact-free accounting.
	suppress_callback: bool;
	// Whether the callback completed inline or its thread finished within the progress deadline.
	gate_progress: bool;
	// Whether the callback could read the retained `world` through the public service API.
	readable: bool;
	// Exercise owner allocation/free reentry from the cleanup callback.
	allocate: bool;
	// Whether the requested owner allocation/free step completed.
	allocated: bool;
	// Exercise public world-handle retain/release reentry after the allocation step.
	mutate: bool;
	// Whether the requested handle retain/release step completed successfully.
	mutated: bool;

	// Blocking-thread control that intentionally holds the heap only after callback observations finish.
	hold_heap_gate: bool;
	// Whether the callback remained unfinished while its explicit allocation faced the held heap gate.
	heap_blocked: bool;
	// Fixture-owned readiness semaphore: session/source/world observations have finished before the heap hold.
	heap_entered: Semaphore;
	// Spy-owned semaphore releasing the callback after the probe acquires the heap gate.
	heap_continue: Semaphore;
	// Spy-owned semaphore signaled immediately before the callback's explicit owner allocation.
	heap_attempted: Semaphore;

	// Session admission pins observed under the session gate before callback allocation/mutation.
	active_admissions: s64;
	// Resource charges observed alongside `active_admissions`, before any callback actions change them.
	ledger: Service.Resource_Ledger;
	// Optional additional lifecycle/frontier/retirement action, run after allocation and handle mutation.
	job: Output_Interleaving;
}

Storage_Cleanup_Case :: enum {
	PRIVATE_LIST;
	DISCARDED_TRANSFER;
	REPLACED_LIST;
}

cleanup_callback_running :: (probe: *Pool_Cleanup_Probe) -> bool {
	running: bool;
	Service.with_lock(
		*allocation_ledger.gate,
		#code {
			running = probe.memory && !probe.frees && allocation_ledger.pool_cleanup != probe;
		}
	);

	return running;
}

storage_cleanup_allocation_probe :: (size: s64, data: *void) -> bool {
	probe := data.(*Pool_Cleanup_Probe);
	Service.with_lock(
		*allocation_ledger.gate,
		#code {
			probe.allocations += 1;
			if probe.allocations == probe.capture_at {
				assert(!allocation_ledger.pool_cleanup && !probe.memory);
				probe.allocation_size = size;
				probe.allocation_pending = true;
				allocation_ledger.pool_cleanup = probe;
			}
		}
	);

	return probe.allocations != probe.reject_at;
}

metadata_cleanup_allocation_probe :: (size: s64, data: *void) -> bool {
	pool: Pool;
	return storage_cleanup_allocation_probe(pool.memblock_size, data);
}

test_source_batch_storage_cleanup :: (
	direct := false,
	negative_control := false,
	action: Output_Action = .NONE
) {
	assert(action == .NONE || action == .CHECK_STAGING_SHUTDOWN || action == .RETIRE_AND_REUSE_SESSION);
	active_lifecycle := action != .NONE && !negative_control;
	retired := active_lifecycle && action == .RETIRE_AND_REUSE_SESSION;
	for Storage_Cleanup_Case.[.PRIVATE_LIST, .DISCARDED_TRANSFER, .REPLACED_LIST] {
		scenario := it;
		test := prepared_retain(.WORLD, .ARRAYS);
		fixture := test.drain.fixture;
		while true {
			full: bool;
			count: s64;
			Service.with_lock(
				*fixture.session.gate,
				#code {
					count = fixture.session.provider.batch_storage.count;
					full = count == fixture.session.provider.batch_storage.allocated;
				}
			);

			if full {
				break;
			}


			ticket := submit(fixture, tprint("answer :: %;", 100 + count));
			observation := await(fixture, ticket);
			assert(observation.update.kind == .PUBLISHED);
			Service.free_observation(*observation);
			release(fixture, ticket);
		}

		batch := Service.begin_batch(fixture.host);
		assert(Service.set_overlay(*batch, "a.jai", "answer :: 77;"));
		probe := Pool_Cleanup_Probe.{
			fixture = fixture,
			world = test.drain.world,
			direct = direct,
			suppress_callback = negative_control,
			allocate = true,
			mutate = true,
			capture_at = ifx scenario == .PRIVATE_LIST
				then 1
				else ifx scenario == .DISCARDED_TRANSFER
					then 2
					else 0,
			job = .{
				drain = test.drain,
				action = action,
				active_source_retirement = retired,
			},
		};

		if scenario == .REPLACED_LIST {
			Service.with_lock(
				*fixture.session.gate,
				#code {
					probe.memory = fixture.session.provider.batch_storage.data.(*u8) - size_of(Service.Owned_Allocation);
				}
			);

			Service.with_lock(
				*allocation_ledger.gate,
				#code {
					assert(!allocation_ledger.pool_cleanup && table_contains(*allocation_ledger.sizes, probe.memory));
					allocation_ledger.pool_cleanup = *probe;
				}
			);
		}

		output_probe := Output_Probe.{fail_at = ifx scenario == .DISCARDED_TRANSFER then 1 else 0};
		allocator := open_output_probe(*output_probe);
		before: Service.Resource_Ledger;
		Service.with_lock(
			*fixture.session.gate,
			#code {
				before = fixture.session.ledger;
				fixture.session.faults.source_batch_storage_allocation_hook = storage_cleanup_allocation_probe;
				fixture.session.faults.source_batch_storage_allocation_data = *probe;
				fixture.session.faults.allow_active_session_release = retired;
			}
		);

		ok, accepted, error := Service.submit_source_batch(
			fixture.host.service,
			fixture.host.session,
			receipt_source_batch(batch)
			,, allocator
		);

		assert(ok == (scenario != .DISCARDED_TRANSFER));
		assert(probe.allocations == 2 && probe.memory && !probe.allocation_pending);
		assert(probe.job.ok == active_lifecycle);
		if negative_control {
			assert(!probe.callbacks && !probe.gate_progress && !probe.allocated && !probe.mutated);
		} else {
			assert(probe.callbacks == 1 && probe.gate_progress && probe.readable && probe.allocated && probe.mutated);
			assert(probe.active_admissions == 1);
			assert(probe.ledger.live[Service.Limit_Name.LIVE_HANDLES] == before.live[Service.Limit_Name.LIVE_HANDLES] + xx ok);
			assert(probe.ledger.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] == before.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] + 1);
		}

		Service.with_lock(
			*allocation_ledger.gate,
			#code {
				assert(probe.frees == 1 && !allocation_ledger.pool_cleanup);
			}
		);

		Service.with_lock(
			*fixture.session.gate,
			#code {
				fixture.session.faults.source_batch_storage_allocation_hook = null;
				fixture.session.faults.source_batch_storage_allocation_data = null;
				fixture.session.faults.allow_active_session_release = false;
				assert(!fixture.session.active_admissions);
				assert(fixture.session.ledger.live[Service.Limit_Name.LIVE_HANDLES] == before.live[Service.Limit_Name.LIVE_HANDLES] + xx ok + xx retired);
				assert(fixture.session.ledger.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] == before.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS]);
				if active_lifecycle {
					assert(fixture.session.lifecycle != .OPEN);
				}

				if !ok {
					assert(Service.bytes_equal(fixture.session.provider.accepted_frontier, batch.description.accepted_frontier));
					if !active_lifecycle {
						assert(fixture.session.ledger.live[Service.Limit_Name.IN_FLIGHT_OPERATIONS] == before.live[Service.Limit_Name.IN_FLIGHT_OPERATIONS]);
					}
				}
			}
		);

		if ok {
			observation := await(fixture, accepted.ticket);
			assert(observation.update.kind == .PUBLISHED || active_lifecycle && observation.update.kind == .CANCELLED && observation.update.cancellation == .SHUTDOWN);
			if observation.update.kind == .PUBLISHED {
				world := world_of(fixture, accepted.ticket);
				read_ok, description := Service.read_world(fixture.host.service, world);
				assert(read_ok && description.members.count == 1 && Service.bytes_equal(description.members[0].source.bytes, xx "answer :: 77;"));
				release(fixture, world);
			}

			Service.free_observation(*observation);
			release(fixture, accepted.ticket);
		} else {
			assert(!accepted.ticket.owner_token && !accepted.frontier.count && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
		}

		assert(Service.read_world(fixture.host.service, test.drain.world));
		if retired {
			observation := await(fixture, probe.job.coordinator_shutdown);
			assert(observation.kind == .SHUTDOWN);
			Service.free_observation(*observation);
			release(fixture, probe.job.coordinator_shutdown);
			assert(Service.read_world(fixture.host.service, probe.job.replacement_world));
			release(fixture, probe.job.replacement_world);
		}

		free(accepted.frontier.data,, allocator);
		free(error.path.data,, allocator);
		free(error.document.data,, allocator);
		close_output_probe(*output_probe);
		if retired {
			for test.held {
				release(fixture, it);
			}

			array_free(test.held);
			release(fixture, test.source);
			finish_drain(test.drain, session_released = true);
		} else {
			finish_retain(test);
		}
	}

	print(
		"X5 actual transfer-list private/discard/replacement frees/allocating reentry (direct = %, negative control = %, action = %) \e[92mPASS\e[0m\n",
		direct,
		negative_control,
		action
	);
}

pool_cleanup_allocation_probe :: (size: s64, data: *void) -> bool {
	probe := data.(*Pool_Cleanup_Probe);
	assert(size == size_of(Pool));
	Service.with_lock(
		*allocation_ledger.gate,
		#code {
			probe.allocations += 1;
			if !probe.memory {
				assert(!allocation_ledger.pool_cleanup);
				probe.allocation_pending = true;
				allocation_ledger.pool_cleanup = probe;
			}
		}
	);

	return true;
}

pool_cleanup_job :: (thread: *Thread) -> s64 {
	probe := thread.data.(*Pool_Cleanup_Probe);
	Service.with_lock(
		*probe.fixture.session.gate,
		#code {
			probe.active_admissions = probe.fixture.session.active_admissions;
			probe.ledger = probe.fixture.session.ledger;
			if probe.source {
				probe.source_references = probe.source.references;
				probe.source_readable = Service.bytes_equal(probe.source.bytes, probe.source_bytes);
			}
		}
	);

	probe.readable = Service.read_world(probe.fixture.host.service, probe.world);
	if probe.released_world.owner_token {
		ok, _, error := Service.read_world(probe.fixture.host.service, probe.released_world);
		assert(!ok && error.code == .INVALID_HANDLE && error.handle_kind == .WORLD);
	}

	if probe.released_ticket.owner_token {
		ok, observation, error := Service.poll(probe.fixture.host.service, probe.released_ticket);
		assert(!ok && error.code == .INVALID_HANDLE && error.handle_kind == .TICKET);
	}

	if probe.released_result.owner_token {
		ok, description, error := Service.read_result(probe.fixture.host.service, probe.released_result);
		assert(!ok && error.code == .INVALID_HANDLE && error.handle_kind == .RESULT);
	}

	if probe.released_waiter.owner_token {
		ok, observation, error := Service.poll(probe.fixture.host.service, probe.released_waiter);
		probe.waiter_invalidated = !ok && error.code == .INVALID_HANDLE && error.handle_kind == .WAITER;
		assert(probe.waiter_invalidated);
	}

	if probe.hold_heap_gate {
		signal(*probe.heap_entered);
		assert(wait_for(*probe.heap_continue, 10_000) == .SUCCESS, "\e[91mCleanup callback was not released to attempt its owner allocation.\e[0m");
	}

	if probe.allocate {
		allocator := Service.owner_allocator(probe.fixture.session);
		if probe.hold_heap_gate {
			signal(*probe.heap_attempted);
		}

		storage := Service.try_source_batch_pool(allocator);
		assert(!!storage);
		free(storage,, allocator);
		probe.allocated = true;
	}

	if probe.mutate {
		retained, handle := Service.retain(probe.fixture.host.service, probe.world);
		assert(retained);
		probe.mutated = Service.release(probe.fixture.host.service, handle);
		assert(probe.mutated);
	}

	if probe.job.action != .NONE {
		job_thread := Thread.{data = *probe.job};
		output_interleaving_job(*job_thread);
	}

	if probe.retained_source_bytes_at_free {
		assert(read_source_quota(probe.fixture) == probe.retained_source_bytes_at_free);
	}

	if probe.shutdown_during_free {
		check_shutdown_at_terminal_free(probe);
	}

	if probe.terminal_retirement {
		retire_session_at_terminal_free(probe);
	}

	if probe.historical_world_retirement {
		retire_session_with_surviving_world(probe);
		release(probe.fixture, probe.world);
		assert_retirement_call_pin(probe);
	}

	probe.callbacks += 1;
	return 0;
}

Terminal_Free_Target :: enum {
	UPDATE_OPERATION;
	QUERY_OPERATION;
	QUERY_WAITERS;
	RESULT;
}

Historical_World_Free_Target :: enum {
	WORLD;
	MEMBERS;
	SYNTAX;
	FILENAME;
	SOURCE_BYTES;
	SOURCE_RECORD;
	SOURCE_REVISION;
	PARSED_SOURCE;
	PARSED_FILENAME;
	PARSED_OWNER;
	PARSED_SNAPSHOT;
	NODE_PROJECTION;
	TOKEN_PROJECTION;
	TOKEN_RECORDS;
	NODE_PROJECTION_BLOCK;
	INDEX_RECORD;
	INDEX_ENTRIES;
	DIAGNOSTICS_PROJECTION;
	DIAGNOSTIC_RECORDS;
	DIAGNOSTIC_TOKEN_PROJECTION;
	RAW_DIAGNOSTIC_RECORDS;
	DIAGNOSTIC_TOKEN_RECORDS;
	DIAGNOSTIC_INSERTED_TOKENS;
	DIAGNOSTIC_RECOVERIES;
	SNAPSHOT_INSERTED_TOKENS;
	SNAPSHOT_RECOVERIES;
	PARSER_STORAGE_BLOCK;
}

read_source_quota :: (fixture: Fixture) -> s64 {
	quota := *fixture.session.source_quota;
	bytes: s64;
	Service.with_lock(*quota.gate, #code { bytes = quota.bytes; });
	return bytes;
}

test_historical_world_owner_frees :: (
	$shutdown_overlap := false,
	$retirement_overlap := false,
	$source_backing := false,
	$source_revision := false,
	$parsed_backing := false,
	$snapshot_backing := false,
	$auxiliary_backing := false,
	$diagnostic_backing := false,
	$recovery_backing := false
) {
	#assert !shutdown_overlap || !retirement_overlap;
	#assert !source_revision || source_backing;
	#assert !parsed_backing || !source_backing;
	#assert !snapshot_backing || (!source_backing && !parsed_backing);
	targets := Historical_World_Free_Target.[
		.WORLD, .MEMBERS, .SYNTAX, .FILENAME,
		.SOURCE_BYTES, .SOURCE_RECORD, .SOURCE_REVISION,
		.PARSED_SOURCE, .PARSED_FILENAME, .PARSED_OWNER, .PARSED_SNAPSHOT,
		.NODE_PROJECTION, .TOKEN_PROJECTION, .TOKEN_RECORDS, .NODE_PROJECTION_BLOCK,
		.INDEX_RECORD, .INDEX_ENTRIES, .DIAGNOSTICS_PROJECTION,
		.DIAGNOSTIC_RECORDS, .DIAGNOSTIC_TOKEN_PROJECTION, .RAW_DIAGNOSTIC_RECORDS, .DIAGNOSTIC_TOKEN_RECORDS,
		.DIAGNOSTIC_INSERTED_TOKENS, .DIAGNOSTIC_RECOVERIES, .SNAPSHOT_INSERTED_TOKENS, .SNAPSHOT_RECOVERIES, .PARSER_STORAGE_BLOCK,
	];
	cases := 0;
	for targets {
		target := it;
		diagnostic_target := target == .DIAGNOSTIC_RECORDS || target == .DIAGNOSTIC_TOKEN_PROJECTION
			|| target == .RAW_DIAGNOSTIC_RECORDS || target == .DIAGNOSTIC_TOKEN_RECORDS;
		if diagnostic_target != diagnostic_backing {
			continue;
		}


		diagnostic_recovery := target == .DIAGNOSTIC_INSERTED_TOKENS || target == .DIAGNOSTIC_RECOVERIES;
		snapshot_recovery := target == .SNAPSHOT_INSERTED_TOKENS || target == .SNAPSHOT_RECOVERIES;
		if (
			(diagnostic_recovery || snapshot_recovery || target == .PARSER_STORAGE_BLOCK) != recovery_backing
			|| target == .PARSER_STORAGE_BLOCK && retirement_overlap
		) {
			continue;
		}


		parser_target := target == .PARSED_SOURCE || target == .PARSED_FILENAME || target == .PARSED_OWNER;
		snapshot_target := target == .NODE_PROJECTION || target == .TOKEN_PROJECTION || target == .TOKEN_RECORDS;
		auxiliary_target := target == .INDEX_RECORD || target == .INDEX_ENTRIES || target == .DIAGNOSTICS_PROJECTION;
		if target == .NODE_PROJECTION_BLOCK {
			snapshot_target = shutdown_overlap || retirement_overlap;
			auxiliary_target = !snapshot_target;
		}


		if target == .PARSED_SNAPSHOT {
			parser_target = shutdown_overlap || retirement_overlap;
			snapshot_target = !parser_target;
		}

		if parser_target != parsed_backing || snapshot_target != snapshot_backing || auxiliary_target != auxiliary_backing {
			continue;
		}


		if (target == .SOURCE_BYTES || target == .SOURCE_RECORD || target == .SOURCE_REVISION) != source_backing {
			continue;
		}


		if (target == .SOURCE_REVISION) != source_revision {
			continue;
		}


		for bool.[false, true] {
			direct := it;
			for bool.[false, true] {
				suppressed := !shutdown_overlap && !retirement_overlap && it;
				shutdown_first := shutdown_overlap && it;
				fixture := open("historical-world-owner-free");
				OLD_SOURCE :: "answer :: 42;";
				old_source := ifx diagnostic_recovery || snapshot_recovery
					then "value :: ("
					else ifx diagnostic_backing
						then "answer :: ;"
						else OLD_SOURCE;
				old_ticket := submit(fixture, old_source);
				old_world := world_of(fixture, old_ticket);
				release(fixture, old_ticket);
				if parsed_backing || snapshot_backing || auxiliary_backing || snapshot_recovery {
					started := query(fixture, old_world, .SYNTAX_SNAPSHOT);
					assert(started.kind == .AVAILABLE);
					release(fixture, started.result);
				}

				if target == .DIAGNOSTICS_PROJECTION || diagnostic_backing || diagnostic_recovery {
					started := query(fixture, old_world, .SYNTAX_DIAGNOSTICS);
					assert(started.kind == .PENDING);
					observation := await(fixture, started.waiter);
					assert(observation.query.kind == .AVAILABLE);
					Service.free_observation(*observation);
					release(fixture, started.waiter);
				}

				new_ticket := submit(fixture, "next :: 99;");
				new_world := world_of(fixture, new_ticket);
				probe := Pool_Cleanup_Probe.{
					fixture = fixture,
					world = new_world,
					released_world = old_world,
					direct = direct,
					suppress_callback = suppressed,
					allocate = true,
					mutate = true,
					shutdown_during_free = shutdown_overlap,
					shutdown_before_free = shutdown_first,
					historical_world_retirement = retirement_overlap,
					reuse_retired_session_slot = retirement_overlap && it,
				};
				if retirement_overlap {
					ok, shutdown := Service.request_shutdown(fixture.host.service, fixture.host.session);
					assert(ok);
					observation := await(fixture, shutdown);
					assert(observation.kind == .SHUTDOWN && fixture.session.lifecycle == .STOPPED);
					Service.free_observation(*observation);
					release(fixture, shutdown);
					release(fixture, new_ticket);
				}

				held_ticket: Service.Handle(.TICKET);
				if shutdown_first {
					Service.arm_pause(fixture.session, .PUBLICATION);
					held_ticket = submit(fixture, "held :: 100;");
					assert(Service.await_pause(fixture.session, .PUBLICATION));
					ok, shutdown := Service.request_shutdown(fixture.host.service, fixture.host.session);
					assert(ok);
					probe.shutdown = shutdown;
				}

				payload: *void;
				Service.with_lock(
					*fixture.session.gate,
					#code {
						world := fixture.session.registrations[old_world.slot].world;
						if target == {
							case .WORLD;
								payload = world;

							case .MEMBERS;
								payload = world.members.data;

							case .SYNTAX;
								payload = world.syntax.data;

							case .FILENAME;
								assert(world.members.count == 1);
								payload = world.members[0].filename.data;

							case .PARSED_SNAPSHOT;
								assert(world.syntax.count == 1 && !!world.syntax[0].snapshot);
								payload = world.syntax[0].snapshot;

							case .INDEX_RECORD; #through;
							case .INDEX_ENTRIES;
								assert(world.syntax.count == 1 && !!world.syntax[0].index);
								index := world.syntax[0].index;
								payload = ifx target == .INDEX_RECORD
									then index.(*void)
									else index.entries.data.(*void);

							case .DIAGNOSTIC_RECORDS;			#through;
							case .DIAGNOSTIC_TOKEN_PROJECTION;	#through;
							case .RAW_DIAGNOSTIC_RECORDS;		#through;
							case .DIAGNOSTIC_TOKEN_RECORDS;		#through;
							case .DIAGNOSTICS_PROJECTION;
								assert(world.syntax.count == 1 && !!world.syntax[0].diagnostics);
								projection := world.syntax[0].diagnostics;
								if target == {
									case .DIAGNOSTICS_PROJECTION;
										payload = projection;

									case .DIAGNOSTIC_RECORDS;
										assert(!!projection.records.count);
										payload = projection.records.data;

									case .DIAGNOSTIC_TOKEN_PROJECTION;
										payload = projection.tokens;

									case .RAW_DIAGNOSTIC_RECORDS;
										assert(!!projection.tokens.diagnostics.count);
										payload = projection.tokens.diagnostics.data;

									case .DIAGNOSTIC_TOKEN_RECORDS;
										assert(!!projection.tokens.tokens.count);
										payload = projection.tokens.tokens.data;
								}

							case .DIAGNOSTIC_INSERTED_TOKENS;	#through;
							case .DIAGNOSTIC_RECOVERIES;		#through;
							case .SNAPSHOT_INSERTED_TOKENS;		#through;
							case .SNAPSHOT_RECOVERIES;
								assert(world.syntax.count == 1);
								syntax := *world.syntax[0];
								tokens := ifx diagnostic_recovery
									then syntax.diagnostics.tokens
									else syntax.snapshot.token_projection;

								assert(!!tokens.synthetic_tokens.count && !!tokens.recoveries.count);
								payload = ifx target == .DIAGNOSTIC_INSERTED_TOKENS || target == .SNAPSHOT_INSERTED_TOKENS
									then tokens.synthetic_tokens.data.(*void)
									else tokens.recoveries.data.(*void);

							case .PARSER_STORAGE_BLOCK;
								assert(world.syntax.count == 1 && !!world.syntax[0].owner);
								tokens := world.syntax[0].owner.parsed.tokens;
								assert(!!tokens.count);
								payload = tokens.data.(*Service.Syntax_Backing) - 1;

							case .NODE_PROJECTION;			#through;
							case .TOKEN_PROJECTION;			#through;
							case .NODE_PROJECTION_BLOCK;	#through;
							case .TOKEN_RECORDS;
								assert(world.syntax.count == 1 && !!world.syntax[0].snapshot);
								snapshot := world.syntax[0].snapshot;
								assert(!!snapshot.node_projection && !!snapshot.token_projection && !!snapshot.token_projection.tokens.count);
								if target == {
									case .NODE_PROJECTION;
										payload = snapshot.node_projection;

									case .TOKEN_PROJECTION;
										payload = snapshot.token_projection;

									case .TOKEN_RECORDS;
										payload = snapshot.token_projection.tokens.data;

									case .NODE_PROJECTION_BLOCK;
										payload = snapshot.node_projection.storage.used_memblocks;
								}

							case .PARSED_SOURCE;	#through;
							case .PARSED_FILENAME;	#through;
							case .PARSED_OWNER;
								assert(world.syntax.count == 1 && !!world.syntax[0].owner);
								owner := world.syntax[0].owner;
								if target == {
									case .PARSED_SOURCE;
										payload = owner.source.data;

									case .PARSED_FILENAME;
										payload = owner.filename.data;

									case .PARSED_OWNER;
										payload = owner;
								}

							case .SOURCE_BYTES;		#through;
							case .SOURCE_REVISION;	#through;
							case .SOURCE_RECORD;
								assert(world.members.count == 1);
								backing := world.members[0].source;
								assert(backing.quota == *fixture.session.source_quota && backing.bytes.count == OLD_SOURCE.count);
								if target == {
									case .SOURCE_BYTES;
										payload = backing.bytes.data;

									case .SOURCE_REVISION;
										payload = backing.revision.data;

									case .SOURCE_RECORD;
										payload = backing;
								}
						}
					}
				);

				assert(!!payload);
				if source_backing {
					probe.retained_source_bytes_at_free = read_source_quota(fixture);
					assert(probe.retained_source_bytes_at_free > OLD_SOURCE.count);
				}

				probe.memory = payload.(*u8) - size_of(Service.Owned_Allocation);
				Service.with_lock(
					*allocation_ledger.gate,
					#code {
						assert(!allocation_ledger.pool_cleanup && table_contains(*allocation_ledger.sizes, probe.memory));
						allocation_ledger.pool_cleanup = *probe;
					}
				);

				release(fixture, old_world);
				assert(probe.frees == 1 && probe.callbacks == (ifx suppressed then 0 else 1));
				assert(probe.gate_progress == !suppressed && probe.readable == !suppressed);
				assert(probe.allocated == !suppressed && probe.mutated == !suppressed);
				if source_backing && !retirement_overlap {
					assert(read_source_quota(fixture) == probe.retained_source_bytes_at_free - OLD_SOURCE.count);
				}

				if shutdown_overlap {
					assert(thread_is_done(*fixture.session.reaper, 10_000));
					observation := await(fixture, probe.shutdown);
					assert(observation.kind == .SHUTDOWN && fixture.session.lifecycle == .STOPPED);
					Service.free_observation(*observation);
					release(fixture, probe.shutdown);
					if shutdown_first {
						release(fixture, held_ticket);
					}
				}

				if retirement_overlap {
					assert(!fixture.host.service.sessions.count);
					assert(!fixture.host.service.owned_allocations && !fixture.host.service.owned_bytes);
					assert_no_owned_allocations();
				} else {
					release(fixture, new_world);
					release(fixture, new_ticket);
					close(fixture);
				}

				cases += 1;
			}
		}
	}

	print(
		"X3/X5/X8 historical exact frees (source %, revision %, parsed %, snapshot %, auxiliary %, diagnostic %, recovery %, shutdown %, retirement %, % cases) \e[92mPASS\e[0m\n",
		source_backing,
		source_revision,
		parsed_backing,
		snapshot_backing,
		auxiliary_backing,
		diagnostic_backing,
		recovery_backing,
		shutdown_overlap,
		retirement_overlap,
		cases
	);
}

check_shutdown_at_terminal_free :: (probe: *Pool_Cleanup_Probe) {
	fixture := probe.fixture;
	service := fixture.host.service;
	if probe.shutdown_before_free {
		Service.resume_pause(fixture.session, .PUBLICATION);
	} else {
		ok, shutdown := Service.request_shutdown(service, fixture.host.session);
		assert(ok);
		probe.shutdown = shutdown;
	}

	Service.with_lock(
		*fixture.session.gate,
		#code {
			session := fixture.session;
			for 1..100 {
				if session.worker_joined {
					break;
				}


				Service.wait_changed(session, 100_000_000);
			}

			assert(session.worker_joined && session.cleanup_pins == 1 && session.lifecycle == .DRAINING);
		}
	);

	ok, waited := Service.wait(
		service,
		probe.shutdown,
		.{clock_identity = service.clock_identity, nanoseconds = 0}
	);

	assert(ok && waited.timed_out && waited.observation.phase == .DRAINING);
	Service.free_observation(*waited.observation);
	released, error := Service.release(service, fixture.host.session);
	assert(!released && error.code == .ACTIVE_SESSION);
}

retire_session_with_surviving_world :: (probe: *Pool_Cleanup_Probe) {
	fixture := probe.fixture;
	service := fixture.host.service;
	handle := fixture.host.session;
	release(fixture, handle);
	if probe.reuse_retired_session_slot {
		retained, replacement := Service.retain(service, probe.world);
		assert(retained && replacement.slot == handle.slot && replacement.generation != handle.generation);
		assert(Service.read_world(service, replacement));
		release(fixture, replacement);
	}

	ok, description, error := Service.describe_session(service, handle);
	assert(!ok && error.code == .INVALID_HANDLE && !description.session_identity.count);
	assert(Service.read_world(service, probe.world));
}

retire_session_at_terminal_free :: (probe: *Pool_Cleanup_Probe) {
	drain := probe.terminal_retirement.*;
	fixture := drain.fixture;
	retire_session_with_surviving_world(probe);
	if !probe.released_ticket.owner_token {
		release(fixture, drain.ticket);
	}

	if !probe.released_waiter.owner_token {
		release(fixture, drain.first);
	}

	release(fixture, drain.second);
	release(fixture, drain.world);
	assert_retirement_call_pin(probe);
}

assert_retirement_call_pin :: (probe: *Pool_Cleanup_Probe) {
	fixture := probe.fixture;
	service := fixture.host.service;
	Service.with_lock(
		*service.directory,
		#code {
			assert(service.sessions.count == 1 && service.sessions[0] == fixture.session);
			assert(fixture.session.directory_retiring && fixture.session.call_pins == 1);
		}
	);

	Service.with_lock(
		*allocation_ledger.gate,
		#code {
			assert(table_contains(*allocation_ledger.sizes, probe.memory));
		}
	);
}

test_terminal_owner_frees :: ($shutdown_overlap := false, $retirement_overlap := false) {
	#assert !shutdown_overlap || !retirement_overlap;
	for Terminal_Free_Target.[.UPDATE_OPERATION, .QUERY_OPERATION, .QUERY_WAITERS, .RESULT] {
		target := it;
		for bool.[false, true] {
			direct := it;
			for bool.[false, true] {
				shutdown_first := shutdown_overlap && it;
				suppressed := !shutdown_overlap && !retirement_overlap && it;
				reuse_slot := retirement_overlap && it;
				drain := prepared_drain("terminal-owner-free");
				fixture := drain.fixture;
				result: Service.Handle(.RESULT);
				if target == .RESULT {
					started := query(fixture, drain.world, .SYNTAX_SNAPSHOT);
					assert(started.kind == .AVAILABLE);
					result = started.result;
				}

				probe := Pool_Cleanup_Probe.{
					fixture = fixture,
					world = drain.world,
					direct = direct,
					suppress_callback = suppressed,
					allocate = true,
					mutate = true,
					shutdown_during_free = shutdown_overlap,
					shutdown_before_free = shutdown_first,
					terminal_retirement = ifx retirement_overlap then *drain,
					reuse_retired_session_slot = reuse_slot,
				};

				if retirement_overlap {
					ok, shutdown := Service.request_shutdown(fixture.host.service, fixture.host.session);
					assert(ok);
					observation := await(fixture, shutdown);
					assert(observation.kind == .SHUTDOWN);
					Service.free_observation(*observation);
					release(fixture, shutdown);
				}

				held_ticket: Service.Handle(.TICKET);
				if shutdown_first {
					Service.arm_pause(fixture.session, .PUBLICATION);
					held_ticket = submit(fixture, "next :: 99;");
					assert(Service.await_pause(fixture.session, .PUBLICATION));
					ok, shutdown := Service.request_shutdown(fixture.host.service, fixture.host.session);
					assert(ok);
					probe.shutdown = shutdown;
				}

				barrier_ticket: Service.Handle(.TICKET);
				if !shutdown_overlap && !retirement_overlap {
					Service.arm_pause(fixture.session, .SELECTED);
					barrier_ticket = submit(fixture, "barrier :: 99;");
					assert(Service.await_pause(fixture.session, .SELECTED));
				}

				payload: *void;
				Service.with_lock(
					*fixture.session.gate,
					#code {
						if target == {
							case .UPDATE_OPERATION;
								probe.released_ticket = drain.ticket;
								payload = fixture.session.registrations[drain.ticket.slot].operation;
							case .RESULT;
								probe.released_result = result;
								payload = fixture.session.registrations[result.slot].result;
							case .QUERY_OPERATION; #through;
							case .QUERY_WAITERS;
								probe.released_waiter = drain.first;
								operation := fixture.session.registrations[drain.first.slot].operation;
								assert(operation.terminal && operation.registrations == 1 && !operation.waiters.count);
								payload = ifx target == .QUERY_WAITERS then operation.waiters.data.(*void) else operation.(*void);
						}
					}
				);

				assert(!!payload);
				probe.memory = payload.(*u8) - size_of(Service.Owned_Allocation);
				Service.with_lock(
					*allocation_ledger.gate,
					#code {
						assert(!allocation_ledger.pool_cleanup && table_contains(*allocation_ledger.sizes, probe.memory));
						allocation_ledger.pool_cleanup = *probe;
					}
				);

				if target == {
					case .UPDATE_OPERATION;
						release(fixture, drain.ticket);
					case .RESULT;
						release(fixture, result);
					case .QUERY_OPERATION; #through;
					case .QUERY_WAITERS;
						release(fixture, drain.first);
				}

				assert(
					probe.frees == 1 && probe.callbacks == (ifx suppressed then 0 else 1),
					"Terminal free target %: frees %, callbacks %, direct %, suppressed %, shutdown overlap %, shutdown first %, retirement overlap %.",
					target,
					probe.frees,
					probe.callbacks,
					direct,
					suppressed,
					shutdown_overlap,
					shutdown_first,
					retirement_overlap
				);

				assert(probe.gate_progress == !suppressed && probe.readable == !suppressed);
				assert(probe.allocated == !suppressed && probe.mutated == !suppressed);
				if barrier_ticket.owner_token {
					Service.resume_pause(fixture.session, .SELECTED);
					observation := await(fixture, barrier_ticket);
					assert(observation.update.kind == .PUBLISHED);
					Service.free_observation(*observation);
					release(fixture, barrier_ticket);
				}

				if shutdown_overlap {
					assert(thread_is_done(*fixture.session.reaper, 10_000));
					observation := await(fixture, probe.shutdown);
					assert(observation.kind == .SHUTDOWN && fixture.session.lifecycle == .STOPPED);
					Service.free_observation(*observation);
					release(fixture, probe.shutdown);
					if shutdown_first {
						release(fixture, held_ticket);
					}
				}

				if retirement_overlap {
					assert(!fixture.host.service.sessions.count);
					assert(!fixture.host.service.owned_allocations && !fixture.host.service.owned_bytes);
					assert_no_owned_allocations();
				} else {
					finish_drain(drain, first_released = !!probe.released_waiter.owner_token, ticket_released = target == .UPDATE_OPERATION);
				}
			}
		}
	}

	print("X3/X5/X8 terminal exact frees (shutdown = %, retirement = %, 16 cases) \e[92mPASS\e[0m\n", shutdown_overlap, retirement_overlap);
}

test_source_batch_pool_cleanup :: (
	direct := false,
	retry := false,
	negative_control := false,
	list := false,
	validation := false,
	allocate := false,
	mutate := false,
	hold_heap_gate := false,
	batch_states := false,
	batch_revisions := false,
	batch_sources := false,
	batch_source_bytes := false,
	batch_source_identities := false,
	batch_edits := false,
	sequential_edits := false,
	reject_later_edit := false,
	final_scratch := false,
	new_document := false,
	action: Output_Action = .NONE,
	batch_metadata := false,
	event_kind: Service.Event_Kind = .SET_OVERLAY,
	later_event := false,
	metadata_reject_at: s64 = 0,
	batch_state_list := false,
	batch_reference_list := false,
	batch_context_list := false,
	batch_paths := false,
	path_error := false,
	batch_commit := false,
	commit_capture_at: s64 = 1,
	commit_reject_at: s64 = 0,
	batch_frontier := false,
	batch_pair := false,
	reject_transfer := false
) {
	assert(!(batch_commit && batch_frontier));
	assert(!batch_pair || batch_frontier && !new_document);
	assert(!reject_transfer || batch_frontier && !retry);
	preparation := batch_commit || batch_frontier;
	assert(
		!preparation
		|| !batch_states && !batch_revisions && !batch_sources && !batch_source_bytes && !batch_source_identities
			&& !batch_edits && !batch_metadata && !batch_state_list && !batch_reference_list && !batch_context_list
			&& !batch_paths && !later_event && !validation && action == .NONE
	);
	assert(commit_capture_at >= 1 && commit_capture_at <= 2);
	assert(!commit_reject_at || batch_commit && !retry && (commit_reject_at == 3 || commit_reject_at == 2 && commit_capture_at == 1));
	paired_preparation := batch_pair || batch_commit && !new_document;
	assert(!path_error || batch_paths && event_kind == .OBSERVE_DISK);
	assert(
		!batch_paths
		|| !batch_context_list && !batch_state_list && !batch_reference_list && !batch_states && !batch_revisions
			&& !batch_sources && !batch_source_bytes && !batch_source_identities && !batch_edits && !batch_metadata
			&& !later_event && !new_document && action == .NONE && (event_kind == .SET_OVERLAY || path_error)
	);
	assert(
		!batch_context_list
		|| !batch_state_list && !batch_reference_list && !batch_states && !batch_revisions && !batch_sources
			&& !batch_source_bytes && !batch_source_identities && !batch_edits && !batch_metadata
			&& !later_event && new_document && action == .NONE && event_kind == .SET_OVERLAY
	);
	assert(!(batch_state_list && batch_reference_list));
	assert(
		!(batch_state_list || batch_reference_list)
		|| !batch_states && !batch_revisions && !batch_sources && !batch_source_bytes && !batch_source_identities
			&& !batch_edits && !batch_metadata && !later_event && !new_document && action == .NONE
			&& event_kind == .SET_OVERLAY
	);
	assert(
		!metadata_reject_at
		|| batch_metadata
			&& !retry && !validation
			&& metadata_reject_at >= 2
			&& metadata_reject_at <= (ifx event_kind == .OBSERVE_DISK then 4 else 3) + (ifx later_event then 10 else 0)
	);
	assert(!later_event || batch_metadata);
	assert(event_kind == .SET_OVERLAY || (batch_metadata || preparation) && (event_kind == .EDIT_OVERLAY || event_kind == .OBSERVE_DISK) || path_error);
	assert(!batch_metadata || !batch_states && !batch_revisions && !batch_sources && !batch_source_bytes && !batch_source_identities && !batch_edits && action == .NONE);
	assert(action == .NONE || (batch_states || batch_revisions || batch_sources) && (action == .CHECK_STAGING_SHUTDOWN || action == .RETIRE_AND_REUSE_SESSION));
	active_lifecycle := action != .NONE && !negative_control;
	retired := active_lifecycle && action == .RETIRE_AND_REUSE_SESSION;
	pre_decision := batch_states && !new_document || validation;
	assert(!batch_states || !batch_revisions);
	assert(!batch_sources || !batch_states && !batch_revisions);
	assert(!batch_source_bytes || !batch_states && !batch_revisions && !batch_sources && action == .NONE);
	assert(!batch_source_identities || !batch_states && !batch_revisions && !batch_sources && !batch_source_bytes && action == .NONE);
	assert(!batch_edits || !batch_states && !batch_revisions && !batch_sources && !batch_source_bytes && !batch_source_identities && action == .NONE);
	assert(!sequential_edits || batch_edits);
	assert(!reject_later_edit || sequential_edits && !retry && !validation);
	assert(!final_scratch || sequential_edits && !reject_later_edit);
	assert(!new_document || (batch_states || batch_context_list || preparation) && event_kind == .SET_OVERLAY);
	assert(!list || retry);
	assert(!validation || !retry);
	assert(!hold_heap_gate || allocate && !direct && !negative_control);
	test := prepared_retain(.WORLD, .ARRAYS);
	fixture := test.drain.fixture;
	batch := Service.begin_batch(fixture.host);
	filename := ifx new_document then "added.jai" else "a.jai";
	if later_event || paired_preparation {
		assert(Service.set_overlay(*batch, "added.jai", "second :: 2;"));
	}

	assert(Service.set_overlay(*batch, filename, "answer :: 77;"));
	source := receipt_source_batch(batch);
	expected_world := "answer :: 77;";
	disk_revision: []u8;
	disk_source: *Service.Source_Backing;
	if event_kind == .OBSERVE_DISK {
		disk_revision = Service.source_revision_of(xx "answer :: 77;");
	}

	if validation {
		if later_event {
			events := NewArray(3, Service.Document_Event);
			events[0] = source.events[0];
			events[1] = source.events[1];
			events[2] = source.events[1];
			source.events = events;
		} else {
			prepare_provider_error(*source, .DUPLICATE_EVENT, .{}, .[]);
		}
	}

	probe := Pool_Cleanup_Probe.{
		fixture = fixture,
		world = test.drain.world,
		direct = direct,
		suppress_callback = negative_control,
		allocate = allocate,
		mutate = mutate,
		hold_heap_gate = hold_heap_gate,
		capture_at = ifx batch_commit
			then commit_capture_at
			else ifx final_scratch || path_error
				then 2
				else 1,
		reject_at = ifx commit_reject_at == 2
			then 2
			else ifx metadata_reject_at
				then metadata_reject_at
				else ifx reject_later_edit
					then 2
					else 0,
		job = .{
			drain = test.drain,
			action = action,
			active_source_retirement = retired,
		},
	};

	preparation_rejection := Registration_Probe.{fail_at = 1};
	if hold_heap_gate {
		init(*probe.heap_entered);
	}

	output_probe := Output_Probe.{
		fail_at = ifx retry || validation
			then 0
			else 1,
		direct = direct,
		job = .{
			drain = test.drain,
			action = ifx retry && !(active_lifecycle && pre_decision)
				then ifx list
					then .FILL_OPERATION_CAPACITY
					else .FILL_REGISTRATION_CAPACITY
				else .NONE,
		},
	};

	allocator := open_output_probe(*output_probe);
	before: Service.Resource_Ledger;
	edits: [2]Service.Range_Edit;
	documents: s64;
	contexts: s64;
	original_source: *Service.Source_Backing;
	original_references: s64;
	frontier_counter: Service.Identity_Counter;
	event_index := ifx later_event || paired_preparation
		then 1
		else 0;

	Service.with_lock(
		*fixture.session.gate,
		#code {
			before = fixture.session.ledger;
			documents = fixture.session.provider.documents.count;
			contexts = fixture.session.provider.contexts.count;
			frontier_counter = fixture.session.provider.frontier_counter;
			fixture.session.faults.allow_active_session_release = retired;
			if metadata_reject_at || preparation {
				document := ifx new_document
					then Service.harness_document(fixture.host, "a.jai")
					else batch.events[event_index].document;
				state := Service.find_document(fixture.session.provider, document);
				assert(state && state.has_overlay && state.overlay.source);
				original_source = state.overlay.source;
				original_references = original_source.references;
			}

			if batch_edits || event_kind == .EDIT_OVERLAY {
				event := *source.events[event_index];
				state := Service.find_document(fixture.session.provider, event.document);
				assert(state && state.has_overlay && state.overlay.source);
				edits[0] = .{
					end_byte = xx state.overlay.source.bytes.count,
					replacement = xx (ifx sequential_edits then "intermediate :: 1;" else "answer :: 77;"),
				};

				if sequential_edits {
					edits[1] = .{
						end_byte = xx edits[0].replacement.count,
						replacement = xx "answer :: 77;",
					};
				}

				event.kind = .EDIT_OVERLAY;
				event.edit_overlay = .{base_source_revision = state.overlay.source.revision, edits = edits};
				event.edit_overlay.edits.count = ifx sequential_edits then 2 else 1;
			} else if event_kind == .OBSERVE_DISK {
				event := *source.events[event_index];
				state := Service.find_document(fixture.session.provider, event.document);
				assert(state && state.has_overlay && state.overlay.source);
				expected_world = state.overlay.source.bytes.(string);
				disk_source = state.disk.source;
				event_source := event.source;
				event.kind = .OBSERVE_DISK;
				event.disk = Service.disk_present(
					event.source_context,
					.{
						provider_identity = fixture.session.provider.provider_namespace,
						observation_token = xx "source-callback-test",
					},
					event_source,
					disk_revision
				);
			}

			if path_error && !validation {
				source.events[event_index].disk.syntax_context = xx "unknown-context";
			}

			if batch_frontier {
				fixture.session.faults.source_batch_frontier_allocation_hook = storage_cleanup_allocation_probe;
				fixture.session.faults.source_batch_frontier_allocation_data = *probe;
				if reject_transfer {
					fixture.session.faults.source_batch_storage_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_storage_allocation_data = *preparation_rejection;
				}
			} else if batch_commit {
				fixture.session.faults.source_batch_commit_allocation_hook = storage_cleanup_allocation_probe;
				fixture.session.faults.source_batch_commit_allocation_data = *probe;
				if commit_reject_at == 3 {
					fixture.session.faults.source_batch_frontier_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_frontier_allocation_data = *preparation_rejection;
				}
			} else if batch_paths {
				fixture.session.faults.source_batch_path_allocation_hook = storage_cleanup_allocation_probe;
				fixture.session.faults.source_batch_path_allocation_data = *probe;
			} else if batch_context_list {
				fixture.session.faults.source_batch_context_list_allocation_hook = storage_cleanup_allocation_probe;
				fixture.session.faults.source_batch_context_list_allocation_data = *probe;
			} else if batch_state_list {
				fixture.session.faults.source_batch_state_list_allocation_hook = storage_cleanup_allocation_probe;
				fixture.session.faults.source_batch_state_list_allocation_data = *probe;
			} else if batch_reference_list {
				fixture.session.faults.source_batch_reference_list_allocation_hook = storage_cleanup_allocation_probe;
				fixture.session.faults.source_batch_reference_list_allocation_data = *probe;
			} else if batch_edits {
				fixture.session.faults.source_batch_edit_allocation_hook = storage_cleanup_allocation_probe;
				fixture.session.faults.source_batch_edit_allocation_data = *probe;
			} else if batch_metadata {
				fixture.session.faults.source_batch_metadata_allocation_hook = metadata_cleanup_allocation_probe;
				fixture.session.faults.source_batch_metadata_allocation_data = *probe;
			} else if batch_source_identities {
				fixture.session.faults.source_batch_source_identity_allocation_hook = storage_cleanup_allocation_probe;
				fixture.session.faults.source_batch_source_identity_allocation_data = *probe;
			} else if batch_source_bytes {
				fixture.session.faults.source_batch_source_bytes_allocation_hook = storage_cleanup_allocation_probe;
				fixture.session.faults.source_batch_source_bytes_allocation_data = *probe;
			} else if batch_sources {
				fixture.session.faults.source_batch_source_allocation_hook = storage_cleanup_allocation_probe;
				fixture.session.faults.source_batch_source_allocation_data = *probe;
			} else if batch_revisions {
				fixture.session.faults.source_batch_revisions_allocation_hook = storage_cleanup_allocation_probe;
				fixture.session.faults.source_batch_revisions_allocation_data = *probe;
			} else if batch_states {
				fixture.session.faults.source_batch_state_allocation_hook = storage_cleanup_allocation_probe;
				fixture.session.faults.source_batch_state_allocation_data = *probe;
			} else {
				fixture.session.faults.source_batch_pool_allocation_hook = pool_cleanup_allocation_probe;
				fixture.session.faults.source_batch_pool_allocation_data = *probe;
			}
		}
	);

	ok, accepted, error := Service.submit_source_batch(
		fixture.host.service,
		fixture.host.session,
		source
		,, allocator
	);

	assert(probe.memory && !probe.allocation_pending);
	allocations_per_attempt := ifx batch_metadata
		then ifx event_kind == .OBSERVE_DISK
			then 4
			else 3
		else ifx sequential_edits || batch_commit
			then 2
			else 1;
	if later_event {
		allocations_per_attempt += 10;
	}

	assert(
		probe.allocations
			== (ifx path_error
				then 2
				else ifx commit_reject_at == 2
					then 2
					else ifx metadata_reject_at
						then metadata_reject_at
						else allocations_per_attempt * (ifx retry && !active_lifecycle then 2 else 1)
			) + xx (batch_paths && validation && !path_error)
	);
	if reject_later_edit || metadata_reject_at || commit_reject_at || reject_transfer {
		assert(!ok && !output_probe.allocations);
	}

	if commit_reject_at == 3 || reject_transfer {
		assert(preparation_rejection.allocations == 1);
	}

	assert(probe.job.ok == active_lifecycle);
	if negative_control {
		assert(!probe.callbacks && !probe.gate_progress, "\e[91mMissing pool-root free callback negative control was not detected.\e[0m");
		assert(!probe.allocated && !probe.mutated);
	} else {
		assert(
			probe.callbacks == 1 && probe.gate_progress && probe.readable && probe.active_admissions == 1,
			"\e[91mConstruction free probe: callbacks %, progress %, readable %, admissions %.\e[0m",
			probe.callbacks,
			probe.gate_progress,
			probe.readable,
			probe.active_admissions
		);
		assert(probe.allocated == allocate);
		assert(probe.mutated == mutate && probe.heap_blocked == hold_heap_gate);
		assert(probe.ledger.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] == before.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] + 1);
		callback_handles := ifx path_error
			then output_probe.job.competing_worlds.count + output_probe.job.competing_tickets.count + 1
			else ifx preparation
				then output_probe.job.competing_worlds.count + output_probe.job.competing_tickets.count + xx (!!commit_reject_at || reject_transfer)
				else ifx batch_states && !new_document || batch_edits || metadata_reject_at || batch_state_list || batch_reference_list || batch_context_list || batch_paths
					then 1
					else output_probe.job.competing_worlds.count + output_probe.job.competing_tickets.count + xx validation;
		assert(probe.ledger.live[Service.Limit_Name.LIVE_HANDLES] == before.live[Service.Limit_Name.LIVE_HANDLES] + callback_handles);
	}

	Service.with_lock(
		*allocation_ledger.gate,
		#code {
			assert(probe.frees == 1 && !allocation_ledger.pool_cleanup);
		}
	);

	Service.with_lock(
		*fixture.session.gate,
		#code {
			fixture.session.faults.source_batch_pool_allocation_hook = null;
			fixture.session.faults.source_batch_pool_allocation_data = null;
			fixture.session.faults.source_batch_context_list_allocation_hook = null;
			fixture.session.faults.source_batch_context_list_allocation_data = null;
			fixture.session.faults.source_batch_path_allocation_hook = null;
			fixture.session.faults.source_batch_path_allocation_data = null;
			fixture.session.faults.source_batch_state_list_allocation_hook = null;
			fixture.session.faults.source_batch_state_list_allocation_data = null;
			fixture.session.faults.source_batch_reference_list_allocation_hook = null;
			fixture.session.faults.source_batch_reference_list_allocation_data = null;
			fixture.session.faults.source_batch_state_allocation_hook = null;
			fixture.session.faults.source_batch_state_allocation_data = null;
			fixture.session.faults.source_batch_revisions_allocation_hook = null;
			fixture.session.faults.source_batch_revisions_allocation_data = null;
			fixture.session.faults.source_batch_source_allocation_hook = null;
			fixture.session.faults.source_batch_source_allocation_data = null;
			fixture.session.faults.source_batch_source_bytes_allocation_hook = null;
			fixture.session.faults.source_batch_source_bytes_allocation_data = null;
			fixture.session.faults.source_batch_source_identity_allocation_hook = null;
			fixture.session.faults.source_batch_source_identity_allocation_data = null;
			fixture.session.faults.source_batch_edit_allocation_hook = null;
			fixture.session.faults.source_batch_edit_allocation_data = null;
			fixture.session.faults.source_batch_metadata_allocation_hook = null;
			fixture.session.faults.source_batch_metadata_allocation_data = null;
			fixture.session.faults.source_batch_commit_allocation_hook = null;
			fixture.session.faults.source_batch_commit_allocation_data = null;
			fixture.session.faults.source_batch_frontier_allocation_hook = null;
			fixture.session.faults.source_batch_frontier_allocation_data = null;
			fixture.session.faults.source_batch_storage_allocation_hook = null;
			fixture.session.faults.source_batch_storage_allocation_data = null;
			fixture.session.faults.allow_active_session_release = false;
			assert(!fixture.session.active_admissions);
			assert(fixture.session.ledger.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] == before.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS]);
			assert(
				fixture.session.ledger.live[Service.Limit_Name.LIVE_HANDLES]
				== before.live[Service.Limit_Name.LIVE_HANDLES] + output_probe.job.competing_worlds.count + output_probe.job.competing_tickets.count + xx ok + xx retired
			);
			if !ok {
				assert(Service.bytes_equal(fixture.session.provider.accepted_frontier, batch.description.accepted_frontier));
				if preparation {
					assert(fixture.session.provider.frontier_counter.next == frontier_counter.next);
				}

				if !active_lifecycle {
					assert(fixture.session.ledger.live[Service.Limit_Name.IN_FLIGHT_OPERATIONS] == before.live[Service.Limit_Name.IN_FLIGHT_OPERATIONS]);
				}
			}

			if metadata_reject_at || preparation && (!ok || new_document) {
				assert(fixture.session.provider.documents.count == documents + xx (ok && new_document));
				assert(fixture.session.provider.contexts.count == contexts + xx (ok && new_document));
				document := ifx new_document
					then Service.harness_document(fixture.host, "a.jai")
					else batch.events[event_index].document;
				state := Service.find_document(fixture.session.provider, document);
				assert(state && state.has_overlay && state.overlay.source == original_source);
				assert(original_source.references == original_references);
			}

			if batch_frontier {
				assert(fixture.session.provider.frontier_counter.next == frontier_counter.next + xx ok);
				assert(fixture.session.provider.documents.count == documents + xx (ok && (batch_pair || new_document)));
				assert(fixture.session.provider.contexts.count == contexts + xx (ok && (batch_pair || new_document)));
			}

			if later_event || batch_context_list || batch_commit || batch_frontier && (batch_pair || new_document) {
				assert(fixture.session.provider.documents.count == documents + xx ok);
				assert(fixture.session.provider.contexts.count == contexts + xx ok);
				added_event := batch.events[0];
				added := Service.find_document(fixture.session.provider, added_event.document);
				assert(batch.contexts.count == 1);
				registration := batch.contexts[0];
				admitted := Service.find_context(fixture.session.provider, registration.identity);
				if ok {
					assert(
						added && added.has_overlay
						&& Service.bytes_equal(added.overlay.source.bytes, xx (ifx batch_context_list || new_document then expected_world else "second :: 2;"))
					);
					assert(Service.bytes_equal(added.document, added_event.document) && added.document.data != added_event.document.data);
					assert(Service.bytes_equal(added.binding.document, added_event.binding.document));
					assert(added.binding.absolute_path.encoding == added_event.binding.absolute_path.encoding);
					assert(Service.bytes_equal(added.binding.absolute_path.code_units, added_event.binding.absolute_path.code_units));
					assert(added.binding.provider_policy_version == added_event.binding.provider_policy_version);
					assert(added.binding.document.data == added.document.data);
					assert(added.binding.absolute_path.code_units.data != added_event.binding.absolute_path.code_units.data);
					assert(Service.bytes_equal(added.overlay.installation_revision, added_event.resulting_provider_revision));
					assert(added.overlay.installation_revision.data != added_event.resulting_provider_revision.data);
					assert(Service.bytes_equal(added.overlay.syntax_context, added_event.source_context));
					assert(added.overlay.syntax_context.data != added_event.source_context.data);
					assert(Service.bytes_equal(added.provider_revision, added_event.resulting_provider_revision));
					assert(added.provider_revision.data != added_event.resulting_provider_revision.data);
					assert(added.provider_revision.data != added.overlay.installation_revision.data);
					assert(!!admitted);
					assert(Service.bytes_equal(admitted.identity, registration.identity) && admitted.identity.data != registration.identity.data);
					assert(Service.bytes_equal(admitted.descriptor, registration.descriptor) && admitted.descriptor.data != registration.descriptor.data);
					failure, borrowed := Service.validate_context_registration(registration.identity, registration.descriptor);
					assert(failure == .NONE);
					assert(Service.bytes_equal(admitted.paths.visible_filename.code_units, borrowed.paths.visible_filename.code_units));
					assert(Service.bytes_equal(admitted.paths.visible_directory.code_units, borrowed.paths.visible_directory.code_units));
					assert(Service.bytes_equal(admitted.paths.relative_base.code_units, borrowed.paths.relative_base.code_units));
					assert(admitted.paths.visible_filename.code_units.data != borrowed.paths.visible_filename.code_units.data);
					assert(admitted.paths.visible_directory.code_units.data != borrowed.paths.visible_directory.code_units.data);
					assert(admitted.paths.relative_base.code_units.data != borrowed.paths.relative_base.code_units.data);
				} else {
					assert(!added && !admitted);
				}
			}

			if new_document {
				added := Service.find_document(fixture.session.provider, batch.events[0].document);
				assert(!!added == ok);
				if added {
					assert(Service.bytes_equal(Service.selected_source(Service.selected_document(added)).bytes, xx "answer :: 77;"));
				}
			}

			if event_kind == .OBSERVE_DISK {
				state := Service.find_document(fixture.session.provider, batch.events[event_index].document);
				assert(state && state.has_overlay && state.overlay.source);
				assert(Service.bytes_equal(state.overlay.source.bytes, xx expected_world));
				if ok {
					assert(state.disk.kind == .PRESENT && state.disk.source);
					assert(Service.bytes_equal(state.disk.source.bytes, xx "answer :: 77;"));
					assert(Service.bytes_equal(state.disk.source.revision, disk_revision));
				} else {
					assert(state.disk.source == disk_source);
				}
			}
		}
	);

	if retry && !active_lifecycle && !path_error {
		assert(ok && output_probe.gate_progress && output_probe.job.ok && output_probe.allocations == 2);
		observation := await(fixture, accepted.ticket);
		assert(observation.update.kind == .PUBLISHED);
		Service.free_observation(*observation);
		if (
			batch_states || batch_revisions || batch_sources || batch_source_bytes || batch_source_identities
			|| batch_edits || batch_metadata || batch_context_list || batch_paths || preparation
		) {
			world := world_of(fixture, accepted.ticket);
			read_ok, description := Service.read_world(fixture.host.service, world);
			assert(read_ok && description.members.count == (ifx later_event || paired_preparation then 2 else 1));
			if later_event || paired_preparation {
				added_found: bool;
				updated_found: bool;
				for description.members {
					if Service.bytes_equal(it.document, batch.events[0].document) {
						assert(!added_found && Service.bytes_equal(it.source.bytes, xx "second :: 2;"));
						added_found = true;
					} else {
						assert(!updated_found && Service.bytes_equal(it.document, batch.events[1].document));
						assert(Service.bytes_equal(it.source.bytes, xx expected_world));
						updated_found = true;
					}
				}

				assert(added_found && updated_found);
			} else if !new_document || batch_context_list || preparation {
				assert(Service.bytes_equal(description.members[0].source.bytes, xx expected_world));
				if batch_context_list || preparation {
					assert(Service.bytes_equal(description.members[0].document, batch.events[0].document));
				}
			}

			release(fixture, world);
		}

		release(fixture, accepted.ticket);
	} else if active_lifecycle && (pre_decision || retry) {
		assert(!ok && !accepted.ticket.owner_token && !accepted.frontier.count);
		if retired {
			assert(error.code == .INVALID_HANDLE && error.handle_kind == .SESSION);
		} else {
			assert(error.code == .SERVICE_CLOSED);
		}

		if retry {
			assert(output_probe.allocations == 1);
			assert(output_probe.job.ok == !pre_decision);
		}
	} else if path_error && retry {
		assert(!ok && !accepted.ticket.owner_token && !accepted.frontier.count);
		assert(output_probe.gate_progress && output_probe.job.ok && output_probe.allocations == 1);
		assert(error.code == .INVALID_ARGUMENT && error.rule == .INCONSISTENT_BINDING);
		assert(error.path.count == 4);
		assert(error.path[0].kind == .FIELD && error.path[0].name == "events");
		assert(error.path[1].kind == .ELEMENT && !error.path[1].index);
		assert(error.path[2].kind == .FIELD && error.path[2].name == "disk");
		assert(error.path[3].kind == .FIELD && error.path[3].name == "context");
	} else if validation {
		assert(!ok && !accepted.ticket.owner_token && !accepted.frontier.count);
		if later_event {
			assert(error.code == .INVALID_ARGUMENT && error.rule == .DUPLICATE && !error.document.count);
			assert(error.path.count == 3 && error.path[0].kind == .FIELD && error.path[0].name == "events");
			assert(error.path[1].kind == .ELEMENT && error.path[1].index == 2);
			assert(error.path[2].kind == .FIELD && error.path[2].name == "document");
		} else {
			assert_provider_error(error, .DUPLICATE_EVENT, .[]);
		}
	} else {
		assert(!ok && !accepted.ticket.owner_token && !accepted.frontier.count && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
	}

	if validation {
		free_provider_error_batch(source, .DUPLICATE_EVENT);
	}

	assert(Service.read_world(fixture.host.service, test.drain.world));
	if retired {
		observation := await(fixture, probe.job.coordinator_shutdown);
		assert(observation.kind == .SHUTDOWN);
		Service.free_observation(*observation);
		release(fixture, probe.job.coordinator_shutdown);
		assert(Service.read_world(fixture.host.service, probe.job.replacement_world));
		release(fixture, probe.job.replacement_world);
	}

	free(accepted.frontier.data,, allocator);
	for output_probe.job.competing_worlds {
		read_ok := Service.read_world(fixture.host.service, it);
		assert(read_ok);
		release(fixture, it);
	}

	array_free(output_probe.job.competing_worlds);
	for output_probe.job.competing_tickets {
		release(fixture, it);
	}

	array_free(output_probe.job.competing_tickets);
	free(error.path.data,, allocator);
	free(error.document.data,, allocator);
	close_output_probe(*output_probe);
	if hold_heap_gate {
		destroy(*probe.heap_entered);
	}

	free(disk_revision.data);
	if retired {
		for test.held {
			release(fixture, it);
		}

		array_free(test.held);
		release(fixture, test.source);
		finish_drain(test.drain, session_released = true);
	} else {
		finish_retain(test);
	}

	print(
		#run join(
			"X5 actual root/construction free/gate progress/private charges",
			" (direct = %, retry = %, negative control = %, list = %, validation = %, allocate = %, mutate = %, held heap = %,",
			" batch states = %, batch revisions = %, batch sources = %, batch source bytes = %, batch source identities = %,",
			" batch edits = %, sequential edits = %, reject later edit = %, final scratch = %, new document = %, action = %,",
			" batch metadata = %, event = %, later event = %, metadata reject at = %, state list = %, reference list = %,",
			" context list = %, path reservation = %, path copy = %, commit arrays = %, commit capture at = %, commit reject at = %,",
			" frontier = %, paired = %, reject transfer = %) \e[92mPASS\e[0m\n"
		),
		direct,
		retry,
		negative_control,
		list,
		validation,
		allocate,
		mutate,
		hold_heap_gate,
		batch_states,
		batch_revisions,
		batch_sources,
		batch_source_bytes,
		batch_source_identities,
		batch_edits,
		sequential_edits,
		reject_later_edit,
		final_scratch,
		new_document,
		action,
		batch_metadata,
		event_kind,
		later_event,
		metadata_reject_at,
		batch_state_list,
		batch_reference_list,
		batch_context_list,
		batch_paths,
		path_error,
		batch_commit,
		commit_capture_at,
		commit_reject_at,
		batch_frontier,
		batch_pair,
		reject_transfer
	);
}

test_source_batch_state_cleanup_lifecycle :: (revisions := false) {
	for bool.[false, true] {
		new_document := it;
		if revisions && new_document {
			continue;
		}


		for 0..3 {
			retry := it == 1 || it == 2;
			list := it == 2;
			validation := it == 3;
			for bool.[false, true] {
				direct := it;
				for Output_Action.[.CHECK_STAGING_SHUTDOWN, .RETIRE_AND_REUSE_SESSION] {
					action := it;
					for bool.[false, true] {
						test_source_batch_pool_cleanup(
							direct = direct,
							retry = retry,
							list = list,
							validation = validation,
							allocate = true,
							mutate = true,
							negative_control = it,
							batch_states = !revisions,
							batch_revisions = revisions,
							new_document = new_document,
							action = action
						);
					}
				}
			}
		}
	}
}

test_source_batch_construction_cleanup :: (
	revisions := false,
	new_document := false,
	sources := false,
	source_bytes := false,
	source_identities := false,
	edits := false,
	sequential_edits := false,
	reject_later_edit := false,
	final_scratch := false,
	metadata := false,
	event_kind: Service.Event_Kind = .SET_OVERLAY,
	later_event := false,
	metadata_reject_at: s64 = 0,
	state_list := false,
	reference_list := false,
	context_list := false,
	paths := false,
	path_error := false,
	commit := false,
	commit_capture_at: s64 = 1,
	commit_reject_at: s64 = 0,
	frontier := false,
	batch_pair := false,
	reject_transfer := false
) {
	assert(!(commit && frontier));
	assert(!batch_pair || frontier && !new_document);
	assert(!reject_transfer || frontier);
	assert(
		!(commit || frontier)
		|| !revisions && !sources && !source_bytes && !source_identities && !edits && !metadata
			&& !state_list && !reference_list && !context_list && !paths && !later_event
	);
	assert(commit_capture_at >= 1 && commit_capture_at <= 2);
	assert(!commit_reject_at || commit && (commit_reject_at == 3 || commit_reject_at == 2 && commit_capture_at == 1));
	assert(!path_error || paths && event_kind == .OBSERVE_DISK);
	list_construction_compatible := !revisions
		&& !sources
		&& !source_bytes
		&& !source_identities
		&& !edits
		&& !metadata
		&& !later_event;
	assert(
		!paths
		|| !context_list && !state_list && !reference_list && !new_document && list_construction_compatible
			&& (event_kind == .SET_OVERLAY || path_error)
	);
	assert(
		!context_list
		|| !state_list && !reference_list && new_document && list_construction_compatible
			&& event_kind == .SET_OVERLAY
	);
	assert(!(state_list && reference_list));
	assert(
		!(state_list || reference_list)
		|| !new_document && list_construction_compatible && event_kind == .SET_OVERLAY
	);
	assert(
		!metadata_reject_at
		|| metadata
			&& metadata_reject_at >= 2
			&& metadata_reject_at <= (ifx event_kind == .OBSERVE_DISK then 4 else 3) + (ifx later_event then 10 else 0)
	);
	assert(!later_event || metadata);
	assert(event_kind == .SET_OVERLAY || (metadata || commit || frontier) && (event_kind == .EDIT_OVERLAY || event_kind == .OBSERVE_DISK) || path_error);
	assert(!metadata || !revisions && !new_document && !sources && !source_bytes && !source_identities && !edits);
	assert(!new_document || !revisions);
	assert(!sources || !revisions && !new_document);
	assert(!source_bytes || !sources && !revisions && !new_document);
	assert(!source_identities || !sources && !source_bytes && !revisions && !new_document);
	assert(!edits || !sources && !source_bytes && !source_identities && !revisions && !new_document);
	assert(!sequential_edits || edits);
	assert(!reject_later_edit || sequential_edits);
	assert(!final_scratch || sequential_edits && !reject_later_edit);
	batch_states := list_construction_compatible
		&& !state_list
		&& !reference_list
		&& !context_list
		&& !paths
		&& !commit
		&& !frontier;
	for 0..3 {
		if (
			(reject_later_edit || metadata_reject_at || commit_reject_at || reject_transfer) && it
			|| (commit || frontier) && it == 3
		) {
			continue;
		}


		retry := it == 1 || it == 2;
		list := it == 2;
		validation := it == 3;
		for bool.[false, true] {
			direct := it;
			for bool.[false, true] {
				test_source_batch_pool_cleanup(
					direct = direct,
					retry = retry,
					list = list,
					validation = validation,
					allocate = true,
					mutate = true,
					negative_control = it,
					batch_states = batch_states,
					batch_revisions = revisions,
					batch_sources = sources,
					batch_source_bytes = source_bytes,
					batch_source_identities = source_identities,
					batch_edits = edits,
					sequential_edits = sequential_edits,
					reject_later_edit = reject_later_edit,
					final_scratch = final_scratch,
					new_document = new_document,
					batch_metadata = metadata,
					event_kind = event_kind,
					later_event = later_event,
					metadata_reject_at = metadata_reject_at,
					batch_state_list = state_list,
					batch_reference_list = reference_list,
					batch_context_list = context_list,
					batch_paths = paths,
					path_error = path_error,
					batch_commit = commit,
					commit_capture_at = commit_capture_at,
					commit_reject_at = commit_reject_at,
					batch_frontier = frontier,
					batch_pair = batch_pair,
					reject_transfer = reject_transfer
				);
			}
		}

		test_source_batch_pool_cleanup(
			retry = retry,
			list = list,
			validation = validation,
			allocate = true,
			mutate = true,
			hold_heap_gate = true,
			batch_states = batch_states,
			batch_revisions = revisions,
			batch_sources = sources,
			batch_source_bytes = source_bytes,
			batch_source_identities = source_identities,
			batch_edits = edits,
			sequential_edits = sequential_edits,
			reject_later_edit = reject_later_edit,
			final_scratch = final_scratch,
			new_document = new_document,
			batch_metadata = metadata,
			event_kind = event_kind,
			later_event = later_event,
			metadata_reject_at = metadata_reject_at,
			batch_state_list = state_list,
			batch_reference_list = reference_list,
			batch_context_list = context_list,
			batch_paths = paths,
			path_error = path_error,
			batch_commit = commit,
			commit_capture_at = commit_capture_at,
			commit_reject_at = commit_reject_at,
			batch_frontier = frontier,
			batch_pair = batch_pair,
			reject_transfer = reject_transfer
		);
	}
}

test_source_batch_pool_cleanup_reentry :: () {
	for 0..3 {
		retry := it == 1 || it == 2;
		list := it == 2;
		validation := it == 3;
		for bool.[false, true] {
			test_source_batch_pool_cleanup(
				direct = it,
				retry = retry,
				list = list,
				validation = validation,
				allocate = true,
				mutate = true
			);

			test_source_batch_pool_cleanup(
				direct = it,
				retry = retry,
				negative_control = true,
				list = list,
				validation = validation,
				allocate = true,
				mutate = true
			);
		}

		test_source_batch_pool_cleanup(
			retry = retry,
			list = list,
			validation = validation,
			allocate = true,
			mutate = true,
			hold_heap_gate = true
		);
	}
}

test_source_registration_quota :: () {
	for Service.Limit_Name.[.LIVE_HANDLES, .IN_FLIGHT_OPERATIONS, .CONCURRENT_ACQUISITIONS] {
		name := it;
		test := prepared_retain(.WORLD, .ARRAYS);
		fixture := test.drain.fixture;
		batch := Service.begin_batch(fixture.host);
		assert(Service.set_overlay(*batch, "a.jai", "answer :: 77;"));
		before: Service.Resource_Ledger;
		probe := Registration_Probe.{};
		Service.with_lock(
			*fixture.session.gate,
			#code {
				before = fixture.session.ledger;
				fixture.session.ledger.limits.values[name] = before.live[name] + before.reserved[name];
				fixture.session.faults.registration_allocation_hook = registration_allocation_probe;
				fixture.session.faults.registration_allocation_data = *probe;
				fixture.session.faults.source_provider_allocation_hook = registration_allocation_probe;
				fixture.session.faults.source_provider_allocation_data = *probe;
				fixture.session.faults.source_provider_arrays_allocation_hook = registration_allocation_probe;
				fixture.session.faults.source_provider_arrays_allocation_data = *probe;
				fixture.session.faults.source_provider_states_allocation_hook = registration_allocation_probe;
				fixture.session.faults.source_provider_states_allocation_data = *probe;
				fixture.session.faults.source_provider_revisions_allocation_hook = registration_allocation_probe;
				fixture.session.faults.source_provider_revisions_allocation_data = *probe;
				fixture.session.faults.source_batch_pool_allocation_hook = registration_allocation_probe;
				fixture.session.faults.source_batch_pool_allocation_data = *probe;
			}
		);

		ok, accepted, error := Service.submit_source_batch(fixture.host.service, fixture.host.session, receipt_source_batch(batch));
		assert(!ok && !accepted.ticket.owner_token && !accepted.frontier.count && !probe.allocations);
		assert(error.code == .ADMISSION_DENIED && error.admission.kind == .LIMIT && error.admission.limit == name);
		Service.with_lock(
			*fixture.session.gate,
			#code {
				assert(!fixture.session.active_admissions);
				assert(Service.bytes_equal(fixture.session.provider.accepted_frontier, batch.description.accepted_frontier));
				for before.live {
					assert(fixture.session.ledger.live[it_index] == it && fixture.session.ledger.reserved[it_index] == before.reserved[it_index]);
				}

				fixture.session.ledger.limits = before.limits;
				fixture.session.faults.registration_allocation_hook = null;
				fixture.session.faults.registration_allocation_data = null;
				fixture.session.faults.source_provider_allocation_hook = null;
				fixture.session.faults.source_provider_allocation_data = null;
				fixture.session.faults.source_provider_arrays_allocation_hook = null;
				fixture.session.faults.source_provider_arrays_allocation_data = null;
				fixture.session.faults.source_provider_states_allocation_hook = null;
				fixture.session.faults.source_provider_states_allocation_data = null;
				fixture.session.faults.source_provider_revisions_allocation_hook = null;
				fixture.session.faults.source_provider_revisions_allocation_data = null;
				fixture.session.faults.source_batch_pool_allocation_hook = null;
				fixture.session.faults.source_batch_pool_allocation_data = null;
			}
		);

		finish_retain(test);
	}

	print("X5 source ticket full handle/operation/acquisition quota/no backing allocation/no provider commit \e[92mPASS\e[0m\n");
}

test_source_registration_interleavings :: (
	direct := false,
	negative_control := false,
	update := false,
	job_at: s64 = 1,
	list := false,
	cleanup := false,
	provider := false,
	arrays := false,
	states := false,
	revisions := false,
	multiple := false,
	pool := false,
	pool_retirement := false
) {
	assert(!pool_retirement || pool);
	for Output_Action.[
		.OTHER_DRAIN,
		.REQUEST_SHUTDOWN,
		.REPLACE_SOURCE,
		.FILL_REGISTRATION_CAPACITY,
		.FILL_OPERATION_CAPACITY,
		.TAKE_RETAIN_CAPACITY,
		.RETIRE_AND_REUSE_SESSION,
		.RETIRE_RETAIN_OWNER,
		.ISSUE_COMPETING_RESULT,
		.EXHAUST_OPERATION_COUNTER,
		.REJECT_ACTIVE_RELEASE,
		.CHECK_STAGING_SHUTDOWN,
	] {
		action := it;
		if pool_retirement && action != .RETIRE_AND_REUSE_SESSION {
			continue;
		}


		if !pool && (action == .REJECT_ACTIVE_RELEASE || action == .CHECK_STAGING_SHUTDOWN) {
			continue;
		}


		if pool && !pool_retirement && (action == .RETIRE_AND_REUSE_SESSION || action == .RETIRE_RETAIN_OWNER || action == .TAKE_RETAIN_CAPACITY) {
			continue;
		}


		if !update && !list && !provider && !arrays && !states && !revisions && !pool && (action == .ISSUE_COMPETING_RESULT || action == .EXHAUST_OPERATION_COUNTER) {
			continue;
		}


		if !list && !update && !provider && !arrays && !states && !revisions && !pool && action == .FILL_OPERATION_CAPACITY {
			continue;
		}


		if (
			negative_control && (ifx pool && !pool_retirement
				then action != .FILL_REGISTRATION_CAPACITY && action != .FILL_OPERATION_CAPACITY
				else action != .RETIRE_AND_REUSE_SESSION
			)
		) {
			continue;
		}


		for 0..(ifx pool then 3 else 6) {
			fail_at := it;
			if pool && !pool_retirement && negative_control && fail_at != 2 {
				continue;
			}


			if cleanup && fail_at {
				continue;
			}


			if fail_at && fail_at < job_at {
				continue;
			}


			test := prepared_retain(.WORLD, .ARRAYS);
			fixture := test.drain.fixture;
			if (states || revisions) && (cleanup || multiple) {
				extra := Service.begin_batch(fixture.host);
				assert(Service.set_overlay(*extra, "b.jai", "second :: 2;"));
				added_ok, added := Service.submit_batch(*extra);
				assert(added_ok);
				observation := await(fixture, added.ticket);
				assert(observation.update.kind == .PUBLISHED);
				Service.free_observation(*observation);
				release(fixture, added.ticket);
				free(added.frontier.data);
			}

			batch := Service.begin_batch(fixture.host);
			assert(Service.set_overlay(*batch, "a.jai", "answer :: 77;"));
			probe := Registration_Probe.{
				fail_at = fail_at,
				job_at = job_at,
				direct = direct,
				track_source = true,
				job = .{
					drain = test.drain,
					action = action,
					active_source_retirement = pool_retirement,
				},
			};
			allocation_failure := Registration_Probe.{fail_at = 2, guard = *probe};

			if action == .RETIRE_RETAIN_OWNER {
				array_add(*test.held, test.source);
				probe.job.retained_worlds = test.held;
			}

			operation_counter: Service.Identity_Counter;
			Service.with_lock(
				*fixture.session.gate,
				#code {
					operation_counter = fixture.session.identities.operation_counter;
					if pool {
						fixture.session.faults.source_batch_pool_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_batch_pool_allocation_data = *probe;
						fixture.session.faults.retry_failed_source_batch_pool = negative_control && !pool_retirement;
						fixture.session.faults.allow_active_session_release = pool_retirement;
						fixture.session.faults.allow_stale_source_batch_pool = negative_control && pool_retirement;
					} else if revisions {
						fixture.session.faults.allow_stale_source_provider_revisions = negative_control;
						fixture.session.faults.source_provider_revisions_allocation_hook = registration_allocation_probe;
						if cleanup {
							fixture.session.faults.source_provider_revisions_allocation_data = *allocation_failure;
							fixture.session.faults.source_provider_revisions_cleanup_hook = registration_allocation_probe;
							fixture.session.faults.source_provider_revisions_cleanup_data = *probe;
						} else {
							fixture.session.faults.source_provider_revisions_allocation_data = *probe;
						}
					} else if states {
						fixture.session.faults.allow_stale_source_provider_states = negative_control;
						fixture.session.faults.source_provider_states_allocation_hook = registration_allocation_probe;
						if cleanup {
							fixture.session.faults.source_provider_states_allocation_data = *allocation_failure;
							fixture.session.faults.source_provider_states_cleanup_hook = registration_allocation_probe;
							fixture.session.faults.source_provider_states_cleanup_data = *probe;
						} else {
							fixture.session.faults.source_provider_states_allocation_data = *probe;
						}
					} else if arrays {
						fixture.session.faults.allow_stale_source_provider_arrays = negative_control;
						fixture.session.faults.source_provider_arrays_allocation_hook = registration_allocation_probe;
						if cleanup {
							fixture.session.faults.source_provider_arrays_allocation_data = *allocation_failure;
							fixture.session.faults.source_provider_arrays_cleanup_hook = registration_allocation_probe;
							fixture.session.faults.source_provider_arrays_cleanup_data = *probe;
						} else {
							fixture.session.faults.source_provider_arrays_allocation_data = *probe;
						}
					} else if provider {
						fixture.session.faults.source_provider_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_provider_allocation_data = *probe;
						fixture.session.faults.allow_stale_source_provider = negative_control;
					} else if list {
						fixture.session.operations.allocated = fixture.session.operations.count;
						fixture.session.faults.source_operation_allocation_data = *probe;
						fixture.session.faults.allow_stale_source_operation = negative_control;
						if cleanup {
							fixture.session.faults.source_operation_cleanup_hook = registration_allocation_probe;
						} else {
							fixture.session.faults.source_operation_allocation_hook = registration_allocation_probe;
						}
					} else if update {
						fixture.session.faults.source_update_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_update_allocation_data = *probe;
					} else {
						fixture.session.faults.registration_allocation_hook = registration_allocation_probe;
						fixture.session.faults.registration_allocation_data = *probe;
					}
					fixture.session.faults.allow_stale_source_registration = negative_control && !pool;
				}
			);

			ok, accepted, error := Service.submit_source_batch(fixture.host.service, fixture.host.session, receipt_source_batch(batch));
			assert(probe.gate_progress && probe.job.ok && probe.allocations);
			if (arrays || states || revisions) && cleanup {
				assert(allocation_failure.allocations == 2);
			}

			assert(probe.source_active_admissions == (ifx pool then 1 else 0));
			retired := action == .RETIRE_AND_REUSE_SESSION || action == .RETIRE_RETAIN_OWNER;
			if pool && !pool_retirement && negative_control {
				assert(
					ok && accepted.ticket.owner_token && accepted.frontier.count && probe.allocations == 3,
					"\e[91mFailed pool-root retry admission negative control was not detected.\e[0m"
				);
			} else if negative_control {
				assert(!ok && error.code == .SERVICE_CLOSED, "\e[91mSkipped source-session revalidation negative control was not detected.\e[0m");
			} else if retired {
				assert(!ok && !accepted.ticket.owner_token && error.code == .INVALID_HANDLE && error.handle_kind == .SESSION);
			} else if action == .REQUEST_SHUTDOWN || action == .CHECK_STAGING_SHUTDOWN {
				assert(!ok && error.code == .SERVICE_CLOSED);
			} else if action == .REPLACE_SOURCE {
				assert(!ok && error.code == .BASE_MISMATCH && error.scope == .FRONTIER);
			} else if fail_at && fail_at <= probe.allocations || (arrays || states || revisions) && cleanup {
				assert(!ok && !accepted.ticket.owner_token && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
				if pool && fail_at == 2 {
					assert(probe.allocations == 2 && !accepted.frontier.count);
				}
			} else if action == .TAKE_RETAIN_CAPACITY {
				assert(!ok && error.code == .ADMISSION_DENIED && error.admission.kind == .LIMIT && error.admission.limit == .LIVE_HANDLES);
			} else if action == .EXHAUST_OPERATION_COUNTER {
				assert(!ok && !accepted.ticket.owner_token && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
			} else {
				assert(ok && accepted.ticket.owner_token && accepted.frontier.count);
				if action == .FILL_REGISTRATION_CAPACITY {
					assert(
						probe.allocations == (ifx pool || arrays || ((states || revisions) && multiple)
							then 2
							else ifx list || provider || states || revisions
								then 1
								else ifx update
									then 3
									else 6
						)
					);
				}

				if action == .FILL_OPERATION_CAPACITY {
					assert(
						probe.allocations == (ifx pool || arrays || (states || revisions) && multiple
							then 2
							else ifx provider || states || revisions
								then 1
								else ifx list
									then 2
									else 3
						),
						"\e[91mOperation list callbacks: %, cleanup = %, direct = %, fail = %\e[0m",
						probe.allocations,
						cleanup,
						direct,
						fail_at
					);
				}
			}

			if action == .RETIRE_RETAIN_OWNER {
				allocation_count := ifx revisions
					then ifx cleanup
						then 1
						else job_at
					else ifx arrays || (states && multiple)
						then ifx cleanup
							then 1
							else 2
						else ifx list || provider || states
							then 1
							else 3;
				assert(probe.allocations == (ifx fail_at && fail_at <= allocation_count then fail_at else allocation_count));
			} else {
				Service.with_lock(
					*fixture.session.gate,
					#code {
						fixture.session.faults.registration_allocation_hook = null;
						fixture.session.faults.registration_allocation_data = null;
						fixture.session.faults.source_update_allocation_hook = null;
						fixture.session.faults.source_update_allocation_data = null;
						fixture.session.faults.source_operation_allocation_hook = null;
						fixture.session.faults.source_operation_cleanup_hook = null;
						fixture.session.faults.source_operation_allocation_data = null;
						fixture.session.faults.allow_stale_source_operation = false;
						fixture.session.faults.source_provider_allocation_hook = null;
						fixture.session.faults.source_provider_allocation_data = null;
						fixture.session.faults.allow_stale_source_provider = false;
						fixture.session.faults.source_provider_arrays_allocation_hook = null;
						fixture.session.faults.source_provider_arrays_allocation_data = null;
						fixture.session.faults.source_provider_arrays_cleanup_hook = null;
						fixture.session.faults.source_provider_arrays_cleanup_data = null;
						fixture.session.faults.allow_stale_source_provider_arrays = false;
						fixture.session.faults.source_provider_states_allocation_hook = null;
						fixture.session.faults.source_provider_states_allocation_data = null;
						fixture.session.faults.source_provider_states_cleanup_hook = null;
						fixture.session.faults.source_provider_states_cleanup_data = null;
						fixture.session.faults.allow_stale_source_provider_states = false;
						fixture.session.faults.source_provider_revisions_allocation_hook = null;
						fixture.session.faults.source_provider_revisions_allocation_data = null;
						fixture.session.faults.source_provider_revisions_cleanup_hook = null;
						fixture.session.faults.source_provider_revisions_cleanup_data = null;
						fixture.session.faults.allow_stale_source_provider_revisions = false;
						fixture.session.faults.source_batch_pool_allocation_hook = null;
						fixture.session.faults.source_batch_pool_allocation_data = null;
						fixture.session.faults.retry_failed_source_batch_pool = false;
						fixture.session.faults.allow_active_session_release = false;
						fixture.session.faults.allow_stale_source_batch_pool = false;
						fixture.session.faults.allow_stale_source_registration = false;
						assert(!fixture.session.active_admissions);
						private_charge: s64 = ifx pool
							then 1
							else 0;
						assert(fixture.session.ledger.live[Service.Limit_Name.LIVE_HANDLES] == probe.waiter_ledger.live[Service.Limit_Name.LIVE_HANDLES] - private_charge + xx ok);
						assert(fixture.session.ledger.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] == probe.waiter_ledger.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] - private_charge);
						if !ok {
							assert(fixture.session.identities.operation_counter.next == probe.callback_identities.operation_counter.next);
							assert(fixture.session.identities.world_counter.next == probe.callback_identities.world_counter.next);
							assert(fixture.session.identities.result_counter.next == probe.callback_identities.result_counter.next);
							if action != .REPLACE_SOURCE {
								assert(Service.bytes_equal(fixture.session.provider.accepted_frontier, batch.description.accepted_frontier));
							}
						}

						if action == .EXHAUST_OPERATION_COUNTER {
							fixture.session.identities.operation_counter = operation_counter;
						}
					}
				);
			}

			if ok {
				if update || list || provider || arrays || states || revisions || pool {
					polled, receipt := Service.poll(fixture.host.service, accepted.ticket);
					assert(polled);
					token_bytes := Service.little_endian(probe.callback_identities.operation_counter.next, 8);
					expected_identity := Service.make_key("operation", fixture.host.session_identity.([]u8), token_bytes);
					assert(Service.bytes_equal(receipt.operation_identity.([]u8), expected_identity));
					free(token_bytes.data);
					free(expected_identity.data);
					Service.free_observation(*receipt);
				}

				observation := await(fixture, accepted.ticket);
				assert(observation.update.kind == .PUBLISHED);
				Service.free_observation(*observation);
				release(fixture, accepted.ticket);
			}

			if probe.job.coordinator_shutdown.owner_token {
				observation := await(fixture, probe.job.coordinator_shutdown);
				assert(observation.kind == .SHUTDOWN);
				Service.free_observation(*observation);
				release(fixture, probe.job.coordinator_shutdown);
			}

			free(accepted.frontier.data);
			if probe.job.replacement.owner_token {
				read_ok := Service.read_result(fixture.host.service, probe.job.replacement);
				assert(read_ok);
				release(fixture, probe.job.replacement);
			}

			for probe.job.competing_worlds {
				read_ok := Service.read_world(fixture.host.service, it);
				assert(read_ok);
				release(fixture, it);
			}

			if probe.job.replacement_world.owner_token {
				read_ok := Service.read_world(fixture.host.service, probe.job.replacement_world);
				assert(read_ok);
				release(fixture, probe.job.replacement_world);
			}

			array_free(probe.job.competing_worlds);
			for probe.job.competing_tickets {
				observation := await(fixture, it);
				assert(observation.update.kind == .PUBLISHED);
				Service.free_observation(*observation);
				release(fixture, it);
			}

			array_free(probe.job.competing_tickets);
			free_records(probe.job.records);
			if action == .RETIRE_AND_REUSE_SESSION {
				for test.held {
					release(fixture, it);
				}

				array_free(test.held);
				release(fixture, test.source);
				finish_drain(test.drain, session_released = true);
			} else {
				finish_retain(test, owner_released = action == .RETIRE_RETAIN_OWNER);
			}
		}
	}

	print(
		#run join(
			"X3/X5 source ticket/update/list/provider backing/frontier/shutdown/quota/capacity retry/counters/session reuse/owner retirement",
			" (direct = %, negative control = %, update = %, callback = %, list = %, cleanup = %, provider = %, arrays = %,",
			" states = %, revisions = %, multiple = %, pool = %, pool retirement = %) \e[92mPASS\e[0m\n"
		),
		direct,
		negative_control,
		update,
		job_at,
		list,
		cleanup,
		provider,
		arrays,
		states,
		revisions,
		multiple,
		pool,
		pool_retirement
	);
}

test_source_registration_receipt_retry :: (
	direct := false,
	list := false,
	$receipt_gate_check := false,
	$hold_gate := false,
	update := false,
	provider := false,
	arrays := false,
	states := false,
	revisions := false,
	reject_receipt := false,
	pool := false,
	reference_control := false,
	transfer := false,
	batch_states := false,
	batch_revisions := false,
	batch_sources := false,
	batch_source_bytes := false,
	batch_source_identities := false,
	batch_edits := false,
	sequential_edits := false,
	batch_metadata := false,
	event_kind: Service.Event_Kind = .SET_OVERLAY,
	later_event := false,
	batch_state_list := false,
	batch_reference_list := false,
	batch_context_list := false,
	batch_paths := false,
	path_error := false,
	batch_commit := false,
	commit_callback_at: s64 = 1,
	new_document := false,
	batch_frontier := false,
	batch_pair := false
) {
	assert(!(batch_commit && batch_frontier));
	assert(!batch_pair || batch_frontier && !new_document);
	assert(
		!(batch_commit || batch_frontier)
		|| !batch_states && !batch_revisions && !batch_sources && !batch_source_bytes && !batch_source_identities
			&& !batch_edits && !sequential_edits && !batch_metadata && !batch_state_list && !batch_reference_list
			&& !batch_context_list && !batch_paths && !later_event
	);
	assert(commit_callback_at >= 1 && commit_callback_at <= 2);
	assert(!new_document || (batch_commit || batch_frontier) && event_kind == .SET_OVERLAY);
	paired_preparation := batch_pair || batch_commit && !new_document;
	assert(!path_error || batch_paths && event_kind == .OBSERVE_DISK);
	list_construction_compatible := !batch_states
		&& !batch_revisions
		&& !batch_sources
		&& !batch_source_bytes
		&& !batch_source_identities
		&& !batch_edits
		&& !batch_metadata
		&& !later_event;
	assert(
		!batch_paths
		|| !batch_context_list && !batch_state_list && !batch_reference_list && list_construction_compatible
			&& (event_kind == .SET_OVERLAY || path_error)
	);
	assert(
		!batch_context_list
		|| !batch_state_list && !batch_reference_list && list_construction_compatible && event_kind == .SET_OVERLAY
	);
	assert(!(batch_state_list && batch_reference_list));
	assert(
		!(batch_state_list || batch_reference_list)
		|| list_construction_compatible && event_kind == .SET_OVERLAY
	);
	construction := batch_states
		|| batch_revisions
		|| batch_sources
		|| batch_source_bytes
		|| batch_source_identities
		|| batch_edits
		|| batch_metadata
		|| batch_state_list
		|| batch_reference_list
		|| batch_context_list
		|| batch_paths
		|| batch_commit
		|| batch_frontier;
	track_references := revisions || pool || transfer || construction;
	assert(
		event_kind == .SET_OVERLAY
		|| (batch_metadata || batch_commit || batch_frontier) && (event_kind == .EDIT_OVERLAY || event_kind == .OBSERVE_DISK)
		|| path_error
	);
	assert(!later_event || batch_metadata);
	assert(!batch_metadata || !batch_states && !batch_revisions && !batch_sources && !batch_source_bytes && !batch_source_identities && !batch_edits);
	assert(!batch_edits || !batch_states && !batch_revisions && !batch_sources && !batch_source_bytes && !batch_source_identities);
	assert(!sequential_edits || batch_edits);
	assert(!batch_states || !batch_revisions);
	assert(!batch_sources || !batch_states && !batch_revisions);
	assert(!batch_source_bytes || !batch_states && !batch_revisions && !batch_sources);
	assert(!batch_source_identities || !batch_states && !batch_revisions && !batch_sources && !batch_source_bytes);
	assert(!construction || !pool && !transfer && !provider && !arrays && !states && !revisions);
	assert(!reference_control || pool || transfer || construction);
	assert(!transfer || !pool && !revisions && !states && !arrays && !provider);
	assert(!update || !construction && !pool && !transfer && !provider && !arrays && !states && !revisions);
	metadata_allocations := ifx event_kind == .OBSERVE_DISK
		then 4
		else 3;
	if later_event {
		metadata_allocations += 10;
	}

	attempt_count := ifx path_error
		then 3
		else ifx batch_metadata
			then metadata_allocations * 2 + 1
			else ifx transfer || sequential_edits || batch_commit
				then 5
				else ifx pool || construction
					then 3
					else 6;
	for 0..attempt_count {
		fail_at := it;
		#if receipt_gate_check {
			assert(!construction && !pool && !reject_receipt && !reference_control);
			allocations_per_attempt := ifx transfer || arrays || revisions
				then 2
				else ifx list || provider || states
					then 1
					else 3;
			if (ifx update then fail_at > 3 else !fail_at || fail_at > 2 * allocations_per_attempt) {
				continue;
			}
		}


		if batch_commit && fail_at > 2 && fail_at < 2 + commit_callback_at {
			continue;
		}


		if (reject_receipt || reference_control) && fail_at {
			continue;
		}


		test := prepared_retain(.WORLD, .ARRAYS);
		fixture := test.drain.fixture;
		sentinel_world: Service.Handle(.WORLD);
		source_document: []u8;
		if track_references {
			extra := Service.begin_batch(fixture.host);
			assert(Service.set_overlay(*extra, "b.jai", "second :: 2;"));
			added_ok, added := Service.submit_batch(*extra);
			assert(added_ok);
			sentinel_world = world_of(fixture, added.ticket);
			source_document = Service.harness_document(fixture.host, "b.jai").([]u8);
			release(fixture, added.ticket);
			free(added.frontier.data);
		}

		if transfer {
			while true {
				full: bool;
				count: s64;
				Service.with_lock(
					*fixture.session.gate,
					#code {
						count = fixture.session.provider.batch_storage.count;
						full = count == fixture.session.provider.batch_storage.allocated;
					}
				);

				if full {
					break;
				}


				ticket := submit(fixture, tprint("answer :: %;", 100 + count));
				observation := await(fixture, ticket);
				assert(observation.update.kind == .PUBLISHED);
				Service.free_observation(*observation);
				release(fixture, ticket);
			}
		}

		batch := Service.begin_batch(fixture.host);
		if later_event || paired_preparation {
			assert(Service.set_overlay(*batch, "added.jai", "second :: 2;"));
		}

		assert(Service.set_overlay(*batch, ifx batch_context_list || new_document then "added.jai" else "a.jai", "answer :: 77;"));
		expected_world := "answer :: 77;";
		disk_revision: []u8;
		disk_source: *Service.Source_Backing;
		if event_kind == .OBSERVE_DISK {
			disk_revision = Service.source_revision_of(xx "answer :: 77;");
		}

		gate_probe := Source_Join_Gate_Probe.{session = fixture.session};
		#if receipt_gate_check {
			init(*gate_probe.completed);
		}

		probe := Registration_Probe.{
			fail_at = fail_at,
			denial_gate = ifx receipt_gate_check && fail_at then *gate_probe,
			hold_denial_gate = hold_gate,
			job_at = ifx update
				then 4
				else ifx batch_commit
					then 2 + commit_callback_at
					else ifx batch_metadata
						then metadata_allocations + 1
						else ifx transfer || sequential_edits || arrays || revisions
							then 3
							else ifx pool || construction || list || provider || states
								then 2
								else 4,
			direct = direct,
			track_source = true,
			source_document = source_document,
			job = .{drain = test.drain, action = .OTHER_DRAIN},
		};

		output_probe := Output_Probe.{
			fail_at = ifx reject_receipt
				then 1
				else 0,
			direct = direct,
			job = .{
				drain = test.drain,
				action = ifx reject_receipt
					then .NONE
					else ifx list
						then .FILL_OPERATION_CAPACITY
						else .FILL_REGISTRATION_CAPACITY
			},
			registration_probe = *probe,
			source_document = source_document,
		};

		allocator := open_output_probe(*output_probe);
		before: Service.Resource_Ledger;
		identities: Service.Session_Identities;
		source_references: s64;
		edits: [2]Service.Range_Edit;
		documents: s64;
		contexts: s64;
		original_source: *Service.Source_Backing;
		frontier_next: u64;
		event_index := ifx later_event || paired_preparation
			then 1
			else 0;
		Service.with_lock(
			*fixture.session.gate,
			#code {
				before = fixture.session.ledger;
				identities = fixture.session.identities;
				documents = fixture.session.provider.documents.count;
				contexts = fixture.session.provider.contexts.count;
				frontier_next = fixture.session.provider.frontier_counter.next;
				if new_document {
					original := Service.find_document(fixture.session.provider, Service.harness_document(fixture.host, "a.jai"));
					assert(original && original.has_overlay && original.overlay.source);
					original_source = original.overlay.source;
				}

				if batch_edits || event_kind == .EDIT_OVERLAY {
					event := *batch.events[event_index];
					state := Service.find_document(fixture.session.provider, event.document);
					assert(state && state.has_overlay && state.overlay.source);
					edits[0] = .{
						end_byte = xx state.overlay.source.bytes.count,
						replacement = xx (ifx sequential_edits then "intermediate :: 1;" else "answer :: 77;"),
					};

					if sequential_edits {
						edits[1] = .{
							end_byte = xx edits[0].replacement.count,
							replacement = xx "answer :: 77;",
						};
					}

					event.kind = .EDIT_OVERLAY;
					event.edit_overlay = .{base_source_revision = state.overlay.source.revision, edits = edits};
					event.edit_overlay.edits.count = ifx sequential_edits then 2 else 1;
				} else if event_kind == .OBSERVE_DISK {
					event := *batch.events[event_index];
					state := Service.find_document(fixture.session.provider, event.document);
					assert(state && state.has_overlay && state.overlay.source);
					expected_world = state.overlay.source.bytes.(string);
					disk_source = state.disk.source;
					event_source := event.source;
					event.kind = .OBSERVE_DISK;
					event.disk = Service.disk_present(
						event.source_context,
						.{
							provider_identity = fixture.session.provider.provider_namespace,
							observation_token = xx "source-callback-test",
						},
						event_source,
						disk_revision
					);
				}

				if path_error {
					batch.events[event_index].disk.syntax_context = xx "unknown-context";
				}

				if track_references {
					state := Service.find_document(fixture.session.provider, source_document);
					assert(state && state.has_overlay && state.overlay.source);
					source_references = state.overlay.source.references;
					if reference_control {
						assert(source_references >= 2);
						fixture.session.faults.retain_source_batch_reference = state.overlay.source;
					}
				}

				if list {
					fixture.session.operations.allocated = fixture.session.operations.count;
				}

				if batch_commit {
					fixture.session.faults.source_batch_commit_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_commit_allocation_data = *probe;
				} else if batch_frontier {
					fixture.session.faults.source_batch_frontier_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_frontier_allocation_data = *probe;
				} else if batch_paths {
					fixture.session.faults.source_batch_path_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_path_allocation_data = *probe;
				} else if batch_context_list {
					fixture.session.faults.source_batch_context_list_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_context_list_allocation_data = *probe;
				} else if batch_state_list {
					fixture.session.faults.source_batch_state_list_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_state_list_allocation_data = *probe;
				} else if batch_reference_list {
					fixture.session.faults.source_batch_reference_list_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_reference_list_allocation_data = *probe;
				} else if batch_metadata {
					fixture.session.faults.source_batch_metadata_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_metadata_allocation_data = *probe;
				} else if batch_edits {
					fixture.session.faults.source_batch_edit_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_edit_allocation_data = *probe;
				} else if batch_source_identities {
					fixture.session.faults.source_batch_source_identity_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_source_identity_allocation_data = *probe;
				} else if batch_source_bytes {
					fixture.session.faults.source_batch_source_bytes_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_source_bytes_allocation_data = *probe;
				} else if batch_sources {
					fixture.session.faults.source_batch_source_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_source_allocation_data = *probe;
				} else if batch_states {
					fixture.session.faults.source_batch_state_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_state_allocation_data = *probe;
				} else if batch_revisions {
					fixture.session.faults.source_batch_revisions_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_revisions_allocation_data = *probe;
				} else if transfer {
					fixture.session.faults.source_batch_storage_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_storage_allocation_data = *probe;
				} else if pool {
					fixture.session.faults.source_batch_pool_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_pool_allocation_data = *probe;
				} else if revisions {
					fixture.session.faults.source_provider_revisions_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_provider_revisions_allocation_data = *probe;
				} else if states {
					fixture.session.faults.source_provider_states_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_provider_states_allocation_data = *probe;
				} else if arrays {
					fixture.session.faults.source_provider_arrays_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_provider_arrays_allocation_data = *probe;
				} else if provider {
					fixture.session.faults.source_provider_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_provider_allocation_data = *probe;
				} else if update {
					fixture.session.faults.source_update_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_update_allocation_data = *probe;
				} else if list {
					fixture.session.faults.source_operation_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_operation_allocation_data = *probe;
				} else {
					fixture.session.faults.registration_allocation_hook = registration_allocation_probe;
					fixture.session.faults.registration_allocation_data = *probe;
				}
			}
		);

		ok, accepted, error := Service.submit_source_batch(
			fixture.host.service,
			fixture.host.session,
			receipt_source_batch(batch)
			,, allocator
		);

		#if receipt_gate_check {
			if fail_at {
				assert(!ok && gate_probe.callbacks == 1 && gate_probe.progress == !hold_gate);
				assert(thread_is_done(*gate_probe.thread, 10_000));
				thread_deinit(*gate_probe.thread);
			} else {
				assert(update && !gate_probe.callbacks);
			}

			destroy(*gate_probe.completed);
		}

		initial_allocations := ifx path_error
			then 2
			else ifx batch_metadata
				then metadata_allocations
				else ifx transfer || sequential_edits || batch_commit
					then 2
					else ifx pool || construction
						then 1
						else ifx arrays || revisions
							then 2
							else ifx list || provider || states
								then 1
								else 3;
		if update {
			if fail_at {
				assert(!ok && probe.allocations == fail_at && !output_probe.allocations);
			} else {
				assert(
					ok && probe.allocations == 3 && !probe.gate_progress,
					"Source-update reuse: list %, ok %, allocations %, callback %, receipt allocations %, error %.",
					list,
					ok,
					probe.allocations,
					probe.gate_progress,
					output_probe.allocations,
					error.code
				);
				assert(output_probe.allocations == 2 && output_probe.gate_progress && output_probe.job.ok);
			}
		} else if path_error {
			assert(!ok && !accepted.ticket.owner_token && !accepted.frontier.count);
			assert(probe.allocations == (ifx fail_at && fail_at <= initial_allocations then fail_at else initial_allocations));
			if fail_at && fail_at <= initial_allocations {
				assert(!output_probe.allocations);
				assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
			} else {
				assert(output_probe.allocations == 1);
				assert(output_probe.source_references[0] == source_references + 1);
				assert(output_probe.source_active_admissions[0] == 1);
				assert(output_probe.gate_progress == !reject_receipt && output_probe.job.ok == !reject_receipt);
				if reject_receipt {
					assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
				} else {
					assert(error.code == .INVALID_ARGUMENT && error.rule == .INCONSISTENT_BINDING);
					assert(error.path.count == 4);
					assert(error.path[0].kind == .FIELD && error.path[0].name == "events");
					assert(error.path[1].kind == .ELEMENT && !error.path[1].index);
					assert(error.path[2].kind == .FIELD && error.path[2].name == "disk");
					assert(error.path[3].kind == .FIELD && error.path[3].name == "context");
				}
			}

			assert(probe.gate_progress == (fail_at != 1));
			if probe.gate_progress {
				assert(probe.job.ok && probe.source_active_admissions == 1);
				assert(probe.source_references == source_references + 1);
				assert(probe.waiter_ledger.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] == before.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] + 1);
				assert(probe.waiter_ledger.live[Service.Limit_Name.IN_FLIGHT_OPERATIONS] == before.live[Service.Limit_Name.IN_FLIGHT_OPERATIONS] + 1);
			}
		} else if fail_at && fail_at <= initial_allocations {
			assert(!ok && probe.allocations == fail_at && !output_probe.allocations);
		} else if reject_receipt {
			assert(!ok && probe.allocations == initial_allocations && output_probe.allocations == 1);
			assert(!probe.gate_progress && !output_probe.gate_progress);
			assert(output_probe.source_references[0] == source_references + 1);
			assert(output_probe.source_active_admissions[0] == 1);
		} else {
			assert(output_probe.gate_progress && output_probe.job.ok);
			assert(probe.gate_progress && probe.job.ok && probe.source_active_admissions == (ifx pool || transfer || construction then 1 else 0));
			private_charge: s64 = ifx pool || transfer || construction then 1 else 0;
			if track_references {
				assert(probe.source_references == source_references + private_charge + xx reference_control);
				for 0..output_probe.allocations - 1 {
					assert(output_probe.source_references[it] == source_references + 1 + xx (reference_control && it > 0));
					assert(output_probe.source_active_admissions[it] == 1);
				}
			}

			assert(probe.waiter_ledger.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] == before.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] + private_charge);
			assert(probe.waiter_ledger.live[Service.Limit_Name.IN_FLIGHT_OPERATIONS] == before.live[Service.Limit_Name.IN_FLIGHT_OPERATIONS] + private_charge);
			assert(
				probe.waiter_ledger.live[Service.Limit_Name.LIVE_HANDLES] == before.live[Service.Limit_Name.LIVE_HANDLES]
					+ output_probe.job.competing_worlds.count + output_probe.job.competing_tickets.count + private_charge
			);
			assert(probe.callback_identities.operation_counter.next == identities.operation_counter.next + xx output_probe.job.competing_tickets.count);
			assert(output_probe.allocations == (ifx ok then 2 else 1));
			total_allocations := ifx batch_metadata
				then metadata_allocations * 2
				else ifx transfer || sequential_edits || batch_commit
					then 4
					else ifx pool || construction
						then 2
						else ifx arrays || revisions
							then 4
							else ifx list || provider || states
								then 2
								else 6;
			assert(probe.allocations == (ifx fail_at && fail_at <= total_allocations then fail_at else total_allocations));
		}

		if !ok && !path_error {
			assert(!accepted.ticket.owner_token && !accepted.frontier.count && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
		}

		control_reference: *Service.Source_Backing;
		Service.with_lock(
			*fixture.session.gate,
			#code {
				fixture.session.faults.source_update_allocation_hook = null;
				fixture.session.faults.source_update_allocation_data = null;
				fixture.session.faults.registration_allocation_hook = null;
				fixture.session.faults.registration_allocation_data = null;
				fixture.session.faults.source_operation_allocation_hook = null;
				fixture.session.faults.source_operation_allocation_data = null;
				fixture.session.faults.source_provider_allocation_hook = null;
				fixture.session.faults.source_provider_allocation_data = null;
				fixture.session.faults.source_provider_arrays_allocation_hook = null;
				fixture.session.faults.source_provider_arrays_allocation_data = null;
				fixture.session.faults.source_provider_states_allocation_hook = null;
				fixture.session.faults.source_provider_states_allocation_data = null;
				fixture.session.faults.source_provider_revisions_allocation_hook = null;
				fixture.session.faults.source_provider_revisions_allocation_data = null;
				fixture.session.faults.source_batch_pool_allocation_hook = null;
				fixture.session.faults.source_batch_pool_allocation_data = null;
				fixture.session.faults.source_batch_storage_allocation_hook = null;
				fixture.session.faults.source_batch_storage_allocation_data = null;
				fixture.session.faults.source_batch_context_list_allocation_hook = null;
				fixture.session.faults.source_batch_context_list_allocation_data = null;
				fixture.session.faults.source_batch_path_allocation_hook = null;
				fixture.session.faults.source_batch_path_allocation_data = null;
				fixture.session.faults.source_batch_state_list_allocation_hook = null;
				fixture.session.faults.source_batch_state_list_allocation_data = null;
				fixture.session.faults.source_batch_reference_list_allocation_hook = null;
				fixture.session.faults.source_batch_reference_list_allocation_data = null;
				fixture.session.faults.source_batch_state_allocation_hook = null;
				fixture.session.faults.source_batch_state_allocation_data = null;
				fixture.session.faults.source_batch_revisions_allocation_hook = null;
				fixture.session.faults.source_batch_revisions_allocation_data = null;
				fixture.session.faults.source_batch_source_allocation_hook = null;
				fixture.session.faults.source_batch_source_allocation_data = null;
				fixture.session.faults.source_batch_source_bytes_allocation_hook = null;
				fixture.session.faults.source_batch_source_bytes_allocation_data = null;
				fixture.session.faults.source_batch_source_identity_allocation_hook = null;
				fixture.session.faults.source_batch_source_identity_allocation_data = null;
				fixture.session.faults.source_batch_edit_allocation_hook = null;
				fixture.session.faults.source_batch_edit_allocation_data = null;
				fixture.session.faults.source_batch_metadata_allocation_hook = null;
				fixture.session.faults.source_batch_metadata_allocation_data = null;
				fixture.session.faults.source_batch_commit_allocation_hook = null;
				fixture.session.faults.source_batch_commit_allocation_data = null;
				fixture.session.faults.source_batch_frontier_allocation_hook = null;
				fixture.session.faults.source_batch_frontier_allocation_data = null;
				assert(!fixture.session.active_admissions);
				assert(
					fixture.session.ledger.live[Service.Limit_Name.LIVE_HANDLES] == before.live[Service.Limit_Name.LIVE_HANDLES]
						+ output_probe.job.competing_worlds.count + output_probe.job.competing_tickets.count + xx ok
				);
				assert(fixture.session.ledger.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] == before.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS]);
				if track_references {
					state := Service.find_document(fixture.session.provider, source_document);
					assert(
						state && state.overlay.source.references == source_references + xx reference_control,
						"\e[91mSource-reference rollback oracle did not distinguish the retained-reference control.\e[0m"
					);
					if reference_control {
						assert(!fixture.session.faults.retain_source_batch_reference);
						control_reference = state.overlay.source;
					}
				}

				if !ok {
					assert(fixture.session.ledger.live[Service.Limit_Name.IN_FLIGHT_OPERATIONS] == before.live[Service.Limit_Name.IN_FLIGHT_OPERATIONS]);
					assert(Service.bytes_equal(fixture.session.provider.accepted_frontier, batch.description.accepted_frontier));
					assert(fixture.session.identities.operation_counter.next == identities.operation_counter.next + xx output_probe.job.competing_tickets.count);
					expected_world_counter := ifx probe.gate_progress
						then probe.callback_identities.world_counter.next
						else identities.world_counter.next;

					if !path_error || !output_probe.gate_progress {
						assert(fixture.session.identities.world_counter.next == expected_world_counter);
					}
				}

				if new_document {
					original := Service.find_document(fixture.session.provider, Service.harness_document(fixture.host, "a.jai"));
					assert(original && original.has_overlay && original.overlay.source == original_source);
				}

				if batch_frontier {
					assert(fixture.session.provider.frontier_counter.next == frontier_next + xx ok);
					assert(fixture.session.provider.documents.count == documents + xx (ok && (batch_pair || new_document)));
					assert(fixture.session.provider.contexts.count == contexts + xx (ok && (batch_pair || new_document)));
				}

				if later_event || batch_context_list || batch_commit || batch_frontier && (batch_pair || new_document) {
					assert(fixture.session.provider.documents.count == documents + xx ok);
					assert(fixture.session.provider.contexts.count == contexts + xx ok);
					added_event := batch.events[0];
					added := Service.find_document(fixture.session.provider, added_event.document);
					if ok {
						assert(
							added && added.has_overlay
							&& Service.bytes_equal(added.overlay.source.bytes, xx (ifx batch_context_list || new_document then expected_world else "second :: 2;"))
						);
						assert(Service.bytes_equal(added.document, added_event.document) && added.document.data != added_event.document.data);
						assert(Service.bytes_equal(added.binding.document, added_event.binding.document));
						assert(added.binding.absolute_path.encoding == added_event.binding.absolute_path.encoding);
						assert(Service.bytes_equal(added.binding.absolute_path.code_units, added_event.binding.absolute_path.code_units));
						assert(added.binding.provider_policy_version == added_event.binding.provider_policy_version);
						assert(added.binding.document.data == added.document.data);
						assert(added.binding.absolute_path.code_units.data != added_event.binding.absolute_path.code_units.data);
						assert(Service.bytes_equal(added.overlay.installation_revision, added_event.resulting_provider_revision));
						assert(added.overlay.installation_revision.data != added_event.resulting_provider_revision.data);
						assert(Service.bytes_equal(added.overlay.syntax_context, added_event.source_context));
						assert(added.overlay.syntax_context.data != added_event.source_context.data);
						assert(Service.bytes_equal(added.provider_revision, added_event.resulting_provider_revision));
						assert(added.provider_revision.data != added_event.resulting_provider_revision.data);
						assert(added.provider_revision.data != added.overlay.installation_revision.data);
						assert(batch.contexts.count == 1);
						registration := batch.contexts[0];
						admitted := Service.find_context(fixture.session.provider, registration.identity);
						assert(!!admitted);
						assert(Service.bytes_equal(admitted.identity, registration.identity) && admitted.identity.data != registration.identity.data);
						assert(Service.bytes_equal(admitted.descriptor, registration.descriptor) && admitted.descriptor.data != registration.descriptor.data);
						failure, borrowed := Service.validate_context_registration(registration.identity, registration.descriptor);
						assert(failure == .NONE);
						assert(Service.bytes_equal(admitted.paths.visible_filename.code_units, borrowed.paths.visible_filename.code_units));
						assert(Service.bytes_equal(admitted.paths.visible_directory.code_units, borrowed.paths.visible_directory.code_units));
						assert(Service.bytes_equal(admitted.paths.relative_base.code_units, borrowed.paths.relative_base.code_units));
						assert(admitted.paths.visible_filename.code_units.data != borrowed.paths.visible_filename.code_units.data);
						assert(admitted.paths.visible_directory.code_units.data != borrowed.paths.visible_directory.code_units.data);
						assert(admitted.paths.relative_base.code_units.data != borrowed.paths.relative_base.code_units.data);
					} else {
						assert(!added);
						if batch_frontier {
							assert(!Service.find_context(fixture.session.provider, batch.contexts[0].identity));
						}
					}
				}

				if event_kind == .OBSERVE_DISK {
					state := Service.find_document(fixture.session.provider, batch.events[event_index].document);
					assert(state && state.has_overlay && state.overlay.source);
					assert(Service.bytes_equal(state.overlay.source.bytes, xx expected_world));
					if ok {
						assert(state.disk.kind == .PRESENT && state.disk.source);
						assert(Service.bytes_equal(state.disk.source.bytes, xx "answer :: 77;"));
						assert(Service.bytes_equal(state.disk.source.revision, disk_revision));
					} else {
						assert(state.disk.source == disk_source);
					}
				}
			}
		);

		if control_reference {
			push_allocator(Service.owner_allocator(fixture.session));
			Service.release_source(control_reference);
			assert(control_reference.references == source_references);
		}

		if ok {
			observation := await(fixture, accepted.ticket);
			assert(observation.update.kind == .PUBLISHED);
			Service.free_observation(*observation);
			if track_references {
				published := world_of(fixture, accepted.ticket);
				read_ok, description := Service.read_world(fixture.host.service, published);
				assert(read_ok && description.members.count == (ifx later_event || paired_preparation then 2 else 1));
				if later_event || paired_preparation {
					added_found: bool;
					updated_found: bool;
					for description.members {
						if Service.bytes_equal(it.document, batch.events[0].document) {
							assert(!added_found && Service.bytes_equal(it.source.bytes, xx "second :: 2;"));
							added_found = true;
						} else {
							assert(!updated_found && Service.bytes_equal(it.document, batch.events[1].document));
							assert(Service.bytes_equal(it.source.bytes, xx expected_world));
							updated_found = true;
						}
					}

					assert(added_found && updated_found);
				} else {
					assert(Service.bytes_equal(description.members[0].source.bytes, xx expected_world));
					if batch_context_list || new_document {
						assert(Service.bytes_equal(description.members[0].document, batch.events[0].document));
					}
				}

				release(fixture, published);
			}

			release(fixture, accepted.ticket);
		}

		free(accepted.frontier.data,, allocator);
		for output_probe.job.competing_worlds {
			read_ok := Service.read_world(fixture.host.service, it);
			assert(read_ok);
			release(fixture, it);
		}

		array_free(output_probe.job.competing_worlds);
		for output_probe.job.competing_tickets {
			observation := await(fixture, it);
			assert(observation.update.kind == .PUBLISHED);
			Service.free_observation(*observation);
			release(fixture, it);
		}

		array_free(output_probe.job.competing_tickets);
		free_records(probe.job.records);
		free(error.path.data,, allocator);
		free(error.document.data,, allocator);
		close_output_probe(*output_probe);
		if track_references {
			read_ok, description := Service.read_world(fixture.host.service, sentinel_world);
			assert(read_ok && description.members.count == 1);
			assert(Service.bytes_equal(description.members[0].source.bytes, xx "second :: 2;"));
			release(fixture, sentinel_world);
		}

		free(disk_revision.data);
		finish_retain(test);
	}

	print(
		#run join(
			"X3/X5 source receipt capacity race/private attempt cleanup/released charges/checked retry/provider atomicity",
			" (direct = %, list = %, provider = %, arrays = %, states = %, revisions = %, reject receipt = %, pool = %,",
			" reference control = %, transfer = %, batch sources = %, batch source bytes = %, batch source identities = %,",
			" batch edits = %, sequential edits = %, batch metadata = %, event = %, later event = %, context list = %,",
			" path reservation = %, path copy = %, commit arrays = %, commit callback at = %, new document = %, frontier = %, paired = %) \e[92mPASS\e[0m\n"
		),
		direct,
		list,
		provider,
		arrays,
		states,
		revisions,
		reject_receipt,
		pool,
		reference_control,
		transfer,
		batch_sources,
		batch_source_bytes,
		batch_source_identities,
		batch_edits,
		sequential_edits,
		batch_metadata,
		event_kind,
		later_event,
		batch_context_list,
		batch_paths,
		path_error,
		batch_commit,
		commit_callback_at,
		new_document,
		batch_frontier,
		batch_pair
	);
}

test_source_registration_failure_control :: (
	update := false,
	list := false,
	provider := false,
	arrays := false,
	states := false,
	revisions := false,
	pool := false,
	retry := true,
	cleanup_action: Output_Action = .NONE,
	cleanup_on_thread := false,
	advance_frontier := false,
	restore_quota := false,
	late_quota: Output_Action = .NONE,
	precedence_control := false,
	frontier_control := false,
	$gate_check := false,
	$hold_gate := false
) {
	allocation_count := ifx arrays || revisions
		then 2
		else ifx list || provider || states || pool
			then 1
			else 3;
	capacity_race := cleanup_action == .FILL_REGISTRATION_CAPACITY || cleanup_action == .FILL_OPERATION_CAPACITY;
	quota_race := cleanup_action == .TAKE_RETAIN_CAPACITY || cleanup_action == .TAKE_OPERATION_CAPACITY;
	state_changed := cleanup_action != .NONE && !capacity_race && !quota_race;
	quota := ifx cleanup_action == .TAKE_OPERATION_CAPACITY || late_quota == .TAKE_OPERATION_CAPACITY
		then Service.Limit_Name.IN_FLIGHT_OPERATIONS
		else Service.Limit_Name.LIVE_HANDLES;

	assert(!restore_quota || quota_race && !advance_frontier);
	assert(!frontier_control || advance_frontier && !precedence_control && (
		cleanup_action == .REQUEST_SHUTDOWN || cleanup_action == .RETIRE_AND_REUSE_SESSION
	));
	assert(
		!precedence_control
		|| (
			(state_changed || quota_race && (advance_frontier || retry) || capacity_race && retry && !advance_frontier)
			&& !(list || provider || states || pool)
		)
	);
	assert(late_quota == .NONE || (
		(cleanup_action == .REQUEST_SHUTDOWN || cleanup_action == .RETIRE_AND_REUSE_SESSION)
		&& (late_quota == .TAKE_RETAIN_CAPACITY || late_quota == .TAKE_OPERATION_CAPACITY)
	));

	for 1..allocation_count {
		fail_at := it;
		if cleanup_action != .NONE && fail_at == 1 {
			continue;
		}


		test := prepared_retain(.WORLD, .ARRAYS);
		fixture := test.drain.fixture;
		if revisions {
			extra := Service.begin_batch(fixture.host);
			assert(Service.set_overlay(*extra, "b.jai", "second :: 2;"));
			added_ok, added := Service.submit_batch(*extra);
			assert(added_ok);
			observation := await(fixture, added.ticket);
			assert(observation.update.kind == .PUBLISHED);
			Service.free_observation(*observation);
			release(fixture, added.ticket);
			free(added.frontier.data);
		}

		batch := Service.begin_batch(fixture.host);
		assert(Service.set_overlay(*batch, "a.jai", "answer :: 77;"));
		gate_probe := Source_Join_Gate_Probe.{session = fixture.session};
		#if gate_check {
			init(*gate_probe.completed);
		}

		probe := Registration_Probe.{
			fail_at = fail_at,
			denial_gate = ifx gate_check then *gate_probe,
			hold_denial_gate = hold_gate,
		};
		Service.with_lock(
			*fixture.session.gate,
			#code {
				if pool {
					fixture.session.faults.source_batch_pool_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_batch_pool_allocation_data = *probe;
					fixture.session.faults.retry_failed_source_batch_pool = retry;
				} else if revisions {
					fixture.session.faults.source_provider_revisions_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_provider_revisions_allocation_data = *probe;
					fixture.session.faults.retry_failed_source_provider_revisions = retry;
				} else if states {
					fixture.session.faults.source_provider_states_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_provider_states_allocation_data = *probe;
					fixture.session.faults.retry_failed_source_provider_states = retry;
				} else if arrays {
					fixture.session.faults.source_provider_arrays_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_provider_arrays_allocation_data = *probe;
					fixture.session.faults.retry_failed_source_provider_arrays = retry;
				} else if provider {
					fixture.session.faults.source_provider_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_provider_allocation_data = *probe;
					fixture.session.faults.retry_failed_source_provider = retry;
				} else if list {
					fixture.session.operations.allocated = fixture.session.operations.count;
					fixture.session.faults.source_operation_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_operation_allocation_data = *probe;
					fixture.session.faults.retry_failed_source_operation = retry;
				} else if update {
					fixture.session.faults.source_update_allocation_hook = registration_allocation_probe;
					fixture.session.faults.source_update_allocation_data = *probe;
					fixture.session.faults.retry_failed_source_update = retry;
				} else {
					fixture.session.faults.registration_allocation_hook = registration_allocation_probe;
					fixture.session.faults.registration_allocation_data = *probe;
					fixture.session.faults.retry_failed_source_registration = retry;
				}
				fixture.session.faults.prefer_failed_source_preparation = precedence_control;
				fixture.session.faults.prefer_stale_source_frontier = frontier_control;
			}
		);

		cleanup_job := Output_Interleaving.{
			drain			= test.drain,
			action			= cleanup_action,
			await_shutdown	= true,
		};
		frontier_job := Output_Interleaving.{
			drain	= test.drain,
			action	= .REPLACE_SOURCE,
		};
		quota_job := Output_Interleaving.{
			drain	= test.drain,
			action	= late_quota,
		};
		cleanup_order := Source_Cleanup_Order.{
			session				= ifx gate_check then fixture.session,
			hold_gate			= hold_gate,
			job					= ifx cleanup_action != .NONE then *cleanup_job,
			job_on_thread		= cleanup_on_thread,
			allocation_probe	= *probe,
			frontier_job		= ifx advance_frontier then *frontier_job,
			expected_frontier	= ifx capacity_race || quota_race then batch.description.accepted_frontier,
			quota_job			= ifx late_quota != .NONE then *quota_job,
		};
		before_quota: Service.Resource_Ledger;
		if quota_race || late_quota != .NONE {
			Service.with_lock(
				*fixture.session.gate,
				#code {
					before_quota = fixture.session.ledger;
					if restore_quota {
						cleanup_order.quota = quota;
						cleanup_order.quota_limit = before_quota.limits.values[quota];
					}
				}
			);
		}

		#if gate_check {
			assert(!source_call_pins(fixture.session));
		}

		previous_cleanup_order := context.source_cleanup_order;
		context.source_cleanup_order = *cleanup_order;
		Service.with_lock(
			*allocation_ledger.gate,
			#code {
				assert(!allocation_ledger.source_cleanup_order);
				allocation_ledger.source_cleanup_order = *cleanup_order;
			}
		);

		ok, accepted, error := Service.submit_source_batch(fixture.host.service, fixture.host.session, receipt_source_batch(batch));
		context.source_cleanup_order = previous_cleanup_order;
		Service.with_lock(
			*allocation_ledger.gate,
			#code {
				allocation_ledger.source_cleanup_order = null;
			}
		);

		assert(cleanup_order.count == fail_at - 1 && cleanup_order.freed == cleanup_order.count && !cleanup_order.pending_size);
		retired := cleanup_action == .RETIRE_AND_REUSE_SESSION;
		retry_allocations := ifx capacity_race && !update && !arrays && !revisions
			then cleanup_order.registration_needed
			else allocation_count;

		quota_blocked := quota_race && !restore_quota;
		retry_backing := retry && !precedence_control;
		assert(cleanup_order.retried == (retry_backing && !state_changed && !quota_blocked && !!retry_allocations));
		assert(cleanup_order.quota_restored == restore_quota);
		#if gate_check {
			assert(cleanup_order.checked_frees == fail_at - 1);
			assert(!source_call_pins(fixture.session));
		}

		if capacity_race {
			Service.with_lock(
				*fixture.session.gate,
				#code {
					assert(Service.bytes_equal(
						fixture.session.provider.accepted_frontier,
						ifx retry_backing
							then accepted.frontier
							else cleanup_order.expected_frontier
					));
				}
			);
		}

		if restore_quota {
			assert(cleanup_job.ok && ok == retry_backing);
			Service.with_lock(
				*fixture.session.gate,
				#code {
					session := fixture.session;
					assert(session.ledger.limits.values[quota] == before_quota.limits.values[quota]);
					assert(Service.bytes_equal(
						session.provider.accepted_frontier,
						ifx retry_backing
							then accepted.frontier
							else cleanup_order.expected_frontier
					));
					if !retry_backing {
						assert(session.ledger.live[quota] == before_quota.live[quota]);
						assert(session.ledger.reserved[quota] == before_quota.reserved[quota]);
					}
				}
			);
		}

		if quota_blocked {
			assert(cleanup_job.ok && !ok && !accepted.ticket.owner_token && !accepted.frontier.count);
			assert(probe.allocations == fail_at && frontier_job.ok == advance_frontier);
			if advance_frontier {
				frontier_won := error.code == .BASE_MISMATCH && error.scope == .FRONTIER;
				assert(frontier_won == !precedence_control);
				if precedence_control {
					assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
				}
			} else if retry_backing {
				assert(error.code == .ADMISSION_DENIED);
				assert(error.admission.kind == .LIMIT && error.admission.limit == quota);
			} else {
				assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
			}

			Service.with_lock(
				*fixture.session.gate,
				#code {
					session := fixture.session;
					assert(Service.bytes_equal(session.provider.accepted_frontier, cleanup_order.expected_frontier) == !advance_frontier);
					if advance_frontier {
						state := Service.find_document(session.provider, Service.harness_document(fixture.host, "a.jai"));
						assert(state && state.has_overlay && state.overlay.source);
						assert(Service.bytes_equal(state.overlay.source.bytes, xx "answer :: 99;"));
					}
					assert(session.ledger.live[quota] == before_quota.live[quota]);
					assert(session.ledger.reserved[quota] == before_quota.reserved[quota]);
					assert(session.ledger.limits.values[quota] == session.ledger.live[quota] + session.ledger.reserved[quota]);
					session.ledger.limits.values[quota] = before_quota.limits.values[quota];
				}
			);
		} else if state_changed {
			assert(cleanup_job.ok && !ok && !accepted.ticket.owner_token && !accepted.frontier.count);
			assert(frontier_job.ok == advance_frontier);
			assert(probe.allocations == fail_at);
			winner_matched := ifx retired
				then error.code == .INVALID_HANDLE && error.handle_kind == .SESSION
				else ifx cleanup_action == .REPLACE_SOURCE
					then error.code == .BASE_MISMATCH && error.scope == .FRONTIER
					else error.code == .SERVICE_CLOSED;

			assert(winner_matched == !(precedence_control || frontier_control));
			if precedence_control {
				assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
			}
			if frontier_control {
				assert(error.code == .BASE_MISMATCH && error.scope == .FRONTIER);
			}

			if retired {
				assert(!Service.session_of(fixture.host.service, fixture.host.session));
				assert(!!cleanup_job.replacement_world.owner_token);
				assert(Service.read_world(fixture.host.service, cleanup_job.replacement_world));
			} else if cleanup_action == .REPLACE_SOURCE {
				Service.with_lock(
					*fixture.session.gate,
					#code {
						state := Service.find_document(fixture.session.provider, Service.harness_document(fixture.host, "a.jai"));
						assert(state && state.has_overlay && state.overlay.source);
						assert(Service.bytes_equal(state.overlay.source.bytes, xx "answer :: 99;"));
					}
				);
			}
			if late_quota != .NONE {
				assert(quota_job.ok);
				Service.with_lock(
					*fixture.session.gate,
					#code {
						ledger := *fixture.session.ledger;
						assert(ledger.limits.values[quota] == ledger.live[quota] + ledger.reserved[quota]);
						assert(ledger.limits.values[quota] < before_quota.limits.values[quota]);
						ledger.limits.values[quota] = before_quota.limits.values[quota];
					}
				);
			}
		} else if retry_backing {
			expected_allocations := fail_at + retry_allocations;
			assert(
				ok && accepted.ticket.owner_token && probe.allocations == expected_allocations,
				"Cleanup % (update %, arrays %, revisions %, threaded %, ordinal %): ok %, allocations % expected %, error %.",
				cleanup_action,
				update,
				arrays,
				revisions,
				cleanup_on_thread,
				fail_at,
				ok,
				probe.allocations,
				expected_allocations,
				error
			);
		} else {
			assert(!ok && !accepted.ticket.owner_token && !accepted.frontier.count);
			assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
			assert(probe.allocations == fail_at);
		}

		#if gate_check {
			assert(gate_probe.callbacks == 1 && gate_probe.progress == !hold_gate);
			assert(thread_is_done(*gate_probe.thread, 10_000));
			thread_deinit(*gate_probe.thread);
			destroy(*gate_probe.completed);
		}

		Service.with_lock(
			*fixture.session.gate,
			#code {
				fixture.session.faults.registration_allocation_hook = null;
				fixture.session.faults.registration_allocation_data = null;
				fixture.session.faults.retry_failed_source_registration = false;
				fixture.session.faults.prefer_failed_source_preparation = false;
				fixture.session.faults.prefer_stale_source_frontier = false;
				fixture.session.faults.source_update_allocation_hook = null;
				fixture.session.faults.source_update_allocation_data = null;
				fixture.session.faults.retry_failed_source_update = false;
				fixture.session.faults.source_operation_allocation_hook = null;
				fixture.session.faults.source_operation_allocation_data = null;
				fixture.session.faults.retry_failed_source_operation = false;
				fixture.session.faults.source_provider_allocation_hook = null;
				fixture.session.faults.source_provider_allocation_data = null;
				fixture.session.faults.retry_failed_source_provider = false;
				fixture.session.faults.source_provider_arrays_allocation_hook = null;
				fixture.session.faults.source_provider_arrays_allocation_data = null;
				fixture.session.faults.retry_failed_source_provider_arrays = false;
				fixture.session.faults.source_provider_states_allocation_hook = null;
				fixture.session.faults.source_provider_states_allocation_data = null;
				fixture.session.faults.retry_failed_source_provider_states = false;
				fixture.session.faults.source_provider_revisions_allocation_hook = null;
				fixture.session.faults.source_provider_revisions_allocation_data = null;
				fixture.session.faults.retry_failed_source_provider_revisions = false;
				fixture.session.faults.source_batch_pool_allocation_hook = null;
				fixture.session.faults.source_batch_pool_allocation_data = null;
				fixture.session.faults.retry_failed_source_batch_pool = false;
			}
		);

		if ok {
			observation := await(fixture, accepted.ticket);
			assert(observation.update.kind == .PUBLISHED);
			Service.free_observation(*observation);
			release(fixture, accepted.ticket);
			free(accepted.frontier.data);
		}

		if capacity_race {
			assert(cleanup_job.ok);
			assert(!!cleanup_job.competing_worlds.count == (cleanup_action == .FILL_REGISTRATION_CAPACITY));
			assert(!!cleanup_job.competing_tickets.count == (cleanup_action == .FILL_OPERATION_CAPACITY));
			for cleanup_job.competing_worlds {
				assert(Service.read_world(fixture.host.service, it));
				release(fixture, it);
			}

			for cleanup_job.competing_tickets {
				observation := await(fixture, it);
				assert(observation.update.kind == .PUBLISHED);
				Service.free_observation(*observation);
				release(fixture, it);
			}

			array_free(cleanup_job.competing_worlds);
			array_free(cleanup_job.competing_tickets);
		}

		if retired {
			release(fixture, cleanup_job.replacement_world);
			for test.held {
				release(fixture, it);
			}

			array_free(test.held);
			release(fixture, test.source);
			finish_drain(test.drain, session_released = true);
		} else {
			finish_retain(test);
		}
	}

	print(
		#run join(
			"X5 source ticket/update/list/provider failed-backing provider-admission negative controls",
			" (update = %, list = %, provider = %, arrays = %, states = %, revisions = %, pool = %,",
			" retry = %, cleanup = %, threaded = %, advance_frontier = %, restore_quota = %, late_quota = %,",
			" precedence_control = %, frontier_control = %) \e[92mPASS\e[0m\n"
		),
		update,
		list,
		provider,
		arrays,
		states,
		revisions,
		pool,
		retry,
		cleanup_action,
		cleanup_on_thread,
		advance_frontier,
		restore_quota,
		late_quota,
		precedence_control,
		frontier_control
	);
}

test_source_provider_arrays_refresh :: (direct := false, empty := false, states := false) {
	test := prepared_retain(.WORLD, .REUSE);
	fixture := test.drain.fixture;
	probe := Registration_Probe.{
		direct = direct,
		job = .{
			drain = test.drain,
			action = ifx empty
				then .NONE
				else .GROW_PROVIDER_CLONE_COUNTS
		},
	};

	backing: Service.Source_Provider_Backing;
	Service.with_lock(
		*fixture.session.gate,
		#code {
			documents_count := fixture.session.provider.documents.count;
			contexts_count := fixture.session.provider.contexts.count;
			before := fixture.session.ledger;
			identities := fixture.session.identities;
			assert(documents_count && contexts_count);
			if states {
				fixture.session.faults.source_provider_states_allocation_hook = registration_allocation_probe;
				fixture.session.faults.source_provider_states_allocation_data = *probe;
			} else {
				fixture.session.faults.source_provider_arrays_allocation_hook = registration_allocation_probe;
				fixture.session.faults.source_provider_arrays_allocation_data = *probe;
			}
			if empty {
				fixture.session.provider.documents.count = 0;
				fixture.session.provider.contexts.count = 0;
			}

			prepared := Service.prepare_source_provider_arrays(fixture.session, *backing);
			assert(prepared);
			if states {
				objects_ready := Service.prepare_source_provider_states(fixture.session, *backing);
				assert(objects_ready);
				if empty {
					assert(!probe.allocations && !backing.states_count);
				} else {
					assert(probe.allocations == documents_count && probe.gate_progress && probe.job.ok);
					assert(backing.states_count == documents_count);
					assert(!Service.source_provider_states_ready(fixture.session, *backing));
					prefix := backing.documents[0];
					assert(prefix && !prefix.disk.source && !prefix.overlay.source && !prefix.used_revisions.count);
					arrays_ready := Service.prepare_source_provider_arrays(fixture.session, *backing);
					assert(arrays_ready && Service.source_provider_arrays_ready(fixture.session, *backing));
					assert(backing.documents[0] == prefix && backing.states_count == documents_count);
					states_ready := Service.prepare_source_provider_states(fixture.session, *backing);
					assert(states_ready && probe.allocations == documents_count + 1);
					assert(backing.states_count == documents_count + 1 && backing.documents[0] == prefix);
					assert(backing.documents[documents_count] != prefix);
				}
			} else if empty {
				assert(!probe.allocations && !backing.documents.count && !backing.contexts.count);
			} else {
				assert(probe.allocations == 2 && probe.gate_progress && probe.job.ok);
				assert(!backing.documents.count && !backing.contexts.count);
				assert(!Service.source_provider_arrays_ready(fixture.session, *backing));
				assert(fixture.session.provider.documents.count == documents_count + 1);
				assert(fixture.session.provider.contexts.count == contexts_count + 1);
				refreshed := Service.prepare_source_provider_arrays(fixture.session, *backing);
				assert(refreshed && probe.allocations == 4);
				assert(backing.documents.count == documents_count + 1);
				assert(backing.contexts.count == contexts_count + 1);
			}

			assert(Service.source_provider_arrays_ready(fixture.session, *backing));
			fixture.session.provider.documents.count = documents_count;
			fixture.session.provider.contexts.count = contexts_count;
			if states && !empty {
				prefix := backing.documents[0];
				trimmed := Service.prepare_source_provider_states(fixture.session, *backing);
				assert(trimmed && Service.source_provider_states_ready(fixture.session, *backing));
				assert(backing.documents[0] == prefix && !backing.documents[documents_count]);
				assert(probe.allocations == documents_count + 1);
			}

			fixture.session.faults.source_provider_arrays_allocation_hook = null;
			fixture.session.faults.source_provider_arrays_allocation_data = null;
			fixture.session.faults.source_provider_states_allocation_hook = null;
			fixture.session.faults.source_provider_states_allocation_data = null;
			Service.finish_source_provider_backing(fixture.session, *backing);
			assert(!backing.documents.count && !backing.contexts.count);
			assert(!fixture.session.active_admissions);
			for before.live {
				assert(fixture.session.ledger.live[it_index] == it && fixture.session.ledger.reserved[it_index] == before.reserved[it_index]);
			}

			assert(fixture.session.identities.operation_counter.next == identities.operation_counter.next);
			assert(fixture.session.identities.world_counter.next == identities.world_counter.next);
			assert(fixture.session.identities.result_counter.next == identities.result_counter.next);
		}
	);

	finish_retain(test);
	print(
		"X5 provider clone backing stale-count refresh/prefix preservation/trim/empty allocation-free/cleanup (direct = %, empty = %, states = %) \e[92mPASS\e[0m\n",
		direct,
		empty,
		states
	);
}

test_source_provider_revisions_refresh :: (direct := false, surplus := false) {
	test := prepared_retain(.WORLD, .REUSE);
	fixture := test.drain.fixture;
	if surplus {
		extra := Service.begin_batch(fixture.host);
		assert(Service.set_overlay(*extra, "b.jai", "second :: 2;"));
		added_ok, added := Service.submit_batch(*extra);
		assert(added_ok);
		observation := await(fixture, added.ticket);
		assert(observation.update.kind == .PUBLISHED);
		Service.free_observation(*observation);
		release(fixture, added.ticket);
		free(added.frontier.data);
	}

	allocation_probe := Registration_Probe.{
		direct = direct,
		job = .{drain = test.drain, action = .GROW_PROVIDER_REVISION_COUNTS},
	};
	cleanup_probe := Registration_Probe.{
		direct = direct,
		job = .{drain = test.drain, action = .GROW_PROVIDER_REVISION_COUNTS},
	};
	backing: Service.Source_Provider_Backing;
	Service.with_lock(
		*fixture.session.gate,
		#code {
			push_allocator(Service.owner_allocator(fixture.session));
			before := fixture.session.ledger;
			identities := fixture.session.identities;
			documents_count := fixture.session.provider.documents.count;
			extra_allocations := surplus.(s64);
			assert(documents_count == 1 + extra_allocations);
			revisions_count := fixture.session.provider.documents[0].used_revisions.count;
			source_references := fixture.session.provider.documents[0].overlay.source.references;
			assert(!!revisions_count);
			arrays_ready := Service.prepare_source_provider_arrays(fixture.session, *backing);
			states_ready := Service.prepare_source_provider_states(fixture.session, *backing);
			assert(arrays_ready && states_ready && backing.states_count == documents_count);
			prefix := backing.documents[0];
			fixture.session.faults.source_provider_revisions_allocation_hook = registration_allocation_probe;
			fixture.session.faults.source_provider_revisions_allocation_data = *allocation_probe;
			fixture.session.faults.source_provider_revisions_cleanup_hook = registration_allocation_probe;
			fixture.session.faults.source_provider_revisions_cleanup_data = *cleanup_probe;

			prepared := Service.prepare_source_provider_revisions(fixture.session, *backing);
			assert(prepared && allocation_probe.allocations == 1 && cleanup_probe.allocations == 1);
			assert(allocation_probe.gate_progress && allocation_probe.job.ok && cleanup_probe.gate_progress && cleanup_probe.job.ok);
			assert(fixture.session.provider.documents[0].used_revisions.count == revisions_count + 2);
			assert(backing.documents[0] == prefix && !prefix.used_revisions.data && !prefix.used_revisions.allocated);
			assert(!Service.source_provider_revisions_ready(fixture.session, *backing));
			refreshed := Service.prepare_source_provider_revisions(fixture.session, *backing);
			if surplus {
				second_ready := Service.prepare_source_provider_revisions(fixture.session, *backing);
				assert(second_ready && backing.documents[1].used_revisions.allocated);
				assert(!backing.documents[1].used_revisions.count && !backing.documents[1].disk.source && !backing.documents[1].overlay.source);
			}

			assert(refreshed && Service.source_provider_revisions_ready(fixture.session, *backing));
			assert(allocation_probe.allocations == 2 + extra_allocations && cleanup_probe.allocations == 1);
			assert(prefix.used_revisions.allocated == revisions_count + 2);

			old_storage := prefix.used_revisions.data;
			array_add(*fixture.session.provider.documents[0].used_revisions, fixture.session.provider.documents[0].used_revisions[0]);
			cleanup_probe.allocations = 0;
			cleanup_probe.gate_progress = false;
			cleanup_probe.job.ok = false;
			replaced := Service.prepare_source_provider_revisions(fixture.session, *backing);
			assert(replaced && allocation_probe.allocations == 3 + extra_allocations && cleanup_probe.allocations == 1);
			assert(cleanup_probe.gate_progress && cleanup_probe.job.ok);
			assert(backing.documents[0] == prefix && prefix.used_revisions.data != old_storage);
			assert(prefix.used_revisions.allocated == revisions_count + 3);
			assert(!Service.source_provider_revisions_ready(fixture.session, *backing));
			ready := Service.prepare_source_provider_revisions(fixture.session, *backing);
			assert(ready && Service.source_provider_revisions_ready(fixture.session, *backing));
			assert(allocation_probe.allocations == 4 + extra_allocations && cleanup_probe.allocations == 2);
			assert(prefix.used_revisions.allocated == revisions_count + 4);
			assert(!prefix.used_revisions.count && !prefix.disk.source && !prefix.overlay.source);
			assert(fixture.session.provider.documents[0].overlay.source.references == source_references);
			if surplus {
				retained_storage := prefix.used_revisions.data;
				fixture.session.provider.documents.count = 1;
				cleanup_probe.allocations = 0;
				cleanup_probe.gate_progress = false;
				cleanup_probe.job.ok = false;
				trimmed := Service.prepare_source_provider_states(fixture.session, *backing);
				assert(trimmed && Service.source_provider_states_ready(fixture.session, *backing));
				assert(backing.states_count == 1 && backing.documents[0] == prefix && !backing.documents[1]);
				assert(prefix.used_revisions.data == retained_storage && prefix.used_revisions.allocated == revisions_count + 4);
				assert(cleanup_probe.allocations == 1 && cleanup_probe.gate_progress && cleanup_probe.job.ok);
				assert(allocation_probe.allocations == 5 && !Service.source_provider_revisions_ready(fixture.session, *backing));
				prefix_ready := Service.prepare_source_provider_revisions(fixture.session, *backing);
				assert(prefix_ready && Service.source_provider_revisions_ready(fixture.session, *backing));
				assert(allocation_probe.allocations == 6 && cleanup_probe.allocations == 2);
				assert(prefix.used_revisions.allocated == revisions_count + 5);

				fixture.session.provider.documents.count = documents_count;
				restored := Service.prepare_source_provider_states(fixture.session, *backing);
				assert(restored && Service.source_provider_states_ready(fixture.session, *backing));
				assert(backing.documents[0] == prefix && !backing.documents[1].used_revisions.data);
				assert(!Service.source_provider_revisions_ready(fixture.session, *backing));
				second_ready := Service.prepare_source_provider_revisions(fixture.session, *backing);
				assert(second_ready && Service.source_provider_revisions_ready(fixture.session, *backing));
				assert(allocation_probe.allocations == 7 && cleanup_probe.allocations == 2);
				assert(!backing.documents[1].used_revisions.count && !backing.documents[1].disk.source && !backing.documents[1].overlay.source);
				assert(fixture.session.provider.documents[0].overlay.source.references == source_references);
			}

			fixture.session.provider.documents[0].used_revisions.count = revisions_count;
			fixture.session.faults.source_provider_revisions_allocation_hook = null;
			fixture.session.faults.source_provider_revisions_allocation_data = null;
			Service.finish_source_provider_backing(fixture.session, *backing);
			assert(cleanup_probe.allocations == 3 + extra_allocations);
			fixture.session.faults.source_provider_revisions_cleanup_hook = null;
			fixture.session.faults.source_provider_revisions_cleanup_data = null;
			assert(!backing.states_count && !backing.documents.count && !backing.contexts.count);
			assert(!fixture.session.active_admissions);
			for before.live {
				assert(fixture.session.ledger.live[it_index] == it && fixture.session.ledger.reserved[it_index] == before.reserved[it_index]);
			}

			assert(fixture.session.identities.operation_counter.next == identities.operation_counter.next);
			assert(fixture.session.identities.world_counter.next == identities.world_counter.next);
			assert(fixture.session.identities.result_counter.next == identities.result_counter.next);
		}
	);

	finish_retain(test);
	print("X5 provider revision current counts/stale discard/replacement/surplus/cleanup reentry/no source retains (direct = %, surplus = %) \e[92mPASS\e[0m\n", direct, surplus);
}

test_source_provider_revisions_empty :: (empty_provider := false) {
	test := prepared_retain(.WORLD, .REUSE);
	fixture := test.drain.fixture;
	probe := Registration_Probe.{fail_at = 1};
	backing: Service.Source_Provider_Backing;
	Service.with_lock(
		*fixture.session.gate,
		#code {
			before := fixture.session.ledger;
			identities := fixture.session.identities;
			assert(fixture.session.provider.documents.count == 1);
			revisions_count := fixture.session.provider.documents[0].used_revisions.count;
			assert(!!revisions_count);
			fixture.session.faults.source_provider_revisions_allocation_hook = registration_allocation_probe;
			fixture.session.faults.source_provider_revisions_allocation_data = *probe;
			if empty_provider {
				fixture.session.provider.documents.count = 0;
			} else {
				fixture.session.provider.documents[0].used_revisions.count = 0;
			}

			arrays_ready := Service.prepare_source_provider_arrays(fixture.session, *backing);
			states_ready := Service.prepare_source_provider_states(fixture.session, *backing);
			assert(arrays_ready && states_ready && Service.source_provider_revisions_ready(fixture.session, *backing));
			prepared := Service.prepare_source_provider_revisions(fixture.session, *backing);
			assert(prepared && Service.source_provider_revisions_ready(fixture.session, *backing));
			assert(!probe.allocations);
			for 0..backing.states_count - 1 {
				assert(!backing.documents[it].used_revisions.data && !backing.documents[it].used_revisions.allocated);
			}

			fixture.session.provider.documents.count = 1;
			fixture.session.provider.documents[0].used_revisions.count = revisions_count;
			fixture.session.faults.source_provider_revisions_allocation_hook = null;
			fixture.session.faults.source_provider_revisions_allocation_data = null;
			Service.finish_source_provider_backing(fixture.session, *backing);
			assert(!backing.states_count && !backing.documents.count && !backing.contexts.count);
			assert(!fixture.session.active_admissions);
			for before.live {
				assert(fixture.session.ledger.live[it_index] == it && fixture.session.ledger.reserved[it_index] == before.reserved[it_index]);
			}

			assert(fixture.session.identities.operation_counter.next == identities.operation_counter.next);
			assert(fixture.session.identities.world_counter.next == identities.world_counter.next);
			assert(fixture.session.identities.result_counter.next == identities.result_counter.next);
		}
	);

	finish_retain(test);
	print("X5 provider revision empty backing/no allocation/charges/counters/cleanup (empty provider = %) \e[92mPASS\e[0m\n", empty_provider);
}

test_source_update_counter :: (last_token := false, late := false, direct := false) {
	test := prepared_retain(.WORLD, .REUSE);
	fixture := test.drain.fixture;
	batch := Service.begin_batch(fixture.host);
	assert(Service.set_overlay(*batch, "a.jai", "answer :: 77;"));
	probe := Registration_Probe.{};
	output_probe := Output_Probe.{direct = direct};
	if late {
		output_probe.job = .{drain = test.drain, action = .EXHAUST_OPERATION_COUNTER};
	}

	allocator := open_output_probe(*output_probe);
	before: Service.Resource_Ledger;
	identities: Service.Session_Identities;
	Service.with_lock(
		*fixture.session.gate,
		#code {
			before = fixture.session.ledger;
			identities = fixture.session.identities;
			fixture.session.faults.source_update_allocation_hook = registration_allocation_probe;
			fixture.session.faults.source_update_allocation_data = *probe;
			if !late {
				fixture.session.identities.operation_counter.next = ifx last_token
					then Service.U64_MAX - 1
					else Service.U64_MAX;
			}
		}
	);

	ok, accepted, error := Service.submit_source_batch(
		fixture.host.service,
		fixture.host.session,
		receipt_source_batch(batch)
		,, allocator
	);

	if last_token {
		assert(ok && accepted.ticket.owner_token && probe.allocations == 3 && output_probe.allocations == 1);
		polled, receipt := Service.poll(fixture.host.service, accepted.ticket);
		assert(polled);
		token_bytes := Service.little_endian(Service.U64_MAX - 1, 8);
		expected := Service.make_key("operation", fixture.host.session_identity.([]u8), token_bytes);
		assert(Service.bytes_equal(receipt.operation_identity.([]u8), expected));
		free(token_bytes.data);
		free(expected.data);
		Service.free_observation(*receipt);

		observation := await(fixture, accepted.ticket);
		assert(observation.update.kind == .PUBLISHED);
		Service.free_observation(*observation);
		release(fixture, accepted.ticket);
		second_batch := Service.begin_batch(fixture.host);
		assert(Service.set_overlay(*second_batch, "a.jai", "answer :: 88;"));
		second_ok, second, second_error := Service.submit_source_batch(fixture.host.service, fixture.host.session, receipt_source_batch(second_batch));
		assert(!second_ok && !second.ticket.owner_token && second_error.code == .ADMISSION_DENIED && second_error.admission.kind == .RESOURCE_EXHAUSTED && probe.allocations == 3);
	} else {
		assert(!ok && !accepted.ticket.owner_token && !accepted.frontier.count);
		assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
		assert(probe.allocations == (ifx late then 3 else 0));
		assert(output_probe.allocations == (ifx late then 1 else 0));
		if late {
			assert(output_probe.gate_progress && output_probe.job.ok);
		}
	}

	Service.with_lock(
		*fixture.session.gate,
		#code {
			assert(fixture.session.identities.operation_counter.next == Service.U64_MAX);
			assert(!fixture.session.active_admissions);
			if !ok {
				assert(Service.bytes_equal(fixture.session.provider.accepted_frontier, batch.description.accepted_frontier));
				assert(fixture.session.identities.world_counter.next == identities.world_counter.next);
				for before.live {
					assert(fixture.session.ledger.live[it_index] == it && fixture.session.ledger.reserved[it_index] == before.reserved[it_index]);
				}
			}

			fixture.session.identities.operation_counter = identities.operation_counter;
			fixture.session.faults.source_update_allocation_hook = null;
			fixture.session.faults.source_update_allocation_data = null;
		}
	);

	free(accepted.frontier.data,, allocator);
	close_output_probe(*output_probe);
	finish_retain(test);
	print(
		"X5 source update initial/receipt-late counter exhaustion/final-token identity/no wrap/provider atomicity (last token = %, late = %, direct = %) \e[92mPASS\e[0m\n",
		last_token,
		late,
		direct
	);
}

test_source_receipt_failures :: () {
	for bool.[false, true] {
		negative_control := it;
		fixture := open("X5-source-receipt-failure");
		seed := submit(fixture, "answer :: 42;");
		world := world_of(fixture, seed);
		batch := Service.begin_batch(fixture.host);
		assert(Service.set_overlay(*batch, "a.jai", "answer :: 77;"));
		source_batch := receipt_source_batch(batch);
		before: Service.Resource_Ledger;
		Service.with_lock(
			*fixture.session.gate,
			#code {
				before = fixture.session.ledger;
				fixture.session.faults.allow_failed_submit_output = negative_control;
			}
		);

		probe: Output_Probe;
		allocator := open_output_probe(*probe);
		fail_at: s64 = 1;
		while true {
			probe.fail_at = fail_at;
			probe.allocations = 0;
			ok, accepted, error := Service.submit_source_batch(
				fixture.host.service,
				fixture.host.session,
				source_batch
				,, allocator
			);

			if !ok {
				assert(!negative_control && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
				assert(!accepted.ticket.owner_token && !accepted.frontier.count);
				assert(probe.allocations == 1 && !probe.backing.live_bytes && !probe.backing.sizes.count);
				Service.with_lock(
					*fixture.session.gate,
					#code {
						assert(Service.bytes_equal(fixture.session.provider.accepted_frontier, source_batch.expected_frontier));
						assert(!fixture.session.active_admissions);
						for before.live {
							assert(fixture.session.ledger.live[it_index] == it && fixture.session.ledger.reserved[it_index] == before.reserved[it_index]);
						}
					}
				);

				fail_at += 1;
				continue;
			}


			assert(probe.allocations == 1 && fail_at == (ifx negative_control then 1 else 2));
			Service.with_lock(
				*fixture.session.gate,
				#code {
					assert(!Service.bytes_equal(fixture.session.provider.accepted_frontier, source_batch.expected_frontier));
					if negative_control {
						assert(!accepted.frontier.count, "\e[91mSource commit-before-copy negative control was not detected.\e[0m");
					} else {
						assert(Service.bytes_equal(fixture.session.provider.accepted_frontier, accepted.frontier));
						assert(fixture.session.provider.accepted_frontier.data != accepted.frontier.data);
						accepted.frontier[0] ^= 1;
						assert(!Service.bytes_equal(fixture.session.provider.accepted_frontier, accepted.frontier));
					}
				}
			);

			free(accepted.frontier.data,, allocator);
			observation := await(fixture, accepted.ticket);
			assert(observation.update.kind == .PUBLISHED);
			Service.free_observation(*observation);
			release(fixture, accepted.ticket);
			break;
		}

		close_output_probe(*probe);
		release(fixture, world);
		release(fixture, seed);
		close(fixture);
	}

	print("X5 source receipt allocation failure/atomic admission/copy isolation/negative control \e[92mPASS\e[0m\n");
}

test_source_receipt_interleavings :: (direct := false) {
	for Output_Action.[.REPLACE_SOURCE, .REQUEST_SHUTDOWN, .REJECT_ACTIVE_RELEASE, .OTHER_DRAIN] {
		action := it;
		for bool.[false, true] {
			fail_copy := it;
			drain := prepared_drain("X3-X5-source-receipt");
			fixture := drain.fixture;
			batch := Service.begin_batch(fixture.host);
			assert(Service.set_overlay(*batch, "a.jai", "answer :: 77;"));
			probe := Output_Probe.{
				fail_at = (ifx fail_copy then 1),
				direct = direct,
				job = .{drain = drain, action = action},
			};

			allocator := open_output_probe(*probe);
			ok, accepted, error := Service.submit_source_batch(
				fixture.host.service,
				fixture.host.session,
				receipt_source_batch(batch)
				,, allocator
			);

			assert(probe.gate_progress && probe.job.ok && probe.allocations == 1);
			if action == .REPLACE_SOURCE {
				assert(!ok && error.code == .BASE_MISMATCH && error.scope == .FRONTIER);
			} else if action == .REQUEST_SHUTDOWN {
				assert(!ok && error.code == .SERVICE_CLOSED);
			} else if fail_copy {
				assert(!ok && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
			} else {
				assert(ok && accepted.frontier.count);
			}

			if ok {
				observation := await(fixture, accepted.ticket);
				assert(observation.update.kind == .PUBLISHED);
				Service.free_observation(*observation);
				release(fixture, accepted.ticket);
			} else {
				assert(!accepted.ticket.owner_token && !accepted.frontier.count);
			}

			free(accepted.frontier.data,, allocator);
			free_records(probe.job.records);
			close_output_probe(*probe);
			finish_drain(drain);
		}
	}

	print("X3/X5 source receipt frontier/shutdown/release/drain/failure interleavings (direct = %) \e[92mPASS\e[0m\n", direct);
}

test_analysis_candidate_snapshot :: () {
	probe: Output_Probe;
	allocator := open_output_probe(*probe);
	for 1..5 {
		probe.fail_at = it;
		probe.allocations = 0;
		ok, snapshot := Service.try_analysis_candidate_snapshot(2, 64, allocator);
		assert(ok == (it == 5) && probe.allocations == min(it, 4));
		if ok {
			assert(snapshot.states.count == 2 && snapshot.documents.count == 2 && snapshot.contexts.count == 2 && snapshot.metadata.count == 64);
		}

		Service.free_analysis_candidate_snapshot(*snapshot, allocator);
		assert(!probe.backing.live_bytes && !probe.backing.sizes.count);
	}

	probe.allocations = 0;
	ok, snapshot := Service.try_analysis_candidate_snapshot(-1, 0, allocator);
	assert(!ok && !probe.allocations);
	ok, snapshot = Service.try_analysis_candidate_snapshot(1, -1, allocator);
	assert(!ok && !probe.allocations);
	probe.fail_at = 0;
	for 0..4 {
		selection := it;
		for bool.[false, true] {
			windows := it;
			test := prepared_retain(.WORLD, .REUSE);
			fixture := test.drain.fixture;
			document := Service.harness_document(fixture.host, "a.jai");
			source: *Service.Source_Backing;
			references: s64;
			Service.with_lock(
				*fixture.session.gate,
				#code {
					source = Service.find_document(fixture.session.provider, document).overlay.source;
					references = source.references;
				}
			);

			posix := u8.[0x41];
			utf16 := u8.[0x41, 0x00];
			namespace := array_copy("provider".([]u8));
			token := array_copy("capture".([]u8));
			state := Service.Document_State.{document = xx "document", provider_revision = xx "revision"};
			if !selection {
				state.has_overlay = true;
				state.overlay = .{source = source, syntax_context = xx "context"};
			} else {
				state.disk = .{
					kind = .PRESENT,
					source = source,
					syntax_context = xx "context",
					provenance = .{consistency = .{kind = .COHERENT_CAPTURE, provider_namespace = namespace, capture_token = token}},
				};
				if selection > 1 {
					state.disk.source = null;
					if selection == {
						case 2;
							state.disk.kind = .ABSENT;
						case 3;
							state.disk.kind = .UNKNOWN;
						case 4;
							state.disk.kind = .UNAVAILABLE;
					}
				}
			}

			contexts := Service.Admitted_Context.[.{
				identity = xx "context",
				paths = .{visible_filename = .{encoding = .POSIX_BYTES, code_units = posix}},
			}];
			if windows {
				contexts[0].paths.visible_filename = .{encoding = .WINDOWS_UTF16LE, code_units = utf16};
			}

			states := (*Service.Document_State).[*state];
			documents := ([]u8).[state.document];
			model: Service.Provider_Model;
			model.documents.data = states.data;
			model.documents.count = states.count;
			model.contexts.data = contexts.data;
			model.contexts.count = contexts.count;
			sized, metadata_count := Service.analysis_candidate_metadata_count(*model, documents);
			assert(sized);
			snapshot_ok, protected := Service.try_analysis_candidate_snapshot(1, metadata_count, allocator);
			assert(snapshot_ok);
			Service.stage_analysis_candidate_snapshot(*model, documents, *protected);
			assert(source.references == references + xx (selection <= 1));
			assert(protected.states[0].document.data != state.document.data);
			assert(protected.contexts[0].paths.visible_filename.code_units.data != contexts[0].paths.visible_filename.code_units.data);
			expected_ok, expected := Service.try_source_candidate_capture(*model, xx "session", xx "frontier", documents, allocator);
			assert(expected_ok);
			contexts[0].paths.visible_filename.code_units[0] ^= 0x20;
			namespace[0] ^= 0x20;
			token[0] ^= 0x20;
			capture_ok, capture := Service.try_source_candidate_capture(*protected.model, xx "session", xx "frontier", documents, allocator);
			assert(capture_ok && Service.bytes_equal(capture.key, expected.key));
			assert(capture.capturable == (selection <= 2));
			assert(capture.members[0].filename == "A" && capture.members[0].filename == expected.members[0].filename);
			if selection == 1 || selection == 2 {
				assert(capture.consistency.kind == .COHERENT_CAPTURE);
				assert(Service.bytes_equal(capture.consistency.provider_namespace, xx "provider"));
				assert(Service.bytes_equal(capture.consistency.capture_token, xx "capture"));
			} else {
				assert(capture.consistency.kind == .IMMUTABLE_CAPTURE);
			}

			contexts[0].paths.visible_filename.code_units.count = Service.S64_MAX;
			sized, metadata_count = Service.analysis_candidate_metadata_count(*model, documents);
			assert(!sized && !metadata_count);
			Service.free_source_candidate_capture(*capture, allocator);
			Service.free_source_candidate_capture(*expected, allocator);
			Service.free_analysis_candidate_snapshot(*protected, allocator);
			assert(source.references == references);
			free(namespace.data);
			free(token.data);
			finish_retain(test);
			assert(!probe.backing.live_bytes && !probe.backing.sizes.count);
		}
	}

	close_output_probe(*probe);
	print("X5 analysis candidate snapshot rollback/metadata isolation/selection/encoding \e[92mPASS\e[0m\n");
}

Analysis_World_Cleanup :: enum {
	UNUSED;
	PARTIAL;
	COUNTER;
	REPLACED_LIST;
	REPLACED_READY;
	RETRY_WORLD;
	RETRY_TASK;
	RETRY_READY;
}

Analysis_World_Cleanup_Probe :: struct {
	registration: Registration_Probe;
	cleanup: *Pool_Cleanup_Probe;
}

analysis_world_cleanup_allocate :: (size: s64, data: *void) -> bool {
	probe := data.(*Analysis_World_Cleanup_Probe);
	if probe.registration.running || cleanup_callback_running(probe.cleanup) {
		return true;
	}


	if !registration_allocation_probe(size, *probe.registration) {
		return false;
	}


	return storage_cleanup_allocation_probe(size, probe.cleanup);
}

test_analysis_world_cleanup :: (direct := false, control: s64 = 0, task := false, combined := false) {
	assert(control >= 0 && control <= 2 && !(direct && control == 2));
	assert(!combined || !task);
	for Analysis_World_Cleanup.[.UNUSED, .PARTIAL, .COUNTER, .REPLACED_LIST, .REPLACED_READY, .RETRY_WORLD, .RETRY_TASK, .RETRY_READY] {
		scenario := it;
		retry_world := scenario == .RETRY_WORLD;
		retry_task := scenario == .RETRY_TASK;
		retry_ready := scenario == .RETRY_READY;
		retry := retry_world || retry_task || retry_ready;
		if retry && !combined || combined && scenario != .PARTIAL && scenario != .UNUSED && scenario != .COUNTER && !retry {
			continue;
		}


		if scenario == .REPLACED_READY && !task {
			continue;
		}


		replaced := scenario == .REPLACED_LIST || scenario == .REPLACED_READY;
		allocations := ifx combined
			then ifx retry_world
				then 29
				else ifx retry
					then 31
					else 27
			else ifx task
				then 5
				else 3;
		targets := ifx retry
			then ifx retry_world then 21 else 26
			else ifx scenario == .PARTIAL
				then allocations - 1
				else ifx replaced
					then 1
					else allocations;
		for 1..targets {
			if combined && (it >= 6 && it <= 9 || scenario == .UNUSED && it < 10 || retry && it < (ifx retry_world then 20 else 23)) {
				continue;
			}


			test := prepared_retain(.WORLD, .REUSE);
			fixture := test.drain.fixture;
			session := fixture.session;
			batch := Service.begin_batch(fixture.host);
			assert(Service.set_overlay(*batch, "b.jai", "second :: 2;"));
			seeded, seed := Service.submit_batch(*batch);
			assert(seeded);
			observation := await(fixture, seed.ticket);
			assert(observation.update.kind == .PUBLISHED);
			Service.free_observation(*observation);
			release(fixture, seed.ticket);
			free(seed.frontier.data);
			if combined {
				while true {
					room: bool;
					Service.with_lock(
						*session.gate,
						#code {
							room = !!session.registry.free_slots.count || session.registry.slots.count < session.registry.slots.allocated;
						}
					);

					if !room {
						break;
					}


					retained, duplicate := Service.retain(fixture.host.service, test.source);
					assert(retained);
					array_add(*test.held, duplicate);
				}
			}

			_, description := Service.describe_session(fixture.host.service, fixture.host.session);
			documents := ([]u8).[Service.harness_document(fixture.host, "a.jai")];
			request := Service.Analysis_Request.{
				version = Service.INTERFACE_VERSION,
				expected_frontier = description.accepted_frontier,
				documents = documents,
			};
			probe := Pool_Cleanup_Probe.{
				fixture = fixture,
				world = test.drain.world,
				source_bytes = xx "answer :: 42;",
				capture_at = ifx replaced
					then 0
					else it,
				direct = direct,
				suppress_callback = control == 1,
				hold_heap_gate = control == 2,
				allocate = true,
				mutate = true,
			};
			hook := Analysis_World_Cleanup_Probe.{
				cleanup = *probe,
				registration = .{
					direct = direct,
					track_source = true,
					job_at = ifx retry
						then ifx retry_world
							then 20
							else 23
						else ifx scenario == .COUNTER || combined && scenario == .UNUSED
							then allocations
							else 1,
					fail_at = ifx scenario == .PARTIAL
						then allocations
						else 0,
					job = .{
						drain = test.drain,
						action = ifx scenario == .UNUSED
							then .FILL_OPERATION_CAPACITY
							else ifx retry_world
								then .FILL_SOURCE_WORLD_CAPACITY
								else ifx retry_task
									then .FILL_SOURCE_TASK_CAPACITY
									else ifx retry_ready
										then .FILL_SOURCE_READY_CAPACITY
							else ifx scenario == .COUNTER
								then .EXHAUST_WORLD_COUNTER
								else .REJECT_ACTIVE_RELEASE,
					},
				},
			};
			if probe.hold_heap_gate {
				init(*probe.heap_entered);
			}

			output_probe: Output_Probe;
			allocator := open_output_probe(*output_probe);
			references: s64;
			world_next: u64;
			before: Service.Resource_Ledger;
			identities: Service.Session_Identities;
			operations: s64;
			worlds: s64;
			tasks: s64;
			ready: s64;
			optional_ready: s64;
			Service.with_lock(
				*session.gate,
				#code {
					world_next = session.identities.world_counter.next;
					before = session.ledger;
					identities = session.identities;
					operations = session.operations.count;
					worlds = session.worlds.count;
					tasks = session.tasks.count;
					ready = session.ready.count;
					optional_ready = session.optional_ready.count;
					probe.source = Service.find_document(session.provider, documents[0]).overlay.source;
					references = probe.source.references;
					if replaced {
						memory := ifx task
							then (ifx scenario == .REPLACED_READY then session.ready.data else session.tasks.data).(*void)
							else session.worlds.data.(*void);
						probe.memory = memory.(*u8) - size_of(Service.Owned_Allocation);
					}

					if combined {
						assert(!Service.registration_backing_ready(session));
						session.operations.allocated = session.operations.count;
						session.worlds.allocated = session.worlds.count;
						session.tasks.allocated = session.tasks.count;
						session.ready.allocated = session.ready.count;
						push_allocator(Service.owner_allocator(session));
						if retry_world {
							array_reserve(*session.worlds, session.worlds.count + 1);
						} else if retry_task {
							array_reserve(*session.tasks, session.tasks.count + 1);
						} else if retry_ready {
							array_reserve(*session.ready, session.ready.count + 1);
						}

						session.faults.source_update_allocation_hook = analysis_world_cleanup_allocate;
						session.faults.source_update_allocation_data = *hook;
						session.faults.registration_allocation_hook = analysis_world_cleanup_allocate;
						session.faults.registration_allocation_data = *hook;
						session.faults.source_operation_allocation_hook = analysis_world_cleanup_allocate;
						session.faults.source_operation_allocation_data = *hook;
						session.faults.source_candidate_capture_allocation_hook = analysis_world_cleanup_allocate;
						session.faults.source_candidate_capture_allocation_data = *hook;
						session.faults.source_candidate_world_allocation_hook = analysis_world_cleanup_allocate;
						session.faults.source_candidate_world_allocation_data = *hook;
						session.faults.source_candidate_task_allocation_hook = analysis_world_cleanup_allocate;
						session.faults.source_candidate_task_allocation_data = *hook;
					} else if task {
						session.tasks.allocated = session.tasks.count;
						session.ready.allocated = session.ready.count;
						session.faults.source_candidate_task_allocation_hook = analysis_world_cleanup_allocate;
						session.faults.source_candidate_task_allocation_data = *hook;
					} else {
						session.worlds.allocated = session.worlds.count;
						session.faults.source_candidate_world_allocation_hook = analysis_world_cleanup_allocate;
						session.faults.source_candidate_world_allocation_data = *hook;
					}
				}
			);
			if replaced {
				Service.with_lock(
					*allocation_ledger.gate,
					#code {
						assert(!allocation_ledger.pool_cleanup);
						allocation_ledger.pool_cleanup = *probe;
					}
				);
			}

			ok, accepted, error := Service.request_analysis(fixture.host.service, fixture.host.session, request,, allocator);
			assert(ok == (scenario == .UNUSED || replaced || retry));
			expected_allocations := allocations + (ifx combined && scenario == .UNUSED then 2 else 0);
			assert(
				output_probe.allocations == 1 && hook.registration.allocations == expected_allocations,
				tprint(
					"Cleanup scenario %, target %: expected % preparation allocations, observed % (receipt %).",
					scenario,
					probe.capture_at,
					expected_allocations,
					hook.registration.allocations,
					output_probe.allocations
				)
			);
			assert(probe.allocations == expected_allocations - xx (scenario == .PARTIAL));
			assert(hook.registration.gate_progress && hook.registration.job.ok);
			assert(probe.memory && !probe.allocation_pending && probe.frees == 1);
			if control == 1 {
				assert(!probe.callbacks && !probe.gate_progress && !probe.allocated && !probe.mutated);
			} else {
				assert(probe.callbacks == 1 && probe.gate_progress && probe.readable && probe.source_readable);
				assert(probe.allocated && probe.mutated && !probe.active_admissions && probe.heap_blocked == probe.hold_heap_gate);
				early := combined && (probe.capture_at == 15 || probe.capture_at == 17 || probe.capture_at == 18);
				if combined {
					retained := probe.capture_at >= 14;
					competitor := scenario == .UNUSED && !early;
					assert(probe.source_references == references + xx retained + xx competitor);
				} else {
					assert(probe.source_references == references + 1 + xx ok);
				}

				callback_ledger := ifx early then before else hook.registration.waiter_ledger;
				assert(probe.ledger.live[Service.Limit_Name.LIVE_HANDLES] == callback_ledger.live[Service.Limit_Name.LIVE_HANDLES] + xx (ok && !early && !retry));
				assert(probe.ledger.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] == 0);
			}

			Service.with_lock(
				*session.gate,
				#code {
					if combined {
						session.faults.source_update_allocation_hook = null;
						session.faults.source_update_allocation_data = null;
						session.faults.registration_allocation_hook = null;
						session.faults.registration_allocation_data = null;
						session.faults.source_operation_allocation_hook = null;
						session.faults.source_operation_allocation_data = null;
						session.faults.source_candidate_capture_allocation_hook = null;
						session.faults.source_candidate_capture_allocation_data = null;
					}

					session.faults.source_candidate_world_allocation_hook = null;
					session.faults.source_candidate_world_allocation_data = null;
					session.faults.source_candidate_task_allocation_hook = null;
					session.faults.source_candidate_task_allocation_data = null;
					assert(probe.source.references == references + xx ok);
					if scenario == .COUNTER {
						session.identities.world_counter.next = world_next;
					}

					if combined && !ok {
						assert(!session.active_admissions);
						assert(Service.bytes_equal(session.provider.accepted_frontier, request.expected_frontier));
						assert(session.identities.operation_counter.next == identities.operation_counter.next);
						assert(session.identities.world_counter.next == identities.world_counter.next);
						assert(session.operations.count == operations && session.worlds.count == worlds);
						assert(session.tasks.count == tasks && session.ready.count == ready && session.optional_ready.count == optional_ready);
						for before.live {
							assert(session.ledger.live[it_index] == it && session.ledger.reserved[it_index] == before.reserved[it_index]);
						}
					}
				}
			);
			Service.with_lock(
				*allocation_ledger.gate,
				#code {
					assert(allocation_ledger.pool_cleanup != *probe);
				}
			);
			if ok {
				observation = await(fixture, accepted.ticket);
				assert(observation.update.kind == .PUBLISHED);
				Service.free_observation(*observation);
				release(fixture, accepted.ticket);
			} else {
				assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
				assert(!accepted.ticket.owner_token && !accepted.frontier.count);
			}

			for hook.registration.job.competing_tickets {
				observation = await(fixture, it);
				assert(observation.update.kind == .PUBLISHED);
				Service.free_observation(*observation);
				release(fixture, it);
			}

			array_free(hook.registration.job.competing_tickets);
			assert(Service.read_world(fixture.host.service, test.drain.world));
			free(accepted.frontier.data,, allocator);
			free(error.path.data,, allocator);
			free(error.document.data,, allocator);
			close_output_probe(*output_probe);
			if probe.hold_heap_gate {
				destroy(*probe.heap_entered);
			}

			Service.free_description(*description);
			finish_retain(test);
		}
	}

	print(
		"X5 analysis candidate world/task actual frees/reentry (direct = %, control = %, task = %, combined = %) \e[92mPASS\e[0m\n",
		direct,
		control,
		task,
		combined
	);
}

test_analysis_candidate_cleanup :: (direct := false, control: s64 = 0) {
	assert(control >= 0 && control <= 2 && !(direct && control == 2));
	for 1..10 {
		test := prepared_retain(.WORLD, .REUSE);
		fixture := test.drain.fixture;
		session := fixture.session;
		_, description := Service.describe_session(fixture.host.service, fixture.host.session);
		documents := ([]u8).[Service.harness_document(fixture.host, "a.jai")];
		request := Service.Analysis_Request.{
			version = Service.INTERFACE_VERSION,
			expected_frontier = description.accepted_frontier,
			documents = documents,
		};
		probe := Pool_Cleanup_Probe.{
			fixture = fixture,
			world = test.drain.world,
			source_bytes = xx "answer :: 42;",
			capture_at = it,
			direct = direct,
			suppress_callback = control == 1,
			hold_heap_gate = control == 2,
			allocate = true,
			mutate = true,
		};
		if probe.hold_heap_gate {
			init(*probe.heap_entered);
		}

		output_probe: Output_Probe;
		allocator := open_output_probe(*output_probe);
		before: Service.Resource_Ledger;
		references: s64;
		Service.with_lock(
			*session.gate,
			#code {
				before = session.ledger;
				probe.source = Service.find_document(session.provider, documents[0]).overlay.source;
				references = probe.source.references;
				session.faults.source_candidate_capture_allocation_hook = storage_cleanup_allocation_probe;
				session.faults.source_candidate_capture_allocation_data = *probe;
			}
		);

		ok, accepted, error := Service.request_analysis(fixture.host.service, fixture.host.session, request,, allocator);
		assert(ok && output_probe.allocations == 1 && probe.allocations == 10);
		assert(probe.memory && !probe.allocation_pending && probe.frees == 1);
		if control == 1 {
			assert(!probe.callbacks && !probe.gate_progress && !probe.allocated && !probe.mutated);
		} else {
			assert(probe.callbacks == 1 && probe.gate_progress && probe.readable && probe.source_readable);
			assert(probe.allocated && probe.mutated && !probe.active_admissions && probe.heap_blocked == probe.hold_heap_gate);
			assert(probe.source_references == references + xx (probe.capture_at > 4));
			early := probe.capture_at == 6 || probe.capture_at == 8 || probe.capture_at == 9;
			charge := (!early).(s64);
			assert(probe.ledger.live[Service.Limit_Name.LIVE_HANDLES] == before.live[Service.Limit_Name.LIVE_HANDLES] + charge);
			assert(probe.ledger.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS] == before.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS]);
		}

		Service.with_lock(
			*session.gate,
			#code {
				session.faults.source_candidate_capture_allocation_hook = null;
				session.faults.source_candidate_capture_allocation_data = null;
				assert(probe.source.references == references);
			}
		);
		Service.with_lock(
			*allocation_ledger.gate,
			#code {
				assert(allocation_ledger.pool_cleanup != *probe);
			}
		);
		observation := await(fixture, accepted.ticket);
		assert(observation.update.kind == .PUBLISHED);
		Service.free_observation(*observation);
		release(fixture, accepted.ticket);
		assert(Service.read_world(fixture.host.service, test.drain.world));
		free(accepted.frontier.data,, allocator);
		free(error.path.data,, allocator);
		free(error.document.data,, allocator);
		close_output_probe(*output_probe);
		if probe.hold_heap_gate {
			destroy(*probe.heap_entered);
		}

		Service.free_description(*description);
		finish_retain(test);
	}

	print("X5 analysis candidate capture actual frees/reentry (direct = %, control = %) \e[92mPASS\e[0m\n", direct, control);
}

test_analysis_ticket_backing_failures :: (
	direct := false,
	update := false,
	list := false,
	paired := false,
	capture := false,
	world := false,
	retry := false,
	task := false,
	ready_retry := false,
	combined := false,
	receipt := false,
	fresh := false
) {
	assert(!(update && list) && !(capture && (update || list)) && (!paired || update || capture || world || task || combined));
	assert(!combined || !update && !list && !capture && !world && !task && !retry);
	assert(!receipt || combined);
	assert(!fresh || combined && !paired);
	new_world := paired || fresh;
	assert(!world || paired && !update && !list && !capture);
	assert(!task || paired && !world && !update && !list && !capture);
	assert(!retry || world || task);
	assert(!ready_retry || task && retry);
	for Retain_Backing_Case.[.ARRAYS, .OBJECT, .REUSE] {
		scenario := it;
		if update && scenario != .ARRAYS || (list || capture || world || task || combined) && scenario != .REUSE {
			continue;
		}


		allocations := ifx combined
			then ifx paired
				then 30
				else ifx fresh
					then 27
					else 19
			else ifx task
				then ifx retry
					then 7
					else 5
				else ifx world
					then ifx retry
						then 5
						else 3
					else ifx capture
						then 10 + paired.(s64) * 2
						else ifx update
							then 5 + xx paired
							else ifx list
								then 1
								else ifx scenario == .ARRAYS
							then 3
							else ifx scenario == .OBJECT
								then 1
								else 0;
		for 1..allocations + 1 {
			fail_at := it;
			if receipt && fail_at != allocations + 1 {
				continue;
			}


			test := prepared_retain(.WORLD, scenario);
			fixture := test.drain.fixture;
			session := fixture.session;
			if new_world {
				batch := Service.begin_batch(fixture.host);
				assert(Service.set_overlay(*batch, "b.jai", "second :: 2;"));
				seeded, seed := Service.submit_batch(*batch);
				assert(seeded);
				observation := await(fixture, seed.ticket);
				assert(observation.update.kind == .PUBLISHED);
				Service.free_observation(*observation);
				release(fixture, seed.ticket);
				free(seed.frontier.data);
			}

			if combined {
				while true {
					room: bool;
					Service.with_lock(
						*session.gate,
						#code {
							room = !!session.registry.free_slots.count || session.registry.slots.count < session.registry.slots.allocated;
						}
					);

					if !room {
						break;
					}


					retained, duplicate := Service.retain(fixture.host.service, test.source);
					assert(retained);
					array_add(*test.held, duplicate);
				}
			}

			_, description := Service.describe_session(fixture.host.service, fixture.host.session);
			documents := ([]u8).[Service.harness_document(fixture.host, "a.jai")];
			paired_documents: [2][]u8;
			request := Service.Analysis_Request.{
				version = Service.INTERFACE_VERSION,
				expected_frontier = description.accepted_frontier,
				documents = documents,
			};
			if paired {
				paired_documents = .[Service.harness_document(fixture.host, "b.jai"), documents[0]];
				request.documents = paired_documents;
			}

			probe := Registration_Probe.{
				fail_at = fail_at,
				direct = direct,
				track_source = true,
				source_document = documents[0],
				ready_capacity_control = ready_retry,
				job = .{drain = test.drain, action = .REJECT_ACTIVE_RELEASE},
			};
			output_probe := Output_Probe.{fail_at = ifx receipt then 1};
			allocator := open_output_probe(*output_probe);
			before: Service.Resource_Ledger;
			identities: Service.Session_Identities;
			slots: []Service.Registration_Slot;
			registrations: s64;
			free_slots: s64;
			operations: s64;
			operation_storage: [..]*Service.Operation;
			world_storage: [..]*Service.World;
			task_storage: [..]*Service.Task;
			ready_storage: [..]*Service.Task;
			worlds: s64;
			frontier_next: u64;
			source: *Service.Source_Backing;
			source_references: s64;
			second_source: *Service.Source_Backing;
			second_references: s64;
			Service.with_lock(
				*session.gate,
				#code {
					before = session.ledger;
					identities = session.identities;
					slots = array_copy(session.registry.slots);
					registrations = session.registrations.count;
					free_slots = session.registry.free_slots.count;
					operations = session.operations.count;
					worlds = session.worlds.count;
					frontier_next = session.provider.frontier_counter.next;
					source = Service.find_document(session.provider, documents[0]).overlay.source;
					source_references = source.references;
					if combined {
						if new_world {
							second_source = Service.find_document(session.provider, Service.harness_document(fixture.host, "b.jai")).overlay.source;
							second_references = second_source.references;
						}

						assert(!Service.registration_backing_ready(session));
						assert(session.registrations.count == session.registry.slots.count);
						assert(session.registrations.allocated == session.registrations.count);
						session.operations.allocated = session.operations.count;
						session.worlds.allocated = session.worlds.count;
						session.tasks.allocated = session.tasks.count;
						session.ready.allocated = session.ready.count;
						session.faults.source_update_allocation_hook = registration_allocation_probe;
						session.faults.source_update_allocation_data = *probe;
						session.faults.registration_allocation_hook = registration_allocation_probe;
						session.faults.registration_allocation_data = *probe;
						session.faults.source_operation_allocation_hook = registration_allocation_probe;
						session.faults.source_operation_allocation_data = *probe;
						session.faults.source_candidate_capture_allocation_hook = registration_allocation_probe;
						session.faults.source_candidate_capture_allocation_data = *probe;
						session.faults.source_candidate_world_allocation_hook = registration_allocation_probe;
						session.faults.source_candidate_world_allocation_data = *probe;
						session.faults.source_candidate_task_allocation_hook = registration_allocation_probe;
						session.faults.source_candidate_task_allocation_data = *probe;
					} else if task {
						if !retry {
							session.tasks.allocated = session.tasks.count;
							session.ready.allocated = session.ready.count;
						}

						session.faults.source_candidate_task_allocation_hook = ifx retry
							then source_candidate_task_capacity_probe
							else registration_allocation_probe;
						session.faults.source_candidate_task_allocation_data = *probe;
					} else if world {
						assert(Service.source_operation_backing_ready(session));
						if !retry {
							session.worlds.allocated = session.worlds.count;
						}

						session.faults.source_candidate_world_allocation_hook = ifx retry
							then source_candidate_world_capacity_probe
							else registration_allocation_probe;
						session.faults.source_candidate_world_allocation_data = *probe;
					} else if capture {
						assert(Service.source_operation_backing_ready(session));
						session.faults.source_candidate_capture_allocation_hook = registration_allocation_probe;
						session.faults.source_candidate_capture_allocation_data = *probe;
					} else if update {
						session.faults.source_update_allocation_hook = registration_allocation_probe;
						session.faults.source_update_allocation_data = *probe;
					} else if list {
						session.operations.allocated = session.operations.count;
						session.faults.source_operation_allocation_hook = registration_allocation_probe;
						session.faults.source_operation_allocation_data = *probe;
					} else {
						session.faults.registration_allocation_hook = registration_allocation_probe;
						session.faults.registration_allocation_data = *probe;
					}

					operation_storage = session.operations;
					world_storage = session.worlds;
					task_storage = session.tasks;
					ready_storage = session.ready;
				}
			);

			hold_publication := new_world && !receipt && fail_at > allocations;
			if hold_publication {
				Service.arm_pause(session, .SELECTED);
			}

			ok, accepted, error := Service.request_analysis(fixture.host.service, fixture.host.session, request,, allocator);
			expected_allocations := ifx receipt then 5 + xx paired else min(fail_at, allocations);
			assert(ok == (!receipt && fail_at > allocations) && probe.allocations == expected_allocations);
			if hold_publication {
				assert(Service.await_pause(session, .SELECTED));
			}
			before_output := update && !ok || combined && fail_at <= 5 + xx paired;
			assert(output_probe.allocations == (ifx before_output then 0 else 1));
			if allocations {
				assert(probe.gate_progress && probe.job.ok && !probe.source_active_admissions);
				assert(probe.source_references == source_references + xx (world || task));
				for before.live {
					assert(probe.waiter_ledger.live[it_index] == it && probe.waiter_ledger.reserved[it_index] == before.reserved[it_index]);
				}
			}

			Service.with_lock(
				*session.gate,
				#code {
					session.faults.registration_allocation_hook = null;
					session.faults.registration_allocation_data = null;
					session.faults.source_update_allocation_hook = null;
					session.faults.source_update_allocation_data = null;
					session.faults.source_operation_allocation_hook = null;
					session.faults.source_operation_allocation_data = null;
					session.faults.source_candidate_capture_allocation_hook = null;
					session.faults.source_candidate_capture_allocation_data = null;
					session.faults.source_candidate_world_allocation_hook = null;
					session.faults.source_candidate_world_allocation_data = null;
					session.faults.source_candidate_task_allocation_hook = null;
					session.faults.source_candidate_task_allocation_data = null;
					assert(session.identities.operation_counter.next == identities.operation_counter.next + xx ok);
					assert(session.identities.world_counter.next == identities.world_counter.next + xx (ok && new_world));
					assert(session.provider.frontier_counter.next == frontier_next);
					assert(Service.bytes_equal(session.provider.accepted_frontier, request.expected_frontier));
					assert(session.worlds.count == worlds + xx (ok && new_world));
					assert(source.references == source_references + xx (ok && new_world));
					if second_source {
						assert(second_source.references == second_references + xx (ok && paired));
					}

					assert(!session.registry.slots[session.shutdown_registration.slot].live);
					if !ok {
						assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
						assert(!accepted.ticket.owner_token && !accepted.frontier.count);
						assert(session.operations.count == operations && session.registry.slots.count == slots.count);
						if !combined || receipt || fail_at <= 9 + xx paired {
							assert(session.operations.data == operation_storage.data && session.operations.allocated == operation_storage.allocated);
						} else {
							assert(session.operations.data != operation_storage.data && session.operations.allocated > operations);
						}

						assert(session.worlds.data == world_storage.data);
						assert(session.worlds.allocated == (ifx world && retry then worlds else world_storage.allocated));
						assert(session.tasks.data == task_storage.data && session.tasks.count == task_storage.count);
						assert(session.ready.data == ready_storage.data && session.ready.count == ready_storage.count);
						expected_tasks := ifx task && retry && !ready_retry then task_storage.count else task_storage.allocated;
						expected_ready := ifx ready_retry then ready_storage.count else ready_storage.allocated;
						assert(session.tasks.allocated == expected_tasks && session.ready.allocated == expected_ready);
						registration_prepared := combined && !receipt && fail_at > 8 + xx paired;
						assert(session.registrations.count == registrations + xx registration_prepared && session.registry.free_slots.count == free_slots);
						for slots {
							current := session.registry.slots[it_index];
							assert(current.live == it.live && current.generation == it.generation && current.kind == it.kind);
						}

						for before.live {
							assert(session.ledger.live[it_index] == it && session.ledger.reserved[it_index] == before.reserved[it_index]);
						}
					}
				}
			);

			if ok {
				assert(Service.bytes_equal(accepted.frontier, request.expected_frontier));
				Service.with_lock(
					*session.gate,
					#code {
						operation := session.registrations[accepted.ticket.slot].operation;
						token: [8]u8;
						for 0..7 {
							token[it] = xx ((identities.operation_counter.next >> (it * 8)) & 0xFF);
						}

						expected := Service.make_key("operation", session.identities.session.([]u8), token,, temp);
						assert(Service.bytes_equal(operation.identity.([]u8), expected));
						assert(operation.update_data.documents.count == request.documents.count && operation.update_data.frontier.data != accepted.frontier.data);
						assert(Service.bytes_equal(operation.update_data.documents[0], documents[0]) && operation.update_data.documents[0].data != documents[0].data);
						if world || task || combined && new_world {
							for 0..7 {
								token[it] = xx ((identities.world_counter.next >> (it * 8)) & 0xFF);
							}

							expected_world := Service.make_key("world", session.identities.session.([]u8), token,, temp);
							assert(Service.bytes_equal(operation.world.identity.([]u8), expected_world));
							if task || combined {
								found := false;
								for session.tasks {
									if it.world == operation.world && it.kind == .PARSE_INDEX {
										found = true;
										expected_task := Service.make_key(
											"execution-task",
											session.identities.session.([]u8),
											operation.world.identity.([]u8),
											xx "PARSE_INDEX",,
											temp
										);
										assert(Service.bytes_equal(it.key, expected_task));
										assert(it.operations.count == 1 && it.operations.allocated == 1 && it.operations[0] == operation);
									}
								}

								assert(found);
							}
						}

						if paired {
							assert(Service.compare_canonical(operation.update_data.documents[0], operation.update_data.documents[1]) < 0);
							assert(Service.bytes_equal(operation.update_data.documents[1], paired_documents[0]));
							assert(operation.update_data.documents[1].data != paired_documents[0].data);
						}
					}
				);

				if hold_publication {
					Service.resume_pause(session, .SELECTED);
				}

				observation := await(fixture, accepted.ticket);
				assert(observation.update.kind == .PUBLISHED);
				Service.free_observation(*observation);
				release(fixture, accepted.ticket);
			}

			assert(Service.read_world(fixture.host.service, test.drain.world));
			free(accepted.frontier.data,, allocator);
			free(error.path.data,, allocator);
			free(error.document.data,, allocator);
			free(slots.data);
			free_records(probe.job.records);
			close_output_probe(*output_probe);
			Service.free_description(*description);
			finish_retain(test);
		}
	}

	print(
		#run join(
			"X5 analysis ticket backing rejection (direct %, update %, list %, paired %, capture %, world %,",
			" retry %, task %, ready %, combined %, receipt %, fresh %) \e[92mPASS\e[0m\n"
		),
		direct,
		update,
		list,
		paired,
		capture,
		world,
		retry,
		task,
		ready_retry,
		combined,
		receipt,
		fresh
	);
}

test_analysis_ticket_backing_interleavings :: (
	direct := false,
	update := false,
	list := false,
	capture := false,
	world := false,
	task := false,
	combined := false
) {
	assert(!(update && list) && !(capture && (update || list)));
	assert(!world || !update && !list && !capture);
	assert(!task || !update && !list && !capture && !world);
	assert(!combined || !update && !list && !capture && !world && !task);
	allocations := ifx combined
		then 27
		else ifx task
			then 5
			else ifx world
				then 3
				else ifx capture
					then 10
					else ifx update
						then 5
						else ifx list
							then 1
							else 3;
	for Output_Action.[
		.OTHER_DRAIN,
		.REJECT_ACTIVE_RELEASE,
		.REQUEST_SHUTDOWN,
		.REPLACE_SOURCE,
		.FILL_REGISTRATION_CAPACITY,
		.TAKE_RETAIN_CAPACITY,
		.TAKE_OPERATION_CAPACITY,
		.STOP_AND_RELEASE_SESSION,
		.RETIRE_AND_REUSE_SESSION,
		.FILL_OPERATION_CAPACITY,
		.EXHAUST_OPERATION_COUNTER,
		.EXHAUST_WORLD_COUNTER,
		.FILL_SOURCE_WORLD_CAPACITY,
		.FILL_SOURCE_TASK_CAPACITY,
		.FILL_SOURCE_READY_CAPACITY
	] {
		action := it;
		capacity_retry := action == .FILL_SOURCE_WORLD_CAPACITY || action == .FILL_SOURCE_TASK_CAPACITY || action == .FILL_SOURCE_READY_CAPACITY;
		if !combined && (action == .RETIRE_AND_REUSE_SESSION || action == .TAKE_OPERATION_CAPACITY || capacity_retry) {
			continue;
		}


		if action == .EXHAUST_WORLD_COUNTER && !world && !task && !combined {
			continue;
		}


		if !update && !list && !capture && !world && !task && !combined && (action == .FILL_OPERATION_CAPACITY || action == .EXHAUST_OPERATION_COUNTER) {
			continue;
		}


		for 1..allocations {
			job_at := it;
			if combined && action == .FILL_OPERATION_CAPACITY && job_at != allocations {
				continue;
			}


			if capacity_retry && job_at != (ifx action == .FILL_SOURCE_WORLD_CAPACITY then 20 else 23) {
				continue;
			}


			for 0..(ifx capacity_retry then 2 else 1) {
				fail_allocation := !!it;
				fail_at := ifx it == 2
					then ifx action == .FILL_SOURCE_WORLD_CAPACITY
						then 22
						else 27
					else ifx fail_allocation
						then job_at;
				test := prepared_retain(.WORLD, .ARRAYS);
				fixture := test.drain.fixture;
				session := fixture.session;
				if world || task || combined {
					batch := Service.begin_batch(fixture.host);
					assert(Service.set_overlay(*batch, "b.jai", "second :: 2;"));
					seeded, seed := Service.submit_batch(*batch);
					assert(seeded);
					observation := await(fixture, seed.ticket);
					assert(observation.update.kind == .PUBLISHED);
					Service.free_observation(*observation);
					release(fixture, seed.ticket);
					free(seed.frontier.data);
				}

				if combined {
					while true {
						room: bool;
						Service.with_lock(
							*session.gate,
							#code {
								room = !!session.registry.free_slots.count || session.registry.slots.count < session.registry.slots.allocated;
							}
						);

						if !room {
							break;
						}


						retained, duplicate := Service.retain(fixture.host.service, test.source);
						assert(retained);
						array_add(*test.held, duplicate);
					}
				}

				_, description := Service.describe_session(fixture.host.service, fixture.host.session);
				documents := ([]u8).[Service.harness_document(fixture.host, "a.jai")];
				request := Service.Analysis_Request.{
					version = Service.INTERFACE_VERSION,
					expected_frontier = description.accepted_frontier,
					documents = documents,
				};
				probe := Registration_Probe.{
					fail_at = fail_at,
					job_at = job_at,
					direct = direct,
					track_source = true,
					job = .{drain = test.drain, action = action, await_shutdown = true},
				};
				output_probe: Output_Probe;
				allocator := open_output_probe(*output_probe);
				source: *Service.Source_Backing;
				source_references: s64;
				frontier_next: u64;
				operation_next: u64;
				world_next: u64;
				Service.with_lock(
					*session.gate,
					#code {
						source = Service.find_document(session.provider, documents[0]).overlay.source;
						source_references = source.references;
						frontier_next = session.provider.frontier_counter.next;
						operation_next = session.identities.operation_counter.next;
						world_next = session.identities.world_counter.next;
						if combined {
							probe.track_source_backing = source;
							assert(!Service.registration_backing_ready(session));
							assert(session.registrations.allocated == session.registry.slots.count);
							session.operations.allocated = session.operations.count;
							push_allocator(Service.owner_allocator(session));
							if action == .FILL_SOURCE_WORLD_CAPACITY {
								array_reserve(*session.worlds, session.worlds.count + 1);
							} else {
								session.worlds.allocated = session.worlds.count;
							}

							if action == .FILL_SOURCE_TASK_CAPACITY {
								array_reserve(*session.tasks, session.tasks.count + 1);
							} else {
								session.tasks.allocated = session.tasks.count;
							}

							if action == .FILL_SOURCE_READY_CAPACITY {
								array_reserve(*session.ready, session.ready.count + 1);
							} else {
								session.ready.allocated = session.ready.count;
							}

							session.faults.source_update_allocation_hook = registration_allocation_probe;
							session.faults.source_update_allocation_data = *probe;
							session.faults.registration_allocation_hook = registration_allocation_probe;
							session.faults.registration_allocation_data = *probe;
							session.faults.source_operation_allocation_hook = registration_allocation_probe;
							session.faults.source_operation_allocation_data = *probe;
							session.faults.source_candidate_capture_allocation_hook = registration_allocation_probe;
							session.faults.source_candidate_capture_allocation_data = *probe;
							session.faults.source_candidate_world_allocation_hook = registration_allocation_probe;
							session.faults.source_candidate_world_allocation_data = *probe;
							session.faults.source_candidate_task_allocation_hook = registration_allocation_probe;
							session.faults.source_candidate_task_allocation_data = *probe;
						} else if task {
							probe.track_source_backing = source;
							session.tasks.allocated = session.tasks.count;
							session.ready.allocated = session.ready.count;
							session.faults.source_candidate_task_allocation_hook = registration_allocation_probe;
							session.faults.source_candidate_task_allocation_data = *probe;
						} else if world {
							probe.track_source_backing = source;
							session.worlds.allocated = session.worlds.count;
							session.faults.source_candidate_world_allocation_hook = registration_allocation_probe;
							session.faults.source_candidate_world_allocation_data = *probe;
						} else if capture {
							probe.track_source_backing = source;
							session.faults.source_candidate_capture_allocation_hook = registration_allocation_probe;
							session.faults.source_candidate_capture_allocation_data = *probe;
						} else if update {
							session.faults.source_update_allocation_hook = registration_allocation_probe;
							session.faults.source_update_allocation_data = *probe;
						} else if list {
							session.operations.allocated = session.operations.count;
							session.faults.source_operation_allocation_hook = registration_allocation_probe;
							session.faults.source_operation_allocation_data = *probe;
						} else {
							session.faults.registration_allocation_hook = registration_allocation_probe;
							session.faults.registration_allocation_data = *probe;
						}
					}
				);

				ok, accepted, error := Service.request_analysis(fixture.host.service, fixture.host.session, request,, allocator);
				assert(probe.gate_progress && probe.job.ok && !probe.source_active_admissions);
				retired := action == .STOP_AND_RELEASE_SESSION || action == .RETIRE_AND_REUSE_SESSION;
				reject_before_output := update && (fail_allocation || retired || action == .REQUEST_SHUTDOWN || action == .REPLACE_SOURCE);
				reject_before_output ||= combined && job_at <= 5 && (fail_allocation || retired || action == .REQUEST_SHUTDOWN || action == .REPLACE_SOURCE);
				assert(output_probe.allocations == (ifx reject_before_output then 0 else 1));
				if combined {
					callback_references := source_references - xx (retired || action == .REPLACE_SOURCE);
					callback_references += (job_at > 13).(s64) + xx (action == .FILL_OPERATION_CAPACITY);
					assert(probe.source_references == callback_references);
				} else if capture || world || task {
					callback_references := source_references - xx (retired || action == .REPLACE_SOURCE) + xx (world || task || job_at > 4);
					callback_references += xx ((world || task) && action == .FILL_OPERATION_CAPACITY);
					assert(probe.source_references == callback_references);
				}

				if retired {
					assert(!ok && error.code == .INVALID_HANDLE && error.handle_kind == .SESSION);
				} else if action == .REQUEST_SHUTDOWN {
					assert(!ok && error.code == .SERVICE_CLOSED);
				} else if action == .REPLACE_SOURCE {
					assert(!ok && error.code == .BASE_MISMATCH && error.scope == .FRONTIER);
				} else if fail_allocation || action == .EXHAUST_OPERATION_COUNTER || action == .EXHAUST_WORLD_COUNTER {
					assert(!ok && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
				} else if action == .TAKE_RETAIN_CAPACITY || action == .TAKE_OPERATION_CAPACITY {
					limit := ifx action == .TAKE_RETAIN_CAPACITY then Service.Limit_Name.LIVE_HANDLES else .IN_FLIGHT_OPERATIONS;
					assert(!ok && error.code == .ADMISSION_DENIED && error.admission.kind == .LIMIT && error.admission.limit == limit);
				} else {
					assert(ok && Service.bytes_equal(accepted.frontier, request.expected_frontier));
				}

				expected_allocations := ifx fail_allocation
					then fail_at
					else ifx capture && job_at <= 4 && (
						retired || action == .REQUEST_SHUTDOWN || action == .REPLACE_SOURCE
						|| action == .TAKE_RETAIN_CAPACITY || action == .EXHAUST_OPERATION_COUNTER
					)
						then 4
					else ifx !update && !list && !capture && !world && !task && action == .FILL_REGISTRATION_CAPACITY || list && action == .FILL_OPERATION_CAPACITY
						then allocations * 2
						else allocations;
				if combined && !fail_allocation {
					stage_end := ifx job_at <= 5
						then 5
						else ifx job_at <= 8
							then 8
							else ifx job_at <= 9
								then 9
								else ifx job_at <= 13
									then 13
									else ifx job_at <= 19
										then 19
										else ifx job_at <= 22
											then 22
											else 27;
					if (
						retired || action == .REQUEST_SHUTDOWN || action == .REPLACE_SOURCE
						|| action == .TAKE_RETAIN_CAPACITY || action == .TAKE_OPERATION_CAPACITY || action == .EXHAUST_OPERATION_COUNTER
					) {
						expected_allocations = stage_end;
					} else if action == .EXHAUST_WORLD_COUNTER {
						expected_allocations = max(19, stage_end);
					} else if action == .FILL_REGISTRATION_CAPACITY {
						expected_allocations = allocations + 3 * (job_at > 5).(s64);
					} else if action == .FILL_OPERATION_CAPACITY {
						expected_allocations = allocations + 2;
					} else if capacity_retry {
						expected_allocations = allocations + (ifx action == .FILL_SOURCE_WORLD_CAPACITY then 2 else 4);
					}
				}

				assert(probe.allocations == expected_allocations);
				if (world || task || combined) && ok {
					observation := await(fixture, accepted.ticket);
					assert(observation.update.kind == .PUBLISHED);
					Service.free_observation(*observation);
				}

				Service.with_lock(
					*session.gate,
					#code {
						session.faults.registration_allocation_hook = null;
						session.faults.registration_allocation_data = null;
						session.faults.source_update_allocation_hook = null;
						session.faults.source_update_allocation_data = null;
						session.faults.source_operation_allocation_hook = null;
						session.faults.source_operation_allocation_data = null;
						session.faults.source_candidate_capture_allocation_hook = null;
						session.faults.source_candidate_capture_allocation_data = null;
						session.faults.source_candidate_world_allocation_hook = null;
						session.faults.source_candidate_world_allocation_data = null;
						session.faults.source_candidate_task_allocation_hook = null;
						session.faults.source_candidate_task_allocation_data = null;
						assert(session.identities.operation_counter.next == probe.callback_identities.operation_counter.next + xx ok);
						created := (world || task || combined) && ok && action != .FILL_OPERATION_CAPACITY;
						assert(session.identities.world_counter.next == probe.callback_identities.world_counter.next + xx created);
						expected_references := source_references - xx (retired || action == .REPLACE_SOURCE);
						expected_references += xx ((world || task || combined) && (ok || action == .FILL_OPERATION_CAPACITY));
						assert(source.references == expected_references);
						assert(Service.bytes_equal(source.bytes, xx "answer :: 42;"));
						if combined && !ok {
							assert(session.operations.count == probe.callback_operations && session.worlds.count == probe.callback_worlds);
							assert(session.tasks.count == probe.callback_tasks && session.ready.count == probe.callback_ready);
							assert(session.optional_ready.count == probe.callback_optional_ready);
						}

						for probe.waiter_ledger.live {
							charge := ifx it_index == Service.Limit_Name.LIVE_HANDLES.(s64)
								then ok.(s64)
								else 0;
							assert(
								session.ledger.live[it_index] == it + charge,
								"Analysis registration callback %, ordinal %, fail %, resource %: live %, expected %.",
								action,
								job_at,
								fail_allocation,
								it_index,
								session.ledger.live[it_index],
								it + charge
							);
							assert(session.ledger.reserved[it_index] == probe.waiter_ledger.reserved[it_index]);
						}

						if !retired {
							assert(session.provider.frontier_counter.next == frontier_next + xx (action == .REPLACE_SOURCE));
						}

						if action == .EXHAUST_OPERATION_COUNTER {
							session.identities.operation_counter.next = operation_next;
						}

						if action == .EXHAUST_WORLD_COUNTER {
							session.identities.world_counter.next = world_next;
						}
					}
				);

				if ok {
					observation := await(fixture, accepted.ticket);
					assert(observation.update.kind == .PUBLISHED);
					Service.free_observation(*observation);
					release(fixture, accepted.ticket);
				} else {
					assert(!accepted.ticket.owner_token && !accepted.frontier.count);
				}

				assert(Service.read_world(fixture.host.service, test.drain.world));
				if action == .RETIRE_AND_REUSE_SESSION {
					assert(Service.read_world(fixture.host.service, probe.job.replacement_world));
					release(fixture, probe.job.replacement_world);
				}

				for probe.job.competing_worlds {
					assert(Service.read_world(fixture.host.service, it));
					release(fixture, it);
				}

				array_free(probe.job.competing_worlds);
				for probe.job.competing_tickets {
					observation := await(fixture, it);
					assert(observation.update.kind == .PUBLISHED);
					Service.free_observation(*observation);
					release(fixture, it);
				}

				array_free(probe.job.competing_tickets);
				free(accepted.frontier.data,, allocator);
				free(error.path.data,, allocator);
				free(error.document.data,, allocator);
				free_records(probe.job.records);
				close_output_probe(*output_probe);
				Service.free_description(*description);
				if retired {
					for test.held {
						release(fixture, it);
					}

					array_free(test.held);
					release(fixture, test.source);
					finish_drain(test.drain, session_released = true);
				} else {
					finish_retain(test);
				}
			}
		}
	}

	print(
		"X5 analysis ticket callback winners (direct %, update %, list %, capture %, world %, task %, combined %) \e[92mPASS\e[0m\n",
		direct,
		update,
		list,
		capture,
		world,
		task,
		combined
	);
}

test_analysis_ticket_backing_limits :: (counter := false, exhausted := false, world := false, join := false) {
	assert(!exhausted || counter);
	assert(!world || counter);
	assert(!join || world);
	for Service.Limit_Name.[.LIVE_HANDLES, .IN_FLIGHT_OPERATIONS, .CONCURRENT_ACQUISITIONS] {
		name := it;
		if counter && name != .LIVE_HANDLES {
			continue;
		}


		test := prepared_retain(.WORLD, .ARRAYS);
		fixture := test.drain.fixture;
		session := fixture.session;
		if world && !join {
			batch := Service.begin_batch(fixture.host);
			assert(Service.set_overlay(*batch, "b.jai", "second :: 2;"));
			seeded, seed := Service.submit_batch(*batch);
			assert(seeded);
			observation := await(fixture, seed.ticket);
			assert(observation.update.kind == .PUBLISHED);
			Service.free_observation(*observation);
			release(fixture, seed.ticket);
			free(seed.frontier.data);
		}

		_, description := Service.describe_session(fixture.host.service, fixture.host.session);
		documents := ([]u8).[Service.harness_document(fixture.host, "a.jai")];
		request := Service.Analysis_Request.{
			version = Service.INTERFACE_VERSION,
			expected_frontier = description.accepted_frontier,
			documents = documents,
		};
		probe: Registration_Probe;
		output_probe: Output_Probe;
		allocator := open_output_probe(*output_probe);
		before: Service.Resource_Ledger;
		identities: Service.Session_Identities;
		operation_next: u64;
		world_next: u64;
		Service.with_lock(
			*session.gate,
			#code {
				before = session.ledger;
				operation_next = session.identities.operation_counter.next;
				world_next = session.identities.world_counter.next;
				if world {
					session.identities.world_counter.next = Service.U64_MAX - xx !exhausted;
				} else if counter {
					session.identities.operation_counter.next = Service.U64_MAX - xx !exhausted;
				} else {
					session.ledger.limits.values[name] = before.live[name] + before.reserved[name];
				}

				identities = session.identities;
				session.faults.registration_allocation_hook = registration_allocation_probe;
				session.faults.registration_allocation_data = *probe;
			}
		);

		ok, accepted, error := Service.request_analysis(fixture.host.service, fixture.host.session, request,, allocator);
		assert(ok == (ifx counter then !exhausted || join else name == .CONCURRENT_ACQUISITIONS));
		expected_allocations := ifx ok && (!world || join)
			then 3
			else 0;
		assert(output_probe.allocations == 1 && probe.allocations == expected_allocations);
		if world && ok {
			observation := await(fixture, accepted.ticket);
			assert(observation.update.kind == .PUBLISHED);
			Service.free_observation(*observation);
		}

		if !ok {
			assert(error.code == .ADMISSION_DENIED);
			if counter {
				assert(error.admission.kind == .RESOURCE_EXHAUSTED);
			} else {
				assert(error.admission.kind == .LIMIT && error.admission.limit == name);
			}

			assert(!accepted.ticket.owner_token && !accepted.frontier.count);
		}

		Service.with_lock(
			*session.gate,
			#code {
				session.ledger.limits = before.limits;
				session.faults.registration_allocation_hook = null;
				session.faults.registration_allocation_data = null;
				assert(session.identities.operation_counter.next == identities.operation_counter.next + xx ok);
				assert(session.identities.world_counter.next == identities.world_counter.next + xx (world && ok && !join));
				if counter {
					if ok {
						operation := session.registrations[accepted.ticket.slot].operation;
						token: [8]u8;
						for 0..7 {
							token[it] = xx ((identities.operation_counter.next >> (it * 8)) & 0xFF);
						}

						expected := Service.make_key("operation", session.identities.session.([]u8), token,, temp);
						assert(Service.bytes_equal(operation.identity.([]u8), expected));
						if world && !join {
							for 0..7 {
								token[it] = xx ((identities.world_counter.next >> (it * 8)) & 0xFF);
							}

							expected_world := Service.make_key("world", session.identities.session.([]u8), token,, temp);
							assert(Service.bytes_equal(operation.world.identity.([]u8), expected_world));
						}
					}

					if world {
						session.identities.world_counter.next = world_next;
					} else {
						session.identities.operation_counter.next = operation_next;
					}
				}

				for before.live {
					charge := ifx it_index == Service.Limit_Name.LIVE_HANDLES.(s64)
						then ok.(s64)
						else 0;
					assert(session.ledger.live[it_index] == it + charge && session.ledger.reserved[it_index] == before.reserved[it_index]);
				}
			}
		);

		if ok {
			observation := await(fixture, accepted.ticket);
			assert(observation.update.kind == .PUBLISHED);
			Service.free_observation(*observation);
			release(fixture, accepted.ticket);
		}

		assert(Service.read_world(fixture.host.service, test.drain.world));
		free(accepted.frontier.data,, allocator);
		free(error.path.data,, allocator);
		free(error.document.data,, allocator);
		close_output_probe(*output_probe);
		Service.free_description(*description);
		finish_retain(test);
	}

	print(
		"X5 analysis ticket quota/counter and independent acquisition quota (counter %, exhausted %, world %, join %) \e[92mPASS\e[0m\n",
		counter,
		exhausted,
		world,
		join
	);
}

test_analysis_receipt_failures :: () {
	for bool.[false, true] {
		negative_control := it;
		fixture := open("X5-analysis-receipt-failure");
		seed := submit(fixture, "answer :: 42;");
		world := world_of(fixture, seed);
		_, description := Service.describe_session(fixture.host.service, fixture.host.session);
		documents := ([]u8).[Service.harness_document(fixture.host, "a.jai")];
		request := Service.Analysis_Request.{
			version = Service.INTERFACE_VERSION,
			expected_frontier = description.accepted_frontier,
			documents = documents,
		};

		before: Service.Resource_Ledger;
		before_operations: s64;
		before_slots: s64;
		Service.with_lock(
			*fixture.session.gate,
			#code {
				before = fixture.session.ledger;
				before_operations = fixture.session.operations.count;
				before_slots = fixture.session.registry.slots.count;
				fixture.session.faults.allow_failed_analysis_output = negative_control;
			}
		);

		probe: Output_Probe;
		allocator := open_output_probe(*probe);
		fail_at: s64 = 1;
		while true {
			probe.fail_at = fail_at;
			probe.allocations = 0;
			ok, accepted, error := Service.request_analysis(
				fixture.host.service,
				fixture.host.session,
				request
				,, allocator
			);

			if !ok {
				assert(!negative_control && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
				assert(!accepted.ticket.owner_token && !accepted.frontier.count);
				assert(probe.allocations == 1 && !probe.backing.live_bytes && !probe.backing.sizes.count);
				Service.with_lock(
					*fixture.session.gate,
					#code {
						assert(Service.bytes_equal(fixture.session.provider.accepted_frontier, request.expected_frontier));
						assert(fixture.session.operations.count == before_operations && fixture.session.registry.slots.count == before_slots);
						for before.live {
							assert(fixture.session.ledger.live[it_index] == it && fixture.session.ledger.reserved[it_index] == before.reserved[it_index]);
						}
					}
				);

				fail_at += 1;
				continue;
			}


			assert(probe.allocations == 1 && fail_at == (ifx negative_control then 1 else 2));
			Service.with_lock(
				*fixture.session.gate,
				#code {
					operation := fixture.session.registrations[accepted.ticket.slot].operation;
					assert(Service.bytes_equal(operation.update_data.frontier, request.expected_frontier));
					if negative_control {
						assert(!accepted.frontier.count, "\e[91mAnalysis admit-before-copy negative control was not detected.\e[0m");
					} else {
						assert(Service.bytes_equal(operation.update_data.frontier, accepted.frontier));
						assert(operation.update_data.frontier.data != accepted.frontier.data);
						accepted.frontier[0] ^= 1;
						assert(!Service.bytes_equal(operation.update_data.frontier, accepted.frontier));
						assert(Service.bytes_equal(fixture.session.provider.accepted_frontier, request.expected_frontier));
					}
				}
			);

			free(accepted.frontier.data,, allocator);
			observation := await(fixture, accepted.ticket);
			assert(observation.update.kind == .PUBLISHED);
			Service.free_observation(*observation);
			release(fixture, accepted.ticket);
			break;
		}

		close_output_probe(*probe);
		Service.free_description(*description);
		release(fixture, world);
		release(fixture, seed);
		close(fixture);
	}

	print("X5 analysis receipt allocation failure/atomic admission/copy isolation/negative control \e[92mPASS\e[0m\n");
}

test_analysis_receipt_interleavings :: (direct := false, negative_control := false) {
	for Output_Action.[.REPLACE_SOURCE, .REQUEST_SHUTDOWN, .REJECT_ACTIVE_RELEASE, .OTHER_DRAIN, .STOP_AND_RELEASE_SESSION, .TAKE_ANALYSIS_CAPACITY, .COMPLETE_WORK] {
		action := it;
		if negative_control && action != .REPLACE_SOURCE {
			continue;
		}


		for bool.[false, true] {
			fail_copy := it;
			if negative_control && fail_copy {
				continue;
			}


			drain := prepared_drain("X3-X5-analysis-receipt", held = action == .COMPLETE_WORK);
			fixture := drain.fixture;
			_, description := Service.describe_session(fixture.host.service, fixture.host.session);
			documents := ([]u8).[Service.harness_document(fixture.host, "a.jai")];
			request := Service.Analysis_Request.{
				version = Service.INTERFACE_VERSION,
				expected_frontier = description.accepted_frontier,
				documents = documents,
			};

			Service.with_lock(
				*fixture.session.gate,
				#code {
					fixture.session.faults.skip_analysis_frontier_check = negative_control;
					if action == .TAKE_ANALYSIS_CAPACITY {
						fixture.session.ledger.limits.values[Service.Limit_Name.LIVE_HANDLES] = fixture.session.ledger.live[Service.Limit_Name.LIVE_HANDLES]
							+ fixture.session.ledger.reserved[Service.Limit_Name.LIVE_HANDLES]
							+ 1;
					}
				}
			);

			probe := Output_Probe.{
				fail_at = (ifx fail_copy then 1),
				direct = direct,
				job = .{drain = drain, action = action},
			};

			allocator := open_output_probe(*probe);
			ok, accepted, error := Service.request_analysis(
				fixture.host.service,
				fixture.host.session,
				request
				,, allocator
			);

			assert(probe.gate_progress && probe.job.ok && probe.allocations == 1);
			if negative_control {
				assert(ok && Service.bytes_equal(accepted.frontier, request.expected_frontier), "\e[91mStale analysis frontier negative control was not detected.\e[0m");
			} else if action == .REPLACE_SOURCE {
				assert(!ok && error.code == .BASE_MISMATCH && error.scope == .FRONTIER);
			} else if action == .STOP_AND_RELEASE_SESSION {
				assert(!ok && error.code == .INVALID_HANDLE);
			} else if action == .REQUEST_SHUTDOWN {
				assert(!ok && error.code == .SERVICE_CLOSED);
			} else if fail_copy {
				assert(!ok && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
			} else if action == .TAKE_ANALYSIS_CAPACITY {
				assert(!ok && error.admission.limit == .LIVE_HANDLES);
			} else {
				assert(ok && Service.bytes_equal(accepted.frontier, request.expected_frontier));
			}

			if ok {
				if !negative_control {
					observation := await(fixture, accepted.ticket);
					assert(observation.update.kind == .PUBLISHED);
					Service.free_observation(*observation);
				}

				release(fixture, accepted.ticket);
			} else {
				assert(!accepted.ticket.owner_token && !accepted.frontier.count);
			}

			if probe.job.analysis_ticket.owner_token {
				observation := await(fixture, probe.job.analysis_ticket);
				assert(observation.update.kind == .PUBLISHED);
				Service.free_observation(*observation);
				release(fixture, probe.job.analysis_ticket);
			}

			free(accepted.frontier.data,, allocator);
			free_records(probe.job.records);
			close_output_probe(*probe);
			Service.free_description(*description);
			finish_drain(drain, session_released = action == .STOP_AND_RELEASE_SESSION);
		}
	}

	print("X3/X5 analysis receipt frontier/shutdown/retirement/capacity/completion interleavings (direct = %, negative control = %) \e[92mPASS\e[0m\n", direct, negative_control);
}

assert_analysis_argument_path :: (error: Service.Operation_Error, rule: Service.Argument_Rule) {
	assert(error.code == .INVALID_ARGUMENT && error.rule == rule);
	assert(error.path.count == (ifx rule == .MISSING then 1 else 2));
	assert(error.path[0].kind == .FIELD && error.path[0].name == "documents");
	if rule != .MISSING {
		assert(error.path[1].kind == .ELEMENT && error.path[1].index == 1);
	}
}

test_analysis_argument_failures :: () {
	for Service.Argument_Rule.[.MISSING, .INCONSISTENT_BINDING, .DUPLICATE] {
		rule := it;
		for bool.[false, true] {
			negative_control := it;
			fixture := open("X5-analysis-argument-failure");
			seed := submit(fixture, "answer :: 42;");
			world := world_of(fixture, seed);
			_, description := Service.describe_session(fixture.host.service, fixture.host.session);
			document := Service.harness_document(fixture.host, "a.jai");
			documents := ([]u8).[document, document];
			request := Service.Analysis_Request.{
				version = Service.INTERFACE_VERSION,
				expected_frontier = description.accepted_frontier,
				documents = documents,
			};

			if rule == {
				case .MISSING;
					request.documents = .[];

				case .INCONSISTENT_BINDING;
					documents[1] = xx "not-registered";
			}

			before: Service.Resource_Ledger;
			before_operations: s64;
			before_slots: s64;
			Service.with_lock(
				*fixture.session.gate,
				#code {
					before = fixture.session.ledger;
					before_operations = fixture.session.operations.count;
					before_slots = fixture.session.registry.slots.count;
					fixture.session.faults.allow_failed_argument_error = negative_control;
				}
			);

			probe: Output_Probe;
			allocator := open_output_probe(*probe);
			fail_at: s64 = 1;
			while true {
				probe.allocations = 0;
				probe.fail_at = fail_at;
				ok, accepted, error := Service.request_analysis(
					fixture.host.service,
					fixture.host.session,
					request
					,, allocator
				);

				assert(!ok && !accepted.ticket.owner_token && !accepted.frontier.count && probe.allocations == 1);
				Service.with_lock(
					*fixture.session.gate,
					#code {
						assert(Service.bytes_equal(fixture.session.provider.accepted_frontier, request.expected_frontier));
						assert(fixture.session.operations.count == before_operations && fixture.session.registry.slots.count == before_slots);
						for before.live {
							assert(fixture.session.ledger.live[it_index] == it && fixture.session.ledger.reserved[it_index] == before.reserved[it_index]);
						}
					}
				);

				if negative_control {
					assert(error.code == .INVALID_ARGUMENT && !error.path.count, "\e[91mFailed argument-path allocation negative control was not detected.\e[0m");
					break;
				}


				if error.code == .ADMISSION_DENIED {
					assert(error.admission.kind == .RESOURCE_EXHAUSTED && !error.path.count);
					assert(fail_at == 1 && !probe.backing.live_bytes && !probe.backing.sizes.count);
					fail_at += 1;
					continue;
				}


				assert(fail_at == 2);
				assert_analysis_argument_path(error, rule);
				probe.fail_at = 0;
				repeated_ok, repeated, second_error := Service.request_analysis(
					fixture.host.service,
					fixture.host.session,
					request
					,, allocator
				);

				assert(!repeated_ok && !repeated.ticket.owner_token && !repeated.frontier.count);
				assert_analysis_argument_path(second_error, rule);
				assert(second_error.path.data != error.path.data);
				error.path[0].name = "changed";
				assert_analysis_argument_path(second_error, rule);
				free(error.path.data,, allocator);
				free(second_error.path.data,, allocator);
				break;
			}

			close_output_probe(*probe);
			Service.free_description(*description);
			release(fixture, world);
			release(fixture, seed);
			close(fixture);
		}
	}

	print("X5 analysis argument-path allocation failures/isolation/no admission/negative control \e[92mPASS\e[0m\n");
}

test_analysis_argument_interleavings :: (direct := false, negative_control := false) {
	for Service.Argument_Rule.[.MISSING, .INCONSISTENT_BINDING, .DUPLICATE] {
		rule := it;
		for Output_Action.[.REPLACE_SOURCE, .REQUEST_SHUTDOWN, .REJECT_ACTIVE_RELEASE, .OTHER_DRAIN, .RETIRE_AND_REUSE_SESSION] {
			action := it;
			if negative_control && action != .RETIRE_AND_REUSE_SESSION {
				continue;
			}


			for bool.[false, true] {
				fail_copy := it;
				if negative_control && fail_copy {
					continue;
				}


				drain := prepared_drain("X3-X5-analysis-argument");
				fixture := drain.fixture;
				_, description := Service.describe_session(fixture.host.service, fixture.host.session);
				document := Service.harness_document(fixture.host, "a.jai");
				documents := ([]u8).[document, document];
				request := Service.Analysis_Request.{
					version = Service.INTERFACE_VERSION,
					expected_frontier = description.accepted_frontier,
					documents = documents,
				};

				if rule == {
					case .MISSING;
						request.documents = .[];

					case .INCONSISTENT_BINDING;
						documents[1] = xx "not-registered";
				}

				Service.with_lock(
					*fixture.session.gate,
					#code {
						fixture.session.faults.allow_stale_argument_error = negative_control;
					}
				);

				probe := Output_Probe.{
					fail_at = (ifx fail_copy then 1),
					direct = direct,
					job = .{drain = drain, action = action},
				};

				allocator := open_output_probe(*probe);
				ok, accepted, error := Service.request_analysis(
					fixture.host.service,
					fixture.host.session,
					request
					,, allocator
				);

				assert(probe.gate_progress && probe.job.ok && probe.allocations == 1);
				assert(!ok && !accepted.ticket.owner_token && !accepted.frontier.count);
				if negative_control {
					assert_analysis_argument_path(error, rule);
					assert(!Service.session_of(fixture.host.service, fixture.host.session), "\e[91mStale argument-path negative control was not detected.\e[0m");
				} else if action == .RETIRE_AND_REUSE_SESSION {
					assert(error.code == .INVALID_HANDLE && error.handle_kind == .SESSION && !error.path.count);
				} else if fail_copy {
					assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED && !error.path.count);
				} else {
					assert_analysis_argument_path(error, rule);
				}

				if probe.job.replacement_world.owner_token {
					world_ok, replacement := Service.read_world(fixture.host.service, probe.job.replacement_world);
					assert(world_ok && Service.bytes_equal(replacement.members[0].source.bytes, xx "answer :: 42;"));
					release(fixture, probe.job.replacement_world);
				}

				free(error.path.data,, allocator);
				free_records(probe.job.records);
				close_output_probe(*probe);
				Service.free_description(*description);
				finish_drain(drain, session_released = action == .RETIRE_AND_REUSE_SESSION);
			}
		}
	}

	print("X3/X5 analysis argument-path allocation/frontier/shutdown/retirement/reuse (direct = %, negative control = %) \e[92mPASS\e[0m\n", direct, negative_control);
}

Terminal_Query_Case :: enum {
	NOT_CAPTURED;
	SEMANTIC;
	EVALUATION;
	SOURCE_ABSENT;
	OBSOLETE;
}

Terminal_Query_Fixture :: struct {
	scenario: Terminal_Query_Case;
	fixture: Fixture;
	ticket: Service.Handle(.TICKET);
	newer_ticket: Service.Handle(.TICKET);
	request: Service.Query_Request;
	expected: Service.Observation;
}

prepared_terminal_query :: (scenario: Terminal_Query_Case) -> Terminal_Query_Fixture {
	fixture := open("X5-terminal-query");
	ticket: Service.Handle(.TICKET);
	if scenario == .SOURCE_ABSENT {
		batch := Service.begin_batch(fixture.host);
		assert(Service.observe_disk(*batch, "missing-query.jai"));
		ok, accepted := Service.submit_batch(*batch);
		assert(ok);
		ticket = accepted.ticket;
	} else {
		ticket = submit(fixture, "answer :: 42;");
	}

	world := world_of(fixture, ticket);
	_, backing := Service.read_world(fixture.host.service, world);
	request := Service.Query_Request.{
		version = Service.INTERFACE_VERSION,
		world = world,
		document = backing.members[0].document,
		kind = .SYNTAX_SNAPSHOT,
	};

	newer_ticket: Service.Handle(.TICKET);
	if scenario == {
		case .NOT_CAPTURED;
			request.document = xx "never-captured";

		case .SEMANTIC;
			request.kind = .SEMANTIC_QUERY;

		case .EVALUATION;
			request.kind = .COMPILER_EVALUATION;

		case .OBSOLETE;
			request.kind = .SYNTAX_DIAGNOSTICS;
			newer_ticket = submit(fixture, "answer :: 99;");
			observation := await(fixture, newer_ticket);
			assert(observation.update.kind == .PUBLISHED);
			Service.free_observation(*observation);
	}

	expected := Service.Observation.{
		kind = .QUERY,
		world_identity = xx array_copy(backing.identity.([]u8)),
		document = array_copy(request.document),
		query_kind = request.kind,
	};

	if scenario != .NOT_CAPTURED {
		expected.context_identity = array_copy(backing.members[0].context_identity);
	}

	return .{
		scenario = scenario,
		fixture = fixture,
		ticket = ticket,
		newer_ticket = newer_ticket,
		request = request,
		expected = expected,
	};
}

assert_terminal_query :: (test: Terminal_Query_Fixture, output: Service.Query_Start) {
	assert(output.kind == .TERMINAL && !output.result.owner_token && !output.waiter.owner_token);
	observation := output.observation;
	assert(observation.kind == .QUERY && observation.operation_identity.count);
	assert(Service.bytes_equal(observation.world_identity.([]u8), test.expected.world_identity.([]u8)));
	assert(Service.bytes_equal(observation.document, test.expected.document));
	assert(Service.bytes_equal(observation.context_identity, test.expected.context_identity));
	assert(observation.query_kind == test.request.kind);

	if test.scenario == {
		case .NOT_CAPTURED;
			assert(observation.query.kind == .UNAVAILABLE && observation.query.unavailable == .NOT_CAPTURED);

		case .SEMANTIC;		#through;
		case .EVALUATION;
			assert(observation.query.kind == .UNSUPPORTED && observation.query.unsupported == test.request.kind);

		case .SOURCE_ABSENT;
			assert(observation.query.kind == .UNAVAILABLE && observation.query.unavailable == .SOURCE_ABSENT);

		case .OBSOLETE;
			assert(observation.query.kind == .CANCELLED && observation.query.cancellation == .WORLD_SUPERSEDED);
	}
}

finish_terminal_query :: (test: Terminal_Query_Fixture, world_released := false, owner_released := false) {
	if owner_released {
		assert(!Service.session_of(test.fixture.host.service, test.fixture.host.session));
		assert(!test.fixture.host.service.owned_allocations && !test.fixture.host.service.owned_bytes);
		assert_no_owned_allocations();
		Service.free_observation(*test.expected);
		return;
	}


	if !world_released {
		release(test.fixture, test.request.world);
	}

	if test.newer_ticket.owner_token {
		release(test.fixture, test.newer_ticket);
	}

	release(test.fixture, test.ticket);
	Service.free_observation(*test.expected);
	close(test.fixture);
}

assert_terminal_query_identity :: (test: Terminal_Query_Fixture, started: Service.Query_Start, identities: Service.Session_Identities) {
	assert_terminal_query(test, started);
	expected := Service.make_key(
		"operation",
		identities.session.([]u8),
		Service.little_endian(identities.operation_counter.next, 8,, temp)
	);

	assert(Service.bytes_equal(started.observation.operation_identity.([]u8), expected));
	free(expected.data);
}

test_terminal_query_identity_interleavings :: (direct := false, counter: s64 = 0) {
	assert(counter >= 0 && counter <= 2);
	for Terminal_Query_Case.[.NOT_CAPTURED, .SEMANTIC, .EVALUATION, .SOURCE_ABSENT, .OBSOLETE] {
		scenario := it;
		for Output_Action.[
			.REJECT_ACTIVE_RELEASE,
			.REPLACE_SOURCE,
			.REQUEST_SHUTDOWN,
			.RELEASE_QUERY_WORLD,
			.RETIRE_QUERY_OWNER,
			.EXHAUST_OPERATION_COUNTER,
			.TAKE_RETAIN_CAPACITY,
			.TAKE_OPERATION_CAPACITY,
			.TAKE_PENDING_CAPACITY,
			.TAKE_COMPLETION_CAPACITY
		] {
			action := it;
			if counter && action != .REJECT_ACTIVE_RELEASE {
				continue;
			}


			for bool.[false, true] {
				fail := it;
				if counter && fail {
					continue;
				}


				test := prepared_terminal_query(scenario);
				fixture := test.fixture;
				probe := Registration_Probe.{
					fail_at = (ifx fail then 1),
					direct = direct,
					track_source = true,
					job = .{
						drain = .{fixture = fixture, ticket = test.ticket, world = test.request.world},
						action = action,
						retirement_ticket = test.newer_ticket,
					},
				};

				if action == .RELEASE_QUERY_WORLD {
					retained, surviving := Service.retain(fixture.host.service, test.request.world);
					assert(retained);
					probe.job.surviving_world = surviving;
				}

				identities: Service.Session_Identities;
				before: Service.Resource_Ledger;
				captured: *Service.World;
				references: s64;
				Service.with_lock(
					*fixture.session.gate,
					#code {
						identities = fixture.session.identities;
						before = fixture.session.ledger;
						captured = fixture.session.registrations[test.request.world.slot].world;
						references = captured.references;
						probe.track_world = captured;
						if counter {
							fixture.session.identities.operation_counter.next = Service.U64_MAX - xx (counter == 1);
						}

						fixture.session.faults.source_update_allocation_hook = registration_allocation_probe;
						fixture.session.faults.source_update_allocation_data = *probe;
					}
				);

				ok, started, error := Service.query(fixture.host.service, test.request);
				retired := action == .RELEASE_QUERY_WORLD || action == .RETIRE_QUERY_OWNER;
				closed := action == .REQUEST_SHUTDOWN;
				exhausted := action == .EXHAUST_OPERATION_COUNTER || counter == 2;
				assert(ok == (!retired && !closed && !exhausted && !fail));
				assert(probe.allocations == (ifx counter == 2 then 0 else 1));
				if counter != 2 {
					assert(probe.gate_progress && probe.job.ok && !probe.source_active_admissions);
				}

				if !ok {
					assert(!started.waiter.owner_token && !started.result.owner_token && !started.observation.operation_identity.count);
					if retired {
						assert(error.code == .INVALID_HANDLE && error.handle_kind == .WORLD);
					} else if closed {
						assert(error.code == .SERVICE_CLOSED);
					} else {
						assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
					}
				}

				if action != .RETIRE_QUERY_OWNER {
					Service.with_lock(
						*fixture.session.gate,
						#code {
							fixture.session.faults.source_update_allocation_hook = null;
							fixture.session.faults.source_update_allocation_data = null;
							expected_token := ifx counter == 2
								then Service.U64_MAX
								else probe.callback_identities.operation_counter.next;
							assert(fixture.session.identities.operation_counter.next == expected_token + xx ok);
							assert(!fixture.session.active_admissions);
							assert(captured.references == (ifx counter == 2 then references else probe.world_references - 1));
							if counter != 2 {
								assert(fixture.session.identities.world_counter.next == probe.callback_identities.world_counter.next);
								assert(fixture.session.operations.count == probe.callback_operations);
								assert(fixture.session.tasks.count == probe.callback_tasks);
								assert(fixture.session.worlds.count == probe.callback_worlds);
								assert(fixture.session.ready.count == probe.callback_ready);
								assert(fixture.session.optional_ready.count == probe.callback_optional_ready);
							}

							baseline := ifx counter == 2 then before else probe.waiter_ledger;
							for baseline.live {
								assert(fixture.session.ledger.live[it_index] == it);
								expected_reserved := ifx (
									closed && fixture.session.lifecycle == .STOPPED
									&& it_index == Service.Limit_Name.IN_FLIGHT_OPERATIONS.(s64)
								)
									then 0
									else baseline.reserved[it_index];
								assert(fixture.session.ledger.reserved[it_index] == expected_reserved);
							}

							if exhausted || counter {
								fixture.session.identities.operation_counter = identities.operation_counter;
							}
						}
					);
				}

				if ok {
					assert_terminal_query_identity(test, started, probe.callback_identities);
				}

				Service.free_observation(*started.observation);
				if probe.job.replacement_world.owner_token {
					release(fixture, probe.job.replacement_world);
					release(fixture, probe.job.surviving_world);
				}

				finish_terminal_query(
					test,
					world_released = action == .RELEASE_QUERY_WORLD,
					owner_released = action == .RETIRE_QUERY_OWNER
				);
			}
		}
	}

	print("X5 terminal query owner identity winners (direct %, counter %) \e[92mPASS\e[0m\n", direct, counter);
}

test_terminal_query_owner_backing :: () {
	for Terminal_Query_Case.[.NOT_CAPTURED, .SEMANTIC, .EVALUATION, .SOURCE_ABSENT, .OBSOLETE] {
		test := prepared_terminal_query(it);
		fixture := test.fixture;
		probe := Registration_Probe.{fail_at = 1, job_at = 0};
		identities: Service.Session_Identities;
		before: Service.Resource_Ledger;
		operations: s64;
		slots: s64;
		Service.with_lock(
			*fixture.session.gate,
			#code {
				identities = fixture.session.identities;
				before = fixture.session.ledger;
				operations = fixture.session.operations.count;
				slots = fixture.session.registry.slots.count;
				fixture.session.faults.source_update_allocation_hook = registration_allocation_probe;
				fixture.session.faults.source_update_allocation_data = *probe;
			}
		);

		ok, started, error := Service.query(fixture.host.service, test.request);
		assert(!ok && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
		assert(!started.waiter.owner_token && !started.result.owner_token && !started.observation.operation_identity.count);
		assert(probe.allocations == 1);
		Service.with_lock(
			*fixture.session.gate,
			#code {
				fixture.session.faults.source_update_allocation_hook = null;
				fixture.session.faults.source_update_allocation_data = null;
				assert(fixture.session.identities.operation_counter.next == identities.operation_counter.next);
				assert(fixture.session.operations.count == operations && fixture.session.registry.slots.count == slots);
				for before.live {
					assert(fixture.session.ledger.live[it_index] == it && fixture.session.ledger.reserved[it_index] == before.reserved[it_index]);
				}
			}
		);

		retry_ok, retried := Service.query(fixture.host.service, test.request);
		assert(retry_ok);
		assert_terminal_query_identity(test, retried, identities);
		Service.free_observation(*retried.observation);
		finish_terminal_query(test);
	}

	print("X5 terminal query owner identity failure/retry \e[92mPASS\e[0m\n");
}

	test_terminal_query_failures :: (negative_control := false) {
	for Terminal_Query_Case.[.NOT_CAPTURED, .SEMANTIC, .EVALUATION, .SOURCE_ABSENT, .OBSOLETE] {
		test := prepared_terminal_query(it);
		fixture := test.fixture;
		before: Service.Resource_Ledger;
		before_operations: s64;
		before_slots: s64;
		Service.with_lock(
			*fixture.session.gate,
			#code {
				before = fixture.session.ledger;
				before_operations = fixture.session.operations.count;
				before_slots = fixture.session.registry.slots.count;
				fixture.session.faults.allow_failed_terminal_query = negative_control;
			}
		);

		probe: Output_Probe;
		allocator := open_output_probe(*probe);
		fail_at: s64 = 1;
		while true {
			probe.allocations = 0;
			probe.fail_at = fail_at;
			before_attempts: s64;
			Service.with_lock(
				*allocation_ledger.gate,
				#code {
					before_attempts = allocation_ledger.allocation_attempts;
					allocation_ledger.fail_allocation_at = before_attempts + 2;
				}
			);

			ok, output, error := Service.query(fixture.host.service, test.request,, allocator);
			Service.with_lock(
				*allocation_ledger.gate,
				#code {
					allocation_ledger.fail_allocation_at = 0;
					assert(allocation_ledger.allocation_attempts == before_attempts + 1);
				}
			);

			Service.with_lock(
				*fixture.session.gate,
				#code {
					assert(fixture.session.operations.count == before_operations && fixture.session.registry.slots.count == before_slots);
					for before.live {
						assert(fixture.session.ledger.live[it_index] == it && fixture.session.ledger.reserved[it_index] == before.reserved[it_index]);
					}
				}
			);

			if negative_control {
				assert(
					ok && output.kind == .TERMINAL && !output.observation.operation_identity.count && probe.allocations == 1,
					"\e[91mFailed terminal query copy negative control was not detected.\e[0m"
				);
				Service.free_observation(*output.observation,, allocator);
				break;
			}


			if !ok {
				assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
				assert(!output.result.owner_token && !output.waiter.owner_token && !output.observation.operation_identity.count);
				assert(probe.allocations == fail_at && !probe.backing.live_bytes && !probe.backing.sizes.count);
				fail_at += 1;
				continue;
			}


			assert(probe.allocations == fail_at - 1);
			assert_terminal_query(test, output);
			probe.fail_at = 0;
			second_ok, second := Service.query(fixture.host.service, test.request,, allocator);
			assert(second_ok);
			assert_terminal_query(test, second);
			assert(!Service.bytes_equal(output.observation.operation_identity.([]u8), second.observation.operation_identity.([]u8)));
			assert(output.observation.world_identity.data != second.observation.world_identity.data);
			assert(output.observation.document.data != second.observation.document.data);
			world_bytes := output.observation.world_identity.([]u8);
			world_bytes[0] ^= 1;
			output.observation.document[0] ^= 1;
			if output.observation.context_identity.count {
				assert(output.observation.context_identity.data != second.observation.context_identity.data);
				output.observation.context_identity[0] ^= 1;
			}

			assert_terminal_query(test, second);
			Service.free_observation(*output.observation,, allocator);
			Service.free_observation(*second.observation,, allocator);
			break;
		}

		close_output_probe(*probe);
		finish_terminal_query(test);
	}

	print("X5 terminal query every allocation failure/independent observations/no admission (negative control = %) \e[92mPASS\e[0m\n", negative_control);
}

test_terminal_query_interleavings :: (direct := false, negative_control := false) {
	for Terminal_Query_Case.[.NOT_CAPTURED, .SEMANTIC, .EVALUATION, .SOURCE_ABSENT, .OBSOLETE] {
		scenario := it;
		for Output_Action.[.REPLACE_SOURCE, .REQUEST_SHUTDOWN, .REJECT_ACTIVE_RELEASE, .OTHER_DRAIN, .RELEASE_QUERY_WORLD, .RETIRE_QUERY_OWNER] {
			action := it;
			if negative_control && action != .RELEASE_QUERY_WORLD && action != .RETIRE_QUERY_OWNER {
				continue;
			}


			for bool.[false, true] {
				fail_copy := it;
				if negative_control && fail_copy {
					continue;
				}


				test := prepared_terminal_query(scenario);
				fixture := test.fixture;
				probe := Output_Probe.{
					fail_at = (ifx fail_copy then 2),
					direct = direct,
					job = .{
						drain = .{fixture = fixture, ticket = test.ticket, world = test.request.world},
						action = action,
						retirement_ticket = test.newer_ticket,
					},
				};

				if action == .RELEASE_QUERY_WORLD {
					retained, surviving := Service.retain(fixture.host.service, test.request.world);
					assert(retained);
					probe.job.surviving_world = surviving;
				}

				Service.with_lock(
					*fixture.session.gate,
					#code {
						fixture.session.faults.allow_stale_terminal_query = negative_control;
					}
				);

				allocator := open_output_probe(*probe);
				ok, output, error := Service.query(fixture.host.service, test.request,, allocator);
				assert(probe.gate_progress && probe.job.ok);
				retired := action == .RELEASE_QUERY_WORLD || action == .RETIRE_QUERY_OWNER;
				if negative_control {
					assert(ok, "\e[91mStale terminal query negative control was not detected.\e[0m");
					assert_terminal_query(test, output);
				} else if retired {
					assert(!ok && error.code == .INVALID_HANDLE && error.handle_kind == .WORLD);
				} else if fail_copy {
					assert(!ok && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
				} else {
					assert(ok);
					assert_terminal_query(test, output);
				}

				if !ok {
					assert(!output.result.owner_token && !output.waiter.owner_token && !output.observation.operation_identity.count);
				}

				if probe.job.replacement_world.owner_token {
					world_ok, replacement := Service.read_world(fixture.host.service, probe.job.replacement_world);
					assert(world_ok && Service.bytes_equal(replacement.identity.([]u8), test.expected.world_identity.([]u8)));
					release(fixture, probe.job.replacement_world);
					release(fixture, probe.job.surviving_world);
				}

				Service.free_observation(*output.observation,, allocator);
				free_records(probe.job.records);
				close_output_probe(*probe);
				finish_terminal_query(
					test,
					world_released = action == .RELEASE_QUERY_WORLD,
					owner_released = action == .RETIRE_QUERY_OWNER
				);
			}
		}
	}

	print("X3/X5 terminal query allocation/frontier/shutdown/world reuse/owner retirement (direct = %, negative control = %) \e[92mPASS\e[0m\n", direct, negative_control);
}

Result_Access_Case :: enum {
	SOURCE_REVERSED;
	SOURCE_PAST_END;
	NODE;
	TOKEN;
	RECOVERY;
}

result_access_field :: (scenario: Result_Access_Case) -> string {
	if scenario == {
		case .SOURCE_REVERSED;	#through;
		case .SOURCE_PAST_END;
			return "end_byte";

		case .NODE;
			return "node_id";

		case .TOKEN;
			return "token_id";

		case .RECOVERY;
			return "recovery_id";
	}


	return "";
}

result_access_error :: (fixture: Fixture, handle: Service.Handle(.RESULT), scenario: Result_Access_Case) -> Service.Operation_Error {
	described, description := Service.read_result(fixture.host.service, handle);
	assert(described && description.backing);
	error: Service.Operation_Error;
	if scenario == {
		case .SOURCE_REVERSED;
			ok, output, failure := Service.read_source(fixture.host.service, handle, 1, 0);
			assert(!ok && !output.count && !output.data);
			error = failure;

		case .SOURCE_PAST_END;
			ok, output, failure := Service.read_source(fixture.host.service, handle, 0, xx (description.backing.source.count + 1));
			assert(!ok && !output.count && !output.data);
			error = failure;

		case .NODE;
			ok, output, failure := Service.resolve_node(fixture.host.service, handle, xx description.backing.nodes.count);
			assert(!ok && !output);
			error = failure;

		case .TOKEN;
			ok, output, failure := Service.resolve_token(fixture.host.service, handle, xx description.backing.tokens.count);
			assert(!ok && !output);
			error = failure;

		case .RECOVERY;
			ok, output, failure := Service.resolve_recovery(fixture.host.service, handle, xx description.backing.recoveries.count);
			assert(!ok && !output);
			error = failure;
	}

	return error;
}

assert_result_argument_path :: (error: Service.Operation_Error, scenario: Result_Access_Case) {
	assert(error.code == .INVALID_ARGUMENT && error.rule == .OUT_OF_RANGE);
	assert(error.path.count == 1 && error.path[0].kind == .FIELD && error.path[0].name == result_access_field(scenario));
}

test_result_argument_failures :: () {
	for Service.Query_Kind.[.SYNTAX_SNAPSHOT, .SYNTAX_DIAGNOSTICS, .SYNTAX_DECLARATION_INDEX] {
		kind := it;
		for Result_Access_Case.[.SOURCE_REVERSED, .SOURCE_PAST_END, .NODE, .TOKEN, .RECOVERY] {
			scenario := it;
			for bool.[false, true] {
				negative_control := it;
				drain := prepared_drain("X5-result-argument");
				fixture := drain.fixture;
				started := query(fixture, drain.world, kind);
				assert(started.kind == .AVAILABLE);
				source_ok, source := Service.read_source(fixture.host.service, started.result, 0, 1);
				node_ok, node := Service.resolve_node(fixture.host.service, started.result, 0);
				token_ok, token := Service.resolve_token(fixture.host.service, started.result, 0);
				assert(source_ok && Service.bytes_equal(source, xx "a") && node_ok && node && token_ok && token);
				before: Service.Resource_Ledger;
				before_operations: s64;
				before_slots: s64;
				Service.with_lock(
					*fixture.session.gate,
					#code {
						before = fixture.session.ledger;
						before_operations = fixture.session.operations.count;
						before_slots = fixture.session.registry.slots.count;
						fixture.session.faults.allow_failed_argument_error = negative_control;
					}
				);

				probe: Output_Probe;
				allocator := open_output_probe(*probe);
				fail_at: s64 = 1;
				while true {
					probe.allocations = 0;
					probe.fail_at = fail_at;
					error := result_access_error(fixture, started.result, scenario,, allocator);
					assert(probe.allocations == 1);
					Service.with_lock(
						*fixture.session.gate,
						#code {
							assert(fixture.session.operations.count == before_operations && fixture.session.registry.slots.count == before_slots);
							for before.live {
								assert(fixture.session.ledger.live[it_index] == it && fixture.session.ledger.reserved[it_index] == before.reserved[it_index]);
							}
						}
					);

					if negative_control {
						assert(error.code == .INVALID_ARGUMENT && !error.path.count, "\e[91mFailed result argument-path negative control was not detected.\e[0m");
						break;
					}


					if error.code == .ADMISSION_DENIED {
						assert(error.admission.kind == .RESOURCE_EXHAUSTED && !error.path.count);
						assert(fail_at == 1 && !probe.backing.live_bytes && !probe.backing.sizes.count);
						fail_at += 1;
						continue;
					}


					assert(fail_at == 2);
					assert_result_argument_path(error, scenario);
					probe.fail_at = 0;
					second_error := result_access_error(fixture, started.result, scenario,, allocator);
					assert_result_argument_path(second_error, scenario);
					assert(second_error.path.data != error.path.data);
					error.path[0].name = "changed";
					assert_result_argument_path(second_error, scenario);
					free(error.path.data,, allocator);
					free(second_error.path.data,, allocator);
					break;
				}

				close_output_probe(*probe);
				release(fixture, started.result);
				finish_drain(drain);
			}
		}
	}

	print("X5 result argument-path allocation failures/all result kinds/borrowed reads/no admission/negative controls \e[92mPASS\e[0m\n");
}

test_result_argument_interleavings :: (direct := false, negative_control := false) {
	for Service.Query_Kind.[.SYNTAX_SNAPSHOT, .SYNTAX_DIAGNOSTICS, .SYNTAX_DECLARATION_INDEX] {
		kind := it;
		for Result_Access_Case.[.SOURCE_REVERSED, .SOURCE_PAST_END, .NODE, .TOKEN, .RECOVERY] {
			scenario := it;
			for Output_Action.[.REPLACE_SOURCE, .REQUEST_SHUTDOWN, .REJECT_ACTIVE_RELEASE, .OTHER_DRAIN, .RELEASE_ACCESS_RESULT, .RETIRE_ACCESS_OWNER] {
				action := it;
				if negative_control && action != .RELEASE_ACCESS_RESULT && action != .RETIRE_ACCESS_OWNER {
					continue;
				}


				for bool.[false, true] {
					fail_copy := it;
					if negative_control && fail_copy {
						continue;
					}


					drain := prepared_drain("X3-X5-result-argument");
					fixture := drain.fixture;
					started := query(fixture, drain.world, kind);
					assert(started.kind == .AVAILABLE);
					probe := Output_Probe.{
						fail_at = (ifx fail_copy then 1),
						direct = direct,
						job = .{drain = drain, action = action, access_result = started.result},
					};

					if action == .RELEASE_ACCESS_RESULT {
						retained, surviving := Service.retain(fixture.host.service, started.result);
						assert(retained);
						probe.job.surviving_result = surviving;
					}

					Service.with_lock(
						*fixture.session.gate,
						#code {
							fixture.session.faults.allow_stale_argument_error = negative_control;
						}
					);

					allocator := open_output_probe(*probe);
					error := result_access_error(fixture, started.result, scenario,, allocator);
					assert(probe.gate_progress && probe.job.ok && probe.allocations == 1);
					retired := action == .RELEASE_ACCESS_RESULT || action == .RETIRE_ACCESS_OWNER;
					if negative_control {
						assert_result_argument_path(error, scenario);
						old_ok := Service.read_result(fixture.host.service, started.result);
						assert(!old_ok, "\e[91mStale result argument-path negative control was not detected.\e[0m");
					} else if retired {
						assert(error.code == .INVALID_HANDLE && error.handle_kind == .RESULT && !error.path.count);
					} else if fail_copy {
						assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED && !error.path.count);
					} else {
						assert_result_argument_path(error, scenario);
					}

					if probe.job.replacement.owner_token {
						source_ok, source := Service.read_source(fixture.host.service, probe.job.replacement, 0, 1);
						assert(source_ok && Service.bytes_equal(source, xx "a"));
						release(fixture, probe.job.replacement);
						release(fixture, probe.job.surviving_result);
					}

					free(error.path.data,, allocator);
					free_records(probe.job.records);
					close_output_probe(*probe);
					if action == .RETIRE_ACCESS_OWNER {
						assert(!Service.session_of(fixture.host.service, fixture.host.session));
						assert(!fixture.host.service.owned_allocations && !fixture.host.service.owned_bytes);
						assert_no_owned_allocations();
					} else {
						if action != .RELEASE_ACCESS_RESULT {
							release(fixture, started.result);
						}

						finish_drain(drain);
					}
				}
			}
		}
	}

	print("X3/X5 result argument-path allocation/source/shutdown/result reuse/owner retirement (direct = %, negative control = %) \e[92mPASS\e[0m\n", direct, negative_control);
}

Coordinator_Argument_Case :: enum {
	WORKSPACE;
	WAIT_TICKET;
	WAIT_WAITER;
	WAIT_SHUTDOWN;
	DRAIN_MAXIMUM;
}

Coordinator_Argument_Fixture :: struct {
	scenario: Coordinator_Argument_Case;
	drain: Drain_Fixture;
	shutdown: Service.Handle(.SHUTDOWN);
}

prepared_coordinator_argument :: (scenario: Coordinator_Argument_Case) -> Coordinator_Argument_Fixture {
	drain := prepared_drain("X5-coordinator-argument");
	shutdown: Service.Handle(.SHUTDOWN);
	if scenario == .WAIT_SHUTDOWN {
		ok: bool;
		ok, shutdown = Service.request_shutdown(drain.fixture.host.service, drain.fixture.host.session);
		assert(ok);
		observation := await(drain.fixture, shutdown);
		Service.free_observation(*observation);
	}

	return .{scenario = scenario, drain = drain, shutdown = shutdown};
}

coordinator_argument_error :: (test: Coordinator_Argument_Fixture) -> Service.Operation_Error {
	fixture := test.drain.fixture;
	deadline := Service.Deadline.{clock_identity = xx "wrong-clock"};
	error: Service.Operation_Error;
	if test.scenario == {
		case .WORKSPACE;
			ok, output, failure := Service.acquire_world(
				fixture.host.service,
				.{kind = .HEAD, head = .{session = fixture.host.session, workspace = xx "wrong-workspace"}}
			);

			assert(!ok && !output.world.owner_token && !output.operation_identity.count);
			error = failure;

		case .WAIT_TICKET;
			ok, output, failure := Service.wait(fixture.host.service, test.drain.ticket, deadline);
			assert(!ok && !output.observation.operation_identity.count);
			error = failure;

		case .WAIT_WAITER;
			ok, output, failure := Service.wait(fixture.host.service, test.drain.first, deadline);
			assert(!ok && !output.observation.operation_identity.count);
			error = failure;

		case .WAIT_SHUTDOWN;
			ok, output, failure := Service.wait(fixture.host.service, test.shutdown, deadline);
			assert(!ok && !output.observation.operation_identity.count);
			error = failure;

		case .DRAIN_MAXIMUM;
			maximum := fixture.session.ledger.limits.values[Service.Limit_Name.ELEMENTS_PER_LIST] + 1;
			ok, output, failure := Service.drain_completions(fixture.host.service, fixture.host.session, xx maximum);
			assert(!ok && !output.count && !output.data);
			error = failure;
	}

	return error;
}

assert_coordinator_argument_path :: (error: Service.Operation_Error, scenario: Coordinator_Argument_Case) {
	assert(error.code == .INVALID_ARGUMENT && error.path.count && error.path[0].kind == .FIELD);
	if scenario == {
		case .WORKSPACE;
			assert(error.rule == .INCONSISTENT_BINDING && error.path.count == 1 && error.path[0].name == "workspace");

		case .DRAIN_MAXIMUM;
			assert(error.rule == .OUT_OF_RANGE && error.path.count == 1 && error.path[0].name == "maximum");

		case .WAIT_TICKET;	#through;
		case .WAIT_WAITER;	#through;
		case .WAIT_SHUTDOWN;
			assert(error.rule == .INCONSISTENT_BINDING && error.path.count == 2 && error.path[0].name == "deadline");
			assert(error.path[1].kind == .FIELD && error.path[1].name == "clock_identity");
	}
}

finish_coordinator_argument :: (test: Coordinator_Argument_Fixture, retired_handle := false, owner_released := false) {
	fixture := test.drain.fixture;
	if owner_released {
		assert(!Service.session_of(fixture.host.service, fixture.host.session));
		assert(!fixture.host.service.owned_allocations && !fixture.host.service.owned_bytes);
		assert_no_owned_allocations();
		return;
	}


	if test.shutdown.owner_token && !retired_handle {
		release(fixture, test.shutdown);
	}

	finish_drain(
		test.drain,
		first_released = retired_handle && test.scenario == .WAIT_WAITER,
		session_released = retired_handle && (test.scenario == .WORKSPACE || test.scenario == .DRAIN_MAXIMUM),
		ticket_released = retired_handle && test.scenario == .WAIT_TICKET
	);
}

test_coordinator_argument_failures :: () {
	for Coordinator_Argument_Case.[.WORKSPACE, .WAIT_TICKET, .WAIT_WAITER, .WAIT_SHUTDOWN, .DRAIN_MAXIMUM] {
		scenario := it;
		for bool.[false, true] {
			negative_control := it;
			test := prepared_coordinator_argument(scenario);
			fixture := test.drain.fixture;
			before: Service.Resource_Ledger;
			before_operations: s64;
			before_slots: s64;
			before_completions: s64;
			Service.with_lock(
				*fixture.session.gate,
				#code {
					before = fixture.session.ledger;
					before_operations = fixture.session.operations.count;
					before_slots = fixture.session.registry.slots.count;
					before_completions = fixture.session.completions.count;
					fixture.session.faults.allow_failed_argument_error = negative_control;
				}
			);

			probe: Output_Probe;
			allocator := open_output_probe(*probe);
			fail_at: s64 = 1;
			while true {
				probe.allocations = 0;
				probe.fail_at = fail_at;
				error := coordinator_argument_error(test,, allocator);
				assert(probe.allocations == 1);
				Service.with_lock(
					*fixture.session.gate,
					#code {
						assert(fixture.session.operations.count == before_operations && fixture.session.registry.slots.count == before_slots);
						assert(fixture.session.completions.count == before_completions);
						for before.live {
							assert(fixture.session.ledger.live[it_index] == it && fixture.session.ledger.reserved[it_index] == before.reserved[it_index]);
						}
					}
				);

				if negative_control {
					assert(error.code == .INVALID_ARGUMENT && !error.path.count, "\e[91mFailed coordinator argument-path negative control was not detected.\e[0m");
					break;
				}


				if error.code == .ADMISSION_DENIED {
					assert(error.admission.kind == .RESOURCE_EXHAUSTED && !error.path.count);
					assert(fail_at == 1 && !probe.backing.live_bytes && !probe.backing.sizes.count);
					fail_at += 1;
					continue;
				}


				assert(fail_at == 2);
				assert_coordinator_argument_path(error, scenario);
				probe.fail_at = 0;
				second_error := coordinator_argument_error(test,, allocator);
				assert_coordinator_argument_path(second_error, scenario);
				assert(second_error.path.data != error.path.data);
				error.path[0].name = "changed";
				if error.path.count == 2 {
					error.path[1].name = "changed";
				}

				assert_coordinator_argument_path(second_error, scenario);
				free(error.path.data,, allocator);
				free(second_error.path.data,, allocator);
				break;
			}

			close_output_probe(*probe);
			finish_coordinator_argument(test);
		}
	}

	print("X5 coordinator selector/deadline/maximum diagnostic failures/isolation/no admission/negative controls \e[92mPASS\e[0m\n");
}

retire_coordinator_argument :: (job: *Output_Interleaving, release_owner: bool) {
	fixture := job.drain.fixture;
	shutdown := job.coordinator_shutdown;
	if !shutdown.owner_token {
		ok: bool;
		ok, shutdown = Service.request_shutdown(fixture.host.service, fixture.host.session);
		assert(ok);
	}

	observation := await(fixture, shutdown);
	Service.free_observation(*observation);
	if job.coordinator_case != .WAIT_SHUTDOWN {
		release(fixture, shutdown);
	}

	slot := fixture.host.session.slot;
	generation := fixture.host.session.generation;
	if job.coordinator_case == {
		case .WORKSPACE;	#through;
		case .DRAIN_MAXIMUM;
			job.ok = Service.release(fixture.host.service, fixture.host.session);

		case .WAIT_TICKET;
			slot = job.drain.ticket.slot;
			generation = job.drain.ticket.generation;
			job.ok = Service.release(fixture.host.service, job.drain.ticket);

		case .WAIT_WAITER;
			slot = job.drain.first.slot;
			generation = job.drain.first.generation;
			job.ok = Service.release(fixture.host.service, job.drain.first);

		case .WAIT_SHUTDOWN;
			slot = shutdown.slot;
			generation = shutdown.generation;
			job.ok = Service.release(fixture.host.service, shutdown);
	}

	assert(job.ok);
	if !release_owner {
		retained, replacement := Service.retain(fixture.host.service, job.drain.world);
		assert(retained && replacement.slot == slot && replacement.generation != generation);
		job.replacement_world = replacement;
		return;
	}


	if job.coordinator_case != .WORKSPACE && job.coordinator_case != .DRAIN_MAXIMUM {
		release(fixture, fixture.host.session);
	}

	if job.coordinator_case != .WAIT_WAITER {
		release(fixture, job.drain.first);
	}

	release(fixture, job.drain.second);
	if job.coordinator_case != .WAIT_TICKET {
		release(fixture, job.drain.ticket);
	}

	release(fixture, job.drain.world);
}

test_coordinator_argument_interleavings :: (direct := false, negative_control := false) {
	for Coordinator_Argument_Case.[.WORKSPACE, .WAIT_TICKET, .WAIT_WAITER, .WAIT_SHUTDOWN, .DRAIN_MAXIMUM] {
		scenario := it;
		for Output_Action.[.REPLACE_SOURCE, .REQUEST_SHUTDOWN, .REJECT_ACTIVE_RELEASE, .OTHER_DRAIN, .RETIRE_COORDINATOR_HANDLE, .RETIRE_COORDINATOR_OWNER] {
			action := it;
			retired := action == .RETIRE_COORDINATOR_HANDLE || action == .RETIRE_COORDINATOR_OWNER;
			if negative_control && !retired {
				continue;
			}


			if scenario == .WAIT_SHUTDOWN && (action == .REPLACE_SOURCE || action == .REJECT_ACTIVE_RELEASE) {
				continue;
			}


			for bool.[false, true] {
				fail_copy := it;
				if negative_control && fail_copy {
					continue;
				}


				test := prepared_coordinator_argument(scenario);
				fixture := test.drain.fixture;
				probe := Output_Probe.{
					fail_at = (ifx fail_copy then 1),
					direct = direct,
					job = .{
						drain = test.drain,
						action = action,
						coordinator_case = scenario,
						coordinator_shutdown = test.shutdown,
					},
				};

				Service.with_lock(
					*fixture.session.gate,
					#code {
						fixture.session.faults.allow_stale_argument_error = negative_control;
					}
				);

				allocator := open_output_probe(*probe);
				error := coordinator_argument_error(test,, allocator);
				assert(probe.gate_progress && probe.job.ok && probe.allocations == 1);
				if negative_control {
					assert_coordinator_argument_path(error, scenario);
				} else if retired {
					expected_kind := Service.Handle_Kind.SESSION;
					if scenario == {
						case .WAIT_TICKET;
							expected_kind = .TICKET;

						case .WAIT_WAITER;
							expected_kind = .WAITER;

						case .WAIT_SHUTDOWN;
							expected_kind = .SHUTDOWN;
					}

					assert(error.code == .INVALID_HANDLE && error.handle_kind == expected_kind && !error.path.count);
				} else if fail_copy {
					assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED && !error.path.count);
				} else {
					assert_coordinator_argument_path(error, scenario);
				}

				if probe.job.replacement_world.owner_token {
					world_ok, replacement := Service.read_world(fixture.host.service, probe.job.replacement_world);
					assert(world_ok && Service.bytes_equal(replacement.members[0].source.bytes, xx "answer :: 42;"));
					release(fixture, probe.job.replacement_world);
				}

				free(error.path.data,, allocator);
				free_records(probe.job.records);
				close_output_probe(*probe);
				finish_coordinator_argument(
					test,
					retired_handle = action == .RETIRE_COORDINATOR_HANDLE,
					owner_released = action == .RETIRE_COORDINATOR_OWNER
				);
			}
		}
	}

	print("X3/X5 coordinator diagnostic allocation/source/shutdown/handle reuse/owner retirement (direct = %, negative control = %) \e[92mPASS\e[0m\n", direct, negative_control);
}

Retain_Backing_Case :: enum {
	ARRAYS;
	OBJECT;
	REUSE;
}

Retain_Fixture :: struct (K: Service.Handle_Kind) {
	drain: Drain_Fixture;
	source: Service.Handle(K);
	held: [..]Service.Handle(K);
}

prepared_retain :: ($K: Service.Handle_Kind, scenario: Retain_Backing_Case, held := false, acquisition := false) -> Retain_Fixture(K) {
	test := Retain_Fixture(K).{drain = prepared_drain("X3-X5-retain-backing", held = held)};
	fixture := test.drain.fixture;
	#if K == .WORLD {
		ok: bool;
		ok, test.source = Service.retain(fixture.host.service, test.drain.world);
		assert(ok);
	} else {
		if acquisition {
			ok, acquired := Service.acquire_result(fixture.host.service, test.drain.first);
			assert(ok && acquired.kind == .ACQUIRED);
			test.source = acquired.result;
		} else {
			started := query(fixture, test.drain.world, .SYNTAX_SNAPSHOT);
			assert(started.kind == .AVAILABLE);
			test.source = started.result;
		}
	}

	while true {
		room: bool;
		Service.with_lock(
			*fixture.session.gate,
			#code {
				room = !!fixture.session.registry.free_slots.count
					|| fixture.session.registry.slots.count < fixture.session.registry.slots.allocated;
			}
		);

		if !room {
			break;
		}


		ok, duplicate := Service.retain(fixture.host.service, test.source);
		assert(ok);
		array_add(*test.held, duplicate);
	}


	if scenario != .ARRAYS {
		ok, duplicate := Service.retain(fixture.host.service, test.source);
		assert(ok);
		if scenario == .REUSE {
			release(fixture, duplicate);
		} else {
			array_add(*test.held, duplicate);
		}
	}

	return test;
}

finish_retain :: (test: Retain_Fixture($K), source_released := false, owner_released := false, held := false) {
	if owner_released {
		array_free(test.held);
		assert(!test.drain.fixture.host.service.owned_allocations && !test.drain.fixture.host.service.owned_bytes);
		assert_no_owned_allocations();
		return;
	}


	for test.held {
		release(test.drain.fixture, it);
	}

	array_free(test.held);
	if !source_released {
		release(test.drain.fixture, test.source);
	}

	finish_drain(test.drain, held = held);
}

Registration_Probe :: struct {
	// Counted allocations and the one-based ordinals for failure and callback injection (zero disables either):
	allocations: s64;
	fail_at: s64;
	denial_gate: *Source_Join_Gate_Probe;
	hold_denial_gate: bool;
	job_at: s64 = 1;
	// Run the injected job on the allocating thread rather than a separate worker:
	direct: bool;
	// Exclude allocations made inside this callback or a guarded probe's callback:
	running: bool;
	guard: *Registration_Probe;
	// Optional exact-free probe whose callback allocations are excluded from preparation ordinals:
	cleanup: *Pool_Cleanup_Probe;
	// Whether the injected job completed before the allocation callback returned, and the job to run:
	gate_progress: bool;
	job: Output_Interleaving;
	// Capture shutdown registration references and the live-handle count after the job:
	track_shutdown: bool;
	shutdown_references: s64;
	shutdown_live: s64;
	// Capture waiter ledger state, optionally while holding the waiter selection:
	track_waiter: bool;
	hold_waiter_selection: bool;
	waiter_ledger: Service.Resource_Ledger;
	// Capture admissions and source references after the job; select a backing directly or by document:
	track_source: bool;
	track_source_backing: *Service.Source_Backing;
	source_active_admissions: s64;
	source_document: []u8;
	source_references: s64;
	// Optional world whose references are sampled after the job:
	track_world: *Service.World;
	world_references: s64;
	// Identity counters after the injected source or world callback:
	callback_identities: Service.Session_Identities;
	// Published operation count after the injected callback, excluding any later outer admission:
	callback_operations: s64;
	// Live world count after the callback's own lifecycle/frontier or competing admission actions:
	callback_worlds: s64;
	// Session task count after the injected callback has completed:
	callback_tasks: s64;
	// Required-ready queue count after the injected callback has completed:
	callback_ready: s64;
	// Optional-ready queue count after the injected callback has completed:
	callback_optional_ready: s64;
	// Enable the ready-queue capacity test control:
	ready_capacity_control: bool;
	// Optional query result whose references are sampled after the job:
	track_result: *Service.Query_Result;
	result_references: s64;
}

registration_allocation_probe :: (size: s64, data: *void) -> bool {
	probe := data.(*Registration_Probe);
	if probe.running || (probe.guard && probe.guard.running) || (probe.cleanup && cleanup_callback_running(probe.cleanup)) {
		return true;
	}


	probe.allocations += 1;
	cleanup_order := context.source_cleanup_order;
	if cleanup_order {
		Service.with_lock(
			*allocation_ledger.gate,
			#code {
				if probe.allocations < probe.fail_at {
					assert(!cleanup_order.pending_size);
					cleanup_order.pending_size = size + size_of(Service.Owned_Allocation);
				}
				if probe.allocations == probe.fail_at {
					assert(cleanup_order.count == probe.fail_at - 1 && !cleanup_order.freed && !cleanup_order.pending_size);
				}
				if probe.allocations == probe.fail_at + 1 {
					assert(cleanup_order.freed == cleanup_order.count, "Partial source backing still live at first retry (ordinal %).", probe.fail_at);
					cleanup_order.retried = true;
				}
			}
		);
	}

	if probe.allocations == probe.job_at && probe.job.action != .NONE {
		push_allocator(context.default_allocator);

		probe.running = true;
		thread := Thread.{data = *probe.job};
		if probe.direct {
			output_interleaving_job(*thread);
			probe.gate_progress = true;
		} else {
			assert(thread_init(*thread, output_interleaving_job));
			thread_start(*thread);
			probe.gate_progress = thread_is_done(*thread, 10_000);
			assert(probe.gate_progress, "\e[91mRegistration backing allocation held the state gate.\e[0m");
			thread_deinit(*thread);
		}

		if probe.track_source {
			session := probe.job.drain.fixture.session;
			Service.with_lock(
				*session.gate,
				#code {
					probe.waiter_ledger = session.ledger;
					probe.callback_identities = session.identities;
					probe.callback_operations = session.operations.count;
					probe.callback_worlds = session.worlds.count;
					probe.callback_tasks = session.tasks.count;
					probe.callback_ready = session.ready.count;
					probe.callback_optional_ready = session.optional_ready.count;
					probe.source_active_admissions = session.active_admissions;
					if probe.track_source_backing {
						probe.source_references = probe.track_source_backing.references;
					}

					if probe.source_document.count {
						state := Service.find_document(session.provider, probe.source_document);
						assert(state && state.has_overlay && state.overlay.source);
						probe.source_references = state.overlay.source.references;
					}
				}
			);
		}

		if probe.track_shutdown && probe.job.action != .RETIRE_RETAIN_OWNER {
			session := probe.job.drain.fixture.session;
			Service.with_lock(
				*session.gate,
				#code {
					probe.shutdown_references = session.shutdown.registrations;
					probe.shutdown_live = session.ledger.live[Service.Limit_Name.LIVE_HANDLES];
				}
			);
		}

		if probe.track_result {
			session := probe.job.drain.fixture.session;
			Service.with_lock(
				*session.gate,
				#code {
					probe.result_references = probe.track_result.references;
				}
			);
		}

		if probe.track_world {
			session := probe.job.drain.fixture.session;
			Service.with_lock(
				*session.gate,
				#code {
					probe.world_references = probe.track_world.references;
					probe.callback_identities = session.identities;
				}
			);
		}

		if probe.track_waiter && probe.job.action != .RETIRE_RETAIN_OWNER {
			session := probe.job.drain.fixture.session;
			if probe.hold_waiter_selection {
				Service.arm_pause(session, .SELECTED);
			}

			Service.with_lock(
				*session.gate,
				#code {
					probe.waiter_ledger = session.ledger;
				}
			);
		}

		probe.running = false;
	}

	if probe.denial_gate && probe.allocations == probe.fail_at {
		hook := ifx probe.hold_denial_gate
			then probe_source_candidate_with_gate_held
			else reject_source_join_after_gate_probe;
		return hook(size, probe.denial_gate);
	}


	return probe.allocations != probe.fail_at;
}

test_retain_backing_failures :: ($K: Service.Handle_Kind, acquisition := false) {
	for Retain_Backing_Case.[.ARRAYS, .OBJECT, .REUSE] {
		scenario := it;
		allocation_count := ifx scenario == .ARRAYS
			then 3
			else ifx scenario == .OBJECT
				then 1
				else 0;

		for 1..allocation_count + 1 {
			fail_at := it;
			test := prepared_retain(K, scenario, acquisition = acquisition);
			fixture := test.drain.fixture;
			session := fixture.session;
			probe := Registration_Probe.{fail_at = fail_at};
			before: Service.Resource_Ledger;
			before_slots: []Service.Registration_Slot;
			before_registrations: s64;
			before_free: s64;
			before_references: s64;
			before_identities: Service.Session_Identities;
			Service.with_lock(
				*session.gate,
				#code {
					before = session.ledger;
					before_identities = session.identities;
					before_slots = array_copy(session.registry.slots);
					before_registrations = session.registrations.count;
					before_free = session.registry.free_slots.count;
					#if K == .WORLD {
						before_references = session.registrations[test.source.slot].world.references;
					} else {
						before_references = session.registrations[test.source.slot].result.references;
					}

					session.faults.registration_allocation_hook = registration_allocation_probe;
					session.faults.registration_allocation_data = *probe;
				}
			);

			ok, duplicate, error := register_retain_fixture(test, acquisition);
			assert(probe.allocations == min(fail_at, allocation_count));
			Service.with_lock(
				*session.gate,
				#code {
					session.faults.registration_allocation_hook = null;
					session.faults.registration_allocation_data = null;
					assert(!session.registry.slots[session.shutdown_registration.slot].live);
					if fail_at <= allocation_count {
						assert(!ok && !duplicate.owner_token && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
						assert(session.registry.slots.count == before_slots.count && session.registrations.count == before_registrations);
						assert(session.registry.free_slots.count == before_free);
						for before_slots {
							current := session.registry.slots[it_index];
							assert(current.generation == it.generation && current.kind == it.kind && current.live == it.live && current.retired == it.retired);
						}

						for before.live {
							assert(session.ledger.live[it_index] == it && session.ledger.reserved[it_index] == before.reserved[it_index]);
						}
					} else {
						assert(ok && duplicate.owner_service == test.source.owner_service && duplicate.owner_token == test.source.owner_token);
						assert(Service.handle_is_live(*session.registry, duplicate));
						assert(session.ledger.live[Service.Limit_Name.LIVE_HANDLES] == before.live[Service.Limit_Name.LIVE_HANDLES] + 1);
						if scenario == .REUSE {
							assert(duplicate.slot < xx before_slots.count && duplicate.generation == before_slots[duplicate.slot].generation + 1);
						} else {
							assert(duplicate.slot == xx before_slots.count && duplicate.generation == 1);
						}
					}

					#if K == .WORLD {
						assert(session.registrations[test.source.slot].world.references == before_references + (ifx ok then 1));
					} else {
						assert(session.registrations[test.source.slot].result.references == before_references + (ifx ok then 1));
					}

					if acquisition {
						assert(session.registrations[test.drain.first.slot].terminal);
						assert(session.registrations[test.drain.first.slot].observation.query.kind == .AVAILABLE);
						assert(session.identities.operation_counter.next == before_identities.operation_counter.next);
						assert(session.identities.world_counter.next == before_identities.world_counter.next);
						assert(session.identities.result_counter.next == before_identities.result_counter.next);
					}
				}
			);

			if ok {
				release(fixture, duplicate);
			}

			free(before_slots.data);
			finish_retain(test);
		}
	}

	print(
		"X5 registration array/object failure/reuse/generation/charge/reference atomicity (kind = %, result acquisition = %) \e[92mPASS\e[0m\n",
		K,
		acquisition
	);
}

register_retain_fixture :: (test: Retain_Fixture($K), acquisition: bool) -> (ok: bool, handle: Service.Handle(K), error: Service.Operation_Error) {
	#if K == .RESULT {
		if acquisition {
			ok, acquired, error := Service.acquire_result(test.drain.fixture.host.service, test.drain.first);
			return ok, acquired.result, error;
		}
	}


	ok, handle, error := Service.retain(test.drain.fixture.host.service, test.source);
	return ok, handle, error;
}

query_immediate_fixture :: (test: Retain_Fixture(.WORLD), kind: Service.Query_Kind) -> (ok: bool, started: Service.Query_Start, error: Service.Operation_Error) {
	ok, started, error := Service.query(
		test.drain.fixture.host.service,
		.{
			version = Service.INTERFACE_VERSION,
			world = test.source,
			document = Service.harness_document(test.drain.fixture.host, "a.jai"),
			kind = kind,
		}
	);

	return ok, started, error;
}

assert_immediate_result :: (fixture: Fixture, handle: Service.Handle(.RESULT), world: *Service.World, kind: Service.Query_Kind, token: u64) {
	ok, description := Service.read_result(fixture.host.service, handle);
	assert(ok && description.kind == kind);
	assert(Service.bytes_equal(description.world_identity.([]u8), world.identity.([]u8)));
	token_bytes := Service.little_endian(token, 8);
	expected := Service.make_key("result", fixture.host.session_identity.([]u8), token_bytes);
	assert(Service.bytes_equal(description.result_identity.([]u8), expected));
	free(token_bytes.data);
	free(expected.data);
}

test_immediate_result_failures :: () {
	for Service.Query_Kind.[.SYNTAX_SNAPSHOT, .SYNTAX_DIAGNOSTICS, .SYNTAX_DECLARATION_INDEX] {
		kind := it;
		for Retain_Backing_Case.[.ARRAYS, .OBJECT, .REUSE] {
			scenario := it;
			allocation_count := ifx scenario == .ARRAYS
				then 5
				else ifx scenario == .OBJECT
					then 3
					else 2;

			for 1..allocation_count + 1 {
				fail_at := it;
				test := prepared_retain(.WORLD, scenario);
				fixture := test.drain.fixture;
				before: Service.Resource_Ledger;
				identities: Service.Session_Identities;
				slots: []Service.Registration_Slot;
				free_count: s64;
				registrations: s64;
				world: *Service.World;
				references: s64;
				probe := Registration_Probe.{fail_at = fail_at};
				Service.with_lock(
					*fixture.session.gate,
					#code {
						before = fixture.session.ledger;
						identities = fixture.session.identities;
						slots = array_copy(fixture.session.registry.slots);
						free_count = fixture.session.registry.free_slots.count;
						registrations = fixture.session.registrations.count;
						world = fixture.session.registrations[test.source.slot].world;
						references = world.references;
						fixture.session.faults.registration_allocation_hook = registration_allocation_probe;
						fixture.session.faults.registration_allocation_data = *probe;
					}
				);

				ok, started, error := query_immediate_fixture(test, kind);
				assert(probe.allocations == min(fail_at, allocation_count));
				Service.with_lock(
					*fixture.session.gate,
					#code {
						fixture.session.faults.registration_allocation_hook = null;
						fixture.session.faults.registration_allocation_data = null;
						if fail_at <= allocation_count {
							assert(!ok && !started.result.owner_token && !started.waiter.owner_token);
							assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
							assert(fixture.session.registry.slots.count == slots.count && fixture.session.registry.free_slots.count == free_count);
							if fail_at <= allocation_count - 2 {
								assert(fixture.session.registrations.count == registrations);
							}

							for slots {
								current := fixture.session.registry.slots[it_index];
								assert(current.generation == it.generation && current.kind == it.kind && current.live == it.live && current.retired == it.retired);
							}
						} else {
							assert(ok && started.kind == .AVAILABLE && Service.handle_is_live(*fixture.session.registry, started.result));
							assert(fixture.session.registrations[started.result.slot].result.references == 1);
							if scenario == .REUSE {
								assert(started.result.slot < xx slots.count && started.result.generation == slots[started.result.slot].generation + 1);
							} else {
								assert(started.result.slot == xx slots.count && started.result.generation == 1);
							}
						}

						for before.live {
							amount := ifx it_index == Service.Limit_Name.LIVE_HANDLES.(s64)
								then xx ok
								else 0;

							assert(fixture.session.ledger.live[it_index] == it + amount);
							assert(fixture.session.ledger.reserved[it_index] == before.reserved[it_index]);
						}

						assert(world.references == references + (ifx ok then 1 else 0));
						assert(fixture.session.identities.operation_counter.next == identities.operation_counter.next + xx ok);
						assert(fixture.session.identities.result_counter.next == identities.result_counter.next + xx ok);
						assert(fixture.session.identities.world_counter.next == identities.world_counter.next);
					}
				);

				if ok {
					assert_immediate_result(fixture, started.result, world, kind, identities.result_counter.next);
					release(fixture, started.result);
				}

				free(slots.data);
				finish_retain(test);
			}
		}
	}

	print("X5 immediate result all kinds/registration/object/identity/reuse failure/ledger/reference/generation/counter/canonical identity atomicity \e[92mPASS\e[0m\n");
}

test_immediate_result_limits :: () {
	for 0..2 {
		scenario := it;
		test := prepared_retain(.WORLD, .ARRAYS);
		fixture := test.drain.fixture;
		before: Service.Resource_Ledger;
		identities: Service.Session_Identities;
		probe := Registration_Probe.{};
		world: *Service.World;
		references: s64;
		Service.with_lock(
			*fixture.session.gate,
			#code {
				before = fixture.session.ledger;
				identities = fixture.session.identities;
				world = fixture.session.registrations[test.source.slot].world;
				references = world.references;
				fixture.session.faults.registration_allocation_hook = registration_allocation_probe;
				fixture.session.faults.registration_allocation_data = *probe;
				if scenario == {
					case 0;
						fixture.session.ledger.limits.values[Service.Limit_Name.LIVE_HANDLES] = before.live[Service.Limit_Name.LIVE_HANDLES] + before.reserved[Service.Limit_Name.LIVE_HANDLES];
					case 1;
						fixture.session.identities.operation_counter.next = Service.U64_MAX;
					case 2;
						fixture.session.identities.result_counter.next = Service.U64_MAX;
				}
			}
		);

		ok, started, error := query_immediate_fixture(test, .SYNTAX_SNAPSHOT);
		assert(!ok && !started.result.owner_token && !started.waiter.owner_token && !probe.allocations);
		assert(error.code == .ADMISSION_DENIED);
		if scenario == 0 {
			assert(error.admission.kind == .LIMIT && error.admission.limit == .LIVE_HANDLES);
		} else {
			assert(error.admission.kind == .RESOURCE_EXHAUSTED);
		}

		Service.with_lock(
			*fixture.session.gate,
			#code {
				assert(world.references == references);
				assert(fixture.session.identities.operation_counter.next == (ifx scenario == 1 then Service.U64_MAX else identities.operation_counter.next));
				assert(fixture.session.identities.result_counter.next == (ifx scenario == 2 then Service.U64_MAX else identities.result_counter.next));
				for before.live {
					assert(fixture.session.ledger.live[it_index] == it && fixture.session.ledger.reserved[it_index] == before.reserved[it_index]);
				}

				fixture.session.ledger.limits = before.limits;
				fixture.session.identities = identities;
				fixture.session.faults.registration_allocation_hook = null;
				fixture.session.faults.registration_allocation_data = null;
			}
		);

		finish_retain(test);
	}

	print("X5 immediate result handle quota/operation-result counter exhaustion/no allocation/no admission \e[92mPASS\e[0m\n");
}

test_immediate_result_interleavings :: (direct := false, negative_control := false) {
	for Output_Action.[
		.OTHER_DRAIN,
		.REQUEST_SHUTDOWN,
		.REPLACE_SOURCE,
		.FILL_REGISTRATION_CAPACITY,
		.TAKE_RETAIN_CAPACITY,
		.ISSUE_COMPETING_RESULT,
		.EXHAUST_RESULT_COUNTER,
		.RELEASE_QUERY_WORLD,
		.RETIRE_IMMEDIATE_WORLD,
		.RETIRE_RETAIN_OWNER,
	] {
		action := it;
		if negative_control && action != .RELEASE_QUERY_WORLD {
			continue;
		}


		for s64.[1, 4, 5] {
			job_at := it;
			for 0..8 {
				fail_at := it;
				if fail_at && fail_at < job_at || negative_control && fail_at {
					continue;
				}


				test := prepared_retain(.WORLD, .ARRAYS);
				fixture := test.drain.fixture;
				probe := Registration_Probe.{
					fail_at = fail_at,
					job_at = job_at,
					direct = direct,
					track_waiter = true,
					job = .{drain = test.drain, action = action},
				};

				if action == .RELEASE_QUERY_WORLD {
					probe.job.drain.world = test.source;
					probe.job.surviving_world = test.drain.world;
				}

				if action == .RETIRE_RETAIN_OWNER || action == .RETIRE_IMMEDIATE_WORLD {
					array_add(*test.held, test.source);
					probe.job.retained_worlds = test.held;
				}

				world_identity: []u8;
				Service.with_lock(
					*fixture.session.gate,
					#code {
						probe.track_world = fixture.session.registrations[test.source.slot].world;
						world_identity = array_copy(probe.track_world.identity.([]u8));
						fixture.session.faults.registration_allocation_hook = registration_allocation_probe;
						fixture.session.faults.registration_allocation_data = *probe;
						fixture.session.faults.allow_stale_immediate_result = negative_control;
					}
				);

				ok, started, error := query_immediate_fixture(test, .SYNTAX_SNAPSHOT);
				assert(probe.gate_progress && probe.job.ok && probe.allocations >= job_at);
				retired := action == .RELEASE_QUERY_WORLD || action == .RETIRE_IMMEDIATE_WORLD || action == .RETIRE_RETAIN_OWNER;
				if retired && !negative_control {
					assert(!ok && !started.result.owner_token && error.code == .INVALID_HANDLE && error.handle_kind == .WORLD);
				} else if negative_control {
					assert(ok && started.kind == .AVAILABLE, "\e[91mStale immediate-world negative control was not detected.\e[0m");
				} else if fail_at && fail_at <= probe.allocations {
					assert(!ok && !started.result.owner_token && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
				} else if action == .REQUEST_SHUTDOWN {
					assert(!ok && !started.result.owner_token && error.code == .SERVICE_CLOSED);
				} else if action == .TAKE_RETAIN_CAPACITY {
					assert(!ok && !started.result.owner_token && error.code == .ADMISSION_DENIED && error.admission.kind == .LIMIT && error.admission.limit == .LIVE_HANDLES);
				} else if action == .EXHAUST_RESULT_COUNTER {
					assert(!ok && !started.result.owner_token && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
				} else {
					assert(ok && started.kind == .AVAILABLE);
					if action == .FILL_REGISTRATION_CAPACITY {
						assert(probe.allocations == 8);
					}
				}

				if action == .RETIRE_RETAIN_OWNER {
					assert(probe.world_references == 1);
					last_allocation := ifx job_at == 1
						then 3
						else 5;

					assert(probe.allocations == (ifx fail_at && fail_at <= last_allocation then fail_at else last_allocation));
				} else {
					Service.with_lock(
						*fixture.session.gate,
						#code {
							fixture.session.faults.registration_allocation_hook = null;
							fixture.session.faults.registration_allocation_data = null;
							fixture.session.faults.allow_stale_immediate_result = false;
							for probe.waiter_ledger.live {
								amount := ifx it_index == Service.Limit_Name.LIVE_HANDLES.(s64)
									then xx ok
									else 0;

								assert(fixture.session.ledger.live[it_index] == it + amount);
								expected_reserved := probe.waiter_ledger.reserved[it_index];
								if (
									action == .REQUEST_SHUTDOWN
									&& it_index == Service.Limit_Name.IN_FLIGHT_OPERATIONS.(s64)
									&& fixture.session.lifecycle == .STOPPED
								) {
									expected_reserved = 0;
								}

								assert(fixture.session.ledger.reserved[it_index] == expected_reserved);
							}

							assert(fixture.session.identities.operation_counter.next == probe.callback_identities.operation_counter.next + xx ok);
							assert(fixture.session.identities.result_counter.next == probe.callback_identities.result_counter.next + xx ok);
							assert(fixture.session.identities.world_counter.next == probe.callback_identities.world_counter.next);
							if action == .RETIRE_IMMEDIATE_WORLD {
								assert(probe.world_references == 1);
								for fixture.session.worlds {
									assert(!Service.bytes_equal(it.identity.([]u8), world_identity));
								}
							} else {
								assert(probe.track_world.references == probe.world_references - (ifx ok then 0 else 1));
							}
						}
					);
				}

				if ok {
					assert_immediate_result(fixture, started.result, probe.track_world, .SYNTAX_SNAPSHOT, probe.callback_identities.result_counter.next);
					release(fixture, started.result);
				}

				if probe.job.replacement.owner_token {
					read_ok := Service.read_result(fixture.host.service, probe.job.replacement);
					assert(read_ok);
					release(fixture, probe.job.replacement);
				}

				if probe.job.replacement_world.owner_token {
					read_ok := Service.read_world(fixture.host.service, probe.job.replacement_world);
					assert(read_ok);
					release(fixture, probe.job.replacement_world);
				}

				for probe.job.competing_worlds {
					read_ok := Service.read_world(fixture.host.service, it);
					assert(read_ok);
					release(fixture, it);
				}

				array_free(probe.job.competing_worlds);
				free_records(probe.job.records);
				free(world_identity.data);
				if action == .RETIRE_IMMEDIATE_WORLD {
					array_free(test.held);
					close(fixture);
				} else {
					finish_retain(
						test,
						source_released = action == .RELEASE_QUERY_WORLD,
						owner_released = action == .RETIRE_RETAIN_OWNER
					);
				}
			}
		}
	}

	print(
		#run join(
			"X3/X5 immediate result registration/object/identity callbacks/shutdown/frontier/retry/quota/competing",
			" counter/source reuse/last reference/owner retirement (direct = %, negative control = %) \e[92mPASS\e[0m\n"
		),
		direct,
		negative_control
	);
}

test_immediate_result_failure_control :: () {
	for 1..5 {
		fail_at := it;
		test := prepared_retain(.WORLD, .ARRAYS);
		fixture := test.drain.fixture;
		probe := Registration_Probe.{fail_at = fail_at};
		Service.with_lock(
			*fixture.session.gate,
			#code {
				fixture.session.faults.registration_allocation_hook = registration_allocation_probe;
				fixture.session.faults.registration_allocation_data = *probe;
				fixture.session.faults.retry_failed_immediate_result = true;
			}
		);

		ok, started := query_immediate_fixture(test, .SYNTAX_SNAPSHOT);
		expected_allocations := ifx fail_at <= 3
			then 5 + fail_at
			else fail_at + 2;

		assert(ok && started.kind == .AVAILABLE && probe.allocations == expected_allocations, "\e[91mFailed immediate result admission negative control was not detected.\e[0m");
		Service.with_lock(
			*fixture.session.gate,
			#code {
				fixture.session.faults.registration_allocation_hook = null;
				fixture.session.faults.registration_allocation_data = null;
				fixture.session.faults.retry_failed_immediate_result = false;
			}
		);

		release(fixture, started.result);
		finish_retain(test);
	}

	print("X5 immediate result registration/object/identity failed-admission negative controls \e[92mPASS\e[0m\n");
}

test_immediate_result_last_token :: () {
	test := prepared_retain(.WORLD, .REUSE);
	fixture := test.drain.fixture;
	probe := Registration_Probe.{};
	world: *Service.World;
	operation_token: u64;
	Service.with_lock(
		*fixture.session.gate,
		#code {
			world = fixture.session.registrations[test.source.slot].world;
			operation_token = fixture.session.identities.operation_counter.next;
			fixture.session.identities.result_counter.next = Service.U64_MAX - 1;
			fixture.session.faults.registration_allocation_hook = registration_allocation_probe;
			fixture.session.faults.registration_allocation_data = *probe;
		}
	);

	ok, started := query_immediate_fixture(test, .SYNTAX_SNAPSHOT);
	assert(ok && started.kind == .AVAILABLE && probe.allocations == 2);
	assert_immediate_result(fixture, started.result, world, .SYNTAX_SNAPSHOT, Service.U64_MAX - 1);
	second_ok, second, error := query_immediate_fixture(test, .SYNTAX_SNAPSHOT);
	assert(!second_ok && !second.result.owner_token && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED && probe.allocations == 2);
	Service.with_lock(
		*fixture.session.gate,
		#code {
			assert(fixture.session.identities.result_counter.next == Service.U64_MAX);
			assert(fixture.session.identities.operation_counter.next == operation_token + 1);
			fixture.session.faults.registration_allocation_hook = null;
			fixture.session.faults.registration_allocation_data = null;
		}
	);

	release(fixture, started.result);
	finish_retain(test);
	print("X5 immediate result last-token canonical identity/retired counter/no wrap/no second operation admission \e[92mPASS\e[0m\n");
}

test_result_registration_interleavings :: (direct := false, negative_control := false) {
	for Output_Action.[
		.OTHER_DRAIN,
		.REQUEST_SHUTDOWN,
		.REPLACE_SOURCE,
		.FILL_REGISTRATION_CAPACITY,
		.TAKE_RETAIN_CAPACITY,
		.RELEASE_WAITER,
		.RETIRE_SELECTED_RESULT,
		.RETIRE_RETAIN_OWNER,
	] {
		action := it;
		if negative_control && action != .RELEASE_WAITER {
			continue;
		}


		for s64.[0, 1, 2, 3, 4, 5, 6] {
			fail_at := it;
			if negative_control && fail_at {
				continue;
			}


			test := prepared_retain(.RESULT, .ARRAYS);
			fixture := test.drain.fixture;
			probe := Registration_Probe.{
				fail_at = fail_at,
				direct = direct,
				track_waiter = true,
				job = .{drain = test.drain, action = action},
			};

			if action == .RETIRE_RETAIN_OWNER {
				array_add(*test.held, test.source);
				probe.job.retained_results = test.held;
			}

			Service.with_lock(
				*fixture.session.gate,
				#code {
					probe.track_result = fixture.session.registrations[test.drain.first.slot].operation.query_data.result;
					probe.track_world = probe.track_result.world;
					fixture.session.faults.registration_allocation_hook = registration_allocation_probe;
					fixture.session.faults.registration_allocation_data = *probe;
					fixture.session.faults.allow_stale_result_registration = negative_control;
				}
			);

			ok, acquired, error := Service.acquire_result(fixture.host.service, test.drain.first);
			assert(probe.gate_progress && probe.job.ok && probe.allocations);
			retired := action == .RELEASE_WAITER || action == .RETIRE_SELECTED_RESULT || action == .RETIRE_RETAIN_OWNER;
			if retired && !negative_control {
				assert(!ok && !acquired.result.owner_token && error.code == .INVALID_HANDLE && error.handle_kind == .WAITER);
			} else if negative_control {
				assert(ok && acquired.kind == .ACQUIRED, "\e[91mStale result-selector negative control was not detected.\e[0m");
			} else if fail_at && fail_at <= probe.allocations {
				assert(!ok && !acquired.result.owner_token && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
			} else if action == .TAKE_RETAIN_CAPACITY {
				assert(!ok && !acquired.result.owner_token && error.code == .ADMISSION_DENIED && error.admission.kind == .LIMIT && error.admission.limit == .LIVE_HANDLES);
			} else {
				assert(ok && acquired.kind == .ACQUIRED);
				if action == .FILL_REGISTRATION_CAPACITY {
					assert(probe.allocations == 6);
				}
			}

			if action == .RETIRE_RETAIN_OWNER {
				assert(probe.result_references == 1);
				assert(probe.allocations == (ifx fail_at && fail_at <= 3 then fail_at else 3));
			} else {
				Service.with_lock(
					*fixture.session.gate,
					#code {
						fixture.session.faults.registration_allocation_hook = null;
						fixture.session.faults.registration_allocation_data = null;
						fixture.session.faults.allow_stale_result_registration = false;
						for probe.waiter_ledger.live {
							amount := ifx it_index == Service.Limit_Name.LIVE_HANDLES.(s64)
								then xx ok
								else 0;

							assert(fixture.session.ledger.live[it_index] == it + amount);
							expected_reserved := probe.waiter_ledger.reserved[it_index];
							if (
								action == .REQUEST_SHUTDOWN
								&& it_index == Service.Limit_Name.IN_FLIGHT_OPERATIONS.(s64)
								&& fixture.session.lifecycle == .STOPPED
							) {
								expected_reserved = 0;
							}

							assert(fixture.session.ledger.reserved[it_index] == expected_reserved);
						}

						if action == .RETIRE_SELECTED_RESULT {
							assert(probe.result_references == 1);
							assert(probe.track_world.references == probe.world_references - 1);
						} else {
							assert(probe.track_result.references == probe.result_references - (ifx ok then 0 else 1));
						}

						if ok {
							assert(fixture.session.registrations[acquired.result.slot].result == probe.track_result);
						}
					}
				);
			}

			if ok {
				read_ok := Service.read_result(fixture.host.service, acquired.result);
				assert(read_ok);
				release(fixture, acquired.result);
			}

			if probe.job.replacement.owner_token {
				assert(probe.job.replacement.slot == test.drain.first.slot && probe.job.replacement.generation != test.drain.first.generation);
				read_ok := Service.read_result(fixture.host.service, probe.job.replacement);
				assert(read_ok);
				release(fixture, probe.job.replacement);
			}

			for probe.job.competing_worlds {
				read_ok := Service.read_world(fixture.host.service, it);
				assert(read_ok);
				release(fixture, it);
			}

			array_free(probe.job.competing_worlds);
			free_records(probe.job.records);
			if action == .RETIRE_SELECTED_RESULT {
				for test.held {
					release(fixture, it);
				}

				array_free(test.held);
				release(fixture, test.source);
				release(fixture, test.drain.world);
				release(fixture, test.drain.ticket);
				close(fixture);
			} else if action == .RELEASE_WAITER {
				for test.held {
					release(fixture, it);
				}

				array_free(test.held);
				release(fixture, test.source);
				finish_drain(test.drain, first_released = true);
			} else {
				finish_retain(test, owner_released = action == .RETIRE_RETAIN_OWNER);
			}
		}
	}

	print(
		"X3/X5 successful result registration shutdown/replacement/retry/quota/waiter reuse/last reference/owner retirement (direct = %, negative control = %) \e[92mPASS\e[0m\n",
		direct,
		negative_control
	);
}

test_result_registration_quota_and_control :: (negative_control := false) {
	test := prepared_retain(.RESULT, .ARRAYS, acquisition = true);
	fixture := test.drain.fixture;
	probe := Registration_Probe.{fail_at = 1};
	before: Service.Resource_Ledger;
	before_references: s64;
	Service.with_lock(
		*fixture.session.gate,
		#code {
			before = fixture.session.ledger;
			before_references = fixture.session.registrations[test.source.slot].result.references;
			fixture.session.faults.registration_allocation_hook = registration_allocation_probe;
			fixture.session.faults.registration_allocation_data = *probe;
			fixture.session.faults.retry_failed_result_registration = negative_control;
			if !negative_control {
				fixture.session.ledger.limits.values[Service.Limit_Name.LIVE_HANDLES] = before.live[Service.Limit_Name.LIVE_HANDLES] + before.reserved[Service.Limit_Name.LIVE_HANDLES];
			}
		}
	);

	ok, acquired, error := Service.acquire_result(fixture.host.service, test.drain.first);
	if negative_control {
		assert(ok && acquired.kind == .ACQUIRED && probe.allocations == 4, "\e[91mFailed result registration admission negative control was not detected.\e[0m");
	} else {
		assert(!ok && !acquired.result.owner_token && error.code == .ADMISSION_DENIED && error.admission.kind == .LIMIT && error.admission.limit == .LIVE_HANDLES);
		assert(!probe.allocations);
	}

	Service.with_lock(
		*fixture.session.gate,
		#code {
			fixture.session.faults.registration_allocation_hook = null;
			fixture.session.faults.registration_allocation_data = null;
			fixture.session.faults.retry_failed_result_registration = false;
			fixture.session.ledger.limits = before.limits;
			assert(fixture.session.registrations[test.source.slot].result.references == before_references + (ifx ok then 1 else 0));
			for before.live {
				amount := ifx it_index == Service.Limit_Name.LIVE_HANDLES.(s64)
					then xx ok
					else 0;

				assert(fixture.session.ledger.live[it_index] == it + amount);
				assert(fixture.session.ledger.reserved[it_index] == before.reserved[it_index]);
			}
		}
	);

	if ok {
		release(fixture, acquired.result);
	}

	finish_retain(test);
	print("X5 successful result registration quota/failed-admission control (negative control = %) \e[92mPASS\e[0m\n", negative_control);
}

test_retain_backing_interleavings :: ($K: Service.Handle_Kind, direct := false, negative_control := false) {
	for Output_Action.[
		.REPLACE_SOURCE,
		.REQUEST_SHUTDOWN,
		.REJECT_ACTIVE_RELEASE,
		.OTHER_DRAIN,
		.RELEASE_QUERY_WORLD,
		.FILL_REGISTRATION_CAPACITY,
		.TAKE_RETAIN_CAPACITY,
		.RETIRE_RETAIN_OWNER,
	] {
		action := it;
		if negative_control && action != .RELEASE_QUERY_WORLD {
			continue;
		}


		for s64.[0, 1, 2, 3, 4, 5, 6] {
			fail_at := it;
			if negative_control && fail_at {
				continue;
			}


			test := prepared_retain(K, .ARRAYS);
			fixture := test.drain.fixture;
			probe := Registration_Probe.{
				fail_at = fail_at,
				direct = direct,
				job = .{drain = test.drain, action = action},
			};

			if action == .RELEASE_QUERY_WORLD {
				retained, survivor := Service.retain(fixture.host.service, test.source);
				assert(retained);
				array_add(*test.held, survivor);
				#if K == .WORLD {
					probe.job.drain.world = test.source;
					probe.job.surviving_world = survivor;
				} else {
					probe.job.action = .RELEASE_ACCESS_RESULT;
					probe.job.access_result = test.source;
					probe.job.surviving_result = survivor;
				}
			}

			if action == .RETIRE_RETAIN_OWNER {
				array_add(*test.held, test.source);
				#if K == .WORLD {
					probe.job.retained_worlds = test.held;
				} else {
					probe.job.retained_results = test.held;
				}
			}

			Service.with_lock(
				*fixture.session.gate,
				#code {
					fixture.session.faults.registration_allocation_hook = registration_allocation_probe;
					fixture.session.faults.registration_allocation_data = *probe;
					fixture.session.faults.allow_stale_retain_registration = negative_control;
				}
			);

			ok, duplicate, error := Service.retain(fixture.host.service, test.source);
			assert(probe.gate_progress && probe.job.ok && probe.allocations);
			if action != .RETIRE_RETAIN_OWNER {
				Service.with_lock(
					*fixture.session.gate,
					#code {
						fixture.session.faults.registration_allocation_hook = null;
						fixture.session.faults.registration_allocation_data = null;
					}
				);
			}

			if action == .RELEASE_QUERY_WORLD {
				if negative_control {
					assert(ok, "\e[91mStale retained-source negative control was not detected.\e[0m");
					release(fixture, duplicate);
				} else {
					assert(!ok && !duplicate.owner_token && error.code == .INVALID_HANDLE && error.handle_kind == K);
				}
				#if K == .WORLD {
					read_ok := Service.read_world(fixture.host.service, probe.job.replacement_world);
					assert(read_ok);
					release(fixture, probe.job.replacement_world);
				} else {
					read_ok := Service.read_result(fixture.host.service, probe.job.replacement);
					assert(read_ok);
					release(fixture, probe.job.replacement);
				}
			} else if action == .RETIRE_RETAIN_OWNER {
				assert(!ok && !duplicate.owner_token && error.code == .INVALID_HANDLE && error.handle_kind == K);
				assert(probe.allocations == (ifx fail_at && fail_at <= 3 then fail_at else 3));
			} else if fail_at && fail_at <= probe.allocations {
				assert(!ok && !duplicate.owner_token && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
			} else if action == .TAKE_RETAIN_CAPACITY {
				assert(!ok && !duplicate.owner_token && error.code == .ADMISSION_DENIED && error.admission.kind == .LIMIT && error.admission.limit == .LIVE_HANDLES);
			} else {
				assert(ok);
				if action == .FILL_REGISTRATION_CAPACITY {
					assert(probe.allocations >= 6);
				}

				release(fixture, duplicate);
			}

			for probe.job.competing_worlds {
				read_ok, borrowed := Service.read_world(fixture.host.service, it);
				assert(read_ok && Service.bytes_equal(borrowed.members[0].source.bytes, xx "answer :: 42;"));
				release(fixture, it);
			}

			array_free(probe.job.competing_worlds);
			free_records(probe.job.records);
			finish_retain(
				test,
				source_released = action == .RELEASE_QUERY_WORLD,
				owner_released = action == .RETIRE_RETAIN_OWNER
			);
		}
	}

	print(
		"X3/X5 retain registration allocation/source/shutdown/drain/reuse/capacity/retirement (kind = %, direct = %, negative control = %) \e[92mPASS\e[0m\n",
		K,
		direct,
		negative_control
	);
}

Waiter_Admission_Fixture :: struct ($K: Service.Handle_Kind) {
	retained: Retain_Fixture(.WORLD);
	source: Service.Handle(K);
}

prepared_waiter_admission :: ($K: Service.Handle_Kind, scenario: Retain_Backing_Case) -> Waiter_Admission_Fixture(K) {
	#assert K == .TICKET || K == .WORLD;
	test := Waiter_Admission_Fixture(K).{retained = prepared_retain(.WORLD, .ARRAYS, held = true)};
	fixture := test.retained.drain.fixture;
	#if K == .TICKET {
		test.source = submit(fixture, "answer :: 43;");
	} else {
		test.source = test.retained.source;
	}

	while true {
		room: bool;
		Service.with_lock(
			*fixture.session.gate,
			#code {
				room = !!fixture.session.registry.free_slots.count
					|| fixture.session.registry.slots.count < fixture.session.registry.slots.allocated;
			}
		);

		if !room {
			break;
		}


		ok, duplicate := Service.retain(fixture.host.service, test.retained.source);
		assert(ok);
		array_add(*test.retained.held, duplicate);
	}

	if scenario != .ARRAYS {
		ok, duplicate := Service.retain(fixture.host.service, test.retained.source);
		assert(ok);
		if scenario == .REUSE {
			release(fixture, duplicate);
		} else {
			array_add(*test.retained.held, duplicate);
		}
	}

	return test;
}

admit_test_waiter :: (test: Waiter_Admission_Fixture($K)) -> bool, Service.Handle(.WAITER), Service.Operation_Error, bool {
	fixture := test.retained.drain.fixture;
	#if K == .TICKET {
		ok, observed, error := Service.observe_ticket(fixture.host.service, test.source);
		Service.free_observation(*observed.observation);
		return ok, observed.waiter, error, observed.terminal;
	} else {
		ok, started, error := Service.query(
			fixture.host.service,
			.{
				version = Service.INTERFACE_VERSION,
				world = test.source,
				document = Service.harness_document(fixture.host, "a.jai"),
				kind = .SYNTAX_DIAGNOSTICS,
			}
		);

		terminal := ok && started.kind != .PENDING;
		if terminal && started.kind == .AVAILABLE {
			release(fixture, started.result);
		} else if terminal {
			assert(started.kind == .TERMINAL && started.observation.query.kind == .CANCELLED && started.observation.query.cancellation == .WORLD_SUPERSEDED);
			Service.free_observation(*started.observation);
		}

		return ok, started.waiter, error, terminal;
	}
}

finish_waiter_admission :: (test: Waiter_Admission_Fixture($K), source_released := false, owner_released := false) {
	#if K == .TICKET {
		if !source_released && !owner_released {
			release(test.retained.drain.fixture, test.source);
		}
	}

	finish_retain(
		test.retained,
		source_released = K == .WORLD && source_released,
		owner_released = owner_released,
		held = true
	);
}

query_operation_capacity_probe :: (size: s64, data: *void) -> bool {
	probe := data.(*Registration_Probe);
	allowed := registration_allocation_probe(size, data);
	if probe.allocations == 1 {
		session := probe.job.drain.fixture.session;
		Service.with_lock(
			*session.gate,
			#code {
				session.operations.allocated = session.operations.count;
			}
		);
	}

	return allowed;
}

query_join_capacity_probe :: (size: s64, data: *void) -> bool {
	probe := data.(*Registration_Probe);
	allowed := registration_allocation_probe(size, data);
	if probe.allocations == 1 {
		session := probe.job.drain.fixture.session;
		Service.with_lock(
			*session.gate,
			#code {
				operation := session.registrations[probe.job.drain.first.slot].operation;
				operation.query_data.task.operations.allocated = operation.query_data.task.operations.count;
			}
		);
	}

	return allowed;
}

assert_query_backing_cleanup :: (
	probe: *Pool_Cleanup_Probe,
	observed: *Registration_Probe,
	allocations: s64,
	admitted: bool,
	source_references: s64
) {
	assert(probe.memory && !probe.allocation_pending && probe.frees == 1);
	assert(probe.allocations == allocations);
	if probe.suppress_callback {
		assert(!probe.callbacks && !probe.gate_progress && !probe.allocated && !probe.mutated);
	} else {
		assert(probe.callbacks == 1 && probe.gate_progress && probe.readable && probe.source_readable);
		assert(probe.allocated && probe.mutated && !probe.active_admissions);
		assert(probe.heap_blocked == probe.hold_heap_gate && probe.source_references == source_references);
		for Service.Limit_Name.[.LIVE_HANDLES, .IN_FLIGHT_OPERATIONS, .PENDING_REGISTRATIONS, .COMPLETION_RECORDS] {
			assert(probe.ledger.live[it] == observed.waiter_ledger.live[it] + xx admitted);
			assert(probe.ledger.reserved[it] == observed.waiter_ledger.reserved[it]);
		}

		assert(!probe.ledger.live[Service.Limit_Name.CONCURRENT_ACQUISITIONS]);
	}

	Service.with_lock(
		*allocation_ledger.gate,
		#code {
			assert(!allocation_ledger.pool_cleanup);
		}
	);
	if probe.hold_heap_gate {
		destroy(*probe.heap_entered);
	}
}

Query_Operation_Cleanup :: enum {
	NONE;
	PARTIAL;
	PRIVATE;
	REPLACED;
	UNUSED;
	RETRY;
}

test_query_operation_backing :: (
	direct := false,
	counter: s64 = 0,
	action: Output_Action = .REJECT_ACTIVE_RELEASE,
	late_counter := false,
	late_capacity := false,
	task_key := false,
	task_join := false,
	late_join := false,
	retry_failure := false,
	late_completion := false,
	cleanup: Source_Candidate_Join_Cleanup = .NONE,
	cleanup_control: s64 = 0,
	operation_cleanup: Query_Operation_Cleanup = .NONE,
	cleanup_target: s64 = 1,
	observation_backing := false
) {
	assert(counter >= 0 && counter <= 2);
	assert(!late_counter || !counter && action == .EXHAUST_OPERATION_COUNTER);
	assert(!late_capacity || !counter && !late_counter && action == .REJECT_ACTIVE_RELEASE);
	assert(!task_key || !late_counter && !late_capacity);
	assert(!task_join || !task_key && !late_counter && !late_capacity);
	assert(!late_join || task_join && !counter && action == .REJECT_ACTIVE_RELEASE);
	assert(!retry_failure || task_join && action == .FILL_QUERY_TASK_OPERATIONS);
	assert(!late_completion || task_join && !counter && !late_join && action == .COMPLETE_WORK);
	assert(cleanup_control >= 0 && cleanup_control <= 2 && !(direct && cleanup_control == 2));
	assert(cleanup == .NONE || task_join && !counter && !late_join && !retry_failure);
	operation_tracking := operation_cleanup != .NONE;
	cleanup_enabled := cleanup != .NONE || operation_tracking;
	assert(!operation_tracking || cleanup_target >= 1 && cleanup_target <= 4);
	assert(
		cleanup == .NONE || cleanup == .REPLACED_OPERATIONS || cleanup == .UNUSED_OPERATIONS
		|| cleanup == .PARTIAL_OPERATIONS || cleanup == .RETRY_OPERATIONS || cleanup == .PUBLISHED_OPERATIONS
	);
	late := late_counter || late_capacity || late_join || late_completion;
	assert(!observation_backing || !late && !task_key && !task_join && !cleanup_enabled);
	assert(!operation_tracking || cleanup == .NONE && !task_join && !task_key && !counter && !late_capacity && !late_join && !late_completion);
	allocations := ifx observation_backing
		then 5
		else ifx task_key || task_join
			then 1
			else 3;
	for 1..allocations {
		job_at := it;
		cleanup_job := ifx operation_cleanup == .PARTIAL
			then cleanup_target + 1
			else ifx operation_cleanup == .REPLACED || operation_cleanup == .PRIVATE
				then 1
				else 3;
		if operation_tracking && job_at != cleanup_job {
			continue;
		}


		for bool.[false, true] {
			fail := it;
			if operation_tracking && fail != (operation_cleanup == .PARTIAL) {
				continue;
			}


			if cleanup != .NONE && fail {
				continue;
			}


			if retry_failure && !fail {
				continue;
			}


			if (counter || late) && (job_at != 1 || fail) {
				continue;
			}


			test := prepared_waiter_admission(.WORLD, .REUSE);
			fixture := test.retained.drain.fixture;
			session := fixture.session;
			probe := Registration_Probe.{
				fail_at = ifx retry_failure
					then 2
					else ifx fail
						then job_at
						else 0,
				job_at = job_at,
				direct = direct,
				track_source = true,
				track_waiter = task_join && action == .COMPLETE_WORK,
				hold_waiter_selection = task_join && action == .COMPLETE_WORK,
				job = .{
					drain = test.retained.drain,
					action = ifx counter || late
						then .NONE
						else action
				},
			};
			late_probe := Registration_Probe.{
				direct = direct,
				track_source = true,
				track_waiter = late_completion,
				hold_waiter_selection = late_completion,
				job = .{
					drain = test.retained.drain,
					action = ifx late_completion
						then .COMPLETE_WORK
						else ifx late_capacity || late_join
							then .REJECT_ACTIVE_RELEASE
							else .EXHAUST_OPERATION_COUNTER
				},
			};
			observed := ifx late
				then *late_probe
				else *probe;
			free_probe := Pool_Cleanup_Probe.{
				fixture = fixture,
				world = test.retained.drain.world,
				source_bytes = xx "answer :: 42;",
				capture_at = ifx operation_tracking
					then ifx operation_cleanup == .REPLACED
						then 0
						else cleanup_target
					else ifx cleanup == .REPLACED_OPERATIONS
						then 0
						else 1,
				direct = direct,
				suppress_callback = cleanup_control == 1,
				hold_heap_gate = cleanup_control == 2,
				allocate = true,
				mutate = true,
			};

			race_probe := Source_Candidate_Join_Probe.{probe = *probe, cleanup = *free_probe};
			late_race_probe := Source_Candidate_Join_Probe.{probe = *late_probe, cleanup = *free_probe};
			if cleanup_enabled {
				probe.cleanup = *free_probe;
				late_probe.cleanup = *free_probe;
				if free_probe.hold_heap_gate {
					init(*free_probe.heap_entered);
				}
			}

			if action == .RELEASE_QUERY_WORLD {
				probe.job.drain.world = test.source;
				probe.job.surviving_world = test.retained.drain.world;
			}

			before: Service.Resource_Ledger;
			identities: Service.Session_Identities;
			operations: s64;
			tasks: s64;
			ready: s64;
			optional_ready: s64;
			worlds: s64;
			world: *Service.World;
			references: s64;
			source_references: s64;
			Service.with_lock(
				*session.gate,
				#code {
					before = session.ledger;
					identities = session.identities;
					operations = session.operations.count;
					tasks = session.tasks.count;
					ready = session.ready.count;
					optional_ready = session.optional_ready.count;
					worlds = session.worlds.count;
					world = session.registrations[test.source.slot].world;
					references = world.references;
					probe.track_world = world;
					late_probe.track_world = world;
					if operation_tracking {
						free_probe.source = world.members[0].source;
						source_references = free_probe.source.references;
						push_allocator(Service.owner_allocator(session));
						array_reserve(*session.operations, session.operations.count + 1);
						probe.job.source_capacity = session.operations.allocated;
						if operation_cleanup == .REPLACED {
							free_probe.memory = session.operations.data.(*u8) - size_of(Service.Owned_Allocation);
						}
					}

					session.operations.allocated = session.operations.count;
					if counter {
						session.identities.operation_counter.next = Service.U64_MAX - xx (counter == 1);
					}

					if task_join {
						push_allocator(Service.owner_allocator(session));
						operation := session.registrations[test.retained.drain.first.slot].operation;
						array_reserve(*operation.query_data.task.operations, operation.query_data.task.operations.count + 1);
						if cleanup != .NONE {
							race_probe.task = operation.query_data.task;
							free_probe.source = world.members[0].source;
							source_references = free_probe.source.references;
							if cleanup == .REPLACED_OPERATIONS {
								free_probe.memory = operation.query_data.task.operations.data.(*u8) - size_of(Service.Owned_Allocation);
							} else if cleanup == .UNUSED_OPERATIONS {
								race_probe.restore_operations_capacity = operation.query_data.task.operations.allocated;
							}
						}

						if !late_join {
							operation.query_data.task.operations.allocated = operation.query_data.task.operations.count;
						}

						session.faults.source_candidate_join_allocation_hook = registration_allocation_probe;
						session.faults.source_candidate_join_allocation_data = *probe;
						if cleanup != .NONE {
							session.faults.source_candidate_join_allocation_hook = source_candidate_join_race_probe;
							session.faults.source_candidate_join_allocation_data = *race_probe;
						}
					} else if task_key {
						session.faults.source_candidate_task_allocation_hook = registration_allocation_probe;
						session.faults.source_candidate_task_allocation_data = *probe;
					} else if observation_backing {
						session.faults.query_waiter_observation_allocation_hook = registration_allocation_probe;
						session.faults.query_waiter_observation_allocation_data = *probe;
					} else {
						session.faults.source_update_allocation_hook = registration_allocation_probe;
						session.faults.source_update_allocation_data = *probe;
						session.faults.source_operation_allocation_hook = registration_allocation_probe;
						session.faults.source_operation_allocation_data = *probe;
						if operation_tracking {
							session.faults.source_update_allocation_hook = source_candidate_join_race_probe;
							session.faults.source_update_allocation_data = *race_probe;
							session.faults.source_operation_allocation_hook = source_candidate_join_race_probe;
							session.faults.source_operation_allocation_data = *race_probe;
						}
					}
					if late {
						session.faults.registration_allocation_hook = ifx late_join
							then query_join_capacity_probe
							else ifx late_capacity
								then query_operation_capacity_probe
								else registration_allocation_probe;
						session.faults.registration_allocation_data = *late_probe;
						if operation_tracking {
							session.faults.registration_allocation_hook = source_candidate_join_race_probe;
							session.faults.registration_allocation_data = *late_race_probe;
						}
					}
				}
			);

			if cleanup == .REPLACED_OPERATIONS || operation_cleanup == .REPLACED {
				Service.with_lock(
					*allocation_ledger.gate,
					#code {
						assert(!allocation_ledger.pool_cleanup);
						allocation_ledger.pool_cleanup = *free_probe;
					}
				);
			}

			ok, waiter, error, terminal := admit_test_waiter(test);
			if cleanup_enabled {
				expected_free_allocations := probe.allocations + (
					ifx operation_tracking && late
						then late_probe.allocations
						else 0
				);
				assert_query_backing_cleanup(
					*free_probe,
					observed,
					expected_free_allocations,
					ok && !operation_tracking && cleanup != .RETRY_OPERATIONS,
					source_references
				);
			}

			retired := action == .RELEASE_QUERY_WORLD;
			closed := action == .REQUEST_SHUTDOWN;
			frontier := action == .REPLACE_HELD_SOURCE;
			quota := action == .TAKE_RETAIN_CAPACITY || action == .TAKE_OPERATION_CAPACITY || action == .TAKE_PENDING_CAPACITY || action == .TAKE_COMPLETION_CAPACITY;
			exhausted := counter == 2 || action == .EXHAUST_OPERATION_COUNTER;
			admitted := !!waiter.owner_token;
			assert(terminal == frontier && ok == (frontier || !fail && !retired && !closed && !quota && !exhausted));
			assert(admitted == (ok && !terminal));
			stopped := fail || retired || closed || frontier || quota || exhausted;
			expected_allocations := ifx counter == 2
				then 0
				else ifx observation_backing
					then ifx fail
						then job_at
						else 5
					else ifx operation_cleanup == .RETRY
						then 4
						else ifx retry_failure
							then 2
							else ifx task_join
								then ifx !fail && action == .FILL_QUERY_TASK_OPERATIONS
									then 2
									else 1
								else ifx task_key
									then 1
									else ifx late
										then 3 + xx late_capacity
										else ifx fail
											then job_at
											else ifx stopped
												then max(2, job_at)
												else 3;
			expected_allocations += xx (frontier && fail && !task_key && !task_join && !observation_backing && job_at <= 2);
			assert(probe.allocations == expected_allocations);
			if !counter {
				assert(observed.gate_progress && observed.job.ok && observed.world_references > 0);
			}

			Service.with_lock(
				*session.gate,
				#code {
					session.faults.source_update_allocation_hook = null;
					session.faults.source_update_allocation_data = null;
					session.faults.source_operation_allocation_hook = null;
					session.faults.source_operation_allocation_data = null;
					if observation_backing {
						session.faults.query_waiter_observation_allocation_hook = null;
						session.faults.query_waiter_observation_allocation_data = null;
					}

					if task_join {
						session.faults.source_candidate_join_allocation_hook = null;
						session.faults.source_candidate_join_allocation_data = null;
					}

					if task_key {
						session.faults.source_candidate_task_allocation_hook = null;
						session.faults.source_candidate_task_allocation_data = null;
					}
					if late {
						session.faults.registration_allocation_hook = null;
						session.faults.registration_allocation_data = null;
						assert(late_probe.allocations == 1);
					}

					assert(!session.active_admissions);
					baseline_identities := ifx counter
						then identities
						else observed.callback_identities;
					assert(session.identities.world_counter.next == baseline_identities.world_counter.next);
					if counter {
						assert(session.identities.operation_counter.next == Service.U64_MAX);
						session.identities.operation_counter = identities.operation_counter;
					} else {
						assert(session.identities.operation_counter.next == baseline_identities.operation_counter.next + xx ok);
					}

					if admitted {
						operation := session.registrations[waiter.slot].operation;
						assert(operation.world == world && operation.kind == .QUERY && operation.query_data.query_kind == .SYNTAX_DIAGNOSTICS);
						expected_operations := ifx (task_join || operation_tracking) && !counter
							then observed.callback_operations
							else operations;
						assert(session.operations.count == expected_operations + 1 && operation.query_data.task);
						push_allocator(context.default_allocator);
						token := ifx counter
							then Service.U64_MAX - 1
							else observed.callback_identities.operation_counter.next;
						token_bytes := Service.little_endian(token, 8);
						expected := Service.make_key("operation", session.identities.session.([]u8), token_bytes);
						assert(Service.bytes_equal(operation.identity.([]u8), expected));
						free(expected.data);
						free(token_bytes.data);
						if task_key {
							assert(session.tasks.count == tasks && session.ready.count == ready);
							assert_query_task_key(session, world, operation.query_data.task);
						}
						if task_join {
							original := session.registrations[test.retained.drain.first.slot].operation.query_data.task;
							if action == .COMPLETE_WORK {
								assert(original.phase == .TERMINAL && operation.query_data.task != original && session.tasks.count == tasks + 1);
							} else {
								assert(operation.query_data.task == original && session.tasks.count == tasks);
							}

							assert_query_task_key(session, world, operation.query_data.task);
							assert(operation.query_data.task.operations.count <= operation.query_data.task.operations.allocated);
							assert(operation.query_data.task.operations[operation.query_data.task.operations.count - 1] == operation);
						}
					} else {
						if retired {
							assert(error.code == .INVALID_HANDLE && error.handle_kind == .WORLD);
						} else if closed {
							assert(error.code == .SERVICE_CLOSED);
						} else if !terminal {
							assert(error.code == .ADMISSION_DENIED);
							if quota && !fail {
								assert(error.admission.kind == .LIMIT);
								limit := ifx action == .TAKE_RETAIN_CAPACITY
									then Service.Limit_Name.LIVE_HANDLES
									else ifx action == .TAKE_OPERATION_CAPACITY
										then .IN_FLIGHT_OPERATIONS
										else ifx action == .TAKE_PENDING_CAPACITY
											then .PENDING_REGISTRATIONS
											else .COMPLETION_RECORDS;
								assert(error.admission.limit == limit);
							} else {
								assert(error.admission.kind == .RESOURCE_EXHAUSTED);
							}
						}

						baseline := ifx counter
							then before
							else observed.waiter_ledger;
						assert(session.operations.count == (ifx counter then operations else observed.callback_operations));
						assert(session.worlds.count == (ifx counter then worlds else observed.callback_worlds));
						assert(session.tasks.count == (ifx counter then tasks else observed.callback_tasks));
						assert(session.ready.count == (ifx counter then ready else observed.callback_ready));
						assert(session.optional_ready.count == (ifx counter then optional_ready else observed.callback_optional_ready));
						assert(world.references == (ifx counter then references else observed.world_references - (ifx late || observation_backing then 2 else 1)));
						for baseline.live {
							assert(session.ledger.live[it_index] == it && session.ledger.reserved[it_index] == baseline.reserved[it_index]);
						}
					}

					if action == .EXHAUST_OPERATION_COUNTER {
						session.identities.operation_counter = identities.operation_counter;
					}
				}
			);

			if admitted {
				if task_join && action == .COMPLETE_WORK {
					assert(Service.await_pause(session, .SELECTED));
					Service.resume_pause(session, .SELECTED);
					observation := await(fixture, waiter);
					assert(observation.query.kind == .AVAILABLE);
					Service.free_observation(*observation);
				}

				release(fixture, waiter);
			}

			for probe.job.competing_waiters {
				release(fixture, it);
			}

			array_free(probe.job.competing_waiters);
			assert(Service.read_world(fixture.host.service, test.retained.drain.world));
			if probe.job.replacement_world.owner_token {
				assert(Service.read_world(fixture.host.service, probe.job.replacement_world));
				release(fixture, probe.job.replacement_world);
			}

			finish_waiter_admission(test, source_released = retired);
		}
	}

	print(
		#run join(
			"X5 query backing (direct %, counter %, action %, key %, join %, late join %, retry %, cleanup %, control %,",
			" operation cleanup %, target %, observation backing %) \e[92mPASS\e[0m\n"
		),
		direct,
		counter,
		action,
		task_key,
		task_join,
		late_join,
		retry_failure,
		cleanup,
		cleanup_control,
		operation_cleanup,
		cleanup_target,
		observation_backing
	);
}

assert_query_task_key :: (session: *Service.Session, world: *Service.World, task: *Service.Task) {
	assert(task && task.kind == .QUERY_PAYLOAD && task.world == world);
	push_allocator(context.default_allocator);
	expected := Service.make_key(
		"execution-task",
		session.identities.session.([]u8),
		world.identity.([]u8),
		xx "QUERY_PAYLOAD",
		world.members[task.member].document,
		xx "SYNTAX_DIAGNOSTICS"
	);

	assert(Service.bytes_equal(task.key, expected));
	free(expected.data);
}

query_new_task_capacity_probe :: (size: s64, data: *void) -> bool {
	probe := data.(*Registration_Probe);
	if probe.running || (probe.cleanup && cleanup_callback_running(probe.cleanup)) {
		return true;
	}


	allowed := registration_allocation_probe(size, data);
	if probe.allocations == 1 {
		session := probe.job.drain.fixture.session;
		Service.with_lock(
			*session.gate,
			#code {
				if probe.ready_capacity_control {
					session.ready.allocated = session.ready.count;
				} else {
					session.tasks.allocated = session.tasks.count;
				}
			}
		);
	}

	return allowed;
}

test_query_task_key_new_task :: (
	direct := false,
	full := false,
	action: Output_Action = .REJECT_ACTIVE_RELEASE,
	job_at: s64 = 1,
	late_capacity := false,
	ready_capacity := false,
	retry_failure := false,
	cleanup: Query_Operation_Cleanup = .NONE,
	cleanup_target: s64 = 1,
	cleanup_control: s64 = 0
) {
	assert(!late_capacity || !full && job_at == 4 && action == .REJECT_ACTIVE_RELEASE);
	assert(cleanup_control >= 0 && cleanup_control <= 2 && !(direct && cleanup_control == 2));
	assert(cleanup_target >= 1 && cleanup_target <= 5);
	assert(cleanup == .NONE || !retry_failure);
	assert(cleanup == .NONE || cleanup == .PRIVATE || cleanup == .PARTIAL || cleanup == .REPLACED || cleanup == .UNUSED);
	assert(cleanup != .PRIVATE || full && action == .EXHAUST_OPERATION_COUNTER && job_at == 5);
	assert(cleanup != .PARTIAL || full && cleanup_target < 5 && job_at == cleanup_target + 1 && action == .REJECT_ACTIVE_RELEASE);
	assert(cleanup != .REPLACED || cleanup_target >= 4 && (full || late_capacity) && action == .REJECT_ACTIVE_RELEASE);
	assert(
		cleanup != .UNUSED || full && job_at == cleanup_target
		&& (action == .START_QUERY_TASK || cleanup_target == 4 && action == .SPARE_SOURCE_TASK_CAPACITY
			|| cleanup_target == 5 && action == .SPARE_SOURCE_READY_CAPACITY)
	);
	retry := action == .FILL_SOURCE_TASK_CAPACITY || action == .FILL_SOURCE_READY_CAPACITY;
	assert(!retry_failure || retry && !full);
	allocations := ifx full
		then 5
		else ifx late_capacity || retry
			then 4
			else 3;
	for 0..allocations {
		fail_at := it;
		if cleanup != .NONE && !!fail_at != (cleanup == .PARTIAL) {
			continue;
		}


		if (retry_failure && fail_at != allocations) || (fail_at && fail_at != (ifx retry_failure then allocations else job_at)) {
			continue;
		}


		fixture := open("X5-query-task-key");
		ticket := submit(fixture, "answer :: 42;");
		world := world_of(fixture, ticket);
		retained_ok, retained := Service.retain(fixture.host.service, world);
		assert(retained_ok);
		probe := Registration_Probe.{
			fail_at = fail_at,
			job_at = job_at,
			direct = direct,
			track_source = true,
			track_waiter = true,
			hold_waiter_selection = !late_capacity,
			job = .{
				drain = .{
					fixture = fixture,
					world = world,
					ticket = ticket
				},
				surviving_world = retained,
				action = ifx late_capacity
					then .NONE
					else action,
			},
		};

		late_probe := Registration_Probe.{
			direct = direct,
			track_source = true,
			track_waiter = true,
			hold_waiter_selection = true,
			ready_capacity_control = ready_capacity,
			job = .{
				drain = .{fixture = fixture, world = world, ticket = ticket},
				action = .REJECT_ACTIVE_RELEASE,
			},
		};

		observed := ifx late_capacity
			then *late_probe
			else *probe;
		free_probe := Pool_Cleanup_Probe.{
			fixture = fixture,
			world = retained,
			source_bytes = xx "answer :: 42;",
			capture_at = ifx cleanup == .REPLACED
				then 0
				else cleanup_target,
			direct = direct,
			suppress_callback = cleanup_control == 1,
			hold_heap_gate = cleanup_control == 2,
			allocate = true,
			mutate = true,
		};

		race_probe := Source_Candidate_Join_Probe.{probe = *probe, cleanup = *free_probe};
		if cleanup != .NONE {
			probe.cleanup = *free_probe;
			late_probe.cleanup = *free_probe;
			if free_probe.hold_heap_gate {
				init(*free_probe.heap_entered);
			}
		}

		identities: Service.Session_Identities;
		captured: *Service.World;
		source_references: s64;
		Service.with_lock(
			*fixture.session.gate,
			#code {
				identities = fixture.session.identities;
				captured = fixture.session.registrations[world.slot].world;
				probe.track_world = captured;
				late_probe.track_world = captured;
				if cleanup != .NONE {
					free_probe.source = captured.members[0].source;
					source_references = free_probe.source.references;
				}

				push_allocator(Service.owner_allocator(fixture.session));
				array_reserve(*fixture.session.tasks, fixture.session.tasks.count + 1);
				array_reserve(*fixture.session.ready, fixture.session.ready.count + 1);
				if cleanup == .REPLACED {
					storage := ifx cleanup_target == 4
						then fixture.session.tasks.data
						else fixture.session.ready.data;
					free_probe.memory = storage.(*u8) - size_of(Service.Owned_Allocation);
				}

				if cleanup == .UNUSED {
					probe.job.source_capacity = ifx cleanup_target == 4
						then fixture.session.tasks.allocated
						else fixture.session.ready.allocated;
				}

				if full {
					fixture.session.tasks.allocated = fixture.session.tasks.count;
					fixture.session.ready.allocated = fixture.session.ready.count;
				}

				fixture.session.faults.source_candidate_task_allocation_hook = registration_allocation_probe;
				fixture.session.faults.source_candidate_task_allocation_data = *probe;
				if cleanup != .NONE {
					fixture.session.faults.source_candidate_task_allocation_hook = source_candidate_join_race_probe;
					fixture.session.faults.source_candidate_task_allocation_data = *race_probe;
				}

				if late_capacity {
					fixture.session.faults.registration_allocation_hook = query_new_task_capacity_probe;
					fixture.session.faults.registration_allocation_data = *late_probe;
				}
			}
		);

		if cleanup == .REPLACED {
			Service.with_lock(
				*allocation_ledger.gate,
				#code {
					assert(!allocation_ledger.pool_cleanup);
					allocation_ledger.pool_cleanup = *free_probe;
				}
			);
		}

		ok, started, error := Service.query(
			fixture.host.service,
			.{
				version = Service.INTERFACE_VERSION,
				world = world,
				document = Service.harness_document(fixture.host, "a.jai"),
				kind = .SYNTAX_DIAGNOSTICS,
			}
		);

		if cleanup != .NONE {
			assert_query_backing_cleanup(*free_probe, observed, probe.allocations, ok && started.kind == .PENDING, source_references);
		}

		retired := action == .RELEASE_QUERY_WORLD;
		closed := action == .REQUEST_SHUTDOWN;
		frontier := action == .REPLACE_HELD_SOURCE;
		quota := action == .TAKE_RETAIN_CAPACITY || action == .TAKE_OPERATION_CAPACITY || action == .TAKE_PENDING_CAPACITY || action == .TAKE_COMPLETION_CAPACITY;
		exhausted := action == .EXHAUST_OPERATION_COUNTER;
		admitted := !!started.waiter.owner_token;
		terminal := ok && started.kind == .TERMINAL;
		assert(terminal == frontier && ok == (frontier || !fail_at && !retired && !closed && !quota && !exhausted));
		assert(admitted == (ok && !terminal));
		stopped := retired || closed || frontier || quota || exhausted;
		expected_allocations := ifx fail_at
			then fail_at
			else ifx job_at == 1 && (stopped || action == .START_QUERY_TASK)
				then 1
				else allocations;
		assert(probe.allocations == expected_allocations && observed.gate_progress && observed.job.ok);
		Service.with_lock(
			*fixture.session.gate,
			#code {
				fixture.session.faults.source_candidate_task_allocation_hook = null;
				fixture.session.faults.source_candidate_task_allocation_data = null;
				fixture.session.faults.registration_allocation_hook = null;
				fixture.session.faults.registration_allocation_data = null;
				assert(fixture.session.identities.operation_counter.next == observed.callback_identities.operation_counter.next + xx ok);
				assert(fixture.session.identities.world_counter.next == observed.callback_identities.world_counter.next);
				assert(fixture.session.operations.count == observed.callback_operations + xx admitted);
				assert(fixture.session.tasks.count == observed.callback_tasks + xx (admitted && action != .START_QUERY_TASK));
				if late_capacity {
					assert(late_probe.allocations >= 1);
				}

				if admitted {
					assert(started.kind == .PENDING);
					operation := fixture.session.registrations[started.waiter.slot].operation;
					if action == .START_QUERY_TASK {
						competing := fixture.session.registrations[probe.job.competing_waiters[0].slot].operation;
						assert(competing.query_data.task == operation.query_data.task && operation.query_data.task.operations.count == 2);
					} else {
						assert(operation.query_data.task.operations.count == 1 && operation.query_data.task.operations[0] == operation);
					}

					assert_query_task_key(fixture.session, operation.world, operation.query_data.task);
				} else {
					if retired {
						assert(error.code == .INVALID_HANDLE && error.handle_kind == .WORLD);
					} else if closed {
						assert(error.code == .SERVICE_CLOSED);
					} else if terminal {
						assert(started.observation.query.kind == .CANCELLED && started.observation.query.cancellation == .WORLD_SUPERSEDED);
					} else {
						assert(error.code == .ADMISSION_DENIED);
						assert(error.admission.kind == (ifx quota && !fail_at then .LIMIT else .RESOURCE_EXHAUSTED));
					}

					assert(captured.references == observed.world_references - (ifx late_capacity then 2 else 1));
					assert(fixture.session.ready.count == observed.callback_ready);
					assert(fixture.session.optional_ready.count == observed.callback_optional_ready);
					for observed.waiter_ledger.live {
						assert(fixture.session.ledger.live[it_index] == it);
						expected_reserved := ifx (
							closed && fixture.session.lifecycle == .STOPPED
							&& it_index == Service.Limit_Name.IN_FLIGHT_OPERATIONS.(s64)
						)
							then 0
							else observed.waiter_ledger.reserved[it_index];
						assert(fixture.session.ledger.reserved[it_index] == expected_reserved);
					}
				}

				if exhausted {
					fixture.session.identities.operation_counter = identities.operation_counter;
				}
			}
		);

		if admitted || probe.job.competing_waiters.count {
			if action != .START_QUERY_TASK {
				assert(Service.await_pause(fixture.session, .SELECTED));
			}

			Service.resume_pause(fixture.session, .SELECTED);
		}

		if admitted {
			observation := await(fixture, started.waiter);
			assert(observation.query.kind == .AVAILABLE);
			Service.free_observation(*observation);
			release(fixture, started.waiter);
		}

		for probe.job.competing_waiters {
			observation := await(fixture, it);
			assert(observation.query.kind == .AVAILABLE);
			Service.free_observation(*observation);
			release(fixture, it);
		}

		array_free(probe.job.competing_waiters);
		if terminal {
			Service.free_observation(*started.observation);
		}

		if probe.job.replacement_world.owner_token {
			assert(Service.read_world(fixture.host.service, probe.job.replacement_world));
			release(fixture, probe.job.replacement_world);
		}

		assert(Service.read_world(fixture.host.service, retained));
		release(fixture, retained);
		if !retired {
			release(fixture, world);
		}

		release(fixture, ticket);
		close(fixture);
	}

	print(
		#run join(
			"X5 query new-task backing (direct %, full %, action %, callback %, late %, ready %, retry failure %,",
			" cleanup %, target %, control %) \e[92mPASS\e[0m\n"
		),
		direct,
		full,
		action,
		job_at,
		late_capacity,
		ready_capacity,
		retry_failure,
		cleanup,
		cleanup_target,
		cleanup_control
	);
}

assert_query_result_identity :: (observation: Service.Observation, identities: Service.Session_Identities) {
	assert(observation.query.kind == .AVAILABLE);
	expected := Service.make_key(
		"result",
		identities.session.([]u8),
		Service.little_endian(identities.result_counter.next, 8,, temp)
	);

	assert(Service.bytes_equal(observation.query.result_identity.([]u8), expected));
	free(expected.data);
}

query_result_allocation_probe :: (size: s64, data: *void) -> bool {
	probe := data.(*Registration_Probe);
	if probe.running {
		return true;
	}


	allowed := registration_allocation_probe(size, data);
	session := probe.job.drain.fixture.session;
	Service.with_lock(
		*session.gate,
		#code {
			assert(!probe.track_world.syntax[0].diagnostics);
			for session.tasks {
				if it.world == probe.track_world && it.kind == .QUERY_PAYLOAD {
					assert(it.phase == .RUNNING || it.phase == .STOP_REQUESTED);
				}
			}
		}
	);

	return allowed;
}

test_query_result_interleavings :: (direct := false) {
	for Output_Action.[
		.REJECT_ACTIVE_RELEASE,
		.CANCEL_WAITER,
		.CANCEL_QUERY_PUBLICATION,
		.JOIN_QUERY_PUBLICATION,
		.REPLACE_QUERY_PUBLICATION,
		.REQUEST_SHUTDOWN,
		.EXHAUST_RESULT_COUNTER,
		.RELEASE_QUERY_WORLD,
		.TAKE_RETAIN_CAPACITY,
		.TAKE_OPERATION_CAPACITY,
		.TAKE_PENDING_CAPACITY,
		.TAKE_COMPLETION_CAPACITY
	] {
		action := it;
		for 1..2 {
			job_at := it;
			for bool.[false, true] {
				fail := it;
				fixture := open("X5-query-result-interleaving");
				ticket := submit(fixture, "answer :: 42;");
				world := world_of(fixture, ticket);
				Service.arm_pause(fixture.session, .PUBLICATION);
				first := query(fixture, world, .SYNTAX_DIAGNOSTICS);
				assert(first.kind == .PENDING && Service.await_pause(fixture.session, .PUBLICATION));
				second := query(fixture, world, .SYNTAX_DIAGNOSTICS);
				assert(second.kind == .PENDING);
				probe := Registration_Probe.{
					fail_at = (ifx fail then job_at),
					job_at = job_at,
					direct = direct,
					track_source = true,
					job = .{
						drain = .{
							fixture = fixture,
							ticket = ticket,
							world = world,
							first = first.waiter,
							second = second.waiter
						},
						action = action,
					},
				};

				if action == .RELEASE_QUERY_WORLD {
					retained, surviving := Service.retain(fixture.host.service, world);
					assert(retained);
					probe.job.surviving_world = surviving;
				}

				result_counter: Service.Identity_Counter;
				Service.with_lock(
					*fixture.session.gate,
					#code {
						result_counter = fixture.session.identities.result_counter;
						probe.track_world = fixture.session.registrations[world.slot].world;
						fixture.session.faults.query_result_allocation_hook = query_result_allocation_probe;
						fixture.session.faults.query_result_allocation_data = *probe;
					}
				);

				Service.arm_pause(fixture.session, .QUERY_RESULT);
				Service.resume_pause(fixture.session, .PUBLICATION);
				assert(Service.await_pause(fixture.session, .QUERY_RESULT));
				assert(probe.gate_progress && probe.job.ok && !probe.source_active_admissions);
				discarded := action == .CANCEL_QUERY_PUBLICATION || action == .REPLACE_QUERY_PUBLICATION || action == .REQUEST_SHUTDOWN;
				failed := fail || action == .EXHAUST_RESULT_COUNTER;
				published := !discarded && !failed;
				Service.with_lock(
					*fixture.session.gate,
					#code {
						fixture.session.faults.query_result_allocation_hook = null;
						fixture.session.faults.query_result_allocation_data = null;
						assert(probe.allocations == (ifx fail then job_at else 2));
						assert(!!probe.track_world.syntax[0].diagnostics == published);
						assert(probe.track_world.references == probe.world_references + xx published);
						assert(fixture.session.identities.result_counter.next == probe.callback_identities.result_counter.next + xx published);
						assert(fixture.session.identities.operation_counter.next == probe.callback_identities.operation_counter.next);
						assert(fixture.session.operations.count == probe.callback_operations);
						assert(fixture.session.tasks.count == probe.callback_tasks);
						assert(!fixture.session.active_admissions);
						if action == .EXHAUST_RESULT_COUNTER {
							fixture.session.identities.result_counter = result_counter;
						}
					}
				);

				Service.resume_pause(fixture.session, .QUERY_RESULT);
				waiters: [..]Service.Handle(.WAITER);
				array_add(*waiters, first.waiter);
				array_add(*waiters, second.waiter);
				for probe.job.competing_waiters {
					array_add(*waiters, it);
				}

				for waiters {
					observation := await(fixture, it);
					cancelled := discarded || action == .CANCEL_WAITER && it.slot == first.waiter.slot;
					if cancelled {
						assert(observation.query.kind == .CANCELLED && !observation.query.result_identity.count);
						reason := ifx action == .REPLACE_QUERY_PUBLICATION
							then Service.Cancellation_Reason.WORLD_SUPERSEDED
							else ifx action == .REQUEST_SHUTDOWN
								then .SHUTDOWN
								else .CALLER;
						assert(observation.query.cancellation == reason);
					} else if failed {
						assert(observation.query.kind == .FAILED && !observation.query.result_identity.count);
						assert(observation.query.failure.stage == .PUBLICATION && observation.query.failure.code == .RESOURCE_LIMIT);
					} else {
						assert_query_result_identity(observation, probe.callback_identities);
					}

					Service.free_observation(*observation);
					release(fixture, it);
				}

				array_free(waiters);
				array_free(probe.job.competing_waiters);
				if probe.job.replacement_ticket.owner_token {
					observation := await(fixture, probe.job.replacement_ticket);
					assert(observation.update.kind == .PUBLISHED);
					Service.free_observation(*observation);
					release(fixture, probe.job.replacement_ticket);
				}

				if action == .RELEASE_QUERY_WORLD {
					release(fixture, probe.job.replacement_world);
					release(fixture, probe.job.surviving_world);
				} else {
					release(fixture, world);
				}

				release(fixture, ticket);
				close(fixture);
			}
		}
	}

	print("X5 asynchronous query result winners (direct %) \e[92mPASS\e[0m\n", direct);
}

test_query_result_backing :: (counter: s64 = 0) {
	assert(counter >= 0 && counter <= 2);
	for 0..2 {
		fail_at := it;
		if counter && fail_at {
			continue;
		}


		fixture := open("X5-query-result-backing");
		ticket := submit(fixture, "answer :: 42;");
		world := world_of(fixture, ticket);
		Service.arm_pause(fixture.session, .PUBLICATION);
		first := query(fixture, world, .SYNTAX_DIAGNOSTICS);
		assert(first.kind == .PENDING && Service.await_pause(fixture.session, .PUBLICATION));
		second := query(fixture, world, .SYNTAX_DIAGNOSTICS);
		assert(second.kind == .PENDING);
		probe := Registration_Probe.{fail_at = fail_at, job_at = 0};
		identities: Service.Session_Identities;
		result_counter: Service.Identity_Counter;
		captured: *Service.World;
		Service.with_lock(
			*fixture.session.gate,
			#code {
				result_counter = fixture.session.identities.result_counter;
				if counter {
					fixture.session.identities.result_counter.next = Service.U64_MAX - xx (counter == 1);
				}

				identities = fixture.session.identities;
				captured = fixture.session.registrations[world.slot].world;
				assert(!captured.syntax[0].diagnostics);
				fixture.session.faults.query_result_allocation_hook = registration_allocation_probe;
				fixture.session.faults.query_result_allocation_data = *probe;
			}
		);

		Service.resume_pause(fixture.session, .PUBLICATION);
		for Service.Handle(.WAITER).[first.waiter, second.waiter] {
			observation := await(fixture, it);
			if fail_at || counter == 2 {
				assert(observation.query.kind == .FAILED);
				assert(observation.query.failure.stage == .PUBLICATION && observation.query.failure.code == .RESOURCE_LIMIT);
			} else {
				assert_query_result_identity(observation, identities);
			}

			Service.free_observation(*observation);
		}

		Service.with_lock(
			*fixture.session.gate,
			#code {
				fixture.session.faults.query_result_allocation_hook = null;
				fixture.session.faults.query_result_allocation_data = null;
				published := !fail_at && counter != 2;
				assert(
					probe.allocations == (
						ifx counter == 2
							then 0
							else ifx fail_at
								then fail_at
								else 2
					)
				);
				assert(fixture.session.identities.result_counter.next == identities.result_counter.next + xx published);
				assert(!!captured.syntax[0].diagnostics == published && captured.state == .PUBLISHED);
				if counter {
					fixture.session.identities.result_counter = result_counter;
				}
			}
		);

		if fail_at {
			retried := query(fixture, world, .SYNTAX_DIAGNOSTICS);
			assert(retried.kind == .PENDING);
			observation := await(fixture, retried.waiter);
			assert(observation.query.kind == .AVAILABLE);
			Service.free_observation(*observation);
			release(fixture, retried.waiter);
		}

		release(fixture, first.waiter);
		release(fixture, second.waiter);
		release(fixture, world);
		release(fixture, ticket);
		close(fixture);
	}

	print("X5 asynchronous query result backing failure/retry (counter %) \e[92mPASS\e[0m\n", counter);
}

completion_capacity_probe :: (size: s64, data: *void) -> bool {
	probe := data.(*Registration_Probe);
	if probe.running || (probe.guard && probe.guard.running) || (probe.cleanup && cleanup_callback_running(probe.cleanup)) {
		return true;
	}


	allowed := registration_allocation_probe(size, probe);
	if probe.allocations == probe.job_at && probe.job.action == .REJECT_ACTIVE_RELEASE && probe.job.source_capacity {
		session := probe.job.drain.fixture.session;
		Service.with_lock(
			*session.gate,
			#code {
				session.completions.allocated = probe.job.source_capacity;
			}
		);
	}

	if probe.allocations == probe.job_at && (probe.job.action == .FILL_WAITER_CAPACITY || probe.job.action == .FILL_QUERY_TASK_OPERATIONS) {
		session := probe.job.drain.fixture.session;
		Service.with_lock(
			*session.gate,
			#code {
				session.completions.allocated = session.completions.count + session.ledger.live[Service.Limit_Name.PENDING_REGISTRATIONS];
			}
		);
	}

	return allowed;
}

completion_cleanup_probe :: (size: s64, data: *void) -> bool {
	probe := data.(*Source_Candidate_Join_Probe);
	if probe.probe.running || (probe.probe.guard && probe.probe.guard.running) || (probe.cleanup && cleanup_callback_running(probe.cleanup)) {
		return true;
	}


	allowed := completion_capacity_probe(size, probe.probe);
	assert(storage_cleanup_allocation_probe(size, probe.cleanup));
	return allowed;
}

test_waiter_completion_interleavings :: (
	$K: Service.Handle_Kind,
	direct := false,
	cleanup: Query_Operation_Cleanup = .NONE,
	cleanup_control: s64 = 0
) {
	assert(cleanup == .NONE || cleanup == .REPLACED || cleanup == .UNUSED || cleanup == .RETRY);
	assert(cleanup_control >= 0 && cleanup_control <= 2 && !(direct && cleanup_control == 2));
	for Output_Action.[
		.REJECT_ACTIVE_RELEASE,
		.REQUEST_SHUTDOWN,
		.TAKE_RETAIN_CAPACITY,
		.TAKE_PENDING_CAPACITY,
		.TAKE_COMPLETION_CAPACITY,
		.TAKE_OPERATION_CAPACITY,
		.EXHAUST_OPERATION_COUNTER,
		.REPLACE_HELD_SOURCE,
		.RELEASE_QUERY_WORLD,
		.FILL_QUERY_TASK_OPERATIONS,
		.COMPLETE_WAITER_TICKET,
		.REPLACE_WAITER_TICKET,
		.FILL_WAITER_CAPACITY
	] {
		action := it;
		cleanup_action := ifx cleanup == .RETRY
			then ifx K == .TICKET
				then Output_Action.FILL_WAITER_CAPACITY
				else .FILL_QUERY_TASK_OPERATIONS
			else .REJECT_ACTIVE_RELEASE;
		if cleanup != .NONE && action != cleanup_action {
			continue;
		}


		world_only := action == .TAKE_OPERATION_CAPACITY || action == .EXHAUST_OPERATION_COUNTER
			|| action == .REPLACE_HELD_SOURCE || action == .RELEASE_QUERY_WORLD || action == .FILL_QUERY_TASK_OPERATIONS;
		ticket_only := action == .COMPLETE_WAITER_TICKET || action == .REPLACE_WAITER_TICKET || action == .FILL_WAITER_CAPACITY;
		if K == .TICKET && world_only || K == .WORLD && ticket_only {
			continue;
		}


		for bool.[false, true] {
			fail := it;
			if cleanup != .NONE && cleanup != .RETRY && fail {
				continue;
			}


			retry := action == .FILL_QUERY_TASK_OPERATIONS || action == .FILL_WAITER_CAPACITY;
			test := prepared_waiter_admission(K, .REUSE);
			fixture := test.retained.drain.fixture;
			probe := Registration_Probe.{
				fail_at = ifx fail
					then ifx retry
						then 2
						else 1
					else 0,
				direct = direct,
				track_source = true,
				job = .{
					drain = test.retained.drain,
					action = action,
				},
			};

			free_probe := Pool_Cleanup_Probe.{
				fixture = fixture,
				world = test.retained.drain.world,
				source_bytes = xx "answer :: 42;",
				capture_at = ifx cleanup == .REPLACED then 0 else 1,
				direct = direct,
				suppress_callback = cleanup_control == 1,
				hold_heap_gate = cleanup_control == 2,
				allocate = true,
				mutate = true,
			};

			cleanup_probe := Source_Candidate_Join_Probe.{probe = *probe, cleanup = *free_probe};
			if cleanup != .NONE {
				probe.cleanup = *free_probe;
				if free_probe.hold_heap_gate {
					init(*free_probe.heap_entered);
				}
			}

			#if K == .TICKET {
				probe.job.drain.ticket = test.source;
			} else {
				if action == .RELEASE_QUERY_WORLD {
					probe.job.drain.world = test.source;
					probe.job.surviving_world = test.retained.drain.world;
				}
			}

			identities: Service.Session_Identities;
			source_references: s64;
			Service.with_lock(
				*fixture.session.gate,
				#code {
					identities = fixture.session.identities;
					capacity := fixture.session.completions.count + fixture.session.ledger.live[Service.Limit_Name.PENDING_REGISTRATIONS];
					push_allocator(Service.owner_allocator(fixture.session));
					array_reserve(*fixture.session.completions, capacity + xx (cleanup != .NONE));
					if cleanup != .NONE {
						if cleanup == .REPLACED {
							free_probe.memory = fixture.session.completions.data.(*u8) - size_of(Service.Owned_Allocation);
						}

						if cleanup == .UNUSED {
							probe.job.source_capacity = fixture.session.completions.allocated;
						}

						world := fixture.session.registrations[test.retained.drain.world.slot].world;
						free_probe.source = world.members[0].source;
						source_references = free_probe.source.references;
					}

					fixture.session.completions.allocated = capacity;
					if retry {
						probe.job.source_capacity = max(8, (capacity + 1) * 2);
					}

					fixture.session.faults.completion_allocation_hook = completion_capacity_probe;
					fixture.session.faults.completion_allocation_data = *probe;
					if cleanup != .NONE {
						fixture.session.faults.completion_allocation_hook = completion_cleanup_probe;
						fixture.session.faults.completion_allocation_data = *cleanup_probe;
					}
				}
			);

			if cleanup == .REPLACED {
				Service.with_lock(
					*allocation_ledger.gate,
					#code {
						assert(!allocation_ledger.pool_cleanup);
						allocation_ledger.pool_cleanup = *free_probe;
					}
				);
			}

			ok, waiter, error, terminal := admit_test_waiter(test);
			if cleanup != .NONE {
				assert_query_backing_cleanup(*free_probe, *probe, probe.allocations, false, source_references);
			}

			retired := action == .RELEASE_QUERY_WORLD || action == .REPLACE_WAITER_TICKET;
			closed := action == .REQUEST_SHUTDOWN;
			winner := action == .COMPLETE_WAITER_TICKET || action == .REPLACE_HELD_SOURCE || K == .TICKET && closed;
			exhausted := action == .EXHAUST_OPERATION_COUNTER;
			quota := action == .TAKE_RETAIN_CAPACITY || action == .TAKE_OPERATION_CAPACITY
				|| action == .TAKE_PENDING_CAPACITY || action == .TAKE_COMPLETION_CAPACITY;
			admitted := !!waiter.owner_token;
			assert(
				ok == (winner || !retired && !closed && !exhausted && !quota && !fail),
				tprint(
					"Completion backing: source %, action %, failure %, ok %, terminal %, allocations %, error %",
					K,
					action,
					fail,
					ok,
					terminal,
					probe.allocations,
					error.code
				)
			);
			assert(
				terminal == winner && admitted == (ok && !terminal)
				&& probe.gate_progress && probe.job.ok && !probe.source_active_admissions,
				tprint(
					"Completion winner: source %, action %, failure %, terminal %, winner %, admitted %, progress %, job %, active %",
					K,
					action,
					fail,
					terminal,
					winner,
					admitted,
					probe.gate_progress,
					probe.job.ok,
					probe.source_active_admissions
				)
			);
			assert(
				probe.allocations == (ifx retry then 2 else 1),
				tprint("Completion allocations: source %, action %, failure %, count %", K, action, fail, probe.allocations)
			);
			if !ok {
				if retired {
					assert(error.code == .INVALID_HANDLE && error.handle_kind == K);
				} else if closed {
					assert(error.code == .SERVICE_CLOSED);
				} else if quota && !fail {
					assert(error.code == .ADMISSION_DENIED && error.admission.kind == .LIMIT);
					name := ifx action == .TAKE_RETAIN_CAPACITY
						then Service.Limit_Name.LIVE_HANDLES
						else ifx action == .TAKE_OPERATION_CAPACITY
							then .IN_FLIGHT_OPERATIONS
							else ifx action == .TAKE_PENDING_CAPACITY
								then .PENDING_REGISTRATIONS
								else .COMPLETION_RECORDS;
					assert(error.admission.limit == name);
				} else {
					assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
				}
			}

			Service.with_lock(
				*fixture.session.gate,
				#code {
					fixture.session.faults.completion_allocation_hook = null;
					fixture.session.faults.completion_allocation_data = null;
					assert(!fixture.session.active_admissions);
					assert(fixture.session.identities.operation_counter.next == probe.callback_identities.operation_counter.next + xx (K == .WORLD && ok));
					assert(fixture.session.operations.count == probe.callback_operations + xx (K == .WORLD && admitted));
					assert(fixture.session.tasks.count == probe.callback_tasks && fixture.session.worlds.count == probe.callback_worlds);
					for probe.waiter_ledger.live {
						charged := admitted && (it_index == Service.Limit_Name.LIVE_HANDLES.(s64)
							|| it_index == Service.Limit_Name.PENDING_REGISTRATIONS.(s64)
							|| it_index == Service.Limit_Name.COMPLETION_RECORDS.(s64)
							|| K == .WORLD && it_index == Service.Limit_Name.IN_FLIGHT_OPERATIONS.(s64));
						assert(fixture.session.ledger.live[it_index] == it + xx charged);
						expected_reserved := ifx (
							closed && fixture.session.lifecycle == .STOPPED
							&& it_index == Service.Limit_Name.IN_FLIGHT_OPERATIONS.(s64)
						)
							then 0
							else probe.waiter_ledger.reserved[it_index];
						assert(fixture.session.ledger.reserved[it_index] == expected_reserved);
					}

					assert(fixture.session.completions.allocated - fixture.session.completions.count >= fixture.session.ledger.live[Service.Limit_Name.PENDING_REGISTRATIONS]);
					if exhausted {
						fixture.session.identities.operation_counter = identities.operation_counter;
					}
				}
			);

			if admitted {
				release(fixture, waiter);
			}

			for probe.job.competing_waiters {
				release(fixture, it);
			}

			array_free(probe.job.competing_waiters);
			if probe.job.replacement_world.owner_token {
				release(fixture, probe.job.replacement_world);
			}

			if probe.job.replacement_ticket.owner_token {
				release(fixture, probe.job.replacement_ticket);
			}

			finish_waiter_admission(test, source_released = retired);
		}
	}

	print(
		"X5 waiter completion backing winners/retry (%, direct %, cleanup %, control %) \e[92mPASS\e[0m\n",
		K,
		direct,
		cleanup,
		cleanup_control
	);
}

test_waiter_completion_backing :: ($K: Service.Handle_Kind) {
	Winner :: enum {
		PUBLICATION;
		CANCELLATION;
		SHUTDOWN;
		RELEASE;
		REJECTION;
	}
	for winner: Winner.[.PUBLICATION, .CANCELLATION, .SHUTDOWN, .RELEASE, .REJECTION] {
		fail := winner == .REJECTION;
		test := prepared_waiter_admission(K, .REUSE);
		fixture := test.retained.drain.fixture;
		probe := Registration_Probe.{fail_at = (ifx fail then 1), job_at = 0};
		before: Service.Resource_Ledger;
		identities: Service.Session_Identities;
		queued: s64;
		Service.with_lock(
			*fixture.session.gate,
			#code {
				before = fixture.session.ledger;
				identities = fixture.session.identities;
				queued = fixture.session.completions.count;
				capacity := queued + before.live[Service.Limit_Name.PENDING_REGISTRATIONS];
				push_allocator(Service.owner_allocator(fixture.session));
				array_reserve(*fixture.session.completions, capacity);
				fixture.session.completions.allocated = capacity;
				fixture.session.faults.completion_allocation_hook = registration_allocation_probe;
				fixture.session.faults.completion_allocation_data = *probe;
			}
		);

		ok, waiter, error, terminal := admit_test_waiter(test);
		assert(ok == !fail && !terminal && probe.allocations == 1);
		Service.with_lock(
			*fixture.session.gate,
			#code {
				assert(fixture.session.completions.count == queued);
				if fail {
					assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
					assert(!waiter.owner_token);
					assert(fixture.session.identities.operation_counter.next == identities.operation_counter.next);
					for before.live {
						assert(fixture.session.ledger.live[it_index] == it && fixture.session.ledger.reserved[it_index] == before.reserved[it_index]);
					}
				} else {
					pending := fixture.session.ledger.live[Service.Limit_Name.PENDING_REGISTRATIONS];
					assert(pending == before.live[Service.Limit_Name.PENDING_REGISTRATIONS] + 1);
					assert(fixture.session.completions.allocated - queued >= pending);
					fixture.session.completions.allocated = queued + pending;
				}

				probe.allocations = 0;
				probe.fail_at = 1;
			}
		);

		if winner == .PUBLICATION {
			Service.resume_pause(fixture.session, .PUBLICATION);
			observation := await(fixture, waiter);
			#if K == .TICKET {
				assert(observation.update.kind == .PUBLISHED);
			} else {
				assert(observation.query.kind == .AVAILABLE);
			}

			Service.free_observation(*observation);
		} else if winner == .CANCELLATION {
			cancelled, outcome := Service.cancel_waiter(fixture.host.service, waiter);
			assert(cancelled && !outcome.already_terminal);
			#if K == .TICKET {
				assert(outcome.observation.update.kind == .CANCELLED && outcome.observation.update.cancellation == .CALLER);
			} else {
				assert(outcome.observation.query.kind == .CANCELLED && outcome.observation.query.cancellation == .CALLER);
			}

			Service.free_observation(*outcome.observation);
		} else if winner == .SHUTDOWN {
			requested, shutdown := Service.request_shutdown(fixture.host.service, fixture.host.session);
			assert(requested);
			observation := await(fixture, waiter);
			#if K == .TICKET {
				assert(observation.update.kind == .CANCELLED && observation.update.cancellation == .SHUTDOWN);
			} else {
				assert(observation.query.kind == .CANCELLED && observation.query.cancellation == .SHUTDOWN);
			}

			Service.free_observation(*observation);
			release(fixture, shutdown);
		}

		if ok {
			if winner == .RELEASE {
				release(fixture, waiter);
			}

			Service.with_lock(
				*fixture.session.gate,
				#code {
					pending := fixture.session.ledger.live[Service.Limit_Name.PENDING_REGISTRATIONS];
					expected := queued + before.live[Service.Limit_Name.PENDING_REGISTRATIONS] + (winner != .RELEASE).(s64);
					assert(fixture.session.completions.count + pending == expected);
					matching: s64;
					for fixture.session.completions {
						if it.slot == waiter.slot {
							matching += 1;
						}
					}

					assert(matching == (winner != .RELEASE).(s64));
				}
			);

			if winner != .RELEASE {
				release(fixture, waiter);
			}
			assert(!probe.allocations);
		}

		Service.with_lock(
			*fixture.session.gate,
			#code {
				fixture.session.faults.completion_allocation_hook = null;
				fixture.session.faults.completion_allocation_data = null;
			}
		);
		finish_waiter_admission(test);
	}

	print("X5 waiter completion backing rejection/publication/cancellation/shutdown/release at capacity (%) \e[92mPASS\e[0m\n", K);
}

test_waiter_observation_cleanup :: ($K: Service.Handle_Kind, scenario: string = "partial", direct := false, cleanup_control: s64 = 0) {
	#assert K == .WORLD || K == .TICKET;
	assert(cleanup_control >= 0 && cleanup_control <= 2 && !(direct && cleanup_control == 2));
	allocation_count := ifx K == .WORLD
		then 5
		else 6;
	for 1..allocation_count {
		capture_at := it;
		if scenario == "partial" && capture_at == allocation_count {
			continue;
		}


		test := prepared_waiter_admission(K, .REUSE);
		fixture := test.retained.drain.fixture;
		free_probe := Pool_Cleanup_Probe.{
			fixture = fixture,
			world = test.retained.drain.world,
			source_bytes = xx "answer :: 42;",
			capture_at = capture_at,
			direct = direct,
			suppress_callback = cleanup_control == 1,
			hold_heap_gate = cleanup_control == 2,
			allocate = true,
			mutate = true,
		};

		probe := Registration_Probe.{
			fail_at = ifx scenario == "partial" then capture_at + 1,
			job_at = ifx scenario == "rejected" then allocation_count,
			cleanup = *free_probe,
			direct = direct,
			track_source = true,
			job = .{
				drain = test.retained.drain,
				action = ifx scenario == "rejected"
					then ifx K == .WORLD
						then Output_Action.EXHAUST_OPERATION_COUNTER
						else .TAKE_PENDING_CAPACITY,
			},
		};

		cleanup_probe := Source_Candidate_Join_Probe.{probe = *probe, cleanup = *free_probe};
		if free_probe.hold_heap_gate {
			init(*free_probe.heap_entered);
		}

		source_references: s64;
		ticket_registrations: s64;
		pending_limit: s64;
		operation_counter: Service.Identity_Counter;
		result_counter: Service.Identity_Counter;
		Service.with_lock(
			*fixture.session.gate,
			#code {
				world := fixture.session.registrations[test.retained.drain.world.slot].world;
				free_probe.source = world.members[0].source;
				source_references = free_probe.source.references;
				probe.waiter_ledger = fixture.session.ledger;
				pending_limit = fixture.session.ledger.limits.values[Service.Limit_Name.PENDING_REGISTRATIONS];
				operation_counter = fixture.session.identities.operation_counter;
				result_counter = fixture.session.identities.result_counter;
				#if K == .WORLD {
					fixture.session.faults.query_waiter_observation_allocation_hook = source_candidate_join_race_probe;
					fixture.session.faults.query_waiter_observation_allocation_data = *cleanup_probe;
				} else {
					ticket_registrations = fixture.session.registrations[test.source.slot].operation.registrations;
					fixture.session.faults.ticket_waiter_observation_allocation_hook = source_candidate_join_race_probe;
					fixture.session.faults.ticket_waiter_observation_allocation_data = *cleanup_probe;
				}
			}
		);

		ok, waiter, error, terminal := admit_test_waiter(test);
		rejected := scenario == "partial" || scenario == "rejected";
		assert(ok == !rejected && !terminal && !!waiter.owner_token == ok);
		if rejected {
			assert(error.code == .ADMISSION_DENIED);
			if K == .TICKET && scenario == "rejected" {
				assert(error.admission.kind == .LIMIT && error.admission.limit == .PENDING_REGISTRATIONS);
			} else {
				assert(error.admission.kind == .RESOURCE_EXHAUSTED);
			}

			if scenario == "rejected" {
				assert(probe.gate_progress && probe.job.ok);
			}
		} else {
			assert(free_probe.memory && !free_probe.allocation_pending && !free_probe.frees && !free_probe.callbacks);
			free_probe.released_waiter = waiter;
			replacement: Service.Handle(.TICKET);
			shutdown: Service.Handle(.SHUTDOWN);
			if scenario == "cancelled" {
				cancelled_ok, cancelled := Service.cancel_waiter(fixture.host.service, waiter);
				assert(cancelled_ok && !cancelled.already_terminal);
				Service.free_observation(*cancelled.observation);
			} else if scenario == "failed" {
				Service.with_lock(
					*fixture.session.gate,
					#code {
						#if K == .WORLD {
							fixture.session.identities.result_counter.next = Service.U64_MAX;
						} else {
							fixture.session.faults.fail_parse_document = fixture.session.registrations[waiter.slot].observation.documents[0];
						}
					}
				);
			} else if scenario == "superseded" {
				replacement = submit(fixture, "answer :: 99;");
			} else if scenario == "shutdown" {
				shutdown_ok: bool;
				shutdown_ok, shutdown = Service.request_shutdown(fixture.host.service, fixture.host.session);
				assert(shutdown_ok);
			}

			if scenario != "pending" {
				Service.resume_pause(fixture.session, .PUBLICATION);
				observation := await(fixture, waiter);
				#if K == .WORLD {
					if scenario == {
						case "available";
							assert(observation.query.kind == .AVAILABLE && !!observation.query.result_identity.count);

						case "cancelled";
							assert(observation.query.kind == .CANCELLED && !observation.query.result_identity.count);

						case "failed";
							assert(observation.query.kind == .FAILED && !observation.query.result_identity.count);
							assert(observation.query.failure.stage == .PUBLICATION && observation.query.failure.code == .RESOURCE_LIMIT);
					}
				} else {
					if scenario == {
						case "published";
							assert(observation.update.kind == .PUBLISHED && !!observation.update.world_identity.count && !observation.update.successor.count);

						case "superseded";
							assert(observation.update.kind == .SUPERSEDED && !!observation.update.successor.count && !observation.update.world_identity.count);
							Service.with_lock(
								*fixture.session.gate,
								#code {
									identity := fixture.session.registrations[replacement.slot].operation.identity;
									assert(Service.bytes_equal(observation.update.successor.([]u8), identity.([]u8)));
								}
							);

						case "cancelled"; #through;
						case "shutdown";
							assert(observation.update.kind == .CANCELLED && !observation.update.world_identity.count && !observation.update.successor.count);
							assert(observation.update.cancellation == (ifx scenario == "cancelled" then Service.Cancellation_Reason.CALLER else .SHUTDOWN));

						case "failed";
							assert(observation.update.kind == .FAILED && !observation.update.world_identity.count && !observation.update.successor.count);
							assert(observation.update.failure.stage == .CONVERSION && observation.update.failure.code == .INVALID_EVIDENCE);
					}

					settled := await(fixture, test.source);
					Service.free_observation(*settled);
				}

				if replacement.owner_token {
					published := await(fixture, replacement);
					assert(published.update.kind == .PUBLISHED);
					Service.free_observation(*published);
					release(fixture, replacement);
				}

				if shutdown.owner_token {
					stopped := await(fixture, shutdown);
					Service.free_observation(*stopped);
					release(fixture, shutdown);
				}

				Service.free_observation(*observation);
				drained := await(fixture, test.retained.drain.second);
				Service.free_observation(*drained);
			}

			Service.with_lock(
				*fixture.session.gate,
				#code {
					registration := fixture.session.registrations[waiter.slot];
					#if K == .WORLD {
						assert(!!registration.observation.query.result_identity.data);
					} else {
						assert(registration.observation.update.world_identity.data && registration.observation.update.successor.data);
					}

					probe.waiter_ledger = fixture.session.ledger;
					probe.waiter_ledger.live[Service.Limit_Name.LIVE_HANDLES] -= 1;
					if !registration.terminal {
						probe.waiter_ledger.live[Service.Limit_Name.PENDING_REGISTRATIONS] -= 1;
						#if K == .WORLD {
							probe.waiter_ledger.live[Service.Limit_Name.IN_FLIGHT_OPERATIONS] -= 1;
						}
					}

					if !registration.delivered {
						probe.waiter_ledger.live[Service.Limit_Name.COMPLETION_RECORDS] -= 1;
					}

					source_references = free_probe.source.references;
				}
			);

			release(fixture, waiter);
		}

		allocations := ifx scenario == "partial"
			then capture_at + 1
			else allocation_count;
		assert_query_backing_cleanup(*free_probe, *probe, allocations, false, source_references);
		if !rejected && !free_probe.suppress_callback {
			assert(free_probe.waiter_invalidated);
		}

		Service.with_lock(
			*fixture.session.gate,
			#code {
				#if K == .WORLD {
					fixture.session.faults.query_waiter_observation_allocation_hook = null;
					fixture.session.faults.query_waiter_observation_allocation_data = null;
				} else {
					fixture.session.faults.ticket_waiter_observation_allocation_hook = null;
					fixture.session.faults.ticket_waiter_observation_allocation_data = null;
					assert(fixture.session.registrations[test.source.slot].operation.registrations == ticket_registrations);
				}

				assert(!fixture.session.active_admissions);
				expected_operation_next := operation_counter.next + xx (K == .WORLD && ok)
					+ xx (scenario == "superseded") + xx (scenario == "shutdown");
				if K == .WORLD && scenario == "rejected" {
					expected_operation_next = Service.U64_MAX;
				}

				assert(fixture.session.identities.operation_counter.next == expected_operation_next);
				for Service.Limit_Name.[.LIVE_HANDLES, .IN_FLIGHT_OPERATIONS, .PENDING_REGISTRATIONS, .COMPLETION_RECORDS] {
					assert(fixture.session.ledger.live[it] == probe.waiter_ledger.live[it]);
					assert(fixture.session.ledger.reserved[it] == probe.waiter_ledger.reserved[it]);
				}

				if K == .WORLD && scenario == "rejected" {
					fixture.session.identities.operation_counter = operation_counter;
				}

				if K == .WORLD && scenario == "failed" {
					fixture.session.identities.result_counter = result_counter;
				}

				#if K == .TICKET {
					fixture.session.ledger.limits.values[Service.Limit_Name.PENDING_REGISTRATIONS] = pending_limit;
					fixture.session.faults.fail_parse_document = .[];
				}
			}
		);

		finish_waiter_admission(test);
	}

	print("X5 waiter observation % % actual-free (direct %, control %) \e[92mPASS\e[0m\n", K, scenario, direct, cleanup_control);
}

test_query_waiter_observation_terminal :: () {
	for Output_Action.[.REJECT_ACTIVE_RELEASE, .CANCEL_WAITER, .REQUEST_SHUTDOWN, .EXHAUST_RESULT_COUNTER, .RELEASE_WAITER] {
		action := it;
		test := prepared_waiter_admission(.WORLD, .REUSE);
		fixture := test.retained.drain.fixture;
		ok, waiter, error, terminal := admit_test_waiter(test);
		assert(ok && !terminal);
		backing: Service.Observation;
		result_counter: Service.Identity_Counter;
		Service.with_lock(
			*fixture.session.gate,
			#code {
				backing = fixture.session.registrations[waiter.slot].observation;
				result_counter = fixture.session.identities.result_counter;
				assert(backing.operation_identity.count && backing.world_identity.count && backing.document.count);
				assert(backing.context_identity.count && backing.query.result_identity.count);
				if action == .EXHAUST_RESULT_COUNTER {
					fixture.session.identities.result_counter.next = Service.U64_MAX;
				}
			}
		);

		if action == .CANCEL_WAITER {
			cancelled_ok, cancelled := Service.cancel_waiter(fixture.host.service, waiter);
			assert(cancelled_ok && !cancelled.already_terminal);
			Service.free_observation(*cancelled.observation);
		} else if action == .REQUEST_SHUTDOWN {
			shutdown_ok, shutdown := Service.request_shutdown(fixture.host.service, fixture.host.session);
			assert(shutdown_ok);
			release(fixture, shutdown);
		} else if action == .RELEASE_WAITER {
			release(fixture, waiter);
		}

		Service.resume_pause(fixture.session, .PUBLICATION);
		if action != .RELEASE_WAITER {
			observation := await(fixture, waiter);
			cancelled := action == .CANCEL_WAITER || action == .REQUEST_SHUTDOWN;
			if cancelled {
				assert(observation.query.kind == .CANCELLED && !observation.query.result_identity.count);
				assert(observation.query.cancellation == (ifx action == .CANCEL_WAITER then Service.Cancellation_Reason.CALLER else .SHUTDOWN));
			} else if action == .EXHAUST_RESULT_COUNTER {
				assert(observation.query.kind == .FAILED && !observation.query.result_identity.count);
				assert(observation.query.failure.stage == .PUBLICATION && observation.query.failure.code == .RESOURCE_LIMIT);
			} else {
				assert(observation.query.kind == .AVAILABLE && !!observation.query.result_identity.count);
			}

			Service.with_lock(
				*fixture.session.gate,
				#code {
					current := fixture.session.registrations[waiter.slot];
					assert(current.terminal && current.observation.operation_identity.data == backing.operation_identity.data);
					assert(current.observation.world_identity.data == backing.world_identity.data && current.observation.document.data == backing.document.data);
					assert(current.observation.context_identity.data == backing.context_identity.data);
					assert(current.observation.query.result_identity.data == backing.query.result_identity.data);
					assert(Service.bytes_equal(current.observation.operation_identity.([]u8), observation.operation_identity.([]u8)));
					assert(Service.bytes_equal(current.observation.world_identity.([]u8), observation.world_identity.([]u8)));
					assert(Service.bytes_equal(current.observation.document, observation.document));
					assert(Service.bytes_equal(current.observation.context_identity, observation.context_identity));
					assert(Service.bytes_equal(current.observation.query.result_identity.([]u8), observation.query.result_identity.([]u8)));
					if action == .EXHAUST_RESULT_COUNTER {
						fixture.session.identities.result_counter = result_counter;
					}
				}
			);
			Service.free_observation(*observation);
			release(fixture, waiter);
		} else {
			observed_ok, unused, stale := Service.poll(fixture.host.service, waiter);
			assert(!observed_ok && stale.code == .INVALID_HANDLE && stale.handle_kind == .WAITER);
		}

		finish_waiter_admission(test);
	}

	print("X5 query waiter prepared observation completion/cancellation/shutdown/failure/release \e[92mPASS\e[0m\n");
}

test_query_waiter_observation_backing :: () {
	for 0..5 {
		fail_at := it;
		test := prepared_waiter_admission(.WORLD, .REUSE);
		fixture := test.retained.drain.fixture;
		probe := Registration_Probe.{fail_at = fail_at, job_at = 0};
		before: Service.Resource_Ledger;
		identities: Service.Session_Identities;
		operations: s64;
		Service.with_lock(
			*fixture.session.gate,
			#code {
				before = fixture.session.ledger;
				identities = fixture.session.identities;
				operations = fixture.session.operations.count;
				fixture.session.faults.query_waiter_observation_allocation_hook = registration_allocation_probe;
				fixture.session.faults.query_waiter_observation_allocation_data = *probe;
			}
		);

		ok, waiter, error, terminal := admit_test_waiter(test);
		assert(ok == !fail_at && !terminal);
		assert(probe.allocations == (ifx fail_at then fail_at else 5));
		Service.with_lock(
			*fixture.session.gate,
			#code {
				fixture.session.faults.query_waiter_observation_allocation_hook = null;
				fixture.session.faults.query_waiter_observation_allocation_data = null;
				assert(fixture.session.identities.operation_counter.next == identities.operation_counter.next + xx ok);
				assert(fixture.session.operations.count == operations + xx ok);
				if fail_at {
					assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED && !waiter.owner_token);
					for before.live {
						assert(fixture.session.ledger.live[it_index] == it && fixture.session.ledger.reserved[it_index] == before.reserved[it_index]);
					}
				}
			}
		);

		if fail_at {
			retry_ok, retried, retry_error, retry_terminal := admit_test_waiter(test);
			assert(retry_ok && !retry_terminal);
			waiter = retried;
		}

		Service.resume_pause(fixture.session, .PUBLICATION);
		observation := await(fixture, waiter);
		assert(observation.query.kind == .AVAILABLE && !!observation.query.result_identity.count);
		Service.free_observation(*observation);
		release(fixture, waiter);
		finish_waiter_admission(test);
	}

	print("X5 query waiter observation allocation failure/retry/fanout \e[92mPASS\e[0m\n");
}

test_ticket_waiter_observation_terminal :: () {
	for string.["published", "superseded", "cancelled", "shutdown", "failed", "released"] {
		scenario := it;
		test := prepared_waiter_admission(.TICKET, .REUSE);
		fixture := test.retained.drain.fixture;
		ok, waiter, error, terminal := admit_test_waiter(test);
		assert(ok && !terminal);
		backing: Service.Observation;
		probe := Registration_Probe.{fail_at = 1, job_at = 0};
		Service.with_lock(
			*fixture.session.gate,
			#code {
				backing = fixture.session.registrations[waiter.slot].observation;
				assert(backing.operation_identity.count && backing.provider_frontier.count && backing.documents.count);
				assert(backing.update.world_identity.count && backing.update.successor.count);
				fixture.session.faults.ticket_waiter_observation_allocation_hook = registration_allocation_probe;
				fixture.session.faults.ticket_waiter_observation_allocation_data = *probe;
				if scenario == "failed" {
					fixture.session.faults.fail_parse_document = backing.documents[0];
				}
			}
		);

		replacement: Service.Handle(.TICKET);
		if scenario == {
			case "superseded";
				replacement = submit(fixture, "answer :: 99;");
			case "cancelled";
				cancelled_ok, cancelled := Service.cancel_waiter(fixture.host.service, waiter);
				assert(cancelled_ok && !cancelled.already_terminal);
				Service.free_observation(*cancelled.observation);
			case "shutdown";
				shutdown_ok, shutdown := Service.request_shutdown(fixture.host.service, fixture.host.session);
				assert(shutdown_ok);
				release(fixture, shutdown);
			case "released";
				release(fixture, waiter);
		}

		Service.resume_pause(fixture.session, .PUBLICATION);
		if scenario != "released" {
			observation := await(fixture, waiter);
			if scenario == {
				case "published";
					assert(observation.update.kind == .PUBLISHED && !!observation.update.world_identity.count && !observation.update.successor.count);

				case "superseded";
					assert(observation.update.kind == .SUPERSEDED && !!observation.update.successor.count && !observation.update.world_identity.count);
					Service.with_lock(
						*fixture.session.gate,
						#code {
							identity := fixture.session.registrations[replacement.slot].operation.identity;
							assert(Service.bytes_equal(observation.update.successor.([]u8), identity.([]u8)));
						}
					);

				case "cancelled"; #through;
				case "shutdown";
					assert(observation.update.kind == .CANCELLED && !observation.update.world_identity.count && !observation.update.successor.count);
					assert(observation.update.cancellation == (ifx scenario == "cancelled" then Service.Cancellation_Reason.CALLER else .SHUTDOWN));

				case "failed";
					assert(observation.update.kind == .FAILED && !observation.update.world_identity.count && !observation.update.successor.count);
					assert(observation.update.failure.stage == .CONVERSION && observation.update.failure.code == .INVALID_EVIDENCE);
			}

			Service.with_lock(
				*fixture.session.gate,
				#code {
					current := fixture.session.registrations[waiter.slot];
					assert(current.terminal && current.observation.operation_identity.data == backing.operation_identity.data);
					assert(current.observation.provider_frontier.data == backing.provider_frontier.data && current.observation.documents.data == backing.documents.data);
					assert(current.observation.update.world_identity.data == backing.update.world_identity.data);
					assert(current.observation.update.successor.data == backing.update.successor.data);
					assert(Service.bytes_equal(current.observation.operation_identity.([]u8), observation.operation_identity.([]u8)));
					assert(Service.bytes_equal(current.observation.provider_frontier, observation.provider_frontier));
					assert(Service.bytes_equal(current.observation.update.world_identity.([]u8), observation.update.world_identity.([]u8)));
					assert(Service.bytes_equal(current.observation.update.successor.([]u8), observation.update.successor.([]u8)));
					for current.observation.documents {
						assert(it.data == backing.documents[it_index].data && Service.bytes_equal(it, observation.documents[it_index]));
					}
				}
			);

			Service.free_observation(*observation);
			release(fixture, waiter);
		} else {
			observed_ok, unused, stale := Service.poll(fixture.host.service, waiter);
			assert(!observed_ok && stale.code == .INVALID_HANDLE && stale.handle_kind == .WAITER);
		}

		assert(!probe.allocations);
		Service.with_lock(
			*fixture.session.gate,
			#code {
				fixture.session.faults.ticket_waiter_observation_allocation_hook = null;
				fixture.session.faults.ticket_waiter_observation_allocation_data = null;
				fixture.session.faults.fail_parse_document = .[];
			}
		);

		if replacement.owner_token {
			release(fixture, replacement);
		}

		finish_waiter_admission(test);
	}

	print("X5 ticket waiter prepared observation publication/supersession/cancellation/shutdown/failure/release \e[92mPASS\e[0m\n");
}

test_ticket_waiter_observation_interleavings :: (direct := false) {
	for Output_Action.[
		.REJECT_ACTIVE_RELEASE,
		.REQUEST_SHUTDOWN,
		.TAKE_RETAIN_CAPACITY,
		.TAKE_PENDING_CAPACITY,
		.TAKE_COMPLETION_CAPACITY,
		.COMPLETE_WAITER_TICKET,
		.REPLACE_WAITER_TICKET,
		.REPLACE_HELD_SOURCE
	] {
		action := it;
		for 1..6 {
			job_at := it;
			for bool.[false, true] {
				fail := it;
				test := prepared_waiter_admission(.TICKET, .REUSE);
				fixture := test.retained.drain.fixture;
				probe := Registration_Probe.{
					fail_at = ifx fail then job_at,
					job_at = job_at,
					direct = direct,
					track_source = true,
					job = .{
						drain = test.retained.drain,
						action = action,
					},
				};

				probe.job.drain.ticket = test.source;
				registrations: s64;
				Service.with_lock(
					*fixture.session.gate,
					#code {
						registrations = fixture.session.registrations[test.source.slot].operation.registrations;
						fixture.session.faults.ticket_waiter_observation_allocation_hook = registration_allocation_probe;
						fixture.session.faults.ticket_waiter_observation_allocation_data = *probe;
					}
				);

				ok, waiter, error, terminal := admit_test_waiter(test);
				retired := action == .REPLACE_WAITER_TICKET;
				winner := action == .REQUEST_SHUTDOWN || action == .COMPLETE_WAITER_TICKET || action == .REPLACE_HELD_SOURCE;
				quota := action == .TAKE_RETAIN_CAPACITY || action == .TAKE_PENDING_CAPACITY || action == .TAKE_COMPLETION_CAPACITY;
				admitted := !!waiter.owner_token;
				assert(ok == (winner || !retired && !quota && !fail));
				assert(terminal == winner && admitted == (ok && !terminal));
				assert(probe.allocations == (ifx fail then job_at else 6));
				assert(probe.gate_progress && probe.job.ok && !probe.source_active_admissions);
				if !ok {
					if retired {
						assert(error.code == .INVALID_HANDLE && error.handle_kind == .TICKET);
					} else if quota && !fail {
						assert(error.code == .ADMISSION_DENIED && error.admission.kind == .LIMIT);
						name := ifx action == .TAKE_RETAIN_CAPACITY
							then Service.Limit_Name.LIVE_HANDLES
							else ifx action == .TAKE_PENDING_CAPACITY
								then .PENDING_REGISTRATIONS
								else .COMPLETION_RECORDS;
						assert(error.admission.limit == name);
					} else {
						assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
					}
				}

				Service.with_lock(
					*fixture.session.gate,
					#code {
						fixture.session.faults.ticket_waiter_observation_allocation_hook = null;
						fixture.session.faults.ticket_waiter_observation_allocation_data = null;
						assert(fixture.session.identities.operation_counter.next == probe.callback_identities.operation_counter.next);
						assert(fixture.session.identities.world_counter.next == probe.callback_identities.world_counter.next);
						assert(!fixture.session.active_admissions);
						if !retired {
							assert(fixture.session.registrations[test.source.slot].operation.registrations == registrations + xx admitted);
						}

						for probe.waiter_ledger.live {
							charged := admitted && (it_index == Service.Limit_Name.LIVE_HANDLES.(s64)
								|| it_index == Service.Limit_Name.PENDING_REGISTRATIONS.(s64)
								|| it_index == Service.Limit_Name.COMPLETION_RECORDS.(s64));
							assert(fixture.session.ledger.live[it_index] == it + xx charged);
							expected_reserved := ifx (
								action == .REQUEST_SHUTDOWN && fixture.session.lifecycle == .STOPPED
								&& it_index == Service.Limit_Name.IN_FLIGHT_OPERATIONS.(s64)
							)
								then 0
								else probe.waiter_ledger.reserved[it_index];
							assert(fixture.session.ledger.reserved[it_index] == expected_reserved);
						}
					}
				);

				if admitted {
					release(fixture, waiter);
				}

				if probe.job.replacement_ticket.owner_token {
					release(fixture, probe.job.replacement_ticket);
				}

				finish_waiter_admission(test, source_released = retired);
			}
		}
	}

	print("X5 ticket waiter observation allocation winners/pin (direct %) \e[92mPASS\e[0m\n", direct);
}

test_ticket_waiter_observation_backing :: () {
	for 0..6 {
		fail_at := it;
		test := prepared_waiter_admission(.TICKET, .REUSE);
		fixture := test.retained.drain.fixture;
		probe := Registration_Probe.{fail_at = fail_at, job_at = 0};
		before: Service.Resource_Ledger;
		registrations: s64;
		Service.with_lock(
			*fixture.session.gate,
			#code {
				before = fixture.session.ledger;
				registrations = fixture.session.registrations[test.source.slot].operation.registrations;
				fixture.session.faults.ticket_waiter_observation_allocation_hook = registration_allocation_probe;
				fixture.session.faults.ticket_waiter_observation_allocation_data = *probe;
			}
		);

		ok, waiter, error, terminal := admit_test_waiter(test);
		assert(ok == !fail_at && !terminal);
		assert(probe.allocations == (ifx fail_at then fail_at else 6));
		Service.with_lock(
			*fixture.session.gate,
			#code {
				fixture.session.faults.ticket_waiter_observation_allocation_hook = null;
				fixture.session.faults.ticket_waiter_observation_allocation_data = null;
				assert(fixture.session.registrations[test.source.slot].operation.registrations == registrations + xx ok);
				if fail_at {
					assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED && !waiter.owner_token);
					for before.live {
						assert(fixture.session.ledger.live[it_index] == it && fixture.session.ledger.reserved[it_index] == before.reserved[it_index]);
					}
				}
			}
		);

		if fail_at {
			retry_ok, retried, retry_error, retry_terminal := admit_test_waiter(test);
			assert(retry_ok && !retry_terminal);
			waiter = retried;
		}

		Service.resume_pause(fixture.session, .PUBLICATION);
		observation := await(fixture, waiter);
		assert(observation.update.kind == .PUBLISHED && !!observation.update.world_identity.count);
		Service.free_observation(*observation);
		release(fixture, waiter);
		finish_waiter_admission(test);
	}

	print("X5 ticket waiter observation allocation failure/retry/fanout \e[92mPASS\e[0m\n");
}

test_query_operation_checks :: () {
	test_ticket_waiter_observation_backing();
	test_ticket_waiter_observation_terminal();
	test_query_waiter_observation_backing();
	test_query_waiter_observation_terminal();
	test_waiter_completion_backing(.TICKET);
	test_waiter_completion_backing(.WORLD);
	test_query_result_backing();
	test_query_result_backing(counter = 1);
	test_query_result_backing(counter = 2);
	test_query_result_interleavings();
	test_query_result_interleavings(direct = true);
	test_terminal_query_owner_backing();
	test_terminal_query_identity_interleavings(counter = 1);
	test_terminal_query_identity_interleavings(counter = 2);

	for bool.[false, true] {
		direct := it;
		test_terminal_query_identity_interleavings(direct = direct);
		test_ticket_waiter_observation_interleavings(direct = direct);
		test_waiter_completion_interleavings(.TICKET, direct = direct);
		test_waiter_completion_interleavings(.WORLD, direct = direct);
		for s64.[0, 1, 2] {
			if direct && it == 2 {
				continue;
			}


			control := it;
			for string.["partial", "rejected", "pending", "published", "superseded", "cancelled", "shutdown", "failed"] {
				test_waiter_observation_cleanup(.TICKET, it, direct = direct, cleanup_control = control);
			}

			for string.["partial", "rejected", "pending", "available", "cancelled", "failed"] {
				test_waiter_observation_cleanup(.WORLD, it, direct = direct, cleanup_control = control);
			}

			for Query_Operation_Cleanup.[.REPLACED, .UNUSED, .RETRY] {
				cleanup := it;
				test_waiter_completion_interleavings(.TICKET, direct = direct, cleanup = cleanup, cleanup_control = control);
				test_waiter_completion_interleavings(.WORLD, direct = direct, cleanup = cleanup, cleanup_control = control);
			}
		}

		for Output_Action.[
			.REJECT_ACTIVE_RELEASE,
			.REQUEST_SHUTDOWN,
			.REPLACE_HELD_SOURCE,
			.RELEASE_QUERY_WORLD,
			.TAKE_RETAIN_CAPACITY,
			.TAKE_OPERATION_CAPACITY,
			.TAKE_PENDING_CAPACITY,
			.TAKE_COMPLETION_CAPACITY,
			.EXHAUST_OPERATION_COUNTER
		] {
			test_query_operation_backing(direct = direct, action = it);
			test_query_operation_backing(direct = direct, action = it, task_key = true);
			test_query_operation_backing(direct = direct, action = it, task_join = true);
			test_query_operation_backing(direct = direct, action = it, observation_backing = true);
			action := it;
			for 1..5 {
				test_query_task_key_new_task(direct = direct, full = true, action = action, job_at = it);
			}
		}

		test_query_operation_backing(direct = direct, action = .COMPLETE_WORK, task_join = true);
		test_query_operation_backing(direct = direct, action = .COMPLETE_WORK, task_join = true, late_completion = true);
		test_query_operation_backing(direct = direct, action = .FILL_QUERY_TASK_OPERATIONS, task_join = true);
		test_query_operation_backing(direct = direct, action = .FILL_QUERY_TASK_OPERATIONS, task_join = true, retry_failure = true);
		test_query_operation_backing(direct = direct, task_join = true, late_join = true);
		for s64.[0, 1, 2] {
			if direct && it == 2 {
				continue;
			}


			control := it;
			for 1..5 {
				test_query_task_key_new_task(
					direct = direct,
					full = true,
					action = .EXHAUST_OPERATION_COUNTER,
					job_at = 5,
					cleanup = .PRIVATE,
					cleanup_target = it,
					cleanup_control = control
				);
				test_query_task_key_new_task(
					direct = direct,
					full = true,
					action = .START_QUERY_TASK,
					job_at = it,
					cleanup = .UNUSED,
					cleanup_target = it,
					cleanup_control = control
				);
			}

			for 1..4 {
				test_query_task_key_new_task(
					direct = direct,
					full = true,
					job_at = it + 1,
					cleanup = .PARTIAL,
					cleanup_target = it,
					cleanup_control = control
				);
			}

			for 4..5 {
				test_query_task_key_new_task(
					direct = direct,
					full = true,
					cleanup = .REPLACED,
					cleanup_target = it,
					cleanup_control = control
				);
				test_query_task_key_new_task(
					direct = direct,
					full = true,
					action = ifx it == 4
						then .SPARE_SOURCE_TASK_CAPACITY
						else .SPARE_SOURCE_READY_CAPACITY,
					job_at = it,
					cleanup = .UNUSED,
					cleanup_target = it,
					cleanup_control = control
				);
				test_query_task_key_new_task(
					direct = direct,
					job_at = 4,
					late_capacity = true,
					ready_capacity = it == 5,
					cleanup = .REPLACED,
					cleanup_target = it,
					cleanup_control = control
				);
			}

			for 1..2 {
				test_query_operation_backing(direct = direct, operation_cleanup = .PARTIAL, cleanup_target = it, cleanup_control = control);
			}

			for s64.[1, 2, 4] {
				test_query_operation_backing(
					direct = direct,
					action = .EXHAUST_OPERATION_COUNTER,
					late_counter = true,
					operation_cleanup = .PRIVATE,
					cleanup_target = it,
					cleanup_control = control
				);
			}

			test_query_operation_backing(direct = direct, operation_cleanup = .REPLACED, cleanup_control = control);
			test_query_operation_backing(
				direct = direct,
				action = .SPARE_QUERY_OPERATION_CAPACITY,
				operation_cleanup = .UNUSED,
				cleanup_target = 3,
				cleanup_control = control
			);
			test_query_operation_backing(
				direct = direct,
				action = .FILL_QUERY_OPERATION_CAPACITY,
				operation_cleanup = .RETRY,
				cleanup_target = 3,
				cleanup_control = control
			);

			for Source_Candidate_Join_Cleanup.[.REPLACED_OPERATIONS, .UNUSED_OPERATIONS, .PARTIAL_OPERATIONS, .RETRY_OPERATIONS, .PUBLISHED_OPERATIONS] {
				cleanup := it;
				action := ifx cleanup == .PARTIAL_OPERATIONS
					then Output_Action.EXHAUST_OPERATION_COUNTER
					else ifx cleanup == .RETRY_OPERATIONS
						then .FILL_QUERY_TASK_OPERATIONS
						else ifx cleanup == .PUBLISHED_OPERATIONS
							then .COMPLETE_WORK
							else .REJECT_ACTIVE_RELEASE;
				test_query_operation_backing(direct = direct, action = action, task_join = true, cleanup = cleanup, cleanup_control = control);
			}

			test_query_operation_backing(
				direct = direct,
				action = .COMPLETE_WORK,
				task_join = true,
				late_completion = true,
				cleanup = .PUBLISHED_OPERATIONS,
				cleanup_control = control
			);
		}

		for 1..5 {
			test_query_task_key_new_task(direct = direct, full = true, action = .START_QUERY_TASK, job_at = it);
		}

		for Output_Action.[.FILL_SOURCE_TASK_CAPACITY, .FILL_SOURCE_READY_CAPACITY] {
			action := it;
			for 2..3 {
				test_query_task_key_new_task(direct = direct, action = action, job_at = it);
				test_query_task_key_new_task(direct = direct, action = action, job_at = it, retry_failure = true);
			}
		}

		test_query_task_key_new_task(direct = direct);
		for bool.[false, true] {
			test_query_task_key_new_task(direct = direct, job_at = 4, late_capacity = true, ready_capacity = it);
		}

		test_query_operation_backing(direct = direct, action = .EXHAUST_OPERATION_COUNTER, late_counter = true);
		test_query_operation_backing(direct = direct, late_capacity = true);
	}

	test_query_operation_backing(counter = 1);
	test_query_operation_backing(counter = 2);
	test_query_operation_backing(counter = 1, task_key = true);
	test_query_operation_backing(counter = 2, task_key = true);
	test_query_operation_backing(counter = 1, task_join = true);
	test_query_operation_backing(counter = 2, task_join = true);
	test_query_operation_backing(counter = 1, observation_backing = true);
	test_query_operation_backing(counter = 2, observation_backing = true);
}

test_waiter_backing_failures :: ($K: Service.Handle_Kind) {
	for Retain_Backing_Case.[.ARRAYS, .OBJECT, .REUSE] {
		scenario := it;
		allocation_count := ifx scenario == .ARRAYS
			then 4
			else ifx scenario == .OBJECT
				then 2
				else 1;

		for 1..allocation_count + 1 {
			fail_at := it;
			test := prepared_waiter_admission(K, scenario);
			fixture := test.retained.drain.fixture;
			session := fixture.session;
			probe := Registration_Probe.{fail_at = fail_at};
			before: Service.Resource_Ledger;
			before_slots: []Service.Registration_Slot;
			before_operations: s64;
			before_tasks: s64;
			before_references: s64;
			before_free: s64;
			before_counter: u64;
			Service.with_lock(
				*session.gate,
				#code {
					before = session.ledger;
					before_slots = array_copy(session.registry.slots);
					before_operations = session.operations.count;
					before_tasks = session.tasks.count;
					before_free = session.registry.free_slots.count;
					before_counter = session.identities.operation_counter.next;
					#if K == .TICKET {
						operation := session.registrations[test.source.slot].operation;
						assert(!operation.terminal && !operation.waiters.count);
						before_references = operation.registrations;
					} else {
						before_references = session.registrations[test.source.slot].world.references;
					}

					session.faults.registration_allocation_hook = registration_allocation_probe;
					session.faults.registration_allocation_data = *probe;
				}
			);

			ok, waiter, error, terminal := admit_test_waiter(test);
			assert(!terminal && probe.allocations == min(fail_at, allocation_count));
			Service.with_lock(
				*session.gate,
				#code {
					session.faults.registration_allocation_hook = null;
					if fail_at <= allocation_count {
						assert(!ok && !waiter.owner_token && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
						assert(session.registry.slots.count == before_slots.count);
						assert(session.operations.count == before_operations && session.tasks.count == before_tasks && session.registry.free_slots.count == before_free);
						for before_slots {
							current := session.registry.slots[it_index];
							assert(current.generation == it.generation && current.live == it.live && current.kind == it.kind && current.retired == it.retired);
						}

						for before.live {
							assert(session.ledger.live[it_index] == it && session.ledger.reserved[it_index] == before.reserved[it_index]);
						}
					} else {
						assert(ok && Service.handle_is_live(*session.registry, waiter));
						operation := session.registrations[waiter.slot].operation;
						assert(operation.waiters.count == 1 && operation.waiters[0].slot == waiter.slot && operation.waiters[0].generation == waiter.generation);
						if scenario == .REUSE {
							assert(waiter.slot < xx before_slots.count && waiter.generation == before_slots[waiter.slot].generation + 1);
						} else {
							assert(waiter.slot == xx before_slots.count && waiter.generation == 1);
						}

						for Service.Limit_Name.[.LIVE_HANDLES, .PENDING_REGISTRATIONS, .COMPLETION_RECORDS] {
							assert(session.ledger.live[it] == before.live[it] + 1);
						}
					}

					#if K == .TICKET {
						operation := session.registrations[test.source.slot].operation;
						assert(operation.registrations == before_references + xx ok);
						assert(session.identities.operation_counter.next == before_counter);
					} else {
						assert(session.registrations[test.source.slot].world.references == before_references + xx ok);
						assert(session.identities.operation_counter.next == before_counter + xx ok);
					}
				}
			);

			if ok {
				release(fixture, waiter);
			}

			free(before_slots.data);
			finish_waiter_admission(test);
		}
	}

	print("X5 waiter registration/list array/object/reuse failure/ledger/reference/generation atomicity (kind = %) \e[92mPASS\e[0m\n", K);
}

test_waiter_backing_quota :: ($K: Service.Handle_Kind) {
	for Service.Limit_Name.[.LIVE_HANDLES, .PENDING_REGISTRATIONS, .COMPLETION_RECORDS, .IN_FLIGHT_OPERATIONS] {
		name := it;
		if K == .TICKET && name == .IN_FLIGHT_OPERATIONS {
			continue;
		}


		test := prepared_waiter_admission(K, .ARRAYS);
		fixture := test.retained.drain.fixture;
		probe: Registration_Probe;
		before: Service.Resource_Ledger;
		Service.with_lock(
			*fixture.session.gate,
			#code {
				before = fixture.session.ledger;
				fixture.session.ledger.limits.values[name] = before.live[name] + before.reserved[name];
				fixture.session.faults.registration_allocation_hook = registration_allocation_probe;
				fixture.session.faults.registration_allocation_data = *probe;
			}
		);

		ok, waiter, error, terminal := admit_test_waiter(test);
		assert(!ok && !waiter.owner_token && !terminal && !probe.allocations);
		assert(error.code == .ADMISSION_DENIED && error.admission.kind == .LIMIT && error.admission.limit == name);
		Service.with_lock(
			*fixture.session.gate,
			#code {
				fixture.session.faults.registration_allocation_hook = null;
				fixture.session.ledger.limits = before.limits;
				for before.live {
					assert(fixture.session.ledger.live[it_index] == it && fixture.session.ledger.reserved[it_index] == before.reserved[it_index]);
				}
			}
		);

		finish_waiter_admission(test);
	}

	print("X5 waiter full operation/handle/pending/completion quota/no allocation (kind = %) \e[92mPASS\e[0m\n", K);
}

Waiter_Charge_Order :: enum {
	UNCONTROLLED;
	PENDING;
	TERMINAL;
}

test_waiter_backing_interleavings :: (
	$K: Service.Handle_Kind,
	direct := false,
	negative_control := false,
	charge_order: Waiter_Charge_Order = .UNCONTROLLED
) {
	assert(charge_order == .UNCONTROLLED || K == .WORLD && !negative_control);
	for s64.[1, 4] {
		job_at := it;
		for Output_Action.[
			.OTHER_DRAIN,
			.REQUEST_SHUTDOWN,
			.COMPLETE_WORK,
			.REPLACE_HELD_SOURCE,
			.FILL_REGISTRATION_CAPACITY,
			.FILL_WAITER_CAPACITY,
			.TAKE_RETAIN_CAPACITY,
			.TAKE_PENDING_CAPACITY,
			.TAKE_COMPLETION_CAPACITY,
			.RELEASE_QUERY_WORLD,
			.RETIRE_RETAIN_OWNER
		] {
			action := it;
			if charge_order != .UNCONTROLLED && action != .COMPLETE_WORK {
				continue;
			}


			if K == .WORLD && action == .FILL_WAITER_CAPACITY || negative_control && action != .RELEASE_QUERY_WORLD {
				continue;
			}


			for s64.[0, 1, 2, 3, 4, 5, 6, 7, 8] {
				fail_at := it;
				if fail_at && fail_at < job_at || negative_control && fail_at {
					continue;
				}


				test := prepared_waiter_admission(K, .ARRAYS);
				fixture := test.retained.drain.fixture;
				probe := Registration_Probe.{
					fail_at = fail_at,
					job_at = job_at,
					direct = direct,
					track_waiter = true,
					hold_waiter_selection = charge_order != .UNCONTROLLED,
					job = .{drain = test.retained.drain, action = action},
				};

				#if K == .TICKET {
					probe.job.drain.ticket = test.source;
					if action == .COMPLETE_WORK {
						probe.job.action = .COMPLETE_WAITER_TICKET;
					} else if action == .RELEASE_QUERY_WORLD {
						probe.job.action = .REPLACE_WAITER_TICKET;
					} else if action == .RETIRE_RETAIN_OWNER {
						probe.job.retirement_ticket = test.retained.drain.ticket;
					}
				} else {
					if action == .RELEASE_QUERY_WORLD {
						probe.job.drain.world = test.source;
						probe.job.surviving_world = test.retained.drain.world;
					}
				}

				if action == .RETIRE_RETAIN_OWNER {
					array_add(*test.retained.held, test.retained.source);
					probe.job.retained_worlds = test.retained.held;
				}

				Service.with_lock(
					*fixture.session.gate,
					#code {
						fixture.session.faults.registration_allocation_hook = registration_allocation_probe;
						fixture.session.faults.registration_allocation_data = *probe;
						fixture.session.faults.allow_stale_waiter_source = negative_control;
					}
				);

				ok, waiter, error, terminal := admit_test_waiter(test);
				if charge_order != .UNCONTROLLED {
					if waiter.owner_token {
						assert(Service.await_pause(fixture.session, .SELECTED));
						if charge_order == .TERMINAL {
							Service.resume_pause(fixture.session, .SELECTED);
							observation := await(fixture, waiter);
							assert(observation.kind == .QUERY && observation.query.kind == .AVAILABLE);
							Service.free_observation(*observation);
						}
					} else {
						Service.with_lock(
							*fixture.session.gate,
							#code {
								fixture.session.pauses[Service.Test_Boundary.SELECTED].enabled = false;
							}
						);
					}
				}

				assert(probe.gate_progress && probe.job.ok && probe.allocations >= job_at);
				retired := action == .RELEASE_QUERY_WORLD || action == .RETIRE_RETAIN_OWNER;
				completion_winner := K == .TICKET && (action == .COMPLETE_WORK || action == .REQUEST_SHUTDOWN || action == .REPLACE_HELD_SOURCE);
				if retired && !negative_control {
					assert(!ok && !waiter.owner_token && !terminal && error.code == .INVALID_HANDLE && error.handle_kind == K);
				} else if negative_control {
					assert(ok && waiter.generation && !terminal, "\e[91mStale waiter-source negative control was not detected.\e[0m");
				} else if completion_winner {
					assert(ok && terminal && !waiter.owner_token);
				} else if action == .REQUEST_SHUTDOWN {
					assert(!ok && !waiter.owner_token && !terminal && error.code == .SERVICE_CLOSED);
				} else if action == .REPLACE_HELD_SOURCE {
					assert(ok && terminal && !waiter.owner_token);
				} else if fail_at && fail_at <= probe.allocations {
					assert(!ok && !waiter.owner_token && !terminal && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
				} else if action == .TAKE_RETAIN_CAPACITY || action == .TAKE_PENDING_CAPACITY || action == .TAKE_COMPLETION_CAPACITY {
					assert(!ok && !waiter.owner_token && !terminal && error.code == .ADMISSION_DENIED && error.admission.kind == .LIMIT);
				} else {
					assert(ok && waiter.generation && !terminal);
					if action == .FILL_REGISTRATION_CAPACITY {
						assert(probe.allocations >= 7);
					} else if action == .FILL_WAITER_CAPACITY && job_at == 4 {
						assert(probe.allocations >= 6);
					}
				}

				if action == .RETIRE_RETAIN_OWNER {
					assert(
						probe.allocations == (
							ifx job_at == 4
								then 4
								else ifx fail_at && fail_at <= 3
									then fail_at
									else 3
						)
					);
				} else {
					Service.with_lock(
						*fixture.session.gate,
						#code {
							fixture.session.faults.registration_allocation_hook = null;
							fixture.session.faults.allow_stale_waiter_source = false;
							waiter_live := !!waiter.owner_token;
							waiter_pending := waiter_live;
							waiter_undelivered := waiter_live;
							if waiter_live {
								assert(Service.handle_is_live(*fixture.session.registry, waiter));
								registration := fixture.session.registrations[waiter.slot];
								assert(registration && registration.kind == .WAITER);
								waiter_pending = !registration.terminal;
								waiter_undelivered = !registration.delivered;
								if charge_order != .UNCONTROLLED {
									assert(waiter_pending == (charge_order == .PENDING) && waiter_undelivered);
									if charge_order == .TERMINAL {
										assert(registration.observation.query.kind == .AVAILABLE);
										assert(fixture.session.ledger.live[Service.Limit_Name.PENDING_REGISTRATIONS] == probe.waiter_ledger.live[Service.Limit_Name.PENDING_REGISTRATIONS]);
									}
								}

								if registration.terminal && registration.operation.kind == .QUERY {
									assert(registration.operation.terminal && !registration.operation.waiters.count);
									assert(registration.observation.kind == .QUERY);
								}
							}

							for Service.Limit_Name.[.LIVE_HANDLES, .PENDING_REGISTRATIONS, .COMPLETION_RECORDS] {
								contribution := waiter_live;
								if it == {
									case .PENDING_REGISTRATIONS;
										contribution = waiter_pending;
									case .COMPLETION_RECORDS;
										contribution = waiter_undelivered;
								}

								expected := probe.waiter_ledger.live[it] + xx contribution;
								if fixture.session.ledger.live[it] != expected {
									print(
										"Waiter charge diagnostic: direct %, negative control %, admission ok %, returned terminal %, expected %, owner %, slot %, generation %, live %.\n",
										direct,
										negative_control,
										ok,
										terminal,
										expected,
										waiter.owner_token,
										waiter.slot,
										waiter.generation,
										Service.handle_is_live(*fixture.session.registry, waiter)
									);

									if waiter.owner_token && waiter.slot < xx fixture.session.registry.slots.count {
										entry := fixture.session.registry.slots[waiter.slot];
										print(
											"Waiter slot: generation %, kind %, live %, retired %.\n",
											entry.generation,
											entry.kind,
											entry.live,
											entry.retired
										);
									}

									if Service.handle_is_live(*fixture.session.registry, waiter) && waiter.slot < xx fixture.session.registrations.count {
										registration := fixture.session.registrations[waiter.slot];
										if registration {
											print(
												"Waiter registration: kind %, terminal %, delivered %, observation %.\n",
												registration.kind,
												registration.terminal,
												registration.delivered,
												registration.observation.kind
											);

											operation := registration.operation;
											if operation {
												print(
													"Waiter operation: kind %, terminal %, registrations %, waiters %, query outcome %.\n",
													operation.kind,
													operation.terminal,
													operation.registrations,
													operation.waiters.count,
													operation.query_data.query.kind
												);

												if operation.query_data.task {
													print("Waiter task phase: %.\n", operation.query_data.task.phase);
												}
											}
										}
									}
								}

								assert(
									fixture.session.ledger.live[it] == expected,
									"\e[91mWaiter charges changed: kind %, action %, callback %, failure %, limit %, before %, after %.\e[0m",
									K,
									action,
									job_at,
									fail_at,
									it,
									probe.waiter_ledger.live[it],
									fixture.session.ledger.live[it]
								);
							}
						}
					);
				}

				if waiter.owner_token {
					if charge_order != .UNCONTROLLED {
						if charge_order == .PENDING {
							Service.resume_pause(fixture.session, .SELECTED);
							observation := await(fixture, waiter);
							assert(observation.kind == .QUERY && observation.query.kind == .AVAILABLE);
							Service.free_observation(*observation);
						}

						completion_charges: s64;
						Service.with_lock(
							*fixture.session.gate,
							#code {
								registration := fixture.session.registrations[waiter.slot];
								assert(registration.terminal && !registration.delivered && !registration.operation.waiters.count);
								assert(fixture.session.ledger.live[Service.Limit_Name.PENDING_REGISTRATIONS] == probe.waiter_ledger.live[Service.Limit_Name.PENDING_REGISTRATIONS]);
								completion_charges = fixture.session.ledger.live[Service.Limit_Name.COMPLETION_RECORDS];
							}
						);

						assert(completion_charges == probe.waiter_ledger.live[Service.Limit_Name.COMPLETION_RECORDS] + 1);
						drained, records := Service.drain_completions(fixture.host.service, fixture.host.session, xx completion_charges);
						assert(drained && records.count == completion_charges);
						matches: s64;
						for records {
							if it.registration.slot == waiter.slot && it.registration.generation == waiter.generation {
								assert(it.observation.kind == .QUERY && it.observation.query.kind == .AVAILABLE);
								matches += 1;
							}
						}

						assert(matches == 1);
						free_records(records);
						drained, records = Service.drain_completions(fixture.host.service, fixture.host.session, xx completion_charges);
						assert(drained && !records.count);
						free_records(records);
					}

					release(fixture, waiter);
					if charge_order != .UNCONTROLLED {
						Service.with_lock(
							*fixture.session.gate,
							#code {
								assert(!Service.handle_is_live(*fixture.session.registry, waiter));
								assert(fixture.session.ledger.live[Service.Limit_Name.LIVE_HANDLES] == probe.waiter_ledger.live[Service.Limit_Name.LIVE_HANDLES]);
								assert(fixture.session.ledger.live[Service.Limit_Name.PENDING_REGISTRATIONS] == probe.waiter_ledger.live[Service.Limit_Name.PENDING_REGISTRATIONS]);
								assert(!fixture.session.ledger.live[Service.Limit_Name.COMPLETION_RECORDS]);
							}
						);
					}
				}

				for probe.job.competing_worlds {
					read_ok := Service.read_world(fixture.host.service, it);
					assert(read_ok);
					release(fixture, it);
				}

				for probe.job.competing_waiters {
					polled, observation := Service.poll(fixture.host.service, it);
					assert(polled && observation.kind == .PENDING);
					Service.free_observation(*observation);
					release(fixture, it);
				}

				if probe.job.replacement_world.owner_token {
					read_ok := Service.read_world(fixture.host.service, probe.job.replacement_world);
					assert(read_ok);
					release(fixture, probe.job.replacement_world);
				}

				if probe.job.replacement_ticket.owner_token {
					release(fixture, probe.job.replacement_ticket);
				}

				array_free(probe.job.competing_worlds);
				array_free(probe.job.competing_waiters);
				free_records(probe.job.records);
				finish_waiter_admission(
					test,
					source_released = retired,
					owner_released = action == .RETIRE_RETAIN_OWNER
				);
			}
		}
	}

	print(
		#run join(
			"X3/X5 waiter registration/list allocation/completion/frontier/quota/retry/source reuse/owner retirement",
			" (kind = %, direct = %, negative control = %, charge order = %) \e[92mPASS\e[0m\n"
		),
		K,
		direct,
		negative_control,
		charge_order
	);
}

test_waiter_failed_backing_control :: ($K: Service.Handle_Kind) {
	test := prepared_waiter_admission(K, .ARRAYS);
	fixture := test.retained.drain.fixture;
	probe := Registration_Probe.{fail_at = 1};
	Service.with_lock(
		*fixture.session.gate,
		#code {
			fixture.session.faults.registration_allocation_hook = registration_allocation_probe;
			fixture.session.faults.registration_allocation_data = *probe;
			fixture.session.faults.allow_failed_waiter_backing = true;
		}
	);

	ok, waiter, error, terminal := admit_test_waiter(test);
	assert(ok && waiter.generation && !terminal && probe.allocations > 4, "\e[91mFailed waiter backing negative control was not detected.\e[0m");
	Service.with_lock(
		*fixture.session.gate,
		#code {
			fixture.session.faults.registration_allocation_hook = null;
			fixture.session.faults.allow_failed_waiter_backing = false;
		}
	);

	release(fixture, waiter);
	finish_waiter_admission(test);
	print("X5 failed waiter backing admission negative control (kind = %) \e[92mPASS\e[0m\n", K);
}

World_Registration_Case :: enum {
	HEAD;
	TICKET;
	WAITER;
}

World_Registration_Fixture :: struct {
	retained: Retain_Fixture(.WORLD);
	scenario: World_Registration_Case;
	selector: Service.World_Selector;
	ticket: Service.Handle(.TICKET);
	waiter: Service.Handle(.WAITER);
	world: Service.Handle(.WORLD);
	identity: []u8;
}

prepared_world_registration :: (scenario: World_Registration_Case, backing_case: Retain_Backing_Case) -> World_Registration_Fixture {
	test := World_Registration_Fixture.{
		retained = prepared_retain(.WORLD, .ARRAYS),
		scenario = scenario,
	};

	fixture := test.retained.drain.fixture;
	Service.arm_pause(fixture.session, .PUBLICATION);
	test.ticket = submit(fixture, "answer :: 43;");
	assert(Service.await_pause(fixture.session, .PUBLICATION));
	observed_ok, observed := Service.observe_ticket(fixture.host.service, test.ticket);
	assert(observed_ok && !observed.terminal && observed.waiter.generation);
	test.waiter = observed.waiter;
	Service.resume_pause(fixture.session, .PUBLICATION);
	test.world = world_of(fixture, test.ticket);
	read_ok, world := Service.read_world(fixture.host.service, test.world);
	assert(read_ok);
	test.identity = array_copy(world.identity.([]u8));
	if scenario == .HEAD {
		ok, description := Service.describe_session(fixture.host.service, fixture.host.session);
		assert(ok);
		test.selector = .{
			kind = .HEAD,
			head = .{
				session = fixture.host.session,
				workspace = array_copy(description.workspace),
				expected_frontier = array_copy(description.accepted_frontier),
			},
		};

		Service.free_description(*description);
	} else {
		test.selector = .{
			kind = .PUBLISHED_UPDATE,
			update = .{
				ticket = test.ticket,
				waiter = test.waiter,
				use_waiter = scenario == .WAITER,
			},
		};
	}

	while true {
		room: bool;
		Service.with_lock(
			*fixture.session.gate,
			#code {
				room = !!fixture.session.registry.free_slots.count
					|| fixture.session.registry.slots.count < fixture.session.registry.slots.allocated;
			}
		);

		if !room {
			break;
		}


		ok, duplicate := Service.retain(fixture.host.service, test.retained.source);
		assert(ok);
		array_add(*test.retained.held, duplicate);
	}

	if backing_case != .ARRAYS {
		ok, duplicate := Service.retain(fixture.host.service, test.retained.source);
		assert(ok);
		if backing_case == .REUSE {
			release(fixture, duplicate);
		} else {
			array_add(*test.retained.held, duplicate);
		}
	}

	return test;
}

assert_world_registration :: (test: World_Registration_Fixture, handle: Service.Handle(.WORLD)) {
	fixture := test.retained.drain.fixture;
	ok, world := Service.read_world(fixture.host.service, handle);
	assert(ok && Service.bytes_equal(world.identity.([]u8), test.identity));
	assert(Service.bytes_equal(world.members[0].source.bytes, xx "answer :: 43;"));
}

finish_world_registration :: (test: World_Registration_Fixture, source_released := false, selected_released := false, owner_released := false) {
	fixture := test.retained.drain.fixture;
	if test.selector.kind == .HEAD {
		free(test.selector.head.workspace.data);
		free(test.selector.head.expected_frontier.data);
	}
	free(test.identity.data);
	if owner_released {
		array_free(test.retained.held);
		assert(!fixture.host.service.owned_allocations && !fixture.host.service.owned_bytes);
		assert_no_owned_allocations();
		return;
	}


	for test.retained.held {
		release(fixture, it);
	}

	array_free(test.retained.held);
	release(fixture, test.retained.source);
	if !selected_released {
		release(fixture, test.world);
		if !source_released || test.scenario != .TICKET {
			release(fixture, test.ticket);
		}

		if !source_released || test.scenario != .WAITER {
			release(fixture, test.waiter);
		}
	}

	finish_drain(test.retained.drain, session_released = source_released && test.scenario == .HEAD);
}

test_world_registration_failures :: () {
	for World_Registration_Case.[.HEAD, .TICKET, .WAITER] {
		scenario := it;
		for Retain_Backing_Case.[.ARRAYS, .OBJECT, .REUSE] {
			backing_case := it;
			allocation_count := ifx backing_case == .ARRAYS
				then 3
				else ifx backing_case == .OBJECT
					then 1
					else 0;

			for 1..allocation_count + 1 {
				fail_at := it;
				test := prepared_world_registration(scenario, backing_case);
				fixture := test.retained.drain.fixture;
				session := fixture.session;
				probe := Registration_Probe.{fail_at = fail_at};
				before: Service.Resource_Ledger;
				before_slots: []Service.Registration_Slot;
				before_free: s64;
				before_references: s64;
				before_identities: Service.Session_Identities;
				Service.with_lock(
					*session.gate,
					#code {
						before = session.ledger;
						before_slots = array_copy(session.registry.slots);
						before_free = session.registry.free_slots.count;
						before_references = session.registrations[test.world.slot].world.references;
						before_identities = session.identities;
						session.faults.registration_allocation_hook = registration_allocation_probe;
						session.faults.registration_allocation_data = *probe;
					}
				);

				ok, acquired, error := Service.acquire_world(fixture.host.service, test.selector);
				assert(probe.allocations == min(fail_at, allocation_count));
				Service.with_lock(
					*session.gate,
					#code {
						session.faults.registration_allocation_hook = null;
						assert(session.identities.operation_counter.next == before_identities.operation_counter.next);
						assert(session.identities.world_counter.next == before_identities.world_counter.next && session.identities.result_counter.next == before_identities.result_counter.next);
						assert(session.registrations[test.world.slot].world.references == before_references + xx ok);
						if fail_at <= allocation_count {
							assert(!ok && !acquired.world.owner_token && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
							assert(session.registry.slots.count == before_slots.count && session.registry.free_slots.count == before_free);
							for before_slots {
								current := session.registry.slots[it_index];
								assert(current.generation == it.generation && current.kind == it.kind && current.live == it.live && current.retired == it.retired);
							}

							for before.live {
								assert(session.ledger.live[it_index] == it && session.ledger.reserved[it_index] == before.reserved[it_index]);
							}
						} else {
							assert(ok && acquired.kind == .ACQUIRED && Service.handle_is_live(*session.registry, acquired.world));
							assert(session.ledger.live[Service.Limit_Name.LIVE_HANDLES] == before.live[Service.Limit_Name.LIVE_HANDLES] + 1);
							if backing_case == .REUSE {
								assert(acquired.world.slot < xx before_slots.count && acquired.world.generation == before_slots[acquired.world.slot].generation + 1);
							} else {
								assert(acquired.world.slot == xx before_slots.count && acquired.world.generation == 1);
							}
						}
					}
				);

				if ok {
					assert_world_registration(test, acquired.world);
					release(fixture, acquired.world);
				}

				free(before_slots.data);
				finish_world_registration(test);
			}
		}
	}

	print("X5 successful world registration selector/array/object/reuse failure/generation/ledger/reference/identity atomicity \e[92mPASS\e[0m\n");
}

test_world_registration_quota :: () {
	for World_Registration_Case.[.HEAD, .TICKET, .WAITER] {
		test := prepared_world_registration(it, .ARRAYS);
		fixture := test.retained.drain.fixture;
		probe: Registration_Probe;
		before: Service.Resource_Ledger;
		Service.with_lock(
			*fixture.session.gate,
			#code {
				before = fixture.session.ledger;
				fixture.session.ledger.limits.values[Service.Limit_Name.LIVE_HANDLES] = before.live[Service.Limit_Name.LIVE_HANDLES] + before.reserved[Service.Limit_Name.LIVE_HANDLES];
				fixture.session.faults.registration_allocation_hook = registration_allocation_probe;
				fixture.session.faults.registration_allocation_data = *probe;
			}
		);

		ok, acquired, error := Service.acquire_world(fixture.host.service, test.selector);
		assert(!ok && !acquired.world.owner_token && !probe.allocations);
		assert(error.code == .ADMISSION_DENIED && error.admission.kind == .LIMIT && error.admission.limit == .LIVE_HANDLES);
		Service.with_lock(
			*fixture.session.gate,
			#code {
				fixture.session.faults.registration_allocation_hook = null;
				fixture.session.ledger.limits = before.limits;
				for before.live {
					assert(fixture.session.ledger.live[it_index] == it && fixture.session.ledger.reserved[it_index] == before.reserved[it_index]);
				}
			}
		);

		finish_world_registration(test);
	}

	print("X5 successful world registration full quota/no allocation/no admission \e[92mPASS\e[0m\n");
}

test_world_registration_interleavings :: (direct := false, negative_control := false) {
	for World_Registration_Case.[.HEAD, .TICKET, .WAITER] {
		scenario := it;
		for Output_Action.[
			.OTHER_DRAIN,
			.REQUEST_SHUTDOWN,
			.REPLACE_SOURCE,
			.FILL_REGISTRATION_CAPACITY,
			.TAKE_RETAIN_CAPACITY,
			.RELEASE_QUERY_WORLD,
			.RETIRE_SELECTED_WORLD,
			.RETIRE_RETAIN_OWNER
		] {
			action := it;
			if action == .RETIRE_SELECTED_WORLD && scenario != .HEAD || negative_control && action != .RELEASE_QUERY_WORLD {
				continue;
			}


			for s64.[0, 1, 2, 3, 4, 5, 6] {
				fail_at := it;
				if negative_control && fail_at {
					continue;
				}


				test := prepared_world_registration(scenario, .ARRAYS);
				fixture := test.retained.drain.fixture;
				probe := Registration_Probe.{
					fail_at = fail_at,
					direct = direct,
					track_waiter = true,
					job = .{drain = test.retained.drain, action = action},
				};

				if action == .RELEASE_QUERY_WORLD {
					if scenario == {
						case .HEAD;
							probe.job.action = .RETIRE_AND_REUSE_SESSION;
						case .TICKET;
							probe.job.action = .RELEASE_TICKET;
							probe.job.drain.ticket = test.ticket;
						case .WAITER;
							probe.job.action = .RELEASE_WAITER;
							probe.job.drain.first = test.waiter;
					}
				}

				if action == .RETIRE_RETAIN_OWNER {
					array_add(*test.retained.held, test.retained.source);
					array_add(*test.retained.held, test.world);
					probe.job.retained_worlds = test.retained.held;
				}

				if action == .RETIRE_RETAIN_OWNER || action == .RETIRE_SELECTED_WORLD {
					probe.job.retirement_ticket = test.ticket;
					probe.job.retirement_waiter = test.waiter;
					probe.job.retirement_world = test.world;
				}

				Service.with_lock(
					*fixture.session.gate,
					#code {
						probe.track_world = fixture.session.registrations[test.world.slot].world;
						fixture.session.faults.registration_allocation_hook = registration_allocation_probe;
						fixture.session.faults.registration_allocation_data = *probe;
						fixture.session.faults.allow_stale_world_registration = negative_control;
					}
				);

				ok, acquired, error := Service.acquire_world(fixture.host.service, test.selector);
				assert(probe.gate_progress && probe.job.ok && probe.allocations);
				retired := action == .RELEASE_QUERY_WORLD || action == .RETIRE_RETAIN_OWNER;
				if retired && !negative_control {
					expected_kind := ifx scenario == .HEAD
						then Service.Handle_Kind.SESSION
						else ifx scenario == .TICKET
							then .TICKET
							else .WAITER;

					assert(!ok && !acquired.world.owner_token && error.code == .INVALID_HANDLE && error.handle_kind == expected_kind);
				} else if negative_control {
					assert(ok && acquired.kind == .ACQUIRED, "\e[91mStale world-selector negative control was not detected.\e[0m");
				} else if fail_at && fail_at <= probe.allocations {
					assert(!ok && !acquired.world.owner_token && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
				} else if action == .TAKE_RETAIN_CAPACITY {
					assert(!ok && !acquired.world.owner_token && error.code == .ADMISSION_DENIED && error.admission.kind == .LIMIT && error.admission.limit == .LIVE_HANDLES);
				} else {
					assert(ok && acquired.kind == .ACQUIRED);
					if action == .FILL_REGISTRATION_CAPACITY {
						assert(probe.allocations == 6);
					}
				}

				if action == .RETIRE_RETAIN_OWNER {
					assert(probe.allocations == (ifx fail_at && fail_at <= 3 then fail_at else 3));
					assert(probe.world_references == 1);
				} else {
					Service.with_lock(
						*fixture.session.gate,
						#code {
							fixture.session.faults.registration_allocation_hook = null;
							fixture.session.faults.allow_stale_world_registration = false;
							for probe.waiter_ledger.live {
								amount := ifx it_index == Service.Limit_Name.LIVE_HANDLES.(s64)
									then xx ok
									else 0;

								assert(
									fixture.session.ledger.live[it_index] == it + amount,
									"\e[91mWorld registration live charge changed: scenario %, action %, failure %, limit %, before %, after %.\e[0m",
									scenario,
									action,
									fail_at,
									it_index,
									it + amount,
									fixture.session.ledger.live[it_index]
								);

								expected_reserved := probe.waiter_ledger.reserved[it_index];
								if (
									action == .REQUEST_SHUTDOWN
									&& it_index == Service.Limit_Name.IN_FLIGHT_OPERATIONS.(s64)
									&& fixture.session.lifecycle == .STOPPED
								) {
									expected_reserved = 0;
								}

								assert(
									fixture.session.ledger.reserved[it_index] == expected_reserved,
									"\e[91mWorld registration reservation changed: scenario %, action %, failure %, limit %, before %, after %.\e[0m",
									scenario,
									action,
									fail_at,
									it_index,
									probe.waiter_ledger.reserved[it_index],
									fixture.session.ledger.reserved[it_index]
								);
							}

							if action == .RETIRE_SELECTED_WORLD {
								assert(probe.world_references == 1);
								if !ok {
									for fixture.session.worlds {
										assert(!Service.bytes_equal(it.identity.([]u8), test.identity));
									}
								}
							} else if !ok {
								assert(fixture.session.registrations[test.world.slot].world.references == probe.world_references - 1);
							}
						}
					);
				}

				if ok {
					assert_world_registration(test, acquired.world);
					Service.with_lock(
						*fixture.session.gate,
						#code {
							assert(fixture.session.registrations[acquired.world.slot].world.references == probe.world_references);
						}
					);

					release(fixture, acquired.world);
				}

				for probe.job.competing_worlds {
					read_ok := Service.read_world(fixture.host.service, it);
					assert(read_ok);
					release(fixture, it);
				}

				if probe.job.replacement_world.owner_token {
					read_ok := Service.read_world(fixture.host.service, probe.job.replacement_world);
					assert(read_ok);
					release(fixture, probe.job.replacement_world);
				}

				if probe.job.replacement.owner_token {
					read_ok := Service.read_result(fixture.host.service, probe.job.replacement);
					assert(read_ok);
					release(fixture, probe.job.replacement);
				}

				array_free(probe.job.competing_worlds);
				free_records(probe.job.records);
				finish_world_registration(
					test,
					source_released = retired,
					selected_released = action == .RETIRE_SELECTED_WORLD,
					owner_released = action == .RETIRE_RETAIN_OWNER
				);
			}
		}
	}

	print(
		#run join(
			"X3/X5 successful world registration selector/shutdown/head replacement/retry/quota/reuse/last reference/owner retirement",
			" (direct = %, negative control = %) \e[92mPASS\e[0m\n"
		),
		direct,
		negative_control
	);
}

test_world_registration_failure_control :: () {
	for World_Registration_Case.[.HEAD, .TICKET, .WAITER] {
		test := prepared_world_registration(it, .ARRAYS);
		fixture := test.retained.drain.fixture;
		probe := Registration_Probe.{fail_at = 1};
		Service.with_lock(
			*fixture.session.gate,
			#code {
				fixture.session.faults.registration_allocation_hook = registration_allocation_probe;
				fixture.session.faults.registration_allocation_data = *probe;
				fixture.session.faults.retry_failed_world_registration = true;
			}
		);

		ok, acquired := Service.acquire_world(fixture.host.service, test.selector);
		assert(ok && acquired.kind == .ACQUIRED && probe.allocations == 4, "\e[91mFailed world registration admission negative control was not detected.\e[0m");
		Service.with_lock(
			*fixture.session.gate,
			#code {
				fixture.session.faults.registration_allocation_hook = null;
				fixture.session.faults.retry_failed_world_registration = false;
			}
		);

		assert_world_registration(test, acquired.world);
		release(fixture, acquired.world);
		finish_world_registration(test);
	}

	print("X5 successful world registration failed-admission negative controls \e[92mPASS\e[0m\n");
}

Shutdown_Registration_Fixture :: struct {
	retained: Retain_Fixture(.WORLD);
	first: Service.Handle(.SHUTDOWN);
	held: bool;
}

prepared_shutdown_registration :: (scenario: Retain_Backing_Case, held: bool) -> Shutdown_Registration_Fixture {
	retained := prepared_retain(.WORLD, scenario, held = held);
	fixture := retained.drain.fixture;
	ok, first := Service.request_shutdown(fixture.host.service, fixture.host.session);
	assert(ok);
	if !held {
		observation := await(fixture, first);
		assert(observation.kind == .SHUTDOWN);
		Service.free_observation(*observation);
	}

	return .{retained = retained, first = first, held = held};
}

finish_shutdown_registration :: (test: Shutdown_Registration_Fixture, session_released := false, owner_released := false) {
	fixture := test.retained.drain.fixture;
	if owner_released {
		array_free(test.retained.held);
		assert(!fixture.host.service.owned_allocations && !fixture.host.service.owned_bytes);
		assert_no_owned_allocations();
		return;
	}


	for test.retained.held {
		release(fixture, it);
	}

	array_free(test.retained.held);
	release(fixture, test.retained.source);
	release(fixture, test.first);
	finish_drain(test.retained.drain, session_released = session_released, held = test.held);
}

test_repeated_shutdown_failures :: () {
	for bool.[false, true] {
		held := it;
		for Retain_Backing_Case.[.ARRAYS, .OBJECT, .REUSE] {
			scenario := it;
			allocation_count := ifx scenario == .ARRAYS
				then 3
				else ifx scenario == .OBJECT
					then 1
					else 0;

			for 1..allocation_count + 1 {
				fail_at := it;
				test := prepared_shutdown_registration(scenario, held);
				fixture := test.retained.drain.fixture;
				session := fixture.session;
				probe := Registration_Probe.{fail_at = fail_at};
				before: Service.Resource_Ledger;
				before_slots: []Service.Registration_Slot;
				before_registrations: s64;
				before_free: s64;
				before_references: s64;
				before_identity: []u8;
				Service.with_lock(
					*session.gate,
					#code {
						before = session.ledger;
						before_slots = array_copy(session.registry.slots);
						before_registrations = session.registrations.count;
						before_free = session.registry.free_slots.count;
						before_references = session.shutdown.registrations;
						before_identity = array_copy(session.shutdown.identity.([]u8));
						session.identities.operation_counter.next = Service.U64_MAX;
						session.faults.registration_allocation_hook = registration_allocation_probe;
						session.faults.registration_allocation_data = *probe;
					}
				);

				ok, duplicate, error := Service.request_shutdown(fixture.host.service, fixture.host.session);
				assert(probe.allocations == min(fail_at, allocation_count));
				Service.with_lock(
					*session.gate,
					#code {
						session.faults.registration_allocation_hook = null;
						session.faults.registration_allocation_data = null;
						assert(session.identities.operation_counter.next == Service.U64_MAX);
						assert(Service.bytes_equal(session.shutdown.identity.([]u8), before_identity));
						assert(session.lifecycle == (ifx held then Service.Lifecycle.DRAINING else .STOPPED));
						if fail_at <= allocation_count {
							assert(!ok && !duplicate.owner_token && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
							assert(session.registry.slots.count == before_slots.count && session.registrations.count == before_registrations);
							assert(session.registry.free_slots.count == before_free && session.shutdown.registrations == before_references);
							for before_slots {
								current := session.registry.slots[it_index];
								assert(current.generation == it.generation && current.kind == it.kind && current.live == it.live && current.retired == it.retired);
							}

							for before.live {
								assert(session.ledger.live[it_index] == it && session.ledger.reserved[it_index] == before.reserved[it_index]);
							}
						} else {
							assert(ok && Service.handle_is_live(*session.registry, duplicate));
							assert(session.registrations[duplicate.slot].operation == session.shutdown);
							assert(session.shutdown.registrations == before_references + 1);
							assert(session.ledger.live[Service.Limit_Name.LIVE_HANDLES] == before.live[Service.Limit_Name.LIVE_HANDLES] + 1);
							if scenario == .REUSE {
								assert(duplicate.slot < xx before_slots.count && duplicate.generation == before_slots[duplicate.slot].generation + 1);
							} else {
								assert(duplicate.slot == xx before_slots.count && duplicate.generation == 1);
							}
						}
					}
				);

				if ok {
					polled, observation := Service.poll(fixture.host.service, duplicate);
					assert(polled && Service.bytes_equal(observation.operation_identity.([]u8), before_identity));
					Service.free_observation(*observation);
					release(fixture, duplicate);
				}

				free(before_identity.data);
				free(before_slots.data);
				finish_shutdown_registration(test);
			}
		}
	}

	print("X5 repeated shutdown array/object failure/reuse/shared identity/counter/ledger/reference atomicity \e[92mPASS\e[0m\n");
}

test_repeated_shutdown_quota :: () {
	for bool.[false, true] {
		held := it;
		test := prepared_shutdown_registration(.ARRAYS, held);
		fixture := test.retained.drain.fixture;
		probe: Registration_Probe;
		before_references: s64;
		Service.with_lock(
			*fixture.session.gate,
			#code {
				fixture.session.ledger.limits.values[Service.Limit_Name.LIVE_HANDLES] = fixture.session.ledger.live[Service.Limit_Name.LIVE_HANDLES]
					+ fixture.session.ledger.reserved[Service.Limit_Name.LIVE_HANDLES];
				before_references = fixture.session.shutdown.registrations;
				fixture.session.faults.registration_allocation_hook = registration_allocation_probe;
				fixture.session.faults.registration_allocation_data = *probe;
			}
		);

		ok, duplicate, error := Service.request_shutdown(fixture.host.service, fixture.host.session);
		assert(!ok && !duplicate.owner_token && !probe.allocations);
		assert(error.code == .ADMISSION_DENIED && error.admission.kind == .LIMIT && error.admission.limit == .LIVE_HANDLES);
		Service.with_lock(
			*fixture.session.gate,
			#code {
				assert(fixture.session.shutdown.registrations == before_references);
				fixture.session.faults.registration_allocation_hook = null;
				fixture.session.faults.registration_allocation_data = null;
			}
		);

		finish_shutdown_registration(test);
	}

	print("X5 repeated shutdown full handle quota/no allocation/no reference mutation \e[92mPASS\e[0m\n");
}

test_repeated_shutdown_interleavings :: (direct := false, negative_control := false) {
	for bool.[false, true] {
		held := it;
		for Output_Action.[
			.OTHER_DRAIN,
			.REQUEST_SHUTDOWN,
			.COMPLETE_SHUTDOWN,
			.FILL_REGISTRATION_CAPACITY,
			.FILL_SHUTDOWN_CAPACITY,
			.TAKE_RETAIN_CAPACITY,
			.STOP_AND_RELEASE_SESSION,
			.RETIRE_AND_REUSE_SESSION,
			.RETIRE_RETAIN_OWNER
		] {
			action := it;
			if negative_control && action != .RETIRE_AND_REUSE_SESSION {
				continue;
			}


			for s64.[0, 1, 2, 3, 4, 5, 6] {
				fail_at := it;
				if negative_control && fail_at {
					continue;
				}


				test := prepared_shutdown_registration(.ARRAYS, held);
				fixture := test.retained.drain.fixture;
				probe := Registration_Probe.{
					fail_at = fail_at,
					direct = direct,
					track_shutdown = true,
					job = .{
						drain = test.retained.drain,
						action = action,
						coordinator_shutdown = test.first,
					},
				};

				if action == .RETIRE_RETAIN_OWNER {
					array_add(*test.retained.held, test.retained.source);
					probe.job.retained_worlds = test.retained.held;
				}

				before_identity: []u8;
				before_counter: u64;
				Service.with_lock(
					*fixture.session.gate,
					#code {
						before_identity = array_copy(fixture.session.shutdown.identity.([]u8));
						before_counter = fixture.session.identities.operation_counter.next;
						fixture.session.faults.registration_allocation_hook = registration_allocation_probe;
						fixture.session.faults.registration_allocation_data = *probe;
						fixture.session.faults.allow_stale_shutdown_registration = negative_control;
					}
				);

				ok, duplicate, error := Service.request_shutdown(fixture.host.service, fixture.host.session);
				assert(probe.gate_progress && probe.job.ok && probe.allocations);
				retired := action == .STOP_AND_RELEASE_SESSION || action == .RETIRE_AND_REUSE_SESSION || action == .RETIRE_RETAIN_OWNER;
				if retired && !negative_control {
					assert(!ok && !duplicate.owner_token && error.code == .INVALID_HANDLE && error.handle_kind == .SESSION);
				} else if negative_control {
					assert(ok, "\e[91mStale shutdown-session negative control was not detected.\e[0m");
				} else if fail_at && fail_at <= probe.allocations {
					assert(!ok && !duplicate.owner_token && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
				} else if action == .TAKE_RETAIN_CAPACITY {
					assert(!ok && !duplicate.owner_token && error.code == .ADMISSION_DENIED && error.admission.kind == .LIMIT && error.admission.limit == .LIVE_HANDLES);
				} else {
					assert(ok);
					if action == .FILL_REGISTRATION_CAPACITY || action == .FILL_SHUTDOWN_CAPACITY {
						assert(probe.allocations == 6);
					}
				}

				if action == .RETIRE_RETAIN_OWNER {
					assert(probe.allocations == (ifx fail_at && fail_at <= 3 then fail_at else 3));
				} else {
					Service.with_lock(
						*fixture.session.gate,
						#code {
							fixture.session.faults.registration_allocation_hook = null;
							fixture.session.faults.registration_allocation_data = null;
							assert(fixture.session.identities.operation_counter.next == before_counter);
							assert(Service.bytes_equal(fixture.session.shutdown.identity.([]u8), before_identity));
							assert(fixture.session.shutdown.registrations == probe.shutdown_references + xx ok);
							assert(fixture.session.ledger.live[Service.Limit_Name.LIVE_HANDLES] == probe.shutdown_live + xx ok);
							if action == .COMPLETE_SHUTDOWN {
								assert(fixture.session.lifecycle == .STOPPED);
							}
						}
					);
				}

				if ok {
					polled, observation := Service.poll(fixture.host.service, duplicate);
					assert(polled && Service.bytes_equal(observation.operation_identity.([]u8), before_identity));
					Service.free_observation(*observation);
					release(fixture, duplicate);
				}

				for probe.job.competing_worlds {
					read_ok := Service.read_world(fixture.host.service, it);
					assert(read_ok);
					release(fixture, it);
				}

				for probe.job.competing_shutdowns {
					polled, observation := Service.poll(fixture.host.service, it);
					assert(polled && Service.bytes_equal(observation.operation_identity.([]u8), before_identity));
					Service.free_observation(*observation);
					release(fixture, it);
				}

				if probe.job.replacement_world.owner_token {
					read_ok := Service.read_world(fixture.host.service, probe.job.replacement_world);
					assert(read_ok);
					release(fixture, probe.job.replacement_world);
				}

				array_free(probe.job.competing_worlds);
				array_free(probe.job.competing_shutdowns);
				free_records(probe.job.records);
				free(before_identity.data);
				finish_shutdown_registration(
					test,
					session_released = retired,
					owner_released = action == .RETIRE_RETAIN_OWNER
				);
			}
		}
	}

	print(
		"X3/X5 repeated shutdown allocation/drain/stopped/retry/quota/session reuse/owner retirement (direct = %, negative control = %) \e[92mPASS\e[0m\n",
		direct,
		negative_control
	);
}

test_shutdown_reserve_failures :: () {
	ceilings: Service.Limits;
	for * ceilings.values {
		it.* = 1 << 20;
	}

	service := Service.open_service(xx "shutdown-reserve-error", 1, ceilings, .{});
	probe: Output_Probe;
	allocator := open_output_probe(*probe);
	for 1..7 {
		fail_at := it;
		service.fail_shutdown_reserve_at = fail_at;
		service.shutdown_reserve_attempts = 0;
		probe.allocations = 0;
		token := service.incarnation.session_counter.next;
		ok, opened, error := Service.open_session(service, open_output_options(),, allocator);
		assert(service.incarnation.session_counter.next == token + 1);
		assert(service.shutdown_reserve_attempts == min(fail_at, 6));
		if fail_at <= 6 {
			assert(!ok && !opened.session.owner_token && !opened.description.session_identity.count && !probe.allocations);
			assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
			assert(!service.sessions.count && !service.owned_allocations && !service.owned_bytes);
			assert_no_owned_allocations();
		} else {
			assert(ok && probe.allocations == 5);
			session := Service.session_of(service, opened.session);
			assert(session.registry.slots.count == 2 && session.registrations.count == 2);
			assert(session.registry.slots[0].live && !session.registry.slots[1].live && !session.registry.free_slots.count);
			assert(!Service.handle_is_live(*session.registry, session.shutdown_registration));
			assert(session.identities.operation_counter.next == 1);
			Service.free_description(*opened.description,, allocator);
			service.fail_shutdown_reserve_at = 0;
			close_output_session(service, opened.session);
			assert_no_owned_allocations();
		}
	}

	close_output_probe(*probe);
	print("X5 first-shutdown physical reserve every allocation failure/private cleanup/nonlive slot \e[92mPASS\e[0m\n");
}

test_shutdown_reserved_activation :: (pressure := false, negative_control := false) {
	fixture := open("X5-shutdown-physical-reserve", 4);
	world: Service.Handle(.WORLD);
	copy: Service.Handle(.WORLD);
	if pressure {
		ticket := submit(fixture, "answer :: 42;");
		world = world_of(fixture, ticket);
		release(fixture, ticket);
		retained, duplicate := Service.retain(fixture.host.service, world);
		assert(retained);
		copy = duplicate;
	}

	session := fixture.session;
	reserved_handle: Service.Handle(.SHUTDOWN);
	token: u64;
	before_slots: s64;
	before_registrations: s64;
	Service.with_lock(
		*session.gate,
		#code {
			reserved_handle = session.shutdown_registration;
			token = session.identities.operation_counter.next;
			before_slots = session.registry.slots.count;
			before_registrations = session.registrations.count;
			assert(!Service.handle_is_live(*session.registry, reserved_handle));
			free_slot := session.registry.free_slots.head;
			for 1..session.registry.free_slots.count {
				assert(free_slot != reserved_handle.slot);
				free_slot = session.registry.slots[free_slot].next_free;
			}

			if pressure {
				assert(session.ledger.live[Service.Limit_Name.LIVE_HANDLES] + session.ledger.reserved[Service.Limit_Name.LIVE_HANDLES] == 4);
			}

			session.faults.allocate_shutdown_backing = negative_control;
		}
	);

	token_bytes := Service.little_endian(token, 8);
	expected_identity := Service.make_key("operation", fixture.host.session_identity.([]u8), token_bytes);
	defer free(token_bytes.data);
	defer free(expected_identity.data);

	before_allocations: s64;
	Service.with_lock(
		*allocation_ledger.gate,
		#code {
			before_allocations = allocation_ledger.allocation_attempts;
			allocation_ledger.reject_allocations = !negative_control;
		}
	);

	ok, shutdown, error := Service.request_shutdown(fixture.host.service, fixture.host.session);
	allocation_count: s64;
	Service.with_lock(
		*allocation_ledger.gate,
		#code {
			allocation_ledger.reject_allocations = false;
			allocation_count = allocation_ledger.allocation_attempts - before_allocations;
		}
	);

	assert(ok, "\e[91mReserved shutdown failed: %.\e[0m", error);
	if negative_control {
		assert(allocation_count > 0, "\e[91mAllocating shutdown negative control was not detected.\e[0m");
	} else {
		assert(!allocation_count && shutdown.slot == reserved_handle.slot && shutdown.generation == reserved_handle.generation);
		assert(session.registry.slots.count == before_slots && session.registrations.count == before_registrations);
	}

	Service.with_lock(
		*session.gate,
		#code {
			assert(session.identities.operation_counter.next == token + 1);
			assert(Service.bytes_equal(session.shutdown.identity.([]u8), expected_identity));
			assert(Service.handle_is_live(*session.registry, shutdown));
		}
	);

	observation := await(fixture, shutdown);
	assert(observation.kind == .SHUTDOWN);
	Service.free_observation(*observation);
	if pressure {
		read_ok, borrowed := Service.read_world(fixture.host.service, copy);
		assert(read_ok && Service.bytes_equal(borrowed.members[0].source.bytes, xx "answer :: 42;"));
		release(fixture, copy);
		release(fixture, world);
	}

	release(fixture, shutdown);
	close(fixture);
	print("X5 first-shutdown no allocation/canonical identity/reserved slot (pressure = %, negative control = %) \e[92mPASS\e[0m\n", pressure, negative_control);
}

test_shutdown_identity_exhaustion :: () {
	fixture := open("X5-shutdown-identity-exhaustion");
	session := fixture.session;
	before: Service.Resource_Ledger;
	Service.with_lock(
		*session.gate,
		#code {
			session.identities.operation_counter.next = Service.U64_MAX;
			before = session.ledger;
		}
	);

	ok, shutdown, error := Service.request_shutdown(fixture.host.service, fixture.host.session);
	assert(!ok && !shutdown.owner_token && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
	Service.with_lock(
		*session.gate,
		#code {
			assert(session.lifecycle == .OPEN && !session.shutdown);
			assert(!Service.handle_is_live(*session.registry, session.shutdown_registration));
			assert(session.identities.operation_counter.next == Service.U64_MAX);
			for before.live {
				assert(session.ledger.live[it_index] == it && session.ledger.reserved[it_index] == before.reserved[it_index]);
			}

			session.identities.operation_counter.next = Service.U64_MAX - 2;
			session.faults.allocate_shutdown_backing = true;
		}
	);

	before_attempts: s64;
	before_bytes: s64;
	Service.with_lock(
		*allocation_ledger.gate,
		#code {
			before_attempts = allocation_ledger.allocation_attempts;
			before_bytes = allocation_ledger.live_bytes;
			allocation_ledger.fail_allocation_at = before_attempts + 1;
		}
	);

	key_ok, failed_shutdown, key_error := Service.request_shutdown(fixture.host.service, fixture.host.session);
	assert(!key_ok && !failed_shutdown.owner_token && key_error.code == .ADMISSION_DENIED && key_error.admission.kind == .RESOURCE_EXHAUSTED);
	Service.with_lock(
		*allocation_ledger.gate,
		#code {
			allocation_ledger.fail_allocation_at = 0;
			assert(allocation_ledger.allocation_attempts == before_attempts + 1 && allocation_ledger.live_bytes == before_bytes);
		}
	);

	Service.with_lock(
		*session.gate,
		#code {
			assert(session.lifecycle == .OPEN && !session.shutdown);
			assert(!Service.handle_is_live(*session.registry, session.shutdown_registration));
			assert(session.identities.operation_counter.next == Service.U64_MAX - 1);
			for before.live {
				assert(session.ledger.live[it_index] == it && session.ledger.reserved[it_index] == before.reserved[it_index]);
			}

			session.faults.allocate_shutdown_backing = false;
		}
	);

	last_ok, last := Service.request_shutdown(fixture.host.service, fixture.host.session);
	assert(last_ok && session.identities.operation_counter.next == Service.U64_MAX);
	token_bytes := Service.little_endian(Service.U64_MAX - 1, 8);
	expected := Service.make_key("operation", fixture.host.session_identity.([]u8), token_bytes);
	assert(Service.bytes_equal(session.shutdown.identity.([]u8), expected));
	free(expected.data);
	free(token_bytes.data);
	observation := await(fixture, last);
	Service.free_observation(*observation);
	release(fixture, last);
	close(fixture);
	print("X5 first-shutdown identity rejection/exhaustion/no admission mutation/final token canonical encoding \e[92mPASS\e[0m\n");
}

Provider_Error_Case :: enum {
	SESSION;
	MISSING_EVENTS;
	CONTEXT_ENCODING;
	CONTEXT_DUPLICATE;
	DUPLICATE_EVENT;
	SOURCE_CONTEXT;
	DOCUMENT_MISMATCH;
	UNSUPPORTED;
	CAPABILITY;
	SOURCE_LIMIT;
	VERSION;
}

prepare_provider_error :: (
	batch: *Service.Source_Batch,
	scenario: Provider_Error_Case,
	registration: Service.Context_Registration,
	oversized_source: []u8
) {
	if scenario == {
		case .SESSION;
			batch.session = xx "wrong-session";

		case .MISSING_EVENTS;
			batch.events = .[];

		case .CONTEXT_ENCODING;
			batch.contexts = NewArray(1, Service.Context_Registration);
			batch.contexts[0] = .{identity = xx "invalid-context", descriptor = registration.descriptor};

		case .CONTEXT_DUPLICATE;
			batch.contexts = NewArray(2, Service.Context_Registration);
			batch.contexts[0] = registration;
			batch.contexts[1] = registration;

		case .DUPLICATE_EVENT;
			events := NewArray(2, Service.Document_Event);
			events[0] = batch.events[0];
			events[1] = batch.events[0];
			batch.events = events;

		case .SOURCE_CONTEXT;
			batch.events[0].source_context = xx "unknown-context";

		case .DOCUMENT_MISMATCH;
			batch.events[0].expected_provider_state = .{};

		case .UNSUPPORTED;
			batch.events[0].kind = .RENAME;

		case .CAPABILITY;
			batch.events[0].kind = .OBSERVE_DISK;
			batch.events[0].disk = Service.disk_present(
				batch.events[0].source_context,
				.{
					provider_identity = xx "provider",
					observation_token = xx "observation",
				},
				.{kind = .PROVIDER_LEASE},
				.[]
			);

		case .SOURCE_LIMIT;
			batch.events[0].source.bytes = oversized_source;

		case .VERSION;
			batch.version = "invalid-version";
	}
}

free_provider_error_batch :: (batch: Service.Source_Batch, scenario: Provider_Error_Case) {
	if scenario == .CONTEXT_ENCODING || scenario == .CONTEXT_DUPLICATE {
		free(batch.contexts.data);
	} else if scenario == .DUPLICATE_EVENT {
		free(batch.events.data);
	}
}

assert_provider_error :: (error: Service.Operation_Error, scenario: Provider_Error_Case, document: []u8) {
	if scenario == .VERSION {
		assert(error.code == .INVALID_VERSION && !error.path.count && !error.document.count);
		return;
	}


	if scenario == .SESSION || scenario == .MISSING_EVENTS {
		assert(error.code == .INVALID_ARGUMENT && error.path.count == 1 && error.path[0].kind == .FIELD);
		assert(error.rule == (ifx scenario == .SESSION then Service.Argument_Rule.INCONSISTENT_BINDING else .MISSING));
		assert(error.path[0].name == (ifx scenario == .SESSION then "session" else "events"));
		return;
	}


	if scenario == .CONTEXT_ENCODING || scenario == .CONTEXT_DUPLICATE {
		assert_context_error(error, scenario == .CONTEXT_DUPLICATE);
		return;
	}


	assert(error.path.count >= 2 && error.path[0].kind == .FIELD && error.path[0].name == "events");
	assert(error.path[1].kind == .ELEMENT && error.path[1].index == (ifx scenario == .DUPLICATE_EVENT then 1 else 0));
	if scenario == {
		case .DUPLICATE_EVENT; #through;
		case .SOURCE_CONTEXT;
			assert(error.code == .INVALID_ARGUMENT && error.path.count == 3 && error.path[2].kind == .FIELD);
			assert(error.rule == (ifx scenario == .DUPLICATE_EVENT then Service.Argument_Rule.DUPLICATE else .INCONSISTENT_BINDING));
			assert(error.path[2].name == (ifx scenario == .DUPLICATE_EVENT then "document" else "source_context"));

		case .DOCUMENT_MISMATCH;
			assert(error.code == .BASE_MISMATCH && error.scope == .DOCUMENT && error.path.count == 2);
			assert(Service.bytes_equal(error.document, document) && error.document.data != document.data);

		case .UNSUPPORTED;
			assert(error.code == .UNSUPPORTED_EVENT && error.event_tag == "RENAME" && error.path.count == 2);

		case .CAPABILITY;
			assert(error.code == .ADMISSION_DENIED && error.admission.kind == .CAPABILITY && error.admission.schema == "PROVIDER_LEASE");
			assert(error.path.count == 4 && error.path[2].kind == .FIELD && error.path[2].name == "disk");
			assert(error.path[3].kind == .FIELD && error.path[3].name == "source");

		case .SOURCE_LIMIT;
			assert(error.code == .ADMISSION_DENIED && error.admission.kind == .LIMIT && error.admission.limit == .SOURCE_BYTES);
			assert(error.path.count == 2);
	}

	if scenario != .DOCUMENT_MISMATCH {
		assert(!error.document.count);
	}
}

test_provider_error_failures :: () {
	registration := error_context_registration();
	oversized_source := NewArray((1 << 20) + 1, u8);
	defer free(registration.identity.data);
	defer free(registration.descriptor.data);
	defer free(oversized_source.data);

	for Provider_Error_Case.[
		.SESSION,
		.MISSING_EVENTS,
		.CONTEXT_ENCODING,
		.CONTEXT_DUPLICATE,
		.DUPLICATE_EVENT,
		.SOURCE_CONTEXT,
		.DOCUMENT_MISMATCH,
		.UNSUPPORTED,
		.CAPABILITY,
		.SOURCE_LIMIT,
		.VERSION,
	] {
		scenario := it;
		drain := prepared_drain("X5-provider-error");
		fixture := drain.fixture;
		batch := Service.begin_batch(fixture.host);
		assert(Service.set_overlay(*batch, "a.jai", "answer :: 77;"));
		source_batch := receipt_source_batch(batch);
		document := source_batch.events[0].document;
		prepare_provider_error(*source_batch, scenario, registration, oversized_source);
		allocation_count: s64 = ifx scenario == .DOCUMENT_MISMATCH
			then 2
			else ifx scenario == .VERSION
				then 0
				else 1;

		before: Service.Resource_Ledger;
		before_operations: s64;
		before_slots: s64;
		before_contexts: s64;
		before_completions: s64;
		Service.with_lock(
			*fixture.session.gate,
			#code {
				before = fixture.session.ledger;
				before_operations = fixture.session.operations.count;
				before_slots = fixture.session.registry.slots.count;
				before_contexts = fixture.session.provider.contexts.count;
				before_completions = fixture.session.completions.count;
			}
		);

		probe: Output_Probe;
		allocator := open_output_probe(*probe);
		for 1..allocation_count + 1 {
			probe.fail_at = it;
			probe.allocations = 0;
			ok, accepted, error := Service.submit_source_batch(fixture.host.service, fixture.host.session, source_batch,, allocator);
			assert(!ok && !accepted.ticket.owner_token && !accepted.frontier.count);
			assert(probe.allocations == min(probe.fail_at, allocation_count));
			if probe.fail_at <= allocation_count {
				assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED && !error.path.count && !error.document.count);
			} else {
				assert_provider_error(error, scenario, document);
				probe.fail_at = 0;
				second_ok, second, second_error := Service.submit_source_batch(fixture.host.service, fixture.host.session, source_batch,, allocator);
				assert(!second_ok && !second.ticket.owner_token);
				assert_provider_error(second_error, scenario, document);
				if error.path.count {
					assert(error.path.data != second_error.path.data);
					error.path[0].kind = .ELEMENT;
				}

				if error.document.count {
					assert(error.document.data != second_error.document.data);
					error.document[0] ^= 0xFF;
				}

				assert_provider_error(second_error, scenario, document);
				free(second_error.path.data,, allocator);
				free(second_error.document.data,, allocator);
			}

			free(error.path.data,, allocator);
			free(error.document.data,, allocator);
			assert(!probe.backing.live_bytes && !probe.backing.sizes.count);
			Service.with_lock(
				*fixture.session.gate,
				#code {
					assert(Service.bytes_equal(fixture.session.provider.accepted_frontier, source_batch.expected_frontier));
					assert(fixture.session.operations.count == before_operations && fixture.session.registry.slots.count == before_slots);
					assert(fixture.session.provider.contexts.count == before_contexts && fixture.session.completions.count == before_completions);
					assert(!fixture.session.active_admissions);
					for before.live {
						assert(fixture.session.ledger.live[it_index] == it && fixture.session.ledger.reserved[it_index] == before.reserved[it_index]);
					}
				}
			);
		}

		if scenario == .CONTEXT_ENCODING {
			Service.with_lock(
				*fixture.session.gate,
				#code {
					fixture.session.faults.allow_failed_argument_error = true;
				}
			);

			probe.fail_at = 1;
			probe.allocations = 0;
			control_ok, control, control_error := Service.submit_source_batch(fixture.host.service, fixture.host.session, source_batch,, allocator);
			assert(!control_ok && !control.ticket.owner_token && probe.allocations == 1);
			assert(control_error.code == .INVALID_ARGUMENT && !control_error.path.count, "\e[91mFailed provider diagnostic copy was not detected.\e[0m");
		}

		close_output_probe(*probe);
		free_provider_error_batch(source_batch, scenario);
		finish_drain(drain);
	}

	print("X5 provider diagnostic every allocation failure/path/document isolation/no admission/negative control \e[92mPASS\e[0m\n");
}

test_provider_error_interleavings :: (direct := false) {
	registration := error_context_registration();
	defer free(registration.identity.data);
	defer free(registration.descriptor.data);

	for Provider_Error_Case.[.DOCUMENT_MISMATCH, .CONTEXT_DUPLICATE] {
		scenario := it;
		allocation_count := ifx scenario == .DOCUMENT_MISMATCH
			then 2
			else 1;

		for Output_Action.[.REPLACE_SOURCE, .REQUEST_SHUTDOWN, .REJECT_ACTIVE_RELEASE, .OTHER_DRAIN] {
			action := it;
			for 1..allocation_count + 1 {
				fail_at := it;
				drain := prepared_drain("X3-X5-provider-error");
				fixture := drain.fixture;
				batch := Service.begin_batch(fixture.host);
				assert(Service.set_overlay(*batch, "a.jai", "answer :: 77;"));
				source_batch := receipt_source_batch(batch);
				document := source_batch.events[0].document;
				prepare_provider_error(*source_batch, scenario, registration, .[]);
				probe := Output_Probe.{
					fail_at = fail_at,
					direct = direct,
					job = .{drain = drain, action = action},
				};

				allocator := open_output_probe(*probe);
				ok, accepted, error := Service.submit_source_batch(fixture.host.service, fixture.host.session, source_batch,, allocator);
				assert(!ok && !accepted.ticket.owner_token && !accepted.frontier.count);
				assert(probe.gate_progress && probe.job.ok && probe.allocations == min(fail_at, allocation_count));
				if action == .REPLACE_SOURCE {
					assert(error.code == .BASE_MISMATCH && error.scope == .FRONTIER && !error.path.count && !error.document.count);
				} else if action == .REQUEST_SHUTDOWN {
					assert(error.code == .SERVICE_CLOSED && !error.path.count && !error.document.count);
				} else if fail_at <= allocation_count {
					assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED && !error.path.count && !error.document.count);
				} else {
					assert_provider_error(error, scenario, document);
				}

				free(error.path.data,, allocator);
				free(error.document.data,, allocator);
				free_records(probe.job.records);
				close_output_probe(*probe);
				free_provider_error_batch(source_batch, scenario);
				finish_drain(drain);
			}
		}
	}

	print("X3/X5 provider diagnostic partial copy/frontier/shutdown/release/drain (direct = %) \e[92mPASS\e[0m\n", direct);
}

error_context_registration :: () -> Service.Context_Registration {
	_, filename := Service.windows_path_value("D:/error/context.jai");
	_, directory := Service.windows_path_value("D:/error");
	_, base := Service.windows_path_value("D:/error");
	ok, descriptor := Service.syntax_context_descriptor(
		.{
			visible_filename = filename,
			visible_directory = directory,
			relative_base = base,
		}
	);

	assert(ok);
	free(filename.code_units.data);
	free(directory.code_units.data);
	free(base.code_units.data);
	return .{identity = Service.context_id(descriptor), descriptor = descriptor};
}

assert_context_error :: (error: Service.Operation_Error, duplicate: bool) {
	assert(error.code == .INVALID_ARGUMENT);
	assert(error.rule == (ifx duplicate then Service.Argument_Rule.DUPLICATE else .INVALID_ENCODING));
	assert(error.path.count == 2 && error.path[0].kind == .FIELD && error.path[0].name == "contexts");
	assert(error.path[1].kind == .ELEMENT && error.path[1].index == (ifx duplicate then 1 else 0));
}

test_open_context_failures :: () {
	registration := error_context_registration();
	defer free(registration.identity.data);
	defer free(registration.descriptor.data);

	ceilings: Service.Limits;
	for * ceilings.values {
		it.* = 1 << 20;
	}

	service := Service.open_service(xx "open-context-error", 1, ceilings, .{});
	for bool.[false, true] {
		duplicate := it;
		registrations := Service.Context_Registration.[registration, registration];
		options := open_output_options();
		options.contexts = registrations;
		if !duplicate {
			registrations[0].identity = xx "invalid-context";
			options.contexts.count = 1;
		}

		probe: Output_Probe;
		allocator := open_output_probe(*probe);
		for 1..2 {
			probe.fail_at = it;
			probe.allocations = 0;
			token := service.incarnation.session_counter.next;
			ok, opened, error := Service.open_session(service, options,, allocator);
			assert(!ok && !opened.session.owner_token && !opened.description.session_identity.count && probe.allocations == 1);
			assert(service.incarnation.session_counter.next == token + 1 && !service.sessions.count);
			assert(!service.owned_allocations && !service.owned_bytes);
			assert_no_owned_allocations();
			if probe.fail_at == 1 {
				assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED && !error.path.count);
			} else {
				assert_context_error(error, duplicate);
				probe.fail_at = 0;
				second_ok, second, second_error := Service.open_session(service, options,, allocator);
				assert(!second_ok && !second.session.owner_token);
				assert_context_error(second_error, duplicate);
				assert(error.path.data != second_error.path.data);
				error.path[1].index = 99;
				assert_context_error(second_error, duplicate);
				free(second_error.path.data,, allocator);
			}

			free(error.path.data,, allocator);
			assert(!probe.backing.live_bytes && !probe.backing.sizes.count);
		}

		service.allow_failed_open_output = true;
		probe.allocations = 0;
		probe.fail_at = 1;
		control_ok, control, control_error := Service.open_session(service, options,, allocator);
		assert(!control_ok && !control.session.owner_token && probe.allocations == 1);
		assert(control_error.code == .INVALID_ARGUMENT && !control_error.path.count, "\e[91mFailed context diagnostic copy was not detected.\e[0m");
		service.allow_failed_open_output = false;
		close_output_probe(*probe);
		assert_no_owned_allocations();
	}

	print("X5 private-open context diagnostic failure/owner lifetime/isolation/negative control \e[92mPASS\e[0m\n");
}

test_open_context_interleavings :: (direct := false) {
	registration := error_context_registration();
	defer free(registration.identity.data);
	defer free(registration.descriptor.data);

	for bool.[false, true] {
		duplicate := it;
		for bool.[false, true] {
			fail_copy := it;
			drain := prepared_drain("X4-X5-open-context-error");
			service := drain.fixture.host.service;
			token := service.incarnation.session_counter.next;
			registrations := Service.Context_Registration.[registration, registration];
			options := open_output_options();
			options.contexts = registrations;
			if !duplicate {
				registrations[0].identity = xx "invalid-context";
				options.contexts.count = 1;
			}

			probe := Output_Probe.{
				fail_at = (ifx fail_copy then 1),
				direct = direct,
				job = .{drain = drain, action = .CHECK_PRIVATE_OPEN},
			};

			allocator := open_output_probe(*probe);
			ok, opened, error := Service.open_session(service, options,, allocator);
			assert(!ok && !opened.session.owner_token && probe.allocations == 1);
			assert(probe.gate_progress && probe.job.ok && service.incarnation.session_counter.next == token + 1);
			assert(service.sessions.count == 1 && probe.job.records.count == 2);
			if fail_copy {
				assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED && !error.path.count);
			} else {
				assert_context_error(error, duplicate);
			}

			free(error.path.data,, allocator);
			free_records(probe.job.records);
			close_output_probe(*probe);
			finish_drain(drain);
		}
	}

	print("X4/X5 private-open context diagnostic allocation/reentry/cleanup (direct = %) \e[92mPASS\e[0m\n", direct);
}

open_argument_options :: (scenario: s64) -> Service.Session_Options {
	options := open_output_options();
	if scenario == {
		case 0;
			options.workspace = .[];

		case 1;
			options.provider_namespace = .[];

		case 2;
			options.host_authority = .[];

		case 3;
			options.requested_limits.values[Service.Limit_Name.OWNED_BYTES] = -2;
	}

	return options;
}

assert_open_argument_path :: (error: Service.Operation_Error, scenario: s64) {
	names := string.["workspace", "provider_namespace", "host_authority", "requested_limits"];
	rule := ifx scenario == 3
		then Service.Argument_Rule.OUT_OF_RANGE
		else Service.Argument_Rule.MISSING;

	assert(error.code == .INVALID_ARGUMENT && error.rule == rule && error.path.count == 1);
	assert(error.path[0].kind == .FIELD && error.path[0].name == names[scenario]);
}

test_open_argument_failures :: () {
	ceilings: Service.Limits;
	for * ceilings.values {
		it.* = 1 << 20;
	}

	service := Service.open_service(xx "open-argument-authority", 1, ceilings, .{});
	probe: Output_Probe;
	cached_probe: Output_Probe;
	allocator := open_output_probe(*probe);
	cached_allocator := open_output_probe(*cached_probe);
	previous_output := context.cache_service_output_allocator;
	context.cache_service_output_allocator = cached_allocator;
	for s64.[0, 1, 2, 3] {
		scenario := it;
		options := open_argument_options(scenario);
		for 1..2 {
			probe.fail_at = it;
			probe.allocations = 0;
			ok, opened, error := Service.open_session(service, options,, allocator);
			assert(!ok && !opened.session.owner_token && !opened.session.generation);
			assert(!opened.description.session_identity.count && probe.allocations == 1 && !cached_probe.allocations);
			if probe.fail_at == 1 {
				assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED && !error.path.count);
			} else {
				assert_open_argument_path(error, scenario);
				probe.fail_at = 0;
				second_ok, second, second_error := Service.open_session(service, options,, allocator);
				assert(!second_ok && !second.session.owner_token);
				assert_open_argument_path(second_error, scenario);
				assert(second_error.path.data != error.path.data);
				error.path[0].kind = .ELEMENT;
				assert_open_argument_path(second_error, scenario);
				free(second_error.path.data,, allocator);
			}

			free(error.path.data,, allocator);
			assert(service.incarnation.session_counter.next == 1 && !service.sessions.count);
			assert(!service.owned_allocations && !service.owned_bytes && !probe.backing.live_bytes && !probe.backing.sizes.count);
			assert_no_owned_allocations();
		}

		service.allow_failed_open_argument = true;
		probe.fail_at = 1;
		probe.allocations = 0;
		control_ok, control, control_error := Service.open_session(service, options,, allocator);
		assert(!control_ok && !control.session.owner_token && probe.allocations == 1);
		assert(control_error.code == .INVALID_ARGUMENT && !control_error.path.count, "\e[91mFailed pre-owner diagnostic copy was not detected.\e[0m");
		service.allow_failed_open_argument = false;
		service.cached_open_argument_allocator = true;
		probe.allocations = 0;
		cached_probe.allocations = 0;
		cached_ok, cached, cached_error := Service.open_session(service, options,, allocator);
		assert(
			!cached_ok && !cached.session.owner_token && !probe.allocations && cached_probe.allocations == 1,
			"\e[91mInherited pre-owner allocator misuse was not detected.\e[0m"
		);
		assert_open_argument_path(cached_error, scenario);
		free(cached_error.path.data,, cached_allocator);
		service.cached_open_argument_allocator = false;
		cached_probe.allocations = 0;
	}

	assert(service.incarnation.session_counter.next == 1 && !service.sessions.count && !service.owned_allocations && !service.owned_bytes);
	context.cache_service_output_allocator = previous_output;
	close_output_probe(*cached_probe);
	close_output_probe(*probe);
	assert_no_owned_allocations();
	print("X5 pre-owner open diagnostic failure/isolation/caller allocator/no identity/negative controls \e[92mPASS\e[0m\n");
}

test_open_argument_interleavings :: (direct := false) {
	for s64.[0, 1, 2, 3] {
		scenario := it;
		for bool.[false, true] {
			fail_copy := it;
			drain := prepared_drain("X4-X5-open-argument");
			service := drain.fixture.host.service;
			token := service.incarnation.session_counter.next;
			probe := Output_Probe.{
				fail_at = (ifx fail_copy then 1),
				direct = direct,
				job = .{drain = drain, action = .CHECK_PRIVATE_OPEN},
			};

			allocator := open_output_probe(*probe);
			ok, opened, error := Service.open_session(service, open_argument_options(scenario),, allocator);
			assert(!ok && !opened.session.owner_token && probe.allocations == 1);
			assert(probe.gate_progress && probe.job.ok && service.incarnation.session_counter.next == token);
			assert(service.sessions.count == 1 && probe.job.records.count == 2);
			if fail_copy {
				assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED && !error.path.count);
			} else {
				assert_open_argument_path(error, scenario);
			}

			free(error.path.data,, allocator);
			free_records(probe.job.records);
			close_output_probe(*probe);
			finish_drain(drain);
		}
	}

	print("X4/X5 pre-owner open diagnostic allocation permits reentry without identity issuance (direct = %) \e[92mPASS\e[0m\n", direct);
}

test_open_output_failures :: () {
	ceilings: Service.Limits;
	for * ceilings.values {
		it.* = 1 << 20;
	}

	minima: Service.Limits;
	minima.values[Service.Limit_Name.LIVE_HANDLES] = 2;
	minima.values[Service.Limit_Name.IN_FLIGHT_OPERATIONS] = 1;
	service := Service.open_service(xx "open-output-authority", 1, ceilings, minima);
	options := open_output_options();
	probe: Output_Probe;
	allocator := open_output_probe(*probe);
	for ([]Service.Schema_Tuple).[
		.[],
		.[Service.IMPLEMENTED_SCHEMA_TUPLE, Service.IMPLEMENTED_SCHEMA_TUPLE],
		.[Service.Schema_Tuple.{}],
	] {
		invalid_options := options;
		invalid_options.supported_tuples = it;
		admitted, rejected := Service.open_session(service, invalid_options,, allocator);
		assert(!admitted && !rejected.session.generation && !probe.allocations);
		assert(service.incarnation.session_counter.next == 1 && !service.sessions.count);
		assert_no_owned_allocations();
	}

	for 1..8 {
		fail_at := it;
		before_attempts: s64;
		Service.with_lock(
			*allocation_ledger.gate,
			#code {
				before_attempts = allocation_ledger.allocation_attempts;
				allocation_ledger.fail_allocation_at = before_attempts + fail_at;
			}
		);

		token := service.incarnation.session_counter.next;
		ok, opened, error := Service.open_session(service, options,, allocator);
		Service.with_lock(
			*allocation_ledger.gate,
			#code {
				allocation_ledger.fail_allocation_at = 0;
				assert(allocation_ledger.allocation_attempts == before_attempts + fail_at);
			}
		);

		assert(!ok && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
		assert(!opened.session.generation && !opened.description.session_identity.count && !probe.allocations);
		assert(service.incarnation.session_counter.next == token + 1);
		assert(!service.sessions.count && !service.owned_allocations && !service.owned_bytes);
		assert_no_owned_allocations();
	}

	print("X5 private session workspace and provider construction allocation failure/cleanup \e[92mPASS\e[0m\n");

	service.fail_worker_startup = true;
	started, failed_start, start_error := Service.open_session(service, options,, allocator);
	assert(!started && start_error.code == .ADMISSION_DENIED && start_error.admission.kind == .RESOURCE_EXHAUSTED);
	assert(probe.allocations == 5 && !failed_start.session.generation);
	Service.free_description(*failed_start.description,, allocator);
	assert(!probe.backing.live_bytes && !probe.backing.sizes.count);
	assert(!service.sessions.count && !service.owned_allocations && !service.owned_bytes);
	assert_no_owned_allocations();
	service.fail_worker_startup = false;

	for type_of(service.fail_worker_init).COMPUTE..type_of(service.fail_worker_init).REAPER {
		probe.allocations = 0;
		token := service.incarnation.session_counter.next;
		service.fail_worker_init = it;
		native_ok, native_opened, native_error := Service.open_session(service, options,, allocator);
		assert(!native_ok && native_error.code == .ADMISSION_DENIED && native_error.admission.kind == .RESOURCE_EXHAUSTED);
		assert(probe.allocations == 5 && !native_opened.session.generation && !native_opened.description.session_identity.count);
		assert(service.incarnation.session_counter.next == token + 1);
		assert(!probe.backing.live_bytes && !probe.backing.sizes.count);
		assert(!service.sessions.count && !service.owned_allocations && !service.owned_bytes);
		assert_no_owned_allocations();
	}

	service.fail_worker_init = .NONE;
	fail_at: s64 = 1;
	while true {
		probe.fail_at = fail_at;
		probe.allocations = 0;
		token := service.incarnation.session_counter.next;
		ok, opened, error := Service.open_session(service, options,, allocator);
		assert(service.incarnation.session_counter.next == token + 1, "\e[91mA failed open reused a session identity.\e[0m");
		if ok {
			assert(fail_at == 6 && probe.allocations == 5);
			assert(service.sessions.count == 1 && opened.session.generation == 1);
			key := Service.make_key("session", service.incarnation.namespace, Service.little_endian(token, 8,, temp));
			assert(opened.session.owner_token == token && Service.bytes_equal(opened.session.session.([]u8), key));
			free(key.data);
			described, expected := Service.describe_session(service, opened.session);
			assert(described);
			assert_description_copy(opened.description, expected);
			opened.description.workspace[0] ^= 0xFF;
			_, current := Service.describe_session(service, opened.session);
			assert_description_copy(current, expected);
			Service.free_description(*current);
			Service.free_description(*expected);
			Service.free_description(*opened.description,, allocator);
			close_output_session(service, opened.session);
			break;
		}


		assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
		assert(!opened.session.generation && !opened.description.session_identity.count);
		Service.free_description(*opened.description,, allocator);
		assert(!probe.backing.live_bytes && !probe.backing.sizes.count);
		assert(!service.sessions.count && !service.owned_allocations && !service.owned_bytes);
		assert_no_owned_allocations();
		fail_at += 1;
		assert(fail_at <= 6);
	}

	assert(!service.sessions.count && !service.owned_allocations && !service.owned_bytes);
	assert_no_owned_allocations();
	control_service := Service.open_service(xx "open-output-control-authority", 1, ceilings, minima);
	control_service.allow_failed_open_output = true;
	probe.fail_at = 1;
	probe.allocations = 0;
	control_ok, control := Service.open_session(control_service, options,, allocator);
	assert(control_ok && !control.description.session_identity.count && probe.allocations == 1, "\e[91mFailed-copy admission negative control was not detected.\e[0m");
	Service.free_description(*control.description,, allocator);
	close_output_session(control_service, control.session);
	assert(!control_service.sessions.count && !control_service.owned_allocations && !control_service.owned_bytes);
	assert_no_owned_allocations();
	close_output_probe(*probe);
	print("X5 open-session output/startup failure cleanup and admission negative control \e[92mPASS\e[0m\n");
}

test_open_output_interleavings :: (direct := false) {
	for bool.[false, true] {
		fail_copy := it;
		drain := prepared_drain("X4-X5-open-output");
		probe := Output_Probe.{
			fail_at = ifx fail_copy
				then 2,
			direct = direct,
			job = .{drain = drain, action = .CHECK_PRIVATE_OPEN},
		};

		allocator := open_output_probe(*probe);
		ok, opened, error := Service.open_session(drain.fixture.host.service, open_output_options(),, allocator);
		assert(probe.gate_progress && probe.job.ok, "\e[91mOpen-session output allocation blocked reentry or exposed an unadmitted session.\e[0m");
		free_records(probe.job.records);
		if fail_copy {
			assert(!ok && error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
			assert(!opened.session.generation && drain.fixture.host.service.sessions.count == 1);
		} else {
			assert(ok && drain.fixture.host.service.sessions.count == 2);
			assert(opened.description.lifecycle == .OPEN);
			close_output_session(drain.fixture.host.service, opened.session);
		}

		Service.free_description(*opened.description,, allocator);
		close_output_probe(*probe);
		finish_drain(drain);
	}

	print("X4/X5 private open-session output allocation permits reentry (direct = %) \e[92mPASS\e[0m\n", direct);
}

World_Output :: enum {
	PENDING_TICKET;
	PENDING_WAITER;
	PENDING_HEAD;
	TERMINAL_TICKET;
	TERMINAL_WAITER;
	MISMATCH_HEAD;
}

prepared_world_output :: (kind: World_Output) -> Drain_Fixture {
	drain := prepared_output_read(.UPDATE_CANCELLATION);
	if kind == .TERMINAL_TICKET {
		replacement := submit(drain.fixture, "answer :: 99;");
		release(drain.fixture, replacement);
	} else if kind == .TERMINAL_WAITER {
		ok, cancelled := Service.cancel_waiter(drain.fixture.host.service, drain.first);
		assert(ok);
		Service.free_observation(*cancelled.observation);
	}

	return drain;
}

world_output_selector :: (drain: Drain_Fixture, kind: World_Output) -> Service.World_Selector {
	if kind == .PENDING_HEAD || kind == .MISMATCH_HEAD {
		frontier: []u8;
		if kind == .PENDING_HEAD {
			_, description := Service.describe_session(drain.fixture.host.service, drain.fixture.host.session);
			frontier = array_copy(description.accepted_frontier);
			Service.free_description(*description);
		} else {
			frontier = array_copy("unmatched-frontier".([]u8));
		}

		return .{
			kind = .HEAD,
			head = .{
				session = drain.fixture.host.session,
				workspace = drain.fixture.host.workspace,
				expected_frontier = frontier,
			},
		};
	}


	return .{
		kind = .PUBLISHED_UPDATE,
		update = .{
			ticket = drain.ticket,
			waiter = drain.first,
			use_waiter = kind == .PENDING_WAITER || kind == .TERMINAL_WAITER,
		},
	};
}

free_world_output :: (output: *Service.World_Acquisition, allocator: Allocator = context.allocator) {
	assert(!output.world.generation, "\e[91mAn observational world acquisition created a world handle.\e[0m");
	free(output.operation_identity.data,, allocator);
	free(output.published_frontier.data,, allocator);
	Service.free_observation(*output.observation,, allocator);
	output.* = .{};
}

assert_world_output :: (output: Service.World_Acquisition, expected: Service.World_Acquisition) {
	assert(output.kind == expected.kind && output.unavailable == expected.unavailable);
	assert_description_bytes(output.operation_identity.([]u8), expected.operation_identity.([]u8));
	assert_description_bytes(output.published_frontier, expected.published_frontier);
	assert_description_bytes(output.observation.operation_identity.([]u8), expected.observation.operation_identity.([]u8));
	assert_description_bytes(output.observation.provider_frontier, expected.observation.provider_frontier);
	assert(output.observation.kind == expected.observation.kind);
	assert(output.observation.update.kind == expected.observation.update.kind);
	assert(output.observation.update.cancellation == expected.observation.update.cancellation);
	assert_description_bytes(output.observation.update.successor.([]u8), expected.observation.update.successor.([]u8));
	assert(output.observation.documents.count == expected.observation.documents.count);
	for expected.observation.documents {
		assert_description_bytes(output.observation.documents[it_index], it);
	}
}

test_world_output_failures :: () {
	for World_Output.[.PENDING_TICKET, .PENDING_WAITER, .PENDING_HEAD, .TERMINAL_TICKET, .TERMINAL_WAITER, .MISMATCH_HEAD] {
		kind := it;
		drain := prepared_world_output(kind);
		selector := world_output_selector(drain, kind);
		before_attempts: s64;
		Service.with_lock(
			*allocation_ledger.gate,
			#code {
				before_attempts = allocation_ledger.allocation_attempts;
				allocation_ledger.reject_allocations = true;
			}
		);

		ok, expected := Service.acquire_world(drain.fixture.host.service, selector);
		assert(ok && expected.kind != .ACQUIRED);
		live_handles := drain.fixture.session.ledger.live[Service.Limit_Name.LIVE_HANDLES];
		completions := drain.fixture.session.ledger.live[Service.Limit_Name.COMPLETION_RECORDS];
		probe: Output_Probe;
		allocator := open_output_probe(*probe);
		fail_at: s64 = 1;
		while true {
			probe.fail_at = fail_at;
			probe.allocations = 0;
			ok, output, error := Service.acquire_world(drain.fixture.host.service, selector,, allocator);
			assert(drain.fixture.session.ledger.live[Service.Limit_Name.LIVE_HANDLES] == live_handles);
			assert(drain.fixture.session.ledger.live[Service.Limit_Name.COMPLETION_RECORDS] == completions);
			if ok {
				assert(fail_at > 1 && probe.allocations == fail_at - 1);
				assert_world_output(output, expected);
				free_world_output(*output, allocator);
				break;
			}


			assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED);
			free_world_output(*output, allocator);
			assert(!probe.backing.live_bytes && !probe.backing.sizes.count);
			fail_at += 1;
			assert(fail_at < 100);
		}


		Service.with_lock(
			*allocation_ledger.gate,
			#code {
				allocation_ledger.reject_allocations = false;
				assert(allocation_ledger.allocation_attempts == before_attempts);
			}
		);

		close_output_probe(*probe);
		free_world_output(*expected);
		if selector.kind == .HEAD {
			free(selector.head.expected_frontier.data);
		}

		finish_drain(drain, held = true);
	}

	print("X5 world-acquisition caller allocation failures without owner snapshots \e[92mPASS\e[0m\n");
}

test_world_output_retirement :: (direct := false) {
	for World_Output.[.PENDING_TICKET, .PENDING_WAITER, .PENDING_HEAD, .TERMINAL_TICKET, .TERMINAL_WAITER, .MISMATCH_HEAD] {
		kind := it;
		drain := prepared_world_output(kind);
		selector := world_output_selector(drain, kind);
		probe := Output_Probe.{
			direct = direct,
			job = .{
				drain = drain,
				action = ifx selector.kind == .HEAD
					then .STOP_AND_RELEASE_SESSION
					else ifx selector.update.use_waiter
						then .RELEASE_WAITER
						else .RELEASE_TICKET,
			},
		};

		allocator := open_output_probe(*probe);
		ok, output, error := Service.acquire_world(drain.fixture.host.service, selector,, allocator);
		assert(probe.gate_progress && probe.job.ok && !ok && error.code == .INVALID_HANDLE);
		if selector.kind != .HEAD {
			retired_slot := ifx selector.update.use_waiter
				then drain.first.slot
				else drain.ticket.slot;
			retired_generation := ifx selector.update.use_waiter
				then drain.first.generation
				else drain.ticket.generation;
			assert(probe.job.replacement.slot == retired_slot && probe.job.replacement.generation != retired_generation);
			release(drain.fixture, probe.job.replacement);
		}

		free_world_output(*output, allocator);
		close_output_probe(*probe);
		if selector.kind == .HEAD {
			free(selector.head.expected_frontier.data);
		}

		finish_drain(
			drain,
			first_released = selector.kind != .HEAD && selector.update.use_waiter,
			ticket_released = selector.kind != .HEAD && !selector.update.use_waiter,
			session_released = selector.kind == .HEAD,
			held = selector.kind != .HEAD
		);
	}

	print("X3 world-acquisition output retirement/reuse (direct = %) \e[92mPASS\e[0m\n", direct);
}

test_world_output_changes :: (direct := false) {
	for World_Output.[.PENDING_TICKET, .PENDING_WAITER, .PENDING_HEAD, .MISMATCH_HEAD] {
		kind := it;
		for Output_Action.[.COMPLETE_WORK, .REPLACE_HELD_SOURCE, .REQUEST_SHUTDOWN] {
			action := it;
			drain := prepared_world_output(kind);
			selector := world_output_selector(drain, kind);
			_, expected := Service.acquire_world(drain.fixture.host.service, selector);
			probe := Output_Probe.{
				direct = direct,
				job = .{drain = drain, action = action},
			};

			allocator := open_output_probe(*probe);
			ok, output := Service.acquire_world(drain.fixture.host.service, selector,, allocator);
			assert(probe.gate_progress && probe.job.ok && ok);
			assert_world_output(output, expected);
			current_ok, current := Service.acquire_world(drain.fixture.host.service, selector);
			assert(current_ok);
			if action == .COMPLETE_WORK && kind != .MISMATCH_HEAD {
				assert(current.kind == .ACQUIRED);
				release(drain.fixture, current.world);
			} else {
				assert(current.kind == .UNAVAILABLE);
				if kind == .MISMATCH_HEAD && action != .REQUEST_SHUTDOWN {
					assert(!Service.bytes_equal(current.published_frontier, output.published_frontier));
				}

				free_world_output(*current);
			}

			free_world_output(*output, allocator);
			free_world_output(*expected);
			close_output_probe(*probe);
			if selector.kind == .HEAD {
				free(selector.head.expected_frontier.data);
			}

			finish_drain(drain, held = action == .REQUEST_SHUTDOWN);
		}
	}

	print("X3 world snapshot survives completion/frontier/shutdown during copy (direct = %) \e[92mPASS\e[0m\n", direct);
}

test_world_output_revalidation_control :: () {
	for World_Output.[.PENDING_TICKET, .PENDING_HEAD] {
		drain := prepared_world_output(it);
		selector := world_output_selector(drain, it);
		drain.fixture.session.faults.allow_stale_byte_export = true;
		probe := Output_Probe.{
			direct = true,
			job = .{
				drain = drain,
				action = ifx selector.kind == .HEAD
					then .STOP_AND_RELEASE_SESSION
					else .RELEASE_TICKET,
			},
		};

		allocator := open_output_probe(*probe);
		ok, output := Service.acquire_world(drain.fixture.host.service, selector,, allocator);
		assert(probe.gate_progress && probe.job.ok && ok && output.kind == .PENDING, "\e[91mStale byte-export negative control was not detected.\e[0m");
		free_world_output(*output, allocator);
		close_output_probe(*probe);
		if selector.kind == .HEAD {
			free(selector.head.expected_frontier.data);
		}

		if selector.kind != .HEAD {
			release(drain.fixture, probe.job.replacement);
		}

		finish_drain(
			drain,
			ticket_released = selector.kind != .HEAD,
			session_released = selector.kind == .HEAD,
			held = selector.kind != .HEAD
		);
	}

	print("X3 stale world byte-export negative controls \e[92mPASS\e[0m\n");
}

test_retained_source_byte_limit :: () {
	FIRST :: "first :: 1;";
	SECOND :: "second :: 2;";
	fixture := open("retained-source-byte-limit", retained_source_bytes = FIRST.count + SECOND.count);
	first := submit(fixture, FIRST);
	world := world_of(fixture, first);
	{
		batch := Service.begin_batch(fixture.host);
		assert(Service.set_overlay(*batch, "a.jai", "second :: 22;"));
		ok, accepted, error := Service.submit_batch(*batch);
		assert(!ok && !accepted.ticket.owner_token && !accepted.frontier.count);
		assert(error.code == .ADMISSION_DENIED && error.admission.kind == .LIMIT && error.admission.limit == .RETAINED_SOURCE_BYTES);
		free(error.path.data);
	}

	second := submit(fixture, SECOND);
	current := world_of(fixture, second);
	release(fixture, world);
	release(fixture, current);
	release(fixture, first);
	release(fixture, second);
	close(fixture);
	assert_no_owned_allocations();
	print("X5 aggregate retained source byte limit exact/one-over/retry \e[92mPASS\e[0m\n");
}

test_owned_byte_limit :: () {
	fixture := open("owned-byte-limit");
	heap := *fixture.session.heap;
	allocator := Service.owner_allocator(fixture.session);
	baseline := heap.charged_bytes;
	limit := heap.byte_limit;
	EXTRA :: 64;
	heap.byte_limit = baseline + EXTRA + size_of(Service.Owned_Allocation);
	before := allocation_ledger.allocation_attempts;
	assert(!allocator.proc(.ALLOCATE, EXTRA + 1, 0, null, allocator.data));
	assert(allocation_ledger.allocation_attempts == before && heap.charged_bytes == baseline);
	storage := allocator.proc(.ALLOCATE, EXTRA, 0, null, allocator.data).(*u8);
	assert(storage && heap.charged_bytes == heap.byte_limit);
	storage.* = 42;
	assert(!allocator.proc(.RESIZE, EXTRA, EXTRA, storage, allocator.data));
	assert(storage.* == 42 && heap.charged_bytes == heap.byte_limit);
	free(storage,, allocator);
	assert(heap.charged_bytes == baseline);
	heap.byte_limit = limit;
	{
		frontier := fixture.session.provider.accepted_frontier;
		batch := Service.begin_batch(fixture.host);
		assert(Service.bytes_equal(batch.description.accepted_frontier, frontier));
		assert(Service.set_overlay(*batch, "a.jai", "answer :: 42;"));
		heap.byte_limit = baseline;
		ok, accepted, error := Service.submit_batch(*batch);
		assert(!ok && !accepted.ticket.owner_token && !accepted.frontier.count);
		assert(error.code == .ADMISSION_DENIED && error.admission.kind == .RESOURCE_EXHAUSTED, "Owned byte admission: %", error);
		assert(Service.bytes_equal(fixture.session.provider.accepted_frontier, frontier) && !fixture.session.provider.documents.count);
		assert(heap.charged_bytes == baseline);
		free(error.path.data);
	}

	heap.byte_limit = limit;
	ticket := submit(fixture, "answer :: 42;");
	world := world_of(fixture, ticket);
	release(fixture, world);
	release(fixture, ticket);
	close(fixture);
	print("X5 aggregate owned byte limit exact/one-over/resize rollback \e[92mPASS\e[0m\n");
}

Owner_Delegate_Probe :: struct {
	delegate: Allocator;
	owner: Allocator;
	direct: bool;
	entered: s64;
}

owner_delegate_probe_job :: (thread: *Thread) -> s64 {
	probe := thread.data.(*Owner_Delegate_Probe);
	assert(!probe.owner.proc(.ALLOCATE, 1, 0, null, probe.owner.data));
	return 0;
}

owner_delegate_probe :: (mode: Allocator_Mode, size: s64, old_size: s64, old_memory: *void, data: *void) -> *void {
	probe := data.(*Owner_Delegate_Probe);
	probe.entered += 1;
	thread := Thread.{data = probe};
	if probe.direct {
		owner_delegate_probe_job(*thread);
	} else {
		assert(thread_init(*thread, owner_delegate_probe_job));
		thread_start(*thread);
		assert(thread_is_done(*thread, 10_000), "Owner delegate held the heap gate across a callback.");
		thread_deinit(*thread);
	}

	return probe.delegate.proc(mode, size, old_size, old_memory, probe.delegate.data);
}

test_owner_delegate_gate :: () {
	service: Service.Service;
	heap := Service.Owned_Heap.{service = *service};
	init(*heap.gate);
	defer Service.release_owner_heap(*heap);

	owner := Allocator.{proc = Service.owned_allocate, data = *heap};
	SMALL :: 8;
	for bool.[true, false] {
		probe := Owner_Delegate_Probe.{delegate = context.default_allocator, owner = owner, direct = it};
		heap.byte_limit = SMALL + size_of(Service.Owned_Allocation);
		heap.delegate = .{proc = owner_delegate_probe, data = *probe};
		storage := owner.proc(.ALLOCATE, SMALL, 0, null, owner.data);
		assert(storage && probe.entered == 1 && heap.charged_bytes == heap.byte_limit, "Owner charge %, callbacks %.", heap.charged_bytes, probe.entered);
		owner.proc(.FREE, 0, SMALL, storage, owner.data);
		assert(probe.entered == 2 && !heap.charged_bytes && !service.owned_allocations);
	}

	print("X5 tracked heap delegate gate progress and pending quota \e[92mPASS\e[0m\n");
}

test_source_batch_pool_checks :: () {
	for Output_Action.[.REQUEST_SHUTDOWN, .RETIRE_AND_REUSE_SESSION] {
		action := it;
		for Output_Action.[.TAKE_RETAIN_CAPACITY, .TAKE_OPERATION_CAPACITY] {
			quota_action := it;
			for 0..3 {
				backing := it;
				for bool.[false, true] {
					retry := it;
					for bool.[false, true] {
						threaded := it;
						for bool.[false, true] {
							advance_frontier := it;
							for 0..(ifx advance_frontier then 2 else 1) {
								test_source_registration_failure_control(
									update				= backing == 0,
									arrays				= backing == 2,
									revisions			= backing == 3,
									retry				= retry,
									cleanup_action		= action,
									cleanup_on_thread	= threaded,
									advance_frontier	= advance_frontier,
									late_quota			= quota_action,
									precedence_control	= it == 1,
									frontier_control	= it == 2,
									gate_check			= true
								);
							}
						}
					}
				}
			}
		}
	}

	for Output_Action.[.TAKE_RETAIN_CAPACITY, .TAKE_OPERATION_CAPACITY] {
		action := it;
		for 0..3 {
			backing := it;
			for bool.[false, true] {
				retry := it;
				for bool.[false, true] {
					threaded := it;
					for bool.[false, true] {
						if !it || retry {
							test_source_registration_failure_control(
								update				= backing == 0,
								arrays				= backing == 2,
								revisions			= backing == 3,
								retry				= retry,
								cleanup_action		= action,
								cleanup_on_thread	= threaded,
								restore_quota		= true,
								precedence_control	= it,
								gate_check			= true
							);
						}
					}

					for bool.[false, true] {
						advance_frontier := it;
						for bool.[false, true] {
							if it && !advance_frontier && !retry {
								continue;
							}


							test_source_registration_failure_control(
								update				= backing == 0,
								arrays				= backing == 2,
								revisions			= backing == 3,
								retry				= retry,
								cleanup_action		= action,
								cleanup_on_thread	= threaded,
								advance_frontier	= advance_frontier,
								precedence_control	= it,
								gate_check			= true
							);
						}
					}
				}
			}
		}
	}

	for Output_Action.[.FILL_REGISTRATION_CAPACITY, .FILL_OPERATION_CAPACITY] {
		action := it;
		for 0..3 {
			backing := it;
			for bool.[false, true] {
				retry := it;
				for bool.[false, true] {
					threaded := it;
					for bool.[false, true] {
						if !it || retry {
							test_source_registration_failure_control(
								update				= backing == 0,
								arrays				= backing == 2,
								revisions			= backing == 3,
								retry				= retry,
								cleanup_action		= action,
								cleanup_on_thread	= threaded,
								precedence_control	= it,
								gate_check			= true
							);
						}
					}
				}
			}
		}
	}

	for Output_Action.[.REQUEST_SHUTDOWN, .RETIRE_AND_REUSE_SESSION, .REPLACE_SOURCE] {
		action := it;
		for 0..3 {
			backing := it;
			for bool.[false, true] {
				retry := it;
				for bool.[false, true] {
					threaded := it;
					for bool.[false, true] {
						advance_frontier := it;
						if action == .REPLACE_SOURCE && advance_frontier {
							continue;
						}


						for 0..(ifx advance_frontier then 2 else 1) {
							test_source_registration_failure_control(
								update				= backing == 0,
								arrays				= backing == 2,
								revisions			= backing == 3,
								retry				= retry,
								cleanup_action		= action,
								cleanup_on_thread	= threaded,
								advance_frontier	= advance_frontier,
								precedence_control	= it == 1,
								frontier_control	= it == 2,
								gate_check			= true
							);
						}
					}
				}
			}
		}
	}

	for bool.[false, true] {
		test_source_registration_receipt_retry(update = true, list = it, receipt_gate_check = true);
		test_source_registration_receipt_retry(update = true, list = it, receipt_gate_check = true, hold_gate = true);
	}

	for 0..7 {
		backing := it;
		for bool.[false, true] {
			retry := it;
			test_source_registration_failure_control(
				update		= backing == 0,
				list		= backing == 2,
				provider	= backing == 3,
				arrays		= backing == 4,
				states		= backing == 5,
				revisions	= backing == 6,
				pool		= backing == 7,
				retry		= retry,
				gate_check	= true
			);

			test_source_registration_failure_control(
				update		= backing == 0,
				list		= backing == 2,
				provider	= backing == 3,
				arrays		= backing == 4,
				states		= backing == 5,
				revisions	= backing == 6,
				pool		= backing == 7,
				retry		= retry,
				gate_check	= true,
				hold_gate	= true
			);
		}
	}
	for 0..6 {
		backing := it;
		for bool.[false, true] {
			list := it;
			if backing == 1 && !list {
				continue;
			}


			test_source_registration_receipt_retry(
				list = list,
					transfer	= backing == 0,
					provider	= backing == 2,
					arrays		= backing == 3,
					states		= backing == 4,
					revisions	= backing == 5,
				receipt_gate_check = true
			);

			test_source_registration_receipt_retry(
				list = list,
				transfer	= backing == 0,
				provider	= backing == 2,
				arrays		= backing == 3,
				states		= backing == 4,
				revisions	= backing == 5,
				receipt_gate_check = true,
				hold_gate = true
			);
		}
	}

	for 0..6 {
		test_source_registration_failures(
			update		= it == 1,
			list		= it == 2,
			provider	= it == 3,
			arrays		= it == 4,
			states		= it == 5,
			revisions	= it == 6,
			registration_gate_check = true
		);

		test_source_registration_failures(
			update		= it == 1,
			list		= it == 2,
			provider	= it == 3,
			arrays		= it == 4,
			states		= it == 5,
			revisions	= it == 6,
			registration_gate_check = true,
			hold_gate = true
		);
	}

	test_retained_source_byte_limit();
	test_owned_byte_limit();
	test_owner_delegate_gate();
	test_source_batch_pool_defaults();
	test_source_registration_failures(batch_sources = true);
	test_source_registration_failures(batch_sources = true, source_gate_check = true);
	test_source_registration_failures(batch_sources = true, source_gate_check = true, hold_gate = true);
	test_source_registration_failures(batch_sources = true, batch_pair = true);
	test_source_registration_failures(batch_sources = true, batch_pair = true, source_gate_check = true);
	test_source_registration_failures(batch_sources = true, batch_pair = true, source_gate_check = true, hold_gate = true);
	test_source_registration_failures(batch_source_bytes = true);
	test_source_registration_failures(batch_source_bytes = true, source_gate_check = true);
	test_source_registration_failures(batch_source_bytes = true, source_gate_check = true, hold_gate = true);
	test_source_registration_failures(batch_source_bytes = true, batch_pair = true);
	test_source_registration_failures(batch_source_bytes = true, batch_pair = true, source_gate_check = true);
	test_source_registration_failures(batch_source_bytes = true, batch_pair = true, source_gate_check = true, hold_gate = true);
	test_source_registration_failures(batch_source_bytes = true, empty_source = true);
	test_source_registration_failures(batch_source_identities = true);
	test_source_registration_failures(batch_source_identities = true, source_gate_check = true);
	test_source_registration_failures(batch_source_identities = true, source_gate_check = true, hold_gate = true);
	print("Source revision-identity allocation permits gate progress and detects the held-gate control \e[92mPASS\e[0m\n");
	test_source_registration_failures(batch_source_identities = true, batch_pair = true);
	test_source_registration_failures(batch_source_identities = true, batch_pair = true, source_gate_check = true);
	test_source_registration_failures(batch_source_identities = true, batch_pair = true, source_gate_check = true, hold_gate = true);
	test_source_registration_failures(batch_source_identities = true, empty_source = true);
	test_source_batch_source_event_failures();
	test_source_batch_edit_failures();
	test_source_registration_failures(batch_state_list = true);
	test_source_registration_failures(batch_state_list = true, batch_pair = true);
	for bool.[false, true] {
		test_source_registration_failures(batch_state_list = true, batch_pair = it, source_gate_check = true);
		test_source_registration_failures(batch_state_list = true, batch_pair = it, source_gate_check = true, hold_gate = true);
	}
	test_source_batch_reference_storage();
	test_source_registration_failures(batch_context_list = true);
	test_source_registration_failures(batch_context_list = true, batch_pair = true);
	for Service.Event_Kind.[.SET_OVERLAY, .EDIT_OVERLAY, .OBSERVE_DISK] {
		test_source_registration_failures(batch_context_list = true, batch_pair = true, event_kind = it, source_gate_check = true);
		test_source_registration_failures(
			batch_context_list = true,
			batch_pair = true,
			event_kind = it,
			source_gate_check = true,
			hold_gate = true
		);
	}
	test_source_batch_commit_storage();
	test_source_candidate_capture();
	test_source_candidate_world_backing();
	test_source_candidate_task_backing();
	test_source_candidate_join_backing();
	test_source_candidate_join_admission();
	test_source_candidate_join_admission(gate_check = true);
	test_source_candidate_join_admission(gate_check = true, hold_gate = true);
	print("Source candidate-join allocation permits gate progress and detects the held-gate control \e[92mPASS\e[0m\n");
	for Source_Candidate_Join_Race.[.OPERATIONS_CAPACITY, .READY_CAPACITY] {
		test_source_candidate_join_admission(race = it, gate_check = true);
		test_source_candidate_join_admission(race = it, gate_check = true, hold_gate = true);
	}
	print("Source candidate-join retry allocations permit gate progress and detect held-gate controls \e[92mPASS\e[0m\n");
	for Source_Candidate_Join_Cleanup.[
		.REPLACED_OPERATIONS,
		.REPLACED_READY,
		.UNUSED_OPERATIONS,
		.UNUSED_READY,
		.PARTIAL_OPERATIONS,
		.RETRY_OPERATIONS,
		.RETRY_READY,
		.PUBLISHED_OPERATIONS,
		.PUBLISHED_READY
	] {
		cleanup := it;
		for 0..2 {
			control := it;
			for bool.[false, true] {
				if control == 2 && it {
					continue;
				}


				test_source_candidate_join_admission(direct = it, cleanup = cleanup, control = control);
			}
		}
	}

	test_source_candidate_join_admission(direct = true);
	for bool.[false, true] {
		direct := it;
		for Source_Candidate_Join_Race.[.OPERATIONS_CAPACITY, .READY_CAPACITY, .PUBLISHED] {
			test_source_candidate_join_admission(direct = direct, race = it);
		}
	}
	test_source_candidate_capture_admission();
	test_source_candidate_capture_admission(gate_check = true);
	test_source_candidate_capture_admission(gate_check = true, hold_gate = true);
	print("Source candidate-capture allocation permits gate progress and detects the held-gate control \e[92mPASS\e[0m\n");
	test_source_candidate_capture_admission(world_backing = true, gate_check = true);
	test_source_candidate_capture_admission(world_backing = true, gate_check = true, hold_gate = true);
	print("Source candidate-world allocations permit gate progress and detect held-gate controls \e[92mPASS\e[0m\n");
	test_source_candidate_capture_admission(task_backing = true, gate_check = true);
	test_source_candidate_capture_admission(task_backing = true, gate_check = true, hold_gate = true);
	print("Source candidate-task allocations permit gate progress and detect held-gate controls \e[92mPASS\e[0m\n");
	test_source_candidate_capture_admission(task_backing = true, capacity_retry = true, ready_retry = true, gate_check = true);
	test_source_candidate_capture_admission(task_backing = true, capacity_retry = true, ready_retry = true, gate_check = true, hold_gate = true);
	print("Source ready-queue retry allocation permits gate progress and detects the held-gate control \e[92mPASS\e[0m\n");
	test_source_candidate_capture_admission(task_backing = true, capacity_retry = true, gate_check = true);
	test_source_candidate_capture_admission(task_backing = true, capacity_retry = true, gate_check = true, hold_gate = true);
	print("Source task-list retry allocation permits gate progress and detects the held-gate control \e[92mPASS\e[0m\n");
	test_source_candidate_capture_admission(world_backing = true, capacity_retry = true, gate_check = true);
	test_source_candidate_capture_admission(world_backing = true, capacity_retry = true, gate_check = true, hold_gate = true);
	print("Source world-list retry allocation permits gate progress and detects the held-gate control \e[92mPASS\e[0m\n");
	test_source_candidate_final_revalidation();
	test_source_candidate_discard_cleanup();
	for Source_Candidate_Cleanup_Case.[.RECEIPT_REJECT, .PARTIAL_REJECT, .RETRY_DISCARD, .REPLACED_LIST, .UNUSED_LIST] {
		scenario := it;
		for 0..2 {
			if scenario == .RECEIPT_REJECT && !it {
				continue;
			}


			test_source_candidate_discard_cleanup(scenario = scenario, control = it);
		}
	}
	test_source_candidate_final_revalidation(direct = true);
	test_source_candidate_capture_admission(direct = true);
	test_source_candidate_capture_admission(combined = true);
	test_source_candidate_capture_admission(direct = true, combined = true);
	for bool.[false, true] {
		direct := it;
		test_source_candidate_capture_admission(direct = direct, combined = true, reject_receipt = true);
		test_source_candidate_capture_admission(direct = direct, combined = true, reject_receipt = true, reference_control = true);
		for Service.Event_Kind.[.SET_OVERLAY, .EDIT_OVERLAY, .OBSERVE_DISK] {
			event_kind := it;
			test_source_candidate_capture_admission(direct = direct, combined = true, paired = true, event_kind = event_kind);
			for bool.[false, true] {
				test_source_candidate_capture_admission(
					direct = direct,
					combined = true,
					paired = true,
					event_kind = event_kind,
					reject_receipt = true,
					reference_control = it
				);
			}
		}
	}
	for bool.[false, true] {
		direct := it;
		test_source_candidate_capture_admission(direct = direct, task_backing = true);
		for bool.[false, true] {
			test_source_candidate_capture_admission(
				direct = direct,
				task_backing = true,
				capacity_retry = true,
				ready_retry = it
			);
		}
	}

	for bool.[false, true] {
		direct := it;
		test_source_candidate_capture_admission(direct = direct, world_backing = true);
		test_source_candidate_capture_admission(
			direct = direct,
			world_backing = true,
			capacity_retry = true
		);
		for u64.[0xFFFFFFFFFFFFFFFE, 0xFFFFFFFFFFFFFFFF] {
			test_source_candidate_capture_admission(
				direct = direct,
				world_backing = true,
				world_token = it
			);
		}
	}
	test_source_batch_frontier_storage();
	test_source_batch_metadata_storage();
	test_source_registration_failures(batch_paths = true);
	test_source_registration_failures(batch_paths = true, batch_pair = true);
	test_source_registration_failures(batch_paths = true, path_error = true, event_kind = .OBSERVE_DISK);
	for bool.[false, true] {
		test_source_registration_failures(batch_paths = true, batch_pair = it, source_gate_check = true);
		test_source_registration_failures(batch_paths = true, batch_pair = it, source_gate_check = true, hold_gate = true);
	}

	test_source_registration_failures(batch_paths = true, path_error = true, event_kind = .OBSERVE_DISK, source_gate_check = true);
	test_source_registration_failures(
		batch_paths = true,
		path_error = true,
		event_kind = .OBSERVE_DISK,
		source_gate_check = true,
		hold_gate = true
	);
	test_source_batch_construction_reference_rollback();
	test_source_batch_construction_reference_rollback(frontier = true);
	for Service.Event_Kind.[.SET_OVERLAY, .EDIT_OVERLAY, .OBSERVE_DISK] {
		event_kind := it;
		if event_kind != .SET_OVERLAY {
			test_source_batch_construction_reference_rollback(
				frontier = true,
				event_kind = event_kind
			);
		}

		test_source_batch_construction_reference_rollback(
			frontier = true,
			batch_pair = true,
			event_kind = event_kind
		);
	}

	test_source_batch_construction_reference_rollback(
		frontier = true,
		new_document = true
	);

	for Service.Event_Kind.[.SET_OVERLAY, .EDIT_OVERLAY, .OBSERVE_DISK] {
		event_kind := it;
		for 1..2 {
			test_source_batch_construction_reference_rollback(
				commit = true,
				commit_callback_at = it,
				event_kind = event_kind
			);
		}
	}

	for 1..2 {
		test_source_batch_construction_reference_rollback(
			commit = true,
			commit_callback_at = it,
			new_document = true
		);
	}

	test_source_batch_construction_reference_rollback(state_list = true);
	test_source_batch_construction_reference_rollback(reference_list = true);
	test_source_batch_construction_reference_rollback(context_list = true);
	test_source_batch_construction_reference_rollback(paths = true);
	test_source_batch_construction_reference_rollback(paths = true, path_error = true, event_kind = .OBSERVE_DISK);
	test_source_batch_construction_reference_rollback(sources = true);
	test_source_batch_construction_reference_rollback(source_bytes = true);
	test_source_batch_construction_reference_rollback(source_identities = true);
	test_source_batch_construction_reference_rollback(edits = true);
	test_source_batch_construction_reference_rollback(edits = true, sequential_edits = true);
	test_source_batch_construction_reference_rollback(metadata = true);
	test_source_batch_construction_reference_rollback(metadata = true, event_kind = .EDIT_OVERLAY);
	test_source_batch_construction_reference_rollback(metadata = true, event_kind = .OBSERVE_DISK);
	test_source_batch_construction_reference_rollback(metadata = true, later_event = true);
	test_source_batch_construction_reference_rollback(metadata = true, event_kind = .EDIT_OVERLAY, later_event = true);
	test_source_batch_construction_reference_rollback(metadata = true, event_kind = .OBSERVE_DISK, later_event = true);
	test_source_batch_construction_cleanup();
	for Service.Event_Kind.[.SET_OVERLAY, .EDIT_OVERLAY, .OBSERVE_DISK] {
		event_kind := it;
		for bool.[false, true] {
			batch_pair := it;
			test_source_batch_construction_cleanup(
				frontier = true,
				batch_pair = batch_pair,
				event_kind = event_kind
			);
			test_source_batch_construction_cleanup(
				frontier = true,
				batch_pair = batch_pair,
				reject_transfer = true,
				event_kind = event_kind
			);
		}
	}

	test_source_batch_construction_cleanup(
		frontier = true,
		new_document = true
	);
	test_source_batch_construction_cleanup(
		frontier = true,
		new_document = true,
		reject_transfer = true
	);

	for Service.Event_Kind.[.SET_OVERLAY, .EDIT_OVERLAY, .OBSERVE_DISK] {
		event_kind := it;
		for 1..2 {
			test_source_batch_construction_cleanup(
				commit = true,
				commit_capture_at = it,
				event_kind = event_kind
			);
			test_source_batch_construction_cleanup(
				commit = true,
				commit_capture_at = it,
				commit_reject_at = 3,
				event_kind = event_kind
			);
		}

		test_source_batch_construction_cleanup(
			commit = true,
			commit_reject_at = 2,
			event_kind = event_kind
		);
	}

	for 1..2 {
		test_source_batch_construction_cleanup(
			commit = true,
			commit_capture_at = it,
			new_document = true
		);
		test_source_batch_construction_cleanup(
			commit = true,
			commit_capture_at = it,
			commit_reject_at = 3,
			new_document = true
		);
	}

	test_source_batch_construction_cleanup(
		commit = true,
		commit_reject_at = 2,
		new_document = true
	);
	test_source_batch_construction_cleanup(state_list = true);
	test_source_batch_construction_cleanup(reference_list = true);
	test_source_batch_construction_cleanup(context_list = true, new_document = true);
	test_source_batch_construction_cleanup(paths = true);
	test_source_batch_construction_cleanup(paths = true, path_error = true, event_kind = .OBSERVE_DISK);
	test_source_batch_construction_cleanup(new_document = true);
	test_source_batch_state_cleanup_lifecycle();
	test_source_batch_state_cleanup_lifecycle(revisions = true);
	test_source_batch_construction_cleanup(revisions = true);
	test_source_batch_construction_cleanup(sources = true);
	test_source_batch_construction_cleanup(source_bytes = true);
	test_source_batch_construction_cleanup(source_identities = true);
	test_source_batch_construction_cleanup(edits = true);
	test_source_batch_construction_cleanup(edits = true, sequential_edits = true);
	test_source_batch_construction_cleanup(edits = true, sequential_edits = true, reject_later_edit = true);
	test_source_batch_construction_cleanup(edits = true, sequential_edits = true, final_scratch = true);
	test_source_batch_construction_cleanup(metadata = true);
	test_source_batch_construction_cleanup(metadata = true, event_kind = .EDIT_OVERLAY);
	test_source_batch_construction_cleanup(metadata = true, event_kind = .OBSERVE_DISK);
	test_source_batch_construction_cleanup(metadata = true, later_event = true);
	test_source_batch_construction_cleanup(metadata = true, event_kind = .EDIT_OVERLAY, later_event = true);
	test_source_batch_construction_cleanup(metadata = true, event_kind = .OBSERVE_DISK, later_event = true);
	test_source_batch_construction_cleanup(metadata = true, metadata_reject_at = 2);
	test_source_batch_construction_cleanup(metadata = true, metadata_reject_at = 3);
	test_source_batch_construction_cleanup(metadata = true, event_kind = .EDIT_OVERLAY, metadata_reject_at = 2);
	test_source_batch_construction_cleanup(metadata = true, event_kind = .EDIT_OVERLAY, metadata_reject_at = 3);
	test_source_batch_construction_cleanup(metadata = true, event_kind = .OBSERVE_DISK, metadata_reject_at = 2);
	test_source_batch_construction_cleanup(metadata = true, event_kind = .OBSERVE_DISK, metadata_reject_at = 3);
	test_source_batch_construction_cleanup(metadata = true, event_kind = .OBSERVE_DISK, metadata_reject_at = 4);
	for 2..13 {
		test_source_batch_construction_cleanup(
			metadata = true,
			later_event = true,
			metadata_reject_at = it
		);
	}

	for 2..13 {
		test_source_batch_construction_cleanup(
			metadata = true,
			event_kind = .EDIT_OVERLAY,
			later_event = true,
			metadata_reject_at = it
		);
	}

	for 2..14 {
		test_source_batch_construction_cleanup(
			metadata = true,
			event_kind = .OBSERVE_DISK,
			later_event = true,
			metadata_reject_at = it
		);
	}

	test_source_batch_construction_receipt_retry();
	test_source_batch_construction_receipt_retry(context_list = true);
	test_source_batch_construction_receipt_retry(paths = true);
	test_source_batch_construction_receipt_retry(paths = true, path_error = true);
	test_source_batch_construction_receipt_retry(commit = true, commit_callback_at = 1);
	test_source_batch_construction_receipt_retry(commit = true, commit_callback_at = 2);
	for bool.[false, true] {
		list := it;
		for Service.Event_Kind.[.SET_OVERLAY, .EDIT_OVERLAY, .OBSERVE_DISK] {
			event_kind := it;
			for bool.[false, true] {
				if it && event_kind != .SET_OVERLAY {
					continue;
				}


				test_source_batch_storage_admission(
					receipt_retry = true,
					list = list,
					batch_commit = true,
					batch_pair = !it,
					new_document = it,
					event_kind = event_kind,
					source_retry_gate_check = true
				);

				test_source_batch_storage_admission(
					receipt_retry = true,
					list = list,
					batch_commit = true,
					batch_pair = !it,
					new_document = it,
					event_kind = event_kind,
					source_retry_gate_check = true,
					hold_gate = true
				);
			}
		}
	}

	test_source_batch_construction_receipt_retry(
		commit = true,
		commit_callback_at = 1,
		event_kind = .EDIT_OVERLAY
	);

	test_source_batch_construction_receipt_retry(
		commit = true,
		commit_callback_at = 2,
		event_kind = .EDIT_OVERLAY
	);

	test_source_batch_construction_receipt_retry(
		commit = true,
		commit_callback_at = 1,
		event_kind = .OBSERVE_DISK
	);

	test_source_batch_construction_receipt_retry(
		commit = true,
		commit_callback_at = 2,
		event_kind = .OBSERVE_DISK
	);

	test_source_batch_construction_receipt_retry(
		commit = true,
		commit_callback_at = 1,
		new_document = true
	);

	test_source_batch_construction_receipt_retry(
		commit = true,
		commit_callback_at = 2,
		new_document = true
	);

	test_source_batch_construction_receipt_retry(frontier = true);
	test_source_batch_construction_receipt_retry(frontier = true, batch_pair = true);
	test_source_batch_construction_receipt_retry(frontier = true, event_kind = .EDIT_OVERLAY);
	test_source_batch_construction_receipt_retry(frontier = true, event_kind = .OBSERVE_DISK);
	test_source_batch_construction_receipt_retry(frontier = true, batch_pair = true, event_kind = .EDIT_OVERLAY);
	test_source_batch_construction_receipt_retry(frontier = true, batch_pair = true, event_kind = .OBSERVE_DISK);
	test_source_batch_construction_receipt_retry(frontier = true, new_document = true);
	for bool.[false, true] {
		list := it;
		for Service.Event_Kind.[.SET_OVERLAY, .EDIT_OVERLAY, .OBSERVE_DISK] {
			event_kind := it;
			for 0..(ifx event_kind == .SET_OVERLAY then 2 else 1) {
				test_source_batch_storage_admission(
					receipt_retry = true,
					list = list,
					batch_frontier = true,
					batch_pair = it == 1,
					new_document = it == 2,
					event_kind = event_kind,
					source_retry_gate_check = true
				);

				test_source_batch_storage_admission(
					receipt_retry = true,
					list = list,
					batch_frontier = true,
					batch_pair = it == 1,
					new_document = it == 2,
					event_kind = event_kind,
					source_retry_gate_check = true,
					hold_gate = true
				);
			}
		}
	}

	test_source_batch_construction_receipt_retry(state_list = true);
	test_source_batch_construction_receipt_retry(reference_list = true);
	test_source_batch_construction_receipt_retry(revisions = true);
	test_source_batch_construction_receipt_retry(sources = true);
	test_source_batch_construction_receipt_retry(source_bytes = true);
	test_source_batch_construction_receipt_retry(source_identities = true);
	for bool.[false, true] {
		list := it;
		for Service.Event_Kind.[.SET_OVERLAY, .EDIT_OVERLAY, .OBSERVE_DISK] {
			event_kind := it;
			for 0..3 {
				test_source_batch_storage_admission(
					receipt_retry = true,
					list = list,
					batch_state_list = it == 0,
					batch_reference_list = it == 1,
					batch_paths = it == 2,
					batch_context_list = it == 3,
					batch_pair = it == 3,
					event_kind = event_kind,
					source_retry_gate_check = true
				);

				test_source_batch_storage_admission(
					receipt_retry = true,
					list = list,
					batch_state_list = it == 0,
					batch_reference_list = it == 1,
					batch_paths = it == 2,
					batch_context_list = it == 3,
					batch_pair = it == 3,
					event_kind = event_kind,
					source_retry_gate_check = true,
					hold_gate = true
				);
			}

			for bool.[false, true] {
				test_source_batch_storage_admission(
					receipt_retry = true,
					list = list,
					batch_states = it,
					batch_revisions = !it,
					event_kind = event_kind,
					source_retry_gate_check = true
				);

				test_source_batch_storage_admission(
					receipt_retry = true,
					list = list,
					batch_states = it,
					batch_revisions = !it,
					event_kind = event_kind,
					source_retry_gate_check = true,
					hold_gate = true
				);
			}
		}

		test_source_batch_storage_admission(receipt_retry = true, list = list, batch_sources = true, source_retry_gate_check = true);
		test_source_batch_storage_admission(
			receipt_retry = true,
			list = list,
			batch_sources = true,
			source_retry_gate_check = true,
			hold_gate = true
		);
		for bool.[false, true] {
			test_source_batch_storage_admission(
				receipt_retry = true,
				list = list,
				batch_source_identities = !it,
				batch_source_bytes = it,
				source_retry_gate_check = true
			);
			test_source_batch_storage_admission(
				receipt_retry = true,
				list = list,
				batch_source_identities = !it,
				batch_source_bytes = it,
				source_retry_gate_check = true,
				hold_gate = true
			);
		}
	}

	test_source_batch_construction_receipt_retry(edits = true);
	test_source_batch_construction_receipt_retry(edits = true, sequential_edits = true);
	for bool.[false, true] {
		list := it;
		for bool.[false, true] {
			test_source_batch_storage_admission(
				receipt_retry = true,
				list = list,
				batch_edits = true,
				sequential_edits = it,
				event_kind = .EDIT_OVERLAY,
				source_retry_gate_check = true
			);

			test_source_batch_storage_admission(
				receipt_retry = true,
				list = list,
				batch_edits = true,
				sequential_edits = it,
				event_kind = .EDIT_OVERLAY,
				source_retry_gate_check = true,
				hold_gate = true
			);
		}
	}
	for bool.[false, true] {
		list := it;
		for Service.Event_Kind.[.SET_OVERLAY, .EDIT_OVERLAY, .OBSERVE_DISK] {
			event_kind := it;
			for bool.[false, true] {
				test_source_batch_storage_admission(
					receipt_retry = true,
					list = list,
					batch_metadata = true,
					later_event = it,
					event_kind = event_kind,
					source_retry_gate_check = true
				);

				test_source_batch_storage_admission(
					receipt_retry = true,
					list = list,
					batch_metadata = true,
					later_event = it,
					event_kind = event_kind,
					source_retry_gate_check = true,
					hold_gate = true
				);
			}
		}
	}

	test_source_batch_storage_admission(retry_rejection = true, batch_metadata = true);
	test_source_batch_storage_admission(retry_rejection = true, batch_metadata = true, event_kind = .EDIT_OVERLAY);
	test_source_batch_storage_admission(retry_rejection = true, batch_metadata = true, event_kind = .OBSERVE_DISK);
	test_source_batch_storage_admission(retry_rejection = true, batch_metadata = true, later_event = true);
	test_source_batch_storage_admission(retry_rejection = true, batch_metadata = true, later_event = true, event_kind = .EDIT_OVERLAY);
	test_source_batch_storage_admission(retry_rejection = true, batch_metadata = true, later_event = true, event_kind = .OBSERVE_DISK);
	for bool.[false, true] {
		direct := it;
		for bool.[false, true] {
			test_source_batch_storage_admission(direct = direct, receipt_retry = true, list = it, batch_metadata = true);
			test_source_batch_storage_admission(direct = direct, receipt_retry = true, list = it, retry_rejection = true, batch_metadata = true);
			test_source_batch_storage_admission(direct = direct, receipt_retry = true, list = it, batch_metadata = true, event_kind = .EDIT_OVERLAY);
			test_source_batch_storage_admission(direct = direct, receipt_retry = true, list = it, retry_rejection = true, batch_metadata = true, event_kind = .EDIT_OVERLAY);
			test_source_batch_storage_admission(direct = direct, receipt_retry = true, list = it, batch_metadata = true, event_kind = .OBSERVE_DISK);
			test_source_batch_storage_admission(direct = direct, receipt_retry = true, list = it, retry_rejection = true, batch_metadata = true, event_kind = .OBSERVE_DISK);
			test_source_batch_storage_admission(direct = direct, receipt_retry = true, list = it, batch_metadata = true, later_event = true);
			test_source_batch_storage_admission(direct = direct, receipt_retry = true, list = it, retry_rejection = true, batch_metadata = true, later_event = true);
			test_source_batch_storage_admission(direct = direct, receipt_retry = true, list = it, batch_metadata = true, later_event = true, event_kind = .EDIT_OVERLAY);
			test_source_batch_storage_admission(
				direct = direct,
				receipt_retry = true,
				list = it,
				retry_rejection = true,
				batch_metadata = true,
				later_event = true,
				event_kind = .EDIT_OVERLAY
			);

			test_source_batch_storage_admission(direct = direct, receipt_retry = true, list = it, batch_metadata = true, later_event = true, event_kind = .OBSERVE_DISK);
			test_source_batch_storage_admission(
				direct = direct,
				receipt_retry = true,
				list = it,
				retry_rejection = true,
				batch_metadata = true,
				later_event = true,
				event_kind = .OBSERVE_DISK
			);
		}
	}

	test_source_batch_construction_callbacks();
	test_source_batch_construction_callbacks(context_list = true, batch_pair = true);
	test_source_batch_construction_callbacks(context_list = true, new_document = true);
	test_source_batch_construction_callbacks(context_list = true, batch_pair = true, event_kind = .EDIT_OVERLAY);
	test_source_batch_construction_callbacks(context_list = true, batch_pair = true, event_kind = .OBSERVE_DISK);
	test_source_batch_construction_callbacks(paths = true);
	test_source_batch_construction_callbacks(paths = true, batch_pair = true);
	test_source_batch_construction_callbacks(paths = true, batch_pair = true, event_kind = .EDIT_OVERLAY);
	test_source_batch_construction_callbacks(paths = true, batch_pair = true, event_kind = .OBSERVE_DISK);
	test_source_batch_construction_callbacks(paths = true, event_kind = .EDIT_OVERLAY);
	test_source_batch_construction_callbacks(paths = true, event_kind = .OBSERVE_DISK);
	test_source_batch_construction_callbacks(paths = true, event_kind = .OBSERVE_DISK, path_error = true);
	test_source_batch_construction_callbacks(commit = true, batch_pair = true, commit_callback_at = 1);
	test_source_batch_construction_callbacks(commit = true, batch_pair = true, commit_callback_at = 2);
	test_source_batch_construction_callbacks(
		commit = true,
		batch_pair = true,
		commit_callback_at = 1,
		event_kind = .EDIT_OVERLAY
	);

	test_source_batch_construction_callbacks(
		commit = true,
		batch_pair = true,
		commit_callback_at = 2,
		event_kind = .EDIT_OVERLAY
	);

	test_source_batch_construction_callbacks(
		commit = true,
		batch_pair = true,
		commit_callback_at = 1,
		event_kind = .OBSERVE_DISK
	);

	test_source_batch_construction_callbacks(
		commit = true,
		batch_pair = true,
		commit_callback_at = 2,
		event_kind = .OBSERVE_DISK
	);

	test_source_batch_construction_callbacks(
		commit = true,
		new_document = true,
		commit_callback_at = 1
	);

	test_source_batch_construction_callbacks(
		commit = true,
		new_document = true,
		commit_callback_at = 2
	);

	test_source_batch_construction_callbacks(frontier = true);
	test_source_batch_construction_callbacks(frontier = true, batch_pair = true);
	test_source_batch_construction_callbacks(frontier = true, event_kind = .EDIT_OVERLAY);
	test_source_batch_construction_callbacks(frontier = true, event_kind = .OBSERVE_DISK);
	test_source_batch_construction_callbacks(frontier = true, batch_pair = true, event_kind = .EDIT_OVERLAY);
	test_source_batch_construction_callbacks(frontier = true, batch_pair = true, event_kind = .OBSERVE_DISK);
	test_source_batch_construction_callbacks(frontier = true, new_document = true);
	test_source_batch_construction_callbacks(state_list = true);
	test_source_batch_construction_callbacks(state_list = true, event_kind = .EDIT_OVERLAY);
	test_source_batch_construction_callbacks(state_list = true, event_kind = .OBSERVE_DISK);
	for Service.Event_Kind.[.SET_OVERLAY, .EDIT_OVERLAY, .OBSERVE_DISK] {
		test_source_batch_construction_callbacks(
			state_list = true,
			batch_pair = true,
			event_kind = it
		);
	}

	test_source_batch_construction_callbacks(reference_list = true);
	test_source_batch_construction_callbacks(reference_list = true, event_kind = .EDIT_OVERLAY);
	test_source_batch_construction_callbacks(reference_list = true, event_kind = .OBSERVE_DISK);
	for Service.Event_Kind.[.SET_OVERLAY, .EDIT_OVERLAY, .OBSERVE_DISK] {
		test_source_batch_construction_callbacks(
			reference_list = true,
			batch_pair = true,
			event_kind = it
		);
	}

	test_source_batch_construction_callbacks(revisions = true);
	test_source_batch_construction_callbacks(sources = true);
	test_source_batch_construction_callbacks(source_bytes = true);
	test_source_batch_construction_callbacks(source_identities = true);
	test_source_batch_construction_callbacks(source_identities = true, event_kind = .EDIT_OVERLAY);
	test_source_batch_construction_callbacks(edits = true, event_kind = .EDIT_OVERLAY);
	test_source_batch_construction_callbacks(edits = true, sequential_edits = true, event_kind = .EDIT_OVERLAY);
	test_source_batch_construction_callbacks(edits = true, later_event = true, event_kind = .EDIT_OVERLAY);
	test_source_batch_construction_callbacks(metadata = true);
	test_source_batch_construction_callbacks(metadata = true, metadata_callback_at = 1);
	test_source_batch_construction_callbacks(metadata = true, metadata_callback_at = 2);
	for 1..10 {
		test_source_batch_construction_callbacks(metadata = true, metadata_callback_at = it, later_event = true);
	}

	for 1..3 {
		test_source_batch_construction_callbacks(metadata = true, metadata_callback_at = it, event_kind = .EDIT_OVERLAY);
	}

	for 1..4 {
		test_source_batch_construction_callbacks(metadata = true, metadata_callback_at = it, event_kind = .OBSERVE_DISK);
	}

	for 11..13 {
		test_source_batch_construction_callbacks(metadata = true, metadata_callback_at = it, later_event = true, event_kind = .EDIT_OVERLAY);
	}

	for 11..13 {
		test_source_batch_construction_callbacks(metadata = true, metadata_callback_at = it, later_event = true);
	}

	for 11..14 {
		test_source_batch_construction_callbacks(metadata = true, metadata_callback_at = it, later_event = true, event_kind = .OBSERVE_DISK);
	}

	test_source_batch_construction_callbacks(source_identities = true, event_kind = .OBSERVE_DISK);
	test_source_batch_construction_callbacks(source_bytes = true, event_kind = .EDIT_OVERLAY);
	test_source_batch_construction_callbacks(source_bytes = true, event_kind = .OBSERVE_DISK);
	test_source_batch_construction_callbacks(sources = true, event_kind = .EDIT_OVERLAY);
	test_source_batch_construction_callbacks(sources = true, event_kind = .OBSERVE_DISK);
	for Service.Event_Kind.[.SET_OVERLAY, .EDIT_OVERLAY, .OBSERVE_DISK] {
		test_source_batch_construction_callbacks(sources = true, batch_pair = true, event_kind = it);
		test_source_batch_construction_callbacks(source_bytes = true, batch_pair = true, event_kind = it);
		test_source_batch_construction_callbacks(source_identities = true, batch_pair = true, event_kind = it);
	}

	test_source_registration_failures(batch_states = true);
	test_source_registration_failures(batch_revisions = true);
	test_source_registration_failures(batch_revisions = true, source_gate_check = true);
	test_source_registration_failures(batch_revisions = true, source_gate_check = true, hold_gate = true);
	test_source_registration_failures(batch_states = true, batch_pair = true);
	test_source_registration_failures(batch_revisions = true, batch_pair = true);
	test_source_registration_failures(batch_revisions = true, batch_pair = true, source_gate_check = true);
	test_source_registration_failures(batch_revisions = true, batch_pair = true, source_gate_check = true, hold_gate = true);
	test_source_batch_revision_storage();
	test_source_batch_storage_growth();
	test_source_batch_storage_admission();
	for 0..2 {
		test_source_batch_storage_admission(receipt_retry = !!it, list = it == 2, source_block_gate_check = true);
		test_source_batch_storage_admission(receipt_retry = !!it, list = it == 2, source_block_gate_check = true, hold_gate = true);
	}
	test_source_batch_storage_admission(replace = true);
	test_source_batch_storage_admission(direct = true, replace = true);
	test_source_batch_storage_admission(replace = true, negative_control = true);
	test_source_batch_storage_admission(direct = true, replace = true, negative_control = true);
	test_source_batch_storage_admission(shutdown = true);
	test_source_batch_storage_admission(direct = true, shutdown = true);
	test_source_batch_storage_admission(shutdown = true, negative_control = true);
	test_source_batch_storage_admission(direct = true, shutdown = true, negative_control = true);
	test_source_batch_storage_admission(retire = true);
	test_source_batch_storage_admission(direct = true, retire = true);
	test_source_batch_storage_admission(retire = true, negative_control = true);
	test_source_batch_storage_admission(direct = true, retire = true, negative_control = true);
	test_source_batch_storage_admission(retry_rejection = true);
	test_source_batch_storage_admission(receipt_retry = true);
	test_source_batch_storage_admission(direct = true, receipt_retry = true);
	test_source_batch_storage_admission(receipt_retry = true, list = true);
	test_source_batch_storage_admission(direct = true, receipt_retry = true, list = true);
	test_source_batch_storage_admission(receipt_retry = true, retry_rejection = true);
	test_source_batch_storage_admission(direct = true, receipt_retry = true, retry_rejection = true);
	test_source_batch_storage_admission(receipt_retry = true, list = true, retry_rejection = true);
	test_source_batch_storage_admission(direct = true, receipt_retry = true, list = true, retry_rejection = true);
	test_source_batch_pool_cleanup();
	test_source_batch_pool_cleanup(direct = true);
	test_source_batch_pool_cleanup(retry = true);
	test_source_batch_pool_cleanup(direct = true, retry = true);
	test_source_batch_pool_cleanup(negative_control = true);
	test_source_batch_pool_cleanup(retry = true, negative_control = true);
	test_source_batch_pool_cleanup(retry = true, list = true);
	test_source_batch_pool_cleanup(direct = true, retry = true, list = true);
	test_source_batch_pool_cleanup(retry = true, negative_control = true, list = true);
	test_source_batch_pool_cleanup(direct = true, retry = true, negative_control = true, list = true);
	test_source_batch_pool_cleanup(validation = true);
	test_source_batch_pool_cleanup(direct = true, validation = true);
	test_source_batch_pool_cleanup(negative_control = true, validation = true);
	test_source_batch_pool_cleanup(direct = true, negative_control = true, validation = true);
	test_source_batch_pool_cleanup(allocate = true);
	test_source_batch_pool_cleanup(direct = true, allocate = true);
	test_source_batch_pool_cleanup(negative_control = true, allocate = true);
	test_source_batch_pool_cleanup(direct = true, negative_control = true, allocate = true);
	test_source_batch_pool_cleanup_reentry();
	test_source_batch_storage_cleanup();
	test_source_batch_storage_cleanup(direct = true);
	test_source_batch_storage_cleanup(negative_control = true);
	test_source_batch_storage_cleanup(direct = true, negative_control = true);
	test_source_batch_storage_cleanup(action = .CHECK_STAGING_SHUTDOWN);
	test_source_batch_storage_cleanup(direct = true, action = .CHECK_STAGING_SHUTDOWN);
	test_source_batch_storage_cleanup(negative_control = true, action = .CHECK_STAGING_SHUTDOWN);
	test_source_batch_storage_cleanup(direct = true, negative_control = true, action = .CHECK_STAGING_SHUTDOWN);
	test_source_batch_storage_cleanup(action = .RETIRE_AND_REUSE_SESSION);
	test_source_batch_storage_cleanup(direct = true, action = .RETIRE_AND_REUSE_SESSION);
	test_source_batch_storage_cleanup(negative_control = true, action = .RETIRE_AND_REUSE_SESSION);
	test_source_batch_storage_cleanup(direct = true, negative_control = true, action = .RETIRE_AND_REUSE_SESSION);
	test_source_registration_failures(pool = true);
	test_source_registration_failures(pool = true, source_gate_check = true);
	test_source_registration_failures(pool = true, source_gate_check = true, hold_gate = true);
	for bool.[false, true] {
		test_source_batch_storage_admission(receipt_retry = true, list = it, source_root_gate_check = true);
		test_source_batch_storage_admission(receipt_retry = true, list = it, source_root_gate_check = true, hold_gate = true);
	}
	test_source_registration_failure_control(pool = true);
	test_source_registration_receipt_retry(pool = true);
	test_source_registration_receipt_retry(direct = true, pool = true);
	test_source_registration_receipt_retry(list = true, pool = true);
	test_source_registration_receipt_retry(direct = true, list = true, pool = true);
	test_source_registration_receipt_retry(reject_receipt = true, pool = true);
	test_source_registration_receipt_retry(direct = true, reject_receipt = true, pool = true);
	test_source_registration_receipt_retry(pool = true, reference_control = true);
	test_source_registration_receipt_retry(direct = true, pool = true, reference_control = true);
	test_source_registration_receipt_retry(list = true, pool = true, reference_control = true);
	test_source_registration_receipt_retry(direct = true, list = true, pool = true, reference_control = true);
	test_source_registration_receipt_retry(reject_receipt = true, pool = true, reference_control = true);
	test_source_registration_receipt_retry(direct = true, reject_receipt = true, pool = true, reference_control = true);
	test_source_registration_receipt_retry(transfer = true);
	test_source_registration_receipt_retry(direct = true, transfer = true);
	test_source_registration_receipt_retry(list = true, transfer = true);
	test_source_registration_receipt_retry(direct = true, list = true, transfer = true);
	test_source_registration_receipt_retry(reject_receipt = true, transfer = true);
	test_source_registration_receipt_retry(direct = true, reject_receipt = true, transfer = true);
	test_source_registration_receipt_retry(transfer = true, reference_control = true);
	test_source_registration_receipt_retry(direct = true, transfer = true, reference_control = true);
	test_source_registration_receipt_retry(list = true, transfer = true, reference_control = true);
	test_source_registration_receipt_retry(direct = true, list = true, transfer = true, reference_control = true);
	test_source_registration_receipt_retry(reject_receipt = true, transfer = true, reference_control = true);
	test_source_registration_receipt_retry(direct = true, reject_receipt = true, transfer = true, reference_control = true);
	test_source_registration_quota();
	test_source_registration_interleavings(pool = true);
	test_source_registration_interleavings(direct = true, pool = true);
	test_source_registration_interleavings(negative_control = true, pool = true);
	test_source_registration_interleavings(direct = true, negative_control = true, pool = true);
	test_source_registration_interleavings(pool = true, pool_retirement = true);
	test_source_registration_interleavings(direct = true, pool = true, pool_retirement = true);
	test_source_registration_interleavings(negative_control = true, pool = true, pool_retirement = true);
	test_source_registration_interleavings(direct = true, negative_control = true, pool = true, pool_retirement = true);
}

test_token_buffer_backing_failures :: () {
	push_allocator(spy_allocate, *allocation_ledger);
	owner := Service.own_parse("value :: (", "missing.jai");
	baseline_bytes := allocation_ledger.live_bytes;
	baseline_count := allocation_ledger.sizes.count;
	assert(owner.parsed.tokens.count && owner.parsed.synthetic_tokens.count && owner.parsed.recovery_records.count && owner.parsed.diagnostics.count);

	producer_diagnostics := owner.parsed.diagnostics;
	Diagnostic :: type_of(producer_diagnostics[0]);
	Related_Info :: type_of(producer_diagnostics[0].related_information[0]);
	related := Related_Info.[.{message = "related evidence"}];
	diagnostics := Diagnostic.[producer_diagnostics[0], producer_diagnostics[0]];
	for * diagnostics {
		it.related_information = related;
	}

	owner.parsed.diagnostics.data = diagnostics.data;
	owner.parsed.diagnostics.count = diagnostics.count;
	for string.["tokens", "synthetic_tokens", "recoveries", "diagnostics", "diagnostics", "diagnostics"] {
		failure_at := allocation_ledger.allocation_attempts + 2 + it_index;
		allocation_ledger.fail_allocation_at = failure_at;
		fault, projection := Service.project_tokens(owner);
		allocation_ledger.fail_allocation_at = 0;
		assert(allocation_ledger.allocation_attempts == failure_at);
		assert(fault.failure == .RESOURCE_LIMIT && fault.record == it && !projection);
		if it_index >= 4 {
			assert(fault.index == it_index - 4);
		}

		assert(allocation_ledger.live_bytes == baseline_bytes && allocation_ledger.sizes.count == baseline_count);
	}

	before_tokens := allocation_ledger.allocation_attempts;
	fault, projection := Service.project_tokens(owner);
	assert(fault.failure == .NONE && projection);
	for projection.diagnostics {
		assert(it.related.count == 1 && it.related[0].message_bytes.(string) == "related evidence");
	}

	token_allocations := allocation_ledger.allocation_attempts - before_tokens;
	Service.release_token_projection(projection);
	for string.["diagnostic_records", "related", "related"] {
		failure_at := allocation_ledger.allocation_attempts + token_allocations + 2 + it_index;
		allocation_ledger.fail_allocation_at = failure_at;
		diagnostic_fault, projected := Service.project_diagnostics(owner);
		allocation_ledger.fail_allocation_at = 0;
		assert(allocation_ledger.allocation_attempts == failure_at);
		assert(diagnostic_fault.failure == .RESOURCE_LIMIT && diagnostic_fault.record == it && !projected);
		if it_index {
			assert(diagnostic_fault.index == it_index - 1);
		}

		assert(allocation_ledger.live_bytes == baseline_bytes && allocation_ledger.sizes.count == baseline_count);
	}

	diagnostic_fault, projected := Service.project_diagnostics(owner);
	assert(diagnostic_fault.failure == .NONE && projected && projected.records.count == diagnostics.count);
	for projected.records {
		assert(it.related.count == 1 && it.related[0].message_utf8 == "related evidence");
	}

	Service.release_diagnostics_projection(projected);
	assert(allocation_ledger.live_bytes == baseline_bytes && allocation_ledger.sizes.count == baseline_count);
	print("X5 diagnostics projection buffer failures/cleanup/retry \e[92mPASS\e[0m\n");

	owner.parsed.diagnostics = producer_diagnostics;
	Service.release_owned_syntax(owner);
	assert_no_owned_allocations();
	print("X5 token projection buffer failures/cleanup/retry \e[92mPASS\e[0m\n");
}

test_node_projection_growth_failures :: () {
	push_allocator(spy_allocate, *allocation_ledger);
	COMPOUND :: "a, b: int;\n";
	COMPOUND_COUNT :: 512;
	source: [COMPOUND.count * COMPOUND_COUNT]u8;
	for 0..COMPOUND_COUNT - 1 {
		memcpy(source.data + it * COMPOUND.count, COMPOUND.data, COMPOUND.count);
	}

	owner := Service.own_parse(string.{data = source.data, count = source.count}, "node_growth.jai");
	baseline_bytes := allocation_ledger.live_bytes;
	baseline_count := allocation_ledger.sizes.count;
	fault, projection := Service.project_nodes(owner);
	assert(fault.failure == .NONE && projection);
	node_count := projection.nodes.count;
	helper_count := projection.helpers.count;
	Service.release_node_projection(projection);
	assert(allocation_ledger.live_bytes == baseline_bytes && allocation_ledger.sizes.count == baseline_count);

	request_sizes := s64.[
		COMPOUND_COUNT * 2 * size_of(*void),
		node_count * size_of(Service.Node_Record),
		helper_count * size_of(Service.Helper_Record),
		COMPOUND_COUNT * size_of(Service.Field_Value)
	];
	pool: Pool;
	for string.["node_projection_walk_children", "node_projection_records", "node_projection_helper_records", "node_projection_nested_values"] {
		payload_size := request_sizes[it_index];
		assert(payload_size >= pool.oversized_size);
		allocation_ledger.fail_allocation_size = ifx it_index == 0
			then payload_size
			else payload_size + HEADER_SIZE + pool.alignment - 1;
		fault, projection = Service.project_nodes(owner);
		allocation_ledger.fail_allocation_size = 0;
		assert(fault.failure == .RESOURCE_LIMIT && fault.record == it && !projection, "%: %", it, fault);
		assert(allocation_ledger.live_bytes == baseline_bytes && allocation_ledger.sizes.count == baseline_count);
	}

	id_table: Table(*void, s64);
	id_bucket_request := 512 * size_of(id_table.Entry);
	for string.["node_projection_node_ids", "node_projection_helper_ids", "node_projection_field_scratch"] {
		request_size := ifx it_index == 2
			then 8 * size_of(Service.Field_Observation)
			else id_bucket_request;
		verify_node_projection_size_fault(owner, request_size, it);
	}

	fault, projection = Service.project_nodes(owner);
	assert(fault.failure == .NONE && projection && projection.root == 0);
	assert(projection.nodes.count == node_count && projection.helpers.count == helper_count);
	Service.release_node_projection(projection);
	assert(allocation_ledger.live_bytes == baseline_bytes && allocation_ledger.sizes.count == baseline_count);
	Service.release_owned_syntax(owner);
	assert_no_owned_allocations();
	print("X5 node projection child and record allocation failure/cleanup/retry \e[92mPASS\e[0m\n");
	print("X5 node projection ID table and field scratch failure/cleanup/retry \e[92mPASS\e[0m\n");
	print("X5 node projection nested value allocation failure/cleanup/retry \e[92mPASS\e[0m\n");

	path_sizes := s64.[size_of(Service.Path_Step), 2 * size_of(Service.Field_Observation), size_of(string)];
	for string.[
		"node_projection_field_path",
		"node_projection_sorted_fields",
		"node_projection_flag_selection"
	] {
		allocation_ledger.fail_allocation_size = path_sizes[it_index] + HEADER_SIZE + pool.alignment - 1;
		path_fault := Service.project_field_paths_for_test();
		allocation_ledger.fail_allocation_size = 0;
		assert(path_fault.failure == .RESOURCE_LIMIT && path_fault.record == it, "%: %", it, path_fault);
		assert_no_owned_allocations();
	}

	allocation_ledger.fail_allocation_size = "second".count + HEADER_SIZE + pool.alignment - 1;
	path_fault := Service.project_field_paths_for_test();
	allocation_ledger.fail_allocation_size = 0;
	assert(path_fault.failure == .NONE);
	assert_no_owned_allocations();
	print("X5 node projection field path allocation failure/cleanup/retry \e[92mPASS\e[0m\n");
	print("X5 node projection sorted field allocation failure/cleanup/retry \e[92mPASS\e[0m\n");
	print("X5 node projection flag selection failure/cleanup/retry \e[92mPASS\e[0m\n");

	owner = Service.own_parse("f :: (using a: A, b: B) {}", "header_targets.jai");
	baseline_bytes = allocation_ledger.live_bytes;
	baseline_count = allocation_ledger.sizes.count;
	allocation_ledger.fail_allocation_size = size_of(s64);
	fault, projection = Service.project_nodes(owner);
	allocation_ledger.fail_allocation_size = 0;
	assert(fault.failure == .NONE && projection);
	assert(projection.root == 0 && projection.nodes[0].kind == "BLOCK" && projection.nodes[1].kind == "DECLARATION");
	argument_id := -1;
	using_target_id := -1;
	for projection.nodes {
		if it.kind == "PROCEDURE_HEADER" {
			assert(it_index > 1 && it.local_node_id == it_index.(u64));
			for it.fields {
				if it.path.count == 1 && it.path[0].name == "arguments" {
					assert(it.value.kind == .LIST && it.value.elements.count == 2);
					argument_id = it.value.elements[0].node.id;
				}
			}
		} else if it.kind == "USING" {
			for it.fields {
				if it.path.count == 1 && it.path[0].name == "expression" {
					assert(it.value.kind == .NODE && it.value.node.relationship == .ALIAS);
					using_target_id = it.value.node.id;
				}
			}
		}
	}

	assert(argument_id >= 0 && using_target_id == argument_id);
	Service.release_node_projection(projection);
	assert(allocation_ledger.live_bytes == baseline_bytes && allocation_ledger.sizes.count == baseline_count);
	Service.release_owned_syntax(owner);
	assert_no_owned_allocations();
	print("X5 node projection header targets without scratch allocation \e[92mPASS\e[0m\n");
}

verify_node_projection_size_fault :: (owner: *Service.Owned_Syntax, request_size: s64, record: string) {
	baseline_bytes := allocation_ledger.live_bytes;
	baseline_count := allocation_ledger.sizes.count;
	for 0..15 {
		allocation_ledger.fail_allocation_size = request_size;
		allocation_ledger.skip_allocation_size_matches = it;
		fault, projection := Service.project_nodes(owner);
		allocation_ledger.fail_allocation_size = 0;
		allocation_ledger.skip_allocation_size_matches = 0;
		assert(fault.failure == .RESOURCE_LIMIT && !projection, "Expected %, got %", record, fault);
		assert(allocation_ledger.live_bytes == baseline_bytes && allocation_ledger.sizes.count == baseline_count);
		if fault.record == record {
			return;
		}
	}


	assert(false, "Did not reject %", record);
}

test_node_projection_alias_growth_failures :: () {
	push_allocator(spy_allocate, *allocation_ledger);
	DECLARATION_COUNT :: 200;
	declarations := string.["f :: (using a: A) {}\n", "M :: #import \"Module\"(ENABLED = true);\n"];
	fault_records := string.["node_projection_parameter_using_targets", "node_projection_import_calls"];
	alias_fields := string.["expression", "procedure_expression"];
	alias_nodes := string.["USING", "PROCEDURE_CALL"];
	alias_table: Table(*void, *void);
	request_size := 512 * size_of(alias_table.Entry);
	for declaration, fixture_index: declarations {
		source: [DECLARATION_COUNT * 64]u8;
		assert(declaration.count <= 64);
		for 0..DECLARATION_COUNT - 1 {
			memcpy(source.data + it * declaration.count, declaration.data, declaration.count);
		}

		owner := Service.own_parse(string.{data = source.data, count = DECLARATION_COUNT * declaration.count}, "projection_aliases.jai");
		defer Service.release_owned_syntax(owner);

		baseline_bytes := allocation_ledger.live_bytes;
		baseline_count := allocation_ledger.sizes.count;
		verify_node_projection_size_fault(owner, request_size, fault_records[fixture_index]);
		fault, projection := Service.project_nodes(owner);
		assert(fault.failure == .NONE && projection);
		alias_count := 0;
		for node: projection.nodes {
			if node.kind == alias_nodes[fixture_index] {
				for field: node.fields {
					if field.path.count == 1 && field.path[0].name == alias_fields[fixture_index] {
						assert(field.value.kind == .NODE && field.value.node.relationship == .ALIAS && field.value.node.id >= 0);
						alias_count += 1;
					}
				}
			}
		}

		assert(alias_count == DECLARATION_COUNT);
		Service.release_node_projection(projection);
		assert(allocation_ledger.live_bytes == baseline_bytes && allocation_ledger.sizes.count == baseline_count);
	}

	assert_no_owned_allocations();
	print("X5 node projection alias table growth failure/cleanup/retry \e[92mPASS\e[0m\n");
}

test_snapshot_backing_failures :: () {
	INDEX_SETUP_ALLOCATIONS :: 2;
	push_allocator(spy_allocate, *allocation_ledger);
	owner := Service.own_parse("answer :: 42;", "snapshot.jai");
	baseline_bytes := allocation_ledger.live_bytes;
	baseline_count := allocation_ledger.sizes.count;
	before_tokens := allocation_ledger.allocation_attempts;
	token_fault, tokens := Service.project_tokens(owner);
	assert(token_fault.failure == .NONE && tokens);
	node_ordinal := allocation_ledger.allocation_attempts - before_tokens + 1;
	Service.release_token_projection(tokens);

	failure_at := allocation_ledger.allocation_attempts + node_ordinal;
	allocation_ledger.fail_allocation_at = failure_at;
	diagnostic_fault, diagnostics := Service.project_diagnostics(owner);
	allocation_ledger.fail_allocation_at = 0;
	assert(allocation_ledger.allocation_attempts == failure_at);
	assert(diagnostic_fault.failure == .RESOURCE_LIMIT && diagnostic_fault.record == "diagnostics_projection" && !diagnostics);
	assert(allocation_ledger.live_bytes == baseline_bytes && allocation_ledger.sizes.count == baseline_count);

	diagnostic_fault, diagnostics = Service.project_diagnostics(owner);
	assert(diagnostic_fault.failure == .NONE && diagnostics && diagnostics.owner == owner);
	Service.release_diagnostics_projection(diagnostics);
	assert(allocation_ledger.live_bytes == baseline_bytes && allocation_ledger.sizes.count == baseline_count);
	print("X5 diagnostics projection backing failure/cleanup/retry \e[92mPASS\e[0m\n");

	failure_at = allocation_ledger.allocation_attempts + 2;
	allocation_ledger.fail_allocation_at = failure_at;
	node_fault, nodes := Service.project_nodes(owner);
	allocation_ledger.fail_allocation_at = 0;
	assert(allocation_ledger.allocation_attempts == failure_at);
	assert(node_fault.failure == .RESOURCE_LIMIT && node_fault.record == "node_projection_walk_stack" && !nodes);
	assert(allocation_ledger.live_bytes == baseline_bytes && allocation_ledger.sizes.count == baseline_count);

	node_fault, nodes = Service.project_nodes(owner);
	assert(node_fault.failure == .NONE && nodes && nodes.root == 0 && nodes.nodes.count > 1);
	Service.release_node_projection(nodes);
	assert(allocation_ledger.live_bytes == baseline_bytes && allocation_ledger.sizes.count == baseline_count);
	print("X5 node projection traversal scratch failure/cleanup/retry \e[92mPASS\e[0m\n");

	before_attempts := allocation_ledger.allocation_attempts;
	fault, snapshot := Service.project_snapshot(owner);
	assert(fault.failure == .NONE && snapshot);
	envelope_ordinal := allocation_ledger.allocation_attempts - before_attempts;
	assert(node_ordinal > 1 && envelope_ordinal > node_ordinal);
	Service.release_snapshot(snapshot);
	assert(allocation_ledger.live_bytes == baseline_bytes && allocation_ledger.sizes.count == baseline_count);

	ordinals := s64.[1, node_ordinal, envelope_ordinal];
	for string.["token_projection", "node_projection", "snapshot"] {
		failure_at = allocation_ledger.allocation_attempts + ordinals[it_index];
		allocation_ledger.fail_allocation_at = failure_at;
		fault, snapshot = Service.project_snapshot(owner);
		allocation_ledger.fail_allocation_at = 0;
		assert(allocation_ledger.allocation_attempts == failure_at);
		assert(fault.failure == .RESOURCE_LIMIT && fault.record == it && !snapshot);
		assert(allocation_ledger.live_bytes == baseline_bytes && allocation_ledger.sizes.count == baseline_count);
	}

	fault, snapshot = Service.project_snapshot(owner);
	assert(fault.failure == .NONE && snapshot && snapshot.owner == owner);
	snapshot_bytes := allocation_ledger.live_bytes;
	snapshot_count := allocation_ledger.sizes.count;
	failure_at = allocation_ledger.allocation_attempts + 1;
	allocation_ledger.fail_allocation_at = failure_at;
	index_fault, index := Service.project_declaration_index(snapshot);
	allocation_ledger.fail_allocation_at = 0;
	assert(allocation_ledger.allocation_attempts == failure_at);
	assert(index_fault.failure == .RESOURCE_LIMIT && index_fault.record == "declaration_index" && !index);
	assert(allocation_ledger.live_bytes == snapshot_bytes && allocation_ledger.sizes.count == snapshot_count);

	failure_at = allocation_ledger.allocation_attempts + 2;
	allocation_ledger.fail_allocation_at = failure_at;
	index_fault, index = Service.project_declaration_index(snapshot);
	allocation_ledger.fail_allocation_at = 0;
	assert(allocation_ledger.allocation_attempts == failure_at);
	assert(index_fault.failure == .RESOURCE_LIMIT && index_fault.record == "declaration_index_scratch" && !index);
	assert(allocation_ledger.live_bytes == snapshot_bytes && allocation_ledger.sizes.count == snapshot_count);

	index_fault, index = Service.project_declaration_index(snapshot);
	assert(index_fault.failure == .NONE && index && index.snapshot == snapshot && index.entries.count);
	Service.release_declaration_index(index);
	assert(allocation_ledger.live_bytes == snapshot_bytes && allocation_ledger.sizes.count == snapshot_count);
	print("X5 declaration index record and scratch block failures/cleanup/retry \e[92mPASS\e[0m\n");

	for snapshot.nodes {
		if it.kind == "DECLARATION" {
			for * it.fields {
				if it.path[0].name == "entry" {
					it.value.bytes = xx "unmapped";
				}
			}
		}
	}

	failure_at = allocation_ledger.allocation_attempts + INDEX_SETUP_ALLOCATIONS + 1;
	allocation_ledger.fail_allocation_at = failure_at;
	index_fault, index = Service.project_declaration_index(snapshot);
	allocation_ledger.fail_allocation_at = 0;
	assert(allocation_ledger.allocation_attempts == failure_at);
	assert(index_fault.failure == .RESOURCE_LIMIT && index_fault.record == "declaration_index_coverage_path" && !index);
	assert(allocation_ledger.live_bytes == snapshot_bytes && allocation_ledger.sizes.count == snapshot_count);

	index_fault, index = Service.project_declaration_index(snapshot);
	assert(index_fault.failure == .NONE && index && index.coverage.reasons.count == 1);
	path := index.coverage.reasons[0].field_path;
	assert(path.count == 2 && path[0].name == "entry" && path[1].name == "name");
	Service.release_declaration_index(index);
	assert(allocation_ledger.live_bytes == snapshot_bytes && allocation_ledger.sizes.count == snapshot_count);
	print("X5 declaration index coverage path failure/cleanup/retry \e[92mPASS\e[0m\n");

	Service.release_snapshot(snapshot);
	Service.release_owned_syntax(owner);
	assert_no_owned_allocations();

	owner = Service.own_parse("#scope_export\nanswer :: 42;", "visibility.jai");
	fault, snapshot = Service.project_snapshot(owner);
	assert(fault.failure == .NONE && snapshot);
	snapshot_bytes = allocation_ledger.live_bytes;
	snapshot_count = allocation_ledger.sizes.count;
	failure_at = allocation_ledger.allocation_attempts + INDEX_SETUP_ALLOCATIONS + 1;
	allocation_ledger.fail_allocation_at = failure_at;
	index_fault, index = Service.project_declaration_index(snapshot);
	allocation_ledger.fail_allocation_at = 0;
	assert(allocation_ledger.allocation_attempts == failure_at);
	assert(index_fault.failure == .RESOURCE_LIMIT && index_fault.record == "declaration_index_visibility" && !index);
	assert(allocation_ledger.live_bytes == snapshot_bytes && allocation_ledger.sizes.count == snapshot_count);

	index_fault, index = Service.project_declaration_index(snapshot);
	assert(index_fault.failure == .NONE && index && index.entries.count == 1);
	visibility := index.entries[0].visibility_syntax;
	assert(visibility.scope_directive == .SCOPE_EXPORT && visibility.observations.count == 1);
	assert(visibility.observations[0].kind == .SOURCE && visibility.observations[0].span.start == 0);
	Service.release_declaration_index(index);
	assert(allocation_ledger.live_bytes == snapshot_bytes && allocation_ledger.sizes.count == snapshot_count);
	Service.release_snapshot(snapshot);
	Service.release_owned_syntax(owner);
	assert_no_owned_allocations();
	print("X5 declaration index visibility allocation failure/cleanup/retry \e[92mPASS\e[0m\n");

	owner = Service.own_parse("#program_export \"name\" f :: () {}", "program_export.jai");
	fault, snapshot = Service.project_snapshot(owner);
	assert(fault.failure == .NONE && snapshot);
	snapshot_bytes = allocation_ledger.live_bytes;
	snapshot_count = allocation_ledger.sizes.count;
	failure_at = allocation_ledger.allocation_attempts + INDEX_SETUP_ALLOCATIONS + 1;
	allocation_ledger.fail_allocation_at = failure_at;
	index_fault, index = Service.project_declaration_index(snapshot);
	allocation_ledger.fail_allocation_at = 0;
	assert(allocation_ledger.allocation_attempts == failure_at);
	assert(index_fault.failure == .RESOURCE_LIMIT && index_fault.record == "declaration_index_program_export" && !index);
	assert(allocation_ledger.live_bytes == snapshot_bytes && allocation_ledger.sizes.count == snapshot_count);

	index_fault, index = Service.project_declaration_index(snapshot);
	assert(index_fault.failure == .NONE && index && index.entries.count == 1);
	export := index.entries[0].program_export_syntax;
	assert(export && export.name_argument && export.name_argument.value_bytes.(string) == "name");
	Service.release_declaration_index(index);
	assert(allocation_ledger.live_bytes == snapshot_bytes && allocation_ledger.sizes.count == snapshot_count);
	print("X5 declaration index program export allocation failure/cleanup/retry \e[92mPASS\e[0m\n");

	failure_at = allocation_ledger.allocation_attempts + INDEX_SETUP_ALLOCATIONS + 2;
	allocation_ledger.fail_allocation_at = failure_at;
	index_fault, index = Service.project_declaration_index_small_pool_for_test(snapshot);
	allocation_ledger.fail_allocation_at = 0;
	assert(allocation_ledger.allocation_attempts == failure_at);
	assert(index_fault.failure == .RESOURCE_LIMIT && index_fault.record == "declaration_index_program_export_name" && !index);
	assert(allocation_ledger.live_bytes == snapshot_bytes && allocation_ledger.sizes.count == snapshot_count);

	index_fault, index = Service.project_declaration_index_small_pool_for_test(snapshot);
	assert(index_fault.failure == .NONE && index && index.entries.count == 1);
	export = index.entries[0].program_export_syntax;
	assert(export && export.marker_origin.kind == .SOURCE && export.name_argument && export.name_argument.origin.kind == .SOURCE);
	assert(export.name_argument.value_bytes.(string) == "name");
	Service.release_declaration_index(index);
	assert(allocation_ledger.live_bytes == snapshot_bytes && allocation_ledger.sizes.count == snapshot_count);
	Service.release_snapshot(snapshot);
	Service.release_owned_syntax(owner);
	assert_no_owned_allocations();
	print("X5 declaration index program export name failure/cleanup/retry \e[92mPASS\e[0m\n");

	DECLARATION :: "entry :: 1;\n";
	ENTRY_COUNT :: 256;
	entry_source: [DECLARATION.count * ENTRY_COUNT]u8;
	for 0..ENTRY_COUNT - 1 {
		memcpy(entry_source.data + it * DECLARATION.count, DECLARATION.data, DECLARATION.count);
	}

	owner = Service.own_parse(string.{data = entry_source.data, count = entry_source.count}, "entries.jai");
	fault, snapshot = Service.project_snapshot(owner);
	assert(fault.failure == .NONE && snapshot);
	snapshot_bytes = allocation_ledger.live_bytes;
	snapshot_count = allocation_ledger.sizes.count;
	failure_at = allocation_ledger.allocation_attempts + INDEX_SETUP_ALLOCATIONS + 2;
	allocation_ledger.fail_allocation_at = failure_at;
	index_fault, index = Service.project_declaration_index(snapshot);
	allocation_ledger.fail_allocation_at = 0;
	assert(allocation_ledger.allocation_attempts == failure_at);
	assert(index_fault.failure == .RESOURCE_LIMIT && index_fault.record == "declaration_index_entries" && !index);
	assert(allocation_ledger.live_bytes == snapshot_bytes && allocation_ledger.sizes.count == snapshot_count);

	index_fault, index = Service.project_declaration_index(snapshot);
	assert(index_fault.failure == .NONE && index && index.entries.count == ENTRY_COUNT);
	for index.entries {
		assert(it.local_entry_id == it_index.(u64) && it.name.kind == .SPELLED && it.name.spelled.spelling_bytes.(string) == "entry");
	}

	Service.release_declaration_index(index);
	assert(allocation_ledger.live_bytes == snapshot_bytes && allocation_ledger.sizes.count == snapshot_count);
	print("X5 declaration index entry growth failure/cleanup/retry \e[92mPASS\e[0m\n");

	for snapshot.nodes {
		if it.kind == "DECLARATION" {
			for * it.fields {
				if it.path[0].name == "entry" {
					it.value.bytes = xx "unmapped";
				}
			}
		}
	}

	found_reason_failure := false;
	for INDEX_SETUP_ALLOCATIONS + 2..INDEX_SETUP_ALLOCATIONS + 20 {
		failure_at = allocation_ledger.allocation_attempts + it;
		allocation_ledger.fail_allocation_at = failure_at;
		index_fault, index = Service.project_declaration_index(snapshot);
		allocation_ledger.fail_allocation_at = 0;
		assert(allocation_ledger.allocation_attempts == failure_at);
		assert(index_fault.failure == .RESOURCE_LIMIT && !index);
		assert(allocation_ledger.live_bytes == snapshot_bytes && allocation_ledger.sizes.count == snapshot_count);
		if index_fault.record == "declaration_index_reasons" {
			found_reason_failure = true;
			break;
		}
	}

	assert(found_reason_failure);
	index_fault, index = Service.project_declaration_index(snapshot);
	assert(index_fault.failure == .NONE && index && index.coverage.reasons.count == ENTRY_COUNT);
	for index.coverage.reasons {
		assert(it.field_path.count == 2 && it.field_path[0].name == "entry" && it.field_path[1].name == "name");
	}

	Service.release_declaration_index(index);
	assert(allocation_ledger.live_bytes == snapshot_bytes && allocation_ledger.sizes.count == snapshot_count);
	Service.release_snapshot(snapshot);
	Service.release_owned_syntax(owner);
	assert_no_owned_allocations();
	print("X5 declaration index reason growth failure/cleanup/retry \e[92mPASS\e[0m\n");

	COMPOUND :: "a, b: int;\n";
	REGION_COUNT :: 256;
	region_source: [COMPOUND.count * REGION_COUNT]u8;
	for 0..REGION_COUNT - 1 {
		memcpy(region_source.data + it * COMPOUND.count, COMPOUND.data, COMPOUND.count);
	}

	owner = Service.own_parse(string.{data = region_source.data, count = region_source.count}, "regions.jai");
	fault, snapshot = Service.project_snapshot(owner);
	assert(fault.failure == .NONE && snapshot);
	snapshot_bytes = allocation_ledger.live_bytes;
	snapshot_count = allocation_ledger.sizes.count;
	region_growth_failures := 0;
	for INDEX_SETUP_ALLOCATIONS + 1..INDEX_SETUP_ALLOCATIONS + 32 {
		failure_at = allocation_ledger.allocation_attempts + it;
		allocation_ledger.fail_allocation_at = failure_at;
		index_fault, index = Service.project_declaration_index(snapshot);
		allocation_ledger.fail_allocation_at = 0;
		assert(allocation_ledger.allocation_attempts == failure_at);
		assert(index_fault.failure == .RESOURCE_LIMIT && !index);
		assert(allocation_ledger.live_bytes == snapshot_bytes && allocation_ledger.sizes.count == snapshot_count);
		if index_fault.record == "declaration_index_regions" {
			region_growth_failures += 1;
			if region_growth_failures == 2 {
				break;
			}
		}
	}

	assert(region_growth_failures == 2);

	index_fault, index = Service.project_declaration_index(snapshot);
	assert(index_fault.failure == .NONE && index && index.shared_regions.count == REGION_COUNT && index.entries.count == 2 * REGION_COUNT);
	for index.shared_regions {
		assert(it.local_region_id == it_index.(u64) && it.binding_entries.count == 2);
		assert(it.binding_entries[0] == (2 * it_index).(u64) && it.binding_entries[1] == (2 * it_index + 1).(u64));
	}

	Service.release_declaration_index(index);
	assert(allocation_ledger.live_bytes == snapshot_bytes && allocation_ledger.sizes.count == snapshot_count);
	Service.release_snapshot(snapshot);
	Service.release_owned_syntax(owner);
	assert_no_owned_allocations();
	print("X5 declaration index region growth failure/cleanup/retry \e[92mPASS\e[0m\n");

	BINDING_COUNT :: 1024;
	BINDING_PREFIX :: "a, ";
	BINDING_END :: "b: int;";
	binding_source: [BINDING_PREFIX.count * (BINDING_COUNT - 1) + BINDING_END.count]u8;
	for 0..BINDING_COUNT - 2 {
		memcpy(binding_source.data + it * BINDING_PREFIX.count, BINDING_PREFIX.data, BINDING_PREFIX.count);
	}

	memcpy(binding_source.data + binding_source.count - BINDING_END.count, BINDING_END.data, BINDING_END.count);
	owner = Service.own_parse(string.{data = binding_source.data, count = binding_source.count}, "bindings.jai");
	fault, snapshot = Service.project_snapshot(owner);
	assert(fault.failure == .NONE && snapshot);
	snapshot_bytes = allocation_ledger.live_bytes;
	snapshot_count = allocation_ledger.sizes.count;
	found_binding_failure := false;
	for INDEX_SETUP_ALLOCATIONS + 2..INDEX_SETUP_ALLOCATIONS + 20 {
		failure_at = allocation_ledger.allocation_attempts + it;
		allocation_ledger.fail_allocation_at = failure_at;
		index_fault, index = Service.project_declaration_index(snapshot);
		allocation_ledger.fail_allocation_at = 0;
		assert(allocation_ledger.allocation_attempts == failure_at);
		assert(index_fault.failure == .RESOURCE_LIMIT && !index);
		assert(allocation_ledger.live_bytes == snapshot_bytes && allocation_ledger.sizes.count == snapshot_count);
		if index_fault.record == "declaration_index_bindings" {
			found_binding_failure = true;
			break;
		}
	}

	assert(found_binding_failure);
	index_fault, index = Service.project_declaration_index(snapshot);
	assert(index_fault.failure == .NONE && index && index.shared_regions.count == 1 && index.entries.count == BINDING_COUNT);
	bindings := index.shared_regions[0].binding_entries;
	assert(bindings.count == BINDING_COUNT);
	for bindings {
		assert(it == it_index.(u64) && index.entries[it].local_entry_id == it);
	}

	Service.release_declaration_index(index);
	assert(allocation_ledger.live_bytes == snapshot_bytes && allocation_ledger.sizes.count == snapshot_count);
	Service.release_snapshot(snapshot);
	Service.release_owned_syntax(owner);
	assert_no_owned_allocations();
	print("X5 declaration index binding growth failure/cleanup/retry \e[92mPASS\e[0m\n");
	print("X5 snapshot backing failures/cleanup/retry \e[92mPASS\e[0m\n");
}

Materialisation_Probe :: struct {
	pool: *Pool;
	attempts: s64;
	reject_size: s64;
	reject_old_size: s64 = -1;
	skip_matches: s64;
	rejected: bool;
}

probe_materialisation_storage :: (mode: Allocator_Mode, size: s64, old_size: s64, memory: *void, data: *void) -> *void {
	probe := data.(*Materialisation_Probe);
	if mode == .ALLOCATE || mode == .RESIZE {
		probe.attempts += 1;
		if size == probe.reject_size && (probe.reject_old_size < 0 || old_size == probe.reject_old_size) {
			if !probe.skip_matches {
				probe.rejected = true;
				return null;
			}


			probe.skip_matches -= 1;
		}
	}


	return pool_allocator_proc(mode, size, old_size, memory, probe.pool);
}

test_parser_interned_identifier_backing_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true, INTERN_IDENTIFIERS = true);
	push_allocator(spy_allocate, *allocation_ledger);
	SOURCE :: #string END
aa :: canon\_name; ab :: canon_name; ac :: 0; ad :: 0; ae :: 0; af :: 0;
ag :: 0; ah :: 0; ai :: 0; aj :: 0; ak :: 0; al :: 0; am :: 0; an :: 0;
ao :: 0; ap :: 0; aq :: 0; ar :: 0; as :: 0; at :: 0; au :: 0; av :: 0;
aw :: 0; ax :: 0;
END
	identifier_storage: Parser.Identifier_Storage;
	Names :: type_of(identifier_storage.names);
	TABLE_SIZE :: Names.SIZE_MIN * size_of(Names.Entry);
	COPY_SIZE :: "canon_name".count;
	for reject_size: s64.[TABLE_SIZE, COPY_SIZE, TABLE_SIZE * 2, 0] {
		{
			pool: Pool;
			set_allocators(*pool, context.allocator);
			defer release(*pool);

			node_pool: Pool;
			set_allocators(*node_pool, context.allocator);
			defer release(*node_pool);

			probe := Materialisation_Probe.{pool = *pool, reject_size = reject_size};
			push_allocator(pool_allocator_proc, *pool);
			ok, parsed := Parser.parse_file_with_prepared_node_pool(
				SOURCE,
				"interned_identifier_backing.jai",
				*node_pool,
				.{proc = probe_materialisation_storage, data = *probe}
			);
			defer Parser.release_parser_names(*parsed);
			defer Parser.release_parser_tree(*parsed);

			assert(ok == !reject_size && probe.rejected == !!reject_size, "interning request %", reject_size);
			names := *parsed.identifier_storage.names;
			assert(!parsed.diagnostics.count);
			if ok {
				assert(parsed.root && parsed.status == .COMPLETE && Parser.reconstruct_source(*parsed) == SOURCE);
				assert(names.allocated == Names.SIZE_MIN * 2 && names.count == 25);
				canonical: string;
				matches: s64;
				for parsed.tokens {
					if it.type == .IDENT && it.ident_value.name == "canon_name" {
						if matches {
							assert(canonical.data == it.ident_value.name.data);
						} else {
							assert(it.original_text == "canon\\_name" && it.ident_value.name.data != it.original_text.data);
							canonical = it.ident_value.name;
						}
						matches += 1;
					}
				}
				assert(matches == 2);
			} else {
				assert(!parsed.root);
				if reject_size == TABLE_SIZE {
					assert(!names.allocated && !names.count);
				} else {
					assert(names.allocated == Names.SIZE_MIN);
					assert(names.count == (ifx reject_size == COPY_SIZE then 1 else 22));
				}
			}
		}

		assert_no_owned_allocations();
	}

	print("X5 parser interned identifier copy and table backing failure/cleanup/retry \e[92mPASS\e[0m\n");
}

test_parser_materialisation_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	push_allocator(spy_allocate, *allocation_ledger);
	DECLARATION :: "answer :: 42;\n";
	DECLARATION_COUNT :: 128;
	storage: [DECLARATION.count * DECLARATION_COUNT]u8;
	for 0..DECLARATION_COUNT - 1 {
		memcpy(storage.data + it * DECLARATION.count, DECLARATION.data, DECLARATION.count);
	}

	source := string.{data = storage.data, count = storage.count};
	allocation_ledger.fail_allocation_size = 256 * size_of(Parser.Parser_Token) + size_of(Service.Syntax_Backing);
	owner := Service.try_own_parse(source, "token_growth.jai");
	allocation_ledger.fail_allocation_size = 0;
	assert(!owner);
	assert_no_owned_allocations();
	owner = Service.try_own_parse(source, "token_growth.jai");
	assert(owner && owner.parsed.tokens.count > 256 && owner.parsed.root);
	assert(owner.parsed.root.(*Parser.Parser_Block).statements.count == DECLARATION_COUNT);
	Service.release_owned_syntax(owner);
	assert_no_owned_allocations();
	print("X5 parser retained-token growth failure/cleanup/retry \e[92mPASS\e[0m\n");

	BAD_SOURCE :: "value :: \"\\d?\";";
	scratch_requests := s64.[
		4 * size_of(Parser.Lexer_Error),
		"A decimal digit is required here.\n".count,
		4 * size_of(string),
		"\\d must be followed by exactly three decimal digits.\n".count
	];
	requests := s64.[
		scratch_requests[0],
		scratch_requests[1],
		scratch_requests[2],
		scratch_requests[3],
		size_of(Parser.Parse_Diagnostic),
		size_of(Parser.Parse_Diagnostic_Info),
		0
	];
	for requests {
		pool: Pool;
		set_allocators(*pool, context.allocator);
		defer release(*pool);

		node_pool: Pool;
		set_allocators(*node_pool, context.allocator);
		defer release(*node_pool);

		probe := Materialisation_Probe.{pool = *pool, reject_size = it};

		push_allocator(pool_allocator_proc, *pool);
		ok, parsed := Parser.parse_file_with_prepared_node_pool(
			BAD_SOURCE,
			"lexer_diagnostics.jai",
			*node_pool,
			.{proc = probe_materialisation_storage, data = *probe},
			resolve_identifiers = false
		);
		defer Parser.release_parser_names(*parsed);
		defer Parser.release_parser_tree(*parsed);

		if it_index < scratch_requests.count {
			assert(probe.attempts == it_index + 3, "scratch case %: % attempts", it_index, probe.attempts);
			assert(parsed.tokens.count > 0 && parsed.tokens.count < 5);
		} else {
			assert(probe.attempts > scratch_requests.count + 1 && parsed.tokens.count > 4);
		}
		if it {
			assert(!ok && probe.rejected && !parsed.root);
		} else {
			assert(ok && !probe.rejected && parsed.root && parsed.diagnostics.count == 1);
			assert(parsed.diagnostics[0].kind == .LEXER_ERROR && parsed.diagnostics[0].related_information.count == 1);
			assert(parsed.diagnostics[0].message == "A decimal digit is required here.\n");
			assert(parsed.diagnostics[0].related_information[0].message == "\\d must be followed by exactly three decimal digits.\n");
		}
	}

	assert_no_owned_allocations();
	print("X5 parser lexer diagnostic scratch failure/cleanup/retry \e[92mPASS\e[0m\n");
	print("X5 parser retained lexer diagnostic failure/cleanup/retry \e[92mPASS\e[0m\n");
}

test_parser_formatted_lexer_diagnostic_failure :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	push_allocator(spy_allocate, *allocation_ledger);
	SOURCE :: "value :: 0h1;";
	MESSAGE :: "Numbers designated by 0h must be 4, 8 or 16 digits; this one is 1d digits.\n";
	for reject: bool.[true, false] {
		{
			storage: Pool;
			set_allocators(*storage, context.allocator);
			defer release(*storage);

			node_pool: Pool;
			set_allocators(*node_pool, context.allocator);
			defer release(*node_pool);

			probe := Materialisation_Probe.{pool = *storage, reject_size = ifx reject then MESSAGE.count else 0};
			ok, parsed := Parser.parse_file_with_prepared_node_pool(
				SOURCE,
				"formatted_lexer_diagnostic.jai",
				*node_pool,
				.{proc = probe_materialisation_storage, data = *probe}
			);
			defer Parser.release_parser_names(*parsed);
			defer Parser.release_parser_tree(*parsed);

			assert(ok == !reject && probe.rejected == reject);
			if ok {
				reconstructed := Parser.reconstruct_source(*parsed);
				defer free(reconstructed.data);

				assert(parsed.root && parsed.diagnostics.count == 1 && reconstructed == SOURCE);
				assert(
					parsed.diagnostics[0].kind == .LEXER_ERROR && parsed.diagnostics[0].message == MESSAGE,
					"Unexpected formatted lexer diagnostic: %",
					parsed.diagnostics[0].message
				);
			} else {
				assert(!parsed.root);
			}
		}

		assert_no_owned_allocations();
	}

	print("X5 formatted lexer diagnostic failure/cleanup/retry \e[92mPASS\e[0m\n");
}

test_parser_lexer_payload_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	push_allocator(spy_allocate, *allocation_ledger);
	QUOTED :: "value :: \"abc\\u00E9xyz\";";
	DECODED :: "abc\xC3\xA9xyz";
	HERE :: "value :: #string END\nbody\r\nEND;";
	HERE_CR :: "value :: #string,cr END\nbody\nEND;";
	Fixture :: struct {
		source: string;
		expected: string;
		request: s64;
		token_type: Parser.Token_Type;
	}
	fixtures: [12]Fixture = .[
		.{QUOTED, DECODED, 4, .STRING},
		.{QUOTED, DECODED, 8, .STRING},
		.{QUOTED, DECODED, 16, .STRING},
		.{HERE, "body\n", "body\r\n".count + 1, .STRING},
		.{HERE_CR, "body\r\n", "body\r\n".count + 1, .STRING},
		.{"long_identifier :: 42;", "long_identifier", "long_identifier".count, .IDENT},
		.{"value :: true;", "true", "true".count, .KEYWORD_TRUE},
		.{"value :: 42; @plain_note", "plain_note", "plain_note".count, .NOTE},
		.{"value :: 42; @\"quoted_note\"", "quoted_note", "quoted_note".count, .NOTE},
		.{HERE, "string", "string".count, .IDENT},
		.{HERE_CR, "cr", "cr".count, .IDENT},
		.{HERE, "END", "END".count, .IDENT},
	];
	for fixture: fixtures {
		for reject: bool.[true, false] {
			pool: Pool;
			set_allocators(*pool, context.allocator);
			defer release(*pool);

			node_pool: Pool;
			set_allocators(*node_pool, context.allocator);
			defer release(*node_pool);

			probe := Materialisation_Probe.{pool = *pool, reject_size = ifx reject then fixture.request else 0};
			push_allocator(pool_allocator_proc, *pool);
			ok, parsed := Parser.parse_file_with_prepared_node_pool(
				fixture.source,
				"lexer_strings.jai",
				*node_pool,
				.{proc = probe_materialisation_storage, data = *probe},
				resolve_identifiers = false
			);
			defer Parser.release_parser_names(*parsed);
			defer Parser.release_parser_tree(*parsed);

			assert(probe.rejected == reject && ok != reject, "payload case %: request %, attempts %", fixture.source, fixture.request, probe.attempts);
			if reject {
				assert(!parsed.root && !parsed.diagnostics.count);
			} else {
				assert(parsed.root && parsed.status == .COMPLETE && !parsed.diagnostics.count, "payload retry: %", fixture.source);
				assert(Parser.reconstruct_source(*parsed) == fixture.source);
			}

			found := false;
			for parsed.tokens {
				if it.type != fixture.token_type {
					continue;
				}


				if it.type == .STRING {
					assert(it.string_value == fixture.expected);
					assert(it.string_value.data[it.string_value.count] == 0);
					found = true;
				} else if it.ident_value.name == fixture.expected {
					found = true;
				}
			}
			assert(found != reject);
		}

		assert_no_owned_allocations();
	}

	print("X5 parser quoted-string and here-string backing failure/cleanup/retry \e[92mPASS\e[0m\n");
	print("X5 parser lexer name backing failure/cleanup/retry \e[92mPASS\e[0m\n");
}

test_parser_recovery_backing_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	push_allocator(spy_allocate, *allocation_ledger);
	SOURCE :: "before :: 1; main :: () { a := 1 b := 2 c := 3 d := 4 e := 5 f := 6; } after :: 2;";
	item_sizes := s64.[size_of(Parser.Parse_Diagnostic), size_of(Parser.Recovery_Record), size_of(Parser.Synthetic_Token)];
	for capacity: s64.[4, 8, 0] {
		for item_size: item_sizes {
			pool: Pool;
			set_allocators(*pool, context.allocator);
			defer release(*pool);

			node_pool: Pool;
			set_allocators(*node_pool, context.allocator);
			defer release(*node_pool);

			probe := Materialisation_Probe.{pool = *pool, reject_size = capacity * item_size};
			push_allocator(pool_allocator_proc, *pool);
			ok, parsed := Parser.parse_file_with_prepared_node_pool(
				SOURCE,
				"parser_recovery.jai",
				*node_pool,
				.{proc = probe_materialisation_storage, data = *probe},
				resolve_identifiers = false
			);
			defer Parser.release_parser_names(*parsed);
			defer Parser.release_parser_tree(*parsed);

			assert(parsed.root && Parser.reconstruct_source(*parsed) == SOURCE, "recovery request %", probe.reject_size);
			statements := parsed.root.(*Parser.Parser_Block).statements;
			assert(statements.count >= 1 && statements[0].kind == .DECLARATION);
			expected_count := 5;
			if capacity {
				assert(!ok && probe.rejected && statements.count < 3, "recovery request %", probe.reject_size);
				expected_count = ifx capacity == 8 then 4 else 0;
			} else {
				assert(ok && !probe.rejected && parsed.status == .RECOVERED && statements.count == 3);
			}

			assert(parsed.diagnostics.count == expected_count, "recovery request %: diagnostics %", probe.reject_size, parsed.diagnostics.count);
			assert(parsed.recovery_records.count == expected_count && parsed.synthetic_tokens.count == expected_count);
			for parsed.recovery_records {
				assert(it.kind == .MISSING_TOKEN && it.diagnostic_index == it_index && it.synthetic_token_index == it_index);
				assert(it.owner && parsed.diagnostics[it_index].expected_token == #char ";");
				assert(parsed.synthetic_tokens[it_index].token.type == #char ";");
			}

			if !capacity {
				break;
			}
		}

		assert_no_owned_allocations();
	}

	print("X5 parser diagnostic and recovery backing failure/cleanup/retry \e[92mPASS\e[0m\n");
}

test_parser_file_metadata_backing_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	push_allocator(spy_allocate, *allocation_ledger);
	SOURCE :: "a :: 1; b :: 2; c :: 3; d :: 4; e :: 5; f :: 6;";
	STATEMENT_SIZE :: size_of(*Parser.Parser_Node);
	RESTART_SIZE :: size_of(Parser.Restart_Point);
	Fixture :: struct {
		source: string;
		item_size: s64;
		capacity: s64;
		statements: s64;
		restarts: s64;
	}
	fixtures: [7]Fixture = .[
		.{SOURCE, STATEMENT_SIZE, 4, 0, 1},
		.{SOURCE, STATEMENT_SIZE, 8, 4, 5},
		.{SOURCE, RESTART_SIZE, 4, 0, 0},
		.{SOURCE, RESTART_SIZE, 8, 4, 4},
		.{SOURCE, 0, 0, 6, 7},
		.{"", RESTART_SIZE, 4, 0, 0},
		.{"", 0, 0, 0, 1},
	];
	for fixture: fixtures {
		{
			pool: Pool;
			set_allocators(*pool, context.allocator);
			defer release(*pool);

			node_pool: Pool;
			set_allocators(*node_pool, context.allocator);
			defer release(*node_pool);

			probe := Materialisation_Probe.{
				pool = *pool,
				reject_size = fixture.capacity * fixture.item_size,
				reject_old_size = ifx fixture.capacity == 8
					then 4 * fixture.item_size
					else 0
			};
			push_allocator(pool_allocator_proc, *pool);
			ok, parsed := Parser.parse_file_with_prepared_node_pool(
				fixture.source,
				"file_metadata.jai",
				*node_pool,
				.{proc = probe_materialisation_storage, data = *probe},
				resolve_identifiers = false
			);
			defer Parser.release_parser_names(*parsed);
			defer Parser.release_parser_tree(*parsed);

			assert(ok == !fixture.capacity && probe.rejected == !!fixture.capacity, "file metadata case %", it_index);
			assert(parsed.root && Parser.reconstruct_source(*parsed) == fixture.source);
			statements := parsed.root.(*Parser.Parser_Block).statements;
			assert(statements.count == fixture.statements, "file metadata case %: % statements", it_index, statements.count);
			assert(parsed.restart_points.count == fixture.restarts, "file metadata case %: % restart points", it_index, parsed.restart_points.count);
			for statements {
				assert(it.kind == .DECLARATION && it.(*Parser.Parser_Declaration).name[0] == #char "a" + it_index);
			}

			if ok {
				assert(parsed.status == .COMPLETE && !parsed.diagnostics.count);
				assert(parsed.restart_points[parsed.restart_points.count - 1].kind == .BLOCK);
			}
		}

		assert_no_owned_allocations();
	}

	print("X5 parser file statements and restart points failure/cleanup/retry \e[92mPASS\e[0m\n");
}

test_parser_lexical_backing_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	push_allocator(spy_allocate, *allocation_ledger);
	BINDINGS :: "a :: 1; b :: 2; c :: 3; d :: 4; e :: 5; f :: a;";
	CHILDREN :: "a :: () {} b :: () {} c :: () {} d :: () {} e :: () {} f :: () {}";
	for test_children: bool.[false, true] {
		source := ifx test_children
			then CHILDREN
			else BINDINGS;
		item_size := ifx test_children
			then size_of(*Parser.Parser_Lexical_Scope)
			else size_of(Parser.Parser_Binding);
		for capacity: s64.[4, 8, 0] {
			{
				pool: Pool;
				set_allocators(*pool, context.allocator);
				defer release(*pool);

				node_pool: Pool;
				set_allocators(*node_pool, context.allocator);
				defer release(*node_pool);

				probe := Materialisation_Probe.{
					pool = *pool,
					reject_size = capacity * item_size,
					reject_old_size = ifx capacity == 8
						then 4 * item_size
						else 0
				};
				push_allocator(pool_allocator_proc, *pool);
				ok, parsed := Parser.parse_file_with_prepared_node_pool(
					source,
					"lexical_backing.jai",
					*node_pool,
					.{proc = probe_materialisation_storage, data = *probe}
				);
				defer Parser.release_parser_names(*parsed);
				defer Parser.release_parser_tree(*parsed);

				assert(ok == !capacity && probe.rejected == !!capacity);
				assert(parsed.root && parsed.root_scope && Parser.reconstruct_source(*parsed) == source);
				expected_count := ifx ok
					then 6
					else ifx capacity == 8
						then 4
						else 0;
				if test_children {
					children := parsed.root_scope.children;
					assert(children.count == expected_count, "child request %: % entries", capacity, children.count);
					for children {
						assert(it.parent == parsed.root_scope);
					}
				} else {
					bindings := parsed.root_scope.bindings;
					assert(bindings.count == expected_count, "binding request %: % entries", capacity, bindings.count);
					for bindings {
						assert(it.declaration && it.name == it.declaration.name && it.name[0] == #char "a" + it_index);
					}
				}

				if ok {
					assert(parsed.status == .COMPLETE && !parsed.diagnostics.count);
					assert(parsed.root.(*Parser.Parser_Block).statements.count == 6);
				}
			}

			assert_no_owned_allocations();
		}
	}

	print("X5 parser lexical children and bindings failure/cleanup/retry \e[92mPASS\e[0m\n");
}

test_parser_lexical_expression_backing_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	push_allocator(spy_allocate, *allocation_ledger);
	REFERENCES :: "value :: value + value + value + value + value + value;";
	ACCESSES :: "value :: value.aa.bb.cc.dd.ee.ff;";
	ITEM_SIZE :: size_of(*Parser.Parser_Ident);
	for test_accesses: bool.[false, true] {
		source := ifx test_accesses
			then ACCESSES
			else REFERENCES;
		for capacity: s64.[4, 8, 0] {
			{
				pool: Pool;
				set_allocators(*pool, context.allocator);
				defer release(*pool);

				node_pool: Pool;
				set_allocators(*node_pool, context.allocator);
				defer release(*node_pool);

				probe := Materialisation_Probe.{
					pool = *pool,
					reject_size = capacity * ITEM_SIZE,
					reject_old_size = ifx capacity == 8
						then 4 * ITEM_SIZE
						else 0,
					skip_matches = test_accesses.(s64)
				};
				push_allocator(pool_allocator_proc, *pool);
				ok, parsed := Parser.parse_file_with_prepared_node_pool(
					source,
					"lexical_expression_backing.jai",
					*node_pool,
					.{proc = probe_materialisation_storage, data = *probe}
				);
				defer Parser.release_parser_names(*parsed);
				defer Parser.release_parser_tree(*parsed);

				assert(ok == !capacity && probe.rejected == !!capacity);
				assert(parsed.root && parsed.root_scope && Parser.reconstruct_source(*parsed) == source);
				references := parsed.root_scope.references;
				accesses := parsed.root_scope.member_accesses;
				retained := ifx ok
					then 6
					else ifx capacity == 8
						then 4
						else 0;
				if test_accesses {
					assert(accesses.count == retained && references.count == retained + (ifx ok then 1 else 2));
					for accesses {
						assert(it.operator_type == #char "." && it.right == references[it_index + 1]);
						assert(!!(references[it_index + 1].flags & .IS_RHS_OF_DOT_DEREFERENCE));
					}
				} else {
					assert(references.count == retained && !accesses.count);
				}

				if ok {
					assert(parsed.status == .COMPLETE && !parsed.diagnostics.count);
					statements := parsed.root.(*Parser.Parser_Block).statements;
					assert(statements.count == 1);
					declaration := statements[0].(*Parser.Parser_Declaration);
					for references {
						if it.flags & .IS_RHS_OF_DOT_DEREFERENCE {
							assert(!it.resolved_declaration);
						} else {
							assert(it.name == "value" && it.resolved_declaration == declaration);
						}
					}
				}
			}

			assert_no_owned_allocations();
		}
	}

	print("X5 parser lexical references and member accesses failure/cleanup/retry \e[92mPASS\e[0m\n");
}

test_parser_nested_statement_backing_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	push_allocator(spy_allocate, *allocation_ledger);
	SOURCE :: "main :: () { using 1; using 2; using 3; using 4; using 5; using 6; } after :: 7;";
	ITEM_SIZE :: size_of(*Parser.Parser_Node);
	Fixture :: struct {
		capacity: s64;
		skip_matches: s64;
		statements: s64;
		usings: s64;
	}
	fixtures: [5]Fixture = .[
		.{4, 2, 0, 0},
		.{4, 3, 0, 1},
		.{8, 0, 4, 4},
		.{8, 1, 4, 5},
		.{0, 0, 6, 6},
	];
	for fixture: fixtures {
		{
			pool: Pool;
			set_allocators(*pool, context.allocator);
			defer release(*pool);

			node_pool: Pool;
			set_allocators(*node_pool, context.allocator);
			defer release(*node_pool);

			probe := Materialisation_Probe.{
				pool = *pool,
				reject_size = fixture.capacity * ITEM_SIZE,
				reject_old_size = ifx fixture.capacity == 8 then 4 * ITEM_SIZE else 0,
				skip_matches = fixture.skip_matches
			};
			push_allocator(pool_allocator_proc, *pool);
			ok, parsed := Parser.parse_file_with_prepared_node_pool(
				SOURCE,
				"nested_statement_backing.jai",
				*node_pool,
				.{proc = probe_materialisation_storage, data = *probe}
			);
			defer Parser.release_parser_names(*parsed);
			defer Parser.release_parser_tree(*parsed);

			assert(ok == !fixture.capacity && probe.rejected == !!fixture.capacity, "nested backing case %", it_index);
			assert(parsed.root && parsed.root_scope.children.count == 1 && Parser.reconstruct_source(*parsed) == SOURCE);
			header_scope := parsed.root_scope.children[0];
			assert(header_scope.children.count == 1);
			scope := header_scope.children[0];
			assert(scope.owner && scope.owner.kind == .BLOCK);
			statements := scope.owner.(*Parser.Parser_Block).statements;
			assert(statements.count == fixture.statements && scope.usings.count == fixture.usings, "nested backing case %", it_index);
			for statements {
				assert(it.kind == .USING && it == scope.usings[it_index]);
			}

			file_statements := parsed.root.(*Parser.Parser_Block).statements;
			if ok {
				assert(parsed.status == .COMPLETE && !parsed.diagnostics.count && file_statements.count == 2);
			} else {
				assert(!file_statements.count && !parsed.diagnostics.count);
			}
		}

		assert_no_owned_allocations();
	}

	print("X5 parser lexical usings and nested statements failure/cleanup/retry \e[92mPASS\e[0m\n");
}

test_parser_singleton_block_backing_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	push_allocator(spy_allocate, *allocation_ledger);
	STATEMENT_SOURCE :: "main :: () { before := 0; if true then return; after := 2; }";
	EXPRESSION_SOURCE :: "main :: () { before := 0; value := ifx true then 1; after := 2; }";
	for expression_branch: bool.[false, true] {
		source := ifx expression_branch
			then EXPRESSION_SOURCE
			else STATEMENT_SOURCE;
		for reject: bool.[true, false] {
			{
				pool: Pool;
				set_allocators(*pool, context.allocator);
				defer release(*pool);

				node_pool: Pool;
				set_allocators(*node_pool, context.allocator);
				defer release(*node_pool);

				probe := Materialisation_Probe.{
					pool = *pool,
					reject_size = ifx reject
						then 4 * size_of(*Parser.Parser_Node)
						else 0,
					reject_old_size = 0,
					skip_matches = 3
				};
				push_allocator(pool_allocator_proc, *pool);
				ok, parsed := Parser.parse_file_with_prepared_node_pool(
					source,
					"singleton_block_backing.jai",
					*node_pool,
					.{proc = probe_materialisation_storage, data = *probe}
				);
				defer Parser.release_parser_names(*parsed);
				defer Parser.release_parser_tree(*parsed);

				assert(ok != reject && probe.rejected == reject);
				assert(parsed.root && !parsed.diagnostics.count && Parser.reconstruct_source(*parsed) == source);
				assert(parsed.root_scope.children.count == 1);
				header_scope := parsed.root_scope.children[0];
				assert(header_scope.children.count == 1);
				scope := header_scope.children[0];
				assert(scope.owner && scope.owner.kind == .BLOCK);
				statements := scope.owner.(*Parser.Parser_Block).statements;
				assert(statements.count == (ifx ok then 3 else 1));
				assert(statements[0].kind == .DECLARATION && statements[0].(*Parser.Parser_Declaration).name == "before");
				if ok {
					conditional := statements[1];
					if expression_branch {
						assert(conditional.kind == .DECLARATION);
						conditional = conditional.(*Parser.Parser_Declaration).expression;
					}

					assert(conditional.kind == .IF);
					branch := conditional.(*Parser.Parser_If).then_block;
					assert(branch && branch.statements.count == 1 && branch.owning_statement == conditional);
					assert(branch.statements[0].kind == (ifx expression_branch then .LITERAL else .RETURN));
					assert(parsed.status == .COMPLETE && statements[2].(*Parser.Parser_Declaration).name == "after");
				}
			}

			assert_no_owned_allocations();
		}
	}

	print("X5 parser unbraced statement and ifx block backing failure/cleanup/retry \e[92mPASS\e[0m\n");
}

test_parser_switch_backing_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	push_allocator(spy_allocate, *allocation_ledger);
	CASES :: "main :: () { if 1 == { case 1; case 2; case 3; case 4; case 5; case 6; } }";
	BODY :: "main :: () { if 1 == { case 1; return; return; return; return; return; return; } }";
	ITEM_SIZE :: size_of(*Parser.Parser_Node);
	for test_body: bool.[false, true] {
		source := ifx test_body
			then BODY
			else CASES;
		for capacity: s64.[4, 8, 0] {
			{
				pool: Pool;
				set_allocators(*pool, context.allocator);
				defer release(*pool);

				node_pool: Pool;
				set_allocators(*node_pool, context.allocator);
				defer release(*node_pool);

				probe := Materialisation_Probe.{
					pool = *pool,
					reject_size = capacity * ITEM_SIZE,
					reject_old_size = ifx capacity == 8
						then 4 * ITEM_SIZE
						else 0,
					skip_matches = ifx capacity == 4
						then 4
						else ifx capacity == 8 && !test_body
							then 1
							else 0
				};
				push_allocator(pool_allocator_proc, *pool);
				ok, parsed := Parser.parse_file_with_prepared_node_pool(
					source,
					"switch_backing.jai",
					*node_pool,
					.{proc = probe_materialisation_storage, data = *probe}
				);
				defer Parser.release_parser_names(*parsed);
				defer Parser.release_parser_tree(*parsed);

				assert(ok == !capacity && probe.rejected == !!capacity, "switch body %, capacity %", test_body, capacity);
				assert(parsed.root && !parsed.diagnostics.count && Parser.reconstruct_source(*parsed) == source);
				scope := parsed.root_scope;
				for 1..3 {
					assert(scope.children.count == 1);
					scope = scope.children[0];
				}

				assert(scope.owner && scope.owner.kind == .BLOCK);
				switch_block := scope.owner.(*Parser.Parser_Block);
				assert(switch_block.owning_statement.kind == .IF);
				retained := ifx ok
					then 6
					else ifx capacity == 8
						then 4
						else 0;
				if test_body {
					assert(scope.children.count == 1 && switch_block.statements.count == ok.(s64));
					body := scope.children[0].owner.(*Parser.Parser_Block);
					assert(body.parent == switch_block && body.statements.count == retained);
					for body.statements {
						assert(it.kind == .RETURN);
					}
				} else {
					assert(switch_block.statements.count == retained);
					for switch_block.statements {
						assert(it.kind == .CASE);
						arm := it.(*Parser.Parser_Case);
						assert(arm.condition.(*Parser.Parser_Literal)._u64 == xx (it_index + 1));
						assert(arm.then_block.parent == switch_block && arm.then_block.owning_statement == arm);
					}
				}

				if ok {
					assert(parsed.status == .COMPLETE);
				}
			}

			assert_no_owned_allocations();
		}
	}

	print("X5 parser switch cases and case bodies failure/cleanup/retry \e[92mPASS\e[0m\n");
}

test_parser_aggregate_backing_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	push_allocator(spy_allocate, *allocation_ledger);
	PARAMETERS :: "Example :: struct (a := 1, b := 2, c := 3, d := 4, e := 5, f := 6) {}";
	MEMBERS :: "Example :: struct { a :: 1; b :: 2; c :: 3; d :: 4; e :: 5; f :: 6; }";
	ITEM_SIZE :: size_of(*Parser.Parser_Node);
	for test_members: bool.[false, true] {
		source := ifx test_members
			then MEMBERS
			else PARAMETERS;
		for capacity: s64.[4, 8, 0] {
			{
				pool: Pool;
				set_allocators(*pool, context.allocator);
				defer release(*pool);

				node_pool: Pool;
				set_allocators(*node_pool, context.allocator);
				defer release(*node_pool);

				probe := Materialisation_Probe.{
					pool = *pool,
					reject_size = capacity * ITEM_SIZE,
					reject_old_size = ifx capacity == 8
						then 4 * ITEM_SIZE
						else 0,
					skip_matches = ifx capacity == 4
						then 1 + test_members.(s64)
						else 0
				};
				push_allocator(pool_allocator_proc, *pool);
				ok, parsed := Parser.parse_file_with_prepared_node_pool(
					source,
					"aggregate_backing.jai",
					*node_pool,
					.{proc = probe_materialisation_storage, data = *probe}
				);
				defer Parser.release_parser_names(*parsed);
				defer Parser.release_parser_tree(*parsed);

				assert(ok == !capacity && probe.rejected == !!capacity, "aggregate members %, capacity %", test_members, capacity);
				assert(parsed.root && !parsed.diagnostics.count && Parser.reconstruct_source(*parsed) == source);
				assert(parsed.root_scope.children.count == 1);
				aggregate := parsed.root_scope.children[0].owner;
				assert(aggregate && aggregate.kind == .STRUCT);
				structure := aggregate.(*Parser.Parser_Struct);
				block := ifx test_members
					then structure.block
					else structure.arguments_block;
				assert(block && block.block_type == (ifx test_members then .DATA_DECLARATIONS else .STRUCT_ARGUMENTS));
				retained := ifx ok
					then 6
					else ifx capacity == 8
						then 4
						else 0;
				assert(block.statements.count == retained, "aggregate members %, capacity %: % entries", test_members, capacity, block.statements.count);
				for block.statements {
					assert(it.kind == .DECLARATION && it.(*Parser.Parser_Declaration).name[0] == #char "a" + it_index);
				}

				file_statements := parsed.root.(*Parser.Parser_Block).statements;
				if ok {
					assert(parsed.status == .COMPLETE && file_statements.count == 1);
					assert(file_statements[0].(*Parser.Parser_Declaration).expression == structure);
				} else {
					assert(!file_statements.count);
				}
			}

			assert_no_owned_allocations();
		}
	}

	print("X5 parser aggregate parameters and members failure/cleanup/retry \e[92mPASS\e[0m\n");
}

test_parser_asm_and_quick_lambda_backing_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	push_allocator(spy_allocate, *allocation_ledger);
	ASM_SOURCE :: "main :: () { before := 0; #asm { mov dst, 1; mov dst, 2; mov dst, 3; mov dst, 4; mov dst, 5; mov dst, 6; } after := 7; }";
	ASM_CLOSING :: "main :: () { before := 0; #asm { mov dst, 1 } }";
	ASM_EOF :: "main :: () { before := 0; #asm { mov dst, 1";
	QUICK_SOURCE :: "before :: 0; main :: () => 1; after :: 2;";
	ITEM_SIZE :: size_of(*Parser.Parser_Node);
	Fixture :: struct {
		source: string;
		capacity: s64;
		skip_matches: s64;
	}
	fixtures: [7]Fixture = .[
		.{ASM_SOURCE, 4, 3},
		.{ASM_SOURCE, 8, 0},
		.{ASM_CLOSING, 4, 3},
		.{ASM_EOF, 4, 3},
		.{ASM_SOURCE, 0, 0},
		.{QUICK_SOURCE, 4, 2},
		.{QUICK_SOURCE, 0, 0},
	];
	for fixture: fixtures {
		{
			pool: Pool;
			set_allocators(*pool, context.allocator);
			defer release(*pool);
			node_pool: Pool;

			set_allocators(*node_pool, context.allocator);
			defer release(*node_pool);

			probe := Materialisation_Probe.{
				pool = *pool,
				reject_size = fixture.capacity * ITEM_SIZE,
				reject_old_size = ifx fixture.capacity == 8
					then 4 * ITEM_SIZE
					else 0,
				skip_matches = fixture.skip_matches
			};
			push_allocator(pool_allocator_proc, *pool);
			ok, parsed := Parser.parse_file_with_prepared_node_pool(
				fixture.source,
				"asm_and_quick_backing.jai",
				*node_pool,
				.{proc = probe_materialisation_storage, data = *probe}
			);
			defer Parser.release_parser_names(*parsed);
			defer Parser.release_parser_tree(*parsed);

			assert(ok == !fixture.capacity && probe.rejected == !!fixture.capacity, "block backing case %", it_index);
			assert(parsed.root && !parsed.diagnostics.count && Parser.reconstruct_source(*parsed) == fixture.source);
			assert(parsed.root_scope.children.count == 1, "block backing case %: missing procedure scope", it_index);
			header_scope := parsed.root_scope.children[0];
			if fixture.source == QUICK_SOURCE {
				header := header_scope.owner.(*Parser.Parser_Procedure_Header);
				assert(header.body_or_null && header.body_or_null.block);
				statements := header.body_or_null.block.statements;
				assert(statements.count == ok.(s64));
				if ok {
					assert(statements[0].kind == .RETURN);
					assert(!!(statements[0].(*Parser.Parser_Return).return_flags & .AUTO_INSERTED_FOR_QUICK_LAMBDA));
				}
				assert(parsed.root.(*Parser.Parser_Block).statements.count == (ifx ok then 3 else 1));
			} else {
				assert(header_scope.children.count == 1);
				statements := header_scope.children[0].owner.(*Parser.Parser_Block).statements;
				assert(statements.count == (ifx ok then 3 else 1));
				assert(statements[0].(*Parser.Parser_Declaration).name == "before");
				if ok {
					assert(statements[1].kind == .ASM);
					assembly := statements[1].(*Parser.Parser_Asm);
					assert(assembly.statements.count == 6);
					for assembly.statements {
						assert(it.instruction && it.instruction.mnemonic.name == "mov");
					}
				}
			}

			if ok {
				assert(parsed.status == .COMPLETE);
			}
		}

		assert_no_owned_allocations();
	}

	print("X5 parser assembly and quick lambda backing failure/cleanup/retry \e[92mPASS\e[0m\n");
}

test_parser_asm_operand_and_modifier_backing_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	push_allocator(spy_allocate, *allocation_ledger);
	OPERANDS :: "main :: () { before := 0; #asm { mov aa, bb, cc, dd, ee, ff; } }";
	MODIFIERS :: "main :: () { before := 0; #asm { mov dst !n !d !u !z & mask &* bits; } }";
	ITEM_SIZE :: size_of(*Parser.Parser_Asm_Operand);
	for source: string.[OPERANDS, MODIFIERS] {
		for capacity: s64.[4, 8, 0] {
			{
				pool: Pool;
				set_allocators(*pool, context.allocator);
				defer release(*pool);

				node_pool: Pool;
				set_allocators(*node_pool, context.allocator);
				defer release(*node_pool);

				probe := Materialisation_Probe.{
					pool = *pool,
					reject_size = capacity * ITEM_SIZE,
					reject_old_size = ifx capacity == 8
						then 4 * ITEM_SIZE
						else 0,
					skip_matches = ifx capacity == 4
						then ifx source == OPERANDS
							then 4
							else 5
						else 0
				};
				push_allocator(pool_allocator_proc, *pool);
				ok, parsed := Parser.parse_file_with_prepared_node_pool(
					source,
					"asm_operand_backing.jai",
					*node_pool,
					.{proc = probe_materialisation_storage, data = *probe}
				);
				defer Parser.release_parser_names(*parsed);
				defer Parser.release_parser_tree(*parsed);

				assert(ok == !capacity && probe.rejected == !!capacity, "capacity %: %", capacity, source);
				assert(parsed.root && !parsed.diagnostics.count && Parser.reconstruct_source(*parsed) == source);
				assert(parsed.root_scope.children.count == 1 && parsed.root_scope.children[0].children.count == 1);
				statements := parsed.root_scope.children[0].children[0].owner.(*Parser.Parser_Block).statements;
				assert(statements.count == (ifx ok then 2 else 1));
				assert(statements[0].(*Parser.Parser_Declaration).name == "before");
				if ok {
					assert(parsed.status == .COMPLETE && statements[1].kind == .ASM);
					assembly := statements[1].(*Parser.Parser_Asm);
					assert(assembly.statements.count == 1 && assembly.statements[0].instruction);
					operands := assembly.statements[0].instruction.operands;
					if source == OPERANDS {
						assert(operands.count == 6);
						for operands {
							token := parsed.tokens[it.span.first];
							assert(token.ident_value.name[0] == #char "a" + it_index);
						}
					} else {
						assert(operands.count == 1 && operands[0].modifiers.count == 6);
						modifiers := operands[0].modifiers;
						assert(modifiers[0].kind == .BANG_N && modifiers[1].kind == .BANG_D);
						assert(modifiers[2].kind == .BANG_U && modifiers[3].kind == .BANG_Z);
						assert(modifiers[4].kind == .AMPERSAND && modifiers[5].kind == .AMPERSAND_STAR);
					}
				}
			}

			assert_no_owned_allocations();
		}
	}

	print("X5 parser assembly operands and modifiers backing failure/cleanup/retry \e[92mPASS\e[0m\n");
}

test_parser_argument_and_asm_feature_backing_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	push_allocator(spy_allocate, *allocation_ledger);
	CALL :: "main :: () { before := 0; target(1, 2, 3, 4, 5, 6); after := 7; }";
	RETURN :: "main :: () { before := 0; return 1, 2, 3, 4, 5, 6; after := 7; }";
	QUICK :: "before :: 0; main :: () => 1; after :: 7;";
	ASM :: "main :: () { before := 0; #asm aa, bb, cc, dd, ee, ff {} after := 7; }";
	for source: string.[CALL, RETURN, QUICK, ASM] {
		item_size := ifx source == ASM
			then size_of(*Parser.Parser_Asm_Feature)
			else size_of(Parser.Parser_Argument);
		for capacity: s64.[4, 8, 0] {
			if source == QUICK && capacity == 8 {
				continue;
			}


			{
				pool: Pool;
				set_allocators(*pool, context.allocator);
				defer release(*pool);

				node_pool: Pool;
				set_allocators(*node_pool, context.allocator);
				defer release(*node_pool);

				probe := Materialisation_Probe.{
					pool = *pool,
					reject_size = capacity * item_size,
					reject_old_size = ifx capacity == 8 then 4 * item_size else 0,
					skip_matches = ifx source == ASM && capacity == 4 then 3 else 0
				};
				push_allocator(pool_allocator_proc, *pool);
				ok, parsed := Parser.parse_file_with_prepared_node_pool(
					source,
					"arguments_and_features.jai",
					*node_pool,
					.{proc = probe_materialisation_storage, data = *probe}
				);
				defer Parser.release_parser_names(*parsed);
				defer Parser.release_parser_tree(*parsed);

				assert(ok == !capacity && probe.rejected == !!capacity, "argument/feature capacity %: %", capacity, source);
				assert(parsed.root && !parsed.diagnostics.count && Parser.reconstruct_source(*parsed) == source);
				assert(parsed.root_scope.children.count == 1);
				header_scope := parsed.root_scope.children[0];
				file_statements := parsed.root.(*Parser.Parser_Block).statements;
				arguments: []Parser.Parser_Argument;
				if source == QUICK {
					assert(file_statements.count == (ifx ok then 3 else 1));
					header := header_scope.owner.(*Parser.Parser_Procedure_Header);
					statements := header.body_or_null.block.statements;
					assert(statements.count == ok.(s64));
					if ok {
						assert(statements[0].kind == .RETURN);
						arguments = statements[0].(*Parser.Parser_Return).arguments_unsorted;
					}
				} else {
					assert(header_scope.children.count == 1);
					block := header_scope.children[0].owner.(*Parser.Parser_Block);
					assert(block.statements.count == (ifx ok then 3 else 1));
					assert(block.statements[0].(*Parser.Parser_Declaration).name == "before");
					if ok {
						statement := block.statements[1];
						if source == ASM {
							assert(statement.kind == .ASM);
							features := statement.(*Parser.Parser_Asm).features;
							assert(features.count == 6);
							for features {
								assert(it.name.name[0] == #char "a" + it_index);
							}
						} else if source == RETURN {
							assert(statement.kind == .RETURN);
							arguments = statement.(*Parser.Parser_Return).arguments_unsorted;
						} else {
							assert(statement.kind == .PROCEDURE_CALL);
							arguments = statement.(*Parser.Parser_Procedure_Call).arguments_unsorted;
						}
					}
				}

				if ok {
					assert(parsed.status == .COMPLETE);
					assert(arguments.count == (ifx source == ASM then 0 else ifx source == QUICK then 1 else 6));
					for arguments {
						assert(it.expression.kind == .LITERAL && it.expression.(*Parser.Parser_Literal)._u64 == xx (it_index + 1));
					}
				}
			}

			assert_no_owned_allocations();
		}
	}

	print("X5 parser call, return, quick-lambda arguments and asm feature backing failure/cleanup/retry \e[92mPASS\e[0m\n");
}

test_parser_signature_and_call_context_backing_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	push_allocator(spy_allocate, *allocation_ledger);
	PARAMETERS :: "value :: (using a := 1, using b := 2, using c := 3, using d := 4, using e := 5, using f := 6) {}";
	RETURNS :: "value :: () -> (a: $A, b: $B, c: $C, d: $D, e: $E, f: $F) {}";
	ARROW :: "value :: #run -> (a: $A, b: $B, c: $C, d: $D, e: $E, f: $F) {};";
	CALL :: "value :: target(,, 1, 2, 3, 4, 5, 6);";
	Fixture :: struct {
		source: string;
		initial_skip: s64;
		growth_skip: s64;
	}
	fixtures: [5]Fixture = .[
		.{PARAMETERS, 1, 0},
		.{PARAMETERS, 2, 1},
		.{RETURNS, 1, 0},
		.{ARROW, 1, 0},
		.{CALL, 1, 0},
	];
	ITEM_SIZE :: size_of(*Parser.Parser_Node);
	for fixture: fixtures {
		for capacity: s64.[4, 8, 0] {
			{
				pool: Pool;
				set_allocators(*pool, context.allocator);
				defer release(*pool);

				node_pool: Pool;
				set_allocators(*node_pool, context.allocator);
				defer release(*node_pool);

				probe := Materialisation_Probe.{
					pool = *pool,
					reject_size = capacity * ITEM_SIZE,
					reject_old_size = ifx capacity == 8
						then 4 * ITEM_SIZE
						else 0,
					skip_matches = ifx capacity == 4
						then fixture.initial_skip
						else fixture.growth_skip
				};
				push_allocator(pool_allocator_proc, *pool);
				ok, parsed := Parser.parse_file_with_prepared_node_pool(
					fixture.source,
					"signature_and_call_context.jai",
					*node_pool,
					.{proc = probe_materialisation_storage, data = *probe}
				);
				defer Parser.release_parser_names(*parsed);
				defer Parser.release_parser_tree(*parsed);

				assert(ok == !capacity && probe.rejected == !!capacity, "capacity %: %", capacity, fixture.source);
				assert(parsed.root && !parsed.diagnostics.count && Parser.reconstruct_source(*parsed) == fixture.source, "capacity %: %", capacity, fixture.source);
				statements := parsed.root.(*Parser.Parser_Block).statements;
				assert(statements.count == ok.(s64));
				if fixture.source == CALL {
					if ok {
						declaration := statements[0].(*Parser.Parser_Declaration);
						assert(declaration.expression.kind == .PROCEDURE_CALL);
						call := declaration.expression.(*Parser.Parser_Procedure_Call);
						assert(!call.arguments_unsorted.count && call.context_modification);
						expressions := call.context_modification.modification_expressions;
						assert(expressions.count == 6);
						for expressions {
							assert(it.kind == .LITERAL && it.(*Parser.Parser_Literal)._u64 == xx (it_index + 1));
						}
					}
				} else {
					assert(parsed.root_scope.children.count == 1);
					owner := parsed.root_scope.children[0].owner;
					assert(owner && owner.kind == .PROCEDURE_HEADER);
					header := owner.(*Parser.Parser_Procedure_Header);
					entries := ifx fixture.source == PARAMETERS
						then header.arguments
						else header.returns;
					retained := ifx ok
						then 6
						else ifx capacity == 8
							then
							4 else 0;
					assert(entries.count == retained, "capacity %: % entries in %", capacity, entries.count, fixture.source);
					for entries {
						assert(it.name[0] == #char "a" + it_index);
					}

					if fixture.source == PARAMETERS {
						assert(header.parameter_usings.count == entries.count);
						for header.parameter_usings {
							assert(it.expression == entries[it_index]);
						}
					}
				}

				if ok {
					assert(parsed.status == .COMPLETE);
				}
			}

			assert_no_owned_allocations();
		}
	}

	print("X5 parser signature and call context backing failure/cleanup/retry \e[92mPASS\e[0m\n");
}

test_parser_directive_note_and_literal_backing_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	push_allocator(spy_allocate, *allocation_ledger);
	PROCEDURE :: "before :: 0; value :: () #modify {} #modify {} #modify {} #modify {} #modify {} #modify {} {}";
	AGGREGATE :: "before :: 0; value :: struct #modify {} #modify {} #modify {} #modify {} #modify {} #modify {} {}";
	NOTES :: "before :: 0; value :: 1; @aa @bb @cc @dd @ee @ff";
	LITERAL :: "before :: 0; value :: .[1, 2, 3, 4, 5, 6];";
	ITEM_SIZE :: size_of(*Parser.Parser_Node);
	for source: string.[PROCEDURE, AGGREGATE, NOTES, LITERAL] {
		directives := source == PROCEDURE || source == AGGREGATE;
		for capacity: s64.[4, 8, 0] {
			{
				pool: Pool;
				set_allocators(*pool, context.allocator);
				defer release(*pool);

				node_pool: Pool;
				set_allocators(*node_pool, context.allocator);
				defer release(*node_pool);

				probe := Materialisation_Probe.{
					pool = *pool,
					reject_size = capacity * ITEM_SIZE,
					reject_old_size = ifx capacity == 8
						then 4 * ITEM_SIZE
						else 0,
					skip_matches = ifx capacity == 4
						then 1 + directives.(s64)
						else 0
				};
				push_allocator(pool_allocator_proc, *pool);
				ok, parsed := Parser.parse_file_with_prepared_node_pool(
					source,
					"directives_notes_literals.jai",
					*node_pool,
					.{proc = probe_materialisation_storage, data = *probe}
				);
				defer Parser.release_parser_names(*parsed);
				defer Parser.release_parser_tree(*parsed);

				assert(ok == !capacity && probe.rejected == !!capacity, "capacity %: %", capacity, source);
				assert(parsed.root && !parsed.diagnostics.count && Parser.reconstruct_source(*parsed) == source, "capacity %: %", capacity, source);
				statements := parsed.root.(*Parser.Parser_Block).statements;
				assert(statements.count == (ifx ok || source == NOTES then 2 else 1));
				assert(statements[0].(*Parser.Parser_Declaration).name == "before");
				retained := ifx ok
					then 6
					else ifx capacity == 8
						then 4
						else 0;
				if directives {
					assert(parsed.root_scope.children.count == 1);
					owner := parsed.root_scope.children[0].owner;
					entries := ifx source == PROCEDURE
						then owner.(*Parser.Parser_Procedure_Header).modify_directives
						else owner.(*Parser.Parser_Struct).modify_directives;

					assert(entries.count == retained, "capacity %: % directives in %", capacity, entries.count, source);
					for entries {
						assert(it.kind == .DIRECTIVE_MODIFY);
						if it_index {
							assert(entries[it_index - 1].first_token < it.first_token);
						}
					}
				} else if source == NOTES {
					notes := statements[1].(*Parser.Parser_Declaration).notes;
					assert(notes.count == retained);
					for notes {
						assert(it.text[0] == #char "a" + it_index);
					}
				} else if ok {
					literal := statements[1].(*Parser.Parser_Declaration).expression.(*Parser.Parser_Literal);
					members := literal.array_literal_info.array_members;
					assert(members.count == retained);
					for members {
						assert(it.kind == .LITERAL && it.(*Parser.Parser_Literal)._u64 == xx (it_index + 1));
					}
				}

				if ok {
					assert(parsed.status == .COMPLETE);
				}
			}

			assert_no_owned_allocations();
		}
	}

	print("X5 parser modify directives, notes and literal backing failure/cleanup/retry \e[92mPASS\e[0m\n");
}

test_parser_filter_comma_and_shorthand_backing_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	push_allocator(spy_allocate, *allocation_ledger);
	FILTER :: "before :: 0; value :: (using,except(aa, bb, cc, dd, ee, ff) item := 1) {}";
	TARGETS :: "before :: 0; aa, bb, cc, dd, ee, ff := 1;";
	VALUES :: "before :: 0; value := 1, 2, 3, 4, 5, 6;";
	SHORTHAND :: "before :: 0; value :: item => 1;";
	for source: string.[FILTER, TARGETS, VALUES, SHORTHAND] {
		scope_list := source == FILTER || source == SHORTHAND;
		item_size := ifx scope_list
			then size_of(*Parser.Parser_Node)
			else size_of(Parser.Parser_Comma_Separated_Argument);

		for capacity: s64.[4, 8, 0] {
			if source == SHORTHAND && capacity == 8 {
				continue;
			}


			{
				pool: Pool;
				set_allocators(*pool, context.allocator);
				defer release(*pool);

				node_pool: Pool;
				set_allocators(*node_pool, context.allocator);
				defer release(*node_pool);

				probe := Materialisation_Probe.{
					pool = *pool,
					reject_size = capacity * item_size,
					reject_old_size = ifx capacity == 8
						then 4 * item_size
						else 0,
					skip_matches = ifx scope_list && capacity == 4
						then 2
						else 0
				};
				push_allocator(pool_allocator_proc, *pool);
				ok, parsed := Parser.parse_file_with_prepared_node_pool(
					source,
					"filter_comma_and_shorthand.jai",
					*node_pool,
					.{proc = probe_materialisation_storage, data = *probe}
				);
				defer Parser.release_parser_names(*parsed);
				defer Parser.release_parser_tree(*parsed);

				assert(ok == !capacity && probe.rejected == !!capacity, "capacity %: %", capacity, source);
				assert(parsed.root && !parsed.diagnostics.count && Parser.reconstruct_source(*parsed) == source);
				statements := parsed.root.(*Parser.Parser_Block).statements;
				assert(statements.count == (ifx ok then 2 else 1));
				assert(statements[0].(*Parser.Parser_Declaration).name == "before");
				if scope_list {
					assert(parsed.root_scope.children.count == 1);
					header := parsed.root_scope.children[0].owner.(*Parser.Parser_Procedure_Header);
					assert(header.kind == .PROCEDURE_HEADER && header.arguments.count == ok.(s64));
					assert(header.parameter_usings.count == (source == FILTER && ok).(s64));
					if ok {
						assert(header.arguments[0].name == "item" && header.body_or_null);
						if source == FILTER {
							usage := header.parameter_usings[0];
							assert(usage.expression == header.arguments[0]);
							members := usage.filter_expression.(*Parser.Parser_Literal).array_literal_info.array_members;
							assert(members.count == 6);
							for members {
								assert(it.(*Parser.Parser_Literal)._string[0] == #char "a" + it_index);
							}
						}
					}
				} else if ok {
					list := ifx source == TARGETS
						then statements[1].(*Parser.Parser_Compound_Declaration).comma_separated_assignment
						else statements[1].(*Parser.Parser_Declaration).expression.(*Parser.Parser_Comma_Separated_Arguments);

					assert(list.arguments.count == 6);
					for list.arguments {
						if source == TARGETS {
							assert(it.node.(*Parser.Parser_Ident).name[0] == #char "a" + it_index);
						} else {
							assert(it.node.(*Parser.Parser_Literal)._u64 == xx (it_index + 1));
						}
					}
				}

				if ok {
					assert(parsed.status == .COMPLETE);
				}
			}

			assert_no_owned_allocations();
		}
	}

	print("X5 parser using filter, comma lists and shorthand parameter failure/cleanup/retry \e[92mPASS\e[0m\n");
}

test_parser_later_declaration_node_block_failure :: (
	source: string,
	last_kind: type_of(Code_Node.kind) = .DECLARATION,
	label := "",
	prefix_nodes: []s64 = .[],
	check_child_scope := false
) {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	FIRST :: "first :: 42;\n";
	block_size: s64;
	{
		node_pool: Pool;
		set_allocators(*node_pool, context.allocator);
		defer release(*node_pool);

		ok, parsed := Parser.parse_file_with_prepared_node_pool(FIRST, "node_block.jai", *node_pool, context.allocator);
		defer Parser.release_parser_names(*parsed);
		defer Parser.release_parser_tree(*parsed);

		assert(ok && parsed.root.(*Parser.Parser_Block).statements.count == 1);
		block_size = parsed.node_pool.memblock_size - parsed.node_pool.bytes_left;
		for prefix_nodes {
			alignment := parsed.node_pool.alignment;
			block_size = (block_size + alignment - 1) & ~(alignment - 1);
			block_size += it;
		}
	}

	for bool.[true, false] {
		reject := it;
		blocks: Pool;
		set_allocators(*blocks, context.allocator);
		defer release(*blocks);

		storage: Pool;
		set_allocators(*storage, context.allocator);
		defer release(*storage);

		probe := Materialisation_Probe.{
			pool = *blocks,
			reject_size = ifx reject
				then block_size
				else 0,
			skip_matches = 1
		};
		node_pool: Pool;
		node_pool.memblock_size = block_size;
		set_allocators(*node_pool, .{proc = probe_materialisation_storage, data = *probe});
		defer release(*node_pool);

		ok, parsed := Parser.parse_file_with_prepared_node_pool(
			source,
			"node_block.jai",
			*node_pool,
			.{proc = pool_allocator_proc, data = *storage}
		);
		defer Parser.release_parser_names(*parsed);
		defer Parser.release_parser_tree(*parsed);

		assert(ok == !reject && probe.rejected == reject);
		assert(parsed.root && parsed.root_scope && !parsed.diagnostics.count, "Node block case %, reject %", label, reject);
		statements := parsed.root.(*Parser.Parser_Block).statements;
		assert(statements.count == (ifx reject then 1 else 2));
		assert(statements[0].kind == .DECLARATION && statements[0].(*Parser.Parser_Declaration).name == "first");
		if check_child_scope {
			assert(parsed.root_scope.children.count == (ifx reject then 0 else 1));
			if ok {
				child := parsed.root_scope.children[0];
				assert(child.parent == parsed.root_scope && child.owner && child.owner.kind == .BLOCK);
			}
		}

		if ok {
			assert(statements[1].kind == last_kind);
			if last_kind == .DIRECTIVE_WILDCARD {
				assert(statements[1].(*Parser.Parser_Directive_Wildcard).index == -1);
			}
		}

		assert(Parser.reconstruct_source(*parsed) == source);
		assert(ifx reject then probe.attempts == 2 else probe.attempts >= 2);
	}

	assert_no_owned_allocations();
	print("X5 later parser declaration node block failure/cleanup/retry (%) \e[92mPASS\e[0m\n", ifx label.count then label else tprint("%", last_kind));
}

test_parser_compound_node_block_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	SIZES :: s64.[
		size_of(Parser.Parser_Ident),
		size_of(Parser.Parser_Ident),
		size_of(Parser.Parser_Compound_Declaration),
		size_of(Parser.Parser_Comma_Separated_Arguments),
		size_of(Parser.Parser_Declaration)
	];
	for SIZES {
		test_parser_later_declaration_node_block_failure(
			"first :: 42;\nleft, right := pair();\n",
			.COMPOUND_DECLARATION,
			tprint("compound node %", it_index + 1),
			([]s64).{data = SIZES.data, count = it_index}
		);
	}
}

test_parser_directive_child_node_block_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	test_parser_later_declaration_node_block_failure(
		"first :: 42;\n#add_context token: string;\n",
		.DIRECTIVE_ADD_CONTEXT,
		"#add_context declaration",
		.[size_of(Parser.Parser_Directive_Add_Context)]
	);

	test_parser_later_declaration_node_block_failure(
		"first :: 42;\n#overlay (value) bits: u64;\n",
		.DIRECTIVE_OVERLAY,
		"#overlay declaration",
		.[size_of(Parser.Parser_Directive_Overlay), size_of(Parser.Parser_Ident)]
	);

	test_parser_later_declaration_node_block_failure(
		"first :: 42;\n#overlay (value) using alias;\n",
		.DIRECTIVE_OVERLAY,
		"#overlay using",
		.[size_of(Parser.Parser_Directive_Overlay), size_of(Parser.Parser_Ident)]
	);

	test_parser_later_declaration_node_block_failure(
		"first :: 42;\n#code local := 1;\n",
		.DIRECTIVE_CODE,
		"#code declaration",
		.[size_of(Parser.Parser_Directive_Code)]
	);
}

test_parser_directive_block_entry_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	Case :: struct {
		source: string;
		kind: type_of(Code_Node.kind);
		label: string;
		prefix_nodes: []s64;
	}
	CASES :: Case.[
		.{"first :: 42;\n#code { local := 1; };\n", .DIRECTIVE_CODE, "#code", .[size_of(Parser.Parser_Directive_Code)]},
		.{"first :: 42;\n#run {}\n", .DIRECTIVE_RUN, "#run", .[size_of(Parser.Parser_Directive_Run)]},
		.{"first :: 42;\n#modify {}\n", .DIRECTIVE_MODIFY, "#modify", .[size_of(Parser.Parser_Directive_Modify)]},
		.{
			"first :: 42;\n#module_parameters {}\n",
			.DIRECTIVE_MODULE_PARAMETERS,
			"#module_parameters",
			.[size_of(Parser.Parser_Directive_Module_Parameters)]
		},
		.{"first :: 42;\n#if true {}\n", .IF, "#if", .[size_of(Parser.Parser_If), size_of(Parser.Parser_Literal)]}
	];
	for fixture: CASES {
		prefix_nodes: [3]s64;
		assert(fixture.prefix_nodes.count < prefix_nodes.count);
		for fixture.prefix_nodes {
			prefix_nodes[it_index] = it;
		}

		prefix_nodes[fixture.prefix_nodes.count] = size_of(Parser.Parser_Lexical_Scope);
		for bool.[false, true] {
			block_node := it;
			test_parser_later_declaration_node_block_failure(
				fixture.source,
				fixture.kind,
				tprint("% block %", fixture.label, ifx block_node then "node" else "scope"),
				([]s64).{data = prefix_nodes.data, count = fixture.prefix_nodes.count + block_node.(s64)},
				check_child_scope = true
			);
		}
	}
}

test_parser_initializer_node_block_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	DECLARATION_SIZE :: size_of(Parser.Parser_Declaration);
	LITERAL_SIZE :: size_of(Parser.Parser_Literal);
	test_parser_later_declaration_node_block_failure(
		"first :: 42;\nsecond :: 43;\n",
		.DECLARATION,
		"initializer literal",
		.[DECLARATION_SIZE]
	);

	test_parser_later_declaration_node_block_failure(
		"first :: 42;\nsecond :: ~43;\n",
		.DECLARATION,
		"initializer unary operator",
		.[DECLARATION_SIZE, LITERAL_SIZE]
	);

	test_parser_later_declaration_node_block_failure(
		"first :: 42;\nsecond :: xx 43;\n",
		.DECLARATION,
		"initializer auto cast",
		.[DECLARATION_SIZE, LITERAL_SIZE]
	);

	test_parser_later_declaration_node_block_failure(
		"first :: 42;\nsecond :: 43 + 44;\n",
		.DECLARATION,
		"initializer binary operator",
		.[DECLARATION_SIZE, LITERAL_SIZE, LITERAL_SIZE]
	);
}

test_parser_directive_call_node_block_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	IDENT_SIZE :: size_of(Parser.Parser_Ident);
	test_parser_later_declaration_node_block_failure("first :: 42;\n#procedure_of_call target();\n", .PROCEDURE_CALL, "call callee");
	test_parser_later_declaration_node_block_failure(
		"first :: 42;\n#procedure_of_call target();\n",
		.PROCEDURE_CALL,
		"call node",
		.[IDENT_SIZE]
	);

	test_parser_later_declaration_node_block_failure(
		"first :: 42;\n#procedure_of_call target(value = 1);\n",
		.PROCEDURE_CALL,
		"call argument name",
		.[IDENT_SIZE]
	);

	test_parser_later_declaration_node_block_failure(
		"first :: 42;\n#procedure_of_call target(,, arena);\n",
		.PROCEDURE_CALL,
		"call context modification",
		.[IDENT_SIZE]
	);

	test_parser_later_declaration_node_block_failure(
		"first :: 42;\n#import \"Basic\"();\n",
		.DIRECTIVE_IMPORT,
		"import module parameter call",
		.[size_of(Parser.Parser_Directive_Import)]
	);
}

test_parser_primary_postfix_node_block_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	DECL :: size_of(Parser.Parser_Declaration);
	IDENT :: size_of(Parser.Parser_Ident);
	LITERAL :: size_of(Parser.Parser_Literal);
	POINTER_INFO :: size_of(Code_Pointer_Literal_Info);
	TYPE_INST :: size_of(Parser.Parser_Type_Instantiation);
	test_parser_later_declaration_node_block_failure("first :: 42;\nsecond :: \"text\";\n", .DECLARATION, "primary string", .[DECL]);
	test_parser_later_declaration_node_block_failure("first :: 42;\nsecond :: true;\n", .DECLARATION, "primary boolean", .[DECL]);
	test_parser_later_declaration_node_block_failure("first :: 42;\nsecond :: null;\n", .DECLARATION, "primary null info", .[DECL]);
	test_parser_later_declaration_node_block_failure("first :: 42;\nsecond :: null;\n", .DECLARATION, "primary null literal", .[DECL, POINTER_INFO]);
	test_parser_later_declaration_node_block_failure("first :: 42;\nsecond :: context;\n", .DECLARATION, "primary context", .[DECL]);
	test_parser_later_declaration_node_block_failure("first :: 42;\nsecond :: items[0];\n", .DECLARATION, "postfix index", .[DECL, IDENT, LITERAL]);
	test_parser_later_declaration_node_block_failure("first :: 42;\nsecond :: pointer.*;\n", .DECLARATION, "postfix dereference", .[DECL, IDENT]);
	test_parser_later_declaration_node_block_failure("first :: 42;\nsecond :: item.field;\n", .DECLARATION, "postfix member", .[DECL, IDENT, IDENT]);
	test_parser_later_declaration_node_block_failure("first :: 42;\nsecond :: item.(s64);\n", .DECLARATION, "postfix cast", .[DECL, IDENT, IDENT, TYPE_INST]);
}

test_parser_aggregate_literal_node_block_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	DECL :: size_of(Parser.Parser_Declaration);
	IDENT :: size_of(Parser.Parser_Ident);
	LITERAL :: size_of(Parser.Parser_Literal);
	ARRAY_INFO :: size_of(Parser.Parser_Array_Literal_Info);
	STRUCT_INFO :: size_of(Parser.Parser_Struct_Literal_Info);
	ARRAY_SOURCE :: "first :: 42;\nsecond :: s64.[1];\n";
	STRUCT_SOURCE :: "first :: 42;\nsecond :: T.{};\n";
	test_parser_later_declaration_node_block_failure(ARRAY_SOURCE, .DECLARATION, "array literal", .[DECL, IDENT, LITERAL]);
	test_parser_later_declaration_node_block_failure(ARRAY_SOURCE, .DECLARATION, "array info", .[DECL, IDENT, LITERAL, LITERAL]);
	test_parser_later_declaration_node_block_failure(ARRAY_SOURCE, .DECLARATION, "array element type", .[DECL, IDENT, LITERAL, LITERAL, ARRAY_INFO]);
	test_parser_later_declaration_node_block_failure(STRUCT_SOURCE, .DECLARATION, "struct info", .[DECL, IDENT, LITERAL]);
	test_parser_later_declaration_node_block_failure(STRUCT_SOURCE, .DECLARATION, "struct literal type", .[DECL, IDENT, LITERAL, STRUCT_INFO]);
}

test_parser_type_node_block_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	DECL :: size_of(Parser.Parser_Declaration);
	IDENT :: size_of(Parser.Parser_Ident);
	TYPE_INST :: size_of(Parser.Parser_Type_Instantiation);
	test_parser_later_declaration_node_block_failure("first :: 42;\nsecond: s64;\n", .DECLARATION, "type expression", .[DECL]);
	test_parser_later_declaration_node_block_failure("first :: 42;\nsecond: s64;\n", .DECLARATION, "type wrapper", .[DECL, IDENT]);
	test_parser_later_declaration_node_block_failure("first :: 42;\nsecond: *s64;\n", .DECLARATION, "type pointer", .[DECL, IDENT, TYPE_INST]);
	test_parser_later_declaration_node_block_failure("first :: 42;\nsecond: [4]s64;\n", .DECLARATION, "type array", .[DECL]);
	test_parser_later_declaration_node_block_failure("first :: 42;\nsecond: [4]s64;\n", .DECLARATION, "type dimension", .[DECL, TYPE_INST]);
}

test_parser_procedure_header_node_block_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	DECL :: size_of(Parser.Parser_Declaration);
	SCOPE :: size_of(Parser.Parser_Lexical_Scope);
	HEADER :: size_of(Parser.Parser_Procedure_Header);
	SOURCE :: "first :: 42;\nsecond :: (value: s64) -> s64;\n";
	test_parser_later_declaration_node_block_failure(SOURCE, .DECLARATION, "procedure scope", .[DECL]);
	test_parser_later_declaration_node_block_failure(SOURCE, .DECLARATION, "procedure header", .[DECL, SCOPE]);
	test_parser_later_declaration_node_block_failure(SOURCE, .DECLARATION, "procedure parameter", .[DECL, SCOPE, HEADER]);
	BODY :: size_of(Parser.Parser_Procedure_Body);
	BODY_SOURCE :: "first :: 42;\nsecond :: () {}\n";
	test_parser_later_declaration_node_block_failure(BODY_SOURCE, .DECLARATION, "procedure body", .[DECL, SCOPE, HEADER]);
	test_parser_later_declaration_node_block_failure(BODY_SOURCE, .DECLARATION, "procedure body scope", .[DECL, SCOPE, HEADER, BODY]);
	test_parser_later_declaration_node_block_failure(BODY_SOURCE, .DECLARATION, "procedure body block", .[DECL, SCOPE, HEADER, BODY, SCOPE]);
}

test_parser_aggregate_definition_node_block_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	DECL :: size_of(Parser.Parser_Declaration);
	SCOPE :: size_of(Parser.Parser_Lexical_Scope);
	STRUCT :: size_of(Parser.Parser_Struct);
	ENUM :: size_of(Parser.Parser_Enum);
	BLOCK :: size_of(Parser.Parser_Block);
	STRUCT_SOURCE :: "first :: 42;\nsecond :: struct { field: s64; }\n";
	ENUM_SOURCE :: "first :: 42;\nsecond :: enum { Member; }\n";
	test_parser_later_declaration_node_block_failure(STRUCT_SOURCE, .DECLARATION, "aggregate scope", .[DECL]);
	test_parser_later_declaration_node_block_failure(STRUCT_SOURCE, .DECLARATION, "aggregate struct", .[DECL, SCOPE]);
	test_parser_later_declaration_node_block_failure(STRUCT_SOURCE, .DECLARATION, "aggregate member scope", .[DECL, SCOPE, STRUCT]);
	test_parser_later_declaration_node_block_failure(STRUCT_SOURCE, .DECLARATION, "aggregate member block", .[DECL, SCOPE, STRUCT, SCOPE]);
	test_parser_later_declaration_node_block_failure(STRUCT_SOURCE, .DECLARATION, "aggregate member declaration", .[DECL, SCOPE, STRUCT, SCOPE, BLOCK]);
	test_parser_later_declaration_node_block_failure(ENUM_SOURCE, .DECLARATION, "aggregate enum", .[DECL, SCOPE]);
	test_parser_later_declaration_node_block_failure(ENUM_SOURCE, .DECLARATION, "aggregate enum member", .[DECL, SCOPE, ENUM, SCOPE, BLOCK]);
}

test_parser_statement_node_block_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	DECL :: size_of(Parser.Parser_Declaration);
	SCOPE :: size_of(Parser.Parser_Lexical_Scope);
	HEADER :: size_of(Parser.Parser_Procedure_Header);
	BODY :: size_of(Parser.Parser_Procedure_Body);
	BLOCK :: size_of(Parser.Parser_Block);
	IF_NODE :: size_of(Parser.Parser_If);
	LITERAL :: size_of(Parser.Parser_Literal);
	RET :: size_of(Parser.Parser_Return);
	FOR_NODE :: size_of(Parser.Parser_For);
	IDENT :: size_of(Parser.Parser_Ident);
	CASE_NODE :: size_of(Parser.Parser_Case);
	RETURN_SOURCE :: "first :: 42;\nsecond :: () { if true then return; }\n";
	FOR_SOURCE :: "first :: 42;\nsecond :: () { for value, index: 0..1 {} }\n";
	SWITCH_SOURCE :: "first :: 42;\nsecond :: () { if 1 == { case 1; return; } }\n";
	test_parser_later_declaration_node_block_failure(RETURN_SOURCE, .DECLARATION, "statement if", .[DECL, SCOPE, HEADER, BODY, SCOPE, BLOCK]);
	test_parser_later_declaration_node_block_failure(RETURN_SOURCE, .DECLARATION, "statement return", .[DECL, SCOPE, HEADER, BODY, SCOPE, BLOCK, IF_NODE, LITERAL]);
	test_parser_later_declaration_node_block_failure(RETURN_SOURCE, .DECLARATION, "statement singleton", .[DECL, SCOPE, HEADER, BODY, SCOPE, BLOCK, IF_NODE, LITERAL, RET]);
	test_parser_later_declaration_node_block_failure(FOR_SOURCE, .DECLARATION, "statement for", .[DECL, SCOPE, HEADER, BODY, SCOPE, BLOCK]);
	test_parser_later_declaration_node_block_failure(FOR_SOURCE, .DECLARATION, "statement for index", .[DECL, SCOPE, HEADER, BODY, SCOPE, BLOCK, FOR_NODE, IDENT]);
	test_parser_later_declaration_node_block_failure(SWITCH_SOURCE, .DECLARATION, "statement case", .[DECL, SCOPE, HEADER, BODY, SCOPE, BLOCK, IF_NODE, LITERAL, SCOPE, BLOCK]);
	test_parser_later_declaration_node_block_failure(
		SWITCH_SOURCE,
		.DECLARATION,
		"statement case body",
		.[DECL, SCOPE, HEADER, BODY, SCOPE, BLOCK, IF_NODE, LITERAL, SCOPE, BLOCK, CASE_NODE, LITERAL, SCOPE]
	);
}

test_parser_assembly_and_expression_node_block_failures :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	DECL :: size_of(Parser.Parser_Declaration);
	SCOPE :: size_of(Parser.Parser_Lexical_Scope);
	HEADER :: size_of(Parser.Parser_Procedure_Header);
	BODY :: size_of(Parser.Parser_Procedure_Body);
	BLOCK :: size_of(Parser.Parser_Block);
	ASM :: size_of(Parser.Parser_Asm);
	STATEMENT :: size_of(Parser.Parser_Asm_Statement);
	INSTRUCTION :: size_of(Parser.Parser_Asm_Instruction);
	IDENT :: size_of(Parser.Parser_Ident);
	RUN :: size_of(Parser.Parser_Directive_Run);
	ASM_SOURCE :: "first :: 42;\nsecond :: () { #asm { mov dst, 1; } }\n";
	ARROW_SOURCE :: "first :: 42;\nsecond :: #run -> s64 { return 1; };\n";
	test_parser_later_declaration_node_block_failure(
		ASM_SOURCE,
		.DECLARATION,
		"assembly statement",
		.[DECL, SCOPE, HEADER, BODY, SCOPE, BLOCK, ASM]
	);

	test_parser_later_declaration_node_block_failure(
		ASM_SOURCE,
		.DECLARATION,
		"assembly operand",
		.[DECL, SCOPE, HEADER, BODY, SCOPE, BLOCK, ASM, STATEMENT, INSTRUCTION, IDENT]
	);

	test_parser_later_declaration_node_block_failure(
		ARROW_SOURCE,
		.DECLARATION,
		"arrow header",
		.[DECL, RUN, SCOPE]
	);

	test_parser_later_declaration_node_block_failure(
		"first :: 42;\n#procedure_of_call target(value = 1);\n",
		.PROCEDURE_CALL,
		"call argument expression",
		.[IDENT, IDENT]
	);
}

test_parser_owner_allocation_sweep :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	push_allocator(spy_allocate, *allocation_ledger);
	DECLARATION :: "main :: () { if 1 == { case 1; return; } #asm { mov dst, 1; } }\n";
	DECLARATION_COUNT :: 8;
	FILENAME :: "parser_allocation_sweep.jai";
	source_bytes: [DECLARATION.count * DECLARATION_COUNT]u8;
	for 0..DECLARATION_COUNT - 1 {
		memcpy(source_bytes.data + it * DECLARATION.count, DECLARATION.data, DECLARATION.count);
	}

	source: string = xx source_bytes;
	before := allocation_ledger.allocation_attempts;
	owner := Service.try_own_parse(source, FILENAME);
	assert(owner && owner.parsed.status == .COMPLETE);
	allocation_count := allocation_ledger.allocation_attempts - before;
	assert(allocation_count > 5 && owner.backing);
	Service.release_owned_syntax(owner);
	assert_no_owned_allocations();

	for ordinal: 1..allocation_count {
		allocation_ledger.fail_allocation_at = allocation_ledger.allocation_attempts + ordinal;
		owner = Service.try_own_parse(source, FILENAME);
		assert(!owner && allocation_ledger.allocation_attempts >= allocation_ledger.fail_allocation_at, "Allocation % of %", ordinal, allocation_count);
		allocation_ledger.fail_allocation_at = 0;
		assert_no_owned_allocations();
	}

	owner = Service.try_own_parse(source, FILENAME);
	assert(owner && owner.parsed.status == .COMPLETE);
	assert(owner.parsed.root.(*Parser.Parser_Block).statements.count == DECLARATION_COUNT);
	assert(owner.source == source && owner.filename == FILENAME);
	Service.release_owned_syntax(owner);
	assert_no_owned_allocations();
	print("X5 parser owner allocation sweep (% allocations) failure/cleanup/retry \e[92mPASS\e[0m\n", allocation_count);
}

test_worker_later_node_block_failure :: () {
	Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);
	STATEMENT :: "#placeholder entry;\n";
	COUNT :: POOL_BUCKET_SIZE_DEFAULT / size_of(Parser.Parser_Placeholder) + 1;
	source := alloc_string(COUNT * STATEMENT.count);
	defer free(source);

	for 0..COUNT-1 {
		memcpy(source.data + it * STATEMENT.count, STATEMENT.data, STATEMENT.count);
	}

	failure_ordinal: s64;
	for bool.[false, true] {
		reject := it;
		fixture := open("X5-worker-later-node-block");
		session := fixture.session;
		probe: Node_Block_Probe;
		before: s64;
		Service.arm_pause(session, .SELECTED);
		Service.arm_pause(session, .PUBLICATION);
		ticket := submit(fixture, source);
		assert(Service.await_pause(session, .SELECTED));
		Service.with_lock(
			*allocation_ledger.gate,
			#code {
				before = allocation_ledger.allocation_attempts;
				if reject {
					allocation_ledger.fail_allocation_at = before + failure_ordinal;
				} else {
					allocation_ledger.node_block_probe = *probe;
				}
			}
		);

		Service.resume_pause(session, .SELECTED);
		assert(Service.await_pause(session, .PUBLICATION));
		Service.with_lock(
			*allocation_ledger.gate,
			#code {
				allocation_ledger.node_block_probe = null;
				if reject {
					assert(allocation_ledger.allocation_attempts == before + failure_ordinal);
					allocation_ledger.fail_allocation_at = 0;
				}
			}
		);

		mailbox := Service.last_mailbox(session);
		assert(mailbox.ok == !reject && mailbox.syntax.count == 1);
		owner := mailbox.syntax[0].owner;
		if reject {
			assert(!owner);
		} else {
			assert(!!owner);
			pool := *owner.parsed.node_pool;
			later_block := pool.used_memblocks;
			assert(later_block && later_block != pool.first_used_memblock && later_block.next == pool.first_used_memblock);
			for 0..probe.count-1 {
				entry := probe.entries[it];
				if entry.memory.(*u8) + size_of(Service.Owned_Allocation) == later_block.(*u8) {
					failure_ordinal = entry.ordinal - before;
					break;
				}
			}

			assert(failure_ordinal > 6);
		}

		Service.resume_pause(session, .PUBLICATION);
		if reject {
			observation := await(fixture, ticket);
			assert(observation.update.kind == .FAILED && !observation.update.world_identity.count);
			assert(observation.update.failure.stage == .PARSER && observation.update.failure.code == .RESOURCE_LIMIT);
			Service.free_observation(*observation);
			release(fixture, ticket);
			ticket = submit(fixture, source);
		}

		world := world_of(fixture, ticket);
		release(fixture, world);
		release(fixture, ticket);
		close(fixture);
		assert_no_owned_allocations();
	}

	print("X5 worker later parser node block rejection/no publication/cleanup/retry \e[92mPASS\e[0m\n");
}

test_worker_syntax_backing_failure :: (failure_ordinal: s64) {
	fixture := open(tprint("X5-worker-syntax-backing-%", failure_ordinal));
	session := fixture.session;
	Service.arm_pause(session, .SELECTED);
	Service.arm_pause(session, .PUBLICATION);
	ticket := submit(fixture, "answer :: 42;");
	assert(Service.await_pause(session, .SELECTED));
	Service.with_lock(
		*allocation_ledger.gate,
		#code {
			allocation_ledger.fail_allocation_at = allocation_ledger.allocation_attempts + failure_ordinal;
		}
	);

	Service.resume_pause(session, .SELECTED);
	assert(Service.await_pause(session, .PUBLICATION));
	Service.with_lock(
		*allocation_ledger.gate,
		#code {
			assert(allocation_ledger.allocation_attempts == allocation_ledger.fail_allocation_at);
			allocation_ledger.fail_allocation_at = 0;
		}
	);

	mailbox := Service.last_mailbox(session);
	assert(!mailbox.ok);
	if failure_ordinal > 1 {
		assert(mailbox.syntax.count == 1 && !mailbox.syntax[0].owner);
	} else {
		assert(!mailbox.syntax.count && !mailbox.syntax.data);
	}

	Service.resume_pause(session, .PUBLICATION);

	observation := await(fixture, ticket);
	assert(observation.update.kind == .FAILED && !observation.update.world_identity.count);
	assert(observation.update.failure.stage == .PARSER && observation.update.failure.code == .RESOURCE_LIMIT);
	Service.free_observation(*observation);
	release(fixture, ticket);

	retry := submit(fixture, "answer :: 43;");
	world := world_of(fixture, retry);
	release(fixture, world);
	release(fixture, retry);
	close(fixture);
	print("X5 worker syntax backing failure/recovery (allocation = %) \e[92mPASS\e[0m\n", failure_ordinal);
}

test_analysis_ticket_checks :: () {
	test_analysis_candidate_snapshot();
	for bool.[false, true] {
		direct := it;
		for Source_Candidate_Join_Race.[.NONE, .OPERATIONS_CAPACITY, .READY_CAPACITY, .PUBLISHED] {
			test_analysis_candidate_join(direct = direct, race = it);
			if it != .NONE {
				test_analysis_candidate_join(direct = direct, race = it, combined = true);
			}
		}

		test_analysis_candidate_join(direct = direct, combined = true);
		test_analysis_candidate_join(direct = direct, combined = true, receipt = true);
		for Output_Action.[.REJECT_ACTIVE_RELEASE, .TAKE_RETAIN_CAPACITY, .TAKE_OPERATION_CAPACITY, .EXHAUST_OPERATION_COUNTER, .EXHAUST_WORLD_COUNTER] {
			test_analysis_candidate_join(direct = direct, combined = true, callback = it);
		}
	}

	for 0..2 {
		control := it;
		for bool.[false, true] {
			if control == 2 && it {
				continue;
			}


			test_analysis_candidate_cleanup(direct = it, control = control);
			test_analysis_world_cleanup(direct = it, control = control);
			test_analysis_world_cleanup(direct = it, control = control, task = true);
			test_analysis_world_cleanup(direct = it, control = control, combined = true);
			cleanup_direct := it;
			for Source_Candidate_Join_Cleanup.[
				.REPLACED_OPERATIONS,
				.REPLACED_READY,
				.UNUSED_OPERATIONS,
				.UNUSED_READY,
				.PARTIAL_OPERATIONS,
				.RETRY_OPERATIONS,
				.RETRY_READY,
				.PUBLISHED_OPERATIONS,
				.PUBLISHED_READY
			] {
				test_analysis_candidate_join(direct = cleanup_direct, cleanup = it, control = control);
				test_analysis_candidate_join(direct = cleanup_direct, cleanup = it, control = control, combined = true);
			}
		}
	}

	test_analysis_ticket_backing_failures();
	test_analysis_ticket_backing_failures(direct = true);
	for bool.[false, true] {
		test_analysis_ticket_backing_failures(direct = it, update = true);
		test_analysis_ticket_backing_failures(direct = it, update = true, paired = true);
		test_analysis_ticket_backing_failures(direct = it, list = true);
		test_analysis_ticket_backing_failures(direct = it, capture = true);
		test_analysis_ticket_backing_failures(direct = it, capture = true, paired = true);
		test_analysis_ticket_backing_failures(direct = it, world = true, paired = true);
		test_analysis_ticket_backing_failures(direct = it, world = true, paired = true, retry = true);
		test_analysis_ticket_backing_failures(direct = it, task = true, paired = true);
		test_analysis_ticket_backing_failures(direct = it, task = true, paired = true, retry = true);
		test_analysis_ticket_backing_failures(direct = it, task = true, paired = true, retry = true, ready_retry = true);
		test_analysis_ticket_backing_failures(direct = it, combined = true);
		test_analysis_ticket_backing_failures(direct = it, combined = true, paired = true);
		test_analysis_ticket_backing_failures(direct = it, combined = true, receipt = true);
		test_analysis_ticket_backing_failures(direct = it, combined = true, paired = true, receipt = true);
		test_analysis_ticket_backing_failures(direct = it, combined = true, fresh = true);
		test_analysis_ticket_backing_failures(direct = it, combined = true, fresh = true, receipt = true);
	}

	test_analysis_ticket_backing_interleavings();
	test_analysis_ticket_backing_interleavings(direct = true);
	for bool.[false, true] {
		test_analysis_ticket_backing_interleavings(direct = it, update = true);
		test_analysis_ticket_backing_interleavings(direct = it, list = true);
		test_analysis_ticket_backing_interleavings(direct = it, capture = true);
		test_analysis_ticket_backing_interleavings(direct = it, world = true);
		test_analysis_ticket_backing_interleavings(direct = it, task = true);
		test_analysis_ticket_backing_interleavings(direct = it, combined = true);
	}

	test_analysis_ticket_backing_limits();
	test_analysis_ticket_backing_limits(counter = true);
	test_analysis_ticket_backing_limits(counter = true, exhausted = true);
	test_analysis_ticket_backing_limits(counter = true, world = true);
	test_analysis_ticket_backing_limits(counter = true, world = true, exhausted = true);
	test_analysis_ticket_backing_limits(counter = true, world = true, exhausted = true, join = true);
	test_analysis_receipt_failures();
}

test_analysis_receipt_interleaving_checks :: () {
	test_analysis_receipt_interleavings();
	test_analysis_receipt_interleavings(direct = true);
	test_analysis_receipt_interleavings(negative_control = true);
	test_analysis_receipt_interleavings(direct = true, negative_control = true);
}

main :: () {
	init(*allocation_ledger.gate);
	allocation_ledger.delegate = context.default_allocator;
	Service.service_test_allocator = .{proc = spy_allocate, data = *allocation_ledger};
	#if ANALYSIS_TICKET_ONLY {
		test_analysis_ticket_checks();
		test_analysis_receipt_interleaving_checks();
		assert_no_owned_allocations();
		deinit(*allocation_ledger.sizes);
		destroy(*allocation_ledger.gate);
		print("Service analysis ticket checks \e[92mPASS\e[0m.\n");
	} else #if BATCH_POOL_ONLY {
		test_source_batch_pool_checks();

		assert_no_owned_allocations();

		deinit(*allocation_ledger.sizes);
		destroy(*allocation_ledger.gate);

		print("Service batch Pool checks .\e[92mPASS\e[0m.\n");
	} else #if QUERY_OPERATION_ONLY {
		test_query_operation_checks();
		test_waiter_backing_interleavings(.WORLD);
		assert_no_owned_allocations();
		deinit(*allocation_ledger.sizes);
		destroy(*allocation_ledger.gate);
		print("Service query operation checks \e[92mPASS\e[0m.\n");
	} else {
		test_registration_and_wait();
		test_cancel_and_completion();
		test_retirement_while_waiting();
		test_retirement_while_waiting(negative_control = true);
		test_reentrant_dispatch();
		test_reentrant_dispatch(negative_control = true);
		test_pressure_and_reserved_shutdown();
		test_combined_retirement_at_capacity();
		test_terminal_owner_frees();
		test_terminal_owner_frees(shutdown_overlap = true);
		test_terminal_owner_frees(retirement_overlap = true);
		test_historical_world_owner_frees();
		test_historical_world_owner_frees(shutdown_overlap = true);
		test_historical_world_owner_frees(retirement_overlap = true);
		test_historical_world_owner_frees(source_backing = true);
		test_historical_world_owner_frees(shutdown_overlap = true, source_backing = true);
		test_historical_world_owner_frees(retirement_overlap = true, source_backing = true);
		test_historical_world_owner_frees(source_backing = true, source_revision = true);
		test_historical_world_owner_frees(shutdown_overlap = true, source_backing = true, source_revision = true);
		test_historical_world_owner_frees(retirement_overlap = true, source_backing = true, source_revision = true);
		test_historical_world_owner_frees(parsed_backing = true);
		test_historical_world_owner_frees(shutdown_overlap = true, parsed_backing = true);
		test_historical_world_owner_frees(retirement_overlap = true, parsed_backing = true);
		test_historical_world_owner_frees(snapshot_backing = true);
		test_historical_world_owner_frees(shutdown_overlap = true, snapshot_backing = true);
		test_historical_world_owner_frees(retirement_overlap = true, snapshot_backing = true);
		test_historical_world_owner_frees(auxiliary_backing = true);
		test_historical_world_owner_frees(shutdown_overlap = true, auxiliary_backing = true);
		test_historical_world_owner_frees(retirement_overlap = true, auxiliary_backing = true);
		test_historical_world_owner_frees(diagnostic_backing = true);
		test_historical_world_owner_frees(shutdown_overlap = true, diagnostic_backing = true);
		test_historical_world_owner_frees(retirement_overlap = true, diagnostic_backing = true);
		test_historical_world_owner_frees(recovery_backing = true);
		test_historical_world_owner_frees(shutdown_overlap = true, recovery_backing = true);
		test_historical_world_owner_frees(retirement_overlap = true, recovery_backing = true);
		test_drain_allocation_failures();
		test_drain_allocation_failures(owner_snapshot = true);
		test_drain_output_interleavings();
		test_drain_output_interleavings(direct = true);
		test_drain_owner_interleavings();
		test_drain_owner_interleavings(negative_control = true);
		test_drain_owner_interleavings(reject = true);
		test_observer_output_failures();
		test_ticket_observation_without_owner_copy();
		test_observer_output_retirement();
		test_nested_waiter_output_retirement();
		test_observer_output_retirement(direct = true);
		test_drain_output_negative_controls();
		test_acquisition_output_failures();
		test_acquisition_output_retirement();
		test_acquisition_output_retirement(direct = true);
		test_cancellation_output_winners();
		test_cancellation_output_winners(direct = true);
		test_cancellation_output_negative_control();
		test_cancellation_retry_output_failures();
		test_cancellation_retry_output_failures(direct = true);
		test_description_output_failures();
		test_description_output_interleavings();
		test_description_output_interleavings(direct = true);
		test_description_owner_interleavings();
		test_description_owner_interleavings(negative_control = true);
		test_description_owner_interleavings(reject = true);
		test_description_retirement_negative_control();
		test_directory_backing();
		test_directory_retirement_reentry();
		test_directory_retirement_reentry(direct = true);
		test_directory_retirement_reentry(negative_control = true);
		test_directory_retirement_reentry(direct = true, negative_control = true);
		test_directory_retirement_reentry(target = .SESSION);
		test_directory_retirement_reentry(direct = true, target = .SESSION);
		test_directory_retirement_reentry(target = .HEAP_SWEEP);
		test_directory_retirement_reentry(direct = true, target = .HEAP_SWEEP);
		test_directory_retirement_reentry(negative_control = true, target = .SESSION);
		test_directory_retirement_reentry(direct = true, negative_control = true, target = .SESSION);
		test_directory_retirement_reentry(negative_control = true, target = .HEAP_SWEEP);
		test_directory_retirement_reentry(direct = true, negative_control = true, target = .HEAP_SWEEP);
		test_directory_allocation_failures();
		test_session_record_allocation_interleavings();
		test_session_record_allocation_interleavings(worker_scratch = true);
		   for 2..8 {
			   test_session_record_allocation_interleavings(private_allocation_at = it);
		   }
		test_directory_allocation_interleavings();
		test_directory_allocation_interleavings(direct = true);
		test_source_receipt_failures();
		test_source_registration_failures();
		test_source_registration_interleavings();
		test_source_registration_interleavings(direct = true);
		test_source_registration_interleavings(negative_control = true);
		test_source_registration_interleavings(direct = true, negative_control = true);
		test_source_registration_receipt_retry();
		test_source_registration_receipt_retry(direct = true);
		test_source_registration_failure_control();
		test_source_registration_failures(update = true);
		test_source_registration_failure_control(update = true);
		test_source_registration_failures(list = true);
		test_source_registration_failures(provider = true);
		test_source_registration_failures(arrays = true);
		test_source_registration_failures(states = true);
		test_source_registration_failures(revisions = true);

		test_source_batch_pool_checks();

		test_source_registration_failure_control(states = true);
		test_source_registration_failure_control(revisions = true);
		test_source_provider_arrays_refresh(states = true);
		test_source_provider_arrays_refresh(direct = true, states = true);
		test_source_provider_arrays_refresh(empty = true, states = true);
		test_source_provider_revisions_empty();
		test_source_provider_revisions_empty(empty_provider = true);
		test_source_provider_revisions_refresh();
		test_source_provider_revisions_refresh(direct = true);
		test_source_provider_revisions_refresh(surplus = true);
		test_source_provider_revisions_refresh(direct = true, surplus = true);
		for 1..2 {
			test_source_registration_interleavings(states = true, multiple = true, job_at = it);
			test_source_registration_interleavings(direct = true, states = true, multiple = true, job_at = it);
			test_source_registration_interleavings(negative_control = true, states = true, multiple = true, job_at = it);
			test_source_registration_interleavings(direct = true, negative_control = true, states = true, multiple = true, job_at = it);
		}

		test_source_registration_interleavings(states = true);
		test_source_registration_interleavings(direct = true, states = true);
		test_source_registration_interleavings(negative_control = true, states = true);
		test_source_registration_interleavings(direct = true, negative_control = true, states = true);
		test_source_registration_interleavings(states = true, cleanup = true);
		test_source_registration_interleavings(direct = true, states = true, cleanup = true);
		test_source_registration_interleavings(negative_control = true, states = true, cleanup = true);
		test_source_registration_interleavings(direct = true, negative_control = true, states = true, cleanup = true);
		for 1..2 {
			test_source_registration_interleavings(revisions = true, multiple = true, job_at = it);
			test_source_registration_interleavings(direct = true, revisions = true, multiple = true, job_at = it);
			test_source_registration_interleavings(negative_control = true, revisions = true, multiple = true, job_at = it);
			test_source_registration_interleavings(direct = true, negative_control = true, revisions = true, multiple = true, job_at = it);
		}

		test_source_registration_interleavings(revisions = true);
		test_source_registration_interleavings(direct = true, revisions = true);
		test_source_registration_interleavings(negative_control = true, revisions = true);
		test_source_registration_interleavings(direct = true, negative_control = true, revisions = true);
		test_source_registration_interleavings(revisions = true, cleanup = true);
		test_source_registration_interleavings(direct = true, revisions = true, cleanup = true);
		test_source_registration_interleavings(negative_control = true, revisions = true, cleanup = true);
		test_source_registration_interleavings(direct = true, negative_control = true, revisions = true, cleanup = true);
		test_source_registration_receipt_retry(states = true);
		test_source_registration_receipt_retry(direct = true, states = true);
		test_source_registration_receipt_retry(list = true, states = true);
		test_source_registration_receipt_retry(direct = true, list = true, states = true);
		test_source_registration_receipt_retry(revisions = true);
		test_source_registration_receipt_retry(direct = true, revisions = true);
		test_source_registration_receipt_retry(list = true, revisions = true);
		test_source_registration_receipt_retry(direct = true, list = true, revisions = true);
		test_source_registration_receipt_retry(revisions = true, reject_receipt = true);
		test_source_registration_failure_control(arrays = true);
		test_source_provider_arrays_refresh();
		test_source_provider_arrays_refresh(direct = true);
		test_source_provider_arrays_refresh(empty = true);
		for 1..2 {
			test_source_registration_interleavings(arrays = true, job_at = it);
			test_source_registration_interleavings(direct = true, arrays = true, job_at = it);
			test_source_registration_interleavings(negative_control = true, arrays = true, job_at = it);
			test_source_registration_interleavings(direct = true, negative_control = true, arrays = true, job_at = it);
		}

		test_source_registration_interleavings(arrays = true, cleanup = true);
		test_source_registration_interleavings(direct = true, arrays = true, cleanup = true);
		test_source_registration_interleavings(negative_control = true, arrays = true, cleanup = true);
		test_source_registration_interleavings(direct = true, negative_control = true, arrays = true, cleanup = true);
		test_source_registration_receipt_retry(arrays = true);
		test_source_registration_receipt_retry(direct = true, arrays = true);
		test_source_registration_receipt_retry(list = true, arrays = true);
		test_source_registration_receipt_retry(direct = true, list = true, arrays = true);
		test_source_registration_failure_control(provider = true);
		test_source_registration_interleavings(provider = true);
		test_source_registration_interleavings(direct = true, provider = true);
		test_source_registration_interleavings(negative_control = true, provider = true);
		test_source_registration_interleavings(direct = true, negative_control = true, provider = true);
		test_source_registration_receipt_retry(provider = true);
		test_source_registration_receipt_retry(direct = true, provider = true);
		test_source_registration_receipt_retry(list = true, provider = true);
		test_source_registration_receipt_retry(direct = true, list = true, provider = true);
		test_source_registration_failure_control(list = true);
		test_source_registration_interleavings(list = true);
		test_source_registration_interleavings(direct = true, list = true);
		test_source_registration_interleavings(negative_control = true, list = true);
		test_source_registration_interleavings(direct = true, negative_control = true, list = true);
		test_source_registration_interleavings(list = true, cleanup = true);
		test_source_registration_interleavings(direct = true, list = true, cleanup = true);
		test_source_registration_interleavings(negative_control = true, list = true, cleanup = true);
		test_source_registration_interleavings(direct = true, negative_control = true, list = true, cleanup = true);
		test_source_registration_receipt_retry(list = true);
		test_source_registration_receipt_retry(direct = true, list = true);
		for s64.[1, 2, 3] {
			test_source_registration_interleavings(update = true, job_at = it);
			test_source_registration_interleavings(direct = true, update = true, job_at = it);
		}

		test_source_update_counter();
		test_source_update_counter(last_token = true);
		test_source_update_counter(late = true);
		test_source_update_counter(late = true, direct = true);
		test_source_receipt_interleavings();
		test_source_receipt_interleavings(direct = true);
		test_open_output_failures();
		test_open_argument_failures();
		test_open_context_failures();
		test_open_context_interleavings();
		test_open_context_interleavings(direct = true);
		test_shutdown_reserve_failures();
		test_repeated_shutdown_failures();
		test_query_operation_checks();
		test_waiter_backing_failures(.TICKET);
		test_waiter_backing_failures(.WORLD);
		test_world_registration_failures();
		test_world_registration_quota();
		test_world_registration_interleavings();
		test_world_registration_interleavings(direct = true);
		test_world_registration_interleavings(negative_control = true);
		test_world_registration_interleavings(direct = true, negative_control = true);
		test_world_registration_failure_control();
		test_retain_backing_failures(.RESULT, acquisition = true);
		test_result_registration_quota_and_control();
		test_result_registration_quota_and_control(negative_control = true);
		test_result_registration_interleavings();
		test_result_registration_interleavings(direct = true);
		test_result_registration_interleavings(negative_control = true);
		test_result_registration_interleavings(direct = true, negative_control = true);
		test_immediate_result_failures();
		test_immediate_result_limits();
		test_immediate_result_interleavings();
		test_immediate_result_interleavings(direct = true);
		test_immediate_result_interleavings(negative_control = true);
		test_immediate_result_interleavings(direct = true, negative_control = true);
		test_immediate_result_failure_control();
		test_immediate_result_last_token();
		test_waiter_backing_quota(.TICKET);
		test_waiter_backing_quota(.WORLD);
		test_waiter_backing_interleavings(.TICKET);
		test_waiter_backing_interleavings(.TICKET, direct = true);
		test_waiter_backing_interleavings(.WORLD);
		test_waiter_backing_interleavings(.WORLD, direct = true);
		for Waiter_Charge_Order.[.PENDING, .TERMINAL] {
			test_waiter_backing_interleavings(.WORLD, charge_order = it);
			test_waiter_backing_interleavings(.WORLD, direct = true, charge_order = it);
		}

		test_waiter_backing_interleavings(.TICKET, negative_control = true);
		test_waiter_backing_interleavings(.TICKET, direct = true, negative_control = true);
		test_waiter_backing_interleavings(.WORLD, negative_control = true);
		test_waiter_backing_interleavings(.WORLD, direct = true, negative_control = true);
		test_waiter_failed_backing_control(.TICKET);
		test_waiter_failed_backing_control(.WORLD);
		test_repeated_shutdown_quota();
		test_repeated_shutdown_interleavings();
		test_repeated_shutdown_interleavings(direct = true);
		test_repeated_shutdown_interleavings(negative_control = true);
		test_repeated_shutdown_interleavings(direct = true, negative_control = true);
		test_retain_backing_failures(.WORLD);
		test_retain_backing_failures(.RESULT);
		test_retain_backing_interleavings(.WORLD);
		test_retain_backing_interleavings(.WORLD, direct = true);
		test_retain_backing_interleavings(.RESULT);
		test_retain_backing_interleavings(.RESULT, direct = true);
		test_retain_backing_interleavings(.WORLD, negative_control = true);
		test_retain_backing_interleavings(.WORLD, direct = true, negative_control = true);
		test_retain_backing_interleavings(.RESULT, negative_control = true);
		test_retain_backing_interleavings(.RESULT, direct = true, negative_control = true);
		test_shutdown_reserved_activation();
		test_shutdown_reserved_activation(pressure = true);
		test_shutdown_reserved_activation(negative_control = true);
		test_shutdown_reserved_activation(pressure = true, negative_control = true);
		test_shutdown_identity_exhaustion();
		test_provider_error_failures();
		test_provider_error_interleavings();
		test_provider_error_interleavings(direct = true);
		test_open_argument_interleavings();
		test_open_argument_interleavings(direct = true);
		test_snapshot_backing_failures();
		test_node_projection_growth_failures();
		test_node_projection_alias_growth_failures();
		test_token_buffer_backing_failures();
		for 1..6 {
			test_worker_syntax_backing_failure(it);
		}
		test_parser_materialisation_failures();
		test_parser_later_declaration_node_block_failure("first :: 42;\nsecond :: 43;\n");
		test_parser_later_declaration_node_block_failure("first :: 42;\n#placeholder second;\n", last_kind = .PLACEHOLDER);
		test_parser_later_declaration_node_block_failure("first :: 42;\n#scope_file\n", last_kind = .DIRECTIVE_SET_SCOPE);
		test_parser_later_declaration_node_block_failure("first :: 42;\n#through;\n", last_kind = .DIRECTIVE_THROUGH);
		test_parser_later_declaration_node_block_failure("first :: 42;\nusing alias;\n", last_kind = .USING);
		test_parser_later_declaration_node_block_failure("first :: 42;\n#add_context token: string;\n", last_kind = .DIRECTIVE_ADD_CONTEXT);
		test_parser_later_declaration_node_block_failure("first :: 42;\n#overlay (value) bits: u64;\n", last_kind = .DIRECTIVE_OVERLAY);
		test_parser_later_declaration_node_block_failure("first :: 42;\n#modify {}\n", last_kind = .DIRECTIVE_MODIFY);
		test_parser_later_declaration_node_block_failure("first :: 42;\n#module_parameters();\n", last_kind = .DIRECTIVE_MODULE_PARAMETERS);
		test_parser_later_declaration_node_block_failure("first :: 42;\n#assert true;\n", last_kind = .DIRECTIVE_RUN);
		test_parser_later_declaration_node_block_failure("first :: 42;\n#load \"local.jai\";\n", last_kind = .DIRECTIVE_LOAD);
		test_parser_later_declaration_node_block_failure("first :: 42;\n#bytes source;\n", last_kind = .DIRECTIVE_BYTES);
		test_parser_later_declaration_node_block_failure("first :: 42;\n#procedure_name(target);\n", last_kind = .DIRECTIVE_PROCEDURE_NAME);
		test_parser_later_declaration_node_block_failure("first :: 42;\n#wildcard;\n", last_kind = .DIRECTIVE_WILDCARD);
		test_parser_later_declaration_node_block_failure("first :: 42;\n#exists(value, ready);\n", last_kind = .DIRECTIVE_EXISTS);
		test_parser_later_declaration_node_block_failure("first :: 42;\n#import \"Basic\";\n", last_kind = .DIRECTIVE_IMPORT);
		test_parser_later_declaration_node_block_failure("first :: 42;\n#poke_name Module Renamed;\n", last_kind = .DIRECTIVE_POKE_NAME);
		test_parser_later_declaration_node_block_failure("first :: 42;\n#library \"User32\";\n", last_kind = .DIRECTIVE_LIBRARY);
		test_parser_later_declaration_node_block_failure("first :: 42;\n#Context;\n", .DIRECTIVE_CONTEXT_TYPE, "#Context");
		test_parser_later_declaration_node_block_failure("first :: 42;\n#char \"A\";\n", .LITERAL, "#char");
		test_parser_later_declaration_node_block_failure("first :: 42;\n#this;\n", .DIRECTIVE_THIS, "#this");
		test_parser_later_declaration_node_block_failure("first :: 42;\n#filepath;\n", .LITERAL, "#filepath");
		test_parser_later_declaration_node_block_failure("first :: 42;\n#caller_code;\n", .DIRECTIVE_CODE, "#caller_code");
		test_parser_later_declaration_node_block_failure("first :: 42;\n#caller_location;\n", .DIRECTIVE_LOCATION, "#caller_location");
		test_parser_later_declaration_node_block_failure("first :: 42;\n#code { local := 1; };\n", .DIRECTIVE_CODE, "#code");
		test_parser_later_declaration_node_block_failure("first :: 42;\n#run { local := 1; }\n", .DIRECTIVE_RUN, "#run");
		test_parser_later_declaration_node_block_failure("first :: 42;\n#insert body;\n", .DIRECTIVE_INSERT, "#insert");
		test_parser_later_declaration_node_block_failure("first :: 42;\n#bake_arguments specialize(value);\n", .DIRECTIVE_BAKE, "#bake_arguments");
		test_worker_later_node_block_failure();
		test_parser_compound_node_block_failures();
		test_parser_later_declaration_node_block_failure("first :: 42;\n#if true { inner :: 1; }\n", .IF, "#if");
		test_parser_directive_child_node_block_failures();
		test_parser_directive_block_entry_failures();
		test_parser_directive_call_node_block_failures();
		test_parser_initializer_node_block_failures();
		test_parser_primary_postfix_node_block_failures();
		test_parser_aggregate_literal_node_block_failures();
		test_parser_type_node_block_failures();
		test_parser_procedure_header_node_block_failures();
		test_parser_aggregate_definition_node_block_failures();
		test_parser_statement_node_block_failures();
		test_parser_assembly_and_expression_node_block_failures();
		test_parser_owner_allocation_sweep();
		test_parser_interned_identifier_backing_failures();
		test_parser_lexer_payload_failures();
		test_parser_formatted_lexer_diagnostic_failure();
		test_parser_recovery_backing_failures();
		test_parser_file_metadata_backing_failures();
		test_parser_lexical_backing_failures();
		test_parser_lexical_expression_backing_failures();
		test_parser_nested_statement_backing_failures();
		test_parser_singleton_block_backing_failures();
		test_parser_switch_backing_failures();
		test_parser_aggregate_backing_failures();
		test_parser_asm_and_quick_lambda_backing_failures();
		test_parser_asm_operand_and_modifier_backing_failures();
		test_parser_argument_and_asm_feature_backing_failures();
		test_parser_signature_and_call_context_backing_failures();
		test_parser_directive_note_and_literal_backing_failures();
		test_parser_filter_comma_and_shorthand_backing_failures();

		test_analysis_ticket_checks();
		test_analysis_argument_failures();
		test_terminal_query_failures();
		test_result_argument_failures();
		test_coordinator_argument_failures();
		test_coordinator_argument_interleavings();
		test_coordinator_argument_interleavings(direct = true);
		test_coordinator_argument_interleavings(negative_control = true);
		test_coordinator_argument_interleavings(direct = true, negative_control = true);
		test_result_argument_interleavings();
		test_result_argument_interleavings(direct = true);
		test_result_argument_interleavings(negative_control = true);
		test_result_argument_interleavings(direct = true, negative_control = true);
		test_terminal_query_failures(negative_control = true);
		test_terminal_query_interleavings();
		test_terminal_query_interleavings(direct = true);
		test_terminal_query_interleavings(negative_control = true);
		test_terminal_query_interleavings(direct = true, negative_control = true);
		test_analysis_argument_interleavings();
		test_analysis_argument_interleavings(direct = true);
		test_analysis_argument_interleavings(negative_control = true);
		test_analysis_argument_interleavings(direct = true, negative_control = true);
		test_analysis_receipt_interleaving_checks();
		test_open_output_interleavings();
		test_open_output_interleavings(direct = true);
		test_world_output_failures();
		test_world_output_retirement();
		test_world_output_retirement(direct = true);
		test_world_output_changes();
		test_world_output_changes(direct = true);
		test_world_output_revalidation_control();
		test_provider_stall_and_shutdown();
		test_provider_stall_and_shutdown(submission_first = true);
		test_provider_stall_and_shutdown(negative_control = true);
		test_required_fifo();
		test_optional_fifo();
		test_cleanup_pin();
		test_cleanup_pin(negative_control = true);
		test_shutdown_deadline_and_owners();

		assert_no_owned_allocations();

		deinit(*allocation_ledger.sizes);
		destroy(*allocation_ledger.gate);

		print("Service worker \e[92mPASS\e[0m.\n");
	}
}
