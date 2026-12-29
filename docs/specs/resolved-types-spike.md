# Spike: resolved types from the Zig compiler's semantic analysis

Status: Investigation result (2026-12-29), for issue #205. No code changes.

## Question

Zwanzig reads types from the syntax tree (see "Type information" in
[IMPLEMENTATION.md](../IMPLEMENTATION.md)). Can it get resolved types from the
compiler's semantic analysis (Sema) instead, and at what cost? Three needs
drive the question:

1. the resolved type of an expression, a field or a call result, also across files
2. whether a value is known at compile time
3. whether a function is only called at compile time

## Recommendation

**Extend the syntactic resolver in the direction of ZLS, as the shared semantic
layer of issue #200. Do not build on compiler output.**

- No supported Zig release gives tools the result of Sema. The dumps that
  contain it are compiled out of release builds of the compiler.
- The only typed output of a release compiler is debug information. It needs a
  successful compilation, covers only the code that one build reaches, and has
  no types of expressions. That removes zwanzig's ability to analyze a file
  that does not compile, and it does not answer need 3.
- ZLS proves that a resolver on the syntax tree gets far: declared types,
  field access, call results, imports across files, simple generic types. It
  is one implementation of what issue #200 proposes. Its design is a good
  model; its code is too tied to the language server to take over as it is.
- Neither approach evaluates compile-time code. Needs 2 and 3 stay
  approximations in every option. They belong in the shared layer as explicit
  "known / unknown" answers, with "unknown" meaning "do not report".

## How the evidence was collected

- Compiler sources: release tags `0.15.2`, `0.16.0` and `0.17.1` of
  <https://codeberg.org/ziglang/zig>. A path such as `src/main.zig` below means
  that file at each of the three tags unless a tag is named.
- ZLS sources: tags `0.15.1`, `0.16.1` and `0.17.1` of
  <https://github.com/zigtools/zls>.
- Commands were run with release builds of Zig 0.15.2 and 0.16.0 from nixpkgs
  and 0.17.1 from Homebrew, on macOS (aarch64), on this program of two files:

```zig
// t.zig
const std = @import("std");
const other = @import("other.zig");

fn Pair(comptime T: type) type {
    return struct { a: T, b: T };
}

fn onlyComptime(comptime n: usize) usize {
    return n * 2;
}

const table_len = onlyComptime(4);

fn leak() *const [8]u8 {
    const buf: [table_len]u8 = @splat(0);
    return &buf;
}

pub fn main() void {
    var p: Pair(u16) = .{ .a = 1, .b = 2 };
    p.a += 1;
    const w = other.make();
    const q = w.inner.count;
    var r = leak();
    _ = &r;
    std.debug.print("{d} {d} {d}\n", .{ p.a, q, r[0] });
}

// other.zig
pub const Inner = struct { count: u32 };
pub const Wrapper = struct { inner: Inner };

pub fn make() Wrapper {
    return .{ .inner = .{ .count = 7 } };
}
```

## 1. What the compiler exposes after semantic analysis

The result is the same for 0.15.2, 0.16.0 and 0.17.1 unless a row says otherwise.

