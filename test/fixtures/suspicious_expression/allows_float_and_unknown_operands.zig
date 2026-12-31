// EXPECT: none
const dep = @import("dep");
const Real = f64;

fn isNan(x: f32) bool {
    return x != x;
}

fn isNumber(x: Real) bool {
    return x == x;
}

fn generic(x: anytype) bool {
    return x != x;
}

fn vector(v: @Vector(4, f32)) bool {
    return @reduce(.Or, v != v);
}

// The declaration is not visible, so `value` may be a float.
fn unknown(d: dep.Data) bool {
    return d.value != d.value;
}

fn makeNan(x: f64) f64 {
    return (x - x) / (x - x);
}

fn doubled(x: u32) u32 {
    return x + x * x;
}
