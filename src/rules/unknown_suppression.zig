const std = @import("std");
const Rule = @import("../rule.zig").Rule;
const RuleError = @import("../rule.zig").RuleError;
const Diagnostic = @import("../rule.zig").Diagnostic;
const Source = @import("../source.zig").Source;
const suppression = @import("../suppression.zig");
const name_suggestion = @import("../name_suggestion.zig");
const registry = @import("../cli/registry.zig");
const rule_names = @import("../cli/rule_names.zig");

/// Rule that reports a suppression comment that names a rule that zwanzig does not know.
/// Such a name suppresses nothing, so the comment does not do what its author expects.
pub const UnknownSuppressionRule = struct {
    pub const rule: Rule = Rule{
        .name = "unknown-suppression",
        .default_severity = .warning,
        .needs_syntax_tree = false,
        .checkFn = check,
    };

    fn check(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
    ) RuleError!void {
        const known: []const []const u8 = &registry.known_names;
        var directives = suppression.DirectiveIterator.init(src.getContent());
        while (directives.next()) |directive| {
            var names = directive.ruleNames();
            while (names.next()) |rule_name| {
                if (rule_names.isKnown(known, rule_name.name)) continue;

                const message = if (name_suggestion.closest(known, rule_name.name)) |suggestion|
                    try std.fmt.allocPrint(
                        allocator,
                        "Suppression comment names the unknown rule '{s}'; did you mean '{s}'?",
                        .{ rule_name.name, suggestion },
                    )
                else
                    try std.fmt.allocPrint(
                        allocator,
                        "Suppression comment names the unknown rule '{s}'",
                        .{rule_name.name},
                    );
                defer allocator.free(message);

                const range = try src.byteRangeToSourceRange(rule_name.start, rule_name.start + rule_name.name.len);
                var diag = try Diagnostic.init(allocator, src.getFilePath(), rule.name, rule.default_severity, message, range);
                errdefer diag.deinit(allocator);
                try diagnostics.append(allocator, diag);
            }
        }
    }
};
