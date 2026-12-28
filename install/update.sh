#!/bin/sh
# Updates the installed mac-node on the VM and the Mac. Only the owner runs it, on their own computer (macOS or
# Linux), which needs nothing but sh and ssh. This one file can be copied there; `--help` explains it.
#
# Each machine does its own work in its admin's clone, at the one commit the owner confirmed. The Mac is installed
# first, because a new Mac with an old VM client is the safe order. What the next run must remember (the last commit
# installed, a drain that is still to be resumed) is kept in the git config of the VM's clone.
set -eu
umask 022
LC_ALL=C
export LC_ALL

mac_test=/usr/local/bin/mac-test
# Both can be overridden only so that the tests can run against a temporary folder.
vm_install_dir=${MAC_NODE_VM_INSTALL_DIR:-/usr/local/lib/mac-node}
mac_install_dir=${MAC_NODE_MAC_INSTALL_DIR:-/usr/local/libexec/mac-node}

print_help() {
    cat <<'HELP'
usage: sh update.sh [--check | --force | --rollback | --help]

  (no option)  show what is new, ask, then build, drain, install, check and resume
  --check      only show what is new, and which configuration and connections are used
  --force      reinstall both machines, also when they are current
  --rollback   put back the installs that the last update replaced

Configuration: ~/.config/mac-node/update.conf on this computer, made from install/update.conf.example.
It must be yours and not writable by group or others. Lines are "key = value"; # starts a comment.

  vm_ssh      required. SSH destination of your admin account on the VM: user@host or an alias of ~/.ssh/config
  mac_ssh     required. SSH destination of the admin account on the Mac
  vm_clone    your mac-node clone on the VM (default ~/mac-node)
  mac_clone   the admin's mac-node clone on the Mac (default ~/mac-node)
  agent_user  the VM account the agents run as, which holds the Mac key (default paseo)

Ports and keys belong in ~/.ssh/config. To change machines, edit this file.
HELP
}

say() {
    echo "update: $*"
}

fail() {
    echo "update: $*" >&2
    exit 1
}

parse_arguments() {
    mode=update
    while [ $# -gt 0 ]; do
        case "$1" in
            --help | -h)
                print_help
                exit 0
                ;;
            --check | --force | --rollback)
                [ "$mode" = update ] || fail "give only one of --check, --force and --rollback"
                mode=${1#--}
                ;;
            *)
                echo "update: unknown argument '$1'" >&2
                print_help >&2
                exit 64
                ;;
        esac
        shift
    done
}

# --- Configuration -------------------------------------------------------------------------------

trim() {
    printf '%s' "$1" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'
}

explain_missing_config() {
    cat >&2 <<MISSING
update: $config_file does not exist. Create it from the example, then set vm_ssh and mac_ssh:
  mkdir -p ~/.config/mac-node
  scp '<you>@<VM address>:mac-node/install/update.conf.example' ~/.config/mac-node/update.conf
  chmod 600 ~/.config/mac-node/update.conf
MISSING
    exit 1
}

refuse_unsafe_config_file() {
    [ -f "$config_file" ] || explain_missing_config
    [ -O "$config_file" ] || fail "$config_file is not owned by you"
    loose=$(find -L "$config_file" -prune \( -perm -020 -o -perm -002 \) -print)
    [ -z "$loose" ] || fail "$config_file is writable by group or others; run: chmod 600 $config_file"
}

# The values reach ssh and a remote shell, so each kind allows only characters that mean nothing to either.
check_config_value() {
    case "$2" in
        "") fail "$config_file: $1 is empty" ;;
        -*) fail "$config_file: $1 must not start with -" ;;
    esac
    case "$1" in
        vm_ssh | mac_ssh) unsafe='*[!A-Za-z0-9._@-]*' ;;
        vm_clone | mac_clone) unsafe='*[!A-Za-z0-9._/~-]*' ;;
        agent_user) unsafe='*[!A-Za-z0-9._-]*' ;;
    esac
    # shellcheck disable=SC2254
    case "$2" in
        $unsafe) fail "$config_file: $1 has characters that are not allowed: $2" ;;
    esac
    case "$2" in
        ?*~*) fail "$config_file: $1 may use ~ only at its start" ;;
    esac
}

