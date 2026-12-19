// Implements Unix child supervision for the differential runner while keeping native process and signal APIs out of the shared scheduler.
// Scoped imports keep `Math` and `POSIX` names from colliding with shared runner helpers.
Math :: #import "Math";
POSIX :: #import "POSIX";

#if OS == .LINUX {
	runner_libc :: #library,system "libc";
	runner_prctl :: (option: s32, arg2: u64, arg3: u64, arg4: u64, arg5: u64) -> s32 #foreign runner_libc "prctl";

	RUNNER_PR_SET_CHILD_SUBREAPER :: 36;
	runner_page_bytes: u64;
}

runner_interrupt: s32;
runner_old_interrupt: POSIX.sigaction_t;
runner_old_terminate: POSIX.sigaction_t;
runner_has_signals: bool;

runner_signal :: (received: s32) #c_call {
	runner_interrupt = received;
}

runner_setup :: () -> bool {
	#if OS == .LINUX {
		page_size := POSIX.sysconf(._SC_PAGESIZE);
		if page_size <= 0 || runner_prctl(RUNNER_PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) != 0 {
			return false;
		}


		runner_page_bytes = xx page_size;
	}


	action: POSIX.sigaction_t;
	action.sa_handler = runner_signal;
	POSIX.sigemptyset(*action.sa_mask);
	if POSIX.sigaction(POSIX.SIGINT, *action, *runner_old_interrupt) != 0 {
		return false;
	}


	if POSIX.sigaction(POSIX.SIGTERM, *action, *runner_old_terminate) != 0 {
		POSIX.sigaction(POSIX.SIGINT, *runner_old_interrupt, null);
		return false;
	}


	runner_has_signals = true;
	return true;
}

runner_teardown :: () {
	if runner_has_signals {
		POSIX.sigaction(POSIX.SIGINT, *runner_old_interrupt, null);
		POSIX.sigaction(POSIX.SIGTERM, *runner_old_terminate, null);
		runner_has_signals = false;
	}
}

runner_cancelled :: () -> bool { return !!runner_interrupt; }
runner_pid :: () -> s32 { return POSIX.getpid(); }
runner_worker_pid :: (worker: *Runner_Worker) -> s32 { return worker.pid; }

runner_launch_failed :: (message: string, code: s32) #no_context {
	POSIX.write(2, message.data, xx message.count);
	POSIX._exit(code);
}

start_worker :: (worker: *Runner_Worker, arguments: []string, memory_bytes: u64, working_directory: string, log_path: string) -> bool {
	tmp_path := tprint("%/tmp", working_directory);
	if !make_directory_if_it_does_not_exist(tmp_path, recursive = true) {
		return false;
	}


	argv: [..]*u8;
	defer array_free(argv);

	for arguments {
		array_add(*argv, temp_c_string(it));
	}

	array_add(*argv, null);
	working_c := temp_c_string(working_directory);
	tmp_c := temp_c_string(tmp_path);
	log_c := temp_c_string(log_path);
	output := POSIX.open(log_c, POSIX.O_WRONLY | POSIX.O_CREAT | POSIX.O_TRUNC | POSIX.O_CLOEXEC, POSIX.S_IRUSR | POSIX.S_IWUSR);
	if output < 0 {
		return false;
	}


	defer POSIX.close(output);
	reader := POSIX.open(log_c, POSIX.O_RDONLY | POSIX.O_CLOEXEC);
	if reader < 0 {
		return false;
	}


	worker.reader = reader;
	worker.line = New(Runner_Line);
	worker.line.label = copy_string("inventory/compile");
	worker.started = runner_now();
	worker.memory_budget = memory_bytes;
	pid := POSIX.fork();
	if pid < 0 {
		close_worker(worker);
		return false;
	}


	if !pid {
		if POSIX.dup2(output, 1) < 0 || POSIX.dup2(output, 2) < 0 {
			POSIX._exit(126);
		}

		input := POSIX.open("/dev/null", POSIX.O_RDONLY | POSIX.O_CLOEXEC);
		if (
			input < 0
			|| POSIX.dup2(input, 0) < 0
			|| POSIX.setpgid(0, 0) != 0
			|| POSIX.chdir(working_c) != 0
			|| POSIX.setenv("TMPDIR", tmp_c, 1) != 0
			|| POSIX.setenv("TEMP", tmp_c, 1) != 0
			|| POSIX.setenv("TMP", tmp_c, 1) != 0
		) {
			runner_launch_failed("Unable to set up the worker environment.\n", 126);
		}

		POSIX.execv(argv[0], argv.data);
		runner_launch_failed("Unable to execute the worker.\n", 127);
	}

	POSIX.setpgid(pid, pid);
	worker.pid = pid;
	return true;
}

