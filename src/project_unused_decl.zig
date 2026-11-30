const std = @import("std");
const compat = @import("compat.zig");
const ast_walk = @import("ast_walk.zig");
const call_resolver = @import("analysis/call_resolver.zig");
const Diagnostic = @import("diagnostic.zig").Diagnostic;
const import_resolver = @import("analysis/import_resolver.zig");
const Source = @import("source.zig").Source;
const suppression = @import("suppression.zig");

const rule_id = "unused-decl";
const fieldAccessName = import_resolver.fieldAccessName;
const identifierName = import_resolver.identifierName;
const importPathFromBuiltinCall = import_resolver.importPathFromBuiltinCall;
const isVarDeclTag = import_resolver.isVarDeclTag;
const normalizeIdentifier = import_resolver.normalizeIdentifier;
const pathsEquivalent = import_resolver.pathsEquivalent;

const DeclKind = enum {
    function,
    type_decl,
    constant,
    variable,
    declaration,

    fn description(self: DeclKind) []const u8 {
        return switch (self) {
            .function => "Function",
            .type_decl => "Type",
            .constant => "Constant",
            .variable => "Variable",
            .declaration => "Declaration",
        };
    }
};

const FileInfo = struct {
    path: []const u8,
    content: [:0]const u8,
    tree: std.zig.Ast,
    suppressions: suppression.SuppressionMap,

    fn deinit(self: *FileInfo, allocator: std.mem.Allocator) void {
        self.suppressions.deinit();
        self.tree.deinit(allocator);
        allocator.free(self.content.ptr[0 .. self.content.len + 1]);
    }
};

const DeclInfo = struct {
    file_index: usize,
    node_index: u32,
    name: []const u8,
    normalized_name: []const u8,
    byte_offset: usize,
    kind: DeclKind,

    fn deinit(self: *DeclInfo, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.normalized_name);
    }
};

const ProjectContext = struct {
    io_context: *compat.Context,
    allocator: std.mem.Allocator,
    files: []const import_resolver.File,
    api_roots: std.ArrayList(usize) = .empty,

    fn init(io_context: *compat.Context, allocator: std.mem.Allocator, files: []const import_resolver.File) ProjectContext {
        return .{
            .io_context = io_context,
            .allocator = allocator,
            .files = files,
        };
    }

    fn deinit(self: *ProjectContext) void {
        self.api_roots.deinit(self.allocator);
    }

    fn collectApiRoots(self: *ProjectContext) !void {
        for (self.files, 0..) |*file, file_index| {
            if (!std.mem.eql(u8, std.fs.path.basename(file.path), "build.zig")) continue;
            try self.collectBuildRootSourceFiles(file_index);
        }
        try self.collectExternalBuildRootSourceFiles("build.zig");
    }

    fn isPublicApiFile(self: *const ProjectContext, file_index: usize) bool {
        if (self.containsApiRoot(file_index)) return true;

        const target_path = self.files[file_index].path;
        for (self.api_roots.items) |root_index| {
            if (import_resolver.filePubliclyImportsPath(self.files, root_index, target_path)) return true;
        }
        return false;
    }

    fn containsApiRoot(self: *const ProjectContext, file_index: usize) bool {
        for (self.api_roots.items) |root_index| {
            if (root_index == file_index) return true;
        }
        return false;
    }

    fn appendApiRoot(self: *ProjectContext, file_index: usize) !void {
        if (self.containsApiRoot(file_index)) return;
        try self.api_roots.append(self.allocator, file_index);
    }

    fn collectBuildRootSourceFiles(self: *ProjectContext, build_file_index: usize) !void {
        try self.collectBuildRootSourceFilesFromTree(self.files[build_file_index].tree, self.files[build_file_index].path);
    }

    fn collectExternalBuildRootSourceFiles(self: *ProjectContext, build_path: []const u8) !void {
        if (import_resolver.findFileIndexByPath(self.files, build_path) != null) return;

        const max_size = 10 * 1024 * 1024;
        // Sentinel needed for std.zig.Ast.parse; free accounts for sentinel byte below.
        // zwanzig-disable-next-line: sentinel-alloc
        const content = compat.readFileAlloc(self.io_context, self.allocator, build_path, max_size) catch return;
        defer self.allocator.free(content.ptr[0 .. content.len + 1]);

        var tree = try compat.parseAst(self.allocator, content);
        defer tree.deinit(self.allocator);

        try self.collectBuildRootSourceFilesFromTree(&tree, build_path);
    }

    fn collectBuildRootSourceFilesFromTree(self: *ProjectContext, tree: *const std.zig.Ast, build_path: []const u8) !void {
        const token_tags = tree.tokens.items(.tag);
        for (token_tags, 0..) |_, token_index| {
            if (!std.mem.eql(u8, tree.tokenSlice(@intCast(token_index)), "root_source_file")) continue;

            var scan_token = token_index + 1;
            var remaining: usize = 24;
            while (scan_token < token_tags.len and remaining > 0) : ({
                scan_token += 1;
                remaining -= 1;
            }) {
                if (token_tags[scan_token] != .string_literal) continue;
                const literal = tree.tokenSlice(@intCast(scan_token));
                if (literal.len < 2) continue;
                const root_path = literal[1 .. literal.len - 1];
                if (import_resolver.resolveImportToFileIndex(self.files, build_path, root_path)) |root_index| {
                    try self.appendApiRoot(root_index);
                }
                break;
            }
        }
    }
};

