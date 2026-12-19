# basalt-podman: changelog

What changed in each version of this packaging, newest first. A version here is the packaging version vX.Y.Z, a git
tag of this repository; a release carries it together with the Basalt inside, as `gh-vX.Y.Z_basalt-vA.B.C` or
`rel-vX.Y.Z_basalt-<commit>` ([BUILD.md](BUILD.md#releases)). What changed in Basalt itself is in
[Basalt's changelog](https://github.com/jesdga95/basalt/tree/main/docs/changelog).

Every version gets its entry in the commit that it is tagged on: `release.sh` does not tag a new version without
one.

## v0.5.2 (2026-12-19)

Added

- Basalt's engine tests (ctest), the CPU-labelled and the GPU-labelled half, run in an image: `test/engine.sh`.
  `release.sh local` runs them before it publishes. A test that fails stops the release unless its failure has
  been analysed and found not to matter to a user of the image: `test/noncritical/` holds the analyses, six
  records for eleven tests in this version, and the release notes name the tests.
- `Makefile`: every workflow as a target; `make` alone lists them with their arguments.
- `SECURITY.md`: the security of the container, the image and the releases in one document, and how to report a
  vulnerability.
- `CHANGELOG.md`, and the check in `release.sh` that a new version has an entry in it.
- `README.md` says how to remove the service again.

Changed

- An image built here holds the engine for every model Basalt supports, as Basalt's own release does. Until now
  it held the one for Qwen4-35B-A3B and Qwen3.8-Flash-Next alone.
- Images built here use uv 0.14.0 and CPython 3.14.11. CPython 3.14.11 fixes 15 security issues of 3.14.10.
- A build from source resolves Basalt's lock file for every Python that Basalt supports (3.12 to 3.14), as Basalt
  resolves its own, and no longer for the image's Python alone. Basalt's tests ask that of the file since 0.10.0.
  The installed packages are the same.
- The files of the repository have moved: what the image is built from is in `image/`, and Basalt's two test
  runners are in `test/` (`test-image.sh` is `test/image.sh` now). `get.sh`, `install.sh`, `build.sh` and
  `release.sh` stay where they were.
- `test/image.sh` runs Basalt's server tests in any image, a published one as well, and builds the test image on
  top where there is none.
- The documents were reviewed together. `BUILD.md` is rewritten around the workflows and lists what each of them
  needs on the machine. `HOSTS.md` names the NVIDIA driver versions that carry NVIDIA's security fixes of 2026.
- `release.sh local` checks at its start that `jq` is there.

Fixed

- The two Containerfiles of the engine tests name a user that is not root.
- `README.md`, `SECURITY.md` and the release pages said that a rel- release is built from Basalt's development
  branch. It is built from the current commit on Basalt's main branch, and they say so now.

## v0.5.1 (2026-12-19)

Fixed

- Basalt's server tests, run before a rel- release, could judge a program that an earlier build had left in the
  Basalt checkout in place of the image's. They now get an export of the commit the image holds, and the image's
  own programs.

## v0.5.0 (2026-12-19)

Added

- Six families of distributions, in the releases their vendors support: Debian, Ubuntu, RHEL and its rebuilds,
  Fedora, openSUSE and Arch Linux, with podman 5.0 to 6.2, systemd 252 to 262, and SELinux where it is on.
- `install.sh --check`: whether this host can run the service, before anything is downloaded or written.
- `install.sh` turns linger on for the user, and on a host with SELinux has podman label what the service mounts.
- `HOSTS.md`: what root sets up on each distribution.
- Tests of the installers on every supported release, in libvirt guests: `test/run.sh` against a stand-in for the
  card, `test/gpu.sh` with the card.

Fixed

- The stand-in image of those tests names its user.

## v0.4.1 (2026-12-18)

Added

- `get.sh`: the installation in one command, without a checkout. It takes the newest gh- release, pulls its image
  by digest, asks Basalt's doctor about the machine, downloads the model pack, writes the configuration, makes an
  API key and installs the units.
- `CLIENTS.md`: how to connect Claude Code, Codex, Gemini CLI, the DeepSeek Harness, OpenCode and pi, each
  configuration run against the service.
- The configuration that `get.sh` writes sets `fit-max-tokens`, so that Basalt shortens a reply to the room the
  context has left and does not refuse the request.

Changed

- `README.md` is the user's document and `BUILD.md` the developer's. A release page says first which kind of
  release it is.

## v0.4.0 (2026-12-17)

Added

- Basalt 0.8.0: its `pyproject.toml` and `uv.lock` in place of `requirements.txt`, and cuBLAS loaded at run time.
- Node.js and `openssl` in the test image, for the server tests that start them.

Fixed

- `release.sh local` read the list of installed packages by starting a program the distroless image does not
  have, after it had pushed the image. It now copies the file out of the image, before anything is published.

## v0.3.0 (2026-12-12)

Changed

- The runtime is distroless (`gcr.io/distroless/cc-debian13`): no shell and no package manager. Trivy's findings
  went from 187, 47 of them high, to 40, none high or critical.
- pip is removed from the image's Python.
- The `basalt` container publishes its port itself; the forwarder container is gone.
- Basalt's server tests run with Basalt's own command, as its CI runs them.

## v0.2.1 (2026-12-12)

Fixed

- A rel- release builds the checkout of the Basalt fork, checks its commit against that fork's main, and runs
  Basalt's server tests in the image before it publishes anything.
- The push of a rel- image is tried again after a registry error.

## v0.2.0 (2026-12-12)

Changed

- The image has no FFmpeg, which Basalt uses for video input alone: Trivy's findings went from 544 to 230 for a
  gh- image.
- Images built here take each Python package at its newest release; gh- images keep Basalt's exact pins.
- Both kinds of release have a release page, with the image's digest, its SBOM and its fixable findings.

## v0.1.0 (2026-12-12)

The first version.

- The Basalt server as a rootless Podman container under systemd user units: an internal network, the models
  read-only, a start that waits for the model.
- `build.sh` builds the image inside podman, with nothing from the build host; `install.sh` writes the units and
  keeps its options for the next run.
- Code scanning on GitHub: CodeQL, zizmor, Hadolint, ShellCheck, Trivy.
- Two kinds of release: gh-, built and attested on GitHub from Basalt's official release archive, and rel-, built
  locally from Basalt's main branch.
