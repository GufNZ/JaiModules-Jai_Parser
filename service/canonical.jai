/*
Cache identities must survive changes to compiler layout and process addresses.
Canonical encodings provide the byte-level equality contract instead of letting padding, pointers, or serialization choices become part of an identity.

Keys and values are encoded by kind and read through checked views.
These bytes feed the digest and store layers; those layers do not get to redefine equality.
*/

// Canonical B/K/V encodings from CACHE_CONTRACTS.md ("Canonical Identity and Payload Refinement", milestone 2 "Canonical Values").
// These bytes are equality and digest inputs; they never depend on Jai struct layout, padding or pointers.

KEY_MAGIC				:: "jai-cache-key";
KEY_SCHEMA_VERSION		:u32: 1;

// Logical record schemas can evolve without changing the binary key framing, and vice versa.
INTERFACE_SCHEMA_PREFIX	:: #run sprint("%/", INTERFACE_VERSION);

UPPERCASE_HEX_DIGITS :: "0123456789ABCDEF";

append_bytes :: (bytes: *[..]u8, data: []u8) {
	old_count := bytes.count;
	array_resize(bytes, old_count + data.count, initialize = false);
	memcpy(bytes.data + old_count, data.data, data.count);
}

append_u32_le :: (bytes: *[..]u8, value: u32) {
	for 0..3 {
		array_add(bytes, xx ((value >> (8 * it)) & 0xFF));
	}
}

append_u64_le :: (bytes: *[..]u8, value: u64) {
	for 0..7 {
		array_add(bytes, xx ((value >> (8 * it)) & 0xFF));
	}
}

// Lengths keep different field boundaries from producing the same key bytes.
append_framed :: (bytes: *[..]u8, value: []u8) {
	append_u64_le(bytes, xx value.count);
	append_bytes(bytes, value);
}

epoch_bytes_le :: (value: u64) -> [8]u8 {
	result: [8]u8;
	for * result {
		it.* = xx ((value >> (8 * it_index)) & 0xFF);
	}

	return result;
}

little_endian :: (value: u64, width: s64) -> []u8 {
	assert(width >= 1 && width <= 8);
	encoded := epoch_bytes_le(value);
	ok, result := try_output_bytes(context.allocator, ([]u8).{data = encoded.data, count = width});
	return ifx ok then result;
}

// K(tag, fields): B("jai-cache-key"), u32 LE key-schema version, B(tag), u64 LE field count, then B(field) for each field.
make_key :: (tag: string, fields: .. []u8) -> []u8 {
	ok, key := try_output_key(context.allocator, tag, ..fields);
	return ifx ok then key;
}

append_uppercase_hex :: (builder: *String_Builder, bytes: []u8) {
	for bytes {
		append(builder, UPPERCASE_HEX_DIGITS[it >> 4]);
		append(builder, UPPERCASE_HEX_DIGITS[it & 0xF]);
	}
}

is_canonical_ascii :: (text: string) -> bool {
	if !text.count {
		return false;
	}


	for text {
		if it < 0x21 || it > 0x7E {
			return false;
		}
	}


	return true;
}

interface_schema :: (type_name: string) -> string {
	ok, name := try_host_join(context.allocator, INTERFACE_SCHEMA_PREFIX, "", type_name);
	return ifx ok then name;
}

v_bytes :: (value: []u8) -> []u8 {
	return make_key("bytes", value);
}

v_ascii :: (text: string) -> bool, []u8 {
	if !is_canonical_ascii(text) {
		return false, [];
	}


	ok, value := try_output_key(context.allocator, "ascii", text.([]u8));
	return ok, value;
}

v_bool :: (value: bool) -> []u8 {
	byte: [1]u8 = [xx value];
	return make_key("bool", byte);
}

v_u8 :: (value: u8) -> []u8 {
	return numeric_value("u8", value, 1);
}

v_u16 :: (value: u16) -> []u8 {
	return numeric_value("u16", value, 2);
}

v_u32 :: (value: u32) -> []u8 {
	return numeric_value("u32", value, 4);
}

v_u64 :: (value: u64) -> []u8 {
	return numeric_value("u64", value, 8);
}

v_s32 :: (value: s32) -> []u8 {
	bits := (*value).(*u32).*;
	return numeric_value("s32", bits, 4);
}

v_s64 :: (value: s64) -> []u8 {
	bits := (*value).(*u64).*;
	return numeric_value("s64", bits, 8);
}

v_float64_bits :: (value: float64) -> []u8 {
	bits := (*value).(*u64).*;
	return numeric_value("float64-bits", bits, 8);
}

v_enum :: (schema: []u8, tag: string) -> []u8 {
	return make_key("enum", schema, xx tag);
}

#scope_file
numeric_value :: (tag: string, bits: u64, width: s64) -> []u8 {
	encoded := epoch_bytes_le(bits);
	return make_key(tag, ([]u8).{data = encoded.data, count = width});
}
#scope_export

// Couples canonical key bytes with their digest for identity comparisons.
Key_View :: struct {
	tag:	[]u8;
	fields:	[..][]u8;
}

