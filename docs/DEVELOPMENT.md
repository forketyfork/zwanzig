# Development notes

## Zig toolchains

The default development shell uses Zig 0.16.0:

```bash
nix develop
```

The compatibility shell uses Zig 0.15.2:

```bash
nix develop .#zig015
```

Source builds also support Zig 0.17.1 (for example via `zig build` and `zig build test` with a Zig 0.17.1 toolchain).

Run `just test` and `just lint` in both shells when changing code that touches the embedded frontend or its compatibility adapters.

## Building as a dependency

Zwanzig can be built as a dependency of another project (for example, to run it from the consumer's `build.zig`). The build script must then read zwanzig's own files relative to its build root, never relative to the working directory, which is the consumer's project. `scripts/check-dependency-version.sh`, run by `just test`, builds zwanzig through the `test/dependency_version` consumer project and checks that `zwanzig --version` reports zwanzig's version rather than the consumer's.

## Formatting

Zig 0.15.2 is the sole canonical formatter. Format and check source files
from the compatibility shell:

```bash
nix develop .#zig015 -c zig fmt src
nix develop .#zig015 -c zig fmt --check src/
```

The default Zig 0.16.0 shell validates the current frontend. It does not
establish a competing formatting baseline; `just lint` checks formatting only
when run in the Zig 0.15.2 compatibility shell.

## Fixtures

A fixture is a Zig file in `test/fixtures/<rule>/` that states, in comments, the
diagnostics its rule must report on it. `test/fixture_tests.zig` runs every
fixture of a directory against the rule or checker of that directory and
reports all the failing fixtures of the set, not only the first one. Run them
alone with `zig build test-fixtures`. `zig build test-broken-input` runs the analysis on damaged copies of
all fixtures: cut at each token, and without each token. A copy that still parses goes through every
rule; the others go through the parser and the rules that read text or tokens.

Every fixture must say what it expects, one directive per line, on a line of
its own:

```
// EXPECT: none
// EXPECT: line=12 col=5 rule=todo severity=warning message=fix this bug
// SKIP_FRONTEND: zig_0_17
```

- `// EXPECT: none`: the rule reports nothing. It occurs once and excludes any
  other `EXPECT` line.
- `// EXPECT: <fields>`: one expected diagnostic. The number of these lines
  must equal the number of diagnostics, and each line must match a different
  diagnostic. Fields are `key=value`, separated by spaces:
  - `rule=<name>` is mandatory;
  - `line=<n>` and `col=<n>` are 1-based, and `line` must exist in the file;
  - `severity=` is `hint`, `warning` or `error`;
  - `message=<text>` must be the last field: the text runs to the end of the
    line, may contain spaces, and must be a substring of the diagnostic message.

  A field that is left out is not compared, a key occurs at most once, and the
  fields before `message=` can be in any order.
- `// SKIP_FRONTEND: <frontend>`: do not run the fixture on this frontend
  (`zig_0_15`, `zig_0_16` or `zig_0_17`). The fixture still needs an `EXPECT`
  line.
- `// CONFIG: <json>` (checker fixtures only, at most once): the configuration
  to run the checker with, in the format of `.zwanzig.json`. A fixture runs with
  the same engine limits as the command line (`AnalysisLimits` in
  `src/engine/base.zig`); one that needs other limits sets them here and says
  why.

The parser (`test/fixture_expectations.zig`) is strict on purpose: a fixture
without an `EXPECT` line, or a comment that starts with `EXPECT` or
`SKIP_FRONTEND` and does not match the grammar, fails the test with the file
and the line. An expectation that the runner cannot read must not pass as an
expectation of nothing. Give `line=` whenever the position is the point of the
fixture; an expectation with only `rule=` matches any diagnostic of the rule.

## Checking a change on real code

The fixtures show that a rule handles the cases its author thought of. To see
what a change does to code nobody wrote for the rule, compare the diagnostics
of two builds on the Zig standard library:

```bash
just corpus-diff              # base is origin/main
just corpus-diff v0.18.0      # or any other ref
just corpus-diff origin/main path/to/project/src path/to/other/src
```

`scripts/corpus-diff.sh` builds zwanzig at the base ref and from the working
tree, runs both on each corpus and prints a Markdown report: the number of
diagnostics, the run time and the peak memory of each build, the changes per
rule, and the diagnostics that were removed and added. The corpus defaults to
the standard library of the `zig` on `PATH`, so the embedded frontend matches
the code. Pass the source folders of a project and not its root: a checkout can
hold caches with many copies of the code.

The report also names the files where more engine runs are over the step limit
(`max_worklist_steps`) with the working tree than with the base. Most engine
rules report nothing for the function of such a run, so a lower number of
diagnostics is no good sign there. A function can count twice, because the
engine can run on it once for each group of rules.

The script needs `python3` for the measurement. It exits with 1 only when a run
fails or crashes, which includes a run that exits with 1 without printing a
diagnostic (a file discovery error). The corpora after it do not run then. A difference in the reports is the expected
result of a rule change and is for the author and the reviewer to judge.

CI runs the same comparison on every pull request that changes code (job
`corpus-diff` in `.github/workflows/build.yml`) and writes the report to the
job summary and the job log.

## Checking the control-flow graph

The tests in `src/cfg/builder/flow.zig` check the graph of code that somebody thought of. `test/cfg_oracle/` checks it on random code: it generates functions with much control flow, runs them, and compares which event follows which with the paths of the graph. An event is a condition, a value or a call with a number of its own. When a run has a pair of events that no path of the graph has, the graph builder is wrong.

`zig build test` checks 500 functions with a fixed seed. After a change of the graph builder, check more of them:

```bash
zig build cfg-oracle -- --seed 7 --functions 20000
```

A failure prints the seed, the function and the missing pairs. To look at one function again, or at a shorter version of it in a file:

```bash
zig build cfg-oracle -- --seed 7 --function 1234
zig build cfg-oracle -- --file reduced.zig
```

- The functions run in an interpreter of the syntax tree (`interpreter.zig`), which uses nothing from the graph builder. After a change of the interpreter or the generator, compare it with the compiler, with each supported Zig version: `zig build cfg-oracle-compiled` compiles 60 of the functions and expects the same events.
- The test does not find an edge that is too much. `--extra` prints the pairs that only the graph has, but most of them are right: a rare path did not run, or two conditions exclude each other, which the graph does not know.
- `unreachable`, `asm`, and the ranges and captures of a `switch` are not generated, and the kinds of the edges are not checked. A return with an error is the same event as a return without one. The comment at the top of `generator.zig` lists the code that is left out because a compiler crashes on it.

## macOS SDK workaround

On current macOS hosts the active `MacOSX.sdk/usr/lib/libSystem.tbd` can advertise only `arm64e-macos`, so Zig 0.15.2 cannot link the build runner and emits a long list of undefined libSystem symbols (`__availability_version_check`, `_realpath$DARWIN_EXTSN`, etc.). Upstream tracker: <https://codeberg.org/ziglang/zig/issues/31756>.

`flake.nix`'s Darwin shell hooks source `scripts/setup-macos-sdk-workaround.sh`, which checks the SDK stub directly and, when the compatible `MacOSX15.4.sdk` is installed, materializes a fake `DEVELOPER_DIR` under `.tmp/macos-sdk-workaround` that points at it. A narrow `xcrun --sdk macosx --show-sdk-path` shim is prepended to `PATH` so Zig's internal SDK lookup picks up the same path. The helper is a no-op when the active stub is compatible, when the legacy SDK is missing, or on non-Darwin systems. The default shell uses Zig 0.16.0, while the `zig015` shell retains the legacy frontend.

Remove the script and the corresponding `flake.nix` lines once upstream resolves the arm64e-only stub regression.

## Architecture

Main components:

- `cli/` - CLI parsing, config merge, default registry, and run loop
- `main.zig` - CLI entrypoint that delegates to `cli/run.zig`
- `analyzer.zig` - File reading, rule/checker execution, and result collection
- `formatters/` - Output formatters (console, SARIF)
- `source.zig` - Lazy AST/token parsing with caching
- `diagnostic.zig` - Diagnostic model with severity and locations
- `rule.zig` - Rule interface for AST-based checks
- `checker.zig` - Checker interface for AST/CFG-based analysis
- `rules/` - Individual rule implementations
- `checkers/` - Checker implementations (AST and engine-backed)
- `cfg.zig` / `cfg/` - CFG facade and modular CFG builder/graph/dot code
- `engine.zig` / `engine/` - Engine facade and modular analysis/state/value code
- `types.zig` / `types/` - Declaration index and type info read from the syntax tree
- `file_discovery.zig` - Recursive file discovery
- `lib.zig` - Public library exports for embedding

## Parsing cache

Parsing is lazy and cached. Each file is parsed at most once, regardless of how many rules inspect it.

## Diagnostics

Each diagnostic includes severity (`hint`, `warning`, `err`), precise location, and the rule that found it:

```
file.zig:5:10: warning: [empty-catch-engine] Empty catch block
```

## Adding new rules

1. Create `src/rules/my_rule.zig`
2. Implement the `Rule` interface
3. Register in `src/cli/registry.zig` (for the CLI)

Example:

```zig
const std = @import("std");
const Rule = @import("../rule.zig").Rule;
const RuleError = @import("../rule.zig").RuleError;
const Diagnostic = @import("../rule.zig").Diagnostic;
const Source = @import("../source.zig").Source;

pub const MyRule = struct {
    pub const rule: Rule = .{
        .name = "my-rule",
        .checkFn = check,
    };

    fn check(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
    ) RuleError!void {
        const ast = try src.ast();
        // Analyze the AST and append to diagnostics...
        _ = allocator;
        _ = ast;
    }
};
```

For CFG-based checkers, see `src/checkers/` for examples.

For more detail, see docs/IMPLEMENTATION.md.