pub fn analyze(
    io_context: *compat.Context,
    allocator: std.mem.Allocator,
    file_paths: []const []const u8,
    diagnostics: *std.ArrayList(Diagnostic),
) !void {
    if (file_paths.len < 2) return;

    var files: std.ArrayList(FileInfo) = .empty;
    defer {
        for (files.items) |*file| file.deinit(allocator);
        files.deinit(allocator);
    }

    for (file_paths) |path| {
        if (containsPath(files.items, path)) continue;

        const max_size = 10 * 1024 * 1024;
        // Sentinel needed for std.zig.Ast.parse; free accounts for sentinel byte below.
        // zwanzig-disable-next-line: sentinel-alloc
        const content = try compat.readFileAlloc(io_context, allocator, path, max_size);
        errdefer allocator.free(content.ptr[0 .. content.len + 1]);

        var tree = try compat.parseAst(allocator, content);
        errdefer tree.deinit(allocator);

        var suppressions = try suppression.parseSuppressions(allocator, content);
        errdefer suppressions.deinit();

        try files.append(allocator, .{
            .path = path,
            .content = content,
            .tree = tree,
            .suppressions = suppressions,
        });
    }

    if (files.items.len < 2) return;

    const resolver_files = try makeResolverFiles(allocator, files.items);
    defer allocator.free(resolver_files);

    var project = ProjectContext.init(io_context, allocator, resolver_files);
    defer project.deinit();
    try project.collectApiRoots();

    var decls: std.ArrayList(DeclInfo) = .empty;
    defer {
        for (decls.items) |*decl| decl.deinit(allocator);
        decls.deinit(allocator);
    }

    for (files.items, 0..) |*file, file_index| {
        if (project.isPublicApiFile(file_index)) continue;
        try collectPublicRootDecls(allocator, &file.tree, file.path, file_index, &decls);
    }

    var resolution = try Resolution.init(allocator, resolver_files);
    defer resolution.deinit();

    const used = try collectProjectUsedDecls(allocator, files.items, &resolution, decls.items);
    defer allocator.free(used);

    for (decls.items, 0..) |decl, decl_index| {
        if (used[decl_index]) continue;
        var source = Source.init(allocator, files.items[decl.file_index].path, files.items[decl.file_index].content);
        defer source.deinit();
        const range = try source.byteRangeToSourceRange(decl.byte_offset, decl.byte_offset + decl.name.len);

        if (files.items[decl.file_index].suppressions.isSuppressed(range.start.line, rule_id)) continue;

        const message = try std.fmt.allocPrint(
            allocator,
            "{s} '{s}' is never used by another analyzed file",
            .{ decl.kind.description(), decl.name },
        );
        defer allocator.free(message);

        var diag = try Diagnostic.init(
            allocator,
            files.items[decl.file_index].path,
            rule_id,
            .warning,
            message,
            range,
        );
        errdefer diag.deinit(allocator);
        try diagnostics.append(allocator, diag);
    }
}

