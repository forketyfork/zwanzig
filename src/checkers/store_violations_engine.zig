const std = @import("std");
const log = std.log.scoped(.store_violations_engine);
const checker_mod = @import("../checker.zig");
const Checker = checker_mod.Checker;
const CheckerError = checker_mod.CheckerError;
const Diagnostic = checker_mod.Diagnostic;
const Source = @import("../source.zig").Source;
const TypeContext = @import("../type_context.zig").TypeContext;
const config_mod = @import("../config.zig");
const Config = config_mod.Config;
const ResourceModel = config_mod.ResourceModel;
const ids = @import("../ids.zig");
const engine_scan = @import("engine_scan.zig");
const store_mod = @import("../engine/store.zig");
const StoreViolation = store_mod.StoreViolation;

/// Engine-based checker that reports store violations (double-free, free without alloc).
pub const StoreViolationsEngineChecker = struct {
    pub const checker: Checker = .{
        .name = "store-violations-engine",
        .default_severity = .err,
        .checkAstFn = checkAst,
        .engine_scan = &engine_scan_hooks,
    };

    const ReportedKey = struct { u32, store_mod.StoreViolationKind };

    const engine_scan_hooks = engine_scan.scanOf(State, .typed, false, scanFunction, null);

    const State = struct {
        reported: std.AutoHashMap(ReportedKey, void),

        pub fn init(allocator: std.mem.Allocator) State {
            return .{ .reported = .init(allocator) };
        }

        pub fn deinit(self: *State) void {
            self.reported.deinit();
        }
    };

    fn checkAst(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        context: checker_mod.CheckerContext,
    ) CheckerError!void {
        try engine_scan.runScans(src, allocator, diagnostics, context, &.{&checker});
    }

    fn scanFunction(
        state: *State,
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        _: checker_mod.CheckerContext,
        _: ids.AstNodeId,
        run: engine_scan.Run,
    ) CheckerError!void {
        if (!run.completed) return;

        for (run.engine.getGraph().nodes.items) |node| {
            for (node.state.getStoreViolations()) |violation| {
                const token = if (violation.call_token) |t| t else ids.varIndex(violation.region);
                const key: ReportedKey = .{ token, violation.kind };
                if (state.reported.contains(key)) continue;
                try state.reported.put(key, {});
                try emitViolationDiagnostic(src, allocator, diagnostics, violation);
            }
        }
    }

    fn emitViolationDiagnostic(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
        violation: StoreViolation,
    ) CheckerError!void {
        const message = switch (violation.kind) {
            .double_free => "double-free detected for resource",
            .free_without_alloc => "free without tracked allocation",
            .double_close => "double-close detected for resource",
            .close_without_open => "close without tracked open",
            .use_after_free => "use after free",
            .use_after_close => "use after close",
            .resource_leak => "resource leak: allocation or open not released",
            .defer_frees_escapee => "resource is freed by defer but already escaped into an outer container — use-after-free",
        };

        const token = violation.call_token orelse ids.varIndex(violation.region);
        const loc = src.tokenLocation(token) catch |err| {
            log.warn("failed to map store violation location: {}", .{err});
            return;
        };

        const diag = Diagnostic.initAtLocation(
            allocator,
            src.getFilePath(),
            "store-violations-engine",
            .err,
            message,
            loc.line,
            loc.column,
        ) catch return;

        diagnostics.append(allocator, diag) catch return;
    }
};

test "store_violations_engine reports double free" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 =
        \\const std = @import("std");
        \\fn foo(allocator: std.mem.Allocator) !void {
        \\    var ptr = try allocator.alloc(u8, 1);
        \\    allocator.free(ptr);
        \\    allocator.free(ptr);
        \\}
    ;

    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();
    var type_ctx = TypeContext.init(allocator, &source);
    defer type_ctx.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| {
            diag.deinit(allocator);
        }
        diagnostics.deinit(allocator);
    }

    try StoreViolationsEngineChecker.checker.checkAst(&source, allocator, &diagnostics, .{ .build_metadata = null, .type_context = &type_ctx });
    try testing.expectEqual(@as(usize, 1), diagnostics.items.len);
    try testing.expectEqualStrings("store-violations-engine", diagnostics.items[0].rule_id);
    try testing.expect(std.mem.indexOf(u8, diagnostics.items[0].message, "double-free") != null);
}

