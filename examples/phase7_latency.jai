// Validates staged latency samples and runs Phase 7 latency and restart evidence trials.

// Groups timing metrics by the authored edit stage so paired runs compare like work.
Latency_Stage :: struct {
	stage:	string;
	values:	[]Named_Metric;
}

LATENCY_STAGES	:: string.["body", "interface", "layout", "malformed", "repair"];
LATENCY_KEYS	:: string.["elapsed_ns", "parse_ns", "snapshot_ns", "index_ns", "publication_ns", "teardown_ns"];

p2_samples :: (lines: []string, mode: string, samples: []Latency_Stage, values: *[5][5]Named_Metric, teardown: *Named_Metric) -> bool {
	index := 0;
	found_teardown := false;
	for line: lines {
		if begins_with(line, "P2 sample ") {
			if index == LATENCY_STAGES.count || found_teardown {
				return false;
			}


			stage := LATENCY_STAGES[index];
			if !parse_metrics(line, tprint("P2 sample mode=% stage=%", mode, stage), array_view(LATENCY_KEYS, 0, 5), values.*[index]) {
				return false;
			}


			samples[index] = .{stage, values.*[index]};
			index += 1;
		} else if begins_with(line, "P2 teardown_ns=") {
			if found_teardown || index != LATENCY_STAGES.count || !parse_metrics(line, "P2", string.["teardown_ns"], []Named_Metric.{1, teardown}) {
				return false;
			}


			found_teardown = true;
		}
	}


	return index == LATENCY_STAGES.count && found_teardown;
}

run_latency_trials :: (argument: string, executable: string, output: string, round: string) -> bool {
	// Records the corpus, executable and sampling schedule for the edit-latency run.
	Run :: struct {
		profile:			string;
		round:				string;
		warmups:			s64;
		trials:				s64;
		manifestXxh64:		string;
		executable:			string;
		executableXxh64:	string;
		limits:				Evidence_Limits;
		host:				Benchmark_Host;
	}

	// Retains one position in a fresh/candidate pair, including warm-up status and stage samples.
	Trial :: struct {
		group:		string;
		pair:		s64;
		position:	s64;
		warmup:		bool;
		mode:		string;
		ok:			bool;
		samples:	[]Latency_Stage;
		teardown:	*Named_Metric;
		child:		W5_Run;
	}

	// Compares edit-stage distributions for one corpus group and candidate mode.
	Group_Summary :: struct {
		group:					string;
		active:					string;
		files:					s64;
		stage:					string;
		candidateMode:			string;
		candidate:				Benchmark_Stat;
		fresh:					Benchmark_Stat;
		freshMinusCandidate:	Benchmark_Comparison;
	}

	// Publishes edit-latency comparisons without losing the count of unsuccessful trials.
	Summary :: struct {
		failures:	s64;
		summaries:	[]Group_Summary;
	}

	root, resolved := get_absolute_path(output);
	assert(resolved);
	root = replace(root, "\\", "/");
	new_evidence_directory(root);
	edits := argument == "--run-p2";
	profile := ifx edits
		then "phase7-p2-trials/1"
		else "phase7-p1-trials/1";
	candidate := ifx edits
		then "reuse"
		else "resident";
	flag := ifx edits
		then "--phase7-p2-trial"
		else "--phase7-p1-trial";
	warmups := ifx round == "pilot"
		then 0
		else 2;
	trials := ifx round == "pilot"
		then 1
		else 21;

	full, executable_resolved := get_absolute_path(executable);
	assert(executable_resolved);
	hash := evidence_file_hash(full);
	inventory := source_inventory();
	manifest := inventory_text(inventory);
	write_string(manifest);
	assert(write_entire_file(tprint("%/manifest.txt", root), manifest));
	write_evidence(root, "run", Run.{profile, round, warmups, trials, evidence_xxh64(manifest), full, hash, .{ownedBytes = 1 << 31}, benchmark_host()});
	journal: String_Builder;
	open_evidence(*journal, "samples");
	summaries: [..]Group_Summary;
	failures := 0;
	modes := string.[candidate, "fresh"];

	for group: source_groups(inventory) {
		target := sprint("%/%", root, group.name);
		stage_group(group, target);
		measured: [5][2][..]s64;
		command: [..]string;
		defer array_free(command);

		for parameter: string.[flag, candidate, target, group.active] {
			array_add(*command, parameter);
		}

		for file: group.files {
			array_add(*command, file.name);
		}

		for pair: 0..warmups + trials - 1 {
			for position: 0..1 {
				mode_index := (pair + position + (ifx round == "2" then 1 else 0)) % modes.count;
				mode := modes[mode_index];
				command[1] = mode;
				child, stdout := w5_child(root, sprint("%-%-%", group.name, pair, mode), full, command, timeout_ms = 120_000, directory = "");
				defer free(stdout);

				lines := evidence_lines(stdout);
				stages: [5]Latency_Stage;
				edit_values: [5][5]Named_Metric;
				request_values: [6]Named_Metric;
				teardown: Named_Metric;
				parsed: bool;
				count := ifx edits
					then LATENCY_STAGES.count
					else 1;
				if edits {
					parsed = p2_samples(lines, mode, stages, *edit_values, *teardown);
				} else {
					parsed = collect_metrics(lines, "P1 sample ", tprint("P1 sample mode=%", mode), LATENCY_KEYS, request_values);
					stages[0] = .{"unchanged-request", request_values};
					teardown = request_values[5];
				}

				warmup := pair < warmups;
				ok := child.ok && child.executableHash == hash && parsed;
				usable := array_view(stages, 0, ifx parsed then count else 0);
				row := Trial.{group.name, pair, position, warmup, mode, ok, usable, ifx parsed then *teardown else null, child};
				append_evidence(*journal, row);
				if !ok {
					failures += 1;
				} else if !warmup {
					for sample: usable {
						array_add(*measured[it_index][mode_index], sample.values[0].value);
					}
				}
			}
		}

		assert(verify_group(group, target), "Source changed during trials: %", group.name);
		for index: 0..(ifx edits then LATENCY_STAGES.count - 1 else 0) {
			stats := benchmark_stat(measured[index][0]);
			fresh := benchmark_stat(measured[index][1]);
			array_add(*summaries, .{group.name, group.active, group.files.count, ifx edits then LATENCY_STAGES[index] else "unchanged-request", candidate, stats, fresh, compare_metric(stats, fresh)});
		}

		write_string(tprint("%: %/% usable %/fresh samples\n", group.name, measured[0][0].count, measured[0][1].count, candidate), to_standard_error = true);
	}

	assert(write_entire_file(tprint("%/samples.txt", root), *journal));
	assert(evidence_file_hash(full) == hash, "Executable changed during trials");
	write_evidence(root, "summary", Summary.{failures, summaries});
	return !failures;
}

