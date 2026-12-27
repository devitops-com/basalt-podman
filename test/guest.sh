#!/bin/bash
# test/guest.sh PHASE [FAMILY]: the part of test/run.sh and test/gpu.sh that runs inside a guest. It prints one line per
# check, "ok    ..." or "FAIL  ...", and exits with the number of checks that failed.
#
# Against the stand-in (test/run.sh):
#   refused-selinux  (as bpuser, where SELinux is on, before root has let containers use devices) get.sh stops,
#             says what root has to do, and installs nothing
#   refused   (as bpuser, before the guest has a CDI specification) get.sh stops, says why, and installs nothing
#   install   (as bpuser) get.sh as its documentation has it run, piped into bash; then what the installed service has
#             to be and do
#   boot      (as bpadmin, after a reboot, before bpuser has logged in) the service is up again by itself
#   again     (as bpuser, after that) it still answers; and the versions this guest has, for the record
# With the card (test/gpu.sh):
#   gpu       (as bpuser) get.sh with the newest release's image and the model folder at /srv/basalt; the model answers
#   gpu-boot  (as bpadmin, after a reboot) the service is up again by itself, and the model answers
#
# What runs here is a release's get.sh, made from this guest's copy of the working tree by the script that makes a
# release's files (.github/scripts/release-assets.sh): for the newest release's tag and image with the card, and against
# the stand-in for a release that does not exist, whose image is the stand-in. get.sh fetches its release's
# install.tar.gz from github.com, and the model pack from huggingface.co. A `curl` placed before the real one in PATH
# answers for the first with the file made here, and against the stand-in for the second too: the packs are small files
# made here, with the sections get.sh asks Basalt about and no model in them. So nothing in get.sh is there for the
# test's sake. The shim writes down every address it is asked for, and refuses any at github.com or ghcr.io that it does
# not answer itself: what is installed is what the test put there.
set -uo pipefail

