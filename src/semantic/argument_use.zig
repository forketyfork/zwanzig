//! What a function does with an argument: it only reads or fills it during the call, or it may
//! keep it, free it or give it away. A resource that is only read still belongs to the caller.
//!
//! `mayKeep` is an upper bound: it is false only when the source or a rule about the standard
//! library shows that the function keeps nothing.

const std = @import("std");
const ast_walk = @import("../ast_walk.zig");
const type_exprs = @import("../analysis/type_exprs.zig");
const carried_values = @import("carried_values.zig");
const types = @import("types.zig");

const Ast = std.zig.Ast;
const Expr = types.Expr;

pub const Passed = union(enum) {
    /// The value before the dot of a method call.
    receiver,
    /// The position among the arguments that the call spells.
    argument: u32,
};

/// Functions of the standard library that take over an argument, by the start of their name: the
/// insertions of the containers, the start of a concurrent task, and a reallocation.
const std_keepers = [_][]const u8{
    "add",     "append", "async", "cmpxchg", "concurrent", "destroy",  "enqueue", "fetchPut", "free",  "fromOwned", "getOrPut", "insert",
    "prepend", "push",   "put",   "rawFree", "realloc",    "register", "remap",   "set",      "spawn", "store",     "swap",
};

/// Methods of the standard library that end the life of the receiver or give away what it owns,
/// by the start of their name.
const std_enders = [_][]const u8{
    "await", "cancel", "close", "deinit", "destroy", "detach", "finish", "free", "join", "kill", "toOwned", "wait",
};

/// Functions of the standard library that compute a number or a truth value from their arguments,
/// or copy them, by the start of their name. The result of any other one may point into an
/// argument: `std.Io.Writer.fixed(buf)`, `std.mem.tokenizeScalar(u8, buf, ' ')`.
const std_readers = [_][]const u8{
    "absCast",     "alignForward", "alloc", "bufPrintInt", "containsAtLeast", "count",        "create",     "debug",    "deinit",        "dupe",
    "endsWith",    "eql",          "err",   "expect",      "find",            "hash",         "indexOf",    "info",     "isAligned",     "join",
    "lastIndexOf", "len",          "less",  "max",         "min",             "order",        "parseFloat", "parseInt", "parseUnsigned", "print",
    "read",        "replace",      "sort",  "startsWith",  "utf8Count",       "utf8Validate", "warn",       "write",
};

/// Functions of the C library and the system that use a pointer during the call only, by the
/// start of their name. The others may keep or free it.
const system_readers = [_][]const u8{
    "access", "fstat", "getcwd", "getenv", "lseek", "mem", "open", "pread", "pwrite", "read", "recv", "send", "stat", "str", "write",
};

/// Methods of readers and writers that use a buffer during the call only. The receiver is often
/// an `anytype`, so its type does not tell.
const stream_methods = [_][]const u8{
    "print", "readAll", "readNoEof", "readSliceAll", "readSliceShort", "writeAll", "writeByte", "writeStreamingAll",
};

/// How many functions of the analyzed files are followed from the call.
const max_call_depth = 3;

/// True when the function that `call` runs may keep, free or give away the argument.
pub fn mayKeep(call: Expr, passed: Passed) bool {
    return mayKeepAt(call, passed, max_call_depth);
}

fn mayKeepAt(call: Expr, passed: Passed, depth: u32) bool {
    var buffer: [1]Ast.Node.Index = undefined;
    const full = call.file.tree.fullCall(&buffer, @enumFromInt(call.node)) orelse return true;
    const fn_expr = call.at(full.ast.fn_expr);

    if (call.callee()) |callee| {
        if (depth == 0) return true;
        const index = switch (passed) {
            .receiver => 0,
            .argument => |index| index + @intFromBool(callee.receiver != null),
        };
        return functionMayKeep(callee.function, index, depth);
    }

    const name = calledName(fn_expr) orelse return true;
    for (stream_methods) |method| {
        if (std.mem.eql(u8, name, method)) return false;
    }
    if (!isStdValue(fn_expr)) return true;
    if (passed == .argument and isSystemFunction(fn_expr)) return !startsWithAny(name, &system_readers);
    const givers: []const []const u8 = switch (passed) {
        .receiver => &std_enders,
        .argument => if (isCopyOfElements(name)) return false else &std_keepers,
    };
    if (startsWithAny(name, givers)) return true;
    // An operation that gets the address as a number gives it back later: `ring.nop(@intFromPtr(op))`.
    return passed == .argument and !startsWithAny(name, &std_readers) and isAddressNumber(call.at(full.ast.params[passed.argument]));
}

