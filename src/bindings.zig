const std = @import("std");
const compat = @import("compat.zig");
const ast_walk = @import("ast_walk.zig");

const Ast = std.zig.Ast;

/// Index of a declaration in `Bindings`.
pub const DeclId = enum(u32) { _ };

/// Index of a scope in `Bindings`.
pub const ScopeId = enum(u32) {
    /// The file: the container that holds the root declarations.
    root = 0,
    _,
};

const OptionalDeclId = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    fn unwrap(self: OptionalDeclId) ?DeclId {
        return if (self == .none) null else @enumFromInt(@intFromEnum(self));
    }
};

pub const Decl = struct {
    kind: Kind,
    /// Token of the declared name. It identifies the declaration in the file.
    name_token: Ast.TokenIndex,
    /// The node that declares the name: the variable declaration, the `fn_decl` (or the
    /// prototype of a function without a body), the function of a parameter, or the `if`,
    /// `while`, `for`, switch case, `catch` or `errdefer` of a capture.
    node: u32,
    /// The scope that the name is declared in.
    scope: ScopeId,
    outer: OptionalDeclId,
    use_count: u32,

    pub const Kind = enum {
        /// `const` or `var` member of a container, the file included.
        container_var,
        /// Function member of a container, with or without a body.
        container_fn,
        /// `const` or `var` statement of a block, also inside a destructuring declaration.
        local_var,
        param,
        /// Payload or error capture: `|x|`, `|*x|`, `|x, i|`.
        capture,
    };
};

pub const Scope = struct {
    kind: Kind,
    /// The container (0 for the file), the `fn_decl` or function prototype, the block, or the
    /// node whose captures the scope holds.
    node: u32,
    /// Null for the file only.
    parent: ?ScopeId,

    pub const Kind = enum { container, function, block, capture };
};

/// The lexical name bindings of one file: every declaration, the scope it is declared in, and
/// the declaration that each identifier expression refers to.
///
/// The members of a container are visible in the whole container, before and after their
/// declaration; every other name is visible from the end of its declaration to the end of its
/// scope. A nested function or container sees the names of the scopes around it, which is what
/// lets it capture a `comptime` parameter of an outer function. Names are compared without the
/// `@"..."` quoting. `_` declares nothing.
///
/// The result is syntactic: it does not know which names come into a file through
/// `usingnamespace`, and it does not look through field accesses. An identifier with no
/// declaration in the file (a primitive type, `undefined`, a builtin value) resolves to null.
pub const Bindings = struct {
    allocator: std.mem.Allocator,
    decls: std.ArrayList(Decl),
    scopes: std.ArrayList(Scope),
    /// Indexed by AST node. Only identifier nodes have an entry other than `.none`.
    refs: []OptionalDeclId,

    pub fn init(allocator: std.mem.Allocator, tree: *const Ast) std.mem.Allocator.Error!Bindings {
        var self: Bindings = .{
            .allocator = allocator,
            .decls = .empty,
            .scopes = .empty,
            .refs = &.{},
        };
        errdefer self.deinit();

        self.refs = try allocator.alloc(OptionalDeclId, tree.nodes.len);
        @memset(self.refs, .none);
        try self.scopes.append(allocator, .{ .kind = .container, .node = 0, .parent = null });

        var builder: Builder = .{
            .bindings = &self,
            .tree = tree,
            .tags = tree.nodes.items(.tag),
            .datas = tree.nodes.items(.data),
            .main_tokens = tree.nodes.items(.main_token),
            .token_tags = tree.tokens.items(.tag),
        };
        defer builder.deinit();
        try builder.scanMembers(tree.rootDecls(), false);

        return self;
    }

    pub fn deinit(self: *Bindings) void {
        self.decls.deinit(self.allocator);
        self.scopes.deinit(self.allocator);
        self.allocator.free(self.refs);
    }

    /// The declaration that the identifier expression `identifier_node` refers to.
    pub fn resolve(self: *const Bindings, identifier_node: u32) ?DeclId {
        if (identifier_node >= self.refs.len) return null;
        return self.refs[identifier_node].unwrap();
    }

    pub fn decl(self: *const Bindings, id: DeclId) Decl {
        return self.decls.items[@intFromEnum(id)];
    }

    /// Declarations are numbered from 0 in the order of their appearance in the file, except
    /// that the members of a container come before the names declared inside those members.
    pub fn declCount(self: *const Bindings) u32 {
        return @intCast(self.decls.items.len);
    }

    pub fn scope(self: *const Bindings, id: ScopeId) Scope {
        return self.scopes.items[@intFromEnum(id)];
    }

    /// Number of identifier expressions that refer to the declaration. A use inside the
    /// declaration itself, such as a recursive call, counts.
    pub fn useCount(self: *const Bindings, id: DeclId) u32 {
        return self.decls.items[@intFromEnum(id)].use_count;
    }

    /// The declaration of the same name that was visible where `id` is declared, which `id`
    /// hides for the rest of its scope. Follow it repeatedly to list every such declaration,
    /// innermost first.
    pub fn outerDecl(self: *const Bindings, id: DeclId) ?DeclId {
        return self.decls.items[@intFromEnum(id)].outer.unwrap();
    }

    /// Whether `id` is a `const` or `var` at the top level of the file.
    pub fn isRootVar(self: *const Bindings, id: DeclId) bool {
        const declaration = self.decl(id);
        return declaration.kind == .container_var and declaration.scope == .root;
    }

    /// The node of the innermost function around the scope `id`, or null when the scope is not
    /// inside a function.
    pub fn enclosingFunction(self: *const Bindings, id: ScopeId) ?u32 {
        var current: ?ScopeId = id;
        while (current) |scope_id| {
            const current_scope = self.scope(scope_id);
            if (current_scope.kind == .function) return current_scope.node;
            current = current_scope.parent;
        }
        return null;
    }

    /// The innermost container scope around `id`, or `id` itself when it is one.
    pub fn enclosingContainer(self: *const Bindings, id: ScopeId) ScopeId {
        var current = id;
        while (true) {
            const current_scope = self.scope(current);
            if (current_scope.kind == .container) return current;
            // Only the file has no parent, and the file is a container.
            current = current_scope.parent orelse unreachable;
        }
    }
};

