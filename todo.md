# Jai Parser Plan

## Goal

Build a parser for Jai source that:

- Produces a syntax tree equivalent to the compiler's user-visible `Code_*` AST where practical.
- Preserves enough information to reproduce the input byte-for-byte when `ENABLE_TRIVIA` is enabled.
- Can eventually perform semantic analysis comparable to the compiler.
- Can recover from and resume parsing incomplete source for editor use.

The first milestone is expression parsing, followed by declarations and complete files.

## Current Design Decisions

- Expose parser-owned names such as `Parser_Node` and `Parser_If`, keeping them distinct from `Compiler.Code_Node` and `Compiler.Code_If` for now.
- Materialise the lexer's ring-buffer output into a parser-owned `[..] Parser_Token` array.
- Copy lexer token values into `Parser_Token`. Source text, original token text, and trivia may remain string views into the retained source buffer.
- Give each parser token a stable array index. Use indices rather than next/previous pointers because growing a dynamic array can invalidate pointers to its elements.
- In trivia mode, associate each syntax node with a token span.
- Allocate AST nodes and child arrays from a `Pool` embedded in `Parsed_Source`; release them together with `release_parser_tree`.
- Synchronise recovery at context-specific expression, statement, declaration, and block boundaries, with a progress guard for every recovery loop.
- Initially match syntactic AST information. Add name resolution, types, overload resolution, constant evaluation, and compiler-generated nodes in later semantic phases.

## Token Spans

Use half-open spans:

```text
[first_token, one_past_last_token)
```

For example, a three-token expression beginning at token 5 has the span `[5, 8)`.

Reasons to prefer this over an inclusive end-token index:

- The token count is `one_past_last_token - first_token`, including for empty spans.
- Adjacent spans meet exactly: `[a, b)` followed by `[b, c)`.
- Slicing maps directly to `tokens[first_token..one_past_last_token]` conceptually, without adding one to an inclusive end.
- Empty or missing constructs can be represented at a cursor as `[n, n)`.
- Extending a parent over a child usually means copying the child's one-past-end boundary.
- EOF and insertion points are natural boundaries, rather than requiring a special token to be considered included.

An inclusive `end_token` is slightly more direct when asking for the final concrete token. With a half-open span that token is `tokens[one_past_last_token - 1]` for a non-empty span.  If early API prototypes show that this operation dominates and empty spans are not useful, revisit the convention before stabilising the public API.

Token records should also contain absolute byte offsets. Exact source reconstruction should use byte boundaries in the retained source, while token spans support syntax navigation and edits.

## Compiler Comparison Strategy

`compiler_get_nodes` accepts a compile-time `Code` value rather than an arbitrary runtime source string.  Differential fixtures should therefore pair source text with equivalent code:

```jai
SOURCE :: "a + b * c";
EXPECTED_CODE :: #code a + b * c;
```

For each fixture:

1. Parse `SOURCE` with this module.
2. Obtain the compiler tree with `compiler_get_nodes(EXPECTED_CODE)`.
3. Normalise both trees into a comparison representation.
4. Compare node kinds, child ordering, operators, literal values, syntax flags, and relevant locations.
5. Ignore semantic, resolved, export-only, and compiler-generated fields until the corresponding parser phase exists.

For constructs that require file scope, declarations, or typechecking, create a compiler workspace from a temporary build string and inspect `Message_Typechecked` results.

Raw struct memory is not a useful equality test: compiler nodes contain semantic pointers, serials, source ownership, and fields populated after parsing.

## High-Level TODO

Remaining work is itemised in sections 17 (simplification and lexer performance), 18 (semantics and for-expansion), and 19 (hardening and performance).  Section 1's compiler field inventory is complete.
Section 16 is complete for the audited reuse shapes: eligible subtrees copy into the new pool and other shapes retain a tested parse fallback; supporting every compiler node was not a prerequisite.

Unchecked parent tasks must list their remaining work as unchecked subtasks; check the parent when all descendants are complete.
Leaf tasks should describe concrete remaining work rather than hide additional scope in a parent summary.

### 1. Define Public Contracts

- [x] Define the initial `Parsed_Source` and parse status types.
- [x] Specify the lifetime of token lexemes and trivia views.
- [x] Require callers to provide immutable, long-lived borrowed source; do not provide an owned-copy mode.
- [x] Define complete, incomplete, recovered, and fatal parse statuses.
- [x] Classify every public `Compiler.Code_*` field as syntactic, semantic, compiler-generated, or export-only.  See `compiler_fields.md`; the reflection check covers 265 declared fields including compiler-only records and nested literal unions.
	- [x] Inventory the shared node, concrete nodes, and public payload records against compiler type information.
	- [x] Classify declared fields (including opaque and variant-dependent fields) and document inherited fields once.
	- [x] Verify every inventoried field against the current compiler API and record any unresolved classifications.

### 2. Prototype AST Representation

- [x] Prototype trivia metadata with two leaf nodes and two container nodes.
- [x] Test aliases to compiler types when no parser-only data is required.
- [x] Define a parser-owned hierarchy whose common `Parser_Node` base embeds public `Code_Node` fields.
- [x] Verify casts, allocation, size/layout, and generic traversal with parser-owned nodes.
- [x] Verify that child pointers and generic `*Parser_Node` traversal remain type-safe.
- [x] Compare concrete-node extensions, a full parallel hierarchy, and a node-span side table; adopt the parallel hierarchy.
- [x] Store trivia-only half-open token boundaries directly in `Parser_Node`.

### 3. Materialise Tokens

- [x] Define `Parser_Token` containing the lexer token, stable index, and byte span in trivia mode; alias it to `Token` otherwise.
- [x] Drain the lexer ring buffer into `[..] Parser_Token`, including context-sensitive here-string bodies.
- [x] Retain a borrowed source reference for the lifetime of all token string views.
- [x] Preserve `original_text`, preceding trivia, and EOF trailing trivia when enabled.
- [x] Define zero-width synthetic missing tokens separately from immutable source tokens.
- [x] Add neighbour helpers using stable indices.
- [x] Test exact byte-for-byte reconstruction, including comments, ignored Unicode, here strings, and EOF trivia.

### 4. Build Parser Infrastructure

- [x] Add parser cursor, arbitrary lookahead over materialised tokens, checkpoints, and rollback.
- [x] Add progress guards for recovery loops.
- [x] Choose arena or pool ownership for nodes and child arrays.
- [x] Add node-span construction helpers.
- [x] Add structured diagnostics containing source span, expected tokens, and recovery action.
- [x] Define synchronisation points for expressions, statements, declarations, and blocks.

### 5. Build the Differential Test Harness

- [x] Normalise parser nodes and compiler `Code_*` nodes.
- [x] Produce useful structural diffs rather than boolean failures.
- [x] Add helpers for paired source/`#code` fixtures.
- [x] Add workspace-based fixtures for file-level and typechecked constructs.
- [x] Use named struct initialisers to inherit intentional field defaults in fixtures instead of adding empty positional placeholders.
	- [x] Default `Numeric_Rank_Case.third_parameters` and omit it from named two-candidate table rows and the generated-case factory; keep fully specified three-candidate rows positional.
	Parser and compiler suites pass with unchanged coverage.
	- [x] Audit remaining fixture structs and builders for repeated default-valued placeholders; use named omissions only where the declared default is intended, preserving explicit overrides, case inventory, and compiler witnesses.
		- [x] Default optional source fragments in the shared `Pair_Member_Case`, parser `Conditional_Fields_Case`/`Mapped_Member_Case`, and compiler `Member_Access_Case` tables.
		Named omissions preserve all seven Pair, five conditional, nine mapped-receiver, and four member-access cases; both suites pass.
		- [x] Retain explicit numeric boundary/compatibility flags and empty here-string expectations, fully specified positional rows, required format arguments, and error-return tuple values.
		Operator fixtures already use named values and require no default-placeholder cleanup.
- [x] Separate syntactic comparisons from future semantic comparisons.
- [x] Add round-trip helpers for trivia-enabled imports.
- [x] For invalid input rejected by the parser, shell out to the compiler, always passing `-x64` for speed, and capture its error messages for comparison.
- [x] Select a differential section by number or exact quoted name after the compiler's `-` separator; list the shared section inventory with `- list`, and skip unselected compile-time and runtime work.
- [x] Show ANSI-coloured section, per-section test, and cumulative selected-run progress.  Derive global totals from the shared inventory and avoid double-counting nested compiler checks.
- [x] Retain diagnostic files when a fixture or its caller fails, and save in-memory workspace/syntax inputs on assertion failure.  Print the retained path, avoid overwriting earlier failures, and cover retention and successful cleanup in the runtime runner checks.
Compiler memory limitation: use the Jai-only runner's fresh budgeted processes and fixture batches, with bounded parallelism or `--workers 1`.  The combined-process suite remains unsafe/unverified.  Passing runtime retention checks and bounded orchestration do not establish that compiler-owned memory is leak-free or reclaimed between workspaces.
- [x] Add a Jai-only parallel differential runner, directly executable from Bash without PowerShell at runtime.
	- [x] Discover the shared inventory and queue fresh processes for section/range jobs; split one selected batchable section across workers, preserve original fixture indices, and require exact coverage.
	Default to two workers and 16-fixture batches; admit fewer workers when physical/commit headroom is insufficient.
	- [x] Isolate each job's root loader, child workspace outputs/intermediates, working directory, fixtures, TEMP/TMP, metadata, and captured logs.
	Execute the runtime binary in its own capped process; remove successful artifacts and preserve failing job files.
	- [x] Create workers suspended, verify native Job Object memory limits, assign before resume, and use kill-on-close.
	Add finite phase/admission deadlines, cancellation, and fail-fast tree cleanup.
	Native self-tests verify logging, nonzero exit, cap denial, timeout, live descendant cleanup, cancellation, and child TEMP/TMP isolation.
	- [x] Compare identical full Numeric rankings coverage (594 fixtures / 38 jobs): one worker takes 63.375 seconds, two take 39.625 seconds (about 1.60x), with two genuinely active jobs.
	Treat observed speed and job peaks as workload/machine-specific, not universal limits.
	- [x] Complete the full native orchestration gate on 2026-10-13: 24 sections / 4,175 fixtures / 252 jobs pass in 312.125 seconds, with at most two active jobs, batch size 16, 2 GiB job caps, and 30-second phase deadlines.
	Largest job peak commit is 1,882,390,528 bytes; minimum sampled available physical memory is 5,523,116,032 bytes and commit headroom is 31,963,594,752 bytes.
	Runtime 8/8 retains zero allocations/bytes.
	No timeout/cap failures; this is bounded whole-suite orchestration, not the unsafe combined-compiler invocation.
- [x] Release fixture-owned memory and bound temporary storage across large compile-time sections.
	- [x] Release normalised fields and structural differences at their owning assertions, preserving borrowed values through comparisons and failure reporting.
	- [x] Use scoped fixture pools for non-escaping parser helpers and explicitly owned pools for captured compiler diagnostics.
	Release returned diagnostics at their callers after rejection assertions.
	- [x] Isolate fixture temporary storage with a 4 KiB inline buffer.
	Reset successful cases after cleanup, preserve failed snapshots, and keep enclosing strings and marks alive.
	Runtime regression checks overflow-page release, parent-context restoration, and failed-case retention.
	- [x] Keep Basic's allocation tracker around all eight runtime checks and assert zero retained allocations/bytes after each check and cumulatively.
	- [x] Destroy all owned compiler workspaces after completion, AST comparisons, and end of interception.
	Do not treat workspace destruction as a verified compiler memory bound.
	- [x] Preserve bounded batching for all nine advertised sections, original fixture indices, nested test accounting, diagnostic ownership, and failure snapshots.
	The native runner requires exact contiguous coverage and stops on failure.
	- [x] Remove obsolete investigation instrumentation, probe allocators, observer storage, native phase sampling, and references to deleted scripts and reports.
	Retain fixture ownership, runtime retention checks, and native runner safety limits.

### 6. Parse Primary Expressions

- [x] Parse identifiers, numbers, strings, and booleans.
- [x] Parse null and context.
- [x] Parse grouped expressions while preserving parenthesisation.
- [x] Parse array, struct, and unary-dot literals.
- [x] Parse the `---` do-not-initialise indicator and here strings.
- [x] Compare each currently supported primary form with `compiler_get_nodes`.

### 7. Parse Prefix and Postfix Expressions

- [x] Parse prefix unary operators.
- [x] Parse calls and named arguments.
- [x] Parse array subscripts, member access, and pointer dereference forms.
- [x] Parse casts, expression queries, and type queries.
- [x] Parse expression-level directives.

### 8. Implement Operator Precedence

- [x] Implement a precedence-climbing expression parser.
- [x] Cover every unary, binary, comparison, logical, shift, rotate, and assignment operator.
- [x] Use `../../print_precedences.jai` to derive the compiler's relative precedence classes rather than maintaining an assumed ordering.
- [x] Match compiler precedence with pairwise differential fixtures.
- [x] Test associativity separately by inspecting the nesting of repeated and mixed operators from the same precedence class.
- [x] Cover ambiguous prefix/postfix and parenthesised cases.

### 9. Parse Types and Declarations

- [x] Parse `:`, `::`, `:=`, compound declarations, and multiple declarations.
- [x] Parse pointer, array, view, resizable-array, and procedure types.
- [x] Parse polymorphic variables, restrictions, and `#type` forms.
- [x] Parse notes, declaration flags, scope modifiers, and alignment expressions.

### 10. Parse Statements and Blocks

- [x] Parse imperative and declaration blocks.
- [x] Parse return, while, for, if, ifx, and switch-style case forms.
- [x] Parse defer, using, push-context, and loop-control statements.
- [x] Recover at semicolons, closing delimiters, and statement starts.
- [x] Verify the parser can parse `foo({1, 2, 3});` - you can elide the struct-literal's `.` in an expression context.  Value-expression parsing now accepts bare-brace struct literals in calls, returns, initialisers, arrays, nested subscripts, and binary operands; focused AST/round-trip and compiler differential fixtures pass.  Leading statement braces remain blocks.  Compiler AST probes confirm that `if value == {} { ... }` compares against a struct literal, while an empty multiline `if value == {\n}` is a zero-case switch.  The `how_to` corpus is 84/84 complete with no diagnostics.

### 11. Parse Procedures and Aggregate Types

- [x] Parse procedure headers, arguments, returns, bodies, and procedure flags.
- [x] Parse quick procedures and macros.
- [x] Parse structs, unions, enums, enum flags, and interfaces.
- [x] Parse aggregate parameters, constants, notes, and modifiers.

### 12. Parse Directives

- [x] Inventory every directive represented by public `Code_*` nodes.
- [x] Parse imports, loads, runs, code, insert, modify, bake, and overlay.
- [x] Parse scope, module parameters, context, location, wildcard, and existence directives.
- [x] Add differential or focused fixtures for every source-spelled directive and flag combination, documenting compiler-generated states.

### 13. Parse Complete Files

- [x] Represent the top-level source block and source metadata.
- [x] Continue after multiple syntax errors.
- [x] Produce a stable partial AST for truncated source.
- [x] Parse all files under `how_to` as an initial compatibility corpus.

#### 13.1 Close `how_to` Compatibility Gaps

Baseline measured 2026-09-23: all 84 files parse non-fatally and round-trip, but 80 files recover with 5,631 diagnostics.
The counts in this section are historical snapshots, not the current corpus result or the checked-in comparison baseline.
Earlier claims that differential fixtures passed establish compile-time AST and workspace checks; the executable's runtime assertions were confirmed only after the diagnostic-location fixture correction in the audit follow-ups below.
Only the first diagnostic in each file should be treated as the likely grammar gap; later diagnostics are often recovery cascades.
At that snapshot, the initiating categories accounted for the full diagnostic total:

- Block-bodied declaration termination: 41 files, 2,098 diagnostics.
- Pointer, address-of, dereference, and other `*` forms: 9 files, 817 diagnostics.
- Defaulted procedure or aggregate parameter comma ambiguity: 4 files, 702 diagnostics.
- Compile-time `#if`, `#as`, `#placeholder`, and `#asm` forms: 7 files, 660 diagnostics.
- Expression directives `#char`, `#this`, `#filepath`, and `#caller_code`: 5 files, 344 diagnostics.
- Struct member assignment shorthand such as `w = 1`: 1 file, 270 diagnostics.
- `operator` declarations: 2 files, 224 diagnostics.
- Array types in expression/type-valued contexts: 2 files, 182 diagnostics.
- `using` declarations and `using #as` aggregate fields: 4 files, 115 diagnostics.
- A declaration payload inside `#code`: 1 file, 73 diagnostics.
- The `#run,host` modifier: 1 file, 73 diagnostics.
- Iterator expansion syntax such as `for :utf8_iter`: 1 file, 45 diagnostics.
- Default `case;` termination: 2 files, 28 diagnostics.

Implement and validate these gaps in leverage order:

- [x] Fix `statement_requires_semicolon` for normal procedure bodies, block-form quick procedures, expression-form quick procedures, structs, and enums.  Add top-level and nested fixtures followed by an identifier, a directive, and EOF.
- [x] Audit the lexer/parser contract for `*`.  Plain `*` remains an ASCII token for pointer types, address-of, pointer literals, cast types, pointer-valued generic arguments, loop flags, and multiplication; grammar context owns those distinctions.  Only `.*` and `(.*)` use dedicated postfix/prefix dereference tokens.  Focused token fixtures verify each spelling, so no lexer classification change is needed.
- [x] Parse type-valued cast and call arguments through `parse_type_instantiation` where appropriate, including pointer and array forms such as `cast(*u8)` and `New([3] int)`, without regressing multiplication or dereference expressions.  Cast targets and explicit type-only prefixes now parse as type instantiations; ambiguous `*identifier` call arguments remain unary syntax until semantic name resolution can distinguish pointer types from address-of expressions.  Focused and differential fixtures pass, and the corpus improves to 57 recovering files with 3,881 diagnostics.
- [x] Give parameter declarations a delimiter-aware initialiser mode, so a default value stops at the parameter comma instead of becoming a multi-value declaration expression.  Procedure, aggregate, polymorphic, and named-return lists now disable top-level multi-value initialisers while ordinary declarations retain them.  Focused and differential fixtures pass, and the corpus improves to 56 recovering files with 3,323 diagnostics.
- [x] Inventory compiler AST behaviour for `#if`, `#as`, `#placeholder`, and `#asm`; add parser-owned syntax nodes or explicitly documented preservation nodes where no public `Code_*` counterpart exists.  Static `Parser_If` nodes retain imperative or declaration block mode; prefix `#as using` fields set `IS_MARKED_AS_AS`; named `Parser_Placeholder` nodes preserve file declarations; and opaque `Parser_Asm` nodes preserve feature names plus balanced body spans while instruction parsing remains in section 13.2.  Focused and differential fixtures pass, `using #as` remains assigned to the later `using` checkbox, and the corpus improves to 52 recovering files with 2,201 diagnostics.
- [x] Add expression-directive parsing and compiler comparisons for `#char`, `#this`, `#filepath`, and `#caller_code`, including their legal constant/default-argument contexts.  These preserve the compiler's lowered shapes: numeric and path string literals, payload-free `DIRECTIVE_THIS`, and `DIRECTIVE_CODE` with the unnamed caller-code flag.  Focused and differential fixtures cover constants and default arguments, and the corpus improves to 51 recovering files with 2,065 diagnostics.
- [x] Parse aggregate member assignment shorthand such as `w = 1` and retain its relationship to the previously declared field.  Aggregate bodies now preserve these as ordered binary-expression statements and link a matching left identifier to its earlier parser-owned declaration.  Focused and differential fixtures pass, and the corpus improves to 51 recovering files with 2,055 diagnostics.
- [x] Parse `operator` declarations, including unary/binary signatures, compound declarations, procedure flags, and bodies; add differential fixtures for operator names and argument forms.  Operator punctuation is retained as the compiler-compatible declaration name, including compound assignments and `[]`, `[]=`, or `*[]`, while signatures, flags, and bodies reuse ordinary procedure parsing.  Focused and differential fixtures cover all 39 overloadable lexer spellings, excluding only the prohibited `=` and `.` declarations.  Both operator tutorial files parse completely, and the corpus improves to 49 recovering files with 1,752 diagnostics.
- [x] Parse `using` declarations and `using #as` and `#as using` aggregate fields without routing them through ordinary expression recovery.  Declaration contexts now preserve `Parser_Using` around the wrapped struct declaration; both `#as` orders set `IS_MARKED_AS_AS` for implicit casting.  Focused and differential fixtures pass, and the corpus improves to 44 recovering files with 1,630 diagnostics.
- [x] Allow declaration payloads in `#code` and preserve whether the payload was an expression, declaration, or block.  Payload dispatch now uses declaration lookahead between the existing block and expression paths, retaining ordinary declaration names, types, initialisers, and flags.  Focused and differential fixtures pass, and the corpus improves to 43 recovering files with 1,581 diagnostics.
- [x] Parse source-spelled `#run` modifiers, beginning with `#run,host`, and compare their textual flags with compiler nodes.  `stallable` retains its public flag, `host` retains the compiler's unnamed `0x10` flag, and payload classification now occurs after modifier consumption, so block runs omit `HAS_IMPLICIT_RETURN_TYPES`.  Focused and differential fixtures pass; corpus recovery remains 43 files with 1,581 diagnostics.
- [x] Parse named iterator expansions such as `for :utf8_iter expression`, including combinations with index/value names and existing pointer/reverse modifiers.  Selectors are retained in `want_replacement_for_expansion`; spaced and adjacent `< *`/`<*` set independent literal flags.  Focused and compiler-differential fixtures pass, and the corpus remains at 43 recovering files while diagnostics fall from 1,581 to 1,466 (`730_for_expansions.jai` falls from 125 to 16).
- [x] Allow a default `case;` arm to terminate at the enclosing `}` without synthesising another `case`; cover both runtime and static `#if` switch-style case blocks.  The case loop now refreshes its existing lookahead instead of shadowing it, and focused plus compiler-differential fixtures pass.  The corpus improves from 43 recovering files with 1,466 diagnostics to 38 files with 1,445 diagnostics (`027_if_case.jai` falls from 17 to 9).

Keep recovery measurements separate from grammar support:

- [x] Extend the corpus report with aggregates by diagnostic kind, expected/actual token, recovery action, and first diagnostic per file.  The report now includes structured per-file status, diagnostic count, kind, expected/actual token, recovery action, and message fields; ASCII-backed token values use quoted source spellings and absent fields use `<none>`.  At this checkpoint the 84-file corpus report had 38 recovering files with 1,445 diagnostics.
- [x] After each grammar fix, record both newly complete files and removed diagnostics; use the first diagnostic per file to select the next fix rather than optimising the largest secondary skip-token count.  The corpus harness compares runs with a checked-in relative-path baseline, reports newly complete/recovering and improved/regressed files, and counts removed and added diagnostics independently.  Its next-candidate summary groups only one first-diagnostic signature per recovering file; at the 38-file/1,445-diagnostic checkpoint it selected the 11-file expected-`;`/actual-identifier signature rather than the 676 semicolon skip-token cascade.
- [x] Once the initiating gaps are handled, tighten expression, statement, and declaration synchronisation so one local failure does not reinterpret a procedure body as top-level declarations.  Synchronisation now tracks nested parentheses, brackets, and braces, ignores internal separators, and returns after a recovered braced region instead of restarting on its contents.  Focused expression, procedure-body, and file-declaration ownership fixtures pass; compile-time differential fixtures remain clean (runtime assertions were confirmed later).  No files regress, and recovery cascades fall by 1,064 diagnostics from 1,445 to 381 across the same 38 files.
- [x] Add focused recovery fixtures for representative section 13.1 constructs before changing synchronisation behaviour.  The runtime suite checks selected truncations of block-bodied declarations, pointer/type forms, casts, parameter defaults, `#if`/`#as`/`#placeholder`/`#asm`, aggregate assignments, operators, `using`, `#code`, `#run`, `#insert`, named iterator expansions, and default cases; it also checks a truncated `#char` and malformed trailing text after `#this`, `#filepath`, and `#caller_code`.  These fixtures assert nonfatal partial trees and selected flags, child counts, or diagnostics; separate synchronisation fixtures verify following declarations.  They do not cover every malformed variant of each construct.
- [x] Consider this compatibility backlog complete when all valid `how_to` files return `COMPLETE` with zero diagnostics, retain exact trivia round-trips, and pass focused or differential fixtures for every category above.