runner_read_log :: (worker: *Runner_Worker, buffer: []u8) -> bool, s64 {
	while true {
		count := POSIX.read(worker.reader, buffer.data, xx buffer.count);
		if count >= 0 || POSIX.errno() != POSIX.EINTR {
			return count >= 0, count;
		}
	}


	return false, 0;
}

runner_stop_worker :: (worker: *Runner_Worker) {
	if worker.pid && !worker.group_stopped {
		if POSIX.kill(-worker.pid, POSIX.SIGKILL) != 0 {
			POSIX.kill(worker.pid, POSIX.SIGKILL);
		}

		worker.group_stopped = true;
	}
}

runner_wait_leader :: (worker: *Runner_Worker) -> bool, s32 {
	status: s32;
	while true {
		result := POSIX.wait4(worker.pid, *status, 0, *worker.usage);
		if result == worker.pid {
			worker.reaped = true;
			return true, status;
		}


		if result < 0 && POSIX.errno() != POSIX.EINTR {
			return false, 0;
		}
	}


	return false, 0;
}

runner_poll :: (worker: *Runner_Worker) -> Runner_Poll, u32 {
	info: POSIX.siginfo_t;
	if POSIX.waitid(.PID, xx worker.pid, *info, POSIX.WEXITED | POSIX.WNOHANG | POSIX.WNOWAIT) != 0 {
		if POSIX.errno() == POSIX.EINTR {
			return .RUNNING, 0;
		}


		return .ERROR, 1;
	}


	if !info.si_signo {
		#if OS == .LINUX {
			valid, resident := runner_group_resident_bytes(worker.pid);
			if !valid {
				runner_failure("\e[91mFAIL\e[0m unable to sample the RSS for process group %\n", worker.pid);
				return .ERROR, 1;
			}


			if resident > worker.memory_budget {
				runner_failure("\e[91mFAIL\e[0m process group % exceeded its sampled RSS budget (% > % bytes)\n", worker.pid, resident, worker.memory_budget);
				return .ERROR, 1;
			}
		}


		return .RUNNING, 0;
	}


	runner_stop_worker(worker);
	valid, status := runner_wait_leader(worker);
	if !valid {
		return .ERROR, 1;
	}


	code := ifx POSIX.WIFEXITED(status)
		then POSIX.WEXITSTATUS(status)
		else 128 + POSIX.WTERMSIG(status);
	return .EXITED, xx code;
}

#if OS == .LINUX runner_group_resident_bytes :: (group: s32) -> bool, u64 {
	proc := POSIX.opendir("/proc");
	if !proc {
		return false, 0;
	}


	defer POSIX.closedir(proc);

	pages: u64;
	while entry := POSIX.readdir(proc) {
		pid, parsed, rest := string_to_int(to_string(entry.d_name), T = s32);
		if !parsed || rest || pid <= 0 || POSIX.getpgid(pid) != group {
			continue;
		}


		file, opened := file_open(tprint("/proc/%/statm", pid), log_errors = false);
		if !opened {
			continue;
		}


		buffer: [256]u8;
		valid, count := file_read(file, buffer.data, buffer.count);
		file_close(*file);
		if valid {
			text := string.{data = buffer.data, count = count};
			virtual_pages, has_virtual, fields := string_to_int(text, T = u64);
			resident_pages, has_resident := string_to_int(trim(fields), T = u64);
			if has_virtual && has_resident {
				pages += resident_pages;
			}
		}
	}

	return true, pages * runner_page_bytes;
}

runner_reap :: (worker: *Runner_Worker) {
	if !worker.pid {
		return;
	}


	if !worker.reaped {
		runner_wait_leader(worker);
	}

	#if OS == .LINUX {
		status: s32;
		while true {
			if POSIX.waitpid(-worker.pid, *status, 0) < 0 && POSIX.errno() != POSIX.EINTR {
				break;
			}
		}
	}
}

runner_close_native :: (worker: *Runner_Worker) {
	if worker.reader >= 0 {
		POSIX.close(worker.reader);
	}
}

runner_wait_activity :: (workers: []Runner_Worker) -> bool {
	sleep_milliseconds(25);
	return true;
}