pub fn normalizeName(name: []const u8) []const u8 {
    if (name.len >= 3 and std.mem.startsWith(u8, name, "@\"") and name[name.len - 1] == '"') {
        return name[2 .. name.len - 1];
    }
    return name;
}

const Builder = struct {
    bindings: *Bindings,
    tree: *const Ast,
    tags: []const Ast.Node.Tag,
    datas: []const Ast.Node.Data,
    main_tokens: []const Ast.TokenIndex,
    token_tags: []const std.zig.Token.Tag,
    /// The declaration that each name refers to at the point the scan has reached. A name whose
    /// scope has ended stays in the map with `.none`.
    visible: std.StringHashMapUnmanaged(OptionalDeclId) = .empty,
    /// What `visible` held for each name declared in a scope that is still open.
    undo: std.ArrayList(Undo) = .empty,
    current: ScopeId = .root,

    const Error = std.mem.Allocator.Error;

    const Undo = struct {
        name: []const u8,
        previous: OptionalDeclId,
    };

    const Frame = struct {
        scope: ScopeId,
        undo_len: usize,
    };

    fn deinit(self: *Builder) void {
        self.visible.deinit(self.bindings.allocator);
        self.undo.deinit(self.bindings.allocator);
    }

    fn enter(self: *Builder, kind: Scope.Kind, node: u32) Error!Frame {
        const frame: Frame = .{ .scope = self.current, .undo_len = self.undo.items.len };
        const id: ScopeId = @enumFromInt(self.bindings.scopes.items.len);
        try self.bindings.scopes.append(self.bindings.allocator, .{ .kind = kind, .node = node, .parent = self.current });
        self.current = id;
        return frame;
    }

    fn leave(self: *Builder, frame: Frame) void {
        for (self.undo.items[frame.undo_len..]) |_| {
            const entry = self.undo.pop() orelse unreachable;
            // Every name in the undo list was put into `visible` when it was declared.
            self.visible.putAssumeCapacity(entry.name, entry.previous);
        }
        self.current = frame.scope;
    }

    fn declare(self: *Builder, kind: Decl.Kind, name_token: Ast.TokenIndex, node: u32) Error!void {
        if (name_token >= self.token_tags.len or self.token_tags[name_token] != .identifier) return;
        const name = normalizeName(self.tree.tokenSlice(name_token));
        if (std.mem.eql(u8, name, "_")) return;

        const allocator = self.bindings.allocator;
        const id: OptionalDeclId = @enumFromInt(self.bindings.decls.items.len);
        const entry = try self.visible.getOrPut(allocator, name);
        const previous: OptionalDeclId = if (entry.found_existing) entry.value_ptr.* else .none;
        entry.value_ptr.* = id;
        try self.undo.append(allocator, .{ .name = name, .previous = previous });
        try self.bindings.decls.append(allocator, .{
            .kind = kind,
            .name_token = name_token,
            .node = node,
            .scope = self.current,
            .outer = previous,
            .use_count = 0,
        });
    }

    fn reference(self: *Builder, node: u32) void {
        const token = self.main_tokens[node];
        if (token >= self.token_tags.len or self.token_tags[token] != .identifier) return;
        const id = self.visible.get(normalizeName(self.tree.tokenSlice(token))) orelse return;
        if (id == .none) return;
        self.bindings.refs[node] = id;
        self.bindings.decls.items[@intFromEnum(id)].use_count += 1;
    }

    /// Declares the names between the pipes of a capture. `token` is the opening pipe or the
    /// first token after it.
    fn declareCaptures(self: *Builder, token: Ast.TokenIndex, node: u32) Error!void {
        var tok = token;
        if (tok < self.token_tags.len and self.token_tags[tok] == .pipe) tok += 1;
        while (tok < self.token_tags.len) : (tok += 1) {
            switch (self.token_tags[tok]) {
                .identifier => try self.declare(.capture, tok, node),
                .asterisk, .comma => {},
                else => return,
            }
        }
    }

    fn scanOptional(self: *Builder, node: Ast.Node.OptionalIndex) Error!void {
        if (node.unwrap()) |present| try self.scanNode(@intFromEnum(present));
    }

    fn scanNodes(self: *Builder, nodes: []const Ast.Node.Index) Error!void {
        for (nodes) |node| try self.scanNode(@intFromEnum(node));
    }

    fn scanNode(self: *Builder, node: u32) Error!void {
        if (node == 0 or node >= self.tags.len) return;

        switch (self.tags[node]) {
            .identifier => self.reference(node),
            .simple_var_decl,
            .aligned_var_decl,
            .local_var_decl,
            .global_var_decl,
            => {
                try self.scanVarDeclParts(node);
                try self.declareVar(.local_var, node);
            },
            .assign_destructure => try self.scanAssignDestructure(node),
            .fn_decl,
            .fn_proto,
            .fn_proto_simple,
            .fn_proto_one,
            .fn_proto_multi,
            => try self.scanFn(node),
            .block,
            .block_semicolon,
            .block_two,
            .block_two_semicolon,
            => try self.scanBlock(node),
            .@"if", .if_simple => try self.scanIf(node),
            .@"while", .while_simple, .while_cont => try self.scanWhile(node),
            .@"for", .for_simple => try self.scanFor(node),
            .@"switch", .switch_comma => try self.scanSwitch(node),
            .@"catch" => try self.scanCatch(node),
            .@"errdefer" => try self.scanErrdefer(node),
            .container_field, .container_field_init, .container_field_align => try self.scanField(node, false),
            .@"asm" => {
                const full = self.tree.asmFull(@enumFromInt(node));
                try self.scanNode(@intFromEnum(full.ast.template));
                try self.scanNodes(full.ast.items);
            },
            else => {
                var buffer: [2]Ast.Node.Index = undefined;
                if (self.tree.fullContainerDecl(&buffer, @enumFromInt(node))) |container| {
                    try self.scanOptional(container.ast.arg);
                    const frame = try self.enter(.container, node);
                    defer self.leave(frame);
                    const has_bare_fields = switch (self.token_tags[container.ast.main_token]) {
                        .keyword_enum, .keyword_union => true,
                        else => false,
                    };
                    try self.scanMembers(container.ast.members, has_bare_fields);
                    return;
                }
                try ast_walk.walkChildren(Builder, self.tree, node, self, visitChild);
            },
        }
    }

    fn visitChild(_: *const Ast, child: u32, self: *Builder) Error!void {
        try self.scanNode(child);
    }

    /// The parser reads a field without a type, such as `red` in `enum { red, green }`, as a
    /// tuple field whose type is the identifier `red`. In an enum or a union
    /// (`has_bare_fields`) that identifier is the field name and refers to nothing.
    fn scanField(self: *Builder, node: u32, has_bare_fields: bool) Error!void {
        var field = self.tree.fullContainerField(@enumFromInt(node)) orelse return;
        if (has_bare_fields) field.convertToNonTupleLike(self.tree);
        try self.scanOptional(field.ast.type_expr);
        try self.scanOptional(field.ast.align_expr);
        try self.scanOptional(field.ast.value_expr);
    }

    /// Declares every member of the container before it scans any of them, because a member
    /// is visible in the whole container.
    fn scanMembers(self: *Builder, members: []const Ast.Node.Index, has_bare_fields: bool) Error!void {
        for (members) |member_index| {
            const member: u32 = @intFromEnum(member_index);
            switch (self.tags[member]) {
                .simple_var_decl,
                .aligned_var_decl,
                .local_var_decl,
                .global_var_decl,
                => try self.declareVar(.container_var, member),
                .fn_decl,
                .fn_proto,
                .fn_proto_simple,
                .fn_proto_one,
                .fn_proto_multi,
                => {
                    var buffer: [1]Ast.Node.Index = undefined;
                    const proto = self.tree.fullFnProto(&buffer, member_index) orelse continue;
                    if (proto.name_token) |name_token| try self.declare(.container_fn, name_token, member);
                },
                else => {},
            }
        }
        for (members) |member_index| {
            const member: u32 = @intFromEnum(member_index);
            switch (self.tags[member]) {
                .simple_var_decl,
                .aligned_var_decl,
                .local_var_decl,
                .global_var_decl,
                => try self.scanVarDeclParts(member),
                .container_field, .container_field_init, .container_field_align => try self.scanField(member, has_bare_fields),
                else => try self.scanNode(member),
            }
        }
    }

    fn declareVar(self: *Builder, kind: Decl.Kind, node: u32) Error!void {
        const full = self.tree.fullVarDecl(@enumFromInt(node)) orelse return;
        try self.declare(kind, full.ast.mut_token + 1, node);
    }

    fn scanVarDeclParts(self: *Builder, node: u32) Error!void {
        const full = self.tree.fullVarDecl(@enumFromInt(node)) orelse return;
        try self.scanOptional(full.ast.type_node);
        try self.scanOptional(full.ast.align_node);
        try self.scanOptional(full.ast.addrspace_node);
        try self.scanOptional(full.ast.section_node);
        try self.scanOptional(full.ast.init_node);
    }

    /// `const a, var b, s.c = value;` reads `value` before it declares `a` and `b`. A target
    /// that is not a declaration, such as `s.c`, is an expression.
    fn scanAssignDestructure(self: *Builder, node: u32) Error!void {
        const full = self.tree.assignDestructure(@enumFromInt(node));
        try self.scanNode(@intFromEnum(full.ast.value_expr));
        try self.scanNodes(full.ast.variables);
    }

    /// A parameter is visible in the types of the parameters after it, in the return type and
    /// in the body.
    fn scanFn(self: *Builder, node: u32) Error!void {
        const is_decl = self.tags[node] == .fn_decl;
        const proto_node: Ast.Node.Index = if (is_decl) self.datas[node].node_and_node[0] else @enumFromInt(node);
        var buffer: [1]Ast.Node.Index = undefined;
        const proto = self.tree.fullFnProto(&buffer, proto_node) orelse return;

        const frame = try self.enter(.function, node);
        defer self.leave(frame);

        var params = proto.iterate(self.tree);
        while (params.next()) |param| {
            if (param.type_expr) |type_expr| try self.scanNode(@intFromEnum(type_expr));
            if (param.name_token) |name_token| try self.declare(.param, name_token, node);
        }
        try self.scanOptional(proto.ast.return_type);
        try self.scanOptional(proto.ast.align_expr);
        try self.scanOptional(proto.ast.addrspace_expr);
        try self.scanOptional(proto.ast.section_expr);
        try self.scanOptional(proto.ast.callconv_expr);

        if (is_decl) try self.scanNode(@intFromEnum(self.datas[node].node_and_node[1]));
    }

    fn scanBlock(self: *Builder, node: u32) Error!void {
        const frame = try self.enter(.block, node);
        defer self.leave(frame);

        switch (self.tags[node]) {
            .block, .block_semicolon => {
                const range = self.datas[node].extra_range;
                for (self.tree.extra_data[@intFromEnum(range.start)..@intFromEnum(range.end)]) |statement| {
                    try self.scanNode(statement);
                }
            },
            .block_two, .block_two_semicolon => {
                const pair = self.datas[node].opt_node_and_opt_node;
                try self.scanOptional(pair[0]);
                try self.scanOptional(pair[1]);
            },
            else => unreachable,
        }
    }

    /// Scans `body` with the captures that start at `capture_token` in scope.
    fn scanWithCaptures(self: *Builder, node: u32, capture_token: ?Ast.TokenIndex, body: u32) Error!void {
        const token = capture_token orelse return self.scanNode(body);
        const frame = try self.enter(.capture, node);
        defer self.leave(frame);
        try self.declareCaptures(token, node);
        try self.scanNode(body);
    }

    fn scanIf(self: *Builder, node: u32) Error!void {
        const full = self.tree.fullIf(@enumFromInt(node)) orelse return;
        try self.scanNode(@intFromEnum(full.ast.cond_expr));
        try self.scanWithCaptures(node, full.payload_token, @intFromEnum(full.ast.then_expr));
        if (full.ast.else_expr.unwrap()) |else_expr| {
            try self.scanWithCaptures(node, full.error_token, @intFromEnum(else_expr));
        }
    }

    /// The payload of a `while` is visible in its continue expression and in its body.
    fn scanWhile(self: *Builder, node: u32) Error!void {
        const full = self.tree.fullWhile(@enumFromInt(node)) orelse return;
        try self.scanNode(@intFromEnum(full.ast.cond_expr));
        {
            const frame = try self.enter(.capture, node);
            defer self.leave(frame);
            if (full.payload_token) |token| try self.declareCaptures(token, node);
            try self.scanOptional(full.ast.cont_expr);
            try self.scanNode(@intFromEnum(full.ast.then_expr));
        }
        if (full.ast.else_expr.unwrap()) |else_expr| {
            try self.scanWithCaptures(node, full.error_token, @intFromEnum(else_expr));
        }
    }

    fn scanFor(self: *Builder, node: u32) Error!void {
        const full = self.tree.fullFor(@enumFromInt(node)) orelse return;
        try self.scanNodes(full.ast.inputs);
        try self.scanWithCaptures(node, full.payload_token, @intFromEnum(full.ast.then_expr));
        try self.scanOptional(full.ast.else_expr);
    }

    fn scanSwitch(self: *Builder, node: u32) Error!void {
        const full = self.tree.switchFull(@enumFromInt(node));
        try self.scanNode(@intFromEnum(full.ast.condition));
        for (full.ast.cases) |case_index| {
            const case = self.tree.fullSwitchCase(case_index) orelse continue;
            try self.scanNodes(case.ast.values);
            try self.scanWithCaptures(@intFromEnum(case_index), case.payload_token, @intFromEnum(case.ast.target_expr));
        }
    }

    fn scanCatch(self: *Builder, node: u32) Error!void {
        const pair = self.datas[node].node_and_node;
        try self.scanNode(@intFromEnum(pair[0]));
        const after_catch = self.main_tokens[node] + 1;
        const capture_token: ?Ast.TokenIndex =
            if (after_catch < self.token_tags.len and self.token_tags[after_catch] == .pipe) after_catch else null;
        try self.scanWithCaptures(node, capture_token, @intFromEnum(pair[1]));
    }

    fn scanErrdefer(self: *Builder, node: u32) Error!void {
        const data = compat.errdeferData(self.datas[node]);
        try self.scanWithCaptures(node, data.payload_token, @intFromEnum(data.body_node));
    }
};

