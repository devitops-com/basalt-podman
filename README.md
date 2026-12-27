# basalt-podman

Runs the [Basalt](https://github.com/jesdga95/basalt) LLM server on Linux as a service: a rootless Podman container
under a systemd user unit, serving an OpenAI- and Anthropic-compatible API on port 8080.

The image is Basalt's official release, built and attested on GitHub, on a distroless runtime (no shell, no package
manager). The models are mounted read-only, the container has no route out to any network, and an API key guards the
API. One command installs all of it, the model included. [SECURITY.md](SECURITY.md) says what that protects against,
what it does not, and how to report a problem.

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
  - **the GPU for podman's containers**: the NVIDIA driver of the R580 branch or newer (580.95.05 at least; the
    newest of its branch, for NVIDIA's security fixes), and the NVIDIA Container Toolkit with its CDI
    specification;
  - on a distribution with **SELinux** (RHEL and its rebuilds, Fedora, openSUSE), its leave for containers to use
    devices.
- `bash`, `curl`, `tar`, `gzip`, `sed`, `grep`, `find` and the coreutils. A standard installation has them all;
  a minimal one can lack `curl` and `tar`, which HOSTS.md's steps install with podman.
- Optional: the GitHub CLI (`gh`), logged in. The installer then verifies where the image comes from
  ([SECURITY.md](SECURITY.md#what-the-installer-takes-on-trust)).
- Network access to GitHub, its container registry (ghcr.io) and Hugging Face while installing. The service
  itself needs none.

The user who installs needs an account on that machine and nothing more: no `sudo`. The installer checks the three
things above (podman and SELinux before it pulls the image, the GPU before it downloads a model) and names the
one that is missing, and does the rest itself: the systemd user units, linger (so that the service starts at boot
and not at the user's login; `loginctl disable-linger` undoes it) and, with SELinux, the labels of what the service
mounts.

## Install

As the user the service is to run as (not root):

```sh
curl -fsSL https://github.com/devitops-com/basalt-podman/releases/latest/download/get.sh | bash
```

Nothing needs answering on the way. This is the installer of the newest release, and it installs that release from
the files attached to it. `get.sh`:

1. fetches the release's `install.sh` and unit templates, checks that this machine's podman and systemd can run
   the units, pulls the release's image by digest and tags it with the release's name;
2. asks Basalt's own `doctor`, in that image, whether this machine can run it (the driver, a GPU that podman can hand
   to a container), and stops with its findings otherwise, before any large download;
3. makes the model folder `~/.local/share/basalt`, downloads the model pack from Hugging Face into it (34 GB; an
   interrupted download goes on when the command is run again; the pack is checked against its SHA-256) and writes a
   `basalt_config.json`;
4. makes an API key in `~/.config/basalt/api-key`;
5. writes the systemd units, has systemd start the service at boot, and starts it: it is ready once the model is
   loaded.

The newest release is the one marked **Latest** on the
[releases page](https://github.com/devitops-com/basalt-podman/releases): Basalt's official release, in an image built
and attested on GitHub.

What is there already stays: a model folder that has a `basalt_config.json` is left as it is, and a later run keeps the
folder, the key and the other options of the install. Run the command again to move to a newer release (that restarts
the service).

Options go after `bash -s --`; `--help` lists them all, and `--dry-run` says what would be done without doing it:

```sh
curl -fsSL https://github.com/devitops-com/basalt-podman/releases/latest/download/get.sh | bash -s -- --publish 127.0.0.1:8080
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
| `--no-start` | | write the units and do not start the service |

The folders under `~/.config` and `~/.local/share` are under `XDG_CONFIG_HOME` and `XDG_DATA_HOME` where those are
set.

To read the script before it runs, fetch it first: `curl -fsSLO` the same URL, then `bash get.sh`. What it takes on
trust, and how it checks the image and the model pack: [SECURITY.md](SECURITY.md#what-the-installer-takes-on-trust).

### Another release

Every release has a `get.sh` of its own, which installs that release and no other. Its page has the command, with the
release's tag in the place of `latest`:

```sh
curl -fsSL https://github.com/devitops-com/basalt-podman/releases/download/<TAG>/get.sh | bash
```

That goes for the pre-releases on the releases page too. They are something else than the release marked Latest:
builds of the current commit on Basalt's main branch, made on a local machine with newer Python packages and no
attestation ([BUILD.md](BUILD.md#releases)). Their `get.sh` says so when it runs.

The releases up to v0.5.2 have no installer attached, and the command on their pages names the `get.sh` of the
branch `main`, which installs nothing. The `get.sh` of the tag v0.5.2 installs those that hold Basalt 0.8.0 or later:

```sh
curl -fsSL https://raw.githubusercontent.com/devitops-com/basalt-podman/v0.5.2/get.sh | bash -s -- --release gh-v0.5.2_basalt-v0.11.0
```

## Use

```sh
systemctl --user status basalt          # the service; start, stop and restart work the same way
journalctl --user -u basalt -f          # the server's console
curl -s http://127.0.0.1:8080/health    # "loaded": true once the model is in
```

The API is at `http://<address>:8080/v1`, for OpenAI and Anthropic clients, and Basalt's stats page at
`http://<address>:8080/`. From another machine, use this machine's LAN address (`ip -br addr`) where its host name
does not resolve there. Clients name the model `qwen4` and send the first line of `~/.config/basalt/api-key` as the
Bearer token:

```sh
curl -sS http://127.0.0.1:8080/v1/chat/completions -H 'Content-Type: application/json' \
  -H "Authorization: Bearer $(head -1 ~/.config/basalt/api-key)" \
  -d '{"model":"qwen4","messages":[{"role":"user","content":"Reply with the word ready."}],"max_tokens":64}'
```

The API is plain HTTP and, as installed, listens on every address of the machine: [SECURITY.md](SECURITY.md#the-api)
says what that means and how to narrow it.

To work with it from a coding agent, [CLIENTS.md](CLIENTS.md) has the configuration for Claude Code, Codex, Gemini CLI,
the DeepSeek Harness, OpenCode and pi.

Basalt's settings are in `basalt_config.json` in the model folder; restart the service after an edit. The installer
sets a context of 65,536 tokens and the `nvfp4` KV cache, which fit the smallest supported card,
[`fit-max-tokens`](CLIENTS.md#fit-max-tokens), and [image input](CLIENTS.md#images) where the model reads images. A
card with more memory takes a larger context
([Basalt's configuration reference](https://github.com/jesdga95/basalt/blob/main/docs/configuration/index.md)).
The address, the port, the API key and the allowed host names are not read from that file: the service's command
line sets them, from the installer's options, so change them by running the installer again.

Video input is off: the image has no FFmpeg, which Basalt needs for video alone, and the server refuses a video
with that reason ([why](SECURITY.md#the-image)).

## Remove

The installer wrote two systemd units, pulled an image and made a few folders, all the user's own. To take the
service away again, as that user:

```sh
systemctl --user stop basalt basalt-internal-network
rm ~/.config/containers/systemd/basalt.container ~/.config/containers/systemd/basalt-internal.network
systemctl --user daemon-reload
podman network rm basalt-internal
podman images ghcr.io/devitops-com/basalt       # one for each release installed; then: podman rmi <IMAGE ID>
```

What is left is data, to keep or to delete: the model folder (`~/.local/share/basalt`, 34 GB with the default
pack), Basalt's cache (`~/.cache/basalt`), the API key (`~/.config/basalt/api-key`), the installer's saved options
(`~/.config/basalt-podman`) and the release's `install.sh` (`~/.local/share/basalt-podman`). Linger stays on for
the user; `loginctl disable-linger` turns it off, where no other service of the user needs it.

## Everything else

- [HOSTS.md](HOSTS.md): preparing the machine. The supported distributions, podman on each, the GPU for
  containers, SELinux, the firewall.
- [CLIENTS.md](CLIENTS.md): how to point a coding agent at the service.
- [SECURITY.md](SECURITY.md): how to report a vulnerability, what the container and the image are protected
  against, how a release is verified, the scans, the security status of the images, and how updates arrive.
- [BUILD.md](BUILD.md), the developer documentation: what the installed service consists of, what each workflow
  needs on the machine, `install.sh`, building the image yourself, Basalt's own tests in the image, the tests of
  the installers on each distribution, `make`, and the two kinds of release with their CI.
- [CHANGELOG.md](CHANGELOG.md): what changed in each version of this packaging.
- [LICENSE](LICENSE): the MIT licence, for this packaging. Basalt has its own.
