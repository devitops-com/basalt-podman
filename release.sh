#!/bin/bash
# release.sh: make a release of this image, or install one. A release tag names both versions: this repository's
# packaging version vX.Y.Z (a git tag on one commit, bumped by hand when the packaging changes) and the Basalt inside.
#
#   ./release.sh publish vX.Y.Z [--basalt-release vA.B.C] [--install] [--yes]
#       gh-vX.Y.Z_basalt-vA.B.C, built on GitHub from Basalt's official release archive (default: Basalt's newest
#       release) by .github/workflows/release.yml: scanned, attested, pushed to ghcr.io/<owner>/basalt, released on
#       GitHub with the files an installation runs. A new vX.Y.Z (newer than every one so far) is tagged on main's HEAD
#       and the tag pushed first; an existing one is released as tagged. The workflow is started on that tag, so that
#       the release is made by and of that version alone, whatever main holds. Follows the run to the end (Ctrl-C
#       stops the following, not the run), and pushes main then, so that the documents on GitHub never describe a
#       version whose release is not out; --install then installs the release here. The same workflow looks daily, and
#       releases the newest vX.Y.Z around each new Basalt release by itself.
#   ./release.sh local vX.Y.Z [--yes]
#       rel-vX.Y.Z_basalt-<commit>, compiled here by build.sh from the Basalt checkout's HEAD ($BASALT_SRC, default
#       ~/git/basalt: a clone of a Basalt fork; clean, and pushed to the main of its origin on GitHub), tested (Basalt's
#       server tests and its engine tests, both halves, in the image and on this machine's card: a failed test
#       stops the release, but for an engine test whose failure has been analysed and found not to matter to a
#       user of the image (its record is in test/noncritical, and the release notes name it);
#       the basalt service here stops for the GPU half), with Debian's newest fixes and each Python package Basalt
#       lists at its newest release as of now (a fresh refresh, whatever the day's cache holds; from Basalt 0.8.0 on
#       with its uv.lock resolved again for them, which the image carries in place of Basalt's); pushed to
#       ghcr.io/<owner>/basalt (not attested, :latest untouched), tagged in git (vX.Y.Z too when
#       new) with the tags pushed, and installed here from its release. A new vX.Y.Z is tagged on main's HEAD; an
#       existing one needs HEAD to be that commit. rel- releases keep up with Basalt's main and with security fixes:
#       released again with the same two commits (to take new fixes), the tag gets a rebuild number, -2, -3, ...
#       Also a GitHub pre-release (so "Latest" stays on gh-) with the files an installation runs, the image's digest,
#       its SBOM and its fixable findings (Syft and Trivy, run here with the release workflow's pinned images).
#   ./release.sh dry-run [--basalt-release vA.B.C] [--branch NAME] [--yes]
#       The GitHub build and scans of a branch as pushed (default main), around a Basalt release; publishes nothing.
#   ./release.sh install [gh-vX.Y.Z_basalt-vA.B.C | latest]
#       Verify a gh- release (the build provenance of its get.sh and of the image that names, and the image's SBOM
#       attestation), then run that get.sh, which pulls the image and switches the units to it, keeping the saved
#       install options. Nothing of this checkout is installed.
#
# Needs git and gh (logged in; allowed to push to main, to run workflows and, for local, to write packages:
# gh auth refresh -s write:packages), and podman for local and install.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
cd "$here"
workflow=release.yml
basalt_repo=jesdga95/basalt
semver='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'

die() { echo "release.sh: $*" >&2; exit 1; }
# One EXIT trap for everything a command leaves behind: temporary directories and a ghcr.io login made for one push.
tmp='' scan_dir='' logout_ghcr=''
cleanup() {
    cd "$here" || true                              # local works in a folder that goes now
    [ ! -d "${scan_dir:-}/version" ] || git -C "$here" worktree remove --force "$scan_dir/version" || true
    rm -rf "${tmp:-}" "${scan_dir:-}"
    [ -z "$logout_ghcr" ] || podman logout ghcr.io > /dev/null 2>&1 || true
}
trap cleanup EXIT
usage() { sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "$0"; exit "${1:-0}"; }