/// Memoized cross-file resolution and per-file name indexes, shared by every
/// declaration of one pass. Each declaration looks up the nodes that carry its
/// name instead of scanning every file again.
const Resolution = struct {
    arena: std.heap.ArenaAllocator,
    files: []const import_resolver.File,
    file_indexes: []FileIndex,
    import_targets: import_resolver.ImportTargets,
    type_cache: call_resolver.ProjectTypeCache,

    const Error = std.mem.Allocator.Error;

    const NodeList = std.ArrayList(u32);

    const FileIndex = struct {
        /// Identifier nodes by normalized name.
        identifiers: std.StringHashMapUnmanaged(NodeList) = .empty,
        /// Field-access nodes by normalized field name.
        field_accesses: std.StringHashMapUnmanaged(NodeList) = .empty,
        /// Typed variable declarations by the method their initializer calls on
        /// the result location type (see `call_resolver.implicitResultMethodName`).
        typed_var_decls_by_method: std.StringHashMapUnmanaged(NodeList) = .empty,
        /// Whether any token reads `usingnamespace`; files without one never
        /// reach other files' declarations through it.
        has_usingnamespace: bool = false,
        /// `fileUsingnamespaceImportsPath` results by target file index.
        usingnamespace_imports: std.AutoHashMapUnmanaged(usize, bool) = .empty,
    };

    fn init(allocator: std.mem.Allocator, files: []const import_resolver.File) Error!Resolution {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const arena_allocator = arena.allocator();

        const file_indexes = try arena_allocator.alloc(FileIndex, files.len);
        for (files, file_indexes) |file, *file_index| {
            file_index.* = try indexFile(arena_allocator, file.tree);
        }

        var import_targets = try import_resolver.ImportTargets.init(allocator, files);
        errdefer import_targets.deinit();
        var type_cache = try call_resolver.ProjectTypeCache.init(allocator, files.len);
        errdefer type_cache.deinit();

        return .{
            .arena = arena,
            .files = files,
            .file_indexes = file_indexes,
            .import_targets = import_targets,
            .type_cache = type_cache,
        };
    }

    fn deinit(self: *Resolution) void {
        self.type_cache.deinit();
        self.import_targets.deinit();
        self.arena.deinit();
    }

    fn indexFile(allocator: std.mem.Allocator, tree: *const std.zig.Ast) Error!FileIndex {
        var index: FileIndex = .{};
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);
        const main_tokens = tree.nodes.items(.main_token);

        for (tags, 0..) |tag, node_index| {
            switch (tag) {
                .identifier => {
                    const name = normalizeIdentifier(tree.tokenSlice(main_tokens[node_index]));
                    try appendNode(allocator, &index.identifiers, name, node_index);
                },
                .field_access => {
                    const name = normalizeIdentifier(tree.tokenSlice(datas[node_index].node_and_token[1]));
                    try appendNode(allocator, &index.field_accesses, name, node_index);
                },
                .simple_var_decl,
                .aligned_var_decl,
                .global_var_decl,
                .local_var_decl,
                => {
                    const full = tree.fullVarDecl(@enumFromInt(node_index)) orelse continue;
                    if (full.ast.type_node == .none) continue;
                    const init_node = full.ast.init_node.unwrap() orelse continue;
                    const method_name = call_resolver.implicitResultMethodName(tree, @intFromEnum(init_node)) orelse continue;
                    try appendNode(allocator, &index.typed_var_decls_by_method, method_name, node_index);
                },
                else => {},
            }
        }

        for (0..tree.tokens.len) |token_index| {
            if (std.mem.eql(u8, tree.tokenSlice(@intCast(token_index)), "usingnamespace")) {
                index.has_usingnamespace = true;
                break;
            }
        }
        return index;
    }

    fn appendNode(
        allocator: std.mem.Allocator,
        map: *std.StringHashMapUnmanaged(NodeList),
        name: []const u8,
        node_index: usize,
    ) Error!void {
        const entry = try map.getOrPut(allocator, name);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(allocator, @intCast(node_index));
    }

    fn nodesNamed(map: *const std.StringHashMapUnmanaged(NodeList), name: []const u8) []const u32 {
        const list = map.get(name) orelse return &.{};
        return list.items;
    }

    fn usingnamespaceImportsFile(self: *Resolution, file_index: usize, target_index: usize) Error!bool {
        const index = &self.file_indexes[file_index];
        if (!index.has_usingnamespace) return false;
        if (index.usingnamespace_imports.get(target_index)) |cached| return cached;

        const file = self.files[file_index];
        const result = import_resolver.fileUsingnamespaceImportsPath(self.files, file.tree, file.path, self.files[target_index].path);
        try index.usingnamespace_imports.put(self.arena.allocator(), target_index, result);
        return result;
    }
};

fn containsPath(files: []const FileInfo, path: []const u8) bool {
    return findFileIndexByPath(files, path) != null;
}

fn findFileIndexByPath(files: []const FileInfo, path: []const u8) ?usize {
    for (files, 0..) |file, file_index| {
        if (std.mem.eql(u8, file.path, path) or pathsEquivalent(file.path, path)) return file_index;
    }
    return null;
}

fn makeResolverFiles(allocator: std.mem.Allocator, files: []FileInfo) ![]import_resolver.File {
    const resolver_files = try allocator.alloc(import_resolver.File, files.len);
    for (files, 0..) |*file, index| {
        resolver_files[index] = .{
            .path = file.path,
            .tree = &file.tree,
        };
    }
    return resolver_files;
}

fn collectPublicRootDecls(
    allocator: std.mem.Allocator,
    tree: *const std.zig.Ast,
    path: []const u8,
    file_index: usize,
    decls: *std.ArrayList(DeclInfo),
) !void {
    const tags = tree.nodes.items(.tag);
    const token_starts = tree.tokens.items(.start);

    for (tree.rootDecls()) |decl_idx| {
        const idx = @intFromEnum(decl_idx);
        const info = switch (tags[idx]) {
            .simple_var_decl,
            .aligned_var_decl,
            .global_var_decl,
            => try extractPublicVarDecl(allocator, tree, @intCast(idx), token_starts, file_index),
            .fn_decl,
            .fn_proto,
            .fn_proto_simple,
            .fn_proto_one,
            .fn_proto_multi,
            => try extractPublicFnDecl(allocator, tree, @intCast(idx), token_starts, file_index),
            else => null,
        };

        if (info) |decl| {
            if (isIgnoredPublicDecl(path, decl.name)) {
                var mutable_decl = decl;
                mutable_decl.deinit(allocator);
                continue;
            }
            var mutable_decl = decl;
            errdefer mutable_decl.deinit(allocator);
            try decls.append(allocator, mutable_decl);
        }
    }
}

