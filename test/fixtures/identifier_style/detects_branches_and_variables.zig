// EXPECT: line=5 rule=identifier-style message=type 'addr_type' should use PascalCase
// EXPECT: line=18 rule=identifier-style message=variable 'splitRoot' should use snake_case
// EXPECT: line=19 rule=identifier-style message=variable 'sizeBytes' should use snake_case
pub fn StackMachine(comptime addr_size: u8) type {
    const addr_type = switch (addr_size) {
        2 => u16,
        4 => u32,
        else => @compileError("unsupported address size"),
    };
    return addr_type;
}

const windows = @import("windows");

const Tree = struct {
    const Self = @This();
    pub fn split(self: Self) !Self {
        var splitRoot = try self.split();
        var sizeBytes: windows.DWORD = self.len;
        _ = .{ &splitRoot, &sizeBytes };
        return self;
    }
    len: u32,
};
