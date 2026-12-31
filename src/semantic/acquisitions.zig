//! Calls that give the caller something to release: new memory of an allocator, or an open handle.
//! What a call returns is not enough to tell: a getter returns a descriptor that something else
//! owns, and memory of an arena is released with the arena.

const std = @import("std");
const allocator_utils = @import("../analysis/allocator_utils.zig");
const ast_walk = @import("../ast_walk.zig");
const argument_use = @import("argument_use.zig");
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

/// System calls that give a descriptor, also as a number that can be an error code.
const opening_calls = [_][]const u8{
    "accept", "accept4", "dup",    "epoll_create1", "eventfd", "inotify_init1",  "memfd_create", "open",
    "open64", "openZ",   "openat", "openatZ",       "socket",  "timerfd_create",
};

/// Methods of a directory that open a file or a directory. The first ones also count when the type
/// of the receiver is not known, because no other type of the standard library has them.
const opening_methods = [_][]const u8{ "createFile", "openDir", "openFile", "openIterableDir" };
const opening_methods_of_dir = [_][]const u8{ "createDirPathOpen", "makeOpenPath" };

/// The parameters that a call in the file fills with an arena. A function whose parameter is
/// declared as `alloc: Allocator` cannot know it, but its callers in the same file do.
pub const ArenaParams = struct {
    /// The name tokens of the parameters.
    tokens: std.AutoHashMapUnmanaged(Ast.TokenIndex, void) = .empty,

    pub fn init(allocator: std.mem.Allocator, file: *const types.File) std.mem.Allocator.Error!ArenaParams {
        var self: ArenaParams = .{};
        errdefer self.deinit(allocator);
        // A function can pass the arena on to the next one, so each round finds one more level.
        for (0..max_call_depth) |_| {
            const known = self.tokens.count();
            try self.addCalls(allocator, file);
            if (self.tokens.count() == known) break;
        }
        return self;
    }

    fn addCalls(self: *ArenaParams, allocator: std.mem.Allocator, file: *const types.File) std.mem.Allocator.Error!void {
        const tree = file.tree;
        for (0..tree.nodes.len) |i| {
            var buffer: [1]Ast.Node.Index = undefined;
            const full = tree.fullCall(&buffer, @enumFromInt(i)) orelse continue;
            for (full.ast.params, 0..) |param, index| {
                switch (tree.nodeTag(param)) {
                    .identifier, .field_access, .call, .call_comma, .call_one, .call_one_comma => {},
                    else => continue,
                }
                const argument = file.expr(@intFromEnum(param));
                if (!self.contains(argument) and !isArena(argument)) continue;
                const callee = file.expr(@intCast(i)).callee() orelse continue;
                if (!callee.function.file.isSameFile(file)) continue;
                const position = index + @intFromBool(callee.receiver != null);
                const token = parameterToken(callee.function, position) orelse continue;
                try self.tokens.put(allocator, token, {});
            }
        }
    }

    fn parameterToken(function: Expr, position: usize) ?Ast.TokenIndex {
        const tree = function.file.tree;
        var buffer: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, @enumFromInt(function.node)) orelse return null;
        var params = proto.iterate(tree);
        var index: usize = 0;
        while (params.next()) |param| : (index += 1) {
            if (index == position) return param.name_token;
        }
        return null;
    }

    pub fn deinit(self: *ArenaParams, allocator: std.mem.Allocator) void {
        self.tokens.deinit(allocator);
    }

    /// True when `allocator` is a parameter of a function that a call in the file gives an arena.
    pub fn contains(self: *const ArenaParams, allocator: Expr) bool {
        if (self.tokens.count() == 0 or allocator.tag() != .identifier) return false;
        const decl = allocator.file.declOf(allocator.node) orelse return false;
        return decl.kind == .param and self.tokens.contains(decl.name_token);
    }
};

/// How many functions of the analyzed files are followed from the call.
const max_call_depth = 3;

