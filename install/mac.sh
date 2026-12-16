#!/bin/sh
# Installs mac-node on the Mac. The owner runs it as an admin user with sudo, from the admin's clone,
# after `make dist`:
#   sudo install/mac.sh                 install the build from dist/mac
#   sudo install/mac.sh authorize-key   make builder's VM key run only mac-node-dispatch
#
# Install changes: /usr/local/libexec/mac-node/ (root-owned copy of dist/mac), the symlinks
# /usr/local/bin/{mac-run,mac-node-dispatch,macui}, and any missing folders under /Volumes/Build.
# authorize-key changes only /Users/builder/.ssh/authorized_keys, and only as builder.
# It installs no LaunchAgents: cleanup is triggered from the VM.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

bin_dir=/usr/local/bin
programs="mac-run mac-node-dispatch macui"
build_volume=/Volumes/Build
test_folders="workspaces locks ci jobs sessions packages"
builder_home=/Users/builder
vm_host_address=192.168.1.172
dispatch_prefix='command="/usr/local/bin/mac-node-dispatch",'

fail() {
    echo "install/mac.sh: $*" >&2
    exit 1
}

script_dir=$(cd "$(/usr/bin/dirname "$0")" && pwd -P)
realpath_tool=/bin/realpath
install_dir=/usr/local/libexec/mac-node

# Root sources common.sh only after it, install/ and every folder above them are real, owned by root or the admin and
# closed to group and others, so nobody else can have edited it. The sticky bit is not accepted: a clone under /tmp
# would let anyone replace the folder it lives in.
[ "$(/usr/bin/id -u)" -eq 0 ] || fail "run it with sudo, as an admin user"
[ -n "${SUDO_USER:-}" ] || fail "SUDO_USER is not set; run it with sudo from the admin account"
sourced_path=$script_dir/common.sh
while :; do
    unsafe=$(/usr/bin/find "$sourced_path" -maxdepth 0 \
        \( -type l -o ! \( -user root -o -user "$SUDO_USER" \) -o -perm -0020 -o -perm -0002 \) -print)
    [ -z "$unsafe" ] || fail "refusing to source $script_dir/common.sh: $unsafe is a symlink, is owned by neither root nor $SUDO_USER, or is writable by group or others"
    [ "$sourced_path" = / ] && break
    sourced_path=$(/usr/bin/dirname "$sourced_path")
done
. "$script_dir/common.sh"

is_admin_account() {
    /usr/bin/dsmemberutil checkmembership -U "$1" -G admin | /usr/bin/grep -q -x "user is a member of the group"
}

# --- Destinations ------------------------------------------------------------------------------

stage_root_owned_copy() {
    source_dir=$1
    stage_dir=$2
    /usr/bin/ditto --noqtn "$source_dir" "$stage_dir"
    /usr/sbin/chown -R -h root:wheel "$stage_dir"
    /usr/bin/find "$stage_dir" -type d -exec /bin/chmod 755 {} +
    /usr/bin/find "$stage_dir" -type f -perm -0100 -exec /bin/chmod 755 {} +
    /usr/bin/find "$stage_dir" -type f ! -perm -0100 -exec /bin/chmod 644 {} +
}

ensure_builder_folder() {
    [ -d "$1" ] && return 0
    /usr/bin/install -d -o builder -g staff -m 755 "$1"
    echo "created $1"
}

install_build() {
    repo_dir=$(/usr/bin/dirname "$script_dir")
    built_dir=$repo_dir/dist/mac
    [ -d "$built_dir" ] || fail "$built_dir does not exist; run make dist as $SUDO_USER first"
    refuse_unsafe_clone "$repo_dir" "$built_dir"
    for program in $programs rrsync; do
        [ -f "$built_dir/$program" ] || fail "$built_dir/$program is missing; run make dist as $SUDO_USER first"
    done
    [ -f "$built_dir/AXe/axe" ] && [ -d "$built_dir/AXe/Frameworks" ] ||
        fail "$built_dir/AXe lacks axe or Frameworks/; run make dist as $SUDO_USER first"
    [ -d "$build_volume" ] || fail "$build_volume is not mounted"

    refuse_unless_root_only /usr/local
    /usr/bin/install -d -o root -g wheel -m 755 /usr/local/libexec "$bin_dir"
    refuse_unless_root_only /usr/local/libexec
    refuse_unless_root_only "$bin_dir"

    stage_dir=$(/usr/bin/mktemp -d /usr/local/libexec/.mac-node-stage.XXXXXX)
    stage_root_owned_copy "$built_dir" "$stage_dir"
    replace_install_dir "$stage_dir"
    for program in $programs; do
        /bin/ln -sfh "$install_dir/$program" "$bin_dir/$program"
    done
    echo "installed $install_dir and linked $programs in $bin_dir"

    ensure_builder_folder "$build_volume/sims"
    ensure_builder_folder "$build_volume/mac-test"
    for folder in $test_folders; do
        ensure_builder_folder "$build_volume/mac-test/$folder"
    done

    print_macui_signature
    print_after_install
    print_next_steps
}

# Shows whether macui is ad-hoc or identity signed, which decides whether its grants survive this install.
print_macui_signature() {
    macui_signature=$(/usr/bin/codesign -dvv "$install_dir/macui" 2>&1 |
        /usr/bin/grep -E '^(Identifier|Signature|Authority|TeamIdentifier)=' || true)
    echo "macui signature ($install_dir/macui):"
    echo "$macui_signature" | /usr/bin/sed 's/^/  /'
    /usr/bin/codesign -d -r- "$install_dir/macui" 2>&1 | /usr/bin/grep '^designated' | /usr/bin/sed 's/^/  /' || true
}

