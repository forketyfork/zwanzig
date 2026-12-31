const std = @import("std");
const analyzer_mod = @import("../analyzer.zig");
const RuleFilter = @import("../rule_filter.zig").RuleFilter;
const build_metadata = @import("../build_metadata.zig");
const name_suggestion = @import("../name_suggestion.zig");
const config = @import("../config.zig");
const Severity = @import("../diagnostic.zig").Severity;

const OutputFormat = analyzer_mod.Analyzer.OutputFormat;
const BuildMetadata = build_metadata.BuildMetadata;
const TargetConfig = build_metadata.TargetConfig;

pub const CliArgs = struct {
    paths: []const []const u8,
    /// The values of `--exclude`, as written.
    exclude: []const []const u8 = &.{},
    rule_filter: RuleFilter,
    build_metadata: ?BuildMetadata,
    config_path: ?[]const u8,
    output_format: OutputFormat,
    /// The lowest severity of a finding that fails the run.
    fail_on: Severity = .hint,
    use_cache: bool,
    max_worklist_steps: ?usize,
    max_states_per_point: ?u32,
    use_widening: ?bool,
    dump_cfg_dir: ?[]const u8,
    dump_exploded_graph_dir: ?[]const u8,
    dump_annotated_cfg_dir: ?[]const u8,
    dump_path_trace_dir: ?[]const u8,
    thread_count: usize,
};

pub const CliError = error{
    MutuallyExclusiveFlags,
    MissingFlagValue,
    OutOfMemory,
    InvalidTargetTriple,
    InvalidOutputFormat,
    InvalidSeverity,
    InvalidNumericValue,
    UnknownFlag,
};

/// Every flag of the command line. `zwanzig --help` documents exactly this set.
pub const Flag = enum {
    help,
    version,
    file,
    exclude,
    do,
    skip,
    target,
    config,
    format,
    fail_on,
    max_steps,
    max_states_per_point,
    use_widening,
    cache,
    threads,
    dump_cfg,
    dump_exploded_graph,
    dump_annotated_cfg,
    dump_path_trace,

    pub fn name(flag: Flag) []const u8 {
        return switch (flag) {
            .help => "--help",
            .version => "--version",
            .file => "--file",
            .exclude => "--exclude",
            .do => "--do",
            .skip => "--skip",
            .target => "--target",
            .config => "--config",
            .format => "--format",
            .fail_on => "--fail-on",
            .max_steps => "--max-steps",
            .max_states_per_point => "--max-states-per-point",
            .use_widening => "--use-widening",
            .cache => "--cache",
            .threads => "--threads",
            .dump_cfg => "--dump-cfg",
            .dump_exploded_graph => "--dump-exploded-graph",
            .dump_annotated_cfg => "--dump-annotated-cfg",
            .dump_path_trace => "--dump-path-trace",
        };
    }

    pub fn takesValue(flag: Flag) bool {
        return switch (flag) {
            .help, .version, .use_widening, .cache => false,
            .file,
            .exclude,
            .do,
            .skip,
            .target,
            .config,
            .format,
            .fail_on,
            .max_steps,
            .max_states_per_point,
            .threads,
            .dump_cfg,
            .dump_exploded_graph,
            .dump_annotated_cfg,
            .dump_path_trace,
            => true,
        };
    }

    fn fromArgument(arg: []const u8) ?Flag {
        if (std.mem.eql(u8, arg, short_help)) return .help;
        for (std.enums.values(Flag)) |flag| {
            if (std.mem.eql(u8, arg, flag.name())) return flag;
        }
        return null;
    }
};

const short_help = "-h";
const end_of_flags = "--";

pub const flag_names: [std.enums.values(Flag).len][]const u8 = blk: {
    var names: [std.enums.values(Flag).len][]const u8 = undefined;
    for (std.enums.values(Flag), 0..) |flag, i| names[i] = flag.name();
    break :blk names;
};

/// What a failed `parseArgs` is about.
pub const Diagnostic = struct {
    /// The flag that the error is about. Null for `UnknownFlag` and for the errors that are
    /// not about one flag.
    flag: ?Flag = null,
    /// The argument that the error is about, as the user wrote it: the unknown flag or the
    /// value that is not valid.
    argument: []const u8 = "",
};

pub const InfoRequest = enum { help, version };

