#!/bin/bash
# ZFS RAM Boot - Self-Extracting Installer
# Boots system into RAM for ZFS installation

set -e

# sha256 of the embedded tar payload, injected by create-ram-os.sh at build
# time. Guards against corrupted or truncated downloads before kexec.
PAYLOAD_SHA256=""

echo "=== ZFS RAM Boot Installer ==="
echo ""

# Check root
if [ "$EUID" -ne 0 ]; then
    echo "[!] ERROR: Must run as root"
    echo "    Usage: sudo $0"
    exit 1
fi

# Check kexec availability - will extract from bundle if not on system
KEXEC_CMD=""
if command -v kexec &>/dev/null; then
    KEXEC_CMD="kexec"
    echo "[OK] kexec available (system)"
else
    echo "[!] kexec not found on system, will extract from bundle"
fi


# Check Secure Boot status
if command -v mokutil &>/dev/null; then
    SB_STATE=$(mokutil --sb-state 2>/dev/null || echo "unknown")
    if echo "$SB_STATE" | grep -q "enabled"; then
        echo "[!] WARNING: Secure Boot is ENABLED"
        echo "    kexec may fail. Consider disabling Secure Boot in BIOS."
        read -p "    Continue anyway? (y/N): " -n 1 -r
        echo
        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            exit 1
        fi
    else
        echo "[OK] Secure Boot: disabled or not applicable"
    fi
else
    echo "[?] Cannot check Secure Boot status (mokutil not installed)"
fi

# Check lockdown mode
if [ -f /sys/kernel/security/lockdown ]; then
    LOCKDOWN=$(cat /sys/kernel/security/lockdown 2>/dev/null)
    # Check if lockdown is active (mode in brackets is NOT [none])
    if echo "$LOCKDOWN" | grep -q '\[integrity\]\|\[confidentiality\]'; then
        echo "[!] WARNING: Kernel lockdown is ACTIVE: $LOCKDOWN"
        echo "    kexec may be restricted. Trying anyway..."
    else
        echo "[OK] Kernel lockdown: none"
    fi
else
    echo "[OK] Kernel lockdown: not present"
fi

# Check available memory
MEM_AVAILABLE=$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo)
if [ "$MEM_AVAILABLE" -lt 500 ]; then
    echo "[!] WARNING: Low memory available: ${MEM_AVAILABLE}MB"
    echo "    Recommend at least 500MB free"
fi
echo "[OK] Available memory: ${MEM_AVAILABLE}MB"

echo ""
echo "Pre-flight checks passed. Extracting..."

# Extract archive from this script
ARCHIVE_START=$(awk '/^__ARCHIVE_START__$/{print NR + 1; exit 0;}' "$0")

# Verify payload integrity before touching anything
if [ -n "$PAYLOAD_SHA256" ]; then
    echo "Verifying bundle integrity..."
    ACTUAL_SHA=$(tail -n +$ARCHIVE_START "$0" | sha256sum | awk '{print $1}')
    if [ "$ACTUAL_SHA" != "$PAYLOAD_SHA256" ]; then
        echo "[!] ERROR: Bundle payload checksum mismatch!"
        echo "    expected: $PAYLOAD_SHA256"
        echo "    actual:   $ACTUAL_SHA"
        echo "    The bundle is corrupted or truncated - re-download it."
        exit 1
    fi
    echo "[OK] Bundle integrity verified"
fi

TEMP_DIR=$(mktemp -d)
tail -n +$ARCHIVE_START "$0" | tar -xf - -C "$TEMP_DIR"

cd "$TEMP_DIR"

# Find kernel and initramfs
KERNEL=$(ls vmlinuz-* 2>/dev/null | head -1)
INITRAMFS=$(ls minimal-ram-system.img 2>/dev/null | head -1)

if [ -z "$KERNEL" ] || [ -z "$INITRAMFS" ]; then
    echo "[!] ERROR: Could not find kernel or initramfs in archive"
    rm -rf "$TEMP_DIR"
    exit 1
