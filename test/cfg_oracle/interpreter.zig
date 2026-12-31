//! Runs a function from its syntax tree, and records its events. It knows the part of the
//! language that `generator.zig` uses.
//!
//! The order of the events is what the graph builder is checked against, so nothing here may
//! come from the builder. `compiled_check.zig` compares the interpreter with the compiler.

const std = @import("std");
const compat = @import("zwanzig").compat;
const events_mod = @import("events.zig");

const Ast = std.zig.Ast;
const Node = Ast.Node.Index;
const Events = events_mod.Events;
const Function = events_mod.Function;

pub const Error = std.mem.Allocator.Error || error{
    /// The run is over, but the function did not return.
    Stop,
    /// Control leaves the code: `Interpreter.pending` says to where.
    Jump,
    /// The function has code that the interpreter does not know.
    Unsupported,
};

pub const Outcome = enum {
    /// The function returned a value or an error.
    returned,
    /// It called `die`, or used up its budget of events.
    stopped,
    /// It went on for long without an event. Nothing but the interpreter can stop such a run.
    stuck,
};

const Value = union(enum) {
    void,
    null,
    int: u32,
    flag: bool,
    kind: events_mod.Kind,
    failure: events_mod.Failure,
    /// Whether a type is `bool`.
    is_bool: bool,
    list: []Value,

    fn from(value: anytype) Value {
        return switch (@typeInfo(@TypeOf(value))) {
            .void => .void,
            .int => .{ .int = value },
            .bool => .{ .flag = value },
            .@"enum" => .{ .kind = value },
            .optional => if (value) |payload| from(payload) else .null,
            .error_union => if (value) |payload| from(payload) else |failure| .{ .failure = failure },
            else => comptime unreachable,
        };
    }
};

const Jump = union(enum) {
    @"return": Value,
    @"break": struct { label: ?[]const u8, value: Value },
    @"continue": struct { label: ?[]const u8, value: Value },
};

/// Runs the function once.
pub fn run(arena: std.mem.Allocator, tree: *const Ast, function: Node, events: *Events) (std.mem.Allocator.Error || error{Unsupported})!Outcome {
    var interpreter: Interpreter = .{ .arena = arena, .tree = tree, .events = events };
    _, const body = tree.nodeData(function).node_and_node;
    _ = interpreter.eval(body) catch |err| switch (err) {
        error.Stop => return if (interpreter.steps > Interpreter.max_steps) .stuck else .stopped,
        error.Jump => {
            if (interpreter.pending != .@"return") return interpreter.unsupported(function);
            events.record(events_mod.end);
            return if (events.is_exhausted) .stopped else .returned;
        },
        error.OutOfMemory, error.Unsupported => |other| return other,
    };
    return interpreter.unsupported(function);
}

