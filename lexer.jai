/*
The lexer gives the parser and source tools a common account of what was written.
Keeping source spans distinct from interpreted values matters when a tool needs both the exact spelling and the value, or needs to make sense of incomplete input.

The scanner advances over source bytes with bounded lookahead, recording trivia when requested.
Optional SIMD paths accelerate scanning, while the scalar paths remain available so scan strategy is not part of the parser's token contract.
*/

// @Cleanup: Explicitly check against end-of-input for all sub-lexers.
// @Cleanup: We have all these no_checks in here because end-of-input is EOF.  We probably want to be cleaner about that in some way.

#import "Basic";
#import "Pool";
#import "File";
#import "String";
#import "Unicode";
#import "Hash_Table";

SIMD_AVAILABLE :: USE_SIMD && CPU == .X64;
LEXER_SIMD_WIDTH :: 16;

EOF :: -1;
MAX_IDENTIFIER_LENGTH :: 512;
MAX_CONCURRENT_TOKENS :: 8;		// Ring indices use a bit mask, so the capacity must be a power of two.

UTF8_E2_LEAD_BYTE					:: 0xE2;
UTF8_NON_BREAKING_SPACE_LEAD_BYTE	:: 0xC2;
UTF8_NON_BREAKING_SPACE_TRAIL_BYTE	:: 0xA0;

UNICODE_ZERO_WIDTH_SPACE			:: 0x200B;
UNICODE_LEFT_TO_RIGHT_ISOLATE		:: 0x2066;
UNICODE_RIGHT_TO_LEFT_ISOLATE		:: 0x2067;
UNICODE_FIRST_STRONG_ISOLATE		:: 0x2068;
UNICODE_LEFT_TO_RIGHT_EMBEDDING		:: 0x202A;
UNICODE_RIGHT_TO_LEFT_EMBEDDING		:: 0x202B;
UNICODE_LEFT_TO_RIGHT_OVERRIDE		:: 0x202D;
UNICODE_RIGHT_TO_LEFT_OVERRIDE		:: 0x202E;
UNICODE_POP_DIRECTIONAL_ISOLATE		:: 0x2069;
UNICODE_POP_DIRECTIONAL_FORMATTING	:: 0x202C;

// @Cleanup: Add zero-termination as an option?

// Shares one token vocabulary with the parser while leaving single-byte punctuation at its ASCII value.
Token_Type :: enum s16 {
	// Mentally insert ASCII types here:

	BITWISE_XOR			:: #char "^"; // Bitwise exclusive OR.
	BITWISE_NOT			:: #char "~"; // Bitwise complement.
	BITWISE_AND			:: #char "&"; // Bitwise AND.
	BITWISE_OR			:: #char "|"; // Bitwise inclusive OR.


	IDENT				:: 256; // Identifier with a spelling and lookup hash.
	NUMBER				:: 257; // Numeric literal with decoded magnitude and value flags.
	STRING				:: 258; // String literal, including a here-string when flagged.

	PLUSEQUALS			:: 259; // Addition assignment, `+=`.
	MINUSEQUALS			:: 260; // Subtraction assignment, `-=`.
	TIMESEQUALS			:: 261; // Multiplication assignment, `*=`.
	DIVEQUALS			:: 262; // Division assignment, `/=`.
	MODEQUALS			:: 263; // Remainder assignment, `%=`.
	ISEQUAL				:: 264; // Equality comparison, `==`.
	ISNOTEQUAL			:: 265; // Inequality comparison, `!=`.
	LOGICAL_AND			:: 266; // Logical conjunction, `&&`.
	LOGICAL_OR			:: 267; // Logical disjunction, `||`.
	LESSEQUALS			:: 268; // Inclusive lower comparison, `<=`.
	GREATEREQUALS		:: 269; // Inclusive upper comparison, `>=`.

	RIGHT_ARROW			:: 270; // Procedure result separator, `->`.
	DOUBLE_DOT			:: 271; // Range separator, `..`.
	DOUBLE_DOLLAR		:: 272; // Double-dollar marker, `$$`.

	SHIFT_LEFT			:: 273; // Shift bits towards the high end, `<<`.
	SHIFT_RIGHT			:: 274; // Shift bits towards the low end, `>>`.

	ROTATE_LEFT			:: 275; // Rotate bits to the left.
	ROTATE_RIGHT		:: 276; // Rotate bits to the right.

	TRIPLE_EQUALS		:: 277;		// Used for #asm register pinning; currently.

	SHIFT_LEFT_EQUALS	:: 290; // Left shift assignment, `<<=`.
	SHIFT_RIGHT_EQUALS	:: 291; // Right shift assignment, `>>=`.

	ROTATE_LEFT_EQUALS	:: 292; // Left rotate assignment.
	ROTATE_RIGHT_EQUALS	:: 293; // Right rotate assignment.

	BITWISE_AND_EQUALS	:: 294; // Bitwise AND assignment, `&=`.
	BITWISE_OR_EQUALS	:: 295; // Bitwise OR assignment, `|=`.
	BITWISE_XOR_EQUALS	:: 296; // Bitwise XOR assignment, `^=`.

	LOGICAL_AND_EQUALS	:: 297; // Logical AND assignment, `&&=`.
	LOGICAL_OR_EQUALS	:: 298; // Logical OR assignment, `||=`.

	POSTFIX_DEREFERENCE	:: 311; // Dereference applied after the operand.
	PREFIX_DEREFERENCE	:: 312; // Dereference applied before the operand.

	ISEQUAL_FOR_SWITCH_STATEMENT; // Contextual equality tag for an `if` with `case` arms.

	DOUBLE_MINUS; // Two consecutive minus signs.
	TRIPLE_MINUS; // Explicit uninitialised value marker, `---`.

	DOUBLE_COMMA; // Context replacement separator, `,,`.

	BEGIN_STRUCT_LITERAL; // Opening `.{` of a struct literal.
	BEGIN_ARRAY_LITERAL;	// Opening `.[` of an array literal.

	KEYWORD_FOR; // `for` loop.
	__FIRST_KEYWORD :: KEYWORD_FOR;		// Used for a parse error message or two.
	KEYWORD_IF;			// `if` statement.
	KEYWORD_IFX;		// `ifx` conditional expression.
	KEYWORD_THEN;		// `then` separator in a conditional expression.
	KEYWORD_ELSE;		// `else` branch.
	KEYWORD_CASE;		// `case` arm of a conditional statement.
	KEYWORD_RETURN;		// `return` from a procedure.
	KEYWORD_STRUCT;		// `struct` type declaration or literal type.
	KEYWORD_WHILE;		// `while` loop.
	KEYWORD_BREAK;		// `break` from the target construct.
	KEYWORD_CONTINUE; // `continue` at the next loop iteration.
	KEYWORD_REMOVE;		// `remove` the current item during iteration.
	KEYWORD_USING;		// `using` to expose names in the enclosing scope.

	KEYWORD_DEFER;			// `defer` a statement until scope exit.
	KEYWORD_SIZE_OF;		// `size_of` type-size expression.
	KEYWORD_TYPE_OF;		// `type_of` type query.
	KEYWORD_CODE_OF;		// `code_of` code query.
	KEYWORD_INITIALIZER_OF; // `initializer_of` initialiser query.
	KEYWORD_TYPE_INFO;		// `type_info` reflection query.
	KEYWORD_NULL;			// `null` literal.

	KEYWORD_ENUM;	// `enum` type expression.
	KEYWORD_TRUE;	// Boolean literal `true`.
	KEYWORD_FALSE; // Boolean literal `false`.

	KEYWORD_INLINE;		// `inline` modifier.
	KEYWORD_NO_INLINE; // `no_inline` modifier.

	KEYWORD_CAST;		// Explicit `cast` operator.
	KEYWORD_AUTO_CAST; // Context-directed `xx` conversion.

	KEYWORD_CONTEXT;		// `context` value.
	KEYWORD_PUSH_CONTEXT; // `push_context` statement.
	KEYWORD_OPERATOR;		// `operator` declaration.
	KEYWORD_IS_CONSTANT;	// `is_constant` compile-time query.

	KEYWORD_ENUM_FLAGS; // `enum_flags` type expression.
	KEYWORD_UNION;		// `union` type expression.
	KEYWORD_INTERFACE;	// `interface` type expression.

	__LAST_KEYWORD :: KEYWORD_INTERFACE; // Inclusive end of the keyword interval.

	QUICK_LAMBDA; // Quick-lambda introducer.

	NOTE; // Note with its decoded text and modifiers.

	END_OF_INPUT; // Scanner has reached the end of the source buffer.

	OPERATOR_ARRAY_SUBSCRIPT				:: 500;	// Not actually an input token.  It's here so that it can be used as an 'operator_type' in Ast_Binary.  Ugh...
	OPERATOR_ASSIGNMENT_TO_ARRAY_SUBSCRIPT	:: 501; // Tree-only operator for assignment through a subscript.

	ERROR; // Invalid or uninitialised token, not an end-of-input marker.
};

// Preserves note modifiers so consumers can distinguish system-level notes from ordinary ones.
Note_Flags :: enum_flags u8 {
	IS_SYSTEM_LEVEL :: 0x1; // The source marked this note as system-level.
}

Table_String :: #type,isa string;

// Carries spelling and range information that would be lost when a literal is converted to its value.
Value_Flags :: enum_flags u32 {
	HERE_STRING									:: 0x1;		// String body used a here-string delimiter.
	NUMBER										:: 0x2;		// Payload holds a decoded numeric literal.
	HEX											:: 0x4;		// Literal used hexadecimal spelling.
	BINARY										:: 0x8;		// Literal used binary spelling.
	FLOAT										:: 0x10; // Literal used floating-point syntax.

	REQUIRES_FLOAT64							:: 0x10_0000; // The literal cannot use the narrower representation.
	DEFAULTS_TO_FLOAT64							:: 0x20_0000; // The default type is `float64` without a contextual type.
	REQUIRES_FLOAT64_DUE_TO_SIGNIFICANT_DIGITS	:: 0x40_0000; // Significant digits drove the width choice.

	OVERFLOWED									:: 0x1000_0000; // Decoding exceeded the representation's range.
}

// Lets the parser consume a classified value without rescanning, while retaining locations for source tools.
// The kind selects the payload arm; decoded data can have different backing from the source spelling.
// Keep those two views distinct when retaining a token beyond the scan that produced it.
Token :: struct {
	type: Token_Type = .ERROR;		// Selects the active payload arm; uninitialized tokens are not valid input.

	l0, c0: s32;					// Start line and column used for diagnostics.
	l1, c1: s32 = -1;				// End line and column, or -1 before the end is recorded.

	// Overlays mutually exclusive payloads to keep each lookahead slot small.
	union {
		// Keeps the interned spelling and its lookup hash together for identifier consumers.
		ident_value: struct {
			name: Table_String;			// Canonical spelling supplied by the identifier handler.
			hash: u32;					// Precomputed spelling hash for identifier lookup.
		};
		integer_value: u64;			// Decoded integer magnitude.
		float64_value: float64;		// Decoded floating-point value before parser-side narrowing.
		string_value: string;		// Decoded string or note payload.
	};

	value_flags: Value_Flags;		// Literal spelling and range properties not represented in the payload.
	ident_is_backticked := false;	// Distinguishes escaped identifiers from ordinary spellings.

	#if ENABLE_TRIVIA {
		original_text:		string;	// Exact lexeme, before decoding or interning.
		preceding_trivia:	string;	// Source gap before the lexeme, retained for lossless consumers.
	}
}

