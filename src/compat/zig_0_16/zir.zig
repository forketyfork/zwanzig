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

/// Appends the backing/tag type body and every field body of a `struct_decl`,
/// `union_decl` or `enum_decl`. Other extended instructions have no bodies.
/// AstGen roots all of them at the container's own node.
pub fn appendTypeDeclBodies(
    allocator: std.mem.Allocator,
    zir: std.zig.Zir,
    type_inst: std.zig.Zir.Inst.Index,
    bodies: *std.ArrayList(TypeDeclBody),
) !void {
    const extended = zir.instructions.items(.data)[@intFromEnum(type_inst)].extended;
    switch (extended.opcode) {
        .struct_decl => {
            const decl = zir.getStructDecl(type_inst);
            if (decl.backing_int_type_body) |body| try bodies.append(allocator, .{ .baseline = decl.src_node, .body = body });
            var fields = decl.iterateFields();
            while (fields.next()) |field| {
                for ([_]?[]const std.zig.Zir.Inst.Index{ field.type_body, field.align_body, field.default_body }) |maybe_body| {
                    if (maybe_body) |body| try bodies.append(allocator, .{ .baseline = decl.src_node, .body = body });
                }
            }
        },
        .union_decl => {
            const decl = zir.getUnionDecl(type_inst);
            if (decl.arg_type_body) |body| try bodies.append(allocator, .{ .baseline = decl.src_node, .body = body });
            var fields = decl.iterateFields();
            while (fields.next()) |field| {
                for ([_]?[]const std.zig.Zir.Inst.Index{ field.type_body, field.align_body, field.value_body }) |maybe_body| {
                    if (maybe_body) |body| try bodies.append(allocator, .{ .baseline = decl.src_node, .body = body });
                }
            }
        },
        .enum_decl => {
            const decl = zir.getEnumDecl(type_inst);
            if (decl.tag_type_body) |body| try bodies.append(allocator, .{ .baseline = decl.src_node, .body = body });
            var fields = decl.iterateFields();
            while (fields.next()) |field| {
                if (field.value_body) |body| try bodies.append(allocator, .{ .baseline = decl.src_node, .body = body });
            }
        },
        else => {},
    }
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
    for (zir.typeDecls(type_inst)) |decl_inst| {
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
    const switch_block = zir.getSwitchBlock(switch_inst);

    if (switch_block.non_err_case) |case| {
        try bodies.append(allocator, case.body);
    }
    if (switch_block.else_case) |case| {
        try bodies.append(allocator, case.body);
    }

    var extra_index = switch_block.end;
    var cases = switch_block.iterateCases();
    while (cases.next()) |case| {
        const prong_body = zir.bodySlice(extra_index, case.prong_info.body_len);
        extra_index += prong_body.len;
        try bodies.append(allocator, prong_body);

        for (case.item_infos) |item| {
            switch (item.unwrap()) {
                .body_len => |body_len| {
                    const body = zir.bodySlice(extra_index, body_len);
                    extra_index += body.len;
                    try bodies.append(allocator, body);
                },
                else => {},
            }
        }
        for (case.range_infos) |range| {
            for (range) |item| {
                switch (item.unwrap()) {
                    .body_len => |body_len| {
                        const body = zir.bodySlice(extra_index, body_len);
                        extra_index += body.len;
                        try bodies.append(allocator, body);
                    },
                    else => {},
                }
            }
        }
    }
}
