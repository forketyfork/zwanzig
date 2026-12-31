#!/usr/bin/env bash
# Runs the built zwanzig with command lines and config files that select rules and
# exclude paths, and checks what the process prints and how it exits:
# - a rule name that zwanzig does not know is a usage error on the command line and in
#   the config file, and the rule count in the log is the number of rules that run;
# - a flag that zwanzig does not know is a usage error, and so is a key of the config file
#   that it does not know; an error in the config file names the file, the key and what
#   the value must be;
# - a suppression comment that names a rule that zwanzig does not know gives a diagnostic
#   in every output format, and text in a string literal is not a suppression comment;
# - `--exclude` and the `exclude` key of the config file keep files out of a directory
#   scan, each relative to its own base directory, and an invalid pattern is a usage error;
# - "rules" of the config file sets the severity of the findings of a rule, also of the
#   findings of the project pass, and `--fail-on` says which severities fail the run.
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

# The old name of a rule that is now part of another one works, with a warning.
printf 'pub fn f() *u8 {\n    var x: u8 = 0;\n    return &x;\n}\npub fn g() *u8 {\n    var x: u8 = 0;\n    // zwanzig-disable-next-line: return-local-ptr\n    return &x;\n}\n' > "$work_dir/escape.zig"
run --do return-local-ptr --do unknown-suppression escape.zig
expect_status 1 "--do with the old name of a rule"
expect_in stderr.txt "warning: rule 'return-local-ptr' in --do is now part of 'stack-escape-engine'"
expect_in stdout.txt "Found 1 issue(s)"
expect_in stdout.txt "escape.zig:3:5: error: [stack-escape-engine]"

run --skip return-local-ptr escape.zig
expect_status 1 "--skip with the old name of a rule"
expect_in stderr.txt "warning: rule 'return-local-ptr' in --skip is now part of 'stack-escape-engine'"
expect_in stdout.txt "escape.zig:3:5: error: [stack-escape-engine]"

printf '{ "enabled_rules": ["return-local-ptr"] }\n' > "$work_dir/.zwanzig.json"
run escape.zig
expect_status 1 "enabled_rules with the old name of a rule"
expect_in stderr.txt "warning: rule 'return-local-ptr' in \"enabled_rules\" of .zwanzig.json is now part of 'stack-escape-engine'"
expect_in stdout.txt "escape.zig:3:5: error: [stack-escape-engine]"
rm "$work_dir/escape.zig"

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

rm "$work_dir/custom.json"

run --no-such-flag --do todo a.zig
expect_status 1 "a flag that zwanzig does not know"
expect_in stderr.txt "Error: unknown flag '--no-such-flag'"
expect_in stderr.txt "Run 'zwanzig --help' for the list of flags."
expect_not_in stderr.txt "did you mean"
expect_not_in stdout.txt "Found"

run --exclud vendor .
expect_status 1 "a mistyped flag"
expect_in stderr.txt "Error: unknown flag '--exclud'; did you mean '--exclude'?"
expect_not_in stdout.txt "Found"

run -threads 2 a.zig
expect_status 1 "a flag with one '-'"
expect_in stderr.txt "Error: unknown flag '-threads'; did you mean '--threads'?"

run --do=todo a.zig
expect_status 1 "a flag with '='"
expect_in stderr.txt "Error: unknown flag '--do=todo'; write the value as a separate argument: --do todo"

run --do todo a.zig --threads
expect_status 1 "a flag without its value"
expect_in stderr.txt "Error: flag '--threads' requires a value"

run --threads none a.zig
expect_status 1 "a flag with a value that is not a number"
expect_in stderr.txt "Error: invalid value 'none' for --threads: expected a positive integer"

cp "$work_dir/a.zig" "$work_dir/-odd.zig"
run --do todo -- -odd.zig
expect_status 1 "a path that starts with '-' after '--'"
expect_in stdout.txt "Found 1 issue(s)"
expect_in stdout.txt "-odd.zig"
rm "$work_dir/-odd.zig"

