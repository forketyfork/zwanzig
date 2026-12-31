const std = @import("std");
const analyzer_mod = @import("../analyzer.zig");
const Checker = @import("../checker.zig").Checker;
const Rule = @import("../rule.zig").Rule;
const DupeImportRule = @import("../rules/dupe_import.zig").DupeImportRule;
const TodoCommentRule = @import("../rules/todo_comment.zig").TodoCommentRule;
const FileAsStructRule = @import("../rules/file_as_struct.zig").FileAsStructRule;
const UnusedDeclRule = @import("../rules/unused_decl.zig").UnusedDeclRule;
const UnreachableCodeRule = @import("../rules/unreachable_code.zig").UnreachableCodeRule;
const EmptyDeferRule = @import("../rules/empty_defer.zig").EmptyDeferRule;
const EmptyErrdeferRule = @import("../rules/empty_errdefer.zig").EmptyErrdeferRule;
const ErrdeferWithoutErrorRule = @import("../rules/errdefer_without_error.zig").ErrdeferWithoutErrorRule;
const ShadowedVariableRule = @import("../rules/shadowed_variable.zig").ShadowedVariableRule;
const IdentifierStyleRule = @import("../rules/identifier_style.zig").IdentifierStyleRule;
const SentinelAllocRule = @import("../rules/sentinel_alloc.zig").SentinelAllocRule;
const UnusedParameterRule = @import("../rules/unused_parameter.zig").UnusedParameterRule;
const DeinitLifecycleRule = @import("../rules/deinit_lifecycle.zig").DeinitLifecycleRule;
const SuspiciousExpressionRule = @import("../rules/suspicious_expression.zig").SuspiciousExpressionRule;
const UnknownSuppressionRule = @import("../rules/unknown_suppression.zig").UnknownSuppressionRule;
const EmptyCatchEngineChecker = @import("../checkers/empty_catch_engine.zig").EmptyCatchEngineChecker;
const OptionalUnwrapEngineChecker = @import("../checkers/optional_unwrap_engine.zig").OptionalUnwrapEngineChecker;
const SwallowedErrorChecker = @import("../checkers/swallowed_error.zig").SwallowedErrorChecker;
const UnreachableCodeChecker = @import("../checkers/unreachable_code_checker.zig").UnreachableCodeChecker;
const StoreViolationsEngineChecker = @import("../checkers/store_violations_engine.zig").StoreViolationsEngineChecker;
const StackEscapeEngineChecker = @import("../checkers/stack_escape_engine.zig").StackEscapeEngineChecker;
const DivideByZeroEngineChecker = @import("../checkers/divide_by_zero_engine.zig").DivideByZeroEngineChecker;
const InvalidatedPointerChecker = @import("../checkers/invalidated_pointer.zig").InvalidatedPointerChecker;
const SliceBoundsEngineChecker = @import("../checkers/slice_bounds_engine.zig").SliceBoundsEngineChecker;

const Analyzer = analyzer_mod.Analyzer;

const rules = [_]*const Rule{
    &DupeImportRule.rule,
    &TodoCommentRule.rule,
    &FileAsStructRule.rule,
    &UnusedDeclRule.rule,
    &UnreachableCodeRule.rule,
    &EmptyDeferRule.rule,
    &EmptyErrdeferRule.rule,
    &ErrdeferWithoutErrorRule.rule,
    &ShadowedVariableRule.rule,
    &IdentifierStyleRule.rule,
    &SentinelAllocRule.rule,
    &UnusedParameterRule.rule,
    &DeinitLifecycleRule.rule,
    &SuspiciousExpressionRule.rule,
    &UnknownSuppressionRule.rule,
};

const checkers = [_]*const Checker{
    &EmptyCatchEngineChecker.checker,
    &OptionalUnwrapEngineChecker.checker,
    &SwallowedErrorChecker.checker,
    &UnreachableCodeChecker.checker,
    &StoreViolationsEngineChecker.checker,
    &StackEscapeEngineChecker.checker,
    &DivideByZeroEngineChecker.checker,
    &SliceBoundsEngineChecker.checker,
    &InvalidatedPointerChecker.checker,
};

/// The names that `--do`, `--skip`, `enabled_rules` and `disabled_rules` accept, in
/// alphabetical order. Rules and checkers share this namespace.
pub const known_names: [rules.len + checkers.len][]const u8 = blk: {
    @setEvalBranchQuota(100_000);
    var names: [rules.len + checkers.len][]const u8 = undefined;
    for (rules, 0..) |rule, i| names[i] = rule.name;
    for (checkers, rules.len..) |checker, i| names[i] = checker.name;
    std.mem.sort([]const u8, &names, {}, nameLessThan);
    break :blk names;
};

fn nameLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

pub fn registerDefaults(analyzer: *Analyzer) !void {
    for (rules) |rule| try analyzer.registerRule(rule);
    for (checkers) |checker| try analyzer.registerChecker(checker);
}

test "known_names has no duplicate: rules and checkers share one namespace" {
    for (known_names[1..], known_names[0 .. known_names.len - 1]) |name, previous| {
        try std.testing.expect(std.mem.lessThan(u8, previous, name));
    }
}
