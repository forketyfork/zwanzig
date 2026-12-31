//! The dataflow of `stack-escape-engine` must come to an end on every function. Its rules for
//! addresses and joins are checked here on generated functions, whose loops move, slice and store
//! values of all origins. The seed is fixed, so each run checks the same functions. When the
//! dataflow does not end, neither does this test.

const std = @import("std");
const src = @import("src");
const checker = src.checkers.stack_escape_engine.StackEscapeEngineChecker.checker;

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

const Generator = struct {
    allocator: std.mem.Allocator,
    random: std.Random,
    code: std.ArrayList(u8) = .empty,

    fn write(self: *Generator, text: []const u8) !void {
        try self.code.appendSlice(self.allocator, text);
    }

    fn statement(self: *Generator) !void {
        for (statements[self.random.uintLessThan(usize, statements.len)]) |char| {
            const names: []const u8 = switch (char) {
                'V', 'W' => "abcd",
                'P', 'Q' => "st",
                'F' => "pq",
                'X', 'Y' => "xy",
                else => &.{char},
            };
            try self.code.append(self.allocator, names[self.random.uintLessThan(usize, names.len)]);
        }
        try self.write("\n");
    }

    fn block(self: *Generator, depth: u32) std.mem.Allocator.Error!void {
        for (0..self.random.intRangeAtMost(usize, 2, 6)) |_| {
            const choice = self.random.uintLessThan(u32, 100);
            if (depth > 0 and choice < 30) {
                try self.write("while (i < n) : (i += 1) {\n");
                try self.block(depth - 1);
                try self.write("}\n");
            } else if (depth > 0 and choice < 45) {
                try self.write("if (n == i) {\n");
                try self.block(depth - 1);
                try self.write("} else {\n");
                try self.block(depth - 1);
                try self.write("}\n");
            } else {
                try self.statement();
            }
        }
    }
};

test "the dataflow of stack-escape-engine ends on generated functions" {
    // The checking allocator of the tests would take most of the time.
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var prng = std.Random.DefaultPrng.init(237);
    for (0..function_count) |index| {
        defer _ = arena.reset(.retain_capacity);
        var generator: Generator = .{ .allocator = allocator, .random = prng.random() };
        try generator.write(prelude ++ function_start);
        try generator.block(3);
        try generator.write("return a;\n}\n");
        const code = try allocator.allocSentinel(u8, generator.code.items.len, 0);
        @memcpy(code, generator.code.items);
        errdefer std.debug.print("function {d}:\n{s}\n", .{ index, code });

        var source = src.Source.init(allocator, "generated.zig", code);
        try std.testing.expectEqual(0, (try source.ast()).errors.len);
        var diagnostics: std.ArrayList(src.Diagnostic) = .empty;
        try checker.checkAst(&source, allocator, &diagnostics, .{ .build_metadata = null, .type_context = null, .analysis_limits = .{}, .config = null });
    }
}
