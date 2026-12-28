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

echo "These settings will be locked into the installed copy:"
grep -E '^[[:space:]]*(VOICE_MEMOS_DIR|AUDIO_INGESTION_DIR|SYNC_EXTENSIONS)=' "$CONFIG" || echo "(defaults)"
read -r -p "Install to $TARGET? [y/N] " answer
[ "$answer" = "y" ] || exit 1

sudo install -d -o root -g wheel -m 755 "$TARGET"
sudo install -o root -g wheel -m 755 "$REPO_ROOT/scripts/sync-voice-memos.sh" "$TARGET/sync-voice-memos.sh"
sudo install -o root -g wheel -m 644 "$CONFIG" "$TARGET/config.env"

echo "Installed. Now follow scripts/setup-permissions.md."
