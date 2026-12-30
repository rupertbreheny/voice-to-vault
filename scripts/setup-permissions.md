# macOS Permissions & Automator Setup Guide

Apple protects Voice Memos recordings inside macOS sandbox containers:
```
~/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings
```
Because this path holds personal audio data, macOS **Transparency, Consent, and Control (TCC)** blocks standard shell processes from reading it without explicit permission, returning `Operation not permitted`.

To allow automated tools and background agents to sync your recordings without granting blanket Full Disk Access to your terminal, use the **Isolated Automator Wrapper Pattern**.

---

### Security Boundary: Never Point FDA at a Git Repo

Do **not** configure your Full Disk Access (FDA) Automator app to execute `scripts/sync-voice-memos.sh` directly inside your cloned repository or inside any agent-writable workspace. Any process that can edit that script gains Full Disk Access (Mail, Messages, Safari history, Photos, and all other protected app containers).

Instead, install a standalone copy of the script — plus a minimal static `config.env` containing **only** the four sync keys — into a locked-down directory outside your repo and workspaces.

`sync-voice-memos.sh` is self-contained:
- It never calls helper scripts from this repository.
- It never runs `source` or `eval` on `config.env`.
- It reads `config.env` from **its own directory** using a strict `KEY=VALUE` parser that accepts only `VOICE_MEMOS_DIR`, `AUDIO_INGESTION_DIR`, `LOG_FILE`, and `SYNC_EXTENSIONS`, rejects symlinks and group/world-writable files, and expands only leading `~` and `$HOME` / `${HOME}`.

---

### Step 1: Install the Isolated Sync Copy

```bash
FDA_DIR="$HOME/Library/Application Support/voice-to-vault/sync"
mkdir -p -- "$FDA_DIR"
chmod 700 "$FDA_DIR"

cp -- "$PWD/scripts/sync-voice-memos.sh" "$FDA_DIR/sync-voice-memos.sh"
chmod 700 "$FDA_DIR/sync-voice-memos.sh"

# Create a minimal sync-only config beside the copied script (optional if defaults fit).
cat > "$FDA_DIR/config.env" <<'EOF'
VOICE_MEMOS_DIR="$HOME/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings"
AUDIO_INGESTION_DIR="$HOME/Documents/Audio/transcription"
LOG_FILE="$HOME/Library/Logs/voice-memo-sync.log"
SYNC_EXTENSIONS="m4a,qta"
EOF
chmod 600 "$FDA_DIR/config.env"
```

When you update this repository, review the diff of `scripts/sync-voice-memos.sh` and re-copy it manually to `"$FDA_DIR"` so repo changes never silently alter FDA-privileged code.

> **Optional extra hardening:** after verifying your config, run `chmod 500 "$FDA_DIR/sync-voice-memos.sh"` and `chmod 400 "$FDA_DIR/config.env"` (and avoid putting `$FDA_DIR` in any agent's workspace allowlist).

---

### Step 2: Create an Automator Application

1. Open **Automator.app** on your Mac (`Cmd + Space`, type `Automator`, press Enter).
2. Choose **New Document** → select **Application** → click **Choose**.
3. In the search bar on the top-left, search for **Run Shell Script**.
4. Drag **Run Shell Script** into the workflow canvas.
5. Configure the action:
   - **Shell**: `/bin/bash`
   - **Pass input**: `to stdin`
   - Replace the placeholder with the **isolated copy** path (not the repo path):
     ```bash
     /bin/bash "$HOME/Library/Application Support/voice-to-vault/sync/sync-voice-memos.sh"
     ```
6. Save the application (`Cmd + S`):
   - Name: `sync-voice-memos.app`
   - Location: e.g. `~/Applications/sync-voice-memos.app` (outside agent-writable workspaces).

---

### Step 3: Grant Full Disk Access

1. Open **System Settings** → **Privacy & Security** → **Full Disk Access**.
2. Click `+` (authenticate with Touch ID / password).
3. Select `sync-voice-memos.app` and enable its toggle (**ON**).

---

### Step 4: Run the Sync

Invoke the wrapper using its **explicit absolute path** (avoid bare `open -a "sync-voice-memos.app"` name lookups):

```bash
open -a "$HOME/Applications/sync-voice-memos.app" -W
```

The `-W` flag waits until the sync completes before returning.

---

### Alternative: Grant Full Disk Access Directly to Terminal

> **Read before choosing this.**
> Full Disk Access on a terminal applies to *everything that terminal ever runs*: every script, every package-manager install hook, and every AI agent driven from that shell. It covers Mail, Messages, Safari history, Photos, and every other app container on the machine.
> The isolated Automator wrapper above limits that grant to a standalone copy of `sync-voice-memos.sh` outside your repo and workspaces. **Prefer the isolated wrapper.**

If you accept that trade-off and run strictly by hand:
1. Go to **System Settings** → **Privacy & Security** → **Full Disk Access**.
2. Add your terminal application (e.g. **Terminal** or **iTerm**).
3. Run your standalone copy directly.

Revoke it the same way (toggle off, or `-` to remove) once you no longer need it.
