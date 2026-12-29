//! Exclude patterns for the directory scan: the `exclude` key of the config file and the
//! `--exclude` flag. docs/USAGE.md describes the pattern language for the user.

const std = @import("std");
const builtin = @import("builtin");

/// A pattern is written with `/`. On Windows `\` separates segments too, in patterns and in
/// the paths that are matched; elsewhere a `\` in a pattern is rejected.
pub const separators = if (builtin.os.tag == .windows) "/\\" else "/";

pub const PatternError = error{
    Empty,
    EmptySegment,
    DotSegment,
    ParentSegment,
    DoubleStarInName,
    Negation,
    CharacterClass,
    Backslash,
};

pub fn describeError(err: PatternError) []const u8 {
    return switch (err) {
        PatternError.Empty => "the pattern is empty",
        PatternError.EmptySegment => "the pattern has an empty path segment",
        PatternError.DotSegment => "'.' is only allowed as a leading './'",
        PatternError.ParentSegment => "'..' is not allowed",
        PatternError.DoubleStarInName => "'**' must be a whole path segment",
        PatternError.Negation => "a leading '!' is not supported",
        PatternError.CharacterClass => "'[' and ']' are not supported",
        PatternError.Backslash => "use '/' to separate path segments",
    };
}

/// A directory entry that the scan found, as the patterns see it.
pub const Entry = struct {
    name: []const u8,
    /// Path from the base directory of the pattern set to the entry, with the name of the
    /// entry as the last segment. Null when the entry is not below the base directory.
    path_from_base: ?[]const u8,
    is_directory: bool,
};

pub const Pattern = struct {
    /// The segments of the pattern, without the leading `./` or `/` and the trailing `/`.
    body: []const u8,
    /// An anchored pattern is matched against the path from the base directory. A pattern
    /// that is not anchored is one name and is matched against the entry name at any depth.
    anchored: bool,
    directory_only: bool,

    pub fn parse(text: []const u8) PatternError!Pattern {
        if (text.len == 0) return PatternError.Empty;
        if (text[0] == '!') return PatternError.Negation;
        for (text) |char| {
            switch (char) {
                '[', ']' => return PatternError.CharacterClass,
                '\\' => if (builtin.os.tag != .windows) return PatternError.Backslash,
                else => {},
            }
        }

        var body = text;
        var anchored = false;
        while (body.len >= 2 and body[0] == '.' and isSeparator(body[1])) {
            body = body[2..];
            anchored = true;
        }
        if (body.len > 0 and isSeparator(body[0])) {
            body = body[1..];
            anchored = true;
        }
        const directory_only = body.len > 0 and isSeparator(body[body.len - 1]);
        if (directory_only) body = body[0 .. body.len - 1];
        if (body.len == 0) return PatternError.Empty;

        var segment_count: usize = 0;
        var segments = std.mem.splitAny(u8, body, separators);
        while (segments.next()) |segment| {
            segment_count += 1;
            if (segment.len == 0) return PatternError.EmptySegment;
            if (std.mem.eql(u8, segment, ".")) return PatternError.DotSegment;
            if (std.mem.eql(u8, segment, "..")) return PatternError.ParentSegment;
            if (std.mem.indexOf(u8, segment, "**") != null and !isDoubleStar(segment)) {
                return PatternError.DoubleStarInName;
            }
        }

        return .{
            .body = body,
            .anchored = anchored or segment_count > 1,
            .directory_only = directory_only,
        };
    }

    pub fn matches(self: Pattern, entry: Entry) bool {
        if (self.directory_only and !entry.is_directory) return false;
        if (!self.anchored) return matchName(self.body, entry.name);
        const path = entry.path_from_base orelse return false;
        return matchSegments(self.body, path);
    }
};

fn isSeparator(char: u8) bool {
    return std.mem.indexOfScalar(u8, separators, char) != null;
}

fn isDoubleStar(segment: []const u8) bool {
    return std.mem.eql(u8, segment, "**");
}

const Split = struct {
    first: []const u8,
    /// Null when `first` is the last segment.
    rest: ?[]const u8,
};

