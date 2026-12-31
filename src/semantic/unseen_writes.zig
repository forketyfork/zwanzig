//! Which variables can change without an assignment that names them: through a pointer, in a
//! call, or in assembly.
//!
//! The answers err on one side: a variable that the source does not show to be safe can change.

const std = @import("std");
const ast_walk = @import("../ast_walk.zig");
const type_exprs = @import("../analysis/type_exprs.zig");
const bindings_mod = @import("../bindings.zig");
const ids = @import("../ids.zig");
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
            // `const p: *const T = &x;` gives no way to write `x`.
            .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
                const decl = tree.fullVarDecl(@enumFromInt(i)) orelse unreachable;
                const type_node = decl.ast.type_node.unwrap() orelse continue;
                const init_node = decl.ast.init_node.unwrap() orelse continue;
                if (tree.nodeTag(init_node) != .address_of) continue;
                if (!canWriteThrough(file.expr(@intFromEnum(type_node)), false)) try read_only.put(allocator, @intFromEnum(init_node), {});
            },
            // `_ = &x;` only makes the compiler accept a `var` that never changes.
            .assign => {
                const target, const value = tree.nodes.items(.data)[i].node_and_node;
                if (tree.nodeTag(value) != .address_of or tree.nodeTag(target) != .identifier) continue;
                if (std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(target)), "_")) try read_only.put(allocator, @intFromEnum(value), {});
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

/// Whether a place can change without an assignment that names it.
pub const Change = enum {
    /// The source shows that it cannot: a parameter, a `const`, a local whose address is not
    /// taken, or a field that such a variable holds itself.
    never,
    /// The source does not show the type of a value on the way to the place, so it does not show
    /// whether that value is a pointer.
    unknown,
    possible,
};

