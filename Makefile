JSONNET ?= jsonnet
SRC := template.jsonnet
OUT := docker-compose.yml docker-compose.workspace.yml docker-compose.base-image.yml capabilities/*/compose.yml
# lib/*.sh is followed by -x via the source directives in dcc (# shellcheck source=), so it is not listed separately
SCRIPTS := dcc scripts/*.sh lifecycle_hooks/*.sh capabilities/gpg/*.sh capabilities/*/agent/*.sh test/helpers/*.bash test/e2e/*.bash

# e2e files that can share the daemon: all but 00, which builds the images they use, and 04, which acts on every
# workspace the daemon has and so runs alone at the end
E2E_WORKSPACE := $(filter-out 00-build 04-all-workspaces,$(basename $(notdir $(wildcard test/e2e/*.bats))))

.PHONY: all generate sha256 fmt check lint test test-sh test-py e2e e2e-build $(E2E_WORKSPACE:%=e2e-%) clean

all: generate

# -S -m: write each top-level field (file name -> string) to its own file.
# jsonnet does not create subdirectories, so mkdir them first from the list of output file names.
generate:
	$(JSONNET) -S -e "std.join('\n', std.objectFields(import '$(SRC)'))" | xargs -n1 dirname | sort -u | xargs mkdir -p
	$(JSONNET) -S -m . $(SRC)

# Recompute the sha256 ARGs of the Dockerfile from their `# sha256: <url>` comments (Renovate runs it after a bump)
sha256:
	scripts/update-sha256.sh Dockerfile

fmt:
	jsonnetfmt -i $(SRC)

# Evaluate Jsonnet + static checks of the shell scripts + component tests (no containers are started)
check: lint test
	$(JSONNET) $(SRC) >/dev/null

lint:
	shellcheck -x -s bash $(SCRIPTS)

# Component tests. What each suite covers: docs/testing.md
test: test-sh test-py

test-sh:
	bats --print-output-on-failure test

test-py:
	PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s test/python

# End-to-end tests: build the images and run dcc against a fake host on the local Docker daemon (takes minutes).
# DCC_E2E_* settings are at the top of test/e2e/helpers.bash. `make -j3 e2e` runs the workspace files at the same time
e2e: $(E2E_WORKSPACE:%=e2e-%)
	bats --print-output-on-failure test/e2e/04-all-workspaces.bats

e2e-build:
	bats --print-output-on-failure test/e2e/00-build.bats

$(E2E_WORKSPACE:%=e2e-%): e2e-%: e2e-build
	bats --print-output-on-failure test/e2e/$*.bats

clean:
	rm -f $(OUT)
