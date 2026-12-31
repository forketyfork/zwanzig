const std = @import("std");
const compat = @import("compat.zig");
const path_exclude = @import("path_exclude.zig");
const read_failure = @import("read_failure.zig");
const ReadFailures = read_failure.ReadFailures;
const ExcludeSet = path_exclude.ExcludeSet;
const Pattern = path_exclude.Pattern;
const log = std.log.scoped(.file_discovery);

pub const FileDiscoveryError = error{
    OutOfMemory,
    Canceled,
    CurrentDirectoryUnavailable,
};

/// Directory names that the walk does not enter: build output, the local cache of Zig
/// (`.zig-cache`, and `zig-cache` in old releases), the dependencies that Zig 0.16 and later
/// fetch into the project (`zig-pkg`), and the directories of the zigmod and gyro package
/// managers. A path that the user names is a walk root and is never matched against this list.
const ignored_dirs = [_][]const u8{
    "zig-cache",
    ".zig-cache",
    "zig-pkg",
    "zig-out",
    ".zigmod",
    ".gyro",
};

/// The exclude patterns that apply inside one walk root.
///
/// A path that the user names is analyzed even when a pattern matches it. The walk does not
/// match the root itself, and a pattern that matches the root or a directory between its base
/// directory and the root is left out for this root: `vendor/**` must not empty a scan of
/// `vendor/lib`.
const RootFilter = struct {
    absolute_root: []const u8,
    scopes: []const Scope,

    const Scope = struct {
        absolute_base: []const u8,
        patterns: []const Pattern,

        fn deinit(self: Scope, allocator: std.mem.Allocator) void {
            allocator.free(self.absolute_base);
            allocator.free(self.patterns);
        }
    };

    const none: RootFilter = .{ .absolute_root = "", .scopes = &.{} };

    fn init(
        io_context: *compat.Context,
        allocator: std.mem.Allocator,
        root: []const u8,
        exclude_sets: []const ExcludeSet,
    ) FileDiscoveryError!RootFilter {
        var pattern_count: usize = 0;
        for (exclude_sets) |set| pattern_count += set.patterns.len;
        if (pattern_count == 0) return none;

        const current_dir = compat.currentPathAlloc(io_context, allocator) catch |err| switch (err) {
            error.OutOfMemory => return FileDiscoveryError.OutOfMemory,
            else => return FileDiscoveryError.CurrentDirectoryUnavailable,
        };
        defer allocator.free(current_dir);

        const absolute_root = try std.fs.path.resolve(allocator, &.{ current_dir, root });
        errdefer allocator.free(absolute_root);

        var scopes: std.ArrayList(Scope) = .empty;
        errdefer {
            for (scopes.items) |scope| scope.deinit(allocator);
            scopes.deinit(allocator);
        }

        for (exclude_sets) |set| {
            const absolute_base = try std.fs.path.resolve(allocator, &.{ current_dir, set.base_dir });
            errdefer allocator.free(absolute_base);
            const root_from_base = path_exclude.pathFromBase(absolute_base, absolute_root);

            var patterns: std.ArrayList(Pattern) = .empty;
            errdefer patterns.deinit(allocator);
            for (set.patterns) |pattern| {
                if (matchesRootOrParent(pattern, absolute_root, root_from_base)) {
                    log.debug("discover: pattern {s} does not apply inside {s}", .{ pattern.body, root });
                    continue;
                }
                try patterns.append(allocator, pattern);
            }

            try scopes.ensureUnusedCapacity(allocator, 1);
            scopes.appendAssumeCapacity(.{
                .absolute_base = absolute_base,
                .patterns = try patterns.toOwnedSlice(allocator),
            });
        }

        return .{ .absolute_root = absolute_root, .scopes = try scopes.toOwnedSlice(allocator) };
    }

    fn deinit(self: RootFilter, allocator: std.mem.Allocator) void {
        for (self.scopes) |scope| scope.deinit(allocator);
        allocator.free(self.scopes);
        allocator.free(self.absolute_root);
    }

    fn matchesRootOrParent(pattern: Pattern, absolute_root: []const u8, root_from_base: ?[]const u8) bool {
        const path = root_from_base orelse return pattern.matches(.{
            .name = std.fs.path.basename(absolute_root),
            .path_from_base = null,
            .is_directory = true,
        });

        var end: usize = 0;
        while (end < path.len) {
            end = std.mem.indexOfAnyPos(u8, path, end + 1, path_exclude.separators) orelse path.len;
            const parent = path[0..end];
            const is_match = pattern.matches(.{
                .name = std.fs.path.basename(parent),
                .path_from_base = parent,
                .is_directory = true,
            });
            if (is_match) return true;
        }
        return false;
    }

    /// `relative_path` is the path from the walk root to the entry.
    fn excludes(
        self: RootFilter,
        allocator: std.mem.Allocator,
        relative_path: []const u8,
        name: []const u8,
        is_directory: bool,
    ) error{OutOfMemory}!bool {
        if (self.scopes.len == 0) return false;

        const absolute_path = try std.fs.path.join(allocator, &.{ self.absolute_root, relative_path });
        defer allocator.free(absolute_path);

        for (self.scopes) |scope| {
            const entry: path_exclude.Entry = .{
                .name = name,
                .path_from_base = path_exclude.pathFromBase(scope.absolute_base, absolute_path),
                .is_directory = is_directory,
            };
            for (scope.patterns) |pattern| {
                if (pattern.matches(entry)) return true;
            }
        }
        return false;
    }
};

