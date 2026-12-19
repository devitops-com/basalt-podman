#!/bin/bash
# test/image.sh IMAGE [PYTEST ARGUMENTS...]: Basalt's server tests in an image, as Basalt's CI runs them
# (pytest serve/tests -n auto --dist worksteal, with Basalt's conftest.py), without network. test/engine.sh is the
# same for Basalt's engine tests (ctest); the two together are Basalt's test suite.
#
#   ./build.sh                    # the image, localhost/basalt:TAG, from the Basalt checkout's HEAD
#   test/image.sh TAG             # the tests; with arguments, pytest gets those in place of its default ones
#   test/image.sh ghcr.io/devitops-com/basalt:gh-v0.5.1_basalt-v0.9.0       # a published image, pulled before
#
# `./release.sh local` runs them before it publishes anything.
#
# IMAGE is a tag of localhost/basalt, or a whole image name. The tests run in the test image,
# localhost/basalt-test:<the image's version>: the image, and on top pytest, pytest-xdist, Node.js and openssl (the
# test stage of image/Containerfile). `TARGET=test ./build.sh` makes it with a build of the image; where there is
# none, as for a pulled image, this script builds that stage on top of the image as it is.
#
# The rule this script is there for: a test uses no program of Basalt but the ones of the image under test, wherever
# else one may lie. The tests come from the Basalt checkout (BASALT_SRC, default ~/git/basalt), and a checkout can
# hold programs of an earlier build (bin/, build/), which some tests take for "the built engine" and judge in place
# of the image's. So:
#   - the tests are those of the commit the image holds (its label says which), and the checkout has to have that
#     commit: tests of one commit do not judge programs of another;
#   - they are an export of that commit (git archive: its files and nothing else, so nothing an earlier build left
#     in the checkout), not the checkout itself;
#   - the image's own programs, copied out of it, are that tree's bin/, where the tests look for the built engine.
# From Basalt 0.8.0 on the tests also check the venv against the tree's uv.lock, and that lock against its
# pyproject.toml: the image's two files (which a source build resolves again, for the newest packages) take the
# place of the commit's.
#
#   BASALT_SRC   a Basalt checkout that has the image's commit (default ~/git/basalt); it is read, never changed
#
# Exit status: pytest's.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
die() { echo "test/image.sh: $*" >&2; exit 1; }
[ $# -gt 0 ] || { sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "$0"; exit 2; }
image=$1; shift
[[ $image == */* ]] || image=localhost/basalt:$image
src=${BASALT_SRC:-$HOME/git/basalt}

command -v podman > /dev/null || die "needs podman"
podman image exists "$image" || die "no image $image here: ./build.sh makes one, podman pull fetches a published one"
label() { podman image inspect "$image" --format "{{index .Config.Labels \"$1\"}}"; }
image_id=$(podman image inspect "$image" --format '{{.Id}}')
version=$(label org.opencontainers.image.version)
image_commit=$(label com.devitops.basalt.commit)
[[ $version =~ ^[A-Za-z0-9._-]+$ ]] || die "$image has no version label (org.opencontainers.image.version)"
[[ $image_commit =~ ^[0-9a-f]{10,40}$ ]] || die "$image does not say which Basalt commit it holds (label com.devitops.basalt.commit)"
# The tests are those of the commit the image holds.
commit=$(git -C "$src" rev-parse --verify --quiet "$image_commit^{commit}") \
    || die "$src does not have Basalt $image_commit, the commit $image holds: its tests do not judge another (BASALT_SRC)"
test_image=localhost/basalt-test:$version

work=$(mktemp -d)
container=''
cleanup() {
    [ -z "$container" ] || podman rm "$container" > /dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT

# No test image yet (a pulled image, or one built without its test stage): the Containerfile's test stage, on top of
# the image as it is. Of the stages it copies from, the image takes the place of the runtime stage, and a folder with
# uv the place of the pyvenv stage, of which the test stage wants uv alone: the pinned release, fetched and verified
# as that stage does it. The testtools stage is built as written.
if ! podman image exists "$test_image"; then
    command -v curl > /dev/null || die "building $test_image needs curl"
    uv_version=${UV_VERSION:-$(sed -n 's/^ARG UV_VERSION=//p' "$repo/image/Containerfile")}
    case $(uname -m) in
        x86_64)  uv_target=x86_64-unknown-linux-gnu;  node_target=linux-x64 ;;
        aarch64) uv_target=aarch64-unknown-linux-gnu; node_target=linux-arm64 ;;   # untested, as in build.sh
        *) die "no pinned uv release for $(uname -m)" ;;
    esac
    uv_release=https://github.com/astral-sh/uv/releases/download/$uv_version
    { curl -fsSL --retry 3 -o "$work/uv.tar.gz" "$uv_release/uv-$uv_target.tar.gz" \
        && curl -fsSL --retry 3 -o "$work/uv.tar.gz.sha256" "$uv_release/uv-$uv_target.tar.gz.sha256"; } \
        || die "cannot fetch uv $uv_version"
    echo "$(cut -d' ' -f1 "$work/uv.tar.gz.sha256")  $work/uv.tar.gz" | sha256sum -c - > /dev/null \
        || die "uv $uv_version does not match its published checksum"
    mkdir -p "$work/pyvenv/usr/local/bin" "$work/context"
    tar -xzf "$work/uv.tar.gz" -C "$work"
    install -m 0755 "$work/uv-$uv_target/uv" "$work/pyvenv/usr/local/bin/uv"
    echo "test/image.sh: building $test_image on $image"
    podman build --format docker --target test -t "$test_image" \
        --build-context "runtime=container-image://$image_id" --build-context "pyvenv=$work/pyvenv" \
        --build-arg "NODE_TARGET=$node_target" -f "$repo/image/Containerfile" "$work/context" \
        > "$work/test-build.txt" 2>&1 \
        || { tail -20 "$work/test-build.txt" >&2; die "cannot build $test_image"; }
fi
# The test image is the image plus the test tools, layer for layer: what is tested is what the image holds.
image_layers=$(podman image inspect "$image_id" --format '{{range .RootFS.Layers}}{{.}} {{end}}')
test_layers=$(podman image inspect "$test_image" --format '{{range .RootFS.Layers}}{{.}} {{end}}')
[[ $test_layers == "$image_layers"* ]] \
    || die "$test_image is not built on $image: podman rmi $test_image, and run this again"

mkdir "$work/src"
git -C "$src" archive "$commit" | tar -x -C "$work/src" || die "cannot export Basalt ${commit:0:10} from $src"
container=$(podman create "$image_id") || die "cannot create a container from $image"     # never started
rm -rf "$work/src/bin"
mkdir "$work/src/bin"
podman cp "$container:/opt/basalt/bin/." "$work/src/bin/" || die "cannot copy the programs out of $image"
[ -x "$work/src/bin/basalt" ] || die "$image has no /opt/basalt/bin/basalt"
if [ -f "$work/src/uv.lock" ]; then
    for file in pyproject.toml uv.lock; do
        podman cp "$container:/opt/basalt/$file" - | tar -xO > "$work/src/$file" || die "cannot read $file from $image"
    done
fi
podman rm "$container" > /dev/null
container=''

# On a host with SELinux a container reads only what is labelled for containers: the z option has podman label the
# export, which is this run's own.
selinux=''
[ ! -e /sys/fs/selinux/enforce ] || selinux=,z
echo "test/image.sh: Basalt ${commit:0:10}: its tests (an export of the commit) on the programs of $image"
podman run --rm --network none --userns=keep-id -v "$work/src:/src:ro$selinux" -w /src -e PYTHONDONTWRITEBYTECODE=1 \
    "$test_image" "$@"
