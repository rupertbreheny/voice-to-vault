# macOS Permissions & Automator Setup Guide

Apple protects Voice Memos recordings inside macOS sandbox containers:
```
~/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings
```
Because this path holds personal audio data, macOS **Transparency, Consent, and Control (TCC)** blocks standard shell processes from reading it without explicit permission, returning `Operation not permitted`.

To allow automated tools and background agents to sync your recordings without granting blanket Full Disk Access to your terminal, use the **Isolated Automator Wrapper Pattern**.

---

### Security Boundary: Never Point FDA at a Git Repo

Do **not** configure your Full Disk Access (FDA) Automator app to execute `scripts/sync-voice-memos.sh` directly inside your cloned repository or inside any agent-writable workspace. Any process running as you (including an AI agent or a `git pull`) could edit that script and inherit Full Disk Access (Mail, Messages, Safari history, Photos, and all other protected app containers).

Instead, install a **root-owned** standalone copy of the script — plus a minimal static `config.env` containing **only** the four sync keys — into `/Library/Application Support/voice-to-vault/`.

`sync-voice-memos.sh` is self-contained:
- It never calls helper scripts from this repository.
- It never runs `source` or `eval` on `config.env`.
- It reads `config.env` using a strict `KEY=VALUE` parser that accepts only `VOICE_MEMOS_DIR`, `AUDIO_INGESTION_DIR`, `LOG_FILE`, and `SYNC_EXTENSIONS`, rejects symlinks and group/world-writable files, and expands only leading `~` and `$HOME` / `${HOME}`.
- It uses a fixed `PATH` and writes logs/audio via `O_NOFOLLOW` / `O_EXCL` + atomic `rename` so planted links cannot redirect writes.

---

### Step 1: Install a Locked Copy of the Script

Run this yourself, in your own terminal, from a **fresh clone** that no agent has worked in (`install.sh` itself is only as trustworthy as the folder it sits in):

```bash
./scripts/install.sh
```

It asks for your password, stages root-owned copies in `/Library/Application Support/voice-to-vault/`, shows you the exact script and settings to review, and installs them only after you confirm. Run it again whenever you change `scripts/sync-voice-memos.sh` or `config.env`.

---

### Step 2: Create and Lock the Automator Application

1. Open **Automator.app** on your Mac (`Cmd + Space`, type `Automator`, press Enter).
2. Choose **New Document** → select **Application** → click **Choose**.
3. Search for **Run Shell Script** and drag it into the workflow canvas.
4. Configure the action:
   - **Shell**: `/bin/sh`
   - **Pass input**: `to stdin`
   - Paste exactly:
     ```sh
     exec /usr/bin/env -i HOME="$(eval echo "~$(/usr/bin/id -un)")" /bin/bash -p "/Library/Application Support/voice-to-vault/sync-voice-memos.sh"
     ```
   `env -i` and `bash -p` stop a caller's environment variables from redirecting or injecting code into the script, and your home folder is looked up from the system rather than taken from `$HOME`.
5. Save the application (`Cmd + S`) as `sync-voice-memos.app` in `/Applications`.
6. Lock the app itself so its command cannot be rewritten by user-owned processes:
   ```bash
   sudo chown -R root:wheel /Applications/sync-voice-memos.app
   sudo chmod -R go-w /Applications/sync-voice-memos.app
   ```

**Upgrading from an earlier guide:** remove your old app from Full Disk Access and delete it before doing this.

---

### Step 3: Grant Full Disk Access

1. Open **System Settings** → **Privacy & Security** → **Full Disk Access**.
2. Click `+` (authenticate with Touch ID / password).
3. Select `sync-voice-memos.app` and enable its toggle (**ON**).

---

### Step 4: Run the Sync

Invoke the wrapper using its **explicit absolute path** (avoid bare `open -a "sync-voice-memos.app"` name lookups):

```bash
open -a "/Applications/sync-voice-memos.app" -W
```

The `-W` flag waits until the sync completes before returning.

---

### Alternative: Grant Full Disk Access Directly to Terminal

> ⚠️ **This is a much larger grant than it sounds — read before choosing it.**
> Full Disk Access on a terminal applies to *everything that terminal ever runs*: every script, every package-manager install hook, and every AI agent you drive from that shell. It is not scoped to Voice Memos. It also covers Mail, Messages, Safari history, Photos, and every other app container on the machine.
> The Automator wrapper in Steps 1–3 exists precisely to avoid this. It limits the access to one root-owned script that copies audio files only. **Prefer the wrapper.**

If you accept that trade-off and run strictly by hand:
1. Go to **System Settings** → **Privacy & Security** → **Full Disk Access**.
2. Add your terminal application (e.g. **Terminal** or **iTerm**).
3. Run your standalone copy directly.

Revoke it the same way (toggle off, or `-` to remove) once you no longer need it.