// Owns or borrows interned identifier spellings so repeated tokens can share stable strings.
Identifier_Storage :: struct {
	names: Table(string, Table_String);
	pool: Pool;
	materialised_names: bool;
}

// Keeps cursor and lookahead state in one scan so parser lookahead need not restart the scanner.
// The atom pool holds decoded data that cannot borrow source text. Identifier callbacks let consumers  choose a different storage lifetime without introducing a second tokenization path.
Lexer :: struct {
	current_line_number: s32;								// Line used for the current token position.
	current_external_file_error_report_line_number: s32;	// Line used when reporting against the external source file.
	current_character_index: s32;							// Column tracked as the scanner advances.

	atom_pool: Pool;																								// Backing for decoded token data that cannot borrow input bytes.
	identifier_storage: *Identifier_Storage;																		// Intern table consulted by the default identifier handler.
	identifier_handler: (lexer: *Lexer, name: string, source_name: string) -> Table_String = copy_identifier_name;	// Lets callers choose whether and where identifier spellings are copied or interned.

	tokens: [MAX_CONCURRENT_TOKENS]Token;	// Ring that bounds the amount of buffered lookahead.
	token_array_cursor: s32;				// Ring position used when consuming buffered tokens.
	num_incoming_tokens: s32;				// Buffered token count available to satisfy lookahead.

	input: string;		// Source bytes from which tokens and trivia are sliced.
	input_cursor: s64;	// Offset of the next byte to scan.
	#if SIMD_AVAILABLE {
		simd_features: SIMD_Features;	// Selects the supported vectorized scanning path.
	}

	should_free_input := false;		// Distinguishes owned input from a caller-owned source view.
	total_lines_processed: s64;		// Counts all lines traversed by the scanner.
	nonblank_lines_processed: s64;	// Tracks lines with tokens separately from blank lines.

	previous_token_line_number: s64;	// Retains the last token line for line-based accounting.

	eof_token: Token;	// Stable end-of-input result independent of ring turnover.
	eof_token.type = .END_OF_INPUT;

	user_data: *void;															// Caller state passed through the lexer to its callbacks.
	materialisation_backing: *Materialisation_Backing;							// Optional tracked allocator for token payload backing.
	error_callback: (lexer: *Lexer, message: string, line: s32, column: s32);	// Delivers a diagnostic with a source position.
	detail_callback: (lexer: *Lexer, message: string);							// Adds explanatory text to a diagnostic.

	scratch_buffer: [MAX_IDENTIFIER_LENGTH]u8;	// Temporary bytes for scanning or normalizing an identifier.

	reported_error := false;	// Records that scanning emitted a lexer error.
}

// Selects the width and interpretation of the digits in a hexadecimal string escape.
Hex_Digit_Type :: enum u8 {
	ASCII_8_BIT	:: 0; // Decode two hexadecimal digits as one byte.
	UNICODE_16	:: 1; // Decode four hexadecimal digits as a Unicode value.
	UNICODE_32	:: 2; // Decode eight hexadecimal digits as a Unicode value.
}

#if ENABLE_TRIVIA {
	// Distinguishes skipped source regions for consumers that need more than the token stream.
	Trivia_Kind :: enum u8 {
		WHITESPACE;		// Space, newline or other accepted whitespace.
		LINE_COMMENT;	// Line comment beginning with `//`.
		BLOCK_COMMENT; // Block comment beginning with `/*`.
		SHEBANG;		// Interpreter line at the start of the source.
		IGNORED;		// Source skipped without a whitespace or comment classification.
	}

	// Identifies one skipped source slice and its position for tools that preserve formatting or comments.
	Trivia :: struct {
		kind: Trivia_Kind;
		text: string;
		offset: s64;
	}

	// Walks trivia slices without allocating a separate list for every token.
	Trivia_Iterator :: struct {
		source: string;
		cursor: s64;
	}

	make_trivia_iterator :: inline (source: string) -> Trivia_Iterator {
		return {source = source};
	}

	for_expansion :: (iterator: Trivia_Iterator, body: Code, $flags: For_Flags, iterators: Scope, body_scope: Scope) #expand {
		#assert(!(flags & .REVERSE));

		while true {
			success, trivia := next_trivia(*iterator);
			if !success		break;

			#if flags & .POINTER {
				it := *trivia;
			} else {
				it := trivia;
			}
			it_index := trivia.offset;
			#scope_bind(iterators)(it, it_index);
			#insert,scope(body_scope) body;
		}
	}

	next_trivia :: (iterator: *Trivia_Iterator) -> bool, Trivia {
		if iterator.cursor >= iterator.source.count {
			return false, {};
		}


		trivia: Trivia;
		start := iterator.cursor;
		first := iterator.source[start];

		if is_space(first) {
			trivia.kind = .WHITESPACE;
			iterator.cursor += 1;
			while iterator.cursor < iterator.source.count && is_space(iterator.source[iterator.cursor]) {
				iterator.cursor += 1;
			}

			trivia.text = slice(iterator.source, start, iterator.cursor - start);
			trivia.offset = start;
			return true, trivia;
		}


		if iterator.cursor + 1 >= iterator.source.count {
			trivia.kind = .IGNORED;
			iterator.cursor += 1;
			trivia.text = slice(iterator.source, start, iterator.cursor - start);
			trivia.offset = start;
			return true, trivia;
		}


		// Handle comments and shebangs.
		second := iterator.source[iterator.cursor + 1];
		if first == "/" {
			if second == "/" {
				trivia.kind = .LINE_COMMENT;
				iterator.cursor += 2;
				while (iterator.cursor < iterator.source.count
					&& iterator.source[iterator.cursor] != "\r"
					&& iterator.source[iterator.cursor] != "\n"
				) {
					iterator.cursor += 1;
				}
			} else if second == "*" {
				trivia.kind = .BLOCK_COMMENT;
				iterator.cursor += 2;
				depth := 1;
				while iterator.cursor < iterator.source.count && depth {
					if (iterator.cursor + 1 < iterator.source.count
						&& iterator.source[iterator.cursor] == "/"
						&& iterator.source[iterator.cursor + 1] == "*"
					) {
						depth += 1;
						iterator.cursor += 2;
					} else if (iterator.cursor + 1 < iterator.source.count
						&& iterator.source[iterator.cursor] == "*"
						&& iterator.source[iterator.cursor + 1] == "/"
					) {
						depth -= 1;
						iterator.cursor += 2;
					} else {
						iterator.cursor += 1;
					}
				}
			} else {
				assert(false, "Unexpected '/' in trivia.");
				trivia.kind = .IGNORED;
			}
		} else if first == "#" && second == "!" {
			trivia.kind = .SHEBANG;
			iterator.cursor += 2;
			while (iterator.cursor < iterator.source.count
				&& iterator.source[iterator.cursor] != "\r"
				&& iterator.source[iterator.cursor] != "\n"
			) {
				iterator.cursor += 1;
			}
		} else {
			trivia.kind = .IGNORED;
		}

		if trivia.kind == .IGNORED {
			// Retain unrecognised bytes without swallowing the next comment or whitespace run.
			iterator.cursor += 1;
			while iterator.cursor < iterator.source.count {
				cursor := iterator.cursor;
				character := iterator.source[cursor];
				starts_comment := (character == "/"
					&& cursor + 1 < iterator.source.count
					&& (iterator.source[cursor + 1] == "/" || iterator.source[cursor + 1] == "*")
				);
				starts_shebang := (character == "#"
					&& cursor + 1 < iterator.source.count
					&& iterator.source[cursor + 1] == "!"
				);
				if is_space(character) || starts_comment || starts_shebang {
					break;
				}


				iterator.cursor += 1;
			}
		}

		trivia.text = slice(iterator.source, start, iterator.cursor - start);
		trivia.offset = start;
		return true, trivia;
	}
}

peek_next_token :: (using lexer: *Lexer) -> *Token {
	if num_incoming_tokens {
		assert(tokens[token_array_cursor].l1 != -1);
		return *tokens[token_array_cursor];
	}


	result := compose_new_token(lexer);
	num_incoming_tokens += 1;

	return result;
}

get_last_token :: (lexer: *Lexer) -> Token {
	// This returns to you the last accepted token (that you called eat_token on).
	// You're allowed to do this as long as you know you didn't fill all the slots with read-ahead un-accepted tokens.

	cursor := lexer.token_array_cursor;

	// Wrap backwards...  Note we are not using the power-of-two requirement here, @Cleanup: Remove that constraint?
	if cursor	cursor -= 1;
	else		cursor = MAX_CONCURRENT_TOKENS - 1;

	return lexer.tokens[cursor];
}


starts_identifier :: inline (c: u8) -> bool {
	return is_alpha(c) || c == "_";
}


copy_identifier_name :: (lexer: *Lexer, name: string, source_name: string) -> Table_String {
	ok, copied := try_copy_lexer_text(lexer.materialisation_backing, name);
	return ifx ok
		then copied.(Table_String)
		else xx "";
}

intern_identifier :: (lexer: *Lexer, name: string, source_name: string) -> Table_String {
	storage := lexer.identifier_storage;
	backing := lexer.materialisation_backing;
	found, canonical := table_find(*storage.names, name);
	if found {
		return canonical;
	}


	if source_name == name && !lexer.should_free_input {
		canonical = source_name.(Table_String);
	} else if backing {
		ok, copied := try_copy_lexer_text(backing, name);
		if !ok {
			return "".(Table_String);
		}


		canonical = copied.(Table_String);
	} else {
		push_allocator(pool_allocator_proc, *storage.pool);
		canonical = copy_string(name).(Table_String);
	}

	if backing && !try_reserve_interned_identifier(backing, storage) {
		return "".(Table_String);
	}


	table_add(*storage.names, canonical.(string), canonical);
	return canonical;
}

try_reserve_interned_identifier :: (backing: *Materialisation_Backing, storage: *Identifier_Storage) -> bool {
	if backing.failed {
		return false;
	}


	names := *storage.names;
	if (names.slots_filled + 1) * 100 < names.allocated * names.LOAD_FACTOR_PERCENT {
		return true;
	}


	if names.allocated >= 0x1_0000_0000 {
		backing.failed = true;
		return false;
	}

	capacity := max(names.SIZE_MIN, names.allocated * 2);
	ok, entries := try_materialised_array(backing, capacity, names.Entry);
	if !ok {
		return false;
	}


	memset(entries.data, 0, entries.count * size_of(names.Entry));
	previous := names.*;
	names.* = {allocated = capacity, entries = entries};
	storage.materialised_names = true;
	for previous {
		table_add(names, it_index, it);
	}

	return true;
}

set_identifier_storage :: (lexer: *Lexer, storage: *Identifier_Storage) {
	if storage {
		if !storage.names.allocator.proc {
			storage.names.allocator = Context_Base.default_allocator;
		}
		if !storage.pool.block_allocator.proc {
			set_allocators(*storage.pool, Context_Base.default_allocator);
		}
	}

	lexer.identifier_storage = storage;
	lexer.identifier_handler = ifx storage
		then intern_identifier
		else copy_identifier_name;
}

