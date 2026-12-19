// Records calls through the Windows fixture executable's process-creation import, not system-wide launches.
// The narrow intercept tests whether fixture windows attempted a launch without claiming OS-wide coverage.

#if OS == .WINDOWS {
	observer_dbghelp :: #system_library "dbghelp";
	observer_kernel32 :: #system_library "kernel32";

	ImageDirectoryEntryToData :: (image: *void, mapped: u8, directory: u16, bytes: *u32) -> *void #foreign observer_dbghelp;
	SetLastError :: (error: u32) #foreign observer_kernel32;

	// Maps the PE import table fields used to locate the executable's process-entry thunk.
	Import_Descriptor :: struct {
		originalFirstThunk:	u32;
		timestamp:			u32;
		forwarderChain:		u32;
		name:				u32;
		firstThunk:			u32;
	}

	// Captures a native call in fixed buffers before converting it into reportable evidence.
	Process_Entry :: struct {
		application:		[4096]u8;
		command:			[8192]u8;
		applicationCount:	s64 = -1;
		commandCount:		s64 = -1;
		threadId:			u32;
		error:				u32;
		returned:			bool;
		succeeded:			bool;
	}
	// Reports a single process API invocation, including whether it returned and succeeded.
	Attempt :: struct {
		id:				s64;
		api:			string;
		application:	*string;
		command:		*string;
		threadId:		u32;
		returned:		bool;
		succeeded:		bool;
		win32Error:		u32;
	}
	// Supplies fixture arguments and thread identity for matching a recorded attempt.
	Expected_Launch :: struct {
		application:	string;
		command:		string;
		threadId:		u32;
	}
	// Bounds the attempt ledger for one named interval and records its expected fixture count.
	Process_Window :: struct {
		name:						string;
		firstAttempt:				s64;
		pastLastAttempt:			s64 = -1;
		expectedFixtureLaunches:	s64;
	}

	process_gate: CRITICAL_SECTION;
	process_entries: [64]Process_Entry;
	process_count: s64;
	process_import: **void;
	process_native: type_of(CreateProcessA);
	process_original: *void;
	process_import_module: string;
	fixture_launches: [..]Expected_Launch;
	process_windows: [..]Process_Window;

	install_process_observer :: () {
		assert(!process_import && size_of(*void) == 8);
		module := GetModuleHandleA(null).(*u8);
		assert(module != null);
		bytes: u32;
		descriptors := ImageDirectoryEntryToData(module, 1, 1, *bytes).(*Import_Descriptor);
		assert(descriptors != null && bytes >= size_of(Import_Descriptor));
		for index: 0..bytes / size_of(Import_Descriptor) - 1 {
			descriptor := descriptors[index];
			if !descriptor.name {
				break;
			}


			library := to_string(module + descriptor.name);
			if !descriptor.originalFirstThunk || !descriptor.firstThunk {
				continue;
			}


			names := (module + descriptor.originalFirstThunk).(*u64);
			slots := (module + descriptor.firstThunk).(**void);
			while names.* {
				if (names.* & 0x8000000000000000) == 0 {
					name := to_string(module + names.* + 2);
					if name == "CreateProcessA" {
						assert(!process_import);
						process_import = slots;
						process_import_module = library;
					} else {
						assert(!begins_with(name, "CreateProcess") && !begins_with(name, "ShellExecute") && name != "WinExec" && name != "NtCreateUserProcess",
							"Unexpected launch import: %!%", library, name);
					}
				}
				names += 1;
				slots += 1;
			}
		}

		assert(process_import != null && process_import.* != null, "Missing fixture CreateProcessA import");
		InitializeCriticalSection(*process_gate);
		process_count = 0;
		process_original = process_import.*;
		process_native = xx process_original;
		replace_process_import(xx observe_create_process);
	}

	allocate_process_entry :: (application: *u8, command: *u8) -> *Process_Entry #c_call {
		EnterCriticalSection(*process_gate);
		entry: *Process_Entry;
		if process_count < process_entries.count {
			entry = process_entries.data + process_count;
			entry.returned = false;
			entry.threadId = GetCurrentThreadId();
			entry.applicationCount = copy_process_argument(entry.application.data, entry.application.count, application);
			entry.commandCount = copy_process_argument(entry.command.data, entry.command.count, command);
		}
		process_count += 1;
		LeaveCriticalSection(*process_gate);
		return entry;
	}

	copy_process_argument :: (destination: *u8, capacity: s64, source: *u8) -> s64 #c_call {
		if !source {
			return -1;
		}


		count := 0;
		while count < capacity && source[count] {
			destination[count] = source[count];
			count += 1;
		}

		return ifx count < capacity
			then count
			else -2;
	}

	observe_create_process :: (
		application: *u8,
		command: *u8,
		security: *SECURITY_ATTRIBUTES,
		thread: *SECURITY_ATTRIBUTES,
		inherit: BOOL,
		flags: Creation_Flags,
		environment: *void,
		cwd: *u8,
		startup: *STARTUPINFOA,
		child: *PROCESS_INFORMATION
	) -> BOOL #c_call {
		previous_error := GetLastError();
		entry := allocate_process_entry(application, command);
		SetLastError(previous_error);
		result := process_native(application, command, security, thread, inherit, flags, environment, cwd, startup, child);
		error := GetLastError();
		if entry {
			EnterCriticalSection(*process_gate);
			entry.error = error;
			entry.succeeded = !!result;
			entry.returned = true;
			LeaveCriticalSection(*process_gate);
		}
		SetLastError(error);
		return result;
	}

	replace_process_import :: (replacement: *void) {
		previous: u32;
		assert(!!VirtualProtect(process_import, size_of(*void), PAGE_READWRITE, *previous));
		process_import.* = replacement;
		assert(!!VirtualProtect(process_import, size_of(*void), previous, *previous));
	}

	uninstall_process_observer :: () {
		replace_process_import(process_original);
		process_import = null;
		DeleteCriticalSection(*process_gate);
	}

	check_process_controls :: (filename: string, missing: string, child_command: string, output: string) {
		// Records the control target and raw attempts before the workload windows are checked.
		Run :: struct {
			executable: string;
			target: string;
			attempts: []Attempt;
		}

		assert(process_count == 2);
		attempts := read_process_attempts();
		assert(attempts[0].application && attempts[0].application.* == missing && !attempts[0].command && !attempts[0].succeeded && attempts[0].win32Error == ERROR_FILE_NOT_FOUND);
		assert(attempts[1].application && attempts[1].application.* == filename && attempts[1].command && attempts[1].command.* == child_command && attempts[1].succeeded);
		write_evidence(output, "run", Run.{filename, tprint("%!CreateProcessA", process_import_module), attempts});
	}

	read_process_attempts :: () -> []Attempt {
		EnterCriticalSection(*process_gate);
		defer LeaveCriticalSection(*process_gate);

		assert(process_count <= process_entries.count, "Process attempt ledger overflow");
		attempts := NewArray(process_count, Attempt);
		applications := NewArray(process_count, string);
		commands := NewArray(process_count, string);
		for index: 0..process_count - 1 {
			entry := *process_entries[index];
			assert(entry.applicationCount >= -1 && entry.commandCount >= -1 && entry.returned);
			application: *string;
			command: *string;
			if entry.applicationCount >= 0 {
				applications[index] = .{entry.applicationCount, entry.application.data};
				application = *applications[index];
			}
			if entry.commandCount >= 0 {
				commands[index] = .{entry.commandCount, entry.command.data};
				command = *commands[index];
			}
			attempts[index] = .{index + 1, "CreateProcessA", application, command, entry.threadId, entry.returned, entry.succeeded, entry.error};
		}

		return attempts;
	}

	expect_fixture_launch :: (application: string, command: string) {
		EnterCriticalSection(*process_gate);
		defer LeaveCriticalSection(*process_gate);

		assert(process_count == fixture_launches.count, "Unexpected launch before fixture child");
		array_add(*fixture_launches, .{copy_string(application), copy_string(command), GetCurrentThreadId()});
	}

	mark_process_window :: (name: string, begin: bool, expected_fixture_launches := 0) {
		EnterCriticalSection(*process_gate);
		defer LeaveCriticalSection(*process_gate);

		if begin {
			assert(!process_windows.count || process_windows[process_windows.count - 1].pastLastAttempt >= 0);
			array_add(*process_windows, .{name = copy_string(name), firstAttempt = process_count, expectedFixtureLaunches = expected_fixture_launches});
		} else {
			assert(process_windows.count > 0);
			window := *process_windows[process_windows.count - 1];
			assert(window.name == name && window.pastLastAttempt < 0 && window.expectedFixtureLaunches == expected_fixture_launches);
			window.pastLastAttempt = process_count;
			assert(window.pastLastAttempt - window.firstAttempt == expected_fixture_launches, "Unexpected process launch count in %", name);
		}
	}

	finish_process_observation :: (output: string) {
		// Summarises which disabled and fallback windows the observer actually exercised.
		Run :: struct {
			target:				string;
			disabledWindows:	s64;
			fallbackWindows:	s64;
			fixtureLaunches:	s64;
		}

		// Pairs the authored control launch with the observed native attempt.
		Reconciled_Attempt :: struct {
			expected: Expected_Launch;
			observed: Attempt;
		}

		attempts := read_process_attempts();
		assert(attempts.count == fixture_launches.count && attempts.count > 0);
		for expected: fixture_launches {
			attempt := attempts[it_index];
			assert(attempt.succeeded && attempt.threadId == expected.threadId && attempt.application && attempt.application.* == expected.application
				&& attempt.command && attempt.command.* == expected.command);
		}
		policy, selector, fallback := 0, 0, 0;
		for window: process_windows {
			assert(window.pastLastAttempt - window.firstAttempt == window.expectedFixtureLaunches);
			if window.name == "S7-policy" {
				policy += 1;
			} else if window.name == "S7-selector" {
				selector += 1;
			} else {
				assert(begins_with(window.name, "S8-"));
				fallback += 1;
			}
		}
		assert(policy == 1 && selector == 1 && fallback > 0);
		file, opened := file_open(tprint("%/samples.txt", output), for_writing = true, keep_existing_content = false);
		assert(opened);
		defer file_close(*file);

		journal: String_Builder;
		open_evidence(*journal, "samples");
		assert(file_write(*file, *journal));
		for window: process_windows {
			append_evidence(*journal, window);
			assert(file_write(*file, *journal));
		}
		for attempt: attempts {
			append_evidence(*journal, Reconciled_Attempt.{fixture_launches[it_index], attempt});
			assert(file_write(*file, *journal));
		}
		write_evidence(output, "run", Run.{tprint("%!CreateProcessA", process_import_module), policy + selector, fallback, attempts.count});
		print("Phase 7 process windows PASS: % disabled, % fallback, % expected fixture launches.\n", policy + selector, fallback, attempts.count);
	}
}