# The file is parsed, never sourced.
read_config() {
    config_file=$HOME/.config/mac-node/update.conf
    refuse_unsafe_config_file
    vm_ssh=
    mac_ssh=
    vm_clone=
    mac_clone=
    agent_user=
    seen_keys=' '
    while IFS= read -r line || [ -n "$line" ]; do
        line=$(trim "${line%%#*}")
        [ -n "$line" ] || continue
        case "$line" in
            *=*) ;;
            *) fail "$config_file: not a 'key = value' line: $line" ;;
        esac
        key=$(trim "${line%%=*}")
        value=$(trim "${line#*=}")
        case "$key" in
            vm_ssh | mac_ssh | vm_clone | mac_clone | agent_user) ;;
            *) fail "$config_file: unknown key '$key'" ;;
        esac
        case "$seen_keys" in
            *" $key "*) fail "$config_file: '$key' is set twice" ;;
        esac
        seen_keys="$seen_keys$key "
        check_config_value "$key" "$value"
        case "$key" in
            vm_ssh) vm_ssh=$value ;;
            mac_ssh) mac_ssh=$value ;;
            vm_clone) vm_clone=$value ;;
            mac_clone) mac_clone=$value ;;
            agent_user) agent_user=$value ;;
        esac
    done < "$config_file"
    [ -n "$vm_ssh" ] || fail "$config_file: vm_ssh is not set"
    [ -n "$mac_ssh" ] || fail "$config_file: mac_ssh is not set"
    agent_user=${agent_user:-paseo}
    vm_dir=$(as_remote_path "${vm_clone:-~/mac-node}")
    mac_dir=$(as_remote_path "${mac_clone:-~/mac-node}")
}

# A leading ~ is written as $HOME, which the remote shell expands inside double quotes.
as_remote_path() {
    case "$1" in
        "~") printf '%s' '$HOME' ;;
        "~/"*) printf '%s/%s' '$HOME' "${1#??}" ;;
        *) printf '%s' "$1" ;;
    esac
}

# --- The connections -----------------------------------------------------------------------------

# One shared connection per machine, so each login is asked for once. The socket path must stay under 104 bytes.
open_connections() {
    socket_root=${TMPDIR:-/tmp}
    socket_root=${socket_root%/}
    [ "${#socket_root}" -le 60 ] || socket_root=/tmp
    control_dir=$(mktemp -d "$socket_root/mnu.XXXXXX")
    open_connection "$vm_ssh" vm
    open_connection "$mac_ssh" mac
}

open_connection() {
    ssh -f -N -a -o ControlMaster=yes -o ControlPersist=yes -o ControlPath="$control_dir/$2" \
        -o ServerAliveInterval=15 -o ServerAliveCountMax=8 "$1" ||
        fail "cannot log in to $1; nothing was changed"
}

close_connections() {
    [ -n "$control_dir" ] || return 0
    ssh -o ControlPath="$control_dir/vm" -O exit "$vm_ssh" > /dev/null 2>&1 || true
    ssh -o ControlPath="$control_dir/mac" -O exit "$mac_ssh" > /dev/null 2>&1 || true
    rm -rf "$control_dir"
}

# Runs the script $4, which must hold no single quote, in the login shell (for its PATH) of the machine $1, over its
# shared connection $2. $3 is -n, or -t when sudo must be able to ask for a password and Ctrl-C must reach the script.
run_remote() {
    ssh "$3" -a -o ControlPath="$control_dir/$2" -o ServerAliveInterval=15 -o ServerAliveCountMax=8 \
        "$1" "exec \"\$SHELL\" -lc '$4'"
}

on_vm() {
    run_remote "$vm_ssh" vm -n "$1"
}

on_mac() {
    run_remote "$mac_ssh" mac -n "$1"
}

on_vm_terminal() {
    run_remote "$vm_ssh" vm -t "$1"
}

on_mac_terminal() {
    run_remote "$mac_ssh" mac -t "$1"
}

read_commit() {
    grep -E '^[0-9a-f]{40}' | tail -n 1 | cut -c 1-40
}

read_vm_setting() {
    on_vm "git -C \"$vm_dir\" config macnode.$1 || true" | tail -n 1
}

# --- Checks before anything changes --------------------------------------------------------------

