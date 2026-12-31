#!/usr/bin/env bash
# Runs the built zwanzig on a project that is written for another Zig release and
# contains a file that does not parse, with stderr redirected to a file. Checks that
# the frontend-mismatch warning and the list of unparsed files reach the file, that a
# clean result does not claim that the unparsed file has no issues, that the run fails,
# and that the json, sarif and github outputs carry the parse failure. A project that parses
# completely must still exit with 0. A path that cannot be read must be named on every
# output and fail the run, while the other files are still analyzed. So must a file whose
# code nests too deeply, which would overflow the stack.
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

[ "$status" -eq 1 ] || fail "expected exit status 1 for a file that does not parse, got $status"
expect_in "$work_dir/stderr.txt" "minimum_zig_version $declared"
expect_in "$work_dir/stderr.txt" "embeds the Zig $embedded frontend"
expect_in "$work_dir/stderr.txt" "zig-$declared"
expect_in "$work_dir/stderr.txt" "error: 1 file(s) do not parse; rules that need the syntax tree skipped them"
expect_in "$work_dir/stderr.txt" "broken.zig:1:11: expected expression"
expect_in "$work_dir/stdout.txt" "No issues found in the files that parse."

json_status=0
"$zwanzig" --format json "$work_dir" > "$work_dir/stdout.json" 2> "$work_dir/stderr.json.txt" || json_status=$?
[ "$json_status" -eq 1 ] || fail "json: expected exit status 1, got $json_status"
expect_in "$work_dir/stdout.json" '"parse_failures": ['
expect_in "$work_dir/stdout.json" 'broken.zig'
expect_in "$work_dir/stdout.json" '"line": 1'

sarif_status=0
"$zwanzig" --format sarif "$work_dir" > "$work_dir/stdout.sarif" 2> "$work_dir/stderr.sarif.txt" || sarif_status=$?
[ "$sarif_status" -eq 1 ] || fail "sarif: expected exit status 1, got $sarif_status"
expect_in "$work_dir/stdout.sarif" '"executionSuccessful": false'
expect_in "$work_dir/stdout.sarif" '"toolExecutionNotifications"'
expect_in "$work_dir/stdout.sarif" 'broken.zig'

github_status=0
(cd "$work_dir" && "$zwanzig" --format github . > stdout.github 2> stderr.github.txt) || github_status=$?
[ "$github_status" -eq 1 ] || fail "github: expected exit status 1, got $github_status"
# A runner resolves relative paths against the repository, so the annotation needs the
# absolute path of a file that is named relative to the current directory.
expect_in "$work_dir/stdout.github" "::error file=$(cd "$work_dir" && pwd -P)/broken.zig,line=1,col=11,title=parse-error::"

rm "$work_dir/broken.zig"
clean_status=0
"$zwanzig" "$work_dir" > "$work_dir/stdout.txt" 2> "$work_dir/stderr.txt" || clean_status=$?
[ "$clean_status" -eq 0 ] || fail "expected exit status 0 when every file parses, got $clean_status"
expect_in "$work_dir/stdout.txt" "No issues found."

printf 'fn unused() void {}\n' > "$work_dir/finding.zig"
finding_status=0
(cd "$work_dir" && "$zwanzig" --format github finding.zig > stdout.github 2> stderr.github.txt) || finding_status=$?
[ "$finding_status" -eq 1 ] || fail "github: expected exit status 1 for a finding, got $finding_status"
expect_in "$work_dir/stdout.github" "::warning file=$(cd "$work_dir" && pwd -P)/finding.zig,line=1,col="
expect_in "$work_dir/stdout.github" "title=unused-decl::finding.zig:1:"
echo "CLI reports a file that does not parse on every output and fails the run."

printf '// TODO x\n' > "$work_dir/ok.zig"
for format in text json sarif github; do
    unread_status=0
    "$zwanzig" --format "$format" "$work_dir" "$work_dir/missing.zig" > "$work_dir/stdout.txt" 2> "$work_dir/stderr.txt" || unread_status=$?
    [ "$unread_status" -eq 1 ] || fail "$format: expected exit status 1 for a missing file, got $unread_status"
    expect_in "$work_dir/stderr.txt" "error: 1 path(s) cannot be read and are not analyzed:"
    expect_in "$work_dir/stderr.txt" "missing.zig: no such file or directory"
    expect_in "$work_dir/stdout.txt" "ok.zig"
    case "$format" in
        json) expect_in "$work_dir/stdout.txt" '"message": "no such file or directory"' ;;
        sarif) expect_in "$work_dir/stdout.txt" '"id": "read-error"' ;;
        github) expect_in "$work_dir/stdout.txt" "missing.zig,title=read-error::" ;;
    esac
done
unread_status=0
"$zwanzig" "$work_dir/missing.zig" > "$work_dir/stdout.txt" 2> "$work_dir/stderr.txt" || unread_status=$?
[ "$unread_status" -eq 1 ] || fail "expected exit status 1 when no path can be read, got $unread_status"
expect_in "$work_dir/stdout.txt" "No issues found in the files that could be read."
echo "CLI reports a path that cannot be read on every output and analyzes the others."

# The first file has a deep tree, and the second one would make the parser recurse.
{ printf 'pub const a = 1'; printf ' + 1%.0s' $(seq 20000); printf ';\n'; } > "$work_dir/chain.zig"
{ printf 'pub const b = '; printf '(%.0s' $(seq 100000); } > "$work_dir/nested.zig"
deep_status=0
"$zwanzig" "$work_dir" > "$work_dir/stdout.txt" 2> "$work_dir/stderr.txt" || deep_status=$?
[ "$deep_status" -eq 1 ] || fail "expected exit status 1 for code that nests too deeply, got $deep_status"
expect_in "$work_dir/stdout.txt" "ok.zig"
expect_in "$work_dir/stderr.txt" "error: 2 file(s) do not parse"
expect_in "$work_dir/stderr.txt" "the code nests more than 12000 levels deep, which is the limit of zwanzig"
# Code just below the limit needs almost all of the stack that the analysis has.
{ printf 'pub const a = 1'; printf ' + 1%.0s' $(seq 11900); printf ';\n'; } > "$work_dir/chain.zig"
{ printf 'pub const b = '; printf '(%.0s' $(seq 11900); printf '1'; printf ')%.0s' $(seq 11900); printf ';\n'; } > "$work_dir/nested.zig"
{ printf 'pub fn f(x: S) void {\n    _ = x'; printf '.a()%.0s' $(seq 5900); printf ';\n}\nconst S = struct { fn a(s: S) S { return s; } };\n'; } > "$work_dir/calls.zig"
deep_status=0
"$zwanzig" "$work_dir" > "$work_dir/stdout.txt" 2> "$work_dir/stderr.txt" || deep_status=$?
[ "$deep_status" -eq 1 ] || fail "expected exit status 1 for code just below the limit, got $deep_status"
expect_in "$work_dir/stdout.txt" "ok.zig"
if grep -qF "do not parse" "$work_dir/stderr.txt"; then
    fail "expected code just below the limit to be analyzed"
fi
echo "CLI reports code that nests too deeply and analyzes the other files."
