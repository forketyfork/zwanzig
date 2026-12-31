//! The analyzed files as a set, so that a question about types can follow `@import("x.zig")`
//! from one file into another.

const std = @import("std");
const compat = @import("../compat.zig");
const read_failure = @import("../read_failure.zig");
const syntax = @import("../syntax.zig");
const import_resolver = @import("../analysis/import_resolver.zig");
const bindings_mod = @import("../bindings.zig");
const types = @import("types.zig");

/// Parses a file when it is first reached through an import and keeps it until the end of the
/// run. Files are analyzed in parallel, so several threads may ask for one file at a time.
///
/// Only an import by path is followed. The file behind a package name (`@import("stdx")`) is
/// set by the build script, and a guess by the name of the file could give a wrong type.
pub const Project = struct {
    allocator: std.mem.Allocator,
    io_context: *compat.Context,
    paths: []const []const u8,
    lookup: import_resolver.FileLookup,
    entries: []Entry,
    /// The first error that is not about a file, as an integer; 0 while there is none.
    failure: std.atomic.Value(ErrorInt) = .init(0),

    const ErrorInt = @TypeOf(@intFromError(error.OutOfMemory));

    const Entry = struct {
        mutex: compat.Mutex = compat.initMutex(),
        state: State = .unread,

        const State = union(enum) {
            unread,
            /// The file does not parse.
            unavailable,
            unreadable: anyerror,
            parsed: *Parsed,
        };
    };

    const Parsed = struct {
        content: [:0]const u8,
        tree: std.zig.Ast,
        bindings: bindings_mod.Bindings,
        file: types.File,
    };

    /// `allocator` must be thread-safe, and `paths` must outlive the result.
    pub fn init(allocator: std.mem.Allocator, io_context: *compat.Context, paths: []const []const u8) !Project {
        const current_dir = try compat.currentPathAlloc(io_context, allocator);
        defer allocator.free(current_dir);
        var lookup = try import_resolver.FileLookup.init(allocator, current_dir, paths);
        errdefer lookup.deinit();
        const entries = try allocator.alloc(Entry, paths.len);
        for (entries) |*entry| entry.* = .{};
        return .{
            .allocator = allocator,
            .io_context = io_context,
            .paths = paths,
            .lookup = lookup,
            .entries = entries,
        };
    }

    pub fn deinit(self: *Project) void {
        for (self.entries) |*entry| switch (entry.state) {
            .unread, .unavailable, .unreadable => {},
            .parsed => |parsed| {
                parsed.file.deinit(self.allocator);
                parsed.bindings.deinit();
                parsed.tree.deinit(self.allocator);
                self.allocator.free(parsed.content);
                self.allocator.destroy(parsed);
            },
        };
        self.allocator.free(self.entries);
        self.lookup.deinit();
    }

    /// The place of an analyzed file in the project, or null for a file that is not part of it.
    pub fn locate(self: *Project, path: []const u8) ?Location {
        const index = self.lookup.findFile(path) orelse return null;
        return .{ .project = self, .index = @intCast(index) };
    }

    /// Adds the files that could not be read. The types that such a file declares were unknown
    /// to the checks of the files that import it. Call it when no other thread uses the project.
    pub fn addReadFailures(self: *const Project, allocator: std.mem.Allocator, failures: *read_failure.ReadFailures) read_failure.RunError!void {
        for (self.entries, self.paths) |entry, path| switch (entry.state) {
            .unreadable => |cause| try failures.add(allocator, path, cause),
            .unread, .unavailable, .parsed => {},
        };
    }

    /// The first error that kept a file from being loaded and is not about the file, such as the
    /// lack of memory. The caller must not present the run as complete.
    pub fn firstFailure(self: *const Project) ?anyerror {
        const code = self.failure.load(.acquire);
        return if (code == 0) null else @errorFromInt(code);
    }

    /// The file with its bindings, or null when it does not parse or cannot be read.
    pub fn fileAt(self: *Project, index: usize) ?*const types.File {
        return self.load(index) catch |err| {
            _ = self.failure.cmpxchgStrong(0, @intFromError(err), .release, .monotonic);
            return null;
        };
    }

    fn load(self: *Project, index: usize) !?*const types.File {
        const entry = &self.entries[index];
        try compat.lockMutex(&entry.mutex, self.io_context);
        defer compat.unlockMutex(&entry.mutex, self.io_context);

        switch (entry.state) {
            .unread => {},
            .unavailable, .unreadable => return null,
            .parsed => |parsed| return &parsed.file,
        }
        entry.state = .unavailable;
        const content = read_failure.readSource(self.io_context, self.allocator, self.paths[index]) catch |err| {
            try read_failure.endIfNotAboutFile(err);
            entry.state = .{ .unreadable = err };
            return null;
        };
        const parsed = try self.parse(index, content) orelse return null;
        entry.state = .{ .parsed = parsed };
        return &parsed.file;
    }

    /// Takes ownership of `content`.
    fn parse(self: *Project, index: usize, content: [:0]const u8) !?*Parsed {
        const allocator = self.allocator;
        errdefer allocator.free(content);

        var tree = (try syntax.parse(allocator, content)).tree;
        errdefer tree.deinit(allocator);
        if (tree.errors.len != 0) {
            tree.deinit(allocator);
            allocator.free(content);
            return null;
        }

        const parsed = try allocator.create(Parsed);
        errdefer allocator.destroy(parsed);
        parsed.content = content;
        parsed.tree = tree;
        parsed.bindings = try bindings_mod.Bindings.init(allocator, &parsed.tree);
        errdefer parsed.bindings.deinit();
        parsed.file = try types.File.init(allocator, &parsed.tree, &parsed.bindings, .{
            .project = self,
            .index = @intCast(index),
        });
        return parsed;
    }
};

