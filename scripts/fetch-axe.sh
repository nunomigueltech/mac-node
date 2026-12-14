#!/bin/sh
# Downloads the AXe release pinned in Sources/MacRunCore/AXePin.swift into a new directory under
# $HOME/mac-node-dev or under this repository's dist/ folder, checks its sha256 before unpacking, and signs it ad hoc.
# Usage: scripts/fetch-axe.sh <dest-dir>      (for example ~/mac-node-dev/axe-v2.2.0 or dist/axe-fetch)
# It never touches /usr/local or Homebrew, and it never deletes anything: the temporary download
# directory it prints may be removed by hand.
set -eu

fail() {
    echo "fetch-axe: $*" >&2
    exit 1
}

[ $# -eq 1 ] || fail "usage: $0 <dest-dir>"
destination=$1

script_dir=$(cd "$(dirname "$0")" && pwd -P)
pin_file="$script_dir/../Sources/MacRunCore/AXePin.swift"
[ -f "$pin_file" ] || fail "cannot find $pin_file"

read_pin() {
    sed -n "s/^[[:space:]]*static let $1 = \"\\(.*\\)\"[[:space:]]*\$/\\1/p" "$pin_file"
}
version=$(read_pin version)
expected_sha256=$(read_pin sha256)
url=$(read_pin url)
[ -n "$version" ] || fail "no version in $pin_file"
[ -n "$expected_sha256" ] || fail "no sha256 in $pin_file"
[ -n "$url" ] || fail "no url in $pin_file"
case "$url" in https://*) ;; *) fail "the pinned url is not https: $url" ;; esac

# The destination must be new, and its parent must really be inside $HOME/mac-node-dev or this repository's dist/.
# Both roots are optional; the destination only has to be inside one that exists.
resolve_directory() {
    (cd "$1" 2>/dev/null && pwd -P) || true
}
dev_root=$(resolve_directory "$HOME/mac-node-dev")
dist_root=$(resolve_directory "$script_dir/../dist")
[ -n "$dev_root" ] || [ -n "$dist_root" ] || fail "neither $HOME/mac-node-dev nor $script_dir/../dist exists"
[ ! -e "$destination" ] && [ ! -L "$destination" ] || fail "$destination already exists; choose a new directory"
destination_name=$(basename "$destination")
case "$destination_name" in "" | . | ..) fail "$destination is not a usable directory name" ;; esac
destination_parent=$(cd "$(dirname "$destination")" 2>/dev/null && pwd -P) || fail "the parent of $destination does not exist"
is_inside() {
    [ -n "$2" ] || return 1
    case "$1" in "$2" | "$2"/*) return 0 ;; *) return 1 ;; esac
}
if ! is_inside "$destination_parent" "$dev_root" && ! is_inside "$destination_parent" "$dist_root"; then
    fail "$destination must be inside $HOME/mac-node-dev or $script_dir/../dist (its parent is $destination_parent)"
fi
destination="$destination_parent/$destination_name"

download_dir=$(mktemp -d)
archive="$download_dir/axe.tar.gz"
echo "fetch-axe: downloading AXe $version from $url into $download_dir"
curl -fL -o "$archive" "$url" || fail "download failed; temporary directory: $download_dir"

actual_sha256=$(shasum -a 256 "$archive" | cut -d ' ' -f 1)
if [ "$actual_sha256" != "$expected_sha256" ]; then
    echo "fetch-axe: sha256 mismatch, nothing was unpacked" >&2
    echo "  expected: $expected_sha256" >&2
    echo "  actual:   $actual_sha256" >&2
    echo "  temporary directory: $download_dir" >&2
    exit 1
fi
echo "fetch-axe: sha256 verified ($actual_sha256)"

mkdir "$destination"
tar -xzf "$archive" -C "$destination"

# The tarball is either flat (axe and Frameworks/ at the top) or has one top-level directory.
payload_dir=
if [ -f "$destination/axe" ]; then
    payload_dir=$destination
    echo "fetch-axe: found a flat layout: axe is at the top of $destination"
else
    for candidate in "$destination"/*/; do
        if [ -f "${candidate}axe" ]; then
            payload_dir=${candidate%/}
            echo "fetch-axe: found a top-level directory: axe is in $payload_dir"
            break
        fi
    done
fi
[ -n "$payload_dir" ] || fail "no axe executable in the archive; unpacked into $destination, temporary directory: $download_dir"
[ -d "$payload_dir/Frameworks" ] || fail "no Frameworks directory beside $payload_dir/axe; temporary directory: $download_dir"

signed_count=0
for framework in "$payload_dir"/Frameworks/*.framework; do
    [ -d "$framework" ] || fail "no .framework in $payload_dir/Frameworks; temporary directory: $download_dir"
    codesign --force --sign - --timestamp=none "$framework"
    signed_count=$((signed_count + 1))
done
codesign --force --sign - --timestamp=none "$payload_dir/axe"

echo "fetch-axe: AXe $version is in $payload_dir"
echo "fetch-axe: signed $signed_count framework(s) and axe ad hoc"
echo "fetch-axe: link it next to mac-run with: ln -s $payload_dir <build dir>/AXe"
echo "fetch-axe: the download is still in $download_dir; delete it by hand when you like"
