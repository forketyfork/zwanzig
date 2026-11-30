const std = @import("std");

// Only the adapter matching the compiler frontend is selected by compat.zig.
// zwanzig-disable: unused-decl

pub const DeferBody = struct {
    index: u32,
    body: []const std.zig.Zir.Inst.Index,
};

/// One body of a container type declaration, with the node its instructions'
/// `src_node` offsets are relative to.
pub const TypeDeclBody = struct {
    baseline: std.zig.Ast.Node.Index,
    body: []const std.zig.Zir.Inst.Index,
};

/// Appends the backing integer type body and every field body of a
/// `struct_decl`, and the single body of a `union_decl` or `enum_decl`, which
/// holds all of their field expressions. Other extended instructions have no
/// bodies. AstGen roots all of them at the container's own node. Zig 0.15 has
/// no unwrapping helper, so this decodes the trailing data documented on
/// `Zir.Inst.StructDecl`, `Zir.Inst.UnionDecl` and `Zir.Inst.EnumDecl`.
pub fn appendTypeDeclBodies(
    allocator: std.mem.Allocator,
    zir: std.zig.Zir,
    type_inst: std.zig.Zir.Inst.Index,
    bodies: *std.ArrayList(TypeDeclBody),
) !void {
    const extended = zir.instructions.items(.data)[@intFromEnum(type_inst)].extended;
    switch (extended.opcode) {
        .struct_decl => try appendStructDeclBodies(allocator, zir, extended, bodies),
        .union_decl => {
            const small: std.zig.Zir.Inst.UnionDecl.Small = @bitCast(extended.small);
            const extra = zir.extraData(std.zig.Zir.Inst.UnionDecl, extended.operand);
            try appendUnionOrEnumDeclBody(allocator, zir, .{
                .src_node = extra.data.src_node,
                .extra_index = extra.end,
                .has_tag_type = small.has_tag_type,
                .has_captures_len = small.has_captures_len,
                .has_body_len = small.has_body_len,
                .has_fields_len = small.has_fields_len,
                .has_decls_len = small.has_decls_len,
            }, bodies);
        },
        .enum_decl => {
            const small: std.zig.Zir.Inst.EnumDecl.Small = @bitCast(extended.small);
            const extra = zir.extraData(std.zig.Zir.Inst.EnumDecl, extended.operand);
            try appendUnionOrEnumDeclBody(allocator, zir, .{
                .src_node = extra.data.src_node,
                .extra_index = extra.end,
                .has_tag_type = small.has_tag_type,
                .has_captures_len = small.has_captures_len,
                .has_body_len = small.has_body_len,
                .has_fields_len = small.has_fields_len,
                .has_decls_len = small.has_decls_len,
            }, bodies);
        },
        else => {},
    }
}

fn appendStructDeclBodies(
    allocator: std.mem.Allocator,
    zir: std.zig.Zir,
    extended: std.zig.Zir.Inst.Extended.InstData,
    bodies: *std.ArrayList(TypeDeclBody),
) !void {
    const small: std.zig.Zir.Inst.StructDecl.Small = @bitCast(extended.small);
    const extra = zir.extraData(std.zig.Zir.Inst.StructDecl, extended.operand);
    const baseline = extra.data.src_node;
    var extra_index: usize = extra.end;

    const captures_len = if (small.has_captures_len) trailingU32(zir, &extra_index) else 0;
    const fields_len = if (small.has_fields_len) trailingU32(zir, &extra_index) else 0;
    const decls_len = if (small.has_decls_len) trailingU32(zir, &extra_index) else 0;
    extra_index += captures_len * 2;

    if (small.has_backing_int) {
        const backing_int_body_len = trailingU32(zir, &extra_index);
        if (backing_int_body_len == 0) {
            extra_index += 1; // backing_int_ref
        } else {
            try bodies.append(allocator, .{ .baseline = baseline, .body = zir.bodySlice(extra_index, backing_int_body_len) });
            extra_index += backing_int_body_len;
        }
    }
    extra_index += decls_len;

    const fields_per_bag = 8;
    var bit_bag_index = extra_index;
    var field_index = extra_index + (fields_len + fields_per_bag - 1) / fields_per_bag;
    var bodies_index = field_index;
    var bit_bag: u32 = undefined;

    // Field headers precede all field bodies; first find where the bodies start.
    for (0..fields_len) |field_i| {
        if (field_i % fields_per_bag == 0) {
            bit_bag = zir.extra[bit_bag_index];
            bit_bag_index += 1;
        }
        const flags: u4 = @truncate(bit_bag);
        bit_bag >>= 4;
        bodies_index += 2 + @as(usize, @intFromBool(flags & 0b0001 != 0)) + @intFromBool(flags & 0b0010 != 0);
    }

    bit_bag_index = extra_index;
    for (0..fields_len) |field_i| {
        if (field_i % fields_per_bag == 0) {
            bit_bag = zir.extra[bit_bag_index];
            bit_bag_index += 1;
        }
        const flags: u4 = @truncate(bit_bag);
        bit_bag >>= 4;
        const has_align = flags & 0b0001 != 0;
        const has_default = flags & 0b0010 != 0;
        const has_type_body = flags & 0b1000 != 0;

        field_index += 1; // field_name
        const type_body_len = if (has_type_body) zir.extra[field_index] else 0;
        field_index += 1; // field_type or field_type_body_len
        const align_body_len = if (has_align) trailingU32(zir, &field_index) else 0;
        const default_body_len = if (has_default) trailingU32(zir, &field_index) else 0;

        for ([_]u32{ type_body_len, align_body_len, default_body_len }) |body_len| {
            if (body_len == 0) continue;
            try bodies.append(allocator, .{ .baseline = baseline, .body = zir.bodySlice(bodies_index, body_len) });
            bodies_index += body_len;
        }
    }
}

