const std = @import("std");
const src = @import("src");
const compat = src.compat;
const Source = src.Source;
const Diagnostic = src.Diagnostic;
const Rule = src.Rule;
const checker_mod = src.checker;
const Checker = checker_mod.Checker;
const CheckerContext = checker_mod.CheckerContext;
const TypeContext = checker_mod.TypeContext;
const AnalysisLimits = checker_mod.AnalysisLimits;
const config_mod = src.config;
const expectations_mod = @import("fixture_expectations.zig");
const ExpectedDiagnostic = expectations_mod.ExpectedDiagnostic;
const FixtureExpectations = expectations_mod.FixtureExpectations;

test {
    _ = expectations_mod;
}

const max_fixture_size = 1024 * 1024;

fn loadExpectations(
    allocator: std.mem.Allocator,
    fixture_path: []const u8,
    fixture_content: []const u8,
) !FixtureExpectations {
    var failure: expectations_mod.Failure = .{};
    return expectations_mod.parseExpectations(allocator, fixture_content, &failure) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.MalformedExpectation => {
            std.debug.print("\n{s}:", .{fixture_path});
            if (failure.line != 0) std.debug.print("{d}:", .{failure.line});
            std.debug.print(" malformed fixture: {s}", .{failure.reason});
            if (failure.detail.len != 0) std.debug.print(": '{s}'", .{failure.detail});
            std.debug.print("\n", .{});
            return err;
        },
    };
}

fn printDiagnostics(diagnostics: []const Diagnostic) void {
    for (diagnostics) |diag| {
        std.debug.print("  - {s}:{d}:{d}: [{s}] {s}: {s}\n", .{
            diag.file_path,
            diag.range.start.line,
            diag.range.start.column,
            diag.rule_id,
            diag.severity.toString(),
            diag.message,
        });
    }
}

/// The offset of a location in `content`, or null when the content has no such location.
fn offsetOf(content: []const u8, location: src.diagnostic.Location) ?usize {
    var offset: usize = 0;
    var line: usize = 1;
    while (line < location.line) : (line += 1) {
        offset = (std.mem.indexOfScalarPos(u8, content, offset, '\n') orelse return null) + 1;
    }
    const result = offset + location.column - 1;
    return if (result <= content.len) result else null;
}

/// Check what every diagnostic range promises: it lies in the file, it is not empty, `end`
/// is after its last byte, and it covers no whitespace around the syntax that it marks.
fn verifyRange(content: []const u8, range: src.diagnostic.SourceRange) !void {
    const start = offsetOf(content, range.start) orelse return error.RangeStartsOutsideTheFile;
    const end = offsetOf(content, range.end) orelse return error.RangeEndsOutsideTheFile;
    if (end <= start) return error.EmptyRange;
    if (std.ascii.isWhitespace(content[start])) return error.RangeStartsWithWhitespace;
    if (std.ascii.isWhitespace(content[end - 1])) return error.RangeEndsWithWhitespace;
}

fn verifyRanges(fixture_path: []const u8, content: []const u8, diagnostics: []const Diagnostic) !void {
    for (diagnostics) |diag| {
        // A finding about the whole file is the position at its start.
        if (std.mem.eql(u8, diag.rule_id, "file-as-struct")) {
            const start: src.diagnostic.Location = .init(1, 1);
            try std.testing.expectEqual(src.diagnostic.SourceRange.fromSingleLocation(start), diag.range);
            continue;
        }
        errdefer std.debug.print("\n{s}: bad range {any} of [{s}]\n", .{ fixture_path, diag.range, diag.rule_id });
        try verifyRange(content, diag.range);
        if (diag.related_range) |related| try verifyRange(content, related);
    }
}