const TestFile = struct {
    tree: Ast,
    bindings: Bindings,

    fn init(source: [:0]const u8) !TestFile {
        var tree = try compat.parseAst(std.testing.allocator, source);
        errdefer tree.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 0), tree.errors.len);
        return .{ .tree = tree, .bindings = try Bindings.init(std.testing.allocator, &tree) };
    }

    fn deinit(self: *TestFile) void {
        self.bindings.deinit();
        self.tree.deinit(std.testing.allocator);
    }

    /// The declaration that the `occurrence`th identifier expression spelled `name` refers to.
    fn use(self: *const TestFile, name: []const u8, occurrence: usize) ?Decl {
        var seen: usize = 0;
        // Nodes are not in source order, so the identifier expressions are ordered by token.
        var token: Ast.TokenIndex = 0;
        while (token < self.tree.tokens.len) : (token += 1) {
            if (!std.mem.eql(u8, self.tree.tokenSlice(token), name)) continue;
            const node = self.identifierAt(token) orelse continue;
            if (seen == occurrence) {
                const id = self.bindings.resolve(node) orelse return null;
                return self.bindings.decl(id);
            }
            seen += 1;
        }
        std.debug.panic("no identifier expression '{s}' number {d}", .{ name, occurrence });
    }

    fn identifierAt(self: *const TestFile, token: Ast.TokenIndex) ?u32 {
        for (self.tree.nodes.items(.tag), self.tree.nodes.items(.main_token), 0..) |tag, main_token, node| {
            if (tag == .identifier and main_token == token) return @intCast(node);
        }
        return null;
    }

    /// 1-based line of the declared name.
    fn line(self: *const TestFile, declaration: Decl) usize {
        const start = self.tree.tokens.items(.start)[declaration.name_token];
        return std.mem.count(u8, self.tree.source[0..start], "\n") + 1;
    }

    fn expectUse(self: *const TestFile, name: []const u8, occurrence: usize, kind: Decl.Kind, decl_line: usize) !void {
        const declaration = self.use(name, occurrence) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(kind, declaration.kind);
        try std.testing.expectEqual(decl_line, self.line(declaration));
    }

    fn expectUnresolved(self: *const TestFile, name: []const u8, occurrence: usize) !void {
        try std.testing.expect(self.use(name, occurrence) == null);
    }

    fn declAtLine(self: *const TestFile, name: []const u8, decl_line: usize) !DeclId {
        for (self.bindings.decls.items, 0..) |declaration, i| {
            if (self.line(declaration) != decl_line) continue;
            if (std.mem.eql(u8, normalizeName(self.tree.tokenSlice(declaration.name_token)), name)) return @enumFromInt(i);
        }
        return error.TestUnexpectedResult;
    }
};

