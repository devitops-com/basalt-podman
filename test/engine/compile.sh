#!/bin/bash
# In the compile image (test/engine.sh starts it): /src is a clean clone of one Basalt commit, /logs takes the logs.
# Configures the tree as the image under test had its programs configured (the arguments are those flags), with the
# tests on, builds everything, and writes the list of the tests and the version of the cmake that wrote the build tree
# (the test image gets the ctest of that version). Nothing is written into /src but build/ and bin/, which git
# ignores: the tree stays the commit, and Basalt's stamp says so.
set -uo pipefail

cmake -S /src -B /src/build -G Ninja -DBUILD_TESTING=ON "$@" > /logs/configure.log 2>&1 || {
    tail -30 /logs/configure.log
    echo "compile.sh: cmake could not configure the tree (configure.log)" >&2
    exit 1
}
cmake --build /src/build -j "${JOBS:-$(nproc)}" > /logs/build.log 2>&1 || {
    grep -m 3 -A 12 '^FAILED' /logs/build.log
    echo "compile.sh: the build failed (build.log)" >&2
    exit 1
}
ctest --test-dir /src/build --show-only=json-v1 > /logs/tests.json || {
    echo "compile.sh: ctest cannot list the tests" >&2
    exit 1
}
cmake --version | sed -n 's/^cmake version //p' > /logs/cmake-version