| Candidate | Finding | Evidence |
| --- | --- | --- |
| `--verbose-air`, `--verbose-intern-pool`, `--verbose-generic-instances` | The flags are accepted and print nothing in a release build. | The dump is guarded by `build_options.enable_debug_extensions` (`src/Zcu/PerThread.zig`, `src/Compilation.zig`); `src/Air/print.zig` asserts the option at compile time. `build.zig` sets it to "the compiler is a debug build" by default; `bootstrap.c` and `stage1/config.zig.in` set it to `false`. Observed: `zig build-obj t.zig -fno-emit-bin --verbose-air` exits 0 with no output on all three releases. |
| `zig ast-check -t`, `zig dump-zir` | Not available in a release build. ZIR is untyped in any case. | Observed on all three: `error: -t option only available in builds of zig with debug extensions`. `lib/std/zig/Zir.zig`: "Astgen.zig converts AST nodes to these untyped IR instructions." |
| Incremental compilation (`-fincremental`, `zig build --watch`) | It changes how the compiler rebuilds, not what it reports. There is no query interface. | `-fincremental` is accepted (`src/main.zig`) and produces the same outputs. `--debug-incremental` needs debug extensions (`src/main.zig`: "Zig was compiled without debug extensions"). |
| Compiler protocol (`--listen=-`, `std.zig.Server` / `std.zig.Client`) | The messages carry errors, output paths, test and fuzzing data. None carries a type or a declaration. | The `Tag` enums in `lib/std/zig/Server.zig` and `lib/std/zig/Client.zig`: `zig_version`, `error_bundle`, `emit_digest`, `test_metadata`, `test_results`, `file_system_inputs`, `coverage_id`, `fuzz_start_addr`, `time_report`; 0.16.0 adds `test_started` and two fuzzing messages. |
| Build system protocol (0.17.1 only) | `zig build --listen=-` reports the build configuration (steps, modules, targets) and build progress. It is useful to find root modules and import tables, and holds no types. | The `bsp_*` and `config` messages in `lib/std/zig/Server.zig` at `0.17.1`; `tools/bsp.zig` at `0.17.1`. Not present at `0.15.2` and `0.16.0`. |
| Autodoc (`-femit-docs`) | The output is the source files plus a WebAssembly program that analyzes them in the browser, on the syntax tree. The compiler adds no Sema result. | Observed on all three: the output directory holds `index.html`, `main.js`, `main.wasm` and `sources.tar` (527 files on 0.16.0, among them `t/t.zig` and `std/...`). `lib/docs/wasm/Walk.zig` works on `std.zig.Ast`. |
| Error bundle | Compile errors only. A `@compileLog(@TypeOf(x))` inserted into a copy of the source prints resolved types and values, for example `@as(type, other.Wrapper), @as(type, u32), @as(usize, 8)`. | Observed on 0.17.1. It needs a rewritten source and one compilation per probe, and it only works in code that the build reaches. It is a debugging trick, not an interface. |
| Debug information (`-femit-llvm-ir`, or DWARF of a built artifact) | The only typed output of a release compiler. See below. | Observed on all three releases. |

### What debug information contains

`zig build-obj t.zig -fno-emit-bin -femit-llvm-ir=t.ll` succeeds on all three
releases without linking. For the test program it gives:

- runtime locals with their line and resolved type, also across files and
  through a generic type:
  `DILocalVariable(name: "p", ... line: 20, type: ...)` with the type named
  `t.Pair(u16)`; `w` has `other.Wrapper`; `q` has `u32`; `r` has `*const [8]u8`
- an indirect sign of compile-time-known memory: in `leak`, the local `buf` is
  declared on a global constant (`#dbg_declare(ptr @__anon_..., ...)`), not on a
  stack slot
- nothing for `onlyComptime` and `table_len`: a function or constant that is only
  used at compile time does not reach code generation

Its limits:

- It needs a compilation without errors. A program with one type error
  produces no `.ll` file at all (observed on 0.17.1).
- It covers only analyzed code. An unreferenced function, with its locals, is
  absent (observed on 0.17.1 with an extra uncalled function). Zig analyzes declarations
  lazily, so this is by design. A library without tests that call every function
  is mostly invisible.
- "Absent" has two meanings that cannot be told apart: only called at compile
  time, or never referenced.
- A variable is identified by name and line. There are no types of expressions,
  field accesses or call results that are not stored in a named local.
- The result is valid for one target and one set of build options.
- The file is large: 304,398 lines of LLVM IR for the test program on 0.16.0.
- `-femit-llvm-ir` needs a compiler that is built with LLVM (`src/main.zig`
  usage text: "requires LLVM extensions").

## 2. Stability across releases

Nothing that holds Sema results is a stable interface.

