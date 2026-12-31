const std = @import("std");
const builtin = @import("builtin");
const compat = @import("../compat.zig");
const analyzer_mod = @import("../analyzer.zig");
const Diagnostic = @import("../diagnostic.zig").Diagnostic;
const file_discovery = @import("../file_discovery.zig");
const build_options = @import("build_options");
const config = @import("../config.zig");
const build_metadata = @import("../build_metadata.zig");
const args_mod = @import("args.zig");
const merge_mod = @import("config_merge.zig");
const excludes_mod = @import("excludes.zig");
const ReadFailures = @import("../read_failure.zig").ReadFailures;
const registry = @import("registry.zig");
const rule_names = @import("rule_names.zig");
const RuleFilter = @import("../rule_filter.zig").RuleFilter;
const zig_version_check = @import("../zig_version_check.zig");

const Analyzer = analyzer_mod.Analyzer;
const AnalysisResult = analyzer_mod.AnalysisResult;
pub const CliArgs = args_mod.CliArgs;
const BuildMetadata = build_metadata.BuildMetadata;
const MergedConfig = merge_mod.MergedConfig;
const TargetConfig = build_metadata.TargetConfig;
const log = std.log.scoped(.zwanzig);

const WorkerContext = struct {
    analyzer: *Analyzer,
    files: []const []const u8,
    results: []?AnalysisResult,
    errors: []?anyerror,
};

fn workerTask(file_index: usize, ctx: *WorkerContext) void {
    // Use libc's allocator for per-task scratch. The engine eagerly frees its
    // temporaries (~1M allocations per file on a 3500-line input), so an arena
    // ends up retaining all of that churn until file-end, which on
    // engine-heavy files inflates peak RSS by an order of magnitude. libc
    // malloc has thread-local caches, so per-task usage doesn't contend.
    const file_path = ctx.files[file_index];
    const result = ctx.analyzer.analyzeFileResultWithScratchAllocator(file_path, std.heap.c_allocator);
    if (result) |r| {
        ctx.results[file_index] = r;
        ctx.errors[file_index] = null;
    } else |err| {
        ctx.results[file_index] = null;
        ctx.errors[file_index] = err;
    }
}

fn workerTaskAdapter(file_index: usize, context: *anyopaque) void {
    const ctx: *WorkerContext = @ptrCast(@alignCast(context));
    workerTask(file_index, ctx);
}

fn analyzeFilesParallel(
    analyzer: *Analyzer,
    files: []const []const u8,
    thread_count: usize,
    allocator: std.mem.Allocator,
    io_context: *compat.Context,
) !void {
    if (files.len == 0) return;

    const results = try allocator.alloc(?AnalysisResult, files.len);
    defer allocator.free(results);
    @memset(results, null);

    const errors = try allocator.alloc(?anyerror, files.len);
    defer allocator.free(errors);
    @memset(errors, null);

    var ctx = WorkerContext{
        .analyzer = analyzer,
        .files = files,
        .results = results,
        .errors = errors,
    };

    var executor = try compat.Executor.init(io_context, allocator, thread_count);
    defer executor.deinit();

    for (0..files.len) |i| {
        try executor.spawn(workerTaskAdapter, i, @ptrCast(&ctx));
    }
    try executor.wait();

    var first_error: ?anyerror = null;
    for (0..files.len) |i| {
        if (errors[i]) |err| {
            if (first_error == null) {
                first_error = err;
            }
        } else if (results[i]) |*result| {
            try analyzer.mergeResult(files[i], result);
        }
    }

    // Sort diagnostics for deterministic output ordering
    std.mem.sort(Diagnostic, analyzer.diagnostics.items, {}, Diagnostic.lessThan);

    if (first_error) |err| {
        return err;
    }
    if (analyzer.project) |*project| {
        if (project.firstFailure()) |err| return err;
        try project.addReadFailures(allocator, &analyzer.read_failures);
    }
}

