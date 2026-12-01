//! Detects a project that is written for another Zig release than the embedded frontend.
//!
//! zwanzig embeds the parser of the Zig release that builds it. Analyzing a project of
//! another release gives wrong or missing reports without any other sign, so the CLI reads
//! `minimum_zig_version` from the `build.zig.zon` that governs each analyzed file and warns
//! when its minor version differs.

const std = @import("std");
const compat = @import("compat.zig");

const manifest_name = "build.zig.zon";
const field_name = "minimum_zig_version";
const max_manifest_size = 1024 * 1024;
/// How many directories above a file are searched for the manifest.
const max_search_depth = 16;
/// Warnings for more manifests than this are summarized, so that a workspace of many
/// mismatching projects does not flood the terminal.
const max_listed_manifests = 5;
const releases_url = "https://github.com/forketyfork/zwanzig/releases/latest";

pub fn frontendDiffers(declared: std.SemanticVersion, embedded: std.SemanticVersion) bool {
    return declared.major != embedded.major or declared.minor != embedded.minor;
}

/// Finds the text of the root `.minimum_zig_version = "..."` field of a `build.zig.zon`.
/// Returns null when the manifest has no such field, and an error when the field does not
/// hold a plain string. The result borrows from `manifest`.
///
/// Zig's tokenizer finds the field, so comments, whitespace and one-line manifests do not
/// matter. The std ZON parser is not used: its API is different in each supported release.
pub fn findMinimumZigVersion(manifest: [:0]const u8) error{InvalidVersion}!?[]const u8 {
    var tokenizer = std.zig.Tokenizer.init(manifest);
    var depth: usize = 0;
    var previous_was_period = false;
    while (true) {
        const token = tokenizer.next();
        switch (token.tag) {
            .eof => return null,
            .l_brace => depth += 1,
            .r_brace => depth -|= 1,
            .identifier => if (previous_was_period and depth == 1 and
                std.mem.eql(u8, manifest[token.loc.start..token.loc.end], field_name))
            {
                const equals = tokenizer.next();
                const value = tokenizer.next();
                if (equals.tag != .equal or value.tag != .string_literal) return error.InvalidVersion;
                const quoted = manifest[value.loc.start..value.loc.end];
                const text = quoted[1 .. quoted.len - 1];
                if (std.mem.indexOfScalar(u8, text, '\\') != null) return error.InvalidVersion;
                return text;
            },
            else => {},
        }
        previous_was_period = token.tag == .period;
    }
}

fn parseVersion(text: []const u8) !std.SemanticVersion {
    return std.SemanticVersion.parse(text);
}

/// The supported Zig release with this minor version, for naming the release archive.
fn supportedRelease(declared: std.SemanticVersion) ?std.SemanticVersion {
    for (compat.supported_zig_versions) |supported| {
        if (supported.major == declared.major and supported.minor == declared.minor) return supported;
    }
    return null;
}

pub const Mismatch = struct {
    /// The directory of the `build.zig.zon`.
    manifest_dir: []const u8,
    /// The `minimum_zig_version` text of the manifest. `declared` borrows from it.
    declared_text: []const u8,
    declared: std.SemanticVersion,
};

