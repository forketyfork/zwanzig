//! What the allocators and containers of the standard library do with the values handed to them.
//! Their sources are not analyzed, so this file says which argument the result of a call holds,
//! and in which of its fields.
//!
//! An allocator has two origins. The value itself points to the state of the allocator:
//! `arena.allocator()` holds `&arena`. The memory that it hands out lies somewhere else: for an
//! arena, where the memory of its child allocator lies. The pseudo-field `allocated_name` of a
//! value stands for that memory, so that it follows the value through variables, struct fields
//! and calls like any other part of it.

const std = @import("std");
const allocator_utils = @import("../analysis/allocator_utils.zig");
const origins = @import("origins.zig");
const types = @import("types.zig");

const Ast = std.zig.Ast;
const Expr = types.Expr;
const max_depth = types.max_depth;
const allocated_name = origins.allocated_name;

/// One thing that the result of a call holds.
pub const Part = struct {
    /// The fields of the result that hold it: empty for the result itself.
    into: []const []const u8 = &.{},
    from: Operand,
    what: enum {
        /// The operand itself, with all that it holds.
        value,
        /// The address of the operand, or the operand when it is a pointer already.
        address,
        /// The memory that the operand, an allocator, hands out.
        memory,
        /// What the elements of the operand, a container, hold.
        elements,
        /// A value of its own that takes the memory it points to from the operand, an allocator.
        pointer_into_memory,
    },
};

pub const Operand = union(enum) {
    receiver,
    argument: u32,

    /// The expression that `call` gives for the operand.
    pub fn of(self: Operand, call: Expr) ?Expr {
        var buffer: [1]Ast.Node.Index = undefined;
        const full = call.file.tree.fullCall(&buffer, @enumFromInt(call.node)) orelse return null;
        switch (self) {
            .receiver => {
                const callee = call.at(full.ast.fn_expr);
                return if (callee.tag() == .field_access) callee.at(callee.data().node_and_token[0]) else null;
            },
            .argument => |index| return if (index < full.ast.params.len) call.at(full.ast.params[index]) else null,
        }
    }
};

/// The result is new memory of the allocator `from`.
fn memoryOf(comptime from: Operand) []const Part {
    return &.{.{ .from = from, .what = .memory }};
}

/// The result is the memory that the elements of the receiver are in, now owned by the caller.
fn movedOutOf(comptime allocator: Operand) []const Part {
    return &.{
        .{ .from = allocator, .what = .memory },
        .{ .into = &.{origins.element_name}, .from = .receiver, .what = .elements },
    };
}

/// The result keeps the first argument, an allocator, in the field `field`, and takes all its
/// memory from it.
fn keepsAllocatorIn(comptime field: []const u8) []const Part {
    return &.{
        .{ .from = .{ .argument = 0 }, .what = .pointer_into_memory },
        .{ .into = &.{field}, .from = .{ .argument = 0 }, .what = .value },
        .{ .into = &.{allocated_name}, .from = .{ .argument = 0 }, .what = .memory },
    };
}

const keeps_first_argument: []const Part = &.{.{ .from = .{ .argument = 0 }, .what = .value }};

/// `x.allocator()`: a pointer to `x` that hands out the memory of `x`.
const provides_allocator: []const Part = &.{
    .{ .from = .receiver, .what = .address },
    .{ .into = &.{allocated_name}, .from = .receiver, .what = .memory },
};

/// Functions that return new memory of the allocator at `allocator_index`.
const allocating_functions = [_]struct { path: []const []const u8, allocator_index: u32 = 0 }{
    .{ .path = &.{ "fmt", "allocPrint" } },
    .{ .path = &.{ "fmt", "allocPrintZ" } },
    .{ .path = &.{ "fmt", "allocPrintSentinel" } },
    .{ .path = &.{ "mem", "join" } },
    .{ .path = &.{ "mem", "joinZ" } },
    .{ .path = &.{ "mem", "concat" } },
    .{ .path = &.{ "mem", "concatWithSentinel" } },
    .{ .path = &.{ "mem", "replaceOwned" }, .allocator_index = 1 },
    .{ .path = &.{ "ascii", "allocLowerString" } },
    .{ .path = &.{ "ascii", "allocUpperString" } },
    .{ .path = &.{ "fs", "path", "join" } },
    .{ .path = &.{ "fs", "path", "joinZ" } },
    .{ .path = &.{ "fs", "path", "resolve" } },
    .{ .path = &.{ "fs", "path", "resolveAlloc" } },
};

