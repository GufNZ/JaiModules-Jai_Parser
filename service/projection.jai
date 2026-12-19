/*
Consumers need to distinguish source tokens from tokens invented for recovery.
Treating both as authored would make byte locations and syntax comparisons unreliable precisely when an editor is working with incomplete text.

This half of snapshot projection converts tokens and recovery data into checked records, preserving spans and borrowed spellings.
Node topology is projected separately, and the owned syntax supplies the lifetime for both views.
*/

// Snapshot projection, part 1 (phase 3 step 2): source tokens (`jai-cache-source-tokens/1`), synthetic tokens, recovery records and raw diagnostics
// of `jai-cache-syntax-snapshot/1`, per CACHE_CONTRACTS.md "Recovery and Raw Diagnostics" and the registry's token sections.
// Records borrow bytes from their `Owned_Syntax`; a projection must be released before its owner.

TOKEN_TAGS_SCHEMA		:: "jai-cache-token-tags/1";
SOURCE_TOKENS_SCHEMA	:: "jai-cache-source-tokens/1";
RECOVERY_SCHEMA			:: "jai-cache-recovery/1";

NAMED_TOKEN_TAG_BASE :: 256;

// Maps parser token constants to stable names for observations that cannot depend on compiler enum values.
Named_Token_Registry :: struct {
	names:		[]string;
	by_value:	[]s16;
}

NAMED_TOKEN_REGISTRY :: #run -> Named_Token_Registry {
	info := type_info(Parser.Token_Type);
	highest: s64;
	for info.values {
		highest = max(highest, it);
	}

	table := NewArray(highest - NAMED_TOKEN_TAG_BASE + 1, s16);
	for * table {
		it.* = -1;
	}

	names: [..]string;
	for name: info.names {
		value := info.values[it_index];
		if (value < NAMED_TOKEN_TAG_BASE
			|| name == "__FIRST_KEYWORD" || name == "__LAST_KEYWORD"
			// These subscript operators label AST nodes and never appear in the lexer token stream:
			|| value == xx Parser.Token_Type.OPERATOR_ARRAY_SUBSCRIPT
			|| value == xx Parser.Token_Type.OPERATOR_ASSIGNMENT_TO_ARRAY_SUBSCRIPT
		) {
			continue;
		}


		slot := value - NAMED_TOKEN_TAG_BASE;
		assert(table[slot] < 0, "Duplicate producer value for named token tag %.", name);
		table[slot] = xx names.count;
		array_add(*names, name);
	}

	return {names = names, by_value = table};
};

TOKEN_TAG_NAMES :: #run NAMED_TOKEN_REGISTRY.names;

KNOWN_VALUE_FLAGS :u32: 0x1070_001F;

// Identifies an observed token without exposing the parser's internal token numbering.
Token_Tag :: struct {
	// Identifies how to interpret the stable token tag rather than a producer-local enum value.
	kind: enum u8 {
		BYTE_CHAR;	// A single-byte character token identified by its byte value.
		NAMED;		// A registered token identified by its stable name.
	};
	byte: u8;

	// Registered name without the leading dot; empty for `.BYTE_CHAR`.
	name: string;
}

// Half-open byte range of the owner's exact source.
// Locates a half-open range in source bytes for slicing and comparison.
Byte_Span :: struct {
	start:	s64;
	end:	s64;
}

// Carries line and column information for consumers that display a source position.
Coordinates :: struct {
	l0: s32;
	c0: s32;
	l1: s32;
	c1: s32;
}

// Signed producer observation; not dereferenceable without a separate range check.
// Exposes a parser token range in the stable coordinates used by service observations.
Token_Span_Observation :: struct {
	first:			s64;
	one_past_last:	s64;
}

// Carries the decoded token payload separately from exact source spelling.
Token_Value :: struct {
	// Selects a decoded payload independently of the source spelling and token tag.
	kind: enum u8 {
		NAME;				// Decoded identifier bytes.
		UNSIGNED_INTEGER;	// Unsigned numeric value in the bits field.
		FLOAT64_BITS;		// Exact binary64 representation in the bits field.
		STRING_BYTES;		// Decoded string bytes, not its source spelling.
		NO_VALUE;			// The token carries no decoded value.
	};
	bytes:	[]u8;
	bits:	u64;
}

