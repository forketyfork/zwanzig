// Container-level declarations whose initializers lead back to each other. Zig rejects the
// dependency loop only when the declarations are used, so the file still parses; resolving the
// type of `pool` must stop instead of recursing forever.

const pool = shared_pool;
const shared_pool = pool;

fn useIt() !void {
    const node = try pool.create(u8);
    _ = node;
}

// EXPECT: none
