#!/bin/sh
# Updates the installed mac-node on the VM and the Mac. Only the owner runs it, on their own computer (macOS or
# Linux), which needs nothing but sh and ssh. This one file can be copied there; `--help` explains it.
#
# Each machine does its own work in its admin's clone, at the one commit the owner confirmed. The Mac is installed
# first, because a new Mac with an old VM client is the safe order; a rollback does the VM first. What the next run must
# remember is kept in the git config of the VM's clone: macnode.lastTarget, the last commit installed, and
# macnode.unfinishedRun, "update <commit>" or "rollback" followed by the machines of a run that has not succeeded yet.
set -eu
umask 022
LC_ALL=C
export LC_ALL

mac_test=/usr/local/bin/mac-test
# What sudo asks on each machine; %p is the account whose password it wants. The sudo-rs of the VM shows the text as
# "[sudo: <text>] Password:", the sudo of the Mac shows it as it is.
vm_sudo_prompt="VM password for %p"
mac_sudo_prompt="Mac: sudo password for %p: "
# Both can be overridden only so that the tests can run against a temporary folder.
vm_install_dir=${MAC_NODE_VM_INSTALL_DIR:-/usr/local/lib/mac-node}
mac_install_dir=${MAC_NODE_MAC_INSTALL_DIR:-/usr/local/libexec/mac-node}

print_help() {
    cat <<'HELP'
usage: sh update-mac-node.sh [--check | --force | --rollback | --help]

  (no option)  show what is new, ask, then build, drain, install, check and resume
  --check      only show what is new, and which configuration and connections are used
  --force      reinstall both machines, also when they are current
  --rollback   put back the installs that the last update replaced

What is new is listed for each machine, one line for each merged pull request or direct commit that changes what
the machine runs; the others are counted.

After a run that did not finish, run it again: it repeats the machines of that run. A Mac update resumes the Mac
when it ends, also if you had drained it by hand.

Configuration: ~/.config/mac-node/update.conf on this computer (keys vm_ssh and mac_ssh; optional vm_clone,
mac_clone, agent_user). install/update.conf.example describes it; setup is in README "Updating".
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
    # In a variable, because bash 3.2 expands a ~ written inside ${...:-...}.
    default_clone='~/mac-node'
    vm_dir=$(as_remote_path "${vm_clone:-$default_clone}")
    mac_dir=$(as_remote_path "${mac_clone:-$default_clone}")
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
    open_connection "$vm_ssh" vm VM
    open_connection "$mac_ssh" mac Mac
}

open_connection() {
    say "connecting to the $3 ($1); a password asked now is that account's login password, or your SSH key's passphrase"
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

# Prints what the script $2 printed on the machine $1, without what the login shell printed around it.
read_remote() {
    remote_output=$("$1" "echo mac-node-begin; $2
        remote_status=\$?; echo mac-node-end; exit \$remote_status") || return
    printf '%s\n' "$remote_output" | awk '/^mac-node-end$/ { inside = 0 } inside; /^mac-node-begin$/ { inside = 1 }'
}

# For text from elsewhere that is shown on this terminal.
strip_control_characters() {
    tr -c '\11\12\40-\176' '?'
}

read_commit() {
    grep -E '^[0-9a-f]{40}' | tail -n 1 | cut -c 1-40
}

read_vm_setting() {
    read_remote on_vm "git -C \"$vm_dir\" config macnode.$1 || true"
}

# Whether the run that did not finish affected the machine $1 (mac or vm).
is_unfinished_on() {
    case "$unfinished_run " in
        *" $1 "*) true ;;
        *) false ;;
    esac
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
    fetch_output=$(read_remote "$1" "cd \"$2\" && git fetch --quiet origin && git merge-base --is-ancestor HEAD origin/main && git rev-parse origin/main") ||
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
    vm_output=$(read_remote on_vm "cat $vm_install_dir/vm/VERSION 2>/dev/null || true")
    mac_output=$(read_remote on_mac "cat $mac_install_dir/VERSION 2>/dev/null || true")
    vm_commit=$(printf '%s\n' "$vm_output" | read_commit || true)
    mac_commit=$(printf '%s\n' "$mac_output" | read_commit || true)
}