/// Collects the `.zig` files of `paths`: a file is taken as it is, a directory is walked.
/// The walk skips the directories in `ignored_dirs` and the entries that a pattern of
/// `exclude_sets` matches. Without paths, the current directory is walked. A path that cannot be read, named
/// or found in the walk, is added to `failures`, and the others are still collected.
pub fn discoverFiles(
    io_context: *compat.Context,
    allocator: std.mem.Allocator,
    paths: []const []const u8,
    exclude_sets: []const ExcludeSet,
    failures: *ReadFailures,
) FileDiscoveryError![]const []const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (files.items) |file| {
            allocator.free(file);
        }
        files.deinit(allocator);
    }

    if (paths.len == 0) {
        log.debug("discover: walking current directory", .{});
        try walkDirectory(io_context, allocator, &files, ".", exclude_sets, failures);
    } else {
        for (paths) |path| {
            log.debug("discover: input path {s}", .{path});
            const stat = compat.stat(io_context, path) catch |err| {
                try failures.add(allocator, path, err);
                continue;
            };

            if (stat == .directory) {
                log.debug("discover: walking directory {s}", .{path});
                try walkDirectory(io_context, allocator, &files, path, exclude_sets, failures);
            } else if (isZigFile(path)) {
                log.debug("discover: adding file {s}", .{path});
                const owned = try allocator.dupe(u8, path);
                try files.append(allocator, owned);
            }
        }
    }

    return files.toOwnedSlice(allocator);
}

fn walkDirectory(
    io_context: *compat.Context,
    allocator: std.mem.Allocator,
    files: *std.ArrayList([]const u8),
    base_path: []const u8,
    exclude_sets: []const ExcludeSet,
    failures: *ReadFailures,
) FileDiscoveryError!void {
    const filter = try RootFilter.init(io_context, allocator, base_path, exclude_sets);
    defer filter.deinit(allocator);
    try walkDirectoryRecursive(io_context, allocator, files, base_path, null, filter, failures);
}

