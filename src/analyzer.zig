const std = @import("std");
const compat = @import("compat.zig");
const Rule = @import("rule.zig").Rule;
const Diagnostic = @import("rule.zig").Diagnostic;
const Source = @import("source.zig").Source;
const RuleFilter = @import("rule_filter.zig").RuleFilter;
const renamed_rules = @import("renamed_rules.zig");
const checker_mod = @import("checker.zig");
const engine_scan_mod = @import("checkers/engine_scan.zig");
const Checker = checker_mod.Checker;
const CheckerManagerWithRules = checker_mod.CheckerManagerWithRules;
const TypeContext = checker_mod.TypeContext;
const Config = checker_mod.Config;
pub const AnalysisResult = checker_mod.AnalysisResult;
pub const AnalysisStats = checker_mod.AnalysisStats;
const BuildMetadata = @import("build_metadata.zig").BuildMetadata;
const cache_mod = @import("cache.zig");
const Cache = cache_mod.Cache;
const CacheKey = cache_mod.CacheKey;
const cached_artifacts_mod = @import("cached_artifacts.zig");
const CachedArtifacts = cached_artifacts_mod.CachedArtifacts;
const ConsoleFormatter = @import("formatters/console.zig").ConsoleFormatter;
const GithubFormatter = @import("formatters/github.zig").GithubFormatter;
const SarifFormatter = @import("formatters/sarif.zig").SarifFormatter;
const SourceLines = @import("source_lines.zig").SourceLines;
const log = std.log.scoped(.analyzer);
const diagnostic_mod = @import("diagnostic.zig");
const suppression = @import("suppression.zig");
const project_unused_decl = @import("project_unused_decl.zig");
const Project = @import("semantic/project.zig").Project;
const ParseFailure = @import("parse_failure.zig").ParseFailure;
const read_failure = @import("read_failure.zig");

/// A project written for another Zig release can have hundreds of files that do not parse;
/// the first ones show the cause.
const max_listed_failures = 20;

