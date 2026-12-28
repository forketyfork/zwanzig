#!/usr/bin/env bash
# Verifies that a Linux x86_64 binary runs on any x86-64 CPU. Running it on the
# build machine proves nothing: that machine supports whatever it compiled for.
# Needs an Ubuntu machine with objdump (binutils), qemu-x86_64 (qemu-user) and docker.
set -euo pipefail

if [ "$#" -ne 1 ]; then
    echo "Usage: $0 <binary>" >&2
    exit 2
fi

binary="$1"
work_dir=$(mktemp -d)
container=""
cleanup() {
    if [ -n "$container" ]; then docker rm "$container" > /dev/null; fi
    rm -rf "$work_dir"
}
trap cleanup EXIT

objdump -d --no-show-raw-insn "$binary" > "$work_dir/disassembly"

# tzcnt is absent from the list on purpose: LLVM emits its encoding for baseline
# targets too, because older CPUs execute it as bsf.
awk -F '\t' '
    NF < 2 { next }
    { instructions++ }
    $2 ~ /^v[a-z0-9]+ .*%[xyz]mm/ ||
    $2 ~ /%[yz]mm/ ||
    $2 ~ /^(andn|bextr|blsi|blsmsk|blsr|bzhi|mulx|pdep|pext|rorx|sarx|shlx|shrx|lzcnt)[lqw]? / {
        if (found++ < 5) print "  " $0
    }
    END {
        if (instructions == 0) { print "  no x86-64 instructions disassembled"; exit 1 }
        if (found > 0) { print "  " found " of " instructions " instructions need AVX or BMI"; exit 1 }
    }
' "$work_dir/disassembly" > "$work_dir/report" || {
    echo "$binary is not a baseline x86-64 binary:" >&2
    cat "$work_dir/report" >&2
    exit 1
}

# The libc of a GitHub runner is Ubuntu's amd64v3 variant, which itself needs AVX2.
# The binary has to load a baseline libc of the same version, taken from the image.
sysroot="$work_dir/sysroot"
mkdir "$sysroot"
# shellcheck source=/dev/null
ubuntu_version=$(. /etc/os-release && echo "$VERSION_ID")
container=$(docker create --platform linux/amd64 "ubuntu:$ubuntu_version")
docker export "$container" | tar -x -C "$sysroot" lib lib64 usr/lib64 usr/lib/x86_64-linux-gnu

# qemu64 is an old CPU model without AVX, so an unsupported instruction kills the
# process with SIGILL. Exit status 1 only means that the analysis found issues.
run_emulated() {
    local status=0
    qemu-x86_64 -L "$sysroot" -cpu qemu64 "$binary" "$@" > "$work_dir/output" 2>&1 || status=$?
    if [ "$status" -gt 1 ]; then
        echo "$binary $* failed on an emulated baseline CPU with exit status $status:" >&2
        tail -n 20 "$work_dir/output" >&2
        exit 1
    fi
}

run_emulated --version
grep -q '^zwanzig ' "$work_dir/output" || {
    echo "$binary --version printed no version:" >&2
    cat "$work_dir/output" >&2
    exit 1
}
run_emulated src/rules

echo "$binary runs on a baseline x86-64 CPU"
