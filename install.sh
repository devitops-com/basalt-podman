#!/bin/bash
# install.sh: write the Basalt Quadlet units into ~/.config/containers/systemd and reload systemd (user instance).
#
#   --model-dir DIR      models and basalt_config.json, mounted read-only (default /var/cache/devai/basalt)
#   --cache-dir DIR      Basalt's cache, mounted read-write (default ~/.cache/basalt)
#   --publish ADDR:PORT  where the API is published (default 0.0.0.0:8080: this machine and the LAN)
#   --allowed-host NAME  a host name clients use for this machine (repeatable; default: `hostname` and `hostname`.local).
#                        IP addresses always pass Basalt's Host check; names must be listed.
#   --api-key-file FILE  require the key on FILE's first line on /v1/* (mounted read-only; default: no key)
#   --image REF          the image to run (default: the versioned tag localhost/basalt:latest points to, so a rebuild
#                        changes nothing until install.sh runs again)
#   --now                stop the services, recreate their networks, start them and check the result
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
model_dir=/var/cache/devai/basalt
cache_dir=$HOME/.cache/basalt
publish=0.0.0.0:8080
hosts=()
key_file=
image=
now=0
while [ $# -gt 0 ]; do
    case $1 in
        --model-dir) model_dir=$2; shift 2 ;;
        --cache-dir) cache_dir=$2; shift 2 ;;
        --publish) publish=$2; shift 2 ;;
        --allowed-host) hosts+=("$2"); shift 2 ;;
        --api-key-file) key_file=$2; shift 2 ;;
        --image) image=$2; shift 2 ;;
        --now) now=1; shift ;;
        *) echo "install.sh: unknown option $1" >&2; exit 2 ;;
    esac
done
die() { echo "install.sh: $*" >&2; exit 1; }

# A path goes into a Quadlet Volume= line: ":" would split it, "%" is a systemd specifier, "$" an expansion.
plain_path() {
    case $1 in *[:%\$]*|*$'\n'*) die "$2 path $1: ':', '%', '\$' and newlines are not supported" ;; esac
}
model_dir=$(realpath -e "$model_dir") || die "model folder $model_dir missing"
[ -f "$model_dir/basalt_config.json" ] || die "$model_dir/basalt_config.json missing"
mkdir -p "$cache_dir"
cache_dir=$(realpath -e "$cache_dir")
plain_path "$model_dir" model; plain_path "$cache_dir" cache
[ ${#hosts[@]} -gt 0 ] || hosts=("$(hostname)" "$(hostname).local")

if [ -z "$image" ]; then
    podman image exists localhost/basalt:latest || die "no localhost/basalt:latest image: run ./build.sh first"
    image=$(podman image inspect localhost/basalt:latest --format '{{range .RepoTags}}{{println .}}{{end}}' \
            | grep -v ':latest$' | head -1)
    [ -n "$image" ] || image=localhost/basalt:latest
fi
podman image exists "$image" || die "image $image missing"

extra=""
for h in "${hosts[@]}"; do extra+=" --allowed-host $h"; done
key_volume="# no API key (install.sh --api-key-file FILE adds one)"
if [ -n "$key_file" ]; then
    key_file=$(realpath -e "$key_file") || die "API key file $key_file missing"
    plain_path "$key_file" "API key"
    key_volume="Volume=$key_file:/run/secrets/basalt-api-key:ro"
    extra+=" --api-key-file /run/secrets/basalt-api-key"
fi

dest=$HOME/.config/containers/systemd
mkdir -p "$dest"
esc() { printf '%s' "$1" | sed -e 's/[\\|&]/\\&/g'; }
sed -e "s|@IMAGE@|$(esc "$image")|" -e "s|@MODEL_DIR@|$(esc "$model_dir")|" -e "s|@CACHE_DIR@|$(esc "$cache_dir")|" \
    -e "s|@KEY_VOLUME@|$(esc "$key_volume")|" -e "s|@EXTRA_ARGS@|$(esc "${extra# }")|" \
    "$here/quadlet/basalt.container.in" > "$dest/basalt.container"
sed -e "s|@IMAGE@|$(esc "$image")|" -e "s|@PUBLISH@|$(esc "$publish")|g" \
    "$here/quadlet/basalt-forward.container.in" > "$dest/basalt-forward.container"
cp "$here/quadlet/basalt-internal.network" "$here/quadlet/basalt-edge.network" "$dest/"
grep -q '@[A-Z_]*@' "$dest/basalt.container" "$dest/basalt-forward.container" && die "unfilled placeholder in a unit"

systemctl --user daemon-reload
echo "installed into $dest: image $image, models $model_dir (read-only), cache $cache_dir, API on $publish," \
     "hosts ${hosts[*]}${key_file:+, API key from $key_file}"
[ "$(loginctl show-user "$USER" -p Linger --value 2>/dev/null)" = yes ] \
    || echo "install.sh: note: linger is off, so the services start at login, not at boot (loginctl enable-linger)"

if [ "$now" = 1 ]; then
    systemctl --user stop basalt-forward.service basalt.service 2>/dev/null || true
    # The networks are created once and kept; recreate them so a changed .network file (subnet, internal) applies.
    # Their Quadlet units stay "active" after creating them, so stop those too, or systemd would not create them again.
    systemctl --user stop basalt-internal-network.service basalt-edge-network.service 2>/dev/null || true
    for net in basalt-internal basalt-edge; do podman network rm "$net" >/dev/null 2>&1 || true; done
    systemctl --user start basalt.service
    systemctl --user start basalt-forward.service
    [ "$(podman network inspect basalt-internal --format '{{.Internal}}')" = true ] \
        || die "basalt-internal is not an internal network: the server could reach out"
    echo "started: $(systemctl --user is-active basalt.service) basalt (model loaded), $(systemctl --user is-active basalt-forward.service) basalt-forward"
else
    echo "start: systemctl --user start basalt-forward   (it waits for basalt to load its model)"
fi
