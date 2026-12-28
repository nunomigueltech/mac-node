#!/bin/sh
# Sourced by mac.sh and vm.sh, never run. The sourcing script defines fail and, before sourcing, realpath_tool,
# install_dir, version_path (the VERSION file inside an install) and SUDO_USER; before calling require_admin_account it defines is_admin_account.

# --- The caller must be an admin ---------------------------------------------------------------------

# $1 is the service account (builder, paseo) that the installer must not be run from.
require_admin_account() {
    case "$SUDO_USER" in
        "$1") fail "SUDO_USER is $1; run it from the admin account" ;;
        -* | *[!A-Za-z0-9._-]*) fail "SUDO_USER '$SUDO_USER' has characters outside A-Z a-z 0-9 . _ -" ;;
    esac
    is_admin_account "$SUDO_USER" || fail "$SUDO_USER is not an admin"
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
    tree_real=$("$realpath_tool" "$tree")
    # A link that leaves the tree, or does not resolve, would install a pointer to something the admin does not control.
    escaping_link=$(/usr/bin/find "$tree" -type l -exec /bin/sh -c '
        realpath_tool=$1
        tree_real=$2
        shift 2
        for link; do
            resolved=$("$realpath_tool" "$link" 2>/dev/null) || { echo "$link"; exit 0; }
            case "$resolved" in
                "$tree_real"/*) ;;
                *) echo "$link"; exit 0 ;;
            esac
        done' sh "$realpath_tool" "$tree_real" {} + | /usr/bin/sed -n 1p)
    refuse_if_found "is a symlink that does not resolve to a path inside $tree" "$escaping_link"
    other_kind=$(first_match "$tree" ! -type f ! -type d ! -type l)
    refuse_if_found "is neither a file, a directory nor a symlink" "$other_kind"
}

# $1 is the clone; the rest are the built folders under dist/ that will be installed. The clone and the folders above it
# were checked before this file was sourced.
refuse_unsafe_clone() {
    repo_dir=$1
    shift
    refuse_unsafe_tree "$repo_dir/install"
    refuse_unsafe_tree "$repo_dir/dist" -maxdepth 0
    for built_dir; do
        refuse_unsafe_tree "$built_dir"
        refuse_unsafe_symlinks "$built_dir"
    done
}

# --- Destinations ------------------------------------------------------------------------------

refuse_unless_root_only() {
    unsafe=$(/usr/bin/find "$1" -maxdepth 0 \( ! -user root -o -perm -0020 -o -perm -0002 \) -print)
    [ -z "$unsafe" ] || fail "$1 must be owned by root and not writable by group or others"
}

# The install that the last install replaced is kept beside it, so that a rollback can put it back.
set_kept_install_paths() {
    previous_dir=$(/usr/bin/dirname "$install_dir")/.mac-node-previous
    swap_dir=$(/usr/bin/dirname "$install_dir")/.mac-node-swap
}

is_present() {
    [ -e "$1" ] || [ -L "$1" ]
}

# Repairs what an interrupted install or rollback left: no install_dir, or a half-done swap.
recover_install_dir() {
    set_kept_install_paths
    if ! is_present "$install_dir"; then
        if is_present "$swap_dir"; then
            /bin/mv "$swap_dir" "$install_dir"
        elif is_present "$previous_dir"; then
            /bin/mv "$previous_dir" "$install_dir"
        fi
    elif is_present "$swap_dir"; then
        /bin/mv "$swap_dir" "$previous_dir"
    fi
}

# Puts the staged install in place and keeps the one it replaces, instead of the one kept before. Installing the same
# version again keeps what was kept, so that a rollback still leads to the version before.
replace_install_dir() {
    stage_dir=$1
    recover_install_dir
    if /usr/bin/cmp -s "$install_dir/$version_path" "$stage_dir/$version_path"; then
        /bin/rm -rf "$install_dir"
    elif is_present "$install_dir"; then
        /bin/rm -rf "$previous_dir"
        /bin/mv "$install_dir" "$previous_dir"
    fi
    /bin/mv "$stage_dir" "$install_dir"
}

# Exchanges the install with the kept one. A swap that was interrupted after the kept one was put in place is only
# finished: swapping again would undo it.
swap_with_previous_install() {
    set_kept_install_paths
    if is_present "$install_dir" && is_present "$swap_dir"; then
        recover_install_dir
        return 0
    fi
    recover_install_dir
    is_present "$previous_dir" || fail "there is no earlier install in $previous_dir to roll back to"
    /bin/mv "$install_dir" "$swap_dir"
    /bin/mv "$previous_dir" "$install_dir"
    /bin/mv "$swap_dir" "$previous_dir"
}
