//! Random functions with much control flow. Each condition, value and call that has a node of its
//! own in the graph is a call of an event function with a number that occurs once.
//!
//! The functions must compile with every supported Zig version, because only then does the
//! language say what they do; `compiled_check.zig` runs them compiled. So some code is left
//! out, on purpose:
//! - A `continue` in the continue expression of its own loop: all compilers crash.
//! - A jump out of a `comptime` block that is taken, when a run-time jump has the same target
//!   (all compilers crash), or when the target is outside of a run-time branch (Zig 0.15.2 and
//!   0.16.0 crash). So such a `continue` is at the end of a `while` body without another
//!   `continue`, and such a `break` at the end of a labeled block without another `break`. The
//!   event behind the jump never runs: it shows when the graph has lost the jump.
//! - A `continue` of an inline loop under a run-time condition: a compile error.
//! - A run-time `break` of an inline loop out of another construct in it, such as
//!   `l1: inline for (0..2) |_| while (true) { step(3); break :l1; }`: all compilers drop the code
//!   before the `break`, or crash.
//! - A `defer` in a block that a taken compile-time jump leaves: the compiler would have to run it.
//! - A destructuring that declares a target without a type: Zig 0.17.1 crashes at run time when a
//!   later element of the value never completes.

const std = @import("std");
const compat = @import("zwanzig").compat;
const events = @import("events.zig");

pub const Error = std.mem.Allocator.Error;

/// The declarations that the generated functions use.
pub const prelude = @embedFile("prelude.zig");

/// A longer function has no other constructs than a shorter one, and is harder to read.
const max_length = 3000;

/// The source of `function<index>`, without the prelude. The arena keeps the result.
pub fn generate(arena: std.mem.Allocator, seed: u64, index: u64) Error![:0]const u8 {
    var prng: std.Random.DefaultPrng = .init(seed *% 0x9e3779b97f4a7c15 +% index);
    while (true) {
        var generator: Generator = .{ .arena = arena, .random = prng.random() };
        const depth = 2 + generator.below(3);
        const body = try generator.block(depth, "", try generator.print("return int({d});", .{generator.event()}));
        if (generator.event_count < 5 or body.len > max_length) continue;

        const source = try std.fmt.allocPrintSentinel(arena,
            \\fn function{d}() Failure!u32 {{
            \\    var x: u32 = 0;
            \\    var arr = [4]u32{{ 0, 1, 2, 3 }};
            \\    _ = .{{ &x, &arr }};
            \\    {s}
            \\}}
        , .{ index, body }, 0);
        const tree = try compat.parseAst(arena, source);
        if (tree.errors.len != 0) std.debug.panic("the generated function does not parse:\n{s}", .{source});
        return std.fmt.allocPrintSentinel(arena, "{s}", .{try tree.renderAlloc(arena)}, 0);
    }
}

/// A construct that a jump can name.
const Target = struct {
    label: []const u8,
    kind: enum { block, loop, @"switch" },
    has_label: bool = true,
    /// A `break` has a value.
    has_value: bool,
    can_break: bool = true,
    can_continue: bool = false,
    is_inline: bool = false,
    /// The compiler rejects a label without a use.
    label_is_used: bool = false,
};

