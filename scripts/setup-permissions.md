# macOS Permissions & Automator Setup Guide

Apple protects Voice Memos recordings inside macOS sandbox containers:
```
~/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings
```
Because this path holds personal audio data, macOS **Transparency, Consent, and Control (TCC)** blocks standard shell processes from reading it without explicit permission, returning `Operation not permitted`.

To allow automated tools and background agents to sync your recordings seamlessly without granting blanket Full Disk Access to your entire shell or terminal, use the **Automator Wrapper Pattern**.

---

### Step 1: Install a locked copy of the script

Never point a Full Disk Access app at the script in your cloned repository. Anything running as you (including an AI agent, or a `git pull`) could change that file and inherit the access.

Run this yourself, in your own terminal, from a **fresh clone** that no agent has worked in (`install.sh` itself is only as trustworthy as the folder it sits in):
```bash
./scripts/install.sh
```
It asks for your password, shows you the exact script and settings to be installed, and puts root-owned copies of the script and your settings in `/Library/Application Support/voice-to-vault/`. Run it again whenever you change either one.

### Step 1b: Create the Automator Application

1. Open **Automator.app**, choose **New Document** → **Application**.
2. Drag **Run Shell Script** into the workflow.
3. Set **Shell** to `/bin/sh` and paste exactly:
   ```bash
   exec /usr/bin/env -i HOME="$(eval echo "~$(/usr/bin/id -un)")" /bin/bash -p "/Library/Application Support/voice-to-vault/sync-voice-memos.sh"
   ```
   `env -i` and `bash -p` stop a caller's environment variables from redirecting or injecting code into the script, and your home folder is looked up from the system rather than taken from `$HOME`.
4. Save as `sync-voice-memos.app` in `/Applications`.
5. Lock the app itself, so its command cannot be rewritten:
   ```bash
   sudo chown -R root:wheel /Applications/sync-voice-memos.app
   sudo chmod -R go-w /Applications/sync-voice-memos.app
   ```

**Upgrading from the earlier guide:** remove your old app from Full Disk Access and delete it before doing this.

---

### Step 2: Grant Full Disk Access

1. Open **System Settings** on macOS.
2. Navigate to **Privacy & Security** → **Full Disk Access**.
3. Click the `+` icon at the bottom of the list (authenticate with your Touch ID / password).
4. Select your newly created `sync-voice-memos.app`.
5. Ensure the toggle switch next to `sync-voice-memos.app` is enabled (**ON**).

---

### Step 3: Run the Sync

Now, any automation script, cron job, or AI agent can trigger a sync cleanly by invoking:
```bash
open -a "/path/to/sync-voice-memos.app" -W
```
The `-W` flag tells the terminal to wait until the sync completes before returning.

### Alternative: Grant Full Disk Access Directly to Terminal

> ⚠️ **This is a much larger grant than it sounds — read before choosing it.**
> Full Disk Access on a terminal applies to *everything that terminal ever runs*: every script, every package-manager install hook, and every AI agent you drive from that shell. It is not scoped to Voice Memos. It also covers Mail, Messages, Safari history, Photos, and every other app container on the machine.
> The Automator wrapper in Steps 1–3 exists precisely to avoid this. It limits the access to one locked script that copies audio files only. **Prefer the wrapper.**

If you accept that trade-off and run scripts strictly by hand:
1. Go to **System Settings** → **Privacy & Security** → **Full Disk Access**.
2. Add your terminal application (e.g. **Terminal**, **iTerm**, or your IDE).
3. Run `scripts/sync-voice-memos.sh` directly.

Revoke it the same way (toggle off, or `-` to remove) once you no longer need it.