phase=${1:?a phase}
family=${2:-}
bp=/home/bpuser/bp
project=devitops-com/basalt-podman
release=gh-v0.0.0_basalt-v0.8.0                     # a release's name, as the tags are; no such release exists,
pre_release=rel-v0.0.0_basalt-00000000-2            # nor this pre-release
pack='bp-test/Tiny-Standin/Tiny-Standin.basalt'     # nor this pack, which has an image encoder,
text_pack='bp-test/Tiny-Standin/Text-Only.basalt'   # nor this one, which has none,
odd_pack='bp-test/Tiny-Standin/No-Pack.basalt'      # nor this one, which is noise and no pack at all
failed=0
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; failed=$((failed + 1)); }
note() { echo "note  $*"; }
is() { if [ "$2" = "$3" ]; then ok "$1"; else fail "$1: '$2', expected '$3'"; fi; }     # is NAME GOT EXPECTED
holds() { local what=$1; shift; if "$@"; then ok "$what"; else fail "$what"; fi; }      # holds NAME COMMAND...
show() { sed 's/^/      | /' "$1"; }
health() { curl -s --max-time 5 http://127.0.0.1:8080/health; }
field() {                                           # field A.B.C < JSON: that value, as JSON
    python3 -c '
import json, sys
value = json.load(sys.stdin)
for key in sys.argv[1].split("."):
    value = value[int(key)] if isinstance(value, list) else value[key]
print(json.dumps(value))' "$1" 2> /dev/null
}
wait_loaded() {                                     # wait_loaded SECONDS: until /health says the model is loaded
    local until=$((SECONDS + $1))
    while [ "$SECONDS" -lt "$until" ]; do
        [ "$(health | field loaded)" != true ] || return 0
        sleep 2
    done
    return 1
}
restarts() { systemctl --user show basalt.service -p NRestarts --value; }
unit_complaints='unknown (key|lvalue|section)|unsupported key|failed to parse|ignoring'   # of systemd or Quadlet, about a unit's line
wait_restart() {                                    # wait_restart COUNT SECONDS: until systemd counts more restarts
    local until=$((SECONDS + $2))
    while [ "$SECONDS" -lt "$until" ]; do
        [ "$(restarts)" -le "$1" ] || return 0
        sleep 3
    done
    return 1
}
get_sh_of() {                                       # get_sh_of TAG OPTION...: as README has it, piped into bash
    local tag=$1
    shift
    PATH=$bp/shim:$PATH bash -s -- "$@" < "$bp/releases/$tag/get.sh"
}
get_sh() { get_sh_of "$release" "$@"; }

# The files of a release TAG with IMAGE, made as the release workflow makes them.
make_release() {                                    # make_release TAG IMAGE
    "$bp/src/.github/scripts/release-assets.sh" "$bp/releases/$1" "$project" "$1" "$2" || fail "cannot make the files of the release $1"
}

# The packs the shim offers, made with Basalt's own writer in the stand-in image: a model's metadata and an empty
# vocabulary, with and without the section that holds the image encoder; and a megabyte of noise.
packs() {                                           # packs IMAGE
    local kind file
    mkdir -p "$bp/packs"
    head -c 1048576 /dev/urandom > "$bp/packs/${odd_pack##*/}"
    for kind in images text; do
        [ "$kind" = images ] && file=${pack##*/} || file=${text_pack##*/}
        podman run --rm --network none --entrypoint /opt/basalt/.venv/bin/python "$1" -I -c '
import json, sys, tempfile
sys.path.insert(0, "/opt/basalt/tools")
from model_file import ModelWriter
with tempfile.NamedTemporaryFile() as file:
    pack = ModelWriter(file.name)
    pack.add_bytes("meta", json.dumps({"name": "tiny", "gguf_kv": {"general.architecture": "qwen4exp"}}).encode())
    pack.add_bytes("tokenizer/vocab.json", b"{}")
    if sys.argv[1] == "images":
        pack.add_bytes("vision/mmproj", b"no encoder")
    pack.close()
    sys.stdout.buffer.write(open(file.name, "rb").read())' "$kind" > "$bp/packs/$file" < /dev/null \
            || fail "cannot make the pack $file"
    done
}

# The shim. With `standin`, the release, its image and the packs are the test's own; with `release` the image is the
# real one, and the working tree's files take the place of the ones attached to that release.
shim() {
    local mode=$1 image=$2
    mkdir -p "$bp/shim"
    : > "$bp/shim/asked"
    make_release "$release" "$image"
    if [ "$mode" = standin ]; then
        make_release "$pre_release" "$image"
        packs "$image"
    fi
    cat > "$bp/shim/curl" <<EOF
#!/bin/bash
real=$(command -v curl)
url='' out='' head='' previous=''
for argument in "\$@"; do
    case \$previous in -o) out=\$argument ;; esac
    case \$argument in
        https://*) url=\$argument ;;
        --*) ;;
        -*I*) head=1 ;;
    esac
    previous=\$argument
done
echo "\$url" >> '$bp/shim/asked'
case \$url in
    https://github.com/$project/releases/download/*/install.tar.gz)
        tag=\${url%/*}; tag=\${tag##*/}
        exec cp "$bp/releases/\$tag/install.tar.gz" "\$out" ;;
esac
[ '$mode' = standin ] || exec "\$real" "\$@"
case \$url in
    https://huggingface.co/${pack%/*}/resolve/*/*.basalt)
        file='$bp/packs/'\${url##*/}
        if [ -n "\$head" ]; then
            printf 'HTTP/2 200\r\nx-linked-size: %s\r\nx-linked-etag: "%s"\r\n\r\n' \
                "\$(stat -c %s "\$file")" "\$(sha256sum "\$file" | cut -d' ' -f1)"
        else cp "\$file" "\$out"; fi ;;
    https://github.com/*|https://ghcr.io/*|https://huggingface.co/*)
        echo "the test's curl: $mode mode answers no \$url" >&2; exit 22 ;;
    *) exec "\$real" "\$@" ;;
