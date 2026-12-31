//! Calls that give the caller something to release: new memory of an allocator, or an open handle.
//! What a call returns is not enough to tell: a getter returns a descriptor that something else
//! owns, and memory of an arena is released with the arena.

const std = @import("std");
const allocator_utils = @import("../analysis/allocator_utils.zig");
const ast_walk = @import("../ast_walk.zig");
const carried_values = @import("carried_values.zig");
const std_handles = @import("std_handles.zig");
const std_models = @import("std_models.zig");
const types = @import("types.zig");

const Ast = std.zig.Ast;
const Expr = types.Expr;

pub const Acquired = enum { memory, handle };

/// Functions of the standard library that open a descriptor.
const opening_functions = [_][]const []const u8{
    &.{ "fs", "createFileAbsolute" },
    &.{ "fs", "openDirAbsolute" },
    &.{ "fs", "openFileAbsolute" },
    &.{ "Io", "Dir", "createFileAbsolute" },
    &.{ "Io", "Dir", "openDirAbsolute" },
    &.{ "Io", "Dir", "openFileAbsolute" },
    &.{ "posix", "accept" },
    &.{ "posix", "dup" },
    &.{ "posix", "epoll_create1" },
    &.{ "posix", "eventfd" },
    &.{ "posix", "inotify_init1" },
    &.{ "posix", "memfd_create" },
    &.{ "posix", "open" },
    &.{ "posix", "openZ" },
    &.{ "posix", "openat" },
    &.{ "posix", "openatZ" },
    &.{ "posix", "socket" },
    &.{ "posix", "timerfd_create" },
};

/// Methods of a directory that open a file or a directory. No other type of the standard library
/// has methods with these names, so they also count when the type of the receiver is not known.
const opening_methods = [_][]const u8{ "createDirPathOpen", "createFile", "makeOpenPath", "openDir", "openFile", "openIterableDir" };

/// The parameters that a call in the file fills with an arena. A function whose parameter is
/// declared as `alloc: Allocator` cannot know it, but its callers in the same file do.
pub const ArenaParams = struct {
    /// Keyed by the hash of the name of the called function and the position of the argument. A
    /// method is found under the position in the call, which leaves out its receiver.
    keys: std.AutoHashMapUnmanaged(u64, void) = .empty,

    pub fn init(allocator: std.mem.Allocator, file: *const types.File) std.mem.Allocator.Error!ArenaParams {
        var self: ArenaParams = .{};
        errdefer self.deinit(allocator);
        const tree = file.tree;
        for (0..tree.nodes.len) |i| {
            var buffer: [1]Ast.Node.Index = undefined;
            const full = tree.fullCall(&buffer, @enumFromInt(i)) orelse continue;
            if (full.ast.params.len == 0) continue;
            const name = std_models.calledName(file.expr(@intCast(i))) orelse continue;
            for (full.ast.params, 0..) |param, index| {
                switch (tree.nodeTag(param)) {
                    .identifier, .field_access, .call, .call_comma, .call_one, .call_one_comma => {},
                    else => continue,
                }
                if (isReleasedAtOnce(file.expr(@intFromEnum(param)))) try self.keys.put(allocator, key(name, index), {});
            }
        }
        return self;
    }

    pub fn deinit(self: *ArenaParams, allocator: std.mem.Allocator) void {
        self.keys.deinit(allocator);
    }

    /// True when `allocator` is a parameter of a function that a call in the file gives an arena.
    pub fn contains(self: *const ArenaParams, allocator: Expr) bool {
        if (allocator.tag() != .identifier) return false;
        const decl = allocator.file.declOf(allocator.node) orelse return false;
        if (decl.kind != .param) return false;
        const tree = allocator.file.tree;
        var buffer: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, @enumFromInt(decl.node)) orelse return false;
        const name = types.identifierName(tree, proto.name_token orelse return false) orelse return false;
        var params = proto.iterate(tree);
        var index: usize = 0;
        while (params.next()) |param| : (index += 1) {
            if (param.name_token != decl.name_token) continue;
            return self.keys.contains(key(name, index)) or (index > 0 and self.keys.contains(key(name, index - 1)));
        }
        return false;
    }

    fn key(name: []const u8, index: usize) u64 {
        return std.hash.Wyhash.hash(index, name);
    }
};

/// How many functions of the analyzed files are followed from the call.
const max_call_depth = 3;

