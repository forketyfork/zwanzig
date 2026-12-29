// CONFIG: {"escape_models":[{"method_name":"capture","receiver_type":"Sink","param_indices":[0],"captures_into":"receiver"}]}
// EXPECT: line=14 rule=stack-escape-engine severity=error message=Stack-backed value escapes via receiver
// EXPECT: line=19 rule=stack-escape-engine severity=error message=Stack-backed value escapes via receiver
// zwanzig-disable: unused-decl

const Sink = struct {
    fn capture(_: *Sink, _: []u8) void {}
};

const Owner = struct { sink: Sink };

fn storesStackSlice(sink: *Sink) void {
    var buffer = [_]u8{ 0, 1, 2, 3 };
    sink.capture(buffer[0..]);
}

fn storesStackSliceInField(owner: *Owner) void {
    var buffer = [_]u8{ 0, 1, 2, 3 };
    owner.sink.capture(buffer[0..]);
}
