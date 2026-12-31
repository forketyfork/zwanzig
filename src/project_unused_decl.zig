const std = @import("std");
const compat = @import("compat.zig");
const ast_walk = @import("ast_walk.zig");
const call_resolver = @import("analysis/call_resolver.zig");
const Diagnostic = @import("diagnostic.zig").Diagnostic;
const import_resolver = @import("analysis/import_resolver.zig");
const read_failure = @import("read_failure.zig");
const Source = @import("source.zig").Source;
const Bindings = @import("bindings.zig").Bindings;
const types = @import("semantic/types.zig");
const suppression = @import("suppression.zig");

const rule_id = "unused-decl";
const FileSet = import_resolver.FileSet;
const fieldAccessName = import_resolver.fieldAccessName;
const identifierName = import_resolver.identifierName;
const importPathFromBuiltinCall = import_resolver.importPathFromBuiltinCall;
const isVarDeclTag = import_resolver.isVarDeclTag;
const normalizeIdentifier = import_resolver.normalizeIdentifier;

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

/// The files whose public declarations are the API of a package, which no analyzed
/// file has to use: the root source files that a `build.zig` names and the files
/// that they re-export.
fn collectApiFiles(
    io_context: *compat.Context,
    allocator: std.mem.Allocator,
    resolution: *Resolution,
    read_failures: *read_failure.ReadFailures,
) !FileSet {
    var roots = try FileSet.initEmpty(allocator, resolution.files.len);
    defer roots.deinit(allocator);

    for (resolution.files) |file| {
        if (!std.mem.eql(u8, std.fs.path.basename(file.path), "build.zig")) continue;
        markBuildRootSourceFiles(resolution.lookup, file.tree, file.path, &roots);
    }
    try markExternalBuildRootSourceFiles(io_context, allocator, resolution.lookup, "build.zig", &roots, read_failures);

    var api_files = try roots.clone(allocator);
    errdefer api_files.deinit(allocator);
    var root_indexes = roots.iterator(.{});
    while (root_indexes.next()) |root_index| {
        try resolution.import_targets.addReexportedFiles(root_index, &api_files);
    }
    return api_files;
}

fn markExternalBuildRootSourceFiles(
    io_context: *compat.Context,
    allocator: std.mem.Allocator,
    lookup: *const import_resolver.FileLookup,
    build_path: []const u8,
    roots: *FileSet,
    read_failures: *read_failure.ReadFailures,
) !void {
    if (lookup.findFile(build_path) != null) return;

    // Sentinel needed for std.zig.Ast.parse; free accounts for sentinel byte below.
    // zwanzig-disable-next-line: sentinel-alloc
    const content = read_failure.readSource(io_context, allocator, build_path) catch |err| switch (err) {
        error.FileNotFound => return,
        // Without the file, the public API of the package is not known.
        else => return read_failures.add(allocator, build_path, err),
    };
    defer allocator.free(content.ptr[0 .. content.len + 1]);

    var tree = try compat.parseAst(allocator, content);
    defer tree.deinit(allocator);

    markBuildRootSourceFiles(lookup, &tree, build_path, roots);
}

fn markBuildRootSourceFiles(
    lookup: *const import_resolver.FileLookup,
    tree: *const std.zig.Ast,
    build_path: []const u8,
    roots: *FileSet,
) void {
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
            if (lookup.resolveImport(build_path, root_path)) |root_index| roots.set(root_index);
            break;
        }
    }
}

