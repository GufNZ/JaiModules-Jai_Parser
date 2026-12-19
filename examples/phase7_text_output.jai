// Writes versioned Phase 7 evidence, hashes inputs and normalises child output for marker checks.
// A shared writer lets the checker attribute a result to a specific executable, corpus and run.

#import "xxHash";

evidence_xxh64 :: (data: string) -> string {
	state: XXH64_state_t;
	XXH64_reset(*state, 0);
	offset := 0;
	while offset < data.count {
		count := min(data.count - offset, 1 << 30);
		XXH64_update(*state, data.data + offset, count.(u32));
		offset += count;
	}

	digest := XXH64_digest(*state);
	result := alloc_string(16);
	hex :: "0123456789abcdef";
	for index: 0..15 {
		result[index] = hex[(digest >> (60 - index * 4)) & 0xF];
	}

	return result;
}

evidence_file_hash :: (filename: string) -> string {
	bytes, ok := read_entire_file(filename);
	assert(ok, "Unable to read %", filename);
	defer free(bytes);

	return evidence_xxh64(bytes);
}

new_evidence_directory :: (output: string) {
	// After an idempotent mkdir, two runners can both see an empty directory before either writes.
	// A lock file would also need exclusive creation.  Creating the output directory exclusively is the claim itself.
	#if OS == .WINDOWS {
		#import "Windows";
		#import "Windows_Utf8";
		created := !!CreateDirectoryW(utf8_to_wide(output,, temp), null);
	} else {
		Posix :: #import "POSIX";
		created := Posix.mkdir(temp_c_string(output), 0x1FF) == 0;
	}
	assert(created, "Cannot create a new evidence directory: %", output);
}

open_evidence :: (builder: *String_Builder, kind: string) {
	init_string_builder(builder);
	print_to_builder(builder, "[1]\nphase7-evidence %\nsource-sha256 -\n", kind);
}

write_evidence :: (output: string, kind: string, value: Any) {
	builder: String_Builder;
	open_evidence(*builder, kind);
	append_evidence(*builder, value);
	assert(write_entire_file(tprint("%/%.txt", output, kind), *builder));
}

append_evidence :: (builder: *String_Builder, value: Any) {
	append(builder, "record\n");
	append_value(builder, ".", value);
	append(builder, "end\n");
}

append_value :: (builder: *String_Builder, row: string, value: Any) {
	mark := get_temporary_storage_mark();
	defer set_temporary_storage_mark(mark);

	if value.type.type == {
		case .STRUCT;
			print_to_builder(builder, "object\t%\n", row);
			info := value.type.(*Type_Info_Struct);
			for member: info.members {
				if member.offset_in_bytes >= 0 {
					assert(!contains(member.name, "/") && !contains(member.name, "~"));
					prefix := ifx row == "."
						then ""
						else row;
					append_value(builder, tprint("%/%", prefix, member.name), Any.{member.type, value.value_pointer.(*u8) + member.offset_in_bytes});
				}
			}

		case .ARRAY;
			print_to_builder(builder, "array\t%\n", row);
			info := value.type.(*Type_Info_Array);
			count := info.array_count;
			data := value.value_pointer.(*u8);
			if info.array_type != .FIXED {
				view := value.value_pointer.(*Array_View_64);
				count = view.count;
				data = view.data;
			}
			for index: 0..count - 1 {
				append_value(builder, tprint("%/%", row, index), Any.{info.element_type, data + index * info.element_type.runtime_size});
			}

		case .STRING;
			print_to_builder(builder, "string\t%\t\"", row);
			for value.value_pointer.(*string).* {
				if it == {
					case #char "\\"; append(builder, "\\\\");
					case #char "\""; append(builder, "\\\"");
					case #char "\t"; append(builder, "\\t");
					case #char "\r"; append(builder, "\\r");
					case #char "\n"; append(builder, "\\n");
					case;
						if it < 32 {
							hex :: "0123456789abcdef";
							append(builder, "\\u00");
							append(builder, hex[it >> 4]);
							append(builder, hex[it & 15]);
						} else {
							append(builder, it);
						}
				}
			}
			append(builder, "\"\n");

		case .INTEGER;
			print_to_builder(builder, "number\t%\t%\n", row, value);

		case .FLOAT;
			print_to_builder(builder, "number\t%\t%\n", row, formatFloat(value, trailing_width = 17, mode = .SHORTEST));

		case .BOOL;
			print_to_builder(builder, "bool\t%\t%\n", row, value);

		case .POINTER;
			data := value.value_pointer.(**void).*;
			if data {
				info := value.type.(*Type_Info_Pointer);
				append_value(builder, row, Any.{info.pointer_to, data});
			} else {
				print_to_builder(builder, "null\t%\n", row);
			}

		case;
			assert(false, "Unsupported evidence value at %: %", row, value.type.type);
	}
}

evidence_lines :: (stdout: string) -> []string {
	clean: String_Builder;
	init_string_builder(*clean);
	index := 0;
	while index < stdout.count {
		if stdout[index] == 27 && index + 1 < stdout.count && stdout[index + 1] == #char "[" {
			end := index + 2;
			while end < stdout.count && ((stdout[end] >= #char "0" && stdout[end] <= #char "9") || stdout[end] == #char ";") {
				end += 1;
			}
			if end < stdout.count && stdout[end] == #char "m" {
				index = end + 1;
				continue;
			}
		}

		append(*clean, stdout[index]);
		index += 1;
	}

	bytes := builder_to_string(*clean);
	lines: [..]string;
	while bytes {
		line, found := consume_next_line(*bytes);
		if found {
			array_add(*lines, line);
		}
	}

	return lines;
}

has_line :: (lines: []string, expected: string) -> bool {
	for lines {
		if it == expected {
			return true;
		}
	}


	return false;
}
