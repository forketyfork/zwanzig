const std = @import("std");
const compat = @import("../compat.zig");
const Rule = @import("../rule.zig").Rule;
const Source = @import("../source.zig").Source;
const Diagnostic = @import("../diagnostic.zig").Diagnostic;
const RuleError = @import("../rule.zig").RuleError;
const type_exprs = @import("../analysis/type_exprs.zig");
const bindings_mod = @import("../bindings.zig");
const config_mod = @import("../config.zig");
const kinds = @import("../semantic/kinds.zig");
const semantic_types = @import("../semantic/types.zig");

const Kind = kinds.Kind;
const DeclId = bindings_mod.DeclId;
const NamingOptions = config_mod.NamingOptions;
const NamingStyles = config_mod.NamingStyles;

/// Rule that enforces Zig naming conventions:
/// - Type names (struct, enum, union, opaque, error set): PascalCase
/// - Function names: camelCase
/// - Variable/constant names: snake_case
/// - Parameter and payload names: snake_case
/// - SCREAMING_SNAKE_CASE is allowed only when aliasing external conventions
///
/// Names starting with underscore (_) are ignored as they indicate
/// intentionally ignored/internal identifiers.
///
/// Names that the author cannot choose are not checked: the name of an `extern` or
/// `export` declaration is a linker symbol, and `std` finds some root declarations by name.
pub const IdentifierStyleRule = struct {
    pub const rule: Rule = .{
        .name = "identifier-style",
        .default_severity = .warning,
        .checkFn = check,
    };

    /// The kinds of name that a project can choose the style of.
    const Category = enum { types, functions, constants, variables };

    const Categories = std.EnumSet(Category);

    /// The categories that a name that holds `kind` may belong to; more than one where the
    /// syntax does not tell them apart. `own` is the category of a value under this name. A
    /// name that the file calls is callable, whatever else is known about it.
    fn categoriesOf(kind: Kind, own: Category, is_called: bool) Categories {
        const any: Categories = .initMany(&.{ .types, .functions, own });
        return switch (kind) {
            .type => .initMany(&.{.types}),
            .namespace => .initMany(&.{ .types, own }),
            .type_or_value => if (is_called) any else .initMany(&.{ .types, own }),
            .function, .value_or_function => .initMany(&.{ .functions, own }),
            .type_function => .initMany(&.{.types}),
            .value => if (is_called) .initMany(&.{ .functions, own }) else .initMany(&.{own}),
            .unknown => any,
        };
    }

    fn stylesOf(options: NamingOptions, category: Category) NamingStyles {
        return switch (category) {
            .types => options.types orelse .initMany(&.{.PascalCase}),
            .functions => options.functions orelse .initMany(&.{.camelCase}),
            .constants => options.constants orelse .initMany(&.{.snake_case}),
            .variables => options.variables orelse .initMany(&.{.snake_case}),
        };
    }

    fn followsOne(name: []const u8, styles: NamingStyles) bool {
        var iterator = styles.iterator();
        while (iterator.next()) |style| {
            const follows = switch (style) {
                .PascalCase => isPascalCase(name),
                .camelCase => isCamelCase(name),
                .snake_case => isLowerSnakeCase(name),
                .SCREAMING_SNAKE_CASE => isScreamingSnakeCase(name),
            };
            if (follows) return true;
        }
        return false;
    }

    /// True when the name that holds `kind` follows a style that is accepted for it.
    fn acceptsHeld(options: NamingOptions, kind: Kind, categories: Categories, name: []const u8) bool {
        const convention = switch (kind) {
            // Snake_case and PascalCase are right for a namespace whatever the project chooses.
            .namespace => isLowerSnakeCase(name) or isPascalCase(name),
            // A function that returns a namespace may follow the lowercase style of namespaces.
            .type_function => isCamelCase(name),
            .type, .function, .value, .value_or_function, .type_or_value, .unknown => false,
        };
        return convention or accepts(options, categories, name);
    }

    /// True when the name follows a style of one of its categories. A category with no styles
    /// is not checked, and so is a name that may belong to it.
    fn accepts(options: NamingOptions, categories: Categories, name: []const u8) bool {
        var iterator = categories.iterator();
        while (iterator.next()) |category| {
            const styles = stylesOf(options, category);
            if (styles.count() == 0 or followsOne(name, styles)) return true;
        }
        return false;
    }

    /// The names of one file that the checks look up.
    const Names = struct {
        file: *const semantic_types.File,
        /// The declaration of a name token.
        decls: []?DeclId,
        /// True for a declaration that the file calls.
        called: []bool,
        options: NamingOptions,

        fn init(allocator: std.mem.Allocator, file: *const semantic_types.File, options: NamingOptions) std.mem.Allocator.Error!Names {
            const bindings = file.bindings;
            const decls = try allocator.alloc(?DeclId, file.tree.tokens.len);
            errdefer allocator.free(decls);
            @memset(decls, null);
            for (0..bindings.declCount()) |index| {
                const id: DeclId = @enumFromInt(index);
                decls[bindings.decl(id).name_token] = id;
            }

            const called = try allocator.alloc(bool, bindings.declCount());
            @memset(called, false);
            const names: Names = .{ .file = file, .decls = decls, .called = called, .options = options };
            names.markCalled();
            return names;
        }

        fn deinit(self: Names, allocator: std.mem.Allocator) void {
            allocator.free(self.decls);
            allocator.free(self.called);
        }

        fn markCalled(self: Names) void {
            const tree = self.file.tree;
            for (tree.nodes.items(.tag), 0..) |tag, i| {
                const node: std.zig.Ast.Node.Index = @enumFromInt(i);
                switch (tag) {
                    .call, .call_comma, .call_one, .call_one_comma => {
                        var buffer: [1]std.zig.Ast.Node.Index = undefined;
                        const call = tree.fullCall(&buffer, node) orelse continue;
                        self.markCallee(call.ast.fn_expr);
                    },
                    .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                        const name = type_exprs.builtinCallName(tree, i) orelse continue;
                        if (!std.mem.eql(u8, name, "@call")) continue;
                        var buffer: [2]std.zig.Ast.Node.Index = undefined;
                        const params = tree.builtinCallParams(&buffer, node) orelse continue;
                        if (params.len > 1) self.markCallee(params[1]);
                    },
                    else => {},
                }
            }
        }

        fn markCallee(self: Names, callee: std.zig.Ast.Node.Index) void {
            const tree = self.file.tree;
            var node = callee;
            while (true) {
                switch (tree.nodeTag(node)) {
                    .unwrap_optional, .grouped_expression => node = tree.nodeData(node).node_and_token[0],
                    .deref => node = tree.nodeData(node).node,
                    .identifier => {
                        const id = self.file.bindings.resolve(@intFromEnum(node)) orelse return;
                        self.called[@intFromEnum(id)] = true;
                        return;
                    },
                    else => return,
                }
            }
        }

        const Holder = struct { kind: Kind, is_called: bool };

        /// What the name at `token` holds.
        fn holder(self: Names, token: std.zig.Ast.TokenIndex) Holder {
            const id = self.decls[token] orelse return .{ .kind = .unknown, .is_called = false };
            return .{
                .kind = kinds.declKind(self.file, self.file.bindings.decl(id)),
                .is_called = self.called[@intFromEnum(id)],
            };
        }
    };

    fn optionsOf(src: *const Source) NamingOptions {
        const config = src.config orelse return .{};
        const settings = config.ruleSettings("identifier-style") orelse return .{};
        return settings.naming;
    }

    fn check(src: *Source, allocator: std.mem.Allocator, diagnostics: *std.ArrayList(Diagnostic)) RuleError!void {
        const file = try src.semantics();
        const tree = file.tree;
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);
        const token_tags = tree.tokens.items(.tag);

        const names = try Names.init(allocator, file, optionsOf(src));
        defer names.deinit(allocator);

        for (tags, 0..) |tag, i| {
            switch (tag) {
                .fn_decl => {
                    const proto_node, const body_node = datas[i].node_and_node;
                    try checkFnProto(src, allocator, diagnostics, names, @intCast(i), @intFromEnum(proto_node), body_node, token_tags);
                },
                // Note: standalone fn_proto nodes are function types (e.g., const Fn = fn() void)
                // not function declarations, so we don't check their naming here
                .simple_var_decl, .aligned_var_decl, .local_var_decl, .global_var_decl => {
                    try checkVarDecl(src, allocator, diagnostics, names, @intCast(i), token_tags);
                },
                .@"if", .if_simple => {
                    try checkIfPayloads(src, allocator, diagnostics, names, @intCast(i), token_tags);
                },
                .@"while", .while_simple, .while_cont => {
                    try checkWhilePayloads(src, allocator, diagnostics, names, @intCast(i), token_tags);
                },
                .@"for", .for_simple => {
                    try checkForPayloads(src, allocator, diagnostics, names, @intCast(i), token_tags);
                },
                .@"switch", .switch_comma => {
                    try checkSwitchPayloads(src, allocator, diagnostics, names, @intCast(i), token_tags);
                },
                .@"catch" => {
                    try checkCatchPayload(src, allocator, diagnostics, names, @intCast(i), token_tags);
                },
                .@"errdefer" => {
                    try checkErrdeferPayload(src, allocator, diagnostics, names, @intCast(i), token_tags);
                },
                else => {},
            }
        }
    }

    fn checkFnProto(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        names: Names,
        decl_idx: u32,
        node_idx: u32,
        body_node: std.zig.Ast.Node.Index,
        token_tags: []const std.zig.Token.Tag,
    ) RuleError!void {
        const tree = names.file.tree;
        var buffer: [1]std.zig.Ast.Node.Index = undefined;
        const tags = tree.nodes.items(.tag);
        const tag = tags[node_idx];

        const proto = switch (tag) {
            .fn_proto => tree.fnProto(@enumFromInt(node_idx)),
            .fn_proto_simple => tree.fnProtoSimple(&buffer, @enumFromInt(node_idx)),
            .fn_proto_one => tree.fnProtoOne(&buffer, @enumFromInt(node_idx)),
            .fn_proto_multi => tree.fnProtoMulti(@enumFromInt(node_idx)),
            else => return,
        };

        if (proto.name_token) |name_token| {
            if (token_tags[name_token] == .identifier) {
                const name = tree.tokenSlice(name_token);
                if (!shouldSkipName(name) and
                    !isLinkerSymbol(tree, proto.extern_export_inline_token) and
                    !isStdRootName(tree, decl_idx, name))
                {
                    // Zig's style guide: a callable whose return type is `type` is TitleCase.
                    // A function returning a namespace may follow the namespace's own
                    // lowercase convention instead, as `std.log.scoped` does.
                    if (isTypeKeywordExpr(tree, proto.ast.return_type.unwrap())) {
                        const allowed = accepts(names.options, .initMany(&.{.types}), name) or
                            ((isCamelCase(name) or accepts(names.options, .initMany(&.{.functions}), name)) and
                                returnsNamespace(tree, body_node));
                        if (!allowed) {
                            try emitDiagnostic(src, allocator, diagnostics, name_token, name, "type-returning function", stylesOf(names.options, .types));
                        }
                    } else if (!accepts(names.options, .initMany(&.{.functions}), name)) {
                        try emitDiagnostic(src, allocator, diagnostics, name_token, name, "function", stylesOf(names.options, .functions));
                    }
                }
            }
        }

        var it = proto.iterate(tree);
        while (it.next()) |param| {
            if (param.name_token) |tok| {
                try checkParamName(src, allocator, diagnostics, names, token_tags, tok, param);
            }
        }
    }

    fn checkVarDecl(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        names: Names,
        node_idx: u32,
        token_tags: []const std.zig.Token.Tag,
    ) RuleError!void {
        const tree = names.file.tree;
        const full = tree.fullVarDecl(@enumFromInt(node_idx)) orelse return;
        const name_token = full.ast.mut_token + 1;
        if (name_token >= token_tags.len) return;
        if (token_tags[name_token] != .identifier) return;

        const name = tree.tokenSlice(name_token);
        if (shouldSkipName(name)) return;
        if (isLinkerSymbol(tree, full.extern_export_token)) return;
        if (isStdRootName(tree, node_idx, name)) return;

        const is_const = token_tags[full.ast.mut_token] == .keyword_const;
        const init_node = full.ast.init_node.unwrap();
        if (is_const) {
            if (init_node) |node| {
                if (isReexport(tree, node, name)) return;
            }
        }

        const held = names.holder(name_token);
        const own: Category = if (is_const) .constants else .variables;
        const categories = categoriesOf(held.kind, own, held.is_called);
        if (acceptsHeld(names.options, held.kind, categories, name)) return;
        if (categories.contains(.types) and isCTypeAliasName(name)) return;
        if (categories.contains(.constants) and isScreamingSnakeCase(name)) {
            if (init_node) |node| {
                if (isExternalConventionAlias(tree, node)) return;
            }
        }

        const what = if (is_const) "constant" else "variable";
        const kind_name: []const u8, const expected: Category = switch (held.kind) {
            .type => .{ typeKindName(tree, full), .types },
            .type_function => .{ "type-returning function", .types },
            .function => .{ "function", .functions },
            .namespace => .{ "namespace", own },
            .value, .value_or_function, .type_or_value, .unknown => .{ what, own },
        };
        // The advice for a namespace is the one that holds in every project.
        const styles: NamingStyles = if (held.kind == .namespace) .initMany(&.{.snake_case}) else stylesOf(names.options, expected);
        try emitDiagnostic(src, allocator, diagnostics, name_token, name, kind_name, styles);
    }

    fn typeKindName(tree: *const std.zig.Ast, full: std.zig.Ast.full.VarDecl) []const u8 {
        if (full.ast.type_node != .none) return "type";
        const init_node = full.ast.init_node.unwrap() orelse return "type";
        const tag = tree.nodeTag(init_node);
        if (type_exprs.isFunctionTypeTag(tag)) return "function type";
        return switch (tag) {
            .identifier, .field_access, .call, .call_comma, .call_one, .call_one_comma => "type alias",
            else => "type",
        };
    }

    /// True for `const Name = other.Name;`, which keeps the name of a declaration. The name is
    /// checked where it is declared.
    fn isReexport(tree: *const std.zig.Ast, init_node: std.zig.Ast.Node.Index, name: []const u8) bool {
        if (tree.nodeTag(init_node) != .field_access) return false;
        // A field of reflection metadata, such as `info.child`, is not a declaration.
        if (type_exprs.isTypeInfoDerivedExpr(tree, @intFromEnum(init_node))) return false;
        return std.mem.eql(u8, tree.tokenSlice(tree.nodeData(init_node).node_and_token[1]), name);
    }

    /// True for a value that comes from an ALL-CAPS declaration, such as `posix.ENOENT`: a
    /// reference to it, also as one of the branches of an `if` or a `switch`, or a call of it.
    fn isExternalConventionAlias(tree: *const std.zig.Ast, node: std.zig.Ast.Node.Index) bool {
        return switch (tree.nodeTag(node)) {
            .identifier => isScreamingSnakeCase(tree.tokenSlice(tree.nodeMainToken(node))),
            .field_access => isScreamingSnakeCase(tree.tokenSlice(tree.nodeData(node).node_and_token[1])),
            .unwrap_optional, .grouped_expression => isExternalConventionAlias(tree, tree.nodeData(node).node_and_token[0]),
            .@"if", .if_simple => blk: {
                const full = tree.fullIf(node) orelse break :blk false;
                if (isExternalConventionAlias(tree, full.ast.then_expr)) break :blk true;
                break :blk isExternalConventionAlias(tree, full.ast.else_expr.unwrap() orelse break :blk false);
            },
            .@"switch", .switch_comma => for (tree.switchFull(node).ast.cases) |case_node| {
                const case = tree.fullSwitchCase(case_node) orelse continue;
                if (isExternalConventionAlias(tree, case.ast.target_expr)) break true;
            } else false,
            // A C macro that computes the value, such as `IOCTL.IOR('T', 1, c_int)`.
            .call, .call_comma, .call_one, .call_one_comma => blk: {
                var buffer: [1]std.zig.Ast.Node.Index = undefined;
                const call = tree.fullCall(&buffer, node) orelse break :blk false;
                break :blk isExternalConventionAlias(tree, call.ast.fn_expr);
            },
            else => false,
        };
    }

    fn isCTypeAliasName(name: []const u8) bool {
        if (!isLowerSnakeCase(name)) return false;
        return std.mem.endsWith(u8, name, "_t");
    }

    fn emitDiagnostic(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        name_token: std.zig.Ast.TokenIndex,
        name: []const u8,
        kind: []const u8,
        expected: NamingStyles,
    ) RuleError!void {
        var styles: std.ArrayList(u8) = .empty;
        defer styles.deinit(allocator);
        var iterator = expected.iterator();
        while (iterator.next()) |style| {
            if (styles.items.len > 0) try styles.appendSlice(allocator, " or ");
            try styles.appendSlice(allocator, @tagName(style));
        }
        const message = try std.fmt.allocPrint(
            allocator,
            "{s} '{s}' should use {s} naming",
            .{ kind, name, styles.items },
        );
        defer allocator.free(message);

        const range = try src.tokenRange(name_token);
        const diag = try Diagnostic.init(allocator, src.getFilePath(), "identifier-style", .warning, message, range);
        try diagnostics.append(allocator, diag);
    }

    fn isStructContainer(
        node_idx: usize,
        main_tokens: []const std.zig.Ast.TokenIndex,
        token_tags: []const std.zig.Token.Tag,
    ) bool {
        if (node_idx >= main_tokens.len) return false;
        const token = main_tokens[node_idx];
        if (token >= token_tags.len) return false;
        return token_tags[token] == .keyword_struct;
    }

    fn containerHasFields(
        tree: *const std.zig.Ast,
        tags: []const std.zig.Ast.Node.Tag,
        node_idx: usize,
    ) bool {
        var buf: [2]std.zig.Ast.Node.Index = undefined;

        const members: []const std.zig.Ast.Node.Index = switch (tags[node_idx]) {
            .container_decl, .container_decl_trailing => tree.containerDecl(@enumFromInt(node_idx)).ast.members,
            .container_decl_two, .container_decl_two_trailing => tree.containerDeclTwo(&buf, @enumFromInt(node_idx)).ast.members,
            .container_decl_arg, .container_decl_arg_trailing => tree.containerDeclArg(@enumFromInt(node_idx)).ast.members,
            .tagged_union, .tagged_union_trailing => tree.taggedUnion(@enumFromInt(node_idx)).ast.members,
            .tagged_union_enum_tag, .tagged_union_enum_tag_trailing => tree.taggedUnionEnumTag(@enumFromInt(node_idx)).ast.members,
            .tagged_union_two, .tagged_union_two_trailing => tree.taggedUnionTwo(&buf, @enumFromInt(node_idx)).ast.members,
            else => return false,
        };

        for (members) |member| {
            if (isContainerField(tags[@intFromEnum(member)])) return true;
        }

        return false;
    }

    fn isContainerField(tag: std.zig.Ast.Node.Tag) bool {
        return switch (tag) {
            .container_field,
            .container_field_init,
            .container_field_align,
            => true,
            else => false,
        };
    }

    /// True when the declaration is `extern` or `export`, given the token that may say so.
    /// The same token slot of a function can hold `inline` or `noinline`.
    fn isLinkerSymbol(tree: *const std.zig.Ast, modifier: ?std.zig.Ast.TokenIndex) bool {
        return switch (tree.tokenTag(modifier orelse return false)) {
            .keyword_extern, .keyword_export => true,
            else => false,
        };
    }

    /// True for a declaration that `std` looks up in the root file under a name outside the
    /// style. `std` sees only the `pub` ones.
    fn isStdRootName(tree: *const std.zig.Ast, decl_idx: u32, name: []const u8) bool {
        const node: std.zig.Ast.Node.Index = @enumFromInt(decl_idx);
        const root_names = [_][]const u8{
            "DllMain",
            "EfiMain",
            "WinMain",
            "WinMainCRTStartup",
            "std_options_FilePermissions",
            "std_options_cwd",
            "std_options_elf_debug_info_search_paths",
        };
        if (containsName(&root_names, name)) return isPub(tree, node) and containsNode(tree.rootDecls(), node);
        // The members of `root.os`.
        const os_names = [_][]const u8{ "NAME_MAX", "PATH_MAX" };
        if (containsName(&os_names, name)) return isPub(tree, node) and isMemberOfRootOs(tree, node);
        return false;
    }

    fn containsName(names: []const []const u8, name: []const u8) bool {
        for (names) |candidate| {
            if (std.mem.eql(u8, name, candidate)) return true;
        }
        return false;
    }

    fn containsNode(nodes: []const std.zig.Ast.Node.Index, node: std.zig.Ast.Node.Index) bool {
        return std.mem.indexOfScalar(std.zig.Ast.Node.Index, nodes, node) != null;
    }

    fn isPub(tree: *const std.zig.Ast, node: std.zig.Ast.Node.Index) bool {
        var buffer: [1]std.zig.Ast.Node.Index = undefined;
        if (tree.fullFnProto(&buffer, node)) |proto| return proto.visib_token != null;
        const full = tree.fullVarDecl(node) orelse return false;
        return full.visib_token != null;
    }

    /// True when `node` is a member of a root `pub const os = struct { ... };`.
    fn isMemberOfRootOs(tree: *const std.zig.Ast, node: std.zig.Ast.Node.Index) bool {
        for (tree.rootDecls()) |root_decl| {
            const full = tree.fullVarDecl(root_decl) orelse continue;
            if (!std.mem.eql(u8, tree.tokenSlice(full.ast.mut_token + 1), "os") or !isPub(tree, root_decl)) continue;
            var buffer: [2]std.zig.Ast.Node.Index = undefined;
            const container = tree.fullContainerDecl(&buffer, full.ast.init_node.unwrap() orelse continue) orelse continue;
            if (containsNode(container.ast.members, node)) return true;
        }
        return false;
    }

    fn shouldSkipName(name: []const u8) bool {
        if (name.len == 0) return true;
        // Skip names starting with underscore (intentionally ignored)
        if (name[0] == '_') return true;
        // Skip special names
        if (std.mem.eql(u8, name, "main")) return true;
        if (std.mem.eql(u8, name, "panic")) return true;
        // Skip @"quoted" identifiers which may need to break conventions
        if (name.len >= 3 and std.mem.startsWith(u8, name, "@\"")) return true;
        return false;
    }

    /// Check if name follows PascalCase: starts with uppercase, no underscores between words.
    /// An underscore between two digits separates numbers, as in `Sha3_256`.
    fn isPascalCase(name: []const u8) bool {
        if (name.len == 0) return false;
        // Must start with uppercase letter
        if (!std.ascii.isUpper(name[0])) return false;
        // Should not contain underscores (except trailing for disambiguation like Type_)
        for (name[1..], 1..) |c, i| {
            if (c == '_') {
                // Allow trailing underscore for disambiguation
                if (i == name.len - 1) continue;
                if (std.ascii.isDigit(name[i - 1]) and std.ascii.isDigit(name[i + 1])) continue;
                return false;
            }
        }
        return true;
    }

    /// Check if name follows camelCase: starts with lowercase, no underscores between words
    fn isCamelCase(name: []const u8) bool {
        if (name.len == 0) return false;
        // Must start with lowercase letter
        if (!std.ascii.isLower(name[0])) return false;
        // Should not contain underscores
        for (name[1..]) |c| {
            if (c == '_') return false;
        }
        return true;
    }

    /// Check if name follows snake_case: all lowercase with underscores
    fn isSnakeCase(name: []const u8) bool {
        return isLowerSnakeCase(name);
    }

    fn isLowerSnakeCase(name: []const u8) bool {
        if (name.len == 0) return false;

        var has_lower = false;
        for (name) |c| {
            if (std.ascii.isLower(c)) {
                has_lower = true;
                continue;
            }
            if (std.ascii.isUpper(c)) return false;
            if (std.ascii.isDigit(c)) continue;
            if (c == '_') continue;
            return false;
        }

        return has_lower;
    }

    fn isScreamingSnakeCase(name: []const u8) bool {
        if (name.len == 0) return false;

        var has_upper = false;
        for (name) |c| {
            if (std.ascii.isUpper(c)) {
                has_upper = true;
                continue;
            }
            if (std.ascii.isLower(c)) return false;
            if (std.ascii.isDigit(c)) continue;
            if (c == '_') continue;
            return false;
        }

        return has_upper;
    }

    fn checkHeldName(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        names: Names,
        token: u32,
        what: []const u8,
    ) RuleError!void {
        const name = names.file.tree.tokenSlice(token);
        if (shouldSkipName(name)) return;
        const held = names.holder(token);
        if (acceptsHeld(names.options, held.kind, categoriesOf(held.kind, .variables, held.is_called), name)) return;
        const kind_name: []const u8, const expected: Category = switch (held.kind) {
            .type => .{ what, .types },
            .type_function => .{ "type-returning function", .types },
            .function => .{ what, .functions },
            .namespace, .value, .value_or_function, .type_or_value, .unknown => .{ what, .variables },
        };
        try emitDiagnostic(src, allocator, diagnostics, token, name, kind_name, stylesOf(names.options, expected));
    }

    fn checkParamName(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        names: Names,
        token_tags: []const std.zig.Token.Tag,
        token: u32,
        param: std.zig.Ast.full.FnProto.Param,
    ) RuleError!void {
        if (token >= token_tags.len or token_tags[token] != .identifier) return;
        // A parameter of type `type` holds a type, so it is TitleCase whether or
        // not it is marked `comptime` (it is comptime-known either way).
        const what = if (isTypeKeywordExpr(names.file.tree, param.type_expr)) "type parameter" else "parameter";
        try checkHeldName(src, allocator, diagnostics, names, token, what);
    }

    /// True when every `return` of the function gives a struct with no fields.
    /// Returns inside nested functions and containers belong to those and are ignored.
    fn returnsNamespace(tree: *const std.zig.Ast, body_node: std.zig.Ast.Node.Index) bool {
        const tags = tree.nodes.items(.tag);
        const main_tokens = tree.nodes.items(.main_token);
        const token_tags = tree.tokens.items(.tag);
        const body_first = tree.firstToken(body_node);
        const body_last = tree.lastToken(body_node);
        var saw_namespace = false;
        for (tags, 0..) |tag, i| {
            if (tag != .@"return") continue;
            const return_token = main_tokens[i];
            if (return_token < body_first or return_token > body_last) continue;
            if (isInNestedScope(tree, body_first, body_last, return_token)) continue;
            const operand = tree.nodes.items(.data)[i].opt_node.unwrap() orelse return false;
            const operand_idx = @intFromEnum(operand);
            if (!type_exprs.isTypeDefinitionTag(tags[operand_idx])) return false;
            if (!isStructContainer(operand_idx, main_tokens, token_tags)) return false;
            if (containerHasFields(tree, tags, operand_idx)) return false;
            saw_namespace = true;
        }
        return saw_namespace;
    }

    /// True when `token` lies in a function or container declared inside the body range.
    fn isInNestedScope(tree: *const std.zig.Ast, body_first: std.zig.Ast.TokenIndex, body_last: std.zig.Ast.TokenIndex, token: std.zig.Ast.TokenIndex) bool {
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            if (tag != .fn_decl and !type_exprs.isTypeDefinitionTag(tag)) continue;
            const node: std.zig.Ast.Node.Index = @enumFromInt(i);
            const first = tree.firstToken(node);
            const last = tree.lastToken(node);
            if (first <= body_first or last > body_last) continue;
            if (token >= first and token <= last) return true;
        }
        return false;
    }

    /// True when `node` is the primitive `type` itself (as in `T: type` or `fn F() type`).
    fn isTypeKeywordExpr(tree: *const std.zig.Ast, node: ?std.zig.Ast.Node.Index) bool {
        const idx = @intFromEnum(node orelse return false);
        if (tree.nodes.items(.tag)[idx] != .identifier) return false;
        const ident_token = tree.nodes.items(.main_token)[idx];
        if (tree.tokenTag(ident_token) != .identifier) return false;
        return std.mem.eql(u8, tree.tokenSlice(ident_token), "type");
    }

    fn checkIfPayloads(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        names: Names,
        node_idx: u32,
        token_tags: []const std.zig.Token.Tag,
    ) RuleError!void {
        const tree = names.file.tree;
        const full_if = tree.fullIf(@enumFromInt(node_idx)) orelse return;
        if (full_if.payload_token) |tok| {
            try checkPayloadToken(src, allocator, diagnostics, names, token_tags, tok, "payload");
        }
        if (full_if.error_token) |tok| {
            try checkPayloadToken(src, allocator, diagnostics, names, token_tags, tok, "payload");
        }
    }

    fn checkWhilePayloads(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        names: Names,
        node_idx: u32,
        token_tags: []const std.zig.Token.Tag,
    ) RuleError!void {
        const tree = names.file.tree;
        const tags = tree.nodes.items(.tag);
        const full_while = switch (tags[node_idx]) {
            .while_simple => tree.whileSimple(@enumFromInt(node_idx)),
            .while_cont => tree.whileCont(@enumFromInt(node_idx)),
            .@"while" => tree.whileFull(@enumFromInt(node_idx)),
            else => return,
        };

        if (full_while.payload_token) |tok| {
            try checkPayloadToken(src, allocator, diagnostics, names, token_tags, tok, "payload");
        }
        if (full_while.error_token) |tok| {
            try checkPayloadToken(src, allocator, diagnostics, names, token_tags, tok, "payload");
        }
    }

    fn checkForPayloads(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        names: Names,
        node_idx: u32,
        token_tags: []const std.zig.Token.Tag,
    ) RuleError!void {
        const tree = names.file.tree;
        const tags = tree.nodes.items(.tag);
        const full_for = switch (tags[node_idx]) {
            .@"for" => tree.forFull(@enumFromInt(node_idx)),
            .for_simple => tree.forSimple(@enumFromInt(node_idx)),
            else => return,
        };

        try checkForPayloadTokens(src, allocator, diagnostics, names, token_tags, full_for.payload_token);
    }

    fn checkSwitchPayloads(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        names: Names,
        node_idx: u32,
        token_tags: []const std.zig.Token.Tag,
    ) RuleError!void {
        const tree = names.file.tree;
        const full_switch = tree.switchFull(@enumFromInt(node_idx));
        for (full_switch.ast.cases) |case_node| {
            const full_case = tree.fullSwitchCase(case_node) orelse continue;
            if (full_case.payload_token) |tok| {
                try checkPayloadToken(src, allocator, diagnostics, names, token_tags, tok, "payload");
            }
        }
    }

    fn checkCatchPayload(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        names: Names,
        node_idx: u32,
        token_tags: []const std.zig.Token.Tag,
    ) RuleError!void {
        const tree = names.file.tree;
        const main_tokens = tree.nodes.items(.main_token);
        const catch_token = main_tokens[node_idx];
        if (catch_token + 2 >= token_tags.len) return;
        if (token_tags[catch_token + 1] != .pipe) return;
        try checkPayloadToken(src, allocator, diagnostics, names, token_tags, catch_token + 2, "payload");
    }

    fn checkErrdeferPayload(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        names: Names,
        node_idx: u32,
        token_tags: []const std.zig.Token.Tag,
    ) RuleError!void {
        const tree = names.file.tree;
        const payload_token = compat.errdeferData(tree.nodes.items(.data)[node_idx]).payload_token orelse return;
        try checkPayloadToken(src, allocator, diagnostics, names, token_tags, payload_token, "payload");
    }

    fn checkPayloadToken(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        names: Names,
        token_tags: []const std.zig.Token.Tag,
        token: u32,
        kind: []const u8,
    ) RuleError!void {
        if (token >= token_tags.len) return;
        var idx = token;
        if (token_tags[idx] == .pipe) idx += 1;
        if (idx < token_tags.len and token_tags[idx] == .asterisk) idx += 1;
        if (idx < token_tags.len and token_tags[idx] == .identifier) {
            try checkHeldName(src, allocator, diagnostics, names, idx, kind);
        }
    }

    fn checkForPayloadTokens(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        names: Names,
        token_tags: []const std.zig.Token.Tag,
        token: u32,
    ) RuleError!void {
        var idx = token;
        if (idx >= token_tags.len) return;

        if (token_tags[idx] == .pipe) idx += 1;
        while (idx < token_tags.len) : (idx += 1) {
            const tag = token_tags[idx];
            if (tag == .pipe) break;
            if (tag == .asterisk) {
                idx += 1;
                if (idx < token_tags.len and token_tags[idx] == .identifier) {
                    try checkHeldName(src, allocator, diagnostics, names, idx, "payload");
                }
                continue;
            }
            if (tag == .identifier) {
                try checkHeldName(src, allocator, diagnostics, names, idx, "payload");
            }
        }
    }
};