fi

echo "[OK] Kernel: $KERNEL"
echo "[OK] Initramfs: $INITRAMFS"

# Inject SSH host keys from this server into initramfs
echo ""
echo "Injecting SSH host keys from this server..."

# Unpack initramfs once - use for extracting tools and repacking with keys
echo "[+] Unpacking initramfs for SSH key injection..."
INITRAMFS_DIR=$(mktemp -d)
(cd "$INITRAMFS_DIR" && zstdcat "$TEMP_DIR/$INITRAMFS" | cpio -idm 2>/dev/null)

# If system kexec not available, extract from unpacked initramfs
if [ -z "$KEXEC_CMD" ]; then
    if [ -f "$INITRAMFS_DIR/sbin/kexec" ]; then
        # Copy to /tmp (outside TEMP_DIR) so TEMP_DIR can be safely deleted
        cp "$INITRAMFS_DIR/sbin/kexec" /tmp/kexec_embedded
        chmod +x /tmp/kexec_embedded
        KEXEC_CMD="/tmp/kexec_embedded"
        echo "[OK] kexec extracted from bundle"
    else
        echo "[!] ERROR: kexec not available and not found in bundle"
        echo "    Install kexec-tools on build machine to embed kexec in bundle"
        rm -rf "$INITRAMFS_DIR" "$TEMP_DIR"
        exit 1
    fi
fi

# Run a tool with the initramfs library path when it came from the initramfs
# (INITRAMFS_LIB_PATH stays empty for system binaries)
INITRAMFS_LIB_PATH=""
run_tool() {
    if [ -n "$INITRAMFS_LIB_PATH" ]; then
        env LD_LIBRARY_PATH="$INITRAMFS_LIB_PATH" "$@"
    else
        "$@"
    fi
}

# Set up dropbearconvert - use system or extracted from initramfs
DROPBEARCONVERT_CMD=""
if command -v dropbearconvert &>/dev/null; then
    DROPBEARCONVERT_CMD="dropbearconvert"
elif [ -f "$INITRAMFS_DIR/usr/bin/dropbearconvert" ]; then
    # Library path for running initramfs binaries on the host. Never export
    # it globally - that would poison every subsequent host command (chmod,
    # tar, ...) with the initramfs libc.
    INITRAMFS_LIB_PATH="$INITRAMFS_DIR/lib/x86_64-linux-gnu:$INITRAMFS_DIR/usr/lib/x86_64-linux-gnu:$INITRAMFS_DIR/lib:$INITRAMFS_DIR/lib64:$INITRAMFS_DIR/usr/lib:$INITRAMFS_DIR/usr/lib64"
    DROPBEARCONVERT_CMD="$INITRAMFS_DIR/usr/bin/dropbearconvert"
    chmod +x "$DROPBEARCONVERT_CMD"
    echo "[OK] Using dropbearconvert from initramfs"
else
    echo "[!] WARNING: dropbearconvert not found"
fi

KEYS_INJECTED=0

