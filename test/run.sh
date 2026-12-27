#!/bin/bash
# test/run.sh NAME... | all [--keep]: install Basalt's service in a fresh guest of each named release (test/matrix.tsv)
# and check that it is what the unit says it is. The guests have no GPU: the service is installed against a stand-in
# (below), so this tests podman, systemd and the installers on each distribution, and not Basalt or the NVIDIA driver
# (test/gpu.sh does that, with the card).
#
# In each guest, which test/vm.sh makes from the release's cloud image and takes away again (--keep leaves it):
#   1. bpadmin runs the recipe HOSTS.md gives for the release's family, as it is written there (the block after
#      `<!-- recipe: FAMILY -->`); a family without one there has its own in test/recipes/FAMILY.sh;
#   2. bpuser, who has no sudo, runs a release's get.sh as a user would (test/guest.sh says how the working tree
#      becomes a release, with the stand-in image, without one on GitHub): it has to stop, the GPU not being set up;
#   3. bpadmin writes the stand-in for the GPU setup: a CDI specification that names nvidia.com/gpu=all as the NVIDIA
#      Container Toolkit's does, and hands the container a variable and a device node in place of the card;
#   4. bpuser runs get.sh again, and the checks of test/guest.sh on the installed service follow;
#   5. the guest is rebooted, and the service has to be up again before its user has logged in.
#
# The stand-in image is the image named by BASALT_TEST_BASE (default localhost/basalt:latest, what ./build.sh
# makes) with test/standin/standin.py in place of the `basalt` program: the same user, HOME, Python and health check.
#
# The log of each release goes to the cache (BASALT_TEST_CACHE, default ~/.cache/basalt-podman-test) as logs/NAME.log.
# Exit status: 0 when every check of every release passed.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(dirname "$here")
cache=${BASALT_TEST_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/basalt-podman-test}
base=${BASALT_TEST_BASE:-localhost/basalt:latest}
die() { echo "run.sh: $*" >&2; exit 1; }
vm() { "$here/vm.sh" "$@"; }
# shellcheck source=test/lib.sh
. "$here/lib.sh"

keep='' releases=()
for argument in "$@"; do
    case $argument in
        --keep) keep=1 ;;
        all) mapfile -t releases < <(grep -v '^#' "$here/matrix.tsv" | cut -f1) ;;
        -*) die "unknown option $argument" ;;
        *) releases+=("$argument") ;;
    esac
done
[ ${#releases[@]} -gt 0 ] || die "name a release of test/matrix.tsv, or all"

# The stand-in image, saved once for all guests; made again when its base or the stub has changed.
standin() {
    local id
    podman image exists "$base" || die "no image $base to make the stand-in from (./build.sh, or BASALT_TEST_BASE)"
    podman build -q -t localhost/basalt-standin:test --build-arg "BASE=$base" -f "$here/standin/Containerfile" "$here/standin" > /dev/null \
        || die "cannot build the stand-in image"
    id=$(podman image inspect localhost/basalt-standin:test --format '{{.Id}}')
    if [ ! -f "$cache/standin.tar" ] || [ "$(cat "$cache/standin.id" 2> /dev/null)" != "$id" ]; then
        rm -f "$cache/standin.tar"
        podman save -q -o "$cache/standin.tar" localhost/basalt-standin:test || die "cannot save the stand-in image"
        echo "$id" > "$cache/standin.id"
    fi
}

run_one() {
    local name=$1 family failed=0
    family=$(family_of "$name") || { echo "FAIL  no release '$name' in test/matrix.tsv"; return 1; }

    echo "=== $name ($family) ==="
    vm down "$name"
    current=$name                                   # not local: the trap below takes the guest away on an interrupt
    if ! { vm fetch "$name" && vm up "$name"; }; then
        echo "FAIL  the guest does not come up"
        [ -n "$keep" ] || vm down "$name"
        return 1
    fi
    run_recipe "$name" "$family" || failed=1
    # A time zone that is not UTC, which every image has anyway: the container has to take the guest's.
    vm ssh "$name" bpadmin 'sudo timedatectl set-timezone Europe/Berlin'
    copy_tree "$name"
    vm scp "$name" bpuser "$cache/standin.tar" bp/

    # Where SELinux is on, containers may use no device until root says so: get.sh has to stop on that first, and
    # bpadmin then does what HOSTS.md gives for it.
    case $family in
        rhel|fedora|opensuse)
            echo "--- before SELinux lets containers use devices, as bpuser"
            vm ssh "$name" bpuser '/usr/local/bin/bp-guest refused-selinux' || failed=1
            recipe selinux | vm ssh "$name" bpadmin 'bash -e -s' || { echo "FAIL  HOSTS.md's SELinux step"; failed=1; } ;;
    esac

    echo "--- before the GPU is set up, as bpuser"
    vm ssh "$name" bpuser '/usr/local/bin/bp-guest refused' || failed=1

    # The stand-in for the GPU setup: the node the NVIDIA driver has as /dev/nvidiactl, made by hand (and again at
    # every boot), with no driver behind it, and a CDI specification that names it as the NVIDIA Container Toolkit's
    # does. On a host with SELinux the node gets the label the real one has.
    vm ssh "$name" bpadmin 'sudo tee /etc/tmpfiles.d/bp-standin.conf > /dev/null &&
                            sudo systemd-tmpfiles --create /etc/tmpfiles.d/bp-standin.conf &&
                            ls -lZ /dev/nvidiactl' <<< 'c /dev/nvidiactl 0666 root root - 195:255' | sed 's/^/      | /'
    vm ssh "$name" bpadmin 'sudo mkdir -p /etc/cdi && sudo tee /etc/cdi/nvidia.yaml > /dev/null' <<'SPEC'
# The stand-in for the NVIDIA Container Toolkit's specification (test/run.sh): the same device name, no card.
cdiVersion: "0.5.0"
kind: nvidia.com/gpu
devices:
  - name: all
    containerEdits:
      env:
        - BASALT_STANDIN_GPU=1
      deviceNodes:
        - path: /dev/nvidiactl
SPEC

    echo "--- the installation, as bpuser"
    vm ssh "$name" bpuser '/usr/local/bin/bp-guest install' || failed=1

    echo "--- the reboot"
    reboot_guest "$name"
    vm ssh "$name" bpadmin "/usr/local/bin/bp-guest boot $family" || failed=1
    if curl -s --max-time 5 "http://$(vm ip "$name"):8080/health" | grep -q '"loaded": true'; then
        echo "note  the API answers from outside the guest (no firewall in the way)"
    else
        echo "note  the API does not answer from outside the guest: its firewall keeps port 8080 closed"
    fi
    vm ssh "$name" bpuser '/usr/local/bin/bp-guest again' || failed=1

    [ -n "$keep" ] || vm down "$name"
    return "$failed"
}

mkdir -p "$cache/logs"
standin
status=0
current=''
trap '[ -z "$current" ] || [ -n "$keep" ] || vm down "$current"; exit 130' INT TERM
for name in "${releases[@]}"; do
    run_one "$name" 2>&1 | tee "$cache/logs/$name.log"
    [ "${PIPESTATUS[0]}" -eq 0 ] || status=1
    printf '%s: %s ok, %s FAIL\n' "$name" "$(grep -c '^ok ' "$cache/logs/$name.log")" "$(grep -c '^FAIL' "$cache/logs/$name.log")"
done
exit "$status"