/// Returns what the user asks zwanzig to print instead of an analysis. The arguments after
/// `--` are paths.
pub fn infoRequest(args: []const []const u8) ?InfoRequest {
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, end_of_flags)) return null;
        const flag = Flag.fromArgument(arg) orelse continue;
        switch (flag) {
            .help => return .help,
            .version => return .version,
            .file,
            .exclude,
            .do,
            .skip,
            .target,
            .config,
            .format,
            .fail_on,
            .max_steps,
            .max_states_per_point,
            .use_widening,
            .cache,
            .threads,
            .dump_cfg,
            .dump_exploded_graph,
            .dump_annotated_cfg,
            .dump_path_trace,
            => {},
        }
    }
    return null;
}

fn outputFormatFromString(s: []const u8) ?OutputFormat {
    if (std.mem.eql(u8, s, "text")) return .text;
    if (std.mem.eql(u8, s, "json")) return .json;
    if (std.mem.eql(u8, s, "sarif")) return .sarif;
    if (std.mem.eql(u8, s, "github")) return .github;
    return null;
}

fn parsePositive(comptime T: type, text: []const u8) CliError!T {
    const parsed = std.fmt.parseInt(T, text, 10) catch return CliError.InvalidNumericValue;
    if (parsed == 0) return CliError.InvalidNumericValue;
    return parsed;
}

/// An argument is a flag when it starts with `-`. A lone `-` is a path, and so is every
/// argument after `--`.
fn looksLikeFlag(arg: []const u8) bool {
    return arg.len > 1 and arg[0] == '-';
}

/// Parses the command line. On an error that is about one argument, `diagnostic` says which.
pub fn parseArgs(allocator: std.mem.Allocator, args: []const []const u8, diagnostic: *Diagnostic) CliError!CliArgs {
    var paths: std.ArrayList([]const u8) = .empty;
    errdefer paths.deinit(allocator);

    var exclude: std.ArrayList([]const u8) = .empty;
    errdefer exclude.deinit(allocator);

    var do_rules: std.ArrayList([]const u8) = .empty;
    errdefer do_rules.deinit(allocator);

    var skip_rules: std.ArrayList([]const u8) = .empty;
    errdefer skip_rules.deinit(allocator);

    var target_triple: ?[]const u8 = null;
    var config_path: ?[]const u8 = null;
    var output_format: OutputFormat = .text;
    var fail_on: Severity = .hint;
    var use_cache: bool = false;
    var max_worklist_steps: ?usize = null;
    var max_states_per_point: ?u32 = null;
    var use_widening: ?bool = null;
    var dump_cfg_dir: ?[]const u8 = null;
    var dump_exploded_graph_dir: ?[]const u8 = null;
    var dump_annotated_cfg_dir: ?[]const u8 = null;
    var dump_path_trace_dir: ?[]const u8 = null;
    // zwanzig-disable-next-line: swallowed-error
    var thread_count: usize = std.Thread.getCpuCount() catch 1;
    var build_meta: ?BuildMetadata = null;
    errdefer {
        if (build_meta) |*meta| {
            meta.deinit(allocator);
        }
    }

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];

        if (std.mem.eql(u8, arg, end_of_flags)) {
            try paths.appendSlice(allocator, args[i + 1 ..]);
            break;
        }
        if (!looksLikeFlag(arg)) {
            try paths.append(allocator, arg);
            continue;
        }
        const flag = Flag.fromArgument(arg) orelse {
            diagnostic.* = .{ .argument = arg };
            return CliError.UnknownFlag;
        };

        var value: []const u8 = "";
        if (flag.takesValue()) {
            if (i + 1 >= args.len or std.mem.startsWith(u8, args[i + 1], "--")) {
                diagnostic.* = .{ .flag = flag };
                return CliError.MissingFlagValue;
            }
            i += 1;
            value = args[i];
        }
        diagnostic.* = .{ .flag = flag, .argument = value };

        switch (flag) {
            // `infoRequest` answers these before the command line is parsed.
            .help, .version => {},
            .do => try do_rules.append(allocator, value),
            .skip => try skip_rules.append(allocator, value),
            .file => try paths.append(allocator, value),
            .exclude => try exclude.append(allocator, value),
            .target => target_triple = value,
            .config => config_path = value,
            .format => output_format = outputFormatFromString(value) orelse return CliError.InvalidOutputFormat,
            .fail_on => fail_on = (std.meta.stringToEnum(config.SeverityName, value) orelse return CliError.InvalidSeverity).severity(),
            .cache => use_cache = true,
            .max_steps => max_worklist_steps = try parsePositive(usize, value),
            .max_states_per_point => max_states_per_point = try parsePositive(u32, value),
            .use_widening => use_widening = true,
            .dump_cfg => dump_cfg_dir = value,
            .dump_exploded_graph => dump_exploded_graph_dir = value,
            .dump_annotated_cfg => dump_annotated_cfg_dir = value,
            .dump_path_trace => dump_path_trace_dir = value,
            .threads => thread_count = try parsePositive(usize, value),
        }
    }

    if (do_rules.items.len > 0 and skip_rules.items.len > 0) {
        return CliError.MutuallyExclusiveFlags;
    }

    const rule_filter: RuleFilter = if (do_rules.items.len > 0)
        .{ .allowlist = try do_rules.toOwnedSlice(allocator) }
    else if (skip_rules.items.len > 0)
        .{ .blocklist = try skip_rules.toOwnedSlice(allocator) }
    else
        .none;

    if (target_triple) |triple| {
        const target_config = TargetConfig.fromTriple(allocator, triple) catch |err| {
            if (err != error.InvalidTargetTriple) return CliError.OutOfMemory;
            diagnostic.* = .{ .flag = .target, .argument = triple };
            return CliError.InvalidTargetTriple;
        };
        build_meta = BuildMetadata.init(target_config, null);
    } else {
        build_meta = BuildMetadata.fromNative();
    }

    const owned_exclude = try exclude.toOwnedSlice(allocator);
    errdefer allocator.free(owned_exclude);

    return CliArgs{
        .paths = try paths.toOwnedSlice(allocator),
        .exclude = owned_exclude,
        .rule_filter = rule_filter,
        .build_metadata = build_meta,
        .config_path = config_path,
        .output_format = output_format,
        .fail_on = fail_on,
        .use_cache = use_cache,
        .max_worklist_steps = max_worklist_steps,
        .max_states_per_point = max_states_per_point,
        .use_widening = use_widening,
        .dump_cfg_dir = dump_cfg_dir,
        .dump_exploded_graph_dir = dump_exploded_graph_dir,
        .dump_annotated_cfg_dir = dump_annotated_cfg_dir,
        .dump_path_trace_dir = dump_path_trace_dir,
        .thread_count = thread_count,
    };
}