/// True for the functions of `std.c`, `std.posix` and `std.os`.
fn isSystemFunction(fn_expr: Expr) bool {
    var current = fn_expr;
    for (0..types.max_depth) |_| {
        switch (current.tag()) {
            .identifier => current = current.aliasInit() orelse return false,
            .field_access => {
                for ([_][]const u8{ "c", "posix", "os" }) |namespace| {
                    if (current.isStdPath(&.{namespace})) return true;
                }
                current = current.at(current.data().node_and_token[0]);
            },
            else => return false,
        }
    }
    return false;
}

fn isAddressNumber(argument: Expr) bool {
    var current = argument;
    for (0..types.max_depth) |_| {
        if (type_exprs.builtinCallName(current.file.tree, current.node)) |name| {
            if (std.mem.eql(u8, name, "@intFromPtr")) return true;
        }
        current = carried_values.castOperand(current) orelse switch (current.tag()) {
            .identifier => current.aliasInit() orelse return false,
            else => return false,
        };
    }
    return false;
}

/// `list.appendSlice(gpa, buf)` copies the elements of `buf`.
fn isCopyOfElements(name: []const u8) bool {
    return startsWithAny(name, &.{ "append", "insert" }) and std.mem.indexOf(u8, name, "Slice") != null;
}

fn startsWithAny(name: []const u8, starts: []const []const u8) bool {
    for (starts) |start| {
        if (std.mem.startsWith(u8, name, start)) return true;
    }
    return false;
}

fn calledName(fn_expr: Expr) ?[]const u8 {
    const tree = fn_expr.file.tree;
    return switch (fn_expr.tag()) {
        .identifier => {
            const target = fn_expr.aliasInit() orelse return types.identifierName(tree, tree.nodeMainToken(@enumFromInt(fn_expr.node)));
            if (target.tag() != .field_access) return null;
            return types.identifierName(target.file.tree, target.data().node_and_token[1]);
        },
        .field_access => types.identifierName(tree, fn_expr.data().node_and_token[1]),
        else => null,
    };
}

/// True for `allocator.realloc(buf, n)` and its variants, which take the old memory and give new
/// memory.
pub fn isReallocation(tree: *const Ast, call_node: u32) bool {
    var buffer: [1]Ast.Node.Index = undefined;
    const full = tree.fullCall(&buffer, @enumFromInt(call_node)) orelse return false;
    if (tree.nodeTag(full.ast.fn_expr) != .field_access) return false;
    const name = tree.tokenSlice(tree.nodeData(full.ast.fn_expr).node_and_token[1]);
    return startsWithAny(name, &.{ "realloc", "remap" });
}

/// True for a method of the standard library whose result keeps a pointer to the receiver, such as
/// `arena.allocator()` or `dir.iterate()`.
pub fn returnsView(call: Expr) bool {
    var buffer: [1]Ast.Node.Index = undefined;
    const full = call.file.tree.fullCall(&buffer, @enumFromInt(call.node)) orelse return false;
    const fn_expr = call.at(full.ast.fn_expr);
    if (fn_expr.tag() != .field_access or !isStdValue(fn_expr)) return false;
    const name = calledName(fn_expr) orelse return false;
    return startsWithAny(name, &.{ "adapt", "allocator", "deprecated", "io", "iterat", "keyIterator", "reader", "threadSafeAllocator", "valueIterator", "walk", "writer" });
}