const UnionOrEnumDeclHeader = struct {
    src_node: std.zig.Ast.Node.Index,
    extra_index: usize,
    has_tag_type: bool,
    has_captures_len: bool,
    has_body_len: bool,
    has_fields_len: bool,
    has_decls_len: bool,
};

fn appendUnionOrEnumDeclBody(
    allocator: std.mem.Allocator,
    zir: std.zig.Zir,
    header: UnionOrEnumDeclHeader,
    bodies: *std.ArrayList(TypeDeclBody),
) !void {
    var extra_index = header.extra_index;
    extra_index += @intFromBool(header.has_tag_type); // tag_type
    const captures_len = if (header.has_captures_len) trailingU32(zir, &extra_index) else 0;
    const body_len = if (header.has_body_len) trailingU32(zir, &extra_index) else 0;
    extra_index += @intFromBool(header.has_fields_len); // fields_len
    const decls_len = if (header.has_decls_len) trailingU32(zir, &extra_index) else 0;
    extra_index += captures_len * 2 + decls_len;
    if (body_len == 0) return;
    try bodies.append(allocator, .{ .baseline = header.src_node, .body = zir.bodySlice(extra_index, body_len) });
}

fn trailingU32(zir: std.zig.Zir, extra_index: *usize) u32 {
    const value = zir.extra[extra_index.*];
    extra_index.* += 1;
    return value;
}

pub fn isCImportTag(tag: std.zig.Zir.Inst.Tag) bool {
    return tag == .c_import;
}

pub fn deferErrCodeBody(zir: std.zig.Zir, tag: std.zig.Zir.Inst.Tag, data: std.zig.Zir.Inst.Data) ?DeferBody {
    if (tag != .defer_err_code) return null;
    const inst_data = data.defer_err_code;
    const extra = zir.extraData(std.zig.Zir.Inst.DeferErrCode, inst_data.payload_index).data;
    return .{
        .index = extra.index,
        .body = zir.bodySlice(extra.index, extra.len),
    };
}

pub fn appendDecls(
    allocator: std.mem.Allocator,
    zir: std.zig.Zir,
    type_inst: std.zig.Zir.Inst.Index,
    declarations: *std.ArrayList(std.zig.Zir.Inst.Index),
) !void {
    var iterator = zir.declIterator(type_inst);
    while (iterator.next()) |decl_inst| {
        try declarations.append(allocator, decl_inst);
    }
}

pub fn appendNestedDecls(
    allocator: std.mem.Allocator,
    zir: std.zig.Zir,
    contents: *std.zig.Zir.DeclContents,
    decl_inst: std.zig.Zir.Inst.Index,
    declarations: *std.ArrayList(std.zig.Zir.Inst.Index),
) !void {
    try zir.findTrackable(allocator, contents, decl_inst);
    for (contents.explicit_types.items) |type_inst| {
        try appendDecls(allocator, zir, type_inst, declarations);
    }
}

pub fn appendSwitchBodies(
    allocator: std.mem.Allocator,
    zir: std.zig.Zir,
    switch_inst: std.zig.Zir.Inst.Index,
    bodies: *std.ArrayList([]const std.zig.Zir.Inst.Index),
) !void {
    const inst_data = zir.instructions.items(.data)[@intFromEnum(switch_inst)].pl_node;
    const tag = zir.instructions.items(.tag)[@intFromEnum(switch_inst)];
    switch (tag) {
        .switch_block, .switch_block_ref => try appendNormalSwitchBodies(allocator, zir, inst_data.payload_index, bodies),
        .switch_block_err_union => try appendErrUnionSwitchBodies(allocator, zir, inst_data.payload_index, bodies),
        else => unreachable,
    }
}