test "a local is visible after its declaration, not in its own initializer" {
    var file = try TestFile.init(
        \\const x: u32 = 1;
        \\fn f() u32 {
        \\    const before = x;
        \\    const y = y_source;
        \\    return y + before;
        \\}
        \\const y_source: u32 = 2;
    );
    defer file.deinit();

    try file.expectUse("x", 0, .container_var, 1);
    try file.expectUse("y_source", 0, .container_var, 7);
    try file.expectUse("y", 0, .local_var, 4);
    try file.expectUse("before", 0, .local_var, 3);
    try file.expectUnresolved("u32", 0);
}

test "a local ends with its block" {
    var file = try TestFile.init(
        \\fn f() void {
        \\    {
        \\        const inner = 1;
        \\        _ = inner;
        \\    }
        \\    _ = inner;
        \\}
    );
    defer file.deinit();

    try file.expectUse("inner", 0, .local_var, 3);
    try file.expectUnresolved("inner", 1);
}

test "a parameter is visible in later parameter types, the return type and the body" {
    var file = try TestFile.init(
        \\fn f(comptime T: type, value: T) T {
        \\    return value;
        \\}
    );
    defer file.deinit();

    try file.expectUse("T", 0, .param, 1);
    try file.expectUse("T", 1, .param, 1);
    try file.expectUse("value", 0, .param, 1);
    const t = try file.declAtLine("T", 1);
    try std.testing.expectEqual(@as(u32, 2), file.bindings.useCount(t));
    try std.testing.expectEqual(Scope.Kind.function, file.bindings.scope(file.bindings.decl(t).scope).kind);
}