/// True when the call gives a plain number or truth value that a function of the analyzed files
/// computes, or the result of a function of the standard library that points into no argument.
pub fn returnsNoArgument(call: Expr) bool {
    var buffer: [1]Ast.Node.Index = undefined;
    const full = call.file.tree.fullCall(&buffer, @enumFromInt(call.node)) orelse return false;
    if (call.callReturnType()) |return_type| {
        const payload = return_type.payloadType();
        if (payload.tag() != .identifier) return false;
        const type_name = payload.file.tree.getNodeSource(@enumFromInt(payload.node));
        // An `i32` or a `c_int` can be a descriptor.
        for ([_][]const u8{ "bool", "f32", "f64", "u8", "u16", "u32", "u64", "usize", "void" }) |scalar| {
            if (std.mem.eql(u8, type_name, scalar)) return true;
        }
        return false;
    }
    const fn_expr = call.at(full.ast.fn_expr);
    const name = calledName(fn_expr) orelse return false;
    if (!isStdValue(fn_expr)) return false;
    // `readlink` gives a part of its buffer; the other calls of the system give numbers.
    if (isSystemFunction(fn_expr)) return !startsWithAny(name, &.{ "getcwd", "gethostname", "mmap", "mremap", "readlink", "realpath" });
    return startsWithAny(name, &std_readers) and !startsWithAny(name, &.{ "readFile", "readLink", "readSlice" });
}

/// True for a call of a function of `std.c`, `std.posix` or `std.os`.
pub fn isSystemCall(call: Expr) bool {
    var buffer: [1]Ast.Node.Index = undefined;
    const full = call.file.tree.fullCall(&buffer, @enumFromInt(call.node)) orelse return false;
    return isSystemFunction(call.at(full.ast.fn_expr));
}

/// True when the expression names something of the standard library, has a type of it, or is the
/// result of one of its functions.
pub fn isStdValue(expr: Expr) bool {
    return isStdValueAt(expr, types.max_depth);
}

fn isStdValueAt(expr: Expr, depth: u32) bool {
    if (depth == 0) return false;
    if (isStdName(expr)) return true;
    if (expr.declaredType()) |declared| {
        const value_type = declared.payloadType().pointeeOrSelf();
        if (isStdName(value_type)) return true;
        if (value_type.genericFunction()) |function| return isStdName(function);
        return false;
    }
    const tree = expr.file.tree;
    const inner: Ast.Node.Index = switch (expr.tag()) {
        .identifier => blk: {
            const decl = expr.file.varDeclOf(expr.node) orelse return false;
            if (decl.ast.type_node != .none) return false;
            break :blk decl.ast.init_node.unwrap() orelse return false;
        },
        .field_access, .grouped_expression, .unwrap_optional => expr.data().node_and_token[0],
        .@"try", .address_of, .deref => expr.data().node,
        .@"catch", .@"orelse" => expr.data().node_and_node[0],
        .call, .call_comma, .call_one, .call_one_comma => blk: {
            var buffer: [1]Ast.Node.Index = undefined;
            break :blk (tree.fullCall(&buffer, @enumFromInt(expr.node)) orelse return false).ast.fn_expr;
        },
        else => return false,
    };
    return isStdValueAt(expr.at(inner), depth - 1);
}

/// True for `std` and every name below it, also through aliases.
fn isStdName(expr: Expr) bool {
    var current = expr;
    for (0..types.max_depth) |_| {
        switch (current.tag()) {
            .identifier => current = current.aliasInit() orelse return false,
            .field_access => current = current.at(current.data().node_and_token[0]),
            else => return current.isStdPath(&.{}),
        }
    }
    return false;
}

fn functionMayKeep(function: Expr, param_index: u32, depth: u32) bool {
    const tree = function.file.tree;
    const fn_node: Ast.Node.Index = @enumFromInt(function.node);
    if (tree.nodeTag(fn_node) != .fn_decl) return true;
    var buffer: [1]Ast.Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, fn_node) orelse return true;
    var params = proto.iterate(tree);
    var index: u32 = 0;
    while (params.next()) |param| : (index += 1) {
        if (index != param_index) continue;
        const name_token = param.name_token orelse return true;
        // A parameter that is discarded in the prototype is not used at all.
        if (std.mem.eql(u8, tree.tokenSlice(name_token), "_")) return false;
        var body: Body = .{ .file = function.file, .param_token = name_token, .depth = depth };
        body.visit(@intFromEnum(tree.nodeData(fn_node).node_and_node[1]), false);
        return body.keeps;
    }
    return true;
}

