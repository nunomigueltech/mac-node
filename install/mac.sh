#!/bin/sh
# Installs mac-node on the Mac. The owner runs it as an admin user with sudo, from the admin's clone,
# after `make dist`:
#   sudo install/mac.sh                 install the build from dist/mac
#   sudo install/mac.sh rollback         swap the install with the one the last install replaced
#   sudo install/mac.sh authorize-key      make builder's VM key run only mac-node-dispatch
#   sudo install/mac.sh authorize-runner   let the GitHub runners reach mac-run over ssh to localhost (CI only; once per Mac)
#
# Install changes: /usr/local/libexec/mac-node/ (root-owned copy of dist/mac, with libInject.dylib and libInject-catalyst.dylib, hidden-ui/, AXe/ and the
# XCTest session driver in xcdriver/), the symlinks /usr/local/bin/{mac-run,mac-node-dispatch,macui}, and any missing
# folders under /Volumes/Build.
# authorize-key and authorize-runner change the key file that sshd reads for builder: /Users/builder/.ssh/authorized_keys
# as builder, or a root-owned file (such as /etc/ssh/authorized_keys/builder) as root. authorize-runner also changes the
# runner's key, known_hosts and config files in /Users/builder/.ssh, as builder.
# It installs no LaunchAgents: cleanup is triggered from the VM.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
LC_ALL=C
export PATH LC_ALL

bin_dir=/usr/local/bin
programs="mac-run mac-node-dispatch macui"
xcdriver_runner_app=Release/MacNodeXCDriverUITests-Runner.app
build_volume=/Volumes/Build
test_folders="workspaces locks ci jobs sessions packages"
builder_home=/Users/builder
vm_host_address=192.168.1.172
dispatch_prefix='command="/usr/local/bin/mac-node-dispatch",'
runner_key_options='from="127.0.0.1,::1",restrict'
local_host_key_file=/etc/ssh/ssh_host_ed25519_key.pub
ed25519_blob_length=68

fail() {
    echo "install/mac.sh: $*" >&2
    exit 1
}

script_dir=$(cd "$(/usr/bin/dirname "$0")" && pwd -P)
realpath_tool=/bin/realpath
install_dir=/usr/local/libexec/mac-node
version_path=VERSION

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
    for program in $programs rrsync libInject.dylib libInject-catalyst.dylib; do
        [ -f "$built_dir/$program" ] || fail "$built_dir/$program is missing; run make dist as $SUDO_USER first"
    done
    [ -f "$built_dir/AXe/axe" ] && [ -d "$built_dir/AXe/Frameworks" ] ||
        fail "$built_dir/AXe lacks axe or Frameworks/; run make dist as $SUDO_USER first"
    [ -f "$built_dir/xcdriver/MacNodeXCDriver.xctestrun" ] && [ -d "$built_dir/xcdriver/$xcdriver_runner_app" ] ||
        fail "$built_dir/xcdriver lacks MacNodeXCDriver.xctestrun or $xcdriver_runner_app; run make dist as $SUDO_USER first"
    [ -f "$built_dir/hidden-ui/HiddenUILayer/HiddenCopy.swift" ] ||
        fail "$built_dir/hidden-ui lacks the test layer of hidden-ui jobs; run make dist as $SUDO_USER first"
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

rollback_install() {
    refuse_unless_root_only /usr/local
    refuse_unless_root_only /usr/local/libexec
    swap_with_previous_install
    echo "rolled back $install_dir to the previous install"
    print_macui_signature
    print_after_install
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
    echo "  The XCTest driver ($install_dir/xcdriver, the default for macOS UI sessions) needs no privacy grant."
    case "$macui_signature" in
        *Signature=adhoc*)
            cat <<EOF
  Only if you use driver: macui sessions, after every install of mac-node (macui is ad-hoc signed, so macOS ties its grants to the exact build):
  in System Settings › Privacy & Security, under Accessibility and under Screen Recording, remove the old macui
  entry first (a stale entry for the same path silently does nothing), then add $install_dir/macui again;
  at macui's first screen capture answer Allow once on the alert "… is requesting to bypass the system private window picker …".
  Check with 'mac-test doctor' (or 'mac-test doctor --interactive' on the Mac's console to trigger the prompts).
EOF
            ;;
        *)
            echo "  Only if you use driver: macui sessions: macui is signed with an identity, so its grants carry over as long as the same identity and identifier are used."
            ;;
    esac
}

