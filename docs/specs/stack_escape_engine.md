# Stack Escape Engine Checker Spec

## Summary
Add a new engine-based checker, `stack-escape-engine`, that detects stack-backed
pointers/slices escaping the current function scope or async/thread lifetime.
The initial target is the Architect bug pattern:

- stack-allocated argv array literal (`&.{ ... }`) passed to
  `std.process.Child.init`
- `Child` passed to `std.Thread.spawn`
- thread is detached or not provably joined

The checker should emit a single diagnostic with two source locations:
the capture site (primary) and the origin site (secondary).

## Goals
- Catch stack-backed pointer/slice escapes into:
  - returned values
  - stored values (container or captured by return/receiver/global)
  - thread/async lifetimes
- Use AST patterns for origin tracking, with the syntactic type information of
  `TypeContext` when available to avoid false positives on compile-time array
  literals
- Provide configurable escape models in `.zwanzig.json`
- Hard-code a minimal stdlib list in v1

## Non-goals
- Precise lifetime analysis across arbitrary interprocedural flows
- Full escape analysis for heap-backed ownership correctness
- Cross-file flow tracking (initially in-file)

## Terminology
- Origin: where a value was created (stack temp, static, heap, unknown)
- Escape: a use that causes the value to outlive the current function scope
- Capture site: the call or return where the escape happens
- Origin site: the AST node where the stack-backed value is formed

## Rule Identity
- Rule id: `stack-escape-engine`
- Severity: `err`

## Detection Overview
We track origins for values (variables and expressions) and report when a
stack-backed origin reaches a configured escape sink.

High-level flow (per function):
1. Build CFG and analyze calls and assignments.
2. Track origins for expressions and variables.
3. Detect escape sinks and apply models.
4. If a stack origin reaches an escape sink on any path, emit a diagnostic with
   capture-site and origin-site locations.

## Origin Classification

### Stack-backed (definite)
Mark an expression as stack-backed if it is:
- `&.{ ... }`, `&[_]T{ ... }`, `&[N]T{ ... }` with any non-comptime element
- `&local_array`, `&local_struct`, or slice derived from a local array
- Slice derived from the above (e.g., `buf[0..]`)

A local array used by value (`return buf;`, `.{ buf }`, `const copy = buf;`) is a copy and
is not stack-backed. Only a pointer or slice that borrows the array's storage is.

### Static (safe)
Mark as static if:
- Address-of array literal where all elements are compile-time constants
  (string literal, number literal, enum literal, `comptime` param, or a
  declaration that `TypeContext` classifies as a constant)
- Address-of global constants or globals with static storage

### Heap (safe)
Mark as heap if derived from:
- allocator calls (recognized by config `resource_models` of kind `alloc`)
- common allocator patterns (e.g., `allocator.alloc`, `allocator.dupe`, `std.fmt.allocPrint`)
- `std.heap.*_allocator` values when used as allocators
- allocators obtained with `x.allocator()` when `x` outlives the function: a
  parameter, a field of one, or a global

An allocator obtained with `x.allocator()` from a variable of the function is
not a source of heap memory, because it may hand out memory of the frame. Its
memory has the origin of the buffer when `x` is a `FixedBufferAllocator` made
over a known buffer, and an unknown origin otherwise. The same holds for a
local that holds such an allocator, whatever its name.

### Unknown
Fallback when origin cannot be inferred. Unknown should not trigger diagnostics
unless the origin is later proven stack-backed by propagation.

### Type information usage
If type info is available, use `TypeContext` for const/decl classification.
Array literal element checks still use AST heuristics plus comptime parameter
detection. The type information is read from the syntax tree; the checker has
no result of the compiler's semantic analysis.

## Propagation Rules
Track origin through:
- assignments and variable declarations
- simple field access and indexing
- struct/array initializers (propagate element origins)
- slices and `@ptrCast`-like wrappers
- address-of and deref

Origins are kept per storage path: a variable (`h`) or a struct field chain
under it (`h.inner.ptr`), up to four fields deep. A path without an entry
inherits the origin of its nearest ancestor. Reading a field uses that field's
origin; reading the whole value merges the origins of all paths under it. An
assignment to a path replaces the origins under it only when no alias can
observe the old value: the root is a local struct held by value, every step is
a resolved struct type, and the local's address is never taken (by `&`, slicing
or a method call). Otherwise the new origin is joined with the old one. All
elements of an array, or of the memory a slice or pointer reaches, share one
element path (`hs[].ptr`): a write through an element joins into it and leaves
the origin of the array, slice or pointer itself unchanged. The fields of a
union share storage, so a read or write of a union field uses the path of the
union. At control-flow merges each path takes the join of its origins on all
incoming edges, and nodes are visited in reverse postorder. The join keeps the
earliest origin token of a kind, so its result does not depend on the order of
its inputs.

Taking the address of a field (`&h.inner.n`) or element (`&h.items[0].n`)
points into the frame when every step holds its data by value. The declared
type of each step decides; for a field whose type does not resolve, the
variable's initializer does (a struct or array literal holds data by value, a
pointer or slice does not). A declared type comes from a type annotation, a
parameter, or the initializer: a method call on a container declared in the
same file gives its return type, and `orelse`, `.?` and `try` unwrap it. An
allocating method of an allocator gives a pointer (`create`) or a slice. When a
step goes through a pointer, the address takes the origin of the pointer
itself, not of what was stored through it.

Propagation should be depth-limited through helper calls (see below).

## Escape Sinks and Models
Escape behavior is modeled via:
- Hard-coded stdlib models (v1)
- Config-driven models in `.zwanzig.json`

