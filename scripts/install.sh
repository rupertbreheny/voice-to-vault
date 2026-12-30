#!/bin/bash -p
# Install a root-owned copy of the sync script and its settings, so that the
# thing holding Full Disk Access cannot be edited by your own processes,
# AI agents included. Run it yourself, after reading the script it installs.
# Run it again after you change the script or config.env.
set -euo pipefail
PATH=/usr/bin:/bin:/usr/sbin:/sbin

[ "$(uname)" = "Darwin" ] || { echo "macOS only." >&2; exit 1; }
[ "$(id -u)" -ne 0 ] || { echo "Run without sudo; it will ask when needed." >&2; exit 1; }

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="/Library/Application Support/voice-to-vault"
CONFIG="$REPO_ROOT/config.env"
[ -f "$CONFIG" ] || CONFIG="$REPO_ROOT/config.example.env"

# Stage root-owned copies first, then review THOSE: what you read is what gets
# installed, even if something edits the repository while you are reading.
sudo install -d -o root -g wheel -m 755 "$TARGET"
sudo install -o root -g wheel -m 644 "$REPO_ROOT/scripts/sync-voice-memos.sh" "$TARGET/sync-voice-memos.sh.new"
sudo install -o root -g wheel -m 644 "$CONFIG" "$TARGET/config.env.new"

echo "Review the script and settings about to get Full Disk Access (q to leave the viewer)."
read -r -p "Press Return to view. " _
cat "$TARGET/config.env.new" "$TARGET/sync-voice-memos.sh.new" | LESSSECURE=1 less

read -r -p "Install exactly what you just read? [y/N] " answer
if [ "$answer" != "y" ]; then
    sudo rm -f "$TARGET/sync-voice-memos.sh.new" "$TARGET/config.env.new"
    exit 1
fi
sudo mv -f "$TARGET/config.env.new" "$TARGET/config.env"
sudo mv -f "$TARGET/sync-voice-memos.sh.new" "$TARGET/sync-voice-memos.sh"
sudo chmod 755 "$TARGET/sync-voice-memos.sh"

echo "Installed. Now follow scripts/setup-permissions.md."
