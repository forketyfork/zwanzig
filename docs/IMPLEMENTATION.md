# Implementation details

Internal architecture and implementation of the Zwanzig static analyzer.

## Architecture

Zwanzig is a modular static analysis framework for Zig. The architecture has several components that work together to analyze source files and detect issues.

### Module layout

Larger subsystems are split into focused submodules with thin facades:

- `src/cli/` - CLI parsing (`args.zig`), config merge (`config_merge.zig`), default rule/checker registry (`registry.zig`), and the run loop (`run.zig`)
- `src/formatters/` - Output formatters (console text and SARIF)
- `src/cfg/` - CFG graph types, builder, and DOT output (facade: `src/cfg.zig`)
- `src/engine/` - Analysis engine internals (analysis, state, values, constraints, summaries, store) (facade: `src/engine.zig`)
- `src/semantic/` - Declared types and comptime-known values of expressions, also across files
- `src/types/` - Declaration index and type info read from the syntax tree (facade: `src/types.zig`)
- `src/lib.zig` - Public library exports for embedding

#### Zig frontend compatibility

Zwanzig supports the exact Zig 0.15.2, 0.16.0 and 0.17.1 toolchains. `src/compat.zig`
enforces that support boundary and selects the matching adapter at compile time.
The I/O adapter carries the application context through file discovery,
analysis, caching, formatting, and DOT output, while the executor and mutex
adapters preserve parallel-analysis behavior across the standard-library
concurrency APIs. The only part of the compiler frontend that zwanzig embeds is
the parser (`std.zig.Ast`); the differences between its releases are wrapped in
`src/compat.zig`. Zwanzig does not generate or read ZIR.

### Core components

#### Source parsing cache

The `Source` abstraction (`src/source.zig`) provides lazy, cached access to parsed Zig source code. Parsing happens once per file, even when multiple rules access the AST or tokens.

**Behavior:**
- Lazy parsing: AST and tokens are parsed when first requested
- Caching: Once parsed, results are cached for subsequent accesses
- Memory management: Cleanup via `deinit()`

**API:**
- `init(allocator, file_path, content)`: Creates a new Source instance
- `ast()`: Returns the cached AST, parsing if necessary
- `tokens()`: Returns the cached token list, parsing if necessary
- `getContent()`: Returns the raw source text
- `getFilePath()`: Returns the file path
- `locationMapper()`: Returns the cached location mapper for byte-to-line/column conversion
- `byteToLocation(byte_offset)`: Converts a byte offset to a `Location` (line, column)
- `byteRangeToSourceRange(start, end)`: Converts a byte range to a `SourceRange`
- `tokenLocation(token_index)`: Gets the location of a token by its index
- `deinit()`: Releases cached resources

**Usage Pattern:**
```zig
var source = Source.init(allocator, file_path, content);
defer source.deinit();

// First call parses and caches
const ast1 = try source.ast();

// Second call returns cached result (no re-parsing)
const ast2 = try source.ast();

// Same for tokens
const tokens = try source.tokens();
```

#### AST traversal and parent maps

`src/ast_walk.zig` owns every traversal that is not specific to one rule. `walkChildren` lists the child edges of each node kind once; `walk` and the parent map are built on it. A rule that needs "which function, block or `if` contains this node" asks a parent map instead of walking the tree on its own.

- `fillParentMap(tree, root, map)` records the parents below one root, without entering container declarations. Checkers use it to scan one function and nothing outside it.
- `buildParentMap(allocator, tree)` covers the whole file, including declarations nested in containers and function bodies, and links container members to their container. The analysis engine and `sentinel-alloc` use it.

A node kind that `walkChildren` does not know is invisible to all of them, so a new syntax form is added there and nowhere else.

A parent map says where a node is, not whether the code runs. Checkers that report on run-time behavior skip nodes for which `isInsideTypeOfOperand` is true, because `@TypeOf` does not evaluate its operand.

#### Name bindings

`Bindings` (`src/bindings.zig`) answers "which declaration does this identifier refer to" for a whole file. `Source.bindings()` builds it once, on the first request, and every rule and checker that runs on the file shares the result.

It is one pass over the syntax tree with a scope chain. The pass records every declaration (container member, local, parameter, capture), the scope it belongs to, and, for each identifier expression, the declaration it resolves to. The scoping follows the language:

- The members of a container, the file included, are visible in the whole container, before and after their declaration.
- A local is visible from the end of its declaration to the end of its block. A destructuring declaration reads its value first and then declares its names.
- A parameter is visible in the types of the later parameters, in the return type and in the body.
- A capture (`if`, `while`, `for`, switch case, `catch`, `errdefer`) is visible in its branch; the payload of a `while` also in the continue expression.
- A nested function or container sees the names of the scopes around it, so a use of an outer `comptime` parameter inside a returned `struct` resolves to that parameter.

A rule asks instead of scanning:

```zig
const bindings = try src.bindings();

// What does this identifier expression refer to?
if (bindings.resolve(identifier_node)) |id| {
    const decl = bindings.decl(id); // kind, name_token, node, scope
}

// Is a declaration referenced at all?
if (bindings.useCount(id) == 0) { ... }

// Which declaration of the same name does this one hide?
if (bindings.outerDecl(id)) |hidden| { ... }
```

Declarations are numbered `0..declCount()`, so a rule that reports on declarations loops over them and filters by `Decl.kind`.

Design decisions:

- **One resolver for the file, not one per function.** A per-function resolver cannot see what a nested function captures and repeats the scan of the root declarations for every function. Every binder that a rule kept for itself knew a different subset of the language, and a new construct had to be taught to each of them.
- **Syntactic.** A field access (`S.member`, `self.field`) is not a name lookup and is not resolved; neither is a name that comes from another file. An identifier with no declaration in the file, such as a primitive type, resolves to null.
- **Complete traversal.** Expressions that the resolver has no scoping rule for are walked with `ast_walk.walkChildren`, so a node kind added there is covered here too.

A new binding construct is taught to `Bindings` and to nothing else.

Every rule, every checker and the analysis engine resolve names through `Bindings`; the engine's `VarId` of a variable is the name token of its declaration.

#### Declared types and comptime-known values

`src/semantic/` answers the next questions about an expression: what type its declarations give it, and whether its value is known at compile time. `Source.semantics()` builds the layer once per file, and rules and checkers share it. A language construct is taught to this layer, not to a checker.

- `types.zig`: `Expr` is an expression together with the file it is written in. `declaredType()` follows annotations, fields, return types, elements, `try`, `orelse` and `.?`; `container()` and `shape()` say what a type expression denotes; `isStdPath()` recognizes a declaration of the standard library through aliases.
- `views.zig`: the standard library functions whose result points into an argument, and the shape of that result.
- `std_models.zig`: what the allocators and containers of the standard library do with their arguments: which argument the result of a call holds, and in which field.
- `origins.zig`: where the memory lives that the pointers in a value point to, per variable and struct field.
- `returned_params.zig`: which parameters a function returns, read from its body: the parameter itself or what a field of it holds, and the field of the result that it is in.
- `comptime_known.zig`: `ComptimeKnown` classifies values and storage from the point of view of one function: `mentionsRuntimeValue()`, `isConstLocal()`, `isComptimeLocal()`.
- `project.zig`: `Project` is the set of analyzed files. It lets `@import("x.zig")` lead from one file to another.

Design decisions:

- **A type is the expression that spells it.** There is no separate type model. Because `Expr` carries its file, an answer from another file needs no special case: a caller must read an `Expr` through its own `file`, not through the tree it started from.
- **Unknown is an answer.** A question returns null when the declarations do not tell. Null never means "no".
- **No evaluation.** A type that a generic function computes stays unknown.
- **Only imports by path are followed**, and only to files that are part of the run. The file behind a module name is set by the build script; a guess by file name could give a wrong type. The project pass of `unused-decl` does accept such a guess, because there a wrong match only hides a report.
- **A function without a visible body returns nothing known.** Taking the result of every call with `&local` among its arguments for a view of the local was tried: in the standard libraries of Zig 0.15.2, 0.16.0 and 0.17.1 each such report was wrong.
- **An allocator has two origins.** `arena.allocator()` points to `arena`, but the memory that it hands out lies where the memory of its child allocator does. The second origin is a pseudo-field of the value, so it follows an allocator through assignments, struct fields and calls without special cases. It never stands in for the first one or the reverse: when it is missing, it is unknown.
- **A name is not a memory.** An expression with the name `allocator` counts as an allocator, but its name does not tell where its memory lies.
- **Files load on demand.** A file is parsed for the project when an import first reaches it, under a lock of its own, because files are analyzed in parallel. The same source file can then have two `File` values, so containers are compared with `Container.eql`, not by pointer.
- **A read error is not silent.** The types of the file are unknown to the checks, and the run fails with the error.

What stays in `stack-escape-engine` is the escape analysis: how origins flow through a function and which of them leave it.

`TypeContext` and its `TypeInfo` answer older, name-based questions for the other checkers and do not use this layer.

#### Analyzer

The `Analyzer` (`src/analyzer.zig`) coordinates the analysis process:

1. Reads source files from disk
2. Creates a `Source` instance with parsed content
3. Runs all registered checkers and rules against the source (checkers first)
4. Collects and reports diagnostics

Each file is parsed once and the `Source` object is shared across all rules and checkers. The analyzer applies the configured rule filter and builds a `CheckerContext` (build metadata, type info, analysis limits/stats, config, dump directories) for checker execution.

#### Rule interface (legacy)

The `Rule` interface (`src/rule.zig`) defines the contract for legacy analysis rules:

```zig
pub const Rule = struct {
    name: []const u8,
    default_severity: Severity = .err,
    checkFn: *const fn (
        source: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
    ) RuleError!void,
};
```

Rules receive a `Source` pointer, allowing them to:
- Access raw source text via `getContent()`
- Parse and traverse the AST via `ast()`
- Examine tokens via `tokens()`
- Avoid redundant parsing when multiple rules access the same representations

#### Checker interface

The `Checker` interface (`src/checker.zig`) is the extensible API for analysis passes. It uses a hook-based architecture that supports multiple analysis stages (AST, CFG, IR).

```zig
pub const Checker = struct {
    name: []const u8,
    default_severity: Severity = .err,
    checkAstFn: ?*const fn (
        source: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        context: CheckerContext,
    ) CheckerError!void = null,

    pub fn checkAst(...) CheckerError!void { ... }
    pub fn hasHooks(self: *const Checker) bool { ... }
};
```

**Behavior:**
- Hook-based design: Checkers implement specific hooks (currently `checkAstFn`) rather than a single check function
- Multiple analysis stages: Future versions will add CFG and IR hooks for control-flow and dataflow analysis
- Backward compatibility: `CheckerManagerWithRules` supports both new checkers and legacy rules
- Context-aware analysis: `CheckerContext` exposes build metadata, type information, analysis limits/stats, config, and visualization outputs

#### CheckerManager

The `CheckerManager` (`src/checker.zig`) handles checker registration and coordinates running checks:

