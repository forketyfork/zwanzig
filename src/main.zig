const std = @import("std");
const compat = @import("compat.zig");
const build_options = @import("build_options");
const cli_run = @import("cli/run.zig");
const args_mod = @import("cli/args.zig");

comptime {
    _ = @import("compat.zig");
}

pub const std_options = std.Options{
    .log_level = @enumFromInt(@intFromEnum(build_options.log_level)),
};

test {
    _ = @import("test_modules.zig");
}

pub fn main() !void {
    try compat.runOnAnalysisStack(run, .{});
}

fn run() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{ .thread_safe = true }){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    const cli_args = cli_run.parseCliArgs(compat.defaultContext(), allocator, args);
    defer args_mod.freeCliArgs(allocator, cli_args);

    var io_context = try compat.Context.init(allocator, cli_args.thread_count);
    defer io_context.deinit();

    try cli_run.runParsed(allocator, cli_args, &io_context);
}
