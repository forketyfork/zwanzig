# CLAUDE.md

Guidance for Claude Code when working in this repository.

## Overview

Zwanzig is a static analyzer and linter for Zig. It uses a modular rule-based architecture with lazy AST parsing and caching.

## Build Commands

```bash
zig build              # Build the project
zig build test         # Run all tests
zig build run -- <files>  # Run analyzer on files
zig fmt src            # Format code (run in the Zig 0.15.2 shell: nix develop .#zig015)
zig fmt --check src/   # Check canonical formatting (same shell)
```

With `just` (recommended):
```bash
just build    # Build
just test     # Run tests
just lint     # Format check + shellcheck
just ci       # Full CI: build + test + lint
```

## Skills

- use zig-best-practices skill for writing or reviewing Zig code
- use zig-compiler-skill for any work related to the Zig compiler or its internals

## Requirements

For any code changes, run both tests and linting:
- `just test`
- `just lint`

`just lint` also runs zwanzig on its own code. All issues should be fixed before submitting changes. If this is complicated or not possible, ask the user.

All new rules/checkers must have test fixtures.

A new config key or rule name also goes into `zwanzig.schema.json`; `src/config_schema_test.zig` fails when the schema and the parser differ.

All code must be formatted with `zig fmt` from Zig 0.15.2, which is the
project's sole canonical formatter: use `nix develop .#zig015 -c zig fmt src`. The
default Zig 0.16.0 shell is used to build, test and validate the current embedded
frontend; its formatter output is not authoritative.

Any changes or additions to the existing rules/checkers must be documented. `just lint` runs `scripts/check-doc-rule-names.sh`: each rule needs a `### <name>` section in `docs/RULES.md` and an entry in the rule list of `README.md`, and the examples in the documentation can only name rules that exist.

## Changing the engine or an engine checker

Tests and lint are not enough for a change in `src/engine/` or `src/checkers/`:

- Compare the reports with `origin/main` on the standard library and on several projects: `just corpus-diff origin/main <source folders>`. Read the code behind every added and every removed report, and say which ones are true.
- The comparison names the files where more functions are over the step limit than before. Most engine rules report nothing for such a function, so solve this before you look at the numbers.
- Look at the time and the peak memory in the comparison. Also try a function of 2,000 lines, and generated code: hundreds of branches, many resources in one loop.
- When a rule gets an exception, add fixtures for the real defects that are close to it, and not only for the code that must stay silent.
- Real projects do not have every pattern. Write small cases for loops with `break` and `continue`, out parameters, slices of a buffer, copied structs and sentinels.

## Changelog