# Every flag that --help documents is a flag that the parser accepts: a flag that takes a
# value fails on the missing value, not as an unknown flag.
run --help
expect_status 0 "--help"
help_flags="$(grep -oE '^  (-h, )?--[a-z-]+' "$work_dir/stdout.txt" | grep -oE -- '--[a-z-]+$')"
[ "$(printf '%s\n' "$help_flags" | wc -l)" -ge 18 ] || fail "expected the flags in the --help output"
for flag in $help_flags; do
    case "$flag" in
        --help | --version) continue ;;
    esac
    run "$flag"
    expect_not_in stderr.txt "unknown flag"
done

echo "CLI rejects unknown flags."

run --config missing.json a.zig
expect_status 1 "a config file that does not exist"
expect_in stderr.txt "Error: config file not found: missing.json"

printf '{"enabled_rule": ["todo"], "excludes": 1}\n' > "$work_dir/.zwanzig.json"
run a.zig
expect_status 1 "a config key that zwanzig does not know"
expect_in stderr.txt "Error: invalid config file .zwanzig.json: unknown key \"enabled_rule\"; did you mean \"enabled_rules\"?"
expect_not_in stdout.txt "Found"

printf '{"enabled_rules": "todo"}\n' > "$work_dir/.zwanzig.json"
run a.zig
expect_status 1 "a config value of the wrong type"
expect_in stderr.txt "Error: invalid config file .zwanzig.json: \"enabled_rules\" must be an array of strings"

printf '{"enabled_rules": ["todo"], "disabled_rules": []}\n' > "$work_dir/.zwanzig.json"
run a.zig
expect_status 1 "enabled_rules with disabled_rules"
expect_in stderr.txt "Error: invalid config file .zwanzig.json: \"enabled_rules\" and \"disabled_rules\" are mutually exclusive"
rm "$work_dir/.zwanzig.json"

printf '{"resource_models": [{"kind": "open", "method_name": "acquire"}, {"kind": "close", "methodName": "release"}]}\n' > "$work_dir/custom.json"
run --config custom.json a.zig
expect_status 1 "a key of a resource model that zwanzig does not know"
expect_in stderr.txt "Error: invalid config file custom.json: unknown key \"methodName\" in \"resource_models[1]\"; did you mean \"method_name\"?"

printf '{"escape_models": [{"fqn": "a.b", "param_indices": [0], "captures_into": "heap"}]}\n' > "$work_dir/custom.json"
run --config custom.json a.zig
expect_status 1 "an escape model with a wrong value"
expect_in stderr.txt "Error: invalid config file custom.json: \"escape_models[0].captures_into\" must be \"return\", \"receiver\", \"global\" or \"thread\""

printf '{\n  "enabled_rules": ["todo"],\n  exclude: []\n}\n' > "$work_dir/custom.json"
run --config custom.json a.zig
expect_status 1 "a config file that is not JSON"
expect_in stderr.txt "Error: invalid JSON in config file custom.json: line 3, column 3: syntax error"

mkdir "$work_dir/custom.dir"
run --config custom.dir a.zig
expect_status 1 "a config path that is a directory"
expect_in stderr.txt "Error: cannot read config file custom.dir: "
rmdir "$work_dir/custom.dir"

printf '{"resource_models": [{"kind": "open", "method_name": "acquire"}, {"kind": "close", "method_name": "release"}]}\n' > "$work_dir/custom.json"
run --config custom.json --skip todo a.zig
expect_status 0 "a config file with resource models"
expect_in stdout.txt "No issues found."

run --config "$repo_root/docs/zwanzig.sample.json" a.zig
expect_status 1 "the sample config file of the documentation"
expect_in stdout.txt "Found 1 issue(s)"

echo "CLI rejects unknown config keys and explains config errors."

# A suppression comment that names an unknown rule is a diagnostic, not a usage error.
cat > "$work_dir/s.zig" <<'ZIG'
pub const help = "// zwanzig-disable";
pub fn f() void {
    // zwanzig-disable-next-line: todo-comment
    // TODO x
}
// zwanzig-disable-next-line: no-such-rule, todo
// TODO y
ZIG

