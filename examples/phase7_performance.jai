// Captures benchmark host details, parses workload metrics and compares memory trial results.
// Keeping provenance and per-variant distributions makes fresh/reuse comparisons auditable.

#if OS == .WINDOWS {
	#import "Windows_Registry";
}

// Records the host characteristics needed to interpret and compare timing receipts.
Benchmark_Host :: struct {
	platform:		string;
	release:		string;
	arch:			string;
	cpu:			string;
	logicalCpus:	u32;
	memoryBytes:	u64;
}

// Summarises a distribution with its sample size, centre and tail.
Benchmark_Stat :: struct {
	count:	s64;
	median:	float64;
	p95:	s64;
}

// Records a raw difference and a relative difference when the baseline permits division.
Benchmark_Delta :: struct {
	absolute: float64;
	relative: *float64;
}

// Keeps the median and tail comparisons distinct so an improvement in one cannot hide a regression in the other.
Benchmark_Comparison :: struct {
	median:	*Benchmark_Delta;
	p95:	*Benchmark_Delta;
}

// Carries an individual measurement under a stable evidence key.
Named_Metric :: struct {
	name:	string;
	value:	s64;
}

// Associates aggregate statistics with the same key as the individual measurements.
Metric_Stats :: struct {
	name:		string;
	statistics:	Benchmark_Stat;
}

benchmark_host :: () -> Benchmark_Host {
	#if OS == .WINDOWS {
		version: OSVERSIONINFOW;
		version.dwOSVersionInfoSize = size_of(OSVERSIONINFOW);
		RtlGetVersion(*version);
		assert(version.dwBuildNumber > 0);
		memory: MEMORYSTATUSEX;
		memory.dwLength = size_of(MEMORYSTATUSEX);
		assert(!!GlobalMemoryStatusEx(*memory));
		system: SYSTEM_INFO;
		GetNativeSystemInfo(*system);
		cpu: [512]u8;
		cpu_bytes: u32 = cpu.count;
		cpu_name: string;
		if RegGetValueA(HKEY_LOCAL_MACHINE, "HARDWARE\\DESCRIPTION\\System\\CentralProcessor\\0", "ProcessorNameString", RRF_RT_REG_SZ, null, cpu.data, *cpu_bytes) == 0 {
			cpu_name = copy_string(to_string(cpu.data));
		}
		return .{
			"win32",
			sprint("%.%.%", version.dwMajorVersion, version.dwMinorVersion, version.dwBuildNumber),
			sprint("%", CPU),
			cpu_name,
			system.dwNumberOfProcessors,
			memory.ullTotalPhys
		};
	} else {
		return {};
	}
}

metric_delta :: (candidate: float64, baseline: float64, candidate_minus_baseline := false) -> *Benchmark_Delta {
	result := New(Benchmark_Delta);
	result.absolute = baseline - candidate;
	if candidate_minus_baseline {
		result.absolute = -result.absolute;
	}
	if baseline {
		result.relative = New(float64);
		result.relative.* = result.absolute / baseline;
	}
	return result;
}

compare_metric :: (candidate: Benchmark_Stat, baseline: Benchmark_Stat, candidate_minus_baseline := false) -> Benchmark_Comparison {
	if !candidate.count || !baseline.count {
		return {};
	}


	return .{
		metric_delta(candidate.median, baseline.median, candidate_minus_baseline),
		metric_delta(candidate.p95.(float64), baseline.p95.(float64), candidate_minus_baseline)
	};
}

benchmark_stat :: (samples: []s64) -> Benchmark_Stat {
	if !samples.count {
		return {};
	}


	quick_sort(samples, (left, right) => left - right);
	middle := samples.count / 2;
	median := samples[middle].(float64);
	if samples.count % 2 == 0 {
		median = (median + samples[middle - 1].(float64)) * 0.5;
	}
	return .{samples.count, median, samples[(95 * samples.count + 99) / 100 - 1]};
}

parse_metrics :: (line: string, prefix: string, keys: []string, values: []Named_Metric, positive := false) -> bool {
	if !begins_with(line, prefix) || keys.count != values.count {
		return false;
	}


	rest := slice(line, prefix.count, line.count - prefix.count);
	for key: keys {
		part := tprint(" %=", key);
		if !begins_with(rest, part) {
			return false;
		}


		rest = slice(rest, part.count, rest.count - part.count);
		digits := 0;
		number: s64;
		for byte: rest {
			if byte < #char "0" || byte > #char "9" {
				break;
			}


			number = number * 10 + xx (byte - #char "0");
			if number > 9_007_199_254_740_991 {
				return false;
			}


			digits += 1;
		}
		if !digits || (positive && !number) {
			return false;
		}


		values[it_index] = .{key, number};
		rest = slice(rest, digits, rest.count - digits);
	}


	return !rest;
}

collect_metrics :: (lines: []string, marker: string, prefix: string, metrics: []string, values: []Named_Metric, positive := false, suffix := "") -> bool {
	found := false;
	for line: lines {
		if begins_with(line, marker) {
			if found || !ends_with(line, suffix) || !parse_metrics(slice(line, 0, line.count - suffix.count), prefix, metrics, values, positive) {
				return false;
			}


			found = true;
		}
	}


	return found;
}