release_identifier_storage :: (storage: *Identifier_Storage) {
	if storage.materialised_names {
		storage.names = {};
		storage.materialised_names = false;
	} else {
		deinit(*storage.names);
	}
	release(*storage.pool);
}

#scope_file

copy_token_name :: (lexer: *Lexer, name: string, token_to_fill: *Token) {
	token_to_fill.ident_value.name = copy_identifier_name(lexer, name, "");
}

#scope_export

eat_character :: inline (using lexer: *Lexer) {
	if input.data[input_cursor] == "\n" {
		// :DoThisOnNewline
		current_line_number += 1;
		total_lines_processed += 1;
		current_character_index = 0;	// Will get incremented to 1 below.
	}

	input_cursor += 1;
	current_character_index += 1;
}


peek_next_character :: (lexer: *Lexer) -> s16 {
	if (lexer.input_cursor >= lexer.input.count) {
		return EOF;
	}


	result := lexer.input.data[lexer.input_cursor];
	return result;
}


format_checked_lexer_message :: (backing: *Materialisation_Backing, builder: *String_Builder, format: string, arguments: []Any) -> string {
	if backing.failed {
		return "";
	}


	builder.allocator.proc = (mode: Allocator_Mode, size: s64, old_size: s64, old_memory: *void, data: *void) -> *void {
		return null;
	};
	if !print_to_builder(builder, format, ..arguments) {
		backing.failed = true;
		return "";
	}


	buffer := get_base_buffer(builder);
	return {data = get_buffer_data(buffer), count = buffer.count};
}

report_parse_error :: (lexer: *Lexer, format: string, arguments: ..Any) {
	if lexer.error_callback {
		deliver_lexer_error(lexer, lexer.current_line_number, lexer.current_character_index, format, arguments);
	} else {
		log(format, ..arguments);
		log("...at line %, character %.\n", lexer.current_line_number, lexer.current_character_index);
	}

	lexer.reported_error = true;
} @PrintLike

report_parse_error :: (lexer: *Lexer, token: *Token, format: string, arguments: ..Any) {
	if lexer.error_callback {
		deliver_lexer_error(lexer, token.l0, token.c0, format, arguments);
	} else {
		log(format, ..arguments);
		log("...at line %, character %.\n", token.l0, token.c0);
	}

	lexer.reported_error = true;
} @PrintLike

deliver_lexer_error :: (lexer: *Lexer, line: s32, column: s32, format: string, arguments: []Any) {
	backing := lexer.materialisation_backing;
	if backing && arguments.count {
		builder: String_Builder;
		message := format_checked_lexer_message(backing, *builder, format, arguments);
		if !backing.failed {
			lexer.error_callback(lexer, message, line, column);
		}
	} else {
		message := ifx arguments.count
			then tprint(format, ..arguments)
			else format;

		lexer.error_callback(lexer, message, line, column);
	}
}

report_detail :: (lexer: *Lexer, format: string, arguments: ..Any) {
	if lexer.detail_callback {
		backing := lexer.materialisation_backing;
		if backing && arguments.count {
			builder: String_Builder;
			message := format_checked_lexer_message(backing, *builder, format, arguments);
			if !backing.failed {
				lexer.detail_callback(lexer, message);
			}

			return;
		}


		message := ifx arguments.count
			then tprint(format, ..arguments)
			else format;

		lexer.detail_callback(lexer, message);
	} else {
		log(format, ..arguments);
	}
} @PrintLike

get_hex_digit :: (lexer: *Lexer, type: Hex_Digit_Type) -> (success: bool, value: u8) {
	c := peek_next_character(lexer);
	if		(c >= #char "a") && (c <= #char "f") { eat_character(lexer); return true, (c - #char "a" + 10).(u8); }
	else if	(c >= #char "A") && (c <= #char "F") { eat_character(lexer); return true, (c - #char "A" + 10).(u8); }
	else if	(c >= #char "0") && (c <= #char "9") { eat_character(lexer); return true, (c - #char "0").(u8); }

	report_parse_error(lexer, "A hex digit is required here.\n");

	if type == {
		case .ASCII_8_BIT;
			report_detail(lexer, "\\x must be followed by exactly two hex digits.\n");
		case .UNICODE_16;
			report_detail(lexer, "\\u must be followed by exactly four hex digits.\n");
		case .UNICODE_32;
			report_detail(lexer, "\\U must be followed by exactly eight hex digits.\n");
	}

	return false, 0;
}

get_decimal_digit :: (lexer: *Lexer) -> s32 {
	c := peek_next_character(lexer);
	if (c >= #char "0") && (c <= #char "9") {
		eat_character(lexer);
		return c - #char "0";
	}


	report_parse_error(lexer, "A decimal digit is required here.\n");
	report_detail(lexer, "\\d must be followed by exactly three decimal digits.\n");

	return -1;
}

set_end_of_token :: (lexer: *Lexer, token: *Token) {
	token.l1 = lexer.current_line_number;
	token.c1 = lexer.current_character_index;
}

unwind_one_character :: (lexer: *Lexer) {
	assert(!!lexer.input_cursor);
	lexer.input_cursor -= 1;
	lexer.current_character_index -= 1;
}

continues_identifier :: (c: s32) -> bool {
	return is_alnum(xx,no_check c) || (c == #char "_");
}

starts_number :: (c: s32) -> bool {
	return is_digit(c.(u8, no_check));
}

get_unused_token :: (lexer: *Lexer) -> *Token {
	assert(lexer.num_incoming_tokens < MAX_CONCURRENT_TOKENS);

	index := (lexer.token_array_cursor + lexer.num_incoming_tokens) & (MAX_CONCURRENT_TOKENS - 1);
	result := *lexer.tokens[index];

	result.l0					= lexer.current_line_number;
	result.c0					= lexer.current_character_index;
	result.type					= .ERROR;
	result.value_flags			= 0;
	result.ident_is_backticked	= false;

	#if ENABLE_TRIVIA {
		result.original_text	= "";
		result.preceding_trivia	= "";
	}

	return result;
}

#if ENABLE_TRIVIA {
	set_token_source :: (lexer: *Lexer, token: *Token, trivia_start: s64, token_start: s64, token_end: s64) {
		token.preceding_trivia	= slice(lexer.input, trivia_start, token_start - trivia_start);
		token.original_text		= slice(lexer.input, token_start, token_end - token_start);
	}
}

#if SIMD_AVAILABLE {
	Machine_X64 :: #import "Machine_X64";
	// Records available instruction sets so scanning can choose a supported vector path.
	SIMD_Features :: enum_flags u32 {
		NONE		:: 0; // No feature bits or initialisation recorded.
		INITIALISED	:: 1; // CPU feature detection has run.
		AVX2		:: 2; // The lexer can use its AVX2 path.
		AVX512		:: 4; // The lexer can use its AVX-512 path.
	}
	available_simd_features: SIMD_Features;

	lexer_simd_features :: inline (lexer: *Lexer) -> SIMD_Features {
		if lexer.simd_features == .NONE {
			lexer.simd_features = get_simd_features();
		}

		return lexer.simd_features;
	}

	get_simd_features :: () -> SIMD_Features {
		cached := atomic_load(*available_simd_features);
		if cached != .NONE {
			return cached;
		}


		features := query_simd_features();
		compare_and_swap(*available_simd_features, .NONE, features);
		return features;
	}

	query_simd_features :: () -> SIMD_Features {
		features: SIMD_Features = .INITIALISED;
		cpu := Machine_X64.get_cpu_info();
		for feature: Machine_X64.x86_Feature_Flag.[.XSAVE, .OSXSAVE, .AVX] {
			if !Machine_X64.check_feature(cpu.feature_leaves, feature) {
				return features;
			}
		}


		xcr0: u32;
		#asm XSAVE {
			xor.d selector: gpr === c, selector;
			xgetbv upper: gpr === d, lower: gpr === a, selector;
			mov.d xcr0, lower;
		}

		if (xcr0 & 0x6) == 0x6 && Machine_X64.check_feature(cpu.feature_leaves, .AVX2) {
			features |= .AVX2;
		}
		if (
			(xcr0 & 0xE6) == 0xE6
			&& Machine_X64.check_feature(cpu.feature_leaves, .AVX512F)
			&& Machine_X64.check_feature(cpu.feature_leaves, .AVX512BW)
		) {
			features |= .AVX512;
		}

		return features;
	}

	line_comment_avx512_stop_mask :: no_inline (data: *u8) -> u64 {
		newline: u32 = 0x0A0A0A0A;
		mask: u64;
		#asm AVX, AVX512F, AVX512BW {
			pbroadcastd.z newlines:, newline;
			movdqu.z characters:, [data];
			pcmpeqb.z newline_matches: omr, newlines, characters;
			pxor.z zeroes:, zeroes, zeroes;
			pcmpeqb.z zero_matches: omr, zeroes, characters;
			korq newline_matches, newline_matches, zero_matches;
			kmovq mask, newline_matches;
			zeroupper;
		}

		return mask;
	}

	identifier_simd_stop_mask :: inline (data: *u8) -> u32 {
		digit_lower:	u32 = 0x2F2F2F2F;
		digit_upper:	u32 = 0x3A3A3A3A;
		underscore:		u32 = 0x5F5F5F5F;
		alpha_lower:	u32 = 0x40404040;
		alpha_upper:	u32 = 0x5B5B5B5B;
		uppercase_mask:	u32 = 0xDFDFDFDF;
		mask: u32;
		#asm {
			movd lower_digits:, digit_lower;
			pshufd.x lower_digits, lower_digits, 0;
			movd upper_digits:, digit_upper;
			pshufd.x upper_digits, upper_digits, 0;
			movd underscores:, underscore;
			pshufd.x underscores, underscores, 0;
			movd lower_alpha:, alpha_lower;
			pshufd.x lower_alpha, lower_alpha, 0;
			movd upper_alpha:, alpha_upper;
			pshufd.x upper_alpha, upper_alpha, 0;
			movd case_mask:, uppercase_mask;
			pshufd.x case_mask, case_mask, 0;
			movdqu.x characters:, [data];
			movdqa.x uppercase:, characters;
			pand.x uppercase, case_mask;
			movdqa.x alphabetic:, uppercase;
			pcmpgtb.x alphabetic, lower_alpha;
			pcmpgtb.x upper_alpha, uppercase;
			pand.x alphabetic, upper_alpha;
			movdqa.x numeric:, characters;
			pcmpgtb.x numeric, lower_digits;
			pcmpgtb.x upper_digits, characters;
			pand.x numeric, upper_digits;
			pcmpeqb.x underscores, characters;
			por.x alphabetic, numeric;
			por.x alphabetic, underscores;
			pmovmskb.x mask, alphabetic;
		}

		return mask ^ 0xFFFF;
	}

	identifier_avx512_stop_mask :: no_inline (data: *u8) -> u64 {
		digit_lower:	u32 = 0x2F2F2F2F;
		digit_upper:	u32 = 0x3A3A3A3A;
		underscore:		u32 = 0x5F5F5F5F;
		alpha_lower:	u32 = 0x40404040;
		alpha_upper:	u32 = 0x5B5B5B5B;
		uppercase_mask:	u32 = 0xDFDFDFDF;
		mask: u64;
		#asm AVX, AVX512F, AVX512BW {
			pbroadcastd.z lower_digits:, digit_lower;
			pbroadcastd.z upper_digits:, digit_upper;
			pbroadcastd.z underscores:, underscore;
			pbroadcastd.z lower_alpha:, alpha_lower;
			pbroadcastd.z upper_alpha:, alpha_upper;
			pbroadcastd.z case_mask:, uppercase_mask;
			movdqu.z characters:, [data];
			pand.z uppercase:, characters, case_mask;
			pcmpgtb.z alphabetic: omr, uppercase, lower_alpha;
			pcmpgtb.z below_alpha: omr, upper_alpha, uppercase;
			kandq alphabetic, alphabetic, below_alpha;
			pcmpgtb.z numeric: omr, characters, lower_digits;
			pcmpgtb.z below_digits: omr, upper_digits, characters;
			kandq numeric, numeric, below_digits;
			pcmpeqb.z underscore_matches: omr, underscores, characters;
			korq alphabetic, alphabetic, numeric;
			korq alphabetic, alphabetic, underscore_matches;
			kmovq mask, alphabetic;
			zeroupper;
		}

		return ~mask;
	}

	identifier_avx2_stop_mask :: no_inline (data: *u8) -> u32 {
		digit_lower:	u32 = 0x2F2F2F2F;
		digit_upper:	u32 = 0x3A3A3A3A;
		underscore:		u32 = 0x5F5F5F5F;
		alpha_lower:	u32 = 0x40404040;
		alpha_upper:	u32 = 0x5B5B5B5B;
		uppercase_mask:	u32 = 0xDFDFDFDF;
		mask: u32;
		#asm AVX, AVX2 {
			movd lower_digits:, digit_lower;
			pbroadcastd.y lower_digits, lower_digits;
			movd upper_digits:, digit_upper;
			pbroadcastd.y upper_digits, upper_digits;
			movd underscores:, underscore;
			pbroadcastd.y underscores, underscores;
			movd lower_alpha:, alpha_lower;
			pbroadcastd.y lower_alpha, lower_alpha;
			movd upper_alpha:, alpha_upper;
			pbroadcastd.y upper_alpha, upper_alpha;
			movd case_mask:, uppercase_mask;
			pbroadcastd.y case_mask, case_mask;
			movdqu.y characters:, [data];
			pand.y uppercase:, characters, case_mask;
			pcmpgtb.y alphabetic:, uppercase, lower_alpha;
			pcmpgtb.y upper_alpha, upper_alpha, uppercase;
			pand.y alphabetic, alphabetic, upper_alpha;
			pcmpgtb.y numeric:, characters, lower_digits;
			pcmpgtb.y upper_digits, upper_digits, characters;
			pand.y numeric, numeric, upper_digits;
			pcmpeqb.y underscores, underscores, characters;
			por.y alphabetic, alphabetic, numeric;
			por.y alphabetic, alphabetic, underscores;
			pmovmskb.y mask, alphabetic;
			zeroupper;
		}

		return ~mask;
	}
}