esac
EOF
    chmod +x "$bp/shim/curl"
}
asked() { grep -c -- "$1" "$bp/shim/asked"; }

# The stand-in under the release image's name, so that get.sh finds "the release's image, by digest" here.
standin_image() {
    local digest
    podman image exists localhost/basalt-standin:test || podman load -q -i "$bp/standin.tar" > /dev/null \
        || { fail "podman load of the stand-in image"; return 1; }
    podman tag localhost/basalt-standin:test "ghcr.io/${project%/*}/basalt:standin"
    digest=$(podman image inspect "ghcr.io/${project%/*}/basalt:standin" --format '{{.Digest}}')
    image=ghcr.io/${project%/*}/basalt@$digest
    podman image exists "$image" || { fail "the stand-in does not resolve as $image"; return 1; }
}

refused_phase() {                                   # refused_phase WORDS WHAT: get.sh stops and its output has WORDS
    local words=$1 what=$2 status
    standin_image || return
    shim standin "$image"
    get_sh --model "$pack" > "$bp/refused.log" 2>&1
    status=$?
    if [ "$status" -ne 0 ] && grep -q "$words" "$bp/refused.log"; then
        ok "$what, get.sh stops and says so"
    else
        show "$bp/refused.log"
        fail "$what: exit status $status, and no word of '$words'"
    fi
    if [ ! -e "$HOME/.config/containers/systemd/basalt.container" ] && [ ! -e "$HOME/.local/share/basalt" ]; then
        ok "and has installed nothing and downloaded no model"
    else
        fail "and yet there is a unit or a model folder"
    fi
}

# An installation is made of its release's files and of nothing else: the repository's own get.sh installs nothing, a
# release takes no other release's files, and what it leaves behind stays with the release's image and documents.
release_phase() {                                   # release_phase LOG
    local log=$1.release status unit=$HOME/.config/containers/systemd/basalt.container
    local kept=$HOME/.local/share/basalt-podman/$release before after
    before=$(cat "$unit" "$kept/install.sh" "$kept"/quadlet/* | sha256sum)

    PATH=$bp/shim:$PATH bash -s -- --no-start < "$bp/src/get.sh" > "$log" 2>&1
    status=$?
    if [ "$status" -ne 0 ] && grep -q "https://github.com/$project/releases/latest/download/get.sh" "$log"; then
        ok "the repository's own get.sh installs nothing, and names the newest release's"
    else
        show "$log"
        fail "the repository's own get.sh: exit status $status"
    fi
    get_sh --release "$release" > "$log" 2>&1
    status=$?
    if [ "$status" -ne 0 ] && grep -q 'every release has a get.sh of its own' "$log"; then
        ok "get.sh installs no other release than its own, and says how to get another"
    else
        show "$log"
        fail "get.sh --release: exit status $status"
    fi
    # Another release's install.tar.gz in the place of its own: the same files, for another image's tag.
    mv "$bp/releases/$release/install.tar.gz" "$bp/releases/own.tar.gz"
    cp "$bp/releases/$pre_release/install.tar.gz" "$bp/releases/$release/"
    get_sh --no-start > "$log" 2>&1
    status=$?
    mv "$bp/releases/own.tar.gz" "$bp/releases/$release/install.tar.gz"
    after=$(cat "$unit" "$kept/install.sh" "$kept"/quadlet/* | sha256sum)
    if [ "$status" -ne 0 ] && grep -q 'is not the one this get.sh was released with' "$log" && [ "$after" = "$before" ]; then
        ok "an install.tar.gz that is not its release's is refused, and nothing is changed"
    else
        show "$log"
        fail "a foreign install.tar.gz: exit status $status, unit and scripts $after (were $before)"
    fi
    # The install.sh it keeps, run by hand for another option: it stays with the release's image, without --image.
    before=$(cat "$unit")
    "$kept/install.sh" --publish 127.0.0.1:8081 > "$log" 2>&1
    status=$?
    after=$(cat "$unit")
    if [ "$status" -eq 0 ] && [ "$after" != "$before" ] && [ "$after" = "${before//0.0.0.0:8080/127.0.0.1:8081}" ]; then
        ok "the kept install.sh changes one option, and stays with the release's image"
    else
        show "$log"
        fail "the kept install.sh: exit status $status, and in the unit: $(diff <(echo "$before") <(echo "$after"))"
    fi
    "$kept/install.sh" --publish 0.0.0.0:8080 > "$log" 2>&1
    is "and changes it back (the unit as it was)" "$(sha256sum < "$unit")" "$(sha256sum <<< "$before")"
    is "it names the documents of its release" \
        "$(grep -c "^hosts_doc=https://github.com/$project/blob/$release/HOSTS.md\$" "$kept/install.sh")" 1
}

install_phase() {
    local log=$bp/get.log status key before started took report complaints control container answer other config warned

    standin_image || return
    shim standin "$image"
    get_sh --model "$pack" > "$log" 2>&1
    status=$?
    show "$log"
    is "get.sh installs and starts the service (exit status)" "$status" 0
    [ "$status" -eq 0 ] || return
    is "of GitHub it asked for its release's install.tar.gz and nothing else" \
        "$(grep -v huggingface.co "$bp/shim/asked")" "https://github.com/$project/releases/download/$release/install.tar.gz"
    is "of Hugging Face it asked for the pack and nothing else" "$(asked "/${pack##*/}\$") $(asked huggingface.co)" "2 2"
    is "the downloaded pack is the one offered" "$(sha256sum < "$HOME/.local/share/basalt/${pack##*/}")" "$(sha256sum < "$bp/packs/${pack##*/}")"
    holds "get.sh wrote a basalt_config.json for it" \
        grep -q '"model": "Tiny-Standin.basalt", "alias": "tiny"' "$HOME/.local/share/basalt/basalt_config.json"
    holds "with image input on: the pack has an image encoder" \
        grep -q '"vision": "dynamic"' "$HOME/.local/share/basalt/basalt_config.json"

    is "the image has the release's tag" "$(podman image inspect "${image%@*}:$release" --format '{{.Id}}' 2>&1)" \
        "$(podman image inspect "$image" --format '{{.Id}}')"
    holds "and the unit's note names it by that" grep -q "^# image: $image = .*${image%@*}:$release" "$HOME/.config/containers/systemd/basalt.container"
    is "the user service is active" "$(systemctl --user is-active basalt.service)" active
    is "the start returned with the model loaded (/health on 127.0.0.1:8080)" "$(health | field loaded)" true
    report=$(health | field standin)
    echo "      | $report"
    is "the server runs as the installing user" "$(field uid <<< "$report")" "$(id -u)"
    is "the model folder is read-only in the container" "$(field models_writable <<< "$report")" false
    is "the cache folder is writable in the container" "$(field cache_writable <<< "$report")" true
    is "what it writes there is the user's own on the host" "$(stat -c %U "$HOME/.cache/basalt/standin-started" 2>&1)" "$(id -un)"
    is "the API key file is readable in the container" "$(field api_key <<< "$report")" true
    is "podman hands it the nvidia.com/gpu=all device (the variable)" "$(field device.env <<< "$report")" '"1"'
    is "podman hands it the nvidia.com/gpu=all device (the node)" "$(field device.node <<< "$report")" true
    case $(field device.open <<< "$report") in
        '"ENXIO"'|'"ENODEV"') ok "the container may open the device node (the kernel answers: no driver behind it)" ;;
        *) fail "the container may not open the device node: $(field device.open <<< "$report")" ;;
    esac
    is "no route out of the container to the guest's gateway" "$(field reaches.gateway <<< "$report")" false
    is "no route out of the container to the internet" "$(field reaches.internet <<< "$report")" false
    control=$(podman run --rm --entrypoint /opt/basalt/.venv/bin/python "$image" -I -c '
import socket
socket.create_connection(("192.168.122.1", 53), timeout=5).close()
print("reached")' 2>&1 | tail -1)
    is "while a container on podman's default network does reach the gateway (the control)" "$control" reached
    is "the container has the guest's time zone" "$(field tz <<< "$report")" "\"$(date +%Z)\""
    case $(health | field peer) in
        '"127.'*|'"::1"'|'') fail "the server sees a request to the published port as a local one: $(health | field peer)" ;;
        *) ok "the server sees a request to the published port as a remote one ($(health | field peer))" ;;
    esac

    key=$(head -1 "$HOME/.config/basalt/api-key" 2> /dev/null)
    is "the API refuses a request without the key" "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/v1/models)" 401
    is "the API takes the key get.sh made" "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $key" http://127.0.0.1:8080/v1/models)" 200

    is "linger is on: the service starts at boot, not at login" "$(loginctl show-user "$(id -un)" -p Linger --value 2>&1)" yes
    # (Not `systemd-analyze --user verify`: on systemd 252 it takes the user manager's private socket away, and podman
    # then cannot make a container's health check timer until the user's systemd is started again.)
    complaints=$(journalctl --user -b --no-pager 2> /dev/null | grep -i basalt | grep -iE "$unit_complaints" || true)
    if [ -z "$complaints" ]; then ok "the user's journal has no complaint about a line of the units"; else fail "about the units: $complaints"; fi

    # Killed, it comes back by itself.
    before=$(restarts)
    systemctl --user kill -s KILL basalt.service
    if wait_restart "$before" 90 && wait_loaded 90; then
        ok "killed, systemd restarts it and it loads again"
    else
        fail "killed, it is not back: $(systemctl --user is-active basalt.service), $(restarts) restarts (before: $before)"
    fi
    # The health check that runs from now on: podman has a timer for it in the user's systemd, it passes while the
    # server answers, and it fails once the server hangs. (What follows a failure is not waited for here: the unit
    # counts none during its HealthStartPeriod, the first 10 minutes after a start.)
    container=$(podman inspect basalt --format '{{.Id}}' 2> /dev/null)
    if systemctl --user list-timers --all --no-legend 2> /dev/null | grep -q "$container"; then
        ok "podman's health check of the container has its timer in the user's systemd"
    else
        fail "no timer for the container's health check in the user's systemd"
    fi
    podman healthcheck run basalt > /dev/null 2>&1
    is "the health check passes while the server answers (exit status)" "$?" 0
    curl -s --max-time 5 -o /dev/null http://127.0.0.1:8080/standin/hang
    podman healthcheck run basalt > /dev/null 2>&1
    is "and fails once the server hangs (exit status)" "$?" 1

    # A second run of the same command starts the service anew (that is how a newer release comes in), and changes
    # nothing it should keep. The hung server of just now has to be gone with it. This run has two things more to
    # cope with: the key file is now readable by its owner alone, and the host name it is given is "*", any name,
    # which must reach the server as it is (this folder has files that a careless loop would put in its place).
    chmod 0400 "$HOME/.config/basalt/api-key"
    before=$(cat "$HOME/.config/basalt/api-key" "$HOME/.local/share/basalt/basalt_config.json" | sha256sum)
    get_sh --allowed-host '*' > "$log.2" 2>&1
    status=$?
    [ "$status" -eq 0 ] || show "$log.2"
    is "get.sh a second time (exit status)" "$status" 0
    if [ "$(podman inspect basalt --format '{{.Id}}' 2> /dev/null)" != "$container" ]; then
        ok "the second run has started the service anew (another container)"
    else
        fail "the second run has left the old container running"
    fi
    is "it keeps the API key and the config" "$(cat "$HOME/.config/basalt/api-key" "$HOME/.local/share/basalt/basalt_config.json" | sha256sum)" "$before"
    answer=$(curl -sS --max-time 5 http://127.0.0.1:8080/health 2>&1)
    if [ "$(field loaded <<< "$answer")" = true ]; then
        ok "the service is loaded after the second run"
    else
        started=$SECONDS
        wait_loaded 60
        fail "the second run returned before the API answered as loaded: '${answer:0:120}'; loaded $((SECONDS - started)) s later: $(health | field loaded)"
    fi
    is "the host name \"*\" reaches the server as it is" "$(health | field standin.allowed_hosts)" '["*"]'
    is "the API takes the key from a file that only its owner may read" \
        "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $key" http://127.0.0.1:8080/v1/models)" 200
    release_phase "$log"
    # A pack without an image encoder gets a config without image input: the server would not start with it. So does a
    # file Basalt cannot read, and there get.sh warns that it could not tell. Each goes into a model folder of its own;
    # the service keeps running meanwhile, and the last call puts its own model folder back into the units.
    for other in "$text_pack" "$odd_pack"; do
        config=$HOME/other-models/${other##*/}/basalt_config.json
        get_sh --no-start --model-dir "${config%/*}" --model "$other" > "$log.other" 2>&1
        status=$?
        if [ "$status" -eq 0 ] && grep -q "\"model\": \"${other##*/}\"" "$config" && ! grep -q '"vision":' "$config"; then
            ok "${other##*/}, which reads no images: installed without image input"
        else
            show "$log.other"
            fail "${other##*/}, which reads no images: exit status $status, config: $(grep -A1 '"model":' "$config" 2>&1)"
        fi
        warned=$(grep -c 'WARNING: Basalt does not say whether' "$log.other")
        is "warnings that get.sh cannot tell (${other##*/})" "$warned" "$([ "$other" = "$odd_pack" ] && echo 1 || echo 0)"
    done
    # A pre-release has a get.sh of its own, which installs that one and says that it is not attested.
    get_sh_of "$pre_release" --no-start > "$log.other" 2>&1
    status=$?
    if [ "$status" -eq 0 ] && grep -q "$pre_release is a pre-release.*NOT attested" "$log.other" \
        && [ -x "$HOME/.local/share/basalt-podman/$pre_release/install.sh" ] && podman image exists "${image%@*}:$pre_release"; then
        ok "the get.sh of a pre-release installs that one, tags its image, and warns that it is not attested"
    else
        show "$log.other"
        fail "the get.sh of a pre-release: exit status $status"
    fi
    get_sh --no-start --model-dir "$HOME/.local/share/basalt" > "$log.other" 2>&1
    is "get.sh goes back to the first model folder (exit status)" "$?" 0
    # Where SELinux is on, podman labels the model folder with all that is in it: the home folder is refused, and
    # before anything is labelled.
    if [ -e /sys/fs/selinux/enforce ]; then
        before=$(stat -c %C "$HOME")
        get_sh --model-dir "$HOME" > "$log.3" 2>&1
        status=$?
        if [ "$status" -ne 0 ] && grep -q 'is your home folder' "$log.3" && [ "$(stat -c %C "$HOME")" = "$before" ]; then
            ok "the home folder as the model folder is refused, and keeps its label"
        else
            show "$log.3"
            fail "the home folder as the model folder: exit status $status, label $(stat -c %C "$HOME") (was $before)"
        fi
    fi

    # A stop gets the time the server needs (the stand-in takes 15 s; podman's default would kill it after 10).
    started=$SECONDS
    systemctl --user stop basalt.service
    is "systemctl --user stop (exit status)" "$?" 0
    if [ -f "$HOME/.cache/basalt/standin-stopped" ]; then
        ok "the server got the time to stop in order ($((SECONDS - started)) s)"
    else
        fail "the server was killed before it had stopped ($((SECONDS - started)) s; result $(systemctl --user show basalt.service -p Result --value))"
    fi
    # And a start waits for the model (the stand-in takes 10 s to "load" it).
    started=$SECONDS
    systemctl --user start basalt.service
    status=$?
    took=$((SECONDS - started))
    is "it starts again (exit status)" "$status" 0
    if [ "$took" -ge 8 ] && [ "$(health | field loaded)" = true ]; then
        ok "the start waited for the model to be loaded ($took s)"
    else
        fail "the start did not wait for the model: back after $took s, loaded: $(health | field loaded)"
    fi
}

selinux_mode() {                                    # from the kernel: not every distribution installs getenforce
    case $(cat /sys/fs/selinux/enforce 2> /dev/null) in 1) echo enforcing ;; 0) echo permissive ;; *) echo "not here" ;; esac
}
# What SELinux refused since the guest was made, where the family has it on. Any refusal of a container's process
# fails the test; others (the distribution's own) are shown.
selinux_checks() {
    local denials ours
    case $family in
        rhel|fedora|opensuse) is "SELinux is enforcing in this guest" "$(selinux_mode)" enforcing ;;
        *) note "SELinux: $(selinux_mode)"; return ;;
    esac
    # Where the refusals are written down: auditd's log, else the kernel's own log. Without either, "nothing refused"
    # would say nothing.
    if sudo test -s /var/log/audit/audit.log; then
        ok "SELinux's refusals are recorded here (auditd's log)"
    elif ! grep -qw 'audit=0' /proc/cmdline && sudo journalctl -b -k --no-pager 2> /dev/null | grep -q 'audit'; then
        ok "SELinux's refusals are recorded here (the kernel's log)"
    else
        fail "this guest records no SELinux refusals: nothing can be said about them"
    fi
    denials=$( { sudo cat /var/log/audit/audit.log 2> /dev/null; sudo journalctl -b -k --no-pager 2> /dev/null; } | grep 'avc:  denied' || true)
    ours=$(grep -E 'container_t|container_init_t|comm="(podman|conmon|crun|runc|python[0-9.]*|basalt[^"]*|netavark|aardvark-dns|pasta|rootlessport)"' <<< "$denials" || true)
    # The stand-in's device node has no driver behind it, so opening it has the kernel look for one: a request to
    # load a module, which a container is refused. With the real driver loaded there is no such request.
    ours=$(grep -v 'module_request' <<< "$ours" || true)
    if [ -z "$ours" ]; then
        ok "SELinux has refused the service nothing"
    else
        # shellcheck disable=SC2001  # one substitution a line, of many lines
        fail "SELinux refusals: $(sed 's/^.*avc:  denied/denied/' <<< "$ours" | sort | uniq -c | head -8)"
    fi
    [ -z "$denials" ] || note "all SELinux refusals in this guest: $(wc -l <<< "$denials")"
}