/// Looks for a use of one parameter that may outlive the call.
const Body = struct {
    file: *const types.File,
    param_token: Ast.TokenIndex,
    depth: u32,
    keeps: bool = false,

    /// Visits an expression or a statement. `kept` says that its value goes to a place that this
    /// walk does not follow.
    fn visit(self: *Body, node_index: u32, kept: bool) void {
        if (self.keeps or node_index == 0) return;
        const tree = self.file.tree;
        const node: Ast.Node.Index = @enumFromInt(node_index);
        const expr = self.file.expr(node_index);

        switch (tree.nodeTag(node)) {
            .identifier => {
                if (!kept) return;
                const decl = self.file.declOf(node_index) orelse return;
                if (decl.name_token == self.param_token) self.keeps = true;
            },
            .field_access, .array_access => {
                const base: Ast.Node.Index = if (tree.nodeTag(node) == .field_access) expr.data().node_and_token[0] else expr.data().node_and_node[0];
                if (tree.nodeTag(node) == .array_access) self.visit(@intFromEnum(expr.data().node_and_node[1]), false);
                self.visit(@intFromEnum(base), kept and !isPlainRead(expr));
            },
            // A pointer to the parameter itself gives access to its bytes.
            .address_of => {
                const operand = expr.data().node;
                const is_param = tree.nodeTag(operand) == .identifier and
                    if (self.file.declOf(@intFromEnum(operand))) |decl| decl.name_token == self.param_token else false;
                self.visit(@intFromEnum(operand), kept or is_param);
            },
            .deref => self.visit(@intFromEnum(expr.data().node), kept and !isPlainRead(expr)),
            .assign => {
                const target, const value = expr.data().node_and_node;
                self.visit(@intFromEnum(target), false);
                self.visit(@intFromEnum(value), !isDiscard(tree, target));
            },
            .@"return" => {
                // What the function returns goes back to the caller, which follows the result.
                self.visit(@intFromEnum(expr.data().opt_node.unwrap() orelse return), false);
            },
            .equal_equal,
            .bang_equal,
            .less_than,
            .less_or_equal,
            .greater_than,
            .greater_or_equal,
            .bool_and,
            .bool_or,
            => {
                const left, const right = expr.data().node_and_node;
                self.visit(@intFromEnum(left), false);
                self.visit(@intFromEnum(right), false);
            },
            .@"if", .if_simple => {
                const full = tree.fullIf(node) orelse return;
                self.visit(@intFromEnum(full.ast.cond_expr), full.payload_token != null);
                self.visit(@intFromEnum(full.ast.then_expr), kept);
                if (full.ast.else_expr.unwrap()) |else_expr| self.visit(@intFromEnum(else_expr), kept);
            },
            .@"for", .for_simple => {
                const full = tree.fullFor(node) orelse return;
                // A capture is an element, and what the loop does with elements that hold
                // pointers is not followed.
                const by_pointer = capturesPointer(tree, full.payload_token);
                for (full.ast.inputs) |input| {
                    self.visit(@intFromEnum(input), (by_pointer and self.storesCapture(full)) or !hasScalarElements(self.file.expr(@intFromEnum(input))));
                }
                self.visit(@intFromEnum(full.ast.then_expr), kept);
                if (full.ast.else_expr.unwrap()) |else_expr| self.visit(@intFromEnum(else_expr), kept);
            },
            .block, .block_semicolon, .block_two, .block_two_semicolon => {
                var buffer: [2]Ast.Node.Index = undefined;
                const statements = tree.blockStatements(&buffer, node) orelse return;
                for (statements) |statement| self.visit(@intFromEnum(statement), false);
            },
            .call, .call_comma, .call_one, .call_one_comma => self.visitCall(expr, kept),
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                const goes_on = kept or (!isCopyBuiltin(expr) and carried_values.castOperand(expr) == null);
                var walker: Children = .{ .body = self, .kept = goes_on };
                ast_walk.walkChildren(Children, tree, node_index, &walker, Children.visit) catch |err| switch (err) {};
            },
            .fn_decl, .test_decl => {},
            // The value of the operand is a part of this value, or this value itself.
            .grouped_expression,
            .unwrap_optional,
            .@"try",
            .@"comptime",
            .@"nosuspend",
            .@"catch",
            .@"orelse",
            .slice,
            .slice_open,
            .slice_sentinel,
            .struct_init,
            .struct_init_comma,
            .struct_init_one,
            .struct_init_one_comma,
            .struct_init_dot,
            .struct_init_dot_comma,
            .struct_init_dot_two,
            .struct_init_dot_two_comma,
            .array_init,
            .array_init_comma,
            .array_init_one,
            .array_init_one_comma,
            .array_init_dot,
            .array_init_dot_comma,
            .array_init_dot_two,
            .array_init_dot_two_comma,
            => {
                var walker: Children = .{ .body = self, .kept = kept };
                ast_walk.walkChildren(Children, tree, node_index, &walker, Children.visit) catch |err| switch (err) {};
            },
            else => {
                var walker: Children = .{ .body = self, .kept = true };
                ast_walk.walkChildren(Children, tree, node_index, &walker, Children.visit) catch |err| switch (err) {};
            },
        }
    }

    /// True when the loop uses a capture by pointer in another way than through `x.*` or `x.name`.
    fn storesCapture(self: *const Body, full: Ast.full.For) bool {
        const tree = self.file.tree;
        var token = full.payload_token;
        while (tree.tokenTag(token) != .pipe) : (token += 1) {
            if (tree.tokenTag(token) != .asterisk) continue;
            const name = tree.tokenSlice(token + 1);
            var use = tree.firstToken(full.ast.then_expr);
            const last = tree.lastToken(full.ast.then_expr);
            while (use <= last) : (use += 1) {
                if (tree.tokenTag(use) != .identifier or !std.mem.eql(u8, tree.tokenSlice(use), name)) continue;
                switch (tree.tokenTag(use + 1)) {
                    .period_asterisk, .period => {},
                    else => return true,
                }
            }
        }
        return false;
    }

    const Children = struct {
        body: *Body,
        kept: bool,

        fn visit(_: *const Ast, child: u32, self: *Children) error{}!void {
            self.body.visit(child, self.kept);
        }
    };

    fn visitCall(self: *Body, call: Expr, kept: bool) void {
        const tree = self.file.tree;
        var buffer: [1]Ast.Node.Index = undefined;
        const full = tree.fullCall(&buffer, @enumFromInt(call.node)) orelse return;
        const is_view = returnsView(call);
        const result_kept = kept and (is_view or !returnsNoArgument(call));
        if (tree.nodeTag(full.ast.fn_expr) == .field_access) {
            const receiver = tree.nodeData(full.ast.fn_expr).node_and_token[0];
            // `const stat = try file.stat(io);` keeps no `file`.
            const receiver_kept = result_kept and (is_view or !isStdValue(self.file.expr(@intFromEnum(full.ast.fn_expr))));
            self.visit(@intFromEnum(receiver), receiver_kept or self.passes(call, .receiver, receiver));
        }
        for (full.ast.params, 0..) |param, i| {
            self.visit(@intFromEnum(param), result_kept or self.passes(call, .{ .argument = @intCast(i) }, param));
        }
    }

    /// Asks about the called function only when the parameter is in the argument.
    fn passes(self: *Body, call: Expr, passed: Passed, argument: Ast.Node.Index) bool {
        if (!self.mentionsParam(argument)) return false;
        // `free(buf)` and `destroy(node)` of an allocator.
        if (isRelease(call)) return true;
        return mayKeepAt(call, passed, self.depth - 1);
    }

    fn mentionsParam(self: *const Body, argument: Ast.Node.Index) bool {
        const tree = self.file.tree;
        var token = tree.firstToken(argument);
        const last = tree.lastToken(argument);
        const name = tree.tokenSlice(self.param_token);
        while (token <= last) : (token += 1) {
            if (tree.tokenTag(token) == .identifier and std.mem.eql(u8, tree.tokenSlice(token), name)) return true;
        }
        return false;
    }
};

