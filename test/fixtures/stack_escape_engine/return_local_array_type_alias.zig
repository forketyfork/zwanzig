// EXPECT: line=7 rule=stack-escape-engine severity=error
const Buffer = [4]u8;
const Bytes = []const u8;

fn bad() Bytes {
    var buf: Buffer = undefined;
    return buf[0..];
}

fn good(buf: *Buffer) Bytes {
    return buf[0..];
}