fn extractPublicVarDecl(
    allocator: std.mem.Allocator,
    tree: *const std.zig.Ast,
    node_idx: u32,
    token_starts: []const u32,
    file_index: usize,
) !?DeclInfo {
    const full = tree.fullVarDecl(@enumFromInt(node_idx)) orelse return null;
    if (!isPubToken(tree, full.visib_token)) return null;
    if (full.extern_export_token != null) return null;
    if (isPublicAliasDecl(tree, full)) return null;

    const token_tags = tree.tokens.items(.tag);
    const name_token = full.ast.mut_token + 1;
    if (name_token >= token_tags.len) return null;
    if (token_tags[name_token] != .identifier) return null;

    const name = tree.tokenSlice(name_token);
    return try makeDeclInfo(
        allocator,
        file_index,
        node_idx,
        name,
        token_starts[name_token],
        classifyVarDecl(tree, full),
    );
}

fn extractPublicFnDecl(
    allocator: std.mem.Allocator,
    tree: *const std.zig.Ast,
    node_idx: u32,
    token_starts: []const u32,
    file_index: usize,
) !?DeclInfo {
    const tags = tree.nodes.items(.tag);
    const tag = tags[node_idx];
    var buffer: [1]std.zig.Ast.Node.Index = undefined;

    return switch (tag) {
        .fn_decl => blk: {
            const data = tree.nodes.items(.data)[node_idx];
            const proto_node = @intFromEnum(data.node_and_node[0]);
            break :blk extractPublicFnDecl(allocator, tree, proto_node, token_starts, file_index);
        },
        .fn_proto => extractPublicFnProto(
            allocator,
            tree,
            node_idx,
            tree.fnProto(@enumFromInt(node_idx)),
            token_starts,
            file_index,
        ),
        .fn_proto_simple => extractPublicFnProto(
            allocator,
            tree,
            node_idx,
            tree.fnProtoSimple(&buffer, @enumFromInt(node_idx)),
            token_starts,
            file_index,
        ),
        .fn_proto_one => extractPublicFnProto(
            allocator,
            tree,
            node_idx,
            tree.fnProtoOne(&buffer, @enumFromInt(node_idx)),
            token_starts,
            file_index,
        ),
        .fn_proto_multi => extractPublicFnProto(
            allocator,
            tree,
            node_idx,
            tree.fnProtoMulti(@enumFromInt(node_idx)),
            token_starts,
            file_index,
        ),
        else => null,
    };
}

fn extractPublicFnProto(
    allocator: std.mem.Allocator,
    tree: *const std.zig.Ast,
    node_idx: u32,
    proto: std.zig.Ast.full.FnProto,
    token_starts: []const u32,
    file_index: usize,
) !?DeclInfo {
    if (!isPubToken(tree, proto.visib_token)) return null;
    if (proto.extern_export_inline_token) |tok| {
        const tag = tree.tokenTag(tok);
        if (tag == .keyword_extern or tag == .keyword_export) return null;
    }

    const name_token = proto.name_token orelse return null;
    if (tree.tokenTag(name_token) != .identifier) return null;

    return try makeDeclInfo(
        allocator,
        file_index,
        node_idx,
        tree.tokenSlice(name_token),
        token_starts[name_token],
        .function,
    );
}

fn makeDeclInfo(
    allocator: std.mem.Allocator,
    file_index: usize,
    node_index: u32,
    name: []const u8,
    byte_offset: usize,
    kind: DeclKind,
) !DeclInfo {
    const name_copy = try allocator.dupe(u8, name);
    errdefer allocator.free(name_copy);
    const normalized_copy = try allocator.dupe(u8, normalizeIdentifier(name));
    return .{
        .file_index = file_index,
        .node_index = node_index,
        .name = name_copy,
        .normalized_name = normalized_copy,
        .byte_offset = byte_offset,
        .kind = kind,
    };
}

fn isPubToken(tree: *const std.zig.Ast, token: ?std.zig.Ast.TokenIndex) bool {
    const tok = token orelse return false;
    return tree.tokenTag(tok) == .keyword_pub;
}

fn isPublicAliasDecl(tree: *const std.zig.Ast, full: std.zig.Ast.full.VarDecl) bool {
    if (tree.tokenTag(full.ast.mut_token) != .keyword_const) return false;

    const init_node = full.ast.init_node.unwrap() orelse return false;
    const init_idx = @intFromEnum(init_node);
    const tags = tree.nodes.items(.tag);
    if (init_idx >= tags.len) return false;

    const name_token = full.ast.mut_token + 1;
    if (name_token >= tree.tokens.len or tree.tokenTag(name_token) != .identifier) return false;
    const public_name = tree.tokenSlice(name_token);

    return switch (tags[init_idx]) {
        .identifier => isReexportAlias(public_name, identifierName(tree, init_idx) orelse return false),
        .field_access => isReexportAlias(public_name, fieldAccessName(tree, init_idx) orelse return false),
        .builtin_call,
        .builtin_call_comma,
        .builtin_call_two,
        .builtin_call_two_comma,
        => isImportBuiltinCall(tree, init_idx),
        else => false,
    };
}

fn isImportBuiltinCall(tree: *const std.zig.Ast, node_idx: usize) bool {
    return importPathFromBuiltinCall(tree, node_idx) != null;
}

