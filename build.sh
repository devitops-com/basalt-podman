#!/bin/bash
# build.sh: build the Basalt image localhost/basalt:<tag> (also tagged :latest), from one of two Basalt sources:
#
#   source (default)  the Basalt checkout's HEAD, compiled inside the image with pinned builder and tool versions
#                     (CUDA 13.1.2, CPython 3.14.11); nothing from the host goes in, so the checkout needs no build
#                     tools, no bin/ and no prior rebuild — just the commit. Local builds and rel- releases.
#   release           BASALT_TARBALL, Basalt's official release archive (basalt-vA.B.C-linux-x64.tar.gz), unpacked as
#                     it is, with the CUDA runtime image and Python that Basalt's release build uses (CUDA_IMAGE and
#                     PYTHON are then required). gh- releases: the release workflow passes all of it.
#
# <tag> is VERSION (a release tag: gh-vX.Y.Z_basalt-vA.B.C or rel-vX.Y.Z_basalt-<commit>, or vX.Y.Z), else
# `git describe` of this repository (v0.1.0, v0.1.0-3-g1a2b3c4 between releases, -dirty with local changes). Basalt's
# own version and commit are in the com.devitops.basalt.* labels. A tag can move (a rebuild after a Basalt update keeps
# a describe tag), which is why install.sh pins its units to the image ID. Then run ./install.sh --now to switch to the
# new image (it keeps the last install's options).
#
#   BASALT_SRC      the Basalt checkout (default ~/git/basalt); HEAD is the image's source of truth (source build)
#   BASALT_TARBALL  a Basalt release archive: build from it instead (release build)
#   BASALT_TARBALL_COMMIT  the Basalt commit of that release (its tag's commit), for the label (release build)
#   BASALT_MODELS   models compiled into the engine (source build; default all, as Basalt's own build; or a ";"
#                   list of architecture ids — Basalt's cmake/models.cmake)
#   BUILD_JOBS      parallel compile jobs for the engine (source build; default: Ninja's, CPU threads + 2; lower it on a
#                   small-RAM machine whose compile gets OOM-killed)
#   CUDA_IMAGE      the builder base and the CUDA libraries' source (default docker.io/nvidia/cuda:13.1.2-devel-ubuntu24.04;
#                   a release build names Basalt's runtime image, e.g. docker.io/nvidia/cuda:13.0.2-runtime-ubuntu24.04)
#   DEBIAN_IMAGE    the base of the build stages for Python and the runtime's files (default docker.io/library/debian:trixie-slim)
#   DISTROLESS_IMAGE  the runtime base: no shell, no package manager (default gcr.io/distroless/cc-debian13:latest)
#   UV_VERSION      the uv release that builds the server's venv (default 0.14.0)
#   PYTHON          the CPython version uv installs for the venv (default 3.14.11: this project's choice for local
#                   builds; a release build names Basalt's, e.g. 3.12)
#   IMAGE           the image name (default localhost/basalt; install.sh --image then names a build of another name)
#   VERSION         the image tag and version label (default: `git describe` of this repository, as above)
#   REFRESH         re-resolves a source build's newest Python packages when it changes (default: the UTC date, so the
#                   first build of a day takes PyPI's newest releases; any new value forces it). The runtime's own
#                   packages come with the distroless base: PULL=newer takes its newest build
#   PULL            podman build --pull policy for the bases (default never; newer takes their updates, the CUDA
#                   image and the distroless runtime included: that is how the runtime's fixes arrive)
#   IMAGE_SOURCE    the image's org.opencontainers.image.source label (default: the Containerfile's, this repository);
#                   the release workflow passes the building repository, so a fork labels its own image
#   FORCE=1         build even with uncommitted changes in the checkout — the image still holds HEAD only
#   TARGET          runtime (default: the image) or test (the image plus Basalt's test tools, tagged <image>-test:<tag>
#                   only; release.sh builds it to run Basalt's server tests in the image it releases)
#   NODE_VERSION    the Node.js release in the test image, for the tests that start node (default 26.15.0, from
#                   nodejs.org; TARGET=test only)
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
image=${IMAGE:-localhost/basalt}
debian_image=${DEBIAN_IMAGE:-docker.io/library/debian:trixie-slim}
distroless_image=${DISTROLESS_IMAGE:-gcr.io/distroless/cc-debian13:latest}
die() { echo "build.sh: $*" >&2; exit 1; }

# The tag first: a bad VERSION fails before anything is staged.
if [ -n "${VERSION:-}" ]; then
    [[ $VERSION =~ ^(v[0-9]+\.[0-9]+\.[0-9]+|gh-v[0-9]+\.[0-9]+\.[0-9]+_basalt-v[0-9]+\.[0-9]+\.[0-9]+|rel-v[0-9]+\.[0-9]+\.[0-9]+_basalt-[0-9a-f]{8}(-[0-9]+)?)$ ]] \
        || die "VERSION '$VERSION' is not vX.Y.Z, gh-vX.Y.Z_basalt-vA.B.C or rel-vX.Y.Z_basalt-<8-hex commit>[-N]"
    tag=$VERSION
