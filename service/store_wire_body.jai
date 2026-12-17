/*
Persisted bodies need one interpretation for both the producer and the reader.
Centralizing traversal here keeps field order, active arms, and value bounds from drifting across record types or across the two directions of the codec.

The codec walks schema descriptions under wire limits to read or write values.
It runs after envelope checks and before record-specific identity checks, so neither domain validation nor filesystem publication depends on parser layout.
*/

Wire_Text :: #import "Text_File_Handler";

STORE_WIRE_DEPTH_MAX :: 64;

// Selects the encoding and validation rules for a value in a stored record.
Store_Wire_Type :: enum {
	NULL;		// An absent value, with no payload.
	UNSIGNED;	// A canonical unsigned integer.
	SIGNED;		// A canonical signed integer.
	BOOLEAN;	// A canonical true or false value.
	FLOAT32;	// The exact bits of a 32-bit floating-point value.
	FLOAT64;	// The exact bits of a 64-bit floating-point value.
	BYTES;		// A length-delimited byte string.
	KEY;		// A content key.
	ENUM;		// An enumeration value.
	RECORD;		// A sequence of fields with a declared layout.
	VARIANT;	// A tagged case with its associated payload.
	ARRAY;		// A counted sequence of values.
}

// Describes the expected body layout so different record kinds can share encoder and decoder code.
Store_Wire_Schema :: struct {
	type:			Store_Wire_Type;
	nullable:		bool;
	unsigned_max:	u64 = U64_MAX;
	fields:			[]Store_Wire_Field;
	tags:			[]string;
	arms:			[]Store_Wire_Arm;
	element:		*Store_Wire_Schema;
}

// Describes one field's wire identity and accepted shape within a schema.
Store_Wire_Field :: struct {
	name:	string;
	schema:	*Store_Wire_Schema;
}

// Associates a tagged alternative with the schema needed to decode that variant.
Store_Wire_Arm :: struct {
	name:	string;
	fields:	[]Store_Wire_Field;
}

// Provides a common value representation for schema-driven encoding and decoding.
Store_Wire_Value :: struct {
	type:	Store_Wire_Type;
	number:	u64;
	bytes:	[]u8;
}

// Returns a decoded body with the backing needed to keep its values available.
Store_Wire_Decoded :: struct {
	values:		[]Store_Wire_Value;
	blob_key:	Digest_128;
	backing:	[]u8;
	allocator:	Allocator;
}

free_store_wire_decoded :: (decoded: *Store_Wire_Decoded) {
	free(decoded.values.data,, decoded.allocator);
	free(decoded.backing.data,, decoded.allocator);
	decoded.* = {};
}

decode_store_wire :: (
	input: string,
	kind: Store_Wire_Kind,
	schema: *Store_Wire_Schema,
	limits: Store_Wire_Limits = {},
	allocator: Allocator = context.allocator
) -> bool, Store_Wire_Decoded {
	ok, frame := store_wire_preflight(input, kind, limits);
	if !ok {
		return false, {};
	}


	measure := Wire_Body.{limits = limits, rows_left = frame.rows};
	if !read_wire_body(*measure, input, frame.body, schema) {
		return false, {};
	}


	budget := min(limits.decoded_bytes, limits.transaction_bytes - input.count.(u64));
	if measure.byte_count > budget || measure.value_count.(u64) > (budget - measure.byte_count) / size_of(Store_Wire_Value) {
		return false, {};
	}


	values_ok, values := try_output_array(allocator, measure.value_count, Store_Wire_Value);
	if !values_ok {
		return false, {};
	}


	bytes_ok, backing := try_output_array(allocator, measure.byte_count.(s64), u8);
	if !bytes_ok {
		free(values.data,, allocator);
		return false, {};
	}


	materialise := Wire_Body.{limits = limits, rows_left = frame.rows, values = values, backing = backing};
	if (
		!read_wire_body(*materialise, input, frame.body, schema)
		|| materialise.value_count != values.count
		|| materialise.byte_count != backing.count.(u64)
	) {
		free(values.data,, allocator);
		free(backing.data,, allocator);
		return false, {};
	}


	return true, {values = values, blob_key = frame.blob_key, backing = backing, allocator = allocator};
}