# $1 is on_vm or on_mac, $2 the machine's name, $3 the clone, $4 the group that may use sudo there.
check_machine() {
    "$1" "cd \"$3\" 2>/dev/null || { echo \"update: there is no clone in $3 on the $2\" >&2; exit 1; }
        [ \"\$(git symbolic-ref --short HEAD)\" = main ] || { echo \"update: the clone on the $2 is not on main\" >&2; exit 1; }
        [ -z \"\$(git status --porcelain)\" ] || { echo \"update: the clone on the $2 has local changes\" >&2; exit 1; }
        id -Gn | grep -q -w $4 || { echo \"update: the $2 account cannot use sudo (not in group $4)\" >&2; exit 1; }" ||
        fail "the $2 is not ready; nothing was changed"
}

check_machines() {
    check_machine on_vm VM "$vm_dir" sudo
    check_machine on_mac Mac "$mac_dir" admin
    on_vm "[ \"\$(id -un)\" != $agent_user ] && [ \"\$(id -u)\" -ne 0 ]" ||
        fail "vm_ssh must be your admin account, not $agent_user or root"
}

# Prints the commit of origin/main as the clone in $2 on the machine $1 (on_vm or on_mac) sees it now.
fetch_target() {
    fetch_output=$("$1" "cd \"$2\" && git fetch --quiet origin && git merge-base --is-ancestor HEAD origin/main && git rev-parse origin/main") ||
        return 1
    printf '%s\n' "$fetch_output" | read_commit
}

resolve_target() {
    vm_target=$(fetch_target on_vm "$vm_dir") && [ -n "$vm_target" ] ||
        fail "the VM clone cannot fetch, or has commits that origin/main lacks"
    mac_target=$(fetch_target on_mac "$mac_dir") && [ -n "$mac_target" ] ||
        fail "the Mac clone cannot fetch, or has commits that origin/main lacks"
    [ "$vm_target" = "$mac_target" ] ||
        fail "origin/main differs: $vm_target on the VM, $mac_target on the Mac; run it again, or check both remotes"
    target=$vm_target
}

read_installed_commits() {
    vm_output=$(on_vm "cat $vm_install_dir/vm/VERSION 2>/dev/null || true")
    mac_output=$(on_mac "cat $mac_install_dir/VERSION 2>/dev/null || true")
    vm_commit=$(printf '%s\n' "$vm_output" | read_commit || true)
    mac_commit=$(printf '%s\n' "$mac_output" | read_commit || true)
}

notice_outdated_copy() {
    if ! on_vm "git -C \"$vm_dir\" show $target:install/update.sh" | cmp -s - "$0"; then
        say "note: this copy differs from install/update.sh at $(short "$target"). To refresh it after this run:"
        echo "  ssh $vm_ssh 'git -C \"$vm_dir\" show $target:install/update.sh' > '$0.new' && mv '$0.new' '$0'"
    fi
}

# --- What to do ----------------------------------------------------------------------------------

short() {
    printf '%.7s' "$1"
}

is_known_commit() {
    [ -n "$1" ] && on_vm "git -C \"$vm_dir\" cat-file -e $1^{commit} 2>/dev/null"
}

# True unless every path changed since the Mac's commit is known not to be installed on the Mac.
is_mac_affected() {
    is_known_commit "$mac_commit" || return 0
    changed_paths=$(on_vm "git -C \"$vm_dir\" diff --name-only --no-renames $mac_commit $target") || return 0
    printf '%s\n' "$changed_paths" | {
        while read -r changed_path; do
            case "$changed_path" in
                Sources/* | HiddenUILayer/* | xcdriver/*) exit 0 ;;
                "" | vm/* | docs/* | agent-skill/* | *.md | Tests/* | ci/* | .github/*) ;;
                install/vm.sh | install/update.sh | install/update.conf.example | install/systemd/*) ;;
                *) exit 0 ;;
            esac
        done
        exit 1
    }
}

show_machine() {
    if ! is_known_commit "$2"; then
        say "$1: installed commit unknown; latest commits:"
        on_vm "git -C \"$vm_dir\" log --oneline -n 10 $target"
    elif [ "$2" = "$target" ]; then
        say "$1: current ($(short "$target"))"
    else
        say "$1: installed $(short "$2"), new commits:"
        on_vm "git -C \"$vm_dir\" log --oneline $2..$target"
    fi
}

plan_update() {
    show_machine Mac "$mac_commit"
    show_machine VM "$vm_commit"
    if [ "$mode" = force ]; then
        should_install_mac=true
        should_install_vm=true
        return 0
    fi
    [ "$vm_commit" = "$target" ] || should_install_vm=true
    [ "$mac_commit" != "$target" ] || return 0
    if is_mac_affected; then
        should_install_mac=true
    else
        say "Mac: nothing that is installed on it changed, so it is not built, drained or installed"
    fi
}

# A machine is rolled back only when what it runs is what the last update installed and an earlier install is kept.
plan_rollback() {
    target=$(read_vm_setting lastTarget | read_commit || true)
    [ -n "$target" ] || fail "there is no record of an update to roll back"
    if [ "$mac_commit" != "$target" ]; then
        say "Mac: the last update did not replace what it runs; left as it is"
    elif on_mac "test -d $(dirname "$mac_install_dir")/.mac-node-previous"; then
        should_install_mac=true
    else
        say "Mac: no earlier install is kept"
    fi
    if [ "$vm_commit" != "$target" ]; then
        say "VM: the last update did not replace what it runs; left as it is"
    elif on_vm "test -d $(dirname "$vm_install_dir")/.mac-node-previous"; then
        should_install_vm=true
    else
        say "VM: no earlier install is kept"
    fi
}

confirm() {
    printf 'update: %s [y/N] ' "$1"
    read -r answer || answer=
    case "$answer" in
        y | Y | yes) ;;
        *)
            say "stopped; nothing was changed"
            exit 0
            ;;
    esac
}

# --- Doing it ------------------------------------------------------------------------------------

# Both clones move to the confirmed commit and build there, before anything is drained.
build_both() {
    on_vm "cd \"$vm_dir\" && umask 022 && git merge --quiet --ff-only $target && [ \"\$(git rev-parse HEAD)\" = $target ]" ||
        fail "the VM clone did not move to $target"
    if "$should_install_mac"; then
        say "building on the Mac"
        on_mac "cd \"$mac_dir\" && umask 022 && git merge --quiet --ff-only $target && [ \"\$(git rev-parse HEAD)\" = $target ] && make dist"
    fi
    if "$should_install_vm"; then
        say "building on the VM"
        on_vm "cd \"$vm_dir\" && umask 022 && make dist"
    fi
}

# Unless doctor says the Mac was not draining, a failure of this run does not resume it.
drain_mac() {
    say "draining the Mac (the VM may ask for your sudo password)"
    has_started_drain=true
    on_vm_terminal "trap \"exit 130\" INT
        cd \"$vm_dir\" || exit 1
        clone=\$(pwd)
        git config macnode.wasDraining true || exit 1
        cd /
        doctor=\$(sudo -u $agent_user -H $mac_test doctor 2>&1)
        if printf \"%s\\n\" \"\$doctor\" | grep -q \"^PASS drain:\"; then was=false; else was=true; fi
        git -C \"\$clone\" config macnode.wasDraining \$was
        if printf \"%s\\n\" \"\$doctor\" | grep -q \"^WARN drain:\" && [ \"\$(git -C \"\$clone\" config macnode.drainedByUpdate)\" != true ]; then echo \"update: note: the Mac was already draining before this run\"; fi
        [ \$was = true ] || git -C \"\$clone\" config macnode.drainedByUpdate true
        sudo -u $agent_user -H $mac_test drain"
}

install_mac() {
    has_started_install=true
    say "Mac: sudo sh install/mac.sh $install_argument"
    on_mac_terminal "cd \"$mac_dir\" && sudo sh install/mac.sh $install_argument"
}

# Installs on the VM, checks with doctor and resumes, in one session so that sudo asks once.
finish_on_vm() {
    install_step=:
    if "$should_install_vm"; then
        has_started_install=true
        say "VM: sudo sh install/vm.sh $install_argument"
        install_step="sudo sh install/vm.sh $install_argument"
    fi
    resume_step=:
    if "$should_resume"; then
        resume_step="sudo -u $agent_user -H $mac_test drain --resume || exit 23
        git -C \"\$clone\" config --unset-all macnode.drainedByUpdate"
    fi
    say "checking with mac-test doctor"
    finish_status=0
    on_vm_terminal "cd \"$vm_dir\" || exit 21
        clone=\$(pwd)
        $install_step || exit 21
        cd /
        sudo -u $agent_user -H $mac_test doctor || exit 22
        $resume_step
        exit 0" || finish_status=$?
    case "$finish_status" in
        0) return 0 ;;
        21) echo "update: the install on the VM failed" >&2 ;;
        22) echo "update: doctor reports a failure" >&2 ;;
        23) echo "update: doctor passed, but the Mac could not be resumed" >&2 ;;
    esac
    exit "$finish_status"
}

report_failure() {
    resume_command="ssh -t $vm_ssh 'cd / && sudo -u $agent_user -H mac-test drain --resume'"
    again="sh $0"
    [ "$mode" != rollback ] || again="sh $0 --rollback"
    [ "$1" -ne 255 ] || say "the connection was lost, or the remote command was killed." >&2
    if "$has_started_install"; then
        if "$should_resume"; then
            say "an install had started, so the Mac was not resumed: it accepts no new jobs." >&2
        else
            say "an install had started on the VM; the Mac was not drained." >&2
        fi
        say "fix the error above, then run: $again" >&2
        [ "$mode" = rollback ] || say "or go back with: sh $0 --rollback" >&2
    elif ! "$has_started_drain" && [ "$is_resume_owed" = true ]; then
        say "nothing was installed by this run, and the Mac is still draining from an earlier one." >&2
        say "fix the error above, then run: $again" >&2
    elif ! "$has_started_drain"; then
        say "nothing was installed or drained. Fix the error above, then run: $again" >&2
    elif [ "$1" -eq 255 ]; then
        say "nothing was installed. The Mac may still be draining. To accept jobs: $resume_command" >&2
        say "then run: $again" >&2
    elif [ "$(read_vm_setting wasDraining)" != false ]; then
        say "nothing was installed. The Mac was draining before this run, or that could not be told; it was not resumed." >&2
        say "to accept jobs: $resume_command" >&2
    elif on_vm_terminal "cd \"$vm_dir\" && clone=\$(pwd) && cd / && sudo -u $agent_user -H $mac_test drain --resume &&
        git -C \"\$clone\" config --unset-all macnode.drainedByUpdate"; then
        say "nothing was installed and the Mac accepts jobs again. Then run: $again" >&2
    else
        say "nothing was installed, but the Mac may still be draining. Run: $resume_command" >&2
    fi
}

on_exit() {
    exit_status=$?
    trap - EXIT
    trap '' INT TERM HUP
    [ "$exit_status" -eq 0 ] || [ "$is_changing" = false ] || report_failure "$exit_status"
    close_connections
    exit "$exit_status"
}

main() {
    parse_arguments "$@"
    read_config
    control_dir=
    is_changing=false
    has_started_drain=false
    has_started_install=false
    should_install_mac=false
    should_install_vm=false
    should_resume=false
    is_resume_owed=
    install_argument=
    trap on_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP

    say "configuration $config_file: VM $vm_ssh, Mac $mac_ssh"
    open_connections
    check_machines
    [ "$mode" = rollback ] || resolve_target
    read_installed_commits
    if [ "$mode" = rollback ]; then
        install_argument=rollback
        plan_rollback
    else
        notice_outdated_copy
        plan_update
    fi
    [ "$mode" != check ] || exit 0

    # A run that failed after draining leaves this behind: check, then resume.
    is_resume_owed=$(read_vm_setting drainedByUpdate)
    if ! "$should_install_mac" && ! "$should_install_vm" && [ "$is_resume_owed" != true ]; then
        say "nothing to do"
        exit 0
    fi
    if "$should_install_mac" || [ "$is_resume_owed" = true ]; then
        should_resume=true
    fi
    machines="Mac: $(yes_no "$should_install_mac"), VM: $(yes_no "$should_install_vm")"
    if ! "$should_install_mac" && ! "$should_install_vm"; then
        confirm "an earlier run left the Mac draining; check it and resume?"
    elif [ "$mode" = rollback ]; then
        confirm "roll back ($machines)?"
    else
        confirm "update to $(short "$target") ($machines)?"
    fi

    is_changing=true
    if [ "$mode" != rollback ] && { "$should_install_mac" || "$should_install_vm"; }; then
        build_both
    fi
    if "$should_install_mac"; then
        drain_mac
    fi
    if [ "$mode" != rollback ] && { "$should_install_mac" || "$should_install_vm"; }; then
        on_vm "git -C \"$vm_dir\" config macnode.lastTarget $target"
    fi
    if "$should_install_mac"; then
        install_mac
    fi
    finish_on_vm
    say "done. Running agents keep the old MCP server code until they are restarted."
}

yes_no() {
    if "$1"; then echo yes; else echo no; fi
}

main "$@"
