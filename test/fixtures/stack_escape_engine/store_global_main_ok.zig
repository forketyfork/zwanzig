// EXPECT: none
const std = @import("std");

const App = struct { running: bool = true };

var app: ?*App = null;
var apps: std.ArrayList(*App) = .empty;

// The frame of the program's entry point lives until the program ends.
pub fn main() !void {
    var state: App = .{};
    app = &state;
    try apps.append(std.heap.page_allocator, &state);
    state.running = false;
}