encode_store_wire :: (
	kind: Store_Wire_Kind,
	schema: *Store_Wire_Schema,
	values: []Store_Wire_Value,
	limits: Store_Wire_Limits = {},
	allocator: Allocator = context.allocator
) -> (ok: bool, text: string, blob_key: Digest_128) {
	fits, count := measure_store_wire(kind, schema, values, limits);
	if !fits {
		return false, "", {};
	}


	allocated, bytes := try_output_array(allocator, count.(s64), u8);
	if !allocated {
		return false, "", {};
	}


	write := Wire_Body.{limits = limits, values = values, output_limit = count, backing = bytes};
	if !write_wire_frame(*write, kind, schema) || write.output_count != count {
		free(bytes.data,, allocator);
		return false, "", {};
	}


	return true, xx bytes, digest_128(bytes);
}

#scope_module

measure_store_wire :: (kind: Store_Wire_Kind, schema: *Store_Wire_Schema, values: []Store_Wire_Value, limits: Store_Wire_Limits) -> bool, u64 {
	budget := min(limits.decoded_bytes, limits.transaction_bytes);
	if values.count <= 0 || values.count.(u64) > budget / size_of(Store_Wire_Value) {
		return false, 0;
	}


	backing_bytes := values.count.(u64) * size_of(Store_Wire_Value);
	for values {
		if it.bytes.count < 0 || it.bytes.count.(u64) > budget - backing_bytes {
			return false, 0;
		}


		backing_bytes += it.bytes.count.(u64);
	}


	output_limit := min(STORE_WIRE_MAX, limits.file_bytes, limits.transaction_bytes - backing_bytes);
	if kind == .DESCRIPTOR || kind == .HEAD || kind == .MANIFEST {
		output_limit = min(output_limit, limits.manifest_bytes);
	}

	measure := Wire_Body.{limits = limits, values = values, output_limit = output_limit};
	fits := write_wire_frame(*measure, kind, schema);
	return fits, measure.output_count;
}

#scope_file

// Carries body processing state shared across nested wire values.
Wire_Body :: struct {
	limits:			Store_Wire_Limits;
	reader:			Wire_Text.Text_File_Handler;
	rows_left:		s64;
	value_count:	s64;
	byte_count:		u64;
	values:			[]Store_Wire_Value;
	backing:		[]u8;
	written_rows:	u64;
	output_count:	u64;
	output_limit:	u64;
}

// Holds the continuation for one nesting level when walking a wire body.
Wire_Level :: struct {
	fields:		[]Store_Wire_Field;
	element:	*Store_Wire_Schema;
	count:		u64;
	next:		u64;
}

read_wire_body :: (body: *Wire_Body, input: string, text: string, schema: *Store_Wire_Schema) -> bool {
	body.reader.strip_comments_from_ends_of_lines = false;
	body.reader.auto_skip_blank_lines = false;
	Wire_Text.start_from_memory(*body.reader, "store", "store", input);
	defer Wire_Text.deinit(*body.reader);

	if body.reader.failed || body.reader.version != 1 {
		return false;
	}


	body.reader.file_data = text;
	return walk_wire_body(body, schema, READ = true) && !body.rows_left && !body.reader.file_data.count;
}

walk_wire_body :: (body: *Wire_Body, root: *Store_Wire_Schema, $READ: bool) -> bool {
	stack: [STORE_WIRE_DEPTH_MAX]Wire_Level = ---;
	depth := 0;
	schema := root;
	while true {
		if !schema || depth.(u64) >= min(body.limits.depth, STORE_WIRE_DEPTH_MAX) {
			return false;
		}


		level: Wire_Level;
		#if READ {
			ok, value := read_wire_value(body, schema, *level);
			if !ok {
				return false;
			}


			if body.values.count {
				if body.value_count >= body.values.count {
					return false;
				}


				body.values[body.value_count] = value;
			}


			body.value_count += 1;
		} else {
			if body.value_count >= body.values.count || !write_wire_value(body, schema, *level, body.values[body.value_count]) {
				return false;
			}


			body.value_count += 1;
		}


		if level.count {
			stack[depth] = level;
			depth += 1;
		}

		while depth && stack[depth - 1].next == stack[depth - 1].count {
			depth -= 1;
		}

		if !depth {
			return true;
		}


		parent := *stack[depth - 1];
		if parent.element {
			schema = parent.element;
		} else {
			field := parent.fields[parent.next];
			#if READ {
				if !wire_identifier(field.name) || !store_wire_prefixed(read_wire_row(body), "F ", field.name) {
					return false;
				}
			} else {
				if !wire_identifier(field.name) || !write_wire_row(body, "F", field.name) {
					return false;
				}
			}


			schema = field.schema;
		}


		parent.next += 1;
	}


	return false;
}