fn splitFirstSegment(path: []const u8) Split {
    const end = std.mem.indexOfAny(u8, path, separators) orelse return .{ .first = path, .rest = null };
    return .{ .first = path[0..end], .rest = path[end + 1 ..] };
}

/// Matches the segments of `pattern` against all segments of `path`. An empty `path` has no
/// segment. `**` stands for any number of segments, but for at least one when it ends the
/// pattern: `vendor/**` matches all that is in `vendor`, not `vendor`.
fn matchSegments(pattern: []const u8, path: []const u8) bool {
    const pattern_split = splitFirstSegment(pattern);

    if (isDoubleStar(pattern_split.first)) {
        const pattern_rest = pattern_split.rest orelse return path.len > 0;
        var remaining = path;
        while (true) {
            if (matchSegments(pattern_rest, remaining)) return true;
            if (remaining.len == 0) return false;
            remaining = splitFirstSegment(remaining).rest orelse "";
        }
    }

    if (path.len == 0) return false;
    const path_split = splitFirstSegment(path);
    if (!matchName(pattern_split.first, path_split.first)) return false;
    const pattern_rest = pattern_split.rest orelse return path_split.rest == null;
    return matchSegments(pattern_rest, path_split.rest orelse "");
}

/// Matches one path segment: `*` stands for any run of characters, `?` for one character.
fn matchName(pattern: []const u8, name: []const u8) bool {
    var pattern_index: usize = 0;
    var name_index: usize = 0;
    var star_index: ?usize = null;
    var star_name_index: usize = 0;

    while (name_index < name.len) {
        if (pattern_index < pattern.len and pattern[pattern_index] == '*') {
            star_index = pattern_index;
            star_name_index = name_index;
            pattern_index += 1;
        } else if (pattern_index < pattern.len and
            (pattern[pattern_index] == '?' or pattern[pattern_index] == name[name_index]))
        {
            pattern_index += 1;
            name_index += 1;
        } else if (star_index) |star| {
            pattern_index = star + 1;
            star_name_index += 1;
            name_index = star_name_index;
        } else {
            return false;
        }
    }
    while (pattern_index < pattern.len and pattern[pattern_index] == '*') pattern_index += 1;
    return pattern_index == pattern.len;
}

/// The patterns of one origin. The config file and the command line have separate sets,
/// because their anchored patterns are relative to different directories.
pub const ExcludeSet = struct {
    /// The directory that anchored patterns are relative to, as a path that is absolute or
    /// relative to the current directory.
    base_dir: []const u8,
    patterns: []const Pattern,
};

/// Returns the path from the directory `base` to `path`: an empty string when they are the
/// same, null when `path` is not below `base`. Both must be absolute and resolved, as
/// `std.fs.path.resolve` returns them.
pub fn pathFromBase(base: []const u8, path: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, path, base)) return null;
    const rest = path[base.len..];
    if (rest.len == 0) return rest;
    if (isSeparator(rest[0])) return rest[1..];
    // A file system root keeps its separator: `/` is the base of `/src`.
    if (base.len > 0 and isSeparator(base[base.len - 1])) return rest;
    return null;
}

fn expectParse(text: []const u8, body: []const u8, anchored: bool, directory_only: bool) !void {
    const pattern = try Pattern.parse(text);
    try std.testing.expectEqualStrings(body, pattern.body);
    try std.testing.expectEqual(anchored, pattern.anchored);
    try std.testing.expectEqual(directory_only, pattern.directory_only);
}

test "Pattern.parse: a single name is not anchored, a path is" {
    try expectParse("vendor", "vendor", false, false);
    try expectParse(".tmp", ".tmp", false, false);
    try expectParse("*.gen.zig", "*.gen.zig", false, false);
    try expectParse("vendor/", "vendor", false, true);
    try expectParse("src/generated", "src/generated", true, false);
    try expectParse("src/generated/", "src/generated", true, true);
    try expectParse("**/fixtures", "**/fixtures", true, false);
    try expectParse("test/**", "test/**", true, false);
}

