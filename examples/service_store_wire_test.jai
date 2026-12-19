/*
Persistence crosses a trust and restart boundary: bytes on disk can be wrong, and a failed write must not make a partly published generation authoritative.
This suite tests more than whether a writer can read its own happy-path output.

Wire cases check bounds and malformed records. Store cases exercise binding, staging, publication, and recovery against filesystem evidence,
	establishing the storage guarantees that higher-level session tests depend on.
*/

#import "Basic";
#import "File";
#import "File_Utilities";
#import "String";
#import "Text_File_Handler";
#import "Thread"(LOAD_THREAD_GROUP = false);

#load "phase7_text_output.jai";
#load "phase7_process_observer.jai";

Service :: #import "Jai_Parser/service"(TEST_HOOKS = true, REAL_WORKER = true);
Parser :: Service.Parser;

FOREVER :: 0xFFFF_FFFF_FFFF_FFFF;

// Targets allocations made during wire processing so failures can be checked for rollback.
Wire_Allocation_Probe :: struct {
	delegate:	Allocator;
	reject_at:	s64;
	attempts:	s64;
	live:		s64;
	frees:		s64;
}

operator == :: Service.operator ==;

#if OS == .WINDOWS {
	phase7_w5_configured: bool;
	#import "Windows";
	#import "Windows_Utf8";

	fixture_kernel32 :: #system_library "kernel32";
	fixture_advapi32 :: #system_library "advapi32";

	CHILD_OK						:u32: 0;
	CHILD_LOCK_CONTENDED			:u32: 2;
	CHILD_LOCK_FAILED				:u32: 3;
	CHILD_CHECKPOINT_NOT_REACHED	:u32: 4;
	CHILD_INTERRUPTED				:u32: 5;

	FIXTURE_WAIT_MS					:u32: 10000;
	EVENT_MODIFY_STATE				:u32: 2;

	// Tracks observed storage peaks at publication and cleanup boundaries.
	Store_Peak_Probe :: struct {
		root:				*Service.Store_Windows_Root;
		managed_peak:		u64;
		staging_peak:		u64;
		quarantine_peak:	u64;
		staged_samples:		u64;
	}

	// Retains the Windows writer and epoch setup needed to exercise store publication across writer state changes.
	Writer_Epoch_Fixture :: struct {
		floor:	u64;
		next:	u64;
		calls:	s64;
	}

	// Tracks a store read while a competing writer or lock holder is active.
	Store_Read_Probe :: struct {
		service:	*Service.Service;
		session:	Service.Handle(.SESSION);
		proof:		*Service.Store_Continuity_Proof;
		document:	[]u8;
		outcome:	Service.Store_Recovery_Outcome;
		offer:		Service.Recovery_Offer;
	}

	// Denies the quarantine move at a controlled point to check maintenance recovery.
	Quarantine_Move_Denial :: struct {
		path:	string;
		handle:	HANDLE;
	}

	OpenEventA :: (access: DWORD, inherit: BOOL, name: *u8) -> HANDLE #foreign fixture_kernel32;
	SetEvent :: (event: HANDLE) -> BOOL #foreign fixture_kernel32;
	SetFileTime :: (file: HANDLE, creation: *FILETIME, access: *FILETIME, write: *FILETIME) -> BOOL #foreign fixture_kernel32;
	GetVolumeNameForVolumeMountPointW :: (mount_point: *u16, volume: *u16, count: u32) -> BOOL #foreign fixture_kernel32;

	ConvertSidToStringSidA :: (sid: *void, text: **u8) -> BOOL #foreign fixture_advapi32;
	ConvertStringSecurityDescriptorToSecurityDescriptorA :: (
		text: *u8,
		revision: u32,
		descriptor: **void,
		bytes: *u32
	) -> BOOL #foreign fixture_advapi32;

	create_store_acl_fixture :: (path: string, broad: bool) {
		storage: [16]u64;
		sid := Service.test_store_process_user(*storage);
		assert(!!sid);
		sid_text: *u8;
		assert(!!ConvertSidToStringSidA(sid, *sid_text));
		defer LocalFree(sid_text);

		extra := ifx broad then "(A;OICI;FR;;;WD)" else "";
		sddl := tprint("O:%D:P(A;OICI;FA;;;%)%", to_string(sid_text), to_string(sid_text), extra);
		descriptor: *void;
		assert(!!ConvertStringSecurityDescriptorToSecurityDescriptorA(to_c_string(sddl,, temp), 1, *descriptor, null));
		defer LocalFree(descriptor);

		attributes: SECURITY_ATTRIBUTES;
		attributes.nLength = size_of(SECURITY_ATTRIBUTES);
		attributes.lpSecurityDescriptor = descriptor;
		assert(!!CreateDirectoryA(to_c_string(path,, temp), *attributes));
	}

	test_store_windows_acl :: (root_name: string, broad: bool, phase7_peaks := false) {
		path := tprint("%/acl-%", root_name, broad);
		create_store_acl_fixture(path, broad);
		defer {
			if phase7_peaks {
				assert(delete_directory(path));
			} else {
				assert(!!RemoveDirectoryA(to_c_string(path,, temp)));
			}
		}

		root := CreateFileA(to_c_string(path,, temp), FILE_GENERIC_READ, FILE_SHARE_READ, null, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS);
		assert(root != INVALID_HANDLE_VALUE);
		assert(Service.test_store_private_acl(root) == !broad);
		CloseHandle(root);
		wide: [4096]u16;
		count := MultiByteToWideChar(0, 0, to_c_string(path,, temp), -1, wide.data, wide.count);
		assert(count > 1);
		lock_path := tprint("%/acl-%/owner.lock", root_name, broad);
		defer DeleteFileA(to_c_string(lock_path,, temp));

		admitted: Service.Store_Windows_Root;
		units := ([]u16).{count - 1, wide.data};
		unsafe_path := tprint("%1/acl-%2/../acl-%2", root_name, broad);
		unsafe_wide: [4096]u16;
		unsafe_count := MultiByteToWideChar(0, 0, to_c_string(unsafe_path,, temp), -1, unsafe_wide.data, unsafe_wide.count);
		assert(unsafe_count > 1);
		unsafe_units := ([]u16).{unsafe_count - 1, unsafe_wide.data};
		assert(Service.test_store_admit_windows_root(unsafe_units, *admitted) == .UNSAFE_FILE);
		assert(!admitted.count && !admitted.lock && GetFileAttributesA(to_c_string(lock_path,, temp)) == INVALID_FILE_ATTRIBUTES);
		project_wide: [4096]u16;
		project_count := MultiByteToWideChar(0, 0, to_c_string(root_name,, temp), -1, project_wide.data, project_wide.count);
		assert(project_count > 1);
		project := Service.Path_Value.{.WINDOWS_UTF16LE, {2 * (project_count - 1), xx project_wide.data}};
		workspace := Service.make_key("workspace", xx "host", xx "project");
		defer free(workspace.data);

		policy := Service.Store_Policy.{
			store_namespace = xx "store",
			workspace = workspace,
			provider_namespace = xx "provider",
			root = {.WINDOWS_UTF16LE, {2 * units.count, xx units.data}},
			enabled = false
		};
		disabled, disabled_failure, _ := Service.test_store_admit_windows_policy(policy, project, 7, *admitted);
		assert(disabled == .DISABLED && disabled_failure == .NONE && !admitted.count && !admitted.lock);
		assert(GetFileAttributesA(to_c_string(lock_path,, temp)) == INVALID_FILE_ATTRIBUTES);
		policy.enabled = true;
		durable_policy := policy;
		durable_policy.required_guarantee = .POWER_LOSS_DURABLE;
		durable_status, _, _ := Service.test_store_admit_windows_policy(durable_policy, project, 7, *admitted, create_default = true);
		assert(durable_status == .UNSUPPORTED && !admitted.count && !admitted.directory && !admitted.lock);
		assert(GetFileAttributesA(to_c_string(lock_path,, temp)) == INVALID_FILE_ATTRIBUTES);
		assert(!file_exists(tprint("%/.jaiParserCache", root_name)));
		missing_path := tprint("%/missing-override", root_name);
		missing_ok, missing_root := Service.windows_path_value(missing_path);
		assert(missing_ok);
		defer free(missing_root.code_units.data);

		missing_policy := policy;
		missing_policy.root = missing_root;
		missing_status, missing_failure, _ := Service.test_store_admit_windows_policy(missing_policy, project, 7, *admitted, create_default = true);
		assert(missing_status == .READY && missing_failure != .NONE && !admitted.count && !admitted.lock);
		assert(!file_exists(missing_path) && !file_exists(tprint("%/.jaiParserCache", root_name)));

		metadata_drive = units[0];
		for * metadata_counts { it.* = 0; }
		metadata_volume_handle = null;
		metadata_security_handle = null;
		assert(!Service.test_store_metadata_attempt);
		Service.test_store_metadata_attempt = observe_root_metadata;
		status, failure, _ := Service.test_store_admit_windows_policy(policy, project, 7, *admitted);
		Service.test_store_metadata_attempt = null;
		Metadata :: Service.Store_Metadata_Attempt;
		assert(metadata_counts[Metadata.DRIVE_LOOKUP] == 1 && metadata_counts[Metadata.SECURITY] == 1);
		assert(metadata_counts[Metadata.VOLUME_DEVICE] > 1 && metadata_counts[Metadata.VOLUME_DEVICE] == metadata_counts[Metadata.VOLUME_FILESYSTEM]);
		assert(metadata_security_handle == metadata_volume_handle);
		if !broad {
			assert(admitted.directory == metadata_security_handle);
		}

		assert(status == .READY);
		defer Service.test_store_close_windows_root(*admitted);

		if broad {
			assert(failure == .UNSAFE_FILE && !admitted.count && !admitted.lock);
			assert(GetFileAttributesA(to_c_string(lock_path,, temp)) == INVALID_FILE_ATTRIBUTES);
		} else {
			assert(failure == .NONE && admitted.directory && admitted.lock);
			if phase7_peaks {
				phase7_p5_store_trial(root_name, *admitted, workspace);
				return;
			}


			assert(Service.test_store_root_accepts_bootstrap(*admitted));
			unknown_path := tprint("%/acl-false/unrelated.txt", root_name);
			write_store_fixture(unknown_path, "must stay untouched", CREATE_NEW);
			assert(!Service.test_store_root_accepts_bootstrap(*admitted));
			assert(!!DeleteFileA(to_c_string(unknown_path,, temp)));
			assert(Service.test_store_root_accepts_bootstrap(*admitted));
			test_store_windows_reconcile(root_name, *admitted);
			test_store_windows_read_blob(root_name, *admitted);
			test_store_windows_bootstrap(root_name, units, *admitted);
			assert(Service.test_store_close_windows_root(*admitted));
			test_store_session_lane(root_name, project, policy, units);
		}
	}

	harness_epoch_path: *u16;
	harness_epoch_lock_path: *u16;
	harness_epoch_staging_path: *u16;
	harness_epoch_attempts: [128]Service.Epoch_File_Attempt;
	harness_epoch_attempt_count: s64;
	harness_host_root: string;
	harness_host_source: string;
	harness_host_missing: string;
	harness_host_probes: s64;
	harness_host_source_opens: s64;
	harness_host_missing_opens: s64;

	observe_harness_host_file :: (operation: Service.Host_File_Attempt, path: string) {
		if operation == .ROOT_ATTRIBUTES {
			assert(path == harness_host_root);
			harness_host_probes += 1;
		} else if path == harness_host_source {
			harness_host_source_opens += 1;
		} else {
			assert(path == harness_host_missing, "Unexpected harness source open: %", path);
			harness_host_missing_opens += 1;
		}
	}

	harness_epoch_path_matches :: (actual: *u16, expected: *u16) -> bool {
		index := 0;
		while expected[index] && expected[index] == actual[index] {
			index += 1;
		}

		return expected[index] == actual[index];
	}

	observe_harness_epoch :: (operation: Service.Epoch_File_Attempt, path: *u16, replacement: *u16) {
		expected := harness_epoch_staging_path;
		if operation == {
			case .LOCK_OPEN;
				expected = harness_epoch_lock_path;

			case .READ_OPEN;	#through;
			case .SIZE;			#through;
			case .READ;
				expected = harness_epoch_path;
		}
		assert(path && harness_epoch_path_matches(path, expected));
		if operation == .REPLACE {
			assert(replacement && harness_epoch_path_matches(replacement, harness_epoch_path));
		} else {
			assert(!replacement);
		}
		assert(harness_epoch_attempt_count < harness_epoch_attempts.count);
		harness_epoch_attempts[harness_epoch_attempt_count] = operation;
		harness_epoch_attempt_count += 1;
	}

	check_harness_epoch :: (reservations: s64, first_absent := false) {
		cursor := 0;
		for reservation: 0..reservations - 1 {
			prefix := Service.Epoch_File_Attempt.[.LOCK_OPEN, .READ_OPEN, .SIZE, .READ, .STAGING_OPEN, .WRITE, .FLUSH, .REPLACE];
			for operation: prefix {
				if !(first_absent && reservation == 0 && (operation == .SIZE || operation == .READ)) {
					assert(cursor < harness_epoch_attempt_count && harness_epoch_attempts[cursor] == operation);
					cursor += 1;
				}
			}
			while cursor < harness_epoch_attempt_count && harness_epoch_attempts[cursor] == .REPLACE {
				cursor += 1;
			}
		}

		assert(cursor == harness_epoch_attempt_count);
		harness_epoch_attempt_count = 0;
	}

	test_harness_store_default :: (root: string) {
		project := tprint("%/host-store", root);
		make_directory_if_it_does_not_exist(project);
		assert(file_exists(project));
		defer assert(delete_directory(project));

		other_directory := tprint("%/host-cwd", root);
		make_directory_if_it_does_not_exist(other_directory);
		defer assert(delete_directory(other_directory));

		original_directory := get_working_directory();
		assert(set_working_directory(other_directory));
		defer assert(set_working_directory(original_directory));

		wrong_cache := tprint("%/%", other_directory, Service.STORE_ROOT_NAME);
		assert(!file_exists(wrong_cache));

		cache := tprint("%/%", project, Service.STORE_ROOT_NAME);
		assert(!file_exists(cache));
		ignore := tprint("%/.gitignore", project);
		assert(write_entire_file(ignore, "fixture-only\n"));
		ceilings: Service.Limits;
		for * ceilings.values {
			it.* = 1 << 20;
		}

		epoch_path := sprint("%/.jaiParserEpoch", project);
		defer free(epoch_path.data);

		for 0..epoch_path.count - 1 {
			if epoch_path[it] == "\\" {
				epoch_path[it] = "/";
			}
		}
		harness_epoch_path = xx utf8_to_wide(epoch_path,, temp);
		harness_epoch_lock_path = xx utf8_to_wide(tprint("%.lock", epoch_path),, temp);
		harness_epoch_staging_path = xx utf8_to_wide(tprint("%.staging", epoch_path),, temp);
		assert(!Service.test_epoch_file_attempt && !harness_epoch_attempt_count);
		Service.test_epoch_file_attempt = observe_harness_epoch;
		defer Service.test_epoch_file_attempt = null;

		harness_host_root = slice(epoch_path, 0, project.count);
		harness_host_source = tprint("%/source.jai", harness_host_root);
		harness_host_missing = tprint("%/missing.jai", harness_host_root);
		harness_host_probes = 0;
		harness_host_source_opens = 0;
		harness_host_missing_opens = 0;
		assert(!Service.test_host_file_attempt);
		Service.test_host_file_attempt = observe_harness_host_file;
		defer Service.test_host_file_attempt = null;

		disabled_failure, disabled, disabled_error := Service.open_harness_host(project, ceilings, {}, persistence = false);
		assert(disabled_failure == .NONE, "Disabled harness persistence open: %", disabled_error);
		disabled_ok, disabled_status := Service.describe_session(disabled.service, disabled.session);
		assert(disabled_ok && disabled_status.store_mode == .DISABLED);
		assert(Service.close_harness_host(disabled) && !file_exists(cache));
		check_harness_epoch(1, first_absent = true);

		unconfirmed_failure, unconfirmed, unconfirmed_error := Service.open_harness_host(project, ceilings, {});
		assert(unconfirmed_failure == .NONE, "Unconfirmed cache placement must not reject the host: %", unconfirmed_error);
		unconfirmed_ok, unconfirmed_status := Service.describe_session(unconfirmed.service, unconfirmed.session);
		assert(unconfirmed_ok && unconfirmed_status.store_mode == .DEGRADED);
		assert(Service.close_harness_host(unconfirmed) && !file_exists(cache));
		check_harness_epoch(1);

		assert(write_entire_file(cache, "not a cache directory"));
		blocked_failure, blocked, blocked_error := Service.open_harness_host(project, ceilings, {}, store_placement_confirmed = true);
		assert(blocked_failure == .NONE, "Blocked cache path must not reject the host: %", blocked_error);
		blocked_ok, blocked_status := Service.describe_session(blocked.service, blocked.session);
		assert(blocked_ok && blocked_status.store_mode == .DEGRADED);
		assert(Service.close_harness_host(blocked));
		check_harness_epoch(1);
		unrelated, read_ok := read_entire_file(cache);
		assert(read_ok && unrelated == "not a cache directory");
		free(unrelated);
		assert(!!DeleteFileA(to_c_string(cache,, temp)));

		failure, host, error := Service.open_harness_host(project, ceilings, {}, store_placement_confirmed = true);
		assert(failure == .NONE, "Harness persistence open: %", error);
		initial_session := Service.session_of(host.service, host.session);
		assert(initial_session.store && initial_session.store.writer_epoch == host.epoch);
		check_harness_epoch(1);
		contender_failure, contender, contender_error := Service.open_harness_host(project, ceilings, {}, persistence = true);
		assert(contender_failure == .NONE, "Contended harness must remain usable: %", contender_error);
		ok, status := Service.describe_session(contender.service, contender.session);
		assert(ok && status.store_mode == .DEGRADED && !status.store_status.acknowledged_frontier);
		assert(Service.close_harness_host(contender));
		check_harness_epoch(1);

		assert(write_entire_file(tprint("%/source.jai", project), "value :: 42;"));
		batch := Service.begin_batch(host);
		for string.[".jaiParserCache/head.txt", ".JAIPARSERCACHE/head.txt", ".jaiParserCache. /head.txt"] {
			assert(!Service.observe_disk(*batch, it));
			assert(!Service.set_overlay(*batch, it, "value :: 0;"));
		}
		assert(!batch.events.count);
		assert(!harness_host_source_opens && !harness_host_missing_opens);
		missing_batch := Service.begin_batch(host);
		assert(Service.observe_disk(*missing_batch, "missing.jai"));
		assert(harness_host_missing_opens == 1 && !harness_host_source_opens);
		assert(Service.observe_disk(*batch, "source.jai"));
		assert(harness_host_source_opens == 1 && harness_host_missing_opens == 1);
		submitted, receipt := Service.submit_batch(*batch);
		assert(submitted);
		defer free(receipt.frontier.data);

		assert(Service.release(host.service, receipt.ticket));
		assert(Service.close_harness_host(host));
		check_harness_epoch(0);
		assert(file_exists(tprint("%/head.txt", cache)));

		reopen_failure, reopened, reopen_error := Service.open_harness_host(project, ceilings, {}, persistence = true);
		assert(reopen_failure == .NONE, "Harness store reopen: %", reopen_error);
		ok, status = Service.describe_session(reopened.service, reopened.session);
		assert(ok && status.store_mode == .ENABLED);
		reopened_session := Service.session_of(reopened.service, reopened.session);
		assert(reopened_session.store && reopened_session.store.writer_epoch == reopened.epoch);
		assert(Service.close_harness_host(reopened));
		check_harness_epoch(1);
		print("S7/S8 harness epoch file attempts and writer epoch reuse \e[92mPASS\e[0m\n");
		assert(harness_host_probes == 6 && harness_host_source_opens == 1 && harness_host_missing_opens == 1);
		print("S8/A13 harness root and source opens; no managed source opens \e[92mPASS\e[0m\n");
		assert(!file_exists(wrong_cache));
		for string.["source.jai", ".gitignore"] {
			contents, found := read_entire_file(tprint("%/%", project, it));
			defer free(contents);

			assert(found && contents == (ifx it == "source.jai" then "value :: 42;" else "fixture-only\n"));
		}

		assert(
			visit_files(
				project,
				false,
				0,
				(info: *File_Visit_Info, unused: int) {
					assert(!info.had_error && !info.is_symlink);
					name := info.short_name;
					assert(
						ifx info.is_directory
							then name == ".jaiParserCache"
							else name == "source.jai" || name == ".gitignore" || name == ".jaiParserEpoch" || name == ".jaiParserEpoch.lock",
						"Unexpected project path: %", name
					);
				},
				visit_directories = true
			)
		);
		print("Harness default persistence, opt-out, contention and reopen \e[92mPASS\e[0m\n");
	}

	phase7_store_peak_probe: *Store_Peak_Probe;

	phase7_p5_sample_usage :: (probe: *Store_Peak_Probe) -> Service.Store_Usage {
		ok, usage := Service.test_store_measure_usage(probe.root, {}, allow_incomplete = true);
		assert(ok && usage.staging_bytes + usage.quarantine_bytes <= usage.bytes);
		probe.managed_peak = max(probe.managed_peak, usage.bytes);
		probe.staging_peak = max(probe.staging_peak, usage.staging_bytes);
		probe.quarantine_peak = max(probe.quarantine_peak, usage.quarantine_bytes);
		return usage;
	}

	phase7_p5_sample_checkpoint :: (checkpoint: Service.Store_Publication_Checkpoint, sequence: u64, ordinal: u64) {
		probe := phase7_store_peak_probe;
		if checkpoint != .QUARANTINED {
			usage := phase7_p5_sample_usage(probe);
			if checkpoint == .STAGED {
				assert(usage.staging_bytes > 0);
				probe.staged_samples += 1;
			}
		}
	}

	phase7_p5_store_trial :: (root_name: string, root: *Service.Store_Windows_Root, workspace: []u8) {
		binding := Service.Store_Record_Binding.{xx "store", workspace, xx "provider", 7};
		probe := Store_Peak_Probe.{root = root};
		phase7_store_peak_probe = *probe;
		Service.test_store_publication_checkpoint = phase7_p5_sample_checkpoint;
		defer {
			Service.test_store_publication_checkpoint = null;
			phase7_store_peak_probe = null;
		}

		assert(Service.test_store_bootstrap_windows(root, *binding, 9, {}, true) == .COMMITTED);
		committed := phase7_p5_sample_usage(*probe);
		assert(probe.staged_samples && probe.staging_peak && !committed.staging_bytes);

		STALE :: "stale staging payload";
		stale := tprint("%/acl-false/staging/0000000000000008-0000000000000001-0000000000000001.tmp", root_name);
		write_store_fixture(stale, STALE, CREATE_NEW);
		before := phase7_p5_sample_usage(*probe);
		denial := CreateFileA(to_c_string(stale,, temp), FILE_GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE);
		assert(denial != INVALID_HANDLE_VALUE);
		denied_bytes := Service.U64_MAX;
		denied, denied_removed := Service.test_store_collect_windows(root, *binding, {}, 9, cleanup_bytes = *denied_bytes);
		assert(!denied && !denied_removed && denied_bytes == Service.U64_MAX);
		blocked := phase7_p5_sample_usage(*probe);
		assert(blocked.files == before.files && blocked.bytes == before.bytes && blocked.staging_bytes == STALE.count.(u64));
		assert(!!CloseHandle(denial));
		staged_payload, payload_present := read_entire_file(stale);
		assert(payload_present && staged_payload == STALE);
		free(staged_payload.data);

		cleanup_bytes: u64;
		collected, removed := Service.test_store_collect_windows(root, *binding, {}, 9, cleanup_bytes = *cleanup_bytes);
		after := phase7_p5_sample_usage(*probe);
		assert(collected && removed == 1 && cleanup_bytes == STALE.count.(u64));
		assert(before.bytes == after.bytes + cleanup_bytes && !after.staging_bytes);

		SOURCE :: "value :: 42;";
		phase7_p5_publish_source(root, *binding, SOURCE);
		active := phase7_p5_sample_usage(*probe);
		represented := phase7_p5_represented_bytes(root, *binding);
		assert(represented == SOURCE.count.(u64) && !active.staging_bytes);

		head_path := tprint("%/acl-false/head.txt", root_name);
		head := CreateFileA(to_c_string(head_path,, temp), FILE_GENERIC_READ, FILE_SHARE_READ);
		assert(head != INVALID_HANDLE_VALUE);
		identified, identity := Service.test_store_open_file_identity(head);
		assert(!!CloseHandle(head) && identified);
		quarantined, moved := Service.test_store_quarantine_windows_layout(root, 10, identity);
		assert(quarantined && moved);
		preserved := phase7_p5_sample_usage(*probe);
		assert(preserved.quarantine_bytes == active.bytes && preserved.bytes == active.bytes && !preserved.staging_bytes);
		assert(Service.test_store_bootstrap_windows(root, *binding, 10, {}, true, allow_quarantine = true) == .COMMITTED);
		final := phase7_p5_sample_usage(*probe);
		assert(final.bytes > preserved.bytes && final.quarantine_bytes == preserved.quarantine_bytes && !final.staging_bytes);
		assert(!phase7_p5_represented_bytes(root, *binding));
		print(
			"P5 pilot managed_bytes=% represented_source_bytes=% managed_peak_bytes=% staging_peak_bytes=% quarantine_peak_bytes=% cleanup_bytes=% staged_samples=%\n",
			active.bytes,
			represented,
			probe.managed_peak,
			probe.staging_peak,
			probe.quarantine_peak,
			cleanup_bytes,
			probe.staged_samples
		);
	}

	phase7_p5_represented_bytes :: (root: *Service.Store_Windows_Root, binding: *Service.Store_Record_Binding) -> u64 {
		represented: u64;
		failure, marks := Service.test_store_mark_committed(root, binding, {}, represented_source_bytes = *represented);
		assert(failure == .NONE);
		Service.test_store_free_marks(*marks);
		return represented;
	}

	phase7_p5_publish_source :: (root: *Service.Store_Windows_Root, binding: *Service.Store_Record_Binding, text: string) {
		token: [8]u8 = [1, 0, 0, 0, 0, 0, 0, 0];
		session: Service.Session_ID = xx Service.make_key("session", xx "incarnation", token);
		operation := Service.make_key("operation", session.([]u8), token);
		frontier := Service.provider_frontier_id(binding.provider_namespace, session, 1);
		document := Service.document_id(binding.provider_namespace, 7, xx "phase7.jai");
		installation := Service.provider_revision_id(binding.provider_namespace, session, document, xx "edit");
		revision := Service.source_revision_of(xx text);
		defer free(session.([]u8).data);
		defer free(operation.data);
		defer free(frontier.data);
		defer free(document.data);
		defer free(installation.data);
		defer free(revision.data);

		path_ok, path := Service.posix_path_value("/phase7.jai");
		assert(path_ok);
		descriptor_ok, descriptor := Service.syntax_context_descriptor({visible_filename = path, visible_directory = path, relative_base = path});
		assert(descriptor_ok);
		context_key := Service.context_id(descriptor);
		defer free(descriptor.data);
		defer free(context_key.data);

		documents := Service.Store_Intent_Document.[{
			identity = document,
			changes = .RECOVERY,
			path = path,
			policy_version = 7,
			has_recovery = true,
			recovery_source = {revision = revision, bytes = xx text},
			recovery_context = {identity = context_key, descriptor = descriptor},
			installation = installation,
		}];
		intent := Service.Store_Intent.{
			writer_epoch = 9,
			sequence = 1,
			session = session,
			operation = xx operation,
			frontier = frontier,
			documents = documents,
		};
		assert(Service.test_store_commit_intent(root, *intent, 2, binding, {}, false) == .COMMITTED);
	}

	reserve_fixture_writer_epoch :: (floor: u64, data: *void) -> u64 {
		fixture := data.(*Writer_Epoch_Fixture);
		fixture.floor = floor;
		fixture.calls += 1;
		return fixture.next;
	}

	resolve_fixture_store :: (key: []u8, data: *void) -> (found: bool, registration: Service.Store_Policy_Registration) {
		return Service.bytes_equal(key, xx "native"), data.(*Service.Store_Policy_Registration).*;
	}

	verify_fixture_continuity :: (proof: *Service.Store_Continuity_Proof, data: *void) -> bool {
		return proof.document_bindings.count == 1 && data.(*bool).*;
	}

	store_read_checkpoint_events: [3]HANDLE;
	store_read_resume: HANDLE;

	store_read_checkpoint :: (checkpoint: Service.Store_Lane_Checkpoint) {
		assert(!!SetEvent(store_read_checkpoint_events[checkpoint.(s64)]));
		if checkpoint == .READ_LOCKED {
			assert(WaitForSingleObject(store_read_resume, FIXTURE_WAIT_MS) == WAIT_OBJECT_0);
		}
	}

	read_recovery_job :: (thread: *Thread) -> s64 {
		probe := thread.data.(*Store_Read_Probe);
		probe.outcome, probe.offer = Service.find_recovery_offer(probe.service, probe.session, probe.proof, probe.document);
		return 0;
	}

	reset_denial_path: string;
	reset_denial_handle: HANDLE;
	reset_denial_attained: HANDLE;
	late_save_receipt_lost: bool;

	report_uncertain_late_save :: (sequence: u64) -> bool {
		if sequence != 4 {
			return false;
		}


		assert(!late_save_receipt_lost);
		late_save_receipt_lost = true;
		return true;
	}

	deny_reset_head_replacement :: (checkpoint: Service.Store_Publication_Checkpoint, sequence: u64, ordinal: u64) {
		if checkpoint == .STAGED && sequence == 5 && ordinal == 2 {
			reset_denial_handle = CreateFileA(to_c_string(reset_denial_path,, temp), FILE_GENERIC_READ, 0);
			assert(reset_denial_handle != INVALID_HANDLE_VALUE);
			assert(!!SetEvent(reset_denial_attained));
		}
	}

	test_store_syntax_fallback :: (
		service: *Service.Service,
		session: *Service.Session,
		ticket: Service.Handle(.TICKET),
		document: []u8,
		filename: string,
		text: string,
		retained: *Service.Handle(.RESULT) = null
	) {
		waited_ok, waited := Service.wait(service, ticket, .{clock_identity = service.clock_identity, nanoseconds = 0xFFFFFFFFFFFFFFFF});
		assert(waited_ok && !waited.timed_out && waited.observation.update.kind == .PUBLISHED);
		defer Service.free_observation(*waited.observation);

		acquired, world := Service.acquire_world(service, .{kind = .PUBLISHED_UPDATE, update = {ticket = ticket}});
		assert(acquired && world.kind == .ACQUIRED);
		defer assert(Service.release(service, world.world));

		ok, started := Service.query(service, .{version = Service.INTERFACE_VERSION, world = world.world, document = document, kind = .SYNTAX_SNAPSHOT});
		assert(ok && started.kind == .AVAILABLE);
		defer {
			if retained {
				retained.* = started.result;
			} else {
				assert(Service.release(service, started.result));
			}
		}

		read, snapshot := Service.read_result(service, started.result);
		assert(read);
		fresh := Parser.parse_file(copy_string(text), filename, resolve_identifiers = false);
		defer Parser.release_parser_tree(*fresh);

		parsed := *snapshot.backing.owner.parsed;
		assert(parsed.status == fresh.status && parsed.tokens.count == fresh.tokens.count);
		assert(parsed.diagnostics.count == fresh.diagnostics.count);
		reconstructed := Parser.reconstruct_source(parsed);
		defer free(reconstructed.data);

		assert(reconstructed == text);

		tasks: s64;
		last_dispatch := Service.last_mailbox(session);
		Service.with_lock(*session.gate, #code {
			assert(!session.ready.count);
			tasks = session.tasks.count;
		});
		for kind: Service.Query_Kind.[.SEMANTIC_QUERY, .COMPILER_EVALUATION] {
			queried, unsupported := Service.query(service, .{version = Service.INTERFACE_VERSION, world = world.world, document = document, kind = kind});
			assert(queried && unsupported.kind == .TERMINAL && unsupported.observation.query.kind == .UNSUPPORTED);
			assert(unsupported.observation.query.unsupported == kind);
			assert(!unsupported.waiter.owner_token && !unsupported.result.owner_token);
			Service.free_observation(*unsupported.observation);
			Service.with_lock(*session.gate, #code {
				assert(!session.ready.count && session.tasks.count == tasks);
			});
			assert(Service.last_mailbox(session) == last_dispatch);
		}
	}

	test_store_session_lane :: (root_name: string, project: Service.Path_Value, policy: Service.Store_Policy, units: []u16) {
		issuer := Writer_Epoch_Fixture.{next = 19};
		attested := false;
		configuration := Service.Store_Policy_Registration.{
			policy = policy,
			project_root = project,
			authorise_initialisation = true,
			reserve_writer_epoch = reserve_fixture_writer_epoch,
			epoch_data = *issuer,
			verify_continuity = verify_fixture_continuity,
			continuity_data = *attested,
		};
		if phase7_w5_configured {
			configuration.policy.limits.disk_bytes = 1 << 20;
		}
		ceilings: Service.Limits;
		for * ceilings.values it.* = 1 << 20;
		service := Service.open_service(xx "store-lane-test", 1, ceilings, {}, {resolve_fixture_store, *configuration});
		filename_ok, filename := Service.windows_path_value(tprint("%/lane.jai", root_name));
		assert(filename_ok);
		descriptor_ok, descriptor := Service.syntax_context_descriptor(.{filename, project, project});
		assert(descriptor_ok);
		context_registration := Service.Context_Registration.{Service.context_id(descriptor), descriptor};
		options := Service.Session_Options.{
			version = Service.INTERFACE_VERSION,
			workspace = policy.workspace,
			provider_namespace = policy.provider_namespace,
			host_authority = xx "test-host",
			provider_capabilities = {
				adapter_schema = Service.SOURCE_PROVIDER_SCHEMA,
				authority_identity = policy.provider_namespace,
				document_policy_version = 7,
				path_platform = .WINDOWS_UTF16LE,
				consistency_capabilities = .IMMUTABLE_CAPTURE,
			},
			supported_tuples = [Service.IMPLEMENTED_SCHEMA_TUPLE],
			contexts = [context_registration],
			store_policy = {Service.STORE_POLICY_SCHEMA, xx "native"},
		};
		reset_denial_path = tprint("%/acl-false/head.txt", root_name);
		reset_denial_attained = CreateEventA(null, 1, 0, null);
		assert(!!reset_denial_attained);
		defer CloseHandle(reset_denial_attained);

		late_save_receipt_lost = false;
		Service.test_store_report_uncertain_after_replace = report_uncertain_late_save;
		Service.test_store_publication_checkpoint = deny_reset_head_replacement;
		ok, opened, open_error := Service.open_session(service, options);
		assert(ok && issuer.calls == 1 && !issuer.floor, "enabled store admission: %", open_error);
		assert(opened.description.store_mode == opened.description.store_status.mode && !opened.description.store_status.acknowledged_frontier);
		contender: Service.Store_Windows_Root;
		assert(Service.test_store_admit_windows_root(units, *contender) != .NONE);
		assert(!contender.lock);

		session := Service.session_of(service, opened.session);
		document := Service.document_id(policy.provider_namespace, 7, xx "lane");
		binding := Service.Document_Binding.{document = document, provider_policy_version = 7, absolute_path = filename};
		provider_revision := Service.provider_revision_id(policy.provider_namespace, session.identities.session, document, xx "one");
		source_revision := Service.source_revision_of(xx "value :: 42;");
		event := Service.Document_Event.{
			kind = .OBSERVE_DISK,
			document = document,
			binding = *binding,
			source_context = context_registration.identity,
			resulting_provider_revision = provider_revision,
			disk = Service.disk_present(
				context_registration.identity,
				.{provider_identity = policy.provider_namespace, observation_token = xx "disk-one"},
				.{kind = .INLINE_BYTES, bytes = xx "value :: 42;"},
				source_revision
			),
		};
		submitted, accepted, submit_error := Service.submit_source_batch(service, opened.session, .{
			version = Service.INTERFACE_VERSION,
			session = session.identities.session,
			expected_frontier = session.provider.accepted_frontier,
			events = [event],
		});
		assert(submitted && accepted.frontier.count, "disk observation: %", submit_error);
		overlay := Service.Document_Event.{
			kind = .SET_OVERLAY,
			document = document,
			expected_provider_state = {
				kind = .REVISION,
				revision = provider_revision
			},
			source_context = context_registration.identity,
			resulting_provider_revision = Service.provider_revision_id(policy.provider_namespace, session.identities.session, document, xx "two"),
			source = {
				kind = .INLINE_BYTES,
				bytes = xx "value :: 43;"
			},
		};
		edited_ok, edited, edit_error := Service.submit_source_batch(
			service,
			opened.session,
			{
				version = Service.INTERFACE_VERSION,
				session = session.identities.session,
				expected_frontier = accepted.frontier,
				events = [overlay],
			}
		);
		assert(edited_ok, "overlay submission: %", edit_error);
		newer := overlay;
		newer.expected_provider_state.revision = overlay.resulting_provider_revision;
		newer.resulting_provider_revision = Service.provider_revision_id(policy.provider_namespace, session.identities.session, document, xx "newer");
		defer free(newer.resulting_provider_revision.data);

		newer_ok, newer_receipt := Service.submit_source_batch(
			service,
			opened.session,
			{
				version = Service.INTERFACE_VERSION,
				session = session.identities.session,
				expected_frontier = edited.frontier,
				events = [newer],
			}
		);
		assert(newer_ok);
		written := Service.source_revision_of(overlay.source.bytes);
		save := Service.Document_Event.{
			kind = .ACK_SAVE,
			document = document,
			expected_provider_state = {.REVISION, newer.resulting_provider_revision},
			source_context = context_registration.identity,
			resulting_provider_revision = Service.provider_revision_id(policy.provider_namespace, session.identities.session, document, xx "late save"),
			ack_save = {
				disk = Service.disk_present(
					context_registration.identity,
					{
						provider_identity = policy.provider_namespace,
						observation_token = xx "late save"
					},
					overlay.source,
					written
				),
				written_source_revision = written,
				expected_overlay_revision = overlay.resulting_provider_revision,
			},
		};
		defer free(save.resulting_provider_revision.data);

		saved_ok, saved_receipt := Service.submit_source_batch(
			service,
			opened.session,
			{
				version = Service.INTERFACE_VERSION,
				session = session.identities.session,
				expected_frontier = newer_receipt.frontier,
				events = [save],
			}
		);
		assert(saved_ok);
		before_reset := Service.find_document(session.provider, document);
		assert(before_reset && before_reset.has_overlay && Service.bytes_equal(before_reset.overlay.installation_revision, newer.resulting_provider_revision));
		reset := Service.Document_Event.{
			kind = .RESET_OVERLAY,
			document = document,
			expected_provider_state = {.REVISION, save.resulting_provider_revision},
			source_context = context_registration.identity,
			resulting_provider_revision = Service.provider_revision_id(policy.provider_namespace, session.identities.session, document, xx "reset"),
			reset_overlay = {
				disk = event.disk,
				host_confirmation = {
					host_authority = options.host_authority,
					confirmation_token = xx "explicit reset",
					document = document,
					expected_provider_state = {.REVISION, save.resulting_provider_revision},
					action = .RESET,
				}
			},
		};
		reset_ok, reset_receipt, reset_error := Service.submit_source_batch(
			service,
			opened.session,
			{
				version = Service.INTERFACE_VERSION,
				session = session.identities.session,
				expected_frontier = saved_receipt.frontier,
				events = [reset],
			}
		);
		assert(reset_ok && !Service.bytes_equal(reset_receipt.frontier, saved_receipt.frontier), "reset submission: %", reset_error);
		reset_live := Service.find_document(session.provider, document);
		assert(reset_live && !reset_live.has_overlay);
		assert(WaitForSingleObject(reset_denial_attained, FIXTURE_WAIT_MS) == WAIT_OBJECT_0);
		test_store_syntax_fallback(service, session, reset_receipt.ticket, document, tprint("%/lane.jai", root_name), "value :: 42;");
		requested, shutdown := Service.request_shutdown(service, opened.session);
		assert(requested);
		waited_ok, waited := Service.wait(service, shutdown, .{clock_identity = service.clock_identity, nanoseconds = FOREVER});
		assert(waited_ok && !waited.timed_out && waited.observation.kind == .SHUTDOWN);
		Service.test_store_report_uncertain_after_replace = null;
		Service.test_store_publication_checkpoint = null;
		assert(late_save_receipt_lost);
		assert(reset_denial_handle && !!CloseHandle(reset_denial_handle));
		reset_denial_handle = null;
		persistence := waited.observation.persistence_status;
		assert(persistence.mode == .DEGRADED && !persistence.acknowledged_frontier);
		assert(persistence.diagnostics.count == 1 && persistence.diagnostics.codes[0] == .WRITE_FAILED);
		assert(Service.release(service, accepted.ticket));
		assert(Service.release(service, edited.ticket));
		assert(Service.release(service, newer_receipt.ticket));
		assert(Service.release(service, saved_receipt.ticket));
		assert(Service.release(service, reset_receipt.ticket));
		assert(Service.release(service, shutdown));
		assert(Service.release(service, opened.session));

		assert(Service.test_store_admit_windows_root(units, *contender) == .NONE);
		store_binding := Service.Store_Record_Binding.{policy.store_namespace, policy.workspace, policy.provider_namespace, 7};
		failure, manifest := Service.test_store_read_committed_manifest(*contender, *store_binding, {});
		assert(failure == .NONE && manifest.values[9].number == 19 && manifest.values[10].number == 4);
		assert(manifest.values[12].number == 1 && Service.bytes_equal(manifest.values[11].bytes, saved_receipt.frontier));
		document_key: Service.Digest_128;
		memcpy(document_key.bytes.data, manifest.values[16].bytes.data, document_key.bytes.count);
		document_failure, committed_document := Service.test_store_read_blob_record(
			*contender,
			document_key,
			.DOCUMENT,
			manifest.values[17].number,
			{},
			*store_binding
		);
		assert(document_failure == .NONE && committed_document.values[8].number == 19 && committed_document.values[9].number == 4);
		assert(committed_document.values[13].number == 2 && Service.bytes_equal(committed_document.values[26].bytes, xx "late save"));
		disk_key: Service.Digest_128;
		memcpy(disk_key.bytes.data, committed_document.values[17].bytes.data, disk_key.bytes.count);
		head_text, head_found := read_entire_file(tprint("%/acl-false/head.txt", root_name));
		assert(head_found);
		defer free(head_text.data);

		head_ok, committed_head_record := Service.decode_store_record(head_text, .HEAD, binding = *store_binding);
		assert(head_ok);
		defer Service.free_store_wire_decoded(*committed_head_record);

		descriptor_text, descriptor_found := read_entire_file(tprint("%/acl-false/descriptor.txt", root_name));
		assert(descriptor_found);
		defer free(descriptor_text.data);

		startup_keys := Service.Digest_128.[{}, Service.digest_128(xx descriptor_text), document_key, disk_key, {}, {}];
		assert(committed_head_record.values[7].bytes.count == startup_keys[0].bytes.count);
		memcpy(startup_keys[0].bytes.data, committed_head_record.values[7].bytes.data, startup_keys[0].bytes.count);
		assert(committed_document.values[22].bytes.count == startup_keys[4].bytes.count);
		memcpy(startup_keys[4].bytes.data, committed_document.values[22].bytes.data, startup_keys[4].bytes.count);
		disk_failure, committed_disk := Service.test_store_read_blob_record(*contender, disk_key, .SOURCE, committed_document.values[18].number, {});
		assert(disk_failure == .NONE && Service.bytes_equal(committed_disk.values[1].bytes, save.ack_save.written_source_revision));
		assert(Service.bytes_equal(committed_disk.values[2].bytes, overlay.source.bytes));
		Service.free_store_wire_decoded(*committed_disk);
		Service.free_store_wire_decoded(*committed_document);
		recovery_failure, persisted := Service.test_store_read_recovery(*contender, *store_binding, *binding, {});
		assert(recovery_failure == .NONE && persisted.candidate.values[16].number == 3);
		assert(Service.bytes_equal(persisted.candidate.values[20].bytes, newer.resulting_provider_revision));
		assert(Service.bytes_equal(persisted.candidate.values[21].bytes, newer_receipt.frontier));
		assert(Service.bytes_equal(persisted.source.values[2].bytes, newer.source.bytes));
		startup_keys[5] = persisted.candidate.blob_key;
		Service.test_store_free_recovery(*persisted);
		Service.free_store_wire_decoded(*manifest);
		represented: u64;
		marked, marks := Service.test_store_mark_committed(*contender, *store_binding, {}, represented_source_bytes = *represented);
		assert(marked == .NONE && represented == overlay.source.bytes.count.(u64));
		Service.test_store_free_marks(*marks);
		assert(Service.test_store_close_windows_root(*contender));

		live_path := tprint("%/lane.jai", root_name);
		write_store_fixture(live_path, "value :: 43;", CREATE_NEW);
		original_stamp: FILETIME;
		{
			file := CreateFileA(to_c_string(live_path,, temp), FILE_READ_ATTRIBUTES);
			assert(file != INVALID_HANDLE_VALUE);
			assert(!!GetFileTime(file, null, null, *original_stamp));
			assert(!!CloseHandle(file));
		}
		write_store_fixture(live_path, "value :: 44;", TRUNCATE_EXISTING);
		{
			file := CreateFileA(to_c_string(live_path,, temp), FILE_GENERIC_WRITE | FILE_READ_ATTRIBUTES);
			assert(file != INVALID_HANDLE_VALUE);
			assert(!!SetFileTime(file, null, null, *original_stamp));
			assert(!!CloseHandle(file));
		}
		{
			file := CreateFileA(to_c_string(live_path,, temp), FILE_READ_ATTRIBUTES);
			assert(file != INVALID_HANDLE_VALUE);
			observed_stamp: FILETIME;
			assert(!!GetFileTime(file, null, null, *observed_stamp));
			assert(!!CloseHandle(file));
			assert(observed_stamp.dwLowDateTime == original_stamp.dwLowDateTime && observed_stamp.dwHighDateTime == original_stamp.dwHighDateTime);
		}
		run_phase7_restart_children(root_name);
		assert(!!DeleteFileA(to_c_string(live_path,, temp)));

		issuer.next = 20;
		configuration.policy.limits.files = 4;
		Service.test_set_alternate_parser_producer(true);
		assert(Service.admit_context(context_registration.identity, descriptor) == .UNSUPPORTED_PRODUCER);
		restarted_filename_ok, restarted_filename := Service.windows_path_value(tprint("%/restart.jai", root_name));
		assert(restarted_filename_ok);
		restarted_descriptor_ok, restarted_descriptor := Service.syntax_context_descriptor(.{restarted_filename, project, project});
		assert(restarted_descriptor_ok);
		restarted_context := Service.Context_Registration.{Service.context_id(restarted_descriptor), restarted_descriptor};
		assert(!Service.bytes_equal(restarted_context.identity, context_registration.identity));
		restarted_options := options;
		restarted_options.contexts = [restarted_context];
		reopened_ok, reopened := Service.open_session(service, restarted_options);
		assert(reopened_ok && issuer.floor == 19 && reopened.description.store_status.mode == .ENABLED);
		proof := Service.Store_Continuity_Proof.{policy.workspace, policy.provider_namespace, 7, options.provider_capabilities, [binding]};
		assert(Service.find_recovery_offer(service, reopened.session, *proof, document) == .MISS);
		attested = true;
		outcome, previous_offer := Service.find_recovery_offer(service, reopened.session, *proof, document);
		assert(outcome == .OFFERED);
		restarted := Service.session_of(service, reopened.session);
		assert(!Service.find_document(restarted.provider, document));
		assert(!Service.find_context(restarted.provider, context_registration.identity));
		assert(Service.find_context(restarted.provider, restarted_context.identity) != null);
		assert(Service.bytes_equal(previous_offer.context_descriptor, descriptor));
		assert(Service.bytes_equal(previous_offer.source_bytes, xx "value :: 43;"));
		protected_path, _ := store_fixture_blob_path(root_name, previous_offer.candidate_key);
		Service.free_recovery_offer(*previous_offer);
		protected_blob, protected_found := read_entire_file(protected_path);
		assert(protected_found && protected_blob.count);
		defer free(protected_blob.data);

		pressure_head_path := tprint("%/acl-false/head.txt", root_name);
		committed_head, committed_head_found := read_entire_file(pressure_head_path);
		assert(committed_head_found && committed_head.count);
		defer free(committed_head.data);

		stale_staging := tprint("%/acl-false/staging/0000000000000008-0000000000000001-0000000000000001.tmp", root_name);
		assert(write_entire_file(stale_staging, "unreachable staging above the configured file quota"));

		for * store_read_checkpoint_events {
			it.* = CreateEventA(null, 1, 0, null);
			assert(!!it.*);
		}
		store_read_resume = CreateEventA(null, 1, 0, null);
		assert(!!store_read_resume);
		defer {
			for store_read_checkpoint_events CloseHandle(it);
			CloseHandle(store_read_resume);
		}

		Service.test_store_lane_checkpoint = store_read_checkpoint;
		probe := Store_Read_Probe.{service = service, session = reopened.session, proof = *proof, document = document};
		reader: Thread;
		reader.data = *probe;
		{
			push_allocator(context.default_allocator);
			assert(thread_init(*reader, read_recovery_job));
		}
		thread_start(*reader);
		assert(WaitForSingleObject(store_read_checkpoint_events[Service.Store_Lane_Checkpoint.READ_LOCKED.(s64)], FIXTURE_WAIT_MS) == WAIT_OBJECT_0);
		assert(Service.find_recovery_offer(service, reopened.session, *proof, document) == .BUSY);
		assert(!Service.find_document(restarted.provider, document));
		overlay.binding = *binding;
		overlay.source_context = restarted_context.identity;
		overlay.expected_provider_state = {};
		overlay.resulting_provider_revision = Service.provider_revision_id(policy.provider_namespace, restarted.identities.session, document, xx "pressure");
		overlay.source.bytes = xx "value :: 44;";
		advanced_ok, advanced, pressure_error := Service.submit_source_batch(
			service,
			reopened.session,
			{
				version = Service.INTERFACE_VERSION,
				session = restarted.identities.session,
				expected_frontier = restarted.provider.accepted_frontier,
				events = [overlay],
			}
		);
		assert(advanced_ok && advanced.frontier.count, "source admission under store pressure: %", pressure_error);
		live := Service.find_document(restarted.provider, document);
		assert(live && live.has_overlay && Service.bytes_equal(live.overlay.source.bytes, overlay.source.bytes));
		assert(WaitForSingleObject(store_read_checkpoint_events[Service.Store_Lane_Checkpoint.WRITE_WAITING.(s64)], FIXTURE_WAIT_MS) == WAIT_OBJECT_0);
		collecting := store_read_checkpoint_events[Service.Store_Lane_Checkpoint.COLLECTING.(s64)];
		assert(WaitForSingleObject(collecting, 0) == WAIT_TIMEOUT && GetFileAttributesA(to_c_string(protected_path,, temp)) != INVALID_FILE_ATTRIBUTES);
		deadline := Service.monotonic_now(service) + 10_000_000_000;
		published, update := Service.wait(service, advanced.ticket, .{clock_identity = service.clock_identity, nanoseconds = deadline});
		assert(published && !update.timed_out && update.observation.kind == .UPDATE && update.observation.update.kind == .PUBLISHED);
		Service.free_observation(*update.observation);
		acquired, held := Service.acquire_world(service, .{kind = .PUBLISHED_UPDATE, update = {ticket = advanced.ticket}});
		assert(acquired && held.kind == .ACQUIRED);
		read_held, pressure_world := Service.read_world(service, held.world);
		assert(read_held && pressure_world.members.count == 1 && Service.bytes_equal(pressure_world.members[0].source.bytes, xx "value :: 44;"));
		assert(WaitForSingleObject(collecting, 0) == WAIT_TIMEOUT);
		closing, close_handle := Service.request_shutdown(service, reopened.session);
		assert(closing);
		observed, pending := Service.poll(service, close_handle);
		assert(observed && pending.kind == .PENDING);
		Service.free_observation(*pending);
		assert(Service.test_store_admit_windows_root(units, *contender) != .NONE && !contender.lock);
		run_store_lock_child(tprint("%/acl-false", root_name), CHILD_LOCK_CONTENDED);
		assert(!!SetEvent(store_read_resume));
		assert(thread_is_done(*reader, 10000));
		thread_deinit(*reader);
		offer := probe.offer;
		assert(probe.outcome == .OFFERED && Service.bytes_equal(offer.source_bytes, xx "value :: 43;"));
		assert(Service.bytes_equal(offer.context_descriptor, descriptor) && Service.bytes_equal(offer.document, document));
		stopped, terminal := Service.wait(service, close_handle, .{clock_identity = service.clock_identity, nanoseconds = FOREVER});
		assert(stopped && terminal.observation.kind == .SHUTDOWN);
		Service.test_store_lane_checkpoint = null;
		assert(WaitForSingleObject(collecting, 0) == WAIT_OBJECT_0);
		retained_blob, retained_blob_found := read_entire_file(protected_path);
		assert(retained_blob_found && retained_blob == protected_blob);
		free(retained_blob.data);
		assert(GetFileAttributesA(to_c_string(stale_staging,, temp)) == INVALID_FILE_ATTRIBUTES, "Pressure cleanup left eligible staging above the configured file quota.");
		pressure := terminal.observation.persistence_status;
		assert(pressure.mode == .DEGRADED && !pressure.acknowledged_frontier);
		assert(pressure.diagnostics.count == 1 && pressure.diagnostics.codes[0] == .PRESSURE);
		retained_head, retained_head_found := read_entire_file(pressure_head_path);
		assert(retained_head_found && retained_head == committed_head);
		free(retained_head.data);
		{
			assert(!Service.test_store_open_attempt);
			Service.test_store_open_attempt = reject_store_open_attempt;
			set_reject_store_reads(true);
			set_reject_store_mutations(true);
			defer {
				Service.test_store_open_attempt = null;
				set_reject_store_reads(false);
				set_reject_store_mutations(false);
			}

			stopped_offer, _ := Service.find_recovery_offer(service, reopened.session, *proof, document);
			assert(stopped_offer == .MISS && Service.bytes_equal(offer.source_bytes, xx "value :: 43;"));
		}
		assert(Service.release(service, advanced.ticket));
		assert(Service.release(service, close_handle));
		assert(Service.release(service, reopened.session));
		still_readable, retained_world := Service.read_world(service, held.world);
		assert(still_readable && retained_world == pressure_world && Service.bytes_equal(retained_world.members[0].source.bytes, xx "value :: 44;"));
		assert(Service.release(service, held.world));
		assert(Service.bytes_equal(offer.source_bytes, xx "value :: 43;"));
		for Service.Digest_128.[offer.candidate_key, offer.storage.source_context.blob_key] {
			path, _ := store_fixture_blob_path(root_name, it);
			saved_path := tprint("%/withheld-recovery-record", root_name);
			withheld := MoveFileA(to_c_string(path,, temp), to_c_string(saved_path,, temp));
			assert(!!withheld, "Withholding recovery record failed: %", GetLastError());
			missing_ok, missing := Service.open_session(service, restarted_options);
			assert(missing_ok && missing.description.store_status.mode == .DEGRADED);
			assert(!missing.description.store_status.acknowledged_frontier);
			assert(Service.find_recovery_offer(service, missing.session, *proof, document) == .MISS);
			missing_session := Service.session_of(service, missing.session);
			assert(!Service.find_document(missing_session.provider, document));
			missing_closing, missing_shutdown := Service.request_shutdown(service, missing.session);
			assert(missing_closing);
			missing_stopped, missing_terminal := Service.wait(
				service,
				missing_shutdown,
				.{clock_identity = service.clock_identity, nanoseconds = FOREVER}
			);
			assert(missing_stopped && missing_terminal.observation.kind == .SHUTDOWN);
			assert(Service.release(service, missing_shutdown));
			assert(Service.release(service, missing.session));
			assert(GetFileAttributesA(to_c_string(path,, temp)) == INVALID_FILE_ATTRIBUTES);
			restored := MoveFileA(to_c_string(saved_path,, temp), to_c_string(path,, temp));
			assert(!!restored, "Restoring recovery record failed: %", GetLastError());
		}

		inspection := Service.Store_Maintenance_Request.{
			version = Service.STORE_MAINTENANCE_SCHEMA,
			store_namespace = policy.store_namespace,
			action = .INSPECT,
		};
		for bool.[false, true] {
			enabled := it;
			configuration.policy.enabled = enabled;
			epoch_calls := issuer.calls;
			if !enabled {
				assert(!Service.test_store_open_attempt && !Service.test_host_file_attempt);
				Service.test_store_open_attempt = reject_store_open_attempt;
				Service.test_host_file_attempt = reject_session_host_file_attempt;
				set_reject_store_reads(true);
				set_reject_store_mutations(true);
			}
			defer {
				if !enabled {
					Service.test_store_open_attempt = null;
					Service.test_host_file_attempt = null;
					set_reject_store_reads(false);
					set_reject_store_mutations(false);
				}
			}

			inspected := Service.maintain_store(configuration, 7, *inspection);
			if enabled {
				assert(inspected.state == .NO_CHANGE && inspected.commit.count);
			} else {
				assert(inspected.state == .REJECTED && !inspected.commit.count);
			}
			assert(issuer.calls == epoch_calls);
			assert(Service.free_store_maintenance(*inspected));
			if enabled {
				inspected_head, inspected_head_found := read_entire_file(pressure_head_path);
				assert(inspected_head_found && inspected_head == committed_head);
				free(inspected_head.data);
			}

			cycled_ok, cycled := Service.open_session(service, restarted_options);
			assert(cycled_ok && cycled.description.store_status.mode == ifx enabled then .ENABLED else .DISABLED);
			assert(!cycled.description.store_status.acknowledged_frontier);
			cycled_outcome, cycled_offer := Service.find_recovery_offer(service, cycled.session, *proof, document);
			assert(cycled_outcome == ifx enabled then .OFFERED else .MISS);
			if enabled {
				assert(Service.bytes_equal(cycled_offer.candidate_key.bytes.([]u8), offer.candidate_key.bytes.([]u8)));
				assert(Service.bytes_equal(cycled_offer.source_bytes, xx "value :: 43;"));
				assert(Service.bytes_equal(cycled_offer.context_descriptor, descriptor));
				Service.free_recovery_offer(*cycled_offer);
			}
			cycled_session := Service.session_of(service, cycled.session);
			assert(!Service.find_document(cycled_session.provider, document));
			closing_cycle, cycle_shutdown := Service.request_shutdown(service, cycled.session);
			assert(closing_cycle);
			stopped_cycle, cycle_terminal := Service.wait(service, cycle_shutdown, .{clock_identity = service.clock_identity, nanoseconds = FOREVER});
			assert(stopped_cycle && cycle_terminal.observation.kind == .SHUTDOWN);
			Service.free_observation(*cycle_terminal.observation);
			assert(Service.release(service, cycle_shutdown));
			assert(Service.release(service, cycled.session));
			if !enabled {
				assert(issuer.calls == epoch_calls);
			}
		}

		print("S7 post-pressure disable rejects maintenance until explicit inspection and re-enable \e[92mPASS\e[0m\n");

		Service.test_set_alternate_parser_producer(false);
		overlay.source_context = context_registration.identity;
		{
			head_path := tprint("%/acl-false/head.txt", root_name);
			head_before, head_found := read_entire_file(head_path);
			assert(head_found && head_before.count);
			defer free(head_before.data);

			recovery_path, _ := store_fixture_blob_path(root_name, offer.candidate_key);
			recovery_before, found_before := read_entire_file(recovery_path);
			assert(found_before && recovery_before.count);
			defer free(recovery_before.data);

			epoch_calls := issuer.calls;
			configuration.policy.recovery_retention = .{kind = .EXPIRE, max_age_seconds = 10};
			defer configuration.policy.recovery_retention = policy.recovery_retention;

			assert(!Service.test_store_open_attempt);
			Service.test_store_open_attempt = reject_store_open_attempt;
			opened_ok, opened, open_error := Service.open_session(service, options);
			Service.test_store_open_attempt = null;
			assert(!opened_ok && !opened.session.owner_token);
			assert(open_error.code == .ADMISSION_DENIED && open_error.admission.kind == .CAPABILITY);
			assert(open_error.admission.schema == Service.STORE_LOCAL_BINDING);
			assert(issuer.calls == epoch_calls);
			head_after, head_still_found := read_entire_file(head_path);
			defer free(head_after.data);

			assert(head_still_found && head_after == head_before);
			recovery_after, found_after := read_entire_file(recovery_path);
			defer free(recovery_after.data);

			assert(found_after && recovery_after == recovery_before);
			print("S7/A10 expiry rejected before store opens; head and recovery unchanged \e[92mPASS\e[0m\n");
		}
		assert(offer.candidate_key == startup_keys[5]);
		s8_expected_startup_keys = startup_keys;
		defer s8_expected_startup_keys = .{};

		test_store_degraded_fallback(root_name, service, options, *proof, overlay, offer.candidate_key);
		configuration.policy.required_guarantee = .POWER_LOSS_DURABLE;
		test_store_degraded_fallback(root_name, service, options, *proof, overlay, offer.candidate_key, check_unchanged_head = true, reject_before_open = true);
		test_store_degraded_fallback(root_name, service, options, *proof, overlay, offer.candidate_key, check_unchanged_head = true, source_present = false, reject_before_open = true);
		configuration.policy.required_guarantee = .PROCESS_ATOMIC;
		assert(Service.test_store_admit_windows_root(units, *contender) == .NONE);
		test_store_degraded_fallback(root_name, service, options, *proof, overlay, offer.candidate_key, check_unchanged_head = true, startup_stop = .OWNER_LOCK);
		assert(Service.test_store_close_windows_root(*contender));
		configuration.policy.store_namespace = xx "foreign-store";
		test_store_degraded_fallback(root_name, service, options, *proof, overlay, offer.candidate_key, check_unchanged_head = true, startup_stop = .HEAD);
		configuration.policy.store_namespace = policy.store_namespace;
		{
			descriptor_path := tprint("%/acl-false/descriptor.txt", root_name);
			original, found := read_entire_file(descriptor_path);
			assert(found && original.count);
			defer free(original.data);

			foreign_descriptor := record_fixture(
				.DESCRIPTOR,
				tprint(
					"R 7\n%%%%F document_policy_version\nU 7\nF ownership\nE WORKSPACE_EXCLUSIVE\n%",
					fixture_field_bytes("profile", xx "unsupported-store-profile"),
					fixture_field_bytes("store_namespace", policy.store_namespace),
					fixture_field_bytes("workspace", policy.workspace),
					fixture_field_bytes("provider_namespace", policy.provider_namespace),
					fixture_field_bytes("wire_schema", xx Service.STORE_TEXT_SCHEMA)
				)
			);
			write_store_fixture(descriptor_path, foreign_descriptor, TRUNCATE_EXISTING);
			defer write_store_fixture(descriptor_path, original, TRUNCATE_EXISTING);

			test_store_degraded_fallback(root_name, service, options, *proof, overlay, offer.candidate_key, check_unchanged_head = true, startup_stop = .DESCRIPTOR);
			remaining, still_present := read_entire_file(descriptor_path);
			assert(still_present && remaining == foreign_descriptor);
			free(remaining.data);
		}
		{
			broad_root := tprint("%/fallback-broad-acl", root_name);
			moved_root := tprint("%/fallback-original-root", root_name);
			broad_path := tprint("%", broad_root);
			moved_path := tprint("%", moved_root);
			create_store_acl_fixture(broad_root, false);
			original_probe := CreateFileA(
				to_c_string(broad_path,, temp),
				FILE_GENERIC_READ,
				FILE_SHARE_READ,
				null,
				OPEN_EXISTING,
				FILE_FLAG_BACKUP_SEMANTICS
			);
			assert(original_probe != INVALID_HANDLE_VALUE);
			assert(Service.test_store_private_acl(original_probe));
			assert(!!CloseHandle(original_probe));
			ROOT_SENTINEL :: "original private store directory";
			write_store_fixture(tprint("%/original.txt", broad_root), ROOT_SENTINEL, CREATE_NEW);
			assert(!!MoveFileA(to_c_string(broad_path,, temp), to_c_string(moved_path,, temp)));
			moved_sentinel := tprint("%/original.txt", moved_root);
			defer {
				assert(!!DeleteFileA(to_c_string(moved_sentinel,, temp)));
				assert(!!RemoveDirectoryA(to_c_string(moved_path,, temp)));
			}

			create_store_acl_fixture(broad_root, true);
			defer assert(!!RemoveDirectoryA(to_c_string(broad_path,, temp)));

			root_ok, root_value := Service.windows_path_value(broad_root);
			assert(root_ok);
			defer free(root_value.code_units.data);

			configuration.policy.root = root_value;
			defer configuration.policy.root = policy.root;

			test_store_degraded_fallback(root_name, service, options, *proof, overlay, offer.candidate_key, check_unchanged_head = true, store_leaf = "fallback-broad-acl", startup_stop = .ROOT);
			test_store_degraded_fallback(root_name, service, options, *proof, overlay, offer.candidate_key, check_unchanged_head = true, source_present = false, store_leaf = "fallback-broad-acl", startup_stop = .ROOT);
			assert(GetFileAttributesA(to_c_string(tprint("%/owner.lock", broad_root),, temp)) == INVALID_FILE_ATTRIBUTES);
			assert(GetFileAttributesA(to_c_string(tprint("%/owner.lock", moved_root),, temp)) == INVALID_FILE_ATTRIBUTES);
			original, original_found := read_entire_file(moved_sentinel);
			assert(original_found && original == ROOT_SENTINEL);
			free(original.data);
			print("S8 replaced policy root rejects broad ACL and preserves original directory \e[92mPASS\e[0m\n");

			redirect := tprint("%/fallback-redirect", root_name);
			assert(!!CreateDirectoryA(to_c_string(redirect,, temp), null));
			defer assert(!!RemoveDirectoryA(to_c_string(redirect,, temp)));

			create_store_fixture_junction(redirect, moved_root);
			redirect_attributes := GetFileAttributesA(to_c_string(redirect,, temp));
			assert(redirect_attributes != INVALID_FILE_ATTRIBUTES && (redirect_attributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0);
			aliased, aliased_found := read_entire_file(tprint("%/original.txt", redirect));
			assert(aliased_found && aliased == ROOT_SENTINEL);
			free(aliased.data);

			redirect_ok, redirect_value := Service.windows_path_value(redirect);
			assert(redirect_ok);
			defer free(redirect_value.code_units.data);

			redirect_root: Service.Store_Windows_Root;
			redirect_units := ([]u16).{redirect_value.code_units.count / 2, xx redirect_value.code_units.data};
			assert(Service.test_store_admit_windows_root(redirect_units, *redirect_root) == .UNSAFE_FILE);
			assert(!redirect_root.count && !redirect_root.lock);
			assert(GetFileAttributesA(to_c_string(tprint("%/owner.lock", moved_root),, temp)) == INVALID_FILE_ATTRIBUTES);
			print("S8 native junction refuses redirection into an outside private root PASS\n");
		}
		print("S8 fallback: contained startup opens and no store opens or reads after recovery lookup \e[92mPASS\e[0m\n");
		test_store_collection(root_name, units, *store_binding, *binding, offer.candidate_key);
		configuration.policy.limits.files = -1;
		issuer.next = 21;
		test_store_clear_recovery(root_name, configuration, *issuer, units, *store_binding, *binding, *offer);
		assert(GetFileAttributesA(to_c_string(protected_path,, temp)) == INVALID_FILE_ATTRIBUTES);
		assert(Service.bytes_equal(offer.source_bytes, xx "value :: 43;") && Service.bytes_equal(offer.context_descriptor, descriptor));
		configuration.policy.enabled = false;
		disabled_head_path := tprint("%/acl-false/head.txt", root_name);
		before_head, before_found := read_entire_file(disabled_head_path);
		assert(before_found);
		defer free(before_head);

		store_open_control_attempts = 0;
		Service.test_store_open_attempt = count_store_open_control;
		assert(Service.test_store_admit_windows_root(units, *contender) == .NONE);
		Service.test_store_open_attempt = null;
		assert(store_open_control_attempts >= 3);
		before_measured, before_usage := Service.test_store_measure_usage(*contender, {});
		assert(before_measured);
		Service.test_set_alternate_parser_producer(true);
		restore_filename_ok, restore_filename := Service.windows_path_value(tprint("%/lane.jai", root_name));
		assert(restore_filename_ok);
		restore_descriptor_ok, restore_descriptor := Service.syntax_context_descriptor(.{restore_filename, project, project});
		assert(restore_descriptor_ok);
		restore_context := Service.Context_Registration.{Service.context_id(restore_descriptor), restore_descriptor};
		restore_options := options;
		restore_options.contexts = [restore_context];
		issuer_calls := issuer.calls;
		mark_disabled_process_window(root_name, "policy", "begin");
		test_store_restore_retained_offer(root_name, service, restore_options, *proof, *binding, restore_context.identity, *offer);
		mark_disabled_process_window(root_name, "policy", "end");
		assert(issuer.calls == issuer_calls);
		configuration.policy.enabled = true;
		restore_options.store_policy = Service.disabled_store_policy();
		mark_disabled_process_window(root_name, "selector", "begin");
		test_store_restore_retained_offer(root_name, service, restore_options, *proof, *binding, restore_context.identity, *offer);
		mark_disabled_process_window(root_name, "selector", "end");
		assert(issuer.calls == issuer_calls);
		Service.test_set_alternate_parser_producer(false);
		after_measured, after_usage := Service.test_store_measure_usage(*contender, {});
		assert(after_measured && after_usage.files == before_usage.files && after_usage.bytes == before_usage.bytes);
		assert(Service.test_store_close_windows_root(*contender));
		after_head, after_found := read_entire_file(disabled_head_path);
		defer free(after_head);

		assert(after_found && after_head == before_head);
		print("S7 disabled selectors: retained restore, no writer epoch, unchanged head and inventory \e[92mPASS\e[0m\n");
		print("S7 disabled selectors: zero native store open attempts \e[92mPASS\e[0m\n");
		print("S7/S8 disabled and rejected-store sessions attempt no harness host file operation \e[92mPASS\e[0m\n");
		Service.free_recovery_offer(*offer);
		issuer.next = 22;
		test_store_reinitialise(root_name, configuration, *issuer, units, *store_binding);
		disk_budget := configuration.policy.limits.disk_bytes;
		if phase7_w5_configured {
			assert(Service.test_store_admit_windows_root(units, *contender) == .NONE);
			measured, existing := Service.test_store_measure_usage(*contender, {});
			assert(measured && existing.bytes > 0);
			assert(Service.test_store_close_windows_root(*contender));
			configuration.policy.limits.disk_bytes = existing.bytes.(s64);
		}
		issuer.next = 25;
		test_store_uncertain_shutdown(root_name, service, options, overlay, units, *store_binding);
		configuration.policy.limits.disk_bytes = disk_budget;
		issuer.next = 26;
		test_store_partial_quarantine(root_name, configuration, *issuer, units, *store_binding);

		assert(!!DeleteFileA(to_c_string(tprint("%/acl-false/head.txt", root_name),, temp)));
		assert(!!DeleteFileA(to_c_string(tprint("%/acl-false/descriptor.txt", root_name),, temp)));
		assert(delete_directory(tprint("%/acl-false/staging", root_name)));
		assert(delete_directory(tprint("%/acl-false/blobs", root_name)));
		assert(delete_directory(tprint("%/acl-false/quarantine", root_name)));
	}

	uncertain_head_path: string;
	uncertain_head_handle: HANDLE;
	uncertain_reconciling: HANDLE;
	maintenance_head_evidence_probe: *Wire_Allocation_Probe;
	maintenance_staged_head_name: string;
	maintenance_discard_attempts: s64;

	observe_maintenance_discard :: (operation: Service.Store_Staging_Attempt, parent: HANDLE, name: []u16, bytes: u32) {
		if operation == .DISCARD {
			assert(!!parent && !bytes && s8_open_name_is(name, maintenance_staged_head_name));
			maintenance_discard_attempts += 1;
		}
	}

	// Injects one maintenance failure at a time so cleanup can be attributed to its exact publication boundary.
	Maintenance_Staging_Fault :: enum {
		WRITE;		// Reject the staged payload write before bytes reach the new file.
		FLUSH;		// Reject the flush after the staged payload is written.
		INSTALL;	// Reject the rename that installs an immutable blob.
		REPLACE;	// Reject head replacement and reconcile against the previous head.
	}
	maintenance_staging_fault: Maintenance_Staging_Fault;
	maintenance_staging_fault_hits: s64;

	report_uncertain_fixture_head :: (sequence: u64) -> bool {
		assert(sequence == 1);
		return hold_uncertain_fixture_head();
	}

	hold_uncertain_fixture_head :: () -> bool {
		uncertain_head_handle = CreateFileA(to_c_string(uncertain_head_path,, temp), FILE_GENERIC_READ, 0);
		assert(uncertain_head_handle != INVALID_HANDLE_VALUE);
		return true;
	}

	observe_uncertain_reconciliation :: (checkpoint: Service.Store_Lane_Checkpoint) {
		if checkpoint == .RECONCILING {
			assert(!!SetEvent(uncertain_reconciling));
		}
	}

	test_store_uncertain_shutdown :: (
		root_name: string,
		service: *Service.Service,
		options: Service.Session_Options,
		overlay_template: Service.Document_Event,
		units: []u16,
		binding: *Service.Store_Record_Binding
	) {
		uncertain_head_path = tprint("%/acl-false/head.txt", root_name);
		uncertain_reconciling = CreateEventA(null, 1, 0, null);
		assert(!!uncertain_reconciling);
		defer CloseHandle(uncertain_reconciling);

		Service.test_store_report_uncertain_after_replace = report_uncertain_fixture_head;
		Service.test_store_lane_checkpoint = observe_uncertain_reconciliation;
		opened_ok, opened := Service.open_session(service, options);
		assert(opened_ok && opened.description.store_status.mode == .ENABLED);
		session := Service.session_of(service, opened.session);
		overlay := overlay_template;
		overlay.resulting_provider_revision = Service.provider_revision_id(options.provider_namespace, session.identities.session, overlay.document, xx "uncertain");
		defer free(overlay.resulting_provider_revision.data);

		accepted, receipt := Service.submit_source_batch(
			service,
			opened.session,
			{
				version = Service.INTERFACE_VERSION,
				session = session.identities.session,
				expected_frontier = session.provider.accepted_frontier,
				events = [overlay],
			}
		);
		assert(accepted);
		closing, shutdown := Service.request_shutdown(service, opened.session);
		assert(closing);
		assert(WaitForSingleObject(uncertain_reconciling, FIXTURE_WAIT_MS) == WAIT_OBJECT_0);
		polled, pending := Service.poll(service, shutdown);
		assert(polled && pending.kind == .PENDING);
		Service.free_observation(*pending);
		Service.with_lock(*session.gate, #code {
			assert(session.store_diagnostic == .PUBLICATION_UNCERTAIN);
			session.faults.step_wait_clock = true;
		});
		waited, expired := Service.wait(service, shutdown, .{clock_identity = service.clock_identity, nanoseconds = 1});
		Service.with_lock(*session.gate, #code {
			assert(session.faults.wait_clock_ns == 2);
			session.faults.step_wait_clock = false;
		});
		assert(waited && expired.timed_out && expired.observation.kind == .PENDING && expired.observation.phase == .DRAINING);
		Service.free_observation(*expired.observation);
		owner: Service.Store_Windows_Root;
		assert(Service.test_store_admit_windows_root(units, *owner) == .CONTENDED && !owner.lock);
		assert(uncertain_head_handle != null && uncertain_head_handle != INVALID_HANDLE_VALUE);
		head_read, proposed_head := Service.test_store_read_open_file(uncertain_head_handle, 65536, context.allocator);
		assert(head_read == .NONE && proposed_head.count);

		defer free(proposed_head.data);
		assert(!!CloseHandle(uncertain_head_handle));
		uncertain_head_handle = null;
		assert(thread_is_done(*session.reaper, FIXTURE_WAIT_MS.(s32)));
		stopped, terminal := Service.wait(service, shutdown, .{clock_identity = service.clock_identity, nanoseconds = FOREVER});
		assert(stopped && terminal.observation.kind == .SHUTDOWN);
		Service.test_store_report_uncertain_after_replace = null;
		Service.test_store_lane_checkpoint = null;
		persistence := terminal.observation.persistence_status;
		assert(persistence.mode == .DEGRADED && !persistence.acknowledged_frontier);
		expected_diagnostic := ifx phase7_w5_configured
			then Service.Store_Diagnostic.OVERSIZED_ADMISSION
			else .PUBLICATION_UNCERTAIN;

		assert(persistence.diagnostics.count == 1 && persistence.diagnostics.codes[0] == expected_diagnostic);
		assert(Service.test_store_admit_windows_root(units, *owner) == .NONE);
		reconciled_head, found := read_entire_file(uncertain_head_path);
		defer free(reconciled_head);

		assert(found && reconciled_head == proposed_head.(string));
		failure, manifest := Service.test_store_read_committed_manifest(*owner, binding, {});
		assert(failure == .NONE && manifest.values[9].number == 25 && manifest.values[10].number == 1);
		assert(Service.bytes_equal(manifest.values[11].bytes, receipt.frontier));
		Service.free_store_wire_decoded(*manifest);
		assert(Service.test_store_close_windows_root(*owner));
		assert(Service.release(service, receipt.ticket));
		assert(Service.release(service, shutdown));
		assert(Service.release(service, opened.session));
	}

	store_open_control_attempts: s64;

	count_store_open_control :: (parent: HANDLE, name: []u16, access: u32, disposition: u32, directory: bool) {
		assert(name.count > 0);
		store_open_control_attempts += 1;
	}

	reject_store_open_attempt :: (parent: HANDLE, name: []u16, access: u32, disposition: u32, directory: bool) {
		assert(false, "Unexpected native store file open (parent %, disposition %)", parent, disposition);
	}

	set_reject_store_mutations :: (enabled: bool) {
		if !enabled {
			Service.test_store_collection_delete_attempt = null;
			Service.test_store_staging_attempt = null;
			Service.test_store_rename_attempt = null;
			return;
		}


		assert(!Service.test_store_collection_delete_attempt && !Service.test_store_staging_attempt && !Service.test_store_rename_attempt);
		Service.test_store_collection_delete_attempt = (parent: HANDLE, file: HANDLE, name: []u16) {
			assert(false, "Unexpected native collection delete attempt");
		};
		Service.test_store_staging_attempt = (operation: Service.Store_Staging_Attempt, parent: HANDLE, name: []u16, bytes: u32) {
			assert(false, "Unexpected native staging attempt: %", operation);
		};
		Service.test_store_rename_attempt = (source_parent: HANDLE, source: []u16, target_parent: HANDLE, target: []u16, replace: bool) {
			assert(false, "Unexpected native store rename attempt");
		};
	}

	set_reject_store_reads :: (enabled: bool) {
		if !enabled {
			Service.test_store_metadata_attempt = null;
			Service.test_store_file_information_attempt = null;
			Service.test_store_file_rewind_attempt = null;
			Service.test_store_file_read_attempt = null;
			return;
		}


		assert(!Service.test_store_metadata_attempt && !Service.test_store_file_information_attempt && !Service.test_store_file_rewind_attempt && !Service.test_store_file_read_attempt);
		Service.test_store_metadata_attempt = (operation: Service.Store_Metadata_Attempt, handle: HANDLE, path: []u16) {
			assert(false, "Unexpected native store metadata attempt: %", operation);
		};
		Service.test_store_file_information_attempt = (handle: HANDLE, class: FILE_INFO_BY_HANDLE_CLASS, capacity: u32) {
			assert(false, "Unexpected native store file information attempt: %", class);
		};
		Service.test_store_file_rewind_attempt = (handle: HANDLE) {
			assert(false, "Unexpected native store file rewind attempt");
		};
		Service.test_store_file_read_attempt = (handle: HANDLE, requested: u32) {
			assert(false, "Unexpected native store file data read attempt");
		};
	}

	metadata_drive: u16;
	metadata_counts: [4]s64;
	metadata_volume_handle: HANDLE;
	metadata_security_handle: HANDLE;

	observe_root_metadata :: (operation: Service.Store_Metadata_Attempt, handle: HANDLE, path: []u16) {
		if operation == {
			case .DRIVE_LOOKUP;
				assert(!handle && path.count == 3 && path[0] == metadata_drive && path[1] == #char ":" && path[2] == #char "\\");
			case .VOLUME_DEVICE;
				assert(handle && !path.count);
				metadata_volume_handle = handle;
			case .VOLUME_FILESYSTEM;
				assert(handle && !path.count && handle == metadata_volume_handle);
			case .SECURITY;
				assert(handle && !path.count && handle == metadata_volume_handle);
				metadata_security_handle = handle;
		}
		metadata_counts[operation] += 1;
	}

	s8_expected_root: [512]u16;
	s8_expected_root_count: s64;
	s8_expected_volume: []u16;
	s8_startup_opens: s64;
	// Selects the point at which the test expects startup to stop inspecting the store.
	S8_Startup_Stop :: enum {
		RECOVERY;	// Allow recovery inspection after validating the store layout.
		ROOT;		// Stop on the store root check.
		OWNER_LOCK; // Stop on the ownership lock check.
		HEAD;		// Stop on the head record check.
		DESCRIPTOR; // Stop on the descriptor check.
	}
	s8_startup_stop: S8_Startup_Stop;
	s8_object_opens: s64;
	s8_expected_startup_keys: []Service.Digest_128;
	s8_read_path: [512]u16;
	s8_read_path_count: s64;
	s8_read_handle: HANDLE;
	s8_startup_reads: s64;

	s8_path_prefix :: (prefix: []u16, path: []u16) -> bool {
		if prefix.count > path.count {
			return false;
		}


		for prefix {
			actual := path[it_index];
			expected := it;
			if actual >= #char "A" && actual <= #char "Z" {
				actual |= 0x20;
			}
			if expected >= #char "A" && expected <= #char "Z" {
				expected |= 0x20;
			}
			if actual != expected {
				return false;
			}
		}


		return true;
	}

	s8_open_name_is :: (name: []u16, expected: string) -> bool {
		if name.count != expected.count {
			return false;
		}


		for name {
			if it != expected[it_index] {
				return false;
			}
		}


		return true;
	}

	check_s8_startup_open :: (parent: HANDLE, name: []u16, access: u32, disposition: u32, directory: bool) {
		FILE_OPEN :: 1;
		FILE_OPEN_IF :: 3;
		FILE_NAME_OPENED :: 8;
		SYNCHRONIZE_ACCESS :: 0x00100000;
		s8_startup_opens += 1;
		if !parent {
			assert(s8_startup_opens == 1 && disposition == OPEN_EXISTING && directory);
			assert(name.count == s8_expected_volume.count && s8_path_prefix(s8_expected_volume, name));
			assert(access == (FILE_GENERIC_READ | FILE_GENERIC_EXECUTE | SYNCHRONIZE_ACCESS).(u32));
			return;
		}


		assert(name.count && name.count < 256);
		assert(!(name.count == 1 && name[0] == #char ".") && !(name.count == 2 && name[0] == #char "." && name[1] == #char "."));
		for name {
			assert(it && it != #char "/" && it != #char "\\" && it != #char ":");
		}
		parent_path: [512]u16;
		count := GetFinalPathNameByHandleW(parent, parent_path.data, parent_path.count, FILE_NAME_OPENED).(s64);
		assert(count >= 7 && count < parent_path.count);
		parent_units := ([]u16).{count - 4, parent_path.data + 4};
		root_units := ([]u16).{s8_expected_root_count, s8_expected_root.data};
		if parent_units.count < root_units.count && s8_path_prefix(parent_units, root_units) {
			offset := parent_units.count;
			if parent_units[offset - 1] != #char "\\" {
				assert(root_units[offset] == #char "\\");
				offset += 1;
			}
			remaining := ([]u16).{root_units.count - offset, root_units.data + offset};
			assert(disposition == FILE_OPEN && directory && s8_path_prefix(name, remaining));
			assert(name.count == remaining.count || remaining[name.count] == #char "\\");
			return;
		}


		assert(s8_path_prefix(root_units, parent_units));
		assert(parent_units.count == root_units.count || parent_units[root_units.count] == #char "\\");
		s8_object_opens += 1;
		at_root := parent_units.count == root_units.count;
		assert(s8_startup_stop != .ROOT, "Broad ACL admitted a store object open");
		if s8_object_opens == 1 {
			assert(at_root && !directory && disposition == FILE_OPEN_IF && s8_open_name_is(name, "owner.lock"));
			assert(access == (FILE_GENERIC_READ | FILE_GENERIC_WRITE | SYNCHRONIZE_ACCESS).(u32));
			return;
		}


		assert(disposition == FILE_OPEN && s8_startup_stop != .OWNER_LOCK);
		expected_access := (FILE_GENERIC_READ | SYNCHRONIZE_ACCESS).(u32);
		if directory {
			expected_access |= FILE_GENERIC_WRITE | FILE_GENERIC_EXECUTE;
		}
		assert(access == expected_access);
		assert(!s8_read_path_count && !s8_read_handle);
		if !directory {
			assert(parent_units.count + 1 + name.count <= s8_read_path.count);
			memcpy(s8_read_path.data, parent_units.data, parent_units.count * size_of(u16));
			s8_read_path[parent_units.count] = #char "\\";
			memcpy(s8_read_path.data + parent_units.count + 1, name.data, name.count * size_of(u16));
			s8_read_path_count = parent_units.count + 1 + name.count;
		}
		layout := string.["staging", "blobs", "head.txt"];
		if s8_object_opens <= 4 {
			assert(at_root && directory == (s8_object_opens < 4) && s8_open_name_is(name, layout[s8_object_opens - 2]));
			return;
		}


		assert(s8_startup_stop != .HEAD);
		if s8_object_opens == 8 {
			assert(at_root && !directory && s8_open_name_is(name, "descriptor.txt"));
			return;
		}


		assert(s8_startup_stop == .RECOVERY || (s8_startup_stop == .DESCRIPTOR && s8_object_opens < 8));
		index := (ifx s8_object_opens < 8 then s8_object_opens - 5 else s8_object_opens - 6);
		assert(index / 3 < s8_expected_startup_keys.count);
		key := s8_expected_startup_keys[index / 3];
		DIGITS :: "0123456789ABCDEF";
		shard := u8.[DIGITS[key.bytes[0] / 16], DIGITS[key.bytes[0] % 16]];
		relative := ([]u16).{parent_units.count - root_units.count, parent_units.data + root_units.count};
		if index % 3 == {
			case 0; assert(at_root && directory && s8_open_name_is(name, "blobs"));
			case 1; assert(directory && s8_open_name_is(relative, "\\blobs") && s8_open_name_is(name, shard.(string)));
			case 2;
				assert(!directory && s8_open_name_is(relative, tprint("%%", "\\blobs\\", shard.(string))));
				file, _ := store_fixture_blob_path("", key);
				assert(s8_open_name_is(name, slice(file, file.count - 36, 36)));
		}
	}

	check_s8_startup_rewind :: (handle: HANDLE) {
		FILE_NAME_OPENED :: 8;
		assert(s8_read_path_count > 0 && !s8_read_handle);
		path: [512]u16;
		count := GetFinalPathNameByHandleW(handle, path.data, path.count, FILE_NAME_OPENED).(s64);
		assert(count == s8_read_path_count + 4 && count < path.count);
		assert(s8_path_prefix(.{s8_read_path_count, s8_read_path.data}, .{count - 4, path.data + 4}));
		s8_read_handle = handle;
	}

	check_s8_startup_read :: (handle: HANDLE, requested: u32) {
		assert(handle && handle == s8_read_handle);
		standard: FILE_STANDARD_INFO;
		assert(!!GetFileInformationByHandleEx(handle, .FileStandardInfo, *standard, size_of(FILE_STANDARD_INFO)));
		assert(requested > 0 && requested < (1 << 20) && standard.EndOfFile.QuadPart == requested.(s64));
		s8_read_handle = null;
		s8_read_path_count = 0;
		s8_startup_reads += 1;
	}

	create_store_fixture_junction :: (path: string, target: string) {
		// Mirrors the native mount-point buffer used to prepare a junction fixture.
		Mount_Point :: struct {
			tag:				u32;
			length:				u16;
			reserved:			u16;
			substitute_offset:	u16;
			substitute_length:	u16;
			print_offset:		u16;
			print_length:		u16;
			paths:				[1024]u16;
		}
		path_wide: [512]u16;
		target_wide: [512]u16;
		path_count := MultiByteToWideChar(0, 0, to_c_string(path,, temp), -1, path_wide.data, path_wide.count);
		target_count := MultiByteToWideChar(0, 0, to_c_string(target,, temp), -1, target_wide.data, target_wide.count);
		assert(path_count > 1 && target_count > 1);
		for 0..target_count - 2 {
			if target_wide[it] == #char "/" {
				target_wide[it] = #char "\\";
			}
		}
		prefix := u16.[#char "\\", #char "?", #char "?", #char "\\"];
		mount := Mount_Point.{tag = 0xA0000003};
		mount.substitute_length = (2 * (prefix.count + target_count - 1)).(u16);
		mount.print_offset = mount.substitute_length + 2;
		mount.print_length = (2 * (target_count - 1)).(u16);
		mount.length = 8 + mount.print_offset + mount.print_length + 2;
		assert(mount.length + 8 <= size_of(Mount_Point));
		memcpy(mount.paths.data, prefix.data, size_of(type_of(prefix)));
		memcpy(mount.paths.data + prefix.count, target_wide.data, target_count * size_of(u16));
		memcpy(mount.paths.data + mount.print_offset / 2, target_wide.data, target_count * size_of(u16));
		OPEN_REPARSE_POINT :: 0x00200000;
		handle := CreateFileW(path_wide.data, FILE_GENERIC_WRITE, 0, null, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | OPEN_REPARSE_POINT);
		assert(handle != INVALID_HANDLE_VALUE);
		defer assert(!!CloseHandle(handle));

		SET_REPARSE_POINT :: 0x000900A4;
		written: u32;
		assert(!!DeviceIoControl(handle, SET_REPARSE_POINT, *mount, xx (mount.length + 8), null, 0, *written, null), "Creating the junction failed: %", GetLastError());
	}

	reject_session_host_file_attempt :: (operation: Service.Host_File_Attempt, path: string) {
		assert(false, "Unexpected harness host file attempt % at %", operation, path);
	}

	test_store_restore_retained_offer :: (
		root_name: string,
		service: *Service.Service,
		options: Service.Session_Options,
		proof: *Service.Store_Continuity_Proof,
		binding: *Service.Document_Binding,
		context_identity: []u8,
		offer: *Service.Recovery_Offer
	) {
		assert(!Service.test_store_open_attempt);
		Service.test_store_open_attempt = reject_store_open_attempt;
		defer Service.test_store_open_attempt = null;

		assert(!Service.test_host_file_attempt);
		Service.test_host_file_attempt = reject_session_host_file_attempt;
		defer Service.test_host_file_attempt = null;

		set_reject_store_mutations(true);
		defer set_reject_store_mutations(false);

		set_reject_store_reads(true);
		defer set_reject_store_reads(false);

		opened_ok, opened := Service.open_session(service, options);
		assert(opened_ok && opened.description.store_status.mode == .DISABLED);
		run_store_lock_child(tprint("%/acl-false", root_name), CHILD_LOCK_CONTENDED);
		session := Service.session_of(service, opened.session);
		assert(!session.store && !opened.description.store_status.acknowledged_frontier);
		frontier := session.provider.accepted_frontier;
		assert(Service.find_recovery_offer(service, opened.session, proof, binding.document) == .MISS);
		assert(Service.bytes_equal(session.provider.accepted_frontier, frontier));
		assert(!Service.find_document(session.provider, binding.document));
		revision := Service.provider_revision_id(options.provider_namespace, session.identities.session, binding.document, xx "restore");
		defer free(revision.data);

		restore := Service.Document_Event.{
			kind = .RESTORE_OVERLAY,
			document = binding.document,
			binding = binding,
			source_context = context_identity,
			resulting_provider_revision = revision,
			restore_overlay = {
				source = {.INLINE_BYTES, offer.source_bytes},
				recovery_candidate = offer.candidate_key.bytes,
				host_confirmation = {
					host_authority = options.host_authority,
					confirmation_token = xx "explicit restart restore",
					document = binding.document,
					action = .RESTORE,
					source_revision = offer.source_revision,
					recovery_candidate = xx "mismatched candidate",
				},
			},
		};
		batch := Service.Source_Batch.{
			version = Service.INTERFACE_VERSION,
			session = session.identities.session,
			expected_frontier = session.provider.accepted_frontier,
			events = {1, *restore},
		};
		denied, _, error := Service.submit_source_batch(service, opened.session, batch);
		assert(!denied && error.code == .INVALID_ARGUMENT && error.rule == .INVALID_CONFIRMATION);
		assert(Service.bytes_equal(batch.expected_frontier, session.provider.accepted_frontier));
		assert(!Service.find_document(session.provider, binding.document));
		restore.restore_overlay.host_confirmation.recovery_candidate = offer.candidate_key.bytes;
		restore.source_context = offer.context_identity;
		old_context_accepted, _, _ := Service.submit_source_batch(service, opened.session, batch);
		assert(!old_context_accepted && Service.bytes_equal(batch.expected_frontier, session.provider.accepted_frontier));
		assert(!Service.find_document(session.provider, binding.document));
		restore.source_context = context_identity;
		accepted, receipt := Service.submit_source_batch(service, opened.session, batch);
		assert(accepted && !Service.bytes_equal(receipt.frontier, batch.expected_frontier));
		live := Service.find_document(session.provider, binding.document);
		assert(live && live.has_overlay && Service.bytes_equal(live.overlay.source.bytes, offer.source_bytes));
		retained: Service.Handle(.RESULT);
		test_store_syntax_fallback(service, session, receipt.ticket, binding.document, tprint("%/lane.jai", root_name), "value :: 43;", *retained);
		closing, shutdown := Service.request_shutdown(service, opened.session);
		assert(closing);
		stopped, terminal := Service.wait(service, shutdown, .{clock_identity = service.clock_identity, nanoseconds = 0xFFFFFFFFFFFFFFFF});
		assert(stopped && terminal.observation.kind == .SHUTDOWN && terminal.observation.persistence_status.mode == .DISABLED);
		assert(!terminal.observation.persistence_status.acknowledged_frontier);
		Service.free_observation(*terminal.observation);
		assert(Service.release(service, receipt.ticket));
		assert(Service.release(service, shutdown));
		assert(Service.release(service, opened.session));
		read, snapshot := Service.read_result(service, retained);
		assert(read);
		reconstructed := Parser.reconstruct_source(*snapshot.backing.owner.parsed);
		defer free(reconstructed.data);

		assert(Service.bytes_equal(xx reconstructed, offer.source_bytes));
		assert(Service.release(service, retained));
		valid, _, invalid := Service.read_result(service, retained);
		assert(!valid && invalid.code == .INVALID_HANDLE);
	}

	s8_trace_window: s64;

	test_store_degraded_fallback :: (
		root_name: string,
		service: *Service.Service,
		options: Service.Session_Options,
		proof: *Service.Store_Continuity_Proof,
		overlay_template: Service.Document_Event,
		candidate_key: Service.Digest_128,
		check_unchanged_head := false,
		source_present := true,
		reject_before_open := false,
		store_leaf := "acl-false",
		startup_stop: S8_Startup_Stop = .RECOVERY
	) {
		CORRUPT_BYTES :: "corrupt recovery artifact";
		LIVE_BYTES :: "value :: #run 6 * 7;";
		DISK_BYTES :: "value :: -1;";
		source_path := tprint("%/lane.jai", root_name);
		native_source_path := tprint("%", source_path);
		assert(GetFileAttributesA(to_c_string(native_source_path,, temp)) == INVALID_FILE_ATTRIBUTES && GetLastError() == ERROR_FILE_NOT_FOUND);
		if source_present {
			write_store_fixture(native_source_path, DISK_BYTES, CREATE_NEW);
		}

		path, _ := store_fixture_blob_path(root_name, candidate_key);
		observed_path := ifx check_unchanged_head
			then tprint("%/acl-false/head.txt", root_name)
			else path;
		original, present := read_entire_file(observed_path);
		assert(present && original.count);
		defer free(original.data);

		if !check_unchanged_head {
			write_store_fixture(path, CORRUPT_BYTES, TRUNCATE_EXISTING);
		}
		overlay := overlay_template;

		s8_trace_window += 1;
		begin_marker := tprint("%/s8-begin-%", root_name, s8_trace_window);
		end_marker := tprint("%/s8-end-%", root_name, s8_trace_window);
		assert(GetFileAttributesA(to_c_string(begin_marker,, temp)) == INVALID_FILE_ATTRIBUTES && GetLastError() == ERROR_FILE_NOT_FOUND);
		if phase7_process_observed {
			mark_process_window(tprint("S8-%", s8_trace_window), true);
		}
		assert(!Service.test_store_open_attempt);
		defer Service.test_store_open_attempt = null;

		assert(!Service.test_host_file_attempt);
		Service.test_host_file_attempt = reject_session_host_file_attempt;
		defer Service.test_host_file_attempt = null;

		set_reject_store_mutations(true);
		defer set_reject_store_mutations(false);

		expected_path := tprint("%/%", root_name, store_leaf);
		path_ok, wide_path := Service.windows_path_value(expected_path);
		assert(path_ok);
		defer free(wide_path.code_units.data);

		terminated: [512]u16;
		assert(wide_path.code_units.count < size_of(type_of(terminated)));
		memcpy(terminated.data, wide_path.code_units.data, wide_path.code_units.count);
		s8_expected_root_count = GetFullPathNameW(terminated.data, s8_expected_root.count, s8_expected_root.data, null).(s64);
		assert(s8_expected_root_count > 0 && s8_expected_root_count < s8_expected_root.count);
		volume: [64]u16;
		if !reject_before_open {
			assert(s8_expected_root_count >= 3 && s8_expected_root[1] == #char ":" && s8_expected_root[2] == #char "\\");
			drive := u16.[s8_expected_root[0], s8_expected_root[1], s8_expected_root[2], 0];
			assert(!!GetVolumeNameForVolumeMountPointW(drive.data, volume.data, volume.count));
			count := 0;
			while count < volume.count && volume[count] {
				count += 1;
			}

			assert(count > 0 && count < volume.count);
			s8_expected_volume = .{count, volume.data};
		}

		defer s8_expected_volume = .{};

		s8_startup_opens = 0;
		s8_object_opens = 0;
		s8_startup_reads = 0;
		assert(!s8_read_path_count && !s8_read_handle);
		s8_startup_stop = startup_stop;
		Service.test_store_open_attempt = ifx reject_before_open
			then reject_store_open_attempt
			else check_s8_startup_open;
		if reject_before_open {
			set_reject_store_reads(true);
		} else {
			assert(!Service.test_store_file_rewind_attempt && !Service.test_store_file_read_attempt);
			Service.test_store_file_rewind_attempt = check_s8_startup_rewind;
			Service.test_store_file_read_attempt = check_s8_startup_read;
		}
		defer set_reject_store_reads(false);

		opened_ok, opened := Service.open_session(service, options);
		assert(opened_ok && opened.description.store_status.mode == .DEGRADED);
		assert(!opened.description.store_status.acknowledged_frontier);
		session := Service.session_of(service, opened.session);
		if check_unchanged_head {
			diagnostics := opened.description.store_status.diagnostics;
			assert(!session.store && diagnostics.count == 1 && diagnostics.codes[0] == .UNAVAILABLE);
		}
		assert(Service.find_recovery_offer(service, opened.session, proof, overlay.document) != .OFFERED);
		assert(reject_before_open || s8_startup_opens > 1);
		assert(!s8_read_path_count && !s8_read_handle);
		if startup_stop == {
			case .RECOVERY;		assert(s8_object_opens == (ifx reject_before_open then 0 else 23) && s8_startup_reads == (ifx reject_before_open then 0 else 8));
			case .ROOT;			assert(!s8_object_opens && !s8_startup_reads);
			case .OWNER_LOCK;	assert(s8_object_opens == 1 && !s8_startup_reads);
			case .HEAD;			assert(s8_object_opens == 4 && s8_startup_reads == 1);
			case .DESCRIPTOR;	assert(s8_object_opens == 8 && s8_startup_reads == 3);
		}
		Service.test_store_open_attempt = reject_store_open_attempt;
		if !reject_before_open {
			set_reject_store_reads(false);
			set_reject_store_reads(true);
		}

		assert(!Service.find_document(session.provider, overlay.document));
		overlay.source.bytes = xx LIVE_BYTES;
		overlay.resulting_provider_revision = Service.provider_revision_id(options.provider_namespace, session.identities.session, overlay.document, xx "fresh");
		accepted, receipt := Service.submit_source_batch(
			service,
			opened.session,
			{
				version = Service.INTERFACE_VERSION,
				session = session.identities.session,
				expected_frontier = session.provider.accepted_frontier,
				events = [overlay],
			}
		);
		assert(accepted);
		test_store_syntax_fallback(service, session, receipt.ticket, overlay.document, source_path, LIVE_BYTES);
		closing, shutdown := Service.request_shutdown(service, opened.session);
		assert(closing);
		stopped, terminal := Service.wait(service, shutdown, .{clock_identity = service.clock_identity, nanoseconds = 0xFFFFFFFFFFFFFFFF});
		assert(stopped && terminal.observation.kind == .SHUTDOWN);
		persistence := terminal.observation.persistence_status;
		assert(persistence.mode == .DEGRADED && !persistence.acknowledged_frontier);
		assert(persistence.diagnostics.count == 1 && persistence.diagnostics.codes[0] == .UNAVAILABLE);
		assert(Service.release(service, receipt.ticket));
		assert(Service.release(service, shutdown));
		assert(Service.release(service, opened.session));
		Service.test_store_open_attempt = null;
		assert(GetFileAttributesA(to_c_string(end_marker,, temp)) == INVALID_FILE_ATTRIBUTES && GetLastError() == ERROR_FILE_NOT_FOUND);
		if phase7_process_observed {
			mark_process_window(tprint("S8-%", s8_trace_window), false);
		}
		print("S8 trace window % pid=% root=%\n", s8_trace_window, GetCurrentProcessId(), root_name);
		if source_present {
			disk_source, disk_found := read_entire_file(source_path);
			assert(disk_found && disk_source == DISK_BYTES);
			free(disk_source.data);
			assert(!!DeleteFileA(to_c_string(native_source_path,, temp)));
		} else {
			assert(GetFileAttributesA(to_c_string(native_source_path,, temp)) == INVALID_FILE_ATTRIBUTES && GetLastError() == ERROR_FILE_NOT_FOUND);
		}
		remaining, still_present := read_entire_file(observed_path);
		expected := ifx check_unchanged_head
			then original
			else CORRUPT_BYTES;
		assert(still_present && remaining == expected);
		free(remaining.data);
		if !check_unchanged_head {
			write_store_fixture(path, original, TRUNCATE_EXISTING);
		}
	}

	verify_fixture_reinitialise :: (request: *Service.Store_Maintenance_Request, data: *void) -> bool {
		return request.action == .REINITIALISE && Service.bytes_equal(request.host_confirmation, xx "preserve this damage");
	}

	verify_fixture_quarantine_deletion :: (request: *Service.Store_Maintenance_Request, data: *void) -> bool {
		return request.action == .DELETE_QUARANTINE && Service.bytes_equal(request.host_confirmation, xx "remove only these epochs");
	}

	deny_quarantine_descriptor_move :: (request: *Service.Store_Maintenance_Request, data: *void) -> bool {
		if !verify_fixture_reinitialise(request, null) {
			return false;
		}


		denial := data.(*Quarantine_Move_Denial);
		denial.handle = CreateFileA(to_c_string(denial.path,, temp), FILE_GENERIC_READ, 0);
		return denial.handle != INVALID_HANDLE_VALUE;
	}

	test_store_partial_quarantine :: (
		root_name: string,
		configuration: Service.Store_Policy_Registration,
		issuer: *Writer_Epoch_Fixture,
		units: []u16,
		binding: *Service.Store_Record_Binding
	) {
		head_path := tprint("%/acl-false/head.txt", root_name);
		old_head, had_head := read_entire_file(head_path);
		assert(had_head && old_head.count);
		defer free(old_head.data);

		descriptor_path := tprint("%/acl-false/descriptor.txt", root_name);
		old_descriptor, present := read_entire_file(descriptor_path);
		assert(present && old_descriptor.count);
		defer free(old_descriptor.data);

		request := Service.Store_Maintenance_Request.{version = Service.STORE_MAINTENANCE_SCHEMA, store_namespace = binding.store_namespace};
		previous := Service.maintain_store(configuration, 7, *request);
		assert(previous.state == .NO_CHANGE && previous.commit.count);
		defer assert(Service.free_store_maintenance(*previous));

		request.action = .REINITIALISE;
		request.expected_commit = previous.commit;
		request.host_confirmation = xx "preserve this damage";
		denial := Quarantine_Move_Denial.{path = descriptor_path};
		partial := Service.maintain_store(configuration, 7, *request, deny_quarantine_descriptor_move, *denial);
		assert(denial.handle && denial.handle != INVALID_HANDLE_VALUE && !!CloseHandle(denial.handle));
		assert(partial.state == .PARTIAL && !partial.commit.count && partial.quarantine_epoch == 26 && !partial.cleanup_complete);
		assert(partial.diagnostics.count == 1 && partial.diagnostics.codes[0] == .CLEANUP_INCOMPLETE);
		assert(Service.free_store_maintenance(*partial));
		assert(GetFileAttributesA(to_c_string(head_path,, temp)) == INVALID_FILE_ATTRIBUTES && GetFileAttributesA(to_c_string(descriptor_path,, temp)) != INVALID_FILE_ATTRIBUTES);
		preserved_head, found_head := read_entire_file(tprint("%/acl-false/quarantine/000000000000001A/head.txt", root_name));
		assert(found_head && preserved_head == old_head);
		free(preserved_head.data);
		assert(Service.maintain_store(configuration, 7, *request, verify_fixture_reinitialise).state == .REJECTED);

		request.action = .INSPECT;
		request.expected_commit = {};
		observed := Service.maintain_store(configuration, 7, *request);
		assert(observed.state == .NO_CHANGE && observed.damage_fingerprint.count && !observed.commit.count);
		defer assert(Service.free_store_maintenance(*observed));

		issuer.next = 27;
		request.action = .REINITIALISE;
		request.damage_fingerprint = observed.damage_fingerprint;
		result := Service.maintain_store(configuration, 7, *request, verify_fixture_reinitialise);
		assert(result.state == .COMMITTED && result.quarantine_epoch == 27);
		defer assert(Service.free_store_maintenance(*result));

		prefix := tprint("%/acl-false/quarantine/000000000000001B", root_name);
		assert(GetFileAttributesA(to_c_string(tprint("%/head.txt", prefix),, temp)) == INVALID_FILE_ATTRIBUTES);
		preserved, found := read_entire_file(tprint("%/descriptor.txt", prefix));
		assert(found && preserved == old_descriptor);
		free(preserved.data);
		root: Service.Store_Windows_Root;
		assert(Service.test_store_admit_windows_root(units, *root) == .NONE);
		defer assert(Service.test_store_close_windows_root(*root));

		failure, manifest := Service.test_store_read_committed_manifest(*root, binding, {});
		assert(failure == .NONE && manifest.values[9].number == 27 && !manifest.values[12].number);
		Service.free_store_wire_decoded(*manifest);
	}

	test_store_reinitialise :: (
		root_name: string,
		configuration: Service.Store_Policy_Registration,
		issuer: *Writer_Epoch_Fixture,
		units: []u16,
		binding: *Service.Store_Record_Binding
	) {
		DAMAGE_OBSERVATION :: "jai-cache-interface/1/StoreDamageObservation";
		FIRST_DAMAGE :: "first damaged head";
		DAMAGE :: "different damaged head";

		head := tprint("%/acl-false/head.txt", root_name);
		saved_head := tprint("%/saved-head.txt", root_name);
		assert(!!MoveFileA(to_c_string(head,, temp), to_c_string(saved_head,, temp)));
		request := Service.Store_Maintenance_Request.{version = Service.STORE_MAINTENANCE_SCHEMA, store_namespace = binding.store_namespace};
		missing_head := Service.maintain_store(configuration, 7, *request);
		defer assert(Service.free_store_maintenance(*missing_head));

		missing_variant := Service.make_key("variant", xx DAMAGE_OBSERVATION, xx "MISSING");
		defer free(missing_variant.data);

		missing_key := Service.make_key("store-damage", binding.store_namespace, missing_variant);
		defer free(missing_key.data);

		assert(missing_head.state == .NO_CHANGE && !missing_head.commit.count && Service.bytes_equal(missing_head.damage_fingerprint, missing_key));
		assert(!!MoveFileA(to_c_string(saved_head,, temp), to_c_string(head,, temp)));

		write_store_fixture(head, FIRST_DAMAGE, CREATE_ALWAYS);
		first := Service.maintain_store(configuration, 7, *request);
		assert(first.state == .NO_CHANGE && first.damage_fingerprint.count && !first.commit.count);
		defer assert(Service.free_store_maintenance(*first));

		present_bytes := Service.make_key("bytes", xx FIRST_DAMAGE);
		defer free(present_bytes.data);

		present_variant := Service.make_key("variant", xx DAMAGE_OBSERVATION, xx "PRESENT", present_bytes);
		defer free(present_variant.data);

		present_key := Service.make_key("store-damage", binding.store_namespace, present_variant);
		defer free(present_key.data);

		assert(Service.bytes_equal(first.damage_fingerprint, present_key) && !Service.bytes_equal(first.damage_fingerprint, missing_head.damage_fingerprint));

		write_store_fixture(head, DAMAGE, CREATE_ALWAYS);
		calls := issuer.calls;
		request.action = .REINITIALISE;
		request.host_confirmation = xx "preserve this damage";
		request.damage_fingerprint = missing_head.damage_fingerprint;
		assert(Service.maintain_store(configuration, 7, *request, verify_fixture_reinitialise).state == .REJECTED && issuer.calls == calls);
		request.damage_fingerprint = first.damage_fingerprint;
		stale := Service.maintain_store(configuration, 7, *request, verify_fixture_reinitialise);
		assert(stale.state == .REJECTED && issuer.calls == calls);

		request.action = .INSPECT;
		request.damage_fingerprint = {};
		current := Service.maintain_store(configuration, 7, *request);
		assert(current.state == .NO_CHANGE && !Service.bytes_equal(first.damage_fingerprint, current.damage_fingerprint));
		defer assert(Service.free_store_maintenance(*current));

		request.action = .REINITIALISE;
		request.damage_fingerprint = current.damage_fingerprint;
		repaired := Service.maintain_store(configuration, 7, *request, verify_fixture_reinitialise);
		assert(repaired.state == .COMMITTED && repaired.quarantine_epoch == 22 && issuer.calls == calls + 1);
		defer assert(Service.free_store_maintenance(*repaired));

		preserved := tprint("%/acl-false/quarantine/0000000000000016/head.txt", root_name);
		file := CreateFileA(to_c_string(preserved,, temp), FILE_GENERIC_READ, FILE_SHARE_READ, null, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL);
		assert(file != INVALID_HANDLE_VALUE);
		failure, original := Service.test_store_read_open_file(file, 1024, context.allocator);
		CloseHandle(file);
		assert(failure == .NONE && Service.bytes_equal(original, xx DAMAGE));
		free(original.data);

		root: Service.Store_Windows_Root;
		assert(Service.test_store_admit_windows_root(units, *root) == .NONE);
		defer assert(Service.test_store_close_windows_root(*root));

		read_failure, manifest := Service.test_store_read_committed_manifest(*root, binding, {});
		assert(read_failure == .NONE && !manifest.values[12].number && manifest.values[9].number == 22);
		Service.free_store_wire_decoded(*manifest);
		measured, usage := Service.test_store_measure_usage(*root, {});
		assert(measured && usage.files > 4);
		assert(usage.quarantine_bytes >= DAMAGE.count.(u64));
		preserved_staging := tprint("%/acl-false/quarantine/0000000000000016/staging/orphan.tmp", root_name);
		write_store_fixture(preserved_staging, "orphan", CREATE_NEW);
		quarantine_limits := Service.Store_Limits.{files = usage.files + 1, disk_bytes = usage.bytes + 6};
		measured_with_staging, usage_with_staging := Service.test_store_measure_usage(*root, quarantine_limits);
		assert(measured_with_staging && usage_with_staging.files == quarantine_limits.files);
		assert(usage_with_staging.bytes == quarantine_limits.disk_bytes);
		assert(usage_with_staging.quarantine_bytes == usage.quarantine_bytes + 6 && usage_with_staging.staging_bytes == usage.staging_bytes);
		assert(!Service.test_store_measure_usage(*root, {files = usage.files, disk_bytes = quarantine_limits.disk_bytes}));
		assert(!Service.test_store_measure_usage(*root, {files = quarantine_limits.files, disk_bytes = quarantine_limits.disk_bytes - 1}));
		assert(!!DeleteFileA(to_c_string(preserved_staging,, temp)));
		assert(Service.test_store_close_windows_root(*root));
		unselected := tprint("%/acl-false/quarantine/0000000000000015", root_name);
		assert(!!CreateDirectoryA(to_c_string(unselected,, temp), null));
		issuer.next = 23;
		request.action = .DELETE_QUARANTINE;
		request.expected_commit = repaired.commit;
		request.damage_fingerprint = {};
		request.host_confirmation = xx "remove only these epochs";
		quarantine_delete_attempts = 0;
		quarantine_epoch_delete_attempts = 0;
		assert(!Service.test_store_collection_delete_attempt);
		Service.test_store_collection_delete_attempt = observe_quarantine_delete;
		defer Service.test_store_collection_delete_attempt = null;

		request.quarantine_epochs = u64.[22, 22];
		duplicate := Service.maintain_store(configuration, 7, *request, verify_fixture_quarantine_deletion);
		assert(duplicate.state == .REJECTED && GetFileAttributesA(to_c_string(preserved,, temp)) != INVALID_FILE_ATTRIBUTES);
		request.quarantine_epochs = u64.[22, 24];
		missing := Service.maintain_store(configuration, 7, *request, verify_fixture_quarantine_deletion);
		assert(missing.state == .REJECTED && GetFileAttributesA(to_c_string(preserved,, temp)) != INVALID_FILE_ATTRIBUTES);
		assert(!quarantine_delete_attempts);
		issuer.next = 24;
		request.quarantine_epochs = u64.[22];
		deleted := Service.maintain_store(configuration, 7, *request, verify_fixture_quarantine_deletion);
		assert(deleted.state == .COMMITTED && deleted.cleanup_complete);
		assert(quarantine_delete_attempts > 1 && quarantine_epoch_delete_attempts == 1);
		assert(GetFileAttributesA(to_c_string(preserved,, temp)) == INVALID_FILE_ATTRIBUTES && GetFileAttributesA(to_c_string(unselected,, temp)) != INVALID_FILE_ATTRIBUTES);
	}

	quarantine_delete_attempts: s64;
	quarantine_epoch_delete_attempts: s64;

	observe_quarantine_delete :: (parent: HANDLE, target: HANDLE, name: []u16) {
		assert(parent && target && parent != target && name.count && !quarantine_epoch_delete_attempts);
		assert(!s8_open_name_is(name, "0000000000000015"));
		quarantine_delete_attempts += 1;
		if s8_open_name_is(name, "0000000000000016") {
			quarantine_epoch_delete_attempts += 1;
		}
	}

	verify_fixture_maintenance :: (request: *Service.Store_Maintenance_Request, data: *void) -> bool {
		return data.(*bool).* && request.action == .CLEAR_RECOVERY && Service.bytes_equal(request.host_confirmation, xx "clear exact recovery");
	}

	test_store_clear_recovery :: (
		root_name: string,
		configuration: Service.Store_Policy_Registration,
		issuer: *Writer_Epoch_Fixture,
		units: []u16,
		binding: *Service.Store_Record_Binding,
		document: *Service.Document_Binding,
		previous: *Service.Recovery_Offer
	) {
		request := Service.Store_Maintenance_Request.{version = Service.STORE_MAINTENANCE_SCHEMA, store_namespace = binding.store_namespace};
		observed := Service.maintain_store(configuration, 7, *request);
		assert(observed.state == .NO_CHANGE && observed.commit.count);
		defer assert(Service.free_store_maintenance(*observed));

		head_path := tprint("%/acl-false/head.txt", root_name);
		original_head, original_found := read_entire_file(head_path);
		assert(original_found && original_head.count);
		defer free(original_head.data);

		recovery_path, _ := store_fixture_blob_path(root_name, previous.candidate_key);
		original_recovery, recovery_found := read_entire_file(recovery_path);
		assert(recovery_found && original_recovery.count);
		defer free(original_recovery.data);

		calls := issuer.calls;
		allowed := true;
		request.action = .CLEAR_RECOVERY;
		request.expected_commit = observed.commit;
		request.host_confirmation = xx "clear exact recovery";
		pre_confirmation_allocations: s64;
		{
			set_reject_store_mutations(true);
			defer set_reject_store_mutations(false);

			verify_calls: s64;

			count_and_deny :: (request: *Service.Store_Maintenance_Request, data: *void) -> bool {
				assert(request.action == .CLEAR_RECOVERY);
				data.(*s64).* += 1;
				return false;
			}

			control := Wire_Allocation_Probe.{delegate = context.allocator};
			control_allocator := Allocator.{proc = wire_probe, data = *control};
			denied := Service.maintain_store(configuration, 7, *request, count_and_deny, *verify_calls, control_allocator);
			assert(verify_calls == 1 && denied.state == .REJECTED && issuer.calls == calls);
			assert(Service.free_store_maintenance(*denied));
			assert(control.attempts > 5 && control.frees == control.attempts && !control.live);
			pre_confirmation_allocations = control.attempts;

			for ordinal: 1..control.attempts {
				probe := Wire_Allocation_Probe.{delegate = context.allocator, reject_at = ordinal};
				allocator := Allocator.{proc = wire_probe, data = *probe};
				assert(!Service.test_store_open_attempt);
				if ordinal <= 2 {
					Service.test_store_open_attempt = reject_store_open_attempt;
				}

				verify_calls = 0;
				rejected := Service.maintain_store(configuration, 7, *request, count_and_deny, *verify_calls, allocator);
				Service.test_store_open_attempt = null;
				assert(!verify_calls && rejected.state == .REJECTED && issuer.calls == calls && Service.free_store_maintenance(*rejected));
				assert(probe.attempts == ordinal && probe.frees == ordinal - 1 && !probe.live);

				root: Service.Store_Windows_Root;
				assert(Service.test_store_admit_windows_root(units, *root) == .NONE);
				assert(Service.test_store_close_windows_root(*root));
				retained_head, head_found := read_entire_file(head_path);
				defer free(retained_head.data);

				retained_recovery, retained_found := read_entire_file(recovery_path);
				defer free(retained_recovery.data);

				assert(head_found && retained_head == original_head && retained_found && retained_recovery == original_recovery);
			}

			print("A14 maintenance pre-confirmation allocation faults checked: %\n", control.attempts);
		}

		invalid_requests: [4]Service.Store_Maintenance_Request;
		for * invalid_requests {
			it.* = request;
		}
		invalid_requests[0].expected_commit = xx "stale";
		invalid_requests[1].host_confirmation = xx "forged confirmation";
		invalid_requests[2].store_namespace = xx "foreign-store";
		invalid_requests[3].quarantine_epochs = u64.[21];
		{
			set_reject_store_mutations(true);
			defer set_reject_store_mutations(false);

			for * invalid_requests {
				rejected := Service.maintain_store(configuration, 7, it, verify_fixture_maintenance, *allowed);
				assert(rejected.state == .REJECTED && issuer.calls == calls);
				assert(Service.free_store_maintenance(*rejected));
				retained_head, retained_found := read_entire_file(head_path);
				assert(retained_found && retained_head == original_head);
				free(retained_head.data);
			}

			allowed = false;
			denied := Service.maintain_store(configuration, 7, *request, verify_fixture_maintenance, *allowed);
			assert(denied.state == .REJECTED && issuer.calls == calls);
			assert(Service.free_store_maintenance(*denied));
		}

		retained_recovery, retained_found := read_entire_file(recovery_path);
		assert(retained_found && retained_recovery == original_recovery);
		free(retained_recovery.data);
		print("S8 rejected maintenance leaves recovery unchanged without store mutation attempts \e[92mPASS\e[0m\n");
		allowed = true;
		planning_allocations: s64;
		issuer.next = 20;
		{
			collision_path := tprint("%/acl-false/staging/0000000000000014-0000000000000000-0000000000000003.tmp", root_name);
			COLLISION_BYTES :: "pre-existing staging fixture";
			write_store_fixture(collision_path, COLLISION_BYTES, CREATE_NEW);
			defer assert(!!DeleteFileA(to_c_string(collision_path,, temp)));

			set_reject_store_mutations(true);
			defer set_reject_store_mutations(false);

			control := Wire_Allocation_Probe.{delegate = context.allocator};
			allocator := Allocator.{proc = wire_probe, data = *control};
			blocked := Service.maintain_store(configuration, 7, *request, verify_fixture_maintenance, *allowed, allocator);
			assert(blocked.state == .REJECTED && blocked.diagnostics.count == 1 && blocked.diagnostics.codes[0] == .WRITE_FAILED);
			assert(Service.free_store_maintenance(*blocked));
			assert(issuer.calls == calls + 1 && issuer.floor < issuer.next);
			assert(control.frees == control.attempts && !control.live);
			planning_allocations = control.attempts - pre_confirmation_allocations;
			assert(planning_allocations >= 5);
			retained, found := read_entire_file(collision_path);
			defer free(retained.data);

			assert(found && retained == COLLISION_BYTES);
		}

		for planning_ordinal: 1..planning_allocations {
			set_reject_store_mutations(true);
			defer set_reject_store_mutations(false);

			issuer.next = 20 + planning_ordinal.(u64);
			probe := Wire_Allocation_Probe.{delegate = context.allocator, reject_at = pre_confirmation_allocations + planning_ordinal};
			allocator := Allocator.{proc = wire_probe, data = *probe};
			rejected := Service.maintain_store(configuration, 7, *request, verify_fixture_maintenance, *allowed, allocator);
			assert(rejected.state == .REJECTED && issuer.calls == calls + 1 + planning_ordinal && issuer.floor < issuer.next);
			assert(Service.free_store_maintenance(*rejected));
			assert(probe.attempts == probe.reject_at && probe.frees == probe.attempts - 1 && !probe.live);
			root: Service.Store_Windows_Root;
			assert(Service.test_store_admit_windows_root(units, *root) == .NONE);
			assert(Service.test_store_close_windows_root(*root));
			retained_head, head_found := read_entire_file(head_path);
			defer free(retained_head.data);

			retained_recovery, recovery_found := read_entire_file(recovery_path);
			defer free(retained_recovery.data);

			assert(head_found && retained_head == original_head && recovery_found && retained_recovery == original_recovery);
		}

		issuer.next = 21 + planning_allocations.(u64);
		maintenance_faults := Maintenance_Staging_Fault.[.WRITE, .FLUSH, .INSTALL, .REPLACE];
		for maintenance_faults {
			maintenance_staging_fault = it;
			maintenance_staging_fault_hits = 0;
			assert(!Service.test_store_reject_staging && !Service.test_store_reject_blob_install && !Service.test_store_reject_head_replace);
			assert(!Service.test_store_staging_attempt);
			maintenance_staged_head_name = tprint(
				"%-0000000000000000-%.tmp",
				FormatInt.{value = issuer.next, base = 16, minimum_digits = 16},
				FormatInt.{value = (ifx it == .REPLACE then 2 else 3), minimum_digits = 16}
			);
			maintenance_discard_attempts = 0;
			Service.test_store_staging_attempt = observe_maintenance_discard;
			Service.test_store_reject_staging = (operation: Service.Store_Staging_Attempt) -> bool {
				if !(operation == .WRITE && maintenance_staging_fault == .WRITE) && !(operation == .FLUSH && maintenance_staging_fault == .FLUSH) {
					return false;
				}


				maintenance_staging_fault_hits += 1;
				return true;
			};
			if it == .INSTALL {
				Service.test_store_reject_blob_install = () -> bool {
					maintenance_staging_fault_hits += 1;
					return true;
				};
			}
			if it == .REPLACE {
				Service.test_store_reject_head_replace = () -> bool {
					maintenance_staging_fault_hits += 1;
					return true;
				};
			}
			defer {
				Service.test_store_reject_head_replace = null;
				Service.test_store_reject_blob_install = null;
				Service.test_store_reject_staging = null;
				Service.test_store_staging_attempt = null;
				maintenance_staged_head_name = "";
			}

			probe := Wire_Allocation_Probe.{delegate = context.allocator};
			allocator := Allocator.{proc = wire_probe, data = *probe};
			rejected := Service.maintain_store(configuration, 7, *request, verify_fixture_maintenance, *allowed, allocator);
			assert(rejected.state == .REJECTED && rejected.diagnostics.count == 1 && rejected.diagnostics.codes[0] == .WRITE_FAILED);
			assert(Service.free_store_maintenance(*rejected));
			assert(maintenance_staging_fault_hits == 1 && probe.frees == probe.attempts && !probe.live);
			assert(issuer.calls == calls + 2 + planning_allocations + it_index);
			assert(maintenance_discard_attempts == 1);
			assert(!file_exists(tprint("%/acl-false/staging/%", root_name, maintenance_staged_head_name)));
			root: Service.Store_Windows_Root;
			assert(Service.test_store_admit_windows_root(units, *root) == .NONE);
			assert(Service.test_store_close_windows_root(*root));
			retained_head, head_found := read_entire_file(head_path);
			defer free(retained_head.data);

			retained_recovery, recovery_found := read_entire_file(recovery_path);
			defer free(retained_recovery.data);

			assert(head_found && retained_head == original_head && recovery_found && retained_recovery == original_recovery);
			issuer.next += 1;
		}

		{
			probe := Wire_Allocation_Probe.{delegate = context.allocator};
			allocator := Allocator.{proc = wire_probe, data = *probe};
			assert(!Service.test_store_publication_checkpoint && !maintenance_head_evidence_probe);
			maintenance_staged_head_name = tprint(
				"%-0000000000000000-0000000000000002.tmp",
				FormatInt.{value = issuer.next, base = 16, minimum_digits = 16}
			);
			maintenance_discard_attempts = 0;
			assert(!Service.test_store_staging_attempt);
			Service.test_store_staging_attempt = observe_maintenance_discard;
			maintenance_head_evidence_probe = *probe;
			Service.test_store_publication_checkpoint = (checkpoint: Service.Store_Publication_Checkpoint, sequence: u64, ordinal: u64) {
				assert(!sequence && checkpoint != .HEAD_REPLACED);
				if checkpoint == .STAGED && ordinal == 2 {
					assert(!maintenance_head_evidence_probe.reject_at);
					maintenance_head_evidence_probe.reject_at = maintenance_head_evidence_probe.attempts + 1;
				}
			};
			defer {
				Service.test_store_staging_attempt = null;
				Service.test_store_publication_checkpoint = null;
				maintenance_head_evidence_probe = null;
				maintenance_staged_head_name = "";
			}

			rejected := Service.maintain_store(configuration, 7, *request, verify_fixture_maintenance, *allowed, allocator);
			assert(rejected.state == .REJECTED && rejected.diagnostics.count == 1 && rejected.diagnostics.codes[0] == .WRITE_FAILED);
			assert(Service.free_store_maintenance(*rejected));
			assert(probe.reject_at && probe.attempts == probe.reject_at && probe.frees == probe.attempts - 1 && !probe.live);
			assert(issuer.calls == calls + 2 + maintenance_faults.count + planning_allocations);
			assert(maintenance_discard_attempts == 1);
			assert(!file_exists(tprint("%/acl-false/staging/%", root_name, maintenance_staged_head_name)));
			retained, found := read_entire_file(head_path);
			defer free(retained.data);

			assert(found && retained == original_head);
		}

		issuer.next += 1;
		clear_probe := Wire_Allocation_Probe.{delegate = context.allocator};
		clear_allocator := Allocator.{proc = wire_probe, data = *clear_probe};
		cleared: Service.Store_Maintenance_Result;
		{
			uncertain_head_path = head_path;
			assert(!Service.test_store_report_uncertain_after_replace);
			Service.test_store_report_uncertain_after_replace = (sequence: u64) -> bool {
				assert(!sequence);
				return hold_uncertain_fixture_head();
			};
			defer Service.test_store_report_uncertain_after_replace = null;

			cleared = Service.maintain_store(configuration, 7, *request, verify_fixture_maintenance, *allowed, clear_allocator);
			assert(cleared.state == .PARTIAL && cleared.pending_owner && cleared.commit.count);
			assert(cleared.diagnostics.count == 1 && cleared.diagnostics.codes[0] == .PUBLICATION_UNCERTAIN);
			assert(!Service.free_store_maintenance(*cleared));
			assert(!Service.reconcile_store_maintenance(*cleared));
			assert(!!CloseHandle(uncertain_head_handle));
			uncertain_head_handle = null;
		}

		commit := cleared.commit;
		assert(Service.reconcile_store_maintenance(*cleared));
		assert(cleared.state == .COMMITTED && cleared.cleanup_complete && issuer.calls == calls + 3 + maintenance_faults.count + planning_allocations);
		assert(!cleared.pending_owner && cleared.commit.data == commit.data && cleared.commit.count == commit.count);
		assert(Service.reconcile_store_maintenance(*cleared) && clear_probe.live == 1);
		replayed := Service.maintain_store(configuration, 7, *request, verify_fixture_maintenance, *allowed);
		assert(replayed.state == .REJECTED && issuer.calls == calls + 3 + maintenance_faults.count + planning_allocations);
		assert(Service.free_store_maintenance(*replayed));
		defer {
			assert(Service.free_store_maintenance(*cleared));
			assert(clear_probe.frees == clear_probe.attempts && !clear_probe.live);
		}

		print("A14 maintenance admission allocation rollback and authorised retry \e[92mPASS\e[0m\n");

		root: Service.Store_Windows_Root;
		assert(Service.test_store_admit_windows_root(units, *root) == .NONE);
		defer assert(Service.test_store_close_windows_root(*root));

		assert(Service.test_store_read_recovery(*root, binding, document, {}) == .NOT_FOUND);
		failure, manifest := Service.test_store_read_committed_manifest(*root, binding, {});
		assert(failure == .NONE && manifest.values[12].number == 1 && manifest.values[9].number == issuer.next);
		defer Service.free_store_wire_decoded(*manifest);

		assert(Service.bytes_equal(manifest.values[7].bytes, cleared.commit));
		key: Service.Digest_128;
		memcpy(key.bytes.data, manifest.values[16].bytes.data, key.bytes.count);
		read_failure, stored := Service.test_store_read_blob_record(*root, key, .DOCUMENT, manifest.values[17].number, {}, binding);
		assert(read_failure == .NONE && stored.values[8].number == 19 && stored.values[9].number == 4);
		Service.free_store_wire_decoded(*stored);

		before, before_found := read_entire_file(head_path);
		assert(before_found);
		defer free(before.data);

		token: [8]u8 = [3, 0, 0, 0, 0, 0, 0, 0];
		session: Service.Session_ID = xx Service.make_key("session", xx "stale writer", token);
		operation := Service.make_key("operation", session.([]u8), token);
		frontier := Service.provider_frontier_id(binding.provider_namespace, session, 3);
		installation := Service.provider_revision_id(binding.provider_namespace, session, document.document, xx "old overlay");
		defer {
			free(session.([]u8).data);
			free(operation.data);
			free(frontier.data);
			free(installation.data);
		}

		documents := Service.Store_Intent_Document.[{
			identity = document.document,
			changes = .RECOVERY,
			path = document.absolute_path,
			policy_version = binding.document_policy_version,
			has_recovery = true,
			recovery_source = {revision = previous.source_revision, bytes = previous.source_bytes},
			recovery_context = {identity = previous.context_identity, descriptor = previous.context_descriptor},
			installation = installation,
		}];
		intent := Service.Store_Intent.{
			writer_epoch = 19,
			sequence = 3,
			session = session,
			operation = xx operation,
			frontier = frontier,
			documents = documents,
		};
		assert(Service.test_store_commit_intent(*root, *intent, 1, binding, {}, false) == .REJECTED);
		after, after_found := read_entire_file(head_path);
		assert(after_found && after == before);
		free(after.data);
		assert(Service.test_store_read_recovery(*root, binding, document, {}) == .NOT_FOUND);
	}

	collection_delete_attempts: u64;
	collection_former_attempts: u64;
	collection_expected_root: [512]u16;
	collection_expected_count: s64;
	staging_attempt_parent: HANDLE;
	staging_attempt_bytes: u32;
	staging_attempt_count: s64;
	store_rename_parent: HANDLE;
	store_rename_count: s64;

	observe_store_rename :: (source_parent: HANDLE, source: []u16, target_parent: HANDLE, target: []u16, replace: bool) {
		SOURCE_NAMES :: string.[
			"000000000000000A-0000000000000000-000000000000000F.tmp",
			"000000000000000A-0000000000000000-0000000000000010.tmp",
			"000000000000000A-0000000000000000-0000000000000011.tmp",
			"000000000000000A-0000000000000000-0000000000000011.tmp",
			"000000000000000A-0000000000000000-0000000000000012.tmp",
			"000000000000000A-0000000000000000-0000000000000012.tmp",
		];
		assert(store_rename_count < SOURCE_NAMES.count);
		assert(source_parent == store_rename_parent && target_parent == store_rename_parent);
		assert(s8_open_name_is(source, SOURCE_NAMES[store_rename_count]));
		expected_target := ifx store_rename_count < 3
			then "00000000000000000000000000000000.txt"
			else "head.txt";
		assert(s8_open_name_is(target, expected_target) && replace == (store_rename_count == 5));
		store_rename_count += 1;
	}

	observe_staging_attempt :: (operation: Service.Store_Staging_Attempt, parent: HANDLE, name: []u16, bytes: u32) {
		assert(parent == staging_attempt_parent);
		assert(s8_open_name_is(name, "000000000000000A-0000000000000000-000000000000000F.tmp"));
		if staging_attempt_count == 0 {
			assert(operation == .WRITE && bytes == staging_attempt_bytes);
		} else {
			assert(staging_attempt_count == 1 && operation == .FLUSH && !bytes);
		}
		staging_attempt_count += 1;
	}

	observe_collection_delete :: (parent: HANDLE, file: HANDLE, name: []u16) {
		FILE_NAME_OPENED :: 8;
		parent_path: [512]u16;
		parent_count := GetFinalPathNameByHandleW(parent, parent_path.data, parent_path.count, FILE_NAME_OPENED).(s64);
		assert(parent_count >= 7 && parent_count < parent_path.count);
		parent_units := ([]u16).{parent_count - 4, parent_path.data + 4};
		expected_root := ([]u16).{collection_expected_count, collection_expected_root.data};
		assert(parent_units.count > expected_root.count && s8_path_prefix(expected_root, parent_units));
		assert(parent_units[expected_root.count] == #char "\\");

		file_path: [512]u16;
		file_count := GetFinalPathNameByHandleW(file, file_path.data, file_path.count, FILE_NAME_OPENED).(s64);
		assert(file_count == parent_count + 1 + name.count && file_count < file_path.count);
		assert(memcmp(parent_path.data, file_path.data, parent_count * size_of(u16)) == 0);
		assert(file_path[parent_count] == #char "\\");
		assert(memcmp(name.data, file_path.data + parent_count + 1, name.count * size_of(u16)) == 0);

		if s8_open_name_is(name, "0000000000000013-0000000000000001-0000000000000001.tmp") {
			suffix := ([]u16).{count = parent_units.count - expected_root.count - 1, data = parent_units.data + expected_root.count + 1};
			assert(s8_open_name_is(suffix, "staging"));
			collection_former_attempts += 1;
		}
		assert(!s8_open_name_is(name, "0000000000000014-0000000000000001-0000000000000001.tmp"));
		collection_delete_attempts += 1;
	}

	test_store_collection :: (
		root_name: string,
		units: []u16,
		binding: *Service.Store_Record_Binding,
		document: *Service.Document_Binding,
		candidate_key: Service.Digest_128
	) {
		ORPHAN_TEXT :: "unreferenced fixture";
		SENTINEL_BYTES :: "outside the managed root";

		root: Service.Store_Windows_Root;
		assert(Service.test_store_admit_windows_root(units, *root) == .NONE);
		defer assert(Service.test_store_close_windows_root(*root));

		orphan_key := Service.digest_128(xx ORPHAN_TEXT);
		orphan, _ := make_store_fixture_blob(root_name, orphan_key, ORPHAN_TEXT);
		former := tprint("%/acl-false/staging/0000000000000013-0000000000000001-0000000000000001.tmp", root_name);
		current := tprint("%/acl-false/staging/0000000000000014-0000000000000001-0000000000000001.tmp", root_name);
		unknown := tprint("%/acl-false/staging/unknown.tmp", root_name);
		for string.[former, current, unknown] {
			write_store_fixture(it, "staged fixture", CREATE_NEW);
		}

		cache_path := xx utf8_to_wide(tprint("%/acl-false", root_name),, temp);
		collection_expected_count = GetFullPathNameW(cache_path, collection_expected_root.count, collection_expected_root.data, null).(s64);
		assert(collection_expected_count > 0 && collection_expected_count < collection_expected_root.count);
		collection_delete_attempts = 0;
		collection_former_attempts = 0;
		assert(!Service.test_store_collection_delete_attempt);
		Service.test_store_collection_delete_attempt = observe_collection_delete;
		defer Service.test_store_collection_delete_attempt = null;

		cleanup_bytes: u64 = Service.U64_MAX;
		rejected, rejected_removed := Service.test_store_collect_windows(*root, binding, {}, 20, cleanup_bytes = *cleanup_bytes);
		assert(!rejected && !rejected_removed && cleanup_bytes == Service.U64_MAX);
		assert(GetFileAttributesA(to_c_string(orphan,, temp)) != INVALID_FILE_ATTRIBUTES && GetFileAttributesA(to_c_string(former,, temp)) != INVALID_FILE_ATTRIBUTES);
		assert(!!DeleteFileA(to_c_string(unknown,, temp)));

		bounded, bounded_removed := Service.test_store_collect_windows(*root, binding, {files = 4}, 20);
		assert(!bounded && !bounded_removed);
		assert(GetFileAttributesA(to_c_string(orphan,, temp)) != INVALID_FILE_ATTRIBUTES && GetFileAttributesA(to_c_string(former,, temp)) != INVALID_FILE_ATTRIBUTES);

		sentinel := tprint("%/collection-sentinel.txt", root_name);
		alias := tprint("%/acl-false/staging/0000000000000013-0000000000000001-0000000000000002.tmp", root_name);
		write_store_fixture(sentinel, SENTINEL_BYTES, CREATE_NEW);
		defer assert(!!DeleteFileA(to_c_string(sentinel,, temp)));

		assert(!!CreateHardLinkA(to_c_string(alias,, temp), to_c_string(sentinel,, temp), null));
		linked, linked_removed := Service.test_store_collect_windows(*root, binding, {}, 20);
		assert(!linked && !linked_removed);
		assert(!collection_delete_attempts);
		assert(GetFileAttributesA(to_c_string(orphan,, temp)) != INVALID_FILE_ATTRIBUTES && GetFileAttributesA(to_c_string(former,, temp)) != INVALID_FILE_ATTRIBUTES);
		assert(!!DeleteFileA(to_c_string(alias,, temp)));
		outside, present := read_entire_file(sentinel);
		assert(present && outside == SENTINEL_BYTES);
		free(outside.data);

		{
			SetFileAttributesA :: (path: *u8, attributes: u32) -> BOOL #foreign fixture_kernel32;
			assert(!!SetFileAttributesA(to_c_string(former,, temp), FILE_ATTRIBUTE_READONLY));
			defer assert(!!SetFileAttributesA(to_c_string(former,, temp), FILE_ATTRIBUTE_NORMAL));

			before_ok, before := Service.test_store_measure_usage(*root, {});
			assert(before_ok);
			denied, denied_removed := Service.test_store_collect_windows(*root, binding, {}, 20, cleanup_bytes = *cleanup_bytes);
			after_ok, after := Service.test_store_measure_usage(*root, {});
			assert(!denied && after_ok && cleanup_bytes == Service.U64_MAX);
			assert(collection_former_attempts == 1 && collection_delete_attempts == denied_removed + 1);
			assert(before.files == after.files + denied_removed);
			staged, staged_found := read_entire_file(former);
			assert(staged_found && staged == "staged fixture");
			free(staged.data);
			protected_failure, protected := Service.test_store_read_recovery(*root, binding, document, {});
			assert(protected_failure == .NONE && protected.candidate.blob_key == candidate_key);
			Service.test_store_free_recovery(*protected);
			collection_delete_attempts = 0;
			collection_former_attempts = 0;
		}

		orphan_present := GetFileAttributesA(to_c_string(orphan,, temp)) != INVALID_FILE_ATTRIBUTES;
		before_ok, before := Service.test_store_measure_usage(*root, {});
		assert(before_ok);
		collected, removed := Service.test_store_collect_windows(*root, binding, {}, 20, cleanup_bytes = *cleanup_bytes);
		after_ok, after := Service.test_store_measure_usage(*root, {});
		minimum_removed := (ifx orphan_present then 2 else 1).(u64);
		assert(collected && removed >= minimum_removed && after_ok);
		assert(collection_delete_attempts == removed && collection_former_attempts == 1);
		assert(before.bytes >= after.bytes && cleanup_bytes == before.bytes - after.bytes);
		assert(cleanup_bytes >= ("staged fixture".count + (ifx orphan_present then ORPHAN_TEXT.count else 0)).(u64));
		assert(GetFileAttributesA(to_c_string(orphan,, temp)) == INVALID_FILE_ATTRIBUTES && GetFileAttributesA(to_c_string(former,, temp)) == INVALID_FILE_ATTRIBUTES);
		assert(GetFileAttributesA(to_c_string(current,, temp)) != INVALID_FILE_ATTRIBUTES);
		failure, copied := Service.test_store_read_recovery(*root, binding, document, {});
		assert(failure == .NONE && copied.candidate.blob_key == candidate_key);
		Service.test_store_free_recovery(*copied);
		print("S7 native deletion failure preserves protected recovery and permits retry \e[92mPASS\e[0m\n");
		print("S7/A10 collection delete attempts match contained files and skip rejected inventories \e[92mPASS\e[0m\n");
	}

	test_store_windows_bootstrap :: (root_name: string, units: []u16, root: *Service.Store_Windows_Root) {
		workspace := Service.make_key("workspace", xx "host", xx "project");
		defer free(workspace.data);

		binding := Service.Store_Record_Binding.{xx "store", workspace, xx "provider", 7};
		ok, records := Service.test_store_encode_bootstrap(*binding, 9, {});
		assert(ok);
		defer Service.test_store_free_bootstrap(*records);

		test_store_interrupted_bootstrap(root_name, units, root, *binding, records.manifest_key);

		assert(Service.test_store_bootstrap_windows(root, *binding, 9, {}, false) == .NOT_AUTHORISED);
		assert(Service.test_store_bootstrap_windows(root, *binding, 9, {files = 3}, true) == .NOT_PREPARED);
		assert(Service.test_store_root_accepts_bootstrap(root));
		assert(Service.test_store_prepare_windows_layout(root, *binding, 9, {}, false) == .INITIALISATION_REQUIRED);
		assert(Service.test_store_prepare_windows_writer(root, *binding, {}, {}) == .CONFIGURATION_REQUIRED);
		issuer := Writer_Epoch_Fixture.{next = 9};
		configuration := Service.Store_Policy_Registration.{reserve_writer_epoch = reserve_fixture_writer_epoch, epoch_data = *issuer};
		assert(Service.test_store_prepare_windows_writer(root, *binding, {}, configuration) == .INITIALISATION_REQUIRED);
		assert(!issuer.calls);
		interrupted := tprint("%/acl-false/staging", root_name);
		assert(!!CreateDirectoryA(to_c_string(interrupted,, temp), null));
		assert(Service.test_store_prepare_windows_layout(root, *binding, 9, {}, true) == .UNAVAILABLE);
		assert(!!RemoveDirectoryA(to_c_string(interrupted,, temp)));
		configuration.authorise_initialisation = true;
		writer, first_epoch := Service.test_store_prepare_windows_writer(root, *binding, {}, configuration);
		assert(writer == .READY && first_epoch == 9 && issuer.calls == 1 && !issuer.floor);
		expected_bytes := (2 * records.descriptor.count + records.manifest.count + records.head.count).(u64);
		measured, usage := Service.test_store_measure_usage(root, {files = 4, disk_bytes = expected_bytes});
		assert(measured && usage.files == 4 && usage.bytes == expected_bytes);
		assert(!usage.staging_bytes && !usage.quarantine_bytes);
		assert(!Service.test_store_measure_usage(root, {files = 3}));
		assert(!Service.test_store_measure_usage(root, {disk_bytes = expected_bytes - 1}));
		orphan := tprint("%/acl-false/staging/orphan.tmp", root_name);
		write_store_fixture(orphan, "orphan", CREATE_NEW);
		assert(!Service.test_store_measure_usage(root, {files = 4, disk_bytes = expected_bytes + 6}));
		assert(!Service.test_store_measure_usage(root, {files = 5, disk_bytes = expected_bytes + 5}));
		measured, usage = Service.test_store_measure_usage(root, {files = 5, disk_bytes = expected_bytes + 6});
		assert(measured && usage.files == 5 && usage.bytes == expected_bytes + 6);
		assert(usage.staging_bytes == 6 && !usage.quarantine_bytes);
		assert(!!DeleteFileA(to_c_string(orphan,, temp)));
		assert(Service.test_store_bootstrap_windows(root, *binding, 10, {}, true) == .NOT_EMPTY);
		Service.test_store_close_windows_root(root);
		assert(Service.test_store_admit_windows_root(units, root) == .NONE);
		assert(Service.test_store_prepare_windows_layout(root, *binding, 10, {}, false) == .READY);
		assert(Service.test_store_prepare_windows_writer(root, *binding, {}, configuration) == .CONFIGURATION_REQUIRED);
		assert(issuer.floor == 9 && issuer.calls == 2);
		issuer.next = 10;
		reopened, second_epoch := Service.test_store_prepare_windows_writer(root, *binding, {}, configuration);
		assert(reopened == .READY && second_epoch == 10 && issuer.floor == 9 && issuer.calls == 3);
		wrong := binding;
		wrong.store_namespace = xx "another";
		assert(Service.test_store_prepare_windows_layout(root, *wrong, 10, {}, true) == .UNAVAILABLE);
		failure, manifest := Service.test_store_read_committed_manifest(root, *binding, {});
		assert(failure == .NONE && manifest.blob_key == records.manifest_key);
		Service.free_store_wire_decoded(*manifest);
		assert(Service.test_store_reconcile_head(root, xx records.head, {}, *binding, {}) == .PROPOSAL);
		root.pending.proposal = xx copy_string(records.head);
		root.pending.allocator = context.allocator;
		assert(!Service.test_store_close_windows_root(root) && root.lock);
		assert(Service.test_store_reconcile_pending(root, *wrong, {}) == .UNREADABLE);
		assert(root.pending.proposal.count && !Service.test_store_close_windows_root(root));
		assert(Service.test_store_reconcile_pending(root, *binding, {}) == .PROPOSAL);
		assert(!root.pending.proposal.count && root.lock);
		test_store_interrupted_publication(root_name, units, root, *binding, records.head, records.manifest_key, expected_bytes);
		test_store_interrupted_quarantine(root_name, units, root, *binding, records.head);
		test_store_windows_proposal(root_name, root, *binding, records.descriptor.count, records.descriptor_key);
		test_store_windows_commit_intent(root_name, root, *binding, records.head, expected_bytes, reopen_units = units);
		assert(!!DeleteFileA(to_c_string(tprint("%/acl-false/head.txt", root_name),, temp)));
		assert(!!DeleteFileA(to_c_string(tprint("%/acl-false/descriptor.txt", root_name),, temp)));
		assert(!!RemoveDirectoryA(to_c_string(tprint("%/acl-false/staging", root_name),, temp)));
		prefix := tprint("%/acl-false/blobs", root_name);
		keys := Service.Digest_128.[records.descriptor_key, records.manifest_key];
		for key: keys {
			DIGITS :: "0123456789ABCDEF";
			hex: [32]u8;
			for key.bytes {
				hex[it_index * 2] = DIGITS[it / 16];
				hex[it_index * 2 + 1] = DIGITS[it % 16];
			}

			shard := tprint("%/%", prefix, string.{2, hex.data});
			assert(!!DeleteFileA(to_c_string(tprint("%/%.txt", shard, hex.(string)),, temp)));
			if it_index == 1 || key.bytes[0] != keys[1].bytes[0] {
				assert(!!RemoveDirectoryA(to_c_string(shard,, temp)));
			}
		}

		assert(!!RemoveDirectoryA(to_c_string(prefix,, temp)));
	}

	test_store_windows_commit_intent :: (
		root_name: string,
		root: *Service.Store_Windows_Root,
		binding: *Service.Store_Record_Binding,
		initial_head: string,
		initial_bytes: u64,
		interrupted := false,
		reopen_units: []u16 = []
	) {
		DIRECTORY_NOT_EMPTY :: 145;

		if !interrupted {
			head_file := tprint("%/acl-false/head.txt", root_name);
			write_store_fixture(head_file, initial_head, CREATE_ALWAYS);
		}
		token: [8]u8 = [1, 0, 0, 0, 0, 0, 0, 0];
		session: Service.Session_ID = xx Service.make_key("session", xx "incarnation", token);
		operation := Service.make_key("operation", session.([]u8), token);
		frontier := Service.provider_frontier_id(binding.provider_namespace, session, 1);
		identity := Service.document_id(binding.provider_namespace, 7, xx "transaction");
		defer free(session.([]u8).data);
		defer free(operation.data);
		defer free(frontier.data);
		defer free(identity.data);

		path_ok, path := Service.posix_path_value("/transaction.jai");
		assert(path_ok);
		documents := Service.Store_Intent_Document.[{identity = identity, changes = .RECOVERY, path = path, policy_version = 7}];
		intent := Service.Store_Intent.{writer_epoch = 9, sequence = 1, session = session, operation = xx operation, frontier = frontier, documents = documents};
		if interrupted {
			outcome := Service.test_store_commit_intent(root, *intent, 2, binding, {}, false);
			if publication_point == "1-receipt" {
				assert(outcome == .COMMITTED);
				assert(!!SetEvent(publication_event));
				WaitForSingleObject(GetCurrentProcess(), INFINITE);
			}
			ExitProcess(CHILD_CHECKPOINT_NOT_REACHED);
		}

		assert(Service.test_store_commit_intent(root, *intent, 2, binding, {wire = {transaction_bytes = 0}}, false) == .TECHNICAL_PRESSURE);
		assert(Service.test_store_commit_intent(root, *intent, 2, binding, {files = 4}, false) == .PRESSURE);
		assert(Service.test_store_commit_intent(root, *intent, 2, binding, {files = 3}, false, allow_oversized = true) == .PRESSURE);
		assert(Service.test_store_commit_intent(root, *intent, 2, binding, {disk_bytes = 0}, false, allow_oversized = true) == .PRESSURE);
		assert(Service.test_store_reconcile_head(root, xx initial_head, {}, binding, {}) == .PROPOSAL);
		measured, usage := Service.test_store_measure_usage(root, {});
		assert(measured && usage.files == 4 && usage.bytes == initial_bytes);

		assert(Service.test_store_commit_intent(root, *intent, 2, binding, {disk_bytes = initial_bytes}, false) == .PRESSURE);
		assert(Service.test_store_commit_intent(root, *intent, 2, binding, {disk_bytes = initial_bytes}, false, allow_oversized = true) == .COMMITTED_OVERSIZED);
		assert(Service.test_store_close_windows_root(root));
		assert(Service.test_store_admit_windows_root(reopen_units, root) == .NONE);
		reopened, retained := Service.test_store_measure_usage(root, {});
		assert(reopened && retained.bytes > initial_bytes);
		intent.sequence = 2;
		assert(Service.test_store_commit_intent(root, *intent, 3, binding, {disk_bytes = initial_bytes}, false, allow_oversized = true) == .PRESSURE);
		unchanged, remaining := Service.test_store_measure_usage(root, {});
		assert(unchanged && remaining.bytes == retained.bytes && remaining.files == retained.files);
		intent.sequence = 1;
		assert(Service.test_store_commit_intent(root, *intent, 3, binding, {}, false) == .REJECTED);
		failure, manifest := Service.test_store_read_committed_manifest(root, binding, {});
		assert(failure == .NONE && manifest.values[10].number == 1 && manifest.values[12].number == 1);
		defer Service.free_store_wire_decoded(*manifest);

		document_key: Service.Digest_128;
		memcpy(document_key.bytes.data, manifest.values[16].bytes.data, document_key.bytes.count);
		for Service.Digest_128.[document_key, manifest.blob_key] {
			file, shard := store_fixture_blob_path(root_name, it);
			assert(!!DeleteFileA(to_c_string(file,, temp)));
			assert(!!RemoveDirectoryA(to_c_string(shard,, temp)) || GetLastError() == DIRECTORY_NOT_EMPTY);
		}
	}

	publication_event: HANDLE;
	publication_point: string;

	store_publication_checkpoint :: (checkpoint: Service.Store_Publication_Checkpoint, sequence: u64, ordinal: u64) {
		label := ifx sequence == 0 && publication_point[0] == #char "2" then 21 else sequence;
		if tprint("%-%-%", label, checkpoint.(u32), ordinal) != publication_point {
			return;
		}


		assert(!!SetEvent(publication_event));
		WaitForSingleObject(GetCurrentProcess(), INFINITE);
	}

	store_publication_child :: (root_name: string, event_name: string, point: string) {
		publication_event = OpenEventA(EVENT_MODIFY_STATE, 0, to_c_string(event_name,, temp));
		assert(!!publication_event);
		publication_point = point;
		path := tprint("%/acl-false", root_name);
		wide: [4096]u16;
		count := MultiByteToWideChar(0, 0, to_c_string(path,, temp), -1, wide.data, wide.count);
		assert(count > 1);
		root: Service.Store_Windows_Root;
		assert(Service.test_store_admit_windows_root({count - 1, wide.data}, *root) == .NONE);
		workspace := Service.make_key("workspace", xx "host", xx "project");
		binding := Service.Store_Record_Binding.{xx "store", workspace, xx "provider", 7};
		Service.test_store_publication_checkpoint = store_publication_checkpoint;
		if point[0] == #char "2" {
			head := CreateFileA(to_c_string(tprint("%/acl-false/head.txt", root_name),, temp), FILE_GENERIC_READ, FILE_SHARE_READ);
			assert(head != INVALID_HANDLE_VALUE);
			identified, identity := Service.test_store_open_file_identity(head);
			CloseHandle(head);
			assert(identified);
			complete, _ := Service.test_store_quarantine_windows_layout(*root, 20, identity);
			if complete && point[1] == #char "1" {
				Service.test_store_bootstrap_windows(*root, *binding, 20, {}, true, allow_quarantine = true);
			}
			ExitProcess(CHILD_CHECKPOINT_NOT_REACHED);
		}


		if point[0] == #char "0" {
			Service.test_store_bootstrap_windows(*root, *binding, 9, {}, true);
			ExitProcess(CHILD_CHECKPOINT_NOT_REACHED);
		}


		test_store_windows_commit_intent(root_name, *root, *binding, "", 0, true);
	}

	kill_store_publication_child :: (root_name: string, point: string) {
		application: [4096]u8;
		length := GetModuleFileNameA(null, application.data, application.count);
		assert(length > 0 && length < application.count);
		event_name := tprint("Local\\jai-store-publication-%-%", GetCurrentProcessId(), point);
		event := CreateEventA(null, 1, 0, to_c_string(event_name,, temp));
		assert(!!event && GetLastError() != ERROR_ALREADY_EXISTS);
		defer CloseHandle(event);

		command := tprint("\"%\" --store-publication-child \"%\" % %", string.{length, application.data}, root_name, event_name, point);
		startup: STARTUPINFOA;
		startup.cb = size_of(STARTUPINFOA);
		child: PROCESS_INFORMATION;
		declare_fixture_process(string.{length, application.data}, command);
		assert(!!CreateProcessA(application.data, to_c_string(command,, temp), null, null, 0, 0, null, null, *startup, *child));
		defer CloseHandle(child.hProcess);
		defer CloseHandle(child.hThread);

		attained := WaitForSingleObject(event, FIXTURE_WAIT_MS);
		assert(!!TerminateProcess(child.hProcess, CHILD_INTERRUPTED));
		assert(WaitForSingleObject(child.hProcess, FIXTURE_WAIT_MS) == WAIT_OBJECT_0);
		assert(attained == WAIT_OBJECT_0, "Publication checkpoint % was not reached.", point);
	}

	test_process_attempt_observer :: (output: string) {
		application: [4096]u8;
		length := GetModuleFileNameA(null, application.data, application.count);
		assert(length > 0 && length < application.count);
		filename := string.{length, application.data};
		missing := tprint("%.phase7-missing.exe", filename);
		assert(GetFileAttributesA(to_c_string(missing,, temp)) == INVALID_FILE_ATTRIBUTES);

		startup: STARTUPINFOA;
		startup.cb = size_of(STARTUPINFOA);
		child: PROCESS_INFORMATION;
		install_process_observer();
		defer uninstall_process_observer();

		assert(!CreateProcessA(to_c_string(missing,, temp), null, null, null, 0, 0, null, null, *startup, *child));
		assert(GetLastError() == ERROR_FILE_NOT_FOUND);

		command := tprint("\"%\" --phase7-process-control-child", filename);
		assert(!!CreateProcessA(application.data, to_c_string(command,, temp), null, null, 0, 0, null, null, *startup, *child));
		defer CloseHandle(child.hProcess);
		defer CloseHandle(child.hThread);

		assert(WaitForSingleObject(child.hProcess, FIXTURE_WAIT_MS) == WAIT_OBJECT_0);
		status: u32;
		assert(!!GetExitCodeProcess(child.hProcess, *status) && !status);
		check_process_controls(filename, missing, command, output);
		print("Phase 7 process observer control \e[92mPASS\e[0m\n");
	}

	phase7_w6_round: s64;
	phase7_process_observed: bool;
	phase7_process_output: string;

	mark_disabled_process_window :: (root_name: string, selector: string, boundary: string) {
		if phase7_process_observed {
			marker := tprint("%/s7-%-%", root_name, boundary, selector);
			assert(GetFileAttributesA(to_c_string(marker,, temp)) == INVALID_FILE_ATTRIBUTES && GetLastError() == ERROR_FILE_NOT_FOUND);
			assert(boundary == "begin" || boundary == "end");
			mark_process_window(tprint("S7-%", selector), boundary == "begin", expected_fixture_launches = 1);
		}
	}

	declare_fixture_process :: (application: string, command: string) {
		if phase7_process_observed {
			expect_fixture_launch(application, command);
		}
	}

	run_phase7_restart_children :: (root_name: string) {
		modes := string.["default", "configured"];
		last_trial := ifx phase7_w6_round then 21 else 0;
		for trial: 0..last_trial {
			for order: 0..1 {
				mode := modes[(phase7_w6_round + trial + order) % modes.count];
				print("W6 start round=% trial=% order=% quotas=% warmup=%\n", phase7_w6_round, trial, order, mode, !trial && !!phase7_w6_round);
				wall_ns: s64;
				run_store_check_child(tprint("--phase7-restart-reader \"%\" %", root_name, mode), CHILD_OK, *wall_ns);
				print("W6 process quotas=% wall_ns=%\n", mode, wall_ns);
			}
		}
	}

	phase7_restart_reader :: (root_name: string, quota_mode: string) {
		assert(quota_mode == "default" || quota_mode == "configured");
		path := tprint("%/acl-false", root_name);
		wide: [4096]u16;
		count := MultiByteToWideChar(0, 0, to_c_string(path,, temp), -1, wide.data, wide.count);
		assert(count > 1);
		root: Service.Store_Windows_Root;
		assert(Service.test_store_admit_windows_root({count - 1, wide.data}, *root) == .NONE);

		workspace := Service.make_key("workspace", xx "host", xx "project");
		defer free(workspace.data);

		store_binding := Service.Store_Record_Binding.{xx "store", workspace, xx "provider", 7};
		store_limits: Service.Store_Limit_Request;
		if quota_mode == "configured" {
			store_limits.disk_bytes = 1 << 20;
			store_limits.files = 256;
		}
		limits_ok, collection_limits := Service.resolve_store_limits(store_limits);
		assert(limits_ok);
		live_path := tprint("%/lane.jai", root_name);
		live, found := read_entire_file(live_path);
		assert(found && live == "value :: 44;");
		defer free(live);

		filename_ok, filename := Service.windows_path_value(live_path);
		assert(filename_ok);
		defer free(filename.code_units.data);

		document := Service.document_id(store_binding.provider_namespace, 7, xx "lane");
		defer free(document.data);

		binding := Service.Document_Binding.{document = document, provider_policy_version = 7, absolute_path = filename};

		metadata_start := current_time_monotonic();
		failure, manifest := Service.test_store_read_committed_manifest(*root, *store_binding, {});
		assert(failure == .NONE && manifest.values[9].number == 19 && manifest.values[10].number == 4);
		assert(manifest.values[12].number == 1);
		defer Service.free_store_wire_decoded(*manifest);

		document_key: Service.Digest_128;
		memcpy(document_key.bytes.data, manifest.values[16].bytes.data, document_key.bytes.count);
		document_failure, committed := Service.test_store_read_blob_record(*root, document_key, .DOCUMENT, manifest.values[17].number, {}, *store_binding);
		assert(document_failure == .NONE);
		defer Service.free_store_wire_decoded(*committed);

		disk_key: Service.Digest_128;
		memcpy(disk_key.bytes.data, committed.values[17].bytes.data, disk_key.bytes.count);
		disk_failure, disk := Service.test_store_read_blob_record(*root, disk_key, .SOURCE, committed.values[18].number, {});
		assert(disk_failure == .NONE && Service.bytes_equal(disk.values[2].bytes, xx "value :: 43;"));
		defer Service.free_store_wire_decoded(*disk);

		recovery_failure, recovery := Service.test_store_read_recovery(*root, *store_binding, *binding, {});
		assert(recovery_failure == .NONE && recovery.candidate.values[16].number == 3);
		assert(Service.bytes_equal(recovery.source.values[2].bytes, xx "value :: 43;"));
		Service.test_store_free_recovery(*recovery);
		metadata_ns := phase7_restart_ns(current_time_monotonic() - metadata_start);

		STAGED :: "restart staging payload";
		head_path := tprint("%/acl-false/head.txt", root_name);
		head_before, head_found := read_entire_file(head_path);
		assert(head_found);
		defer free(head_before);

		staged_path := sprint("%/acl-false/staging/0000000000000012-0000000000000001-0000000000000001.tmp", root_name);//NOTE: Jai string literals already include a null terminator - stop adding another!!!
		defer free(staged_path);

		writer := CreateFileA(to_c_string(staged_path,, temp), FILE_GENERIC_WRITE, 0, null, CREATE_NEW);
		assert(writer != INVALID_HANDLE_VALUE, "Cannot stage restart fixture: Win32 %", GetLastError());
		written: DWORD;
		assert(WriteFile(writer, STAGED.data, STAGED.count.(u32), *written, null) && written == STAGED.count);
		assert(!!CloseHandle(writer));
		probe := Store_Peak_Probe.{root = *root};
		staged := phase7_p5_sample_usage(*probe);
		assert(staged.staging_bytes == STAGED.count.(u64));
		assert(staged.bytes <= collection_limits.disk_bytes);
		boundary_limits := collection_limits;
		boundary_limits.disk_bytes = staged.bytes - 1;
		under_budget, removed := Service.test_store_collect_windows(*root, *store_binding, boundary_limits, 20);
		assert(!under_budget && !removed && phase7_p5_sample_usage(*probe).bytes == staged.bytes);
		if quota_mode == "configured" {
			collection_limits.disk_bytes = staged.bytes;
		}
		denial := CreateFileA(to_c_string(staged_path,, temp), FILE_GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE);
		assert(denial != INVALID_HANDLE_VALUE, "Cannot hold restart fixture: Win32 %", GetLastError());
		collected, _ := Service.test_store_collect_windows(*root, *store_binding, collection_limits, 20);
		assert(!collected && phase7_p5_sample_usage(*probe).staging_bytes == staged.staging_bytes);
		assert(!!CloseHandle(denial));
		collected, _ = Service.test_store_collect_windows(*root, *store_binding, collection_limits, 20);
		assert(collected && !phase7_p5_sample_usage(*probe).staging_bytes);
		assert(GetFileAttributesA(to_c_string(staged_path,, temp)) == INVALID_FILE_ATTRIBUTES);
		head_after, head_still_found := read_entire_file(head_path);
		assert(head_still_found && head_after == head_before);
		free(head_after);
		assert(Service.test_store_close_windows_root(*root));

		project_ok, project := Service.windows_path_value(root_name);
		assert(project_ok);
		defer free(project.code_units.data);

		context_ok, old_context := Service.syntax_context_descriptor(.{filename, project, project});
		assert(context_ok);
		defer free(old_context.data);

		old_context_id := Service.context_id(old_context);
		defer free(old_context_id.data);

		Service.test_set_alternate_parser_producer(true);
		assert(Service.admit_context(old_context_id, old_context) == .UNSUPPORTED_PRODUCER);
		defer Service.test_set_alternate_parser_producer(false);

		ceilings: Service.Limits;
		for * ceilings.values {
			it.* = 1 << 20;
		}
		store_path_ok, store_path := Service.windows_path_value(tprint("%/acl-false", root_name));
		assert(store_path_ok);
		defer free(store_path.code_units.data);

		issuer := Writer_Epoch_Fixture.{next = 20};
		attested := true;
		policy := Service.Store_Policy.{
			store_namespace = store_binding.store_namespace,
			workspace = workspace,
			provider_namespace = store_binding.provider_namespace,
			root = store_path,
			limits = store_limits,
		};
		limits: Service.Limit_Request;
		if quota_mode == "configured" {
			limits.values[Service.Limit_Name.RETAINED_SOURCE_BYTES] = 4 << 10;
		}
		configuration := Service.Store_Policy_Registration.{
			policy = policy,
			project_root = project,
			reserve_writer_epoch = reserve_fixture_writer_epoch,
			epoch_data = *issuer,
			verify_continuity = verify_fixture_continuity,
			continuity_data = *attested,
		};
		capabilities := Service.Provider_Adapter_Descriptor.{
			adapter_schema = Service.SOURCE_PROVIDER_SCHEMA,
			authority_identity = store_binding.provider_namespace,
			document_policy_version = 7,
			path_platform = .WINDOWS_UTF16LE,
			consistency_capabilities = .IMMUTABLE_CAPTURE,
		};
		service := Service.open_service(xx "store-lane-restart", 1, ceilings, {}, {resolve_fixture_store, *configuration});
		reopened_ok, reopened := Service.open_session(service, .{
			version = Service.INTERFACE_VERSION,
			workspace = workspace,
			provider_namespace = store_binding.provider_namespace,
			host_authority = xx "test-host",
			provider_capabilities = capabilities,
			supported_tuples = [Service.IMPLEMENTED_SCHEMA_TUPLE],
			requested_limits = limits,
			store_policy = {Service.STORE_POLICY_SCHEMA, xx "native"},
		});
		assert(reopened_ok && reopened.description.store_status.mode == .ENABLED);
		assert(!reopened.description.store_status.acknowledged_frontier && issuer.floor == 19);
		proof := Service.Store_Continuity_Proof.{workspace, store_binding.provider_namespace, 7, capabilities, [binding]};
		recovery_start := current_time_monotonic();
		outcome, offer := Service.find_recovery_offer(service, reopened.session, *proof, document);
		recovery_ns := phase7_restart_ns(current_time_monotonic() - recovery_start);
		assert(outcome == .OFFERED && Service.bytes_equal(offer.source_bytes, xx "value :: 43;"));
		assert(Service.bytes_equal(offer.document, document) && Service.bytes_equal(offer.context_descriptor, old_context));
		assert(!Service.find_document(Service.session_of(service, reopened.session).provider, document));
		Service.free_recovery_offer(*offer);
		requested, shutdown := Service.request_shutdown(service, reopened.session);
		assert(requested);
		stopped, terminal := Service.wait(service, shutdown, .{clock_identity = service.clock_identity, nanoseconds = 0xFFFFFFFFFFFFFFFF});
		assert(stopped && !terminal.timed_out && terminal.observation.kind == .SHUTDOWN);
		Service.free_observation(*terminal.observation);
		assert(Service.release(service, shutdown));
		assert(Service.release(service, reopened.session));

		opened, host, open_error := Service.open_harness_host(root_name, ceilings, {}, limits, persistence = false);
		assert(opened == .NONE, "Fresh restart parse service: %", open_error);
		defer assert(Service.close_harness_host(host));

		session := Service.session_of(host.service, host.session);
		Service.with_lock(*session.gate, #code { session.measure_worker = true; });

		batch := Service.begin_batch(host);
		read_start := current_time_monotonic();
		assert(Service.observe_disk(*batch, "lane.jai"));
		read_ns := phase7_restart_ns(current_time_monotonic() - read_start);
		submitted, receipt := Service.submit_batch(*batch);
		assert(submitted);
		defer free(receipt.frontier.data);
		defer assert(Service.release(host.service, receipt.ticket));

		test_store_syntax_fallback(host.service, session, receipt.ticket, batch.events[0].document, live_path, live);
		timing: Service.Worker_Test_Timing;
		Service.with_lock(*session.gate, #code { timing = session.worker_timing; });
		assert(timing.deliveries == 1);
		print(
			"W6 phases quotas=% metadata_ns=% recovery_ns=% source_capture_ns=% parse_ns=% snapshot_ns=%\n",
			quota_mode,
			metadata_ns,
			recovery_ns,
			read_ns,
			phase7_restart_ns(timing.parse),
			phase7_restart_ns(timing.snapshot)
		);
		print("W6 fresh-process authoritative reparse and detached recovery offer (quotas: %) \e[92mPASS\e[0m\n", quota_mode);
	}

	phase7_restart_ns :: (duration: Apollo_Time) -> s64 {
		nanoseconds, ok := to_nanoseconds(duration);
		assert(ok && nanoseconds >= 0);
		return nanoseconds;
	}

	store_publication_reader :: (root_name: string, expected: string) {
		assert(expected == "missing" || expected == "old" || expected == "new" || expected == "quarantined" || expected == "reinitialised");
		path := tprint("%/acl-false", root_name);
		wide: [4096]u16;
		count := MultiByteToWideChar(0, 0, to_c_string(path,, temp), -1, wide.data, wide.count);
		assert(count > 1);
		root: Service.Store_Windows_Root;
		assert(Service.test_store_admit_windows_root({count - 1, wide.data}, *root) == .NONE);
		defer assert(Service.test_store_close_windows_root(*root));

		if expected == "quarantined" || expected == "reinitialised" {
			published := expected == "reinitialised";
			preserved, found := read_entire_file(tprint("%/acl-false/quarantine/0000000000000014/head.txt", root_name));
			assert(found && Service.store_wire_preflight(preserved, .HEAD));
			defer free(preserved);

			assert(file_exists(tprint("%/acl-false/head.txt", root_name)) == published);
			default_ok, usage := Service.test_store_measure_usage(*root, {}, allow_incomplete = !published);
			assert(default_ok && usage.quarantine_bytes > preserved.count.(u64) && !usage.staging_bytes);
			assert((usage.bytes > usage.quarantine_bytes) == published);
			exact_ok, exact := Service.test_store_measure_usage(*root, {disk_bytes = usage.bytes, files = usage.files}, allow_incomplete = !published);
			assert(exact_ok && exact.bytes == usage.bytes && exact.quarantine_bytes == usage.quarantine_bytes);
			assert(!Service.test_store_measure_usage(*root, {disk_bytes = usage.bytes - 1}, allow_incomplete = !published));
			assert(!Service.test_store_measure_usage(*root, {files = usage.files - 1}, allow_incomplete = !published));
			print("W6 fresh-process % inventory (bytes %, files %, quarantined %) \e[92mPASS\e[0m\n", expected, usage.bytes, usage.files, usage.quarantine_bytes);
			return;
		}


		head_path := tprint("%/acl-false/head.txt", root_name);
		found := file_exists(head_path);
		assert(found == (expected != "missing"));
		if found {
			head, read_ok := read_entire_file(head_path);
			assert(read_ok);
			defer free(head);

			valid := Service.store_wire_preflight(head, .HEAD);
			assert(valid);
		}

		workspace := Service.make_key("workspace", xx "host", xx "project");
		defer free(workspace.data);

		binding := Service.Store_Record_Binding.{xx "store", workspace, xx "provider", 7};
		if found {
			check_raw_publication_generation(root_name, *binding, expected == "new");
		}
		failure, manifest := Service.test_store_read_committed_manifest(*root, *binding, {});
		if expected == "missing" {
			assert(failure != .NONE);
			return;
		}


		assert(failure == .NONE);
		defer Service.free_store_wire_decoded(*manifest);

		sequence := (ifx expected == "new" then 1 else 0).(u64);
		assert(manifest.values[10].number == sequence && manifest.values[12].number == sequence);
	}

	check_raw_publication_generation :: (root_name: string, binding: *Service.Store_Record_Binding, successor: bool) {
		epoch := u8.[9, 0, 0, 0, 0, 0, 0, 0];
		nonce := u8.[1, 0, 0, 0, 0, 0, 0, 0];
		commit_key := Service.make_key("store-commit", binding.store_namespace, epoch, nonce);
		defer free(commit_key.data);

		namespace := fixture_field_bytes("store_namespace", binding.store_namespace);
		commit := fixture_field_bytes("commit", commit_key);
		descriptor := record_fixture(
			.DESCRIPTOR,
			tprint(
				"R 7\n%%%%F document_policy_version\nU 7\nF ownership\nE WORKSPACE_EXCLUSIVE\n%",
				fixture_field_bytes("profile", xx Service.STORE_PROFILE),
				namespace,
				fixture_field_bytes("workspace", binding.workspace),
				fixture_field_bytes("provider_namespace", binding.provider_namespace),
				fixture_field_bytes("wire_schema", xx Service.STORE_TEXT_SCHEMA)
			)
		);
		descriptor_key := Service.digest_128(xx descriptor);
		manifest := record_fixture(
			.MANIFEST,
			tprint(
				"R 9\n%%%F previous_commit\nN\nF writer_epoch\nU 9\nF source_sequence\nU 0\nF accepted_frontier\nN\nF documents\nA 0\nF history\nA 0\n",
				namespace,
				fixture_ref("descriptor", .DESCRIPTOR, descriptor.count, descriptor_key),
				commit
			)
		);
		generation := 1;
		if successor {
			generation = 2;
			session: Service.Session_ID = xx Service.make_key("session", xx "incarnation", nonce);
			operation := Service.make_key("operation", session.([]u8), nonce);
			frontier := Service.provider_frontier_id(binding.provider_namespace, session, 1);
			identity := Service.document_id(binding.provider_namespace, 7, xx "transaction");
			path_ok, path := Service.posix_path_value("/transaction.jai");
			assert(path_ok);
			path_key := Service.path_key(path);
			defer {
				free(session.([]u8).data);
				free(operation.data);
				free(frontier.data);
				free(identity.data);
				free(path_key.data);
			}

			stamp := tprint(
				"F stamp\nR 3\nF writer_epoch\nU 9\nF source_sequence\nU 1\nF origin\nV SOURCE 2\n%%",
				fixture_field_bytes("session", session.([]u8)),
				fixture_field_bytes("operation", operation)
			);
			document := record_fixture(
				.DOCUMENT,
				tprint(
					"R 4\n%1F binding\nR 3\n%1%2F provider_policy_version\nU 7\nF disk\nR 2\n%3F state\nV UNKNOWN 0\nF recovery\nV EMPTY 1\n%3",
					fixture_field_bytes("document", identity),
					fixture_field_bytes("absolute_path", path_key),
					stamp
				)
			);
			document_key := Service.digest_128(xx document);
			document_path, _ := store_fixture_blob_path(root_name, document_key);
			actual, found := read_entire_file(document_path);
			defer free(actual);

			assert(found && actual == document, "Unexpected committed document: %", document_path);
			document_ref := fixture_ref("", .DOCUMENT, document.count, document_key);
			previous := fixture_field_bytes("previous_commit", commit_key);
			nonce[0] = 2;
			successor_key := Service.make_key("store-commit", binding.store_namespace, epoch, nonce);
			defer free(successor_key.data);

			commit = fixture_field_bytes("commit", successor_key);
			manifest = record_fixture(
				.MANIFEST,
				tprint(
					"R 9\n%%%%F writer_epoch\nU 9\nF source_sequence\nU 1\n%F documents\nA 1\n%F history\nA 0\n",
					namespace,
					fixture_ref("descriptor", .DESCRIPTOR, descriptor.count, descriptor_key),
					commit,
					previous,
					fixture_field_bytes("accepted_frontier", frontier),
					slice(document_ref, 3, document_ref.count - 3)
				)
			);
		}
		manifest_key := Service.digest_128(xx manifest);
		head := record_fixture(.HEAD, tprint("R 4\n%%F generation\nU %\n%", namespace, commit, generation, fixture_ref("manifest", .MANIFEST, manifest.count, manifest_key)));
		descriptor_file, _ := store_fixture_blob_path(root_name, descriptor_key);
		manifest_file, _ := store_fixture_blob_path(root_name, manifest_key);
		paths := string.[
			tprint("%/acl-false/head.txt", root_name),
			tprint("%/acl-false/descriptor.txt", root_name),
			descriptor_file,
			manifest_file
		];
		contents := string.[head, descriptor, descriptor, manifest];
		for paths {
			actual, found := read_entire_file(it);
			defer free(actual);

			assert(found && actual == contents[it_index], "Unexpected committed record: %", it);
		}
	}

	test_store_interrupted_bootstrap :: (
		root_name: string,
		units: []u16,
		root: *Service.Store_Windows_Root,
		binding: *Service.Store_Record_Binding,
		initial_key: Service.Digest_128
	) {
		head_path := tprint("%/acl-false/head.txt", root_name);
		descriptor_path := tprint("%/acl-false/descriptor.txt", root_name);
		points :: string.["0-0-1", "0-1-1", "0-0-2", "0-1-2", "0-0-3", "0-1-3", "0-0-4", "0-2-4"];
		for point: points {
			assert(Service.test_store_close_windows_root(root));
			kill_store_publication_child(root_name, point);
			published := point == "0-2-4";
			run_store_check_child(tprint("--store-publication-reader \"%\" %", root_name, ifx published then "old" else "missing"), CHILD_OK);
			assert(Service.test_store_admit_windows_root(units, root) == .NONE);
			assert((GetFileAttributesA(to_c_string(head_path,, temp)) != INVALID_FILE_ATTRIBUTES) == published);
			failure, manifest := Service.test_store_read_committed_manifest(root, binding, {});
			if published {
				assert(failure == .NONE && manifest.blob_key == initial_key && !manifest.values[12].number);
				Service.free_store_wire_decoded(*manifest);
				assert(!!DeleteFileA(to_c_string(head_path,, temp)));
			} else {
				assert(failure != .NONE);
				assert(Service.test_store_prepare_windows_layout(root, binding, 10, {}, true) == .UNAVAILABLE);
			}
			if GetFileAttributesA(to_c_string(descriptor_path,, temp)) != INVALID_FILE_ATTRIBUTES {
				assert(!!DeleteFileA(to_c_string(descriptor_path,, temp)));
			}
			assert(delete_directory(tprint("%/acl-false/staging", root_name)));
			assert(delete_directory(tprint("%/acl-false/blobs", root_name)));
			assert(Service.test_store_root_accepts_bootstrap(root));
		}
		print("S2 interrupted bootstrap: % attained checkpoints with fresh reader \e[92mPASS\e[0m\n", points.count);
	}

	test_store_interrupted_publication :: (
		root_name: string,
		units: []u16,
		root: *Service.Store_Windows_Root,
		binding: *Service.Store_Record_Binding,
		initial_head: string,
		initial_key: Service.Digest_128,
		initial_bytes: u64
	) {
		points :: string.["1-0-3", "1-1-3", "1-0-1", "1-1-1", "1-0-2", "1-2-2", "1-receipt"];

		head_path := tprint("%/acl-false/head.txt", root_name);
		for point: points {
			assert(Service.test_store_close_windows_root(root));
			kill_store_publication_child(root_name, point);
			replaced := point == "1-2-2" || point == "1-receipt";
			run_store_check_child(tprint("--store-publication-reader \"%\" %", root_name, ifx replaced then "new" else "old"), CHILD_OK);

			head := CreateFileA(to_c_string(head_path,, temp), FILE_GENERIC_READ, FILE_SHARE_READ);
			assert(head != INVALID_HANDLE_VALUE);
			raw_failure, raw := Service.test_store_read_open_file(head, 65536, context.allocator);
			CloseHandle(head);
			assert(raw_failure == .NONE);
			defer free(raw.data);

			assert((raw.(string) != initial_head) == replaced);
			assert(Service.test_store_admit_windows_root(units, root) == .NONE);
			failure, manifest := Service.test_store_read_committed_manifest(root, binding, {});
			assert(failure == .NONE && (manifest.blob_key != initial_key) == replaced);
			assert(manifest.values[10].number == (ifx replaced then 1 else 0).(u64));
			assert(manifest.values[12].number == manifest.values[10].number);
			Service.free_store_wire_decoded(*manifest);
			if replaced {
				write_store_fixture(head_path, initial_head, CREATE_ALWAYS);
			}
			assert(Service.test_store_collect_windows(root, binding, {}, 10));
			measured, usage := Service.test_store_measure_usage(root, {});
			assert(measured && usage.files == 4 && usage.bytes == initial_bytes);
		}
		print("S2 interrupted publication: % attained checkpoints, including receipt loss \e[92mPASS\e[0m\n", points.count);
	}

	test_store_interrupted_quarantine :: (root_name: string, units: []u16, root: *Service.Store_Windows_Root, binding: *Service.Store_Record_Binding, initial_head: string) {
		active := tprint("%/acl-false", root_name);
		quarantine := tprint("%/quarantine", active);
		epoch := tprint("%/0000000000000014", quarantine);
		head_path := tprint("%/head.txt", epoch);
		for point: string.["20-3-1", "20-3-2", "20-3-3", "20-3-4", "21-0-1", "21-2-4"] {
			moved := min(it_index + 1, 4);
			reinitialising := it_index >= 4;
			published := it_index == 5;
			assert(Service.test_store_close_windows_root(root));
			kill_store_publication_child(root_name, point);
			if it_index == 3 || published {
				run_store_check_child(tprint("--store-publication-reader \"%\" %", root_name, ifx published then "reinitialised" else "quarantined"), CHILD_OK);
			}
			assert(Service.test_store_admit_windows_root(units, root) == .NONE);
			layout := Service.test_store_prepare_windows_layout(root, binding, 21, {}, true);
			assert(layout == (ifx published then .READY else .UNAVAILABLE));
			preserved, found := read_entire_file(head_path);
			assert(found && preserved == initial_head);
			free(preserved.data);
			if published {
				failure, manifest := Service.test_store_read_committed_manifest(root, binding, {});
				assert(failure == .NONE && manifest.values[9].number == 20 && !manifest.values[12].number);
				Service.free_store_wire_decoded(*manifest);
				assert(!!DeleteFileA(to_c_string(tprint("%/head.txt", active),, temp)));
				assert(!!DeleteFileA(to_c_string(tprint("%/descriptor.txt", active),, temp)));
			}
			if reinitialising {
				assert(delete_directory(tprint("%/blobs", active)));
				assert(delete_directory(tprint("%/staging", active)));
			}
			for name: string.["head.txt", "descriptor.txt", "blobs", "staging"] {
				source := tprint("%/%", epoch, name);
				destination := tprint("%/%", active, name);
				assert((GetFileAttributesA(to_c_string(source,, temp)) != INVALID_FILE_ATTRIBUTES) == (it_index < moved));
				assert((GetFileAttributesA(to_c_string(destination,, temp)) != INVALID_FILE_ATTRIBUTES) == (it_index >= moved));
				if it_index < moved {
					assert(!!MoveFileA(to_c_string(source,, temp), to_c_string(destination,, temp)));
				}
			}
			assert(!!RemoveDirectoryA(to_c_string(epoch,, temp)));
			assert(!!RemoveDirectoryA(to_c_string(quarantine,, temp)));
			assert(Service.test_store_prepare_windows_layout(root, binding, 21, {}, false) == .READY);
		}
	}

	test_store_windows_proposal :: (
		root_name: string,
		root: *Service.Store_Windows_Root,
		binding: *Service.Store_Record_Binding,
		descriptor_length: s64,
		descriptor_key: Service.Digest_128
	) {
		BOOTSTRAP_STAMP :: "F stamp\nR 3\nF writer_epoch\nU 9\nF source_sequence\nU 0\nF origin\nV BOOTSTRAP 0\n";

		epoch: [8]u8 = [9, 0, 0, 0, 0, 0, 0, 0];
		first: [8]u8 = [1, 0, 0, 0, 0, 0, 0, 0];
		second: [8]u8 = [2, 0, 0, 0, 0, 0, 0, 0];
		previous := Service.make_key("store-commit", binding.store_namespace, epoch, first);
		commit := Service.make_key("store-commit", binding.store_namespace, epoch, second);
		session: Service.Session_ID = xx Service.make_key("session", xx "incarnation", first);
		frontier := Service.provider_frontier_id(binding.provider_namespace, session, 1);
		defer free(previous.data);
		defer free(commit.data);
		defer free(session.([]u8).data);
		defer free(frontier.data);

		namespace := fixture_field_bytes("store_namespace", binding.store_namespace);
		commit_field := fixture_field_bytes("commit", commit);
		previous_field := fixture_field_bytes("previous_commit", previous);
		frontier_field := fixture_field_bytes("accepted_frontier", frontier);
		descriptor := fixture_ref("descriptor", .DESCRIPTOR, descriptor_length, descriptor_key);
		manifest := record_fixture(
			.MANIFEST,
			tprint(
				"R 9\n%%%%F writer_epoch\nU 9\nF source_sequence\nU 1\n%F documents\nA 0\nF history\nA 0\n",
				namespace,
				descriptor,
				commit_field,
				previous_field,
				frontier_field
			)
		);
		manifest_key := Service.digest_128(xx manifest);
		head_prefix := tprint("R 4\n%%F generation\nU 2\n", namespace, commit_field);
		head := record_fixture(.HEAD, tprint("%%", head_prefix, fixture_ref("manifest", .MANIFEST, manifest.count, manifest_key)));
		prior_failure, prior := Service.test_store_read_committed_manifest(root, binding, {});
		assert(prior_failure == .NONE);
		defer Service.free_store_wire_decoded(*prior);

		intent := Service.Store_Intent.{writer_epoch = 9, sequence = 1, session = session, frontier = frontier};
		encoded, successor := Service.test_encode_store_intent_successor(*intent, prior.values, 1, 2, [], binding, {});
		assert(encoded && successor.head == head && successor.manifest == manifest);
		Service.test_free_store_intent_successor(*successor);
		assert(!Service.test_encode_store_intent_successor(*intent, prior.values, 0xFFFF_FFFF_FFFF_FFFF, 2, [], binding, {}));
		assert(!Service.test_encode_store_intent_successor(*intent, prior.values, 1, 2, [], binding, {transaction_bytes = 16}));
		order, predecessor := Service.test_store_compare_source_proposal(root, head, manifest, binding, {}, 9, false);
		assert(order == .READY && predecessor.volume_serial == root.identity.volume_serial);
		wrong := record_fixture(.HEAD, tprint("%%", head_prefix, fixture_ref("manifest", .MANIFEST, manifest.count + 1, manifest_key)));
		assert(Service.test_store_compare_source_proposal(root, wrong, manifest, binding, {}, 9, false) == .INVALID);

		document := Service.document_id(binding.provider_namespace, 7, xx "document");
		defer free(document.data);

		path_ok, path := Service.posix_path_value("/sample.jai");
		assert(path_ok);
		identity := fixture_field_bytes("document", document);
		path_field := fixture_field_bytes("absolute_path", Service.path_key(path));
		document_body := tprint(
			"R 4\n%1F binding\nR 3\n%1%2F provider_policy_version\nU 7\nF disk\nR 2\n%3F state\nV UNKNOWN 0\nF recovery\nV EMPTY 1\n%3",
			identity,
			path_field,
			BOOTSTRAP_STAMP
		);
		document_text := record_fixture(.DOCUMENT, document_body);
		document_key := Service.digest_128(xx document_text);
		named_ref := fixture_ref("", .DOCUMENT, document_text.count, document_key);
		ref := slice(named_ref, 3, named_ref.count - 3);
		descriptor_ok, syntax := Service.syntax_context_descriptor({visible_filename = path, visible_directory = path, relative_base = path});
		assert(descriptor_ok);
		context_text := record_fixture(.CONTEXT, tprint("R 2\n%%", fixture_field_bytes("context", Service.context_id(syntax)), fixture_field_bytes("descriptor", syntax)));
		context_key := Service.digest_128(xx context_text);
		context_ref := fixture_ref("context", .CONTEXT, context_text.count, context_key);
		observation := "F provenance\nR 3\nF provider_identity\nB 1 1\nH 70\nF observation_token\nB 1 1\nH 74\nF consistency\nV IMMUTABLE_CAPTURE 0\n";
		absent_body := tprint(
			"R 4\n%1F binding\nR 3\n%1%2F provider_policy_version\nU 7\nF disk\nR 2\n%3F state\nV ABSENT 2\n%4%5F recovery\nV EMPTY 1\n%3",
			identity,
			path_field,
			BOOTSTRAP_STAMP,
			context_ref,
			observation
		);
		absent_text := record_fixture(.DOCUMENT, absent_body);
		absent_key := Service.digest_128(xx absent_text);
		absent_named_ref := fixture_ref("", .DOCUMENT, absent_text.count, absent_key);
		absent_ref := slice(absent_named_ref, 3, absent_named_ref.count - 3);
		source_revision := Service.source_revision_of(xx "source");
		defer free(source_revision.data);

		source_text := record_fixture(.SOURCE, tprint("R 2\n%%", fixture_field_bytes("source_revision", source_revision), fixture_field_bytes("source_bytes", xx "source")));
		source_key := Service.digest_128(xx source_text);
		source_ref := fixture_ref("source", .SOURCE, source_text.count, source_key);
		operation := Service.make_key("operation", session.([]u8), first);
		installation := Service.provider_revision_id(binding.provider_namespace, session, document, xx "edit");
		defer free(operation.data);
		defer free(installation.data);

		live_stamp := tprint("R 3\nF writer_epoch\nU 9\nF source_sequence\nU 1\nF origin\nV SOURCE 2\n%%", fixture_field_bytes("session", session.([]u8)), fixture_field_bytes("operation", operation));
		provenance := tprint("F provenance\nR 3\nF origin\n%%%", live_stamp, fixture_field_bytes("installation_revision", installation), frontier_field);
		recovery_text := record_fixture(.RECOVERY, tprint("R 6\n%%%%%F created_unix_seconds\nS -1\n", fixture_field_bytes("workspace", binding.workspace), identity, source_ref, context_ref, provenance));
		recovery_key := Service.digest_128(xx recovery_text);
		recovery_ref := fixture_ref("candidate", .RECOVERY, recovery_text.count, recovery_key);
		candidate_body := tprint(
			"R 4\n%1F binding\nR 3\n%1%2F provider_policy_version\nU 7\nF disk\nR 2\n%3F state\nV UNKNOWN 0\nF recovery\nV CANDIDATE 2\nF stamp\n%4%5",
			identity,
			path_field,
			BOOTSTRAP_STAMP,
			live_stamp,
			recovery_ref
		);
		candidate_text := record_fixture(.DOCUMENT, candidate_body);
		candidate_key := Service.digest_128(xx candidate_text);
		candidate_named_ref := fixture_ref("", .DOCUMENT, candidate_text.count, candidate_key);
		candidate_ref := slice(candidate_named_ref, 3, candidate_named_ref.count - 3);
		history_revision := Service.source_revision_of(xx "older");
		defer free(history_revision.data);

		history_source := record_fixture(.SOURCE, tprint("R 2\n%%", fixture_field_bytes("source_revision", history_revision), fixture_field_bytes("source_bytes", xx "older")));
		history_key := Service.digest_128(xx history_source);
		history_ref := fixture_ref("source", .SOURCE, history_source.count, history_key);
		history := tprint("A 1\nR 5\n%%%F origin\nE OVERLAY\nF created_unix_seconds\nS -1\n", identity, history_ref, context_ref);
		manifest_prefix := tprint("R 9\n%%%%F writer_epoch\nU 9\nF source_sequence\nU 1\n%F documents\n", namespace, descriptor, commit_field, previous_field, frontier_field);
		staging_failure, staging, _ := Service.test_store_open_directory(root.directory, root.identity, .STAGING, false);
		assert(staging_failure == .NONE);
		defer CloseHandle(staging);

		document_file, document_shard: string;
		defer {
			if document_file.count {
				delete_store_fixture_blob(document_file, document_shard);
			}
		}

		previous_head := predecessor;
		for 1..4 {
			entries := string.[ref, tprint("%1%1", ref), absent_ref, candidate_ref][it - 1];
			entry_count := ifx it == 2 then 2 else 1;
			history_entries := ifx it == 4 then history else "A 0\n";
			graph := record_fixture(.MANIFEST, tprint("%A %\n%F history\n%", manifest_prefix, entry_count, entries, history_entries));
			graph_key := Service.digest_128(xx graph);
			graph_file, graph_shard := make_store_fixture_blob(root_name, graph_key, graph);
			defer delete_store_fixture_blob(graph_file, graph_shard);

			graph_ref := fixture_ref("manifest", .MANIFEST, graph.count, graph_key);
			graph_head := record_fixture(.HEAD, tprint("%%", head_prefix, graph_ref));
			if it == 1 {
				links := Service.Store_Intent_Document_Ref.[{document_key, document_text.count.(u64)}];
				linked, next := Service.test_encode_store_intent_successor(*intent, prior.values, 1, 2, links, binding, {});
				assert(linked && next.head == graph_head && next.manifest == graph);
				Service.test_free_store_intent_successor(*next);
				assert(Service.test_store_compare_source_proposal(root, graph_head, graph, binding, {}, 9, false) == .INVALID);
				assert(Service.test_store_publish_source_proposal(root, graph_head, graph, binding, {}, 9, false) == .REJECTED);
				document_file, document_shard = make_store_fixture_blob(root_name, document_key, document_text);
				assert(Service.test_store_publish_source_proposal(root, graph_head, graph, binding, {}, 9, false) == .COMMITTED);
				assert(Service.test_store_publish_source_proposal(root, graph_head, graph, binding, {}, 9, false) == .ALREADY_COMMITTED);
				replay, published := Service.test_store_compare_source_proposal(root, graph_head, graph, binding, {}, 9, false);
				assert(replay == .ALREADY_COMMITTED);
				previous_head = published;
			} else {
				stage_failure, staged := Service.test_store_write_staging(staging, 9, 1, it.(u64), xx graph_head, graph_head.count.(u64));
				assert(stage_failure == .NONE);
				assert(Service.test_store_publish_head(staging, root.directory, 9, 1, it.(u64), staged, *previous_head) == .NONE);
				previous_head = staged;
			}
			if it == 1 {
				delete_store_fixture_blob(document_file, document_shard);
				assert(Service.test_store_read_committed_manifest(root, binding, {}) != .NONE);
				document_file, document_shard = make_store_fixture_blob(root_name, document_key, document_text);

				failure, read := Service.test_store_read_committed_manifest(root, binding, {});
				assert(failure == .NONE && read.blob_key == graph_key, "Document graph read failed: %", failure);
				test_store_windows_intent_merge(root, binding, read.values, path, session, xx operation, frontier, document_key);
				Service.free_store_wire_decoded(*read);
				assert(Service.test_store_compare_source_proposal(root, graph_head, graph, binding, {}, 9, false) == .ALREADY_COMMITTED);
			} else if it == 2 {
				assert(Service.test_store_read_committed_manifest(root, binding, {}) == .UNSAFE_FILE);
			} else if it == 3 {
				absent_file, absent_shard := make_store_fixture_blob(root_name, absent_key, absent_text);
				defer delete_store_fixture_blob(absent_file, absent_shard);

				assert(Service.test_store_read_committed_manifest(root, binding, {}) != .NONE);
				context_file, context_shard := make_store_fixture_blob(root_name, context_key, context_text);
				defer delete_store_fixture_blob(context_file, context_shard);

				failure, read := Service.test_store_read_committed_manifest(root, binding, {});
				assert(failure == .NONE && read.blob_key == graph_key, "Absent disk graph read failed: %", failure);
				Service.free_store_wire_decoded(*read);
			} else {
				candidate_file, candidate_shard := make_store_fixture_blob(root_name, candidate_key, candidate_text);
				defer delete_store_fixture_blob(candidate_file, candidate_shard);

				missing_candidate, no_candidate := Service.test_store_read_committed_manifest(root, binding, {});
				assert(missing_candidate != .NONE && !no_candidate.values.count);
				recovery_file, recovery_shard := make_store_fixture_blob(root_name, recovery_key, recovery_text);
				defer delete_store_fixture_blob(recovery_file, recovery_shard);

				missing_source, no_source := Service.test_store_read_committed_manifest(root, binding, {});
				assert(missing_source != .NONE && !no_source.values.count);
				represented: u64 = 42;
				assert(Service.test_store_mark_committed(root, binding, {}, represented_source_bytes = *represented) == missing_source);
				assert(represented == 42);
				source_file, source_shard := make_store_fixture_blob(root_name, source_key, source_text);
				defer delete_store_fixture_blob(source_file, source_shard);

				history_file, history_shard := make_store_fixture_blob(root_name, history_key, history_source);
				defer delete_store_fixture_blob(history_file, history_shard);

				missing_context, no_context := Service.test_store_read_committed_manifest(root, binding, {});
				assert(missing_context != .NONE && !no_context.values.count);
				context_file, context_shard := make_store_fixture_blob(root_name, context_key, context_text);
				defer delete_store_fixture_blob(context_file, context_shard);

				failure, read := Service.test_store_read_committed_manifest(root, binding, {});
				assert(failure == .NONE && read.blob_key == graph_key, "Recovery and history graph read failed: %", failure);
				Service.free_store_wire_decoded(*read);
				expected := Service.Document_Binding.{document = document, provider_policy_version = 7, absolute_path = path};
				recovered, offer := Service.test_store_read_recovery(root, binding, *expected, {});
				assert(recovered == .NONE && offer.candidate.blob_key == recovery_key);
				assert(Service.bytes_equal(offer.source.values[2].bytes, xx "source") && offer.source_context.blob_key == context_key);
				Service.test_store_free_recovery(*offer);
				different_path_ok, different_path := Service.posix_path_value("/different.jai");
				assert(different_path_ok);
				expected.absolute_path = different_path;
				assert(Service.test_store_read_recovery(root, binding, *expected, {}) == .NOT_FOUND);
				mark_failure, marks, marked_manifest := Service.test_store_mark_committed(root, binding, {}, represented_source_bytes = *represented);
				assert(mark_failure == .NONE && marked_manifest == graph_key && represented == 11);
				for Service.Digest_128.[descriptor_key, graph_key, candidate_key, recovery_key, source_key, history_key, context_key] {
					assert(Service.test_store_blob_marked(*marks, it));
				}
				assert(!Service.test_store_blob_marked(*marks, absent_key));
				Service.test_store_free_marks(*marks);
			}
		}
	}

	test_store_windows_intent_merge :: (
		root: *Service.Store_Windows_Root,
		binding: *Service.Store_Record_Binding,
		manifest: []Service.Store_Wire_Value,
		path: Service.Path_Value,
		session: Service.Session_ID,
		operation: Service.Operation_ID,
		frontier: []u8,
		untouched: Service.Digest_128
	) {
		later := Service.document_id(binding.provider_namespace, 7, xx "z-document");
		earlier := Service.document_id(binding.provider_namespace, 7, xx "a-document");
		defer free(later.data);
		defer free(earlier.data);

		documents := Service.Store_Intent_Document.[
			{identity = later, changes = .RECOVERY, path = path, policy_version = 7},
			{identity = earlier, changes = .RECOVERY, path = path, policy_version = 7},
		];
		intent := Service.Store_Intent.{
			writer_epoch = 9,
			sequence = 2,
			session = session,
			operation = operation,
			frontier = frontier,
			documents = documents
		};
		ok, merged := Service.test_store_merge_intent(root, *intent, manifest, binding, {});
		assert(ok && merged.references.count == 3 && merged.edits.count == 2);
		defer Service.test_store_free_intent_merge(*merged);

		retained := false;
		for merged.references {
			retained ||= it.key == untouched;
		}
		assert(retained);
		for merged.edits {
			assert(it.count == 1);
			decoded, record := Service.decode_store_record(it.items[0].text, .DOCUMENT, binding = binding);
			assert(decoded && Service.bytes_equal(record.values[1].bytes, ifx it_index == 0 then earlier else later));
			Service.free_store_wire_decoded(*record);
		}

		documents[0].identity = earlier;
		assert(!Service.test_store_merge_intent(root, *intent, manifest, binding, {}));
	}

	make_store_fixture_blob :: (root_name: string, key: Service.Digest_128, text: string) -> (file: string, created_shard: string) {
		file, shard := store_fixture_blob_path(root_name, key);
		created := !!CreateDirectoryA(to_c_string(shard,, temp), null);
		assert(created || GetLastError() == ERROR_ALREADY_EXISTS);
		write_store_fixture(file, text, CREATE_NEW);
		return file, (ifx created then shard else "");
	}

	store_fixture_blob_path :: (root_name: string, key: Service.Digest_128) -> (file: string, shard: string) {
		DIGITS :: "0123456789ABCDEF";
		hex: [32]u8;
		for key.bytes {
			hex[it_index * 2] = DIGITS[it / 16];
			hex[it_index * 2 + 1] = DIGITS[it % 16];
		}

		prefix := tprint("%/acl-false/blobs/%", root_name, string.{2, hex.data});
		shard := tprint("%", prefix);
		file := tprint("%/%.txt", prefix, hex.(string));
		return file, shard;
	}

	delete_store_fixture_blob :: (file: string, created_shard: string) {
		assert(!!DeleteFileA(to_c_string(file,, temp)));
		if created_shard.count {
			assert(!!RemoveDirectoryA(to_c_string(created_shard,, temp)));
		}
	}

	test_store_windows_read_blob :: (root_name: string, root: *Service.Store_Windows_Root) {
		DIGITS :: "0123456789ABCDEF";

		revision := Service.source_revision_of(xx "source bytes");
		defer free(revision.data);

		body := tprint("R 2\n%%", fixture_field_bytes("source_revision", revision), fixture_field_bytes("source_bytes", xx "source bytes"));
		text := record_fixture(.SOURCE, body);
		key := Service.digest_128(xx text);
		hex: [32]u8;
		for key.bytes {
			hex[it_index * 2] = DIGITS[it / 16];
			hex[it_index * 2 + 1] = DIGITS[it % 16];
		}

		prefix := tprint("%/acl-false/blobs", root_name);
		blob_path := tprint("%", prefix);
		shard_path := tprint("%/%", prefix, string.{2, hex.data});
		file_path := tprint("%/%/%.txt", prefix, string.{2, hex.data}, hex.(string));
		stage_path := tprint("%/acl-false/0000000000000001-0000000000000000-0000000000000002.tmp", root_name);
		defer RemoveDirectoryA(to_c_string(blob_path,, temp));
		defer RemoveDirectoryA(to_c_string(shard_path,, temp));
		defer DeleteFileA(to_c_string(file_path,, temp));
		defer DeleteFileA(to_c_string(stage_path,, temp));

		failure, blobs, identity := Service.test_store_open_directory(root.directory, root.identity, .BLOBS, true);
		assert(failure == .NONE);
		defer CloseHandle(blobs);

		shard_failure, shard, _ := Service.test_store_open_directory(blobs, identity, .SHARD, true, key.bytes[0]);
		assert(shard_failure == .NONE);
		defer CloseHandle(shard);

		length := text.count.(u64);
		stage_failure, staged := Service.test_store_write_staging(root.directory, 1, 0, 2, xx text, length);
		assert(stage_failure == .NONE);
		assert(Service.test_store_install_blob(root.directory, shard, 1, 0, 2, staged, key) == .NONE);
		read_failure, record := Service.test_store_read_blob_record(root, key, .SOURCE, length, {});
		assert(read_failure == .NONE && record.values[2].bytes.(string) == "source bytes");
		Service.free_store_wire_decoded(*record);
		assert(Service.test_store_read_blob_record(root, key, .CONTEXT, length, {}) == .UNSAFE_FILE);
		assert(Service.test_store_read_blob_record(root, key, .SOURCE, length + 1, {}) == .INVALID_SIZE);
		assert(Service.test_store_read_blob_record(root, key, .SOURCE, length - 1, {}) == .INVALID_SIZE);
		assert(!!DeleteFileA(to_c_string(file_path,, temp)));
		other_revision := Service.source_revision_of(xx "source byte!");
		defer free(other_revision.data);

		other_body := tprint("R 2\n%%", fixture_field_bytes("source_revision", other_revision), fixture_field_bytes("source_bytes", xx "source byte!"));
		other_text := record_fixture(.SOURCE, other_body);
		assert(other_text.count == text.count);
		other_failure, other_staged := Service.test_store_write_staging(root.directory, 1, 0, 2, xx other_text, length);
		assert(other_failure == .NONE);
		assert(Service.test_store_install_blob(root.directory, shard, 1, 0, 2, other_staged, key) == .NONE);
		assert(Service.test_store_read_blob_record(root, key, .SOURCE, length, {}) == .UNSAFE_FILE);
	}

	test_store_windows_reconcile :: (root_name: string, root: *Service.Store_Windows_Root) {
		DIGITS :: "0123456789ABCDEF";

		head_path := tprint("%/acl-false/head.txt", root_name);
		defer DeleteFileA(to_c_string(head_path,, temp));

		stage_path := tprint("%/acl-false/0000000000000001-0000000000000000-0000000000000001.tmp", root_name);
		defer DeleteFileA(to_c_string(stage_path,, temp));

		binding := Service.Store_Record_Binding.{xx "store", xx "workspace", xx "provider", 7};
		token: [8]u8 = [1, 0, 0, 0, 0, 0, 0, 0];
		namespace := fixture_field_bytes("store_namespace", binding.store_namespace);
		commit := fixture_field_bytes("commit", Service.make_key("store-commit", binding.store_namespace, token, token));
		profile := fixture_field_bytes("profile", xx Service.STORE_PROFILE);
		workspace := fixture_field_bytes("workspace", binding.workspace);
		provider := fixture_field_bytes("provider_namespace", binding.provider_namespace);
		schema := fixture_field_bytes("wire_schema", xx Service.STORE_TEXT_SCHEMA);
		descriptor_body := tprint("R 7\n%%%%F document_policy_version\nU 7\nF ownership\nE WORKSPACE_EXCLUSIVE\n%", profile, namespace, workspace, provider, schema);
		descriptor_text := record_fixture(.DESCRIPTOR, descriptor_body);
		descriptor_key := Service.digest_128(xx descriptor_text);
		descriptor := fixture_ref("descriptor", .DESCRIPTOR, descriptor_text.count, descriptor_key);
		manifest_body := tprint("R 9\n%%%F previous_commit\nN\nF writer_epoch\nU 1\nF source_sequence\nU 0\nF accepted_frontier\nN\nF documents\nA 0\nF history\nA 0\n", namespace, descriptor, commit);
		manifest_text := record_fixture(.MANIFEST, manifest_body);
		manifest_key := Service.digest_128(xx manifest_text);
		manifest := fixture_ref("manifest", .MANIFEST, manifest_text.count, manifest_key);
		first := record_fixture(.HEAD, tprint("R 4\n%%F generation\nU 1\n%", namespace, commit, manifest));
		nonce := token;
		nonce[0] = 2;
		other_commit := fixture_field_bytes("commit", Service.make_key("store-commit", binding.store_namespace, token, nonce));
		second := record_fixture(.HEAD, tprint("R 4\n%%F generation\nU 2\n%", namespace, other_commit, manifest));
		assert(Service.test_store_reconcile_head(root, xx first, {}, *binding, {}) == .PREDECESSOR);
		assert(Service.test_store_read_committed_manifest(root, *binding, {}) == .NOT_FOUND);
		assert(Service.test_store_reconcile_head(root, xx second, xx first, *binding, {}) == .UNREADABLE);
		stage_failure, staged := Service.test_store_write_staging(root.directory, 1, 0, 1, xx first, first.count.(u64));
		assert(stage_failure == .NONE);
		assert(Service.test_store_publish_head(root.directory, root.directory, 1, 0, 1, staged, null) == .NONE);
		assert(Service.test_store_reconcile_head(root, xx first, {}, *binding, {}) == .PROPOSAL);
		assert(Service.test_store_reconcile_head(root, xx second, xx first, *binding, {}) == .PREDECESSOR);
		assert(Service.test_store_reconcile_head(root, xx second, {}, *binding, {}) == .DIFFERENT_HEAD);
		assert(Service.test_store_reconcile_head(root, xx first, {}, *binding, {file_bytes = 1}) == .UNREADABLE);
		assert(Service.test_store_read_committed_manifest(root, *binding, {}) != .NONE);

		hex: [32]u8;
		for manifest_key.bytes {
			hex[it_index * 2] = DIGITS[it / 16];
			hex[it_index * 2 + 1] = DIGITS[it % 16];
		}

		prefix := tprint("%/acl-false/blobs", root_name);
		blobs_path := tprint("%", prefix);
		shard_prefix := tprint("%/%", prefix, string.{2, hex.data});
		shard_path := tprint("%", shard_prefix);
		manifest_path := tprint("%/%.txt", shard_prefix, hex.(string));
		assert(!!CreateDirectoryA(to_c_string(blobs_path,, temp), null));
		defer assert(!!RemoveDirectoryA(to_c_string(blobs_path,, temp)));

		assert(!!CreateDirectoryA(to_c_string(shard_path,, temp), null));
		defer assert(!!RemoveDirectoryA(to_c_string(shard_path,, temp)));

		{
			file := CreateFileA(to_c_string(manifest_path,, temp), FILE_GENERIC_WRITE, 0, null, CREATE_NEW);
			assert(file != INVALID_HANDLE_VALUE);
			defer CloseHandle(file);

			written: DWORD;
			assert(WriteFile(file, manifest_text.data, manifest_text.count.(u32), *written, null) && written == manifest_text.count);
		}

		defer assert(!!DeleteFileA(to_c_string(manifest_path,, temp)));

		assert(Service.test_store_read_committed_manifest(root, *binding, {}) == .NOT_FOUND);
		descriptor_path := tprint("%/acl-false/descriptor.txt", root_name);
		defer assert(!!DeleteFileA(to_c_string(descriptor_path,, temp)));

		write_store_fixture(descriptor_path, descriptor_text, CREATE_NEW);
		assert(Service.test_store_read_committed_manifest(root, *binding, {}) != .NONE);
		for descriptor_key.bytes {
			hex[it_index * 2] = DIGITS[it / 16];
			hex[it_index * 2 + 1] = DIGITS[it % 16];
		}

		descriptor_shard := tprint("%/%", prefix, string.{2, hex.data});
		descriptor_shard_path := tprint("%", descriptor_shard);
		created_shard := !!CreateDirectoryA(to_c_string(descriptor_shard_path,, temp), null);
		assert(created_shard || GetLastError() == ERROR_ALREADY_EXISTS);
		defer {
			if created_shard {
				assert(!!RemoveDirectoryA(to_c_string(descriptor_shard_path,, temp)));
			}
		}

		descriptor_blob_path := tprint("%/%.txt", descriptor_shard, hex.(string));
		defer assert(!!DeleteFileA(to_c_string(descriptor_blob_path,, temp)));

		write_store_fixture(descriptor_blob_path, descriptor_text, CREATE_NEW);
		read_failure, committed := Service.test_store_read_committed_manifest(root, *binding, {});
		assert(read_failure == .NONE && committed.blob_key == manifest_key);
		Service.free_store_wire_decoded(*committed);
		ast := unsupported_ast_fixture();
		write_store_fixture(head_path, ast, TRUNCATE_EXISTING);
		{
			set_reject_store_mutations(true);
			defer set_reject_store_mutations(false);

			probe := Wire_Allocation_Probe.{delegate = context.allocator, reject_at = 2};
			allocator := Allocator.{proc = wire_probe, data = *probe};
			ast_failure, rejected := Service.test_store_read_committed_manifest(root, *binding, {}, allocator);
			assert(ast_failure == .UNSAFE_FILE && !rejected.values.count);
			assert(probe.attempts == 1 && probe.frees == 1 && !probe.live);
			retained, found := read_entire_file(head_path);
			defer free(retained.data);

			assert(found && retained == ast);
		}

		write_store_fixture(head_path, first, TRUNCATE_EXISTING);
		read_failure, committed = Service.test_store_read_committed_manifest(root, *binding, {});
		assert(read_failure == .NONE && committed.blob_key == manifest_key);
		Service.free_store_wire_decoded(*committed);
		other_descriptor := record_fixture(.DESCRIPTOR, tprint("R 7\n%%%%F document_policy_version\nU 8\nF ownership\nE WORKSPACE_EXCLUSIVE\n%", profile, namespace, workspace, provider, schema));
		write_store_fixture(descriptor_path, other_descriptor, TRUNCATE_EXISTING);
		assert(Service.test_store_read_committed_manifest(root, *binding, {}) == .UNSAFE_FILE);
		write_store_fixture(descriptor_path, descriptor_text, TRUNCATE_EXISTING);
		other_failure, other_staged := Service.test_store_write_staging(root.directory, 1, 0, 1, xx second, second.count.(u64));
		assert(other_failure == .NONE);
		assert(Service.test_store_publish_head(root.directory, root.directory, 1, 0, 1, other_staged, *staged) == .NONE);
		assert(Service.test_store_read_committed_manifest(root, *binding, {}) == .UNSAFE_FILE);
	}

	write_store_fixture :: (path: string, text: string, disposition: u32) {
		file := CreateFileA(to_c_string(path,, temp), FILE_GENERIC_WRITE, 0, null, disposition);
		assert(file != INVALID_HANDLE_VALUE);
		defer CloseHandle(file);

		written: DWORD;
		assert(WriteFile(file, text.data, text.count.(u32), *written, null) && written == text.count);
	}

	store_lock_child :: (root_name: string) {
		root_path := tprint("%", root_name);
		root := CreateFileA(
			to_c_string(root_path,, temp),
			FILE_GENERIC_READ | FILE_GENERIC_WRITE | FILE_GENERIC_EXECUTE,
			FILE_SHARE_READ | FILE_SHARE_WRITE,
			null,
			OPEN_EXISTING,
			FILE_FLAG_BACKUP_SEMANTICS
		);
		if root == INVALID_HANDLE_VALUE {
			ExitProcess(CHILD_LOCK_FAILED);
		}

		failure, lock := Service.test_store_acquire_owner_lock(root);
		if failure == .NONE {
			CloseHandle(lock);
		}

		CloseHandle(root);
		if failure == .CONTENDED {
			ExitProcess(CHILD_LOCK_CONTENDED);
		}


		ExitProcess(ifx failure == .NONE then CHILD_OK else CHILD_LOCK_FAILED);
	}

	run_store_lock_child :: (root_name: string, expected: DWORD) {
		run_store_check_child(tprint("--store-lock-child \"%\"", root_name), expected);
	}

	run_store_check_child :: (arguments: string, expected: DWORD, wall_ns: *s64 = null) {
		application: [4096]u8;
		length := GetModuleFileNameA(null, application.data, application.count);
		assert(length > 0 && length < application.count);
		command := tprint("\"%\" %", string.{length, application.data}, arguments);
		startup: STARTUPINFOA;
		startup.cb = size_of(STARTUPINFOA);
		child: PROCESS_INFORMATION;
		started := current_time_monotonic();
		declare_fixture_process(string.{length, application.data}, command);
		assert(!!CreateProcessA(application.data, to_c_string(command,, temp), null, null, 0, 0, null, null, *startup, *child));
		defer CloseHandle(child.hProcess);
		defer CloseHandle(child.hThread);

		if WaitForSingleObject(child.hProcess, FIXTURE_WAIT_MS) != WAIT_OBJECT_0 {
			TerminateProcess(child.hProcess, CHILD_LOCK_FAILED);
			assert(false, "Store check child did not finish within the wait bound: %.", arguments);
		}
		if wall_ns {
			wall_ns.* = phase7_restart_ns(current_time_monotonic() - started);
		}

		code: DWORD;
		assert(!!GetExitCodeProcess(child.hProcess, *code));
		assert(code == expected, "Store check child returned %, wanted %: %.", code, expected, arguments);
	}

	test_store_windows_owner_lock :: (phase7_peaks := false) {
		PAYLOAD :: "staged store bytes";
		NEW_HEAD :: "new head bytes";

		root_name := tprint("%/.build/store-wire-lock-%", get_working_directory(), GetCurrentProcessId());
		root_path := tprint("%", root_name);
		lock_path := tprint("%/owner.lock", root_name);
		assert(!!CreateDirectoryA(to_c_string(root_path,, temp), null));
		defer RemoveDirectoryA(to_c_string(root_path,, temp));
		defer DeleteFileA(to_c_string(lock_path,, temp));

		root := CreateFileA(
			to_c_string(root_path,, temp),
			FILE_GENERIC_READ | FILE_GENERIC_WRITE | FILE_GENERIC_EXECUTE,
			FILE_SHARE_READ | FILE_SHARE_WRITE,
			null,
			OPEN_EXISTING,
			FILE_FLAG_BACKUP_SEMANTICS
		);
		assert(root != INVALID_HANDLE_VALUE);
		defer CloseHandle(root);

		assert(!Service.test_store_private_acl(root));
		test_store_windows_acl(root_name, false, phase7_peaks);
		if phase7_peaks {
			return;
		}


		test_store_windows_acl(root_name, true);
		test_harness_store_default(root_name);

		{
			identity_ok, root_identity := Service.test_store_open_file_identity(root);
			assert(identity_ok);
			wrong_parent := root_identity;
			wrong_parent.file_id[0] ^= 1;
			wrong_failure, wrong_child, _ := Service.test_store_open_directory(root, wrong_parent, .BLOBS, true);
			assert(wrong_failure == .UNSAFE_FILE && wrong_child == INVALID_HANDLE_VALUE);
			missing_failure, missing_child, _ := Service.test_store_open_directory(root, root_identity, .BLOBS, false);
			assert(missing_failure != .NONE && missing_child == INVALID_HANDLE_VALUE);
			blobs_path := tprint("%/blobs", root_name);
			defer assert(!!RemoveDirectoryA(to_c_string(blobs_path,, temp)));

			failure, blobs, blobs_identity := Service.test_store_open_directory(root, root_identity, .BLOBS, true);
			assert(failure == .NONE && blobs != INVALID_HANDLE_VALUE);
			defer CloseHandle(blobs);

			shard_path := tprint("%/blobs/AF", root_name);
			defer assert(!!RemoveDirectoryA(to_c_string(shard_path,, temp)));
			shard_failure, shard, shard_identity := Service.test_store_open_directory(blobs, blobs_identity, .SHARD, true, 0xAF);
			assert(shard_failure == .NONE && shard != INVALID_HANDLE_VALUE);
			defer CloseHandle(shard);

			reopen_failure, reopened, reopened_identity := Service.test_store_open_directory(blobs, blobs_identity, .SHARD, false, 0xAF);
			assert(reopen_failure == .NONE && reopened != INVALID_HANDLE_VALUE);
			defer CloseHandle(reopened);

			assert(Service.test_store_same_file(shard_identity, reopened_identity));
		}

		{
			active_path := tprint("%/replaceable-root", root_name);
			original_path := tprint("%/moved-root", root_name);
			assert(!!CreateDirectoryA(to_c_string(active_path,, temp), null));
			defer assert(!!RemoveDirectoryA(to_c_string(active_path,, temp)));

			original_identity: Service.Store_File_Identity;
			for replacement: bool.[false, true] {
				if replacement {
					assert(!!MoveFileA(to_c_string(active_path,, temp), to_c_string(original_path,, temp)));
					assert(!!CreateDirectoryA(to_c_string(active_path,, temp), null));
				}
				directory := CreateFileA(
					to_c_string(active_path,, temp),
					FILE_GENERIC_READ | FILE_GENERIC_WRITE | FILE_GENERIC_EXECUTE,
					FILE_SHARE_READ | FILE_SHARE_WRITE,
					null,
					OPEN_EXISTING,
					FILE_FLAG_BACKUP_SEMANTICS
				);
				assert(directory != INVALID_HANDLE_VALUE);
				defer assert(!!CloseHandle(directory));

				identified, identity := Service.test_store_open_file_identity(directory);
				assert(identified);
				if !replacement {
					original_identity = identity;
				} else {
					assert(!Service.test_store_same_file(original_identity, identity));
				}

				assert(!Service.test_store_open_attempt);
				store_open_control_attempts = 0;
				Service.test_store_open_attempt = count_store_open_control;
				defer Service.test_store_open_attempt = null;

				failure, child, _ := Service.test_store_open_directory(directory, original_identity, .BLOBS, false);
				assert(child == INVALID_HANDLE_VALUE);
				if replacement {
					assert(failure == .UNSAFE_FILE && store_open_control_attempts == 0);
				} else {
					assert(failure == .IO_ERROR && store_open_control_attempts == 1);
				}
			}

			assert(!!RemoveDirectoryA(to_c_string(original_path,, temp)));
			print("S8 replaced parent rejects stale identity before native relative open \e[92mPASS\e[0m\n");
		}

		staged_path := tprint("%/000000000000000A-0000000000000000-000000000000000F.tmp", root_name);
		defer DeleteFileA(to_c_string(staged_path,, temp));

		staging_attempt_parent = root;
		staging_attempt_bytes = PAYLOAD.count.(u32);
		staging_attempt_count = 0;
		assert(!Service.test_store_staging_attempt);
		Service.test_store_staging_attempt = observe_staging_attempt;
		defer Service.test_store_staging_attempt = null;

		assert(Service.test_store_write_staging(root, 10, 0, 15, xx PAYLOAD, (PAYLOAD.count - 1).(u64)) == .INVALID);
		assert(Service.test_store_write_staging(root, 10, 0, 0, xx PAYLOAD, PAYLOAD.count.(u64)) == .INVALID);
		assert(!staging_attempt_count);
		stage_failure, staged_identity := Service.test_store_write_staging(root, 10, 0, 15, xx PAYLOAD, PAYLOAD.count.(u64));
		assert(stage_failure == .NONE && staging_attempt_count == 2);
		assert(Service.test_store_write_staging(root, 10, 0, 15, xx "different bytes", PAYLOAD.count.(u64)) == .COLLISION);
		assert(staging_attempt_count == 2);
		Service.test_store_staging_attempt = null;
		print("S7/S8 staging write and flush attempts match the authored target \e[92mPASS\e[0m\n");
		{
			staged := CreateFileA(to_c_string(staged_path,, temp), FILE_GENERIC_READ, 0);
			assert(staged != INVALID_HANDLE_VALUE);
			defer CloseHandle(staged);

			identity_ok, identity := Service.test_store_open_file_identity(staged);
			assert(identity_ok && Service.test_store_same_file(staged_identity, identity));
			read_failure, contents := Service.test_store_read_open_file(staged, PAYLOAD.count.(u64), context.allocator);
			assert(read_failure == .NONE && contents.(string) == PAYLOAD);
			free(contents.data);
		}

		blob_path := tprint("%/00000000000000000000000000000000.txt", root_name);
		defer DeleteFileA(to_c_string(blob_path,, temp));

		second_stage_path := tprint("%/000000000000000A-0000000000000000-0000000000000010.tmp", root_name);
		defer DeleteFileA(to_c_string(second_stage_path,, temp));

		third_stage_path := tprint("%/000000000000000A-0000000000000000-0000000000000011.tmp", root_name);
		defer DeleteFileA(to_c_string(third_stage_path,, temp));

		wrong_identity := staged_identity;
		wrong_identity.file_id[0] ^= 1;
		store_rename_parent = root;
		store_rename_count = 0;
		assert(!Service.test_store_rename_attempt);
		Service.test_store_rename_attempt = observe_store_rename;
		defer Service.test_store_rename_attempt = null;

		assert(Service.test_store_install_blob(root, root, 10, 0, 15, wrong_identity, {}) == .IO_ERROR);
		assert(!store_rename_count);
		assert(Service.test_store_install_blob(root, root, 10, 0, 15, staged_identity, {}) == .NONE);
		second_failure, second_identity := Service.test_store_write_staging(root, 10, 0, 16, xx "staged store byte!", PAYLOAD.count.(u64));
		assert(second_failure == .NONE);
		assert(Service.test_store_install_blob(root, root, 10, 0, 16, second_identity, {}) == .COLLISION);
		third_failure, third_identity := Service.test_store_write_staging(root, 10, 0, 17, xx PAYLOAD, PAYLOAD.count.(u64));
		assert(third_failure == .NONE);
		assert(Service.test_store_install_blob(root, root, 10, 0, 17, third_identity, {}) == .ALREADY_PRESENT);
		{
			blob := CreateFileA(to_c_string(blob_path,, temp), FILE_GENERIC_READ, 0);
			assert(blob != INVALID_HANDLE_VALUE);
			defer CloseHandle(blob);

			identity_ok, identity := Service.test_store_open_file_identity(blob);
			assert(identity_ok && Service.test_store_same_file(staged_identity, identity));
			read_failure, contents := Service.test_store_read_open_file(blob, PAYLOAD.count.(u64), context.allocator);
			assert(read_failure == .NONE && contents.(string) == PAYLOAD);
			free(contents.data);
		}

		head_path := tprint("%/head.txt", root_name);
		defer DeleteFileA(to_c_string(head_path,, temp));

		head_stage_path := tprint("%/000000000000000A-0000000000000000-0000000000000012.tmp", root_name);
		defer DeleteFileA(to_c_string(head_stage_path,, temp));

		assert(Service.test_store_publish_head(root, root, 10, 0, 17, third_identity, null) == .NONE);
		head_failure, head_identity := Service.test_store_write_staging(root, 10, 0, 18, xx NEW_HEAD, NEW_HEAD.count.(u64));
		assert(head_failure == .NONE);
		assert(Service.test_store_publish_head(root, root, 10, 0, 18, head_identity, null) == .STALE);
		assert(Service.test_store_publish_head(root, root, 10, 0, 18, head_identity, *wrong_identity) == .STALE);
		assert(store_rename_count == 5);
		old_head := CreateFileA(to_c_string(head_path,, temp), FILE_GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_DELETE);
		assert(old_head != INVALID_HANDLE_VALUE);
		defer CloseHandle(old_head);

		assert(Service.test_store_publish_head(root, root, 10, 0, 18, head_identity, *third_identity) == .NONE);
		assert(store_rename_count == 6);
		Service.test_store_rename_attempt = null;
		print("S7/S8 native blob and head rename attempts match authored targets \e[92mPASS\e[0m\n");
		old_bytes: [PAYLOAD.count]u8;
		old_read: DWORD;
		assert(ReadFile(old_head, old_bytes.data, old_bytes.count, *old_read) && old_read == old_bytes.count);
		assert(old_bytes.(string) == PAYLOAD);
		{
			head := CreateFileA(to_c_string(head_path,, temp), FILE_GENERIC_READ, 0);
			assert(head != INVALID_HANDLE_VALUE);
			defer CloseHandle(head);

			identity_ok, identity := Service.test_store_open_file_identity(head);
			assert(identity_ok && Service.test_store_same_file(head_identity, identity));
			read_failure, contents := Service.test_store_read_open_file(head, NEW_HEAD.count.(u64), context.allocator);
			assert(read_failure == .NONE && contents.(string) == NEW_HEAD);
			free(contents.data);
		}

		first_identity: Service.Store_File_Identity;
		{
			failure, lock := Service.test_store_acquire_owner_lock(root);
			assert(failure == .NONE && lock != INVALID_HANDLE_VALUE);
			defer CloseHandle(lock);

			identity_ok, identity := Service.test_store_open_file_identity(lock);
			assert(identity_ok);
			first_identity = identity;
			wrong_root_failure, wrong_root_lock := Service.test_store_acquire_owner_lock(lock);
			assert(wrong_root_failure == .UNSAFE_FILE && wrong_root_lock == INVALID_HANDLE_VALUE);
			contender_failure, contender := Service.test_store_acquire_owner_lock(root);
			assert(contender_failure == .CONTENDED && contender == INVALID_HANDLE_VALUE);
			run_store_lock_child(root_name, CHILD_LOCK_CONTENDED);
		}

		run_store_lock_child(root_name, CHILD_OK);
		{
			failure, reopened := Service.test_store_acquire_owner_lock(root);
			assert(failure == .NONE && reopened != INVALID_HANDLE_VALUE);
			defer CloseHandle(reopened);

			identity_ok, identity := Service.test_store_open_file_identity(reopened);
			assert(identity_ok && Service.test_store_same_file(first_identity, identity));
		}

		alias_path := tprint("%/owner-alias.lock", root_name);
		if !CreateHardLinkA(to_c_string(alias_path,, temp), to_c_string(lock_path,, temp), null) {
			error := GetLastError();
			assert(false, "CreateHardLinkA failed for % with Windows error %", lock_path, error);
		}

		defer DeleteFileA(to_c_string(alias_path,, temp));

		linked_failure, linked := Service.test_store_acquire_owner_lock(root);
		assert(linked_failure == .UNSAFE_FILE && linked == INVALID_HANDLE_VALUE);
	}

	STORE_READ_PAYLOAD :: "store read fixture";
	store_read_observed_handle: HANDLE;
	store_read_information_attempts: int;
	store_read_rewind_attempts: int;
	store_read_data_attempts: int;

	observe_store_read_information :: (handle: HANDLE, class: FILE_INFO_BY_HANDLE_CLASS, capacity: u32) {
		assert(handle == store_read_observed_handle);
		if store_read_information_attempts % 2 == 0 {
			assert(class == .FileStandardInfo && capacity == size_of(FILE_STANDARD_INFO));
		} else {
			assert(class == .FileAttributeTagInfo && capacity == 2 * size_of(DWORD));
		}
		store_read_information_attempts += 1;
	}

	observe_store_read_rewind :: (handle: HANDLE) {
		assert(handle == store_read_observed_handle);
		store_read_rewind_attempts += 1;
	}

	observe_store_read_data :: (handle: HANDLE, requested: u32) {
		assert(handle == store_read_observed_handle && requested == xx STORE_READ_PAYLOAD.count);
		store_read_data_attempts += 1;
	}

	test_store_windows_read :: () {
		PAYLOAD :: STORE_READ_PAYLOAD;

		name := tprint(".build/store-wire-read-%.tmp", GetCurrentProcessId());
		handle := CreateFileA(to_c_string(name,, temp), FILE_GENERIC_READ | FILE_GENERIC_WRITE, 0, null, CREATE_NEW, FILE_ATTRIBUTE_NORMAL);
		assert(handle != INVALID_HANDLE_VALUE);
		defer {
			CloseHandle(handle);
			DeleteFileA(to_c_string(name,, temp));
		}

		probe := Wire_Allocation_Probe.{delegate = context.allocator, reject_at = 1};
		allocator := Allocator.{proc = wire_probe, data = *probe};
		{
			store_read_observed_handle = handle;
			store_read_information_attempts = 0;
			store_read_rewind_attempts = 0;
			store_read_data_attempts = 0;
			Service.test_store_file_information_attempt = observe_store_read_information;
			Service.test_store_file_rewind_attempt = observe_store_read_rewind;
			Service.test_store_file_read_attempt = observe_store_read_data;
			defer {
				Service.test_store_file_information_attempt = null;
				Service.test_store_file_rewind_attempt = null;
				Service.test_store_file_read_attempt = null;
			}

			failure, empty := Service.test_store_read_open_file(handle, PAYLOAD.count.(u64), allocator);
			assert(failure == .INVALID_SIZE && !empty.count && !empty.data && !probe.attempts);
			assert(store_read_information_attempts == 2 && !store_read_rewind_attempts && !store_read_data_attempts);

			written: DWORD;
			assert(WriteFile(handle, PAYLOAD.data, xx PAYLOAD.count, *written, null) && written == xx PAYLOAD.count);
			oversize_failure, oversized := Service.test_store_read_open_file(handle, (PAYLOAD.count - 1).(u64), allocator);
			assert(oversize_failure == .INVALID_SIZE && !oversized.count && !oversized.data && !probe.attempts);
			assert(store_read_information_attempts == 4 && !store_read_rewind_attempts && !store_read_data_attempts);

			denied_failure, denied := Service.test_store_read_open_file(handle, PAYLOAD.count.(u64), allocator);
			assert(denied_failure == .OUT_OF_MEMORY && !denied.count && !denied.data && probe.attempts == 1 && !probe.live);
			assert(store_read_information_attempts == 6 && store_read_rewind_attempts == 1 && !store_read_data_attempts);

			read_failure, contents := Service.test_store_read_open_file(handle, PAYLOAD.count.(u64), allocator);
			assert(read_failure == .NONE && contents.(string) == PAYLOAD);
			free(contents.data,, allocator);
			assert(probe.attempts == 2 && !probe.live);
			assert(store_read_information_attempts == 10 && store_read_rewind_attempts == 2 && store_read_data_attempts == 1);
		}
		print("S7/S8 native file read attempts respect size and allocation checks \e[92mPASS\e[0m\n");

		directory := CreateFileA(".".data, FILE_GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS);
		assert(directory != INVALID_HANDLE_VALUE);
		defer CloseHandle(directory);

		directory_failure, directory_bytes := Service.test_store_read_open_file(directory, PAYLOAD.count.(u64), allocator);
		assert(directory_failure == .UNSAFE_FILE && !directory_bytes.count && !directory_bytes.data && probe.attempts == 2);

		second_directory := CreateFileA(
			".".data,
			FILE_GENERIC_READ,
			FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
			null,
			OPEN_EXISTING,
			FILE_FLAG_BACKUP_SEMANTICS
		);
		assert(second_directory != INVALID_HANDLE_VALUE);
		defer CloseHandle(second_directory);

		file_ok, file_identity := Service.test_store_open_file_identity(handle);
		directory_ok, directory_identity := Service.test_store_open_file_identity(directory);
		second_ok, second_identity := Service.test_store_open_file_identity(second_directory);
		assert(file_ok && directory_ok && second_ok);
		assert(Service.test_store_same_file(directory_identity, second_identity));
		assert(!Service.test_store_same_file(directory_identity, file_identity));
		assert(!Service.test_store_open_file_identity(INVALID_HANDLE_VALUE));

		other_volume := directory_identity;
		other_volume.volume_serial ^= 1;
		assert(!Service.test_store_same_file(directory_identity, other_volume));

		other_file := directory_identity;
		other_file.file_id[other_file.file_id.count - 1] ^= 1;
		assert(!Service.test_store_same_file(directory_identity, other_file));
	}
}

fixture_slice :: (text: string, count: s64) -> string {
	return {data = text.data, count = count};
}

seal_fixture :: (prefix: string) -> string {
	DIGITS :: "0123456789ABCDEF";

	digest := Service.digest_128(xx prefix);
	hex: [32]u8;
	for digest.bytes {
		hex[2 * it_index] = DIGITS[it / 16];
		hex[2 * it_index + 1] = DIGITS[it % 16];
	}

	return tprint("%HASH %\n", prefix, hex.(string));
}

main :: () {
	PREFIX :: "[1]\nJAI_CACHE_TEXT\nKIND SOURCE\nSCHEMA jai-cache-store-source/1\nBODY\nU 0\nEND\n";

	#if OS == .WINDOWS {
		args := get_command_line_arguments();
		if args.count == 3 && args[1] == "--phase7-process-control" {
			test_process_attempt_observer(args[2]);
			return;
		}


		if args.count == 2 && args[1] == "--phase7-process-control-child" {
			return;
		}


		phase7_process_observed = args.count >= 2 && args[1] == "--phase7-process-observed";
		if phase7_process_observed {
			assert(args.count == 3 || (args.count == 4 && args[3] == "--phase7-w5-configured"));
			phase7_process_output = args[2];
			install_process_observer();
		}
		phase7_w5_configured = (
			args.count == 2 && args[1] == "--phase7-w5-configured"
			|| phase7_process_observed && args.count == 4
		);
		if phase7_w5_configured {
			print("W5 store quotas: configured session disk bytes\n");
		}
		if args.count == 2 && args[1] == "--phase7-p5-pilot" {
			test_store_windows_owner_lock(phase7_peaks = true);
			return;
		}


		if args.count == 3 && args[1] == "--phase7-w6-round" {
			assert(args[2] == "1" || args[2] == "2");
			phase7_w6_round = ifx args[2] == "1" then 1 else 2;
			test_store_windows_owner_lock();
			return;
		}


		if args.count == 3 && args[1] == "--store-lock-child" {
			store_lock_child(args[2]);
		}
		if args.count == 4 && args[1] == "--phase7-restart-reader" {
			phase7_restart_reader(args[2], args[3]);
			return;
		}


		if args.count == 4 && args[1] == "--store-publication-reader" {
			store_publication_reader(args[2], args[3]);
			return;
		}


		if args.count == 5 && args[1] == "--store-publication-child" {
			store_publication_child(args[2], args[3], args[4]);
			ExitProcess(CHILD_CHECKPOINT_NOT_REACHED);
		}
	}


	input := seal_fixture(PREFIX);
	ok, frame := Service.store_wire_preflight(input, .SOURCE);
	assert(ok && frame.rows == 1 && frame.body == "U 0\n" && frame.blob_key == Service.digest_128(xx input));
	assert(!Service.store_wire_preflight(input, .HEAD));
	assert(!Service.store_wire_preflight(input, .SOURCE, {file_bytes = input.count.(u64) - 1}));
	assert(!Service.store_wire_preflight(input, .SOURCE, {records = 0}));
	for 0..input.count - 1 {
		assert(!Service.store_wire_preflight(fixture_slice(input, it), .SOURCE));
	}

	bad := copy_string(input,, temp);
	bad[bad.count - 2] = xx (ifx bad[bad.count - 2] == "0" then #char "1" else #char "0");
	assert(!Service.store_wire_preflight(bad, .SOURCE));
	assert(!Service.store_wire_preflight(tprint("%\n", input), .SOURCE));
	for string.["U  0", "U 0 ", " U 0", "U\t0", "U 0\r", "# comment", ""] {
		invalid := seal_fixture(tprint("[1]\nJAI_CACHE_TEXT\nKIND SOURCE\nSCHEMA jai-cache-store-source/1\nBODY\n%\nEND\n", it));
		assert(!Service.store_wire_preflight(invalid, .SOURCE));
	}

	test_body();
	test_source_record();
	test_nested_body();
	test_wire_depth();
	test_wire_catalogue();
	test_store_records();
	test_store_policy();
	test_store_source_commit_order();
	#if OS == .WINDOWS {
		test_store_windows_read();
		test_store_windows_owner_lock();
		if phase7_process_observed {
			finish_process_observation(phase7_process_output);
			uninstall_process_observer();
		}
	}
	print("Service store wire \e[92mPASS.\e[0m\n");
}

fixture_names :: (kind: Service.Store_Wire_Kind) -> string, string {
	tags :: string.["DESCRIPTOR", "SOURCE", "CONTEXT", "RECOVERY", "DOCUMENT", "MANIFEST", "HEAD"];
	names :: string.["descriptor", "source", "context", "recovery", "document", "manifest", "head"];
	return tags[kind.(s64)], tprint("jai-cache-store-%/1", names[kind.(s64)]);
}

record_fixture :: (kind: Service.Store_Wire_Kind, body: string) -> string {
	tag, schema := fixture_names(kind);
	return seal_fixture(tprint("[1]\nJAI_CACHE_TEXT\nKIND %\nSCHEMA %\nBODY\n%END\n", tag, schema, body));
}

fixture_field_bytes :: (field: string, value: []u8) -> string {
	DIGITS :: "0123456789ABCDEF";
	hex: [128]u8;
	count := (value.count + 63) / 64;
	result := tprint("F %\nB % %\n", field, value.count, count);
	for 0..count - 1 {
		start := it * 64;
		length := min(64, value.count - start);
		for 0..length - 1 {
			byte := value[start + it];
			hex[2 * it] = DIGITS[byte / 16];
			hex[2 * it + 1] = DIGITS[byte % 16];
		}

		result = tprint("%H %\n", result, fixture_slice(hex.(string), 2 * length));
	}

	return result;
}

fixture_ref :: (field: string, kind: Service.Store_Wire_Kind, wire_bytes: s64, digest: Service.Digest_128) -> string {
	tag, schema := fixture_names(kind);
	return tprint(
		"F %\nR 4\nF kind\nE %\n%%F wire_bytes\nU %\n",
		field,
		tag,
		fixture_field_bytes("schema", xx schema),
		fixture_field_bytes("key", digest.bytes),
		wire_bytes
	);
}

fixture_record_roundtrip :: (kind: Service.Store_Wire_Kind, body: string, binding: *Service.Store_Record_Binding, expected := true) {
	text := record_fixture(kind, body);
	assert(Service.store_wire_preflight(text, kind));
	probe := Wire_Allocation_Probe.{delegate = context.default_allocator};
	allocator := Allocator.{proc = wire_probe, data = *probe};
	limits := Service.Store_Wire_Limits.{file_bytes = text.count.(u64)};
	ok, decoded := Service.decode_store_record(text, kind, limits, allocator, binding);
	assert(ok == expected);
	if ok {
		assert(probe.live > 0);
		encoded, output, key := Service.encode_store_record(kind, decoded.values, binding = binding);
		assert(encoded && output == text && key == decoded.blob_key && key == Service.digest_128(xx text));
		free(output.data);
		Service.free_store_wire_decoded(*decoded);
	}
	assert(!probe.live, "Typed wire record % leaked decoded backing.", kind);
	attempts := probe.attempts;
	if expected {
		for rejection: 1..attempts {
			probe.attempts = 0;
			probe.reject_at = rejection;
			assert(!Service.decode_store_record(text, kind, limits, allocator, binding));
			assert(probe.attempts == rejection && !probe.live, "Typed wire record % failed rollback at allocation %.", kind, rejection);
		}
	}
	probe.attempts = 0;
	probe.reject_at = 0;
	limits.file_bytes -= 1;
	assert(!Service.decode_store_record(text, kind, limits, allocator, binding));
	assert(!probe.attempts && !probe.live);
}

test_store_records :: () {
	STAMP :: "R 3\nF writer_epoch\nU 1\nF source_sequence\nU 0\nF origin\nV BOOTSTRAP 0\n";

	context.allocator = temp;
	host: []u8 = xx "h";
	workspace_token: []u8 = xx "w";
	workspace := Service.make_key("workspace", host, workspace_token);
	binding := Service.Store_Record_Binding.{xx "store", workspace, xx "provider", 7};
	profile := fixture_field_bytes("profile", xx Service.STORE_PROFILE);
	namespace := fixture_field_bytes("store_namespace", binding.store_namespace);
	workspace_field := fixture_field_bytes("workspace", workspace);
	provider := fixture_field_bytes("provider_namespace", binding.provider_namespace);
	tail := fixture_field_bytes("wire_schema", xx Service.STORE_TEXT_SCHEMA);
	descriptor := tprint("R 7\n%%%%F document_policy_version\nU 7\nF ownership\nE WORKSPACE_EXCLUSIVE\n%", profile, namespace, workspace_field, provider, tail);
	fixture_record_roundtrip(.DESCRIPTOR, descriptor, *binding);
	wrong_binding := binding;
	wrong_binding.document_policy_version += 1;
	fixture_record_roundtrip(.DESCRIPTOR, descriptor, *wrong_binding, false);

	path_ok, path := Service.posix_path_value("/project/example.jai");
	assert(path_ok);
	descriptor_ok, syntax := Service.syntax_context_descriptor({visible_filename = path, visible_directory = path, relative_base = path});
	assert(descriptor_ok);
	identity := Service.context_id(syntax);
	syntax_field := fixture_field_bytes("descriptor", syntax);
	context_body := tprint("R 2\n%%", fixture_field_bytes("context", identity), syntax_field);
	fixture_record_roundtrip(.CONTEXT, context_body, null);
	fixture_record_roundtrip(.CONTEXT, tprint("R 2\n%%", fixture_field_bytes("context", workspace), syntax_field), null, false);
	encoded_context, context_artifact := Service.test_encode_store_intent_context({identity, syntax}, {});
	assert(encoded_context && context_artifact.text == record_fixture(.CONTEXT, context_body));
	assert(context_artifact.key == Service.digest_128(xx context_artifact.text));
	free(context_artifact.text.data);

	empty_revision := Service.source_revision_of([]);
	source_body := tprint("R 2\n%%", fixture_field_bytes("source_revision", empty_revision), fixture_field_bytes("source_bytes", []));
	fixture_record_roundtrip(.SOURCE, source_body, null);
	encoded_source, source_artifact := Service.test_encode_store_intent_source({empty_revision, []}, {});
	assert(encoded_source && source_artifact.text == record_fixture(.SOURCE, source_body));
	assert(!Service.test_encode_store_intent_source({empty_revision, xx "different"}, {}));
	free(source_artifact.text.data);
	free(empty_revision.data);
	PAYLOAD :: "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz+/-";
	for length: 63..65 {
		bytes := fixture_slice(PAYLOAD, length).([]u8);
		revision := Service.source_revision_of(bytes);
		revision_field := fixture_field_bytes("source_revision", revision);
		bytes_field := fixture_field_bytes("source_bytes", bytes);
		fixture_record_roundtrip(.SOURCE, tprint("R 2\n%%", revision_field, bytes_field), null);
		wrong_order := record_fixture(.SOURCE, tprint("R 2\n%%", bytes_field, revision_field));
		assert(Service.store_wire_preflight(wrong_order, .SOURCE));
		probe := Wire_Allocation_Probe.{delegate = context.default_allocator};
		allocator := Allocator.{proc = wire_probe, data = *probe};
		assert(!Service.decode_store_record(wrong_order, .SOURCE, allocator = allocator));
		assert(!probe.attempts && !probe.live);
		free(revision.data);
	}

	document := Service.document_id(binding.provider_namespace, 7, xx "doc");
	document_field := fixture_field_bytes("document", document);
	disk := tprint("F disk\nR 2\nF stamp\n%F state\nV UNKNOWN 0\n", STAMP);
	slot := tprint("F recovery\nV EMPTY 1\nF stamp\n%", STAMP);
	path_field := fixture_field_bytes("absolute_path", Service.path_key(path));
	document_body := tprint(
		"R 4\n%1F binding\nR 3\n%1%2F provider_policy_version\nU 7\n%3%4",
		document_field,
		path_field,
		disk,
		slot
	);
	fixture_record_roundtrip(.DOCUMENT, document_body, *binding);

	digest := Service.digest_128(xx "blob");
	source_ref := fixture_ref("source", .SOURCE, 200, digest);
	context_ref := fixture_ref("context", .CONTEXT, 300, digest);
	token: [8]u8 = [1, 0, 0, 0, 0, 0, 0, 0];
	session_bytes: []u8 = xx "incarnation";
	session := Service.make_key("session", session_bytes, token);
	session_id: Service.Session_ID = xx session;
	revision := Service.provider_revision_id(binding.provider_namespace, session_id, document, xx "state");
	frontier := Service.provider_frontier_id(binding.provider_namespace, session_id, 1);
	operation := Service.make_key("operation", session, token);
	live_stamp := tprint("R 3\nF writer_epoch\nU 1\nF source_sequence\nU 1\nF origin\nV SOURCE 2\n%%", fixture_field_bytes("session", session), fixture_field_bytes("operation", operation));
	provenance := tprint("F provenance\nR 3\nF origin\n%%%", live_stamp, fixture_field_bytes("installation_revision", revision), fixture_field_bytes("accepted_frontier", frontier));
	recovery := tprint("R 6\n%%%%%F created_unix_seconds\n", workspace_field, document_field, source_ref, context_ref, provenance);
	fixture_record_roundtrip(.RECOVERY, tprint("%S -1\n", recovery), *binding);
	fixture_record_roundtrip(.RECOVERY, tprint("%S -2\n", recovery), *binding, false);

	content: []u8 = xx "persisted";
	content_revision := Service.source_revision_of(content);
	defer free(content_revision.data);

	projected := Service.Store_Intent_Document.{
		identity = document,
		path = path,
		policy_version = 7,
		disk_kind = .PRESENT,
		disk_source = {content_revision, content},
		disk_context = {identity, syntax},
		disk_provenance = {provider_identity = xx "provider", observation_token = xx "capture"},
		has_recovery = true,
		recovery_source = {content_revision, content},
		recovery_context = {identity, syntax},
		installation = revision
	};
	intent := Service.Store_Intent.{writer_epoch = 1, sequence = 1, session = session_id, operation = xx operation, frontier = frontier};
	projected_ok, artifacts := Service.test_encode_store_intent_document(*intent, *projected, *binding, {});
	assert(projected_ok && artifacts.count == 6 && artifacts.items[4].kind == .RECOVERY && artifacts.items[5].kind == .DOCUMENT);
	defer Service.test_free_store_intent_artifacts(*artifacts);

	old_ok, old := Service.decode_store_record(artifacts.items[5].text, .DOCUMENT, binding = *binding);
	assert(old_ok && old.values[28].number == 1);
	defer Service.free_store_wire_decoded(*old);

	preserved := ([]Service.Store_Wire_Value).{old.values.count - 28, old.values.data + 28};
	projected.disk_kind = .ABSENT;
	projected.has_recovery = false;
	intent.sequence = 2;
	next_ok, next := Service.test_encode_store_intent_document(*intent, *projected, *binding, {}, preserved_recovery = preserved);
	assert(next_ok && next.count == 2 && next.items[0].kind == .CONTEXT);
	defer Service.test_free_store_intent_artifacts(*next);

	read_ok, read := Service.decode_store_record(next.items[1].text, .DOCUMENT, binding = *binding);
	assert(read_ok && read.values[9].number == 2 && read.values[13].number == 1);
	defer Service.free_store_wire_decoded(*read);

	assert(read.values.count - 23 == preserved.count);
	for preserved {
		actual := read.values[23 + it_index];
		assert(actual.type == it.type && actual.number == it.number && Service.bytes_equal(actual.bytes, it.bytes));
	}

	commit := fixture_field_bytes("commit", Service.make_key("store-commit", binding.store_namespace, token, token));
	manifest_ref := fixture_ref("manifest", .MANIFEST, 500, digest);
	head := tprint("R 4\n%%F generation\n", namespace, commit);
	fixture_record_roundtrip(.HEAD, tprint("%U 1\n%", head, manifest_ref), *binding);
	fixture_record_roundtrip(.HEAD, tprint("%U 0\n%", head, manifest_ref), *binding, false);
	fixture_record_roundtrip(.HEAD, tprint("%U 1\n%", head, fixture_ref("manifest", .CONTEXT, 500, digest)), *binding, false);
	valid, decoded := Service.decode_store_record(record_fixture(.HEAD, tprint("%U 1\n%", head, manifest_ref)), .HEAD, binding = *binding);
	assert(valid);
	reference: []Service.Store_Wire_Value = {data = decoded.values.data + 4, count = 5};
	assert(Service.store_reference_matches(reference, .MANIFEST, 500, digest));
	assert(!Service.store_reference_matches(reference, .MANIFEST, 499, digest));
	assert(!Service.store_reference_matches(reference, .MANIFEST, 500, Service.digest_128(xx "different blob")));
	Service.free_store_wire_decoded(*decoded);

	descriptor_ref := fixture_ref("descriptor", .DESCRIPTOR, 400, digest);
	manifest_prefix := tprint("R 9\n%%%F previous_commit\nN\nF writer_epoch\nU 1\nF source_sequence\nU 0\nF accepted_frontier\nN\nF documents\nA 0\nF history\n", namespace, descriptor_ref, commit);
	fixture_record_roundtrip(.MANIFEST, tprint("%A 0\n", manifest_prefix), *binding);
	history := tprint("R 5\n%%%F origin\nE DISK\nF created_unix_seconds\nS -1\n", document_field, source_ref, context_ref);
	fixture_record_roundtrip(.MANIFEST, tprint("%A 1\n%", manifest_prefix, history), *binding);
	fixture_record_roundtrip(.MANIFEST, tprint("%1A 2\n%2%2", manifest_prefix, history), *binding, false);
	bootstrap_ok, bootstrap := Service.test_store_encode_bootstrap(*binding, 1, {});
	assert(bootstrap_ok);
	defer Service.test_store_free_bootstrap(*bootstrap);

	expected_descriptor := record_fixture(.DESCRIPTOR, descriptor);
	descriptor_key := Service.digest_128(xx expected_descriptor);
	expected_descriptor_ref := fixture_ref("descriptor", .DESCRIPTOR, expected_descriptor.count, descriptor_key);
	expected_manifest := record_fixture(
		.MANIFEST,
		tprint("R 9\n%%%F previous_commit\nN\nF writer_epoch\nU 1\nF source_sequence\nU 0\nF accepted_frontier\nN\nF documents\nA 0\nF history\nA 0\n", namespace, expected_descriptor_ref, commit)
	);
	manifest_key := Service.digest_128(xx expected_manifest);
	expected_manifest_ref := fixture_ref("manifest", .MANIFEST, expected_manifest.count, manifest_key);
	expected_head := record_fixture(.HEAD, tprint("%U 1\n%", head, expected_manifest_ref));
	assert(bootstrap.descriptor == expected_descriptor && bootstrap.descriptor_key == descriptor_key);
	assert(bootstrap.manifest == expected_manifest && bootstrap.manifest_key == manifest_key);
	assert(bootstrap.head == expected_head);
	disk_bytes := (2 * expected_descriptor.count + expected_manifest.count + expected_head.count).(u64);
	exact_ok, exact := Service.test_store_encode_bootstrap(*binding, 1, {disk_bytes = disk_bytes, files = 4});
	assert(exact_ok && exact.head == expected_head);
	Service.test_store_free_bootstrap(*exact);
	assert(!Service.test_store_encode_bootstrap(*binding, 1, {disk_bytes = disk_bytes - 1}));
	assert(!Service.test_store_encode_bootstrap(*binding, 1, {files = 3}));
	assert(!Service.test_store_encode_bootstrap(*binding, 0, {}));
	assert(!Service.store_document_order_valid(document, document));
	assert(Service.store_document_order_valid(xx "a", xx "b"));
}

test_store_source_commit_order :: () {
	current := Service.Store_Source_Commit.{
		commit = xx "commit 2",
		predecessor = xx "commit 1",
		head = xx "head 2",
		manifest = Service.digest_128(xx "manifest 2"),
		frontier = xx "frontier 2",
		generation = 2,
		writer_epoch = 1,
		sequence = 2
	};
	proposal := Service.Store_Source_Commit.{
		commit = xx "commit 3",
		predecessor = xx "commit 2",
		head = xx "head 3",
		manifest = Service.digest_128(xx "manifest 3"),
		frontier = xx "frontier 3",
		generation = 3,
		writer_epoch = 1,
		sequence = 3
	};
	assert(Service.test_store_source_commit_order(current, proposal, 1, false) == .READY);
	assert(Service.test_store_source_commit_order(current, current, 1, false) == .ALREADY_COMMITTED);
	assert(Service.test_store_source_commit_order(current, proposal, 2, false) == .INVALID);
	modified := current;
	modified.head = xx "different head";
	assert(Service.test_store_source_commit_order(current, modified, 1, false) == .CONFLICT);
	modified = proposal;
	modified.sequence = 2;
	assert(Service.test_store_source_commit_order(current, modified, 1, false) == .CONFLICT);
	modified.sequence = 1;
	assert(Service.test_store_source_commit_order(current, modified, 1, false) == .STALE);
	modified.writer_epoch = 2;
	assert(Service.test_store_source_commit_order(current, modified, 2, false) == .STALE);
	assert(Service.test_store_source_commit_order(current, modified, 2, true) == .READY);
	modified.predecessor = xx "commit 1";
	assert(Service.test_store_source_commit_order(current, modified, 2, true) == .STALE);
}

store_limit_request_vectors :: () -> string {
	fields := string.[
		"file_bytes",
		"manifest_bytes",
		"line_bytes",
		"value_bytes",
		"key_bytes",
		"records",
		"elements",
		"depth",
		"decoded_bytes",
		"transaction_bytes",
		"disk_bytes",
		"files",
	];
	code := "";
	for fields {
		ceiling := ifx it == "depth" then 64 else 0x7FFF_FFFF_FFFF_FFFF;
		code = tprint(
			#string END
%1{
	default_ok, defaults := Service.resolve_store_limits(.{});
	assert(default_ok && defaults.%2 == %3);
	unset_ok, unset := Service.resolve_store_limits(.{%2 = -1});
	assert(unset_ok && unset.%2 == %3);
	zero_ok, zero := Service.resolve_store_limits(.{%2 = 0});
	assert(zero_ok && zero.%2 == 0);
	positive_ok, positive := Service.resolve_store_limits(.{%2 = 17});
	assert(positive_ok && positive.%2 == 17);
	bound_ok, bound := Service.resolve_store_limits(.{%2 = %3});
	assert(bound_ok && bound.%2 == %3);
	assert(!Service.resolve_store_limits(.{%2 = -2}));
}
END
			,
			code,
			it,
			ceiling
		);
	}

	return code;
}

test_store_policy :: () {
	context.allocator = temp;
	#insert #run store_limit_request_vectors();
	one_over_ok, one_over := Service.resolve_store_limits(.{depth = 65});
	assert(one_over_ok && one_over.depth == 64);
	print("A12 store limit request fields and depth ceiling \e[92mPASS\e[0m\n");

	host: []u8 = xx "host";
	project: []u8 = xx "project";
	policy := Service.Store_Policy.{
		store_namespace = xx "store",
		workspace = Service.make_key("workspace", host, project),
		provider_namespace = xx "provider"
	};
	root_text := "D:/project";
	#if OS != .WINDOWS then root_text = "/project";
	ok, root := fixture_native_path(root_text);
	assert(ok);
	status, resolved, limits := Service.resolve_store_policy(policy, root, 7);
	assert(status == .READY && limits.depth == Service.STORE_WIRE_DEPTH_MAX && limits.disk_bytes == Service.STORE_WIRE_MAX);
	defer free(resolved.root.code_units.data);

	spelling_ok, spelling := Service.try_path_spelling(resolved.root);
	assert(spelling_ok);
	defer free(spelling.data);

	separator := ifx OS == .WINDOWS then "\\" else "/";
	assert(spelling == tprint("%%%", root_text, separator, Service.STORE_ROOT_NAME));
	escape_ok, escape := fixture_native_path(tprint("%/../escape", root_text));
	assert(escape_ok);
	policy.root = escape;
	assert(Service.resolve_store_policy(policy, root, 7) == .INVALID);
	policy.root = {};
	policy.required_guarantee = .POWER_LOSS_DURABLE;
	assert(Service.resolve_store_policy(policy, root, 7) == .UNSUPPORTED);
	policy.enabled = false;
	assert(Service.resolve_store_policy(policy, {}, 7) == .DISABLED);
	policy.enabled = true;
	policy.required_guarantee = .PROCESS_ATOMIC;
	policy.recovery_retention = .{kind = .EXPIRE, max_age_seconds = 0};
	assert(Service.resolve_store_policy(policy, root, 7) == .INVALID);
	policy.recovery_retention.max_age_seconds = 10;
	assert(Service.resolve_store_policy(policy, root, 7) == .UNSUPPORTED);
	policy.recovery_retention = {};
	policy.limits.files = 3;
	assert(Service.resolve_store_policy(policy, root, 7) == .LIMIT);
	policy.limits.files = 4;
	file_status, file_policy := Service.resolve_store_policy(policy, root, 7);
	assert(file_status == .READY);
	free(file_policy.root.code_units.data);
	policy.limits.depth = 2;
	assert(Service.resolve_store_policy(policy, root, 7) == .LIMIT);
	policy.limits.depth = 3;
	depth_status, depth_policy := Service.resolve_store_policy(policy, root, 7);
	assert(depth_status == .READY);
	free(depth_policy.root.code_units.data);
	policy.limits.file_bytes = 0;
	assert(Service.resolve_store_policy(policy, root, 7) == .LIMIT);
	policy.limits.file_bytes = -2;
	assert(Service.resolve_store_policy(policy, root, 7) == .INVALID);
	retention := Service.Store_Retention.{kind = .EXPIRE, max_age_seconds = 10};
	assert(Service.store_recovery_age(retention, 7, 17, false) == .ELIGIBLE);
	assert(Service.store_recovery_age(retention, 7, 17, true) == .RETAIN);
	assert(Service.store_recovery_age(retention, 7, 16, false) == .RETAIN);
	assert(Service.store_recovery_age(retention, 7, 6, false) == .TIME_UNAVAILABLE);
	assert(Service.store_recovery_age(retention, -1, 17, false) == .TIME_UNAVAILABLE);
}

fixture_native_path :: (text: string) -> bool, Service.Path_Value {
	#if OS == .WINDOWS {
		ok, path := Service.windows_path_value(text);
		return ok, path;
	} else {
		ok, path := Service.posix_path_value(text);
		return ok, path;
	}
}

source_fixture :: (body: string) -> string {
	return seal_fixture(tprint("[1]\nJAI_CACHE_TEXT\nKIND SOURCE\nSCHEMA jai-cache-store-source/1\nBODY\n%END\n", body));
}

test_source_record :: () {
	revision := Service.source_revision_of(xx "abc");
	defer free(revision.data);

	values := Service.Store_Wire_Value.[
		{type = .RECORD},
		{type = .KEY, bytes = revision},
		{type = .BYTES, bytes = xx "abc"}
	];
	key := Service.Store_Wire_Schema.{type = .KEY};
	bytes := Service.Store_Wire_Schema.{type = .BYTES};
	fields := Service.Store_Wire_Field.[
		{"source_revision", *key},
		{"source_bytes", *bytes}
	];
	schema := Service.Store_Wire_Schema.{type = .RECORD, fields = fields};
	ok, text := Service.encode_store_wire(.SOURCE, *schema, values);
	assert(ok);
	defer free(text.data);

	valid, record := Service.decode_store_record(text, .SOURCE);
	assert(valid && record.values[2].bytes.(string) == "abc");
	Service.free_store_wire_decoded(*record);
	values[2].bytes = xx "abd";
	sealed, forged := Service.encode_store_wire(.SOURCE, *schema, values);
	assert(sealed);
	defer free(forged.data);

	assert(Service.store_wire_preflight(forged, .SOURCE));
	assert(!Service.decode_store_record(forged, .SOURCE));
}

wire_probe :: (mode: Allocator_Mode, size: s64, old_size: s64, memory: *void, data: *void) -> *void {
	probe := data.(*Wire_Allocation_Probe);
	if mode == .ALLOCATE {
		probe.attempts += 1;
		if probe.attempts == probe.reject_at {
			return null;
		}
	}


	result := probe.delegate.proc(mode, size, old_size, memory, probe.delegate.data);
	if mode == .ALLOCATE && result {
		probe.live += 1;
	} else if mode == .FREE && memory {
		probe.live -= 1;
		probe.frees += 1;
	}

	return result;
}

test_body :: () {
	BODY :: "R 2\nF source_revision\nB 1 1\nH 00\nF source_bytes\nB 2 1\nH FF0A\n";

	key := Service.Store_Wire_Schema.{type = .KEY};
	bytes := Service.Store_Wire_Schema.{type = .BYTES};
	fields := Service.Store_Wire_Field.[{"source_revision", *key}, {"source_bytes", *bytes}];
	schema := Service.Store_Wire_Schema.{type = .RECORD, fields = fields};
	input := source_fixture(BODY);
	ok, decoded := Service.decode_store_wire(input, .SOURCE, *schema);
	assert(ok && decoded.values.count == 3);
	defer Service.free_store_wire_decoded(*decoded);

	assert(Service.bytes_equal(decoded.values[1].bytes, xx "\x00"));
	assert(Service.bytes_equal(decoded.values[2].bytes, xx "\xFF\n"));
	encoded_ok, encoded, blob := Service.encode_store_wire(.SOURCE, *schema, decoded.values);
	assert(encoded_ok && encoded == input && blob == decoded.blob_key);
	free(encoded.data);
	assert(!Service.decode_store_wire(input, .SOURCE, *schema, {key_bytes = 0}));
	assert(!Service.decode_store_wire(input, .SOURCE, *schema, {depth = 1}));
	assert(!Service.decode_store_wire(input, .SOURCE, *schema, {decoded_bytes = 2}));
	decoded_bytes := (3 * size_of(Service.Store_Wire_Value) + 3).(u64);
	limits := Service.Store_Wire_Limits.{
		file_bytes = input.count.(u64),
		line_bytes = 37,
		value_bytes = 2,
		key_bytes = 1,
		records = 7,
		elements = 2,
		depth = 2,
		decoded_bytes = decoded_bytes,
		transaction_bytes = input.count.(u64) + decoded_bytes,
	};
	probe := Wire_Allocation_Probe.{delegate = context.allocator};
	allocator := Allocator.{proc = wire_probe, data = *probe};
	exact_ok, exact := Service.decode_store_wire(input, .SOURCE, *schema, limits, allocator);
	assert(exact_ok && probe.attempts == 2 && probe.live == 2);
	Service.free_store_wire_decoded(*exact);
	assert(!probe.live);
	write_ok, exact_text := Service.encode_store_wire(.SOURCE, *schema, decoded.values, limits, allocator);
	assert(write_ok && exact_text == input && probe.attempts == 3 && probe.live == 1);
	free(exact_text.data,, allocator);
	assert(!probe.live);
	limits.transaction_bytes -= 1;
	assert(!Service.decode_store_wire(input, .SOURCE, *schema, limits, allocator));
	assert(!Service.encode_store_wire(.SOURCE, *schema, decoded.values, limits, allocator));
	assert(probe.attempts == 3 && !probe.live);
	limits.transaction_bytes += 1;
	for reject_at: 1..2 {
		probe.attempts = 0;
		probe.reject_at = reject_at;
		assert(!Service.decode_store_wire(input, .SOURCE, *schema, limits, allocator));
		assert(probe.attempts == reject_at && !probe.live);
	}

	probe.attempts = 0;
	probe.reject_at = 1;
	assert(!Service.encode_store_wire(.SOURCE, *schema, decoded.values, limits, allocator));
	assert(probe.attempts == 1 && !probe.live);
	probe.attempts = 0;
	bad_checksum := copy_string(input,, temp);
	bad_checksum[bad_checksum.count - 2] = xx (ifx bad_checksum[bad_checksum.count - 2] == "0" then #char "1" else #char "0");
	assert(!Service.decode_store_wire(bad_checksum, .SOURCE, *schema, allocator = allocator));
	assert(!Service.decode_store_wire("", .SOURCE, *schema, allocator = allocator));
	assert(!Service.decode_store_wire("not a cache record", .SOURCE, *schema, allocator = allocator));
	assert(!Service.decode_store_wire(tprint("\xEF\xBB\xBF%", input), .SOURCE, *schema, allocator = allocator));
	bad_version := seal_fixture(tprint("[1.0]\nJAI_CACHE_TEXT\nKIND SOURCE\nSCHEMA jai-cache-store-source/1\nBODY\n%END\n", BODY));
	assert(!Service.decode_store_wire(bad_version, .SOURCE, *schema, allocator = allocator));
	duplicate_field := source_fixture("R 2\nF source_revision\nB 1 1\nH 00\nF source_revision\nB 0 0\n");
	assert(!Service.decode_store_wire(duplicate_field, .SOURCE, *schema, allocator = allocator));
	for string.["R 02\n", "R 2\nF source_bytes\nB 0 0\n", "R 2\nF source_revision\nB 1 1\nH ff\n", "R 2\nF source_revision\nB 64 2\n"] {
		assert(!Service.decode_store_wire(source_fixture(it), .SOURCE, *schema, allocator = allocator));
	}

	assert(!probe.attempts && !probe.live);
}

test_nested_body :: () {
	CHUNK :: "000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F202122232425262728292A2B2C2D2E2F303132333435363738393A3B3C3D3E3F";
	chunk_schema := Service.Store_Wire_Schema.{type = .BYTES};
	for length: 63..64 {
		fixture := source_fixture(tprint("B % 1\nH %\n", length, fixture_slice(CHUNK, length * 2)));
		ok, chunk := Service.decode_store_wire(fixture, .SOURCE, *chunk_schema, {value_bytes = xx length});
		assert(ok && chunk.values.count == 1 && chunk.values[0].bytes.count == length);
		for chunk.values[0].bytes {
			assert(it == it_index.(u8));
		}
		encoded_ok, encoded := Service.encode_store_wire(.SOURCE, *chunk_schema, chunk.values);
		assert(encoded_ok && encoded == fixture);
		free(encoded.data);
		Service.free_store_wire_decoded(*chunk);
		assert(!Service.decode_store_wire(fixture, .SOURCE, *chunk_schema, {value_bytes = xx (length - 1)}));
	}

	unsigned := Service.Store_Wire_Schema.{type = .UNSIGNED};
	signed := Service.Store_Wire_Schema.{type = .SIGNED};
	boolean := Service.Store_Wire_Schema.{type = .BOOLEAN, nullable = true};
	float32_schema := Service.Store_Wire_Schema.{type = .FLOAT32};
	float64_schema := Service.Store_Wire_Schema.{type = .FLOAT64};
	bytes := Service.Store_Wire_Schema.{type = .BYTES};
	tags := string.["FIRST", "SECOND"];
	enum_schema := Service.Store_Wire_Schema.{type = .ENUM, tags = tags};
	array_schema := Service.Store_Wire_Schema.{type = .ARRAY, element = *boolean};
	fields := Service.Store_Wire_Field.[
		{"unsigned", *unsigned},
		{"signed", *signed},
		{"choices", *array_schema},
		{"enum_tag", *enum_schema},
		{"float32_bits", *float32_schema},
		{"float64_bits", *float64_schema},
		{"bytes", *bytes},
	];
	arms := Service.Store_Wire_Arm.[{"EMPTY", []}, {"DATA", fields}];
	schema := Service.Store_Wire_Schema.{type = .VARIANT, arms = arms};
	rows := tprint(
		"%F enum_tag\nE SECOND\nF float32_bits\nX 0h80000000\nF float64_bits\nX 0h7FF8000000001234\nF bytes\nB 65 2\nH %\nH FF\n",
		"V DATA 7\nF unsigned\nU 18446744073709551615\nF signed\nS -9223372036854775808\nF choices\nA 3\nT 0\nN\nT 1\n",
		CHUNK
	);
	input := source_fixture(rows);
	ok, decoded := Service.decode_store_wire(input, .SOURCE, *schema);
	assert(ok && decoded.values.count == 11);
	defer Service.free_store_wire_decoded(*decoded);

	assert(decoded.values[0].number == 1 && decoded.values[1].number == Service.U64_MAX);
	assert(decoded.values[2].number == 0x8000000000000000 && decoded.values[3].number == 3);
	assert(decoded.values[4].type == .BOOLEAN && !decoded.values[4].number && decoded.values[5].type == .NULL);
	assert(decoded.values[6].number == 1 && decoded.values[7].number == 1);
	assert(decoded.values[8].number == 0x80000000 && decoded.values[9].number == 0x7FF8000000001234);
	assert(decoded.values[10].bytes.count == 65 && decoded.values[10].bytes[64] == 255);
	for 0..63 {
		assert(decoded.values[10].bytes[it] == it.(u8));
	}

	encoded_ok, encoded := Service.encode_store_wire(.SOURCE, *schema, decoded.values);
	assert(encoded_ok && encoded == input);
	free(encoded.data);
	assert(!Service.decode_store_wire(input, .SOURCE, *schema, {line_bytes = 129}));
	assert(!Service.decode_store_wire(input, .SOURCE, *schema, {value_bytes = 64}));
	assert(!Service.decode_store_wire(input, .SOURCE, *schema, {elements = 6}));
	assert(!Service.decode_store_wire(source_fixture("V MISSING 0\n"), .SOURCE, *schema));
	assert(!Service.decode_store_wire(source_fixture("V EMPTY 0\nF inactive\nU 0\n"), .SOURCE, *schema));
	for string.["U +1\n", "U 01\n", "U 18446744073709551616\n", "N\n", "U 0\nU 0\n"] {
		assert(!Service.decode_store_wire(source_fixture(it), .SOURCE, *unsigned));
	}
	for string.["S -0\n", "S -01\n", "S +1\n", "S 9223372036854775808\n", "S -9223372036854775809\n"] {
		assert(!Service.decode_store_wire(source_fixture(it), .SOURCE, *signed));
	}
	for string.["X 0hff800000\n", "X 0h0000000000000000\n", "X 1.0\n", "U 0\n"] {
		assert(!Service.decode_store_wire(source_fixture(it), .SOURCE, *float32_schema));
	}
	for string.["B 0 1\nH 00\n", "B 1 1\nH F\n", "B 1 1\nH FF00\n", "B 65 2\nH FF\nH FF\n", "B 0 0\nH 00\n"] {
		assert(!Service.decode_store_wire(source_fixture(it), .SOURCE, *bytes));
	}
	assert(!Service.decode_store_wire(source_fixture("E THIRD\n"), .SOURCE, *enum_schema));
	assert(!Service.decode_store_wire(source_fixture("T 2\n"), .SOURCE, *boolean));
	assert(!Service.decode_store_wire(source_fixture("A 18446744073709551615\nT 0\n"), .SOURCE, *array_schema));
	assert(!Service.encode_store_wire(.SOURCE, *schema, {data = decoded.values.data, count = 10}));
	decoded.values[4].number = 2;
	assert(!Service.encode_store_wire(.SOURCE, *schema, decoded.values));
}

test_wire_depth :: () {
	schema := Service.Store_Wire_Schema.{type = .ARRAY};
	schema.element = *schema;
	rows := "A 0\n";
	for 1..Service.STORE_WIRE_DEPTH_MAX - 1 {
		rows = tprint("A 1\n%", rows);
	}

	input := source_fixture(rows);
	ok, decoded := Service.decode_store_wire(input, .SOURCE, *schema);
	assert(ok && decoded.values.count == Service.STORE_WIRE_DEPTH_MAX);
	defer Service.free_store_wire_decoded(*decoded);

	assert(!Service.decode_store_wire(source_fixture(tprint("A 1\n%", rows)), .SOURCE, *schema));
	assert(!Service.encode_store_wire(.SOURCE, *schema, decoded.values, {depth = Service.STORE_WIRE_DEPTH_MAX - 1}));
}

unsupported_ast_fixture :: () -> string {
	return seal_fixture("[1]\nJAI_CACHE_TEXT\nKIND AST\nSCHEMA jai-cache-store-ast/1\nBODY\nR 0\nEND\n");
}

test_wire_catalogue :: () {
	kinds := Service.Store_Wire_Kind.[.DESCRIPTOR, .SOURCE, .CONTEXT, .RECOVERY, .DOCUMENT, .MANIFEST, .HEAD];
	names := string.["DESCRIPTOR", "SOURCE", "CONTEXT", "RECOVERY", "DOCUMENT", "MANIFEST", "HEAD"];
	schemas := string.["descriptor", "source", "context", "recovery", "document", "manifest", "head"];
	ast := unsupported_ast_fixture();
	probe := Wire_Allocation_Probe.{delegate = context.allocator, reject_at = 1};
	allocator := Allocator.{proc = wire_probe, data = *probe};
	for kinds {
		kind := it;
		assert(!Service.store_wire_preflight(ast, kind));
		decoded, _ := Service.decode_store_record(ast, kind,, allocator);
		assert(!decoded && !probe.attempts && !probe.live);
		name := names[it_index];
		schema := schemas[it_index];
		prefix := tprint("[1]\nJAI_CACHE_TEXT\nKIND %\nSCHEMA jai-cache-store-%/1\nBODY\nR 0\nEND\n", name, schema);
		input := seal_fixture(prefix);
		assert(Service.store_wire_preflight(input, kind));
		wrong_schema := seal_fixture(tprint("[1]\nJAI_CACHE_TEXT\nKIND %\nSCHEMA jai-cache-store-%/2\nBODY\nR 0\nEND\n", name, schema));
		assert(!Service.store_wire_preflight(wrong_schema, kind));
		manifest := kind == .DESCRIPTOR || kind == .MANIFEST || kind == .HEAD;
		within_manifest_limit := Service.store_wire_preflight(input, kind, {manifest_bytes = 0});
		assert(within_manifest_limit == !manifest);
	}
}
