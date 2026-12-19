/*
The same source bytes are not enough to justify reuse: parser options, producer identity, schemas, and source context can change what a snapshot means.
Admission makes those assumptions explicit before any artifact is selected.

This registry describes the tuple the build actually implements and validates requests against it.
Unsupported combinations fail closed rather than silently using an approximation that could make an incompatible snapshot look valid.
*/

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

// Identifies how path bytes must be interpreted when validating and canonicalizing context.
Path_Encoding :: enum u8 {
	WINDOWS_UTF16LE;	// Windows path code units encoded as little-endian UTF-16.
	POSIX_BYTES;		// POSIX path bytes without Unicode normalisation.
}

WINDOWS_UTF16LE	:: #run enum_names(Path_Encoding)[Path_Encoding.WINDOWS_UTF16LE.(s64)];
POSIX_BYTES		:: #run enum_names(Path_Encoding)[Path_Encoding.POSIX_BYTES.(s64)];

// Groups the schema revisions that determine compatibility of a context and its observations.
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

// Carries path bytes with the encoding needed to interpret them without guessing from the host.
Path_Value :: struct {
	encoding: Path_Encoding;
	code_units: []u8;
}

// Groups the path settings admitted together as part of a syntax context.
Context_Paths :: struct {
	visible_filename: Path_Value;
	visible_directory: Path_Value;
	relative_base: Path_Value;
}

// Keeps the validated descriptor, identity, and paths together after admission.
// Consumers need the path context to interpret source and the identity evidence to decide reuse; keeping only one would either lose meaning or require reconstructing admission later.
Admitted_Context :: struct {
	identity:	[]u8;
	descriptor:	[]u8;
	paths:		Context_Paths;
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

// The ten descriptor fields in schema order:
// Gives context settings stable field identifiers for validation and key construction.
Syntax_Context_Field :: enum {
	producer;			// Identifies the implementation that produced the descriptor.
	syntax_schemas;		// Records the supported syntax record versions.
	parser_parameters;	// Identifies compile-time parser configuration.
	parse_profile;		// Selects the parsing behaviour represented by the descriptor.
	diagnostic_profile; // Selects the interpretation of published diagnostics.
	visible_filename;	// Names the file as seen by the parser.
	visible_directory;	// Names the directory as seen by the parser.
	relative_base;		// Provides the base for relative references.
	resolver_binding;	// Identifies the resolver binding, when present.
	semantic_extension; // Carries the descriptor's semantic extension field.
}

SYNTAX_CONTEXT_FIELDS :: #run enum_names(Syntax_Context_Field);

// Identifies why a supplied context could not be admitted.
Context_Failure :: enum u8 {
	NONE;					// The syntax context satisfies the supported contract.
	MALFORMED;				// The input is not a structurally valid context record.
	FIELD_ORDER;			// Context fields are not in canonical order.
	UNSUPPORTED_PRODUCER;	// The parser producer identity is not supported.
	UNSUPPORTED_SCHEMAS;	// The context requests an unsupported schema tuple.
	INVALID_BOOLEAN;		// A boolean field has a non-canonical value.
	UNSUPPORTED_PARAMETERS;	// The parser parameters are not supported.
	UNSUPPORTED_PROFILE;	// The context requests an unrecognised parser profile.
	INVALID_PATH;			// A path violates its encoding or structural constraints.
	UNSUPPORTED_RESOLVER;	// The requested source resolver is not supported.
	UNSUPPORTED_SEMANTICS;	// The requested semantic settings are not supported.
	IDENTITY_MISMATCH;		// The supplied identity does not match the canonical context.
	RESOURCE_EXHAUSTED;		// Resources for decoding or retaining the context were unavailable.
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

	allocator := context.allocator;
	fields: [12][]u8;
	fields[0] = tuple_schema();
	defer {
		for fields {
			if it.data {
				free(it.data,, allocator);
			}
		}
	}

	if !fields[0].count {
		return false, [];
	}


	for identifiers {
		ok, value := v_ascii(it);
		if !ok {
			return false, [];
		}


		fields[it_index + 1] = value;
	}


	ok, record := try_output_key(allocator, "record", ..fields);
	return ok, record;
}

tuple_schema :: () -> []u8 {
	SCHEMA_NAME :: #run interface_schema("SchemaTuple");
	ok, schema := v_ascii(SCHEMA_NAME);
	return ifx ok then schema;
}

// `K("syntax-configuration", [V(Sequence(SchemaTuple), set)])` over a duplicate-free set of implemented tuples, in canonical byte order:
configuration_id :: (tuples: []Schema_Tuple) -> bool, []u8 {
	CANONICAL :: #run -> []u8 {
		tuple_ok, tuple := schema_tuple_value(IMPLEMENTED_SCHEMA_TUPLE);
		assert(tuple_ok);
		defer free(tuple.data);

		schema := tuple_schema();
		assert(!!schema.count);
		defer free(schema.data);

		sequence := make_key("sequence", schema, tuple);
		assert(!!sequence.count);
		defer free(sequence.data);

		return make_key("syntax-configuration", sequence);
	};

	if tuples.count != 1 || tuples[0] != IMPLEMENTED_SCHEMA_TUPLE {
		return false, [];
	}


	ok, configuration := try_output_bytes(context.allocator, CANONICAL);
	return ok, configuration;
}