read_wire_row :: (body: *Wire_Body) -> string {
	if body.rows_left <= 0 {
		return "";
	}


	body.rows_left -= 1;
	line, found := Wire_Text.consume_next_line(*body.reader);
	return ifx found then line;
}

wire_token :: (text: *string) -> string {
	for text.* {
		if it == " " {
			token := wire_slice(text.*, 0, it_index);
			text.* = wire_slice(text.*, it_index + 1, text.count - it_index - 1);
			return token;
		}
	}


	last := text.*;
	text.* = "";
	return last;
}

wire_decimal :: (text: string, maximum: u64) -> bool, u64 {
	if !text.count || (text.count > 1 && text[0] == "0") {
		return false, 0;
	}


	value: u64;
	for text {
		if it < "0" || it > "9" {
			return false, 0;
		}


		digit := (it - #char "0").(u64);
		if digit > maximum || value > (maximum - digit) / 10 {
			return false, 0;
		}


		value = value * 10 + digit;
	}


	return true, value;
}

wire_nibble :: (byte: u8) -> s64 {
	if byte >= "0" && byte <= "9" {
		return byte - #char "0";
	}


	if byte >= "A" && byte <= "F" {
		return byte - #char "A" + 10;
	}


	return -1;
}

wire_identifier :: (text: string) -> bool {
	if !text.count {
		return false;
	}


	for text {
		if (
			it != "_" && !(it >= "A" && it <= "Z")
			&& !(it >= "a" && it <= "z")
			&& !(it_index && it >= "0" && it <= "9")
		) {
			return false;
		}
	}


	return true;
}

read_wire_value :: (body: *Wire_Body, schema: *Store_Wire_Schema, level: *Wire_Level) -> bool, Store_Wire_Value {
	line := read_wire_row(body);
	opcode := wire_token(*line);
	if opcode == "N" {
		return schema.nullable && !line.count, {type = .NULL};
	}


	value := Store_Wire_Value.{type = schema.type};
	if schema.type == {
		case .UNSIGNED;
			ok, number := wire_decimal(line, schema.unsigned_max);
			value.number = number;
			return opcode == "U" && ok, value;

		case .SIGNED;
			negative := line.count && line[0] == "-";
			if negative {
				line = wire_slice(line, 1, line.count - 1);
			}

			maximum := STORE_WIRE_MAX.(u64) + negative.(u64);
			ok, number := wire_decimal(line, maximum);
			value.number = ifx negative then ~number + 1 else number;
			return opcode == "S" && ok && (!negative || number != 0), value;

		case .BOOLEAN;
			value.number = (line == "1").(u64);
			return opcode == "T" && (line == "0" || line == "1"), value;

		case .FLOAT32; #through;
		case .FLOAT64;
			width := ifx schema.type == .FLOAT32 then 8 else 16;
			if opcode != "X" || line.count != width + 2 || wire_slice(line, 0, 2) != "0h" {
				return false, {};
			}


			for 2..line.count - 1 {
				nibble := wire_nibble(line[it]);
				if nibble < 0 {
					return false, {};
				}


				value.number = (value.number << 4) | nibble.(u64);
			}

			return true, value;

		case .BYTES; #through;
		case .KEY;
			if opcode != "B" {
				return false, {};
			}


			limit := body.limits.value_bytes;
			if schema.type == .KEY {
				limit = min(limit, body.limits.key_bytes);
			}

			ok, bytes := read_wire_bytes(body, line, limit);
			value.bytes = bytes;
			return ok, value;

		case .ENUM;
			if opcode == "E" && wire_identifier(line) {
				for schema.tags {
					if it == line {
						value.number = it_index.(u64);
						return true, value;
					}
				}
			}

		case .RECORD;
			if opcode == "R" {
				level.fields = schema.fields;
				return read_wire_count(body, line, level), value;
			}

		case .VARIANT;
			if opcode == "V" {
				arm := wire_token(*line);
				if wire_identifier(arm) {
					for schema.arms {
						if it.name == arm {
							level.fields = it.fields;
							value.number = it_index.(u64);
							return read_wire_count(body, line, level), value;
						}
					}
				}
			}

		case .ARRAY;
			if opcode == "A" && schema.element {
				level.element = schema.element;
				ok := read_wire_count(body, line, level);
				value.number = level.count;
				return ok, value;
			}
	}


	return false, {};
}

read_wire_count :: (body: *Wire_Body, text: string, level: *Wire_Level) -> bool {
	rows_per_child: u64 = xx (ifx level.element then 1 else 2);
	maximum := min(body.limits.elements, body.rows_left.(u64) / rows_per_child);
	ok, count := wire_decimal(text, maximum);
	level.count = count;
	return ok && (level.element != null || count == level.fields.count.(u64));
}

read_wire_bytes :: (body: *Wire_Body, line: string, limit: u64) -> bool, []u8 {
	budget := min(body.limits.decoded_bytes, STORE_WIRE_MAX);
	length_ok, length := wire_decimal(wire_token(*line), min(limit, budget - body.byte_count));
	chunks_ok, chunks := wire_decimal(line, body.rows_left.(u64));
	if !length_ok || !chunks_ok || chunks != length / 64 + (length % 64 != 0).(u64) {
		return false, [];
	}


	bytes: []u8;
	if body.values.count && length {
		if body.byte_count > body.backing.count.(u64) || length > body.backing.count.(u64) - body.byte_count {
			return false, [];
		}


		bytes = {data = body.backing.data + body.byte_count, count = length.(s64)};
	}


	remaining := length;
	while remaining {
		chunk_length := min(remaining, 64);
		row := read_wire_row(body);
		if row.count != 2 + 2 * chunk_length.(s64) || wire_slice(row, 0, 2) != "H " {
			return false, [];
		}


		for 0..chunk_length - 1 {
			high := wire_nibble(row[2 + 2 * it]);
			low := wire_nibble(row[3 + 2 * it]);
			if high < 0 || low < 0 {
				return false, [];
			}


			if bytes.count {
				bytes[length - remaining + it] = xx (high * 16 + low);
			}
		}


		remaining -= chunk_length;
	}


	body.byte_count += length;
	return true, bytes;
}

write_wire_frame :: (body: *Wire_Body, kind: Store_Wire_Kind, schema: *Store_Wire_Schema) -> bool {
	kind_name, schema_name := store_wire_names(kind);
	if (
		!kind_name.count
		|| !write_wire_line(body, "[1]")
		|| !write_wire_line(body, "JAI_CACHE_TEXT")
		|| !write_wire_line(body, "KIND", kind_name)
		|| !write_wire_line(body, "SCHEMA", schema_name)
		|| !write_wire_line(body, "BODY")
		|| !walk_wire_body(body, schema, READ = false)
		|| body.value_count != body.values.count
		|| !write_wire_line(body, "END")
	) {
		return false;
	}


	hex: [32]u8;
	if body.backing.count {
		prefix: []u8 = {data = body.backing.data, count = body.output_count.(s64)};
		digest := digest_128(prefix);
		write_wire_hex(digest.bytes, hex.data);
	}

	return write_wire_line(body, "HASH", {data = hex.data, count = hex.count});
}

write_wire_line :: (body: *Wire_Body, parts: ..string) -> bool {
	length := parts.count.(u64) - 1;
	for parts {
		if length > body.limits.line_bytes || it.count.(u64) > body.limits.line_bytes - length {
			return false;
		}


		length += it.count.(u64);
	}

	if length >= body.output_limit - body.output_count {
		return false;
	}


	if body.backing.count {
		destination := body.backing.data + body.output_count;
		for parts {
			if it_index {
				destination.* = " ";
				destination += 1;
			}

			memcpy(destination, it.data, it.count);
			destination += it.count;
		}

		destination.* = "\n";
	}

	body.output_count += length + 1;
	return true;
}

write_wire_row :: (body: *Wire_Body, parts: ..string) -> bool {
	if body.written_rows >= body.limits.records || !write_wire_line(body, ..parts) {
		return false;
	}


	body.written_rows += 1;
	return true;
}

wire_print_decimal :: (number: u64, digits: []u8, negative := false) -> string {
	start := digits.count;
	while true {
		start -= 1;
		digits[start] = xx (#char "0" + number % 10);
		number /= 10;
		if !number {
			break;
		}
	}

	if negative {
		start -= 1;
		digits[start] = "-";
	}

	return {data = digits.data + start, count = digits.count - start};
}

write_wire_hex :: (bytes: []u8, output: *u8) {
	for bytes {
		output[2 * it_index] = STORE_WIRE_HEX[it >> 4];
		output[2 * it_index + 1] = STORE_WIRE_HEX[it & 15];
	}
}

write_wire_value :: (body: *Wire_Body, schema: *Store_Wire_Schema, level: *Wire_Level, value: Store_Wire_Value) -> bool {
	if value.type != .BYTES && value.type != .KEY && value.bytes.count {
		return false;
	}


	if value.type == .NULL {
		return schema.nullable && !value.number && write_wire_row(body, "N");
	}


	if value.type != schema.type {
		return false;
	}


	digits: [21]u8 = ---;
	if schema.type == {
		case .UNSIGNED;
			return value.number <= schema.unsigned_max && write_wire_row(body, "U", wire_print_decimal(value.number, digits));

		case .SIGNED;
			negative := value.number > STORE_WIRE_MAX;
			magnitude := ifx negative
				then ~value.number + 1
				else value.number;
			return write_wire_row(body, "S", wire_print_decimal(magnitude, digits, negative));

		case .BOOLEAN;
			return value.number <= 1 && write_wire_row(body, "T", ifx value.number then "1" else "0");

		case .FLOAT32; #through;
		case .FLOAT64;
			if schema.type == .FLOAT32 && value.number > 0xFFFF_FFFF {
				return false;
			}


			width := ifx schema.type == .FLOAT32 then 8 else 16;
			digits[0] = "0";
			digits[1] = "h";
			for 0..width - 1 {
				digits[it + 2] = STORE_WIRE_HEX[(value.number >> (4 * (width - 1 - it))) & 15];
			}

			return write_wire_row(body, "X", {data = digits.data, count = width + 2});

		case .BYTES; #through;
		case .KEY;
			limit := body.limits.value_bytes;
			if schema.type == .KEY {
				limit = min(limit, body.limits.key_bytes);
			}

			return !value.number && value.bytes.count.(u64) <= limit && write_wire_bytes(body, value.bytes);

		case .ENUM;
			if value.number < schema.tags.count.(u64) {
				tag := schema.tags[value.number];
				return wire_identifier(tag) && write_wire_row(body, "E", tag);
			}

		case .RECORD;
			level.fields = schema.fields;
			level.count = schema.fields.count.(u64);
			return !value.number && level.count <= body.limits.elements && write_wire_row(body, "R", wire_print_decimal(level.count, digits));

		case .VARIANT;
			if value.number < schema.arms.count.(u64) {
				arm := schema.arms[value.number];
				level.fields = arm.fields;
				level.count = arm.fields.count.(u64);
				return wire_identifier(arm.name) && level.count <= body.limits.elements && write_wire_row(body, "V", arm.name, wire_print_decimal(level.count, digits));
			}

		case .ARRAY;
			level.element = schema.element;
			level.count = value.number;
			return level.element != null && level.count <= body.limits.elements && write_wire_row(body, "A", wire_print_decimal(level.count, digits));
	}


	return false;
}

write_wire_bytes :: (body: *Wire_Body, bytes: []u8) -> bool {
	length := bytes.count.(u64);
	chunks := length / 64 + (length % 64 != 0).(u64);
	length_digits: [20]u8 = ---;
	chunk_digits: [20]u8 = ---;
	if !write_wire_row(body, "B", wire_print_decimal(length, length_digits), wire_print_decimal(chunks, chunk_digits)) {
		return false;
	}


	hex: [128]u8 = ---;
	offset: s64;
	while offset < bytes.count {
		count := min(bytes.count - offset, 64);
		write_wire_hex({data = bytes.data + offset, count = count}, hex.data);
		if !write_wire_row(body, "H", {data = hex.data, count = 2 * count}) {
			return false;
		}


		offset += count;
	}


	return true;
}
