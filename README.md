# RAM OS - ZFS DevOps Toolkit

A self-contained RAM-based operating system that serves as the **ultimate Swiss army knife for DevOps engineers** working with Ubuntu servers and ZFS filesystems.

## 💡 What is RAM OS?

RAM OS boots entirely into memory, freeing your server's disks for any operation you need. Whether you're performing a fresh ZFS root installation, recovering from a failed boot, examining snapshots, or migrating data between servers - RAM OS has you covered.

### Complete ZFS Toolset
- **Full ZFS utilities** - `zpool`, `zfs`, `zdb` for all pool and dataset operations
- **Snapshot management** - Create, list, compare, clone, and rollback snapshots
- **Remote replication** - Send/receive snapshots over SSH for backups and migrations
- **Pool recovery** - Import pools, scrub, repair, and recover data

### Full SSH Stack
- **Dropbear SSH server** - Secure remote access with key-only authentication
- **SSH client** (`dbclient`) - Connect to other servers for replication workflows
- **SFTP server** - Transfer files to/from the RAM OS
- **ssh-keygen** - Generate and manage SSH keys on the fly

### Daily DevOps Operations
- Examine and compare ZFS snapshots before rollback
- Clone datasets for testing without affecting production
- Receive snapshots from remote servers for disaster recovery
- Migrate data between pools or servers
- Repair boot issues without rescue mode dependencies

## 🚀 Features

### RAM OS Builder (`create-ram-os.sh`)
- **Self-extracting bundle** - Incredibly compact (~58MB) single executable containing kernel + initramfs
- **Embedded kexec** - Works on servers without kexec-tools installed
- **SSH key-only access** - No password authentication, maximum security
- **Interactive key selection** - Choose existing SSH keys or generate new ones at deploy time
- **Persistent SSH host keys** - Inject server's original SSH keys to prevent MITM warnings
- **Full network mirroring** - Captures ALL interfaces with IPs, gateways, and routes from host
- **Multi-NIC support** - All network interfaces accessible after boot (SSH on any IP)
- **MAC-based interface detection** - Works with both systemd and legacy interface naming
- **DNS configuration** - Inherits working DNS from host, falls back to public DNS

### Installed Tools

| Category | Tools |
|----------|-------|
| **Shell** | bash, busybox (ash, core utils) |
| **Editors** | nano |
| **Monitoring** | htop |
| **Network** | curl, wget, ip (iproute2), ifconfig, route |
| **SSH** | dropbear (server), dbclient (client), ssh-keygen, sftp-server |
| **ZFS** | zpool, zfs, zdb (full ZFS management suite) |
| **Storage** | fdisk, parted, gdisk, lsblk |
| **Filesystem** | mkfs.ext4, mkfs.vfat, mount, umount |
| **Archives** | tar, gzip, zstd, zstdcat, cpio |
| **Package Mgmt** | debootstrap, dpkg |
| **Boot** | kexec |

> **No Python, no Perl.** This is a minimal rescue image, so interpreted
> runtimes are deliberately excluded. That rules out the Python-based ZFS
> helpers (`arc_summary`, `arcstat`, `dbufstat`, `zilstat`) — the build fails
> if a staged script needs an interpreter the image does not ship, so they
> cannot silently reappear as dead weight. `debootstrap` avoids its Perl
> dependency via the bundled `pkgdetails` helper.

### ZFS Installation Script (`install_os.sh`)
- **Interactive disk selection** with whiptail dialogs
- **Automatic partitioning** - EFI/BIOS boot, ZFS root, optional replicated storage
- **ZFS Boot Menu** - Modern boot experience with snapshot rollback support
- **Ubuntu 24.04 (Noble)** with full ZFS integration
- **Secure defaults** - SSH key-only, minimal packages

### Repair & Rescue Toolkit

RAM OS includes everything needed to diagnose and repair server issues without relying on provider rescue modes:

| Use Case | Tools Available |
|----------|----------------|
| **Disk Diagnostics** | `lsblk`, `blkid`, `fdisk`, `gdisk`, `parted` |
| **Filesystem Repair** | `fsck.ext4`, `zpool scrub`, `zpool clear` |
| **ZFS Recovery** | `zpool import -f`, `zfs rollback`, `zdb` |
| **Data Recovery** | `zfs send/receive`, `rsync`, `tar` |
| **Network Diagnostics** | `ip`, `ifconfig`, `route`, `ping`, `curl` |
| **System Analysis** | `htop`, `dmesg`, `lsmod`, `mount` |

**Common rescue scenarios:**
- Import and repair damaged ZFS pools
- Rollback to previous ZFS snapshots
- Repartition and reinstall without provider intervention
- Transfer data between servers via SSH
- Debug boot issues by examining disk contents

### Safe Shutdown

RAM OS provides safe `reboot`, `poweroff`, and `halt` commands that properly sync and unmount all filesystems:

```
reboot/poweroff/halt
     ↓
1. sync              ← Flush all disk buffers
2. zpool export      ← Export ZFS pools (if any)
3. umount            ← Unmount all filesystems
4. sync              ← Final flush
5. reboot/poweroff   ← Execute action
```

This prevents filesystem corruption even when ZFS pools or other mounts are active.

## 📋 Requirements

### Build System

The build is fully containerized — it runs inside an Ubuntu 24.04 container, so any host distro works (Fedora, Arch, Ubuntu, ...):

- `podman` (Fedora default) or `docker`
- root access (rootless podman cannot create the device nodes the initramfs needs; the wrapper re-runs itself with `sudo` automatically)
- an internet connection during the build

The bundled kernel, ZFS modules, and all userland binaries come from the container image — nothing from the build host ends up in the bundle, which makes builds reproducible across machines.

### Target Server
- x86_64 architecture
- EFI or BIOS boot support
- 2GB+ RAM (4GB+ recommended)
- Kernel with kexec support (kexec binary is embedded in bundle)

## 🛠️ Usage

### 1. Build RAM OS Image

```bash
sudo ./build-in-container.sh
```

This builds the Ubuntu 24.04 builder image (with its own Ubuntu kernel, ZFS modules, and NIC firmware) and runs `create-ram-os.sh` inside it, producing `./output/zfs-ram-boot.sh` — a complete self-extracting RAM OS image (~56MB) containing kernel, initramfs, and all tools. An alternative output directory can be passed as the first argument.

### 2. Deploy to Target Server

```bash
# Copy bundle to target server
scp output/zfs-ram-boot.sh root@server:/tmp/

# SSH to server and execute
ssh root@server
chmod +x /tmp/zfs-ram-boot.sh
/tmp/zfs-ram-boot.sh
```

The bundle will:
1. Extract kernel and initramfs
2. Inject server's SSH host keys
3. Prompt for SSH public key selection
4. Boot into RAM OS via kexec

### 3. Install Ubuntu with ZFS Root

```bash
# After booting into RAM OS, run:
./install_os.sh
# or simply:
install
```

Follow the interactive prompts to configure:
- Target disk
- Hostname
- Root password
- ZFS ARC cache size
- Replicated storage partition size

## 🔐 Security Features

- **No hardcoded credentials** - SSH keys selected at deploy time
- **Key-only SSH** - Password authentication disabled
- **Persistent host keys** - Original server keys inherited through RAM OS to installed system
- **Minimal attack surface** - Only essential tools included

## 📁 Project Structure

```
ram_os/
├── create-ram-os.sh        # RAM OS builder (runs inside the build container)
├── build-in-container.sh   # Build entry point (podman/docker)
├── Dockerfile              # Ubuntu 24.04 builder image definition
├── test-boot.sh            # QEMU boot test for the built bundle
├── initramfs/
│   ├── init                # RAM OS PID-1 boot script
│   ├── inittab             # busybox init supervision table
│   ├── dropbear-run        # supervised SSH daemon launcher
│   └── ramos-shutdown      # shared shutdown cleanup
├── deploy/
│   └── bootstrap-header.sh # self-extracting installer header (deploy logic)
├── install_os.sh           # ZFS root installation script
└── README.md               # This file
```

