// Context registry (phase 3 step 5): the implemented schema tuple, the `jai-cache-syntax-context/1` descriptor and its admission, per CACHE_CONTRACTS.md "Syntax Context Registry and Adapter Bindings" and the milestone-2 `SchemaTuple` closure.
// Only the one tuple and producer this build implements are admitted; anything else rejects without a fallback.

SYNTAX_CONTEXT_SCHEMA	:: "jai-cache-syntax-context/1";
PARSE_PROFILE			:: "jai-cache-parse-profile/1";
DIAGNOSTIC_PROFILE		:: "jai-cache-diagnostic-profile/1";

// What the two profile identifiers resolve to in the descriptor's `parse_profile` and `diagnostic_profile` fields:
GRAMMAR_PROFILE	:: "jai-parser-grammar/1";
RECOVERY_POLICY	:: "jai-parser-recovery/1";
MESSAGE_POLICY	:: "jai-parser-messages/1";

PRESENTATION_LANGUAGE :: "en";

PRODUCER_NAMESPACE :: "jai-parser-service";

SYNTAX_CONTEXT_DESCRIPTOR :: "syntax-context-descriptor";

Path_Encoding :: enum u8 {
	WINDOWS_UTF16LE;
	POSIX_BYTES;
}

WINDOWS_UTF16LE	:: #run enum_names(Path_Encoding)[Path_Encoding.WINDOWS_UTF16LE.(s64)];
POSIX_BYTES		:: #run enum_names(Path_Encoding)[Path_Encoding.POSIX_BYTES.(s64)];

Schema_Tuple :: struct {
	token_tags:			string;
	source_tokens:		string;
	nodes:				string;
	recovery:			string;
	declaration_index:	string;
	diagnostics:		string;
	snapshot:			string;
	authored_edges:		string;
	syntax_adapter:		string;
	parse_profile:		string;
	diagnostic_profile:	string;
}

Path_Value :: struct {
	encoding: Path_Encoding;
	code_units: []u8;
}

Context_Paths :: struct {
	visible_filename: Path_Value;
	visible_directory: Path_Value;
	relative_base: Path_Value;
}

Admitted_Context :: struct {
	identity:	[]u8;
	descriptor:	[]u8;
	paths:		Context_Paths;
}

operator == :: (a: Schema_Tuple, b: Schema_Tuple) -> bool {
	return a.token_tags			== b.token_tags
		&& a.source_tokens		== b.source_tokens
		&& a.nodes				== b.nodes
		&& a.recovery			== b.recovery
		&& a.declaration_index	== b.declaration_index
		&& a.diagnostics		== b.diagnostics
		&& a.snapshot			== b.snapshot
		&& a.authored_edges		== b.authored_edges
		&& a.syntax_adapter		== b.syntax_adapter
		&& a.parse_profile		== b.parse_profile
		&& a.diagnostic_profile	== b.diagnostic_profile;
}

IMPLEMENTED_SCHEMA_TUPLE :: Schema_Tuple.{
	token_tags			= TOKEN_TAGS_SCHEMA,
	source_tokens		= SOURCE_TOKENS_SCHEMA,
	nodes				= AUTHORED_NODES_SCHEMA,
	recovery			= RECOVERY_SCHEMA,
	declaration_index	= DECLARATION_INDEX_SCHEMA,
	diagnostics			= SYNTAX_DIAGNOSTICS_SCHEMA,
	snapshot			= SYNTAX_SNAPSHOT_SCHEMA,
	authored_edges		= AUTHORED_EDGES_SCHEMA,
	syntax_adapter		= SYNTAX_ADAPTER_SCHEMA,
	parse_profile		= PARSE_PROFILE,
	diagnostic_profile	= DIAGNOSTIC_PROFILE
};

// `V(SchemaTuple)`: a record of the eleven identifiers in field order:
schema_tuple_value :: (tuple: Schema_Tuple) -> bool, []u8 {
	identifiers := string.[
		tuple.token_tags,
		tuple.source_tokens,
		tuple.nodes,
		tuple.recovery,
		tuple.declaration_index,
		tuple.diagnostics,
		tuple.snapshot,
		tuple.authored_edges,
		tuple.syntax_adapter,
		tuple.parse_profile,
		tuple.diagnostic_profile
	];

	fields: [11][]u8;
	for identifiers {
		ok, value := v_ascii(it);
		if !ok {
			return false, .[];
		}


		fields[it_index] = value;
	}


	return true, v_record(tuple_schema(), ..fields);
}