const Generator = struct {
    arena: std.mem.Allocator,
    random: std.Random,
    event_count: u32 = events.end,
    name_count: u32 = 0,
    /// The constructs around the current code, the innermost one last.
    targets: std.ArrayList(*Target) = .empty,
    /// The compiler rejects a `nosuspend` in another one.
    in_nosuspend: bool = false,
    /// The body of a `defer` cannot return from the function.
    in_deferred: bool = false,

    // Tools.

    fn print(self: *Generator, comptime format: []const u8, args: anytype) Error![]const u8 {
        return std.fmt.allocPrint(self.arena, format, args);
    }

    /// The number of the next event.
    fn event(self: *Generator) u32 {
        self.event_count += 1;
        return self.event_count;
    }

    /// A number for the names that one construct declares.
    fn name(self: *Generator) u32 {
        self.name_count += 1;
        return self.name_count;
    }

    fn below(self: *Generator, limit: u32) u32 {
        return self.random.uintLessThan(u32, limit);
    }

    fn percent(self: *Generator, chance: u32) bool {
        return self.below(100) < chance;
    }

    fn oneOf(self: *Generator, texts: []const []const u8) []const u8 {
        return texts[self.below(@intCast(texts.len))];
    }

    // Jumps.

    fn newTarget(self: *Generator, target: Target) Error!*Target {
        const result = try self.arena.create(Target);
        result.* = target;
        result.label = try self.print("l{d}", .{self.name()});
        return result;
    }

    fn labelPrefix(self: *Generator, target: *const Target) Error![]const u8 {
        return if (target.label_is_used) self.print("{s}: ", .{target.label}) else "";
    }

    fn labeledTarget(self: *Generator, comptime ability: enum { can_break, can_continue }) Error!?*Target {
        var found: std.ArrayList(*Target) = .empty;
        for (self.targets.items) |target| {
            const is_allowed = switch (ability) {
                .can_break => self.canBreak(target),
                .can_continue => target.can_continue,
            };
            if (target.has_label and is_allowed) try found.append(self.arena, target);
        }
        return if (found.items.len == 0) null else found.items[self.below(@intCast(found.items.len))];
    }

    fn canBreak(self: *const Generator, target: *const Target) bool {
        const is_innermost = target == self.targets.items[self.targets.items.len - 1];
        return target.can_break and (is_innermost or !target.is_inline);
    }

    fn innermostLoop(self: *const Generator) ?*Target {
        var index = self.targets.items.len;
        while (index > 0) {
            index -= 1;
            if (self.targets.items[index].kind == .loop) return self.targets.items[index];
        }
        return null;
    }

    /// Code that control does not get past.
    fn jump(self: *Generator, depth: u32) Error![]const u8 {
        switch (self.below(16)) {
            0...3 => if (try self.labeledTarget(.can_break)) |target| {
                target.label_is_used = true;
                if (!target.has_value) return self.print("break :{s}", .{target.label});
                return self.print("break :{s} {s}", .{ target.label, try self.nodeInt(depth -| 1) });
            },
            4...7 => if (try self.labeledTarget(.can_continue)) |target| {
                target.label_is_used = true;
                if (target.kind == .loop) return self.print("continue :{s}", .{target.label});
                return switch (self.below(5)) {
                    0, 1 => self.print("continue :{s} .{s}", .{ target.label, self.oneOf(&.{ "a", "b", "c" }) }),
                    2, 3 => self.print("continue :{s} kind({d})", .{ target.label, self.event() }),
                    else => self.print("continue :{s} (optKind({d}) orelse {s})", .{ target.label, self.event(), try self.jump(depth -| 1) }),
                };
            },
            8...9 => if (self.innermostLoop()) |loop_target| {
                if (self.canBreak(loop_target)) {
                    return if (loop_target.has_value) self.print("break {s}", .{try self.nodeInt(depth -| 1)}) else "break";
                }
            },
            10...12 => if (self.innermostLoop()) |loop_target| {
                if (loop_target.can_continue) return "continue";
            },
            13 => return self.print("die({d})", .{self.event()}),
            else => {},
        }
        if (self.in_deferred) return self.print("die({d})", .{self.event()});
        return switch (self.below(8)) {
            0 => self.print("return error.{s}", .{self.oneOf(&.{ "A", "B" })}),
            1 => self.print("return errInt({d})", .{self.event()}),
            else => self.print("return {s}", .{try self.nodeInt(depth -| 1)}),
        };
    }

    /// A jump that the compiler takes. Its value must be known at compile time. A comptime
    /// `return` is a compile error in a function that is called at run time.
    fn comptimeJump(self: *Generator) Error!?[]const u8 {
        switch (self.below(4)) {
            0 => if (self.innermostLoop()) |target| {
                if (target.can_continue) return "continue";
            },
            1 => if (self.innermostLoop()) |target| {
                if (self.canBreak(target)) return if (target.has_value) "break @as(u32, 1)" else "break";
            },
            2 => if (try self.labeledTarget(.can_continue)) |target| {
                if (target.kind == .loop) {
                    target.label_is_used = true;
                    return try self.print("continue :{s}", .{target.label});
                }
            },
            else => {},
        }
        const target = (try self.labeledTarget(.can_break)) orelse return null;
        target.label_is_used = true;
        return try self.print("break :{s}{s}", .{ target.label, if (target.has_value) " @as(u32, 1)" else "" });
    }

    // Values. All of them are in parentheses, if they are not calls.

    fn condition(self: *Generator, depth: u32) Error![]const u8 {
        if (depth == 0) return self.print("flag({d})", .{self.event()});
        switch (self.below(10)) {
            0...1 => {
                const left = if (self.percent(30)) try self.condition(depth - 1) else try self.print("flag({d})", .{self.event()});
                return self.print("(({s}) {s} ({s}) > 1)", .{ left, self.oneOf(&.{ "and", "or" }), try self.flowInt(depth - 1) });
            },
            2 => return self.print("({s} > 1)", .{try self.flowInt(depth - 1)}),
            3 => return self.print("(optFlag({d}) orelse {s})", .{ self.event(), try self.jump(depth - 1) }),
            else => return self.print("flag({d})", .{self.event()}),
        }
    }

    fn shortCircuit(self: *Generator, depth: u32) Error![]const u8 {
        return self.print("flag({d}) {s} ({s}) > 1", .{ self.event(), self.oneOf(&.{ "and", "or" }), try self.flowInt(depth) });
    }

    /// A boolean for a place where the graph has a node for it.
    fn nodeFlag(self: *Generator, depth: u32) Error![]const u8 {
        if (self.percent(30)) return self.print("flag({d})", .{self.event()});
        const value = try self.shortCircuit(depth);
        return if (self.percent(50)) self.print("({s})", .{value}) else value;
    }

    fn flowFlag(self: *Generator, depth: u32) Error![]const u8 {
        return switch (self.below(4)) {
            0 => self.print("(if (flag({d})) ({s}) else ({s}))", .{ self.event(), try self.nodeFlag(depth), try self.shortCircuit(depth) }),
            1 => self.print("(switch (kind({d})) {{ .a => {s}, .b => {s}, else => {s} }})", .{ self.event(), try self.nodeFlag(depth), try self.jump(depth), try self.nodeFlag(depth) }),
            2 => self.print("(errFlag({d}) catch ({s}))", .{ self.event(), try self.nodeFlag(depth) }),
            else => self.print("(optFlag({d}) orelse ({s}))", .{ self.event(), try self.shortCircuit(depth) }),
        };
    }

    /// An integer for a place where the graph has a node for it.
    fn nodeInt(self: *Generator, depth: u32) Error![]const u8 {
        if (depth == 0 or self.percent(50)) return self.print("int({d})", .{self.event()});
        return self.flowInt(depth);
    }

    /// An integer for an operand. The graph has no node for an operand without control flow, so
    /// it cannot be an event.
    fn operandInt(self: *Generator, depth: u32) Error![]const u8 {
        if (depth == 0 or self.percent(50)) return "1";
        return self.flowInt(depth);
    }

    /// An integer with control flow in its expression.
    fn flowInt(self: *Generator, depth: u32) Error![]const u8 {
        if (depth == 0) return switch (self.below(3)) {
            0 => self.print("(optInt({d}) orelse {s})", .{ self.event(), try self.jump(0) }),
            1 => self.print("(errInt({d}) catch {s})", .{ self.event(), try self.jump(0) }),
            else => self.triedInt(),
        };
        const inner = depth - 1;
        switch (self.below(18)) {
            0 => return self.print("(optInt({d}) orelse {s})", .{ self.event(), try self.jump(inner) }),
            1 => return self.print("(errInt({d}) catch {s})", .{ self.event(), try self.jump(inner) }),
            2 => return self.triedInt(),
            3 => return self.print("(errInt({d}) catch {s})", .{ self.event(), try self.nodeInt(inner) }),
            4 => return self.print("(optInt({d}) orelse {s})", .{ self.event(), try self.flowInt(inner) }),
            5, 6 => {
                const cond = try self.condition(inner);
                var then_value = try self.flowInt(inner);
                var else_value = if (self.percent(50)) try self.jump(inner) else try self.nodeInt(inner);
                if (self.percent(50)) std.mem.swap([]const u8, &then_value, &else_value);
                return self.print("(if ({s}) {s} else {s})", .{ cond, then_value, else_value });
            },
            7, 8 => {
                const is_left_at_comptime = self.percent(15);
                const target = try self.newTarget(.{ .label = "", .kind = .block, .has_value = true, .can_break = !is_left_at_comptime });
                try self.targets.append(self.arena, target);
                defer _ = self.targets.pop();
                target.label_is_used = true;
                const last = if (is_left_at_comptime)
                    try self.print("const g{0d} = comptime z{0d}: {{ if (taken) break :{1s} @as(u32, 1); break :z{0d} 2; }}; step({2d}); break :{1s} g{0d};", .{ self.name(), target.label, self.event() })
                else
                    try self.print("break :{s} {s};", .{ target.label, try self.nodeInt(inner) });
                return self.print("({s}: {s})", .{ target.label, try self.block(inner, "", last) });
            },
            9, 10 => return self.print("({s})", .{try self.loop(inner, true)}),
            11, 12 => return self.print("({s})", .{try self.switchOver(inner, true)}),
            13 => return self.print("({s} +% {s})", .{ try self.flowInt(inner), try self.flowInt(inner) }),
            14 => return self.print("add({s}, {s})", .{ try self.flowInt(inner), try self.operandInt(inner) }),
            15 => return self.print("fromFlag({s})", .{try self.flowFlag(inner)}),
            else => return self.wrappedInt(inner),
        }
    }

    fn triedInt(self: *Generator) Error![]const u8 {
        if (self.in_deferred) return self.print("(errInt({d}) catch {s})", .{ self.event(), try self.jump(0) });
        return self.print("(try errInt({d}))", .{self.event()});
    }

    /// An operand in each kind of expression that has no control flow of its own.
    fn wrappedInt(self: *Generator, depth: u32) Error![]const u8 {
        switch (self.below(10)) {
            0 => {
                if (self.in_nosuspend) return self.flowInt(depth);
                self.in_nosuspend = true;
                defer self.in_nosuspend = false;
                return self.print("(nosuspend ({s}))", .{try self.flowInt(depth)});
            },
            1 => return self.print("Pair.sum(.{{ .first = {s}, .second = {s} }})", .{ try self.flowInt(depth), try self.operandInt(depth) }),
            2 => return self.print("Pair.sum(Pair{{ .second = {s}, .first = {s} }})", .{ try self.operandInt(depth), try self.flowInt(depth) }),
            3 => return self.print("(&[_]u32{{ {s}, {s} }})[1]", .{ try self.flowInt(depth), try self.flowInt(depth) }),
            4 => return self.print("@max({s}, {s})", .{ try self.flowInt(depth), try self.flowInt(depth) }),
            5 => return self.print("@as(u32, {s})", .{try self.flowInt(depth)}),
            6 => return self.print("~@as(u32, {s})", .{try self.flowInt(depth)}),
            7 => return self.print("(@as(?u32, {s}).?)", .{try self.flowInt(depth)}),
            8 => return self.print("arr[{s} & 3]", .{try self.flowInt(depth)}),
            else => return self.print("@as(u32, @intCast((arr[0..(3 + ({s} & 1))]).len))", .{try self.flowInt(depth)}),
        }
    }

    // Constructs that are statements or values.

    fn block(self: *Generator, depth: u32, first: []const u8, last: []const u8) Error![]const u8 {
        const is_left_at_comptime = std.mem.indexOf(u8, last, "if (taken)") != null;
        var statements: []const u8 = first;
        for (0..self.below(4)) |_| {
            const text = if (!is_left_at_comptime and self.percent(15)) try self.deferred(depth) else try self.statement(depth);
            statements = try self.print("{s} {s}", .{ statements, text });
        }
        const end = if (last.len == 0 and self.percent(25)) try self.print("{s};", .{try self.jump(depth)}) else last;
        return self.print("{{ {s} {s} }}", .{ statements, end });
    }

    /// A `defer` or an `errdefer`. Jumps stay inside of the body.
    fn deferred(self: *Generator, depth: u32) Error![]const u8 {
        const keyword = if (!self.in_deferred and self.percent(40)) "errdefer" else "defer";
        const outer_targets = self.targets;
        const was_deferred = self.in_deferred;
        defer {
            self.targets = outer_targets;
            self.in_deferred = was_deferred;
        }
        self.targets = .empty;
        self.in_deferred = true;

        const first = try self.print("step({d});", .{self.event()});
        return self.print("{s} {s}", .{ keyword, if (self.percent(40)) first else try self.block(depth -| 1, first, "") });
    }

    fn loop(self: *Generator, depth: u32, has_value: bool) Error![]const u8 {
        const Head = enum { condition, optional, error_union, count, range, items, endless };
        const head: Head = switch (self.below(if (has_value) 12 else 14)) {
            0...3 => .condition,
            4...5 => .optional,
            6...7 => .error_union,
            8...9 => .count,
            10 => .range,
            11 => .items,
            else => .endless,
        };
        const is_for = switch (head) {
            .count, .range, .items => true,
            .condition, .optional, .error_union, .endless => false,
        };
        const id = self.name();
        const head_text = switch (head) {
            .condition => try self.print("while ({s})", .{try self.condition(depth)}),
            .optional => try self.print("while (optInt({d})) |v{d}|", .{ self.event(), id }),
            .error_union => try self.print("while (errInt({d})) |v{d}|", .{ self.event(), id }),
            .endless => "while (true)",
            .count => try self.print("for (0..count()) |v{d}|", .{id}),
            .range => try self.print("for (0..({s} & 3)) |v{d}|", .{ try self.flowInt(depth), id }),
            .items => try self.print("for (arr[({s} & 1)..(2 + ({s} & 1))], {s}..) |v{d}, w{d}|", .{ try self.flowInt(depth), try self.flowInt(depth), try self.flowInt(depth), id, id }),
        };
        const target = try self.newTarget(.{ .label = "", .kind = .loop, .has_label = self.percent(60), .has_value = has_value });
        try self.targets.append(self.arena, target);
        defer _ = self.targets.pop();

        const continue_text = if (!is_for and self.percent(40)) try self.continueExpression(depth) else "";

        const is_continued_at_comptime = !is_for and self.percent(10);
        target.can_continue = !is_continued_at_comptime;
        const first = switch (head) {
            .condition => "",
            .optional, .error_union, .count, .range => try self.print("_ = v{d};", .{id}),
            .items => try self.print("_ = .{{ v{d}, w{d} }};", .{ id, id }),
            .endless => try self.print("step({d});", .{self.event()}),
        };
        const last = if (is_continued_at_comptime) try self.print("comptime {{ if (taken) continue; }} step({d});", .{self.event()}) else "";
        const body = try self.block(depth, first, last);

        // In the `else`, only the label names the loop, and only a `break` can name it.
        target.can_continue = false;
        target.kind = .block;
        const else_text = switch (head) {
            .endless => "",
            .error_union => if (has_value)
                try self.print("else |err{d}| (code(err{d}) +% {s})", .{ id, id, try self.flowInt(depth) })
            else
                try self.print("else |err{d}| {s}", .{ id, try self.block(depth, try self.print("ignore(err{d});", .{id}), "") }),
            .condition, .optional, .count, .range, .items => if (has_value)
                try self.print("else {s}", .{try self.nodeInt(depth)})
            else if (self.percent(40))
                try self.print("else {s}", .{try self.block(depth, "", "")})
            else
                "",
        };
        return self.print("{s}{s} {s} {s} {s}", .{ try self.labelPrefix(target), head_text, continue_text, body, else_text });
    }

    fn continueExpression(self: *Generator, depth: u32) Error![]const u8 {
        return switch (self.below(10)) {
            0...3 => self.print(": (step({d}))", .{self.event()}),
            4...6 => self.print(": (x = {s})", .{try self.flowInt(0)}),
            else => self.print(": ({{ {s} {s} }})", .{ try self.statement(@min(depth, 1)), try self.statement(@min(depth, 1)) }),
        };
    }

    fn switchOver(self: *Generator, depth: u32, has_value: bool) Error![]const u8 {
        const operand = if (self.percent(70))
            try self.print("kind({d})", .{self.event()})
        else
            try self.print("(optKind({d}) orelse {s})", .{ self.event(), try self.jump(depth) });
        const target = try self.newTarget(.{ .label = "", .kind = .@"switch", .has_label = self.percent(60), .has_value = has_value, .can_continue = true });
        try self.targets.append(self.arena, target);
        defer _ = self.targets.pop();

        const patterns: []const []const u8 = switch (self.below(5)) {
            0 => &.{ ".a", ".b", ".c" },
            1 => &.{ ".a", "else" },
            2 => &.{ ".a, .b", ".c" },
            3 => &.{ ".b", "inline else" },
            else => &.{ ".c", ".a", ".b" },
        };
        // One prong of a value can jump. The others give the value its type.
        const jump_prong = self.below(@intCast(patterns.len + 1));
        var prongs: []const u8 = "";
        for (patterns, 0..) |pattern, index| {
            const prong = if (has_value)
                try if (index == jump_prong) self.jump(depth) else self.nodeInt(depth)
            else switch (self.below(4)) {
                0 => "{}",
                1 => try self.block(depth, "", ""),
                2 => try self.print("step({d})", .{self.event()}),
                else => try self.jump(depth),
            };
            prongs = try self.print("{s} {s} => {s},", .{ prongs, pattern, prong });
        }
        return self.print("{s}switch ({s}) {{ {s} }}", .{ try self.labelPrefix(target), operand, prongs });
    }

    // Statements.

    fn statement(self: *Generator, depth: u32) Error![]const u8 {
        if (depth == 0) return self.simpleStatement(0);
        return switch (self.below(20)) {
            0...3 => self.simpleStatement(depth),
            4...10 => self.branchStatement(depth - 1),
            11...13 => self.operandStatement(depth - 1),
            14...16 => self.placeStatement(depth - 1),
            17, 18 => self.inlineLoop(depth - 1),
            else => self.comptimeStatement(depth - 1),
        };
    }

    fn simpleStatement(self: *Generator, depth: u32) Error![]const u8 {
        return switch (self.below(3)) {
            0 => self.print("step({d});", .{self.event()}),
            1 => self.print("if ({s}) {s};", .{ try self.condition(depth), try self.jump(depth) }),
            else => self.print("x = {s};", .{try self.nodeInt(depth)}),
        };
    }

    fn branchStatement(self: *Generator, depth: u32) Error![]const u8 {
        const id = self.name();
        switch (self.below(12)) {
            0 => return self.print("if ({s}) {s} else {s}", .{ try self.condition(depth), try self.block(depth, "", ""), try self.block(depth, "", "") }),
            1 => return self.print("if (optInt({d})) |v{d}| {s}", .{ self.event(), id, try self.block(depth, try self.print("_ = v{d};", .{id}), "") }),
            2 => return self.print("if (errInt({d})) |v{d}| {s} else |err{d}| {s}", .{
                self.event(),
                id,
                try self.block(depth, try self.print("_ = v{d};", .{id}), ""),
                id,
                try self.block(depth, try self.print("ignore(err{d});", .{id}), ""),
            }),
            3 => return self.print("optVoid({d}) orelse {s};", .{ self.event(), try self.block(depth, "", "") }),
            4 => return self.print("errVoid({d}) catch {s};", .{ self.event(), try self.block(depth, "", "") }),
            5, 6 => return self.switchOver(depth, false),
            7 => {
                const is_left_at_comptime = self.percent(15);
                const target = try self.newTarget(.{ .label = "", .kind = .block, .has_value = false, .can_break = !is_left_at_comptime });
                try self.targets.append(self.arena, target);
                defer _ = self.targets.pop();
                if (is_left_at_comptime) target.label_is_used = true;
                const last = if (is_left_at_comptime) try self.print("comptime {{ if (taken) break :{s}; }} step({d});", .{ target.label, self.event() }) else "";
                const body = try self.block(depth, "", last);
                return self.print("{s}{s}", .{ try self.labelPrefix(target), body });
            },
            else => return self.loop(depth, false),
        }
    }

    /// Statements with control flow in an operand.
    fn operandStatement(self: *Generator, depth: u32) Error![]const u8 {
        const id = self.name();
        switch (self.below(8)) {
            0 => return self.print("_ = {s};", .{try self.flowInt(depth)}),
            1 => return self.print("use({s});", .{try self.flowInt(depth)}),
            2 => return self.print("const k{d} = {s}; use(k{d});", .{ id, try self.flowInt(depth), id }),
            3 => return self.print("const k{d}: u32, const m{d}: u32 = .{{ {s}, {s} }}; use(k{d} +% m{d});", .{ id, id, try self.flowInt(depth), try self.flowInt(depth), id, id }),
            4 => return self.print("const k{d}: bool, var m{d}: u32 = .{{ ({s}) > 1, {s} }}; _ = &m{d}; if (k{d}) {s};", .{ id, id, try self.flowInt(depth), try self.flowInt(depth), id, id, try self.jump(depth) }),
            5 => return self.print("x = (errInt({d}) catch |err{d}| switch (err{d}) {{ error.A => {s}, else => {s}, }});", .{ self.event(), id, id, try self.nodeInt(depth), try self.jump(depth) }),
            6 => return self.print("x = (if (({s}) > 1) @as(?u32, {s}) else null) orelse {s};", .{ try self.flowInt(depth), try self.flowInt(depth), try self.jump(depth) }),
            else => {
                if (self.in_nosuspend) return self.simpleStatement(depth);
                self.in_nosuspend = true;
                defer self.in_nosuspend = false;
                if (self.percent(50)) return self.print("nosuspend use({s});", .{try self.flowInt(depth)});
                return self.print("nosuspend {{ {s} {s} }}", .{ try self.statement(depth), try self.statement(depth) });
            },
        }
    }

    /// Assignments with control flow in the place that they write to.
    fn placeStatement(self: *Generator, depth: u32) Error![]const u8 {
        const id = self.name();
        return switch (self.below(7)) {
            0 => self.print("x +%= {s};", .{try self.nodeInt(depth)}),
            1 => self.print("arr[({s}) & 3] = {s};", .{ try self.flowInt(depth), try self.flowInt(depth) }),
            2 => self.print("arr[({s}) & 3] +%= {s};", .{ try self.flowInt(depth), try self.flowInt(depth) }),
            3 => self.print("x, arr[({s}) & 3] = .{{ 1, 2 }};", .{try self.flowInt(depth)}),
            4 => self.print("x, arr[({s}) & 3] = .{{ {s}, {s} }};", .{ try self.flowInt(depth), try self.flowInt(depth), try self.flowInt(depth) }),
            5 => self.print("arr[({s}) & 3], arr[({s}) & 3] = .{{ {s}, 2 }};", .{ try self.flowInt(depth), try self.flowInt(depth), try self.flowInt(depth) }),
            else => self.print("const k{d}: u32, x = .{{ {s}, {s} }}; use(k{d});", .{ id, try self.flowInt(depth), try self.flowInt(depth), id }),
        };
    }

    fn inlineLoop(self: *Generator, depth: u32) Error![]const u8 {
        const id = self.name();
        const target = try self.newTarget(.{ .label = "", .kind = .loop, .has_label = self.percent(60), .has_value = false, .is_inline = true });
        try self.targets.append(self.arena, target);
        defer _ = self.targets.pop();

        const head = self.below(3);
        // Only here, not under a run-time condition, can a `continue` name the inline loop.
        const first = if (self.percent(75)) jump: {
            const is_labeled = target.has_label and self.percent(50);
            if (is_labeled) target.label_is_used = true;
            break :jump try self.print("step({d}); if ({s}) {s}{s}{s};", .{
                self.event(),
                switch (head) {
                    0 => try self.print("v{d} == 0", .{id}),
                    1 => try self.print("w{d} == 1", .{id}),
                    else => try self.print("@TypeOf(v{d}) == bool", .{id}),
                },
                self.oneOf(&.{ "break", "continue" }),
                if (is_labeled) " :" else "",
                if (is_labeled) target.label else "",
            });
        } else if (head == 1) "" else try self.print("_ = v{d};", .{id});
        const body = try self.block(depth, first, "");

        target.kind = .block;
        const else_text = if (self.percent(40)) try self.print("else {s}", .{try self.block(depth, "", "")}) else "";
        const label = try self.labelPrefix(target);
        return switch (head) {
            0 => self.print("{s}inline for (0..2) |v{d}| {s} {s}", .{ label, id, body, else_text }),
            1 => self.print("comptime var w{0d}: u32 = 0; {1s}inline while (w{0d} < 2) : (w{0d} += 1) {2s} {3s}", .{ id, label, body, else_text }),
            else => self.print("{s}inline for (.{{ 1, true }}) |v{d}| {s} {s}", .{ label, id, body, else_text }),
        };
    }

    /// Code that the compiler runs. The graph has the jumps out of it, also those that are not
    /// taken.
    fn comptimeStatement(self: *Generator, depth: u32) Error![]const u8 {
        const id = self.name();
        const jump_text = (try self.comptimeJump()) orelse return self.simpleStatement(depth);
        const value = try self.print("comptime z{0d}: {{ if (not_taken) {1s}; break :z{0d} 1; }}", .{ id, jump_text });
        return switch (self.below(6)) {
            0 => self.print("comptime {{ if (not_taken) {s}; }}", .{jump_text}),
            1 => self.print("const k{0d} = {1s}; use(k{0d});", .{ id, value }),
            2 => self.print("if ({s}) {s};", .{ self.oneOf(&.{ "taken", "not_taken" }), jump_text }),
            3 => self.print("x = (optInt({d}) orelse {s});", .{ self.event(), value }),
            4 => self.print("use(add({s}, {s}));", .{ try self.flowInt(depth), value }),
            else => self.print("comptime {{ var n{0d} = 0; while (n{0d} < 3) : (n{0d} += 1) {{ if (n{0d} == 1) continue; if (n{0d} == 2) break; }} if (not_taken) {1s}; }}", .{ id, jump_text }),
        };
    }
};
