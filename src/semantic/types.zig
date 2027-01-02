//! Declared types, read from the syntax tree: the type of a local, a parameter, a field, a call
//! result or an element, and what kind of type a type expression denotes.
//!
//! A type is represented by the expression that spells it, together with the file that the
//! expression is written in. An answer that the declarations do not give is null, and a caller
//! must treat null as "unknown", never as "no".

const std = @import("std");
const ast_walk = @import("../ast_walk.zig");
const bindings_mod = @import("../bindings.zig");
const compat = @import("../compat.zig");
const call_utils = @import("../analysis/call_utils.zig");
const control_flow = @import("../analysis/control_flow.zig");
const type_exprs = @import("../analysis/type_exprs.zig");
const views = @import("views.zig");
const std_models = @import("std_models.zig");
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
    /// How the statements of the file change each declaration, by its index in `bindings`.
    changes: []const Changes,
    /// Null when the file is analyzed on its own: then its imports have no known declarations.
    location: ?project_mod.Location,
    members: MemberIndex,
    /// The container declarations by their first token, for `enclosingContainer`.
    container_spans: []const ContainerSpan,

    /// The members of all containers of the file by name, so that a lookup does not read the
    /// other members: a file can have tens of thousands of them.
    const MemberIndex = std.HashMapUnmanaged(MemberKey, Member, MemberKey.Context, std.hash_map.default_max_load_percentage);

    const MemberKey = struct {
        /// 0 for the file.
        container: u32,
        name: []const u8,

        const Context = struct {
            pub fn hash(_: Context, key: MemberKey) u64 {
                return std.hash.Wyhash.hash(key.container, key.name);
            }

            pub fn eql(_: Context, a: MemberKey, b: MemberKey) bool {
                return a.container == b.container and std.mem.eql(u8, a.name, b.name);
            }
        };
    };

    /// A field and a declaration of an enum or a union can have the same name. 0 is none.
    const Member = struct { field: u32 = 0, declaration: u32 = 0 };

    /// Stands for the members of a container whose names have escape sequences.
    const escaped_name = "\\";

    const ContainerSpan = struct {
        first: Ast.TokenIndex,
        last: Ast.TokenIndex,
        node: u32,
        /// The index of the span around this one, or `none`.
        outer: u32,

        const none = std.math.maxInt(u32);

        fn lessThan(_: void, a: ContainerSpan, b: ContainerSpan) bool {
            // Of two containers with the same first token, the longer one is outside.
            return if (a.first == b.first) a.last > b.last else a.first < b.first;
        }
    };

    pub const Changes = packed struct {
        /// An assignment gives the variable another value.
        replaced: bool = false,
        /// An assignment writes a field or an element of it.
        partly_written: bool = false,
        /// Its address is taken with `&`, so a pointer may write it.
        address_taken: bool = false,
    };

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
        var members = try indexMembers(allocator, tree);
        errdefer members.deinit(allocator);
        const container_spans = try collectContainerSpans(allocator, tree);
        errdefer allocator.free(container_spans);
        const changes = try allocator.alloc(Changes, bindings.declCount());
        errdefer allocator.free(changes);
        @memset(changes, .{});
        recordChanges(tree, bindings, changes);
        return .{
            .tree = tree,
            .bindings = bindings,
            .comptime_ranges = try ranges.toOwnedSlice(allocator),
            .changes = changes,
            .location = location,
            .members = members,
            .container_spans = container_spans,
        };
    }

    fn indexMembers(allocator: std.mem.Allocator, tree: *const Ast) std.mem.Allocator.Error!MemberIndex {
        var index: MemberIndex = .empty;
        errdefer index.deinit(allocator);
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            if (i != 0 and !isContainerTag(tag)) continue;
            var buffer: [2]Ast.Node.Index = undefined;
            const members = if (i == 0) tree.rootDecls() else (tree.fullContainerDecl(&buffer, @enumFromInt(i)) orelse continue).ast.members;
            for (members) |member| {
                const is_field = tree.fullContainerField(member) != null;
                const name_token = memberNameToken(tree, member) orelse continue;
                const name = identifierName(tree, name_token) orelse escaped_name;
                const entry = try index.getOrPut(allocator, .{ .container = @intCast(i), .name = name });
                if (!entry.found_existing) entry.value_ptr.* = .{};
                const slot = if (is_field) &entry.value_ptr.field else &entry.value_ptr.declaration;
                // A prototype can come before the function that it declares.
                if (slot.* == 0 or (!is_field and tree.nodeTag(member) == .fn_decl and tree.nodeTag(@enumFromInt(slot.*)) != .fn_decl)) {
                    slot.* = @intFromEnum(member);
                }
            }
        }
        return index;
    }

    fn collectContainerSpans(allocator: std.mem.Allocator, tree: *const Ast) std.mem.Allocator.Error![]const ContainerSpan {
        var spans: std.ArrayList(ContainerSpan) = .empty;
        errdefer spans.deinit(allocator);
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            if (i == 0 or !isContainerTag(tag)) continue;
            const node: Ast.Node.Index = @enumFromInt(i);
            try spans.append(allocator, .{
                .first = tree.firstToken(node),
                .last = tree.lastToken(node),
                .node = @intCast(i),
                .outer = ContainerSpan.none,
            });
        }
        std.mem.sort(ContainerSpan, spans.items, {}, ContainerSpan.lessThan);
        var open: u32 = ContainerSpan.none;
        for (spans.items, 0..) |*span, i| {
            while (open != ContainerSpan.none and spans.items[open].last < span.first) open = spans.items[open].outer;
            span.outer = open;
            open = @intCast(i);
        }
        return spans.toOwnedSlice(allocator);
    }

    pub fn deinit(self: *File, allocator: std.mem.Allocator) void {
        allocator.free(self.comptime_ranges);
        allocator.free(self.container_spans);
        self.members.deinit(allocator);
        allocator.free(self.changes);
    }

    fn recordChanges(tree: *const Ast, bindings: *const Bindings, changes: []Changes) void {
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            const node: Ast.Node.Index = @enumFromInt(i);
            switch (tag) {
                .assign => recordWrite(tree, bindings, changes, tree.nodeData(node).node_and_node[0]),
                .assign_destructure => for (tree.assignDestructure(node).ast.variables) |target| {
                    recordWrite(tree, bindings, changes, target);
                },
                .address_of => {
                    const root = storageRoot(tree, @intFromEnum(tree.nodeData(node).node)) orelse continue;
                    const id = bindings.resolve(root) orelse continue;
                    changes[@intFromEnum(id)].address_taken = true;
                },
                else => {},
            }
        }
    }

    fn recordWrite(tree: *const Ast, bindings: *const Bindings, changes: []Changes, target: Ast.Node.Index) void {
        const root = storageRoot(tree, @intFromEnum(target)) orelse return;
        const id = bindings.resolve(root) orelse return;
        if (root == @intFromEnum(target)) {
            changes[@intFromEnum(id)].replaced = true;
        } else {
            changes[@intFromEnum(id)].partly_written = true;
        }
    }

    /// How the file changes the declaration that an identifier refers to.
    pub fn changesOf(self: *const File, ident_node: u32) ?Changes {
        return self.changes[@intFromEnum(self.bindings.resolve(ident_node) orelse return null)];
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
        const token = self.tree.firstToken(@enumFromInt(node));
        const spans = self.container_spans;
        var low: usize = 0;
        var high: usize = spans.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (spans[middle].first <= token) low = middle + 1 else high = middle;
        }
        // The span that starts last can end before the node, but then one around it holds it.
        var index: u32 = if (low == 0) ContainerSpan.none else @intCast(low - 1);
        while (index != ContainerSpan.none) : (index = spans[index].outer) {
            if (spans[index].last >= token) return .{ .file = self, .node = spans[index].node };
        }
        return .{ .file = self, .node = 0 };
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

    pub fn isEnum(self: Container) bool {
        if (self.node == 0) return false;
        const tree = self.file.tree;
        return tree.tokenTag(tree.nodeMainToken(@enumFromInt(self.node))) == .keyword_enum;
    }

    pub fn members(self: Container, buffer: *[2]Ast.Node.Index) []const Ast.Node.Index {
        if (self.node == 0) return self.file.tree.rootDecls();
        const container = self.file.tree.fullContainerDecl(buffer, @enumFromInt(self.node)) orelse return &.{};
        return container.ast.members;
    }

    fn member(self: Container, name: []const u8) File.Member {
        return self.file.members.get(.{ .container = self.node, .name = name }) orelse .{};
    }

    pub fn fieldType(self: Container, name: []const u8) ?Expr {
        const field_node = self.member(name).field;
        if (field_node == 0) return null;
        const field = self.file.tree.fullContainerField(@enumFromInt(field_node)) orelse return null;
        // A field of an enum has no type, and the parser takes its name for the type.
        if (field.ast.tuple_like) return null;
        return self.file.expr(@intFromEnum(field.ast.type_expr.unwrap() orelse return null));
    }

    /// True when the container has a field named `name`, also for a field without a type, as in an
    /// enum.
    pub fn hasField(self: Container, name: []const u8) bool {
        return self.member(name).field != 0;
    }

    /// The `const` or `var` named `name` that the container declares.
    pub fn varDecl(self: Container, name: []const u8) ?Ast.full.VarDecl {
        const node = self.member(name).declaration;
        return if (node == 0) null else self.file.tree.fullVarDecl(@enumFromInt(node));
    }

    /// The type of the constant or variable `name` of the container.
    fn varType(self: Container, name: []const u8, depth: u32) ?Expr {
        const decl = self.varDecl(name) orelse return null;
        if (decl.ast.type_node.unwrap()) |type_node| return self.file.expr(@intFromEnum(type_node));
        return self.file.expr(@intFromEnum(decl.ast.init_node.unwrap() orelse return null)).valueTypeAt(depth);
    }

    /// The value of the member `const name = value;`, which is what a type alias names.
    pub fn aliasInit(self: Container, name: []const u8) ?Expr {
        const decl = self.varDecl(name) orelse return null;
        return aliasInitOf(self.file, decl);
    }

    /// True when the container has a field or a declaration named `name`.
    pub fn hasMember(self: Container, name: []const u8) bool {
        const found = self.member(name);
        if (found.field != 0 or found.declaration != 0) return true;
        // A name with escape sequences can be any name.
        const escaped = self.member(File.escaped_name);
        return escaped.field != 0 or escaped.declaration != 0;
    }

    /// The function named `name` that the container declares.
    pub fn function(self: Container, name: []const u8) ?Expr {
        const node = self.member(name).declaration;
        if (node == 0 or self.file.tree.nodeTag(@enumFromInt(node)) != .fn_decl) return null;
        return self.file.expr(node);
    }

    /// The name that the source gives the container: `Name` for `const Name = struct { ... };`,
    /// and the name of the function for a container that a generic function returns. Null for a
    /// file, whose name is chosen by the files that import it, and for any other container.
    fn declaredName(self: Container) ?[]const u8 {
        if (self.node == 0) return null;
        const tree = self.file.tree;
        const first = tree.firstToken(@enumFromInt(self.node));
        if (first == 0) return null;
        switch (tree.tokenTag(first - 1)) {
            .equal => {
                if (first < 3 or tree.tokenTag(first - 2) != .identifier or tree.tokenTag(first - 3) != .keyword_const) return null;
                // `const instance = struct { ... }{};` names a value.
                if (tree.tokenTag(tree.lastToken(@enumFromInt(self.node)) + 1) != .semicolon) return null;
                return tree.tokenSlice(first - 2);
            },
            .keyword_return => {
                const bindings = self.file.bindings;
                const scope = for (bindings.scopes.items) |scope| {
                    if (scope.kind == .container and scope.node == self.node) break scope;
                } else return null;
                const fn_node = bindings.enclosingFunction(scope.parent orelse return null) orelse return null;
                var buffer: [1]Ast.Node.Index = undefined;
                const proto = tree.fullFnProto(&buffer, @enumFromInt(fn_node)) orelse return null;
                return tree.tokenSlice(proto.name_token orelse return null);
            },
            else => return null,
        }
    }

    /// The declared return type of the function `name` of the container.
    pub fn fnReturnType(self: Container, name: []const u8) ?Expr {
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

    /// The position of the parameter of this function that the identifier `name` names.
    fn parameterIndex(self: Callee, name: Expr) ?u32 {
        if (name.tag() != .identifier) return null;
        const decl = name.file.declOf(name.node) orelse return null;
        if (decl.kind != .param or decl.node != self.function.node) return null;
        const tree = name.file.tree;
        var buffer: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, @enumFromInt(decl.node)) orelse return null;
        var params = proto.iterate(tree);
        var index: u32 = 0;
        while (params.next()) |param| : (index += 1) {
            if (param.name_token == decl.name_token) return index;
        }
        return null;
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

/// How a variable reaches the fields and elements of its value.
pub const Holding = enum {
    /// Nothing tells, as for the result of a function that is not analyzed.
    unknown,
    /// The variable holds them.
    value,
    /// The variable is a pointer.
    pointer,
    /// The variable is a slice, so `ptr` and `len` are its own fields. A pointer to an array and
    /// a slice have the slice as their common type.
    slice,

    fn join(self: Holding, other: Holding) Holding {
        return @enumFromInt(@max(@intFromEnum(self), @intFromEnum(other)));
    }
};

/// The functions of the standard library that never return, by their path below `std`.
const std_noreturn_functions = [_][]const []const u8{
    &.{ "process", "exit" },
    &.{ "process", "abort" },
    &.{ "process", "fatal" },
    &.{ "debug", "panic" },
    &.{ "debug", "panicExtra" },
    &.{ "debug", "defaultPanic" },
    &.{ "posix", "exit" },
    &.{ "posix", "abort" },
    &.{ "os", "linux", "exit" },
    &.{ "os", "linux", "exit_group" },
    &.{ "c", "exit" },
    &.{ "c", "_exit" },
    &.{ "c", "_Exit" },
    &.{ "c", "abort" },
    &.{ "c", "pthread_exit" },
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
        return self.aliasTargetWithin(depth, depth);
    }

    fn aliasTargetWithin(self: Expr, depth: u32, calls: u32) ?Expr {
        switch (self.tag()) {
            .identifier => return self.aliasInit(),
            .field_access => {
                if (depth == 0) return null;
                const base, const name_token = self.data().node_and_token;
                const holder = self.at(base).containerAt(depth - 1, calls) orelse return null;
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
                if (self.capturedValue()) |captured| {
                    return if (captured.by_pointer) null else captured.typeAt(depth - 1);
                }
                const decl = self.file.varDeclOf(self.node) orelse return null;
                if (decl.ast.type_node.unwrap()) |type_node| return self.at(type_node);
                return self.at(decl.ast.init_node.unwrap() orelse return null).valueTypeAt(depth - 1);
            },
            .grouped_expression => return self.at(self.data().node_and_token[0]).declaredTypeAt(depth - 1),
            .deref => {
                const pointer = self.at(self.data().node);
                const pointer_type = pointer.declaredTypeAt(depth - 1) orelse return pointer.pointeeTypeAt(depth - 1);
                const ptr = pointer_type.file.tree.fullPtrType(@enumFromInt(pointer_type.node)) orelse return null;
                return if (ptr.size == .one) pointer_type.at(ptr.ast.child_type) else null;
            },
            .call, .call_comma, .call_one, .call_one_comma => return self.callReturnTypeAt(depth) orelse std_models.constructedType(self),
            .@"orelse" => {
                const operand, const default = self.data().node_and_node;
                const optional = self.at(operand).declaredTypeAt(depth - 1) orelse return null;
                const child = optional.optionalChild() orelse return null;
                return if (self.at(default).keepsNumberType(child, depth - 1)) child else null;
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
                const name = identifierName(tree, name_token) orelse return null;
                const base_type = base.accessedTypeAt(depth - 1) orelse
                    views.readType(base, .field, depth - 1) orelse {
                    // `Sink.empty`: a constant of a container.
                    const holder = base.containerWithin(depth - 1) orelse return null;
                    return holder.varType(name, depth - 1);
                };
                const holder = base_type.pointeeOrSelf().containerWithin(depth - 1) orelse return null;
                return holder.fieldType(name);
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

    /// Whether `number_type` stays the type of `x orelse self`, where `x` holds a value of
    /// `number_type`. Peer type resolution can widen a number: `a orelse b` is an `i64` for
    /// `a: ?u32` and `b: i64`. A type that is not a number is not widened in this way.
    fn keepsNumberType(self: Expr, number_type: Expr, depth: u32) bool {
        const number = number_type.primitiveTypeName() orelse return true;
        if (self.tag() == .number_literal or self.tag() == .char_literal) return true;
        if (control_flow.neverYieldsValue(self.file.tree, self.node)) return true;
        const other = self.declaredTypeAt(depth) orelse return false;
        return std.mem.eql(u8, number, other.primitiveTypeName() orelse return false);
    }

    /// The type whose members `expr.name` finds: the declared type of the expression, without a
    /// single-item pointer. Unlike `declaredType`, this also knows a pointer whose type is not
    /// spelled anywhere, such as `&local`. Null for an expression that is itself a type.
    pub fn accessedType(self: Expr) ?Expr {
        return self.accessedTypeAt(max_depth);
    }

    fn accessedTypeAt(self: Expr, depth: u32) ?Expr {
        if (depth == 0) return null;
        const declared = self.declaredTypeAt(depth) orelse return self.pointeeTypeAt(depth);
        return if (declared.isTypeKeyword()) null else declared.pointeeOrSelf();
    }

    /// The type that a pointer without a spelled type points to: `&x`, a constant or variable
    /// initialized with it, or a capture by pointer.
    fn pointeeTypeAt(self: Expr, depth: u32) ?Expr {
        if (depth == 0) return null;
        switch (self.tag()) {
            .address_of => return self.at(self.data().node).declaredTypeAt(depth - 1),
            .grouped_expression => return self.at(self.data().node_and_token[0]).pointeeTypeAt(depth - 1),
            .identifier => {
                if (self.capturedValue()) |captured| {
                    return if (captured.by_pointer) captured.typeAt(depth - 1) else null;
                }
                const decl = self.file.varDeclOf(self.node) orelse return null;
                if (decl.ast.type_node != .none) return null;
                return self.at(decl.ast.init_node.unwrap() orelse return null).pointeeTypeAt(depth - 1);
            },
            else => return null,
        }
    }

    const Captured = struct {
        operand: Expr,
        by_pointer: bool,
        part: enum { optional_child, error_payload, element },

        fn typeAt(self: Captured, depth: u32) ?Expr {
            switch (self.part) {
                .optional_child => return (self.operand.declaredTypeAt(depth) orelse return null).optionalChild(),
                .error_payload => return (self.operand.declaredTypeAt(depth) orelse return null).errorUnionPayload(),
                .element => {
                    if (self.operand.declaredTypeAt(depth)) |operand_type| return operand_type.elementType();
                    return (self.operand.pointeeTypeAt(depth) orelse return null).elementType();
                },
            }
        }
    };

    /// What an identifier captures from the operand of an `if`, a `while` or a `for`. Null for an
    /// error, an index and the capture of a `switch`, whose type depends on the case.
    fn capturedValue(self: Expr) ?Captured {
        const decl = self.file.declOf(self.node) orelse return null;
        if (decl.kind != .capture) return null;
        const tree = self.file.tree;
        const node: Ast.Node.Index = @enumFromInt(decl.node);
        const by_pointer = tree.tokenTag(decl.name_token - 1) == .asterisk;
        const first_capture = decl.name_token - @intFromBool(by_pointer);

        switch (tree.nodeTag(node)) {
            .@"if", .if_simple => {
                const full = tree.fullIf(node) orelse return null;
                if (full.payload_token != first_capture) return null;
                return .{ .operand = self.at(full.ast.cond_expr), .by_pointer = by_pointer, .part = if (full.error_token == null) .optional_child else .error_payload };
            },
            .@"while", .while_simple, .while_cont => {
                const full = tree.fullWhile(node) orelse return null;
                if (full.payload_token != first_capture) return null;
                return .{ .operand = self.at(full.ast.cond_expr), .by_pointer = by_pointer, .part = if (full.error_token == null) .optional_child else .error_payload };
            },
            .@"for", .for_simple => {
                const full = tree.fullFor(node) orelse return null;
                var index: usize = 0;
                var token = full.payload_token;
                while (token < first_capture) : (token += 1) {
                    if (tree.tokenTag(token) == .comma) index += 1;
                }
                if (index >= full.ast.inputs.len) return null;
                return .{ .operand = self.at(full.ast.inputs[index]), .by_pointer = by_pointer, .part = .element };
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
                const base_type = base.accessedTypeAt(depth -| 1);
                const holder = (base_type orelse base).containerWithin(depth -| 1) orelse return null;
                const name = identifierName(tree, name_token) orelse return null;
                return .{
                    .function = holder.function(name) orelse
                        (holder.aliasInit(name) orelse return null).functionAt(depth -| 1) orelse return null,
                    .receiver = if (base_type != null) base else null,
                };
            },
            .identifier => return .{ .function = fn_expr.functionAt(depth) orelse return null, .receiver = null },
            else => return null,
        }
    }

    /// The function that an expression names, also through constants such as
    /// `const make = library.make;`.
    fn functionAt(self: Expr, depth: u32) ?Expr {
        if (depth == 0) return null;
        switch (self.tag()) {
            .identifier => {
                const decl = self.file.declOf(self.node) orelse return null;
                if (decl.kind == .container_fn) return self.at(decl.node);
                return (self.aliasInit() orelse return null).functionAt(depth - 1);
            },
            .field_access => {
                const base, const name_token = self.data().node_and_token;
                const holder = self.at(base).containerWithin(depth - 1) orelse return null;
                const name = identifierName(self.file.tree, name_token) orelse return null;
                if (holder.function(name)) |function| return function;
                return (holder.aliasInit(name) orelse return null).functionAt(depth - 1);
            },
            else => return null,
        }
    }

    /// True for a call that never returns: of a builtin such as `@panic`, of a function that an
    /// analyzed file declares `noreturn`, or of one of those in the standard library.
    pub fn isNoReturnCall(self: Expr) bool {
        const tree = self.file.tree;
        if (type_exprs.builtinCallName(tree, self.node)) |name| {
            for ([_][]const u8{ "@panic", "@trap", "@compileError" }) |known| {
                if (std.mem.eql(u8, name, known)) return true;
            }
            return false;
        }
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, @enumFromInt(self.node)) orelse return false;
        if (self.callReturnType()) |return_type| {
            const type_tree = return_type.file.tree;
            // `!noreturn` returns with an error.
            if (type_tree.tokenTag(type_tree.firstToken(@enumFromInt(return_type.node)) - 1) == .bang) return false;
            return return_type.tag() == .identifier and
                std.mem.eql(u8, type_tree.tokenSlice(type_tree.nodeMainToken(@enumFromInt(return_type.node))), "noreturn");
        }
        const function = self.at(call.ast.fn_expr);
        for (std_noreturn_functions) |path| {
            // A name that is not an alias gives its function away, which spares the search.
            if (function.tag() == .field_access and !std.mem.eql(u8, tree.tokenSlice(function.data().node_and_token[1]), path[path.len - 1])) continue;
            if (function.isStdPath(path)) return true;
        }
        return false;
    }

    /// True when a read of the expression copies only scalars, however many pointers the
    /// container it is read from holds.
    pub fn isPointerFreeRead(self: Expr) bool {
        if (views.isPointerFreeRead(self) or std_models.isCount(self)) return true;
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

    /// Whether a variable that is initialized with the expression holds the fields and elements
    /// itself, or reaches them through a pointer or slice.
    pub fn holding(self: Expr) Holding {
        // The depth alone does not bound the work: each arm of a `switch` can name another one.
        var steps: u32 = 1024;
        return self.holdingAt(null, max_depth, &steps);
    }

    const Wrapper = enum { error_union, optional };

    /// The holding of the value of the expression, after `wrapper` is taken off it.
    fn holdingAt(self: Expr, wrapper: ?Wrapper, depth: u32, steps: *u32) Holding {
        if (depth == 0 or steps.* == 0) return .unknown;
        steps.* -= 1;
        const tree = self.file.tree;
        if (self.valueTypeAt(depth)) |value_type| {
            const payload = if (wrapper) |known| switch (known) {
                // `fn f() !T` declares `T`, and so does a call of it.
                .error_union => value_type.errorUnionPayload(),
                .optional => value_type.optionalChild() orelse return .unknown,
            } else value_type;
            const by_type = payload.typeHolding(depth, steps);
            if (by_type != .unknown) return by_type;
        }
        var buffer: [2]Ast.Node.Index = undefined;
        if (tree.fullStructInit(&buffer, @enumFromInt(self.node)) != null) return .value;
        if (tree.fullArrayInit(&buffer, @enumFromInt(self.node)) != null) return .value;
        switch (self.tag()) {
            .address_of, .string_literal, .multiline_string_literal => return .pointer,
            .slice, .slice_open, .slice_sentinel => return .slice,
            // A pointer to an array by its syntax. What any other pointer leads to is told by its
            // type only.
            .deref => return switch (self.at(self.data().node).tag()) {
                .slice, .slice_open, .slice_sentinel, .string_literal, .multiline_string_literal => .value,
                else => .unknown,
            },
            .array_cat => {
                const left, const right = self.data().node_and_node;
                return self.alternativesHolding(&.{ left, right }, wrapper, depth, steps);
            },
            .call, .call_comma, .call_one, .call_one_comma => {
                // `fn create(comptime T: type) T` returns what the caller asks for.
                const target = self.calleeAt(depth) orelse return .unknown;
                const return_type = returnTypeOf(target.function) orelse return .unknown;
                if (return_type.typeOfOperand()) |operand| {
                    const index = target.parameterIndex(operand) orelse return .unknown;
                    return (target.argument(self, index) orelse return .unknown).holdingAt(wrapper, depth - 1, steps);
                }
                const index = target.parameterIndex(return_type.errorUnionPayload()) orelse return .unknown;
                const argument = target.argument(self, index) orelse return .unknown;
                return if (argument.isTypeValued()) argument.typeHolding(depth - 1, steps) else .unknown;
            },
            .grouped_expression => return self.at(self.data().node_and_token[0]).holdingAt(wrapper, depth - 1, steps),
            .@"comptime", .@"nosuspend" => return self.at(self.data().node).holdingAt(wrapper, depth - 1, steps),
            .identifier => {
                const decl = self.file.varDeclOf(self.node) orelse return .unknown;
                return self.at(decl.ast.init_node.unwrap() orelse return .unknown).holdingAt(wrapper, depth - 1, steps);
            },
            // Two wrappers at once are told by a declared type only.
            .@"try" => return if (wrapper != null) .unknown else self.at(self.data().node).holdingAt(.error_union, depth - 1, steps),
            .@"catch", .@"orelse" => {
                const operand, const other = self.data().node_and_node;
                const taken_off: Wrapper = if (self.tag() == .@"catch") .error_union else .optional;
                const payload = if (wrapper == null) self.at(operand).holdingAt(taken_off, depth - 1, steps) else .unknown;
                return payload.join(self.alternativesHolding(&.{other}, wrapper, depth, steps));
            },
            .@"if", .if_simple => {
                const full = tree.fullIf(@enumFromInt(self.node)) orelse return .unknown;
                const else_expr = full.ast.else_expr.unwrap() orelse return .unknown;
                return self.alternativesHolding(&.{ full.ast.then_expr, else_expr }, wrapper, depth, steps);
            },
            .@"switch", .switch_comma => {
                var found: Holding = .unknown;
                for (tree.switchFull(@enumFromInt(self.node)).ast.cases) |case_node| {
                    const case = tree.fullSwitchCase(case_node) orelse continue;
                    found = found.join(self.alternativesHolding(&.{case.ast.target_expr}, wrapper, depth, steps));
                }
                return found;
            },
            .block, .block_semicolon, .block_two, .block_two_semicolon => {
                const brace = tree.nodeMainToken(@enumFromInt(self.node));
                if (brace < 2 or tree.tokenTag(brace - 1) != .colon) return .unknown;
                var breaks: LabeledBreaks = .{ .block = self, .label = tree.tokenSlice(brace - 2), .wrapper = wrapper, .depth = depth, .steps = steps };
                ast_walk.walkChildren(LabeledBreaks, tree, self.node, &breaks, LabeledBreaks.visit) catch |err| switch (err) {};
                return breaks.found;
            },
            else => {
                // `[_]u8{0} ** 64` is an array, `"-" ** 64` a pointer to one.
                if (!compat.isArrayMultTag(self.tag())) return .unknown;
                return self.at(self.data().node_and_node[0]).holdingAt(wrapper, depth - 1, steps);
            },
        }
    }

    /// Alternatives have one type in common, so one of them tells for all.
    fn alternativesHolding(self: Expr, nodes: []const Ast.Node.Index, wrapper: ?Wrapper, depth: u32, steps: *u32) Holding {
        var found: Holding = .unknown;
        for (nodes) |node| {
            if (control_flow.neverYieldsValue(self.file.tree, @intFromEnum(node))) continue;
            found = found.join(self.at(node).holdingAt(wrapper, depth - 1, steps));
        }
        return found;
    }

    /// What the `break` statements of a labeled block give.
    const LabeledBreaks = struct {
        block: Expr,
        label: []const u8,
        wrapper: ?Wrapper,
        depth: u32,
        steps: *u32,
        found: Holding = .unknown,

        fn visit(tree: *const Ast, node: u32, self: *LabeledBreaks) error{}!void {
            if (node == 0) return;
            switch (tree.nodeTag(@enumFromInt(node))) {
                .fn_decl => return,
                .@"break" => {
                    const label_token, const value = tree.nodeData(@enumFromInt(node)).opt_token_and_opt_node;
                    const is_own = if (label_token.unwrap()) |token| std.mem.eql(u8, tree.tokenSlice(token), self.label) else false;
                    if (is_own) {
                        if (value.unwrap()) |given| {
                            self.found = self.found.join(self.block.alternativesHolding(&.{given}, self.wrapper, self.depth, self.steps));
                        }
                    }
                },
                else => {},
            }
            try ast_walk.walkChildren(LabeledBreaks, tree, node, self, visit);
        }
    };

    /// The `x` of `@TypeOf(x)`.
    fn typeOfOperand(self: Expr) ?Expr {
        const name = type_exprs.builtinCallName(self.file.tree, self.node) orelse return null;
        if (!std.mem.eql(u8, name, "@TypeOf")) return null;
        var buffer: [2]Ast.Node.Index = undefined;
        const params = self.file.tree.builtinCallParams(&buffer, @enumFromInt(self.node)) orelse return null;
        return if (params.len == 1) self.at(params[0]) else null;
    }

    /// Whether a value of the type that the expression spells holds its fields and elements.
    fn typeHolding(self: Expr, depth: u32, steps: *u32) Holding {
        const spelled = self.withoutAliases();
        switch (spelled.shape()) {
            .pointer => return .pointer,
            .slice => return .slice,
            .pointer_free => return .value,
            .other => {},
        }
        switch (spelled.tag()) {
            .array_type, .array_type_sentinel, .optional_type, .error_union => return .value,
            else => {},
        }
        if (spelled.container() != null or std_models.isValueType(spelled)) return .value;
        if (depth == 0 or steps.* == 0) return .unknown;
        steps.* -= 1;
        if (spelled.typeOfOperand()) |operand| return operand.holdingAt(null, depth - 1, steps);
        switch (spelled.tag()) {
            // `const Impl = if (is_windows) struct { ... } else struct { ... };`
            .@"if", .if_simple => {
                const full = spelled.file.tree.fullIf(@enumFromInt(spelled.node)) orelse return .unknown;
                const else_type = spelled.at(full.ast.else_expr.unwrap() orelse return .unknown).typeHolding(depth - 1, steps);
                const then_type = spelled.at(full.ast.then_expr).typeHolding(depth - 1, steps);
                return if (then_type == else_type) then_type else .unknown;
            },
            // `std.atomic.Value(u32)`
            .call, .call_comma, .call_one, .call_one_comma => {
                const function = spelled.genericFunction() orelse return .unknown;
                return if (function.isStdStruct()) .value else .unknown;
            },
            // A type parameter or a name of another package may be a pointer type.
            else => return if (spelled.isStdStruct()) .value else .unknown,
        }
    }

    /// The type expression that a chain of names ends at.
    fn withoutAliases(self: Expr) Expr {
        var current = self;
        for (0..max_depth) |_| {
            current = switch (current.tag()) {
                .identifier, .field_access => current.aliasTargetAt(max_depth) orelse return current,
                .grouped_expression => current.at(current.data().node_and_token[0]),
                else => return current,
            };
        }
        return current;
    }

    /// True for `std.a.b`, a type or type function of the standard library that is taken for a
    /// struct, enum or union. In the namespaces that declare the types of an operating system, and
    /// in `std.meta`, which computes types, many are not.
    fn isStdStruct(self: Expr) bool {
        var current = self;
        for (0..max_depth) |_| {
            if (current.tag() == .field_access) {
                const base, const name_token = current.data().node_and_token;
                const name = current.file.tree.tokenSlice(name_token);
                for ([_][]const u8{ "os", "c", "posix", "meta" }) |namespace| {
                    if (std.mem.eql(u8, name, namespace)) return false;
                }
                current = current.at(base);
                if (current.isStdPath(&.{})) return true;
                continue;
            }
            if (current.tag() != .identifier) return false;
            current = current.aliasInit() orelse return false;
        }
        return false;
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

    /// True when no value of the type is or contains an error that a `return` of it would hand
    /// on: a scalar, a pointer, an array, a container, and an optional of one of these. False for
    /// an error set and an error union, and for a type that is not known.
    pub fn cannotHoldError(self: Expr) bool {
        var current = self;
        for (0..max_depth) |_| {
            switch (current.tag()) {
                .optional_type => {
                    current = current.at(current.data().node);
                    continue;
                },
                .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => return true,
                .array_type, .array_type_sentinel => return true,
                .grouped_expression => {
                    current = current.at(current.data().node_and_token[0]);
                    continue;
                },
                .builtin_call_two, .builtin_call_two_comma => {
                    const name = type_exprs.builtinCallName(current.file.tree, current.node) orelse return false;
                    if (std.mem.eql(u8, name, "@Vector")) return true;
                },
                .identifier => {
                    const name = current.file.tree.tokenSlice(current.file.tree.nodeMainToken(@enumFromInt(current.node)));
                    if (std.mem.eql(u8, name, "anyerror")) return false;
                    if (isScalarTypeName(name)) return true;
                },
                else => {},
            }
            if (current.container() != null) return true;
            current = current.aliasTargetAt(max_depth) orelse return false;
        }
        return false;
    }

    /// The name of the primitive type that a type expression denotes, such as `u32`, also
    /// through aliases (`const Id = u32;`). Null for any other type and for one that is not known.
    pub fn primitiveTypeName(self: Expr) ?[]const u8 {
        var current = self;
        for (0..max_depth) |_| {
            if (current.tag() == .identifier) {
                const name = current.file.tree.tokenSlice(current.file.tree.nodeMainToken(@enumFromInt(current.node)));
                if (isScalarTypeName(name)) return name;
            }
            current = current.aliasTargetAt(max_depth) orelse return null;
        }
        return null;
    }

    /// True when the type is known and no value of it is a floating-point number, also not inside
    /// an optional.
    pub fn cannotBeFloat(self: Expr) bool {
        var current = self;
        for (0..max_depth) |_| {
            if (current.primitiveTypeName()) |name| {
                const floats = [_][]const u8{ "f16", "f32", "f64", "f80", "f128", "comptime_float", "c_longdouble" };
                for (floats) |float| {
                    if (std.mem.eql(u8, name, float)) return false;
                }
                return true;
            }
            switch (current.tag()) {
                .optional_type => {
                    current = current.at(current.data().node);
                    continue;
                },
                .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range, .error_set_decl => return true,
                .identifier => {
                    const name = current.file.tree.tokenSlice(current.file.tree.nodeMainToken(@enumFromInt(current.node)));
                    if (std.mem.eql(u8, name, "type") or std.mem.eql(u8, name, "anyerror")) return true;
                },
                else => {},
            }
            if (current.container() != null) return true;
            current = current.aliasTargetAt(max_depth) orelse return false;
        }
        return false;
    }

    /// True for a pointer to `volatile` memory, also through aliases and inside an optional.
    pub fn isVolatilePointer(self: Expr) bool {
        var current = self;
        for (0..max_depth) |_| {
            if (current.file.tree.fullPtrType(@enumFromInt(current.node))) |pointer| return pointer.volatile_token != null;
            current = if (current.tag() == .optional_type)
                current.at(current.data().node)
            else
                current.aliasTargetAt(max_depth) orelse return false;
        }
        return false;
    }

    /// True for `s.len` where the declared type of `s` is an array, a slice, or a pointer to one.
    pub fn isLengthOfSequence(self: Expr) bool {
        if (self.tag() != .field_access) return false;
        const base_node, const name_token = self.data().node_and_token;
        if (!std.mem.eql(u8, self.file.tree.tokenSlice(name_token), "len")) return false;
        const base_type = (self.at(base_node).declaredType() orelse return false).pointeeOrSelf();
        return base_type.isArrayType() or base_type.shape() == .slice;
    }

    pub fn shape(self: Expr) Shape {
        // The depth alone does not bound the work: each level can name several other types.
        var steps: u32 = 256;
        return self.shapeAt(max_depth, &steps);
    }

    fn shapeAt(self: Expr, depth: u32, steps: *u32) Shape {
        if (depth == 0) return .other;
        const tree = self.file.tree;

        switch (self.tag()) {
            .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => {
                const ptr = tree.fullPtrType(@enumFromInt(self.node)) orelse return .other;
                return if (ptr.size == .slice) .slice else .pointer;
            },
            .array_type, .array_type_sentinel => {
                const array = tree.fullArrayType(@enumFromInt(self.node)) orelse return .other;
                const element = self.at(array.ast.elem_type).shapeAt(depth - 1, steps);
                return if (element == .pointer_free) .pointer_free else .other;
            },
            .identifier => {
                if (isScalarTypeName(tree.tokenSlice(tree.nodeMainToken(@enumFromInt(self.node))))) return .pointer_free;
                const target = self.aliasInit() orelse return .other;
                // The scope of `const Self = @This();` tells the container without a search.
                if (target.isThis()) return self.containerShapeAt(depth, steps);
                return target.shapeAt(depth - 1, steps);
            },
            .field_access => {
                const target = self.aliasTargetAt(depth) orelse return .other;
                return target.shapeAt(depth - 1, steps);
            },
            .grouped_expression => return self.at(self.data().node_and_token[0]).shapeAt(depth - 1, steps),
            // A wrapper adds a tag, which is a scalar. An optional pointer is not a pointer to
            // read through, so only the absence of pointers passes through.
            .optional_type => return self.at(self.data().node).wrappedShapeAt(depth - 1, steps),
            .error_union => return self.at(self.data().node_and_node[1]).wrappedShapeAt(depth - 1, steps),
            .error_set_decl, .merge_error_sets => return .pointer_free,
            .builtin_call_two, .builtin_call_two_comma => {
                const name = type_exprs.builtinCallName(tree, self.node) orelse return .other;
                if (!std.mem.eql(u8, name, "@Vector")) return self.containerShapeAt(depth, steps);
                var buffer: [2]Ast.Node.Index = undefined;
                const params = tree.builtinCallParams(&buffer, @enumFromInt(self.node)) orelse return .other;
                return if (params.len == 2) self.at(params[1]).wrappedShapeAt(depth - 1, steps) else .other;
            },
            .call, .call_comma, .call_one, .call_one_comma => return self.containerShapeAt(depth, steps),
            else => return if (isContainerTag(self.tag())) self.containerShapeAt(depth, steps) else .other,
        }
    }

    fn wrappedShapeAt(self: Expr, depth: u32, steps: *u32) Shape {
        return if (self.shapeAt(depth, steps) == .pointer_free) .pointer_free else .other;
    }

    /// The shape of a type that is a container: free of pointers when all its fields are. In an
    /// instance of a generic type, a field typed with a parameter has an unknown type.
    fn containerShapeAt(self: Expr, depth: u32, steps: *u32) Shape {
        if (steps.* == 0) return .other;
        steps.* -= 1;
        const declaration = self.containerWithin(depth) orelse return .other;
        const tree = declaration.file.tree;
        const keyword = if (declaration.node == 0) .keyword_struct else tree.tokenTag(tree.nodeMainToken(@enumFromInt(declaration.node)));
        // The tags of an enum parse as fields whose type is the name of the tag.
        if (keyword == .keyword_enum) return .pointer_free;
        if (keyword == .keyword_opaque) return .other;
        var buffer: [2]Ast.Node.Index = undefined;
        for (declaration.members(&buffer)) |member| {
            const field = tree.fullContainerField(member) orelse continue;
            // So does a field of a tagged union without a payload.
            if (keyword == .keyword_union and field.ast.tuple_like) continue;
            const field_type = field.ast.type_expr.unwrap() orelse return .other;
            if (declaration.file.expr(@intFromEnum(field_type)).shapeAt(depth - 1, steps) != .pointer_free) return .other;
        }
        return .pointer_free;
    }

    /// The container declaration that a type expression denotes: an inline `struct { ... }`, a
    /// named one, a declaration nested in one (`Connection.Tls`), `@This()`, or an imported file.
    pub fn container(self: Expr) ?Container {
        return self.containerWithin(max_depth);
    }

    /// `calls` bounds the generic functions that the answer enters. A declaration can lead back
    /// to itself through one, as in `const A = A.Make(u8);`, so each step into a call takes from
    /// it, while the chain of names inside one call is bounded by `max_depth` alone.
    fn containerWithin(self: Expr, calls: u32) ?Container {
        return self.containerAt(max_depth, calls);
    }

    fn containerAt(self: Expr, depth: u32, calls: u32) ?Container {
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
                return target.containerAt(depth - 1, calls);
            },
            .field_access => {
                const target = self.aliasTargetWithin(depth, calls) orelse return null;
                return target.containerAt(depth - 1, calls);
            },
            .builtin_call_two, .builtin_call_two_comma => {
                if (self.isThis()) return self.file.enclosingContainer(self.node);
                const location = self.file.location orelse return null;
                const imported = location.importedFile(self.importPath() orelse return null) orelse return null;
                return .{ .file = imported, .node = 0 };
            },
            .call, .call_comma, .call_one, .call_one_comma => return self.instantiatedContainer(calls),
            else => return null,
        }
    }

    /// The container that a call of a generic function gives: the one in the last statement of
    /// the body, `return struct { ... };`. The types in it may name the parameters. A function
    /// that has another `return` gives one of several containers, and nothing tells which.
    fn instantiatedContainer(self: Expr, calls: u32) ?Container {
        if (calls == 0) return null;
        const generic = (self.calleeAt(calls - 1) orelse return null).function;
        if (generic.tag() != .fn_decl) return null;
        if (!(returnTypeOf(generic) orelse return null).isTypeKeyword()) return null;
        const tree = generic.file.tree;
        var buffer: [2]Ast.Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, generic.data().node_and_node[1]) orelse return null;
        if (statements.len == 0) return null;
        const last = statements[statements.len - 1];
        if (tree.nodeTag(last) != .@"return" or !generic.returnsOnce()) return null;
        return generic.at(tree.nodeData(last).opt_node.unwrap() orelse return null).containerWithin(calls - 1);
    }

    /// True when the function has one `return` only, without those of the functions in it and
    /// those that call the function itself, as in `if (alignment == null) return List(T, 1);`.
    fn returnsOnce(self: Expr) bool {
        if (self.tag() != .fn_decl) return false;
        var returns: ReturnCounter = .{ .function = self };
        ReturnCounter.visit(self.file.tree, @intFromEnum(self.data().node_and_node[1]), &returns) catch |err| switch (err) {
            error.SecondReturn => return false,
        };
        return returns.count == 1;
    }

    const ReturnCounter = struct {
        function: Expr,
        count: u32 = 0,

        fn visit(tree: *const Ast, node: u32, self: *ReturnCounter) error{SecondReturn}!void {
            if (node == 0) return;
            switch (tree.nodeTag(@enumFromInt(node))) {
                .fn_decl, .test_decl => return,
                .@"return" => {
                    if (self.isSelfCall(tree.nodeData(@enumFromInt(node)).opt_node.unwrap())) return;
                    self.count += 1;
                    if (self.count > 1) return error.SecondReturn;
                },
                else => {},
            }
            try ast_walk.walkChildren(ReturnCounter, tree, node, self, visit);
        }

        fn isSelfCall(self: *const ReturnCounter, value: ?Ast.Node.Index) bool {
            const function = self.function;
            const tree = function.file.tree;
            var buffer: [1]Ast.Node.Index = undefined;
            const call = tree.fullCall(&buffer, value orelse return false) orelse return false;
            if (tree.nodeTag(call.ast.fn_expr) != .identifier) return false;
            const decl = function.file.declOf(@intFromEnum(call.ast.fn_expr)) orelse return false;
            return decl.kind == .container_fn and decl.node == function.node;
        }
    };

    fn isThis(self: Expr) bool {
        const name = type_exprs.builtinCallName(self.file.tree, self.node) orelse return false;
        return std.mem.eql(u8, name, "@This");
    }

    /// The container that `@This()` denotes.
    pub fn thisContainer(self: Expr) ?Container {
        return if (self.isThis()) self.file.enclosingContainer(self.node) else null;
    }

    fn isThisOrAlias(self: Expr) bool {
        var current = self;
        for (0..max_depth) |_| {
            if (current.isThis()) return true;
            current = current.aliasTargetAt(max_depth) orelse return false;
        }
        return false;
    }

    /// True for the type of a number, a slice or an array: `x.name` on such a value never names
    /// a declaration.
    pub fn isWithoutDeclarations(self: Expr) bool {
        const tree = self.file.tree;
        var current = self;
        for (0..max_depth) |_| {
            switch (current.tag()) {
                .array_type, .array_type_sentinel => return true,
                .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => {
                    const ptr = current.file.tree.fullPtrType(@enumFromInt(current.node)) orelse return false;
                    return ptr.size == .slice;
                },
                .identifier => {
                    if (current.isTypeKeyword()) return false;
                    if (isScalarTypeName(tree.tokenSlice(tree.nodeMainToken(@enumFromInt(current.node))))) return true;
                    // The other files are the concern of the caller, which finds their containers.
                    current = current.aliasInit() orelse return false;
                },
                else => return false,
            }
        }
        return false;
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

    /// For a type expression that is a slice, also behind `?T`, `E!T` and aliases: whether
    /// the slice type has a sentinel. Null for every other type, and for a type that does
    /// not resolve.
    pub fn sliceSentinel(self: Expr) ?bool {
        var current = self;
        for (0..max_depth) |_| {
            const tree = current.file.tree;
            switch (current.tag()) {
                .error_union => current = current.at(current.data().node_and_node[1]),
                .optional_type => current = current.at(current.data().node),
                .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => {
                    const ptr = tree.fullPtrType(@enumFromInt(current.node)) orelse return null;
                    return if (ptr.size == .slice) ptr.ast.sentinel != .none else null;
                },
                else => current = current.aliasTargetAt(max_depth) orelse return null,
            }
        }
        return null;
    }

    /// The type of a value without what may wrap it: `T` for `T`, `?T`, `E!T` and `E!?T`.
    pub fn payloadType(self: Expr) Expr {
        const payload = self.errorUnionPayload();
        return payload.optionalChild() orelse payload;
    }

    /// `T` for `?T`, also through aliases (`const Maybe = ?T;`).
    pub fn optionalChild(self: Expr) ?Expr {
        const spelled = self.withoutAliases();
        if (spelled.tag() != .optional_type) return null;
        return spelled.at(spelled.data().node);
    }

    /// `fn f() !T` declares `T` as its return type; only `E!T` has an error union node.
    pub fn errorUnionPayload(self: Expr) Expr {
        const spelled = self.withoutAliases();
        if (spelled.tag() != .error_union) return self;
        return spelled.at(spelled.data().node_and_node[1]);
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
                const holder = self.at(base).containerWithin(depth - 1) orelse return null;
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
        const instance = self.genericCall() orelse return null;
        var buffer: [1]Ast.Node.Index = undefined;
        const call = instance.file.tree.fullCall(&buffer, @enumFromInt(instance.node)) orelse return null;
        return instance.at(call.ast.fn_expr);
    }

    /// The call that gives a type, such as `std.ArrayList(u8)`, also through an alias of the type.
    pub fn genericCall(self: Expr) ?Expr {
        var current = self;
        for (0..max_depth) |_| {
            switch (current.tag()) {
                .identifier, .field_access => current = current.aliasTargetAt(max_depth) orelse return null,
                .call, .call_comma, .call_one, .call_one_comma => return current,
                else => return null,
            }
        }
        return null;
    }

    /// The name that the `receiver_type` of a config model is compared with, for the value before
    /// the dot of a method call: its declared type as the source spells it, without a pointer
    /// (`sink: *Sink` is a `Sink`) and without the arguments of a generic type
    /// (`std.ArrayList(T)` is a `std.ArrayList`). `@This()` and an alias of it, such as `Self`,
    /// stand for the name of the container. Null when the type is unknown or has no name.
    pub fn receiverTypeName(self: Expr) ?[]const u8 {
        const receiver_type = self.accessedTypeAt(max_depth) orelse return null;
        const name = switch (receiver_type.tag()) {
            .call, .call_comma, .call_one, .call_one_comma => receiver_type.genericFunction() orelse return null,
            else => receiver_type,
        };
        if (name.isThisOrAlias()) {
            if (name.container()) |holder| {
                if (holder.declaredName()) |declared_name| return declared_name;
            }
        }
        const tree = name.file.tree;
        if (storageRoot(tree, name.node) == null) return null;
        return tree.getNodeSource(@enumFromInt(name.node));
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

    /// True when the expression names a part of `std`, `builtin` or a `@cImport`, such as
    /// `std.mem`, or is a value of a type that one of them declares: `list` for
    /// `list: std.ArrayList(u8)`. A field of such a value, or the result of a call, can still
    /// have a type of the project.
    pub fn isFromOutside(self: Expr) bool {
        if (self.isOutsideName(max_depth)) return true;
        if (self.declaredType()) |declared| {
            return declared.payloadType().pointeeOrSelf().isOutsideName(max_depth);
        }
        // `var list = std.ArrayList(u8).init(gpa);`
        const tree = self.file.tree;
        const decl = self.file.varDeclOf(self.node) orelse return false;
        var value = self.at(decl.ast.init_node.unwrap() orelse return false);
        if (value.tag() == .@"try") value = value.at(value.data().node);
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, @enumFromInt(value.node)) orelse return false;
        if (tree.nodeTag(call.ast.fn_expr) != .field_access) return false;
        const base, const name_token = tree.nodeData(call.ast.fn_expr).node_and_token;
        return std.mem.startsWith(u8, tree.tokenSlice(name_token), "init") and self.at(base).isOutsideName(max_depth);
    }

    fn isOutsideName(self: Expr, depth: u32) bool {
        if (depth == 0) return false;
        const tree = self.file.tree;
        switch (self.tag()) {
            .identifier => return (self.aliasInit() orelse return false).isOutsideName(depth - 1),
            .field_access => {
                const base = self.at(self.data().node_and_token[0]);
                // `std.EnumArray(E, V).Value` is a type of the caller.
                return base.isOutsideName(depth - 1) and !base.isCallOrAliasOfCall();
            },
            .call, .call_comma, .call_one, .call_one_comma => {
                // Only a function that returns a type has a TitleCase name.
                var buffer: [1]Ast.Node.Index = undefined;
                const call = tree.fullCall(&buffer, @enumFromInt(self.node)) orelse return false;
                const name_token = tree.lastToken(call.ast.fn_expr);
                // `std.meta.Child(P)` gives a type of the caller back.
                if (self.at(call.ast.fn_expr).isInStdMeta()) return false;
                return std.ascii.isUpper(tree.tokenSlice(name_token)[0]) and self.at(call.ast.fn_expr).isOutsideName(depth - 1);
            },
            else => {
                if (std.mem.eql(u8, type_exprs.builtinCallName(tree, self.node) orelse "", "@cImport")) return true;
                const import_path = self.importPath() orelse return false;
                return std.mem.eql(u8, import_path, "std") or std.mem.eql(u8, import_path, "builtin");
            },
        }
    }

    fn isCallOrAliasOfCall(self: Expr) bool {
        var current = self;
        for (0..max_depth) |_| {
            if (call_utils.isCallNode(current.tag())) return true;
            current = current.aliasInit() orelse return false;
        }
        return true;
    }

    /// True for a function of `std.meta`, also through an alias of the function.
    fn isInStdMeta(self: Expr) bool {
        var current = self;
        for (0..max_depth) |_| {
            if (current.tag() == .field_access) return current.at(current.data().node_and_token[0]).isStdPath(&.{"meta"});
            current = current.aliasInit() orelse return false;
        }
        return true;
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

/// The token with the name of a field, a variable or a function. Null for any other member.
fn memberNameToken(tree: *const Ast, member: Ast.Node.Index) ?Ast.TokenIndex {
    if (tree.fullContainerField(member)) |field| {
        // A field of an enum has no type, so the parser takes its name for the type of a tuple field.
        return if (tree.tokenTag(field.ast.main_token) == .identifier) field.ast.main_token else null;
    }
    if (tree.fullVarDecl(member)) |full| return full.ast.mut_token + 1;
    var buffer: [1]Ast.Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, member) orelse return null;
    return proto.name_token;
}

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
    const fixed = [_][]const u8{ "bool", "usize", "isize", "f16", "f32", "f64", "f80", "f128", "comptime_int", "comptime_float", "c_char", "c_short", "c_ushort", "c_int", "c_uint", "c_long", "c_ulong", "c_longlong", "c_ulonglong", "c_longdouble", "void", "noreturn", "anyerror", "type" };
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

test "a receiver is named by its declared type without pointer and generic arguments" {
    var file = TestFile.init(
        \\const std = @import("std");
        \\const Sink = struct {};
        \\const Owner = struct { sink: Sink, list: *std.ArrayList(u8) };
        \\fn f(sink: *Sink, optional: ?*Sink, owner: *Owner, many: []Sink, any: anytype) void {
        \\    const local = Sink{};
        \\    const from_local = local;
        \\    const from_param = sink;
        \\    const from_optional = optional.?;
        \\    const from_field = owner.sink;
        \\    const from_generic = owner.list;
        \\    const from_slice = many;
        \\    const from_anytype = any;
        \\}
    );
    defer file.deinit();

    const cases = [_]struct { name: []const u8, expected: ?[]const u8 }{
        .{ .name = "from_local", .expected = "Sink" },
        .{ .name = "from_param", .expected = "Sink" },
        .{ .name = "from_optional", .expected = "Sink" },
        .{ .name = "from_field", .expected = "Sink" },
        .{ .name = "from_generic", .expected = "std.ArrayList" },
        .{ .name = "from_slice", .expected = null },
        .{ .name = "from_anytype", .expected = null },
    };
    for (cases) |case| {
        try std.testing.expectEqualDeep(case.expected, (try file.value(case.name)).receiverTypeName());
    }
}

test "a receiver is named through pointers, captures and generic instances" {
    var file = TestFile.init(
        \\const Sink = struct {
        \\    const empty: Sink = .{};
        \\};
        \\fn Pool(comptime T: type) type {
        \\    return struct {
        \\        item: T,
        \\        sink: Sink,
        \\        fn init() @This() {}
        \\        fn makeSink(_: *@This()) Sink {}
        \\    };
        \\}
        \\fn fallible() !?Sink {}
        \\fn f(sink: *Sink, optional: ?*Sink, many: []Sink, pool: *Pool(u8)) void {
        \\    var local = Sink{};
        \\    const pointer = &local;
        \\    const from_pointer = pointer;
        \\    const from_deref = sink.*;
        \\    const from_pointer_deref = pointer.*;
        \\    const from_constant = Sink.empty;
        \\    const from_instance_field = pool.sink;
        \\    const from_instance_method = pool.makeSink();
        \\    const from_instance_init = Pool(u8).init();
        \\    if (optional) |captured| {
        \\        const from_if = captured;
        \\    }
        \\    while (optional) |captured| {
        \\        const from_while = captured;
        \\    }
        \\    for (0.., many) |index, *element| {
        \\        const from_index = index;
        \\        const from_element = element;
        \\    }
        \\    if (fallible()) |captured| {
        \\        const from_payload = captured;
        \\        const from_nested_payload = captured.?;
        \\    } else |err| {
        \\        const from_error = err;
        \\    }
        \\}
        \\const instance = struct {
        \\    fn f(self: @This()) void {
        \\        const from_unnamed = self;
        \\    }
        \\}{};
    );
    defer file.deinit();

    const cases = [_]struct { name: []const u8, expected: ?[]const u8 }{
        .{ .name = "from_pointer", .expected = "Sink" },
        .{ .name = "from_deref", .expected = "Sink" },
        .{ .name = "from_pointer_deref", .expected = "Sink" },
        .{ .name = "from_constant", .expected = "Sink" },
        .{ .name = "from_instance_field", .expected = "Sink" },
        .{ .name = "from_instance_method", .expected = "Sink" },
        .{ .name = "from_instance_init", .expected = "Pool" },
        .{ .name = "from_if", .expected = "Sink" },
        .{ .name = "from_while", .expected = "Sink" },
        .{ .name = "from_index", .expected = null },
        .{ .name = "from_element", .expected = "Sink" },
        .{ .name = "from_payload", .expected = null },
        .{ .name = "from_nested_payload", .expected = "Sink" },
        .{ .name = "from_error", .expected = null },
        .{ .name = "from_unnamed", .expected = null },
    };
    for (cases) |case| {
        errdefer std.debug.print("receiver: {s}\n", .{case.name});
        try std.testing.expectEqualDeep(case.expected, (try file.value(case.name)).receiverTypeName());
    }
}

test "a declaration that leads back to itself through a generic call has no container" {
    var file = TestFile.init(
        \\const A = A.Make(u8);
        \\const B = Make(B);
        \\fn Make(comptime T: type) type {
        \\    return Make(T);
        \\}
        \\const from_a = A.init();
        \\const from_b = B.init();
    );
    defer file.deinit();

    try std.testing.expectEqual(null, (try file.value("from_a")).declaredType());
    try std.testing.expectEqual(null, (try file.value("from_b")).declaredType());
}

test "a receiver typed with @This() is named by its container" {
    var file = TestFile.init(
        \\const File = @This();
        \\const Sink = struct {
        \\    const Self = @This();
        \\    const Alias = Self;
        \\    fn f(self: *Self, this: *const @This(), alias: *Alias) void {
        \\        const from_self = self;
        \\        const from_alias = alias;
        \\        const from_this = this;
        \\    }
        \\};
        \\const Packed = packed struct {
        \\    const Self = @This();
        \\    fn f(self: Self) void {
        \\        const from_packed = self;
        \\    }
        \\};
        \\fn Generic(comptime T: type) type {
        \\    return struct {
        \\        const Self = @This();
        \\        value: T,
        \\        fn f(self: *Self) void {
        \\            const from_generic = self;
        \\        }
        \\    };
        \\}
        \\fn f(file: *File, this: *@This(), other: *Sink.Self) void {
        \\    const from_file = file;
        \\    const from_file_this = this;
        \\    const from_outside = other;
        \\}
    );
    defer file.deinit();

    const cases = [_]struct { name: []const u8, expected: ?[]const u8 }{
        .{ .name = "from_self", .expected = "Sink" },
        .{ .name = "from_this", .expected = "Sink" },
        .{ .name = "from_alias", .expected = "Sink" },
        .{ .name = "from_packed", .expected = "Packed" },
        .{ .name = "from_generic", .expected = "Generic" },
        .{ .name = "from_file", .expected = "File" },
        .{ .name = "from_file_this", .expected = null },
        .{ .name = "from_outside", .expected = "Sink" },
    };
    for (cases) |case| {
        try std.testing.expectEqualDeep(case.expected, (try file.value(case.name)).receiverTypeName());
    }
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

test "a variable holds its value, a pointer, a slice, or something unknown" {
    var file = TestFile.init(
        \\const std = @import("std");
        \\const Node = struct { count: u32 };
        \\const Maybe = ?*Node;
        \\const Fallible = anyerror!*Node;
        \\fn make() !Node {}
        \\fn maybe() Maybe {}
        \\fn fallible() Fallible {}
        \\fn array() anyerror!*[4]u8 {}
        \\fn create(comptime T: type) T {}
        \\const alias = make;
        \\fn same(x: anytype) @TypeOf(x) {}
        \\fn f(node: *Node, slice: []u8, any: anytype) !void {
        \\    const v1 = try alias();
        \\    const v2 = .{ .count = 1 };
        \\    const v3 = [_]u8{0} ++ any.tail;
        \\    const v4 = any.get() catch Node{ .count = 1 };
        \\    const v5 = create(Node);
        \\    const v6 = std.mem.zeroes(Node);
        \\    const p1 = try fallible();
        \\    const p2 = maybe() orelse node;
        \\    const p3 = create(*Node);
        \\    const p4 = "a" ++ "b";
        \\    const s1 = array() catch slice;
        \\    const s2 = blk: { break :blk slice; };
        \\    const v7 = "abc".*;
        \\    const v8 = @as(@TypeOf(v2), undefined);
        \\    const v9 = same(v2);
        \\    const v10 = @as(std.atomic.Value(u32), .init(0));
        \\    const p5 = try (if (slice.len == 0) fallible() else fallible());
        \\    const p6 = (if (slice.len == 0) maybe() else null) orelse return;
        \\    const p7 = same(node);
        \\    const u4 = @as(std.os.windows.PWSTR, any.wide);
        \\    const u5 = @as(std.meta.Child(@TypeOf(any)), any.*);
        \\    const u1 = any.get();
        \\    const u2 = any.*;
        \\    const u3 = if (slice.len == 0) any.get() else any.other();
        \\}
    );
    defer file.deinit();
    const names = [_][]const u8{ "v1", "v2", "v3", "v4", "v5", "v6", "v7", "v8", "v9", "v10", "p1", "p2", "p3", "p4", "p5", "p6", "p7", "s1", "s2", "u1", "u2", "u3", "u4", "u5" };
    for (names) |name| {
        errdefer std.debug.print("variable: {s}\n", .{name});
        const expected: Holding = switch (name[0]) {
            'v' => .value,
            'p' => .pointer,
            's' => .slice,
            else => .unknown,
        };
        try std.testing.expectEqual(expected, (try file.value(name)).holding());
    }
}

test "wrappers, enums and unions are pointer-free when what they hold is" {
    var file = TestFile.init(
        \\const Mode = enum { fast, slow };
        \\const Kind = union(enum) { count: u32, none };
        \\const PointerKind = union(enum) { bytes: []u8, none };
        \\const Wrapped = struct { a: ?u32, b: error{Bad}!u8, c: Mode, d: Kind, e: @Vector(4, u8), f: void };
        \\const OptionalPointer = struct { a: ?*u32 };
        \\const FalliblePointer = struct { a: anyerror![]u8 };
        \\const Vectors = struct { a: @Vector(4, *u8) };
        \\const Tuple = struct { u32, []u8 };
        \\const Scalars = struct { u32, Mode };
        \\const Handle = opaque {};
        \\fn Generic(comptime T: type) type { return struct { a: u32, b: T }; }
        \\fn Counted(comptime T: type) type { return struct { a: u32, const Item = T; }; }
        \\fn Either(comptime borrowed: bool) type { if (borrowed) return struct { bytes: []u8 }; return struct { len: usize }; }
        \\const Instance = Generic(u8);
        \\fn Wrap(comptime borrowed: bool) type { return Either(borrowed); }
        \\fn Again(comptime T: type, comptime n: ?u8) type { if (n == null) return Again(T, 1); return struct { a: u32 }; }
        \\const Early = Either(true);
        \\const Wrapped2 = Wrap(true);
        \\const Recursive = Again(u8, null);
        \\const CountedInstance = Counted([]u8);
        \\const Outer = struct { n: u32, const Self = @This(); const Alias = Self; };
        \\const self = Outer.Self;
        \\const alias = Outer.Alias;
    );
    defer file.deinit();
    for ([_][]const u8{ "Mode", "Kind", "Wrapped", "Scalars", "CountedInstance", "Recursive", "self", "alias" }) |name| {
        errdefer std.debug.print("type: {s}\n", .{name});
        try std.testing.expectEqual(Shape.pointer_free, (try file.value(name)).shape());
    }
    for ([_][]const u8{ "PointerKind", "OptionalPointer", "FalliblePointer", "Vectors", "Tuple", "Handle", "Instance", "Early", "Wrapped2" }) |name| {
        errdefer std.debug.print("type: {s}\n", .{name});
        try std.testing.expectEqual(Shape.other, (try file.value(name)).shape());
    }
}

test "the number of fields does not bound the shape of a type" {
    comptime var code: [:0]const u8 = "const Regs = struct {";
    inline for (0..300) |_| code = code ++ " a: u32,";
    var file = TestFile.init(code ++ " };");
    defer file.deinit();
    try std.testing.expectEqual(Shape.pointer_free, (try file.value("Regs")).shape());
}

test "the shape of deeply nested generic instances is bounded" {
    comptime var code: [:0]const u8 = "fn G0(comptime T: type) type { return struct { const Item = T; a: u8 }; }\nconst top = G7(u8);\n";
    inline for (1..8) |level| {
        const name = std.fmt.comptimePrint("G{d}(T)", .{level - 1});
        code = code ++ std.fmt.comptimePrint("fn G{d}(comptime T: type) type {{ return struct {{ a: {s}, b: {s}, c: {s}, d: {s}, e: {s}, f: {s}, g: {s}, h: {s} }}; }}\n", .{ level, name, name, name, name, name, name, name, name });
    }
    var file = TestFile.init(code);
    defer file.deinit();
    const top = try file.value("top");
    var steps: u32 = 256;
    try std.testing.expectEqual(Shape.other, top.shapeAt(max_depth, &steps));
    try std.testing.expectEqual(Shape.other, top.shape());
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

test "a call that never returns is known by the declared type or the standard library path" {
    var file = TestFile.init(
        \\const std = @import("std");
        \\const fatal = std.process.fatal;
        \\const own = struct {
        \\    fn exit() void {}
        \\    fn stop() noreturn { unreachable; }
        \\};
        \\fn die() noreturn { @panic("die"); }
        \\fn exec() !noreturn { return error.Failed; }
        \\fn f() void {
        \\    const a = die();
        \\    const b = own.stop();
        \\    const c = std.process.exit(1);
        \\    const d = fatal("no", .{});
        \\    const e = @panic("no");
        \\    const g = own.exit();
        \\    const h = exec();
        \\    const i = std.debug.print("no", .{});
        \\    const j = @intCast(1);
        \\    const k = std.process;
        \\}
    );
    defer file.deinit();
    for ([_][]const u8{ "a", "b", "c", "d", "e" }) |name| try std.testing.expect((try file.value(name)).isNoReturnCall());
    for ([_][]const u8{ "g", "h", "i", "j", "k" }) |name| try std.testing.expect(!(try file.value(name)).isNoReturnCall());
}

test "the innermost container and the members of a file come from its index" {
    const code =
        \\const A = struct {
        \\    a: u8,
        \\    const B = enum { red, fn inB() void { _ = @This(); } const red = 1; };
        \\    fn proto() void;
        \\    fn proto() void {}
        \\    fn inA() void { _ = @This(); }
        \\};
        \\fn inFile() void { _ = @This(); }
    ;
    var source = @import("../source.zig").Source.init(std.testing.allocator, "test.zig", code);
    defer source.deinit();
    const file = try source.semantics();

    var found: [3][]const u8 = undefined;
    var count: usize = 0;
    for (file.tree.nodes.items(.tag), 0..) |_, node| {
        if (!file.expr(@intCast(node)).isThis()) continue;
        const container = file.expr(@intCast(node)).container() orelse return error.TestUnexpectedResult;
        for ([_][]const u8{ "inA", "inB", "inFile" }) |name| {
            if (container.function(name) != null) {
                found[count] = name;
                count += 1;
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 3), count);
    std.mem.sort([]const u8, &found, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    for ([_][]const u8{ "inA", "inB", "inFile" }, found) |expected, actual| try std.testing.expectEqualStrings(expected, actual);

    const root: Container = .{ .file = file, .node = 0 };
    const a = (root.aliasInit("A") orelse return error.TestUnexpectedResult).container() orelse return error.TestUnexpectedResult;
    try std.testing.expect(a.fieldType("a") != null and a.varDecl("a") == null);
    try std.testing.expect(a.function("proto") != null);
    const b = (a.aliasInit("B") orelse return error.TestUnexpectedResult).container() orelse return error.TestUnexpectedResult;
    // A field and a declaration of an enum can have the same name.
    try std.testing.expect(b.hasMember("red") and b.varDecl("red") != null and b.fieldType("red") == null);
    try std.testing.expect(!b.hasMember("a"));
}
