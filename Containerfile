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
#             it manages, and the server's venv from Basalt's own list of its packages: what uv.lock pins (Basalt
#             0.8.0 and later), or requirements.txt (before) with its exact pins (release builds) or each of its
#             packages at the newest release (source builds, PYTHON_PINS=newest)
#   builder   source: compiles the engine (cmake + ninja; sm_120 on x86-64) and packages it with Basalt's script;
#             release: unpacks the archive. Then stages the tree and the CUDA libraries the engine needs (from this
#             stage's CUDA image) into /out
#   rootfs    lays out the writable HOME, /models and the CUDA libraries for the runtime
#   runtime   distroless (no shell, no package manager): the Basalt tree, the venv, the health check. No FFmpeg:
#             Basalt's video input is optional and stays off (see the rootfs stage)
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
ARG DISTROLESS_IMAGE=gcr.io/distroless/cc-debian13:latest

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

# Basalt's list of the server's packages, staged by build.sh as python/, pins every package exactly. basalt installs
# those pins (a gh- release: Basalt's own build, Python and packages); newest takes each package's newest release
# instead (local builds and rel- releases, on another Python anyway), resolved again on the first build of each day
# (REFRESH, the UTC date from build.sh).
#
#   pyproject.toml and uv.lock (Basalt 0.8.0 and later): `basalt serve` first checks that the venv holds exactly what
#     /opt/basalt/uv.lock pins and does not start otherwise, so the venv is the one `uv sync --locked` makes, as
#     Basalt's own build makes it (the project's packages, no dependency group; --locked also fails on a uv.lock that
#     does not match its pyproject.toml). newest resolves the lock again first, for this image's Python alone (one
#     version of each package; a range of Pythons can give two): the pins go, `uv lock --upgrade` takes the newest
#     releases, and each package is pinned again in pyproject.toml at the version it got, as Basalt keeps the file
#     (its tests compare the two). That pyproject.toml and uv.lock go to /opt/basalt-lock, for the runtime stage to
#     put over the tree's; the directory stays empty otherwise.
#   requirements.txt (before 0.8.0): newest installs the list without its pins.
#
# Either way the installed versions are recorded in the venv, as requirements.installed.txt.
COPY python/ /opt/basalt/
ARG PYTHON_PINS=basalt
ARG REFRESH=unset
RUN set -eu; \
    echo "python packages: ${PYTHON_PINS}, refresh ${REFRESH}"; \
    case "${PYTHON_PINS}" in basalt|newest) ;; *) echo "PYTHON_PINS must be basalt or newest, not ${PYTHON_PINS}" >&2; exit 1 ;; esac; \
    mkdir /opt/basalt-lock; \
    if [ -f /opt/basalt/uv.lock ]; then \
        if [ "${PYTHON_PINS}" = newest ]; then \
            python_minor=$(echo "${PYTHON_VERSION}" | cut -d. -f1,2); \
            sed -E -i -e 's/^([[:space:]]*"[A-Za-z0-9._-]+(\[[^]]*\])?)[[:space:]]*==[^";[:space:]]*/\1/' \
                      -e "s/^requires-python[[:space:]]*=.*/requires-python = \"==${python_minor}.*\"/" /opt/basalt/pyproject.toml; \
            uv lock --project /opt/basalt --upgrade --python "${PYTHON_VERSION}"; \
            uv export --project /opt/basalt --frozen --all-groups --no-emit-project --no-hashes --no-header --no-annotate \
                | sed -n -E 's/^([A-Za-z0-9._-]+)==([^ ;]+).*/\1 \2/p' > /tmp/locked.txt; \
            while read -r name version; do \
                sed -E -i "s/^([[:space:]]*\"${name//-/[-_.]}(\[[^]]*\])?)([[:space:]]*;[^\"]*)?\"/\1==${version}\3\"/I" /opt/basalt/pyproject.toml; \
            done < /tmp/locked.txt; \
            uv lock --project /opt/basalt --python "${PYTHON_VERSION}"; \
            cp /opt/basalt/pyproject.toml /opt/basalt/uv.lock /opt/basalt-lock/; \
            cat /opt/basalt/pyproject.toml; \
        fi; \
        uv sync --project /opt/basalt --locked --no-default-groups --python "${PYTHON_VERSION}"; \
    else \
        case "${PYTHON_PINS}" in \
          basalt) cp /opt/basalt/requirements.txt /tmp/requirements.in ;; \
          newest) sed -E 's/^([A-Za-z0-9._-]+(\[[^]]*\])?)[[:space:]]*==[^;#[:space:]]*/\1/' /opt/basalt/requirements.txt > /tmp/requirements.in ;; \
        esac; \
        uv venv --python "${PYTHON_VERSION}" /opt/basalt/.venv; \
        uv pip install --python /opt/basalt/.venv/bin/python -r /tmp/requirements.in; \
    fi; \
    uv pip freeze --python /opt/basalt/.venv/bin/python > /opt/basalt/.venv/requirements.installed.txt; \
    cat /opt/basalt/.venv/requirements.installed.txt