Audit follow-ups (2026-09-25; starting corpus snapshot: 84 files, 38 recovering, 381 diagnostics):

- [x] Fix `next_trivia` so ignored NBSP bytes produce `IGNORED` trivia without asserting; run the full `layout_test` executable.
- [x] Diagnose and fix the compiler diagnostic-location assertion in the runtime `differential_test` executable; require both compile-time AST fixtures and runtime checks to pass.  The locations were correct; only the compiler-output fixture expectations needed updating for the compiler's current message spacing.  Captured messages remain unchanged.
- [x] Surface lexer errors as structured diagnostics in `Parsed_Source`, or explicitly handle `RECOVERED` results with no diagnostics in the corpus harness; add malformed-input coverage for that case.  The corpus harness retains lexer-only recovery as a separate zero-diagnostic entry, excludes it from parser grammar candidates, and tests the report path; an overlong-identifier fixture proves the actual parser status and round-trip behaviour.
- [x] Investigate `DOUBLE_COMMA` recovery in `how_to/200_memory_management.jai` and `how_to/225_comma_comma.jai`; add grammar and differential fixtures once the compiler-accepted forms are identified.  Call context replacements now use parser-owned `context_modification` expressions, with focused named, shorthand, context-only, and malformed fixtures plus compiler AST comparisons.  `225_comma_comma.jai` is complete; `200_memory_management.jai` falls from 11 to 4 unrelated diagnostics.  Corpus recovery improves from 38 files/381 diagnostics to 37 files/357 diagnostics without regressions.
- [x] Parse and compare advanced `using,except` and `using,only` forms, including fixtures from `how_to/044_using_advanced/main.jai`.  Named lists lower to compiler-shaped string arrays; array literals, identifiers, and `#run` filters retain their expression trees.  Focused and differential fixtures cover aggregate fields, statements, named imports, and filtered procedure parameters.  Corpus recovery stays at 37 files, with diagnostics falling from 357 to 294 and no regressions against the checked-in baseline; the advanced-using guide falls from 74 to 7 diagnostics, beginning at an unrelated `#run -> [] string` form.  Unsupported `using,map` is now diagnosed rather than silently consumed.
- [x] Triage the remaining recovering `how_to` files by first diagnostic, record their unsupported source forms as separate tasks, and track zero-diagnostic progress independently of recovery-cascade counts.  The corpus report now includes the first source line and a separate zero-diagnostic count: 47/84 files (up from 46/84 at baseline) complete with zero diagnostics, 37 recover with 294 diagnostics, and none recover without a parser diagnostic.  The first-error backlog below covers all 37 recovering files; these are leads, not claims that every later diagnostic shares the same cause.

First-error backlog (2026-09-25; each task needs focused and compiler comparisons where the source is valid):

- [x] Reconcile semicolon insertion after `#string` declarations and multiline string boundaries: `005_strings.jai`, `018_print_functions.jai`, `400_workspaces.jai`, `600_insert.jai`, `460_code_browsing_and_generation/first.jai`, `470_running_hooks_in_the_target_workspace/target.jai`.  Here-string literals now terminate declarations without a required `;`, while ordinary strings still need one; focused round-trip and compiler AST fixtures pass.  Five of these files become complete, and `600_insert.jai` falls from 10 to 6 unrelated diagnostics (first at `<=`).  Corpus recovery improves from 37 files/294 diagnostics to 32 files/282 diagnostics, with 52/84 files now zero-diagnostic and no regressions.
- [x] Parse dotted aggregate field-default assignments such as `info.flavor = ...` and `base.type = ...`: `006_structs.jai`, `008_types.jai`.  Aggregate assignment lookahead now accepts dotted field paths and links their base identifier to the preceding field declaration.  Focused, malformed, round-trip, and compiler AST fixtures pass.  Both guides become complete; `120_polymorphic_structs.jai` also improves from 5 to 1 diagnostic.  Corpus recovery falls from 32 files/282 diagnostics to 30 files/270 diagnostics, with 54/84 files zero-diagnostic and no regressions.
- [x] Parse multi-target reassignment `out1, out2 = hello(1)` with the compiler's compound-declaration AST shape: `010_calling_procedures.jai` (1 file).  Focused AST, recovery, round-trip, and compiler differential fixtures pass.  The guide improves from 66 to 21 diagnostics; corpus recovery remains at 30 files and falls from 270 to 225 diagnostics, with 54/84 files zero-diagnostic and no regressions.
- [x] Disambiguate parenthesised conditions from procedure headers, including equality, modulo, logical operators, and a pointer truth test: `011_context.jai`, `200_memory_management.jai`, `480_custom_checks/first.jai`, `490_browsing_by_module/first.jai`, `040_import_and_load/files/specific.jai` (5 files).  Focused AST, recovery, round-trip, and compiler differential fixtures pass.  All five guides become complete; corpus recovery falls from 30 files/225 diagnostics to 25 files/199 diagnostics, with 59/84 files zero-diagnostic and no regressions.
- [x] Support unnamed procedure-type parameters and nested type-valued signatures, including `(T) -> $R`, `(T)`, `#type () -> ()`, and the compound pointer/array case type: `012_temporary_storage.jai`, `050_this.jai`, `110_polymorphic_arguments.jai`, `120_polymorphic_structs.jai`, `027_if_case.jai` (5 files).  Focused AST, recovery, round-trip, and compiler differential fixtures pass.  Four guides become complete; `050_this.jai` improves from 2 to 1 diagnostic, now at a later quick-lambda call.  Corpus recovery falls from 25 files/199 diagnostics to 21 files/189 diagnostics, with 63/84 files zero-diagnostic and no regressions.
- [x] Accept declaration initialisers with braced `ifx` value branches before the following statement: `025_ifx.jai` (1 file).  Focused recovery, round-trip, and compiler AST fixtures pass with or without an explicit semicolon.  The guide improves from 12 to 11 diagnostics; its next unsupported form omits `else`.  Corpus recovery remains at 21 files and falls from 189 to 188 diagnostics, with 63/84 files zero-diagnostic and no regressions.
- [x] Terminate block-form `#run` at its closing brace in statements and files, without requiring a semicolon: `170_modify.jai`, `560_no_reset.jai`, `497_caller_code.jai`, `950_cross-compiling/first.jai` (4 files).  Focused recovery, round-trip, and compiler AST fixtures pass, including an explicit semicolon and expression-form `#run`.  `497_caller_code.jai` and `950_cross-compiling/first.jai` become complete; `170_modify.jai` improves from 5 to 3 diagnostics and `560_no_reset.jai` from 10 to 8, both next encountering unrelated `#no_reset` syntax.  Corpus recovery falls from 21 files/188 diagnostics to 19 files/179 diagnostics, with 65/84 files zero-diagnostic and no regressions.
- [x] Parse enum members inside static `#if` branches without treating `BLORPLE;` as an unexpected statement: `095_static_if.jai` (1 file).  Focused nested, single-member, malformed, round-trip, and raw compiler AST fixtures pass.  The guide improves from 9 to 6 diagnostics, next encountering the separate `#ifx` expression form.  Corpus recovery remains at 19 files and falls from 179 to 176 diagnostics, with 65/84 files zero-diagnostic and no regressions.
- [x] Retain the source-spelled `#dump` procedure modifier as `DEBUG_DUMP`: `100_polymorphic_procedures.jai` (1 file).  Focused flag, truncated, round-trip, and compiler AST fixtures pass; the compiler fixture also emits the procedure's bytecode.  The guide improves from 25 to 19 diagnostics, next encountering `#procedure_of_call`.  Corpus recovery remains at 19 files and falls from 176 to 170 diagnostics, with 65/84 files zero-diagnostic and no regressions.
- [x] Parse `#procedure_of_call` expressions with ordinary and type-valued arguments as flagged procedure calls: `115_auto_bakes.jai`, `250_how_parameters_are_passed.jai` (2 files).  Focused AST, malformed recovery, round-trip, and compiler differential fixtures pass.  `250_how_parameters_are_passed.jai` becomes complete, `115_auto_bakes.jai` improves from 37 to 3 diagnostics, and `100_polymorphic_procedures.jai` improves from 19 to 3.  Corpus recovery falls from 19 files/170 diagnostics to 18 files/101 diagnostics, with 66/84 files zero-diagnostic and no regressions.
- [x] Parse `#assert` with optional message in procedure, static, expansion, and module scope: `160_type_restrictions.jai`, `550_is_constant.jai`, `730_for_expansions.jai`, `380_module_parameters/local_modules/Rendering.jai` (4 files).  Focused flag, message, malformed, round-trip, compiler AST, and workspace fixtures pass.  The first two guides become complete; `730_for_expansions.jai` improves from 10 to 8 diagnostics and `Rendering.jai` from 7 to 3.  Corpus recovery falls from 18 files/101 diagnostics to 15 files/85 diagnostics, with 69/84 files zero-diagnostic and no regressions.
- [x] Investigate the reported local `#code { ... }` error in `630_compiler_get_nodes.jai` (1 file).  The current first error was instead at the closing parenthesis of `#insert,scope() modified`; the local `#code` declaration already parsed.  Allow an empty scope redirection, retaining null rather than requiring an expression.  Focused local-declaration, following-statement, malformed, round-trip, and compiler AST fixtures pass.  The guide becomes complete; corpus recovery falls from 15 files/85 diagnostics to 14 files/84 diagnostics, with 70/84 files zero-diagnostic and no regressions.
- [x] Allow `#import,string` to consume a `#string` body with its required following semicolon: `040_import_and_load/main.jai` (1 file).  Focused decoded-name, import-flag, following-statement, missing-semicolon, round-trip, and compiler AST fixtures pass.  The guide becomes complete; corpus recovery falls from 14 files/84 diagnostics to 13 files/80 diagnostics, with 71/84 files zero-diagnostic and no regressions.
- [x] Parse `#run -> Return_Type { ... }` and `#run,host -> Return_Type { ... }` expression bodies: `044_using_advanced/main.jai`, `950_cross-compiling/do_things_at_compile_time_for_real.jai` (2 files).  Focused header, flag, body, optional-semicolon, truncation, round-trip, and compiler AST fixtures pass.  The cross-compiling guide becomes complete; `044_using_advanced/main.jai` improves from 7 to 4 diagnostics, next encountering the separate `using,map` form.  Corpus recovery falls from 13 files/80 diagnostics to 12 files/71 diagnostics, with 72/84 files zero-diagnostic and no regressions.
- [x] Check semicolon handling for `using enum u16 { ... }` before the next statement: `042_using.jai` (1 file).  The `using` wrapper now inherits the enum body's optional semicolon, while ordinary `using` still requires one.  Focused AST, explicit-semicolon, following-statement, round-trip, and compiler AST fixtures pass.  The guide becomes complete; corpus recovery falls from 12 files/71 diagnostics to 11 files/70 diagnostics, with 73/84 files zero-diagnostic and no regressions.
- [x] Reconcile the section 13.3 checkboxes with implemented named selectors and combined literal `<`/`*` flags.  At that checkpoint, controlled `<=`/`*=` flags and missing fixture combinations remained unchecked; those fixtures and the full guide matrix are now complete below.
- [x] Update historical baseline wording and the README assembly description to distinguish current instruction envelopes from unparsed operand internals; qualify past differential-suite claims until its runtime checks pass.  Dated corpus counts remain historical snapshots; compile-time fixture coverage is distinct from runtime assertions, which passed after the diagnostic-location correction.
- [x] Audit the section 13.1 malformed-variant claim against the actual fixtures and narrow it to the selected truncations and trailing-token errors exercised by the runtime suite.  Other malformed combinations remain unverified; separate synchronisation fixtures cover following declarations.

Remaining `how_to` first-error leads (2026-09-25; 81/84 zero-diagnostic, 3 recovering files, 15 diagnostics).
Each item starts at the current first error, not a claim that every later diagnostic in the guide has the same cause.
Confirm valid syntax with the compiler, add focused AST/recovery/round-trip and differential fixtures as appropriate, and rerun the corpus after each fix.

- [x] Parse comma-separated compound assignments to arbitrary LValues such as `array[it], array[it+1] += get_u8s()`: `010_calling_procedures.jai` (first error at line 224, expected `;` at `,`).  Focused indexed and member assignment AST, recovery, round-trip, and compiler differential fixtures pass.  The guide is zero-diagnostic; corpus improves from 73/84 to 74/84 zero-diagnostic files, 11 to 10 recovering files, and 70 to 49 diagnostics, with no regressions.
- [x] Parse value-form `ifx` without an explicit `else`, such as `mame := ifx thing then thing.name;`: `025_ifx.jai` (line 160, expected `else` at `;`).  Focused AST, following-statement, round-trip, and compiler differential fixtures pass.  The guide improves from 11 to 5 diagnostics; corpus stays at 74/84 zero-diagnostic and 10 recovering files, with diagnostics falling from 49 to 43 and no regressions.
- [x] Parse value-form `ifx` with an omitted `then` branch before `else`, such as `y2 := ifx x else 1;`: `025_ifx.jai` (first error at line 202, expected an expression at `else`).  Focused AST, recovery, following-statement, round-trip, and compiler differential fixtures pass.  The guide improves from 5 to 3 diagnostics; corpus remains at 74/84 zero-diagnostic and 10 recovering files, with diagnostics falling from 43 to 41 and no regressions.
- [x] Parse value-form `ifx` with both value branches omitted, such as `y4 := ifx is_odd(x);`: `025_ifx.jai` (first error at line 255, expected an expression at `;`).  Focused AST, recovery, following-statement, round-trip, and compiler differential fixtures pass.  The guide becomes zero-diagnostic; corpus improves from 74/84 to 75/84 zero-diagnostic files, 10 to 9 recovering files, and 41 to 38 diagnostics, with no regressions.
- [x] Investigate the call containing a block-bodied quick lambda, `call_with(5, x => { ... });`: `050_this.jai` (line 140, expected `;` at `(`).  The failure was the nested statement-leading `#this(x-1)` call: it now uses expression parsing for its postfix arguments.  Focused AST, recovery, following-statement, round-trip, and compiler differential fixtures pass.  The guide becomes zero-diagnostic; corpus improves from 75/84 to 76/84 zero-diagnostic files, 9 to 8 recovering files, and 38 to 37 diagnostics, with no regressions.
- [x] Parse expression-form `#ifx` with value branches: `095_static_if.jai` (line 270, expected an expression at `#`).  Focused AST, recovery, following-statement, round-trip, and compiler differential fixtures pass.  The guide becomes zero-diagnostic; corpus improves from 76/84 to 77/84 zero-diagnostic files, 8 to 7 recovering files, and 37 to 31 diagnostics, with no regressions.
- [x] Parse the `inline procedure_call(...)` statement inside a static branch: `115_auto_bakes.jai` (line 279, expected an expression at `inline`).  Call-level `inline` and `no_inline` retain their compiler-matching flags without changing procedure headers.  Focused AST, recovery, following-statement, round-trip, and compiler differential fixtures pass.  The guide becomes zero-diagnostic; corpus improves from 77/84 to 78/84 zero-diagnostic files, 7 to 6 recovering files, and 31 to 28 diagnostics, with no regressions.
- [x] Parse source-spelled `#no_reset` before declarations, as used at module scope in `170_modify.jai` and `560_no_reset.jai` (first errors at lines 388 and 72, both unexpected `#`).  Focused AST, malformed-prefix recovery, following-declaration, round-trip, and compiler AST/file-workspace fixtures pass.  Both guides become zero-diagnostic; corpus improves from 78/84 to 80/84 zero-diagnostic files, 6 to 4 recovering files, and 28 to 17 diagnostics, with no regressions.
- [x] Investigate the `#insert -> Code { ... }` short form and its statement boundary: `600_insert.jai` (line 419, expected `;` at `#`).  Short-form `#insert -> string` and `#insert -> Code` already parsed as implicit runs; their block bodies now terminate statements without a semicolon, while ordinary inserts still require one.  Focused AST, recovery, following-statement, round-trip, and compiler differential fixtures pass.  The guide becomes zero-diagnostic; corpus improves from 80/84 to 81/84 zero-diagnostic files, 4 to 3 recovering files, and 17 to 15 diagnostics, with no regressions.
- [x] Clear the controlled `<=` for-expansion first error by parsing `<=` and `*=` flag values and comma-separated combinations: `730_for_expansions.jai` now parses completely. Focused AST, malformed-prefix, round-trip, and raw compiler AST fixtures pass; corpus improves from 81/84 to 82/84 zero-diagnostic files, 3 to 2 recovering files, and 15 to 7 diagnostics, with no regressions. Further controlled-expression ambiguities remain in section 13.3.
- [x] Parse `using,map(prefix_with_gl) procs: Procs;` as a `.MAP` filter with a parenthesised expression, while keeping unknown modifiers diagnostic: `044_using_advanced/main.jai` now parses completely.  Focused AST, malformed-filter, round-trip, and raw compiler AST fixtures pass; corpus improves from 82/84 to 83/84 zero-diagnostic files, 2 to 1 recovering file, and 7 to 3 diagnostics, with no regressions.  Compiler semantic mapping remains unimplemented.
- [x] Parse the file-scope `#scope_module` directive as an internal-scope node: `380_module_parameters/local_modules/Rendering.jai` now parses completely.  Focused AST, following-import/declaration, exact round-trip, and top-level compiler workspace fixtures pass; corpus improves from 83/84 to 84/84 zero-diagnostic files, 1 to 0 recovering files, and 3 to 0 diagnostics, with no regressions.  Raw `#code` AST comparison is unavailable because the compiler permits scope directives only at top level.
- [x] Re-triage each guide after its first error is fixed and record newly exposed valid source forms as separate tasks.  The corpus now has 84/84 `COMPLETE` files with zero diagnostics and exact trivia round-trips; no further first-error leads remain.  The compatibility completion checkbox above has since been verified.

#### 13.2 Parse Inline `#asm`

`how_to/900_inline_assembly.jai` defines a context-specific assembly grammar rather than an ordinary imperative block.  The public compiler API exposes `Code_Asm`, but deliberately keeps its three payload fields opaque; compiler comparison can therefore verify the `.ASM` envelope, location, and surrounding tree placement, but not reinterpret the opaque payload.  Preserve the source-spelled structure in parser-owned nodes and leave instruction selection, register allocation, feature validation, and machine encoding to later semantic work.

Define the representation and lexer contract first:

- [x] Add `Parser_Asm` as the parser-owned counterpart to `Code_Asm`, with parser-owned feature names and assembly statements rather than overlays for the compiler's opaque `b1`, `b2`, and `b3` fields.  The generated parser node now appends ordered `Parser_Asm_Statement` token-span envelopes after the full concrete `Code_Asm` storage, alongside feature names and the complete body span.  Top-level semicolons delimit statements, nested braces stay within one span, and truncated trailing statements are retained for recovery; mnemonic and operand structure remains deferred to the next checkbox.
- [x] Define parser-owned assembly statement and operand nodes for instructions, register declarations, register pinning, memory operands, and source-spelled operand modifiers.  Statements and operands use explicit source-role kinds; values and every nested record retain token spans; mnemonic and register-class fields are open-ended `Parser_Ident` nodes rather than x86 enums.  Existing assembly scans produce `UNPARSED` statement envelopes until the grammar is implemented.
- [x] Audit tokenisation, spans, and exact trivia round-tripping for `#asm`, `===`, mnemonic dots, `?`, `!`, `&`, `&*`, brackets, inferred declarations ending in `:`, signed immediates, and comments.  Focused trivia-enabled fixtures verify contiguous source slices and byte-for-byte reconstruction.  The existing stream is lossless: `===` is atomic, fixed mnemonic suffixes such as `.8` are leading-dot `NUMBER` tokens, signs remain separate from numeric tokens, and modifier punctuation remains ordinary tokens, so no lexer change is required.
- [x] Decide whether mnemonic suffixes are assembled from ordinary tokens or materialised as contextual assembly tokens.  Assembly parsing will consume the ordinary stream: fixed sizes such as `mov.8` and `mov.64` use the existing leading-dot `NUMBER`, while `popcnt?BITS` and `popcnt?T` use `?` followed by `IDENT`.  Focused fixtures verify these spellings and unchanged `object.member` and `value?T` tokenisation outside `#asm`; no contextual token kinds are added.

Parse the block header and its scope behaviour:

- [x] Parse `#asm { ... }` and optional comma-separated per-block feature names such as `#asm AVX, AVX2 { ... }`, preserving their order and token spans.  `Parser_Asm.features` contains ordered pool-owned `Parser_Asm_Feature` records with a fully formed `Parser_Ident` and explicit `Token_Span`; bare assembly blocks retain an empty list and an empty body span.
- [x] Represent an assembly block as belonging to the enclosing high-level scope rather than introducing a new lexical scope.  `Parser_Asm.enclosing_scope` records the surrounding `Parser_Block`; sibling blocks share that owner, while assembly nested inside a real high-level block receives the nested owner.  Statement spans preserve declarations and later uses across blocks, but no syntax-phase binding or assembly-local scope is created.
- [x] Support `#asm` wherever a statement is legal, including blocks selected directly by compile-time control flow such as `#if BITS == 8 #asm { ... } else #asm { ... }`.  Existing generic single-statement branch dispatch already accepts assembly nodes; focused coverage verifies both branches, statement spans, static-if flags, and ownership by the surrounding real scope rather than the synthetic branch wrappers.

Parse assembly statements and operands:

- [x] Parse instruction statements as a mnemonic, optional fixed or polymorphic size, comma-separated operands, and a required semicolon.  Identifier-led statements now produce `Parser_Asm_Instruction` with an open-ended mnemonic, optional `Parser_Asm_Mnemonic_Size` (`FIXED` token span or `POLYMORPHIC` identifier), and ordered operand envelopes split at top-level commas while respecting nested delimiters.  Operand internals remain `UNPARSED` for the following checkboxes, and nonterminated trailing instructions produce an expected-`;` diagnostic without escaping the assembly block.
- [x] Parse inferred register operands such as `apple:` and explicit declarations such as `banana: gpr` as standalone statements and inline instruction operands, including the declaration prefix in `mov w: gpr === 15, 10`. Focused kind, name, class, span, and round-trip fixtures pass; the compiler accepts the forms in a typechecked workspace. Pinning remains for the next checkbox; the 84-file corpus stays complete with zero diagnostics.
- [x] Parse register pinning with `===`, including declaration pinning (`t: gpr === a`, `v: vec === 9`) and existing-value pinning (`x === a`).  Standalone and inline forms retain source and target token spans; focused fixtures round-trip, and a typechecked compiler workspace accepts both pinning forms. More complex value expressions remain for the later operand-expression item.
- [x] Parse signed integer and floating-point immediates without imposing instruction-specific width or range rules in the syntax phase.  Numeric operands now retain exact spans and use ordinary literal/unary expression nodes; focused fixtures cover both signs, floats, wide integers, and round-tripping.  A negative integer operand passes a typechecked compiler workspace fixture; instruction-specific operand validity remains semantic.
- [x] Parse memory operands using brackets and preserve their rigid source structure: required base, optional index and scale, optional signed displacement, and parenthesised high-level constant expressions.  Focused fixtures cover `[b]`, `[base + index*8 - 10]`, vector-index spelling, constant-expression scale and displacement, malformed shapes, and exact round-tripping; a typechecked compiler workspace accepts `[base]`. Broadcast and other suffix modifiers remain for the next checkbox.
- [x] Parse memory broadcast suffix `!`, SAE and explicit rounding suffixes `!`, `!n`, `!d`, `!u`, and `!z`, plus mask merge/zero forms `& mask` and `&* mask`.  Focused fixtures verify ordered modifier kinds, mask arguments, source spans, combined memory and numeric operands, malformed-suffix preservation, and exact round-tripping.  Instruction-specific modifier validity remains semantic.
- [x] Allow high-level identifiers, constants, types, macro parameters of `__reg`, and parenthesised high-level expressions where the assembly grammar permits them, while retaining enough node distinction for later binding.  Bare names and complete parenthesised operands now have `VALUE` expression nodes distinct from declarations, pinning, and memory; pinning source/target values are populated too.  Focused AST and round-trip fixtures pass, and the compiler accepts high-level constant operands and `__reg` macro declarations in typechecked workspaces.  Binding and instruction-specific validity remain semantic.