runner_memory_status :: () -> bool, Runner_Memory {
	unbounded_for_admission :: Math.U64_MAX;
	status: Runner_Memory = {physical = unbounded_for_admission, commit = unbounded_for_admission};
	#if OS == .LINUX {
		file, opened := file_open("/proc/meminfo");
		if !opened {
			return false, status;
		}


		defer file_close(*file);

		buffer: [8192]u8;
		valid, count := file_read(file, buffer.data, buffer.count);
		if !valid {
			return false, status;
		}


		contents := string.{data = buffer.data, count = count};
		lines := split(contents, "\n");
		defer free(lines.data);

		prefix :: "MemAvailable:";
		for lines {
			if begins_with(it, prefix) {
				value, parsed := string_to_int(trim(slice(it, prefix.count, it.count - prefix.count)), T = u64);
				if parsed {
					status.physical = value * 1024;
				}

				return parsed, status;
			}
		}


		return false, status;
	} else {
		return true, status;
	}
}

runner_peak_commit :: (worker: *Runner_Worker) -> bool, u64 { return true, 0; }

record_runner_worker :: (worker: *Runner_Worker, statistics: *Runner_Statistics) -> bool {
	cpu: u64 = xx (
		(worker.usage.ru_utime.tv_sec + worker.usage.ru_stime.tv_sec) * 10_000_000
		+ (worker.usage.ru_utime.tv_usec + worker.usage.ru_stime.tv_usec) * 10
	);
	faults: u64 = xx (worker.usage.ru_minflt + worker.usage.ru_majflt);
	statistics.cpu_time += cpu;
	statistics.page_faults += faults;
	runner_message(
		"  phase=% elapsed_ms=% cpu_100ns=% page_faults=%\n",
		ifx worker.runtime_phase then "runtime" else "compile",
		runner_now() - worker.started,
		cpu,
		faults
	);
	return true;
}

run_runner_self_tests :: (root: string) -> s32 {
	runner_decoder_self_tests();
	runner_renderer_self_tests();
	runner_bounded_output_self_tests();
	runner_summary_self_tests();

	worker: Runner_Worker;
	defer close_worker(*worker);

	for command: string.[
		"test \"$PWD/tmp\" = \"$TMPDIR\" && test \"$TMPDIR\" = \"$TMP\" && test \"$TMP\" = \"$TEMP\" || exit 8; printf stdout; printf stderr >&2",
		"exit 7",
		"printf 'unterminated diagnostic'; sleep 60 & echo $! > descendant.pid; wait",
	] {
		arguments: []string = ["/bin/sh", "-c", command];
		log := tprint("%/self-%.log", root, it_index);
		if !start_worker(*worker, arguments, 1024 * MIB, root, log) {
			return 1;
		}


		timeout_ms: u64 = xx (ifx it_index == 2 then 500 else 5000);
		code := runner_wait(*worker, timeout_ms);
		close_worker(*worker);
		expected := ifx it_index == 2
			then 124
			else ifx it_index == 1
				then 7
				else 0;
		assert(code == expected);
		if it_index != 1 {
			output, valid := read_entire_file(log);
			defer free(output.data);

			assert(valid && output == (ifx !it_index then "stdoutstderr" else "unterminated diagnostic"));
		}

		#if OS == .LINUX if it_index == 2 {
			text, valid := read_entire_file(tprint("%/descendant.pid", root));
			defer free(text.data);

			parsed, pid := runner_integer(trim(text));
			assert(valid && parsed && pid > 0);
			assert(POSIX.kill(xx pid, 0) != 0 && POSIX.errno() == POSIX.ESRCH);
		}
	}

	#if OS == .LINUX {
		arguments: []string = ["/bin/sh", "-c", "exec sleep 60"];
		assert(start_worker(*worker, arguments, 1, root, tprint("%/memory.log", root)));
		assert(runner_wait(*worker, 5000) == 1);
		close_worker(*worker);
	}

	cancel_arguments: []string = ["/bin/sh", "-c", "kill -TERM \"$PPID\"; exec sleep 60"];
	assert(start_worker(*worker, cancel_arguments, 1024 * MIB, root, tprint("%/cancel.log", root)));
	assert(runner_wait(*worker, 5000) == 130);
	close_worker(*worker);

	runner_message("PASS decoder, renderer, native launch, logging, nonzero exit, timeout, process-group cleanup and cancellation\n");
	return 0;
}
