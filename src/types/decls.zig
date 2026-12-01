const TypeInfo = @import("type_info.zig").TypeInfo;

/// A root declaration of a source file, as read from the syntax tree.
pub const DeclInfo = struct {
    /// Name of the declaration
    name: []const u8,
    /// Type information
    type_info: TypeInfo,
    /// Whether this is exported (pub)
    is_pub: bool = false,
    /// Whether this is a constant
    is_const: bool = false,
    /// Whether this is a function
    is_fn: bool = false,
    /// AST node index
    ast_node: ?u32 = null,
};