pub fn writeWarning(
    writer: *std.Io.Writer,
    mismatch: Mismatch,
    embedded: std.SemanticVersion,
) std.Io.Writer.Error!void {
    try writer.print(
        "warning: {s}{s}{s} declares minimum_zig_version {s}, but this zwanzig embeds the Zig {f} frontend.\n",
        .{
            mismatch.manifest_dir,
            if (std.mem.endsWith(u8, mismatch.manifest_dir, "/")) "" else "/",
            manifest_name,
            mismatch.declared_text,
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

const Manifest = struct {
    dir: []const u8,
    /// Null when the manifest has no `minimum_zig_version`.
    declared_text: ?[]const u8,
    /// Set when the manifest cannot be read or its version is invalid.
    problem: ?[]const u8,
};

/// Finds the `build.zig.zon` that governs each file: the one in its directory or the nearest
/// one above it. Each directory is looked up once, whatever the number of files in it.
const ManifestFinder = struct {
    io_context: *compat.Context,
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    manifests: std.ArrayList(Manifest) = .empty,
    /// Directory to the index of its governing manifest, null when there is none.
    governing: std.StringHashMapUnmanaged(?usize) = .empty,

    fn governingManifest(self: *ManifestFinder, dir: []const u8, depth: usize) !?usize {
        if (self.governing.get(dir)) |known| return known;

        var result: ?usize = try self.readManifest(dir);
        if (result == null and depth < max_search_depth) {
            if (try parentDirectory(self.arena, dir)) |parent| {
                result = try self.governingManifest(parent, depth + 1);
            }
        }
        try self.governing.put(self.arena, try self.arena.dupe(u8, dir), result);
        return result;
    }

    /// Returns the index of the manifest in `dir`, or null when `dir` has none.
    fn readManifest(self: *ManifestFinder, dir: []const u8) !?usize {
        const path = try std.fs.path.join(self.arena, &.{ dir, manifest_name });
        const content = compat.readFileAlloc(self.io_context, self.allocator, path, max_manifest_size) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return null,
            else => return try self.addManifest(dir, null, @errorName(err)),
        };
        defer self.allocator.free(content.ptr[0 .. content.len + 1]);

        const invalid = "minimum_zig_version is not a valid version";
        const text = findMinimumZigVersion(content) catch return try self.addManifest(dir, null, invalid);
        const owned_text = if (text) |value| try self.arena.dupe(u8, value) else null;
        if (owned_text) |value| {
            _ = parseVersion(value) catch return try self.addManifest(dir, null, invalid);
        }
        return try self.addManifest(dir, owned_text, null);
    }

    fn addManifest(self: *ManifestFinder, dir: []const u8, text: ?[]const u8, problem: ?[]const u8) !usize {
        try self.manifests.append(self.arena, .{
            .dir = try self.arena.dupe(u8, dir),
            .declared_text = text,
            .problem = problem,
        });
        return self.manifests.items.len - 1;
    }
};

/// The directory above `dir`. A relative directory continues with `..` after `.`, so the
/// search can leave the working directory.
fn parentDirectory(allocator: std.mem.Allocator, dir: []const u8) !?[]const u8 {
    if (std.mem.eql(u8, std.fs.path.basename(dir), "..")) return try std.fs.path.join(allocator, &.{ dir, ".." });
    if (std.fs.path.dirname(dir)) |parent| return parent;
    if (std.fs.path.isAbsolute(dir)) return null;
    if (std.mem.eql(u8, dir, ".")) return "..";
    return ".";
}

/// Prints a warning for each manifest that governs a file in `files` and declares another
/// frontend than `embedded` or cannot be read. Returns the number of warnings printed.
pub fn warnOnMismatch(
    io_context: *compat.Context,
    allocator: std.mem.Allocator,
    files: []const []const u8,
    embedded: std.SemanticVersion,
    writer: *std.Io.Writer,
) !usize {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();

    var finder: ManifestFinder = .{
        .io_context = io_context,
        .allocator = allocator,
        .arena = arena_state.allocator(),
    };
    var used: std.ArrayList(usize) = .empty;
    for (files) |file| {
        const dir = std.fs.path.dirname(file) orelse ".";
        const index = (try finder.governingManifest(dir, 0)) orelse continue;
        if (std.mem.indexOfScalar(usize, used.items, index) == null) {
            try used.append(finder.arena, index);
        }
    }
    std.mem.sort(usize, used.items, {}, std.sort.asc(usize));

    var count: usize = 0;
    var suppressed: usize = 0;
    for (used.items) |index| {
        const manifest = finder.manifests.items[index];
        const warns = if (manifest.problem != null) true else blk: {
            const text = manifest.declared_text orelse break :blk false;
            break :blk frontendDiffers(try parseVersion(text), embedded);
        };
        if (!warns) continue;
        if (count == max_listed_manifests) {
            suppressed += 1;
            continue;
        }
        count += 1;
        if (manifest.problem) |problem| {
            try writer.print("warning: cannot check the Zig version of {s}/{s}: {s}\n", .{ manifest.dir, manifest_name, problem });
        } else if (manifest.declared_text) |text| {
            try writeWarning(writer, .{
                .manifest_dir = manifest.dir,
                .declared_text = text,
                .declared = try parseVersion(text),
            }, embedded);
        }
    }
    if (suppressed > 0) {
        try writer.print("warning: {d} more {s} files declare another Zig version or cannot be read.\n", .{ suppressed, manifest_name });
        count += 1;
    }
    return count;
}

fn expectVersionText(manifest: [:0]const u8, expected: ?[]const u8) !void {
    const actual = try findMinimumZigVersion(manifest);
    if (expected) |text| {
        try std.testing.expectEqualStrings(text, actual orelse return error.TestUnexpectedResult);
    } else {
        try std.testing.expect(actual == null);
    }
}

test "findMinimumZigVersion reads the field" {
    try expectVersionText(
        \\.{
        \\    .name = .demo,
        \\    .version = "0.0.1",
        \\    .minimum_zig_version = "0.17.1",
        \\    .paths = .{""},
        \\}
    , "0.17.1");
}

test "findMinimumZigVersion reads a one-line manifest and a value on the next line" {
    try expectVersionText(".{ .name = .demo, .minimum_zig_version = \"0.17.1\" }", "0.17.1");
    try expectVersionText(".{\n    .minimum_zig_version =\n        \"0.16.0\",\n}\n", "0.16.0");
}

test "findMinimumZigVersion accepts a dev version and CRLF line ends" {
    try expectVersionText(".{\r\n    .minimum_zig_version = \"0.16.0-dev.2+abc123\",\r\n}\r\n", "0.16.0-dev.2+abc123");
}

test "findMinimumZigVersion returns null without the field" {
    try expectVersionText(".{ .name = .demo }", null);
}

test "findMinimumZigVersion ignores a comment and a field of a nested struct" {
    try expectVersionText(
        \\.{
        \\    // .minimum_zig_version = "0.17.1",
        \\    .name = .demo,
        \\    .dependencies = .{
        \\        .dep = .{ .minimum_zig_version = "0.14.0" },
        \\    },
        \\}
    , null);
}

test "findMinimumZigVersion rejects a value that is not a plain string" {
    try std.testing.expectError(
        error.InvalidVersion,
        findMinimumZigVersion(".{\n    .minimum_zig_version = 17,\n}\n"),
    );
    try std.testing.expectError(
        error.InvalidVersion,
        findMinimumZigVersion(".{ .minimum_zig_version = \"0.\\x31\" }"),
    );
}

test "frontendDiffers compares the minor version only" {
    const embedded: std.SemanticVersion = .{ .major = 0, .minor = 16, .patch = 0 };
    try std.testing.expect(!frontendDiffers(.{ .major = 0, .minor = 16, .patch = 3 }, embedded));
    try std.testing.expect(frontendDiffers(.{ .major = 0, .minor = 17, .patch = 1 }, embedded));
    try std.testing.expect(frontendDiffers(.{ .major = 0, .minor = 15, .patch = 2 }, embedded));
}

fn warningText(allocator: std.mem.Allocator, declared_text: []const u8, embedded: std.SemanticVersion) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try writeWarning(&out.writer, .{
        .manifest_dir = "proj",
        .declared_text = declared_text,
        .declared = try parseVersion(declared_text),
    }, embedded);
    return out.toOwnedSlice();
}

test "the warning names both versions and the matching release archive" {
    const text = try warningText(std.testing.allocator, "0.17.0", .{ .major = 0, .minor = 15, .patch = 2 });
    defer std.testing.allocator.free(text);

    try std.testing.expect(std.mem.indexOf(u8, text, "proj/build.zig.zon declares minimum_zig_version 0.17.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Zig 0.15.2 frontend") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "zwanzig-<version>-zig-0.17.1-<platform>") != null);
}

