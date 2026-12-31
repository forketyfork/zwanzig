//! The lines of the analyzed files, for the output formats that show a line or count the
//! characters in it. Each file is read and indexed once.

const std = @import("std");
const compat = @import("compat.zig");
const diagnostic_mod = @import("diagnostic.zig");

const log = std.log.scoped(.source_lines);
const byte_order_mark = "\xEF\xBB\xBF";

const Location = diagnostic_mod.Location;
const LocationMapper = diagnostic_mod.LocationMapper;
const SourceRange = diagnostic_mod.SourceRange;

pub const SourceLines = struct {
    allocator: std.mem.Allocator,
    io_context: *compat.Context,
    /// Null for a file that cannot be read.
    files: std.StringHashMapUnmanaged(?File) = .empty,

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
            if (entry.value_ptr.*) |*file| file.deinit(self.allocator);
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

    /// The line without its line ending, or null when the file has no line with this number
    /// or cannot be read. A report outlives its file: a file that is gone by the time of the
    /// output must not take the other reports with it.
    pub fn line(self: *SourceLines, file_path: []const u8, line_number: usize) !?[]const u8 {
        const file = try self.load(file_path) orelse return null;
        const offsets = file.mapper.line_offsets;
        if (line_number == 0 or line_number > offsets.len) return null;
        const start = offsets[line_number - 1];
        var end = if (line_number < offsets.len) offsets[line_number] - 1 else file.content.len;
        if (end > start and file.content[end - 1] == '\r') end -= 1;
        return file.content[start..end];
    }

    /// The range with columns that count Unicode code points instead of bytes. The columns
    /// stay as they are when the file cannot be read.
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
        return Location.init(location.line, 1 + columnCount(text[0..in_line]) + (bytes_before - in_line));
    }

    fn load(self: *SourceLines, file_path: []const u8) !?File {
        if (self.files.get(file_path)) |file| return file;

        // The parser counts offsets in `u32`, so no analyzed file is larger.
        const content = compat.readFileAlloc(self.io_context, self.allocator, file_path, std.math.maxInt(u32)) catch |err| {
            if (err == error.OutOfMemory or err == error.Canceled) return err;
            log.warn(
                "cannot read {s} again ({s}): its reports have no source line, and their SARIF and GitHub columns count bytes",
                .{ file_path, @errorName(err) },
            );
            try self.remember(file_path, null);
            return null;
        };
        errdefer self.allocator.free(content.ptr[0 .. content.len + 1]);
        return try self.put(file_path, content);
    }

    /// Takes ownership of `content` when it succeeds.
    fn put(self: *SourceLines, file_path: []const u8, content: [:0]const u8) !File {
        var mapper = try LocationMapper.init(self.allocator, content);
        errdefer mapper.deinit();
        const file: File = .{ .content = content, .mapper = mapper };
        try self.remember(file_path, file);
        return file;
    }

    fn remember(self: *SourceLines, file_path: []const u8, file: ?File) !void {
        const key = try self.allocator.dupe(u8, file_path);
        errdefer self.allocator.free(key);
        try self.files.putNoClobber(self.allocator, key, file);
    }
};

/// The number of columns that `text`, the start of a line or a part of it, takes: one for
/// each Unicode code point. A byte order mark takes none.
pub fn columnCount(text: []const u8) usize {
    const visible = if (std.mem.startsWith(u8, text, byte_order_mark)) text[byte_order_mark.len..] else text;
    var count: usize = 0;
    for (visible) |byte| {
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

test "a byte order mark takes no column" {
    var lines = SourceLines.init(std.testing.allocator, compat.defaultContext());
    defer lines.deinit();
    try lines.add("a.zig", "\xEF\xBB\xBFconst x = 1;\n");

    const range = try lines.inCodePoints("a.zig", SourceRange.init(Location.init(1, 10), Location.init(1, 11)));
    try std.testing.expectEqual(Location.init(1, 7), range.start);
    try std.testing.expectEqual(Location.init(1, 8), range.end);
}

test "a file that cannot be read gives no line and keeps the columns" {
    var lines = SourceLines.init(std.testing.allocator, compat.defaultContext());
    defer lines.deinit();

    try std.testing.expect(try lines.line("no/such/file.zig", 1) == null);
    const range = SourceRange.init(Location.init(1, 9), Location.init(1, 10));
    try std.testing.expectEqual(range, try lines.inCodePoints("no/such/file.zig", range));
}
