//! The dataflows of `stack-escape-engine` and `invalidated-pointer` must come to an end on every
//! function. Their rules for addresses and joins are checked here on generated functions, whose
//! loops move, slice and store values of all origins, and grow the containers behind pointers. The seed is fixed, so each run checks the same functions. When the
//! dataflow does not end, neither does this test.

const std = @import("std");
const src = @import("src");

const prelude =
    \\const std = @import("std");
    \\const S = struct { p: []const u8, q: []const u8, items: [][]const u8, next: *S, gpa: std.mem.Allocator };
    \\var global: [8]u8 = undefined;
    \\
;

const function_start =
    \\fn f(gpa: std.mem.Allocator, caller: []const u8, n: usize) ![]const u8 {
    \\    var buf: [64]u8 = undefined;
    \\    var fba = std.heap.FixedBufferAllocator.init(&buf);
    \\    var arena = std.heap.ArenaAllocator.init(gpa);
    \\    var a: []const u8 = "";
    \\    var b: []const u8 = &buf;
    \\    var c: []const u8 = caller;
    \\    var d: []const u8 = try gpa.dupe(u8, "x");
    \\    var s: S = undefined;
    \\    var t: S = undefined;
    \\    var x = fba.allocator();
    \\    var y = arena.allocator();
    \\    var list: std.ArrayList([]const u8) = .empty;
    \\    var i: usize = 0;
    \\
;

/// Statements with places: `V` and `W` are slices, `P` and `Q` structs, `F` a field of one, and `X`
/// and `Y` allocators.
const statements = [_][]const u8{
    "V = W;",
    "V = W[1..];",
    "V = P.F;",
    "P.F = V;",
    "P = Q;",
    "P.next = &Q;",
    "P.next = Q.next;",
    "V = P.next.F;",
    "P.next.F = V;",
    "P.items = &.{ V, W };",
    "P.items = list.items;",
    "V = P.items[0];",
    "P.items[i] = V;",
    "X = Y;",
    "P.gpa = X;",
    "X = P.gpa;",
    "V = try X.dupe(u8, W);",
    "try list.append(X, V);",
    "V = list.items[0];",
    "V = if (n == 1) W else P.F;",
    "V = std.mem.trim(u8, W, \" \");",
    "V = &global;",
};

const function_count = 100;

/// What the functions for one checker are made of.
const Language = struct {
    checker: *const src.checker.Checker,
    start: []const u8,
    statements: []const []const u8,
    /// The names that a placeholder in a statement stands for, or null for any other character.
    names: *const fn (placeholder: u8) ?[]const u8,
    end: []const u8,
};

const stack_escape: Language = .{
    .checker = &src.checkers.stack_escape_engine.StackEscapeEngineChecker.checker,
    .start = prelude ++ function_start,
    .statements = &statements,
    .names = struct {
        fn names(placeholder: u8) ?[]const u8 {
            return switch (placeholder) {
                'V', 'W' => "abcd",
                'P', 'Q' => "st",
                'F' => "pq",
                'X', 'Y' => "xy",
                else => null,
            };
        }
    }.names,
    .end = "return a;\n}\n",
};

/// `V` and `W` are pointers to an element, `S` a slice, `L` and `M` lists, and `G` the result of
/// `getOrPut`.
const invalidated_pointer: Language = .{
    .checker = &src.checkers.invalidated_pointer.InvalidatedPointerChecker.checker,
    .start =
    \\const std = @import("std");
    \\const List = std.ArrayList(u32);
    \\fn grow(list: *List) void {
    \\    _ = list;
    \\}
    \\fn f(gpa: std.mem.Allocator, x: *List, y: *List, map: *std.AutoHashMapUnmanaged(u32, u32), n: usize) !u32 {
    \\    var a: *u32 = &x.items[0];
    \\    var b: *u32 = &y.items[0];
    \\    var c: *u32 = map.getPtr(1).?;
    \\    var s: []u32 = x.items;
    \\    var g = try map.getOrPut(gpa, 1);
    \\    var h = try map.getOrPut(gpa, 2);
    \\    var i: usize = 0;
    \\
    ,
    .statements = &.{
        "V = W;",
        "V = &L.items[i];",
        "V = &s[1];",
        "V.* = W.*;",
        "s = L.items[1..];",
        "s = s[1..];",
        "try L.append(gpa, V.*);",
        "try L.appendSlice(gpa, s);",
        "try L.appendSlice(gpa, L.items);",
        "L.append(gpa, 1) catch { V.* = 1; };",
        "L.appendAssumeCapacity(1);",
        "try L.ensureUnusedCapacity(gpa, 1);",
        "grow(L);",
        "V = try L.addOne(gpa);",
        "G = try map.getOrPut(gpa, 3);",
        "V = G.value_ptr;",
        "V = map.getPtr(2) orelse W;",
        "try map.put(gpa, V.*, 2);",
        "defer V.* = 0;",
        "errdefer V.* = 0;",
        "for (L.items) |*e| { e.* = V.*; try M.append(gpa, 1); }",
        "{ var it = map.iterator(); while (it.next()) |e| try map.put(gpa, e.key_ptr.*, 0); }",
        "if (n == i) continue;",
        "if (n == i) break;",
        "if (n == i) return V.*;",
    },
    .names = struct {
        fn names(placeholder: u8) ?[]const u8 {
            return switch (placeholder) {
                'V', 'W' => "abc",
                'L', 'M' => "xy",
                'G' => "gh",
                else => null,
            };
        }
    }.names,
    .end = "return a.*;\n}\n",
};

const Generator = struct {
    language: *const Language,
    allocator: std.mem.Allocator,
    random: std.Random,
    code: std.ArrayList(u8) = .empty,

    fn write(self: *Generator, text: []const u8) !void {
        try self.code.appendSlice(self.allocator, text);
    }

    fn statement(self: *Generator, in_loop: bool) !void {
        const language = self.language;
        const template = while (true) {
            const candidate = language.statements[self.random.uintLessThan(usize, language.statements.len)];
            const jumps = std.mem.endsWith(u8, candidate, "continue;") or std.mem.endsWith(u8, candidate, "break;");
            if (in_loop or !jumps) break candidate;
        };
        var token_start = true;
        for (template) |char| {
            // A placeholder is a word of its own.
            const names = if (token_start) language.names(char) else null;
            token_start = !std.ascii.isAlphanumeric(char) and char != '_' and char != '@' and char != '"';
            try self.code.append(self.allocator, if (names) |choices| choices[self.random.uintLessThan(usize, choices.len)] else char);
        }
        try self.write("\n");
    }

    fn block(self: *Generator, depth: u32, in_loop: bool) std.mem.Allocator.Error!void {
        for (0..self.random.intRangeAtMost(usize, 2, 6)) |_| {
            const choice = self.random.uintLessThan(u32, 100);
            if (depth > 0 and choice < 30) {
                try self.write("while (i < n) : (i += 1) {\n");
                try self.block(depth - 1, true);
                try self.write("}\n");
            } else if (depth > 0 and choice < 45) {
                try self.write("if (n == i) {\n");
                try self.block(depth - 1, in_loop);
                try self.write("} else {\n");
                try self.block(depth - 1, in_loop);
                try self.write("}\n");
            } else {
                try self.statement(in_loop);
            }
        }
    }
};

test "the dataflow of stack-escape-engine ends on generated functions" {
    try checkGenerated(&stack_escape);
}

test "the dataflow of invalidated-pointer ends on generated functions" {
    try checkGenerated(&invalidated_pointer);
}

fn checkGenerated(language: *const Language) !void {
    // The checking allocator of the tests would take most of the time.
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var prng = std.Random.DefaultPrng.init(237);
    for (0..function_count) |index| {
        defer _ = arena.reset(.retain_capacity);
        var generator: Generator = .{ .language = language, .allocator = allocator, .random = prng.random() };
        try generator.write(language.start);
        try generator.block(3, false);
        try generator.write(language.end);
        const code = try allocator.allocSentinel(u8, generator.code.items.len, 0);
        @memcpy(code, generator.code.items);
        errdefer std.debug.print("function {d}:\n{s}\n", .{ index, code });

        var source = src.Source.init(allocator, "generated.zig", code);
        try std.testing.expectEqual(0, (try source.ast()).errors.len);
        var diagnostics: std.ArrayList(src.Diagnostic) = .empty;
        try language.checker.checkAst(&source, allocator, &diagnostics, .{ .build_metadata = null, .type_context = null, .analysis_limits = .{}, .config = null });
    }
}