fn classifyVarDecl(tree: *const std.zig.Ast, full: std.zig.Ast.full.VarDecl) DeclKind {
    if (full.ast.init_node.unwrap()) |init_node| {
        const tag = tree.nodes.items(.tag)[@intFromEnum(init_node)];
        if (isContainerTag(tag) or tag == .error_set_decl) return .type_decl;
    }
    const mut_tag = tree.tokenTag(full.ast.mut_token);
    if (mut_tag == .keyword_const) return .constant;
    if (mut_tag == .keyword_var) return .variable;
    return .declaration;
}

fn collectProjectUsedDecls(
    allocator: std.mem.Allocator,
    files: []const FileInfo,
    resolution: *Resolution,
    decls: []const DeclInfo,
) ![]bool {
    const used = try allocator.alloc(bool, decls.len);
    errdefer allocator.free(used);
    @memset(used, false);

    for (decls, 0..) |decl, decl_index| {
        if (try isReferencedWithinDeclFile(resolution, decl) or try isReferencedFromAnotherFile(files, resolution, decl)) {
            used[decl_index] = true;
        }
    }

    var changed = true;
    while (changed) {
        changed = false;
        for (decls, 0..) |decl, decl_index| {
            if (!used[decl_index]) continue;
            if (try markPublicSurfaceReferences(files, decls, used, decl)) changed = true;
        }
    }

    return used;
}

fn isReferencedWithinDeclFile(resolution: *Resolution, decl: DeclInfo) Resolution.Error!bool {
    const identifiers = &resolution.file_indexes[decl.file_index].identifiers;
    for (Resolution.nodesNamed(identifiers, decl.normalized_name)) |node_index| {
        if (node_index != decl.node_index) return true;
    }

    if (try fileReferencesDeclByTypedReceiver(resolution, decl.file_index, decl.file_index, decl.normalized_name)) return true;

    return false;
}

fn isReferencedFromAnotherFile(files: []const FileInfo, resolution: *Resolution, decl: DeclInfo) Resolution.Error!bool {
    const decl_file = files[decl.file_index];
    for (files, 0..) |*file, file_index| {
        if (file_index == decl.file_index) continue;
        if (std.mem.eql(u8, file.path, decl_file.path)) continue;
        if (try fileReferencesDecl(resolution, file_index, decl.file_index, decl.normalized_name)) return true;
    }
    return false;
}

fn markPublicSurfaceReferences(
    files: []const FileInfo,
    decls: []const DeclInfo,
    used: []bool,
    decl: DeclInfo,
) !bool {
    const file = &files[decl.file_index];
    var scanner = PublicSurfaceScanner{
        .tree = &file.tree,
        .decls = decls,
        .used = used,
        .file_index = decl.file_index,
    };
    try scanner.scanDecl(decl.node_index);
    return scanner.changed;
}

