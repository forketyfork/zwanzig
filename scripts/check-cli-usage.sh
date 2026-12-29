#!/usr/bin/env bash
# Runs the built zwanzig with command lines and config files that select rules, and
# checks what the process prints and how it exits: a rule name that zwanzig does not
# know is a usage error on the command line and in the config file, and the rule count
# in the log is the number of rules that run.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
(cd "$repo_root" && zig build)
zwanzig="$repo_root/zig-out/bin/zwanzig"

work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT

printf 'pub fn f() void {\n    // TODO x\n}\n' > "$work_dir/a.zig"

status=0

# Runs zwanzig in the work directory. The exit status goes to `status`, the streams to
# stdout.txt and stderr.txt.
run() {
    status=0
    (cd "$work_dir" && "$zwanzig" "$@") > "$work_dir/stdout.txt" 2> "$work_dir/stderr.txt" || status=$?
}

fail() {
    echo "check-cli-usage: $1" >&2
    echo "--- stdout" >&2
    cat "$work_dir/stdout.txt" >&2
    echo "--- stderr" >&2
    cat "$work_dir/stderr.txt" >&2
    exit 1
}

expect_status() {
    [ "$status" -eq "$1" ] || fail "$2: expected exit status $1, got $status"
}

expect_in() {
    grep -qF -- "$2" "$work_dir/$1" || fail "expected '$2' in $1"
}

expect_not_in() {
    if grep -qF -- "$2" "$work_dir/$1"; then
        fail "did not expect '$2' in $1"
    fi
}

run --do todo-comment a.zig
expect_status 1 "--do with an unknown rule"
expect_in stderr.txt "Error: unknown rule 'todo-comment' in --do; did you mean 'todo'?"
expect_in stderr.txt "Known rules: "
expect_in stderr.txt "unused-decl"
expect_not_in stdout.txt "No issues found."

run --skip no-such-rule a.zig
expect_status 1 "--skip with an unknown rule"
expect_in stderr.txt "Error: unknown rule 'no-such-rule' in --skip"
expect_not_in stderr.txt "did you mean"
expect_not_in stdout.txt "Found 1 issue(s)"

run --do dupe-import --do todoo a.zig
expect_status 1 "--do with a known and an unknown rule"
expect_in stderr.txt "Error: unknown rule 'todoo' in --do; did you mean 'todo'?"

printf '{ "enabled_rules": ["todo", "empty-catch"] }\n' > "$work_dir/.zwanzig.json"
run a.zig
expect_status 1 "enabled_rules with an unknown rule"
expect_in stderr.txt "Error: unknown rule 'empty-catch' in \"enabled_rules\" of .zwanzig.json; did you mean 'empty-catch-engine'?"

# The config file is wrong also when the command line replaces its rule selection.
run --do todo a.zig
expect_status 1 "enabled_rules with an unknown rule and --do"
expect_in stderr.txt "Error: unknown rule 'empty-catch' in \"enabled_rules\" of .zwanzig.json"

printf '{ "disabled_rules": ["todos"] }\n' > "$work_dir/custom.json"
rm "$work_dir/.zwanzig.json"
run --config custom.json a.zig
expect_status 1 "disabled_rules with an unknown rule"
expect_in stderr.txt "Error: unknown rule 'todos' in \"disabled_rules\" of custom.json; did you mean 'todo'?"

run --do todo --do dupe-import a.zig
expect_status 1 "--do todo on a file with a TODO comment"
expect_in stderr.txt "analyzing with 2 rule(s)"
expect_in stdout.txt "Found 1 issue(s)"

run --skip todo a.zig
expect_status 0 "--skip todo on a file with a TODO comment"
expect_not_in stderr.txt "analyzing with 2 rule(s)"
expect_in stdout.txt "No issues found."

echo "CLI rejects unknown rule names and reports the number of rules that run."
