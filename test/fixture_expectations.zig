//! Parser of the expectation directives of a fixture file.
//!
//! Grammar (one directive per line, nothing else on the line):
//!
//!     directive := "// EXPECT: " ( "none" | field ( " "+ field )* )
//!                | "// SKIP_FRONTEND: " frontend
//!     field     := "line=" N | "col=" N | "end_line=" N | "end_col=" N | "rule=" NAME
//!                | "severity=" ( "hint" | "warning" | "error" )
//!                | "confidence=" ( "definite" | "possible" )
//!                | "message=" TEXT
//!
//! `rule=` is mandatory, every key occurs at most once, and `message=` is the
//! last field: its text runs to the end of the line and may contain spaces.
//! A fixture has either one `none` directive or one directive per expected
//! diagnostic, and it must have at least one of them.

const std = @import("std");
const src = @import("src");
const compat = src.compat;
const Diagnostic = src.Diagnostic;
const Severity = src.Severity;
const Confidence = src.diagnostic.Confidence;

const expect_prefix = "// EXPECT: ";
const skip_frontend_prefix = "// SKIP_FRONTEND: ";
const message_key = "message=";

/// Expected diagnostic parsed from a fixture directive.
/// Only the specified fields are compared with the actual diagnostic.
pub const ExpectedDiagnostic = struct {
    rule: []const u8,
    line: ?usize = null,
    col: ?usize = null,
    end_line: ?usize = null,
    /// The column after the last byte of the range.
    end_col: ?usize = null,
    severity: ?Severity = null,
    confidence: ?Confidence = null,
    /// Substring that the diagnostic message must contain.
    message: ?[]const u8 = null,

    pub fn matches(self: ExpectedDiagnostic, actual: Diagnostic) bool {
        if (!std.mem.eql(u8, actual.rule_id, self.rule)) return false;
        if (self.line) |expected_line| {
            if (actual.range.start.line != expected_line) return false;
        }
        if (self.col) |expected_col| {
            if (actual.range.start.column != expected_col) return false;
        }
        if (self.end_line) |expected_line| {
            if (actual.range.end.line != expected_line) return false;
        }
        if (self.end_col) |expected_col| {
            if (actual.range.end.column != expected_col) return false;
        }
        if (self.severity) |expected_severity| {
            if (actual.severity != expected_severity) return false;
        }
        if (self.confidence) |expected_confidence| {
            if (actual.confidence != expected_confidence) return false;
        }
        if (self.message) |expected_message| {
            if (std.mem.indexOf(u8, actual.message, expected_message) == null) return false;
        }
        return true;
    }
};

pub const FixtureExpectations = struct {
    /// Empty when the fixture says `// EXPECT: none`.
    diagnostics: []ExpectedDiagnostic,
    skip_on_current_frontend: bool,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *FixtureExpectations) void {
        self.allocator.free(self.diagnostics);
    }
};

/// Where and why parsing failed. Filled when `parseExpectations` returns
/// `error.MalformedExpectation`.
pub const Failure = struct {
    /// 1-based line of the fixture; 0 when the failure is about the whole file.
    line: usize = 0,
    reason: []const u8 = "",
    /// The offending part of the line; empty when there is none to show.
    detail: []const u8 = "",
};

pub const ParseError = error{ MalformedExpectation, OutOfMemory };

