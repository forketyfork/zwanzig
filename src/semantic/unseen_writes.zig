//! Which variables can change without an assignment that names them: through a pointer, in a
//! call, or in assembly.
//!
//! The answers err on one side: a variable that the source does not show to be safe can change.

const std = @import("std");
const ast_walk = @import("../ast_walk.zig");
const control_flow = @import("../analysis/control_flow.zig");
const type_exprs = @import("../analysis/type_exprs.zig");
const bindings_mod = @import("../bindings.zig");
const types = @import("types.zig");

const Ast = std.zig.Ast;
const DeclId = bindings_mod.DeclId;
const Expr = types.Expr;
const File = types.File;

/// The variables of a file whose address the source takes in a way that lets other code write
/// through it. The answer does not depend on the place in the function: a pointer that is made
/// late in a loop exists when the loop runs again.
pub const AddressTaken = struct {
    decls: std.AutoHashMapUnmanaged(DeclId, void) = .empty,

    pub fn init(allocator: std.mem.Allocator, file: *const File) std.mem.Allocator.Error!AddressTaken {
        var self: AddressTaken = .{};
        errdefer self.deinit(allocator);
        var read_only: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer read_only.deinit(allocator);
        const tree = file.tree;

        for (tree.nodes.items(.tag), 0..) |tag, i| switch (tag) {
            .call, .call_comma, .call_one, .call_one_comma => {
                try self.addCall(allocator, file.expr(@intCast(i)), &read_only);
            },
            else => {},
        };
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            const node: u32 = @intCast(i);
            switch (tag) {
                .address_of => if (!read_only.contains(node)) {
                    try self.add(allocator, file, @intFromEnum(tree.nodes.items(.data)[node].node));
                },
                .slice, .slice_open, .slice_sentinel => {
                    const sliced = (tree.fullSlice(@enumFromInt(node)) orelse unreachable).ast.sliced;
                    if (!file.expr(@intFromEnum(sliced)).isIndirect()) try self.add(allocator, file, @intFromEnum(sliced));
                },
                .@"if", .if_simple => {
                    const full = tree.fullIf(@enumFromInt(node)) orelse unreachable;
                    try self.addCapture(allocator, file, full.payload_token, @intFromEnum(full.ast.cond_expr));
                },
                .@"while", .while_simple, .while_cont => {
                    const full = tree.fullWhile(@enumFromInt(node)) orelse unreachable;
                    try self.addCapture(allocator, file, full.payload_token, @intFromEnum(full.ast.cond_expr));
                },
                .@"switch", .switch_comma => {
                    const full = tree.switchFull(@enumFromInt(node));
                    for (full.ast.cases) |case_node| {
                        const case = tree.fullSwitchCase(case_node) orelse continue;
                        try self.addCapture(allocator, file, case.payload_token, @intFromEnum(full.ast.condition));
                    }
                },
                .@"asm", .asm_simple => {
                    const full = tree.fullAsm(@enumFromInt(node)) orelse continue;
                    for (full.outputs) |output| try self.addAsmOutput(allocator, file, output);
                },
                else => {},
            }
        }
        return self;
    }

    pub fn deinit(self: *AddressTaken, allocator: std.mem.Allocator) void {
        self.decls.deinit(allocator);
    }

    fn add(self: *AddressTaken, allocator: std.mem.Allocator, file: *const File, place: u32) std.mem.Allocator.Error!void {
        const root = rootOfPlace(file.tree, place) orelse return;
        try self.decls.put(allocator, file.bindings.resolve(root) orelse return, {});
    }

    fn addCapture(self: *AddressTaken, allocator: std.mem.Allocator, file: *const File, payload_token: ?Ast.TokenIndex, operand: u32) std.mem.Allocator.Error!void {
        const token = payload_token orelse return;
        if (file.tree.tokenTag(token) == .asterisk) try self.add(allocator, file, operand);
    }

    /// `[name] "=r" (variable)` writes the variable. The syntax tree has no expression for it, so
    /// the bindings do not resolve it: every variable of that name in the same function counts.
    fn addAsmOutput(self: *AddressTaken, allocator: std.mem.Allocator, file: *const File, output: Ast.Node.Index) std.mem.Allocator.Error!void {
        const tree = file.tree;
        const name_token = tree.lastToken(output) - 1;
        if (tree.tokenTag(name_token) != .identifier) return;
        const name = tree.tokenSlice(name_token);
        for (file.bindings.decls.items, 0..) |decl, i| {
            if (!std.mem.eql(u8, tree.tokenSlice(decl.name_token), name)) continue;
            if (file.bindings.enclosingFunction(decl.scope)) |fn_node| {
                const function: Ast.Node.Index = @enumFromInt(fn_node);
                if (name_token < tree.firstToken(function) or name_token > tree.lastToken(function)) continue;
            }
            try self.decls.put(allocator, @enumFromInt(i), {});
        }
    }

    /// A method can write through a pointer to its receiver. An argument `&x` for a parameter of
    /// type `*const T` goes into `read_only`: the function does not write through it.
    fn addCall(self: *AddressTaken, allocator: std.mem.Allocator, call: Expr, read_only: *std.AutoHashMapUnmanaged(u32, void)) std.mem.Allocator.Error!void {
        const tree = call.file.tree;
        var buffer: [1]Ast.Node.Index = undefined;
        const full = tree.fullCall(&buffer, @enumFromInt(call.node)) orelse return;
        const callee = call.callee();

        if (callee) |known| {
            var proto_buffer: [1]Ast.Node.Index = undefined;
            const function = known.function;
            const proto = function.file.tree.fullFnProto(&proto_buffer, @enumFromInt(function.node)) orelse return;
            var params = proto.iterate(function.file.tree);
            var index: u32 = 0;
            while (params.next()) |param| : (index += 1) {
                const param_type: ?Expr = if (param.type_expr) |type_expr| function.at(type_expr) else null;
                const argument = known.argument(call, index) orelse continue;
                if (known.isReceiver(index)) {
                    if (param_type != null and !canWriteThrough(param_type.?, true)) continue;
                    if (!argument.isIndirect()) try self.add(allocator, call.file, argument.node);
                } else if (argument.tag() == .address_of and param_type != null and !canWriteThrough(param_type.?, false)) {
                    try read_only.put(allocator, argument.node, {});
                }
            }
            return;
        }

        if (tree.nodes.items(.tag)[@intFromEnum(full.ast.fn_expr)] != .field_access) return;
        const receiver = call.at(tree.nodes.items(.data)[@intFromEnum(full.ast.fn_expr)].node_and_token[0]);
        if (!receiver.isIndirect()) try self.add(allocator, call.file, receiver.node);
    }

    /// False for a type that gives no way to write: a pointer to const, and for a receiver also a
    /// container by value, because the receiver is then a copy.
    fn canWriteThrough(param_type: Expr, is_receiver: bool) bool {
        if (param_type.file.tree.fullPtrType(@enumFromInt(param_type.node))) |pointer| return pointer.const_token == null;
        return !is_receiver or param_type.container() == null;
    }

    pub fn contains(self: *const AddressTaken, id: DeclId) bool {
        return self.decls.contains(id);
    }
};