/// What the caller of `call` has to release, or null when it is nothing or not known.
/// `arena_params` are those of the file of the call.
pub fn acquiredBy(call: Expr, arena_params: *const ArenaParams) ?Acquired {
    if (allocatorOfCall(call)) |allocator| {
        const expr = allocator orelse return .memory;
        return if (isReleasedAtOnce(expr) or arena_params.contains(expr)) null else .memory;
    }
    return if (opensHandle(call, max_call_depth)) .handle else null;
}

/// The allocator that the new memory in the result of `call` comes from. The outer null means that
/// the call allocates nothing, the inner one that the allocator is not spelled in the call.
fn allocatorOfCall(call: Expr) ??Expr {
    // `writer.written()` points into memory that the writer still owns.
    if (std.mem.eql(u8, std_models.calledName(call) orelse "", "written")) return null;
    if (std_models.resultParts(call, null)) |parts| {
        for (parts) |part| {
            if (part.into.len == 0 and part.what == .memory) return part.from.of(call);
        }
        return null;
    }
    // An allocator whose type is not known is recognized by its name.
    const name = std_models.calledName(call) orelse return null;
    if (!allocator_utils.isAllocatingMethod(name) or call.callee() != null) return null;
    const receiver = (std_models.Operand{ .receiver = {} }).of(call) orelse return null;
    return if (isNamedAllocator(receiver)) receiver else null;
}

/// True for `allocator`, `self.gpa_allocator` and similar, when no declared type says otherwise.
pub fn isNamedAllocator(expr: Expr) bool {
    if (expr.declaredType()) |declared| return declared.isStdAllocator();
    const name = lastName(expr) orelse return false;
    return std.mem.endsWith(u8, name, "allocator");
}

fn lastName(expr: Expr) ?[]const u8 {
    const tree = expr.file.tree;
    return switch (expr.tag()) {
        .identifier => types.identifierName(tree, tree.nodeMainToken(@enumFromInt(expr.node))),
        .field_access => types.identifierName(tree, expr.data().node_and_token[1]),
        else => null,
    };
}

/// True when the memory of the allocator is released all at once, so that a single allocation
/// needs no `free`: an arena, a fixed buffer, and the allocator of a `std.Build`.
fn isReleasedAtOnce(allocator: Expr) bool {
    var current = allocator;
    for (0..types.max_depth) |_| {
        if (hasArenaName(current)) return true;
        const inner: Ast.Node.Index = switch (current.tag()) {
            .identifier => blk: {
                const decl = current.file.varDeclOf(current.node) orelse return false;
                break :blk decl.ast.init_node.unwrap() orelse return false;
            },
            .field_access => return isBuild(current.at(current.data().node_and_token[0])),
            .grouped_expression => current.data().node_and_token[0],
            .call, .call_comma, .call_one, .call_one_comma => blk: {
                if (fallbackOf(current)) |fallback| break :blk fallback;
                const provider = (std_models.Operand{ .receiver = {} }).of(current) orelse return false;
                if (hasArenaName(provider)) return true;
                const kind = std_models.allocatorOf(provider.valueType() orelse return false) orelse return false;
                return kind == .arena or kind == .fixed_buffer;
            },
            else => return false,
        };
        current = current.at(inner);
    }
    return false;
}

/// `gpa` for `stack.get()` with `var stack = std.heap.stackFallback(64, gpa);`.
fn fallbackOf(call: Expr) ?Ast.Node.Index {
    if (!std.mem.eql(u8, std_models.calledName(call) orelse return null, "get")) return null;
    const holder = (std_models.Operand{ .receiver = {} }).of(call) orelse return null;
    if (holder.tag() != .identifier) return null;
    const decl = holder.file.varDeclOf(holder.node) orelse return null;
    const init_call = holder.at(decl.ast.init_node.unwrap() orelse return null);
    const parts = std_models.resultParts(init_call, null) orelse return null;
    for (parts) |part| {
        if (part.into.len == 1 and std.mem.eql(u8, part.into[0], "fallback_allocator")) return @enumFromInt((part.from.of(init_call) orelse return null).node);
    }
    return null;
}

/// The common name of an allocator that is an arena, also of a parameter `arena: Allocator`, whose
/// type does not say it.
fn hasArenaName(expr: Expr) bool {
    const name = lastName(expr) orelse return false;
    for (0..name.len) |start| {
        if (std.ascii.startsWithIgnoreCase(name[start..], "arena")) return true;
    }
    return false;
}