/// Writes the message for a failed `parseArgs`.
pub fn writeParseError(writer: *std.Io.Writer, err: CliError, diagnostic: Diagnostic) std.Io.Writer.Error!void {
    const flag_name = if (diagnostic.flag) |flag| flag.name() else "";
    switch (err) {
        CliError.MutuallyExclusiveFlags => try writer.writeAll("Error: --do and --skip are mutually exclusive\n"),
        CliError.MissingFlagValue => try writer.print("Error: flag '{s}' requires a value\n", .{flag_name}),
        CliError.OutOfMemory => try writer.writeAll("Error: Out of memory\n"),
        CliError.InvalidTargetTriple => try writer.print(
            "Error: invalid target triple '{s}' for {s} (use <arch>-<os> or <arch>-<os>-<abi>)\n",
            .{ diagnostic.argument, flag_name },
        ),
        CliError.InvalidOutputFormat => try writer.print(
            "Error: invalid output format '{s}' for {s} (use 'text', 'json', 'sarif', or 'github')\n",
            .{ diagnostic.argument, flag_name },
        ),
        CliError.InvalidSeverity => try writer.print(
            "Error: invalid severity '{s}' for {s} (use 'error', 'warning', or 'hint')\n",
            .{ diagnostic.argument, flag_name },
        ),
        CliError.InvalidNumericValue => try writer.print(
            "Error: invalid value '{s}' for {s}: expected a positive integer\n",
            .{ diagnostic.argument, flag_name },
        ),
        CliError.UnknownFlag => try writeUnknownFlag(writer, diagnostic.argument),
    }
}