[ $# -gt 0 ] || usage 1
case $1 in -h|--help|help) usage ;; esac
command -v gh > /dev/null || die "needs the GitHub CLI (gh)"
gh_repo=$(gh repo view --json nameWithOwner --jq .nameWithOwner) || die "gh cannot see this repository (gh auth login?)"
image_remote="ghcr.io/$(tr '[:upper:]' '[:lower:]' <<< "${gh_repo%%/*}")/basalt"

confirm() {
    [ -z "${yes:-}" ] || return 0
    [ -t 0 ] || die "not a terminal: pass --yes to go ahead without asking"
    local answer; read -r -p "$1 [y/N] " answer || true
    [[ $answer =~ ^[Yy] ]] || die "stopped, nothing done"
}

# ---- install: a release, from its own files ---------------------------------------------------------------------------
# A release's get.sh as attached to it, into $tmp: it names the image and everything else that it installs.
fetch_get_sh() {
    tmp=$(mktemp -d)                                # global: the EXIT trap removes it
    gh release download "$1" -R "$gh_repo" --pattern get.sh -D "$tmp" \
        || die "the release $1 has no get.sh (the releases up to v0.5.2 have none: README.md, \"Another release\")"
}
install_release() {
    local tag=$1 ref
    command -v podman > /dev/null || die "install needs podman"
    if [ "$tag" = latest ]; then
        tag=$(gh release view -R "$gh_repo" --json tagName --jq .tagName) || die "no release yet"
    fi
    fetch_get_sh "$tag"
    gh attestation verify "$tmp/get.sh" --repo "$gh_repo" --signer-workflow "$gh_repo/.github/workflows/$workflow" \
        || die "the build provenance of the release's get.sh does not verify: nothing is installed"
    ref=$(sed -n 's/^image=//p' "$tmp/get.sh")      # the image it will install: the one to verify
    [[ $ref =~ ^ghcr\.io/[a-z0-9._-]+/basalt@sha256:[0-9a-f]{64}$ ]] || die "the get.sh of $tag names an unexpected image: $ref"
    echo "release $tag: $ref"
    local private_hint="a private package needs a login: make it public in its package settings on GitHub, or run
  gh auth refresh -s read:packages && gh auth token | podman login ghcr.io -u \"\$(gh api user --jq .login)\" --password-stdin"
    gh attestation verify "oci://$ref" --repo "$gh_repo" \
        || die "the build provenance of $ref does not verify ($private_hint)"
    gh attestation verify "oci://$ref" --repo "$gh_repo" --predicate-type https://spdx.dev/Document/v2.3 \
        || die "the SBOM attestation of $ref does not verify"
    bash "$tmp/get.sh"
}

cmd=$1; shift
if [ "$cmd" = install ]; then
    [ $# -le 1 ] || die "install takes one release: gh-vX.Y.Z_basalt-vA.B.C or latest"
    [[ ${1:-latest} =~ ^(gh-v[0-9]+\.[0-9]+\.[0-9]+_basalt-v[0-9]+\.[0-9]+\.[0-9]+|latest)$ ]] \
        || die "install: '$1' is not a gh- release tag or latest (a rel- release is not attested, and has nothing to verify: run its own get.sh, from its page)"
    install_release "${1:-latest}"
    exit 0
fi

version='' basalt_arg='' then_install='' yes='' branch=main
case $cmd in
    publish|local)
        [ $# -gt 0 ] || die "$cmd needs a version, vX.Y.Z"
        case $1 in -h|--help) usage ;; -*) die "$cmd needs the version first: $cmd vX.Y.Z [options]" ;; esac
        version=$1; shift
        [[ $version =~ $semver ]] || die "version '$version' is not vX.Y.Z" ;;
    dry-run) ;;
    *) die "unknown command '$cmd' (publish, local, dry-run, install; --help)" ;;
esac
while [ $# -gt 0 ]; do
    case $1 in
        --basalt-release)
            if [ "$cmd" = local ] || [ $# -lt 2 ]; then die "--basalt-release vA.B.C is for publish and dry-run"; fi
            basalt_arg=$2; shift 2 ;;
        --install) [ "$cmd" = publish ] || die "--install is for publish"; then_install=1; shift ;;
        --branch)
            if [ "$cmd" != dry-run ] || [ $# -lt 2 ]; then die "--branch NAME is for dry-run"; fi
            branch=$2; shift 2 ;;
        -y|--yes) yes=1; shift ;;
        -h|--help) usage ;;
        *) die "unknown option '$1' (--help)" ;;
    esac
done
[ -z "$basalt_arg" ] || [[ $basalt_arg =~ $semver ]] || die "--basalt-release '$basalt_arg' is not vA.B.C"

git fetch --quiet origin "$branch" --tags || die "cannot fetch $branch from origin"

# ---- the packaging version -------------------------------------------------------------------------------------------
# Sets version_commit and version_new. A new version: main, clean, not behind origin, newer than every vX.Y.Z; it will
# be tagged on HEAD. An existing one: its tag's commit.
packaging_version() {
    local versions newest
    versions=$(git tag -l 'v*' | grep -E "$semver" | sort -V || true)
    if grep -qxF "$version" <<< "$versions"; then
        version_new=''
        version_commit=$(git rev-parse "$version^{commit}")
        git cat-file -e "$version_commit:.github/scripts/release-assets.sh" 2> /dev/null \
            || die "$version is from before releases carried their own installer: release a newer version"
        return
    fi
    version_new=1
    newest=$(tail -1 <<< "$versions")
    if [ -n "$newest" ] && [ "$(printf '%s\n%s\n' "$newest" "$version" | sort -V | tail -1)" != "$version" ]; then
        die "$version is new but not newer than the newest version $newest"
    fi
    [ "$(git symbolic-ref --short HEAD 2>/dev/null)" = main ] || die "a new version is tagged on main: check it out first"
    [ -z "$(git status --porcelain --untracked-files=no)" ] || die "uncommitted changes: commit or stash them first"
    [ "$(git rev-list --count HEAD..origin/main)" -eq 0 ] || die "main is behind origin/main: pull first"
    # A version says what it changed: its entry is in the commit it is tagged on.
    grep -qE "^## ${version//./\\.}( |\$)" CHANGELOG.md 2> /dev/null \
        || die "CHANGELOG.md has no entry for $version (a line \"## $version (date)\"): write it and commit it first"
    version_commit=$(git rev-parse HEAD)
}

# Push the given tags in one atomic push, with main when a new version was tagged on it (and it is ahead).
push_tags() {
    local refs=()
    if [ -n "$version_new" ] && [ "$(git rev-list --count origin/main..main)" -gt 0 ]; then refs+=(main); fi
    for t in "$@"; do refs+=("refs/tags/$t"); done
    git push --quiet --atomic origin "${refs[@]}" || { echo "release.sh: git push failed (${refs[*]})" >&2; return 1; }
    echo "pushed: ${refs[*]}"
}

# Whether the version's commit is main's HEAD here, and origin does not have it on main yet.
main_unpushed() {
    [ "$(git rev-parse --verify --quiet main || true)" = "$version_commit" ] && [ "$(git rev-list --count origin/main..main)" -gt 0 ]
}

# ---- start the workflow and follow it to the end ---------------------------------------------------------------------
find_run() {   # the run of this dispatch: on this commit, newer than every run before it
    local head=$1 before=$2 url
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        url=$(gh run list -R "$gh_repo" --workflow "$workflow" --event workflow_dispatch --commit "$head" --limit 5 \
              --json databaseId,url --jq "[.[] | select(.databaseId > $before)] | .[0].url // empty")
        [ -z "$url" ] || { echo "$url"; return 0; }
        sleep 3
    done
    return 1
}
run_and_follow() {   # REF COMMIT [-f name=value ...]: start the workflow on origin's branch or tag REF, which is at COMMIT
    local ref=$1 head=$2 out run_url run_id before rc=0 status
    shift 2
    before=$(gh run list -R "$gh_repo" --workflow "$workflow" --limit 20 --json databaseId --jq '[.[].databaseId] | max // 0')
    out=$(gh workflow run "$workflow" -R "$gh_repo" --ref "$ref" "$@" 2>&1) || die "cannot start the workflow: $out"
    run_url=$(grep -oE 'https://[^ ]+/actions/runs/[0-9]+' <<< "$out" | sed -n 1p || true)
    [ -n "$run_url" ] || run_url=$(find_run "$head" "$before") \
        || die "started the workflow but cannot find its run: gh run list --workflow $workflow"
    run_id=${run_url##*/}
    echo "run: $run_url"
    echo "following it (a few minutes; Ctrl-C stops following, not the run)"
    trap 'echo' INT                                 # Ctrl-C ends gh run watch, not this script
    gh run watch "$run_id" -R "$gh_repo" --exit-status --interval 20 || rc=$?
    trap - INT
    [ "$rc" -ne 0 ] || return 0
    status=$(gh run view "$run_id" -R "$gh_repo" --json status --jq .status || echo unknown)
    if [ "$status" != completed ]; then
        echo "stopped following; the run goes on: $run_url"
        [ "$cmd" != publish ] || ! main_unpushed || echo "main is not pushed: once the release is out, git push origin main"
        exit 130
    fi
    gh run view "$run_id" -R "$gh_repo" --log-failed | tail -40 || true
    [ "$cmd" != publish ] || ! main_unpushed || echo "main is not pushed: the same command again tries this version again, and pushes it then" >&2
    die "the run failed: $run_url"
}

