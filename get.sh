#!/bin/bash
# get.sh: Basalt as a rootless Podman service in one command, without a checkout of this repository:
#
#   curl -fsSL https://github.com/devitops-com/basalt-podman/releases/latest/download/get.sh | bash
#   curl -fsSL https://github.com/devitops-com/basalt-podman/releases/latest/download/get.sh | bash -s -- --help
#
# Or fetched first, to read before it runs: curl -fsSLO <that URL>, then bash get.sh. What it does, its options and
# what it takes on trust: usage() below, which --help prints, and README.md.
#
# Every release has a get.sh of its own, which installs that release and nothing else. The one in the repository is
# what they are made from (.github/scripts/release-assets.sh), and installs nothing.
#
# Nothing runs before the last line, which calls main inside braces: a download cut short, anywhere, runs nothing.
set -euo pipefail

# What this get.sh installs. release-assets.sh writes these four lines when a release is made: its repository, its tag,
# its image by digest, and the SHA-256 of its install.tar.gz (install.sh and the unit templates).
repo=devitops-com/basalt-podman
release=
image=
install_sha256=

usage() {
    cat <<EOF
get.sh: install Basalt as a rootless Podman service (a systemd user service), or move it to a newer release.

  curl -fsSL https://github.com/$repo/releases/latest/download/get.sh | bash
  curl -fsSL https://github.com/$repo/releases/latest/download/get.sh | bash -s -- [options]

Every release has a get.sh of its own, which installs that release. "latest" above is the newest: Basalt's official
release, built on GitHub. Another one: https://github.com/$repo/releases/download/TAG/get.sh
This one installs: ${release:-nothing (it is the copy in the repository, not one of a release)}

What it does. Nothing needs answering on the way, and what is there already stays:

  1. fetches install.sh and the unit templates from its release (install.tar.gz), and has install.sh check this host
     (podman, systemd);
  2. pulls the release's image by digest, tags it with the release's name, and verifies that the release workflow
     built it (its build provenance attestation) where the GitHub CLI, gh, is installed and logged in; it warns
     where it cannot. A rel- pre-release, built on the maintainer's machine, has no attestation, and it says so;
  3. asks Basalt's own doctor, in that image, whether this machine can run it: the NVIDIA driver, a GPU that podman
     can hand to a container, cuBLAS. It stops with the doctor's findings otherwise, before any large download;
  4. makes the model folder, downloads the model pack from Hugging Face (resumable; checked against its SHA-256) and
     writes a basalt_config.json, with image input on where the model can read images. A folder that has a
     basalt_config.json is left as it is: models and config are yours;
  5. on a first install makes an API key; a later run keeps what is installed, the key or none;
  6. runs that install.sh, which writes the Quadlet units, has systemd start the service at boot (linger)
     and (re)starts it, waiting for the model.

Options. One not given keeps what the last install used (install.sh saves them), else the default:

  --model-dir DIR      the folder for the models and basalt_config.json, mounted read-only into the container
                       (default ~/.local/share/basalt)
  --model PACK         the pack for a new model folder: OWNER/REPOSITORY/FILE.basalt on Hugging Face (default
                       jesdga/Qwen4-35B-A3B-Basalt/Qwen4-35B-A3B-NVFP4.basalt, 34 GB; a pack in parts: its part 1,
                       FILE-01.basalt, and the others follow). HF_TOKEN, when set, goes with the requests
  --max-context N      the context of the new basalt_config.json, in tokens (default 65536)
  --kv FORMAT          its KV cache format: nvfp4, int8 or fp16 (default nvfp4, the smallest)
  --publish ADDR:PORT  where the API listens (default 0.0.0.0:8080: this machine and its network; 127.0.0.1:8080: this
                       machine only). The API is plain HTTP
  --api-key-file FILE  the API key is FILE's first line (default: a new key in ~/.config/basalt/api-key)
  --no-api-key         no API key: anyone who can reach the address can use the model
  --allowed-host NAME  a host name clients use for this machine (repeatable); only checked without an API key
  --cache-dir DIR      Basalt's cache: logs, the conversation cache, token totals (default ~/.cache/basalt)
  --no-start           write the units and do not (re)start the service
  --dry-run            say what would be done; nothing is fetched and nothing is changed
  -h, --help           this text

Needs: Linux on x86-64 with systemd, podman 5.0.0 or newer, curl, tar, gzip and the coreutils, and an NVIDIA
Blackwell GPU set up for podman's containers. HOSTS.md says how to get there on Debian, Ubuntu, RHEL and its
rebuilds, Fedora, openSUSE and Arch Linux; the rest (the user's systemd setup) this script does.

On trust. get.sh comes from its release over HTTPS, and is what you trust. All the rest it installs is named in it:
install.tar.gz by its SHA-256, the image by its digest, whose build provenance is verified with gh when that is
possible. The default pack is fetched at a fixed Hugging Face revision and must have the SHA-256 written into this
script; another pack is checked against the SHA-256 Hugging Face itself records for it, which shows a damaged
download, not a replaced file.
EOF
}

die() { echo "get.sh: $*" >&2; exit 1; }
say() { echo "get.sh: $*"; }

default_pack=jesdga/Qwen4-35B-A3B-Basalt/Qwen4-35B-A3B-NVFP4.basalt
# The default pack as it is at this Hugging Face commit, and its SHA-256 there: what a download of it must be.
default_pack_rev=e986e975935d96b01f491dd9f9bf4ca9dce112d5
default_pack_sha256=09bc931b1a7b8e2544fcc2b9d8c567f72e778fd4b4cbad0d7c21f7a74e3d07c0

https=(--proto '=https' --tlsv1.2)                # every request, and every redirect of one, over HTTPS
fetch() { curl "${https[@]}" -fsSL --retry 3 --retry-delay 2 "$@"; }
hf() {                                          # curl for Hugging Face, with the token when there is one: as a header
    if [ -n "${HF_TOKEN:-}" ]; then                 # read from a pipe, so that it is in no process's command line
        curl "${https[@]}" -H @<(printf 'Authorization: Bearer %s\n' "$HF_TOKEN") "$@"
    else
        curl "${https[@]}" "$@"
    fi
}
# The image as the unit runs it: the host user's id inside (so it reads what this user can), no network, no
# capabilities. Its input is not this script's: piped into bash, that is the script itself.
basalt() {
    podman run --rm --network none --userns=keep-id --user "$(id -u):$(id -g)" \
        --cap-drop=all --security-opt no-new-privileges "$@" < /dev/null
}
# The model folder as a mount: read-only, and on a host with SELinux with the z option, as install.sh gives it to the
# unit. podman then labels the folder for containers, which takes a folder that is the user's own and can be written
# to; another one (a read-only or shared file system, somebody else's folder) has to carry the label already.
models_mount() {
    local label=''
    if [ -e /sys/fs/selinux/enforce ]; then
        if [ -O "$model_dir" ] && [ -w "$model_dir" ]; then
            label=,z
        else
            case $(stat -c %C "$model_dir" 2> /dev/null) in
                *:container_file_t:*|*:container_ro_file_t:*) ;;
                *) die "SELinux: the model folder $model_dir is not labelled for containers, and is not yours to label ($hosts_doc#selinux)" ;;
            esac
        fi
    fi
    printf '%s:/models:ro%s' "$model_dir" "$label"
}

