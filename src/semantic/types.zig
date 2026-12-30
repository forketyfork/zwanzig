//! Declared types, read from the syntax tree: the type of a local, a parameter, a field, a call
//! result or an element, and what kind of type a type expression denotes.
//!
//! A type is represented by the expression that spells it, together with the file that the
//! expression is written in. An answer that the declarations do not give is null, and a caller
//! must treat null as "unknown", never as "no".

const std = @import("std");
const bindings_mod = @import("../bindings.zig");
const control_flow = @import("../analysis/control_flow.zig");
const type_exprs = @import("../analysis/type_exprs.zig");
const views = @import("views.zig");
const project_mod = @import("project.zig");

const Ast = std.zig.Ast;
const Bindings = bindings_mod.Bindings;
const Decl = bindings_mod.Decl;

/// Bounds the chain of declarations that one answer follows, which also ends alias cycles.
pub const max_depth: u32 = 8;

/// The syntax tree of a file with its name bindings: all that the type questions need.
pub const File = struct {
    tree: *const Ast,
    bindings: *const Bindings,
    /// The `comptime` expressions and blocks of the file.
    comptime_ranges: []const TokenRange,
    /// Null when the file is analyzed on its own: then its imports have no known declarations.
    location: ?project_mod.Location,

    const TokenRange = struct { first: Ast.TokenIndex, last: Ast.TokenIndex };

    pub fn init(
        allocator: std.mem.Allocator,
        tree: *const Ast,
        bindings: *const Bindings,
        location: ?project_mod.Location,
    ) std.mem.Allocator.Error!File {
        var ranges: std.ArrayList(TokenRange) = .empty;
        errdefer ranges.deinit(allocator);
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            if (tag != .@"comptime") continue;
            const node: Ast.Node.Index = @enumFromInt(i);
            try ranges.append(allocator, .{ .first = tree.firstToken(node), .last = tree.lastToken(node) });
        }
        return .{
            .tree = tree,
            .bindings = bindings,
            .comptime_ranges = try ranges.toOwnedSlice(allocator),
            .location = location,
        };
    }

    pub fn deinit(self: *File, allocator: std.mem.Allocator) void {
        allocator.free(self.comptime_ranges);
    }

    /// True when both are the same source file. A file that is reached again through the imports
    /// of another one has a second `File`.
    pub fn isSameFile(self: *const File, other: *const File) bool {
        if (self == other) return true;
        const location = self.location orelse return false;
        return location.eql(other.location orelse return false);
    }

    pub fn expr(self: *const File, node: u32) Expr {
        return .{ .file = self, .node = node };
    }

    /// The declaration that an identifier expression refers to.
    pub fn declOf(self: *const File, ident_node: u32) ?Decl {
        return self.bindings.decl(self.bindings.resolve(ident_node) orelse return null);
    }

    /// The `const` or `var`, of a container or of a function, that an identifier refers to.
    pub fn varDeclOf(self: *const File, ident_node: u32) ?Ast.full.VarDecl {
        const decl = self.declOf(ident_node) orelse return null;
        return switch (decl.kind) {
            .container_var, .local_var => self.tree.fullVarDecl(@enumFromInt(decl.node)),
            .container_fn, .param, .capture => null,
        };
    }

    /// The `const` or `var` of a container that an identifier refers to.
    pub fn containerVarOf(self: *const File, ident_node: u32) ?Ast.full.VarDecl {
        const decl = self.declOf(ident_node) orelse return null;
        if (decl.kind != .container_var) return null;
        return self.tree.fullVarDecl(@enumFromInt(decl.node));
    }

    /// True when an identifier refers to a `const` or `var` that the function `fn_node` declares
    /// itself. A local that a nested function captures from the function around it does not
    /// count: only comptime-known values can be captured, and these have static storage.
    pub fn isLocalOf(self: *const File, ident_node: u32, fn_node: u32) bool {
        const decl = self.declOf(ident_node) orelse return false;
        return decl.kind == .local_var and self.bindings.enclosingFunction(decl.scope) == fn_node;
    }

    pub fn paramOf(self: *const File, ident_node: u32) ?Ast.full.FnProto.Param {
        const decl = self.declOf(ident_node) orelse return null;
        if (decl.kind != .param) return null;
        var buffer: [1]Ast.Node.Index = undefined;
        const proto = self.tree.fullFnProto(&buffer, @enumFromInt(decl.node)) orelse return null;
        var params = proto.iterate(self.tree);
        while (params.next()) |param| {
            if (param.name_token == decl.name_token) return param;
        }
        return null;
    }

    /// The prototype of the function that an identifier refers to.
    pub fn fnProtoOf(self: *const File, ident_node: u32, buffer: *[1]Ast.Node.Index) ?Ast.full.FnProto {
        const decl = self.declOf(ident_node) orelse return null;
        if (decl.kind != .container_fn) return null;
        return self.tree.fullFnProto(buffer, @enumFromInt(decl.node));
    }

    pub fn isConst(self: *const File, decl: Ast.full.VarDecl) bool {
        return self.tree.tokenTag(decl.ast.mut_token) == .keyword_const;
    }

    /// The innermost container declaration that holds `node`.
    fn enclosingContainer(self: *const File, node: u32) Container {
        const tree = self.tree;
        const first = tree.firstToken(@enumFromInt(node));
        var best: u32 = 0;
        var best_span: u32 = std.math.maxInt(u32);
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            if (i == 0 or !isContainerTag(tag)) continue;
            const start = tree.firstToken(@enumFromInt(i));
            const end = tree.lastToken(@enumFromInt(i));
            if (first < start or first > end) continue;
            if (end - start < best_span) {
                best = @intCast(i);
                best_span = end - start;
            }
        }
        return .{ .file = self, .node = best };
    }
};

