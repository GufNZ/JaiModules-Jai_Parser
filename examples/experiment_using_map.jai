// Runs only authored `using,map` compiler probes and replays saved frames independently of compiler lifetime.
// Actual alias use and a reflected-name wrapper share one callback so differences come from invocation, not the mapping logic.

#import "Basic";
#import "File";
#import "File_Utilities";
#import "Process";
#import "String";
#import "Text_File_Handler";
#load "phase7_text_output.jai";

// Describes one authored compiler invocation and its expected failure boundary.
Mapping_Case :: struct {
	prefix:			string;
	kind:			string;
	exclude:		bool;
	policy:			string;
	diagnostic:		string;
	reject_frame:	bool;
}

MAPPING_SOURCE :: #string MAPPING
#module_parameters(PREFIX: string, REQUEST: string, EXCLUDE: bool, POLICY: string);
#scope_export
#import "Basic";

rename :: (names: []string) {
	print("E13_BEGIN % %\n", REQUEST, names.count);
	for *name, index: names {
		if EXCLUDE && name.* == "right" {
			name.* = "";
		} else {
			name.* = decorate(name.*);
		}

		if POLICY == "collision" {
			name.* = "same";
		}

		if POLICY == "invalid" {
			name.* = tprint("not-%", index);
		}

		print("E13_ROW % % %", REQUEST, index, name.count);
		for byte: name.* {
			print(" %", byte);
		}

		print("\n");
	}

	print("E13_END %\n", REQUEST);
}
MAPPING

DECORATOR :: #string DECORATE
#scope_file
decorate :: (name: string) -> string {
	return tprint("%%", PREFIX, name);
}
DECORATE

WRAPPER :: #string BODY
#run {
	info := type_info(Pair);
	names: [..]string;
	for member: info.members {
		array_add(*names, member.name);
	}

	Mapping.rename(names);
	assert(names.count == 2);
}
BODY

PROBE_FORMAT :: #string PROBE
#import "Basic";
#import "Compiler";
#run set_build_options_dc(.{do_output=false, write_added_strings=false});
Mapping :: #import,file "mapping.jai"(PREFIX="%", REQUEST="%", EXCLUDE=%, POLICY="%");
Pair :: struct { left: s64; right: s64; }
%
PROBE

cases :: () -> [18]Mapping_Case {
	result: [18]Mapping_Case;
	index := 0;
	for prefix: string.["mapped_", "alpha_", "beta_"] {
		for flag: bool.[false, true] {
			for kind: string.["actual", "wrapper"] {
				result[index] = .{prefix = prefix, exclude = flag, kind = kind, policy = "normal"};
				index += 1;
			}
		}
	}

	result[12] = .{prefix = "mapped_", kind = "actual",					policy = "collision",	diagnostic = "Redeclaration of 'same'"};
	result[13] = .{prefix = "mapped_", kind = "wrapper",				policy = "collision",											reject_frame = true};
	result[14] = .{prefix = "mapped_", kind = "actual",					policy = "invalid",												reject_frame = true};
	result[15] = .{prefix = "mapped_", kind = "wrapper",				policy = "invalid",												reject_frame = true};
	result[16] = .{prefix = "mapped_", kind = "actual",	exclude = true,	policy = "normal",		diagnostic = "Undeclared identifier 'mapped_right'"};
	result[17] = .{prefix = "mapped_", kind = "wrapper",				policy = "normal",		diagnostic = "Undeclared identifier 'decorate'"};
	return result;
}

authored_source :: (probe: Mapping_Case, request: string) -> string, string {
	module_source := ifx probe.diagnostic == "Undeclared identifier 'decorate'"
		then MAPPING_SOURCE
		else tprint("%\n%", MAPPING_SOURCE, DECORATOR);
	body := WRAPPER;
	if probe.kind == "actual" {
		use := "";
		if probe.policy == "normal" {
			right := ifx probe.exclude && !probe.diagnostic
				then "pair.right"
				else tprint("%right", probe.prefix);
			use = tprint("%left = 17; % = 25; assert(pair.left + pair.right == 42);", probe.prefix, right);
		}

		body = tprint("test :: () { using,map(Mapping.rename) pair: Pair; % }\n#run test();\n", use);
	}

	return module_source, tprint(
		PROBE_FORMAT,
		probe.prefix,
		request,
		ifx probe.exclude
			then "true"
			else "false",
		probe.policy,
		body
	);
}

