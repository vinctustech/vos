#!/usr/bin/env bash
# Build VOS's user programs and kernel, boot it under QEMU, and check the serial transcript.
#
#   scripts/boot-test.sh
#   VOS_OPT=-O0 scripts/boot-test.sh
#   VOS_ACCEL=tcg scripts/boot-test.sh
#   VOS_SYSL=/path/to/bin/sysl scripts/boot-test.sh
#
# The programs in apps/ are built into build/apps/, where the kernel embeds them from. VOS_OUT=<dir>
# puts the kernel and the boot log outside scratch/; VOS_TIMEOUT bounds the boot (default 30 s).
# QEMU ignores SIGALRM, so a watchdog loop kills it rather than `timeout`.

set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
compiler=${VOS_SYSL:-sysl}
opt=${VOS_OPT:-}
accel=${VOS_ACCEL:-hvf}
limit=${VOS_TIMEOUT:-30}
out=${VOS_OUT:-$root/scratch}

# The lines the boot must print, in order.
expected=(
    "vos: 10 timer ticks"
    "vos: breakpoint trapped"
    "hello from user space"
    "vos: task 1 exited with status 0"
    "fault: writing to an unmapped address"
    "vos: task 2 killed: DataAbortLower at 0x0000000000001000"
    "vos: hello"
)

# Lines that mean the boot went wrong wherever they appear.
forbidden=(
    "vos: expected EL1"
    "vos: stopped"
    "vos: exception"
    "vos: unexpected interrupt"
    "vos: no GIC redistributor"
    "vos: the UART is not mapped as Device memory"
    "vos: no memory for the object pools"
    "vos: could not start"
    "vos: leaked"
    "fault: the write did not fault"
)

mkdir -p "$out"
elf=$out/vos.elf
log=$out/boot.log

echo "--- building ($accel${opt:+, $opt}) ---"
mkdir -p "$root/build/apps"
for app in "$root"/apps/*/; do
    name=$(basename "$app")
    "$compiler" build --target aarch64-freestanding ${opt:+$opt} \
        -o "$root/build/apps/$name.elf" "$app"
done
"$compiler" build --target aarch64-freestanding ${opt:+$opt} -o "$elf" "$root/kernel"

if [[ $accel == hvf ]]; then
    machine=(-accel hvf -cpu host)
else
    machine=(-cpu cortex-a72)
fi

qemu-system-aarch64 -M virt,gic-version=3 "${machine[@]}" -smp 1 -m 256M -nographic \
    -kernel "$elf" < /dev/null > "$log" 2>&1 &
qemu_pid=$!

waited=0
while kill -0 "$qemu_pid" 2> /dev/null && (( waited < limit * 10 )); do
    sleep 0.1
    waited=$((waited + 1))
done

exited=yes
if kill -0 "$qemu_pid" 2> /dev/null; then
    exited=no
    kill -9 "$qemu_pid" 2> /dev/null || true
fi
wait "$qemu_pid" 2> /dev/null || true

echo "--- QEMU output ($accel${opt:+, $opt}) ---"
cat "$log"
echo "---"

failed=0

if [[ $exited == no ]]; then
    echo "FAIL: QEMU did not power off within ${limit} s"
    failed=1
fi

# macOS ships bash 3.2, which has no mapfile.
transcript=()
while IFS= read -r current || [[ -n $current ]]; do
    transcript+=("$current")
done < <(tr -d '\r' < "$log")

line=0
for want in "${expected[@]}"; do
    found=no
    while (( line < ${#transcript[@]} )); do
        current=${transcript[$line]}
        line=$((line + 1))
        if [[ $current == "$want" ]]; then
            found=yes
            break
        fi
    done
    if [[ $found == no ]]; then
        echo "FAIL: missing, or out of order: $want"
        failed=1
    fi
done

for bad in "${forbidden[@]}"; do
    if grep -qF -- "$bad" "$log"; then
        echo "FAIL: printed: $bad"
        failed=1
    fi
done

if (( failed )); then
    exit 1
fi
echo "PASS ($accel${opt:+, $opt})"
