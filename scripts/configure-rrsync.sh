#!/bin/sh
# Writes a copy of Homebrew's rrsync that runs Homebrew's rsync, to <destination-dir>/rrsync.
#
# Why: stock rrsync execs Apple's /usr/bin/rsync (openrsync), which rejects options that
# Homebrew rsync 3.5.2 clients send, such as --drop-D. mac-node-dispatch runs the rrsync
# found beside it, the same way it runs mac-run.
#
# The M5 installer reuses this script to place a root-owned copy beside
# /usr/local/bin/mac-node-dispatch. For development:
#   scripts/configure-rrsync.sh .build/release
set -eu

source_rrsync=/opt/homebrew/bin/rrsync
stock_line="RSYNC = '/usr/bin/rsync'"
configured_line="RSYNC = '/opt/homebrew/bin/rsync'"

if [ $# -ne 1 ]; then
    echo "usage: $0 <destination-dir>" >&2
    exit 64
fi
destination_dir=$1

stock_line_count=$(grep -c -x -F "$stock_line" "$source_rrsync" || true)
if [ "$stock_line_count" -ne 1 ]; then
    echo "$0: expected exactly one line \"$stock_line\" in $source_rrsync but found $stock_line_count; the upstream script changed" >&2
    exit 1
fi

destination=$destination_dir/rrsync
while IFS= read -r line || [ -n "$line" ]; do
    if [ "$line" = "$stock_line" ]; then
        printf '%s\n' "$configured_line"
    else
        printf '%s\n' "$line"
    fi
done < "$source_rrsync" > "$destination"
chmod 755 "$destination"