/// A struct, union, enum or opaque declaration, or the struct that a file is.
pub const Container = struct {
    file: *const File,
    /// 0 for the file.
    node: u32,

    pub fn eql(self: Container, other: Container) bool {
        return self.node == other.node and self.file.isSameFile(other.file);
    }

    pub fn isUnion(self: Container) bool {
        if (self.node == 0) return false;
        const tree = self.file.tree;
        return tree.tokenTag(tree.nodeMainToken(@enumFromInt(self.node))) == .keyword_union;
    }

    pub fn members(self: Container, buffer: *[2]Ast.Node.Index) []const Ast.Node.Index {
        if (self.node == 0) return self.file.tree.rootDecls();
        const container = self.file.tree.fullContainerDecl(buffer, @enumFromInt(self.node)) orelse return &.{};
        return container.ast.members;
    }

    pub fn fieldType(self: Container, name: []const u8) ?Expr {
        const tree = self.file.tree;
        var buffer: [2]Ast.Node.Index = undefined;
        for (self.members(&buffer)) |member| {
            const field = tree.fullContainerField(member) orelse continue;
            const field_name = identifierName(tree, field.ast.main_token) orelse continue;
            if (!std.mem.eql(u8, field_name, name)) continue;
            return self.file.expr(@intFromEnum(field.ast.type_expr.unwrap() orelse return null));
        }
        return null;
    }

    /// The `const` or `var` named `name` that the container declares.
    pub fn varDecl(self: Container, name: []const u8) ?Ast.full.VarDecl {
        const tree = self.file.tree;
        var buffer: [2]Ast.Node.Index = undefined;
        for (self.members(&buffer)) |member| {
            const full = tree.fullVarDecl(member) orelse continue;
            const decl_name = identifierName(tree, full.ast.mut_token + 1) orelse continue;
            if (std.mem.eql(u8, decl_name, name)) return full;
        }
        return null;
    }

    /// The value of the member `const name = value;`, which is what a type alias names.
    pub fn aliasInit(self: Container, name: []const u8) ?Expr {
        const decl = self.varDecl(name) orelse return null;
        return aliasInitOf(self.file, decl);
    }

    /// The function named `name` that the container declares.
    pub fn function(self: Container, name: []const u8) ?Expr {
        const tree = self.file.tree;
        var buffer: [2]Ast.Node.Index = undefined;
        for (self.members(&buffer)) |member| {
            if (tree.nodeTag(member) != .fn_decl) continue;
            var proto_buffer: [1]Ast.Node.Index = undefined;
            const proto = tree.fullFnProto(&proto_buffer, member) orelse continue;
            const fn_name = identifierName(tree, proto.name_token orelse continue) orelse continue;
            if (std.mem.eql(u8, fn_name, name)) return self.file.expr(@intFromEnum(member));
        }
        return null;
    }

    /// The declared return type of the function `name` of the container.
    fn fnReturnType(self: Container, name: []const u8) ?Expr {
        return returnTypeOf(self.function(name) orelse return null);
    }
};

/// The function that a call runs.
pub const Callee = struct {
    /// The declaration of the function, or its prototype when it has no body.
    function: Expr,
    /// The value before the dot of a method call, which is the first argument.
    receiver: ?Expr,

    pub fn isReceiver(self: Callee, param_index: u32) bool {
        return self.receiver != null and param_index == 0;
    }

    /// The expression that `call`, a call of this function, gives for a declared parameter.
    pub fn argument(self: Callee, call: Expr, param_index: u32) ?Expr {
        if (self.isReceiver(param_index)) return self.receiver;
        var buffer: [1]Ast.Node.Index = undefined;
        const full = call.file.tree.fullCall(&buffer, @enumFromInt(call.node)) orelse return null;
        const index = if (self.receiver != null) param_index - 1 else param_index;
        return if (index < full.ast.params.len) call.at(full.ast.params[index]) else null;
    }
};

pub const Shape = enum {
    pointer,
    slice,
    /// Values of the type are made of scalars only, so a copy of one carries no pointer.
    pointer_free,
    other,
};

