# Rules and checkers

Zwanzig has AST/token rules (legacy `Rule` interface) and checker-based passes (`Checker` interface). Both share the same namespace for `--do`/`--skip` filtering.

## Rules (Rule interface)

### dupe-import

Flags duplicate `@import` statements that repeat the same full import path (module string plus any chained field access), usually from copy-paste mistakes or forgotten refactoring.

**Bad:**
```zig
const std = @import("std");
const mem = @import("std");  // Duplicate import of "std"
```

**Good:**
```zig
const std = @import("std");
const mem = std.mem;  // Use the already imported std
```

### todo

Finds comments that start with `TODO`: line comments (`//`) and doc comments (`///`, `//!`). Matching is case-insensitive (`TODO`, `todo`, etc.). Text in a string literal, a character literal or a quoted identifier is not a comment, so `"// TODO"` is not reported. A comment inside commented-out code counts, as in `// run(); // TODO: restore`. The rule reads the text of the file, so it also works on a file that does not parse.

**Example:**
```zig
fn processData(data: []const u8) void {
    // TODO: implement error handling
    _ = data;
}
```

Produces a hint with the TODO's message. If no message is provided (e.g. `// TODO:`), the rule reports a default message.

### file-as-struct

Enforces naming conventions based on whether a file acts as a struct (has top-level fields):

- Files with top-level fields should have a capitalized file name (e.g., `MyType.zig`)
- Files without top-level fields should have a lowercase file name (e.g., `utils.zig`)

**Bad (struct-like file with lowercase name):**
```zig
// mytype.zig - should be MyType.zig
count: usize,
name: []const u8,

pub fn init() @This() {
    return .{ .count = 0, .name = "" };
}
```

**Good (struct-like file with capitalized name):**
```zig
// MyType.zig
count: usize,
name: []const u8,

pub fn init() @This() {
    return .{ .count = 0, .name = "" };
}
```

**Bad (module file with capitalized name):**
```zig
// Utils.zig - should be utils.zig
const std = @import("std");

pub fn helper() void {
    std.debug.print("Hello\n", .{});
}
```

**Good (module file with lowercase name):**
```zig
// utils.zig
const std = @import("std");

pub fn helper() void {
    std.debug.print("Hello\n", .{});
}
```

### unused-decl

Detects unused container-level `const`, `var`, and `fn` declarations that aren't exported. The per-file check is conservative:
- Exported (`pub`) declarations are ignored during default per-file analysis (they may be used externally)
- `export` and `extern` declarations are ignored (they may be used by other compilation units)
- Underscore-prefixed names (e.g., `_unused`) are ignored (explicit opt-out)
- Special names like `main` and `panic` are ignored (entry points)
- A member access counts as a use when it may name the declaration: `self.helper()` with `const Foo = @This();`, `value.helper()` on a value whose type is not known in a file that is a struct, and a decl literal such as `.fast` for `const fast: Options = ...` in `Options`
- An access through `anytype`, a `comptime T: type` parameter or any other value whose type is not known counts as a use of each declaration with that name in the containers of the file
- A field of an enum or a union with the name of a declaration (`enum { red }` beside `const red = 1;`) is not a use

When `unused-decl` is enabled and more than one file is analyzed, zwanzig also runs a project pass over all analyzed files. That pass reports public top-level declarations that are not referenced by any other analyzed file, while ignoring `build.zig`'s `build` entrypoint, package API roots discovered from `root_source_file` in analyzed or workspace `build.zig` files, and alias-style re-exports to avoid library facade noise. Declarations exposed through another used public declaration's type, signature, field, initializer surface, typed receiver method call, or result-location method call are treated as used.

The project pass follows imports, aliases of files (`const windows = os.windows;`), re-exports of any length and conditional imports. An `@import` path is relative to the directory of the importing file. When the receiver of an access is not known, as for `anytype`, a type parameter or a field of a generic type, the access counts as a use of the declarations with that name in every file. The same is true for a literal such as `.init(1)` or `.empty` where the expected type is not known, when the declaration gives an instance of its file. Members of `std`, of a `@cImport` and of slices are known and do not count, but the result of a call of `std` is not known. So the pass does not report an unused declaration when an unknown value has a member with the same name, and it does not see a use through `@field`, nor a function that only `std` calls by its name, such as `format`, or `hash` and `eql` of the context of a hash map.

The project pass reads only the analyzed files. A file that `--exclude` or the `exclude` config key keeps out of the scan does not count as a user, so a public declaration that only excluded files use is reported.

**Bad:**
```zig
const unused_value = 42;  // Never used

fn unused_helper() void {}  // Never called

pub fn main() void {
    // ...
}
```

**Good:**
```zig
const config = 42;

fn helper() void {}

pub fn main() void {
    _ = config;
    helper();
}
```

### unused-parameter

Detects function parameters that are never referenced.

- Parameters starting with `_` are ignored (explicit opt-out)
- A read anywhere in the body counts as a use, including the value or a target of a destructuring declaration (`const a, const b = .{ n, n + 1 };`, `p.a, p.b = .{ n, 2 };`)
- A use in a type counts: the type of a later parameter, the return type, an array length (`[n]u8`), a field type of a returned `struct`
- A use as a range bound (`for (0..n)`) or as the value of a `break` counts
- A parameter that a function or a container declared in the body captures (for example a comptime parameter used by a method of a returned `struct`) counts as used, unless the name refers to another declaration there, such as a parameter or a local of the same name
- A field, a label or an enum value of the same name is not a use

**Bad:**
```zig
fn add(unused: i32, value: i32) i32 {
    return value + 1;
}
```

**Good:**
```zig
fn add(value: i32) i32 {
    return value + 1;
}
```

### unreachable-code

Detects code after an unconditional terminator (`return`, `unreachable`) or after fully terminating branches (`if`, `switch`, `while`).

**Bad:**
```zig
fn foo() void {
    return;
    const x = 42;  // Unreachable - after unconditional return
}

fn bar(x: i32) void {
    if (x > 0) {
        return;
    } else {
        return;
    }
    const y = 10;  // Unreachable - both branches return
}
```

**Good:**
```zig
fn foo() void {
    const x = 42;
    return;
}

fn bar(x: i32) void {
    const y = 10;
    if (x > 0) {
        return;
    }
}
```

### empty-defer

Flags empty `defer {}` blocks. A block with a comment is not empty: the comment says why there is nothing to do.

**Bad:**
```zig
fn foo() void {
    defer {}  // Empty defer - does nothing
}
```

**Good:**
```zig
fn foo() !void {
    var file = try std.fs.cwd().openFile("test.txt", .{});
    defer file.close();
}
```

### empty-errdefer

Flags empty `errdefer {}` blocks. A block with a comment is not empty: the comment says why there is nothing to do.

**Bad:**
```zig
fn foo() !void {
    errdefer {}  // Empty errdefer - does nothing
}
```

**Good:**
```zig
fn foo() !void {
    var allocator = std.heap.page_allocator;
    var buffer = try allocator.alloc(u8, 1024);
    errdefer allocator.free(buffer);
    // ...
}
```

### errdefer-without-error

Reports an `errdefer` in a function that cannot return an error. It never runs. The compiler accepts it, and the resource leaks when the function leaves early.

**Bad:**
```zig
fn read(allocator: std.mem.Allocator) ?[]u8 {
    const buf = allocator.alloc(u8, 4) catch return null;
    errdefer allocator.free(buf); // never runs
    if (buf[0] == 0) return null; // leaks `buf`
    return buf;
}
```

**Good:**
```zig
fn read(allocator: std.mem.Allocator) ?[]u8 {
    const buf = allocator.alloc(u8, 4) catch return null;
    if (buf[0] == 0) {
        allocator.free(buf);
        return null;
    }
    return buf;
}
```

The rule reads the return type of the innermost function around the `errdefer`, also through aliases. It reports a scalar, a pointer, a slice, an array, `void`, `type`, a container, and an optional of one of these. It reports nothing for an error union, an error set or an optional of one, and nothing for a type that zwanzig cannot find, such as a generic `T` or a type of another package.

`errdefer unreachable;`, `errdefer comptime unreachable;`, and an `errdefer` with only `@compileError` or `@panic` are not reported: they state that no error follows. An `errdefer` in a `test` is not reported either.

### shadowed-variable

Detects variable shadowing across scopes, including payloads (if/for/while/switch/catch/errdefer).

Notes:
- Underscore-prefixed identifiers (e.g. `_x`, `_unused`) are ignored and may intentionally shadow.
- Every name of a capture counts, also the tag of `|value, tag|`, and `@"name"` is the same name as `name`.
- Declarations are found wherever a block or a container can stand: in a function body, in the continue expression of a `while`, in a type written in a variable declaration or a function signature, in the tag type of a container and in an operand of `asm`.
- A container starts over: its members and the code inside them are not compared with the names around the container.

**Bad:**
```zig
fn foo(x: i32) void {
    const x = 5; // Shadows parameter
    _ = x;
}
```

**Good:**
```zig
fn foo(x: i32) void {
    const value = 5;
    _ = x;
    _ = value;
}
```