/// A file that cannot be read is added to `read_failures` and is not a part of the project: a
/// use in it is not seen.
pub fn analyze(
    io_context: *compat.Context,
    allocator: std.mem.Allocator,
    file_paths: []const []const u8,
    diagnostics: *std.ArrayList(Diagnostic),
    read_failures: *read_failure.ReadFailures,
) !void {
    if (file_paths.len < 2) return;

    const current_dir = try compat.currentPathAlloc(io_context, allocator);
    defer allocator.free(current_dir);
    const unique_paths = try import_resolver.uniquePaths(allocator, current_dir, file_paths);
    defer allocator.free(unique_paths);

    var read_paths: std.ArrayList([]const u8) = .empty;
    defer read_paths.deinit(allocator);
    var files: std.ArrayList(FileInfo) = .empty;
    defer {
        for (files.items) |*file| file.deinit(allocator);
        files.deinit(allocator);
    }

    for (unique_paths) |path| {
        // Sentinel needed for std.zig.Ast.parse; free accounts for sentinel byte below.
        // zwanzig-disable-next-line: sentinel-alloc
        const content = read_failure.readSource(io_context, allocator, path) catch |err| {
            try read_failures.add(allocator, path, err);
            continue;
        };
        errdefer allocator.free(content.ptr[0 .. content.len + 1]);

        var tree = try compat.parseAst(allocator, content);
        errdefer tree.deinit(allocator);

        var suppressions = try suppression.parseSuppressions(allocator, content);
        errdefer suppressions.deinit();

        try read_paths.append(allocator, path);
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

    var lookup = try import_resolver.FileLookup.init(allocator, current_dir, read_paths.items);
    defer lookup.deinit();

    var resolution = try Resolution.init(allocator, resolver_files, &lookup);
    defer resolution.deinit();

    var api_files = try collectApiFiles(io_context, allocator, &resolution, read_failures);
    defer api_files.deinit(allocator);

    var decls: std.ArrayList(DeclInfo) = .empty;
    defer {
        for (decls.items) |*decl| decl.deinit(allocator);
        decls.deinit(allocator);
    }

    for (files.items, 0..) |*file, file_index| {
        if (api_files.isSet(file_index) or !parses(&file.tree)) continue;
        try collectPublicRootDecls(allocator, &file.tree, file.path, file_index, &decls);
    }

    const used = try collectProjectUsedDecls(allocator, files.items, &resolution, decls.items);
    defer allocator.free(used);

    // The declarations are ordered by file, so that each file needs one line map.
    var first: usize = 0;
    while (first < decls.items.len) {
        const file_index = decls.items[first].file_index;
        var end = first;
        while (end < decls.items.len and decls.items[end].file_index == file_index) end += 1;
        try reportUnusedDecls(allocator, &files.items[file_index], decls.items[first..end], used[first..end], diagnostics);
        first = end;
    }
}

/// Reports the unused ones of the declarations of one file.
fn reportUnusedDecls(
    allocator: std.mem.Allocator,
    file: *const FileInfo,
    decls: []const DeclInfo,
    used: []const bool,
    diagnostics: *std.ArrayList(Diagnostic),
) !void {
    var source = Source.init(allocator, file.path, file.content);
    defer source.deinit();

    for (decls, used) |decl, is_used| {
        if (is_used) continue;
        const range = try source.byteRangeToSourceRange(decl.byte_offset, decl.byte_offset + decl.name.len);

        if (file.suppressions.isSuppressed(range.start.line, rule_id)) continue;

        const message = try std.fmt.allocPrint(
            allocator,
            "{s} '{s}' is never used by another analyzed file",
            .{ decl.kind.description(), decl.name },
        );
        defer allocator.free(message);

        var diag = try Diagnostic.init(allocator, file.path, rule_id, .warning, message, range);
        errdefer diag.deinit(allocator);
        try diagnostics.append(allocator, diag);
    }
}

/// Memoized cross-file resolution, shared by every reference of one pass.
const Resolution = struct {
    files: []const import_resolver.File,
    lookup: *const import_resolver.FileLookup,
    import_targets: import_resolver.ImportTargets,
    type_cache: call_resolver.ProjectTypeCache,

    const Error = std.mem.Allocator.Error;

    fn init(
        allocator: std.mem.Allocator,
        files: []const import_resolver.File,
        lookup: *const import_resolver.FileLookup,
    ) Error!Resolution {
        var import_targets = try import_resolver.ImportTargets.init(allocator, files, lookup);
        errdefer import_targets.deinit();
        var type_cache = try call_resolver.ProjectTypeCache.init(allocator, files.len);
        errdefer type_cache.deinit();

        return .{
            .files = files,
            .lookup = lookup,
            .import_targets = import_targets,
            .type_cache = type_cache,
        };
    }

    fn deinit(self: *Resolution) void {
        self.type_cache.deinit();
        self.import_targets.deinit();
    }
};

/// The candidate declarations by file and name, so that a reference finds the
/// declarations it may name without looking at the others.
const DeclTable = struct {
    allocator: std.mem.Allocator,
    decls: []const DeclInfo,
    name_ids: std.StringHashMapUnmanaged(u32) = .empty,
    /// The first declaration of each file and name that has one; see `key`.
    first: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// For each declaration, the next one with the same file and name, or `none`.
    next: []u32 = &.{},
    /// The declarations of file `i` are `file_starts[i]..file_starts[i + 1]`.
    file_starts: []u32 = &.{},

    const Error = std.mem.Allocator.Error;
    const none = std.math.maxInt(u32);

    /// `decls` must be ordered by file and outlive the table.
    fn init(allocator: std.mem.Allocator, decls: []const DeclInfo, file_count: usize) Error!DeclTable {
        var self: DeclTable = .{ .allocator = allocator, .decls = decls };
        errdefer self.deinit();

        self.next = try allocator.alloc(u32, decls.len);
        @memset(self.next, none);
        self.file_starts = try allocator.alloc(u32, file_count + 1);

        var file_index: usize = 0;
        self.file_starts[0] = 0;
        for (decls, 0..) |decl, index| {
            const decl_index: u32 = @intCast(index);
            std.debug.assert(decl.file_index >= file_index and decl.file_index < file_count);
            while (file_index < decl.file_index) {
                file_index += 1;
                self.file_starts[file_index] = decl_index;
            }

            const name = try self.name_ids.getOrPut(allocator, decl.normalized_name);
            if (!name.found_existing) name.value_ptr.* = self.name_ids.count() - 1;

            const head = try self.first.getOrPut(allocator, key(decl.file_index, name.value_ptr.*));
            if (head.found_existing) self.next[decl_index] = head.value_ptr.*;
            head.value_ptr.* = decl_index;
        }
        while (file_index < file_count) {
            file_index += 1;
            self.file_starts[file_index] = @intCast(decls.len);
        }
        return self;
    }

    fn deinit(self: *DeclTable) void {
        self.allocator.free(self.file_starts);
        self.allocator.free(self.next);
        self.first.deinit(self.allocator);
        self.name_ids.deinit(self.allocator);
    }

    fn key(file_index: usize, name_id: u32) u64 {
        return (@as(u64, file_index) << 32) | name_id;
    }

    /// Null when no candidate declaration has the name.
    fn nameId(self: *const DeclTable, normalized_name: []const u8) ?u32 {
        return self.name_ids.get(normalized_name);
    }

    /// The first declaration of the file with the name, or `none`; `next` has the others.
    fn firstNamed(self: *const DeclTable, file_index: usize, name_id: u32) u32 {
        return self.first.get(key(file_index, name_id)) orelse none;
    }

    fn fileHasDecls(self: *const DeclTable, file_index: usize) bool {
        return self.file_starts[file_index] != self.file_starts[file_index + 1];
    }
};

/// The declarations that a reference names. A declaration that becomes used
/// waits in `pending` until its public surface is scanned.
const UsedDecls = struct {
    allocator: std.mem.Allocator,
    table: *const DeclTable,
    used: []bool,
    pending: std.ArrayList(u32) = .empty,

    const Error = std.mem.Allocator.Error;

    fn markNamed(self: *UsedDecls, file_index: usize, name_id: u32) Error!void {
        var decl_index = self.table.firstNamed(file_index, name_id);
        while (decl_index != DeclTable.none) : (decl_index = self.table.next[decl_index]) {
            try self.markDecl(decl_index);
        }
    }

    fn markDecl(self: *UsedDecls, decl_index: u32) Error!void {
        if (self.used[decl_index]) return;
        self.used[decl_index] = true;
        try self.pending.append(self.allocator, decl_index);
    }
};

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

fn parses(tree: *const std.zig.Ast) bool {
    return tree.errors.len == 0;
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
    var table = try DeclTable.init(allocator, decls, files.len);
    defer table.deinit();

    const used = try allocator.alloc(bool, decls.len);
    errdefer allocator.free(used);
    @memset(used, false);

    var marks = UsedDecls{ .allocator = allocator, .table = &table, .used = used };
    defer marks.pending.deinit(allocator);

    var references = ReferenceScanner{
        .allocator = allocator,
        .resolution = resolution,
        .table = &table,
        .marks = &marks,
        .has_std = resolution.lookup.resolveImport("", "std") != null,
    };
    defer references.deinit();
    for (files, 0..) |*file, file_index| {
        if (parses(&file.tree)) try references.scanFile(file_index) else try references.scanWords(file.content);
    }
    try references.markNamesOfUnknownReferences();

    // The public surface of a used declaration uses the declarations it names.
    while (marks.pending.pop()) |decl_index| {
        const decl = decls[decl_index];
        var surface = PublicSurfaceScanner{
            .tree = &files[decl.file_index].tree,
            .marks = &marks,
            .file_index = decl.file_index,
        };
        try surface.scanDecl(decl.node_index);
    }

    return used;
}

/// Marks the declarations that the code of a file references. It reads each
/// file once and looks up the declarations by the names the file mentions, so
/// its work does not grow with the number of declarations or of other files.
///
/// A reference is one of:
/// - an identifier, for the declarations of its own file;
/// - a field access `receiver.name`, for the files that the receiver may import
///   and for the file whose root struct is the type of the receiver;
/// - a typed declaration whose initializer calls a method on the result
///   location type, such as `const list: List = .init(gpa);`.
///
/// When the receiver or the result location is not known, as for `anytype`, the reference
/// counts for every declaration with the name: a report that leads the reader to delete a used
/// declaration costs more than a missed one.
const ReferenceScanner = struct {
    allocator: std.mem.Allocator,
    resolution: *Resolution,
    table: *const DeclTable,
    marks: *UsedDecls,
    /// True when the run analyzes the standard library itself.
    has_std: bool,
    /// The candidate names in references that may mean any file.
    names_of_unknown_references: std.AutoHashMapUnmanaged(u32, void) = .empty,

    const Error = std.mem.Allocator.Error;

    fn deinit(self: *ReferenceScanner) void {
        self.names_of_unknown_references.deinit(self.allocator);
    }

    fn scanFile(self: *ReferenceScanner, file_index: usize) Error!void {
        const tree = self.resolution.files[file_index].tree;
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);
        const main_tokens = tree.nodes.items(.main_token);

        const resolver = call_resolver.ProjectTypeResolver{
            .files = self.resolution.files,
            .lookup = self.resolution.lookup,
            .file_index = file_index,
            .cache = &self.resolution.type_cache,
        };

        const has_decls = self.table.fileHasDecls(file_index);

        var bindings = try Bindings.init(self.allocator, tree);
        defer bindings.deinit();
        var file = try types.File.init(self.allocator, tree, &bindings, null);
        defer file.deinit(self.allocator);

        for (tags, 0..) |tag, node_index| {
            switch (tag) {
                .identifier => {
                    if (!has_decls) continue;
                    const name = normalizeIdentifier(tree.tokenSlice(main_tokens[node_index]));
                    const name_id = self.table.nameId(name) orelse continue;
                    try self.marks.markNamed(file_index, name_id);
                },
                .field_access => {
                    const name = normalizeIdentifier(tree.tokenSlice(datas[node_index].node_and_token[1]));
                    const name_id = self.table.nameId(name) orelse continue;
                    const receiver = @intFromEnum(datas[node_index].node_and_token[0]);

                    var is_known = false;
                    for (try self.resolution.import_targets.nodeTargets(file_index, receiver)) |target_index| {
                        if (target_index != file_index) try self.marks.markNamed(target_index, name_id);
                        if (types.containerHasMember(self.resolution.files[target_index].tree, 0, name)) is_known = true;
                    }
                    if (try resolver.resolveExprType(receiver)) |receiver_type| {
                        try self.marks.markNamed(receiver_type.file_index, name_id);
                        // The resolver does not consider scopes, so its answer can be the type of
                        // another value with the same name. Such a type has no such member.
                        if (resolver.containerNode(receiver_type)) |container_node| {
                            if (types.containerHasMember(self.resolution.files[receiver_type.file_index].tree, container_node, name)) is_known = true;
                        }
                    }
                    if (is_known or self.isMemberKnownInFile(file.expr(receiver), name)) continue;
                    try self.names_of_unknown_references.put(self.allocator, name_id, {});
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
                    const name_id = self.table.nameId(method_name) orelse continue;
                    if (try resolver.resultTypeFile(full)) |type_file_index| {
                        try self.marks.markNamed(type_file_index, name_id);
                        continue;
                    }
                    const result_type = file.expr(@intFromEnum(full.ast.type_node.unwrap() orelse continue)).payloadType();
                    if (self.isMemberKnownInFile(result_type, method_name)) continue;
                    try self.names_of_unknown_references.put(self.allocator, name_id, {});
                },
                else => {},
            }
        }
    }

    /// True when `name` is not a declaration of another file, judged from the file of the
    /// receiver alone: the member of a container that the file declares, of the standard
    /// library, or of a slice or an array.
    fn isMemberKnownInFile(self: *const ReferenceScanner, receiver: types.Expr, name: []const u8) bool {
        const declared = if (receiver.declaredType()) |receiver_type| receiver_type.pointeeOrSelf() else receiver;
        if (declared.container()) |container| return container.hasMember(name);
        if (!self.has_std and receiver.isFromStd()) return true;
        return declared.node != receiver.node and switch (declared.shape()) {
            .slice, .pointer_free => true,
            .pointer, .other => declared.isArrayType(),
        };
    }

    /// The syntax tree of a file that does not parse lacks parts of the file, so its
    /// references are not known. Every word in it may be a use. The tokens do not have every
    /// word: an invalid token, such as a string without its end, takes the rest of the line.
    fn scanWords(self: *ReferenceScanner, source: []const u8) Error!void {
        var words = std.mem.tokenizeAny(u8, source, not_in_words);
        while (words.next()) |word| {
            const name_id = self.table.nameId(word) orelse continue;
            try self.names_of_unknown_references.put(self.allocator, name_id, {});
        }
    }

    const not_in_words = blk: {
        var bytes: []const u8 = "";
        for (0..128) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '_') bytes = bytes ++ .{byte};
        }
        break :blk bytes;
    };

    fn markNamesOfUnknownReferences(self: *ReferenceScanner) Error!void {
        if (self.names_of_unknown_references.count() == 0) return;
        for (self.table.decls, 0..) |decl, decl_index| {
            const name_id = self.table.nameId(decl.normalized_name) orelse unreachable;
            if (self.names_of_unknown_references.contains(name_id)) try self.marks.markDecl(@intCast(decl_index));
        }
    }
};

