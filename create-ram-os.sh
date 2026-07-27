#!/bin/bash
# -e: abort on any unhandled failure
# -u: an unset variable is a bug, not an empty string
# -o pipefail: a failing stage anywhere in a pipeline fails the build. Without
#              this the final "cpio | zstd" only reported zstd's status, so a
#              truncated archive could be packaged and shipped as if it were
#              complete.
set -euo pipefail

echo "=== Creating Minimal RAM System with BusyBox and Dropbear ==="

# Check if running as root
if [ "$EUID" -ne 0 ]; then
    echo "This script must be run as root"
    echo "Please run with: sudo $0"
    exit 1
fi

# Get the directory where this script is located
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The build always runs inside the Ubuntu builder container (see Dockerfile),
# which guarantees a predictable userland and kernel regardless of the host
# distro. Native builds are not supported.
if [ ! -f /.dockerenv ] && [ ! -f /run/.containerenv ]; then
    echo "[!] This script must run inside the builder container."
    echo "    Use: sudo ./build-in-container.sh"
    exit 1
fi

OUTPUT_DIR="${OUTPUT_DIR:-/output}"

# Configuration
# Kernel selection: KERNEL_VERSION env override, otherwise the newest kernel
# installed in the builder image (uname -r reports the host kernel here).
if [ -z "${KERNEL_VERSION:-}" ]; then
    KERNEL_VERSION=""
    for candidate in $(ls -1 /lib/modules 2>/dev/null | sort -V -r); do
        if [ -f "/boot/vmlinuz-$candidate" ]; then
            KERNEL_VERSION="$candidate"
            break
        fi
    done
fi
if [ -z "$KERNEL_VERSION" ] || [ ! -f "/boot/vmlinuz-$KERNEL_VERSION" ]; then
    echo "[!] No usable kernel found in the builder image"
    echo "    (need matching /boot/vmlinuz-<version> and /lib/modules/<version>)"
    exit 1
fi
KERNEL_IMAGE="/boot/vmlinuz-$KERNEL_VERSION"
CUSTOM_INITRAMFS="/tmp/minimal-ram-system.img"
PAYLOAD="/tmp/zfs-ram-payload.tar"
# Staging tree for the initramfs. Global so the EXIT trap can reclaim it
# (~160MB) when the build aborts part-way through.
STAGE_DIR=""

# debootstrap parses package metadata with either Perl or a compiled
# `pkgdetails` helper. The RAM OS ships no Perl, so we build pkgdetails from
# upstream source. It is pinned to an exact commit and checksum-verified:
# tracking a moving branch made builds non-reproducible and silently pulled
# unreviewed C into a root-privileged rescue image.
# To refresh: bump the commit, then update the sha256 to match.
PKGDETAILS_COMMIT="a4b034a6c4f5ccbabc0c7125133a2b7ca49c9e6f"
PKGDETAILS_SHA256="ba15df6f88286e5ef3d3857e04f7d3412fa90e1922ce46dddf69c4622d1b61ff"
PKGDETAILS_URL="https://salsa.debian.org/installer-team/base-installer/-/raw/$PKGDETAILS_COMMIT/pkgdetails.c"

# SSH public key injection moved to deployment time
# No SSH keys are hardcoded into the initramfs during build

# Function definitions - must be defined before use
# Colors for terminal output
RED='\033[0;31m'
YELLOW='\033[1;33m'
GREEN='\033[0;32m'
NC='\033[0m' # No Color

print_status() { echo -e "${GREEN}[+]${NC} $1"; }
print_warning() { echo -e "${YELLOW}[!]${NC} $1"; }
print_error() { echo -e "${RED}[!]${NC} $1"; }

# Every binary, library, module and data file copied into the image records
# its *source* path here. The identity manifest is then derived from these
# paths, so /etc/ram-os-packages.txt names the packages that are actually
# inside the image instead of everything installed in the builder container.
SOURCE_MANIFEST="$(mktemp)"
record_source() { printf '%s\n' "$@" >> "$SOURCE_MANIFEST"; }

# Find binary using whereis
find_binary() {
    local bin_name=$1
    local result
    result=$(whereis -b "$bin_name" 2>/dev/null | awk '{print $2}')
    if [ -n "$result" ] && [ -f "$result" ]; then
        echo "$result"
        return 0
    fi
    return 1
}