- AIR, the InternPool and Sema are internal to the compiler and change a lot
  between releases: `src/Air.zig`, `src/Air/`, `src/Sema.zig` and
  `src/InternPool.zig` differ by about 34,000 changed lines between `0.15.2` and
  `0.16.0`, and by about 12,000 between `0.16.0` and `0.17.1`
  (`git diff --shortstat`). The text of the AIR dump has no schema; it is
  written for compiler developers (`src/Air/print.zig`).
- The compiler protocol is versioned by the Zig version only (`zig_version`
  message), and its message set grew in each of the three releases.
- The build system protocol exists in one of the three releases.
- Debug information is the most stable candidate, because its format (DWARF,
  LLVM metadata) is defined outside Zig. What Zig puts into it, such as the type
  names or the global behind `buf`, is not a documented contract. This is an
  inference: no statement about it was found in the sources.

Zwanzig embeds the parser of the compiler that builds it (`src/compat.zig`), so
one zwanzig binary matches one Zig release. A compiler-output option would add
a second coupling: the `zig` executable found at run time must be the same
release.

## 3. How other tools get types

### ZLS

ZLS resolves types with its own analyser on the syntax tree. It does not use
Sema.

- The analyser is `src/analysis.zig` ("The ZLS analysis backend", 7,007 lines at
  `0.17.1`), with scopes and declarations in `src/DocumentScope.zig` (1,324),
  files and imports in `src/DocumentStore.zig` (1,638), syntax helpers in
  `src/ast.zig` (1,866) and a value store in `src/analyser/InternPool.zig`
  (5,362). The total is about 17,000 lines; zwanzig's `src/` has about 48,500.
- Its `Type` is a union of pointer, array, tuple, optional, error union,
  container, function, `type_parameter`, `anytype_parameter`, `either` (one type
  per branch of a condition) and an InternPool index for primitive types and
  values. A flag `is_type_val` separates "the type `u32`" from "a value of type
  `u32`".
- Generic types are resolved without evaluation. For a function that returns
  `type`, ZLS takes the single `return` statement and binds the type parameters
  (`resolveReturnValueOfFuncNode`, `resolveGenericType`). The comment in the
  source says: "If this is a type function and it only contains a single return
  statement that returns a container declaration, we will return that
  declaration."
