#!/bin/sh
# Development stand-in for the forced-command ssh key: runs a command through mac-node-dispatch on the
# Mac over ssh, giving it the same SSH_ORIGINAL_COMMAND that sshd would. It runs on the VM; its sibling
# scripts/dispatch-as-ssh.sh runs on the Mac itself.
#
# The VM client uses it as its remote shell when MAC_NODE_DEV_DISPATCH is set, for mac-run calls and as
# rsync's -e. It is invoked the way rsync invokes ssh: "<script> <host> <word> <word>...".
#
# MAC_NODE_DEV_DISPATCH is the dispatch binary's path relative to builder's home, for example
# mac-node-dev/lead/.build/release/mac-node-dispatch.
#
# Development only: once the forced command is installed, the client uses plain ssh and this script is dead.
set -eu

refuse() {
  echo "dispatch-over-ssh: MAC_NODE_DEV_DISPATCH $1" >&2
  exit 2
}

dispatch=${MAC_NODE_DEV_DISPATCH:-}
case "$dispatch" in
  "") refuse "is empty or not set" ;;
  /*) refuse "must be relative to builder's home" ;;
  *[!A-Za-z0-9._/-]*) refuse "may only contain letters, digits, '.', '_', '/' and '-'" ;;
esac
case "/$dispatch/" in
  */../*) refuse "must not contain a '..' component" ;;
esac

# Single-quotes a string for the remote shell. The trailing x keeps $(...) from dropping final newlines.
quote() {
  quoted=$(printf '%sx' "$1" | sed "s/'/'\\\\''/g")
  printf "'%s'" "${quoted%x}"
}

host=$1
shift
exec ssh -T -o BatchMode=yes "$host" -- "exec env SSH_ORIGINAL_COMMAND=$(quote "$*") $(quote "$dispatch")"
