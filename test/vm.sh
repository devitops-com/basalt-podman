#!/bin/bash
# test/vm.sh: throwaway test machines, one per supported distribution release (test/matrix.tsv), as libvirt guests of
# this host. test/run.sh installs Basalt's service in them; this script only makes them and takes them away.
#
#   test/vm.sh fetch NAME...|all       download the release's cloud image (kept in the cache) and upload it to the pool
#   test/vm.sh up NAME [options]       make the guest bp-NAME from that image and wait until its ssh answers. NAME is a
#                                      release, or a release with -gpu after it: a second guest of that release
#       --memory MiB   (default 4096)      --cpus N   (default 4)
#       --disk VOLUME  attach a volume of the pool as a second disk (repeatable); bp-NAME-model.qcow2 goes with the
#                      guest when it is taken away
#       --gpu          hand it the host's GPU: the PCI functions in BASALT_TEST_GPU, e.g. "02:00.0 02:00.1". libvirt
#                      takes them from the host's driver while the guest runs, so nothing on the host may use the
#                      card then; every function of the card's IOMMU group has to be named
#   test/vm.sh ssh NAME USER [COMMAND...]   USER is bpadmin (root through sudo, no password) or bpuser (no sudo)
#   test/vm.sh scp NAME USER FILE... DIR    copy files into the guest
#   test/vm.sh ip NAME
#   test/vm.sh list                    the guests and volumes this script made
#   test/vm.sh down NAME...|all        stop the guest, delete it and its volumes (the uploaded cloud image stays)
#   test/vm.sh purge                   down all, and delete the uploaded cloud images too (bp-model.img, which
#                                      test/gpu.sh's own instructions make, stays: virsh vol-delete takes it away)
#
# Everything it makes in libvirt is named bp-*, and it touches nothing else there. It uses libvirt's system
# connection (BASALT_TEST_LIBVIRT, default qemu:///system), which a member of the libvirt group may use: no sudo. The
# pool (BASALT_TEST_POOL, default `default`) holds the disks; the cache (BASALT_TEST_CACHE, default
# ~/.cache/basalt-podman-test) holds the downloaded images and the ssh key made for the guests.
#
# The cloud images come from the distributions' own servers over HTTPS and are not verified beyond that: they are
# what a test guest boots, not something the host runs.
#
# Needs: virsh, virt-install, qemu-img, cloud-localds, curl, jq, ssh, and OVMF's firmware in /usr/share/OVMF.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
die() { echo "vm.sh: $*" >&2; exit 1; }
uri=${BASALT_TEST_LIBVIRT:-qemu:///system}
pool=${BASALT_TEST_POOL:-default}
network=${BASALT_TEST_NET:-default}
cache=${BASALT_TEST_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/basalt-podman-test}
key=$cache/id_ed25519
firmware=/usr/share/OVMF/OVMF_CODE_4M.fd            # without Secure Boot: a guest builds its own NVIDIA modules
firmware_vars=/usr/share/OVMF/OVMF_VARS_4M.fd
# The guests are made and thrown away, so their host keys are not kept or checked: they are on libvirt's own network
# of this host. Nothing of the developer's ssh setup goes to them: no configuration file, no agent, no other key.
ssh_options=(-F /dev/null -i "$key" -o IdentitiesOnly=yes -o IdentityAgent=none -o ForwardAgent=no -o ForwardX11=no
             -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR
             -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=15)

virsh() { command virsh -c "$uri" "$@"; }
names() { grep -v '^#' "$here/matrix.tsv" | cut -f1; }
field() {                                           # field NAME N: column N of NAME's line in the matrix
    local value
    value=$(awk -F'\t' -v name="$1" -v n="$2" '$1 == name { print $n }' "$here/matrix.tsv")
    [ -n "$value" ] || die "no release '$1' in test/matrix.tsv ($(names | tr '\n' ' '))"
    printf '%s\n' "$value"
}
expand() { if [ "${1:-}" = all ]; then names; else printf '%s\n' "$@"; fi; }
release_of() { printf '%s\n' "${1%-gpu}"; }          # the release of a guest: debian13 and debian13-gpu are both debian13's
volume_exists() { virsh vol-info --pool "$pool" "$1" > /dev/null 2>&1; }
guest_exists() { virsh dominfo "bp-$1" > /dev/null 2>&1; }

# A file into the pool as the volume NAME: the pool's folder is root's, so it goes through libvirt.
upload() {
    local file=$1 volume=$2 format=$3 size
    size=$(stat -c %s "$file")
    [ "$format" != qcow2 ] || size=$(qemu-img info --output=json "$file" | jq -r '."virtual-size"')
    virsh vol-create-as "$pool" "$volume" "$size" --format "$format" > /dev/null
    virsh vol-upload --pool "$pool" "$volume" "$file" || { virsh vol-delete --pool "$pool" "$volume" > /dev/null; die "cannot upload $volume"; }
}

fetch() {
    local name=$1 url file tries=0
    url=$(field "$name" 3)
    file=$cache/images/$name.qcow2
    mkdir -p "$cache/images"
    if [ ! -f "$file" ]; then
        echo "vm.sh: downloading $url"
        # A mirror that ends the transfer early is asked again for the rest (-C -), a few times.
        until curl --proto '=https' --tlsv1.2 -fL --retry 3 --retry-delay 2 -sS -C - -o "$file.part" "$url"; do
            tries=$((tries + 1))
            [ "$tries" -lt 20 ] || die "cannot download $url"
            sleep 3
        done
        mv "$file.part" "$file"
    fi
    [ "$(qemu-img info --output=json "$file" | jq -r .format)" = qcow2 ] || die "$file is not a qcow2 image"
    # An image that names a backing file would have the guest read that file of this host.
    [ -z "$(qemu-img info --output=json "$file" | jq -r '."backing-filename" // empty')" ] || die "$file names a backing file: not a cloud image"
    volume_exists "bp-base-$name.qcow2" || { upload "$file" "bp-base-$name.qcow2" qcow2; echo "vm.sh: uploaded bp-base-$name.qcow2"; }
}

address() {
    virsh domifaddr "bp-$1" 2> /dev/null | awk '$3 == "ipv4" { sub("/.*", "", $4); print $4; exit }'
}
guest_ssh() {                                       # guest_ssh NAME USER [COMMAND...]
    local name=$1 user=$2 ip
    shift 2
    ip=$(address "$name")
    [ -n "$ip" ] || die "bp-$name has no address (is it up?)"
    # shellcheck disable=SC2029  # the command is given here and runs there: that is the point
    ssh "${ssh_options[@]}" "$user@$ip" "$@"
}
wait_for_ssh() {                                    # until the guest's cloud-init has made the users and finished
    local name=$1 tries=0 ip
    until ip=$(address "$name") && [ -n "$ip" ] && ssh "${ssh_options[@]}" "bpadmin@$ip" true 2> /dev/null; do
        tries=$((tries + 1))
        [ "$tries" -lt 120 ] || die "bp-$name: no ssh after 10 minutes (virsh -c $uri console bp-$name)"
        sleep 5
    done
    guest_ssh "$name" bpadmin 'sudo cloud-init status --wait > /dev/null 2>&1 || true'
}

up() {
    local name=$1 memory=4096 cpus=4 with_gpu='' disks=() function seed release
    shift
    while [ $# -gt 0 ]; do
        case $1 in
            --memory) memory=$2; shift 2 ;;
            --cpus) cpus=$2; shift 2 ;;
            --disk) disks+=("$2"); shift 2 ;;
            --gpu) with_gpu=1; shift ;;
            *) die "up: unknown option $1" ;;
        esac
    done
    release=$(release_of "$name")
    field "$release" 1 > /dev/null
    ! guest_exists "$name" || die "bp-$name exists already: test/vm.sh down $name"
    volume_exists "bp-base-$release.qcow2" || die "no cloud image for $release in the pool: test/vm.sh fetch $release"
    { [ -f "$firmware" ] && [ -f "$firmware_vars" ]; } || die "needs OVMF's firmware ($firmware)"
    if [ ! -f "$key" ]; then
        mkdir -p "$cache"
        ssh-keygen -q -t ed25519 -N '' -C basalt-podman-test -f "$key"
    fi

    seed=$(mktemp -d)
    # shellcheck disable=SC2064  # the folder as it is named now
    trap "rm -rf '$seed'" EXIT
    # Two users: bpadmin does what the documentation asks root to do; bpuser installs and runs the service, and
    # has no sudo, as the documentation says the service's user needs none.
    cat > "$seed/user-data" <<EOF
