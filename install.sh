#!/bin/bash
# install.sh: write the Basalt Quadlet units into ~/.config/containers/systemd and reload systemd (user instance).
#
# Options not given are taken from the last install (saved in ~/.config/basalt-podman/install.conf), else from the
# defaults below, so a plain `./install.sh --now` after a rebuild keeps the model folder, the published address, the
# host names and the API key. The image is not saved: it is --image's, else the local build's.
#
#   --model-dir DIR      models and basalt_config.json, mounted read-only (default ~/.local/share/basalt; get.sh
#                        makes the folder, with a model and a basalt_config.json, where there is none)
#   --cache-dir DIR      Basalt's cache, mounted read-write (default ~/.cache/basalt)
#   --publish ADDR:PORT  where the API is published (default 0.0.0.0:8080: this machine and the LAN)
#   --allowed-host NAME  a host name clients use for this machine (repeatable; replaces the saved list; default
#                        `hostname` and `hostname`.local). Only checked without an API key: IP addresses always pass
#                        Basalt's Host check, names must be listed, and with a key the check is off.
#   --api-key-file FILE  require the key on FILE's first line (mounted read-only) on /v1/*, /metrics and /api/*
#   --no-api-key         remove the saved API key: the API is then open to anyone who can reach it
#   --image REF          the image to run (default: localhost/basalt:latest). The units name its image ID, so a later
#                        rebuild changes nothing until install.sh runs again.
#   --now                (re)create the networks, check that the server's network is internal, (re)start the services
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
die() { echo "install.sh: $*" >&2; exit 1; }
conf=${XDG_CONFIG_HOME:-$HOME/.config}/basalt-podman/install.conf

# Defaults, then the last install's options, then this command line.
model_dir=${XDG_DATA_HOME:-$HOME/.local/share}/basalt
cache_dir=$HOME/.cache/basalt
publish=0.0.0.0:8080
hosts="$(hostname) $(hostname).local"
key_file=
if [ -f "$conf" ]; then
    while IFS='=' read -r k v; do
        case $k in
            model_dir) model_dir=$v ;; cache_dir) cache_dir=$v ;; publish) publish=$v ;;
            allowed_hosts) hosts=$v ;; api_key_file) key_file=$v ;;
        esac
    done < "$conf"
fi
image_ref=localhost/basalt:latest
cli_hosts=()
now=0
while [ $# -gt 0 ]; do
    case $1 in
        --model-dir) model_dir=$2; shift 2 ;;
        --cache-dir) cache_dir=$2; shift 2 ;;
        --publish) publish=$2; shift 2 ;;
        --allowed-host) cli_hosts+=("$2"); shift 2 ;;
        --api-key-file) key_file=$2; shift 2 ;;
        --no-api-key) key_file=; shift ;;
        --image) image_ref=$2; shift 2 ;;
        --now) now=1; shift ;;
        *) die "unknown option $1" ;;
    esac