frame_rows :: (text: string) -> [4]string, s64 {
	rows: [4]string;
	count := 0;
	for split(replace(text, "\r\n", "\n",, temp), #char "\n",, temp) {
		if begins_with(it, "E13_") {
			if count == rows.count {
				return rows, count + 1;
			}


			rows[count] = it;
			count += 1;
		}
	}


	return rows, count;
}

identifier_byte :: (byte: u8, first: bool) -> bool {
	return byte == #char "_" || (byte >= #char "a" && byte <= #char "z") || (byte >= #char "A" && byte <= #char "Z") || (!first && byte >= #char "0" && byte <= #char "9");
}

decimal :: (text: string, maximum: s64) -> bool, s64 {
	if !text.count || text.count > 3 {
		return false, 0;
	}


	value := 0;
	for text {
		if it < #char "0" || it > #char "9" {
			return false, 0;
		}


		value = value * 10 + it - #char "0";
	}


	return value <= maximum, value;
}

read_frame :: (text: string, request: string) -> bool, [2]string {
	names: [2]string;
	rows, count := frame_rows(text);
	if count != 4 || rows[0] != tprint("E13_BEGIN % 2", request) || rows[3] != tprint("E13_END %", request) {
		return false, names;
	}


	for index: 0..1 {
		fields := split(rows[index + 1], #char " ",, temp);
		if fields.count < 4 || fields[0] != "E13_ROW" || fields[1] != request || fields[2] != tprint("%", index) {
			return false, names;
		}


		length_ok, length := decimal(fields[3], 256);
		if !length_ok || fields.count != 4 + length {
			return false, names;
		}


		name := alloc_string(length,, temp);
		for offset: 0..length - 1 {
			byte_ok, byte := decimal(fields[offset + 4], 255);
			if !byte_ok || !identifier_byte(xx byte, offset == 0) {
				return false, names;
			}


			name[offset] = xx byte;
		}


		names[index] = name;
	}


	return !names[0] || names[0] != names[1], names;
}

frame_controls :: (text: string, request: string) {
	rows, count := frame_rows(text);
	assert(count == 4);
	begin, left, right, end := rows[0], rows[1], rows[2], rows[3];
	controls := string.[
		replace(text, request, "stale",, temp),
		tprint("%\n%\n%\n", begin, left, right),
		tprint("%\n%\n%\n", begin, left, end),
		tprint("%\n%\n%\n%\n", begin, left, left, end),
		tprint("%\n%\n%\n%\n", begin, right, left, end),
		tprint("%\n%\n", text, begin),
		tprint("%\nE13_ROW % 0 257\n%\n%\n", begin, request, right, end),
		tprint("%\nE13_ROW % 0 1 256\n%\n%\n", begin, request, right, end),
		tprint("%\nE13_ROW % 0 1 255\n%\n%\n", begin, request, right, end),
		tprint("%\nE13_ROW % 0 1 10\n%\n%\n", begin, request, right, end),
		tprint("%\nE13_ROW % 0 2 65\n%\n%\n", begin, request, right, end),
		tprint("%\n%\n%\n%\n", begin, left, replace(left, tprint("ROW % 0 ", request), tprint("ROW % 1 ", request),, temp), end)
	];
	for controls {
		assert(!read_frame(it, request), "Frame control % was accepted", it_index);
	}
}

read_text :: (path: string) -> string {
	text, ok := read_entire_file(path,, temp);
	assert(ok, "Could not read %", path);
	return text;
}

assert_no_native_output :: (info: *File_Visit_Info, unused: bool) {
	assert(!info.had_error);
	for string.[".exe", ".obj", ".pdb", ".dll", ".lib", ".o", ".so", ".dylib"] {
		assert(!ends_with(info.short_name, it), "Unexpected native output: %", info.full_name);
	}
}

run :: (root: string, compiler: string) {
	new_evidence_directory(root);
	compiler_hash := evidence_file_hash(compiler);
	assert(write_entire_file(tprint("%/compiler.txt", root), tprint("e13-jai-v1\n%\n%\n-x64 -quiet -no_color\n", compiler, compiler_hash)));
	for cases() {
		directory := tprint("%/case-%", root, it_index);
		request := tprint("mapping-%", it_index);
		new_evidence_directory(directory);
		module_source, source := authored_source(it, request);
		assert(write_entire_file(tprint("%/mapping.jai", directory), module_source));
		assert(write_entire_file(tprint("%/probe.jai", directory), source));
		result, output, errors, timed_out := run_command(
			compiler,
			"probe.jai",
			"-x64",
			"-quiet",
			"-no_color",
			working_directory = directory,
			capture_and_return_output = true,
			timeout_ms = 30_000
		);

		defer free(output);
		defer free(errors);

		log := tprint("%\n%", output, errors);
		assert(write_entire_file(tprint("%/compiler.log", directory), log));
		assert(!timed_out && result.type == .EXITED && log.count <= 1 << 20, "Probe failed to complete: %", directory);
		assert(write_entire_file(tprint("%/receipt.txt", directory), tprint("%\n%\n", result.exit_code, evidence_xxh64(log))));
	}

	assert(evidence_file_hash(compiler) == compiler_hash, "Compiler changed during the run");
}

audit :: (root: string) {
	provenance := split(read_text(tprint("%/compiler.txt", root)), #char "\n",, temp);
	assert(provenance.count >= 4 && provenance[0] == "e13-jai-v1" && provenance[2].count == 16 && provenance[3] == "-x64 -quiet -no_color");
	previous: [2]string;
	published := 0;
	for cases() {
		directory := tprint("%/case-%", root, it_index);
		request := tprint("mapping-%", it_index);
		module_source, source := authored_source(it, request);
		assert(read_text(tprint("%/mapping.jai", directory)) == module_source);
		assert(read_text(tprint("%/probe.jai", directory)) == source);
		log := read_text(tprint("%/compiler.log", directory));
		expected_exit := ifx it.diagnostic then 1;
		assert(read_text(tprint("%/receipt.txt", directory)) == tprint("%\n%\n", expected_exit, evidence_xxh64(log)), "Invalid receipt: %", directory);
		if it.diagnostic {
			assert(contains(log, it.diagnostic), "Missing diagnostic: %", directory);
		} else {
			valid, mapped := read_frame(log, request);
			assert(valid == !it.reject_frame, "Unexpected frame verdict: %", directory);
			if valid {
				assert(mapped[0] == tprint("%left", it.prefix));
				assert(mapped[1] == (ifx it.exclude then "" else tprint("%right", it.prefix)));
				if it.kind == "actual" {
					previous = mapped;
				} else {
					assert(mapped[0] == previous[0] && mapped[1] == previous[1]);
				}

				published += 1;
			}
		}

		if it_index == 0 {
			frame_controls(log, request);
		}
	}

	assert(published == 12);
	assert(visit_files(root, true, false, assert_no_native_output, visit_symlinks = false, follow_directory_symlinks = false));
	print("E13 mapping audit PASS: 18 probes, 12 mappings, 6 pairs and 12 negative frames.\n");
}

main :: () {
	arguments := get_command_line_arguments();
	assert(arguments.count == 3 || arguments.count == 4, "Usage: experiment_using_map run <new-dir> [compiler] | audit <dir>");
	root, absolute := get_absolute_path(arguments[2]);
	assert(absolute);
	if arguments[1] == "run" {
		compiler_name := ifx OS == .WINDOWS
			then "jai.exe"
			else ifx OS == .LINUX
				then "jai-linux"
				else "jai-macos";
		compiler, found := get_absolute_path(ifx arguments.count == 4 then arguments[3] else tprint("%../../../bin/%", #filepath, compiler_name));
		assert(found);
		run(root, compiler);
	} else {
		assert(arguments[1] == "audit" && arguments.count == 3);
	}

	audit(root);
}
