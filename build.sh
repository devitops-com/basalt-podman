#!/bin/bash
# build.sh: build the Basalt image (localhost/basalt:v<version>-<commit>, also tagged :latest) — fully
# reproducible: the engine is compiled inside the image from a git archive of the checkout's HEAD, with pinned
# builder and tool versions. Nothing from the host goes in, so the checkout needs no build tools, no bin/ and no
# prior rebuild — just the commit. Then run ./install.sh --now to switch to the new image.
#
#   BASALT_SRC     the Basalt checkout (default ~/git/basalt); HEAD is the image's source of truth
#   BASALT_MODELS  models compiled into the engine (default qwen4exp; "all", or a ";" list — Basalt's cmake/models.cmake)
#   BUILD_JOBS     parallel compile jobs for the engine (default: one per CPU thread; lower it on a small-RAM
#                  machine whose compile gets OOM-killed)
#   CUDA_IMAGE     the builder base (default nvidia/cuda:13.1.2-devel-ubuntu24.04)
#   DEBIAN_IMAGE   the runtime base (default docker.io/library/debian:trixie-slim)
#   UV_VERSION     the uv release that builds the server's venv (default 0.13.13)
#   PYTHON         the CPython version uv installs for the venv (default 3.14.10, the version Basalt was tested on)
#   IMAGE          the image name (default localhost/basalt)
#   PULL           podman build --pull policy for the bases (default never; newer takes their updates)
#   FORCE=1        build even with uncommitted changes in the checkout — the image still holds HEAD only
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
src=${BASALT_SRC:-$HOME/git/basalt}
image=${IMAGE:-localhost/basalt}
cuda_image=${CUDA_IMAGE:-nvidia/cuda:13.1.2-devel-ubuntu24.04}
debian_image=${DEBIAN_IMAGE:-docker.io/library/debian:trixie-slim}

git -C "$src" rev-parse --git-dir >/dev/null 2>&1 \
    || { echo "build.sh: $src is not a git checkout" >&2; exit 1; }
commit=$(git -C "$src" rev-parse --short=9 HEAD)
# The version comes from HEAD's CMakeLists, not from a built binary: the engine is compiled in the image now.
version=$(git -C "$src" show HEAD:CMakeLists.txt \
          | sed -n 's/^project(basalt VERSION \([0-9.]*\).*/\1/p' | head -1)
[ -n "$version" ] || { echo "build.sh: no project(basalt VERSION ...) in $src's HEAD CMakeLists.txt" >&2; exit 1; }

# The image holds HEAD and nothing else: an uncommitted change would silently stay out of it, so refuse a dirty
# tree unless asked. FORCE=1 proceeds, still from HEAD.
if [ -n "$(git -C "$src" status --porcelain --untracked-files=no)" ]; then
    if [ "${FORCE:-0}" != 1 ]; then
        echo "build.sh: $src has uncommitted changes: the image is built from HEAD ($commit) and would hold none" >&2
        echo "build.sh: of them: commit or stash, or FORCE=1 to build from HEAD anyway" >&2
        exit 1
    fi
    echo "build.sh: warning: uncommitted changes in $src stay OUT of the image (built from HEAD $commit)" >&2
fi

# With --pull=never both bases must already be local; say so clearly instead of letting the build fail obscurely.
if [ "${PULL:-never}" = never ]; then
    for base in "$cuda_image" "$debian_image"; do
        podman image exists "$base" \
            || { echo "build.sh: base image $base missing: podman pull $base (or PULL=newer)" >&2; exit 1; }
    done
fi

# The context holds only what the image needs: the archive of HEAD (the checkout's build/ and models/ stay out, as
# they always did), HEAD's requirements.txt for the venv stage, the health check and the Containerfile.
ctx="$here/.build-context"
rm -rf "$ctx"
trap 'rm -rf "$ctx"' EXIT
mkdir -p "$ctx"
git -C "$src" archive --format=tar.gz -o "$ctx/basalt-src.tar.gz" HEAD
git -C "$src" show HEAD:requirements.txt > "$ctx/requirements.txt"
install -m 0755 "$here/basalt-health" "$ctx/basalt-health"
cp "$here/Containerfile" "$ctx/Containerfile"

# The pinned uv release per architecture (the checksum asset ships beside the tarball; the pyvenv stage verifies it).
case $(uname -m) in
    x86_64)  uv_target=x86_64-unknown-linux-gnu ;;
    aarch64) uv_target=aarch64-unknown-linux-gnu ;;
    *) echo "build.sh: no pinned uv release for $(uname -m)" >&2; exit 1 ;;
esac

tag="v${version}-${commit}"
podman build \
    --pull="${PULL:-never}" \
    --build-arg "CUDA_IMAGE=$cuda_image" \
    --build-arg "DEBIAN_IMAGE=$debian_image" \
    --build-arg "BASALT_MODELS=${BASALT_MODELS:-qwen4exp}" \
    --build-arg "BUILD_JOBS=${BUILD_JOBS:-}" \
    --build-arg "UV_VERSION=${UV_VERSION:-0.13.13}" \
    --build-arg "UV_TARGET=$uv_target" \
    --build-arg "PYTHON_VERSION=${PYTHON:-3.14.10}" \
    --build-arg "BASALT_VERSION=v${version}" --build-arg "BASALT_COMMIT=$commit" \
    -t "$image:$tag" -t "$image:latest" "$ctx"
echo "built $image:$tag (and :latest); switch to it with: ./install.sh --now"

# Older versions are kept (the running unit may still use one); list them for removal by hand.
old=$(podman images "$image" --format '{{.Repository}}:{{.Tag}}' | grep -vE ":($tag|latest)$" || true)
if [ -n "$old" ]; then
    echo "older images (remove with podman rmi once nothing uses them):"
    echo "$old" | sed 's/^/  /'
fi