/// Parse the directives of a fixture. The returned expectations point into
/// `content`.
pub fn parseExpectations(
    allocator: std.mem.Allocator,
    content: []const u8,
    failure: *Failure,
) ParseError!FixtureExpectations {
    var expected: std.ArrayList(ExpectedDiagnostic) = .empty;
    defer expected.deinit(allocator);

    var none_line: ?usize = null;
    var first_diagnostic_line: ?usize = null;
    var skip_on_current_frontend = false;

    const line_count = std.mem.count(u8, content, "\n") + 1;
    var line_number: usize = 0;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw_line| {
        line_number += 1;
        const line = std.mem.trim(u8, raw_line, " \t\r");

        switch (classify(line)) {
            .other => {},
            .not_on_own_line => return fail(failure, line_number, "a directive must be on a line of its own", line),
            .skip_frontend => {
                if (!std.mem.startsWith(u8, line, skip_frontend_prefix)) {
                    return fail(failure, line_number, "expected '" ++ skip_frontend_prefix ++ "<frontend>'", line);
                }
                const name = line[skip_frontend_prefix.len..];
                const skipped = std.meta.stringToEnum(compat.Frontend, name) orelse
                    return fail(failure, line_number, "unknown frontend", name);
                if (skipped == compat.frontend) skip_on_current_frontend = true;
            },
            .expect => {
                if (!std.mem.startsWith(u8, line, expect_prefix)) {
                    return fail(failure, line_number, "expected '" ++ expect_prefix ++ "none' or '" ++ expect_prefix ++ "<fields>'", line);
                }
                const body = line[expect_prefix.len..];
                if (std.mem.eql(u8, body, "none")) {
                    if (none_line != null) return fail(failure, line_number, "duplicate 'none' directive", "");
                    none_line = line_number;
                } else {
                    const diagnostic = try parseFields(body, line_number, failure);
                    if (diagnostic.line) |expected_line| {
                        if (expected_line > line_count) {
                            return fail(failure, line_number, "the expected line is past the end of the fixture", body);
                        }
                    }
                    try expected.append(allocator, diagnostic);
                    if (first_diagnostic_line == null) first_diagnostic_line = line_number;
                }
            },
        }
    }

    if (none_line) |none_at| {
        if (first_diagnostic_line) |diagnostic_at| {
            return fail(failure, @max(none_at, diagnostic_at), "'none' cannot be combined with expected diagnostics", "");
        }
    } else if (first_diagnostic_line == null) {
        return fail(failure, 0, "the fixture has no '" ++ expect_prefix ++ "' directive; write '" ++ expect_prefix ++ "none' when no diagnostic is expected", "");
    }

    return .{
        .diagnostics = try expected.toOwnedSlice(allocator),
        .skip_on_current_frontend = skip_on_current_frontend,
        .allocator = allocator,
    };
}

const LineKind = enum { other, expect, skip_frontend, not_on_own_line };

/// Decide whether a trimmed line is meant as a directive. This is wider than
/// the grammar on purpose: a misspelt directive (`//EXPECT:`, `// EXPECT none`,
/// `// EXPECTED:`) must be reported, not skipped as an ordinary comment.
fn classify(line: []const u8) LineKind {
    if (std.mem.startsWith(u8, line, "//")) {
        const comment = std.mem.trimStart(u8, line[2..], "/! \t");
        if (std.mem.startsWith(u8, comment, "EXPECT")) return .expect;
        if (std.mem.startsWith(u8, comment, "SKIP_FRONTEND")) return .skip_frontend;
        return .other;
    }
    if (std.mem.indexOf(u8, line, "// EXPECT") != null or
        std.mem.indexOf(u8, line, "// SKIP_FRONTEND") != null)
    {
        return .not_on_own_line;
    }
    return .other;
}

