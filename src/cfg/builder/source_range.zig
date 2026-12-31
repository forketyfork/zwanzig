const Source = @import("../../source.zig").Source;
const graph = @import("../graph.zig");

const SourceRange = graph.SourceRange;
const Location = graph.Location;

pub fn getSourceRange(source: *Source, ast_node: u32) !SourceRange {
    const tree = try source.ast();
    const main_tokens = tree.nodes.items(.main_token);

    if (ast_node >= main_tokens.len) {
        return SourceRange.fromSingleLocation(Location.init(1, 1));
    }

    const main_token = main_tokens[ast_node];
    if (main_token >= tree.tokens.len) {
        return SourceRange.fromSingleLocation(Location.init(1, 1));
    }

    return source.tokenRange(main_token);
}
