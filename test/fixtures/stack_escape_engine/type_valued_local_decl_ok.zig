// `T.name`, where `T` holds a type, names a container-level declaration: its address is static.

const Guid = struct { a: u32 };

const Protocol = struct {
    pub const guid: Guid = .{ .a = 1 };
};

fn switchOnTypeInfo(comptime P: type) *const Guid {
    const Interface = switch (@typeInfo(P)) {
        .pointer => |pointer| pointer.child,
        else => @compileError("expected pointer"),
    };
    return &Interface.guid;
}

fn writtenToArrayElement(comptime P: type) [1]*const Guid {
    const Interface = switch (@typeInfo(P)) {
        .pointer => |pointer| pointer.child,
        else => @compileError("expected pointer"),
    };
    var out: [1]*const Guid = undefined;
    out[0] = &Interface.guid;
    return out;
}

fn typeInfoField(comptime P: type) *const Guid {
    const Interface = @typeInfo(P).pointer.child;
    return &Interface.guid;
}

fn ifOverTypes(comptime P: type, comptime wrap: bool) *const Guid {
    const Interface = if (wrap) Protocol else P;
    return &Interface.guid;
}

fn typeAnnotated(comptime P: type) *const Guid {
    const Interface: type = P;
    return &Interface.guid;
}

fn typeParameterWithoutComptime(P: type) *const Guid {
    return &P.guid;
}

fn aliasOfAlias(comptime P: type) *const Guid {
    const Inner = @typeInfo(P).pointer.child;
    const Interface = Inner;
    return &Interface.guid;
}

fn typeBuiltin(value: Protocol) *const Guid {
    const Interface = @TypeOf(value);
    return &Interface.guid;
}

const Root = struct {
    pub const guid: Guid = .{ .a = 2 };
};

const RootAlias = Root;

fn fileScopeAlias() *const Guid {
    const Interface = RootAlias;
    return &Interface.guid;
}

fn unwrappedReturnType() *const Guid {
    const Interface = @typeInfo(fn () Protocol).@"fn".return_type.?;
    return &Interface.guid;
}

// EXPECT: none