pub fn changeOf(place: Expr, address_taken: *const AddressTaken) Change {
    const file = place.file;
    const tree = file.tree;
    switch (place.tag()) {
        .identifier => {
            const id = file.bindings.resolve(place.node) orelse return .never;
            const decl = file.bindings.decl(id);
            switch (decl.kind) {
                .param, .capture, .container_fn => return .never,
                .container_var, .local_var => {
                    const var_decl = tree.fullVarDecl(@enumFromInt(decl.node)) orelse return .possible;
                    if (file.isConst(var_decl)) return .never;
                    return if (decl.kind == .container_var or address_taken.contains(id)) .possible else .never;
                },
            }
        },
        .grouped_expression, .unwrap_optional => return changeOf(place.at(place.data().node_and_token[0]), address_taken),
        .field_access => {
            const base_node, const name_token = place.data().node_and_token;
            const base = place.at(base_node);
            const of_base = changeOf(base, address_taken);
            if (of_base == .possible) return .possible;
            const base_type = base.declaredType() orelse return .unknown;
            if (std.mem.eql(u8, tree.tokenSlice(name_token), "len")) {
                if (base_type.pointeeOrSelf().isArrayType()) return .never;
                if (base_type.shape() == .slice) return of_base;
            }
            if (base_type.shape() == .pointer) return .possible;
            // The fields of a container that is held by value are a part of the variable.
            return if (base_type.container() == null) .unknown else of_base;
        },
        else => return .possible,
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

/// The expressions that have a node in the control flow graph.
pub const GraphNodes = std.AutoHashMapUnmanaged(u32, ids.CfgNodeId);

/// The effects of the evaluation of `node` before its own assignment. A part of it that is in
/// `elsewhere` does not count. The slices of the result belong to `arena`.
pub fn effectsOf(arena: std.mem.Allocator, file: *const File, address_taken: *const AddressTaken, node: u32, elsewhere: ?*const GraphNodes) std.mem.Allocator.Error!Effects {
    var collector: EffectCollector = .{ .arena = arena, .file = file, .address_taken = address_taken, .root = node, .elsewhere = elsewhere };
    try collector.scan(file.tree, node);
    return .{
        .writes_unseen = collector.writes_unseen,
        .writes_pointee = collector.writes_unseen or collector.writes_pointee,
        .written_fields = collector.written_fields.items,
        .assigned = collector.assigned.items,
    };
}

const EffectCollector = struct {
    arena: std.mem.Allocator,
    file: *const File,
    address_taken: *const AddressTaken,
    root: u32,
    elsewhere: ?*const GraphNodes,
    writes_unseen: bool = false,
    writes_pointee: bool = false,
    written_fields: std.ArrayList([]const u8) = .empty,
    assigned: std.ArrayList(u32) = .empty,

    const Error = std.mem.Allocator.Error;

    fn scan(self: *EffectCollector, tree: *const Ast, node: u32) Error!void {
        if (node == 0) return;
        if (self.elsewhere) |graph_nodes| {
            if (node != self.root and graph_nodes.contains(node)) return;
        }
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
        try ast_walk.walkChildren(EffectCollector, tree, node, self, scanChild);
    }

    fn scanChild(tree: *const Ast, node: u32, self: *EffectCollector) Error!void {
        return self.scan(tree, node);
    }

    fn addTarget(self: *EffectCollector, assignment: u32, target: u32) Error!void {
        const tree = self.file.tree;
        const is_discard = tree.nodes.items(.tag)[target] == .identifier and
            std.mem.eql(u8, tree.tokenSlice(tree.nodes.items(.main_token)[target]), "_");
        if (is_discard) return;
        if (assignment != self.root) try self.assigned.append(self.arena, target);
        const can_change_unseen = changeOf(self.file.expr(target), self.address_taken) != .never;
        if (can_change_unseen) self.writes_pointee = true;
        switch (tree.nodes.items(.tag)[target]) {
            // Only this variable changes, unless a pointer to a part of it exists.
            .identifier => if (can_change_unseen and self.mayHoldFields(assignment, target)) {
                self.writes_unseen = true;
            },
            .field_access => if (can_change_unseen) {
                if (self.mayHoldFields(assignment, target)) {
                    self.writes_unseen = true;
                    return;
                }
                const name = tree.tokenSlice(tree.nodes.items(.data)[target].node_and_token[1]);
                try self.written_fields.append(self.arena, name);
            },
            .array_access => if (self.mayHoldFields(assignment, target)) {
                self.writes_unseen = true;
            },
            .builtin_call_two, .builtin_call_two_comma => {
                self.writes_unseen = true;
                if (rootOfPlace(tree, target)) |root| try self.assigned.append(self.arena, root);
            },
            .unwrap_optional => if (can_change_unseen) {
                self.writes_unseen = true;
            },
            else => self.writes_unseen = true,
        }
    }

    /// True when the assigned value can be a struct, a union or an array: a pointer can point to a
    /// part of it, so names of other fields can show the new value.
    fn mayHoldFields(self: *EffectCollector, assignment: u32, target: u32) bool {
        // `+=` and its relatives take numbers and vectors.
        const tag = self.file.tree.nodes.items(.tag)[assignment];
        if (tag != .assign and tag != .assign_destructure) return false;
        const declared = (self.file.expr(target).declaredType() orelse return true).payloadType();
        if (declared.container()) |container| return !container.isEnum();
        return switch (declared.shape()) {
            .pointer, .slice => false,
            // An array of numbers has elements only, and these have the id of the array.
            .pointer_free => false,
            .other => true,
        };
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

const CfgBuilder = @import("../cfg.zig").CfgBuilder;
const Source = @import("../source.zig").Source;

/// Checks the effects of each statement in the body of the function `f`, in order, without the parts
/// that have nodes of their own in the graph of `f`. A line of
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

        var builder = CfgBuilder.init(allocator);
        var cfg = (try builder.buildFromFn(&src, ids.astId(@intFromEnum(decl)))) orelse return error.TestUnexpectedResult;
        defer cfg.deinit();
        var buffer: [2]Ast.Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, tree.nodeData(decl).node_and_node[1]) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(expected.len, statements.len);
        for (statements, expected) |statement, want| {
            const effects = try effectsOf(arena.allocator(), try src.semantics(), try src.addressTaken(), @intFromEnum(statement), &cfg.code_nodes);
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
    , &.{ "", "", "*", "*", "", "", "i", "*", "" });
}

test "a write of a number through a pointer changes only fields of that name" {
    try expectEffects(
        \\const Mode = enum { fast, slow };
        \\const Inner = struct { m: u8 };
        \\const Box = struct { n: u8, inner: Inner, mode: Mode, name: []const u8, other: Unknown, limit: ?u32 };
        \\fn f(box: *Box, bytes: []u8, boxes: []Box, modes: []Mode) void {
        \\    var local: Box = undefined;
        \\    box.n = 1;
        \\    box.inner.m += 1;
        \\    box.mode = .fast;
        \\    box.name = "a";
        \\    box.limit = null;
        \\    local.n = 1;
        \\    bytes[0] = 1;
        \\    modes[0] = .slow;
        \\    boxes[0].n = 1;
        \\}
    , &.{ "", ".n", ".m", ".mode", ".name", ".limit", "", "", "", ".n" });
}

test "a write of a whole struct can change every field" {
    try expectEffects(
        \\const Inner = struct { m: u8 };
        \\const Box = struct { n: u8, inner: Inner, other: Unknown };
        \\var global: Box = undefined;
        \\var number: u8 = 0;
        \\fn f(box: *Box, boxes: []Box) void {
        \\    var local: Box = undefined;
        \\    var shared: Box = undefined;
        \\    const p = &shared;
        \\    box.inner = .{ .m = 1 };
        \\    box.other = undefined;
        \\    boxes[0] = local;
        \\    local = boxes[0];
        \\    shared = local;
        \\    global = local;
        \\    number = 1;
        \\    @field(local, "n") = 2;
        \\    p.* = local;
        \\}
    , &.{ "", "", "", "*", "*", "*", "", "*", "*", "", "* local", "*" });
}

test "a part of a statement with nodes of its own has its effects there" {
    try expectEffects(
        \\fn g() ?u8 { return 1; }
        \\fn h() !u8 { return 1; }
        \\fn f(o: ?u8, c: bool) void {
        \\    var x: ?u8 = o;
        \\    const a = o orelse { x = null; return; };
        \\    const b = if (c) a else { x = null; _ = g(); return; };
        \\    const d = blk: { if (c) { x = null; break :blk b; } break :blk a; };
        \\    const e = h() catch blk: { x = 2; break :blk 3; };
        \\    const i = switch (a) { 0 => blk: { x = 4; break :blk 5; }, else => 6 };
        \\    comptime { x = 7; }
        \\    _ = .{ d, e, i };
        \\}
    , &.{ "", "", "", "", "", "", "x", "" });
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
        \\    var viewed: u8 = 0;
        \\    const constant_view: *const u8 = &viewed;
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
        \\    var discarded: u8 = 0;
        \\    _ = &discarded;
        \\    _ = .{ holder, view, constant_view };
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

test "all parts of an operand count when the graph is not given" {
    const code =
        \\fn f(o: ?u8) void {
        \\    var failed = false;
        \\    _ = o orelse blk: { failed = true; break :blk 0; };
        \\}
    ;
    var src = Source.init(std.testing.allocator, "test.zig", code);
    defer src.deinit();
    const tree = try src.ast();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const node = for (tree.nodes.items(.tag), 0..) |tag, node| {
        if (tag == .@"orelse") break @as(u32, @intCast(node));
    } else return error.TestUnexpectedResult;
    const effects = try effectsOf(arena.allocator(), try src.semantics(), try src.addressTaken(), node, null);
    try std.testing.expectEqual(1, effects.assigned.len);
}

test "whether a place can change without an assignment that names it" {
    const code =
        \\const Box = struct { n: u8, inner: *Box, items: []u8 };
        \\var global: Box = undefined;
        \\fn f(by_value: Box, by_pointer: *Box, unknown: anytype) void {
        \\    var local: Box = by_value;
        \\    var shared: Box = by_value;
        \\    const p = &shared;
        \\    while (unknown.next()) |capture| {
        \\        _ = .{ by_value.n, by_value.inner.n, by_value.items.len };
        \\        _ = .{ by_pointer.n, by_pointer.items.len, unknown.n, capture.n };
        \\        _ = .{ local.n, local.inner.n, shared.n, global.n, p.*, p.n };
        \\    }
        \\}
    ;
    const expected = [_]struct { []const u8, Change }{
        .{ "by_value.n", .never },              .{ "by_value.inner.n", .possible },
        .{ "by_value.items.len", .never },      .{ "by_pointer.n", .possible },
        .{ "by_pointer.items.len", .possible }, .{ "unknown.n", .unknown },
        .{ "capture.n", .unknown },             .{ "local.n", .never },
        .{ "local.inner.n", .possible },        .{ "shared.n", .possible },
        .{ "global.n", .possible },             .{ "p.*", .possible },
        .{ "by_value", .never },                .{ "capture", .never },
    };
    var src = Source.init(std.testing.allocator, "test.zig", code);
    defer src.deinit();
    const tree = try src.ast();
    try std.testing.expectEqual(0, tree.errors.len);
    const file = try src.semantics();
    for (expected) |case| {
        const node = for (0..tree.nodes.len) |node| {
            if (std.mem.eql(u8, tree.getNodeSource(@enumFromInt(node)), case[0])) break @as(u32, @intCast(node));
        } else return error.TestUnexpectedResult;
        std.testing.expectEqual(case[1], changeOf(file.expr(node), try src.addressTaken())) catch |err| {
            std.debug.print("place: {s}\n", .{case[0]});
            return err;
        };
    }
}
