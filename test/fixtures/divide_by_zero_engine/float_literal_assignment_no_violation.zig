// A float literal with a fraction is not an integer value, also when the type is an alias.
// EXPECT: none
const Ratio = f64;

pub fn ok(total: Ratio) Ratio {
    var scale: Ratio = 1;
    scale = 0.5;
    return total / scale;
}