done
[ ${#cli_hosts[@]} -eq 0 ] || hosts="${cli_hosts[*]}"

# Every value goes into a unit line. Paths: ":" would split a Volume=, "%" is a systemd specifier, "$" an expansion.
plain_path() { case $1 in *[%\$:[:space:]]*|"") die "$2 path '$1': empty, or ':', '%', '\$' or whitespace" ;; esac; }
model_dir=$(realpath -e "$model_dir") \
    || die "model folder $model_dir missing (get.sh makes it, with a model and a basalt_config.json; or --model-dir DIR)"
[ -f "$model_dir/basalt_config.json" ] \
    || die "$model_dir/basalt_config.json missing (get.sh downloads a model and writes one into a folder that has none)"
mkdir -p "$cache_dir"
cache_dir=$(realpath -e "$cache_dir")
plain_path "$model_dir" model; plain_path "$cache_dir" cache
[[ $publish =~ ^([0-9]{1,3}(\.[0-9]{1,3}){3}|\[[0-9A-Fa-f:]+\]):[0-9]{1,5}$ ]] \
    || die "--publish '$publish': expected ADDR:PORT, such as 0.0.0.0:8080 or 127.0.0.1:8080"
for h in $hosts; do
    [[ $h =~ ^[A-Za-z0-9.*-]+$ ]] || die "--allowed-host '$h': letters, digits, '.', '-' and '*' only"
done
if [ -n "$key_file" ]; then
    key_file=$(realpath -e "$key_file") || die "API key file $key_file missing"
    plain_path "$key_file" "API key"
    [ -s "$key_file" ] || die "API key file $key_file is empty"
fi

# The image: pinned by ID, so the units keep running this build whatever its tags point to later.
podman image exists "$image_ref" || die "image $image_ref missing: run ./build.sh first (or podman pull it)"
image_id=$(podman image inspect "$image_ref" --format '{{.Id}}')
image_tags=$(podman image inspect "$image_ref" --format '{{range .RepoTags}}{{.}} {{end}}')

extra=""
for h in $hosts; do extra+=" --allowed-host $h"; done
key_volume="# no API key (install.sh --api-key-file FILE adds one)"
if [ -n "$key_file" ]; then
    key_volume="Volume=$key_file:/run/secrets/basalt-api-key:ro"
    extra+=" --api-key-file /run/secrets/basalt-api-key"
fi

# Render into temporary files beside the units and move them into place only when complete: a failed render never
# leaves a half-written unit for systemd to load.
dest=$HOME/.config/containers/systemd
mkdir -p "$dest"
esc() { printf '%s' "$1" | sed -e 's/[\\|&]/\\&/g'; }
tmp_server=$(mktemp "$dest/.basalt.container.XXXXXX")
trap 'rm -f "$tmp_server"' EXIT
sed -e "s|@IMAGE@|$image_id|" -e "s|@IMAGE_NOTE@|$(esc "$image_ref = ${image_tags% }")|" \
    -e "s|@UID@|$(id -u)|" -e "s|@GID@|$(id -g)|" \
    -e "s|@MODEL_DIR@|$(esc "$model_dir")|" -e "s|@CACHE_DIR@|$(esc "$cache_dir")|" \
    -e "s|@KEY_VOLUME@|$(esc "$key_volume")|" -e "s|@EXTRA_ARGS@|$(esc "${extra# }")|" \
    -e "s|@PUBLISH@|$(esc "$publish")|g" \
    "$here/quadlet/basalt.container.in" > "$tmp_server"
! grep -q '@[A-Z_]*@' "$tmp_server" || die "unfilled placeholder in the unit"
chmod 0644 "$tmp_server"
mv "$tmp_server" "$dest/basalt.container"
cp "$here/quadlet/basalt-internal.network" "$dest/"
# basalt publishes its port itself now: an older install's forwarder container and edge network go. A forwarder
# still running keeps serving (its unit file gone) until --now stops it.
old_forwarder=''
[ ! -e "$dest/basalt-forward.container" ] || old_forwarder=1
rm -f "$dest/basalt-forward.container" "$dest/basalt-edge.network"

# Save the options for the next run.
mkdir -p "$(dirname "$conf")"
printf 'model_dir=%s\ncache_dir=%s\npublish=%s\nallowed_hosts=%s\napi_key_file=%s\n' \
    "$model_dir" "$cache_dir" "$publish" "$hosts" "$key_file" > "$conf"

systemctl --user daemon-reload
echo "installed into $dest:"
echo "  image   $image_ref = ${image_tags% } (ID ${image_id:0:12})"
echo "  models  $model_dir (read-only); cache $cache_dir"
echo "  API     http://$publish/v1 (plain HTTP)${key_file:+, API key from $key_file}; hosts $hosts"
if [ -z "$key_file" ] && [[ $publish != 127.* && $publish != "[::1]"* ]]; then
    echo "install.sh: warning: no API key: anyone who can reach $publish can use the model (--api-key-file FILE)" >&2
fi
[ "$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null)" = yes ] \
    || echo "install.sh: note: linger is off, so the services start at login, not at boot (loginctl enable-linger)"

internal_ok() {
    [ "$(podman network inspect basalt-internal --format '{{.Internal}}' 2>/dev/null)" = true ] \
        && podman network inspect basalt-internal --format '{{range .Subnets}}{{.Subnet}} {{end}}' | grep -q '10.89.5.0/24'
}
if [ -n "$old_forwarder" ] && [ "$now" != 1 ]; then
    echo "install.sh: note: the old basalt-forward container still serves the API until ./install.sh --now," \
         "which stops it and has basalt publish $publish itself" >&2
fi
if [ "$now" = 1 ]; then
    systemctl --user stop basalt-forward.service basalt.service 2>/dev/null || true   # basalt-forward: older installs
    # The networks are created once and kept; recreate them so a changed .network file (subnet, internal) applies.
    # Their Quadlet units stay "active" after creating them, so stop those too, or systemd would not create them again.
    systemctl --user stop basalt-internal-network.service basalt-edge-network.service 2>/dev/null || true
    for net in basalt-internal basalt-edge; do podman network rm "$net" >/dev/null 2>&1 || true; done
    systemctl --user reset-failed basalt-forward.service basalt-edge-network.service 2>/dev/null || true
    systemctl --user start basalt-internal-network.service
    internal_ok || die "basalt-internal is not the internal 10.89.5.0/24 network: not starting the server"
    systemctl --user start basalt.service          # returns once the model is loaded (Notify=healthy)
    echo "started: $(systemctl --user is-active basalt.service) basalt (model loaded), API on $publish"
else
    if podman network exists basalt-internal && ! internal_ok; then
        echo "install.sh: warning: the existing basalt-internal network is not internal 10.89.5.0/24: run with --now" >&2
    fi
    if systemctl --user -q is-active basalt.service; then
        echo "the running service keeps its old settings until: ./install.sh --now"
    else
        echo "start: systemctl --user start basalt   (it waits for its model)"
    fi
fi