tuple_schema :: () -> []u8 {
	ok, schema := v_ascii(interface_schema("SchemaTuple"));
	assert(ok);
	return schema;
}

// `K("syntax-configuration", [V(Sequence(SchemaTuple), set)])` over a duplicate-free set of implemented tuples, in canonical byte order:
configuration_id :: (tuples: []Schema_Tuple) -> bool, []u8 {
	if !tuples.count {
		return false, .[];
	}


	values := NewArray(tuples.count, []u8,, temp);
	for tuples {
		if it != IMPLEMENTED_SCHEMA_TUPLE {
			return false, .[];
		}


		ok, value := schema_tuple_value(it);
		if !ok {
			return false, .[];
		}


		values[it_index] = value;
	}


	for i: 1..values.count - 1 {
		j := i;
		while j > 0 && compare_canonical(values[j - 1], values[j]) > 0 {
			values[j - 1], values[j] = values[j], values[j - 1];
			j -= 1;
		}
	}

	for 1..values.count - 1 {
		if bytes_equal(values[it - 1], values[it]) {
			return false, .[];
		}
	}


	return true, make_key("syntax-configuration", v_sequence(tuple_schema(), ..values));
}

// Exact UTF-16LE code units of a UTF-8 spelling; rejects invalid UTF-8, NUL and empty input:
windows_path_value :: (spelling: string) -> bool, Path_Value {
	if !spelling.count || !is_valid_utf8(xx spelling) {
		return false, .{};
	}


	allocator := context.allocator;
	if spelling.count > S64_MAX / 2 {
		return false, .{};
	}


	storage_ok, storage := try_output_array(allocator, spelling.count * 2, u8);
	if !storage_ok {
		return false, .{};
	}


	units: [..]u8;
	units.data = storage.data;
	units.allocated = storage.count;
	units.allocator = allocator;
	i := 0;
	while i < spelling.count {
		lead := spelling[i];
		length := ifx lead < 0x80
			then 1
			else ifx lead < 0xE0
				then 2
				else ifx lead < 0xF0
					then 3
					else 4;

		code: u32 = ifx length == 1
			then lead.(u32)
			else ifx length == 2
				then (lead & 0x1F).(u32)
				else ifx length == 3
					then (lead & 0x0F).(u32)
					else (lead & 0x07).(u32);

		for 1..length - 1 {
			code = (code << 6) | (spelling[i + it] & 0x3F).(u32);
		}

		if !code {
			array_free(units);
			return false, .{};
		}


		if code >= 0x10000 {
			code -= 0x10000;
			append_utf16_unit(*units, 0xD800 + (code >> 10));
			append_utf16_unit(*units, 0xDC00 + (code & 0x3FF));
		} else {
			append_utf16_unit(*units, code);
		}

		i += length;
	}

	return true, .{encoding = .WINDOWS_UTF16LE, code_units = units};
}

posix_path_value :: (bytes: string) -> bool, Path_Value {
	if !bytes.count || find_index_from_left(bytes, 0) >= 0 {
		return false, .{};
	}


	ok, copied := try_output_bytes(context.allocator, xx bytes);
	if !ok {
		return false, .{};
	}


	return true, .{encoding = .POSIX_BYTES, code_units = copied};
}

// `K("path", [encoding_tag, code_units])`:
path_key :: (path: Path_Value) -> []u8 {
	tag := ifx path.encoding == .WINDOWS_UTF16LE
		then WINDOWS_UTF16LE
		else POSIX_BYTES;
	return make_key("path", xx tag, path.code_units);
}

// The ten descriptor fields in schema order:
Syntax_Context_Field :: enum {
	producer;
	syntax_schemas;
	parser_parameters;
	parse_profile;
	diagnostic_profile;
	visible_filename;
	visible_directory;
	relative_base;
	resolver_binding;
	semantic_extension;
}

SYNTAX_CONTEXT_FIELDS :: #run enum_names(Syntax_Context_Field);