parse_ident :: (lexer: *Lexer, result: *Token) -> string {
	buffer := lexer.scratch_buffer.data;
	scratch_pos := buffer;

	mask: u64;
	#if SIMD_AVAILABLE {
		while (
			lexer.input.count - lexer.input_cursor >= LEXER_SIMD_WIDTH
			&& MAX_IDENTIFIER_LENGTH - 1 - (scratch_pos - buffer) >= LEXER_SIMD_WIDTH
		) {
			advance: s64 = LEXER_SIMD_WIDTH;
			if (
				lexer.input.count - lexer.input_cursor >= 64
				&& MAX_IDENTIFIER_LENGTH - 1 - (scratch_pos - buffer) >= 64
				&& (lexer_simd_features(lexer) & .AVX512) != .NONE
			) {
				mask = identifier_avx512_stop_mask(lexer.input.data + lexer.input_cursor);
				advance = 64;
			} else if (
				lexer.input.count - lexer.input_cursor >= 32
				&& MAX_IDENTIFIER_LENGTH - 1 - (scratch_pos - buffer) >= 32
				&& (lexer_simd_features(lexer) & .AVX2) != .NONE
			) {
				mask = identifier_avx2_stop_mask(lexer.input.data + lexer.input_cursor);
				advance = 32;
			} else {
				mask = identifier_simd_stop_mask(lexer.input.data + lexer.input_cursor);
			}

			if mask {
				#asm {
					bsf advance, mask;
				}
			}

			memcpy(scratch_pos, lexer.input.data + lexer.input_cursor, advance);
			scratch_pos += advance;
			lexer.input_cursor += advance;
			lexer.current_character_index += advance.(s32);
			if mask {
				break;
			}
		}
	}

	// For now we punt and go into slow mode on a backslash:
	reported_identifier_too_long := false;
	c := peek_next_character(lexer);
	if !mask || c == #char "\\" {
		while 1 {
			c = peek_next_character(lexer);
			if continues_identifier(c) {
				eat_character(lexer);
				if scratch_pos - buffer < MAX_IDENTIFIER_LENGTH - 1 {
					scratch_pos.* = c.(u8, no_check);
					scratch_pos += 1;
				} else if !reported_identifier_too_long {
					report_parse_error(lexer, "Identifier exceeds the maximum length of % bytes.\n", MAX_IDENTIFIER_LENGTH - 1);
					reported_identifier_too_long = true;
				}
				continue;
			} else if c == #char "\\" {
				eat_character(lexer);
				while 1 {
					c = peek_next_character(lexer);
					if c == #char " " {
						eat_character(lexer);
					} else {
						break;
					}
				}


				continue;
			}


			break;
		}
	}

	set_end_of_token(lexer, result);

	scratch_pos.* = 0;
	scratch_pos += 1;

	length := (scratch_pos - buffer).(s32);
	assert(length <= MAX_IDENTIFIER_LENGTH);

	return {data = buffer, count = length - 1};		// Don't count the zero!
}

eat_comment_if_present :: (lexer: *Lexer) -> bool {
	if lexer.input_cursor + 1 >= lexer.input.count {
		return false;
	}


	if lexer.input.data[lexer.input_cursor] != "/" {
		return false;
	}


	second := lexer.input.data[lexer.input_cursor + 1];
	if second == "/" {
		eat_character(lexer);
		eat_character(lexer);
		eat_until_newline(lexer);
		return true;
	}


	if second == "*" {
		eat_character(lexer);
		eat_character(lexer);
		eat_input_due_to_block_comment(lexer);
		return true;
	}


	return false;
}

parse_here_string_body :: (lexer: *Lexer, terminator: string, want_cr := false, want_percent := false) -> *Token {
	assert(!lexer.num_incoming_tokens);		// The parser should not be in a state where later characters have been processed into tokens.
	assert(!!terminator.count);

	#if ENABLE_TRIVIA {
		trivia_start := lexer.input_cursor;
	}

	// An unreadable body gives back what it consumed, so the following tokens keep their trivia and source offsets.
	start_cursor := lexer.input_cursor;
	start_line := lexer.current_line_number;
	start_character := lexer.current_character_index;
	start_lines := lexer.total_lines_processed;
	rewind :: (lexer: *Lexer, cursor: s64, line: s32, character: s32, lines: s64) {
		lexer.input_cursor = cursor;
		lexer.current_line_number = line;
		lexer.current_character_index = character;
		lexer.total_lines_processed = lines;
	}

	// Eat whitespace until newline.
	while 1 {
		c := peek_next_character(lexer);

		if c == EOF {
			report_parse_error(lexer, "Reached end-of-file in #string.\n");
			rewind(lexer, start_cursor, start_line, start_character, start_lines);
			return null;
		}


		if eat_comment_if_present(lexer) {
			continue;
		}


		if !is_space(c.(u8)) {
			report_parse_error(lexer, "Unexpected non-whitespace characters after #string identifier.\n");
			rewind(lexer, start_cursor, start_line, start_character, start_lines);
			return null;
		}

		eat_character(lexer);

		if c == #char "\n" {
			// eat_character advances current_line_number.
			//got_newline = true;
			break;
		}
	}

	#if ENABLE_TRIVIA {
		token_start := lexer.input_cursor;
	}

	result := get_unused_token(lexer);
	ident := terminator;
	ident_len := ident.count;
	result.l1 = lexer.current_line_number - 1;
	result.c1 = lexer.current_character_index;

	// Now we are reading the actual string:
	cursor := lexer.input_cursor;

	string_start := cursor;
	string_end		:= cursor;

	result.l0 = lexer.current_line_number;
	result.c0 = lexer.current_character_index;

	contains_carriage_return := false;
	missing_carriage_returns := 0;
	while 1 {
		// Keep reading lines:
		// First we check to match the ident.
		// If we don"t succeed at this, scan until the next newline and repeat.

		// This code depends on us having the entire file in memory at once.

		if cursor >= lexer.input.count {
			report_parse_error(lexer, "Unexpected end of file inside #string.\n");
			rewind(lexer, start_cursor, start_line, start_character, start_lines);
			return null;
		}


		cursor_at_start_of_line := cursor;

		// IC: I'd like to skip whitespaces at the beginning of the line that contains the terminator so that it can be indented.
		while cursor < lexer.input.count {
			c := lexer.input.data[cursor];
			if c == "\n"	break;	// exit the loop at the first newline to ensure current_line_number gets updated!
			if !is_space(xx c)	break;


			cursor += 1;
		}


		remaining := lexer.input.count - cursor;
		if remaining >= ident_len {
			// @Speed...
			if !memcmp(lexer.input.data + cursor, ident.data, ident_len) {
				after_ident := cursor + ident_len;
				if (after_ident == lexer.input.count) || !continues_identifier(lexer.input.data[after_ident]) {
					// Leave the terminator line for ordinary lexing, outside the body.
					cursor = cursor_at_start_of_line;
					lexer.current_character_index = 1;
					break;
				}
			}
		}


		// We didn"t match the ident, so let"s scan to a newline and continue.

		while cursor < lexer.input.count {
			c := lexer.input.data[cursor].(s32);

			// Don"t break on zero!
			// There could be a zero in the source file for all you know.
			//if (c == 0) {
			//	break;
			//}

			if c == #char "\r" {
				contains_carriage_return = true;
			} else if c == #char "\n" {
				has_carriage_return := cursor > cursor_at_start_of_line && lexer.input.data[cursor - 1] == #char "\r";
				contains_carriage_return ||= has_carriage_return;
				if want_cr && !has_carriage_return {
					missing_carriage_returns += 1;
				}

				cursor += 1;
				string_end = cursor;

				// It"s a little wasteful, but we set the line and character number for the end of the token every line.
				// Maybe there"s a cleaner way to do it.

				//set_end_of_token(result);
				result.l1 = lexer.current_line_number;
				result.c1 = (cursor - cursor_at_start_of_line).(s32);

				lexer.current_line_number += 1;
				lexer.total_lines_processed += 1;
				lexer.current_character_index = 0;

				break;
			}

			cursor += 1;
		}
	}

	account_herestring_lines(lexer, result);

	// The here-string body goes from string_start to string_end.
	// The closing terminator is lexed next.

	assert(cursor >= string_start);
	len := string_end - string_start;

	capacity := len + 1 + missing_carriage_returns;

	storage_ok, result_string := try_allocate_here_string(lexer.materialisation_backing, capacity);
	if !storage_ok {
		rewind(lexer, start_cursor, start_line, start_character, start_lines);
		return null;
	}


	if want_cr {
		// Insert \r before every \n if there isn't one already:
		dest := result_string.data;
		chunk_start := lexer.input.data + string_start;
		end := lexer.input.data + string_end;
		chunk_cur := chunk_start;

		while chunk_cur < end {
			c := chunk_cur.*;
			if (c == "\n") && (chunk_cur == chunk_start || (chunk_cur - 1).* != "\r") {
				chunk_size := chunk_cur - chunk_start;
				memcpy(dest, chunk_start, chunk_size);
				dest += chunk_size + 2;
				(dest - 2).* = "\r";
				(dest - 1).* = "\n";
				chunk_start = chunk_cur + 1;
				len += 1;
			}

			chunk_cur += 1;
		}

		chunk_size := chunk_cur - chunk_start;
		memcpy(dest, chunk_start, chunk_size);
	} else if contains_carriage_return {
		// Remove \r before every \n if there is one:
		dest := result_string.data;

		chunk_start := lexer.input.data + string_start;
		end := lexer.input.data + string_end;
		chunk_cur := chunk_start;
		while chunk_cur < end {
			c := chunk_cur.*.(s32);
			if (c == #char "\r" && chunk_cur < end - 1 && (chunk_cur + 1).* == #char "\n") {
				chunk_size := chunk_cur - chunk_start;
				memcpy(dest, chunk_start, chunk_size);
				dest += chunk_size;
				chunk_cur += 1;
				chunk_start = chunk_cur;
				len -= 1;
			}

			chunk_cur += 1;
		}

		chunk_size := chunk_cur - chunk_start;
		memcpy(dest, chunk_start, chunk_size);

	} else {
		// No need to normalize, just copy everything at once:
		memcpy(result_string.data, lexer.input.data + string_start, len);
	}

	if want_percent {
		source := result_string.data;
		dest := result_string.data;
		end := source + len;
		while source < end {
			if source.* == "\\" && source + 1 < end && (source + 1).* == "%" {
				dest.* = 31;
				source += 2;
			} else {
				dest.* = source.*;
				source += 1;
			}

			dest += 1;
		}

		len = dest - result_string.data;
	}

	result_string[len] = 0;				// :ZeroTermination
	assert(result_string.count >= len);	// I hope we had enough space!
	result_string.count = len;			// :ZeroTermination

	lexer.input_cursor = string_end;
	#if ENABLE_TRIVIA {
		set_token_source(lexer, result, trivia_start, token_start, lexer.input_cursor);
	}

	result.type = .STRING;
	result.string_value.count = len;
	result.value_flags |= .HERE_STRING;

	if len {
		result.string_value = result_string.(Table_String);
	} else {
		// :EmptyStringLiteral
		// Later stages of the compiler require string literals to have null data pointers, so let's start early.
		result.string_value = "";
	}

	return result;
}

