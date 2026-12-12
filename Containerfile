# Basalt runtime image, built in three stages from one of two Basalt sources that build.sh stages as basalt.tar.gz:
#
#   source    a git archive of the Basalt checkout's HEAD, compiled here (local builds and rel- releases: the CUDA
#             devel image below, CPython 3.14.10)
#   release   Basalt's official release archive, basalt-vX.Y.Z-linux-x64.tar.gz (gh- releases on GitHub: the CUDA
#             runtime image and the Python that Basalt's own release build uses, passed by the release workflow)
#
# Either way the Basalt tree is what Basalt's release archive holds: the source build runs Basalt's own
# tools/package_release.py. Nothing from the build host goes in: no host binaries, no host CUDA libraries, no host uv.
# It is pinned, not bit-for-bit reproducible: the bases are tags (the release workflow records their digests), the
# apt packages are whatever the distributions serve at build time, and nvcc output differs between builds.
#
#   pyvenv    installs the pinned uv release (checksum-verified against the release's .sha256 asset), the CPython
#             it manages, and the server's venv from Basalt's requirements.txt: its exact pins (release builds), or
#             each of its packages at the newest release (source builds, PYTHON_PINS=newest)
#   builder   source: compiles the engine (cmake + ninja; sm_120 on x86-64) and packages it with Basalt's script;
#             release: unpacks the archive. Then stages the tree and the CUDA runtime libraries the engine links
#             (from this stage's CUDA image) into /out
#   runtime   Debian slim: socat for the forwarder container, the Basalt tree, the venv, the health check. No FFmpeg:
#             Basalt's video input is optional and stays off (see the runtime stage)
#
# The install root is /opt/basalt: a Basalt binary takes the directory above bin/ as its root, reads data/profiles
# there, runs the server with <root>/.venv/bin/python and finds basalt-vision beside itself; the server reads docs/
# for its docs search and the console's assistant. Models and the config are not in the image: they are mounted
# read-only at /models at run time.
#
# Layer order matters for rebuilds over a slow link: the package installs, the CUDA libraries and the venv come first
# and stay cached; each build argument is declared just above the step that uses it, so changing one re-runs only
# that step and what follows. The engine compile keeps no state between builds: any source change recompiles it.

ARG DEBIAN_IMAGE=docker.io/library/debian:trixie-slim
ARG CUDA_IMAGE=docker.io/nvidia/cuda:13.1.2-devel-ubuntu24.04

