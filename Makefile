# SPDX-FileCopyrightText: 2026 Dringaling
# SPDX-License-Identifier: MPL-2.0

.PHONY: all test lint fetch-vendor install-source

all:
	@echo "Targets: make test | make lint | make fetch-vendor | make install-source"

test:
	@bats tests/

lint:
	@shfmt -d build-release.sh build-release-notes.sh pnix-install.sh tests/*.bats
	@shellcheck -x build-release.sh build-release-notes.sh pnix-install.sh

fetch-vendor:
	@./pnix-install.sh --from-source --fetch-vendor-only $(ARGS)

install-source:
	@./pnix-install.sh --from-source $(ARGS)