Validate syntax separately from machine semantics:

- [x] Add focused fixtures for every source form in `how_to/900_inline_assembly.jai`, including feature headers, macros receiving registers, compile-time execution, VSIB addressing, EVEX broadcast/rounding/masking, and polymorphic mnemonic sizes.  Focused AST and round-trip fixtures cover the tutorial's basic instructions, immediate sizes, register declarations/pinning, symbolic and parenthesised memory constants, feature blocks, register macros, `#run`, VSIB gathers, EVEX modifiers, and fixed/polymorphic sizes.  The complete tutorial also parses without diagnostics and reconstructs exactly; compiler semantics remain separate.
- [x] Compare valid fixtures with the compiler for node kind, source location, and enclosing-tree placement.  Differential fixtures now compare direct and conditional-branch `Code_Asm` nodes, including feature headers and multiline source, against parser kinds, directive-token coordinates, and parent-block paths.  The compiler reports only the `#asm` directive location while the parser spans the full block; conditional block location anchors also differ, so positions are compared relative to the common outer block. `Code_Asm` exposes only opaque payload fields (`b1`/`b2`/`b3`), making payload equality impossible until the compiler exposes assembly internals.
- [x] Compile valid and intentionally invalid assembly fixtures with the Jai compiler to capture semantic diagnostics, but do not duplicate mnemonic lookup, operand-form matching, immediate ranges, feature gates, register allocation, or encoding in the parser.  Typechecked workspace fixtures include registers, pinning, memory, constants, macros, and in-range byte immediates.  Full compiler runs reject syntactically complete unknown mnemonics, out-of-range byte immediates, and invalid operand forms with captured error categories and source locations; the parser reports zero syntax diagnostics for these cases.  Feature validation, allocation, and encoding remain compiler responsibilities.
- [x] Recover malformed assembly at the next semicolon or closing `}` without handing instruction operands to the high-level statement parser.  Focused fixtures cover missing semicolons, missing commas before names or immediates, malformed and unclosed memory, invalid modifiers and masks, and EOF-truncated blocks.  Diagnostics retain source spans and partial assembly nodes; subsequent assembly instructions and high-level statements stay in their own scopes, and malformed sources reconstruct exactly.
- [x] Require `how_to/900_inline_assembly.jai` to parse as `COMPLETE` with zero diagnostics and round-trip byte-for-byte before marking inline assembly parsing complete.  The focused test reads the real tutorial file and asserts all three conditions; the full `how_to` corpus also remains 84/84 complete with zero diagnostics.

#### 13.3 Parse For-Expansion Syntax

`how_to/730_for_expansions.jai` uses the normal `Code_For` node with additional source-level controls.  The public AST already exposes `want_replacement_for_expansion`, `want_pointer_expression`, `want_reverse_expression`, and `for_flags`; parse those fields now, but defer lookup and execution of the expansion macro until semantic analysis.  `macro_expansion_procedure_call`, `ident_decl`, and `index_decl` are typechecked/generated fields and must remain unset during syntax parsing.

Parse the complete `for` prefix grammar:

- [x] Parse an optional named expansion selector immediately after `for`, as in `for :positive_vibes_only value, index: holder`, and store its expression in `want_replacement_for_expansion`.  Preserve the absence of a selector so semantic lookup can use the conventional `for_expansion` name.  Existing `:utf8_iter` and default-loop fixtures check both cases.
- [x] Parse literal reverse and pointer flags independently and in combination: `for < value`, `for * value`, `for < * value`, and `for <* value`.  Set `.REVERSE` and `.POINTER` in `for_flags`; do not use mutually exclusive parsing for the two flags.  Focused and compiler fixtures cover both individual flags and spaced/adjacent combinations.
- [x] Allow a named selector after literal flags, as in `for < :polite dummy`, and define one canonical parse order while accepting the spaced and adjacent forms shown in the guide.  Existing spaced and adjacent combined-flag fixtures retain `:utf8_iter` after the flags.
- [x] Parse controlled flags `<=expression` and `*=expression` into `want_reverse_expression` and `want_pointer_expression`.  Support either flag alone and both together, including the comma-disambiguated form `for *=pointer_expression, <=reverse_expression collection`.
- [x] Define where a controlled-flag expression stops without consuming the iteration expression.  Controlled values use prefix parsing, so comparison or assignment flags require parentheses; without them, those operators belong to the following iteration expression or produce a syntax diagnostic.  Both controlled flags require a separating comma in either order, with a missing-comma diagnostic retaining both flags and the collection.  Focused AST, compiler-differential, and round-trip fixtures cover these boundaries; the 84-file corpus remains complete with zero diagnostics.
- [x] Reject or recover duplicate literal/controlled forms of the same flag deterministically, while preserving all source tokens for round-tripping.  Repeated flags report at the duplicate token; the first spelling wins, and focused fixtures cover both flags, both mixed orders, and exact reconstruction.

Preserve iterator bindings and loop shape:

- [x] Parse implicit `it`/`it_index`, a renamed value (`for value: collection`), and renamed value/index pairs (`for value, index: collection`) with the selected expansion syntax.  Implicit names leave syntax-owned binding fields unset; focused and compiler-differential fixtures cover selected expansions with literal and controlled flags and exact round-trips.
- [x] Preserve iterator identifiers marked with Jai's backtick syntax, as in the source form `` for `it, `it_index: collection ``, by setting their source-spelled identifier flags, so expansion macros can deliberately export the bindings to their caller.  Both explicit binding nodes retain `.HAS_SCOPE_MODIFIER`; focused token/round-trip and raw compiler AST fixtures pass.
- [x] Retain existing range-loop parsing separately from for-expansion selection, including `iteration_expression_right`, and add ambiguity fixtures proving that selector/flag syntax does not consume range operators or the loop body.  Plain, literal-flag, and controlled selected ranges retain both endpoints and separate bodies/following statements; focused round-trip and compiler AST fixtures pass.
- [x] Parse both single-statement and braced bodies for all selector and flag combinations, retaining parent/owning-statement links and exact token spans.  Focused matrix fixtures cover 22 valid prefix forms with both body forms, following statements, parent/owner links, and byte-for-byte round trips; selected literal and controlled cases match compiler nodes.

Preserve syntax used inside expansion procedures:

- [x] Differentially verify the `for_expansion :: (value, body: Code, flags: For_Flags) #expand` declaration shape, including value and pointer receiver forms.  Treat the conventional procedure name and signature as ordinary declarations during syntax parsing.  Focused AST/round-trip and raw compiler comparisons cover both receivers; syntax comparison uses the source-spelled declaration name rather than the compiler's unpopulated raw header name.
- [x] Preserve declarations exported with Jai's backtick syntax, including `` `it ``, `` `it_index ``, and additional user-defined names such as `` `visited_index ``.  Existing declaration flags retain each source-spelled export; focused flag/span/round-trip and raw compiler AST fixtures pass.
- [x] Complete `#insert` replacement parsing for `#insert(break=statement, continue=statement, remove=statement) body`, populating `break_replacement`, `continue_replacement`, and `remove_replacement`.  Existing parsing retains targeted loop controls such as `break y` and rejection replacements such as `#assert(false)`; focused AST/round-trip and raw compiler differential fixtures pass.
- [x] Verify that a plain `#insert body` remains distinct from replacement-bearing insertion and that inserted expansion output remains a semantic/generated field rather than syntax-owned AST.  Focused fixtures check null replacement fields on plain insertion, populated fields on replacement-bearing insertion, null `expansion` for both, and exact reconstruction; existing compiler differential fixtures compare both source forms without generated output.

Validate and recover at the syntax layer:

- [x] Add focused and compiler-differential fixtures for every loop spelling in `how_to/730_for_expansions.jai`: default and named selectors; renamed iterators; `<`, `*`, `< *`, and `<*`; controlled `<=` and `*=` flags; combined controlled flags; and backticked iterator bindings.  The focused body-form matrix checks spans, ownership, and exact round-trips; raw compiler AST fixtures compare the guide's named selectors, literal and controlled flags, and exported binding forms.
- [x] Compare parser fields with raw compiler `Code_For` nodes before typechecking.  Normalisation now covers both controlled pointer/reverse expressions alongside selectors, bindings, flags, iteration, and body; `ident_decl`, `index_decl`, and `macro_expansion_procedure_call` stay excluded, and focused fixtures confirm they remain null on both syntax trees.
- [x] Add malformed fixtures for a missing selector, missing controlled-flag expression, duplicate flags, missing comma between controlled flags, missing iterator after a comma, missing binding colon, and truncated body.  Focused fixtures cover both controlled-flag kinds, partial bindings, diagnostics, and exact source reconstruction; broader prefix synchronisation is checked separately below.
- [x] Synchronise malformed prefixes at the iteration expression or loop body without reinterpreting the body as top-level declarations, and keep partial `Parser_For` nodes stable.  Focused file-level fixtures verify partial loops with malformed selectors, controlled flags, bindings, commas, and duplicate flags; braced and single-statement bodies stay attached while following procedure and file declarations retain their scopes and sources round-trip exactly.
- [x] Require `how_to/730_for_expansions.jai` to parse as `COMPLETE` with zero diagnostics and round-trip byte-for-byte before marking for-expansion syntax complete.  A dedicated focused fixture reads the real guide and checks all three conditions; expansion semantics remain deferred.

#### 13.4 Evaluate Identifier Interning Before Name Resolution

Previously `cached_make_atom` copied every identifier spelling; its commented implementation depended on the compiler's `active_load.atom_table`, which this standalone lexer does not have.  Parser imports copy names by default after the comparison below; opt-in imports can use a per-source table, while standalone lexers copy names unless given optional storage.  Pointer identity must not substitute for string equality across parses.  Table lookups and per-file retention may outweigh savings on small or mostly unique inputs.

- [x] Establish a baseline for identifier allocations, peak retained memory, and lex/parse time on repeated-name, mostly unique-name, and `how_to` inputs; measure keyword-heavy inputs separately before changing storage.  Measurements and limitations follow.

Historical copying baseline (Windows x64): the benchmark used 1,000 `value := value + 1;` statements (repeated), 1,000 distinct `value_N := 1;` statements (unique), 1,000 `if true { while false { break; } }` statements inside a procedure (keywords), or all 84 `how_to/*.jai` files.  Input files/source strings were loaded before the timed region and before the memory snapshot.  Each phase ran in a fresh process; lex consumed tokens without building an AST, while parse called `parse_file` and retained its result.  The count columns classify nonempty names copied by the lexer; the allocation column is the live Basic memory-debugger allocation delta from the `-x64` build, including non-name allocations.  Times are medians of five fresh-process runs of the `-o -llvm` build.  Keyword and note names use the same copying path and are shown separately.

| Input | Phase | Identifier / keyword / note copies | Copied name bytes | Retained allocations | Retained bytes | Peak retained bytes at file checkpoints | Median time (ms) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Repeated | Lex | 2,000 / 0 / 0 | 10,000 | 2,000 | 10,000 | 10,000 | 0.247 |
| Repeated | Parse | 2,000 / 0 / 0 | 10,000 | 2,009 | 1,591,071 | 1,591,071 | 1.662 |
| Unique | Lex | 1,000 / 0 / 0 | 8,890 | 1,000 | 8,890 | 8,890 | 0.174 |
| Unique | Parse | 1,000 / 0 / 0 | 8,890 | 1,006 | 1,393,353 | 1,393,353 | 1.260 |
| Keywords | Lex | 1 / 5,000 / 0 | 21,005 | 5,001 | 21,005 | 21,005 | 0.390 |
| Keywords | Parse | 1 / 5,000 / 0 | 21,005 | 5,016 | 3,109,404 | 3,109,404 | 2.759 |
| `how_to` | Lex | 13,278 / 1,909 / 1 | 89,806 | 17,389 | 127,644 | 127,644 | 6.235 |
| `how_to` | Parse | 13,218 / 1,899 / 1 | 89,480 | 17,517 | 16,189,421 | 16,189,421 | 18.065 |

The baseline above was recorded before interning; its benchmark harness has since been removed, and the `how_to` source and parser have changed.  The debug build used Basic's `MEMORY_DEBUGGER`; its time is not a performance baseline.  Sub-millisecond synthetic runs are sensitive to timing noise; compare like-for-like builds and environments.  The reported peak is the maximum live-allocation delta sampled after each file, not a true in-file high-water mark; it equals final retained bytes for these inputs.  Pool-managed allocations are represented by their backing allocations.  The historical `how_to` lex run emitted lexer diagnostics for source forms in the corpus; the parse run completed.

Historical comparison (Windows x64, 2026-09-27, same parser revision and input for each pair): copying versus opt-in interning.  Lex used the copying handler in both modes.  The name-byte count measures token names, not the number of bytes actually copied when interning is enabled.  Timings are medians of five fresh processes; memory and checkpoint peaks used the debug build.

| Input | Phase | Copy allocs / bytes / peak bytes / ms | Intern allocs / bytes / peak bytes / ms |
| --- | --- | --- | --- |
| Repeated | Lex | 2,000 / 10,000 / 10,000 / 0.315 | Same (standalone lexer) |
| Repeated | Parse | 2,009 / 1,591,071 / 1,591,071 / 1.972 | 10 / 1,582,351 / 1,582,351 / 1.795 |
| Unique | Lex | 1,000 / 8,890 / 8,890 / 0.182 | Same (standalone lexer) |
| Unique | Parse | 1,006 / 1,393,353 / 1,393,353 / 1.525 | 7 / 1,466,383 / 1,466,383 / 1.474 |
| Keywords | Lex | 5,001 / 21,005 / 21,005 / 0.422 | Same (standalone lexer) |
| Keywords | Parse | 5,016 / 3,109,404 / 3,109,404 / 3.273 | 5,016 / 3,110,679 / 3,110,679 / 3.383 |
| `how_to` | Lex | 17,472 / 128,473 / 128,473 / 5.723 | Same (standalone lexer) |
| `how_to` | Parse | 17,601 / 16,255,786 / 16,255,786 / 23.923 | 4,396 / 16,484,466 / 16,484,466 / 22.582 |

Interning saves allocations, but increases retained/peak memory by 73,030 bytes on unique names and 228,680 bytes on `how_to`; the keyword workload also gains no speed or allocation benefit.  Small timing differences fluctuate between runs, and the current `how_to` files differ from the historical copying baseline, so the same-revision comparison is the decision gate.  Keep copying as the parser default; retain interning only as an explicit opt-in for workloads that benefit from it.

- [x] Define the lifetime and ownership of canonical names across lexer reuse, materialised tokens, AST nodes, `release_parser_tree`, and borrowed source changes.  Keep token text and trivia lossless; do not attach the table to compiler `active_load` or free names while retained tokens or nodes still reference them.  Contract below.

Canonical-name ownership contract for opt-in identifier interning:

- With `INTERN_IDENTIFIERS=true`, each `Parsed_Source` owns an independent identifier table and fallback pool, separate from its AST node pool.  Its local lexer borrows that storage through an optional identifier callback; default imports and lexers without supplied storage retain the copying path.  Concurrent opt-in parses use separate tables, with no shared lock or compiler `active_load` dependency.  The public token layout remains unchanged.
- An identifier token's `ident_value.name` is the canonical value of its parsed spelling (including the existing backtick interpretation).  Unchanged contiguous spellings borrow caller-owned source; normalised spellings and names from lexer-owned file input live in the fallback pool, never in lexer scratch space.  `ident_value.hash` and all name comparisons retain value semantics; equal names within one parse may share storage, but pointer identity across parses is never required.  Resolve hash collisions by comparing spelling bytes.  Keywords and `NOTE` names retain the copying path.
- Resetting a lexer may overwrite its ring-buffer slots and, for file input, free the old `Lexer.input`.  Callers supplying identifier storage must retain borrowed sources referenced by its table until the table is released; file-input names are copied, so those names survive reset, though borrowed trivia does not.  Materialised tokens and AST names remain valid after the parser's local lexer goes away.  `release_parser_tree` frees only AST nodes and child arrays; in opt-in mode, after callers finish with retained tokens, `release_parser_names` releases table and fallback pool storage and invalidates token identifier names.  It has no names to release in default copying mode.  Separate parses do not share ownership.
- `source`, `fully_pathed_filename`, `original_text`, and trivia remain borrowed; token byte spans are offsets into the borrowed source.  Keep the input alive and unchanged while using materialised tokens or reconstruction, even after tree release.  Original bytes (including backticks and spacing) are reconstructed from source views, not from normalised names.  String literal payloads and note spelling remain outside the identifier table.

- [x] Implement opt-in per-source identifier interning and stable name storage after the lifetime contract; retain value-based lookup semantics, handle collisions, and keep the public token layout and keyword recognition correct.  `intern_identifier` looks up by string value and retains a source view or pool-backed normalised spelling.  Standalone lexers and default parser imports copy names; keywords and notes stay copied.  The comparison below explains why the interning implementation remains opt-in.
- [x] Add focused tests for repeated and distinct names, hash collisions, backticked identifiers, notes, keywords, lexer reset, separate parse lifetimes, and exact trivia round-trips; run the existing parser, differential, and corpus suites.  The parser-owned table retains only identifier spellings, distinguishes a real 32-bit hash collision, preserves backticked names and exact source bytes, and keeps an independent parse usable after another parse's tree, names, and source are released.  All three suites pass; the `how_to` corpus is 84/84 complete with zero diagnostics.
- [x] Compare allocation, peak memory, and elapsed time with the baseline; keep interning only if it provides a measurable benefit without regressions, otherwise document the result and retain the copying path.  Same-revision measurements above show retained-memory regressions for unique names and the guide corpus despite fewer allocations, so copying remains the default and the measured interning variant requires explicit opt-in.

### 14. Establish Recovery and Restart Contracts

- [x] Define explicit missing/error nodes or equivalent recovery records.  `Parsed_Source.recovery_records` retains half-open spans for missing tokens and expressions, skipped source, and invalid source kept in the AST, with stable indices into diagnostics and synthetic tokens when present.  Focused truncation, skip, duplicate-flag, synchronisation, continuation, and exact round-trip fixtures pass; the differential suite and 84/84 `how_to` corpus remain clean.  Lexer-only errors remain separate.
- [x] Record restart points at declarations and blocks.  `Parsed_Source.restart_points` stores tree-independent, half-open spans for completed declarations and blocks, including recovered constructs and the empty file root.  Focused clean/recovered/nested/empty/lifetime fixtures pass; the differential suite and 84/84 zero-diagnostic `how_to` corpus remain clean.  Reparse context and reuse across edits are audited in section 16.
- [x] Keep diagnostics deterministic while source is incomplete.  Repeated parses of empty and truncated files preserve ordered diagnostic kinds, half-open spans, expected/actual tokens, recovery actions, messages, related information, and synthetic-token positions; concrete-token errors retain their positions as later input arrives.  EOF diagnostics may change when input is appended, and prior concrete errors take `RECOVERED` precedence over `INCOMPLETE`.  Focused fixtures, the differential suite, and the 84/84 zero-diagnostic `how_to` corpus pass.

These syntax contracts should be stable before introducing bindings or reusing parsed regions.

### 15. Build Semantic Foundations

- [x] Build lexical scopes and bind declarations.  Pool-owned scopes track file, procedure, block, aggregate, and case-arm ownership; named declarations and parameters bind ordinary identifier references after parsing, including forward references, shadowing, and compound declarations but not reassignment.  Member names after `.` and unresolved names remain unbound.  Scope and identifier links are invalidated by `release_parser_tree`; imports, `using`, overloads, and generated names remain later semantic work.  Focused fixtures and the differential suite pass; the `how_to` corpus remains 84/84 complete with zero diagnostics.

Establish how bindings attach to syntax and become invalid after an edit before reusing tokens or AST nodes.

---

- [x] `render_diagnostic_line` already accepts an optional `tab_size` (default 4) and expands tabs in both the source and caret alignment, independently of terminal tab stops.
- [x] `Identifier_Storage` retains only identifier spellings, not the entire input: resetting lexer-owned file input invalidates its source-backed trivia, while stored names survive.  Parser imports borrow caller-owned source; `release_parser_tree` frees the separate AST pool before `release_parser_names` frees opt-in identifier storage, and neither release frees the source. Clarified these lifetimes in the README.
- [x] Clarify that `set_identifier_storage(*lexer, null)` copies subsequent identifier names instead of interning them; previously produced tokens keep their original name lifetimes.
- [x] Explain why syntax comparisons omit context-generated flags such as `IS_GLOBAL`: workspace placement and later compiler processing are outside the standalone parser's source-spelled flag comparison.
- [x] An explicit semicolon after a braced `ifx` declaration terminates the declaration, not a separate empty statement: the existing compiler differential fixture expects one declaration node. Clarified the README and checked the parser's statement count and round-trip.
- [x] Correct the outdated README claim: `using,map(expression)` is supported syntactically and the advanced-using guide parses completely; semantic mapping is still pending.
- [x] Explain why recovery records survive `release_parser_tree`: their spans and indices refer to separate retained token, synthetic-token, and diagnostic arrays, while source text still borrows the caller's input and AST pointers are invalidated.
- [x] Explain the current lexer-only reporting gap: the lexer logs message/location but exposes only `reported_error` to the parser, so unification needs structured lexer error events; `RECOVERED` without a parser diagnostic remains possible.
- [x] Explain restart-point limits with a concrete retained-token example: spans belong to the original parse snapshot, while AST scopes are released and edited source is fully reparsed without reusing old tokens or nodes.
- [x] Illustrate nested synchronisation with `bad(inner; still_inner); next`: recovery ignores the inner semicolon and stops before the outer one; bracket and brace depth likewise protect their internal separators.
- [x] Parse mixed declaration/assignment targets such as `a=, b := proc()` and `a:, b = proc()` with compiler-matching per-target modifiers and scope bindings; focused recovery, round-trip, and differential fixtures pass.
- [x] Clarify lexical binding as a post-parse spelling lookup, including forward references, inner-scope shadowing, member-name exclusions, and why unresolved names require section 18 semantics rather than parser diagnostics.

---
### 16. Support Incremental and Resumable Parsing

