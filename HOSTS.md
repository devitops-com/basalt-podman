# Preparing the host

What a machine needs before [`get.sh`](README.md#install) can install the service, and how to get there. Three things
are root's to set up, once: podman, the GPU for podman's containers, and on a distribution with SELinux its leave for
containers to use devices. Everything after that is the installing user's, and `get.sh` does it: the systemd user
units, linger (so that the service starts at boot), the SELinux labels of what the units mount, the API key.

`get.sh` checks podman, systemd and SELinux before it downloads anything, and the GPU (with Basalt's own doctor,
which is in the image) before it downloads a model, and says which step is missing.

## Supported distributions

The releases in their vendor's support of six families, on x86-64:

| Distribution | Releases | podman | Notes |
| --- | --- | --- | --- |
| Debian | 13 | 5.4 | |
| Ubuntu | 26.04 LTS, 26.10 | 5.7, 5.8 | |
| Ubuntu | 24.04 LTS | 4.9: too old | a podman built from source: [below](#a-podman-older-than-500) |
| RHEL and its rebuilds (Rocky Linux, AlmaLinux) | 9, 10 | 5.8, 6.1 | SELinux; tested on Rocky Linux |
| Fedora | 44, 45 | 5.8, 6.2 | SELinux |
| openSUSE | Leap 16.0, Leap 16.1, Tumbleweed | 5.4, 5.8, 6.2 | SELinux |
| Arch Linux | rolling | 6.2 | |

What decides is not the name but what the release has: systemd with a user session, and podman 5.0.0 or newer with
its Quadlet generator. A release that goes out of support leaves this list, and a new one joins it once the tests
have run on it ([BUILD.md](BUILD.md#tests-on-the-supported-distributions) has what is tested, and how).

## podman

podman comes from the distribution's own packages. The service runs rootless, as the user who installs it, so that
user needs nothing but an account: no `sudo`, no group. polkit is in each recipe because it is what lets a user turn
linger on for their own account, which `get.sh` does so that the service starts at boot; a minimal installation (a
cloud image, for one) can be without it.

### Debian, Ubuntu

<!-- recipe: debian ubuntu -->
```sh
sudo apt-get update
sudo apt-get install -y podman polkitd curl
```

### RHEL and its rebuilds, Fedora

<!-- recipe: rhel fedora -->
```sh
sudo dnf install -y podman polkit curl tar
```

### openSUSE

<!-- recipe: opensuse -->
```sh
sudo zypper --non-interactive install podman polkit curl tar
```

### Arch Linux

<!-- recipe: arch -->
```sh
sudo pacman -Syu --noconfirm podman polkit curl tar
```

`pacman -Syu` updates the whole system, as Arch asks for before a package is installed. Reboot when it has updated
the kernel: the running kernel's modules are gone then, and podman's network needs some it has not loaded yet.

### A podman older than 5.0.0

The units use what podman 5.0.0 brought (a start that waits for the health check, a stop timeout), and `get.sh`
refuses an older podman. (5.0.0 is the first whose documentation has every line of the units; the tests have run
on 5.2.5 and newer.) Ubuntu 24.04 LTS has 4.9.3. There, and on any distribution that packages no podman of
5.0.0 or newer, build a current one from its source, as podman's own documentation describes:
[podman.io, Building from Source](https://podman.io/docs/installation#building-from-source). Install it with the
prefix `/usr`, as those instructions do: systemd then finds podman's generator for the units
(`/usr/lib/systemd/user-generators/podman-user-generator`), and on Ubuntu the AppArmor profile that lets
`/usr/bin/podman` make user namespaces applies to it. A current podman needs current versions of the programs it
runs (conmon, crun or runc, netavark, aardvark-dns, passt), which the same page covers. Ubuntu 24.04's crun, for
one, is too old for a podman 5 (`crun: unknown version specified`), while its runc is not: the test of this
repository on Ubuntu 24.04 runs a podman 5.2.5 built this way with runc as its runtime
([`test/recipes/ubuntu-source.sh`](test/recipes/ubuntu-source.sh)).

### Subordinate IDs

A rootless container maps a range of user and group IDs that belongs to the user, from `/etc/subuid` and
`/etc/subgid`. The distributions above give every new user such a range. An account that has none (one made long
ago, or one that comes from a directory service) gets it from root:

```sh
sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 USER
```

and the user then runs `podman system migrate` once.

## The GPU for containers

The image holds no driver. podman hands the host's GPU and the driver's libraries to the container through the CDI
device `nvidia.com/gpu=all`, and that takes two things on the host: the NVIDIA driver, of the R580 branch or newer
(580.95.05 at least), and the NVIDIA Container Toolkit with a CDI specification. Both are NVIDIA's to document,
for every distribution here:

- the driver: [NVIDIA Driver Installation Guide](https://docs.nvidia.com/datacenter/tesla/driver-installation-guide/)
  (the distributions' package managers), or the installer from [nvidia.com](https://www.nvidia.com/en-us/drivers/unix/);
- the toolkit: [Installing the NVIDIA Container Toolkit](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html),
  and for the specification [Support for Container Device Interface](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/cdi-support.html).

What follows is what was done on the Debian 13 machine this repository is developed on, as a pointer, not as a
recipe: it is not tested per distribution.

1. The driver from NVIDIA's installer, with the open kernel modules, which a Blackwell card needs. It builds the
   modules for the running kernel, so the compiler and that kernel's headers come first, and `nouveau` must not
   hold the card:

   ```sh
   sudo apt-get install -y build-essential dkms linux-headers-amd64
   printf 'blacklist nouveau\noptions nouveau modeset=0\n' | sudo tee /etc/modprobe.d/blacklist-nouveau.conf
   sudo update-initramfs -u            # and reboot, if nouveau was loaded
   sudo sh NVIDIA-Linux-x86_64-595.71.05.run --kernel-module-type=open
   nvidia-smi                          # the card, and the driver's version
   ```

   On a machine with Secure Boot the modules have to be signed with a key the firmware trusts; the installer
   offers to do that. A kernel update needs the modules built again, which DKMS does by itself where the installer
   has registered them with it (its `--dkms` option).

2. The NVIDIA Container Toolkit from NVIDIA's package repository, and the CDI specification:

   ```sh
   curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey \
     | sudo gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
   curl -fsSL https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list \
     | sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' \
     | sudo tee /etc/apt/sources.list.d/nvidia-container-toolkit.list
   sudo apt-get update && sudo apt-get install -y nvidia-container-toolkit
   sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml
   nvidia-ctk cdi list                 # shows nvidia.com/gpu=all
   ```

   The specification names the driver's files, so it is written again after a driver update; the toolkit's
   `nvidia-cdi-refresh` service does that by itself where it is enabled.

Elsewhere the same two steps apply with the distribution's own tools: NVIDIA's repository has the toolkit as RPM
packages for `dnf` and `zypper`, and Arch Linux packages it itself (`nvidia-container-toolkit`).

Without the specification podman refuses the device (`unresolvable CDI devices nvidia.com/gpu=all`), and `get.sh`
stops there and says so, before it downloads a model.

## SELinux

On RHEL and its rebuilds, Fedora and openSUSE, SELinux confines containers. Two things follow.

**Devices.** A container may use no device node, the GPU's among them, until root allows containers the devices
they are handed. Once, before the installation:

<!-- recipe: selinux -->
```sh
sudo setsebool -P container_use_devices on
```

`get.sh` stops with this command where SELinux enforces and the switch is off. What the switch does is for the
whole machine and every container on it: a container may then use the device nodes it has been handed, not only
this one's GPU. It leaves a container confined in every other respect, and this service keeps what else it has:
no route out, no capabilities, the model folder read-only. The alternative that needs no switch, running the
container outside SELinux altogether (`label=disable`), gives up more, and is not what the units do.

**Files.** A container reads only files that are labelled for containers. `get.sh` has podman label what the
service mounts (the model folder, Basalt's cache, the API key file) by itself, with the mounts' `z` option, and
that needs no root: they are the user's own. The label is the one all containers share, so give the service
folders of its own, as the defaults are: whatever is in them becomes readable to the user's other containers that
mount them, and loses the label it had. A folder that is the user's home, or holds it, is refused for that reason.
Only a folder that is not the user's to label, such as a shared or read-only model store, has to carry the label
before the installation, from root:

```sh
sudo chcon -R -t container_file_t /path/to/models
```

## The firewall

The API listens on port 8080 of the address given with `--publish` (by default every address of the machine).
A distribution's firewall that is on keeps that port closed to other machines until root opens it; with firewalld:

```sh
sudo firewall-cmd --permanent --add-port=8080/tcp && sudo firewall-cmd --reload
```

Nothing needs opening for clients on the machine itself.