// Publishes one input token with the location and value data needed by clients of the projection.
Token_Record :: struct {
	tag:					Token_Tag;
	origin:					Byte_Span;
	coordinates:			Coordinates;
	value_flags:			u32;
	ident_is_backticked:	bool;
	original:				Byte_Span;
	preceding:				Byte_Span;
	value:					Token_Value;
}

// Publishes a recovery insertion without presenting it as part of the original source.
Synthetic_Token_Record :: struct {
	insertion_index:		s64;
	tag:					Token_Tag;
	coordinates:			Coordinates;
	value_flags:			u32;
	ident_is_backticked:	bool;
	value:					Token_Value;
}

// Connects a projected syntax repair to the affected source and related observations.
Recovery_Observation :: struct {
	// Identifies the recorded parser repair or error span represented by this observation.
	kind: enum u8 {
		MISSING_TOKEN;			// A missing token was inferred at an insertion point.
		EXPECTED_EXPRESSION;	// The parser needed an expression at this point.
		SKIPPED_TOKENS;			// The parser bypassed source tokens to resume parsing.
		ERROR_SPAN;				// The parser marked a source span as erroneous.
	};
	token_span:				Token_Span_Observation;
	diagnostic_index:		s64;
	synthetic_token_index:	s64;
	cursor:					s64;
	discarded:				bool;

	// `.UNPUBLISHED` until the snapshot envelope maps the owner to a node ID; token projections alone never resolve it:
	owner: enum u8 {
		NONE;			// The producer did not attribute the recovery to a node.
		NODE;			// The owner resolved to a published snapshot node ID.
		UNPUBLISHED;	// The owner has not been resolved to a published node ID.
	};
	owner_node_id := -1;
}

// Translates parser diagnostic conditions into stable service-level codes.
Diagnostic_Code :: enum u8 {
	EXPECTED_TOKEN;					// The parser did not find a required token.
	EXPECTED_EXPRESSION;			// The current grammar position requires an expression.
	UNEXPECTED_TOKEN;				// The encountered token is not accepted at this position.
	UNNECESSARY_SEMICOLON;			// A semicolon is redundant at this position.
	LEXER_ERROR;					// Lexing reported invalid input before or during parsing.
	REMOVED_BACKTICK_STATEMENT;		// The input uses the removed backtick statement syntax.
	DEPRECATED_BACKTICK_IDENTIFIER;	// The input uses deprecated backtick identifier syntax.
}

// Preserves the distinction between an error and an advisory diagnostic in projected output.
Diagnostic_Severity :: enum u8 {
	ERROR;		// The producer classified the condition as an error.
	WARNING;	// The producer reported an advisory condition.
}

// Exposes the repair associated with a diagnostic without leaking parser enum values.
Diagnostic_Recovery_Action :: enum u8 {
	NONE;					// No repair is associated with this diagnostic.
	INSERT_MISSING_TOKEN;	// Recovery inserted a synthetic token.
	SKIP_TOKENS;			// Recovery skipped part of the original token stream.
}

// Carries a related diagnostic slice before the service attaches broader source provenance.
Raw_Related_Diagnostic :: struct {
	token_span:		Token_Span_Observation;
	message_bytes:	[]u8;
}

// Preserves projected parser diagnostic details for later attribution to a service origin.
Raw_Diagnostic :: struct {
	code:				Diagnostic_Code;
	severity:			Diagnostic_Severity;
	token_span:			Token_Span_Observation;
	message_bytes:		[]u8;
	expected_token:		Token_Tag;
	actual_token:		Token_Tag;
	recovery_action:	Diagnostic_Recovery_Action;
	lexer_line:			s32;
	lexer_column:		s32;
	related:			[]Raw_Related_Diagnostic;
}

// Exposes how complete a parse is independently of the parser's internal status representation.
Parse_Status_Observation :: enum u8 {
	COMPLETE;	// Parsing completed normally.
	INCOMPLETE;	// Parsing did not finish the available input.
	RECOVERED;	// Parsing continued using syntax recovery.
	FATAL;		// A fatal producer condition prevented a normal parse result.
}