/// The operand that a builtin stores in memory or passes to a function: `value` for
/// `@atomicStore(T, ptr, value, order)`.
pub fn storedOperand(tree: *const Ast, node: u32) ?u32 {
    const name = type_exprs.builtinCallName(tree, node) orelse return null;
    const storing = [_]struct { name: []const u8, operand: usize }{
        .{ .name = "@atomicRmw", .operand = 3 },
        .{ .name = "@atomicStore", .operand = 2 },
        .{ .name = "@call", .operand = 2 },
        .{ .name = "@cmpxchgStrong", .operand = 3 },
        .{ .name = "@cmpxchgWeak", .operand = 3 },
    };
    for (storing) |builtin| {
        if (!std.mem.eql(u8, name, builtin.name)) continue;
        var buffer: [2]Ast.Node.Index = undefined;
        const params = tree.builtinCallParams(&buffer, @enumFromInt(node)) orelse return null;
        return if (builtin.operand < params.len) @intFromEnum(params[builtin.operand]) else null;
    }
    return null;
}

/// True for a read of a number or a truth value that is no descriptor.
pub fn isPlainRead(expr: Expr) bool {
    if (expr.tag() == .field_access) {
        const name = expr.file.tree.tokenSlice(expr.data().node_and_token[1]);
        if (std.mem.eql(u8, name, "len")) return true;
    }
    if (!expr.isPointerFreeRead()) return false;
    const declared = expr.declaredType() orelse return true;
    // A struct of numbers can hold a descriptor.
    if (declared.container() != null) return false;
    if (declared.tag() != .identifier) return true;
    const type_name = declared.file.tree.getNodeSource(@enumFromInt(declared.node));
    for ([_][]const u8{ "i32", "c_int" }) |number| {
        if (std.mem.eql(u8, type_name, number)) return false;
    }
    return true;
}