const Interpreter = struct {
    arena: std.mem.Allocator,
    tree: *const Ast,
    events: *Events,
    variables: std.StringHashMapUnmanaged(Value) = .empty,
    /// Where control goes, after `error.Jump`.
    pending: Jump = undefined,
    steps: usize = 0,

    const max_steps = 100_000;

    fn unsupported(self: *const Interpreter, node: Node) error{Unsupported} {
        std.debug.print("the interpreter does not know this code: {s}\n", .{self.tree.getNodeSource(node)});
        return error.Unsupported;
    }

    fn eval(self: *Interpreter, node: Node) Error!Value {
        self.steps += 1;
        if (self.steps > max_steps) return error.Stop;

        const tree = self.tree;
        const data = tree.nodeData(node);
        switch (tree.nodeTag(node)) {
            .block, .block_semicolon, .block_two, .block_two_semicolon => return self.block(node),
            .@"if", .if_simple => return self.ifElse(node),
            .@"while", .while_simple, .while_cont => return self.whileLoop(node),
            .@"for", .for_simple => return self.forLoop(node),
            .@"switch", .switch_comma => return self.switchOver(node),
            .@"return" => return self.jump(.{ .@"return" = try self.evalOptional(data.opt_node) }),
            .@"break" => {
                const label, const operand = data.opt_token_and_opt_node;
                return self.jump(.{ .@"break" = .{ .label = self.labelText(label.unwrap()), .value = try self.evalOptional(operand) } });
            },
            .@"continue" => {
                const label, const operand = data.opt_token_and_opt_node;
                return self.jump(.{ .@"continue" = .{ .label = self.labelText(label.unwrap()), .value = try self.evalOptional(operand) } });
            },

            .@"try" => switch (try self.eval(data.node)) {
                .failure => |failure| return self.jump(.{ .@"return" = .{ .failure = failure } }),
                else => |value| return value,
            },
            .@"catch" => {
                const operand, const handler = data.node_and_node;
                const value = try self.eval(operand);
                if (value != .failure) return value;
                const catch_token = tree.nodeMainToken(node);
                if (tree.tokenTag(catch_token + 1) == .pipe) try self.declare(catch_token + 2, value);
                return self.eval(handler);
            },
            .@"orelse" => {
                const operand, const alternative = data.node_and_node;
                const value = try self.eval(operand);
                return if (value == .null) self.eval(alternative) else value;
            },
            .bool_and, .bool_or => {
                const left, const right = data.node_and_node;
                const is_and = tree.nodeTag(node) == .bool_and;
                const value = try self.eval(left);
                return if (value.flag == is_and) self.eval(right) else value;
            },

            .grouped_expression => return self.eval(data.node_and_token[0]),
            .@"comptime", .@"nosuspend" => return self.eval(data.node),
            .unwrap_optional => return self.eval(data.node_and_token[0]),
            .address_of => return self.eval(data.node),
            .number_literal => return .{ .int = std.fmt.parseInt(u32, tree.getNodeSource(node), 0) catch return self.unsupported(node) },
            .enum_literal => {
                const kind = std.meta.stringToEnum(events_mod.Kind, tree.tokenSlice(tree.nodeMainToken(node)));
                return .{ .kind = kind orelse return self.unsupported(node) };
            },
            .error_value => {
                const name = tree.tokenSlice(tree.lastToken(node));
                if (std.mem.eql(u8, name, "A")) return .{ .failure = error.A };
                if (std.mem.eql(u8, name, "B")) return .{ .failure = error.B };
                return self.unsupported(node);
            },
            .identifier => return self.identifier(node),
            .field_access => {
                const operand, const field = data.node_and_token;
                if (!std.mem.eql(u8, tree.tokenSlice(field), "len")) return self.unsupported(node);
                return .{ .int = @intCast((try self.eval(operand)).list.len) };
            },
            .array_access => {
                const list_node, const index = data.node_and_node;
                const items = (try self.eval(list_node)).list;
                return items[(try self.eval(index)).int];
            },
            .slice => {
                const slice = tree.fullSlice(node) orelse unreachable;
                const items = (try self.eval(slice.ast.sliced)).list;
                const start = (try self.eval(slice.ast.start)).int;
                const end = (try self.eval(slice.ast.end.unwrap() orelse return self.unsupported(node))).int;
                return .{ .list = items[start..end] };
            },

            .bit_not => return .{ .int = ~(try self.eval(data.node)).int },
            .add, .add_wrap, .bit_and, .greater_than, .less_than, .equal_equal => {
                const left_node, const right_node = data.node_and_node;
                const left = try self.eval(left_node);
                const right = try self.eval(right_node);
                return switch (tree.nodeTag(node)) {
                    .add => .{ .int = left.int + right.int },
                    .add_wrap => .{ .int = left.int +% right.int },
                    .bit_and => .{ .int = left.int & right.int },
                    .greater_than => .{ .flag = left.int > right.int },
                    .less_than => .{ .flag = left.int < right.int },
                    .equal_equal => .{ .flag = std.meta.eql(left, right) },
                    else => unreachable,
                };
            },

            .simple_var_decl, .local_var_decl => {
                const variable = tree.fullVarDecl(node) orelse unreachable;
                const value = try self.eval(variable.ast.init_node.unwrap() orelse return self.unsupported(node));
                try self.declare(variable.ast.mut_token + 1, value);
                return .void;
            },
            .assign, .assign_add, .assign_add_wrap => {
                const place_node, const value_node = data.node_and_node;
                const target = try self.place(place_node);
                if (tree.nodeTag(node) == .assign) {
                    try self.store(target, try self.eval(value_node));
                } else {
                    // The old value is read before the operand runs.
                    const old = self.load(target) orelse return self.unsupported(node);
                    try self.store(target, .{ .int = old.int +% (try self.eval(value_node)).int });
                }
                return .void;
            },
            .assign_destructure => {
                const destructure = tree.assignDestructure(node);
                var targets: [2]Place = undefined;
                if (destructure.ast.variables.len != targets.len) return self.unsupported(node);
                for (destructure.ast.variables, &targets) |variable, *target| target.* = switch (tree.nodeTag(variable)) {
                    .simple_var_decl, .local_var_decl => .{ .variable = tree.tokenSlice((tree.fullVarDecl(variable) orelse unreachable).ast.mut_token + 1) },
                    else => try self.place(variable),
                };
                const values = (try self.eval(destructure.ast.value_expr)).list;
                for (targets, values) |target, value| try self.store(target, value);
                return .void;
            },

            .call, .call_comma, .call_one, .call_one_comma => return self.call(node),
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => return self.builtinCall(node),
            else => {
                var buffer: [2]Node = undefined;
                if (tree.fullStructInit(&buffer, node)) |init| return self.evalList(init.ast.fields);
                if (tree.fullArrayInit(&buffer, node)) |init| return self.evalList(init.ast.elements);
                return self.unsupported(node);
            },
        }
    }

    // Names and places.

    fn declare(self: *Interpreter, token: Ast.TokenIndex, value: Value) Error!void {
        try self.variables.put(self.arena, self.tree.tokenSlice(token), value);
    }

    fn identifier(self: *Interpreter, node: Node) Error!Value {
        const name = self.tree.getNodeSource(node);
        if (self.variables.get(name)) |value| return value;
        const constants = std.StaticStringMap(Value).initComptime(.{
            .{ "null", Value.null },
            .{ "taken", Value{ .flag = true } },
            .{ "not_taken", Value{ .flag = false } },
            .{ "true", Value{ .flag = true } },
            .{ "bool", Value{ .is_bool = true } },
        });
        return constants.get(name) orelse self.unsupported(node);
    }

    /// What an assignment writes to.
    const Place = union(enum) { discard, variable: []const u8, element: *Value };

    fn place(self: *Interpreter, node: Node) Error!Place {
        switch (self.tree.nodeTag(node)) {
            .identifier => {
                const name = self.tree.getNodeSource(node);
                return if (std.mem.eql(u8, name, "_")) .discard else .{ .variable = name };
            },
            .array_access => {
                const items, const index = self.tree.nodeData(node).node_and_node;
                return .{ .element = &(try self.eval(items)).list[(try self.eval(index)).int] };
            },
            else => return self.unsupported(node),
        }
    }

    fn load(self: *const Interpreter, target: Place) ?Value {
        return switch (target) {
            .discard => null,
            .variable => |name| self.variables.get(name),
            .element => |element| element.*,
        };
    }

    fn store(self: *Interpreter, target: Place, value: Value) Error!void {
        switch (target) {
            .discard => {},
            .variable => |name| try self.variables.put(self.arena, name, value),
            .element => |element| element.* = value,
        }
    }

    // Constructs that a jump can name.

    /// The operand of the jump can have a jump of its own, so it must run before `pending` is set.
    fn jump(self: *Interpreter, target: Jump) Error {
        self.pending = target;
        return error.Jump;
    }

    fn evalOptional(self: *Interpreter, node: Ast.Node.OptionalIndex) Error!Value {
        return if (node.unwrap()) |value| self.eval(value) else .void;
    }

    fn labelText(self: *const Interpreter, token: ?Ast.TokenIndex) ?[]const u8 {
        return self.tree.tokenSlice(token orelse return null);
    }

    /// Runs code inside a construct. A `break` from it that names the construct gives a value,
    /// and so does a `continue`; any other jump goes on.
    fn inside(self: *Interpreter, node: Node, label_token: ?Ast.TokenIndex, is_innermost_loop: bool) Error!union(enum) { end: Value, left: Value, continued: Value } {
        const value = self.eval(node) catch |err| {
            if (err != error.Jump) return err;
            const label = self.labelText(label_token);
            switch (self.pending) {
                .@"return" => {},
                .@"break" => |target| if (names(target.label, label, is_innermost_loop)) return .{ .left = target.value },
                .@"continue" => |target| if (names(target.label, label, is_innermost_loop)) return .{ .continued = target.value },
            }
            return err;
        };
        return .{ .end = value };
    }

    /// A jump without a label names the innermost loop.
    fn names(target_label: ?[]const u8, label: ?[]const u8, is_innermost_loop: bool) bool {
        return if (target_label) |name| std.mem.eql(u8, name, label orelse return false) else is_innermost_loop;
    }

    fn block(self: *Interpreter, node: Node) Error!Value {
        const brace = self.tree.nodeMainToken(node);
        const label_token = if (self.tree.tokenTag(brace - 1) == .colon and self.tree.tokenTag(brace - 2) == .identifier) brace - 2 else null;
        var deferred: std.ArrayList(Node) = .empty;
        const result = self.blockStatements(node, label_token, &deferred);
        const returns_error = if (result) |_| false else |err| switch (err) {
            error.Jump => self.pending == .@"return" and self.pending.@"return" == .failure,
            else => return err,
        };

        // The bodies can have jumps of their own.
        const pending = self.pending;
        while (deferred.pop()) |statement| {
            const data = self.tree.nodeData(statement);
            const body = if (self.tree.nodeTag(statement) == .@"defer") data.node else body: {
                if (!returns_error) continue;
                break :body compat.errdeferData(data).body_node;
            };
            _ = self.eval(body) catch |err| return if (err == error.Jump) self.unsupported(statement) else err;
        }
        self.pending = pending;
        return result;
    }

    fn blockStatements(self: *Interpreter, node: Node, label_token: ?Ast.TokenIndex, deferred: *std.ArrayList(Node)) Error!Value {
        var buffer: [2]Node = undefined;
        for (self.tree.blockStatements(&buffer, node) orelse unreachable) |statement| {
            switch (self.tree.nodeTag(statement)) {
                .@"defer", .@"errdefer" => {
                    try deferred.append(self.arena, statement);
                    continue;
                },
                else => {},
            }
            switch (try self.inside(statement, label_token, false)) {
                .end => {},
                .left => |value| return value,
                .continued => return self.unsupported(node),
            }
        }
        return .void;
    }

    fn whileLoop(self: *Interpreter, node: Node) Error!Value {
        const loop = self.tree.fullWhile(node) orelse unreachable;
        while (true) {
            const condition = try self.eval(loop.ast.cond_expr);
            if (!isTaken(condition)) {
                if (loop.error_token) |token| try self.declare(token, condition);
                return self.afterLoop(loop.ast.else_expr, loop.label_token);
            }
            if (loop.payload_token) |token| try self.declare(token, condition);
            switch (try self.inside(loop.ast.then_expr, loop.label_token, true)) {
                .end, .continued => {},
                .left => |value| return value,
            }
            const continue_expression = loop.ast.cont_expr.unwrap() orelse continue;
            switch (try self.inside(continue_expression, loop.label_token, true)) {
                .end => {},
                .left => |value| return value,
                .continued => return self.unsupported(continue_expression),
            }
        }
    }

    fn forLoop(self: *Interpreter, node: Node) Error!Value {
        const loop = self.tree.fullFor(node) orelse unreachable;
        const Input = union(enum) { items: []Value, first: u32 };
        var inputs: [2]Input = undefined;
        var iterations: usize = 0;
        for (loop.ast.inputs, inputs[0..loop.ast.inputs.len]) |input_node, *input| {
            if (self.tree.nodeTag(input_node) == .for_range) {
                const start_node, const end_node = self.tree.nodeData(input_node).node_and_opt_node;
                const start = (try self.eval(start_node)).int;
                input.* = .{ .first = start };
                if (end_node.unwrap()) |end| iterations = (try self.eval(end)).int - start;
            } else {
                input.* = .{ .items = (try self.eval(input_node)).list };
                iterations = input.items.len;
            }
        }

        for (0..iterations) |iteration| {
            for (inputs[0..loop.ast.inputs.len], 0..) |input, index| {
                // The captures have a comma between them.
                const token: Ast.TokenIndex = @intCast(loop.payload_token + 2 * index);
                try self.declare(token, switch (input) {
                    .items => |items| items[iteration],
                    .first => |first| .{ .int = first +% @as(u32, @intCast(iteration)) },
                });
            }
            switch (try self.inside(loop.ast.then_expr, loop.label_token, true)) {
                .end, .continued => {},
                .left => |value| return value,
            }
        }
        return self.afterLoop(loop.ast.else_expr, loop.label_token);
    }

    /// The `else` of a loop, which runs when no `break` leaves the loop. Only a `break` with the
    /// label of the loop names it from there.
    fn afterLoop(self: *Interpreter, else_expression: Ast.Node.OptionalIndex, label_token: ?Ast.TokenIndex) Error!Value {
        const node = else_expression.unwrap() orelse return .void;
        return switch (try self.inside(node, label_token, false)) {
            .end, .left => |value| value,
            .continued => self.unsupported(node),
        };
    }

    fn switchOver(self: *Interpreter, node: Node) Error!Value {
        const full = self.tree.fullSwitch(node) orelse unreachable;
        var operand = try self.eval(full.ast.condition);
        while (true) {
            const prong = (try self.findProng(full.ast.cases, operand)) orelse return self.unsupported(node);
            switch (try self.inside(prong, full.label_token, false)) {
                .end, .left => |value| return value,
                .continued => |value| operand = value,
            }
        }
    }

    fn findProng(self: *Interpreter, cases: []const Node, operand: Value) Error!?Node {
        var else_prong: ?Node = null;
        for (cases) |case_node| {
            const case = self.tree.fullSwitchCase(case_node) orelse unreachable;
            if (case.ast.values.len == 0) else_prong = case.ast.target_expr;
            for (case.ast.values) |value| {
                if (std.meta.eql(try self.eval(value), operand)) return case.ast.target_expr;
            }
        }
        return else_prong;
    }

    // Other code.

    fn ifElse(self: *Interpreter, node: Node) Error!Value {
        const full = self.tree.fullIf(node) orelse unreachable;
        const condition = try self.eval(full.ast.cond_expr);
        if (isTaken(condition)) {
            if (full.payload_token) |token| try self.declare(token, condition);
            return self.eval(full.ast.then_expr);
        }
        if (full.error_token) |token| try self.declare(token, condition);
        return if (full.ast.else_expr.unwrap()) |else_node| self.eval(else_node) else .void;
    }

    /// Whether an `if` or a `while` goes to its body. A payload does.
    fn isTaken(condition: Value) bool {
        return switch (condition) {
            .flag => |flag| flag,
            .null, .failure => false,
            else => true,
        };
    }

    fn evalList(self: *Interpreter, nodes: []const Node) Error!Value {
        const values = try self.arena.alloc(Value, nodes.len);
        for (nodes, values) |node, *value| value.* = try self.eval(node);
        return .{ .list = values };
    }

    fn call(self: *Interpreter, node: Node) Error!Value {
        var buffer: [1]Node = undefined;
        const full = self.tree.fullCall(&buffer, node) orelse unreachable;
        const name = self.tree.getNodeSource(full.ast.fn_expr);
        const arguments = (try self.evalList(full.ast.params)).list;

        if (std.meta.stringToEnum(Function, name)) |function| switch (function) {
            .die => {
                self.events.record(arguments[0].int);
                return error.Stop;
            },
            inline else => |event| {
                const result = self.events.call(event, arguments[0].int);
                return if (self.events.is_exhausted) error.Stop else .from(result);
            },
        };

        const Helper = enum { count, fromFlag, add, @"Pair.sum", use, ignore, code };
        return switch (std.meta.stringToEnum(Helper, name) orelse return self.unsupported(node)) {
            .count => self.randomInt(),
            .fromFlag => if (arguments[0].flag) self.randomInt() else .{ .int = 0 },
            .add => .{ .int = arguments[0].int +% arguments[1].int },
            .@"Pair.sum" => .{ .int = arguments[0].list[0].int +% arguments[0].list[1].int },
            .use, .ignore => .void,
            .code => .{ .int = if (arguments[0].failure == error.A) 1 else 2 },
        };
    }

    fn randomInt(self: *Interpreter) Error!Value {
        const result = self.events.random(u32);
        return if (self.events.is_exhausted) error.Stop else .{ .int = result };
    }

    fn builtinCall(self: *Interpreter, node: Node) Error!Value {
        var buffer: [2]Node = undefined;
        const parameters = self.tree.builtinCallParams(&buffer, node) orelse unreachable;
        const Builtin = enum { @"@as", @"@intCast", @"@max", @"@TypeOf" };
        const name = self.tree.tokenSlice(self.tree.nodeMainToken(node));
        switch (std.meta.stringToEnum(Builtin, name) orelse return self.unsupported(node)) {
            .@"@as" => return self.eval(parameters[1]),
            .@"@intCast" => return self.eval(parameters[0]),
            .@"@max" => {
                const left = try self.eval(parameters[0]);
                const right = try self.eval(parameters[1]);
                return .{ .int = @max(left.int, right.int) };
            },
            .@"@TypeOf" => return .{ .is_bool = try self.eval(parameters[0]) == .flag },
        }
    }
};