test "store_violations_engine reports free without alloc" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 =
        \\const std = @import("std");
        \\fn foo(allocator: std.mem.Allocator) void {
        \\    var buf = [_]u8{0};
        \\    var ptr = buf[0..];
        \\    allocator.free(ptr);
        \\}
    ;

    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();
    var type_ctx = TypeContext.init(allocator, &source);
    defer type_ctx.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| {
            diag.deinit(allocator);
        }
        diagnostics.deinit(allocator);
    }

    try StoreViolationsEngineChecker.checker.checkAst(&source, allocator, &diagnostics, .{ .build_metadata = null, .type_context = &type_ctx });
    try testing.expectEqual(@as(usize, 1), diagnostics.items.len);
    try testing.expectEqualStrings("store-violations-engine", diagnostics.items[0].rule_id);
    try testing.expect(std.mem.indexOf(u8, diagnostics.items[0].message, "free without tracked allocation") != null);
}

test "store_violations_engine reports use after free" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 =
        \\const std = @import("std");
        \\fn foo(allocator: std.mem.Allocator) !void {
        \\    var ptr = try allocator.alloc(u8, 1);
        \\    allocator.free(ptr);
        \\    _ = ptr;
        \\}
    ;

    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();
    var type_ctx = TypeContext.init(allocator, &source);
    defer type_ctx.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| {
            diag.deinit(allocator);
        }
        diagnostics.deinit(allocator);
    }

    try StoreViolationsEngineChecker.checker.checkAst(&source, allocator, &diagnostics, .{ .build_metadata = null, .type_context = &type_ctx });
    try testing.expectEqual(@as(usize, 1), diagnostics.items.len);
    try testing.expectEqualStrings("store-violations-engine", diagnostics.items[0].rule_id);
    try testing.expect(std.mem.indexOf(u8, diagnostics.items[0].message, "use after free") != null);
}

test "store_violations_engine reports leak" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const code: [:0]const u8 =
        \\const std = @import("std");
        \\fn foo(allocator: std.mem.Allocator) !void {
        \\    var ptr = try allocator.alloc(u8, 1);
        \\    _ = ptr;
        \\}
    ;

    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();
    var type_ctx = TypeContext.init(allocator, &source);
    defer type_ctx.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| {
            diag.deinit(allocator);
        }
        diagnostics.deinit(allocator);
    }

    // Widening merges the leaking path with the error path of `try` at the exit of the function.
    try StoreViolationsEngineChecker.checker.checkAst(&source, allocator, &diagnostics, .{
        .build_metadata = null,
        .type_context = &type_ctx,
        .analysis_limits = .{ .use_widening = false },
    });
    try testing.expectEqual(@as(usize, 1), diagnostics.items.len);
    try testing.expectEqualStrings("store-violations-engine", diagnostics.items[0].rule_id);
    try testing.expect(std.mem.indexOf(u8, diagnostics.items[0].message, "resource leak") != null);
}