const PublicSurfaceScanner = struct {
    tree: *const std.zig.Ast,
    marks: *UsedDecls,
    file_index: usize,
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
        const name_id = self.marks.table.nameId(normalizeIdentifier(tree.tokenSlice(main_tokens[node]))) orelse return;
        try self.marks.markNamed(self.file_index, name_id);
    }
};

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
    read_failures: read_failure.ReadFailures = .{},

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
        self.read_failures.deinit(self.allocator);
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
        try analyze(&self.io_context, self.allocator, self.paths.items, &self.diagnostics, &self.read_failures);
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
        try content.appendSlice(allocator, "const root = @import(\"f1.zig\");\n");
        if (i == 1) try content.appendSlice(allocator, "pub const a = @import(\"f1.zig\");\n");
        try content.print(allocator,
            \\pub const value{d}: u32 = {d};
            \\pub fn read{d}() u32 {{
            \\    return root.a.a.a.a.a.a.value1;
            \\}}
            \\
        , .{ i, i, i });

        var name_buffer: [16]u8 = undefined;
        try project.addFile(try std.fmt.bufPrint(&name_buffer, "f{d}.zig", .{i}), content.items);
    }

    try project.analyzeProject();

    // The chain resolves to f1.zig, so no other file has a use.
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

fn testDecl(file_index: usize, name: []const u8) DeclInfo {
    return .{
        .file_index = file_index,
        .node_index = 0,
        .name = name,
        .normalized_name = name,
        .byte_offset = 0,
        .kind = .constant,
    };
}

