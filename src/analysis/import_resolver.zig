const std = @import("std");

/// Ascending indices into the analyzed files, without duplicates.
pub const FileList = []const u32;

/// Set of indices into the analyzed files.
pub const FileSet = std.DynamicBitSetUnmanaged;

/// Finds analyzed files by path and by import string with hash lookups, so that
/// no query compares a path with every file.
///
/// Two paths name the same file when they are the same absolute path without `.` and `..`.
/// Symbolic links are not followed. An import string may name a file in two ways: it is the
/// path of the file relative to the directory of the importing file, or it is a package name
/// equal to the stem of the file.
pub const FileLookup = struct {
    arena: std.heap.ArenaAllocator,
    /// The absolute path that relative paths start at.
    current_dir: []const u8,
    by_absolute_path: Map = .empty,
    by_stem: Map = .empty,

    pub const Error = std.mem.Allocator.Error;

    /// The file indices of each list are in ascending order.
    const Map = std.StringHashMapUnmanaged(std.ArrayList(u32));

    /// `current_dir` is an absolute path. `paths` must outlive the result.
    pub fn init(allocator: std.mem.Allocator, current_dir: []const u8, paths: []const []const u8) Error!FileLookup {
        std.debug.assert(std.fs.path.isAbsolute(current_dir));
        var self: FileLookup = .{ .arena = std.heap.ArenaAllocator.init(allocator), .current_dir = "" };
        errdefer self.arena.deinit();
        const arena_allocator = self.arena.allocator();
        self.current_dir = try arena_allocator.dupe(u8, current_dir);

        for (paths, 0..) |path, index| {
            const file_index: u32 = @intCast(index);
            const absolute_path = try std.fs.path.resolve(arena_allocator, &.{ current_dir, path });
            try appendFile(arena_allocator, &self.by_absolute_path, absolute_path, file_index);

            const basename = std.fs.path.basename(path);
            if (std.mem.endsWith(u8, basename, ".zig")) {
                try appendFile(arena_allocator, &self.by_stem, basename[0 .. basename.len - ".zig".len], file_index);
            }
        }
        return self;
    }

    pub fn deinit(self: *FileLookup) void {
        self.arena.deinit();
    }

    /// The first file that `path` names.
    pub fn findFile(self: *const FileLookup, path: []const u8) ?usize {
        return firstOf(&.{self.filesAt("", path)});
    }

    /// The first file that `@import(import_path)` written in `importer_path` may name.
    pub fn resolveImport(self: *const FileLookup, importer_path: []const u8, import_path: []const u8) ?usize {
        return firstOf(&self.importMatches(importer_path, import_path));
    }

    /// Every file that `@import(import_path)` written in `importer_path` may name.
    pub fn importTargets(self: *const FileLookup, importer_path: []const u8, import_path: []const u8) [2]FileList {
        return self.importMatches(importer_path, import_path);
    }

    /// The file that `@import(import_path)` written in `importer_path` names when `import_path`
    /// is the path of a file. The language takes every other string for the name of a module.
    pub fn resolvePathImport(self: *const FileLookup, importer_path: []const u8, import_path: []const u8) ?usize {
        if (!std.mem.endsWith(u8, import_path, ".zig")) return null;
        return firstOf(&.{self.filesRelativeTo(importer_path, import_path)});
    }

    fn importMatches(self: *const FileLookup, importer_path: []const u8, import_path: []const u8) [2]FileList {
        return .{
            self.filesRelativeTo(importer_path, import_path),
            self.filesWithPackageName(import_path),
        };
    }

    fn filesRelativeTo(self: *const FileLookup, importer_path: []const u8, import_path: []const u8) FileList {
        return self.filesAt(std.fs.path.dirname(importer_path) orelse "", import_path);
    }

    /// The files that `path` names, when it is relative to `dir`.
    fn filesAt(self: *const FileLookup, dir: []const u8, path: []const u8) FileList {
        var buffer: [2 * std.fs.max_path_bytes]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&buffer);
        const absolute_path = std.fs.path.resolve(fixed.allocator(), &.{ self.current_dir, dir, path }) catch |err| switch (err) {
            // The path is longer than any that the system opens.
            error.OutOfMemory => return &.{},
        };
        const list = self.by_absolute_path.get(absolute_path) orelse return &.{};
        return list.items;
    }

    /// The files whose name without `.zig` is `import_path`, unless it is a path.
    pub fn filesWithPackageName(self: *const FileLookup, import_path: []const u8) FileList {
        if (std.mem.indexOfScalar(u8, import_path, '/') != null) return &.{};
        if (std.mem.endsWith(u8, import_path, ".zig")) return &.{};
        const list = self.by_stem.get(import_path) orelse return &.{};
        return list.items;
    }

    fn appendFile(allocator: std.mem.Allocator, map: *Map, key: []const u8, file_index: u32) Error!void {
        const entry = try map.getOrPut(allocator, key);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(allocator, file_index);
    }

    fn firstOf(lists: []const FileList) ?usize {
        var first: ?usize = null;
        for (lists) |list| {
            if (list.len == 0) continue;
            if (first == null or list[0] < first.?) first = list[0];
        }
        return first;
    }
};