basalt_release() {   # the named Basalt release, else its newest; must have the linux-x64 archive
    local tag=$basalt_arg
    [ -n "$tag" ] || tag=$(gh release view -R "$basalt_repo" --json tagName --jq .tagName) \
        || die "cannot read $basalt_repo's newest release"
    local assets
    assets=$(gh release view "$tag" -R "$basalt_repo" --json assets --jq '.assets[].name' 2>/dev/null) \
        || die "Basalt has no release $tag"
    grep -qxF "basalt-$tag-linux-x64.tar.gz" <<< "$assets" || die "Basalt release $tag has no basalt-$tag-linux-x64.tar.gz"
    echo "$tag"
}

# ---- dry-run ---------------------------------------------------------------------------------------------------------
if [ "$cmd" = dry-run ]; then
    git rev-parse --verify --quiet "origin/$branch" > /dev/null || die "no branch $branch on origin"
    basalt_tag=$(basalt_release)
    echo "dry run of $gh_repo $branch at $(git rev-parse --short "origin/$branch") around Basalt $basalt_tag — nothing is published"
    [ "$(git rev-parse HEAD)" = "$(git rev-parse "origin/$branch")" ] \
        || echo "  note: it builds origin/$branch as pushed, not your local HEAD ($(git rev-parse --short HEAD))"
    confirm "start it?"
    run_and_follow "$branch" "$(git rev-parse "origin/$branch")" -f dry_run=true -f basalt_release="$basalt_tag"
    echo "dry run passed: the run's artifacts are the scan and the SBOM (gh run download -n sbom-and-scan) and the files"
    echo "an installation would run (-n release-files)"
    exit 0