make_note :: (lexer: *Lexer) -> *Token {
	note := get_unused_token(lexer);
	note.type = .NOTE;

	// Start and end indices do not include the leading @.

	name := parse_note(lexer);
	note.ident_value.name = lexer.identifier_handler(lexer, name, name);

	set_end_of_token(lexer, note);

	return note;
}

parse_note :: (lexer: *Lexer) -> string {
	input_cursor_orig := lexer.input_cursor;

	while lexer.input_cursor < lexer.input.count {
		c := lexer.input.data[lexer.input_cursor];
		if c == " " || c == 9 || c == 10 || c == 13 || c == 0 || c == ";" {		// Any whitespace, null or semicolon.
			break;
		}


		lexer.input_cursor += 1;
	}

	len := lexer.input_cursor - input_cursor_orig;
	if !len {
		report_parse_error(lexer, "Empty note.\n");
	}

	lexer.current_character_index += len.(s32);

	return slice(lexer.input, input_cursor_orig, len);
}

check_for_keyword :: (token: *Token) -> Token_Type {	// Returns Token_Type 0 if it is not a keyword.
	name	:= token.ident_value.name;
	length := name.count;

	// @Speed: Since we already have the atom, then instead of doing strcmps, we could just have a bunch of pre-looked-up atoms: atom_if, atom_then, e.t.c., then we just do a pointer compare and we know which keyword it is.

	if length == {
		case 2;
			if name == "if"		return .KEYWORD_IF;
			if name == "xx"		return .KEYWORD_AUTO_CAST;
		case 3;
			if name == "ifx"	return .KEYWORD_IFX;
			if name == "for"	return .KEYWORD_FOR;
		case 4;
			if name == "null"	return .KEYWORD_NULL;
			if name == "true"	return .KEYWORD_TRUE;
			if name == "then"	return .KEYWORD_THEN;
			if name == "else"	return .KEYWORD_ELSE;
			if name == "cast"	return .KEYWORD_CAST;
			if name == "case"	return .KEYWORD_CASE;
			if name == "enum"	return .KEYWORD_ENUM;
		case 5;
			if name == "false"	return .KEYWORD_FALSE;
			if name == "while"	return .KEYWORD_WHILE;
			if name == "break"	return .KEYWORD_BREAK;
			if name == "using"	return .KEYWORD_USING;
			if name == "defer"	return .KEYWORD_DEFER;
			if name == "union"	return .KEYWORD_UNION;
		case 6;
			if name == "return"		return .KEYWORD_RETURN;
			if name == "struct"		return .KEYWORD_STRUCT;
			if name == "inline"		return .KEYWORD_INLINE;
			if name == "remove"		return .KEYWORD_REMOVE;
		case 7;
			if name == "type_of"	return .KEYWORD_TYPE_OF;
			if name == "size_of"	return .KEYWORD_SIZE_OF;
			if name == "code_of"	return .KEYWORD_CODE_OF;
			if name == "context"	return .KEYWORD_CONTEXT;
		case 8;
			if name == "continue"	return .KEYWORD_CONTINUE;
			if name == "operator"	return .KEYWORD_OPERATOR;
		case 9;
			if name == "type_info"	return .KEYWORD_TYPE_INFO;
			if name == "no_inline"	return .KEYWORD_NO_INLINE;
			if name == "interface"	return .KEYWORD_INTERFACE;
		case 10;
			if name == "enum_flags"		return .KEYWORD_ENUM_FLAGS;
		case 11;
			if name == "is_constant"	return .KEYWORD_IS_CONSTANT;
		case 12;
			if name == "push_context"	return .KEYWORD_PUSH_CONTEXT;
		case 14;
			if name == "initializer_of"		return .KEYWORD_INITIALIZER_OF;
	}


	return 0;
}

make_ident_or_keyword :: (lexer: *Lexer) -> *Token {
	result := get_unused_token(lexer);
	result.type = .IDENT;

	start := lexer.input_cursor;
	name := parse_ident(lexer, result);
	result.ident_value.name = name.(Table_String);
	keyword_type := check_for_keyword(result);
	if keyword_type {
		result.type = keyword_type;
		copy_token_name(lexer, name, result);
	} else {
		source_name := slice(lexer.input, start, lexer.input_cursor - start);
		result.ident_value.name = lexer.identifier_handler(lexer, name, source_name);
	}

	set_end_of_token(lexer, result);

	return result;
}

