const graph = @import("../graph.zig");
const Source = @import("../../source.zig").Source;
const TypeContext = @import("../../type_context.zig").TypeContext;
const IrNode = graph.IrNode;

/// Annotate an IR node with type information if available.
/// Returns the node (possibly enriched with type info).
pub fn annotateWithType(type_context: ?*TypeContext, node: IrNode, source: *Source, ast_node: u32) IrNode {
    if (type_context) |ctx| {
        return if (ctx.getNodeType(ast_node)) |type_info| node.withType(type_info) else node;
    }

    const decl_index = source.declIndex() orelse return node;
    for (0..decl_index.getDeclCount()) |i| {
        const decl = decl_index.getDecl(i) orelse continue;
        if (decl.ast_node == ast_node) return node.withType(decl.type_info);
    }
    return node;
}
