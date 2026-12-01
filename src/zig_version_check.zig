//! Detects a project that is written for another Zig release than the embedded frontend.
//!
//! zwanzig embeds the parser of the Zig release that builds it. Analyzing a project of
//! another release gives wrong or missing reports without any other sign, so the CLI reads
//! `minimum_zig_version` from the `build.zig.zon` of the analyzed project and warns when its
//! minor version differs.

const std = @import("std");
const compat = @import("compat.zig");

const manifest_name = "build.zig.zon";
const field_name = ".minimum_zig_version";
const max_manifest_size = 1024 * 1024;
/// How many directories above the analyzed path are searched for the manifest.
const max_search_depth = 16;
const releases_url = "https://github.com/forketyfork/zwanzig/releases/latest";

pub const Mismatch = struct {
    /// The `minimum_zig_version` of the project.
    declared: std.SemanticVersion,
    /// The directory of the `build.zig.zon` that declares it.
    manifest_dir: []const u8,
};

pub fn frontendDiffers(declared: std.SemanticVersion, embedded: std.SemanticVersion) bool {
    return declared.major != embedded.major or declared.minor != embedded.minor;
}

/// Reads the top-level `.minimum_zig_version = "..."` of a `build.zig.zon`. Returns null when
/// the manifest has no such field and an error when its value is not a Zig version.
///
/// This scans lines instead of parsing ZON: the std ZON parser has a different API in each
/// supported Zig release, and `zig fmt` keeps the field on a line of its own.
pub fn parseMinimumZigVersion(manifest: []const u8) error{InvalidVersion}!?std.SemanticVersion {
    var lines = std.mem.splitScalar(u8, manifest, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (!std.mem.startsWith(u8, line, field_name)) continue;

        var rest = std.mem.trimStart(u8, line[field_name.len..], " \t");
        if (!std.mem.startsWith(u8, rest, "=")) continue;
        rest = std.mem.trimStart(u8, rest[1..], " \t");
        if (!std.mem.startsWith(u8, rest, "\"")) return error.InvalidVersion;
        const close = std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse return error.InvalidVersion;
        return std.SemanticVersion.parse(rest[1..close]) catch return error.InvalidVersion;
    }
    return null;
}

/// The supported Zig release with this minor version, for naming the release archive.
fn supportedRelease(declared: std.SemanticVersion) ?std.SemanticVersion {
    for (compat.supported_zig_versions) |supported| {
        if (supported.major == declared.major and supported.minor == declared.minor) return supported;
    }
    return null;
}

pub fn writeWarning(
    writer: *std.Io.Writer,
    mismatch: Mismatch,
    embedded: std.SemanticVersion,
) std.Io.Writer.Error!void {
    try writer.print(
        "warning: {s}{s}{s} declares minimum_zig_version {f}, but this zwanzig embeds the Zig {f} frontend.\n",
        .{
            mismatch.manifest_dir,
            if (mismatch.manifest_dir.len > 0 and !std.mem.endsWith(u8, mismatch.manifest_dir, "/")) "/" else "",
            manifest_name,
            mismatch.declared,
            embedded,
        },
    );
    try writer.writeAll("  Files written for another Zig release may not parse or may be analyzed wrongly.\n");
    if (supportedRelease(mismatch.declared)) |release| {
        try writer.print(
            "  Use the release archive built with Zig {f} (zwanzig-<version>-zig-{f}-<platform>): {s}\n",
            .{ release, release, releases_url },
        );
    } else {
        try writer.print(
            "  No zwanzig release embeds the Zig {d}.{d} frontend; supported releases: ",
            .{ mismatch.declared.major, mismatch.declared.minor },
        );
        for (compat.supported_zig_versions, 0..) |supported, index| {
            try writer.print("{s}{f}", .{ if (index == 0) "" else ", ", supported });
        }
        try writer.writeAll(".\n");
    }
}

const SearchResult = union(enum) {
    /// No `build.zig.zon` in the path or its parent directories.
    none,
    /// The directory holds the manifest; `version` is null when it declares no minimum.
    found: struct { dir: []u8, version: ?std.SemanticVersion },
    /// The manifest of this directory could not be read or has no valid version.
    unreadable: struct { dir: []u8, reason: []const u8 },
};

