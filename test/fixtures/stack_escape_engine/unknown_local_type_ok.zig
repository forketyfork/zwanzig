// EXPECT: none
// A local that nothing tells the type of may be a pointer, and `&x.field` then leaves the frame.
const std = @import("std");
const package = @import("package");

fn step(b: *std.Build) *std.Build.Step {
    const artifact = b.addInstallFile(b.path("a"), "b");
    return &artifact.step;
}

const Result = struct { step: *std.Build.Step };

fn stepInResult(b: *std.Build) Result {
    const run = b.addSystemCommand(&.{"sh"});
    return .{ .step = &run.step };
}

fn fieldOfUnknownField(owner: anytype) *u32 {
    const node = owner.node;
    return &node.count;
}

fn elementOfUnknownField(owner: anytype) *u32 {
    const nodes = owner.nodes;
    return &nodes[0];
}

fn fieldOfUnknownElement(owner: anytype) *u32 {
    const node = owner.nodes[0];
    return &node.count;
}

fn handledError() !*u32 {
    const node = package.make() catch |err| {
        std.log.err("{}", .{err});
        return err;
    };
    return &node.count;
}

fn chosen(first: bool) *u32 {
    const node = if (first) package.first() else package.second();
    return &node.count;
}

fn copied() *u32 {
    const node = package.first();
    const same = node;
    return &same.count;
}

fn nestedField() *u32 {
    const node = package.first();
    return &node.position.line;
}

fn typeParameter(comptime T: type, value: T) *u32 {
    const node: T = value;
    return &node.count;
}

fn stored(target: *Result) void {
    const run = package.run();
    target.step = &run.step;
}

const Node = struct { count: u32 };

fn create(comptime T: type) !T {
    return error.Failed;
}

fn pointerTypeArgument() !*u32 {
    const node = try create(*Node);
    return &node.count;
}

fn unknownTypeArgument(comptime T: type) !*u32 {
    const node = try create(T);
    return &node.count;
}