/// An expression and the file it is written in. The questions about types expect a type
/// expression; the others take any expression.
pub const Expr = struct {
    file: *const File,
    node: u32,

    pub fn at(self: Expr, node: anytype) Expr {
        return .{ .file = self.file, .node = if (@TypeOf(node) == Ast.Node.Index) @intFromEnum(node) else node };
    }

    pub fn tag(self: Expr) Ast.Node.Tag {
        return self.file.tree.nodeTag(@enumFromInt(self.node));
    }

    pub fn data(self: Expr) Ast.Node.Data {
        return self.file.tree.nodeData(@enumFromInt(self.node));
    }

    /// The initializer of the `const Name = ...;` that an identifier names, or null when it is
    /// declared with a type, which makes it a value.
    pub fn aliasInit(self: Expr) ?Expr {
        const decl = self.file.varDeclOf(self.node) orelse return null;
        return aliasInitOf(self.file, decl);
    }

    /// The value of the constant that the expression names: `Name`, or `Outer.Name` where
    /// `Outer` is a container or an imported file.
    fn aliasTargetAt(self: Expr, depth: u32) ?Expr {
        switch (self.tag()) {
            .identifier => return self.aliasInit(),
            .field_access => {
                if (depth == 0) return null;
                const base, const name_token = self.data().node_and_token;
                const holder = self.at(base).containerAt(depth - 1) orelse return null;
                return holder.aliasInit(identifierName(self.file.tree, name_token) orelse return null);
            },
            else => return null,
        }
    }

    // Types of expressions.

    /// The declared type of the expression, found through declarations, struct fields and return
    /// types. No type is guessed from a name.
    pub fn declaredType(self: Expr) ?Expr {
        return self.declaredTypeAt(max_depth);
    }

    pub fn declaredTypeAt(self: Expr, depth: u32) ?Expr {
        if (depth == 0) return null;
        const tree = self.file.tree;

        switch (self.tag()) {
            .identifier => {
                if (self.file.paramOf(self.node)) |param| return self.at(param.type_expr orelse return null);
                const decl = self.file.varDeclOf(self.node) orelse return null;
                if (decl.ast.type_node.unwrap()) |type_node| return self.at(type_node);
                return self.at(decl.ast.init_node.unwrap() orelse return null).valueTypeAt(depth - 1);
            },
            .grouped_expression => return self.at(self.data().node_and_token[0]).declaredTypeAt(depth - 1),
            .call, .call_comma, .call_one, .call_one_comma => return self.callReturnTypeAt(depth),
            .@"orelse" => {
                const optional = self.at(self.data().node_and_node[0]).declaredTypeAt(depth - 1) orelse return null;
                return optional.optionalChild();
            },
            .unwrap_optional => {
                const optional = self.at(self.data().node_and_token[0]).declaredTypeAt(depth - 1) orelse return null;
                return optional.optionalChild();
            },
            .@"try" => {
                const operand = self.at(self.data().node).declaredTypeAt(depth - 1) orelse return null;
                return operand.errorUnionPayload();
            },
            .@"catch" => {
                const operand, const handler = self.data().node_and_node;
                // A handler that yields a value takes part in peer type resolution, so the
                // payload type alone may be wrong: `get() catch fallback_slice` is a slice.
                if (!control_flow.neverYieldsValue(tree, @intFromEnum(handler))) return null;
                const operand_type = self.at(operand).declaredTypeAt(depth - 1) orelse return null;
                return operand_type.errorUnionPayload();
            },
            .builtin_call_two, .builtin_call_two_comma => {
                const name = type_exprs.builtinCallName(tree, self.node) orelse return null;
                if (!std.mem.eql(u8, name, "@as")) return null;
                var buffer: [2]Ast.Node.Index = undefined;
                const params = tree.builtinCallParams(&buffer, @enumFromInt(self.node)) orelse return null;
                if (params.len != 2) return null;
                return self.at(params[0]);
            },
            .field_access => {
                const base_node, const name_token = self.data().node_and_token;
                const base = self.at(base_node);
                const base_type = base.declaredTypeAt(depth - 1) orelse
                    views.readType(base, .field, depth - 1) orelse return null;
                const holder = base_type.pointeeOrSelf().container() orelse return null;
                return holder.fieldType(identifierName(tree, name_token) orelse return null);
            },
            .array_access => {
                const base = self.at(self.data().node_and_node[0]);
                const base_type = base.declaredTypeAt(depth - 1) orelse
                    return views.readType(base, .element, depth - 1);
                return base_type.elementType();
            },
            else => return null,
        }
    }

    /// The type of a variable that the expression initializes: also the type that a struct or
    /// array literal names.
    pub fn valueType(self: Expr) ?Expr {
        return self.valueTypeAt(max_depth);
    }

    fn valueTypeAt(self: Expr, depth: u32) ?Expr {
        const tree = self.file.tree;
        var buffer: [2]Ast.Node.Index = undefined;
        if (tree.fullStructInit(&buffer, @enumFromInt(self.node))) |struct_init| {
            return self.at(struct_init.ast.type_expr.unwrap() orelse return null);
        }
        if (tree.fullArrayInit(&buffer, @enumFromInt(self.node))) |array_init| {
            return self.at(array_init.ast.type_expr.unwrap() orelse return null);
        }
        return self.declaredTypeAt(depth);
    }

    /// The declared return type of a call: of a method of a value (`self.freeSlot()` with
    /// `self: *Opener`), of a function of a container type (`Connection.Plain.create(...)`), or
    /// of a function that is called by its name (`makeBuffer()`).
    pub fn callReturnType(self: Expr) ?Expr {
        return self.callReturnTypeAt(max_depth);
    }

    fn callReturnTypeAt(self: Expr, depth: u32) ?Expr {
        return returnTypeOf((self.calleeAt(depth) orelse return null).function);
    }

    /// The function that a call runs, when an analyzed file declares it: a method of a value, a
    /// function of a container type or of an imported file, or a function called by its name.
    pub fn callee(self: Expr) ?Callee {
        return self.calleeAt(max_depth);
    }

    fn calleeAt(self: Expr, depth: u32) ?Callee {
        const tree = self.file.tree;
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, @enumFromInt(self.node)) orelse return null;
        const fn_expr = self.at(call.ast.fn_expr);
        switch (fn_expr.tag()) {
            .field_access => {
                const base_node, const name_token = fn_expr.data().node_and_token;
                const base = self.at(base_node);
                const base_type = base.declaredTypeAt(depth -| 1);
                const holder = (if (base_type) |declared| declared.pointeeOrSelf() else base).container() orelse return null;
                return .{
                    .function = holder.function(identifierName(tree, name_token) orelse return null) orelse return null,
                    .receiver = if (base_type != null) base else null,
                };
            },
            .identifier => {
                const decl = self.file.declOf(fn_expr.node) orelse return null;
                if (decl.kind != .container_fn) return null;
                return .{ .function = self.at(decl.node), .receiver = null };
            },
            else => return null,
        }
    }

    /// True when a read of the expression copies only scalars, however many pointers the
    /// container it is read from holds.
    pub fn isPointerFreeRead(self: Expr) bool {
        if (views.isPointerFreeRead(self)) return true;
        if (self.tag() == .field_access) {
            const base_node, const name_token = self.data().node_and_token;
            if (std.mem.eql(u8, self.file.tree.tokenSlice(name_token), "len")) {
                const base_type = self.at(base_node).declaredType() orelse return false;
                switch (base_type.pointeeOrSelf().tag()) {
                    .array_type, .array_type_sentinel => return true,
                    else => {},
                }
                if (base_type.shape() == .slice) return true;
            }
        }
        const read_type = self.declaredType() orelse return false;
        return read_type.shape() == .pointer_free;
    }

    /// True when the expression is known to hold an array by value.
    pub fn isArrayValue(self: Expr) bool {
        const tree = self.file.tree;
        var buffer: [2]Ast.Node.Index = undefined;
        if (tree.fullArrayInit(&buffer, @enumFromInt(self.node)) != null) return true;
        if (self.tag() == .identifier) {
            // `.{ 1, 2 }` has no type of its own, and neither has a variable initialized with it.
            if (self.file.varDeclOf(self.node)) |decl| {
                if (decl.ast.type_node == .none) {
                    const init_node = decl.ast.init_node.unwrap() orelse return false;
                    if (tree.fullArrayInit(&buffer, init_node) != null) return true;
                }
            }
        }
        const declared = self.declaredType() orelse return false;
        return declared.isArrayType();
    }

    /// True when the declared type of the expression is a pointer or a slice.
    pub fn isIndirect(self: Expr) bool {
        const declared = self.declaredType() orelse return false;
        return switch (declared.shape()) {
            .pointer, .slice => true,
            .pointer_free, .other => false,
        };
    }

    // Questions about type expressions.

    pub fn shape(self: Expr) Shape {
        return self.shapeAt(max_depth);
    }

    fn shapeAt(self: Expr, depth: u32) Shape {
        if (depth == 0) return .other;
        const tree = self.file.tree;

        switch (self.tag()) {
            .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => {
                const ptr = tree.fullPtrType(@enumFromInt(self.node)) orelse return .other;
                return if (ptr.size == .slice) .slice else .pointer;
            },
            .array_type, .array_type_sentinel => {
                const array = tree.fullArrayType(@enumFromInt(self.node)) orelse return .other;
                const element = self.at(array.ast.elem_type).shapeAt(depth - 1);
                return if (element == .pointer_free) .pointer_free else .other;
            },
            .identifier => {
                if (isScalarTypeName(tree.tokenSlice(tree.nodeMainToken(@enumFromInt(self.node))))) return .pointer_free;
                const target = self.aliasInit() orelse return .other;
                return target.shapeAt(depth - 1);
            },
            .field_access => {
                const target = self.aliasTargetAt(depth) orelse return .other;
                return target.shapeAt(depth - 1);
            },
            else => {
                // A struct or union declared in the source whose fields all hold scalars. An enum
                // has no typed field at all.
                if (!isContainerTag(self.tag())) return .other;
                const declaration: Container = .{ .file = self.file, .node = self.node };
                const is_enum = tree.tokenTag(tree.nodeMainToken(@enumFromInt(self.node))) == .keyword_enum;
                var buffer: [2]Ast.Node.Index = undefined;
                for (declaration.members(&buffer)) |member| {
                    const field = tree.fullContainerField(member) orelse continue;
                    const field_type = field.ast.type_expr.unwrap() orelse {
                        if (is_enum) continue;
                        return .other;
                    };
                    if (self.at(field_type).shapeAt(depth - 1) != .pointer_free) return .other;
                }
                return .pointer_free;
            },
        }
    }

    /// The container declaration that a type expression denotes: an inline `struct { ... }`, a
    /// named one, a declaration nested in one (`Connection.Tls`), `@This()`, or an imported file.
    pub fn container(self: Expr) ?Container {
        return self.containerAt(max_depth);
    }

    fn containerAt(self: Expr, depth: u32) ?Container {
        if (depth == 0) return null;
        if (isContainerTag(self.tag())) return .{ .file = self.file, .node = self.node };
        switch (self.tag()) {
            .identifier => {
                const target = self.aliasInit() orelse return null;
                if (target.isThis()) {
                    // The scope of `const Self = @This();` tells the container without a search.
                    const decl = self.file.declOf(self.node) orelse return null;
                    const scope = self.file.bindings.scope(self.file.bindings.enclosingContainer(decl.scope));
                    return .{ .file = self.file, .node = scope.node };
                }
                return target.containerAt(depth - 1);
            },
            .field_access => {
                const target = self.aliasTargetAt(depth) orelse return null;
                return target.containerAt(depth - 1);
            },
            .builtin_call_two, .builtin_call_two_comma => {
                if (self.isThis()) return self.file.enclosingContainer(self.node);
                const location = self.file.location orelse return null;
                const imported = location.importedFile(self.importPath() orelse return null) orelse return null;
                return .{ .file = imported, .node = 0 };
            },
            else => return null,
        }
    }

    fn isThis(self: Expr) bool {
        const name = type_exprs.builtinCallName(self.file.tree, self.node) orelse return false;
        return std.mem.eql(u8, name, "@This");
    }

    pub fn isArrayType(self: Expr) bool {
        return self.isArrayTypeAt(max_depth);
    }

    pub fn isArrayTypeAt(self: Expr, depth: u32) bool {
        if (depth == 0) return false;
        switch (self.tag()) {
            .array_type, .array_type_sentinel => return true,
            .identifier, .field_access => {
                const target = self.aliasTargetAt(depth) orelse return false;
                return target.isArrayTypeAt(depth - 1);
            },
            else => return false,
        }
    }

    /// For a single-item pointer type, its child type; otherwise the type itself.
    pub fn pointeeOrSelf(self: Expr) Expr {
        const ptr = self.file.tree.fullPtrType(@enumFromInt(self.node)) orelse return self;
        return if (ptr.size == .one) self.at(ptr.ast.child_type) else self;
    }

    /// The element type of an array, a slice, a many-item pointer or a pointer to one of these.
    pub fn elementType(self: Expr) ?Expr {
        const tree = self.file.tree;
        switch (self.tag()) {
            .array_type, .array_type_sentinel => {
                const array = tree.fullArrayType(@enumFromInt(self.node)) orelse return null;
                return self.at(array.ast.elem_type);
            },
            .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => {
                const ptr = tree.fullPtrType(@enumFromInt(self.node)) orelse return null;
                const child = self.at(ptr.ast.child_type);
                return if (ptr.size == .one) child.elementType() else child;
            },
            else => return null,
        }
    }

    /// The type of a value without what may wrap it: `T` for `T`, `?T`, `E!T` and `E!?T`.
    pub fn payloadType(self: Expr) Expr {
        const payload = self.errorUnionPayload();
        return payload.optionalChild() orelse payload;
    }

    fn optionalChild(self: Expr) ?Expr {
        if (self.tag() != .optional_type) return null;
        return self.at(self.data().node);
    }

    /// `fn f() !T` declares `T` as its return type; only `E!T` has an error union node.
    fn errorUnionPayload(self: Expr) Expr {
        if (self.tag() != .error_union) return self;
        return self.at(self.data().node_and_node[1]);
    }

    /// True for the expression `type`.
    fn isTypeKeyword(self: Expr) bool {
        if (self.tag() != .identifier) return false;
        const tree = self.file.tree;
        return std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(@enumFromInt(self.node))), "type");
    }

    /// True when the expression is known to evaluate to a type, so that `expr.name` names a
    /// container-level declaration with static storage rather than a field. Only the language's
    /// own type syntax counts, never naming conventions: a value taken for a type would hide a
    /// real defect.
    pub fn isTypeValued(self: Expr) bool {
        return self.isTypeValuedAt(max_depth);
    }

    fn isTypeValuedAt(self: Expr, depth: u32) bool {
        if (depth == 0) return false;
        const tree = self.file.tree;

        const node_tag = self.tag();
        if (type_exprs.isTypeDefinitionTag(node_tag) or type_exprs.isFunctionTypeTag(node_tag) or type_exprs.isTypeConstructorTag(node_tag)) return true;
        switch (node_tag) {
            .identifier => return self.isTypeIdentifier(depth),
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                const name = type_exprs.builtinCallName(tree, self.node) orelse return false;
                return type_exprs.isTypeFactoryBuiltin(name);
            },
            .field_access => {
                if (type_exprs.isTypeInfoDerivedExpr(tree, self.node)) return true;
                const target = self.aliasTargetAt(depth) orelse return false;
                return target.isTypeValuedAt(depth - 1);
            },
            .unwrap_optional => return type_exprs.isTypeInfoDerivedExpr(tree, self.node),
            .grouped_expression => return self.at(self.data().node_and_token[0]).isTypeValuedAt(depth - 1),
            .@"comptime" => return self.at(self.data().node).isTypeValuedAt(depth - 1),
            .@"if", .if_simple => {
                const full_if = tree.fullIf(@enumFromInt(self.node)) orelse return false;
                const else_expr = full_if.ast.else_expr.unwrap() orelse return false;
                return self.at(full_if.ast.then_expr).isTypeBranch(depth) and self.at(else_expr).isTypeBranch(depth);
            },
            .@"switch", .switch_comma => {
                const full_switch = tree.switchFull(@enumFromInt(self.node));
                const on_type_info = type_exprs.isTypeInfoBaseExpr(tree, @intFromEnum(full_switch.ast.condition));
                var saw_type = false;
                for (full_switch.ast.cases) |case_node| {
                    const full_case = tree.fullSwitchCase(case_node) orelse return false;
                    const target = @intFromEnum(full_case.ast.target_expr);
                    if (type_exprs.isCompileErrorExpr(tree, target)) continue;
                    const is_type = (on_type_info and type_exprs.isTypeInfoPayloadField(tree, full_case.payload_token, target)) or
                        self.at(target).isTypeValuedAt(depth - 1);
                    if (!is_type) return false;
                    saw_type = true;
                }
                return saw_type;
            },
            else => return false,
        }
    }

    fn isTypeBranch(self: Expr, depth: u32) bool {
        return type_exprs.isCompileErrorExpr(self.file.tree, self.node) or self.isTypeValuedAt(depth - 1);
    }

    /// A primitive type name, a `type` parameter, or a constant declared as `type` or
    /// initialized with a type.
    fn isTypeIdentifier(self: Expr, depth: u32) bool {
        const tree = self.file.tree;
        if (self.file.varDeclOf(self.node)) |decl| {
            if (decl.ast.type_node.unwrap()) |type_node| return self.at(type_node).isTypeKeyword();
            if (!self.file.isConst(decl) and decl.comptime_token == null) return false;
            const init_node = decl.ast.init_node.unwrap() orelse return false;
            return self.at(init_node).isTypeValuedAt(depth - 1);
        }
        if (self.file.paramOf(self.node)) |param| {
            return self.at(param.type_expr orelse return false).isTypeKeyword();
        }
        const name = tree.tokenSlice(tree.nodeMainToken(@enumFromInt(self.node)));
        return std.zig.primitives.isPrimitive(name) and !isPrimitiveValue(name);
    }

    /// Whether the function that a callee expression names returns `type`, or null when its
    /// declaration is not known.
    pub fn calleeReturnsType(self: Expr) ?bool {
        return self.calleeReturnsTypeAt(max_depth);
    }

    fn calleeReturnsTypeAt(self: Expr, depth: u32) ?bool {
        if (depth == 0) return null;
        switch (self.tag()) {
            .grouped_expression => return self.at(self.data().node_and_token[0]).calleeReturnsTypeAt(depth - 1),
            .identifier => {
                if (self.file.varDeclOf(self.node)) |decl| {
                    if (!self.file.isConst(decl)) return false;
                    const init_node = decl.ast.init_node.unwrap() orelse return null;
                    return self.at(init_node).calleeReturnsTypeAt(depth - 1);
                }
                var buffer: [1]Ast.Node.Index = undefined;
                const proto = self.file.fnProtoOf(self.node, &buffer) orelse return null;
                const return_type = proto.ast.return_type.unwrap() orelse return false;
                return self.at(return_type).isTypeKeyword();
            },
            .field_access => {
                const base, const name_token = self.data().node_and_token;
                const holder = self.at(base).containerAt(depth - 1) orelse return null;
                const name = identifierName(self.file.tree, name_token) orelse return null;
                if (holder.fnReturnType(name)) |return_type| return return_type.isTypeKeyword();
                const target = holder.aliasInit(name) orelse return null;
                return target.calleeReturnsTypeAt(depth - 1);
            },
            else => return null,
        }
    }

    /// The function that a type instantiates, such as `std.ArrayList` for `std.ArrayList(u8)`,
    /// also through an alias of the type.
    pub fn genericFunction(self: Expr) ?Expr {
        var current = self;
        for (0..max_depth) |_| {
            switch (current.tag()) {
                .identifier, .field_access => current = current.aliasTargetAt(max_depth) orelse return null,
                .call, .call_comma, .call_one, .call_one_comma => {
                    var buffer: [1]Ast.Node.Index = undefined;
                    const call = current.file.tree.fullCall(&buffer, @enumFromInt(current.node)) orelse return null;
                    return current.at(call.ast.fn_expr);
                },
                else => return null,
            }
        }
        return null;
    }

    // The standard library, whose sources are not analyzed: its declarations are known by path.

    /// True when the expression names `std.<path>`, such as `std.fs.path`, also through an alias
    /// of `std`, of a namespace on the way or of the declaration. The name alone never decides:
    /// a project's own `fmt.bufPrint` is not the one of the standard library.
    pub fn isStdPath(self: Expr, path: []const []const u8) bool {
        return self.isStdPathAt(path, max_depth);
    }

    fn isStdPathAt(self: Expr, path: []const []const u8, depth: u32) bool {
        if (depth == 0) return false;
        const tree = self.file.tree;
        switch (self.tag()) {
            .identifier => {
                const target = self.aliasInit() orelse return false;
                return target.isStdPathAt(path, depth - 1);
            },
            .field_access => {
                const base, const name_token = self.data().node_and_token;
                if (path.len != 0 and std.mem.eql(u8, tree.tokenSlice(name_token), path[path.len - 1])) {
                    if (self.at(base).isStdPathAt(path[0 .. path.len - 1], depth - 1)) return true;
                }
                const target = self.aliasTargetAt(depth) orelse return false;
                return target.isStdPathAt(path, depth - 1);
            },
            .builtin_call_two, .builtin_call_two_comma => {
                if (path.len != 0) return false;
                const import_path = self.importPath() orelse return false;
                // Files of the standard library import it by path.
                return std.mem.eql(u8, import_path, "std") or std.mem.eql(u8, import_path, "std.zig");
            },
            else => return false,
        }
    }

    /// The string of `@import("...")`.
    pub fn importPath(self: Expr) ?[]const u8 {
        const tree = self.file.tree;
        const name = type_exprs.builtinCallName(tree, self.node) orelse return null;
        if (!std.mem.eql(u8, name, "@import")) return null;
        var buffer: [2]Ast.Node.Index = undefined;
        const params = tree.builtinCallParams(&buffer, @enumFromInt(self.node)) orelse return null;
        if (params.len != 1 or tree.nodeTag(params[0]) != .string_literal) return null;
        const literal = tree.tokenSlice(tree.nodeMainToken(params[0]));
        return literal[1 .. literal.len - 1];
    }

    /// The type `std.mem.Allocator` or a pointer to it.
    pub fn isStdAllocator(self: Expr) bool {
        const type_expr = self.pointeeOrSelf();
        if (type_expr.isStdPath(&.{ "mem", "Allocator" })) return true;
        const target = type_expr.aliasTargetAt(max_depth) orelse return false;
        return target.pointeeOrSelf().isStdPath(&.{ "mem", "Allocator" });
    }
};