/// What the result of `call` holds of its receiver and arguments, or null when the call is not
/// one of a modeled function. `result_type` is the type that the place of the call asks for,
/// which a decl literal such as `.init(&buf)` needs.
pub fn resultParts(call: Expr, result_type: ?Expr) ?[]const Part {
    const tree = call.file.tree;
    var buffer: [1]Ast.Node.Index = undefined;
    const full = tree.fullCall(&buffer, @enumFromInt(call.node)) orelse return null;
    const param_count = full.ast.params.len;

    var callee = call.at(full.ast.fn_expr);
    if (callee.tag() == .enum_literal) {
        const name = tree.tokenSlice(tree.nodeMainToken(full.ast.fn_expr));
        return constructorParts((result_type orelse return null).payloadType(), name, param_count);
    }
    for (0..max_depth) |_| {
        if (callee.tag() != .identifier) break;
        callee = callee.aliasInit() orelse return null;
    }
    if (callee.tag() != .field_access) return null;
    const base = callee.at(callee.data().node_and_token[0]);
    const name = callee.file.tree.tokenSlice(callee.data().node_and_token[1]);

    if (std.mem.eql(u8, name, "stackFallback")) {
        if (!callee.isStdPath(&.{ "heap", "stackFallback" })) return null;
        return &.{.{ .into = &.{"fallback_allocator"}, .from = .{ .argument = 1 }, .what = .value }};
    }
    inline for (allocating_functions) |function| {
        if (std.mem.eql(u8, name, function.path[function.path.len - 1]) and callee.isStdPath(function.path)) {
            return comptime memoryOf(.{ .argument = function.allocator_index });
        }
    }
    if (constructorParts(base, name, param_count)) |parts| return parts;
    return methodParts(call, base, name, param_count);
}

fn constructorParts(type_expr: Expr, name: []const u8, param_count: usize) ?[]const Part {
    // The name is the cheaper test, and most calls fail it.
    if (!isConstructorName(name) or param_count == 0) return null;
    if (std.mem.eql(u8, name, "init")) {
        if (allocatorOf(type_expr)) |allocator| switch (allocator) {
            .fixed_buffer => return &.{
                .{ .from = .{ .argument = 0 }, .what = .value },
                .{ .into = &.{allocated_name}, .from = .{ .argument = 0 }, .what = .value },
            },
            .arena => return comptime keepsAllocatorIn("child_allocator"),
            .buffer_first => return &.{
                .{ .from = .{ .argument = 0 }, .what = .value },
                .{ .into = &.{allocated_name}, .from = .{ .argument = 0 }, .what = .value },
                .{ .into = &.{"fallback_allocator"}, .from = .{ .argument = 1 }, .what = .value },
            },
            .stack_fallback, .other => return null,
        };
    }
    if (isAllocatingWriter(type_expr)) return if (std.mem.startsWith(u8, name, "init")) comptime keepsAllocatorIn("allocator") else null;
    const container = containerOf(type_expr) orelse return null;
    if (std.mem.eql(u8, name, "initBuffer")) return keeps_first_argument;
    // A priority queue has no allocator there.
    if (std.mem.eql(u8, name, "initContext") and container.kind == .sequence) return null;
    if (std.mem.startsWith(u8, name, "fromOwnedSlice")) {
        if (container.kind != .sequence or !container.has_items) return null;
        if (!container.keeps_allocator) return if (param_count == 1) keeps_first_argument else null;
        if (param_count != 2) return null;
        return &.{
            .{ .from = .{ .argument = 1 }, .what = .value },
            .{ .into = &.{"allocator"}, .from = .{ .argument = 0 }, .what = .value },
            .{ .into = &.{allocated_name}, .from = .{ .argument = 0 }, .what = .memory },
        };
    }
    // `init(gpa, keys, values)` makes a map that does not keep the allocator.
    if (container.keeps_allocator and param_count <= 2) return comptime keepsAllocatorIn("allocator");
    return &.{.{ .from = .{ .argument = 0 }, .what = .pointer_into_memory }};
}

/// The writer that keeps what is written in memory of an allocator.
fn isAllocatingWriter(type_expr: Expr) bool {
    return type_expr.pointeeOrSelf().isStdPath(&.{ "Io", "Writer", "Allocating" });
}