else
    tag=$(git -C "$here" describe --tags --match 'v[0-9]*' --dirty --always 2>/dev/null || echo dev)
fi
revision=$(git -C "$here" rev-parse HEAD 2>/dev/null || echo unknown)

# The context holds only what the image needs: the Basalt source as basalt.tar.gz, Basalt's list of the server's Python
# packages for the venv stage (python/: pyproject.toml and uv.lock from Basalt 0.8.0 on, requirements.txt before), and
# out of image/ the health check, the image's check and the Containerfile. A private directory per run, so two builds
# cannot delete each other's context.
ctx=$(mktemp -d "$here/.build-context.XXXXXX")
trap 'rm -rf "$ctx"' EXIT
mkdir "$ctx/python"

if [ -n "${BASALT_TARBALL:-}" ]; then
    from=release
    [ -f "$BASALT_TARBALL" ] || die "BASALT_TARBALL $BASALT_TARBALL missing"
    [ -n "${CUDA_IMAGE:-}" ] && [ -n "${PYTHON:-}" ] \
        || die "a release build needs CUDA_IMAGE and PYTHON: the CUDA runtime image and Python Basalt's release uses"
    [[ ${BASALT_TARBALL_COMMIT:-} =~ ^[0-9a-f]{10,40}$ ]] || die "BASALT_TARBALL_COMMIT must be the release's commit"
    commit=${BASALT_TARBALL_COMMIT:0:10}
    # One top directory, basalt-vA.B.C-<platform>. Its list of the server's Python packages goes to the venv stage:
    # pyproject.toml and uv.lock (Basalt 0.8.0 and later), or requirements.txt (before).
    members=$(tar -tzf "$BASALT_TARBALL") || die "cannot read $BASALT_TARBALL"
    top=${members%%/*}
    [[ $top =~ ^basalt-v([0-9]+\.[0-9]+\.[0-9]+)-linux-(x64|arm64)$ ]] || die "$BASALT_TARBALL is not a Basalt release archive ($top)"
    version=${BASH_REMATCH[1]}
    if grep -qxF "$top/uv.lock" <<< "$members"; then python_files=(pyproject.toml uv.lock); else python_files=(requirements.txt); fi
    # Their content only (-O): whatever kind of file the archive holds under that name, the context gets a plain one
    # (an empty one for a link, which is refused).
    for f in "${python_files[@]}"; do
        tar -xzf "$BASALT_TARBALL" -O "$top/$f" > "$ctx/python/$f" || die "$BASALT_TARBALL has no $f"
        [ -s "$ctx/python/$f" ] || die "$BASALT_TARBALL: $f is empty or not a plain file"
    done
    cp "$BASALT_TARBALL" "$ctx/basalt.tar.gz"
    cuda_image=$CUDA_IMAGE
    pins=basalt                                              # Basalt's own pins, as its release has them
else
    from=source
    src=${BASALT_SRC:-$HOME/git/basalt}
    cuda_image=${CUDA_IMAGE:-docker.io/nvidia/cuda:13.1.2-devel-ubuntu24.04}
    git -C "$src" rev-parse --git-dir >/dev/null 2>&1 || die "$src is not a git checkout"
    full_commit=$(git -C "$src" rev-parse HEAD)
    commit=$(git -C "$src" rev-parse --short=10 HEAD)        # Basalt's own stamp (cmake/git_stamp.cmake) uses 10
    # The version comes from HEAD's CMakeLists, not from a built binary: the engine is compiled in the image.
    version=$(git -C "$src" show HEAD:CMakeLists.txt \
              | sed -n 's/^project(basalt VERSION \([0-9.]*\).*/\1/p' | sed -n 1p)
    [ -n "$version" ] || die "no project(basalt VERSION ...) in $src's HEAD CMakeLists.txt"
    # The image holds HEAD and nothing else: an uncommitted change would silently stay out of it, so refuse a dirty
    # tree unless asked. FORCE=1 proceeds, still from HEAD.
    if [ -n "$(git -C "$src" status --porcelain --untracked-files=no)" ]; then
        [ "${FORCE:-0}" = 1 ] || die "$src has uncommitted changes: the image is built from HEAD ($commit) and would hold
build.sh: none of them: commit or stash, or FORCE=1 to build from HEAD anyway"
        echo "build.sh: warning: uncommitted changes in $src stay OUT of the image (built from HEAD $commit)" >&2
    fi
    # A git archive of HEAD: byte-identical for a given commit (fixed timestamps, gzip without a name or time), so an
    # unchanged commit keeps the compile cached; the checkout's build/ and models/ stay out. The builder stamps the
    # commit passed as BASALT_COMMIT (see its git stand-in).
    git -C "$src" archive --format=tar.gz -o "$ctx/basalt.tar.gz" "$full_commit"
    # HEAD's list of the server's Python packages, as for a release archive: pyproject.toml and uv.lock, or
    # requirements.txt (before Basalt 0.8.0).
    if git -C "$src" cat-file -e HEAD:uv.lock 2>/dev/null; then python_files=(pyproject.toml uv.lock); else python_files=(requirements.txt); fi
    for f in "${python_files[@]}"; do
        git -C "$src" show "HEAD:$f" > "$ctx/python/$f" || die "$src's HEAD ($commit) has no $f"
    done
    # Each package's newest release (another Python anyway). Where Basalt has a uv.lock, the venv stage resolves it
    # again for them, and the image carries that lock: `basalt serve` starts only with the versions its uv.lock pins.
    pins=newest
fi
install -m 0755 "$here/image/basalt-health.py" "$ctx/basalt-health"
cp "$here/image/image-check.py" "$ctx/image-check.py"
cp "$here/image/Containerfile" "$ctx/Containerfile"

# With --pull=never both bases must already be local; say so clearly instead of letting the build fail obscurely.
if [ "${PULL:-never}" = never ]; then
    for base in "$cuda_image" "$debian_image" "$distroless_image"; do
        podman image exists "$base" || die "base image $base missing: podman pull $base (or PULL=newer)"
    done
fi

# The pinned uv release per architecture (the checksum asset ships beside the tarball; the pyvenv stage verifies it),
# and the test image's Node.js build.
case $(uname -m) in
    x86_64)  uv_target=x86_64-unknown-linux-gnu;  node_target=linux-x64 ;;
    aarch64) uv_target=aarch64-unknown-linux-gnu; node_target=linux-arm64 ;;   # untested: this image is built and run on x86-64
    *) die "no pinned uv release for $(uname -m)" ;;