fi

# ---- publish: gh- on GitHub ------------------------------------------------------------------------------------------
if [ "$cmd" = publish ]; then
    packaging_version
    basalt_tag=$(basalt_release)
    tag="gh-${version}_basalt-${basalt_tag}"
    ! git rev-parse --verify --quiet "refs/tags/$tag" > /dev/null || die "$tag exists already"
    echo "release $tag of $gh_repo"
    if [ -n "$version_new" ]; then
        echo "  version  $version, new: tagged on main's HEAD $(git rev-parse --short HEAD) \"$(git log --format=%s -1)\""
        [ "$(git rev-list --count origin/main..HEAD)" -eq 0 ] || echo "           main is pushed once the release is out ($(git rev-list --count origin/main..HEAD) commit(s))"
    else
        echo "  version  $version, as tagged ($(git rev-parse --short "$version_commit"))"
    fi
    echo "  Basalt   $basalt_tag, its official linux-x64 archive"
    echo "  GitHub   build, scan, $image_remote:$tag attested, the release and its tag; :latest if newest"
    [ -z "$then_install" ] || echo "  then     install it here"
    confirm "go ahead?"
    if [ -n "$version_new" ]; then
        git tag "$version" "$version_commit"
        git push --quiet origin "refs/tags/$version" || { git tag -d "$version" > /dev/null; die "cannot push the tag $version"; }
        echo "pushed: refs/tags/$version"
    fi
    run_and_follow "$version" "$version_commit" -f basalt_release="$basalt_tag"
    git fetch --quiet origin --tags
    url=$(gh release view "$tag" -R "$gh_repo" --json url --jq .url) || die "the run passed but there is no release $tag"
    echo "released $tag: $url"
    if main_unpushed; then
        git push --quiet origin main || die "$tag is released, but main is not pushed: git push origin main"
        echo "pushed: main"
    fi
    if [ -n "$then_install" ]; then install_release "$tag"; else echo "install it here with: ./release.sh install $tag"; fi
    exit 0