/// Looks for the `build.zig.zon` that governs `path` (a file or directory): the one in its
/// directory or the nearest one above it. Caller frees the directory in the result.
fn findManifest(
    io_context: *compat.Context,
    allocator: std.mem.Allocator,
    path: []const u8,
) !SearchResult {
    var dir_buf: std.ArrayList(u8) = .empty;
    defer dir_buf.deinit(allocator);

    const kind = compat.stat(io_context, path) catch |err| switch (err) {
        error.FileNotFound => return .none,
        else => return err,
    };
    const start = if (kind == .directory) path else std.fs.path.dirname(path) orelse ".";
    try dir_buf.appendSlice(allocator, start);

    var depth: usize = 0;
    while (depth <= max_search_depth) : (depth += 1) {
        const manifest_path = try std.fs.path.join(allocator, &.{ dir_buf.items, manifest_name });
        defer allocator.free(manifest_path);

        if (compat.readFileAlloc(io_context, allocator, manifest_path, max_manifest_size)) |content| {
            defer allocator.free(content.ptr[0 .. content.len + 1]);
            const dir = try allocator.dupe(u8, dir_buf.items);
            errdefer allocator.free(dir);
            const version = parseMinimumZigVersion(content) catch
                return .{ .unreadable = .{ .dir = dir, .reason = "minimum_zig_version is not a valid version" } };
            return .{ .found = .{ .dir = dir, .version = version } };
        } else |err| switch (err) {
            error.FileNotFound, error.NotDir => {},
            else => {
                const dir = try allocator.dupe(u8, dir_buf.items);
                return .{ .unreadable = .{ .dir = dir, .reason = @errorName(err) } };
            },
        }

        try dir_buf.appendSlice(allocator, std.fs.path.sep_str ++ "..");
    }
    return .none;
}

/// Prints one warning to `writer` for each distinct declared version that differs from the
/// embedded frontend, and a note for a manifest that cannot be read. Returns the number of
/// warnings printed.
pub fn warnOnMismatch(
    io_context: *compat.Context,
    allocator: std.mem.Allocator,
    paths: []const []const u8,
    embedded: std.SemanticVersion,
    writer: *std.Io.Writer,
) !usize {
    var warned: std.ArrayList(std.SemanticVersion) = .empty;
    defer warned.deinit(allocator);
    var count: usize = 0;

    for (paths) |path| {
        const result = try findManifest(io_context, allocator, path);
        switch (result) {
            .none => {},
            .found => |found| {
                defer allocator.free(found.dir);
                const declared = found.version orelse continue;
                if (!frontendDiffers(declared, embedded)) continue;
                if (alreadyWarned(warned.items, declared)) continue;
                try warned.append(allocator, declared);
                try writeWarning(writer, .{ .declared = declared, .manifest_dir = found.dir }, embedded);
                count += 1;
            },
            .unreadable => |unreadable| {
                defer allocator.free(unreadable.dir);
                try writer.print(
                    "warning: cannot check the Zig version of {s}: {s}\n",
                    .{ unreadable.dir, unreadable.reason },
                );
                count += 1;
            },
        }
    }
    return count;
}

fn alreadyWarned(warned: []const std.SemanticVersion, declared: std.SemanticVersion) bool {
    for (warned) |previous| {
        if (previous.major == declared.major and previous.minor == declared.minor) return true;
    }
    return false;
}

test "parseMinimumZigVersion reads the field" {
    const manifest =
        \\.{
        \\    .name = .demo,
        \\    .version = "0.0.1",
        \\    .minimum_zig_version = "0.17.1",
        \\    .paths = .{""},
        \\}
    ;
    const version = (try parseMinimumZigVersion(manifest)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 17), version.minor);
    try std.testing.expectEqual(@as(usize, 1), version.patch);
}

test "parseMinimumZigVersion accepts a dev version and CRLF line ends" {
    const manifest = ".{\r\n    .minimum_zig_version = \"0.16.0-dev.2+abc123\",\r\n}\r\n";
    const version = (try parseMinimumZigVersion(manifest)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 16), version.minor);
}

test "parseMinimumZigVersion returns null without the field" {
    try std.testing.expect((try parseMinimumZigVersion(".{ .name = .demo }")) == null);
}

test "parseMinimumZigVersion ignores a commented-out field" {
    const manifest =
        \\.{
        \\    // .minimum_zig_version = "0.17.1",
        \\    .name = .demo,
        \\}
    ;
    try std.testing.expect((try parseMinimumZigVersion(manifest)) == null);
}

test "parseMinimumZigVersion rejects a value that is not a version" {
    try std.testing.expectError(
        error.InvalidVersion,
        parseMinimumZigVersion(".{\n    .minimum_zig_version = \"latest\",\n}\n"),
    );
    try std.testing.expectError(
        error.InvalidVersion,
        parseMinimumZigVersion(".{\n    .minimum_zig_version = 17,\n}\n"),
    );
}

test "frontendDiffers compares the minor version only" {
    const embedded: std.SemanticVersion = .{ .major = 0, .minor = 16, .patch = 0 };
    try std.testing.expect(!frontendDiffers(.{ .major = 0, .minor = 16, .patch = 3 }, embedded));
    try std.testing.expect(frontendDiffers(.{ .major = 0, .minor = 17, .patch = 1 }, embedded));
    try std.testing.expect(frontendDiffers(.{ .major = 0, .minor = 15, .patch = 2 }, embedded));
}

fn warningText(allocator: std.mem.Allocator, mismatch: Mismatch, embedded: std.SemanticVersion) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try writeWarning(&out.writer, mismatch, embedded);
    return out.toOwnedSlice();
}

