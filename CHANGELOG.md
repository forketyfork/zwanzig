# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog 1.1.0](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed

- The analysis of large functions uses much less memory and time. For a project with a function of 2,100 lines, the peak is 320 MB instead of 1,460 MB, and the run takes half of the time. The reports stay the same, except that in a function with more than 25 optionals whose address is taken, other ones can be reported. (#275)
- `store-violations-engine`, `divide-by-zero-engine` and `slice-bounds-engine` report defects that only one of several paths has, with the default settings. Before, the paths were merged where they meet, for example at the end of a function with a `try`. So the leak in `const buf = try gpa.alloc(u8, 1); use(buf);` and the possible division by zero in `if (flag) d = 0; return n / d;` were reported only with `"use_widening": false`. (#287)
- The default of `max_worklist_steps` is 400,000 instead of 200,000, because a step is faster and needs less memory. Larger functions are analyzed completely. (#411)

### Fixed

- `store-violations-engine` reports a resource that leaks on a `break` or a `continue` of a loop, and a second release when both releases are under conditions. (#387)
- `store-violations-engine` reports a resource that leaks in each round of a `while (true)` loop, and all leaks of a function with many independent ones. (#387)
- `store-violations-engine` no longer reports the release of a variable that starts with `null` or `undefined` in each round of a loop, such as `var message: ?[*:0]u8 = null; exec(&message); free(message);`, as a second release. (#287)
- `store-violations-engine` no longer reports a leak when a struct that owns a resource is copied to another variable or put into another struct. (#389)
- `store-violations-engine` no longer reports a leak of memory from an arena that is in a struct field, such as `self.alloc` or `options.temp`, when code in the same file fills the field with the arena. (#401)
- `store-violations-engine` no longer reports a leak for `if (buf.len > 0) gpa.free(buf);`, because a slice without elements needs no release. (#287)
- The engine checkers follow `continue :label 1` into the prong of the number, and not into every prong. (#287)
- `divide-by-zero-engine` and `slice-bounds-engine` know that a `for` over an array with elements runs, and that two loops over the same slice both run or both do not. `for (items) |x| total += x.size; for (items) |x| use(x.size / total);` is no longer reported. (#391)
- A function with hundreds of checks on different variables no longer slows down the run. An example with 800 checks takes 0.8 s and 480 MB instead of 2.5 s and 2.2 GB. (#411)
- The engine checkers know that a variable is `null` after `var x: ?T = null;` and `x = null;`. They no longer report code that cannot run, such as the body of `if (x) |value|`, or a double free of an optional that is set to `null` after the free. (#399)

## [0.23.0] - 2026-12-31

### Added

- The `invalidated-pointer` rule reports a pointer or a slice into a standard list or map that is used after a call that can have moved the elements, such as `const p = &list.items[0]; try list.append(gpa, 2); p.* = 1;`. It also reports a loop over `list.items` that appends to the same list, a pointer from `map.getPtr()` or `map.getOrPut()` after a `put()`, and `list.appendSlice(gpa, list.items[a..b])`. The rule is on by default and gives a warning; turn it off with `--skip invalidated-pointer` or `disabled_rules`, or only its possible findings with the key `possible`. (#383)
- `stack-escape-engine` now reports memory that a `defer` frees when the function returns: `defer arena.deinit(); return arena.allocator().dupe(u8, text);` or `defer list.deinit(gpa); return list.items;`, also when it is stored in longer-lived storage. The message names the `defer`. (#347)
- `stack-escape-engine` now reports a pointer to a local that is stored in a local list or map and leaves the function with it. (#348)

### Changed

- `divide-by-zero-engine` and `slice-bounds-engine` learn from comparisons, bools, enum tags and the prongs of a `switch`, in `if`, `while`, `std.debug.assert` and inside an expression. They now report `if (x == 0) return @mod(10, x);`, `if (s.len == 0) return s[0];`, `while (i <= s.len) : (i += 1) sum += s[i];` and `s[i]` after a scan loop that can stop at the end of `s`. (#267)
- `optional-unwrap` no longer reports an unwrap in a `test`, or in a function that is declared in one, because the panic is the assertion there. It still reports one where a null check shows that the value is `null`. Helper functions outside of a test are checked as before. (#349)

### Fixed

- A very deep expression, such as a chain of 20,000 operators in generated code, no longer crashes the run. Zwanzig reports a file with more than 12,000 levels as one that does not parse, and analyzes the other files. (#295)
- The engine checkers no longer report code that a comparison makes unreachable or safe, such as `if (d != 0) return n / d;` with `d` equal to 0, or `x.?` after `assert(x == .tag)`. (#267)
- `divide-by-zero-engine` and `slice-bounds-engine` report a finding as possible, and not as definite, when some paths have a value that is not known. (#350)
- The engine checkers no longer keep the known value of a variable that code can change without an assignment to it: a local whose address is given to a function or stored in a pointer, a global after a call, a capture by pointer, the output of `asm`, and an assignment in a labeled block or a `comptime` block. `var x: u8 = 0; init(&x); return 10 / x;` is no longer reported as a division by zero. A branch on such a variable, such as `if (ok)` after `var ok = false; set(&ok);`, is now analyzed. (#266)
- The release of an owner by a `free_owned` model now closes an open handle that the owner holds. It was reported as "free without tracked allocation". (#408)
- `sentinel-alloc` reports an allocation only when it sees that a slice without the sentinel receives it, such as a `[]u8` field or a return type `[]u8`. Before, it reported every allocation that it could not prove safe, which was mostly wrong on real code. (#359)
- `store-violations-engine` now follows who owns a resource. It no longer reports a leak for a resource that is stored in a variable of a container, also of a `struct` inside a function (#301), that is returned or passed on through a cast, a branch, a nested literal or a call (#303), or that a function may keep or free. It now reports a leak when a function only reads the resource (`return buf.len;`), passes it to functions that only read or fill it, or returns it on some paths only.
- `store-violations-engine` no longer reports the free of an empty slice, and of memory whose origin is not known, as "free without tracked allocation". (#305)
- `store-violations-engine` now recognizes an allocator by its declared type, so `gpa: std.mem.Allocator` is tracked like `allocator` (#306), and tracks more allocating methods and functions, such as `dupeZ`, `alignedAlloc`, `realloc` and `std.mem.join`.
- `store-violations-engine` no longer takes every call that returns a `std.posix.fd_t` for an open. The body of the called function decides: a getter gives a handle that something else owns (#302). A method is found by the type of its receiver and no longer by its name alone (#304).
- `optional-unwrap` no longer reports an unwrap of `@typeInfo` data, such as `@typeInfo(T).@"union".tag_type.?`, also through constants and captures, of a `comptime` parameter or a field of one, and an unwrap in a function that returns `type`. The outcome of these is fixed when the program is compiled. (#311)
- `identifier-style` now knows what a call gives when the called function is reached through a constant, such as `pub const TaggedUnion = @import("union.zig").TaggedUnion;`. (#307)
- `stack-escape-engine` no longer reports the address of a field or an element of a local whose type is not known, such as `const run = b.addSystemCommand(...); return &run.step;`: the local may be a pointer. `&run` itself is still reported, and so is `&x.field` when the type of `x` is known to be a value. (#307)
- The rules that follow the control flow (`store-violations-engine`, `optional-unwrap`, `divide-by-zero-engine`, `slice-bounds-engine`, `stack-escape-engine`) now run a deferred statement where its block is left: at the end of the block and at each `break`, `continue`, `return` and `try` that leaves it. Before, a `defer` in an inner block or a loop counted only at the end of the function. This removes false reports, and a resource that is released twice this way is now found. (#329)
- `store-violations-engine` no longer takes a variable that is declared with `try`, or with a `catch` that gives a value, for an error. A resource that is released before `return n;` is no longer reported as a double-free with the release in an `errdefer`, which does not run there. (#372)
- `store-violations-engine` no longer reports a double-free or a double-close when a function of the same file that releases its parameter, or a field of it, is called for two different resources. A resource that such a function always releases counts as released in the caller. (#329)
- `store-violations-engine` no longer reports a leak of memory from an arena, a fixed buffer or the allocator of a `std.Build`: it is released with its allocator. (#329)
- `stack-escape-engine` no longer reports threads that are kept in a local array or list and joined by a later loop, such as `for (threads) |t| t.join();`, also in a `defer`. It now reports a thread whose handle another `spawn` overwrites before the join, and the threads of earlier rounds when a `spawn` in a loop fails and the function returns without a join. (#308)
- `stack-escape-engine` no longer reports `const final = buf; return &final;` in a private function that is called at compile time only. (#309)

## [0.22.0] - 2026-12-31

### Added

- `identifier-style` takes the accepted styles of types, functions, constants and variables from the config file, for C bindings and for projects with another convention. (#362)
- A JSON Schema of the config file, `zwanzig.schema.json`, so that an editor can complete and check `.zwanzig.json`. The file can name it with the key `$schema`. (#286)
- `rules` in the config file sets the severity of a rule, for example `"rules": { "todo": { "severity": "error" } }`. For `divide-by-zero-engine` and `slice-bounds-engine`, `possible` sets the severity of the findings that hold on some paths only, or turns them off. (#285)
- `--fail-on <severity>` sets the lowest severity of a finding that fails the run. With `--fail-on error`, warnings and hints are reported and zwanzig exits with status 0. (#285)
- `--format github` writes GitHub Actions workflow commands, so that a workflow shows the findings as annotations on a pull request without code scanning. (#284)
- The `errdefer-without-error` rule reports an `errdefer` in a function whose return type cannot hold an error, such as `?[]u8` or `void`. It never runs, so its cleanup does not happen. The rule is on by default and gives a warning; turn it off with `--skip errdefer-without-error` or `disabled_rules`. (#342)
- `stack-escape-engine` now knows where the memory of a standard allocator or container lies. It reports a returned `FixedBufferAllocator`, arena or `ArrayList.initBuffer` list over a local buffer, memory from such an allocator also through struct fields, reassignments and called functions, memory of `stackFallback`, and an allocator that points to a local arena, as in `return .{ .arena = arena, .gpa = arena.allocator() };`. A local with the name `allocator` is no longer taken for one with heap memory by its name. (#237)
- The `suspicious-expression` rule reports code that compiles and is nearly always a typo: the same expression on both sides of an operator (`a.len == a.len`), `x != 1 or x != 2`, an assignment of a value to itself, an `if` with two equal branches, a condition that repeats an earlier one of the same `else if` chain, and `x >= 0` or `x < 0` for an unsigned value, as in `while (i >= 0) : (i -= 1)`. The rule is on by default and gives a warning; turn it off with `--skip suspicious-expression` or `disabled_rules`. (#328)

### Changed

- `empty-catch-engine` and `swallowed-error` now also check a `catch` inside a larger expression, such as `use(read() catch {})`, and in the block of an `orelse` or of a labeled block that gives a value. (#262)
- `swallowed-error` no longer reports a handler that is one value or one jump, such as `catch null`, `catch 0` or `catch continue`, also as the prong of a `switch`. The rule option `report_defaults` brings these reports back. (#363)
- A path that does not exist or cannot be read no longer stops the run. Zwanzig analyzes the other files, names the path and the cause on stderr, and exits with 1. The `json` output has the new array `read_failures`, and `sarif` reports a notification with the id `read-error`. (#274)
- Every finding now has the range of the code that it is about, with the end after its last character. Before, many findings had an empty range at their first character, so the text output drew one caret and SARIF marked nothing. A finding that pointed at the `(` or `=` in the middle of a call or statement now starts where that call or statement starts on the same line, so its column can differ; its line does not. A finding about a whole file is an empty range at its start. (#293)

### Fixed

- The engine rules (`optional-unwrap`, `divide-by-zero-engine`, `slice-bounds-engine`, `store-violations-engine` and others) now follow `break`, `continue` and labels. Before, they took the code after a `break` or a `continue` to run next, so `while (x != null) { if (c) { x = next(); continue; } use(x.?); }` was reported, and a release before a `break` counted as a double free in the next iteration. They also follow a jump inside an expression, such as `const y = x orelse break;`, labeled blocks and switches, `while (true)`, and calls that never return, such as `std.process.exit(1)`. (#262)
- `optional-unwrap` no longer reports an unwrap in a `comptime` block or in code that control does not reach. (#262)
- `stack-escape-engine` no longer reports a joined thread when the handler of a failed `spawn` leaves, as in `const t = std.Thread.spawn(...) catch return; t.join();`. (#262, #308)
- `unused-decl` no longer reports a public declaration that another file uses through an alias of a re-exported file (`const windows = os.windows;`), through a chain of re-exports or through a conditional import. (#315)
- `unused-decl` no longer reports a declaration that is used through `anytype`, a type parameter, a field of a generic type or another value whose type it does not know. On the Zig 0.16.0 standard library, this and #315 remove about a third of the reports of the rule. (#316)
- `unused-decl` and `stack-escape-engine` resolve an `@import` path relative to the importing file only. `../../a.zig` was taken for `a.zig`, an absolute path for a relative one, and a path relative to the current directory matched from any file. (#276)
- A `build.zig` in the current directory that cannot be read is now reported. Before, `unused-decl` ignored the error and could report the public API of the package. (#276)
- `store-violations-engine` now reports the leak of a resource that a field holds at the assignment to the field. It was reported at line 1 of the file. (#370)
- `store-violations-engine` now recognizes a close with an argument (`file.close(io)`), through the type (`std.Io.File.close(file, io)`), through an alias (`posix.close(fd)`), of the raw handle (`posix.close(file.handle)`), as the argument of a method (`loop.close(file)`), and inside another expression (`if (linux.close(fd) != 0)`). It no longer reports a leak for these, and it now reports a double close and a use after close with them. A method named `close` of a type that is not a handle, such as a path of a drawing, no longer counts as the close of a resource. (#292)
- `store-violations-engine` no longer takes an element, a pointee or a field for the resource that holds it. `free(list[0]); free(list[1]); free(list);`, `free(p.*); destroy(p);`, the free of each node of a linked list, and a free after the field got a new value are no longer reported as double frees. A double free or a use of the same element or field (`free(node.name); return node.name;`) is reported. (#300)
- `swallowed-error` no longer reports a handler that keeps the error value, passes on another error, or asserts with `unreachable` or `@panic` that the error does not happen (#321). `empty-catch-engine`, `empty-errdefer` and `empty-defer` accept a block that has a comment, and `swallowed-error` a handler with one (#322). The messages say that a comment inside the handler explains an ignored error.
- `identifier-style` asks what a name holds instead of guessing from its spelling: captures and parameters that hold a type are PascalCase (#318), a TitleCase field or function no longer makes a constant a "type alias" (#319), an annotated constant such as `const allocator: std.mem.Allocator = ...` is not reported as a type, also in the message of `unused-decl` (#320), and names of functions may be camelCase. An underscore between two digits is accepted in a PascalCase name (`Sha3_256`).
- A block with more than 64 statements is now analyzed completely. Before, `optional-unwrap` ignored a guard or an assignment after the 64th statement, `stack-escape-engine` ignored a `join()` there, and zwanzig printed the warning `processing may be incomplete`. (#313)
- Files larger than 10 MB are now analyzed. Before, one such file ended the run with `error: StreamTooLong` and no file name. (#274)
- On a file that does not parse, only the rules that read its text or tokens report: `todo`, `dupe-import` and `unknown-suppression`. The other rules reported names as unused because the parser had dropped their uses. `unused-decl` now counts every name in such a file as used in the other files too. (#317)
- The range of an `unreachable-code-engine` finding no longer includes the blank lines after the code. (#293)
- The text output no longer draws one caret more than the range is long, and its carets stay under the code after tabs and non-ASCII characters. (#294)
- SARIF columns count Unicode code points, so a finding after a non-ASCII character is marked at the right place. (#294)
- `optional-unwrap` now recognizes an assertion that is called through an alias, such as `const assert = std.debug.assert;` or `const expect = std.testing.expect;`, as a guard. (#290)
- The engine checkers no longer treat the code after `if (a != null and b != null) return;` as unreachable when `a` is known to be not null, nor the code in and after an `if` on a `bool` that `orelse return` assigned. The same holds for the body of `if (a == null or b == null)`. A problem in such code was not reported before. (#261)
- `optional-unwrap` now reports an unwrap of `a` after `if (a == null and b == null) return;`, because `a` can still be `null`. (#261)
- `optional-unwrap` now follows each way in which a condition with `and` and `or` gets its value. It no longer reports `a orelse b.?` after `if (a == null and b == null) return;`, an unwrap after the combinations of two checks are handled one by one, an unwrap after a check of more than two optionals or after `assert(a != null and b != null)`, or an unwrap guarded by an earlier check when a condition on the same optional follows. (#261)
- `stack-escape-engine` no longer reports a value whose declared type holds no pointer when that type is an enum, a union, a vector or `Self`, or has an optional or error union in it, such as `struct { mode: Mode, limit: ?u32 }`. It also no longer takes a field that a function reads through an `anytype` parameter for the pointer itself: `fn statsOf(p: anytype) Stats { return p.stats; }`. (#250)
- `stack-escape-engine` now reports `return rawOf(&buf);` where `rawOf` returns the `ptr` of its parameter or of a slice in it. (#250)
- Zwanzig no longer crashes on declarations that depend on themselves, in one file or through several. This affected `unused-decl` (`const a: b.T = undefined; const b: a.T = undefined;`) and `slice-bounds-engine` (`const i = i + 1;` used as an index). The type or value of such a declaration is unknown. (#273)
- `stack-escape-engine` no longer takes very long on local constants that name each other many times. A constant at the end of a chain of more than eight constants is now recognized as known at compile time, so a pointer to it is not reported. (#330)
- `slice-bounds-engine` no longer takes `x orelse 7` for 7 when `x` is not known. This gave a wrong "definitely out of bounds" for `const i = maybe orelse 7; items[i]`. (#273)
- `slice-bounds-engine` no longer takes very long on an index that is computed through many constants, each of which names the one before it twice. (#273)
- `identifier-style` no longer reports names that the author cannot choose: the name of an `extern` or `export` variable, constant or function, and the root declarations that `std` looks up by a name outside the style, such as `DllMain` and `std_options_FilePermissions`. A Zig alias of such a symbol is still checked. (#281)

## [0.21.0] - 2026-12-30

### Changed

- `return-local-ptr` is now part of `stack-escape-engine`, so a returned pointer to a local is reported once, as an error. The old name still works in this release, and the next one will not accept it: `--do` and `enabled_rules` select `stack-escape-engine` for it, a suppression comment that has it suppresses `stack-escape-engine`, and in `--skip` and `disabled_rules` it has no effect. Zwanzig prints a warning when a flag or the config file has it. (#204)
- `stack-escape-engine` now reads from the body of a called function or method, also in a file imported by path, which arguments its result points into. It reports `return self.view(&buf);`, `return if (c) &x else p;`, a `dupe` of pointers to locals, and node lists of `std.zig.Ast` methods over a local buffer. (#204)
- `stack-escape-engine`, `return-local-ptr` and `unused-decl` now read declared types from the analyzed files that a file imports by path, such as `@import("node.zig")`. `const node = try Node.create(gpa); return &node.base;` is no longer reported when `create` of another file returns a pointer, and the address of an element of an array that a function of another file returns by value is now reported. (#200)
- `return-local-ptr` now recognizes an array type and a pointer return type through an alias, such as `const Buffer = [4]u8;`. (#200)
- A `receiver_type` that is not a plain type name, such as `"*MyType"` or `"std.ArrayList(u8)"`, is now an error in the config file. The type is compared without the pointer and the generic arguments, so such a model matched nothing. Write `"MyType"` or `"std.ArrayList"`. (#251)

### Fixed

- `receiver_type` in every escape model and resource model now matches a receiver that is a parameter, a field, a pointer, a capture or an instance of a generic type. Before, only an escape model with `captures_into: receiver` did, and only for some of these. A receiver declared with `@This()` or `Self` now matches a model for the name of its struct, and no longer one for `Self`. Any other type is compared as the source spells it, so a receiver declared as `fs.File` is an `fs.File` and no longer a `std.fs.File`. The result of a method called on an `anytype` value no longer gets its type from another method of the same name. See "How `receiver_type` is compared" in `docs/CONFIG.md`. (#251)
- A call that only reads a local, such as `return serialize(&salt, out);`, is no longer reported as returning a pointer to it. A call of a function that zwanzig does not see, such as one of another package, is no longer reported either. (#204)
- `unused-decl` no longer reports a private function that is called as a method in a file that is a struct (`self.helper()` with `const Foo = @This();`), nor a declaration that is used as a decl literal, such as `.fast`. On the Zig 0.16.0 standard library this removes 628 wrong reports. (#268)
- `unused-decl` now reports an unused declaration that has the same name as a field of an enum or a union in the file. (#268)
- `stack-escape-engine` no longer reports a pointer to a `comptime var` or to a local of a `comptime { }` block. (#200)
- `return-local-ptr` no longer reports a copy made with an allocator that is a field, such as `self.gpa.dupe(u8, &buf)`, or a copy of structs that hold no pointers. (#200)

## [0.20.0] - 2026-12-29

### Added

- The `--exclude <pattern>` flag (repeatable) and the `exclude` key of the config file keep files and directories out of a directory scan, for example `zwanzig --exclude .tmp --exclude vendor .`. A name matches at any depth; a pattern with `/` is a path relative to the current directory (flag) or to the directory of the config file (key); `*`, `?` and `**` are supported. A path that you name is analyzed even when a pattern matches it. See "Exclude paths" in `docs/USAGE.md`. (#240)
- The `unknown-suppression` rule reports a suppression comment that names a rule that zwanzig does not know, such as `// zwanzig-disable-next-line: empty-catch` for `empty-catch-engine`, with the nearest known name. Before, such a comment was accepted and suppressed nothing. The rule is on by default and gives a warning; turn it off with `--skip unknown-suppression` or `disabled_rules`. (#254)

### Changed

- An escape model with `captures_into: receiver` now reports only when the receiver outlives the function (it is reached through a parameter or a container-level variable) and the capture is not undone before the exit. A capture into a local receiver is no longer reported. Its `receiver_type` now also matches a receiver held through a pointer, a field, and an instance of a generic type, by the declared type as the source spells it (`sink: *Sink` is a `Sink`, `list: *std.ArrayList(T)` is a `std.ArrayList`). (#202)
- A rule name that zwanzig does not know is now an error in `--do`, `--skip` and in `enabled_rules` and `disabled_rules` of the config file. Zwanzig prints the name, the nearest known name and the list of known names, and exits with status 1. Before, such a name was accepted: `--do todo-comment` ran no rule and reported `No issues found.` A config file that names a rule that does not exist, for example `empty-catch` instead of `empty-catch-engine`, now fails until you correct or remove the name. (#239)
- A command line flag that zwanzig does not know is now a usage error. Zwanzig prints the flag and the nearest known flag, exits with status 1 and analyzes no file. Before, such a flag had no effect: `zwanzig --exclud vendor .` analyzed `vendor`, and `--do=todo` ran every rule. Every argument that starts with `-` is now a flag, so a command line with a mistyped flag, a `--flag=value` form or a path such as `-generated.zig` now fails; write such a path after the new `--` argument, which makes every following argument a path. (#253)
- A key that zwanzig does not know is now an error in the config file, at the top level and in the entries of `resource_models` and `escape_models`. Zwanzig prints the key and the nearest known key and exits with status 1. Before, such a key had no effect: a config file with `enabled_rule` or `excludes` ran every rule on every file. A config file with a mistyped or unsupported key now fails until you correct or remove the key. (#253)

### Fixed

- The analysis engine now recognizes a variable in the value of a labeled `break`, in a range bound, in a type expression and in a nested container. `optional-unwrap` no longer reports `break :blk value.?;` after `if (value == null) return;`, and `divide-by-zero-engine` now reports `break :blk n / zero;` for a constant `zero`. (#200)
- `unused-decl` now reports an unused declaration that has both a type and an alignment, such as `const buffer: [16]u8 align(16) = undefined;`. (#200)
- `unused-decl` no longer reports a declaration that is used only in the continue expression of a `while`, such as `step` in `while (i < n) : (i += step) {}`. (#200)
- `unused-parameter` no longer reports a parameter that is used as a range bound (`for (0..n)`), as the value of a `break`, as an array length (`[n]u8`), or in a field type or a parameter type of a container declared in the function, such as `T` in `return struct { items: [capacity]T };`. On the Zig 0.16.0 standard library the rule reported 727 parameters, all of them used. (#200)
- `unused-parameter` now reports a parameter whose name appears in a nested function only as an enum value, or only where a capture of the same name is in scope. (#200)
- `unused-decl` and `unused-parameter` no longer report a name that is used only as the sentinel, the alignment, the bit range or the address space of a pointer type, such as `page_size` in `[]align(page_size) u8`. (#200)
- `shadowed-variable` now reports a shadowing declaration in the continue expression of a `while`, in a type written in a variable declaration or a function signature, in the tag type of a container, in an operand of `asm`, and the tag capture of a switch case (`|value, tag|`). It also treats `@"name"` and `name` as the same name. (#200)
- `stack-escape-engine` now reports a stack-backed value that the function stores where it outlives the call: through a pointer parameter (`out.* = &n;`, `self.p = &x;`), in a container-level `var`, or in a standard container that outlives the function (`list.append(gpa, &x)`, `map.put(key, &x)`). A store that is undone before the function returns, such as `self.top = &frame; defer self.top = null;`, is not reported, and neither is a store into a `threadlocal var`. (#202)
- `stack-escape-engine` no longer reports a value copied out of a view of a local: `return view.len;` or `return view[0];` after `const view = buf[0..n];`, an element that is a struct of scalars declared in the file, or a field read through a pointer to a local, such as `return head.status;` after `const head = &response.head;`. (#202, #247)
- A comment that only starts like a suppression comment, such as `// zwanzig-disabled for now` or `// zwanzig-disable-all`, is no longer one. Before, it turned all rules off for the rest of the file. (#254)
- A suppression comment with rule names now works in a file with CRLF line ends. Before, the last name of the comment was not recognized. (#254)
- An error in the config file now names the file, the key and what the value must be, for example `invalid config file .zwanzig.json: "enabled_rules" must be an array of strings` or `"resource_models[1].kind" must be "alloc", "free", "free_owned", "open" or "close"`. A JSON syntax error has the line and the column. Before, the message was `Invalid config file format` or `Invalid JSON in config file`. A config file that cannot be read, such as a directory, is no longer reported as invalid JSON. (#253)
- An error about the value of a flag now names the flag and the value, for example `invalid value 'none' for --threads: expected a positive integer`. (#253)
- The log line `analyzing with N rule(s)` now gives the number of rules and checkers that run, not the number that exist. (#239)
- `stack-escape-engine` now reports a function that returns a view of a local buffer made by the standard library, such as `var buf: [32]u8 = undefined; return try std.fmt.bufPrint(&buf, "{d}", .{n});`, also through a local, a struct literal or an alias such as `const fmt = std.fmt;`. The functions are `std.fmt.bufPrint`, `bufPrintZ` and `bufPrintSentinel`, `std.ascii.lowerString` and `upperString`, `std.fs.path.basename`, `extension` and `stem`, and `std.mem.sliceTo`, `span`, `trim`, `trimStart`, `trimEnd`, `asBytes`, `sliceAsBytes`, `bytesAsSlice` and `bytesAsValue`. A scalar read through the view, such as `text.len` or `text[0]`, is not reported. (#201)
- A directory scan now skips `.zig-cache/`, the local cache of current Zig releases, and `zig-pkg/`, where Zig 0.16.0 and later put the fetched dependencies. Before, zwanzig analyzed the generated files and the code of the dependencies. A path that you name, such as `zwanzig zig-pkg/some-dependency`, is still analyzed. (#234)
- `stack-escape-engine` no longer reports a field of a pointer from `f() catch continue` or `f() catch break`, such as `const node = get() catch continue; return &node.base;`. (PR #232)
- `stack-escape-engine` no longer reports the address of a field of memory from `x.allocator().create(T)`, such as `const n = fba.allocator().create(Node) catch unreachable; return &n.base;` with a `FixedBufferAllocator` over a buffer of the caller. It now reports memory from a `FixedBufferAllocator` over a local buffer that leaves the function, such as `var fba = std.heap.FixedBufferAllocator.init(&buf); return fba.allocator().create(Node) catch unreachable;`, also when the allocator is first stored in a local such as `const allocator = fba.allocator();`. (#203)
- `sentinel-alloc` now reports a local whose `catch` yields a plain slice from a labeled block, such as `dupeZ(u8, path) catch blk: { ...; break :blk fallback; }`, as it does for `catch fallback`. (PR #232)
- `optional-unwrap` now reports an unwrap when the optional is assigned again after its null check, such as `try expect(x != null); x = next(); x.?` or `if (x == null) return; x = next(); x.?`. This holds for variables, fields and array elements, and for every kind of guard. An assignment of a value that cannot be `null`, such as `x = 5`, keeps the guard. (#230)
- The engine checkers (`divide-by-zero-engine`, `slice-bounds-engine`, `optional-unwrap`, `store-violations-engine`) now see a compound assignment such as `x -= 1`, `x +%= 1` or `x <<= 2`. A local integer variable gets the computed value, so `var x: u8 = 1; x -= 1; return 10 / x;` is reported, and `var idx: usize = 3; idx -= 1; arr[idx]` on an array of three elements is not. Any other target, and a counter that a loop changes, has a value that the checkers do not know. Before, the variable kept the value and the conditions that it had before the assignment, which gave false reports such as a division by a counter that started at 0. (#242)
- `divide-by-zero-engine` no longer takes a float literal such as `0.5` for the integer 0 when it is assigned to a variable whose type is an alias of a float type. (#242)
- `unused-parameter` no longer reports a parameter whose only use is in the value of a `break` or of a `continue` to a labeled switch, such as `const v = blk: { break :blk lookup(key) orelse 0; };`. The engine checkers now also resolve the variables in such a value. (PR #263)
- `optional-unwrap` no longer reports an unwrap in the body of a loop whose condition is the null check, such as `while (x != null) { use(x.?); x = next(); }`, or after a loop without `break` that runs while the optional is `null`, such as `while (x == null) x = next();`. An unwrap after an assignment of the optional in the body is still reported. (#241)
- `optional-unwrap` now reports an unwrap after `x = try f();` or `x = f() catch return;` when the file declares `f` with an optional under the error union, such as `fn f() !?T`. The assignment still counts as a guard when the return type of `f` is not known. (#243)
- `optional-unwrap` now reports an unwrap of a field when the variable that holds the field is assigned again after the null check, such as `if (box.value == null) return; box = other; box.value.?`. This also holds for nested fields and for an assignment through a pointer or to an element, such as `box.* = other;`. (#244)
- `optional-unwrap` no longer reports `x = x.? + 1` when a `const` flag or a `try` assignment guards it, or `self.value.?` right after `self.value = 5`. (#230)
- `todo` no longer takes `//` or `/*` inside a string literal, a character literal, a multiline string literal or a quoted identifier for the start of a comment. Before, a string such as `"src/**"` made the rule report a later `"todo"` string, and `"// TODO"` was reported as a comment. `/* */` is no comment in Zig and is no longer searched. (#252)
- A `// zwanzig-disable`, `// zwanzig-disable-next-line` or `// zwanzig-enable` text inside a string literal no longer suppresses or enables diagnostics. Only a real comment is a suppression directive. (#252)
- The project-wide pass of `unused-decl` no longer takes minutes and gigabytes of memory on a large set of files. Its time now grows in proportion to the analyzed code, not with the number of declarations times the number of files: on 6,700 files it takes about 2.5 seconds, where it took more than 3 minutes. The reported diagnostics are the same. (#235)
- The project-wide pass of `unused-decl` no longer crashes when files import each other in a cycle with `pub usingnamespace @import(...)`. (#235)

## [0.19.0] - 2026-12-28

### Added

- zwanzig warns when the `minimum_zig_version` in the `build.zig.zon` of the analyzed project has another minor version than the Zig frontend that the binary embeds. Each analyzed file is checked against the manifest that governs it, so a nested project gets its own warning. The warning goes to stderr and names both versions and the release archive to use. (#206, PR #216)
- zwanzig lists the files that its embedded Zig parser cannot parse, with the first syntax error of each, on stderr after the results. Rules that need the syntax tree skip such a file. When no issue is found, the text output says `No issues found in the files that parse.` instead of `No issues found.` (#206, PR #216)

### Fixed

- The `uri` of a SARIF location is now a percent-encoded URI reference, so a file name with `#`, `?`, `%`, a space or `:` opens in SARIF viewers. (PR #221)
- `divide-by-zero-engine` and `slice-bounds-engine` now find a division or an index inside a struct initializer, an array initializer or the operand of a bitwise operator, such as `return S{ .v = 1 / zero };`. Before, these checkers skipped the function parts that sat below such a node. (#211, PR #213)
- `optional-unwrap` no longer reports an unwrap that a null check or an earlier assignment guards when the unwrap sits inside a struct initializer, an array initializer or the value of a destructuring declaration, and no longer reports such an unwrap in an argument of a test assertion. (#211, PR #213)
- Local variables of a method of a nested struct, of a block inside a struct initializer, and members of a nested container no longer count as visible in the whole file, so a same-named parameter of another function no longer gets their type. (#211, PR #213)
- `divide-by-zero-engine` and `slice-bounds-engine` no longer report a division or an index inside the operand of `@TypeOf`, which the compiler does not evaluate, such as `const r: @TypeOf(a[5]) = 1;`. (#211, PR #213)
- `slice-bounds-engine` no longer reports an index into a variable initialized with `@bitCast` of an array literal, such as `const blk: [4]u64 = @bitCast([_][16]u8{ a, b });`. (#212, PR #213)
- Output that is redirected to a file, such as `zwanzig src 2> warnings.txt`, no longer loses lines: the log lines, the warnings and the results overwrote each other. (PR #216)
- `slice-bounds-engine` no longer takes the array of a same-named local of another function or block for a parameter or a capture, so `fn b(buf: []const u8) u8 { return buf[10]; }` is not reported as out of bounds when an earlier function declares `var buf: [4]u8`. (#215, PR #218)
- `optional-unwrap` no longer reports an unwrap after `if (a == null or b == null) return ...;` or `break :blk ...;`, nor `a == null or a.? == x` and `a != null and b != null and a.? == b.?`, and recognizes the lazy-initialization guard in a block whose last statement ends with `;`. A negated or compound condition now proves only what it implies: `if (a == null and flag) 0 else a.?` and `!(a == null and flag) and a.? == 1` are reported, `if (a == null or flag) 0 else a.?` is not. (#214, PR #217)
- `optional-unwrap` no longer reports an unwrap that a null check guards when the check is stored in a `const` flag first, such as `const on = x != null and row == 0; if (on) return x.?;`. A `var` flag, a parameter and a flag whose initializer does not prove the check still do not guard, and neither does a flag when the optional is assigned between the flag and the unwrap. (#219, PR #220)
- `optional-unwrap` no longer reports an unwrap to the left of an operator or a call when a guard precedes the statement, such as `try expect(x != null); x.? -= 1;` or `assert(q != null); q.?.clear();`. (#226, PR #228)
- `optional-unwrap` no longer reports an unwrap after an assignment whose `catch` leaves the code on every path, such as `x = f() catch |err| { log(err); return err; }; use(x.?);`. A `catch` that can yield a value, such as `catch null`, still does not guard. (#226, PR #228)
- `swallowed-error` no longer reports `catch |err| switch (err) {}`, the form that discards an empty error set. A `switch` with prongs that drop the error is still reported. (#209, PR #210)
- `sentinel-alloc` no longer reports a local without a type annotation that keeps the `[:0]` type of `dupeZ`, `allocSentinel`, `allocPrintSentinel` or a sentinel `allocWithOptions`/`readToEndAllocOptions`, such as `const path_z = try allocator.dupeZ(u8, path); defer allocator.free(path_z); try openC(path_z);`. The rule now follows the local through its block and still reports when it is returned from a function that returns `[]u8`, stored in a field or variable without a sentinel, appended to a container, or passed to a `[]T` parameter. (#181, PR #208)
- `stack-escape-engine` no longer reports a value that a thread captures when the function joins the thread with `defer thread.join();`, also inside a `defer { ... }` block. A `defer` that an earlier `try` can skip, an `errdefer`, `defer thread.detach();` a join under a condition in the `defer` body, a join in a labeled `defer` block or a `catch` handler, and a `var` thread handle are still reported. (PR #207)

### Changed

- A file that does not parse now fails the run: zwanzig exits with 1, the same status as for issues, and the stderr message starts with `error:`. The `json` output has a `parse_failures` array, and the `sarif` output reports an unsuccessful invocation with one error notification per file. A project written for another Zig release, which a binary of the wrong frontend silently skipped, no longer passes. See "Exit status" in `docs/USAGE.md`. (#206, PR #221)
- `optional-unwrap` now also reports `.?` in a `return` or `break` value, in an operand of most binary operators, in call arguments and in initializers, such as `return opt.?;`, which `docs/RULES.md` has always listed as bad. The rule skipped these positions before. (#214, PR #217)
- Release archives for the Zig 0.15.2 frontend keep being published with every release. The plan to drop them in v0.18.0, stated in the 0.15.0 notes, no longer applies. (PR #199)
- Type-aware checks no longer switch off for a file that parses but does not compile with the embedded Zig frontend, such as a file with an unused local or with a builtin of another Zig release. In such a file, `unused-decl` and `identifier-style` now name the kind of a declaration as in any other file, for example `Constant 'x' is never used` instead of `Declaration 'x' is never used`. Reports on code that compiles do not change. zwanzig no longer generates ZIR, which it never used for its type information, so the binaries are smaller: 24 to 31 % for a Linux `ReleaseFast` build. (PR #207)
- For users of zwanzig as a library: `ZirBridge` is now `DeclIndex` (`src/types/decl_index.zig`, facade `src/types.zig`), `Source.zirBridge()` is `Source.declIndex()` and `TypeContext.getZirBridge()` is `TypeContext.getDeclIndex()`. `hasZir()`, `getInstructionCount()`, `error.AstGenFailed` and the unused `ParamInfo`, `FnInfo` and `CallExprTypeInfo` types are removed. (PR #207)

## [0.18.1] - 2026-12-28

### Fixed

- The release binaries no longer crash with `Illegal instruction` on a CPU without AVX-512 or other extensions of the machine that built them. The x86_64 binaries now run on any x86-64 CPU. (#226, PR #227)

## [0.18.0] - 2026-12-01

### Changed

- Analysis of large functions is up to 40 % faster: copying and widening the analysis state no longer grows its hash tables entry by entry. The reports do not change. (#195, PR #196)
- Analysis with every rule enabled is up to three times faster on code with large functions: `optional-unwrap`, `divide-by-zero-engine`, `slice-bounds-engine`, `store-violations-engine`, `empty-catch-engine` and `swallowed-error` now share one analysis of each function instead of running six identical ones. The reports do not change. (#188, PR #194)

### Fixed

- `return-local-ptr` no longer reports a function that returns an allocator's copy of a local buffer, such as `return allocator.dupe(u8, try selfExePath(&buf));`. The result of an allocating method of a recognized allocator is new memory. `stack-escape-engine` also recognizes `alignedAlloc`, `alignedCreate` and the Zig 0.17 `print` as allocating methods. (#190, PR #191)
- `unused-parameter` no longer reports a parameter that is used only in a destructuring declaration, such as `const a, const b = .{ n, n + 1 };`. Names declared by a destructuring declaration now also resolve in the other rules and checkers. (#186, PR #193)
- `stack-escape-engine` no longer reports the address of a field or element reached through a local pointer whose type the file declares but the rule did not resolve. Examples are `const pc = try Connection.Plain.create(gpa); return &pc.connection;`, `@as(*T, @ptrCast(...))`, `catch` of a call, file-scope functions and fields of the file's own struct (`b.graph.arena.create(...)`). An element of a call result whose type is declared in another file, such as `&keys[i]` with `const keys = slice.items(.key);`, is no longer reported either. (#185, PR #187)
- `unused-parameter` no longer reports a parameter that a function in a nested container captures, such as a comptime `T` or callback used by a method of a returned `struct`. A nested function that declares a parameter of the same name is still treated as using its own. (#189, PR #192)
- `stack-escape-engine` no longer reports the address of a local `const` whose value is known at compile time, such as `const tmp = comptime encode(s); return &tmp;`, `const x = n + 1; return &x;` with a `comptime` parameter `n`, or a copy of a file-scope constant. The compiler stores such a constant in global data. A `const` that names a runtime value, such as a parameter, a `var` or a call, is still reported. (#182, PR #184)
- `deinit-lifecycle` no longer reports `defer allocator.free(a)` together with `errdefer allocator.free(b)` as a duplicate cleanup: the two calls free different objects. The same call with the same arguments in both `defer` and `errdefer` is still reported. (#180, PR #183)

## [0.17.0] - 2026-12-01

### Changed

- The Zig 0.17 frontend now targets Zig 0.17.1 instead of Zig 0.17.0. Source builds require Zig 0.17.1, and release archives are named `zig-0.17.1`. (PR #136)

### Fixed

- `stack-escape-engine` no longer reports the address of a struct or array literal that holds a capture of an `inline for` over comptime-known values, such as `inline for (.{ 1, 2 }) |v| { return &.{ .a = v, .b = 2 }; }`: the loop unrolls at compile time. A capture over a runtime array, such as a parameter or a `var`, is still reported. (#176, PR #179)
- `stack-escape-engine` now reports the address of a struct literal that holds the result of a call, such as `return &.{ .a = parse(1), .b = 2 };`: the call runs at run time, so the literal lives on the stack. Calls under `comptime`, `@call(.compile_time, ...)`, calls that return a type (`Make(u8)`, `std.ArrayList(u8)`) and function references such as an allocator vtable are still not reported. (#175, PR #178)
- `stack-escape-engine` no longer reports the address of an array literal whose elements are all known at compile time, such as `return &.{ .{ 1, 2 }, .{ 3, 4 } };`, `&.{ -1, 2 }`, `&.{ origin.a, limit + 1 }` or `&.{ &counter }`. Literals with a runtime element, including the result of a call, are still reported. (#174, PR #177)
- `stack-escape-engine` now reports the address of a struct literal that holds a runtime value or the address of a local, such as `return &Pair{ .a = n, .b = 2 };`. It used to treat every struct literal as static memory. A literal whose fields are constants, functions or comptime parameters, such as an allocator vtable, is still not reported. (#172, PR #173)
- `stack-escape-engine` no longer reports a pointer or slice to a `const` local whose initializer is made only of literals (`const a = [_]u8{ 1, 2, 3 }; return &a;`): the language reference stores such a value in the global constant data section. A `const` with a runtime element or one built from a parameter is still reported. (#170, PR #171)
- Type lookups now resolve a local to the declaration visible at the reference, not to a same-named local in another function. This fixes a crash when locals in different functions were initialized from each other by name (`var remaining = bytes;` in one function, `const bytes = remaining;` in another), as in the Zig 0.17.0 standard library's `compress/flate/Compress.zig`, and missed `stack-escape-engine` reports where a parameter took the allocator type of another function's local. Files with many same-named locals are also much faster: the 0.17.0 `zig/AstGen.zig` took about 14 minutes. (#167, #169, PR #168)
- The project-wide `unused-decl` pass now finishes on large projects. Long field-access chains such as `root.a.b.c` and files with many same-named bindings such as `self` kept it from finishing, for example on the Zig standard library, which now takes a few seconds. The reports do not change. (#152, #157, PR #164)
- `stack-escape-engine` recognizes an allocator by its declared type (`gpa: std.mem.Allocator`, `arena: Allocator` with `const Allocator = std.mem.Allocator;`), not only by its name. The address of a field of memory it creates, such as `const node = try gpa.create(Node); return &node.base;`, is no longer reported. (#151, PR #163)
- `return-local-ptr` no longer reports a pointer or slice to a local declared in a `comptime { }` block or as `comptime var`, such as `return &array;` in the standard library's `meta.declList`. Runtime locals are still reported. (#155, PR #156)
- zwanzig no longer crashes on a function that contains a sentinel-terminated array type, such as `[3:0]u8`. The crash stopped the whole run, for example on the standard library's `fmt.zig`, `meta.zig` and `zon/parse.zig`. (#148, PR #154)
- `identifier-style` follows the Zig style guide for type-valued names: functions returning `type`, parameters of type `type` (with or without `comptime`), and constants holding a type (`@FieldType`, `@typeInfo(T).pointer.child`, a `switch` over `@typeInfo`, a `: type` annotation) must be PascalCase. A function that returns a namespace may stay camelCase. A PascalCase constant whose initializer may hold a type (for example `@import(...)` or a labeled block) is no longer reported. (#146, PR #149)
- `zwanzig --version` now reports zwanzig's own version when zwanzig is built as a dependency of another project, instead of the root project's version. (#137, PR #147)
- `stack-escape-engine` no longer reports the address of a declaration reached through a local that holds a type, such as `&Interface.guid` after `const Interface = @typeInfo(P).pointer.child;` or a `switch` over `@typeInfo`. (#142, PR #153)
- `stack-escape-engine` now tracks origins per struct field. Reading a field that holds caller memory from a struct that also holds a stack slice is no longer reported, and assigning a field (`h.local = input;`) replaces the field's old origin. Assigning a stack slice or pointer to a field (`h.safe = buf[0..];`) of a local struct, of an array element or through a pointer is now reported when the field or the struct is returned or captured, and so is the address of a field or array element in a nested local struct (`&h.inner.count`). (#140, PR #141)
- zwanzig built with Zig 0.16.0 or 0.17.1 no longer crashes on files that use a struct, union or enum with field types, alignments or defaults in certain places, such as a struct as a parameter type. The crash stopped the whole run, for example on the standard library's `zig/AstGen.zig`, `Io/Dispatch.zig` and `Io/Uring.zig`. (#143, PR #150)
- `stack-escape-engine` now reports slices and pointers to local arrays stored in a struct initializer that is returned or captured (for example `return .{ .view = buf[0..] };`). It no longer treats the address of an element or field reached through a local pointer, slice or heap allocation, or a scalar or scalar-array value read from a struct or slice, as stack-backed. It now also reports the address of a local slice's own `len` or `ptr`. (#138)
- `stack-escape-engine` no longer reports functions that return a local array by value; returning a pointer or slice to a local array is still reported. (#134)

## [0.16.0] - 2026-11-30

### Added

- Source builds and release artifacts now support the Zig 0.17.0 frontend alongside Zig 0.15.2 and Zig 0.16.0. (#131)

### Fixed

- The default macOS development shell now uses Zig 0.16.0, avoiding the Zig 0.15.2 toolchain failure with current SDKs while retaining an explicit compatibility shell for the older frontend. (#81)

## [0.15.1]

### Fixed

- macOS ARM64 release builds embedding Zig 0.15.2 now use a compatible SDK. ([ziglang/zig#31756](https://codeberg.org/ziglang/zig/issues/31756))

## [0.15.0]

### Added

- `--version` now reports the embedded Zig frontend version. (PR #109)
- A reproducible Zig 0.16.0 development shell and migration compatibility inventory are now available. (PR #110)
- Source builds now support both Zig 0.15.2 and Zig 0.16.0 frontends, with the selected frontend reported by `--version`. (PR #111; follow-up to PR #110)
- Release archives are now published for both Zig 0.15.2 and Zig 0.16.0 frontends, with the frontend version included in each asset name. (PR #115)

### Changed

- README installation instructions now cover release binaries, Zig build dependencies, and GitHub Actions usage. (PR #103)
- Dual-frontend release artifacts are maintained through v0.17.x; v0.18.0 is planned as the first release without a Zig 0.15.2 artifact. (PR #116)

### Fixed

- `--target` no longer crashes after successful analysis when the target triple contains an ABI. (PR #103)
- Typed (ZIR-based) analysis is now explicitly disabled for files the embedded Zig frontend cannot compile, instead of silently producing incomplete type information. (PR #109)
- Analysis cache entries are no longer shared between zwanzig binaries embedding different Zig frontend versions. (PR #109)

## [0.14.0] - 2026-06-01

### Changed

- Shared project-aware import and call resolution across resource, stack-escape, sentinel allocation, and cleanup lifecycle checks, improving precision for identifier calls, typed receivers, FQNs, field-chain receivers, and result-location contexts (#92).

## [0.13.1] - 2026-06-01

### Added

- `unused-decl` now runs a project-wide pass by default when more than one file is analyzed, reporting public top-level declarations unreferenced by any other analyzed file. Package entrypoints, alias-style public API exports, and declarations exposed through a used declaration's type, signature, field, or initializer are excluded to reduce false positives. Package roots are auto-discovered from `build.zig` `root_source_file` entries, and typed receiver and result-location method calls are recognized across files (#91).

## [0.12.2] - 2026-05-27

### Changed

- Per-file scratch now uses libc's allocator instead of an arena over the page allocator. The engine eagerly frees its temporaries, so the arena was retaining roughly an order of magnitude more memory than the analyzer's actual working set. On engine-heavy inputs (notably `0.12.x` after `defer-frees-escapee` landed) this could push peak RSS into multi-GB territory and OOM on CI runners with limited memory (#89).

## [0.12.1] - 2026-05-26

### Fixed

- `store-violations` no longer flags slices returned directly from `appendSlice` as escapes — they are treated as copies (#86).

## [0.12.0] - 2026-05-26

### Added

- New `defer-frees-escapee` rule that detects allocations freed by `defer` while still escaping the function (#79).
- CFG construction now visits `switch` arms, improving coverage for engine-based checkers (#79).

### Changed

- Skip inlining of recursive calls during engine analysis for faster runs on recursive code (#79).
- Build script auto-detects the active macOS SDK via `xcrun` when applying the Zig 0.15.2 macOS link workaround (#82).

### Fixed

- `ExplodedGraph.addEdge` deduplicates edges and remains atomic under allocation failure (#83).

## [0.11.0] - 2026-02-24

### Added

- New `deinit-lifecycle` rule that detects misuse of `deinit` and other cleanup methods, including missing or duplicate calls and reinitialization after cleanup (#72).

## [0.10.0] - 2026-02-20

### Added

- New `slice-bounds-engine` checker for path-sensitive array and slice out-of-bounds detection, including definite and possible OOB access, negative indices, and tracking of array/string literal lengths (#70).

## [0.9.0] - 2026-02-16

### Added

- New `divide-by-zero` engine checker (#67).

### Fixed

- Deduplicate diagnostics that previously appeared multiple times across inlined functions in the store-violations engine (#63).
- Recognize `.call_comma` in `resolveFunctionCall`, fixing missed call sites.

## [0.8.1] - 2026-02-04

### Fixed

- Four engine correctness bugs in the analysis engine (#60).
- `unreachable-code` no longer treats float literals as parseable const ints.
- `optional-unwrap` now treats `debug.assert` as a null-guard.

## [0.8.0] - 2026-02-04

### Added

- New `return-local-ptr` rule that detects functions returning pointers to local stack values (#58).

## [0.7.0] - 2026-02-03

### Added

- `free_owned` ownership model with sentinel-aware typing, improving store-violation precision on owned/freed allocations (#56).

## [0.6.0] - 2026-02-03

### Added

- New `stack-escape-engine` checker that detects stack escapes through spawned threads (#54).

### Changed

- Diagnostic JSON output now uses `std.json` for serialization.

### Fixed

- Cached CFG artifacts are correctly wired through the analysis pipeline (#53).

## [0.5.1] - 2026-02-02

### Changed

- Avoid ZIR lookup for local identifiers, reducing analysis overhead (#51).

### Fixed

- Improved fallback handling for local error-union types (#51).

## [0.5.0] - 2026-02-02

### Changed

- Typed IR is now always on; the previous toggle has been removed (#47).
- Core modules and `optional-unwrap` helpers were split for clearer module boundaries (#48).

### Fixed

- `optional-unwrap` now traverses callee unwraps and applies improved guard recognition (#48).

## [0.4.0] - 2026-02-02

### Added

- New `optional-unwrap` rule that flags forced `.?` unwrapping, with guard-aware analysis to reduce false positives — covers `if`/`if_simple`, `orelse`, early-exit, labeled-block, `try`, `catch`, and `debug.assert` patterns (#44, #45, #46).

## [0.3.0] - 2026-02-01

### Added

- Parallel file analysis with a new `--threads` CLI option and deterministic diagnostic ordering across threads.
- New `unused-parameter` rule.
- New `sentinel-alloc` rule (disabled by default) for sentinel-terminated allocation bugs.
- New `unreachable-code-engine` checker for path-sensitive dead-code detection.
- New `store-violations` engine and checker with ownership and store modeling.
- Type-aware checks added to `identifier-style` and `unused-decl` rules.
- SARIF output format and richer text output with source pointers.
- CFG and lattice-flow visualization via DOT output, with boolean value tracking and const flag detection.

### Changed

- Widening is now enabled by default for engine convergence.
- Default rule filtering: when no config or `--do`/`--skip` flag is present, `sentinel-alloc` is blocklisted.

### Fixed

- No more false-positive leak diagnostics at inlined function exits (#41).
- `unused-parameter` correctly handles generic parameters (#39).
- Cache keys use a deterministic rule order.

## [0.2.4] - 2026-01-25

### Fixed

- `release-check.sh` uses `grep` instead of `rg` for portability in CI environments.

## [0.2.3] - 2026-01-25

### Fixed

- Enforce `release-check` validation in the release workflow.

## [0.2.2] - 2026-01-25

### Changed

- `identifier-style` rule aligned with Zig naming guidance: types vs. values vs. external conventions clarified; `SCREAMING_SNAKE_CASE` restricted to external-convention aliases (#22).

### Fixed

- `identifier-style` treats `if`-expressions yielding types as type aliases and no longer misclassifies call-result types.

## [0.2.1] - 2026-01-24

### Fixed

- Refined `@typeInfo` alias checks and identifier-style type-alias detection.

## [0.2.0] - 2026-01-24

### Added

- Inline comment-based suppression of diagnostics (#16).

## [0.1.1] - 2026-01-24

### Fixed

- Updated `setup-zig` action to v2 in the release workflow (#15).

## [0.1.0] - 2026-01-24

### Added

- Initial release: Zig static analyzer MVP with the `empty-catch` rule, rule-selection flags, and source parsing cache.

[Unreleased]: https://github.com/forketyfork/zwanzig/compare/v0.14.0...HEAD
[0.14.0]: https://github.com/forketyfork/zwanzig/compare/v0.13.1...v0.14.0
[0.13.1]: https://github.com/forketyfork/zwanzig/compare/v0.12.2...v0.13.1
[0.12.2]: https://github.com/forketyfork/zwanzig/compare/v0.12.1...v0.12.2
[0.12.1]: https://github.com/forketyfork/zwanzig/compare/v0.12.0...v0.12.1
[0.12.0]: https://github.com/forketyfork/zwanzig/compare/v0.11.0...v0.12.0
[0.11.0]: https://github.com/forketyfork/zwanzig/compare/v0.10.0...v0.11.0
[0.10.0]: https://github.com/forketyfork/zwanzig/compare/v0.9.0...v0.10.0
[0.9.0]: https://github.com/forketyfork/zwanzig/compare/v0.8.1...v0.9.0
[0.8.1]: https://github.com/forketyfork/zwanzig/compare/v0.8.0...v0.8.1
[0.8.0]: https://github.com/forketyfork/zwanzig/compare/v0.7.0...v0.8.0
[0.7.0]: https://github.com/forketyfork/zwanzig/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/forketyfork/zwanzig/compare/v0.5.1...v0.6.0
[0.5.1]: https://github.com/forketyfork/zwanzig/compare/v0.5.0...v0.5.1
[0.5.0]: https://github.com/forketyfork/zwanzig/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/forketyfork/zwanzig/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/forketyfork/zwanzig/compare/v0.2.4...v0.3.0
[0.2.4]: https://github.com/forketyfork/zwanzig/compare/v0.2.3...v0.2.4
[0.2.3]: https://github.com/forketyfork/zwanzig/compare/v0.2.2...v0.2.3
[0.2.2]: https://github.com/forketyfork/zwanzig/compare/v0.2.1...v0.2.2
[0.2.1]: https://github.com/forketyfork/zwanzig/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/forketyfork/zwanzig/compare/v0.1.1...v0.2.0
[0.1.1]: https://github.com/forketyfork/zwanzig/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/forketyfork/zwanzig/releases/tag/v0.1.0