fn walkDirectoryRecursive(
    io_context: *compat.Context,
    allocator: std.mem.Allocator,
    files: *std.ArrayList([]const u8),
    base_path: []const u8,
    relative_path: ?[]const u8,
    filter: RootFilter,
    failures: *ReadFailures,
) FileDiscoveryError!void {
    const dir_to_open = if (relative_path) |rel| try joinToBase(allocator, base_path, rel) else try allocator.dupe(u8, base_path);
    defer allocator.free(dir_to_open);
    log.debug("walk: open dir {s}", .{dir_to_open});

    var dir = compat.openDir(io_context, dir_to_open, true) catch |err| {
        try failures.add(allocator, dir_to_open, err);
        return;
    };
    defer compat.closeDir(io_context, &dir);

    while (true) {
        const e = (compat.nextDir(io_context, &dir) catch |err| {
            try failures.add(allocator, dir_to_open, err);
            return;
        }) orelse break;
        const is_directory = e.kind == .directory;
        if (!is_directory and !(e.kind == .file and isZigFile(e.name))) continue;
        if (is_directory and shouldIgnoreDir(e.name)) {
            log.debug("walk: skip dir {s}", .{e.name});
            continue;
        }

        const entry_relative = if (relative_path) |rel|
            try std.fmt.allocPrint(allocator, "{s}/{s}", .{ rel, e.name })
        else
            try allocator.dupe(u8, e.name);
        defer allocator.free(entry_relative);

        if (try filter.excludes(allocator, entry_relative, e.name, is_directory)) {
            log.debug("walk: skip excluded {s}", .{entry_relative});
            continue;
        }

        if (is_directory) {
            log.debug("walk: enter dir {s}", .{entry_relative});
            try walkDirectoryRecursive(io_context, allocator, files, base_path, entry_relative, filter, failures);
            continue;
        }

        const file_path = try joinToBase(allocator, base_path, entry_relative);
        errdefer allocator.free(file_path);
        log.debug("walk: found file {s}", .{file_path});
        try files.append(allocator, file_path);
    }
}

/// The path of an entry below the walk root, as the reports show it: without a leading `./`.
fn joinToBase(allocator: std.mem.Allocator, base_path: []const u8, relative_path: []const u8) std.mem.Allocator.Error![]u8 {
    if (std.mem.eql(u8, base_path, ".")) return allocator.dupe(u8, relative_path);
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ base_path, relative_path });
}

fn shouldIgnoreDir(name: []const u8) bool {
    for (ignored_dirs) |ignored| {
        if (std.mem.eql(u8, name, ignored)) {
            return true;
        }
    }
    return false;
}

fn isZigFile(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".zig");
}

pub fn freeDiscoveredFiles(allocator: std.mem.Allocator, files: []const []const u8) void {
    for (files) |file| {
        allocator.free(file);
    }
    allocator.free(files);
}

/// `discoverFiles` for a test where every path can be read.
fn discoverReadable(
    io_context: *compat.Context,
    allocator: std.mem.Allocator,
    paths: []const []const u8,
    exclude_sets: []const ExcludeSet,
) ![]const []const u8 {
    var failures: ReadFailures = .{};
    defer failures.deinit(allocator);
    const files = try discoverFiles(io_context, allocator, paths, exclude_sets, &failures);
    errdefer freeDiscoveredFiles(allocator, files);
    try std.testing.expectEqual(@as(usize, 0), failures.count());
    return files;
}

test "isZigFile" {
    try std.testing.expect(isZigFile("main.zig"));
    try std.testing.expect(isZigFile("path/to/file.zig"));
    try std.testing.expect(!isZigFile("main.c"));
    try std.testing.expect(!isZigFile("main.zig.bak"));
    try std.testing.expect(!isZigFile(""));
}

test "shouldIgnoreDir" {
    try std.testing.expect(shouldIgnoreDir("zig-cache"));
    try std.testing.expect(shouldIgnoreDir(".zig-cache"));
    try std.testing.expect(shouldIgnoreDir("zig-pkg"));
    try std.testing.expect(shouldIgnoreDir("zig-out"));
    try std.testing.expect(shouldIgnoreDir(".zigmod"));
    try std.testing.expect(shouldIgnoreDir(".gyro"));
    try std.testing.expect(!shouldIgnoreDir("src"));
    try std.testing.expect(!shouldIgnoreDir("zig-cache-extra"));
    try std.testing.expect(!shouldIgnoreDir("notzig-cache"));
    try std.testing.expect(!shouldIgnoreDir(".zig-pkg"));
}

