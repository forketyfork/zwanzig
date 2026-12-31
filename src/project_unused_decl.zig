const std = @import("std");
const compat = @import("compat.zig");
const ast_walk = @import("ast_walk.zig");
const call_resolver = @import("analysis/call_resolver.zig");
const Diagnostic = @import("diagnostic.zig").Diagnostic;
const import_resolver = @import("analysis/import_resolver.zig");
const read_failure = @import("read_failure.zig");
const Source = @import("source.zig").Source;
const members = @import("semantic/members.zig");
const Project = @import("semantic/project.zig").Project;
const types = @import("semantic/types.zig");
const suppression = @import("suppression.zig");
const syntax = @import("syntax.zig");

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

/// An analyzed file, at its index in the project.
const PassFile = union(enum) {
    /// Another path of the run names the same file, or the file cannot be read.
    left_out,
    parsed: *const types.File,
    unparsed: Unparsed,

    const Unparsed = struct {
        content: [:0]const u8,
        /// Has the tokens of the file and no nodes.
        tree: std.zig.Ast,
    };

    fn deinit(self: *PassFile, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .left_out, .parsed => {},
            .unparsed => |*unparsed| {
                unparsed.tree.deinit(allocator);
                allocator.free(unparsed.content);
            },
        }
    }

    fn anyTree(self: *const PassFile) ?*const std.zig.Ast {
        return switch (self.*) {
            .left_out => null,
            .parsed => |file| file.tree,
            .unparsed => |*unparsed| &unparsed.tree,
        };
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
    allocator: std.mem.Allocator,
    project: *Project,
    files: []const PassFile,
    read_failures: *read_failure.ReadFailures,
) !FileSet {
    var roots = try FileSet.initEmpty(allocator, files.len);
    defer roots.deinit(allocator);

    for (files, project.paths) |*file, path| {
        if (!std.mem.eql(u8, std.fs.path.basename(path), "build.zig")) continue;
        markBuildRootSourceFiles(&project.lookup, file.anyTree() orelse continue, path, &roots);
    }
    try markExternalBuildRootSourceFiles(project.io_context, allocator, &project.lookup, "build.zig", &roots, read_failures);

    var api_files = try roots.clone(allocator);
    errdefer api_files.deinit(allocator);
    var root_indexes = roots.iterator(.{});
    while (root_indexes.next()) |root_index| {
        switch (files[root_index]) {
            .left_out => {},
            .parsed => |file| try addReexportedFiles(allocator, &project.lookup, project.paths[root_index], file, file.tree.rootDecls(), &api_files),
            // The tree lacks declarations, so every import may be public.
            .unparsed => |*unparsed| addImportedFiles(
                &project.lookup,
                project.paths[root_index],
                &unparsed.tree,
                0,
                @intCast(unparsed.tree.tokens.len - 1),
                &api_files,
            ),
        }
    }
    return api_files;
}

/// Adds the files that the `pub` variables among `decls`, of a container of the file, name.
fn addReexportedFiles(
    allocator: std.mem.Allocator,
    lookup: *const import_resolver.FileLookup,
    path: []const u8,
    file: *const types.File,
    decls: []const std.zig.Ast.Node.Index,
    reached: *FileSet,
) std.mem.Allocator.Error!void {
    const tree = file.tree;
    for (decls) |decl| {
        const full = tree.fullVarDecl(decl) orelse continue;
        if (!isPubToken(tree, full.visib_token)) continue;
        const init_node = full.ast.init_node.unwrap() orelse continue;

        var buffer: [2]std.zig.Ast.Node.Index = undefined;
        if (tree.fullContainerDecl(&buffer, init_node)) |container| {
            try addReexportedFiles(allocator, lookup, path, file, container.ast.members, reached);
            continue;
        }

        // Every file that the variable can name is public, also when others are not known.
        var receivers: members.Receivers = .{ .allocator = allocator };
        defer receivers.deinit();
        _ = try receivers.addType(file.expr(@intFromEnum(init_node)));
        for (receivers.containers.items) |container| {
            if (container.node == 0) reached.set(fileIndex(container.file));
        }
        // So is one that is an element, an argument or the value of a block.
        addImportedFiles(lookup, path, tree, tree.firstToken(init_node), tree.lastToken(init_node), reached);
    }
}