fn isConstructorName(name: []const u8) bool {
    for ([_][]const u8{ "init", "initBuffer", "initCapacity", "initContext", "fromOwnedSlice", "fromOwnedSliceSentinel" }) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

fn methodParts(call: Expr, receiver: Expr, name: []const u8, param_count: usize) ?[]const Part {
    if (allocator_utils.isAllocatingMethod(name)) {
        return if (isAllocator(receiver)) comptime memoryOf(.receiver) else null;
    }
    if (isProviderCall(call)) {
        // The body of a function that is analyzed tells more than its name.
        if (call.callee() != null) return null;
        if (allocatorOfValue(receiver) != null) return provides_allocator;
        return provides_allocator[1..];
    }
    if (std.mem.eql(u8, name, "get") and param_count == 0) {
        if (allocatorOfValue(receiver) != .stack_fallback) return null;
        // The buffer is a part of the allocator, and small allocations come from it.
        return &.{
            .{ .from = .receiver, .what = .address },
            .{ .into = &.{allocated_name}, .from = .receiver, .what = .address },
        };
    }
    if (std.mem.eql(u8, name, "promote") and param_count == 1) {
        const state_type = receiver.declaredType() orelse return null;
        if (!state_type.pointeeOrSelf().isStdPath(&.{ "heap", "ArenaAllocator", "State" })) return null;
        return comptime keepsAllocatorIn("child_allocator");
    }
    for ([_][]const u8{ "realloc", "reallocAdvanced", "remap" }) |method| {
        if (std.mem.eql(u8, name, method)) return if (isAllocator(receiver)) comptime memoryOf(.receiver) else null;
    }
    if (std.mem.eql(u8, name, "moveToUnmanaged") and param_count == 0) {
        const container = containerOf(receiver.declaredType() orelse return null) orelse return null;
        return if (container.keeps_allocator) comptime &.{.{ .from = .receiver, .what = .pointer_into_memory }} else null;
    }
    if (std.mem.eql(u8, name, "cloneWithAllocator") and param_count == 1) {
        const container = containerOf(receiver.declaredType() orelse return null) orelse return null;
        return if (container.keeps_allocator) comptime keepsAllocatorIn("allocator") else null;
    }
    const is_owned_slice = std.mem.eql(u8, name, "toOwnedSlice") or std.mem.eql(u8, name, "toOwnedSliceSentinel");
    if (is_owned_slice or std.mem.eql(u8, name, "written") or std.mem.eql(u8, name, "clone") or std.mem.eql(u8, name, "toManaged")) {
        const receiver_type = receiver.declaredType() orelse return null;
        if (isAllocatingWriter(receiver_type)) {
            if (is_owned_slice) return comptime movedOutOf(.receiver);
            return if (std.mem.eql(u8, name, "written")) comptime memoryOf(.receiver) else null;
        }
        const container = containerOf(receiver_type) orelse return null;
        if (std.mem.eql(u8, name, "clone") and param_count == 1) return &.{.{ .from = .{ .argument = 0 }, .what = .pointer_into_memory }};
        if (std.mem.eql(u8, name, "toManaged") and param_count == 1 and container.has_items) return &.{
            .{ .from = .receiver, .what = .value },
            .{ .into = &.{"allocator"}, .from = .{ .argument = 0 }, .what = .value },
            .{ .into = &.{allocated_name}, .from = .{ .argument = 0 }, .what = .memory },
        };
        if (!is_owned_slice) return null;
        if (container.kind != .sequence or !container.has_items) return null;
        return if (container.keeps_allocator) comptime movedOutOf(.receiver) else comptime movedOutOf(.{ .argument = 0 });
    }
    return null;
}

// Allocators.

/// The allocators of `std.heap`.
pub const Allocator = enum {
    /// Hands out parts of the buffer that it is made with.
    fixed_buffer,
    /// Hands out memory of its child allocator.
    arena,
    /// Hands out parts of the buffer that it is made with, and memory of another allocator when
    /// these are used up.
    buffer_first,
    /// Hands out parts of itself, and memory of another allocator when these are used up.
    stack_fallback,
    /// Hands out memory that it does not get from an argument.
    other,
};

const other_allocators = [_][]const u8{ "DebugAllocator", "GeneralPurposeAllocator", "ThreadSafeAllocator", "SbrkAllocator" };

/// The allocator that a type expression denotes, also through a pointer and an alias.
pub fn allocatorOf(type_expr: Expr) ?Allocator {
    const value_type = type_expr.pointeeOrSelf();
    if (value_type.isStdPath(&.{ "heap", "FixedBufferAllocator" })) return .fixed_buffer;
    if (value_type.isStdPath(&.{ "heap", "ArenaAllocator" })) return .arena;
    if (value_type.isStdPath(&.{ "heap", "BufferFirstAllocator" })) return .buffer_first;
    const named = value_type.genericFunction() orelse value_type;
    if (named.isStdPath(&.{ "heap", "StackFallbackAllocator" })) return .stack_fallback;
    for (other_allocators) |name| {
        if (named.isStdPath(&.{ "heap", name })) return .other;
    }
    return null;
}

/// The allocator that `expr` holds or points to.
fn allocatorOfValue(expr: Expr) ?Allocator {
    if (expr.valueType()) |value_type| return allocatorOf(value_type);
    // The type of `stackFallback(64, gpa)` is spelled nowhere.
    var value = expr;
    for (0..max_depth) |_| {
        switch (value.tag()) {
            .identifier => {
                const decl = value.file.varDeclOf(value.node) orelse return null;
                if (decl.ast.type_node != .none) return null;
                value = value.at(decl.ast.init_node.unwrap() orelse return null);
            },
            .grouped_expression => value = value.at(value.data().node_and_token[0]),
            .address_of => return allocatorOfValue(value.at(value.data().node)),
            .call, .call_comma, .call_one, .call_one_comma => {
                var buffer: [1]Ast.Node.Index = undefined;
                const full = value.file.tree.fullCall(&buffer, @enumFromInt(value.node)) orelse return null;
                return if (value.at(full.ast.fn_expr).isStdPath(&.{ "heap", "stackFallback" })) .stack_fallback else null;
            },
            else => return null,
        }
    }
    return null;
}

/// True for `x.allocator()`, the call that an allocator implementation gives out its
/// `std.mem.Allocator` with. A method of that name which is known to return another type does
/// not count.
fn isProviderCall(call: Expr) bool {
    const tree = call.file.tree;
    var buffer: [1]Ast.Node.Index = undefined;
    const full = tree.fullCall(&buffer, @enumFromInt(call.node)) orelse return false;
    if (full.ast.params.len != 0) return false;
    const callee = call.at(full.ast.fn_expr);
    if (callee.tag() != .field_access) return false;
    const name = tree.tokenSlice(callee.data().node_and_token[1]);
    if (!std.mem.eql(u8, name, "allocator") and !std.mem.eql(u8, name, "threadSafeAllocator")) return false;
    const return_type = call.callReturnType() orelse return true;
    return return_type.isStdAllocator();
}

/// True when the expression is known to be a `std.mem.Allocator`, by its declared type or by the
/// call that gives it. Where the memory of the allocator lies is another question.
pub fn isAllocator(expr: Expr) bool {
    return isAllocatorAt(expr, max_depth);
}

/// The allocators that the standard library declares as constants.
const std_allocators = [_][]const []const u8{
    &.{ "heap", "page_allocator" },
    &.{ "heap", "c_allocator" },
    &.{ "heap", "raw_c_allocator" },
    &.{ "heap", "smp_allocator" },
    &.{ "heap", "wasm_allocator" },
    &.{ "heap", "brk_allocator" },
    &.{ "testing", "allocator" },
    &.{ "testing", "failing_allocator" },
};

fn isAllocatorAt(expr: Expr, depth: u32) bool {
    if (depth == 0) return false;
    if (expr.declaredType()) |declared| return declared.isStdAllocator();
    switch (expr.tag()) {
        .grouped_expression => return isAllocatorAt(expr.at(expr.data().node_and_token[0]), depth - 1),
        .identifier => {
            const decl = expr.file.varDeclOf(expr.node) orelse return false;
            return isAllocatorAt(expr.at(decl.ast.init_node.unwrap() orelse return false), depth - 1);
        },
        .call, .call_comma, .call_one, .call_one_comma => {
            if (isProviderCall(expr)) return true;
            const callee = expr.at(calleeNode(expr) orelse return false);
            if (callee.tag() != .field_access) return false;
            const receiver, const name_token = callee.data().node_and_token;
            return std.mem.eql(u8, expr.file.tree.tokenSlice(name_token), "get") and allocatorOfValue(expr.at(receiver)) == .stack_fallback;
        },
        .field_access => {
            const name = expr.file.tree.tokenSlice(expr.data().node_and_token[1]);
            for (std_allocators) |path| {
                if (std.mem.eql(u8, name, path[path.len - 1]) and expr.isStdPath(path)) return true;
            }
            return false;
        },
        .@"if", .if_simple => {
            const full = expr.file.tree.fullIf(@enumFromInt(expr.node)) orelse return false;
            const else_expr = full.ast.else_expr.unwrap() orelse return false;
            return isAllocatorAt(expr.at(full.ast.then_expr), depth - 1) or isAllocatorAt(expr.at(else_expr), depth - 1);
        },
        .@"orelse" => {
            const optional, const other = expr.data().node_and_node;
            return isAllocatorAt(expr.at(optional), depth - 1) or isAllocatorAt(expr.at(other), depth - 1);
        },
        else => return false,
    }
}

fn calleeNode(call: Expr) ?Ast.Node.Index {
    var buffer: [1]Ast.Node.Index = undefined;
    const full = call.file.tree.fullCall(&buffer, @enumFromInt(call.node)) orelse return null;
    return full.ast.fn_expr;
}

/// True for a variable that has a `deinit` which frees the memory that its value reaches or
/// hands out.
pub fn isOwner(value: Expr) bool {
    if (value.isIndirect()) return false;
    if (allocatorOfValue(value)) |allocator| return switch (allocator) {
        .arena => true,
        // These free nothing themselves. `DebugAllocator.deinit` looks for leaks, and memory that
        // is still in use stays valid.
        .fixed_buffer, .buffer_first, .stack_fallback, .other => false,
    };
    const value_type = value.valueType() orelse return false;
    return containerOf(value_type) != null or isAllocatingWriter(value_type);
}

/// True for the types of the standard library that this file knows, which are structs.
pub fn isValueType(type_expr: Expr) bool {
    return allocatorOf(type_expr) != null or containerOf(type_expr) != null or isAllocatingWriter(type_expr);
}

/// The type of `std.mem.zeroes(T)`, of `T.init(...)` and of the other constructors of the allocators and containers,
/// whose return types are declared in the standard library.
pub fn constructedType(call: Expr) ?Expr {
    const callee = call.at(calleeNode(call) orelse return null);
    if (callee.tag() != .field_access) return null;
    const base, const name_token = callee.data().node_and_token;
    const name = call.file.tree.tokenSlice(name_token);
    for ([_][]const u8{ "zeroes", "zeroInit", "bytesToValue" }) |function| {
        if (std.mem.eql(u8, name, function)) {
            return if (callee.isStdPath(&.{ "mem", function })) (Operand{ .argument = 0 }).of(call) else null;
        }
    }
    if (!isConstructorName(name)) return null;
    const type_expr = call.at(base);
    return if (isValueType(type_expr)) type_expr else null;
}

/// True for a call of a function whose result is always an error, such as
/// `std.posix.unexpectedErrno(e)` and a function that is declared as `fn fail() error{Parse}`.
pub fn returnsOnlyErrors(call: Expr) bool {
    if (call.callReturnType()) |return_type| return isErrorSet(return_type);
    const callee = call.at(calleeNode(call) orelse return false);
    const unexpected = [_][]const []const u8{
        &.{ "posix", "unexpectedErrno" },
        &.{ "os", "windows", "unexpectedError" },
        &.{ "os", "windows", "unexpectedStatus" },
        &.{ "os", "windows", "unexpectedWSAError" },
    };
    for (unexpected) |path| {
        if (callee.isStdPath(path)) return true;
    }
    return false;
}

/// An error set, also through constants that name it. A set that another file declares is known by
/// the convention that its name ends with "Error".
pub fn isErrorSet(type_expr: Expr) bool {
    var current = type_expr;
    for (0..max_depth) |_| {
        switch (current.tag()) {
            .error_set_decl, .merge_error_sets => return true,
            .identifier => {
                if (current.aliasInit()) |target| {
                    current = target;
                    continue;
                }
                return std.mem.eql(u8, current.file.tree.getNodeSource(@enumFromInt(current.node)), "anyerror");
            },
            .field_access => {
                const name = current.file.tree.tokenSlice(current.data().node_and_token[1]);
                return std.mem.endsWith(u8, name, "Error");
            },
            else => return false,
        }
    }
    return false;
}

/// The name of the function that `call` calls, without what is before the dot.
pub fn calledName(call: Expr) ?[]const u8 {
    const callee = call.at(calleeNode(call) orelse return null);
    return switch (callee.tag()) {
        .identifier => types.identifierName(call.file.tree, call.file.tree.nodeMainToken(@enumFromInt(callee.node))),
        .field_access => types.identifierName(call.file.tree, callee.data().node_and_token[1]),
        else => null,
    };
}

/// True when the variable `ident` holds an allocator implementation that no statement replaces.
/// It is a `var` because its methods change it, but its initializer tells what it holds.
pub fn isSetUpOnce(ident: Expr) bool {
    const changes = ident.file.changesOf(ident.node) orelse return false;
    // A write through a pointer would not be seen.
    if (changes.replaced or changes.address_taken) return false;
    return allocatorOfValue(ident) != null;
}

// Containers.

pub const Container = struct {
    /// The namespace of `std` that declares the name, or null for `std` itself.
    namespace: ?[]const u8 = null,
    name: []const u8,
    kind: Kind,
    /// The container keeps the allocator that `init` gets. Priority queues do so in Zig 0.15.2
    /// only, and later releases have no `init` function for them.
    keeps_allocator: bool = false,
    /// The elements are the slice `items`.
    has_items: bool = false,

    pub const Kind = enum {
        /// Keeps the last argument of a storing method.
        sequence,
        /// Keeps the last two arguments of a storing method: the key and the value.
        map,
    };
};

/// The names cover the standard libraries of Zig 0.15.2, 0.16.0 and 0.17.1. The managed and
/// the unmanaged variant of a container differ in the allocator argument only, which comes
/// before the stored values.
const containers = [_]Container{
    .{ .name = "ArrayList", .kind = .sequence, .has_items = true },
    .{ .name = "ArrayListUnmanaged", .kind = .sequence, .has_items = true },
    .{ .name = "ArrayListAligned", .kind = .sequence, .has_items = true },
    .{ .name = "ArrayListAlignedUnmanaged", .kind = .sequence, .has_items = true },
    .{ .namespace = "array_list", .name = "Managed", .kind = .sequence, .keeps_allocator = true, .has_items = true },
    .{ .namespace = "array_list", .name = "AlignedManaged", .kind = .sequence, .keeps_allocator = true, .has_items = true },
    .{ .namespace = "array_list", .name = "Aligned", .kind = .sequence, .has_items = true },
    .{ .name = "MultiArrayList", .kind = .sequence },
    .{ .name = "SegmentedList", .kind = .sequence },
    .{ .name = "PriorityQueue", .kind = .sequence, .keeps_allocator = true },
    .{ .name = "PriorityDequeue", .kind = .sequence, .keeps_allocator = true },
    .{ .name = "Deque", .kind = .sequence },
    .{ .name = "HashMap", .kind = .map, .keeps_allocator = true },
    .{ .name = "HashMapUnmanaged", .kind = .map },
    .{ .name = "AutoHashMap", .kind = .map, .keeps_allocator = true },
    .{ .name = "AutoHashMapUnmanaged", .kind = .map },
    .{ .name = "StringHashMap", .kind = .map, .keeps_allocator = true },
    .{ .name = "StringHashMapUnmanaged", .kind = .map },
    .{ .name = "ArrayHashMap", .kind = .map, .keeps_allocator = true },
    .{ .name = "ArrayHashMapUnmanaged", .kind = .map },
    .{ .name = "AutoArrayHashMap", .kind = .map, .keeps_allocator = true },
    .{ .name = "AutoArrayHashMapUnmanaged", .kind = .map },
    .{ .name = "StringArrayHashMap", .kind = .map, .keeps_allocator = true },
    .{ .name = "StringArrayHashMapUnmanaged", .kind = .map },
    .{ .namespace = "array_hash_map", .name = "Auto", .kind = .map },
    .{ .namespace = "array_hash_map", .name = "String", .kind = .map },
    .{ .namespace = "array_hash_map", .name = "Custom", .kind = .map },
};

/// The standard container that a type expression instantiates, such as `*std.ArrayList(T)`,
/// also through aliases of the type or of the container function.
pub fn containerOf(type_expr: Expr) ?*const Container {
    const function = type_expr.pointeeOrSelf().genericFunction() orelse return null;
    for (&containers) |*container| {
        const in_std = if (container.namespace) |namespace|
            function.isStdPath(&.{ namespace, container.name })
        else
            function.isStdPath(&.{container.name});
        if (in_std) return container;
    }
    return null;
}

/// The type of an element of `list.items`, when `access` reads that field of a standard list.
pub fn itemsElementType(access: Expr, depth: u32) ?Expr {
    if (access.tag() != .field_access) return null;
    const base, const name_token = access.data().node_and_token;
    if (!std.mem.eql(u8, access.file.tree.tokenSlice(name_token), "items")) return null;
    const list_type = access.at(base).declaredTypeAt(depth) orelse return null;
    if (!(containerOf(list_type) orelse return null).has_items) return null;
    const instance = list_type.pointeeOrSelf().genericCall() orelse return null;
    return (Operand{ .argument = 0 }).of(instance);
}

/// True when the expression reads a number that a standard container or allocator counts with.
/// The type of such a field is declared in the standard library.
pub fn isCount(access: Expr) bool {
    if (access.tag() != .field_access) return false;
    const base, const name_token = access.data().node_and_token;
    const name = access.file.tree.tokenSlice(name_token);
    const is_buffer_position = std.mem.eql(u8, name, "end_index");
    const is_size = for ([_][]const u8{ "capacity", "len", "size", "available", "head", "cap" }) |candidate| {
        if (std.mem.eql(u8, name, candidate)) break true;
    } else false;
    if (!is_buffer_position and !is_size) return false;
    const holder = access.at(base).declaredType() orelse {
        // `fba.buffer.len`
        const buffer = access.at(base);
        if (!std.mem.eql(u8, name, "len") or buffer.tag() != .field_access) return false;
        const owner, const buffer_token = buffer.data().node_and_token;
        if (!std.mem.eql(u8, access.file.tree.tokenSlice(buffer_token), "buffer")) return false;
        return allocatorOf(access.at(owner).declaredType() orelse return false) == .fixed_buffer;
    };
    return if (is_buffer_position) allocatorOf(holder) == .fixed_buffer else containerOf(holder) != null;
}

/// Methods that release memory or give it away instead of taking some.
const releasing_method_prefixes = [_][]const u8{ "deinit", "clear", "shrink", "toOwned", "free", "clone" };

/// The receiver of a method call that may give a standard container new memory of the allocator
/// which is its first argument, as `list.append(gpa, x)` does.
pub fn grownContainer(call: Expr) ?Expr {
    const callee = call.at(calleeNode(call) orelse return null);
    if (callee.tag() != .field_access) return null;
    const allocator = (Operand{ .argument = 0 }).of(call) orelse return null;
    const base, const name_token = callee.data().node_and_token;
    const name = call.file.tree.tokenSlice(name_token);
    for (releasing_method_prefixes) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return null;
    }
    const receiver = call.at(base);
    const container = containerOf(receiver.declaredType() orelse return null) orelse return null;
    if (container.keeps_allocator and container.has_items) return null;
    return if (isAllocator(allocator)) receiver else null;
}

