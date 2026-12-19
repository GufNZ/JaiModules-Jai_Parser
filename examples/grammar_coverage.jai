// Checks authored grammar cases and tracks which keywords occur in their parser inputs.
// Separate grammar entry points make missing coverage visible even when a construct parses in a different context.

#import "Basic";

Parser :: #import "Jai_Parser"(ENABLE_TRIVIA = true);

FIRST_KEYWORD :: Parser.Token_Type.__FIRST_KEYWORD.(int);
LAST_KEYWORD :: Parser.Token_Type.__LAST_KEYWORD.(int);
Keyword_Coverage :: [LAST_KEYWORD - FIRST_KEYWORD + 1]bool;

// Pairs authored source and its parser entry point with the expected status and diagnostics.
Grammar_Case :: struct {
	name: string;
	source: string;
	// Selects the parser entry point so a fragment is not mistaken for a whole file.
	form: enum {
		FILE;				// Parse a complete source file.
		BLOCK;				// Parse a statement block.
		EXPRESSION;			// Parse an expression fragment.
		DECLARATION;		// Parse one declaration.
		DECLARATION_BLOCK; // Parse a declaration block.
	};
	status: Parser.Parse_Status = .COMPLETE;
	diagnostics: []type_of(Parser.Parse_Diagnostic.kind);
	declaration_name: string;
}

main :: () {
	failed := 0;
	keywords: Keyword_Coverage;
	for CASES {
		if !check_case(it, *keywords) {
			failed += 1;
		}
	}

	for OPERATOR_NAMES {
		source := tprint("operator % :: (left: int, right: int) -> int {}", it);
		if !check_case(.{name = it, source = source, form = .DECLARATION, declaration_name = it}, *keywords) {
			failed += 1;
		}
	}

	total := CASES.count + OPERATOR_NAMES.count;
	print("Grammar coverage: %/% authored cases passed.\n", total - failed, total);
	missing_keywords := 0;
	for keywords {
		if !it {
			print("No clean grammar fixture for %.\n", (FIRST_KEYWORD + it_index).(Parser.Token_Type));
			missing_keywords += 1;
		}
	}

	print("Keyword coverage: %/%.\n", keywords.count - missing_keywords, keywords.count);
	assert(!failed && !missing_keywords);
}

check_case :: (fixture: Grammar_Case, keywords: *Keyword_Coverage) -> bool {
	parsed: Parser.Parsed_Source;
	if fixture.form == {
		case .FILE;
			parsed = Parser.parse_file(fixture.source);
		case .BLOCK;
			parsed = Parser.parse_block(fixture.source);
		case .EXPRESSION;
			parsed = Parser.parse_expression(fixture.source);
		case .DECLARATION;
			parsed = Parser.parse_declaration(fixture.source);
		case .DECLARATION_BLOCK;
			parsed = Parser.parse_declaration_block(fixture.source);
	}
	defer Parser.release_parser_names(*parsed);
	defer Parser.release_parser_tree(*parsed);

	diagnostics_match := parsed.diagnostics.count == fixture.diagnostics.count;
	if diagnostics_match {
		for fixture.diagnostics {
			if parsed.diagnostics[it_index].kind != it {
				diagnostics_match = false;
				break;
			}
		}
	}

	name_matches := !fixture.declaration_name.count
		|| parsed.root && parsed.root.kind == .DECLARATION && parsed.root.(*Parser.Parser_Declaration).name == fixture.declaration_name;
	if (parsed.root
		&& parsed.status == fixture.status
		&& diagnostics_match
		&& name_matches
		&& Parser.reconstruct_source(*parsed) == fixture.source
	) {
		if !fixture.diagnostics.count {
			for parsed.tokens {
				keyword := it.type.(int);
				if keyword >= FIRST_KEYWORD && keyword <= LAST_KEYWORD {
					keywords.*[keyword - FIRST_KEYWORD] = true;
				}
			}
		}

		return true;
	}


	print("%: %\n", fixture.name, parsed.status);
	for parsed.diagnostics {
		token := Parser.token_at(*parsed, it.span.first);
		if token {
			print("\tLine %: ", token.l0);
		}
		print("%: expected %, found %: %\n", it.kind, it.expected_token, it.actual_token, it.message);
	}

	return false;
}

OPERATOR_NAMES :: string.[
	"+", "-", "*", "/", "%", "<", ">", "!", "~", "&", "|", "^",
	"==", "!=", "<=", ">=", "&&", "||", "<<", ">>", "<<<", ">>>",
	"+=", "-=", "*=", "/=", "%=", "<<=", ">>=", "<<<=", ">>>=", "&=", "|=", "^=", "&&=", "||=",
	"[]", "[]=", "*[]",
];