run s.zig
expect_status 1 "a suppression comment with an unknown rule"
expect_in stdout.txt "Found 3 issue(s)"
expect_in stdout.txt "s.zig:3:35: warning: [unknown-suppression] Suppression comment names the unknown rule 'todo-comment'; did you mean 'todo'?"
expect_in stdout.txt "s.zig:4:5: hint: [todo] x"
expect_in stdout.txt "s.zig:6:31: warning: [unknown-suppression] Suppression comment names the unknown rule 'no-such-rule'"
expect_not_in stdout.txt "[todo] y"

run --format json s.zig
expect_status 1 "a suppression comment with an unknown rule, json"
expect_in stdout.txt '"rule": "unknown-suppression"'
expect_in stdout.txt '"total": 3'

run --format sarif s.zig
expect_status 1 "a suppression comment with an unknown rule, sarif"
expect_in stdout.txt '"ruleId": "unknown-suppression"'
expect_in stdout.txt '"id": "unknown-suppression"'

run --skip unknown-suppression --skip todo s.zig
expect_status 0 "--skip unknown-suppression"
expect_in stdout.txt "No issues found."

run --do unknown-suppresion s.zig
expect_status 1 "--do with a mistyped unknown-suppression"
expect_in stderr.txt "Error: unknown rule 'unknown-suppresion' in --do; did you mean 'unknown-suppression'?"
rm "$work_dir/s.zig"

echo "CLI reports suppression comments that name unknown rules."

# Each file has one TODO comment, so the issue count is the number of analyzed files.
rm "$work_dir/a.zig" "$work_dir/custom.json"
for file in src/main.zig src/gen/api.zig vendor/dep/lib.zig .tmp/copy/src/main.zig tools/vendor/x.zig; do
    mkdir -p "$work_dir/$(dirname "$file")"
    printf '// TODO %s\n' "$file" > "$work_dir/$file"
done

run --do todo .
expect_status 1 "scan without excludes"
expect_in stdout.txt "Found 5 issue(s)"

run --do todo --exclude .tmp --exclude vendor .
expect_status 1 "--exclude with two names"
expect_in stdout.txt "Found 2 issue(s)"
expect_in stdout.txt "src/main.zig"
expect_in stdout.txt "src/gen/api.zig"

run --do todo --exclude .tmp --exclude /vendor --exclude 'src/**/api.zig'
expect_status 1 "--exclude with anchored patterns and no path"
expect_in stdout.txt "Found 2 issue(s)"
expect_in stdout.txt "src/main.zig"
expect_in stdout.txt "tools/vendor/x.zig"

run --do todo --exclude .tmp --exclude vendor . vendor/dep
expect_status 1 "--exclude with a named path that a pattern matches"
expect_in stdout.txt "Found 3 issue(s)"
expect_in stdout.txt "vendor/dep/lib.zig"

run --do todo --exclude '*' .
expect_status 0 "--exclude that matches every entry"
expect_in stderr.txt "No .zig files found."

mkdir "$work_dir/conf"
printf '{ "enabled_rules": ["todo"], "exclude": [".tmp", "/vendor"] }\n' > "$work_dir/.zwanzig.json"
run .
expect_status 1 "exclude in the default config file"
expect_in stdout.txt "Found 3 issue(s)"
expect_in stdout.txt "tools/vendor/x.zig"

run --exclude gen .
expect_status 1 "exclude in the config file and --exclude"
expect_in stdout.txt "Found 2 issue(s)"
expect_not_in stdout.txt "api.zig"

# The patterns of a config file are relative to its directory: `/vendor` of conf/ is not
# the vendor directory of the project, `../src` is not a pattern.
printf '{ "enabled_rules": ["todo"], "exclude": [".tmp", "/vendor", "gen/"] }\n' > "$work_dir/conf/zwanzig.json"
run --config conf/zwanzig.json .
expect_status 1 "exclude in a config file of another directory"
expect_in stdout.txt "Found 3 issue(s)"
expect_in stdout.txt "vendor/dep/lib.zig"
expect_in stdout.txt "tools/vendor/x.zig"

(cd "$work_dir/src" && "$zwanzig" --config ../.zwanzig.json --exclude gen/api.zig .) > "$work_dir/stdout.txt" 2> "$work_dir/stderr.txt" && status=0 || status=$?
expect_status 1 "--exclude relative to the current directory below the config file"
expect_in stdout.txt "Found 1 issue(s)"
expect_in stdout.txt "main.zig"