esac

source_arg=()
[ -z "${IMAGE_SOURCE:-}" ] || source_arg=(--build-arg "IMAGE_SOURCE=$IMAGE_SOURCE")
target=${TARGET:-runtime}
test_args=()                                    # the test stage's own arguments: a build of the image has no use for them
case $target in
    runtime) tags=(-t "$image:$tag" -t "$image:latest") ;;
    test)    tags=(-t "$image-test:$tag")
             test_args=(--build-arg "NODE_VERSION=${NODE_VERSION:-26.15.0}" --build-arg "NODE_TARGET=$node_target") ;;
    *) die "TARGET must be runtime or test, not $target" ;;
esac
# The docker image format: the OCI format ignores the Containerfile's SHELL (bash with pipefail for every RUN).
podman build \
    --format docker \
    --target "$target" \
    "${source_arg[@]}" "${test_args[@]}" \
    --pull="${PULL:-never}" \
    --build-arg "BASALT_FROM=$from" \
    --build-arg "CUDA_IMAGE=$cuda_image" \
    --build-arg "DEBIAN_IMAGE=$debian_image" \
    --build-arg "DISTROLESS_IMAGE=$distroless_image" \
    --build-arg "BASALT_MODELS=${BASALT_MODELS:-all}" \
    --build-arg "BUILD_JOBS=${BUILD_JOBS:-}" \
    --build-arg "UV_VERSION=${UV_VERSION:-0.14.0}" \
    --build-arg "UV_TARGET=$uv_target" \
    --build-arg "PYTHON_VERSION=${PYTHON:-3.14.11}" \
    --build-arg "BASALT_VERSION=v${version}" --build-arg "BASALT_COMMIT=$commit" \
    --build-arg "IMAGE_VERSION=$tag" --build-arg "IMAGE_REVISION=$revision" \
    --build-arg "REFRESH=${REFRESH:-$(date -u +%F)}" \
    --build-arg "PYTHON_PINS=$pins" \
    "${tags[@]}" "$ctx"
if [ "$target" = test ]; then
    echo "built $image-test:$tag (the test image) from Basalt v${version} ($commit, $from build), image ID $(podman image inspect "$image-test:$tag" --format '{{.Id}}' | cut -c1-12)"
    exit 0
fi
echo "built $image:$tag (and :latest) from Basalt v${version} ($commit, $from build), image ID $(podman image inspect "$image:$tag" --format '{{.Id}}' | cut -c1-12)"
echo "switch to it with: ./install.sh --now   (it keeps the options of the last install, the API key included)"

# Older builds are kept (a unit may still run one): list the other tags and the untagged leftovers of rebuilds under
# the same tag, for removal by hand once nothing uses them.
old=$(podman images "$image" --format '{{.Repository}}:{{.Tag}}' | grep -vF -e ":$tag" -e ":latest" || true)
dangling=$(podman images --filter dangling=true --filter label=org.opencontainers.image.title=basalt \
           --format '{{.ID}} ({{.CreatedSince}}, {{.Size}})' || true)
if [ -n "$old$dangling" ]; then
    echo "older images (podman rmi them once no unit uses them; ./install.sh shows the one the units run):"
    while IFS= read -r line; do [ -z "$line" ] || echo "  $line"; done <<< "$old"$'\n'"$dangling"
fi