/// A file of a project.
pub const Location = struct {
    project: *Project,
    index: u32,

    /// The analyzed file that `@import(import_path)` in this file names.
    pub fn importedFile(self: Location, import_path: []const u8) ?*const types.File {
        const index = self.project.lookup.resolvePathImport(self.project.paths[self.index], import_path) orelse return null;
        return self.project.fileAt(index);
    }

    /// The analyzed files that a package named `name` can have as its root. The build script sets
    /// the root, so this is a guess by the name of the file. It is good for the question which
    /// files an import may use, and not for the type of a value.
    pub fn packageFiles(self: Location, name: []const u8) import_resolver.FileList {
        return self.project.lookup.filesWithPackageName(name);
    }

    pub fn eql(self: Location, other: Location) bool {
        return self.project == other.project and self.index == other.index;
    }
};

test "an import by path resolves among the files of the project" {
    const allocator = std.testing.allocator;
    const paths = [_][]const u8{
        "test/fixtures/cross_file/main.zig",
        "test/fixtures/cross_file/library.zig",
    };
    var project = try Project.init(allocator, compat.defaultContext(), &paths);
    defer project.deinit();

    const main = project.locate(paths[0]) orelse return error.TestUnexpectedResult;
    const library = main.importedFile("library.zig") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), library.location.?.index);
    try std.testing.expectEqual(library, main.importedFile("./library.zig").?);

    try std.testing.expectEqual(null, main.importedFile("library"));
    try std.testing.expectEqual(null, main.importedFile("missing.zig"));
    try std.testing.expectEqual(null, project.locate("test/fixtures/cross_file/other.zig"));
    try std.testing.expectEqual(null, project.firstFailure());
}

test "a file that cannot be read is reported and leaves its types unknown" {
    const paths = [_][]const u8{ "test/fixtures/cross_file/main.zig", "test/fixtures/cross_file/absent.zig" };
    var project = try Project.init(std.testing.allocator, compat.defaultContext(), &paths);
    defer project.deinit();

    const main = project.locate(paths[0]) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(null, main.importedFile("absent.zig"));
    try std.testing.expectEqual(null, project.firstFailure());

    var failures: read_failure.ReadFailures = .{};
    defer failures.deinit(std.testing.allocator);
    try project.addReadFailures(std.testing.allocator, &failures);
    try std.testing.expectEqual(@as(usize, 1), failures.count());
    try std.testing.expectEqualStrings(paths[1], failures.sorted()[0].path);
    try std.testing.expectEqual(error.FileNotFound, failures.sorted()[0].cause);
}