fn writeUnknownFlag(writer: *std.Io.Writer, argument: []const u8) std.Io.Writer.Error!void {
    if (std.mem.indexOfScalar(u8, argument, '=')) |equals| {
        if (Flag.fromArgument(argument[0..equals])) |flag| {
            if (flag.takesValue()) {
                try writer.print(
                    "Error: unknown flag '{s}'; write the value as a separate argument: {s} {s}\n",
                    .{ argument, flag.name(), argument[equals + 1 ..] },
                );
            } else {
                try writer.print("Error: unknown flag '{s}'; {s} does not take a value\n", .{ argument, flag.name() });
            }
            return;
        }
    }
    try writer.print("Error: unknown flag '{s}'", .{argument});
    if (name_suggestion.closest(&flag_names, argument)) |suggestion| {
        try writer.print("; did you mean '{s}'?", .{suggestion});
    }
    try writer.writeAll("\nRun 'zwanzig --help' for the list of flags. A path that starts with '-' goes after '--'.\n");
}

pub fn freeCliArgs(allocator: std.mem.Allocator, cli_args: CliArgs) void {
    allocator.free(cli_args.paths);
    allocator.free(cli_args.exclude);
    switch (cli_args.rule_filter) {
        .allowlist => |list| allocator.free(list),
        .blocklist => |list| allocator.free(list),
        .none => {},
    }
    if (cli_args.build_metadata) |*meta_const| {
        var meta = meta_const.*;
        meta.deinit(allocator);
    }
}

fn parseForTest(allocator: std.mem.Allocator, args: []const []const u8) CliError!CliArgs {
    var diagnostic: Diagnostic = .{};
    return parseArgs(allocator, args, &diagnostic);
}

test "parseArgs: paths only" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "zwanzig", "file1.zig", "file2.zig" };
    const result = try parseForTest(allocator, &args);
    defer freeCliArgs(allocator, result);

    try std.testing.expectEqual(@as(usize, 2), result.paths.len);
    try std.testing.expectEqualStrings("file1.zig", result.paths[0]);
    try std.testing.expectEqualStrings("file2.zig", result.paths[1]);
    try std.testing.expectEqual(RuleFilter.none, result.rule_filter);
}

test "parseArgs: --do flag" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "zwanzig", "--do", "empty-catch", "file.zig" };
    const result = try parseForTest(allocator, &args);
    defer freeCliArgs(allocator, result);

    try std.testing.expectEqual(@as(usize, 1), result.paths.len);
    try std.testing.expectEqualStrings("file.zig", result.paths[0]);

    switch (result.rule_filter) {
        .allowlist => |list| {
            try std.testing.expectEqual(@as(usize, 1), list.len);
            try std.testing.expectEqualStrings("empty-catch", list[0]);
        },
        else => return error.UnexpectedFilterType,
    }
}

test "parseArgs: multiple --do flags" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "zwanzig", "--do", "empty-catch", "--do", "unused-var", "file.zig" };
    const result = try parseForTest(allocator, &args);
    defer freeCliArgs(allocator, result);

    switch (result.rule_filter) {
        .allowlist => |list| {
            try std.testing.expectEqual(@as(usize, 2), list.len);
            try std.testing.expectEqualStrings("empty-catch", list[0]);
            try std.testing.expectEqualStrings("unused-var", list[1]);
        },
        else => return error.UnexpectedFilterType,
    }
}

test "parseArgs: --skip flag" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "zwanzig", "--skip", "empty-catch", "file.zig" };
    const result = try parseForTest(allocator, &args);
    defer freeCliArgs(allocator, result);

    try std.testing.expectEqual(@as(usize, 1), result.paths.len);

    switch (result.rule_filter) {
        .blocklist => |list| {
            try std.testing.expectEqual(@as(usize, 1), list.len);
            try std.testing.expectEqualStrings("empty-catch", list[0]);
        },
        else => return error.UnexpectedFilterType,
    }
}

test "parseArgs: multiple --skip flags" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "zwanzig", "--skip", "empty-catch", "--skip", "unused-var", "file.zig" };
    const result = try parseForTest(allocator, &args);
    defer freeCliArgs(allocator, result);

    switch (result.rule_filter) {
        .blocklist => |list| {
            try std.testing.expectEqual(@as(usize, 2), list.len);
            try std.testing.expectEqualStrings("empty-catch", list[0]);
            try std.testing.expectEqualStrings("unused-var", list[1]);
        },
        else => return error.UnexpectedFilterType,
    }
}

test "parseArgs: --do and --skip mutually exclusive" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "zwanzig", "--do", "rule1", "--skip", "rule2", "file.zig" };
    const result = parseForTest(allocator, &args);

    try std.testing.expectError(CliError.MutuallyExclusiveFlags, result);
}

