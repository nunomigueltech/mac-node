# `make dist` builds what install/mac.sh (on the Mac) or install/vm.sh (on the VM) installs, into dist/.
# The owner runs it as the admin user in a clone that only the admin can write.
# `make clean-dist` deletes dist/; the other rm -rf lines only replace folders of a previous `make dist`.
SHELL := /bin/sh
.SHELLFLAGS := -eu -c

UNAME := $(shell uname -s)

.PHONY: dist clean-dist dist-mac dist-vm

ifeq ($(UNAME),Darwin)
dist: dist-mac
else ifeq ($(UNAME),Linux)
dist: dist-vm
else
dist:
	@echo "make dist: unsupported system $(UNAME)" >&2; exit 1
endif

clean-dist:
	rm -rf dist

# AXe is fetched into dist/axe-fetch (fetch-axe.sh refuses an existing destination), then its payload,
# the directory holding axe and Frameworks/, becomes dist/mac/AXe.
dist-mac:
	rm -rf dist/mac dist/axe-fetch
	mkdir -p dist/mac
	swift build -c release
	bin_path=$$(swift build -c release --show-bin-path); \
	for product in mac-run mac-node-dispatch macui; do \
	    /usr/bin/install -m 755 "$$bin_path/$$product" "dist/mac/$$product"; \
	done
	scripts/configure-rrsync.sh dist/mac
	scripts/fetch-axe.sh dist/axe-fetch
	payload=; \
	for candidate in dist/axe-fetch dist/axe-fetch/*/; do \
	    if [ -f "$${candidate%/}/axe" ]; then payload=$${candidate%/}; break; fi; \
	done; \
	[ -n "$$payload" ] || { echo "make dist: no axe executable under dist/axe-fetch" >&2; exit 1; }; \
	mv "$$payload" dist/mac/AXe
	rm -rf dist/axe-fetch

# dist/scripts/ sits beside dist/vm/ because the client finds dispatch-over-ssh.sh at ../../../scripts from src/core.
dist-vm:
	rm -rf dist/vm dist/scripts
	mkdir -p dist/vm dist/scripts
	cp -R vm/src dist/vm/src
	cp vm/package.json vm/package-lock.json dist/vm/
	cd dist/vm && npm ci --omit=dev --ignore-scripts
	cp scripts/dispatch-over-ssh.sh dist/scripts/
