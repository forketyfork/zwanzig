const std = @import("std");

pub const AstNodeId = enum(u32) { _ };
pub const CfgNodeId = enum(u32) { _ };
/// A variable, or a part of one, in the state of the engine. The range of the value tells what the
/// id was made from, so that one kind is never taken for another: the name token of a declaration
/// (`varId`), an expression without a declaration (`nodeVarId`), the rounds of a loop (`roundVarId`),
/// or a hash that stands for a field, an element or a pointee (`partVarId`). Only the first has a place in the source: `varToken`.
pub const VarId = enum(u32) { _ };

const node_var_start: u32 = 1 << 30;
const round_var_start: u32 = node_var_start + (1 << 29);
const part_var_start: u32 = 1 << 31;

pub fn astId(value: u32) AstNodeId {
    return @enumFromInt(value);
}

pub fn cfgId(value: u32) CfgNodeId {
    return @enumFromInt(value);
}

pub fn varId(name_token: u32) VarId {
    std.debug.assert(name_token < node_var_start);
    return @enumFromInt(name_token);
}

pub fn nodeVarId(node: u32) VarId {
    std.debug.assert(node < round_var_start - node_var_start);
    return @enumFromInt(node_var_start + node);
}

pub fn roundVarId(loop_node: u32) VarId {
    std.debug.assert(loop_node < part_var_start - round_var_start);
    return @enumFromInt(round_var_start + loop_node);
}

pub fn isRoundVar(id: VarId) bool {
    const value = @intFromEnum(id);
    return round_var_start <= value and value < part_var_start;
}

pub fn partVarId(hash: u32) VarId {
    return @enumFromInt(part_var_start | hash);
}

pub fn astIndex(id: AstNodeId) u32 {
    return @intFromEnum(id);
}

pub fn cfgIndex(id: CfgNodeId) u32 {
    return @intFromEnum(id);
}

/// The value of the id, for hashing and ordering. It is no index of a token or a node.
pub fn varIndex(id: VarId) u32 {
    return @intFromEnum(id);
}

/// The name token of the declaration that the id was made from, or null for any other id.
pub fn varToken(id: VarId) ?u32 {
    const value = @intFromEnum(id);
    return if (value < node_var_start) value else null;
}

test "only the id of a declaration has a token" {
    try std.testing.expectEqual(7, varToken(varId(7)));
    try std.testing.expectEqual(null, varToken(nodeVarId(7)));
    try std.testing.expectEqual(null, varToken(partVarId(7)));
    try std.testing.expect(varId(7) != nodeVarId(7));
    try std.testing.expect(nodeVarId(7) != partVarId(7));
    try std.testing.expectEqual(null, varToken(roundVarId(7)));
    for ([_]VarId{ varId(7), nodeVarId(7), partVarId(7) }) |other| try std.testing.expect(!isRoundVar(other));
    try std.testing.expect(isRoundVar(roundVarId(7)));
}