test "store_violations_engine detects config-driven resource model" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const code: [:0]const u8 =
        \\const std = @import("std");
        \\const MyPool = struct {
        \\    fn acquire(_: *const MyPool) i32 { return 42; }
        \\};
        \\fn foo() void {
        \\    const pool = MyPool{};
        \\    const res = pool.acquire();
        \\    // Missing pool.release(res) - should detect as leak based on config model
        \\    _ = res;
        \\}
    ;

    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();
    var type_ctx = TypeContext.init(allocator, &source);
    defer type_ctx.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| {
            diag.deinit(allocator);
        }
        diagnostics.deinit(allocator);
    }

    // Create a config with a custom resource model that treats "acquire" as an open
    const cfg = Config{
        .rule_filter = .none,
        .resource_models = &.{
            ResourceModel{ .kind = .open, .method_name = "acquire", .receiver_type = "MyPool" },
        },
    };

    const context = checker_mod.CheckerContext{
        .build_metadata = null,
        .type_context = &type_ctx,
        .config = &cfg,
    };
    try StoreViolationsEngineChecker.checker.checkAst(&source, allocator, &diagnostics, context);

    // Should detect a leak because acquire() is recognized as an open based on config
    try testing.expectEqual(@as(usize, 1), diagnostics.items.len);
    try testing.expectEqualStrings("store-violations-engine", diagnostics.items[0].rule_id);
    try testing.expect(std.mem.indexOf(u8, diagnostics.items[0].message, "resource leak") != null);
}

test "store_violations_engine detects config-driven fqn model with field access chain" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const code: [:0]const u8 =
        \\const std = @import("std");
        \\const MyPool = struct {
        \\    fn acquire(_: *MyPool) i32 { return 42; }
        \\};
        \\const Context = struct {
        \\    pool: MyPool,
        \\};
        \\fn foo() void {
        \\    var ctx = Context{ .pool = MyPool{} };
        \\    const res = ctx.pool.acquire();
        \\    _ = res;
        \\}
    ;

    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();
    var type_ctx = TypeContext.init(allocator, &source);
    defer type_ctx.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| {
            diag.deinit(allocator);
        }
        diagnostics.deinit(allocator);
    }

    const cfg = Config{
        .rule_filter = .none,
        .resource_models = &.{
            ResourceModel{ .kind = .open, .fqn = "ctx.pool.acquire" },
        },
    };

    const context = checker_mod.CheckerContext{
        .build_metadata = null,
        .type_context = &type_ctx,
        .config = &cfg,
    };
    try StoreViolationsEngineChecker.checker.checkAst(&source, allocator, &diagnostics, context);

    try testing.expectEqual(@as(usize, 1), diagnostics.items.len);
    try testing.expectEqualStrings("store-violations-engine", diagnostics.items[0].rule_id);
    try testing.expect(std.mem.indexOf(u8, diagnostics.items[0].message, "resource leak") != null);
}

/// Helper: run the engine checker and return the number of `defer_frees_escapee`-style
/// diagnostics. Counting the keyword keeps the assertion stable even if other
/// engine checks pick up unrelated issues in a fixture.
fn countEscapeeDiagnostics(allocator: std.mem.Allocator, code: [:0]const u8) !usize {
    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();
    var type_ctx = TypeContext.init(allocator, &source);
    defer type_ctx.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| diag.deinit(allocator);
        diagnostics.deinit(allocator);
    }

    try StoreViolationsEngineChecker.checker.checkAst(&source, allocator, &diagnostics, .{
        .build_metadata = null,
        .type_context = &type_ctx,
    });

    var count: usize = 0;
    for (diagnostics.items) |diag| {
        if (std.mem.indexOf(u8, diag.message, "escaped into an outer container") != null) {
            count += 1;
        }
    }
    return count;
}

test "store_violations_engine flags defer-free of slice escaped into outer ArrayList" {
    const code: [:0]const u8 =
        \\const std = @import("std");
        \\const Item = struct { text: []const u8 };
        \\fn render(allocator: std.mem.Allocator) !void {
        \\    var run_inputs: std.ArrayList(Item) = .empty;
        \\    defer run_inputs.deinit(allocator);
        \\    if (true) {
        \\        const spaces = try allocator.alloc(u8, 2);
        \\        defer allocator.free(spaces);
        \\        try run_inputs.append(allocator, .{ .text = spaces });
        \\    }
        \\}
    ;
    try std.testing.expectEqual(@as(usize, 1), try countEscapeeDiagnostics(std.testing.allocator, code));
}