test "isPascalCase" {
    const isPascalCase = IdentifierStyleRule.isPascalCase;
    try std.testing.expect(isPascalCase("Foo"));
    try std.testing.expect(isPascalCase("FooBar"));
    try std.testing.expect(isPascalCase("FooBarBaz"));
    try std.testing.expect(isPascalCase("F"));
    try std.testing.expect(isPascalCase("Type_")); // trailing underscore allowed
    try std.testing.expect(isPascalCase("Sha3_256"));
    try std.testing.expect(!isPascalCase("Sha_256"));
    try std.testing.expect(!isPascalCase("foo"));
    try std.testing.expect(!isPascalCase("fooBar"));
    try std.testing.expect(!isPascalCase("foo_bar"));
    try std.testing.expect(!isPascalCase("Foo_Bar"));
    try std.testing.expect(!isPascalCase("FOO_BAR"));
}

test "isCamelCase" {
    const isCamelCase = IdentifierStyleRule.isCamelCase;
    try std.testing.expect(isCamelCase("foo"));
    try std.testing.expect(isCamelCase("fooBar"));
    try std.testing.expect(isCamelCase("fooBarBaz"));
    try std.testing.expect(isCamelCase("f"));
    try std.testing.expect(!isCamelCase("Foo"));
    try std.testing.expect(!isCamelCase("FooBar"));
    try std.testing.expect(!isCamelCase("foo_bar"));
    try std.testing.expect(!isCamelCase("foo_Bar"));
}