test "discoverFiles: explicit files" {
    const allocator = std.testing.allocator;
    const io_context = compat.defaultContext();

    const paths = [_][]const u8{"src/main.zig"};
    const files = try discoverReadable(io_context, allocator, &paths, &.{});
    defer freeDiscoveredFiles(allocator, files);

    try std.testing.expectEqual(@as(usize, 1), files.len);
    try std.testing.expectEqualStrings("src/main.zig", files[0]);
}

test "discoverFiles: walks directory" {
    const allocator = std.testing.allocator;
    const io_context = compat.defaultContext();

    const paths = [_][]const u8{"src"};
    const files = try discoverReadable(io_context, allocator, &paths, &.{});
    defer freeDiscoveredFiles(allocator, files);

    try std.testing.expect(files.len > 0);

    var found_main = false;
    for (files) |f| {
        if (std.mem.endsWith(u8, f, "main.zig")) {
            found_main = true;
            break;
        }
    }
    try std.testing.expect(found_main);
}

test "discoverFiles: empty paths walks current directory" {
    const allocator = std.testing.allocator;
    const io_context = compat.defaultContext();

    const paths = [_][]const u8{};
    // Another process can remove a directory of the project during the walk.
    var failures: ReadFailures = .{};
    defer failures.deinit(allocator);
    const files = try discoverFiles(io_context, allocator, &paths, &.{}, &failures);
    defer freeDiscoveredFiles(allocator, files);

    try std.testing.expect(files.len > 0);
}

test "discoverFiles: non-zig files filtered" {
    const allocator = std.testing.allocator;
    const io_context = compat.defaultContext();

    const paths = [_][]const u8{"."};
    // Another process can remove a directory of the project during the walk.
    var failures: ReadFailures = .{};
    defer failures.deinit(allocator);
    const files = try discoverFiles(io_context, allocator, &paths, &.{}, &failures);
    defer freeDiscoveredFiles(allocator, files);

    for (files) |f| {
        try std.testing.expect(std.mem.endsWith(u8, f, ".zig"));
    }
}

const TestTree = struct {
    dir: compat.TestDir,

    fn init(comptime files: []const []const u8) !TestTree {
        var tree: TestTree = .{ .dir = compat.TestDir.init() };
        errdefer tree.dir.cleanup();
        const allocator = std.testing.allocator;
        const io_context = compat.defaultContext();
        for (files) |file| {
            const full_path = try std.fs.path.join(allocator, &.{ tree.dir.path(), file });
            defer allocator.free(full_path);
            const parent = std.fs.path.dirname(full_path) orelse return error.TestUnexpectedResult;
            try compat.makePath(io_context, parent);
            try compat.writeFile(io_context, full_path, "");
        }
        return tree;
    }

    fn deinit(self: *TestTree) void {
        self.dir.cleanup();
    }

    /// Discovers the files under `sub_path` of the tree and compares them, as paths relative to
    /// the tree root, with `expected`. The order of a directory walk is not defined, so both
    /// sides are sorted.
    fn expectDiscovered(self: *const TestTree, sub_path: []const u8, comptime expected: []const []const u8) !void {
        try self.expectDiscoveredWithExcludes(sub_path, "", &.{}, expected);
    }

    /// As `expectDiscovered`, with exclude patterns whose base directory is `base_sub_path`
    /// of the tree.
    fn expectDiscoveredWithExcludes(
        self: *const TestTree,
        sub_path: []const u8,
        base_sub_path: []const u8,
        comptime pattern_texts: []const []const u8,
        comptime expected: []const []const u8,
    ) !void {
        const allocator = std.testing.allocator;
        const start = try std.fs.path.join(allocator, &.{ self.dir.path(), sub_path });
        defer allocator.free(start);
        const base_dir = try std.fs.path.join(allocator, &.{ self.dir.path(), base_sub_path });
        defer allocator.free(base_dir);

        var patterns: [pattern_texts.len]Pattern = undefined;
        for (pattern_texts, &patterns) |text, *pattern| pattern.* = try Pattern.parse(text);
        const exclude_sets = [_]ExcludeSet{.{ .base_dir = base_dir, .patterns = &patterns }};

        const files = try discoverReadable(compat.defaultContext(), allocator, &.{start}, &exclude_sets);
        defer freeDiscoveredFiles(allocator, files);

        var actual: std.ArrayList([]const u8) = .empty;
        defer actual.deinit(allocator);
        for (files) |file| {
            try actual.append(allocator, file[self.dir.path().len + 1 ..]);
        }
        std.mem.sort([]const u8, actual.items, {}, lessThan);

        var sorted_expected = expected[0..expected.len].*;
        std.mem.sort([]const u8, &sorted_expected, {}, lessThan);

        try std.testing.expectEqual(sorted_expected.len, actual.items.len);
        for (sorted_expected, actual.items) |want, got| {
            try std.testing.expectEqualStrings(want, got);
        }
    }

    fn lessThan(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.lessThan(u8, a, b);
    }
};