/// A call that ends the life of its argument, by the names that the standard library uses.
fn isRelease(call: Expr) bool {
    var buffer: [1]Ast.Node.Index = undefined;
    const full = call.file.tree.fullCall(&buffer, @enumFromInt(call.node)) orelse return false;
    const name = calledName(call.at(full.ast.fn_expr)) orelse return false;
    for ([_][]const u8{ "close", "deinit", "destroy", "free", "munmap", "rawFree" }) |release| {
        if (std.mem.eql(u8, name, release)) return true;
    }
    return false;
}

fn isDiscard(tree: *const Ast, target: Ast.Node.Index) bool {
    return tree.nodeTag(target) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(target)), "_");
}

fn capturesPointer(tree: *const Ast, payload_token: Ast.TokenIndex) bool {
    var token = payload_token;
    while (tree.tokenTag(token) != .pipe) : (token += 1) {
        if (tree.tokenTag(token) == .asterisk) return true;
    }
    return false;
}

fn hasScalarElements(list: Expr) bool {
    if (list.tag() == .for_range) return true;
    const declared = list.declaredType() orelse return false;
    const element = declared.elementType() orelse return false;
    return element.shape() == .pointer_free;
}

/// A builtin that copies memory or reads a number, and keeps no pointer.
fn isCopyBuiltin(expr: Expr) bool {
    const name = type_exprs.builtinCallName(expr.file.tree, expr.node) orelse return false;
    for ([_][]const u8{ "@memcpy", "@memmove", "@prefetch", "@memset", "@min", "@max", "@mod", "@rem", "@divTrunc", "@divFloor", "@divExact" }) |copy| {
        if (std.mem.eql(u8, name, copy)) return true;
    }
    return false;
}

const Source = @import("../source.zig").Source;

