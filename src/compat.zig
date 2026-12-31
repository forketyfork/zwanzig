//! Compile-time gate for supported Zig toolchains.
//!
//! Zwanzig embeds the std.zig parser of the compiler that builds it, and
//! depends on unstable standard-library and syntax-tree APIs. Only the
//! exact versions listed here are tested; anything else - including dev
//! builds and untested patch releases - must fail loudly at compile time.

const std = @import("std");
const builtin = @import("builtin");

pub const supported_zig_versions = [_]std.SemanticVersion{
    .{ .major = 0, .minor = 15, .patch = 2 },
    .{ .major = 0, .minor = 16, .patch = 0 },
    .{ .major = 0, .minor = 17, .patch = 1 },
};

comptime {
    var supported = false;
    for (supported_zig_versions) |v| {
        if (builtin.zig_version.order(v) == .eq) supported = true;
    }
    if (!supported) {
        @compileError("zwanzig does not support Zig " ++ builtin.zig_version_string ++
            "; supported versions: 0.15.2, 0.16.0, 0.17.1 (see docs/ZIG_0_16_MIGRATION_PLAN.md)");
    }
}

pub const Frontend = enum {
    zig_0_15,
    zig_0_16,
    zig_0_17,
};

pub const frontend: Frontend = switch (builtin.zig_version.minor) {
    15 => .zig_0_15,
    16 => .zig_0_16,
    17 => .zig_0_17,
    else => unreachable,
};

pub const io = if (builtin.zig_version.minor >= 16)
    @import("compat/zig_0_16/io.zig")
else
    @import("compat/zig_0_15/io.zig");

pub fn parseAst(allocator: std.mem.Allocator, source: [:0]const u8) std.mem.Allocator.Error!std.zig.Ast {
    if (builtin.zig_version.minor >= 17) {
        return std.zig.Ast.parse(allocator, source, .{ .mode = .zig });
    }
    return std.zig.Ast.parse(allocator, source, .zig);
}

pub inline fn isArrayMultTag(tag: std.zig.Ast.Node.Tag) bool {
    return if (@hasField(std.zig.Ast.Node.Tag, "array_mult")) tag == .array_mult else false;
}

/// `**` is one token in the Zig releases that have the operator for arrays.
pub inline fn isDoubleAsteriskToken(tag: std.zig.Token.Tag) bool {
    return if (@hasField(std.zig.Token.Tag, "asterisk_asterisk")) tag == .asterisk_asterisk else false;
}

pub const AsmNodes = struct {
    template: std.zig.Ast.Node.Index,
    items: []const std.zig.Ast.Node.Index,
};

/// The nodes of an `asm` with the list of clobbers that Zig 0.15 still parses, or null for any other
/// node.
pub fn legacyAsmNodes(tree: *const std.zig.Ast, node: std.zig.Ast.Node.Index) ?AsmNodes {
    if (!@hasField(std.zig.Ast.Node.Tag, "asm_legacy")) return null;
    if (tree.nodeTag(node) != .asm_legacy) return null;
    const full = tree.asmLegacy(node);
    return .{ .template = full.ast.template, .items = full.ast.items };
}

pub const ErrdeferData = struct {
    payload_token: ?u32,
    body_node: std.zig.Ast.Node.Index,
};

pub fn errdeferData(node_data: std.zig.Ast.Node.Data) ErrdeferData {
    if (builtin.zig_version.minor >= 17) {
        return .{
            .payload_token = null,
            .body_node = node_data.node,
        };
    }
    const pair = node_data.opt_token_and_node;
    return .{
        .payload_token = pair[0].unwrap(),
        .body_node = pair[1],
    };
}

/// The stack of every thread that analyzes files. The analysis recurses on the syntax tree, and
/// `syntax.max_depth` limits its depth.
///
/// Most systems give memory only to the part of the stack that is used. Windows reserves memory for
/// all of it, for each thread, so the stack there is only as large as a release build needs.
pub const analysis_stack_size = if (builtin.os.tag == .windows) 64 * 1024 * 1024 else 512 * 1024 * 1024;

/// Runs `function` on a thread with `analysis_stack_size`. The main thread analyzes files too, and
/// its stack has the size that the system gives it.
pub fn runOnAnalysisStack(comptime function: anytype, args: anytype) !void {
    const Runner = struct {
        fn run(result: *anyerror!void, function_args: @TypeOf(args)) void {
            result.* = @call(.auto, function, function_args);
        }
    };
    var result: anyerror!void = {};
    const thread = try std.Thread.spawn(.{ .stack_size = analysis_stack_size }, Runner.run, .{ &result, args });
    thread.join();
    return result;
}

const ProgramMain = if (builtin.zig_version.minor >= 16) fn (std.process.Init) anyerror!void else fn () anyerror!void;

/// The `main` of a program: `pub const main = compat.programMain(run);`. The first argument is
/// the name of the program.
pub fn programMain(comptime run: fn (std.mem.Allocator, []const []const u8) anyerror!void) ProgramMain {
    if (builtin.zig_version.minor >= 16) return struct {
        fn main(init: std.process.Init) anyerror!void {
            try run(init.gpa, try init.minimal.args.toSlice(init.arena.allocator()));
        }
    }.main;
    return struct {
        fn main() anyerror!void {
            var gpa: std.heap.DebugAllocator(.{}) = .init;
            defer _ = gpa.deinit();
            const args = try std.process.argsAlloc(gpa.allocator());
            defer std.process.argsFree(gpa.allocator(), args);
            try run(gpa.allocator(), args);
        }
    }.main;
}

pub const Context = io.Context;
pub const Executor = io.Executor;
pub const Mutex = io.Mutex;
pub const EntryKind = io.EntryKind;
pub const DirectoryEntry = io.DirectoryEntry;
pub const Directory = io.Directory;
pub const OutputWriter = io.OutputWriter;
pub const TestDir = io.TestDir;

pub const TaskFn = io.TaskFn;

pub const defaultContext = io.defaultContext;
pub const initMutex = io.initMutex;
pub const lockMutex = io.lockMutex;
pub const unlockMutex = io.unlockMutex;
pub const openDir = io.openDir;
pub const closeDir = io.closeDir;
pub const nextDir = io.nextDir;
pub const readFileAlloc = io.readFileAlloc;
pub const writeFile = io.writeFile;
pub const makePath = io.makePath;
pub const deleteFile = io.deleteFile;
pub const deleteTree = io.deleteTree;
pub const stat = io.stat;
pub const currentPathAlloc = io.currentPathAlloc;
pub const timestamp = io.timestamp;

test "Executor runs submitted tasks to completion" {
    const allocator = std.testing.allocator;

    var context = try Context.init(allocator, 2);
    defer context.deinit();

    var executor = try Executor.init(&context, allocator, 2);
    defer executor.deinit();

    var completed = std.atomic.Value(usize).init(0);
    const Task = struct {
        fn run(_: usize, raw_context: *anyopaque) void {
            const counter: *std.atomic.Value(usize) = @ptrCast(@alignCast(raw_context));
            _ = counter.fetchAdd(1, .monotonic);
        }
    };

    for (0..4) |index| {
        try executor.spawn(Task.run, index, @ptrCast(&completed));
    }
    try executor.wait();

    try std.testing.expectEqual(@as(usize, 4), completed.load(.acquire));
}