const tree_with_build_dirs = [_][]const u8{
    "build.zig",
    "src/main.zig",
    "src/nested/util.zig",
    "src/notes.txt",
    "zig-cache/o/abc/old_options.zig",
    ".zig-cache/o/abc/options.zig",
    ".zig-cache/tmp/scratch.zig",
    "zig-out/gen/generated.zig",
    "zig-pkg/dep-1.0.0/src/root.zig",
    "zig-pkg/dep-1.0.0/build.zig",
    ".zigmod/deps/dep.zig",
    ".gyro/dep/dep.zig",
    "src/zig-pkg/vendored.zig",
    "src/.zig-cache/o/nested_options.zig",
    "zig-pkg-notes/kept.zig",
};

test "discoverFiles: skips build, cache and package directories at any depth" {
    var tree = try TestTree.init(&tree_with_build_dirs);
    defer tree.deinit();

    try tree.expectDiscovered("", &.{
        "build.zig",
        "src/main.zig",
        "src/nested/util.zig",
        "zig-pkg-notes/kept.zig",
    });
}

test "discoverFiles: a directly named ignored directory is analyzed" {
    var tree = try TestTree.init(&tree_with_build_dirs);
    defer tree.deinit();

    try tree.expectDiscovered("zig-pkg", &.{
        "zig-pkg/dep-1.0.0/src/root.zig",
        "zig-pkg/dep-1.0.0/build.zig",
    });
    try tree.expectDiscovered("zig-pkg/dep-1.0.0/src", &.{"zig-pkg/dep-1.0.0/src/root.zig"});
    try tree.expectDiscovered(".zig-cache", &.{
        ".zig-cache/o/abc/options.zig",
        ".zig-cache/tmp/scratch.zig",
    });
    try tree.expectDiscovered("zig-cache", &.{"zig-cache/o/abc/old_options.zig"});
}

const tree_with_work_dirs = [_][]const u8{
    "build.zig",
    "src/main.zig",
    "src/api.gen.zig",
    "src/generated/schema.zig",
    "src/nested/util.zig",
    "src/nested/vendor/dep.zig",
    "src/nested/generated/deep.zig",
    "vendor/lib/a.zig",
    "vendor/lib/vendor/b.zig",
    "vendor/tool/c.zig",
    ".tmp/worktree/src/main.zig",
    "test/fixtures/case.zig",
    "test/unit.zig",
    "tools/vendor.zig",
};

