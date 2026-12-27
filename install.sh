#!/bin/bash
# install.sh: write the Basalt Quadlet units into ~/.config/containers/systemd and reload systemd (user instance).
#
# Options not given are taken from the last install (saved in ~/.config/basalt-podman/install.conf), else from the
# defaults below, so a plain `./install.sh --now` after a rebuild keeps the model folder, the published address, the
# host names and the API key. The image is not saved: it is --image's, else the local build's, and in the install.sh
# of a release (its install.tar.gz) the release's own.
#
#   --model-dir DIR      models and basalt_config.json, mounted read-only (default ~/.local/share/basalt; get.sh
#                        makes the folder, with a model and a basalt_config.json, where there is none)
#   --cache-dir DIR      Basalt's cache, mounted read-write (default ~/.cache/basalt)
#   --publish ADDR:PORT  where the API is published (default 0.0.0.0:8080: this machine and the LAN)
#   --allowed-host NAME  a host name clients use for this machine (repeatable; replaces the saved list; default
#                        `uname -n` and `uname -n`.local). Only checked without an API key: IP addresses always pass
#                        Basalt's Host check, names must be listed, and with a key the check is off.
#   --api-key-file FILE  require the key on FILE's first line (mounted read-only) on /v1/*, /metrics and /api/*
#   --no-api-key         remove the saved API key: the API is then open to anyone who can reach it
#   --image REF          the image to run (default: localhost/basalt:latest, or the release's). The units name its image
#                        ID, so a later rebuild changes nothing until install.sh runs again.
#   --now                (re)create the networks, check that the server's network is internal, (re)start the services
#   --check              check that this host can run the units, and install nothing: get.sh asks this before it
#                        downloads an image or a model
#
# It fits the units to the host it runs on, and needs no root for any of it:
#   - it turns linger on for the user, so that systemd starts the service at boot and not at the user's login;
#   - on a host with SELinux the units' mounts carry the z option, which has podman label the model folder, the cache
#     and the API key file for containers;
#   - on a systemd before 254 the units leave out the restart back-off, which it does not know.
# What it cannot do without root is the host's own setup (podman, the GPU for containers): HOSTS.md.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
die() { echo "install.sh: $*" >&2; exit 1; }
conf=${XDG_CONFIG_HOME:-$HOME/.config}/basalt-podman/install.conf
# In a release's install.sh these two are the release's own: .github/scripts/release-assets.sh writes them.
hosts_doc=https://github.com/devitops-com/basalt-podman/blob/main/HOSTS.md
default_image=localhost/basalt:latest

# Defaults, then the last install's options, then this command line.
model_dir=${XDG_DATA_HOME:-$HOME/.local/share}/basalt
cache_dir=$HOME/.cache/basalt
publish=0.0.0.0:8080
hosts="$(uname -n) $(uname -n).local"
key_file=
if [ -f "$conf" ]; then
    while IFS='=' read -r k v; do
        case $k in
            model_dir) model_dir=$v ;; cache_dir) cache_dir=$v ;; publish) publish=$v ;;
            allowed_hosts) hosts=$v ;; api_key_file) key_file=$v ;;
        esac
    done < "$conf"
fi
image_ref=$default_image
cli_hosts=()
now=0
check=''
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
        --check) check=1; shift ;;
        *) die "unknown option $1" ;;
    esac