pub fn importPathFromBuiltinCall(tree: *const std.zig.Ast, node_idx: usize) ?[]const u8 {
    const main_tokens = tree.nodes.items(.main_token);
    if (node_idx >= main_tokens.len) return null;
    const token = main_tokens[node_idx];
    if (token >= tree.tokens.len) return null;
    if (!std.mem.eql(u8, tree.tokenSlice(token), "@import")) return null;

    const token_tags = tree.tokens.items(.tag);
    var scan_token = token + 1;
    const end_token = @min(token_tags.len, token + 6);
    while (scan_token < end_token) : (scan_token += 1) {
        if (token_tags[scan_token] != .string_literal) continue;
        const literal = tree.tokenSlice(scan_token);
        if (literal.len < 2) return null;
        return literal[1 .. literal.len - 1];
    }
    return null;
}

pub fn importPathFromBuiltinToken(tree: *const std.zig.Ast, token: usize) ?[]const u8 {
    const token_tags = tree.tokens.items(.tag);
    const l_paren = nextNonCommentToken(token_tags, token + 1) orelse return null;
    if (token_tags[l_paren] != .l_paren) return null;

    const string_token = nextNonCommentToken(token_tags, l_paren + 1) orelse return null;
    if (token_tags[string_token] != .string_literal) return null;

    const literal = tree.tokenSlice(@intCast(string_token));
    if (literal.len < 2) return null;
    return literal[1 .. literal.len - 1];
}

pub fn normalizeIdentifier(ident: []const u8) []const u8 {
    if (ident.len >= 3 and std.mem.startsWith(u8, ident, "@\"") and ident[ident.len - 1] == '"') {
        return ident[2 .. ident.len - 1];
    }
    return ident;
}

pub fn isVarDeclTag(tag: std.zig.Ast.Node.Tag) bool {
    return switch (tag) {
        .simple_var_decl,
        .aligned_var_decl,
        .global_var_decl,
        .local_var_decl,
        => true,
        else => false,
    };
}

pub fn nextNonCommentToken(token_tags: []const std.zig.Token.Tag, start: usize) ?usize {
    var index = start;
    while (index < token_tags.len) : (index += 1) {
        switch (token_tags[index]) {
            .container_doc_comment, .doc_comment => continue,
            else => return index,
        }
    }
    return null;
}

pub fn identifierName(tree: *const std.zig.Ast, node: usize) ?[]const u8 {
    const tags = tree.nodes.items(.tag);
    if (node >= tags.len or tags[node] != .identifier) return null;
    const main_tokens = tree.nodes.items(.main_token);
    if (node >= main_tokens.len) return null;
    return normalizeIdentifier(tree.tokenSlice(main_tokens[node]));
}