test "declaration table finds declarations by file and name" {
    const allocator = std.testing.allocator;
    // Files 0, 2 and 5 have no declarations; file 1 declares `init` twice.
    const decls = [_]DeclInfo{
        testDecl(1, "init"),
        testDecl(1, "deinit"),
        testDecl(1, "init"),
        testDecl(3, "init"),
        testDecl(4, "run"),
    };
    var table = try DeclTable.init(allocator, &decls, 6);
    defer table.deinit();

    const init_id = table.nameId("init") orelse return error.TestUnexpectedResult;
    const run_id = table.nameId("run") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?u32, null), table.nameId("missing"));

    var found: [decls.len]bool = @splat(false);
    var decl_index = table.firstNamed(1, init_id);
    while (decl_index != DeclTable.none) : (decl_index = table.next[decl_index]) found[decl_index] = true;
    try std.testing.expectEqualSlices(bool, &.{ true, false, true, false, false }, &found);

    try std.testing.expectEqual(@as(u32, 3), table.firstNamed(3, init_id));
    try std.testing.expectEqual(DeclTable.none, table.next[3]);
    try std.testing.expectEqual(DeclTable.none, table.firstNamed(4, init_id));
    try std.testing.expectEqual(DeclTable.none, table.firstNamed(0, run_id));
    try std.testing.expectEqual(DeclTable.none, table.firstNamed(5, run_id));

    try std.testing.expectEqualSlices(u32, &.{ 0, 0, 3, 3, 4, 5, 5 }, table.file_starts);
    for ([_]bool{ false, true, false, true, true, false }, 0..) |has_decls, file_index| {
        try std.testing.expectEqual(has_decls, table.fileHasDecls(file_index));
    }
}