test "discoverFiles: a name pattern excludes directories and files at any depth" {
    var tree = try TestTree.init(&tree_with_work_dirs);
    defer tree.deinit();

    try tree.expectDiscoveredWithExcludes("", "", &.{ ".tmp", "vendor", "*.gen.zig" }, &.{
        "build.zig",
        "src/main.zig",
        "src/generated/schema.zig",
        "src/nested/util.zig",
        "src/nested/generated/deep.zig",
        "test/fixtures/case.zig",
        "test/unit.zig",
        "tools/vendor.zig",
    });
}

test "discoverFiles: a directory-only pattern keeps a file with the same name" {
    var tree = try TestTree.init(&.{ "build/gen.zig", "tools/build", "tools/build.zig", "src/build/x.zig", "src/main.zig" });
    defer tree.deinit();

    try tree.expectDiscoveredWithExcludes("", "", &.{"build/"}, &.{ "tools/build.zig", "src/main.zig" });
    try tree.expectDiscoveredWithExcludes("", "", &.{"build.zig/"}, &.{
        "build/gen.zig",
        "tools/build.zig",
        "src/build/x.zig",
        "src/main.zig",
    });
}

test "discoverFiles: an anchored pattern is relative to the base directory, not to the scanned path" {
    var tree = try TestTree.init(&tree_with_work_dirs);
    defer tree.deinit();

    try tree.expectDiscoveredWithExcludes("", "", &.{ "src/generated", "/vendor", "test/**", ".tmp/" }, &.{
        "build.zig",
        "src/main.zig",
        "src/api.gen.zig",
        "src/nested/util.zig",
        "src/nested/vendor/dep.zig",
        "src/nested/generated/deep.zig",
        "tools/vendor.zig",
    });

    try tree.expectDiscoveredWithExcludes("src", "", &.{ "src/generated", "src/*.gen.zig", "nested" }, &.{
        "src/main.zig",
    });
    try tree.expectDiscoveredWithExcludes("src", "", &.{ "generated/", "/nested" }, &.{
        "src/main.zig",
        "src/api.gen.zig",
        "src/nested/util.zig",
        "src/nested/vendor/dep.zig",
    });

    try tree.expectDiscoveredWithExcludes("", "src", &.{ "generated/schema.zig", "nested/**/dep.zig", "/vendor" }, &.{
        "build.zig",
        "src/main.zig",
        "src/api.gen.zig",
        "src/nested/util.zig",
        "src/nested/generated/deep.zig",
        "vendor/lib/a.zig",
        "vendor/lib/vendor/b.zig",
        "vendor/tool/c.zig",
        ".tmp/worktree/src/main.zig",
        "test/fixtures/case.zig",
        "test/unit.zig",
        "tools/vendor.zig",
    });
}

test "discoverFiles: outside the base directory only name patterns apply" {
    var tree = try TestTree.init(&tree_with_work_dirs);
    defer tree.deinit();

    try tree.expectDiscoveredWithExcludes("vendor", "src", &.{ "vendor/tool", "tool/c.zig", "**/c.zig", "a.zig" }, &.{
        "vendor/lib/vendor/b.zig",
        "vendor/tool/c.zig",
    });
}

test "discoverFiles: a pattern that matches the named path or its parent does not apply inside it" {
    var tree = try TestTree.init(&tree_with_work_dirs);
    defer tree.deinit();

    try tree.expectDiscoveredWithExcludes("vendor", "", &.{"vendor"}, &.{
        "vendor/lib/a.zig",
        "vendor/lib/vendor/b.zig",
        "vendor/tool/c.zig",
    });
    try tree.expectDiscoveredWithExcludes("vendor/lib", "", &.{ "vendor/**", "/vendor/", "tool" }, &.{
        "vendor/lib/a.zig",
        "vendor/lib/vendor/b.zig",
    });
    try tree.expectDiscoveredWithExcludes("vendor", "src", &.{ "vendor", "tool" }, &.{
        "vendor/lib/a.zig",
        "vendor/lib/vendor/b.zig",
    });
    try tree.expectDiscoveredWithExcludes("vendor", "", &.{ "vendor/**/vendor", "vendor/tool" }, &.{
        "vendor/lib/a.zig",
    });
}