/// The variable that holds the memory of `place`: `box` for `box.items[0].value`. Null when the
/// memory is reached through an explicit `.*`, or is not that of a variable.
fn rootOfPlace(tree: *const Ast, place: u32) ?u32 {
    const datas = tree.nodes.items(.data);
    var current = place;
    while (true) {
        current = switch (tree.nodes.items(.tag)[current]) {
            .identifier => return current,
            .grouped_expression, .field_access, .unwrap_optional => @intFromEnum(datas[current].node_and_token[0]),
            // `(optional orelse return)` is the payload of the optional itself.
            .array_access, .@"orelse", .@"catch" => @intFromEnum(datas[current].node_and_node[0]),
            .@"try" => @intFromEnum(datas[current].node),
            .slice, .slice_open, .slice_sentinel => @intFromEnum((tree.fullSlice(@enumFromInt(current)) orelse unreachable).ast.sliced),
            .builtin_call_two, .builtin_call_two_comma => fieldBuiltinBase(tree, current) orelse return null,
            else => return null,
        };
    }
}

/// `box` for `@field(box, "name")`.
fn fieldBuiltinBase(tree: *const Ast, node: u32) ?u32 {
    const name = type_exprs.builtinCallName(tree, node) orelse return null;
    if (!std.mem.eql(u8, name, "@field")) return null;
    var buffer: [2]Ast.Node.Index = undefined;
    const params = tree.builtinCallParams(&buffer, @enumFromInt(node)) orelse return null;
    return if (params.len == 2) @intFromEnum(params[0]) else null;
}

