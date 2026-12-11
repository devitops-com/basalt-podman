# basalt-podman

Runs the [Basalt](https://github.com/jesdga95/basalt) LLM server in rootless Podman, as a systemd user service.

- **Image** `localhost/basalt:v<version>-<commit>` (and `:latest`): the Basalt binaries compiled inside the image from a
  git archive of the checkout's HEAD (pinned CUDA 13.1 builder, Debian 13 runtime), the CUDA runtime and cuBLAS that same
  builder ships, CPython 3.14 from the pinned uv release with the server's venv, the expert profiles and draft vocabularies.
  No models, no config, and nothing from the build host: the commit and the pinned versions are the whole input.
- **Models** mounted read-only at `/models` (default host folder `/var/cache/devai/basalt`): the `.basalt` pack and
  `basalt_config.json`. Nothing in the container can download a model or change the config. Basalt supports
  Qwen3.8-Flash-Next, DeepSeek-V4.1-Flash, Qwen3.8-27B, Qwen4-35B-A3B, Qwen3.6-35B-A3B, Hy4-flash, Inkling 2 Mini,
  ERNIE-5.5-Flash, Gemma 4 and GLM-5.3-Flash — each with its own pack, download link and support details in
  [Basalt's models docs](https://github.com/jesdga95/basalt/blob/main/docs/models/index.md). The image compiles the
  engine for the architectures `BASALT_MODELS` names (default `qwen4exp`, shared by Qwen4-35B-A3B and
  Qwen3.8-Flash-Next); serving a different one means building with its architecture id.
- **Cache** `~/.cache/basalt` mounted read-write: the engine log (`<model id>/engine.log`), the conversation disk cache
  (`<model id>/conversations`) and the token totals (`basalt_config.totals.json`).
- **Network** the `basalt` container is on an internal network (`basalt-internal`, 10.89.5.0/24) at the fixed address
  10.89.5.10: no route out, no DNS beyond it. `basalt-forward` (socat, same image) publishes the API on `0.0.0.0:8080`
  and passes connections to 10.89.5.10:8080 (an address, so no name lookup can reach the LAN's resolver).
- **Readiness** `basalt` reports ready once its model has loaded (health check `basalt-health` on `/health`), so
  `systemctl --user start` waits for the load and the forwarder starts after it. On stop the engine gets 100 s to write
  its conversations to the disk cache. Failed starts are retried every 10 s, backing off to 5 minutes.
- **GPU** through the NVIDIA CDI device `nvidia.com/gpu=all` (`nvidia-ctk cdi list`).

## Prerequisites

The build host and the run host are usually the same machine.

**Build host** (runs `./build.sh`):

- Software: `podman` (tested on 5.4.2 — multi-stage builds), `git`, and the coreutils (`sed`, `install`, `uname`).
  That is all: no cmake, no ninja, no CUDA toolkit, no Python and no uv on the host. The engine compiles inside the
  builder image; the checkout only has to be a git repository with a committed HEAD.
- Network, first build only: the two bases (`nvidia/cuda:13.1.2-devel-ubuntu24.04` — the CUDA devel base is the
  largest single download — and `debian:trixie-slim`), then the pinned uv release, its CPython and the venv's PyPI
  packages. Later builds are offline unless a pin changes. With the default `PULL=never` both bases must already be
  local — the script says so and exits; `PULL=newer` pulls as needed.
- GPU: the build itself needs none — the engine compiles for sm_120 (Blackwell) with no device present, and nothing
  runs CUDA during it. But build and run host are usually one machine, which does need the GPU the **Run host**
  requirements below describe. Only a dedicated build machine (building elsewhere, then transferring the image)
  gets away without one.
- RAM: the compile is the hungry part — Ninja defaults to one nvcc job per CPU thread. Where the builder gets
  OOM-killed, lower the parallelism: `BUILD_JOBS=<n> ./build.sh`.
- Disk: the first build needs transiently a multiple of the final image's size — the CUDA builder base (the largest
  single component), the compile tree inside the builder stage, the venv stage and the final image itself. Only the
  final image persists, plus whichever bases you keep. `podman rmi nvidia/cuda:13.1.2-devel-ubuntu24.04` reclaims the
  CUDA base when you do not rebuild often; the next build then asks for a pull.
- CPU: build time scales with cores and memory; the clean engine compile is the dominant cost.

**Run host**:

- Rootless `podman` with Quadlet unit support, a systemd user instance, and linger on so the services start at boot
  (`loginctl enable-linger $USER`; `install.sh` checks and says so).
- An NVIDIA Blackwell GPU — Basalt runs on Blackwell only. This image's path is a discrete sm_120 card on
  Linux x86-64 (the host CPU needs AVX2). Basalt also serves from the integrated sm_121 Blackwell of a DGX Spark or
  RTX Spark (Arm64), and several models run across multiple cards with MoE experts spilling into system RAM;
  [platforms](https://github.com/jesdga95/basalt/blob/main/docs/platforms.md) and
  [GPUs](https://github.com/jesdga95/basalt/blob/main/docs/configuration/gpus.md) say what each supports. The
  default build targets sm_120.
- NVIDIA driver of the R580 branch or newer (CUDA 13.x) and the CDI configured: `nvidia-ctk cdi generate`, after
  which `nvidia-ctk cdi list` shows `nvidia.com/gpu=all`.
- The final image plus the model folder — serving RAM/VRAM is a property of the model and its
  `basalt_config.json`, not of this repo.

Tested on: Debian 13, podman 5.4.2, an NVIDIA Blackwell card.

## Use

```sh
./build.sh                  # compile Basalt's HEAD into the image (no host build needed; the checkout must be
                            # clean, or FORCE=1 — the image holds HEAD only either way)
./install.sh --now          # write the units pinned to that image, recreate the networks, (re)start, check
systemctl --user status basalt basalt-forward
journalctl --user -u basalt -f          # the server's console; the engine log is in ~/.cache/basalt/<model id>/
systemctl --user stop basalt-forward basalt
```

The API: `http://<this machine>:8080/v1` (OpenAI and Anthropic), the stats page at `http://<this machine>:8080/`.

`install.sh` options:

| Option | Default | |
| --- | --- | --- |
| `--model-dir DIR` | `/var/cache/devai/basalt` | mounted read-only at `/models`; must hold `basalt_config.json` |
| `--cache-dir DIR` | `~/.cache/basalt` | mounted read-write |
| `--publish ADDR:PORT` | `0.0.0.0:8080` | `127.0.0.1:8080` for this machine only |
| `--allowed-host NAME` | `hostname`, `hostname`.local | names clients use for this machine (IPs always pass Basalt's Host check) |
| `--api-key-file FILE` | none | require the key on FILE's first line on `/v1/*` (Basalt takes keys only on its command line) |
| `--image REF` | the versioned tag `:latest` points to | the units name an exact version, so a rebuild changes nothing until `install.sh` runs |
| `--now` | | stop, recreate the networks, start (waits for the model), check that `basalt-internal` is internal |

`build.sh` reads `BASALT_SRC` (default `~/git/basalt`; HEAD is the image's source — uncommitted changes stay out, and
the script refuses a dirty tree unless `FORCE=1`), `BASALT_MODELS` (`qwen4exp`; `all` or a `;` list, see Basalt's
`cmake/models.cmake`), `CUDA_IMAGE` (builder, default `nvidia/cuda:13.1.2-devel-ubuntu24.04`), `DEBIAN_IMAGE`
(runtime, default `docker.io/library/debian:trixie-slim`), `UV_VERSION` (`0.13.13`), `PYTHON` (`3.14.10`), `IMAGE`
(`localhost/basalt`), `BUILD_JOBS` (parallel compile jobs; default: one per CPU thread), `PULL` (`never`; `newer`
takes the bases' updates) and `FORCE=1`. With `PULL=never` both bases must already be local. It lists older images;
remove them with `podman rmi` once no unit uses them.

## Build

`./build.sh` assembles the image in three stages, all inside podman; the only inputs are the checkout's HEAD and the
pins in the scripts:

1. **builder** — `nvidia/cuda:13.1.2-devel-ubuntu24.04` (pinned). Unpacks the `git archive HEAD` tarball, runs
   cmake + Ninja (`Release`, `-DBASALT_MODELS=qwen4exp` by default) and builds only the three release executables
   (`basalt`, `basalt-bench`, `basalt-vision`). It then stages `/out`: the release tree (`bin`, `serve`, `tools`,
   `data`, licences) and the three CUDA libraries the engine links, taken from the same toolkit that compiled it, so
   the runtime libraries can never diverge from the compiler. The compile tree is deleted within the same step and
   never lands in a layer. The stage keeps no state: every source change recompiles from scratch — the clean engine
   compile is the dominant build cost.
2. **pyvenv** — `debian:trixie-slim`. Downloads the pinned uv release from GitHub and verifies it against the
   checksum asset published beside the tarball, installs the pinned CPython (`3.14.10`), and builds the server's
   venv from HEAD's `requirements.txt`. The uv binary itself stays out of the final image: nothing invokes it at run
   time.
3. **runtime** — `debian:trixie-slim`. FFmpeg libraries for video input and socat for the forwarder; copies the tree,
   the CUDA libraries and the venv with its interpreter from the other stages; byte-compiles the Python; fails the
   build if `basalt` or `basalt-vision` cannot resolve any library in this image (an `ldd` guard); stamps the version
   and commit labels.

Rebuild after a Basalt change:

```sh
git -C ~/git/basalt pull                 # or commit / switch to what you want built
./build.sh                               # HEAD must be clean; FORCE=1 builds HEAD without the changes
./install.sh --now                       # re-pin the units to the new image and restart
```

What re-runs when: the source archive is one input layer of the builder, so any change to a tracked file recompiles
the engine; a `requirements.txt` change re-runs both the builder (archive) and pyvenv (its own copy); `UV_VERSION`,
`PYTHON`, `BASALT_MODELS` or `BUILD_JOBS` re-run their stage; everything else hits cached layers.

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
    "ANTHROPIC_BASE_URL": "http://<this machine>:8080",
    "ANTHROPIC_AUTH_TOKEN": "<the key install.sh --api-key-file reads; leave the line out when the server has none>",
    "ANTHROPIC_MODEL": "qwen4",
    "ANTHROPIC_DEFAULT_HAIKU_MODEL": "qwen4",
    "ANTHROPIC_DEFAULT_SONNET_MODEL": "qwen4",
    "ANTHROPIC_DEFAULT_OPUS_MODEL": "qwen4",
    "CLAUDE_CODE_SUBAGENT_MODEL": "qwen4"
  }
}
```

- `ANTHROPIC_BASE_URL` is where `install.sh --publish` exposes the API — Basalt serves the Anthropic protocol under
  `/v1`, so the base carries no `/v1` suffix. `ANTHROPIC_AUTH_TOKEN` goes out as `Authorization: Bearer` (Basalt also
  accepts `x-api-key`); it must equal the first line of the key file. Without a key on the server, drop the line:
  Basalt then checks the `Host` header instead, so reach it by IP address or list the names clients use with
  `--allowed-host`.
- The model names are whatever the server serves (here `qwen4`, per the model folder's config). Remap every tier —
  main, haiku (Claude Code's background calls), sonnet, opus and subagents — or those calls fail against a name the
  server does not know.
- Worth setting on a big-context server: `CLAUDE_CODE_MAX_CONTEXT_TOKENS` and `CLAUDE_CODE_AUTO_COMPACT_WINDOW` sized
  to the served model (512K context → `524288` / `480000`), `API_TIMEOUT_MS` for long generations, and
  `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1` to keep Claude Code off Anthropic's own endpoints.

## Notes

- Inside the image the engine reports `commit=unknown` (there is no `.git` to stamp); the image's
  `org.opencontainers.image.revision` label is the authoritative commit.
- Settings live in the model folder's `basalt_config.json`, edited on the host; restart `basalt` after a change. The
  container's command line sets only `--host 0.0.0.0`, `--port 8080`, `--totals-file` (in the cache) and
  `--allowed-host`, and they win over the config.
- The server container's root file system is writable: the NVIDIA CDI hook writes library links into it at start
  (`ReadOnly=true` makes the hook fail). `/models` stays read-only.
- Keep the reasoning effort fixed within a long conversation: Qwen4 states it in the first system turn, so a change
  makes the server read the whole context again.
- Linger is on for this user, so the services start at boot.