test "Pattern.parse: a leading slash or ./ anchors a single name" {
    try expectParse("/vendor", "vendor", true, false);
    try expectParse("./vendor", "vendor", true, false);
    try expectParse("././vendor/", "vendor", true, true);
    try expectParse("./src/gen", "src/gen", true, false);
}

test "Pattern.parse: invalid patterns" {
    try std.testing.expectError(PatternError.Empty, Pattern.parse(""));
    try std.testing.expectError(PatternError.Empty, Pattern.parse("/"));
    try std.testing.expectError(PatternError.Empty, Pattern.parse("./"));
    try std.testing.expectError(PatternError.EmptySegment, Pattern.parse("src//gen"));
    try std.testing.expectError(PatternError.EmptySegment, Pattern.parse("//src"));
    try std.testing.expectError(PatternError.EmptySegment, Pattern.parse("src//"));
    try std.testing.expectError(PatternError.DotSegment, Pattern.parse("."));
    try std.testing.expectError(PatternError.DotSegment, Pattern.parse("src/./gen"));
    try std.testing.expectError(PatternError.ParentSegment, Pattern.parse(".."));
    try std.testing.expectError(PatternError.ParentSegment, Pattern.parse("../vendor"));
    try std.testing.expectError(PatternError.ParentSegment, Pattern.parse("src/../vendor"));
    try std.testing.expectError(PatternError.DoubleStarInName, Pattern.parse("src/gen**"));
    try std.testing.expectError(PatternError.DoubleStarInName, Pattern.parse("**.zig"));
    try std.testing.expectError(PatternError.DoubleStarInName, Pattern.parse("src/***"));
    try std.testing.expectError(PatternError.Negation, Pattern.parse("!src"));
    try std.testing.expectError(PatternError.CharacterClass, Pattern.parse("src/[ab].zig"));
    try std.testing.expectError(PatternError.CharacterClass, Pattern.parse("gen].zig"));
}

test "Pattern.parse: backslash" {
    if (builtin.os.tag == .windows) {
        try expectParse("src\\generated\\", "src\\generated", true, true);
        try expectParse(".\\vendor", "vendor", true, false);
    } else {
        try std.testing.expectError(PatternError.Backslash, Pattern.parse("src\\generated"));
    }
}

const EntryKind = enum { file, directory };

fn expectMatch(expected: bool, pattern_text: []const u8, path: []const u8, kind: EntryKind) !void {
    const pattern = try Pattern.parse(pattern_text);
    const entry: Entry = .{
        .name = std.fs.path.basename(path),
        .path_from_base = path,
        .is_directory = kind == .directory,
    };
    if (pattern.matches(entry) != expected) {
        std.debug.print("pattern '{s}' on '{s}': expected {}\n", .{ pattern_text, path, expected });
        return error.TestUnexpectedResult;
    }
}

test "Pattern.matches: a name matches at any depth, files and directories" {
    try expectMatch(true, "vendor", "vendor", .directory);
    try expectMatch(true, "vendor", "src/lib/vendor", .directory);
    try expectMatch(true, "vendor", "vendor", .file);
    try expectMatch(true, "generated.zig", "src/a/generated.zig", .file);
    try expectMatch(false, "vendor", "vendor2", .directory);
    try expectMatch(false, "vendor", "src/vendor/lib", .directory);
    try expectMatch(false, "vendor", "Vendor", .directory);
}

test "Pattern.matches: a trailing slash matches directories only" {
    try expectMatch(true, "build/", "build", .directory);
    try expectMatch(true, "build/", "tools/build", .directory);
    try expectMatch(false, "build/", "build", .file);
    try expectMatch(true, "tools/build/", "tools/build", .directory);
    try expectMatch(false, "tools/build/", "tools/build", .file);
}