/// The declared return type of a function declaration or prototype.
fn returnTypeOf(function: Expr) ?Expr {
    var buffer: [1]Ast.Node.Index = undefined;
    const proto = function.file.tree.fullFnProto(&buffer, @enumFromInt(function.node)) orelse return null;
    return function.at(proto.ast.return_type.unwrap() orelse return null);
}

fn aliasInitOf(file: *const File, decl: Ast.full.VarDecl) ?Expr {
    if (decl.ast.type_node != .none or !file.isConst(decl)) return null;
    return file.expr(@intFromEnum(decl.ast.init_node.unwrap() orelse return null));
}

/// The name an identifier token denotes, so that `h.@"local"` and `h.local` are one field. Null
/// for a quoted name with escape sequences, which callers treat as an unknown field.
pub fn identifierName(tree: *const Ast, token: Ast.TokenIndex) ?[]const u8 {
    const name = bindings_mod.normalizeName(tree.tokenSlice(token));
    return if (std.mem.indexOfScalar(u8, name, '\\') == null) name else null;
}

/// The identifier at the root of a chain of field accesses, element reads and slices.
pub fn storageRoot(tree: *const Ast, expr_node: u32) ?u32 {
    var node: Ast.Node.Index = @enumFromInt(expr_node);
    while (true) {
        switch (tree.nodeTag(node)) {
            .identifier => return @intFromEnum(node),
            .field_access, .grouped_expression, .unwrap_optional => node = tree.nodeData(node).node_and_token[0],
            .array_access => node = tree.nodeData(node).node_and_node[0],
            .slice, .slice_open, .slice_sentinel => {
                const slice = tree.fullSlice(node) orelse return null;
                node = slice.ast.sliced;
            },
            else => return null,
        }
    }
}