// Classifies failures to publish a well-formed observation of parser state.
Projection_Failure :: enum u8 {
	NONE;						// A valid projection was produced.
	UNREGISTERED_TOKEN_TYPE;	// The token registry does not recognise the producer type.
	UNKNOWN_VALUE_FLAGS;		// A token carries value flag bits outside the supported mask.
	UNMAPPED_SOURCE_SLICE;		// A producer slice cannot be located in the owned source.
	UNKNOWN_PRODUCER_ENUM;		// A producer enum value has no supported projection.
	UNREGISTERED_NODE_KIND;		// The node layout is absent from the projection registry.
	UNKNOWN_SOURCE_FLAGS;		// Source syntax flags contain unregistered bits.
	UNEXPECTED_ACTIVE_FIELD;	// An active producer field contradicts its registered layout.
	UNREGISTERED_SHARING;		// The projection cannot justify a shared reference.
	UNQUALIFIED_ROUTE;			// The producer shape does not establish a registered syntax route.
	INVALID_REFERENCE;			// A reference does not resolve in the expected backing.
	INVALID_TEXT;				// Text does not satisfy its required representation.
	CONFLICTING_EVIDENCE;		// Producer observations disagree about the same syntax.
	RESOURCE_LIMIT;				// A configured bound or allocation prevented projection.
}

// Which record failed conversion; `index` is its position in the producer array:
// Adds fault context to a projection failure so the offending observation can be located.
Projection_Fault :: struct {
	failure:	Projection_Failure;
	record:		string;
	index:		s64;
}

// Groups the real token stream, insertions, and recovery data observed for one parse.
Token_Projection :: struct {
	allocator:			Allocator;
	owner:				*Owned_Syntax;
	tokens:				[]Token_Record;
	synthetic_tokens:	[]Synthetic_Token_Record;
	recoveries:			[]Recovery_Observation;
	diagnostics:		[]Raw_Diagnostic;
	parse_status:		Parse_Status_Observation;
}

operator == :: (a: Token_Tag, b: Token_Tag) -> bool {
	return a.kind == b.kind && a.byte == b.byte && a.name == b.name;
}

token_tag :: (type: Parser.Token_Type) -> bool, Token_Tag {
	value := type.(s64);
	if value >= 0 && value < NAMED_TOKEN_TAG_BASE {
		return true, {kind = .BYTE_CHAR, byte = xx value};
	}


	slot := value - NAMED_TOKEN_TAG_BASE;
	by_value := NAMED_TOKEN_REGISTRY.by_value;
	if slot < 0 || slot >= by_value.count || by_value[slot] < 0 {
		return false, {};
	}


	return true, {kind = .NAMED, name = TOKEN_TAG_NAMES[by_value[slot]]};
}

// On success the projection holds one record per producer record, in producer order:
project_tokens :: (owner: *Owned_Syntax) -> Projection_Fault, *Token_Projection {
	ok, projections := try_output_array(context.allocator, 1, Token_Projection);
	if !ok {
		return {failure = .RESOURCE_LIMIT, record = "token_projection"}, null;
	}


	projection := projections.data;
	projection.* = {};
	projection.owner = owner;
	projection.allocator = context.allocator;

	fault := fill_token_projection(projection);
	if fault.failure != .NONE {
		release_token_projection(projection);
		return fault, null;
	}


	return fault, projection;
}

release_token_projection :: (projection: *Token_Projection) {
	push_allocator(projection.allocator);
	for projection.diagnostics {
		free(it.related.data);
	}

	free(projection.diagnostics.data);
	free(projection.recoveries.data);
	free(projection.synthetic_tokens.data);
	free(projection.tokens.data);
	free(projection);
}

#scope_file

