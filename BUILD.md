# basalt-podman: building, testing and releasing

The developer documentation: what the installed service consists of, what each workflow needs on the machine,
`install.sh`, building the image, Basalt's own tests in the image, the tests of the installers on each
distribution, `make`, and the releases with their CI. The other documents:

- [README.md](README.md): the user's side. What this is, what a machine needs to run it, and the one command that
  installs it, with its options.
- [HOSTS.md](HOSTS.md): what root sets up on the machine first (podman, the GPU for containers, SELinux, the
  firewall), per distribution.
- [CLIENTS.md](CLIENTS.md): how to point a coding agent at the service.
- [SECURITY.md](SECURITY.md): the security side of all of it.
- [CHANGELOG.md](CHANGELOG.md): what changed in each version of this packaging.

## What is where

| Path | What it is |
| --- | --- |
| `get.sh` | the installer a user runs ([README.md](README.md#install)), as each release gets it made for itself ([The files of a release](#the-files-of-a-release)). The copy here installs nothing |
| `install.sh`, `quadlet/` | writes the systemd units from the two templates in `quadlet/` ([install.sh](#installsh)) |
| `build.sh`, `image/` | builds the image ([Build](#build)): the `Containerfile`, the health check the image carries (`basalt-health.py`) and the check the build runs in it (`image-check.py`) |
| `release.sh` | makes a release, or installs one ([release.sh](#releasesh)) |
| `Makefile` | every workflow as a target ([make](#make)) |
| `test/image.sh`, `test/engine.sh`, `test/engine/`, `test/noncritical/` | Basalt's own tests, run in an image, and the analyses of the failures found not critical ([Basalt's tests, in the image](#basalts-tests-in-the-image)) |
| `test/run.sh`, `test/gpu.sh` and the rest of `test/` | the installers' tests in guests ([Tests on the supported distributions](#tests-on-the-supported-distributions)) |
| `test/results/` | what the tests and benchmarks gave for the images of a packaging version |
| `.github/`, `.hadolint.yaml`, `.trivyignore` | the two workflows, their helper scripts, Dependabot's configuration and the scanners' recorded exceptions ([CI and releases](#ci-and-releases)) |

The four scripts and the guides stay at the top because their paths are fixed from outside: the pages of the releases
up to v0.5.2 name the `get.sh` of `main` in their install command, and whoever runs that is told the present one;
`release.sh` is what the documentation has people run; and published releases link to the guides.

## What is installed

- **Image**: `ghcr.io/devitops-com/basalt:<release tag>` for a release
  ([where to find the images](#where-to-find-the-images)), `localhost/basalt:<tag>` (and `:latest`) for one built
  here. It holds Basalt's release tree as Basalt's own archive lays it out (the programs, the server, the expert
  profiles, the draft vocabularies, the docs), the CUDA library the engine loads at run time (cuBLAS) and a CPython
  venv for the server, on a distroless Debian 13 runtime. A gh- image is Basalt's official release archive,
  unchanged, with the CUDA and the Python of Basalt's own release build (13.0.2 and 3.12 at Basalt 0.10.0). An image
  built here is compiled from the Basalt checkout's HEAD, with CUDA 13.1.2 and Python 3.14.11. No models, no
  configuration, nothing from the build host.
- **Models**: mounted read-only at `/models` (default host folder `~/.local/share/basalt`): the `.basalt` pack and
  `basalt_config.json`. [`get.sh`](README.md#install) downloads the pack on the host and writes the configuration,
  where the folder has none. Which models Basalt serves, their packs and what each needs is in
  [Basalt's models docs](https://github.com/jesdga95/basalt/blob/main/docs/models/index.md). Every image holds the
  engine for every model Basalt supports: a gh- image as Basalt's release has it, an image built here because
  `BASALT_MODELS` is `all` unless a build names fewer. Qwen4-35B-A3B is the model the installer sets up, not the
  only one the image runs.
- **Cache**: `~/.cache/basalt`, mounted read-write: the engine log (`<model id>/engine.log`), the conversation disk
  cache (`<model id>/conversations`) and the token totals (`basalt_config.totals.json`).
- **Network**: the `basalt` container is on an internal network only (`basalt-internal`, 10.89.5.0/24), with no
  route out, and publishes the API on `0.0.0.0:8080` itself, through podman's rootless port forwarder
  ([SECURITY.md](SECURITY.md#the-network)).
- **User**: the unit runs the server as the host user's id, not as root
  ([SECURITY.md](SECURITY.md#the-user-and-its-privileges)), so the files in the cache stay the user's own.
- **Health**: at start, `basalt` reports ready once its model has loaded (`basalt-health --ready` asks `/health`),
  so `systemctl --user start` waits for the load: up to 10 minutes (300 checks 2 s apart and
  `TimeoutStartSec=600`; raise both for a slower load). Afterwards a liveness check runs every 30 s
  (`basalt-health --live`): a server that stops answering for three checks is killed, and systemd restarts it.
  Failed starts are retried every 10 s, backing off to 5 minutes (on a systemd before 254, which has no back-off,
  every 10 s). On stop the engine gets 100 s to write its conversations to the disk cache.
- **Boot**: the units are the user's own, so `install.sh` turns linger on for the user: systemd then starts the
  service at boot, without a login (`loginctl disable-linger` undoes it).
- **SELinux**: where it is on, the three mounts carry the `z` option, with which podman labels the model folder,
  the cache and the API key file for containers ([HOSTS.md](HOSTS.md#selinux)).
- **GPU**: through the NVIDIA CDI device `nvidia.com/gpu=all` (`nvidia-ctk cdi list` shows it).
- **Command line**: the unit starts `basalt serve` with `--config /models/basalt_config.json`,
  `--host 0.0.0.0`, `--port 8080`, `--totals-file` (in the cache), `--allowed-host` for each name and, with a
  key, `--api-key-file`. These win over the same settings in `basalt_config.json`.

What this setup protects against, and what it leaves open: [SECURITY.md](SECURITY.md#the-container).

## Prerequisites

What a machine needs for each workflow. The build host, the test host and the run host are usually one machine;
the development machine is Debian 13 with podman 5.4.2, systemd 257, git 2.47, GNU make 4.4 and an NVIDIA RTX PRO
4000 Blackwell.

The programs named are the ones a standard installation can lack. Every workflow also uses the coreutils and the
usual text tools (`sed`, `grep`, `awk`, `find`), which every distribution here installs by default.

| Workflow | Programs | Besides |
| --- | --- | --- |
| Run the service | [README.md](README.md#requirements) | the three things root sets up: [HOSTS.md](HOSTS.md) |
| Build the image | `podman`, `git`, `tar` | network, disk and memory: [below](#to-build-the-image) |
| Basalt's server tests | `podman`, `git`, `tar`; `curl` for an image that has no test image yet | the Basalt checkout: [below](#to-run-basalts-tests) |
| Basalt's engine tests | `podman`, `git`; for the GPU-labelled half `nvidia-smi` and `systemctl` | the Basalt checkout, a CUDA devel image, 5 to 7 GB of disk for each image tested; for the GPU-labelled half the card, set up for podman's containers: [below](#to-run-basalts-tests) |
| The installers' tests in guests | `virsh`, `virt-install`, `qemu-img`, `cloud-localds`, `jq`, `curl`, `ssh` with `scp` and `ssh-keygen`; against the stand-in `podman`, with the card `nvidia-smi` | libvirt with KVM, OVMF; an image to make the stand-in from, or with the card IOMMU: [below](#to-test-the-installers-in-guests) |
| Lint | `podman` | network: [below](#to-lint-and-to-use-make) |
| `release.sh publish`, `dry-run` | `git`, `gh` | a GitHub login that may push to `main` and start workflows |
| `release.sh install` | `git`, `gh`, `podman` | a GitHub login; what running the service needs |
| `release.sh local` | `git`, `gh`, `podman`, `jq`, `tar` | everything the build and both of Basalt's test suites need: [below](#to-release) |
| `make` | GNU make 4, `bash`; `gh` for `ci-scan`, `curl` for `get` | the programs of the workflow behind the target |

### To build the image

- **Programs:** `podman` with multi-stage builds (tested with 5.4.2 here; the release workflow builds with Ubuntu
  24.04's 4.9.3), `git` and `tar`. No cmake, no ninja, no CUDA toolkit, no Python and no uv on the
  host: the engine compiles inside the builder image. The Basalt checkout only has to be a git repository with a
  committed HEAD.
- **Network, first build:** the three base images (`docker.io/nvidia/cuda:13.1.2-devel-ubuntu24.04`, the largest
  single download; `docker.io/library/debian:trixie-slim` for the build stages; `gcr.io/distroless/cc-debian13`
  for the runtime), Ubuntu's, NVIDIA's and Debian's package repositories (the builder's cmake, ninja and Python;
  curl), GitHub (the pinned uv release, and CPython from python-build-standalone) and PyPI (the venv's packages).
  The test image (`TARGET=test`) also takes Node.js from nodejs.org and pytest from PyPI. With the default
  `PULL=never` the base images must be local already: the script says so and stops. `PULL=newer` pulls as needed.
- **Network, later builds:** none while the build stages' cached layers are kept. `podman image prune` and
  `podman system prune` remove them, and the next build then downloads and compiles everything again.
- **GPU:** none. The engine compiles for sm_120 (Blackwell) with no device present, and nothing runs CUDA during
  the build.
- **Memory:** the compile is the hungry part: Ninja runs as many compiler jobs as the CPU has threads, plus 2.
  Where the builder is killed for want of memory, lower that: `BUILD_JOBS=<n> ./build.sh`.
- **Disk:** the CUDA base (about 7 GB unpacked), the stage caches (several GB: they are what makes a rebuild fast)
  and each built image (about 1 GB). `podman rmi docker.io/nvidia/cuda:13.1.2-devel-ubuntu24.04` gives the base's
  space back when you do not rebuild often; the next build then asks for a pull.
- **Time:** the engine compile dominates: about 4 minutes on 24 cores here.

### To run Basalt's tests

- **The Basalt checkout** (`BASALT_SRC`, default `~/git/basalt`), holding the commit the image under test was
  built from. The tests are read from it; it is never changed.
- **The server's tests** (`test/image.sh`) need nothing more where the image has its test image
  (`TARGET=test ./build.sh` makes it). For an image without one, a pulled release for example, the script builds
  it, which takes `curl` and the network: Docker Hub (`debian:trixie-slim`), GitHub (uv), nodejs.org, Debian's
  packages and PyPI.
- **The engine's tests** (`test/engine.sh`) are compiled first, in the CUDA devel image of the CUDA the image was
  built with, and that image has to be local: `podman pull docker.io/nvidia/cuda:13.0.2-devel-ubuntu24.04` for a
  gh- image of Basalt 0.10.0, the `13.1.2` one for an image built here (about 7 GB each). The first run also takes
  Docker Hub (`debian:trixie-slim`, and for a gh- image the yq image that the release workflow pins), Ubuntu's
  and Debian's package repositories and GitHub (Kitware's cmake). Memory and time are the build's: the
  compile takes 3 to 5 minutes on 24 cores. The compiled tree stays, 5 to 7 GB for each image tested, under
  `~/.cache/basalt-podman/engine-test`.
- **The GPU-labelled half** needs the card set up for podman's containers as the service needs it (the driver
  with `nvidia-smi`, and the CDI device `nvidia.com/gpu=all`: [HOSTS.md](HOSTS.md#the-gpu-for-containers)), and
  the card to itself: the `basalt` service must not run meanwhile (`STOP_SERVICE=yes` stops it and starts it
  again). The CPU-labelled half needs no card.

### To test the installers in guests

- **Virtualisation:** a CPU with it switched on, KVM, and libvirt with its system connection open to the user
  (membership of the `libvirt` group; no `sudo`), with its `default` storage pool and `default` network.
- **Programs:** `virsh`, `virt-install`, `qemu-img`, `cloud-localds`, `jq`, `curl`, `ssh` with `scp` and
  `ssh-keygen`, and OVMF's firmware in `/usr/share/OVMF`. On Debian 13 that is:

  ```sh
  sudo apt-get install -y libvirt-daemon-system qemu-system-x86 libvirt-clients virt-install qemu-utils \
      cloud-image-utils ovmf jq openssh-client curl
  sudo usermod -aG libvirt "$USER"        # and log in again
  ```

- **An image for the stand-in** (`test/run.sh`): `podman` and a local `localhost/basalt:latest` (`./build.sh`
  makes it; `BASALT_TEST_BASE` names another).
- **For each guest:** 4 CPUs, 4 GiB of memory and a disk that grows as it fills, up to 40 GB. The cloud images
  take about half a GB each in the cache, and the guests fetch their distribution's packages from its servers.
- **With the card** (`test/gpu.sh`), in place of the stand-in: the IOMMU switched on (VT-d or AMD-Vi, in the
  firmware and for the kernel); the host's NVIDIA driver with `nvidia-smi`; a card that drives no display of the
  host and that nothing on the host uses, so the host's own `basalt` service is stopped first; NVIDIA's
  installer for the guest (the `.run` file); a model folder as a volume in the pool; and 12 CPUs and 32 GiB of
  memory for the guest.
  [Tests on the supported distributions](#tests-on-the-supported-distributions) has the variables and the volume.

### To lint, and to use make

- **Lint** (`make lint`): `podman` and, on the first run, the network for the three scanner images. Trivy
  downloads its checks with every run.
- **make:** GNU make 4 or newer (4.4.1 here), with `bash`. A target needs what the workflow behind it needs,
  `ci-scan` needs `gh`, logged in, and `get` needs `curl`.

### To release

- **Every command:** `git` and the GitHub CLI `gh`, logged in to an account that may push to `main` and start
  workflows. The working tree has to be on `main`, clean and not behind `origin/main` for a new packaging version.
- **`publish` and `dry-run`** need nothing more here: GitHub builds.
- **`install`** needs `podman` as well, and what running the service needs.
- **`local`** builds, tests and publishes from this machine, so it needs everything of
  [the build](#to-build-the-image) and of [both test suites](#to-run-basalts-tests), the card included, and:
  - `jq`;
  - gh's `write:packages` scope, to push the image: `gh auth refresh -s write:packages`;
  - the Basalt checkout clean, with its HEAD pushed to the main of its origin on GitHub.

## make

`make` alone lists every target with its arguments, and `make -n TARGET` shows the command a target would run and
runs nothing. A target runs one script with the values of the variables below; the script is the interface this
document describes, and `make` adds nothing to it.

| Target | Runs |
| --- | --- |
| `build` | `./build.sh` |
| `check` | `./install.sh --check` |
| `install` | `./install.sh --image IMAGE --now OPTIONS` |
| `get` | the `get.sh` of the release `RELEASE`, fetched from GitHub and piped into `bash -s -- OPTIONS`, as README has it |
| `start`, `stop`, `restart`, `status` | `systemctl --user <the same> basalt` |
| `logs` | `journalctl --user -u basalt -f` |
| `test` | `test-server`, then `test-engine` |
| `test-server` | `test/image.sh IMAGE PYTEST_ARGS` |
| `test-engine`, `test-engine-cpu`, `test-engine-gpu` | `test/engine.sh IMAGE all`, `cpu` or `gpu`, then `CTEST_ARGS` |
| `test-guests` | `test/run.sh GUEST`, with `--keep` where `KEEP=yes` |
| `test-guest-gpu` | `test/gpu.sh GUEST`, with `--keep` where `KEEP=yes` |
| `guests-fetch`, `guests-list`, `guests-purge` | `test/vm.sh fetch GUEST`, `list`, `purge` |
| `lint` | `lint-shell` (ShellCheck), `lint-containerfiles` (Hadolint) and `lint-repo` (Trivy), each in its image |
| `release-publish`, `release-local` | `./release.sh publish VERSION`, `./release.sh local VERSION` |
| `release-dry-run` | `./release.sh dry-run --branch BRANCH` |
| `release-install` | `./release.sh install RELEASE` |
| `ci-scan` | `gh workflow run code-scan.yml --ref BRANCH` |
| `help` | the list; what `make` alone does |

The variables, with the defaults the `Makefile`'s first part sets. Another value for one run goes on the command
line (`make test IMAGE=ghcr.io/devitops-com/basalt:gh-v0.5.1_basalt-v0.9.0`):

| Variable | Default | For |
| --- | --- | --- |
| `BASALT_SRC` | `~/git/basalt` | the Basalt checkout: the build, the tests, `release-local` |
| `BASALT_MODELS` | `all` | the build, and the engine tests of an image built here |
| `IMAGE` | `localhost/basalt:latest` | the image the test targets and `install` act on, by its whole name |
| `STOP_SERVICE` | `yes` | the GPU-labelled engine tests: stop the `basalt` service for them and start it again |
| `MODEL_DIR` | none | the engine tests: a folder of model packs for the few tests that name one |
| `PYTEST_ARGS`, `CTEST_ARGS` | none | arguments for pytest (in place of its default ones) and for ctest (added) |
| `GUEST` | `all` | the guest tests: releases of `test/matrix.tsv`; one release for `test-guest-gpu` |
| `KEEP` | `no` | the guest tests: `yes` leaves the guests there |
| `OPTIONS` | none | `install`, `get`: more options for the script |
| `VERSION` | none, and required | `release-publish`, `release-local`: the packaging version, vX.Y.Z |
| `BASALT_RELEASE` | Basalt's newest | `release-publish`, `release-dry-run`: `--basalt-release` |
| `RELEASE` | `latest` | `get`, `release-install`: the release's tag |
| `BRANCH` | `main` | `release-dry-run`, `ci-scan` |
| `INSTALL`, `YES` | `no` | `yes` gives `release.sh` its `--install` and `--yes` |
| `SHELLCHECK_IMAGE` | `docker.io/koalaman/shellcheck:stable` | `lint-shell` |

Three things differ from running the scripts by hand:

- `STOP_SERVICE` is `yes` here and `no` in `test/engine.sh`. So `make test` and `make test-engine-gpu` stop the
  running service for the 12 to 16 minutes of the GPU-labelled half; `STOP_SERVICE=no` has them refuse instead.
- A variable of a script that is not in the table reaches the script all the same:
  `make build PULL=newer BUILD_JOBS=8`. `IMAGE` is the exception: for `make` it is a whole image name, and
  `build.sh`'s own `IMAGE`, a name without a tag, is not set through `make`.
- The targets run one after the other, whatever `-j` says.

## install.sh

`install.sh` writes the two Quadlet units into `~/.config/containers/systemd`, has systemd read them, and with
`--now` starts the service. `get.sh` ends by running the `install.sh` of its release, which it keeps in
`~/.local/share/basalt-podman/<release>/` with the unit templates: run that one to change an option of an
installation made by `get.sh`. It installs its release's image where the one in a checkout installs the local
build. From a checkout, with an image built here,
on a machine that has a model folder and a key file already (a run of `get.sh` leaves both; `install.sh` makes
neither):

```sh
./build.sh                                                  # compile Basalt's HEAD into the image
./install.sh --api-key-file ~/.config/basalt/api-key --now  # write the units, check the network, start
```

It takes the options that `get.sh` hands on to it, with the same meaning and defaults
([README.md](README.md#install)): `--model-dir`, `--cache-dir`, `--publish`, `--allowed-host`, `--api-key-file`
and `--no-api-key`. Two things differ. The model folder must hold a `basalt_config.json` already. And without
`--api-key-file` it installs no key, where `get.sh` makes one: it warns of that, unless the API is published for
this machine only ([SECURITY.md](SECURITY.md#the-api)). The file it is given must exist and hold a key. Its own
options:

| Option | Default | |
| --- | --- | --- |
| `--image REF` | `localhost/basalt:latest`; in a release's `install.sh`, the release's image | the image to run. The units name its image ID, so a rebuild changes nothing until `install.sh` runs again |
| `--now` | | make the network again, check that it is internal, and start or restart the service, which waits for the model |
| `--check` | | check the host and change nothing: podman 5.0.0 or newer with its Quadlet generator, the systemd user session, the user's subordinate IDs, SELinux's leave for containers to use devices |

Without `--now` the units are written again but a running service keeps its old settings until it is restarted;
the script prints the command.

`install.sh` saves its options in `~/.config/basalt-podman/install.conf`, and a later run takes every option it is
not given from there. So after a rebuild a plain `./install.sh --now` keeps the model folder, the published
address, the host names and the API key. The image is not saved: each run takes `--image`, or its default.
These files, and the ones under `~/.local/share`, are under `XDG_CONFIG_HOME` and `XDG_DATA_HOME` where those
are set.

It fits the units to the host: the `z` option on the mounts where SELinux is on, and no restart back-off on a
systemd before 254. It also takes away what an earlier version of these units left behind: the `basalt-forward`
container and the `basalt-edge` network.

## Build

`./build.sh` stages the Basalt source as `basalt.tar.gz` and assembles the image in four stages, all inside
podman (`podman build --format docker`: the OCI format would ignore the Containerfile's `SHELL`). Built here, the
source is a git archive of the Basalt checkout's HEAD, the same bytes for a given commit, so an unchanged commit
keeps the compile cached. The release workflow passes Basalt's official release archive instead
(`BASALT_TARBALL`).

```sh
git -C ~/git/basalt pull                 # or commit, or switch to what you want built
./build.sh                               # HEAD must be clean; FORCE=1 builds HEAD without the changes
./install.sh --now                       # pin the units to the new image, keeping the saved options, and restart
```

### Variables

| Variable | Default | |
| --- | --- | --- |
| `BASALT_SRC` | `~/git/basalt` | the Basalt checkout. Its HEAD is the image's source: uncommitted changes stay out, and the script refuses a tree that has some |
| `FORCE` | | `1` builds HEAD all the same, without the changes |
| `BASALT_TARBALL`, `BASALT_TARBALL_COMMIT` | | build from a Basalt release archive instead, as the release workflow does; the commit is for the image's label |
| `BASALT_MODELS` | `all` | the architectures compiled into the engine: every model Basalt supports, or a list of architecture ids with `;` between (Basalt's `cmake/models.cmake`) |
| `BUILD_JOBS` | the CPU's threads + 2 | parallel compile jobs |
| `CUDA_IMAGE` | `docker.io/nvidia/cuda:13.1.2-devel-ubuntu24.04` | the builder, and where the CUDA library comes from; a release archive needs Basalt's runtime image |
| `DEBIAN_IMAGE` | `docker.io/library/debian:trixie-slim` | the base of the other build stages |
| `DISTROLESS_IMAGE` | `gcr.io/distroless/cc-debian13:latest` | the runtime |
| `UV_VERSION` | `0.14.0` | the uv release that builds the venv |
| `PYTHON` | `3.14.11` | the CPython version; a release archive needs Basalt's |
| `PULL` | `never` | `newer` takes the base images' updates |
| `REFRESH` | the UTC date | a new value has a source build resolve the newest Python packages again |
| `IMAGE` | `localhost/basalt` | the image's name; another one needs `install.sh --image` |
| `VERSION` | `git describe` of this repository | the tag and the version label |
| `IMAGE_SOURCE` | this repository | the source label |
| `TARGET` | `runtime` | `test` builds the image plus Basalt's test tools, as `<image>-test:<tag>` |
| `NODE_VERSION` | `26.15.0` | the test image's Node.js |

After a build the script lists older tags and the untagged leftovers of rebuilds. Remove them with `podman rmi`
once no unit uses them; `install.sh` prints the ID the units run.

### The stages

1. **pyvenv**, on `debian:trixie-slim`. Downloads the pinned uv release from GitHub and verifies it against the
   checksum published beside it, installs the CPython, and builds the server's venv from Basalt's own list of its
   packages (`pyproject.toml` and `uv.lock`): from a release archive with Basalt's exact pins, from the source
   with each listed package at its newest release ([Python](#python)). `basalt serve` checks the venv against
   `uv.lock` before it starts and refuses any other version, so the venv is the one `uv sync --locked` makes. The
   installed versions are recorded in the image as `/opt/basalt/.venv/requirements.installed.txt`. pip is removed:
   python-build-standalone's CPython ships it, but uv builds the venv and nothing in the image installs packages.
   This stage comes first, so that a network failure stops the build before the compile.
2. **builder**. From the source, on `nvidia/cuda:13.1.2-devel-ubuntu24.04`: unpacks the archive (a stand-in for
   `git` lets Basalt stamp the commit that `build.sh` archived), configures and builds as Basalt's release
   workflow does (`Release`, no tests, `-DBASALT_PYTHON_ENV=OFF`, `-DBASALT_CUDA_RUNPATH=OFF`, and every model
   unless `BASALT_MODELS` names fewer) and packs the tree with Basalt's own `tools/package_release.py`. From a
   release archive, on Basalt's CUDA runtime image (`nvidia/cuda:13.0.2-runtime-ubuntu24.04` at Basalt 0.10.0):
   unpacks the archive as it is. Either way the result is Basalt's release layout (`bin`, `serve` without its
   tests, three tools, `data`, `docs` without its web-only folders, the licences) and cuBLAS from this stage's
   CUDA image. The compile tree is deleted within the same step and never lands in a layer.
3. **rootfs**, on `debian:trixie-slim`. Lays out what the runtime gets besides the copies: the writable HOME,
   `/models`, and the CUDA library in the multiarch library folder, which the loader searches by default
   (distroless has no `ldconfig`).
4. **runtime**, on `gcr.io/distroless/cc-debian13`
   ([what it holds, and what it leaves out](SECURITY.md#the-image)). Copies the tree, the CUDA library and the
   venv with its interpreter from the other stages, compiles the Python to bytecode, and runs
   `image/image-check.py` in the image. The build fails unless every library each program links resolves, cuBLAS
   loads by name, the engine starts, the venv imports every package Basalt lists and holds exactly the versions
   `uv.lock` pins, and `pyproject.toml` pins the same. Then it stamps the version and commit labels and sets the
   default user to `nobody`. Every step here is in exec form, and the health checks are too: there is no
   `/bin/sh`.

A fifth stage, **test**, is not the image: it is the runtime plus pytest, pytest-xdist, safetensors and the two
programs that some of Basalt's server tests start, Node.js and `openssl`, which a stage of their own
(**testtools**) fetches. A build of the image skips both; `TARGET=test ./build.sh` builds them.

### What runs again, and when

With the stage caches kept:

- a change to any tracked file of Basalt runs the compile again;
- `BASALT_MODELS` or `BUILD_JOBS` run only the compile again;
- `UV_VERSION`, `PYTHON` or Basalt's package list run the venv steps again;
- the first build of each UTC day runs the venv steps of a source build again (`REFRESH`), so a cached image is
  at most a day behind PyPI;
- a new commit of this repository runs only the final label step again;
- everything else comes from the cache.

The tag is this repository's: `VERSION`, else `git describe` (`v0.5.1`, `v0.5.1-3-g1a2b3c4` between versions,
`-dirty` with local changes). A rebuild after a Basalt update therefore keeps the tag and moves it, with `latest`,
to the new image, leaving the old one untagged, which is why `install.sh` pins the units to the image ID.
Basalt's version and commit are in the image's `com.devitops.basalt.version` and `.commit` labels;
`org.opencontainers.image.version` and `.revision` are this repository's.

The build names the version of every tool it uses, but two builds of one commit do not give the same image byte
for byte. [SECURITY.md](SECURITY.md#fixed-versions-but-no-identical-rebuild) says what is fixed, what is not, and
what that means for verifying a release; how fixes reach the image is [there as well](SECURITY.md#updates).

`build.sh` can still build a Basalt before 0.8.0, from its `requirements.txt` and with the CUDA runtime beside
cuBLAS. `get.sh` installs none (it asks Basalt's `doctor`, which came with 0.8.0), and the rest of this document
describes Basalt 0.8.0 and later.

## Python

Images built here (plain builds and rel- releases) use CPython 3.14.11 from uv. That is this project's choice:
Basalt supports Python 3.12 and newer, and its CI and its release build use 3.12. The version must not change
Basalt's behaviour. Checked against Basalt 354868317e on 2026-12-11, with 3.14.10, it does not: every Python suite
that Basalt's CI runs (the server's tests, the tool tests, the converter's tests, the migration tests) gave the
same result as on 3.12. 3.14.11 is the same series with its security fixes; the server's tests ran on it on
2026-12-19, with the result they have on 3.14.10.

gh- releases use the Python of Basalt's own release build (3.12 at Basalt 0.10.0), read from Basalt's release
workflow, as they use its CUDA, and Basalt's exact package pins.

Images built here take each package Basalt lists at its newest release instead: Basalt's pins can lag behind
security fixes ([SECURITY.md](SECURITY.md#python-packages)). Basalt pins its packages in `uv.lock`, and
`basalt serve` starts only with exactly the versions `/opt/basalt/uv.lock` pins. So an image built here resolves
that lock again for the newest releases, as Basalt resolves its own: for every Python that Basalt's
`requires-python` names (Basalt's tests ask that of the file). It then pins each package in `pyproject.toml` at
the version it got, as Basalt keeps that file, and carries those two files in place of Basalt's: the lock in the
image is the one its venv was made from. Where the newest release of a package no longer suits the oldest of
those Pythons, uv would lock two versions of it, which `pyproject.toml` cannot pin: the build stops there and
names the package. Basalt's tests, below, are the check that the newer packages still suit Basalt.

## Basalt's tests, in the image

Basalt's test suite has two halves: the server's tests (pytest) and the engine's (ctest). Both run here against an
image, a published one as well as one built here, and both keep to one rule: **a test uses no program of Basalt
but the ones of the image under test.** The tests come from the Basalt checkout (`BASALT_SRC`), and a checkout can
hold the programs of an earlier build, which some tests would take for the built engine and judge in place of the
image's. So in both halves the tests are those of the commit the image holds (its label names it, and the checkout
has to have it), taken out of the checkout clean, and the programs they start are the image's.

`release.sh local` runs both before it publishes anything.

### The server's tests

```sh
test/image.sh <tag>           # in localhost/basalt:<tag>; arguments after it go to pytest in place of its own
test/image.sh ghcr.io/devitops-com/basalt:gh-v0.5.1_basalt-v0.9.0      # a published image, pulled before
```

They run as Basalt's CI runs them (`pytest serve/tests -n auto --dist worksteal`, with Basalt's `conftest.py`),
without network: about half a minute for some 2,500 tests. The tests that still skip need a LAN address or IPv6, a
model pack, the `openai` package or Windows. The script's exit status is pytest's.

- **The test image** is `localhost/basalt-test:<the image's version>`: the image, layer for layer, and on top the
  [test stage](#the-stages). Where there is none yet, the script builds that stage on top of the image as it is.
- **The tree** the tests get is an export of the image's commit (`git archive`: the commit's files and nothing
  else), with the image's own programs, copied out of it, as its `bin/`. The tests that look for the built engine
  there then run, on the engine the image holds, where without a `bin/` they would skip.
- **The lock.** Basalt's tests check the venv against the tree's `uv.lock`, and that lock against its
  `pyproject.toml`: the image's two files stand in for the commit's, since a source build resolves the lock again.
- **Variables:** `BASALT_SRC`; `UV_VERSION`, for the uv that builds a missing test image (default: the
  Containerfile's).

### The engine's tests

```sh
test/engine.sh <tag>                                                     # both halves, in localhost/basalt:<tag>
test/engine.sh ghcr.io/devitops-com/basalt:gh-v0.5.1_basalt-v0.9.0 cpu   # the half that needs no card
test/engine.sh <tag> gpu -R kv_q4_parity                                 # one test: more arguments go to ctest
```

At Basalt 0.9.0 with every model built these are 437 tests, 202 labelled `cpu` and 235 labelled `gpu`. Basalt's CI
runs the first kind; its runners have no card, so the second kind runs only where someone has one. On an RTX PRO
4000 Blackwell the CPU-labelled half takes under a minute and the GPU-labelled half 12 to 16 minutes.

The engine's tests are programs, and a release holds none of them, so they are compiled here. What the rule asks is
that this build is nothing but the tests:

- the tree is a clean clone of the commit the image holds;
- it is compiled in the CUDA devel image of the CUDA the image's programs were built with, configured as they
  were, with the tests on: for a gh- image the CUDA version and the flags of Basalt's own release workflow at that
  commit (13.0.2 and every model at 0.10.0), for an image built here the Containerfile's (13.1.2,
  `BASALT_MODELS`). `test/engine/Containerfile.build` is that compile image and `test/engine/compile.sh` what runs
  in it. The compiled tree is kept for later runs;
- the programs of Basalt that this build makes are deleted, and the tree's `bin/` holds links to the image's own
  (`/opt/basalt/bin`), so the tests that start the engine start the image's;
- the tests run inside the image: the test image (`test/engine/Containerfile`) is the image, layer for layer, and
  on top the tools the tests start (Kitware's `ctest` and `cmake`, a shell and the usual text tools, `git`,
  `readelf`, `cuobjdump`), each added only where the image has no file of that name. The CUDA library, the C and
  C++ libraries and the Python in use are the image's.

Some tests cannot run on every machine, and are skipped: those that need a model's pack (a few name it under
the tree's `models/`, others take it from a variable of their own, such as `BASALT_QWEN35_PACK`, which this
script does not pass on), those that need a second card, and one for AVX-512, which runs only on a CPU that has
it. Skipped tests are listed and do not fail the run. What they would have shown is then not shown: with the
pack of one model on the machine, the other models are tested as far as their tests need no pack.

| Variable | Default | |
| --- | --- | --- |
| `BASALT_SRC` | `~/git/basalt` | the Basalt checkout |
| `BASALT_MODELS` | `all` | for an image built here: the models it was built with |
| `CUDA_IMAGE` | read from the image's kind, as above | another CUDA devel image to compile in |
| `MODEL_DIR` | | a folder of model packs, mounted as the tree's `models/` |
| `STOP_SERVICE` | `no` | `yes` stops the `basalt` service for the GPU-labelled half and starts it again; otherwise a running service is a reason to refuse |
| `NONCRITICAL` | `test/noncritical` | the folder of the analysed failures, below; empty: every failed test fails the run |
| `REUSE` | `no` | `yes` shows the results kept for this very image and does not run the half again |
| `WORK` | `~/.cache/basalt-podman/engine-test` (under `XDG_CACHE_HOME` where that is set) | where the trees, the logs and the results are kept, a folder for each image version |
| `JOBS` | the CPU's threads | parallel compile jobs |

The results are kept in that folder as `results-cpu.tsv` and `results-gpu.tsv`, a line for each test with its name
and what became of it; a run with ctest arguments of its own writes `results-<half>.partial.tsv` instead.

**When a test fails.** A failed test is judged by what it tests, not by whether another image fails it too. The
failure is analysed: what the test checks, what exactly fails, and whether that reaches a user of the image.

- **It matters:** it is fixed, and until then it fails the run and stops a release.
- **It does not matter:** it gets a record, `test/noncritical/<test>.md`, with the analysis, the kind of image
  it holds for (`- Images: rel-`, `gh-` or `all`) and, under "Failure lines", the lines of the test's output that
  name what failed. Several tests that fail in one way share a record, which names them in a line `- Tests:`.
  The run then lets that test's failure through, as long as it is the same failure: the lines of the output
  that hold `FAIL`, `unexpected` or `CUDA error`, or begin with `skip:`, have to be the record's, one for one.
  Another check of that test failing is a new failure, and fails the run.

A line beginning with `skip:` is among them because of one case: a test of Basalt that cannot run says so in
such a line and ends with 77, and ctest counts that as failed wherever Basalt's registration of the test does
not name 77 as its code for skipped. Such a test has not failed and has not been run, and its record says so.

The script says which failed tests are of which kind, and ends with 0 only where none is left unanalysed. A
record states what would change its verdict; it is read again when Basalt, the card or the driver changes.

### Results

`test/results/` holds what both suites and the benchmarks gave for the images of a packaging version:
[v0.5.1](test/results/v0.5.1.md) compares `gh-v0.5.1_basalt-v0.9.0` with `rel-v0.5.1_basalt-fecbc866`.

## Tests on the supported distributions

`install.sh` and `get.sh` are tested on every release that [HOSTS.md](HOSTS.md#supported-distributions) lists, in
guests of the development machine: one libvirt guest for each release, made from the release's cloud image and
thrown away afterwards.

```sh
test/run.sh all                 # every release, against the stand-in: no GPU needed, about 10 minutes a release
test/run.sh fedora45 --keep     # one release; --keep leaves the guest (test/vm.sh ssh fedora45 bpadmin)
test/gpu.sh rocky9              # one release with this host's GPU handed to the guest: the real image and a model
test/vm.sh purge                # take away every guest and volume the tests made
```

| File | What it does |
| --- | --- |
| `test/run.sh NAME... \| all [--keep]` | the test against the stand-in, in a fresh guest of each named release; its log goes to the cache as `logs/NAME.log`, and its exit status is 0 when every check of every release passed |
| `test/gpu.sh NAME [--keep]` | the test with the card, in one guest |
| `test/vm.sh` | makes the guests and takes them away: `fetch NAME...\|all` (download a release's cloud image), `up NAME` (make the guest `bp-NAME`; `--memory MiB`, `--cpus N`, `--disk VOLUME`, `--gpu`), `ssh NAME USER [COMMAND]`, `scp NAME USER FILE... DIR`, `ip NAME`, `list`, `down NAME...\|all`, `purge` |
| `test/guest.sh` | the part that runs inside a guest: it runs `get.sh` as a user would and makes the checks, a line for each |
| `test/gpu-guest.sh` | in the guest that has the card: the NVIDIA driver, the NVIDIA Container Toolkit and the CDI specification |
| `test/lib.sh` | what `run.sh` and `gpu.sh` share |
| `test/matrix.tsv` | the releases: name, family, cloud image |
| `test/recipes/` | a family's recipe where HOSTS.md has none to run as it is: podman from source on Ubuntu 24.04 |
| `test/standin/` | the stand-in image: its Containerfile and the stub that takes the place of `basalt` |

Everything `test/vm.sh` makes in libvirt is named `bp-*`, and it touches nothing else there. The users in a guest
are `bpadmin`, who has `sudo`, and `bpuser`, who has none and installs the service. The cloud images come from the
distributions' own servers over HTTPS and are not verified beyond that: they are what a test guest boots, not
something the host runs.

| Variable | Default | |
| --- | --- | --- |
| `BASALT_TEST_BASE` | `localhost/basalt:latest` | the image the stand-in is made from |
| `BASALT_TEST_CACHE` | `~/.cache/basalt-podman-test` (under `XDG_CACHE_HOME` where that is set) | the downloaded cloud images, the logs, the ssh key made for the guests |
| `BASALT_TEST_LIBVIRT` | `qemu:///system` | libvirt's connection |
| `BASALT_TEST_POOL`, `BASALT_TEST_NET` | `default` | libvirt's storage pool and network. Two checks reach for the gateway of libvirt's `default` network (192.168.122.1), so another network needs that address too |
| `BASALT_TEST_GPU` | | with the card: its PCI functions, every one of its IOMMU group, for example `"02:00.0 02:00.1"` |
| `BASALT_TEST_DRIVER` | | with the card: NVIDIA's installer for the guest, the `.run` file |

**Against the stand-in** (`test/run.sh`). A guest has no GPU, so the service is installed with two stand-ins: an
image that is the release image with a stub in place of the `basalt` program (the same user, HOME, Python and
health check), and a CDI specification that names `nvidia.com/gpu=all` as the NVIDIA Container Toolkit's does and
hands the container the device node `/dev/nvidiactl`, made by hand with no driver behind it. What this tests is
everything between the distribution and the service: podman, its Quadlet generator, systemd, SELinux and the two
installers. It does not test Basalt or the NVIDIA driver. In each guest:

1. the test's administrator runs HOSTS.md's recipe for the family, read out of HOSTS.md itself, so the documented
   commands are the tested ones;
2. a user without `sudo` runs `get.sh` as README has it, piped into bash. It has to stop while the host is not
   ready, and say why: first where SELinux keeps containers from devices, then where there is no CDI
   specification;
3. the administrator does those two things, and `get.sh` has to install: it downloads a small file in place of a
   model pack, writes the configuration, with image input on because that file has the section of an image encoder,
   makes the key, writes the units and starts the service;
4. the installed service is checked: it runs as the user; the model folder is read-only and the cache writable in
   the container, and what it writes is the user's own on the host; the device is there and may be opened; the
   container has no route out, while a container on podman's default network has one; the API wants the key;
   linger is on; a killed server is restarted; the health check has its timer, passes, and fails for a server
   that hangs; a second run of `get.sh` starts the service anew and keeps the key and the configuration, with a
   key file that only its owner may read and with `*` for the host names; the repository's own copy of `get.sh`
   installs nothing, and a release's takes no `install.tar.gz` but its own; the `install.sh` it leaves behind
   changes an option and stays with the release's image; that image has the release's tag; a pre-release installs
   itself with a warning; a pack without an image encoder, and a file that is no pack, get a configuration
   without image input; a stop gets the time the server needs, and a start waits for the model;
5. the guest is rebooted, and the API has to answer again before the service's user has logged in; where SELinux
   is on, it must have refused the service nothing.

What runs is a release's `get.sh`, made in the guest from the working tree by the same script that makes the files of
a published release ([below](#the-files-of-a-release)), for a release that does not exist and whose image is the
stand-in. A `curl` put before the real one in the guest's `PATH` answers for the one thing `get.sh` fetches from
GitHub, its release's `install.tar.gz`, and for the pack on Hugging Face.

**With the card** (`test/gpu.sh`). libvirt hands the host's GPU to one guest (PCI passthrough). Nothing on the host
may use the card meanwhile, so the host's own Basalt is stopped first, and the script refuses while something
computes on the card or the card drives a display. In the guest the NVIDIA driver comes from NVIDIA's installer
and the toolkit from NVIDIA's repository (by best effort: these are not HOSTS.md's recipes), the model folder is a
disk made from one on the host, and what installs the newest release's image is a `get.sh` made for it from the
working tree. Basalt's doctor has to pass, the model has to answer a question through the API, and after a reboot
it has to answer again without a login. With `--keep` the guest `bp-NAME-gpu` stays, and keeps the card until
`test/vm.sh down NAME-gpu`.

The model folder goes into the pool once, as the volume `bp-model.img`; each guest gets a copy-on-write layer
over it:

```sh
truncate -s 36G model.img && /usr/sbin/mkfs.ext4 -m 0 -d ~/.local/share/basalt model.img
virsh -c qemu:///system vol-create-as default bp-model.img 36G --format raw
virsh -c qemu:///system vol-upload --pool default --sparse bp-model.img model.img
```

When the card comes back to the host it can have another device name than before (`/dev/dri/card2` for `card1`,
while a program of the host still holds the old node). The host's CDI specification then names a node that is
gone, and the host's own Basalt does not start until root has written it again
(`sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml`, the toolkit's `nvidia-cdi-refresh` service, or a
reboot). `test/gpu.sh` says so when it sees that.

As run on 2026-12-18, on the development machine (an RTX PRO 4000 Blackwell), each in a guest made for the run:

| Release | podman | systemd | SELinux | Stand-in | With the card |
| --- | --- | --- | --- | --- | --- |
| Debian 13 | 5.4.2 | 257 | | 45 of 45 checks | passed, driver 595.71.05 |
| Ubuntu 24.04.5 | 5.2.5, built from source, with runc | 255 | | 45 of 45 | |
| Ubuntu 26.04.1 | 5.7.0 | 259 | | 45 of 45 | passed, driver 620.73.04 |
| Ubuntu 26.10 | 5.8.6 | 261 | | 45 of 45 | |
| Rocky Linux 9.9 | 5.8.2 | 252 | enforcing | 51 of 51 | passed, driver 595.71.05 |
| Rocky Linux 10.3 | 6.1.4 | 257 | enforcing | 51 of 51 | |
| Fedora 44 | 5.8.1 | 259 | enforcing | 51 of 51 | |
| Fedora 45 | 6.1.3 | 262 | enforcing | 51 of 51 | passed, podman 6.2.1, driver 620.73.04 |
| openSUSE Leap 16.0 | 5.4.2 | 257 | enforcing | 51 of 51 | passed, driver 595.71.05 |
| openSUSE Leap 16.1 | 5.8.2 | 257 | enforcing | 51 of 51 | |
| openSUSE Tumbleweed | 6.2.1 | 262 | enforcing | 51 of 51 | |
| Arch Linux | 6.2.1 | 262 | | 45 of 45 | passed, driver 620.73.04 |

The six more checks where SELinux is on are its own: that `get.sh` stops, and installs nothing, while containers
may use no device; that it refuses the home folder as the model folder; that SELinux enforces; that its refusals
are recorded; and that it refused the service nothing. One run with the card for each family is all the card is
for: what differs between a family's releases is podman and systemd, which the stand-in tests on each. The
stand-in runs are of the installers as they are in the commit that added this table; the runs with the card were
made earlier that day, while the installers were still being changed, the last of them (Arch Linux) with these.

## CI and releases

Two GitHub Actions workflows run on GitHub's own runners:

- **Code scanning** (`.github/workflows/code-scan.yml`): daily, on every push to `main` and on pull requests. Its
  scanners, what they read and where their results go are in [SECURITY.md](SECURITY.md#code-scanning);
  `.github/scripts/shellcheck_sarif.py` turns ShellCheck's findings into the form GitHub takes. `make lint` runs
  the three scanners that need no GitHub here, before a push.
- **Release** (`.github/workflows/release.yml`): makes gh- releases, below. Two scripts in `.github/scripts/` serve
  this workflow and `release.sh local` alike: `fixable-findings.jq` makes the table of fixable findings in the
  release notes, and `release-assets.sh` makes [the files of a release](#the-files-of-a-release).

`.github/dependabot.yml`, the pins and how each is updated: [SECURITY.md](SECURITY.md#updates).

### Releases

This repository's version vX.Y.Z is its packaging version: a git tag on one commit, raised by hand when the
packaging changes (patch for a fix, minor for a feature, major for a breaking change), not when Basalt changes. A
release tag names both versions, and there are two kinds. Both kinds of one vX.Y.Z are tags on the same commit of
this repository, so comparing two such tags on GitHub shows no difference: they differ in the image. Each release
page therefore says first what it is, in its title and in an "At a glance" table.

| | gh-vX.Y.Z_basalt-vA.B.C | rel-vX.Y.Z_basalt-&lt;commit&gt;[-N] |
| --- | --- | --- |
| Basalt | an official release, its `basalt-vA.B.C-linux-x64.tar.gz` unchanged (checked against the SHA-256 GitHub records for it) | the HEAD of the Basalt checkout (`~/git/basalt`, a clone of a Basalt fork), on its origin's main on GitHub (8 hex digits), compiled here |
| CUDA, Python | Basalt's release build's (13.0.2 and 3.12 at Basalt 0.10.0), read from Basalt's release workflow | 13.1.2 and 3.14.11 (this project's) |
| Python packages | Basalt's exact pins (`uv.lock`) | each package Basalt lists, at its newest release at build time ([Python](#python)) |
| Built | on GitHub's runners, by the release workflow | here, by `build.sh`; Basalt's server tests and engine tests run in the image before anything is published |
| Published | `ghcr.io/<owner>/basalt:<tag>` and `latest` (the newest version around Basalt's newest release), attested; a GitHub release ("Latest") with [the files an installation runs](#the-files-of-a-release), the SBOM and the fixable findings; the git tag | `ghcr.io/<owner>/basalt:<tag>` (not attested, `latest` untouched); a GitHub pre-release with the same files, the SBOM and the fixable findings, scanned here; the git tag |
| Started | daily (05:41 UTC) for each new Basalt release, by itself; `./release.sh publish` for a new vX.Y.Z | `./release.sh local`; again with the same commits for new security fixes: rebuild `-2`, `-3`, and so on |
| For | the official Basalt release, as Basalt built it | keeping up with Basalt's main and with security fixes |

What the two kinds mean for trust, the attestations and how to verify them:
[SECURITY.md](SECURITY.md#releases-and-their-provenance).

### The files of a release

An installation runs the files attached to its release, and takes nothing from the repository: neither from `main`
nor from a tag. `.github/scripts/release-assets.sh DIR OWNER/REPOSITORY TAG IMAGE@DIGEST` makes them out of the
checkout it is in, for one release:

| File | What it is |
| --- | --- |
| `get.sh` | the installer, for this release alone. Its repository, its tag, its image's digest and the SHA-256 of its `install.tar.gz` are written into the four lines that the copy in the repository leaves empty or at their default |
| `install.tar.gz` | `install.sh` and the two unit templates. This `install.sh` has the release's image as its default and names the release's own `HOSTS.md` |
| `image.txt` | the image by digest, for the daily scan and for whoever wants only that |

- **`latest`:** `https://github.com/devitops-com/basalt-podman/releases/latest/download/get.sh` is GitHub's address
  for the file in the release marked Latest. That mark goes to gh- releases only, so the address never leads to a
  pre-release.
- **Links:** what these scripts and the release notes link to in the documentation is the release's tag, so that a
  reader gets the text that fits what is installed.
- **A fork's releases** install the fork's images: the repository is written in like the rest.
- **To try a change to `get.sh`,** run the [guest tests](#tests-on-the-supported-distributions). The copy in the
  checkout stops and names the command that installs the newest release.

### Where to find the images

| | gh- | rel- |
| --- | --- | --- |
| Image | `ghcr.io/devitops-com/basalt:gh-vX.Y.Z_basalt-vA.B.C`; `:latest` is the newest gh- | `ghcr.io/devitops-com/basalt:rel-vX.Y.Z_basalt-<commit>[-N]` |
| Release page | [Releases](https://github.com/devitops-com/basalt-podman/releases): the release marked "Latest" and the others without a pre-release mark | [Releases](https://github.com/devitops-com/basalt-podman/releases): the pre-releases |
| Install it | the command on its page, which runs its `get.sh`; or `./release.sh install <tag>`, which verifies the attestations first | the command on its page, which runs its `get.sh` |

Their findings at release time and today, and their SBOMs:
[SECURITY.md](SECURITY.md#security-status-of-the-images).

### release.sh

```sh
./release.sh publish v0.6.0              # new packaging version: tag main's HEAD, release it around Basalt's newest
./release.sh publish v0.6.0 --basalt-release v0.10.0 --install   # around a given Basalt release; then install it here
./release.sh local v0.6.0                # rel-v0.6.0_basalt-<HEAD of ~/git/basalt>: build here, publish, install it
./release.sh dry-run                     # the GitHub build and scans of main, around Basalt's newest; publishes nothing
./release.sh install latest              # or a gh- tag: verify the attestations, then run that release's get.sh
```

| Command | Options | |
| --- | --- | --- |
| `publish vX.Y.Z` | `--basalt-release vA.B.C`, `--install`, `--yes` | a gh- release, by the release workflow; follows the run to the end (Ctrl-C stops the following, not the run), and with `--install` installs the release here |
| `local vX.Y.Z` | `--yes` | a rel- release, built, tested and published from this machine; `BASALT_SRC` names the Basalt checkout. A release holds every model Basalt supports: with `BASALT_MODELS` set to fewer, the command stops |
| `dry-run` | `--basalt-release vA.B.C`, `--branch NAME`, `--yes` | the build and the scans of a branch as pushed (default `main`) on GitHub; publishes nothing, and leaves the SBOM and the scan as the run's artifact `sbom-and-scan` and the files an installation would run as `release-files` |
| `install [TAG \| latest]` | | verify a gh- release, then install it with its own `get.sh` |

`publish`, `local` and `dry-run` show what they will do and ask first; `--yes` answers. `--help` prints the
usage.

**The packaging version.** `publish` and `local` tag a new vX.Y.Z on main's HEAD (main clean, not behind
`origin/main`, the version newer than every one so far). `local` pushes main with the tags. `publish` pushes the
tag, and main only once the release is out: the install command in README.md is for the newest release, and must
not change before there is one. The commit has to carry the version's entry in [CHANGELOG.md](CHANGELOG.md), a line
`## vX.Y.Z (date)` and what changed under it: neither command tags a new version without one. An existing vX.Y.Z is
released as tagged; `local` then needs HEAD to be that commit, since this checkout's `release.sh` makes the
release. A version up to v0.5.2 is not released again: its commit has no installer for a release to carry.

**A release is made by its own version.** `publish` starts the release workflow on the tag vX.Y.Z and not on
`main`, so the workflow itself, its scripts, the build and the attached files are all of that commit, and the
attestation names the tag. What `main` holds since changes no release until it is tagged as a version. That goes
for the workflow's own repairs and for its updated GitHub Actions too: they take effect with the next vX.Y.Z.
Started on a branch, the workflow does a dry run and refuses anything else.

**The daily run** is the one thing that runs on `main`, because GitHub starts scheduled workflows nowhere else. It
only looks: it takes the newest vX.Y.Z and Basalt's newest release, and if their gh- release does not exist yet it
starts the workflow on that version's tag and waits for it, so that a failure there shows as a failure of the daily
run (a Basalt release whose archive is not attached yet is tried again the next day). It fails, and starts nothing,
while the newest version is v0.5.2 or older: that one's releases carry no installer. A gh- release takes a few
minutes: nothing is compiled. The release and its git tag come after the push and the attestations, and `latest`
moves last, so a run that fails leaves no gh- tag or release behind (a new vX.Y.Z tag that `release.sh` pushed
stays). If only moving `latest` fails, the release is complete and `latest` stays on the previous one until the
next release; the workflow's header has the command to move it by hand.

**`local`** builds, tests and packages with the files of the version's commit, in a work tree of its own that it
removes afterwards: what changes in this checkout meanwhile stays out. It builds the Basalt checkout as it is:
clean, and its HEAD pushed to the main of its origin on GitHub (GitHub serves other forks' and pull requests'
commits under a repository's name too: the comparison with its main rules those out). Pull the fork's main from
Basalt's first to release Basalt's newest commits. It always resolves Debian's fixes and the newest Python packages
as of that moment, whatever the day's cache holds; the compile stays cached. Then, in the built image, it runs
[Basalt's server tests](#the-servers-tests) and [its engine tests](#the-engines-tests), both halves, on this
machine's card: the `basalt` service stops for the GPU-labelled half, about a quarter of an hour. Nothing is
published unless the server's tests pass and every engine test that fails has been [analysed and found not
critical](#the-engines-tests); the release notes name those tests and link to their analyses. Released again with
the same two commits, to take fixes that came out since, it gets the next rebuild number:
`rel-vX.Y.Z_basalt-<commit>-2`, `-3`, and so on.

**`install`** downloads the release's `get.sh`, verifies with `gh attestation verify` that the release workflow
made it and the image it names, and the image's SBOM, and runs it. The saved install options stay; a later
`./install.sh --now` in the checkout goes back to the local `localhost/basalt:latest`. A rel- release is not
installed this way, because it has no attestation to verify: its own `get.sh` installs it. `local` ends by running
that one, so this machine gets the release as anybody else does.

### Operational notes

Who can release, and what the workflows may do: [SECURITY.md](SECURITY.md#the-workflows).

- On first publish the `basalt` package is private: make it public in the package's settings so that
  `podman pull` and `gh attestation verify` work without a login.
- GitHub disables scheduled workflows in a public repository after 60 days without activity; switch them on again
  in the Actions tab.
- A gh- release pulls Basalt's CUDA runtime image from Docker Hub anonymously (about 1.6 GiB compressed), which
  counts against Docker Hub's anonymous pull limit for the runner's address.
- CodeQL's default setup must stay off in the repository's settings: it rejects the workflow's own CodeQL
  analysis.