done
[ ${#cli_hosts[@]} -eq 0 ] || hosts="${cli_hosts[*]}"
read -ra host_list <<< "$hosts"                     # split here, once: a name may be "*", which no loop may expand

# What the host has to have before a unit is worth writing: podman 5.0.0 or newer with its Quadlet generator where
# systemd looks for it, a systemd user session, subordinate IDs for a rootless container, and on a host with SELinux
# its leave for containers to use devices. HOSTS.md says what root does about each.
quadlet=''                                          # the generator: it can say why it made no unit (below)
check_host() {
    local version folder ranges
    command -v podman > /dev/null || die "podman is not installed ($hosts_doc)"
    version=$(podman --version) || die "podman does not run (podman --version fails)"       # "podman version 5.4.2"
    [[ $version =~ ([0-9]+)\.[0-9]+\.[0-9]+ ]] || die "cannot read podman's version from '$version'"
    [ "${BASH_REMATCH[1]}" -ge 5 ] \
        || die "podman ${BASH_REMATCH[0]} is too old: the units take podman 5.0.0 or newer ($hosts_doc#a-podman-older-than-500)"
    systemctl --user show-environment > /dev/null 2>&1 \
        || die "no systemd user session here (systemctl --user fails): log in as the user itself, not through su or sudo"
    # systemd runs the first generator of a name that it finds, in this order: a podman built by hand, in /usr/local,
    # goes before the distribution's.
    for folder in /etc/systemd/user-generators /usr/local/lib/systemd/user-generators /usr/lib/systemd/user-generators; do
        [ -n "$quadlet" ] || [ ! -x "$folder/podman-user-generator" ] || quadlet=$folder/podman-user-generator
    done
    [ -n "$quadlet" ] \
        || die "podman's Quadlet generator (podman-user-generator) is in none of systemd's generator folders: this podman cannot run the service's units ($hosts_doc)"
    # UserNS=keep-id maps the user's subordinate IDs (/etc/subuid, /etc/subgid) into the container.
    ranges=$(podman unshare cat /proc/self/uid_map) \
        || die "rootless podman cannot make a user namespace here (podman unshare fails; its words are above) ($hosts_doc#podman)"
    [ "$(wc -l <<< "$ranges")" -gt 1 ] \
        || die "rootless podman has no subordinate user IDs for $(id -un) ($hosts_doc#subordinate-ids)"
    # SELinux, where it enforces, keeps a container away from every device node, the GPU's among them, until root
    # has allowed containers the devices they are handed. The switch says "1 1" (now, and after a reboot) when it is on.
    if [ "$(cat /sys/fs/selinux/enforce 2> /dev/null)" = 1 ] && [ -r /sys/fs/selinux/booleans/container_use_devices ] \
        && [ "$(cut -d' ' -f1 /sys/fs/selinux/booleans/container_use_devices)" != 1 ]; then
        die "SELinux keeps containers away from the GPU's device nodes here. As root, once: setsebool -P container_use_devices on ($hosts_doc#selinux)"
    fi
}
check_host
systemd_version=$(systemctl --version | sed -n '1s/^systemd \([0-9][0-9]*\).*/\1/p')
selinux=''; [ ! -e /sys/fs/selinux/enforce ] || selinux=1
if [ -n "$check" ]; then
    echo "install.sh: this host can run the units: $(podman --version), systemd ${systemd_version:-?}${selinux:+, SELinux}"
    exit 0
fi

# On a host with SELinux a container reads and writes only what is labelled for containers. podman labels a mount's
# source itself when the mount asks for it (the z option), which takes one that is the user's own and can be written
# to. One that is not (a read-only or shared file system, somebody else's folder) has to carry the label already,
# and that is root's to do before the installation.
label_option() {                                    # label_option PATH WHAT: ",z" or nothing, for PATH's Volume= line
    local path=$1 what=$2 home parent
    [ -n "$selinux" ] || return 0
    if [ -O "$path" ] && { [ -f "$path" ] || [ -w "$path" ]; }; then    # a file needs only to be the user's (a key of mode 0400)
        home=$(realpath -e "$HOME")
        if [ -d "$path" ]; then                     # a folder is labelled with all that is in it
            parent=${path%/}                        # "/" becomes "", and the pattern below "/*": every folder's parent
            case $home/ in
                "$parent"/*) die "SELinux: the $what $path is your home folder, or holds it, and would be labelled for containers with all that is in it: give it a folder of its own" ;;
            esac
        fi
        printf ',z'
        return 0
    fi
    case $(stat -c %C "$path" 2> /dev/null) in
        *:container_file_t:*|*:container_ro_file_t:*) ;;
        *) die "SELinux: the $what $path is not labelled for containers, and is not yours to label ($hosts_doc#selinux)" ;;
    esac
}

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
for h in "${host_list[@]}"; do
    [[ $h =~ ^[A-Za-z0-9.*-]+$ ]] || die "--allowed-host '$h': letters, digits, '.', '-' and '*' only"
done
if [ -n "$key_file" ]; then
    key_file=$(realpath -e "$key_file") || die "API key file $key_file missing"
    plain_path "$key_file" "API key"
    [ -s "$key_file" ] || die "API key file $key_file is empty"
fi
model_label=$(label_option "$model_dir" "model folder")
cache_label=$(label_option "$cache_dir" "cache folder")
key_label=''
[ -z "$key_file" ] || key_label=$(label_option "$key_file" "API key file")

# The image: pinned by ID, so the units keep running this build whatever its tags point to later.
podman image exists "$image_ref" || die "image $image_ref missing: podman pull it, or build it with ./build.sh in a checkout"
image_id=$(podman image inspect "$image_ref" --format '{{.Id}}')
image_tags=$(podman image inspect "$image_ref" --format '{{range .RepoTags}}{{.}} {{end}}')

extra=""
for h in "${host_list[@]}"; do extra+=" --allowed-host $h"; done
key_volume="# no API key (install.sh --api-key-file FILE adds one)"
if [ -n "$key_file" ]; then
    key_volume="Volume=$key_file:/run/secrets/basalt-api-key:ro$key_label"
    extra+=" --api-key-file /run/secrets/basalt-api-key"
fi
# RestartSteps= and RestartMaxDelaySec= are systemd 254's: an older one restarts every RestartSec, without them.
backoff=()
[ "${systemd_version:-0}" -ge 254 ] || backoff=(-e '/^RestartSteps=/d' -e '/^RestartMaxDelaySec=/d')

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
    -e "s|@MODEL_LABEL@|$model_label|" -e "s|@CACHE_LABEL@|$cache_label|" \
    -e "s|@KEY_VOLUME@|$(esc "$key_volume")|" -e "s|@EXTRA_ARGS@|$(esc "${extra# }")|" \
    -e "s|@PUBLISH@|$(esc "$publish")|g" "${backoff[@]}" \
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

# systemd has podman's generator turn the two files into services. Where it made none, the generator says why: a
# line of the unit that this podman does not know, most likely.
systemctl --user daemon-reload
for unit in basalt-internal-network.service basalt.service; do
    [ "$(systemctl --user show "$unit" -p LoadState --value 2> /dev/null)" != loaded ] || continue
    echo "install.sh: podman's Quadlet generator made no $unit out of the units in $dest. It says:" >&2
    "$quadlet" -dryrun -user 2>&1 > /dev/null | sed 's/^/install.sh:   /' >&2 || true
    die "the service is not installed ($(podman --version), systemd ${systemd_version:-?})"
done
echo "installed into $dest:"
echo "  image   $image_ref = ${image_tags% } (ID ${image_id:0:12})"
echo "  models  $model_dir (read-only); cache $cache_dir"
echo "  API     http://$publish/v1 (plain HTTP)${key_file:+, API key from $key_file}; hosts $hosts"
[ -z "$model_label$cache_label$key_label" ] || echo "  SELinux podman labels what the units mount for containers (the z option)"
[ ${#backoff[@]} -eq 0 ] || echo "  systemd ${systemd_version:-?}: a failed service is restarted every 10 s, without the back-off of systemd 254"
if [ -z "$key_file" ] && [[ $publish != 127.* && $publish != "[::1]"* ]]; then
    echo "install.sh: warning: no API key: anyone who can reach $publish can use the model (--api-key-file FILE)" >&2
fi
# A user's services run while the user is logged in, unless the user lingers: then systemd starts them at boot.
linger() { loginctl show-user "$(id -un)" -p Linger --value 2> /dev/null; }
if [ "$(linger)" != yes ]; then
    loginctl --no-ask-password enable-linger > /dev/null 2>&1 || true
    if [ "$(linger)" = yes ]; then
        echo "  linger  turned on for $(id -un): the service starts at boot, without a login"
    else
        echo "install.sh: warning: cannot turn linger on for $(id -un): the service starts at login, not at boot." \
             "As root: loginctl enable-linger $(id -un) (a user can do it where polkit is installed: $hosts_doc#podman)" >&2
    fi
fi

internal_ok() {
    [ "$(podman network inspect basalt-internal --format '{{.Internal}}' 2>/dev/null)" = true ] \
        && podman network inspect basalt-internal --format '{{range .Subnets}}{{.Subnet}} {{end}}' | grep -q '10.89.5.0/24'
}
if [ -n "$old_forwarder" ] && [ "$now" != 1 ]; then
    echo "install.sh: note: the old basalt-forward container still serves the API until ./install.sh --now," \
         "which stops it and has basalt publish $publish itself" >&2
fi
# Each unit in a call of its own: given several, the systemctl of systemd 262 and later does nothing to any of them
# when one is not loaded, and the units of older installs (basalt-forward, basalt-edge) are loaded on few machines.
each_unit() {                                       # each_unit VERB UNIT...
    local verb=$1 unit
    shift
    for unit in "$@"; do systemctl --user "$verb" "$unit" 2> /dev/null || true; done
}
if [ "$now" = 1 ]; then
    each_unit stop basalt-forward.service basalt.service
    # The networks are created once and kept; recreate them so a changed .network file (subnet, internal) applies.
    # Their Quadlet units stay "active" after creating them, so stop those too, or systemd would not create them again.
    each_unit stop basalt-internal-network.service basalt-edge-network.service
    for net in basalt-internal basalt-edge; do podman network rm "$net" >/dev/null 2>&1 || true; done
    each_unit reset-failed basalt-forward.service basalt-edge-network.service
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