fn isBuild(expr: Expr) bool {
    const declared = expr.declaredType() orelse return false;
    return declared.pointeeOrSelf().isStdPath(&.{"Build"});
}

fn opensHandle(call: Expr, depth: u32) bool {
    if (call.callee()) |callee| {
        if (depth == 0) return false;
        const return_type = call.callReturnType() orelse return false;
        return std_handles.isHandleType(return_type) and returnsOpened(callee.function, depth - 1);
    }
    var buffer: [1]Ast.Node.Index = undefined;
    const full = call.file.tree.fullCall(&buffer, @enumFromInt(call.node)) orelse return false;
    var fn_expr = call.at(full.ast.fn_expr);
    for (0..types.max_depth) |_| {
        if (fn_expr.tag() != .identifier) break;
        fn_expr = fn_expr.aliasInit() orelse return false;
    }
    if (fn_expr.tag() != .field_access) return false;
    const name = lastName(fn_expr) orelse return false;
    for (opening_functions) |path| {
        if (std.mem.eql(u8, path[path.len - 1], name) and fn_expr.isStdPath(path)) return true;
    }
    for (opening_methods) |method| {
        if (!std.mem.eql(u8, method, name)) continue;
        const declared = fn_expr.at(fn_expr.data().node_and_token[0]).declaredType() orelse return true;
        return std_handles.isHandleType(declared);
    }
    return false;
}

/// True when every value that the function returns is a handle that the function opened. A handle
/// of a field or a parameter belongs to something else.
fn returnsOpened(function: Expr, depth: u32) bool {
    const tree = function.file.tree;
    const fn_node: Ast.Node.Index = @enumFromInt(function.node);
    if (tree.nodeTag(fn_node) != .fn_decl) return false;
    var returns: Returns = .{ .function = function, .depth = depth };
    ast_walk.walk(Returns, tree, @intFromEnum(tree.nodeData(fn_node).node_and_node[1]), &returns) catch |err| switch (err) {};
    return returns.opened and !returns.other;
}

const Returns = struct {
    function: Expr,
    depth: u32,
    opened: bool = false,
    other: bool = false,
    stop: bool = false,

    pub fn visit(self: *Returns, tree: *const Ast, node: u32, tag: Ast.Node.Tag) error{}!void {
        if (tag != .@"return") return;
        const value = tree.nodeData(@enumFromInt(node)).opt_node.unwrap() orelse return;
        self.addValue(self.function.at(value), types.max_depth);
    }

    fn addValue(self: *Returns, value: Expr, links: u32) void {
        if (links == 0) {
            self.other = true;
            return;
        }
        switch (value.tag()) {
            .error_value => {},
            .@"try" => self.addValue(value.at(value.data().node), links - 1),
            .@"catch", .@"orelse" => self.addValue(value.at(value.data().node_and_node[0]), links - 1),
            .grouped_expression, .unwrap_optional => self.addValue(value.at(value.data().node_and_token[0]), links - 1),
            .call, .call_comma, .call_one, .call_one_comma => {
                if (opensHandle(value, self.depth)) self.opened = true else self.other = true;
            },
            .identifier => {
                const file = value.file;
                const decl = file.declOf(value.node) orelse {
                    self.other = true;
                    return;
                };
                // The name of a caught error.
                if (decl.kind == .capture) return;
                const init_node = if (file.varDeclOf(value.node)) |local| local.ast.init_node.unwrap() else null;
                self.addValue(value.at(init_node orelse {
                    self.other = true;
                    return;
                }), links - 1);
            },
            else => {
                const operand = carried_values.castOperand(value) orelse {
                    self.other = true;
                    return;
                };
                self.addValue(operand, links - 1);
            },
        }
    }
};

const Source = @import("../source.zig").Source;

