# basalt-podman: building, releasing and how it works

The developer documentation. [README.md](README.md) is the user's side: what this is, what a machine needs to run it,
and the one command that installs it. Here: what the installed service consists of, `install.sh` and its options,
building the image, the two kinds of release and where their images and security status are, the CI, and notes for
clients such as Claude Code.

## What is installed

- **Image** `localhost/basalt:<tag>` (and `:latest`) built here, or `ghcr.io/devitops-com/basalt:<release tag>` (see
  [where to find the images, and their security status](#where-to-find-the-images-and-their-security-status)): Basalt's release tree — the binaries, the server, the expert profiles, draft vocabularies and
  docs, exactly as Basalt's own release archive lays them out — with the CUDA libraries the engine needs (cuBLAS;
  before Basalt 0.8.0 also the CUDA runtime, which later versions carry inside the programs),
  a CPython venv for the server (uv-managed), on a distroless Debian 13 runtime (no shell, no package manager). Built here, Basalt is compiled from the checkout's
  HEAD (CUDA 13.1.2, Python 3.14.10); on GitHub, a gh- release is Basalt's official release archive, unchanged, with
  the CUDA and Python of Basalt's own release build. No models, no config, nothing from the build host. Pinned, not
  bit-for-bit reproducible: see [Build](#build).
- **Models** mounted read-only at `/models` (default host folder `~/.local/share/basalt`): the `.basalt` pack and
  `basalt_config.json`. Nothing in the container can download a model or change the config: [`get.sh`](README.md#install)
  downloads the pack on the host and writes the config, where the folder has none. Basalt supports
  Qwen3.8-Flash-Next, DeepSeek-V4.1-Flash, Qwen3.8-27B, Qwen4-35B-A3B, Qwen3.6-35B-A3B, Hy4-flash, Inkling 2 Mini,
  ERNIE-5.5-Flash, Gemma 4 and GLM-5.3-Flash — with their packs (where published; GLM-5.3-Flash has none) and support
  details in [Basalt's models docs](https://github.com/jesdga95/basalt/blob/main/docs/models/index.md). The image
  compiles the engine for the architectures `BASALT_MODELS` names (default `qwen4exp`, shared by Qwen4-35B-A3B and
  Qwen3.8-Flash-Next); serving a different one means building with its architecture id.
- **Cache** `~/.cache/basalt` mounted read-write: the engine log (`<model id>/engine.log`), the conversation disk cache
  (`<model id>/conversations`) and the token totals (`basalt_config.totals.json`).
- **Network** the `basalt` container is on an internal network only (`basalt-internal`, 10.89.5.0/24): no gateway, so
  no route out and no DNS beyond it. It publishes the API on `0.0.0.0:8080` itself: podman's rootless port forwarder
  delivers each connection into the container, which cannot open one out. Basalt sees every request come from the
  container's own address, never as a local one, so the API key and Basalt's remote-only rules always apply. The API
  is plain HTTP: the API key and every prompt cross the network unencrypted.
- **User** the image's default user is `nobody`; the unit runs the server as the host user's id (`UserNS=keep-id`,
  `User=<uid>:<gid>`), so the cache mount's files stay the user's own.
- **Health** at start `basalt` reports ready once its model has loaded (`basalt-health` on `/health`), so `systemctl
  --user start` waits for the load (up to 10 minutes: 300 checks 2 s apart and `TimeoutStartSec=600`; raise both for a
  slower load). Afterwards a liveness check every 30 s: a server that stops answering
  for three checks is killed and systemd restarts it. Failed starts are retried every 10 s, backing off to 5 minutes. On
  stop the engine gets 100 s to write its conversations to the disk cache.
- **GPU** through the NVIDIA CDI device `nvidia.com/gpu=all` (`nvidia-ctk cdi list`).

## Prerequisites

The build host and the run host are usually the same machine.

**Build host** (runs `./build.sh`):

- Software: `podman` (multi-stage builds; tested with 5.4.2 here, and the release workflow builds with Ubuntu 24.04's
  4.9.3), `git`, and the coreutils. That is all: no cmake, no ninja, no CUDA toolkit, no Python and no uv on the
  host. The engine compiles inside the builder image; the checkout only has to be a git repository with a committed
  HEAD.
- Network, first build: the bases (`docker.io/nvidia/cuda:13.1.2-devel-ubuntu24.04` — the largest single
  download —, `docker.io/library/debian:trixie-slim` for the build stages and `gcr.io/distroless/cc-debian13` for the
  runtime); the apt repositories (Ubuntu's and NVIDIA's CUDA repository
  for the builder's cmake, ninja and Python; Debian's for curl); GitHub (the pinned
  uv release, and CPython from python-build-standalone); PyPI (the venv's packages); for the test image
  (`TARGET=test`) also nodejs.org (the pinned Node.js release) and PyPI again (pytest). With the default `PULL=never` the
  bases must already be local — the script says so and exits; `PULL=newer` pulls as needed.
- Network, later builds: none while the build stages' cached layers are kept (see [Build](#build)). `podman image
  prune` or `podman system prune` removes them; the next build then downloads and compiles everything again.
- GPU: the build itself needs none — the engine compiles for sm_120 (Blackwell) with no device present, and nothing
  runs CUDA during it. But build and run host are usually one machine, which does need the GPU the **Run host**
  requirements below describe.
- RAM: the compile is the hungry part — Ninja runs CPU threads + 2 nvcc jobs by default. Where the builder gets
  OOM-killed, lower the parallelism: `BUILD_JOBS=<n> ./build.sh`.
- Disk: the CUDA builder base (about 7 GB unpacked), the stage caches (several GB: they are what makes a rebuild fast)
  and each built image (about 1.3 GB). `podman rmi docker.io/nvidia/cuda:13.1.2-devel-ubuntu24.04` reclaims the CUDA
  base when you do not rebuild often; the next build then asks for a pull.
- CPU: build time scales with cores and memory; the engine compile is the dominant cost (about 4 minutes on 24 cores
  here).

**Run host**: [README.md, Requirements](README.md#requirements) (the GPU, the driver, GPU access for podman's
containers, podman and systemd). `install.sh` checks linger and says so; `get.sh` asks Basalt's doctor about the GPU.

Tested on: Debian 13, podman 5.4.2, systemd 257, an NVIDIA RTX PRO 4000 Blackwell.

## Use

A machine that only runs Basalt needs none of this: [`get.sh`](README.md#install) installs a release with one
command. It fetches the release's own `install.sh` and unit templates (kept in
`~/.local/share/basalt-podman/<release>/`), pulls the image by digest, asks Basalt's `doctor` in the image about the
machine, makes the model folder with a pack and a `basalt_config.json` where there is none, makes an API key on a
first install, and then runs that `install.sh`: everything below about `install.sh` holds for an install made that
way. `get.sh --help` has its options and what it takes on trust. From a checkout, with an image built here:

```sh
./build.sh                                                  # compile Basalt's HEAD into the image (the checkout must
                                                            # be clean, or FORCE=1 — the image holds HEAD only either way)
./install.sh --api-key-file ~/.config/basalt/api-key --now  # first install: write the units, check the network, start
systemctl --user status basalt
journalctl --user -u basalt -f          # the server's console; the engine log is in ~/.cache/basalt/<model id>/
systemctl --user stop basalt
```

`install.sh` saves its options in `~/.config/basalt-podman/install.conf`; a later run takes every option it is not
given from there, so after a rebuild a plain `./install.sh --now` keeps the model folder, the published address, the
host names and the API key. Only `--no-api-key` removes the key. The image is not saved: each run takes `--image` or
the local build, `localhost/basalt:latest` (`./release.sh install` passes the release's image).

The API: `http://<address>:8080/v1` (OpenAI and Anthropic), the stats page at `http://<address>:8080/`. Use the
machine's LAN address (`ip -br addr`) where its host name does not resolve to it on the clients.

`install.sh` options (each but `--image` defaults to the last install's value, else to the default shown):

| Option | Default | |
| --- | --- | --- |
| `--model-dir DIR` | `~/.local/share/basalt` | mounted read-only at `/models`; must hold `basalt_config.json` ([`get.sh`](README.md#install) makes the folder, with a model and a config) |
| `--cache-dir DIR` | `~/.cache/basalt` | mounted read-write |
| `--publish ADDR:PORT` | `0.0.0.0:8080` | `127.0.0.1:8080` for this machine only |
| `--allowed-host NAME` | `hostname`, `hostname`.local | names clients use for this machine; only checked without an API key (IPs always pass Basalt's Host check) |
| `--api-key-file FILE` | none | require the key on FILE's first line on `/v1/*`, `/metrics` and `/api/*` (Basalt takes keys only on its command line) |
| `--no-api-key` | | remove the saved key: the API is then open to anyone who can reach it |
| `--image REF` | `localhost/basalt:latest` | the units name its image ID, so a rebuild changes nothing until `install.sh` runs again |
| `--now` | | recreate the networks, check that `basalt-internal` is internal, (re)start (waits for the model) |

Without `--now` the units are rewritten but running services keep their old settings until restarted; the script
prints the command.

`build.sh` reads `BASALT_SRC` (default `~/git/basalt`; HEAD is the image's source — uncommitted changes stay out, and
the script refuses a dirty tree unless `FORCE=1`), `BASALT_TARBALL` and `BASALT_TARBALL_COMMIT` (build from a Basalt
release archive instead; the release workflow's way), `BASALT_MODELS` (`qwen4exp`; `all` or a `;` list, see Basalt's
`cmake/models.cmake`), `BUILD_JOBS` (parallel compile jobs; default Ninja's, CPU threads + 2), `CUDA_IMAGE` (builder
and CUDA libraries, default `docker.io/nvidia/cuda:13.1.2-devel-ubuntu24.04`; a release archive needs Basalt's
runtime image), `DEBIAN_IMAGE` (the build stages, default `docker.io/library/debian:trixie-slim`), `DISTROLESS_IMAGE`
(the runtime, default `gcr.io/distroless/cc-debian13:latest`), `UV_VERSION` (`0.13.13`),
`PYTHON` (`3.14.10`; a release archive needs Basalt's), `IMAGE` (`localhost/basalt`; another name needs
`install.sh --image`), `VERSION` (the tag and version label; default `git describe` of this repository), `REFRESH`
(default the UTC date; a new value re-resolves a source build's newest Python packages), `PULL` (`never`; `newer` takes
the bases' updates, which is how the runtime's fixes arrive), `IMAGE_SOURCE` (the source label), `TARGET` (`runtime`;
`test` builds the image plus Basalt's test tools as `<image>-test`) and `FORCE=1`. It lists older tags and the untagged leftovers of
rebuilds; remove them with `podman rmi` once no unit uses them (`install.sh` prints the ID the units run).

## Build

`./build.sh` stages the Basalt source as `basalt.tar.gz` and assembles the image in four stages, all inside podman
(`podman build --format docker`: the OCI format would ignore the Containerfile's `SHELL`).
Locally that source is a git archive of the Basalt checkout's HEAD (byte-identical for a given commit, so an unchanged
commit keeps the compile cached); the release workflow passes Basalt's official release archive instead
(`BASALT_TARBALL`).

1. **pyvenv** — `debian:trixie-slim`. Downloads the pinned uv release from GitHub and verifies it against the checksum
   asset published beside the tarball (the release is immutable on GitHub), installs the CPython (`3.14.10` here;
   Basalt's for a release archive), and builds the server's venv from Basalt's own list of its packages
   (`pyproject.toml` and `uv.lock`; `requirements.txt` before Basalt 0.8.0): from a release archive with its exact
   pins, as Basalt's release has them; from the source with each listed package at its newest release
   (`PYTHON_PINS=newest`, resolved again daily with `REFRESH`). From 0.8.0 on `basalt serve` checks the venv against
   `uv.lock` before it starts and refuses any other version, so the venv is the one `uv sync --locked` makes, as
   Basalt's own build makes it; for the newest packages the lock is resolved again first (see [Python](#python)) and
   the image carries that lock in place of Basalt's. The installed versions are recorded in the image
   as `/opt/basalt/.venv/requirements.installed.txt`. pip goes: python-build-standalone's CPython ships it (with
   libraries it vendors, an old setuptools among them), but uv builds the venv and nothing in the image installs
   packages. It comes first, so a network failure stops the build before the compile. The uv binary itself stays out
   of the final image.
2. **builder** — from the source: `nvidia/cuda:13.1.2-devel-ubuntu24.04`; unpacks the archive (a stand-in `git` lets
   Basalt stamp the real commit, the one `build.sh` archived), configures and builds as Basalt's release workflow
   does (`Release`, no tests, the default target, and from Basalt 0.8.0 on `-DBASALT_PYTHON_ENV=OFF` and
   `-DBASALT_CUDA_RUNPATH=OFF`: the venv is the pyvenv stage's work, and the programs get no RUNPATH of the build's
   CUDA folder; `-DBASALT_MODELS=qwen4exp` by default) and packs the tree with
   Basalt's own `tools/package_release.py`. From a release archive: Basalt's CUDA runtime image (e.g.
   `nvidia/cuda:13.0.2-runtime-ubuntu24.04`); unpacks the archive as it is. Either way `/out` gets Basalt's release
   layout — `bin`, `serve` (without its tests), three tools, `data`, `docs` (without its web-only folders), the
   licences — and the CUDA libraries the engine needs, from this stage's CUDA image: cuBLAS (linked before Basalt
   0.8.0; from 0.8.0 on the engine loads it by name on first use) and, only where a program links it, the CUDA runtime
   (from 0.8.0 on it is inside the programs). The compile tree is deleted within the same step and never lands in a
   layer.
3. **rootfs** — `debian:trixie-slim`. Lays out what the runtime gets besides the copies: the writable HOME, `/models`
   and the CUDA libraries in the multiarch library directory (distroless has no `ldconfig`; the loader searches that
   directory by default).
4. **runtime** — `gcr.io/distroless/cc-debian13`: Debian 13's libc, libgcc, libstdc++, OpenSSL, zlib, zstd, CA
   certificates and time zones, and nothing else: no shell, no package manager, no Debian package added. Copies the
   tree, the CUDA libraries and the venv with its interpreter from the other stages; byte-compiles the Python; runs
   `image-check.py` in the image (every library each executable links resolves, cuBLAS loads by name, the engine
   starts, the venv imports every package Basalt lists and, where Basalt has a `uv.lock`, holds exactly the versions
   it pins — Basalt's own check, the one `basalt serve` makes before it starts — with `pyproject.toml` pinning the
   same: the build fails otherwise); stamps the
   version and commit labels; sets the default user
   to `nobody`. Every step here is in exec form, and the health checks are too (no `/bin/sh`). No FFmpeg: Basalt's
   video input is optional and stays off (see [Notes](#notes)).

A fifth stage, **test**, is not the image: the runtime plus pytest and pytest-xdist and the two programs some of
Basalt's server tests start (Node.js, for the console page's scripts, and `openssl`, for a test certificate; a stage
of their own, **testtools**, fetches them, and a build of the image skips it), for `release.sh` to run Basalt's
server tests in the image it releases, as Basalt's CI runs them (`TARGET=test ./build.sh` builds it).

What re-runs when (with the stage caches kept): any change to a tracked Basalt file re-runs the compile; changing
`BASALT_MODELS` or `BUILD_JOBS` re-runs only the compile; `UV_VERSION`, `PYTHON` or Basalt's package list (`uv.lock`
with `pyproject.toml`, or `requirements.txt`) re-run the venv steps; a new commit of this repository re-runs only the final label step; the first build of each UTC day re-runs the
venv steps of a source build (the newest packages; `REFRESH`, default the date), so a cached image is at most a day
behind PyPI's releases; everything else hits cached layers. The tag
is this repository's (`VERSION`, a release tag, else `git describe`: `v0.1.0`, `v0.1.0-3-g1a2b3c4` between versions,
`-dirty` with local changes), so a rebuild after a Basalt update keeps a describe tag and moves it and `latest` to the new image, leaving the old
one untagged — which is why `install.sh` pins the units to the image ID. Basalt's version and commit are in the
`com.devitops.basalt.version` and `.commit` labels.

Pinned, not reproducible: the bases are tags (the release workflow records their digests in the release notes), the
build stages' apt packages are whatever the distributions serve at build time, and nvcc output differs between builds
of the same commit. Security fixes for the runtime's packages come with a newer distroless base, which Google rebuilds
as Debian publishes them: `PULL=newer` takes it (the release workflow and `release.sh local` always do; a plain local
build keeps the base it has).

Rebuild after a Basalt change:

```sh
git -C ~/git/basalt pull                 # or commit / switch to what you want built
./build.sh                               # HEAD must be clean; FORCE=1 builds HEAD without the changes
./install.sh --now                       # pin the units to the new image (keeping the saved options) and restart
```

## Python

Images built here (plain builds and rel- releases) use CPython 3.14.10 from uv. That is this project's choice: Basalt
itself supports Python 3.12 and newer, and its CI and its release build use 3.12. The version must not change Basalt's
behaviour, and checked against Basalt 354868317e (2026-12-11) it does not: every Python suite Basalt's CI runs — the
server's 2,034 tests, the tool tests, the converter's 425 tests, the migration tests — gives the same result on 3.14.10
(the image's own interpreter, plus the host for the 16 server tests that need Node.js, `openssl` or a LAN address the
container lacks) as on 3.12. gh- releases use the Python of Basalt's own release build (3.12 at v0.7.3), read from
Basalt's release workflow, as they use its CUDA, and Basalt's exact package pins. Images built here take each package
Basalt lists at its newest release instead (another Python anyway): Basalt's pins can lag behind security fixes (its
`pillow==12.3.0` has 43 known vulnerabilities fixed in 13.0.0). The image records what it installed in
`/opt/basalt/.venv/requirements.installed.txt`; the server tests below are the check that the newer packages still
suit Basalt. From 0.8.0 on Basalt pins its packages in `uv.lock`, and `basalt serve` starts only with exactly the
versions `/opt/basalt/uv.lock` pins. So an image built here resolves that lock again, for the newest releases and for
its own Python alone (`requires-python` becomes `==3.14.*`, which gives one version of each package), pins each
package in `pyproject.toml` at the version it got, as Basalt keeps that file, and carries those two files in place of
Basalt's: the lock in the image is the one its venv was made from.

After a Basalt update, run its server tests in the image, as Basalt's CI runs them (`pytest serve/tests -n auto
--dist worksteal`, with Basalt's `conftest.py`), against a checkout of the same commit and without network; about half
a minute for its roughly 2,100 tests. The test stage is the image plus pytest, pytest-xdist, Node.js (`NODE_VERSION`,
default 26.15.0, the official build, verified against the checksums published with it) and `openssl`, so the tests
that start those two run in it too; the tests that still skip there need a LAN address or IPv6 (the run has no
network), a model pack, the `openai` package or Windows. Its default command is
that one (`release.sh local` does the same before every rel- release):

```sh
TARGET=test ./build.sh                  # builds localhost/basalt-test:<tag>, on top of the image ./build.sh made
podman run --rm --network none --userns=keep-id -v ~/git/basalt:/src:ro -w /src -e PYTHONDONTWRITEBYTECODE=1 \
    localhost/basalt-test:<tag>
```

From Basalt 0.8.0 on its tests check the venv against the checkout's `uv.lock`, and that lock against its
`pyproject.toml`: the image's two files have to stand in for the checkout's, mounted over them (`release.sh local`
does that too):

```sh
ctr=$(podman create localhost/basalt:<tag>)
for f in pyproject.toml uv.lock; do podman cp "$ctr:/opt/basalt/$f" - | tar -xO > "/tmp/$f"; done; podman rm "$ctr"
podman run --rm --network none --userns=keep-id -v ~/git/basalt:/src:ro \
    -v /tmp/pyproject.toml:/src/pyproject.toml:ro -v /tmp/uv.lock:/src/uv.lock:ro \
    -w /src -e PYTHONDONTWRITEBYTECODE=1 localhost/basalt-test:<tag>
```

A failure that 3.12 does not show is a 3.14 difference to investigate before deploying the image.

## CI and releases

Two GitHub Actions workflows run on GitHub's own runners:

- **Code scanning** (`.github/workflows/code-scan.yml`): daily (03:17 UTC), on every push to `main` and on pull
  requests. CodeQL (the workflows and the Python scripts), zizmor (workflow security), Hadolint (the Containerfile;
  `.hadolint.yaml`), ShellCheck (`build.sh`, `get.sh`, `install.sh`, `release.sh`) and Trivy (misconfigurations and secrets in
  the repository, `.trivyignore`; on the daily run also the packages of the newest published image, against that day's
  vulnerability data). Results go to the repository's Security tab as code scanning alerts; the jobs fail only when a
  scanner cannot run.
- **Release** (`.github/workflows/release.yml`): makes gh- releases, below.

### Releases

This repository's version vX.Y.Z is its packaging version: a git tag on one commit, bumped by hand when the packaging
changes (patch for a fix, minor for a feature, major for a breaking change), not when Basalt changes. A release tag
names both versions, and there are two kinds. Both kinds of one vX.Y.Z are tags on the same commit of this repository,
so comparing two such tags on GitHub shows no difference: they differ in the image. Each release page therefore says
first what it is, in its title and in an "At a glance" table:

| | gh-vX.Y.Z_basalt-vA.B.C | rel-vX.Y.Z_basalt-&lt;commit&gt;[-N] |
| --- | --- | --- |
| Basalt | an official release, its `basalt-vA.B.C-linux-x64.tar.gz` unchanged (checked against the sha256 GitHub records for it) | the HEAD of the Basalt checkout (`~/git/basalt`, a clone of a Basalt fork), on its origin's main on GitHub (8 hex digits), compiled here |
| CUDA, Python | Basalt's release build's (13.0.2 and 3.12 at v0.7.3), read from Basalt's release workflow | 13.1.2 and 3.14.10 (this project's) |
| Python packages | Basalt's exact pins (`uv.lock`; `requirements.txt` before Basalt 0.8.0) | each package Basalt lists, at its newest release at build time (from Basalt 0.8.0 on with `uv.lock` resolved again for them: see [Python](#python)) |
| Built | on GitHub's runners, by the release workflow | here, by `build.sh`; Basalt's server tests run in the image before anything is published |
| Published | `ghcr.io/<owner>/basalt:<tag>` and `latest` (the newest version around Basalt's newest release), SLSA build provenance and SPDX SBOM attestations, a GitHub release ("Latest") with the SBOM, the digest (`image.txt`) and the fixable findings, the git tag | `ghcr.io/<owner>/basalt:<tag>` (not attested, `latest` untouched), a GitHub pre-release with the SBOM, the digest and the fixable findings (scanned here), the git tag |
| Started | daily (05:41 UTC) for each new Basalt release, by itself; `./release.sh publish` for a new vX.Y.Z | `./release.sh local`; again with the same commits for new security fixes: rebuild `-2`, `-3`, … |
| For | the official Basalt release, as Basalt built it | keeping up with Basalt's main and with security fixes |

### Where to find the images, and their security status

| | gh- | rel- |
| --- | --- | --- |
| Image | `ghcr.io/devitops-com/basalt:gh-vX.Y.Z_basalt-vA.B.C`; `:latest` is the newest gh- | `ghcr.io/devitops-com/basalt:rel-vX.Y.Z_basalt-<commit>[-N]` |
| Release page | [Releases](https://github.com/devitops-com/basalt-podman/releases): the release marked "Latest" and the others without a pre-release mark | [Releases](https://github.com/devitops-com/basalt-podman/releases): the pre-releases |
| Security at release time | the release page's "Security at release time": the fixable findings (with a fixed version) as a table, and the count of all | the same section on its pre-release page (scanned here by `release.sh` with the same pinned Trivy) |
| Security today | the Security tab ([code scanning](https://github.com/devitops-com/basalt-podman/security/code-scanning), tool Trivy, category `trivy-image-gh`): the newest gh- image re-scanned daily, all findings | the same, category `trivy-image-rel`: the newest rel- image re-scanned daily |
| Every package | `sbom.spdx.json` on the release page, also attested | `sbom.spdx.json` on the pre-release page |
| Provenance | `gh attestation verify oci://ghcr.io/devitops-com/basalt@<digest> --repo devitops-com/basalt-podman` (`release.sh install` does it) | none: built on a local host, not attested |
| Run it | `./release.sh install latest` or `install <tag>` | `podman pull <image>@<digest>`, then `./install.sh --image <image>@<digest> --now` (the pre-release page has the command) |

Only fixable findings are tabled on the release pages: the others have no fixed version in their distribution or on
PyPI yet, so no rebuild could remove them; all findings stay in the Security tab. The two kinds differ by design: a
gh- image carries Basalt's release exactly as Basalt built it, its Python pins included (so it shows the findings
those pins have, e.g. `pillow==12.3.0`); a rel- image takes the newest Python packages and Debian's newest fixes
whenever it is released, and a rebuild (`-2`, `-3`, …) takes the ones that came out since.

The daily run takes the newest vX.Y.Z and Basalt's newest release; if their gh- release does not exist yet, it makes
it (a Basalt release whose archive is not attached yet is tried again the next day). A gh- release builds the
vX.Y.Z tag's commit, whatever main holds since; the release and its git tag come after the push and both attestations,
and `latest` moves last, so a failed run leaves no gh- tag or release behind (a new vX.Y.Z tag that `release.sh`
pushed stays). If only moving `latest` fails, the release is complete and `latest` stays on the previous one until the
next release; the workflow's header has the command to move it by hand. A gh- release takes a few minutes: nothing is compiled.
`release.sh` does every step:

```sh
./release.sh publish v0.2.0              # new packaging version: tag main's HEAD, release it around Basalt's newest
./release.sh publish v0.2.0 --basalt-release v0.7.2 --install   # around a given Basalt release; then install it here
./release.sh local v0.2.0                # rel-v0.2.0_basalt-<HEAD of ~/git/basalt>: build here, push, switch to it
./release.sh dry-run                     # the GitHub build and scans of main, around Basalt's newest; publishes nothing
./release.sh install latest              # or a gh- tag: verify both attestations, pull by digest, switch the units
```

A rel- release always resolves Debian's fixes and the newest Python packages as of that moment (it forces the
refresh, whatever the day's cache holds; the compile stays cached). Released again with the same two commits, to take
fixes that came out since, it gets the next rebuild number: `rel-v0.1.0_basalt-6e3452c2-2`, `-3`, …

`publish` and `local` tag a new vX.Y.Z on main's HEAD (main clean, not behind `origin/main`, the version newer than
every one so far) and push main with the tags; an existing vX.Y.Z is released as tagged (`local` then needs HEAD to be
that commit, since it builds this checkout). `local` builds the Basalt checkout as it is (`~/git/basalt`, a clone of a Basalt fork; `BASALT_SRC` names another):
clean, and its HEAD pushed to the main of its origin on GitHub (GitHub serves other forks' and pull requests' commits
under a repository's name too: the comparison with its main rules those out). Pull the fork's main from Basalt's first to
release Basalt's newest commits. It runs Basalt's server tests in the built image against that checkout, without
network, as Basalt's CI runs them (pytest across all CPUs, about half a minute), and publishes nothing unless they pass. It also needs gh's `write:packages`
scope (`gh auth refresh -s write:packages`) to push the image. Each shows what it will do and asks first; `publish`
follows the run to the end (Ctrl-C stops following, not the run). `install` verifies both attestations of the
release's digest with `gh attestation verify`, pulls that digest and runs the release's own
`install.sh --image ghcr.io/<owner>/basalt@<digest> --now` with that release's unit templates (the saved install
options stay; a later `./install.sh --now` goes back to the local `localhost/basalt:latest`).

Actions are pinned to commit SHAs and the tool images to digests; Dependabot proposes the action updates weekly
(after a 7-day cooldown). Operational notes:

- On first publish the `basalt` package is private: make it public in the package's settings so `podman pull` and
  `gh attestation verify` work without a login.
- The daily run releases without asking; anyone with write access can also start the workflow by hand. A protected
  environment with reviewers would require an approval per release.
- GitHub disables scheduled workflows in a public repository after 60 days without activity; re-enable them in the
  Actions tab.
- A gh- release pulls Basalt's CUDA runtime image from Docker Hub anonymously (about 1.6 GiB compressed), which counts
  against Docker Hub's anonymous pull limit for the runner's address.
- CodeQL's default setup must stay off: it rejects the workflow's own CodeQL analysis.

## Claude Code

Give Claude Code its own config directory and a `settings.json` whose `env` block carries the connection and the
model names, then start it with `CLAUDE_CONFIG_DIR` pointing there:

```sh
mkdir -p ~/.claude-basalt        # any directory name; it holds this setup apart from ~/.claude
$EDITOR ~/.claude-basalt/settings.json
CLAUDE_CONFIG_DIR=$HOME/.claude-basalt claude
```

```json
{
  "env": {
    "ANTHROPIC_BASE_URL": "http://<address>:8080",
    "ANTHROPIC_AUTH_TOKEN": "<the first line of the key file install.sh --api-key-file reads>",
    "ANTHROPIC_MODEL": "qwen4",
    "ANTHROPIC_DEFAULT_HAIKU_MODEL": "qwen4",
    "ANTHROPIC_DEFAULT_SONNET_MODEL": "qwen4",
    "ANTHROPIC_DEFAULT_OPUS_MODEL": "qwen4",
    "CLAUDE_CODE_SUBAGENT_MODEL": "qwen4",
    "CLAUDE_CODE_MAX_CONTEXT_TOKENS": "524288",
    "CLAUDE_CODE_AUTO_COMPACT_WINDOW": "480000",
    "API_TIMEOUT_MS": "3600000",
    "CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS": "1",
    "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"
  }
}
```

- `ANTHROPIC_BASE_URL` is where `install.sh --publish` exposes the API — Basalt serves the Anthropic protocol under
  `/v1`, so the base carries no `/v1` suffix. Use the server's LAN address where its host name does not resolve to it.
- `ANTHROPIC_AUTH_TOKEN` goes out as `Authorization: Bearer` (Basalt also accepts `x-api-key`) and must equal the first
  line of the key file. Without a key on the server keep the line with any placeholder value: Claude Code treats a base
  URL alone as no credential and asks you to log in. Basalt then checks the `Host` header instead (with a key that
  check is off), so reach it by IP address or list the names clients use with `--allowed-host`. Make the file private
  (`chmod 600`): it holds the key, and both cross the network in plain HTTP.
- The model names: with one model loaded, Basalt serves any model name with it, so no call fails over a name. Remap
  every tier (main, haiku for Claude Code's background calls, sonnet, opus, subagents) to the served alias anyway:
  Claude Code applies its Claude-specific behaviour to `claude-*` names, and `CLAUDE_CODE_MAX_CONTEXT_TOKENS` applies to
  names it does not recognise.
- Context: `CLAUDE_CODE_MAX_CONTEXT_TOKENS` and `CLAUDE_CODE_AUTO_COMPACT_WINDOW` sized to the served model (512K
  context → `524288` / `480000`); `API_TIMEOUT_MS` for long prompt reads.
- `CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS=1` keeps Claude Code's pre-release request fields away from Basalt (it
  ignores or drops them silently); `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1` keeps Claude Code off Anthropic's own
  endpoints.

## Notes

- No video input: the image has no FFmpeg, which Basalt loads at run time only for video; the server starts with
  `video off` and refuses a video with the reason. FFmpeg's libraries and their dependencies carried most of the
  image's vulnerable packages.

- The engine in the image stamps its real Basalt commit (10 characters, as Basalt's own builds), the same commit the
  image's `com.devitops.basalt.commit` label names; `org.opencontainers.image.version` and `.revision`, like the tag,
  are this repository's (its version and commit).
- Settings live in the model folder's `basalt_config.json`, edited on the host; restart `basalt` after a change. The
  container's command line sets `--config`, `--host 0.0.0.0`, `--port 8080`, `--totals-file` (in the cache),
  `--allowed-host` and, with a key, `--api-key-file`; they win over the config.
- The server container's root file system is writable: the NVIDIA CDI hook writes library links into it at start
  (`ReadOnly=true` makes the hook fail). `/models` stays read-only.
- Keep the reasoning effort fixed within a long conversation: Qwen4 states it in the first system turn, so a change
  makes the server read the whole context again.
