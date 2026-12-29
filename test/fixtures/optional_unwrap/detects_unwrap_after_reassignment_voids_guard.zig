// Every kind of guard is void when the optional is assigned again between the guard and the unwrap.
// EXPECT: line=24 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=30 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=40 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=54 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=63 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=69 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=76 rule=optional-unwrap message=forced optional unwrap
const std = @import("std");

fn next() ?u8 {
    return null;
}

const Box = struct {
    value: ?u8 = null,
    texture: ?u8 = null,

    pub fn lazyInit(self: *Box) u8 {
        if (self.value == null) {
            self.value = 1;
        }
        self.value = next();
        return self.value.?;
    }

    pub fn methodCallWithCatch(self: *Box) u8 {
        self.ensureTexture() catch return 0;
        self.texture = null;
        return self.texture.?;
    }

    pub fn labeledBlockFlag(self: *Box) u8 {
        const present = blk: {
            _ = self.value orelse break :blk false;
            break :blk true;
        };
        self.value = null;
        if (present) {
            return self.value.?;
        }
        return 0;
    }

    fn ensureTexture(self: *Box) !void {
        self.texture = 1;
    }
};

fn rightOperand(p: ?u8) bool {
    var x = p;
    return x != null and blk: {
        x = next();
        break :blk x.? == 1;
    };
}

fn destructuring(p: ?u8) !u8 {
    var x = p;
    var y: u8 = 0;
    try std.testing.expect(x != null);
    x, y = .{ next(), 1 };
    return x.? + y;
}

fn element(items: *[2]?u8) !u8 {
    try std.testing.expect(items[0] != null);
    items[0] = null;
    return items[0].?;
}

fn returnAfterTheUnwrap(p: ?u8) u8 {
    var x = p;
    if (x != null) {
        x = next();
        const value = x.?;
        return value;
    }
    return 0;
}