// Exact UTF-16LE code units of a UTF-8 spelling; rejects invalid UTF-8, NUL and empty input:
windows_path_value :: (spelling: string) -> bool, Path_Value {
	if !spelling.count || !is_valid_utf8(xx spelling) {
		return false, {};
	}


	allocator := context.allocator;
	if spelling.count > S64_MAX / 2 {
		return false, {};
	}


	storage_ok, storage := try_output_array(allocator, spelling.count * 2, u8);
	if !storage_ok {
		return false, {};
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
			return false, {};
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

	return true, {encoding = .WINDOWS_UTF16LE, code_units = units};
}

posix_path_value :: (bytes: string) -> bool, Path_Value {
	if !bytes.count || find_index_from_left(bytes, 0) >= 0 {
		return false, {};
	}


	ok, copied := try_output_bytes(context.allocator, xx bytes);
	if !ok {
		return false, {};
	}


	return true, {encoding = .POSIX_BYTES, code_units = copied};
}

// `K("path", [encoding_tag, code_units])`:
path_key :: (path: Path_Value) -> []u8 {
	tag := ifx path.encoding == .WINDOWS_UTF16LE
		then WINDOWS_UTF16LE
		else POSIX_BYTES;
	ok, key := try_output_key(context.allocator, "path", xx tag, path.code_units);
	return ifx ok then key;
}

// `K("syntax-context-descriptor", [K(field_name, values)...])` for this build's producer and the occurrence's paths:
syntax_context_descriptor :: (paths: Context_Paths) -> bool, []u8 {
	if !valid_path(paths.visible_filename) || !valid_path(paths.visible_directory) || !valid_path(paths.relative_base) {
		return false, [];
	}


	expected := expected_field_values();
	using Syntax_Context_Field;
	values: [SYNTAX_CONTEXT_FIELDS.count][][]u8;
	values[xx producer] = expected.producer;
	values[xx syntax_schemas] = expected.syntax_schemas;
	values[xx parser_parameters] = expected.parser_parameters;
	values[xx parse_profile] = expected.parse_profile;
	values[xx diagnostic_profile] = expected.diagnostic_profile;
	nested_tags: [SYNTAX_CONTEXT_FIELDS.count]string;
	nested_fields: [SYNTAX_CONTEXT_FIELDS.count][][]u8;
	path_values: [3][2][]u8;
	path_fields := Path_Value.[paths.visible_filename, paths.visible_directory, paths.relative_base];
	for path_fields {
		slot := visible_filename.(s64) + it_index;
		encoding := ifx it.encoding == .WINDOWS_UTF16LE then WINDOWS_UTF16LE else POSIX_BYTES;
		path_values[it_index] = [xx encoding, it.code_units];
		nested_tags[slot] = "path";
		nested_fields[slot] = path_values[it_index];
	}
	nested_tags[xx resolver_binding] = "NO_RESOLUTION";
	nested_tags[xx semantic_extension] = "UNSUPPORTED";
	nested_sizes: [SYNTAX_CONTEXT_FIELDS.count]s64;
	field_sizes: [SYNTAX_CONTEXT_FIELDS.count]s64;
	count := measure_key(SYNTAX_CONTEXT_DESCRIPTOR, []);
	for SYNTAX_CONTEXT_FIELDS {
		field_size := measure_key(it, values[it_index]);
		if nested_tags[it_index].count {
			nested_sizes[it_index] = measure_key(nested_tags[it_index], nested_fields[it_index]);
			if !measure_key_field(*field_size, nested_sizes[it_index]) {
				return false, [];
			}
		}

		if !measure_key_field(*count, field_size) {
			return false, [];
		}


		field_sizes[it_index] = field_size;
	}
	ok, descriptor := try_output_array(context.allocator, count, u8);
	if !ok {
		return false, [];
	}


	encoded: [..]u8;
	encoded.data = descriptor.data;
	encoded.allocated = descriptor.count;
	append_key_header(*encoded, SYNTAX_CONTEXT_DESCRIPTOR, SYNTAX_CONTEXT_FIELDS.count);
	for SYNTAX_CONTEXT_FIELDS {
		append_u64_le(*encoded, xx field_sizes[it_index]);
		if nested_sizes[it_index] {
			append_key_header(*encoded, it, 1);
			append_u64_le(*encoded, xx nested_sizes[it_index]);
			append_key_header(*encoded, nested_tags[it_index], nested_fields[it_index].count);
			for value: nested_fields[it_index] {
				append_framed(*encoded, value);
			}
		} else {
			append_key_header(*encoded, it, values[it_index].count);
			for value: values[it_index] {
				append_framed(*encoded, value);
			}
		}
	}
	assert(encoded.count == descriptor.count);
	return true, descriptor;
}

// `ContextID = K("context", [context_schema_identifier, canonical_context_descriptor])`:
context_id :: (descriptor: []u8) -> []u8 {
	return make_key("context", xx SYNTAX_CONTEXT_SCHEMA, descriptor);
}

#if TEST_HOOKS {
	test_set_alternate_parser_producer :: (enabled: bool) {
		parser_build_digest = PARSER_BUILD_DIGEST_BYTES;
		if enabled {
			parser_build_digest[0] ^= 0xFF;
		}
	}
}