test "the warning lists the supported releases for a Zig version that has none" {
    const text = try warningText(std.testing.allocator, "0.14.1", .{ .major = 0, .minor = 16, .patch = 0 });
    defer std.testing.allocator.free(text);

    try std.testing.expect(std.mem.indexOf(u8, text, "No zwanzig release embeds the Zig 0.14 frontend") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "0.15.2, 0.16.0, 0.17.1") != null);
}

const TestProject = struct {
    allocator: std.mem.Allocator,
    io_context: compat.Context,
    dir: compat.TestDir,

    fn init(allocator: std.mem.Allocator) !TestProject {
        return .{
            .allocator = allocator,
            .io_context = try compat.Context.init(allocator, 1),
            .dir = compat.TestDir.init(),
        };
    }

    fn deinit(self: *TestProject) void {
        self.dir.cleanup();
        self.io_context.deinit();
    }

    fn makeDirectory(self: *TestProject, relative: []const u8) !void {
        const path = try std.fs.path.join(self.allocator, &.{ self.dir.path(), relative });
        defer self.allocator.free(path);
        try compat.makePath(&self.io_context, path);
    }

    /// Writes the manifest of `directory`, which is relative to the project directory.
    fn writeManifest(self: *TestProject, directory: []const u8, minimum: ?[]const u8) !void {
        const name = try std.fs.path.join(self.allocator, &.{ directory, manifest_name });
        defer self.allocator.free(name);
        const content = if (minimum) |version|
            try std.fmt.allocPrint(self.allocator, ".{{ .name = .demo, .minimum_zig_version = \"{s}\" }}\n", .{version})
        else
            try self.allocator.dupe(u8, ".{ .name = .demo }\n");
        defer self.allocator.free(content);
        try self.dir.writeFile(name, content);
    }

    /// Warnings for the given files, which are relative to the project directory.
    fn warnings(self: *TestProject, files: []const []const u8, embedded: std.SemanticVersion) ![]u8 {
        var paths: std.ArrayList([]const u8) = .empty;
        defer {
            for (paths.items) |path| self.allocator.free(path);
            paths.deinit(self.allocator);
        }
        for (files) |file| {
            try paths.append(self.allocator, try std.fs.path.join(self.allocator, &.{ self.dir.path(), file }));
        }
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        _ = try warnOnMismatch(&self.io_context, self.allocator, paths.items, embedded, &out.writer);
        return out.toOwnedSlice();
    }
};

