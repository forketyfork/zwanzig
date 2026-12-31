//! Handles of the operating system: the types of the standard library that hold one, and the
//! functions that close one, under the names of every supported Zig release.

const std = @import("std");
const types = @import("types.zig");

const Ast = std.zig.Ast;
const Expr = types.Expr;

/// `std.fs.File` and `std.fs.Dir` are the names up to 0.15.2, `std.Io.File` and `std.Io.Dir` the
/// ones since 0.16.0.
const handle_types = [_][]const []const u8{
    &.{ "Io", "File" },
    &.{ "Io", "Dir" },
    &.{ "Io", "net", "Stream" },
    &.{ "Io", "net", "Socket" },
    &.{ "fs", "File" },
    &.{ "fs", "Dir" },
    &.{ "net", "Stream" },
    &.{ "posix", "fd_t" },
    &.{ "posix", "socket_t" },
};

/// The fields of these types that hold the descriptor. Closing the descriptor closes the handle.
pub const descriptor_fields = [_][]const u8{ "handle", "fd", "socket" };

/// The functions that close the handle that their first argument is.
const close_functions = [_][]const []const u8{
    &.{ "Io", "File", "close" },
    &.{ "Io", "Dir", "close" },
    &.{ "Io", "net", "Stream", "close" },
    &.{ "Io", "net", "Socket", "close" },
    &.{ "fs", "File", "close" },
    &.{ "fs", "Dir", "close" },
    &.{ "net", "Stream", "close" },
    &.{ "posix", "close" },
    &.{ "posix", "system", "close" },
    &.{ "c", "close" },
    &.{ "os", "linux", "close" },
    &.{ "os", "windows", "CloseHandle" },
};

/// True when the declared type of the value is a handle of the standard library, also behind an
/// optional, an error union or a pointer.
pub fn isHandle(value: Expr) bool {
    return isHandleType(value.valueType() orelse return false);
}

pub fn isHandleType(type_expr: Expr) bool {
    const handle_type = type_expr.payloadType().pointeeOrSelf();
    for (handle_types) |path| {
        if (handle_type.isStdPath(path)) return true;
    }
    return false;
}

/// True when the value is a bare number that names a handle, such as a `posix.fd_t`.
pub fn isDescriptor(value: Expr) bool {
    const declared = value.valueType() orelse return false;
    return declared.isStdPath(&.{ "posix", "fd_t" }) or declared.isStdPath(&.{ "posix", "socket_t" }) or
        declared.shape() == .pointer_free;
}

/// True for a call of a standard library function that closes its first argument, such as
/// `std.posix.close(fd)` or `std.Io.File.close(file, io)`, also through an alias.
pub fn closesFirstArgument(call: Expr) bool {
    var buffer: [1]Ast.Node.Index = undefined;
    const full = call.file.tree.fullCall(&buffer, @enumFromInt(call.node)) orelse return false;
    if (full.ast.params.len == 0) return false;
    var callee = call.at(full.ast.fn_expr);
    for (0..types.max_depth) |_| {
        switch (callee.tag()) {
            .identifier => callee = callee.aliasInit() orelse return false,
            .field_access => {
                const name = callee.file.tree.tokenSlice(callee.data().node_and_token[1]);
                for (close_functions) |path| {
                    // The name is the cheaper test, and most calls fail it.
                    if (std.mem.eql(u8, path[path.len - 1], name) and callee.isStdPath(path)) return true;
                }
                return false;
            },
            else => return false,
        }
    }
    return false;
}

test "handles are recognized by their declared type" {
    try expectHandle("std.fs.File", true);
    try expectHandle("?std.Io.File", true);
    try expectHandle("*std.Io.Dir", true);
    try expectHandle("anyerror!std.Io.net.Stream", true);
    try expectHandle("posix.fd_t", true);
    try expectHandle("std.Io", false);
    try expectHandle("File", false);
    try expectHandle("u32", false);
}

fn expectHandle(comptime type_source: []const u8, expected: bool) !void {
    const code = "const std = @import(\"std\");\nconst posix = std.posix;\nconst File = struct {};\n" ++
        "fn f(value: " ++ type_source ++ ") void {\n    use(value);\n}\n";
    try std.testing.expectEqual(expected, try onUseArgument(code, isHandle));
}

test "a close function is recognized by its path, also through an alias" {
    try expectCloses("std.posix.close(fd)", true);
    try expectCloses("posix.close(fd)", true);
    try expectCloses("closeFd(fd)", true);
    try expectCloses("std.Io.File.close(fd, io)", true);
    try expectCloses("std.os.windows.CloseHandle(fd)", true);
    try expectCloses("other.close(fd)", false);
    try expectCloses("fd.close(io)", false);
    try expectCloses("close(fd)", false);
}

fn expectCloses(comptime call_source: []const u8, expected: bool) !void {
    const code = "const std = @import(\"std\");\nconst posix = std.posix;\nconst closeFd = posix.close;\n" ++
        "const other = struct {};\nfn close(_: anytype) void {}\n" ++
        "fn f(fd: anytype, io: anytype) void {\n    use(" ++ call_source ++ ");\n}\n";
    try std.testing.expectEqual(expected, try onUseArgument(code, closesFirstArgument));
}

/// The answer for the argument of the call `use(...)` in `code`.
fn onUseArgument(code: [:0]const u8, question: *const fn (Expr) bool) !bool {
    const Source = @import("../source.zig").Source;
    var source = Source.init(std.testing.allocator, "test.zig", code);
    defer source.deinit();
    const file = try source.semantics();
    const tree = file.tree;
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @enumFromInt(i);
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse continue;
        if (!std.mem.eql(u8, tree.getNodeSource(call.ast.fn_expr), "use")) continue;
        return question(file.expr(@intFromEnum(call.ast.params[0])));
    }
    return error.TestUnexpectedResult;
}
