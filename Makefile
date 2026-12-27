# Makefile: every workflow of this repository as a target. `make` alone lists the targets, each with its arguments.
# A target runs one of the scripts (build.sh, install.sh, get.sh, release.sh, test/*.sh), whose own header says what
# it does; the command is shown as it runs, and `make -n TARGET` shows it and runs nothing. Run it in this folder
# (or make -C).

# ---- Configuration: the defaults ------------------------------------------------------------------------------------
# Another value for one run goes on the command line (make test IMAGE=ghcr.io/...); a default is changed here. A
# variable of a script that is not listed here reaches the script all the same: make build PULL=newer BUILD_JOBS=8.

# The Basalt checkout: a source build takes its HEAD, and the tests of an image are read from it.
BASALT_SRC ?= $(HOME)/git/basalt
# The models compiled into the engine of a source build, and into the engine tests of such an image: all of
# Basalt's, or a list of architecture ids with `;` between.
BASALT_MODELS ?= all
# The image that the test and install targets act on, by its whole name.
IMAGE ?= localhost/basalt:latest
# Engine tests, GPU half: yes stops the basalt service for it and starts it again; no refuses while it runs.
STOP_SERVICE ?= yes
# Engine tests: a folder of model packs for the few tests that name one; without it they are skipped.
MODEL_DIR ?=
# test-server: pytest's arguments, in place of its default ones.
PYTEST_ARGS ?=
# Engine tests: more arguments for ctest, e.g. -R kv_q4_parity; the results then count as a partial run.
CTEST_ARGS ?=
# Guest tests: the distribution releases, by their names in test/matrix.tsv, or all.
GUEST ?= all
# Guest tests: yes leaves the guests there afterwards.
KEEP ?= no
# install, get: more options for install.sh or get.sh, e.g. --publish 127.0.0.1:8080.
OPTIONS ?=
# release-publish, release-local: the packaging version, vX.Y.Z.
VERSION ?=
# release-publish, release-dry-run: the Basalt release to build around, vA.B.C; without it Basalt's newest.
BASALT_RELEASE ?=
# get, release-install: the release to install, or latest.
RELEASE ?= latest
# release-dry-run, ci-scan: the branch, as pushed.
BRANCH ?= main
# release-publish: yes installs the release here once it is out.
INSTALL ?= no
# Release targets: yes answers their confirmation; the plan is shown all the same.
YES ?= no
# lint-shell: the ShellCheck image. Hadolint's and Trivy's are the ones the code-scan workflow pins.
SHELLCHECK_IMAGE ?= docker.io/koalaman/shellcheck:stable

# ---- How make runs ---------------------------------------------------------------------------------------------------
SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
MAKEFLAGS += --no-builtin-rules --warn-undefined-variables
.DEFAULT_GOAL := help
# One target after the other, whatever -j says: a build, the card and the service are not to be shared.
.NOTPARALLEL:

# What the scripts read from the environment under the same name. IMAGE is not handed on: here it is a whole image
# name, and build.sh's own IMAGE is a repository without a tag.
export BASALT_SRC BASALT_MODELS STOP_SERVICE MODEL_DIR
unexport IMAGE

