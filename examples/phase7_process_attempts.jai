// Runs the native store fixture in a separate process and reconciles its launch journal with authored expectations.
// Failed and successful controls establish that the fixture's launch boundary is observed before the disabled and fallback windows are checked.
// Keeps raw logs and executable fingerprints with the verdict so the evidence can be reproduced without implying system-wide tracing.

#import "Basic";
#import "File";
#import "Process";
#import "String";
#import "Text_File_Handler";

#load "phase7_text_output.jai";

main :: () {
	// Binds the invocation and outcome to the executable fingerprint used in the run.
	Summary :: struct {
		executable:			string;
		executableHash:		string;
		command:			[]string;
		status:				s64;
		processResult:		string;
		timedOut:			bool;
		executableChanged:	bool;
		journalXxh64:		string;
		samplesXxh64:		string;
		passed:				bool;
	}

	arguments := get_command_line_arguments();
	windows := arguments.count >= 4 && arguments[3] == "--windows";
	configured := windows && arguments.count == 5 && arguments[4] == "--configured";
	if !(arguments.count == 3 || (arguments.count == 4 && windows) || configured) {
		write_string("Usage: phase7_process_attempts STORE_EXE NEW_OUTPUT_DIR [--windows [--configured]]\n", to_standard_error = true);
		exit(2);
	}


	executable, executable_ok := get_absolute_path(arguments[1]);
	output, output_ok := get_absolute_path(arguments[2]);
	assert(executable_ok && output_ok);
	new_evidence_directory(output);
	hash := evidence_file_hash(executable);
	flag := ifx windows
		then "--phase7-process-observed"
		else "--phase7-process-control";

	parameters := string.[executable, flag, output, "--phase7-w5-configured"];
	command := array_view(parameters, 0, ifx configured then 4 else 3);
	result, stdout, stderr, timed_out := run_command(..command, capture_and_return_output = true, timeout_ms = 30_000);
	defer free(stdout);
	defer free(stderr);

	assert(write_entire_file(tprint("%/stdout.log", output), stdout));
	assert(write_entire_file(tprint("%/stderr.log", output), stderr));
	journal, recorded := read_entire_file(tprint("%/run.txt", output), log_errors = false);
	defer free(journal);

	samples_hash: string;
	samples_recorded := !windows;
	if windows {
		samples, found := read_entire_file(tprint("%/samples.txt", output), log_errors = false);
		defer free(samples);

		samples_recorded = found && !!samples.count;
		if samples_recorded {
			samples_hash = evidence_xxh64(samples);
		}
	}

	changed := evidence_file_hash(executable) != hash;
	lines := evidence_lines(stdout);
	passed := recorded && !!journal.count && samples_recorded && result.type == .EXITED && result.exit_code == 0 && !timed_out && !changed;
	if windows {
		window_result := false;
		for line: lines {
			window_result ||= begins_with(line, "Phase 7 process windows PASS: ");
		}

		passed &&= window_result && has_line(lines, "Service store wire PASS.");
	} else {
		passed &&= has_line(lines, "Phase 7 process observer control PASS");
	}

	write_evidence(
		output,
		"summary",
		Summary.{
			executable,
			hash,
			array_view(command, 1, command.count - 1),
			result.exit_code,
			sprint("%", result.type),
			timed_out,
			changed,
			ifx recorded
				then evidence_xxh64(journal)
				else "",
			samples_hash,
			passed
		}
	);

	if !passed {
		write_string(tprint("Process observer control failed; see %\n", output), to_standard_error = true);
		exit(1);
	}

	print("Process observer: % passed.\n", ifx windows then "fixture windows" else "failed launch and fixture-child positive controls");
}