```zig
pub const CheckerManager = struct {
    pub fn init(allocator: std.mem.Allocator) CheckerManager { ... }
    pub fn deinit(self: *CheckerManager) void { ... }
    pub fn registerChecker(self: *CheckerManager, checker: *const Checker) !void { ... }
    pub fn runAstChecks(self: *const CheckerManager, source: *Source, diagnostics: *std.ArrayList(Diagnostic), filter_fn: ?*const fn ([]const u8) bool, context: CheckerContext) CheckerError!void { ... }
};
```

#### CheckerManagerWithRules

For backward compatibility, `CheckerManagerWithRules` supports both checkers and legacy rules. Checkers run first, then adapted rules.

```zig
pub const CheckerManagerWithRules = struct {
    pub fn registerChecker(self: *CheckerManagerWithRules, checker: *const Checker) !void { ... }
    pub fn registerRule(self: *CheckerManagerWithRules, rule: *const Rule) !void { ... }
    pub fn runAstChecks(...) CheckerError!void { ... }
};
```

**Usage:**
```zig
var manager = CheckerManagerWithRules.init(allocator);
defer manager.deinit();

// Register a new-style checker
try manager.registerChecker(&MyChecker.checker);

// Register a legacy rule
try manager.registerRule(&MyRule.rule);

// Run all checks
const context = CheckerContext{ .build_metadata = null };
try manager.runAstChecks(&source, &diagnostics, null, context);
```

#### Diagnostics

Diagnostics represent issues found by rules and checkers. Each includes:
- File path
- Source range (start and end locations)
- Rule ID
- Severity (`hint`, `warning`, or `err`)
- Message

The `Diagnostic` type (`src/diagnostic.zig`) provides:
- `Severity` enum with `hint`, `warning`, and `err` levels
- `Location` struct for line/column positions (1-based)
- `SourceRange` struct for start/end location pairs
- `LocationMapper` for converting byte offsets to line/column positions

**Message ownership:**

Diagnostics own their message strings. When creating via `Diagnostic.init()` or `Diagnostic.initAtLocation()`, the message is duplicated. `Analyzer.deinit()` frees all diagnostic messages. Rules and checkers should never manually free diagnostic messages.

**Output formats:**

The analyzer supports multiple output formats via `Analyzer.OutputFormat`:

- **Text format**: Human-readable output with one diagnostic per line
  ```
  file.zig:10:5: error: [<rule>] Message
  ```

- **JSON format**: Machine-readable structured output for tool integration
  ```json
  {
    "diagnostics": [
      {
        "file": "file.zig",
        "rule": "<rule>",
        "severity": "error",
        "message": "Message",
        "location": {
          "start": {"line": 10, "column": 5},
          "end": {"line": 10, "column": 20}
        }
      }
    ],
    "total": 1
  }
  ```

- **SARIF format**: Code scanning format for GitHub and other tooling (SARIF 2.1.0)

The `--format` CLI flag controls output format (defaults to text). Formatter implementations are in `src/formatters/` (`console.zig`, `sarif.zig`).

## Parsing strategy

Zwanzig uses Zig's standard library parser (`std.zig.Ast.parse`). Parsing happens lazily:

1. `analyzeFile()` reads the file content
2. A `Source` object is created but no parsing occurs yet
3. When a checker or rule calls `source.ast()` or `source.tokens()`, parsing happens
4. The parsed AST is cached in the `Source` object
5. Subsequent calls return the cached result
6. `source.deinit()` releases the cached AST

This avoids parsing if no rule needs the AST and avoids redundant parsing when multiple rules need it.

### Parse failures and frontend mismatch

The embedded parser accepts the syntax of one Zig release, so a project written for another release can fail to parse or be analyzed with the wrong assumptions. Explicit signals make this and other incomplete runs visible; they go to stderr, so `json` and `sarif` output on stdout stay machine-readable:

- **Files that do not parse.** `Analyzer.analyzeFileResultWithScratchAllocator` always parses the file (the type information needs the tree anyway) and records the first syntax error as a `ParseFailure` (`src/parse_failure.zig`) in the `AnalysisResult`. `Analyzer.mergeResult` collects them, and `runChecksOnSource` runs only the rules with `needs_syntax_tree = false` on the file. These read the text or the tokens (`todo`, `dupe-import`, `unknown-suppression`). The tree of such a file has no nodes (see the next item), so there is nothing to check for any other rule. The CLI prints the list after the results with `file:line:column` and the parser's message, cut after 20 files with a count of the rest. The text format then prints `No issues found in the files that parse.` instead of `No issues found.` The run exits with 1 when a finding has at least the `--fail-on` severity or a file does not parse (`Analyzer.hasFailures`). The `json` output has a `parse_failures` array, and the SARIF run has an unsuccessful `invocations` entry with a `toolExecutionNotification` of level `error` per file.
- **Code that the analysis cannot walk.** `src/syntax.zig` parses every analyzed file. After a syntax error, the tree of the Zig parser lacks parts that `std.zig.Ast` relies on, so a call such as `lastToken` can panic. `syntax.parse` therefore gives a tree with the tokens and without nodes for such a file. It does the same for code that nests more than `syntax.max_depth` levels deep. The parser and about 40 functions of the analysis recurse on the tree, and a limit in one place protects all of them, also new ones. The depth of the tree is measured with an explicit stack. The parser recurses too, so the tokens are counted before it runs; that count must never be too low, and it may be too high only in unusual code. Use `compat.parseAst` only in tests.
- **The stack for the limit.** `compat.analysis_stack_size` is the size that the limit needs. The threads that analyze files have it, and the program itself runs on such a thread. A program that uses `src/lib.zig` must start the analysis with `compat.runOnAnalysisStack`, or deep code can overflow its own stack.
- **Files that cannot be read.** One bad file must not lose the results of the others. Every pass reads sources with `readSource` (`src/read_failure.zig`) and adds an error that is about the file to the `ReadFailures` of the `Analyzer`; an error such as the lack of memory still ends the run. File discovery does the same for a path that does not exist and for a directory that it cannot scan. The CLI, `json` and `sarif` report the list next to the parse failures.
- **Frontend mismatch.** `src/zig_version_check.zig` reads `.minimum_zig_version` from the `build.zig.zon` that governs each discovered file (the one in its directory or the nearest one above it, up to 16 levels; each directory is looked up once), before the analysis starts. A nested project is checked against its own manifest. More than five mismatching manifests are summarized. When the minor version differs from the embedded frontend, one warning per distinct version names both versions and the release archive built with the matching frontend. The root field is found with `std.zig.Tokenizer`, because the std ZON parser has a different API in each supported Zig release.

## Parallel analysis

File-level analysis runs in parallel by default. The `--threads` flag controls thread pool size. Each worker uses a per-task arena allocator to reduce contention, and diagnostics are merged and sorted for deterministic output.

## Adding checkers

Implement analysis passes using the `Checker` interface.

### Creating a checker

1. Create a file in `src/checkers/` (e.g., `my_checker.zig`)
2. Define a checker constant of type `Checker`
3. Implement the hook functions you need

Example:
```zig
const std = @import("std");
const checker_mod = @import("../checker.zig");
const Checker = checker_mod.Checker;
const CheckerError = checker_mod.CheckerError;
const Diagnostic = checker_mod.Diagnostic;
const Source = @import("../source.zig").Source;

pub const MyChecker = struct {
    pub const checker: Checker = .{
        .name = "my-checker",
        .default_severity = .warning,
        .checkAstFn = checkAst,
    };

    fn checkAst(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        context: checker_mod.CheckerContext,
    ) CheckerError!void {
        _ = context;
        const tree = try src.ast();

        // Analyze the AST...

        // Report issues
        try diagnostics.append(allocator, Diagnostic.initAtLocation(
            allocator,
            src.getFilePath(),
            "my-checker",
            .warning,
            "Issue description",
            line,
            column,
        ));
    }
};
```

4. Register the checker in `src/cli/registry.zig` (for the CLI):
```zig
try analyzer.registerChecker(&MyChecker.checker);
```

### Legacy rules (backward compatibility)

Rules using the `Rule` interface continue to work via `CheckerManagerWithRules`.

To add a legacy rule:

1. Create a file in `src/rules/` (e.g., `my_rule.zig`)
2. Define a struct with a `rule` constant of type `Rule`
3. Implement the check function with signature:
   ```zig
   fn check(
       source: *Source,
       allocator: std.mem.Allocator,
       diagnostics: *std.ArrayList(Diagnostic),
   ) RuleError!void
   ```
4. Register the rule in `src/cli/registry.zig` (for the CLI)

Example:
```zig
const Diagnostic = @import("../rule.zig").Diagnostic;
const Severity = @import("../rule.zig").Severity;

pub const MyRule = struct {
    pub const rule: Rule = Rule{
        .name = "my-rule",
        .default_severity = .warning,
        .checkFn = check,
    };

    fn check(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
    ) RuleError!void {
        // Access the AST
        const ast = try src.ast();

        // Traverse nodes and detect issues
        // ...

        // Report diagnostics with location
        try diagnostics.append(allocator, Diagnostic.initAtLocation(
            allocator,
            src.getFilePath(),
            "my-rule",
            .warning,
            "Issue description",
            line,
            column,
        ));

        // Or with a source range for better highlighting
        const range = try src.byteRangeToSourceRange(start_byte, end_byte);
        try diagnostics.append(allocator, Diagnostic.init(
            allocator,
            src.getFilePath(),
            "my-rule",
            .warning,
            "Issue description",
            range,
        ));
    }
};
```

## AST-based rule implementation

Rules use AST traversal to analyze code structure. Benefits over text-based scanning:

1. **Accuracy**: AST nodes precisely represent language constructs, avoiding false positives from string matching
2. **Context awareness**: The AST provides structural context (e.g., distinguishing a `catch` keyword in a comment vs actual code)
3. **Token information**: Access to token positions enables accurate source location reporting

### Example: empty-catch rule

The `empty-catch` rule demonstrates AST-based analysis:

```zig
fn check(src: *Source, allocator: std.mem.Allocator, diagnostics: *std.ArrayList(Diagnostic)) RuleError!void {
    const tree = try src.ast();
    const tags = tree.nodes.items(.tag);

    for (tags, 0..) |tag, node_idx| {
        if (tag == .@"catch") {
            // Found a catch expression - check if body is empty
            if (hasEmptyCatchBody(tree, node_idx)) {
                // Report diagnostic with accurate source range
                const main_token = tree.nodes.items(.main_token)[node_idx];
                const catch_start = tree.tokens.items(.start)[main_token];
                const range = try src.byteRangeToSourceRange(catch_start, catch_start + 5);

                try diagnostics.append(allocator, Diagnostic.init(...));
            }
        }
    }
}
```

The rule:
1. Iterates through AST nodes looking for `.@"catch"` tags
2. For each catch node, examines the following tokens to determine if the block is empty
3. Uses token positions to compute accurate source ranges for diagnostics

### Example: dupe-import rule

The `dupe-import` rule uses token-based analysis to detect duplicate imports:

```zig
fn check(src: *Source, allocator: std.mem.Allocator, diagnostics: *std.ArrayList(Diagnostic)) RuleError!void {
    const tree = try src.ast();
    const token_tags = tree.tokens.items(.tag);
    const token_starts = tree.tokens.items(.start);

    var seen_imports = std.StringHashMap(ImportInfo).init(allocator);
    defer seen_imports.deinit();

    var i: usize = 0;
    while (i < token_tags.len) : (i += 1) {
        if (token_tags[i] == .builtin) {
            // Check if this is @import followed by ("...")
            if (isImportPattern(token_tags, i)) {
                const import_path = getStringLiteralContent(...);
                if (seen_imports.get(import_path)) |first_import| {
                    // Report duplicate
                    try diagnostics.append(allocator, Diagnostic.init(...));
                } else {
                    try seen_imports.put(import_path, ...);
                }
            }
        }
    }
}
```

The rule:
1. Scans tokens looking for builtin identifiers (`@import`)
2. Checks for the pattern `@import("...")` by examining following tokens
3. Tracks seen import paths in a hash map
4. Reports duplicates with reference to the first occurrence

### Example: unused-decl rule

The `unused-decl` rule loops over the declarations of `Bindings` and reports each private container member that has no use. A use is one of:

1. An identifier that resolves to the declaration (`Bindings.useCount()`). A field name of an enum or a union is not an identifier expression, so it is not a use.
2. A member access `base.name`. When the type of `base` is known, the access counts only for the container of that type. When it is not known, it counts if the file is used as a struct, because `base` may be an instance of it.
3. A decl literal `.name`, when the declaration is, or returns, an instance of the container that holds it.

The rule collects the member accesses and literals of the file once, by name, so its cost does not grow with the number of declarations times the size of the file.

### Project-wide unused-decl pass

The project pass (`src/project_unused_decl.zig`) reports each public root declaration that no analyzed code references. A file that a `build.zig` names as a root source file, and each file that such a file re-exports, is public API, so its declarations are not candidates.

The pass must stay about linear in the size of the analyzed code, in time and in memory. A project of some thousand files has tens of thousands of candidate declarations, so nothing in the pass may run per (declaration, file) pair or compare a path with every file:

- The pass uses the files of the `Project` (`src/semantic/project.zig`), which parses each file once and keeps its name bindings. It has the files that the analysis of single files already loaded for their imports.
- `ReferenceScanner` reads each file once. For each identifier, field access and typed variable with a literal (`const list: List = .init(gpa);`) it marks the declarations that the node may name. `DeclTable` finds these by file and name.
- `Receivers` (`src/semantic/members.zig`) answers which containers the receiver of an access can be, and whether these are all. It asks the semantic layer, which knows the scopes, and it adds what a caller must not use for the type of a value: each arm of a conditional, and the files that a package name can mean.
- A reference counts for every declaration with the name when its receivers are not all known, or when none of them has the member. The same is true for a literal without a known type, for each declaration that can be a decl literal. A resolver that finds one type by name alone must not answer here: it can find the type of another value, and `deinit` or `close` exists in both.
- `FileLookup` (`src/analysis/import_resolver.zig`) finds the files that a path or an import string may name with hash lookups: by the absolute path, and by the file stem for a package name. An import path is resolved against the directory of the importing file, and relative paths start at the current directory. Symbolic links are not followed.
- `types.File` has an index of the members of its containers and one of the containers by position. A file of generated bindings can have tens of thousands of declarations, so a loop over the members for each access is too slow.
- The references of a file that does not parse are not known. Its declarations are not candidates, and every word in its text counts as a use of each declaration with that name. When it is the root of a package, every file that it imports is public API.
- A declaration that becomes used goes to a worklist, and its public surface is scanned once for the declarations of its file that it names.

New lookups in the pass should find files and declarations by key instead of by a loop over all of them.

The pass keeps the source, the syntax tree and the bindings of every analyzed file until it ends, because a reference in one file resolves through the declarations of others. Its peak memory is therefore several times the size of the sources (about 6.5 times on a corpus of 6,700 files).

To measure the pass, run a `ReleaseFast` build with `--do unused-decl` on file sets of several sizes, for example the standard library plus checkouts of large Zig projects, and compare the time and the peak memory per megabyte of source. `scripts/corpus-diff.sh` shows whether a change keeps the diagnostics.

The conservative approach avoids false positives by ignoring `pub` declarations (may be used externally), underscore-prefixed names (explicit opt-out), and special names like `main` and `panic` (entry points).

### Example: unreachable-code rule (CFG-based)

The `unreachable-code` rule uses the analysis engine to detect unreachable code:

```zig
fn check(src: *Source, allocator: std.mem.Allocator, diagnostics: *std.ArrayList(Diagnostic)) RuleError!void {
    const tree = try src.ast();
    var builder = CfgBuilder.init(allocator);

    for (function_nodes) |fn_node| {
        // Build CFG for the function
        var cfg_opt = try builder.buildFromFn(src, fn_node);
        if (cfg_opt) |*cfg| {
            defer cfg.deinit();

            // Run the analysis engine
            var engine = AnalysisEngine.init(allocator, cfg);
            defer engine.deinit();
            try engine.run();

            const graph = engine.getGraph();

            // Check each CFG node to see if it's reachable
            for (cfg.nodes.items) |cfg_node| {
                var has_incoming_feasible_edge = false;
                for (graph.nodes.items) |exploded_node| {
                    if (exploded_node.point.node_index == cfg_node_idx) {
                        has_incoming_feasible_edge = true;
                        break;
                    }
                }

                // If no exploded nodes reach this CFG node, it's unreachable
                if (!has_incoming_feasible_edge) {
                    try diagnostics.append(allocator, Diagnostic.init(...));
                }
            }
        }
    }
}
```

The rule:
1. Builds a CFG for each function in the source file
2. Runs the analysis engine to build the exploded graph
3. Checks if any exploded nodes reach each CFG node
4. Reports CFG nodes that have no incoming feasible paths as unreachable

Handles unconditional returns, fully-terminating branches, and path-sensitive pruning.

### Example: empty-defer and empty-errdefer rules

These rules detect empty defer/errdefer blocks using AST analysis:

```zig
fn check(src: *Source, allocator: std.mem.Allocator, diagnostics: *std.ArrayList(Diagnostic)) RuleError!void {
    const tree = try src.ast();
    const tags = tree.nodes.items(.tag);
    const data = tree.nodes.items(.data);

    for (tags, 0..) |tag, i| {
        if (tag == .@"defer") {  // or .@"errdefer"
            const defer_body_opt = data[i].opt_node;
            if (defer_body_opt.unwrap()) |defer_body_node| {
                const body_tag = tags[defer_body_idx];

                var is_empty = false;
                switch (body_tag) {
                    .block, .block_semicolon => {
                        const extra = data[defer_body_idx].extra_range;
                        is_empty = (extra.end <= extra.start);
                    },
                    .block_two, .block_two_semicolon => {
                        const opt_nodes = data[defer_body_idx].opt_node_and_opt_node;
                        is_empty = (opt_nodes[0].unwrap() == null and opt_nodes[1].unwrap() == null);
                    },
                    else => {},
                }

                if (is_empty) {
                    try diagnostics.append(allocator, Diagnostic.init(...));
                }
            }
        }
    }
}
```

The rules:
1. Scan AST nodes for `defer` or `errdefer` tags
2. Extract the defer body from the AST node data
3. Check if the body is an empty block by examining the block structure
4. Report empty blocks as diagnostics

## Intermediate Representation (IR)

Zwanzig uses a minimal IR to bridge AST nodes and control-flow analysis, capturing the structure needed for dataflow analysis.

### IR node types

The IR (`src/ir.zig`) defines:

| Tag | Description |
|-----|-------------|
| `fn_entry` | Function entry point |
| `fn_exit` | Function exit point (normal return path) |
| `ret` | Return statement |
| `var_decl` | Variable declaration (const/var) |
| `assign` | Assignment expression |
| `call` | Function call expression |
| `block` | Block of statements |
| `expr` | Generic expression |
| `nop` | No-op placeholder for control flow merge points |
| `branch` | Branch condition evaluation (if/else) |
| `loop_header` | While/for loop header (condition evaluation) |
| `loop_body` | Loop body entry point |
| `defer_stmt` | `defer` statement, where it is written |
| `errdefer_stmt` | `errdefer` statement, where it is written |
| `try_expr` | Try expression - propagates errors to caller |
| `catch_expr` | Catch expression - handles errors locally |

### IR node structure

Each `IrNode` contains:
- `tag`: The kind of IR node (`IrTag`)
- `ast_node`: Optional index of the corresponding AST node
- `source_range`: Optional source location for diagnostics

```zig
pub const IrNode = struct {
    tag: IrTag,
    ast_node: ?u32,
    source_range: ?SourceRange,
};
```

## Control Flow Graph (CFG)

The CFG (`src/cfg.zig`) represents control flow within a function. It maps IR nodes to their control flow relationships. The facade in `src/cfg.zig` re-exports from `src/cfg/` (`graph.zig`, `builder.zig`, `dot.zig`).

### CFG structure

A CFG has:
- `nodes`: List of `CfgNode` entries, each containing an IR node
- `edges`: List of `CfgEdge` entries connecting nodes
- `entry`: Index of the function entry node
- `exit`: Index of the function exit node

### Edge types

| Kind | Description |
|------|-------------|
| `normal` | Sequential control flow |
| `jump` | Unconditional jump (e.g., from return to exit) |
| `branch_true` | Edge taken when branch condition is true |
| `branch_false` | Edge taken when branch condition is false |
| `loop_back` | Loop back-edge (from loop body back to condition) |
| `loop_exit` | Loop exit edge (when condition is false) |
| `errdefer_edge` | From a `return` to the way out that also runs the `errdefer` statements: taken with an error |
| `try_error` | Error path from try expression (propagates to caller) |
| `try_success` | Success path from try expression (continues normally) |
| `catch_error` | Error path into catch handler |
| `catch_success` | Success path from catch (value unwrapped) |

### CFG builder

The `CfgBuilder` constructs CFGs from Zig AST function declarations. The code that adds the nodes is in `src/cfg/builder/`: `flow.zig` for statements, blocks and expressions, and one file each for conditionals, loops, `switch` and errors.

The builder walks the code with a cursor: the node that control has reached and the kind of the edge that the next node gets. Each function returns the new cursor, or null when control does not get past the code. The statements behind such code have no nodes.

A node stands for a statement. An expression gets nodes of its own only where control can leave it, or where a part that does not always run has statements: `try`, `catch`, `x orelse return`, `a and try b()`, an `if` or a `switch` with such a branch, a labeled block, a loop. These nodes come before the node of the statement, because the statement takes effect last. `x orelse 0` stays a part of its statement.

`break` and `continue` find their target in a stack of the constructs around the code: loops, labeled blocks and labeled switches. A `comptime` block is one node with the edges of the jumps out of it, because its statements have no run-time state. Code that never returns has no edge out: `unreachable`, `@panic`, and a call of a function that is declared `noreturn` or known to be in the standard library (`Expr.isNoReturnCall` in `src/semantic/types.zig`).