pub const Analyzer = struct {
    allocator: std.mem.Allocator,
    checker_manager: CheckerManagerWithRules,
    diagnostics: std.ArrayList(Diagnostic),
    rule_filter: RuleFilter,
    tool_version: []const u8 = "unknown",
    build_metadata: ?BuildMetadata = null,
    cache: ?Cache = null,
    use_cache: bool = false,
    analysis_stats: checker_mod.AnalysisStats = .{},
    analysis_limits: checker_mod.AnalysisLimits = .{},
    config: ?Config = null,
    dump_cfg_dir: ?[]const u8 = null,
    dump_exploded_graph_dir: ?[]const u8 = null,
    dump_annotated_cfg_dir: ?[]const u8 = null,
    dump_path_trace_dir: ?[]const u8 = null,
    io_context: ?*compat.Context = null,
    /// Files that do not parse, in the order of analysis until `sortedUnparsedFiles` runs.
    unparsed_files: std.ArrayList(ParseFailure) = .empty,
    /// Files and directories that could not be read.
    read_failures: read_failure.ReadFailures = .{},
    /// The files of the run, among which the imports of a file resolve.
    project: ?Project = null,

    pub fn init(allocator: std.mem.Allocator) Analyzer {
        return Analyzer{
            .allocator = allocator,
            .checker_manager = CheckerManagerWithRules.init(allocator),
            .diagnostics = .empty,
            .rule_filter = .none,
        };
    }

    pub fn initWithContext(allocator: std.mem.Allocator, io_context: *compat.Context) Analyzer {
        var analyzer = init(allocator);
        analyzer.io_context = io_context;
        return analyzer;
    }

    pub fn setIoContext(self: *Analyzer, io_context: *compat.Context) void {
        self.io_context = io_context;
    }

    pub fn getIoContext(self: *Analyzer) *compat.Context {
        return self.io_context orelse compat.defaultContext();
    }

    /// Lets the checks of one file see the declarations of the others that it imports. `files`
    /// must outlive the analyzer, and the analyzer must not move after the call.
    pub fn setProjectFiles(self: *Analyzer, files: []const []const u8) !void {
        std.debug.assert(self.project == null);
        self.project = try Project.init(self.allocator, self.getIoContext(), files);
    }

    pub fn deinit(self: *Analyzer) void {
        if (self.project) |*project| project.deinit();
        self.checker_manager.deinit();
        for (self.diagnostics.items) |*diag| {
            diag.deinit(self.allocator);
        }
        self.diagnostics.deinit(self.allocator);
        for (self.unparsed_files.items) |*failure| failure.deinit(self.allocator);
        self.unparsed_files.deinit(self.allocator);
        self.read_failures.deinit(self.allocator);
        if (self.build_metadata) |*meta| {
            var meta_mut = meta.*;
            meta_mut.deinit(self.allocator);
        }
        if (self.cache) |*c| {
            c.deinit();
        }
    }

    /// Enable incremental caching.
    pub fn enableCache(self: *Analyzer) !void {
        self.use_cache = true;
        if (self.cache == null) {
            self.cache = try Cache.init(self.allocator, self.getIoContext());
        }
    }

    /// Register a legacy Rule with the analyzer.
    /// The rule will be wrapped and run through the CheckerManager.
    pub fn registerRule(self: *Analyzer, rule: *const Rule) !void {
        try self.checker_manager.registerRule(rule);
    }

    /// Register a new-style Checker with the analyzer.
    pub fn registerChecker(self: *Analyzer, chkr: *const Checker) !void {
        try self.checker_manager.registerChecker(chkr);
    }

    pub fn setRuleFilter(self: *Analyzer, filter: RuleFilter) void {
        self.rule_filter = filter;
    }

    pub fn setToolVersion(self: *Analyzer, version: []const u8) void {
        self.tool_version = version;
    }

    pub fn setBuildMetadata(self: *Analyzer, metadata: BuildMetadata) !void {
        if (self.build_metadata) |*meta| {
            var meta_mut = meta.*;
            meta_mut.deinit(self.allocator);
        }
        self.build_metadata = try metadata.clone(self.allocator);
    }

    pub fn setAnalysisLimits(self: *Analyzer, limits: checker_mod.AnalysisLimits) void {
        self.analysis_limits = limits;
    }

    pub fn setDumpCfgDir(self: *Analyzer, dir: []const u8) void {
        self.dump_cfg_dir = dir;
    }

    pub fn setDumpExplodedGraphDir(self: *Analyzer, dir: []const u8) void {
        self.dump_exploded_graph_dir = dir;
    }

    pub fn setDumpAnnotatedCfgDir(self: *Analyzer, dir: []const u8) void {
        self.dump_annotated_cfg_dir = dir;
    }

    pub fn setDumpPathTraceDir(self: *Analyzer, dir: []const u8) void {
        self.dump_path_trace_dir = dir;
    }

    /// Set the config for resource models and other settings.
    pub fn setConfig(self: *Analyzer, cfg: Config) void {
        self.config = cfg;
    }

    /// Get the config if set.
    pub fn getConfig(self: *const Analyzer) ?*const Config {
        if (self.config) |*cfg| {
            return cfg;
        }
        return null;
    }

    pub fn getBuildMetadata(self: *const Analyzer) ?*const BuildMetadata {
        if (self.build_metadata) |*meta| {
            return meta;
        }
        return null;
    }

    pub fn logAnalysisStats(self: *const Analyzer) void {
        if (self.analysis_stats.widened_nodes > 0 or self.analysis_stats.widening_converged > 0) {
            log.info("widening: {d} node(s) widened, {d} converged across {d} engine run(s)", .{
                self.analysis_stats.widened_nodes,
                self.analysis_stats.widening_converged,
                self.analysis_stats.total_runs,
            });
        }
    }

    pub fn isRuleEnabled(self: *const Analyzer, rule_name: []const u8) bool {
        switch (self.rule_filter) {
            .none => return true,
            .allowlist => |list| {
                return containsRuleName(list, rule_name);
            },
            // An old name selects the rule that replaced it but does not block it: the new rule
            // reports more, and the user did not ask to turn that off.
            .blocklist => |list| {
                for (list) |blocked| {
                    if (std.mem.eql(u8, rule_name, blocked)) {
                        return false;
                    }
                }
                return true;
            },
        }
    }

    fn containsRuleName(list: []const []const u8, rule_name: []const u8) bool {
        for (list) |item| {
            if (std.mem.eql(u8, rule_name, renamed_rules.currentName(item))) return true;
        }
        return false;
    }

    fn ruleNameLess(a: []const u8, b: []const u8) bool {
        const min_len = if (a.len < b.len) a.len else b.len;
        var i: usize = 0;
        while (i < min_len) : (i += 1) {
            if (a[i] < b[i]) return true;
            if (a[i] > b[i]) return false;
        }
        return a.len < b.len;
    }

    fn sortRuleNames(names: [][]const u8) void {
        var i: usize = 0;
        while (i < names.len) : (i += 1) {
            var j: usize = i + 1;
            while (j < names.len) : (j += 1) {
                if (ruleNameLess(names[j], names[i])) {
                    const tmp = names[i];
                    names[i] = names[j];
                    names[j] = tmp;
                }
            }
        }
    }

    pub fn shouldRunProjectUnusedDecls(self: *const Analyzer) bool {
        return self.isRuleEnabled("unused-decl");
    }

    /// `files` are those of `setProjectFiles`, when that was called.
    pub fn analyzeProjectUnusedDecls(self: *Analyzer, files: []const []const u8) !void {
        if (!self.shouldRunProjectUnusedDecls()) return;
        if (self.project == null) try self.setProjectFiles(files);
        const reported_from = self.diagnostics.items.len;
        // zwanzig-disable-next-line: optional-unwrap
        try project_unused_decl.analyze(self.allocator, &self.project.?, &self.diagnostics, &self.read_failures);
        self.applyRuleSettings(reported_from);
        std.mem.sort(Diagnostic, self.diagnostics.items, {}, Diagnostic.lessThan);
    }

    /// Gives the findings from index `start` on the severity of the config file, and drops
    /// the ones that it turns off.
    fn applyRuleSettings(self: *Analyzer, start: usize) void {
        const cfg = self.getConfig() orelse return;
        var kept = start;
        for (self.diagnostics.items[start..]) |diag| {
            var finding = diag;
            if (cfg.ruleSettings(finding.rule_id)) |settings| {
                finding.severity = settings.severityOf(finding.severity, finding.confidence) orelse {
                    finding.deinit(self.allocator);
                    continue;
                };
            }
            self.diagnostics.items[kept] = finding;
            kept += 1;
        }
        self.diagnostics.shrinkRetainingCapacity(kept);
    }

    pub fn analyzeFile(self: *Analyzer, file_path: []const u8) !void {
        var result = try self.analyzeFileResult(file_path);
        errdefer result.deinit(self.allocator);
        try self.mergeResult(file_path, &result);
    }

    pub fn mergeResult(self: *Analyzer, file_path: []const u8, result: *AnalysisResult) !void {
        if (result.read_error) |cause| try self.read_failures.add(self.allocator, file_path, cause);
        self.analysis_stats.merge(result.stats);
        // Reserve capacity upfront so append can't fail mid-way.
        // This prevents use-after-free on error: if ensureUnusedCapacity fails,
        // we haven't moved any diagnostics yet, so errdefer in analyzeFile
        // can safely free result's diagnostics.
        try self.diagnostics.ensureUnusedCapacity(self.allocator, result.diagnostics.items.len);
        if (result.parse_failure != null) try self.unparsed_files.ensureUnusedCapacity(self.allocator, 1);
        const merged_from = self.diagnostics.items.len;
        for (result.diagnostics.items) |diag| {
            self.diagnostics.appendAssumeCapacity(diag);
        }
        self.applyRuleSettings(merged_from);
        // Only free the backing array, not the diagnostics (now owned by self)
        result.diagnostics.deinit(self.allocator);
        result.diagnostics = .empty;
        if (result.parse_failure) |failure| {
            self.unparsed_files.appendAssumeCapacity(failure);
            result.parse_failure = null;
        }
    }

    /// Analyze a single file and return an isolated AnalysisResult.
    /// This method does not mutate any shared state in the Analyzer,
    /// making it safe to call in parallel (once thread-safety is added).
    pub fn analyzeFileResult(self: *Analyzer, file_path: []const u8) !AnalysisResult {
        return self.analyzeFileResultWithScratchAllocator(file_path, self.allocator);
    }

    /// Analyze a single file using a scratch allocator for temporary data.
    /// The scratch_allocator is used for heavy temporary allocations (file content,
    /// AST parsing, etc.) while self.allocator is used for persistent data like
    /// diagnostic strings. This enables efficient parallel analysis by allowing
    /// each worker thread to use its own arena allocator for scratch memory.
    pub fn analyzeFileResultWithScratchAllocator(
        self: *Analyzer,
        file_path: []const u8,
        scratch_allocator: std.mem.Allocator,
    ) !AnalysisResult {
        log.debug("analyzeResult: start {s}", .{file_path});

        // Sentinel needed for Source.init; free accounts for sentinel byte below
        // zwanzig-disable-next-line: sentinel-alloc
        const content = read_failure.readSource(self.getIoContext(), scratch_allocator, file_path) catch |err| {
            try read_failure.endIfNotAboutFile(err);
            var unread = AnalysisResult.init();
            unread.read_error = err;
            return unread;
        };
        defer scratch_allocator.free(content.ptr[0 .. content.len + 1]);
        return self.analyzeContent(file_path, content, scratch_allocator);
    }

    /// Analyzes `content` as the file `file_path`, which is not read. Deeply nested code needs the
    /// stack that `compat.runOnAnalysisStack` gives.
    pub fn analyzeContent(
        self: *Analyzer,
        file_path: []const u8,
        content: [:0]const u8,
        scratch_allocator: std.mem.Allocator,
    ) !AnalysisResult {
        var source = Source.init(scratch_allocator, file_path, content);
        defer source.deinit();
        if (self.project) |*project| source.project = project;
        source.config = self.getConfig();
        const type_info_available = source.hasTypeInfo();

        var cached_artifacts: ?CachedArtifacts = null;
        defer if (cached_artifacts) |*ca| ca.deinit();

        var cache_key: ?CacheKey = null;
        var enabled_rules_buf: std.ArrayList([]const u8) = .empty;
        defer enabled_rules_buf.deinit(scratch_allocator);

        if (self.use_cache) {
            for (self.checker_manager.checkers.items) |chkr| {
                if (self.isRuleEnabled(chkr.name)) {
                    try enabled_rules_buf.append(scratch_allocator, chkr.name);
                }
            }
            for (self.checker_manager.adapted_rules.items) |rule| {
                if (self.isRuleEnabled(rule.name)) {
                    try enabled_rules_buf.append(scratch_allocator, rule.name);
                }
            }

            sortRuleNames(enabled_rules_buf.items);
            const key = CacheKey.init(
                content,
                self.getBuildMetadata(),
                self.tool_version,
                type_info_available,
                enabled_rules_buf.items,
            );
            cache_key = key;
            if (self.cache) |*c| {
                if (try c.get(key)) |cached_data| {
                    defer self.allocator.free(cached_data);
                    log.debug("analyzeResult: cache hit {s}, loading artifacts", .{file_path});

                    cached_artifacts = CachedArtifacts.deserialize(scratch_allocator, cached_data) catch |err| blk: {
                        log.debug("analyzeResult: failed to deserialize cached artifacts: {}", .{err});
                        break :blk null;
                    };
                }
            }
        }

        if (cached_artifacts == null) {
            cached_artifacts = CachedArtifacts.init(scratch_allocator);
            if (cached_artifacts) |*artifacts| {
                artifacts.had_type_info = type_info_available;
            }
        }

        // Initialize result early so we can use its stats field
        var result = AnalysisResult.init();
        errdefer result.deinit(self.allocator);

        if (try source.parseFailure(scratch_allocator)) |scratch_failure| {
            var failure = scratch_failure;
            defer failure.deinit(scratch_allocator);
            log.debug("analyzeResult: {s} does not parse: {s}", .{ file_path, failure.message });
            result.parse_failure = try failure.clone(self.allocator);
        }

        // Use a temporary list for diagnostics created with scratch allocator
        var scratch_diagnostics: std.ArrayList(Diagnostic) = .empty;
        defer {
            // Free diagnostic messages before freeing the list
            for (scratch_diagnostics.items) |*diag| {
                diag.deinit(scratch_allocator);
            }
            scratch_diagnostics.deinit(scratch_allocator);
        }

        if (cached_artifacts) |*artifacts| {
            try self.runChecksOnSource(&source, scratch_allocator, artifacts, &scratch_diagnostics, &result.stats);
        }

        try filterDiagnosticsWithSuppressions(scratch_allocator, content, &scratch_diagnostics);

        // Transfer diagnostics from scratch allocator to persistent allocator
        for (scratch_diagnostics.items) |diag| {
            const cloned = try diag.clone(self.allocator);
            try result.diagnostics.append(self.allocator, cloned);
        }

        if (self.use_cache and cache_key != null) {
            if (self.cache) |*c| {
                if (cached_artifacts) |*artifacts| {
                    const serialized = artifacts.serialize(scratch_allocator) catch |err| {
                        log.debug("analyzeResult: failed to serialize artifacts: {}", .{err});
                        return result;
                    };
                    defer scratch_allocator.free(serialized);

                    c.put(cache_key.?, serialized) catch |err| {
                        log.debug("analyzeResult: failed to cache artifacts: {}", .{err});
                    };
                }
            }
        }

        log.debug("analyzeResult: done {s}", .{file_path});
        return result;
    }

    /// Filter suppressed diagnostics in a standalone list.
    fn filterDiagnosticsWithSuppressions(
        allocator: std.mem.Allocator,
        content: [:0]const u8,
        diagnostics: *std.ArrayList(Diagnostic),
    ) !void {
        var sup_map = try suppression.parseSuppressions(allocator, content);
        defer sup_map.deinit();

        var write_index: usize = 0;
        for (diagnostics.items) |*diag| {
            if (!sup_map.isSuppressed(diag.range.start.line, diag.rule_id)) {
                diagnostics.items[write_index] = diag.*;
                write_index += 1;
            } else {
                diag.deinit(allocator);
            }
        }
        diagnostics.shrinkRetainingCapacity(write_index);
    }

    /// Internal method to run checks on a source with the analyzer's filter.
    /// Accepts explicit diagnostics and stats parameters for isolation.
    /// The scratch_allocator is used for temporary allocations during analysis.
    fn runChecksOnSource(
        self: *Analyzer,
        source: *Source,
        scratch_allocator: std.mem.Allocator,
        cached_artifacts: *CachedArtifacts,
        diagnostics: *std.ArrayList(Diagnostic),
        analysis_stats: *checker_mod.AnalysisStats,
    ) !void {
        const parses = (try source.ast()).errors.len == 0;

        var type_ctx = TypeContext.init(scratch_allocator, source);
        defer type_ctx.deinit();
        log.debug("type context: created for {s}, available={}", .{
            source.getFilePath(),
            type_ctx.isAvailable(),
        });

        const context = checker_mod.CheckerContext{
            .build_metadata = self.getBuildMetadata(),
            .type_context = &type_ctx,
            .analysis_stats = analysis_stats,
            .analysis_limits = self.analysis_limits,
            .config = self.getConfig(),
            .cached_artifacts = cached_artifacts,
            .dump_cfg_dir = self.dump_cfg_dir,
            .dump_exploded_graph_dir = self.dump_exploded_graph_dir,
            .dump_annotated_cfg_dir = self.dump_annotated_cfg_dir,
            .dump_path_trace_dir = self.dump_path_trace_dir,
            .io_context = self.getIoContext(),
        };

        // Run native checkers. Checkers that scan an engine run share one run per function.
        var engine_scan_checkers: std.ArrayList(*const checker_mod.Checker) = .empty;
        defer engine_scan_checkers.deinit(scratch_allocator);
        for (self.checker_manager.checkers.items) |chkr| {
            if (parses and self.isRuleEnabled(chkr.name)) {
                if (chkr.engine_scan != null) {
                    try engine_scan_checkers.append(scratch_allocator, chkr);
                    continue;
                }
                log.debug("checker: start {s} ({s})", .{ source.getFilePath(), chkr.name });
                try chkr.checkAst(source, scratch_allocator, diagnostics, context);
                log.debug("checker: done {s} ({s})", .{ source.getFilePath(), chkr.name });
            }
        }
        if (engine_scan_checkers.items.len > 0) {
            log.debug("checkers: start {s} ({d} sharing engine runs)", .{ source.getFilePath(), engine_scan_checkers.items.len });
            try engine_scan_mod.runScans(source, scratch_allocator, diagnostics, context, engine_scan_checkers.items);
            log.debug("checkers: done {s}", .{source.getFilePath()});
        }

        // Run adapted rules
        for (self.checker_manager.adapted_rules.items) |rule| {
            if ((parses or !rule.needs_syntax_tree) and self.isRuleEnabled(rule.name)) {
                log.debug("rule: start {s} ({s})", .{ source.getFilePath(), rule.name });
                try rule.check(source, scratch_allocator, diagnostics);
                log.debug("rule: done {s} ({s})", .{ source.getFilePath(), rule.name });
            }
        }
    }

    pub const OutputFormat = enum {
        text,
        json,
        sarif,
        github,
    };

    pub fn printResults(self: *Analyzer, format: OutputFormat) !void {
        var stdout: compat.OutputWriter = undefined;
        stdout.init(self.getIoContext(), false);
        defer stdout.deinit();
        const writer = stdout.writer();

        var lines = SourceLines.init(self.allocator, self.getIoContext());
        defer lines.deinit();

        switch (format) {
            .json => try self.printJsonResults(writer),
            .text => {
                var formatter = ConsoleFormatter.init(&lines);
                formatter.unparsed_file_count = self.unparsed_files.items.len;
                formatter.unread_path_count = self.read_failures.count();
                try formatter.write(writer, self.diagnostics.items);
            },
            .sarif => {
                var formatter = SarifFormatter.init(
                    self.allocator,
                    &self.checker_manager,
                    self.tool_version,
                    self.diagnostics.items,
                    &lines,
                );
                formatter.parse_failures = self.sortedUnparsedFiles();
                formatter.read_failures = self.read_failures.sorted();
                try formatter.write(writer);
            },
            .github => {
                const working_dir = try compat.currentPathAlloc(self.getIoContext(), self.allocator);
                defer self.allocator.free(working_dir);
                const formatter: GithubFormatter = .{
                    .allocator = self.allocator,
                    .working_dir = working_dir,
                    .lines = &lines,
                    .read_failures = self.read_failures.sorted(),
                };
                try formatter.write(writer, self.diagnostics.items, self.sortedUnparsedFiles());
            },
        }
        try stdout.flush();
    }

    fn printJsonResults(self: *Analyzer, writer: *std.Io.Writer) !void {
        var alloc_writer: std.Io.Writer.Allocating = .init(self.allocator);
        defer alloc_writer.deinit();

        var jw: std.json.Stringify = .{
            .writer = &alloc_writer.writer,
            .options = .{ .whitespace = .indent_2 },
        };

        try jw.beginObject();
        try jw.objectField("diagnostics");
        try jw.beginArray();
        for (self.diagnostics.items) |diag| {
            try diag.writeJsonValue(&jw);
        }
        try jw.endArray();
        try jw.objectField("total");
        try jw.write(self.diagnostics.items.len);
        try jw.objectField("parse_failures");
        try jw.beginArray();
        for (self.sortedUnparsedFiles()) |failure| {
            try failure.writeJsonValue(&jw);
        }
        try jw.endArray();
        try jw.objectField("read_failures");
        try jw.beginArray();
        for (self.read_failures.sorted()) |failure| {
            try failure.writeJsonValue(&jw);
        }
        try jw.endArray();
        try jw.endObject();

        try writer.writeAll(alloc_writer.written());
        try writer.writeByte('\n');
    }

    /// Lists the files that do not parse, which the rules that need the syntax tree skip. Writes nothing when
    /// every file parses.
    pub fn writeUnparsedFiles(self: *Analyzer, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.unparsed_files.items.len == 0) return;
        _ = self.sortedUnparsedFiles();
        try writer.print(
            "error: {d} file(s) do not parse; rules that need the syntax tree skipped them:\n",
            .{self.unparsed_files.items.len},
        );
        const listed = @min(self.unparsed_files.items.len, max_listed_failures);
        for (self.unparsed_files.items[0..listed]) |failure| {
            try writer.print("  {s}:{d}:{d}: {s}\n", .{ failure.file_path, failure.line, failure.column, failure.message });
        }
        if (listed < self.unparsed_files.items.len) {
            try writer.print("  ... and {d} more\n", .{self.unparsed_files.items.len - listed});
        }
    }

    /// Lists the files and directories that could not be read. Writes nothing when there are none.
    pub fn writeUnreadPaths(self: *Analyzer, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const failures = self.read_failures.sorted();
        if (failures.len == 0) return;
        try writer.print("error: {d} path(s) cannot be read and are not analyzed:\n", .{failures.len});
        const listed = @min(failures.len, max_listed_failures);
        for (failures[0..listed]) |failure| {
            try writer.print("  {s}: {s}\n", .{ failure.path, failure.message() });
        }
        if (listed < failures.len) {
            try writer.print("  ... and {d} more\n", .{failures.len - listed});
        }
    }

    /// The files that do not parse, in path order. The files are analyzed in parallel, so the
    /// order of collection is not stable.
    pub fn sortedUnparsedFiles(self: *Analyzer) []const ParseFailure {
        std.mem.sort(ParseFailure, self.unparsed_files.items, {}, ParseFailure.lessThan);
        return self.unparsed_files.items;
    }

    /// True when the run does not end clean: it has a finding of at least the severity
    /// `fail_on`, or a file cannot be read or does not parse.
    pub fn hasFailures(self: *const Analyzer, fail_on: diagnostic_mod.Severity) bool {
        if (self.unparsed_files.items.len > 0 or self.read_failures.count() > 0) return true;
        for (self.diagnostics.items) |diag| {
            if (diag.severity.atLeast(fail_on)) return true;
        }
        return false;
    }

    pub fn hasDiagnostics(self: *Analyzer) bool {
        return self.diagnostics.items.len > 0;
    }

    /// The number of registered checkers and rules that the rule filter lets run.
    pub fn enabledCheckerCount(self: *const Analyzer) usize {
        var count: usize = 0;
        for (self.checker_manager.checkers.items) |chkr| {
            if (self.isRuleEnabled(chkr.name)) count += 1;
        }
        for (self.checker_manager.adapted_rules.items) |rule| {
            if (self.isRuleEnabled(rule.name)) count += 1;
        }
        return count;
    }
};

