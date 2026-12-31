const std = @import("std");
const ast_walk = @import("../ast_walk.zig");
const ResolutionStack = @import("../resolution_stack.zig").ResolutionStack;

pub const File = struct {
    path: []const u8,
    tree: *const std.zig.Ast,
};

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

    /// The file that `@import(import_path)` written in `importer_path` names when `import_path`
    /// is the path of a file. The language takes every other string for the name of a module.
    pub fn resolvePathImport(self: *const FileLookup, importer_path: []const u8, import_path: []const u8) ?usize {
        if (!std.mem.endsWith(u8, import_path, ".zig")) return null;
        return firstOf(&.{self.filesRelativeTo(importer_path, import_path)});
    }

    /// Appends every file that `@import(import_path)` written in `importer_path`
    /// may name. A file that matches in more than one way is appended more than once.
    pub fn appendImportTargets(
        self: *const FileLookup,
        allocator: std.mem.Allocator,
        targets: *std.ArrayList(u32),
        importer_path: []const u8,
        import_path: []const u8,
    ) Error!void {
        for (self.importMatches(importer_path, import_path)) |matches| {
            try targets.appendSlice(allocator, matches);
        }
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

    fn filesWithPackageName(self: *const FileLookup, import_path: []const u8) FileList {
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

/// The paths that name no file that an earlier path names, in their order.
pub fn uniquePaths(allocator: std.mem.Allocator, current_dir: []const u8, paths: []const []const u8) FileLookup.Error![]const []const u8 {
    var lookup = try FileLookup.init(allocator, current_dir, paths);
    defer lookup.deinit();

    var unique: std.ArrayList([]const u8) = .empty;
    errdefer unique.deinit(allocator);
    for (paths, 0..) |path, index| {
        if (lookup.findFile(path) == index) try unique.append(allocator, path);
    }
    return unique.toOwnedSlice(allocator);
}

/// Answers which analyzed files an expression may refer to, such as `std.fs.path`
/// resolving through `pub const fs = @import("fs.zig")` in `std.zig`.
///
/// Every answer is the whole list of files, computed once and memoized: per import
/// string, per alias name, per public member name and per field-access node. A
/// field-access chain therefore costs one evaluation per node, not one per file
/// at each level, which would grow as `files^depth`. Equal lists share one copy,
/// so the memory of the answers does not grow with the number of analyzed files.
pub const ImportTargets = struct {
    arena: std.heap.ArenaAllocator,
    files: []const File,
    lookup: *const FileLookup,
    per_file: []PerFile,
    /// Every distinct non-empty list, keyed by its bytes.
    lists: std.StringHashMapUnmanaged(void) = .empty,
    /// The initializers that are being followed. One that leads back to itself names no file.
    open_initializers: OpenInitializers = .{},

    const OpenInitializers = ResolutionStack(struct { file_index: usize, node: usize }, 256);

    pub const Error = std.mem.Allocator.Error;

    pub const UsingnamespaceImport = struct {
        import_path: []const u8,
        is_pub: bool,
    };

    const PerFile = struct {
        imports: std.StringHashMapUnmanaged(FileList) = .empty,
        aliases: std.StringHashMapUnmanaged(FileList) = .empty,
        public_members: std.StringHashMapUnmanaged(FileList) = .empty,
        field_accesses: std.AutoHashMapUnmanaged(u32, FileList) = .empty,
        /// The variable declarations of every scope by name; null until the file
        /// is first asked about an alias.
        var_decls_by_name: ?std.StringHashMapUnmanaged(std.ArrayList(u32)) = null,
        /// Null until the file is first asked about its `usingnamespace` imports.
        usingnamespace_imports: ?[]const UsingnamespaceImport = null,
    };

    /// `files`, the trees and paths it points to, and `lookup`, which must index
    /// the paths of `files` in the same order, must outlive the result.
    pub fn init(allocator: std.mem.Allocator, files: []const File, lookup: *const FileLookup) Error!ImportTargets {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();

        const per_file = try arena.allocator().alloc(PerFile, files.len);
        @memset(per_file, .{});

        return .{
            .arena = arena,
            .files = files,
            .lookup = lookup,
            .per_file = per_file,
        };
    }

    pub fn deinit(self: *ImportTargets) void {
        self.arena.deinit();
    }

    /// The files that `node` in file `file_index` may evaluate to.
    pub fn nodeTargets(self: *ImportTargets, file_index: usize, node: usize) Error!FileList {
        const tree = self.files[file_index].tree;
        const tags = tree.nodes.items(.tag);
        if (node >= tags.len) return &.{};

        switch (tags[node]) {
            .identifier => {
                const name = identifierName(tree, node) orelse return &.{};
                return self.aliasTargets(file_index, name);
            },
            .builtin_call,
            .builtin_call_comma,
            .builtin_call_two,
            .builtin_call_two_comma,
            => {
                const import_path = importPathFromBuiltinCall(tree, node) orelse return &.{};
                return self.importTargets(file_index, import_path);
            },
            .field_access => {
                const node_key: u32 = @intCast(node);
                if (self.per_file[file_index].field_accesses.get(node_key)) |cached| return cached;

                const datas = tree.nodes.items(.data);
                const lhs = @intFromEnum(datas[node].node_and_token[0]);
                const field_name = normalizeIdentifier(tree.tokenSlice(datas[node].node_and_token[1]));

                const lhs_targets = try self.nodeTargets(file_index, lhs);
                const result: FileList = switch (lhs_targets.len) {
                    0 => &.{},
                    1 => try self.publicMemberTargets(lhs_targets[0], field_name),
                    else => merged: {
                        var targets: std.ArrayList(u32) = .empty;
                        defer targets.deinit(self.scratchAllocator());
                        for (lhs_targets) |candidate_index| {
                            try targets.appendSlice(
                                self.scratchAllocator(),
                                try self.publicMemberTargets(candidate_index, field_name),
                            );
                        }
                        break :merged try self.intern(targets.items);
                    },
                };
                // The recursive call above may have grown the map, so insert only now.
                try self.per_file[file_index].field_accesses.put(self.arena.allocator(), node_key, result);
                return result;
            },
            else => return &.{},
        }
    }

    /// The `usingnamespace @import("...")` sites of file `file_index`.
    pub fn usingnamespaceImports(self: *ImportTargets, file_index: usize) Error![]const UsingnamespaceImport {
        if (self.per_file[file_index].usingnamespace_imports) |cached| return cached;

        const tree = self.files[file_index].tree;
        const token_tags = tree.tokens.items(.tag);
        var sites: std.ArrayList(UsingnamespaceImport) = .empty;

        for (token_tags, 0..) |_, token_index| {
            if (!std.mem.eql(u8, tree.tokenSlice(@intCast(token_index)), "usingnamespace")) continue;

            const import_token = nextNonCommentToken(token_tags, token_index + 1) orelse continue;
            if (!std.mem.eql(u8, tree.tokenSlice(@intCast(import_token)), "@import")) continue;
            const import_path = importPathFromBuiltinToken(tree, import_token) orelse continue;

            const is_pub = if (prevNonCommentToken(token_tags, token_index)) |previous|
                token_tags[previous] == .keyword_pub
            else
                false;
            try sites.append(self.arena.allocator(), .{ .import_path = import_path, .is_pub = is_pub });
        }

        self.per_file[file_index].usingnamespace_imports = sites.items;
        return sites.items;
    }

    /// Adds to `reached` every file that file `file_index` re-exports: the targets
    /// of its `pub` root imports and of its `pub usingnamespace` imports, and the
    /// files that the first target of each such `usingnamespace` re-exports in turn.
    pub fn addReexportedFiles(self: *ImportTargets, file_index: usize, reached: *FileSet) Error!void {
        var walk = try ReexportWalk.init(self, reached);
        defer walk.deinit();
        try walk.expandLater(file_index);
        try walk.run();
    }

    /// Follows chains of `usingnamespace` imports. Each file is expanded once, so
    /// files that import each other in a cycle end the walk.
    const ReexportWalk = struct {
        targets: *ImportTargets,
        reached: *FileSet,
        expanded: FileSet,
        pending: std.ArrayList(u32) = .empty,

        fn init(targets: *ImportTargets, reached: *FileSet) Error!ReexportWalk {
            return .{
                .targets = targets,
                .reached = reached,
                .expanded = try FileSet.initEmpty(targets.scratchAllocator(), targets.files.len),
            };
        }

        fn deinit(self: *ReexportWalk) void {
            self.pending.deinit(self.targets.scratchAllocator());
            self.expanded.deinit(self.targets.scratchAllocator());
        }

        fn expandLater(self: *ReexportWalk, file_index: usize) Error!void {
            if (self.expanded.isSet(file_index)) return;
            self.expanded.set(file_index);
            try self.pending.append(self.targets.scratchAllocator(), @intCast(file_index));
        }

        fn follow(self: *ReexportWalk, importer_index: usize, import_path: []const u8) Error!void {
            const import_targets = try self.targets.importTargets(importer_index, import_path);
            for (import_targets) |target_index| self.reached.set(target_index);
            if (import_targets.len > 0) try self.expandLater(import_targets[0]);
        }

        fn run(self: *ReexportWalk) Error!void {
            while (self.pending.pop()) |file_index| {
                const tree = self.targets.files[file_index].tree;
                const tags = tree.nodes.items(.tag);

                if (tree.errors.len != 0) {
                    // The tree lacks declarations, so every import may be a re-export.
                    for (tree.tokens.items(.tag), 0..) |tag, token| {
                        if (tag != .builtin or !std.mem.eql(u8, tree.tokenSlice(@intCast(token)), "@import")) continue;
                        const import_path = importPathFromBuiltinToken(tree, token) orelse continue;
                        for (try self.targets.importTargets(file_index, import_path)) |target_index| {
                            self.reached.set(target_index);
                        }
                    }
                }

                for (tree.rootDecls()) |decl_idx| {
                    const idx = @intFromEnum(decl_idx);
                    if (idx >= tags.len or !isVarDeclTag(tags[idx])) continue;
                    const full = tree.fullVarDecl(decl_idx) orelse continue;
                    if (!isPubToken(tree, full.visib_token)) continue;
                    const init_node = full.ast.init_node.unwrap() orelse continue;
                    var reexported: std.ArrayList(u32) = .empty;
                    defer reexported.deinit(self.targets.scratchAllocator());
                    try self.targets.addInitializerTargets(file_index, @intFromEnum(init_node), &reexported);
                    for (reexported.items) |target_index| self.reached.set(target_index);
                }

                for (try self.targets.usingnamespaceImports(file_index)) |site| {
                    if (site.is_pub) try self.follow(file_index, site.import_path);
                }
            }
        }
    };

    /// Files that `@import(import_path)` written in file `importer_index` may resolve to.
    fn importTargets(self: *ImportTargets, importer_index: usize, import_path: []const u8) Error!FileList {
        const cache = &self.per_file[importer_index].imports;
        if (cache.get(import_path)) |cached| return cached;

        var targets: std.ArrayList(u32) = .empty;
        defer targets.deinit(self.scratchAllocator());
        try self.lookup.appendImportTargets(
            self.scratchAllocator(),
            &targets,
            self.files[importer_index].path,
            import_path,
        );
        const result = try self.intern(targets.items);
        try cache.put(self.arena.allocator(), import_path, result);
        return result;
    }

    /// Files that a variable named `alias_name`, declared in any scope of file
    /// `file_index`, may refer to through its initializer.
    fn aliasTargets(self: *ImportTargets, file_index: usize, alias_name: []const u8) Error!FileList {
        if (self.per_file[file_index].aliases.get(alias_name)) |cached| return cached;

        const tree = self.files[file_index].tree;
        var targets: std.ArrayList(u32) = .empty;
        defer targets.deinit(self.scratchAllocator());

        const var_decls_by_name = try self.varDeclsByName(file_index);
        if (var_decls_by_name.get(alias_name)) |var_decls| {
            for (var_decls.items) |node_index| {
                const full = tree.fullVarDecl(@enumFromInt(node_index)) orelse continue;
                const init_node = full.ast.init_node.unwrap() orelse continue;
                try self.addInitializerTargets(file_index, @intFromEnum(init_node), &targets);
            }
        }

        const result = try self.intern(targets.items);
        try self.per_file[file_index].aliases.put(self.arena.allocator(), alias_name, result);
        return result;
    }

    fn varDeclsByName(self: *ImportTargets, file_index: usize) Error!*const std.StringHashMapUnmanaged(std.ArrayList(u32)) {
        const per_file = &self.per_file[file_index];
        if (per_file.var_decls_by_name == null) {
            const tree = self.files[file_index].tree;
            var by_name: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty;

            for (tree.nodes.items(.tag), 0..) |tag, node_index| {
                if (!isVarDeclTag(tag)) continue;
                const full = tree.fullVarDecl(@enumFromInt(node_index)) orelse continue;
                const name_token = full.ast.mut_token + 1;
                if (name_token >= tree.tokens.len) continue;
                if (tree.tokenTag(name_token) != .identifier) continue;

                const name = normalizeIdentifier(tree.tokenSlice(name_token));
                const entry = try by_name.getOrPut(self.arena.allocator(), name);
                if (!entry.found_existing) entry.value_ptr.* = .empty;
                try entry.value_ptr.append(self.arena.allocator(), @intCast(node_index));
            }
            per_file.var_decls_by_name = by_name;
        }
        return &per_file.var_decls_by_name.?;
    }

    /// Adds the files that the value of an initializer may be: an `@import`, the file that
    /// another name refers to, as in `const windows = os.windows;`, or one of these in an arm of
    /// an `if`, a `switch`, an `orelse` or a `catch`. In any other expression, every nested
    /// `@import` counts. A container is not the file that a declaration in it imports.
    fn addInitializerTargets(
        self: *ImportTargets,
        file_index: usize,
        init_node: usize,
        targets: *std.ArrayList(u32),
    ) Error!void {
        const tree = self.files[file_index].tree;
        const tags = tree.nodes.items(.tag);
        const datas = tree.nodes.items(.data);
        if (init_node >= tags.len) return;

        var frame: OpenInitializers.Frame = undefined;
        if (!self.open_initializers.enter(&frame, .{ .file_index = file_index, .node = init_node })) return;
        defer self.open_initializers.leave(&frame);

        switch (tags[init_node]) {
            .identifier,
            .field_access,
            .builtin_call,
            .builtin_call_comma,
            .builtin_call_two,
            .builtin_call_two_comma,
            => try targets.appendSlice(self.scratchAllocator(), try self.nodeTargets(file_index, init_node)),
            .grouped_expression => try self.addInitializerTargets(file_index, @intFromEnum(datas[init_node].node_and_token[0]), targets),
            .@"orelse", .@"catch" => {
                const value, const other = datas[init_node].node_and_node;
                try self.addInitializerTargets(file_index, @intFromEnum(value), targets);
                try self.addInitializerTargets(file_index, @intFromEnum(other), targets);
            },
            .@"if", .if_simple => {
                const full = tree.fullIf(@enumFromInt(init_node)) orelse return;
                try self.addInitializerTargets(file_index, @intFromEnum(full.ast.then_expr), targets);
                const else_expr = full.ast.else_expr.unwrap() orelse return;
                try self.addInitializerTargets(file_index, @intFromEnum(else_expr), targets);
            },
            .@"switch", .switch_comma => {
                for (tree.switchFull(@enumFromInt(init_node)).ast.cases) |case_node| {
                    const case = tree.fullSwitchCase(case_node) orelse continue;
                    try self.addInitializerTargets(file_index, @intFromEnum(case.ast.target_expr), targets);
                }
            },
            else => {
                var buffer: [2]std.zig.Ast.Node.Index = undefined;
                if (tree.fullContainerDecl(&buffer, @enumFromInt(init_node)) != null) return;
                var collector = NestedImportCollector{
                    .import_targets = self,
                    .file_index = file_index,
                    .targets = targets,
                };
                try ast_walk.walk(NestedImportCollector, tree, @intCast(init_node), &collector);
            },
        }
    }

    /// Files that a `pub` root declaration named `member_name` of file `file_index`
    /// re-exports.
    fn publicMemberTargets(self: *ImportTargets, file_index: usize, member_name: []const u8) Error!FileList {
        if (self.per_file[file_index].public_members.get(member_name)) |cached| return cached;

        const tree = self.files[file_index].tree;
        const tags = tree.nodes.items(.tag);
        var targets: std.ArrayList(u32) = .empty;
        defer targets.deinit(self.scratchAllocator());

        for (tree.rootDecls()) |decl_idx| {
            const idx = @intFromEnum(decl_idx);
            if (idx >= tags.len) continue;
            if (!isVarDeclTag(tags[idx])) continue;

            const full = tree.fullVarDecl(decl_idx) orelse continue;
            const name_token = full.ast.mut_token + 1;
            if (name_token >= tree.tokens.len) continue;
            if (tree.tokenTag(name_token) != .identifier) continue;
            const name = normalizeIdentifier(tree.tokenSlice(name_token));
            if (!std.mem.eql(u8, name, member_name)) continue;

            if (!isPubToken(tree, full.visib_token)) continue;
            const init_node = full.ast.init_node.unwrap() orelse continue;
            try self.addInitializerTargets(file_index, @intFromEnum(init_node), &targets);
        }

        const result = try self.intern(targets.items);
        try self.per_file[file_index].public_members.put(self.arena.allocator(), member_name, result);
        return result;
    }

    /// The shared copy of the list with the files of `items`, which it sorts.
    fn intern(self: *ImportTargets, items: []u32) Error!FileList {
        if (items.len == 0) return &.{};

        std.mem.sort(u32, items, {}, std.sort.asc(u32));
        var len: usize = 1;
        for (items[1..]) |item| {
            if (item == items[len - 1]) continue;
            items[len] = item;
            len += 1;
        }
        const unique = items[0..len];

        if (self.lists.getKey(std.mem.sliceAsBytes(unique))) |bytes| {
            return @alignCast(std.mem.bytesAsSlice(u32, bytes));
        }
        const copy = try self.arena.allocator().dupe(u32, unique);
        try self.lists.put(self.arena.allocator(), std.mem.sliceAsBytes(copy), {});
        return copy;
    }

    /// For lists that live only during one computation; the results go to the arena.
    fn scratchAllocator(self: *const ImportTargets) std.mem.Allocator {
        return self.arena.child_allocator;
    }

    const NestedImportCollector = struct {
        import_targets: *ImportTargets,
        file_index: usize,
        targets: *std.ArrayList(u32),
        stop: bool = false,

        pub fn visit(
            self: *NestedImportCollector,
            tree: *const std.zig.Ast,
            node: u32,
            tag: std.zig.Ast.Node.Tag,
        ) Error!void {
            if (!isBuiltinCallTag(tag)) return;
            const import_path = importPathFromBuiltinCall(tree, node) orelse return;
            try self.targets.appendSlice(
                self.import_targets.scratchAllocator(),
                try self.import_targets.importTargets(self.file_index, import_path),
            );
        }
    };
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

pub fn fileStem(path: []const u8) []const u8 {
    const basename = std.fs.path.basename(path);
    if (std.mem.endsWith(u8, basename, ".zig")) return basename[0 .. basename.len - ".zig".len];
    return basename;
}

pub fn nodeStart(tree: *const std.zig.Ast, node: usize) ?usize {
    const main_tokens = tree.nodes.items(.main_token);
    if (node >= main_tokens.len) return null;
    const token = main_tokens[node];
    if (token >= tree.tokens.len) return null;
    return tree.tokens.items(.start)[token];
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

pub fn isBuiltinCallTag(tag: std.zig.Ast.Node.Tag) bool {
    return switch (tag) {
        .builtin_call,
        .builtin_call_comma,
        .builtin_call_two,
        .builtin_call_two_comma,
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

pub fn prevNonCommentToken(token_tags: []const std.zig.Token.Tag, start: usize) ?usize {
    if (start == 0) return null;
    var index = start - 1;
    while (true) {
        switch (token_tags[index]) {
            .container_doc_comment, .doc_comment => {},
            else => return index,
        }
        if (index == 0) return null;
        index -= 1;
    }
}

pub fn paramNameTokenBeforeType(tree: *const std.zig.Ast, type_node: usize) ?usize {
    const main_tokens = tree.nodes.items(.main_token);
    if (type_node >= main_tokens.len) return null;
    const token_tags = tree.tokens.items(.tag);
    const type_token = main_tokens[type_node];
    const colon_token = prevNonCommentToken(token_tags, type_token) orelse return null;
    if (token_tags[colon_token] != .colon) return null;
    const name_token = prevNonCommentToken(token_tags, colon_token) orelse return null;
    if (token_tags[name_token] != .identifier) return null;
    return name_token;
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

fn isPubToken(tree: *const std.zig.Ast, token: ?std.zig.Ast.TokenIndex) bool {
    const tok = token orelse return false;
    return tree.tokenTag(tok) == .keyword_pub;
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
        try lookup.appendImportTargets(allocator, &actual, case.importer, case.import);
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

    const unique = try uniquePaths(allocator, "/work/project", &paths);
    defer allocator.free(unique);
    try std.testing.expectEqual(@as(usize, 5), unique.len);
    for ([_][]const u8{ "src/a.zig", "src/b.zig", "/work/src/b.zig", "/src/a.zig", "../src/a.zig" }, unique) |expected, actual| {
        try std.testing.expectEqualStrings(expected, actual);
    }
}

const TestProject = struct {
    allocator: std.mem.Allocator,
    trees: []std.zig.Ast,
    files: []File,
    lookup: FileLookup,

    fn init(allocator: std.mem.Allocator, paths: []const []const u8, sources: []const [:0]const u8) !TestProject {
        const trees = try allocator.alloc(std.zig.Ast, sources.len);
        errdefer allocator.free(trees);
        var parsed: usize = 0;
        errdefer for (trees[0..parsed]) |*tree| tree.deinit(allocator);
        const files = try allocator.alloc(File, sources.len);
        errdefer allocator.free(files);

        for (sources, paths, 0..) |source, path, index| {
            trees[index] = try @import("../compat.zig").parseAst(allocator, source);
            parsed += 1;
            files[index] = .{ .path = path, .tree = &trees[index] };
        }
        return .{
            .allocator = allocator,
            .trees = trees,
            .files = files,
            .lookup = try FileLookup.init(allocator, "/work", paths),
        };
    }

    fn deinit(self: *TestProject) void {
        self.lookup.deinit();
        for (self.trees) |*tree| tree.deinit(self.allocator);
        self.allocator.free(self.files);
        self.allocator.free(self.trees);
    }

    /// The left side of the `index`-th field access of file 0 whose field is `field_name`.
    fn receiverOf(self: *const TestProject, field_name: []const u8, index: usize) usize {
        const tree = self.files[0].tree;
        var seen: usize = 0;
        for (tree.nodes.items(.tag), 0..) |tag, node| {
            if (tag != .field_access) continue;
            const name = fieldAccessName(tree, node) orelse continue;
            if (!std.mem.eql(u8, name, field_name)) continue;
            if (seen == index) return @intFromEnum(tree.nodes.items(.data)[node].node_and_token[0]);
            seen += 1;
        }
        unreachable;
    }
};

test "import targets follow a chain through every file with the package name" {
    const allocator = std.testing.allocator;
    const paths = [_][]const u8{ "main.zig", "one/std.zig", "one/fs.zig", "two/std.zig", "two/fs.zig", "two/os.zig" };
    const sources = [_][:0]const u8{
        \\const std = @import("std");
        \\const first = std.fs.path;
        \\const second = std.fs.path;
        \\const third = std.os.path;
        \\const fourth = std.hidden.path;
        \\const fifth = unknown.fs.path;
        ,
        "pub const fs = @import(\"fs.zig\");\n",
        "pub const path = 1;\n",
        \\pub const fs = @import("fs.zig");
        \\pub const os = @import("os.zig");
        \\const hidden = @import("os.zig");
        ,
        "pub const path = 2;\n",
        "pub const path = 3;\n",
    };

    var project = try TestProject.init(allocator, &paths, &sources);
    defer project.deinit();
    var targets = try ImportTargets.init(allocator, project.files, &project.lookup);
    defer targets.deinit();

    const first = try targets.nodeTargets(0, project.receiverOf("path", 0));
    try std.testing.expectEqualSlices(u32, &.{ 2, 4 }, first);
    // The second `std.fs` is another node with the same files: one stored list.
    const second = try targets.nodeTargets(0, project.receiverOf("path", 1));
    try std.testing.expectEqual(first.ptr, second.ptr);

    try std.testing.expectEqualSlices(u32, &.{5}, try targets.nodeTargets(0, project.receiverOf("path", 2)));
    try std.testing.expectEqualSlices(u32, &.{}, try targets.nodeTargets(0, project.receiverOf("path", 3)));
    try std.testing.expectEqualSlices(u32, &.{}, try targets.nodeTargets(0, project.receiverOf("path", 4)));
    try std.testing.expectEqualSlices(u32, &.{ 1, 3 }, try targets.nodeTargets(0, project.receiverOf("fs", 0)));
}

fn expectFileSet(expected: []const usize, set: FileSet) !void {
    var actual: [16]usize = undefined;
    var count: usize = 0;
    var iterator = set.iterator(.{});
    while (iterator.next()) |file_index| {
        actual[count] = file_index;
        count += 1;
    }
    try std.testing.expectEqualSlices(usize, expected, actual[0..count]);
}

test "re-export walks follow usingnamespace chains and end on a cycle" {
    const allocator = std.testing.allocator;
    const paths = [_][]const u8{ "a.zig", "b.zig", "c.zig", "d.zig", "e.zig", "f.zig" };
    const sources = [_][:0]const u8{
        \\pub const c = @import("c.zig");
        \\const private = @import("f.zig");
        \\pub usingnamespace @import("b.zig");
        ,
        \\pub usingnamespace @import("a.zig");
        \\usingnamespace @import("d.zig");
        ,
        "pub const value = 1;\n",
        "pub const e = @import(\"e.zig\");\n",
        "pub const value = 2;\n",
        "pub const value = 3;\n",
    };

    var project = try TestProject.init(allocator, &paths, &sources);
    defer project.deinit();
    var targets = try ImportTargets.init(allocator, project.files, &project.lookup);
    defer targets.deinit();

    var reached = try FileSet.initEmpty(allocator, paths.len);
    defer reached.deinit(allocator);

    // `a.zig` and `b.zig` re-export each other. No supported Zig release parses them, so their
    // private imports count too, but not the imports of `d.zig`.
    try targets.addReexportedFiles(0, &reached);
    try expectFileSet(&.{ 0, 1, 2, 3, 5 }, reached);
}

test "import targets follow aliases and re-exports of any length" {
    const allocator = std.testing.allocator;
    const paths = [_][]const u8{ "main.zig", "root.zig", "os.zig", "windows.zig", "posix.zig" };
    const sources = [_][:0]const u8{
        \\const os = @import("os.zig");
        \\const w0 = os.windows;
        \\const w1 = w0;
        \\const w2 = @import("root.zig").os.windows;
        \\const w3 = (if (x) os.windows else os.posix);
        \\const w4 = os.any;
        \\const w5 = os.maybe;
        \\const c0 = c1.windows;
        \\const c1 = c0.windows;
        \\const s0 = struct { const inner = @import("os.zig"); };
        \\const v = .{ w0.x, w1.x, w2.x, w3.x, w4.x, w5.x, c0.x, s0.x, os.private.x };
        ,
        "pub const os = @import(\"os.zig\");\n",
        \\const private = @import("posix.zig");
        \\pub const windows = @import("windows.zig");
        \\pub const posix = private;
        \\pub const any = switch (x) { .windows => windows, .posix => posix, else => void };
        \\pub const maybe = if (x) @import("windows.zig") else void;
        ,
        "pub const x = 1;\n",
        "pub const x = 2;\n",
    };
    var project = try TestProject.init(allocator, &paths, &sources);
    defer project.deinit();
    var targets = try ImportTargets.init(allocator, project.files, &project.lookup);
    defer targets.deinit();

    const expected = [_][]const u32{ &.{3}, &.{3}, &.{3}, &.{ 3, 4 }, &.{ 3, 4 }, &.{3}, &.{}, &.{}, &.{} };
    for (expected, 0..) |files, index| {
        errdefer std.debug.print("receiver {d}\n", .{index});
        try std.testing.expectEqualSlices(u32, files, try targets.nodeTargets(0, project.receiverOf("x", index)));
    }
}