fi

# ---- local: rel- built here --------------------------------------------------------------------------------------------
command -v podman > /dev/null || die "local needs podman"
command -v jq > /dev/null || die "local needs jq"
src=$(realpath -m "${BASALT_SRC:-$HOME/git/basalt}")
basalt_commit=$(git -C "$src" rev-parse HEAD) || die "$src is not a git checkout (BASALT_SRC)"
[ -z "$(git -C "$src" status --porcelain --untracked-files=no)" ] || die "$src has uncommitted changes: a release builds a clean commit"
# The source repository is the checkout's own origin on GitHub (a fork of Basalt, or Basalt itself), and the commit
# must be on its main there: pushed, so the image's source can be looked up. (GitHub also serves the commits of other
# forks and pull requests under a repository's name; the comparison with its main rules those out.)
origin_url=$(git -C "$src" remote get-url origin 2> /dev/null) || die "$src has no origin remote"
src_repo=$(sed -nE 's#^(git@github\.com:|ssh://git@github\.com/|https://github\.com/)([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/?$#\2#p' <<< "$origin_url")
src_repo=${src_repo%.git}
[ -n "$src_repo" ] || die "$src's origin ($origin_url) is not a GitHub repository"
on_main=$(gh api "repos/$src_repo/compare/main...$basalt_commit" --jq .status 2> /dev/null) \
    || die "Basalt ${basalt_commit:0:10} is not on GitHub ($src_repo): push it to its main first"
[[ $on_main == identical || $on_main == behind ]] || die "Basalt ${basalt_commit:0:10} is not on $src_repo's main ($on_main): push it there first"
basalt_subject=$(git -C "$src" log --format=%s -1)
# A release runs every model Basalt supports. build.sh builds them all unless BASALT_MODELS names fewer, which is
# for a build of one's own and not for a release.
[ "${BASALT_MODELS:-all}" = all ] \
    || die "BASALT_MODELS is '$BASALT_MODELS': a release holds every model Basalt supports (unset it)"
packaging_version
if [ -z "$version_new" ]; then
    [ "$(git rev-parse HEAD)" = "$version_commit" ] && [ -z "$(git status --porcelain --untracked-files=no)" ] \
        || die "this checkout is not $version as tagged ($(git rev-parse --short "$version_commit")): check it out, or release a new version"
fi
# The tag; the same two commits released again (a rebuild for new fixes) get the next rebuild number, -2, -3, ...
tag="rel-${version}_basalt-${basalt_commit:0:8}"
if git rev-parse --verify --quiet "refs/tags/$tag" > /dev/null; then
    last=$(git tag -l "$tag-*" | sed -n "s/^$tag-\([0-9][0-9]*\)\$/\1/p" | sort -n | tail -1)
    tag="$tag-$(( ${last:-1} + 1 ))"
fi
! git rev-parse --verify --quiet "refs/tags/$tag" > /dev/null || die "$tag exists already"
# The active token's scopes (GitHub's X-OAuth-Scopes header), not any logged-in account's.
scopes=$(gh api -i user 2>/dev/null | tr -d '\r' | sed -n 's/^[Xx]-[Oo][Aa]uth-[Ss]copes: //p' || true)
[[ ", $scopes," == *", write:packages,"* ]] \
    || die "pushing to ghcr.io needs gh's write:packages scope (the active token has: ${scopes:-none}): gh auth refresh -s write:packages"

echo "release $tag of $gh_repo, built here"
echo "  version  $version$([ -n "$version_new" ] && echo ", new: tagged on main's HEAD") ($(git rev-parse --short "$version_commit"))"
if [ -n "$version_new" ] && [ "$(git rev-list --count origin/main..main)" -gt 0 ]; then
    echo "           main is pushed with the tags ($(git rev-list --count origin/main..main) commit(s))"