### sentinel-alloc

Detects sentinel-terminated allocations that cause memory mismatch bugs when freed.

Sentinel-terminated allocations (e.g., `[:0]u8`) allocate `len + 1` bytes but the slice length is `len`. If stored in a non-sentinel type (`[]u8`), the sentinel info is lost and freeing causes an allocation size mismatch.

**Bad:**
```zig
fn readFile(allocator: std.mem.Allocator, file: std.fs.File) ![]u8 {
    // dupeZ allocates len+1 bytes but returns [:0]u8
    // If stored as []u8, freeing loses the +1 byte info
    const content = try allocator.dupeZ(u8, "hello");
    return content; // Type erased to []u8, size mismatch on free
}
```

**Good:**
```zig
fn readFile(allocator: std.mem.Allocator, file: std.fs.File) ![:0]u8 {
    // Preserve the sentinel type
    const content = try allocator.dupeZ(u8, "hello");
    return content;
}

// Or use non-sentinel allocation if sentinel isn't needed
fn readFileNoSentinel(allocator: std.mem.Allocator, file: std.fs.File) ![]u8 {
    const content = try allocator.dupe(u8, "hello");
    return content;
}
```

Allocations that the rule checks:
- `dupeZ` and `allocSentinel`
- `allocPrintSentinel`
- `allocWithOptions` and `readToEndAllocOptions` with a number or a character, or a constant that is one, as the sentinel

The rule reports the allocation when a slice without the sentinel receives it:

- The result of the call goes into a variable, field, element, `@as` target or return type that is such a slice, or into a `std` container of such slices with a method like `append` or `put`. An alias and an optional of the type count too.
- The result takes its type from another branch that is such a slice, as in `a.dupeZ(u8, x) catch fallback` with `fallback: []u8`.
- A local keeps the sentinel, but the function returns its value, or a part of it, as such a slice. Or the function stores the value in a field, a global, an element or a container of such slices, and does not free the local.
- A copy of the local with a type such as `[]u8` is freed, and the local is not. A function of the same file that always frees its parameter counts as a `free`.

```zig
const path_z = try allocator.dupeZ(u8, path);   // not reported: the local frees it
defer allocator.free(path_z);
const view: []const u8 = path_z;

const content = try allocator.dupeZ(u8, "hi");  // reported: the caller gets a []u8
return content;
```

A use of the local that the rule does not know ends the search without a report. Known uses are the ones above, a read of `len` or of an element, a loop, a comparison, `@memcpy` and `@memset`, an argument of a function of the same file that only reads it, and of some functions of `std`, such as `std.debug.print` and `std.mem.eql`. An argument of an `extern fn` counts as known only when the function also returns the value, because C code can keep or free the pointer. So `&s`, `s.ptr[0..n :0]` or `s.len += 1` give no report.

Also not reported:

- An allocator that the rule does not know. It knows a parameter or a field of the type `std.mem.Allocator`, `std.testing.allocator`, and `page_allocator`, `c_allocator`, `raw_c_allocator`, `smp_allocator` and `wasm_allocator` of `std.heap`. It does not know the result of a call, such as `gpa.allocator()`, or an allocator in a `var`.
- An allocator with `arena` in its name or path. An arena frees all its memory at once.
- A type that comes only from another branch, when the condition is not read from a `var` or from a parameter of a function that is not `inline`. The condition can be known at compile time, and then the branches do not share a type.
- `free(s[0..n])`, and a local with an explicit type such as `[:0]u8`.

The rule does not see code that restores the sentinel of a field, an element or a global before it frees the memory. Suppress the report there, or give the field a type with the sentinel.

Without a config file and without `--do`/`--skip`, the rule is skipped.

### deinit-lifecycle

Detects two lifecycle patterns that often produce double-cleanup bugs during error unwind:

- **Warning:** the same cleanup call (for example, `x.deinit()`) is registered in both `defer` and `errdefer` within the same block. Calls are the same when receiver, method and arguments match: `defer allocator.free(a)` with `errdefer allocator.free(b)` releases two different objects and is not reported.
- **Hint:** a cleanup call such as `x.deinit()` or `x.close()` is followed later in the same block by `x = try ...`, while a deferred cleanup for the same method is active. Any intervening statements are allowed, as long as the receiver is not assigned a new value first.

The hint does not trigger when:

- The reinitialization is infallible (`x = make()`), since no error unwind can occur.
- The receiver is assigned a non-`try` value before the `try` assignment, resetting it to a valid state.
- The active deferred cleanup uses a different method than the direct call (`defer x.close()` with `x.deinit()` does not match).

Receiver matching handles simple variables and field chains such as `holder.value.deinit()`, so lifecycle checks apply to cleanup methods on nested resources as well as local variables.

**Bad (warning):**
```zig
fn run() !void {
    var value = Obj{};
    errdefer value.deinit();
    defer value.deinit(); // same cleanup also in errdefer
}
```

**Potentially risky (hint), applies to any cleanup method:**
```zig
fn run() !void {
    var stream = Stream{};
    defer stream.close();
    stream.close();
    stream = try reopen(); // if reopen() fails, defer calls close() on already-closed stream
}
```

**Allowed — infallible reinit:**
```zig
fn run() !void {
    var value = Obj{};
    defer value.deinit();
    value.deinit();
    value = makeObj(); // no try, no error unwind possible
}
```

**Allowed — non-try assignment before try:**
```zig
fn run() !void {
    var value = Obj{};
    defer value.deinit();
    value.deinit();
    value = makeObj();        // resets receiver to a valid state
    value = try makeObjFallible(); // no double-deinit risk now
}
```

### identifier-style

