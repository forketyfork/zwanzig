const std = @import("std");
// zwanzig-disable: unused-decl

const MyPool = struct {
    fn acquire(_: *MyPool) i32 {
        return 1;
    }
};

const OtherPool = struct {
    fn acquire(_: *OtherPool) i32 {
        return 1;
    }
};

fn GenericPool(comptime T: type) type {
    return struct {
        fn acquire(_: *@This()) T {
            return 1;
        }
    };
}

const Context = struct {
    pool: *MyPool,
};

fn leakFromParameter(pool: *MyPool) void {
    const handle = pool.acquire();
    _ = handle;
}

fn leakFromPointerField(ctx: *Context) void {
    const handle = ctx.pool.acquire();
    _ = handle;
}

fn leakFromGenericType(pool: *GenericPool(i32)) void {
    const handle = pool.acquire();
    _ = handle;
}

fn otherTypeDoesNotMatch(pool: *OtherPool) void {
    const handle = pool.acquire();
    _ = handle;
}

// CONFIG: {"resource_models":[{"kind":"open","method_name":"acquire","receiver_type":"MyPool"},{"kind":"open","method_name":"acquire","receiver_type":"GenericPool"}]}
// EXPECT: line=29 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=34 rule=store-violations-engine severity=error message=resource leak
// EXPECT: line=39 rule=store-violations-engine severity=error message=resource leak