fi
echo "  Basalt   ${basalt_commit:0:10} \"$basalt_subject\" ($src_repo's main, checked out in $src),"
echo "           compiled here (CUDA 13.1.2, Python 3.14.11)"
[[ $tag =~ -[0-9]+$ ]] && echo "  rebuild  ${tag##*-} of these two commits: Debian's and the Python packages' newest releases as of now"
echo "  then     run Basalt's tests in the image: its server tests (as Basalt's CI: pytest -n auto) and its engine tests"
echo "           (ctest, the CPU- and the GPU-labelled half, on this machine's card: the basalt service stops for the"
echo "           second). A failed test stops the release, but for an engine test analysed as not critical"
echo "           (test/noncritical), which the release notes name."
echo "           Then scan it and write its SBOM, push $image_remote:$tag (not attested, :latest untouched), push the"
echo "           git tag(s), create the GitHub pre-release $tag, install it here from there"
confirm "go ahead?"

# From here on, all of this repository that goes into the release or judges it is the version's commit, in a work tree
# of its own: what changes in this checkout meanwhile, or lies in it untracked, stays out. The cleanup removes it.
scan_dir=$(mktemp -d)
git worktree add --quiet --detach "$scan_dir/version" "$version_commit" || die "cannot check out $version"
cd "$scan_dir/version"

# A release takes the newest bases (the distroless runtime's fixes come only with a newer base: it cannot be upgraded in
# place), Debian's fixes and the newest Python packages as of now, not as of the day's first build.
refresh="release-$(date -u +%Y%m%dT%H%M%SZ)"
VERSION=$tag IMAGE_SOURCE="https://github.com/$gh_repo" REFRESH="$refresh" PULL=newer BASALT_SRC="$src" ./build.sh

# Basalt's server tests as Basalt's CI runs them (pytest with its conftest, -n auto --dist worksteal), in this image:
# the test stage is the image just built plus pytest, pytest-xdist and the two programs some tests start, Node.js and
# openssl (the same inputs, so every layer is the image's, which test/image.sh checks), without network. The tests
# are the commit's, and the only programs of Basalt they get are this image's, built a moment ago: test/image.sh
# hands them an export of the commit, not the checkout, where an earlier build may have left an engine. Nothing is
# published unless they pass; the test image is removed afterwards.
VERSION=$tag IMAGE_SOURCE="https://github.com/$gh_repo" REFRESH="$refresh" PULL=never TARGET=test BASALT_SRC="$src" ./build.sh \
    > "$scan_dir/test-build.txt" 2>&1 \
    || { tail -20 "$scan_dir/test-build.txt" >&2; die "cannot build the test image: nothing published"; }
echo "testing: Basalt's server tests in the image (pytest -n auto, as Basalt's CI)"
IMAGE=localhost/basalt BASALT_SRC="$src" test/image.sh "$tag" > "$scan_dir/tests.txt" 2>&1 \
    || { tail -30 "$scan_dir/tests.txt" >&2; podman rmi "localhost/basalt-test:$tag" > /dev/null 2>&1 || true
         die "Basalt's server tests fail in the image: nothing published"; }
podman rmi "localhost/basalt-test:$tag" > /dev/null 2>&1 || true
tests=$(grep -E '^[0-9]+ passed' "$scan_dir/tests.txt" | tail -1)
[ -n "$tests" ] || { tail -10 "$scan_dir/tests.txt" >&2; die "cannot read the test result: nothing published"; }
echo "tested: $tests"

# Basalt's engine tests (ctest), the CPU- and the GPU-labelled half, in this image and on this machine's card
# (test/engine.sh; Basalt's own CI has no card and never runs the second half). A test that fails stops the release,
# unless its failure has been analysed and found not to matter to a user of the image: test/noncritical holds a
# record for each such test, and test/engine.sh lets a failure through only where it is the one the record
# describes. A failure that does matter is fixed, not recorded.
echo "testing: Basalt's engine tests in the image (ctest, both halves)"
BASALT_SRC="$src" STOP_SERVICE=yes test/engine.sh "$tag" all > "$scan_dir/engine-tests.txt" 2>&1 \
    || { grep '^test/engine.sh: ' "$scan_dir/engine-tests.txt" | tail -20 >&2
         die "an engine test of Basalt fails in the image and is not analysed (test/noncritical): nothing published"; }
engine_tests=$(sed -n -E 's#^test/engine.sh: ((CPU|GPU)-labelled tests: [0-9]+ finished.*)$#\1#p' "$scan_dir/engine-tests.txt" | paste -sd ';' | sed 's/;/; /g')
engine_noncritical=$(sed -n -E 's#^test/engine.sh: failed, analysed and not critical \([^)]*\): (.*[^ ]) *$#\1#p' "$scan_dir/engine-tests.txt")
[ -n "$engine_tests" ] || die "cannot read the engine tests' result: nothing published"
echo "tested: $engine_tests${engine_noncritical:+ (failed, analysed and not critical: $engine_noncritical)}"

