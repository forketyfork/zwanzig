//! The lines of the analyzed files, for the output formats that show a line or count the
//! characters in it. Each file is read and indexed once.

const std = @import("std");
const compat = @import("compat.zig");
const diagnostic_mod = @import("diagnostic.zig");

const Location = diagnostic_mod.Location;
const LocationMapper = diagnostic_mod.LocationMapper;
const SourceRange = diagnostic_mod.SourceRange;

pub const SourceLines = struct {
    allocator: std.mem.Allocator,
    io_context: *compat.Context,
    files: std.StringHashMapUnmanaged(File) = .empty,

    const File = struct {
        content: [:0]const u8,
        /// Holds the offset at which each line starts.
        mapper: LocationMapper,

        fn deinit(self: *File, allocator: std.mem.Allocator) void {
            self.mapper.deinit();
            allocator.free(self.content);
        }
    };

    pub fn init(allocator: std.mem.Allocator, io_context: *compat.Context) SourceLines {
        return .{ .allocator = allocator, .io_context = io_context };
    }

    pub fn deinit(self: *SourceLines) void {
        var entries = self.files.iterator();
        while (entries.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(self.allocator);
        }
        self.files.deinit(self.allocator);
    }

    /// Gives the content of `file_path` without reading a file.
    pub fn add(self: *SourceLines, file_path: []const u8, content: []const u8) !void {
        const owned = try self.allocator.allocSentinel(u8, content.len, 0);
        errdefer self.allocator.free(owned);
        @memcpy(owned, content);
        _ = try self.put(file_path, owned);
    }

    /// The line without its line ending, or null when the file has no line with this number.
    pub fn line(self: *SourceLines, file_path: []const u8, line_number: usize) !?[]const u8 {
        const file = try self.load(file_path);
        const offsets = file.mapper.line_offsets;
        if (line_number == 0 or line_number > offsets.len) return null;
        const start = offsets[line_number - 1];
        var end = if (line_number < offsets.len) offsets[line_number] - 1 else file.content.len;
        if (end > start and file.content[end - 1] == '\r') end -= 1;
        return file.content[start..end];
    }

    /// The range with columns that count Unicode code points instead of bytes.
    pub fn inCodePoints(self: *SourceLines, file_path: []const u8, range: SourceRange) !SourceRange {
        return SourceRange.init(
            try self.locationInCodePoints(file_path, range.start),
            try self.locationInCodePoints(file_path, range.end),
        );
    }

    fn locationInCodePoints(self: *SourceLines, file_path: []const u8, location: Location) !Location {
        const text = try self.line(file_path, location.line) orelse return location;
        const bytes_before = location.column - 1;
        const in_line = @min(bytes_before, text.len);
        // A column after the end of the line counts its line ending, one byte for each column.
        return Location.init(location.line, 1 + codePointCount(text[0..in_line]) + (bytes_before - in_line));
    }

    fn load(self: *SourceLines, file_path: []const u8) !File {
        if (self.files.get(file_path)) |file| return file;

        // The parser counts offsets in `u32`, so no analyzed file is larger.
        const content = try compat.readFileAlloc(self.io_context, self.allocator, file_path, std.math.maxInt(u32));
        errdefer self.allocator.free(content.ptr[0 .. content.len + 1]);
        return self.put(file_path, content);
    }

    /// Takes ownership of `content` when it succeeds.
    fn put(self: *SourceLines, file_path: []const u8, content: [:0]const u8) !File {
        var mapper = try LocationMapper.init(self.allocator, content);
        errdefer mapper.deinit();
        const key = try self.allocator.dupe(u8, file_path);
        errdefer self.allocator.free(key);
        const file: File = .{ .content = content, .mapper = mapper };
        try self.files.putNoClobber(self.allocator, key, file);
        return file;
    }
};

/// The number of Unicode code points that start in `text`.
pub fn codePointCount(text: []const u8) usize {
    var count: usize = 0;
    for (text) |byte| {
        if (byte & 0xC0 != 0x80) count += 1;
    }
    return count;
}

test "lines come without their line endings" {
    var lines = SourceLines.init(std.testing.allocator, compat.defaultContext());
    defer lines.deinit();
    try lines.add("a.zig", "first\r\n\nlast");

    try std.testing.expectEqualStrings("first", (try lines.line("a.zig", 1)).?);
    try std.testing.expectEqualStrings("", (try lines.line("a.zig", 2)).?);
    try std.testing.expectEqualStrings("last", (try lines.line("a.zig", 3)).?);
    try std.testing.expect(try lines.line("a.zig", 0) == null);
    try std.testing.expect(try lines.line("a.zig", 4) == null);
}

test "code point columns count a character of several bytes once" {
    var lines = SourceLines.init(std.testing.allocator, compat.defaultContext());
    defer lines.deinit();
    try lines.add("a.zig", "\té€ x\n");

    // Bytes: the tab, two for the first character, three for the second, a space and `x`.
    const range = try lines.inCodePoints("a.zig", SourceRange.init(Location.init(1, 8), Location.init(1, 9)));
    try std.testing.expectEqual(Location.init(1, 5), range.start);
    try std.testing.expectEqual(Location.init(1, 6), range.end);
}

test "a file that cannot be read is an error" {
    var lines = SourceLines.init(std.testing.allocator, compat.defaultContext());
    defer lines.deinit();
    try std.testing.expectError(error.FileNotFound, lines.line("no/such/file.zig", 1));
}