test "discoverFiles: a directly named file is analyzed when a pattern matches it" {
    var tree = try TestTree.init(&tree_with_work_dirs);
    defer tree.deinit();

    try tree.expectDiscoveredWithExcludes("src/api.gen.zig", "", &.{ "*.gen.zig", "src/**", "src" }, &.{
        "src/api.gen.zig",
    });
}

test "discoverFiles: patterns of several sets apply together, each from its base directory" {
    const allocator = std.testing.allocator;
    var tree = try TestTree.init(&tree_with_work_dirs);
    defer tree.deinit();

    const src_dir = try std.fs.path.join(allocator, &.{ tree.dir.path(), "src" });
    defer allocator.free(src_dir);
    const root_patterns = [_]Pattern{ try Pattern.parse("vendor"), try Pattern.parse("test/fixtures") };
    const src_patterns = [_]Pattern{ try Pattern.parse("generated/"), try Pattern.parse("/.tmp") };
    const exclude_sets = [_]ExcludeSet{
        .{ .base_dir = tree.dir.path(), .patterns = &root_patterns },
        .{ .base_dir = src_dir, .patterns = &src_patterns },
    };

    const files = try discoverReadable(compat.defaultContext(), allocator, &.{tree.dir.path()}, &exclude_sets);
    defer freeDiscoveredFiles(allocator, files);

    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(allocator);
    for (files) |file| try names.append(allocator, file[tree.dir.path().len + 1 ..]);
    std.mem.sort([]const u8, names.items, {}, TestTree.lessThan);

    const expected = [_][]const u8{
        ".tmp/worktree/src/main.zig",
        "build.zig",
        "src/api.gen.zig",
        "src/main.zig",
        "src/nested/util.zig",
        "test/unit.zig",
        "tools/vendor.zig",
    };
    try std.testing.expectEqual(expected.len, names.items.len);
    for (expected, names.items) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "discoverFiles: paths and base directory relative to the current directory" {
    const allocator = std.testing.allocator;
    const patterns = [_]Pattern{ try Pattern.parse("cli/args.zig"), try Pattern.parse("compat") };
    const exclude_sets = [_]ExcludeSet{.{ .base_dir = "./src", .patterns = &patterns }};

    const files = try discoverReadable(compat.defaultContext(), allocator, &.{ "src/cli", "src/compat" }, &exclude_sets);
    defer freeDiscoveredFiles(allocator, files);

    var found_run = false;
    var found_compat_io = false;
    for (files) |file| {
        try std.testing.expect(!std.mem.eql(u8, file, "src/cli/args.zig"));
        if (std.mem.eql(u8, file, "src/cli/run.zig")) found_run = true;
        if (std.mem.eql(u8, file, "src/compat/zig_0_16/io.zig")) found_compat_io = true;
    }
    try std.testing.expect(found_run);
    try std.testing.expect(found_compat_io);
}

test "discoverFiles: a path that cannot be read does not hide the others" {
    const allocator = std.testing.allocator;
    var failures: ReadFailures = .{};
    defer failures.deinit(allocator);
    const paths = [_][]const u8{ "src/no-such-directory", "src/main.zig", "src/missing.zig" };
    const files = try discoverFiles(compat.defaultContext(), allocator, &paths, &.{}, &failures);
    defer freeDiscoveredFiles(allocator, files);

    try std.testing.expectEqual(@as(usize, 1), files.len);
    try std.testing.expectEqualStrings("src/main.zig", files[0]);
    const unread = failures.sorted();
    try std.testing.expectEqual(@as(usize, 2), unread.len);
    try std.testing.expectEqualStrings("src/missing.zig", unread[0].path);
    try std.testing.expectEqualStrings("src/no-such-directory", unread[1].path);
}