test "parseArgs: --do without value" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "zwanzig", "--do" };
    const result = parseForTest(allocator, &args);

    try std.testing.expectError(CliError.MissingFlagValue, result);
}

test "parseArgs: --skip without value" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "zwanzig", "--skip" };
    const result = parseForTest(allocator, &args);

    try std.testing.expectError(CliError.MissingFlagValue, result);
}

test "parseArgs: --do with flag as value" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "zwanzig", "--do", "--skip", "rule" };
    const result = parseForTest(allocator, &args);

    try std.testing.expectError(CliError.MissingFlagValue, result);
}

test "parseArgs: --skip with flag as value" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "zwanzig", "--skip", "--do", "rule" };
    const result = parseForTest(allocator, &args);

    try std.testing.expectError(CliError.MissingFlagValue, result);
}

test "parseArgs: paths before and after flags" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "zwanzig", "file1.zig", "--do", "empty-catch", "file2.zig" };
    const result = try parseForTest(allocator, &args);
    defer freeCliArgs(allocator, result);

    try std.testing.expectEqual(@as(usize, 2), result.paths.len);
    try std.testing.expectEqualStrings("file1.zig", result.paths[0]);
    try std.testing.expectEqualStrings("file2.zig", result.paths[1]);
}

test "parseArgs: --file flag" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "zwanzig", "--file", "src", "--file", "tests" };
    const result = try parseForTest(allocator, &args);
    defer freeCliArgs(allocator, result);

    try std.testing.expectEqual(@as(usize, 2), result.paths.len);
    try std.testing.expectEqualStrings("src", result.paths[0]);
    try std.testing.expectEqualStrings("tests", result.paths[1]);
}

test "parseArgs: --file without value" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "zwanzig", "--file" };
    const result = parseForTest(allocator, &args);

    try std.testing.expectError(CliError.MissingFlagValue, result);
}

test "parseArgs: --file mixed with positional" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "zwanzig", "--file", "src", "file.zig" };
    const result = try parseForTest(allocator, &args);
    defer freeCliArgs(allocator, result);

    try std.testing.expectEqual(@as(usize, 2), result.paths.len);
    try std.testing.expectEqualStrings("src", result.paths[0]);
    try std.testing.expectEqualStrings("file.zig", result.paths[1]);
}

test "parseArgs: empty paths" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{"zwanzig"};
    const result = try parseForTest(allocator, &args);
    defer freeCliArgs(allocator, result);

    try std.testing.expectEqual(@as(usize, 0), result.paths.len);
}

test "parseArgs: --target flag" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "zwanzig", "--target", "x86_64-linux-gnu", "file.zig" };
    const result = try parseForTest(allocator, &args);
    defer freeCliArgs(allocator, result);

    try std.testing.expectEqual(@as(usize, 1), result.paths.len);
    try std.testing.expectEqualStrings("file.zig", result.paths[0]);

    try std.testing.expect(result.build_metadata != null);
    const metadata = result.build_metadata.?;
    try std.testing.expectEqual(build_metadata.TargetArch.x86_64, metadata.target.arch);
    try std.testing.expectEqual(build_metadata.TargetOS.linux, metadata.target.os);
    try std.testing.expect(metadata.target.abi != null);
    try std.testing.expectEqualStrings("gnu", metadata.target.abi.?);
}

test "parseArgs: --target without ABI" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "zwanzig", "--target", "aarch64-macos", "file.zig" };
    const result = try parseForTest(allocator, &args);
    defer freeCliArgs(allocator, result);

    try std.testing.expect(result.build_metadata != null);
    const metadata = result.build_metadata.?;
    try std.testing.expectEqual(build_metadata.TargetArch.aarch64, metadata.target.arch);
    try std.testing.expectEqual(build_metadata.TargetOS.macos, metadata.target.os);
    try std.testing.expectEqual(@as(?[]const u8, null), metadata.target.abi);
}

test "parseArgs: --target without value" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "zwanzig", "--target" };
    const result = parseForTest(allocator, &args);

    try std.testing.expectError(CliError.MissingFlagValue, result);
}

test "parseArgs: invalid target triple" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "zwanzig", "--target", "invalid" };
    const result = parseForTest(allocator, &args);

    try std.testing.expectError(CliError.InvalidTargetTriple, result);
}

