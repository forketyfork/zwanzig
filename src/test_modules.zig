//! Single list of every module that contains `test` blocks. The test roots import it, and
//! `scripts/check-test-roots.sh` fails when a file with tests is missing here.

test {
    _ = @import("analysis/call_resolver.zig");
    _ = @import("analysis/type_exprs.zig");
    _ = @import("analyzer.zig");
    _ = @import("ast_walk.zig");
    _ = @import("build_metadata.zig");
    _ = @import("cache.zig");
    _ = @import("cached_artifacts.zig");
    _ = @import("cfg/builder.zig");
    _ = @import("cfg/dot.zig");
    _ = @import("cfg/graph.zig");
    _ = @import("checker.zig");
    _ = @import("checkers/divide_by_zero_engine.zig");
    _ = @import("checkers/empty_catch_engine.zig");
    _ = @import("checkers/engine_scan.zig");
    _ = @import("checkers/optional_unwrap/guards.zig");
    _ = @import("checkers/optional_unwrap_engine.zig");
    _ = @import("checkers/slice_bounds_engine.zig");
    _ = @import("checkers/stack_escape_engine.zig");
    _ = @import("checkers/store_violations_engine.zig");
    _ = @import("checkers/swallowed_error.zig");
    _ = @import("checkers/unreachable_code_checker.zig");
    _ = @import("cli/args.zig");
    _ = @import("cli/config_merge.zig");
    _ = @import("cli/run.zig");
    _ = @import("compat.zig");
    _ = @import("config.zig");
    _ = @import("diagnostic.zig");
    _ = @import("engine/analysis/engine.zig");
    _ = @import("engine/constraints.zig");
    _ = @import("engine/dot.zig");
    _ = @import("engine/env.zig");
    _ = @import("engine/graph.zig");
    _ = @import("engine/state.zig");
    _ = @import("engine/store.zig");
    _ = @import("engine/summary.zig");
    _ = @import("engine/value.zig");
    _ = @import("engine/var_resolver.zig");
    _ = @import("file_discovery.zig");
    _ = @import("formatters/console.zig");
    _ = @import("formatters/sarif.zig");
    _ = @import("ir.zig");
    _ = @import("parse_failure.zig");
    _ = @import("project_unused_decl.zig");
    _ = @import("rules/identifier_style.zig");
    _ = @import("rules/return_local_pointer.zig");
    _ = @import("rules/sentinel_alloc.zig");
    _ = @import("rules/shadowed_variable.zig");
    _ = @import("source.zig");
    _ = @import("suppression.zig");
    _ = @import("type_context.zig");
    _ = @import("types/type_info.zig");
    _ = @import("types/decl_index.zig");
    _ = @import("zig_version_check.zig");
}