- [x] Define ownership and invalidation for borrowed source, token spans, pool-allocated nodes, and attached bindings across edits.  Edits create independent immutable source/parse snapshots; token and byte spans, diagnostics, recovery/restart records, nodes, scopes, and binding links are snapshot-local and are not reused in the replacement.  Retain the old borrowed source while using its views; `release_parser_tree` invalidates pool-owned nodes and bindings but preserves tokens and token-based records, and opt-in names are released only after tree and name users are done.  A focused insertion/reparse/lifetime fixture, differential suite, and 84/84 zero-diagnostic `how_to` corpus pass; AST copying is audited below.
- [x] Define and test a file edit API with old-snapshot byte coordinates and independent lifetimes.  `parse_file_edit` accepts `[start, end)` and a caller-owned complete replacement source, checks bounds and unchanged prefix/suffix, and returns a new parse or an empty result with `false`.  It retains the filename and takes warning mode explicitly; focused insertion, invalid-range, binding, and lifetime fixtures pass.  Byte offsets remain canonical; a line/column conversion helper (with explicit character encoding and line-start lookup) can be added for editor clients without changing the API.
- [x] Re-lex only the affected source region where possible.  Trivia-enabled clean snapshots binary-search token byte spans, copy prefix tokens, and re-lex from the preceding token through a matching shifted suffix or EOF.  Copied tokens get new source-backed text/trivia views, independent copied or interned names and string values, shifted byte offsets and token indices, and adjusted line/column positions.  Lexer errors continue to EOF; old diagnostics, contextual here strings, and non-trivia imports fall back to full lexing.  Fresh AST construction regenerates diagnostics and other parser records.  Focused fresh-parse comparisons cover boundary edits, newlines, comments, strings, here strings, EOF trivia, and exact round-trips; AST reuse remains separate.
- [x] Reuse unchanged AST regions after edits only after reparsing to a matching syntactic boundary.  Copy reusable subtrees into the new pool, shift their token spans by the token-count delta, and remap source-backed views; rebuild ownership, scopes, bindings, and diagnostics when dependencies change, including forward references.  Fall back to a full parse if convergence cannot be proven.  Compare incremental results with full parses for spans, diagnostics, bindings, reconstruction, and independent lifetimes.  Finish the explicit audit below by classifying every parsed declaration, expression/type node, and block/statement context as safely reusable or deliberately reparsed; adding reuse for every Jai construct is not required.
	- [x] Reuse matching top-level declarations only when their full token span and following semicolon match outside the edit.
	Supported subtrees include scalar and aggregate literals, `!`/`~`/postfix-dereference unary expressions, arithmetic/member/subscript expressions, calls with named arguments or context replacements, and explicit casts with identifier or single-pointer-to-identifier targets; unsupported syntax parses normally.
	- [x] Copy eligible nodes, call/context arrays, and aggregate info/type records into the new pool; shift child spans, remap names and decoded strings, and rebuild bindings and references, including forward references and non-lexical field/argument labels.
	Focused fresh-parse comparisons cover spans, restart points, diagnostics, reconstruction, and old-snapshot release.
	- [x] Verify that non-trivia file edits instantiate and take the full-parse fallback, including declaration notes and compound declarations.
	- [x] Pair unchanged nested declaration blocks with their old opening-brace boundaries and reuse eligible child declarations while rebuilding each new block's scope and ownership.
	Focused one- and two-level insertion fixtures compare spans, restart points, forward bindings, reconstruction, and old-snapshot release with full parses; editing the opening brace declines pairing.
	- [x] Reuse array subscript expressions with eligible base and index children through the existing binary-node copier; compare shifted spans, rebuilt index bindings, and old-snapshot release with a fresh parse.
	- [x] Reuse postfix-dereference expressions with eligible children through the existing unary-node copier; compare shifted spans, rebuilt bindings, and old-snapshot release with a fresh parse.
	- [x] Reuse prefix-minus expressions with eligible children through the same unary copier.
	A named-operand fixture verifies direct reuse, shifted spans, rebuilt binding, diagnostics, reconstruction, and old-snapshot release against a fresh parse.
	- [x] Reuse prefix-plus expressions with eligible children through the unary copier.
	A named-operand fixture verifies direct reuse, shifted spans, rebuilt binding, reconstruction, and old-snapshot release against a fresh parse; changing `+` to `-` declines reuse and matches a fresh parse.
	- [x] Reuse prefix `*` expressions with eligible children through the unary copier.
	A named-operand fixture verifies direct reuse, shifted spans and locations, rebuilt binding, diagnostics, reconstruction, and old-snapshot release against a fresh parse; changing `*` to `+` declines reuse and matches a fresh parse.
	- [x] Reuse `(.*)` pointer-dereference expressions with eligible children through the unary copier.
	A named-operand fixture verifies direct reuse, shifted spans and locations, rebuilt binding, diagnostics, reconstruction, and old-snapshot release against a fresh parse; replacing `(.*)` with `*` declines reuse and matches a fresh parse.
	- [x] Reuse `type_of(value)`, `is_constant(value)`, and `code_of(value)` expression queries with eligible children by copying the query node and rebuilding its operand reference.
	Compiler-accepted fixtures verify direct reuse, spans and locations, bindings, diagnostics, reconstruction, and old-snapshot release against fresh parses; changing `type_of` to `is_constant` declines reuse and matches a fresh parse.
	- [x] Reuse `size_of(Target)` type queries with eligible type wrappers, copying the query and rebuilding the operand reference.
	A compiler-accepted identifier target verifies direct reuse, shifted spans and locations, binding, diagnostics, reconstruction, and old-snapshot release against a fresh parse; changing `size_of` to `type_info` declines reuse.
	- [x] Reuse `type_info(Target)` type queries with eligible type wrappers through the same copier.
	A compiler-accepted identifier target verifies direct reuse, shifted spans and locations, rebuilt binding, diagnostics, reconstruction, and old-snapshot release against a fresh parse; editing the query keyword still declines reuse.
	- [x] Reuse `initializer_of(Target)` type queries with eligible type wrappers through the same copier.
	A compiler-accepted struct with a non-zero default verifies a callable initialiser and direct query reuse, shifted spans and locations, rebuilt target binding, diagnostics, reconstruction, and old-snapshot release against a fresh parse; richer operand graphs remain excluded.
	- [x] Reuse `%` expressions with eligible children through the existing binary-node copier.
	A two-identifier fixture verifies direct reuse, shifted spans, rebuilt bindings, diagnostics, reconstruction, and old-snapshot release against a fresh parse; other unverified binary operators still fall back.
	- [x] Reuse `==`, `!=`, `<`, `<=`, `>`, and `>=` expressions with eligible children through the existing binary-node copier.
	Two-identifier fixtures verify direct reuse, shifted spans and locations, rebuilt bindings, diagnostics, reconstruction, and old-snapshot release against fresh parses; changing `==` to `!=` or `<` to `<=` declines reuse.
	Other unverified operators still fall back.
	- [x] Reuse nested `||` and `&&` expressions with eligible children, preserving their precedence and rebuilt references.
	A three-identifier fixture checks direct reuse, spans, diagnostics, reconstruction, and old-snapshot release against a fresh parse; changing `||` to `&&` declines reuse and matches a fresh parse.
	- [x] Reuse nested `|`, `&`, and `^` expressions with eligible children, preserving their equal-precedence left-associative tree and rebuilt references.
	A four-identifier fixture checks direct reuse, spans, diagnostics, reconstruction, and old-snapshot release against a fresh parse; changing `|` to `&` declines reuse and matches a fresh parse.
	- [x] Reuse `<<`, `>>`, `<<<`, and `>>>` expressions with eligible children through the binary-node copier.
	Fixtures for each spelling verify direct reuse, spans, rebuilt bindings, reconstruction, and old-snapshot release against fresh parses; changing `<<` to `<<<` declines reuse and matches a fresh parse.
	- [x] Reuse explicit casts with identifier targets and eligible values, rebuilding the target's type-instantiation wrapper and both bindings in the new pool.
	Focused fresh-parse and lifetime checks pass.
	- [x] Reuse explicit casts with a single pointer-to-identifier target, copying its pointer and pointee wrappers into the new pool with shifted spans and locations.
	Focused binding, fresh-parse, and old-snapshot release checks pass.
	- [x] Reuse double-pointer-to-identifier cast targets and typed declarations through the recursive type-wrapper copier.
	Named targets and values verify direct reuse, both wrapper spans and locations, rebuilt forward bindings, diagnostics, reconstruction, and old-snapshot release against fresh parses; deleting one `*` declines reuse and reparses correctly.
	- [x] Reuse plain `[]Type` array-view targets in casts and typed declarations through the recursive type-wrapper copier.
	Direct reuse, view spans and locations, rebuilt type/value bindings, diagnostics, reconstruction, and old-snapshot release agree with fresh parses; changing `[]` to `[..]` declines reuse.
	- [x] Reuse `[..]Type` resizable-array annotations with eligible element types through the same wrapper copier.
	A typed-declaration fixture verifies direct reuse, shifted view and child spans, rebuilt type/value bindings, diagnostics, reconstruction, and old-snapshot release against a fresh parse.
	- [x] Reuse `[size]Type` fixed-array annotations and cast targets with eligible dimensions and element types.
	Copy the dimension before its element type, rebuilding all dimension/type/value bindings; direct reuse, spans, diagnostics, reconstruction, and old-snapshot release agree with fresh parses.
	Replacing `size` with `4` declines reuse; a compiler-accepted `[#run 4]` dimension still falls back.
	- [x] Reuse `name: Type = value;` declarations with a one-identifier type and eligible value, rebuilding the type wrapper and both forward references in parse order.
	Focused fresh-parse, restart-point, reconstruction, and lifetime checks pass.
	- [x] Reuse `name: *Type = value;` with a single pointer-to-identifier annotation via the shared cast/declaration type-wrapper copier.
	Focused fresh-parse bindings, spans, reconstruction, and lifetime checks pass; richer non-pointer type graphs still fall back.
	- [x] Reuse `name: Type;` and `name: *Type;` with no explicit initialiser.
	Require the type to end at the semicolon, copy type wrappers and forward references into the new pool, and compare bindings, spans, diagnostics, reconstruction, and old-snapshot release with fresh parses; the explicit `= ---` skip-initialisation form still falls back.
	- [x] Reuse exact two-or-more-name `left, right :: value;` compound declarations with eligible values.
	Copy the argument array and shared declaration properties into the new pool, rebuild all name bindings and forward references, and compare two-, three-, and four-name spans, restart points, reconstruction, and old-snapshot release with fresh parses; noted compounds fall back.
	- [x] Reuse `left, right: Type = value;` and `left, middle, right: *Type = value;` compounds with eligible values and type annotations.
	Copy the type wrapper before the expression, rebuild all name bindings and both forward references, and compare shifted spans, diagnostics, reconstruction, and old-snapshot release with fresh parses; unsupported dimension expressions still fall back.
	- [x] Verify `left, right: **Type = value;` compounds reuse the recursive pointer wrapper and register both names in the new scope.
	Direct reuse, pointer and leaf spans, forward type/value and declared-name bindings, diagnostics, reconstruction, and old-snapshot release agree with a fresh parse.
	- [x] Verify `left, right: [size]Type = value;` compounds copy the eligible dimension before the element type and register both declared names in the new scope.
	A compiler-accepted named-dimension form passes direct reuse, fresh-parse spans and bindings, diagnostics, reconstruction, and old-snapshot release; `[#run 4]` dimensions still fall back.
	- [x] Reuse `left, right: Type;` and `left, middle, right: *Type;` with no explicit initialiser.
	Require the eligible type to end at the semicolon, copy the type wrapper and all declared names into the new pool, and compare forward bindings, spans, diagnostics, reconstruction, and old-snapshot release with fresh parses; the explicit `= ---` skip-initialisation form still falls back.
	- [x] Verify `left, right: **Type;` without an explicit initialiser reuses with the recursive pointer type ending at the semicolon.
	Direct reuse, both pointer-wrapper spans and locations, forward type and declared-name bindings, diagnostics, reconstruction, and old-snapshot release agree with a fresh parse; the explicit `= ---` skip-initialisation form remains excluded.
	- [x] Verify `left, right: [size]Type;` without an initialiser reuses when the fixed-array type ends at the semicolon.
	Compiler-accepted syntax and direct reuse agree with a fresh parse for dimension and type bindings, declared-name bindings, spans, diagnostics, reconstruction, and old-snapshot release.
	- [x] Reuse exact `left, right = value;` compound reassignments with two or more unmodified names and an eligible RHS.
	Copy the targets without registering references or adding declaration bindings, rebuild the RHS reference, and compare two- and three-name spans, existing bindings, reconstruction, and old-snapshot release with fresh parses; modifier-bearing targets still fall back.
	- [x] Audit base simple declarations: untyped `:=`/`::`, typed `=`, typed constant `:`, and typed declarations without an explicit initialiser versus `= ---`.
	Eligible forms directly reuse with fresh-parse spans, flags, and bindings; changing typed `:` to `=` declines reuse.
	Compiler-accepted `= ---`, `Basic :: #import "Basic";`, and `using global: State;` forms decline reuse and match fresh parses for flags or wrappers, spans, bindings, diagnostics, reconstruction, and old-snapshot release.
	Prefix modifiers, declaration metadata, richer expression/type graphs, and other directive nodes are covered by separate audits below.
	- [x] Audit compound declarations and reassignments.
	Reuse only complete two-or-more-name declarations or reassignments with plain identifier targets and eligible owned children; reparse everything else.
	Complete the sub-steps below before closing this item.
		- [x] Check arity and operator paths: two-, three-, and four-name declarations, typed/untyped forms, and two-/three-name reassignments reuse; only declarations add target bindings, while reassignments retain existing targets and rebuild RHS references.
		- [x] Check default versus explicitly skipped initialisation: typed compounds with no initialiser reuse; compiler-accepted `left, right: s64 = ---;` declines reuse and reparses with `.IS_UNINITIALIZED`, no expression, type spans, and both declared-name bindings.
		- [x] Check eligible type annotations: identifier, pointers, fixed arrays with named/literal/binary dimensions, views, resizable arrays, and nested pointer-to-view wrappers reuse with fresh-parse spans, references, and independent lifetimes.
		A compiler-accepted `[2]Target = value` compound also copies an eligible initialiser and rebuilds type/value references.
		- [x] Check excluded targets and mixed modifiers against compiler-accepted source: declaration versus reassignment bindings, member/index/dereference targets, and both orders of mixed declared/existing targets match fresh parses after an edit; procedure bodies reparse, and unmodified reassignment targets do not add bindings.
		- [x] Check excluded annotations and compound metadata: compiler-accepted procedure/query types, `[#run 4]` dimensions, notes (including opaque source-spelled arguments), and alignment decline reuse and match fresh parses for available child locations, flags, bindings, and old-snapshot release.
		- [x] Check candidate boundaries for compounds: arity, separator/operator, target spelling, and type-token edits decline reuse while the unchanged following declaration still reuses; deleting a semicolon declines reuse and matches fresh recovery records, statement shapes, diagnostics, and reconstruction.
		- [x] Run focused parser, compiler-differential, and full `how_to` corpus gates; verify representative Jai compiler syntax and release temporary probe sources, executables, PDBs, and linker outputs.
		All gates pass; corpus completes 84/84 with zero diagnostics, representative compiler probes pass, and temporary probes are removed.
	- [x] Audit declaration metadata: notes and their arguments, alignment, import targets, flags, and other parsed properties.
	Copy every owned child and source-backed field before allowing reuse, otherwise explicitly test fallback.
	Complete the sub-steps below before closing this item.
		- [x] Check note tokens and opaque arguments on simple and compound declarations.
		A shifted `value: s64; @Tag(1)` declines reuse and matches fresh note text, spans, flags, following bindings, reconstruction, and old-snapshot release; compound `@Tag(1)` fallback is also covered.
		- [x] Check alignment on simple and compound typed declarations.
		Compiler-accepted `value: s64 #align 16;` and `left, right: s64 #align 16;` decline direct reuse and match fresh parses for alignment value and spans, flags, bindings, diagnostics, reconstruction, and old-snapshot release.
		- [x] Check import declarations and `import_target`: source-spelled `#import` is an excluded directive-expression payload, while `Code_Declaration.import_target` stays unset during syntax parsing.
		Fallback agrees with a fresh parse for decoded name, spans, rebuilt binding, and old-snapshot release.
		- [x] Check source-spelled declaration flags and string metadata.
		Declarations using `#no_reset`, `$`/`$$`, `#program_export` names, `#elsewhere`, or `= ---` decline reuse and match fresh flags, names, bindings, and lifetimes; backticked names directly reuse with their source spelling and scope flag intact.
		- [x] Check edits at metadata boundaries and combinations of notes, alignment, and flags.
		Edits inside alignment, opaque note arguments, and an export-name string on an aligned noted declaration decline reuse; unchanged following declarations still reuse with fresh bindings, spans, reconstruction, and independent source lifetimes.
		- [x] Run focused parser, compiler-differential, and full `how_to` corpus gates; compiler fixtures cover representative import, alignment, note, and prefix-flag syntax.
		All gates pass, the corpus completes 84/84 with zero diagnostics, and no temporary probes were created.
	- [x] Audit expression literals and aggregates: number/string variants, here strings, arrays, structs, typed elements, nested members, and source-backed payloads.
	Verify existing eligible forms and fallback for contextual or unowned data.
	Complete the sub-steps below before closing this item.
		- [x] Check decimal, hex, binary, floating-point, `#char`, and true/false literals.
		Shifted candidates directly reuse and match fresh values, flags, spans, locations, bindings, reconstruction, and old-snapshot release.
		- [x] Check ordinary decoded strings versus contextual and here strings.
		Ordinary one-token strings directly reuse with a new-snapshot decoded value; here strings decline reuse.
		`#filepath` previously reused without a remappable `.STRING` token; it now declines reuse and matches a fresh parse for filename-backed value, spans, binding, and old-source release.
		- [x] Check array literals, typed element wrappers, nested structs, references, and source-backed members.
		Eligible arrays directly reuse pool-owned member arrays and rebuilt type/reference links; arrays containing `null` decline reuse.
		The array-alignment field is rejected by the guard but has no source-populated path in the current aggregate parser.
		- [x] Check struct literals, typed variants, nested string members, and named or unowned child graphs.
		Eligible structs directly reuse pool-owned arguments and type wrappers, with decoded strings valid after old-source release; named members and `null` children deliberately reparse with fresh bindings and spans.
		- [x] Check edits inside aggregate payloads versus shifted intact candidates.
		Changing an array number or struct string declines reuse of that candidate while the unchanged following declaration still reuses and binds to the reparsed declaration; fresh spans, diagnostics, reconstruction, and old-source release agree.
		Scalar operator/edit boundaries remain covered by the separate candidate-syntax audit.
		- [x] Run focused parser, compiler-differential, and full `how_to` corpus gates.
		All pass; compiler AST fixtures cover representative scalar, aggregate, and here-string syntax, and the corpus completes 84/84 with zero diagnostics.
	- [x] Audit unary and binary expressions by parsed operator kind, including unverified operators, precedence, grouping, member/subscript chains, and short-circuit forms.
	Reuse only eligible child graphs; test fallback for each excluded operator family.
	Complete the sub-steps below before closing this item.
		- [x] Check eligible prefix/postfix unary kinds and their child graphs against fresh spans, flags, bindings, and old-snapshot release; unary dot and unowned `null` operands deliberately fall back.
		- [x] Check eligible arithmetic, comparison, bitwise, shift/rotate, and logical kinds against fresh parse trees and direct reuse; existing fixtures cover precedence, associativity, grouped arithmetic, and nested short-circuit forms.
		- [x] Check member/subscript chains with eligible children versus non-identifier member operands and unowned indices; grouped chains rebuild object/index bindings while member labels remain non-lexical.
		- [x] Classify excluded parsed unary/binary families: unary dot and all parsed assignment operator kinds decline direct reuse and match fresh bindings, spans, diagnostics, and independent lifetimes.
		`..` is parsed by `for` into separate iteration expressions, not a binary operator node.
		- [x] Check edits to operator tokens, grouping, and child syntax: edited candidates reparse while unchanged following declarations still reuse with fresh bindings and reconstruction.
		- [x] Run focused parser, compiler-differential, and full `how_to` corpus gates; representative compiler fixtures pass, the corpus completes 84/84 with zero diagnostics, and `git diff --check` is clean.
	- [x] Audit calls and casts: positional/named arguments, context replacement, procedure/operand expressions, labels, and unverified cast-target graphs.
	Copy arrays and references or prove fallback where ownership is not established.
		- [x] Check eligible positional and named calls, including member callee and binary operand graphs: copied argument arrays, unbound labels, fresh bindings, shifted spans, and independent lifetimes match fresh parses.
		- [x] Check context replacement with eligible and excluded child expressions: eligible context arrays copy into the new pool; named assignment and unowned `null` context children decline reuse, with fresh bindings and old-snapshot release.
		- [x] Check eligible prefix/postfix cast forms and flags with owned identifier, pointer, and array target wrappers and rebuilt operands; modifier and postfix flags, fresh spans, bindings, and lifetimes match.
		Auto-casts deliberately fall back without a target wrapper.
		- [x] Check excluded call/cast graphs: unowned callee, argument, context child, or cast operand, plus compile-time dimension and procedure-type cast targets, decline reuse.
		Callee, label, argument, context separator, cast-target, and operand edits reparse changed candidates while an intact follower still reuses.
		- [x] Run focused parser, compiler-differential, full `how_to` corpus, and patch checks: all pass; compiler fixtures include a cast modifier, and the corpus completes 84/84 with zero diagnostics.
	- [x] Audit expression/type queries, directives, conditional values, and compile-time expressions by node kind.
	Record which children and dependencies are owned; test fresh-parse fallback for excluded forms.
		- [x] Verify `type_of`, `is_constant`, and `code_of` with owned operands directly copy and match fresh bindings, spans, and lifetimes.
		These are all parsed expression-query kinds; `null` and nested `#run` children deliberately reparse.
		- [x] Verify `size_of`, `type_info`, and `initializer_of` with owned type wrappers directly copy and match fresh bindings, spans, and lifetimes.
		These are all parsed type-query kinds; compile-time array dimensions deliberately reparse.
		- [x] Classify expression directives by parsed node kind: run/assert, code/caller-code, insert, bake, import, load, library, exists, location, bytes, procedure-name, poke-name, wildcard, this, and context-type nodes decline reuse.
		Focused fallbacks check representative payloads, flags, source-backed names, and fresh lifetimes; `#char` lowers to an eligible number literal, `#procedure_of_call` to an eligible flagged call, while `#filepath` and here strings retain the separately tested literal fallback.
		Declaration/statement contexts remain in their block audits.
		- [x] Classify value-form `ifx` and `#ifx` as excluded `.IF` nodes with owned condition/branches and static flags; compile-time `#run`, `#code`, `#insert`, and `#bake` nodes reparse with fresh child graphs and independent lifetimes.
		- [x] Check edits inside excluded payloads against an unchanged following declaration: a `#code` operand replacement declines reuse while the intact follower still reuses with fresh bindings.
		Focused parser, compiler-differential, full `how_to` corpus, and patch gates pass; the corpus completes 84/84 with zero diagnostics.
	- [x] Audit type instantiations: pointer, fixed/view/resizable array, dimension expressions, type-valued expressions, procedure and polymorphic types, and inferred/other parsed wrappers.
	Rebuild nested types and references only where eligible; test fallback for every other family.
		- [x] Verify eligible identifier leaves and recursive pointer, fixed-array, view, and resizable wrappers; compare nested spans, flags, dimension/type bindings, pool ownership, and old-snapshot release with fresh parses.
		- [x] Check dimension-expression ownership, including nested arithmetic and compile-time payloads, and type-valued expression leaves beyond plain identifiers; prove direct reuse or deliberate fallback for each shape.
		- [x] Classify polymorphic/restricted, `#type`, procedure, varargs, inferred, and other parsed type wrappers by populated children and flags; verify fallback with fresh bindings, locations, and independent lifetimes.
		- [x] Check edits at nested type and dimension boundaries while unchanged following declarations still reuse; run focused parser, compiler-differential, full `how_to` corpus, and patch gates before closing this audit.
	- [x] Inventory every `Code_Node.Kind` enum value in `Compiler`: mark it parser-reachable versus compiler-only, eligible for copying versus deliberate reparse, and the child/ownership boundary and fallback test that proves the decision.
	Leave no reachable node implicitly reusable via a generic copier case; repeat the inventory if the enum changes.
		- [x] Map all enum values to parser builder functions or parser-absent states; repeat the mapping when compiler or parser adds a kind.
		- [x] Check the expression/type and declaration copy paths against the map, including an explicit rejection for any unhandled copier kind.
		- [x] Exercise fallback for each parser-reachable excluded kind, with fresh-parse bindings, spans, reconstruction, and independent lifetimes where it can be an unchanged declaration candidate.
			- [x] Probe declaration-position `DIRECTIVE_SCOPE`, `DIRECTIVE_THROUGH`, `DIRECTIVE_ADD_CONTEXT`, `DIRECTIVE_OVERLAY`, `DIRECTIVE_MODIFY`, and `DIRECTIVE_MODULE_PARAMETERS` after a shifted edit; reject direct copying, compare fresh spans/bindings, reconstruct, and release the old snapshot independently.
			- [x] Probe remaining statement and control-flow kinds (`BLOCK`, `PROCEDURE_BODY`, `WHILE`, `IF`, `FOR`, `CASE`, `RETURN`, `LOOP_CONTROL`, `DEFER`, `PUSH_CONTEXT`, `USING`) at their actual enclosing boundaries; procedure-body fixtures compare shifted statements, selected owned children, fresh bindings, and old-source release.
			`CASE` and `LOOP_CONTROL` are child-only nodes of `IF` and `WHILE` here.
			- [x] Probe procedure/aggregate and metadata kinds (`ENUM`, `STRUCT`, `PROCEDURE_HEADER`, `NOTE`, `PLACEHOLDER`, `ASM`, `CONTEXT`, `COMMA_SEPARATED_ARGUMENTS`) where they can occur under a declaration; the expression/file/statement probes and existing note/compound fallback fixtures distinguish direct candidates from child-only nodes.
			- [x] Reconcile all reachable directive and expression/type kinds against real parse/edit probes, including nested payloads and source-backed names; the excluded-expression matrix, type and compound fallback fixtures, and file-position directive probes reject non-owned candidates while an eligible following declaration still copies.
		- [x] Run the focused parser, compiler-differential, full `how_to` corpus, and patch gates before closing the inventory.
		Both executables exit successfully, the bounded corpus is 84/84 complete with zero diagnostics, and `git diff --check` is clean.
	- [x] Audit declaration-block matching at file and nested levels: opening/closing braces, block kind, old/new statement order, candidate token span, trailing semicolon, and token text/flags.
	Reuse only with matching boundaries and owner; otherwise reparse.
		- [x] Match nested blocks only under a paired parent of the same kind with intact opening and balanced closing braces; reject edited parents and moved closing braces while comparing fresh bindings, spans, diagnostics, reconstruction, and snapshot lifetimes.
		- [x] Check file and nested declaration candidate order, full token span, semicolon, and token types/text/flags; existing insertion, syntax-replacement, semicolon, compound, and nested-scope fixtures cover acceptance and fallback.
		- [x] Run focused parser, compiler-differential, corpus, and patch gates for the boundary/ownership change; the corpus is 84/84 complete with zero diagnostics.
	- [x] Audit imperative and procedure-body blocks, including statements, local declarations, return/defer/loop/conditional bodies, and nested scopes.
	Pair stable boundaries and rebuild parent/scope links only if provable; otherwise verify fallback.
		- [x] Keep `IMPERATIVE` blocks as reparse boundaries: `parse_block_node` only pairs `DATA_DECLARATIONS` blocks for child reuse; procedure headers and statement nodes cannot pass the simple-declaration copier.
		A shifted unchanged procedure body and an edit within its local declaration both create independent body/statement nodes.
		- [x] Compare braced and single-statement conditional/loop bodies, return, defer, and other statement kinds with fresh parses.
		Nested local shadowing, references to file declarations, body/branch parent and owner links, spans, restart points, reconstruction, and old-snapshot release agree with fresh parses.
		- [x] Run the focused parser, compiler-differential, and full `how_to` corpus gates; the corpus remains 84/84 complete with zero diagnostics.
		Aggregate/enum/case-arm ownership and other block kinds are checked separately below.
	- [x] Audit aggregate, enum, and case-arm bodies, including members, generated/implicit bindings, and shadowing.
	Rebuild ownership and child arrays only if provable; otherwise verify fallback.
		- [x] Keep aggregate bodies as reparse boundaries: `parse_aggregate_block` builds fresh scope and member arrays rather than invoking the declaration copier.
		Shifted and inside-field edits rebuild member nodes, field references, and field-default assignment links; both results match fresh parses and survive release of the old snapshot.
		- [x] Keep enum bodies, including bare members and static `#if` member branches, as reparse boundaries.
		Shifted and inside-branch edits create fresh child arrays and matching spans; bare member identifiers have no syntax-owned resolved declaration, so generated enum values remain semantic work.
		- [x] Keep case arms as reparse boundaries: `parse_case_block` builds new arm blocks and scopes.
		Shifted and inside-arm edits preserve each arm's owner/parent links and local shadowing, with bindings matching fresh parses after old-snapshot release.
		- [x] Run the focused parser, compiler-differential, and full `how_to` corpus gates.
		All pass; the corpus remains 84/84 complete with zero diagnostics.
	- [x] Inventory every `Code_Block.block_type` (`IMPERATIVE`, `DATA_DECLARATIONS`, `ARGUMENTS`, `RETURNS`, `STRUCT_ARGUMENTS`, `CONSTANTS`, and `UNINITIALIZED`) and remaining statement/branch parse entry points.
	Mark each a stable reuse boundary or an intentional reparse boundary, with a test for that decision.
		- [x] `DATA_DECLARATIONS`: file roots build new block/scope arrays and may copy eligible declarations; braced nested declaration blocks pair only under matched boundaries and may copy eligible children.
		Aggregate/enum bodies use a separate builder function and reparse.
		A single-statement static declaration branch has no braced pairing: shifted edits rebuild its wrapper and child with fresh bindings, spans, ownership, and independent lifetime.
		- [x] `IMPERATIVE`: `parse_statement`, braced/unbraced `parse_statement_block`, while/for/if/defer/push-context dispatch, switch/case arms, and procedure bodies create new blocks or statements.
		Value-form `ifx` branches and expression-form quick-lambda implicit-return blocks are also fresh after a shifted edit; focused fixtures compare their owners, flags, spans, and old-snapshot release with fresh parses.
		- [x] `STRUCT_ARGUMENTS`: `parse_aggregate_parameter_block` builds parameter arrays outside the declaration-block reuse path.
		Shifted and inside-parameter edits reparse the block and preserve references from aggregate members to its parameters, matching fresh parses after old-source release.
		- [x] `ARGUMENTS`, `RETURNS`, `CONSTANTS`, and `UNINITIALIZED` are compiler block-type values not emitted by this syntax parser.
		Procedure parameters/returns are arrays on procedure headers, not `Parser_Block` nodes of those types; no reuse boundary exists to test for absent builder functions.
		- [x] Run focused parser, compiler-differential, full `how_to` corpus, and patch gates.
		The executable suites pass, and the corpus remains 84/84 complete with zero diagnostics.
	- [x] Verify that inserting an inner declaration shadows an outer binding for an unchanged reused identifier in a nested declaration block.
	Direct reuse, fresh-parse binding targets, spans, diagnostics, reconstruction, and old-snapshot release agree; other scope and boundary invalidation cases are covered by the audits below.
	- [x] Verify deleting or renaming a declaration outside an unchanged reused `use := target;` invalidates its old reference.
	Direct reuse still succeeds for the unchanged declaration, while fresh and incremental parses both leave its reference unresolved; spans, diagnostics, reconstruction, and snapshot lifetimes agree.
	- [x] Verify replacement of an operator and deletion of expression tokens inside a candidate declaration both decline direct reuse.
	The unchanged following declaration still reuses, resolves to the reparsed binding, and matches a fresh parse for spans, diagnostics, reconstruction, and old-snapshot lifetime.
	- [x] Verify removing a declaration's following semicolon declines direct reuse, while inserting comment trivia before an intact semicolon retains reuse.
	Compare both edit results with fresh parses for status, diagnostics, restart points, spans or bindings, and exact reconstruction; other semicolon and trivia boundaries are covered below.
	- [x] Verify edits that only increase or decrease indentation before an unchanged nested declaration preserve reuse.
	Compare direct reuse of both declarations with fresh parses for token spans, line/column locations, bindings, diagnostics, restart points, exact reconstruction, and independent old/new lifetimes.
	- [x] Verify moving a nested declaration block's closing brace past a declaration changes that declaration's scope ownership without retaining stale bindings.
	The changed closing brace now rejects block pairing and child reuse; the fallback matches a fresh parse for spans, new binding targets, diagnostics, reconstruction, and independent lifetimes; other delimiter edits are covered below.
	- [x] Verify recovered old snapshots, from both parser diagnostics and lexer errors, decline direct reuse even for unchanged valid declarations after an edit.
	The replacement reparses from source and matches fresh parses for status, token spans, bindings, diagnostic and recovery counts, restart points, reconstruction, and independent lifetimes.
	- [x] Exercise edits to candidate syntax: insertion, deletion, and replacement at opening/closing delimiters, operators, identifiers, type tokens, and semicolons, including nested boundaries and edits spanning more than one node.
	Assert reuse only with an unchanged matching candidate and semicolon.
		- [x] Insert and remove grouped expression delimiters, insert expression tokens, replace operators and identifier/type tokens, and add/remove array-type brackets within otherwise eligible declarations.
		Direct probes reject changed candidates while an unchanged following declaration still copies and binds to the reparsed declaration; fresh spans, diagnostics, reconstruction, and old-source release agree.
		- [x] Replace a span covering two declarations and edit a child inside matched declaration-block braces.
		The changed child declines direct reuse while an intact sibling in the same paired block still copies; existing brace-opening and moved-closing tests reject broken nested boundaries.
		- [x] Insert a semicolon into an expression and replace a required semicolon with `:`; both reject candidate copying and agree with fresh recovery, spans, and reconstruction.
		Existing simple/compound deletion fixtures reject missing semicolons, while a comment before an intact semicolon preserves reuse.
		- [x] Run focused parser, compiler-differential, full `how_to` corpus, and patch gates; the corpus remains 84/84 complete with zero diagnostics.
	- [x] Exercise source-position edits: whitespace, newlines, comments, strings, and trivia before/inside/after candidates.
	Check token and byte shifts, line/column locations, source-backed views, restart points, and exact reconstruction.
		- [x] Insert and remove prefix comment/newline trivia; insert leading whitespace, candidate-local newline and comment trivia, inter-declaration comment/newline trivia, and trailing comment trivia.
		Unchanged candidates copy except for the candidate-local newline, which declines reuse; an unchanged follower still copies.
		- [x] Replace string contents inside a candidate; direct reuse declines while the follower copies and resolves to the new declaration.
		Compare every token's byte bounds, trivia, and line/column with a fresh parse, along with declaration spans, literal source views after releasing old storage, restart points, diagnostics, and exact reconstruction.
		- [x] Run focused parser, compiler-differential, full `how_to` corpus, and patch gates; the corpus remains 84/84 complete with zero diagnostics.
	- [x] Exercise dependency edits: add/remove/rename/reorder declarations, imports, using, forward references, shadowing, and scope moves across nested boundaries.
	Compare new bindings and diagnostics with a fresh parse; never retain old-snapshot scope links.
		- [x] Add/remove/rename/reorder declarations around unchanged references, including insertion of a forward binding that was previously unresolved.
		Unchanged references copy and bind only to replacement-snapshot declarations; fresh spans, diagnostics, and old-source release agree.
		Existing removal/rename fixtures also check unresolved bindings.
		- [x] Replace an import payload and rename a type used by a `using` wrapper.
		The edited import and unchanged `using` wrapper decline direct copying, while following declarations copy and bind to freshly parsed owners; unresolved type references, diagnostics, and reconstruction match fresh parses.
		- [x] Move a declaration from an inner block to file scope and check an unchanged outer reference gains its new binding.
		Existing nested-shadow insertion and closing-brace move fixtures cover the reverse boundary and new inner bindings; no surviving reference points to an old-snapshot declaration.
		- [x] Run focused parser, compiler-differential, corpus, and patch gates; the corpus remains 84/84 complete with zero diagnostics.
	- [x] Exercise recovery and lexer-mode fallbacks: malformed old/new snapshots, lexer errors, non-trivia builds, non-trivia imports, and ambiguous convergence.
	Prove that reuse declines and full re-lex/reparse is used where required.
		- [x] Repair old parser and lexer errors and introduce new parser and lexer errors.
		Old recovered snapshots trigger the full-lex guard and decline direct AST copying; edited candidates in newly recovered snapshots decline copying, while fresh tokens, diagnostics, recovery records, and reconstruction agree.
		Unaffected candidates are not required to decline when only the new snapshot recovers.
		- [x] Edit an import payload in the non-trivia build: direct declaration reuse is disabled, and fresh token types/locations, import name, following binding, diagnostics, and restart points agree after independent old-tree release.
		- [x] Insert within repeated numeric declaration tokens and shift a contextual here string.
		Fresh token text/trivia, byte and line locations, diagnostics, and reconstruction agree across convergence; the edited declaration declines AST reuse while an unchanged follower may copy.
		Old here strings force full lexing.
		- [x] Run focused parser, compiler-differential, corpus, and patch gates; the corpus remains 84/84 complete with zero diagnostics.
	- [x] For every eligible graph and intentionally excluded family above, compare incremental and fresh parses for AST kind/flags, token and byte spans, locations, source-backed views, diagnostics, restart/recovery records, bindings, and exact reconstruction.
	Assert direct reuse for eligible cases and fallback for excluded ones.
		- [x] Audit eligible declaration, expression, type, and nested-block fixtures for direct-copy probes, fresh AST kind/flags, child spans and bindings, token views, records, and reconstruction; add missing assertions at representative ownership boundaries.
			- [x] Strengthen representative direct-copy boundaries: typed compound declarations, calls, and the binary-operator matrix compare kind/flags and owned child spans; a recursive pointer/array/view type and paired nested declaration block also compare child locations, bindings, full token views, restart/recovery counts, reconstruction, and views after old-source release.
			Focused tests pass.
			- [x] Extend full fresh token, byte/trivia, diagnostic/recovery/restart, and reconstruction checks to the eligible typed/simple and compound declarations, aggregate arrays/structs, unary and binary operators, calls, cast modifiers, expression/type queries, and pointer/array/view wrappers.
			Direct probes, child flags/spans, bindings, and independent old-source lifetimes remain checked at their owning fixtures; excluded families are verified below.
		- [x] Audit excluded expression/type, metadata, statement, directive, and block fixtures for guard rejection and fresh-parse equivalence; keep non-copyable contexts explicit.
		Direct probes reject excluded declaration candidates while unchanged followers copy; fresh node flags, token byte/trivia views, diagnostic/recovery/restart contents, bindings, reconstruction, and old-source lifetimes agree.
		Imperative, aggregate, enum, case, and synthetic blocks remain reparsed; paired declaration blocks are covered by the eligible audit.
		Focused and differential tests pass, and the corpus completes 84/84 with zero diagnostics.
		- [x] Compare nonempty parser recovery diagnostics and records by contents as well as counts.
		Eligible scalar and excluded-expression cases compare token byte positions and source-backed views with fresh parses, including after old-source release; wider family audits remain above.
		- [x] Run focused parser, compiler-differential, corpus, and patch gates for the scalar/excluded-expression/recovery comparisons (84/84 corpus files complete, zero diagnostics); the gates were rerun after the remaining family audits before closing the parent item.
	- [x] Release old and new snapshots independently (including names and borrowed source) after reuse and fallback; verify copied nodes, arrays, scopes, and string views remain valid for the surviving snapshot.
	A focused two-order fixture probes direct compound copying and `#run` fallback, then checks surviving child arrays, bindings, branch ownership, identifier/token views, and reconstruction after releasing the other tree, name storage, and borrowed source.
	The focused suite passes.
	- [x] Verify representative fixtures with the Jai compiler, then run the focused parser suite, compiler-differential suite, and full `how_to` corpus after the shape and invalidation audit.
	Compiler-backed fixtures cover representative compound/typed/metadata declarations, type and query forms, static blocks, directives, and fallbacks; both executable suites pass, and the corpus is 84/84 complete with zero diagnostics.
	- [x] Run focused, compiler-differential, and full-corpus checks after nested declaration-block, cast-target, typed (with and without initialiser), two-or-more-name compound declaration, prefix-minus, and remainder expression reuse: all pass, with 84/84 `how_to` files complete and zero diagnostics.
	The final shape/fallback audit gates also passed above.