run_memory_trials :: (argument: string, executable: string, output: string, round: string) -> bool {
	// Identifies a sample by reuse mode and retained-lease profile.
	Variant :: struct {
		mode:	string;
		leases:	string;
	}

	// Records the planned run and the executable provenance before trials are collected.
	Run :: struct {
		round:			string;
		warmups:		s64;
		trials:			s64;
		cycles:			s64;
		documents:		s64;
		executable:		string;
		executableHash:	string;
		childFlag:		string;
		storage:		string;
		host:			Benchmark_Host;
	}

	// Retains order, warm-up status, metrics and process outcome for one variant invocation.
	Trial :: struct {
		trial:			s64;
		position:		s64;
		warmup:			bool;
		using variant:	Variant;
		ok:				bool;
		values:			[]Named_Metric;
		child:			W5_Run;
	}

	// Aggregates measured trials for a single reuse and lease profile.
	Variant_Summary :: struct {
		using variant:	Variant;
		count:			s64;
		metrics:		[..]Metric_Stats;
	}

	// Compares fresh and reuse distributions for one metric at a fixed lease profile.
	Comparison :: struct {
		leases:				string;
		metric:				string;
		freshMinusReuse:	Benchmark_Comparison;
	}

	// Reports failures alongside the distributions and comparisons included in the receipt.
	Summary :: struct {
		failures:		s64;
		summary:		[]Variant_Summary;
		comparisons:	[]Comparison;
	}

	new_evidence_directory(output);
	stress := argument == "--run-p4";
	command_flag := ifx stress
		then "--phase7-p4-stress"
		else "--phase7-p5-pilot";
	warmups := ifx round == "pilot"
		then 0
		else 2;
	trials := ifx round == "pilot"
		then 1
		else 21;

	full, resolved := get_absolute_path(executable);
	assert(resolved);
	hash := evidence_file_hash(full);
	write_evidence(
		output,
		"run",
		Run.{
			round,
			warmups,
			trials,
			ifx stress then 64 else 0,
			ifx stress then 8 else 0,
			full,
			hash,
			command_flag,
			ifx stress then "" else "Local fixed NTFS, private PID-scoped store root; no OS-cold claim",
			benchmark_host()
		}
	);
	variants := Variant.[.{"reuse", "current"}, .{"fresh", "current"}, .{"fresh", "two-older"}, .{"reuse", "two-older"}];
	variant_count := ifx stress
		then variants.count
		else 1;
	peak_keys := string.["upstream_peak_bytes", "process_peak_working_set_bytes", "process_peak_pagefile_bytes"];
	store_keys := string.["managed_bytes", "represented_source_bytes", "managed_peak_bytes", "staging_peak_bytes", "quarantine_peak_bytes", "cleanup_bytes", "staged_samples"];
	keys := ifx stress
		then array_view(peak_keys, 0, peak_keys.count)
		else array_view(store_keys, 0, store_keys.count);
	journal: String_Builder;
	open_evidence(*journal, "samples");
	measured: [4][7][..]s64;
	failures := 0;
	for trial: 0..warmups + trials - 1 {
		for position: 0..variant_count - 1 {
			index := (trial + position + (ifx round == "2" then 2 else 0)) % variant_count;
			variant := variants[index];
			parameters := string.[command_flag, variant.mode, variant.leases];
			command := array_view(parameters, 0, ifx stress then 3 else 1);
			name := sprint("trial-%-%", trial, position);
			child, stdout := w5_child(output, name, full, command, timeout_ms = 120_000, directory = "");
			defer free(stdout);

			storage: [7]Named_Metric;
			values := array_view(storage, 0, keys.count);
			prefix := ifx stress
				then tprint("P4 mode=% cycles=64 older_leases=%", variant.mode, ifx variant.leases == "current" then 0 else 2)
				else "P5 pilot";
			parsed := collect_metrics(
				evidence_lines(stdout),
				ifx stress
					then "P4 mode="
					else "P5 pilot ",
				prefix,
				keys,
				values,
				positive = true,
				suffix = ifx stress
					then " final_upstream_bytes=0"
					else ""
			);
			ok := child.ok && child.executableHash == hash && parsed;
			if !parsed {
				values.count = 0;
			}
			warmup := trial < warmups;
			row := Trial.{trial, position, warmup, ifx stress then variant else Variant.{}, ok, values, child};
			append_evidence(*journal, row);
			if !ok {
				failures += 1;
			} else if !warmup {
				for value: values {
					array_add(*measured[index][it_index], value.value);
				}
			}
		}
	}

	assert(write_entire_file(tprint("%/samples.txt", output), *journal));
	assert(evidence_file_hash(full) == hash, "Executable changed during trials");
	summaries: [..]Variant_Summary;
	comparisons: [..]Comparison;
	for index: 0..variant_count - 1 {
		summary := Variant_Summary.{variant = ifx stress then variants[index] else Variant.{}, count = measured[index][0].count};
		for key: keys {
			array_add(*summary.metrics, .{key, benchmark_stat(measured[index][it_index])});
		}
		array_add(*summaries, summary);
	}
	if stress {
		for fresh_index: 1..2 {
			reuse_index := ifx fresh_index == 1 then 0 else 3;
			for key: keys {
				comparison := compare_metric(summaries[reuse_index].metrics[it_index].statistics, summaries[fresh_index].metrics[it_index].statistics);
				array_add(*comparisons, .{variants[fresh_index].leases, key, comparison});
			}
		}
	}
	write_evidence(output, "summary", Summary.{failures, summaries, comparisons});
	return !failures;
}
