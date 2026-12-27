#!/bin/bash
# test/gpu.sh NAME [--keep]: the whole thing in a guest of the release NAME that has this host's GPU: the release's
# image, Basalt, a model. The guest is bp-NAME-gpu. One card, one guest: one release at a time.
#
# libvirt takes the card from the host's driver for as long as the guest runs, so nothing on the host may use it:
# stop the host's own Basalt first (systemctl --user stop basalt). This script refuses while something computes on
# the card, and gives the card back by shutting the guest down in order.
#
# The card can come back under another name: while a program of the host (a display manager, for one) still holds
# the device node it had, /dev/dri/card1 say, the driver registers the card as card2. The host's CDI specification
# then names a node that is gone, and podman refuses the device until root has written the specification again
# (sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml, or the toolkit's nvidia-cdi-refresh service, or a
# reboot). This script says so at its end when it sees that.
#
#   BASALT_TEST_GPU      the card's PCI functions, all of its IOMMU group: e.g. "02:00.0 02:00.1"
#   BASALT_TEST_DRIVER   NVIDIA's installer, the .run file, for the guest (https://www.nvidia.com/en-us/drivers/unix/)
#   the volume bp-model.img in the pool: an ext4 file system with a model folder in it (a basalt_config.json and the
#   pack it names). From a model folder that is here:
#       truncate -s 36G model.img && /usr/sbin/mkfs.ext4 -m 0 -d ~/.local/share/basalt model.img
#       virsh -c qemu:///system vol-create-as default bp-model.img 36G --format raw
#       virsh -c qemu:///system vol-upload --pool default --sparse bp-model.img model.img
#   The guest gets a copy-on-write layer over it, so one upload serves every release.
#
# In the guest: bpadmin runs HOSTS.md's podman recipe, then test/gpu-guest.sh (the NVIDIA driver, the NVIDIA Container
# Toolkit and the CDI specification, by best effort: these are not HOSTS.md's to give), and mounts the model folder
# at /srv/basalt; bpuser runs get.sh, made here from the working tree for the newest release's image, which it pulls,
# and the model has to answer a question;
# the guest is rebooted, and the model has to answer again before its user has logged in.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(dirname "$here")
cache=${BASALT_TEST_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/basalt-podman-test}
uri=${BASALT_TEST_LIBVIRT:-qemu:///system}
pool=${BASALT_TEST_POOL:-default}
die() { echo "gpu.sh: $*" >&2; exit 1; }
vm() { "$here/vm.sh" "$@"; }
# shellcheck source=test/lib.sh
. "$here/lib.sh"

release=${1:?a release of test/matrix.tsv}
keep=''; [ "${2:-}" != --keep ] || keep=1
name=$release-gpu
family=$(family_of "$name") || die "no release '$release' in test/matrix.tsv"
driver=${BASALT_TEST_DRIVER:?NVIDIA\'s installer, the .run file}
[ -f "$driver" ] || die "no file $driver"
[ -n "${BASALT_TEST_GPU:-}" ] || die "BASALT_TEST_GPU: the card's PCI functions, e.g. '02:00.0 02:00.1'"
virsh -c "$uri" vol-info --pool "$pool" bp-model.img > /dev/null 2>&1 || die "no volume bp-model.img in the pool (see the head of this file)"
busy=$(nvidia-smi --query-compute-apps=pid,process_name --format=csv,noheader 2> /dev/null || true)
[ -z "$busy" ] || die "the card is in use on this host ($busy): stop that first"
# A card that drives a display of this host would take the desktop with it.
case $(nvidia-smi --query-gpu=display_active --format=csv,noheader 2> /dev/null) in
    *Enabled*) die "the card drives a display of this host: it cannot go to a guest" ;;
esac

give_back() {                                       # shut the guest down in order: libvirt hands the card back then
    local tries=0
    virsh -c "$uri" shutdown "bp-$name" > /dev/null 2>&1 || return 0
    until [ "$(virsh -c "$uri" domstate "bp-$name" 2> /dev/null)" = "shut off" ]; do
        tries=$((tries + 1))
        [ "$tries" -lt 60 ] || { echo "note  the guest does not shut down: switching it off"; break; }
        sleep 5
    done
}

run() {
    local failed=0
    echo "=== $name ($family), with the card ==="
    vm down "$name"
    vm fetch "$release" || { echo "FAIL  no cloud image"; return 1; }
    virsh -c "$uri" vol-create-as "$pool" "bp-$name-model.qcow2" 36G --format qcow2 \
        --backing-vol bp-model.img --backing-vol-format raw > /dev/null || { echo "FAIL  no layer over bp-model.img"; return 1; }
    vm up "$name" --gpu --memory 32768 --cpus 12 --disk "bp-$name-model.qcow2" || { echo "FAIL  the guest does not come up"; return 1; }

    run_recipe "$name" "$family" || failed=1
    echo "--- the NVIDIA driver and the Container Toolkit, as bpadmin (test/gpu-guest.sh)"
    vm scp "$name" bpadmin "$here/gpu-guest.sh" "$driver" ./
    vm ssh "$name" bpadmin 'sudo bash gpu-guest.sh prepare' 2>&1 | tail -4 | sed 's/^/      | /'
    reboot_guest "$name"
    if ! vm ssh "$name" bpadmin "sudo bash gpu-guest.sh driver '$(basename "$driver")'" > "$cache/logs/$name-driver.log" 2>&1; then
        tail -30 "$cache/logs/$name-driver.log" | sed 's/^/      | /'
        echo "FAIL  the NVIDIA driver or the Container Toolkit does not install in this guest (not basalt-podman's doing)"
        return 1
    fi
    tail -6 "$cache/logs/$name-driver.log" | sed 's/^/      | /'
    # The model folder: the second disk, at /srv/basalt, bpuser's own as a folder in a home would be. Not checked at
    # boot (the last 0): an older distribution's fsck does not know every feature of a file system made on this host.
    vm ssh "$name" bpadmin 'sudo mkdir -p /srv/basalt &&
        echo "LABEL=bpmodel /srv/basalt ext4 defaults,nofail 0 0" | sudo tee -a /etc/fstab > /dev/null &&
        sudo systemctl daemon-reload && sudo mount /srv/basalt && sudo chown -R bpuser: /srv/basalt && ls -l /srv/basalt' \
        | sed 's/^/      | /' || { echo "FAIL  the model disk does not mount"; return 1; }

    case $family in                                 # HOSTS.md's step where SELinux is on
        rhel|fedora|opensuse) recipe selinux | vm ssh "$name" bpadmin 'bash -e -s' || { echo "FAIL  HOSTS.md's SELinux step"; failed=1; } ;;
    esac
    copy_tree "$name"
    echo "--- the installation, as bpuser"
    vm ssh "$name" bpuser '/usr/local/bin/bp-guest gpu' || failed=1
    echo "--- the reboot"
    reboot_guest "$name"
    vm ssh "$name" bpadmin "/usr/local/bin/bp-guest gpu-boot $family" || failed=1
    return "$failed"
}

mkdir -p "$cache/logs"
# Interrupted, the guest must not keep the card.
trap 'echo "gpu.sh: interrupted: shutting the guest down"; give_back; exit 130' INT TERM
run 2>&1 | tee "$cache/logs/$name.log"
status=${PIPESTATUS[0]}
if [ -z "$keep" ]; then
    give_back
    vm down "$name"
    sleep 5
    echo "the host's card again: $(nvidia-smi --query-gpu=name,driver_version --format=csv,noheader 2>&1 | head -1)"
    stale=$(cat /etc/cdi/*.yaml /var/run/cdi/*.yaml 2> /dev/null | sed -n 's|^ *- path: \(/dev/[^ ]*\)$|\1|p' | sort -u \
            | while read -r node; do [ -e "$node" ] || printf '%s ' "$node"; done)
    [ -z "$stale" ] || echo "note  the host's CDI specification names device nodes that are gone ($stale): the card came back" \
                            "under another name. Before a container of the host uses the GPU: sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml"
fi
printf '%s: %s ok, %s FAIL\n' "$name" "$(grep -c '^ok ' "$cache/logs/$name.log")" "$(grep -c '^FAIL' "$cache/logs/$name.log")"
exit "$status"