test "Analyzer JSON output format" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const diagnostic = diagnostic_mod;
    const Location = diagnostic.Location;
    const SourceRange = diagnostic.SourceRange;

    var analyzer = Analyzer.init(allocator);
    defer analyzer.deinit();

    const diag1 = try Diagnostic.init(
        allocator,
        "test1.zig",
        "test-rule",
        .err,
        "Test error",
        SourceRange.init(Location.init(1, 1), Location.init(1, 5)),
    );

    const diag2 = try Diagnostic.init(
        allocator,
        "test2.zig",
        "other-rule",
        .warning,
        "Test warning",
        SourceRange.init(Location.init(2, 3), Location.init(2, 8)),
    );

    try analyzer.diagnostics.append(allocator, diag1);
    try analyzer.diagnostics.append(allocator, diag2);

    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try analyzer.printJsonResults(&writer);

    const output = writer.buffered();
    try testing.expect(std.mem.indexOf(u8, output, "\"diagnostics\":") != null);
    try testing.expect(std.mem.indexOf(u8, output, "\"total\": 2") != null);
    try testing.expect(std.mem.indexOf(u8, output, "test1.zig") != null);
    try testing.expect(std.mem.indexOf(u8, output, "test2.zig") != null);
    try testing.expect(std.mem.indexOf(u8, output, "test-rule") != null);
    try testing.expect(std.mem.indexOf(u8, output, "other-rule") != null);
}

