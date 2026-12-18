# shellcheck shell=bash
# The test's own way to a podman of 5.0.0 or newer on Ubuntu 24.04, whose package is 4.9.3. HOSTS.md gives no recipe
# for it, only the reference: podman's own instructions, https://podman.io/docs/installation#building-from-source,
# which this follows. test/run.sh pipes it into `bash -e` in the guest, as bpadmin.
#
# It builds a podman that Ubuntu 24.04's own Go (1.22) can compile, 5.2.5, with the prefix /usr: over the programs
# of Ubuntu's podman package, which stays underneath for what it brings along (conmon, netavark, aardvark-dns, passt,
# the containers' configuration, the AppArmor profile that lets /usr/bin/podman make user namespaces). Ubuntu 24.04's
# crun (1.14.1) does not know the runtime specification this podman writes ("unknown version specified"), its runc
# (1.3) does: runc becomes the runtime. A current podman needs newer versions of all of these, built the same way.
sudo apt-get update
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y podman runc polkitd curl git make gcc pkg-config golang-go \
    libseccomp-dev libgpgme-dev libassuan-dev libbtrfs-dev libdevmapper-dev libglib2.0-dev libsystemd-dev \
    libselinux1-dev libapparmor-dev
git -c advice.detachedHead=false clone --quiet --depth 1 --branch v5.2.5 https://github.com/containers/podman.git
cd podman || exit 1
make BUILDTAGS="selinux seccomp apparmor systemd" PREFIX=/usr > ../podman-build.log 2>&1 || { tail -30 ../podman-build.log; exit 1; }
# shellcheck disable=SC2024  # the log is bpadmin's own, in its home
sudo make install.bin install.systemd PREFIX=/usr > ../podman-install.log 2>&1 || { tail -30 ../podman-install.log; exit 1; }
sudo apt-mark hold podman
sudo mkdir -p /etc/containers/containers.conf.d
printf '[engine]\nruntime = "runc"\n' | sudo tee /etc/containers/containers.conf.d/50-runc.conf > /dev/null
podman --version