const PublicSurfaceScanner = struct {
    tree: *const std.zig.Ast,
    decls: []const DeclInfo,
    used: []bool,
    file_index: usize,
    changed: bool = false,
    stop: bool = false,

    fn scanDecl(self: *PublicSurfaceScanner, node: u32) anyerror!void {
        const tags = self.tree.nodes.items(.tag);
        if (node >= tags.len) return;

        switch (tags[node]) {
            .simple_var_decl,
            .aligned_var_decl,
            .global_var_decl,
            => try self.scanVarDeclSurface(node),
            .fn_decl => {
                const data = self.tree.nodes.items(.data)[node];
                try self.scanFnProto(@intFromEnum(data.node_and_node[0]));
            },
            .fn_proto,
            .fn_proto_simple,
            .fn_proto_one,
            .fn_proto_multi,
            => try self.scanFnProto(node),
            else => {},
        }
    }

    fn scanVarDeclSurface(self: *PublicSurfaceScanner, node: u32) anyerror!void {
        const full = self.tree.fullVarDecl(@enumFromInt(node)) orelse return;
        try self.scanOptionalNode(full.ast.type_node);

        const init_node = full.ast.init_node.unwrap() orelse return;
        const init_idx = @intFromEnum(init_node);
        const tags = self.tree.nodes.items(.tag);
        if (init_idx < tags.len and isContainerTag(tags[init_idx])) {
            try self.scanContainerSurface(init_idx);
        } else {
            try self.scanNode(init_idx);
        }
    }

    fn scanFnProto(self: *PublicSurfaceScanner, node: u32) anyerror!void {
        const tags = self.tree.nodes.items(.tag);
        if (node >= tags.len) return;

        var buffer: [1]std.zig.Ast.Node.Index = undefined;
        const proto = switch (tags[node]) {
            .fn_proto => self.tree.fnProto(@enumFromInt(node)),
            .fn_proto_simple => self.tree.fnProtoSimple(&buffer, @enumFromInt(node)),
            .fn_proto_one => self.tree.fnProtoOne(&buffer, @enumFromInt(node)),
            .fn_proto_multi => self.tree.fnProtoMulti(@enumFromInt(node)),
            else => return,
        };

        for (proto.ast.params) |param| try self.scanParam(@intFromEnum(param));
        try self.scanOptionalNode(proto.ast.return_type);
        try self.scanOptionalNode(proto.ast.align_expr);
        try self.scanOptionalNode(proto.ast.addrspace_expr);
        try self.scanOptionalNode(proto.ast.section_expr);
        try self.scanOptionalNode(proto.ast.callconv_expr);
    }

    fn scanParam(self: *PublicSurfaceScanner, node: u32) anyerror!void {
        const tags = self.tree.nodes.items(.tag);
        if (node >= tags.len) return;

        if (isVarDeclTag(tags[node])) {
            const full = self.tree.fullVarDecl(@enumFromInt(node)) orelse return;
            try self.scanOptionalNode(full.ast.type_node);
            return;
        }

        try self.scanNode(node);
    }

    fn scanContainerSurface(self: *PublicSurfaceScanner, node: u32) anyerror!void {
        const tags = self.tree.nodes.items(.tag);
        if (node >= tags.len) return;

        switch (tags[node]) {
            .container_decl,
            .container_decl_trailing,
            => try self.scanContainerDeclComponents(self.tree.containerDecl(@enumFromInt(node))),
            .container_decl_two,
            .container_decl_two_trailing,
            => {
                var buffer: [2]std.zig.Ast.Node.Index = undefined;
                try self.scanContainerDeclComponents(self.tree.containerDeclTwo(&buffer, @enumFromInt(node)));
            },
            .container_decl_arg,
            .container_decl_arg_trailing,
            => try self.scanContainerDeclComponents(self.tree.containerDeclArg(@enumFromInt(node))),
            .tagged_union,
            .tagged_union_trailing,
            => try self.scanContainerDeclComponents(self.tree.taggedUnion(@enumFromInt(node))),
            .tagged_union_enum_tag,
            .tagged_union_enum_tag_trailing,
            => try self.scanContainerDeclComponents(self.tree.taggedUnionEnumTag(@enumFromInt(node))),
            .tagged_union_two,
            .tagged_union_two_trailing,
            => {
                var buffer: [2]std.zig.Ast.Node.Index = undefined;
                try self.scanContainerDeclComponents(self.tree.taggedUnionTwo(&buffer, @enumFromInt(node)));
            },
            else => {},
        }
    }

    fn scanContainerDeclComponents(
        self: *PublicSurfaceScanner,
        container: std.zig.Ast.full.ContainerDecl,
    ) anyerror!void {
        if (container.ast.arg.unwrap()) |arg_node| try self.scanNode(@intFromEnum(arg_node));

        const tags = self.tree.nodes.items(.tag);
        for (container.ast.members) |member_node| {
            const member = @intFromEnum(member_node);
            if (member >= tags.len) continue;

            switch (tags[member]) {
                .container_field,
                .container_field_init,
                .container_field_align,
                => try self.scanContainerField(member),
                .simple_var_decl,
                .aligned_var_decl,
                .global_var_decl,
                => {
                    const full = self.tree.fullVarDecl(@enumFromInt(member)) orelse continue;
                    if (isPubToken(self.tree, full.visib_token)) try self.scanVarDeclSurface(member);
                },
                .fn_decl,
                .fn_proto,
                .fn_proto_simple,
                .fn_proto_one,
                .fn_proto_multi,
                => if (isPublicFnDecl(self.tree, member)) try self.scanDecl(member),
                else => {},
            }
        }
    }

    fn scanContainerField(self: *PublicSurfaceScanner, node: u32) anyerror!void {
        const field = self.tree.fullContainerField(@enumFromInt(node)) orelse return;
        try self.scanOptionalNode(field.ast.type_expr);
        try self.scanOptionalNode(field.ast.value_expr);
        try self.scanOptionalNode(field.ast.align_expr);
    }

    fn scanOptionalNode(self: *PublicSurfaceScanner, node_opt: std.zig.Ast.Node.OptionalIndex) anyerror!void {
        if (node_opt.unwrap()) |node| try self.scanNode(@intFromEnum(node));
    }

    fn scanNode(self: *PublicSurfaceScanner, node: u32) anyerror!void {
        try ast_walk.walk(PublicSurfaceScanner, self.tree, node, self);
    }

    pub fn visit(
        self: *PublicSurfaceScanner,
        tree: *const std.zig.Ast,
        node: u32,
        tag: std.zig.Ast.Node.Tag,
    ) anyerror!void {
        if (tag != .identifier) return;

        const main_tokens = tree.nodes.items(.main_token);
        if (node >= main_tokens.len) return;
        self.markIdentifier(tree.tokenSlice(main_tokens[node]));
    }

    fn markIdentifier(self: *PublicSurfaceScanner, identifier: []const u8) void {
        const normalized = normalizeIdentifier(identifier);
        for (self.decls, 0..) |candidate, candidate_index| {
            if (candidate.file_index != self.file_index) continue;
            if (self.used[candidate_index]) continue;
            if (!std.mem.eql(u8, candidate.normalized_name, normalized)) continue;

            self.used[candidate_index] = true;
            self.changed = true;
        }
    }
};

