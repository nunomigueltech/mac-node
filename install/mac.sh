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

install_dir=/usr/local/libexec/mac-node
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

require_root_and_admin() {
    [ "$(/usr/bin/id -u)" -eq 0 ] || fail "run it with sudo, as an admin user"
    [ -n "${SUDO_USER:-}" ] || fail "SUDO_USER is not set; run it with sudo from the admin account"
    case "$SUDO_USER" in
        builder) fail "SUDO_USER is builder; run it from the admin account" ;;
        -* | *[!A-Za-z0-9._-]*) fail "SUDO_USER '$SUDO_USER' has characters outside A-Z a-z 0-9 . _ -" ;;
    esac
    /usr/bin/dsmemberutil checkmembership -U "$SUDO_USER" -G admin | /usr/bin/grep -q -x "user is a member of the group" ||
        fail "$SUDO_USER is not an admin"
}

# --- The clone must not be changeable by anyone but root or the admin ---------------------------------

# Prints the first path that find reports for the given arguments, else nothing.
first_match() {
    /usr/bin/find "$@" -print | /usr/bin/sed -n 1p
}

refuse_if_found() {
    reason=$1
    found=$2
    [ -z "$found" ] || fail "refusing to install from this clone: $found $reason"
}

refuse_unsafe_tree() {
    tree=$1
    shift
    refuse_if_found "is owned by neither root nor $SUDO_USER" \
        "$(first_match "$tree" "$@" ! \( -user root -o -user "$SUDO_USER" \))"
    refuse_if_found "is writable by its group" "$(first_match "$tree" "$@" ! -type l -perm -0020)"
    refuse_if_found "is writable by everyone" "$(first_match "$tree" "$@" ! -type l -perm -0002)"
}

refuse_unsafe_symlinks() {
    tree=$1
    tree_real=$(/bin/realpath "$tree")
    # A link that leaves the tree, or does not resolve, would install a pointer to something the admin does not control.
    escaping_link=$(/usr/bin/find "$tree" -type l -exec /bin/sh -c '
        tree_real=$1
        shift
        for link; do
            resolved=$(/bin/realpath "$link" 2>/dev/null) || { echo "$link"; exit 0; }
            case "$resolved" in
                "$tree_real"/*) ;;
                *) echo "$link"; exit 0 ;;
            esac
        done' sh "$tree_real" {} + | /usr/bin/sed -n 1p)
    refuse_if_found "is a symlink that does not resolve to a path inside $tree" "$escaping_link"
    other_kind=$(first_match "$tree" ! -type f ! -type d ! -type l)
    refuse_if_found "is neither a file, a directory nor a symlink" "$other_kind"
}

# The sticky bit is not accepted: a clone under /tmp would let anyone replace the folder it lives in.
refuse_unsafe_clone() {
    repo_dir=$1
    built_dir=$2
    refuse_unsafe_tree "$repo_dir" -maxdepth 0
    refuse_unsafe_tree "$repo_dir/install"
    refuse_unsafe_tree "$repo_dir/dist" -maxdepth 0
    refuse_unsafe_tree "$built_dir"
    refuse_unsafe_symlinks "$built_dir"
    ancestor=$(/usr/bin/dirname "$repo_dir")
    while :; do
        refuse_unsafe_tree "$ancestor" -maxdepth 0
        [ "$ancestor" = / ] && break
        ancestor=$(/usr/bin/dirname "$ancestor")
    done
}

# --- Destinations ------------------------------------------------------------------------------

refuse_unless_root_only() {
    unsafe=$(/usr/bin/find "$1" -maxdepth 0 \( ! -user root -o -perm -0020 -o -perm -0002 \) -print)
    [ -z "$unsafe" ] || fail "$1 must be owned by root and not writable by group or others"
}

stage_root_owned_copy() {
    source_dir=$1
    stage_dir=$2
    /usr/bin/ditto --noqtn "$source_dir" "$stage_dir"
    /usr/sbin/chown -R -h root:wheel "$stage_dir"
    /usr/bin/find "$stage_dir" -type d -exec /bin/chmod 755 {} +
    /usr/bin/find "$stage_dir" -type f -perm -0100 -exec /bin/chmod 755 {} +
    /usr/bin/find "$stage_dir" -type f ! -perm -0100 -exec /bin/chmod 644 {} +
}

# Moves the old install aside, puts the staged one in its place, then deletes the old one.
replace_install_dir() {
    stage_dir=$1
    previous_dir=/usr/local/libexec/.mac-node-previous
    [ ! -e "$previous_dir" ] || fail "$previous_dir is left over from an earlier run; look at it, then remove it"
    if [ -e "$install_dir" ] || [ -L "$install_dir" ]; then
        /bin/mv "$install_dir" "$previous_dir"
    fi
    /bin/mv "$stage_dir" "$install_dir"
    if [ -e "$previous_dir" ] || [ -L "$previous_dir" ]; then
        /bin/rm -rf "$previous_dir"
    fi
}

ensure_builder_folder() {
    [ -d "$1" ] && return 0
    /usr/bin/install -d -o builder -g staff -m 755 "$1"
    echo "created $1"
}

install_build() {
    repo_dir=$(cd "$(/usr/bin/dirname "$0")/.." && pwd -P)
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

    print_next_steps
}

print_next_steps() {
    cat <<EOF

Next steps for the owner:
  1. Approve macui again. Reinstalling changes its ad-hoc signature, so the earlier grants are gone.
     With Screen Sharing open on builder's console, run on the VM: mac-test doctor --interactive
     (or on the Mac as builder: /usr/local/bin/mac-run doctor --interactive) and allow Accessibility and Screen Recording for $install_dir/macui.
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

require_root_and_admin
case "${1:-}" in
    "") install_build ;;
    authorize-key)
        [ $# -eq 1 ] || fail "usage: sudo $0 [authorize-key]"
        authorize_key
        ;;
    *) fail "usage: sudo $0 [authorize-key]" ;;
esac
