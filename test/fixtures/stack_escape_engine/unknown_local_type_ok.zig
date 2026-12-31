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

fn fallible() anyerror!*Node {
    return error.Failed;
}

fn fallibleSlice() error{Failed}![]u32 {
    return error.Failed;
}

const MaybeNode = ?*Node;
const FallibleNode = anyerror!*Node;

fn maybe() MaybeNode {
    return null;
}

fn fallibleAlias() FallibleNode {
    return error.Failed;
}

fn pointerOrDefault(default: *Node) *u32 {
    const node = fallible() catch default;
    return &node.count;
}

fn sliceOrDefault(default: []u32) *u32 {
    const items = (fallibleSlice() catch default);
    return &items[0];
}

fn optionalOrDefault(default: *Node) *u32 {
    const node = maybe() orelse default;
    return &node.count;
}

fn aliasedErrorUnion() !*u32 {
    const node = try fallibleAlias();
    return &node.count;
}

fn loadedFromUnknown(source: anytype) *u32 {
    const node = source.*;
    return &node.count;
}

fn loadedFromMap(map: *std.StringHashMap(*Node)) *u32 {
    const node = map.getPtr("a").?.*;
    return &node.count;
}

fn typeOfValue(value: anytype) *u32 {
    const node: @TypeOf(value) = value;
    return &node.count;
}

fn typeOfOtherPackage() *u32 {
    const node: package.NodePointer = package.first();
    return &node.count;
}

fn computedType(comptime T: type) *u32 {
    const node: std.meta.Child(T) = package.first();
    return &node.count;
}

fn Box(comptime T: type) type {
    return struct {
        p: *T,
        value: T,

        const Self = @This();
        const Elem = T;

        fn loaded(self: *Self) *u32 {
            const node = self.p.*;
            return &node.count;
        }

        fn aliased(self: *Self) *u32 {
            const node: Elem = self.value;
            return &node.count;
        }

        fn other(comptime U: type) T {
            _ = U;
            return undefined;
        }
    };
}

fn parameterOfOuterType() *u32 {
    const node = Box(*Node).other(Node);
    return &node.count;
}

const Sections = struct { buf: [2]Node, len: usize };
const Module = struct { sections: ?(error{Failed}!Sections) };

fn arrayBehindPointer(module: *Module) ![]Node {
    const sections = &(module.sections.? catch |err| return err);
    return sections.buf[0..sections.len];
}
