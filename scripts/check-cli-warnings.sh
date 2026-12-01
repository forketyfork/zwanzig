#!/usr/bin/env bash
# Runs the built zwanzig on a project that is written for another Zig release and
# contains a file that does not parse, with stderr redirected to a file. Checks that
# the frontend-mismatch warning and the list of unparsed files reach the file, and that
# a clean result does not claim that the unparsed file has no issues.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
(cd "$repo_root" && zig build)
zwanzig="$repo_root/zig-out/bin/zwanzig"

embedded="$(zig version)"
case "$embedded" in
    0.15.*) declared="0.16.0" ;;
    *) declared="0.15.2" ;;
esac

work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT

cat > "$work_dir/build.zig.zon" <<ZON
.{
    .name = .demo,
    .version = "0.0.1",
    .minimum_zig_version = "$declared",
    .paths = .{""},
}
ZON
printf 'pub fn main() void {}\n' > "$work_dir/ok.zig"
printf 'const x = ;\n' > "$work_dir/broken.zig"

status=0
"$zwanzig" "$work_dir" > "$work_dir/stdout.txt" 2> "$work_dir/stderr.txt" || status=$?

fail() {
    echo "check-cli-warnings: $1" >&2
    echo "--- stdout" >&2
    cat "$work_dir/stdout.txt" >&2
    echo "--- stderr" >&2
    cat "$work_dir/stderr.txt" >&2
    exit 1
}

expect_in() {
    grep -qF -- "$2" "$1" || fail "expected '$2' in $(basename "$1")"
}

[ "$status" -eq 0 ] || fail "expected exit status 0, got $status"
expect_in "$work_dir/stderr.txt" "minimum_zig_version $declared"
expect_in "$work_dir/stderr.txt" "embeds the Zig $embedded frontend"
expect_in "$work_dir/stderr.txt" "zig-$declared"
expect_in "$work_dir/stderr.txt" "1 file(s) do not parse; rules that need the syntax tree skipped them"
expect_in "$work_dir/stderr.txt" "broken.zig:1:11: expected expression"
expect_in "$work_dir/stdout.txt" "No issues found in the files that parse."
echo "CLI warnings reach a redirected stderr."
