#!/usr/bin/env bash
# Rejects direct use of std APIs that differ between the supported Zig frontends
# (0.15.2, 0.16.0, 0.17.1), and of syntax that one of them does not have. Such code
# compiles with the local toolchain and only fails in CI on another version;
# src/compat.zig wraps each of these APIs.
set -euo pipefail

cd "$(dirname "$0")/.."

# pattern|replacement, in src/compat.zig or an API that all the frontends have
checks=(
    'Ast\.parse\(|compat.parseAst'
    '\.array_mult\b|compat.isArrayMultTag'
    '\.asterisk_asterisk\b|compat.isDoubleAsteriskToken'
    'std\.meta\.fields\b|std.meta.fieldNames'
    '\.initEmpty\(\)|.init(.{})'
    '\.initFull\(\)|.initMany(std.enums.values(E))'
    '^[^\\]*\.dupe[SZ][a-z]*\(|allocSentinel and @memcpy'
    'Enum[SM][ea][tp]\([^()]*\)( = )?\.empty\b|.{} for an EnumSet or an EnumMap'
    'Enum[SM][ea][tp]\([^()]*\)( = )?\.initEmpty\b|.{} for an EnumSet or an EnumMap'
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

# Zig 0.17 has no `**` operator. `zig fmt` puts a space on both sides of it, which a pointer
# to a pointer (`**T`) does not have. Text in strings and comments does not count, and the
# fixtures are input for zwanzig, not code that is compiled.
files=()
while IFS= read -r file; do files+=("$file"); done < <(find src test -name '*.zig' -not -path 'test/fixtures/*')
if matches=$(awk '
    {
        line = $0
        if (line ~ /^[[:space:]]*\\\\/) next
        gsub(/"([^"\\]|\\.)*"/, "\"\"", line)
        sub(/\/\/.*/, "", line)
        if (line ~ /(^|[[:space:]])\*\*([[:space:]]|$)/) { print FILENAME ":" FNR ":" $0; found = 1 }
    }
    END { exit !found }
' "${files[@]}"); then
    echo "Use @splat, or a comptime loop with ++, instead of the ** operator, which Zig 0.17 does not have:" >&2
    echo "$matches" >&2
    status=1
fi
exit "$status"