/// What a method of a standard container does to pointers into its elements.
pub const Movement = enum {
    /// The elements can move to other memory, so that every pointer into the old memory is invalid.
    moves,
    /// The same, and the method is the one that reserves memory for later calls.
    reserves,
};

const Layout = enum { list, deque, queue, multi_list, hash_map, array_hash_map };

fn layoutOf(container: *const Container) ?Layout {
    const name = container.name;
    // A segmented list adds a segment and never moves an element.
    if (std.mem.eql(u8, name, "SegmentedList")) return null;
    if (std.mem.eql(u8, name, "MultiArrayList")) return .multi_list;
    if (std.mem.eql(u8, name, "Deque")) return .deque;
    if (std.mem.startsWith(u8, name, "Priority")) return .queue;
    if (container.kind == .sequence) return .list;
    const in_namespace = if (container.namespace) |namespace| std.mem.eql(u8, namespace, "array_hash_map") else false;
    return if (in_namespace or std.mem.indexOf(u8, name, "ArrayHashMap") != null) .array_hash_map else .hash_map;
}

const reserving_methods = [_][]const u8{
    "ensureTotalCapacity",        "ensureTotalCapacityPrecise",  "ensureUnusedCapacity", "setCapacity",
    "ensureTotalCapacityContext", "ensureUnusedCapacityContext",
};
const moving_list_methods = [_][]const u8{
    "append", "appendSlice",    "appendUnalignedSlice", "appendNTimes", "insert", "insertSlice",   "replaceRange",
    "addOne", "addManyAsArray", "addManyAsSlice",       "addManyAt",    "resize", "shrinkAndFree", "shrinkAndFreePrecise",
    "print",
};
const moving_deque_methods = [_][]const u8{ "pushBack", "pushFront", "pushBackSlice", "pushFrontSlice" };
const moving_queue_methods = [_][]const u8{ "add", "addSlice", "push", "pushSlice", "shrinkAndFree" };
const moving_multi_list_methods = [_][]const u8{ "append", "insert", "addOne", "resize", "shrinkAndFree" };
const moving_map_methods = [_][]const u8{
    "put",             "putContext",             "putNoClobber",  "putNoClobberContext",  "fetchPut",      "fetchPutContext", "getOrPut", "getOrPutAdapted",
    "getOrPutContext", "getOrPutContextAdapted", "getOrPutValue", "getOrPutValueContext", "shrinkAndFree",
};

