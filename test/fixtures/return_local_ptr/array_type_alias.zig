// EXPECT: line=7 rule=return-local-ptr severity=warning message=returning slice/pointer derived from local variable 'buf' - the local goes out of scope
const Buffer = [4]u8;
const Bytes = []const u8;

fn bad() Bytes {
    var buf: Buffer = undefined;
    return buf[0..];
}

fn good(buf: *Buffer) Bytes {
    return buf[0..];
}
