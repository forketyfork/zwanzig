const std = @import("std");
const Diagnostic = @import("../diagnostic.zig").Diagnostic;
const Rule = @import("../rule.zig").Rule;
const RuleError = @import("../rule.zig").RuleError;
const Source = @import("../source.zig").Source;
const DeclId = @import("../bindings.zig").DeclId;

/// Rule that detects unused function parameters.
///
/// Parameters prefixed with '_' are ignored (explicitly unused).
/// A use is any identifier that refers to the parameter: in the body, in the type of a later
/// parameter, in the return type, or in a function or container nested in the body.
pub const UnusedParameterRule = struct {
    pub const rule: Rule = .{
        .name = "unused-parameter",
        .default_severity = .warning,
        .checkFn = check,
    };

    fn check(
        src: *Source,
        allocator: std.mem.Allocator,
        diagnostics: *std.ArrayList(Diagnostic),
    ) RuleError!void {
        const tree = try src.ast();
        const bindings = try src.bindings();
        const tags = tree.nodes.items(.tag);

        var index: u32 = 0;
        while (index < bindings.declCount()) : (index += 1) {
            const id: DeclId = @enumFromInt(index);
            const decl = bindings.decl(id);
            // A function type and a prototype without a body have nothing that could use a parameter.
            if (decl.kind != .param or tags[decl.node] != .fn_decl) continue;
            if (bindings.useCount(id) != 0) continue;

            const name = tree.tokenSlice(decl.name_token);
            if (shouldSkipName(name)) continue;

            const loc = try src.tokenLocation(decl.name_token);
            const message = try std.fmt.allocPrint(allocator, "Unused parameter '{s}'", .{name});
            defer allocator.free(message);

            const diag = try Diagnostic.initAtLocation(
                allocator,
                src.getFilePath(),
                rule.name,
                .warning,
                message,
                loc.line,
                loc.column,
            );
            try diagnostics.append(allocator, diag);
        }
    }

    fn shouldSkipName(name: []const u8) bool {
        if (name.len == 0) return true;
        if (name[0] == '_') return true;
        return false;
    }
};