test "the warning names both versions and the matching release archive" {
    const text = try warningText(std.testing.allocator, .{
        .declared = .{ .major = 0, .minor = 17, .patch = 0 },
        .manifest_dir = "proj",
    }, .{ .major = 0, .minor = 15, .patch = 2 });
    defer std.testing.allocator.free(text);

    try std.testing.expect(std.mem.indexOf(u8, text, "proj/build.zig.zon declares minimum_zig_version 0.17.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Zig 0.15.2 frontend") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "zwanzig-<version>-zig-0.17.1-<platform>") != null);
}

test "the warning lists the supported releases for a Zig version that has none" {
    const text = try warningText(std.testing.allocator, .{
        .declared = .{ .major = 0, .minor = 14, .patch = 1 },
        .manifest_dir = ".",
    }, .{ .major = 0, .minor = 16, .patch = 0 });
    defer std.testing.allocator.free(text);

    try std.testing.expect(std.mem.indexOf(u8, text, "No zwanzig release embeds the Zig 0.14 frontend") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "0.15.2, 0.16.0, 0.17.1") != null);
}

fn warnOnTestProject(
    allocator: std.mem.Allocator,
    dir: *compat.TestDir,
    relative: []const u8,
    embedded: std.SemanticVersion,
) ![]u8 {
    var io_context = try compat.Context.init(allocator, 1);
    defer io_context.deinit();
    const path = try std.fs.path.join(allocator, &.{ dir.path(), relative });
    defer allocator.free(path);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    _ = try warnOnMismatch(&io_context, allocator, &.{path}, embedded, &out.writer);
    return out.toOwnedSlice();
}

test "a project that declares another minor version gets one warning" {
    const allocator = std.testing.allocator;
    var dir = compat.TestDir.init();
    defer dir.cleanup();
    try dir.writeFile("build.zig.zon", ".{ .name = .demo,\n    .minimum_zig_version = \"0.17.1\",\n}\n");
    try dir.writeFile("main.zig", "pub fn main() void {}\n");

    const embedded: std.SemanticVersion = .{ .major = 0, .minor = 15, .patch = 2 };
    const text = try warnOnTestProject(allocator, &dir, "main.zig", embedded);
    defer allocator.free(text);

    try std.testing.expect(std.mem.indexOf(u8, text, "minimum_zig_version 0.17.1") != null);
}

test "a project of the embedded minor version gets no warning" {
    const allocator = std.testing.allocator;
    var dir = compat.TestDir.init();
    defer dir.cleanup();
    try dir.writeFile("build.zig.zon", ".{ .name = .demo,\n    .minimum_zig_version = \"0.16.0\",\n}\n");
    try dir.writeFile("main.zig", "pub fn main() void {}\n");

    const text = try warnOnTestProject(allocator, &dir, "main.zig", .{ .major = 0, .minor = 16, .patch = 0 });
    defer allocator.free(text);

    try std.testing.expectEqualStrings("", text);
}

test "a manifest without minimum_zig_version gets no warning" {
    const allocator = std.testing.allocator;
    var dir = compat.TestDir.init();
    defer dir.cleanup();
    try dir.writeFile("build.zig.zon", ".{ .name = .demo }\n");
    try dir.writeFile("main.zig", "pub fn main() void {}\n");

    const text = try warnOnTestProject(allocator, &dir, "main.zig", .{ .major = 0, .minor = 16, .patch = 0 });
    defer allocator.free(text);

    try std.testing.expectEqualStrings("", text);
}

test "the manifest of a parent directory governs a nested path" {
    const allocator = std.testing.allocator;
    var dir = compat.TestDir.init();
    defer dir.cleanup();
    try dir.writeFile("build.zig.zon", ".{ .name = .demo,\n    .minimum_zig_version = \"0.17.1\",\n}\n");
    const nested = try std.fs.path.join(allocator, &.{ dir.path(), "src", "deep" });
    defer allocator.free(nested);
    var io_context = try compat.Context.init(allocator, 1);
    defer io_context.deinit();
    try compat.makePath(&io_context, nested);
    try dir.writeFile("src/deep/a.zig", "pub fn a() void {}\n");

    const text = try warnOnTestProject(allocator, &dir, "src/deep/a.zig", .{ .major = 0, .minor = 16, .patch = 0 });
    defer allocator.free(text);

    try std.testing.expect(std.mem.indexOf(u8, text, "minimum_zig_version 0.17.1") != null);
}

test "an invalid minimum_zig_version is reported" {
    const allocator = std.testing.allocator;
    var dir = compat.TestDir.init();
    defer dir.cleanup();
    try dir.writeFile("build.zig.zon", ".{ .name = .demo,\n    .minimum_zig_version = \"soon\",\n}\n");
    try dir.writeFile("main.zig", "pub fn main() void {}\n");

    const text = try warnOnTestProject(allocator, &dir, "main.zig", .{ .major = 0, .minor = 16, .patch = 0 });
    defer allocator.free(text);

    try std.testing.expect(std.mem.indexOf(u8, text, "cannot check the Zig version") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "not a valid version") != null);
}