**Usage:**
```zig
var builder = CfgBuilder.init(allocator);
const tree = try source.ast();
const root_decls = tree.rootDecls();

for (root_decls) |decl| {
    if (try builder.buildFromFn(&source, decl)) |*cfg| {
        defer cfg.deinit();
        // Analyze the CFG...
    }
}
```

### From an expression to its node

A checker that looks at an expression, such as an unwrap or a division, takes the states from the node whose code evaluates it. `Cfg.nodeOf` finds this node through the parents of the expression. It returns null for an expression without run-time state: code that control does not reach, and code in a `comptime` block. Such an expression cannot fail at run time, so the checkers skip it. The states before the node count, because an expression runs before its statement takes effect.

### CFG traversal

The CFG provides methods for traversing the graph:

```zig
// Get all successor node indices
var succs: std.ArrayList(u32) = .empty;
try cfg.getSuccessors(allocator, node_index, &succs);

// Get all predecessor node indices
var preds: std.ArrayList(u32) = .empty;
try cfg.getPredecessors(allocator, node_index, &preds);
```

### Source location mapping

CFG nodes maintain source range information for diagnostic reporting:

```zig
if (cfg.getNode(index)) |node| {
    if (node.ir_node.source_range) |range| {
        // range.start.line, range.start.column
        // range.end.line, range.end.column
    }
}
```

### Branching CFG

The CFG builder supports `if` and `if-else` constructs:

1. **Branch nodes**: An `if` creates a `branch` IR node for the condition evaluation
2. **True/false edges**: Edges to the then-block are `branch_true`, edges to else-block (or merge point) are `branch_false`
3. **Merge points**: A `nop` node after the if/else is where control flow reconverges
4. **Terminating branches**: If both branches terminate, the merge point is not connected (unreachable code)

**Example CFG for if-else:**
```
fn_entry
    │
    ▼
  branch ─────┐
    │         │
    │ true    │ false
    ▼         ▼
 then_body  else_body
    │         │
    ▼         ▼
   nop ◄──────┘
    │
    ▼
  fn_exit
```

### Loop CFG

The CFG builder supports `while` and `for` loops with back-edges:

1. **Loop header**: A `loop_header` node represents the condition evaluation
2. **Loop body**: A `loop_body` node marks entry into the body
3. **Back-edges**: After the body and the continue expression, a `loop_back` edge connects back to the header. When the condition has nodes of its own, as in `while (try it.next())`, the edge goes to the first of them
4. **Exit edge**: A `loop_exit` edge from the header leads to the `else`, or to the code after the loop. `while (true)` has none
5. **Termination handling**: If the body terminates (e.g., with return), no back-edge is created
6. **Condition**: The header of a `while` holds the condition as its first operand, which is true on the edge to the body, and as its second operand, which is false on the `loop_exit` edge
7. **`break`**: A `jump` edge leads to the code after the loop, past the `else`
8. **`continue`**: A `jump` edge leads to the continue expression, or a `loop_back` edge to the header when there is none

**Example CFG for while loop:**
```
fn_entry
    │
    ▼
loop_header ◄────┐
    │            │
    │ true       │ loop_back
    ▼            │
loop_body ───────┘
    │
    │ loop_exit
    ▼
   nop
    │
    ▼
  fn_exit
```

### Defer/errdefer CFG

A deferred statement runs where control leaves its block, so that is where its nodes are:

1. **The statement itself** has a `defer_stmt` or an `errdefer_stmt` node where it is written. This node only says that the statement is armed from here on.
2. **The body** has nodes on each way out of the block: at the end of the block, and on the way of a `break`, a `continue`, a `return` and the error of a `try` that leave it. The bodies run in the reverse order of the statements. A statement that control has not reached at the jump does not run.
3. **An `errdefer`** runs only on the ways out with an error: the error path of a `try`, and the `errdefer_edge` of a `return`. A `return` gets this second edge when an `errdefer` is armed; its `jump` edge is the way out without an error. The engine takes one of them. When it does not know if the value is an error, it takes the `jump` edge, and the state of the resources that an `errdefer` releases is unknown from there on.
4. **Copies**: The same body can have nodes on several ways out. They have the flag `is_deferred`. Ways out that lead to the same place share one copy, so nested blocks with many exits do not multiply the nodes. Deferred code inside deferred code has one copy for all ways out from the second level on; otherwise each level would double the graph. The price is that such a copy can be left on a way that does not belong to the one by which it was entered. A checker that goes from an expression to its node (`Cfg.nodeOf`) gets the first copy; `Cfg.hasSameCode` tells whether another node is a copy of it.

**Example:** `{ defer a(); try b(); c(); }`
```
defer_stmt
    │
    ▼
try_expr (b) ───────────┐
    │                   │
    │ try_success       │ try_error
    ▼                   ▼
call (c)          call (a), copy
    │                   │
    ▼                   ▼
call (a)             fn_exit
    │
    ▼
code after the block
```

### Try/catch CFG (error flow)

The CFG builder models Zig's error handling constructs (`try` and `catch`):

#### Try expressions

A `try` expression evaluates an error union and either unwraps the success value or propagates the error:

1. **Try node**: A `try_expr` node represents the error-checking point
2. **Error path**: A `try_error` edge connects to `fn_exit` (error propagation)
3. **Success path**: A `try_success` edge connects to the next statement

**Example CFG for try:**
```
fn_entry
    │
    ▼
try_expr ──────┐
    │          │
    │ success  │ error
    ▼          ▼
var_decl    fn_exit
    │
    ▼
  fn_exit
```

#### Catch expressions

A `catch` expression handles errors locally with a fallback value or handler block:

1. **Catch node**: A `catch_expr` node represents the error-handling point
2. **Success path**: A `catch_success` edge connects to the merge point (value unwrapped)
3. **Error path**: A `catch_error` edge connects to the handler, then to the merge point

**Example CFG for catch with handler:**
```
fn_entry
    │
    ▼
catch_expr ─────────┐
    │               │
    │ success       │ error
    │               ▼
    │           handler_body
    │               │
    ▼               │
   nop ◄────────────┘
    │
    ▼
  fn_exit
```

#### Try in variable declarations

When `try` appears in a variable declaration's initializer (e.g., `const x = try foo();`), the CFG models both paths:

```
fn_entry
    │
    ▼
try_expr ──────┐
    │          │
    │ success  │ error
    ▼          ▼
var_decl    fn_exit
    │
    ▼
  ...
```

#### Catch in variable declarations

`catch` in a variable declaration creates branching for error handling:

```
fn_entry
    │
    ▼
catch_expr ─────────┐
    │               │
    │ success       │ error
    │               ▼
    │            handler
    │               │
    ▼               │
var_decl ◄──────────┘
    │
    ▼
  ...
```

## Type information

Zwanzig reads type information from the syntax tree. It does not run the compiler's semantic analysis (Sema), and it does not generate or read ZIR: ZIR is the compiler's untyped intermediate representation, so it holds no resolved types either. The types that zwanzig knows are therefore the ones the source text states:

- the type annotation of a declaration (`const x: u32 = ...`, `fn f() !void`)
- the shape of an initializer (`struct { ... }`, `enum { ... }`, an error set, a pointer or array type expression)
- the return type that a function declares in the same file

A name that is not a primitive type is kept as text in `TypeInfo.type_str` and is not resolved. A type that is declared in another file, inferred from a call, or computed at compile time is unknown (`TypeKind.unknown`) unless a checker resolves it itself.

Type information is available for every file that parses. A file that parses but does not compile (an unused local, a duplicate declaration, a builtin that only another Zig release knows) is analyzed with the same syntax-tree types as a file that compiles, and gets no special failure. A file that does not parse has no type information and produces no diagnostics; the CLI lists it (see "Parse failures and frontend mismatch" below).

The code is in `src/types/` (facade: `src/types.zig`): `DeclIndex` in `decl_index.zig`, the declaration model in `decls.zig`, and the shared type definitions in `type_info.zig`.

### Types

#### TypeInfo

Type information for a declaration or expression (defined in `src/types/type_info.zig`):

```zig
pub const TypeInfo = struct {
    kind: TypeKind,      // Type category (int, pointer, function, etc.)
    size_bits: u16,      // Bit width for numeric types
    is_signed: bool,     // Signedness for integers
    is_comptime: bool,   // Whether compile-time known
};

pub const TypeKind = enum {
    unknown, void_type, bool_type, int, uint, float,
    pointer, slice, array, optional, error_union,
    function, @"struct", @"enum", @"union", type_type,
};
```

#### DeclInfo

A root declaration of a file, as read from the syntax tree:

```zig
pub const DeclInfo = struct {
    name: []const u8,        // Declaration name
    type_info: TypeInfo,     // Type information
    is_pub: bool,            // Whether exported
    is_const: bool,          // Whether constant
    is_fn: bool,             // Whether function
    ast_node: ?u32,          // AST node index
};
```

### DeclIndex usage

`DeclIndex` lists the root declarations of one file and answers type questions about type expressions and function return types in that file.

```zig
const DeclIndex = @import("types.zig").DeclIndex;

var index = DeclIndex.init(allocator);
defer index.deinit();

// Fails with error.ParseError if the source has syntax errors
try index.loadFromSource(&source);

// Find a declaration by name
if (index.findDeclByName("my_function")) |decl| {
    if (decl.is_fn) {
        std.debug.print("Found function: {s}\n", .{decl.name});
    }
}

// Iterate all declarations
for (0..index.getDeclCount()) |i| {
    if (index.getDecl(i)) |decl| {
        std.debug.print("{s}: {}\n", .{decl.name, decl.type_info});
    }
}
```

### How it works

1. **AST parsing**: Source code is parsed into `std.zig.Ast` via `Source`
2. **Declaration extraction**: Each root declaration is read from its AST node
3. **Type mapping**: The type annotation, or else the initializer, is mapped to `TypeInfo`

### Limitations

- The source must parse. A file with syntax errors, including syntax that the embedded Zig parser does not support, has no type information; AST and token rules still run on it.
- The source does not have to compile. A file that the compiler rejects after parsing, for example because of an unused local or a builtin of another Zig release, has the same type information as any other file.
- There are no resolved types: no cross-file lookup, no inference through calls, no compile-time evaluation. [specs/resolved-types-spike.md](specs/resolved-types-spike.md) records why zwanzig does not take them from the compiler, and what a resolver on the syntax tree can reach.
- `DeclIndex` covers root declarations; `TypeContext` adds locals and expressions.

### Integration with analysis

The type information is used throughout the analysis pipeline for type-aware rules, CFG-based analysis, and IR nodes carrying `TypeInfo`.

### Resolvers that follow declarations

A resolver that goes from a name to its declaration, and from there to the names in the type or in the initializer, can come back to where it started: `const a: b.T = undefined; const b: a.T = undefined;`. Such code does not compile, but zwanzig analyzes it, and a resolver that matches names without their scopes can also see a cycle in code that does compile. A chain without a cycle can still be as long as the file.