`Compiler.Code_Node.Kind` inventory (explicit values 0-58 except unused 13; 58 members). "Reachable" means emitted by this syntax parser, not every state the compiler may produce. The only AST-copy entry point is `reuse_simple_declaration`: it accepts a complete simple/compound declaration at a matching semicolon, checks owned expression/type graphs, then copies into the replacement pool. `reusable_expression` and `reusable_type_instantiation` reject all kinds not explicitly listed; the copier now rejects an unexpected kind rather than interpreting it as binary. `test_excluded_expression_nodes` checks guard rejection for all current non-whitelisted enum values; this synthetic check does not replace the per-family parse/edit fallback fixtures. The tests cited below are evidence for the listed shape, not a claim that every variant of a kind reuses.

| Kinds (each enum member appears once) | Parser reachability / reuse boundary | Existing evidence or missing gate |
| --- | --- | --- |
| `UNINITIALIZED`, `TYPE_DEFINITION`, `EXTRACT`, `MAKE_VARARGS`, `DIRECTIVE_PLACE`, `DIRECTIVE_COMPILE_TIME`, `RESOLVED_OVERLOAD` | No builder function in this parser; uninitialised is a default/sentinel, the others are compiler states not emitted as parser nodes. No AST copy. | Builder function and guard inventory; repeat when parser or compiler adds a kind. |
| `LITERAL`, `IDENT`, `UNARY_OPERATOR`, `BINARY_OPERATOR` | Conditional expression copy: scalar/owned aggregate payloads and decoded strings; remapped identifier names and new-scope references; recursively owned operator children. Unowned literal variants, operators, or operands reparse. | `test_scalar_literal_ast_reuse`, `test_aggregate_ast_reuse`, `test_unary_ast_reuse`, `check_excluded_operator_fallback`; `test_excluded_expression_nodes` checks a binary expression with a `---` uninitialised child falling back. |
| `PROCEDURE_CALL`, `CAST` | Conditional expression copy: new-pool callee, arguments, labels, context arrays, cast type wrappers and operands; any unowned child reparses. | `test_call_ast_reuse`, `test_call_context_ast_reuse`, `test_cast_ast_reuse`, `test_call_cast_fallback`. |
| `EXPRESSION_QUERY`, `TYPE_QUERY`, `TYPE_INSTANTIATION` | Conditional expression/type copy: selected query operands and recursively eligible identifier/pointer/array wrappers only. Other directives, procedure/polymorphic types, and unowned dimensions reparse. | `test_excluded_expression_nodes`, `test_nested_type_instantiation_reuse`, `test_type_instantiation_fallback`. |
| `DECLARATION`, `COMPOUND_DECLARATION`, `COMMA_SEPARATED_ARGUMENTS` | Conditional declaration copy at a matching semicolon: new-pool argument list, plain names, eligible properties and references; notes, alignment, modifiers and other unowned metadata reparse. Argument records are children, not separate reuse candidates. | `test_compound_ast_reuse`, `test_typed_compound_ast_reuse`, `test_semicolon_boundary_ast_reuse`, metadata/compound fallback fixtures. |
| `BLOCK` | Parses new block/scope; matched declaration-block braces and parent ownership may select old child candidates, but the block itself is never copied. | `test_nested_block_ast_reuse`, `test_nested_block_scope_reuse`, `test_moved_closing_brace_ast_reuse`; the block-boundary audit is complete above. |
| `PROCEDURE_BODY`, `CONTEXT`, `WHILE`, `IF`, `LOOP_CONTROL`, `CASE`, `RETURN`, `FOR`, `ENUM`, `PROCEDURE_HEADER`, `STRUCT`, `PUSH_CONTEXT`, `NOTE`, `DEFER`, `USING`, `PLACEHOLDER`, `ASM` | Parser-created statement/header/aggregate/metadata nodes. No whole-node copy: their body, scope, arm, declaration, or opaque payload is not owned by the declaration copier. Child declarations may reuse only at a separately matched declaration block. | `test_excluded_statement_nodes` covers procedure-body statements and nested case/control nodes; `test_excluded_expression_nodes` covers value-form `IF`, `CONTEXT`, quick `PROCEDURE_HEADER`, `STRUCT`, and `ENUM`; `test_excluded_file_nodes` covers named `#placeholder`; note/compound fallback fixtures cover `NOTE` and `COMMA_SEPARATED_ARGUMENTS`. |
| `DIRECTIVE_BYTES`, `DIRECTIVE_IMPORT`, `DIRECTIVE_THIS`, `DIRECTIVE_THROUGH`, `DIRECTIVE_LOAD`, `DIRECTIVE_RUN`, `DIRECTIVE_CODE`, `DIRECTIVE_POKE_NAME`, `DIRECTIVE_BAKE`, `DIRECTIVE_MODIFY`, `DIRECTIVE_LIBRARY`, `DIRECTIVE_SCOPE`, `DIRECTIVE_LOCATION`, `DIRECTIVE_MODULE_PARAMETERS`, `DIRECTIVE_ADD_CONTEXT`, `DIRECTIVE_INSERT`, `DIRECTIVE_PROCEDURE_NAME`, `DIRECTIVE_WILDCARD`, `DIRECTIVE_EXISTS`, `DIRECTIVE_CONTEXT_TYPE`, `DIRECTIVE_OVERLAY` | Parser-created directives with source-backed names, operands, nested blocks, or context/metadata. No directive-node copy; `#char` and `#filepath` lower to literals with their own guard decisions. | Expression-directive probes in `test_excluded_expression_nodes`; file-position probes in `test_excluded_file_nodes` cover scope, through, add-context, overlay, modify, and module-parameters; block-boundary invalidation is audited above. |

### 17. Simplify and Optimise Before Further Semantic Work

Work through the remaining proposals in [simplify.md](simplify.md) in the order below.  Feature removal is a decision to justify, not an assumed outcome; the original line-count estimates are not performance evidence.  Keep the completed memory-investigation cleanup, fixture ownership checks, and bounded differential runner intact.  Preserve the explicit aggregate fixture here-string layout and the existing bit-packed numeric conversion ranks.

