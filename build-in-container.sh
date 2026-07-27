#!/bin/bash
# Containerized build for the RAM OS bundle.
#
# Runs create-ram-os.sh inside an Ubuntu 24.04 container so the bundle can be
# built on any distro (Fedora, Arch, ...) with podman or docker installed.
# The finished self-extracting installer is written to ./output/zfs-ram-boot.sh
# (or to the directory given as first argument).
#
# Usage:
#   sudo ./build-in-container.sh [output-dir]
#
# Environment:
#   CONTAINER_RUNTIME=podman|docker   force a specific runtime

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE_NAME="zfs-ram-os-builder"
OUTPUT_DIR="$(realpath -m "${1:-$SCRIPT_DIR/output}")"

# Pick a container runtime
if [ -n "${CONTAINER_RUNTIME:-}" ]; then
    RUNTIME="$CONTAINER_RUNTIME"
elif command -v podman &>/dev/null; then
    RUNTIME="podman"
elif command -v docker &>/dev/null; then
    RUNTIME="docker"
else
    echo "[!] Neither podman nor docker found."
    echo "    Fedora:        sudo dnf install podman"
    echo "    Ubuntu/Debian: sudo apt install podman   (or docker.io)"
    exit 1
fi

# The build creates device nodes (mknod) inside the initramfs. Rootless podman
# cannot do that at all, so re-exec with sudo for rootful podman. Rootful is
# necessary but NOT sufficient: podman drops CAP_MKNOD from its default set,
# so the run below also passes --cap-add=MKNOD. Without it mknod fails, the
# image ships with no device nodes, and programs run under `chroot` during the
# build create regular files at /dev/null and /dev/urandom instead - which also
# made every build byte-different.
if [ "$RUNTIME" = "podman" ] && [ "$EUID" -ne 0 ]; then
    echo "[i] Rootless podman cannot create device nodes; re-running with sudo..."
    exec sudo CONTAINER_RUNTIME=podman "$0" "$@"
fi

echo "[+] Using container runtime: $RUNTIME"

echo "[+] Building builder image ($IMAGE_NAME)..."
"$RUNTIME" build -t "$IMAGE_NAME" -f "$SCRIPT_DIR/Dockerfile" "$SCRIPT_DIR"

mkdir -p "$OUTPUT_DIR"

# Allocate a tty when we have one (whiptail/prompts); stay headless in CI
TTY_FLAGS=""
if [ -t 0 ] && [ -t 1 ]; then
    TTY_FLAGS="-it"
fi

# Build provenance for the /etc/ram-os-release manifest, and a fixed
# timestamp so identical inputs produce byte-identical bundles
GIT_REV=$(git -C "$SCRIPT_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)
SOURCE_DATE_EPOCH=$(git -C "$SCRIPT_DIR" log -1 --format=%ct 2>/dev/null || echo 0)

# :z relabels the mounts for SELinux hosts (Fedora); harmless elsewhere
echo "[+] Running build (output -> $OUTPUT_DIR, git $GIT_REV)..."
"$RUNTIME" run --rm $TTY_FLAGS \
    --cap-add=MKNOD \
    -v "$SCRIPT_DIR:/src:ro,z" \
    -v "$OUTPUT_DIR:/output:z" \
    -e OUTPUT_DIR=/output \
    -e GIT_REV="$GIT_REV" \
    -e SOURCE_DATE_EPOCH="$SOURCE_DATE_EPOCH" \
    "$IMAGE_NAME"

# Rootful podman writes as root; hand the artifacts (and the output dir
# itself, which mkdir -p may have created as root) back to the invoking user
if [ -n "${SUDO_UID:-}" ]; then
    chown "$SUDO_UID:${SUDO_GID:-$SUDO_UID}" "$OUTPUT_DIR" "$OUTPUT_DIR"/zfs-ram-boot.sh* 2>/dev/null || true
fi

echo ""
echo "[+] Done. Bundle: $OUTPUT_DIR/zfs-ram-boot.sh"
echo "    Deploy with:"
echo "      scp $OUTPUT_DIR/zfs-ram-boot.sh root@server:/tmp/"
echo "      ssh root@server 'chmod +x /tmp/zfs-ram-boot.sh && /tmp/zfs-ram-boot.sh'"