Each escape model specifies:
- `fqn`: fully qualified name (highest priority)
- `method_name`: function or method name
- `receiver_type`: receiver type for method calls
- `param_indices`: which arguments are captured (0-based)
- `captures_into`: one of `return`, `receiver`, `global`, `thread`

Capture semantics:
- `return`: argument is stored in the returned value
- `receiver`: argument is stored in the receiver (like `list.append`)
- `global`: argument is stored in global/static storage
- `thread`: argument is captured by an async/thread and may outlive scope

## Thread Heuristics
`captures_into = thread` is an escape unless the analysis can prove that
`join()` is called on all paths to function exit for the thread value.

Best-effort definition of "join guaranteed":
- `join()` post-dominates the spawn call in the CFG
- no `detach()` is called on the thread value before `join()`
- for `try std.Thread.spawn(...)`, ignore the `try_error` edge from the spawn
  site (no thread is created on the error path)
 - joins on all branches count as guaranteed if no path reaches function exit
   without passing through at least one `join()` call
- a `defer` whose body calls `join()` unconditionally counts as a `join()` at
  the `defer` statement: every exit after the statement runs the body. An
  `errdefer` does not count, because it runs on error exits only. Neither does
  a `join()` in a labeled `defer` block (a `break` can skip it), in the handler
  of a `catch`, or on a handle declared with `var` (the `defer` joins the thread
  the handle holds on scope exit, which a reassignment can change)

If post-dominator calculation is not available, use a conservative
approximation:
- Compute all paths from spawn to any exit; if any path lacks `join()`, treat as
  escape

## Interprocedural Depth
Track through helper functions up to a configurable depth.
- Default: 3
- Depth counts only direct helper calls
- Struct/field wrapping does not increase depth

Implementation note:
- Use function summaries or shallow inlining to propagate origins through small
  wrappers.
- If the depth limit is exceeded, stop propagating and treat origin as unknown.

## Hard-coded stdlib models (v1)
- `std.process.Child.init`:
  - `param_indices = [0]`, `captures_into = return`
- `std.Thread.spawn`:
  - `param_indices = [2]` (argument tuple), `captures_into = thread`

- View functions, whose result points into an argument, with
  `captures_into = return`:
  - `std.fmt.bufPrint`, `bufPrintZ`, `bufPrintSentinel`, `std.ascii.lowerString`,
    `upperString`: `param_indices = [0]`, the result is a slice of bytes
  - `std.fs.path.basename`, `basenamePosix`, `basenameWindows`, `extension`,
    `stem`: `param_indices = [0]`, a slice of bytes
  - `std.mem.sliceTo`, `span`: `param_indices = [0]`, a slice of the argument's
    elements
  - `std.mem.trim`, `trimStart`, `trimEnd`, `trimLeft`, `trimRight`:
    `param_indices = [1]`, a slice of the type in the first argument
  - `std.mem.asBytes`: `param_indices = [0]`, a pointer to an array of bytes
  - `std.mem.sliceAsBytes`: `param_indices = [0]`, a slice of bytes
  - `std.mem.bytesAsSlice`, `bytesAsValue`: `param_indices = [1]`, a slice of,
    or a pointer to, bytes read as the type in the first argument

The list holds the names of all supported Zig releases, so some entries exist
in only one of them.

A view function is matched by the declaration its callee names, not by the text
of the call: `std.<namespace>.<name>`, through any alias of `std`, of the
namespace or of the function. A config model is matched first.

Each view function carries the shape of its result, because the result type is
declared in the standard library, where the syntactic type resolution cannot
see it. The shape tells which reads through the result copy data that cannot
point into the viewed memory: the length of a slice, a byte, an element whose
type is made of scalars. A value that `bytesAsSlice` or `bytesAsValue` reads
from bytes has no known origin, unless its declared type is a pointer or slice:
then it keeps the origin of the view, as an element of any other slice does.
The shape also gives the indirection of a local that holds a view, so the
address of a field or element reached through it takes the origin of the view.

A function belongs in the list when its result is the view itself. One that
returns an optional or an iterator needs propagation through `orelse`, payload
captures or method calls, which the origin of one argument does not give.

Note: we keep this minimal initially; all other models should be defined via
config.

## Config Schema (in .zwanzig.json)
Add a new top-level field:

```
"escape_models": [
  {
    "fqn": "std.process.Child.init",
    "param_indices": [0],
    "captures_into": "return"
  },
  {
    "method_name": "append",
    "receiver_type": "std.ArrayList",
    "param_indices": [0],
    "captures_into": "receiver"
  }
]
```

Rules:
- `fqn` takes precedence when present.
- At least one of `fqn`, `method_name`, or `receiver_type` must be present.
- `captures_into` is required.

## Diagnostics
Single diagnostic with two locations:
- Primary: capture site (call or return)
- Secondary: origin site (stack allocation / literal)

Suggested message:
"Stack-backed value escapes via <capture>, origin at <line:col>."

Implementation requires extending `Diagnostic` to carry an optional secondary
location, and updating formatters (text/json/sarif) accordingly. SARIF should
map secondary location to `relatedLocations`.

## Tests
Add fixtures under `test/fixtures/stack_escape_engine/`:
- `child_init_thread_detach.zig` (positive)
- `argv_in_thread_ok.zig` (negative)
- `static_argv_ok.zig` (negative)
- `heap_argv_ok.zig` (negative)
- `thread_join_ok.zig` (negative)
- `helper_wrap_depth_ok.zig` (depth limit)

Wire in fixture runner test under `test/fixture_tests.zig`.

## Documentation
- Update `docs/RULES.md` with the new checker, scope, and config.
- Update `README.md` with a brief mention of the new checker.

## Rollout
- Default enabled, same as other engine checkers.
- If too noisy, allow suppressions via existing suppression mechanism.
