#!/bin/sh
# Installs mac-node on the Mac. The owner runs it as an admin user with sudo, from the admin's clone,
# after `make dist`:
#   sudo install/mac.sh                 install the build from dist/mac
#   sudo install/mac.sh authorize-key      make builder's VM key run only mac-node-dispatch
#   sudo install/mac.sh authorize-runner   let the GitHub runner reach mac-run over ssh to localhost (CI only)
#
# Install changes: /usr/local/libexec/mac-node/ (root-owned copy of dist/mac), the symlinks
# /usr/local/bin/{mac-run,mac-node-dispatch,macui}, and any missing folders under /Volumes/Build.
# authorize-key changes only /Users/builder/.ssh/authorized_keys, and only as builder.
# authorize-runner changes only files in /Users/builder/.ssh (authorized_keys and the runner's key, known_hosts and
# config files), and only as builder.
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
runner_key_options='from="127.0.0.1,::1",restrict'
local_host_key_file=/etc/ssh/ssh_host_ed25519_key.pub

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
  4. Only for CI: let the GitHub runner call mac-run over ssh to localhost: sudo install/mac.sh authorize-runner
  5. From the VM: mac-test doctor
EOF
}

# --- Running a script as builder ---------------------------------------------------------------

# Prints the shell functions that every builder-side script starts with. Its arguments are the command name (for messages),
# the .ssh folder, the authorized_keys file and the backup timestamp; the script's own arguments follow.
print_builder_helpers() {
    /bin/cat <<'BUILDER_HELPERS'
set -eu
PATH=/usr/bin:/bin
command_name=$1
ssh_dir=$2
keys_file=$3
backup_stamp=$4
shift 4
rollback_lines=
replacement=

add_rollback_line() {
    rollback_lines="${rollback_lines:+$rollback_lines
}$1"
}

print_rollback_lines() {
    [ -z "$rollback_lines" ] || printf '%s\n' "$rollback_lines" | /usr/bin/sed "s/^/$command_name:   /"
}

fail() {
    echo "$command_name: $*" >&2
    if [ -n "$rollback_lines" ]; then
        echo "$command_name: to roll back what this run changed:" >&2
        print_rollback_lines >&2
    fi
    exit 1
}

trap '[ -z "$replacement" ] || /bin/rm -f "$replacement"' EXIT

# $1 is a path that must be a regular file or must not exist.
require_regular_file_or_absent() {
    if [ -L "$1" ] || { [ -e "$1" ] && [ ! -f "$1" ]; }; then
        fail "$1 is a symlink or not a regular file"
    fi
}

# Copies $1 to a timestamped backup beside it and records how to restore it.
back_up_file() {
    backup="$1.mac-node-backup-$backup_stamp"
    [ ! -e "$backup" ] || fail "$backup already exists"
    /bin/cp -p "$1" "$backup"
    /bin/chmod 600 "$backup"
    echo "$command_name: backup of $1 is $backup"
    add_rollback_line "sudo -u builder /bin/cp -p $backup $1"
}

# Writing a new version of $1 goes through a temporary file beside it: start_replacement sets $replacement,
# finish_replacement moves it over $1.
start_replacement() {
    replacement=$(/usr/bin/mktemp "$1.mac-node-new.XXXXXX")
}

finish_replacement() {
    /bin/chmod 600 "$replacement"
    /bin/mv "$replacement" "$1"
    replacement=
}

case "$backup_stamp" in
    *[!0-9]*) fail "backup timestamp '$backup_stamp' is not digits" ;;
esac
[ "${#backup_stamp}" -eq 14 ] || fail "backup timestamp '$backup_stamp' is not 14 digits"

[ -d "$ssh_dir" ] && [ ! -L "$ssh_dir" ] || fail "$ssh_dir is a symlink or not a directory"
[ -f "$keys_file" ] && [ ! -L "$keys_file" ] || fail "$keys_file is a symlink or not a regular file"
BUILDER_HELPERS
}

# $1 is the command name; the other arguments are the script's own. The script is read from stdin and runs with the helpers
# above, as builder, from /, so root never writes into a folder that builder controls. The script text is fixed; every
# value reaches it as a positional argument.
run_as_builder() {
    command_name=$1
    shift
    backup_stamp=$(/bin/date +%Y%m%d%H%M%S)
    { print_builder_helpers; /bin/cat; } | (cd / && /usr/bin/sudo -u builder /bin/sh -s -- \
        "$command_name" "$builder_home/.ssh" "$builder_home/.ssh/authorized_keys" "$backup_stamp" "$@")
}

