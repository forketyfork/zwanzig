#!/usr/bin/env bash
# Rejects direct use of std APIs that differ between the supported Zig frontends
# (0.15.2, 0.16.0, 0.17.1). Such code compiles with the local toolchain and only
# fails in CI on another version; src/compat.zig wraps each of these APIs.
set -euo pipefail

cd "$(dirname "$0")/.."

# pattern|replacement, in src/compat.zig or an API that all the frontends have
checks=(
    'Ast\.parse\(|compat.parseAst'
    '\.array_mult\b|compat.isArrayMultTag'
    'std\.meta\.fields\b|std.meta.fieldNames'
    '^[^\\]*\.dupe[SZ][a-z]*\(|allocSentinel and @memcpy'
)

status=0
for check in "${checks[@]}"; do
    pattern="${check%%|*}"
    replacement="${check#*|}"
    found=0
    matches=$(grep -rnE --include='*.zig' "$pattern" src test --exclude=compat.zig --exclude-dir=compat --exclude-dir=fixtures) || found=$?
    case "$found" in
        0)
            echo "Use $replacement instead of a version-specific std API:" >&2
            echo "$matches" >&2
            status=1
            ;;
        1) ;;
        *)
            echo "cannot search for the pattern '$pattern'" >&2
            exit "$found"
            ;;
    esac
done
exit "$status"