run_w6 :: (executable: string, output: string, round: s64) -> bool {
	// Records the child and host conditions for one startup-latency round.
	Run :: struct {
		round:		s64;
		child:		W5_Run;
		host:		Benchmark_Host;
		clock:		string;
		storage:	string;
	}

	// Records one startup sample and identifies its quota mode and execution order.
	Trial :: struct {
		trial:	s64;
		order:	s64;
		mode:	string;
		warmup:	bool;
		ok:		bool;
		values:	[]Named_Metric;
	}

	// Compares the configured and default quota distributions for one startup metric.
	Metric :: struct {
		name:					string;
		defaultQuotas:			Benchmark_Stat;
		configuredQuotas:		Benchmark_Stat;
		configuredMinusDefault:	Benchmark_Comparison;
	}

	// Reports the startup comparison only in the context of the round's counts and failures.
	Summary :: struct {
		round:			s64;
		failures:		s64;
		countPerMode:	s64;
		summary:		[6]Metric;
	}

	new_evidence_directory(output);
	command := string.["--phase7-w6-round", sprint("%", round)];
	child, stdout := w5_child(output, "round", executable, command, timeout_ms = 120_000, directory = "");
	defer free(stdout);

	write_evidence(
		output,
		"run",
		Run.{
			round, child, benchmark_host(), "Jai current_time_monotonic; durations in integer nanoseconds",
			"Local fixed NTFS, private PID-scoped root; fresh process, not OS cold"
		}
	);

	ordered: [..]string;
	for line: evidence_lines(stdout) {
		if begins_with(line, "W6 start ") || begins_with(line, "W6 phases ") || begins_with(line, "W6 process ") {
			array_add(*ordered, line);
		}
	}

	modes	:= string.["default", "configured"];
	keys	:= string.["metadata_ns", "recovery_ns", "source_capture_ns", "parse_ns", "snapshot_ns", "wall_ns"];

	journal: String_Builder;
	open_evidence(*journal, "samples");
	measured: [2][6][..]s64;
	failures := 0;
	for trial: 0..21 {
		for order: 0..1 {
			mode_index := (round + trial + order) % modes.count;
			mode := modes[mode_index];
			offset := (trial * modes.count + order) * 3;
			values: [6]Named_Metric;
			ok := (
				offset + 2 < ordered.count
				&& ordered[offset] == tprint("W6 start round=% trial=% order=% quotas=% warmup=%", round, trial, order, mode, !trial)
				&& parse_metrics(ordered[offset + 1], tprint("W6 phases quotas=%", mode), array_view(keys, 0, 5), array_view(values, 0, 5))
				&& parse_metrics(ordered[offset + 2], tprint("W6 process quotas=%", mode), array_view(keys, 5, 1), array_view(values, 5, 1), positive = true)
			);
			append_evidence(*journal, Trial.{trial, order, mode, !trial, ok, array_view(values, 0, ifx ok then values.count else 0)});
			if !ok {
				failures += 1;
			} else if trial {
				for value: values {
					array_add(*measured[mode_index][it_index], value.value);
				}
			}
		}
	}

	assert(write_entire_file(tprint("%/samples.txt", output), *journal));
	if !child.ok || failures || ordered.count != 22 * 2 * 3 {
		return false;
	}


	summary := Summary.{round = round, countPerMode = 21};
	for key: keys {
		baseline := benchmark_stat(measured[0][it_index]);
		configured := benchmark_stat(measured[1][it_index]);
		summary.summary[it_index] = .{key, baseline, configured, compare_metric(configured, baseline, candidate_minus_baseline = true)};
	}

	write_evidence(output, "summary", summary);
	return true;
}
