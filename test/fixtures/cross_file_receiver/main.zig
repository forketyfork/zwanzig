const library = @import("library.zig");

pub fn throughField(pool: *library.Pool(u8)) void {
    var x: u32 = 1;
    pool.sink.publish(&x);
}

pub fn throughMethodResult(pool: *library.Pool(u8)) void {
    var x: u32 = 1;
    pool.get().publish(&x);
}