// `K("syntax-context-descriptor", [K(field_name, values)...])` for this build's producer and the occurrence's paths:
syntax_context_descriptor :: (paths: Context_Paths) -> bool, []u8 {
	if !valid_path(paths.visible_filename) || !valid_path(paths.visible_directory) || !valid_path(paths.relative_base) {
		return false, .[];
	}


	expected := expected_field_values();
	using Syntax_Context_Field;
	fields: [SYNTAX_CONTEXT_FIELDS.count][]u8;
	fields[xx producer]				= make_key(SYNTAX_CONTEXT_FIELDS[xx producer],				..expected.producer);
	fields[xx syntax_schemas]		= make_key(SYNTAX_CONTEXT_FIELDS[xx syntax_schemas],		..expected.syntax_schemas);
	fields[xx parser_parameters]	= make_key(SYNTAX_CONTEXT_FIELDS[xx parser_parameters],		..expected.parser_parameters);
	fields[xx parse_profile]		= make_key(SYNTAX_CONTEXT_FIELDS[xx parse_profile],			..expected.parse_profile);
	fields[xx diagnostic_profile]	= make_key(SYNTAX_CONTEXT_FIELDS[xx diagnostic_profile],	..expected.diagnostic_profile);
	fields[xx visible_filename]		= make_key(SYNTAX_CONTEXT_FIELDS[xx visible_filename],		path_key(paths.visible_filename));
	fields[xx visible_directory]	= make_key(SYNTAX_CONTEXT_FIELDS[xx visible_directory],		path_key(paths.visible_directory));
	fields[xx relative_base]		= make_key(SYNTAX_CONTEXT_FIELDS[xx relative_base],			path_key(paths.relative_base));
	fields[xx resolver_binding]		= make_key(SYNTAX_CONTEXT_FIELDS[xx resolver_binding],		make_key("NO_RESOLUTION"));
	fields[xx semantic_extension]	= make_key(SYNTAX_CONTEXT_FIELDS[xx semantic_extension],	make_key("UNSUPPORTED"));

	return true, make_key(SYNTAX_CONTEXT_DESCRIPTOR, ..fields);
}

// `ContextID = K("context", [context_schema_identifier, canonical_context_descriptor])`:
context_id :: (descriptor: []u8) -> []u8 {
	return make_key("context", xx SYNTAX_CONTEXT_SCHEMA, descriptor);
}

Context_Failure :: enum u8 {
	NONE;
	MALFORMED;
	FIELD_ORDER;
	UNSUPPORTED_PRODUCER;
	UNSUPPORTED_SCHEMAS;
	INVALID_BOOLEAN;
	UNSUPPORTED_PARAMETERS;
	UNSUPPORTED_PROFILE;
	INVALID_PATH;
	UNSUPPORTED_RESOLVER;
	UNSUPPORTED_SEMANTICS;
	IDENTITY_MISMATCH;
}

// Parses and validates a `ContextRegistration` against this build, then recomputes its identity; the result owns copies of both byte strings:
admit_context :: (identity: []u8, descriptor: []u8) -> Context_Failure, Admitted_Context {
	failure, result := validate_context_registration(identity, descriptor);
	if failure != .NONE {
		return failure, .{};
	}


	result.identity = array_copy(result.identity);
	result.descriptor = array_copy(result.descriptor);
	path_slots := (*Path_Value).[*result.paths.visible_filename, *result.paths.visible_directory, *result.paths.relative_base];
	for path_slots {
		it.code_units = array_copy(it.code_units);
	}

	return .NONE, result;
}

#scope_module

