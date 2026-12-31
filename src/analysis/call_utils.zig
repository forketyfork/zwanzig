const std = @import("std");
const call_resolver = @import("call_resolver.zig");

pub const CallInfo = call_resolver.CallInfo;
pub const ProjectTypeResolver = call_resolver.ProjectTypeResolver;
pub const ResolvedType = call_resolver.ResolvedType;

pub fn isCallNode(tag: std.zig.Ast.Node.Tag) bool {
    return call_resolver.isCallNode(tag);
}

pub fn resolveCall(
    tree: *const std.zig.Ast,
    call_node: u32,
    fqn_buffer: *[256]u8,
) ?CallInfo {
    return call_resolver.resolveCall(tree, call_node, fqn_buffer);
}

pub fn callParam(tree: *const std.zig.Ast, call_node: u32, index: usize) ?u32 {
    return call_resolver.callParam(tree, call_node, index);
}