After completing a user-visible change, add a short entry to the `## [Unreleased]` section of `CHANGELOG.md` under `### Added`, `### Changed`, `### Fixed`, or `### Removed` as appropriate. Keep the entry user-focused (what changed from the user's perspective, not implementation detail) and include the related issue and/or PR number, e.g. `(#42)` or `(PR #42)`. Skip the entry for purely internal changes (refactors, test-only changes, CI tweaks) that a user would not notice.

The format follows [Keep a Changelog 1.1.0](https://keepachangelog.com/en/1.1.0/).

## Releases

When asked to release: create a PR for the version bump, wait for required checks to pass, then tag and publish the release from the merged commit.

## Development Environment

Uses Nix flakes for reproducible dev environments. The default shell uses Zig 0.16.0:

```bash
nix develop
```

The compatibility shell uses Zig 0.15.2, the canonical formatter and the legacy embedded frontend:

```bash
nix develop .#zig015
```

Run a single command without entering a shell, e.g. `nix develop -c just test` or `nix develop .#zig015 -c zig fmt --check src/`.

## Infrastructure

This project uses GitHub both as a code host, CI and issue tracker. Use the managing-github skill for related operations.

## Architecture

### Data Flow
1. `cli/run.zig` parses CLI args (via `cli/args.zig`), merges config, and registers defaults via `cli/registry.zig`
2. `Analyzer` reads files, creates `Source` objects, runs enabled rules and checkers
3. Rules/checkers receive `Source` and append `Diagnostic`s to a shared list
4. Analyzer reports results and exits with code 1 if diagnostics found

### Key Types
- **`Source`** (`src/source.zig`): Lazy-parsed source with cached AST. Call `ast()` or `tokens()` to parse on demand; subsequent calls return cached result. Also provides type information via `hasTypeInfo()`, `findDeclType()`, etc.
- **`syntax.parse`** (`src/syntax.zig`): Parses a source file for the analysis; `Source.ast()` uses it. A file with a syntax error, or with code that nests too deeply, gets a tree with tokens and without nodes, so plain recursion on a tree is safe.
- **`Rule`** (`src/rule.zig`): Interface with `name` and `checkFn`. Rules implement `check(source, allocator, diagnostics)`.
- **`Checker`** (`src/checker.zig`): Engine-based interface with `checkAstFn`. Checkers use CFG and analysis engine for sophisticated analysis. Checkers receive a `CheckerContext` with optional `TypeContext` for type-aware analysis.
- **`Analyzer`** (`src/analyzer.zig`): Orchestrates file reading, rule/checker execution, result collection.
- **`cli/`** (`src/cli/*.zig`): CLI parsing, config merge, registry, and run loop.
- **`formatters/`** (`src/formatters/*.zig`): Output formatters for text and SARIF.
- **`Diagnostic`**: Issue report with file path, line/column, rule name, severity, and message. Diagnostics own their message strings; `Analyzer.deinit()` frees them.
- **`TypeContext`** (`src/type_context.zig`): Unified interface for type queries on top of `DeclIndex`. Use `getDeclType()`, `classifyIdentifier()`, `isDeclFunction()`, etc.
- **`DeclIndex`** (`src/types/decl_index.zig`): Index of a file's root declarations with the type information that the syntax tree gives (`TypeInfo`, `DeclInfo`). It does not run the compiler's semantic analysis; zwanzig has no resolved types.
- **`Bindings`** (`src/bindings.zig`): The lexical name bindings of a file: every declaration (container member, local, parameter, capture), its scope, and the declaration each identifier expression refers to. Built once per file by `Source.bindings()` and shared by all rules and checkers. Use `resolve()`, `decl()`, `useCount()`, `outerDecl()` instead of scanning scopes in a rule.
- **`semantic/`** (`src/semantic/*.zig`): Declared types (`types.zig`), views into other values (`views.zig`) and comptime-known values (`comptime_known.zig`) of an expression, also through `@import("x.zig")` (`project.zig`). Reached with `Source.semantics()`. Teach a language construct to this layer, not to a checker. A returned `Expr` may belong to another file: read it through its own `file`.
- **`ResolutionStack`** (`src/resolution_stack.zig`): The guard against cycles and very long chains for a resolver that follows declarations. A new recursive resolver enters each question here, and a question that leads back to itself is "unknown".
- **`AbstractValue`** (`src/engine/value.zig`): Lattice value for abstract interpretation. Supports `unknown`, `null_val`, `non_null`, `int_range`, `concrete_int`, and `concrete_bool`. The engine evaluates boolean and integer literals from const declarations.
- **`Shared`** (`src/engine/shared.zig`): Holds the environment, the constraints and the store of a `ProgramState`, which many states have in common. Change them only through the methods of `ProgramState`.
- **Precision of paths**: A state that knows less must not absorb one that can show a defect (`subsumes`, `widen`). Read "Widening" in `docs/IMPLEMENTATION.md` before you change either.
- **`Constraint`** (`src/engine/constraints.zig`): Path constraints for symbolic execution. Includes `int_compare`, `null_check`, `bool_check`, and `var_compare` for path-sensitive analysis.

### Adding a New Rule

1. Create `src/rules/my_rule.zig` implementing the `Rule` interface
2. Register in `src/cli/registry.zig`: `try analyzer.registerRule(&MyRule.rule);`

See existing rules in `src/rules/` for patterns. For CFG-based checkers, see `src/checkers/`.

### CLI Flags
- `--file <path>`: Specify a file or directory to analyze (repeatable)
- `--exclude <pattern>`: Skip the matching files and directories inside a scanned directory (repeatable; adds to `exclude` of the config file)
- `--do <rule>`: Run only specified rules (allowlist, repeatable)
- `--skip <rule>`: Skip specified rules (blocklist, repeatable)
- `--do` and `--skip` are mutually exclusive; rule and checker names share the same namespace
- `--target <triple>`: Specify target triple (e.g., `x86_64-linux-gnu`)
- `--config <path>`: Path to config file (default: `.zwanzig.json`)
- `--format <format>`: Output format (`text`, `json`, `sarif`, `github`)
- `--fail-on <severity>`: Lowest severity that fails the run (`error`, `warning`, `hint`; default: `hint`)
- `--max-steps <n>`: Max worklist steps per engine run
- `--max-states-per-point <n>`: Max unique states per CFG point
- `--use-widening`: Enable widening for convergence (default: on; disable via config)
- `--cache`: Enable incremental caching
- `--threads <n>`: Number of threads for parallel analysis (default: CPU count)
- `--dump-cfg <dir>`: Dump CFG DOT files for visualization
- `--dump-exploded-graph <dir>`: Dump exploded graph showing all (CFG node, state) pairs
- `--dump-annotated-cfg <dir>`: Dump CFG with state annotations overlaid
- `--dump-path-trace <dir>`: Dump path traces to violations
- `--`: every following argument is a path
- A flag that zwanzig does not know is a usage error. `Flag` in `src/cli/args.zig` is the flag set; a test in `src/cli/run.zig` checks the `--help` text against it

See [docs/VISUALIZATION.md](docs/VISUALIZATION.md) for detailed visualization documentation.

Default rule filtering: if no config file is present and no `--do`/`--skip` flags are used, `sentinel-alloc` is blocklisted.

## Debugging

### Debug Logging

Set log level at build time or use `-Dlog-level=debug` for verbose output showing rule execution and analysis stats.

## Testing

Tests are embedded in source files using Zig's `test` blocks. A file's tests only run under `zig build test` if the file is listed in `src/test_modules.zig` (checked by `scripts/check-test-roots.sh` in `just lint`). Run individual file tests:
```bash
zig test src/source.zig
```

To run a single fixture (useful when `just test` stops at the first failure):
```bash
zig build run -- test/fixtures/store_violations_engine/fixture_name.zig
```

## Code Style

- Zig standard formatting via Zig 0.15.2's `zig fmt` (the canonical formatter)
- Tests colocated with implementation in the same file
- Rules in `src/rules/` directory, one file per rule
- **ArrayList initialization**: In Zig 0.15.2, use `.empty` to initialize ArrayLists (e.g., `var list: std.ArrayList(T) = .empty;`). The allocator is passed to methods like `append(allocator, item)` and `deinit(allocator)`. Do NOT use the old `.init(allocator)` pattern.
- **Version-specific std APIs**: std APIs that differ between Zig 0.15.2, 0.16.0 and 0.17.1 (for example `std.zig.Ast.parse`) go through wrappers in `src/compat.zig` (`compat.parseAst`). `just lint` runs `scripts/check-compat-apis.sh`, which rejects direct use of the ones it knows; add a pattern there when you add a wrapper.

## Temporary Files

When creating temporary Zig files for testing or experimentation, use the `.tmp/` directory in this project instead of `/tmp`. Run with relative paths:
```bash
zig run .tmp/test_file.zig
```

## Zwanzig feedback loop

Whenever you encounter a concrete Zig bug or unsafe pattern that static analysis could reasonably detect, check whether the current [Zwanzig](https://github.com/forketyfork/zwanzig) release (or the current build when working in Zwanzig itself) catches a minimal standalone reproducer with the relevant checks enabled. If it misses the issue, search [existing Zwanzig issues](https://github.com/forketyfork/zwanzig/issues) for duplicates and file a new issue if none covers it. Include the Zig and Zwanzig versions, the reproducer, the command/configuration used, and the expected and actual diagnostics. Do not file speculative rules or issues already caught by the compiler or analyzer. Never publish private source, identifiers, credentials, or other confidential context; use a sanitized reproducer, or ask the user if a public-safe report is not possible.