// Retain producer order and keep inserted tokens separate from source tokens.  Otherwise an
// insertion could shift the indices in node spans or appear to have bytes in the original source.
fill_token_projection :: (projection: *Token_Projection) -> Projection_Fault {
	allocator := context.allocator;
	parsed := *projection.owner.parsed;
	source := projection.owner.source;

	tokens_ok, tokens := try_output_array(allocator, parsed.tokens.count, Token_Record);
	if !tokens_ok {
		return {failure = .RESOURCE_LIMIT, record = "tokens"};
	}


	projection.tokens = tokens;
	for * parsed.tokens {
		failure := project_source_token(*projection.tokens[it_index], it, source);
		if failure != .NONE {
			return {failure, "tokens", it_index};
		}
	}


	synthetic_ok, synthetic_tokens := try_output_array(allocator, parsed.synthetic_tokens.count, Synthetic_Token_Record);
	if !synthetic_ok {
		return {failure = .RESOURCE_LIMIT, record = "synthetic_tokens"};
	}


	projection.synthetic_tokens = synthetic_tokens;
	for * parsed.synthetic_tokens {
		tag_ok, tag := token_tag(it.token.type);
		if !tag_ok {
			return {.UNREGISTERED_TOKEN_TYPE, "synthetic_tokens", it_index};
		}


		if it.token.value_flags.(u32) & ~KNOWN_VALUE_FLAGS {
			return {.UNKNOWN_VALUE_FLAGS, "synthetic_tokens", it_index};
		}


		// `add_missing_token` is the only producer and never sets a union member:
		projection.synthetic_tokens[it_index] = {
			insertion_index = it.insertion_index.(s64),
			tag = tag,
			coordinates = coordinates_of(*it.token),
			value_flags = it.token.value_flags.(u32),
			ident_is_backticked = it.token.ident_is_backticked,
			value = {kind = .NO_VALUE}
		};
	}

	recoveries_ok, recoveries := try_output_array(allocator, parsed.recovery_records.count, Recovery_Observation);
	if !recoveries_ok {
		return {failure = .RESOURCE_LIMIT, record = "recoveries"};
	}


	projection.recoveries = recoveries;
	for parsed.recovery_records {
		record := *projection.recoveries[it_index];
		record.* = {
			token_span = span_observation(it.span),
			diagnostic_index = it.diagnostic_index,
			synthetic_token_index = it.synthetic_token_index,
			cursor = it.cursor,
			discarded = it.discarded
		};
		if it.owner {
			record.owner = .UNPUBLISHED;
		}

		if it.kind == {
			case .MISSING_TOKEN;		record.kind = .MISSING_TOKEN;
			case .EXPECTED_EXPRESSION;	record.kind = .EXPECTED_EXPRESSION;
			case .SKIPPED_TOKENS;		record.kind = .SKIPPED_TOKENS;
			case .ERROR_SPAN;			record.kind = .ERROR_SPAN;

			case;						return {.UNKNOWN_PRODUCER_ENUM, "recoveries", it_index};
		}
	}


	diagnostics_ok, diagnostics := try_output_array(allocator, parsed.diagnostics.count, Raw_Diagnostic);
	if !diagnostics_ok {
		return {failure = .RESOURCE_LIMIT, record = "diagnostics"};
	}


	projection.diagnostics = diagnostics;
	for * parsed.diagnostics {
		failure := project_raw_diagnostic(*projection.diagnostics[it_index], it);
		if failure != .NONE {
			return {failure, "diagnostics", it_index};
		}
	}


	if parsed.status == {
		case .COMPLETE;		projection.parse_status = .COMPLETE;
		case .INCOMPLETE;	projection.parse_status = .INCOMPLETE;
		case .RECOVERED;	projection.parse_status = .RECOVERED;
		case .FATAL;		projection.parse_status = .FATAL;

		case;				return {.UNKNOWN_PRODUCER_ENUM, "parse_status", 0};
	}


	return {};
}

