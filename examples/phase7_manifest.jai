// Runs the Phase 7 workload and acceptance checks and preserves their inputs, outputs and verdicts.
// The manifest ties each claim to its child run so a headline verdict cannot hide skipped or unresolved work.

#import "Basic";
#import "File";
#import "File_Utilities";
#import "Process";
#import "Sort";
#import "String";
#import "Text_File_Handler";

#load "phase7_text_output.jai";
#load "phase7_inventory.jai";
#load "phase7_w4.jai";
#load "phase7_performance.jai";
#load "phase7_latency.jai";

// Captures a child invocation, executable fingerprint and terminal process evidence for the ledger.
W5_Run :: struct {
	name:				string;
	executable:			string;
	executableHash:		string;
	command:			[]string;
	status:				s64;
	processResult:		string;
	timedOut:			bool;
	executableChanged:	bool;
	attained:			[]string;
	ok:					bool;
}

// Identifies an acceptance claim and its recorded scope and verdict.
Verdict_Row :: struct {
	id:			string;
	scope:		string;
	verdict:	string;
}

main :: () {
	arguments := get_command_line_arguments();
	if arguments.count == 1 || (arguments.count == 3 && (arguments[1] == "--check-w2" || arguments[1] == "--check-w3")) {
		inventory := source_inventory();
		text := inventory_text(inventory);
		write_string(text);
		if arguments.count == 3 {
			exit(xx (ifx check_corpus(inventory, arguments[1], arguments[2]) then 0 else 1));
		}


		return;
	}


	if arguments.count == 7 && arguments[1] == "--run-w5" {
		write_string(inventory_text(source_inventory()));
		exit(xx (ifx run_w5(array_view(arguments, 2, 4), arguments[6]) then 0 else 1));
	}


	if arguments.count == 4 && arguments[1] == "--run-w4" {
		exit(xx (ifx run_w4(arguments[2], arguments[3]) then 0 else 1));
	}


	if arguments.count == 5 && (arguments[1] == "--run-p4" || arguments[1] == "--run-p5")
		&& has_line(string.["pilot", "1", "2"], arguments[4]) {
		write_string(inventory_text(source_inventory()));
		exit(xx (ifx run_memory_trials(arguments[1], arguments[2], arguments[3], arguments[4]) then 0 else 1));
	}


	if arguments.count == 5 && (arguments[1] == "--run-p1" || arguments[1] == "--run-p2")
		&& has_line(string.["pilot", "1", "2"], arguments[4]) {
		exit(xx (ifx run_latency_trials(arguments[1], arguments[2], arguments[3], arguments[4]) then 0 else 1));
	}


	if arguments.count == 5 && arguments[1] == "--run-w6" && has_line(string.["1", "2"], arguments[4]) {
		write_string(inventory_text(source_inventory()));
		exit(xx (ifx run_w6(arguments[2], arguments[3], xx (arguments[4][0] - #char "0")) then 0 else 1));
	}


	write_string(
		"Usage: phase7_manifest [--check-w2|--check-w3 SNAPSHOT_EXE | --run-w4 TRACE_EXE NEW_OUTPUT_DIR | --run-w5 TRACE_EXE WORKER_EXE STORE_EXE ACCEPTANCE_EXE NEW_OUTPUT_DIR | --run-w6 STORE_EXE NEW_OUTPUT_DIR 1|2 | --run-p1|--run-p2|--run-p4|--run-p5 EXE NEW_OUTPUT_DIR pilot|1|2]\n",
		to_standard_error = true
	);
	exit(2);
}

run_w5 :: (executables: []string, output: string) -> bool {
	// Reconciles child results with the acceptance ledger and records any unresolved claims.
	Summary :: struct {
		complete:	bool;
		runs:		[]W5_Run;
		acceptance:	W5_Run;
		ledgerOk:	bool;
		unresolved:	[]Verdict_Row;
	}

	new_evidence_directory(output);
	names := string.["trace", "worker", "store"];
	completed := string.["Service traces PASS.", "Service worker PASS.", "Service store wire PASS."];
	configured := string.["W5 trace quotas: configured; real worker: true", "W5 worker quotas: configured concurrent acquisitions", "W5 store quotas: configured session disk bytes"];
	required := string.["V6 independently acknowledged members PASS", "X5 distinct publications at acquisition and retained-source ceilings PASS", ""];
	configured_command := string.["--phase7-w5-configured"];
	acceptance_command := string.["--verdicts"];
	runs: [6]W5_Run;
	runtime_ok := true;
	for suite: names {
		suite_index := it_index;
		for mode: string.["default", "configured"] {
			is_configured := mode == "configured";
			command: []string;
			if is_configured {
				command = configured_command;
			}
			name := sprint("%-%", suite, mode);
			run, stdout := w5_child(output, name, executables[suite_index], command);
			lines := evidence_lines(stdout);
			defer free(stdout);

			attained: [..]string;
			for line: lines {
				if line.count >= 3 && contains("TSXV", string.{1, line.data}) && line[1] >= #char "1" && line[1] <= #char "8"
					&& (line[2] == #char " " || line[2] == #char "/") && contains(line, "PASS") {
					array_add(*attained, line);
				}
			}
			run.attained = attained;
			run.ok &&= has_line(lines, completed[suite_index]) && (!is_configured || has_line(lines, configured[suite_index]));
			run.ok &&= !required[suite_index] || has_line(attained, required[suite_index]);
			#if OS == .WINDOWS {
				if suite == "trace" {
					run.ok &&= has_line(attained, "T8 unsupported queries leave host source unopened; source-open control PASS")
						&& has_line(attained, "V8 provider denial and retry match authored source-open attempts PASS");
				} else if suite == "store" {
					run.ok &&= has_line(attained, "S7/S8 disabled and rejected-store sessions attempt no harness host file operation PASS")
						&& has_line(attained, "S8 native junction refuses redirection into an outside private root PASS")
						&& has_line(attained, "S8 fallback: contained startup opens and no store opens or reads after recovery lookup PASS");
				}
			}
			runs[suite_index * 2 + it_index] = run;
			runtime_ok &&= run.ok;
			write_string(tprint("%: %\n", name, ifx run.ok then "\e[92mPASS\e[0m" else "\e[91mFAIL\e[0m"), to_standard_error = true);
		}
	}

	acceptance, stdout := w5_child(output, "acceptance", executables[3], acceptance_command);
	defer free(stdout);

	ledger_ok, unresolved := w5_verdicts(evidence_lines(stdout));
	ledger_ok &&= acceptance.ok;
	complete := ledger_ok && runtime_ok && !unresolved.count;
	write_evidence(output, "summary", Summary.{complete, runs, acceptance, ledger_ok, unresolved});
	write_string(tprint("Ledger valid: %.  Unresolved: %.\n", ledger_ok, unresolved.count), to_standard_error = true);
	return complete;
}

w5_child :: (output: string, name: string, executable: string, arguments: []string, timeout_ms := 240_000, directory := #filepath) -> W5_Run, string {
	full, resolved := get_absolute_path(executable);
	assert(resolved);
	hash := evidence_file_hash(full);
	command: [..]string;
	defer array_free(command);

	array_add(*command, full);
	for arguments {
		array_add(*command, it);
	}

	result, stdout, stderr, timed_out := run_command(..command, working_directory = directory, capture_and_return_output = true, timeout_ms = xx timeout_ms);
	defer free(stderr);

	assert(write_entire_file(tprint("%/%.stdout.log", output, name), stdout));
	assert(write_entire_file(tprint("%/%.stderr.log", output, name), stderr));
	changed := evidence_file_hash(full) != hash;
	ok := result.type == .EXITED && result.exit_code == 0 && !timed_out && !changed;
	return .{name, full, hash, arguments, result.exit_code, sprint("%", result.type), timed_out, changed, .{}, ok}, stdout;
}

w5_verdicts :: (lines: []string) -> bool, []Verdict_Row {
	valid := lines.count > 0 && lines[0] == "cache-acceptance-verdicts/1";
	rows: [..]Verdict_Row;
	for line: lines {
		if !it_index || !line {
			continue;
		}


		first, id, fields := split_from_left(line, #char "\t");
		second, scope, verdict := split_from_left(fields, #char "\t");
		if (!first || !second || !valid_verdict_id(id) || row_for(rows, id).id
			|| !(initial_scope(scope) || scope == "DEFERRED_FEATURE" || scope == "EXCLUDED_CLAIM")
			|| !has_line(string.["NOT_RUN", "BLOCKED", "PASS", "FAIL", "DEFERRED", "EXCLUDED"], verdict)
		) {
			valid = false;
			continue;
		}


		array_add(*rows, .{id, scope, verdict});
	}

	unresolved: [..]Verdict_Row;
	for family: string.["A", "T", "S", "X", "V"] {
		for ordinal: 1..(ifx family == "A" then 14 else 8) {
			id := sprint("%%", family, ordinal);
			row := row_for(rows, id);
			if !row.id {
				valid = false;
				array_add(*unresolved, .{id, "", "MISSING"});
			} else if row.verdict != "PASS" || !initial_scope(row.scope) {
				array_add(*unresolved, row);
			}
		}
	}

	for row: rows {
		child, parent := split_from_left(row.id, #char ".");
		if child && initial_scope(row.scope) && row.verdict != "PASS" && parent.count >= 2 && contains("ATSXV", string.{1, parent.data}) {
			suffix := string.{parent.count - 1, parent.data + 1};
			ordinal, numeric, tail := string_to_int(suffix);
			if (numeric && !tail
				&& ordinal >= 1 && ordinal <= (ifx parent[0] == #char "A" then 14 else 8)
				&& suffix == tprint("%", ordinal)
			) {
				array_add(*unresolved, row);
			}
		}
	}

	return valid, unresolved;
}

valid_verdict_id :: (id: string) -> bool {
	if !id || id[0] < #char "A" || id[0] > #char "Z" {
		return false;
	}


	for byte: id {
		if (!(
			byte >= #char "A" && byte <= #char "Z" || byte >= #char "a" && byte <= #char "z"
			|| byte >= #char "0" && byte <= #char "9" || byte == #char "_" || byte == #char "." || byte == #char "-"
			)
		) {
			return false;
		}
	}


	return true;
}

row_for :: (rows: []Verdict_Row, id: string) -> Verdict_Row {
	for rows {
		if it.id == id {
			return it;
		}
	}

	return {};
}

initial_scope :: (scope: string) -> bool {
	return scope == "INITIAL_FEATURE" || scope == "INITIAL_REJECTION";
}