test "parameters of a function type and of a function without a body are declarations" {
    var file = try TestFile.init(
        \\extern fn external(count: usize, items: [*]u8) [count]u8;
        \\const Callback = *const fn (comptime T: type, value: T) void;
    );
    defer file.deinit();

    try file.expectUse("count", 0, .param, 1);
    try file.expectUse("T", 0, .param, 2);
    try std.testing.expectEqual(Decl.Kind.container_fn, file.bindings.decl(try file.declAtLine("external", 1)).kind);
}

test "payload captures of if, while, for, switch and catch" {
    var file = try TestFile.init(
        \\fn f(opt: ?u8, res: anyerror!u8, items: []const u8, u: union(enum) { a: u8 }) !void {
        \\    if (opt) |a| use(a);
        \\    if (res) |b| use(b) else |c| use(c);
        \\    while (next()) |d| : (use(d)) use(d);
        \\    while (fallible()) |e| use(e) else |g| use(g);
        \\    for (items, 0..) |*h, i| use(.{ h, i });
        \\    switch (u) {
        \\        .a => |*j| use(j),
        \\    }
        \\    _ = res catch |k| use(k);
        \\}
    );
    defer file.deinit();

    const expected = [_]struct { []const u8, usize }{
        .{ "a", 2 }, .{ "b", 3 }, .{ "c", 3 }, .{ "d", 4 },  .{ "e", 5 }, .{ "g", 5 },
        .{ "h", 6 }, .{ "i", 6 }, .{ "j", 8 }, .{ "k", 10 },
    };
    for (expected) |entry| try file.expectUse(entry[0], 0, .capture, entry[1]);
    // The continue expression of a `while` sees the payload.
    try file.expectUse("d", 1, .capture, 4);
}