Enforces the naming conventions of the [Zig style guide](https://ziglang.org/documentation/master/#Names):

- Types and other type-valued names: PascalCase. This covers:
  - functions whose return type is `type` (`fn ArrayList(comptime T: type) type`), and parameters that are such functions;
  - parameters of type `type`, with or without `comptime` (`T: type`);
  - constants and payloads that hold a type, local or container-level (`const Child = @typeInfo(P).pointer.child;`, `inline for (.{ u8, u16 }) |T|`, `if (maybe_type) |Inner|`, `switch (T) { u8 => |Int| ... }`); a C-style `*_t` name is also accepted.
- Callables: camelCase. This covers functions, and parameters, payloads and constants that hold a function (`comptime lessThan: fn (u8, u8) bool`, `if (self.on_end) |onEnd| onEnd();`). A function whose every `return` gives a struct with no fields (a namespace, as `std.log.scoped` does) may also use camelCase. A callable parameter, payload or constant may also use snake_case.
- Other variables, constants, parameters and payloads: snake_case (lowercase); SCREAMING_SNAKE_CASE only when mirroring established external conventions (e.g., `std.posix.ENOENT`)
- Namespaces (a struct or an imported file without fields) may use snake_case or PascalCase
- An underscore between two digits separates numbers in a PascalCase name (`Sha3_256`)
- Quoted identifiers (e.g., `@"weird-name"`) are exempt from these checks
- Names that the author cannot choose are exempt:
  - the name of an `extern` or `export` variable, constant or function, which is a linker symbol (`extern var kCFAllocatorDefault`). A Zig alias of such a symbol is checked, and so are the parameters of an `export fn`;
  - the `pub` root declarations that `std` looks up by a name outside the style: `DllMain`, `EfiMain`, `WinMain`, `WinMainCRTStartup`, `std_options_FilePermissions`, `std_options_cwd`, `std_options_elf_debug_info_search_paths`, and `PATH_MAX` and `NAME_MAX` of `pub const os`;
  - a constant that re-exports a declaration under its own name (`pub const uint8_T = c.uint8_T;`). The name is checked where it is declared.

What a name holds comes from the syntax and the declarations, also those of files imported by path: an annotation decides, then the initializer or the operand of the capture. Files of packages, including `std`, are not read. For a reference to a declaration that zwanzig does not find, the spelling of its name is read by the style guide: a lowercase name is a value and a camelCase name a function. A TitleCase or ALL-CAPS name may be a type or a value, and so may a `*_t` name. For these, and for every other constant whose kind it cannot tell, the rule accepts snake_case, camelCase and PascalCase. A constant annotated with a type that is not found may hold a function and may be camelCase. A runtime `var` cannot hold a type. A constant, parameter or payload that the file calls is callable.

The branches of an `if`, a `switch` or a labeled block and the elements of a tuple need not have one kind, so the kind is known only when each of them has it. A branch that is `void`, `{}`, `null`, `undefined` or never returns does not count. A SCREAMING_SNAKE_CASE constant also mirrors an external convention when one of the branches refers to such a name, or when an ALL-CAPS function computes it, as the port of a C macro does (`const TIOCEXCL = IOCTL.IO('t', 13);`).

A capture can hold a type when it comes from `inline for`, `inline while`, `if`, `switch`, or a loop under `comptime`, outside functions or in a function that returns `type`. When its kind is unknown there, PascalCase is accepted too.

A project that follows another convention chooses the accepted styles of a kind of name in the config file; see [CONFIG.md](CONFIG.md#identifier-style-naming-styles).

**Bad:**
```zig
const MaxValue = 10;

fn DoThing(BadParameter: ?i32) void {
    if (BadParameter) |Value| {
        _ = Value;
    }
}

fn wrapper(comptime t: type) type {
    const elem = @typeInfo(t).pointer.child;
    return struct { value: elem };
}
```

**Good:**
```zig
const max_value = 10;

fn doThing(good_param: ?i32) void {
    if (good_param) |value| {
        _ = value;
    }
}

fn Wrapper(comptime T: type) type {
    const Elem = @typeInfo(T).pointer.child;
    return struct { value: Elem };
}
```

### suspicious-expression

Reports code that compiles and is nearly always a typo. The rule compares expressions by their tokens.

**Bad:**
```zig
if (a.len == a.len and std.mem.eql(u8, a, b)) {}   // the same operand twice
if (c != ' ' or c != '\t') {}                      // always true
if (kind == .file and kind == .dir) {}             // always false
self.y = self.y;                                   // no effect
const n = if (wide) a + b else a + b;              // equal branches
if (x == 1) one() else if (x == 2) two() else if (x == 1) three(); // three() never runs
while (i >= 0) : (i -= 1) sum += items[i];         // always true for a usize
```

**Good:**
```zig
if (a.len == b.len and std.mem.eql(u8, a, b)) {}
if (c != ' ' and c != '\t') {}
self.y = y;
var i = items.len;
while (i > 0) {
    i -= 1;
    sum += items[i];
}
```

What counts:

- **Equal operands** of a comparison, `-`, `-%`, `-|`, `/`, `%`, `^`, and a repeated operand in a chain of `and`, `or`, `&` or `|` (`a and b and a`). `x == x`, `x != x`, `x - x`, `x / x` and `x % x` are reported only when the declared type is known and is not a float or an optional float, because numeric code tests for NaN and makes NaN this way.
- **Two constants** compared with one value: integer, character, enum and error literals. A float is not judged. Named constants are not judged, because two names can have the same value.
- **Unsigned values:** the type comes from a declaration that zwanzig can read (a parameter, a field, an annotation), also through an alias, or the compared value is itself the length of a slice or an array. A variable without an annotation, such as `var i = items.len - 1;`, is not known to be unsigned. A value of a generic type `T` is not reported. `assert(x >= 0)` is not reported either: it states the range for the reader. `assert(x < 0)` is.

Not reported:

- An expression with a call, an atomic operation or another effect, or with a read through a `*volatile` pointer. A second evaluation can give another value. Zwanzig takes a pointer whose type it cannot find for one that is not volatile.
- Operands of `@TypeOf`, which are never evaluated, and two equal number literals.
- Equal branches with a comment before or in one of them, or after the last one on the same line, equal branches of an `if` with a capture, and two empty blocks.

### unknown-suppression

Reports a [suppression comment](SUPPRESSIONS.md) that names a rule that zwanzig does not know. Such a name suppresses nothing, so the comment does not do what its author expects: the name has a typing error, the rule was renamed, or the rule is from another zwanzig version. The rule checks `zwanzig-disable-next-line`, `zwanzig-disable` and `zwanzig-enable` comments. A comment without rule names is about all rules and is not checked.

**Example:**
```zig
// zwanzig-disable-next-line: todo-comment
// TODO: remove
const limit = 10;
```

Produces a warning at the name: `Suppression comment names the unknown rule 'todo-comment'; did you mean 'todo'?`. The suggestion is the nearest known name; a name that is far from every known name gets none.

The rule does not report a known name that suppresses no diagnostic.

## Checkers (Checker interface)

### unreachable-code-engine

Detects path-sensitive unreachable code where the condition is a compile-time constant. Complements `unreachable-code` by handling constant `true`/`false` conditions (including const boolean identifiers and constant expressions like `(1 + 1) == 2`). Only reports when the condition is definitely constant.

**Bad:**
```zig
fn foo() i32 {
    if (false) {
        return 1;  // Unreachable - condition is always false
    }
    return 0;
}

fn bar() i32 {
    if (true) {
        return 1;
    } else {
        return 0;  // Unreachable - condition is always true
    }
}

fn baz() void {
    while (false) {
        doWork();  // Unreachable - loop never executes
    }
}
```

**Good:**
```zig
fn foo(condition: bool) i32 {
    if (condition) {
        return 1;
    }
    return 0;
}
```

### optional-unwrap

Flags forced optional unwraps using `.?`, which panic at runtime if the value is `null`. Prefer handling the optional with `if (opt) |value|` or `orelse`.

**Bad:**
```zig
fn readConfig(opt: ?[]const u8) []const u8 {
    return opt.?; // Panics if opt is null
}
```

**Good:**
```zig
fn readConfig(opt: ?[]const u8) []const u8 {
    return opt orelse "default";
}
```

The rule reports every `.?` in a function body, wherever the expression sits: a `return` or `break` value, an operand of a binary operator, a call argument or an initializer. There are two exceptions:

- **The outcome is fixed when the program is compiled.** In a `comptime` block or expression and in a function that returns `type`, the compiler runs the unwrap and rejects a `null`. The data of `@typeInfo(T)`, also through constants and the captures of an `inline for` or a `switch`, and a `comptime` parameter or a field of one have the same value in every run. An unwrap of a `null` there panics each time, so the first call shows it. A read through any other pointer is reported, because the memory behind it can change. So are a declaration of a type that `@typeInfo` names, the result of a call, a member of another package, and a plain constant: the compiler accepts `limit.?` for `const limit: ?usize = null;`, and it panics.
- **The unwrap is in a `test`,** also in a function that is declared in the test, such as a callback. There, the panic is the assertion. Such an unwrap is reported only when a null check shows that the value is `null` there, as in `if (p == null) return p.?;`. A helper function outside of the test is checked like any other function, also when only tests call it.

#### Recognized safe patterns

The checker uses flow analysis to recognize patterns where the optional is non-null before the unwrap. These **do not produce warnings**:

**Null check guard:**
```zig
if (opt != null) {
    const value = opt.?;  // Safe: guarded by null check
}
```

**Early return guard:**
```zig
if (opt == null) {
    return null;
}
const value = opt.?;  // Safe: null case already returned
```

**Compound null check:**
```zig
if (a == null or b == null) {
    return null;
}
const sum = a.? + b.?;  // Safe: both guarded
```

**Short-circuit evaluation:**
```zig
// Safe: .? only evaluated when opt is non-null
return opt != null and opt.? == expected;
return opt == null or opt.? != expected;
```

**Ternary if expression:**
```zig
const value = if (opt != null) opt.? else 0;  // Safe: then branch guarded
```

**Loop condition guard:**
```zig
while (node != null) {
    visit(node.?);  // Safe: the condition holds at the start of each pass
    node = node.?.next;
}
```

The condition guards the body up to an assignment of the optional: an unwrap after `node = next();` in the body is reported. A condition with `and`, such as `while (node != null and budget > 0)`, guards in the same way; one with `or` does not.

After a loop that runs while the optional is `null`, the optional is not `null`, provided that no `break` can leave the loop:
```zig
while (self.reply == null) {
    try self.poll();
}
return self.reply.?;  // Safe: the loop ends only when reply is set
```

**Lazy initialization:**
```zig
if (self.cached == null) {
    self.cached = computeValue();
}
return &self.cached.?;  // Safe: initialized above if null
```

An initialization with `try` or `catch` of a function that returns an optional under an error union is not a guard; see the try-assign guard below.

**Payload capture:**
```zig
if (opt) |value| {
    _ = value;  // Safe: payload binding
}
```

**Debug assertion guard:**
```zig
std.debug.assert(opt != null);
const value = opt.?;  // Safe: assert guarantees non-null
```

An alias of the function guards in the same way, wherever the file declares it, such as `const assert = std.debug.assert;` or `const expect = testing.expect;`. A function of the file that is only named `assert` is not a guard.

**Test assertion guard:**
```zig
try std.testing.expect(entry.expires_at != null);
entry.expires_at.? -= 1;  // Safe: the test has already failed if the value is null
```

**Switch null-case guard:**
```zig
switch (opt) {
    null => return null,
    else => |value| _ = value,
}
const value = opt.?;  // Safe: null path returned
```

**Comptime type expressions:**
```zig
// Safe: evaluated at compile time, fails as compile error not runtime panic
const ReturnType = @typeInfo(@TypeOf(func)).@"fn".return_type.?;
```

**Method call with catch guard:**
```zig
fn render(self: *Self) void {
    self.ensureTexture() catch return;  // Returns early if texture init fails
    draw(self.texture.?);  // Safe: ensureTexture assigns self.texture on success
}
```

**Try-assign guard:**
```zig
self.path = try allocator.dupe(u8, input);
const basename = getBasename(self.path.?);  // Safe: try succeeded, so path is non-null
```

A `catch` that never yields a value works in the same way:
```zig
text = load() catch |err| {
    log.err("failed to load: {s}", .{@errorName(err)});
    return err;
};
use(text.?);  // Safe: only reached when load() succeeded
```

`try` and such a `catch` remove only the error. When the file declares the called function with an optional under the error union, the assigned value can still be `null`, and the unwrap is reported:
```zig
fn find(key: u32) !?Entry { ... }

entry = try find(key);
use(entry.?);  // Reported: find() can return null
```

The checker matches the called function by name, among the functions of the same file. The assignment stays a guard when the function is declared in another file, when it is called through an imported namespace such as `other.find(key)`, or when the file declares several functions with that name and not all of them return an optional under an error union.

**Labeled block invariant:**
```zig
const should_process = blk: {
    const value = opt orelse break :blk false;  // Break with false if null
    break :blk value.isValid();
};
if (should_process) {
    use(opt.?);  // Safe: should_process=true implies opt was non-null
}
```

#### Assignments void a guard

A guard holds for the value that the optional had when the check ran. An assignment to the optional between the guard and the unwrap voids the guard, also when the assignment is in a nested statement or later in the body of a loop around the unwrap:

```zig
try std.testing.expect(opt != null);
opt = next();
const value = opt.?;  // Reported: the check was about the old value
```

```zig
if (self.value == null) return;
while (more()) {
    use(self.value.?);  // Reported: the next iteration unwraps the value assigned below
    self.value = next();
}
```

The guard stays when the assignment cannot bring a `null` to the unwrap:

- the assigned value is a number, character, string or enum literal, or one of the values of the try-assign guard above (`try`, `orelse return`, a `catch` that never yields a value)
- the assignment writes through the unwrap, as `opt.? = 5` or `opt.?.* = 5`
- a `return` follows the assignment before the code reaches the unwrap, as in a handler that resets the optional and returns

An assignment to a variable also voids the guards on its fields, at any depth. This holds for an assignment through a pointer or to an element as well, such as `box.* = other;` or `boxes[i] = other;`:

```zig
if (box.value == null) return;
box = other;
use(box.value.?);  // Reported: the check was about the old box
```

An assignment to another field of the same variable, such as `box.count = 0;`, keeps the guard on `box.value`.

A call does not void a guard. The checker does not know whether `reset(&box)` or `box.clear()` changes `box.value`: most calls between a null check and an unwrap leave the optional as it is, and to void the guard on each of them would report a lot of safe code. An unwrap after such a call is not reported:

```zig
if (box.value == null) return;
box.clear();
use(box.value.?);  // Not reported, also when clear() sets value to null
```

### divide-by-zero-engine

Detects integer division/modulo expressions where the denominator can be zero on at least one reachable path.

The checker is path-sensitive and tracks:
- constant literals
- variable assignments of literal/range-like values
- compound assignments to a local integer variable, such as `x -= 1`, `x +%= 1` or `x <<= 2`, when the old value and the operand are known
- conditions: the six comparison operators with a literal or a named constant on either side, two variables, `x + 1 == 1`, `and`, `or`, `!`, and the prongs of a `switch`. This holds for `if`, `while`, `std.debug.assert` and the operands of an expression, as in `d != 0 and n / d > 1`
- mixed-path outcomes

A finding is definite when the divisor is zero on every path that gets there. It is possible when the divisor is zero on some path, as in `10 / (x orelse 0)`, or when a check stops at zero and allows it, as in `if (x < 0) return 0; return @divTrunc(10, x);`. A check that is not about zero gives no report: `if (n < 10) return 100 / n;`.

A definite finding is an error and a possible one a warning. The config key [`possible`](CONFIG.md#settings-of-a-rule) sets the severity of the possible findings or turns them off.

Supported operations:
- binary operators: `/` and `%`
- builtins: `@divTrunc`, `@divFloor`, `@divExact`, `@mod`, `@rem`

**Bad:**
```zig
fn badLiteral() i32 {
    return @divTrunc(10, 0); // division by zero
}

fn badPathSensitive(x: i32) i32 {
    if (x == 0) {
        return @mod(10, x); // modulo by zero on this branch
    }
    return 0;
}

fn badCompound() u8 {
    var x: u8 = 1;
    x -= 1;
    return 10 / x; // x is 0
}
```

**Good:**
```zig
fn goodGuarded(x: i32) i32 {
    if (x != 0) {
        return @divTrunc(10, x); // guarded non-zero denominator
    }
    return 0;
}
```

Limitations:
- A compound assignment that a loop repeats, such as a counter with `count += 1`, gives a value that the checker does not know. The same holds for a compound assignment to a field, an element or a pointee, and for a variable whose type is an alias or is inferred from a call.
- From one iteration of a loop to the next, only what each of them says about a variable stays. A divisor that is zero after some iterations and not known after others is not reported, unless `use_widening` is `false` in the config file.
- A comparison of a value that can be a float, or whose type the file does not show, tells less: `x > 0` says only that `x` is not zero.
- `+%=`, `-%=`, `*%=`, `<<=` and the saturating forms are computed only for `u0` to `u64`, `i0` to `i64`, and for `usize` and `isize` when the result does not depend on the target.

### empty-catch-engine

Detects empty `catch {}` blocks. A comment between `catch` and the end of the block says why the error is ignored, and such a block is not reported. A comment above or behind the statement does not count.

**Bad:**
```zig
const file = std.fs.cwd().openFile("test.txt", .{}) catch {};
```

**Good:**
```zig
const file = std.fs.cwd().openFile("test.txt", .{}) catch |err| {
    std.debug.print("Failed to open file: {}\n", .{err});
    return err;
};
```

```zig
wakeup.notify() catch {
    // The reader polls again after a second, so a lost wakeup is harmless.
};
```

A `catch` in the body of a `defer` or an `errdefer` is not checked: such a body cannot return an error.

### swallowed-error

Detects catch blocks that ignore errors without rethrowing or logging. An error is "swallowed" when the handler:

- Has a non-empty body (not just `catch {}`)
- Doesn't rethrow the error
- Doesn't call any functions (potential logging)
- Simply continues execution, also with a `break` or a `continue`

A handler that was written on purpose is not reported:

- It has a comment, between `catch` and the end of the handler, that says why. A comment above or behind the statement does not count.
- It reads the captured error as a value: stores it (`out.* = err;`), puts it in a struct (`.{ .failed = err }`), yields it, or passes it on, also through the capture of a `switch` prong (`else => |e| e`). A `switch (err)` or a comparison only chooses what to do, and `_ = err;` drops the error.
- On every path it returns, yields another error (`catch error.InvalidAddress`) or asserts that it is not reached (`catch |err| switch (err) { error.WriteFailed => unreachable }`). A handler with a `break` or a `continue` that leaves it goes on in the function and does not count.

So `catch |err| switch (err) { error.NotFound => {} }` is reported, until the prong or the handler has a comment.

A handler that is one value or one jump states the outcome where the call is, and is not reported either: `catch null`, `catch 0`, `catch ""`, `catch .empty`, `catch continue`, `catch break`. The same holds for a `switch` or an `if` whose every branch is one of these or a failure (`error.Overflow => 255`). A block, an assignment (`error.Bad => failed = true`) and an empty prong are not. To have each default carry a comment, set the option `report_defaults`:

```json
{ "rules": { "swallowed-error": { "report_defaults": true } } }
```

A `catch` in the body of a `defer` or an `errdefer` is not checked: such a body cannot return an error.

**Bad:**
```zig
fn bar() i32 {
    var y: i32 = 0;
    const x = foo() catch |_| {
        y = 1;  // Swallowed - just assigns, no logging or rethrow
    };
    _ = x;
    return y;
}
```

**Good:**
```zig
fn bar() !i32 {
    const x = foo() catch |err| {
        return err;  // Rethrows error
    };
    return x;
}

fn baz() i32 {
    const x = foo() catch |err| {
        std.debug.print("Error: {}\n", .{err});  // Logs error
        return 0;
    };
    return x;
}
```

### store-violations-engine

Detects allocator/resource misuse: double-free, free-without-alloc, close-without-open, use-after-free/close, leaks, and **defer-frees-escapee** (a resource freed by `defer` that has already escaped into an outer container).

**Error-path leak policy:** Leak checks run only on normal return paths. When a function returns an error (a literal error value, a caught error, a member of a named error set, or a value whose type is an error union), leak reports are suppressed. When the returned value can be an error and its type is not known, as in `return parser.fail();` with a function that is not analyzed, a resource with an `errdefer` is not reported. This avoids false positives in code that cleans up via `errdefer`.

**What is tracked:** The declared types decide where they are known.

- Memory that a `std.mem.Allocator` gives, whatever the name of the allocator is, also through functions such as `std.mem.join` and `std.fmt.allocPrint`. An allocator whose type is not known counts when its name ends with "allocator".
- A handle that a function of the standard library opens (`dir.openFile`, `std.posix.open`, `std.posix.socket`), or that a function of the analyzed files opens and returns. A function that returns a handle of a field, such as `socket.handle()`, gives a handle that something else owns. `openFile`, `createFile`, `openDir` and `openIterableDir` also count on a value of an unknown type.
- Memory of an arena, a fixed buffer or a `std.Build` needs no `free`, so it cannot leak. An allocator counts as an arena when it comes from a `std.heap.ArenaAllocator`, when its name contains "arena", or when a call in the same file gives an arena to the function for this parameter. A caller in another file is not seen, and neither is an arena that a field of a parameter holds.
- An allocator of unknown origin, as in `context.scratch.allocator()` with an unknown type, or a variable that gets another allocator later, can be an arena, so a leak of its memory is not reported. A parameter `gpa: std.mem.Allocator` and a field are expected to need a `free`.

Closing a handle that is built from literals only (for example, `std.fs.File{ .handle = 0 }`) is reported as "close without tracked open". A handle that wraps another value, as in `std.fs.File{ .handle = fd }`, or that comes from other code is not known to be open or closed, and closing it once is not reported.

**What counts as a close:** `file.close()` and `file.close(io)` on a tracked resource or on a value whose declared type is a handle of the standard library (`std.Io.File`, `std.Io.Dir`, `std.fs.File`, `std.posix.fd_t` and similar); the functions of the standard library that close their first argument, such as `std.posix.close(fd)` and `std.Io.File.close(file, io)`, also through an alias; and a method named `close` that gets a tracked resource as an argument, as in `loop.close(file)`. Closing the raw handle (`posix.close(file.handle)`) closes the resource that holds it. A close counts wherever it is always evaluated, also inside another expression, as in `if (linux.close(fd) != 0)` or `posix.errno(linux.close(fd))`. The condition of an `if` that is used as a value is not followed yet. When a close fails and its `catch` handler runs, the state of the handle is unknown. A method named `close` of any other type says nothing about resources.

**Deferred releases:** A release in a `defer` counts where the block of the `defer` is left, also by a `break` or a `continue`. One in an `errdefer` counts only where the block is left with an error. So a resource that is freed by hand, on all paths or on one, and again by a `defer` without a condition is a double-free, and a `defer` in the body of a loop releases the resource of each iteration.

**Parts of a resource:** An element (`list[0]`), a pointee (`p.*`) and a field (`node.name`) are resources of their own, so freeing the elements and then the slice is correct. A slice of a slice (`list[0..n]`) and `list.ptr` name the same memory as `list`. An element is told apart by a literal index, a parameter or a local `const`; with any other index it is not known which element it is. A part has no known state after its holder gets another value, and after a call that gets the holder. A pointer into an allocation (`const first = &buf[0];`) is not followed, so a leak of that allocation is not reported.

**Diagnostics per path:** When multiple control-flow paths violate the rule, multiple diagnostics can be emitted for the same source line.

**Who owns a resource:** A leak is reported only when the function still owns the resource at a normal return. The resource leaves the function when it is returned, stored through a pointer or in a container-level variable (also one of a `struct` inside a function), or passed to a function that may keep or free it. This also holds for a resource inside a cast, a branch, a nested literal or the result of a call, as in `return @ptrCast(p);` and `return wrap(buf);`.

- For a function of the analyzed files, its body decides: `fill(buf)` that only writes to `buf` leaves the resource with the caller. Calls are followed up to three levels.
- A function of the standard library keeps an argument only when it inserts it into a container, starts a task with it, frees or reallocates it. `std.mem.eql(u8, buf, x)`, `reader.readSliceAll(buf)` and `list.appendSlice(gpa, buf)` keep nothing. A result that can point into an argument, such as `std.Io.Writer.fixed(buf)`, holds the argument. A function of `std.c`, `std.posix` and `std.os` may keep a pointer, except for the usual reads and writes.
- Any other function may keep its arguments, so the resource is no longer tracked, unless a pending `defer` releases it.
- Reading from a resource does not give it away: `return buf.len;` and `return node.count;` leak it.
- A local struct that holds a resource owns it. The resource is no longer tracked after a call that gets the struct, such as `node.deinit(gpa)`, unless the function only reads it.

- The free of one field of such a struct ends the check for all resources that it owns, because the engine does not know which field holds which resource.

**Free of other memory:** "free without tracked allocation" is reported for an array that is written out, such as `[_]u8{ 1, 2 }`. A buffer declared as `var buf: [16]u8 = undefined;` is not reported, because code often takes heap memory instead of it when more is needed. The free of an empty slice (`&.{}`) does nothing and is not reported, and neither is the free of memory of unknown origin, such as `(self.data - 8)[0..n]`.

**Resource modeling:** Configurable `resource_models` can add project-specific APIs. Model matching uses shared call resolution for identifier calls, receiver methods, receiver types, and FQNs. `kind: "free_owned"` models APIs like `deinit` that free resources owned by a value without freeing the value itself. Only a resource that is still allocated or open can be owned. When the owner got it as a part of a literal or in a field, it is released with the owner. When the owner is the result of a call that got the resource, as in `format.load(gpa, file)`, it may have been lent only, so its state is not known after the release.

**Defer-frees-escapee detection:** When a value with a pending `defer <allocator>.free(x)` is passed into `append`/`appendSlice`/`appendAssumeCapacity`/`appendSliceAssumeCapacity`/`insert`/`insertSlice` on a container whose declaration outlives the defer's lexical scope, the engine reports a future use-after-free. "Outlives" covers function parameters, top-level decls, `self.field` chains, and any local container declared above the defer's block. The check applies uniformly to defers in any block — `if`, `while`, `for`, `switch` arms, plain `{ ... }`, and the function body itself — because the safety question is always the same: does the container survive past the moment the defer fires? Same-block local containers are not flagged: defers fire in reverse declaration order, so the container is destroyed before the resource. A direct slice argument to `appendSlice`/`appendSliceAssumeCapacity`/`insertSlice` (e.g. `try out.appendSlice(allocator, tmp)` or `tmp[start..end]`) is treated as the byte-copy idiom and not flagged; only nested references (e.g. `&.{tmp}`) trigger the diagnostic for those methods. `errdefer` is not flagged because the canonical `errdefer free(x); try list.append(x)` ownership-transfer idiom is correct on the success path. The `put`/`putAssumeCapacity` family is not flagged because many non-container APIs (caches, writers, IO sinks) share the same names but consume their input during the call; a future type-aware extension can lift these restrictions.

**Bad — double free:**
```zig
fn foo(allocator: std.mem.Allocator) !void {
    var ptr = try allocator.alloc(u8, 1);
    allocator.free(ptr);
    allocator.free(ptr); // double-free
}
```

**Bad — defer frees escapee:**
```zig
fn render(allocator: std.mem.Allocator, run_inputs: *std.ArrayList(Item)) !void {
    if (indent > 0) {
        const spaces = try allocator.alloc(u8, indent);
        defer allocator.free(spaces); // fires when this if-block exits
        try run_inputs.append(allocator, .{ .text = spaces });
    }
    // run_inputs now holds a dangling slice
}
```

**Good (lift the lifetime up to match the container):**
```zig
fn render(allocator: std.mem.Allocator, run_inputs: *std.ArrayList(Item)) !void {
    var spaces_opt: ?[]u8 = null;
    defer if (spaces_opt) |s| allocator.free(s);
    if (indent > 0) {
        const spaces = try allocator.alloc(u8, indent);
        spaces_opt = spaces;
        try run_inputs.append(allocator, .{ .text = spaces });
    }
}
```

### stack-escape-engine

Detects stack-backed pointers/slices that escape the current function scope or async/thread lifetime.

Key patterns:
- Stack array literals (e.g., `&.{ "open", owned_url }`) captured into a long-lived value
- Values captured into detached threads without a guaranteed `join()`
- Returning a pointer or slice to a local, or a value that contains one, also through a called function: `return fill(&buf);`, `return if (c) &x else p;`
- Storing a stack-backed value where it outlives the call: through a pointer parameter (`out.* = &n;`, `self.p = &x;`), in a container-level `var`, or in a container that outlives the function (`list.append(gpa, &x)`)
- Escape is reported if any path proves a stack-backed origin can reach a capture sink

**Bad:**
```zig
fn openUrl(allocator: std.mem.Allocator, url: []const u8) !void {
    const owned_url = try allocator.dupe(u8, url);
    const child = std.process.Child.init(&.{ "open", owned_url }, allocator);
    const thread = try std.Thread.spawn(.{}, openUrlThread, .{ child });
    thread.detach(); // child carries stack-backed argv
}
```

**Good:**
```zig
fn openUrl(allocator: std.mem.Allocator, url: []const u8) !void {
    const owned_url = try allocator.dupe(u8, url);
    var argv = try allocator.alloc([]const u8, 2);
    argv[0] = "open";
    argv[1] = owned_url;
    const child = std.process.Child.init(argv, allocator);
    const thread = try std.Thread.spawn(.{}, openUrlThread, .{ child });
    thread.join(); // join guarantees thread completion before return
}
```

**Bad:**
```zig
fn register(self: *Registry, gpa: std.mem.Allocator) !void {
    var entry: Entry = .{};
    self.current = &entry; // `self` keeps the pointer after `register` returns
    try self.entries.append(gpa, &entry); // and so does the list
}
```

**Good:**
```zig
fn visit(self: *Walker) void {
    var frame: Frame = .{ .parent = self.top };
    self.top = &frame;
    defer self.top = frame.parent; // the pointer is gone before `visit` returns
    self.walkChildren();
}
```

**Bad:**
```zig
fn getMembers(tree: *const Ast, node: Node.Index) ?[]const Node.Index {
    var buf: [2]Node.Index = undefined;
    const container = tree.fullContainerDecl(&buf, node) orelse return null;
    return container.ast.members; // a slice of `buf`
}
```

**Good:**
```zig
fn getMembers(tree: *const Ast, node: Node.Index, buf: *[2]Node.Index) ?[]const Node.Index {
    const container = tree.fullContainerDecl(buf, node) orelse return null;
    return container.ast.members; // the buffer of the caller
}
```

The result of a call points into the frame when the called function returns the argument that does. For a function or method of an analyzed file, also of one that is imported by path, its `return` statements tell which parameters it returns, and in which field of the result. A return on any path counts. A call that only reads the local, such as `return encode(&salt, out);` where `encode` returns a part of `out`, is not reported.

A value whose declared type holds no pointer points nowhere, whatever it was read from: a scalar, an enum, a vector, or a struct, union, array, optional or error union of these. A call of `fn sum(bytes: []const u8) usize` gives such a value, and a function that returns one is not reported for its return value. Locals of a `comptime { }` block and `comptime var` locals have static storage and are not reported either. The same holds for a `const` of a private function when every use of the function in the file is a call at compile time, such as `const table = makeTable();` at container level. A pointer to a `var` of such a function is still reported.

The result of an allocating method of an allocator is new memory, so `return allocator.dupe(u8, &buf);` is not reported. `dupe` copies the elements only: `gpa.dupe([]u8, &.{&buf})` still holds a pointer to `buf` and is reported.

The address of a local always points into the frame. The address of a field or an element of it (`&x.field`, `&x[0]`) does only when `x` holds the value itself. When nothing tells the type of `x`, as for the result of a function of another package, `x` may be a pointer and nothing is reported.

Memory of an allocator lies where the allocator gets it from. The checker follows this for the allocators and lists of the standard library:
- memory of a `FixedBufferAllocator` lies in its buffer, also when an `ArenaAllocator` or a struct field is in between: `return arena.allocator().create(Node);` with an arena over `fba.allocator()` is reported when `fba` has a local buffer;
- memory of `stackFallback` may lie in the frame, because small allocations come from its own buffer;
- `x.allocator()` points to `x`, so an allocator of a local arena must not be returned or stored, not even together with the arena: `return .{ .arena = arena, .gpa = arena.allocator() };` moves the arena and leaves the pointer behind;
- a list that is made with `initBuffer(&buf)`, or that grew with such an allocator, points to the same memory as the allocator.

Memory that a local arena, standard container or `Io.Writer.Allocating` owns ends when a `defer` calls `deinit` on the owner. A result, or a value that is stored after the `defer`, is reported when it points into this memory, with the place of the `defer`:

```zig
fn describe(gpa: std.mem.Allocator, n: u32) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    return std.fmt.allocPrint(arena.allocator(), "{d}", .{n}); // freed when `describe` returns
}
```

Copy the value with the allocator of the caller (`gpa.dupe(u8, text)`), take it out of the list (`list.toOwnedSlice(gpa)`), or let the arena move out with it and free it with `errdefer` only. Not looked at, and so not reported: a `deinit` under a condition or in another branch than the return, an owner that an assignment changes (`list = .empty;`), whose address is taken (`std.mem.swap(List, &list, &other)`) or that a method empties (`moveToUnmanaged`), and `DebugAllocator`, whose `deinit` frees no memory in use. An element of the list or slice can point anywhere, so `return list.items[0];` is not reported for the memory of the list.

A pointer to a local that a function stores in a local container leaves the function with the container: `return list;`, `return list.items;`, `return list.toOwnedSlice(gpa);`, also in a struct literal, and `return list.items[0];` when only one call stores into the container. The container is followed only when each use of it in the function is known to leave its elements as they are: a storing method such as `append` or `put`, `ensureTotalCapacity`, `deinit`, `items.len`, a loop over the items by value, and the `return` itself. With any other use, such as `pop`, `appendSlice`, `list.items[0] = x;` or `const items = list.items;`, an element may be another one by then, and nothing is reported.

Memory of an allocator that the function receives outlives the function. For any other allocator, the place of the memory is not known and nothing is reported, whatever the allocator is named.

The checker includes the former rule `return-local-ptr`. That name is still accepted in this release: `--do` and `enabled_rules` select `stack-escape-engine` for it, a suppression comment that has it suppresses `stack-escape-engine`, and in `--skip` and `disabled_rules` it has no effect. Zwanzig prints a warning when a flag or the config file has it.

A store is reported when its target outlives the function: storage under a parameter (a parameter cannot be assigned, so such a store goes through a pointer), a container-level variable, or a local `const` derived from one of them (`const self: *Self = @ptrCast(@alignCast(ctx));`). It is not reported when:
- the target is a local, or is reached through a pointer to a local;
- the stored value is gone again on every path to the exit: the target is assigned once more, or the container gives its elements up (`pop`, `remove`, `clear...`, `deinit`, ...). A `defer` that does so counts, an `errdefer` does not;
- the declared type of the target holds no pointer (`self.count = view.len;`);
- the target is a global and the function is the file's `pub fn main`, whose frame lives until the program ends;
- the target is a `threadlocal var`. Every store of a frame address into one that was found in the standard libraries of Zig 0.16.0 and 0.17.1 and in eight other projects is the entry function of a thread publishing its own frame (`current = &self;`), which lives as long as the thread does; none is a bug. A plain container-level `var` is still reported.

Known limits:
- A call of a function that zwanzig does not see, such as one of a module of another package, has no known result, so `return codec.view(&buf);` is not reported. The standard library functions listed below are the exception.
- A store through a local `var` pointer, through a payload capture (`|*item|`) or through the result of a call (`map.getOrPut(key)`) is not reported: where these point is not known.
- A local container that receives a stack-backed value is not followed; returning or storing that container later is not reported.
- A function that blocks until the other side is done with the pointer (a rendezvous such as `future.awaiter = &num_completed;`) is reported, although the pointer is never used after the return.
- A field read through a pointer or through an element of a slice (`head.status`, `items[i].name`) is a copy of the field. It has the origin that was stored into that field, not the origin of the pointer it is read through. When nothing was stored there and the pointer is not a `const` initialized with the address of a local, the field has no known origin, so a stack pointer it holds is missed.

Built-in escape models:
- `std.process.Child.init` captures `argv` into the returned `Child`
- `std.Thread.spawn` captures its argument tuple into the spawned thread
- The standard containers keep the values they are handed: `append`, `appendAssumeCapacity`, `appendBounded`, `insert`, `insertAssumeCapacity`, `insertBounded`, `add`, `push`, `pushBack...` and `pushFront...` of `std.ArrayList` (managed, unmanaged and aligned), `std.MultiArrayList`, `std.SegmentedList`, `std.PriorityQueue`, `std.PriorityDequeue` and `std.Deque` keep their last argument; `put`, `putNoClobber`, `putAssumeCapacity`, `putAssumeCapacityNoClobber`, `fetchPut` and `fetchPutAssumeCapacity` of the hash maps and array hash maps keep the key and the value. The receiver is recognized by its declared type (a parameter, a field, an annotated variable, also through an alias). Methods that copy elements out of a slice, such as `appendSlice`, keep nothing of the slice itself. The intrusive lists (`std.DoublyLinkedList`, `std.SinglyLinkedList`) have no model: linking a node that lives in the frame for the duration of a call is their normal use.
- Standard library functions that return a view of an argument: the result points where that argument points. These are `std.fmt.bufPrint`, `bufPrintZ` and `bufPrintSentinel`, `std.ascii.lowerString` and `upperString`, `std.fs.path.basename`, `basenamePosix`, `basenameWindows`, `extension` and `stem`, and `std.mem.sliceTo`, `span`, `trim`, `trimStart`, `trimEnd`, `trimLeft`, `trimRight`, `asBytes`, `sliceAsBytes`, `bytesAsSlice` and `bytesAsValue`
- The methods of `std.zig.Ast` that put child nodes into a buffer of the caller, such as `fullCall`, `fullContainerDecl`, `containerDeclTwo` and `builtinCallParams`: the lists of nodes in the result (`ast.params`, `ast.members`, ...) point into that buffer, its other fields do not

Config:
- `escape_models`: custom escape/capture rules. A model with `captures_into: receiver` reports under the same conditions as a built-in container model: the receiver must outlive the function, and the capture must not be undone before the exit
- `escape_max_depth`: helper call depth for origin tracking (default: 3)
- `resource_models` of kind `alloc` are used to treat allocator-backed values as heap

Custom escape models use the same shared call resolution as resource models, including identifier calls, receiver method calls, receiver types, and FQNs.

Notes:
- `try std.Thread.spawn(...)` and `std.Thread.spawn(...) catch ...` ignore the error edge when checking join guarantees (no thread is created on the error path).
- Threads that are kept in a local array or list count as joined when a later loop joins each element: `for (threads) |t| t.join();`, also in a `defer`, or in an `errdefer` for the paths on which an error is returned. The loop is taken to visit every element that holds a thread, also when it iterates a part such as `threads[0..started]`. When `spawn` can fail in a later round of the loop that fills the array, the threads of the earlier rounds need a join on that path too. Not followed, and so reported: a loop with a `break`, `continue`, `return` or `try` in its body, a join of a single element, an array that is a field or an element of something else, handles that are tested first (`if (t) |x| x.join();`), and a join in the loop that starts the threads. Two spawns into elements that may be the same count as an overwritten handle; elements with different numbers, separate parts such as `threads[0..n]` and `threads[n..]`, and a variable that counts on are told apart. Handles that `append` puts into a list are not looked at.
- Joining must be guaranteed on all paths; a join in only some branches still reports an escape.
- `defer thread.join();` guarantees the join on every exit that follows the `defer` statement, also inside a `defer { ... }` block. An exit between the spawn and the `defer` (for example a `try`), an `errdefer`, a `defer thread.detach();` and a join under a condition inside the `defer` body, a join in a labeled `defer` block or in the handler of a `catch`, and a handle declared with `var` give no guarantee and are still reported.
- Capturing allocator-backed or static data does not trigger this rule. An allocator is recognized by its name (`allocator`, `*allocator`) or by its declared type: a parameter, field or annotated local of type `std.mem.Allocator` or a pointer to it, also through a file-scope alias such as `const Allocator = std.mem.Allocator;`. Inside the standard library, `std` may also be `@import("std.zig")`. So `const node = try gpa.create(Node); return &node.base;` with `gpa: Allocator` is heap memory. The allocating methods are the same as for `return-local-ptr`, including `alignedAlloc`, `alignedCreate` and `print` of Zig 0.17. A method that only has an allocator method's name (`factory.create()`) does not count.
- Arrays are values: returning or capturing a local array itself (`return buf;`, `return grid[1];`, `return w.data;`, or a copy such as `const copy = buf;`) copies it and is not an escape. Only pointers and slices borrowed from local storage (`&buf`, `buf[0..]`, `&w.data`, `grid[1][0..]`) are reported, including when they pass through a local variable or an aggregate.
- A `const` local whose value is known at compile time is not stack-backed, so `const a = [_]u8{ 1, 2, 3 }; return &a;`, `return a[0..];` and `return &a[1];` are not reported. The language reference says: "Just like string literals, const declarations, when the value is known at comptime, are stored in the global constant data section" (section "Where are the bytes?", the same text in 0.15.2, 0.16.0 and 0.17.1). The value is known when the initializer names no runtime value, by the same rule as struct and array literals below: literals, `comptime` expressions (`const tmp = comptime encode(s);`), `comptime` parameters and expressions of them (`const x = n + 1;`, `const buf: [n][s.len]u8 = @splat(s[0..s.len].*);`), file-scope constants (`const h = default_holder;`), other such `const` locals, and `undefined`. A `const` that names a runtime value is still reported: a parameter that is not `comptime` (`const a = src;`, `.{ n, 2, 3 }`), a `var` that is read, a call (`const x = make();`), or an `if` on a runtime condition. A copy of a `var` in a function that runs at compile time only is known as well, see above; when the function is `pub`, it is still reported, because another file can call it. A `var` is stack-backed, unless it is a `comptime var` or is declared inside a `comptime { }` block of the function: the compiler holds such memory.
- The address of a struct literal (`return &.{ .a = n };`, `return &Pair{ .a = 1 };`) or of an array literal (`return &.{ 1, 2 };`, `return &.{ .{ 1, 2 }, .{ 3, 4 } };`, `return &[_]u8{ n, 2 };`) is static when none of its field values or elements is a runtime value, and stack-backed when one is. The values may be nested literals, negations or other expressions of constants. A runtime value is a parameter or capture that is not `comptime`, a `var` that is read (a local, or a global such as `counter`; its address, `&counter`, is static), a `const` local that names one of these, a load through a pointer to a global `var` (`(&counter).*`, `state_ptr.a` or `items_ptr[0]` with `const state_ptr = &state;` at file scope or in the function, also through a cast such as `@ptrCast(&counter)`), a call (`&.{ .a = parse(1) }`, `&.{ try read() }`), the output of inline assembly, or a builtin that reads memory or machine state (`@atomicLoad`, `@intFromPtr`). A `comptime var`, the operand of `@TypeOf`, everything under `comptime` and `@call(.compile_time, ...)` do not count. Neither does a function reference such as the functions in a vtable literal (`.vtable = &.{ .alloc = alloc, .free = free }`), or a call that returns a type (`Make(u8)`, `std.ArrayList(u8)`). The return type is read from the function's declaration, in the file or in an analyzed file that it imports by path, through aliases; any other function, such as `std.ArrayList`, counts as a type function when its name is TitleCase, as `identifier-style` requires. A capture of an `inline for` is static when the input it iterates names no runtime value (`inline for (.{ 1, 2 }) |v|`, a `const` array, the index of a range such as `0..`), and a runtime value when the input does (`inline for (arr) |v|` over a parameter or a `var`). Iterating the address of a global `var` (`inline for (&globals) |v|`) reads its elements, which is a runtime value; the pointer capture `|*v|` is static, and a load through it (`v.*`) is a runtime value. An input that is a call, such as `std.meta.fields(T)`, counts as a runtime value.
- Struct initializers carry the origins of their field values, so `return .{ .view = buf[0..] };` is reported. Origins are tracked per field path (`h.view`, `h.inner.ptr`): reading one field sees only that field's origin, and returning or passing the whole struct sees all of them. A field read is also judged by its declared type: scalars and arrays of scalars (including `slice.len` and `slice[i]` of scalar elements) carry no origin.
- Assigning a field (`h.view = input;` or `h.view = buf[0..];`) replaces that field's origin when `h` is a local struct whose address is never taken, no part of which is sliced, and whose method is never called. Otherwise, the assignment adds to the old origin, because a pointer to the struct may still observe it. Assignments through a pointer, such as `self.view = ...`, also add to the old origin. If a field is assigned on only some paths, or inside a loop, the origins of all paths are combined, so a stack origin that reaches the use on any path is reported.
- The fields of a union share storage, so a union holds one origin for all its fields: after `u.a = &local;`, reading `u.b` is reported.
- Writing an element of a slice or pointer (`heap[0] = 0;`) changes what the elements hold, not where the slice or pointer points.
- Approximations: all elements of an array share one origin per field, so a write to `hs[0].ptr` is seen when `hs[1].ptr` is read, and does not replace what other writes stored. Field chains deeper than four fields share the origin of their four-field prefix. Writes through a second pointer to the same struct, such as `const p = &h; p.view = ...;`, are not seen through `h`. A union whose declaration zwanzig cannot find is tracked like a struct, with one origin per field.
- Taking an address through a local pointer or slice (`&item.field`, `&items[i]`) or a heap-backed local does not report the local itself; the address of a slice's own `len` or `ptr` does.
- Whether a local is a pointer, a slice or a value comes from its declared type. Without an annotation, the type comes from the initializer: a struct or array literal, `@as(T, ...)`, `try` of a call, `catch` of a call whose handler yields no value (`catch unreachable`, `catch |err| return err`, `catch @panic(...)`, or a `switch` or `if` whose every branch is one of these), or a call to a function that is declared in the file or in an analyzed file that it imports by path (`@import("x.zig")`). A handler that yields a value, as in `get() catch fallback`, takes part in peer type resolution, so the type stays unknown. That function can be a method of a typed value (`self.next()`), a function of a container type, also nested (`Connection.Plain.create(...)`), a function declared once at file scope (`makeBuffer()`), or a field type of the file's own struct (`b.graph.arena` with `const Build = @This();`). So `const pc = try Connection.Plain.create(gpa); return &pc.connection;` is not reported when `create` returns `!*Plain`. A local that holds the result of a call whose declaration is not found, such as `const keys = slice.items(.key);` for a type of the standard library, is taken to be a slice or pointer for `&keys[i]`, because such calls rarely return arrays by value. This misses an array returned by value from such a function, as in `const a = std.mem.zeroes([4]u8); return &a[0];`. The address of a field of such a local, `&s.field`, is still reported, because structs are often returned by value.
- The result of a view function has the origin of the viewed argument, so `var buf: [32]u8 = undefined; return try std.fmt.bufPrint(&buf, "{d}", .{n});` is reported, also through a local (`const text = try std.fmt.bufPrint(&buf, ...); return text;`), in a struct literal, as `text.ptr`, as a slice of it, or as a view of a view (`std.mem.trim(u8, text, " ")`). A view of a caller's buffer, of heap memory or of a literal is not reported, and neither is a copy (`gpa.dupe(u8, text)`, `std.mem.asBytes(&value).*`). The function is recognized as `std.<namespace>.<name>`, also through an alias of `std`, of the namespace or of the function (`const fmt = std.fmt;`, `const bufPrint = std.fmt.bufPrint;`), at file scope or in the function. A function of the same name in a namespace of the project does not count.
- A read through a view copies what the viewed memory holds: `text.len`, `text[0]` and `std.mem.asBytes(&value)[0]` are scalars and are not reported. For `std.mem.trim(T, ...)`, `sliceTo` and `span`, an element is judged by its type (`T`, or the element type of the argument), like the element of any slice. `std.mem.bytesAsSlice(T, bytes)` and `bytesAsValue(T, bytes)` read bytes as a `T`; such a value is not tied to the buffer, so `header.size` and `headers[0]` are not reported, unless the type of the read is declared in the file as a pointer or slice. The address of a field or element reached through a view, such as `&header.size`, has the origin of the view.
- Known limit: view functions that return an optional or an iterator (`std.fs.path.dirname`, `std.mem.cutPrefix`, `std.mem.splitScalar`, `std.mem.tokenizeAny`) are not modeled, and neither are view functions of other libraries; an `escape_models` entry with `captures_into: return` gives their result the origin of an argument, without the rules for reads above.
- An allocator obtained with `x.allocator()` is judged by where `x` lives. When `x` is a parameter, a field of one (`self.arena.allocator()`) or a global, the memory is heap memory. When `x` is a variable of the function, the allocator may hand out memory of the frame, so its memory is never taken for heap memory: it has the origin of the buffer when `x` is declared as `FixedBufferAllocator.init(buffer)` (also `var fba: std.heap.FixedBufferAllocator = .init(buffer);`), and an unknown origin otherwise. So `var buf: [64]u8 = undefined; var fba = std.heap.FixedBufferAllocator.init(&buf); return fba.allocator().create(Node) catch unreachable;` is reported, and the same code over a buffer of the caller is not. This also holds when the allocator goes through a local (`const allocator = fba.allocator();`), whatever its name, and for `std.fmt.allocPrint(fba.allocator(), ...)`. In all these cases the result of `create` is a pointer and the result of the other allocating methods is a slice, so `const n = fba.allocator().create(Node) catch unreachable; return &n.base;` has the origin of `n` and not that of the frame. A method named `allocator` that the file declares with a return type other than `std.mem.Allocator` does not count.
- Escapes are judged once the origins have converged, not while they are still being propagated.
- `&T.decl`, where `T` holds a type, is the address of a container-level declaration and is not an escape. `T` counts as a type when the language says so: a `type` parameter, a constant declared `: type`, or a constant initialized with a type literal, a TitleCase builtin (`@TypeOf`, `@FieldType`, ...), a type-valued field of `@typeInfo(...)` (also unwrapped, as in `return_type.?`), another such constant (a file-scope one resolves when the file declares its name once), or an `if`/`switch` whose branches are all types or `@compileError`. Names are not used: `const Interface = Holder{ ... };` holds a value, so `&Interface.guid` is still reported. A constant whose initializer is none of these, such as a call to a function returning `type`, is treated as a value.

### slice-bounds-engine

Detects array and slice out-of-bounds access using path-sensitive analysis with abstract values.

The checker tracks index values and array/slice lengths through the dataflow engine. It reports:

- **Definite OOB**: the index is outside the valid range on every path that gets there
- **Possible OOB**: the index is outside the valid range on some path, or a check allows the index that is one too large, as in `while (i <= s.len) : (i += 1) sum += s[i];`

Both are errors. The config key [`possible`](CONFIG.md#settings-of-a-rule) sets the severity of the possible findings or turns them off.

Supported sources of length information:
- Array literals (e.g., `[_]u8{ 1, 2, 3 }` — length 3)
- String literals (e.g., `"hello"` — length 5)
- Array types with a known number of elements (e.g., `buffer: *const [8]u8` — length 8)
- Conditions on a length, such as `s.len == 0`, and conditions that compare the index with the length, such as `i < s.len` or `s.len - i < 4`

`s[s.len]` is the sentinel of a slice such as `[:0]const u8`, and is not reported. It is not reported either when the file does not show the type of `s`.

**Bad:**
```zig
fn definiteOob() void {
    const arr = [_]u8{ 1, 2, 3 };
    _ = arr[5]; // index 5 >= length 3
}

fn possibleOob(flag: bool) void {
    const arr = [_]u8{ 1, 2, 3 };
    var idx: i32 = 1;
    if (flag) {
        idx = 5;
    }
    _ = arr[@intCast(idx)]; // idx may be 1 or 5
}

fn afterSpaces(s: []const u8) u8 {
    var i: usize = 0;
    while (i < s.len and s[i] == ' ') i += 1;
    return s[i]; // i is s.len when there is nothing but spaces
}
```

**Good:**
```zig
fn safeAccess() void {
    const arr = [_]u8{ 1, 2, 3 };
    _ = arr[2]; // index 2 < length 3
    _ = arr[1];
}

fn afterSpacesChecked(s: []const u8) u8 {
    var i: usize = 0;
    while (i < s.len and s[i] == ' ') i += 1;
    if (i == s.len) return 0;
    return s[i];
}
```

Limitations:
- The length of a slice is known only from conditions. The length of the result of a call or of a slice operation such as `s[2..]` is not
- An index that is computed from a checked variable, such as `i + 1` after `i < s.len`, is not reported
- No interprocedural bounds tracking
- Handles basic `+`/`-` arithmetic in index expressions only
- An index that changes through a compound assignment, such as `idx += 1`, is computed for a local integer variable with a known value. A compound assignment that a loop repeats gives an index that the checker does not know
- Loop-derived index ranges may be too imprecise to report in all cases

### invalidated-pointer

Reports a pointer or slice into a standard container that is used after a call that can have moved the elements. A list or a map that needs more memory copies its elements and releases the old memory, so every older pointer into it is invalid. Tests rarely show this, because most calls do not move anything.

**Bad:**
```zig
const p = &list.items[0];
try list.append(gpa, 2);
p.* = 1; // `append` can have released this memory

for (list.items) |x| {
    if (x > 9) try list.append(gpa, x / 10); // the loop goes on over the old elements
}

const first = try map.getOrPut(gpa, "a");
const second = try map.getOrPut(gpa, "b");
first.value_ptr.* = 1; // the second call can have moved the first value

try list.appendSlice(gpa, list.items[0..2]); // copies from its own old memory
```

**Good:**
```zig
try list.append(gpa, 2);
list.items[0] = 1; // read `items` again after the growth

const p = &list.items[0];
list.appendAssumeCapacity(2); // never moves the elements
p.* = 1;

var i: usize = 0;
while (i < list.items.len) : (i += 1) {
    const x = list.items[i];
    if (x > 9) try list.append(gpa, x / 10);
}
```

What it follows:

- **Containers:** the lists, deques, priority queues, hash maps, array hash maps and multi array lists of `std`, whose type zwanzig finds in a declaration. A `SegmentedList` never moves its elements.
- **Pointers in a local or a capture:** `&list.items[i]`, `list.items`, a slice of it, a field or an array element inside an element, the results of `addOne`, `getPtr`, `getEntry`, `getOrPut`, `keys`, `values` and the iterators, and copies of these. An element that is read by value (`const node = list.items[i];`) is a copy for every type. A pointer in it leads elsewhere and stays valid.
- **Growing calls:** the methods whose documentation in `std` says that they invalidate pointers when more memory is needed. A call that fails moves nothing, so an `errdefer` or a `catch` of that call may use the pointer.

A finding is *definite* when the container has grown on every path to the use, and *possible* when it has on some of them, or when the variable can point elsewhere (`const p = if (c) &list.items[0] else other;`). Both are warnings. The config key [`possible`](CONFIG.md#settings-of-a-rule) sets the severity of the possible findings or turns them off.

Not reported:

- A read of what the variable itself holds, such as the `len` of a slice or the `found_existing` of a `getOrPut` result.
- A pointer after a method that keeps the memory: `orderedRemove`, `swapRemove`, `pop`, `insertAssumeCapacity` and the like. It stays valid, but it can show another element. `HashMap.remove` moves nothing.
- A pointer after `deinit`, `clearAndFree` or `toOwnedSlice`. This is a use after free and not a matter of growth.
- Growth in a function that also reserves capacity for the container (`ensureUnusedCapacity`, `initCapacity`, ...), reads its `capacity`, or empties it with `clearRetainingCapacity`. The rule does not know how much memory there is. A reserving call itself counts as growth.
- A pointer after the name of the container got another value (`const old = self.list.items; self.list = .empty;`), or after `move()`. The old memory no longer depends on that name.
- A container whose address goes to another function after the growth, or that is a part of something whose address does.
- A variable whose own address is taken, or that is assigned in a `defer`.

Known limits:

- Growth inside a called function is not seen, such as `self.add(x)` where `add` appends to `self.list`.
- A container is recognized by a type that is written down: `var list: std.ArrayList(u32) = .empty;`, but not `var list = std.ArrayList(u32).empty;`.