test "Analyzer.isRuleEnabled: no filter" {
    const allocator = std.testing.allocator;
    var analyzer = Analyzer.init(allocator);
    defer analyzer.deinit();

    try std.testing.expect(analyzer.isRuleEnabled("empty-catch"));
    try std.testing.expect(analyzer.isRuleEnabled("any-rule"));
}

test "Analyzer.isRuleEnabled: allowlist" {
    const allocator = std.testing.allocator;
    var analyzer = Analyzer.init(allocator);
    defer analyzer.deinit();

    const allowlist = [_][]const u8{ "empty-catch", "unused-var" };
    analyzer.setRuleFilter(.{ .allowlist = &allowlist });

    try std.testing.expect(analyzer.isRuleEnabled("empty-catch"));
    try std.testing.expect(analyzer.isRuleEnabled("unused-var"));
    try std.testing.expect(!analyzer.isRuleEnabled("other-rule"));
}

test "Analyzer.isRuleEnabled: blocklist" {
    const allocator = std.testing.allocator;
    var analyzer = Analyzer.init(allocator);
    defer analyzer.deinit();

    const blocklist = [_][]const u8{ "empty-catch", "unused-var" };
    analyzer.setRuleFilter(.{ .blocklist = &blocklist });

    try std.testing.expect(!analyzer.isRuleEnabled("empty-catch"));
    try std.testing.expect(!analyzer.isRuleEnabled("unused-var"));
    try std.testing.expect(analyzer.isRuleEnabled("other-rule"));
}