/// Whether a method of the container can move the elements, as its documentation in the standard
/// library says ("invalidates element pointers if additional memory is needed"). Null for a method
/// that keeps the memory, such as `appendAssumeCapacity`, `orderedRemove` or `pop`, and for one
/// that releases it (`deinit`, `clearAndFree`, `toOwnedSlice`).
pub fn movementOf(container: *const Container, method: []const u8) ?Movement {
    const layout = layoutOf(container) orelse return null;
    if (contains(&reserving_methods, method)) return .reserves;
    const methods: []const []const u8 = switch (layout) {
        .list => &moving_list_methods,
        .deque => &moving_deque_methods,
        .queue => &moving_queue_methods,
        .multi_list => &moving_multi_list_methods,
        .hash_map, .array_hash_map => &moving_map_methods,
    };
    return if (contains(methods, method)) .moves else null;
}

/// The elements are in a field `items`. The queues have it too, but do not keep what a method
/// stores in the way that `Container.has_items` describes.
pub fn hasItemsField(container: *const Container) bool {
    return container.has_items or layoutOf(container) == .queue;
}

/// Methods that empty a container and keep its memory for the next elements.
pub fn keepsCapacity(method: []const u8) bool {
    return contains(&.{ "clearRetainingCapacity", "shrinkRetainingCapacity" }, method);
}