fn expectKeeps(comptime params: []const u8, comptime body: []const u8, expected: bool) !void {
    const code = "const std = @import(\"std\");\nconst H = struct { items: []u8, n: usize, fn put(h: *H, b: []u8) void { h.items = b; } " ++
        "fn look(_: *H, b: []u8) usize { return b.len; } };\nvar global: []u8 = undefined;\n" ++
        "fn f(" ++ params ++ ") !void {\n" ++ body ++ "\n}\nfn g(x: anytype, h: *H) void {\n    f(x, h);\n}\n";
    var source = Source.init(std.testing.allocator, "test.zig", code);
    defer source.deinit();
    const file = try source.semantics();
    const function = (types.Container{ .file = file, .node = 0 }).function("f") orelse return error.TestUnexpectedResult;
    std.testing.expectEqual(expected, functionMayKeep(function, 0, max_call_depth)) catch |err| {
        std.debug.print("fn f({s}) {s}\n", .{ params, body });
        return err;
    };
}

test "a function that reads or fills an argument does not keep it" {
    try expectKeeps("b: []u8, h: *H", "_ = b; _ = h;", false);
    try expectKeeps("b: []u8, h: *H", "b[0] = 1; h.n = b.len;", false);
    try expectKeeps("b: []u8, h: *H", "for (b) |*x| x.* = 0; h.n = b[0];", false);
    try expectKeeps("b: []u8, h: *H", "if (std.mem.eql(u8, b, \"a\")) h.n = 1;", false);
    try expectKeeps("b: []u8, h: *H", "@memset(b, 0); std.debug.print(\"{s}\", .{b}); h.n = h.look(b);", false);
    try expectKeeps("b: []u8, w: anytype", "try w.writeAll(b[1..]);", false);
}

test "an argument that comes back in the result is still with the caller" {
    try expectKeeps("b: []u8, h: *H", "_ = h; return b;", false);
    try expectKeeps("b: []u8, h: *H", "return .{ .items = b[1..], .n = h.n };", false);
    try expectKeeps("b: []u8, x: anytype", "return x.run(b);", true);
}

test "a function that stores, frees or passes on an argument may keep it" {
    try expectKeeps("b: []u8, h: *H", "h.items = b;", true);
    try expectKeeps("b: []u8, h: *H", "h.* = .{ .items = b[1..], .n = 0 };", true);
    try expectKeeps("b: []u8, h: *H", "global = b; h.n = 0;", true);
    try expectKeeps("b: []u8, h: *H", "h.put(b);", true);
    try expectKeeps("b: []u8, a: std.mem.Allocator", "a.free(b);", true);
    try expectKeeps("b: *H, a: std.mem.Allocator", "a.free(b.items);", true);
    try expectKeeps("b: []u8, x: anytype", "x.run(b);", true);
    try expectKeeps("b: []u8, l: *std.ArrayList([]u8)", "try l.append(b);", true);
    try expectKeeps("b: []u8, h: *H", "const c = b; h.items = c;", true);
}

test "values of the standard library" {
    const code =
        \\const std = @import("std");
        \\const log = std.log.scoped(.x);
        \\const Own = struct { fn run() void {} };
        \\fn f(r: *std.Io.Reader, o: Own, io: std.Io, file: std.Io.File) void {
        \\    var writer = file.writer(io, &.{});
        \\    use(log.debug);
        \\    use(r.take);
        \\    use(writer.interface);
        \\    use(o.run);
        \\}
        \\
    ;
    var source = Source.init(std.testing.allocator, "test.zig", code);
    defer source.deinit();
    const file = try source.semantics();
    const tree = file.tree;
    var answers: std.ArrayList(bool) = .empty;
    defer answers.deinit(std.testing.allocator);
    for (0..tree.nodes.len) |i| {
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, @enumFromInt(i)) orelse continue;
        if (!std.mem.eql(u8, tree.getNodeSource(call.ast.fn_expr), "use")) continue;
        try answers.append(std.testing.allocator, isStdValue(file.expr(@intFromEnum(call.ast.params[0]))));
    }
    try std.testing.expectEqualSlices(bool, &.{ true, true, true, false }, answers.items);
}