// Parses and validates a `ContextRegistration` against this build, then recomputes its identity; the result owns copies of both byte strings:
admit_context :: (identity: []u8, descriptor: []u8) -> Context_Failure, Admitted_Context {
	failure, result := validate_context_registration(identity, descriptor);
	if failure != .NONE {
		return failure, {};
	}


	allocator := context.allocator;
	slots := (*[]u8).[
		*result.identity,
		*result.descriptor,
		*result.paths.visible_filename.code_units,
		*result.paths.visible_directory.code_units,
		*result.paths.relative_base.code_units,
	];
	for slots {
		ok, copied := try_output_bytes(allocator, it.*);
		if !ok {
			for 0..it_index - 1 {
				free(slots[it].*.data,, allocator);
			}

			return .RESOURCE_EXHAUSTED, {};
		}


		it.* = copied;
	}


	return .NONE, result;
}

#scope_module

// An identity can agree with a descriptor that this build cannot reproduce.  Validate the
// descriptor against the local producer, options, and schema before accepting that identity.
validate_context_registration :: (identity: []u8, descriptor: []u8, $allow_other_build := false) -> Context_Failure, Admitted_Context {
	root_storage: [SYNTAX_CONTEXT_FIELDS.count][]u8;
	ok, root := parse_key_into(descriptor, root_storage);
	if !ok || root.tag.(string) != SYNTAX_CONTEXT_DESCRIPTOR || root.fields.count != SYNTAX_CONTEXT_FIELDS.count {
		return .MALFORMED, {};
	}


	expected := expected_field_values();
	result: Admitted_Context;
	path_slots := (*Path_Value).[*result.paths.visible_filename, *result.paths.visible_directory, *result.paths.relative_base];
	field_storage: [8][]u8;
	for name: SYNTAX_CONTEXT_FIELDS {
		field_ok, field := parse_key_into(root.fields[it_index], field_storage);
		if !field_ok {
			return .MALFORMED, {};
		}


		if field.tag.(string) != name {
			return .FIELD_ORDER, {};
		}


		values := field.fields;
		if it_index.(Syntax_Context_Field) == {
			case .producer;
				#if allow_other_build {
					if (values.count != expected.producer.count
						|| !bytes_equal(values[0], expected.producer[0])
						|| values[1].count != expected.producer[1].count
						|| !bytes_equal(values[2], expected.producer[2])
						|| values[3].count != expected.producer[3].count
						|| values[4].count != expected.producer[4].count
						|| !bytes_equal(values[5], expected.producer[5])
					) {
						return .UNSUPPORTED_PRODUCER, {};
					}
				} else {
					if !values_equal(values, expected.producer) {
						return .UNSUPPORTED_PRODUCER, {};
					}
				}

			case .syntax_schemas;
				if !values_equal(values, expected.syntax_schemas) {
					return .UNSUPPORTED_SCHEMAS, {};
				}

			case .parser_parameters;
				if values.count != expected.parser_parameters.count {
					return .MALFORMED, {};
				}


				for values {
					if it.count != 1 || it[0] > 1 {
						return .INVALID_BOOLEAN, {};
					}
				}

				if !values_equal(values, expected.parser_parameters) {
					return .UNSUPPORTED_PARAMETERS, {};
				}

			case .parse_profile;
				if !values_equal(values, expected.parse_profile) {
					return .UNSUPPORTED_PROFILE, {};
				}

			case .diagnostic_profile;
				if !values_equal(values, expected.diagnostic_profile) {
					return .UNSUPPORTED_PROFILE, {};
				}

			case .visible_filename;		#through;
			case .visible_directory;	#through;
			case .relative_base;
				path_ok, path := parse_path_key(values);
				if !path_ok {
					return .INVALID_PATH, {};
				}


				path_slots[it_index - Syntax_Context_Field.visible_filename.(s64)].* = path;

			case .resolver_binding;
				if values.count != 1 || !bytes_equal(values[0], EXPECTED_NO_RESOLUTION) {
					return .UNSUPPORTED_RESOLVER, {};
				}

			case .semantic_extension;
				if values.count != 1 || !bytes_equal(values[0], EXPECTED_UNSUPPORTED_SEMANTICS) {
					return .UNSUPPORTED_SEMANTICS, {};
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
		return .IDENTITY_MISMATCH, {};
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


	count: s64;
	measure_or_write_utf8(units, *count, null);
	ok, storage := try_output_array(allocator, count, u8);
	if !ok {
		return false, "";
	}


	bytes: [..]u8;
	bytes.data = storage.data;
	bytes.allocated = storage.count;
	measure_or_write_utf8(units, null, *bytes);
	assert(bytes.count == count);
	return true, xx bytes;
}

#scope_module
registered_syntax_adapter :: () -> []u8 {
	return EXPECTED_SYNTAX_ADAPTER;
}

#scope_file

#import "Compiler";
#import "File";
#import "Sort";

// Collects the supported values against which context admission validates inputs.
Expected_Values :: struct {
	producer:			[6][]u8;
	syntax_schemas:		[4][]u8;
	parser_parameters:	[5][]u8;
	parse_profile:		[2][]u8;
	diagnostic_profile:	[3][]u8;
}

EXPECTED_COMPILER_SDK			:: #run make_key("compiler-sdk", COMPILER_VERSION.([]u8), COMPILER_LAYOUT_DIGEST_BYTES);
EXPECTED_SYNTAX_ADAPTER			:: #run syntax_adapter_descriptor();
EXPECTED_NO_RESOLUTION			:: #run make_key("NO_RESOLUTION");
EXPECTED_UNSUPPORTED_SEMANTICS	:: #run make_key("UNSUPPORTED");

FALSE_BYTE :: u8.[0];
TRUE_BYTE :: u8.[1];

boolean_byte :: inline (value: bool) -> []u8 {
	return ifx value
		then TRUE_BYTE
		else FALSE_BYTE;
}

#assert Parser.ENABLE_TRIVIA "The full-featured syntax profile requires a trivia-enabled parser.";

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

measure_or_write_utf8 :: (units: []u8, count: *s64, bytes: *[..]u8) {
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

		if count {
			count.* += ifx code < 0x80
				then 1
				else ifx code < 0x800
					then 2
					else ifx code < 0x10000
						then 3
						else 4;
		} else if code < 0x80 {
			array_add(bytes, xx code);
		} else if code < 0x800 {
			array_add(bytes, (0xC0 | (code >> 6)).(u8), (0x80 | (code & 0x3F)).(u8));
		} else if code < 0x10000 {
			array_add(bytes, (0xE0 | (code >> 12)).(u8), (0x80 | ((code >> 6) & 0x3F)).(u8), (0x80 | (code & 0x3F)).(u8));
		} else {
			array_add(bytes, (0xF0 | (code >> 18)).(u8), (0x80 | ((code >> 12) & 0x3F)).(u8), (0x80 | ((code >> 6) & 0x3F)).(u8), (0x80 | (code & 0x3F)).(u8));
		}
	}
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
		return false, {};
	}


	storage: [2][]u8;
	ok, key := parse_key_into(values[0], storage);
	if !ok || key.tag.(string) != "path" || key.fields.count != 2 {
		return false, {};
	}


	path: Path_Value;
	if key.fields[0].(string) == {
		case WINDOWS_UTF16LE;	path.encoding = .WINDOWS_UTF16LE;
		case POSIX_BYTES;		path.encoding = .POSIX_BYTES;

		case;					return false, {};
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

expected_field_values :: () -> Expected_Values {
	result: Expected_Values;
	result.producer = [
		xx PRODUCER_NAMESPACE,
		parser_build_digest,
		EXPECTED_COMPILER_SDK,
		lexer_build_digest,
		adapter_build_digest,
		EXPECTED_SYNTAX_ADAPTER
	];
	result.syntax_schemas = [
		xx SOURCE_TOKENS_SCHEMA,
		xx AUTHORED_NODES_SCHEMA,
		xx RECOVERY_SCHEMA,
		xx DECLARATION_INDEX_SCHEMA
	];
	result.parser_parameters = [
		boolean_byte(Parser.ENABLE_TRIVIA),
		boolean_byte(Parser.EVALUATE_STRING_ESCAPES),
		boolean_byte(Parser.INTERN_IDENTIFIERS),
		boolean_byte(Parser.USE_SIMD),
		boolean_byte(Parser.TRACK_AST_REUSE)
	];
	result.parse_profile = [xx GRAMMAR_PROFILE, xx RECOVERY_POLICY];
	result.diagnostic_profile = [xx SYNTAX_DIAGNOSTICS_SCHEMA, xx MESSAGE_POLICY, xx PRESENTATION_LANGUAGE];
	return result;
}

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

// File-scope storage, so the views in `expected_field_values` stay valid;
parser_build_digest		:= PARSER_BUILD_DIGEST_BYTES;
lexer_build_digest		:= LEXER_BUILD_DIGEST_BYTES;
adapter_build_digest	:= ADAPTER_BUILD_DIGEST_BYTES;
compiler_layout_digest	:= COMPILER_LAYOUT_DIGEST_BYTES;
