// EXPECT: line=10 rule=identifier-style message=constant 'max_limit' should use SCREAMING_SNAKE_CASE naming
// EXPECT: line=15 rule=identifier-style message=variable 'TCSA_NOW' should use camelCase naming
// EXPECT: line=21 rule=identifier-style message=type-returning function 'bad_alias' should use PascalCase naming
// CONFIG: {"rules": {"identifier-style": {"constants": ["SCREAMING_SNAKE_CASE"], "variables": ["camelCase"], "functions": ["snake_case"]}}}
// The options of one kind do not reach another kind (#362).
const ext = @import("ext");
const std = @import("std");

pub fn Demo() type {
    const max_limit = 10;
    _ = max_limit;
    // A namespace may always be snake_case or PascalCase.
    const posix = std.posix;
    // A `var` is not a constant, so it does not mirror an external name.
    comptime var TCSA_NOW = posix.TCSA_NOW;
    TCSA_NOW = TCSA_NOW;
    return List(u8);
}

fn List(comptime T: type) type {
    const bad_alias = List;
    _ = bad_alias;
    return struct { item: T };
}

pub fn scoped_log(comptime scope: u8) type {
    return struct {
        pub fn value_of() u8 {
            return scope;
        }
    };
}