// An identity can agree with a descriptor that this build cannot reproduce.  Validate the
// descriptor against the local producer, options, and schema before accepting that identity.
validate_context_registration :: (identity: []u8, descriptor: []u8) -> Context_Failure, Admitted_Context {
	root_storage: [SYNTAX_CONTEXT_FIELDS.count][]u8;
	ok, root := parse_key_into(descriptor, root_storage);
	if !ok || root.tag.(string) != SYNTAX_CONTEXT_DESCRIPTOR || root.fields.count != SYNTAX_CONTEXT_FIELDS.count {
		return .MALFORMED, .{};
	}


	expected := expected_field_values();
	result: Admitted_Context;
	path_slots := (*Path_Value).[*result.paths.visible_filename, *result.paths.visible_directory, *result.paths.relative_base];
	field_storage: [8][]u8;
	for name: SYNTAX_CONTEXT_FIELDS {
		field_ok, field := parse_key_into(root.fields[it_index], field_storage);
		if !field_ok {
			return .MALFORMED, .{};
		}


		if field.tag.(string) != name {
			return .FIELD_ORDER, .{};
		}


		values := field.fields;
		if it_index.(Syntax_Context_Field) == {
			case .producer;
				if !values_equal(values, expected.producer) {
					return .UNSUPPORTED_PRODUCER, .{};
				}

			case .syntax_schemas;
				if !values_equal(values, expected.syntax_schemas) {
					return .UNSUPPORTED_SCHEMAS, .{};
				}

			case .parser_parameters;
				if values.count != expected.parser_parameters.count {
					return .MALFORMED, .{};
				}


				for values {
					if it.count != 1 || it[0] > 1 {
						return .INVALID_BOOLEAN, .{};
					}
				}

				if !values_equal(values, expected.parser_parameters) {
					return .UNSUPPORTED_PARAMETERS, .{};
				}

			case .parse_profile;
				if !values_equal(values, expected.parse_profile) {
					return .UNSUPPORTED_PROFILE, .{};
				}

			case .diagnostic_profile;
				if !values_equal(values, expected.diagnostic_profile) {
					return .UNSUPPORTED_PROFILE, .{};
				}

			case .visible_filename;		#through;
			case .visible_directory;	#through;
			case .relative_base;
				path_ok, path := parse_path_key(values);
				if !path_ok {
					return .INVALID_PATH, .{};
				}


				path_slots[it_index - Syntax_Context_Field.visible_filename.(s64)].* = path;

			case .resolver_binding;
				if values.count != 1 || !bytes_equal(values[0], EXPECTED_NO_RESOLUTION) {
					return .UNSUPPORTED_RESOLVER, .{};
				}

			case .semantic_extension;
				if values.count != 1 || !bytes_equal(values[0], EXPECTED_UNSUPPORTED_SEMANTICS) {
					return .UNSUPPORTED_SEMANTICS, .{};
				}
		}
	}

	identity_storage: [2][]u8;
	identity_ok, identity_key := parse_key_into(identity, identity_storage);
	if (!identity_ok
		|| identity_key.tag.(string) != "context"
		|| identity_key.fields.count != 2
		|| !bytes_equal(identity_key.fields[0], xx SYNTAX_CONTEXT_SCHEMA)
		|| !bytes_equal(identity_key.fields[1], descriptor)
	) {
		return .IDENTITY_MISMATCH, .{};
	}


	result.identity = identity;
	result.descriptor = descriptor;
	return .NONE, result;
}

#scope_export

// Parser, lexer and adapter source digests; called at compile time, including from a cross-compiling build's host:
build_source_digests :: () -> (parser_digest: [16]u8, lexer_digest: [16]u8, adapter_digest: [16]u8) {
	return
		source_digest(digest_source_paths("../", "parser", include_module = true)),
		source_digest(digest_source_paths("../", "lexer", include_module = false)),
		source_digest(digest_source_paths("", "adapter", include_module = true));
}

// Nonempty, NUL-free, and an even byte count for UTF-16LE:
path_is_valid :: (path: Path_Value) -> bool {
	return valid_path(path);
}

// UTF-8 spelling for the parser's filename; POSIX bytes are copied unchanged:
path_spelling :: (path: Path_Value) -> string {
	ok, spelling := try_path_spelling(path);
	assert(ok);
	return spelling;
}

