# Usage

## Build

```bash
zig build
```

For a reproducible source build with the Zig 0.16.0 frontend, use the default development shell:

```bash
nix develop -c just build
```

To build with the Zig 0.15.2 frontend, select the dedicated compatibility shell:

```bash
nix develop .#zig015 -c just build
```

## Run the CLI

If `zwanzig` is on your PATH:

```bash
zwanzig
```

From the repository (without installing):

```bash
zig build run -- src/
```

Show the version:

```bash
zwanzig --version
```

### Zig frontend compatibility

Zwanzig embeds the Zig frontend used to build it, so frontend-specific syntax is interpreted according to that embedded version. Source builds support exactly Zig 0.15.2, Zig 0.16.0, and Zig 0.17.1. Release archive names include the selected frontend: use an archive containing `zig-0.15.2` for a Zig 0.15.2 project, `zig-0.16.0` for a Zig 0.16.0 project, and `zig-0.17.1` for a Zig 0.17.1 project. The selected frontend is also included in `--version`; when analyzing code that uses version-specific language features, use a Zwanzig binary built with the matching frontend.

Zwanzig reports a mismatch itself. It reads `minimum_zig_version` from the `build.zig.zon` of the analyzed project (each analyzed file is checked against the manifest in its directory or the nearest one above it). When the minor version differs from the embedded frontend, it prints a warning to stderr that names both versions and the release archive to use. It also lists every file that the embedded parser cannot parse, with the first syntax error, because the rules that need the syntax tree skip such a file. Only `todo`, `dupe-import` and `unknown-suppression` run on it, and `unused-decl` counts every name in it as used:

```text
warning: ./build.zig.zon declares minimum_zig_version 0.17.1, but this zwanzig embeds the Zig 0.15.2 frontend.
  Files written for another Zig release may not parse or may be analyzed wrongly.
  Use the release archive built with Zig 0.17.1 (zwanzig-<version>-zig-0.17.1-<platform>): https://github.com/forketyfork/zwanzig/releases/latest
No issues found in the files that parse.
error: 1 file(s) do not parse; rules that need the syntax tree skipped them:
  src/broken.zig:1:11: expected expression, found ';'
```

A file that does not parse fails the run (see "Exit status" below); the version warning does not. The `json`, `sarif` and `github` formats stay on stdout, and the parse failures are part of them: `github` writes an `error` annotation for each file, `json` has a `parse_failures` array (`file`, `line`, `column`, `message`), and `sarif` reports an unsuccessful invocation (`runs[].invocations[].executionSuccessful: false`) with one `toolExecutionNotifications` entry of level `error` per file. The stderr messages are printed in every format.

Code that nests more than 12,000 levels deep counts as code that does not parse. Zwanzig names the file and the place, and analyzes the other files. A chain such as `a + b + c + ...` has one level for each operator, so generated code can reach the limit without any brackets.

### Files that cannot be read

A file or directory that cannot be read, because it does not exist, its permissions do not allow it, or it is larger than 1 GiB, does not stop the run. Zwanzig analyzes the other files, names the path on stderr and fails the run:

```text
No issues found in the files that could be read.
error: 1 path(s) cannot be read and are not analyzed:
  src/closed.zig: access denied
```

The `json` output has these paths in a `read_failures` array (`file`, `message`), `sarif` has one `toolExecutionNotifications` entry with the id `read-error` for each, and `github` writes an `error` annotation for each. Zwanzig does not see what such a file uses, so `unused-decl` can report a public declaration that only this file uses.

### Exit status

| Status | Meaning |
|---|---|
| 0 | Every file can be read, every file parses, and no issue of the `--fail-on` severity or higher is found. |
| 1 | The run did not end clean: such an issue is found, a file cannot be read or does not parse, or the command line or the config is wrong. |

