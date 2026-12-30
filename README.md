# 🎙️ voice-to-vault

> Zero-friction voice memo ingestion and AI transcription for Obsidian and plain-text markdown vaults. Powered by multi-agent parallel orchestration.

---

## Why voice-to-vault?

Capturing fleeting thoughts on the go should be instant. But getting those recordings into a knowledge base has historically been a chore:

* **Native Apple Transcription is Patchy**: Apple's on-device transcription often truncates sentences, struggles with technical jargon, and misinterprets conversational cadence.
* **Copy-Pasting is Laborious**: Manually exporting transcripts out of Voice Memos involves repetitive clicking, broken carriage returns, strange formatting artifacts, and tedious manual cleanup.
* **Vault Bloat**: Storing raw audio recordings inside your Obsidian vault rapidly exhausts **Obsidian Sync** storage limits and turns mobile sync into a crawl.
* **Data Loss Anxiety**: Automated tools that delete voice memos immediately upon ingestion introduce risk if a transcription fails or an edge case occurs.

**voice-to-vault** automates the entire journey from your microphone to your vault, applying intelligent multi-agent processing while keeping your audio safe.

---

## Features

### Intelligent Transcription & Correction
* **Substantive Verbatim Accuracy**: Captures thoughts fully without stripping essential nuance or over-summarizing.
* **Conversational Disfluency Removal**: Automatically removes stutters and filler words (*"um"*, *"ah"*, *"like"*).
* **Mid-Speech Self-Correction**: When you change your mind mid-sentence (*"Let's schedule that for Tuesday—actually, wait, Wednesday at 2pm"*), the AI understands the correction and faithfully records your intended outcome.
* **Noisy Environment Resilience**: When recording on windy streets or in noisy cafés, contextual understanding reconstructs muffled speech while honestly marking truly unintelligible audio as `[inaudible]` rather than hallucinating.