run --exclude 'src//gen' .
expect_status 1 "--exclude with an invalid pattern"
expect_in stderr.txt "Error: invalid exclude pattern 'src//gen' in --exclude: the pattern has an empty path segment"
expect_not_in stdout.txt "Found"

printf '{ "exclude": ["../src"] }\n' > "$work_dir/conf/zwanzig.json"
run --config conf/zwanzig.json .
expect_status 1 "exclude with an invalid pattern in the config file"
expect_in stderr.txt "Error: invalid exclude pattern '../src' in \"exclude\" of conf/zwanzig.json: '..' is not allowed"
expect_not_in stdout.txt "Found"

echo "CLI excludes paths from a directory scan and rejects invalid exclude patterns."

severity_dir="$work_dir/severity"
mkdir "$severity_dir"
printf 'pub fn divide(a: u32) u32 {\n    // TODO x\n    return a / 0;\n}\n' > "$severity_dir/a.zig"
printf 'const a = @import("a.zig");\npub fn main() void {\n    _ = a;\n}\npub fn unused() void {}\n' > "$severity_dir/main.zig"
config="$work_dir/severity.json"
printf '{ "enabled_rules": ["todo", "unused-decl", "divide-by-zero-engine"], "rules": { "todo": { "severity": "error" }, "unused-decl": { "severity": "hint" } } }\n' > "$config"

run --config severity.json severity
expect_status 1 "a config with severities"
expect_in stdout.txt "error: [todo]"
# `divide` has no user, which the project pass reports.
expect_in stdout.txt "hint: [unused-decl]"
expect_not_in stdout.txt "warning: [unused-decl]"

printf '{ "enabled_rules": ["todo", "unused-decl"], "rules": { "todo": { "severity": "warning" } } }\n' > "$config"
run --config severity.json --fail-on error severity
expect_status 0 "--fail-on error with warnings only"
expect_in stdout.txt "warning: [todo]"
run --config severity.json --fail-on warning severity
expect_status 1 "--fail-on warning with a warning"
run --config severity.json --fail-on never severity
expect_status 1 "--fail-on with an invalid severity"
expect_in stderr.txt "Error: invalid severity 'never' for --fail-on (use 'error', 'warning', or 'hint')"

printf '{ "enabled_rules": ["divide-by-zero-engine"], "rules": { "divide-by-zero-engine": { "severity": "hint" } } }\n' > "$config"
run --config severity.json severity
expect_in stdout.txt "hint: [divide-by-zero-engine] division by zero"

# `d` is zero on one of the two paths, so the finding is a possible one.
printf 'pub fn warn(flag: bool) u32 {\n    var d: u32 = 2;\n    if (flag) {\n        d = 0;\n    }\n    return 20 / d;\n}\n' > "$severity_dir/a.zig"
printf '{ "enabled_rules": ["divide-by-zero-engine"], "use_widening": false, "rules": { "divide-by-zero-engine": { "severity": "error" } } }\n' > "$config"
run --config severity.json severity
expect_in stdout.txt "warning: [divide-by-zero-engine] possible division by zero"
printf '{ "enabled_rules": ["divide-by-zero-engine"], "use_widening": false, "rules": { "divide-by-zero-engine": { "possible": "hint" } } }\n' > "$config"
run --config severity.json severity
expect_in stdout.txt "hint: [divide-by-zero-engine] possible division by zero"
printf '{ "enabled_rules": ["divide-by-zero-engine"], "use_widening": false, "rules": { "divide-by-zero-engine": { "possible": "off" } } }\n' > "$config"
run --config severity.json severity
expect_status 0 "possible: off"
expect_in stdout.txt "No issues found."

printf '{ "rules": { "todos": { "severity": "hint" } } }\n' > "$config"
run --config severity.json severity
expect_status 1 "rules with an unknown rule"
expect_in stderr.txt "Error: unknown rule 'todos' in \"rules\" of severity.json; did you mean 'todo'?"
echo "CLI applies the severities of the config file and --fail-on."
