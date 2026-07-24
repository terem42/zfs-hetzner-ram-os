#!/bin/bash
# QEMU boot test for the RAM OS bundle.
#
# Extracts the kernel and initramfs from output/zfs-ram-boot.sh, boots them
# under QEMU with a serial console, and asserts the system reaches a working
# state: ZFS module loaded, DHCP lease acquired, dropbear answering on SSH.
#
# Runs twice: once with virtio-net (driver built into the kernel) and once
# with e1000e (loaded as a module) - the second run guards the whole module
# packaging + modalias autoload path, which is exactly the class of
# regression that otherwise only shows up on real hardware.
#
# Usage: ./test-boot.sh [bundle-path]

set -euo pipefail

BUNDLE="${1:-output/zfs-ram-boot.sh}"
QEMU_BIN="${QEMU_BIN:-qemu-system-x86_64}"
SSH_PORT="${SSH_PORT:-2222}"

fail() { echo "[!] $1" >&2; exit 1; }

command -v "$QEMU_BIN" >/dev/null 2>&1 \
    || fail "$QEMU_BIN not found (Fedora: dnf install qemu-system-x86; Ubuntu: apt install qemu-system-x86)"
[ -f "$BUNDLE" ] || fail "Bundle not found: $BUNDLE (run: sudo ./build-in-container.sh)"

if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
    ACCEL_ARGS=(-enable-kvm -cpu host)
    BOOT_TIMEOUT="${BOOT_TIMEOUT:-120}"
    echo "[+] KVM acceleration available"
else
    ACCEL_ARGS=()
    BOOT_TIMEOUT="${BOOT_TIMEOUT:-600}"
    echo "[!] No KVM access - falling back to TCG emulation (slow), timeout ${BOOT_TIMEOUT}s"
fi

WORK_DIR=$(mktemp -d)
QEMU_PID=""
cleanup() {
    [ -n "$QEMU_PID" ] && kill "$QEMU_PID" 2>/dev/null
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

echo "[+] Extracting kernel and initramfs from $BUNDLE..."
ARCHIVE_START=$(awk '/^__ARCHIVE_START__$/{print NR + 1; exit 0;}' "$BUNDLE")
[ -n "$ARCHIVE_START" ] || fail "No __ARCHIVE_START__ marker in $BUNDLE"
tail -n "+$ARCHIVE_START" "$BUNDLE" | tar -xf - -C "$WORK_DIR"

KERNEL=$(find "$WORK_DIR" -maxdepth 1 -name 'vmlinuz-*' | head -1)
INITRD="$WORK_DIR/minimal-ram-system.img"
[ -n "$KERNEL" ] && [ -f "$INITRD" ] || fail "Kernel or initramfs missing in bundle"
echo "[+] Kernel: $(basename "$KERNEL")"

run_boot_test() {
    local nic="$1"
    local log="$WORK_DIR/serial-$nic.log"
    echo ""
    echo "=== Boot test: $nic ==="

    "$QEMU_BIN" "${ACCEL_ARGS[@]}" \
        -m 2048 -display none -monitor none \
        -kernel "$KERNEL" -initrd "$INITRD" \
        -append "rdinit=/init console=ttyS0" \
        -serial "file:$log" \
        -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22" \
        -device "$nic,netdev=n0" &
    QEMU_PID=$!

    # "ZFS pools" matches init's zpool-import output ("Imported ZFS pools" /
    # "No ZFS pools found") - printed only when the zpool userland
    # successfully talks to the loaded kernel module
    local markers=("Loaded ZFS" "ZFS pools" "DHCP successful" "SSH running on port 22")
    local deadline=$((SECONDS + BOOT_TIMEOUT))
    local ok=0
    while [ "$SECONDS" -lt "$deadline" ]; do
        kill -0 "$QEMU_PID" 2>/dev/null || break
        ok=1
        local m
        for m in "${markers[@]}"; do
            grep -qF "$m" "$log" 2>/dev/null || { ok=0; break; }
        done
        [ "$ok" -eq 1 ] && break
        sleep 2
    done

    if [ "$ok" -ne 1 ]; then
        echo "[!] FAIL ($nic): expected boot markers not found within ${BOOT_TIMEOUT}s"
        echo "--- serial log tail ---"
        tail -40 "$log" 2>/dev/null || echo "(no serial output captured)"
        exit 1
    fi
    local m
    for m in "${markers[@]}"; do
        echo "[+] marker found: $m"
    done

    # Dropbear presents its version banner before any authentication, so a
    # plain TCP read through the hostfwd proves SSH is truly reachable
    local banner=""
    local attempt
    for attempt in $(seq 1 10); do
        banner=$(timeout 5 bash -c "exec 3<>/dev/tcp/127.0.0.1/$SSH_PORT && head -c 20 <&3" 2>/dev/null || true)
        [ -n "$banner" ] && break
        sleep 2
    done
    case "$banner" in
        SSH-2.0-dropbear*)
            echo "[+] SSH banner: $banner"
            ;;
        *)
            echo "[!] FAIL ($nic): no dropbear banner on 127.0.0.1:$SSH_PORT (got: '${banner:-nothing}')"
            echo "--- serial log tail ---"
            tail -40 "$log" 2>/dev/null || true
            exit 1
            ;;
    esac

    kill "$QEMU_PID" 2>/dev/null || true
    wait "$QEMU_PID" 2>/dev/null || true
    QEMU_PID=""
    echo "[+] PASS: $nic"
}

run_boot_test virtio-net-pci
run_boot_test e1000e

echo ""
echo "=== ALL BOOT TESTS PASSED ==="