# ---------------------------------------------------------------- pyvenv stage
FROM ${DEBIAN_IMAGE} AS pyvenv

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# curl (and its CA certificates) to fetch uv; build-time only, it stays out of the runtime image.
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl \
 && rm -rf /var/lib/apt/lists/*

# uv from its GitHub release, verified against the checksum asset published beside the tarball (the release is
# immutable on GitHub, so neither can be replaced).
ARG UV_VERSION=0.13.13
ARG UV_TARGET=x86_64-unknown-linux-gnu
RUN set -eux; \
    base="https://github.com/astral-sh/uv/releases/download/${UV_VERSION}"; \
    curl -fsSL --retry 3 -o "/tmp/uv-${UV_TARGET}.tar.gz" "$base/uv-${UV_TARGET}.tar.gz"; \
    curl -fsSL --retry 3 -o "/tmp/uv-${UV_TARGET}.tar.gz.sha256" "$base/uv-${UV_TARGET}.tar.gz.sha256"; \
    echo "$(cut -d' ' -f1 "/tmp/uv-${UV_TARGET}.tar.gz.sha256")  /tmp/uv-${UV_TARGET}.tar.gz" | sha256sum -c -; \
    tar -xzf "/tmp/uv-${UV_TARGET}.tar.gz" -C /tmp; \
    install -m 0755 "/tmp/uv-${UV_TARGET}/uv" /usr/local/bin/uv; \
    rm -rf /tmp/uv-*

ENV UV_PYTHON_INSTALL_DIR=/usr/local/python \
    UV_PYTHON_PREFERENCE=only-managed \
    UV_COMPILE_BYTECODE=1 \
    UV_NO_CACHE=1

# CPython 3.14.10 is this project's choice for local builds (Basalt itself supports 3.12+ and tests 3.12); a gh-
# release passes the version Basalt's own release build uses.
ARG PYTHON_VERSION=3.14.10
RUN uv python install "${PYTHON_VERSION}"

# Basalt's requirements.txt pins every package exactly. basalt installs those pins (a gh- release: Basalt's own build,
# Python and packages); newest takes each package's newest release instead (local builds and rel- releases, on another
# Python anyway), resolved again on the first build of each day (REFRESH, the UTC date from build.sh). Either way the
# installed versions are recorded in the venv, as requirements.installed.txt.
COPY requirements.txt /tmp/requirements.txt
ARG PYTHON_PINS=basalt
ARG REFRESH=unset
RUN echo "python packages: ${PYTHON_PINS}, refresh ${REFRESH}" \
 && case "${PYTHON_PINS}" in \
      basalt) cp /tmp/requirements.txt /tmp/requirements.in ;; \
      newest) sed -E 's/^([A-Za-z0-9._-]+(\[[^]]*\])?)[[:space:]]*==[^;#[:space:]]*/\1/' /tmp/requirements.txt > /tmp/requirements.in ;; \
      *) echo "PYTHON_PINS must be basalt or newest, not ${PYTHON_PINS}" >&2; exit 1 ;; \
    esac \
 && uv venv --python "${PYTHON_VERSION}" /opt/basalt/.venv \
 && uv pip install --python /opt/basalt/.venv/bin/python -r /tmp/requirements.in \
 && uv pip freeze --python /opt/basalt/.venv/bin/python > /opt/basalt/.venv/requirements.installed.txt \
 && cat /opt/basalt/.venv/requirements.installed.txt

