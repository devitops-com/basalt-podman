# basalt-podman

Runs the [Basalt](https://github.com/jesdga95/basalt) LLM server on Linux as a service: a rootless Podman container
under a systemd user unit, serving an OpenAI- and Anthropic-compatible API on port 8080.

The image is Basalt's official release, built and attested on GitHub, on a distroless runtime (no shell, no package
manager). The models are mounted read-only, the container has no route out to any network, and an API key guards the
API. One command installs all of it, the model included.

## Requirements

Hardware:

- An NVIDIA Blackwell GPU: Basalt runs on Blackwell only. This image is for a discrete card (RTX 50 series, RTX PRO
  Blackwell) in an x86-64 machine whose CPU has AVX2.
- Memory for the model. Basalt keeps on the card what fits and the rest of the model in system RAM, so how much of
  each a model takes depends on the card: [Basalt's model pages](https://github.com/jesdga95/basalt/blob/main/docs/models/index.md)
  say what each needs. The default model here is Qwen4-35B-A3B (NVFP4).
- Disk: 34 GB for the default model pack, about 1 GB for the image, and room for Basalt's cache.

Software:

- Linux on x86-64, in a release its vendor supports, of Debian, Ubuntu, RHEL and its rebuilds (Rocky Linux,
  AlmaLinux), Fedora, openSUSE or Arch Linux. [HOSTS.md](HOSTS.md#supported-distributions) lists the releases.
- Three things that root sets up once, each with its steps in [HOSTS.md](HOSTS.md):
  - **podman** 5.0.0 or newer, from the distribution's packages;
  - **the GPU for podman's containers**: the NVIDIA driver of the R580 branch or newer (580.95.05 at least), and
    the NVIDIA Container Toolkit with its CDI specification. The image holds no driver: podman hands the host's GPU
    and driver libraries to the container through the CDI device `nvidia.com/gpu=all`;
  - on a distribution with **SELinux** (RHEL and its rebuilds, Fedora, openSUSE), its leave for containers to use
    devices: `sudo setsebool -P container_use_devices on`.
- `curl`, `tar`, `gzip` and the coreutils.

The user who installs needs an account on that machine and nothing more: no `sudo`. The installer checks the three
things above (podman and SELinux before it downloads anything, the GPU before it downloads a model) and names the
one that is missing, and does the rest itself: the systemd user units, linger (so that the service starts at boot
and not at the user's login; `loginctl disable-linger` undoes it) and, with SELinux, the labels of what the service
mounts.

## Install

As the user the service is to run as (not root):

```sh
curl -fsSL https://raw.githubusercontent.com/devitops-com/basalt-podman/main/get.sh | bash
```

Nothing needs answering on the way. `get.sh`:

1. takes the newest release of this repository, checks that this machine's podman and systemd can run its units,
   and pulls its image by digest;
2. asks Basalt's own `doctor`, in that image, whether this machine can run it (the driver, a GPU that podman can hand
   to a container), and stops with its findings otherwise, before any large download;
3. makes the model folder `~/.local/share/basalt`, downloads the model pack from Hugging Face into it (34 GB; an
   interrupted download goes on when the command is run again; the pack is checked against its SHA-256) and writes a
   `basalt_config.json`;
4. makes an API key in `~/.config/basalt/api-key`;
5. writes the systemd units, has systemd start the service at boot, and starts it: it is ready once the model is
   loaded.

It installs the release marked **Latest** on the [releases page](https://github.com/devitops-com/basalt-podman/releases):
Basalt's official release, in an image built and attested on GitHub. The pre-releases listed there are something else:
builds of Basalt's development branch, made on a local machine with newer Python packages and no attestation
([BUILD.md](BUILD.md#releases)); `get.sh` does not install those.

What is there already stays: a model folder that has a `basalt_config.json` is left as it is, and a later run keeps the
folder, the key and the other options of the install. Run the command again to move to a newer release (that restarts
the service).

Options go after `bash -s --`; `--help` lists them all, and `--dry-run` says what would be done without doing it:

```sh
curl -fsSL https://raw.githubusercontent.com/devitops-com/basalt-podman/main/get.sh | bash -s -- --publish 127.0.0.1:8080
```

| Option | Default | |
| --- | --- | --- |
| `--model-dir DIR` | `~/.local/share/basalt` | the folder for the models and `basalt_config.json` |
| `--model OWNER/REPOSITORY/FILE.basalt` | `jesdga/Qwen4-35B-A3B-Basalt/Qwen4-35B-A3B-NVFP4.basalt` | the pack on Hugging Face for a new model folder (a pack in parts: its part 1); `HF_TOKEN`, when set, goes with the requests |
| `--max-context N` | `65536` | the context of the new `basalt_config.json`, in tokens |
| `--kv FORMAT` | `nvfp4` | its KV cache format: `nvfp4`, `int8` or `fp16` |
| `--publish ADDR:PORT` | `0.0.0.0:8080` | where the API listens: this machine and its network; `127.0.0.1:8080` for this machine only |
| `--api-key-file FILE` | a new key in `~/.config/basalt/api-key` | the API key is FILE's first line |
| `--no-api-key` | | no key: anyone who can reach the address can use the model |
| `--allowed-host NAME` | this machine's names | a host name clients use for this machine (repeatable); only checked without a key |
| `--cache-dir DIR` | `~/.cache/basalt` | Basalt's cache: logs, the conversation cache, token totals |
| `--release TAG` | the newest | another release, `gh-vX.Y.Z_basalt-vA.B.C` (Basalt 0.8.0 or later) |
| `--no-start` | | write the units and do not start the service |

To read the script before it runs, fetch it first: `curl -fsSLO` the same URL, then `bash get.sh`. What it takes on
trust: the script, `install.sh` and the unit templates come from this repository over HTTPS. The image is the one the
release names, by digest, and where the GitHub CLI (`gh`) is installed and logged in, `get.sh` verifies that this
repository's release workflow built it; it warns where it cannot. The default model pack must have the SHA-256
written into `get.sh`.

## Use

```sh
systemctl --user status basalt          # the service; start, stop and restart work the same way
journalctl --user -u basalt -f          # the server's console
curl -s http://127.0.0.1:8080/health    # "loaded": true once the model is in
```

The API is at `http://<address>:8080/v1`, for OpenAI and Anthropic clients; the model's name is `qwen4`. Clients send
the first line of `~/.config/basalt/api-key` as the Bearer token:

```sh
curl -sS http://127.0.0.1:8080/v1/chat/completions -H 'Content-Type: application/json' \
  -H "Authorization: Bearer $(head -1 ~/.config/basalt/api-key)" \
  -d '{"model":"qwen4","messages":[{"role":"user","content":"Reply with the word ready."}],"max_tokens":64}'
```

The API is plain HTTP: the key and every prompt cross the network unencrypted. On a network you do not trust, publish
it for this machine only (`--publish 127.0.0.1:8080`) and put what you trust in front of it.

To work with it from a coding agent, [CLIENTS.md](CLIENTS.md) has the configuration for Claude Code, Codex, Gemini CLI,
the DeepSeek Harness, OpenCode and pi.

Basalt's settings are in `basalt_config.json` in the model folder; restart the service after an edit. The installer
sets a context of 65,536 tokens and the `nvfp4` KV cache, which fit the smallest supported card, and
`fit-max-tokens`, with which a request that asks for more room to answer than the context has left gets what is left
and is not refused: a card with more memory takes a larger context ([Basalt's configuration reference](https://github.com/jesdga95/basalt/blob/main/docs/configuration/index.md)).

## Everything else

- [HOSTS.md](HOSTS.md): preparing the machine. The supported distributions, podman on each, the GPU for
  containers, SELinux, the firewall.
- [CLIENTS.md](CLIENTS.md): how to point a coding agent at the service.
- [BUILD.md](BUILD.md), the developer documentation: what the installed service consists of (the network, the user,
  the health checks), `install.sh` and its options, building the image yourself, the two kinds of release and where
  their images, SBOMs and security status are, the CI, and how the installers are tested on each distribution.