# Refuses to touch builder's ssh files while dispatch does not answer.
require_dispatch_answers_status() {
    [ -x "$bin_dir/mac-node-dispatch" ] || fail "$bin_dir/mac-node-dispatch is not installed; run sudo install/mac.sh first"
    dispatch_output=$(cd / && /usr/bin/sudo -u builder /usr/bin/env -i HOME="$builder_home" \
        SSH_ORIGINAL_COMMAND='mac-run status' "$bin_dir/mac-node-dispatch") ||
        fail "dispatch failed for 'mac-run status' as builder; fix that before changing the key"
    case "$dispatch_output" in
        "{"*) ;;
        *) fail "dispatch printed something other than JSON for 'mac-run status'; fix that before changing the key" ;;
    esac
}

# --- authorize-key -----------------------------------------------------------------------------

authorize_key() {
    require_dispatch_answers_status

    run_as_builder authorize-key "$dispatch_prefix" "$vm_host_address" <<'BUILDER_SCRIPT'
dispatch_prefix=$1
vm_host_address=$2

from_option="from=\"$vm_host_address\""
line_count=$(/usr/bin/grep -c -F -e "$from_option" "$keys_file" || true)
[ "$line_count" -eq 1 ] || fail "expected exactly one line with $from_option in $keys_file, found $line_count"

key_line=$(/usr/bin/grep -F -e "$from_option" "$keys_file")
case "$key_line" in
    "$dispatch_prefix"*) echo "authorize-key: already installed"; exit 0 ;;
esac

back_up_file "$keys_file"

start_replacement "$keys_file"
while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
        *"$from_option"*) printf '%s\n' "$dispatch_prefix$line" ;;
        *) printf '%s\n' "$line" ;;
    esac
done < "$keys_file" > "$replacement"
finish_replacement "$keys_file"

echo "authorize-key: the VM key line now starts with $dispatch_prefix$from_option"
key_line=$(/usr/bin/grep -F -e "$from_option" "$keys_file")
case "$key_line" in
    *,restrict[,\ ]*) ;;
    *) echo "authorize-key: WARNING: that line has no 'restrict' option; add it by hand" >&2 ;;
esac
echo "authorize-key: to roll back:"
print_rollback_lines
BUILDER_SCRIPT
}

# --- authorize-runner --------------------------------------------------------------------------