- It does not evaluate compile-time code. The README at `0.17.1` says: "ZLS
  supports most language features, including simple type function support ...
  Support for comptime and semantic analysis is Work-in-Progress." A compile-time
  interpreter existed and was removed in July 2024 (commit "remove the comptime
  interpreter"). `src/analyser/README.md` says about the newer backend: "Only a
  fractions of this code is being used."
- It has no query for "is this value known at compile time" or "is this function
  only called at compile time". This is inferred from a search of
  `src/analysis.zig` at `0.17.1`, which finds no such function.
- For the build configuration (module names, import tables, include
  directories), ZLS 0.15.1 and 0.16.1 run `zig build` with their own build runner
  (`src/build_runner/`, `BuildConfig` in `shared.zig`). ZLS 0.17.1 uses the
  build system protocol (`src/bsp.zig`). The standard library is found through
  the Zig library directory. `src/DocumentStore.zig` builds the path of `std` from that directory, so a
  project without `build.zig` still gets relative imports and `std`. That last
  point is inferred from the code, not tested.
- One ZLS release supports one Zig release: `build.zig.zon` at `0.16.1` has
  `minimum_zig_version = "0.16.0"`, at `0.17.1` it has `"0.17.0"`. The cost per
  Zig release differs a lot: `src/` changed by about 16,500 lines between
  `0.15.1` and `0.16.1`, and by about 9,000 between `0.16.1` and `0.17.1`. These
  numbers include feature work.
- License: MIT (`LICENSE`), so both the approach and the code may be used with
  the copyright notice.

Is the code usable in zwanzig? Not as a dependency or a copy:

- It is written for one `std.zig.Ast`. Zwanzig compiles against three, so every
  syntax-tree access would need the wrappers of `src/compat.zig`.
- It is built around the language server: `DocumentStore` handles, URIs, an
  arena per request, and tolerance for half-written code.
- Zwanzig already has the parts that ZLS would bring first: scopes
  (`VarResolver`), declared types (`TypeContext`, and the private resolver in
  `stack_escape_engine.zig`) and an import resolver
  (`src/analysis/import_resolver.zig`).

The design is usable, and single functions can be adapted under the MIT
license.

### zlint

[zlint](https://github.com/DonIsaac/zlint) (MIT) also does its own analysis. The
header of its `src/Semantic.zig` says: "We are intentionally not using Zig's
AIR. That format strips away dead code, which may be in the process of being
authored. Instead, we perform our own minimalist semantic analysis of an entire
zig program." It builds symbols and scopes per file and has no resolved types.

No tool was found that reads Sema results from a release compiler.

## 4. What each option needs from the user

| | A. Compiler output (debug information) | B. Syntactic resolver like ZLS (issue #200) | C. Current approach |
| --- | --- | --- | --- |
| `zig` installed, same release as zwanzig | yes | only to find `std`, and only if types from `std` are wanted | no |
| `build.zig` or a root file | yes, to know what to compile | no; optional for named modules | no |
| Target and build options | yes; the result is valid for one set | no | no |
| Successful compilation | yes | no; the file must parse | no; the file must parse |
| Run time cost | one compilation per root module, plus reading a large file | parsing of imported files | none |
| Need 1: resolved types across files | named runtime locals, parameters and functions in reached code; no expressions | declared and simply inferred types, fields, call results, single-return generic types; not types computed at compile time | within one file, in one checker |
| Need 2: compile-time-known value | indirect and undocumented | syntactic classifier, shared by all checkers | syntactic classifier, private to each checker |
| Need 3: function only called at compile time | not answerable: "absent" also means "unreferenced" | approximation from the call sites in the analyzed files; unknown for a public function of a library | not available |
| Works on code that does not compile, and on unreferenced code | no | yes | yes |
| Maintenance per Zig release | follow what the compiler emits; undocumented | follow `std.zig.Ast` changes, which zwanzig does already | as today |

## Consequences for issue #200

The four steps of issue #200 are the right plan. This spike adds the following
points to it.

- **Type model.** A resolved type should be a value, not text: the kinds of
  ZLS's `Type` are a tested list. The `is_type_val` flag removes the need for
  `isTypeValued` style checks. `TypeInfo.type_str` should go.
- **Generic types.** The single-`return` rule with bound type parameters covers
  `fn Pair(comptime T: type) type` without an evaluator.
- **Unknown is a result.** A type computed at compile time (`@Type`, a `switch`
  on the target, a call of an arbitrary compile-time function) stays unknown.
  Each checker must treat unknown as "no report". ZLS's `either` type is the
  model for conditions with a small number of branches.
- **`std`.** Types of the standard library need its sources. The import resolver
  only sees the files that zwanzig is given. An option that points to the Zig
  library directory is the smallest way to add them; it is a separate decision
  and needs the user's `zig` to match zwanzig's frontend.
- **Need 3** needs the call sites of the whole program. It fits the project-wide
  pass that `unused-decl` has, not the per-file layer.
- **Debug information as a test oracle.** A script can compile a corpus, read
  the types of named locals from the LLVM IR, and compare them with the answers
  of the syntactic resolver. That measures the resolver without making the
  compiler a requirement for users. This is an idea for later, not part of the
  recommendation.

## Not verified

- The official release archives from ziglang.org were not run. The absence of
  debug extensions in them is inferred from the default in `build.zig` and from
  the three release builds that were run (nixpkgs and Homebrew).
- DWARF of a linked executable was not read; the LLVM IR debug metadata, from
  which it is generated, was. Zig 0.15.2 cannot link on the test machine.
- Debug information of the self-hosted (non-LLVM) backends was not compared with
  the LLVM one.
- ZLS was read, not run. Its precision on the cases behind the recent
  `stack-escape-engine` fixes was not measured.
- No statement of the Zig project about a future interface for tools was looked
  for.