fn fileReferencesDecl(
    resolution: *Resolution,
    file_index: usize,
    decl_file_index: usize,
    normalized_name: []const u8,
) Resolution.Error!bool {
    if (try fileReferencesDeclByFieldAccess(resolution, file_index, decl_file_index, normalized_name)) return true;
    if (try fileReferencesDeclByTypedReceiver(resolution, file_index, decl_file_index, normalized_name)) return true;
    if (try resolution.usingnamespaceImportsFile(file_index, decl_file_index) and fileReferencesBareName(resolution, file_index, normalized_name)) return true;
    return false;
}

fn fileReferencesDeclByFieldAccess(
    resolution: *Resolution,
    file_index: usize,
    decl_file_index: usize,
    normalized_name: []const u8,
) Resolution.Error!bool {
    const datas = resolution.files[file_index].tree.nodes.items(.data);
    const field_accesses = &resolution.file_indexes[file_index].field_accesses;

    for (Resolution.nodesNamed(field_accesses, normalized_name)) |node_index| {
        const lhs = @intFromEnum(datas[node_index].node_and_token[0]);
        if (try resolution.import_targets.nodeRefersToFile(file_index, lhs, decl_file_index)) return true;
    }
    return false;
}

fn fileReferencesDeclByTypedReceiver(
    resolution: *Resolution,
    file_index: usize,
    decl_file_index: usize,
    normalized_name: []const u8,
) Resolution.Error!bool {
    const tree = resolution.files[file_index].tree;
    const datas = tree.nodes.items(.data);
    const index = &resolution.file_indexes[file_index];

    const resolver = call_resolver.ProjectTypeResolver{
        .files = resolution.files,
        .file_index = file_index,
        .cache = &resolution.type_cache,
    };

    for (Resolution.nodesNamed(&index.field_accesses, normalized_name)) |node_index| {
        const receiver = @intFromEnum(datas[node_index].node_and_token[0]);
        if (try resolver.resolveExprType(receiver)) |receiver_type| {
            if (receiver_type.file_index == decl_file_index) return true;
        }
    }

    for (Resolution.nodesNamed(&index.typed_var_decls_by_method, normalized_name)) |node_index| {
        const full = tree.fullVarDecl(@enumFromInt(node_index)) orelse continue;
        if (try resolver.varDeclInitializerReferencesExpectedTypeMethod(full, decl_file_index, normalized_name)) return true;
    }

    return false;
}

fn fileReferencesBareName(resolution: *const Resolution, file_index: usize, normalized_name: []const u8) bool {
    return resolution.file_indexes[file_index].identifiers.contains(normalized_name);
}

fn isReexportAlias(public_name: []const u8, referenced_name: []const u8) bool {
    const normalized_public = normalizeIdentifier(public_name);
    const normalized_referenced = normalizeIdentifier(referenced_name);
    if (std.mem.eql(u8, normalized_public, normalized_referenced)) return true;
    return isTypeLikeName(normalized_public) and isTypeLikeName(normalized_referenced);
}

fn isTypeLikeName(name: []const u8) bool {
    if (name.len == 0) return false;
    return std.ascii.isUpper(name[0]);
}

fn isIgnoredPublicDecl(path: []const u8, name: []const u8) bool {
    if (isSpecialName(name)) return true;
    return std.mem.eql(u8, std.fs.path.basename(path), "build.zig") and std.mem.eql(u8, name, "build");
}

fn isSpecialName(name: []const u8) bool {
    if (name.len > 0 and name[0] == '_') return true;
    if (std.mem.eql(u8, name, "main")) return true;
    if (std.mem.eql(u8, name, "panic")) return true;
    if (std.mem.eql(u8, name, "std_options")) return true;
    return false;
}

fn isPublicFnDecl(tree: *const std.zig.Ast, node: u32) bool {
    const tags = tree.nodes.items(.tag);
    if (node >= tags.len) return false;

    var buffer: [1]std.zig.Ast.Node.Index = undefined;
    const proto = switch (tags[node]) {
        .fn_decl => blk: {
            const data = tree.nodes.items(.data)[node];
            const proto_node = @intFromEnum(data.node_and_node[0]);
            break :blk switch (tags[proto_node]) {
                .fn_proto => tree.fnProto(@enumFromInt(proto_node)),
                .fn_proto_simple => tree.fnProtoSimple(&buffer, @enumFromInt(proto_node)),
                .fn_proto_one => tree.fnProtoOne(&buffer, @enumFromInt(proto_node)),
                .fn_proto_multi => tree.fnProtoMulti(@enumFromInt(proto_node)),
                else => return false,
            };
        },
        .fn_proto => tree.fnProto(@enumFromInt(node)),
        .fn_proto_simple => tree.fnProtoSimple(&buffer, @enumFromInt(node)),
        .fn_proto_one => tree.fnProtoOne(&buffer, @enumFromInt(node)),
        .fn_proto_multi => tree.fnProtoMulti(@enumFromInt(node)),
        else => return false,
    };

    return isPubToken(tree, proto.visib_token);
}