test "the error capture of an errdefer" {
    // Zig 0.17 has no `errdefer |err|`.
    if (compat.frontend == .zig_0_17) return error.SkipZigTest;

    var file = try TestFile.init(
        \\fn f() !void {
        \\    errdefer |err| use(err);
        \\}
    );
    defer file.deinit();

    try file.expectUse("err", 0, .capture, 2);
}

test "a capture ends with its branch" {
    var file = try TestFile.init(
        \\fn f(opt: ?u8) void {
        \\    if (opt) |value| use(value) else use(value);
        \\    use(value);
        \\}
    );
    defer file.deinit();

    try file.expectUse("value", 0, .capture, 2);
    try file.expectUnresolved("value", 1);
    try file.expectUnresolved("value", 2);
}

test "a destructuring declaration reads its value and then declares its names" {
    var file = try TestFile.init(
        \\fn f(n: u32, s: *struct { c: u32 }) u32 {
        \\    const a, var b: u32, s.c = .{ n, a_source, 2 };
        \\    b += 1;
        \\    return a + b;
        \\}
        \\const a_source: u32 = 1;
    );
    defer file.deinit();

    try file.expectUse("n", 0, .param, 1);
    try file.expectUse("s", 0, .param, 1);
    try file.expectUse("a", 0, .local_var, 2);
    try file.expectUse("b", 0, .local_var, 2);
    try file.expectUse("b", 1, .local_var, 2);

    const b = file.use("b", 0) orelse return error.TestUnexpectedResult;
    const var_decl = file.tree.fullVarDecl(@enumFromInt(b.node)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("b", file.tree.tokenSlice(var_decl.ast.mut_token + 1));
}

test "the value of a labeled break and a range resolve" {
    var file = try TestFile.init(
        \\fn f(n: usize, p: usize) usize {
        \\    for (0..n) |_| {}
        \\    var buffer: [n]u8 = undefined;
        \\    _ = &buffer;
        \\    return blk: {
        \\        break :blk p;
        \\    };
        \\}
    );
    defer file.deinit();

    try file.expectUse("n", 0, .param, 1);
    try file.expectUse("n", 1, .param, 1);
    try file.expectUse("p", 0, .param, 1);
    try std.testing.expectEqual(@as(u32, 1), file.bindings.useCount(try file.declAtLine("buffer", 3)));
}

test "container members are visible in the whole container, before their declaration" {
    var file = try TestFile.init(
        \\fn first() u32 {
        \\    return second() + limit;
        \\}
        \\fn second() u32 {
        \\    return S.inner();
        \\}
        \\const limit: u32 = 1;
        \\const S = struct {
        \\    field: [size]u8 = default,
        \\    fn inner() u32 {
        \\        return helper() + size + limit;
        \\    }
        \\    fn helper() u32 {
        \\        return 0;
        \\    }
        \\    const size = 4;
        \\    const default: [size]u8 = @splat(0);
        \\};
    );
    defer file.deinit();

    try file.expectUse("second", 0, .container_fn, 4);
    try file.expectUse("limit", 0, .container_var, 7);
    try file.expectUse("S", 0, .container_var, 8);
    try file.expectUse("size", 0, .container_var, 16);
    try file.expectUse("default", 0, .container_var, 17);
    try file.expectUse("helper", 0, .container_fn, 13);
    try file.expectUse("limit", 1, .container_var, 7);
    // `inner` is reached through a field access, which is not a name lookup.
    try std.testing.expectEqual(@as(u32, 0), file.bindings.useCount(try file.declAtLine("inner", 10)));

    const size = try file.declAtLine("size", 16);
    try std.testing.expect(!file.bindings.isRootVar(size));
    try std.testing.expect(file.bindings.isRootVar(try file.declAtLine("limit", 7)));
    const container = file.bindings.scope(file.bindings.decl(size).scope);
    try std.testing.expectEqual(Scope.Kind.container, container.kind);
    try std.testing.expectEqual(ScopeId.root, container.parent.?);
}

test "a nested function and container capture the names of the outer function" {
    var file = try TestFile.init(
        \\fn List(comptime T: type, comptime capacity: usize) type {
        \\    const Index = u32;
        \\    return struct {
        \\        items: [capacity]T,
        \\        fn get(self: @This(), index: Index) T {
        \\            return self.items[index];
        \\        }
        \\    };
        \\}
    );
    defer file.deinit();

    try file.expectUse("capacity", 0, .param, 1);
    try file.expectUse("T", 0, .param, 1);
    try file.expectUse("Index", 0, .local_var, 2);
    // The captured `Index` belongs to `List`, `index` to the nested `get`.
    const list_fn = file.bindings.decl(try file.declAtLine("List", 1)).node;
    const index_alias = file.bindings.decl(try file.declAtLine("Index", 2));
    const index_param = file.bindings.decl(try file.declAtLine("index", 5));
    try std.testing.expectEqual(list_fn, file.bindings.enclosingFunction(index_alias.scope).?);
    try std.testing.expect(file.bindings.enclosingFunction(index_param.scope).? != list_fn);
    try std.testing.expectEqual(@as(?u32, null), file.bindings.enclosingFunction(.root));
    try file.expectUse("T", 1, .param, 1);
    try file.expectUse("self", 0, .param, 5);
    try file.expectUse("index", 0, .param, 5);
}

test "an inner declaration hides the outer one and remembers it" {
    var file = try TestFile.init(
        \\const name = 1;
        \\fn f(name: u8) void {
        \\    use(name);
        \\    {
        \\        const name = 2;
        \\        use(name);
        \\    }
        \\    use(name);
        \\}
    );
    defer file.deinit();

    try file.expectUse("name", 0, .param, 2);
    try file.expectUse("name", 1, .local_var, 5);
    try file.expectUse("name", 2, .param, 2);

    const local = try file.declAtLine("name", 5);
    const param = file.bindings.outerDecl(local) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(try file.declAtLine("name", 2), param);
    const root = file.bindings.outerDecl(param) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(try file.declAtLine("name", 1), root);
    try std.testing.expect(file.bindings.outerDecl(root) == null);
    try std.testing.expectEqual(ScopeId.root, file.bindings.enclosingContainer(file.bindings.decl(local).scope));
}

test "comptime blocks and test declarations are scanned" {
    var file = try TestFile.init(
        \\const flag = true;
        \\comptime {
        \\    const checked = flag;
        \\    _ = checked;
        \\}
        \\test "uses" {
        \\    const local = flag;
        \\    _ = comptime blk: {
        \\        break :blk local;
        \\    };
        \\}
    );
    defer file.deinit();

    try file.expectUse("flag", 0, .container_var, 1);
    try file.expectUse("checked", 0, .local_var, 3);
    try file.expectUse("flag", 1, .container_var, 1);
    try file.expectUse("local", 0, .local_var, 7);
}

test "quoted and plain spellings are one name, and an underscore declares nothing" {
    var file = try TestFile.init(
        \\const @"value" = 1;
        \\fn f(items: []const u8) void {
        \\    for (items) |_| {
        \\        _ = value;
        \\    }
        \\}
    );
    defer file.deinit();

    try file.expectUse("value", 0, .container_var, 1);
    try file.expectUnresolved("_", 0);
}

test "field and declaration types, alignments and default values resolve" {
    var file = try TestFile.init(
        \\const Int = u32;
        \\const alignment = 8;
        \\const S = struct {
        \\    a: Int align(alignment) = zero,
        \\    const zero: Int = 0;
        \\};
        \\var global: Int align(alignment) = 0;
    );
    defer file.deinit();

    try file.expectUse("Int", 0, .container_var, 1);
    try file.expectUse("alignment", 0, .container_var, 2);
    try file.expectUse("zero", 0, .container_var, 5);
    try std.testing.expectEqual(@as(u32, 3), file.bindings.useCount(try file.declAtLine("Int", 1)));
    try std.testing.expectEqual(@as(u32, 2), file.bindings.useCount(try file.declAtLine("alignment", 2)));
}

test "a field of an enum or a union without a type is a name, a tuple field is a type" {
    var file = try TestFile.init(
        \\const red = 1;
        \\const Item = u8;
        \\const Color = enum { red, green = red };
        \\const Shape = union(enum) { red, square: Item };
        \\const Pair = struct { Item, Item };
    );
    defer file.deinit();

    // The only use of `red` is the value of `green`.
    try std.testing.expectEqual(@as(u32, 1), file.bindings.useCount(try file.declAtLine("red", 1)));
    try std.testing.expectEqual(@as(u32, 3), file.bindings.useCount(try file.declAtLine("Item", 2)));
}
