// The body of the called function tells which argument the result points into.
const std = @import("std");
const Ast = std.zig.Ast;

const Holder = struct {
    items: []u8,
    buf: [4]u8,

    fn all(self: *Holder) []u8 {
        return self.items;
    }

    fn inlineBytes(self: *Holder) []u8 {
        return self.buf[0..];
    }

    fn wrap(items: []u8) Holder {
        return .{ .items = items, .buf = undefined };
    }
};

fn afterOtherStatements(buf: []u8, short: bool) []u8 {
    @memset(buf, 0);
    if (short) {
        const head = buf[0..1];
        return head;
    }
    return buf;
}

fn printInto(buf: []u8, n: u32) ![]u8 {
    return std.fmt.bufPrint(buf, "{d}", .{n});
}

fn helperWithStatements() []u8 {
    var buf: [4]u8 = undefined;
    return afterOtherStatements(&buf, true);
}

fn helperOverStdView(n: u32) ![]u8 {
    var buf: [16]u8 = undefined;
    const text = try printInto(&buf, n);
    return text;
}

fn fieldThroughMethod() []u8 {
    var buf: [4]u8 = undefined;
    var holder: Holder = .{ .items = &buf, .buf = undefined };
    return holder.all();
}

fn storageOfReceiver(gpa: std.mem.Allocator) ![]u8 {
    var holder: Holder = .{ .items = try gpa.alloc(u8, 4), .buf = undefined };
    return holder.inlineBytes();
}

fn structThatHoldsArgument() Holder {
    var buf: [4]u8 = undefined;
    return Holder.wrap(&buf);
}

fn conditional(fallback: ?*u8, c: bool) *u8 {
    var x: u8 = 1;
    if (c) return if (fallback) |p| p else &x;
    return fallback orelse &x;
}

fn copyOfPointers(gpa: std.mem.Allocator) ![][]u8 {
    var buf: [4]u8 = undefined;
    const copy = try gpa.dupe([]u8, &.{&buf});
    return copy;
}

fn childNodes(tree: *const Ast, node: Ast.Node.Index) ?[]const Ast.Node.Index {
    var buf: [2]Ast.Node.Index = undefined;
    const container = tree.fullContainerDecl(&buf, node) orelse return null;
    return container.ast.members;
}

const Pair = struct { first: []u8, second: []u8 };

fn pairOf(a: []u8, b: []u8) Pair {
    return .{ .first = a, .second = b };
}

fn fieldOfResult(heap: []u8) []u8 {
    var buf: [4]u8 = undefined;
    const pair = pairOf(heap, &buf);
    return pair.second;
}

fn wholeResult(heap: []u8) Pair {
    var buf: [4]u8 = undefined;
    const pair = pairOf(heap, &buf);
    return pair;
}

// EXPECT: line=37 rule=stack-escape-engine severity=error
// EXPECT: line=43 rule=stack-escape-engine severity=error
// EXPECT: line=49 rule=stack-escape-engine severity=error
// EXPECT: line=54 rule=stack-escape-engine severity=error
// EXPECT: line=59 rule=stack-escape-engine severity=error
// EXPECT: line=64 rule=stack-escape-engine severity=error
// EXPECT: line=65 rule=stack-escape-engine severity=error
// EXPECT: line=71 rule=stack-escape-engine severity=error
// EXPECT: line=77 rule=stack-escape-engine severity=error
// EXPECT: line=89 rule=stack-escape-engine severity=error
// EXPECT: line=95 rule=stack-escape-engine severity=error