Every such resolver needs one of these guards:

- `ResolutionStack` (`src/resolution_stack.zig`) holds the questions that are open. A question that is already open, or nested too deeply, has the answer "unknown". `TypeContext` and the slice bounds evaluator enter each question here. Use it in a new resolver. The limit protects the native stack only. A resolver that can ask the same question many times also needs a memo, or its work grows exponentially with the depth.
- The questions of `src/semantic/` pass the number of steps that are left as an argument (`max_depth`). Their chains are short on purpose, because one question can ask several others at each step.

"Unknown" is the only safe answer at the limit. A resolver must not return a partial answer there.

### TypeContext

The `TypeContext` (`src/type_context.zig`) provides a unified interface for type queries, wrapping `DeclIndex` with caching and convenience methods:

```zig
const TypeContext = @import("type_context.zig").TypeContext;

var ctx = TypeContext.init(allocator, &source);
defer ctx.deinit();

// Query declaration types
if (ctx.getDeclType("my_var")) |ti| {
    if (ti.kind == .error_union) {
        // Handle error union type
    }
}

// Classify identifiers (useful for naming rules)
switch (ctx.classifyIdentifier("MyType")) {
    .type_decl => {},   // struct, enum, union
    .function => {},    // function
    .constant => {},    // const declaration
    .variable => {},    // var declaration
    .unknown => {},     // not found or no type information
}

// Type kind queries
if (ctx.isDeclErrorUnion("result")) { /* ... */ }
if (ctx.isDeclOptional("maybe_val")) { /* ... */ }
if (ctx.isDeclPointer("ptr")) { /* ... */ }
```

#### Expression Type Queries

TypeContext provides methods for querying types of expressions and calls at specific AST nodes:

```zig
// Query expression type by AST node index
if (ctx.getExpressionType(ast_node)) |ti| {
    // Use type information
}

// Check if an expression returns an error union
if (ctx.isExpressionErrorUnion(ast_node)) {
    // Expression may return an error
}

// Get expression type for a call node
if (ctx.getExpressionType(call_node)) |ti| {
    // ti.kind indicates the type category (e.g., .error_union)
    // ti.type_str contains the type name if known (e.g., "std.fs.File")
}
```

Expression type queries handle:
- **Call expressions**: Resolves the callee's return type
- **Try expressions**: Returns unknown (inner type not tracked)
- **Catch expressions**: Returns the RHS (catch body/fallback) type
- **Error values**: Returns error union type
- **Identifiers**: Looks up declared type (including local error variables)

An identifier resolves through the file's name bindings (see "Name bindings") to the variable declaration it refers to. A name bound by a function, a parameter or a capture has no local type, and a same-named local of another function is never used. If initializers in one scope lead back to the declaration being resolved, such as the container-level `const a = b; const b = a;`, that declaration has no known type.

### Source type API

The `Source` struct (`src/source.zig`) provides access to type information via a lazily built `DeclIndex`:

```zig
var source = Source.init(allocator, "test.zig", code);
defer source.deinit();

// Check if type info is available
if (source.hasTypeInfo()) {
    // Query by declaration name
    if (source.findDeclType("x")) |ti| {
        // Use type information
    }

    // Check declaration properties
    if (source.isDeclFunction("foo")) { /* ... */ }
    if (source.isDeclType("MyStruct")) { /* ... */ }
    if (source.isDeclPublic("exported")) { /* ... */ }
}
```

### CheckerContext type access

The `CheckerContext` (`src/checker.zig`) passed to checkers includes an optional `TypeContext`:

```zig
pub fn checkAst(
    source: *Source,
    allocator: std.mem.Allocator,
    diagnostics: *std.ArrayList(Diagnostic),
    context: CheckerContext,
) CheckerError!void {
    // Check if type info is available
    if (context.hasTypeInfo()) {
        // Use type context for type-aware analysis
        if (context.getDeclType("my_var")) |ti| {
            // Make decisions based on type
        }

        // Classify identifiers for naming rules
        const kind = context.classifyIdentifier("MyType");
    }
}
```

### Typed IR nodes

`IrNode` (`src/ir.zig`) carries optional type information:

```zig
pub const IrNode = struct {
    tag: IrTag,
    ast_node: ?u32,
    source_range: ?SourceRange,
    operand_node: ?u32,
    operand2_node: ?u32,
    type_info: ?TypeInfo,  // Type info read from the syntax tree

    // Type query helpers
    pub fn hasType(self: *const IrNode) bool;
    pub fn getTypeKind(self: *const IrNode) ?TypeInfo.TypeKind;
    pub fn isErrorUnion(self: *const IrNode) bool;
    pub fn isOptional(self: *const IrNode) bool;
    pub fn isPointer(self: *const IrNode) bool;
    pub fn isInteger(self: *const IrNode) bool;
};
```

### CfgBuilder type annotation

The `CfgBuilder` (`src/cfg/builder.zig`) can annotate IR nodes with types during CFG construction:

```zig
// Create builder with type context for type-annotated CFG
var type_ctx = TypeContext.init(allocator, &source);
defer type_ctx.deinit();

var builder = CfgBuilder.initWithTypes(allocator, &type_ctx);
const cfg = try builder.buildFromFn(&source, fn_node);

// IR nodes in the CFG now have type information
for (cfg.nodes.items) |node| {
    if (node.ir_node.isErrorUnion()) {
        // Handle error union
    }
}
```

Annotations: `var_decl` nodes get the variable's declared type; `try_expr` and `catch_expr` nodes get `error_union` type.

## Analysis engine

The analysis engine (`src/engine.zig`) implements a worklist-based traversal of the CFG to build an exploded graph for path-sensitive static analysis. The facade in `src/engine.zig` re-exports from `src/engine/` (analysis, state, values, constraints, summaries, store, dot).

### Concepts

#### ProgramPoint

A `ProgramPoint` identifies a location in the analysis:

```zig
pub const ProgramPoint = struct {
    node_index: u32,  // CFG node index
    kind: Kind,       // pre or post

    pub const Kind = enum {
        pre,   // Before node execution
        post,  // After node execution
    };
};
```

For each CFG node, there are two program points: pre-state (before execution) and post-state (after execution).

#### ProgramState

A `ProgramState` represents abstract program state at a given point, storing the environment mapping variables to abstract values:

```zig
pub const ProgramState = struct {
    env: Environment,       // Mapping from variables to abstract values
    cached_hash: ?u64,      // Cached hash for efficient deduplication
};
```

**Operations:** `init`, `clone`, `getVar`, `setVar`, `eql`, `computeHash`.

**Sharing:** most nodes of the graph change one part of the state or none. So the environment, the constraints and the store are `Shared` (`src/engine/shared.zig`): a copy of a state only counts one more owner, and the first change gives the state a part of its own. `get()` reads a part, and `mutable()` gives it for a change. Use the methods of `ProgramState` for a change, because they also reset the cached hash. A call of `mutable()` ends the sharing of the part, so the methods that often change nothing, such as `setVar` and `resetRegion`, look first.

#### Abstract values

Abstract values represent possible runtime values:

```zig
pub const AbstractValue = union(enum) {
    unknown,              // No information available
    null_val,             // Definitely null
    non_null,             // Definitely not null (actual value unknown)
    int_range: IntRange,  // Integer within a known range
    concrete_int: i64,    // Known concrete integer
};
```

**Value categories:** `unknown` (default), `null_val`, `non_null`, `int_range`, `concrete_int`.

#### Environment

The `Environment` maps variable identifiers to abstract values:

```zig
pub const Environment = struct {
    bindings: std.AutoHashMap(u32, AbstractValue),
    allocator: std.mem.Allocator,
};
```

Variables are identified by their AST node index.

#### ExplodedNode

An `ExplodedNode` combines a program point and state:

```zig
pub const ExplodedNode = struct {
    point: ProgramPoint,
    state: ProgramState,
    index: u32,
    predecessors: std.ArrayList(u32),
    successors: std.ArrayList(u32),
};
```

#### ExplodedGraph

The `ExplodedGraph` is the central data structure for path-sensitive analysis:

```zig
pub const ExplodedGraph = struct {
    nodes: std.ArrayList(ExplodedNode),
    node_map: std.AutoHashMap(u64, u32),  // For deduplication
    cfg: *const Cfg,
};
```

Deduplicates nodes with identical (point, state) pairs, tracks edges, and maps back to CFG nodes.

### Worklist algorithm

The `AnalysisEngine` uses a worklist-based algorithm:

1. Create entry node at `(pre(entry), initial_state)`
2. While worklist is not empty:
   - Pop a node
   - If at pre-state: apply transfer function, create post-state node
   - If at post-state: create pre-state nodes for all CFG successors
3. Skip nodes that already exist in the graph

```zig
var engine = AnalysisEngine.init(allocator, &cfg);
defer engine.deinit();

try engine.run();

const graph = engine.getGraph();
// Analyze the exploded graph...
```

#### Order of the nodes

The worklist (`src/engine/analysis/worklist.zig`) gives the nodes in the order of the control flow, which `src/engine/analysis/flow_order.zig` computes for each graph:

- All paths to a join come before the code behind it. So this code is analyzed once for all of them, and not again for each path that arrives late.
- All nodes of a loop, also those behind a `break`, come before the code behind the loop.
- A round of a loop ends before the next one starts, so a path with a `continue` is not late.
- An inlined function comes before the code behind its call.

A node whose state changes before its turn is in the worklist once. The order decides how many states there are, and so when `max_states_per_point` joins some. It also decides which states stay: one that subsumes another one that came before does not replace it.

#### Variables that end

A name is visible from its declaration to the end of its block. Where the code goes on at a place that cannot name a variable, the engine forgets it (`src/engine/analysis/scopes.zig`): its value, the conditions on it, and the state of its resource. Two paths that differ only in such a variable are then the same state. Without this, each `if` with a local resource would double the states behind it.

A live resource that loses its last name and has no owner is a leak. The engine reports it there and not at the exit of the function, so a leak in `while (true)` is found as well. It reports none where the program ends, for example before `@panic`.

A violation belongs to the node that found it. The states behind this node do not have it, because it would keep them apart.

#### Widening

The values of a counter differ in each iteration, so without a limit the analysis of a loop would not end. With `use_widening`, the engine widens the states on the `loop_back` edges of the graph: what differs between two iterations becomes unknown. The first two rounds are not widened, because one of them often has the value from before the loop. Each cycle of a graph has such an edge, which the oracle in `test/cfg_oracle/` checks.

Two rules keep the defects that only one path has:

- **No widening at the other joins.** The paths of an `if`, and the error path and the normal path at the exit of a function, stay apart. Their number grows with the code and not with the iterations. `max_states_per_point` limits it: beyond the limit, a new state is joined with one that knows the same about the resources, if there is one.
- **States with different resources stay apart**, also on a `loop_back` edge (`WideningKey`). A resource has few states, so the analysis still ends. `if (skip) continue;` before a `free(buf)` leaks, and the join with an iteration that frees `buf` would hide it.