# Convert OpenSSH keys to Dropbear format (directly into initramfs dir)
if [ -n "$DROPBEARCONVERT_CMD" ] && [ -d /etc/ssh ]; then
    mkdir -p "$INITRAMFS_DIR/etc/dropbear"
    
    # Ed25519 (preferred)
    if [ -f /etc/ssh/ssh_host_ed25519_key ]; then
        if run_tool "$DROPBEARCONVERT_CMD" openssh dropbear /etc/ssh/ssh_host_ed25519_key \
            "$INITRAMFS_DIR/etc/dropbear/dropbear_ed25519_host_key" 2>/dev/null; then
            echo "[OK] Converted Ed25519 host key"
            KEYS_INJECTED=$((KEYS_INJECTED + 1))
        fi
    fi
    
    # ECDSA
    if [ -f /etc/ssh/ssh_host_ecdsa_key ]; then
        if run_tool "$DROPBEARCONVERT_CMD" openssh dropbear /etc/ssh/ssh_host_ecdsa_key \
            "$INITRAMFS_DIR/etc/dropbear/dropbear_ecdsa_host_key" 2>/dev/null; then
            echo "[OK] Converted ECDSA host key"
            KEYS_INJECTED=$((KEYS_INJECTED + 1))
        fi
    fi
    
    # RSA (fallback)
    if [ -f /etc/ssh/ssh_host_rsa_key ]; then
        if run_tool "$DROPBEARCONVERT_CMD" openssh dropbear /etc/ssh/ssh_host_rsa_key \
            "$INITRAMFS_DIR/etc/dropbear/dropbear_rsa_host_key" 2>/dev/null; then
            echo "[OK] Converted RSA host key"
            KEYS_INJECTED=$((KEYS_INJECTED + 1))
        fi
    fi
fi

if [ $KEYS_INJECTED -eq 0 ]; then
    echo "[!] WARNING: No SSH keys converted, generating new ones..."
    # Try to use dropbearkey from initramfs or system
    DROPBEARKEY_CMD=""
    if command -v dropbearkey &>/dev/null; then
        DROPBEARKEY_CMD="dropbearkey"
    elif [ -f "$INITRAMFS_DIR/usr/bin/dropbearkey" ]; then
        DROPBEARKEY_CMD="$INITRAMFS_DIR/usr/bin/dropbearkey"
        chmod +x "$DROPBEARKEY_CMD"
        [ -z "$INITRAMFS_LIB_PATH" ] && \
            INITRAMFS_LIB_PATH="$INITRAMFS_DIR/lib/x86_64-linux-gnu:$INITRAMFS_DIR/usr/lib/x86_64-linux-gnu:$INITRAMFS_DIR/lib:$INITRAMFS_DIR/lib64:$INITRAMFS_DIR/usr/lib:$INITRAMFS_DIR/usr/lib64"
    fi
    
    if [ -n "$DROPBEARKEY_CMD" ]; then
        mkdir -p "$INITRAMFS_DIR/etc/dropbear"
        run_tool "$DROPBEARKEY_CMD" -t ed25519 -f "$INITRAMFS_DIR/etc/dropbear/dropbear_ed25519_host_key" 2>/dev/null && \
            echo "[OK] Generated Ed25519 host key" || true
    fi
else
    echo "[OK] Injected $KEYS_INJECTED SSH host key(s) from this server"
fi

# Repack initramfs with injected keys and DNS config
echo "Repacking initramfs with SSH keys and DNS config..."