test "declaration table of no declarations" {
    var table = try DeclTable.init(std.testing.allocator, &.{}, 2);
    defer table.deinit();
    try std.testing.expectEqual(@as(?u32, null), table.nameId("init"));
    try std.testing.expect(!table.fileHasDecls(0));
    try std.testing.expect(!table.fileHasDecls(1));
}

test "project unused declarations tell apart files with the same declaration names" {
    // Every file declares the same names, so each reference must reach only the
    // declarations of the file that its receiver names.
    const allocator = std.testing.allocator;
    var project = try GeneratedProject.init(allocator);
    defer project.deinit();

    try project.addFile("a.zig",
        \\pub fn byImport() void {}
        \\pub fn byReceiverType() void {}
        \\pub fn byResultType() @This() {
        \\    return .{};
        \\}
        \\pub fn byOwnFile() void {}
        \\pub fn bySurface() void {}
        \\pub const Surface = struct {
        \\    pub const reached = bySurface;
        \\};
        \\pub fn unused() void {}
        \\fn local() void {
        \\    byOwnFile();
        \\}
        \\
    );
    try project.addFile("b.zig",
        \\pub fn byImport() void {}
        \\pub fn byReceiverType() void {}
        \\pub fn byResultType() void {}
        \\pub fn byOwnFile() void {}
        \\pub fn bySurface() void {}
        \\pub const Surface = struct {};
        \\pub fn unused() void {}
        \\
    );
    try project.addFile("main.zig",
        \\const a = @import("a.zig");
        \\const A = @import("a.zig");
        \\fn run(value: *A) void {
        \\    a.byImport();
        \\    value.byReceiverType();
        \\    const made: A = .byResultType();
        \\    _ = made;
        \\    _ = a.Surface;
        \\}
        \\
    );

    try project.analyzeProject();

    var reported_in_a: usize = 0;
    var reported_in_b: usize = 0;
    for (project.diagnostics.items) |diag| {
        if (std.mem.endsWith(u8, diag.file_path, "a.zig")) reported_in_a += 1;
        if (std.mem.endsWith(u8, diag.file_path, "b.zig")) reported_in_b += 1;
    }
    // Only `unused` of a.zig; everything of b.zig, which no file imports.
    try std.testing.expectEqual(@as(usize, 1), reported_in_a);
    try std.testing.expectEqual(@as(usize, 7), reported_in_b);
    try std.testing.expectEqual(@as(usize, 8), project.diagnostics.items.len);
}