# ---------------------------------------------------------------- builder stage
FROM ${CUDA_IMAGE} AS builder

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# source or release (see the top). The source build needs the build tools and Python for Basalt's packaging script
# (the compilers and cuobjdump, for the qwen4exp kernel-stack check, come with the devel image); the release build
# needs nothing here: its CUDA image is only where the runtime libraries come from.
ARG BASALT_FROM=source
RUN if [ "${BASALT_FROM}" = source ]; then \
        apt-get update \
     && apt-get install -y --no-install-recommends cmake ninja-build python3 \
     && rm -rf /var/lib/apt/lists/*; \
    fi

# Basalt stamps its commit with `git rev-parse --short=10 HEAD` and a dirty check (cmake/git_stamp.cmake). The source
# is a git archive of HEAD (byte-identical for a commit, so an unchanged commit keeps the compile cached), which has no
# .git: this stand-in answers those two questions with the commit build.sh archived — clean by construction — and
# refuses anything else. It exists only in this stage (and is unused by a release build: that binary is stamped).
ARG BASALT_COMMIT=unknown
RUN printf '#!/bin/sh\ncase "$*" in\n  *"rev-parse --short=10 HEAD"*) echo "%s" ;;\n  *"status --porcelain"*) ;;\n  *) echo "git stand-in: $*" >&2; exit 1 ;;\nesac\n' \
        "${BASALT_COMMIT}" > /usr/local/bin/git \
 && chmod 0755 /usr/local/bin/git

# Source build only. Models compiled into the engine (cmake -DBASALT_MODELS): "all" builds every model (as Basalt's
# release does); a semicolon list of architecture ids from Basalt's cmake/models.cmake builds only those.
ARG BASALT_MODELS=qwen4exp

# Source build only. Parallel compile jobs; empty = Ninja's default (CPU threads + 2). Lower it where the compile would
# be OOM-killed: BUILD_JOBS=8 ./build.sh.
ARG BUILD_JOBS=

# One RUN for extract, build and staging, so the build tree (GiB of objects and temporaries) never lands in a
# layer: /out holds exactly what the runtime stage copies. The source build configures and builds as Basalt's
# release workflow does (Release, no tests, the default target) and packs the tree with Basalt's own
# tools/package_release.py, so both builds stage the same layout: bin, serve without its tests, three tools, the
# profiles, draft vocabularies and bench fixtures, docs without its web-only folders, the licences.
COPY basalt.tar.gz /tmp/basalt.tar.gz
RUN set -eux; \
    mkdir -p /out/basalt; \
    case "${BASALT_FROM}" in \
      source) \
        mkdir /src; \
        tar -xzf /tmp/basalt.tar.gz -C /src; \
        cmake -S /src -B /src/build -G Ninja \
            -DCMAKE_BUILD_TYPE=Release \
            -DBUILD_TESTING=OFF \
            -DBASALT_MODELS="${BASALT_MODELS}"; \
        if [ -n "${BUILD_JOBS}" ]; then jobs="-j${BUILD_JOBS}"; else jobs=""; fi; \
        cmake --build /src/build $jobs; \
        version=$(sed -n 's/^project(basalt VERSION \([0-9.]*\).*/\1/p' /src/CMakeLists.txt | head -1); \
        case "$(uname -m)" in x86_64) platform=linux-x64 ;; aarch64) platform=linux-arm64 ;; *) exit 1 ;; esac; \
        python3 /src/tools/package_release.py --tag "v${version}" --platform "${platform}" --root /src --out /tmp/dist; \
        tar -xzf "/tmp/dist/basalt-v${version}-${platform}.tar.gz" -C /out/basalt --strip-components=1 --no-same-owner; \
        rm -rf /src /tmp/dist ;; \
      release) \
        tar -xzf /tmp/basalt.tar.gz -C /out/basalt --strip-components=1 --no-same-owner ;; \
      *) echo "BASALT_FROM must be source or release, not ${BASALT_FROM}" >&2; exit 1 ;; \
    esac; \
    rm /tmp/basalt.tar.gz; \
    test -x /out/basalt/bin/basalt; \
    mkdir /out/cuda-lib; \
    cp -L /usr/local/cuda/lib64/libcudart.so.13 \
          /usr/local/cuda/lib64/libcublas.so.13 \
          /usr/local/cuda/lib64/libcublasLt.so.13 \
          /out/cuda-lib/