# Get actual DNS servers from host (resolvectl knows the real ones even with systemd-resolved)
echo "Configuring DNS for RAM OS..."
if command -v resolvectl &>/dev/null; then
    # Get DNS servers from resolvectl (works even when /etc/resolv.conf points to systemd stub)
    DNS_SERVERS=$(resolvectl dns 2>/dev/null | awk '
        /^Global:/ { for(i=2; i<=NF; i++) print $i }
    ' | head -3)
    
    # If Global is empty, try first non-empty link
    if [ -z "$DNS_SERVERS" ]; then
        DNS_SERVERS=$(resolvectl dns 2>/dev/null | awk '
            /^Link [0-9]+ / && NF > 3 { for(i=4; i<=NF; i++) print $i; exit }
        ')
    fi
    
    if [ -n "$DNS_SERVERS" ]; then
        echo "$DNS_SERVERS" | while read -r dns; do
            echo "nameserver $dns"
        done > "$INITRAMFS_DIR/etc/resolv.conf"
        echo "[OK] DNS servers from resolvectl: $(echo $DNS_SERVERS | tr '\n' ' ')"
    else
        # Fallback to public DNS
        cat > "$INITRAMFS_DIR/etc/resolv.conf" << 'DNSEOF'
nameserver 8.8.8.8
nameserver 1.1.1.1
nameserver 8.8.4.4
nameserver 2001:4860:4860::8888
nameserver 2606:4700:4700::1111
DNSEOF
        echo "[!] No DNS from resolvectl, using public DNS"
    fi
else
    # No resolvectl available, use public DNS
    cat > "$INITRAMFS_DIR/etc/resolv.conf" << 'DNSEOF'
nameserver 8.8.8.8
nameserver 1.1.1.1
nameserver 8.8.4.4
nameserver 2001:4860:4860::8888
nameserver 2606:4700:4700::1111
DNSEOF
    echo "[!] resolvectl not available, using public DNS servers"
fi

# ===== SSH Public Key Selection =====
echo ""
echo "Configuring SSH access for RAM OS..."
mkdir -p "$INITRAMFS_DIR/root/.ssh"
chmod 700 "$INITRAMFS_DIR/root/.ssh"

# Check if whiptail is available
USE_WHIPTAIL=false
if command -v whiptail >/dev/null 2>&1; then
    USE_WHIPTAIL=true
fi

# Collect available SSH keys from common locations
SSH_KEYS_FILE=$(mktemp)
KEY_INDEX=0

# Build list of unique authorized_keys files (avoid duplicates when ~ == /root)
AUTH_FILES=""
for auth_file in /root/.ssh/authorized_keys ~/.ssh/authorized_keys; do
    # Resolve to absolute path and check if already seen
    if [ -f "$auth_file" ]; then
        abs_path=$(readlink -f "$auth_file" 2>/dev/null || echo "$auth_file")
        if ! echo "$AUTH_FILES" | grep -qF "$abs_path"; then
            AUTH_FILES="$AUTH_FILES $abs_path"
        fi
    fi
done

for auth_file in $AUTH_FILES; do
    if [ -f "$auth_file" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            # Skip empty lines and comments
            [ -z "$line" ] && continue
            case "$line" in \#*) continue ;; esac
            
            # Extract key type (first field)
            key_type=$(echo "$line" | awk '{print $1}') || true
            # Count fields to determine if there's a comment
            field_count=$(echo "$line" | awk '{print NF}') || true
            
            if [ "$field_count" -gt 2 ]; then
                # Has a comment (3+ fields) - use the comment
                key_comment=$(echo "$line" | cut -d' ' -f3-)
            else
                # No comment - generate fingerprint preview
                set +e
                key_fp=$(echo "$line" | ssh-keygen -lf - 2>/dev/null | awk '{print $2}' | cut -c1-16)
                set -e
                if [ -n "$key_fp" ]; then
                    key_comment="$key_type ($key_fp...)"
                else
                    key_comment="$key_type key"
                fi
            fi
            
            # Truncate comment if too long for whiptail
            key_comment=$(echo "$key_comment" | cut -c1-50)
            
            KEY_INDEX=$((KEY_INDEX + 1))
            echo "$KEY_INDEX|$key_comment|$line" >> "$SSH_KEYS_FILE"
        done < "$auth_file"
    fi
done

# Build whiptail menu options
MENU_OPTIONS=""
if [ -s "$SSH_KEYS_FILE" ]; then
    while IFS='|' read -r idx comment fullkey; do
        MENU_OPTIONS="$MENU_OPTIONS $idx \"$comment\" OFF"
    done < "$SSH_KEYS_FILE"
fi
MENU_OPTIONS="$MENU_OPTIONS NEW \"Generate new SSH keypair\" OFF"

if [ "$USE_WHIPTAIL" = "true" ]; then
    # Set whiptail colors (green on black terminal theme)
    export NEWT_COLORS='
root=green,black
window=green,black
shadow=green,black
border=green,black
title=green,black
textbox=green,black
button=black,green
listbox=green,black
actlistbox=black,green
actsellistbox=black,green
checkbox=green,black
actcheckbox=black,green
entry=green,black
label=green,black
'
    
    # Show whiptail radiolist for key selection (single selection only)
    # Use a temp script to properly handle the dynamic arguments and fd redirection
    WHIPTAIL_SCRIPT=$(mktemp)
    cat > "$WHIPTAIL_SCRIPT" << WHIPTAIL_EOF
#!/bin/bash
whiptail --title "SSH Key Selection" \
    --radiolist "Select SSH public key to authorize for RAM OS access.\nPassword authentication is DISABLED.\n\nSelect one key or generate a new one:" \
    20 78 10 \
    $MENU_OPTIONS \
    3>&1 1>&2 2>&3
WHIPTAIL_EOF
    chmod +x "$WHIPTAIL_SCRIPT"
    
    set +e
    SELECTED=$("$WHIPTAIL_SCRIPT")
    set -e
    # A cancelled dialog prints nothing; the empty-$SELECTED check below
    # already handles that, so the exit status is not needed separately.
    rm -f "$WHIPTAIL_SCRIPT"
else
    # Text-based fallback when whiptail is not available
    echo ""
    echo "========================================="
    echo "   SSH Key Selection for RAM OS Access"
    echo "========================================="
    echo ""
    echo "Password authentication is DISABLED."
    echo "Select SSH public key(s) to authorize:"
    echo ""
    
    if [ -s "$SSH_KEYS_FILE" ]; then
        while IFS='|' read -r idx comment fullkey; do
            echo "  [$idx] $comment"
        done < "$SSH_KEYS_FILE"
    fi
    echo "  [NEW] Generate new SSH keypair"
    echo ""
    echo "Enter selection(s) separated by spaces (e.g., '1 2' or 'NEW'):"
    printf "> "
    read SELECTED
fi

if [ -z "$SELECTED" ]; then
    echo "[!] ERROR: No SSH key selected. Cannot continue without SSH access."
    echo "[!] RAM OS has password authentication disabled."
    rm -f "$SSH_KEYS_FILE"
    rm -rf "$INITRAMFS_DIR"
    exit 1
fi

# Process selected keys
AUTHORIZED_KEYS=""
GENERATE_NEW=false

for selection in $SELECTED; do
    selection=$(echo "$selection" | tr -d '"')
    if [ "$selection" = "NEW" ]; then
        GENERATE_NEW=true
    else
        # Find the full key by index
        fullkey=$(grep "^$selection|" "$SSH_KEYS_FILE" | cut -d'|' -f3)
        if [ -n "$fullkey" ]; then
            AUTHORIZED_KEYS="$AUTHORIZED_KEYS$fullkey
"
        fi
    fi
done

# Generate new keypair if requested
if [ "$GENERATE_NEW" = "true" ]; then
    echo ""
    echo "Generating new Ed25519 SSH keypair..."
    NEW_KEY_DIR=$(mktemp -d)
    ssh-keygen -t ed25519 -f "$NEW_KEY_DIR/ram_os_key" -N "" -C "ram-os-access-$(date +%Y%m%d)" >/dev/null 2>&1
    
    NEW_PUBKEY=$(cat "$NEW_KEY_DIR/ram_os_key.pub")
    NEW_PRIVKEY=$(cat "$NEW_KEY_DIR/ram_os_key")
    AUTHORIZED_KEYS="$AUTHORIZED_KEYS$NEW_PUBKEY
"
    
    # Display private key with warning
    clear
    echo ""
    echo "+==============================================================================+"
    echo "|                        !!  IMPORTANT - SAVE THIS KEY  !!                     |"
    echo "+==============================================================================+"
    echo "|                                                                              |"
    echo "|  A new SSH keypair has been generated for RAM OS access.                     |"
    echo "|  Password authentication is DISABLED.                                        |"
    echo "|                                                                              |"
    echo "|  WITHOUT THIS PRIVATE KEY, YOU CANNOT ACCESS THE RAM OS!                     |"
    echo "|                                                                              |"
    echo "+==============================================================================+"
    echo ""
    echo "--- BEGIN PRIVATE KEY (save to a file, e.g. ~/.ssh/ram_os_key) ---"
    echo ""
    echo "$NEW_PRIVKEY"
    echo ""
    echo "--- END PRIVATE KEY ---"
    echo ""
    echo "After saving the key, set permissions with: chmod 600 ~/.ssh/ram_os_key"
    echo "Then connect with: ssh -i ~/.ssh/ram_os_key root@<server-ip>"
    echo ""
    
    # Wait for user confirmation
    echo "Press ENTER after you have saved the private key to continue..."
    read _
    
    # Cleanup
    rm -rf "$NEW_KEY_DIR"
fi

rm -f "$SSH_KEYS_FILE"

# Write authorized_keys to initramfs
echo "$AUTHORIZED_KEYS" > "$INITRAMFS_DIR/root/.ssh/authorized_keys"
chmod 600 "$INITRAMFS_DIR/root/.ssh/authorized_keys"
echo "[OK] Configured SSH public key for RAM OS access"

# ===== Network Configuration Capture (All Interfaces) =====
echo ""
echo "Capturing network configuration for all interfaces..."

# Create network config file in initramfs
NETWORK_CONFIG="$INITRAMFS_DIR/etc/network_config.sh"
mkdir -p "$INITRAMFS_DIR/etc"

cat > "$NETWORK_CONFIG" << 'CONFIG_HEADER'
#!/bin/sh
# Auto-generated network configuration for RAM OS
# Mirrors host network setup

# Configure an interface by MAC address
# Usage: configure_iface "MAC" "IP/CIDR" "GATEWAY" "route1" "route2" ...
configure_iface() {
    local target_mac="$1"
    local ip_cidr="$2"
    local gateway="$3"
    shift 3
    
    # Find interface by MAC
    local iface=""
    for iface_path in /sys/class/net/*; do
        [ -d "$iface_path" ] || continue
        local name=$(basename "$iface_path")
        [ "$name" = "lo" ] && continue
        
        local mac=$(cat "$iface_path/address" 2>/dev/null)
        if [ "$mac" = "$target_mac" ]; then
            iface="$name"
            break
        fi
    done
    
    if [ -z "$iface" ]; then
        echo "WARNING: No interface found with MAC $target_mac"
        return 1
    fi
    
    echo "Configuring $iface (MAC: $target_mac)..."
    
    # Parse IP and CIDR
    local ip=$(echo "$ip_cidr" | cut -d/ -f1)
    local cidr=$(echo "$ip_cidr" | cut -d/ -f2)
    
    # Convert CIDR to netmask
    local netmask
    case "$cidr" in
        32) netmask="255.255.255.255" ;;
        31) netmask="255.255.255.254" ;;
        30) netmask="255.255.255.252" ;;
        29) netmask="255.255.255.248" ;;
        28) netmask="255.255.255.240" ;;
        27) netmask="255.255.255.224" ;;
        26) netmask="255.255.255.192" ;;
        25) netmask="255.255.255.128" ;;
        24) netmask="255.255.255.0" ;;
        16) netmask="255.255.0.0" ;;
        8) netmask="255.0.0.0" ;;
        *) netmask="255.255.255.0" ;;
    esac
    
    # Bring interface up and configure IP
    ifconfig "$iface" "$ip" netmask "$netmask" up
    echo "  IP: $ip/$cidr"
    
    # For /32, add host route to gateway first
    if [ "$cidr" = "32" ] && [ -n "$gateway" ]; then
        ip route add "$gateway" dev "$iface" 2>/dev/null || true
    fi
    
    # Add gateway route if specified
    if [ -n "$gateway" ]; then
        ip route add default via "$gateway" dev "$iface" 2>/dev/null || true
        echo "  Gateway: $gateway"
    fi
    
    # Add additional routes
    while [ $# -gt 0 ]; do
        local route="$1"
        shift
        if echo "$route" | grep -q ' via '; then
            local dest=$(echo "$route" | cut -d' ' -f1)
            local via=$(echo "$route" | cut -d' ' -f3)
            ip route add "$dest" via "$via" dev "$iface" 2>/dev/null || true
        else
            ip route add "$route" dev "$iface" 2>/dev/null || true
        fi
        echo "  Route: $route"
    done
    
    return 0
}

# Configure IPv6 on an interface by MAC address
# Usage: configure_iface6 "MAC" "IPv6/CIDR" "GATEWAY6"
configure_iface6() {
    local target_mac="$1"
    local ip6_cidr="$2"
    local gateway6="$3"

    # Find interface by MAC
    local iface=""
    for iface_path in /sys/class/net/*; do
        [ -d "$iface_path" ] || continue
        local name=$(basename "$iface_path")
        [ "$name" = "lo" ] && continue

        local mac=$(cat "$iface_path/address" 2>/dev/null)
        if [ "$mac" = "$target_mac" ]; then
            iface="$name"
            break
        fi
    done

    if [ -z "$iface" ]; then
        echo "WARNING: No interface found with MAC $target_mac (IPv6)"
        return 1
    fi

    echo "Configuring $iface IPv6 (MAC: $target_mac)..."
    ip link set "$iface" up 2>/dev/null || true
    ip -6 addr add "$ip6_cidr" dev "$iface" 2>/dev/null || true
    echo "  IPv6: $ip6_cidr"

    if [ -n "$gateway6" ]; then
        # Hetzner uses an on-link fe80::1 gateway; adding with dev works
        # for both link-local and global gateway addresses
        ip -6 route add default via "$gateway6" dev "$iface" 2>/dev/null || true
        echo "  IPv6 Gateway: $gateway6"
    fi

    return 0
}

# Interface configurations (generated from host)
CONFIG_HEADER

IFACE_COUNT=0

# Iterate through all interfaces with IPv4 addresses
for iface in $(ip -4 addr show | grep -E '^[0-9]+:' | awk -F: '{print $2}' | tr -d ' '); do
    # Skip loopback
    [ "$iface" = "lo" ] && continue
    
    # Get IP for this interface
    iface_ip=$(ip -4 addr show "$iface" 2>/dev/null | grep inet | awk '{print $2}' | head -1)
    [ -z "$iface_ip" ] && continue
    
    # Get MAC address
    iface_mac=$(cat /sys/class/net/$iface/address 2>/dev/null)
    [ -z "$iface_mac" ] && continue
    
    # Get gateway for this interface (default route or first via route)
    iface_gw=$(ip route show default dev "$iface" 2>/dev/null | awk '{print $3}' | head -1)
    if [ -z "$iface_gw" ]; then
        iface_gw=$(ip route show dev "$iface" 2>/dev/null | grep via | awk '{print $3}' | head -1)
    fi
    
    echo "[OK] $iface: $iface_ip (MAC: $iface_mac)"
    
    # Collect routes for this interface
    routes=""
    while read -r route; do
        # Skip default routes (handled by gateway)
        echo "$route" | grep -q '^default' && continue
        
        # Extract destination and via
        dest=$(echo "$route" | awk '{print $1}')
        if echo "$route" | grep -q 'via'; then
            via=$(echo "$route" | sed -n 's/.*via \([0-9.]*\).*/\1/p')
            routes="$routes \"$dest via $via\""
        elif echo "$route" | grep -q 'scope link'; then
            routes="$routes \"$dest\""
        fi
    done << EOF
$(ip route show dev "$iface" 2>/dev/null)
EOF
    
    # Write configuration call
    echo "configure_iface \"$iface_mac\" \"$iface_ip\" \"$iface_gw\" $routes" >> "$NETWORK_CONFIG"
    
    IFACE_COUNT=$((IFACE_COUNT + 1))
done

# Capture IPv6 configuration (global addresses only; link-local is automatic)
IFACE6_COUNT=0
for iface in $(ip -6 addr show scope global 2>/dev/null | grep -E '^[0-9]+:' | awk -F: '{print $2}' | tr -d ' '); do
    [ "$iface" = "lo" ] && continue

    iface_mac=$(cat /sys/class/net/$iface/address 2>/dev/null)
    [ -z "$iface_mac" ] && continue

    # IPv6 default gateway for this interface (often link-local fe80::1)
    iface_gw6=$(ip -6 route show default dev "$iface" 2>/dev/null | awk '{print $3}' | head -1)

    while read -r ip6; do
        [ -z "$ip6" ] && continue
        echo "[OK] $iface: $ip6 (IPv6, MAC: $iface_mac)"
        echo "configure_iface6 \"$iface_mac\" \"$ip6\" \"$iface_gw6\"" >> "$NETWORK_CONFIG"
        iface_gw6=""   # add the default route only once per interface
        IFACE6_COUNT=$((IFACE6_COUNT + 1))
    done << EOF
$(ip -6 addr show "$iface" scope global 2>/dev/null | awk '/inet6/ {print $2}')
EOF
done

chmod +x "$NETWORK_CONFIG"
echo "[OK] Captured configuration for $IFACE_COUNT interface(s), $IFACE6_COUNT IPv6 address(es)"

# Primary global IPv4 of this host, for the pre-kexec summary below
HOST_IP=$(ip -4 addr show scope global 2>/dev/null | awk '/inet /{print $2; exit}' | cut -d/ -f1)

echo ""
echo "Repacking initramfs with SSH and network configuration..."
echo "(This may take a moment...)"
(cd "$INITRAMFS_DIR" && find . | cpio -H newc -o 2>/dev/null | zstd -1 > "$TEMP_DIR/$INITRAMFS.new")
mv "$TEMP_DIR/$INITRAMFS.new" "$TEMP_DIR/$INITRAMFS"
rm -rf "$INITRAMFS_DIR"
echo "[OK] Initramfs repacked successfully"
echo ""

# Load kexec with kernel configuration
echo ""
echo "Loading kernel..."
CMDLINE="rdinit=/init rw quiet"
echo "[OK] Kernel cmdline: $CMDLINE"

# Prefer kexec_file_load (-s): required under Secure Boot/lockdown with
# signed kernels and fine everywhere modern. Fall back to legacy kexec_load.
if "$KEXEC_CMD" -s -l "$KERNEL" --initrd="$INITRAMFS" --append="$CMDLINE" 2>/dev/null; then
    echo "[OK] Kernel loaded (kexec_file_load)"
elif "$KEXEC_CMD" -l "$KERNEL" --initrd="$INITRAMFS" --append="$CMDLINE" 2>&1; then
    echo "[OK] Kernel loaded (legacy kexec_load)"
else
    echo ""
    echo "[!] ERROR: kexec load failed with both kexec_file_load and kexec_load"
    rm -rf "$TEMP_DIR"
    exit 1
fi

echo ""
echo "=== Ready to Boot ==="
echo "System will reboot into RAM."
echo "Network: IP will be inherited from this host (${HOST_IP:-unknown})"
echo "SSH will be available on port 22 (same IP)."
echo ""
printf "Execute kexec now? (y/N): "
read REPLY
echo

case "$REPLY" in
    [Yy]|[Yy][Ee][Ss])
    rm -rf "$TEMP_DIR"
    echo "Booting..."
    "$KEXEC_CMD" -e
    ;;
    *)
    echo "Aborted. To boot manually: $KEXEC_CMD -e"
    echo "Temp files in: $TEMP_DIR"
    ;;
esac

exit 0
__ARCHIVE_START__