For the same reason, a state where a number is not known does not subsume one where it is (`AbstractValue.subsumes`), and a state that does not know a resource does not subsume one where the resource is live or released (`Store.subsumes`). Only the path with the live one can leak it.

When the step budget `max_worklist_steps` is exhausted, `run` returns `error.AnalysisLimitExceeded` and the engine itself produces no partial output. Some engine-based checkers (e.g., `empty-catch-engine`, `swallowed-error`) catch that error and fall back to a CFG/token scan, which emits diagnostics that do not depend on engine state and are therefore unaffected by traversal order.

### Deduplication

Deduplication ensures analysis terminates: loops don't cause infinite exploration, and paths converging to the same state are merged.

### Transfer function

The transfer function models how state changes when a CFG node executes:

```zig
fn transferFunction(self: *AnalysisEngine, point: ProgramPoint, state: *const ProgramState) !ProgramState {
    const cfg_node = self.graph.cfg.getNode(point.node_index) orelse return try state.clone(self.allocator);
    var new_state = try state.clone(self.allocator);

    switch (cfg_node.ir_node.tag) {
        .var_decl => {
            // Variable declarations start with unknown value
            if (cfg_node.ir_node.ast_node) |ast_node| {
                try new_state.setVar(ast_node, .unknown);
            }
        },
        .assign => {
            // Assignments update the variable's value
            if (cfg_node.ir_node.ast_node) |ast_node| {
                try new_state.setVar(ast_node, .unknown);
            }
        },
        else => {},
    }

    return new_state;
}
```

Handles variable declarations (initializes with `unknown`) and assignments (updates in environment).

### Branch constraints and path pruning

The engine tracks constraints from branch conditions. When it encounters a branch node with `branch_true` or `branch_false` edges, it extracts constraints and applies them to successor states.

#### Constraints

A constraint is a condition that holds on a path. `src/engine/constraints.zig` has five kinds:

| Constraint | Example | Meaning |
|---|---|---|
| `int_compare` | `x < 10` | A variable compared with an integer |
| `null_check` | `x != null` | An optional is null, or is not. A *weak* check is a guard that contradicts nothing |
| `bool_check` | `ok` | The value of a bool |
| `tag_check` | `mode == .fast` | An enum, or the tag of a union, is this field or is not |
| `var_compare` | `i < s.len` | Two variables compared with each other. `s.len` is a variable, as is every field |

