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

pub fn main(init: std.process.Init) !void {
    try compat.runOnAnalysisStack(run, .{init});
}

fn run(init: std.process.Init) !void {
    const allocator = init.gpa;
    const args: []const []const u8 = try init.minimal.args.toSlice(init.arena.allocator());

    const cli_args = cli_run.parseCliArgs(compat.defaultContext(), allocator, args);
    defer args_mod.freeCliArgs(allocator, cli_args);

    var io_context = try compat.Context.init(allocator, cli_args.thread_count);
    defer io_context.deinit();

    try cli_run.runParsed(allocator, cli_args, &io_context);
}

test {
    _ = @import("test_modules.zig");
}