/// Methods after which the container has other memory, or none, while the old memory lives on or
/// is released: older pointers no longer depend on what happens to the container.
pub fn givesAway(method: []const u8) bool {
    return contains(&.{ "move", "moveToUnmanaged", "toOwnedSlice", "toOwnedSliceSentinel", "toArrayList", "toArrayListUnmanaged", "deinit", "clearAndFree" }, method);
}

/// What the result of a method holds that points to elements.
pub const ElementResult = enum { element, slice, entry, iterator, pointer_iterator, slices };

const list_accessors = [_][]const u8{
    "addOne",                "addOneAssumeCapacity", "addOneBounded",         "addManyAsArray", "addManyAsArrayAssumeCapacity",
    "addManyAsArrayBounded", "addManyAsSlice",       "addManyAsSliceBounded", "addManyAt",      "addManyAsSliceAssumeCapacity",
    "unusedCapacitySlice",   "allocatedSlice",
};
const map_accessors = [_][]const u8{
    "getPtr",        "getKeyPtr", "getEntry",    "getOrPut",      "getOrPutAdapted", "getOrPutContext", "getOrPutAssumeCapacity",
    "getOrPutValue", "iterator",  "keyIterator", "valueIterator", "getPtrAdapted",
};

/// What the result of the method holds that points to elements of the container.
pub fn resultHolds(container: *const Container, method: []const u8) ?ElementResult {
    const layout = layoutOf(container) orelse return null;
    switch (layout) {
        .list => {
            if (!contains(&list_accessors, method)) return null;
            return if (std.mem.startsWith(u8, method, "addOne") or std.mem.startsWith(u8, method, "addManyAsArray")) .element else .slice;
        },
        .multi_list => return if (std.mem.eql(u8, method, "items")) .slice else if (std.mem.eql(u8, method, "slice")) .slices else null,
        // The iterators of these two read the container itself, and give copies.
        .deque => return if (contains(&.{ "frontPtr", "backPtr" }, method)) .element else null,
        .queue => return null,
        .hash_map, .array_hash_map => {
            if (std.mem.eql(u8, method, "iterator")) return .iterator;
            if (contains(&.{ "keyIterator", "valueIterator" }, method)) return .pointer_iterator;
            if (layout == .array_hash_map and contains(&.{ "keys", "values" }, method)) return .slice;
            if (!contains(&map_accessors, method)) return null;
            return if (std.mem.indexOf(u8, method, "Ptr") != null) .element else .entry;
        },
    }
}