#cloud-config
hostname: bp-$name
ssh_pwauth: false
users:
  - name: bpadmin
    gecos: test administrator
    shell: /bin/bash
    lock_passwd: true
    sudo: "ALL=(ALL) NOPASSWD:ALL"
    ssh_authorized_keys: ["$(cat "$key.pub")"]
  - name: bpuser
    gecos: the user of the service
    shell: /bin/bash
    lock_passwd: true
    ssh_authorized_keys: ["$(cat "$key.pub")"]
EOF
    printf 'instance-id: bp-%s-%s\nlocal-hostname: bp-%s\n' "$name" "$(date +%s)" "$name" > "$seed/meta-data"
    cloud-localds "$seed/seed.iso" "$seed/user-data" "$seed/meta-data"

    virsh vol-create-as "$pool" "bp-$name.qcow2" 40G --format qcow2 \
        --backing-vol "bp-base-$release.qcow2" --backing-vol-format qcow2 > /dev/null
    upload "$seed/seed.iso" "bp-$name-seed.iso" raw

    # shellcheck disable=SC2054  # the commas are virt-install's, inside one option's value
    local install=(--connect "$uri" --name "bp-$name" --memory "$memory" --vcpus "$cpus" --cpu host-passthrough
                   --machine q35 --osinfo detect=on,require=off --import --noautoconsole
                   --boot "loader=$firmware,loader.readonly=yes,loader.type=pflash,nvram.template=$firmware_vars"
                   --disk "vol=$pool/bp-$name.qcow2,bus=virtio"
                   --disk "vol=$pool/bp-$name-seed.iso,device=cdrom,bus=sata"
                   --network "network=$network,model=virtio"
                   --graphics none --console pty,target.type=serial --rng /dev/urandom)
    local disk
    for disk in "${disks[@]}"; do
        volume_exists "$disk" || die "no volume $disk in the pool $pool"
        install+=(--disk "vol=$pool/$disk,bus=virtio")
    done
    if [ -n "$with_gpu" ]; then
        [ -n "${BASALT_TEST_GPU:-}" ] || die "--gpu needs BASALT_TEST_GPU, the card's PCI functions, e.g. '02:00.0 02:00.1'"
        # By libvirt's own name for the function (02:00.0 is pci_0000_02_00_0): given the address, virt-install lists
        # every device of the host to find it, and stumbles when another guest's network device comes or goes meanwhile.
        for function in $BASALT_TEST_GPU; do install+=(--hostdev "pci_0000_${function//[:.]/_}"); done
    fi
    virt-install "${install[@]}" > /dev/null
    wait_for_ssh "$name"
    echo "vm.sh: bp-$name is up at $(address "$name")"
}

