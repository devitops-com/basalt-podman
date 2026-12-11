# Basalt runtime image, built in three stages from a git archive of the Basalt checkout's HEAD (staged by
# build.sh) and the versions pinned below. Nothing from the build host goes in: no host binaries, no host CUDA
# libraries, no host uv. It is pinned, not bit-for-bit reproducible: the bases are tags (build.sh records nothing
# more; the release workflow records their digests), the apt packages are whatever the distributions serve at build
# time, and nvcc output differs between builds of the same commit.
#
#   pyvenv    installs the pinned uv release (checksum-verified against the release's .sha256 asset), the CPython
#             it manages, and the server's venv (first, so a network failure stops the build before the compile)
#   builder   compiles the engine in the pinned CUDA devel image (cmake + ninja; sm_120 on x86-64) and stages the
#             release tree and the CUDA runtime libraries the engine links into /out
#   runtime   Debian slim: FFmpeg for video input, socat for the forwarder container, the Basalt tree, the venv,
#             the health check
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

# CPython 3.14.10 is this project's choice for the server's venv (Basalt itself supports 3.12+ and tests 3.12).
ARG PYTHON_VERSION=3.14.10
RUN uv python install "${PYTHON_VERSION}"

COPY requirements.txt /tmp/requirements.txt
RUN uv venv --python "${PYTHON_VERSION}" /opt/basalt/.venv \
 && uv pip install --python /opt/basalt/.venv/bin/python -r /tmp/requirements.txt