# Scan it and write its SBOM before anything is published, with the release workflow's pinned tool images.
tool_image() { sed -n "s/^  $1: //p" .github/workflows/release.yml; }
trivy_image=$(tool_image TRIVY_IMAGE)
syft_image=$(tool_image SYFT_IMAGE)
[[ $trivy_image == *@sha256:* && $syft_image == *@sha256:* ]] || die "cannot read the pinned Trivy and Syft images from release.yml"
podman save -q --format docker-archive -o "$scan_dir/image.tar" "localhost/basalt:$tag" \
    || die "cannot save the image for the scan: nothing published"
podman run --rm -v "$scan_dir:/scan:Z" "$trivy_image" image --input /scan/image.tar --scanners vuln --quiet \
    --format json --output /scan/trivy.json || die "the Trivy scan failed: nothing published"
podman run --rm -v "$scan_dir:/scan:Z" "$syft_image" docker-archive:/scan/image.tar --quiet \
    -o spdx-json=/scan/sbom.spdx.json || die "the SBOM failed: nothing published"
rm -f "$scan_dir/image.tar"
jq -r -f .github/scripts/fixable-findings.jq "$scan_dir/trivy.json" > "$scan_dir/fixable.md" || die "jq failed on the scan"
echo "scanned: $(head -1 "$scan_dir/fixable.md")"
# Everything the release notes need, gathered before anything is published: a failure here stops with nothing out.
# The list of installed Python packages is copied out of the image (a created, never started container): nothing in
# the image runs for it.
ctr=$(podman create "localhost/basalt:$tag") || die "cannot create a container from the image: nothing published"
packages=$(podman cp "$ctr:/opt/basalt/.venv/requirements.installed.txt" - | tar -xO | paste -sd ' ') \
    || { podman rm "$ctr" > /dev/null 2>&1; die "cannot read the installed Python packages from the image: nothing published"; }
podman rm "$ctr" > /dev/null
[ -n "$packages" ] || die "the image lists no installed Python packages: nothing published"
basalt_version=$(podman image inspect "localhost/basalt:$tag" --format '{{index .Labels "com.devitops.basalt.version"}}') \
    && [ -n "$basalt_version" ] || die "cannot read Basalt's version from the image's labels: nothing published"

if [ -z "$(podman login --get-login ghcr.io 2>/dev/null || true)" ]; then    # log in for this push only
    logout_ghcr=1
    gh auth token | podman login ghcr.io -u "$(gh api user --jq .login)" --password-stdin > /dev/null || die "podman login ghcr.io failed"
fi
# The registry can fail an upload with a transient error (a 503 mid-layer) that podman's own retries do not cover: try
# up to three times; layers that arrived are not sent again.
for attempt in 1 2 3; do
    podman push --digestfile "$scan_dir/digest" "localhost/basalt:$tag" "docker://$image_remote:$tag" && break
    [ "$attempt" -lt 3 ] || die "cannot push $image_remote:$tag (3 attempts): nothing tagged"
    echo "push failed (attempt $attempt of 3); again in $((attempt * 30)) s"
    sleep $((attempt * 30))
done
if [ -n "$logout_ghcr" ]; then podman logout ghcr.io > /dev/null 2>&1 || true; logout_ghcr=''; fi
digest=$(cat "$scan_dir/digest")
echo "pushed $image_remote:$tag ($digest)"
.github/scripts/release-assets.sh "$scan_dir/assets" "$gh_repo" "$tag" "$image_remote@$digest" \
    || die "cannot make the release's files: $image_remote:$tag is pushed, nothing is tagged"
tags=("$tag")
if [ -n "$version_new" ]; then git tag "$version" "$version_commit"; tags=("$version" "$tag"); fi
git tag "$tag" "$version_commit"
push_tags "${tags[@]}" || { git tag -d "${tags[@]}" > /dev/null; exit 1; }