`--fail-on <severity>` takes `error`, `warning` or `hint`. The default is `hint`, so every issue fails the run. With `--fail-on error`, warnings and hints are reported and the run passes. A file that cannot be read or does not parse fails the run at every threshold. The severity of a rule can be set in the config file, see [CONFIG.md](CONFIG.md#settings-of-a-rule).

Zwanzig has no separate code per cause: issues and usage errors already share 1, and a CI step fails on any non-zero status. A file that cannot be read or does not parse uses 1 for the same reason, because the run could not check it. To tell the causes apart, read the `json` output: `total` counts issues and `parse_failures` and `read_failures` list the files that the run could not check.

### Files and directories

```bash
# Single file
zwanzig path/to/file.zig

# Multiple files
zwanzig file1.zig file2.zig file3.zig

# Directory (recursively scans for .zig files)
zwanzig src/

# Mix of files and directories
zwanzig src/ tests/ main.zig

# Using --file flag (can be repeated)
zwanzig --file src --file tests

# A path that starts with '-': every argument after '--' is a path
zwanzig --do todo -- -generated.zig
```

### Flags

`zwanzig --help` lists the flags. A flag and its value are two arguments: `--do todo`, not `--do=todo`.

An argument that starts with `-` is a flag, except a lone `-` and the arguments after `--`. A flag that zwanzig does not know is a usage error: zwanzig prints the flag and the nearest known flag if there is one, exits with status 1 and analyzes no file. A flag without its value, or with a value that is not valid, is a usage error that names the flag and the value.

```
$ zwanzig --exclud vendor .
Error: unknown flag '--exclud'; did you mean '--exclude'?
Run 'zwanzig --help' for the list of flags. A path that starts with '-' goes after '--'.
```

### File discovery

Without arguments, zwanzig scans the current directory for `.zig` files. In each directory that it scans, at any depth, it skips the subdirectories with these names:

- `.zig-cache/` and `zig-cache/`: the local cache of Zig
- `zig-out/`: the build output
- `zig-pkg/`: the dependencies that Zig 0.16.0 and later fetch into the project
- `.zigmod/` and `.gyro/`: the directories of the zigmod and gyro package managers

All other directories are scanned, hidden ones too. A path that you name is always analyzed: `zwanzig zig-pkg/some-dependency` scans that dependency.

### Exclude paths

To keep other files out of a scan, such as vendored or generated code and work directories, give exclude patterns: `--exclude <pattern>` on the command line (repeatable) and the `exclude` key of the [config file](CONFIG.md). Both lists apply together.

```bash
zwanzig --exclude .tmp --exclude vendor .
zwanzig --exclude 'src/generated/**' --exclude '*.gen.zig' src/
```

```json
{
  "exclude": [".tmp", "vendor", "src/generated/"]
}
```

A pattern is matched against the files and directories that a scan finds. A directory that matches is not entered.

| Pattern | Matches |
|---|---|
| `vendor` | A name without `/`: each file or directory with this name, at any depth. |
| `src/generated` | A path with `/`: that file or directory only, relative to the base directory. |
| `/vendor`, `./vendor` | A leading `/` or `./`: the name in the base directory only. |
| `build/` | A trailing `/`: directories only. Without it, a pattern matches files and directories. |
| `*.gen.zig`, `v?` | `*` is any run of characters and `?` is one character, inside one name. They do not match `/`. |
| `test/**/data`, `**/data` | `**` as a whole path segment is any number of directories, also none. |
| `vendor/**` | `**` at the end is all that is in the directory. `vendor` itself does not match. |

The base directory of a path pattern is the current directory for `--exclude` and the directory of the config file for `exclude`. It is not the scanned path: `zwanzig --exclude src/generated src` and `zwanzig --exclude src/generated .` exclude the same directory. A path pattern never matches a file that is outside its base directory.

More rules:

- A path that you name is analyzed even when a pattern matches it, as with the ignored directories. A pattern that matches the named path or one of its parent directories does not apply inside that path: `zwanzig --exclude vendor vendor/zlib` and `zwanzig --exclude 'vendor/**' vendor/zlib` analyze all of `vendor/zlib`.
- Matching is case-sensitive and compares the paths as they are written; it does not resolve symbolic links.
- Write patterns with `/`. On Windows, `\` separates path segments too.
- An invalid pattern is an error and zwanzig exits with status 1: an empty pattern or path segment, a `.` segment other than a leading `./`, `..`, `**` next to other characters (`a**`), `[` or `]`, a leading `!`, and, except on Windows, `\`. There are no character classes, no negated patterns and no escape character.
- Zwanzig does not read `.gitignore` and does not skip hidden directories.

An excluded file is not analyzed. The project pass of [`unused-decl`](RULES.md#unused-decl) sees only the analyzed files, so it reports a public declaration whose only users are in excluded files.

## Using as a dependency

Add zwanzig to your project:

```bash
zig fetch --save https://github.com/forketyfork/zwanzig/archive/refs/tags/v0.23.0.tar.gz
```

Then wire a lint step in your `build.zig`:

```zig
const target = b.standardTargetOptions(.{});
const optimize = b.standardOptimizeOption(.{});

const zw = b.dependency("zwanzig", .{
    .target = target,
    .optimize = optimize,
});
const zw_exe = zw.artifact("zwanzig");

const run = b.addRunArtifact(zw_exe);
run.addArgs(&.{ "--format", "sarif", "src" });

const lint_step = b.step("lint", "Run zwanzig");
lint_step.dependOn(&run.step);
```

## Rule selection

With no config file and no `--do`/`--skip` flags, zwanzig runs all rules and checkers except `sentinel-alloc` (blocklisted by default). Config files or `--do`/`--skip` flags replace that default. Rule and checker names share the same namespace.

**Run only specific rules (allowlist):**

```bash
# Run only the empty-catch-engine checker
zwanzig --do empty-catch-engine file.zig

# Run multiple specific rules
zwanzig --do dupe-import --do unused-decl file.zig
```

**Skip specific rules (blocklist):**

```bash
# Run all rules except todo
zwanzig --skip todo file.zig

# Skip multiple rules
zwanzig --skip todo --skip unused-decl file.zig
```

`--do` and `--skip` are mutually exclusive.

A name that zwanzig does not know is a usage error: zwanzig prints the name, the nearest known name if there is one, and the list of known names, and exits with status 1.

```
$ zwanzig --do todo-comment src/
Error: unknown rule 'todo-comment' in --do; did you mean 'todo'?
Known rules: deinit-lifecycle, divide-by-zero-engine, ...
```

The default `sentinel-alloc` blocklist only applies when you don't pass a config file or `--do`/`--skip`. To enable it, provide a config file (even one without rule filters) or define your own allowlist/blocklist.

For persistent settings, see [docs/CONFIG.md](CONFIG.md).

## Target configuration

Specify a target platform with `--target`:

```bash
# Analyze for Linux x86_64
zwanzig --target x86_64-linux-gnu src/

# Analyze for macOS ARM64
zwanzig --target aarch64-macos src/

# Analyze for WebAssembly
zwanzig --target wasm32-wasi src/

# Analyze for freestanding (embedded/kernel)
zwanzig --target aarch64-freestanding src/
```

Without `--target`, the native host configuration is used.

## Parallel analysis

Zwanzig analyzes files in parallel (one worker per CPU core by default). Control the worker count with `--threads`:

```bash
zwanzig --threads 4 src/
```

## Incremental caching

Speed up repeated runs with `--cache`:

```bash
zwanzig --cache src/
```

Cache lives in `.zwanzig-cache/`, keyed by file content hash, target platform, zwanzig version, embedded Zig frontend version, type-info availability, and enabled rules. The cache invalidates automatically when any of these change.

The cache stores metadata (e.g., whether type info was loaded) and cached CFGs to speed up repeated runs, but it never skips analysis.

Add `.zwanzig-cache/` to `.gitignore`.

## Debug output

Enable debug logging at build time with `-Dlog-level`:

```bash
zig build run -Dlog-level=debug -- src/
```

Available log levels: `err`, `warn`, `info` (default), `debug`.

Debug output includes file discovery counts, rule counts, and analysis statistics.

## Output formats

See [docs/OUTPUT.md](OUTPUT.md) for text, JSON, and SARIF output examples.

## Inline suppressions

See [docs/SUPPRESSIONS.md](SUPPRESSIONS.md) for suppression comment formats.

## CI integration

See [docs/CI.md](CI.md) for GitHub Actions setup and SARIF upload.

## Examples

See the `examples/` directory for sample code demonstrating both violations and proper error handling patterns.

## Testing

Run the test suite:

```bash
zig build test
```
