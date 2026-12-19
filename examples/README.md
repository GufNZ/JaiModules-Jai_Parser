# Jai_Parser Examples

These programs let you exercise each parser and service layer independently.
Start with the [onboarding guide](../ONBOARDING.md) to orient yourself, or use the [API reference](../API_REFERENCE.md) for two small standalone programs.

Run the commands below from this directory.
Use [run_all_tests.sh](run_all_tests.sh) for the standard suite; `./run_all_tests.sh --dry-run` lists its exact build and run commands.
`--service` selects the worker, provider, coordinator, host, and trace configurations, not every service test.

## Standalone Tests

Build and run individual tests directly.
For example, on Windows:

```bash
jai parser_tokens_test.jai -x64 && ./parser_tokens_test.exe
```

| Area | Entrypoints |
| --- | --- |
| Focused lexer and parser checks | [layout_test.jai](layout_test.jai), [parser_tokens_test.jai](parser_tokens_test.jai) |
| Authored syntax coverage | [grammar_coverage.jai](grammar_coverage.jai) |
| Lexer and parser corpus checks | [lex_all_files.jai](lex_all_files.jai), [parse_how_to.jai](parse_how_to.jai) |
| Service types, context, and snapshots | [service_foundations_test.jai](service_foundations_test.jai), [service_context_test.jai](service_context_test.jai), [service_snapshot_test.jai](service_snapshot_test.jai) |
| Service operations and traces | [service_provider_test.jai](service_provider_test.jai), [service_coordinator_test.jai](service_coordinator_test.jai), [service_host_test.jai](service_host_test.jai), [service_worker_test.jai](service_worker_test.jai), [service_traces_test.jai](service_traces_test.jai) |

[grammar_coverage.jai](grammar_coverage.jai) groups named syntax examples by grammar feature.
It checks parse outcomes, exact source round-trips, every lexer keyword, and the AST names of all 39 overloadable operator spellings.
Its snippets are parsed as data, not type-checked or executed; the differential suite separately checks agreement with the compiler.

## Differential Tests

Start with [differential_runner.jai](differential_runner.jai).
It compiles [differential_test.jai](differential_test.jai) in bounded batches; do not compile that harness directly for a full run.
From this directory:

```bash
# Windows
../../../bin/jai.exe differential_runner.jai -x64 && ./differential_runner.exe --list

# Linux
../../../bin/jai-linux differential_runner.jai && ./differential_runner --list
```

See the [differential runner guide](../README.md#differential-tests) for fixture selection, `--all`, and the best-effort macOS launch command.

## Shared Files

- [test_fixtures.jai](test_fixtures.jai) is loaded by the layout, corpus parser, and differential drivers.
Its `main` declarations are fixture text, not entrypoints.
- [snapshot_oracle.jai](snapshot_oracle.jai) is loaded by drivers that compare parser snapshots.

## Manual Checks And Tools

These are not part of the standard runner:

| Purpose | Entrypoints |
| --- | --- |
| Benchmark and cache checks | [benchmark_ast_reuse.jai](benchmark_ast_reuse.jai), [cache_acceptance.jai](cache_acceptance.jai) |
| Inspection and targeted probes | [code_field_inventory.jai](code_field_inventory.jai), [probe_integer_boundaries.jai](probe_integer_boundaries.jai), [recovery_owner_sweep.jai](recovery_owner_sweep.jai), [repro_compile_time_pmovmskb.jai](repro_compile_time_pmovmskb.jai) |
| POSIX service type-check on Windows | Compile [service_cross_check.jai](service_cross_check.jai) with `jai service_cross_check.jai -quiet`.  The compiler prints one result per target; there is no executable to run. |

The `experiment_*.jai` files are opt-in drivers.
Their source or linked project notes describe the inputs and launch mode; some run during compilation and intentionally emit no executable.
In particular, compile [experiment_load_composition.jai](experiment_load_composition.jai) and [experiment_source_context.jai](experiment_source_context.jai) without a follow-up executable invocation.
