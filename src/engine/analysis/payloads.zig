const ids = @import("../../ids.zig");
const Cfg = @import("../../cfg.zig").Cfg;
const CfgNode = @import("../../cfg.zig").CfgNode;
const CfgEdge = @import("../../cfg.zig").CfgEdge;
const ProgramState = @import("../state.zig").ProgramState;

pub fn mixin(comptime _Engine: type) type {
    return struct {
        /// The variable that a capture declares, given the first token after the `|`: the name, or the
        /// `*` before it for a capture by pointer.
        pub fn payloadVar(self: *_Engine, payload_token: u32) ids.VarId {
            const src = self.source orelse return ids.varId(payload_token);
            const tree = src.ast() catch return ids.varId(payload_token);
            return ids.varId(if (tree.tokenTag(payload_token) == .asterisk) payload_token + 1 else payload_token);
        }

        pub fn bindPayloadAlias(self: *_Engine, state: *ProgramState, payload_token: u32, expr_node: u32, current_cfg: *const Cfg) !void {
            const var_id = payloadVar(self, payload_token);
            try _Engine.regions.rebind(self, state, var_id, current_cfg);
            try state.dropConstraintsOn(var_id);
            try state.setVar(var_id, .unknown);
            if (_Engine.var_resolution.resolveResourceVar(self, expr_node, current_cfg)) |alias_target| {
                if (alias_target != var_id) {
                    try state.trackAlias(var_id, alias_target);
                }
            }
        }

        pub fn bindPayloadUnknown(self: *_Engine, state: *ProgramState, payload_token: u32, current_cfg: *const Cfg) !void {
            const var_id = payloadVar(self, payload_token);
            try _Engine.regions.rebind(self, state, var_id, current_cfg);
            try state.dropConstraintsOn(var_id);
            try state.setVar(var_id, .unknown);
        }

        pub fn bindForPayloads(self: *_Engine, state: *ProgramState, payload_token: u32, current_cfg: *const Cfg) !void {
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            const token_tags = tree.tokens.items(.tag);

            var idx = payload_token;
            if (idx < token_tags.len and token_tags[idx] == .pipe) {
                idx += 1;
            }

            while (idx < token_tags.len) : (idx += 1) {
                const tag = token_tags[idx];
                if (tag == .pipe) break;
                if (tag == .asterisk) {
                    idx += 1;
                    if (idx < token_tags.len and token_tags[idx] == .identifier) {
                        try bindPayloadUnknown(self, state, idx, current_cfg);
                    }
                } else if (tag == .identifier) {
                    try bindPayloadUnknown(self, state, idx, current_cfg);
                }
            }
        }

        pub fn applyPayloadBindings(self: *_Engine, cfg_node: *const CfgNode, edge: CfgEdge, state: *ProgramState, current_cfg: *const Cfg) !void {
            const ast_node = cfg_node.ir_node.ast_node orelse return;
            const src = self.source orelse return;
            const tree = src.ast() catch return;
            const tags = tree.nodes.items(.tag);

            if (ast_node >= tags.len) return;

            switch (tags[ast_node]) {
                .@"if", .if_simple => {
                    const full_if = tree.fullIf(@enumFromInt(ast_node)) orelse return;
                    if (edge.kind == .branch_true) {
                        if (full_if.payload_token) |tok| {
                            try bindPayloadAlias(self, state, tok, @intFromEnum(full_if.ast.cond_expr), current_cfg);
                        }
                    } else if (edge.kind == .branch_false) {
                        if (full_if.error_token) |tok| {
                            try bindPayloadUnknown(self, state, tok, current_cfg);
                        }
                    }
                },
                .@"while", .while_simple, .while_cont => {
                    const full_while = tree.fullWhile(@enumFromInt(ast_node)) orelse return;
                    if (edge.kind == .branch_true) {
                        if (full_while.payload_token) |tok| {
                            try bindPayloadAlias(self, state, tok, @intFromEnum(full_while.ast.cond_expr), current_cfg);
                        }
                    }
                },
                .@"switch", .switch_comma => {
                    const case = tree.fullSwitchCase(@enumFromInt(edge.prong orelse return)) orelse return;
                    if (case.payload_token) |tok| try bindForPayloads(self, state, tok, current_cfg);
                },
                .@"for", .for_simple => {
                    if (edge.kind != .branch_true) return;
                    const full_for = tree.fullFor(@enumFromInt(ast_node)) orelse return;
                    try bindForPayloads(self, state, full_for.payload_token, current_cfg);
                },
                else => {},
            }
        }
    };
}