v_record :: (schema: []u8, fields: .. []u8) -> []u8 {
	ok, key := try_output_key_parts(context.allocator, "record", [schema], fields);
	return ifx ok then key;
}

v_variant :: (schema: []u8, arm: string, fields: .. []u8) -> []u8 {
	ok, key := try_output_key_parts(context.allocator, "variant", [schema, xx arm], fields);
	return ifx ok then key;
}

v_null :: () -> []u8 {
	return make_key("null");
}

v_sequence :: (element_schema: []u8, elements: .. []u8) -> []u8 {
	ok, key := try_output_key_parts(context.allocator, "sequence", [element_schema], elements);
	return ifx ok then key;
}

// Canonical set order: unsigned byte comparison, shorter prefix first.
compare_canonical :: (a: []u8, b: []u8) -> s64 {
	common := min(a.count, b.count);
	for 0..common - 1 {
		if a[it] != b[it] {
			return ifx a[it] < b[it]
				then -1
				else 1;
		}
	}

	return ifx a.count == b.count
		then 0
		else ifx a.count < b.count
			then -1
			else 1;
}

bytes_equal :: (a: []u8, b: []u8) -> bool {
	return a.count == b.count && (!a.count || memcmp(a.data, b.data, a.count) == 0);
}

#scope_module

// Exposes a key's canonical bytes without implying that the caller owns their backing.
Borrowed_Key_View :: struct {
	tag:	[]u8;
	fields:	[][]u8;
}

#scope_file

read_key_u64 :: (bytes: []u8, cursor: *s64) -> bool, u64 {
	if bytes.count - cursor.* < 8 {
		return false, 0;
	}


	value: u64;
	for 0..7 {
		value |= (bytes[cursor.* + it].(u64)) << (8 * it);
	}

	cursor.* += 8;
	return true, value;
}

read_key_framed :: (bytes: []u8, cursor: *s64) -> bool, []u8 {
	ok, length := read_key_u64(bytes, cursor);
	// Check the unsigned length before narrowing it or adding it to the cursor.
	if !ok || length > xx (bytes.count - cursor.*) {
		return false, [];
	}


	view: []u8 = {count = xx length, data = bytes.data + cursor.*};
	cursor.* += xx length;
	return true, view;
}

read_key_header :: (bytes: []u8, maximum_fields: u64) -> bool, []u8, u64, s64 {
	cursor: s64;
	magic_ok, magic := read_key_framed(bytes, *cursor);
	if !magic_ok || !bytes_equal(magic, xx KEY_MAGIC) || bytes.count - cursor < 4 {
		return false, [], 0, 0;
	}


	version: u32;
	for 0..3 {
		version |= (bytes[cursor + it].(u32)) << (8 * it);
	}

	cursor += 4;
	if version != KEY_SCHEMA_VERSION {
		return false, [], 0, 0;
	}


	tag_ok, tag := read_key_framed(bytes, *cursor);
	count_ok, field_count := read_key_u64(bytes, *cursor);
	// Each field needs at least its 8-byte length prefix, which bounds the count before allocating.
	if !tag_ok || !count_ok || field_count > maximum_fields || field_count > xx ((bytes.count - cursor) / 8) {
		return false, [], 0, 0;
	}


	return true, tag, field_count, cursor;
}

#scope_export

// Bounded K decoder: views borrow `bytes`; rejects bad framing, version, counts above `maximum_fields` and trailing bytes.
// Accepting a valid prefix would let different byte strings decode as the same key.
parse_key :: (bytes: []u8, maximum_fields: u64) -> bool, Key_View {
	result: Key_View;
	header_ok, tag, field_count, cursor := read_key_header(bytes, maximum_fields);
	if !header_ok {
		return false, result;
	}


	result.tag = tag;
	allocator := context.allocator;
	ok, fields := try_output_array(allocator, xx field_count, []u8);
	if !ok {
		return false, {};
	}


	result.fields.data = fields.data;
	result.fields.allocated = fields.count;
	result.fields.allocator = allocator;
	for 1..field_count {
		field_ok, field := read_key_framed(bytes, *cursor);
		if !field_ok {
			array_free(result.fields);
			return false, {};
		}


		array_add(*result.fields, field);
	}

	if cursor != bytes.count {
		array_free(result.fields);
		return false, {};
	}


	return true, result;
}

#scope_module

parse_key_into :: (bytes: []u8, storage: [][]u8) -> bool, Borrowed_Key_View {
	if storage.count < 0 {
		return false, {};
	}


	header_ok, tag, field_count, cursor := read_key_header(bytes, xx storage.count);
	if !header_ok {
		return false, {};
	}


	fields := storage;
	fields.count = xx field_count;
	for * fields {
		field_ok, field := read_key_framed(bytes, *cursor);
		if !field_ok {
			return false, {};
		}


		it.* = field;
	}

	if cursor != bytes.count {
		return false, {};
	}


	return true, {tag = tag, fields = fields};
}
