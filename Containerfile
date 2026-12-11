# Basalt runtime image: three stages, fully reproducible. The only inputs are a git archive of the Basalt commit
# the image is labelled with (staged by build.sh) and the versions pinned below — nothing from the build host
# goes in: no host binaries, no host CUDA libraries, no host uv.
#
#   builder   compiles the engine in the pinned CUDA devel image (cmake + ninja; sm_120 by default) and stages
#             the release tree and the CUDA runtime libraries the engine links into /out
#   pyvenv    installs the pinned uv release (checksum-verified against the release's .sha256 asset), the CPython
#             it manages, and the server's venv
#   runtime   Debian slim: FFmpeg for video input, socat for the forwarder container, the Basalt tree, the venv,
#             the health check
#
# The install root is /opt/basalt: a Basalt binary takes the directory above bin/ as its root, reads data/profiles
# there, runs the server with <root>/.venv/bin/python and finds basalt-vision beside itself.
# Models and the config are not in the image: they are mounted read-only at /models at run time.
#
# Layer order matters for rebuilds over a slow link: the base packages, the CUDA libraries and the venv come first
# and stay cached; the Basalt tree and the version labels (which change with every commit) come last. The builder
# holds no state between builds, so every source change recompiles the engine from scratch — that is the price of
# hermeticity.
#
# The engine binary reports commit=unknown inside the image (git_stamp finds no .git to read); the commit lives in
# the image's revision label.

ARG DEBIAN_IMAGE=docker.io/library/debian:trixie-slim
ARG CUDA_IMAGE=nvidia/cuda:13.1.2-devel-ubuntu24.04

# ---------------------------------------------------------------- builder stage
FROM ${CUDA_IMAGE} AS builder

# Models compiled into the engine (cmake -DBASALT_MODELS): "all" builds every model; a semicolon list of
# architecture ids from Basalt's cmake/models.cmake builds only those. Only the three release executables are
# built — the test suite stays out.
ARG BASALT_MODELS=qwen4exp

# Parallel compile jobs; empty = Ninja's default (one job per CPU thread). Lower it where the compile would be
# OOM-killed: BUILD_JOBS=8 ./build.sh.
ARG BUILD_JOBS=

# The CUDA toolkit's build tools; the compilers and cuobjdump (the qwen4exp kernel-stack check) come with the
# devel image. git is not needed: the stamp falls back to "unknown" without a repository.
RUN apt-get update \
 && apt-get install -y --no-install-recommends cmake ninja-build \
 && rm -rf /var/lib/apt/lists/*

# One RUN for extract, build and staging, so the build tree (GiB of objects and temporaries) never lands in a
# layer: /out holds exactly what the runtime stages copy.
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
    cp /src/requirements.txt /src/LICENSE /src/THIRD_PARTY_LICENSES /out/; \
    mkdir /out/cuda-lib; \
    cp -L /usr/local/cuda/targets/x86_64-linux/lib/libcudart.so.13 \
          /usr/local/cuda/targets/x86_64-linux/lib/libcublas.so.13 \
          /usr/local/cuda/targets/x86_64-linux/lib/libcublasLt.so.13 \
          /out/cuda-lib/; \
    rm -rf /src

# ---------------------------------------------------------------- pyvenv stage
FROM ${DEBIAN_IMAGE} AS pyvenv

# The pinned toolchain. The runtime needs neither the uv binary nor these env vars — only the venv and the
# interpreter it points at, which the runtime stage copies out at the same absolute paths.
ARG UV_VERSION=0.13.13
ARG UV_TARGET=x86_64-unknown-linux-gnu
ARG PYTHON_VERSION=3.14.10

# The slim base has no curl or tar; both are build-time only and stay out of the runtime image.
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl tar gzip \
 && rm -rf /var/lib/apt/lists/*

# uv from its GitHub release, verified against the checksum asset published beside the tarball.
RUN set -eux; \
    cd /tmp; \
    curl -fsSLO "https://github.com/astral-sh/uv/releases/download/${UV_VERSION}/uv-${UV_TARGET}.tar.gz"; \
    curl -fsSLO "https://github.com/astral-sh/uv/releases/download/${UV_VERSION}/uv-${UV_TARGET}.tar.gz.sha256"; \
    sha256sum -c "uv-${UV_TARGET}.tar.gz.sha256"; \
    tar -xzf "uv-${UV_TARGET}.tar.gz" -C /tmp; \
    install -m 0755 "/tmp/uv-${UV_TARGET}/uv" /usr/local/bin/uv; \
    rm -rf /tmp/uv-*

ENV UV_PYTHON_INSTALL_DIR=/usr/local/python \
    UV_PYTHON_PREFERENCE=only-managed \
    UV_COMPILE_BYTECODE=1 \
    UV_NO_CACHE=1

RUN uv python install "${PYTHON_VERSION}"

COPY requirements.txt /tmp/requirements.txt
RUN uv venv --python "${PYTHON_VERSION}" /opt/basalt/.venv \
 && uv pip install --python /opt/basalt/.venv/bin/python -r /tmp/requirements.txt

# ---------------------------------------------------------------- runtime stage
FROM ${DEBIAN_IMAGE} AS runtime

# FFmpeg 7 (Basalt loads FFmpeg 6, 7 or 8 at run time) for video input; socat for the forwarder container, which
# publishes the port while the server's own container has no route out. No system Python: the venv's interpreter
# is the uv-managed CPython under /usr/local/python, copied from the pyvenv stage.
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

# The runtime tree: the executables, the server and the tools it imports, the data/ the engine reads, the pinned
# requirements and the licences. This changes with every commit, so it comes after the stable layers.
# One COPY per tree: with several directory sources and one destination, buildah would merge their CONTENTS
# flat into it (serve/ and tools/ would collide file by file) instead of nesting each under its own name.
COPY --from=builder /out/bin /opt/basalt/bin
COPY --from=builder /out/serve/ /opt/basalt/serve/
COPY --from=builder /out/tools/ /opt/basalt/tools/
COPY --from=builder /out/data/ /opt/basalt/data/
COPY --from=builder /out/requirements.txt /out/LICENSE /out/THIRD_PARTY_LICENSES /opt/basalt/
RUN /opt/basalt/.venv/bin/python -m compileall -q /opt/basalt/serve /opt/basalt/tools

# Every library the server and the vision sidecar link must resolve in this image.
RUN set -eux; \
    missing=$(ldd /opt/basalt/bin/basalt /opt/basalt/bin/basalt-vision | grep 'not found' || true); \
    [ -z "$missing" ] || { echo "unresolved libraries: $missing" >&2; exit 1; }

ARG BASALT_VERSION=unknown
ARG BASALT_COMMIT=unknown
LABEL org.opencontainers.image.title="basalt" \
      org.opencontainers.image.description="Basalt LLM inference server for NVIDIA Blackwell" \
      org.opencontainers.image.version="${BASALT_VERSION}" \
      org.opencontainers.image.revision="${BASALT_COMMIT}" \
      org.opencontainers.image.source="https://github.com/jesdga95/basalt" \
      org.opencontainers.image.licenses="MIT"

WORKDIR /opt/basalt
EXPOSE 8080
ENTRYPOINT ["basalt"]
CMD ["serve", "--config", "/models/basalt_config.json", "--host", "0.0.0.0", "--port", "8080", \
     "--totals-file", "/home/basalt/.cache/basalt/basalt_config.totals.json"]