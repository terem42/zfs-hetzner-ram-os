#!/bin/bash
# QEMU boot test for the RAM OS bundle.
#
# Extracts the kernel and initramfs from output/zfs-ram-boot.sh, boots them
# under QEMU with a serial console, and asserts the system reaches a working
# state: ZFS module loaded, DHCP lease acquired, dropbear answering on SSH,
# and - the part that actually matters to a user - a real SSH login with a
# key injected into the image, running commands in the booted RAM OS.
#
# The bundle ships with no authorized_keys (keys are injected at deploy time),
# so a test that only reads the dropbear banner proves the port is open and
# nothing more: the whole key-only authentication path stays unexercised.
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
for tool in ssh ssh-keygen cpio; do
    command -v "$tool" >/dev/null 2>&1 \
        || fail "$tool not found (needed for the SSH login test)"
done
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

# --- Inject a throwaway SSH key so authentication can actually be tested ----
#
# Rather than unpack and repack the image, build a tiny second cpio holding
# just /root/.ssh/authorized_keys and prepend it to the compressed one. The
# kernel unpacks concatenated initramfs segments in order - the same mechanism
# early microcode loading uses - so this needs no decompression at all.
#
# Unpacking would also be actively harmful here: this script does not run as
# root, so `cpio -i` could not recreate /dev/console and the booted system
# would lose its console before /init ever mounts devtmpfs.
#
# -R 0:0 records root ownership in the archive regardless of who runs cpio,
# which matters because dropbear refuses an authorized_keys it does not see
# as root-owned.
echo "[+] Injecting test SSH key into initramfs..."
SSH_KEY="$WORK_DIR/testkey"
ssh-keygen -q -t ed25519 -N '' -f "$SSH_KEY" -C ram-os-boot-test
KEY_STAGE="$WORK_DIR/keystage"
mkdir -p "$KEY_STAGE/root/.ssh"
cp "$SSH_KEY.pub" "$KEY_STAGE/root/.ssh/authorized_keys"
chmod 700 "$KEY_STAGE/root" "$KEY_STAGE/root/.ssh"
chmod 600 "$KEY_STAGE/root/.ssh/authorized_keys"
(cd "$KEY_STAGE" && find . | cpio -H newc -o -R 0:0 2>/dev/null) > "$WORK_DIR/keys.cpio"
cat "$WORK_DIR/keys.cpio" "$INITRD" > "$WORK_DIR/initrd-auth.img"
INITRD="$WORK_DIR/initrd-auth.img"

SSH_OPTS=(
    -p "$SSH_PORT"
    -o StrictHostKeyChecking=no
    -o UserKnownHostsFile=/dev/null
    -o GlobalKnownHostsFile=/dev/null
    -o BatchMode=yes
    -o ConnectTimeout=10
    -o LogLevel=ERROR
)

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
    for _ in $(seq 1 10); do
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

    # The banner only proves the port is open. Actually log in with the
    # injected key and run commands: this covers key-only authentication,
    # /etc/passwd, the login shell, PATH, and that the ZFS userland works
    # over a real session rather than only on the console.
    local out="" rc=1
    for _ in $(seq 1 5); do
        if out=$(ssh "${SSH_OPTS[@]}" -i "$SSH_KEY" root@127.0.0.1 \
                    'id -u; zpool version; ip -V' 2>&1); then
            rc=0
            break
        fi
        sleep 3
    done
    if [ "$rc" -ne 0 ]; then
        echo "[!] FAIL ($nic): SSH key authentication failed"
        printf '%s\n' "$out" | sed 's/^/    /'
        echo "--- serial log tail ---"
        tail -40 "$log" 2>/dev/null || true
        exit 1
    fi
    printf '%s' "$out" | grep -qx '0' \
        || { echo "[!] FAIL ($nic): did not get a root shell (id -u):"; printf '%s\n' "$out" | sed 's/^/    /'; exit 1; }
    printf '%s' "$out" | grep -q 'zfs-' \
        || { echo "[!] FAIL ($nic): zpool unusable over SSH:"; printf '%s\n' "$out" | sed 's/^/    /'; exit 1; }
    printf '%s' "$out" | grep -qi 'iproute2' \
        || { echo "[!] FAIL ($nic): 'ip' on PATH is not iproute2:"; printf '%s\n' "$out" | sed 's/^/    /'; exit 1; }
    echo "[+] SSH login with injected key: root shell, zpool and iproute2 usable"

    # Key-only access is a headline security property, so assert the negative
    # too: without the key, authentication must be refused.
    if ssh "${SSH_OPTS[@]}" -o PubkeyAuthentication=no \
           -o PreferredAuthentications=password,keyboard-interactive \
           root@127.0.0.1 true 2>/dev/null; then
        echo "[!] FAIL ($nic): password authentication was accepted"
        exit 1
    fi
    echo "[+] password authentication correctly refused"

    kill "$QEMU_PID" 2>/dev/null || true
    wait "$QEMU_PID" 2>/dev/null || true
    QEMU_PID=""
    echo "[+] PASS: $nic"
}

run_boot_test virtio-net-pci
run_boot_test e1000e

echo ""
echo "=== ALL BOOT TESTS PASSED ==="