## 🧪 Testing

Every build can be boot-tested in QEMU without touching a real server:

```bash
./test-boot.sh              # needs qemu-system-x86; uses KVM when available
```

It boots the bundle's kernel + initramfs twice — with virtio-net (builtin
driver) and with e1000e (loaded as a kernel module) — and asserts that ZFS
loads, DHCP succeeds, and dropbear answers on SSH. CI runs the same test on
every push and before every release.

Crucially it does not stop at the SSH banner. The test generates a throwaway
keypair, injects the public key into the image, and then **actually logs in
over SSH** and runs commands in the booted RAM OS, asserting it gets a root
shell with a working `zpool` and iproute2 `ip`. It also asserts the negative:
password authentication must be refused. Without this, the key-only auth path
— the one thing standing between you and a locked-out server — would never be
exercised, since the built image deliberately contains no `authorized_keys`
(keys are injected at deploy time).

The key is injected by prepending a small uncompressed cpio to the compressed
initramfs, the same concatenation the kernel uses for early microcode, so no
unpack/repack of the image is needed.

The build itself also runs chroot smoke tests on the assembled initramfs
(busybox, bash, dropbear, zpool, curl) so missing libraries fail the build
instead of the boot.

## 🛡️ Reliability & Integrity

- **Supervised SSH** — busybox init respawns dropbear if it ever dies
  (verify on a live system: `kill $(pidof dropbear)`, then reconnect).
- **Safe shutdown** — `reboot`/`poweroff` sync, export ZFS pools, and unmount
  before acting.
- **Bundle self-check** — `zfs-ram-boot.sh` verifies the sha256 of its
  embedded payload before extracting, and a `.sha256` sidecar is emitted for
  manual verification after download.
- **Modern kexec** — the deploy script tries `kexec -s` (kexec_file_load,
  works under Secure Boot/lockdown with signed kernels) before falling back
  to the legacy syscall.
- **Reproducible builds** — identical inputs (same git commit, same builder
  image) produce a byte-identical bundle.
- **Failure-safe installer** — if `install_os.sh` fails mid-way it unwinds
  chroot binds, ZFS mounts, and the imported pool, and it can be safely
  re-run (a leftover pool from an aborted run is detected and can be
  destroyed on confirmation).
- **Identity manifest** — a booted RAM OS reports its build in
  `/etc/ram-os-release`; `/etc/ram-os-packages.txt` lists the packages that
  provide the image's actual contents, derived from the files staged into the
  initramfs (not from whatever happened to be installed in the builder).

## 🔧 Compatibility

| Component | Supported |
|-----------|-----------|
| **Architecture** | x86_64 |
| **Boot Mode** | EFI, BIOS (legacy) |
| **Target OS** | Ubuntu 24.04 LTS (Noble) |
| **Filesystems** | ZFS (root), FAT32 (EFI), ext4 |
| **NICs** | Full Ubuntu ethernet driver set (Intel, Realtek, Broadcom, ... incl. firmware) + PCI modalias autoload |
| **Virtualization** | KVM/QEMU (virtio), Hyper-V (VMBus: hv_netvsc, hv_storvsc, framebuffer console) |
| **Cloud Providers** | Hetzner, OVH, Scaleway, any with kexec |

## 🐛 Troubleshooting

### SSH connection refused after boot
- Ensure you selected/generated an SSH key during deployment
- Check the IP address - it should be the same as before boot

### ZFS mount fails
- Verify kernel modules are loaded: `lsmod | grep zfs`
- Check ZFS status: `zpool status`

### Network not working
- The IP configuration is inherited from the host
- Check `ip addr` and `ip route` for proper configuration

## 📄 License

MIT License - see [LICENSE](LICENSE) file.

Copyright (c) 2026 Andrey Prokopenko <job@terem.fr>

## 🙏 Acknowledgments

- ZFS on Linux team
- ZFS Boot Menu project
- Ubuntu/Canonical
