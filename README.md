# basalt-podman

Runs the [Basalt](https://github.com/jesdga95/basalt) LLM server in rootless Podman, as a systemd user service.

- **Image** `localhost/basalt:v<version>-<commit>` (and `:latest`): the Basalt binaries compiled inside the image from a
  git archive of the checkout's HEAD (pinned CUDA 13.1 builder, Debian 13 runtime), the CUDA runtime and cuBLAS
  that same builder ships, CPython 3.14.10 from the pinned uv release with the server's venv, the expert profiles,
  draft vocabularies and Basalt's docs (its docs search and the console's assistant read them). No models, no config,
  and nothing from the build host. It is pinned, not bit-for-bit reproducible: see [Build](#build).
- **Models** mounted read-only at `/models` (default host folder `/var/cache/devai/basalt`): the `.basalt` pack and
  `basalt_config.json`. Nothing in the container can download a model or change the config. Basalt supports
  Qwen3.8-Flash-Next, DeepSeek-V4.1-Flash, Qwen3.8-27B, Qwen4-35B-A3B, Qwen3.6-35B-A3B, Hy4-flash, Inkling 2 Mini,
  ERNIE-5.5-Flash, Gemma 4 and GLM-5.3-Flash — with their packs (where published; GLM-5.3-Flash has none) and support
  details in [Basalt's models docs](https://github.com/jesdga95/basalt/blob/main/docs/models/index.md). The image
  compiles the engine for the architectures `BASALT_MODELS` names (default `qwen4exp`, shared by Qwen4-35B-A3B and
  Qwen3.8-Flash-Next); serving a different one means building with its architecture id.
- **Cache** `~/.cache/basalt` mounted read-write: the engine log (`<model id>/engine.log`), the conversation disk cache
  (`<model id>/conversations`) and the token totals (`basalt_config.totals.json`).
- **Network** the `basalt` container is on an internal network (`basalt-internal`, 10.89.5.0/24) at the fixed address
  10.89.5.10: no route out, no DNS beyond it. `basalt-forward` (socat, same image) publishes the API on `0.0.0.0:8080`
  and passes connections to 10.89.5.10:8080 (an address, so no name lookup can reach the LAN's resolver). The API is
  plain HTTP: the API key and every prompt cross the network unencrypted.
- **User** the image's default user is `nobody`; the unit runs the server as the host user's id (`UserNS=keep-id`,
  `User=<uid>:<gid>`), so the cache mount's files stay the user's own.
- **Health** at start `basalt` reports ready once its model has loaded (`basalt-health` on `/health`), so `systemctl
  --user start` waits for the load (up to 10 minutes: 300 checks 2 s apart and `TimeoutStartSec=600`; raise both for a
  slower load) and the forwarder starts after it. Afterwards a liveness check every 30 s: a server that stops answering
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
- Network, first build: the two bases (`docker.io/nvidia/cuda:13.1.2-devel-ubuntu24.04` — the largest single
  download — and `docker.io/library/debian:trixie-slim`); the apt repositories (Ubuntu's and NVIDIA's CUDA repository
  for the builder's cmake, ninja and git; Debian's for curl and for the runtime's FFmpeg and socat); GitHub (the pinned
  uv release, and CPython from python-build-standalone); PyPI (the venv's packages). With the default `PULL=never` both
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

**Run host**:

- Rootless `podman` with Quadlet support (tested with 5.4.2), a systemd user instance (the restart back-off needs
  systemd 254 or newer; tested with 257), and linger on so the services start at boot (`loginctl enable-linger
  $USER`; `install.sh` checks and says so).
- An NVIDIA Blackwell GPU — Basalt runs on Blackwell only. This image's path is a discrete sm_120 card on
  Linux x86-64 (the host CPU needs AVX2). Basalt also serves from the integrated sm_121 Blackwell of a DGX Spark or
  RTX Spark (Arm64; this image is not built or tested there), and several models run across multiple cards with MoE
  experts spilling into system RAM; [platforms](https://github.com/jesdga95/basalt/blob/main/docs/platforms.md) and
  [GPUs](https://github.com/jesdga95/basalt/blob/main/docs/configuration/gpus.md) say what each supports.
- NVIDIA driver of the R580 branch or newer (CUDA 13.x) and the CDI configured: `nvidia-ctk cdi generate`, after
  which `nvidia-ctk cdi list` shows `nvidia.com/gpu=all`.
- The image plus the model folder — serving RAM/VRAM is a property of the model and its `basalt_config.json`, not of
  this repo.

Tested on: Debian 13, podman 5.4.2, systemd 257, an NVIDIA RTX PRO 4000 Blackwell.

## Use

```sh
./build.sh                                                  # compile Basalt's HEAD into the image (the checkout must
                                                            # be clean, or FORCE=1 — the image holds HEAD only either way)
./install.sh --api-key-file ~/.config/basalt/api-key --now  # first install: write the units, check the network, start
systemctl --user status basalt basalt-forward
journalctl --user -u basalt -f          # the server's console; the engine log is in ~/.cache/basalt/<model id>/
systemctl --user stop basalt-forward basalt
```

`install.sh` saves its options in `~/.config/basalt-podman/install.conf`; a later run takes every option it is not
given from there, so after a rebuild a plain `./install.sh --now` keeps the model folder, the published address, the
host names and the API key. Only `--no-api-key` removes the key.

The API: `http://<address>:8080/v1` (OpenAI and Anthropic), the stats page at `http://<address>:8080/`. Use the
machine's LAN address (`ip -br addr`) where its host name does not resolve to it on the clients.

`install.sh` options (each defaults to the last install's value, else to the default shown):

| Option | Default | |
| --- | --- | --- |
| `--model-dir DIR` | `/var/cache/devai/basalt` | mounted read-only at `/models`; must hold `basalt_config.json` |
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
the script refuses a dirty tree unless `FORCE=1`), `BASALT_MODELS` (`qwen4exp`; `all` or a `;` list, see Basalt's
`cmake/models.cmake`), `BUILD_JOBS` (parallel compile jobs; default Ninja's, CPU threads + 2), `CUDA_IMAGE` (builder,
default `docker.io/nvidia/cuda:13.1.2-devel-ubuntu24.04`), `DEBIAN_IMAGE` (runtime, default
`docker.io/library/debian:trixie-slim`), `UV_VERSION` (`0.13.13`), `PYTHON` (`3.14.10`), `IMAGE` (`localhost/basalt`;
another name needs `install.sh --image`), `PULL` (`never`; `newer` takes the bases' updates), `IMAGE_SOURCE` (the
source label) and `FORCE=1`. It lists older tags and the untagged leftovers of rebuilds; remove them with `podman rmi`
once no unit uses them (`install.sh` prints the ID the units run).

## Build

`./build.sh` stages a git archive of the checkout's HEAD (byte-identical for a given commit, so an unchanged commit
keeps the compile cached) and assembles the image in three stages, all inside podman:

1. **pyvenv** — `debian:trixie-slim`. Downloads the pinned uv release from GitHub and verifies it against the checksum
   asset published beside the tarball (the release is immutable on GitHub), installs the pinned CPython (`3.14.10`),
   and builds the server's venv from HEAD's `requirements.txt`. It comes first, so a network failure stops the build
   before the compile. The uv binary itself stays out of the final image.
2. **builder** — `nvidia/cuda:13.1.2-devel-ubuntu24.04`. Unpacks the archive (a stand-in `git` lets Basalt stamp the real
   commit, the one `build.sh` archived), runs cmake + Ninja (`Release`, `-DBASALT_MODELS=qwen4exp` by default) and builds only the three release
   executables (`basalt`, `basalt-bench`, `basalt-vision`). It stages `/out` with what Basalt's release archive holds —
   `bin`, `serve` (without its tests), `tools`, `data`, `docs` (without its web-only folders), the licences — and the
   three CUDA libraries the engine links, from the same toolkit that compiled it. The compile tree is deleted within the
   same step and never lands in a layer.
3. **runtime** — `debian:trixie-slim`. FFmpeg libraries for video input and socat for the forwarder; copies the tree,
   the CUDA libraries and the venv with its interpreter from the other stages; byte-compiles the Python; fails the build
   if any of the three executables cannot resolve a library in this image (an `ldd` guard); stamps the version and
   commit labels; sets the default user to `nobody`.

What re-runs when (with the stage caches kept): any change to a tracked Basalt file re-runs the compile; changing
`BASALT_MODELS` or `BUILD_JOBS` re-runs only the compile; `UV_VERSION`, `PYTHON` or `requirements.txt` re-run the venv
steps; everything else hits cached layers. The tag names the Basalt commit, not the build: rebuilding the same commit
moves `v<version>-<commit>` and `latest` to the new image and leaves the old one untagged, which is why `install.sh`
pins the units to the image ID.

Pinned, not reproducible: the bases are tags (the release workflow records their digests in the release notes), the apt
packages are whatever the distributions serve at build time, and nvcc output differs between builds of the same commit.
Security fixes for the runtime base and its packages arrive with a newer base: build with `PULL=newer` from time to
time (the release workflow always does).

Rebuild after a Basalt change:

```sh
git -C ~/git/basalt pull                 # or commit / switch to what you want built
./build.sh                               # HEAD must be clean; FORCE=1 builds HEAD without the changes
./install.sh --now                       # pin the units to the new image (keeping the saved options) and restart
```

## Python

The image and this project's CI use CPython 3.14.10 (from uv). That is this project's choice: Basalt itself supports
Python 3.12 and newer and its own CI tests 3.12. The version must not change Basalt's behaviour, and checked against
Basalt 354868317e (2026-12-11) it does not: every Python suite Basalt's CI runs — the server's 2,034 tests, the tool
tests, the converter's 425 tests, the migration tests — gives the same result on 3.14.10 (the image's own interpreter,
plus the host for the 16 server tests that need Node.js, `openssl` or a LAN address the container lacks) as on 3.12.

After a Basalt update, run its server tests on the image's interpreter (a checkout of the same commit, no network):

```sh
podman run --rm --network none --userns=keep-id -v ~/git/basalt:/src:ro -w /src -e PYTHONDONTWRITEBYTECODE=1 \
    --entrypoint /opt/basalt/.venv/bin/python localhost/basalt:latest -m unittest discover -s serve/tests -t .
```

A failure that 3.12 does not show is a 3.14 difference to investigate before deploying the image.

## CI and releases

Two GitHub Actions workflows run on GitHub's own runners:

- **Code scanning** (`.github/workflows/code-scan.yml`): daily (03:17 UTC), on every push to `main` and on pull
  requests. CodeQL (the workflows and the Python scripts), zizmor (workflow security), Hadolint (the Containerfile;
  `.hadolint.yaml`), ShellCheck (`build.sh`, `install.sh`) and Trivy (misconfigurations and secrets in the repository,
  `.trivyignore`; on the daily run also the packages of the newest published image, against that day's vulnerability
  data). Results go to the repository's Security tab as code scanning alerts; the jobs fail only when a scanner cannot
  run.
- **Release** (`.github/workflows/release.yml`): pushing a tag `v*` builds the image with `build.sh` from the Basalt
  commit pinned in `basalt.ref`, scans it with Trivy, generates an SPDX SBOM (Syft), pushes it to
  `ghcr.io/<owner>/basalt` (tags: the release tag, `v<basalt version>-<basalt commit>` and `latest`), attests it with
  SLSA build provenance and the SBOM (Sigstore-signed; for a public repository the signatures go to the public-good
  Rekor transparency log; the attestations are stored beside the image), and creates a GitHub release whose notes carry
  the digest, the base image digests and the verify and install commands. The release tag and `latest` move only after
  both attestations succeed. A manual run (`workflow_dispatch`) is a dry run: build, scan and SBOM, nothing published
  — run one before the first release (the compile on a 4-vCPU runner is the long part).

Cut a release:

```sh
$EDITOR basalt.ref                # the Basalt commit to build (full SHA); commit the change
git tag v1.0.0 && git push origin main v1.0.0
```

Verify and run a published image:

```sh
gh attestation verify oci://ghcr.io/devitops-com/basalt@<digest> --owner devitops-com
podman pull ghcr.io/devitops-com/basalt@<digest>
./install.sh --image ghcr.io/devitops-com/basalt@<digest> --now
```

Actions are pinned to commit SHAs and the scanner images to digests; Dependabot proposes the action updates weekly
(after a 7-day cooldown). Operational notes:

- On first publish the `basalt` package is private: make it public in the package's settings so `podman pull` and
  `gh attestation verify` work without a login.
- Anyone with write access can publish by pushing a `v*` tag; a tag ruleset (or a protected environment with
  reviewers) restricts that.
- GitHub disables scheduled workflows in a public repository after 60 days without activity; re-enable them in the
  Actions tab.
- The release pulls its bases from Docker Hub anonymously (the CUDA devel base is about 3.4 GiB compressed), which
  counts against Docker Hub's anonymous pull limit for the runner's address.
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

- The engine in the image stamps its real Basalt commit (10 characters, as Basalt's own builds), the same commit the
  image's `org.opencontainers.image.revision` label and tag name.
- Settings live in the model folder's `basalt_config.json`, edited on the host; restart `basalt` after a change. The
  container's command line sets `--config`, `--host 0.0.0.0`, `--port 8080`, `--totals-file` (in the cache),
  `--allowed-host` and, with a key, `--api-key-file`; they win over the config.
- The server container's root file system is writable: the NVIDIA CDI hook writes library links into it at start
  (`ReadOnly=true` makes the hook fail). `/models` stays read-only.
- Keep the reasoning effort fixed within a long conversation: Qwen4 states it in the first system turn, so a change
  makes the server read the whole context again.
