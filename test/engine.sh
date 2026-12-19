#!/bin/bash
# test/engine.sh IMAGE [cpu|gpu|all] [CTEST ARGUMENTS...]: Basalt's engine tests (ctest) in an image, on this
# machine's card. Basalt's own CI runs the CPU-labelled half and never a GPU-labelled test (its runners have no
# card), so this is where the other half runs. test/image.sh is the same for Basalt's server tests (pytest).
#
#   test/engine.sh localhost/basalt:rel-v0.5.1_basalt-fecbc866                  # both halves
#   test/engine.sh ghcr.io/devitops-com/basalt:gh-v0.5.0_basalt-v0.9.0 cpu      # the half that needs no card
#   test/engine.sh rel-v0.5.1_basalt-fecbc866 gpu -R kv_q4_parity               # a tag alone: of localhost/basalt
#
# The rule, as in test/image.sh: a test uses no program of Basalt but the ones of the image under test. The engine's
# tests are programs themselves, and a release holds none of them, so they are compiled here; what the rule asks is
# that this build is nothing but the tests:
#   - the tree is a clean clone of the commit the image holds (its label says which), so nothing an earlier build
#     left in the checkout comes along;
#   - it is compiled in the CUDA devel image of the CUDA the image's programs were built with, configured as they
#     were, with the tests on: for an image of Basalt's release (gh-) the CUDA version and the flags of Basalt's own
#     release workflow at that commit; for an image built here from source (rel-) image/Containerfile's;
#   - the programs of Basalt that this build makes are deleted, and the tree's bin/ gets links to the image's own
#     (/opt/basalt/bin), so a test that starts the engine starts the image's;
#   - the tests run inside the image: the test image (test/engine/Containerfile) is the image, layer for layer, and
#     on top the tools the tests start (ctest, a shell, git, readelf, cuobjdump). The image's CUDA libraries, C and
#     C++ libraries and Python are the ones in use.
#
# A failed test is judged by what it tests. That another image fails it too does not make it harmless: each
# failure is analysed, and where it does not matter to a user of the image it gets a record (NONCRITICAL below).
#
#   BASALT_SRC     a Basalt checkout that has the image's commit (default ~/git/basalt); it is read, never changed
#   BASALT_MODELS  for an image built here from source: the models it was built with (default all, as build.sh)
#   CUDA_IMAGE     the CUDA devel image to compile in, when the default (see above) is not the one
#   MODEL_DIR      a folder of model packs, mounted as the tree's models/: the few tests that name a pack there
#                  (Basalt's own file names) run with it and are skipped without
#   STOP_SERVICE   yes: stop the basalt service of this user for the GPU-labelled tests, which need the whole card,
#                  and start it again after them; otherwise a running service is a reason to refuse
#   NONCRITICAL    the folder of the failures that have been analysed and found not to matter to a user of the
#                  image (default test/noncritical; empty: none): a test that fails as its record there says
#                  does not fail the run. Any other failed test does, and has to be analysed first
#   REUSE          yes: where the results of a half for this very image are here already, show them and do not run
#                  the half again
#   WORK           where the trees, logs and results are kept (default ~/.cache/basalt-podman/engine-test), a folder
#                  per image version: src/ (the tree, compiled once and kept: a later run with the same commit, CUDA
#                  image and flags uses it), logs/ (configure, build, ctest's output) and results-cpu.tsv and
#                  results-gpu.tsv, a line per test with its name and what became of it (Passed, Failed, Skipped,
#                  Timeout, ...); with ctest arguments of your own, results-<half>.partial.tsv and its own log
#   JOBS           parallel compile jobs (default: the CPU's threads)
#
# Exit status: 0 when no test failed but those analysed and found not critical, 1 otherwise. Skipped tests are
# listed, and do not fail the run.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(dirname "$here")
noncritical=${NONCRITICAL-$here/noncritical}
die() { echo "test/engine.sh: $*" >&2; exit 1; }
say() { echo "test/engine.sh: $*"; }
[ $# -gt 0 ] || { sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "$0"; exit 2; }
image=$1; shift
[[ $image == */* ]] || image=localhost/basalt:$image
tests=all
case ${1:-} in cpu|gpu|all) tests=$1; shift ;; esac
src=${BASALT_SRC:-$HOME/git/basalt}

command -v podman > /dev/null || die "needs podman"
podman image exists "$image" || die "no image $image here: build it, or podman pull it"
label() { podman image inspect "$image" --format "{{index .Config.Labels \"$1\"}}"; }
image_id=$(podman image inspect "$image" --format '{{.Id}}')
image_commit=$(label com.devitops.basalt.commit)
version=$(label org.opencontainers.image.version)
[[ $image_commit =~ ^[0-9a-f]{10,40}$ ]] || die "$image does not say which Basalt commit it holds (label com.devitops.basalt.commit)"
[[ $version =~ ^[A-Za-z0-9._-]+$ ]] || die "$image has no version label (org.opencontainers.image.version)"
commit=$(git -C "$src" rev-parse --verify --quiet "$image_commit^{commit}") \
    || die "$src does not have Basalt $image_commit, the commit $image holds: fetch it there (BASALT_SRC)"

work=${WORK:-${XDG_CACHE_HOME:-$HOME/.cache}/basalt-podman/engine-test}/$version
tree=$work/src
logs=$work/logs
mkdir -p "$logs"
# On a host with SELinux a container reads and writes only what is labelled for containers: the z option has podman
# label the tree and the logs, which are this script's own.
selinux=''
[ ! -e /sys/fs/selinux/enforce ] || selinux=,z
as_user=(--userns=keep-id --user "$(id -u):$(id -g)")

# ---- how the image's programs were built: the CUDA image and the cmake flags
flags=()
case $version in
    gh-*)
        # Basalt's release workflow at that commit, read as this repository's release workflow reads it for the
        # image's CUDA libraries (.github/workflows/release.yml, with the yq it pins).
        workflow=$logs/basalt-release.yml
        git -C "$src" show "$commit:.github/workflows/release.yml" > "$workflow" \
            || die "Basalt $image_commit has no .github/workflows/release.yml"
        yq_image=$(sed -n 's/^  YQ_IMAGE: //p' "$repo/.github/workflows/release.yml")
        [ -n "$yq_image" ] || die "no YQ_IMAGE in $repo/.github/workflows/release.yml"
        yq() { podman run --rm -i --network none "$yq_image" "$1" < "$workflow"; }
        entry='.jobs[].strategy.matrix.include[] | select(.platform == "linux-x64")'
        cuda=$(yq "$entry | (.cuda_version // \"\")" | sed -n 1p)
        [ -n "$cuda" ] || cuda=$(yq '.env.CUDA_VERSION')
        os=$(yq "$entry | .os" | sed -n 1p)
        arch=$(yq "$entry | .cuda_arch" | sed -n 1p)
        configure=$(yq '[.jobs[].steps[] | select(.name == "Configure") | .run] | .[0]')
        [[ $cuda =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "cannot read Basalt's CUDA version at $image_commit ('$cuda')"
        [[ $os =~ ^ubuntu-([0-9]+\.[0-9]+)$ ]] || die "unexpected runner '$os' for Basalt's linux-x64 build"
        default_cuda_image=docker.io/nvidia/cuda:$cuda-devel-ubuntu${BASH_REMATCH[1]}
        # Every -D of Basalt's configure line, but for the tests' switch (on here) and its compiler cache.
        configure=${configure//"\${{ matrix.cuda_arch }}"/$arch}
        [[ $configure == cmake\ * && $configure != *"\${{"* ]] \
            || die "cannot read the configure step of Basalt's release workflow at $image_commit: '$configure'"
        read -r -d '' -a words <<< "$configure" || true
        for word in "${words[@]}"; do
            case $word in
                -DBUILD_TESTING=*|-D*_COMPILER_LAUNCHER=*) ;;
                -D*) flags+=("$word") ;;
            esac
        done ;;
    *)
        # The builder stage of image/Containerfile: its CUDA image and its configure line.
        default_cuda_image=$(sed -n 's/^ARG CUDA_IMAGE=//p' "$repo/image/Containerfile")
        flags=(-DCMAKE_BUILD_TYPE=Release -DBASALT_PYTHON_ENV=OFF -DBASALT_CUDA_RUNPATH=OFF
               "-DBASALT_MODELS=${BASALT_MODELS:-all}") ;;
esac
[ ${#flags[@]} -gt 0 ] || die "no cmake flags for $image"
cuda_image=${CUDA_IMAGE:-$default_cuda_image}
podman image exists "$cuda_image" || die "the CUDA image $cuda_image is not here: podman pull $cuda_image"

# ---- the compile image, and the tree compiled in it (once: the stamp names what it was made of)
build_image=localhost/basalt-engine-build:$(tr -c 'A-Za-z0-9._\n-' '-' <<< "${cuda_image##*/}")
podman build -q -t "$build_image" --build-arg "CUDA_IMAGE=$cuda_image" -f "$here/engine/Containerfile.build" \
    "$here/engine" > /dev/null || die "cannot build the compile image $build_image"
recipe=$(printf '%s\n' "$commit" "$(podman image inspect "$build_image" --format '{{.Id}}')" "${flags[*]}" \
    "$(sha256sum < "$here/engine/compile.sh")")
if [ "$(cat "$work/compiled" 2> /dev/null)" != "$recipe" ]; then
    say "Basalt ${commit:0:10}: compiling its tests in $cuda_image (${flags[*]})"
    rm -rf "$tree" "$work/compiled"
    git clone --quiet --no-hardlinks --no-checkout "$src" "$tree" || die "cannot clone $src"
    git -C "$tree" checkout --quiet --detach "$commit" || die "cannot check out $commit"
    podman run --rm --network none "${as_user[@]}" -e HOME=/tmp -e "JOBS=${JOBS:-}" \
        -v "$tree:/src$selinux" -v "$logs:/logs$selinux" -v "$here/engine/compile.sh:/compile.sh:ro$selinux" \
        "$build_image" /compile.sh "${flags[@]}" || die "the tests of Basalt ${commit:0:10} did not compile (logs: $logs)"
    printf '%s\n' "$recipe" > "$work/compiled"
fi

# ---- the test image: the image, and the tools on top
test_image=localhost/basalt-engine-test:$version
podman build -q -t "$test_image" --build-arg "IMAGE=$image_id" --build-arg "CUDA_IMAGE=$cuda_image" \
    --build-arg "CMAKE_VERSION=$(cat "$logs/cmake-version")" -f "$here/engine/Containerfile" "$here/engine" \
    > /dev/null || die "cannot build the test image $test_image"
image_layers=$(podman image inspect "$image_id" --format '{{range .RootFS.Layers}}{{.}} {{end}}')
test_layers=$(podman image inspect "$test_image" --format '{{range .RootFS.Layers}}{{.}} {{end}}')
[[ $test_layers == "$image_layers"* ]] || die "$test_image is not built on $image"

# ---- no program of Basalt in the tree but links to the image's
programs=$(podman run --rm --network none --entrypoint /usr/bin/ls "$test_image" /opt/basalt/bin) \
    || die "cannot list /opt/basalt/bin of $image"
grep -qxF basalt <<< "$programs" || die "$image has no /opt/basalt/bin/basalt"
rm -rf "${tree:?}/bin"
mkdir "$tree/bin"
names=()
for program in $programs; do
    ln -s "/opt/basalt/bin/$program" "$tree/bin/$program"
    names+=(-o -name "$program")
done
left=$(find "$tree" -type f \( "${names[@]:1}" \) -perm /111 -print)
[ -z "$left" ] || die "a program of Basalt that is not the image's is in the tree: $left"
[ -z "$(git -C "$tree" status --porcelain)" ] || die "the tree is not the commit any more: $(git -C "$tree" status --porcelain | head -3)"

# ---- the tests
mounts=(-v "$tree:/src$selinux")
[ -z "${MODEL_DIR:-}" ] || mounts+=(-v "$MODEL_DIR:/src/models:ro$selinux")
restart_service=''
cleanup() {
    [ -z "$restart_service" ] || systemctl --user start basalt || say "could not start the basalt service again"
}
trap cleanup EXIT
failed=0
partial=''
[ $# -eq 0 ] || partial=.partial
halves=()

results() {   # LOG: a line per finished test, its name and what became of it
    sed -n -E 's/^ *[0-9]+\/[0-9]+ Test +#[0-9]+: +([^ ]+) [. ]*(\*\*\*)?([A-Z][A-Za-z]*( Run)?).* +[0-9.]+ +sec *$/\1\t\3/p' "$1"
}

summary() {   # NAME TSV
    local name=$1 tsv=$2 kind names
    say "$name tests: $(wc -l < "$tsv") finished: $(cut -f2 "$tsv" | sort | uniq -c | awk '{ printf "%s%s %s", sep, $1, $2 " " $3; sep = ", " }' | sed 's/ ,/,/g; s/ *$//')"
    for kind in $(cut -f2 "$tsv" | tr ' ' '_' | sort -u); do
        [ "$kind" != Passed ] || continue
        names=$(awk -F'\t' -v kind="${kind//_/ }" '$2 == kind { printf "%s%s", sep, $1; sep = " " }' "$tsv")
        say "  ${kind//_/ }: $names"
    done
}

run_tests() {   # HALF NAME PODMAN-ARGUMENTS... -- CTEST-ARGUMENTS...
    local half=$1 name=$2 podman_args=() status=0
    local log=$logs/ctest-$1$partial.log tsv=$work/results-$1$partial.tsv stamp=$work/tested-$1
    shift 2
    while [ "$1" != -- ]; do podman_args+=("$1"); shift; done
    shift
    halves+=("$half")
    if [ "${REUSE:-no}" = yes ] && [ -z "$partial" ] && [ -s "$tsv" ] && [ "$(cat "$stamp" 2> /dev/null)" = "$image_id" ]; then
        say "$name tests of Basalt ${commit:0:10} in $image: the results of an earlier run ($tsv)"
        summary "$name" "$tsv"
        return 0
    fi
    say "$name tests of Basalt ${commit:0:10} in $image"
    [ -n "$partial" ] || rm -f "$stamp"         # a run of some tests leaves the whole half's results as they are
    podman run --rm --network none "${as_user[@]}" "${podman_args[@]}" "${mounts[@]}" "$test_image" \
        --test-dir /src/build --output-on-failure "$@" > "$log" 2>&1 || status=$?
    results "$log" > "$tsv"
    if grep -q 'tests passed' "$log"; then
        [ -n "$partial" ] || printf '%s\n' "$image_id" > "$stamp"
    else
        tail -20 "$log"
        say "ctest did not finish ($log)"
        failed=1
    fi
    sync "$log" "$tsv" 2> /dev/null || true        # on disk now, whatever the next half does to the machine
    summary "$name" "$tsv"
    # ctest failed, and no line of its log says which test did (its own arguments can change those lines): the
    # run failed all the same.
    if [ "$status" -ne 0 ] && ! awk -F'\t' '$2 != "Passed"' "$tsv" | grep -q .; then
        say "ctest failed and its log names no test that did ($log)"
        failed=1
    fi
    say "$name tests: ctest's exit status $status, log $log"
}

if [ "$tests" != gpu ]; then
    # A test of the AVX-512 kernels runs only where the CPU has them.
    no_avx512=()
    grep -qw avx512f /proc/cpuinfo || no_avx512=(-LE avx512)
    threads=$(nproc)
    run_tests cpu CPU-labelled -- -L cpu "${no_avx512[@]}" -j "$(((threads + 3) / 4))" --timeout 300 "$@"
fi
if [ "$tests" != cpu ]; then
    if [ "${REUSE:-no}" = yes ] && [ -z "$partial" ] && [ -s "$work/results-gpu.tsv" ] \
            && [ "$(cat "$work/tested-gpu" 2> /dev/null)" = "$image_id" ]; then
        run_tests gpu GPU-labelled --
    else
        # The GPU-labelled tests take the card as they find it, and some need all of its memory.
        if systemctl --user is-active --quiet basalt 2> /dev/null; then
            [ "${STOP_SERVICE:-no}" = yes ] || die "the basalt service has the card: systemctl --user stop basalt and start
test/engine.sh: it after the tests, or STOP_SERVICE=yes to have this script do both"
            say "stopping the basalt service for the GPU-labelled tests"
            restart_service=yes
            systemctl --user stop basalt
        fi
        command -v nvidia-smi > /dev/null || die "no nvidia-smi: the GPU-labelled tests need the NVIDIA driver and the card"
        busy=$(nvidia-smi --query-compute-apps=pid,process_name --format=csv,noheader)
        [ -z "$busy" ] || die "the card is in use ($busy): the GPU-labelled tests need it alone"
        run_tests gpu GPU-labelled --device nvidia.com/gpu=all -- -L gpu --timeout 1200 "$@"
    fi
fi

# ---- the verdict. A test that did not pass and was not skipped fails the run, unless it has been analysed and found
# not to matter to a user of the image. Its record is then NONCRITICAL/<test>.md, or the record there whose
# "- Tests:" line names it (several tests that fail in one way share a record); the record is for this kind of
# image; and the failure is the one the record describes: the lines of the test's output that name a failure are
# the record's "Failure lines", one for one. Any other failure of that test is a new one.
#
# A line that begins with "skip:" counts among them: a test of Basalt that cannot run says so and ends with 77, and
# ctest calls that a failure wherever Basalt's registration of the test does not name 77 as its code for skipped.
not_passed() { awk -F'\t' '$2 != "Passed" && $2 != "Skipped" { print $1 }' "$@" | sort -u; }
failure_lines() {   # TEST LOG...: the lines of that test's output that name a failure
    awk -v name="$1" '
        FNR == 1 { inside = 0 }
        / Test +#[0-9]+: / { inside = ($0 ~ (" Test +#[0-9]+: " name " ")); next }
        /^ *Start +[0-9]+: / || /% tests passed/ { inside = 0 }
        inside' "${@:2}" | grep -E 'FAIL|unexpected|CUDA error|^skip:' | sed 's/[[:space:]]*$//' || true
}
record_for() {      # TEST: the path of its record, if it has one
    local record names name
    [ -n "$noncritical" ] || return 1
    if [ -f "$noncritical/$1.md" ]; then
        printf '%s\n' "$noncritical/$1.md"
        return 0
    fi
    for record in "$noncritical"/*.md; do
        [ -f "$record" ] || continue
        read -r -a names <<< "$(sed -n 's/^- Tests: *//p' "$record")"
        for name in "${names[@]}"; do
            [ "$name" = "$1" ] || continue
            printf '%s\n' "$record"
            return 0
        done
    done
    return 1
}
recorded_lines() {  # RECORD: the lines of its "Failure lines" block
    awk '/^## Failure lines/ { want = 1; next }
         want && /^```/ { if (inside) exit; inside = 1; next }
         inside' "$1" | sed 's/[[:space:]]*$//'
}
for_this_image() {  # RECORD: its "- Images:" line names all, or the beginning of this image's version (rel-, gh-)
    local kinds kind
    read -r -a kinds <<< "$(sed -n 's/^- Images: *//p' "$1")"
    for kind in "${kinds[@]}"; do
        [ "$kind" = all ] || [[ $version == "$kind"* ]] || continue
        return 0
    done
    return 1
}
ours=() our_logs=()
for half in "${halves[@]}"; do
    ours+=("$work/results-$half$partial.tsv")
    our_logs+=("$logs/ctest-$half$partial.log")
done
bad=$(not_passed "${ours[@]}")
analysed='' open=''
for t in $bad; do
    if ! record=$(record_for "$t"); then
        open+="$t "
    elif ! for_this_image "$record"; then
        open+="$t "
        say "  $t: $record is not for an image of this kind"
    elif [ "$(failure_lines "$t" "${our_logs[@]}")" != "$(recorded_lines "$record")" ]; then
        open+="$t "
        say "  $t: its failure is not the one that $record describes"
    else
        analysed+="$t "
    fi
done
[ -z "$analysed" ] || say "failed, analysed and not critical ($noncritical): $analysed"
[ -z "$open" ] || say "failed and not analysed: $open"
[ -z "$open" ] || failed=1
[ "$failed" -eq 0 ]      # the exit status
