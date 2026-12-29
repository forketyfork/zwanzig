//! Builds the exclude patterns of a run from the `exclude` key of the config file and the
//! `--exclude` flags. Both lists apply. The patterns of the config file are relative to the
//! directory of that file, the patterns of the command line to the current directory.

const std = @import("std");
const path_exclude = @import("../path_exclude.zig");

const ExcludeSet = path_exclude.ExcludeSet;
const Pattern = path_exclude.Pattern;

/// Where a pattern comes from, for the error message.
pub const Origin = union(enum) {
    exclude_flag,
    /// The payload is the path of the config file.
    config_file: []const u8,
};

pub const InvalidPattern = struct {
    text: []const u8,
    reason: path_exclude.PatternError,
    origin: Origin,
};

pub const Excludes = struct {
    /// The patterns of the config file, then the patterns of the command line.
    patterns: []const Pattern,
    config_pattern_count: usize,
    config_dir: []const u8,

    pub fn deinit(self: Excludes, allocator: std.mem.Allocator) void {
        allocator.free(self.patterns);
    }

    pub fn sets(self: *const Excludes) [2]ExcludeSet {
        return .{
            .{ .base_dir = self.config_dir, .patterns = self.patterns[0..self.config_pattern_count] },
            .{ .base_dir = ".", .patterns = self.patterns[self.config_pattern_count..] },
        };
    }
};

pub const BuildResult = union(enum) {
    excludes: Excludes,
    /// The first pattern that does not parse.
    invalid: InvalidPattern,
};

/// Parses the patterns. The result borrows `config_path` and the pattern texts.
pub fn build(
    allocator: std.mem.Allocator,
    config_path: []const u8,
    config_patterns: []const []const u8,
    cli_patterns: []const []const u8,
) error{OutOfMemory}!BuildResult {
    const patterns = try allocator.alloc(Pattern, config_patterns.len + cli_patterns.len);

    for (config_patterns, patterns[0..config_patterns.len]) |text, *pattern| {
        pattern.* = Pattern.parse(text) catch |reason| {
            allocator.free(patterns);
            return .{ .invalid = .{ .text = text, .reason = reason, .origin = .{ .config_file = config_path } } };
        };
    }
    for (cli_patterns, patterns[config_patterns.len..]) |text, *pattern| {
        pattern.* = Pattern.parse(text) catch |reason| {
            allocator.free(patterns);
            return .{ .invalid = .{ .text = text, .reason = reason, .origin = .exclude_flag } };
        };
    }

    return .{ .excludes = .{
        .patterns = patterns,
        .config_pattern_count = config_patterns.len,
        .config_dir = std.fs.path.dirname(config_path) orelse ".",
    } };
}

pub fn writeInvalidPattern(writer: *std.Io.Writer, invalid: InvalidPattern) std.Io.Writer.Error!void {
    try writer.print("Error: invalid exclude pattern '{s}' in ", .{invalid.text});
    switch (invalid.origin) {
        .exclude_flag => try writer.writeAll("--exclude"),
        .config_file => |config_path| try writer.print("\"exclude\" of {s}", .{config_path}),
    }
    try writer.print(": {s}\n", .{path_exclude.describeError(invalid.reason)});
}

fn expectExcludes(result: BuildResult) !Excludes {
    return switch (result) {
        .excludes => |excludes| excludes,
        .invalid => error.TestUnexpectedInvalidPattern,
    };
}

test "build: config patterns are relative to the config file, --exclude patterns to the current directory" {
    const allocator = std.testing.allocator;
    const excludes = try expectExcludes(try build(allocator, "ci/lint/zwanzig.json", &.{ "vendor", "gen/" }, &.{"src/tmp"}));
    defer excludes.deinit(allocator);

    const sets = excludes.sets();
    try std.testing.expectEqualStrings("ci/lint", sets[0].base_dir);
    try std.testing.expectEqual(@as(usize, 2), sets[0].patterns.len);
    try std.testing.expectEqualStrings("vendor", sets[0].patterns[0].body);
    try std.testing.expectEqualStrings("gen", sets[0].patterns[1].body);
    try std.testing.expect(sets[0].patterns[1].directory_only);

    try std.testing.expectEqualStrings(".", sets[1].base_dir);
    try std.testing.expectEqual(@as(usize, 1), sets[1].patterns.len);
    try std.testing.expectEqualStrings("src/tmp", sets[1].patterns[0].body);
}

test "build: a config file in the current directory has the current directory as base" {
    const allocator = std.testing.allocator;
    const excludes = try expectExcludes(try build(allocator, ".zwanzig.json", &.{"vendor"}, &.{}));
    defer excludes.deinit(allocator);

    const sets = excludes.sets();
    try std.testing.expectEqualStrings(".", sets[0].base_dir);
    try std.testing.expectEqual(@as(usize, 1), sets[0].patterns.len);
    try std.testing.expectEqual(@as(usize, 0), sets[1].patterns.len);
}

fn expectInvalid(
    expected_message: []const u8,
    config_patterns: []const []const u8,
    cli_patterns: []const []const u8,
) !void {
    const allocator = std.testing.allocator;
    const invalid = switch (try build(allocator, "conf/zwanzig.json", config_patterns, cli_patterns)) {
        .excludes => |excludes| {
            excludes.deinit(allocator);
            return error.TestExpectedInvalidPattern;
        },
        .invalid => |invalid| invalid,
    };

    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try writeInvalidPattern(&output.writer, invalid);
    try std.testing.expectEqualStrings(expected_message, output.written());
}

test "build: an invalid pattern is reported with its origin and the reason" {
    try expectInvalid(
        "Error: invalid exclude pattern 'src//gen' in \"exclude\" of conf/zwanzig.json: the pattern has an empty path segment\n",
        &.{ "vendor", "src//gen" },
        &.{"../x"},
    );
    try expectInvalid(
        "Error: invalid exclude pattern '../x' in --exclude: '..' is not allowed\n",
        &.{"vendor"},
        &.{ "ok", "../x" },
    );
    try expectInvalid(
        "Error: invalid exclude pattern '' in --exclude: the pattern is empty\n",
        &.{},
        &.{""},
    );
}