pub fn fieldAccessName(tree: *const std.zig.Ast, node: usize) ?[]const u8 {
    const tags = tree.nodes.items(.tag);
    if (node >= tags.len or tags[node] != .field_access) return null;
    const datas = tree.nodes.items(.data);
    return normalizeIdentifier(tree.tokenSlice(datas[node].node_and_token[1]));
}

test "an import names a file relative to the directory of the importing file, or a package" {
    const allocator = std.testing.allocator;
    const paths = [_][]const u8{
        "main.zig", // 0: /work/main.zig
        "src/a.zig", // 1
        "src/./b.zig", // 2
        "src/sub/../c.zig", // 3
        "../a.zig", // 4: /a.zig
        "/work/lib/std.zig", // 5
        "vendor/std.zig", // 6
        "../other/a.zig", // 7: /other/a.zig
        "a.zig", // 8
        "./src/a.zig", // 9: the same file as 1
    };
    var lookup = try FileLookup.init(allocator, "/work", &paths);
    defer lookup.deinit();

    const cases = [_]struct { importer: []const u8, import: []const u8, files: []const u32 }{
        .{ .importer = "src/a.zig", .import = "b.zig", .files = &.{2} },
        .{ .importer = "src/a.zig", .import = "./b.zig", .files = &.{2} },
        .{ .importer = "src/a.zig", .import = "x/../c.zig", .files = &.{3} },
        .{ .importer = "src/b.zig", .import = "a.zig", .files = &.{ 1, 9 } },
        .{ .importer = "src/b.zig", .import = "../a.zig", .files = &.{8} },
        .{ .importer = "/work/src/b.zig", .import = "../a.zig", .files = &.{8} },
        // `..` above the current directory is not dropped.
        .{ .importer = "src/b.zig", .import = "../../a.zig", .files = &.{4} },
        .{ .importer = "main.zig", .import = "../a.zig", .files = &.{4} },
        .{ .importer = "main.zig", .import = "../../a.zig", .files = &.{4} },
        .{ .importer = "../other/a.zig", .import = "../work/main.zig", .files = &.{0} },
        // A path is not relative to the current directory of zwanzig.
        .{ .importer = "src/b.zig", .import = "src/a.zig", .files = &.{} },
        .{ .importer = "src/b.zig", .import = "main.zig", .files = &.{} },
        // An absolute path is not relative to anything.
        .{ .importer = "src/b.zig", .import = "/work/src/a.zig", .files = &.{ 1, 9 } },
        .{ .importer = "main.zig", .import = "/src/a.zig", .files = &.{} },
        .{ .importer = "main.zig", .import = "std", .files = &.{ 5, 6 } },
        .{ .importer = "main.zig", .import = "std.zig", .files = &.{} },
        .{ .importer = "main.zig", .import = "", .files = &.{} },
    };
    for (cases) |case| {
        errdefer std.debug.print("importer '{s}', import '{s}'\n", .{ case.importer, case.import });
        var actual: std.ArrayList(u32) = .empty;
        defer actual.deinit(allocator);
        for (lookup.importTargets(case.importer, case.import)) |files| try actual.appendSlice(allocator, files);
        try std.testing.expectEqualSlices(u32, case.files, actual.items);
        const first: ?usize = if (case.files.len > 0) case.files[0] else null;
        try std.testing.expectEqual(first, lookup.resolveImport(case.importer, case.import));
    }
}

test "paths that name one file are one file" {
    const allocator = std.testing.allocator;
    const paths = [_][]const u8{ "src/a.zig", "./src/a.zig", "src/b.zig", "src/x/../a.zig", "/work/src/b.zig", "/src/a.zig", "../src/a.zig" };
    var lookup = try FileLookup.init(allocator, "/work/project", &paths);
    defer lookup.deinit();
    try std.testing.expectEqual(0, lookup.findFile("/work/project/src/a.zig"));
    try std.testing.expectEqual(4, lookup.findFile("../src/b.zig"));
    try std.testing.expectEqual(5, lookup.findFile("/src/a.zig"));
    try std.testing.expectEqual(null, lookup.findFile("a.zig"));
    try std.testing.expectEqual(null, lookup.findFile("src"));
}