- [ ] SIMD validation and performance follow-ups.  Correctness coverage, implementation, automatic dispatch, default selection, and real-corpus token parity are complete; the remaining performance follow-ups below are not prerequisites for unrelated simplification work.
	- [x] Map both original C intrinsic blocks in [lexer.jai](lexer.jai) to available Jai SIMD operations and identify their CPU requirements.
		- [x] Map the identifier classifier to Jai SSE2 assembly and use `bsf` rather than requiring BMI1 `tzcnt`.
		Gate it on x64, where SSE2 is baseline.
		- [x] Map the line-comment scan to SSE2 equality masks for both newline and NUL, preserving scalar EOF and location semantics rather than copying the C reference's newline consumption unchanged.
	- [x] Implement the vectorised paths with a scalar fallback for unsupported CPUs and short inputs.
	Handle unaligned input, vector tails, and end-of-buffer boundaries without out-of-bounds reads.
		- [x] Add the SIMD option and the x64 identifier path.
		Bound 16-byte unaligned loads by input length and scratch capacity; retain scalar tails, backslash continuations, and overlong-identifier reporting/consumption.
		The current parameter is `USE_SIMD`, now enabled by default.
		- [x] Transcribe and integrate the line-comment path without changing trivia boundaries or line/column accounting.
		Read only complete 16-byte chunks and stop before the first newline or NUL; leave scalar tails and newline consumption to the existing lexer.
		- [x] Remove the original commented C reference blocks and obsolete transcription reminder after parity checks; retain the Jai implementations, scalar fallbacks, and scalar opt-out.
		- [x] Add 32-byte AVX2 identifier and line-comment paths.
		Use `Machine_X64.get_cpu_info()` as in the inline-assembly tutorial, plus XSAVE/OSXSAVE/AVX/AVX2 and XCR0 XMM/YMM checks; atomically cache availability per module instance.
		Keep SSE2 and scalar fallbacks, bounded source/scratch loads, nonzero-mask `bsf`, and `zeroupper` after AVX2 blocks.
		Core Ultra 5 135H supports usable AVX2 but reports no AVX-512F/BW.
		- [x] Add 64-byte AVX-512 identifier and line-comment paths.
		Require XSAVE/OSXSAVE/AVX/AVX-512F/BW and XCR0 mask `0xE6` for XMM/YMM/opmask/ZMM state; VL/DQ are not needed.
		Atomically cache availability, retain bounded source/scratch loads, use 64-bit stop masks and nonzero-mask `bsf`, keep both helpers `no_inline`, and finish with `zeroupper`.
		Prefer AVX-512, then AVX2, SSE2, and scalar tails.
		Fast/LLVM compilation and unsupported-host fallback checks pass; emitted ZMM/mask blocks have no internal legacy SSE spills/shuffles.
		- [x] Consolidate to one `USE_SIMD` module parameter, choosing the widest supported width that fits source/scratch bounds.
		Replace separate capability caches and four per-lexer booleans with one atomic module feature mask and one per-lexer mask.
		Remove forced-backend token/comment state, obsolete benchmark flags/imports, rotating backend collector loops, and verbose CPU dumps.
		Retain direct supported-width classifier checks, automatic-dispatch token/comment fixtures, one scalar/SIMD benchmark, and the reusable collector.
		Fast/LLVM tests and both corpus parity gates pass through an end-to-end collector run selecting AVX2 locally.
		- [x] Enable `USE_SIMD=true` by default at user request, retaining `USE_SIMD=false` as the scalar opt-out and existing CPU/OS guards.
		Pin benchmark and layout scalar reference imports to false.
		Fast/LLVM layout parity, parser token/AST integration, and both corpus parity checks pass locally with AVX2 selected; performance caveats remain unchanged.
	- [x] Compare SIMD and scalar results for token kinds, values, flags, source locations, trivia, and diagnostics.
	Cover vector-boundary lengths, comments, strings, non-ASCII bytes, malformed input, and truncated input.
		- [x] Extend [examples/layout_test.jai](examples/layout_test.jai) with 65,536 byte/lane/alignment classifier comparisons and 90 scalar/SIMD identifier token-stream comparisons.
		Check names/hashes, kinds/flags, coordinates, source/trivia views, and error flags at vector and 511-byte identifier boundaries, including continuations, ignored Unicode, comments, and EOF.
		The x64 layout executable passes.
		- [x] Compare line-comment cursor, column, line, and processed-line state against scalar scanning in 9,024 alignment/length/terminator cases, including logical EOF, newline, and NUL.
		The full layout executable passes under both `-x64` and `-o -llvm`.
		- [x] Compare scalar and SIMD materialised tokens for the real Invaders and full `how_to` corpora before timing: kinds, flags, backticks, byte/location spans, source/trivia views, identifier names/hashes, string values, and exact numeric payload bits.
		Matching NaNs require bitwise rather than floating equality; both corpora complete with zero lexer diagnostics.
		- [x] Expand classifier checks to 32 alignments, all lanes and byte values for forced SSE2 and AVX2 (393,216 comparisons total), plus 180 identifier token-stream and 36,096 line-comment state cases across both backends.
		Both `-x64` and `-o -llvm` pass; skip AVX2 execution on unsupported CPUs.
		Both real corpora pass complete-token parity with automatic guarded dispatch.
		- [x] Cover full diagnostic contents and additional string/malformed/truncated cases against an explicitly scalar reference.
		Extend the completed parser token/AST integration check to full-corpus AST parsing and compiler-differential fixtures with the default-enabled SIMD path.
			- [x] Capture ordered lexer errors and detail messages, including exact text and coordinates, in scalar/SIMD parity fixtures.
			Fast and LLVM checks pass for 21,780 source prefixes across vector and scratch boundaries, strings, malformed escapes/numbers/comments, non-ASCII/NUL bytes, and identifier continuations.
			Fix a scalar/shared-path crash when a string ends in a backslash: report EOF during the escape instead of casting the EOF sentinel to `u8`.
			- [x] Validate the expanded fixtures with here strings and procedure bodies under both backends, comparing parser status, full structured diagnostics (including related information), and recovery records against scalar parsing.
			Fast and LLVM pass for 26,532 prefixes and 2,794 ordered lexer error/detail records.
			Fix out-of-bounds declaration lookahead on truncated input by returning the retained EOF token from `parser_peek` beyond the stream.
			Local SSE2/AVX2 classifiers pass; AVX-512 remains hardware-skipped here.
			- [x] Run the default-SIMD parser suite and full `how_to` AST/round-trip corpus: 84/84 complete, zero diagnostics.
			Corpus log: `examples/.build/simd_ast_corpus.log`.
			- [x] Complete the default-SIMD compiler-differential run using two native workers, batches of 16, 2 GiB job limits, and 30-second timeouts: 24 sections, 4,175/4,175 fixtures, and 252/252 jobs pass, with max active workers 2 and max job commit 1,880,641,536 bytes.
			Log: `examples/.build/simd_default_differential.log`.
			After the subsequent EOF-lookahead fix, rerun focused fast/LLVM parity, the full parser suite, the 84-file corpus, and bounded Syntax fixtures (350/350), Declarations (70/70), and actual Runtime checks (8/8); all pass.
			Post-fix differential logs: `examples/.build/simd_*_after_eof.log`.
		- [x] Prepare hardware-gated AVX-512 fixtures covering 64 alignments, 64 lanes, all byte values (1,048,576 classifier comparisons), 64/128-byte vector boundaries, scratch-limit identifier tokens, and comment newline/NUL/EOF/tail state.
		Existing SSE2/AVX2 checks pass with expanded boundaries under both compilers; this host correctly reports AVX-512 execution checks `SKIPPED`.
		- [x] Run [examples/layout_test.jai](examples/layout_test.jai) with both `-x64` and `-o -llvm` on an AVX-512F/BW machine and confirm the AVX-512 checks report `PASS`.
		User-provided Ryzen 5 7600X / Windows 10 build 19045 / Cygwin 3.6.9 collection on 2026-10-14 confirms CPU/OS availability and classifier/token/comment parity under both backends with Jai beta 0.2.030 (built 2 July 2026).
		AVX-512 remains unavailable on the local Core Ultra machine.
	- [ ] Characterise workload-dependent SIMD performance beyond the completed real-corpus benchmarks.
	Record throughput, timing variability, compiler options, and CPU details; default selection is settled and does not require another benchmark gate.
		- [x] Add Windows `--benchmark DIRECTORY ...` mode to [examples/lex_all_files.jai](examples/lex_all_files.jai), preloading inputs and using high-resolution counters, per-file scoped allocation pools, two warmups, and nine alternating trials of 25 scans per mode.
		Exclude file I/O and compiler startup; include lexing, token materialisation, allocation, and cleanup, not AST parsing.
		- [x] Record two complete `-o -llvm` runs on Windows x64 / Intel Core Ultra 5 135H (2026-10-14).
		Invaders: 8 files, 75,331 bytes, 11,344 tokens including EOF; scalar/SIMD medians are 6.315/6.272 ms and 4.494/4.808 ms per scan (0.7% faster, then 7.0% slower).
		`how_to`: 84 files, 824,538 bytes, 46,835 tokens; medians are 20.968/20.449 ms and 20.866/19.879 ms (2.5% and 4.7% faster).
		Trial ranges overlap substantially; these historical runs do not establish a consistent application speedup.
		Logs are local under `examples/.build`.
		- [x] Add representative identifier/comment/string-heavy workloads, report throughput, and isolate allocator versus scan cost.
		Use repeated controlled measurements to explain workload differences, not to reselect the default.
			- [x] Add `lex_all_files --benchmark-workloads` and collector `--workloads`: 4,096 records each of short identifiers (192,512 bytes / 53,249 tokens), long identifiers (720,896 / 20,481), line comments (786,432 / 20,481), plain strings (512,000 / 20,481), and escaped strings (503,808 / 20,481).
			Include EOF in counts; verify complete scalar/SIMD token parity outside timing.
			- [x] Measure streaming and materialisation with fresh and primed/reset pools, retaining identical copied names/decoded strings.
			Report median/range, MiB/s, and Mtokens/s; count allocation/resize requests and cumulative requested bytes outside timing at token and backing-heap levels, asserting equal scalar/SIMD token-level counts.
			Streaming still allocates payloads; differences are storage/lifecycle sensitivity rather than exact additive pure-scan/allocation percentages.
			- [x] Collect three sequential `-o -llvm` rounds on Windows x64 / Core Ultra 5 135H / Jai beta 0.2.030, automatic AVX2: nine alternating scalar/SIMD trials of 25 scans after two warmups, with reused pools additionally primed before each timed trial.
			Fast/LLVM layout checks, both real-corpus benchmarks, all five workload phases, and allocation-count assertions pass.
			Report: `examples/.build/simd_timings_20261014T041357Z_8905/report.txt`; compiler options, CPU/source provenance, all trial ranges and throughputs retained there.
			AVX-512 remains unavailable locally.
			- [x] Record median-of-three round medians (scalar/SIMD ms): reused-pool streaming short identifiers 4.016/4.126, long identifiers 4.854/1.510, comments 1.843/1.090, plain strings 7.958/9.256, escaped strings 8.478/8.628.
			Corresponding throughput (scalar/SIMD MiB/s): 45.7/44.5, 141.6/455.3, 407.0/688.1, 61.4/52.8, 56.7/55.7.
			Fresh-pool materialisation medians: 16.426/15.872, 9.656/6.561, 6.189/5.103, 13.124/13.203, 13.660/15.213.
			Long identifiers and comments expose useful scan gains; short identifiers and strings show no consistent gain, and noisy phase ranges prohibit attributing every difference to SIMD or allocator time.
			- [x] Explain allocator dilution: streaming token requests total 122,880/696,320/20,480/483,328/446,464 bytes for the five workloads, and primed streaming needs zero backing requests.
			Materialisation adds token-array growth, raising cumulative requests to 17,947,584/9,608,128/8,932,288/9,395,136/9,358,272 bytes.
			Even primed materialisation makes 11 backing allocations requesting 17,817,253 bytes for short identifiers, or 10 requesting 8,904,342 bytes for each other workload: ordinary pool buckets persist, oversized token arrays do not.
			These are cumulative requests, not live/peak memory.
			Keep the SIMD default unchanged; actual clock-frequency effects remain the separate follow-up below.
		- [x] Investigate initial AVX2 timing regression with temporary forced-backend benchmark modes (since removed).
		An initial LLVM run measured scalar/AVX2 medians of 3.918/9.887 ms (Invaders) and 18.222/39.969 ms (`how_to`), with token parity PASS.
		A separate SSE2 run measured 4.767/4.417 ms and 23.174/22.425 ms.
		Module-level capability caching and removing explicit `inline` did not remove the regression because LLVM still auto-inlined the classifier.
		Logs: `examples/.build/avx2_final_timing.log` and `examples/.build/sse2_after_avx2.log`.
		- [x] Identify and remove the large AVX2 regression using function-scoped `no_inline` on the identifier classifier.
		Disassembly confirms LLVM's legacy SSE spills/shuffles no longer interleave YMM instructions before `zeroupper`; other inlining stays enabled.
		Fast and LLVM layout tests and both corpus token-parity checks pass.
		Scalar/AVX2 medians are 3.984/3.881 ms (Invaders) and 18.459/17.742 ms (`how_to`), 2.6% and 3.9% less time.
		Separate scalar/SSE2 medians are 3.914/3.759 ms and 21.391/20.406 ms.
		Overlapping ranges and independent runs do not establish an AVX2 advantage over SSE2; separate default-off options were subsequently replaced by automatic dispatch.
		Logs and disassembly: `examples/.build/*scoped_no_inline*`.
		- [x] Validate AVX-512 benchmark fallback with complete-token parity and explicit CPU/OS availability reporting using a temporary forced-backend mode (since removed).
		Unsupported-host Invaders and `how_to` parity passes; local timings measure fallback only, not AVX-512.
		The current `--benchmark` reports the widest automatic path.
		Earlier logs/disassembly are local in `examples/.build/avx512_fallback_timing.log` and `examples/.build/avx512_disassembly.txt`.
		- [x] Collect three rotating-order SSE2/AVX2/AVX-512 rounds on Ryzen 5 7600X after both layout builds pass, with AVX-512 availability true and full corpus parity PASS.
		Optimised LLVM timings use nine trials of 25 scans after two warmups per mode.
		Median of per-round elapsed reductions against each mode's own scalar baseline: Invaders SSE2/AVX2/AVX-512 = 2.51%/0.38%/0.80%; `how_to` = 1.66%/1.24%/2.26%.
		Ranges overlap and scalar baselines differ; no established wider-vector advantage.
		Invaders: 8 files, 75,331 bytes, 11,344 tokens; remote `how_to`: 84 files, 823,387 bytes, 46,576 tokens (different from the local corpus).
		User-provided report identifies commit `1e5b158796509b8515554d29c631fe02d8f47901` with a modified lexer, SHA-256 `66af0c03296a1367078e0bd9fb852840d99457fa9c24e1192664e27300f43c82`; report directory on that machine is `examples/.build/simd_timings_20261014T025725Z_3030`.
		- [ ] Measure actual AVX-512 clock-frequency effects before attributing the small timing differences; the collected report does not measure these directly.
		Scan-versus-allocation cost is covered by the workload follow-up above.
			- [x] Prepare a parity-checked 30-second scalar/automatic-SIMD corpus probe and [Windows effective-clock collection instructions](examples/SIMD_CLOCKS.md), including fixed affinity, alternating order, raw telemetry, and interpretation limits.
			Local LLVM scalar and automatic-AVX2 probes pass, the normal benchmark still runs, and the PowerShell handoff passes syntax validation; AVX-512 measurement requires the other machine.
			- [ ] Run the handoff on the AVX-512-capable machine and review paired per-core effective clocks, utilisation, temperature, power/limit flags, and timings.
			Retain raw telemetry and report unresolved differences honestly; do not block the AST-reuse investigation on this collection.
- [ ] Measure AST reuse on substantial real code before deciding whether to keep or drop it.
	- [x] Use the real source files under `../../examples/invaders`, or a comparably sized application corpus, as independent file snapshots rather than concatenating them into artificial syntax.
	Record files, bytes, lines, tokens, and baseline parse status; keep benchmark outputs local under `examples/.build`.
	The initial [baseline harness](examples/benchmark_ast_reuse.jai) runs with `-o -llvm`, trivia/default SIMD/copied names/binding, two warmups and 21 fresh-pool trials per file.
	On 2026-10-15, Invaders has 8 files, 75,331 bytes, 2,431 line positions (one plus LF bytes per nonempty file), and 11,344 tokens including EOF.
	All round-trip exactly; 6 are complete with zero diagnostics, while `first.jai` and `source/entities.jai` recover with 4 and 1 diagnostics respectively.
	Largest file `source/invaders.jai` (32,531 bytes / 4,725 tokens) has full-parse/cleanup median 1.629 ms, p95 2.115 ms; lex/AST-plus-binding medians are 0.907/0.450 ms.
	Report: `examples/.build/ast_reuse_baseline.log`.
	These are initial full-parse costs, not reuse benefits; separate recovered-snapshot fallbacks in the later comparison.
	- [x] Compare three modes on identical source snapshots and edit sequences: full lex/parse, incremental token materialisation with AST copying disabled, and the current incremental path with AST reuse enabled.
	Keep lexer implementation, trivia, binding, name storage, build options, and ownership equivalent so the AST-copy benefit is distinguishable from token reuse.
	The [benchmark](examples/benchmark_ast_reuse.jai) now runs a chained prefix-comment insertion/replacement/deletion in all three modes using one parser import, identical borrowed source revisions, edit validation, fresh independent backing pools, copied names, trivia/default SIMD, and lexical binding.
	Two warmups and 21 rotating-order trials report construction/validation lex and AST/binding times; samples average the three edits and exclude setup, cleanup, and initial snapshot construction.
	Local LLVM preliminary token/location/count/reconstruction checks pass for all 8 files, including after old-tree/pool release.
	Report: `examples/.build/ast_reuse_three_modes.log`.
	Largest file medians (`FULL`/`TOKENS`/`AST`) are 0.988/0.835/0.830 ms/update; clean-file AST-path differences versus token-only range from -2.1% to +4.3% with overlapping ranges.
	Recovered files cannot copy ASTs and their differences are not reuse benefits.
	Realistic edits, actual copy counts, deep fresh-parse equivalence, memory/ownership profiling, and the decision remain unchecked below.
	- [x] Replay realistic insertion, deletion, and replacement edits near the start, middle, and end of large files.
	Include eligible declarations and nested declaration blocks, edits within procedure bodies that fall back, scope/boundary changes, and malformed edits followed by repair; report eligible and fallback workloads separately.
	The [benchmark](examples/benchmark_ast_reuse.jai) selects actual syntax boundaries nearest 5%/50%/95%, prints byte positions and missing-construct skips, and prebuilds identical in-memory three-edit chains for all modes.
	Existing nested declaration blocks and adjacent simple declarations supply nested/scope-boundary cases.
	Local LLVM and fast-backend runs pass 88 sequences each: 8 trivia controls, 23 potentially eligible declaration contexts, 8 recovered-baseline cases, 21 procedure-body cases, 4 scope-boundary cases, and 24 malformed/repair cases.
	Clean baselines remain diagnostic-free after valid edits; malformed revisions add diagnostics and final repairs restore baseline status/counts.
	Reports: `examples/.build/ast_reuse_workloads.log` and `examples/.build/ast_reuse_workloads_fast.log`.
	Categories describe workloads, not actual copy counts; unaffected declarations may copy during fallback-region edits, and malformed/repair chains mix clean and recovered snapshots.
	Deep equivalence, observed reuse, full latency/memory/ownership costs, and the decision remain pending below.
	- [x] Verify each edited result against a fresh parse outside the timed region, including tree shape, flags, spans, locations, bindings, diagnostics, recovery/restart records, exact reconstruction, and validity after releasing the old snapshot.
	Count actually reused declarations rather than assuming the reuse path was exercised.
		- [x] Add the [deep snapshot oracle](examples/snapshot_oracle.jai), comparing concrete reflected fields, active literal unions, complete token payloads, diagnostic/related/synthetic/recovery/restart contents, and scope/binding/ownership graphs through bidirectional snapshot-independent object identities.
		Compare before and after poisoning/releasing independently owned old source/tree/names/pool.
		Ignore allocator backing/capacity and generated padding; fail explicitly for unhandled non-null pointer types, node kinds, and union variants.
		Queued pointer traversal avoids fast-backend stack overflow.
		Deliberate mismatch self-checks cover fields, aliases, same-name bindings, ownership, and records.
		- [x] Add default-off `TRACK_AST_REUSE` accounting at both successful declaration-copy exits, compiled out of timing builds.
		The benchmark's compile-time `verify-only` selection skips timing and reports copies per revision; an exact fixture counts simple, compound, and nested declarations while excluding a reparsed procedure.
		LLVM and fast runs each pass 88 sequences / 792 edited snapshots / 1,584 before-and-after comparisons, with 3,705 copy events across 126 of 264 AST-mode revisions.
		Full/token-only modes and recovered old snapshots assert zero copies.
		Logs: `examples/.build/ast_reuse_verified.log` and `examples/.build/ast_reuse_verified_fast.log`.
		- [x] Fix the real mismatch exposed by the oracle: copied dotted expressions now register in the new scope's `member_accesses` array in parse order.
		Extend existing direct member/chain reuse fixtures to assert registry entries and order.
		Parser suite, both verification backends, 84/84 zero-diagnostic exact-round-trip guide files, bounded differential Syntax 350/350, Declarations 70/70, actual Runtime 8/8, and the tracking-disabled LLVM benchmark pass.
		Differential gates use the native runner with 2 GiB process-tree limits, 30-second timeouts, and batches of at most 16 where supported; this is not a full differential-suite rerun.
		Full latency/memory/ownership measurements and the decision remain open below.
	- [x] Measure optimised end-to-end update latency as well as lexing and AST construction separately; exclude file I/O and compiler startup.
	Use warmups and repeated trials, report median and tail latency, absolute and relative savings, allocations/retained bytes, and old/new snapshot ownership costs.
	Keep correctness instrumentation out of timed runs and use the same inputs for every mode.
		- [x] Extend the [benchmark](examples/benchmark_ast_reuse.jai) to own identical source revisions in every mode and time new-pool/source acquisition through old-snapshot disposal.
		Report lex/internal validation, AST/binding, construction, ownership, and cleanup phases; report initial construction and final disposal separately.
		Two warmups and 21 rotating-order sequences produce 63 individual edit samples per mode, with median/p95/range and separate 21-trial tails per edit position.
		Report absolute/relative median and p95 lifecycle savings against full parsing and token-only parsing.
		Compile verification branches out of timed specialisations; keep edit generation, I/O, compiler startup, profiles, and reporting outside timing.
		- [x] Add an untimed allocation pass with caller demand, backing requests, requested bytes, live/peak backing-byte ledgers, source sizes, old/new overlap, post-old-release retention, and zero-byte final-release assertions.
		Exercise allocate/resize/size-less-free accounting.
		Exclude ledger/check storage and distinguish requested backing bytes from temporary/native allocator storage or process RAM.
		All 264 AST-versus-token revisions have identical cumulative requested and retained bytes in both optimised runs.
		Largest-file prefix insertion retains 2,854,463 new bytes plus 2,854,433 old bytes (5,708,896 overlap), with 1,774 caller requests totalling 2,823,866 bytes in both modes.
		- [x] Collect two local LLVM rounds on 2026-10-15: 88 workloads and 264 zero-retention ledger checks each; also pass the fast measurement/profile build and both deep-verification backends (88 sequences each).
		Largest-file prefix lifecycle medians FULL/TOKENS/AST are 1.3218/1.1127/1.1409 ms and 1.2646/1.0763/1.0811 ms; p95s are 1.5366/1.3980/1.2946 ms and 1.4964/1.3724/1.3409 ms.
		AST-versus-token median savings are -0.0282 ms (-2.53%) and -0.0048 ms (-0.45%); p95 savings 0.1034 ms (7.40%) and 0.0315 ms (2.30%), with overlapping ranges.
		[Run 1](examples/.build/ast_reuse_measurements.log), [run 2](examples/.build/ast_reuse_measurements_round2.log), and the [measurement definitions](README.md) document ownership costs and limits.
		These are local observations, not an agreed benefit threshold or keep/drop decision.
	- [ ] Agree a worthwhile latency/memory benefit before judging the measurements, then record the keep/drop decision and evidence.
	Do not remove AST reuse merely because its implementation or tests are large.
	- [ ] Implement the measured decision: if reuse stays, preserve its audited fallback and ownership contracts; if it goes, remove the AST copier and its private hooks while preserving `parse_file_edit`, edit validation, independently owned snapshots, and any separately justified token-reuse path.
	Update section 16's contracts and inventory to describe the chosen behaviour.
- [ ] Consolidate differential normalisers without changing comparison coverage.
	- [ ] Share parser/compiler node and declaration normalisation through the existing node-family conventions, retaining explicit handling of `#run` body wrapping, Poke_Name values, and any real field differences.
	- [ ] Preserve normalised field paths, structural diffs, borrowed-value lifetimes, failure snapshots, and the syntax/semantic comparison boundary.
	Verify representative parser/compiler pairs before deleting the duplicate implementations.
- [ ] Reduce repeated parser construction and control-flow idioms in small, independently checked changes.
	- [ ] Give generated parser node types their kind metadata and initialise it in `new_parser_node`; remove redundant per-call kind assignments after verifying every generated type.
	- [ ] Evaluate using the snapshot's node pool as the allocator during parsing, while allocating persistent `Parsed_Source` arrays through their correct owner.
	Preserve caller context restoration, nested parsing, error paths, and independent snapshot release.
	- [ ] Introduce a shared required-expression helper where the parse call and missing-expression diagnostic are genuinely identical; preserve context-specific diagnostics and recovery progress.
	- [ ] Consume the directive prefix once before constant-name dispatch, preserving unknown directives, malformed arguments, and token spans.
	- [ ] Share identical parse-entry trailers without changing source ownership, result status, diagnostics, or recovery/restart records.
	- [ ] Consolidate aggregate/declaration block parsing through a mode only where it removes duplicated scope, recovery, enum-member, and static-branch handling.
	Preserve aggregate field-default assignment syntax and block-specific behaviour.
- [ ] Simplify parser tests while keeping their behavioural coverage explicit.
	- [ ] Build one deep edited-versus-fresh comparison oracle with snapshot-independent binding identities.
	If AST reuse is retained, add a test/debug reuse count and turn repeated manual copy probes into table rows containing old source, edit range, replacement, and expected reuse/fallback.
	- [ ] Preserve the section 16 shape, invalidation, recovery, and release-order matrix.
	If AST reuse is removed, retire copier-only probes but retain public edit, token-reuse, fallback, and snapshot-lifetime regressions; do not delete tests solely to meet a line-count target.
	- [ ] Reuse or introduce one complete parsed-snapshot release helper with the established tree/name/source release order.
	Keep borrowed versus owned source explicit and replace repeated cleanup only where ownership matches.
	- [ ] Add small assertion/navigation helpers for repeated statement and declaration-value casts, preserving type checks and useful failure locations.
	- [ ] Split the large file-import resolution test into per-feature procedures and table-driven mapped-field/overload cases.
	Preserve shared setup lifetimes, rejection cases, and coverage across supported import configurations.