fn parseFields(body: []const u8, line_number: usize, failure: *Failure) ParseError!ExpectedDiagnostic {
    var rule: ?[]const u8 = null;
    var line: ?usize = null;
    var col: ?usize = null;
    var end_line: ?usize = null;
    var end_col: ?usize = null;
    var severity: ?Severity = null;
    var confidence: ?Confidence = null;
    var message: ?[]const u8 = null;

    var rest = body;
    while (rest.len != 0) {
        if (rest[0] == ' ') {
            rest = rest[1..];
            continue;
        }
        if (std.mem.startsWith(u8, rest, message_key)) {
            const text = rest[message_key.len..];
            if (text.len == 0) return fail(failure, line_number, "empty value", rest);
            message = text;
            break;
        }

        const field_end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
        const field = rest[0..field_end];
        rest = rest[field_end..];

        const eq = std.mem.indexOfScalar(u8, field, '=') orelse
            return fail(failure, line_number, "expected 'key=value'", field);
        const key = field[0..eq];
        const value = field[eq + 1 ..];
        if (value.len == 0) return fail(failure, line_number, "empty value", field);

        if (std.mem.eql(u8, key, "line")) {
            if (line != null) return fail(failure, line_number, "duplicate key", field);
            line = try parsePosition(value, field, line_number, failure);
        } else if (std.mem.eql(u8, key, "col")) {
            if (col != null) return fail(failure, line_number, "duplicate key", field);
            col = try parsePosition(value, field, line_number, failure);
        } else if (std.mem.eql(u8, key, "end_line")) {
            if (end_line != null) return fail(failure, line_number, "duplicate key", field);
            end_line = try parsePosition(value, field, line_number, failure);
        } else if (std.mem.eql(u8, key, "end_col")) {
            if (end_col != null) return fail(failure, line_number, "duplicate key", field);
            end_col = try parsePosition(value, field, line_number, failure);
        } else if (std.mem.eql(u8, key, "rule")) {
            if (rule != null) return fail(failure, line_number, "duplicate key", field);
            if (!isRuleName(value)) return fail(failure, line_number, "a rule name consists of lowercase letters, digits and '-'", field);
            rule = value;
        } else if (std.mem.eql(u8, key, "severity")) {
            if (severity != null) return fail(failure, line_number, "duplicate key", field);
            severity = parseSeverity(value) orelse
                return fail(failure, line_number, "severity is one of hint, warning, error", field);
        } else if (std.mem.eql(u8, key, "confidence")) {
            if (confidence != null) return fail(failure, line_number, "duplicate key", field);
            confidence = std.meta.stringToEnum(Confidence, value) orelse
                return fail(failure, line_number, "confidence is one of definite, possible", field);
        } else {
            return fail(failure, line_number, "unknown key (known: line, col, end_line, end_col, rule, severity, confidence, message)", field);
        }
    }

    return .{
        .rule = rule orelse return fail(failure, line_number, "missing 'rule='", body),
        .line = line,
        .col = col,
        .end_line = end_line,
        .end_col = end_col,
        .severity = severity,
        .confidence = confidence,
        .message = message,
    };
}

/// Lines and columns of diagnostics are 1-based.
fn parsePosition(value: []const u8, field: []const u8, line_number: usize, failure: *Failure) ParseError!usize {
    for (value) |char| {
        if (!std.ascii.isDigit(char)) return fail(failure, line_number, "expected a positive decimal number", field);
    }
    const number = std.fmt.parseInt(usize, value, 10) catch
        return fail(failure, line_number, "expected a positive decimal number", field);
    if (number == 0) return fail(failure, line_number, "expected a positive decimal number", field);
    return number;
}

fn parseSeverity(value: []const u8) ?Severity {
    for (std.enums.values(Severity)) |severity| {
        if (std.mem.eql(u8, value, severity.toString())) return severity;
    }
    return null;
}

fn isRuleName(value: []const u8) bool {
    for (value) |char| {
        if (!std.ascii.isLower(char) and !std.ascii.isDigit(char) and char != '-') return false;
    }
    return true;
}

fn fail(failure: *Failure, line: usize, reason: []const u8, detail: []const u8) error{MalformedExpectation} {
    failure.* = .{ .line = line, .reason = reason, .detail = detail };
    return error.MalformedExpectation;
}

fn expectMalformed(content: []const u8, line: usize, reason_part: []const u8) !void {
    var failure: Failure = .{};
    if (parseExpectations(std.testing.allocator, content, &failure)) |parsed| {
        var expectations = parsed;
        expectations.deinit();
        std.debug.print("accepted a malformed fixture:\n{s}\n", .{content});
        return error.TestUnexpectedResult;
    } else |err| {
        if (err != error.MalformedExpectation) return err;
    }
    try std.testing.expectEqual(line, failure.line);
    if (std.mem.indexOf(u8, failure.reason, reason_part) == null) {
        std.debug.print("reason '{s}' does not contain '{s}'\n", .{ failure.reason, reason_part });
        return error.TestUnexpectedResult;
    }
}

fn parseValid(content: []const u8) !FixtureExpectations {
    var failure: Failure = .{};
    return parseExpectations(std.testing.allocator, content, &failure) catch |err| {
        std.debug.print("line {d}: {s}: {s}\n", .{ failure.line, failure.reason, failure.detail });
        return err;
    };
}

test "parseExpectations - all fields" {
    var expectations = try parseValid(
        \\// EXPECT: line=2 col=22 rule=empty-catch severity=warning message=empty catch block
        \\const x = try_func() catch {};
    );
    defer expectations.deinit();

    try std.testing.expectEqual(@as(usize, 1), expectations.diagnostics.len);
    const expected = expectations.diagnostics[0];
    try std.testing.expectEqual(@as(?usize, 2), expected.line);
    try std.testing.expectEqual(@as(?usize, 22), expected.col);
    try std.testing.expectEqualStrings("empty-catch", expected.rule);
    try std.testing.expectEqual(@as(?Severity, .warning), expected.severity);
    try std.testing.expectEqualStrings("empty catch block", expected.message.?);
}

