// Runs Phase 7 W4 workload trials and records their inputs, observations and comparison outcomes.

// Identifies the corpus, retained-world profile and execution mode for one pass/fail result.
W4_Outcome :: struct {
	group:		string;
	ownership:	string;
	mode:		string;
	passed:		bool;
}

// Records resource ceilings alongside W4 results so quota effects are reproducible.
Evidence_Limits :: struct {
	ownedBytes:			s64;
	retainedSourceBytes	:= 32 * (1 << 20);
	otherCeilings		:= 1 << 20;
}

run_w4 :: (executable: string, output: string) -> bool {
	// Links one verdict to its expected and observed evidence and the child process receipt.
	Trial :: struct {
		using outcome:	W4_Outcome;
		input:			[]string;
		observed:		[]string;
		child:			W5_Run;
	}

	// Binds the W4 outcome matrix to the corpus, executable and limits used to obtain it.
	Summary :: struct {
		manifestXxh64:		string;
		executableXxh64:	string;
		limits:				Evidence_Limits;
		outcomes:			[]W4_Outcome;
	}

	root, resolved := get_absolute_path(output);
	assert(resolved);
	root = replace(root, "\\", "/");
	new_evidence_directory(root);
	inventory := source_inventory();
	manifest := inventory_text(inventory);
	write_string(manifest);
	assert(write_entire_file(tprint("%/manifest.txt", root), manifest));
	executable_hash := evidence_file_hash(executable);
	journal: String_Builder;
	open_evidence(*journal, "samples");
	stages := string.["setup", "body", "interface", "layout", "malformed", "repair", "trivia-batch", "save-race-and-unchanged", "reset"];
	outcomes: [..]W4_Outcome;
	passed := true;
	for group: source_groups(inventory) {
		for ownership: string.["current", "two-older"] {
			for mode: string.["reuse", "fresh"] {
				target := sprint("%/%/%/%", root, group.name, ownership, mode);
				stage_group(group, target);
				command: [..]string;
				defer array_free(command);

				for argument: string.["--phase7-w4-trial", mode, ownership, target, group.active] {
					array_add(*command, argument);
				}
				for file: group.files {
					array_add(*command, file.name);
				}
				name := sprint("%-%-%", group.name, ownership, mode);
				child, stdout := w5_child(root, name, executable, command, timeout_ms = 120_000, directory = "");
				defer free(stdout);

				observed: [..]string;
				for line: evidence_lines(stdout) {
					if begins_with(line, "W4 stage=") {
						value := slice(line, 9, line.count - 9);
						separated, stage := split_from_left(value, #char " ");
						array_add(*observed, ifx separated then stage else value);
					}
				}
				ok := child.ok && child.executableHash == executable_hash && observed.count == stages.count && verify_group(group, target);
				for stage: observed {
					ok &&= it_index < stages.count && stage == stages[it_index];
				}
				outcome := W4_Outcome.{group.name, ownership, mode, ok};
				array_add(*outcomes, outcome);
				append_evidence(*journal, Trial.{outcome, command, observed, child});
				passed &&= ok;
				write_string(tprint("%: %\n", name, ifx ok then "\e[92mPASS\e[0m" else "\e[91mFAIL\e[0m"), to_standard_error = true);
			}
		}
	}

	assert(write_entire_file(tprint("%/samples.txt", root), *journal));
	write_evidence(root, "summary", Summary.{evidence_xxh64(manifest), executable_hash, .{ownedBytes = 4 * (1 << 30)}, outcomes});
	return passed;
}
