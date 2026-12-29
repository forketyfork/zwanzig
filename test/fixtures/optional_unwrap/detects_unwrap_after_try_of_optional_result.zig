// `try` and a `catch` that never yields a value only remove the error. When the file declares the
// called function with an optional under the error union, the assigned value can still be null.
// EXPECT: line=33 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=39 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=45 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=51 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=58 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=64 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=71 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=79 rule=optional-unwrap message=forced optional unwrap
// EXPECT: line=84 rule=optional-unwrap message=forced optional unwrap
const Error = error{Failed};

fn find() !?u8 {
    return null;
}

fn findWithErrorSet() Error!?u8 {
    return null;
}

const Store = struct {
    cached: ?u8 = null,

    fn lookup(self: *Store) !?u8 {
        return self.cached;
    }
};

fn assignedWithTry() !u8 {
    var x: ?u8 = 1;
    x = try find();
    return x.?;
}

fn assignedWithTryOfNamedErrorSet() !u8 {
    var x: ?u8 = 1;
    x = try findWithErrorSet();
    return x.?;
}

fn assignedWithTryInParentheses() !u8 {
    var x: ?u8 = 1;
    x = (try find());
    return x.?;
}

fn assignedWithCatchThatReturns() u8 {
    var x: ?u8 = 1;
    x = find() catch return 0;
    return x.?;
}

fn assignedFromConstInitializedWithTry() !u8 {
    var x: ?u8 = 1;
    const found = try find();
    x = found;
    return x.?;
}

fn assignedWithTryOfMethod(store: *Store) !u8 {
    var x: ?u8 = 1;
    x = try store.lookup();
    return x.?;
}

fn assignedAfterNullCheck(p: ?u8) !u8 {
    var x = p;
    if (x == null) return 0;
    x = try find();
    return x.?;
}

fn lazyInit(p: ?u8) !u8 {
    var x = p;
    if (x == null) {
        x = try find();
    }
    return x.?;
}

fn fieldAssignedWithTry(store: *Store) !u8 {
    store.cached = try find();
    return store.cached.?;
}