# ---------------------------------------------------------------- builder stage
FROM ${CUDA_IMAGE} AS builder

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# The build tools; the compilers and cuobjdump (the qwen4exp kernel-stack check) come with the devel image.
RUN apt-get update \
 && apt-get install -y --no-install-recommends cmake ninja-build \
 && rm -rf /var/lib/apt/lists/*

# Basalt stamps its commit with `git rev-parse --short=10 HEAD` and a dirty check (cmake/git_stamp.cmake). The source
# is a git archive of HEAD (byte-identical for a commit, so an unchanged commit keeps the compile cached), which has no
# .git: this stand-in answers those two questions with the commit build.sh archived — clean by construction — and
# refuses anything else. It exists only in this stage.
ARG BASALT_COMMIT=unknown
RUN printf '#!/bin/sh\ncase "$*" in\n  *"rev-parse --short=10 HEAD"*) echo "%s" ;;\n  *"status --porcelain"*) ;;\n  *) echo "git stand-in: $*" >&2; exit 1 ;;\nesac\n' \
        "${BASALT_COMMIT}" > /usr/local/bin/git \
 && chmod 0755 /usr/local/bin/git

# Models compiled into the engine (cmake -DBASALT_MODELS): "all" builds every model; a semicolon list of
# architecture ids from Basalt's cmake/models.cmake builds only those. Only the three release executables are
# built — the test suite stays out.
ARG BASALT_MODELS=qwen4exp

# Parallel compile jobs; empty = Ninja's default (CPU threads + 2). Lower it where the compile would be OOM-killed:
# BUILD_JOBS=8 ./build.sh.
ARG BUILD_JOBS=

# One RUN for extract, build and staging, so the build tree (GiB of objects and temporaries) never lands in a
# layer: /out holds exactly what the runtime stage copies. The staged tree is what Basalt's release archive holds
# (tools/package_release.py): bin, serve without its tests, tools, data, docs without its web-only folders.
COPY basalt-src.tar.gz /tmp/basalt-src.tar.gz
RUN set -eux; \
    mkdir /src; \
    tar -xzf /tmp/basalt-src.tar.gz -C /src; \
    rm /tmp/basalt-src.tar.gz; \
    cmake -S /src -B /src/build -G Ninja \
        -DCMAKE_BUILD_TYPE=Release \
        -DBASALT_MODELS="${BASALT_MODELS}"; \
    if [ -n "${BUILD_JOBS}" ]; then jobs="-j${BUILD_JOBS}"; else jobs=""; fi; \
    cmake --build /src/build $jobs --target basalt basalt-bench basalt-vision; \
    mkdir -p /out; \
    cp -a /src/bin /src/serve /src/tools /src/data /out/; \
    rm -rf /out/serve/tests; \
    tar -C /src -cf - --exclude=docs/img --exclude=docs/community --exclude=docs/assets docs | tar -C /out -xf -; \
    cp /src/requirements.txt /src/LICENSE /src/THIRD_PARTY_LICENSES /out/; \
    mkdir /out/cuda-lib; \
    cp -L /usr/local/cuda/lib64/libcudart.so.13 \
          /usr/local/cuda/lib64/libcublas.so.13 \
          /usr/local/cuda/lib64/libcublasLt.so.13 \
          /out/cuda-lib/; \
    rm -rf /src

# ---------------------------------------------------------------- runtime stage
FROM ${DEBIAN_IMAGE} AS runtime

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# FFmpeg 7 (Basalt loads FFmpeg 6, 7 or 8 at run time) for video input; socat for the forwarder container, which
# publishes the port while the server's own container has no route out. No system Python: the venv's interpreter
# is the uv-managed CPython under /usr/local/python, copied from the pyvenv stage. Security updates of these and of
# the base arrive with a newer base: build with PULL=newer from time to time.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        socat libavcodec61 libavformat61 libavutil59 libswscale8 \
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

# The runtime tree. It changes with every commit, so it comes after the stable layers. One COPY per tree: with
# several directory sources and one destination, buildah would merge their CONTENTS flat into it.
COPY --from=builder /out/bin /opt/basalt/bin
COPY --from=builder /out/serve/ /opt/basalt/serve/
COPY --from=builder /out/tools/ /opt/basalt/tools/
COPY --from=builder /out/data/ /opt/basalt/data/
COPY --from=builder /out/docs/ /opt/basalt/docs/
COPY --from=builder /out/requirements.txt /out/LICENSE /out/THIRD_PARTY_LICENSES /opt/basalt/
RUN /opt/basalt/.venv/bin/python -m compileall -q /opt/basalt/serve /opt/basalt/tools

# Every library the three executables link must resolve in this image.
RUN set -eux; \
    missing=$(ldd /opt/basalt/bin/basalt /opt/basalt/bin/basalt-vision /opt/basalt/bin/basalt-bench \
              | grep 'not found' || true); \
    [ -z "$missing" ] || { echo "unresolved libraries: $missing" >&2; exit 1; }

ARG BASALT_VERSION=unknown
ARG BASALT_COMMIT=unknown
# source is this packaging repository (the registry links the package to it); url is upstream Basalt, whose commit
# the revision label names.
ARG IMAGE_SOURCE=https://github.com/devitops-com/basalt-podman
LABEL org.opencontainers.image.title="basalt" \
      org.opencontainers.image.description="Basalt LLM inference server for NVIDIA Blackwell" \
      org.opencontainers.image.version="${BASALT_VERSION}" \
      org.opencontainers.image.revision="${BASALT_COMMIT}" \
      org.opencontainers.image.source="${IMAGE_SOURCE}" \
      org.opencontainers.image.url="https://github.com/jesdga95/basalt" \
      org.opencontainers.image.licenses="MIT"

# Not root by default: a plain `podman run` gets nobody; the Quadlet unit runs the server as the host user's id
# (UserNS=keep-id with User=<uid>:<gid>) so the cache mount's files stay the user's own.
USER 65534:65534
WORKDIR /opt/basalt
EXPOSE 8080
ENTRYPOINT ["basalt"]
CMD ["serve", "--config", "/models/basalt_config.json", "--host", "0.0.0.0", "--port", "8080", \
     "--totals-file", "/home/basalt/.cache/basalt/basalt_config.totals.json"]