/// What the caller of `call` has to release, or null when it is nothing or not known.
/// `arena_params` are those of the file of the call.
pub fn acquiredBy(call: Expr, arena_params: *const ArenaParams) ?Acquired {
    if (allocatorOfCall(call)) |allocator| {
        const expr = allocator orelse return .memory;
        return switch (releaseOf(expr, types.max_depth)) {
            .each => if (arena_params.contains(expr)) null else .memory,
            .at_once, .unknown => null,
        };
    }
    var functions: u32 = max_functions;
    return if (opensHandle(call, max_call_depth, &functions)) .handle else null;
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
    if (expr.declaredType()) |declared| {
        if (declared.isStdAllocator()) return true;
        // A type of the analyzed files is known to be something else.
        if (declared.pointeeOrSelf().container() != null) return false;
    }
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

/// How the memory of an allocator is given back.
const Release = enum {
    /// Each allocation needs its own `free`.
    each,
    /// All at once: an arena, a fixed buffer, and the allocator of a `std.Build`.
    at_once,
    /// The allocator comes from code that does not tell which one it is.
    unknown,

    /// The answer for a value that is one of two.
    fn join(self: Release, other: Release) Release {
        if (self == .each and other == .each) return .each;
        return if (self == other) self else .unknown;
    }
};

fn isArena(allocator: Expr) bool {
    return releaseOf(allocator, types.max_depth) == .at_once;
}

/// A parameter and a field are expected to be a general allocator: a function that knows only
/// `gpa: Allocator` has to free what it allocates.
fn releaseOf(allocator: Expr, depth: u32) Release {
    if (depth == 0) return .unknown;
    if (hasArenaName(allocator)) return .at_once;
    const tree = allocator.file.tree;
    const node: Ast.Node.Index = @enumFromInt(allocator.node);
    switch (allocator.tag()) {
        .grouped_expression => return releaseOf(allocator.at(allocator.data().node_and_token[0]), depth - 1),
        .identifier => {
            const variable = allocator.file.varDeclOf(allocator.node) orelse return .each;
            const value = allocator.at(variable.ast.init_node.unwrap() orelse return .each);
            const is_local = (allocator.file.declOf(allocator.node) orelse return .each).kind == .local_var;
            // `var a: Allocator = undefined;` gets its value later.
            if (is_local and value.tag() == .identifier and std.mem.eql(u8, lastName(value) orelse "", "undefined")) return .unknown;
            return releaseOf(value, depth - 1);
        },
        .field_access => {
            const holder = allocator.at(allocator.data().node_and_token[0]);
            if (isBuild(holder)) return .at_once;
            const value = fieldOfLiteral(holder, lastName(allocator) orelse return .each) orelse return .each;
            return releaseOf(value, depth - 1);
        },
        .@"if", .if_simple => {
            const full = tree.fullIf(node) orelse return .unknown;
            const other = full.ast.else_expr.unwrap() orelse return .unknown;
            return releaseOf(allocator.at(full.ast.then_expr), depth - 1).join(releaseOf(allocator.at(other), depth - 1));
        },
        .@"orelse" => {
            const value, const other = allocator.data().node_and_node;
            return releaseOf(allocator.at(value), depth - 1).join(releaseOf(allocator.at(other), depth - 1));
        },
        .call, .call_comma, .call_one, .call_one_comma => {
            if (fallbackOf(allocator)) |fallback| return releaseOf(allocator.at(fallback), depth - 1);
            if (allocator.callee()) |callee| return releaseOfResult(callee.function, depth - 1);
            const provider = (std_models.Operand{ .receiver = {} }).of(allocator) orelse return .unknown;
            if (hasArenaName(provider)) return .at_once;
            return switch (std_models.allocatorOf(provider.valueType() orelse return .unknown) orelse return .unknown) {
                .arena, .fixed_buffer => .at_once,
                .buffer_first, .stack_fallback => .unknown,
                .other => .each,
            };
        },
        else => return .unknown,
    }
}

/// The value of the field `name` in the literal that the variable `holder` is initialized with.
fn fieldOfLiteral(holder: Expr, name: []const u8) ?Expr {
    if (holder.tag() != .identifier) return null;
    const variable = holder.file.varDeclOf(holder.node) orelse return null;
    const tree = holder.file.tree;
    var buffer: [2]Ast.Node.Index = undefined;
    const literal = tree.fullStructInit(&buffer, variable.ast.init_node.unwrap() orelse return null) orelse return null;
    for (literal.ast.fields) |field| {
        const token = types.structInitFieldNameToken(tree, @intFromEnum(field)) orelse continue;
        if (std.mem.eql(u8, types.identifierName(tree, token) orelse continue, name)) return holder.at(field);
    }
    return null;
}

/// The allocator that a function of the analyzed files returns, as `fn allocator(self: *App)`.
fn releaseOfResult(function: Expr, depth: u32) Release {
    const tree = function.file.tree;
    const fn_node: Ast.Node.Index = @enumFromInt(function.node);
    if (tree.nodeTag(fn_node) != .fn_decl) return .unknown;
    var results: Results = .{ .function = function, .depth = depth };
    ast_walk.walk(Results, tree, @intFromEnum(tree.nodeData(fn_node).node_and_node[1]), &results) catch |err| switch (err) {};
    return results.release orelse .unknown;
}

const Results = struct {
    function: Expr,
    depth: u32,
    release: ?Release = null,
    stop: bool = false,

    pub fn visit(self: *Results, tree: *const Ast, node: u32, tag: Ast.Node.Tag) error{}!void {
        if (tag != .@"return") return;
        const value = tree.nodeData(@enumFromInt(node)).opt_node.unwrap() orelse return;
        const release = releaseOf(self.function.at(value), self.depth);
        self.release = if (self.release) |known| known.join(release) else release;
    }
};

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

/// A `*std.Build`, also `step.owner` of a `*std.Build.Step` and a constant that holds one.
fn isBuild(expr: Expr) bool {
    var current = expr;
    for (0..types.max_depth) |_| {
        if (current.declaredType()) |declared| return declared.pointeeOrSelf().isStdPath(&.{"Build"});
        switch (current.tag()) {
            .identifier => current = current.aliasInit() orelse return false,
            .field_access => {
                const holder = current.at(current.data().node_and_token[0]).declaredType() orelse return false;
                return std.mem.eql(u8, lastName(current) orelse "", "owner") and holder.pointeeOrSelf().isStdPath(&.{ "Build", "Step" });
            },
            else => return false,
        }
    }
    return false;
}

/// Bounds the functions that one question looks into.
const max_functions = 32;

fn opensHandle(call: Expr, depth: u32, functions: *u32) bool {
    if (call.callee()) |callee| {
        if (depth == 0 or functions.* == 0) return false;
        const return_type = call.callReturnType() orelse return false;
        if (!std_handles.isHandleType(return_type)) return false;
        functions.* -= 1;
        return returnsOpened(callee.function, depth - 1, functions);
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
    const receiver_type = fn_expr.at(fn_expr.data().node_and_token[0]).declaredType();
    if (isOneOf(name, &opening_methods)) return if (receiver_type) |declared| std_handles.isHandleType(declared) else true;
    if (isOneOf(name, &opening_methods_of_dir)) return if (receiver_type) |declared| std_handles.isHandleType(declared) else false;
    return false;
}

fn isOneOf(name: []const u8, names: []const []const u8) bool {
    for (names) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

/// True when the function opens a handle and returns no handle of a field, a parameter or a
/// container-level variable, which belongs to something else.
fn returnsOpened(function: Expr, depth: u32, functions: *u32) bool {
    const tree = function.file.tree;
    const fn_node: Ast.Node.Index = @enumFromInt(function.node);
    if (tree.nodeTag(fn_node) != .fn_decl) return false;
    var body: OpeningBody = .{ .function = function, .depth = depth, .functions = functions };
    ast_walk.walk(OpeningBody, tree, @intFromEnum(tree.nodeData(fn_node).node_and_node[1]), &body) catch |err| switch (err) {};
    return body.opens and !body.returns_borrowed;
}

const OpeningBody = struct {
    function: Expr,
    depth: u32,
    functions: *u32,
    opens: bool = false,
    returns_borrowed: bool = false,
    stop: bool = false,

    pub fn visit(self: *OpeningBody, tree: *const Ast, node: u32, tag: Ast.Node.Tag) error{}!void {
        const expr = self.function.at(@as(Ast.Node.Index, @enumFromInt(node)));
        switch (tag) {
            .call, .call_comma, .call_one, .call_one_comma => {
                if (self.opens) return;
                const is_system_open = isOneOf(std_models.calledName(expr) orelse "", &opening_calls) and argument_use.isSystemCall(expr);
                if (is_system_open or opensHandle(expr, self.depth, self.functions)) self.opens = true;
            },
            .@"return" => {
                const value = tree.nodeData(@enumFromInt(node)).opt_node.unwrap() orelse return;
                if (isBorrowed(self.function.at(value), types.max_depth)) {
                    self.returns_borrowed = true;
                    self.stop = true;
                }
            },
            else => {},
        }
    }
};

/// True for a value that is read from a parameter, a field behind one, or a variable of a
/// container.
fn isBorrowed(value: Expr, depth: u32) bool {
    if (depth == 0) return false;
    const tree = value.file.tree;
    const node: Ast.Node.Index = @enumFromInt(value.node);
    switch (value.tag()) {
        .@"try" => return isBorrowed(value.at(value.data().node), depth - 1),
        .@"catch", .@"orelse" => return isBorrowed(value.at(value.data().node_and_node[0]), depth - 1),
        .grouped_expression, .unwrap_optional => return isBorrowed(value.at(value.data().node_and_token[0]), depth - 1),
        .@"if", .if_simple => {
            const full = tree.fullIf(node) orelse return false;
            if (isBorrowed(value.at(full.ast.then_expr), depth - 1)) return true;
            return isBorrowed(value.at(full.ast.else_expr.unwrap() orelse return false), depth - 1);
        },
        .@"switch", .switch_comma => {
            for (tree.switchFull(node).ast.cases) |case_node| {
                const case = tree.fullSwitchCase(case_node) orelse continue;
                if (isBorrowed(value.at(case.ast.target_expr), depth - 1)) return true;
            }
            return false;
        },
        .identifier, .field_access, .array_access, .deref => {
            const root = types.storageRoot(tree, value.node) orelse return false;
            const decl = value.file.declOf(root) orelse return false;
            switch (decl.kind) {
                .param, .container_var => return true,
                .capture, .container_fn => return false,
                .local_var => {
                    if (value.tag() != .identifier) return false;
                    const variable = value.file.varDeclOf(value.node) orelse return false;
                    return isBorrowed(value.at(variable.ast.init_node.unwrap() orelse return false), depth - 1);
                },
            }
        },
        else => {
            if (carried_values.castOperand(value)) |operand| return isBorrowed(operand, depth - 1);
            var buffer: [2]Ast.Node.Index = undefined;
            const literal = tree.fullStructInit(&buffer, node) orelse return false;
            for (literal.ast.fields) |field| {
                const name_token = types.structInitFieldNameToken(tree, @intFromEnum(field)) orelse continue;
                if (!isOneOf(tree.tokenSlice(name_token), &std_handles.descriptor_fields)) continue;
                return isBorrowed(value.at(field), depth - 1);
            }
            return false;
        },
    }
}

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
