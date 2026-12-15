#!/bin/sh
# Signs the built macui with a named code-signing identity, for `make dist SIGN_IDENTITY="..."`.
#
# Why: macOS keys the Accessibility and Screen Recording grants of an ad-hoc signed binary by its hash, so every
# build loses them. A Developer ID signature with a fixed identifier keeps them across upgrades.
# The identity is a certificate name such as "Developer ID Application: Name (TEAMID)", not a secret.
# Never falls back to ad-hoc: if signing fails, this script fails.
set -eu

macui_identifier=com.mac-node.macui

fail() {
    echo "sign-macui: $*" >&2
    exit 1
}

if [ $# -ne 2 ]; then
    echo "usage: $0 <macui-path> <identity>" >&2
    exit 64
fi
macui_path=$1
identity=$2

# A name only: "-" would mean ad-hoc, a leading "-" would be read as an option, a newline cannot be in a name.
[ -n "$identity" ] || fail "SIGN_IDENTITY is empty; give a name from 'security find-identity -v -p codesigning'"
case "$identity" in
    -*) fail "SIGN_IDENTITY must not start with '-'; give a name from 'security find-identity -v -p codesigning'" ;;
esac
newline='
'
case "$identity" in
    *"$newline"*) fail "SIGN_IDENTITY must not contain a newline" ;;
esac
[ -f "$macui_path" ] || fail "$macui_path does not exist"

# --timestamp asks Apple's timestamp server; without it the signature stops validating when the certificate expires.
if ! /usr/bin/codesign --force --sign "$identity" --identifier "$macui_identifier" --timestamp "$macui_path"; then
    fail "codesign failed for identity '$identity'. If it says the identity was not found or a key is unavailable, run 'security unlock-keychain' in this shell and make dist again (a keychain is locked over SSH). If it says the timestamp service is unavailable, this Mac cannot reach Apple's timestamp server; fix the network and make dist again. No ad-hoc fallback was made."
fi

signature_description=$(/usr/bin/codesign -dvv "$macui_path" 2>&1)
case "$signature_description" in
    *"Signature=adhoc"*) fail "$macui_path is still signed ad hoc after signing with '$identity'" ;;
esac
/usr/bin/codesign --verify --strict "$macui_path" || fail "$macui_path does not verify after signing"
echo "sign-macui: signed $macui_path as $macui_identifier with '$identity'"