fn writeUsage(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll("Usage: zwanzig [options] [path...]\n");
    try writer.writeAll("\nA static analyzer for Zig code.\n");
    try writer.writeAll("\nOptions:\n");
    try writer.writeAll("  -h, --help        Show this help message and exit\n");
    try writer.writeAll("  --version         Show version and exit\n");
    try writer.writeAll("  --file <path>     Specify a file or directory to analyze (can be repeated)\n");
    try writer.writeAll("  --exclude <pattern> Skip the matching files and directories inside a scanned\n");
    try writer.writeAll("                    directory (can be repeated; adds to \"exclude\" of the config file)\n");
    try writer.writeAll("  --do <rule>       Only run the specified rule (can be repeated)\n");
    try writer.writeAll("  --skip <rule>     Skip the specified rule (can be repeated)\n");
    try writer.writeAll("  --target <triple> Specify target triple (e.g., x86_64-linux-gnu)\n");
    try writer.writeAll("  --config <path>   Path to config file (default: .zwanzig.json)\n");
    try writer.writeAll("  --format <format> Output format: 'text', 'json', 'sarif', or 'github' (default: text)\n");
    try writer.writeAll("  --fail-on <severity> Lowest severity that fails the run: 'error', 'warning', or\n");
    try writer.writeAll("                    'hint' (default: hint)\n");
    try writer.writeAll("  --max-steps <n>   Max worklist steps per engine run\n");
    try writer.writeAll("  --max-states-per-point <n> Max unique states per CFG point\n");
    try writer.writeAll("  --use-widening    Enable widening for convergence (default: on)\n");
    try writer.writeAll("  --cache           Enable incremental caching\n");
    try writer.writeAll("  --threads <n>     Number of threads for parallel analysis (default: CPU count)\n");
    try writer.writeAll("  --dump-cfg <dir>  Dump CFG DOT files to directory for visualization\n");
    try writer.writeAll("  --dump-exploded-graph <dir>  Dump exploded graph (all states) as DOT\n");
    try writer.writeAll("  --dump-annotated-cfg <dir>   Dump CFG with state annotations as DOT\n");
    try writer.writeAll("  --dump-path-trace <dir>      Dump path traces to violations as DOT\n");
    try writer.writeAll("  --                Take every following argument as a path, also one that starts with '-'\n");
    try writer.writeAll("\n  Note: --do and --skip are mutually exclusive and override config file.\n");
    try writer.writeAll("\nArguments:\n");
    try writer.writeAll("  [path...]         Files or directories to analyze (default: current directory)\n");
    try writer.writeAll("\nIgnored directories (skipped inside a scanned directory, analyzed when named as a path):\n");
    try writer.writeAll("  .zig-cache/, zig-cache/, zig-out/, zig-pkg/, .zigmod/, .gyro/\n");
    try writer.writeAll("\nExclude patterns (a path that is named as an argument is analyzed also when a pattern matches it):\n");
    try writer.writeAll("  vendor            a name without '/': a file or directory with this name, at any depth\n");
    try writer.writeAll("  src/generated     a path: relative to the current directory for --exclude,\n");
    try writer.writeAll("                    to the directory of the config file for \"exclude\"\n");
    try writer.writeAll("  /vendor, ./vendor a name only in that base directory\n");
    try writer.writeAll("  build/            a trailing '/': directories only\n");
    try writer.writeAll("  *.gen.zig, v?     '*' and '?' match inside one name\n");
    try writer.writeAll("  **/data           '**' matches any number of directories\n");
}

fn printUsage(io_context: *compat.Context) !void {
    var stdout: compat.OutputWriter = undefined;
    stdout.init(io_context, false);
    defer stdout.deinit();
    try writeUsage(stdout.writer());
    try stdout.flush();
}

fn printVersion(io_context: *compat.Context) !void {
    var buffer: [128]u8 = undefined;
    const message = try std.fmt.bufPrint(
        &buffer,
        "zwanzig {s} (Zig frontend {s})\n",
        .{ build_options.version, builtin.zig_version_string },
    );
    var stdout: compat.OutputWriter = undefined;
    stdout.init(io_context, false);
    defer stdout.deinit();
    try stdout.writer().writeAll(message);
    try stdout.flush();
}

fn writeError(io_context: *compat.Context, message: []const u8) void {
    var stderr: compat.OutputWriter = undefined;
    stderr.init(io_context, true);
    defer stderr.deinit();
    // This is already an error-reporting path; preserving the original error
    // is more useful than replacing it with a failure to write stderr.
    // zwanzig-disable-next-line: empty-catch-engine
    stderr.writer().writeAll(message) catch {};
    // zwanzig-disable-next-line: empty-catch-engine
    stderr.flush() catch {};
}