make_hexfloat :: (lexer: *Lexer, result: *Token) -> *Token {
	DIGITS_MAX :: 16;

	result.value_flags |= .FLOAT;
	result.value_flags |= .NUMBER;
	result.value_flags |= .HEX;

	digit_accumulator: u64;
	num_digits: s32;

	while 1 {
		c := peek_next_character(lexer);
		if c == #char "_" {
			eat_character(lexer);
			continue;
		}


		digit_value: u32;

		// @Copypasta from get_hex_digit.
		if		(c >= #char "a") && (c <= #char "f")	digit_value = (c - #char "a" + 10).(u32);
		else if	(c >= #char "A") && (c <= #char "F")	digit_value = (c - #char "A" + 10).(u32);
		else if	(c >= #char "0") && (c <= #char "9")	digit_value = (c - #char "0").(u32);
		else	break;

		eat_character(lexer);

		if num_digits == DIGITS_MAX {
			report_parse_error(lexer, "Hexfloat is too long!  (16 character maximum.)\n");
		}

		digit_accumulator *= 16;
		digit_accumulator += digit_value;

		num_digits += 1;
	}

	if !num_digits {
		report_parse_error(lexer, "Expected some hexadecimal characters after \"0h\", but found none.\n");
	} else if (num_digits != 4) && (num_digits != 8) && (num_digits != 16) {
		report_parse_error(lexer, "Numbers designated by 0h must be 4, 8 or 16 digits; this one is %d digits.\n", num_digits);
	}

	if num_digits > 8 {
		result.value_flags |= .REQUIRES_FLOAT64;

		assert(size_of(type_of(digit_accumulator)) == size_of(float64));

		// Interpret the hexadecimal payload as `float64` bits, not an integer-to-float conversion.
		union {
			_f64: float64;
			_u64: u64;
		};

		_u64 = digit_accumulator;
		result.float64_value = _f64;
	} else if num_digits == 8 {
		// Interpret all eight digits as a `float32` bit pattern before widening the value.
		union {
			_f32: float32;
			_u32: u32;
		};

		_u32 = digit_accumulator.(u32);
		result.float64_value = _f32;	// We store it in a float64, but the float32 information is exact...hopefully.
	} else {
		// Use the same `float32` bit representation on the short-input path.
		union {
			_f32: float32;
			_u32: u32;
		};

		_u32 = digit_accumulator.(u32);
		result.float64_value = _f32;	// We store it in a float64, but the float32 information is exact...hopefully.
	}

	set_end_of_token(lexer, result);
	return result;
}

make_number :: (lexer: *Lexer) -> *Token {
	ALL_FS: u64 : 0xFFFF_FFFF_FFFF_FFFF;
	ALL_FS_DIV10 :: ALL_FS / 10;
	ALL_FS_DIV16 :: ALL_FS / 16;
	ALL_FS_DIV2	:: ALL_FS / 2;

	result := get_unused_token(lexer);
	result.type = .NUMBER;

	result_can_only_be_u64_if_it_is_an_integer_at_the_end := false;

	buffer := lexer.scratch_buffer.data;
	cursor := buffer;

	buffer_len: s32 = MAX_IDENTIFIER_LENGTH;

	after_decimal_cursor: *u8;
	exponent_cursor: *u8;

	numeric_flags: Value_Flags;
	digit_accumulator: u64;

	overflow_check_lower_bound := ALL_FS_DIV10;		// We start in base 10, but may switch this if we change the base.

	while cursor < buffer + buffer_len - 1 {
		c := peek_next_character(lexer);

		if (cursor == buffer + 1) && (buffer.* == "0") && !numeric_flags {	// if numeric_flags is nonzero, we already did a prefix!
			if c == {
				case #char "x"; #through;
				case #char "X";
					// Maybe it"s a hex number.
					numeric_flags |= .HEX;
					eat_character(lexer);
					cursor = buffer;	// Take the leading 0 out.
					continue;

				case #char "b"; #through;
				case #char "B";
					// Maybe it"s a binary number.
					numeric_flags |= .BINARY;
					eat_character(lexer);
					cursor = buffer;	// Take the leading 0 out.
					continue;

				case #char "h"; #through;
				case #char "H";
					// Maybe it"s a hexfloat.
					eat_character(lexer);
					return make_hexfloat(lexer, result);
			}
		}


		if c == #char "_" {
			eat_character(lexer);
			continue;
		}


		if c == #char "." {
			eat_character(lexer);

			c = peek_next_character(lexer);
			if c == #char "." {
				// This is a for range, so preserve both dots for the range token instead of consuming one as a decimal point.

				unwind_one_character(lexer);
				break;
			} else {
				if after_decimal_cursor {
					set_end_of_token(lexer, result);
					report_parse_error(lexer, "Can't have two decimals in a number!\n");
					break;
				}


				if numeric_flags & .HEX {
					set_end_of_token(lexer, result);
					report_parse_error(lexer, "Cannot use a decimal point in a hexadecimal number!\n");
				}

				if numeric_flags & .BINARY {
					set_end_of_token(lexer, result);
					report_parse_error(lexer, "Cannot use a decimal point in a binary number!\n");
				}

				cursor.* = ".";
				cursor += 1;

				after_decimal_cursor = cursor;
				numeric_flags |= .FLOAT;
				continue;
			}
		} else {
			if after_decimal_cursor {
				// We will translate at the end using atof.
				c8 := c.(u8, no_check);
				if !is_digit(c8) {
					if (c == #char "f") {
						set_end_of_token(lexer, result);
						report_parse_error(lexer, result, "In this language, we don't suffix our float constants with f.\n");
					}

					// Handle e+ or e- whatever.
					if ((c|32) == #char "e") {	// Supports capital E as well.
						if exponent_cursor {
							set_end_of_token(lexer, result);
							report_parse_error(lexer, result, "Can't have two exponents in a number!\n");
							break;
						}


						exponent_cursor = cursor;
						cursor.* = "e";
						cursor += 1;

						eat_character(lexer);
						c = peek_next_character(lexer);
						c8 = c.(u8, no_check);
						if (c == #char "+") || (c == #char "-") {
							// We have to check because we are adding more than one character!
							if cursor <= buffer + buffer_len - 1 {
								cursor.* = c8;
								cursor += 1;
								eat_character(lexer);
							}

							continue;
						} else if is_digit(c8) {
							continue;
						} else {
							set_end_of_token(lexer, result);
							report_parse_error(lexer, result, "'e' in a float literal must be followed by + or - or a numerical digit.\n");
							break;
						}
					}


					break;
				}
			} else {
				accepted := false;

				digit_value: u32;
				base: u32 = 10;

				if is_digit(c.(u8, no_check)) {
					accepted = true;
					digit_value = (c - #char "0").(u32);
				}

				if numeric_flags & .HEX {
					base = 16;
					overflow_check_lower_bound = ALL_FS_DIV16;

					if (c >= #char "a") && (c <= #char "f") {
						accepted = true;
						digit_value = (c - #char "a" + 10).(u32);
					}

					if (c >= #char "A") && (c <= #char "F") {
						accepted = true;
						digit_value = (c - #char "A" + 10).(u32);
					}
				} else if numeric_flags & .BINARY {
					base = 2;
					overflow_check_lower_bound = ALL_FS_DIV2;

					if (digit_value > 1) {
						accepted = false;
						set_end_of_token(lexer, result);
						report_parse_error(lexer, "Invalid digit in a binary number.\n");
						break;
					}
				}


				if accepted {
					old_value := digit_accumulator;

					// @Speed: I am sure Hacker's Delight has a faster way to do this?
					if old_value > overflow_check_lower_bound {
						numeric_flags |= .OVERFLOWED;
					}

					digit_accumulator *= base;

					pre_add := digit_accumulator;

					// Decimal scaling can cross the signed limit without overflowing u64.
					if (digit_accumulator > 0x7FFF_FFFF_FFFF_FFFF) && (base == 10) {
						result_can_only_be_u64_if_it_is_an_integer_at_the_end = true;
					}

					digit_accumulator += digit_value;
					if digit_accumulator < pre_add {
						numeric_flags |= .OVERFLOWED;
					}
				} else {
					break;
				}
			}
		}


		eat_character(lexer);
		cursor.* = c.(u8);
		cursor += 1;
	}

	cursor.* = "\0";

	if after_decimal_cursor {
		// @Incomplete: Sizing for float numbers!
		// The integer thing we do seems pretty successful, so floats should probably just work that way.

		// Note: string_to_float gives us a remainder string, so if we wanted to and felt it would work with all the required nuances, we could refactor to use that and simplify this code.

		t: string;
		t.data = buffer;
		t.count = cursor - buffer;
		f64_value := string_to_float64(t);

		// Decimal precision affects whether an unsuffixed literal defaults to float32 or needs float64.
		// Ignore trailing zeros and separators before counting significant digits; this approximation may still be more elaborate than necessary.
		significant_figures: s32;
		end := exponent_cursor;
		if !end {
			end = cursor;
		}

		while end > after_decimal_cursor {
			p := (end - 1).*;
			if (p != "0") && (p != "_") {
				break;
			}


			end -= 1;
		}

		begin := buffer;
		while begin < end {
			b := begin.*;
			if (b != "0") && (b != "_") && (b != ".") {
				break;	// We don't worry about +, -, etc.
			}


			begin += 1;
		}

		s := begin;
		while s < end {
			c := s.*;
			if (c >= "0") && (c <= "9") {
				significant_figures += 1;
			}

			s += 1;
		}

		// @Incomplete: Account for digits that come before the decimal.
		// Remove trailing zeroes.

		use_float64 := false;
		if significant_figures > 8 {	//HACK: Find the right thing here.  @Cleanup.
			use_float64 = true;
			result.value_flags |= .REQUIRES_FLOAT64_DUE_TO_SIGNIFICANT_DIGITS;
		} else {
			use_float64 |= has_a_big_exponent(f64_value);
		}

		if use_float64 {
			result.value_flags |= .REQUIRES_FLOAT64;
		} else {
			if significant_figures >= 8 {
				result.value_flags |= .DEFAULTS_TO_FLOAT64;
			}
		}

		result.float64_value = f64_value;
	} else {
		// We don't use 'buffer', as we translated it ourselves.
		result.integer_value = digit_accumulator;

		if result_can_only_be_u64_if_it_is_an_integer_at_the_end {
			// This can only be u64.
			// We don't have a special flag for this, so for now use HEX, though that will confuse Program_Print etc.

			// We can't put the HEX in the loop above because we don't want it to affect parsing.
			// We are just setting it to hack the output.

			//LATER: @Cleanup.

			numeric_flags |= .HEX;
		}
	}

	result.value_flags |= numeric_flags | .NUMBER;

	set_end_of_token(lexer, result);

	if numeric_flags & .OVERFLOWED && !(numeric_flags & .FLOAT) {
		report_parse_error(lexer, result, "Integer literal is too big.  All integer literals must fit into 64 bits.\n");
	}

	return result;
}

try_allocate_here_string :: (backing: *Materialisation_Backing, capacity: s64) -> (ok: bool, value: string) {
	if !backing {
		return true, alloc_string(capacity);
	}


	ok, bytes := try_materialised_array(backing, capacity, u8);
	return ok, xx bytes;
}

try_append_decoded_byte :: (backing: *Materialisation_Backing, bytes: *[..]u8, byte: u8) -> bool {
	if !try_reserve_materialised_item(backing, bytes) {
		return false;
	}


	array_add(bytes, byte);
	return true;
}

make_string_constant :: (lexer: *Lexer) -> *Token {
	result := get_unused_token(lexer);
	result.type = .STRING;

	eat_character(lexer);	// We only get here if we saw a single quote.
	source_start := lexer.input_cursor;
	source_end := source_start;

	builder: String_Builder;
	decoded: [..]u8;
	backing := lexer.materialisation_backing;
	while 1 {
		c := peek_next_character(lexer);
		eat_character(lexer);

		if c == {
			case #char "\"";
				source_end = lexer.input_cursor - 1;
				break;

			case EOF;
				source_end = lexer.input.count;
				report_parse_error(lexer, "End of file during string constant!\n");
				break;

			case #char "\n";
				source_end = lexer.input_cursor - 1;
				report_parse_error(lexer, "Newline in string constant!\n");
				break;

			case #char "\\";
				// @Robustness: add support for more escapes sequences.

				next := peek_next_character(lexer);
				if next == {
					case EOF;
						source_end = lexer.input.count;
						report_parse_error(lexer, "End of file during escape sequence in string constant!\n");
						break;

					case #char "n";		c = #char "\n";		eat_character(lexer);
					case #char "r";		c = #char "\r";		eat_character(lexer);
					case #char "t";		c = #char "\t";		eat_character(lexer);
					case #char "0";		c = 0;				eat_character(lexer);
					case #char "e";		c = 0x1B;/*ESC*/	eat_character(lexer);

					case #char "x";
						eat_character(lexer);
						// If get_hex_digit failed, we issued an error, so we don't worry about the value of c in that case.
						_, high := get_hex_digit(lexer, .ASCII_8_BIT);
						_, low	:= get_hex_digit(lexer, .ASCII_8_BIT);
						c = (high * 16 + low).(s16);

					case #char "d";
						eat_character(lexer);
						// get_decimal_digit returns -1 on failure.
						// If so, we issued an error, so we don't worry about the value of c.
						high := get_decimal_digit(lexer);
						if high >= 0 {
							middle := get_decimal_digit(lexer);
							if middle >= 0 {
								low := get_decimal_digit(lexer);
								if low < 0 {
									low = 0;
								}

								c = (high * 100 + middle * 10 + low).(s16);
								if c > 255 {
									l0 := lexer.current_line_number;
									l1 := l0;
									c0 := lexer.current_character_index - 3;
									c1 := lexer.current_character_index;
									report_parse_error(lexer, "Decimal value of %d exceeds the limit of 255.\n", c);
								}
							}
						}

					case #char "u"; #through;
					case #char "U";
						LEN_MAX :: 4;

						eat_character(lexer);

						num_digits: s32 = 4;
						type := Hex_Digit_Type.UNICODE_16;
						if next == #char "U" {
							num_digits = 8;
							type = .UNICODE_32;
						}

						value: u32;
						for i: 0..num_digits-1 {
							success, digit := get_hex_digit(lexer, type);
							if !success {
								break;
							}

							value <<= 4;
							value += digit;
						}

						buf: [LEN_MAX]u8;

						s: string;
						s.data = buf.data;

						character_utf32_to_utf8(value, *s);
						if backing {
							#if EVALUATE_STRING_ESCAPES {
								for s {
									if !try_append_decoded_byte(backing, *decoded, it) {
										return result;
									}
								}
							}
						} else {
							append(*builder, s);
						}


						source_end = lexer.input_cursor;

						continue;	// NOTE: Do not fall through to the bottom.

					case #char "\"";		c = #char "\"";		eat_character(lexer);
					case #char "\\";		c = #char "\\";		eat_character(lexer);
					case #char "%";			c = 31;				eat_character(lexer);	//HACK: Using ASCII 32 (unit separator) as a placeholder for '%'.

					case;
						report_parse_error(lexer, "Unknown escape sequence '\\%c' in string constant!", next);
						c = next;
						eat_character(lexer);
				}
		}

		source_end = lexer.input_cursor;
		// NOTE: In the case of Unicode characters, we continue rather than falling through to the bottom, so don't depend on that!
		if backing {
			#if EVALUATE_STRING_ESCAPES {
				if !try_append_decoded_byte(backing, *decoded, c.(u8)) {
					return result;
				}
			}
		} else {
			append(*builder, c.(u8));
		}
	}


	#if EVALUATE_STRING_ESCAPES {
		data: string;
		if backing {
			if decoded.count {
				if !try_append_decoded_byte(backing, *decoded, 0) {
					return result;
				}


				data = {data = decoded.data, count = decoded.count - 1};
			}
		} else {
			append(*builder, 0);
			data = builder_to_string(*builder);
			data.count -= 1;
		}


		if data.count {
			result.string_value = data;
		} else {
			// :EmptyStringLiteral
			// Later stages of the compiler require string literals to have null data pointers, so let's start early.
			result.string_value = "";
		}
	} else {
		// :EmptyStringLiteral
		// Later stages of the compiler require string literals to have null data pointers, so let's start early.
		result.string_value = "";
	}

	set_end_of_token(lexer, result);

	return result;
}

