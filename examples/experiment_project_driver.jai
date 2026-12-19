// Prepares and measures the same bounded source inventories for the baseline and snapshot codec.
// Separate worker processes keep startup and retained-state measurements distinguishable.

#import "Basic";
#import "File";
#import "File_Utilities";
#import "Hash";
#import "Process";
#import "Sort";
#import "String";
#import "Text_File_Handler";

#load "phase7_text_output.jai";

PROJECTS :: string.["tutorials", "invaders", "parser", "basic", "import_chain"];

Source_File :: struct {
	path:	string;
	bytes:	s64;
}

read_text :: (path: string) -> string {
	text, ok := read_entire_file(path,, temp);
	assert(ok, "Could not read %", path);
	return text;
}

write_text :: (path: string, text: string) {
	assert(write_entire_file(path, text), "Could not write %", path);
}

collect_file :: (info: *File_Visit_Info, files: *[..]Source_File) {
	assert(!info.had_error);
	if ends_with(info.short_name, ".jai") {
		path := replace(info.full_name, "\\", "/",, temp);
		assert(!contains(path, "\t") && !contains(path, "\n") && !contains(path, "\r"));
		array_add(files, .{path = path, bytes = read_text(path).count});
	}
}

prepare :: (root: string) {
	new_evidence_directory(root);
	chain := tprint("%/authored_modules", root);
	new_evidence_directory(chain);
	for string.["E12_Root", "E12_Middle", "E12_Leaf"] {
		new_evidence_directory(tprint("%/%", chain, it));
	}

	write_text(tprint("%/E12_Root/module.jai", chain), "Middle :: #import \"E12_Middle\";\nmain :: () { value := Middle.Middle_value; }\n");
	write_text(tprint("%/E12_Middle/module.jai", chain), "Leaf :: #import \"E12_Leaf\";\nMiddle_value :: Leaf.Leaf_value + 1;\n");
	leaf: String_Builder;
	print_to_builder(*leaf, "Leaf_value :: 1;\n");
	for 0..63 {
		print_to_builder(*leaf, "value_% :: %;\n", it, it);
	}

	write_text(tprint("%/E12_Leaf/module.jai", chain), builder_to_string(*leaf,, temp));
	sdk, ok := get_absolute_path(tprint("%../../..", #filepath));
	assert(ok);
	paths := string.[tprint("%/how_to", sdk), tprint("%/examples/invaders", sdk), tprint("%/modules/Jai_Parser", sdk), tprint("%/modules/Basic", sdk), chain];
	for project: PROJECTS {
		files: [..]Source_File;
		assert(visit_files(paths[it_index], it_index == 1 || it_index == 4, *files, collect_file, visit_symlinks = false, follow_directory_symlinks = false));
		defer array_free(files);
		assert(files.count > 0 && files.count <= 64, "Project file bound: %", project);
		quick_sort(
			files,
			(left: Source_File, right: Source_File) -> s64 {
				return ifx left.bytes == right.bytes
					then compare(left.path, right.path)
					else right.bytes - left.bytes;
			}
		);
		manifest, provenance: String_Builder;
		total := 0;
		for files {
			assert(it.bytes <= 524288);
			total += it.bytes;
			print_to_builder(*manifest, "%\n", it.path);
			print_to_builder(*provenance, "%\t%\t%\n", it.path, it.bytes, evidence_file_hash(it.path));
		}

		assert(total <= 2097152);
		write_text(tprint("%/%.files", root, project), builder_to_string(*manifest,, temp));
		write_text(tprint("%/%.inputs.tsv", root, project), builder_to_string(*provenance,, temp));
	}
}

rows :: (text: string, separator: u8) -> []string {
	assert(text.count && text[text.count - 1] == #char "\n");
	return split(slice(text, 0, text.count - 1), separator,, temp);
}

number :: (text: string) -> s64 {
	value, ok, tail := string_to_int(text);
	assert(ok && !tail.count && value >= 0, "Invalid non-negative integer: %", text);
	return value;
}

inputs :: (root: string, project: string) -> []string, s64 {
	paths := rows(read_text(tprint("%/%.files", root, project)), #char "\n");
	records := rows(read_text(tprint("%/%.inputs.tsv", root, project)), #char "\n");
	assert(paths.count == records.count && paths.count > 0 && paths.count <= 64);
	total := 0;
	for paths {
		fields := split(records[it_index], #char "\t",, temp);
		assert(fields.count == 3 && fields[0] == it);
		source := read_text(it);
		assert(source.count <= 524288 && source.count == number(fields[1]) && evidence_xxh64(source) == fields[2], "Source changed: %", it);
		total += source.count;
	}

	assert(total <= 2097152);
	return paths, total;
}

invoke :: (log: string, arguments: ..string, expected_exit := 0) {
	start := current_time_monotonic();
	result, output, errors, timed_out := run_command(..arguments, capture_and_return_output = true, timeout_ms = 120_000);
	wall, ok := to_nanoseconds(current_time_monotonic() - start);
	assert(ok);
	defer free(output);
	defer free(errors);

	write_text(tprint("%.stdout.log", log), output);
	write_text(tprint("%.stderr.log", log), errors);
	write_text(tprint("%.receipt", log), tprint("%\t%\t%\t%\t%\n", result.exit_code, wall, result.type, evidence_xxh64(output), evidence_xxh64(errors)));
	assert(!timed_out && result.type == .EXITED && result.exit_code == expected_exit, "Unexpected worker outcome; see %", log);
}

receipt :: (log: string, expected_exit := 0) -> string, s64 {
	fields := split(rows(read_text(tprint("%.receipt", log)), #char "\n")[0], #char "\t",, temp);
	output := read_text(tprint("%.stdout.log", log));
	errors := read_text(tprint("%.stderr.log", log));
	assert(fields.count == 5 && number(fields[0]) == expected_exit && fields[2] == "EXITED");
	assert(evidence_xxh64(output) == fields[3] && evidence_xxh64(errors) == fields[4], "Log changed: %", log);
	return output, number(fields[1]);
}

hex_matches :: (hex: string, bytes: string) -> bool {
	DIGITS :: "0123456789ABCDEF";
	if hex.count != bytes.count * 2 {
		return false;
	}


	for bytes {
		if hex[it_index * 2] != DIGITS[it >> 4] || hex[it_index * 2 + 1] != DIGITS[it & 15] {
			return false;
		}
	}


	return true;
}

digest_words :: (high: string, low: string) -> u64 {
	upper, lower := number(high), number(low);
	assert(upper <= 0xFFFFFFFF && lower <= 0xFFFFFFFF);
	return (upper.(u64) << 32) | lower.(u64);
}

audit_artifact :: (text: string, path: string, codec: bool, setup: []string) {
	lines := rows(text, #char "\n");
	source := read_text(path);
	if !codec {
		assert(lines.count >= 2 && lines[0] == "[12]");
		header := split(lines[1], #char " ",, temp);
		assert(header.count == 3 && number(header[0]) == source.count);
		assert(digest_words(header[1], header[2]) == fnv1a_hash(source.data, source.count));
		body_start := lines[0].count + lines[1].count + 2;
		hex := replace(slice(text, body_start, text.count - body_start), "\n", "",, temp);
		assert(hex_matches(hex, source));
		return;
	}


	assert(lines.count >= 5 && lines[0] == "[15]" && lines[1] == tprint("K % %", setup[4], setup[5]));
	header := split(lines[2], #char " ",, temp);
	assert(header.count == 4 && header[0] == "H");
	body_start := lines[0].count + lines[1].count + lines[2].count + 3;
	body := slice(text, body_start, text.count - body_start);
	assert(number(header[1]) == body.count && digest_words(header[2], header[3]) == fnv1a_hash(body.data, body.count));
	for value: string.[source, path] {
		fields := split(lines[it_index + 3], #char " ",, temp);
		assert(fields.count == 3 && fields[0] == "S" && number(fields[1]) == value.count && hex_matches(fields[2], value));
	}

	objects := 0;
	layout := false;
	for index: 3..lines.count - 1 {
		fields := split(lines[index], #char " ",, temp);
		assert(fields.count >= 2);
		tag, value := fields[0], number(fields[1]);
		assert((tag == "N") == layout);
		layout = false;
		if tag == "S" || tag == "B" {
			assert(fields.count == 3 && value <= S64_MAX / 2 && fields[2].count == value * 2);
			for byte: fields[2] {
				assert((byte >= #char "0" && byte <= #char "9") || (byte >= #char "A" && byte <= #char "F"));
			}
		} else {
			assert(fields.count == 2 && (tag == "A" || tag == "P" || tag == "N"));
			if tag == "P" {
				assert(value <= objects + 1);
				if value == objects + 1 {
					objects += 1;
					layout = true;
				}
			}
		}
	}

	assert(!layout && objects > 0 && objects <= 262144);
}

audit_memory :: (prefix: string, files: s64, codec: bool) {
	lines := rows(read_text(tprint("%.memory.tsv", prefix)), #char "\n");
	assert(lines.count == ifx codec then 7 else 4);
	offset := ifx codec then 1 else 0;
	for group: 0..offset {
		resident := split(lines[1 + group * 3], #char "\t",, temp);
		extra := split(lines[2 + group * 3], #char "\t",, temp);
		released := split(lines[3 + group * 3], #char "\t",, temp);
		assert(resident.count == 5 + offset && extra.count == resident.count && released.count == resident.count);
		assert(resident[offset] == "resident" && extra[offset] == "two_extra" && released[offset] == "released");
		assert(number(resident[offset + 1]) == files && number(extra[offset + 1]) == files + 2 && number(released[offset + 1]) == 0);
		assert(number(resident[offset + 2]) > 0 && number(extra[offset + 2]) > number(resident[offset + 2]));
		assert(number(released[offset + 2]) == 0 && number(released[offset + 3]) >= number(extra[offset + 2]));
	}
}

stats :: (label: string, samples: []s64) {
	assert(samples.count == 21);
	quick_sort(samples, (left: s64, right: s64) -> s64 { return left - right; });
	print("%: median % ns, p95 % ns\n", label, samples[10], samples[19]);
}

audit_run :: (root: string, corpus: string, codec: bool) {
	if codec {
		receipt(tprint("%/fixtures", root));
	}

	for project: PROJECTS {
		paths, source_bytes := inputs(corpus, project);
		prefix := tprint("%/%", root, project);
		receipt(prefix);
		setup_table := rows(read_text(tprint("%.setup.tsv", prefix)), #char "\n");
		assert(setup_table.count == 2);
		setup := split(setup_table[1], #char "\t",, temp);
		assert(setup.count == 6 && number(setup[0]) == paths.count);
		artifact_bytes := 0;
		for paths {
			text := read_text(tprint("%.%.%", prefix, it_index, ifx codec then "ast" else "source"));
			audit_artifact(text, it, codec, setup);
			artifact_bytes += text.count;
		}

		assert(artifact_bytes == number(setup[ifx codec then 2 else 4]));
		assert(number(setup[ifx codec then 3 else 5]) == paths.count + (ifx codec then 0 else 178));
		modes := string.["FRESH", "RESIDENT", ifx codec then "AST_RELOAD" else "TEXT_SOURCE_REPARSE"];
		timings := rows(read_text(tprint("%.timings.tsv", prefix)), #char "\n");
		assert(timings.count == 64);
		elapsed: [3][21]s64;
		tokens, diagnostics: s64;
		for index: 0..62 {
			fields := split(timings[index + 1], #char "\t",, temp);
			mode := (index / 3 + index % 3) % 3;
			assert(fields.count == (ifx codec then 16 else 15) && fields[0] == modes[mode]);
			assert(number(fields[1]) == index / 3 && number(fields[2]) == index % 3);
			wall := number(fields[3]);
			parts := 0;
			for phase: 4..8 {
				parts += number(fields[phase]);
			}
			assert(wall > 0 && parts <= wall && number(fields[9]) == source_bytes);
			assert(number(fields[10]) == (ifx mode == 2 then artifact_bytes else 0));
			assert(number(fields[11]) == (ifx mode == 0 || (!codec && mode == 2) then paths.count else 0));//FIXME: ifx doesn't need ()s round it...
			assert(number(fields[12]) == (ifx mode == 1 then paths.count else 0));
			if codec {
				assert(number(fields[13]) == (ifx mode == 2 then paths.count else 0));
			}
			if index == 0 {
				tokens, diagnostics = number(fields[fields.count - 2]), number(fields[fields.count - 1]);
			}
			assert(number(fields[fields.count - 2]) == tokens && number(fields[fields.count - 1]) == diagnostics);
			elapsed[mode][index / 3] = wall;
		}

		for modes {
			stats(tprint("% %", project, it), elapsed[it_index]);
		}

		if !codec {
			audit_memory(prefix, paths.count, false);
			edits := rows(read_text(tprint("%.edits.tsv", prefix)), #char "\n");
			assert(edits.count == 127);
			for stage: string.["BODY_1", "BODY_2", "INTERFACE", "LAYOUT", "MALFORMED", "REPAIR"] {
				samples: [21]s64;
				for trial: 0..20 {
					fields := split(edits[1 + trial * 6 + it_index], #char "\t",, temp);
					assert(fields.count == 7 && fields[1] == stage && number(fields[0]) == trial);
					assert(number(fields[3]) > read_text(paths[0]).count && number(fields[6]) == (ifx it_index == 0 then 1 else 2));
					assert(stage != "MALFORMED" || number(fields[5]) > 0);
					samples[trial] = number(fields[2]);
				}
				stats(tprint("% %", project, stage), samples);
			}
			for trial: 0..2 {
				output, wall := receipt(tprint("%.restart-%", prefix, trial));
				fields := split(trim(output), #char "\t",, temp);
				assert(fields.count == 7 && fields[0] == "E12_RESTART" && number(fields[1]) == paths.count);
				assert(number(fields[2]) == source_bytes && number(fields[3]) == artifact_bytes);
				assert(number(fields[4]) == tokens && number(fields[5]) == diagnostics && number(fields[6]) <= wall);
			}
		}
	}
	print("E12 audit \e[92mPASS\e[0m\n");
}

run :: (root: string, corpus: string, worker: string, codec: bool) {
	if codec {
		new_evidence_directory(root);
		invoke(tprint("%/fixtures", root), worker);
	} else {
		prepare(root);
	}

	hash := evidence_file_hash(worker);
	write_text(tprint("%/worker.txt", root), tprint("e12-jai-v1\n%\n%\n%\n", worker, hash, corpus));
	for project: PROJECTS {
		inputs(corpus, project);
		manifest := tprint("%/%.files", corpus, project);
		prefix := tprint("%/%", root, project);
		invoke(prefix, worker, manifest, prefix);
		if !codec {
			for trial: 0..2 {
				invoke(tprint("%.restart-%", prefix, trial), worker, manifest, prefix, "restart");
			}
		}
	}

	assert(evidence_file_hash(worker) == hash);
	audit_run(root, corpus, codec);
}

absolute_path :: (path: string) -> string {
	full, ok := get_absolute_path(path);
	assert(ok);
	return full;
}

main :: () {
	arguments := get_command_line_arguments();
	assert(arguments.count >= 3, "Usage: experiment_project_driver prepare|baseline|codec|audit|audit-codec <directory> [worker] [corpus]");
	root := absolute_path(arguments[2]);
	if arguments[1] == {
		case "prepare";
			assert(arguments.count == 3);
			prepare(root);
			print("E12 prepared manifests: %\n", root);

		case "baseline";
			assert(arguments.count == 4);
			run(root, root, absolute_path(arguments[3]), false);

		case "codec";
			assert(arguments.count == 5);
			run(root, absolute_path(arguments[4]), absolute_path(arguments[3]), true);

		case "audit"; #through;
		case "audit-codec";
			assert(arguments.count == 3);
			provenance := rows(read_text(tprint("%/worker.txt", root)), #char "\n");
			assert(provenance.count == 4 && provenance[0] == "e12-jai-v1");
			audit_run(root, provenance[3], arguments[1] == "audit-codec");

		case;
			assert(false, "Unknown mode: %", arguments[1]);
	}
}
