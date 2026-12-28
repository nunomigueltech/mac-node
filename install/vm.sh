#!/bin/sh
# Installs mac-node on the VM. The owner runs it as the admin user with sudo, from the admin's clone,
# after `make dist`:  sudo install/vm.sh
# `sudo install/vm.sh rollback` swaps the code with what the last install replaced; units and registrations stay.
#
# It changes: /usr/local/lib/mac-node/ (root-owned copy of dist/vm and dist/scripts), the wrappers
# /usr/local/bin/mac-node-mcp and /usr/local/bin/mac-test, five systemd units in /etc/systemd/system
# (the three timers are enabled and started), the "mac-node" MCP server of user paseo in Claude Code,
# and a [mcp_servers.mac-node] table in paseo's ~/.codex/config.toml when it is missing.
# It never touches /etc/claude-code/managed-mcp.json.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

bin_dir=/usr/local/bin
unit_dir=/etc/systemd/system
node_binary=/usr/bin/node
agent_user=paseo
agent_home=/home/paseo
codex_config=$agent_home/.codex/config.toml
mcp_wrapper=$bin_dir/mac-node-mcp
codex_table='[mcp_servers.mac-node]'
timers="mac-node-reap mac-node-gc-nightly mac-node-gc-weekly"
units="mac-node-reap.service mac-node-gc@.service mac-node-reap.timer mac-node-gc-nightly.timer mac-node-gc-weekly.timer"

fail() {
    echo "install/vm.sh: $*" >&2
    exit 1
}

script_dir=$(cd "$(/usr/bin/dirname "$0")" && pwd -P)
realpath_tool=/usr/bin/realpath
install_dir=/usr/local/lib/mac-node
version_path=vm/VERSION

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
    case " $(/usr/bin/id -nG "$1") " in
        *" sudo "*) ;;
        *) return 1 ;;
    esac
}

# --- Destinations ------------------------------------------------------------------------------

stage_root_owned_copy() {
    repo_dir=$1
    stage_dir=$2
    /usr/bin/cp -a "$repo_dir/dist/vm" "$stage_dir/vm"
    /usr/bin/install -d "$stage_dir/scripts"
    /usr/bin/cp -a "$repo_dir/dist/scripts/dispatch-over-ssh.sh" "$stage_dir/scripts/"
    /bin/chown -R -h root:root "$stage_dir"
    /usr/bin/find "$stage_dir" -type d -exec /bin/chmod 755 {} +
    /usr/bin/find "$stage_dir" -type f -perm -0100 -exec /bin/chmod 755 {} +
    /usr/bin/find "$stage_dir" -type f ! -perm -0100 -exec /bin/chmod 644 {} +
}

# $1 is the wrapper path, $2 the script it runs under node.
install_wrapper() {
    wrapper=$1
    entry_point=$2
    staged_wrapper=$(/usr/bin/mktemp "$bin_dir/.mac-node-wrapper.XXXXXX")
    printf '#!/bin/sh\nexec %s %s "$@"\n' "$node_binary" "$entry_point" > "$staged_wrapper"
    /bin/chown root:root "$staged_wrapper"
    /bin/chmod 755 "$staged_wrapper"
    /bin/mv -f "$staged_wrapper" "$wrapper"
}

install_units() {
    systemd_source=$1/install/systemd
    for unit in $units; do
        /usr/bin/install -o root -g root -m 644 "$systemd_source/$unit" "$unit_dir/"
    done
    /usr/bin/systemctl daemon-reload
    for unit in $timers; do
        /usr/bin/systemctl enable --now "$unit.timer"
    done
}

# --- MCP registration for paseo ------------------------------------------------------------------

# The agent account must get no terminal, on which it could fake a password prompt: the command runs in a session of
# its own, its output passes a filter for control characters, and its stdin is kept only when that is a pipe.
run_as_agent() {
    (
        cd / || exit 1
        [ ! -t 0 ] || exec < /dev/null
        exec 3>&1
        agent_status=$({ {
            command_status=0
            /usr/bin/setsid --wait /usr/bin/sudo -n -u "$agent_user" -H "$@" 2>&1 3>&- 4>&- || command_status=$?
            echo "$command_status" >&4
        } | /usr/bin/tr -c '\11\12\40-\176' '?' >&3; } 4>&1)
        exit "$agent_status"
    )
}

register_claude_mcp_server() {
    if run_as_agent /usr/bin/claude mcp get mac-node > /dev/null 2>&1; then
        echo "Claude Code already has the mac-node MCP server"
        return 0
    fi
    run_as_agent /usr/bin/claude mcp add --scope user mac-node -- "$mcp_wrapper"
}

register_codex_mcp_server() {
    if run_as_agent /usr/bin/grep -q -x -F "$codex_table" "$codex_config" 2> /dev/null; then
        echo "Codex already has the mac-node MCP server"
        return 0
    fi
    run_as_agent /bin/mkdir -p "$agent_home/.codex"
    printf '\n%s\ncommand = "%s"\n' "$codex_table" "$mcp_wrapper" | run_as_agent /usr/bin/tee -a "$codex_config" > /dev/null
    echo "added $codex_table to $codex_config"
}

# --- Main --------------------------------------------------------------------------------------

require_admin_account "$agent_user"
case "$*" in
    "") ;;
    rollback)
        refuse_unless_root_only /usr/local
        refuse_unless_root_only /usr/local/lib
        swap_with_previous_install
        echo "rolled back $install_dir to the previous install"
        exit 0
        ;;
    *) fail "usage: sudo $0 [rollback]" ;;
esac

repo_dir=$(/usr/bin/dirname "$script_dir")
for built_path in "$repo_dir/dist/vm/src/mcp/main.ts" "$repo_dir/dist/vm/src/cli/main.ts" \
    "$repo_dir/dist/vm/node_modules" "$repo_dir/dist/scripts/dispatch-over-ssh.sh"; do
    [ -e "$built_path" ] || fail "$built_path is missing; run make dist as $SUDO_USER first"
done
[ -x "$node_binary" ] || fail "$node_binary is not installed"
refuse_unsafe_clone "$repo_dir" "$repo_dir/dist/vm" "$repo_dir/dist/scripts"

refuse_unless_root_only /usr/local
/usr/bin/install -d -o root -g root -m 755 /usr/local/lib "$bin_dir"
refuse_unless_root_only /usr/local/lib
refuse_unless_root_only "$bin_dir"

stage_dir=$(/usr/bin/mktemp -d /usr/local/lib/.mac-node-stage.XXXXXX)
stage_root_owned_copy "$repo_dir" "$stage_dir"
replace_install_dir "$stage_dir"
install_wrapper "$mcp_wrapper" "$install_dir/vm/src/mcp/main.ts"
install_wrapper "$bin_dir/mac-test" "$install_dir/vm/src/cli/main.ts"
echo "installed $install_dir, $mcp_wrapper and $bin_dir/mac-test"

install_units "$repo_dir"
echo "enabled the timers: $timers"

register_claude_mcp_server
register_codex_mcp_server

echo
echo "Next step, to run mac-test as $agent_user without giving it your terminal:"
echo "  sudo setsid --wait sudo -n -u $agent_user -H mac-test doctor < /dev/null 2>&1 | cat -v"
