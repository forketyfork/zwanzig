// EXPECT: none
// A call that only reads the local, or returns something else, does not make it escape.
const std = @import("std");
const Ast = std.zig.Ast;

const List = struct {
    items: []u8,
    count: usize = 0,

    fn all(self: *List) []u8 {
        return self.items;
    }

    fn total(self: *const List) usize {
        return self.count;
    }
};

fn encode(salt: []const u8, out: []u8) []u8 {
    @memcpy(out[0..salt.len], salt);
    return out[0..salt.len];
}

fn copiesSalt(out: []u8) []u8 {
    var salt: [4]u8 = undefined;
    std.crypto.random.bytes(&salt);
    return encode(&salt, out);
}

fn heapFieldOfLocal(gpa: std.mem.Allocator) ![]u8 {
    var list: List = .{ .items = try gpa.alloc(u8, 4) };
    return list.all();
}

fn heapFieldThroughPointer(gpa: std.mem.Allocator) ![]u8 {
    var list: List = .{ .items = try gpa.alloc(u8, 4) };
    const pointer = &list;
    return pointer.all();
}

fn scalarOfLocal() usize {
    var buf: [4]u8 = undefined;
    var list: List = .{ .items = &buf };
    return list.total();
}

fn unknownFunction(out: []u8) []u8 {
    var salt: [4]u8 = undefined;
    return @import("codec.zig").encode(&salt, out);
}

fn copyOfHeapPointers(gpa: std.mem.Allocator) ![][]u8 {
    var parts = [_][]u8{try gpa.alloc(u8, 1)};
    return gpa.dupe([]u8, &parts);
}

fn copyLength(gpa: std.mem.Allocator) !usize {
    var buf: [4]u8 = undefined;
    const copy = try gpa.dupe([]u8, &.{&buf});
    defer gpa.free(copy);
    return copy.len;
}

fn calledFunction(tree: *const Ast, node: Ast.Node.Index) ?Ast.Node.Index {
    var buf: [1]Ast.Node.Index = undefined;
    const call = tree.fullCall(&buf, node) orelse return null;
    return call.ast.fn_expr;
}

fn firstArgument(tree: *const Ast, node: Ast.Node.Index) ?Ast.Node.Index {
    var buf: [1]Ast.Node.Index = undefined;
    const call = tree.fullCall(&buf, node) orelse return null;
    if (call.ast.params.len == 0) return null;
    return call.ast.params[0];
}

const Request = struct {
    failure: ?anyerror = null,
    name: []const u8 = "",

    fn respond(self: *Request, head: []const u8) Response {
        const response: Response = .{ .request = self, .head = head };
        return response;
    }
};

const Response = struct {
    request: *Request,
    head: []const u8,

    fn requestName(self: *const Response) []const u8 {
        return self.request.name;
    }
};

const Options = struct { out: []u8, seed: []const u8 };

fn outputOf(options: Options) []u8 {
    return options.out;
}

fn otherFieldOfResult(head: []const u8) []const u8 {
    var request: Request = .{};
    const response = request.respond(head);
    return response.head;
}

fn otherFieldOfResultDirectly(head: []const u8) []const u8 {
    var request: Request = .{};
    return request.respond(head).head;
}

fn fieldBehindSecondPointer(head: []const u8) []const u8 {
    var request: Request = .{};
    const response = request.respond(head);
    return response.requestName();
}

fn otherFieldOfArgument(out: []u8) []u8 {
    var seed: [4]u8 = undefined;
    return outputOf(.{ .out = out, .seed = &seed });
}