# The uv-managed CPython ships pip (in its own site-packages, and a wheel of it for ensurepip), but nothing here uses
# it: uv built the venv, the venv has no pip, and the container installs no packages. pip also vendors libraries of
# its own, an old setuptools (pkg_resources) among them, which scanners report; so it goes.
RUN set -eux; \
    for d in /usr/local/python/cpython-*/; do \
        [ -L "${d%/}" ] && continue; \
        rm -rf "$d"lib/python3.*/site-packages/pip "$d"lib/python3.*/site-packages/pip-*.dist-info \
               "$d"lib/python3.*/ensurepip/_bundled "$d"bin/pip "$d"bin/pip3 "$d"bin/pip3.*; \
    done; \
    ! /opt/basalt/.venv/bin/python -c "import pip" 2> /dev/null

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
# release workflow does (Release, no tests, the default target; from 0.8.0 on also without the Python environment
# Basalt's build would make in the source tree with a uv of its own, which is the pyvenv stage's work here, and
# without the build's CUDA folder as the programs' RUNPATH; a Basalt before 0.8.0 does not know these two options, and
# cmake says so in a warning) and packs the tree with Basalt's own
# tools/package_release.py, so both builds stage the same layout: bin, serve without its tests, three tools, the
# profiles, draft vocabularies and bench fixtures, docs without its web-only folders, the licences.
#
# The CUDA libraries: cuBLAS always (linked by Basalt before 0.8.0; from 0.8.0 on the engine loads it by name on first
# use). The CUDA runtime only when a program links it: from 0.8.0 on it is inside the programs. (ldd may fail on a
# file that is no program; a library it leaves out is found missing by the image check at the end.)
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
            -DBASALT_PYTHON_ENV=OFF \
            -DBASALT_CUDA_RUNPATH=OFF \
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
    cp -L /usr/local/cuda/lib64/libcublas.so.13 \
          /usr/local/cuda/lib64/libcublasLt.so.13 \
          /out/cuda-lib/; \
    linked=$(for exe in /out/basalt/bin/*; do ldd "$exe" || true; done); \
    case "$linked" in *libcudart.so.13*) cp -L /usr/local/cuda/lib64/libcudart.so.13 /out/cuda-lib/ ;; esac; \
    ls -l /out/cuda-lib

# ---------------------------------------------------------------- rootfs stage
FROM ${DEBIAN_IMAGE} AS rootfs

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# The runtime is distroless: Debian's libc, libgcc, libstdc++, OpenSSL, zlib, zstd, CA certificates and time zones, and
# no shell, no package manager, no other tool, no Debian package beyond those (the API's port is published by podman,
# no forwarder runs in this image). This stage lays out what it adds besides the copies in the runtime stage: the
# writable HOME (mode 1777, so the server can run as the host user's id, whatever that id is) and the /models mount
# point, and the CUDA libraries the engine needs (cuBLAS, and the CUDA runtime where it is linked: see the builder
# stage), from the builder's CUDA image, in the multiarch library directory: the dynamic loader searches it by default,
# for a linked library and for one loaded by name alike, and distroless has no ldconfig. The driver's own libraries
# (libcuda and the rest) are not in the image: the NVIDIA CDI device (nvidia.com/gpu=all) mounts the host's at run
# time. No FFmpeg: Basalt loads it at run time only for its optional video input (without it the server starts with
# `video off` and refuses a video with the reason).
COPY --from=builder /out/cuda-lib/ /tmp/cuda-lib/
RUN libdir=$(echo /usr/lib/*-linux-gnu) \
 && mkdir -p "/rootfs${libdir}" /rootfs/home/basalt/.cache/basalt /rootfs/models \
 && cp -a /tmp/cuda-lib/. "/rootfs${libdir}/" \
 && chmod 1777 /rootfs/home/basalt /rootfs/home/basalt/.cache /rootfs/home/basalt/.cache/basalt

# ---------------------------------------------------------------- runtime stage
FROM ${DISTROLESS_IMAGE} AS runtime

COPY --from=rootfs /rootfs/ /

# The server's venv and the CPython it points at, at the paths the pyvenv stage built them at: the venv's own
# scripts and symlinks name those paths absolutely.
COPY --from=pyvenv /usr/local/python /usr/local/python
COPY --from=pyvenv /opt/basalt/.venv /opt/basalt/.venv
COPY basalt-health /usr/local/bin/basalt-health

# HOME holds only .cache/basalt (the read-write mount: engine logs, the conversation disk cache, the token totals),
# mode 1777 (from the rootfs stage) so the server can run as the host user's id (UserNS=keep-id), whatever that id is.
ENV PATH=/opt/basalt/bin:/usr/local/bin:/usr/bin:/bin \
    HOME=/home/basalt \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1

# The Basalt tree (Basalt's release layout). It changes with every Basalt commit, so it comes after the stable
# layers; it merges into /opt/basalt beside the venv. No shell here: every RUN is in exec form.
COPY --from=builder /out/basalt/ /opt/basalt/
# Where the pyvenv stage resolved Basalt's uv.lock again (the newest packages), its pyproject.toml and uv.lock over the
# tree's: `basalt serve` checks the venv against /opt/basalt/uv.lock. Nothing otherwise (the tree's own are the ones
# installed, or there is a requirements.txt and no check).
COPY --from=pyvenv /opt/basalt-lock/ /opt/basalt/
RUN ["/opt/basalt/.venv/bin/python", "-I", "-m", "compileall", "-q", "/opt/basalt/serve", "/opt/basalt/tools"]

# This image, checked (image-check.py): every library each executable links resolves, cuBLAS loads by name, the engine
# starts, and the venv imports every package Basalt lists, at the versions uv.lock pins where Basalt has one (and
# pyproject.toml pins the same).
COPY image-check.py /tmp/image-check.py
RUN ["/opt/basalt/.venv/bin/python", "-I", "/tmp/image-check.py"]

ARG BASALT_VERSION=unknown
ARG BASALT_COMMIT=unknown
# The image's own identity is this packaging repository's: version (the release tag, gh-vX.Y.Z_basalt-vA.B.C or
# rel-vX.Y.Z_basalt-<commit>, or `git describe` for a plain local build), revision (its commit) and source (the
# registry links the package to it). The Basalt it carries is named by the com.devitops.basalt.* labels; url points
# to upstream Basalt.
ARG IMAGE_VERSION=unknown
ARG IMAGE_REVISION=unknown
ARG IMAGE_SOURCE=https://github.com/devitops-com/basalt-podman
# podman's layer cache keys a LABEL step on its text, not on the argument values in it (a RUN step keys on them):
# this no-op RUN makes new values rebuild the labels instead of reusing a cached step with the old ones.
RUN ["/opt/basalt/.venv/bin/python", "-I", "-c", "pass"]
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

# ---------------------------------------------------------------- testtools stage
# For the test stage alone (a build of the image skips it): the two programs some of Basalt's server tests start, and
# skip when they are missing, as they are in the distroless runtime. Node.js runs the console page's scripts: the
# official build from nodejs.org, verified against the SHASUMS256.txt published beside it; one program, which needs
# the C and C++ libraries the runtime has and libatomic, which it lacks: Debian's, from the GCC release the runtime's
# libstdc++ is of (on x86-64; untested elsewhere). openssl makes a throwaway certificate for a TLS test: Debian's
# program, on the libssl and libcrypto the runtime already has. `openssl req` needs a configuration file, and the
# runtime has none; in OpenSSL's own place for it the Python under test would read it too, and so run with a
# configuration the image lacks. So Debian's openssl.cnf sits beside the program, out of that place, and the openssl
# on the PATH is a few lines that start the program with OPENSSL_CONF set to it.
FROM ${DEBIAN_IMAGE} AS testtools

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl libatomic1 openssl xz-utils \
 && rm -rf /var/lib/apt/lists/*

ARG NODE_VERSION=26.15.0
ARG NODE_TARGET=linux-x64
RUN set -eux; \
    node="node-v${NODE_VERSION}-${NODE_TARGET}"; \
    base="https://nodejs.org/dist/v${NODE_VERSION}"; \
    curl -fsSL --retry 3 -o "/tmp/$node.tar.xz" "$base/$node.tar.xz"; \
    curl -fsSL --retry 3 -o /tmp/SHASUMS256.txt "$base/SHASUMS256.txt"; \
    echo "$(sed -n "s/  $node\.tar\.xz\$//p" /tmp/SHASUMS256.txt)  /tmp/$node.tar.xz" | sha256sum -c -; \
    tar -xJf "/tmp/$node.tar.xz" -C /tmp "$node/bin/node"; \
    install -D -m 0755 "/tmp/$node/bin/node" /out/usr/local/bin/node; \
    ldd /out/usr/local/bin/node; \
    libdir=$(echo /usr/lib/*-linux-gnu); \
    install -D -m 0644 "$libdir/libatomic.so.1" "/out$libdir/libatomic.so.1"; \
    install -D -m 0755 /usr/bin/openssl /out/usr/local/lib/test-openssl/openssl; \
    install -D -m 0644 /etc/ssl/openssl.cnf /out/usr/local/lib/test-openssl/openssl.cnf; \
    printf '%s\n' '#!/opt/basalt/.venv/bin/python -I' 'import os, sys' \
        'os.environ["OPENSSL_CONF"] = "/usr/local/lib/test-openssl/openssl.cnf"' \
        'os.execv("/usr/local/lib/test-openssl/openssl", ["openssl", *sys.argv[1:]])' > /out/usr/local/bin/openssl; \
    chmod 0755 /out/usr/local/bin/openssl; \
    rm -rf /tmp/node-* /tmp/SHASUMS256.txt

# ---------------------------------------------------------------- test stage
# Not the image: the runtime above plus what Basalt's CI runs its server tests with (pytest, pytest-xdist, and
# safetensors for its quality-suite tests; .github/workflows/ci.yml: pytest serve/tests -n auto --dist worksteal),
# installed with the pinned uv into a copy of the venv's layer, and the testtools stage's Node.js and openssl, each
# started once here by name, as the tests find them (openssl also for a certificate, as its test asks), so that one
# that cannot run fails this build instead of failing or skipping its tests. release.sh
# builds it (TARGET=test ./build.sh, as <image>-test) on top of the release image and runs the tests in it; the release
# image never holds any of it.
FROM runtime AS test
USER 0:0
COPY --from=pyvenv /usr/local/bin/uv /usr/local/bin/uv
ENV UV_NO_CACHE=1
RUN ["/usr/local/bin/uv", "pip", "install", "--python", "/opt/basalt/.venv/bin/python", "pytest", "pytest-xdist", "safetensors"]
COPY --from=testtools /out/ /
RUN ["/opt/basalt/.venv/bin/python", "-I", "-c", "import subprocess; subprocess.run(['node', '--version'], check=True); subprocess.run(['openssl', 'version'], check=True); subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1', '-subj', '/CN=check', '-addext', 'subjectAltName=DNS:check', '-keyout', '/dev/null', '-out', '/dev/null'], check=True, stderr=subprocess.DEVNULL)"]
USER 65534:65534
ENTRYPOINT ["/opt/basalt/.venv/bin/python", "-m", "pytest"]
CMD ["serve/tests", "-n", "auto", "--dist", "worksteal", "-q", "-p", "no:cacheprovider"]
