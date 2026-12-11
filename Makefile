# Makefile — lint / fmt / test / build / matrix / clean. SPEC §16.

# Prefer a modern bash (Homebrew on macOS, /usr/bin on Linux CI) for bats.
BASH_BIN := $(shell command -v /opt/homebrew/bin/bash bash 2>/dev/null | head -1)
BASH_DIR := $(dir $(BASH_BIN))

SH_SRC := install.sh build.sh src/main.sh $(wildcard src/lib/*.sh) $(wildcard tests/integration/*.sh) $(wildcard examples/*.sh)
DIST   := dist/zbx-install.sh

.PHONY: all lint fmt test build matrix clean

all: lint test

build:
	./build.sh

# Lint the program through main.sh (-x follows the dev-source'd libs for
# whole-program analysis, avoiding false "unused" on cross-module vars), the
# standalone build script, the bootstrap, and the bundled artifact. SPEC §16.
lint: build
	shellcheck -x src/main.sh build.sh install.sh tests/integration/*.sh examples/*.sh
	shellcheck $(DIST)

# Formatting check: 2-space indent, indented case bodies (-ci).
fmt:
	shfmt -d -i 2 -ci $(SH_SRC)

# Unit tests. Force a >=4.2 bash onto PATH so associative arrays work.
# Depends on build: cli.bats exercises the bundled artifact.
test: build
	PATH="$(BASH_DIR):$$PATH" bats tests/bats

# Container smoke matrix: run --detect-only on each supported image (§16).
# Skips gracefully if docker is unavailable (e.g. on a dev laptop).
SMOKE_IMAGES := ubuntu:22.04 ubuntu:24.04 ubuntu:26.04 debian:12 debian:13 rockylinux:9 almalinux:8 opensuse/leap:15.6
matrix: build
	@command -v docker >/dev/null 2>&1 || { echo "docker not found; skipping matrix"; exit 0; }
	@for img in $(SMOKE_IMAGES); do \
	  echo "== $$img =="; \
	  docker run --rm -e DETECT_SKIP_NET=1 -v "$$PWD:/w" -w /w "$$img" \
	    bash dist/zbx-install.sh --detect-only --no-color || exit 1; \
	done

clean:
	rm -rf dist
