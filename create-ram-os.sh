#!/bin/bash
set -e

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
SSH_PORT="22"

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

# Locate SSH host keys
DROPBEAR_KEY_DIR="/etc/dropbear"
OPENSSH_KEY_DIR="/etc/ssh"

# Find binary using whereis
find_binary() {
    local bin_name=$1
    local result=$(whereis -b "$bin_name" 2>/dev/null | awk '{print $2}')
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

# Get library dependencies for a binary
get_binary_libs() {
    local binary=$1
    ldd "$binary" 2>/dev/null | awk '
        /=>/ {print $3}
        /\// && !/=>/ {print $1}
    ' | grep -v "^(" | sort -u
}

# Create minimal initramfs
create_minimal_initramfs() {
    print_status "Creating minimal initramfs..."
    
    local temp_dir=$(mktemp -d)
    cd "$temp_dir"
    
    # Create essential directory structure
    mkdir -p {bin,dev,etc,lib,lib64,proc,root,sbin,sys,tmp,usr/bin,usr/sbin,var/run,run,mnt,etc/dropbear,root/.ssh}
    chmod 1777 tmp
    
    # Create essential device nodes
    print_status "Creating device nodes..."
    mknod dev/console c 5 1 2>/dev/null || true
    mknod dev/null c 1 3 2>/dev/null || true
    mknod dev/zero c 1 5 2>/dev/null || true
    mkdir -p dev/pts
    ln -s /proc/self/fd dev/fd 2>/dev/null || true
    
    # Find and copy BusyBox
    print_status "Setting up BusyBox..."
    local busybox_path=$(find_binary "busybox")
    if [ -z "$busybox_path" ]; then
        print_error "BusyBox not found!"
        return 1
    fi
    
    print_status "Found BusyBox at: $busybox_path"
    cp "$busybox_path" bin/
    chmod +x bin/busybox
    
    # Create symlinks for all BusyBox applets (skip existing and skip commands where we have better alternatives)
    print_status "Creating BusyBox symlinks..."
    cd bin
    # Skip wget and curl - we have GNU versions with proper TLS/SSL support
    # Skip sh - BusyBox ash has internal applets that override executables (breaks debootstrap)
    # Skip reboot/poweroff/halt - we have safe wrapper scripts in /sbin
    local skip_applets="wget curl sh reboot poweroff halt"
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
    local dropbear_path=$(find_binary "dropbear")
    local dropbearkey_path=$(find_binary "dropbearkey")
    local dropbearconvert_path=$(find_binary "dropbearconvert")
    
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
    
    # Copy dropbearconvert (required for SSH key conversion)
    print_status "Found dropbearconvert at: $dropbearconvert_path"
    cp "$dropbearconvert_path" usr/bin/
    chmod +x usr/bin/dropbearconvert
    
    # Copy dbclient (Dropbear's SSH client)
    local dbclient_path=$(find_binary "dbclient")
    if [ -n "$dbclient_path" ]; then
        print_status "Found dbclient at: $dbclient_path"
        cp "$dbclient_path" usr/bin/
        chmod +x usr/bin/dbclient
        # Create ssh symlink for convenience
        ln -sf dbclient usr/bin/ssh
    else
        print_warning "dbclient not found, SSH client will not be available"
    fi
    
    # Copy ssh-keygen for key management in rescue scenarios
    local sshkeygen_path=$(find_binary "ssh-keygen")
    if [ -n "$sshkeygen_path" ]; then
        print_status "Found ssh-keygen at: $sshkeygen_path"
        cp "$sshkeygen_path" usr/bin/
        chmod +x usr/bin/ssh-keygen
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
        # Also copy libraries needed by sftp-server
        for lib in $(get_binary_libs "$sftp_server_path"); do
            if [ -f "$lib" ]; then
                mkdir -p "$(dirname "./$lib")"
                cp "$lib" "./$lib" 2>/dev/null || true
            fi
        done
    else
        print_warning "sftp-server not found, scp transfers may not work"
    fi
    
    # Copy essential libraries
    print_status "Copying essential libraries..."
    
    # Get libraries for BusyBox
    for lib in $(get_binary_libs "$busybox_path"); do
        if [ -f "$lib" ]; then
            mkdir -p "./$(dirname "$lib")"
            cp "$lib" "./$lib" 2>/dev/null || print_warning "Failed to copy library: $lib"
        fi
    done
    
    # Get libraries for Dropbear
    for lib in $(get_binary_libs "$dropbear_path"); do
        if [ -f "$lib" ]; then
            mkdir -p "./$(dirname "$lib")"
            cp "$lib" "./$lib" 2>/dev/null || print_warning "Failed to copy library: $lib"
        fi
    done
    
    # Get libraries for dropbearkey
    for lib in $(get_binary_libs "$dropbearkey_path"); do
        if [ -f "$lib" ]; then
            mkdir -p "./$(dirname "$lib")"
            cp "$lib" "./$lib" 2>/dev/null || print_warning "Failed to copy library: $lib"
        fi
    done
    
    # Get libraries for dropbearconvert
    for lib in $(get_binary_libs "$dropbearconvert_path"); do
        if [ -f "$lib" ]; then
            mkdir -p "./$(dirname "$lib")"
            cp "$lib" "./$lib" 2>/dev/null || print_warning "Failed to copy library: $lib"
        fi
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
        "zpool" "zfs" "zdb" "zgenhostid" "mount.zfs" "fsck.zfs"
        "zstreamdump"
        "arc_summary" "arcstat" "dbufstat" "zilstat"
        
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
        local bin_path=$(find_binary "$bin")
        if [ -n "$bin_path" ]; then
            print_status "Found $bin at: $bin_path"
            cp "$bin_path" sbin/ 2>/dev/null || cp "$bin_path" bin/ 2>/dev/null || true
            
            # Copy libraries for this binary too
            for lib in $(get_binary_libs "$bin_path"); do
                if [ -f "$lib" ]; then
                    mkdir -p "./$(dirname "$lib")"
                    cp "$lib" "./$lib" 2>/dev/null || true
                fi
            done
        else
            # Check if this is a critical binary
            if [[ " ${critical_binaries[*]} " =~ " $bin " ]]; then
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
    local kexec_path=$(find_binary "kexec")
    if [ -n "$kexec_path" ]; then
        cp "$kexec_path" sbin/kexec
        chmod +x sbin/kexec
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
        print_status "Debootstrap scripts copied"
    else
        print_warning "Debootstrap support files not found, will be downloaded at runtime"
    fi
    
    # Build and install pkgdetails for debootstrap (replaces Perl dependency)
    # debootstrap needs either Perl or pkgdetails to parse package metadata
    print_status "Building pkgdetails for debootstrap (avoids Perl dependency)..."
    local pkgdetails_dir=$(mktemp -d)
    local base_installer_url="https://salsa.debian.org/installer-team/base-installer/-/raw/master/pkgdetails.c"
    
    # Download pkgdetails.c from Ubuntu base-installer source
    if ! curl -sL "$base_installer_url" -o "$pkgdetails_dir/pkgdetails.c"; then
        print_error "Failed to download pkgdetails.c"
        rm -rf "$pkgdetails_dir"
        exit 1
    fi
    
    # Compile pkgdetails - try static first, fall back to dynamic
    if gcc -static -o "$pkgdetails_dir/pkgdetails" "$pkgdetails_dir/pkgdetails.c" 2>/dev/null; then
        print_status "pkgdetails compiled successfully (static)"
    elif gcc -o "$pkgdetails_dir/pkgdetails" "$pkgdetails_dir/pkgdetails.c" 2>/dev/null; then
        print_status "pkgdetails compiled successfully (dynamic)"
        # Copy required libraries for dynamic binary
        for lib in $(get_binary_libs "$pkgdetails_dir/pkgdetails"); do
            if [ -f "$lib" ]; then
                mkdir -p "./$(dirname "$lib")"
                cp "$lib" "./$lib" 2>/dev/null || true
            fi
        done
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
    if [ -d /usr/share/console-setup ]; then
        mkdir -p usr/share/console-setup
        cp -r /usr/share/console-setup/* usr/share/console-setup/ 2>/dev/null || true
    fi
    
    # Embed installation script
    print_status "Embedding installation script..."
    local script_path="$SCRIPT_DIR/install_os.sh"
    if [ -f "$script_path" ]; then
        cp "$script_path" root/
        chmod +x root/install_os.sh
        print_status "Installation script embedded at /root/install_os.sh"
    else
        print_warning "Installation script not found at $script_path"
    fi
    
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
        local dest_dir="$modules_dir/$(dirname "$rel_path")"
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
    local host_dep="/lib/modules/$KERNEL_VERSION/modules.dep"
    if [ -f "$host_dep" ]; then
        print_status "Resolving module dependency closure..."
        local dep_count=0 dep_added=1
        while [ "$dep_added" -eq 1 ]; do
            dep_added=0
            while IFS= read -r rel_path; do
                local deps=$(awk -v m="$rel_path" -F': ' '$1 == m {print $2}' "$host_dep")
                for dep in $deps; do
                    if [ ! -f "$modules_dir/$dep" ] && [ -f "/lib/modules/$KERNEL_VERSION/$dep" ]; then
                        mkdir -p "$modules_dir/$(dirname "$dep")"
                        cp "/lib/modules/$KERNEL_VERSION/$dep" "$modules_dir/$dep" 2>/dev/null || continue
                        dep_added=1
                        dep_count=$((dep_count + 1))
                    fi
                done
            done < <(cd "$modules_dir" && find . -type f -name "*.ko*" | sed 's|^\./||')
        done
        if [ $dep_count -gt 0 ]; then
            print_status "Copied $dep_count dependency module(s)"
            module_count=$((module_count + dep_count))
        fi
    fi

    print_status "Total kernel modules copied: $module_count"
    
    # Decompress modules to ensure compatibility with BusyBox modprobe
    print_status "Ensuring modules are decompressed..."
    find "$modules_dir" -type f -name "*.ko.zst" -exec zstd -d --rm -q {} + 2>/dev/null || true
    find "$modules_dir" -type f -name "*.ko.gz" -exec gzip -d {} + 2>/dev/null || true
    find "$modules_dir" -type f -name "*.ko.xz" -exec xz -d {} + 2>/dev/null || true
    
    # Verify ZFS modules are present
    local zfs_modules_found=$(find "$modules_dir" \( -name "zfs.ko*" -o -name "spl.ko*" \) 2>/dev/null | wc -l)
    if [ $zfs_modules_found -gt 0 ]; then
        print_status "ZFS modules verified: $zfs_modules_found core module(s) found"
    else
        print_error "CRITICAL: No ZFS modules found! ZFS will not work."
        print_error "Ensure the builder image installs linux-modules-extra for the kernel."
        exit 1
    fi
    
    # Generate modules.dep if depmod is available
    if [ -x sbin/depmod ] || [ -x bin/depmod ]; then
        print_status "Generating module dependencies..."
        depmod -b "." "$KERNEL_VERSION" 2>/dev/null || true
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

    # Create initramfs with zstd compression (fast and good ratio)
    # Build-time smoke tests: run key binaries inside the assembled tree via
    # chroot. The ldd-based library harvesting cannot see dlopen'd libraries,
    # so this catches a broken initramfs at build time instead of at boot on
    # a remote machine.
    print_status "Running chroot smoke tests on assembled initramfs..."
    local smoke_failed=0
    chroot . /bin/busybox true 2>/dev/null || { print_error "smoke test failed: busybox"; smoke_failed=1; }
    chroot . /bin/bash -c true 2>/dev/null || { print_error "smoke test failed: bash"; smoke_failed=1; }
    chroot . /usr/bin/dropbear -V 2>&1 | grep -qi dropbear || { print_error "smoke test failed: dropbear"; smoke_failed=1; }
    # zpool without /dev/zfs prints "ZFS modules cannot be auto-loaded" - that
    # still proves the binary and all its shared libraries load correctly
    chroot . /sbin/zpool version 2>&1 | grep -qE 'zfs-|ZFS modules' || { print_error "smoke test failed: zpool"; smoke_failed=1; }
    chroot . /sbin/curl --version >/dev/null 2>&1 || { print_error "smoke test failed: curl"; smoke_failed=1; }
    if [ $smoke_failed -ne 0 ]; then
        print_error "Chroot smoke tests failed - this initramfs would be broken at boot"
        exit 1
    fi
    print_status "Chroot smoke tests passed"

    # Identity manifest so a booted RAM OS can report exactly what it is
    print_status "Writing ram-os-release manifest..."
    local build_date=$(date -u -d "@${SOURCE_DATE_EPOCH:-$(date +%s)}" +%Y-%m-%dT%H:%M:%SZ)
    cat > etc/ram-os-release << MANIFEST
RAM_OS_BUILD_DATE="$build_date"
RAM_OS_KERNEL="$KERNEL_VERSION"
RAM_OS_GIT_REV="${GIT_REV:-unknown}"
MANIFEST
    dpkg-query -W -f '${Package} ${Version}\n' | sort > etc/ram-os-packages.txt

    # Reproducible image: clamp mtimes and use stable ordering so identical
    # inputs produce a byte-identical initramfs
    print_status "Creating initramfs image with zstd compression..."
    if [ -n "${SOURCE_DATE_EPOCH:-}" ]; then
        find . -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} + 2>/dev/null || true
    fi
    find . | LC_ALL=C sort | cpio --reproducible -H newc -o 2>/dev/null | zstd -19 > "$CUSTOM_INITRAMFS"
    
    local size=$(du -h "$CUSTOM_INITRAMFS" | cut -f1)
    print_status "Minimal initramfs created: $CUSTOM_INITRAMFS ($size)"
    
    # Cleanup
    cd /
    rm -rf "$temp_dir"
}

# Test initramfs
test_initramfs() {
    print_status "Testing initramfs..."
    
    local test_dir=$(mktemp -d)
    if zstdcat "$CUSTOM_INITRAMFS" | cpio -id -D "$test_dir" >/dev/null 2>&1; then
        cd "$test_dir"
        
        echo "Essential components:"
        [ -f init ] && [ -x init ] && echo "OK init script" || echo "X init script"
        [ -f bin/busybox ] && [ -x bin/busybox ] && echo "OK busybox" || echo "X busybox"
        [ -f usr/bin/dropbear ] && [ -x usr/bin/dropbear ] && echo "OK dropbear" || echo "X dropbear"
        echo "-- SSH host keys are injected at deploy time"
        
        # Test busybox functionality
        if [ -x bin/busybox ]; then
            echo "BusyBox applets: $(./bin/busybox --list | wc -l) available"
        fi
        
        cd /
        rm -rf "$test_dir"
        print_status "Initramfs test completed"
        return 0
    else
        print_error "Failed to extract initramfs"
        rm -rf "$test_dir"
        return 1
    fi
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
    local PAYLOAD="/tmp/zfs-ram-payload.tar"

    # Build the payload archive first so its checksum can be embedded into
    # the installer header (no compression - initramfs is already zstd)
    tar -cf "$PAYLOAD" \
        ${SOURCE_DATE_EPOCH:+--mtime="@$SOURCE_DATE_EPOCH"} \
        --owner=0 --group=0 --numeric-owner \
        -C /boot "$(basename $KERNEL_IMAGE)" \
        -C /tmp "$(basename $CUSTOM_INITRAMFS)"
    local payload_sha=$(sha256sum "$PAYLOAD" | awk '{print $1}')
    print_status "Payload sha256: $payload_sha"

    # Deploy-time installer logic lives in deploy/bootstrap-header.sh
    # (a real file so it can be shellcheck-ed and reviewed as code);
    # inject the payload checksum into its placeholder
    sed "s/^PAYLOAD_SHA256=.*/PAYLOAD_SHA256=\"$payload_sha\"/" \
        "$SCRIPT_DIR/deploy/bootstrap-header.sh" > "$INSTALLER_OUTPUT"
    cat "$PAYLOAD" >> "$INSTALLER_OUTPUT"
    rm -f "$PAYLOAD"

    chmod +x "$INSTALLER_OUTPUT"
    local installer_size=$(du -h "$INSTALLER_OUTPUT" | cut -f1)
    print_status "Self-extracting installer created: $INSTALLER_OUTPUT ($installer_size)"

    # Validate and export the bundle
    if ! test_initramfs; then
        print_error "Initramfs test failed"
        exit 1
    fi
    if [ "$OUTPUT_DIR" != "$(dirname "$INSTALLER_OUTPUT")" ]; then
        mkdir -p "$OUTPUT_DIR"
        cp "$INSTALLER_OUTPUT" "$OUTPUT_DIR/"
        INSTALLER_OUTPUT="$OUTPUT_DIR/$(basename "$INSTALLER_OUTPUT")"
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
    rm -f "$CUSTOM_INITRAMFS" 2>/dev/null || true
}

trap cleanup EXIT
main "$@"