# The wording is the same as MacUIGrants.ownerStep in Sources/MacRunCore/AppControl.swift.
print_after_install() {
    echo
    echo "After this install:"
    case "$macui_signature" in
        *Signature=adhoc*)
            cat <<EOF
  After every install of mac-node (macui is ad-hoc signed, so macOS ties its grants to the exact build):
  in System Settings › Privacy & Security, under Accessibility and under Screen Recording, remove the old macui
  entry first (a stale entry for the same path silently does nothing), then add $install_dir/macui again;
  at macui's first screen capture answer Allow once on the alert "… is requesting to bypass the system private window picker …".
  Check with 'mac-test doctor' (or 'mac-test doctor --interactive' on the Mac's console to trigger the prompts).
EOF
            ;;
        *)
            echo "  macui is signed with an identity, so its grants carry over as long as the same identity and identifier are used."
            ;;
    esac
}

print_next_steps() {
    cat <<EOF

Next steps for the owner:
  1. Approve macui as described under "After this install:" above (with an identity signature only the first time).
  2. Create the golden simulators, as builder at the console (after the device set was moved):
     /usr/local/bin/mac-run sims-setup
  3. Make builder's key run only the dispatcher: sudo install/mac.sh authorize-key
  4. From the VM: mac-test doctor
EOF
}

# --- authorize-key -----------------------------------------------------------------------------

authorize_key() {
    [ -x "$bin_dir/mac-node-dispatch" ] || fail "$bin_dir/mac-node-dispatch is not installed; run sudo install/mac.sh first"
    dispatch_output=$(cd / && /usr/bin/sudo -u builder /usr/bin/env -i HOME="$builder_home" \
        SSH_ORIGINAL_COMMAND='mac-run status' "$bin_dir/mac-node-dispatch") ||
        fail "dispatch failed for 'mac-run status' as builder; fix that before changing the key"
    case "$dispatch_output" in
        "{"*) ;;
        *) fail "dispatch printed something other than JSON for 'mac-run status'; fix that before changing the key" ;;
    esac

    backup_stamp=$(/bin/date +%Y%m%d%H%M%S)
    # The script text is fixed; every value reaches it as a positional argument.
    (cd / && /usr/bin/sudo -u builder /bin/sh -s -- \
        "$builder_home/.ssh" "$builder_home/.ssh/authorized_keys" "$backup_stamp" \
        "$dispatch_prefix" "$vm_host_address" <<'BUILDER_SCRIPT'
set -eu
PATH=/usr/bin:/bin
ssh_dir=$1
keys_file=$2
backup_stamp=$3
dispatch_prefix=$4
vm_host_address=$5

fail() {
    echo "authorize-key: $*" >&2
    exit 1
}

case "$backup_stamp" in
    *[!0-9]*) fail "backup timestamp '$backup_stamp' is not digits" ;;
esac
[ "${#backup_stamp}" -eq 14 ] || fail "backup timestamp '$backup_stamp' is not 14 digits"

[ -d "$ssh_dir" ] && [ ! -L "$ssh_dir" ] || fail "$ssh_dir is a symlink or not a directory"
[ -f "$keys_file" ] && [ ! -L "$keys_file" ] || fail "$keys_file is a symlink or not a regular file"

from_option="from=\"$vm_host_address\""
line_count=$(/usr/bin/grep -c -F -e "$from_option" "$keys_file" || true)
[ "$line_count" -eq 1 ] || fail "expected exactly one line with $from_option in $keys_file, found $line_count"

key_line=$(/usr/bin/grep -F -e "$from_option" "$keys_file")
case "$key_line" in
    "$dispatch_prefix"*) echo "authorize-key: already installed"; exit 0 ;;
esac

backup="$keys_file.mac-node-backup-$backup_stamp"
[ ! -e "$backup" ] || fail "$backup already exists"
/bin/cp -p "$keys_file" "$backup"
/bin/chmod 600 "$backup"

new_file=$(/usr/bin/mktemp "$ssh_dir/authorized_keys.mac-node-new.XXXXXX")
trap '/bin/rm -f "$new_file"' EXIT
while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
        *"$from_option"*) printf '%s\n' "$dispatch_prefix$line" ;;
        *) printf '%s\n' "$line" ;;
    esac
done < "$keys_file" > "$new_file"
/bin/chmod 600 "$new_file"
/bin/mv "$new_file" "$keys_file"

echo "authorize-key: the VM key line now starts with $dispatch_prefix$from_option"
key_line=$(/usr/bin/grep -F -e "$from_option" "$keys_file")
case "$key_line" in
    *,restrict[,\ ]*) ;;
    *) echo "authorize-key: WARNING: that line has no 'restrict' option; add it by hand" >&2 ;;
esac
echo "authorize-key: backup is $backup"
echo "authorize-key: to roll back: sudo -u builder /bin/cp -p $backup $keys_file"
BUILDER_SCRIPT
    )
}

# --- Main --------------------------------------------------------------------------------------

require_admin_account builder
case "${1:-}" in
    "") install_build ;;
    authorize-key)
        [ $# -eq 1 ] || fail "usage: sudo $0 [authorize-key]"
        authorize_key
        ;;
    *) fail "usage: sudo $0 [authorize-key]" ;;
esac