const embedded_016: std.SemanticVersion = .{ .major = 0, .minor = 16, .patch = 0 };

test "a project that declares another minor version gets one warning" {
    var project = try TestProject.init(std.testing.allocator);
    defer project.deinit();
    try project.writeManifest("", "0.17.1");
    try project.makeDirectory("src");

    const text = try project.warnings(&.{ "main.zig", "src/a.zig", "src/b.zig" }, embedded_016);
    defer std.testing.allocator.free(text);

    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "warning:"));
    try std.testing.expect(std.mem.indexOf(u8, text, "minimum_zig_version 0.17.1") != null);
}

test "a project of the embedded minor version gets no warning" {
    var project = try TestProject.init(std.testing.allocator);
    defer project.deinit();
    try project.writeManifest("", "0.16.3");

    const text = try project.warnings(&.{"main.zig"}, embedded_016);
    defer std.testing.allocator.free(text);

    try std.testing.expectEqualStrings("", text);
}

test "a manifest without minimum_zig_version gets no warning" {
    var project = try TestProject.init(std.testing.allocator);
    defer project.deinit();
    try project.writeManifest("", null);

    const text = try project.warnings(&.{"main.zig"}, embedded_016);
    defer std.testing.allocator.free(text);

    try std.testing.expectEqualStrings("", text);
}

test "the manifest of a parent directory governs a nested file" {
    var project = try TestProject.init(std.testing.allocator);
    defer project.deinit();
    try project.writeManifest("", "0.17.1");
    try project.makeDirectory("src/deep");

    const text = try project.warnings(&.{"src/deep/a.zig"}, embedded_016);
    defer std.testing.allocator.free(text);

    try std.testing.expect(std.mem.indexOf(u8, text, "minimum_zig_version 0.17.1") != null);
}

