// CONFIG: {"escape_models":[{"method_name":"publish","receiver_type":"Sink","param_indices":[0],"captures_into":"global"},{"method_name":"send","receiver_type":"Sink","param_indices":[0],"captures_into":"thread"},{"method_name":"view","receiver_type":"Sink","param_indices":[0],"captures_into":"return"},{"method_name":"append","receiver_type":"std.ArrayList","param_indices":[1],"captures_into":"global"},{"method_name":"emit","receiver_type":"SelfTyped","param_indices":[0],"captures_into":"global"}]}
// EXPECT: line=58 rule=stack-escape-engine severity=error message=Stack-backed value escapes via global
// EXPECT: line=27 rule=stack-escape-engine severity=error message=Stack-backed value escapes via global
// EXPECT: line=33 rule=stack-escape-engine severity=error message=Stack-backed value escapes via global
// EXPECT: line=34 rule=stack-escape-engine severity=error message=Stack-backed value escapes via global
// EXPECT: line=39 rule=stack-escape-engine severity=error message=Stack-backed value escapes via thread
// EXPECT: line=44 rule=stack-escape-engine severity=error message=Stack-backed value escapes via return value
// EXPECT: line=50 rule=stack-escape-engine severity=error message=Stack-backed value escapes via global
// zwanzig-disable: unused-decl
const std = @import("std");

const Sink = struct {
    fn publish(_: *Sink, _: *u32) void {}
    fn send(_: *Sink, _: *u32) void {}
    extern fn view(_: *Sink, _: *u32) *u32;
};

const Other = struct {
    fn publish(_: *Other, _: *u32) void {}
    extern fn view(_: *Other, _: *u32) *u32;
};

const Owner = struct { sink: Sink, sink_ptr: *Sink };

fn publishThroughParameter(sink: *Sink) void {
    var x: u32 = 1;
    sink.publish(&x);
}

fn publishThroughFields(owner: *Owner) void {
    var x: u32 = 1;
    var y: u32 = 2;
    owner.sink.publish(&x);
    owner.sink_ptr.publish(&y);
}

fn sendThroughParameter(sink: *Sink) void {
    var x: u32 = 1;
    sink.send(&x);
}

fn viewThroughParameter(sink: *Sink) *u32 {
    var x: u32 = 1;
    return sink.view(&x);
}

fn appendToGenericType(gpa: std.mem.Allocator) !void {
    var list: std.ArrayList(*u32) = .empty;
    var x: u32 = 1;
    try list.append(gpa, &x);
}

const SelfTyped = struct {
    const Self = @This();
    fn emit(_: *Self, _: *u32) void {}
    fn emitThroughSelf(self: *Self) void {
        var x: u32 = 1;
        self.emit(&x);
    }
};

fn otherTypeDoesNotMatch(other: *Other) *u32 {
    var x: u32 = 1;
    other.publish(&x);
    return other.view(&x);
}