/// True unless the source shows that only an assignment that names it changes the value of
/// `place`: a parameter, a `const`, a local whose address is not taken, or a field that such a
/// variable holds itself.
pub fn canChangeUnseen(place: Expr, address_taken: *const AddressTaken) bool {
    const file = place.file;
    const tree = file.tree;
    switch (place.tag()) {
        .identifier => {
            const id = file.bindings.resolve(place.node) orelse return false;
            const decl = file.bindings.decl(id);
            switch (decl.kind) {
                .param, .capture, .container_fn => return false,
                .container_var, .local_var => {
                    const var_decl = tree.fullVarDecl(@enumFromInt(decl.node)) orelse return true;
                    if (file.isConst(var_decl)) return false;
                    return decl.kind == .container_var or address_taken.contains(id);
                },
            }
        },
        .grouped_expression, .unwrap_optional => return canChangeUnseen(place.at(place.data().node_and_token[0]), address_taken),
        .field_access => {
            const base_node, const name_token = place.data().node_and_token;
            const base = place.at(base_node);
            const base_type = base.declaredType() orelse return true;
            if (std.mem.eql(u8, tree.tokenSlice(name_token), "len")) {
                if (base_type.pointeeOrSelf().isArrayType()) return false;
                if (base_type.shape() == .slice) return canChangeUnseen(base, address_taken);
            }
            // The fields of a container that is held by value are a part of the variable.
            if (base_type.shape() == .pointer or base_type.container() == null) return true;
            return canChangeUnseen(base, address_taken);
        },
        else => return true,
    }
}

/// What the evaluation of a statement can do to variables besides its own assignment.
pub const Effects = struct {
    /// It can write any memory that a pointer can reach: it holds a call, an assignment to a
    /// pointee, or assembly.
    writes_unseen: bool = false,
    /// It assigns a place that a pointer can point to, so `p.*` can have a new value.
    writes_pointee: bool = false,
    /// The names of the fields that it assigns through a pointer. `self.count = 0` can also change
    /// `other.count`, but no field with another name.
    written_fields: []const []const u8 = &.{},
    /// The targets of the assignments inside it.
    assigned: []const u32 = &.{},
};

/// How the control flow graph holds an expression.
pub const Role = enum {
    /// A statement with a node of its own. The handler of its `catch` and the prongs of its `switch`
    /// have nodes too, and do not count.
    statement,
    /// An operand, such as a condition: the graph does not show what is inside it.
    operand,
};