- [ ] Review optional module parameters before reducing configurations or public contracts.
	- [ ] Audit consumers of opt-in identifier interning and its ownership API.
	Use the recorded copying/interner trade-off and representative workloads to decide whether to retain or retire it; copying remains the default unless measurements justify a change.
	- [ ] Evaluate making trivia unconditional against token layout, standalone lexer users, memory cost, and the documented non-trivia fallback.
	Record the compatibility decision before removing `ENABLE_TRIVIA` branches or configuration-specific tests.
- [ ] Evaluate direct token materialisation instead of the lexer ring buffer.
	- [ ] Audit standalone lookahead/consume users and the upstream Jai_Lexer relationship.
	Prototype direct append only if it can preserve token stability, byte/trivia spans, EOF behaviour, and incremental convergence.
	- [ ] Compare lex/materialisation time and allocation cost against the current ring-buffer path on the same substantial-code corpus.
	Adopt it only if the measured benefit and simpler ownership justify the compatibility cost.
- [ ] Simplify the existing semantic helpers without expanding their supported language subset.
	- [ ] Decide whether semantic resolution remains here, moves to a separate module, or has its scope frozen.
	Record the API, ownership, and test consequences before changing the semantic roadmap in section 18.
	- [ ] Replace the repeated primitive integer-range ladder with a checked table while preserving signedness, width boundaries, alias handling, and conservative unknown results.
	- [ ] Share repeated visited-path cycle guards only where their entry/exit and ownership rules agree.
	Keep distinct recursion contexts separate and retain the current conversion-rank encoding.
- [ ] Review the detailed assembly operand model before deciding whether to reduce it.
	- [ ] Reconcile the README's opaque compiler payload description with the parser-owned operand records and audit their consumers.
	Compiler opacity alone does not prove that the parser's model is unnecessary.
	- [ ] Decide whether to retain the detailed model or expose only lossless body/instruction/statement spans.
	For any agreed reduction, preserve source reconstruction, locations, recovery, and tutorial coverage, and document the public AST compatibility change before removing operand-specific tests.
- [ ] Remove remaining harness duplication only where responsibilities genuinely overlap.
	- [ ] Share workspace fixture setup, completion handling, and teardown while preserving each variant's assertions, borrowed compiler views, end-of-interception ordering, and workspace destruction.
	- [ ] Audit harness versus native-runner section/range validation; share inventory and rules where practical without removing direct harness validation, exact coverage checks, runtime retention checks, or native safety limits.
- [ ] Validate and document each accepted simplification before proceeding to the next slice.
	- [ ] Run the touched behaviour's focused checks first, then the parser suite, bounded compiler-differential suite, and full `how_to` corpus for shared parsing changes.
	Preserve complete-file status, diagnostics, exact trivia round-trips, and failure retention.
	- [ ] Repeat the relevant SIMD, full-parse, and edited-parse benchmarks after performance-sensitive changes and investigate regressions against the recorded baseline.
	- [ ] Update public contracts, README descriptions, this checklist, and the complexity analysis with actual outcomes and measured counts.
	Check staged and unstaged patches; do not count mutually exclusive options or completed cleanup as future savings.

### 18. Complete Semantic Analysis