test "Analyzer: the old name of a rule selects its replacement and blocks nothing" {
    var analyzer = Analyzer.init(std.testing.allocator);
    defer analyzer.deinit();

    analyzer.setRuleFilter(.{ .allowlist = &.{"return-local-ptr"} });
    try std.testing.expect(analyzer.isRuleEnabled("stack-escape-engine"));
    try std.testing.expect(!analyzer.isRuleEnabled("todo"));

    analyzer.setRuleFilter(.{ .blocklist = &.{"return-local-ptr"} });
    try std.testing.expect(analyzer.isRuleEnabled("stack-escape-engine"));
}

test "Analyzer.shouldRunProjectUnusedDecls follows rule filter" {
    const allocator = std.testing.allocator;
    var analyzer = Analyzer.init(allocator);
    defer analyzer.deinit();

    try std.testing.expect(analyzer.shouldRunProjectUnusedDecls());

    const allowlist = [_][]const u8{"todo"};
    analyzer.setRuleFilter(.{ .allowlist = &allowlist });
    try std.testing.expect(!analyzer.shouldRunProjectUnusedDecls());

    const project_allowlist = [_][]const u8{"unused-decl"};
    analyzer.setRuleFilter(.{ .allowlist = &project_allowlist });
    try std.testing.expect(analyzer.shouldRunProjectUnusedDecls());

    const blocklist = [_][]const u8{"unused-decl"};
    analyzer.setRuleFilter(.{ .blocklist = &blocklist });
    try std.testing.expect(!analyzer.shouldRunProjectUnusedDecls());
}