fn expectAcquired(comptime call_source: []const u8, expected: ?Acquired) !void {
    const code = "const std = @import(\"std\");\nconst posix = std.posix;\nconst Allocator = std.mem.Allocator;\n" ++
        "const Socket = struct { fd: posix.fd_t, fn handle(self: *const Socket) posix.fd_t { return self.fd; } " ++
        "fn open(p: []const u8) !posix.fd_t { const fd = try posix.open(p, .{}, 0); return fd; } fn again(p: []const u8) !posix.fd_t { return open(p); } };\n" ++
        "const Pool = struct { fn create(_: Pool, _: type) !*u8 { return error.X; } fn openFile(_: Pool) u8 { return 0; } };\n" ++
        "fn f(gpa: Allocator, arena: Allocator, b: *std.Build, s: *Socket, pool: Pool, dir: std.Io.Dir, io: std.Io, x: anytype, list: *std.ArrayList(u8)) !void {\n" ++
        "    var state = std.heap.ArenaAllocator.init(gpa);\n    const temp = state.allocator();\n    use(" ++ call_source ++ ");\n    _ = .{ temp, arena, b, s, pool, dir, io, x, list };\n}\n";
    var source = Source.init(std.testing.allocator, "test.zig", code);
    defer source.deinit();
    const file = try source.semantics();
    const tree = file.tree;
    for (0..tree.nodes.len) |i| {
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, @enumFromInt(i)) orelse continue;
        if (!std.mem.eql(u8, tree.getNodeSource(call.ast.fn_expr), "use")) continue;
        const arena_params = try source.arenaParams();
        std.testing.expectEqual(expected, acquiredBy(file.expr(@intFromEnum(call.ast.params[0])), arena_params)) catch |err| {
            std.debug.print("call: {s}\n", .{call_source});
            return err;
        };
        return;
    }
    return error.TestUnexpectedResult;
}

test "memory is acquired from an allocator of any name, but not from an arena" {
    try expectAcquired("gpa.alloc(u8, 4)", .memory);
    try expectAcquired("gpa.alignedAlloc(u8, .of(u64), 8)", .memory);
    try expectAcquired("std.fmt.allocPrint(gpa, \"\", .{})", .memory);
    try expectAcquired("std.testing.allocator.create(u8)", .memory);
    try expectAcquired("x.allocator.alloc(u8, 4)", .memory);
    try expectAcquired("arena.alloc(u8, 4)", null);
    try expectAcquired("temp.alloc(u8, 4)", null);
    try expectAcquired("state.allocator().alloc(u8, 4)", null);
    try expectAcquired("std.fmt.allocPrint(temp, \"\", .{})", null);
    try expectAcquired("b.allocator.create(u8)", null);
    try expectAcquired("x.arena.alloc(u8, 4)", null);
    try expectAcquired("x.writer.written()", null);
    try expectAcquired("pool.create(u8)", null);
    try expectAcquired("x.create(u8)", null);
}

test "a handle is acquired where it is opened, not where it is read" {
    try expectAcquired("dir.openFile(io, \"a\", .{})", .handle);
    try expectAcquired("std.fs.cwd().openDir(\"a\", .{})", .handle);
    try expectAcquired("x.dir.createFile(io, \"a\", .{})", .handle);
    try expectAcquired("posix.open(\"a\", .{}, 0)", .handle);
    try expectAcquired("Socket.open(\"a\")", .handle);
    try expectAcquired("Socket.again(\"a\")", .handle);
    try expectAcquired("s.handle()", null);
    try expectAcquired("pool.openFile()", null);
    try expectAcquired("std.Io.File.stdout()", null);
    try expectAcquired("std.Io.Dir.cwd()", null);
}

test "a parameter that a caller in the file fills with an arena" {
    const code =
        \\const std = @import("std");
        \\const Allocator = std.mem.Allocator;
        \\const S = struct { fn method(_: S, alloc: Allocator) !void { use(alloc.create(u8)); } };
        \\fn print(alloc: Allocator) !void { use(alloc.create(u8)); }
        \\fn other(alloc: Allocator) !void { use(alloc.create(u8)); }
        \\fn run(gpa: Allocator, s: S) !void {
        \\    var state = std.heap.ArenaAllocator.init(gpa);
        \\    const temp = state.allocator();
        \\    try print(temp);
        \\    try s.method(temp);
        \\    try other(gpa);
        \\}
        \\
    ;
    var source = Source.init(std.testing.allocator, "test.zig", code);
    defer source.deinit();
    const file = try source.semantics();
    var answers: [3]?Acquired = undefined;
    var count: usize = 0;
    for (0..file.tree.nodes.len) |i| {
        var buffer: [1]Ast.Node.Index = undefined;
        const call = file.tree.fullCall(&buffer, @enumFromInt(i)) orelse continue;
        if (!std.mem.eql(u8, file.tree.getNodeSource(call.ast.fn_expr), "use")) continue;
        answers[count] = acquiredBy(file.expr(@intFromEnum(call.ast.params[0])), try source.arenaParams());
        count += 1;
    }
    try std.testing.expectEqualSlices(?Acquired, &.{ null, null, .memory }, answers[0..count]);
}