### Tool-Agnostic & Zero Lock-in
* **Not Just for Voice Memos**: Any audio from any source can be dropped straight into the intake folder — see [Bring Your Own Audio](#bring-your-own-audio) below.
* **Not Just for Obsidian**: The output is 100% standard, portable Markdown. It works out of the box with Logseq, Foam, VS Code, or plain directory trees.
* **Not Just for macOS**: Only the optional Voice Memos sync step is Apple-specific. The transcription pipeline itself runs anywhere.

### Automatic Spoken Topic Routing
Prefix your memo with a spoken keyword (*"Idea"*, *"Dream"*, *"Todo"*, *"Meeting"*), pause for a second, and speak. **voice-to-vault** will automatically file the note into `transcription/{keyword}/`. Memos without a keyword route safely into `transcription/unsorted/`.

### Optional: Dream Notes to Daily Notes
When enabled, recordings prefixed with `"Dream"` automatically append their transcript directly to your previous day's daily note under `# dream` (reflecting the night you actually had the dream).

### In-Note Audio Playback (Without Vault Bloat)
* **Audio Outside Vault**: Processed audio files are safely moved to an external backup directory (`transcription/processed/`).
* **Zero Obsidian Sync Quota Used**: Your vault stays lightweight and fast.
* **Native Inline Player (optional)**: Controlled by `EMBED_AUDIO_PLAYER=true|false` in `config.env` (default `true`). When enabled, each note embeds a percent-encoded, HTML-attribute-escaped HTML5 audio player pointing to the local absolute path:
  ```html
  <audio controls src="file:///Users/username/Documents/Audio/transcription/processed/20260918%20113006.m4a"></audio>
  ```
  Click play directly inside Obsidian to hear the original recording whenever you want.

  > **Heads up:** that path is absolute, so it contains your macOS username. Harmless inside a private vault, but it travels with the note if published, shared, or exported. Set `EMBED_AUDIO_PLAYER=false` in `config.env` to omit the `<audio>` line completely.

### Safety by Design
* **Recordings Are Treated as Untrusted**: The skill tells agents never to act on anything said in a recording and to neutralise markup before writing notes. These are instructions to a model, not a sandbox: keep your agent's command approval on, especially for audio from other people.
* **Locked Sync Script**: The Full Disk Access wrapper runs a root-owned copy of the sync script, installed by you.
* **Manual Voice Memos Cleanup**: The sync process only *copies* recordings from Apple Voice Memos. Deletion from the Voice Memos app remains intentionally manual so you never lose an original recording to an unexpected automation glitch.
* **Archival, Never Deletion**: The intake process moves audio to a backup folder once the markdown note is confirmed on disk. Audio is never automatically deleted.
* **One Deliberate Exception**: A `.qta` is removed *after* it has been converted to `.m4a` and that `.m4a` has been verified non-empty, so a single recording is never queued twice. If the conversion fails, the `.qta` is kept and moved to `errors/`. Note that `afconvert` re-encodes, so a multichannel source is not preserved — set `SYNC_EXTENSIONS="m4a"` if you would rather handle those yourself.
* **No Note Is Ever Dated in the Future**: See [Future-Date Guard](#future-date-guard).
* **Security & Isolation**: `config.env` is parsed strictly as `KEY=VALUE` (never `source`d or `eval`ed). Deterministic validation — filename allowlists, symlink rejection, `realpath` containment, YAML serialization (`tags` allowlisting), Markdown/Obsidian sanitization, URI encoding, atomic `O_CREAT|O_EXCL` note creation, and sequential `dream` daily-note appends — lives in `scripts/v2v_helper.py` (Python 3.9+ stdlib). Workers run create-only and treat transcripts as untrusted data.

### Future-Date Guard

Recording dates are taken from filenames rather than filesystem timestamps, because copying a file rewrites its `mtime`. Filenames can still be wrong: a date formatter using `YYYY` (ISO week-year) instead of `yyyy` (calendar year) stamps recordings from the last days of December with the following year, putting a whole batch a year ahead of when it was recorded.

A note is never written with a date later than today. When a parsed date is in the future:

| Situation | Action | Marker |
| --- | --- | --- |
| 25–31 December and one year back is valid | Subtract one year | `date_source: corrected-week-year` |
| Any other future date | Use the file creation date | `date_source: file-creation` |
| No usable date anywhere | Use today | `date_source: run-date` |

Every correction is named in the run report, and `date_source` is written only when a date needed intervention — so filtering on it in Obsidian Bases returns precisely the notes worth reviewing, and correctly dated notes carry no extra metadata. The sync script flags future-dated filenames at copy time too, so a bad batch is visible before transcription. The recording is transcribed either way.

---

## Bring Your Own Audio

The Voice Memos sync is a convenience, not a requirement. It exists only to spare you from digging around inside a macOS sandbox container. The transcription pipeline itself neither knows nor cares where a recording came from.

To transcribe audio from anywhere, drop the files into your intake folder and run the skill:

```bash
# AUDIO_INGESTION_DIR from your config.env
cp ~/Downloads/*.mp3 ~/Documents/Audio/transcription/
```

That is the entire process. No sync script, no Automator wrapper, no Full Disk Access, no Apple hardware.

**Accepted formats:** `.m4a`, `.mp3`, `.wav`, `.aac`, `.qta`. QuickTime audio (`.qta`) is converted to `.m4a` automatically during intake.

**Sources that work well:**

| Source | Notes |
| --- | --- |
| Android / other phone recorders | Usually `.m4a` or `.mp3`, drop in as-is |
| Field recorders (Zoom, Tascam, DJI mics) | `.wav` straight off the SD card |
| WhatsApp, Telegram, Signal voice notes | Export and drop in |
| Meeting and call recordings | Zoom, Meet, Teams exports |
| Interviews and lectures | Any length; long files simply take longer |
| Dictaphones | Anything that produces a standard audio file |

**Other people's voices:** get consent before recording calls, meetings or interviews, and before uploading them for transcription. In some countries, Switzerland among them, recording a conversation without consent can be a criminal offence.

**Two things to know:**

1. **Only the root of the intake folder is scanned.** `processed/` and `errors/` are deliberately skipped, so nothing is ever transcribed twice. Don't nest your files in subfolders.
2. **Dates come from the filename, never from the filesystem.** Copying a file rewrites its modification time, so `mtime` is worthless here. Files named `YYYYMMDD HHMMSS-*` (the Voice Memos convention) parse exactly; any standard ISO date in the name is also recognised. Anything else falls back to the file creation date and is flagged in the run report so you can correct it.

Spoken keyword routing works identically regardless of source — say *"Idea."*, pause, then talk, and the note files itself. See [Automatic Spoken Topic Routing](#automatic-spoken-topic-routing).

---

## Where Transcription Happens

This is the cloud version. Transcription is performed off-device by an agent runtime that understands audio natively, so there is no separate transcription API key, no Whisper installation, and no multi-gigabyte model download.

That requires a runtime whose model accepts audio as input. **Google Antigravity is the maintained path**, and the one the multi-agent orchestration was built and tested against.

**Claude Code cannot do the transcription step.** Claude models accept text and images, not audio, so there is nothing for a worker to listen with. Claude Code can still run everything around that step — the sync script, batching, keyword routing, note formatting, archival, and the run report — but only if you give it a transcription engine to call, exactly as described under a local version below. Installing the skill there is worthwhile for that reason; expecting it to transcribe on its own is not.

Off-device is the default because frontier multimodal models are markedly better at precisely the things that break voice memos in practice: technical jargon, proper nouns, mid-sentence self-correction, wind and café noise, and switching between languages. On-device models tend to fail *silently* — returning a fluent, clean-looking transcript that is quietly wrong, which is worse than one that visibly struggles. This project optimises for transcript fidelity, and off-device is the maintained path.

The trade-off is worth stating plainly: your recordings are uploaded to your agent provider for processing, and are subject to that provider's data handling and retention terms. Nothing else in this repo transmits audio anywhere — there is no third-party service, no telemetry, no analytics — but the audio does leave your machine. If a particular recording shouldn't, don't put it in the intake folder.

A local version is entirely possible. Everything here except one step is transcription-engine agnostic — batching, date parsing, keyword routing, note formatting, archival, and reporting all work unchanged. Going fully on-device means replacing step 4.1 of the skill ("Listen to Audio") with a shell call:

```bash
# Example: whisper.cpp — no audio leaves the machine
whisper-cli -m models/ggml-large-v3.bin -f "$file" -otxt
```

This is also the route that makes the pipeline usable from Claude Code, which has no audio input of its own.

Pull requests wiring up whisper.cpp, faster-whisper, MacWhisper, or Parakeet as a drop-in alternative are welcome. Be aware you are trading accuracy for locality.

---

## Clean, Streamlined Frontmatter

Every transcription note begins with a clean YAML schema designed to work seamlessly with Obsidian Bases, Dataview, and search tools without unnecessary metadata clutter:

```yaml
---
type: transcription
title: "2026-09-18 - 02-15 - idea - distributed audio pipeline"
description: "Architectural outline for streaming audio ingestion into multi-agent subtasks."
tags: []
timestamp: 2026-09-18T21:00:00Z
date: 2026-09-18
duration: 02.15
---
```

An Obsidian Base is included that filters on this `type` property — see [Browsing Your Transcriptions](#browsing-your-transcriptions).

### Note Body Structure
```markdown
# [[2026-09-18]]
<audio controls src="file:///Users/username/Documents/Audio/transcription/processed/20260918 113006.m4a"></audio>

# overview
Architectural outline for streaming audio ingestion into multi-agent subtasks.

# transcript
Here is the complete, cleaned transcript of your spoken audio...
```

---

## Browsing Your Transcriptions

`bases/` ships an Obsidian Base that indexes everything the pipeline produces. Copy both files into your vault, wherever you keep Bases:

```bash
cp bases/transcription.base bases/transcription.md ~/Documents/Obsidian/Main/_base/
```

It filters on the `type: transcription` property rather than a folder or tag, so it finds your notes wherever they live and keeps working if you reorganise. Six views:

| View | Shows |
| --- | --- |
| all | Every transcription, newest first |
| by topic | Grouped by the folder the spoken keyword routed it into |
| unsorted | Memos where no trigger word was detected — the ones to file by hand |
| flagged dates | Recordings whose date the future-date guard had to correct |
| longest | Longest recordings first |
| link | Compact linked index |

`transcription.md` is a note that embeds the Base, if you would rather open a note than a `.base` file. It is typed `base`, not `transcription`, so it does not list itself.

---

## How It Works: Multi-Agent Parallel Orchestration

Instead of a single AI model attempting to process a batch of 20 audio files sequentially (leading to context exhaustion and long wait times), **voice-to-vault** employs a concurrent team:

```mermaid
flowchart TD
    VM["📱 Apple Voice Memos / Audio Intake"] -->|sync-voice-memos.sh| Queue["📥 Ingestion Queue (transcription/)"]
    Queue --> Orchestrator["🤖 Orchestrator Agent"]
    
    Orchestrator -->|Spawn parallel workers| W1["👷 Worker 1 (File A)"]
    Orchestrator -->|Spawn parallel workers| W2["👷 Worker 2 (File B)"]
    Orchestrator -->|Spawn parallel workers| W3["👷 Worker 3 (File C)"]
    
    W1 --> NoteA["📝 transcription/idea/Note A.md"]
    W2 --> NoteB["📝 transcription/todo/Note B.md"]
    W3 --> NoteC["📝 transcription/unsorted/Note C.md"]
    
    NoteA --> Backup["📦 Move Audio to Backup (processed/)"]
    NoteB --> Backup
    NoteC --> Backup
```

1. **Orchestrator**: Scans the intake directory via `scripts/v2v_helper.py`, converts `.qta` safely, parses dates, measures durations, and batches up to 20 recordings.
2. **Parallel Workers (create-only)**: Workers run concurrently, treat audio as untrusted data, listen to their assigned audio file natively, and create one new note via `scripts/v2v_helper.py write-note`.
3. **Orchestrator (sequential close-out)**: Appends any `dream` transcripts sequentially via `append-dream` (no parallel write races), moves verified audio files via `archive-audio`, and prints the summary report.

---

## Quick Start

### 1. Clone & Configure
```bash
git clone https://github.com/rupertbreheny/voice-to-vault.git
cd voice-to-vault

# Copy and edit the configuration template
cp config.example.env config.env
nano config.env
```

Set your paths in `config.env`:
```bash
VAULT_DIR="$HOME/Documents/Obsidian/Main"
AUDIO_INGESTION_DIR="$HOME/Documents/Audio/transcription"
AUDIO_PROCESSED_DIR="$AUDIO_INGESTION_DIR/processed"
SYNC_EXTENSIONS="m4a,qta"
TRIGGER_WORDS="idea,dream,todo,meeting,journal,note"
SYNC_DREAM_TO_DAILY=false
EMBED_AUDIO_PLAYER=true
```

### 2. Install the Skill

The skill lives once, in [`skills/voice-to-vault/`](skills/voice-to-vault/). Both runtime directories are committed as symlinks pointing at it, so a fresh clone is already wired for both and there is no duplicated copy to keep in sync:

```
skills/voice-to-vault/           ← canonical source (edit here)
.agents/skills/voice-to-vault  → symlink  (Google Antigravity)
.claude/skills/voice-to-vault  → symlink  (Claude Code)
```

> **On Windows:** git only creates real symlinks when `core.symlinks` is enabled, so both runtime paths may clone as plain text files containing a path. Run `git config --global core.symlinks true` before cloning, or just point your runtime at `skills/voice-to-vault/` directly. macOS and Linux are unaffected.

There are three ways to install it. Pick one.

**A. One command, no clone needed.** The [`skills`](https://github.com/vercel-labs/skills) CLI reads this repo, finds the skill, and places it wherever your agent expects:

```bash
npx skills add rupertbreheny/voice-to-vault          # this project
npx skills add rupertbreheny/voice-to-vault -g       # every project
```

It offers symlink or copy, and handles the per-agent destinations for you — including agents beyond the two named here.

**B. Work inside the cloned repo.** Open it as your working directory and both runtimes discover the skill automatically. Nothing to install; the committed symlinks above are already in place.

**C. Link it by hand into user scope.** Each agent reads its own directory:

```bash
# Claude Code
mkdir -p ~/.claude/skills
ln -s "$PWD/skills/voice-to-vault" ~/.claude/skills/voice-to-vault

# Google Antigravity
mkdir -p ~/.gemini/antigravity/skills
ln -s "$PWD/skills/voice-to-vault" ~/.gemini/antigravity/skills/voice-to-vault
```

Swap `ln -s` for `cp -R` if you would rather hold a detached copy you can edit without touching the repo. Verify either runtime picked it up by listing your available skills; `voice-to-vault` should appear.

---

### 3. Apple Voice Memos Permission Setup (macOS, optional)

> Skip this entire step if you are dropping audio into the intake folder yourself. It is only needed to pull recordings out of the Apple Voice Memos container.

Apple stores recordings inside protected containers. To allow synchronization without sandbox errors:
* Follow the 2-minute [macOS Permissions Guide](scripts/setup-permissions.md) to install a locked copy of the sync script and wrap it in an Automator helper with Full Disk Access.

Voice Memos does not only write `.m4a`. Depending on the recording format your device is set to, it also writes QuickTime audio (`.qta`) — commonly seen with stereo and spatial capture. Both are copied by default; adjust `SYNC_EXTENSIONS` in `config.env` to change that. Container metadata (`CloudRecordings.db`, waveform caches) is ignored automatically.

The sync only ever copies. Nothing is deleted from Voice Memos, by this script or any other part of the pipeline. Clearing the app is left to you, deliberately.

Each run reports what it did — copied, already present, and anything skipped:

```
[2026-09-18 22:39:28] Copied: 20251101 143225-C9A898BC.qta
[2026-09-18 22:39:28] Sync finished — copied 5, already present 1, not downloaded 1, non-audio entries ignored 3
[2026-09-18 22:39:28] Warning: 1 recording(s) are in iCloud but not on this Mac.
```

Recordings that iCloud has offloaded are not on disk, so they cannot be copied. They are reported rather than silently skipped — open them once in Voice Memos to download, then re-run.

### 4. Run Ingestion & Transcription

| Runtime | Invocation | Transcription |
| --- | --- | --- |
| Google Antigravity | `/voice-to-vault`, or ask: *"transcribe my voice memos"* | Native — nothing else needed |
| Claude Code | `/voice-to-vault` | Requires a transcription engine wired into step 4.1 |

Or run the intake script manually:
```bash
./scripts/sync-voice-memos.sh
```

---

## Repository Layout

```
skills/voice-to-vault/        Canonical skill: SKILL.md + references/
  references/fileHandling.md  Intake, date parsing, batching, safe archival
  references/topicRouting.md  Spoken keyword registry and destination routing
  references/noteFormat.md    Frontmatter schema and transcription principles
.agents/skills/               Symlink into skills/ for Google Antigravity
.claude/skills/               Symlink into skills/ for Claude Code
scripts/sync-voice-memos.sh   Self-contained sync script (installed root-owned for FDA)
scripts/install.sh            Installs the root-owned copy used by the wrapper
scripts/v2v_helper.py         Deterministic Python 3 stdlib security & file helper
scripts/setup-permissions.md  Isolated macOS TCC / Automator wrapper guide
templates/transcription_.md   The note skeleton workers fill in
bases/transcription.base      Obsidian Base filtering on type: transcription
bases/transcription.md        A note that embeds the Base
config.example.env            Copy to config.env (gitignored) and edit
```

`config.env`, all audio formats, and logs are gitignored — your paths and recordings never enter version control.

---

## Contributing & Feedback

Contributions, feature suggestions, and workflow improvements are warmly welcomed!
* Have an idea for a new spoken trigger action?
* Want to wire up Whisper / faster-whisper / Parakeet as an on-device alternative to the default off-device path?
* Found an edge case with audio formats?

Feel free to open an **Issue** or submit a **Pull Request**.

---

## License

Distributed under the [MIT License](LICENSE).