# After a reboot, as bpadmin, and without anything done as bpuser (even `systemctl --user -M bpuser@` logs that user
# in, and with it starts the user's services): its user lingers, the user's own systemd runs, and the API answers.
service_up_without_login() {                        # service_up_without_login SECONDS
    local sessions=0 id complaints
    # A lingering user has a session of the class "manager", its systemd: that is no login.
    for id in $(loginctl list-sessions --no-legend 2> /dev/null | awk '$3 == "bpuser" { print $1 }'); do
        case $(loginctl show-session "$id" -p Class --value 2> /dev/null) in
            manager*|background*) ;;
            *) sessions=$((sessions + 1)) ;;
        esac
    done
    is "after the reboot bpuser has no login session" "$sessions" 0
    is "its user lingers" "$(loginctl show-user bpuser -p Linger --value 2>&1)" yes
    if wait_loaded "$1"; then
        ok "the API answers as loaded, without a login of the service's user"
    else
        fail "the API does not answer as loaded within $1 s of the reboot (the user's systemd: $(systemctl is-active "user@$(id -u bpuser).service" 2>&1))"
    fi
    complaints=$(sudo journalctl -b --no-pager 2> /dev/null | grep -i basalt | grep -iE "$unit_complaints" || true)
    if [ -z "$complaints" ]; then ok "the journal of this boot has no complaint about a line of the units"; else fail "about the units: $complaints"; fi
}

