#!/bin/sh
# Puts the sources of the hidden-UI test layer, which a `hidden-ui` job compiles with the client's UI tests, into the
# folder given, which it replaces. `make dist` puts them beside mac-run.
set -eu
destination=${1:?usage: copy-hidden-ui-layer.sh <folder>}
repo=$(cd "$(dirname "$0")/.." && pwd)
rm -rf "$destination"
for folder in Sources/UICore Sources/XCDriverCore Sources/LiveCopyCore HiddenUILayer; do
    mkdir -p "$destination/$(basename "$folder")"
    cp "$repo/$folder"/*.swift "$destination/$(basename "$folder")/"
done