down() {
    local name=$1 volume
    field "$(release_of "$name")" 1 > /dev/null
    if guest_exists "$name"; then
        virsh destroy "bp-$name" > /dev/null 2>&1 || true
        virsh undefine "bp-$name" --nvram > /dev/null
    fi
    for volume in "bp-$name.qcow2" "bp-$name-seed.iso" "bp-$name-model.qcow2"; do
        ! volume_exists "$volume" || virsh vol-delete --pool "$pool" "$volume" > /dev/null
    done
}

command=${1:-}
[ $# -eq 0 ] || shift
case $command in
    fetch) [ $# -gt 0 ] || die "fetch NAME...|all"; for n in $(expand "$@"); do fetch "$n"; done ;;
    up) [ $# -gt 0 ] || die "up NAME [options]"; up "$@" ;;
    ssh) [ $# -ge 2 ] || die "ssh NAME USER [COMMAND...]"; guest_ssh "$@" ;;
    scp)
        [ $# -ge 4 ] || die "scp NAME USER FILE... DIR"
        name=$1 user=$2; shift 2
        ip=$(address "$name"); [ -n "$ip" ] || die "bp-$name has no address (is it up?)"
        scp -q "${ssh_options[@]}" "${@:1:$#-1}" "$user@$ip:${*: -1}" ;;
    ip) [ $# -eq 1 ] || die "ip NAME"; address "$1" ;;
    list)
        virsh list --all | awk 'NR <= 2 || $2 ~ /^bp-/'
        virsh vol-list --pool "$pool" | awk '$1 ~ /^bp-/ { print "  volume " $1 }' ;;
    down) [ $# -gt 0 ] || die "down NAME...|all"; for n in $(expand "$@"); do down "$n"; done ;;
    purge)
        for n in $(names); do
            down "$n"; down "$n-gpu"
            ! volume_exists "bp-base-$n.qcow2" || virsh vol-delete --pool "$pool" "bp-base-$n.qcow2" > /dev/null
        done ;;
    *) sed -n '2,/^set -euo/p' "$0" | sed -e '$d' -e 's/^# \{0,1\}//'; exit 2 ;;
esac
