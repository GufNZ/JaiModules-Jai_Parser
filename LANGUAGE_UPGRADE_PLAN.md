# Jai Parser Upgrade: Beta `0.3.002`

Scope: [Macro Revamp Part 2](../../CHANGELOG.txt#L1) and the revised [Macro Revamp Beta examples](../../CHANGELOG.txt#L63).
The `0.2.032` entry starts at [line 396](../../CHANGELOG.txt#L396).
Use the installed compiler and workspace SDK; do not extract another toolchain.
`jai -version` reports `0.3.002`, built on 6 December 2026.
The completed `0.3.001` work below is the baseline, not a second implementation checklist.

## 1. Reconcile The Examples

- [x] Compile minimal examples with `0.3.002` and compare against the previously verified spellings.
The revised `0.3.001` examples show `#scope_make`, `#scope_constants`, the five-parameter `for_expansion`, and `#scope_bind(target)(names...)`.
The installed compiler accepted `#scope_constants(Example)` for a struct type and `#scope_make(#scope_parent())`.
The existing [scope and expansion fixtures](examples/parser_tokens_test.jai) passed in x64 `--scope-operands` mode on `0.3.002`; they already use the accepted spellings.
- [x] Resolve the examples that still disagree with each other or with prior probes.
The new macro example uses `#scope_bind(scope, x)` and does not declare `scope`; the previous entry explicitly specifies two argument lists.
On `0.3.002`, `#scope_bind(target, value)` reports `')' expected` even with an explicitly created scope, and `#scope_make(#scope_parent)` reports `'(' expected`.
A corrected macro that creates `target :: #scope_make(#scope_parent())`, calls `#scope_bind(target)(value, other)`, and returns the target with `return,macro_constant` compiled and ran; `using` exposed both bindings at the call site.
These are example corrections, not grammar changes.
No aliases, alternate binding grammar, or changes to already-correct fixtures were needed.

## 2. Parse `return,macro_constant`

- [x] Extend `parse_return_statement` and the snapshot flag registry for the SDK's `Code_Return.return_flags.MACRO_CONSTANT` (`0x08`).
The flag projects independently of `.INVOKER` and `.IS_BACKTICKED`, and return arguments remain ordered.
The [parser tests](examples/parser_tokens_test.jai) confirm ordinary identifier tokenisation for `macro_constant` and exact source reconstruction.
The [snapshot suite](examples/service_snapshot_test.jai) confirms the projected names and flag coverage.
- [x] Compare compiler and parser ASTs for a scalar constant and a returned `Scope`.
The raw ASTs agree for scalar and scope expressions, an empty return, and a backticked return with `macro_constant`.
The compiler rejects an unknown modifier and comma-separated modifier combinations.
Parser recovery reports these errors while preserving the first recognised modifier, ordered values and the next statement.
The [changelog](../../CHANGELOG.txt#L39) calls `return,macro_constant` a hack that overrides the normal return mechanism.
It is macro-only: the marked return is the single final return, not merely the last of several returns.
Macro eligibility, the sole-return requirement, whether a value is constant, and how it remains constant at the call site belong to the compiler, not syntax validation.

## 3. Verify Scope-Valued `using` And Legacy Syntax

- [x] Verify that `using Macro();` and `using named_scope;` retain the existing `Parser_Using` expression child and match the raw compiler `Code_Using` shape.
The raw ASTs agree: `Macro()` is a call child, while `named_scope` and the ordinary `ordinary_record` control are identifier children.
All three are unfiltered.
No parser route, macro execution or name inference was needed.
- [x] Preserve legacy backtick tokens, AST flags and source reconstruction.
The [focused fixtures](examples/parser_tokens_test.jai) pass on x64 with `0.3.002`, including backticked declaration and identifier tokens, the declaration's `.HAS_SCOPE_MODIFIER` flag and exact reconstruction.
Deprecation did not require removing grammar or adding parser warnings.
- [x] Refresh fixtures for scope dereference chains, `defer,scope(...)` inside `for_expansion`, and scope conditions.
The compiler and parser ASTs agree on the nested `#scope_current.outer.inner` and bare `named_scope` conditions.
The expansion fixture retains its scoped defer and round-trips exactly.
Dereference offsets, non-constant `Scope` rejection, implicit coercion to `bool`, x64 CodeView output and the constant-`Context` crash remain compiler behaviour; the `Sound_Player` change is unrelated.

## 4. Verify And Hand Off

- [x] Update the compiler field map, syntax registry and supported-syntax documentation after confirming the new shapes.
The x64 snapshot suite passed with the registered return flags and exact fresh-versus-incremental AST parity and source reconstruction after replacing `invoker` with `macro_constant`.
The declaration index retained its original visibility provenance across `using target;` and `using Macro();`.
- [x] Run the standard suite and bounded differential tests on `0.3.002`.
All 28 configurations passed, including x64 and optimised LLVM.
The bounded run completed 252 jobs covering 4,181 fixture slots, including 570 passing numeric-ranking comparisons and 24 exclusions.
All 24 exclusions were retested individually with their original assertions: the compiler accepted 18 fixtures expected to fail and rejected six expected to pass.
No skips were removed.
- [x] Provide the final full test command in non-summary mode.
From VS Code Bash with `jai` on `PATH`:

```bash
cd /cygdrive/d/jai/modules/Jai_Parser/examples && ./run_all_tests.sh all
```

---

## Completed `0.3.001` Baseline

Retain `0.2.x` source forms that the new compiler still accepts.
The goal is source parsing and AST parity, not compile-time macro execution.

## 1. Establish The Baseline

- [x] Verify the installed `0.3.001` compiler and SDK pairing.
`jai -version` reports beta `0.3.001`, built on 3 December 2026; the compiler-only inventory builds and runs against the workspace SDK.
- [x] Inspect the `0.3.001` AST with the [standalone scope inventory](examples/scope_field_inventory.jai), which imports `Basic` and `Compiler` but not `Jai_Parser`.
The original [field inventory driver](examples/code_field_inventory.jai) was blocked by the parser's reference to `Code_Directive_Scope` until the visibility-node rename was applied.
- [x] Use only the installed `0.3.001` compiler and SDK.
A separate `0.2.x` toolchain run is intentionally skipped; retain and run legacy source fixtures on `0.3.001` once the parser builds.
- [x] Resolve the inconsistent changelog examples with compiler-only probes.
`#scope_constants(Thing)` (where `Thing` is a struct type), `#scope_parent()`, `#scope_parent(parent_scope)` and `#scope_make(#scope_parent())` compile.
The compiler rejects `#constants_scope` and `#make_scope` as invalid directive names and reports `(` expected for bare `#scope_parent`.
A runtime variable passed to `#scope_constants` is recognised syntactically but rejected because the operand must be constant.

### Verified `0.3.001` AST

| Source form | Compiler representation |
| --- | --- |
| Visibility directives | `Code_Directive_Set_Scope`, `.DIRECTIVE_SET_SCOPE`, `scope_type`. |
| Scope expressions, including `#scope_make` | `Code_Directive_Get_Scope`, `.DIRECTIVE_GET_SCOPE`, `get_scope_type`, `argument: *Code_Node`, `result: *Code_Block`.  Tags are `.CURRENT`, `.IDENT`, `.ARGUMENTS`, `.RETURNS`, `.CONSTANTS`, `.BODY`, `.PARENT`, `.CALLER` and `.MAKE`, plus `.UNINITIALIZED`.  Treat `result` as compiler output, not a parsed operand. |
| `#scope_bind` | `Code_Directive_Bind_Scope`, `.DIRECTIVE_BIND_SCOPE`, `scope_argument: *Code_Node`, `idents: []*Code_Ident`. |
| `#insert,scope` | `Code_Directive_Insert.scope_redirection: *Code_Node`, separate from `expression` and replacement options. |
| `defer,scope` | `Code_Defer.scope_argument: *Code_Node`, separate from `block` and `is_backticked`. |
| `push_context,defer_pop(target)` | `Code_Push_Context.defer_pop_scope_argument: *Code_Node`, separate from `to_push`, `block` and the `.DEFER_POP` flag. |
| `return,invoker` | `Code_Return.return_flags` includes `.INVOKER` (`0x04`), distinct from `.IS_BACKTICKED`. |

The [SDK declarations](../../modules/Compiler/Compiler.jai#L1413) confirm the kinds and tags.
`Code_Node.node_flags` no longer includes `STATEMENT_IS_DEFERRED`.
This inventory verifies layouts, not accepted spellings or populated operands; those still need source probes.

## 2. Parse First-Class Scopes

- [x] **Tokenisation:** [The layout fixture](examples/layout_test.jai) confirms `Scope` stays an identifier and the existing lexer handles scope directive and modifier names, punctuation, legacy backticks, and exact source reconstruction with and without trivia.
Scalar/SIMD parity passed on x64 after the permanent SDK visibility-node rename; width 64 was skipped because CPU/OS support was unavailable.
No lexer changes are needed.
- [x] **Scope operands:** Parse bare `#scope_current` and `#scope_caller`; one-operand `#scope_ident(x)`, `#scope_arguments(x)`, `#scope_returns(x)`, `#scope_constants(x)`, `#scope_body(x)` and `#scope_make(parent)`; and `#scope_parent()` or `#scope_parent(x)`.
The focused x64 `--scope-operands` run passes for directive kinds, operands, macro defaults, nested directives, member access, equality with `null`, `#if`, malformed operands and exact reconstruction.
Leave compile-time type and context restrictions to the compiler.
- [x] **Binding:** Parse `#scope_bind(target)(x, y, array)` as a dedicated node with a target expression and ordered identifier list.
The installed compiler accepts a qualified target, rejects qualified binding names, empty name lists and trailing commas, and recognises the directive in an initialiser before rejecting its use as a constant value.
Focused x64 fixtures pass for node shape, ordering, malformed-list recovery and exact reconstruction.
The snapshot corpus observes the new node.
The parser does not simulate compile-time binding or change the lexical scope graph.
- [x] **AST compatibility:** The compiler fixture confirms scope kinds, nested operands and binding order against `Code_Directive_Get_Scope` and `Code_Directive_Bind_Scope`.
Visibility directives use `Code_Directive_Set_Scope` and `.DIRECTIVE_SET_SCOPE` internally while snapshots retain `DIRECTIVE_SCOPE`.
`STATEMENT_IS_DEFERRED` is absent from the SDK and reserved only for compatibility in the existing projection.
- [x] The x64 snapshot suite and flag audit pass with a source vector for `RETURN.IS_BACKTICKED`.
- [x] The full x64 parser token suite passes, including exact reconstruction of the updated `for_expansion` tutorial.

## 3. Parse Macro Modifiers

- [x] **`#insert,scope(target)`:** The existing parser retains the scope operand, replacement options and code payload separately.
Focused x64 tests cover a nested target, block-valued `remove` replacement, repeated insertion and plain `#insert`, with exact source reconstruction.
Compiler AST checks confirm the three field shapes on `0.3.001`; no parser change was needed.
- [x] **`defer,scope(target)`:** The parser and service projection retain the target separately from the deferred body.
The x64 tests cover call and block bodies, nested scope directives, plain and backticked `defer`, modifier recovery and exact reconstruction.
Compiler AST checks and service snapshots pass on `0.3.001`.
Selecting an imperative parent and running scoped deferral only when the statement is reached remain compiler semantics.
- [x] **`push_context,defer_pop(target)`:** The parser and service projection keep the scope operand separate from the context expression and body.
The installed compiler accepts scoped pushes with or without a context expression and still accepts `defer_pop` without a scope operand.
Deferred pushes have no body.
Focused x64 tests, compiler AST comparisons and service snapshots pass, including ordinary and backticked forms, malformed-modifier recovery and exact reconstruction.
- [x] **`return,invoker`:** The parser recognises `.INVOKER` before the value list and the service projects it separately from `.IS_BACKTICKED`.
Focused x64 tests and compiler AST comparisons cover zero, one and multiple values; the snapshot suite verifies a nested macro and the flag audit.
Malformed modifiers preserve return values and the following statement.
Returning through macro invocations remains compiler behaviour.
- [x] **Expansion and legacy forms:** Focused and full x64 tests cover five-parameter `for_expansion`, ordered binding of `it`, `it_index` and an extra name, scoped insertion with removal, and renamed iterators including a named `utf8_iter` loop.
Legacy declaration and read backticks retain their source spelling, and earlier fixtures cover backticked `defer`, `push_context` and `return`.
No ordinary `for` grammar change was needed.
Mixing old and new expansion styles remains a compiler concern.
- [x] **Recovery:** Focused and full x64 parser tests cover unknown modifier names, missing names, operands or delimiters where applicable, and a following valid statement.
Malformed `#insert` modifiers preserve the payload when present; missing modifier names on `defer` and `push_context` preserve block openers.
Malformed `return` modifiers preserve the comma-separated values.
All recovery fixtures reconstruct the input exactly.

## 4. Disambiguate `==` And Bare Struct Literals

- [x] Disambiguate `equal := lhs == {1, 2};` from `if lhs == { case ... }`.
The installed `0.3.001` compiler reaches type checking for bare literals in equality expressions, including parenthesised conditions.
Direct non-empty `== { ... }` takes the switch path; inline empty `{}` remains an equality operand, while multiline empty braces still form a switch.
The parser now recognises switches with leading bare or dotted literal subjects and recovers from malformed arms without losing the following statement.
The parser token suite passed with separate assertions for comparison precedence, nested and dotted literals, literal and switch node shapes, and source reconstruction.

## 5. Verify And Release

- [x] Run [the standard suite](examples/run_all_tests.sh), the bundled corpus and retained legacy syntax fixtures on `0.3.001`.
`./run_all_tests.sh --summary` passed all 28 configurations, including [layout](examples/layout_test.jai), [parser tokens](examples/parser_tokens_test.jai) and service tests on x64 and optimised LLVM.
The lexer corpus validated 2,579,560 tokens in 624 files; all 84 tutorial files parsed without diagnostics or recovery.
The [bounded differential runner](examples/README.md#differential-tests) passed its self-test and all 252 jobs, covering 4,181 fixture slots, including eight runtime checks and 88 existing integer-boundary skips labelled `0.2.031`.
The follow-up enabled 64 of those 88 exclusions after retesting their original assertions.
The typed integer section passed all 912 cases and the signed boundary section passed all 19.
The numeric ranking section passed 570 cases and retains 24 skips for compiler discrepancies confirmed on `0.3.001`.
Retained legacy backticks still parse; `0.3.001` warns about backticked `defer`.
No fixture expectations were weakened.
- [x] Audit [the compiler field map](compiler_fields.md) and [the syntax registry](CACHE_SYNTAX_REGISTRY.md).
The installed compiler reflection inventory matched all 52 generated layouts.
The checked owned parse and snapshot suite passed for the new scope operands and scoped statements, including traversal and exact fresh versus incremental AST parity after a prefix edit.
The reuse registry records fresh fallback rather than direct copying for the new scope nodes.
Snapshots retain the existing `DIRECTIVE_SCOPE` visibility tag and enum domain; only visibility directives affect index visibility summaries.
This verifies in-memory syntax and snapshots, not a persisted AST migration.
Updated [supported syntax](README.md#directive-parsing) for the verified `0.3.001` forms.
- [x] Triage the remaining compiler and SDK notes.
Rejecting overload sets on both sides of `ifx` and rejecting binary `~` on primitive operands depend on type checking, not new syntax.
The array-literal crash fix and the Windows compile-time `#asm` flags-register fix affect compiler execution, not the parser's syntax tree.
The module has no `Input` import or reference to `input_handler.window_proc`.
Its four `add_build_string` call sites use the unchanged two-argument form, so none needs the new `Scope` overload.
No parser or SDK call-site change was needed for these notes.
- [x] Provide the full non-summary test command for the final local run.
From VS Code Bash with `jai` on `PATH`, run:

```bash
cd /cygdrive/d/jai/modules/Jai_Parser/examples && ./run_all_tests.sh all
```

This runs both backends, corpus checks, service tests and the bounded differential runner with unfiltered compiler and test output.
