//! Calls that give the caller something to release. What a call returns is not enough to tell:
//! memory of an arena is released with the arena.

const std = @import("std");
const std_models = @import("std_models.zig");
const types = @import("types.zig");

const Ast = std.zig.Ast;
const Expr = types.Expr;

/// True when the memory of the allocator is released all at once, so that a single allocation
/// needs no `free`: an arena, a fixed buffer, and the allocator of a `std.Build`.
pub fn isReleasedAtOnce(allocator: Expr) bool {
    var current = allocator;
    for (0..types.max_depth) |_| {
        if (hasArenaName(current)) return true;
        const inner: Ast.Node.Index = switch (current.tag()) {
            .identifier => blk: {
                const decl = current.file.varDeclOf(current.node) orelse return false;
                const changes = current.file.changesOf(current.node) orelse return false;
                if (changes.replaced) return false;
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

fn lastName(expr: Expr) ?[]const u8 {
    const tree = expr.file.tree;
    return switch (expr.tag()) {
        .identifier => types.identifierName(tree, tree.nodeMainToken(@enumFromInt(expr.node))),
        .field_access => types.identifierName(tree, expr.data().node_and_token[1]),
        else => null,
    };
}

test "memory of an arena, a fixed buffer and a build is released at once" {
    const Source = @import("../source.zig").Source;
    var source = Source.init(std.testing.allocator, "test.zig",
        \\const std = @import("std");
        \\fn f(gpa: std.mem.Allocator, arena: std.mem.Allocator, b: *std.Build) !void {
        \\    var state: std.heap.ArenaAllocator = .init(gpa);
        \\    const from_state = state.allocator();
        \\    var buffer: [64]u8 = undefined;
        \\    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
        \\    var debug: std.heap.DebugAllocator(.{}) = .init;
        \\    const from_debug = debug.allocator();
        \\    var chosen = state.allocator();
        \\    if (state.queryCapacity() > 9) chosen = gpa;
        \\    use(.{ from_state, state.allocator(), fixed.allocator(), arena, b.allocator, gpa, from_debug, debug.allocator(), chosen });
        \\}
    );
    defer source.deinit();
    const tree = try source.ast();
    const file = try source.semantics();
    const expected = [_]bool{ true, true, true, true, true, false, false, false, false };
    for (0..tree.nodes.len) |i| {
        var buffer: [2]Ast.Node.Index = undefined;
        const init = tree.fullArrayInit(&buffer, @enumFromInt(i)) orelse continue;
        try std.testing.expectEqual(expected.len, init.ast.elements.len);
        for (init.ast.elements, expected) |element, is_released| {
            std.testing.expectEqual(is_released, isReleasedAtOnce(file.expr(@intFromEnum(element)))) catch |err| {
                std.debug.print("{s}\n", .{tree.getNodeSource(element)});
                return err;
            };
        }
        return;
    }
    return error.TestUnexpectedResult;
}