- [ ] Resolve identifiers and imports.
	- [x] Bind lexical declarations and references in parser-owned scopes.
	- [x] Allow syntax-only parsing without identifier binding; provide independent follow flags for entrypoint `#load`, bare imports, `#import,file`, and `#import,dir` (plus composites for all imports and all dependencies).
	- [x] Add explicit-search-path file/directory imports, entrypoint and directory `#load` files, bare names, qualified module accesses in expressions, and top-level named/`using` accesses.
	Keep imported snapshots alive through `release_file_imports`; expose missing import/load directives in the result and clear import-owned bindings on release.
	- [ ] Support `using` in nested scopes, multiple exposures, and map filters.
		- [x] Expose names from a top-level imported module only within the lexical scope of a nested `using` and its descendants, while preserving sibling isolation and local shadowing.
		- [x] Combine multiple `using,only`/`using,except` exposures of the same module without overwriting an earlier filter; clear import-owned references when the result is released.
		- [ ] Evaluate `using,map` procedures at compile time to rename or omit names (including aggregate fields), with collision diagnostics and source-name to exported-name mappings.
			- [x] Accept an optional name-map evaluator callback for imported declarations and fields of directly named parsed structs.
			Preserve source-to-exported mappings, omit empty names, report duplicate exports in `map_collisions`, and leave ambiguous names unbound.
			Without successful evaluation, report the exposure in `unsupported_using_filters`.
			- [ ] Execute arbitrary Jai map procedures (including those with compile-time imports and mutable `[] string` effects) instead of requiring the caller to provide evaluation; retain source locations for evaluation failures.
			Maybe we can write out a templated test program that includes the mapping code and provides the result back to the parser, and we shell out to it?
			- [ ] Resolve nontrivial aggregate types and generated fields, and diagnose conflicts across separate `using` exposures or existing lexical names before binding mapped exports.
				- [x] Follow resolved identifier aliases to parsed struct fields; report same-scope mapped-export conflicts across distinct `using` exposures and lexical declarations, leaving conflicting mapped names unbound.
				- [x] Map fields of explicitly typed struct-literal initialisers (`T.{...}`) through their parsed type expressions and resolved type aliases.
				- [x] Map fields of a direct call to a resolved procedure with one explicitly named struct return type; leave unresolved callees unsupported.
				- [x] Accept caller-supplied complete aggregate field lists for values requiring semantic type information, including externally generated declarations; preserve mapped-name ownership and release bindings.
				- [x] Infer aggregate types through local value aliases and explicit cast targets, rejecting cyclic aliases and retaining unsupported status for expressions without a known type.
				- [x] Select parsed struct fields from literal-boolean `#if` branches, including nested branches; leave unevaluated conditions and field-generating directives unsupported rather than exposing partial fields.
				- [x] Evaluate unary negation of literal booleans when selecting parsed struct `#if` fields; keep unresolved operands unsupported.
				- [x] Select static struct fields using resolved boolean `::` constants and `!`, `&&`, and `||` over known operands; reject mutable, cyclic, or unresolved inputs without returning partial fields.
				- [ ] Infer complex expression types and generate aggregate fields internally when semantic type and compile-time evaluation phases exist.
					- [x] Infer a runtime `ifx` aggregate value when both present branches resolve to the same parsed struct, including through value and type aliases; reject different or unknown branch types.
					- [x] Infer a static `#ifx` aggregate value from its selected branch when the condition is known, even if the other branch has a different struct type; leave unresolved conditions unsupported.
					- [x] Decline direct-call aggregate inference when the callee's lexical binding scope contains another declaration of the same name; syntax-only first-match binding cannot select an overload.
					- [x] Decline direct-call aggregate inference for polymorphic procedure headers until call-site instantiation determines the return type, even when the source header names a parsed struct.
					- [x] Infer parsed aggregate types from a block `#run` with one explicit, nonpolymorphic return annotation; keep untyped runs unsupported without evaluating their bodies.
					A typechecked compiler fixture accepts field access through the typed result.
					- [x] Propagate a known aggregate type through expression-form `#run` without executing it; leave block runs and operands needing overload selection unsupported.
					A typechecked compiler fixture accepts field access through the expression result.
					- [x] Decline parsed struct type resolution when any chosen type alias or struct declaration shares its name with another declaration in its lexical binding scope; preserve unambiguous inner-scope shadowing.
					Focused mapping and binding fixtures pass.
					- [x] Decline aggregate inference through a value alias when its selected lexical binding shares a name with another declaration in that scope; preserve unambiguous inner-scope shadowing.
					Focused mapping and binding fixtures pass.
					- [x] Decline static aggregate-field and `#ifx` selection when a named boolean constant or any constant it references has an ambiguous same-scope binding.
					Focused direct, aliased, and conditional fixtures pass.
					- [x] Infer an aggregate return from a call through unique constant procedure aliases with an explicit nonpolymorphic return; decline mutable aliases, overloaded names, and polymorphic targets.
					A typechecked compiler fixture accepts a call and field access through the constant alias.
					- [x] Resolve a parsed aggregate type through `type_of` when its operand has a conservatively known aggregate type; leave unknown, cyclic, and overloaded operands unsupported.
					A typechecked compiler fixture accepts field access through a `type_of` annotation.
					- [x] Infer a direct typed struct literal's explicitly named aggregate field type through member access; reject missing members, ambiguous field types, and unevaluated generated fields.
					A typechecked compiler fixture accepts chained field access.
					- [x] Infer a named aggregate field through an identifier with a unique binding and direct named type annotation; leave ambiguous receiver bindings unsupported.
					A typechecked compiler fixture accepts field access through the annotated value.
					- [x] Infer a named aggregate field through a uniquely bound value initialised by a directly typed struct literal.
					A typechecked compiler fixture accepts field access through the inferred value.
					- [x] Follow finite, uniquely bound value aliases to a direct named annotation or typed struct literal when inferring an aggregate member; decline cycles, ambiguous bindings, and unsupported terminals.
					A typechecked compiler fixture accepts field access through the alias.
					- [x] Infer a named aggregate field through a direct call with a unique, explicitly nonpolymorphic aggregate return; decline overloaded and polymorphic callees until call-site selection exists.
					A typechecked compiler fixture accepts field access through the result.
					- [x] Infer a named aggregate field through a direct cast to a uniquely resolved parsed struct; decline ambiguous targets.
					A typechecked compiler fixture accepts field access through the cast result.
					- [x] Infer a named aggregate field through a direct expression-form `#run` with a conservatively known aggregate operand; decline operands needing overload selection.
					A typechecked compiler fixture accepts field access through the run result.
					- [x] Infer a named aggregate field through direct runtime `ifx` only when both branches resolve to the same parsed struct, or through static `#ifx` when its branch is known; reject mismatched runtime branches.
					A typechecked compiler fixture accepts direct runtime-`ifx` field access.
					- [ ] Establish semantic types for aggregate-valued expressions beyond syntactically named literals, casts, calls with explicit returns, aliases, and matching `ifx` branches.
					Account for overload selection and polymorphic instantiation before treating an inferred type as complete.
						- [x] Track whether an aggregate expression has a complete, uniquely resolved parsed type; propagate it only through supported receivers and reject unknown, ambiguous, cyclic, or generated types.
						- [x] Select overloaded calls using argument types and lexical visibility before using a selected return type; keep unresolved or tied candidates unsupported.
						- [x] Instantiate polymorphic calls and aggregate types at their use site before exposing fields; reject missing substitutions or unresolved restrictions.
						- [x] Compare newly inferred receiver types and unsupported cases with typechecked compiler fixtures before closing the semantic-types item.
						- [x] Complete aggregate instance identity across positional/named, reordered, nested, and aliased type arguments, including named type arguments in polymorphic return annotations; reject duplicate, unknown, or missing arguments.
						- [x] Infer complete aggregate types through the listed compiler-accepted value receivers: typed and inferred declarations, nested fields, calls and procedure aliases, casts, `type_of`, `#run`, and runtime/static conditional values; record other unsupported expression kinds explicitly.
							- [x] Follow a directly instantiated field annotation through nested member access, retaining its complete type arguments.
							Focused mapping and typechecked compiler fixtures cover `Container.Item.Nested` where `Item: Box(Child)`.
							- [x] Check typed and inferred declarations and finite value/type aliases carrying complete aggregate instances; reject ambiguous, cyclic, or incomplete aliases.
							Focused fixtures cover both value and type alias chains and all rejection boundaries; typechecked compiler fixtures accept the finite chains and reject ambiguous and incomplete annotations.
							- [x] Infer nested field annotations that depend on enclosing aggregate type parameters, substituting arguments recursively before exposing fields; keep unresolved or generated members opaque.
							Resolution-scoped type instances preserve positional and named arguments through nested fields; focused fixtures reject incomplete, ambiguous, cyclic, and generated types, and compiler workspaces accept the complete cases.
							- [x] Check complete receiver types through selected calls and procedure aliases, casts, and `type_of`; reject candidates needing unsupported overload selection or type evaluation.
							Focused fixtures accept complete instances from unique aliases, selected overloads, casts, and type queries; unresolved or ambiguous receivers remain unsupported.
							Compiler workspaces typecheck the accepted cases and reject unresolved queries and cast targets.
							- [x] Check complete receiver types through expression/block `#run`, runtime `ifx`, and selected static `#ifx`; require matching runtime instance identities and known static conditions.
							Focused fixtures accept complete instances from expression/typed block runs, matching runtime branches, and a known static branch; untyped block runs, mismatched runtime instances, and unknown static conditions remain unsupported.
							Compiler workspaces typecheck the accepted cases and reject mismatched or unknown branches.
							- [x] Inventory unsupported expression kinds and add parser and compiler-backed positive/negative fixtures for the receiver matrix; run parser, differential, corpus, and patch gates before closing this item.
								- Receiver inventory: typed struct literals, named fields, selected identifier calls, typed/expression `#run`, unique identifiers, casts, and provable `ifx` branches can yield a complete parsed aggregate.
								Pointer dereference (`UNARY_OPERATOR`) and array subscript (non-member `BINARY_OPERATOR`) are compiler-accepted but remain unknown here; other unary/binary operations, non-identifier calls, untyped block runs, non-struct literals, expression/type queries as values, and unknown conditional branches also do not yield a receiver type.
								Parser fixtures distinguish those conservative boundaries from a scalar member access, which the compiler rejects; typechecked workspaces accept direct, dereferenced, and subscripted aggregate fields.
								Parser, differential, and corpus gates pass (84/84 complete with zero diagnostics); staged and unstaged patch checks are clean.
						- [ ] Match overloaded calls with compiler-compatible arity, named/default parameters, argument conversions and ranking, lexical shadowing, and ambiguity handling; never infer a return from a tied or unknown candidate.
							- [x] Match positional and named calls with omitted defaults and required parameters; keep varargs and unresolved defaults conservative.
							A missing parameter is accepted only with a primitive default whose type is provable from parsed source.
							Parser fixtures select the defaulted overload and reject missing or unresolved arguments; compiler workspaces accept both call forms and reject missing or unresolved defaults.
							- [ ] Model argument conversions and overload ranking, including integer/float literals and concrete aggregate conversions; reject uncertain rankings.
								- [x] Rank exact matches above an integer-literal-to-`float64` conversion and accept raw floating arguments for `float64`; rank a complete struct's direct `#as using` field as a concrete conversion.
								Reject equally ranked converted candidates.
								Parser and compiler fixtures cover exact/converted numeric and aggregate calls plus ambiguous aggregate conversions.
								- [x] Respect raw floating literals' `float32`/`float64` defaults and required width, ranking compatible width conversions below exact matches and rejecting `float32` candidates for required-wide literals.
								Shared parser and compiler fixtures cover zero, signed fractions, eight-digit wide defaults, nine-digit required precision, exponent range, and either overload declaration order.
								Typed numeric conversions remain unknown pending broader boundary checks.
								- [x] Accept raw integer literals as lower-ranked `float32` conversions, preserving exact `s64` overload preference.
								Shared parser and compiler fixtures cover both signs around the exact-integer precision boundary, signed 64-bit limits, the unsigned 64-bit maximum, and either declaration order.
								The compiler accepts inexact integer conversions; an executed stored-value witness confirms rounding `16777217` to `16777216`.
								Broader mixed-conversion ranking and typed numeric conversions remain open.
								- [x] Rank multiple known arguments by per-argument exact/conversion dominance; keep crossed and tied ranks unresolved.
								Parser and typechecked compiler fixtures cover strict dominance, exact-first candidate order, and crossed conversions.
								- [x] Prefer raw integer-to-`float32` over integer-to-`float64` conversions without overriding exact matches.
								Shared boundary fixtures compare either overload order through signed and unsigned 64-bit limits; a shared numeric rank table verifies mixed integer/floating arguments, exact secondary arguments, crossed floating-conversion preferences, and named calls with omitted boolean defaults.
								Other conversion-class preferences remain unproven.
								- [x] Accept non-floating integer literals from 0 through 255 for `u8` parameters as lower-ranked compatible matches; preserve default `s64` precedence and leave out-of-range values unresolved.
								Parser and compiler fixtures cover the upper boundary, overflow, and ranking.
								- [x] Accept raw integer literals from -128 through 127 for `s8` parameters as lower-ranked compatible matches; preserve default `s64` precedence and leave out-of-range values unresolved.
								Parser and compiler fixtures cover both signed bounds, overflow, and ranking.
								- [x] Accept raw integer literals for `u64` parameters as lower-ranked compatible matches, preserving default `s64` overload preference regardless of declaration order.
								Parser and compiler fixtures cover both low and high-bit literals; do not infer other width rankings from representability alone.
								- [x] Reject negative non-zero raw integer literals for `u64` as known mismatches, preserving valid signed overloads.
								Shared parser and compiler fixtures cover `-1`, the signed 64-bit minimum, negative zero, the full unsigned maximum, and declaration-order independence.
								One-past-`u64` overflow is compiler-only because it cannot be represented by the parser's numeric literal payload.
								- [x] Accept non-floating integer literals through 65535 for `u16` as lower-ranked compatible matches; leave 65536 unresolved and preserve default `s64` precedence.
								Parser and compiler fixtures cover the upper boundary, overflow, and ranking.
								- [x] Accept raw integer literals from -32768 through 32767 for `s16` as lower-ranked compatible matches; preserve default `s64` precedence and leave out-of-range values unresolved.
								Minimal parser and compiler fixtures cover both bounds, overflow, and ranking for positive and negative literals.
								- [x] Accept raw integer literals from -2147483648 through 2147483647 for `s32` as lower-ranked compatible matches; preserve default `s64` precedence and leave out-of-range values unresolved.
								Minimal parser and compiler fixtures cover both bounds, overflow, and ranking for positive and negative literals.
								- [x] Accept raw integer literals from 0 through 4294967295 for `u32` as lower-ranked compatible matches; preserve default `s64` precedence and leave negative or out-of-range values unresolved.
								Shared unsigned boundary fixtures cover `u8`, `u16`, and `u32` bounds, negative inputs, overflow, and exact `s64` preference in either declaration order in parser and compiler tests.
								- [ ] Compare further numeric literal widths, signedness, range limits, float conversions, aggregate conversion chains, and mixed-class or defaulted multi-argument ranking against compiler decisions before expanding supported conversions; leave unproven candidates unknown.
									- [x] Compare competing non-default integer widths and signedness, including overlapping ranges, out-of-range candidates, and both declaration orders; implement only compiler-proven preferences.
										- [x] Compare raw integer calls to `u8` versus `u16`: prefer `u8` where both fit, reject incompatible candidates as known mismatches, and select `u16` when only it fits.
										Shared parser/compiler fixtures cover zero, negative zero, overlapping bounds, larger-only values, negative inputs, overflow, and both declaration orders.
										- [x] Compare the remaining unsigned-width pairs involving `u32` and `u64`, including overlapping and larger-only ranges.
										Generated parser/compiler fixtures cover all six unsigned pairs in both declaration orders: prefer the narrower compatible type, exclude known range failures, and retain exact-match priority.
										Negative inputs and representable overflow are rejected; one-past-`u64` remains compiler-only.
										Signed and mixed-signedness preferences are not inferred from these results.
										- [x] Compare competing non-default signed widths at positive and negative boundaries, including exclusion of out-of-range candidates and declaration-order independence.
											- [x] Prove narrower-compatible selection for `s8`/`s16`, `s8`/`s32`, and `s16`/`s32` with compiler return-type witnesses in both declaration orders.
											- [x] Add signed conversion ranks and exclude known raw-literal range failures, without ordering signed conversions against unsigned or floating conversions.
											Preserve exact `s64` priority.
											- [x] Share generated positive/negative boundary, larger-only, and overflow fixtures between parser and compiler suites; both pass.
										- [x] Compare mixed signed/unsigned pairs for shared positive ranges, negative values, and high-bit literals; distinguish range compatibility from compiler ranking preference.
											- [x] Compare equal-width `s8`/`u8`, `s16`/`u16`, and `s32`/`u32` pairs in both declaration orders.
											Shared parser/compiler fixtures prove overlap ambiguity, signed-only negative selection, unsigned-only upper-half selection, and rejection beyond both ranges; existing resolver behaviour needs no change.
											- [x] Compare unequal-width signed/unsigned conversion pairs where both candidates fit.
											All nine pairs of `s8`/`s16`/`s32` against unequal unsigned widths through `u64` prefer the narrower compatible type across signedness tags; equal-width ambiguity and exact-match priority remain unchanged.
												- [x] Generate shared overlap, signed-only, wider-only, and representable rejection fixtures in both declaration orders, including `u64` maximum-positive selection.
												Keep one-past-`u64` compiler-only.
												- [x] Verify dominating and crossed mixed-width multi-argument calls and named calls with omitted defaults against compiler witnesses; parser and compiler suites pass.
											- [x] Complete mixed `s64` boundary witnesses against unsigned widths, including positive high-bit values and minimum negative literals; preserve exact-match priority and keep invalid negation or unrepresentable values compiler-only.
											`u64` versus smaller signed widths is already verified above.
												- [x] Generate shared `s64`/unsigned fixtures in both declaration orders for zero, negative zero, signed extrema, each unsigned upper bound, representable one-past bounds, `9223372036854775808`, and `18446744073709551615`.
												Compiler and parser preserve exact `s64` selection without resolver changes.
												- [x] Verify compiler-only rejection of `-9223372036854775809` and `18446744073709551616` against every mixed `s64`/unsigned pair in both declaration orders.
										- [x] Check three-or-more integer-width overloads and candidate permutations, including whether a later candidate dominates earlier tied or crossed candidates; preserve conservative selection until compiler parity is established.
											- [x] Share three-candidate width, range-exclusion, exact-match, later-winner, tied, and crossed-rival fixtures across compiler and parser suites.
											Generate all six declaration permutations by cycling candidates and reversing the first two.
											- [x] Replace premature crossed-pair rejection with provisional selection followed by a strict all-candidate dominance check.
											A later candidate can win only if it beats every viable rival; ties, crossed rivals, and unknown candidates stay unresolved.
											- [x] Extend the permutation fixtures to four-or-more candidates, including several tied or crossed contenders before a later winner and complete range rejection; verify parser/compiler parity before closing this parent.
												- [x] Share variable-length candidate fixtures and an exhaustive permutation visitor with selected-index tracking.
												Eight four-candidate cases cover all 24 orders each; two five-candidate cases cover all 120 orders each, for 432 parser/compiler comparisons.
												- [x] Verify narrower-width selection, known range exclusion, complete negative rejection, later exact/converted winners, tied or crossed ambiguity, and retention of crossed rivals.
												The existing two-pass resolver passes without further changes; keep broader unsupported conversions conservative.
									- [x] Extend floating-literal boundary fixtures with leading/trailing zeros, separators, exponent spellings, and values near `float32` range limits; verify lexer width flags against compiler acceptance and overload selection.
										- [x] Share leading/trailing zero, digit separator, exponent case/sign, and pre-decimal significant-digit fixtures.
										Compiler witnesses and parser selection agree in both overload declaration orders.
										- [x] Verify upper magnitude and minimum-normal boundaries, negative counterparts, and subnormal/underflow magnitudes.
										The compiler accepts `3.4028236e38` for `float32` but rejects `3.4028237e38`; below-normal magnitudes require `float64` even when representable as a `float32` subnormal.
										- [x] Assert lexer `REQUIRES_FLOAT64` and `DEFAULTS_TO_FLOAT64` flags against every shared floating fixture's compiler acceptance and overload preference.
										Existing lexer and resolver behaviour passes without production changes.
									- [x] Compare typed integer widening, narrowing, and signedness conversions; distinguish raw literals, literal-ended constant aliases, and typed mutable values before supporting additional matches.
									Computed constant expressions remain unsupported until constant evaluation is available.
										- [x] Share an initial 8/16-bit compiler/parser matrix covering typed mutable bounds, widening, narrowing, same-width signedness changes, raw literals, raw constant aliases, typed constants, and exact-match precedence.
										Fifteen cases run in both overload declaration orders; compatibility expectations remain explicit and named fixtures inherit source/rival defaults.
										- [x] Establish compiler-proven `u8` to `u16`, `s8` to `s16`, and `u8` to `s16` widening below exact matches.
										Typed constants use their declared type rather than their initialiser's range; full-width support and ranking are verified below.
										- [x] Extend compiler comparisons across all integer widths, including wider unsigned-to-signed conversions, signed-to-unsigned changes, narrowing, explicit casts, and competing converted candidates; support only proven matches and preferences.
											- [x] Generate all 64 source/destination pairs for typed mutable values and typed constants at signed lower or unsigned upper bounds.
											Implicit conversion requires full source-range containment: same-signedness widening and wider unsigned-to-signed conversion are accepted; narrowing and signed-to-unsigned conversion are known mismatches.
											- [x] Verify explicit integer casts for all 64 source/destination pairs and infer their target primitive type.
											Casts allow the tested narrowing and signedness changes without applying raw-literal range rules to the typed result.
											- [x] Generate all 28 destination-overload pairs for each of eight typed sources (224 ranking cases), checking both declaration orders.
											Preserve exact-match priority, prefer narrower compatible conversions, reject equal-width converted ties, and exclude incompatible rivals; width-encoded ranks include signed 64-bit conversion.
											- [x] Assert the generated inventory size to prevent duplicated nesting: the original all-width matrix had 19 handwritten cases plus 192 conversion/cast cases and 224 ranking cases, for 435 cases and 870 comparisons per suite.
											Raw-alias fixtures extend this inventory below.
											Parser, compiler-differential, and corpus gates pass; the corpus remains 84/84 complete with zero diagnostics.
										- [x] Model raw constant-alias adaptation separately from typed values.
										Uniquely bound, acyclic, untyped `::` chains ending in integer literals reuse the literal's range and ranking; typed constants and mutable declarations retain their declared or inferred type.
											- [x] Verify direct and chained constants at signed/unsigned boundaries, range failures, the full `u64` payload, exact `s64` priority, narrower-width preference, and equal-width signedness ambiguity in both overload orders.
											- [x] Keep cycles, missing and duplicate bindings, and imperative use-before-declaration aliases unresolved.
											Compiler fixtures reject those invalid sources; data-scope forward references are not prohibited by the imperative source-order guard.
											- [x] Keep inferred mutable aliases typed instead of adapting their initialisers.
											A mutable `s64` exact match beats an incompatible `u8` rival, while a typed `u16` constant cannot narrow merely because its value is 1.
											The shared matrix has 40 handwritten cases plus 416 generated cases, for 456 cases and 912 comparisons per suite.
									- [x] Compare typed floating-width and integer/floating conversions, including precision loss and required explicit casts; retain unknown results for unsupported source types.
										- [x] Share an initial typed `float32`/`float64` matrix for annotated mutable values, typed constants, constant and mutable aliases, inferred local widths, explicit casts, and exact-match precedence in both overload orders.
										Its original twenty cases produced 40 parser/compiler comparisons in a dedicated selectable `Typed floating conversions` section; the integer/float matrix below extends that inventory.
										- [x] Support typed `float32` widening to `float64` below exact matches.
										Reject implicit typed `float64` narrowing even for 1.5; infer explicit floating cast targets, including a precision-losing `cast(float32)` of 1.23456789.
										Cast fixtures establish type acceptance and overload selection, not stored-value rounding.
										- [x] Compare typed integer/floating conversions across explicit widths, signedness, precision loss, range limits, and required explicit casts before supporting them.
										Typed integer/float crossings require explicit casts in either direction; do not reuse raw-literal conversion rules for typed values.
											- [x] Generate both directions for all eight integer types and both floating widths, checking mutable and typed-constant implicit rejection, explicit cast acceptance, and exact matches beside incompatible rivals.
											Integer sources use signed lower or unsigned upper bounds; representable 1.0 and typed alias controls also require explicit casts.
											- [x] Classify proven typed integer/float crossings as `MISMATCH`, allowing exact or compatible integer/float-width overloads to win when an incompatible cross-kind rival previously remained unknown.
											Do not introduce a new conversion-class preference.
											- [x] Execute explicit-cast witnesses for 16777217 rounding to 16777216 in `float32`, 9007199254740993 rounding to 9007199254740992 in `float64`, and signed/unsigned fractional truncation toward zero.
											Out-of-range float-to-integer cast results remain unmodelled.
											- [x] Share an initial 35 handwritten plus 128 generated cases, for 163 cases and 326 comparisons per suite.
											Assert the inventory formula; native alias comparisons below extend this inventory and resolve the previously unsupported `int`-source exact match.
										- [x] Compare native keyword aliases such as `int`/`float` and user-defined numeric type aliases before canonicalising their widths or excluding conversion rivals; leave unsupported source types unknown.
											- [x] Confirm with compiler type assertions that `float` is accepted and equals `float32`, and that `int` equals `s64`.
											Canonicalise only unshadowed native names, including procedure parameters, annotations, and cast targets.
											- [x] Compare nine integer spellings and three floating spellings for typed implicit rejection, explicit casts, and exact-match rival exclusion; check `float` against `float64` across all 29 floating-literal preference cases.
											Equivalent `float`/`float32` and `int`/`s64` overloads remain ambiguous.
											- [x] Share 57 handwritten numeric cases, six parameter-alias cases, 216 generated conversion cases, and 29 literal-ranking cases: 308 cases and 616 comparisons per suite.
											Native `int` overloads now resolve direct, `#run`, aliased-member, and `type_of` mapped-field fixtures; unknown and cyclic queries remain unresolved.
											- [x] Resolve unique constant numeric type-alias chains in annotations, casts, and procedure parameters, including explicit `Type` constants and data-scope forward references.
											Compare cycles, missing types, duplicate bindings, mutable type values, imperative forward uses, local shadowing, widening/narrowing, and equivalent-signature ambiguity in both overload orders.
											Computed, variant, and nonnumeric alias endpoints remain unknown.
										- [x] Extend floating-literal adaptation through unique, literal-ending untyped constant chains separately from typed floating values.
										Preserve raw literal width flags for direct constants, multi-hop aliases, and data-scope forward references; retain typed/mutable width restrictions and guards for cycles, missing/duplicate bindings, imperative forward uses, and shadowing.
										Computed constants and omitted floating defaults remain conservatively unresolved.
											- [x] Compare width acceptance and overload preference for all 29 floating-literal cases through three constant forms, in both declaration orders.
											Add 261 generated cases and 12 handwritten controls: the shared numeric matrix now has 581 cases and 1162 comparisons per suite.
									- [x] Compare explicit multi-hop `#as using` aggregate conversion chains, ambiguous paths, and recursive or incomplete targets; require complete types and unique compiler-proven paths before selecting a return type.
										- [x] Follow two- and three-hop chains, aliases, and instantiated polymorphic members with an active declaration-path cycle guard.
										Preserve exact-match priority, reject tied distinct-target conversions, and keep unknown branches, missing/duplicate types, recursive types, and unsupported paths unresolved.
										- [x] Share 17 chain cases in both declaration orders, extending the aggregate compiler section from 53 to 87 checks.
										Require the recursive fixture's circular-dependency message even though the compiler emits no ordinary `Error` diagnostic.
									- [x] Extend aggregate conversion discovery through unfiltered plain `using` members that promote nested `#as using` conversions, without making the plain member itself directly convertible.
									Preserve exact-match priority, active-path cycle guards, and unknown or tied path handling.
										- [x] Compare deeper promotion, aliases, polymorphic members, direct-member and missing-`#as` rejection, exact matches, tied targets, missing types, filters, and recursive plain members in both overload orders.
										Add 12 cases to the shared chain matrix: 29 cases and 111 aggregate-section compiler checks.
										Filtered plain paths remain unknown even where compiler rejection is proven.
									- [x] Compare populated same-target multi-route behaviour and support multiple uniquely bound direct `#as using` routes when every route explicitly excludes all members of a complete, non-instantiated target with declaration-only contents.
									Confirm conversion availability without choosing a value-producing route; preserve exact-match priority and tied-candidate rejection.
										- [x] Add 11 shared cases covering populated targets, reordered routes and exclusions, aliases, three routes, exact matches, equivalent and distinct-target ties, promoted-member collisions, partial filters, unknown branches, and duplicate fields.
										The chain matrix now has 40 cases in both overload orders and 133 aggregate-section compiler checks.
									- [x] Extend same-target multi-route discovery to indirect paths and targets with promoted members when recursive exclusion checks prove every imported member hidden at each level.
									Require complete non-instantiated types, unique bindings, literal exclusion filters, and active-path cycle guards; retain unknown branches and exact-match priority.
										- [x] Add 11 cases for reordered routes, shared intermediate aliases, deeper and mixed direct/indirect paths, exact matches, partial-filter collisions, duplicate intermediate fields, promoted targets, and conservative conditional/instantiated controls.
										The chain matrix now has 51 cases in both overload orders and 155 aggregate-section compiler checks.
									- [x] Extend same-target multi-route discovery to conditional target members when the existing constant boolean evaluator proves the selected static branch.
									Recurse through nested selected branches, skip inactive members, and retain unique-binding, exclusion-filter, promoted-member, and cycle guards.
										- [x] Activate the existing literal-true control and add 12 shared cases for selected else branches, nested branches, boolean aliases, typed booleans, inactive invalid members, conditional promoted fields, incomplete exclusions, and unknown-condition controls.
										The chain matrix now has 63 cases in both overload orders and 179 aggregate-section compiler checks.
									- [x] Extend same-target multi-route discovery to validated Type-parameter instantiations when literal exclusion filters hide every unique parameter and member name.
									Substitute promoted member types through the existing helper, retain active-path cycle guards, and support proven static branches without evaluating type-dependent conditions.
										- [x] Activate the existing Base(s64) control and add 16 shared cases for named arguments, aliases, substituted promoted fields and nested calls, indirect paths, exact priority, incomplete exclusions, invalid parameters, proven branches, and conservative uncertainty.
										The chain matrix now has 79 cases in both overload orders and 211 aggregate-section compiler checks.
										- [x] Give direct overload resolution scoped substitution storage when the caller has no inference pool.
										Verify repeated resolution preserves the caller's pool and returns the same existing header; reuse import-resolution storage when supplied.
									- [ ] Extend multi-route visibility beyond this bounded subset.
									Unproved or type-dependent conditions, promoted or constant parameter/member shadows, uncertain differing instantiations, unsupported parameters, unfiltered multi-routes, and empty-target routes without exclusions remain conservatively unknown.
										- [x] Allow uniquely bound ordinary fields to shadow Type-parameter names when every parameter and member name is excluded and all selected ordinary field annotations resolve to known primitive or complete parsed aggregate types.
										Preserve selected-branch handling and reject a shadowed value used as a type, duplicate fields, incomplete filters, and unsupported promoted or constant shadows.
											- [x] Activate the existing T: s64 shadow control and add 14 shared cases covering renamed and reordered parameters, known field types, selected and inactive branches, aliases and three routes, exact priority, indirect conversion paths, and conservative shadowing controls.
											The chain matrix now has 93 cases in both overload orders and 239 aggregate-section compiler checks.
										- [ ] Prove target-member selection for static conditions beyond the existing boolean evaluator, including numeric comparisons and type-dependent conditions after substitution.
										Compare selected and inactive branches with the compiler; retain unknown visibility when evaluation cannot be proven.
											- [x] Evaluate `==`, `!=`, `<`, `>`, `<=`, and `>=` between raw signed-range integer literals and unique, acyclic, untyped literal-ended constants.
											Preserve existing boolean composition and selected-branch handling; reject mutable, typed, computed, floating, ambiguous, cyclic, and out-of-signed-range operands rather than guessing their values.
												- [x] Activate the existing `Enabled :: 1 == 1` control and add 14 shared cases for all comparison outcomes, signed extrema, negative zero, forward constant aliases, nested branches, excluded ordinary shadows, promoted members, incomplete filters, and conservative operand controls.
												The chain matrix now has 107 cases in both overload orders and 267 aggregate-section compiler checks.
											- [ ] Compare typed numeric constants, floating values, unsigned-range integers, and computed numeric expressions before extending static comparison evaluation.
											Reuse proven constant evaluation and retain unknown results for unsupported operands or invalid conversions.
											- [ ] Substitute complete aggregate arguments into type-dependent conditions such as `T == s64` before selecting members.
											Resolve parameter/member shadowing and aliases, and apply the same proven condition to aggregate completeness, binding collection, and visibility without introducing recursive instance-resolution dependencies.
										- [ ] Compare promoted members that shadow Type-parameter names, including nested promotions and exclusion filters.
										Resolve the effective binding before proving all imported names hidden; preserve collisions and unknown member types as unresolved.
										- [ ] Compare constant members that shadow Type-parameter names, including type aliases used by sibling fields.
										Distinguish constant type bindings from value bindings and reject duplicate, cyclic, or unresolved shadows before accepting multi-route conversions.
										- [ ] Compare routes through differing aggregate instantiations, including aliased, reordered, and nested arguments.
										Prove final target identity and visibility independently along each route; do not merge uncertain instances.
										- [ ] Compare aggregate parameters outside the validated Type-parameter subset, including value parameters and unresolved restrictions.
										Require proven argument bindings, selected members, and exclusions before supporting their multi-route conversions.
										- [ ] Compare unfiltered multi-routes to populated targets against compiler conversion and promoted-name collision diagnostics.
										Support only compiler-proven visibility rules rather than assuming that multiple conversion paths are ambiguous.
										- [ ] Compare empty-target multi-routes without exclusions, including direct, indirect, aliased, and instantiated targets.
										Prove that no parameter or promoted name remains exposed before relaxing the explicit-filter requirement.
										- [ ] Run shared parser/compiler fixtures in both overload orders, repeated-resolution ownership checks, the full differential suite, corpus, and patch gates after the remaining visibility cases are resolved; reconcile conservative boundaries before closing this parent.
									- [ ] Compare preferences across integer-width, floating, and aggregate conversion classes; preserve exact-match priority without imposing an unproven total ordering on conversions.
										- [x] Prefer a fitting integer-literal adaptation over integer-literal conversion to float32 or float64.
										Add 24 shared cases covering all native integer widths, negative values, literal-ending constant chains, aliases, exact matches, out-of-range floating fallbacks, and computed constants that remain unknown.
										The typed-floating matrix now has 605 cases in both declaration orders and 1210 compiler comparisons.
										- [x] Distinguish aggregate conversions from numeric ranks and prefer a candidate requiring no aggregate conversion when its competing numeric ranks differ only by non-exact integer-literal adaptations.
										Confirm that this preference survives crossed literal rankings, multiple numeric arguments, argument reordering, and differing omitted boolean defaults; retain same-class crossed ambiguity.
										- [x] Extend aggregate-versus-numeric ranking to numeric exact-match crossings against integer-literal conversion, typed integer widening, and floating-width changes when no other numeric conversion ranks differ.
										Prefer the numeric exact match over the competing aggregate exact match, enabling all four existing compiler witnesses.
										Preserve crossed numeric exactness as unresolved and do not assume a total ordering across conversion classes.
										- [ ] Compare aggregate-versus-numeric rankings when both numeric targets require conversions or when other differing numeric conversion ranks accompany an exact-match crossing.
										The compiler-accepted additional-literal-preference control remains parser-unknown; prove these wider comparisons before selecting a return type.
									- [ ] Extend multi-argument ranking fixtures with mixed conversion classes, reordered named arguments, differing omitted defaults, and crossed or tied preferences; compare both declaration orders and keep uncertain calls unresolved.
										- [x] Add three integer-literal-versus-floating controls for uniform preference, crossed ambiguity, and reordered named arguments with an omitted boolean default.
										Both declaration orders agree with the compiler; the numeric-ranking section passes 548 comparisons.
										- [x] Add 14 shared aggregate/numeric cases, including uniform and crossed literal preferences, reordered positional and named arguments, numeric exact-match and width uncertainty controls, multiple numeric arguments, differing omitted boolean defaults, shared aggregate conversions, and crossed aggregate ties.
										Extend rank fixtures with optional globals, setup, and parser expectations; preserve the legacy source templates.
										The numeric-ranking section now passes 576 comparisons in both declaration orders.
										- [x] Activate the four numeric exact-match crossing controls and add nine cases covering reordered and named arguments, typed constants and mutable aliases, explicit casts, floating aliases, differing omitted boolean defaults, multiple numeric exact matches, and an additional-conversion uncertainty control.
										The numeric-ranking section now passes 594 comparisons in both declaration orders.
										- [ ] Extend the remaining aggregate-versus-numeric conversion comparisons above with reordered positional/named arguments, differing omitted defaults, and crossed or tied preferences.
										Keep compiler-accepted uncertainty controls parser-unknown until their ranking is proven, then activate them in both overload orders.
										- [ ] Extend three-or-more-candidate permutations to mixed aggregate/numeric conversions, including a later dominating candidate after tied or crossed contenders.
										Verify conservative unknown-candidate handling and compiler parity before closing this fixture task.
							- [ ] Verify lexical shadowing, tied/unknown candidates, and duplicate or unknown named arguments against compiler diagnostics; never expose fields from an uncertain selection.
								- [ ] Compare inner-scope overload sets and non-procedure shadowing with the compiler, including when an outer overload would otherwise match; do not merge hidden outer candidates.
								- [ ] Compare tied exact and converted candidates, duplicate signatures, and candidate-order changes; require unresolved calls to expose no aggregate fields.
								- [ ] Check a known matching candidate beside an unsupported or unknown candidate, including unresolved types and defaults; do not select a return type until uncertainty is eliminated.
								- [ ] Compare duplicate and unknown named arguments, positional/named conflicts, and missing required arguments with compiler diagnostics; verify parser selection and field exposure remain rejected.
							- [ ] Run parser, compiler-differential, corpus, and patch gates before closing overloaded-call matching.
								- [ ] After completing the remaining overload tasks, rerun the parser executable with the full positive, rejection, ambiguity, and binding fixture matrix.
								- [ ] Rerun compiler-differential compile-time workspaces and runtime checks, covering every newly supported conversion and conservative rejection boundary.
								- [ ] Require the full `how_to` corpus to remain 84/84 complete with zero diagnostics and exact trivia round-trips.
								- [ ] Check staged and unstaged patches, reconcile implemented support with this checklist, and document remaining unsupported forms before closing the parent item.
						- [ ] Instantiate polymorphic calls with repeated and restricted variables, named/default arguments, concrete and nested return types, and overload participation; require every return substitution and restriction to be proven before exposing fields.
						- [ ] Propagate a distinct unknown/ambiguous/incomplete result through aliases, recursive aggregate members, calls, and conditionals so no partial or cyclic type exposes fields.
						- [ ] Check semantic binding and parsed-type ownership across imported sources, repeated resolution, and edited/released snapshots; keep unsupported imported or generated types opaque.
						- [ ] Compare each supported receiver and rejection boundary with typechecked compiler workspaces, including negative fixtures and binding lifetimes; run the parser, differential, corpus, and patch gates before closing this item.
						- Current bounded support: complete parsed aggregate types through supported receivers, exact known primitive and concrete aggregate overload arguments, independently substituted `$T`/`$U` call arguments (including named calls), and `struct (T: Type, ...)` instances with positional or named type arguments through unique, acyclic constant aliases.
						Completed instance aliases preserve nested arguments and compare equal to matching reordered or positional instances; recursive instance aliases and mismatched nested arguments stay unsupported.
						A selected polymorphic call may return a complete argument type, a complete explicit aggregate type, or an instantiated aggregate with known type-variable substitutions, including named arguments and an alias to the returned generic struct.
						Compiler fixtures typecheck these positive cases and reject mismatched instances and missing, unknown, or duplicate type arguments.
						Exact and bounded integer/float literal and direct `#as using` overload ranks are supported; unknown/tied candidates, unresolved restrictions, generated fields, incomplete substitutions, broader conversions, and polymorphic forms outside these supported signatures remain unsupported.
						The parent general-semantic-types item stays open.
					- [ ] Evaluate remaining compile-time expressions that determine aggregate members, including `#run` and generated `Code`, without selecting a branch or returning partial fields when evaluation is unavailable.
					- [ ] Establish compiler-accepted aggregate-member generation forms and retain their syntax in aggregate blocks; the parser currently recovers on a literal `#insert #code { ...
					}` member probe.
					- [ ] Materialise generated aggregate fields from compile-time insertions/runs with owned names and declarations; preserve source locations and report duplicates and failures through the resolver.
					- [ ] Compare inferred types, generated fields, unsupported cases, and binding lifetimes with typechecked compiler fixtures before completing the parent item.
	- [ ] Resolve imports and `#load` recursively across imported modules and application scopes; diagnose missing paths, conflicting names, cycles, and depth limits with canonical paths.
	- [ ] Define semantic binding ownership and invalidation across edits and repeated resolution; verify compiler parity on representative how-to imports.
	- [ ] Cache parsed files by canonical path and content/version, so a later reference to an unchanged module source reuses its syntax tree instead of reparsing it; invalidate dependent entries on edits and retain cached source/name storage while any import binding uses it.
	- [ ] Cache module instances by the resolved module path and *evaluated* module-parameter values; deduplicate imports only when those values agree, while keeping per-import bindings and `using` exposure independent.
	- [ ] Accept program parameters only from the entrypoint file and propagate the same values to every import; do not treat them as per-import overrides.
	Include the entrypoint's program-parameter context in cache invalidation or cache keys when it affects module evaluation.
- [ ] Instantiate and infer types.
	- [ ] Compare named and positional struct initialisers with compiler-proven field-default semantics before evaluating their values or using them for type inference.
		- [ ] Verify non-zero defaults inherited by omitted named fields, reordered named fields, and explicit overrides: for `Record :: struct { a: int = 3; b: int; }`, compare `Record.{b=0}` with fully specified `Record.{1, 2}`.
		- [ ] Check compiler rejection of incomplete positional initialisers despite field defaults, plus duplicate and unknown named fields; preserve parser syntax/round-trips and distinguish syntax acceptance from semantic validity.
- [ ] Evaluate constants required by language semantics.
	- [ ] Evaluate non-literal raw numeric constants before adapting their values to overload parameters.
	The compiler accepts `value :: 1 + 2` for `u8`, but parser matching deliberately keeps this unsupported without proving the computed value; literal-ended constant aliases are supported separately above.
- [ ] Resolve overloads and polymorphs.
- [ ] Model desugaring and compiler-generated nodes where observable.

Implement for-expansion semantics after scopes, types, constants, overloads, and generated-node support:

- [ ] During name resolution, resolve the default `for_expansion` or selected expansion procedure using the iteration value's pointer form and Jai's auto-dereference rules.
- [ ] Evaluate controlled pointer/reverse expressions as compile-time booleans, combine them with literal `for_flags`, and provide the resulting `For_Flags` value to the expansion macro.
- [ ] Expand the loop body as `Code`, remap exported `it` and `it_index` to the source-spelled iterator names, retain additional exported names, and populate `macro_expansion_procedure_call` plus generated declaration fields.
- [ ] Apply `#insert` break/continue/remove replacements to loop-control nodes in the inserted body, preserving labelled targets such as `break y`; report unsupported controls when the expansion deliberately substitutes a compile-time assertion.
- [ ] Add semantic fixtures using value and pointer receivers, nested-loop break replacement, extra exported variables, and the real `Unicode.utf8_iter`, `Bit_Array`, `Hash_Table`, and `Bucket_Array` expansions.

- [ ] Compare semantic output with typechecked compiler workspace messages.

### 19. Harden and Measure

- [ ] Parse the `how_to`, `examples`, and `modules` trees.
- [ ] Round-trip every supported file with trivia enabled.
- [ ] Track unsupported constructs explicitly.
- [ ] Fuzz malformed and truncated source.
- [ ] Measure parse time, allocations, retained source size, and incremental update cost.
- [ ] Multi-model review.

## First Implementation Slice

1. Complete the public-contract and AST-layout prototypes.
2. Materialise tokens with stable indices and byte spans.
3. Prove exact round-tripping in trivia mode.
4. Parse identifiers and literals.
5. Add prefix, postfix, and binary expression parsing.
6. Compare those expression trees against `compiler_get_nodes` fixtures.
