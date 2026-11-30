#!/usr/bin/env bash
# Fails when a source file with `test` blocks is not listed in src/test_modules.zig.
# Zig compiles the tests of a file only if the test root reaches the file through an
# `@import`, so a file missing from the list silently never runs under `zig build test`.
set -euo pipefail

if [ "$#" -ne 0 ]; then
    echo "Usage: $0" >&2
    exit 2
fi

list="src/test_modules.zig"
roots=(src/main.zig src/main_0_16.zig)

for root in "${roots[@]}"; do
    if ! grep -qE '^[[:space:]]*_ = @import\("test_modules\.zig"\);' "$root"; then
        echo "$root does not import test_modules.zig" >&2
        exit 1
    fi
done

status=0
while IFS= read -r file; do
    case "$file" in
        src/main.zig | src/main_0_16.zig | "$list") continue ;;
    esac
    if ! grep -qE '^[[:space:]]*test[[:space:]]+["{@A-Za-z_]' "$file"; then
        continue
    fi
    relative="${file#src/}"
    pattern="^[[:space:]]*_ = @import\\(\"${relative//./\\.}\"\\);"
    if ! grep -qE "$pattern" "$list"; then
        echo "$file has test blocks but is not imported by $list" >&2
        status=1
    fi
done < <(find src -name '*.zig' | sort)

exit "$status"
