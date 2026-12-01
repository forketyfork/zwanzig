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

## Checking a change on real code

The fixtures show that a rule handles the cases its author thought of. To see
what a change does to code nobody wrote for the rule, compare the diagnostics
of two builds on the Zig standard library:

```bash
just corpus-diff              # base is origin/main
just corpus-diff v0.18.0      # or any other ref
./scripts/corpus-diff.sh origin/main path/to/other/project
```

`scripts/corpus-diff.sh` builds zwanzig at the base ref and from the working
tree, runs both on the corpus and prints a Markdown report: the number of
diagnostics and the run time of each build, the changes per rule, and the
diagnostics that were removed and added. The corpus defaults to the standard
library of the `zig` on `PATH`, so the embedded frontend matches the code. The
script exits with 1 only when a run fails or crashes, which includes a run that exits with 1 without printing a diagnostic (a file discovery error); a difference in the reports is
the expected result of a rule change and is for the author and the reviewer to
judge.

CI runs the same comparison on every pull request that changes code (job
`corpus-diff` in `.github/workflows/build.yml`) and writes the report to the
job summary and the job log.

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