pub fn parseCliArgs(io_context: *compat.Context, allocator: std.mem.Allocator, args: []const []const u8) CliArgs {
    if (args_mod.infoRequest(args)) |request| {
        switch (request) {
            .help => printUsage(io_context) catch |err| {
                std.debug.print("Failed to print usage: {s}\n", .{@errorName(err)});
            },
            .version => printVersion(io_context) catch |err| {
                std.debug.print("Failed to print version: {s}\n", .{@errorName(err)});
            },
        }
        std.process.exit(0);
    }

    var diagnostic: args_mod.Diagnostic = .{};
    return args_mod.parseArgs(allocator, args, &diagnostic) catch |err| {
        var stderr: compat.OutputWriter = undefined;
        stderr.init(io_context, true);
        defer stderr.deinit();
        // This is already an error-reporting path; the exit status reports the usage error
        // also when stderr cannot be written.
        // zwanzig-disable-next-line: empty-catch-engine
        args_mod.writeParseError(stderr.writer(), err, diagnostic) catch {};
        // zwanzig-disable-next-line: empty-catch-engine
        stderr.flush() catch {};
        std.process.exit(1);
    };
}

fn exitOnConfigError(io_context: *compat.Context, config_path: []const u8, err: config.ConfigError, diagnostic: config.Diagnostic) noreturn {
    var stderr: compat.OutputWriter = undefined;
    stderr.init(io_context, true);
    defer stderr.deinit();
    // This is already an error-reporting path; the exit status reports the config error
    // also when stderr cannot be written.
    // zwanzig-disable-next-line: empty-catch-engine
    config.writeError(stderr.writer(), config_path, err, diagnostic) catch {};
    // zwanzig-disable-next-line: empty-catch-engine
    stderr.flush() catch {};
    std.process.exit(1);
}

fn exitOnUnknownRule(io_context: *compat.Context, filter: RuleFilter, origin: rule_names.Origin) void {
    const name = rule_names.firstUnknown(&registry.known_names, filter) orelse return;
    exitWithUnknownRule(io_context, name, origin);
}

fn exitWithUnknownRule(io_context: *compat.Context, name: []const u8, origin: rule_names.Origin) noreturn {
    var stderr: compat.OutputWriter = undefined;
    stderr.init(io_context, true);
    defer stderr.deinit();
    // This is already an error-reporting path; the exit status reports the usage error
    // also when stderr cannot be written.
    // zwanzig-disable-next-line: empty-catch-engine
    rule_names.writeUnknownRule(stderr.writer(), &registry.known_names, name, origin) catch {};
    // zwanzig-disable-next-line: empty-catch-engine
    stderr.flush() catch {};
    std.process.exit(1);
}

fn checkRuleNames(io_context: *compat.Context, filter: RuleFilter, origin: rule_names.Origin) void {
    exitOnUnknownRule(io_context, filter, origin);
    var stderr: compat.OutputWriter = undefined;
    stderr.init(io_context, true);
    defer stderr.deinit();
    // The old name still works, so a warning that cannot be written does not stop the run.
    // zwanzig-disable-next-line: empty-catch-engine
    const count = rule_names.warnOnRenamed(stderr.writer(), filter, origin) catch return;
    // zwanzig-disable-next-line: empty-catch-engine
    if (count > 0) stderr.flush() catch {};
}

fn cliRuleOrigin(filter: RuleFilter) rule_names.Origin {
    return switch (filter) {
        .none, .allowlist => .do_flag,
        .blocklist => .skip_flag,
    };
}

fn configRuleOrigin(filter: RuleFilter, config_path: []const u8) rule_names.Origin {
    return switch (filter) {
        .none, .allowlist => .{ .enabled_rules = config_path },
        .blocklist => .{ .disabled_rules = config_path },
    };
}

/// Loads the config file and merges it with the command line. A rule name that zwanzig does
/// not know ends the run, on the command line and in the config file. The config file is
/// checked also when the command line replaces its rule selection.
fn loadMergedConfig(io_context: *compat.Context, allocator: std.mem.Allocator, cli_args: CliArgs) MergedConfig {
    checkRuleNames(io_context, cli_args.rule_filter, cliRuleOrigin(cli_args.rule_filter));

    const config_path = merge_mod.configPath(cli_args);
    var diagnostic: config.Diagnostic = .{};
    defer diagnostic.deinit(allocator);
    const loaded_config = merge_mod.loadConfigFile(io_context, allocator, cli_args, &diagnostic) catch |err|
        exitOnConfigError(io_context, config_path, err, diagnostic);
    if (loaded_config) |loaded| {
        checkRuleNames(io_context, loaded.rule_filter, configRuleOrigin(loaded.rule_filter, config_path));
        if (rule_names.firstNotCurrent(&registry.known_names, loaded.rules)) |name| {
            exitWithUnknownRule(io_context, name, .{ .rules = config_path });
        }
    }

    return merge_mod.mergeLoadedConfig(allocator, cli_args, loaded_config) catch |err| switch (err) {
        error.OutOfMemory => exitOnConfigError(io_context, config_path, config.ConfigError.OutOfMemory, diagnostic),
    };
}