test "Analyzer text output format" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const diagnostic = diagnostic_mod;
    const Location = diagnostic.Location;
    const SourceRange = diagnostic.SourceRange;

    var analyzer = Analyzer.init(allocator);
    defer analyzer.deinit();

    const diag = try Diagnostic.init(
        allocator,
        "test.zig",
        "test-rule",
        .err,
        "Test error",
        SourceRange.init(Location.init(1, 1), Location.init(1, 5)),
    );

    try analyzer.diagnostics.append(allocator, diag);

    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    var lines = SourceLines.init(allocator, analyzer.getIoContext());
    defer lines.deinit();
    try lines.add("test.zig", "const demo = 1;\n");
    var formatter = ConsoleFormatter.init(&lines);
    try formatter.write(&writer, analyzer.diagnostics.items);

    const output = writer.buffered();
    try testing.expect(std.mem.indexOf(u8, output, "Found 1 issue(s):") != null);
    try testing.expect(std.mem.indexOf(u8, output, "test.zig:1:1") != null);
}

test "the settings of a rule drop the findings that they turn off" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var analyzer = Analyzer.init(allocator);
    defer analyzer.deinit();
    analyzer.setConfig(.{
        .rule_filter = .none,
        .rules = &.{.{ .rule = "test-rule", .severity = .hint, .possible = .off }},
    });

    const range = diagnostic_mod.SourceRange.fromSingleLocation(diagnostic_mod.Location.init(1, 1));
    for ([_]diagnostic_mod.Confidence{ .possible, .definite, .possible }) |confidence| {
        var diag = try Diagnostic.init(allocator, "test.zig", "test-rule", .err, "message", range);
        diag.confidence = confidence;
        try analyzer.diagnostics.append(allocator, diag);
    }
    // The testing allocator checks that the messages of the dropped findings are freed.
    analyzer.applyRuleSettings(0);

    try testing.expectEqual(@as(usize, 1), analyzer.diagnostics.items.len);
    try testing.expectEqual(diagnostic_mod.Severity.hint, analyzer.diagnostics.items[0].severity);
}

test "Analyzer SARIF output format" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const diagnostic = diagnostic_mod;
    const Location = diagnostic.Location;
    const SourceRange = diagnostic.SourceRange;

    var analyzer = Analyzer.init(allocator);
    defer analyzer.deinit();

    const diag1 = try Diagnostic.init(
        allocator,
        "test1.zig",
        "test-rule",
        .err,
        "Test error",
        SourceRange.init(Location.init(1, 1), Location.init(1, 5)),
    );

    const diag2 = try Diagnostic.init(
        allocator,
        "test2.zig",
        "other-rule",
        .warning,
        "Test warning",
        SourceRange.init(Location.init(2, 3), Location.init(2, 8)),
    );

    try analyzer.diagnostics.append(allocator, diag1);
    try analyzer.diagnostics.append(allocator, diag2);

    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var lines = SourceLines.init(allocator, analyzer.getIoContext());
    defer lines.deinit();
    try lines.add("test1.zig", "const demo = 1;\n");
    try lines.add("test2.zig", "\nconst demo = 1;\n");
    var formatter = SarifFormatter.init(allocator, &analyzer.checker_manager, analyzer.tool_version, analyzer.diagnostics.items, &lines);
    try formatter.write(&output.writer);

    const result = output.written();
    try testing.expect(std.mem.indexOf(u8, result, "\"version\": \"2.1.0\"") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"$schema\":") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"runs\":") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"tool\":") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"driver\":") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"name\": \"Zwanzig\"") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"rules\":") != null);
    try testing.expect(std.mem.indexOf(u8, result, "\"results\":") != null);
    try testing.expect(std.mem.indexOf(u8, result, "test1.zig") != null);
    try testing.expect(std.mem.indexOf(u8, result, "test2.zig") != null);
    try testing.expect(std.mem.indexOf(u8, result, "test-rule") != null);
    try testing.expect(std.mem.indexOf(u8, result, "other-rule") != null);
}

