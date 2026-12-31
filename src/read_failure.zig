//! Reading of source files, and the files that cannot be read.
//!
//! One file must not end the run: a file can vanish after the scan of its directory, or be
//! closed to the user. The run analyzes the other files, names the ones that it could not
//! read, and fails, because it could not check everything that it was asked to check.

const std = @import("std");
const compat = @import("compat.zig");
const sarif_uri = @import("sarif_uri.zig");

/// Far above the size of any source file. The parser of Zig could take 4 GiB, but `std` reads a
/// file with one system call, and some systems reject a call for 2 GiB or more.
const max_source_size = 1024 * 1024 * 1024;

/// Reads a source file. The caller frees `content.len + 1` bytes: the sentinel counts.
pub fn readSource(io_context: *compat.Context, allocator: std.mem.Allocator, path: []const u8) ![:0]u8 {
    return compat.readFileAlloc(io_context, allocator, path, max_source_size);
}

/// An error that says nothing about the file that is read. It ends the run.
pub const RunError = error{ OutOfMemory, Canceled };

/// Returns an error that ends the run, and nothing when `err` is about the file.
pub fn endIfNotAboutFile(err: anyerror) RunError!void {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => {},
    };
}

pub const ReadFailure = struct {
    /// A file, or a directory that could not be scanned.
    path: []u8,
    cause: anyerror,

    pub fn message(self: ReadFailure) []const u8 {
        return switch (self.cause) {
            error.FileNotFound => "no such file or directory",
            error.AccessDenied, error.PermissionDenied => "access denied",
            error.StreamTooLong, error.FileTooBig => "larger than 1 GiB",
            else => |err| @errorName(err),
        };
    }

    pub fn writeJsonValue(self: ReadFailure, jw: *std.json.Stringify) !void {
        try jw.beginObject();
        try jw.objectField("file");
        try jw.write(self.path);
        try jw.objectField("message");
        try jw.write(self.message());
        try jw.endObject();
    }

    /// A SARIF `toolExecutionNotification` (SARIF 2.1.0, 3.58) of level `error`.
    pub fn writeSarifNotification(self: ReadFailure, jw: *std.json.Stringify) !void {
        try jw.beginObject();
        try jw.objectField("level");
        try jw.write("error");
        try jw.objectField("message");
        try jw.beginObject();
        try jw.objectField("text");
        try jw.print("\"cannot read the file: {s}\"", .{self.message()});
        try jw.endObject();
        try jw.objectField("descriptor");
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write("read-error");
        try jw.endObject();
        try jw.objectField("locations");
        try jw.beginArray();
        try jw.beginObject();
        try jw.objectField("physicalLocation");
        try jw.beginObject();
        try jw.objectField("artifactLocation");
        try sarif_uri.writeArtifactLocation(jw, self.path);
        try jw.endObject(); // physicalLocation
        try jw.endObject(); // location
        try jw.endArray(); // locations
        try jw.endObject();
    }

    fn lessThan(_: void, a: ReadFailure, b: ReadFailure) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }
};

/// The paths that could not be read, each once: several passes read the same file.
pub const ReadFailures = struct {
    items: std.ArrayList(ReadFailure) = .empty,

    pub fn deinit(self: *ReadFailures, allocator: std.mem.Allocator) void {
        for (self.items.items) |failure| allocator.free(failure.path);
        self.items.deinit(allocator);
        self.* = undefined;
    }

    /// Returns `cause` when it is not about the file.
    pub fn add(self: *ReadFailures, allocator: std.mem.Allocator, path: []const u8, cause: anyerror) RunError!void {
        try endIfNotAboutFile(cause);
        for (self.items.items) |known| {
            if (std.mem.eql(u8, known.path, path)) return;
        }
        const owned_path = try allocator.dupe(u8, path);
        errdefer allocator.free(owned_path);
        try self.items.append(allocator, .{ .path = owned_path, .cause = cause });
    }

    pub fn count(self: ReadFailures) usize {
        return self.items.items.len;
    }

    /// The failures in path order. The files are read in parallel, so the order of collection
    /// is not stable.
    pub fn sorted(self: *ReadFailures) []const ReadFailure {
        std.mem.sort(ReadFailure, self.items.items, {}, ReadFailure.lessThan);
        return self.items.items;
    }
};

test "an error that is not about the file is returned, not listed" {
    var failures: ReadFailures = .{};
    defer failures.deinit(std.testing.allocator);
    try std.testing.expectError(error.Canceled, failures.add(std.testing.allocator, "a.zig", error.Canceled));
    try std.testing.expectError(error.OutOfMemory, failures.add(std.testing.allocator, "a.zig", error.OutOfMemory));
    try std.testing.expectEqual(@as(usize, 0), failures.count());
}

test "a path is listed once, in path order" {
    const allocator = std.testing.allocator;
    var failures: ReadFailures = .{};
    defer failures.deinit(allocator);
    try failures.add(allocator, "b.zig", error.FileNotFound);
    try failures.add(allocator, "a.zig", error.StreamTooLong);
    try failures.add(allocator, "b.zig", error.AccessDenied);

    const sorted = failures.sorted();
    try std.testing.expectEqual(@as(usize, 2), sorted.len);
    try std.testing.expectEqualStrings("a.zig", sorted[0].path);
    try std.testing.expect(std.mem.indexOf(u8, sorted[0].message(), "1 GiB") != null);
    try std.testing.expectEqualStrings("no such file or directory", sorted[1].message());
}