print_next_steps() {
    cat <<EOF

Next steps for the owner:
  1. Only if you use driver: macui sessions, approve macui as described under "After this install:" above (with an
     identity signature only the first time). The default XCTest driver in $install_dir/xcdriver is ad-hoc signed and
     needs no privacy grant.
  2. Create the golden simulators, as builder at the console (after the device set was moved):
     /usr/local/bin/mac-run sims-setup
  3. Make builder's key run only the dispatcher: sudo install/mac.sh authorize-key
  4. Only for CI: let the GitHub runners call mac-run over ssh to localhost: sudo install/mac.sh authorize-runner
     Run it once per Mac: every runner instance runs as builder and shares its key and alias.
  5. From the VM: mac-test doctor
EOF
}

# --- The file sshd reads for builder's keys ----------------------------------------------------

builder_keys_file=$builder_home/.ssh/authorized_keys
runner_config_file=$builder_home/.ssh/mac_node_local.config

# Prints $1 (one word of sshd's AuthorizedKeysFile) with %h, %u and %% expanded and a relative path made absolute below
# builder's home, or stops. sshd does not expand '~', so a word with one is refused.
expand_keys_file_word() {
    case "$1" in
        "" | none | *[!A-Za-z0-9._/%-]*) fail "AuthorizedKeysFile for builder has the word '$1', which this script does not handle; $keys_file_hint" ;;
    esac
    expanded_word=$(printf '%s' "$1" | /usr/bin/sed -e 's|%%|@|g' -e 's|%h|'"$builder_home"'|g' -e 's|%u|builder|g')
    case "$expanded_word" in
        *%* | .. | ../* | */../* | */..) fail "AuthorizedKeysFile for builder has the word '$1', which this script does not expand; $keys_file_hint" ;;
    esac
    expanded_word=$(printf '%s' "$expanded_word" | /usr/bin/sed 's|@|%|g')
    case "$expanded_word" in
        /*) printf '%s\n' "$expanded_word" ;;
        *) printf '%s\n' "$builder_home/$expanded_word" ;;
    esac
}

# Sets sshd_keys_file and sshd_keys_account (builder or root) to the one file this script edits for builder's public keys,
# from what sshd would use for a client at address $1. Plain `sshd -T` does not show a setting made in a `Match User builder`
# block, so the user, host and address are given (both host and address are the client's); Match blocks that test
# LocalAddress, LocalPort or RDomain are not evaluated.
#   - Every word below builder's home (the default lists .ssh/authorized_keys and .ssh/authorized_keys2): builder's own
#     file, which must be one of them.
#   - A single absolute path outside builder's home: a root-managed file, checked here, and sshd_keys_file is its real path.
#   - Anything else stops.
find_sshd_keys_file() {
    sshd_query=user=builder,host=$1,addr=$1
    keys_file_hint="check AuthorizedKeysFile (and the Match blocks for builder) in /etc/ssh/sshd_config and /etc/ssh/sshd_config.d, and compare 'sshd -T -C $sshd_query'"
    sshd_settings=$(/usr/sbin/sshd -T -C "$sshd_query") ||
        fail "'sshd -T -C $sshd_query' failed (its message is above); check that sshd_config and its includes are valid"
    setting_lines=$(printf '%s\n' "$sshd_settings" | /usr/bin/sed -n 's/^authorizedkeysfile //p')
    setting_count=$(printf '%s\n' "$setting_lines" | /usr/bin/grep -c .) || true
    [ "$setting_count" -eq 1 ] || fail "'sshd -T -C $sshd_query' printed $setting_count authorizedkeysfile lines, expected 1; $keys_file_hint"

    word_count=0
    words_below_home=0
    includes_builder_keys_file=no
    set -f
    for setting_word in $setting_lines; do
        keys_word=$(expand_keys_file_word "$setting_word")
        word_count=$((word_count + 1))
        case "$keys_word" in
            "$builder_home"/*) words_below_home=$((words_below_home + 1)) ;;
        esac
        if [ "$keys_word" = "$builder_keys_file" ]; then includes_builder_keys_file=yes; fi
        last_keys_word=$keys_word
    done
    set +f
    [ "$word_count" -ge 1 ] || fail "AuthorizedKeysFile for builder is empty; $keys_file_hint"

    if [ "$words_below_home" -eq "$word_count" ]; then
        [ "$includes_builder_keys_file" = yes ] ||
            fail "sshd does not read $builder_keys_file for builder (AuthorizedKeysFile is '$setting_lines'); $keys_file_hint"
        sshd_keys_file=$builder_keys_file
        sshd_keys_account=builder
    elif [ "$word_count" -eq 1 ] && [ "$words_below_home" -eq 0 ]; then
        require_no_keys_command
        resolve_root_managed_keys_file "$last_keys_word"
        sshd_keys_account=root
    else
        fail "AuthorizedKeysFile for builder is '$setting_lines': this script handles either words below builder's home or one path outside it, not a mix; $keys_file_hint"
    fi
}

# Keys can also come from AuthorizedKeysCommand, which this script cannot vouch for.
require_no_keys_command() {
    keys_command=$(printf '%s\n' "$sshd_settings" | /usr/bin/sed -n 's/^authorizedkeyscommand //p')
    case "$keys_command" in
        "" | none) ;;
        *) fail "sshd also takes builder's keys from AuthorizedKeysCommand '$keys_command'; this script cannot vouch for keys from a command; $keys_file_hint" ;;
    esac
}

# $1 is a path. Refuses it unless every folder above it, up to /, is root-only. The folders are checked as they are named,
# without following links. The only links accepted are macOS's own /etc, /var and /tmp: a link directly under /, owned by
# root, that leads to /private plus its own path. Where it leads is checked by the walk over the resolved path. Any other link
# could lead through a place that builder controls, so the key file must be named by its real path.
require_root_only_folders_above() {
    checked_folder=$(/usr/bin/dirname "$1")
    while :; do
        if [ -L "$checked_folder" ]; then
            [ "$(/usr/bin/dirname "$checked_folder")" = / ] && [ "$("$realpath_tool" "$checked_folder")" = "/private$checked_folder" ] ||
                fail "$checked_folder is a link; name the key file by its real path in sshd's AuthorizedKeysFile"
            [ -z "$(/usr/bin/find "$checked_folder" -maxdepth 0 ! -user root -print)" ] ||
                fail "$checked_folder, on the path of the file sshd reads for builder, is a link not owned by root"
        else
            refuse_unless_root_only "$checked_folder"
        fi
        [ "$checked_folder" = / ] && break
        checked_folder=$(/usr/bin/dirname "$checked_folder")
    done
}

# $1 is the configured path of a key file that is not builder's own. It belongs to root: builder must not be able to write
# it or to change what the path leads to, and sshd, which reads it as builder, must be able to read it. The path is checked
# as sshd opens it (the folders as named, then again as resolved); sshd_keys_file is set to its real path.
resolve_root_managed_keys_file() {
    [ -e "$1" ] || fail "$1, the file sshd reads for builder, does not exist; the owner must create it (as root, mode 644)"
    [ -f "$1" ] && [ ! -L "$1" ] || fail "$1, the file sshd reads for builder, is a symlink or not a regular file"
    require_root_only_folders_above "$1"
    real_keys_dir=$("$realpath_tool" "$(/usr/bin/dirname "$1")")
    sshd_keys_file=${real_keys_dir%/}/$(/usr/bin/basename "$1")
    [ -z "$(/usr/bin/find "$sshd_keys_file" -maxdepth 0 ! -perm -0004 -print)" ] ||
        fail "$sshd_keys_file must be readable by others: sshd reads it as builder"
    refuse_unless_root_only "$sshd_keys_file"
    require_root_only_folders_above "$sshd_keys_file"
}

# --- Running a script as builder or as root ----------------------------------------------------

# Prints the shell functions that every script starts with. Its arguments are the command name (for messages), the backup
# timestamp and the account the script runs as (builder or root); the script's own arguments follow.
print_script_helpers() {
    /bin/cat <<'SCRIPT_HELPERS'
set -eu
PATH=/usr/bin:/bin
LC_ALL=C
export LC_ALL
command_name=$1
backup_stamp=$2
acting_as=$3
shift 3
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

case "$acting_as" in
    builder) rollback_command="sudo -u builder" ;;
    root) rollback_command=sudo ;;
    *) fail "unknown account '$acting_as'" ;;
esac

case "$backup_stamp" in
    *[!0-9]*) fail "backup timestamp '$backup_stamp' is not digits" ;;
esac
[ "${#backup_stamp}" -eq 14 ] || fail "backup timestamp '$backup_stamp' is not 14 digits"

# $1 is a folder that must be a real directory.
require_plain_directory() {
    [ -d "$1" ] && [ ! -L "$1" ] || fail "$1 is a symlink or not a directory"
}

# The script sets $keys_file first. Builder's own file and its folder are checked here, as builder; a root-managed file was
# checked by the caller, as root.
require_plain_keys_file() {
    if [ "$acting_as" = builder ]; then require_plain_directory "$(/usr/bin/dirname "$keys_file")"; fi
    [ -f "$keys_file" ] && [ ! -L "$keys_file" ] || fail "$keys_file is a symlink or not a regular file"
}

# $1 is a path that must be a regular file or must not exist.
require_regular_file_or_absent() {
    if [ -L "$1" ] || { [ -e "$1" ] && [ ! -f "$1" ]; }; then
        fail "$1 is a symlink or not a regular file"
    fi
}

# Copies $1 to a timestamped backup beside it and records how to restore it. Builder's backup is mode 600. A root-managed
# file keeps its mode in the backup, and is restored without -p, so that the live file keeps its owner and mode.
back_up_file() {
    backup="$1.mac-node-backup-$backup_stamp"
    [ ! -e "$backup" ] || fail "$backup already exists"
    /bin/cp -p "$1" "$backup"
    if [ "$acting_as" = builder ]; then
        /bin/chmod 600 "$backup"
        add_rollback_line "$rollback_command /bin/cp -p $backup $1"
    else
        add_rollback_line "$rollback_command /bin/cp $backup $1"
    fi
    echo "$command_name: backup of $1 is $backup"
}

# Writing a new version of $1 goes through a temporary file beside it: start_replacement sets $replacement; its cp -p carries
# the mode and, for a root-owned file, the owner of $1. finish_replacement moves it over $1; builder's own file is set to
# mode 600, a root-managed one keeps its mode.
start_replacement() {
    replacement=$(/usr/bin/mktemp "$1.mac-node-new.XXXXXX")
    /bin/cp -p "$1" "$replacement"
}

finish_replacement() {
    if [ "$acting_as" = builder ]; then /bin/chmod 600 "$replacement"; fi
    /bin/mv "$replacement" "$1"
    replacement=
}
SCRIPT_HELPERS
}

# Runs the command in $2... from / as builder (through sudo), or, for the account root, as root. $1 is the account.
run_from_slash_as() {
    run_account=$1
    shift
    case "$run_account" in
        builder) (cd / && /usr/bin/sudo -u builder "$@") ;;
        root) (cd / && "$@") ;;
        *) fail "unknown account '$run_account'" ;;
    esac
}

# $1 is the account (builder or root), $2 the command name; the other arguments are the script's own. The script is read from
# stdin and runs with the helpers above. As builder, root never writes into a folder that builder controls. The script text is
# fixed; every value reaches it as an argument.
run_as() {
    account=$1
    command_name=$2
    shift 2
    backup_stamp=$(/bin/date +%Y%m%d%H%M%S)
    { print_script_helpers; /bin/cat; } | run_from_slash_as "$account" /bin/sh -s -- "$command_name" "$backup_stamp" "$account" "$@"
}

# Runs the script that the function $2 prints on the file sshd reads for builder's keys, which find_sshd_keys_file has set,
# as the account that owns that file. The first script argument is the file; the other arguments are the script's own.
run_on_sshd_keys_file() {
    command_name=$1
    script_printer=$2
    shift 2
    "$script_printer" | run_as "$sshd_keys_account" "$command_name" "$sshd_keys_file" "$@"
}

# Refuses to touch builder's ssh files while dispatch does not answer.
require_dispatch_answers_status() {
    [ -x "$bin_dir/mac-node-dispatch" ] || fail "$bin_dir/mac-node-dispatch is not installed; run sudo install/mac.sh first"
    dispatch_output=$(run_from_slash_as builder /usr/bin/env -i HOME="$builder_home" \
        SSH_ORIGINAL_COMMAND='mac-run status' "$bin_dir/mac-node-dispatch") ||
        fail "dispatch failed for 'mac-run status' as builder; fix that before changing the key"
    case "$dispatch_output" in
        "{"*) ;;
        *) fail "dispatch printed something other than JSON for 'mac-run status'; fix that before changing the key" ;;
    esac
}

# --- authorize-key -----------------------------------------------------------------------------

print_authorize_key_script() {
    /bin/cat <<'AUTHORIZE_KEY_SCRIPT'
keys_file=$1
dispatch_prefix=$2
vm_host_address=$3

require_plain_keys_file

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
AUTHORIZE_KEY_SCRIPT
}

authorize_key() {
    require_dispatch_answers_status
    find_sshd_keys_file "$vm_host_address"
    run_on_sshd_keys_file authorize-key print_authorize_key_script "$dispatch_prefix" "$vm_host_address"
}

# --- authorize-runner --------------------------------------------------------------------------

# Builder's side of authorize-runner: the key pair, the known_hosts file and the config file, all in builder's .ssh folder.
print_runner_files_script() {
    /bin/cat <<'RUNNER_FILES_SCRIPT'
ssh_dir=$1
local_host_key_file=$2

runner_key_file="$ssh_dir/mac_node_runner"
known_hosts_file="$ssh_dir/known_hosts_mac_node_local"
config_file="$ssh_dir/mac_node_local.config"

require_plain_directory "$ssh_dir"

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
    add_rollback_line "$rollback_command /bin/rm -f $runner_key_file $runner_key_file.pub"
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
    add_rollback_line "$rollback_command /bin/rm -f $known_hosts_file"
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
    add_rollback_line "$rollback_command /bin/rm -f $config_file"
}

create_runner_key
write_known_hosts
write_config
if [ -n "$rollback_lines" ]; then
    echo "authorize-runner: to roll back:"
    print_rollback_lines
fi
RUNNER_FILES_SCRIPT
}

# Appends a line for the runner's key to the key file sshd reads, unless a line with that key is there already.
print_runner_key_line_script() {
    /bin/cat <<'RUNNER_KEY_LINE_SCRIPT'
keys_file=$1
line_start=$2
key_blob=$3

require_plain_keys_file

matching_lines=$(/usr/bin/grep -F -e "$key_blob" "$keys_file" || true)
matching_count=$(printf '%s\n' "$matching_lines" | /usr/bin/grep -c . || true)
if [ "$matching_count" -gt 1 ]; then
    fail "$keys_file has $matching_count lines for the runner key; keep one line, starting with $line_start"
elif [ "$matching_count" -eq 1 ]; then
    case "$matching_lines" in
        "$line_start" | "$line_start "*) echo "authorize-runner: the runner key is already in $keys_file"; exit 0 ;;
        *) fail "$keys_file has a line for the runner key with other options; remove that line first" ;;
    esac
fi

back_up_file "$keys_file"
start_replacement "$keys_file"
/bin/cat "$keys_file" > "$replacement"
if [ -n "$(/usr/bin/tail -c 1 "$keys_file")" ]; then printf '\n' >> "$replacement"; fi
printf '%s mac-node-runner\n' "$line_start" >> "$replacement"
finish_replacement "$keys_file"
echo "authorize-runner: added the runner key to $keys_file"
echo "authorize-runner: to roll back:"
print_rollback_lines
RUNNER_KEY_LINE_SCRIPT
}

# Sets runner_line_start and runner_key_blob from the runner's public key, which builder wrote and root must not trust: it is
# read by builder, only if it is a regular file (so that a FIFO or a symlink is refused, not followed), and only its first
# 512 bytes. Only the key type and blob are used, after they are checked; the rest of the line is dropped.
read_runner_public_key() {
    public_key_file=$builder_home/.ssh/mac_node_runner.pub
    public_key_line=$(run_from_slash_as builder /bin/sh -c \
        '[ -f "$1" ] && [ ! -L "$1" ] && /usr/bin/head -n 1 "$1" | /usr/bin/head -c 512' sh "$public_key_file") ||
        fail "$public_key_file is missing, a symlink or not a regular file"
    key_type=${public_key_line%% *}
    key_rest=${public_key_line#* }
    runner_key_blob=${key_rest%% *}
    [ "$key_type" = ssh-ed25519 ] || fail "$public_key_file does not start with ssh-ed25519"
    case "$runner_key_blob" in
        "" | *[!A-Za-z0-9+/=]*) fail "the key in $public_key_file has characters outside A-Z a-z 0-9 + / =" ;;
    esac
    [ "${#runner_key_blob}" -eq "$ed25519_blob_length" ] || fail "the key in $public_key_file is not $ed25519_blob_length characters long"
    runner_line_start="$dispatch_prefix$runner_key_options $key_type $runner_key_blob"
}

# Runs ssh as builder the way the runner will: the alias with the config file, and no other options.
run_runner_ssh() {
    run_from_slash_as builder /usr/bin/env -i HOME="$builder_home" /usr/bin/ssh -F "$runner_config_file" mac-node-local "$@" < /dev/null
}

# The runner's ssh call must reach mac-run, and anything else must be refused by the dispatcher (exit code 126).
prove_runner_access() {
    status_output=$(run_runner_ssh mac-run status) ||
        fail "'ssh mac-node-local mac-run status' failed (ssh's message is above); check Remote Login, the runner's key line in the key file sshd reads for builder, and ~builder/.ssh/known_hosts_mac_node_local; the rollback lines printed above undo this run"
    case "$status_output" in
        "{"*) ;;
        *) fail "'ssh mac-node-local mac-run status' printed something other than JSON" ;;
    esac
    refused_exit_code=0
    run_runner_ssh true > /dev/null 2>&1 || refused_exit_code=$?
    [ "$refused_exit_code" -eq 126 ] ||
        fail "'ssh mac-node-local true' ended with exit code $refused_exit_code instead of 126: the runner key is not limited to the dispatcher"
    echo "authorize-runner: 'ssh mac-node-local mac-run status' answers and 'ssh mac-node-local true' is refused"
}

# Lets the GitHub runner, which runs as builder on the internal disk, reach mac-run the way the VM does: over ssh, through
# the dispatcher. A launchd process cannot touch /Volumes/Build; a process started by sshd can.
authorize_runner() {
    require_dispatch_answers_status
    [ -f "$local_host_key_file" ] || fail "$local_host_key_file does not exist; turn on Remote Login in System Settings"
    find_sshd_keys_file 127.0.0.1

    print_runner_files_script | run_as builder authorize-runner "$builder_home/.ssh" "$local_host_key_file"
    read_runner_public_key
    run_on_sshd_keys_file authorize-runner print_runner_key_line_script "$runner_line_start" "$runner_key_blob"
    prove_runner_access
}

# --- Main --------------------------------------------------------------------------------------

require_admin_account builder
usage="usage: sudo $0 [rollback | authorize-key | authorize-runner]"
case "${1:-}" in
    "") install_build ;;
    rollback)
        [ $# -eq 1 ] || fail "$usage"
        rollback_install
        ;;
    authorize-key)
        [ $# -eq 1 ] || fail "$usage"
        authorize_key
        ;;
    authorize-runner)
        [ $# -eq 1 ] || fail "$usage"
        authorize_runner
        ;;
    *) fail "$usage" ;;
esac