/// The effects of the evaluation of `node` before its own assignment. A part that ends the
/// function, as in `next() orelse { x = null; return; }`, does not count: where the code goes on,
/// it did not run. The slices of the result belong to `arena`.
pub fn effectsOf(arena: std.mem.Allocator, file: *const File, address_taken: *const AddressTaken, node: u32, role: Role) std.mem.Allocator.Error!Effects {
    var collector: EffectCollector = .{ .arena = arena, .file = file, .address_taken = address_taken, .statement = node };
    const tree = file.tree;
    if (role == .statement) {
        const operand = valueOperand(tree, node) orelse node;
        switch (tree.nodes.items(.tag)[operand]) {
            .@"catch" => collector.handler = @intFromEnum(tree.nodes.items(.data)[operand].node_and_node[1]),
            .@"switch", .switch_comma => collector.switch_node = operand,
            else => {},
        }
    }
    try collector.scan(tree, node);
    return .{
        .writes_unseen = collector.writes_unseen,
        .writes_pointee = collector.writes_unseen or collector.writes_pointee,
        .written_fields = collector.written_fields.items,
        .assigned = collector.assigned.items,
    };
}

/// The expression whose value a declaration, an assignment or a `return` uses.
fn valueOperand(tree: *const Ast, statement: u32) ?u32 {
    if (tree.fullVarDecl(@enumFromInt(statement))) |var_decl| {
        return @intFromEnum(var_decl.ast.init_node.unwrap() orelse return null);
    }
    return switch (tree.nodes.items(.tag)[statement]) {
        .assign => @intFromEnum(tree.nodes.items(.data)[statement].node_and_node[1]),
        .@"return" => @intFromEnum(tree.nodes.items(.data)[statement].opt_node.unwrap() orelse return null),
        else => null,
    };
}

const EffectCollector = struct {
    arena: std.mem.Allocator,
    file: *const File,
    address_taken: *const AddressTaken,
    statement: u32,
    handler: ?u32 = null,
    switch_node: ?u32 = null,
    writes_unseen: bool = false,
    writes_pointee: bool = false,
    written_fields: std.ArrayList([]const u8) = .empty,
    assigned: std.ArrayList(u32) = .empty,

    const Error = std.mem.Allocator.Error;

    fn scan(self: *EffectCollector, tree: *const Ast, node: u32) Error!void {
        if (node == 0 or node == self.handler) return;
        const tag = tree.nodes.items(.tag)[node];
        switch (tag) {
            // A function that is declared here does not run here.
            .fn_decl => return,
            .call, .call_comma, .call_one, .call_one_comma, .@"asm", .asm_simple => self.writes_unseen = true,
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                if (type_exprs.builtinCallName(tree, node)) |name| {
                    if (writesMemory(name)) self.writes_unseen = true;
                }
            },
            .assign_destructure => {
                for (tree.assignDestructure(@enumFromInt(node)).ast.variables) |target| {
                    if (tree.fullVarDecl(target) == null) try self.addTarget(node, @intFromEnum(target));
                }
            },
            else => if (isAssignment(tag)) try self.addTarget(node, @intFromEnum(tree.nodes.items(.data)[node].node_and_node[0])),
        }
        switch (tag) {
            .@"orelse", .@"catch" => {
                const value, const alternative = tree.nodes.items(.data)[node].node_and_node;
                try self.scan(tree, @intFromEnum(value));
                return self.scanAlternative(tree, @intFromEnum(alternative));
            },
            .@"if", .if_simple => {
                const full = tree.fullIf(@enumFromInt(node)) orelse unreachable;
                try self.scan(tree, @intFromEnum(full.ast.cond_expr));
                try self.scanAlternative(tree, @intFromEnum(full.ast.then_expr));
                if (full.ast.else_expr.unwrap()) |else_expr| try self.scanAlternative(tree, @intFromEnum(else_expr));
                return;
            },
            else => {},
        }
        if (node == self.switch_node) {
            return self.scan(tree, @intFromEnum(tree.switchFull(@enumFromInt(node)).ast.condition));
        }
        try ast_walk.walkChildren(EffectCollector, tree, node, self, scanChild);
    }

    fn scanAlternative(self: *EffectCollector, tree: *const Ast, node: u32) Error!void {
        if (control_flow.neverYieldsValue(tree, node) and !holdsJump(tree, node)) return;
        return self.scan(tree, node);
    }

    /// True when the tokens of the node hold a `break` or a `continue`. The code that these go to
    /// can be in the function, and sees what ran before them.
    fn holdsJump(tree: *const Ast, node: u32) bool {
        const first = tree.firstToken(@enumFromInt(node));
        const last = tree.lastToken(@enumFromInt(node));
        for (tree.tokens.items(.tag)[first .. last + 1]) |tag| {
            if (tag == .keyword_break or tag == .keyword_continue) return true;
        }
        return false;
    }

    fn scanChild(tree: *const Ast, node: u32, self: *EffectCollector) Error!void {
        return self.scan(tree, node);
    }

    fn addTarget(self: *EffectCollector, assignment: u32, target: u32) Error!void {
        const tree = self.file.tree;
        const is_discard = tree.nodes.items(.tag)[target] == .identifier and
            std.mem.eql(u8, tree.tokenSlice(tree.nodes.items(.main_token)[target]), "_");
        if (is_discard) return;
        if (assignment != self.statement) try self.assigned.append(self.arena, target);
        if (canChangeUnseen(self.file.expr(target), self.address_taken)) self.writes_pointee = true;
        switch (tree.nodes.items(.tag)[target]) {
            // Only this variable and its fields change.
            .identifier => {},
            .field_access => if (canChangeUnseen(self.file.expr(target), self.address_taken)) {
                const name = tree.tokenSlice(tree.nodes.items(.data)[target].node_and_token[1]);
                try self.written_fields.append(self.arena, name);
            },
            // An element that is a number or a bool is not a field of anything.
            .array_access => if (!self.isScalar(target)) {
                self.writes_unseen = true;
            },
            .builtin_call_two, .builtin_call_two_comma => {
                self.writes_unseen = true;
                if (rootOfPlace(tree, target)) |root| try self.assigned.append(self.arena, root);
            },
            .unwrap_optional => if (canChangeUnseen(self.file.expr(target), self.address_taken)) {
                self.writes_unseen = true;
            },
            else => self.writes_unseen = true,
        }
    }

    fn isScalar(self: *EffectCollector, node: u32) bool {
        const declared = self.file.expr(node).declaredType() orelse return false;
        return declared.shape() == .pointer_free and declared.container() == null;
    }
};