# Lets the GitHub runner, which runs as builder on the internal disk, reach mac-run the way the VM does: over ssh, through
# the dispatcher. A launchd process cannot touch /Volumes/Build; a process started by sshd can.
authorize_runner() {
    require_dispatch_answers_status
    [ -f "$local_host_key_file" ] || fail "$local_host_key_file does not exist; turn on Remote Login in System Settings"

    run_as_builder authorize-runner "$dispatch_prefix" "$runner_key_options" "$local_host_key_file" <<'BUILDER_SCRIPT'
dispatch_prefix=$1
runner_key_options=$2
local_host_key_file=$3

host_alias=mac-node-local
runner_key_file="$ssh_dir/mac_node_runner"
known_hosts_file="$ssh_dir/known_hosts_mac_node_local"
config_file="$ssh_dir/mac_node_local.config"

create_runner_key() {
    require_regular_file_or_absent "$runner_key_file"
    require_regular_file_or_absent "$runner_key_file.pub"
    if [ -e "$runner_key_file" ]; then
        [ -f "$runner_key_file.pub" ] || fail "$runner_key_file.pub is missing; remove $runner_key_file so both are created again"
        /bin/chmod 600 "$runner_key_file"
        echo "authorize-runner: key $runner_key_file exists"
        return 0
    fi
    [ ! -e "$runner_key_file.pub" ] || fail "$runner_key_file.pub exists without $runner_key_file; remove it first"
    /usr/bin/ssh-keygen -q -t ed25519 -N '' -C mac-node-runner -f "$runner_key_file" < /dev/null
    /bin/chmod 600 "$runner_key_file"
    echo "authorize-runner: created key $runner_key_file"
    add_rollback_line "sudo -u builder /bin/rm -f $runner_key_file $runner_key_file.pub"
}

# Adds the runner's public key to authorized_keys with the dispatcher as its forced command; sets runner_key_line.
authorize_runner_key() {
    IFS= read -r public_key_line < "$runner_key_file.pub"
    key_rest=${public_key_line#* }
    key_blob=${key_rest%% *}
    runner_key_line="$dispatch_prefix$runner_key_options $public_key_line"

    matching_lines=$(/usr/bin/grep -F -e "$key_blob" "$keys_file" || true)
    if [ "$matching_lines" = "$runner_key_line" ]; then
        echo "authorize-runner: the runner key is already in $keys_file"
        return 0
    fi
    [ -z "$matching_lines" ] || fail "$keys_file already has a line for the runner key with other options; remove that line first"

    back_up_file "$keys_file"
    start_replacement "$keys_file"
    /bin/cat "$keys_file" > "$replacement"
    if [ -n "$(/usr/bin/tail -c 1 "$keys_file")" ]; then printf '\n' >> "$replacement"; fi
    printf '%s\n' "$runner_key_line" >> "$replacement"
    finish_replacement "$keys_file"
    echo "authorize-runner: added the runner key to $keys_file"
}

# The host key comes from this Mac's own file, so nothing on the network is trusted to answer.
write_known_hosts() {
    require_regular_file_or_absent "$known_hosts_file"
    read -r host_key_type host_key_blob _ < "$local_host_key_file"
    known_hosts_line="127.0.0.1 $host_key_type $host_key_blob"
    if [ -f "$known_hosts_file" ] && [ "$(/bin/cat "$known_hosts_file")" = "$known_hosts_line" ]; then
        echo "authorize-runner: $known_hosts_file is up to date"
        return 0
    fi
    printf '%s\n' "$known_hosts_line" > "$known_hosts_file"
    /bin/chmod 600 "$known_hosts_file"
    echo "authorize-runner: wrote $known_hosts_file"
    add_rollback_line "sudo -u builder /bin/rm -f $known_hosts_file"
}

print_config() {
    /bin/cat <<'CONFIG'
Host mac-node-local
    HostName 127.0.0.1
    User builder
    IdentityFile ~/.ssh/mac_node_runner
    IdentitiesOnly yes
    BatchMode yes
    StrictHostKeyChecking yes
    UserKnownHostsFile ~/.ssh/known_hosts_mac_node_local
    ConnectTimeout 10
    ServerAliveInterval 30
CONFIG
}

# A file of its own, used with ssh -F, so builder's ~/.ssh/config is never touched.
write_config() {
    require_regular_file_or_absent "$config_file"
    config_text=$(print_config)
    if [ -f "$config_file" ] && [ "$(/bin/cat "$config_file")" = "$config_text" ]; then
        echo "authorize-runner: $config_file is up to date"
        return 0
    fi
    printf '%s\n' "$config_text" > "$config_file"
    /bin/chmod 600 "$config_file"
    echo "authorize-runner: wrote $config_file"
    add_rollback_line "sudo -u builder /bin/rm -f $config_file"
}

# Both calls use ssh the way the runner will: the alias with the config file, and no other options.
prove_runner_access() {
    status_output=$(/usr/bin/ssh -F "$config_file" "$host_alias" mac-run status < /dev/null) ||
        fail "'ssh $host_alias mac-run status' failed (ssh's message is above); check Remote Login, the key line in $keys_file and $known_hosts_file"
    case "$status_output" in
        "{"*) ;;
        *) fail "'ssh $host_alias mac-run status' printed something other than JSON" ;;
    esac
    refused_exit_code=0
    /usr/bin/ssh -F "$config_file" "$host_alias" true > /dev/null 2>&1 < /dev/null ||
        refused_exit_code=$?
    [ "$refused_exit_code" -eq 126 ] ||
        fail "'ssh $host_alias true' ended with exit code $refused_exit_code instead of 126: the runner key is not limited to the dispatcher"
    echo "authorize-runner: 'ssh $host_alias mac-run status' answers and 'ssh $host_alias true' is refused"
}

create_runner_key
authorize_runner_key
write_known_hosts
write_config
prove_runner_access
if [ -n "$rollback_lines" ]; then
    echo "authorize-runner: to roll back:"
    print_rollback_lines
fi
BUILDER_SCRIPT
}

# --- Main --------------------------------------------------------------------------------------

require_admin_account builder
case "${1:-}" in
    "") install_build ;;
    authorize-key)
        [ $# -eq 1 ] || fail "usage: sudo $0 [authorize-key | authorize-runner]"
        authorize_key
        ;;
    authorize-runner)
        [ $# -eq 1 ] || fail "usage: sudo $0 [authorize-key | authorize-runner]"
        authorize_runner
        ;;
    *) fail "usage: sudo $0 [authorize-key | authorize-runner]" ;;
esac