fn buildExcludes(io_context: *compat.Context, allocator: std.mem.Allocator, cli_args: CliArgs, final_config: MergedConfig) excludes_mod.Excludes {
    const result = excludes_mod.build(
        allocator,
        merge_mod.configPath(cli_args),
        final_config.config_exclude,
        cli_args.exclude,
    ) catch |err| switch (err) {
        error.OutOfMemory => {
            writeError(io_context, "Error: Out of memory\n");
            std.process.exit(1);
        },
    };
    switch (result) {
        .excludes => |excludes| return excludes,
        .invalid => |invalid| {
            var stderr: compat.OutputWriter = undefined;
            stderr.init(io_context, true);
            defer stderr.deinit();
            // This is already an error-reporting path; the exit status reports the usage
            // error also when stderr cannot be written.
            // zwanzig-disable-next-line: empty-catch-engine
            excludes_mod.writeInvalidPattern(stderr.writer(), invalid) catch {};
            // zwanzig-disable-next-line: empty-catch-engine
            stderr.flush() catch {};
            std.process.exit(1);
        },
    }
}

fn discoverInputFiles(
    io_context: *compat.Context,
    allocator: std.mem.Allocator,
    cli_args: CliArgs,
    excludes: *const excludes_mod.Excludes,
    read_failures: *ReadFailures,
) []const []const u8 {
    return file_discovery.discoverFiles(io_context, allocator, cli_args.paths, &excludes.sets(), read_failures) catch |err| {
        switch (err) {
            file_discovery.FileDiscoveryError.CurrentDirectoryUnavailable => {
                writeError(io_context, "Error: Cannot resolve the current directory, which the exclude patterns need\n");
            },
            file_discovery.FileDiscoveryError.OutOfMemory => {
                writeError(io_context, "Error: Out of memory\n");
            },
            file_discovery.FileDiscoveryError.Canceled => {
                writeError(io_context, "Error: The search for files was canceled\n");
            },
        }
        std.process.exit(1);
    };
}

fn warnOnFrontendMismatch(io_context: *compat.Context, allocator: std.mem.Allocator, files: []const []const u8) !void {
    var stderr: compat.OutputWriter = undefined;
    stderr.init(io_context, true);
    defer stderr.deinit();
    const warnings = try zig_version_check.warnOnMismatch(
        io_context,
        allocator,
        files,
        builtin.zig_version,
        stderr.writer(),
    );
    if (warnings > 0) try stderr.flush();
}

fn reportIncompleteFiles(io_context: *compat.Context, analyzer: *Analyzer) !void {
    if (analyzer.unparsed_files.items.len == 0 and analyzer.read_failures.count() == 0) return;
    var stderr: compat.OutputWriter = undefined;
    stderr.init(io_context, true);
    defer stderr.deinit();
    try analyzer.writeUnparsedFiles(stderr.writer());
    try analyzer.writeUnreadPaths(stderr.writer());
    try stderr.flush();
}

fn configureBuildMetadata(analyzer: *Analyzer, metadata: ?BuildMetadata) !void {
    if (metadata) |value| {
        try analyzer.setBuildMetadata(value);
    }
}

fn configureAnalyzer(analyzer: *Analyzer, cli_args: CliArgs, final_config: MergedConfig) !void {
    analyzer.setToolVersion(build_options.version);
    try registry.registerDefaults(analyzer);

    analyzer.setRuleFilter(final_config.rule_filter);
    analyzer.setAnalysisLimits(final_config.analysis_limits);
    const has_settings = final_config.rules.len > 0 or final_config.resource_models.len > 0 or
        final_config.escape_models.len > 0 or final_config.escape_max_depth != null;
    if (has_settings) {
        analyzer.setConfig(.{
            .rule_filter = .none,
            .rules = final_config.rules,
            .resource_models = final_config.resource_models,
            .escape_models = final_config.escape_models,
            .escape_max_depth = final_config.escape_max_depth,
        });
    }

    try configureBuildMetadata(analyzer, cli_args.build_metadata);

    if (cli_args.use_cache) {
        try analyzer.enableCache();
    }

    if (cli_args.dump_cfg_dir) |dir| {
        analyzer.setDumpCfgDir(dir);
    }
    if (cli_args.dump_exploded_graph_dir) |dir| {
        analyzer.setDumpExplodedGraphDir(dir);
    }
    if (cli_args.dump_annotated_cfg_dir) |dir| {
        analyzer.setDumpAnnotatedCfgDir(dir);
    }
    if (cli_args.dump_path_trace_dir) |dir| {
        analyzer.setDumpPathTraceDir(dir);
    }
}