fn writesMemory(builtin_name: []const u8) bool {
    for ([_][]const u8{ "@memcpy", "@memmove", "@memset", "@atomicStore", "@atomicRmw", "@cmpxchgStrong", "@cmpxchgWeak", "@call" }) |writer| {
        if (std.mem.eql(u8, builtin_name, writer)) return true;
    }
    return false;
}

fn isAssignment(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .assign,
        .assign_mul,
        .assign_div,
        .assign_mod,
        .assign_add,
        .assign_sub,
        .assign_shl,
        .assign_shl_sat,
        .assign_shr,
        .assign_bit_and,
        .assign_bit_xor,
        .assign_bit_or,
        .assign_mul_wrap,
        .assign_add_wrap,
        .assign_sub_wrap,
        .assign_mul_sat,
        .assign_add_sat,
        .assign_sub_sat,
        => true,
        else => false,
    };
}

const Source = @import("../source.zig").Source;

/// Checks the effects of each statement in the body of the function `f`, in order. A line of
/// `expected` is the texts of the assigned targets, `.name` for a field that is written through a
/// pointer, and `*` for a write that can change any memory.
fn expectEffects(code: [:0]const u8, expected: []const []const u8) !void {
    const allocator = std.testing.allocator;
    var src = Source.init(allocator, "test.zig", code);
    defer src.deinit();
    const tree = try src.ast();
    try std.testing.expectEqual(0, tree.errors.len);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    for (tree.rootDecls()) |decl| {
        if (tree.nodeTag(decl) != .fn_decl) continue;
        var proto_buffer: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&proto_buffer, decl) orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(proto.name_token orelse continue), "f")) continue;

        var buffer: [2]Ast.Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, tree.nodeData(decl).node_and_node[1]) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(expected.len, statements.len);
        for (statements, expected) |statement, want| {
            const effects = try effectsOf(arena.allocator(), try src.semantics(), try src.addressTaken(), @intFromEnum(statement), .statement);
            var text: std.ArrayList(u8) = .empty;
            if (effects.writes_unseen) try text.append(arena.allocator(), '*');
            for (effects.written_fields) |name| {
                try text.append(arena.allocator(), '.');
                try text.appendSlice(arena.allocator(), name);
            }
            for (effects.assigned) |target| {
                if (text.items.len > 0) try text.append(arena.allocator(), ' ');
                try text.appendSlice(arena.allocator(), tree.getNodeSource(@enumFromInt(target)));
            }
            try std.testing.expectEqualStrings(want, text.items);
        }
        return;
    }
    return error.TestUnexpectedResult;
}