test "Pattern.matches: * and ? stay inside one segment" {
    try expectMatch(true, "*.gen.zig", "src/api.gen.zig", .file);
    try expectMatch(true, "*.gen.zig", ".gen.zig", .file);
    try expectMatch(false, "*.gen.zig", "src/api.zig", .file);
    try expectMatch(true, "*_test.zig", "a_test.zig", .file);
    try expectMatch(true, "a*b*c", "aXbYbZc", .file);
    try expectMatch(false, "a*b*c", "aXbYbZ", .file);
    try expectMatch(true, "v?", "v1", .directory);
    try expectMatch(false, "v?", "v", .directory);
    try expectMatch(false, "v?", "v10", .directory);
    try expectMatch(true, "src/*/gen", "src/api/gen", .directory);
    try expectMatch(false, "src/*/gen", "src/api/v1/gen", .directory);
    try expectMatch(false, "src/*", "src/api/gen", .directory);
    try expectMatch(true, "src/*.zig", "src/main.zig", .file);
    try expectMatch(false, "src/*.zig", "src/cli/run.zig", .file);
}

test "Pattern.matches: an anchored pattern matches the whole path from the base" {
    try expectMatch(true, "src/generated", "src/generated", .directory);
    try expectMatch(false, "src/generated", "lib/src/generated", .directory);
    try expectMatch(false, "src/generated", "src/generated/api.zig", .file);
    try expectMatch(false, "src/generated", "src", .directory);
    try expectMatch(true, "/vendor", "vendor", .directory);
    try expectMatch(false, "/vendor", "src/vendor", .directory);
    try expectMatch(true, "./vendor", "vendor", .directory);
    try expectMatch(false, "./vendor", "src/vendor", .directory);
}

test "Pattern.matches: ** stands for any number of segments" {
    try expectMatch(true, "**/fixtures", "fixtures", .directory);
    try expectMatch(true, "**/fixtures", "test/fixtures", .directory);
    try expectMatch(true, "**/fixtures", "a/b/c/fixtures", .directory);
    try expectMatch(false, "**/fixtures", "fixtures/a.zig", .file);
    try expectMatch(true, "src/**/gen.zig", "src/gen.zig", .file);
    try expectMatch(true, "src/**/gen.zig", "src/a/b/gen.zig", .file);
    try expectMatch(false, "src/**/gen.zig", "lib/a/gen.zig", .file);
    try expectMatch(true, "test/**", "test/a.zig", .file);
    try expectMatch(true, "test/**", "test/a/b", .directory);
    try expectMatch(false, "test/**", "test", .directory);
    try expectMatch(false, "test/**", "tests/a.zig", .file);
    try expectMatch(true, "a/**/b/**/c", "a/b/c", .file);
    try expectMatch(true, "a/**/b/**/c", "a/x/b/y/z/c", .file);
    try expectMatch(false, "a/**/b/**/c", "a/x/c", .file);
    try expectMatch(true, "**", "anything", .file);
    try expectMatch(true, "**/*.gen.zig", "src/api.gen.zig", .file);
    try expectMatch(true, "test/**/", "test/a", .directory);
    try expectMatch(false, "test/**/", "test/a.zig", .file);
}

test "Pattern.matches: an entry outside the base matches only by name" {
    const outside: Entry = .{ .name = "vendor", .path_from_base = null, .is_directory = true };
    try std.testing.expect((try Pattern.parse("vendor")).matches(outside));
    try std.testing.expect((try Pattern.parse("v*/")).matches(outside));
    try std.testing.expect(!(try Pattern.parse("/vendor")).matches(outside));
    try std.testing.expect(!(try Pattern.parse("**/vendor")).matches(outside));
}

test "pathFromBase" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try std.testing.expectEqualStrings("", pathFromBase("/proj", "/proj").?);
    try std.testing.expectEqualStrings("src", pathFromBase("/proj", "/proj/src").?);
    try std.testing.expectEqualStrings("src/cli", pathFromBase("/proj", "/proj/src/cli").?);
    try std.testing.expectEqualStrings("proj/src", pathFromBase("/", "/proj/src").?);
    try std.testing.expectEqual(@as(?[]const u8, null), pathFromBase("/proj", "/project"));
    try std.testing.expectEqual(@as(?[]const u8, null), pathFromBase("/proj", "/other/proj"));
    try std.testing.expectEqual(@as(?[]const u8, null), pathFromBase("/proj/src", "/proj"));
}
