#!/usr/bin/env bash
# Compares the diagnostics of two zwanzig builds on a corpus of Zig code.
#
# Usage: scripts/corpus-diff.sh <base-ref> [corpus-dir]
#
# Builds zwanzig at <base-ref> and from the working tree, runs both on the
# corpus and prints a Markdown report of the diagnostics that differ. The
# corpus defaults to the standard library of the `zig` on PATH.
#
# Exit status: 0 when both runs finish, also when their diagnostics differ.
# 1 when a run fails or crashes. 2 on a usage error.
set -euo pipefail

max_listed=50

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
    echo "usage: $0 <base-ref> [corpus-dir]" >&2
    exit 2
fi
base_ref="$1"
corpus="${2:-}"

repo_root="$(git rev-parse --show-toplevel)"
if ! git -C "$repo_root" rev-parse --verify --quiet "$base_ref^{commit}" >/dev/null; then
    echo "base ref not found: $base_ref" >&2
    exit 2
fi
if [ -z "$corpus" ]; then
    lib_dir="$(zig env | sed -n 's/^ *\.lib_dir = "\(.*\)",$/\1/p')"
    if [ -z "$lib_dir" ]; then
        echo "cannot read lib_dir from 'zig env'; pass the corpus directory" >&2
        exit 2
    fi
    corpus="$lib_dir/std"
fi
if [ ! -d "$corpus" ]; then
    echo "corpus directory not found: $corpus" >&2
    exit 2
fi
corpus="$(cd "$corpus" && pwd)"

work="$(mktemp -d)"
cleanup() {
    git -C "$repo_root" worktree remove --force "$work/base-src" >/dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT

git -C "$repo_root" worktree add --detach "$work/base-src" "$base_ref" >&2

build() {
    local source_dir="$1" prefix="$2"
    (cd "$source_dir" && zig build -Doptimize=ReleaseFast --prefix "$prefix" >&2)
}
# The builds do not depend on each other. The runs below stay sequential, because the report
# compares their times.
build "$work/base-src" "$work/base" &
base_build=$!
build "$repo_root" "$work/head" &
head_build=$!
build_status=0
wait "$base_build" || { echo "the build of $base_ref failed" >&2; build_status=1; }
wait "$head_build" || { echo "the build of the working tree failed" >&2; build_status=1; }
[ "$build_status" -eq 0 ] || exit 1

# Runs one build on the corpus from an empty directory, so that no
# `.zwanzig.json` applies, and keeps one sorted line per diagnostic.
analyze() {
    local name="$1" status=0 started="$SECONDS"
    mkdir -p "$work/cwd"
    (cd "$work/cwd" && "$work/$name/bin/zwanzig" "$corpus") \
        >"$work/$name.out" 2>"$work/$name.err" || status=$?
    echo "$((SECONDS - started))" >"$work/$name.seconds"
    echo "$status" >"$work/$name.status"
    # Zwanzig lists the files that its embedded parser rejects; a build without the
    # list has none to count.
    { sed -nE 's/^(error|warning): ([0-9]+) file\(s\) do not parse.*/\2/p' "$work/$name.err" || true; } |
        head -n 1 >"$work/$name.unparsed"
    [ -s "$work/$name.unparsed" ] || echo 0 >"$work/$name.unparsed"
    { grep -E '^[^ ].*:[0-9]+:[0-9]+: (error|warning|hint|note): \[' "$work/$name.out" || true; } |
        sed "s|^$corpus/||" | LC_ALL=C sort >"$work/$name.diags"
    # 0 is "no diagnostics", and 1 is "diagnostics found" or "a file does not parse".
    # Configuration and file discovery errors also exit with 1 but print nothing on
    # stdout, so a 1 without a diagnostic or an unparsed file is a failed run.
    if [ "$status" -gt 1 ] || { [ "$status" -eq 1 ] && [ ! -s "$work/$name.diags" ] && [ "$(cat "$work/$name.unparsed")" -eq 0 ]; }; then
        echo "## Corpus run failed"
        echo
        echo "The $name build exited with status $status on \`$corpus\`:"
        echo
        echo '```'
        tail -n 20 "$work/$name.err"
        echo '```'
        exit 1
    fi
}
analyze base
analyze head

LC_ALL=C comm -23 "$work/base.diags" "$work/head.diags" >"$work/removed"
LC_ALL=C comm -13 "$work/base.diags" "$work/head.diags" >"$work/added"

count() {
    wc -l <"$1" | tr -d ' '
}

rule_counts() {
    sed -n 's/^[^ ].*:[0-9]*:[0-9]*: [a-z]*: \[\([a-z0-9-]*\)\].*$/\1/p' "$1" | LC_ALL=C sort | uniq -c |
        awk '{ print $2 " " $1 }'
}

list() {
    local title="$1" file="$2" total
    total="$(count "$file")"
    [ "$total" -gt 0 ] || return 0
    echo
    if [ "$total" -gt "$max_listed" ]; then
        echo "### $title (first $max_listed of $total)"
    else
        echo "### $title ($total)"
    fi
    echo
    echo '```'
    head -n "$max_listed" "$file"
    echo '```'
}

file_count="$(find "$corpus" -name '*.zig' | wc -l | tr -d ' ')"
base_sha="$(git -C "$work/base-src" rev-parse --short HEAD)"

echo "## Diagnostics on the corpus"
echo
echo "Corpus: \`$corpus\` ($file_count files, Zig $(zig version))"
echo
echo "| Build | Diagnostics | Files that do not parse | Exit status | Seconds |"
echo "|---|---|---|---|---|"
echo "| base (\`$base_ref\`, $base_sha) | $(count "$work/base.diags") | $(cat "$work/base.unparsed") | $(cat "$work/base.status") | $(cat "$work/base.seconds") |"
echo "| head (working tree) | $(count "$work/head.diags") | $(cat "$work/head.unparsed") | $(cat "$work/head.status") | $(cat "$work/head.seconds") |"
echo

if [ "$(count "$work/removed")" -eq 0 ] && [ "$(count "$work/added")" -eq 0 ]; then
    echo "The diagnostics are identical."
    exit 0
fi

echo "$(count "$work/removed") removed, $(count "$work/added") added."
echo
echo "| Rule | Removed | Added |"
echo "|---|---|---|"
rule_counts "$work/removed" >"$work/removed.rules"
rule_counts "$work/added" >"$work/added.rules"
cat "$work/removed.rules" "$work/added.rules" | awk '{ print $1 }' | LC_ALL=C sort -u |
    while read -r rule; do
        removed="$(awk -v rule="$rule" '$1 == rule { print $2 }' "$work/removed.rules")"
        added="$(awk -v rule="$rule" '$1 == rule { print $2 }' "$work/added.rules")"
        echo "| \`$rule\` | ${removed:-0} | ${added:-0} |"
    done

list "Removed" "$work/removed"
list "Added" "$work/added"