/// Methods that copy the elements of a slice into the container. When the slice is a part of the
/// container itself, the copy reads memory that the growth has released.
pub fn copiesSlice(method: []const u8) bool {
    return contains(&.{ "appendSlice", "appendUnalignedSlice", "insertSlice", "replaceRange", "pushBackSlice", "pushFrontSlice" }, method);
}

/// Constructors that give a list all the memory that its function plans to use.
pub fn reservesAtCreation(constructor: []const u8) bool {
    return contains(&.{ "initCapacity", "initBuffer" }, constructor);
}

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

const TestFile = struct {
    source: Source,

    const Source = @import("../source.zig").Source;

    /// The initializer of the variable `name`.
    fn value(self: *TestFile, name: []const u8) !Expr {
        const file = try self.source.semantics();
        for (0..file.bindings.declCount()) |index| {
            const decl = file.bindings.decl(@enumFromInt(index));
            if (!std.mem.eql(u8, file.tree.tokenSlice(decl.name_token), name)) continue;
            const full = file.tree.fullVarDecl(@enumFromInt(decl.node)) orelse continue;
            return file.expr(@intFromEnum(full.ast.init_node.unwrap() orelse continue));
        }
        return error.TestUnexpectedResult;
    }
};

const test_code =
    \\const std = @import("std");
    \\const heap = std.heap;
    \\const own = struct { const heap = struct { const FixedBufferAllocator = struct { fn init(b: []u8) u8 { return b[0]; } }; }; };
    \\const Managed = std.array_list.Managed(u8);
    \\const List = std.ArrayList(u8);
    \\fn f(gpa: std.mem.Allocator, buf: []u8, any: anytype) !void {
    \\    var fba = heap.FixedBufferAllocator.init(buf);
    \\    var other_fba = own.heap.FixedBufferAllocator.init(buf);
    \\    var arena = heap.ArenaAllocator.init(gpa);
    \\    var sfa = heap.stackFallback(64, gpa);
    \\    const from_arena = arena.allocator();
    \\    const from_sfa = sfa.get();
    \\    const from_any = any.allocator();
    \\    const from_getter = any.get();
    \\    const memory = from_arena.alloc(u8, 1);
    \\    const not_memory = any.alloc(u8, 1);
    \\    const managed = Managed.init(gpa);
    \\    const reserved = List.initCapacity(gpa, 4);
    \\    const over_buffer = List.initBuffer(buf);
    \\    const items = over_buffer.items;
    \\    const chosen = if (buf.len == 0) gpa else from_arena;
    \\    const map = std.AutoArrayHashMapUnmanaged(u8, u8).init(gpa, buf, buf);
    \\}