test "store_violations_engine ignores defer at function-body scope" {
    // Same-scope defers fire in reverse order, so the container is destroyed
    // before the resource. No UAF, no diagnostic.
    const code: [:0]const u8 =
        \\const std = @import("std");
        \\const Item = struct { text: []const u8 };
        \\fn ok(allocator: std.mem.Allocator) !void {
        \\    var run_inputs: std.ArrayList(Item) = .empty;
        \\    defer run_inputs.deinit(allocator);
        \\    const spaces = try allocator.alloc(u8, 2);
        \\    defer allocator.free(spaces);
        \\    try run_inputs.append(allocator, .{ .text = spaces });
        \\}
    ;
    try std.testing.expectEqual(@as(usize, 0), try countEscapeeDiagnostics(std.testing.allocator, code));
}

test "store_violations_engine flags fn-body defer when container is a parameter" {
    // The container outlives the function, so the defer at function-body scope
    // fires while the caller still holds the appended slice — a real UAF.
    const code: [:0]const u8 =
        \\const std = @import("std");
        \\const Item = struct { text: []const u8 };
        \\fn render(allocator: std.mem.Allocator, sink: *std.ArrayList(Item)) !void {
        \\    const spaces = try allocator.alloc(u8, 2);
        \\    defer allocator.free(spaces);
        \\    try sink.append(allocator, .{ .text = spaces });
        \\}
    ;
    try std.testing.expectEqual(@as(usize, 1), try countEscapeeDiagnostics(std.testing.allocator, code));
}

test "store_violations_engine ignores escape into container declared in same block" {
    const code: [:0]const u8 =
        \\const std = @import("std");
        \\const Item = struct { text: []const u8 };
        \\fn ok(allocator: std.mem.Allocator) !void {
        \\    if (true) {
        \\        var inner: std.ArrayList(Item) = .empty;
        \\        defer inner.deinit(allocator);
        \\        const spaces = try allocator.alloc(u8, 2);
        \\        defer allocator.free(spaces);
        \\        try inner.append(allocator, .{ .text = spaces });
        \\    }
        \\}
    ;
    try std.testing.expectEqual(@as(usize, 0), try countEscapeeDiagnostics(std.testing.allocator, code));
}

test "store_violations_engine ignores errdefer ownership-transfer idiom" {
    // errdefer fires only on the error path; on success the container owns the
    // resource. This is the canonical transfer-on-success pattern.
    const code: [:0]const u8 =
        \\const std = @import("std");
        \\fn load(allocator: std.mem.Allocator, src: []const u8, list: *std.ArrayList([]u8)) !void {
        \\    while (true) {
        \\        const path_copy = try allocator.dupe(u8, src);
        \\        errdefer allocator.free(path_copy);
        \\        try list.append(allocator, path_copy);
        \\    }
        \\}
    ;
    try std.testing.expectEqual(@as(usize, 0), try countEscapeeDiagnostics(std.testing.allocator, code));
}

test "store_violations_engine flags escape through insertSlice into outer list" {
    const code: [:0]const u8 =
        \\const std = @import("std");
        \\fn render(allocator: std.mem.Allocator, list: *std.ArrayList([]const u8)) !void {
        \\    if (true) {
        \\        const value = try allocator.alloc(u8, 2);
        \\        defer allocator.free(value);
        \\        try list.insertSlice(allocator, 0, &.{value});
        \\    }
        \\}
    ;
    try std.testing.expectEqual(@as(usize, 1), try countEscapeeDiagnostics(std.testing.allocator, code));
}

test "store_violations_engine ignores defer free of var never appended" {
    const code: [:0]const u8 =
        \\const std = @import("std");
        \\const Item = struct { text: []const u8 };
        \\fn ok(allocator: std.mem.Allocator) !void {
        \\    var run_inputs: std.ArrayList(Item) = .empty;
        \\    defer run_inputs.deinit(allocator);
        \\    if (true) {
        \\        const spaces = try allocator.alloc(u8, 2);
        \\        defer allocator.free(spaces);
        \\        _ = spaces[0];
        \\    }
        \\}
    ;
    try std.testing.expectEqual(@as(usize, 0), try countEscapeeDiagnostics(std.testing.allocator, code));
}

