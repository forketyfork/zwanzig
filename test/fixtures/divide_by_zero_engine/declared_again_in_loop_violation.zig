// Each iteration declares new variables, so the checks of the last iteration say nothing about them.
// Widening joins the iterations, and the checks go with that.
// CONFIG: {"use_widening": false}
// EXPECT: line=18 rule=divide-by-zero-engine severity=error message=division by zero
// EXPECT: line=33 rule=divide-by-zero-engine severity=error message=division by zero
const Item = struct { value: ?u8 };

extern fn next() ?u8;
extern fn nextItem() Item;

pub fn variable(d: u8) u8 {
    var is_second = false;
    while (true) {
        const value = next();
        if (is_second) {
            if (value != null) return 0;
            const zero: u8 = 0;
            return d / zero;
        }
        if (value == null) return 0;
        is_second = true;
    }
}

pub fn field(d: u8) u8 {
    var is_second = false;
    while (true) {
        const item = nextItem();
        if (is_second) {
            if (item.value != null) return 0;
            const zero: u8 = 0;
            // The check of the first iteration was about another item.
            return d / zero;
        }
        if (item.value == null) return 0;
        is_second = true;
    }
}