make_one_character_token :: (lexer: *Lexer, c: Token_Type) -> *Token {
	// Should be called after eat_character.
	// We subtract 1 from the starting character index to account for that.  @Speed

	result := get_unused_token(lexer);
	result.type = c;
	result.c0 -= 1;

	set_end_of_token(lexer, result);

	return result;
}

make_end_of_input_token :: (lexer: *Lexer) -> *Token {
	result := get_unused_token(lexer);
	result.type = .END_OF_INPUT;
	set_end_of_token(lexer, result);
	return result;
}

account_herestring_lines :: (lexer: *Lexer, token: *Token) {
	line := token.l1;
	assert(line != -1);
	assert(line >= lexer.previous_token_line_number);

	if line > lexer.previous_token_line_number {
		net_lines := (token.l1 - token.l0) + 1;
		lexer.nonblank_lines_processed += net_lines + 1;	// Extra +1 for herestring terminator.
		lexer.previous_token_line_number = line + 1;		// +1 for herestring terminator.
	}
}

eat_token :: (lexer: *Lexer) {
	assert(lexer.num_incoming_tokens > 0);

	assert(!(MAX_CONCURRENT_TOKENS & (MAX_CONCURRENT_TOKENS - 1)));	// Assert that it's a power of two.

	{	// @Simplify: a herestring is the only thing that can be multiline right now (I think), and it is handled in account_herestring_lines!
		token := *lexer.tokens[lexer.token_array_cursor];
		line := token.l1;
		assert(line != -1);
		assert(line >= lexer.previous_token_line_number);

		if line > lexer.previous_token_line_number {
			lexer.nonblank_lines_processed += (token.l1 - token.l0) + 1;
			lexer.previous_token_line_number = line;
		}
	}

	lexer.num_incoming_tokens -= 1;
	lexer.token_array_cursor = (lexer.token_array_cursor + 1) & (MAX_CONCURRENT_TOKENS - 1);
}

check_for_equals :: (lexer: *Lexer, c: Token_Type, augmented: Token_Type, eat := true, subtractor: s32 = 0) -> *Token {
	// subtractor is the base token width minus one, for ...reasons...  @Cleanup.
	result: *Token;
	if eat {
		eat_character(lexer);
	}

	next := peek_next_character(lexer);
	if next == #char "=" {
		eat_character(lexer);
		result = make_one_character_token(lexer, augmented);
		result.c0 -= (subtractor + 1);
	} else {
		result = make_one_character_token(lexer, c);
		result.c0 -= subtractor;
	}

	return result;
}

// Nested block comments treat an adjacent `/*` as another opener, even inside runs of slashes like `/////*`.
//LATER: If that spelling should instead be plain comment text, the opener test here needs a stricter boundary rule.
eat_input_due_to_block_comment :: (lexer: *Lexer) {
	comment_depth: s32 = 1;

	while comment_depth {
		c := peek_next_character(lexer);
		if c == {
			case EOF;
				report_parse_error(lexer, "End of input from within a comment.\n");		// XXX Do a real error message here...
				return;

			case #char "/";
				eat_character(lexer);
				c = peek_next_character(lexer);
				if c == #char "*" {
					eat_character(lexer);
					comment_depth += 1;
				}

			case #char "*";
				eat_character(lexer);
				c = peek_next_character(lexer);
				if c == #char "/" {
					eat_character(lexer);
					comment_depth -= 1;
				}

			case;
				eat_character(lexer);
		}
	}
}

eat_until_newline :: (lexer: *Lexer) {
	// Eat until newline or end-of-input or zero.
	#if SIMD_AVAILABLE {
		while lexer.input.count - lexer.input_cursor >= 64 && (lexer_simd_features(lexer) & .AVX512) != .NONE {
			mask := line_comment_avx512_stop_mask(lexer.input.data + lexer.input_cursor);
			advance := 64;
			if mask {
				#asm {
					bsf advance, mask;
				}
			}

			lexer.input_cursor += advance;
			lexer.current_character_index += advance.(s32);
			if mask {
				return;
			}
		}


		newline: u32 = 0x0A0A0A0A;
		while lexer.input.count - lexer.input_cursor >= 32 && (lexer_simd_features(lexer) & .AVX2) != .NONE {
			data := lexer.input.data + lexer.input_cursor;
			mask: u32;
			#asm AVX, AVX2 {
				movd newlines:, newline;
				pbroadcastd.y newlines, newlines;
				movdqu.y characters:, [data];
				pcmpeqb.y newlines, newlines, characters;
				pxor.y zeroes:, zeroes, zeroes;
				pcmpeqb.y zeroes, zeroes, characters;
				por.y newlines, newlines, zeroes;
				pmovmskb.y mask, newlines;
				zeroupper;
			}

			advance: u32 = 32;
			if mask {
				#asm {
					bsf.d advance, mask;
				}
			}

			lexer.input_cursor += advance;
			lexer.current_character_index += advance.(s32);
			if mask {
				return;
			}
		}


		while lexer.input.count - lexer.input_cursor >= LEXER_SIMD_WIDTH {
			data := lexer.input.data + lexer.input_cursor;
			mask: u32;
			#asm {
				movd newlines:, newline;
				pshufd.x newlines, newlines, 0;
				movdqu.x characters:, [data];
				pcmpeqb.x newlines, characters;
				pxor.x zeroes:, zeroes;
				pcmpeqb.x zeroes, characters;
				por.x newlines, zeroes;
				pmovmskb.x mask, newlines;
			}

			advance: u32 = xx LEXER_SIMD_WIDTH;
			if mask {
				#asm {
					bsf.d advance, mask;
				}
			}

			lexer.input_cursor += advance;
			lexer.current_character_index += advance.(s32);
			if mask {
				return;
			}
		}
	}


	c: s32;
	while 1 {
		c = peek_next_character(lexer);
		if (!c
			|| c == #char "\n"
			|| c == EOF
		) {
			break;
		}


		eat_character(lexer);
	}
}