;

test "the parts of a result name the operands that it holds" {
    var file: TestFile = .{ .source = TestFile.Source.init(std.testing.allocator, "test.zig", test_code) };
    defer file.source.deinit();

    const What = @FieldType(Part, "what");
    const cases = [_]struct { name: []const u8, whats: []const What }{
        .{ .name = "fba", .whats = &.{ .value, .value } },
        .{ .name = "arena", .whats = &.{ .pointer_into_memory, .value, .memory } },
        .{ .name = "sfa", .whats = &.{.value} },
        .{ .name = "from_arena", .whats = &.{ .address, .memory } },
        .{ .name = "from_sfa", .whats = &.{ .address, .address } },
        .{ .name = "from_any", .whats = &.{.memory} },
        .{ .name = "memory", .whats = &.{.memory} },
        .{ .name = "managed", .whats = &.{ .pointer_into_memory, .value, .memory } },
        .{ .name = "reserved", .whats = &.{.pointer_into_memory} },
        .{ .name = "over_buffer", .whats = &.{.value} },
        .{ .name = "map", .whats = &.{.pointer_into_memory} },
    };
    for (cases) |case| {
        errdefer std.debug.print("call: {s}\n", .{case.name});
        const parts = resultParts(try file.value(case.name), null) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(case.whats.len, parts.len);
        for (case.whats, parts) |what, part| try std.testing.expectEqual(what, part.what);
    }
    for ([_][]const u8{ "other_fba", "from_getter", "not_memory" }) |name| {
        errdefer std.debug.print("call: {s}\n", .{name});
        try std.testing.expectEqual(null, resultParts(try file.value(name), null));
    }
}

test "an allocator is known by the call that gives it, and the items of a list by its type" {
    var file: TestFile = .{ .source = TestFile.Source.init(std.testing.allocator, "test.zig", test_code) };
    defer file.source.deinit();
    for ([_][]const u8{ "from_arena", "from_sfa", "from_any", "chosen" }) |name| {
        errdefer std.debug.print("allocator: {s}\n", .{name});
        try std.testing.expect(isAllocator(try file.value(name)));
    }
    for ([_][]const u8{ "arena", "from_getter", "memory" }) |name| {
        errdefer std.debug.print("allocator: {s}\n", .{name});
        try std.testing.expect(!isAllocator(try file.value(name)));
    }
    const element = itemsElementType(try file.value("items"), max_depth) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(types.Shape.pointer_free, element.shape());
}