/// Check that the expected and the actual diagnostics correspond one to one.
fn verifyDiagnostics(
    allocator: std.mem.Allocator,
    fixture_path: []const u8,
    expected: []const ExpectedDiagnostic,
    actual: []const Diagnostic,
) !void {
    if (actual.len != expected.len) {
        std.debug.print("\nFixture: {s}\n", .{fixture_path});
        std.debug.print("Expected {d} diagnostics, but got {d}:\n", .{ expected.len, actual.len });
        printDiagnostics(actual);
        return error.DiagnosticCountMismatch;
    }

    const matched = try allocator.alloc(bool, actual.len);
    defer allocator.free(matched);
    @memset(matched, false);

    for (expected, 0..) |expected_diag, i| {
        const found = for (actual, 0..) |actual_diag, j| {
            if (!matched[j] and expected_diag.matches(actual_diag)) {
                matched[j] = true;
                break true;
            }
        } else false;
        if (found) continue;

        std.debug.print("\nFixture: {s}\n", .{fixture_path});
        std.debug.print("Expected diagnostic #{d} not found:\n", .{i + 1});
        if (expected_diag.line) |l| std.debug.print("  line={d}\n", .{l});
        if (expected_diag.col) |c| std.debug.print("  col={d}\n", .{c});
        std.debug.print("  rule={s}\n", .{expected_diag.rule});
        if (expected_diag.severity) |s| std.debug.print("  severity={s}\n", .{s.toString()});
        if (expected_diag.message) |m| std.debug.print("  message={s}\n", .{m});
        std.debug.print("\nActual diagnostics:\n", .{});
        printDiagnostics(actual);
        return error.ExpectedDiagnosticNotFound;
    }
}

fn deinitDiagnostics(allocator: std.mem.Allocator, diagnostics: *std.ArrayList(Diagnostic)) void {
    for (diagnostics.items) |*diag| {
        diag.deinit(allocator);
    }
    diagnostics.deinit(allocator);
}

/// The analyzer does not run a rule that needs the syntax tree on a file that does not parse, so a
/// fixture for one must parse.
fn expectParses(source: *Source) !void {
    const allocator = std.testing.allocator;
    var failure = try source.parseFailure(allocator) orelse return;
    defer failure.deinit(allocator);
    std.debug.print("\n{s}:{d}:{d}: the fixture does not parse: {s}\n", .{ failure.file_path, failure.line, failure.column, failure.message });
    return error.FixtureDoesNotParse;
}

/// Run a rule against a fixture file and verify expectations.
pub fn runFixture(
    allocator: std.mem.Allocator,
    rule: *const Rule,
    fixture_path: []const u8,
    fixture_content: [:0]const u8,
) !void {
    var expectations = try loadExpectations(allocator, fixture_path, fixture_content);
    defer expectations.deinit();
    if (expectations.skip_on_current_frontend) return;

    var config_opt = try parseInlineConfig(allocator, fixture_content);
    defer if (config_opt) |*cfg| cfg.deinit(allocator);

    var source = Source.init(allocator, fixture_path, fixture_content);
    defer source.deinit();
    if (config_opt) |*cfg| source.config = cfg;

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer deinitDiagnostics(allocator, &diagnostics);

    if (rule.needs_syntax_tree) try expectParses(&source);
    try rule.check(&source, allocator, &diagnostics);

    try verifyRanges(fixture_path, fixture_content, diagnostics.items);
    try verifyDiagnostics(allocator, fixture_path, expectations.diagnostics, diagnostics.items);
}

fn parseInlineConfig(allocator: std.mem.Allocator, content: []const u8) !?config_mod.Config {
    var lines = std.mem.splitScalar(u8, content, '\n');
    var found = false;
    var config_text: ?[]const u8 = null;

    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "// CONFIG:")) {
            if (found) return error.InvalidConfigFormat;
            const rest = std.mem.trim(u8, trimmed["// CONFIG:".len..], " \t");
            config_text = rest;
            found = true;
        }
    }

    if (config_text) |text| {
        var diagnostic: config_mod.Diagnostic = .{};
        defer diagnostic.deinit(allocator);
        return config_mod.parseConfig(allocator, text, &diagnostic) catch |err| {
            std.debug.print("invalid CONFIG line: {s}\n", .{diagnostic.message});
            return err;
        };
    }
    return null;
}