test "project unused declarations analyze a file once when two paths name it" {
    const allocator = std.testing.allocator;
    var project = try GeneratedProject.init(allocator);
    defer project.deinit();

    try project.addFile("a.zig", "pub fn unused() void {}\n");
    try project.addFile("b.zig", "pub fn alsoUnused() void {}\n");
    const again = try std.fmt.allocPrint(allocator, "{s}/./a.zig", .{project.dir.path()});
    {
        errdefer allocator.free(again);
        try project.paths.append(allocator, again);
    }

    try project.analyzeProject();

    try std.testing.expect(project.reports("unused"));
    try std.testing.expect(project.reports("alsoUnused"));
    try std.testing.expectEqual(@as(usize, 2), project.diagnostics.items.len);
}

test "project unused declarations end on usingnamespace imports that form a cycle" {
    // No supported Zig release parses `usingnamespace`, so these files may use every name in them.
    const allocator = std.testing.allocator;
    var project = try GeneratedProject.init(allocator);
    defer project.deinit();

    try project.addFile("a.zig",
        \\pub const d = @import("d.zig");
        \\pub usingnamespace @import("b.zig");
        \\
    );
    try project.addFile("b.zig", "pub usingnamespace @import(\"a.zig\");\n");
    try project.addFile("c.zig",
        \\pub fn read() u32 {
        \\    return value;
        \\}
        \\usingnamespace @import("a.zig");
        \\
    );
    try project.addFile("d.zig", "pub const value: u32 = 1;\npub const other: u32 = 2;\n");
    try project.addFile("e.zig", "pub const unrelated: u32 = 3;\n");

    try project.analyzeProject();

    try std.testing.expect(!project.reports("value"));
    try std.testing.expect(project.reports("other"));
    try std.testing.expect(project.reports("unrelated"));
    try std.testing.expectEqual(@as(usize, 2), project.diagnostics.items.len);
}

test "project unused declarations go on without a file that cannot be read" {
    const allocator = std.testing.allocator;
    var project = try GeneratedProject.init(allocator);
    defer project.deinit();

    try project.addFile("a.zig", "pub fn unused() void {}\n");
    const missing = try std.fmt.allocPrint(allocator, "{s}/missing.zig", .{project.dir.path()});
    {
        errdefer allocator.free(missing);
        try project.paths.append(allocator, missing);
    }
    // The imports of a file after the missing one still resolve to the right files.
    try project.addFile("b.zig", "const c = @import(\"c.zig\");\nfn read() void {\n    c.used();\n}\n");
    try project.addFile("c.zig", "pub fn used() void {}\n");
    try project.analyzeProject();

    try std.testing.expectEqual(@as(usize, 1), project.read_failures.count());
    try std.testing.expectEqualStrings(missing, project.read_failures.sorted()[0].path);
    try std.testing.expect(project.reports("unused"));
    try std.testing.expect(!project.reports("used"));
}