compose_new_token :: (lexer: *Lexer) -> *Token {
	result: *Token;

	#if ENABLE_TRIVIA {
		trivia_start := lexer.input_cursor;
		token_start		:= lexer.input_cursor;

		defer {
			if result && !result.original_text.data {
				set_token_source(lexer, result, trivia_start, token_start, lexer.input_cursor);
			}
		}
	}

	// Skip the UTF-8 BOM if present at the beginning of the input.
	if lexer.input_cursor == 0 && lexer.input.count >= 3 && slice(lexer.input, 0, 3) == "\xEF\xBB\xBF" {
		lexer.input_cursor = 3;
	}

	while 1 {
		// We used to recurse by calling compose_new_token further, but that is not so great.
		// At least in theory you could compose an input that would cause a stack overflow.
		// So instead, we loop, and return when we find a good token.

		c := peek_next_character(lexer);

		while (c != EOF) && is_space(c.(u8)) {	// @Cleanup
			eat_character(lexer);
			c = peek_next_character(lexer);
		}

		#if ENABLE_TRIVIA {
			token_start = lexer.input_cursor;
		}

		if c == EOF {
			result = make_end_of_input_token(lexer);
			return result;
		}


		if starts_identifier(c.(u8)) {
			result = make_ident_or_keyword(lexer);
			return result;
		}


		if c == #char "`" {
			eat_character(lexer);
			c = peek_next_character(lexer);
			if c == EOF || !starts_identifier(c.(u8)) {
				report_parse_error(lexer, "Expected an identifier after '`'.\n");
			}

			result = make_ident_or_keyword(lexer);	// Should return an empty ident if we parse errored above.
			if (result.type == .IDENT) || (result.type == .KEYWORD_DEFER) || (result.type == .KEYWORD_RETURN) || (result.type == .KEYWORD_OPERATOR) || (result.type == .KEYWORD_PUSH_CONTEXT) {
				result.ident_is_backticked = true;
			} else {
				report_parse_error(
					lexer,
					"Expected an identifier after '`', but '%s' is a keyword.\n",
					result.ident_value.name
				);
			}

			return result;
		}

		if c == #char "." {
			// Check for double-dot...but if it is not specifically double-dot then it might be a single-dot, and it might be a floating-point number...

			eat_character(lexer);
			type: Token_Type = 0;
			c = peek_next_character(lexer);
			if c == {
				case #char ".";		type = .DOUBLE_DOT;
				case #char "*";		type = .POSTFIX_DEREFERENCE;
				case #char "[";		type = .BEGIN_ARRAY_LITERAL;
				case #char "{";		type = .BEGIN_STRUCT_LITERAL;
			}

			if type {
				eat_character(lexer);
				result = make_one_character_token(lexer, type);
				result.c0 -= 1;		// Include the previous dot.
				return result;
			}


			if c != EOF && is_digit(c.(u8)) {
				unwind_one_character(lexer);	// Get the '.' back.
				result = make_number(lexer);
				return result;
			}


			result = make_one_character_token(lexer, #char ".");
			return result;
		}


		if starts_number(c.(u8)) {
			result = make_number(lexer);
			return result;
		}


		if c == {
			case #char "(";
				eat_character(lexer);
				// Check for prefix dereference pattern (.*)
				remaining := lexer.input.count - lexer.input_cursor;
				if (remaining >= 3
					&& lexer.input.data[lexer.input_cursor]		== "."
					&& lexer.input.data[lexer.input_cursor + 1]	== "*"
					&& lexer.input.data[lexer.input_cursor + 2]	== ")"
				) {
					eat_character(lexer);
					eat_character(lexer);
					eat_character(lexer);
					result = make_one_character_token(lexer, .PREFIX_DEREFERENCE);
					result.c0 -= 3;
				} else {
					result = make_one_character_token(lexer, c.(Token_Type));
				}

			case #char ")";	#through;
			case #char ";";	#through;
			case #char "[";	#through;
			case #char "]";	#through;
			case #char "'";	#through;
			case;
				eat_character(lexer);
				result = make_one_character_token(lexer, c.(Token_Type));

			case UTF8_E2_LEAD_BYTE;
				orig_pos := lexer.input.data + lexer.input_cursor;

				u, consumed_length, conv_result := character_utf8_to_utf32(orig_pos, lexer.input.count - lexer.input_cursor);

				if conv_result == .CONVERSION_OK {
					lexer.input_cursor += consumed_length;
					lexer.current_character_index += consumed_length.(s32);

					if u == {
						case UNICODE_ZERO_WIDTH_SPACE;
							// @Cleanup interp.report(REPORT_WARNING, lexer, null, "Illegal Unicode zero-width space found in the program text.  This could be a problem with pasting the data from another source.\n");
							continue;

						case UNICODE_LEFT_TO_RIGHT_ISOLATE;		#through;
						case UNICODE_RIGHT_TO_LEFT_ISOLATE;		#through;
						case UNICODE_FIRST_STRONG_ISOLATE;		#through;
						case UNICODE_LEFT_TO_RIGHT_EMBEDDING;	#through;
						case UNICODE_RIGHT_TO_LEFT_EMBEDDING;	#through;
						case UNICODE_LEFT_TO_RIGHT_OVERRIDE;	#through;
						case UNICODE_RIGHT_TO_LEFT_OVERRIDE;	#through;
						case UNICODE_POP_DIRECTIONAL_ISOLATE;	#through;
						case UNICODE_POP_DIRECTIONAL_FORMATTING;
							// @Cleanup interp.report(REPORT_WARNING, lexer, null, "Illegal Unicode directional-formatting character found in the program text.  This could be a problem with pasting the data from another source.\n");
							continue;

						case;
							report_parse_error(lexer, "Unicode characters in this range are not supported by the parser at lexer time.  (Offending character code was U+%x.\n", u);
							continue;
					}


					result = make_one_character_token(lexer, u.(Token_Type));
				} else {
					report_parse_error(lexer, "Attempted to parse a Unicode character here, but was unable to read a whole valid character.\n");
					result = make_one_character_token(lexer, 0);	// @Cleanup?
				}

			case #char "#";
				eat_character(lexer);
				if lexer.current_character_index == 2 {		// @Cleanup: Why 2 instead of 1?  I guess the index is 1 after the character we are peeking?
					c := peek_next_character(lexer);
					if c == #char "!" {
						// It's a hashbang - skip the whole line.
						eat_until_newline(lexer);
						continue;
					}
				}


				result = make_one_character_token(lexer, c.(Token_Type));

			case #char "&";
				eat_character(lexer);
				other_c := peek_next_character(lexer);
				if other_c == #char "&" {
					eat_character(lexer);
					result = check_for_equals(lexer, .LOGICAL_AND, .LOGICAL_AND_EQUALS, false, 1);
				} else {
					result = check_for_equals(lexer, c.(Token_Type), .BITWISE_AND_EQUALS, false);
				}

			case #char "|";
				eat_character(lexer);
				other_c := peek_next_character(lexer);
				if other_c == #char "|" {
					eat_character(lexer);
					result = check_for_equals(lexer, .LOGICAL_OR, .LOGICAL_OR_EQUALS, false, 1);
				} else {
					result = check_for_equals(lexer, c.(Token_Type), .BITWISE_OR_EQUALS, false);
				}

			case #char "+";
				result = check_for_equals(lexer, c.(Token_Type), .PLUSEQUALS);

			case #char "-"; {
				eat_character(lexer);

				next := peek_next_character(lexer);
				if next == #char ">" {
					eat_character(lexer);
					result = make_one_character_token(lexer, .RIGHT_ARROW);
					result.c0 -= 1;
				} else if next == #char "-" {
					eat_character(lexer);
					next = peek_next_character(lexer);

					if next == #char "-" {
						eat_character(lexer);
						result = make_one_character_token(lexer, .TRIPLE_MINUS);
						result.c0 -= 2;
					} else {
						result = make_one_character_token(lexer, .DOUBLE_MINUS);
						result.c0 -= 1;
					}
				} else {
					unwind_one_character(lexer);	//HACK: because check_for_equals calls eat_character immediately.
					result = check_for_equals(lexer, c.(Token_Type), .MINUSEQUALS);
				}
			}

			case #char "*";
				result = check_for_equals(lexer, c.(Token_Type), .TIMESEQUALS);

			case #char "%";
				result = check_for_equals(lexer, c.(Token_Type), .MODEQUALS);

			case #char "\\"; {
				eat_character(lexer);

				next := peek_next_character(lexer);
				if next == #char "%" {
					eat_character(lexer);
					result = make_one_character_token(lexer, .IDENT);
					result.c0 -= 1;
					result.ident_value.name = lexer.identifier_handler(lexer, "\\%", "\\%");
				} else {
					result = make_one_character_token(lexer, c.(Token_Type));
				}
			}

			case #char "/";
				eat_character(lexer);

				c = peek_next_character(lexer);
				if c == {
					case #char "/";
						eat_character(lexer);
						eat_until_newline(lexer);
						continue;

					case #char "*";
						eat_character(lexer);
						eat_input_due_to_block_comment(lexer);
						continue;

					case #char "=";
						eat_character(lexer);
						result = make_one_character_token(lexer, .DIVEQUALS);
						result.c0 -= 1;

					case;
						result = make_one_character_token(lexer, #char "/");
				}

			case #char "!";
				result = check_for_equals(lexer, c.(Token_Type), .ISNOTEQUAL);

			case #char ",";
				eat_character(lexer);

				next := peek_next_character(lexer);
				if next == #char "," {
					eat_character(lexer);
					result = make_one_character_token(lexer, .DOUBLE_COMMA);
					result.c0 -= 1;
				} else {
					result = make_one_character_token(lexer, #char ",");
				}

			case #char "="; {
				eat_character(lexer);

				next := peek_next_character(lexer);
				if next == #char "=" {
					eat_character(lexer);

					next = peek_next_character(lexer);
					if next == #char "=" {
						eat_character(lexer);
						result = make_one_character_token(lexer, .TRIPLE_EQUALS);
						result.c0 -= 2;
					} else {
						result = make_one_character_token(lexer, .ISEQUAL);
						result.c0 -= 1;
					}
				} else if next == #char ">" {
					eat_character(lexer);
					result = make_one_character_token(lexer, .QUICK_LAMBDA);
					result.c0 -= 1;
				} else {
					result = make_one_character_token(lexer, #char "=");
				}
			}

			case #char "^"; {
				eat_character(lexer);
				result = check_for_equals(lexer, c.(Token_Type), .BITWISE_XOR_EQUALS, false);
			}

			case #char "~";
				eat_character(lexer);
				result = make_one_character_token(lexer, .BITWISE_NOT);

			case #char "<"; {
				eat_character(lexer);

				next := peek_next_character(lexer);
				if next == #char "<" {
					eat_character(lexer);

					next := peek_next_character(lexer);
					if next == #char "<" {
						eat_character(lexer);
						result = check_for_equals(lexer, .ROTATE_LEFT, .ROTATE_LEFT_EQUALS, false, 2);
					} else {
						result = check_for_equals(lexer, .SHIFT_LEFT, .SHIFT_LEFT_EQUALS, false, 1);
					}
				} else {
					result = check_for_equals(lexer, c.(Token_Type), .LESSEQUALS, false);
				}
			}
			case #char ">"; {
				eat_character(lexer);
				next := peek_next_character(lexer);
				if next == #char ">" {
					eat_character(lexer);

					next := peek_next_character(lexer);
					if next == #char ">" {
						eat_character(lexer);
						result = check_for_equals(lexer, .ROTATE_RIGHT, .ROTATE_RIGHT_EQUALS, false, 2);
					} else {
						result = check_for_equals(lexer, .SHIFT_RIGHT, .SHIFT_RIGHT_EQUALS, false, 1);
					}
				} else {
					result = check_for_equals(lexer, c.(Token_Type), .GREATEREQUALS, false);
				}
			}

			case #char "?";
				eat_character(lexer);
				result = make_one_character_token(lexer, #char "?");

			case #char "{";
				eat_character(lexer);
				result = make_one_character_token(lexer, #char "{");

			case #char "$";
				eat_character(lexer);

				doubled := false;
				other_c := peek_next_character(lexer);
				if other_c == #char "$" {
					eat_character(lexer);
					doubled = true;
				}

				if doubled {
					result = make_one_character_token(lexer, .DOUBLE_DOLLAR);
					result.c0 -= 1;		//HACK: !
				} else {
					result = make_one_character_token(lexer, #char "$");
				}

			case #char "@";
				eat_character(lexer);

				other_c := peek_next_character(lexer);
				if other_c == #char "\"" {
					result = make_string_constant(lexer);
					if !result {
						break;
					}


					//HACK: Overwrite this to a Note token.
					// This will change later when we do structured notes, probably.

					result.type = .NOTE;
					copy_token_name(lexer, result.string_value, result);

					return result;
				}


				result = make_note(lexer);	// Old-style note where we just parse from the @ until whitespace.
				return result;

			case #char "\"";
				result = make_string_constant(lexer);

			case UTF8_NON_BREAKING_SPACE_LEAD_BYTE;
				eat_character(lexer);

				other_c := peek_next_character(lexer);
				if other_c == UTF8_NON_BREAKING_SPACE_TRAIL_BYTE {
					/*
					if (!did_nbsp_warning) {	//LATER: decide if we want these errors as an option?
						// Don't spam!
						interp.report(REPORT_WARNING, this, null, "A Unicode non-breaking space character is here, outside of a string.  Skipping.\n");
						did_nbsp_warning = true;
					}
					*/

					eat_character(lexer);
					continue;
				}


				result = make_one_character_token(lexer, c.(Token_Type));
		}

		assert(result != null);
		return result;
	}
}

peek_token :: (lexer: *Lexer, lookahead_index: s32) -> *Token {
	assert(lookahead_index <	MAX_CONCURRENT_TOKENS);
	assert(lookahead_index >= 0);

	if lookahead_index == 0 {
		return peek_next_token(lexer);
	}


	while lexer.num_incoming_tokens <= lookahead_index {
		if lexer.reported_error {
			eof := *lexer.eof_token;
			set_end_of_token(lexer, eof);
			eof.l0 = eof.c0;
			eof.l1 = eof.c1;
			return eof;
		}


		compose_new_token(lexer);
		lexer.num_incoming_tokens += 1;
	}

	index := (lexer.token_array_cursor + lookahead_index) & (MAX_CONCURRENT_TOKENS - 1);
	return *lexer.tokens[index];
}

#scope_file

initLexer :: (lexer: *Lexer, input: string, should_free_input: bool) {
	if lexer.should_free_input {
		free(lexer.input);
	}

	lexer.input = input;
	lexer.input_cursor = 0;
	lexer.should_free_input = should_free_input;

	lexer.current_line_number = 1;
	lexer.current_character_index = 1;
	lexer.previous_token_line_number = 0;
	//did_nbsp_warning = false;

	// @Incomplete: Push these tokens until later?
	lexer.num_incoming_tokens = 0;	// @Leak of whatever tokens were waiting.
}

#scope_export

set_input_from_string :: (lexer: *Lexer, input: string) {
	initLexer(lexer, input, false);
}

set_input_from_file :: (lexer: *Lexer, file_path: string) -> bool {
	// File input is lexer-owned and released on reset; optional identifier storage must copy names out of that buffer so retained names survive the reset.
	//LATER: @Speed: Use some heuristic to size the storage so we don't pay for expansions?

	assert(file_path != "");


	value, success := read_entire_file(file_path, true, true);
	if !success {
		return false;
	}


	initLexer(lexer, value, true);
	return true;
}

has_a_big_exponent :: inline (value: float64) -> bool {
	// Return true if this is exponent too big to fit into float32.
	union {
		_f64: float64;
		_s64: s64;
	};

	_f64 = value;

	exponent := (_s64 >> 52) & 0x7FF;

	if exponent && exponent != 0x7FF {
		exponent -= 1023;
		return exponent > 127 || exponent < -126;
	}


	return false;
}
