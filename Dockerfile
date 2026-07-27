# Build environment for create-ram-os.sh
#
# The RAM OS builder harvests binaries, libraries and kernel modules from an
# Ubuntu userland. This image provides that userland (plus an Ubuntu kernel)
# so the bundle can be built on any host with podman or docker - Fedora, Arch,
# macOS VMs, CI runners, etc. Use ./build-in-container.sh to run it.

FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

# Toolchain and everything create-ram-os.sh copies into the initramfs
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl wget rsync \
        zstd xz-utils bzip2 gzip cpio tar \
        busybox-static \
        dropbear-bin dropbear-initramfs \
        kexec-tools \
        zfsutils-linux \
        parted gdisk util-linux dosfstools e2fsprogs \
        iproute2 \
        debootstrap debconf \
        gnupg gpgv \
        systemd udev \
        kmod \
        bc whiptail \
        kbd console-setup \
        openssh-client openssh-sftp-server \
        gcc libc6-dev \
        htop nano \
    && rm -rf /var/lib/apt/lists/*

# Ubuntu kernel + modules (includes zfs.ko). Resolve the concrete version so we
# can skip linux-firmware (a large hard dependency of the linux-image-generic
# metapackage) - the builder copies modules only, never firmware blobs.
RUN apt-get update \
    && KVER=$(apt-cache depends linux-image-generic \
        | awk '/Depends: linux-image-[0-9]/{sub("linux-image-","",$2); print $2; exit}') \
    && apt-get install -y --no-install-recommends \
        "linux-image-$KVER" \
        "linux-modules-$KVER" \
        "linux-modules-extra-$KVER" \
    && rm -rf /var/lib/apt/lists/*

# NIC firmware for drivers bundled into the initramfs. Realtek (r8169) and
# Broadcom (tg3/bnx2/bnx2x) need blobs; Intel does not. Extract just those
# families from the linux-firmware deb instead of installing the huge package.
RUN apt-get update \
    && cd /tmp \
    && apt-get download linux-firmware \
    && dpkg-deb -x linux-firmware_*.deb /tmp/fw \
    && install -d /usr/lib/firmware \
    && for d in rtl_nic tigon bnx2 bnx2x; do \
         cp -r "/tmp/fw/usr/lib/firmware/$d" /usr/lib/firmware/ 2>/dev/null \
         || cp -r "/tmp/fw/lib/firmware/$d" /usr/lib/firmware/ ; \
       done \
    && test -d /usr/lib/firmware/rtl_nic \
    && rm -rf /tmp/fw /tmp/linux-firmware_*.deb /var/lib/apt/lists/*

WORKDIR /src

# The repo is bind-mounted at /src by build-in-container.sh; the finished
# self-extracting bundle lands in /output.
ENV OUTPUT_DIR=/output

# Invoke via bash so the build works even if the mounted script lost its
# executable bit (e.g. after a checkout with restrictive umask)
CMD ["bash", "/src/create-ram-os.sh"]
