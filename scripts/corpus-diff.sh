#!/usr/bin/env bash
# Compares the diagnostics of two zwanzig builds on a corpus of Zig code.
#
# Usage: scripts/corpus-diff.sh <base-ref> [corpus-dir...]
#
# Builds zwanzig at <base-ref> and from the working tree, runs both on each
# corpus and prints a Markdown report of the diagnostics that differ, with the
# time, the peak memory and the files with more functions over the step limit.
# The corpus defaults to the standard library of the `zig` on PATH.
#
# Needs python3, which measures the runs.
#
# Exit status: 0 when all runs finish, also when their diagnostics differ.
# 1 when a run fails or crashes; the corpora after it do not run. 2 on a usage
# error.
set -euo pipefail

max_listed=50

if [ "$#" -lt 1 ]; then
    echo "usage: $0 <base-ref> [corpus-dir...]" >&2
    exit 2
fi
base_ref="$1"
shift
corpora=("$@")
if ! command -v python3 >/dev/null; then
    echo "python3 not found; it measures the time and the memory of the runs" >&2
    exit 2
fi

repo_root="$(git rev-parse --show-toplevel)"
if ! git -C "$repo_root" rev-parse --verify --quiet "$base_ref^{commit}" >/dev/null; then
    echo "base ref not found: $base_ref" >&2
    exit 2
fi
if [ "${#corpora[@]}" -eq 0 ]; then
    lib_dir="$(zig env | sed -n 's/^ *\.lib_dir = "\(.*\)",$/\1/p')"
    if [ -z "$lib_dir" ]; then
        echo "cannot read lib_dir from 'zig env'; pass a corpus directory" >&2
        exit 2
    fi
    corpora=("$lib_dir/std")
fi
for index in "${!corpora[@]}"; do
    if [ ! -d "${corpora[$index]}" ]; then
        echo "corpus directory not found: ${corpora[$index]}" >&2
        exit 2
    fi
    corpora[index]="$(cd "${corpora[$index]}" && pwd)"
done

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

# Runs a command and writes its wall time in seconds and its peak memory in MB
# to a file. The exit status is that of the command, or 128 and the signal.
cat >"$work/measure.py" <<'PYTHON'
import resource, subprocess, sys, time

started = time.monotonic()
status = subprocess.run(sys.argv[2:]).returncode
seconds = time.monotonic() - started
# macOS counts bytes, and Linux kilobytes.
unit = 1 << 20 if sys.platform == "darwin" else 1 << 10
memory = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss / unit
with open(sys.argv[1], "w") as file:
    file.write(f"{seconds:.1f} {memory:.0f}\n")
sys.exit(status if status >= 0 else 128 - status)
PYTHON

# Runs one build on the corpus from an empty directory, so that no
# `.zwanzig.json` applies, and keeps one sorted line per diagnostic.
analyze() {
    local name="$1" status=0
    mkdir -p "$work/cwd"
    (cd "$work/cwd" && python3 -I "$work/measure.py" "$work/$name.cost" "$work/$name/bin/zwanzig" "$corpus") \
        >"$work/$name.out" 2>"$work/$name.err" || status=$?
    echo "$status" >"$work/$name.status"
    # Most engine rules report nothing for a function over the limit, so a lower number of
    # diagnostics can mean that one is not analyzed any more. One line per engine run.
    sed -n 's/^.*analysis limit exceeded: .* inlined fns [0-9]* in \(.*\)$/\1/p' "$work/$name.err" |
        sed "s|^$corpus/||" | LC_ALL=C sort >"$work/$name.limits"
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

# Prints each file with more engine runs over the step limit in head than in base.
worse_limits() {
    awk -v head_file="$work/head.limits" '
        FILENAME == head_file { head[$0]++; next }
        { base[$0]++ }
        END { for (file in head) if (head[file] > base[file]) print "- `" file "`: " base[file] + 0 " in base, " head[file] " in head" }
    ' "$work/base.limits" "$work/head.limits" | LC_ALL=C sort
}

row() {
    local name="$1" title="$2" seconds memory
    read -r seconds memory <"$work/$name.cost"
    echo "| $title | $(count "$work/$name.diags") | $(cat "$work/$name.unparsed") | $(count "$work/$name.limits") | $(cat "$work/$name.status") | $seconds | $memory |"
}

base_sha="$(git -C "$work/base-src" rev-parse --short HEAD)"

# Prints the report for the directory in `corpus`.
report() {
    analyze base
    analyze head
    LC_ALL=C comm -23 "$work/base.diags" "$work/head.diags" >"$work/removed"
    LC_ALL=C comm -13 "$work/base.diags" "$work/head.diags" >"$work/added"
    worse_limits >"$work/worse.limits"

    file_count="$(find "$corpus" -name '*.zig' | wc -l | tr -d ' ')"

    echo "## Diagnostics on the corpus"
    echo
    echo "Corpus: \`$corpus\` ($file_count files, Zig $(zig version))"
    echo
    echo "| Build | Diagnostics | Files that do not parse | Engine runs over the step limit | Exit status | Seconds | Peak memory, MB |"
    echo "|---|---|---|---|---|---|---|"
    row base "base (\`$base_ref\`, $base_sha)"
    row head "head (working tree)"
    echo
    if [ -s "$work/worse.limits" ]; then
        echo "**In these files, more engine runs are over the step limit. Most engine rules report nothing for the function of such a run:**"
        echo
        cat "$work/worse.limits"
        echo
    fi

    if [ "$(count "$work/removed")" -eq 0 ] && [ "$(count "$work/added")" -eq 0 ]; then
        echo "The diagnostics are identical."
        return 0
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
}

for index in "${!corpora[@]}"; do
    corpus="${corpora[$index]}"
    [ "$index" -eq 0 ] || echo
    report
done