# What the code-scan workflow lints, with the scanner images it pins.
scripts        := build.sh get.sh install.sh release.sh $(wildcard .github/scripts/*.sh test/*.sh test/engine/*.sh test/recipes/*.sh)
containerfiles := image/Containerfile test/engine/Containerfile test/engine/Containerfile.build
hadolint_image := $(shell sed -n 's/^  HADOLINT_IMAGE: //p' .github/workflows/code-scan.yml)
trivy_image    := $(shell sed -n 's/^  TRIVY_IMAGE: //p' .github/workflows/code-scan.yml)
# $(call need,NAME,EXAMPLE) stops a target whose variable NAME has no value; $(call flag,NAME,OPTION) is OPTION where
# NAME is yes.
need = $(if $(strip $($1)),,$(error $1 is not set: make $@ $1=$2))
flag = $(if $(filter yes,$($1)),$2)
# Two options of release.sh.
around = $(if $(BASALT_RELEASE),--basalt-release $(BASALT_RELEASE))
yes    = $(call flag,YES,--yes)

# ---- The targets -----------------------------------------------------------------------------------------------------
# What `make help` prints of them: `##@` starts a group, the text after a target's `##` says what it does, and the
# `#:` lines under it are its arguments. There, [NAME] is shown as [NAME=the default set above], and what is not in
# brackets has to be given.

##@ Build

.PHONY: build
build: ## the image from the Basalt checkout's HEAD: localhost/basalt:<tag> and :latest (build.sh)
#: [BASALT_SRC] [BASALT_MODELS] [PULL=never] [BUILD_JOBS=<n>]
#: and the other variables of build.sh
	./build.sh

##@ Install and run: the systemd user service basalt

.PHONY: check install get start stop restart status logs
check: ## can this host run the service? Installs nothing (install.sh --check)
	./install.sh --check
install: ## switch the service to IMAGE, keeping the last install's options (install.sh)
#: [IMAGE] [OPTIONS="<options of install.sh>"]
	./install.sh --image "$(IMAGE)" --now $(OPTIONS)
get: ## the installer as a user runs it: the get.sh of RELEASE, from GitHub (nothing of this checkout)
#: [RELEASE] [OPTIONS="<options of get.sh>"]
	curl -fsSL https://github.com/devitops-com/basalt-podman/releases/$(if $(filter latest,$(RELEASE)),latest/download,download/$(RELEASE))/get.sh | bash -s -- $(OPTIONS)
start stop restart: ## start, stop or restart the service
	systemctl --user $@ basalt
status: ## the state of the service
	@systemctl --user status basalt --no-pager || true
logs: ## the server's console, followed until Ctrl-C
	journalctl --user -u basalt -f

##@ Test: Basalt's own suites, in IMAGE

.PHONY: test test-server test-engine test-engine-cpu test-engine-gpu
test: test-server test-engine ## all of Basalt's tests: the server's, then the engine's, both halves
#: [IMAGE] [STOP_SERVICE] [MODEL_DIR=<folder>]
#: [BASALT_SRC]
test-server: ## Basalt's server tests (pytest), about half a minute (test/image.sh)
#: [IMAGE] [PYTEST_ARGS="<pytest arguments>"] [BASALT_SRC]
	test/image.sh "$(IMAGE)" $(PYTEST_ARGS)
test-engine: ## Basalt's engine tests (ctest), both halves in one run (test/engine.sh)
#: [IMAGE] [STOP_SERVICE] [MODEL_DIR=<folder>]
#: [CTEST_ARGS="<ctest arguments>"] [BASALT_SRC]
	test/engine.sh "$(IMAGE)" all $(CTEST_ARGS)
test-engine-cpu: ## the half that needs no card: under a minute, once its tests are compiled
#: [IMAGE] [MODEL_DIR=<folder>]
#: [CTEST_ARGS="<ctest arguments>"] [BASALT_SRC]
	test/engine.sh "$(IMAGE)" cpu $(CTEST_ARGS)
test-engine-gpu: ## the half on the card, 12 to 16 minutes: the basalt service stops for it
#: [IMAGE] [STOP_SERVICE] [MODEL_DIR=<folder>]
#: [CTEST_ARGS="<ctest arguments>"] [BASALT_SRC]
	test/engine.sh "$(IMAGE)" gpu $(CTEST_ARGS)

##@ Test: the installer on the supported distributions, in libvirt guests

.PHONY: test-guests test-guest-gpu guests-fetch guests-list guests-purge
test-guests: ## the installer in a fresh guest of each release in GUEST, no card needed (test/run.sh)
#: [GUEST] [KEEP]
	test/run.sh $(GUEST) $(call flag,KEEP,--keep)
test-guest-gpu: ## the same with this host's card handed to one guest: real image, a model (test/gpu.sh)
#: GUEST=<release> BASALT_TEST_GPU="<the card's PCI functions>"
#: BASALT_TEST_DRIVER=<NVIDIA's .run file> [KEEP]
	$(call need,GUEST,debian13)
	$(if $(or $(filter all,$(GUEST)),$(word 2,$(GUEST))),$(error GUEST is one release here, as the card is one: make $@ GUEST=debian13))
	test/gpu.sh $(GUEST) $(call flag,KEEP,--keep)
guests-fetch: ## download the cloud images of the releases in GUEST (test/vm.sh)
#: [GUEST]
	test/vm.sh fetch $(GUEST)
guests-list: ## the guests and volumes the tests made
	test/vm.sh list
guests-purge: ## take away every guest and volume the tests made, but for the model volume bp-model.img
	test/vm.sh purge

##@ Lint: the code-scan workflow's scanners that run here (CodeQL and zizmor run on GitHub alone)

.PHONY: lint lint-shell lint-containerfiles lint-repo
lint: lint-shell lint-containerfiles lint-repo ## the three below
#: [SHELLCHECK_IMAGE]
lint-shell: ## ShellCheck on every script
#: [SHELLCHECK_IMAGE]
	podman run --rm --network none -v "$(CURDIR):/mnt:ro" -w /mnt $(SHELLCHECK_IMAGE) --external-sources $(scripts)
lint-containerfiles: ## Hadolint on the image's Containerfile and the engine tests' two
	podman run --rm --network none -v "$(CURDIR):/repo:ro" -w /repo $(hadolint_image) hadolint $(containerfiles)
lint-repo: ## Trivy on the repository: misconfigurations and secrets
	podman run --rm -v "$(CURDIR):/src:ro" $(trivy_image) fs --scanners misconfig,secret \
	    --ignorefile /src/.trivyignore --exit-code 1 /src

##@ Release

.PHONY: release-publish release-local release-dry-run release-install ci-scan
release-publish: ## a gh- release of VERSION, built and attested on GitHub
#: VERSION=<vX.Y.Z> [BASALT_RELEASE=<vA.B.C>] [INSTALL] [YES]
	$(call need,VERSION,vX.Y.Z)
	./release.sh publish $(VERSION) $(around) $(call flag,INSTALL,--install) $(yes)
release-local: ## a rel- pre-release of VERSION: Basalt's HEAD built and tested here, then published
#: VERSION=<vX.Y.Z> [YES] [BASALT_SRC]
	$(call need,VERSION,vX.Y.Z)
	./release.sh local $(VERSION) $(yes)
release-dry-run: ## GitHub's build and scans of BRANCH as pushed; publishes nothing
#: [BRANCH] [BASALT_RELEASE=<vA.B.C>] [YES]
	./release.sh dry-run --branch "$(BRANCH)" $(around) $(yes)
release-install: ## verify the gh- release RELEASE by its attestations, then install it with its own get.sh
#: [RELEASE]
	./release.sh install $(RELEASE)
ci-scan: ## start the code-scan workflow on GitHub, for BRANCH as pushed
#: [BRANCH]
	gh workflow run code-scan.yml --ref "$(BRANCH)"

##@ Help

.PHONY: help
help: ## this list
	@awk ' \
	    BEGIN { FS = ":.*## "; \
	            print "Usage: make COMMAND [NAME=value ...]"; \
	            print "  [NAME=value] is optional and shown with its default; <...> stands for a value to give."; \
	            print "  make -n COMMAND shows what would run and runs nothing." } \
	    /^[A-Z_]+ \?=/ { name = $$0; sub(/ .*/, "", name); value = $$0; sub(/^[A-Z_]+ \?= ?/, "", value); \
	                     sub(/^\$$\(HOME\)/, "~", value); preset[name] = (value == "" ? "<value>" : value); next } \
	    /^##@ / { printf "\n%s\n", substr($$0, 5); next } \
	    /^[a-z][a-z -]*:.*## / { printf "  %-21s %s\n", $$1, $$2; next } \
	    /^#: / { line = substr($$0, 4); \
	             for (name in preset) { token = "[" name "]"; \
	                 while ((at = index(line, token)) > 0) \
	                     line = substr(line, 1, at - 1) "[" name "=" preset[name] "]" substr(line, at + length(token)) } \
	             printf "  %-21s %s\n", "", line }' $(firstword $(MAKEFILE_LIST))