try_path_spelling :: (path: Path_Value, allocator: Allocator = context.allocator) -> bool, string {
	if path.encoding == .POSIX_BYTES {
		ok, storage := try_output_bytes(allocator, path.code_units);
		return ok, xx storage;
	}


	units := path.code_units;
	if units.count < 0 || units.count > S64_MAX / 2 {
		return false, "";
	}


	ok, storage := try_output_array(allocator, units.count * 2, u8);
	if !ok {
		return false, "";
	}


	bytes: [..]u8;
	bytes.data = storage.data;
	bytes.allocated = storage.count;
	i := 0;
	while i + 1 < units.count {
		code := units[i].(u32) | (units[i + 1].(u32) << 8);
		i += 2;
		if code >= 0xD800 && code < 0xDC00 && i + 1 < units.count {
			low := units[i].(u32) | (units[i + 1].(u32) << 8);
			if low >= 0xDC00 && low < 0xE000 {
				code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00);
				i += 2;
			}
		}

		if code < 0x80 {
			array_add(*bytes, xx code);
		} else if code < 0x800 {
			array_add(*bytes, (0xC0 | (code >> 6)).(u8), (0x80 | (code & 0x3F)).(u8));
		} else if code < 0x10000 {
			array_add(*bytes, (0xE0 | (code >> 12)).(u8), (0x80 | ((code >> 6) & 0x3F)).(u8), (0x80 | (code & 0x3F)).(u8));
		} else {
			array_add(*bytes, (0xF0 | (code >> 18)).(u8), (0x80 | ((code >> 12) & 0x3F)).(u8), (0x80 | ((code >> 6) & 0x3F)).(u8), (0x80 | (code & 0x3F)).(u8));
		}
	}

	return true, xx bytes;
}

#scope_file

Expected_Values :: struct {
	producer:			[6][]u8;
	syntax_schemas:		[4][]u8;
	parser_parameters:	[5][]u8;
	parse_profile:		[2][]u8;
	diagnostic_profile:	[3][]u8;
}

append_utf16_unit :: (units: *[..]u8, unit: u32) {
	array_add(units, (unit & 0xFF).(u8));
	array_add(units, (unit >> 8).(u8));
}

valid_path :: (path: Path_Value) -> bool {
	units := path.code_units;
	if !units.count {
		return false;
	}


	if path.encoding == .POSIX_BYTES {
		for units {
			if !it {
				return false;
			}
		}


		return true;
	}


	if units.count % 2 {
		return false;
	}


	for i: 0..units.count / 2 - 1 {
		if !units[2 * i] && !units[2 * i + 1] {
			return false;
		}
	}


	return true;
}

parse_path_key :: (values: [][]u8) -> bool, Path_Value {
	if values.count != 1 {
		return false, .{};
	}


	storage: [2][]u8;
	ok, key := parse_key_into(values[0], storage);
	if !ok || key.tag.(string) != "path" || key.fields.count != 2 {
		return false, .{};
	}


	path: Path_Value;
	if key.fields[0].(string) == {
		case WINDOWS_UTF16LE;	path.encoding = .WINDOWS_UTF16LE;
		case POSIX_BYTES;		path.encoding = .POSIX_BYTES;

		case;					return false, .{};
	}


	path.code_units = key.fields[1];
	return valid_path(path), path;
}

values_equal :: (values: [][]u8, expected: [][]u8) -> bool {
	if values.count != expected.count {
		return false;
	}


	for values {
		if !bytes_equal(it, expected[it_index]) {
			return false;
		}
	}


	return true;
}

EXPECTED_COMPILER_SDK			:: #run make_key("compiler-sdk", COMPILER_VERSION.([]u8), COMPILER_LAYOUT_DIGEST_BYTES);
EXPECTED_SYNTAX_ADAPTER			:: #run syntax_adapter_descriptor();
EXPECTED_NO_RESOLUTION			:: #run make_key("NO_RESOLUTION");
EXPECTED_UNSUPPORTED_SEMANTICS	:: #run make_key("UNSUPPORTED");

expected_field_values :: () -> Expected_Values {
	result: Expected_Values;
	result.producer = .[
		xx PRODUCER_NAMESPACE,
		parser_build_digest,
		EXPECTED_COMPILER_SDK,
		lexer_build_digest,
		adapter_build_digest,
		EXPECTED_SYNTAX_ADAPTER
	];
	result.syntax_schemas = .[
		xx SOURCE_TOKENS_SCHEMA,
		xx AUTHORED_NODES_SCHEMA,
		xx RECOVERY_SCHEMA,
		xx DECLARATION_INDEX_SCHEMA
	];
	result.parser_parameters = .[
		boolean_byte(Parser.ENABLE_TRIVIA),
		boolean_byte(Parser.EVALUATE_STRING_ESCAPES),
		boolean_byte(Parser.INTERN_IDENTIFIERS),
		boolean_byte(Parser.USE_SIMD),
		boolean_byte(Parser.TRACK_AST_REUSE)
	];
	result.parse_profile = .[xx GRAMMAR_PROFILE, xx RECOVERY_POLICY];
	result.diagnostic_profile = .[xx SYNTAX_DIAGNOSTICS_SCHEMA, xx MESSAGE_POLICY, xx PRESENTATION_LANGUAGE];
	return result;
}