/// Adds every file that the tokens from `first` to `last` import.
fn addImportedFiles(
    lookup: *const import_resolver.FileLookup,
    path: []const u8,
    tree: *const std.zig.Ast,
    first: std.zig.Ast.TokenIndex,
    last: std.zig.Ast.TokenIndex,
    reached: *FileSet,
) void {
    for (first..last + 1) |i| {
        const token: std.zig.Ast.TokenIndex = @intCast(i);
        if (tree.tokenTag(token) != .builtin or !std.mem.eql(u8, tree.tokenSlice(token), "@import")) continue;
        const import_path = import_resolver.importPathFromBuiltinToken(tree, token) orelse continue;
        for (lookup.importTargets(path, import_path)) |targets| {
            for (targets) |target| reached.set(target);
        }
    }
}

/// Every file of the pass is a part of a project.
fn fileIndex(file: *const types.File) usize {
    // zwanzig-disable-next-line: optional-unwrap
    return file.location.?.index;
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

    var tree = (try syntax.parse(allocator, content)).tree;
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
/// use in it is not seen. No other thread may use the project.
pub fn analyze(
    allocator: std.mem.Allocator,
    project: *Project,
    diagnostics: *std.ArrayList(Diagnostic),
    read_failures: *read_failure.ReadFailures,
) !void {
    const files = try allocator.alloc(PassFile, project.paths.len);
    defer allocator.free(files);
    @memset(files, .left_out);
    defer for (files) |*file| file.deinit(allocator);

    var file_count: usize = 0;
    for (files, project.paths, 0..) |*file, path, index| {
        if (project.lookup.findFile(path) != index) continue;
        file.* = try loadFile(allocator, project, index, read_failures);
        if (file.* != .left_out) file_count += 1;
    }
    if (project.firstFailure()) |err| return err;
    if (file_count < 2) return;

    var api_files = try collectApiFiles(allocator, project, files, read_failures);
    defer api_files.deinit(allocator);

    var decls: std.ArrayList(DeclInfo) = .empty;
    defer {
        for (decls.items) |*decl| decl.deinit(allocator);
        decls.deinit(allocator);
    }

    for (files, 0..) |file, file_index| {
        if (api_files.isSet(file_index) or file != .parsed) continue;
        try collectPublicRootDecls(allocator, file.parsed.tree, project.paths[file_index], file_index, &decls);
    }

    const used = try collectProjectUsedDecls(allocator, files, decls.items);
    defer allocator.free(used);

    // The declarations are ordered by file, so that each file needs one line map.
    var first: usize = 0;
    while (first < decls.items.len) {
        const file_index = decls.items[first].file_index;
        var end = first;
        while (end < decls.items.len and decls.items[end].file_index == file_index) end += 1;
        if (std.mem.indexOfScalar(bool, used[first..end], false) != null) {
            try reportUnusedDecls(allocator, project.paths[file_index], files[file_index].parsed.tree.source, decls.items[first..end], used[first..end], diagnostics);
        }
        first = end;
    }
}

fn loadFile(
    allocator: std.mem.Allocator,
    project: *Project,
    index: usize,
    read_failures: *read_failure.ReadFailures,
) !PassFile {
    const path = project.paths[index];
    if (project.fileAt(index)) |file| return .{ .parsed = file };
    // Sentinel needed for std.zig.Ast.parse
    // zwanzig-disable-next-line: sentinel-alloc
    const content = read_failure.readSource(project.io_context, allocator, path) catch |err| {
        try read_failures.add(allocator, path, err);
        return .left_out;
    };
    errdefer allocator.free(content);
    return .{ .unparsed = .{ .content = content, .tree = (try syntax.parse(allocator, content)).tree } };
}

/// Reports the unused ones of the declarations of one file.
fn reportUnusedDecls(
    allocator: std.mem.Allocator,
    path: []const u8,
    content: [:0]const u8,
    decls: []const DeclInfo,
    used: []const bool,
    diagnostics: *std.ArrayList(Diagnostic),
) !void {
    var suppressions = try suppression.parseSuppressions(allocator, content);
    defer suppressions.deinit();
    var source = Source.init(allocator, path, content);
    defer source.deinit();

    for (decls, used) |decl, is_used| {
        if (is_used) continue;
        const range = try source.byteRangeToSourceRange(decl.byte_offset, decl.byte_offset + decl.name.len);

        if (suppressions.isSuppressed(range.start.line, rule_id)) continue;

        const message = try std.fmt.allocPrint(
            allocator,
            "{s} '{s}' is never used by another analyzed file",
            .{ decl.kind.description(), decl.name },
        );
        defer allocator.free(message);

        var diag = try Diagnostic.init(allocator, path, rule_id, .warning, message, range);
        errdefer diag.deinit(allocator);
        try diagnostics.append(allocator, diag);
    }
}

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
    files: []const PassFile,
    decls: []const DeclInfo,
) ![]bool {
    var table = try DeclTable.init(allocator, decls, files.len);
    defer table.deinit();

    const used = try allocator.alloc(bool, decls.len);
    errdefer allocator.free(used);
    @memset(used, false);

    var marks = UsedDecls{ .allocator = allocator, .table = &table, .used = used };
    defer marks.pending.deinit(allocator);

    var references = ReferenceScanner{ .allocator = allocator, .table = &table, .marks = &marks };
    defer references.deinit();
    for (files) |*file| switch (file.*) {
        .left_out => {},
        .parsed => |parsed| try references.scanFile(parsed),
        .unparsed => |unparsed| try references.scanWords(&unparsed.tree),
    };
    try references.markNamesOfUnknownReferences(files);

    // The public surface of a used declaration uses the declarations it names.
    while (marks.pending.pop()) |decl_index| {
        const decl = decls[decl_index];
        var surface = PublicSurfaceScanner{
            .tree = files[decl.file_index].parsed.tree,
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
/// - a field access `receiver.name`, for each file that the receiver can be, as a namespace or
///   as the type of a value;
/// - a literal `.name`, for the type that a typed variable gives it, as in
///   `const list: List = .init(gpa);`.
///
/// A reference that can also mean something that is not known, such as an access through
/// `anytype`, counts for every declaration with the name: a report that leads the reader to
/// delete a used declaration costs more than a missed one.
const ReferenceScanner = struct {
    allocator: std.mem.Allocator,
    table: *const DeclTable,
    marks: *UsedDecls,
    /// The candidate names in references that may mean any file.
    names_of_unknown_references: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// The candidate names in literals of an unknown type.
    names_of_unknown_literals: std.AutoHashMapUnmanaged(u32, void) = .empty,

    const Error = std.mem.Allocator.Error;

    fn deinit(self: *ReferenceScanner) void {
        self.names_of_unknown_references.deinit(self.allocator);
        self.names_of_unknown_literals.deinit(self.allocator);
    }

    fn scanFile(self: *ReferenceScanner, file: *const types.File) Error!void {
        const tree = file.tree;
        const file_index = fileIndex(file);
        const has_decls = self.table.fileHasDecls(file_index);

        // The literals whose type is known.
        var resolved_literals: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer resolved_literals.deinit(self.allocator);

        for (tree.nodes.items(.tag), 0..) |tag, i| {
            const node: std.zig.Ast.Node.Index = @enumFromInt(i);
            switch (tag) {
                .identifier => {
                    if (!has_decls) continue;
                    const name = normalizeIdentifier(tree.tokenSlice(tree.nodeMainToken(node)));
                    const name_id = self.table.nameId(name) orelse continue;
                    try self.marks.markNamed(file_index, name_id);
                },
                .field_access => {
                    const receiver, const name_token = tree.nodeData(node).node_and_token;
                    const name = normalizeIdentifier(tree.tokenSlice(name_token));
                    const name_id = self.table.nameId(name) orelse continue;
                    var receivers: members.Receivers = .{ .allocator = self.allocator };
                    defer receivers.deinit();
                    const is_complete = try receivers.addAccessed(file.expr(@intFromEnum(receiver)));
                    if (try self.markMember(&receivers, is_complete, name, name_id)) continue;
                    try self.names_of_unknown_references.put(self.allocator, name_id, {});
                },
                .simple_var_decl,
                .aligned_var_decl,
                .global_var_decl,
                .local_var_decl,
                => {
                    const full = tree.fullVarDecl(node) orelse continue;
                    const type_node = full.ast.type_node.unwrap() orelse continue;
                    const init_node = full.ast.init_node.unwrap() orelse continue;
                    const literal = call_resolver.resultLiteral(tree, @intFromEnum(init_node)) orelse continue;
                    const name = literalName(tree, literal);
                    const name_id = self.table.nameId(name) orelse continue;
                    var receivers: members.Receivers = .{ .allocator = self.allocator };
                    defer receivers.deinit();
                    const is_complete = try receivers.addType(file.expr(@intFromEnum(type_node)));
                    if (try self.markMember(&receivers, is_complete, name, name_id)) {
                        try resolved_literals.put(self.allocator, literal, {});
                    }
                },
                else => {},
            }
        }

        for (tree.nodes.items(.tag), 0..) |tag, i| {
            if (tag != .enum_literal or resolved_literals.contains(@intCast(i))) continue;
            const name_id = self.table.nameId(literalName(tree, @intCast(i))) orelse continue;
            try self.names_of_unknown_literals.put(self.allocator, name_id, {});
        }
    }

    fn literalName(tree: *const std.zig.Ast, literal: u32) []const u8 {
        return normalizeIdentifier(tree.tokenSlice(tree.nodeMainToken(@enumFromInt(literal))));
    }

    /// Marks the declarations named `name` in the files among the receivers. Returns false when
    /// the reference can mean another declaration.
    fn markMember(self: *ReferenceScanner, receivers: *const members.Receivers, is_complete: bool, name: []const u8, name_id: u32) Error!bool {
        var is_found = receivers.containers.items.len == 0;
        for (receivers.containers.items) |container| {
            if (!container.hasMember(name)) continue;
            is_found = true;
            if (container.node == 0) try self.marks.markNamed(fileIndex(container.file), name_id);
        }
        return is_complete and is_found;
    }

    /// The syntax tree of a file that does not parse lacks parts of the file, so its
    /// references are not known. Every word in it may be a use. The tokens do not have every
    /// word: an invalid token, such as a string without its end, takes the rest of the line.
    fn scanWords(self: *ReferenceScanner, tree: *const std.zig.Ast) Error!void {
        for (tree.tokens.items(.tag), 0..) |tag, token| {
            // Only a token shows where a quoted name ends.
            if (tag != .identifier) continue;
            const name_id = self.table.nameId(normalizeIdentifier(tree.tokenSlice(@intCast(token)))) orelse continue;
            try self.names_of_unknown_references.put(self.allocator, name_id, {});
        }
        var words = std.mem.tokenizeAny(u8, tree.source, not_in_words);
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

    fn markNamesOfUnknownReferences(self: *ReferenceScanner, files: []const PassFile) Error!void {
        for (self.table.decls, 0..) |decl, decl_index| {
            const name_id = self.table.nameId(decl.normalized_name) orelse unreachable;
            const is_used = self.names_of_unknown_references.contains(name_id) or
                (self.names_of_unknown_literals.contains(name_id) and
                    members.mayBeDeclLiteral(.{ .file = files[decl.file_index].parsed, .node = 0 }, decl.node_index));
            if (is_used) try self.marks.markDecl(@intCast(decl_index));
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
        var project = try Project.init(self.allocator, &self.io_context, self.paths.items);
        defer project.deinit();
        try analyze(self.allocator, &project, &self.diagnostics, &self.read_failures);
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

/// Two files with the same declarations: `a.zig` is what the code uses for sure, and `b.zig` is
/// what it can use as well. A resolver that takes one for the other reports `b.zig`.
fn expectUsedInB(main: []const u8, used: []const u8) !void {
    const allocator = std.testing.allocator;
    var project = try GeneratedProject.init(allocator);
    defer project.deinit();
    const file = "x: u32 = 0,\npub const Self = @This();\npub fn run(_: *const Self) void {}\npub fn init(_: u32) Self {\n    return .{};\n}\npub const empty: Self = .{};\npub const limit = 1;\n";
    const header = "const std = @import(\"std\");\nconst A = @import(\"a.zig\");\nconst B = @import(\"b.zig\");\n";
    const content = try std.mem.concat(allocator, u8, &.{ header, main });
    defer allocator.free(content);
    try project.addFile("main.zig", content);
    try project.addFile("a.zig", file);
    try project.addFile("b.zig", file);
    try project.analyzeProject();

    const quoted = try std.fmt.allocPrint(allocator, "'{s}'", .{used});
    defer allocator.free(quoted);
    for (project.diagnostics.items) |diag| {
        if (!std.mem.endsWith(u8, diag.file_path, "b.zig")) continue;
        errdefer std.debug.print("reported although used in:\n{s}\n", .{main});
        try std.testing.expect(std.mem.indexOf(u8, diag.message, quoted) == null);
    }
}

test "project unused declarations: a value with the name of another one is not taken for it" {
    try expectUsedInB("fn one(item: *const A) void { item.run(); }\nfn many(items: []const B) void { for (items) |item| item.run(); }", "run");
    try expectUsedInB("fn one(value: *const A) void { value.run(); }\nfn any(value: anytype) void { value.run(); }", "run");
    try expectUsedInB("fn one() void { const T = A; T.run(.{}); }\nfn any(comptime T: type) void { _ = T.run; }", "run");
    try expectUsedInB("inner: A,\nconst Nested = struct { inner: B, fn go(self: *@This()) void { self.inner.run(); } };", "run");
    try expectUsedInB("const Lib = struct { const log = A; const Entry = struct { log: B }; };\nfn go(entry: Lib.Entry) void { entry.log.run(); }", "run");
}

test "project unused declarations: the result of a method has its own type" {
    try expectUsedInB("const P = struct { fn next(_: P) B { return .{}; } fn run(_: P) void {} };\nfn go(p: P) void { const b = p.next(); b.run(); p.run(); }", "run");
    try expectUsedInB("const P = struct { fn open(_: P) !?*B { return null; } };\nfn go(p: P) !void { const b = (try p.open()).?; b.run(); }", "run");
}

test "project unused declarations: every arm of a conditional counts, also when one is not known" {
    try expectUsedInB("const Impl = if (x) A else B;\nfn go() void { _ = Impl.limit; }", "limit");
    try expectUsedInB("const backends = struct { const b = B; };\nconst Impl = if (x) A else backends.b;\nfn go() void { _ = Impl.limit; }", "limit");
    try expectUsedInB("const Impl = blk: { if (x) break :blk A; break :blk B; };\nfn go() void { _ = Impl.limit; }", "limit");
    try expectUsedInB("fn Impl(comptime x: bool) type { if (x) return A; return B; }\nfn go(v: Impl(true)) void { v.run(); }", "run");
}

test "project unused declarations: a function of std can give a type of the project back" {
    try expectUsedInB("fn go(b: std.meta.Child(*const B)) void { b.run(); }", "run");
    try expectUsedInB("fn go(list: std.ArrayList(B)) void { list.items[0].run(); }", "run");
    try expectUsedInB("fn go(map: *std.AutoHashMap(u8, B)) void { map.get(1).?.run(); }", "run");
}

test "project unused declarations: a literal can name a declaration of the type that is expected" {
    try expectUsedInB("const b: B = .empty;", "empty");
    try expectUsedInB("const b: B = if (x) .init(1) else .init(2);", "init");
    try expectUsedInB("fn take(_: B) void {}\nfn go() void { take(.empty); }", "empty");
    try expectUsedInB("fn make() B { return .init(1); }", "init");
    try expectUsedInB("const S = struct { b: B = .empty };", "empty");
    try expectUsedInB("fn one() void { const T = A; const t: T = .init(1); _ = t; }\nfn any(comptime T: type) void { const t: T = .init(1); _ = t; }", "init");
}

test "project unused declarations: a literal of a known type is no use in another file" {
    try expectReportsOf(&.{
        .{ "main.zig", "const A = @import(\"a.zig\");\nconst a: A = .empty;\nconst c: A = .init(1);\n" },
        .{ "a.zig", "x: u32 = 0,\npub const empty: @This() = .{};\npub fn init(_: u32) @This() {\n    return .{};\n}\n" },
        .{ "b.zig", "x: u32 = 0,\npub const empty: @This() = .{};\npub fn init(_: u32) @This() {\n    return .{};\n}\n" },
    }, &.{ "empty", "init" }, &.{});
}

fn expectReportCount(count: usize, files: []const [2][]const u8) !void {
    var project = try GeneratedProject.init(std.testing.allocator);
    defer project.deinit();
    for (files) |file| try project.addFile(file[0], file[1]);
    try project.analyzeProject();
    try std.testing.expectEqual(count, project.diagnostics.items.len);
}

test "project unused declarations follow an alias of a re-exported file" {
    // The names of the decoy are reported once each, so the uses reached the right file only.
    try expectReportCount(7, &.{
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
        .{ "decoy.zig", "pub const throughAlias = 1;\npub const throughAliasOfAlias = 2;\npub const throughCondition = 3;\npub fn throughType() void {}\n" },
        .{ "Window.zig", "x: u32,\npub fn throughType(_: @This()) void {}\npub fn notUsedInType(_: @This()) void {}\n" },
    });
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
            \\pub fn resultLocation(_: u32) @This() {
            \\    return .{};
            \\}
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

test "project unused declarations: every form of a re-export makes a file of a package public" {
    try expectReportsOf(&.{
        .{ "build.zig", "pub fn build(b: *B) void {\n    _ = b.addModule(\"m\", .{ .root_source_file = b.path(\"root.zig\") });\n}\n" },
        .{
            "root.zig",
            \\pub const tuple = .{ @import("a.zig") };
            \\pub const field = .{ .x = @import("b.zig") };
            \\pub const wrapped = wrap(@import("c.zig"));
            \\pub const block = blk: { break :blk @import("d.zig"); };
            \\pub const space = struct { pub const deep = @import("e.zig"); const hidden = @import("f.zig"); };
            \\
        },
        .{ "a.zig", "pub fn inTuple() void {}\n" },
        .{ "b.zig", "pub fn inField() void {}\n" },
        .{ "c.zig", "pub fn inCall() void {}\n" },
        .{ "d.zig", "pub fn inBlock() void {}\n" },
        .{ "e.zig", "pub fn inContainer() void {}\n" },
        .{ "f.zig", "pub fn private() void {}\n" },
    }, &.{"private"}, &.{ "inTuple", "inField", "inCall", "inBlock", "inContainer" });
}

test "project unused declarations: a package can have another root than the file with its name" {
    try expectReportsOf(&.{
        .{ "main.zig", "const util = @import(\"util\");\npub fn main() void {\n    util.run();\n}\n" },
        .{ "util.zig", "pub fn run() void {}\n" },
        .{ "root.zig", "pub fn run() void {}\npub fn notUsed() void {}\n" },
    }, &.{"notUsed"}, &.{"run"});
}