# One file of the pack into $model_dir: resumable, as FILE.part, checked against the size and the SHA-256 Hugging Face
# records for it (its X-Linked-Size and X-Linked-Etag headers; for the default pack the SHA-256 must also be the one
# written above), and only then given its name.
fetch_pack_file() {
    local file=$1 url headers size sha have free got
    url="https://huggingface.co/$hf_repo/resolve/$hf_rev/$file"
    if [ -L "$model_dir/$file" ] || [ -L "$model_dir/$file.part" ]; then
        die "$model_dir/$file (or its .part) is a symbolic link: move it away, or name another --model-dir"
    fi
    headers=$(hf -fsSI --retry 3 "$url" | tr -d '\r') \
        || die "huggingface.co/$hf_repo has no $file (a private or gated repository takes HF_TOKEN)"
    size=$(sed -n 's/^[Xx]-[Ll]inked-[Ss]ize: *//p' <<< "$headers" | tail -1)
    sha=$(sed -n 's/^[Xx]-[Ll]inked-[Ee]tag: *"\{0,1\}\([0-9a-f]\{64\}\)"\{0,1\}$/\1/p' <<< "$headers" | tail -1)
    if ! [[ $size =~ ^[0-9]{1,15}$ ]] || [ -z "$sha" ]; then
        die "Hugging Face records no size and SHA-256 for $hf_repo/$file: not a model pack?"
    fi
    size=$((10#$size))
    if [ -n "$pinned_sha" ] && [ "$sha" != "$pinned_sha" ]; then
        die "Hugging Face records another SHA-256 for $file than the one get.sh expects ($pinned_sha): nothing is downloaded"
    fi
    if [ -f "$model_dir/$file" ]; then               # here already (a run that stopped before the config): checked too
        got=$model_dir/$file
    else
        got=$model_dir/$file.part
        have=0; [ ! -f "$got" ] || have=$(stat -c %s "$got")
        [ "$have" -le "$size" ] || { rm -f "$got"; have=0; }
        free=$(df --output=avail -B1 "$model_dir" | tail -1)
        [ "$free" -gt $((size - have)) ] \
            || die "$model_dir has $((free >> 30)) GiB free, $file needs $(((size - have + (1 << 30) - 1) >> 30)) GiB more: free space, or name another --model-dir"
        if [ "$have" -lt "$size" ]; then
            say "downloading $file from huggingface.co/$hf_repo: $(((size - have) >> 20)) MiB$([ "$have" -eq 0 ] || echo " left of $((size >> 20)) MiB") (an interrupted download goes on when this is run again)"
            hf -fL --retry 5 --retry-delay 5 "${progress[@]}" -C - -o "$got" "$url" \
                || die "the download of $file stopped: run this again to go on with it"
        fi
    fi
    [ "$(stat -c %s "$got")" = "$size" ] \
        || die "$got is not the $size bytes Hugging Face has: delete it, or name another --model-dir"
    say "checking $file against its SHA-256 (a minute or two)"
    [ "$(sha256sum "$got" | cut -d' ' -f1)" = "$sha" ] \
        || die "$got does not have the SHA-256 Hugging Face records ($sha): delete it and run this again"
    [ "$got" = "$model_dir/$file" ] || mv "$got" "$model_dir/$file"
}

# Whether the release's Basalt reads images with the pack: "yes", "no", or else the reason why it does not say. A server
# told to read images ("vision" in its config) does not start with a pack that has no image encoder, and neither
# `config check` nor `doctor` looks for one. So this asks, in the image, the function the server itself asks at its
# start. It reads the head and the metadata of the pack, and needs no GPU.
pack_reads_images() {                               # pack_reads_images IMAGE MODELS_MOUNT PACK_FILE
    local answer
    answer=$(basalt --entrypoint /opt/basalt/.venv/bin/python -v "$2" "$1" -I -c '
import sys
sys.path.insert(0, "/opt/basalt")
from serve.engine.modelfile import ModelSpec, model_config
try:
    model_config(ModelSpec(sys.argv[1], vision="dynamic"), "/opt/basalt/bin/basalt")
except ValueError as error:
    if "drop --vision" not in str(error):
        raise
    print("no")
else:
    print("yes")
' "/models/$3" 2>&1) || true                        # a failure is an answer too: its last line says what failed
    printf '%s\n' "${answer##*$'\n'}"
}

main() {
    local config_home data_home conf
    docs=https://github.com/$repo/blob/${release:-main}      # not local: the messages of other functions name them
    hosts_doc=$docs/HOSTS.md
    config_home=${XDG_CONFIG_HOME:-$HOME/.config}
    data_home=${XDG_DATA_HOME:-$HOME/.local/share}
    conf=$config_home/basalt-podman/install.conf

    # ---- options -----------------------------------------------------------------------------------------------------
    local model_dir='' pack=$default_pack max_context=65536 kv=nvfp4 key_file='' no_key='' start=1 dry_run=''
    local model_options='' pass=()                  # pass: install.sh's own options, handed on as given
    need() { [ $# -ge 2 ] || die "$1 needs a value"; }
    while [ $# -gt 0 ]; do
        case $1 in
            --model-dir) need "$@"; model_dir=$2; shift 2 ;;
            --model) need "$@"; pack=$2; model_options+=" $1"; shift 2 ;;
            --max-context) need "$@"; max_context=$2; model_options+=" $1"; shift 2 ;;
            --kv) need "$@"; kv=$2; model_options+=" $1"; shift 2 ;;
            --cache-dir|--publish|--allowed-host) need "$@"; pass+=("$1" "$2"); shift 2 ;;
            --api-key-file) need "$@"; key_file=$2; shift 2 ;;
            --no-api-key) no_key=1; shift ;;
            --no-start) start=''; shift ;;
            --dry-run) dry_run=1; shift ;;
            -h|--help) usage; exit 0 ;;
            --release) die "there is no --release: every release has a get.sh of its own, https://github.com/$repo/releases/download/TAG/get.sh (up to v0.5.2 they have none: $docs/README.md#another-release)" ;;
            *) die "unknown option '$1' (--help)" ;;
        esac
    done
    [ -n "$release" ] \
        || die "this is the repository's copy of get.sh, which installs nothing. The newest release's: curl -fsSL https://github.com/$repo/releases/latest/download/get.sh | bash"
    [[ $pack =~ ^([A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*)/([A-Za-z0-9][A-Za-z0-9._-]*\.basalt)$ ]] \
        || die "--model '$pack' is not OWNER/REPOSITORY/FILE.basalt"
    hf_repo=${BASH_REMATCH[1]}
    local pack_file=${BASH_REMATCH[2]}
    hf_rev=main pinned_sha=''
    if [ "$pack" = "$default_pack" ]; then hf_rev=$default_pack_rev pinned_sha=$default_pack_sha256; fi
    [[ $max_context =~ ^[1-9][0-9]*$ ]] || die "--max-context '$max_context' is not a number of tokens, such as 65536"
    case $kv in nvfp4|int8|fp16) ;; *) die "--kv '$kv' is not nvfp4, int8 or fp16" ;; esac
    [ -z "$key_file" ] || [ -z "$no_key" ] || die "--api-key-file and --no-api-key exclude each other"
    [ -z "$key_file" ] || [ -s "$key_file" ] || die "--api-key-file $key_file: no such file, or an empty one"

    local tool podman_version
    [ "$(uname -m)" = x86_64 ] || die "the releases' images are built for x86-64, and this machine is $(uname -m)"
    for tool in podman curl tar gzip sed find sha256sum df stat realpath systemctl; do
        command -v "$tool" > /dev/null || die "needs $tool ($hosts_doc)"
    done
    [ "$(id -u)" -ne 0 ] || die "run it as the user the service is to run as, not as root: the service is rootless"
    podman_version=$(podman --version) || die "podman does not run (podman --version fails)"
    [[ $podman_version =~ ([0-9]+)\.[0-9]+\.[0-9]+ ]] || die "cannot read podman's version from '$podman_version'"
    [ "${BASH_REMATCH[1]}" -ge 5 ] \
        || die "podman ${BASH_REMATCH[0]} is too old: the units take podman 5.0.0 or newer ($hosts_doc#a-podman-older-than-500)"
    systemctl --user show-environment > /dev/null 2>&1 \
        || die "no systemd user session here (systemctl --user fails): log in as the user itself, not through su or sudo"

    # The last install's options (install.sh saves them): its model folder stays unless another is named here.
    local saved_model_dir='' saved_key_file='' k v
    if [ -f "$conf" ]; then
        while IFS='=' read -r k v; do
            case $k in model_dir) saved_model_dir=$v ;; api_key_file) saved_key_file=$v ;; esac
        done < "$conf"
    fi
    [ -n "$model_dir" ] || model_dir=${saved_model_dir:-$data_home/basalt}
    case $model_dir in /*) ;; *) model_dir=$PWD/$model_dir ;; esac
    case $model_dir in
        *[%\$:[:space:]]*) die "--model-dir '$model_dir': a path with ':', '%', '\$' or whitespace cannot be mounted" ;;
    esac
    # On a host with SELinux podman labels the model folder for containers, with all that is in it (models_mount):
    # not the home folder, then, nor a folder that holds it. Said here, before anything is downloaded or labelled.
    if [ -e /sys/fs/selinux/enforce ]; then
        local folder
        folder=$(realpath -m "$model_dir")
        folder=${folder%/}                          # "/" becomes "", and the pattern below "/*": every folder's parent
        case $(realpath -m "$HOME")/ in
            "$folder"/*) die "SELinux: the model folder $model_dir is your home folder, or holds it, and would be labelled for containers with all that is in it: give the models a folder of their own" ;;
        esac
    fi
    progress=(--progress-bar); [ -t 2 ] || progress=(-sS)       # a bar on a terminal, errors only in a log

    # ---- 1. the release's install.sh and unit templates --------------------------------------------------------------
    local basalt_version scripts config
    basalt_version=${release##*_basalt-}            # vA.B.C, or in a rel- release Basalt's commit
    basalt_version=${basalt_version%%-*}            # (without the number of a rebuild)
    say "release $release of $repo: Basalt $basalt_version, $image"

    scripts=$data_home/basalt-podman/$release       # kept: its install.sh changes an option of the install later
    config=$model_dir/basalt_config.json
    if [ -n "$dry_run" ]; then
        local attested=', verify its build provenance if gh is installed and logged in'
        [[ $release == gh-* ]] || attested=' (a pre-release: not attested)'
        say "dry run, nothing is changed. It would:"
        echo "  fetch the release's install.sh and unit templates (install.tar.gz) into $scripts"
        echo "  pull the image$attested, tag it ${image%@*}:$release, ask its doctor about this machine"
        if [ -f "$config" ]; then
            echo "  leave $model_dir as it is: it has a basalt_config.json"
        else
            echo "  make $model_dir, download $pack_file from huggingface.co/$hf_repo into it"
            echo "  and write $config ($max_context tokens of context, $kv KV, image input if the model can read images)"
        fi
        if [ -n "$no_key" ]; then echo "  install without an API key"
        elif [ -n "$key_file" ]; then echo "  use the API key in $key_file"
        elif [ ! -f "$conf" ]; then echo "  make an API key in $config_home/basalt/api-key (unless that file has one)"
        else echo "  keep the installed API key setting (${saved_key_file:-no key})"; fi
        echo "  run $scripts/install.sh ${pass[*]:+${pass[*]} }$([ -z "$start" ] || echo --now)"
        exit 0
    fi

    # Into a folder of their own, which replaces the last fetch of this release whole.
    rm -rf "$scripts.new"
    mkdir -p "$scripts.new"
    fetch -o "$scripts.new/install.tar.gz" "https://github.com/$repo/releases/download/$release/install.tar.gz" \
        || die "cannot fetch install.tar.gz of the release $release"
    [ "$(sha256sum "$scripts.new/install.tar.gz" | cut -d' ' -f1)" = "$install_sha256" ] \
        || die "the install.tar.gz of the release $release is not the one this get.sh was released with: nothing is installed"
    tar -xzf "$scripts.new/install.tar.gz" -C "$scripts.new" --no-same-owner || die "cannot unpack install.tar.gz"
    rm "$scripts.new/install.tar.gz"
    rm -rf "$scripts"
    mv "$scripts.new" "$scripts"
    # The host, before anything large is downloaded: install.sh knows what its units need of podman and systemd.
    "$scripts/install.sh" --check < /dev/null || die "this host cannot run the service yet (the line above says why): nothing is installed"

    # ---- 2. the image ------------------------------------------------------------------------------------------------
    if podman image exists "$image"; then
        say "the image is here already"
    else
        say "pulling the image (about 1 GB)"
        podman pull "$image" > /dev/null < /dev/null || die "cannot pull $image"
    fi
    # An image pulled by digest has no tag: it gets the release's, so that podman lists it as what it is. The name it
    # was pulled by goes, or `podman rmi ID` would refuse an image of two names; podman finds it by digest all the same.
    podman tag "$image" "${image%@*}:$release" || die "cannot tag the image as ${image%@*}:$release"
    podman untag "$image" "$image" 2> /dev/null || true         # (an image from an earlier run has that name no more)
    local verdict
    if [[ $release != gh-* ]]; then
        echo "get.sh: WARNING: $release is a pre-release, built on the maintainer's machine and NOT attested:" >&2
        echo "get.sh:          nothing proves what its image was made from. The newest attested release is the one that" >&2
        echo "get.sh:          https://github.com/$repo/releases/latest/download/get.sh installs." >&2
    elif command -v gh > /dev/null && gh attestation --help > /dev/null 2>&1 && gh auth status > /dev/null 2>&1; then
        verdict=$(gh attestation verify "oci://$image" --repo "$repo" \
                      --signer-workflow "$repo/.github/workflows/release.yml" 2>&1 < /dev/null) \
            || { printf '%s\n' "$verdict" >&2; die "the build provenance of $image does not verify: nothing is installed"; }
        say "verified: $repo's release workflow built this image (its build provenance attestation)"
    else
        echo "get.sh: WARNING: the image's build provenance is NOT verified here: that takes the GitHub CLI (gh), logged in." >&2
        echo "get.sh:          It is the image this get.sh names, by digest. To verify it:" >&2
        echo "get.sh:          gh attestation verify oci://$image --repo $repo" >&2
    fi

    # ---- 3. can this machine run it? ---------------------------------------------------------------------------------
    # Basalt's doctor in the image, with the GPU as the service gets it (the CDI device). It is asked about the machine
    # alone here: the model and the config come after it, and are checked again before the start.
    local report
    say "asking Basalt's doctor about this machine"
    if ! report=$(basalt --device nvidia.com/gpu=all "$image" doctor 2>&1); then
        echo "$report" >&2
        case $report in
            *"CDI devices"*)
                echo "get.sh: podman cannot hand the GPU to a container: the NVIDIA Container Toolkit's CDI specification is" >&2
                echo "get.sh: missing. Install the toolkit, then: sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml" >&2
                echo "get.sh: ($hosts_doc#the-gpu-for-containers)" >&2 ;;
        esac
        die "this machine cannot run Basalt $basalt_version yet (the lines above say why): nothing is installed"
    fi
    printf '  %s\n' "${report//$'\n'/$'\n'  }"

    # ---- 4. the model folder, the pack, basalt_config.json -----------------------------------------------------------
    local prefix part next code model_alias tmp_config models reads_images vision images
    if [ -f "$config" ]; then
        say "$model_dir has a basalt_config.json: the folder, its models and the config stay as they are"
        [ -z "$model_options" ] \
            || say "note:$model_options: without effect here, these set up a new model folder (edit $config, or name another --model-dir)"
    else
        mkdir -p "$model_dir"
        fetch_pack_file "$pack_file"
        if [[ $pack_file =~ ^(.*-)01\.basalt$ ]]; then      # a pack in parts: -02, -03, ... until Hugging Face has no more
            prefix=${BASH_REMATCH[1]} part=2
            while :; do
                next=$(printf '%s%02d.basalt' "$prefix" "$part")
                code=$(hf -sS --retry 3 -o /dev/null -I -w '%{http_code}' "https://huggingface.co/$hf_repo/resolve/$hf_rev/$next") \
                    || die "cannot ask Hugging Face for $next: run this again"
                case $code in
                    200|302|307) fetch_pack_file "$next" ;;
                    404) break ;;
                    *) die "Hugging Face answers $code for $next: run this again (a private or gated repository takes HF_TOKEN)" ;;
                esac
                part=$((part + 1))
            done
        fi
        model_alias=${pack_file%%-*}; model_alias=${model_alias%.basalt}; model_alias=${model_alias,,}
        models=$(models_mount)
        reads_images=$(pack_reads_images "$image" "$models" "$pack_file")
        vision='' images='text only'
        case $reads_images in
            yes) vision=', "vision": "dynamic"' images='text and images' ;;
            no) say "$pack_file has no image encoder that Basalt $basalt_version can use: image input stays off" ;;
            *)
                echo "get.sh: WARNING: Basalt does not say whether $pack_file reads images: image input stays off." >&2
                echo "get.sh:          (${reads_images:-no answer})" >&2
                echo "get.sh:          To switch it on: $docs/CLIENTS.md#images" >&2 ;;
        esac
        tmp_config=$(mktemp "$model_dir/.basalt_config.XXXXXX")
        unfinished=$tmp_config                      # not local: the trap runs after main has returned or exited
        trap 'rm -f "$unfinished"' EXIT
        cat > "$tmp_config" <<EOF
// Written by basalt-podman's get.sh on $(date -u +%F). It is yours to edit: neither get.sh nor install.sh changes a
// basalt_config.json that exists. Restart the service after an edit: systemctl --user restart basalt
// Every setting: https://github.com/jesdga95/basalt/blob/$basalt_version/docs/configuration/index.md
// The container mounts this folder read-only at /models, and the unit's command line sets the address and the port.
// max-context and kv are set for the smallest supported card: one with more memory takes a larger context.
// fit-max-tokens: a request that asks for more room to answer than the context has left gets what is left, and is
// not refused. Coding agents ask for a fixed, large allowance with every request (CLIENTS.md in basalt-podman).
// vision: image input, such as an agent's screenshots; "dynamic" holds no GPU memory between two images. Where it is
// not set, images are refused. Set it only for a model file with an image encoder: the server does not start otherwise.
{
  "version": 2,
  "models": [{ "model": "$pack_file", "alias": "$model_alias", "gpu": "0", "max-context": $max_context, "kv": "$kv",
               "fit-max-tokens": true$vision }],
  "server": { "port": 8080 }
}
EOF
        chmod 0644 "$tmp_config"
        basalt -v "$models" "$image" config check "/models/$(basename "$tmp_config")" \
            || die "Basalt's config check refuses the basalt_config.json written for $pack_file (the lines above): nothing is installed"
        mv "$tmp_config" "$config"
        trap - EXIT
        say "wrote $config: $pack_file as '$model_alias', $max_context tokens of context, $kv KV, $images"
    fi
    # The whole of it once more, as the service will see it: the config, the model files it names, the GPU.
    models=$(models_mount)
    if ! report=$(basalt --device nvidia.com/gpu=all -v "$models" "$image" doctor --config /models/basalt_config.json 2>&1); then
        echo "$report" >&2
        die "Basalt's doctor has a problem with $config or the models it names (the lines above): nothing is installed"
    fi

    # ---- 5. the API key ----------------------------------------------------------------------------------------------
    # A first install gets a key. A later run keeps what is installed: the saved key, or none where --no-api-key
    # installed none.
    local key_args=()
    if [ -n "$no_key" ]; then
        key_args=(--no-api-key)
    elif [ -n "$key_file" ]; then
        key_args=(--api-key-file "$key_file")
    elif [ ! -f "$conf" ]; then
        key_file=$config_home/basalt/api-key
        if [ ! -s "$key_file" ]; then
            (umask 077                              # the key, and a folder made for it, are this user's alone
             mkdir -p "$(dirname "$key_file")"
             printf 'basalt-%s\n' "$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')" > "$key_file")
            chmod 0600 "$key_file"
            [[ $(head -1 "$key_file") =~ ^basalt-[0-9a-f]{48}$ ]] || { rm -f "$key_file"; die "cannot make an API key (/dev/urandom?)"; }
            say "made an API key: $key_file (clients send its line as the Bearer token)"
        elif [ -n "$(find "$key_file" -perm /077)" ]; then
            say "note: $key_file is readable by others: chmod 600 it"
        fi
        key_args=(--api-key-file "$key_file")
    fi

    # ---- 6. the units, and the start ---------------------------------------------------------------------------------
    "$scripts/install.sh" --image "$image" --model-dir "$model_dir" "${pass[@]}" "${key_args[@]}" ${start:+--now} < /dev/null
    say "done: the user service 'basalt' (systemctl --user status basalt; journalctl --user -u basalt -f for its console)."
    echo "  The API is plain HTTP: the key and every prompt cross the network unencrypted (this machine only: --publish 127.0.0.1:8080)."
    echo "  Another option later: $scripts/install.sh OPTION --now (it keeps the rest)."
    echo "  A newer release later: curl -fsSL https://github.com/$repo/releases/latest/download/get.sh | bash"
}

{ main "$@"; }