# The GitHub pre-release: what it is (first, and in its title: the tag alone tells a visitor nothing, and the two kinds
# of release of one version are tags on one commit, so GitHub's compare shows no difference), the image by digest,
# the SBOM, the fixable findings at release time.
{
    echo "**Basalt's main branch at ${basalt_commit:0:8}** ($basalt_version and later commits), compiled on a local build host with the newest Python packages. A pre-release: not built on GitHub and **not attested**. [The install command](https://github.com/$gh_repo/blob/$tag/README.md#install) installs the official release, which is the one marked Latest; this one has a command of its own, below."
    echo
    echo "| At a glance | |"
    echo "| --- | --- |"
    echo "| Kind | rel-: Basalt compiled from source on a local host |"
    echo "| Basalt | $basalt_version plus the commits up to [${basalt_commit:0:8}](https://github.com/$src_repo/commit/$basalt_commit), the main of $src_repo |"
    echo "| Built | locally, by \`./release.sh local\`; Basalt's server and engine tests run in the image first; not attested |"
    echo "| Models | every model Basalt supports at this commit, as in Basalt's own release |"
    echo "| Python | 3.14.11, with each package Basalt lists at its newest release |"
    echo "| The other kind | gh- releases: Basalt's official release archive, built and attested on GitHub |"
    echo
    echo "The gh- and rel- releases of one packaging version (here $version) are tags on the same commit of this repository, so GitHub's \"compare\" shows no difference between them: they differ in the image, not in this repository's files. [What the two kinds are](https://github.com/$gh_repo/blob/$tag/BUILD.md#releases)."
    echo
    echo "Basalt at [${basalt_commit:0:10}](https://github.com/$src_repo/commit/$basalt_commit) (\"$basalt_subject\"), the main of $src_repo,"
    echo "compiled on a local build host by \`./release.sh local\` — **not built on GitHub and not attested** — and packaged by"
    echo "[$version](https://github.com/$gh_repo/tree/$version) with CUDA 13.1.2, Python 3.14.11 and, instead of Basalt's pins,"
    echo "the newest release of each Python package Basalt lists as of $(date -u +%F): $packages."
    echo
    echo "| | |"
    echo "| --- | --- |"
    echo "| Image | \`$image_remote:$tag\` = \`$image_remote@$digest\` (also in \`image.txt\`) |"
    echo "| Installer | \`get.sh\`, for this release alone; it fetches \`install.tar.gz\` (\`install.sh\` and the unit templates) from here |"
    echo "| SBOM | \`sbom.spdx.json\` (Syft, attached) |"
    echo "| Tests | Basalt's server tests in this image: $tests |"
    echo "| Engine tests | in this image, on the build host's card: $engine_tests. Skipped are the tests that need a model's pack, a second card or AVX-512 where the build host has none${engine_noncritical:+. Failed, and analysed as not critical for a user of this image ([the analyses](https://github.com/$gh_repo/tree/$version/test/noncritical)): $engine_noncritical} |"
    echo
    echo "### Security at release time"
    echo
    cat "$scan_dir/fixable.md"
    echo
    echo "Scanned with Trivy here when released. The daily scan re-checks the newest rel- image against each day's"
    echo "vulnerability data, with all findings, fixable or not, in the repository's Security tab (code scanning, tool"
    echo "Trivy, category trivy-image-rel); the SBOM lists every package."
    echo
    echo "Install this pre-release (not attested: there is no provenance to verify):"
    echo "\`curl -fsSL https://github.com/$gh_repo/releases/download/$tag/get.sh | bash\`."
} > "$scan_dir/notes.md"
gh release create "$tag" -R "$gh_repo" --verify-tag --prerelease --latest=false \
    --title "Basalt main at ${basalt_commit:0:8} ($basalt_version+): built locally, not attested (packaging $version)" \
    --notes-file "$scan_dir/notes.md" "$scan_dir/sbom.spdx.json" "$scan_dir"/assets/{get.sh,install.tar.gz,image.txt} \
    || die "$image_remote:$tag and the tag $tag are published, but the GitHub pre-release failed (gh release create $tag --verify-tag --prerelease --latest=false ...)"
fetch_get_sh "$tag"                                 # installed here as anybody would: from the release, not this checkout
cmp "$tmp/get.sh" "$scan_dir/assets/get.sh" || die "the get.sh of $tag on GitHub is not the one made here"
bash "$tmp/get.sh" || die "$tag is released, but not installed here (the lines above)"
echo "released $tag: running here, $image_remote:$tag, and $(gh release view "$tag" -R "$gh_repo" --json url --jq .url)"