test "a nested project is checked against its own manifest" {
    var project = try TestProject.init(std.testing.allocator);
    defer project.deinit();
    try project.writeManifest("", "0.16.0");
    try project.makeDirectory("tools/gen");
    try project.writeManifest("tools/gen", "0.15.2");

    const text = try project.warnings(&.{ "main.zig", "tools/gen/gen.zig" }, embedded_016);
    defer std.testing.allocator.free(text);

    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "warning:"));
    try std.testing.expect(std.mem.indexOf(u8, text, "tools/gen/build.zig.zon declares minimum_zig_version 0.15.2") != null);
}

test "a workspace without a manifest of its own checks the manifests of its projects" {
    var project = try TestProject.init(std.testing.allocator);
    defer project.deinit();
    try project.makeDirectory("a");
    try project.makeDirectory("b");
    try project.writeManifest("a", "0.17.1");
    try project.writeManifest("b", "0.15.2");

    const text = try project.warnings(&.{ "a/x.zig", "a/y.zig", "b/z.zig" }, embedded_016);
    defer std.testing.allocator.free(text);

    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "warning:"));
    try std.testing.expect(std.mem.indexOf(u8, text, "0.17.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "0.15.2") != null);
}

test "warnings for many manifests are summarized" {
    var project = try TestProject.init(std.testing.allocator);
    defer project.deinit();
    const count = max_listed_manifests + 2;
    var owned: [count][]u8 = undefined;
    var files: [count][]const u8 = undefined;
    var made: usize = 0;
    defer for (owned[0..made]) |file| std.testing.allocator.free(file);
    for (0..count) |i| {
        var directory_buffer: [16]u8 = undefined;
        const directory = try std.fmt.bufPrint(&directory_buffer, "p{d}", .{i});
        try project.makeDirectory(directory);
        try project.writeManifest(directory, "0.17.1");
        owned[i] = try std.fmt.allocPrint(std.testing.allocator, "{s}/x.zig", .{directory});
        files[i] = owned[i];
        made += 1;
    }

    const text = try project.warnings(&files, embedded_016);
    defer std.testing.allocator.free(text);

    try std.testing.expectEqual(@as(usize, max_listed_manifests + 1), std.mem.count(u8, text, "warning:"));
    try std.testing.expect(std.mem.indexOf(u8, text, "2 more build.zig.zon files") != null);
}

test "an invalid minimum_zig_version is reported" {
    var project = try TestProject.init(std.testing.allocator);
    defer project.deinit();
    try project.writeManifest("", "soon");

    const text = try project.warnings(&.{"main.zig"}, embedded_016);
    defer std.testing.allocator.free(text);

    try std.testing.expect(std.mem.indexOf(u8, text, "cannot check the Zig version") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "not a valid version") != null);
}

test "a dev version in a mismatching manifest is printed whole" {
    var project = try TestProject.init(std.testing.allocator);
    defer project.deinit();
    try project.writeManifest("", "0.17.0-dev.2+abc123");

    const text = try project.warnings(&.{"main.zig"}, embedded_016);
    defer std.testing.allocator.free(text);

    try std.testing.expect(std.mem.indexOf(u8, text, "minimum_zig_version 0.17.0-dev.2+abc123,") != null);
}

fn expectParent(arena: std.mem.Allocator, dir: []const u8, expected: ?[]const u8) !void {
    const actual = try parentDirectory(arena, dir);
    if (expected) |parent| {
        try std.testing.expectEqualStrings(parent, actual orelse return error.TestUnexpectedResult);
    } else {
        try std.testing.expect(actual == null);
    }
}

test "a relative directory is searched upward past the working directory" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try expectParent(arena, "a/b", "a");
    try expectParent(arena, "a", ".");
    try expectParent(arena, ".", "..");
    try expectParent(arena, "..", "../..");
    try expectParent(arena, "../..", "../../..");
    try expectParent(arena, "/", null);
    try expectParent(arena, "/a", "/");
}