test "parseArgs: --config flag" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "zwanzig", "--config", "custom.json", "file.zig" };
    const result = try parseForTest(allocator, &args);
    defer freeCliArgs(allocator, result);

    try std.testing.expectEqual(@as(usize, 1), result.paths.len);
    try std.testing.expectEqualStrings("file.zig", result.paths[0]);
    try std.testing.expect(result.config_path != null);
    try std.testing.expectEqualStrings("custom.json", result.config_path.?);
}

test "parseArgs: --config without value" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "zwanzig", "--config" };
    const result = parseForTest(allocator, &args);

    try std.testing.expectError(CliError.MissingFlagValue, result);
}

test "parseArgs: --exclude collects the patterns in order and leaves the paths" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "zwanzig", "--exclude", ".tmp", "src", "--exclude", "vendor/**", "tests" };
    const result = try parseForTest(allocator, &args);
    defer freeCliArgs(allocator, result);

    try std.testing.expectEqual(@as(usize, 2), result.exclude.len);
    try std.testing.expectEqualStrings(".tmp", result.exclude[0]);
    try std.testing.expectEqualStrings("vendor/**", result.exclude[1]);
    try std.testing.expectEqual(@as(usize, 2), result.paths.len);
    try std.testing.expectEqualStrings("src", result.paths[0]);
    try std.testing.expectEqualStrings("tests", result.paths[1]);
}

test "parseArgs: --exclude without value" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(CliError.MissingFlagValue, parseForTest(allocator, &.{ "zwanzig", "--exclude" }));
    try std.testing.expectError(CliError.MissingFlagValue, parseForTest(allocator, &.{ "zwanzig", "--exclude", "--cache" }));
}

fn expectParseError(expected_error: CliError, expected_message: []const u8, args: []const []const u8) !void {
    var diagnostic: Diagnostic = .{};
    try std.testing.expectError(expected_error, parseArgs(std.testing.allocator, args, &diagnostic));

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try writeParseError(&output.writer, expected_error, diagnostic);
    try std.testing.expectEqualStrings(expected_message, output.written());
}

const flag_list_hint = "\nRun 'zwanzig --help' for the list of flags. A path that starts with '-' goes after '--'.\n";

test "parseArgs: an unknown flag is an error that names it and the closest flag" {
    try expectParseError(
        CliError.UnknownFlag,
        "Error: unknown flag '--exclud'; did you mean '--exclude'?" ++ flag_list_hint,
        &.{ "zwanzig", "--exclud", "vendor", "." },
    );
    try expectParseError(
        CliError.UnknownFlag,
        "Error: unknown flag '--no-such-flag'" ++ flag_list_hint,
        &.{ "zwanzig", "--no-such-flag", "--do", "dupe-import", "b.zig" },
    );
    try expectParseError(
        CliError.UnknownFlag,
        "Error: unknown flag '--max-step'; did you mean '--max-steps'?" ++ flag_list_hint,
        &.{ "zwanzig", "src", "--max-step", "10" },
    );
}

test "parseArgs: an argument with one '-' is a flag, a lone '-' is a path" {
    try expectParseError(
        CliError.UnknownFlag,
        "Error: unknown flag '-threads'; did you mean '--threads'?" ++ flag_list_hint,
        &.{ "zwanzig", "-threads", "2", "src" },
    );
    try expectParseError(CliError.UnknownFlag, "Error: unknown flag '-v'" ++ flag_list_hint, &.{ "zwanzig", "-v" });

    const allocator = std.testing.allocator;
    const result = try parseForTest(allocator, &.{ "zwanzig", "-" });
    defer freeCliArgs(allocator, result);
    try std.testing.expectEqual(@as(usize, 1), result.paths.len);
    try std.testing.expectEqualStrings("-", result.paths[0]);
}

test "parseArgs: a flag with '=' is an error that says how to write the value" {
    try expectParseError(
        CliError.UnknownFlag,
        "Error: unknown flag '--do=dupe-import'; write the value as a separate argument: --do dupe-import\n",
        &.{ "zwanzig", "--do=dupe-import", "src" },
    );
    try expectParseError(
        CliError.UnknownFlag,
        "Error: unknown flag '--cache=true'; --cache does not take a value\n",
        &.{ "zwanzig", "--cache=true", "src" },
    );
    try expectParseError(
        CliError.UnknownFlag,
        "Error: unknown flag '--nope=1'" ++ flag_list_hint,
        &.{ "zwanzig", "--nope=1" },
    );
}