/// Run a checker against a fixture file and verify expectations.
pub fn runCheckerFixture(
    allocator: std.mem.Allocator,
    checker: *const Checker,
    fixture_path: []const u8,
    fixture_content: [:0]const u8,
) !void {
    var expectations = try loadExpectations(allocator, fixture_path, fixture_content);
    defer expectations.deinit();
    if (expectations.skip_on_current_frontend) return;

    var config_opt = try parseInlineConfig(allocator, fixture_content);
    defer if (config_opt) |*cfg| cfg.deinit(allocator);

    var source = Source.init(allocator, fixture_path, fixture_content);
    defer source.deinit();
    try expectParses(&source);
    var type_ctx = TypeContext.init(allocator, &source);
    defer type_ctx.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer deinitDiagnostics(allocator, &diagnostics);

    const context = CheckerContext{
        .build_metadata = null,
        .type_context = &type_ctx,
        .analysis_limits = if (config_opt) |cfg| (AnalysisLimits{}).withOverrides(cfg) else .{},
        .config = if (config_opt) |*cfg| cfg else null,
    };
    try checker.checkAst(&source, allocator, &diagnostics, context);

    try verifyRanges(fixture_path, fixture_content, diagnostics.items);
    try verifyDiagnostics(allocator, fixture_path, expectations.diagnostics, diagnostics.items);
}

const Subject = union(enum) {
    rule: *const Rule,
    checker: *const Checker,
};

/// Run every fixture of a directory and report all the failing ones, so that
/// one run shows the whole effect of a change on the fixture set.
fn runSubjectFixturesInDir(
    allocator: std.mem.Allocator,
    subject: Subject,
    dir_path: []const u8,
) !void {
    const io_context = compat.defaultContext();
    var dir = compat.openDir(io_context, dir_path, true) catch |err| {
        std.debug.print("Failed to open fixture directory: {s}: {}\n", .{ dir_path, err });
        return err;
    };
    defer compat.closeDir(io_context, &dir);

    var fixture_count: usize = 0;
    var failure_count: usize = 0;
    // Only an expected end column shows that the rule marks the code and not one character.
    var expects_findings = false;
    var expects_an_end = false;
    while (try compat.nextDir(io_context, &dir)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        fixture_count += 1;

        const fixture_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, entry.name });
        defer allocator.free(fixture_path);

        const content = try compat.readFileAlloc(io_context, allocator, fixture_path, max_fixture_size);
        defer allocator.free(content);

        {
            var expectations = try loadExpectations(allocator, fixture_path, content);
            defer expectations.deinit();
            for (expectations.diagnostics) |expected| {
                expects_findings = true;
                if (expected.end_col != null) expects_an_end = true;
            }
        }

        const result = switch (subject) {
            .rule => |rule| runFixture(allocator, rule, fixture_path, content),
            .checker => |checker| runCheckerFixture(allocator, checker, fixture_path, content),
        };
        result catch |err| {
            std.debug.print("FAILED {s}: {s}\n", .{ fixture_path, @errorName(err) });
            failure_count += 1;
        };
    }

    if (fixture_count == 0) {
        std.debug.print("No fixtures in {s}\n", .{dir_path});
        return error.NoFixtures;
    }
    if (expects_findings and !expects_an_end) {
        std.debug.print("No fixture in {s} says where a range ends; add 'end_col=' to an expectation\n", .{dir_path});
        return error.NoExpectedRangeEnd;
    }
    if (failure_count != 0) {
        std.debug.print("\n{d} of {d} fixtures failed in {s}\n", .{ failure_count, fixture_count, dir_path });
        return error.FixturesFailed;
    }
}

/// Run all fixtures in a directory against a checker.
pub fn runCheckerFixturesInDir(
    allocator: std.mem.Allocator,
    checker: *const Checker,
    dir_path: []const u8,
) !void {
    return runSubjectFixturesInDir(allocator, .{ .checker = checker }, dir_path);
}

/// Run all fixtures in a directory against a rule.
pub fn runFixturesInDir(
    allocator: std.mem.Allocator,
    rule: *const Rule,
    dir_path: []const u8,
) !void {
    return runSubjectFixturesInDir(allocator, .{ .rule = rule }, dir_path);
}