project_source_token :: (record: *Token_Record, token: *Parser.Parser_Token, source: string) -> Projection_Failure {
	tag_ok, tag := token_tag(token.type);
	if !tag_ok {
		return .UNREGISTERED_TOKEN_TYPE;
	}


	flags := token.value_flags.(u32);
	if flags & ~KNOWN_VALUE_FLAGS {
		return .UNKNOWN_VALUE_FLAGS;
	}


	origin := Byte_Span.{token.byte_start, token.byte_end};
	preceding := Byte_Span.{token.preceding_trivia_byte_start, token.byte_start};
	if (!source_slice_matches(source, token.original_text, origin)
		|| !source_slice_matches(source, token.preceding_trivia, preceding)
	) {
		return .UNMAPPED_SOURCE_SLICE;
	}


	value: Token_Value;
	if token.type == {
		case .IDENT; #through;
		case .NOTE;
			value = {kind = .NAME, bytes = token.ident_value.name.(string).([] u8)};

		case .NUMBER;
			value = ifx flags & Parser.Value_Flags.FLOAT.(u32)
				then Token_Value.{kind = .FLOAT64_BITS, bits = (*token.float64_value).(*u64).*}
				else Token_Value.{kind = .UNSIGNED_INTEGER, bits = token.integer_value};

		case .STRING;
			value = {kind = .STRING_BYTES, bytes = token.string_value.([] u8)};

		case;
			// Keywords copy their name; every other route, including `.ERROR` from `get_unused_token`, sets no union member:
			is_keyword := token.type >= .__FIRST_KEYWORD && token.type <= .__LAST_KEYWORD;
			value = ifx is_keyword
				then Token_Value.{kind = .NAME, bytes = token.ident_value.name.(string).([] u8)}
				else Token_Value.{kind = .NO_VALUE};
	}

	record.* = {
		tag = tag,
		origin = origin,
		coordinates = coordinates_of(token),
		value_flags = flags,
		ident_is_backticked = token.ident_is_backticked,
		original = origin,
		preceding = preceding,
		value = value
	};
	return .NONE;
}

project_raw_diagnostic :: (record: *Raw_Diagnostic, diagnostic: *Parser.Parse_Diagnostic) -> Projection_Failure {
	expected_ok, expected := token_tag(diagnostic.expected_token);
	actual_ok, actual := token_tag(diagnostic.actual_token);
	if !expected_ok || !actual_ok {
		return .UNREGISTERED_TOKEN_TYPE;
	}


	record.* = {
		token_span = span_observation(diagnostic.span),
		message_bytes = diagnostic.message.([] u8),
		expected_token = expected,
		actual_token = actual,
		lexer_line = diagnostic.lexer_line,
		lexer_column = diagnostic.lexer_column
	};

	if diagnostic.kind == {
		case .EXPECTED_TOKEN;					record.code = .EXPECTED_TOKEN;
		case .EXPECTED_EXPRESSION;				record.code = .EXPECTED_EXPRESSION;
		case .UNEXPECTED_TOKEN;					record.code = .UNEXPECTED_TOKEN;
		case .UNNECESSARY_SEMICOLON;			record.code = .UNNECESSARY_SEMICOLON;
		case .LEXER_ERROR;						record.code = .LEXER_ERROR;
		case .REMOVED_BACKTICK_STATEMENT;		record.code = .REMOVED_BACKTICK_STATEMENT;
		case .DEPRECATED_BACKTICK_IDENTIFIER;	record.code = .DEPRECATED_BACKTICK_IDENTIFIER;

		case;									return .UNKNOWN_PRODUCER_ENUM;
	}


	if diagnostic.severity == {
		case .ERROR;	record.severity = .ERROR;
		case .WARNING;	record.severity = .WARNING;

		case;			return .UNKNOWN_PRODUCER_ENUM;
	}


	if diagnostic.recovery_action == {
		case .NONE;					record.recovery_action = .NONE;
		case .INSERT_MISSING_TOKEN;	record.recovery_action = .INSERT_MISSING_TOKEN;
		case .SKIP_TOKENS;			record.recovery_action = .SKIP_TOKENS;

		case;						return .UNKNOWN_PRODUCER_ENUM;
	}


	ok, related := try_output_array(context.allocator, diagnostic.related_information.count, Raw_Related_Diagnostic);
	if !ok {
		return .RESOURCE_LIMIT;
	}


	record.related = related;
	for diagnostic.related_information {
		record.related[it_index] = {
			token_span = span_observation(it.span),
			message_bytes = it.message.([] u8)
		};
	}

	return .NONE;
}

// The view must lie inside `source` exactly at `expected`; an empty view may carry no pointer, so only its expected offsets are checked:
source_slice_matches :: (source: string, view: string, expected: Byte_Span) -> bool {
	if expected.start < 0 || expected.end < expected.start || expected.end > source.count {
		return false;
	}


	if expected.end - expected.start != view.count {
		return false;
	}


	return !view.count || view.data == source.data + expected.start;
}

coordinates_of :: (token: *$T) -> Coordinates {
	return {token.l0, token.c0, token.l1, token.c1};
}

span_observation :: (span: Parser.Token_Span) -> Token_Span_Observation {
	return {span.first.(s64), span.one_past_last.(s64)};
}
