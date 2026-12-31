//! Runs the analysis on damaged code. An editor or a merge leaves such files behind, and a crash on
//! one of them loses the results of all others.
//!
//! Most copies do not parse, so they test the parser and the rules that read text or tokens. The
//! copies that still parse go through every rule with code that nobody would write.

const std = @import("std");
const src = @import("src");

const compat = src.compat;

/// The testing allocator keeps a stack trace for each allocation, which takes most of the time of
/// so many runs.
const gpa = std.heap.smp_allocator;

const Damage = enum {
    /// The file ends before the token.
    cut,
    /// The token is missing.
    without_token,
};

const Input = struct {
    analyzer: *src.Analyzer,
    path: []const u8,
    parsed_count: usize = 0,
    unparsed_count: usize = 0,

    fn run(self: *Input, content: [:0]const u8) !void {
        const allocator = gpa;
        var result = try self.analyzer.analyzeContent(self.path, content, allocator);
        defer result.deinit(allocator);
        if (result.parse_failure == null) self.parsed_count += 1 else self.unparsed_count += 1;
    }
};

fn runDamaged(input: *Input, content: [:0]const u8, damage: Damage) !void {
    const allocator = gpa;
    const buffer = try allocator.alloc(u8, content.len + 1);
    defer allocator.free(buffer);

    var tokenizer = std.zig.Tokenizer.init(content);
    while (true) {
        const token = tokenizer.next();
        if (token.tag == .eof) return;
        const rest = switch (damage) {
            .cut => "",
            .without_token => content[token.loc.end..],
        };
        const len = token.loc.start + rest.len;
        @memcpy(buffer[0..token.loc.start], content[0..token.loc.start]);
        @memcpy(buffer[token.loc.start..len], rest);
        buffer[len] = 0;
        errdefer std.debug.print("{s} at byte {d} of {s}\n", .{ @tagName(damage), token.loc.start, input.path });
        try input.run(buffer[0..len :0]);
    }
}

fn runFixturesIn(analyzer: *src.Analyzer, directory: []const u8, counts: *[2]usize) !void {
    const allocator = gpa;
    const io_context = compat.defaultContext();
    var dir = try compat.openDir(io_context, directory, true);
    defer compat.closeDir(io_context, &dir);

    while (try compat.nextDir(io_context, &dir)) |entry| {
        const path = try std.fs.path.join(allocator, &.{ directory, entry.name });
        defer allocator.free(path);
        switch (entry.kind) {
            .directory => try runFixturesIn(analyzer, path, counts),
            .file => {
                if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;
                const content = try compat.readFileAlloc(io_context, allocator, path, 1024 * 1024);
                defer allocator.free(content);
                var input: Input = .{ .analyzer = analyzer, .path = path };
                for ([_]Damage{ .cut, .without_token }) |damage| try runDamaged(&input, content, damage);
                counts[0] += input.parsed_count;
                counts[1] += input.unparsed_count;
            },
            .other => {},
        }
    }
}

test "damaged files do not crash any rule" {
    var analyzer = src.Analyzer.init(gpa);
    defer analyzer.deinit();
    try src.registry.registerDefaults(&analyzer);

    var counts: [2]usize = .{ 0, 0 };
    try runFixturesIn(&analyzer, "test/fixtures", &counts);

    // Both kinds must occur: a damaged file that still parses goes through every rule.
    try std.testing.expect(counts[0] > 1000);
    try std.testing.expect(counts[1] > 10_000);
}