Which of the six operators a comparison has, and on which side the constant stands, does not matter: the source is normalized before (see [Comparisons](#comparisons)).

#### Facts of a condition

`src/engine/analysis/branch_constraints.zig` gives the constraints that hold when a condition is true, or when it is false. Branches, loops and assertions all use it.

A condition can get its value in several ways, and each of them is a case with its own facts. `a != null and b != null` is true in one case, with a fact for each operand. It is false in two: `a` is null, or `a` is not null and `b` is null. An edge of a branch gets one state for each case. A constraint on both operands would be wrong there, and would make reachable code look unreachable. `or` is the reverse of `and`, and `!` swaps the two values. The operands can be nested to any depth.

- An operand that the engine does not understand gives no fact. A case without facts covers every other case, so the condition then has only that one.
- A condition with more than 8 cases has one case without facts, because each case is a state of its own.
- An operand can change what an earlier operand checked, as in `self.cur == null and self.load() and self.cur != null`. An assignment voids the facts about its target. A call leaves of the facts about a variable that it can change only "not null", as a weak check.
- The cases depend only on the syntax tree, so the engine computes them once for each condition.

On an edge of a branch, a fact that contradicts the state prunes the path.

An element, a pointee and a payload share the variable id of their container. A null check of such a value is weak: `a[0] != null` counts as a guard, but it does not contradict `a[1] == null`, which gives no fact. Where a path with a weak check and one with a strong check meet, the weak one stays.

The edge into a prong of a `switch` holds the prong (`CfgEdge.prong`), and gives the facts of its values: `0 =>` says that the operand is 0, `1...9 =>` that it is between 1 and 9, and `else =>` that it is none of the values of the other prongs. The body of `for (0..count)` runs only when `0 < count`, which counts when the body does not change `count`: the range is evaluated once. A `while` or an `if` with a capture asks whether there is a payload, and gives a null check.

A checker needs the state where a statement evaluates one of its operands, which can differ from the state before the statement: `b.?` in `a orelse b.?` runs only when `a` is null, and in `set(&d) and n / d > 1` the call runs first. `AnalysisEngine.operandPath` gives the way from the statement to the operand, and `AnalysisEngine.statesAtOperand` the states there.

#### Comparisons

`src/engine/analysis/comparisons.zig` gives the fact of one comparison. An operand can be a literal, a named constant, a variable, a field such as `s.len`, or one of these plus or minus a constant: `x + 1 == 1` says that `x` is 0, and `s.len - i < 4` says how `i` relates to `s.len` when that follows from it. Where the code goes on, the operator did not overflow.

What a comparison says depends on the kind of the number (`src/semantic/numbers.zig`), which comes from the declared types:

- An unsigned number is never below 0. `x >= 0` says nothing, and `x < 1` says that `x` is 0.
- A comparison of a float gives no fact. `x > 0 and x < 1` is possible, and `x != x` is true for a value that is not a number.
- When the source does not show the kind, the number can be a float. Only what holds for both counts: `x > 0` says that `x` is not 0. The constant 1 in `1 - x` takes the type of `x`, so the kind of the result is not known either.
- `x.len` counts as the length of an array or a slice, also when the source does not show the type of `x`.

#### ConstraintManager

`ConstraintManager` keeps the constraints of a path in a canonical form, so that two paths that know the same have equal states, whatever the order of their checks:

- One lower and one upper limit for each variable. A new limit replaces a looser one. When the limits meet, the variable has that value.
- The excluded values of a variable, as in `x != 5`, when they are inside its limits.
- One relation for each pair of variables. `a <= b` and `a != b` together are `a < b`.
- One enum field, or the excluded ones. Two names can stand for one value, as in `pub const default: Mode = .fast;`. Two different names exclude each other only when both are fields of the declared type.

A state holds at most 50 constraints, because a comparison of two states goes through them. A full set takes no new one. It does not drop an old one instead: a join of paths would bring that back, and a loop would not converge.

Where a loop goes back to its start and widening is on, a limit stays when both paths have it or a stricter one. A relation stays only when it is the same on both paths. The relation between two different variables that each path knows in another way is lost.

#### Rounds of a `for`

`while (i < items.len) : (i += 1)` relates `i` to the length in the source. A `for` has no such variable, so the engine adds one that counts the rounds (`src/engine/analysis/rounds.zig`): 0 where the code enters the loop, 1 or more where the loop starts again, less than the length in the body, and equal to it at the end. So a loop over an array with elements does not end at once, and when a first loop over a slice had no round, a second one has none.

- The count ends with the last loop over the same input. Otherwise, each loop would double the states behind it.
- The count only tells which paths exclude each other. A checker never takes it as a sign that a slice is empty, because every loop has a path where it ends at once.
- A call that could change the length, and of which nothing shows that it does, leaves the relation, as it leaves a null check.

#### Assignments

A constraint describes the value that a variable had when the condition ran. When the transfer function gives a variable a new value, it removes the constraints that mention the variable (`ProgramState.dropConstraintsOn`, `ProgramState.forgetVar`), so a later check or branch does not use a condition on the old value. This applies to an assignment, to a compound assignment and to each target of a destructuring assignment. The new value of a local is the literal that is assigned, also `null`, `non_null` for `a orelse <exit>` such as `x = next() orelse return null;`, and `unknown` otherwise. A field has its own variable id; an element `a[i]` and a pointee `p.*` share the id of `a` and `p`, so a write to them voids what is known under that id. A declaration or a capture that runs again in a loop makes a new variable, so what was known about the last one goes.

#### Writes that no assignment shows

A variable can change without an assignment that names it: through a pointer, in a call, or in assembly. `src/semantic/unseen_writes.zig` answers two questions about this from the syntax tree and the declared types:

- Which variables can change this way? A global `var`, a local `var` whose address the source takes, and everything that is reached through a pointer. `&x`, a slice of an array, a method call and a capture by pointer (`|*v|`) take the address. An argument for a `*const` parameter does not. The answer holds for the whole function: a pointer that is made late in a loop exists when the loop runs again. When the source does not show the type of a value on the way to a field, such as the capture of an iterator from another package, it is not known whether the field can change. Its value then goes, but a null check of it stays as it is.
- What does the evaluation of a statement do besides its own assignment? It can hold a call, a write through a pointer, or assignments that have no node in the graph, as in a labeled block, a `comptime` block or a condition. A part that has nodes of its own in the graph, such as the block of `orelse { x = null; return; }`, does not count here: its effects are at those nodes, and only on the paths that go through it.

Before the transfer function runs a node, the engine forgets the assigned variables and what the statement can write (`AnalysisEngine.applyEffects`):

- A call, a write to a pointee and assembly can change every variable that can change this way.
- An assignment of a number, an enum, a pointer or a slice to a field through a pointer, such as `self.count = 0`, changes only fields with that name, also those of another pointer. An assignment of a whole struct can change every field.
- An assignment to a global changes only that global, unless it holds a struct.

That a variable was not null stays as a weak null check: most code between a check and an unwrap leaves the optional as it is. A later check that finds the variable null removes it. It also stays where two paths join, when one path has the weak check and the other knows a value.

A path where a later check finds the variable null exists only when the code in between changed it, and nothing in the source shows that it does. The engine follows this path, because a real problem can be there, and marks its state (`ProgramState.needs_unseen_change`). `optional-unwrap` judges an unwrap by the other paths, and by such a path only when there is no other. Without this, `if (a == null and b == null) return; log(); use(a orelse b.?);` would be reported: on the path where `a` was not null, nothing is known about `b`. Where such a path joins another one, the guards of the other one stay.

#### Compound assignments

A compound assignment such as `x -= 1` is an `expr` node of the IR, also as the continue expression of a `while`. The transfer function gives its target a new value (`src/engine/analysis/compound_assign.zig`):

- A local variable gets the computed value when the engine knows the value of the variable and of the operand, and the declaration shows an integer type: a type annotation, an `@as` initializer or an integer literal. The operand is an integer literal or a local with a known integer value.
- In all other cases the target loses its value, as in a plain assignment of a value that the engine does not evaluate. This holds for a field, an element and a pointee, for an operand that is not known, and for a variable whose type is an alias, because an alias can name a float.
- A compound assignment that a loop repeats on a variable declared outside the loop gives `unknown`. Such a variable has a new value on each iteration, and the engine does not relate these values to the loop condition. Without this rule, a counter would give one more state per iteration until the state limit of the program point, and a check after a guard such as `while (i < arr.len)` would see values that the guard excludes. A variable that the loop body declares is computed, because each iteration starts it again.

`src/engine/int_arith.zig` holds the arithmetic on `concrete_int` and `int_range` values. It follows the overflow rules of the operators:

| Operators | Result that the type cannot hold |
|---|---|
| `+=` `-=` `*=` `/=` `%=` `>>=` `&=` `\|=` `^=` | Illegal behavior. The program does not go on with such a result, so the value keeps only the results that the type holds, and is `unknown` when there are none. When the width is not known, the value is the mathematical result. |
| `+%=` `-%=` `*%=` `<<=` | The low bits. The width must be known. |
| `+\|=` `-\|=` `*\|=` `<<\|=` | The nearest limit of the type. The width must be known. |

The width is known for `u0` to `u64` and `i0` to `i64`. For `usize` and `isize` the result counts when it is the same for 16, 32 and 64 bits, so `i +%= 1` is computed and `i -%= 1` from 0 is not. Wider integers, C integer types and `comptime_int` have no known width. A result outside the range of `i64` is `unknown`, as are `|=` and `^=` on a range, `/=` and `%=` with an operand that can be negative or a divisor that can be zero, and a shift amount that reaches the width of the type.

An assignment to a variable also voids what is known about its fields: `box = other` gives `box.value` and `box.inner.value` new values. The id of a field is a hash of the id of its base and the field name, so the engine cannot derive the fields from the id of the variable. It collects them from the syntax tree instead, once for each function (`var_resolution.fieldVarsOf`): every field access of the function is recorded under each variable that holds it.

#### Loop conditions

The condition of a `while` is true on the `branch_true` edge from the loop header into the body. It is false on the `loop_exit` edge, when the header holds the condition as its second operand (see [Loop CFG](#loop-cfg)). On these edges the engine applies the facts of the condition (see [Facts of a condition](#facts-of-a-condition)).

A fact that contradicts the state prunes the edge, as for a branch. The state at the header is not out of date: what a call or a write through a pointer in the body can change is unknown after it (see [Writes that no assignment shows](#writes-that-no-assignment-shows)).

A limit such as `i < 18` says which values the loop allows, and not which ones `i` gets. A checker must not take it for a value: with `i += 2`, `i + 1` stays below 18 too.

#### Assertions

After a call of an assertion function of `std.debug` or `std.testing`, the engine applies the facts of its condition, such as `x != null` after `assert(x != null and y != null)`. `src/assertions.zig` recognizes the function: it follows the callee through the `const` declarations of the file with the name bindings. A fact that contradicts the state voids what the state knew about the variable, and never prunes the path (`ProgramState.assumeProven`): `assert(self.value == null); self.load(); assert(self.value != null);` is a normal sequence, because the call can change the field. A fact that agrees with the state adds to it, so a known value stays known. An assertion that can hold in more than one case proves nothing.

#### ProgramState with constraints

The `ProgramState` includes a `ConstraintManager`:

```zig
pub const ProgramState = struct {
    env: Environment,
    constraints: ConstraintManager,
    cached_hash: ?u64,
};
```

#### Path pruning

When processing branch edges, the engine extracts constraints from the branch condition, applies the constraint (or its negation), checks satisfiability, and prunes unsatisfiable paths.

**Example:**
```
// Code:
if (x == 5) {
    // then-branch: constraint x == 5
} else {
    // else-branch: constraint x != 5
}

// If x is known to be 10:
// - then-branch is pruned (x == 5 contradicts x == 10)
// - else-branch is explored (x != 5 is satisfiable)
```

#### Value refinement

When a constraint is added, the engine refines the variable's abstract value (e.g., `unknown` + `x == 5` → `concrete_int(5)`). When refinement returns `null`, the path is unsatisfiable and pruned.

#### Satisfiability checking

`ConstraintManager.isSatisfiable` compares the constraints with the known values, and `contradicts` tells whether a new fact can hold: `x == 5` and `x == 6` cannot both, and neither can `i < n` and `i == 5` when `n` is 2.

### Values and verdicts

`divide-by-zero-engine` and `slice-bounds-engine` share two parts:

- `src/checkers/path_values.zig` evaluates an integer expression, or the length of an array, in one state. The result is an `Estimate`: a range, and where it comes from. A range is *attained* when the variable had these values on some path, and otherwise it comes from checks.
- `src/checkers/path_verdict.zig` asks the checker about each state that gets to the code. A finding is **definite** when it goes wrong in every state, and **possible** when it goes wrong in some state or a state allows it. A state that does not know the value counts as one where it does not go wrong, so the finding is not definite.

"Possible" needs evidence, because most values are not known, and a report for each of them would be noise. The evidence is a value from some path, or a check that allows exactly the bad value: `if (x < 0) return;` allows 0 for a divisor, and `i <= s.len` allows the index that is one too large. `if (n < 10) return 100 / n;` is no evidence, because the check is not about 0. Limits on both sides of 0 are no evidence either, because another condition can rule out the value between them. The limits of two variables say little about `high - low` (`Estimate.is_combined`), as the two can depend on each other. Neither is a limit that follows from the value of another variable (`Estimate.is_derived`): every `while (i < n)` has a path where it ends at once with `i` equal to 0, and that is no reason to think that `n` is 0.

### Usage example

```zig
const cfg_mod = @import("cfg.zig");
const engine_mod = @import("engine.zig");

// Build CFG from source
var builder = cfg_mod.CfgBuilder.init(allocator);
const cfg = (try builder.buildFromFn(&source, fn_node)) orelse return;
defer cfg.deinit();

// Run analysis
var engine = engine_mod.AnalysisEngine.init(allocator, &cfg);
defer engine.deinit();

try engine.run();

// Examine results
const graph = engine.getGraph();
std.debug.print("Exploded graph has {d} nodes\n", .{graph.nodeCount()});
```

## Error-handling checkers

The engine supports error-handling checkers using CFG and error state tracking.

### EmptyCatchEngineChecker

The `EmptyCatchEngineChecker` (`src/checkers/empty_catch_engine.zig`) detects empty catch blocks using CFG analysis:

```zig
fn checkAst(src: *Source, allocator: std.mem.Allocator, diagnostics: *std.ArrayList(Diagnostic)) CheckerError!void {
    const tree = src.ast() catch return;

    // Find all function declarations
    for (function_nodes) |fn_node| {
        var builder = CfgBuilder.init(allocator);
        var cfg_opt = builder.buildFromFn(src, fn_node) catch return;
        if (cfg_opt) |*cfg| {
            defer cfg.deinit();

            var engine = AnalysisEngine.init(allocator, cfg);
            defer engine.deinit();
            engine.run() catch return;

            // Examine CFG nodes for catch_expr with empty handlers
            for (cfg.nodes.items) |cfg_node| {
                if (cfg_node.ir_node.tag == .catch_expr) {
                    if (hasEmptyHandler(cfg, cfg_node.index)) {
                        // Report diagnostic...
                    }
                }
            }
        }
    }
}
```

The checker identifies empty handlers by checking if the `catch_error` edge goes directly to a merge node (nop).

### SwallowedErrorChecker

The `SwallowedErrorChecker` (`src/checkers/swallowed_error.zig`) detects catch blocks that swallow errors.

**Detection:** Build CFG, run engine to track error states, and for each `catch_expr` node check if the handler returns (good), contains a function call (good - might log), or just falls through to merge (swallowed).

The engine tracks `ErrorState`: `error_active`, `error_handled`, or `normal`. When the handler exits normally without logging or rethrowing, the error is swallowed.

```zig
fn isErrorSwallowed(cfg: *const Cfg, catch_node_idx: u32, engine: *const AnalysisEngine, allocator: std.mem.Allocator) CheckerError!bool {
    // Find handler entry via catch_error edge
    // Trace through handler checking for:
    // - Returns (has_return)
    // - Function calls (has_call - potential logging)
    // - Normal exit to merge point (swallowed)

    if (!has_return and !has_call and reaches_merge_from_error) {
        return true;  // Error is swallowed
    }
    return false;
}
```

### StoreViolationsEngineChecker

The `StoreViolationsEngineChecker` (`src/checkers/store_violations_engine.zig`) reports allocator/resource misuse: double-free, free-without-alloc, close-without-open, use-after-free/close, and leaks. It runs the engine per function and scans `ProgramState` store violations.

The resource call model supports config-defined `free_owned` operations (for deinit-like APIs that free owned resources without freeing the receiver) and follows deferred releases like all other code, because the graph has them where they run.

#### Releases on one of several paths

When a point of the graph has too many states, the engine joins them, and a resource becomes `unknown` when its states differ. That would hide `defer free(buf); if (done) free(buf);`. So the store keeps `released_on_some_path` for a resource that one path has released, when a deferred statement releases it again without a condition. A release under a condition, such as `defer if (owned) free(buf);`, does not count: the condition may tell the paths apart. For the same reason, a resource with any pending `defer` is not reported as a leak.

#### Calls of functions in the same file

When the engine goes into a called function, the parameters and their fields start without a state, so two calls with two resources do not mix. A parameter that the function releases on every path names the resource of its argument, so a release in such a helper is a release in the caller. A release on some paths only stays in the function: it can depend on a reference count or on another argument, and the engine does not follow these across the call.

#### Ownership escape heuristics

The store model tracks when resources "escape" (ownership transferred) to avoid false leak reports.

**1. Field assignment escape**

Resources assigned to fields of long-lived owners are marked escaped:

```zig
// Resource escapes via field assignment
cache.entries = entries;  // entries is marked escaped
```

The `recordOwnershipFromFieldAssign` function detects this when the LHS is a field access, the base is `self` (method receiver), the base is a pointer type, or the base is not a locally-tracked allocation.

**2. Container method escape**

Resources passed to container insertion methods are marked escaped:

```zig
// Resource escapes via container insertion
list.append(allocator, data);    // data is marked escaped
list.insert(allocator, 0, item); // item is marked escaped
map.put(key, value);             // key and value are marked escaped
```

The `trackEscapesFromCall` function recognizes container methods: `append`, `appendAssumeCapacity`, `appendSlice`, `insert`, `put`, `putNoClobber`, etc.

**3. Init-like function escape**

Resources passed to functions with initialization-like prefixes are marked escaped:

```zig
// Resource escapes via init function
initCache(cache, entries, ...);  // all params are marked escaped
setupComponent(ptr, data);       // all params are marked escaped
```

Recognized prefixes: `init`, `setup`, `set`, `store`, `register`, `add`, `push`.

Escape tracking is performed **before** function inlining.

#### Error-path leak policy

Leak violations are only reported on normal return paths. Error returns suppress leak reports (caller handles cleanup via `errdefer`).

The engine detects error returns via literal error values (`return error.SomeError`) and type-based detection (`TypeContext`).

#### Type-based resource detection

The store model identifies resource operations using a priority-based system:

1. Config-defined models (highest priority)
2. Built-in name patterns (`alloc`/`free`, `create`/`destroy`, `open`/`close`)
3. Type-based detection (methods returning `File`, `Dir`, `Socket`, etc.)

#### Configuration integration

The checker accepts a `Config` pointer via `AnalysisEngine.setConfig()`. Config-defined resource models are checked before built-in heuristics.

```zig
// In checker code
var engine = AnalysisEngine.initWithSource(allocator, cfg, src);
engine.setTypeContext(&type_ctx);
if (context.config) |config| {
    engine.setConfig(config);
}
```

### Registration

These checkers are registered in `src/cli/registry.zig`:

```zig
try analyzer.registerChecker(&EmptyCatchEngineChecker.checker);
try analyzer.registerChecker(&OptionalUnwrapEngineChecker.checker);
try analyzer.registerChecker(&SwallowedErrorChecker.checker);
try analyzer.registerChecker(&UnreachableCodeChecker.checker);
try analyzer.registerChecker(&StoreViolationsEngineChecker.checker);
```

## Interprocedural analysis

The engine supports limited interprocedural analysis through function inlining.

### Function inlining

When the engine encounters a function call, it attempts to inline the callee's CFG if:

1. Source is available (initialized with `initWithSource()`)
2. Call is resolvable (simple identifier calls to local functions)
3. Depth limit not exceeded (default: 3)

If any condition fails, the call has **unknown effects**.

### Call stack tracking

The `ProgramState` maintains a call stack:

```zig
pub const CallSite = struct {
    call_node: u32,      // CFG node of the call instruction
    caller_cfg: *const Cfg,  // CFG containing the call
    return_node: u32,    // Node to continue from after return
};
```

When inlining: increment depth, push call site, analyze callee. On callee exit: pop call site, decrement depth, continue at caller.

### Configuration

```zig
var engine = AnalysisEngine.initWithSource(allocator, &cfg, &source);
defer engine.deinit();

engine.setMaxInlineDepth(5);  // Increase inline depth to 5
try engine.run();

std.debug.print("Inlined {d} calls\n", .{engine.getInlinedCallCount()});
```

### External calls

Calls that cannot be inlined are treated as **external calls** with unknown effects (method calls, indirect calls, depth-limited calls, built-ins). The engine conservatively assumes they may modify any mutable state, return `unknown`, and have unknown error behavior.

### Example

```zig
// Source code being analyzed
fn helper(x: i32) i32 {
    return x + 1;
}

fn main() void {
    const a = 5;
    const b = helper(a);  // This call will be inlined
    _ = b;
}

// Analysis with inlining
var engine = AnalysisEngine.initWithSource(allocator, &main_cfg, &source);
try engine.run();

// The analysis will trace through both main() and helper()
// tracking that helper() is called with x = 5 (if constant propagation is enabled)
```

### Limitations

- Simple calls only: direct function calls with identifier callees
- No recursion handling: limited by inline depth
- Single-file only: cross-file calls are external

## Function summaries

The engine supports function summaries to avoid re-analyzing the same function body at each call site.

### Summary contents

A `FunctionSummary` stores:

- **Preconditions**: Constraints on parameter values that affect behavior
- **Postconditions**: Constraints on the return value
- **Error behavior**: Whether the function may return an error, always returns an error, or may not return
- **Return value**: Abstract value representing the return (e.g., `unknown`, `concrete_int`, etc.)
- **Side effects**: Whether the function may modify global state

```zig
pub const FunctionSummary = struct {
    fn_ast_node: u32,              // AST node of the function
    preconditions: ArrayList(Constraint),   // Input constraints
    postconditions: ArrayList(Constraint),  // Output constraints
    may_return_error: bool,        // Can return an error
    always_returns_error: bool,    // Always returns an error
    may_not_return: bool,          // May not return (e.g., @panic)
    return_value: AbstractValue,   // Abstract return value
    has_side_effects: bool,        // May modify global state
    use_count: u32,                // Number of times applied
};
```

### Summary cache

The `SummaryCache` stores summaries keyed by function AST node index:

```zig
var cache = SummaryCache.init(allocator);
defer cache.deinit();

// Check if a summary exists
if (cache.get(fn_node)) |summary| {
    // Use the cached summary
} else {
    // Compute a new summary
}

// Cache statistics
const stats = cache.getStats();
std.debug.print("Hits: {d}, Misses: {d}, Count: {d}\n",
    .{stats.hits, stats.misses, stats.count});
```

### Summary application

When processing a function call, the engine: checks the cache, computes a summary if not cached, checks applicability, applies the summary, or falls back to inlining.

```zig
// The engine automatically uses summaries when available
var engine = AnalysisEngine.initWithSource(allocator, &cfg, &source);

// Summaries are enabled by default
engine.setUseSummaries(true);

try engine.run();

// Check summary statistics
std.debug.print("Summary uses: {d}\n", .{engine.getSummaryUseCount()});
const cache_stats = engine.getSummaryCache().getStats();
std.debug.print("Cache hits: {d}, misses: {d}\n",
    .{cache_stats.hits, cache_stats.misses});
```

### Summary generation

Summaries are generated by analyzing the function's CFG: scanning nodes for error-returning constructs, checking edges for error paths, identifying pure functions, and setting conservative defaults.

### Configuration

```zig
var engine = AnalysisEngine.initWithSource(allocator, &cfg, &source);

// Disable summaries (always inline)
engine.setUseSummaries(false);

// Set inline depth limit
engine.setMaxInlineDepth(5);
```

## Build metadata integration

The analyzer integrates build metadata and target configuration, allowing rules and checkers to access platform-specific information.

### Build metadata types

The `build_metadata.zig` module provides types for build configuration:

```zig
pub const TargetArch = enum {
    x86_64,
    aarch64,
    arm,
    riscv64,
    wasm32,
    other,
};

pub const TargetOS = enum {
    linux,
    windows,
    macos,
    freestanding,
    wasi,
    other,
};

pub const TargetConfig = struct {
    arch: TargetArch,
    os: TargetOS,
    abi: ?[]const u8,
};

pub const BuildMetadata = struct {
    target: TargetConfig,
    optimize_mode: ?OptimizeMode,
    root_source_file: ?[]const u8,
};
```

### CLI integration

The `--target` flag specifies a target triple:

```bash
zwanzig --target x86_64-linux-gnu src/
zwanzig --target aarch64-macos src/
```

The target triple is parsed into `BuildMetadata` and propagated through the analyzer. Other CLI flags (`--do`/`--skip`, `--config`, `--format`, `--max-steps`, etc.) configure the analyzer and engine.

### Analysis engine integration

Build metadata is stored in `Analyzer`, `AnalysisEngine`, and propagated to `ProgramState`:

```zig
// In Analyzer
var analyzer = Analyzer.init(allocator);
if (build_metadata) |metadata| {
    analyzer.setBuildMetadata(metadata);
}

// In AnalysisEngine
var engine = AnalysisEngine.init(allocator, &cfg);
if (analyzer.getBuildMetadata()) |metadata| {
    engine.setBuildMetadata(metadata);
}

// In ProgramState (as a shared pointer)
pub const ProgramState = struct {
    env: Environment,
    constraints: ConstraintManager,
    error_state: ErrorState,
    build_metadata: ?*const BuildMetadata,  // Shared, not owned
    // ...
};
```

### Accessing build metadata

Rules and checkers access build metadata from `ProgramState`:

```zig
pub fn check(state: *const ProgramState) void {
    if (state.build_metadata) |metadata| {
        if (metadata.target.arch == .wasm32) {
            // Apply WASM-specific checks
        }
        if (metadata.target.os == .freestanding) {
            // Apply freestanding-specific checks
        }
    }
}
```

### Use cases

Build metadata enables target-specific analysis: platform-specific APIs, size optimization, freestanding checks, ABI compatibility.

### Native target detection

When no `--target` is specified, the analyzer uses native target from `@import("builtin").target`:

```zig
pub fn fromNative() BuildMetadata {
    const native = @import("builtin").target;
    // Extract arch, os from native target
    return BuildMetadata{
        .target = TargetConfig.init(arch, os, null),
        .optimize_mode = null,
        .root_source_file = null,
    };
}
```

## Incremental cache

The analyzer supports incremental caching to track analysis metadata across runs. The cache stores metadata (e.g., whether type info was loaded) and cached CFGs to speed up repeated runs, but it never skips analysis.

### Cache architecture

The cache system has two components:

1. `Cache` (`src/cache.zig`): Low-level persistent storage
2. `CachedArtifacts` (`src/cached_artifacts.zig`): Serialization of intermediate artifacts

### Cache key components

Cache keys (`CacheKey`) are computed from multiple sources:

```zig
pub const CacheKey = struct {
    file_hash: [32]u8,      // SHA-256 of file content
    target_hash: [32]u8,    // Hash of target architecture/OS/ABI
    version_hash: [32]u8,   // Hash of Zwanzig tool version
    config_hash: [32]u8,    // Hash of enabled rules/checkers and type-info availability
};
```

**Invalidation triggers:** file content changes, target platform changes, version updates, rule configuration changes, or type-info availability changes.

### Cache behavior

**Key principle:** The cache never skips analysis. Diagnostics are always produced on every run. Cache stores metadata and cached CFGs.

```zig
// Cache hit still produces diagnostics
var analyzer = Analyzer.init(allocator);
try analyzer.enableCache();
try analyzer.registerRule(&MyRule.rule);

// First run - computes and caches artifacts
try analyzer.analyzeFile("test.zig");
const first_diag_count = analyzer.diagnostics.items.len;

// Second run - uses cached artifacts, still produces same diagnostics
try analyzer.analyzeFile("test.zig");
const second_diag_count = analyzer.diagnostics.items.len;
// first_diag_count == second_diag_count
```

### Cached artifacts

The `CachedArtifacts` struct stores CFGs per function and type info availability. Currently only `had_type_info` is populated; CFG serialization is in place but not yet emitted.

```zig
pub const CachedArtifacts = struct {
    allocator: std.mem.Allocator,
    cfgs: std.AutoHashMap(u32, *Cfg),
    had_type_info: bool,
};
```

### Serialization format

Binary format with magic bytes (`ZWCA`), format version, and payload. Version changes invalidate old cache entries.

### CLI usage

Enable caching with `--cache`:

```bash
zwanzig --cache src/
```

Cache files are stored in `.zwanzig-cache/` in the current directory.

### Cache directory structure

Cache files are stored in `.zwanzig-cache/` with hash-based filenames. Each file contains a header (version, key hashes, timestamp, data length) and body (serialized `CachedArtifacts`).

## Variable identification (VarId)

The analysis engine uses a `VarId` type for identifying variables. Variables are identified by their AST node index:

```zig
// In src/ids.zig
pub const VarId = enum(u32) { _ };

pub fn varId(value: u32) VarId {
    return @enumFromInt(value);
}

pub fn varIndex(id: VarId) u32 {
    return @intFromEnum(id);
}
```

Benefits: unique within a compilation unit, direct mapping to source locations, no separate symbol table, works with nested scopes.

### Environment bindings

The `Environment` maps `VarId` to `AbstractValue`:

```zig
// In src/engine/env.zig
pub const Environment = struct {
    bindings: std.AutoHashMap(VarId, AbstractValue),
    allocator: std.mem.Allocator,
};
```

When processing a declaration: extract AST node index, create `VarId`, bind to initial abstract value (`unknown`). When using a variable: look up AST node, query environment, use in transfer functions or constraint checks.
