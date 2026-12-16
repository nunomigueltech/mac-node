#!/bin/sh
# Development stand-in for ssh: runs a command through mac-node-dispatch without a network,
# the way sshd would for the forced-command key. rsync invokes it as "<script> <host> <command...>".
#
# Example:
#   rsync -a --delete -e scripts/dispatch-as-ssh.sh ./src/ local:my-workspace/src/
#
# Set MAC_NODE_DISPATCH to use a binary other than .build/release/mac-node-dispatch.
set -eu

script_dir=$(cd "$(dirname "$0")" && pwd)
dispatch=${MAC_NODE_DISPATCH:-$script_dir/../.build/release/mac-node-dispatch}

shift # the host name
SSH_ORIGINAL_COMMAND="$*"
export SSH_ORIGINAL_COMMAND
exec "$dispatch"