test "a statement shows the writes besides its own assignment" {
    try expectEffects(
        \\fn g(_: u8) u8 { return 1; }
        \\fn f(p: *u8, a: u8, o: ?u8) void {
        \\    var x: u8 = a;
        \\    x += 1;
        \\    x = g(x);
        \\    p.* = x;
        \\    const y = blk: { x = 5; break :blk a; };
        \\    const z = if (y > 1) y else a;
        \\    comptime { var i: u8 = 0; i += 1; }
        \\    @memset(@as([]u8, &.{}), z);
        \\    _ = o orelse z;
        \\}
    , &.{ "", "", "*", "*", "x", "", "i", "*", "" });
}

test "a write through a pointer to a named field changes only fields of that name" {
    try expectEffects(
        \\const Box = struct { n: u8, inner: struct { m: u8 } };
        \\fn f(box: *Box, bytes: []u8, boxes: []Box) void {
        \\    var local: Box = undefined;
        \\    box.n = 1;
        \\    box.inner.m += 1;
        \\    local.n = 1;
        \\    bytes[0] = 1;
        \\    boxes[0] = local;
        \\    boxes[0].n = 1;
        \\    @field(local, "n") = 2;
        \\}
    , &.{ "", ".n", ".m", "", "", "*", ".n", "* local" });
}

test "a part of a statement that ends the function has no effect on the code after it" {
    try expectEffects(
        \\fn g() ?u8 { return 1; }
        \\fn f(o: ?u8, c: bool) void {
        \\    var x: ?u8 = o;
        \\    const a = o orelse { x = null; return; };
        \\    const b = if (c) a else { x = null; _ = g(); return; };
        \\    const d = blk: { if (c) { x = null; break :blk b; } break :blk a; };
        \\    const e = o orelse { x = null; unreachable; };
        \\    while (c) { const v = o orelse { x = null; break; }; _ = v; }
        \\    _ = .{ d, e };
        \\}
    , &.{ "", "", "", "x", "", "x", "" });
}

test "the handler of a catch and the prongs of a switch are statements of their own" {
    try expectEffects(
        \\fn g() !u8 { return 1; }
        \\fn f(c: u8) void {
        \\    var x: u8 = c;
        \\    const a = g() catch blk: { x = 2; break :blk 3; };
        \\    const b = switch (c) { 0 => blk: { x = 4; break :blk 5; }, else => 6 };
        \\    _ = .{ a, b };
        \\}
    , &.{ "", "*", "", "" });
}

