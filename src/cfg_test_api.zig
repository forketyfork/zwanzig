//! The root module of the test programs in `test/cfg_oracle`. It gives them the graph builder,
//! which is not a part of the public library (`lib.zig`).

pub const cfg = @import("cfg.zig");
pub const ids = @import("ids.zig");
pub const compat = @import("compat.zig");
pub const Source = @import("source.zig").Source;