notice_outdated_copy() {
    if ! read_remote on_vm "git -C \"$vm_dir\" show $target:install/update-mac-node.sh" | cmp -s - "$0"; then
        say "note: this copy differs from install/update-mac-node.sh at $(short "$target"). To refresh it after this run:"
        echo "  ssh $vm_ssh 'git -C \"$vm_dir\" show $target:install/update-mac-node.sh' > '$0.new' && mv '$0.new' '$0'"
    fi
}

# --- What to do ----------------------------------------------------------------------------------

short() {
    printf '%.7s' "$1"
}

is_known_commit() {
    [ -n "$1" ] && on_vm "git -C \"$vm_dir\" cat-file -e $1^{commit} 2>/dev/null"
}

# The two rules say whether the machine may run what the path $1 holds. They fail only for a path that is known not
# to be installed there.
is_installed_on_mac() {
    case "$1" in
        Sources/* | HiddenUILayer/* | xcdriver/*) true ;;
        "" | vm/* | docs/* | agent-skill/* | *.md | Tests/* | ci/* | .github/*) false ;;
        install/vm.sh | install/update-mac-node.sh | install/update.conf.example | install/systemd/*) false ;;
        *) true ;;
    esac
}

is_installed_on_vm() {
    case "$1" in
        vm/src/*) true ;;
        "" | vm/test/* | docs/* | agent-skill/* | *.md | ci/* | .github/* | fixtures/*) false ;;
        Sources/* | HiddenUILayer/* | xcdriver/* | Tests/*) false ;;
        install/mac.sh | install/update-mac-node.sh | install/update.conf.example) false ;;
        *) true ;;
    esac
}

# True unless every path changed since the Mac's commit is known not to be installed on the Mac.
is_mac_affected() {
    is_known_commit "$mac_commit" || return 0
    changed_paths=$(read_remote on_vm "git -C \"$vm_dir\" diff --name-only --no-renames $mac_commit $target") || return 0
    # ( ), not { }: some shells run the last part of a pipeline in the script itself, where exit would end it.
    printf '%s\n' "$changed_paths" | (
        while read -r changed_path; do
            is_installed_on_mac "$changed_path" && exit 0
        done
        exit 1
    )
}

# Whether $1 is the target or one of its first parents. Only then does the first-parent list show all that changed.
is_on_first_parent_chain() {
    on_vm "git -C \"$vm_dir\" rev-list --first-parent $target | grep -q -x $1"
}

# Prints the commits that git log selects with $1: for each a "commit: <hash> <subject>" line, a "parents:" line, the
# message body and one ":<modes> <hashes> <status><tab><path>" line for each changed path; then "history: complete".
# The body is indented and git quotes a path with a newline, so that neither can read as another of those lines.
read_history() {
    read_remote on_vm "git -C \"$vm_dir\" log --no-color --diff-merges=first-parent --raw --no-renames --format=\"commit: %h %s%nparents: %p%n%w(0,4,4)%b%w(0,0,0)\" $1 && echo \"history: complete\""
}

# Turns what read_history printed into one line for each commit: the number and title for a merge with GitHub's
# subject, else the subject. With a rule in $1, commits without a path that passes it are only counted. Fails when
# the history is not complete.
list_history() (
    is_installed=$1
    short_hash=
    listed_count=0
    left_out_count=0
    section=
    is_complete=false
    tab=$(printf '\t')

    finish_commit() {
        [ -n "$short_hash" ] || return 0
        if ! "$is_listed"; then
            left_out_count=$((left_out_count + 1))
            return 0
        fi
        listed_count=$((listed_count + 1))
        case "$parents" in
            *" "*" "*) ;;
            *" "*)
                case "$subject" in
                    "Merge pull request #"[0-9]*" from "*)
                        number=${subject#Merge pull request }
                        subject="${number%% *} ${title:-$subject}"
                        ;;
                esac
                ;;
        esac
        printf '%s %s\n' "$short_hash" "$subject"
    }

    while IFS= read -r line; do
        case "$line" in
            "commit: "*)
                finish_commit
                header=${line#commit: }
                short_hash=${header%% *}
                subject=${header#* }
                parents=
                title=
                section=body
                is_listed=false
                [ -n "$is_installed" ] || is_listed=true
                ;;
            "parents: "*) parents=${line#parents: } ;;
            :*)
                section=paths
                if [ -n "$is_installed" ] && "$is_installed" "${line#*"$tab"}"; then
                    is_listed=true
                fi
                ;;
            "history: complete") is_complete=true ;;
            *)
                if [ "$section" = body ]; then
                    [ -n "$title" ] || title=${line#    }
                fi
                ;;
        esac
    done
    finish_commit
    "$is_complete" || exit 1

    if [ "$left_out_count" -eq 0 ]; then
        return 0
    elif [ "$listed_count" -eq 0 ]; then
        echo "nothing here changes what this machine runs ($left_out_count left out)"
    elif [ "$left_out_count" -eq 1 ]; then
        echo "(1 more does not change this machine)"
    else
        echo "($left_out_count more do not change this machine)"
    fi
)

# Lists what git log selects with $1 for the machine whose rule is $2; without a rule, every commit.
show_commits() {
    unreadable="cannot read all commits from the clone on the VM; nothing was changed"
    history=$(read_history "$1") || fail "$unreadable"
    listing=$(printf '%s\n' "$history" | tr -d '\r' | list_history "${2:-}") || fail "$unreadable"
    [ -z "$listing" ] || printf '%s\n' "$listing" | strip_control_characters
}

# $1 is the machine's name, $2 its installed commit, $3 its rule for installed paths.
show_machine() {
    if ! is_known_commit "$2"; then
        say "$1: installed commit unknown; latest commits:"
        show_commits "--first-parent -n 10 $target"
    elif [ "$2" = "$target" ]; then
        say "$1: current ($(short "$target"))"
    elif is_on_first_parent_chain "$2"; then
        say "$1: installed $(short "$2"), new commits:"
        show_commits "--first-parent $2..$target" "$3"
    else
        say "$1: installed $(short "$2") is not in the first-parent history of $(short "$target"); all commits after it, unfiltered:"
        show_commits "$2..$target"
        [ -n "$listing" ] || echo "(none: $(short "$target") does not come after the installed commit)"
    fi
}

plan_update() {
    show_machine Mac "$mac_commit" is_installed_on_mac
    show_machine VM "$vm_commit" is_installed_on_vm
    if [ "$mode" = force ]; then
        should_install_mac=true
        should_install_vm=true
        return 0
    fi
    if [ "$vm_commit" != "$target" ] || is_unfinished_on vm; then
        should_install_vm=true
    fi
    if is_unfinished_on mac; then
        should_install_mac=true
    elif [ "$mac_commit" = "$target" ]; then
        return 0
    elif is_mac_affected; then
        should_install_mac=true
    else
        say "Mac: nothing that is installed on it changed, so it is not built, drained or installed"
    fi
}

# A machine is rolled back only when what it runs is what the last update installed and an earlier install is kept.
# The installers' rollback is a swap, so a machine that an interrupted rollback already put back is not swapped again.
# It can be swapped when that rollback left no install folder, which the installer repairs first. An install made
# before VERSION files has no commit either, so the folder is checked: $2 is on_vm or on_mac, $3 the install folder.
can_roll_back() {
    [ "$1" = "$target" ] && return 0
    case "$unfinished_run" in
        "rollback "*) [ -z "$1" ] && "$2" "test ! -d $3" ;;
        *) false ;;
    esac
}

plan_rollback() {
    target=$(read_vm_setting lastTarget | read_commit || true)
    [ -n "$target" ] || fail "there is no record of an update to roll back"
    if ! can_roll_back "$mac_commit" on_mac "$mac_install_dir"; then
        say "Mac: the last update did not replace what it runs; left as it is"
    elif on_mac "test -d $(dirname "$mac_install_dir")/.mac-node-previous"; then
        should_install_mac=true
    else
        say "Mac: no earlier install is kept"
    fi
    if ! can_roll_back "$vm_commit" on_vm "$vm_install_dir"; then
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

# Both clones move to the confirmed commit and build there, before anything is drained. The builds run on a terminal,
# so that Ctrl-C or a lost connection stops them instead of leaving one that a rerun would overlap.
build_both() {
    on_vm "cd \"$vm_dir\" && umask 022 && git merge --quiet --ff-only $target && [ \"\$(git rev-parse HEAD)\" = $target ]" ||
        fail "the VM clone did not move to $target"
    if "$should_install_mac"; then
        say "building on the Mac"
        on_mac_terminal "cd \"$mac_dir\" && umask 022 && git merge --quiet --ff-only $target && [ \"\$(git rev-parse HEAD)\" = $target ] && make dist"
    fi
    if "$should_install_vm"; then
        say "building on the VM"
        on_vm_terminal "cd \"$vm_dir\" && umask 022 && make dist"
    fi
}

record_unfinished_run() {
    record=rollback
    [ "$mode" = rollback ] || record="update $target"
    if "$should_resume"; then
        record="$record mac"
    fi
    if "$should_install_vm" || is_unfinished_on vm; then
        record="$record vm"
    fi
    on_vm "git -C \"$vm_dir\" config macnode.unfinishedRun \"$record\""
}

# Shell text that defines as_agent on the VM, which runs mac-test as the agent account. That account must get no
# terminal, on which it could fake a password prompt: root starts it in a session of its own, without stdin, and its
# output passes a filter for control characters. Ctrl-C does not reach that session by itself, so root passes it on;
# a drain that went on waiting would drain the Mac again after a resume.
define_as_agent() {
    printf '%s\n' "agent=$agent_user; mac_test=$mac_test; vm_sudo_prompt=\"$vm_sudo_prompt\""
    cat <<'AS_AGENT'
as_agent() {
    trap "exit 130" INT
    exec 3>&1
    agent_status=$({ {
        sudo -p "$vm_sudo_prompt" sh -c "setsid --wait \"\$@\" 2>&1 &
            child=\$!
            trap \"kill -s TERM -- -\$child \$child 2>/dev/null; exit 130\" INT TERM HUP
            wait \$child" sh sudo -n -u "$agent" -H "$mac_test" "$@" < /dev/null 2>&1 3>&- 4>&-
        echo $? >&4
    } | tr -c "\11\12\40-\176" "?" >&3; } 4>&1)
    exec 3>&-
    return "${agent_status:-130}"
}
AS_AGENT
}

drain_mac() {
    say "draining the Mac"
    has_started_drain=true
    on_vm_terminal "$(define_as_agent)
        cd / && as_agent drain"
}

roll_back_vm() {
    has_started_install=true
    say "VM: sudo sh install/vm.sh rollback"
    on_vm_terminal "cd \"$vm_dir\" && sudo -p \"$vm_sudo_prompt\" sh install/vm.sh rollback"
}

install_mac() {
    has_started_install=true
    say "Mac: sudo sh install/mac.sh $install_argument"
    on_mac_terminal "cd \"$mac_dir\" && sudo -p \"$mac_sudo_prompt\" sh install/mac.sh $install_argument"
}

# Installs on the VM (a rollback has done that already), checks with doctor and resumes, in one session so that sudo
# asks as rarely as it can. The record of an unfinished run goes only when all of that succeeded.
finish_on_vm() {
    install_step=:
    if "$should_install_vm" && [ "$mode" != rollback ]; then
        has_started_install=true
        say "VM: sudo sh install/vm.sh"
        install_step="sudo -p \"$vm_sudo_prompt\" sh install/vm.sh"
    fi
    resume_step=:
    if "$should_resume"; then
        resume_step="as_agent drain --resume || exit 23"
    fi
    say "checking with mac-test doctor"
    finish_status=0
    on_vm_terminal "$(define_as_agent)
        cd \"$vm_dir\" || exit 21
        clone=\$(pwd)
        $install_step || exit 21
        cd /
        as_agent doctor || exit 22
        $resume_step
        git -C \"\$clone\" config --unset-all macnode.unfinishedRun
        exit 0" || finish_status=$?
    case "$finish_status" in
        0) return 0 ;;
        21) echo "update: the install on the VM failed" >&2 ;;
        22) echo "update: doctor reports a failure" >&2 ;;
        23) echo "update: doctor passed, but the Mac could not be resumed" >&2 ;;
    esac
    exit "$finish_status"
}

resume_after_failed_drain() {
    on_vm_terminal "$(define_as_agent)
        cd \"$vm_dir\" && clone=\$(pwd) && cd / && as_agent drain --resume &&
        git -C \"\$clone\" config --unset-all macnode.unfinishedRun"
}

report_failure() {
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
    elif "$has_started_drain" && [ -z "$unfinished_run" ] && [ "$1" -ne 255 ] && resume_after_failed_drain; then
        say "nothing was installed and the Mac accepts jobs again. Fix the error above, then run: $again" >&2
    elif "$has_started_drain" || is_unfinished_on mac; then
        say "nothing was installed by this run, but the Mac may still be draining." >&2
        say "fix the error above, then run: $again (it resumes the Mac)" >&2
    else
        say "nothing was installed or drained. Fix the error above, then run: $again" >&2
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
    unfinished_run=
    install_argument=
    trap on_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP

    say "configuration $config_file: VM $vm_ssh, Mac $mac_ssh"
    open_connections
    check_machines
    [ "$mode" = rollback ] || resolve_target
    read_installed_commits
    unfinished_run=$(read_vm_setting unfinishedRun)
    [ -z "$unfinished_run" ] || say "an earlier run did not finish: $unfinished_run"
    if [ "$mode" = rollback ]; then
        install_argument=rollback
        plan_rollback
    else
        notice_outdated_copy
        plan_update
    fi
    [ "$mode" != check ] || exit 0

    has_installs=false
    if "$should_install_mac" || "$should_install_vm"; then
        has_installs=true
    fi
    if "$should_install_mac" || is_unfinished_on mac; then
        should_resume=true
    fi
    if ! "$has_installs" && [ -z "$unfinished_run" ]; then
        say "nothing to do"
        exit 0
    fi
    machines="Mac: $(yes_no "$should_install_mac"), VM: $(yes_no "$should_install_vm")"
    if ! "$has_installs"; then
        confirm "check what the earlier run left (resume the Mac: $(yes_no "$should_resume"))?"
    elif [ "$mode" = rollback ]; then
        confirm "roll back ($machines)?"
    else
        confirm "update to $(short "$target") ($machines)?"
    fi

    is_changing=true
    if "$has_installs"; then
        [ "$mode" = rollback ] || build_both
        record_unfinished_run
        if "$should_resume"; then
            drain_mac
        fi
        [ "$mode" = rollback ] || on_vm "git -C \"$vm_dir\" config macnode.lastTarget $target"
        if [ "$mode" = rollback ] && "$should_install_vm"; then
            roll_back_vm
        fi
        if "$should_install_mac"; then
            install_mac
        fi
    fi
    finish_on_vm
    say "done. Running agents keep the old MCP server code until they are restarted."
}

yes_no() {
    if "$1"; then echo yes; else echo no; fi
}

main "$@"
