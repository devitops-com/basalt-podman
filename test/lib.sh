# shellcheck shell=bash
# test/lib.sh: what test/run.sh and test/gpu.sh share. Sourced; it expects $here (this folder), $repo (the working
# tree) and a function vm (test/vm.sh).
# shellcheck disable=SC2154  # here and repo are the sourcing script's

family_of() {                                       # family_of GUEST: the family of its release in the matrix
    local family
    family=$(awk -F'\t' -v name="${1%-gpu}" '$1 == name { print $2 }' "$here/matrix.tsv")
    [ -n "$family" ] && printf '%s\n' "$family"
}

# The recipe of a family: the fenced block that follows its marker in HOSTS.md, else test/recipes/FAMILY.sh.
recipe() {
    local family=$1
    if [ -f "$here/recipes/$family.sh" ]; then cat "$here/recipes/$family.sh"; return; fi
    awk -v family="$family" '
        /^<!-- recipe:/ { wanted = 0; for (i = 3; i < NF; i++) if ($i == family) wanted = 1; next }
        wanted && /^```/ { if (inside) exit; inside = 1; next }
        inside { print }' "$repo/HOSTS.md"
}

reboot_guest() {
    local name=$1 boot tries=0
    boot=$(vm ssh "$name" bpadmin 'cat /proc/sys/kernel/random/boot_id')
    vm ssh "$name" bpadmin 'sudo systemctl reboot' > /dev/null 2>&1 || true
    until [ "$(vm ssh "$name" bpadmin 'cat /proc/sys/kernel/random/boot_id' 2> /dev/null || echo "$boot")" != "$boot" ]; do
        tries=$((tries + 1))
        [ "$tries" -lt 90 ] || { echo "FAIL  the guest is not back 7 minutes after the reboot"; return 1; }
        sleep 5
    done
}

# The family's podman recipe, run by bpadmin as it is written.
run_recipe() {
    local name=$1 family=$2 commands
    commands=$(recipe "$family")
    [ -n "$commands" ] || { echo "FAIL  no recipe for the family '$family' in HOSTS.md or test/recipes"; return 1; }
    echo "--- the recipe, as bpadmin"
    printf '%s\n' "$commands" | sed 's/^/      $ /'
    if ! printf '%s\n' "$commands" | vm ssh "$name" bpadmin 'bash -e -s' 2>&1 | tail -15 | sed 's/^/      | /'; then
        echo "FAIL  the recipe"
        return 1
    fi
    # A kernel updated under the running one has taken its modules away: the reboot the recipe asks for then.
    # shellcheck disable=SC2016  # the guest's own kernel release: expanded there
    if ! vm ssh "$name" bpadmin 'test -d "/lib/modules/$(uname -r)"'; then
        echo "--- rebooting: the recipe updated the kernel"
        reboot_guest "$name"
    fi
}

# The working tree's installers into bpuser's home, with the script that makes a release's files of them, and the
# guest's part of the test where both users can run it.
copy_tree() {
    local name=$1
    vm ssh "$name" bpuser 'mkdir -p ~/bp/src/quadlet ~/bp/src/.github/scripts'
    vm scp "$name" bpuser "$here/guest.sh" bp/
    vm scp "$name" bpuser "$repo/get.sh" "$repo/install.sh" bp/src/
    vm scp "$name" bpuser "$repo"/quadlet/* bp/src/quadlet/
    vm scp "$name" bpuser "$repo/.github/scripts/release-assets.sh" bp/src/.github/scripts/
    vm ssh "$name" bpadmin 'sudo install -m 0755 /home/bpuser/bp/guest.sh /usr/local/bin/bp-guest'
}
