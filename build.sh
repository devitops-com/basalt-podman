#!/bin/bash
# build.sh: build the Basalt image localhost/basalt:v<version>-<commit> (also tagged :latest). The engine is compiled
# inside the image from a git archive of the checkout's HEAD, with pinned builder and tool versions; nothing
# from the host goes in, so the checkout needs no build tools, no bin/ and no prior rebuild — just the commit. The
# tag names the Basalt commit, not the build: rebuilding the same commit moves it, which is why install.sh pins its
# units to the image ID. Then run ./install.sh --now to switch to the new image (it keeps the last install's options).
#
#   BASALT_SRC     the Basalt checkout (default ~/git/basalt); HEAD is the image's source of truth
#   BASALT_MODELS  models compiled into the engine (default qwen4exp; "all", or a ";" list — Basalt's cmake/models.cmake)
#   BUILD_JOBS     parallel compile jobs for the engine (default: Ninja's, CPU threads + 2; lower it on a small-RAM
#                  machine whose compile gets OOM-killed)
#   CUDA_IMAGE     the builder base (default docker.io/nvidia/cuda:13.1.2-devel-ubuntu24.04)
#   DEBIAN_IMAGE   the runtime base (default docker.io/library/debian:trixie-slim)
#   UV_VERSION     the uv release that builds the server's venv (default 0.13.13)
#   PYTHON         the CPython version uv installs for the venv (default 3.14.10: this project's choice; Basalt itself
#                  supports 3.12+ and its own CI tests 3.12)
#   IMAGE          the image name (default localhost/basalt; install.sh --image then names a build of another name)
#   PULL           podman build --pull policy for the bases (default never; newer takes their updates — do that from
#                  time to time, it is how security fixes reach the runtime base and its packages)
#   IMAGE_SOURCE   the image's org.opencontainers.image.source label (default: the Containerfile's, this repository);
#                  the release workflow passes the building repository, so a fork labels its own image
#   FORCE=1        build even with uncommitted changes in the checkout — the image still holds HEAD only
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
src=${BASALT_SRC:-$HOME/git/basalt}
image=${IMAGE:-localhost/basalt}
cuda_image=${CUDA_IMAGE:-docker.io/nvidia/cuda:13.1.2-devel-ubuntu24.04}
debian_image=${DEBIAN_IMAGE:-docker.io/library/debian:trixie-slim}

git -C "$src" rev-parse --git-dir >/dev/null 2>&1 \
    || { echo "build.sh: $src is not a git checkout" >&2; exit 1; }
full_commit=$(git -C "$src" rev-parse HEAD)
commit=$(git -C "$src" rev-parse --short=10 HEAD)         # Basalt's own stamp (cmake/git_stamp.cmake) uses 10
# The version comes from HEAD's CMakeLists, not from a built binary: the engine is compiled in the image.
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

# The pinned uv release per architecture (the checksum asset ships beside the tarball; the pyvenv stage verifies it).
case $(uname -m) in
    x86_64)  uv_target=x86_64-unknown-linux-gnu ;;
    aarch64) uv_target=aarch64-unknown-linux-gnu ;;   # untested: this image is built and run on x86-64
    *) echo "build.sh: no pinned uv release for $(uname -m)" >&2; exit 1 ;;
esac

# The context holds only what the image needs: a git archive of HEAD (byte-identical for a given commit — fixed
# timestamps, gzip without a name or time — so an unchanged commit keeps the compile cached; the checkout's build/
# and models/ stay out), HEAD's requirements.txt for the venv stage, the health check and the Containerfile. The
# builder stamps the commit passed as BASALT_COMMIT (see its git stand-in). A private directory per run, so two builds
# cannot delete each other's context.
ctx=$(mktemp -d "$here/.build-context.XXXXXX")
trap 'rm -rf "$ctx"' EXIT
git -C "$src" archive --format=tar.gz -o "$ctx/basalt-src.tar.gz" "$full_commit"
git -C "$src" show HEAD:requirements.txt > "$ctx/requirements.txt"
install -m 0755 "$here/basalt-health.py" "$ctx/basalt-health"
cp "$here/Containerfile" "$ctx/Containerfile"

tag="v${version}-${commit}"
source_arg=()
[ -z "${IMAGE_SOURCE:-}" ] || source_arg=(--build-arg "IMAGE_SOURCE=$IMAGE_SOURCE")
podman build \
    "${source_arg[@]}" \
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
echo "built $image:$tag (and :latest), image ID $(podman image inspect "$image:$tag" --format '{{.Id}}' | cut -c1-12)"
echo "switch to it with: ./install.sh --now   (it keeps the options of the last install, the API key included)"

# Older builds are kept (a unit may still run one): list the other tags and the untagged leftovers of rebuilds of the
# same commit, for removal by hand once nothing uses them.
old=$(podman images "$image" --format '{{.Repository}}:{{.Tag}}' | grep -vE ":($tag|latest)$" || true)
dangling=$(podman images --filter dangling=true --filter label=org.opencontainers.image.title=basalt \
           --format '{{.ID}} ({{.CreatedSince}}, {{.Size}})' || true)
if [ -n "$old$dangling" ]; then
    echo "older images (podman rmi them once no unit uses them; ./install.sh shows the one the units run):"
    while IFS= read -r line; do [ -z "$line" ] || echo "  $line"; done <<< "$old"$'\n'"$dangling"
fi
