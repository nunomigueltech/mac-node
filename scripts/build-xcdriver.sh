#!/bin/sh
# Builds the XCTest session driver (xcdriver/MacNodeXCDriver.xcodeproj) and copies what mac-run needs into <output-dir>:
# the products folder (MacNodeXCDriverUITests-Runner.app and MacNodeXCDriverHost.app) and MacNodeXCDriver.xctestrun.
# Usage: scripts/build-xcdriver.sh <output-dir>      (macOS only; the output directory must not exist yet)
# The derived data stays in .build/xcdriver-derived of this clone (git-ignored) and is reused by the next build.
# The script deletes nothing.
set -eu

fail() {
    echo "build-xcdriver: $*" >&2
    exit 1
}

if [ $# -ne 1 ]; then
    echo "usage: $0 <output-dir>" >&2
    exit 64
fi
output_dir=$1
[ ! -e "$output_dir" ] && [ ! -L "$output_dir" ] || fail "$output_dir already exists; choose a new directory"

script_dir=$(cd "$(dirname "$0")" && pwd -P)
project="$script_dir/../xcdriver/MacNodeXCDriver.xcodeproj"
[ -d "$project" ] || fail "cannot find $project"

derived_data="$script_dir/../.build/xcdriver-derived"

xcodebuild build-for-testing \
    -project "$project" \
    -scheme MacNodeXCDriver \
    -configuration Release \
    -destination "platform=macOS" \
    -derivedDataPath "$derived_data"

products_dir="$derived_data/Build/Products"
xctestrun=$(find "$products_dir" -maxdepth 1 -name '*.xctestrun' | head -n 1)
[ -n "$xctestrun" ] || fail "xcodebuild produced no .xctestrun in $products_dir"

mkdir -p "$output_dir"
# The .xctestrun refers to the product folders by name, relative to its own folder.
for product_folder in "$products_dir"/*/; do
    cp -R "${product_folder%/}" "$output_dir/"
done
cp "$xctestrun" "$output_dir/MacNodeXCDriver.xctestrun"
echo "build-xcdriver: wrote $output_dir"