test "project unused declarations: a file that does not parse may use every name in it" {
    const allocator = std.testing.allocator;
    var project = try GeneratedProject.init(allocator);
    defer project.deinit();

    // The parser drops the statement with the only use of `used` and the public declaration.
    try project.addFile("newer.zig",
        \\const lib = @import("lib.zig");
        \\pub fn size() u32 {
        \\    const s: newer struct { n: u32 } = .{ .n = lib.used() };
        \\    print("no end, lib.usedAfterInvalidToken());
        \\    return s.n;
        \\}
        \\
    );
    try project.addFile("lib.zig",
        \\pub const Result = u32;
        \\pub fn usedAfterInvalidToken() void {}
        \\pub fn used() Result {
        \\    return 1;
        \\}
        \\pub fn unused() void {}
        \\
    );
    try project.analyzeProject();

    try std.testing.expect(project.reports("unused"));
    try std.testing.expectEqual(@as(usize, 1), project.diagnostics.items.len);
}

/// Analyzes the files, which must end, and checks which declarations are reported.
fn expectReportsOf(files: []const [2][]const u8, reported: []const []const u8, used: []const []const u8) !void {
    var project = try GeneratedProject.init(std.testing.allocator);
    defer project.deinit();
    for (files) |file| try project.addFile(file[0], file[1]);
    try project.analyzeProject();
    for (reported) |name| {
        errdefer std.debug.print("'{s}' is not reported\n", .{name});
        try std.testing.expect(project.reports(name));
    }
    for (used) |name| {
        errdefer std.debug.print("'{s}' is reported\n", .{name});
        try std.testing.expect(!project.reports(name));
    }
}

test "project unused declarations: a type that depends on itself is unknown" {
    const read_value = "pub fn read() void {\n    _ = a.value;\n}\n";
    const cycles = [_][]const u8{
        "const a: a.T = undefined;\n" ++ read_value,
        "const a: *a = undefined;\n" ++ read_value,
        "const a: b = undefined;\nconst b: a = undefined;\n" ++ read_value,
        "const a: b.T = undefined;\nconst b: a.T = undefined;\n" ++ read_value,
        "const a: b.T = undefined;\nconst b: c.T = undefined;\nconst c: a.T = undefined;\n" ++ read_value,
        "pub fn read(a: a) void {\n    _ = a.value;\n}\n",
        "const S = struct { p: S.p };\npub fn read(s: S) void {\n    _ = s.p.value;\n}\n",
        "const Self = @This();\np: Self.q,\nq: Self.p,\npub fn read(self: Self) void {\n    _ = self.p.value;\n}\n",
    };
    for (cycles) |cycle| {
        errdefer std.debug.print("in the file:\n{s}\n", .{cycle});
        try expectReportsOf(&.{
            .{ "x.zig", cycle },
            .{ "y.zig", "pub const value = 1;\n" },
        }, &.{"read"}, &.{"value"});
    }
}

test "project unused declarations: a type that depends on itself through other files is unknown" {
    try expectReportsOf(&.{
        .{ "x.zig", "const y = @import(\"y.zig\");\nt: y.t,\npub fn read(s: y) void {\n    _ = s.t.value;\n    _ = y.used;\n}\n" },
        .{ "y.zig", "const z = @import(\"z.zig\");\npub const value = 1;\npub const used = 2;\nt: z.t,\n" },
        .{ "z.zig", "const x = @import(\"x.zig\");\nt: x.t,\n" },
    }, &.{"read"}, &.{ "used", "value" });
}

test "project unused declarations: a chain of declarations as long as the file ends" {
    const allocator = std.testing.allocator;
    const link_count = 20_000;
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(allocator);
    for (0..link_count) |i| try content.print(allocator, "const a{d}: a{d}.T = undefined;\n", .{ i, i + 1 });
    try content.print(allocator, "const a{d} = @import(\"y.zig\");\npub fn read() void {{\n    _ = a0.value;\n    _ = a{d}.used;\n}}\n", .{ link_count, link_count });

    try expectReportsOf(&.{
        .{ "x.zig", content.items },
        .{ "y.zig", "pub const value = 1;\npub const used = 2;\n" },
    }, &.{"read"}, &.{ "used", "value" });
}

test "project unused declarations follow an alias of a re-exported file" {
    try expectReportsOf(&.{
        .{
            "main.zig",
            \\const os = @import("os.zig");
            \\const windows = os.windows;
            \\const again = windows;
            \\const api = @import("root.zig").os.maybe;
            \\fn run(window: again.Window) void {
            \\    _ = windows.throughAlias;
            \\    _ = again.throughAliasOfAlias;
            \\    _ = api.throughCondition;
            \\    window.throughType();
            \\}
            \\
        },
        .{ "root.zig", "pub const os = @import(\"os.zig\");\n" },
        .{ "os.zig", "pub const windows = @import(\"windows.zig\");\npub const maybe = if (enabled) @import(\"capi.zig\") else void;\n" },
        .{
            "windows.zig",
            \\pub const Window = @import("Window.zig");
            \\pub const throughAlias = 1;
            \\pub const throughAliasOfAlias = 2;
            \\pub const notUsed = 3;
            \\
        },
        .{ "capi.zig", "pub const throughCondition = 1;\npub const notUsedInApi = 2;\n" },
        .{ "Window.zig", "x: u32,\npub fn throughType(_: @This()) void {}\npub fn notUsedInType(_: @This()) void {}\n" },
    }, &.{ "notUsed", "notUsedInApi", "notUsedInType" }, &.{ "throughAlias", "throughAliasOfAlias", "throughCondition", "throughType" });
}

test "project unused declarations: an access through an unknown receiver may mean any file" {
    try expectReportsOf(&.{
        .{
            "main.zig",
            \\const std = @import("std");
            \\fn Renderer(comptime Api: type) type {
            \\    return struct {
            \\        api: Api,
            \\        fn draw(self: *@This()) void {
            \\            self.api.genericField();
            \\        }
            \\    };
            \\}
            \\fn step(comptime tables: type, api: anytype) void {
            \\    _ = tables.typeParameter;
            \\    api.anytypeParameter();
            \\    const made: @TypeOf(api) = .resultLocation(1);
            \\    _ = made;
            \\}
            \\const Local = struct {
            \\    fn ofLocalType(_: Local) void {}
            \\};
            \\fn known(local: Local, text: []const u8, list: *std.ArrayList(u8)) void {
            \\    local.ofLocalType();
            \\    _ = text.len;
            \\    std.mem.ofStdNamespace();
            \\    list.ofStdType();
            \\    var other = std.ArrayList(u8).init(1);
            \\    other.ofStdValue();
            \\}
            \\
        },
        .{
            "Gl.zig",
            \\pub fn genericField() void {}
            \\pub fn anytypeParameter() void {}
            \\pub fn resultLocation() void {}
            \\pub const typeParameter = 1;
            \\pub fn ofLocalType() void {}
            \\pub const len = 1;
            \\pub fn ofStdNamespace() void {}
            \\pub fn ofStdType() void {}
            \\pub fn ofStdValue() void {}
            \\
        },
    }, &.{ "ofLocalType", "len", "ofStdNamespace", "ofStdType", "ofStdValue" }, &.{ "genericField", "anytypeParameter", "resultLocation", "typeParameter" });
}

test "project unused declarations: the use at the end of a very long chain of calls counts" {
    const allocator = std.testing.allocator;
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(allocator);
    try content.appendSlice(allocator, "const Q = @import(\"q.zig\");\nfn run() void {\n    const q0 = Q{};\n");
    for (0..600) |i| try content.print(allocator, "    const q{d} = q{d}.next(q{d});\n", .{ i + 1, i, i });
    try content.appendSlice(allocator, "    q600.atTheEnd();\n}\n");
    try expectReportsOf(&.{
        .{ "main.zig", content.items },
        .{ "q.zig", "const Q = @This();\nx: u32 = 0,\npub fn next(q: Q, _: Q) Q {\n    return q;\n}\npub fn atTheEnd(_: Q) void {}\npub fn notUsed(_: Q) void {}\n" },
    }, &.{"notUsed"}, &.{ "next", "atTheEnd" });
}

test "project unused declarations: a build.zig that cannot be read is listed" {
    const allocator = std.testing.allocator;
    var project = try GeneratedProject.init(allocator);
    defer project.deinit();
    try project.addFile("a.zig", "pub fn f() void {}\n");

    var lookup = try import_resolver.FileLookup.init(allocator, "/", project.paths.items);
    defer lookup.deinit();
    var roots = try FileSet.initEmpty(allocator, 1);
    defer roots.deinit(allocator);

    // A directory cannot be read as a file.
    try markExternalBuildRootSourceFiles(&project.io_context, allocator, &lookup, project.dir.path(), &roots, &project.read_failures);
    try std.testing.expectEqual(@as(usize, 1), project.read_failures.count());

    try markExternalBuildRootSourceFiles(&project.io_context, allocator, &lookup, "no-such-directory/build.zig", &roots, &project.read_failures);
    try std.testing.expectEqual(@as(usize, 1), project.read_failures.count());
}

test "project unused declarations: the imports of a package root that does not parse are public" {
    const allocator = std.testing.allocator;
    var project = try GeneratedProject.init(allocator);
    defer project.deinit();

    try project.addFile("build.zig", "pub fn build(b: *B) void {\n    _ = b.addModule(\"m\", .{ .root_source_file = b.path(\"root.zig\") });\n}\n");
    // The parser stops at the first line.
    try project.addFile("root.zig", "}\npub const lib = @import(\"lib.zig\");\n");
    try project.addFile("lib.zig", "pub fn api() void {}\n");
    try project.addFile("other.zig", "pub fn unused() void {}\n");
    try project.analyzeProject();

    try std.testing.expect(!project.reports("api"));
    try std.testing.expect(project.reports("unused"));
    try std.testing.expectEqual(@as(usize, 1), project.diagnostics.items.len);
}