# ---------------------------------------------------------------- runtime stage
FROM ${DEBIAN_IMAGE} AS runtime

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Every package at its newest fix, the base image's own included: the security archive straight from
# security.debian.org (the base lists it under its deb.debian.org CDN name; the build fails if the suite is not in
# the indexes apt loaded), then upgrade, then socat for the forwarder container, which publishes the port while the
# server's own container has no route out. No FFmpeg: Basalt loads it at run time only for video input, which is
# optional (without it the server starts with `video off` and refuses a video with the reason), and FFmpeg's libraries
# and their dependencies carried most of the image's vulnerable packages. No system Python: the venv's interpreter is
# the uv-managed CPython under /usr/local/python, from the pyvenv stage. REFRESH (build.sh passes the UTC date)
# re-runs this step — and the rest of this stage, not the compile — on the first build of each day, so a cached image
# is at most a day behind Debian's security fixes.
ARG REFRESH=unset
RUN echo "apt refresh: ${REFRESH}" \
 && sed -i 's|^URIs: http://deb\.debian\.org/debian-security$|URIs: http://security.debian.org/debian-security|' \
        /etc/apt/sources.list.d/debian.sources \
 && apt-get update \
 && codename=$(. /etc/os-release && echo "$VERSION_CODENAME") \
 && { apt-cache policy | grep -q "http://security\.debian\.org/debian-security ${codename}-security/main" \
      || { echo "no ${codename}-security from security.debian.org in the apt indexes" >&2; exit 1; }; } \
 && apt-get upgrade -y \
 && apt-get install -y --no-install-recommends \
        socat \
 && rm -rf /var/lib/apt/lists/*

# The CUDA runtime and cuBLAS the engine links, taken from the builder's toolkit — the same version the engine
# was compiled with. The driver's own libraries (libcuda and the rest) are not in the image: the NVIDIA CDI
# device (nvidia.com/gpu=all) mounts the host's at run time.
COPY --from=builder /out/cuda-lib/ /usr/local/lib/basalt-cuda/
RUN echo /usr/local/lib/basalt-cuda > /etc/ld.so.conf.d/basalt-cuda.conf && ldconfig

# The server's venv and the CPython it points at, at the paths the pyvenv stage built them at: the venv's own
# scripts and symlinks name those paths absolutely.
COPY --from=pyvenv /usr/local/python /usr/local/python
COPY --from=pyvenv /opt/basalt/.venv /opt/basalt/.venv

# HOME holds only .cache/basalt (the read-write mount: engine logs, the conversation disk cache, the token
# totals). Mode 1777 so the server can run as the host user's id (UserNS=keep-id), whatever that id is.
RUN mkdir -p /home/basalt/.cache/basalt /models \
 && chmod 1777 /home/basalt /home/basalt/.cache /home/basalt/.cache/basalt
COPY basalt-health /usr/local/bin/basalt-health

ENV PATH=/opt/basalt/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    HOME=/home/basalt \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1

# The Basalt tree (Basalt's release layout). It changes with every Basalt commit, so it comes after the stable
# layers; it merges into /opt/basalt beside the venv.
COPY --from=builder /out/basalt/ /opt/basalt/
RUN /opt/basalt/.venv/bin/python -m compileall -q /opt/basalt/serve /opt/basalt/tools

# Every library each executable links must resolve in this image.
RUN set -eux; \
    missing=$(ldd /opt/basalt/bin/* | grep 'not found' || true); \
    [ -z "$missing" ] || { echo "unresolved libraries: $missing" >&2; exit 1; }

ARG BASALT_VERSION=unknown
ARG BASALT_COMMIT=unknown
# The image's own identity is this packaging repository's: version (the release tag, gh-vX.Y.Z_basalt-vA.B.C or
# rel-vX.Y.Z_basalt-<commit>, or `git describe` for a plain local build), revision (its commit) and source (the
# registry links the package to it). The Basalt it carries is named by
# the com.devitops.basalt.* labels; url points to upstream Basalt.
ARG IMAGE_VERSION=unknown
ARG IMAGE_REVISION=unknown
ARG IMAGE_SOURCE=https://github.com/devitops-com/basalt-podman
# podman's layer cache keys a LABEL step on its text, not on the argument values in it (a RUN step keys on them):
# this no-op RUN makes new values rebuild the labels instead of reusing a cached step with the old ones.
RUN : "${BASALT_VERSION} ${BASALT_COMMIT} ${IMAGE_VERSION} ${IMAGE_REVISION} ${IMAGE_SOURCE}"
LABEL org.opencontainers.image.title="basalt" \
      org.opencontainers.image.description="Basalt LLM inference server for NVIDIA Blackwell" \
      org.opencontainers.image.version="${IMAGE_VERSION}" \
      org.opencontainers.image.revision="${IMAGE_REVISION}" \
      org.opencontainers.image.source="${IMAGE_SOURCE}" \
      org.opencontainers.image.url="https://github.com/jesdga95/basalt" \
      org.opencontainers.image.licenses="MIT" \
      com.devitops.basalt.version="${BASALT_VERSION}" \
      com.devitops.basalt.commit="${BASALT_COMMIT}"

# Not root by default: a plain `podman run` gets nobody; the Quadlet unit runs the server as the host user's id
# (UserNS=keep-id with User=<uid>:<gid>) so the cache mount's files stay the user's own.
USER 65534:65534
WORKDIR /opt/basalt
EXPOSE 8080
ENTRYPOINT ["basalt"]
CMD ["serve", "--config", "/models/basalt_config.json", "--host", "0.0.0.0", "--port", "8080", \
     "--totals-file", "/home/basalt/.cache/basalt/basalt_config.totals.json"]