fn appendNormalSwitchBodies(
    allocator: std.mem.Allocator,
    zir: std.zig.Zir,
    payload_index: u32,
    bodies: *std.ArrayList([]const std.zig.Zir.Inst.Index),
) !void {
    const extra = zir.extraData(std.zig.Zir.Inst.SwitchBlock, payload_index);
    var extra_index: usize = extra.end;
    const multi_cases_len = if (extra.data.bits.has_multi_cases) blk: {
        const len = zir.extra[extra_index];
        extra_index += 1;
        break :blk len;
    } else 0;

    if (extra.data.bits.any_has_tag_capture) extra_index += 1;
    if (extra.data.bits.special_prongs != .none) {
        if (extra.data.bits.special_prongs.hasElse()) {
            const prong_info: std.zig.Zir.Inst.SwitchBlock.ProngInfo = @bitCast(zir.extra[extra_index]);
            extra_index += 1;
            const body = zir.bodySlice(extra_index, prong_info.body_len);
            extra_index += body.len;
            try bodies.append(allocator, body);
        }
        if (extra.data.bits.special_prongs.hasUnder()) {
            var trailing_items_len: u32 = 0;
            if (extra.data.bits.special_prongs.hasOneAdditionalItem()) {
                extra_index += 1;
            } else if (extra.data.bits.special_prongs.hasManyAdditionalItems()) {
                const items_len = zir.extra[extra_index];
                extra_index += 1;
                const ranges_len = zir.extra[extra_index];
                extra_index += 1;
                trailing_items_len = items_len + ranges_len * 2;
            }
            const prong_info: std.zig.Zir.Inst.SwitchBlock.ProngInfo = @bitCast(zir.extra[extra_index]);
            extra_index += 1 + trailing_items_len;
            const body = zir.bodySlice(extra_index, prong_info.body_len);
            extra_index += body.len;
            try bodies.append(allocator, body);
        }
    }

    for (0..extra.data.bits.scalar_cases_len) |_| {
        extra_index += 1;
        const prong_info: std.zig.Zir.Inst.SwitchBlock.ProngInfo = @bitCast(zir.extra[extra_index]);
        extra_index += 1;
        const body = zir.bodySlice(extra_index, prong_info.body_len);
        extra_index += body.len;
        try bodies.append(allocator, body);
    }

    for (0..multi_cases_len) |_| {
        const items_len = zir.extra[extra_index];
        extra_index += 1;
        const ranges_len = zir.extra[extra_index];
        extra_index += 1;
        const prong_info: std.zig.Zir.Inst.SwitchBlock.ProngInfo = @bitCast(zir.extra[extra_index]);
        extra_index += 1 + items_len + ranges_len * 2;
        const body = zir.bodySlice(extra_index, prong_info.body_len);
        extra_index += body.len;
        try bodies.append(allocator, body);
    }
}

fn appendErrUnionSwitchBodies(
    allocator: std.mem.Allocator,
    zir: std.zig.Zir,
    payload_index: u32,
    bodies: *std.ArrayList([]const std.zig.Zir.Inst.Index),
) !void {
    const extra = zir.extraData(std.zig.Zir.Inst.SwitchBlockErrUnion, payload_index);
    var extra_index: usize = extra.end;
    const multi_cases_len = if (extra.data.bits.has_multi_cases) blk: {
        const len = zir.extra[extra_index];
        extra_index += 1;
        break :blk len;
    } else 0;

    if (extra.data.bits.any_uses_err_capture) extra_index += 1;
    const non_err_info: std.zig.Zir.Inst.SwitchBlock.ProngInfo = @bitCast(zir.extra[extra_index]);
    extra_index += 1;
    const non_err_body = zir.bodySlice(extra_index, non_err_info.body_len);
    extra_index += non_err_body.len;
    try bodies.append(allocator, non_err_body);

    if (extra.data.bits.has_else) {
        const else_info: std.zig.Zir.Inst.SwitchBlock.ProngInfo = @bitCast(zir.extra[extra_index]);
        extra_index += 1;
        const else_body = zir.bodySlice(extra_index, else_info.body_len);
        extra_index += else_body.len;
        try bodies.append(allocator, else_body);
    }

    for (0..extra.data.bits.scalar_cases_len) |_| {
        extra_index += 1;
        const prong_info: std.zig.Zir.Inst.SwitchBlock.ProngInfo = @bitCast(zir.extra[extra_index]);
        extra_index += 1;
        const body = zir.bodySlice(extra_index, prong_info.body_len);
        extra_index += body.len;
        try bodies.append(allocator, body);
    }

    for (0..multi_cases_len) |_| {
        const items_len = zir.extra[extra_index];
        extra_index += 1;
        const ranges_len = zir.extra[extra_index];
        extra_index += 1;
        const prong_info: std.zig.Zir.Inst.SwitchBlock.ProngInfo = @bitCast(zir.extra[extra_index]);
        extra_index += 1 + items_len + ranges_len * 2;
        const body = zir.bodySlice(extra_index, prong_info.body_len);
        extra_index += body.len;
        try bodies.append(allocator, body);
    }
}
