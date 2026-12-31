const std = @import("std");
const compat = @import("../compat.zig");
const args_mod = @import("args.zig");
const config = @import("../config.zig");
const RuleFilter = @import("../rule_filter.zig").RuleFilter;
const AnalysisLimits = @import("../engine/base.zig").AnalysisLimits;

const CliArgs = args_mod.CliArgs;

pub const MergedConfig = struct {
    rule_filter: RuleFilter,
    rules: []const config.RuleSettings = &.{},
    analysis_limits: AnalysisLimits,
    resource_models: []const config.ResourceModel = &.{},
    escape_models: []const config.EscapeModel = &.{},
    escape_max_depth: ?u32 = null,
    /// The `exclude` patterns of the config file, as written. The patterns of `--exclude`
    /// stay in `CliArgs`: the two lists have different base directories.
    config_exclude: []const []const u8 = &.{},
};

fn defaultRuleFilter(allocator: std.mem.Allocator) !RuleFilter {
    var rule_names = try allocator.alloc([]const u8, 1);
    errdefer allocator.free(rule_names);
    rule_names[0] = try allocator.dupe(u8, "sentinel-alloc");
    return .{ .blocklist = rule_names };
}

pub const default_config_path = ".zwanzig.json";

pub fn configPath(cli_args: CliArgs) []const u8 {
    return cli_args.config_path orelse default_config_path;
}

/// Loads the config file of the run. Returns null when the user did not name a config file
/// and the default one does not exist. On an error, `diagnostic` has the detail.
pub fn loadConfigFile(
    io_context: *compat.Context,
    allocator: std.mem.Allocator,
    cli_args: CliArgs,
    diagnostic: *config.Diagnostic,
) config.ConfigError!?config.Config {
    return config.loadConfig(io_context, allocator, configPath(cli_args), diagnostic) catch |err| {
        if (err == config.ConfigError.FileNotFound and cli_args.config_path == null) return null;
        return err;
    };
}

/// Merges the command line with the loaded config file and takes ownership of the config.
pub fn mergeLoadedConfig(allocator: std.mem.Allocator, cli_args: CliArgs, loaded: ?config.Config) std.mem.Allocator.Error!MergedConfig {
    var loaded_config = loaded orelse {
        const rule_filter = switch (cli_args.rule_filter) {
            .none => try defaultRuleFilter(allocator),
            else => cli_args.rule_filter,
        };
        return .{
            .rule_filter = rule_filter,
            .analysis_limits = (AnalysisLimits{}).withOverrides(cli_args),
            .escape_max_depth = null,
        };
    };

    const rule_filter = switch (cli_args.rule_filter) {
        .none => loaded_config.rule_filter,
        .allowlist, .blocklist => blk: {
            const config_filter = loaded_config.rule_filter;
            loaded_config.rule_filter = .none;
            var filter_only: config.Config = .{ .rule_filter = config_filter };
            filter_only.deinit(allocator);
            break :blk cli_args.rule_filter;
        },
    };
    return .{
        .rule_filter = rule_filter,
        .analysis_limits = (AnalysisLimits{}).withOverrides(loaded_config).withOverrides(cli_args),
        .rules = loaded_config.rules,
        .resource_models = loaded_config.resource_models,
        .escape_models = loaded_config.escape_models,
        .escape_max_depth = loaded_config.escape_max_depth,
        .config_exclude = loaded_config.exclude,
    };
}

fn mergeConfigForTest(io_context: *compat.Context, allocator: std.mem.Allocator, cli_args: CliArgs) !MergedConfig {
    var diagnostic: config.Diagnostic = .{};
    defer diagnostic.deinit(allocator);
    var loaded = try loadConfigFile(io_context, allocator, cli_args, &diagnostic);
    errdefer if (loaded) |*loaded_config| loaded_config.deinit(allocator);
    return mergeLoadedConfig(allocator, cli_args, loaded);
}

pub fn freeMergedConfig(allocator: std.mem.Allocator, cli_args: CliArgs, merged: MergedConfig) void {
    switch (merged.rule_filter) {
        .allowlist => |list| {
            const should_free = switch (cli_args.rule_filter) {
                .allowlist => |cli_list| list.ptr != cli_list.ptr,
                else => true,
            };
            if (should_free) {
                for (list) |rule_name| {
                    allocator.free(rule_name);
                }
                allocator.free(list);
            }
        },
        .blocklist => |list| {
            const should_free = switch (cli_args.rule_filter) {
                .blocklist => |cli_list| list.ptr != cli_list.ptr,
                else => true,
            };
            if (should_free) {
                for (list) |rule_name| {
                    allocator.free(rule_name);
                }
                allocator.free(list);
            }
        },
        .none => {},
    }

    config.freeStrings(allocator, merged.config_exclude);
    config.freeRuleSettings(allocator, merged.rules, merged.rules);

    config.freeResourceModels(allocator, merged.resource_models, merged.resource_models);
    config.freeEscapeModels(allocator, merged.escape_models, merged.escape_models);
}