boot_phase() {
    service_up_without_login 300
    selinux_checks
}

again_phase() {
    holds "it still answers as loaded once its user logs in" wait_loaded 30
    is "the service counts no restart since the boot" "$(restarts)" 0
    versions
}

versions() {
    # shellcheck disable=SC1091  # the guest's own file
    note "guest: $(. /etc/os-release; echo "$PRETTY_NAME"), kernel $(uname -r), $(podman --version), $(systemctl --version | head -1), SELinux $(selinux_mode)"
}

# One question to the model, through the API as a client asks it. Prints the answer's text.
ask() {
    local key model
    key=$(head -1 /home/bpuser/.config/basalt/api-key 2> /dev/null || sudo head -1 /home/bpuser/.config/basalt/api-key)
    model=$(curl -s --max-time 20 -H "Authorization: Bearer $key" http://127.0.0.1:8080/v1/models | field data.0.id | tr -d '"')
    curl -s --max-time 300 -H "Authorization: Bearer $key" -H 'Content-Type: application/json' \
        -d "{\"model\": \"$model\", \"max_tokens\": 2048, \"messages\": [{\"role\": \"user\", \"content\": \"What is 17 times 23? Answer with the number only.\"}]}" \
        http://127.0.0.1:8080/v1/chat/completions | field choices.0.message.content
}
model_answers() {
    local answer
    answer=$(ask)
    case $answer in
        *391*) ok "the model answers through the API: $answer" ;;
        *) fail "the model's answer to 17 times 23: '$answer'" ;;
    esac
}