fn isContainerTag(tag: std.zig.Ast.Node.Tag) bool {
    return switch (tag) {
        .container_decl,
        .container_decl_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
        .tagged_union,
        .tagged_union_trailing,
        .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing,
        .tagged_union_two,
        .tagged_union_two_trailing,
        => true,
        else => false,
    };
}

test "project unused declarations ignore Zig build entrypoint" {
    try std.testing.expect(isIgnoredPublicDecl("build.zig", "build"));
    try std.testing.expect(isIgnoredPublicDecl("workspace/build.zig", "build"));
    try std.testing.expect(!isIgnoredPublicDecl("src/lib.zig", "build"));
    try std.testing.expect(!isIgnoredPublicDecl("build.zig", "helper"));
}

const GeneratedProject = struct {
    allocator: std.mem.Allocator,
    io_context: compat.Context,
    dir: compat.TestDir,
    paths: std.ArrayList([]const u8) = .empty,
    diagnostics: std.ArrayList(Diagnostic) = .empty,

    fn init(allocator: std.mem.Allocator) !GeneratedProject {
        return .{
            .allocator = allocator,
            .io_context = try compat.Context.init(allocator, 1),
            .dir = compat.TestDir.init(),
        };
    }

    fn deinit(self: *GeneratedProject) void {
        for (self.diagnostics.items) |*diag| diag.deinit(self.allocator);
        self.diagnostics.deinit(self.allocator);
        for (self.paths.items) |path| self.allocator.free(path);
        self.paths.deinit(self.allocator);
        self.dir.cleanup();
        self.io_context.deinit();
    }

    fn addFile(self: *GeneratedProject, name: []const u8, content: []const u8) !void {
        try self.dir.writeFile(name, content);
        const path = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ self.dir.path(), name });
        errdefer self.allocator.free(path);
        try self.paths.append(self.allocator, path);
    }

    fn analyzeProject(self: *GeneratedProject) !void {
        try analyze(&self.io_context, self.allocator, self.paths.items, &self.diagnostics);
    }

    fn reports(self: *const GeneratedProject, decl_name: []const u8) bool {
        var quoted_buffer: [64]u8 = undefined;
        const quoted = std.fmt.bufPrint(&quoted_buffer, "'{s}'", .{decl_name}) catch unreachable;
        for (self.diagnostics.items) |diag| {
            if (std.mem.indexOf(u8, diag.message, quoted) != null) return true;
        }
        return false;
    }
};

test "project unused declarations resolve deep field-access chains" {
    // Each level of `root.a.a...` used to be tested against every file again,
    // so this project took about 24^6 steps (#152).
    const allocator = std.testing.allocator;
    var project = try GeneratedProject.init(allocator);
    defer project.deinit();

    const file_count = 24;
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(allocator);
    for (1..file_count + 1) |i| {
        content.clearRetainingCapacity();
        const previous = if (i == 1) file_count else i - 1;
        try content.appendSlice(allocator, "const root = @import(\"f1.zig\");\n");
        if (i == 1) try content.appendSlice(allocator, "pub const a = @import(\"f1.zig\");\n");
        try content.print(allocator,
            \\pub const value{d}: u32 = {d};
            \\pub fn read{d}() u32 {{
            \\    return root.a.a.a.a.a.a.value{d};
            \\}}
            \\
        , .{ i, i, i, previous });

        var name_buffer: [16]u8 = undefined;
        try project.addFile(try std.fmt.bufPrint(&name_buffer, "f{d}.zig", .{i}), content.items);
    }

    try project.analyzeProject();

    // The chain resolves to f1.zig, so only f2.zig's read of `value1` is a use.
    try std.testing.expect(!project.reports("value1"));
    try std.testing.expect(!project.reports("a"));
    try std.testing.expect(project.reports("value2"));
    try std.testing.expect(project.reports("value24"));
    try std.testing.expect(project.reports("read1"));
    try std.testing.expectEqual(@as(usize, 2 * file_count - 1), project.diagnostics.items.len);
}

test "project unused declarations resolve receivers with many same-named bindings" {
    // Every `self.helper` reference used to resolve the type of every earlier
    // `self` parameter, so this project took time cubic in `method_count` (#157).
    const allocator = std.testing.allocator;
    var project = try GeneratedProject.init(allocator);
    defer project.deinit();

    const method_count = 1500;
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(allocator);
    try content.appendSlice(allocator,
        \\const b = @import("b.zig");
        \\const Self = @This();
        \\x: u32,
        \\
    );
    for (1..method_count + 1) |i| {
        try content.print(allocator, "pub fn m{d}(self: *Self) void {{\n    self.helper();\n}}\n", .{i});
    }
    try content.appendSlice(allocator, "fn helper(self: *Self) void {\n    _ = self;\n}\n");
    try project.addFile("a.zig", content.items);
    try project.addFile("b.zig", "pub fn helper() void {}\n");

    try project.analyzeProject();

    // `self` is `*Self` of a.zig, so no `self.helper()` call reaches b.zig.
    try std.testing.expect(project.reports("helper"));
    try std.testing.expect(project.reports("m1"));
    try std.testing.expectEqual(@as(usize, method_count + 1), project.diagnostics.items.len);
}
