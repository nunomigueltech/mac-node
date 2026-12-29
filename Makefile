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

# `make dist SIGN_IDENTITY="Developer ID Application: Name (TEAMID)"` signs macui with that identity, so its macOS
# privacy grants survive an upgrade (scripts/sign-macui.sh). Without SIGN_IDENTITY macui stays ad-hoc signed by the
# linker, and so do mac-run and mac-node-dispatch, which hold no privacy grant.
# The XCTest session driver (scripts/build-xcdriver.sh) becomes dist/mac/xcdriver; its runner is ad-hoc signed and needs no grant.
# libInject.dylib, the harness of live sessions, sits beside mac-run; no app build contains it.
# libInject-catalyst.dylib is a second build of it, which also loads into Mac Catalyst apps. It has its own scratch
# folder, so the native products are not relinked, and CATALYST defined, which adds what only such a copy needs:
# libAccessibility holds the two functions that automation.c interposes.
# The sources of the hidden-UI test layer sit beside it in dist/mac/hidden-ui.
# AXe is fetched into dist/axe-fetch (fetch-axe.sh refuses an existing destination), then its payload,
# the directory holding axe and Frameworks/, becomes dist/mac/AXe.
dist-mac:
	rm -rf dist/mac dist/axe-fetch
	mkdir -p dist/mac
	git rev-parse HEAD > dist/mac/VERSION
	swift build -c release
	bin_path=$$(swift build -c release --show-bin-path); \
	for product in mac-run mac-node-dispatch macui; do \
	    /usr/bin/install -m 755 "$$bin_path/$$product" "dist/mac/$$product"; \
	done; \
	/usr/bin/install -m 755 "$$bin_path/libInject.dylib" dist/mac/libInject.dylib
	target=arm64-apple-ios26.0-macabi; \
	set -- -c release --build-system native --product Inject --scratch-path .build/zippered \
	    -Xswiftc -target-variant -Xswiftc $$target -Xcc -darwin-target-variant -Xcc $$target \
	    -Xswiftc -DCATALYST -Xcc -DCATALYST -Xlinker -lAccessibility; \
	swift build "$$@" && \
	/usr/bin/install -m 755 "$$(swift build "$$@" --show-bin-path)/libInject.dylib" dist/mac/libInject-catalyst.dylib
	codesign --force --sign - dist/mac/libInject-catalyst.dylib
	scripts/copy-hidden-ui-layer.sh dist/mac/hidden-ui
	[ "$${SIGN_IDENTITY+set}" != set ] || scripts/sign-macui.sh dist/mac/macui "$$SIGN_IDENTITY"
	scripts/configure-rrsync.sh dist/mac
	scripts/build-xcdriver.sh dist/mac/xcdriver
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
	git rev-parse HEAD > dist/vm/VERSION
	cp -R vm/src dist/vm/src
	cp vm/package.json vm/package-lock.json dist/vm/
	cd dist/vm && npm ci --omit=dev --ignore-scripts
	cp scripts/dispatch-over-ssh.sh dist/scripts/