test "mergeConfig: CLI overrides config allowlist" {
    const allocator = std.testing.allocator;
    const io_context = compat.defaultContext();

    var tmp_dir = compat.TestDir.init();
    defer tmp_dir.cleanup();

    var tmp_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path = try std.fmt.bufPrint(&tmp_path_buf, "{s}", .{tmp_dir.path()});

    var config_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const config_path = try std.fmt.bufPrint(&config_path_buf, "{s}/.zwanzig.json", .{tmp_path});

    const config_content =
        \\{
        \\  "enabled_rules": ["empty-catch"]
        \\}
    ;
    try tmp_dir.writeFile(".zwanzig.json", config_content);

    const cli_allowlist = [_][]const u8{"dupe-import"};
    const cli_args = CliArgs{
        .paths = &.{},
        .rule_filter = .{ .allowlist = &cli_allowlist },
        .build_metadata = null,
        .config_path = config_path,
        .output_format = .text,
        .use_cache = false,
        .max_worklist_steps = null,
        .max_states_per_point = null,
        .use_widening = null,
        .dump_cfg_dir = null,
        .dump_exploded_graph_dir = null,
        .dump_annotated_cfg_dir = null,
        .dump_path_trace_dir = null,
        .thread_count = 1,
    };

    const result = try mergeConfigForTest(io_context, allocator, cli_args);
    defer freeMergedConfig(allocator, cli_args, result);

    switch (result.rule_filter) {
        .allowlist => |list| {
            try std.testing.expectEqual(@as(usize, 1), list.len);
            try std.testing.expectEqualStrings("dupe-import", list[0]);
        },
        else => return error.UnexpectedFilterType,
    }
}

test "mergeConfig: uses config when no CLI filter" {
    const allocator = std.testing.allocator;
    const io_context = compat.defaultContext();

    var tmp_dir = compat.TestDir.init();
    defer tmp_dir.cleanup();

    var tmp_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path = try std.fmt.bufPrint(&tmp_path_buf, "{s}", .{tmp_dir.path()});

    var config_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const config_path = try std.fmt.bufPrint(&config_path_buf, "{s}/.zwanzig.json", .{tmp_path});

    const config_content =
        \\{
        \\  "disabled_rules": ["todo"]
        \\}
    ;
    try tmp_dir.writeFile(".zwanzig.json", config_content);

    const cli_args = CliArgs{
        .paths = &.{},
        .rule_filter = .none,
        .build_metadata = null,
        .config_path = config_path,
        .output_format = .text,
        .use_cache = false,
        .max_worklist_steps = null,
        .max_states_per_point = null,
        .use_widening = null,
        .dump_cfg_dir = null,
        .dump_exploded_graph_dir = null,
        .dump_annotated_cfg_dir = null,
        .dump_path_trace_dir = null,
        .thread_count = 1,
    };

    const result = try mergeConfigForTest(io_context, allocator, cli_args);
    defer freeMergedConfig(allocator, cli_args, result);

    switch (result.rule_filter) {
        .blocklist => |list| {
            try std.testing.expectEqual(@as(usize, 1), list.len);
            try std.testing.expectEqualStrings("todo", list[0]);
        },
        else => return error.UnexpectedFilterType,
    }
}

test "mergeConfig: the exclude patterns of the config stay when the CLI replaces the rule filter" {
    const allocator = std.testing.allocator;
    const io_context = compat.defaultContext();

    var tmp_dir = compat.TestDir.init();
    defer tmp_dir.cleanup();

    var config_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const config_path = try std.fmt.bufPrint(&config_path_buf, "{s}/.zwanzig.json", .{tmp_dir.path()});
    try tmp_dir.writeFile(".zwanzig.json",
        \\{
        \\  "enabled_rules": ["todo"],
        \\  "exclude": [".tmp", "vendor/**"]
        \\}
    );

    const cli_blocklist = [_][]const u8{"dupe-import"};
    const cli_exclude = [_][]const u8{"third_party"};
    const cli_args = CliArgs{
        .paths = &.{},
        .exclude = &cli_exclude,
        .rule_filter = .{ .blocklist = &cli_blocklist },
        .build_metadata = null,
        .config_path = config_path,
        .output_format = .text,
        .use_cache = false,
        .max_worklist_steps = null,
        .max_states_per_point = null,
        .use_widening = null,
        .dump_cfg_dir = null,
        .dump_exploded_graph_dir = null,
        .dump_annotated_cfg_dir = null,
        .dump_path_trace_dir = null,
        .thread_count = 1,
    };

    const result = try mergeConfigForTest(io_context, allocator, cli_args);
    defer freeMergedConfig(allocator, cli_args, result);

    try std.testing.expectEqual(@as(usize, 1), result.rule_filter.blocklist.len);
    try std.testing.expectEqual(@as(usize, 2), result.config_exclude.len);
    try std.testing.expectEqualStrings(".tmp", result.config_exclude[0]);
    try std.testing.expectEqualStrings("vendor/**", result.config_exclude[1]);
}

test "mergeConfig: the CLI limits override the config, and the config overrides the defaults" {
    const allocator = std.testing.allocator;

    var tmp_dir = compat.TestDir.init();
    defer tmp_dir.cleanup();

    var config_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const config_path = try std.fmt.bufPrint(&config_path_buf, "{s}/.zwanzig.json", .{tmp_dir.path()});
    try tmp_dir.writeFile(".zwanzig.json",
        \\{
        \\  "max_worklist_steps": 10,
        \\  "use_widening": false
        \\}
    );

    const cli_args = CliArgs{
        .paths = &.{},
        .rule_filter = .none,
        .build_metadata = null,
        .config_path = config_path,
        .output_format = .text,
        .use_cache = false,
        .max_worklist_steps = 20,
        .max_states_per_point = null,
        .use_widening = null,
        .dump_cfg_dir = null,
        .dump_exploded_graph_dir = null,
        .dump_annotated_cfg_dir = null,
        .dump_path_trace_dir = null,
        .thread_count = 1,
    };

    const result = try mergeConfigForTest(compat.defaultContext(), allocator, cli_args);
    defer freeMergedConfig(allocator, cli_args, result);

    try std.testing.expectEqual(AnalysisLimits{ .max_worklist_steps = 20, .use_widening = false }, result.analysis_limits);
}