# Check dependencies
check_dependencies() {
    print_status "Checking dependencies..."
    
    local deps=("kexec-tools" "busybox-static" "dropbear-initramfs" "zfsutils-linux" \
                "parted" "util-linux" \
                "dosfstools" "e2fsprogs" \
                "apt" "dpkg" "debootstrap" "debconf" \
                "curl" "wget" "rsync" "zstd" \
                "systemd" "udev" "bc" "whiptail" \
                "iproute2" \
                "gcc" "libc6-dev")
    local missing=()
    
    for dep in "${deps[@]}"; do
        if ! dpkg-query -W -f='${Status}' "$dep" 2>/dev/null | grep -q "install ok installed"; then
            missing+=("$dep")
        fi
    done
    
    if [ ${#missing[@]} -gt 0 ]; then
        print_error "Missing packages in builder image: ${missing[*]}"
        print_error "Add them to the Dockerfile and rebuild the image."
        exit 1
    fi
}

# Get library dependencies for a binary.
#
# Returns non-zero if the linker cannot resolve every dependency. Previously a
# "libfoo.so => not found" line parsed to the literal string "not", silently
# failed the caller's -f test and was dropped without a word - packaging a
# binary that could not start at boot on a remote machine.
get_binary_libs() {
    local binary=$1
    local ldd_out

    # A non-zero exit means "not a dynamic executable" - true for static
    # binaries and shell scripts, and legitimately yields no libraries.
    if ! ldd_out=$(ldd "$binary" 2>/dev/null); then
        return 0
    fi

    if printf '%s\n' "$ldd_out" | grep -q 'not found'; then
        print_error "Unresolved shared libraries for $binary:"
        printf '%s\n' "$ldd_out" | grep 'not found' | sed 's/^/        /' >&2
        return 1
    fi

    # "libfoo.so => /path (0x..)" carries the path in $3; the bare loader line
    # "/lib64/ld-linux-x86-64.so.2 (0x..)" carries it in $1. linux-vdso.so.1
    # has no path at all and is correctly skipped by both rules.
    printf '%s\n' "$ldd_out" | awk '
        /=>/ && $3 ~ /^\// { print $3 }
        !/=>/ && $1 ~ /^\// { print $1 }
    ' | sort -u
}

# Copy every shared library a binary needs into the staged tree (the cwd).
# An unresolved or uncopyable library aborts the build rather than producing
# an initramfs that fails at boot.
copy_libs_for() {
    local binary=$1
    local libs lib

    if ! libs=$(get_binary_libs "$binary"); then
        return 1
    fi

    while IFS= read -r lib; do
        [ -n "$lib" ] || continue
        [ -f "$lib" ] || continue
        mkdir -p "./$(dirname "$lib")"
        if ! cp "$lib" "./$lib"; then
            print_error "Failed to copy library $lib (needed by $binary)"
            return 1
        fi
        record_source "$lib"
    done <<< "$libs"
}

# Create minimal initramfs
create_minimal_initramfs() {
    print_status "Creating minimal initramfs..."
    
    local temp_dir
    temp_dir=$(mktemp -d)
    STAGE_DIR="$temp_dir"
    cd "$temp_dir"
    
    # Create essential directory structure
    mkdir -p {bin,dev,etc,lib,lib64,proc,root,sbin,sys,tmp,usr/bin,usr/sbin,var/run,run,mnt,etc/dropbear,root/.ssh}
    chmod 1777 tmp
    
    # Create essential device nodes
    # These were previously created with "2>/dev/null || true", which hid the
    # fact that mknod needs CAP_MKNOD and podman drops it: no build ever had
    # device nodes. Programs run under `chroot` below then wrote regular files
    # to dev/null and dev/urandom, putting junk in the image and making every
    # build byte-different. Boot survived only because the kernel auto-mounts
    # devtmpfs over /dev.
    print_status "Creating device nodes..."
    local devspec
    for devspec in "console c 5 1" "null c 1 3" "zero c 1 5" \
                   "random c 1 8" "urandom c 1 9"; do
        # shellcheck disable=SC2086 # devspec is a deliberate argument list
        if ! mknod dev/$devspec; then
            print_error "mknod dev/${devspec%% *} failed - no CAP_MKNOD in this container."
            print_error "Build via ./build-in-container.sh, which passes --cap-add=MKNOD."
            return 1
        fi
    done
    mkdir -p dev/pts
    ln -s /proc/self/fd dev/fd 2>/dev/null || true
    
    # Find and copy BusyBox
    print_status "Setting up BusyBox..."
    local busybox_path
    busybox_path=$(find_binary "busybox") || busybox_path=""
    if [ -z "$busybox_path" ]; then
        print_error "BusyBox not found!"
        return 1
    fi
    
    print_status "Found BusyBox at: $busybox_path"
    cp "$busybox_path" bin/
    chmod +x bin/busybox
    record_source "$busybox_path"
    
    # Create symlinks for all BusyBox applets (skip existing and skip commands where we have better alternatives)
    print_status "Creating BusyBox symlinks..."
    cd bin
    # Skip wget and curl - we have GNU versions with proper TLS/SSL support
    # Skip sh - BusyBox ash has internal applets that override executables (breaks debootstrap)
    # Skip reboot/poweroff/halt - we have safe wrapper scripts in /sbin
    # Skip ip - BusyBox ip is a subset of iproute2 and cannot express the
    #   multi-route / IPv6 setups the deploy-time network_config.sh generates
    local skip_applets="wget curl sh reboot poweroff halt ip"
    for applet in $(./busybox --list); do
        if [ ! -e "$applet" ] && ! echo "$skip_applets" | grep -Fqw "$applet"; then
            ln -s busybox "$applet" 2>/dev/null || true
        fi
    done
    # Link /bin/sh to bash (not busybox) - BusyBox ash has internal wget that breaks TLS
    ln -sf /sbin/bash sh
    cd ..

    # Create /usr/bin symlinks for tools that debootstrap expects there
    mkdir -p usr/bin
    ln -sf /sbin/dpkg usr/bin/dpkg
    
    # Find and copy Dropbear
    print_status "Setting up Dropbear..."
    local dropbear_path
    dropbear_path=$(find_binary "dropbear") || dropbear_path=""
    local dropbearkey_path
    dropbearkey_path=$(find_binary "dropbearkey") || dropbearkey_path=""
    local dropbearconvert_path
    dropbearconvert_path=$(find_binary "dropbearconvert") || dropbearconvert_path=""
    
    if [ -z "$dropbear_path" ] || [ -z "$dropbearkey_path" ] || [ -z "$dropbearconvert_path" ]; then
        print_error "Dropbear tools not found! Need: dropbear, dropbearkey, dropbearconvert"
        print_error "Install with: apt install dropbear-bin"
        return 1
    fi
    
    print_status "Found dropbear at: $dropbear_path"
    print_status "Found dropbearkey at: $dropbearkey_path"
    
    cp "$dropbear_path" usr/bin/
    cp "$dropbearkey_path" usr/bin/
    chmod +x usr/bin/dropbear
    chmod +x usr/bin/dropbearkey
    record_source "$dropbear_path" "$dropbearkey_path"
    
    # Copy dropbearconvert (required for SSH key conversion)
    print_status "Found dropbearconvert at: $dropbearconvert_path"
    cp "$dropbearconvert_path" usr/bin/
    chmod +x usr/bin/dropbearconvert
    record_source "$dropbearconvert_path"
    
    # Copy dbclient (Dropbear's SSH client)
    local dbclient_path
    dbclient_path=$(find_binary "dbclient") || dbclient_path=""
    if [ -n "$dbclient_path" ]; then
        print_status "Found dbclient at: $dbclient_path"
        cp "$dbclient_path" usr/bin/
        chmod +x usr/bin/dbclient
        record_source "$dbclient_path"
        # Create ssh symlink for convenience
        ln -sf dbclient usr/bin/ssh
    else
        print_warning "dbclient not found, SSH client will not be available"
    fi
    
    # Copy ssh-keygen for key management in rescue scenarios
    local sshkeygen_path
    sshkeygen_path=$(find_binary "ssh-keygen") || sshkeygen_path=""
    if [ -n "$sshkeygen_path" ]; then
        print_status "Found ssh-keygen at: $sshkeygen_path"
        cp "$sshkeygen_path" usr/bin/
        chmod +x usr/bin/ssh-keygen
        record_source "$sshkeygen_path"
    else
        print_warning "ssh-keygen not found"
    fi
    
    # Copy sftp-server for scp/sftp file transfer support
    local sftp_server_path="/usr/lib/openssh/sftp-server"
    if [ -f "$sftp_server_path" ]; then
        print_status "Found sftp-server at: $sftp_server_path"
        mkdir -p usr/lib
        cp "$sftp_server_path" usr/lib/sftp-server
        chmod +x usr/lib/sftp-server
        record_source "$sftp_server_path"
        # Also copy libraries needed by sftp-server
        copy_libs_for "$sftp_server_path" || return 1
    else
        print_warning "sftp-server not found, scp transfers may not work"
    fi
    
    # Copy essential libraries
    print_status "Copying essential libraries..."
    
    # BusyBox and the dropbear tools are the system's lifeline: if any of their
    # libraries is missing the RAM OS is unreachable, so this is fatal.
    local core_bin
    for core_bin in "$busybox_path" "$dropbear_path" "$dropbearkey_path" \
                    "$dropbearconvert_path"; do
        copy_libs_for "$core_bin" || return 1
    done
    
    # Copy essential system binaries
    print_status "Copying essential system binaries..."
    
    # Critical binaries that MUST be present for the installation to work
    local critical_binaries=(
        "zpool" "zfs" "sgdisk" "debootstrap" "chroot"
    )
    
    # Complete list of binaries for ZFS installation
    local all_binaries=(
        # Kernel module utilities
        "modprobe" "insmod" "lsmod" "depmod"
        
        # ZFS tools (essential only, no testing tools)
        # NOTE: arc_summary/arcstat/dbufstat/zilstat are deliberately absent -
        # they are "#!/usr/bin/env python3" scripts and this is a minimal
        # rescue image with no Python (and no Perl). They were previously
        # packaged and could never run; the interpreter check below now makes
        # re-adding such a tool a build failure rather than dead weight.
        "zpool" "zfs" "zdb" "zgenhostid" "mount.zfs" "fsck.zfs"
        "zstreamdump"

        # Networking (iproute2 - BusyBox ip is too limited, see skip_applets)
        "ip"

        # Disk partitioning
        "sgdisk" "parted" "partprobe"
        "blkid" "lsblk" "findmnt"
        
        # Filesystem creation
        "mkfs.fat" "mkfs.vfat" "mkfs.ext4" "mkfs.ext3"
        
        # Package management (for debootstrap)
        "apt" "apt-get" "apt-cache" "dpkg" "dpkg-deb"
        "debootstrap"
        
        # GPG for package signature verification
        "gpg" "gpgv"
        
        # Download and transfer
        "curl" "wget" "rsync"
        
        # Archive tools
        "tar" "gzip" "gunzip" "bzip2" "bunzip2" "xz" "unxz" "zstd" "zstdcat"
        
        # System utilities
        "udevadm" "systemctl" "resolvectl" "chroot"
        "mount" "umount" "mountpoint" "swapon" "swapoff"
        
        # Text processing (not in BusyBox or needed explicitly)
        "bc"
        
        # User interface
        "whiptail"
        
        # Keyboard support
        "loadkeys"
        
        # System monitoring and editors
        "htop" "nano"
        
        # Shell
        "bash"
    )
    
    local missing_critical=()
    
    for bin in "${all_binaries[@]}"; do
        # PATH is /bin:/sbin:/usr/bin:/usr/sbin, so a BusyBox applet symlink in
        # /bin wins over a real binary copied to /sbin. Copying one anyway just
        # ships 2.2MB across 21 tools that nothing can reach - no script in the
        # image invokes any of them by absolute path. Skip them instead.
        if [ "$(readlink "bin/$bin" 2>/dev/null)" = "busybox" ]; then
            print_status "Skipping $bin (BusyBox applet already owns /bin/$bin)"
            continue
        fi
        local bin_path
        bin_path=$(find_binary "$bin") || bin_path=""
        if [ -n "$bin_path" ]; then
            print_status "Found $bin at: $bin_path"
            # sbin/ always exists (created above), so a failure here is a real
            # error - not something to paper over with a fallback and "|| true"
            if ! cp "$bin_path" sbin/; then
                print_error "Failed to copy $bin from $bin_path"
                return 1
            fi

            record_source "$bin_path"

            # Copy libraries for this binary too
            copy_libs_for "$bin_path" || return 1
        else
            # Check if this is a critical binary. An explicit loop rather than
            # a substring match on "${critical_binaries[*]}": that pattern
            # relies on quoting the right-hand side of =~ to defeat regex
            # interpretation, and would also match a partial name.
            local is_critical=0 crit
            for crit in "${critical_binaries[@]}"; do
                if [ "$crit" = "$bin" ]; then
                    is_critical=1
                    break
                fi
            done
            if [ "$is_critical" -eq 1 ]; then
                print_error "CRITICAL: $bin not found!"
                missing_critical+=("$bin")
            else
                print_warning "$bin not found (optional)"
            fi
        fi
    done
    
    # If critical binaries are missing, prompt user to install
    if [ ${#missing_critical[@]} -gt 0 ]; then
        echo ""
        print_error "The following critical binaries are missing:"
        for bin in "${missing_critical[@]}"; do
            echo "  - $bin"
        done
        echo ""
        print_error "Cannot continue without critical binaries."
        print_error "Add the providing packages to the Dockerfile and rebuild the image."
        exit 1
    fi
    
    # Create SSH directory structure (keys will be injected at runtime by installer)
    print_status "Creating SSH directory structure (keys injected at runtime)..."
    mkdir -p etc/dropbear
    
    # Copy kexec for embedded fallback (in case target system lacks kexec-tools)
    print_status "Copying kexec for embedded fallback..."
    local kexec_path
    kexec_path=$(find_binary "kexec") || kexec_path=""
    if [ -n "$kexec_path" ]; then
        cp "$kexec_path" sbin/kexec
        chmod +x sbin/kexec
        record_source "$kexec_path"
        print_status "kexec embedded at /sbin/kexec"
    else
        print_warning "kexec not found - embedded fallback will not be available"
    fi
    
    # Copy APT configuration for package management
    print_status "Copying APT configuration..."
    mkdir -p etc/apt etc/apt/sources.list.d etc/apt/trusted.gpg.d
    cp -r /etc/apt/sources.list* etc/apt/ 2>/dev/null || true
    cp -r /etc/apt/trusted.gpg* etc/apt/ 2>/dev/null || true
    
    # Copy keyrings for package verification
    mkdir -p usr/share/keyrings
    cp /usr/share/keyrings/*.gpg usr/share/keyrings/ 2>/dev/null || true
    record_source /usr/share/keyrings/ubuntu-archive-keyring.gpg
    
    # Create dpkg database structure
    mkdir -p var/lib/dpkg/{info,updates,triggers}
    mkdir -p var/lib/apt/lists
    mkdir -p var/cache/apt/archives
    touch var/lib/dpkg/status
    touch var/lib/dpkg/available
    
    print_status "APT configuration copied"
    
    # Copy debootstrap scripts and functions
    print_status "Copying debootstrap support files..."
    if [ -d /usr/share/debootstrap ]; then
        mkdir -p usr/share/debootstrap
        cp -r /usr/share/debootstrap/* usr/share/debootstrap/ 2>/dev/null || true
        record_source /usr/share/debootstrap/functions
        print_status "Debootstrap scripts copied"
    else
        print_warning "Debootstrap support files not found, will be downloaded at runtime"
    fi
    
    # Build and install pkgdetails for debootstrap (replaces Perl dependency)
    # debootstrap needs either Perl or pkgdetails to parse package metadata
    print_status "Building pkgdetails for debootstrap (avoids Perl dependency)..."
    local pkgdetails_dir
    pkgdetails_dir=$(mktemp -d)

    # -f makes an HTTP error page a failure instead of silently saving it as
    # C source and failing later inside gcc with a confusing message.
    if ! curl -fsSL "$PKGDETAILS_URL" -o "$pkgdetails_dir/pkgdetails.c"; then
        print_error "Failed to download pkgdetails.c from:"
        print_error "  $PKGDETAILS_URL"
        rm -rf "$pkgdetails_dir"
        exit 1
    fi

    # Verify the pinned checksum before compiling anything
    local pkgdetails_actual
    pkgdetails_actual=$(sha256sum "$pkgdetails_dir/pkgdetails.c" | awk '{print $1}')
    if [ "$pkgdetails_actual" != "$PKGDETAILS_SHA256" ]; then
        print_error "pkgdetails.c checksum mismatch - refusing to compile it."
        print_error "  expected: $PKGDETAILS_SHA256"
        print_error "  actual:   $pkgdetails_actual"
        print_error "  commit:   $PKGDETAILS_COMMIT"
        rm -rf "$pkgdetails_dir"
        exit 1
    fi
    print_status "pkgdetails.c verified (commit ${PKGDETAILS_COMMIT:0:12}, sha256 ok)"

    # Compile pkgdetails - try static first, fall back to dynamic
    if gcc -static -o "$pkgdetails_dir/pkgdetails" "$pkgdetails_dir/pkgdetails.c" 2>/dev/null; then
        print_status "pkgdetails compiled successfully (static)"
    elif gcc -o "$pkgdetails_dir/pkgdetails" "$pkgdetails_dir/pkgdetails.c" 2>/dev/null; then
        print_status "pkgdetails compiled successfully (dynamic)"
        # Copy required libraries for dynamic binary
        copy_libs_for "$pkgdetails_dir/pkgdetails" || return 1
    else
        print_error "Failed to compile pkgdetails - is gcc installed?"
        rm -rf "$pkgdetails_dir"
        exit 1
    fi
    
    # Install pkgdetails to the debootstrap lib directory
    mkdir -p usr/lib/debootstrap
    cp "$pkgdetails_dir/pkgdetails" usr/lib/debootstrap/
    chmod +x usr/lib/debootstrap/pkgdetails
    rm -rf "$pkgdetails_dir"
    print_status "pkgdetails installed to /usr/lib/debootstrap/"
    
    # Copy CA certificates for HTTPS support
    print_status "Copying CA certificates..."
    mkdir -p etc/ssl/certs usr/share/ca-certificates
    if [ -d /etc/ssl/certs ]; then
        cp -r /etc/ssl/certs/* etc/ssl/certs/ 2>/dev/null || true
    fi
    if [ -f /etc/ssl/certs/ca-certificates.crt ]; then
        cp /etc/ssl/certs/ca-certificates.crt etc/ssl/certs/ 2>/dev/null || true
        record_source /etc/ssl/certs/ca-certificates.crt
    fi
    if [ -d /usr/share/ca-certificates ]; then
        cp -r /usr/share/ca-certificates/* usr/share/ca-certificates/ 2>/dev/null || true
    fi
    print_status "CA certificates copied"
    
    # Create wgetrc to configure CA certificate path (wget needs this explicitly)
    echo "ca-certificate = /etc/ssl/certs/ca-certificates.crt" > etc/wgetrc
    print_status "wget configured with CA certificates"
    
    # Copy terminfo for terminal-based programs (htop, nano, etc.)
    print_status "Copying terminfo database..."
    if [ -d /usr/share/terminfo ]; then
        mkdir -p usr/share/terminfo
        # Copy essential terminal types
        for term_type in x/xterm x/xterm-256color l/linux v/vt100 v/vt220 s/screen; do
            term_dir=$(dirname "$term_type")
            mkdir -p "usr/share/terminfo/$term_dir"
            cp "/usr/share/terminfo/$term_type" "usr/share/terminfo/$term_type" 2>/dev/null || true
        done
        print_status "Terminfo database copied"
    fi
    
    # Copy minimal locale data for UTF-8 support
    print_status "Copying locale data..."
    mkdir -p usr/lib/locale
    if [ -d /usr/lib/locale/C.utf8 ]; then
        cp -r /usr/lib/locale/C.utf8 usr/lib/locale/
        print_status "C.utf8 locale copied"
    elif [ -d /usr/lib/locale/C.UTF-8 ]; then
        cp -r /usr/lib/locale/C.UTF-8 usr/lib/locale/
        print_status "C.UTF-8 locale copied"
    else
        print_warning "No C.utf8/C.UTF-8 locale found on host"
    fi
    
    # Copy keyboard/console setup files for German keyboard support
    print_status "Copying keyboard configuration..."
    if [ -d /etc/console-setup ]; then
        mkdir -p etc/console-setup
        cp /etc/console-setup/*.kmap.gz etc/console-setup/ 2>/dev/null || true
        cp /etc/console-setup/cached_setup_keyboard.sh etc/console-setup/ 2>/dev/null || true
        print_status "Console setup files copied"
    fi
    # /usr/share/console-setup is deliberately NOT copied: its contents exist
    # only to feed ckbcomp and kbdnames-maker, both Perl scripts that cannot
    # run in this image. /init loads keymaps from /etc/console-setup/*.kmap.gz
    # (copied above) instead. The interpreter check below caught this.
    
    # Embed installation script
    print_status "Embedding installation script..."
    local script_path="$SCRIPT_DIR/install_os.sh"
    # The ZFS installer is the documented primary workflow - a bundle without
    # it is broken, so refuse to build one rather than warn and continue.
    if [ ! -f "$script_path" ]; then
        print_error "Installation script not found at $script_path"
        return 1
    fi
    cp "$script_path" root/
    chmod +x root/install_os.sh
    print_status "Installation script embedded at /root/install_os.sh"
    
    # Copy kernel modules (minimal set)
    print_status "Copying kernel modules..."
    local modules_dir="./lib/modules/$KERNEL_VERSION"
    mkdir -p "$modules_dir"
    
    # First, find and copy ZFS modules from anywhere in the kernel modules tree
    print_status "Searching for ZFS modules..."
    local zfs_module_count=0
    
    # Find all ZFS-related modules (zfs, spl, zavl, etc.)
    while IFS= read -r -d '' module_file; do
        local rel_path="${module_file#/lib/modules/$KERNEL_VERSION/}"
        local dest_dir
        dest_dir="$modules_dir/$(dirname "$rel_path")"
        mkdir -p "$dest_dir"
        cp "$module_file" "$dest_dir/" 2>/dev/null && zfs_module_count=$((zfs_module_count + 1))
    done < <(find "/lib/modules/$KERNEL_VERSION" -type f \( -name "zfs.ko*" -o -name "spl.ko*" -o -name "zavl.ko*" -o -name "zcommon.ko*" -o -name "zlua.ko*" -o -name "znvpair.ko*" -o -name "zunicode.ko*" -o -name "zzstd.ko*" -o -name "icp.ko*" -o -name "fat.ko*" -o -name "vfat.ko*" -o -name "nls_*.ko*" \) -print0 2>/dev/null)
    
    if [ $zfs_module_count -gt 0 ]; then
        print_status "Found and copied $zfs_module_count ZFS module(s)"
    else
        print_warning "No ZFS modules found in /lib/modules/$KERNEL_VERSION"
        print_warning "Checking if ZFS is installed..."
        if command -v zpool &>/dev/null; then
            modinfo zfs 2>/dev/null | head -5 || true
        fi
    fi
    
    # Copy other essential modules from known paths.
    # Paths are preserved relative to /lib/modules/<ver> so that dependency
    # resolution against the host's modules.dep works below.
    local essential_modules=(
        "kernel/drivers/block"
        "kernel/drivers/nvme"
        "kernel/drivers/scsi"
        "kernel/drivers/net/ethernet"   # NIC drivers (e1000e, igb, ixgbe, r8169, tg3, ...)
        "kernel/drivers/net/phy"        # PHY drivers required by several NICs
        "kernel/drivers/net/hyperv"     # hv_netvsc (Hyper-V synthetic NIC)
        "kernel/drivers/hv"             # hv_vmbus, hv_utils (Hyper-V core)
    )

    local module_count=$zfs_module_count
    for module_path in "${essential_modules[@]}"; do
        local src_dir="/lib/modules/$KERNEL_VERSION/$module_path"
        if [ -d "$src_dir" ]; then
            local copied=0
            while IFS= read -r -d '' module_file; do
                local rel_path="${module_file#/lib/modules/$KERNEL_VERSION/}"
                mkdir -p "$modules_dir/$(dirname "$rel_path")"
                cp "$module_file" "$modules_dir/$rel_path" 2>/dev/null && copied=$((copied + 1))
            done < <(find "$src_dir" -type f \( -name "*.ko" -o -name "*.ko.*" \) -print0 2>/dev/null)
            if [ $copied -gt 0 ]; then
                print_status "Copied $copied module(s) from $module_path"
                module_count=$((module_count + copied))
            fi
        fi
    done

    # Hyper-V guest modules living outside the directories above
    # (keyboard, framebuffer/DRM console, PCI passthrough)
    local hv_count=0
    while IFS= read -r -d '' module_file; do
        local rel_path="${module_file#/lib/modules/$KERNEL_VERSION/}"
        mkdir -p "$modules_dir/$(dirname "$rel_path")"
        cp "$module_file" "$modules_dir/$rel_path" 2>/dev/null && hv_count=$((hv_count + 1))
    done < <(find "/lib/modules/$KERNEL_VERSION" -type f \( -name "hyperv*.ko*" -o -name "hyperv-keyboard.ko*" -o -name "pci-hyperv*.ko*" \) -print0 2>/dev/null)
    if [ $hv_count -gt 0 ]; then
        print_status "Copied $hv_count Hyper-V guest module(s)"
        module_count=$((module_count + hv_count))
    fi

    # Resolve module dependency closure via the host's modules.dep
    # (e.g. igb needs dca + i2c-algo-bit, ixgbe needs xfrm_algo + mdio)
    #
    # modules.dep is read once into a map and the closure resolved with a
    # worklist. The previous version re-scanned the entire ~4000-line
    # modules.dep with a fresh awk process for every staged module, on every
    # pass, repeating until a pass added nothing - hundreds of processes and
    # full-file scans to compute a transitive closure.
    local host_dep="/lib/modules/$KERNEL_VERSION/modules.dep"
    if [ -f "$host_dep" ]; then
        print_status "Resolving module dependency closure..."
        local -A dep_map=()
        local dep_line
        while IFS= read -r dep_line; do
            dep_map["${dep_line%%:*}"]="${dep_line#*:}"
        done < "$host_dep"

        # Seed the worklist with everything staged so far
        local -a worklist=()
        local rel_path
        while IFS= read -r rel_path; do
            worklist+=("$rel_path")
        done < <(cd "$modules_dir" && find . -type f -name "*.ko*" | sed 's|^\./||')

        local dep_count=0 item dep
        while [ ${#worklist[@]} -gt 0 ]; do
            item="${worklist[-1]}"
            unset 'worklist[-1]'
            # unquoted on purpose: the dep list is whitespace separated
            for dep in ${dep_map["$item"]:-}; do
                if [ ! -f "$modules_dir/$dep" ] && [ -f "/lib/modules/$KERNEL_VERSION/$dep" ]; then
                    mkdir -p "$modules_dir/$(dirname "$dep")"
                    cp "/lib/modules/$KERNEL_VERSION/$dep" "$modules_dir/$dep" 2>/dev/null || continue
                    worklist+=("$dep")
                    dep_count=$((dep_count + 1))
                fi
            done
        done
        if [ $dep_count -gt 0 ]; then
            print_status "Copied $dep_count dependency module(s)"
            module_count=$((module_count + dep_count))
        fi
    fi

    print_status "Total kernel modules copied: $module_count"

    # Record module sources for the manifest. Done here, before decompression
    # renames *.ko.zst to *.ko, so the paths still match the installed package.
    (cd "$modules_dir" && find . -type f -name "*.ko*" \
        | sed "s|^\./|/lib/modules/$KERNEL_VERSION/|") >> "$SOURCE_MANIFEST"

    # Decompress modules to ensure compatibility with BusyBox modprobe
    print_status "Ensuring modules are decompressed..."
    find "$modules_dir" -type f -name "*.ko.zst" -exec zstd -d --rm -q {} + 2>/dev/null || true
    find "$modules_dir" -type f -name "*.ko.gz" -exec gzip -d {} + 2>/dev/null || true
    find "$modules_dir" -type f -name "*.ko.xz" -exec xz -d {} + 2>/dev/null || true
    
    # Verify ZFS modules are present
    local zfs_modules_found
    zfs_modules_found=$(find "$modules_dir" \( -name "zfs.ko*" -o -name "spl.ko*" \) 2>/dev/null | wc -l)
    if [ $zfs_modules_found -gt 0 ]; then
        print_status "ZFS modules verified: $zfs_modules_found core module(s) found"
    else
        print_error "CRITICAL: No ZFS modules found! ZFS will not work."
        print_error "Ensure the builder image installs linux-modules-extra for the kernel."
        exit 1
    fi
    
    # Generate modules.dep/modules.alias for the staged tree. These drive both
    # modprobe and the PCI-modalias autoload in /init, so a failure here means
    # NICs silently do not come up on a remote machine.
    #
    # The old guard tested for depmod *inside the staged tree* while actually
    # invoking the builder's depmod, and hid every error behind "|| true".
    if ! command -v depmod >/dev/null 2>&1; then
        print_error "depmod not found in the builder image (package: kmod)"
        return 1
    fi
    print_status "Generating module dependencies..."
    local depmod_err="/tmp/ramos-depmod.err"
    if ! depmod -b "." "$KERNEL_VERSION" 2>"$depmod_err"; then
        print_error "depmod failed - module autoloading would be broken at boot:"
        tail -5 "$depmod_err" | sed 's/^/        /' >&2
        rm -f "$depmod_err"
        return 1
    fi
    # Shipping a module subset makes depmod warn about unresolved symbols;
    # that is expected, so surface a count rather than the whole wall of text.
    if [ -s "$depmod_err" ]; then
        print_warning "depmod emitted $(wc -l < "$depmod_err") warning(s) (expected for a module subset)"
    fi
    rm -f "$depmod_err"
    if [ ! -s "$modules_dir/modules.dep" ]; then
        print_error "modules.dep is missing or empty after depmod"
        return 1
    fi

    # Copy NIC firmware needed by bundled drivers. Intel NICs need none;
    # Realtek (r8169) and Broadcom (tg3, bnx2, bnx2x) load blobs from
    # /lib/firmware. The kernel loads .zst-compressed firmware directly.
    print_status "Copying NIC firmware..."
    local fw_families=0
    for fw_family in rtl_nic tigon bnx2 bnx2x; do
        for fw_src in "/lib/firmware/$fw_family" "/usr/lib/firmware/$fw_family"; do
            if [ -d "$fw_src" ]; then
                mkdir -p "lib/firmware/$fw_family"
                cp -r "$fw_src"/. "lib/firmware/$fw_family/" 2>/dev/null && fw_families=$((fw_families + 1))
                break
            fi
        done
    done
    if [ $fw_families -gt 0 ]; then
        print_status "NIC firmware copied ($fw_families families)"
    else
        print_warning "No NIC firmware found on build host - Realtek/Broadcom NICs may not work"
    fi
    
    # Create init script with DHCP/dynamic networking
    print_status "Creating init script..."

    # The init and supervision scripts live in initramfs/ (real files so they
    # can be shellcheck-ed and reviewed as code)
    cp "$SCRIPT_DIR/initramfs/init" init
    chmod +x init
    cp "$SCRIPT_DIR/initramfs/inittab" etc/inittab
    cp "$SCRIPT_DIR/initramfs/dropbear-run" sbin/dropbear-run
    cp "$SCRIPT_DIR/initramfs/ramos-shutdown" sbin/ramos-shutdown
    chmod +x sbin/dropbear-run sbin/ramos-shutdown

    # Create safe reboot/poweroff wrappers that run the shared shutdown
    # cleanup before forcing the action (override the BusyBox applets)
    print_status "Creating safe reboot/poweroff scripts..."

    cat > sbin/reboot << 'REBOOT_SCRIPT'
#!/bin/sh
# Safe reboot for RAM OS - exports ZFS, syncs and unmounts, then reboots
echo "Initiating safe reboot..."
/sbin/ramos-shutdown
echo "Rebooting..."
busybox reboot -f
REBOOT_SCRIPT
    chmod +x sbin/reboot

    cat > sbin/poweroff << 'POWEROFF_SCRIPT'
#!/bin/sh
# Safe poweroff for RAM OS - exports ZFS, syncs and unmounts, then powers off
echo "Initiating safe poweroff..."
/sbin/ramos-shutdown
echo "Powering off..."
busybox poweroff -f
POWEROFF_SCRIPT
    chmod +x sbin/poweroff
    
    # Also provide halt
    ln -sf poweroff sbin/halt
    
    # Create essential symlinks
    if [ ! -e sbin/init ]; then
        ln -s ../init sbin/init
    fi
    
    # Ensure /bin/bash exists for scripts and as default shell
    if [ ! -e bin/bash ]; then
        if [ -f sbin/bash ]; then
            ln -sf ../sbin/bash bin/bash
        elif [ -f usr/bin/bash ]; then
            ln -sf ../usr/bin/bash bin/bash
        fi
    fi
    # Verify bash exists, fall back to sh if not
    if [ ! -e bin/bash ]; then
        print_warning "bash not found, using /bin/sh as default shell"
        DEFAULT_SHELL="/bin/sh"
    else
        DEFAULT_SHELL="/bin/bash"
    fi
    
    # Create basic etc files (use bash as default shell for proper profile sourcing)
    echo "root:x:0:0:root:/root:$DEFAULT_SHELL" > etc/passwd
    echo "root:x:0:" > etc/group
    echo "127.0.0.1 localhost" > etc/hosts
    
    # Create /etc/shells (required for restricted shells/dropbear)
    echo "/bin/sh" > etc/shells
    echo "/bin/bash" >> etc/shells
    
    # Ensure strict permissions for restricted-login environments
    chmod 700 root
    mkdir -p root/.ssh
    chmod 700 root/.ssh
    
    # Create /etc/profile with environment for SSH sessions
    cat > etc/profile << 'PROFILE'
# Environment for RAM OS
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
export HOME=/root
export LANG=C.utf8
export LC_ALL=C.utf8
export TERM=xterm-256color
export INPUTRC=/etc/inputrc
export NCURSES_NO_UTF8_ACS=1
export LD_LIBRARY_PATH=/lib:/usr/lib:/lib64:/usr/lib64

# Source user profile if exists
[ -f ~/.profile ] && . ~/.profile
PROFILE

    # Create /etc/inputrc for nice readline behavior
    cat > etc/inputrc << 'INPUTRC'
# Allow 8-bit input/output
set meta-flag on
set input-meta on
set output-meta on
set convert-meta off

# Common shortcuts
"\e[5~": history-search-backward
"\e[6~": history-search-forward
"\e[3~": delete-char
"\e[2~": quoted-insert
"\e[A": history-search-backward
"\e[B": history-search-forward
INPUTRC

    # Create /root/.bashrc for nice prompt and aliases
    cat > root/.bashrc << 'BASHRC'
# Source global definitions
if [ -f /etc/bash.bashrc ]; then
    . /etc/bash.bashrc
fi

# Enable color support
if [ -x /usr/bin/dircolors ]; then
    test -r ~/.dircolors && eval "$(dircolors -b ~/.dircolors)" || eval "$(dircolors -b)"
    alias ls='ls --color=auto'
    alias grep='grep --color=auto'
fi

# Nice colored prompt
# [green user]@[blue host]:[yellow path] $
export PS1='\[\033[01;32m\]\u@ram-os\[\033[00m\]:\[\033[01;34m\]\w\[\033[00m\]\$ '

# Aliases
alias ll='ls -alF'
alias la='ls -A'
alias l='ls -CF'
alias install='/root/install_os.sh'
BASHRC
    
    # Note: SSH authorized_keys will be injected during deployment, not at build time

    # Every staged script must have an interpreter that exists in the image.
    # This is a minimal rescue image with no Python and no Perl, yet four ZFS
    # tools shipped as "#!/usr/bin/env python3" and could never run. Making
    # this a build failure stops that class of dead weight coming back.
    print_status "Validating script interpreters..."
    local bad_interp=0 script_file shebang prog
    local -a interp_parts
    while IFS= read -r script_file; do
        IFS= read -r shebang < "$script_file" || continue
        case "$shebang" in "#!"*) ;; *) continue ;; esac
        read -ra interp_parts <<< "${shebang#\#!}"
        prog="${interp_parts[0]:-}"
        [ -n "$prog" ] || continue

        if [ "$(basename "$prog")" = "env" ]; then
            # "#!/usr/bin/env python3" - the real dependency is the argument,
            # resolved against the image's PATH rather than an absolute path.
            prog="${interp_parts[1]:-}"
            [ -n "$prog" ] || continue
            if [ ! -e "./bin/$prog" ] && [ ! -e "./sbin/$prog" ] \
               && [ ! -e "./usr/bin/$prog" ] && [ ! -e "./usr/sbin/$prog" ]; then
                print_error "  ${script_file#./} needs '$prog' (via env) - not in the image"
                bad_interp=1
            fi
        elif [ ! -e ".$prog" ] && [ ! -L ".$prog" ]; then
            print_error "  ${script_file#./} needs '$prog' - not in the image"
            bad_interp=1
        fi
    done < <(find . -path ./lib/modules -prune -o -path ./lib/firmware -prune \
                    -o -type f -perm -u+x -print)
    if [ $bad_interp -ne 0 ]; then
        print_error "Staged scripts reference interpreters that are not packaged."
        return 1
    fi
    print_status "Script interpreters validated"

    # Create initramfs with zstd compression (fast and good ratio)
    # Build-time smoke tests: run key binaries inside the assembled tree via
    # chroot. The ldd-based library harvesting cannot see dlopen'd libraries,
    # so this catches a broken initramfs at build time instead of at boot on
    # a remote machine.
    print_status "Running chroot smoke tests on assembled initramfs..."
    local smoke_failed=0

    # Pass 1 - linkage sweep. Every packaged binary must at least get past the
    # dynamic linker. A usage error or non-zero exit is fine; we fail only on
    # loader errors, which is exactly the breakage ldd-based harvesting cannot
    # see. A binary that is absent was already reported as optional (or caught
    # by the critical-binary check), so it is skipped rather than failed here.
    local smoke_bin smoke_out
    local smoke_binaries=(
        /bin/busybox /bin/bash
        /sbin/zpool /sbin/zfs /sbin/zdb /sbin/zgenhostid /sbin/mount.zfs
        /sbin/curl /sbin/wget /sbin/rsync /sbin/ip
        /sbin/debootstrap /sbin/apt-get /sbin/gpgv
        /sbin/sgdisk /sbin/parted /sbin/blkid /sbin/mkfs.ext4 /sbin/mkfs.fat
        /sbin/whiptail /sbin/nano /sbin/htop /sbin/kexec
        /usr/bin/dropbear /usr/bin/dropbearkey /usr/bin/dropbearconvert
        /usr/bin/dbclient /usr/bin/ssh-keygen /usr/lib/sftp-server
        /usr/lib/debootstrap/pkgdetails
    )
    for smoke_bin in "${smoke_binaries[@]}"; do
        if [ ! -e ".$smoke_bin" ] && [ ! -L ".$smoke_bin" ]; then
            print_warning "smoke test skipped: $smoke_bin not packaged"
            continue
        fi
        smoke_out=$(chroot . "$smoke_bin" --version 2>&1 </dev/null || true)
        if printf '%s' "$smoke_out" \
            | grep -qE 'error while loading shared libraries|cannot open shared object'; then
            print_error "smoke test failed: $smoke_bin cannot load its libraries"
            printf '%s\n' "$smoke_out" | head -2 | sed 's/^/        /' >&2
            smoke_failed=1
        fi
    done

    # Pass 2 - behavioural checks. These must produce correct output, not just
    # link. The "|| true" inside each pipeline is required: these tools exit
    # non-zero while still printing what we assert on, and pipefail would
    # otherwise turn a passing check into a build failure.
    chroot . /bin/busybox true 2>/dev/null || { print_error "smoke test failed: busybox"; smoke_failed=1; }
    chroot . /bin/bash -c true 2>/dev/null || { print_error "smoke test failed: bash"; smoke_failed=1; }
    { chroot . /usr/bin/dropbear -V 2>&1 || true; } | grep -qi dropbear \
        || { print_error "smoke test failed: dropbear"; smoke_failed=1; }
    # zpool without /dev/zfs prints "ZFS modules cannot be auto-loaded" - that
    # still proves the binary and all its shared libraries load correctly
    { chroot . /sbin/zpool version 2>&1 || true; } | grep -qE 'zfs-|ZFS modules' \
        || { print_error "smoke test failed: zpool"; smoke_failed=1; }
    { chroot . /sbin/zfs version 2>&1 || true; } | grep -qE 'zfs-|ZFS modules' \
        || { print_error "smoke test failed: zfs"; smoke_failed=1; }
    chroot . /sbin/curl --version >/dev/null 2>&1 || { print_error "smoke test failed: curl"; smoke_failed=1; }
    { chroot . /sbin/debootstrap --version 2>&1 || true; } | grep -qi debootstrap \
        || { print_error "smoke test failed: debootstrap"; smoke_failed=1; }
    # `ip` must resolve to iproute2, not the BusyBox applet: the deploy-time
    # network_config.sh uses syntax BusyBox ip does not implement.
    { chroot . ip -V 2>&1 || true; } | grep -qi iproute2 \
        || { print_error "smoke test failed: 'ip' on PATH is not iproute2"; smoke_failed=1; }
    # Key generation must actually work: dropbear-run generates a host key when
    # none was injected at deploy time, and ssh-keygen is advertised as a tool.
    chroot . /usr/bin/dropbearkey -t ed25519 -f /tmp/smoke_dbkey >/dev/null 2>&1 \
        || { print_error "smoke test failed: dropbearkey cannot generate a host key"; smoke_failed=1; }
    chroot . /usr/bin/ssh-keygen -q -t ed25519 -N '' -f /tmp/smoke_key </dev/null >/dev/null 2>&1 \
        || { print_error "smoke test failed: ssh-keygen cannot generate a key"; smoke_failed=1; }
    rm -f tmp/smoke_dbkey tmp/smoke_key tmp/smoke_key.pub

    if [ $smoke_failed -ne 0 ]; then
        print_error "Chroot smoke tests failed - this initramfs would be broken at boot"
        exit 1
    fi
    print_status "Chroot smoke tests passed"

    # Identity manifest so a booted RAM OS can report exactly what it is
    print_status "Writing ram-os-release manifest..."
    local build_date
    build_date=$(date -u -d "@${SOURCE_DATE_EPOCH:-$(date +%s)}" +%Y-%m-%dT%H:%M:%SZ)
    cat > etc/ram-os-release << MANIFEST
RAM_OS_BUILD_DATE="$build_date"
RAM_OS_KERNEL="$KERNEL_VERSION"
RAM_OS_GIT_REV="${GIT_REV:-unknown}"
MANIFEST
    # Resolve the files we actually staged back to their Ubuntu packages. This
    # previously ran a bare `dpkg-query -W`, which listed everything installed
    # in the builder container (gcc, linux-image, ...) and so described the
    # build environment rather than the image the user is holding.
    print_status "Deriving package manifest from staged files..."
    local staged_pkgs
    # dpkg records paths in a form that often differs from what we harvest,
    # inconsistently and in both directions: zfsutils-linux records
    # /sbin/zpool while whereis reports /usr/sbin/zpool, and libzfs4linux
    # records /lib/x86_64-linux-gnu/libzfs.so.4.1.0 while ldd reports the
    # /usr/lib symlink libzfs.so.4. Matching on the harvested path alone
    # resolved almost nothing. So offer dpkg every plausible form of each
    # path - as-is, fully resolved, and with the /usr prefix toggled - and
    # let it match whichever one it knows.
    local cand_file src real
    cand_file=$(mktemp)
    while IFS= read -r src; do
        [ -n "$src" ] || continue
        printf '%s\n' "$src" >> "$cand_file"
        real=$(realpath -q "$src" 2>/dev/null) || real=""
        [ -n "$real" ] || continue
        printf '%s\n' "$real" >> "$cand_file"
        case "$real" in
            /usr/*) printf '%s\n' "${real#/usr}" >> "$cand_file" ;;
            *)      printf '%s\n' "/usr$real"    >> "$cand_file" ;;
        esac
    done < "$SOURCE_MANIFEST"

    # Absorbed failures, all load-bearing under `set -o pipefail`:
    #  - dpkg -S exits non-zero when a path is owned by no package (the
    #    compiled pkgdetails, the generated scripts, every candidate form
    #    that happens not to exist)
    #  - the grep filters can legitimately match nothing
    # The package-name grep is the backstop: only well-formed Debian package
    # names survive, so no junk token reaches dpkg-query. `cut -d: -f1` also
    # strips the arch qualifier from entries like "libc6:amd64".
    staged_pkgs=$( { sort -u "$cand_file" \
        | { xargs -r dpkg -S 2>/dev/null || true; } \
        | grep -v '^diversion ' \
        | cut -d: -f1 | tr ',' '\n' | tr -d ' ' \
        | grep -E '^[a-z0-9][a-z0-9+.-]+$' \
        | sort -u; } || true )
    rm -f "$cand_file"

    {
        echo "# Packages providing the contents of this RAM OS image."
        echo "# Derived from the files actually staged into the initramfs -"
        echo "# not from the packages installed in the builder container."
        echo "#"
        echo "# kernel: $KERNEL_VERSION"
        if [ -n "$staged_pkgs" ]; then
            # Unquoted on purpose: this is a whitespace-separated package list.
            # dpkg-query exits non-zero if any single name is unknown while
            # still printing the rest, so the failure is absorbed.
            # shellcheck disable=SC2086
            dpkg-query -W -f '${Package} ${Version}\n' $staged_pkgs 2>/dev/null | sort || true
        fi
    } > etc/ram-os-packages.txt
    print_status "Manifest lists $(grep -vc '^#' etc/ram-os-packages.txt || true) package(s) actually in the image"

    # The smoke tests above run programs that write to /dev/null and read
    # /dev/urandom inside the staged tree. If those are not real device nodes
    # the writes land as regular files - junk in the image, and random content
    # that makes every build byte-different. Assert before packing.
    local devnode
    for devnode in console null zero random urandom; do
        if [ ! -c "dev/$devnode" ]; then
            print_error "dev/$devnode is not a character device (mknod silently failed?)"
            return 1
        fi
    done
    print_status "Device nodes verified"

    # Reproducible image: clamp mtimes and use stable ordering so identical
    # inputs produce a byte-identical initramfs
    print_status "Creating initramfs image with zstd compression..."
    if [ -n "${SOURCE_DATE_EPOCH:-}" ]; then
        find . -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} + 2>/dev/null || true
    fi
    # cpio's stderr is captured rather than discarded: silencing the "N blocks"
    # progress line also silenced the actual error message when it failed.
    local staged_count packed_count
    local cpio_err="/tmp/ramos-cpio.err"
    staged_count=$(find . | wc -l)
    if ! find . | LC_ALL=C sort \
            | cpio --reproducible -H newc -o 2>"$cpio_err" \
            | zstd -19 > "$CUSTOM_INITRAMFS"; then
        print_error "Failed to create the initramfs archive:"
        tail -5 "$cpio_err" | sed 's/^/        /' >&2
        rm -f "$cpio_err"
        return 1
    fi
    rm -f "$cpio_err"

    # Verify the archive round-trips and contains every staged entry. pipefail
    # now catches a mid-pipeline failure, but a short read that still exited 0
    # would otherwise ship as a valid-looking, truncated image.
    packed_count=$(zstdcat "$CUSTOM_INITRAMFS" | cpio -t 2>/dev/null | wc -l)
    if [ "$packed_count" -ne "$staged_count" ]; then
        print_error "Initramfs is incomplete: staged $staged_count entries, archived $packed_count"
        return 1
    fi
    print_status "Initramfs verified: $packed_count entries archived"

    local size
    size=$(du -h "$CUSTOM_INITRAMFS" | cut -f1)
    print_status "Minimal initramfs created: $CUSTOM_INITRAMFS ($size)"
    
    # Cleanup
    cd /
    rm -rf "$temp_dir"
}

# Verify the finished self-extracting bundle end to end: the checksum baked
# into the header must match the payload, and the payload must contain the
# kernel and initramfs.
#
# This replaces a "test_initramfs" that re-extracted the image only to confirm
# three files existed - strictly weaker than the chroot smoke tests and the
# archive entry-count check that now run during staging - and which left the
# caller's cwd at / as a side effect.
verify_bundle() {
    local bundle=$1
    print_status "Verifying self-extracting bundle..."

    local start expected actual
    start=$(awk '/^__ARCHIVE_START__$/{print NR + 1; exit}' "$bundle")
    if [ -z "$start" ]; then
        print_error "No __ARCHIVE_START__ marker in $bundle"
        return 1
    fi

    expected=$(awk -F'"' '/^PAYLOAD_SHA256=/{print $2; exit}' "$bundle")
    actual=$(tail -n "+$start" "$bundle" | sha256sum | awk '{print $1}')
    if [ -z "$expected" ] || [ "$expected" != "$actual" ]; then
        print_error "Bundle header checksum does not match its payload"
        print_error "  header: ${expected:-<missing>}"
        print_error "  actual: $actual"
        return 1
    fi

    local listing
    listing=$(tail -n "+$start" "$bundle" | tar -tf - 2>/dev/null) || {
        print_error "Bundle payload is not a readable tar archive"
        return 1
    }
    if ! printf '%s\n' "$listing" | grep -q "vmlinuz-$KERNEL_VERSION"; then
        print_error "Kernel vmlinuz-$KERNEL_VERSION missing from bundle payload"
        return 1
    fi
    if ! printf '%s\n' "$listing" | grep -q "$(basename "$CUSTOM_INITRAMFS")"; then
        print_error "Initramfs missing from bundle payload"
        return 1
    fi

    print_status "Bundle verified: header checksum matches, kernel + initramfs present"
}

# Main execution
main() {
    check_dependencies
    create_minimal_initramfs
    
    # Create self-extracting installer
    print_status "Creating self-extracting installer..."
    print_status "Kernel: $KERNEL_IMAGE"
    print_status "Initramfs: $CUSTOM_INITRAMFS"
    
    local INSTALLER_OUTPUT="/tmp/zfs-ram-boot.sh"

    # Build the payload archive first so its checksum can be embedded into
    # the installer header (no compression - initramfs is already zstd)
    tar -cf "$PAYLOAD" \
        ${SOURCE_DATE_EPOCH:+--mtime="@$SOURCE_DATE_EPOCH"} \
        --owner=0 --group=0 --numeric-owner \
        -C /boot "$(basename $KERNEL_IMAGE)" \
        -C /tmp "$(basename $CUSTOM_INITRAMFS)"
    local payload_sha
    payload_sha=$(sha256sum "$PAYLOAD" | awk '{print $1}')
    print_status "Payload sha256: $payload_sha"

    # Deploy-time installer logic lives in deploy/bootstrap-header.sh
    # (a real file so it can be shellcheck-ed and reviewed as code);
    # inject the payload checksum into its placeholder
    sed "s/^PAYLOAD_SHA256=.*/PAYLOAD_SHA256=\"$payload_sha\"/" \
        "$SCRIPT_DIR/deploy/bootstrap-header.sh" > "$INSTALLER_OUTPUT"
    cat "$PAYLOAD" >> "$INSTALLER_OUTPUT"
    rm -f "$PAYLOAD"

    chmod +x "$INSTALLER_OUTPUT"
    local installer_size
    installer_size=$(du -h "$INSTALLER_OUTPUT" | cut -f1)
    print_status "Self-extracting installer created: $INSTALLER_OUTPUT ($installer_size)"

    # Export the bundle, then validate the artifact the user actually receives
    if [ "$OUTPUT_DIR" != "$(dirname "$INSTALLER_OUTPUT")" ]; then
        mkdir -p "$OUTPUT_DIR"
        cp "$INSTALLER_OUTPUT" "$OUTPUT_DIR/"
        INSTALLER_OUTPUT="$OUTPUT_DIR/$(basename "$INSTALLER_OUTPUT")"
    fi
    if ! verify_bundle "$INSTALLER_OUTPUT"; then
        print_error "Bundle verification failed"
        exit 1
    fi
    # Sidecar checksum for manual verification after download
    (cd "$(dirname "$INSTALLER_OUTPUT")" && sha256sum "$(basename "$INSTALLER_OUTPUT")" > "$(basename "$INSTALLER_OUTPUT").sha256")
    echo ""
    echo "=== BUILD SUCCESS ==="
    echo "Kernel version: $KERNEL_VERSION"
    echo ""
    echo "Bundle created:"
    echo "  $INSTALLER_OUTPUT ($installer_size)"
    echo ""
    echo "=== DEPLOYMENT ==="
    echo "Copy the bundle to your target server, then:"
    echo "  scp zfs-ram-boot.sh root@server:/tmp/"
    echo "  ssh root@server 'chmod +x /tmp/zfs-ram-boot.sh && /tmp/zfs-ram-boot.sh'"
    echo ""
}

# Cleanup
cleanup() {
    cd / 2>/dev/null || true
    rm -f "$CUSTOM_INITRAMFS" "$PAYLOAD" "$SOURCE_MANIFEST" 2>/dev/null || true
    [ -n "$STAGE_DIR" ] && rm -rf "$STAGE_DIR" 2>/dev/null || true
    return 0
}

trap cleanup EXIT
main "$@"