test "parseExpectations - rule alone, fields in any order, repeated spaces" {
    var expectations = try parseValid(
        \\// EXPECT: rule=todo
        \\// EXPECT: severity=error  rule=todo   line=1
        \\    // EXPECT: rule=todo message=key=value  kept  verbatim
    );
    defer expectations.deinit();

    try std.testing.expectEqual(@as(usize, 3), expectations.diagnostics.len);
    try std.testing.expectEqual(@as(?usize, null), expectations.diagnostics[0].line);
    try std.testing.expectEqual(@as(?[]const u8, null), expectations.diagnostics[0].message);
    try std.testing.expectEqual(@as(?usize, 1), expectations.diagnostics[1].line);
    try std.testing.expectEqual(@as(?Severity, .err), expectations.diagnostics[1].severity);
    try std.testing.expectEqualStrings("key=value  kept  verbatim", expectations.diagnostics[2].message.?);
}

test "parseExpectations - none" {
    var expectations = try parseValid("// EXPECT: none\r\nconst x = 1;\r\n");
    defer expectations.deinit();

    try std.testing.expectEqual(@as(usize, 0), expectations.diagnostics.len);
    try std.testing.expect(!expectations.skip_on_current_frontend);
}

test "parseExpectations - identical expectations are separate diagnostics" {
    var expectations = try parseValid(
        \\// EXPECT: line=3 rule=todo
        \\// EXPECT: line=3 rule=todo
        \\const x = 1;
    );
    defer expectations.deinit();

    try std.testing.expectEqual(@as(usize, 2), expectations.diagnostics.len);
}

test "parseExpectations - skip frontend" {
    inline for (comptime std.enums.values(compat.Frontend)) |frontend| {
        var expectations = try parseValid("// EXPECT: none\n// SKIP_FRONTEND: " ++ @tagName(frontend));
        defer expectations.deinit();
        try std.testing.expectEqual(frontend == compat.frontend, expectations.skip_on_current_frontend);
    }
}

test "parseExpectations - ordinary comments are not directives" {
    var expectations = try parseValid(
        \\// EXPECT: none
        \\// We expect no diagnostic here. UNEXPECTED things are fine too.
        \\const text = "EXPECT: line=1";
    );
    defer expectations.deinit();

    try std.testing.expectEqual(@as(usize, 0), expectations.diagnostics.len);
}

test "parseExpectations - rejects a fixture without an expectation" {
    try expectMalformed("const x = 1;\n", 0, "has no");
    try expectMalformed("// SKIP_FRONTEND: zig_0_15\nconst x = 1;\n", 0, "has no");
}

test "parseExpectations - rejects misspelt directives" {
    try expectMalformed("//EXPECT: none", 1, "expected '// EXPECT: ");
    try expectMalformed("// EXPECT:none", 1, "expected '// EXPECT: ");
    try expectMalformed("// EXPECT none", 1, "expected '// EXPECT: ");
    try expectMalformed("// EXPECT:", 1, "expected '// EXPECT: ");
    try expectMalformed("// EXPECTED: none", 1, "expected '// EXPECT: ");
    try expectMalformed("//  EXPECT: none", 1, "expected '// EXPECT: ");
    try expectMalformed("/// EXPECT: none", 1, "expected '// EXPECT: ");
    try expectMalformed("// EXPECT:\tnone", 1, "expected '// EXPECT: ");
    try expectMalformed("\n// EXPECT: none\nconst x = 1; // EXPECT: line=3 rule=todo", 3, "line of its own");
}

test "parseExpectations - rejects malformed 'none'" {
    try expectMalformed("// EXPECT: None", 1, "key=value");
    try expectMalformed("// EXPECT: none trailing", 1, "key=value");
    try expectMalformed("// EXPECT: none\n// EXPECT: none", 2, "duplicate 'none'");
    try expectMalformed("// EXPECT: none\n// EXPECT: line=1 rule=todo", 2, "cannot be combined");
    try expectMalformed("// EXPECT: line=1 rule=todo\n\n// EXPECT: none", 3, "cannot be combined");
}

