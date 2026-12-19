#!/bin/bash
# test-image.sh TAG [PYTEST ARGUMENTS...]: Basalt's server tests in an image built here, as Basalt's CI runs them
# (pytest serve/tests -n auto --dist worksteal, with Basalt's conftest.py), without network.
#
#   ./build.sh                    # the image, localhost/basalt:TAG, from the Basalt checkout's HEAD
#   TARGET=test ./build.sh        # the test image, localhost/basalt-test:TAG: that image plus pytest, Node.js, openssl
#   ./test-image.sh TAG           # the tests; with arguments, pytest gets those in place of its default ones
#
# `./release.sh local` does these three before it publishes anything.
#
# The rule this script is there for: a test uses no program of Basalt but the ones that have just been built to be
# tested, wherever else one may lie. The tests come from the Basalt checkout (BASALT_SRC, default ~/git/basalt), and
# a checkout can hold programs of an earlier build (bin/, build/), which some tests take for "the built engine" and
# judge in place of the image's. So:
#   - the image has to hold the very commit the checkout is at: tests of one commit do not judge programs of another;
#   - the tests get an export of that commit (git archive HEAD: its files and nothing else, so nothing an earlier
#     build left in the checkout), not the checkout itself;
#   - the image's own programs, copied out of it, are that tree's bin/, where the tests look for the built engine.
# From Basalt 0.8.0 on the tests also check the venv against the tree's uv.lock, and that lock against its
# pyproject.toml: the image's two files (which a source build resolves again, for the newest packages) take the
# place of the commit's.
#
#   IMAGE        the image's name without its tag (default localhost/basalt, as build.sh)
#   BASALT_SRC   the Basalt checkout the image was built from (default ~/git/basalt)
#
# Exit status: pytest's.
set -euo pipefail

die() { echo "test-image.sh: $*" >&2; exit 1; }
[ $# -gt 0 ] || { sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "$0"; exit 2; }
tag=$1; shift
image=${IMAGE:-localhost/basalt}
src=${BASALT_SRC:-$HOME/git/basalt}
release_image=$image:$tag
test_image=$image-test:$tag

command -v podman > /dev/null || die "needs podman"
podman image exists "$release_image" || die "no image $release_image: VERSION=$tag ./build.sh makes it"
podman image exists "$test_image" || die "no image $test_image: VERSION=$tag TARGET=test ./build.sh makes it"
# The test image is the image plus the test tools, layer for layer: what is tested is what the image holds.
release_layers=$(podman image inspect "$release_image" --format '{{range .RootFS.Layers}}{{.}} {{end}}')
test_layers=$(podman image inspect "$test_image" --format '{{range .RootFS.Layers}}{{.}} {{end}}')
[[ $test_layers == "$release_layers"* ]] || die "$test_image is not built on $release_image: build both again"
# The image holds the commit the tests are of.
commit=$(git -C "$src" rev-parse HEAD 2> /dev/null) || die "$src is not a git checkout (BASALT_SRC)"
image_commit=$(podman image inspect "$release_image" --format '{{index .Config.Labels "com.devitops.basalt.commit"}}')
if [ -z "$image_commit" ] || [[ $commit != "$image_commit"* ]]; then
    die "$release_image holds Basalt ${image_commit:-of an unnamed commit}, and $src is at ${commit:0:10}: build the image from this commit first (./build.sh), its tests do not judge another commit's programs"
fi

work=$(mktemp -d)
container=''
cleanup() {
    [ -z "$container" ] || podman rm "$container" > /dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT
mkdir "$work/src"
git -C "$src" archive HEAD | tar -x -C "$work/src" || die "cannot export $src's HEAD"
container=$(podman create "$release_image") || die "cannot create a container from $release_image"     # never started
rm -rf "$work/src/bin"
mkdir "$work/src/bin"
podman cp "$container:/opt/basalt/bin/." "$work/src/bin/" || die "cannot copy the programs out of $release_image"
[ -x "$work/src/bin/basalt" ] || die "$release_image has no /opt/basalt/bin/basalt"
if [ -f "$work/src/uv.lock" ]; then
    for file in pyproject.toml uv.lock; do
        podman cp "$container:/opt/basalt/$file" - | tar -xO > "$work/src/$file" || die "cannot read $file from $release_image"
    done
fi
podman rm "$container" > /dev/null
container=''

# On a host with SELinux a container reads only what is labelled for containers: the z option has podman label the
# export, which is this run's own.
label=''
[ ! -e /sys/fs/selinux/enforce ] || label=,z
echo "test-image.sh: Basalt ${commit:0:10}: its tests (an export of the commit) on the programs of $release_image"
podman run --rm --network none --userns=keep-id -v "$work/src:/src:ro$label" -w /src -e PYTHONDONTWRITEBYTECODE=1 \
    "$test_image" "$@"