gpu_phase() {
    local log=$bp/get.log status image
    release=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$project/releases/latest")
    release=${release##*/}
    image=$(curl -fsSL "https://github.com/$project/releases/download/$release/image.txt")
    note "the newest release's image, and the working tree's files for it: $release, $image"
    shim release "$image"
    get_sh --model-dir /srv/basalt > "$log" 2>&1
    status=$?
    show "$log"
    is "get.sh installs and starts the service (exit status)" "$status" 0
    [ "$status" -eq 0 ] || return
    is "the image, pulled by digest, has the release's tag and no other name" \
        "$(podman images --format '{{.Repository}}:{{.Tag}}' --filter "id=$(podman image inspect "$image" --format '{{.Id}}')")" "${image%@*}:$release"
    is "the user service is active" "$(systemctl --user is-active basalt.service)" active
    is "the start returned with the model loaded" "$(health | field loaded)" true
    model_answers
    note "on the card: $(nvidia-smi --query-compute-apps=process_name,used_memory --format=csv,noheader 2>&1 | head -2 | tr '\n' ';')"
    is "linger is on" "$(loginctl show-user "$(id -un)" -p Linger --value 2>&1)" yes
    versions
}

gpu_boot_phase() {
    service_up_without_login 900                    # the model is 34 GB: the start waits for all of it
    model_answers
    selinux_checks
    note "driver: $(nvidia-smi --query-gpu=name,driver_version --format=csv,noheader 2>&1)"
}

case $phase in
    refused-selinux) refused_phase 'setsebool -P container_use_devices on' "while SELinux keeps containers from devices" ;;
    refused) refused_phase 'CDI specification is' "without a CDI specification" ;;
    install) install_phase ;;
    boot) boot_phase ;;
    again) again_phase ;;
    gpu) gpu_phase ;;
    gpu-boot) gpu_boot_phase ;;
    *) echo "guest.sh: no phase '$phase'" >&2; exit 64 ;;
esac
exit "$failed"