test "parseExpectations - rejects malformed fields" {
    try expectMalformed("// EXPECT: line=11rule=stack-escape-engine", 1, "positive decimal number");
    try expectMalformed("// EXPECT: line=abc rule=todo", 1, "positive decimal number");
    try expectMalformed("// EXPECT: line=0 rule=todo", 1, "positive decimal number");
    try expectMalformed("// EXPECT: line=+1 rule=todo", 1, "positive decimal number");
    try expectMalformed("// EXPECT: line=1 col=-2 rule=todo", 1, "positive decimal number");
    try expectMalformed("// EXPECT: line=99999999999999999999999999 rule=todo", 1, "positive decimal number");
    try expectMalformed("// EXPECT: line=1 rule=todo severity=fatal", 1, "severity is one of");
    try expectMalformed("// EXPECT: line=1 rule=todo severity=err", 1, "severity is one of");
    try expectMalformed("// EXPECT: line=1 rule=Todo", 1, "rule name");
    try expectMalformed("// EXPECT: line=1 rule=todo,", 1, "rule name");
    try expectMalformed("// EXPECT: lime=1 rule=todo", 1, "unknown key");
    try expectMalformed("// EXPECT: line=1 rule=todo Message=text", 1, "unknown key");
    try expectMalformed("// EXPECT: line=1 rule=todo garbage here", 1, "key=value");
    try expectMalformed("// EXPECT: 4:11 warning unused-decl Declaration 'bar' is never used", 1, "key=value");
    try expectMalformed("// EXPECT: line=1\trule=todo", 1, "positive decimal number");
    try expectMalformed("// EXPECT: line= rule=todo", 1, "empty value");
    try expectMalformed("// EXPECT: line=1 rule=todo message=", 1, "empty value");
    try expectMalformed("// EXPECT: line=1 line=2 rule=todo", 1, "duplicate key");
    try expectMalformed("// EXPECT: rule=todo rule=todo", 1, "duplicate key");
    try expectMalformed("// EXPECT: line=1 severity=hint severity=hint rule=todo", 1, "duplicate key");
}

test "parseExpectations - rejects an expectation without a rule" {
    try expectMalformed("// EXPECT: line=1", 1, "missing 'rule='");
    try expectMalformed("// EXPECT: line=1 message=text with rule=todo inside", 1, "missing 'rule='");
}

test "parseExpectations - rejects a line past the end of the fixture" {
    try expectMalformed("// EXPECT: line=4 rule=todo\nconst x = 1;\n", 1, "past the end");
}

test "parseExpectations - rejects a malformed skip directive" {
    try expectMalformed("// EXPECT: none\n// SKIP_FRONTEND: zig_0_14", 2, "unknown frontend");
    try expectMalformed("// EXPECT: none\n// SKIP_FRONTEND:zig_0_15", 2, "expected '// SKIP_FRONTEND: ");
    try expectMalformed("// EXPECT: none\nconst x = 1; // SKIP_FRONTEND: zig_0_15", 2, "line of its own");
}

test "ExpectedDiagnostic.matches compares only the specified fields" {
    const diag = Diagnostic{
        .file_path = "test.zig",
        .rule_id = "test-rule",
        .severity = .warning,
        .message = "Declaration 'foo' is unused",
        .range = .{
            .start = .{ .line = 5, .column = 10 },
            .end = .{ .line = 5, .column = 15 },
        },
    };

    try std.testing.expect((ExpectedDiagnostic{ .rule = "test-rule" }).matches(diag));
    try std.testing.expect((ExpectedDiagnostic{ .rule = "test-rule", .line = 5, .col = 10, .severity = .warning, .message = "'foo' is unused" }).matches(diag));
    try std.testing.expect(!(ExpectedDiagnostic{ .rule = "other-rule" }).matches(diag));
    try std.testing.expect(!(ExpectedDiagnostic{ .rule = "test-rule", .line = 6 }).matches(diag));
    try std.testing.expect(!(ExpectedDiagnostic{ .rule = "test-rule", .col = 11 }).matches(diag));
    try std.testing.expect(!(ExpectedDiagnostic{ .rule = "test-rule", .severity = .err }).matches(diag));
    try std.testing.expect(!(ExpectedDiagnostic{ .rule = "test-rule", .message = "foo is unused" }).matches(diag));
}
