#!/bin/bash
# test/gpu-guest.sh STEP [FILE]: (as root, in a guest that test/gpu.sh gave the card) the NVIDIA driver and the NVIDIA
# Container Toolkit, the way this repository's own host got them: NVIDIA's installer (the .run file) with the open
# kernel modules, the toolkit from NVIDIA's package repository (from the distribution's, where it has one), and a CDI
# specification written by nvidia-ctk. It is how the test gets a working card into a guest, by best effort; it is
# not a recipe that HOSTS.md gives: NVIDIA's own guides are, and HOSTS.md points to them.
#
#   prepare          what the installer builds with (the compiler, the running kernel's headers), nouveau off, and
#                    every package updated: the guest is rebooted after it, so the headers match the kernel it runs
#   driver FILE      NVIDIA's installer FILE, then the toolkit and the CDI specification
set -euo pipefail

step=${1:?prepare or driver}
# shellcheck disable=SC1091  # the guest's own file
. /etc/os-release
family=" $ID ${ID_LIKE:-} "

prepare() {
    printf 'blacklist nouveau\noptions nouveau modeset=0\n' > /etc/modprobe.d/blacklist-nouveau.conf
    case $family in
        *" debian "*|*" ubuntu "*)
            export DEBIAN_FRONTEND=noninteractive
            apt-get update
            apt-get -y dist-upgrade
            apt-get install -y build-essential dkms curl gpg kmod pkg-config
            if [ "$ID" = debian ]; then apt-get install -y linux-headers-amd64; else apt-get install -y linux-headers-generic; fi
            update-initramfs -u ;;
        *" rhel "*|*" fedora "*)
            dnf -y upgrade
            dnf -y install gcc make kernel-devel kernel-headers elfutils-libelf-devel curl tar kmod
            dracut -f --regenerate-all ;;
        *suse*)
            zypper --non-interactive dist-upgrade || zypper --non-interactive update
            # The cloud image runs kernel-default-base, a kernel with a part of the modules; the full one takes its
            # place (zypper has to be told to resolve that), with the headers the driver builds against.
            zypper --non-interactive install --force-resolution gcc make kernel-default kernel-default-devel curl tar kmod
            dracut -f --regenerate-all ;;
        *" arch "*)
            pacman -Syu --noconfirm --needed base-devel linux-headers curl ;;
        *) echo "gpu-guest.sh: no steps for $ID here" >&2; exit 1 ;;
    esac
}

driver() {
    local file=$1
    sh "$file" --silent --kernel-module-type=open --no-x-check --no-nouveau-check --no-install-compat32-libs
    nvidia-smi
    case $family in
        *" debian "*|*" ubuntu "*)
            curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey \
                | gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
            curl -fsSL https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list \
                | sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' \
                > /etc/apt/sources.list.d/nvidia-container-toolkit.list
            apt-get update
            DEBIAN_FRONTEND=noninteractive apt-get install -y nvidia-container-toolkit ;;
        *" rhel "*|*" fedora "*)
            curl -fsSL https://nvidia.github.io/libnvidia-container/stable/rpm/nvidia-container-toolkit.repo \
                -o /etc/yum.repos.d/nvidia-container-toolkit.repo
            dnf -y install nvidia-container-toolkit ;;
        *suse*)
            zypper --non-interactive addrepo https://nvidia.github.io/libnvidia-container/stable/rpm/nvidia-container-toolkit.repo || true
            zypper --non-interactive --gpg-auto-import-keys install nvidia-container-toolkit ;;
        *" arch "*)
            pacman -S --noconfirm --needed nvidia-container-toolkit ;;
    esac
    mkdir -p /etc/cdi
    nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml
    nvidia-ctk cdi list
}

case $step in
    prepare) prepare ;;
    driver) driver "${2:?the installer file}" ;;
    *) echo "gpu-guest.sh: no step '$step'" >&2; exit 64 ;;
esac