test "parseArgs: every argument after '--' is a path" {
    const allocator = std.testing.allocator;
    const result = try parseForTest(allocator, &.{ "zwanzig", "--do", "dupe-import", "src", "--", "-odd.zig", "--cache", "--no-such-flag", "--" });
    defer freeCliArgs(allocator, result);

    try std.testing.expectEqual(@as(usize, 5), result.paths.len);
    try std.testing.expectEqualStrings("src", result.paths[0]);
    try std.testing.expectEqualStrings("-odd.zig", result.paths[1]);
    try std.testing.expectEqualStrings("--cache", result.paths[2]);
    try std.testing.expectEqualStrings("--no-such-flag", result.paths[3]);
    try std.testing.expectEqualStrings("--", result.paths[4]);
    try std.testing.expect(!result.use_cache);
    try std.testing.expectEqual(@as(usize, 1), result.rule_filter.allowlist.len);
}

test "parseArgs: a value can start with one '-'" {
    const allocator = std.testing.allocator;
    const result = try parseForTest(allocator, &.{ "zwanzig", "--exclude", "-generated", "--file", "-odd.zig" });
    defer freeCliArgs(allocator, result);

    try std.testing.expectEqualStrings("-generated", result.exclude[0]);
    try std.testing.expectEqualStrings("-odd.zig", result.paths[0]);
}

test "parseArgs: errors about a value name the flag and the value" {
    try expectParseError(CliError.MissingFlagValue, "Error: flag '--config' requires a value\n", &.{ "zwanzig", "src", "--config" });
    try expectParseError(CliError.MissingFlagValue, "Error: flag '--do' requires a value\n", &.{ "zwanzig", "--do", "--", "src" });
    try expectParseError(
        CliError.InvalidNumericValue,
        "Error: invalid value '0' for --threads: expected a positive integer\n",
        &.{ "zwanzig", "--threads", "0" },
    );
    try expectParseError(
        CliError.InvalidNumericValue,
        "Error: invalid value 'many' for --max-states-per-point: expected a positive integer\n",
        &.{ "zwanzig", "--max-steps", "5", "--max-states-per-point", "many" },
    );
    try expectParseError(
        CliError.InvalidOutputFormat,
        "Error: invalid output format 'xml' for --format (use 'text', 'json', 'sarif', or 'github')\n",
        &.{ "zwanzig", "--format", "xml" },
    );
    try expectParseError(
        CliError.InvalidTargetTriple,
        "Error: invalid target triple 'invalid' for --target (use <arch>-<os> or <arch>-<os>-<abi>)\n",
        &.{ "zwanzig", "--cache", "--target", "invalid" },
    );
    try expectParseError(
        CliError.MutuallyExclusiveFlags,
        "Error: --do and --skip are mutually exclusive\n",
        &.{ "zwanzig", "--do", "dupe-import", "--skip", "dupe-import" },
    );
}

test "infoRequest: finds --help, -h and --version before '--'" {
    try std.testing.expectEqual(@as(?InfoRequest, .help), infoRequest(&.{ "zwanzig", "src", "--help" }));
    try std.testing.expectEqual(@as(?InfoRequest, .help), infoRequest(&.{ "zwanzig", "-h" }));
    try std.testing.expectEqual(@as(?InfoRequest, .version), infoRequest(&.{ "zwanzig", "--version", "--help" }));
    try std.testing.expectEqual(@as(?InfoRequest, null), infoRequest(&.{ "zwanzig", "src", "--", "--help" }));
    try std.testing.expectEqual(@as(?InfoRequest, null), infoRequest(&.{"zwanzig"}));
}

test "parseArgs: --fail-on takes a severity" {
    const allocator = std.testing.allocator;
    const default = try parseForTest(allocator, &.{ "zwanzig", "a.zig" });
    defer freeCliArgs(allocator, default);
    try std.testing.expectEqual(Severity.hint, default.fail_on);

    const result = try parseForTest(allocator, &.{ "zwanzig", "--fail-on", "error", "a.zig" });
    defer freeCliArgs(allocator, result);
    try std.testing.expectEqual(Severity.err, result.fail_on);

    try std.testing.expectError(CliError.InvalidSeverity, parseForTest(allocator, &.{ "zwanzig", "--fail-on", "off" }));
}