test "Analyzer cache enabled" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var io_context = try compat.Context.init(allocator, 1);
    defer io_context.deinit();
    try compat.makePath(&io_context, ".zwanzig-cache");
    defer compat.deleteTree(&io_context, ".zwanzig-cache") catch |err| {
        log.warn("failed to clean up test directory: {}", .{err});
    };

    var analyzer = Analyzer.initWithContext(allocator, &io_context);
    defer analyzer.deinit();

    try analyzer.enableCache();
    try testing.expect(analyzer.use_cache);
    try testing.expect(analyzer.cache != null);
}

test "Analyzer cache hit still produces diagnostics" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const DupeImportRule = @import("rules/dupe_import.zig").DupeImportRule;

    var io_context = try compat.Context.init(allocator, 1);
    defer io_context.deinit();
    var tmp_dir = compat.TestDir.init();
    defer tmp_dir.cleanup();

    // File with duplicate imports to trigger a diagnostic
    const test_file_content =
        \\const std = @import("std");
        \\const std2 = @import("std");
    ;
    try tmp_dir.writeFile("test.zig", test_file_content);

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const test_file_path = try std.fmt.bufPrint(&path_buf, "{s}/test.zig", .{tmp_dir.path()});

    var first_run_diag_count: usize = 0;

    // First run - populates cache
    {
        var analyzer1 = Analyzer.initWithContext(allocator, &io_context);
        defer analyzer1.deinit();
        try analyzer1.enableCache();
        try analyzer1.registerRule(&DupeImportRule.rule);

        try analyzer1.analyzeFile(test_file_path);
        first_run_diag_count = analyzer1.diagnostics.items.len;
        try testing.expect(first_run_diag_count > 0);
    }

    // Second run - should hit cache but still produce same diagnostics
    {
        var analyzer2 = Analyzer.initWithContext(allocator, &io_context);
        defer analyzer2.deinit();
        try analyzer2.enableCache();
        try analyzer2.registerRule(&DupeImportRule.rule);

        try analyzer2.analyzeFile(test_file_path);
        try testing.expectEqual(first_run_diag_count, analyzer2.diagnostics.items.len);
    }
}

const ParseFailureProject = struct {
    io_context: compat.Context,
    dir: compat.TestDir,
    analyzer: Analyzer,

    fn init(allocator: std.mem.Allocator) !ParseFailureProject {
        var project: ParseFailureProject = .{
            .io_context = try compat.Context.init(allocator, 1),
            .dir = compat.TestDir.init(),
            .analyzer = undefined,
        };
        project.analyzer = Analyzer.init(allocator);
        return project;
    }

    fn deinit(self: *ParseFailureProject) void {
        self.analyzer.deinit();
        self.dir.cleanup();
        self.io_context.deinit();
    }

    fn analyze(self: *ParseFailureProject, name: []const u8, content: []const u8) !void {
        try self.dir.writeFile(name, content);
        const path = try std.fs.path.join(self.analyzer.allocator, &.{ self.dir.path(), name });
        defer self.analyzer.allocator.free(path);
        self.analyzer.setIoContext(&self.io_context);
        try self.analyzer.analyzeFile(path);
    }
};

test "a file that does not parse is listed" {
    const allocator = std.testing.allocator;
    var project = try ParseFailureProject.init(allocator);
    defer project.deinit();

    try project.analyze("ok.zig", "pub fn ok() void {}\n");
    try project.analyze("broken.zig", "const x = ;\n");

    try std.testing.expectEqual(@as(usize, 1), project.analyzer.unparsed_files.items.len);
    const failure = project.analyzer.unparsed_files.items[0];
    try std.testing.expect(std.mem.endsWith(u8, failure.file_path, "broken.zig"));
    try std.testing.expectEqual(@as(usize, 1), failure.line);
    try std.testing.expectEqual(@as(usize, 11), failure.column);

    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try project.analyzer.writeUnparsedFiles(&writer);
    const text = writer.buffered();
    try std.testing.expect(std.mem.startsWith(u8, text, "error: 1 file(s) do not parse; rules that need the syntax tree skipped them:\n"));
    try std.testing.expect(std.mem.indexOf(u8, text, "broken.zig:1:11: expected expression") != null);
}

test "a project whose files all parse lists nothing" {
    const allocator = std.testing.allocator;
    var project = try ParseFailureProject.init(allocator);
    defer project.deinit();

    try project.analyze("ok.zig", "pub fn ok() void {}\n");

    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try project.analyzer.writeUnparsedFiles(&writer);
    try std.testing.expectEqualStrings("", writer.buffered());
}

test "unparsed files are listed in path order" {
    const allocator = std.testing.allocator;
    var project = try ParseFailureProject.init(allocator);
    defer project.deinit();

    try project.analyze("b.zig", "const x = ;\n");
    try project.analyze("a.zig", "const y = ;\n");

    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try project.analyzer.writeUnparsedFiles(&writer);
    const text = writer.buffered();
    const a = std.mem.indexOf(u8, text, "a.zig:") orelse return error.TestUnexpectedResult;
    const b = std.mem.indexOf(u8, text, "b.zig:") orelse return error.TestUnexpectedResult;
    try std.testing.expect(a < b);
}

test "text output does not claim that unparsed files have no issues" {
    const allocator = std.testing.allocator;
    var buffer: [128]u8 = undefined;
    var lines = SourceLines.init(allocator, compat.defaultContext());
    defer lines.deinit();

    var clean_writer: std.Io.Writer = .fixed(&buffer);
    var clean = ConsoleFormatter.init(&lines);
    try clean.write(&clean_writer, &.{});
    try std.testing.expectEqualStrings("No issues found.\n", clean_writer.buffered());

    var partial_writer: std.Io.Writer = .fixed(&buffer);
    var partial = ConsoleFormatter.init(&lines);
    partial.unparsed_file_count = 1;
    try partial.write(&partial_writer, &.{});
    try std.testing.expectEqualStrings("No issues found in the files that parse.\n", partial_writer.buffered());

    var unread_writer: std.Io.Writer = .fixed(&buffer);
    var unread = ConsoleFormatter.init(&lines);
    unread.unread_path_count = 1;
    try unread.write(&unread_writer, &.{});
    try std.testing.expectEqualStrings("No issues found in the files that could be read.\n", unread_writer.buffered());
}