test "store_violations_engine ignores appendSlice copy idiom" {
    // appendSlice / appendSliceAssumeCapacity / insertSlice iterate the slice
    // argument and copy each element. A bare slice arg (`appendSlice(out, tmp)`)
    // is consumed during the call; freeing tmp afterwards is safe. Only nested
    // references (e.g. `&.{tmp}`) retain a pointer to the freed memory.
    const code: [:0]const u8 =
        \\const std = @import("std");
        \\fn ok(allocator: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        \\    if (true) {
        \\        const tmp = try allocator.alloc(u8, 4);
        \\        defer allocator.free(tmp);
        \\        try out.appendSlice(allocator, tmp);
        \\    }
        \\}
    ;
    try std.testing.expectEqual(@as(usize, 0), try countEscapeeDiagnostics(std.testing.allocator, code));
}

test "store_violations_engine ignores appendSlice copy from slice expression" {
    const code: [:0]const u8 =
        \\const std = @import("std");
        \\fn ok(allocator: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        \\    if (true) {
        \\        const content = try allocator.alloc(u8, 4);
        \\        defer allocator.free(content);
        \\        try out.appendSlice(allocator, content[1..3]);
        \\    }
        \\}
    ;
    try std.testing.expectEqual(@as(usize, 0), try countEscapeeDiagnostics(std.testing.allocator, code));
}

test "store_violations_engine flags defer-free of slice escaped from switch arm" {
    // The architect-crash shape: a switch arm wraps the alloc + defer + append
    // pattern. Before switch CFG support landed, the engine never visited arm
    // bodies; this test guards that the engine now sees the escape.
    const code: [:0]const u8 =
        \\const std = @import("std");
        \\const Item = struct { text: []const u8 };
        \\const Kind = enum { heading, paragraph };
        \\fn render(allocator: std.mem.Allocator, kind: Kind, indent_spaces: usize) !void {
        \\    var run_inputs: std.ArrayList(Item) = .empty;
        \\    defer run_inputs.deinit(allocator);
        \\    switch (kind) {
        \\        .heading, .paragraph => {
        \\            if (indent_spaces > 0) {
        \\                const spaces = try allocator.alloc(u8, indent_spaces);
        \\                defer allocator.free(spaces);
        \\                try run_inputs.append(allocator, .{ .text = spaces });
        \\            }
        \\        },
        \\    }
        \\}
    ;
    try std.testing.expectEqual(@as(usize, 1), try countEscapeeDiagnostics(std.testing.allocator, code));
}

test "store_violations_engine detects double_free inside switch arm" {
    const allocator = std.testing.allocator;
    const code: [:0]const u8 =
        \\const std = @import("std");
        \\const Kind = enum { a, b };
        \\fn run(allocator: std.mem.Allocator, k: Kind) !void {
        \\    switch (k) {
        \\        .a => {
        \\            const p = try allocator.alloc(u8, 4);
        \\            allocator.free(p);
        \\            allocator.free(p);
        \\        },
        \\        .b => {},
        \\    }
        \\}
    ;

    var source = Source.init(allocator, "test.zig", code);
    defer source.deinit();
    var type_ctx = TypeContext.init(allocator, &source);
    defer type_ctx.deinit();

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    defer {
        for (diagnostics.items) |*diag| diag.deinit(allocator);
        diagnostics.deinit(allocator);
    }

    try StoreViolationsEngineChecker.checker.checkAst(&source, allocator, &diagnostics, .{
        .build_metadata = null,
        .type_context = &type_ctx,
    });

    var double_free_count: usize = 0;
    for (diagnostics.items) |diag| {
        if (std.mem.indexOf(u8, diag.message, "double-free") != null) double_free_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), double_free_count);
}
