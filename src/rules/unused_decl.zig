const std = @import("std");
const Rule = @import("../rule.zig").Rule;
const RuleError = @import("../rule.zig").RuleError;
const Diagnostic = @import("../rule.zig").Diagnostic;
const Source = @import("../source.zig").Source;
const bindings_mod = @import("../bindings.zig");
const types = @import("../semantic/types.zig");
const call_utils = @import("../analysis/call_utils.zig");

const Ast = std.zig.Ast;

/// Rule that detects unused const/var declarations and functions.
///
/// This rule scans declarations (const, var, fn) at both file-level and inside
/// nested containers (structs, enums, unions) that are not exported (not marked
/// as `pub`, `export`, or `extern`) and checks if they are used elsewhere in
/// their scope. Declarations that are never referenced are reported as warnings.
///
/// A use is an identifier that resolves to the declaration, a member access that may name
/// it, or a decl literal.
pub const UnusedDeclRule = struct {
    pub const rule: Rule = Rule{
        .name = "unused-decl",
        .default_severity = .warning,
        .checkFn = check,
    };

    const DeclInfo = struct {
        id: bindings_mod.DeclId,
        name: []const u8,
        name_token: u32,
        is_function: bool,
        owner: types.Container,
    };

    /// Kind of declaration for more descriptive diagnostic messages.
    const DeclKind = enum {
        function,
        type_decl, // struct, enum, union
        constant,
        variable,
        declaration, // fallback when kind cannot be determined
    };

    /// Classify a declaration using the declaration index for better diagnostics.
    fn classifyDecl(src: *Source, tree: *const Ast, decl: DeclInfo) DeclKind {
        if (decl.is_function) return .function;
        if (decl.owner.node != 0) return .declaration;

        // Try to get type info from the declaration index
        const indexed_decl = src.findDecl(decl.name) orelse {
            // Not in the index, use basic classification
            return .declaration;
        };

        // The index describes the type of an annotated value: such a declaration is a type only
        // when the annotation is `type`.
        if (isAnnotatedValue(tree, indexed_decl.ast_node)) return if (indexed_decl.is_const) .constant else .variable;

        // Check if it's a type
        switch (indexed_decl.type_info.kind) {
            .@"struct", .@"enum", .@"union", .type_type, .function => return .type_decl,
            else => {},
        }

        // It's a value
        if (indexed_decl.is_const) return .constant;
        return .variable;
    }

    fn isAnnotatedValue(tree: *const Ast, decl_node: ?u32) bool {
        const full = tree.fullVarDecl(@enumFromInt(decl_node orelse return false)) orelse return false;
        const type_node = full.ast.type_node.unwrap() orelse return false;
        return !std.mem.eql(u8, tree.getNodeSource(type_node), "type");
    }

    /// Get a human-readable description for a declaration kind.
    fn declKindDescription(kind: DeclKind) []const u8 {
        return switch (kind) {
            .function => "Function",
            .type_decl => "Type",
            .constant => "Constant",
            .variable => "Variable",
            .declaration => "Declaration",
        };
    }

    fn check(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
    ) RuleError!void {
        const file = try src.semantics();
        const token_starts = file.tree.tokens.items(.start);

        var member_uses = try MemberUses.init(allocator, file);
        defer member_uses.deinit(allocator);

        for (0..file.bindings.declCount()) |index| {
            const decl = privateMember(file, @enumFromInt(index)) orelse continue;
            if (isSpecialName(decl.name)) continue;
            if (file.bindings.useCount(decl.id) > 0 or member_uses.includes(file, decl)) continue;
            if (isDefinedAgain(file, decl)) continue;

            const start = token_starts[decl.name_token];
            const range = try src.byteRangeToSourceRange(start, start + decl.name.len);
            const message = try std.fmt.allocPrint(
                allocator,
                "{s} '{s}' is never used",
                .{ declKindDescription(classifyDecl(src, file.tree, decl)), decl.name },
            );
            defer allocator.free(message);

            const diag = try Diagnostic.init(allocator, src.getFilePath(), rule.name, .warning, message, range);
            try diagnostics.append(allocator, diag);
        }
    }

    /// The declaration, when it is a member of a container that is not `pub`, `export` or `extern`.
    fn privateMember(file: *const types.File, id: bindings_mod.DeclId) ?DeclInfo {
        const tree = file.tree;
        const decl = file.bindings.decl(id);
        switch (decl.kind) {
            .container_var => {
                const full = tree.fullVarDecl(@enumFromInt(decl.node)) orelse return null;
                if (full.visib_token != null or full.extern_export_token != null) return null;
            },
            .container_fn => {
                var buffer: [1]Ast.Node.Index = undefined;
                const proto = tree.fullFnProto(&buffer, @enumFromInt(decl.node)) orelse return null;
                if (proto.visib_token != null) return null;
                if (proto.extern_export_inline_token) |token| switch (tree.tokenTag(token)) {
                    .keyword_extern, .keyword_export => return null,
                    else => {},
                };
            },
            .local_var, .param, .capture => return null,
        }
        return .{
            .id = id,
            .name = tree.tokenSlice(decl.name_token),
            .name_token = decl.name_token,
            .is_function = decl.kind == .container_fn,
            .owner = .{ .file = file, .node = file.bindings.scope(decl.scope).node },
        };
    }

    /// True for a prototype without a body when the container also declares the function again;
    /// the uses then belong to the later declaration.
    fn isDefinedAgain(file: *const types.File, decl: DeclInfo) bool {
        const node = file.bindings.decl(decl.id).node;
        if (!decl.is_function or file.tree.nodeTag(@enumFromInt(node)) == .fn_decl) return false;
        const scope = file.bindings.decl(decl.id).scope;
        for (@intFromEnum(decl.id) + 1..file.bindings.declCount()) |index| {
            const other = file.bindings.decl(@enumFromInt(index));
            if (other.scope == scope and std.mem.eql(u8, file.tree.tokenSlice(other.name_token), decl.name)) return true;
        }
        return false;
    }

    fn isSpecialName(name: []const u8) bool {
        if (name.len > 0 and name[0] == '_') return true;
        if (std.mem.eql(u8, name, "main")) return true;
        if (std.mem.eql(u8, name, "panic")) return true;
        return false;
    }

    /// The places of a file that name a member without a name lookup: `base.member`, and the
    /// literal `.member`, which may be a decl literal.
    const MemberUses = struct {
        /// The field accesses by the name of the member.
        accesses: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty,
        literals: std.StringHashMapUnmanaged(void) = .empty,

        fn init(allocator: std.mem.Allocator, file: *const types.File) std.mem.Allocator.Error!MemberUses {
            const tree = file.tree;
            var self: MemberUses = .{};
            errdefer self.deinit(allocator);
            for (tree.nodes.items(.tag), 0..) |tag, node| {
                switch (tag) {
                    .field_access => {
                        const name_token = tree.nodeData(@enumFromInt(node)).node_and_token[1];
                        const entry = try self.accesses.getOrPut(allocator, memberName(tree, name_token));
                        if (!entry.found_existing) entry.value_ptr.* = .empty;
                        try entry.value_ptr.append(allocator, @intCast(node));
                    },
                    .enum_literal => try self.literals.put(allocator, memberName(tree, tree.nodeMainToken(@enumFromInt(node))), {}),
                    else => {},
                }
            }
            return self;
        }

        fn deinit(self: *MemberUses, allocator: std.mem.Allocator) void {
            var lists = self.accesses.valueIterator();
            while (lists.next()) |list| list.deinit(allocator);
            self.accesses.deinit(allocator);
            self.literals.deinit(allocator);
        }

        fn includes(self: *const MemberUses, file: *const types.File, decl: DeclInfo) bool {
            const name = bindings_mod.normalizeName(decl.name);
            if (self.accesses.get(name)) |accesses| {
                for (accesses.items) |access| {
                    if (mayAccess(file, access, decl)) return true;
                }
            }
            return self.literals.contains(name) and mayBeDeclLiteral(file, decl);
        }
    };

    fn memberName(tree: *const Ast, token: Ast.TokenIndex) []const u8 {
        return bindings_mod.normalizeName(tree.tokenSlice(token));
    }

    /// True when the field access `node`, which has the name of `decl`, may name `decl`.
    fn mayAccess(file: *const types.File, node: u32, decl: DeclInfo) bool {
        const base = file.expr(node).at(file.expr(node).data().node_and_token[0]);
        const accessed = if (base.declaredType()) |base_type|
            base_type.pointeeOrSelf().container()
        else
            base.container();
        if (accessed) |container| {
            if (container.eql(decl.owner)) return true;
        }

        if (decl.owner.node == 0) {
            // A value of a type that does not resolve may be an instance of the file's struct.
            return accessed == null and fileHasFields(file) and !isInImport(base);
        }

        const tree = file.tree;
        const owner: Ast.Node.Index = @enumFromInt(decl.owner.node);
        const token = tree.nodeMainToken(@enumFromInt(node));
        if (token >= tree.firstToken(owner) and token <= tree.lastToken(owner)) return true;
        if (decl.is_function) return true;
        const owner_name = containerName(file, decl.owner.node) orelse return true;
        return mentionsName(base, owner_name);
    }

    /// `.name` yields a member of the type that the context expects, so it can only name a
    /// declaration whose value, or whose result, is an instance of the container that holds it.
    fn mayBeDeclLiteral(file: *const types.File, decl: DeclInfo) bool {
        const node = file.bindings.decl(decl.id).node;
        const type_expr = if (decl.is_function) blk: {
            var buffer: [1]Ast.Node.Index = undefined;
            const proto = file.tree.fullFnProto(&buffer, @enumFromInt(node)) orelse return false;
            break :blk file.expr(@intFromEnum(proto.ast.return_type.unwrap() orelse return false));
        } else blk: {
            const full = file.tree.fullVarDecl(@enumFromInt(node)) orelse return false;
            if (full.ast.type_node.unwrap()) |type_node| break :blk file.expr(@intFromEnum(type_node));
            const value = file.expr(@intFromEnum(full.ast.init_node.unwrap() orelse return false));
            break :blk value.valueType() orelse return call_utils.isCallNode(value.tag());
        };
        const instance = type_expr.payloadType();
        if (instance.container()) |container| return container.eql(decl.owner);
        // An instance of a generic type may be the container that the generic function returns.
        return call_utils.isCallNode(instance.tag());
    }

    fn fileHasFields(file: *const types.File) bool {
        for (file.tree.rootDecls()) |member| {
            if (file.tree.fullContainerField(member) != null) return true;
        }
        return false;
    }

    /// True for a namespace of another file, such as `std.posix`, also through an alias.
    fn isInImport(expr: types.Expr) bool {
        var current = expr;
        for (0..types.max_depth) |_| {
            switch (current.tag()) {
                .identifier => current = current.aliasInit() orelse return false,
                .field_access => current = current.at(current.data().node_and_token[0]),
                else => return current.importPath() != null,
            }
        }
        return false;
    }

    /// The name of the variable that the container is assigned to: `S` in `const S = struct {};`.
    fn containerName(file: *const types.File, container_node: u32) ?[]const u8 {
        for (0..file.bindings.declCount()) |index| {
            const decl = file.bindings.decl(@enumFromInt(index));
            switch (decl.kind) {
                .container_var, .local_var => {},
                .container_fn, .param, .capture => continue,
            }
            const full = file.tree.fullVarDecl(@enumFromInt(decl.node)) orelse continue;
            const init_node = full.ast.init_node.unwrap() orelse continue;
            if (@intFromEnum(init_node) == container_node) return memberName(file.tree, decl.name_token);
        }
        return null;
    }

    /// True when `name` is a part of the chain `a.b.c`.
    fn mentionsName(expr: types.Expr, name: []const u8) bool {
        const tree = expr.file.tree;
        var current = expr;
        while (true) {
            switch (current.tag()) {
                .identifier => return std.mem.eql(u8, memberName(tree, tree.nodeMainToken(@enumFromInt(current.node))), name),
                .field_access => {
                    const base, const name_token = current.data().node_and_token;
                    if (std.mem.eql(u8, memberName(tree, name_token), name)) return true;
                    current = current.at(base);
                },
                else => return false,
            }
        }
    }
};