// Parse syntax in its original context without executing directives or resolving external declarations.
CASES :: Grammar_Case.[
	.{name = "empty file", source = ""},
	.{name = "empty block", form = .BLOCK, source = "{}"},
	.{name = "literals, trivia and declaration terminators", source = #string JAI
// Line comment.
/* Outer /* nested */ comment. */
decimal := 1_000;
hexadecimal := 0xDEAD_BEEF;
binary := 0b1010;
floating := 1.25e-3;
leading_dot := .5;
float_bits := 0h3F800000;
negative := -42;
quoted := "quote: \" and newline: \n";
character :: #char "a";
enabled := true;
disabled := false;
pointer := null;
unset := ---;
text :: #string END
Here string without an explicit terminator.
END
next_text :: #string DONE
Here string with an explicit terminator.
DONE
;
JAI
	},
	.{name = "byte order mark", source = "\xEF\xBB\xBFvalue :: 1;\r\n"},
	.{name = "here string with carriage returns", form = .EXPRESSION, source = "#string,cr END\nbody\n\n\r\nEND"},
	.{name = "here string with percent escape", form = .EXPRESSION, source = "#string,\\% END\n%\\%\nEND"},
	.{name = "declarations, arrays and procedure types", source = #string JAI
value: int;
initialised: int = 0;
inferred := value;
constant :: 42;
typed_constant: int : 42;
uninitialised: int = ---;
external_value: int #elsewhere;
first, second := 1, 2;
third, fourth: int;
fifth, sixth: int = 1, 2;
seventh, eighth: int = ---;
ptr: **int;
fixed: [4]int;
view: []int;
dynamic: [..]int;
callback: (int, *int, []int) -> (int, bool);
empty_returns: () -> ();
context_type: #Context;
Distinct :: #type,distinct int;
Subtype :: #type,isa int;
JAI
	},
	.{name = "aggregate literals and postfix expressions", form = .BLOCK, source = #string JAI
{
	typed_array := int.[1, 2,];
	array := .[1, 2];
	empty_array := .[];
	typed_record := Pair.{left = 1, right = 2};
	positional_record := Pair.{1, 2};
	record := .{left = 1, right = 2};
	empty_record := .{};
	result := (factory())(1, name = 2,, allocator = context.allocator).items[0].(int).*;
	result = cast(int) result;
	result = cast,no_check(int) result;
	result = cast,truncate(int) result;
	result = cast,force(int) result;
	result = cast,very_force(int) result;
	result = xx result;
	result = inline compute();
	result = no_inline compute();
	result = size_of(type_of(result));
	result = align_of(int);
	work(is_constant(result), code_of(result), type_info(int), initializer_of(Pair));
	work(,, allocator = context.allocator);
	work(1,, context.allocator);
}
JAI
	},
	.{name = "scoped statements and return modifiers", form = .BLOCK, source = #string JAI
{
	defer work();
	defer { work(); }
	defer,scope(#scope_ident(value)) work();
	defer,scope(target) { work(); }
	push_context context {}
	push_context,defer_pop context;
	push_context,defer_pop(#scope_current) context;
	push_context,defer_pop(#scope_parent());
	return;
	return 1;
	return 1, 2;
	return,invoker;
	return,invoker 1;
	return,invoker 1, 2;
	return,macro_constant;
	return,macro_constant 1;
	return,macro_constant 1, 2;
}
JAI
	},
	.{name = "unary, comparison and arithmetic operators", form = .BLOCK, source = #string JAI
{
	work(+a, -a, !a, ~a, *a, (.*)a, .member);
	work(a + b, a - b, a * b, a / b, a % b);
	work(a == b, a != b, a < b, a <= b, a > b, a >= b);
	work(a && b, a || b, a & b, a | b, a ^ b);
	work(a << b, a >> b, a <<< b, a >>> b);
	a = b;
	a += b; a -= b; a *= b; a /= b; a %= b;
	a &= b; a |= b; a ^= b; a &&= b; a ||= b;
	a <<= b; a >>= b; a <<<= b; a >>>= b;
	a, b = 1, 2;
	items[0], state.field += 1, 2;
	a = , fresh := pair();
	other:, b = pair();
}
JAI
	},
	.{name = "if, switch, static branches and ifx", form = .BLOCK, source = #string JAI
{
	if ready work();
	if (ready) { work(); } else if other work(); else { stop(); }
	if item == {} then work();
	if (item == {field = 1}) then work();
	if #complete value == {
		case .ONE;
			work();
			#through;
		case .TWO;
			stop();
		case;
	}
	if value == {
	}
	#if enabled { work(); } else stop();
	constant :: #ifx enabled then 1 else 2;
	both := ifx ready then 1 else 2;
	then_only := ifx ready then 1;
	else_only := ifx ready else 2;
	neither := ifx ready;
	blocks := ifx ready then { 1; } else { 2; }
}
JAI
	},
	.{name = "while, for variants and loop control", form = .BLOCK, source = #string JAI
{
	while ready work();
	while (ready) { break; }
	while outer := ready { continue outer; break outer; }
	for values work(it);
	for item: values { work(item); }
	for item, index: values { work(item, index); remove; continue; }
	for 1..3 work(it);
	for item: first..last { work(item); }
	for < values work(it);
	for * values work(it);
	for < * :utf8_iter item, index: text { work(item, index); }
	for <* :utf8_iter text work(it_index);
	for :utf8_iter text work(it);
	for <=reverse values work(it);
	for *=pointer_mode values work(it);
	for *=pointer_mode, <=reverse :utf8_iter item: text work(item);
	for <=reverse, *=pointer_mode item: values work(item);
	for * <=reverse values work(it);
	for < *=pointer_mode values work(it);
}
JAI
	},
	.{name = "procedures, quick lambdas and operators", source = #string JAI
empty :: () {};
named :: (using state: State, value: int = 0, rest: ..int) -> (first: int, second: bool) { return 1, true; }
generic :: ($baked: int, $$auto: int, value: $T, other: $U/interface Constraint) -> T { return value; }
restricted :: (value: $T/Number) -> T { return value; }
filtered :: (using,except(x, y) source: Point, using,only(z) other: Point, using,map(rename) mapped: Point) {}
expanded :: (body: Code = #caller_code) #expand { #insert body; }
fast :: inline () #compile_time { return; }
slow :: no_inline () { return; }
ccall :: () #no_context #c_call { return; }
external :: (value: int) -> int #foreign library "exported_symbol";
external_default :: () #foreign library;
elsewhere :: () #elsewhere;
old :: () #deprecated "Use empty instead." {}
debug :: () #dump #no_debug {}
special :: () #compiler #intrinsic #entry_point #entry_point_hook #symmetric #no_call {}
zero := () => 1;
one := value => value;
parenthesised := (value) => value;
multiple := (left, right) => { return left + right; };
operator + :: (left: Pair, right: Pair) -> Pair { return left; }
operator - :: (value: Pair) -> Pair { return value; }
for_expansion :: (values: []int, body: Code, flags: For_Flags, iterators: Scope, body_scope: Scope) #expand {
	for it, it_index: values {
		#scope_bind(iterators)(it, it_index);
		defer,scope(body_scope) finish_iteration(it);
		#insert,scope(body_scope) (remove={ erase(it_index); }) body;
	}
}
JAI
	},
	.{name = "aggregates, layout modifiers and using filters", source = #string JAI
Base :: struct { field: int; }
Pair :: struct($T: Type, count: int = 2) #align 16 #no_padding {
	left: T;
	right: T;
	left = 1;
	constant :: 42;
	#if count > 1 { more: [count]T; } else less: T;
}
Alternate :: union { value: int; bits: u64; }
Layout :: struct #foreign #type_info_none #type_info_no_size_complaint #type_info_procedures_are_void_pointers { value: int; }
Container :: struct {
	#as using base: Base;
	using #as other: Base;
	using,only(field) filtered: Base;
	using,except(field, other) omitted: Base;
	using,map(rename) mapped: Base;
}
Kind :: enum u16 #complete { ONE; TWO :: 2; #if enabled { THREE; } else FOUR; }
Flags :: enum_flags u32 #specified { FIRST :: 1; SECOND :: 2; }
JAI
	},
	.{name = "using statements", form = .BLOCK, source = #string JAI
{
	using value;
	using Macro();
	using local: State;
	using,except(first, second) value;
	using,only names value;
	using,only .["first"] value;
	using,only #run get_names() value;
	using,map(rename) value;
	using enum u16 { FIRST; SECOND; }
	using enum { THIRD; };
}
JAI
	},
	.{name = "standalone declaration", form = .DECLARATION, source = "#no_reset value: int #align 16; @Tag(1)"},
	.{name = "standalone declaration block", form = .DECLARATION_BLOCK, source = "{ #scope_file #add_context token: string; }"},
	.{name = "standalone grouped expression", form = .EXPRESSION, source = "(value + 1) * 2"},
	.{name = "imports, loads, libraries and visibility", source = #string JAI
#scope_module
#import "Basic";
using Named :: #import "Named";
using,only(first) Filtered :: #import "Filtered";
Parametric :: #import "Parametric"(debug = true)(feature = false);
File :: #import,file "relative.jai";
Directory :: #import,dir "relative";
Text :: #import,string "value :: 1;";
#import,string #string END
other :: 2;
END
;
#load "local.jai";
Data :: #bytes source;
#scope_export
Library :: #library "Example";
System :: #library,system "System";
Dynamic :: #library,no_static_library "Dynamic";
Linked :: #library,link_always "Linked";
#scope_file
#placeholder Pending;
#if enabled { feature :: 1; } else feature :: 0;
JAI
	},
	.{name = "module parameters, context, overlays and metadata", source = #string JAI
#module_parameters(DEBUG := false)(PROGRAM_DEBUG := false) { setup(); }
#add_context token: string;
#overlay (value) bits: u64;
#overlay (value) using alias;
#poke_name Module Renamed;
#program_export #no_reset retained: int #align 16; @Tag(42)
#program_export "public_entry" entry :: () #c_call {}
choose :: (value: $T) -> T #modify { return true; } { return value; }
JAI
	},
	.{name = "source queries and compile-time baking", form = .BLOCK, source = #string JAI
{
	plain := #this;
	selected := #this(args);
	path := #filepath;
	caller := #caller_code;
	loc := #location(value);
	here := #location();
	origin := #caller_location;
	name := #procedure_name(target);
	is_present := #exists(value, ready);
	procedure := #procedure_of_call target(1, **float);
	constants := #bake_constants specialize(value);
	arguments := #bake_arguments specialize(value);
}
JAI
	},
	.{name = "scope operands, bindings and scoped inserts", form = .BLOCK, source = #string JAI
{
	current := #scope_current;
	caller := #scope_caller;
	identifier := #scope_ident(value);
	arguments := #scope_arguments(proc);
	returns := #scope_returns(proc);
	constants := #scope_constants(Thing);
	body := #scope_body(proc);
	parent := #scope_parent();
	outer := #scope_parent(body);
	scope := #scope_make(#scope_parent(body));
	#scope_bind(scope)(it, it_index);
	#insert body;
	#insert,scope() body;
	#insert,scope(scope) body;
	#insert,scope(#scope_parent(scope)) (remove={ removed(); }) body;
	#insert(break=break outer, continue=continue outer, remove=#assert(false)) body;
	#insert -> string { return "x *= x;"; }
	#insert -> Code { return #code x = x + 1; }
}
JAI
	},
	.{name = "code, run and assertion directives", form = .BLOCK, source = #string JAI
{
	expression := #code value + 1;
	declaration := #code value: int = 1;
	constant := #code VALUE :: 1;
	body := #code { work(); };
	empty := #code,null;
	typed := #code,typed value;
	#run compute();
	#run { compute(); }
	#run,stallable compute();
	#run,stallable { compute(); }
	#run,host compute();
	#run,host { compute(); }
	computed :: #run -> []string { return .["ready"]; }
	#assert ready;
	#assert ready "not ready";
}
JAI
	},
	.{name = "assembly features, registers, sizes and operands", form = .BLOCK, source = #string JAI
{
	#asm AVX, AVX2 {}
	#asm {
		dst:;
		base: gpr;
		pinned: gpr === 15;
		alias === base;
		mov.8 byte:, 255;
		mov.16 word:, -127;
		mov.32 result:, +0x2A;
		mov.64 dst, -10.5;
		popcnt?BITS dst, value;
		popcnt?T dst, value;
		mov dst, [base];
		mov dst, [base + index];
		mov dst, [base + index*8 - 10];
		mov dst, [base + index*(SCALE + 1) + (OFFSET * 2)];
		mov dst, (MY_CONSTANT + 1);
		mov dst, src: gpr === 9;
		vload dst, [base]!;
		vop a!, b!n, c!d, d!u, e!z;
		vadd dst & mask, src &* mask;
	}
	#if enabled #asm { mov dst, src; } else #asm { add dst, src; }
}
JAI
	},
	.{name = "editor-only wildcard", form = .EXPRESSION, source = "#wildcard"},
	.{name = "editor-only generic bake", form = .EXPRESSION, source = "#bake specialize(value)"},
	.{
		name = "deprecated backticked names",
		form = .BLOCK,
		source = "{ `legacy := 1; work(`legacy); }",
		diagnostics = .[.DEPRECATED_BACKTICK_IDENTIFIER, .DEPRECATED_BACKTICK_IDENTIFIER],
	},
	.{
		name = "removed backticked statements",
		form = .BLOCK,
		source = "{ `defer work(); `push_context,defer_pop context; `return 1; }",
		status = .RECOVERED,
		diagnostics = .[.REMOVED_BACKTICK_STATEMENT, .REMOVED_BACKTICK_STATEMENT, .REMOVED_BACKTICK_STATEMENT],
	},
];
