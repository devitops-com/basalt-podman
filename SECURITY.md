# basalt-podman: security

Everything about the security of this packaging in one place: how to report a problem, what the installed service
is and is not protected against, how the container is set up, what the image holds, how a release is built, checked
and verified, which scans run and when, and how updates arrive. [README.md](README.md) is the user's side,
[HOSTS.md](HOSTS.md) the preparation of the machine, [BUILD.md](BUILD.md) the developer documentation; where one of
them touches security it points here.

## Reporting a vulnerability

Report it privately, on GitHub: the repository's Security tab, "Report a vulnerability"
([the form](https://github.com/devitops-com/basalt-podman/security/advisories/new)). Please do not open a public
issue for it.

- **What belongs here:** the image as built here, the systemd units, `get.sh`, `install.sh`, `build.sh`,
  `release.sh` and the GitHub workflows.
- **What belongs to Basalt:** the server and the engine themselves. Report those to
  [Basalt](https://github.com/jesdga95/basalt); a fix reaches this image with Basalt's next release, which the
  release workflow packages by itself within a day.
- **A known vulnerability in a package of the image** (Debian's or Python's) usually shows in the daily scan
  already ([security status of the images](#security-status-of-the-images)). Say so if a release should be rebuilt
  sooner for it.

Fixes come as new releases; a published image is never changed. A fix in this packaging is a new packaging version,
released as gh- and as rel-. A fix in one of the image's packages reaches a rel- image when it is released again,
and a gh- image with the next packaging version or Basalt release ([updates](#updates)). The newest release of
each kind is the one scanned every day; an older one is not rebuilt. Running the install command again moves an
installation to the newest gh- release.

## In short

What the setup gives:

- No root: podman runs rootless under a systemd user unit, the server runs as the installing user's id, without
  capabilities and unable to gain privileges.
- No way out: the container is on an internal network and can open no connection to any other machine. The
  published port is the only way in.
- Nothing to change: the models and the configuration are mounted read-only, and the image holds no model, no
  configuration and nothing from the machine it was built on.
- Little to attack with: the image is distroless. It has no shell, no package manager, no pip, no compiler.
- An API key guards the API from the first start.
- A release can be verified: the image of a gh- release is built on GitHub, attested there, and pulled by digest.
- It is watched: the code is scanned on every push and daily, the newest published images again every day.

What it does not give:

- **No encryption on the wire.** The API is plain HTTP: the key and every prompt cross the network unencrypted
  ([the API](#the-api)).
- **One key for everything.** Whoever has the key has the whole API.
- **No protection from the installing user or from root.** The key, the conversation cache and the logs are
  ordinary files of that user.
- **The GPU is shared with the host.** The container uses the host's NVIDIA driver through its device nodes; a
  flaw in that driver is not contained by the container.
- **The container's root file system is writable** (the model folder is not): the NVIDIA hook needs it.
- **rel- pre-releases are not attested.** They are built on a local machine.

## The container

The units are `quadlet/basalt.container.in` and `quadlet/basalt-internal.network`; `install.sh` renders them into
`~/.config/containers/systemd`. The tests on the supported distributions check, in a fresh guest of each release,
that the service runs as the user, that the model folder is read-only in the container and the cache the user's
own, that the container has no route out, that the API wants the key, and that SELinux, where it is on, refused
the service nothing
([BUILD.md](BUILD.md#tests-on-the-supported-distributions)).

### The user and its privileges

- **Rootless.** podman runs as the installing user and the service is a systemd user unit. The installation needs
  no `sudo`, and nothing of the service runs as root, on the host or in the container.
- **The user inside.** The image's default user is `nobody` (65534). The unit runs the server as the host user's
  own id (`UserNS=keep-id`, `User=<uid>:<gid>`), so nothing in the container is root, not even inside its user
  namespace.
- **No capabilities** (`DropCapability=all`) and **no new privileges** (`NoNewPrivileges=true`): a setuid program,
  were there one, would gain nothing.
- **Root's part** is three things, once, before the installation ([HOSTS.md](HOSTS.md)): podman, the GPU for
  podman's containers, and with SELinux its leave for containers to use devices. Everything else, the start at
  boot included, is done in the user's own systemd session ([BUILD.md](BUILD.md#what-is-installed)).

### The network

The `basalt` container is on an internal network only (`basalt-internal`, 10.89.5.0/24): it has no route out and
no resolver beyond that network, so nothing in it can download anything or call out, whatever a prompt or a model
makes the server do. It publishes the API itself: podman's rootless port forwarder delivers each connection into
the container, which cannot open one out.

Basalt sees every request come from the container's own address, never as a local one, so the API key and Basalt's
rules for remote clients always apply, to a client on the same machine as well.

### What the container sees of the host

| | Mounted | |
| --- | --- | --- |
| The model folder | read-only, at `/models` | nothing in the container can download a model or change the configuration |
| Basalt's cache | read-write | what the server writes: see below |
| The API key file | read-only, at `/run/secrets/basalt-api-key` | only where there is a key |
| The GPU | the CDI device `nvidia.com/gpu=all` | the card's device nodes and the host's driver libraries: the image holds no driver |

Nothing else of the host is in the container; [BUILD.md](BUILD.md#what-is-installed) has the folders and what
they hold. What that leaves open:

- **The GPU.** The container talks to the host's NVIDIA kernel driver. It is the one piece of the host's kernel
  surface the container reaches beyond what every container has, and NVIDIA's bulletins of 2026 fix flaws in it
  that a program with this access could use against the host. Those fixes come with the host's driver, which is
  root's to keep current: [HOSTS.md](HOSTS.md#the-gpu-for-containers) names the versions that carry them.
- **The root file system is writable.** The NVIDIA CDI hook writes library links into it at start, and
  `ReadOnly=true` makes that hook fail. `/models` stays read-only.
- **The cache holds conversations.** Basalt writes its conversation cache and its engine log there: ordinary
  files of the installing user, readable by that user and by root.

The unit names the image by its ID and never pulls (`Pull=never`): a tag that moves, locally or in the registry,
changes nothing until `install.sh` runs again. A release's image is pulled by its digest.

### SELinux

On RHEL and its rebuilds, Fedora and openSUSE, SELinux confines containers, and the service stays confined: the
units do not switch the labelling off. Two things follow, with their commands in [HOSTS.md](HOSTS.md#selinux).

**Devices.** The switch that root sets for the GPU, `container_use_devices`, is for the whole machine and every
container on it: a container may then use the device nodes it has been handed, not only this one's GPU. It leaves
a container confined in every other respect, and this service keeps what else it has: no route out, no
capabilities, the model folder read-only. The alternative that needs no switch, running the container outside
SELinux altogether (`label=disable`), gives up more, and is not what the units do.

**Files.** The label that podman puts on what the service mounts (the mounts' `z` option) is the one all
containers share: whatever is in those folders becomes readable to the user's other containers that mount them,
and loses the label it had. So the service gets folders of its own, as the defaults are, and a folder that is the
user's home, or holds it, is refused.

## The API

- **The key.** `get.sh` makes one on a first install: 24 random bytes from the kernel, written as `basalt-` and 48
  hexadecimal digits into `~/.config/basalt/api-key`, readable by its owner alone (the file 0600, a folder made for
  it 0700). The container gets the file read-only. A later run keeps the key; only `--no-api-key` removes it.
- **What it guards.** Basalt requires the key on `/v1/*`, `/metrics` and `/api/*`. `/health` and the stats page at
  `/` answer without it: `/health` names the model, its context and whether it is loaded.
- **One key.** There is one, for every client, and it gives the whole API. A client on another machine needs a copy
  of the file, private there too (`chmod 600`); [CLIENTS.md](CLIENTS.md#the-key) has how each agent takes it.
- **Without a key** (`--no-api-key`) the API is open to anyone who can reach the address, and `install.sh` warns
  of that unless the API is published for this machine only. Basalt then checks the request's Host header
  instead: IP addresses always pass, names have to be listed (`--allowed-host`; by default the machine's own
  names). With a key that check is off.
- **Plain HTTP.** The key and every prompt cross the network unencrypted. As installed, the API listens on every
  address of the machine (`0.0.0.0:8080`), which is right for a network you trust. On any other, publish it for
  this machine only (`--publish 127.0.0.1:8080`) and put what you trust in front of it: a reverse proxy with TLS,
  an SSH tunnel, a VPN.
- **The firewall** of the distribution, where it is on, stands in front of the port as well
  ([HOSTS.md](HOSTS.md#the-firewall)).

## The image

The runtime is Google's distroless image for compiled programs, `gcr.io/distroless/cc-debian13`: Debian 13's libc,
libgcc, libstdc++, OpenSSL, zlib, zstd, CA certificates and time zones, and nothing else. The build adds no Debian
package to it. [BUILD.md](BUILD.md#build) has the build, stage by stage.

- **What is not in it:** a shell, a package manager, pip (uv builds the venv, and uv itself stays out), a compiler,
  FFmpeg. So nothing in the image can install or fetch software, and `podman exec` finds no shell to start. Every
  step of the runtime stage and both health checks are in exec form for that reason.
- **No FFmpeg, so no video input.** Basalt loads FFmpeg at run time, for video alone; its libraries and what they
  depend on carried most of the image's vulnerable packages. The server starts with `video off` and refuses a video
  with the reason.
- **What is in it** besides: Basalt's release, the one CUDA library its engine loads, and the server's Python
  environment ([BUILD.md](BUILD.md#what-is-installed)). No models, no configuration and nothing from the build
  host: a build takes a git archive of one commit, or Basalt's release archive, and nothing else.
- **The default user is `nobody`.**
- **Checked at build time:** the build runs a check inside the finished image and fails unless its programs find
  their libraries, the engine starts, and the Python environment holds exactly the package versions Basalt pins
  ([BUILD.md](BUILD.md#the-stages)).
- **Its inputs have fixed versions, yet two builds are not identical.** What that means, and what it means for
  verifying a release, has a section of its own: [below](#fixed-versions-but-no-identical-rebuild).

### Python packages

The two kinds of image differ here on purpose.

- **gh- images** carry Basalt's release exactly as Basalt built it, its exact package pins included. So such an
  image shows the findings those pins have: Basalt's pins can lag behind security fixes (its `pillow==12.3.0` has
  43 known vulnerabilities fixed in 13.0.0).
- **rel- images** take each package Basalt lists at its newest release when they are built
  ([BUILD.md](BUILD.md#python) has how, and what checks that the newer packages still suit Basalt).

### Fixed versions, but no identical rebuild

Two questions are easily taken for one: whether a build always uses the same tools, and whether building twice
gives the same image. For this project the answer to the first is yes, wherever a version can be named, and the
answer to the second is no.

**What is fixed.** Every tool and input that has a version is named with that version, so that a build never
takes another one without anybody noticing:

- uv, the program that builds the server's Python environment, is one named release, and the build checks the
  file it downloaded against the checksum published with that release. The same holds for the Node.js of the
  test image.
- CPython is one named version.
- Basalt is one release archive, checked against the SHA-256 that GitHub records for it (in a gh- image), or one
  commit (in a rel- image).
- In a gh- image, every Python package is the exact version that Basalt's own lock file names.
- In the workflows, each GitHub Action is named by its commit and each scanner image by its digest
  ([updates](#updates)).

**What is not fixed.** Three inputs are named, and can still differ from one build to the next:

- The base images are named by tag, and a tag is a label that its publisher moves. `debian:trixie-slim` and the
  distroless runtime's `latest` point to a newer build whenever Debian publishes fixes. That is wanted, because it
  is how the runtime's security fixes arrive, but it means that a build made next month starts from other files
  than a build made today.
- The build stages install a few packages of Ubuntu and Debian (cmake, ninja, Python, curl) without naming a
  version, so the build gets what the distribution serves on that day. A named version would stop installing
  within weeks, because the distributions remove superseded versions from their archives.
- In a rel- image, the Python packages are the newest releases at the moment of the build.

One step also gives different output from the very same input: where Basalt is compiled (a rel- image, a local
build), NVIDIA's compiler for the GPU code does not produce the same bytes twice from the same source.

**What follows.** Building one commit twice gives two images that work the same and are not the same files. So
this is not what is called a reproducible build: nobody can rebuild a release from its commit, compare the result
with the published image byte for byte, and prove in that way that the published image was made from that source.

What stands in for that proof:

- **The attestation**, for a gh- image: a statement signed through GitHub that this repository's release
  workflow, at a given commit, built exactly this digest ([below](#releases-and-their-provenance)). A rel- image
  has no such statement.
- **The record of what went in.** The notes of a gh- release name the digest of each base image it used. The SBOM
  lists every package in the image with its version. The image itself carries the list of the Python packages it
  installed (`/opt/basalt/.venv/requirements.installed.txt`) and, in its labels, Basalt's commit and this
  repository's.
- **The digest.** An installation pulls a release's image by its digest, so what runs is the published image
  itself and not a rebuild of it.

## Releases and their provenance

There are two kinds of release, and [BUILD.md](BUILD.md#releases) describes both in full. A gh- release is Basalt's
official release archive, unchanged, in an image that GitHub's runners build. A rel- release is the current commit
on Basalt's main branch, compiled on the maintainer's machine. What that means for trust:

| | gh- | rel- |
| --- | --- | --- |
| Attested | SLSA build provenance of the image and of the release's files, and an SPDX SBOM of the image, signed through Sigstore, in the public Rekor transparency log, stored beside the image | no |
| Marked on GitHub | "Latest" | pre-release |
| Installed by | the install command in README.md, for the newest; its own `get.sh` | its own `get.sh`, which warns that it is not attested |

The release workflow attests an image before it creates the release, and moves `latest` last. So `latest` never
names an image without its attestations.

To verify an image by hand (its digest is the release's `image.txt`):

```sh
gh attestation verify oci://ghcr.io/devitops-com/basalt@<digest> --repo devitops-com/basalt-podman
gh attestation verify oci://ghcr.io/devitops-com/basalt@<digest> --repo devitops-com/basalt-podman \
    --predicate-type https://spdx.dev/Document/v2.3
```

From the first release after v0.5.2 on, the files that an installation runs are attested as well. `get.sh` names the
other one, `install.tar.gz`, and the image by their digests, so it is the one to verify after downloading it:

```sh
gh attestation verify get.sh --repo devitops-com/basalt-podman
```

`release.sh install` runs all three before it installs that release.

The attestation also names the workflow that built the image and the commit and the tag it ran from: the release
workflow of this repository, at the tag of the packaging version. (The images of the releases up to v0.5.2 name the
branch `main`, which the workflow ran from until then.)

### What the installer takes on trust

`get.sh` is fetched and run in one command. To read it before it runs, fetch it first: `curl -fsSLO` the URL, then
`bash get.sh`.

- **`get.sh`** is a file attached to the release, fetched over HTTPS. Piped into bash it is trusted as the
  repository is: whoever can write to the repository can replace the files of a release. Downloaded first, that of
  a gh- release can be verified ([above](#releases-and-their-provenance)). Everything else is named in it, so
  nothing on the branch `main` takes part in an installation.
- **`install.sh` and the unit templates** are attached to the same release, as `install.tar.gz`, and must have the
  SHA-256 written into `get.sh`.
- **The image** is written into `get.sh` by its digest (`ghcr.io/<owner>/basalt@sha256:...`). Where the GitHub CLI
  (`gh`) is installed and logged in, `get.sh` verifies that this repository's release workflow built it; where it
  cannot, it says so and goes on. The `get.sh` of a rel- pre-release has nothing to verify, and says that.
- **The model pack.** The default pack is fetched at a fixed Hugging Face revision and must have the SHA-256
  written into `get.sh`. Another pack (`--model`) is checked against the SHA-256 Hugging Face records for it, which
  shows a damaged download, not a replaced file.
- **Another repository.** The `get.sh` of a fork's release installs the fork's files and images: run only one you
  trust.

### Security status of the images

| | gh- | rel- |
| --- | --- | --- |
| At release time | the release page's "Security at release time": the fixable findings (those with a fixed version) as a table, and the count of all; every finding in the Security tab, category `release-image` | the same section on its pre-release page, scanned by `release.sh` with the same pinned Trivy |
| Today | the Security tab ([code scanning](https://github.com/devitops-com/basalt-podman/security/code-scanning), tool Trivy, category `trivy-image-gh`): the newest gh- image scanned again every day, all findings | the same, category `trivy-image-rel`: the newest rel- image |
| Every package | `sbom.spdx.json` on the release page, also attested | `sbom.spdx.json` on the pre-release page |
| Provenance | the two commands above | none |

Only fixable findings are tabled on the release pages: the others have no fixed version in their distribution or on
PyPI yet, so no rebuild could remove them. All findings stay in the Security tab.

## Code scanning

One workflow, `.github/workflows/code-scan.yml`, runs on every push to `main`, on pull requests, daily at 03:17 UTC,
and by hand (`make ci-scan`).

| Scanner | What it reads | Looking for |
| --- | --- | --- |
| CodeQL | the workflows and the Python scripts, with the security-extended queries | vulnerabilities in the code |
| zizmor | the workflows | insecure GitHub Actions use |
| Hadolint | `image/Containerfile` and the engine tests' two | Containerfile mistakes |
| ShellCheck | `build.sh`, `get.sh`, `install.sh`, `release.sh`, `.github/scripts/release-assets.sh` and the scripts in `test/` | shell mistakes |
| Trivy, repository | every file | misconfigurations and secrets |
| Trivy, images | the newest gh- and the newest rel- image, by digest; on the daily run and by hand | vulnerable packages, against that day's data |

- **Where the results go:** the repository's Security tab, as code scanning alerts. A job fails only when its
  scanner cannot run, so a finding never hides behind a red run.
- **Exceptions are written down** with their reasons: `.trivyignore` (the image defines no `HEALTHCHECK`, because
  the unit does; the runtime base is `latest`, because distroless publishes no version tags) and `.hadolint.yaml`
  (no pinned apt versions, because the distributions remove superseded ones).
- **Before a push:** `make lint` runs ShellCheck, Hadolint and Trivy's scan of the repository here.
- **At each release** the image is scanned once more and its fixable findings go into the release notes, with the
  SBOM ([above](#security-status-of-the-images)).
- **GitHub's own:** secret scanning with push protection is on for the repository.

## Updates

| What | How it is pinned | How it is updated |
| --- | --- | --- |
| GitHub Actions | commit SHAs, the version in a comment beside each | Dependabot, weekly, all in one pull request; a new release waits 7 days first, so that a compromised one has time to be caught. The release workflow uses them from the next packaging version on, because a release runs the workflow of its own version |
| Scanner and tool images (Hadolint, Trivy, Syft, yq) | digests, in the workflows | by hand |
| zizmor | a version, in the code-scan workflow | by hand |
| ShellCheck | not pinned: the runner's own in the workflow, the `stable` image for `make lint` | with the runner, and with the image |
| Build tools (uv, CPython, the test image's Node.js) | versions, in `build.sh` and `image/Containerfile`; uv and Node.js verified against their published checksums | by hand |
| The CUDA and Debian bases of the build stages | tags | by hand; `PULL=newer` takes their newest build |
| The runtime base (distroless) | `latest`: it has no version tags | every release takes its newest build |
| Basalt | a release, or a commit | gh-: the release workflow packages each new Basalt release by itself, daily. rel-: `release.sh local`, from Basalt's main |
| Python packages | gh-: Basalt's pins. rel-: the newest at build time | gh-: with Basalt's releases. rel-: with each release, and each rebuild |
| The host's NVIDIA driver and Container Toolkit | not this repository's | root, on the host ([HOSTS.md](HOSTS.md#the-gpu-for-containers)) |

**When a pin is raised.** Not for a newer version alone. A pin is raised when the version it names has a known
vulnerability, or a bug that matters here, and the new version goes through the tests before it is released. A
pin that is behind its upstream and has neither stays where it is.

- **The runtime's packages.** Security fixes for them come with a newer distroless base, which Google rebuilds as
  Debian publishes them. `PULL=newer` takes it: the release workflow and `release.sh local` always do, and a plain
  local build keeps the base it has.
- **A rel- release, released again** with the same two commits, takes Debian's fixes and the Python packages that
  came out since ([BUILD.md](BUILD.md#releasesh)).
- **An installation** moves to a newer release when the install command runs again; nothing updates it by itself.

### Dependabot

`.github/dependabot.yml` has Dependabot watch the GitHub Actions that the two workflows use. Every action is
pinned to a commit SHA, so a tag that is moved upstream changes nothing here; Dependabot proposes the new SHA,
and the version in the comment beside it, in a pull request.

- **Weekly**, with all pending action updates grouped into one pull request.
- **A 7-day cooldown:** a new release of an action is proposed only once it is a week old, so that a compromised
  release has time to be caught before it gets here.
- **Dependabot security updates** are on in the repository's settings as well. With the actions pinned by SHA,
  the weekly run is the one to count on.
- **Its reach ends at the Actions.** This repository has no package manifest of its own, so Dependabot sees
  nothing of the image. The image's packages are watched by the daily image scan instead
  ([code scanning](#code-scanning)), and the pins that Dependabot does not know (the scanner images, uv, CPython,
  Node.js, the base images) are updated by hand.

## The workflows

- **Least privilege.** Both workflows start with no permissions (`permissions: {}`); each job is given what it
  needs and no more. The scanning jobs read the code and upload their findings. The release job alone may write
  to the repository and its package: the release and its tag, the image, the attestations. The daily run's one
  job besides may start a workflow, and nothing else. No job uses a secret other than the token GitHub issues for
  the run.
- **Checkouts keep no credentials** (`persist-credentials: false`).
- **A release is made by a tagged commit**, the one of the packaging version, whatever `main` holds since: the
  workflow runs from that tag, with its helper scripts, and refuses to publish from a branch
  ([BUILD.md](BUILD.md#releasesh)). That keeps a release from being made of the wrong commit by mistake. It does
  not stop somebody with write access, who can change the workflow on a branch or push a tag.
- **Who can release.** The daily run releases without asking, and anyone with write access to the repository can
  start the workflow by hand. A protected environment with reviewers would require an approval for each release.
