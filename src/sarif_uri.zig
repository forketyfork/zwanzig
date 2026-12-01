//! SARIF `artifactLocation` objects.
//!
//! The `uri` of an artifact location is a URI reference, not a filesystem path: `#` and `?` in a file name
//! would otherwise start a fragment or a query, and a viewer could not open the file.

const std = @import("std");

/// Writes `{"uri": "<path as a relative URI reference>"}`. Every byte that is neither an unreserved character
/// nor a `/` is percent-encoded, so `:` in the first segment cannot be read as a scheme either.
pub fn writeArtifactLocation(jw: *std.json.Stringify, path: []const u8) !void {
    try jw.beginObject();
    try jw.objectField("uri");
    try jw.beginWriteRaw();
    try jw.writer.writeByte('"');
    for (path) |byte| {
        if (isUriSafe(byte)) {
            try jw.writer.writeByte(byte);
        } else {
            try jw.writer.print("%{X:0>2}", .{byte});
        }
    }
    try jw.writer.writeByte('"');
    jw.endWriteRaw();
    try jw.endObject();
}

fn isUriSafe(byte: u8) bool {
    return switch (byte) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~', '/' => true,
        else => false,
    };
}

fn artifactLocationJson(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var jw: std.json.Stringify = .{ .writer = &output.writer };
    try writeArtifactLocation(&jw, path);
    return output.toOwnedSlice();
}

test "a plain relative path is written as it is" {
    const json = try artifactLocationJson(std.testing.allocator, "src/rules/main.zig");
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings("{\"uri\":\"src/rules/main.zig\"}", json);
}

test "characters that a URI reference reserves are percent-encoded" {
    const json = try artifactLocationJson(std.testing.allocator, "src/broken#1?.zig");
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings("{\"uri\":\"src/broken%231%3F.zig\"}", json);
}

test "a colon, a space and non-ASCII bytes are percent-encoded" {
    const json = try artifactLocationJson(std.testing.allocator, "a:b c/\u{e9}.zig");
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings("{\"uri\":\"a%3Ab%20c/%C3%A9.zig\"}", json);
}
