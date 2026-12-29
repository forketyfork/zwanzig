#!/usr/bin/env bash
# Fails when the documentation names a rule that zwanzig does not know in a place where a
# rule name is expected: a suppression comment, a `--do` or `--skip` example, and the
# `enabled_rules` or `disabled_rules` list of a JSON example. Such an example does not do
# what it shows when a reader copies it. The rule of a diagnostic in an output example is
# checked too. Also fails when a rule has no section in docs/RULES.md or no entry in the
# rule list of README.md. The known names come from the built zwanzig.
set -euo pipefail

if [ "$#" -ne 0 ]; then
    echo "Usage: $0" >&2
    exit 2
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

# The names that the documentation uses to show what zwanzig does with a name that it does
# not know. Do not add a name that a reader could take for a real rule.
examples_of_unknown_names=(no-such-rule todo-comment)

zig build
known_names="$(./zig-out/bin/zwanzig --do no-such-rule 2>&1 | sed -n 's/^Known rules: //p' | tr -d ' ' | tr ',' '\n' || true)"
if [ -z "$known_names" ]; then
    echo "check-doc-rule-names: zwanzig did not print the list of known rules" >&2
    exit 1
fi

status=0

# Reads rule names, one per line, and reports the ones that zwanzig does not know.
# $1 is the file that has them, $2 says where in the file they are.
report_unknown() {
    local file="$1"
    local place="$2"
    local name example
    while IFS= read -r name; do
        case "$name" in
            "" | "<"*">") continue ;;
        esac
        if grep -qxF -- "$name" <<< "$known_names"; then
            continue
        fi
        for example in "${examples_of_unknown_names[@]}"; do
            if [ "$name" = "$example" ]; then
                continue 2
            fi
        done
        echo "$file: unknown rule '$name' in $place" >&2
        status=1
    done
}

# Prints the rule names of the suppression comments: the comma-separated list after the
# colon, up to the end of the line or of the Markdown code span.
suppression_names() {
    grep -oE 'zwanzig-(disable-next-line|disable|enable):[^`"|]*' "$1" |
        sed -E 's/^[^:]*://' |
        tr ',' '\n' |
        sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//' || true
}

# Prints the argument of each `--do` and `--skip`.
flag_names() {
    grep -oE -- '--(do|skip)[[:space:]]+[^[:space:]`|,;)]+' "$1" |
        sed -E 's/^--(do|skip)[[:space:]]+//' || true
}

# Prints the rule of each diagnostic of an output example: `warning: [name]` in the text
# format, "rule" in the json format and "ruleId" in the sarif format.
output_names() {
    grep -oE '((error|warning|hint): \[[^]]*\]|"(rule|ruleId)"[[:space:]]*:[[:space:]]*"[^"]*")' "$1" |
        sed -E 's/^[a-z]+: \[//; s/\]$//; s/^"[A-Za-z]+"[[:space:]]*:[[:space:]]*"//; s/"$//' || true
}

# Prints the strings of each "enabled_rules" and "disabled_rules" array, which can span lines.
json_list_names() {
    tr '\n' ' ' < "$1" |
        grep -oE '"(enabled|disabled)_rules"[[:space:]]*:[[:space:]]*\[[^]]*\]' |
        sed -E 's/^[^[]*\[//' |
        grep -oE '"[^"]*"' |
        tr -d '"' || true
}

# The plans describe rules that do not exist yet.
plans=(docs/PARITY_PLAN.md)

mapfile -t files < <(find README.md CLAUDE.md docs -type f \( -name '*.md' -o -name '*.json' \) | sort)
if [ "${#files[@]}" -lt 3 ]; then
    echo "check-doc-rule-names: found no documentation to check" >&2
    exit 1
fi

for file in "${files[@]}"; do
    for plan in "${plans[@]}"; do
        if [ "$file" = "$plan" ]; then
            continue 2
        fi
    done
    report_unknown "$file" "a suppression comment" < <(suppression_names "$file")
    report_unknown "$file" "a --do or --skip example" < <(flag_names "$file")
    report_unknown "$file" "an enabled_rules or disabled_rules list" < <(json_list_names "$file")
    report_unknown "$file" "an output example" < <(output_names "$file")
done

while IFS= read -r name; do
    if ! grep -qxF -- "### $name" docs/RULES.md; then
        echo "docs/RULES.md: no '### $name' section for the rule '$name'" >&2
        status=1
    fi
    if ! grep -qE -- "^- $name: " README.md; then
        echo "README.md: no '- $name: ...' entry for the rule '$name' in the rule list" >&2
        status=1
    fi
done <<< "$known_names"

if [ "$status" -eq 0 ]; then
    echo "Documentation names only rules that zwanzig knows"
fi
exit "$status"
