// EXPECT: none
// Zig's style guide names type-valued things in TitleCase: functions that
// return `type`, parameters of type `type`, and constants holding a type.

pub fn Wrapper(comptime T: type) type {
    return struct { value: T };
}

pub fn Generic(T: type) type {
    return struct { value: T };
}

pub fn sizeOf(Protocol: type) usize {
    return @sizeOf(Protocol);
}

pub fn ChildOf(comptime P: type) type {
    const Interface = switch (@typeInfo(P)) {
        .pointer => |pointer| pointer.child,
        .optional => |*optional| optional.child,
        else => @compileError("expected pointer"),
    };
    return Interface;
}

pub fn ElemOf(comptime P: type) type {
    const Elem = if (@typeInfo(P) == .pointer) @typeInfo(P).pointer.child else P;
    return Elem;
}

pub fn FieldTypeOf(comptime S: type) type {
    const Field = @FieldType(S, "a");
    return Field;
}

pub fn ChildField(comptime P: type) type {
    const Child = @typeInfo(P).pointer.child;
    return Child;
}

pub fn FirstFieldType(comptime S: type) type {
    const First = @typeInfo(S).@"struct".fields[0].type;
    return First;
}

pub fn Tag(comptime U: type) type {
    const TagType = @typeInfo(U).@"union".tag_type.?;
    return TagType;
}

pub fn AnnotatedType(comptime flag: bool) type {
    const Chosen: type = if (flag) u8 else u16;
    return Chosen;
}

// A function returning a namespace may use the namespace's lowercase style.
pub fn scoped(comptime scope: @TypeOf(.enum_literal)) type {
    return struct {
        pub fn name() []const u8 {
            return @tagName(scope);
        }
    };
}

// The value of these initializers cannot be classified without resolving the
// referenced declaration, so a TitleCase name is accepted.
const Imported = @import("std");

pub fn sumFieldSizes(comptime S: type) usize {
    var total: usize = 0;
    inline for (@typeInfo(S).@"struct".fields) |field| {
        const FieldType = field.type;
        total += @sizeOf(FieldType);
    }
    return total;
}

pub fn Resolved(comptime S: type) type {
    const Result = blk: {
        break :blk S;
    };
    return Result;
}

pub fn CTypes() type {
    const fd_t: type = u32;
    return fd_t;
}

// Past a type-valued reflection field, member access is on that type.
const HasChildDecl = struct {
    pub const child = 1;
};

pub fn childDeclValue() comptime_int {
    const child = @typeInfo(*const HasChildDecl).pointer.child.child;
    return child;
}

// Nested returns that belong to inner functions do not affect the namespace check.
pub fn namespaceWithMethods(comptime T: type) type {
    return struct {
        pub fn zero() T {
            return 0;
        }
    };
}