FALSE_BYTE :: u8.[0];
TRUE_BYTE :: u8.[1];

boolean_byte :: inline (value: bool) -> []u8 {
	return ifx value
		then TRUE_BYTE
		else FALSE_BYTE;
}

#assert Parser.ENABLE_TRIVIA "The full-featured syntax profile requires a trivia-enabled parser.";

// Classify sources at their load declarations so a separate filename list cannot drift.
// Sort independently of load order because digest input order is part of the build identity.
digest_source_paths :: (directory: string, group: string, include_module: bool) -> []string {
	module_path := tprint("%module.jai", directory);
	source, ok := read_entire_file(tprint("%%", #filepath, module_path));
	assert(ok, "Unable to read % for the build identity.", module_path);
	defer free(source.data);

	paths: [..]string;
	paths.allocator = temp;
	if include_module {
		array_add(*paths, module_path);
	}

	marker := tprint("// digest: %", group);
	for split(source, "\n",, temp) {
		line := trim(it, " \t\r");
		if !ends_with(line, marker) {
			continue;
		}


		parts := split(line, "\"",, temp);
		assert(parts.count == 3 && parts[0] == "#load " && parts[1].count && begins_with(parts[2], ";"), "Invalid digest marker in %: %", module_path, line);
		suffix := parts[2];
		assert(trim_left(slice(suffix, 1, suffix.count - 1), " \t\r") == marker, "Invalid digest marker in %: %", module_path, line);
		array_add(*paths, tprint("%%", directory, parts[1]));
	}

	assert(paths.count > include_module.(s64), "No % source loads found in %.", group, module_path);
	quick_sort(paths, compare_strings);
	return paths;
}

// Build identities: digests of the exact sources compiled into this build, taken at compile time:
source_digest :: (files: []string) -> [16]u8 {
	state: Digest_State;
	digest_begin(*state);
	for files {
		source, ok := read_entire_file(tprint("%1%2", #filepath, it));
		assert(ok, "Unable to read % for the build identity.", it);
		digest_absorb(*state, make_key("source-file", it.([]u8), source.([]u8)));
	}

	return digest_end(*state).bytes;
}

#if IS_CROSS_COMPILING {
	// A cross-target `#run` cannot call the target's file bindings; `#run,host` lambdas run outside this module's scope, so they import it:
	PARSER_BUILD_DIGEST_BYTES, LEXER_BUILD_DIGEST_BYTES, ADAPTER_BUILD_DIGEST_BYTES :: #run,host -> [16]u8, [16]u8, [16]u8 {
		#import "Jai_Parser/service";
		parser, lexer, adapter := build_source_digests();
		return parser, lexer, adapter;
	};
} else {
	PARSER_BUILD_DIGEST_BYTES, LEXER_BUILD_DIGEST_BYTES, ADAPTER_BUILD_DIGEST_BYTES :: #run build_source_digests();
}

// The compiler layouts the parser overlays, by name, size and member offsets:
COMPILER_LAYOUT_DIGEST_BYTES :: #run -> [16]u8 {
	builder: String_Builder;
	for Parser.TYPES {
		info := it.(*Type_Info_Struct);
		print(*builder, "% %\n", info.name, info.runtime_size);
		for member: info.members {
			print(*builder, "  % % %\n", member.name, member.offset_in_bytes, member.type.runtime_size);
		}
	}

	return digest_128(xx builder_to_string(*builder)).bytes;
};

COMPILER_VERSION :: #run compiler_get_version_info(null);

// File-scope storage, so the views in `expected_field_values` stay valid;
parser_build_digest		:= PARSER_BUILD_DIGEST_BYTES;
lexer_build_digest		:= LEXER_BUILD_DIGEST_BYTES;
adapter_build_digest	:= ADAPTER_BUILD_DIGEST_BYTES;
compiler_layout_digest	:= COMPILER_LAYOUT_DIGEST_BYTES;

#import "Compiler";
#import "File";
#import "Sort";