test "a long list of unparsed files is cut" {
    const allocator = std.testing.allocator;
    var project = try ParseFailureProject.init(allocator);
    defer project.deinit();

    const count = max_listed_failures + 3;
    for (0..count) |i| {
        var name_buffer: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "broken{d:0>2}.zig", .{i});
        try project.analyze(name, "const x = ;\n");
    }

    var buffer: [8192]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try project.analyzer.writeUnparsedFiles(&writer);
    const text = writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, text, "error: 23 file(s) do not parse") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "broken19.zig:") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "broken20.zig:") == null);
    try std.testing.expect(std.mem.endsWith(u8, text, "  ... and 3 more\n"));
}

fn jsonMember(value: std.json.Value, name: []const u8) !std.json.Value {
    return value.object.get(name) orelse error.TestUnexpectedResult;
}

test "a file that does not parse fails the run and appears in the json output" {
    const allocator = std.testing.allocator;
    var project = try ParseFailureProject.init(allocator);
    defer project.deinit();

    try project.analyze("ok.zig", "pub fn ok() void {}\n");
    try std.testing.expect(!project.analyzer.hasFailures(.hint));

    try project.analyze("broken.zig", "const x = ;\n");
    try std.testing.expect(project.analyzer.hasFailures(.hint));
    try std.testing.expect(!project.analyzer.hasDiagnostics());

    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try project.analyzer.printJsonResults(&output.writer);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, output.written(), .{});
    defer parsed.deinit();
    const failures = try jsonMember(parsed.value, "parse_failures");
    try std.testing.expectEqual(@as(usize, 1), failures.array.items.len);
    const failure = failures.array.items[0];
    try std.testing.expect(std.mem.endsWith(u8, (try jsonMember(failure, "file")).string, "broken.zig"));
    try std.testing.expectEqual(@as(i64, 1), (try jsonMember(failure, "line")).integer);
    try std.testing.expectEqual(@as(i64, 11), (try jsonMember(failure, "column")).integer);
    try std.testing.expect(std.mem.indexOf(u8, (try jsonMember(failure, "message")).string, "expected") != null);
}

test "the json output of a project that parses has no parse failures" {
    const allocator = std.testing.allocator;
    var project = try ParseFailureProject.init(allocator);
    defer project.deinit();
    try project.analyze("ok.zig", "pub fn ok() void {}\n");

    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try project.analyzer.printJsonResults(&output.writer);

    try std.testing.expect(std.mem.indexOf(u8, output.written(), "\"parse_failures\": []") != null);
}

test "a file that cannot be read does not stop the analysis of the others" {
    const allocator = std.testing.allocator;
    var project = try ParseFailureProject.init(allocator);
    defer project.deinit();
    project.analyzer.setIoContext(&project.io_context);

    const missing = try std.fs.path.join(allocator, &.{ project.dir.path(), "missing.zig" });
    defer allocator.free(missing);
    try project.analyzer.analyzeFile(missing);
    try project.analyze("broken.zig", "const x = ;\n");

    try std.testing.expect(project.analyzer.hasFailures(.hint));
    try std.testing.expectEqual(@as(usize, 1), project.analyzer.unparsed_files.items.len);

    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try project.analyzer.writeUnreadPaths(&writer);
    try std.testing.expect(std.mem.startsWith(u8, writer.buffered(), "error: 1 path(s) cannot be read and are not analyzed:\n"));
    try std.testing.expect(std.mem.endsWith(u8, writer.buffered(), "missing.zig: no such file or directory\n"));

    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try project.analyzer.printJsonResults(&output.writer);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, output.written(), .{});
    defer parsed.deinit();
    const failures = (try jsonMember(parsed.value, "read_failures")).array.items;
    try std.testing.expectEqual(@as(usize, 1), failures.len);
    try std.testing.expectEqualStrings(missing, (try jsonMember(failures[0], "file")).string);
    try std.testing.expectEqualStrings("no such file or directory", (try jsonMember(failures[0], "message")).string);
}

test "a file larger than 10 MB is analyzed" {
    const allocator = std.testing.allocator;
    var project = try ParseFailureProject.init(allocator);
    defer project.deinit();

    const line = "// A comment line of the large file.\n";
    const content = try allocator.alloc(u8, line.len * 300_000);
    defer allocator.free(content);
    for (0..300_000) |i| @memcpy(content[i * line.len ..][0..line.len], line);
    // The error at the end shows that the whole file is read.
    @memcpy(content[content.len - 13 ..], "\nconst x = ;\n");

    try project.analyze("large.zig", content);
    try std.testing.expectEqual(@as(usize, 0), project.analyzer.read_failures.count());
    try std.testing.expectEqual(@as(usize, 1), project.analyzer.unparsed_files.items.len);
}

test "only the rules that read the text or the tokens run on a file that does not parse" {
    const allocator = std.testing.allocator;
    var project = try ParseFailureProject.init(allocator);
    defer project.deinit();
    try @import("cli/registry.zig").registerDefaults(&project.analyzer);

    // The parser drops the only uses of `double` and `count`.
    try project.analyze("newer.zig",
        \\// TODO: port
        \\const a = @import("a.zig");
        \\const b = @import("a.zig");
        \\fn double(x: u32) u32 {
        \\    return x * 2;
        \\}
        \\pub fn size(count: u32) u32 {
        \\    const s: newer struct { n: u32 } = .{ .n = double(count) };
        \\    return s.n;
        \\}
        \\
    );

    try std.testing.expectEqual(@as(usize, 1), project.analyzer.unparsed_files.items.len);
    try std.testing.expectEqual(@as(usize, 2), project.analyzer.diagnostics.items.len);
    for (project.analyzer.diagnostics.items) |diag| {
        errdefer std.debug.print("reported by {s}\n", .{diag.rule_id});
        try std.testing.expect(std.mem.eql(u8, diag.rule_id, "todo") or std.mem.eql(u8, diag.rule_id, "dupe-import"));
    }
}