/// Checks which of the root variables and locals named in `changeable` can change unseen, and
/// that no other declared variable can.
fn expectAddressTaken(code: [:0]const u8, taken: []const []const u8) !void {
    const allocator = std.testing.allocator;
    var src = Source.init(allocator, "test.zig", code);
    defer src.deinit();
    const tree = try src.ast();
    try std.testing.expectEqual(0, tree.errors.len);
    const address_taken = try src.addressTaken();
    const bindings = try src.bindings();
    for (bindings.decls.items, 0..) |decl, i| {
        const name = tree.tokenSlice(decl.name_token);
        const expected = for (taken) |candidate| {
            if (std.mem.eql(u8, candidate, name)) break true;
        } else false;
        std.testing.expectEqual(expected, address_taken.contains(@enumFromInt(i))) catch |err| {
            std.debug.print("variable: {s}\n", .{name});
            return err;
        };
    }
}

test "the ways to take the address of a variable" {
    try expectAddressTaken(
        \\const Box = struct {
        \\    n: u8 = 0,
        \\    fn change(self: *Box) void { self.n = 1; }
        \\    fn read(self: *const Box) u8 { return self.n; }
        \\    fn copy(self: Box) u8 { return self.n; }
        \\    fn copyThis(self: @This()) u8 { return self.n; }
        \\};
        \\fn write(_: *u8) void {}
        \\fn look(_: *const u8) void {}
        \\extern fn far(_: *u8) void;
        \\fn f(slice: []u8, unknown: anytype) void {
        \\    var argument: u8 = 0;
        \\    write(&argument);
        \\    var far_argument: u8 = 0;
        \\    far(&far_argument);
        \\    var looked: u8 = 0;
        \\    look(&looked);
        \\    var stored: u8 = 0;
        \\    const holder = .{ .p = &stored };
        \\    var field: Box = .{};
        \\    write(&field.n);
        \\    var changed: Box = .{};
        \\    changed.change();
        \\    var only_read: Box = .{};
        \\    _ = only_read.read() + only_read.copy() + only_read.copyThis();
        \\    var array: [4]u8 = undefined;
        \\    const view = array[0..2];
        \\    var copied: []u8 = slice;
        \\    copied = copied[1..];
        \\    var optional: ?u8 = 1;
        \\    if (optional) |*v| v.* = 2;
        \\    var looped: ?u8 = 1;
        \\    while (looped) |*v| v.* = 2;
        \\    var foreign = unknown;
        \\    foreign.call();
        \\    var by_name: Box = .{};
        \\    write(&@field(by_name, "n"));
        \\    var payload: ?Box = .{};
        \\    (payload orelse return).change();
        \\    _ = .{ holder, view };
        \\}
    , &.{ "argument", "far_argument", "stored", "field", "changed", "array", "optional", "looped", "foreign", "by_name", "payload" });
}

test "the output of assembly counts in its own function" {
    try expectAddressTaken(
        \\fn f() u8 {
        \\    var x: u8 = 0;
        \\    asm volatile ("" : [out] "=r" (x));
        \\    return x;
        \\}
        \\fn g() u8 {
        \\    var y: u8 = 0;
        \\    y = 1;
        \\    return y;
        \\}
    , &.{"x"});
}

test "the graph does not show the inside of an operand" {
    const code =
        \\fn g() !u8 { return 1; }
        \\fn f() void {
        \\    var failed = false;
        \\    _ = g() catch blk: { failed = true; break :blk 0; };
        \\}
    ;
    var src = Source.init(std.testing.allocator, "test.zig", code);
    defer src.deinit();
    const tree = try src.ast();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const node = for (tree.nodes.items(.tag), 0..) |tag, node| {
        if (tag == .@"catch") break @as(u32, @intCast(node));
    } else return error.TestUnexpectedResult;

    const as_operand = try effectsOf(arena.allocator(), try src.semantics(), try src.addressTaken(), node, .operand);
    try std.testing.expectEqual(1, as_operand.assigned.len);
    const as_statement = try effectsOf(arena.allocator(), try src.semantics(), try src.addressTaken(), node, .statement);
    try std.testing.expectEqual(0, as_statement.assigned.len);
}