test "isSnakeCase" {
    const isSnakeCase = IdentifierStyleRule.isSnakeCase;
    try std.testing.expect(isSnakeCase("foo"));
    try std.testing.expect(isSnakeCase("foo_bar"));
    try std.testing.expect(isSnakeCase("foo_bar_baz"));
    try std.testing.expect(!isSnakeCase("fooBar"));
    try std.testing.expect(!isSnakeCase("FooBar"));
    try std.testing.expect(!isSnakeCase("foo_Bar"));
    try std.testing.expect(!isSnakeCase("FOO"));
    try std.testing.expect(!isSnakeCase("FOO_BAR"));
}

test "isLowerSnakeCase" {
    const isLowerSnakeCase = IdentifierStyleRule.isLowerSnakeCase;
    try std.testing.expect(isLowerSnakeCase("foo"));
    try std.testing.expect(isLowerSnakeCase("foo_bar"));
    try std.testing.expect(isLowerSnakeCase("foo2_bar3"));
    try std.testing.expect(!isLowerSnakeCase("FOO"));
    try std.testing.expect(!isLowerSnakeCase("Foo"));
    try std.testing.expect(!isLowerSnakeCase("foo_Bar"));
}

test "isScreamingSnakeCase" {
    const isScreamingSnakeCase = IdentifierStyleRule.isScreamingSnakeCase;
    try std.testing.expect(isScreamingSnakeCase("FOO"));
    try std.testing.expect(isScreamingSnakeCase("FOO_BAR"));
    try std.testing.expect(isScreamingSnakeCase("FOO2_BAR3"));
    try std.testing.expect(isScreamingSnakeCase("MAX_SIZE"));
    try std.testing.expect(!isScreamingSnakeCase("foo"));
    try std.testing.expect(!isScreamingSnakeCase("Foo"));
    try std.testing.expect(!isScreamingSnakeCase("foo_Bar"));
}