pub fn runParsed(allocator: std.mem.Allocator, cli_args: CliArgs, io_context: *compat.Context) !void {
    const final_config = loadMergedConfig(io_context, allocator, cli_args);
    defer merge_mod.freeMergedConfig(allocator, cli_args, final_config);

    const excludes = buildExcludes(io_context, allocator, cli_args, final_config);
    defer excludes.deinit(allocator);

    var analyzer = Analyzer.initWithContext(allocator, io_context);
    defer analyzer.deinit();

    const files = discoverInputFiles(io_context, allocator, cli_args, &excludes, &analyzer.read_failures);
    defer file_discovery.freeDiscoveredFiles(allocator, files);
    log.info("discovered {d} file(s)", .{files.len});

    if (files.len == 0 and analyzer.read_failures.count() == 0) {
        var stderr: compat.OutputWriter = undefined;
        stderr.init(io_context, true);
        defer stderr.deinit();
        try stderr.writer().writeAll("No .zig files found.\n");
        try stderr.flush();
        return;
    }

    try warnOnFrontendMismatch(io_context, allocator, files);

    try configureAnalyzer(&analyzer, cli_args, final_config);

    log.info("analyzing with {d} rule(s) using {d} thread(s)", .{ analyzer.enabledCheckerCount(), cli_args.thread_count });
    try analyzer.setProjectFiles(files);
    try analyzeFilesParallel(&analyzer, files, cli_args.thread_count, allocator, io_context);
    try analyzer.analyzeProjectUnusedDecls(files);
    log.info("analysis complete", .{});
    analyzer.logAnalysisStats();

    try analyzer.printResults(cli_args.output_format);
    try reportIncompleteFiles(io_context, &analyzer);

    if (analyzer.hasFailures(cli_args.fail_on)) {
        std.process.exit(1);
    }
}

test "configureBuildMetadata borrows CLI metadata" {
    const allocator = std.testing.allocator;

    const target_config = try TargetConfig.fromTriple(allocator, "x86_64-linux-gnu");
    var metadata = BuildMetadata.init(target_config, null);
    defer metadata.deinit(allocator);

    var analyzer = Analyzer.init(allocator);
    defer analyzer.deinit();

    try configureBuildMetadata(&analyzer, metadata);

    try std.testing.expectEqualStrings("gnu", metadata.target.abi.?);
    try std.testing.expectEqualStrings("gnu", analyzer.getBuildMetadata().?.target.abi.?);
}

test "the rule count of the run follows the rule filter" {
    var analyzer = Analyzer.init(std.testing.allocator);
    defer analyzer.deinit();
    try registry.registerDefaults(&analyzer);

    try std.testing.expectEqual(registry.known_names.len, analyzer.enabledCheckerCount());

    analyzer.setRuleFilter(.{ .allowlist = &.{ "todo", "divide-by-zero-engine" } });
    try std.testing.expectEqual(@as(usize, 2), analyzer.enabledCheckerCount());

    analyzer.setRuleFilter(.{ .blocklist = &.{"sentinel-alloc"} });
    try std.testing.expectEqual(registry.known_names.len - 1, analyzer.enabledCheckerCount());
}

test "the usage text documents exactly the flags that the parser knows" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try writeUsage(&output.writer);
    const usage = output.written();

    for (args_mod.flag_names) |name| {
        errdefer std.debug.print("the usage text does not document {s}\n", .{name});
        try std.testing.expect(std.mem.indexOf(u8, usage, name) != null);
    }

    var rest = usage;
    while (std.mem.indexOf(u8, rest, "--")) |start| {
        var end = start + 2;
        while (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '-')) end += 1;
        const mentioned = rest[start..end];
        rest = rest[end..];
        if (std.mem.eql(u8, mentioned, "--")) continue;
        const is_known = for (args_mod.flag_names) |name| {
            if (std.mem.eql(u8, name, mentioned)) break true;
        } else false;
        errdefer std.debug.print("the usage text mentions {s}, which the parser does not know\n", .{mentioned});
        try std.testing.expect(is_known);
    }
}
