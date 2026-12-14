#!/bin/sh
# Installs mac-node on the VM. The owner runs it as the admin user with sudo, from the admin's clone,
# after `make dist`:  sudo install/vm.sh
#
# It changes: /usr/local/lib/mac-node/ (root-owned copy of dist/vm and dist/scripts), the wrappers
# /usr/local/bin/mac-node-mcp and /usr/local/bin/mac-test, six systemd units in /etc/systemd/system
# (the three timers are enabled and started), the "mac-node" MCP server of user paseo in Claude Code,
# and a [mcp_servers.mac-node] table in paseo's ~/.codex/config.toml when it is missing.
# It never touches /etc/claude-code/managed-mcp.json.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

install_dir=/usr/local/lib/mac-node
bin_dir=/usr/local/bin
unit_dir=/etc/systemd/system
node_binary=/usr/bin/node
agent_user=paseo
agent_home=/home/paseo
codex_config=$agent_home/.codex/config.toml
mcp_wrapper=$bin_dir/mac-node-mcp
codex_table='[mcp_servers.mac-node]'
timers="mac-node-reap mac-node-gc-nightly mac-node-gc-weekly"

fail() {
    echo "install/vm.sh: $*" >&2
    exit 1
}

require_root_and_admin() {
    [ "$(/usr/bin/id -u)" -eq 0 ] || fail "run it with sudo, as the admin user"
    [ -n "${SUDO_USER:-}" ] || fail "SUDO_USER is not set; run it with sudo from the admin account"
    case "$SUDO_USER" in
        "$agent_user") fail "SUDO_USER is $agent_user; run it from the admin account" ;;
        -* | *[!A-Za-z0-9._-]*) fail "SUDO_USER '$SUDO_USER' has characters outside A-Z a-z 0-9 . _ -" ;;
    esac
    case " $(/usr/bin/id -nG "$SUDO_USER") " in
        *" sudo "*) ;;
        *) fail "$SUDO_USER is not in the sudo group" ;;
    esac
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
    refuse_if_found "is writable by its group (as $SUDO_USER, chmod -R g-w it)" \
        "$(first_match "$tree" "$@" ! -type l -perm -0020)"
    refuse_if_found "is writable by everyone" "$(first_match "$tree" "$@" ! -type l -perm -0002)"
}

refuse_unsafe_symlinks() {
    tree=$1
    tree_real=$(/usr/bin/realpath "$tree")
    # A link that leaves the tree, or does not resolve, would install a pointer to something the admin does not control.
    escaping_link=$(/usr/bin/find "$tree" -type l -exec /bin/sh -c '
        tree_real=$1
        shift
        for link; do
            resolved=$(/usr/bin/realpath "$link" 2>/dev/null) || { echo "$link"; exit 0; }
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
    refuse_unsafe_tree "$repo_dir" -maxdepth 0
    refuse_unsafe_tree "$repo_dir/install"
    refuse_unsafe_tree "$repo_dir/dist" -maxdepth 0
    for built_dir in "$repo_dir/dist/vm" "$repo_dir/dist/scripts"; do
        refuse_unsafe_tree "$built_dir"
        refuse_unsafe_symlinks "$built_dir"
    done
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

# Moves the old install aside, puts the staged one in its place, then deletes the old one.
replace_install_dir() {
    stage_dir=$1
    previous_dir=/usr/local/lib/.mac-node-previous
    [ ! -e "$previous_dir" ] || fail "$previous_dir is left over from an earlier run; look at it, then remove it"
    if [ -e "$install_dir" ] || [ -L "$install_dir" ]; then
        /bin/mv "$install_dir" "$previous_dir"
    fi
    /bin/mv "$stage_dir" "$install_dir"
    if [ -e "$previous_dir" ] || [ -L "$previous_dir" ]; then
        /bin/rm -rf "$previous_dir"
    fi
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
    for unit in $timers; do
        /usr/bin/install -o root -g root -m 644 "$systemd_source/$unit.timer" "$systemd_source/$unit.service" "$unit_dir/"
    done
    /usr/bin/systemctl daemon-reload
    for unit in $timers; do
        /usr/bin/systemctl enable --now "$unit.timer"
    done
}

# --- MCP registration for paseo ------------------------------------------------------------------

run_as_agent() {
    (cd / && /usr/bin/sudo -u "$agent_user" -H "$@")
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

require_root_and_admin
[ $# -eq 0 ] || fail "usage: sudo $0"

repo_dir=$(cd "$(/usr/bin/dirname "$0")/.." && pwd -P)
for built_path in "$repo_dir/dist/vm/src/mcp/main.ts" "$repo_dir/dist/vm/src/cli/main.ts" \
    "$repo_dir/dist/vm/node_modules" "$repo_dir/dist/scripts/dispatch-over-ssh.sh"; do
    [ -e "$built_path" ] || fail "$built_path is missing; run make dist as $SUDO_USER first"
done
[ -x "$node_binary" ] || fail "$node_binary is not installed"
refuse_unsafe_clone "$repo_dir"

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
echo "Next step: as $agent_user, run: mac-test doctor"