/// The name token of a struct initializer entry `.name = value`, given its value node.
pub fn structInitFieldNameToken(tree: *const Ast, value_node: u32) ?u32 {
    const first_token = tree.firstToken(@enumFromInt(value_node));
    if (first_token < 3) return null;
    const name_token = first_token - 2;
    if (tree.tokenTag(name_token) != .identifier) return null;
    if (tree.tokenTag(name_token - 1) != .period or tree.tokenTag(name_token + 1) != .equal) return null;
    return name_token;
}

pub fn isContainerTag(tag: Ast.Node.Tag) bool {
    return type_exprs.isTypeDefinitionTag(tag) and tag != .error_set_decl;
}

fn isScalarTypeName(name: []const u8) bool {
    const fixed = [_][]const u8{ "bool", "usize", "isize", "f16", "f32", "f64", "f80", "f128", "comptime_int", "comptime_float", "c_char", "c_short", "c_ushort", "c_int", "c_uint", "c_long", "c_ulong", "c_longlong", "c_ulonglong", "c_longdouble" };
    for (fixed) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    if (name.len < 2 or (name[0] != 'u' and name[0] != 'i')) return false;
    for (name[1..]) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn isPrimitiveValue(name: []const u8) bool {
    const values = [_][]const u8{ "true", "false", "null", "undefined" };
    for (values) |value| {
        if (std.mem.eql(u8, name, value)) return true;
    }
    return false;
}

const TestFile = struct {
    source: Source,

    const Source = @import("../source.zig").Source;

    fn init(code: [:0]const u8) TestFile {
        return .{ .source = Source.init(std.testing.allocator, "test.zig", code) };
    }

    fn deinit(self: *TestFile) void {
        self.source.deinit();
    }

    /// The initializer of the variable `name`.
    fn value(self: *TestFile, name: []const u8) !Expr {
        const file = try self.source.semantics();
        for (0..file.bindings.declCount()) |index| {
            const decl = file.bindings.decl(@enumFromInt(index));
            if (!std.mem.eql(u8, file.tree.tokenSlice(decl.name_token), name)) continue;
            const full = file.tree.fullVarDecl(@enumFromInt(decl.node)) orelse continue;
            return file.expr(@intFromEnum(full.ast.init_node.unwrap() orelse continue));
        }
        return error.TestUnexpectedResult;
    }

    fn expectType(self: *TestFile, name: []const u8, expected: ?[]const u8) !void {
        const declared = (try self.value(name)).declaredType() orelse {
            return std.testing.expectEqual(expected, null);
        };
        const tree = declared.file.tree;
        try std.testing.expectEqualStrings(expected orelse return error.TestUnexpectedResult, tree.getNodeSource(@enumFromInt(declared.node)));
    }
};

test "declared types follow fields, calls, elements and unwrapping" {
    var file = TestFile.init(
        \\const Node = struct {
        \\    next: ?*Node,
        \\    items: []const Item,
        \\    fn first(self: *Node) !*Item { _ = self; }
        \\};
        \\const Item = struct { id: u32 };
        \\fn f(node: *Node, other: anytype) !void {
        \\    const next = node.next.?;
        \\    const id = node.items[0].id;
        \\    const item = try node.first();
        \\    const fallback = node.first() catch other;
        \\    const unknown = other.field;
        \\}
    );
    defer file.deinit();
    try file.expectType("next", "*Node");
    try file.expectType("id", "u32");
    try file.expectType("item", "*Item");
    try file.expectType("fallback", null);
    try file.expectType("unknown", null);
}

test "a name in a type resolves in its scope" {
    var file = TestFile.init(
        \\const Value = []u8;
        \\fn outer(value: Value) void {
        \\    const slice = value;
        \\}
        \\fn inner() void {
        \\    const Value2 = *u8;
        \\    const typed = @as(Value2, undefined);
        \\}
    );
    defer file.deinit();
    try std.testing.expectEqual(Shape.slice, (try file.value("slice")).declaredType().?.shape());
    try std.testing.expectEqual(Shape.pointer, (try file.value("typed")).declaredType().?.shape());
}

test "a shape is pointer-free only when every field is" {
    var file = TestFile.init(
        \\const Outer = struct {
        \\    const Flat = struct { a: u8, b: [4]f32, c: c_int };
        \\    const Holder = struct { a: u8, b: []u8 };
        \\};
        \\const flat = Outer.Flat;
        \\const holder = Outer.Holder;
        \\const cycle_a = cycle_b;
        \\const cycle_b = cycle_a;
    );
    defer file.deinit();
    try std.testing.expectEqual(Shape.pointer_free, (try file.value("flat")).shape());
    try std.testing.expectEqual(Shape.other, (try file.value("holder")).shape());
    try std.testing.expectEqual(Shape.other, (try file.value("cycle_a")).shape());
}

test "a container is found through @This and nested declarations" {
    var file = TestFile.init(
        \\const Root = @This();
        \\const Outer = struct {
        \\    const Self = @This();
        \\    const Inner = union { a: u8 };
        \\};
        \\const root = Root;
        \\const self = Outer.Self;
        \\const inner = Outer.Inner;
        \\const missing = Outer.Missing;
    );
    defer file.deinit();
    try std.testing.expectEqual(@as(u32, 0), (try file.value("root")).container().?.node);
    try std.testing.expect((try file.value("self")).container().?.eql((try file.value("Outer")).container().?));
    try std.testing.expect((try file.value("inner")).container().?.isUnion());
    try std.testing.expectEqual(null, (try file.value("missing")).container());
}

test "a standard library path is recognized through aliases and not by its last name" {
    var file = TestFile.init(
        \\const std = @import("std");
        \\const own = struct { const Allocator = u8; const Std = std.mem.Allocator; };
        \\const mem = std.mem;
        \\const alias = mem.Allocator;
        \\const nested = own.Std;
        \\const custom = own.Allocator;
    );
    defer file.deinit();
    try std.testing.expect((try file.value("alias")).isStdAllocator());
    try std.testing.expect((try file.value("nested")).isStdAllocator());
    try std.testing.expect(!(try file.value("custom")).isStdAllocator());
}
