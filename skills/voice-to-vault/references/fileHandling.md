# File Handling & Intake Protocol

How audio files are discovered, validated, dated, named, and safely preserved after transcription.

All filesystem operations in this protocol are enforced deterministically by `scripts/v2v_helper.py` (Python 3.9+ stdlib only) rather than relying solely on agent prose.

## 1. The Intake Directory
The default intake directory is configured via `AUDIO_INGESTION_DIR` in `config.env` (e.g. `~/Documents/Audio/transcription`).

- **Scan the root of the intake folder only.** Do not recurse into subdirectories — the `processed/` and `errors/` subfolders are skipped automatically by `python3 scripts/v2v_helper.py scan`.
- **Symlink rejection & containment:** `AUDIO_INGESTION_DIR`, `AUDIO_PROCESSED_DIR`, `VAULT_DIR`, and every processed file/note must not be symlinks and must resolve strictly within their configured root via `realpath`. Symlinks found in the intake directory are skipped and reported.
- **Accepted formats:** `.m4a`, `.mp3`, `.wav`, `.aac`, and `.qta`.
- **Recordings arrive from two routes, and are treated identically:**
  1. The Voice Memos sync script (run as a root-owned copy outside the repo — see `scripts/setup-permissions.md`), which copies configured audio extensions (`SYNC_EXTENSIONS` in `config.env`, restricted to `m4a`, `qta`, `mp3`, `wav`, `aac`).
  2. The user dropping files in directly from any other source — another phone, a field recorder, a meeting export, a messaging app voice note. There is no Voice Memos or macOS dependency on this route.
  Never assume a file came from Voice Memos. Filenames from other sources will not follow Apple's convention — see date derivation below.
- **QuickTime Audio (.qta) conversion:** Voice Memos writes `.qta` for some recording formats (commonly stereo / spatial capture). Run:
  ```bash
  python3 scripts/v2v_helper.py convert-qta --file "$abs_qta_path"
  ```
  The helper:
  1. Verifies the file is a regular non-symlink directly inside `AUDIO_INGESTION_DIR` and refuses to convert or overwrite if a matching `.m4a` already exists (case-insensitively) in either `AUDIO_INGESTION_DIR` or `AUDIO_PROCESSED_DIR` (if one exists, moves the `.qta` to `errors/` and reports both files).
  2. Invokes `/usr/bin/afconvert -f m4af -d aac <abs_src> <abs_tmp>` (note: `afconvert` rejects `--`; canonicalized absolute paths starting with `/` prevent option injection).
  3. **Verifies** `afconvert` exited successfully, the temp `.m4a` exists and is non-empty, and `afinfo` reports a duration within 1 second of the source `.qta`, links it atomically without clobbering, and **only then** unlinks the intermediate `.qta`.
  4. On any failure, duration mismatch, or zero-byte output, removes only the temp file, **keeps the `.qta`**, moves it safely to `errors/`, and reports it. Never delete an unconverted source.

  **Why this deletion is deliberate.** The verified `.m4a` is a complete replacement for the same recording, so keeping both would double-queue it. This is the one and only deletion in the pipeline, it is conditional on a verified conversion, and it applies solely to an intermediate file this pipeline itself created a replacement for. It does not contradict the never-delete rule in section 5, which governs recorded audio.

  **Know the trade-off:** `afconvert` re-encodes. If the source carried multichannel or spatial capture you want to preserve, set `SYNC_EXTENSIONS="m4a"` and handle `.qta` files yourself.

## 2. Recording Date Derivation: Filename vs. Filesystem
**Critical rule:** Always derive the recording date from the filename, never from filesystem modification time (`mtime`). Use `python3 scripts/v2v_helper.py probe-audio --file "$abs_audio_path"` to apply these rules deterministically.

Apple Voice Memos and batch-copied files share the naming convention:
```
YYYYMMDD HHMMSS-HASH.m4a
```
* **Why mtime is unreliable**: Copying or downloading files stamps them with the copy date, not the recording date.
* **The parsing rule**: Extract the leading 8 digits (`YYYYMMDD` → `YYYY-MM-DD`) and validate it as a real calendar date. If a custom file does not match, look for an ISO date (`YYYY-MM-DD` / `YYYY_MM_DD`) in the name, or fall back to the file creation date (and report the fallback).

### Future-date guard (mandatory)

**A recording cannot have been made in the future. Never write a note dated later than today.** Both `probe-audio` and `write-note` enforce this rule.

If the candidate date is later than today:
1. **Week-year rollover (25–31 December):** If subtracting one year yields a date on or before today, use it and set `date_source: corrected-week-year`.
2. **Otherwise:** Use the file creation date if on or before today (`date_source: file-creation`), else today's date (`date_source: run-date`).
3. **Always report every correction** in the run summary: file, rejected date, substituted date, and reason.

## 3. Batch Selection
1. `v2v_helper.py scan` lists all accepted non-symlink regular files in the intake root.
2. It sorts by parsed date and filename, selecting up to `BATCH_LIMIT` (default 20, bounds 1–500) most recent files, ordered **oldest to newest**.

## 4. Note Filename Convention
- **Routed (recognized trigger word):**
  ```
  {YYYY-MM-DD} - {mm-ss} - {trigger word} - {sanitized summary}.md
  ```
- **Fallback (no trigger word):**
  ```
  {YYYY-MM-DD} - {mm-ss} - {sanitized summary}.md
  ```
- `{mm-ss}`: Audio duration zero-padded, measured by `afinfo` inside `v2v_helper.py probe-audio`.
- **Strict allowlist:** `v2v_helper.py write-note` strips anything outside `[A-Za-z0-9 _-]`, collapses whitespace, blocks path separators / `..` / leading `.` or `-`, and caps length (summary max 60 chars, full stem max 120 chars).
- **Atomic collision avoidance:** `write-note` creates files with `O_CREAT | O_EXCL` (`0600`), trying ` - 2.md`, ` - 3.md`, etc. on collision. Parallel workers can never overwrite an existing note or each other's output.

## 5. Moving Processed Audio (Safe Backup Outside Vault)
Once the orchestrator confirms a note was created:
```bash
python3 scripts/v2v_helper.py archive-audio --file "$abs_audio_path" --dest processed
```
For failed files:
```bash
python3 scripts/v2v_helper.py archive-audio --file "$abs_audio_path" --dest errors
```
- **Never delete source audio automatically.** The single exception is an intermediate `.qta` whose converted `.m4a` replacement has been verified non-empty (section 1) — that is a duplicate this pipeline created a replacement for, not a recording being lost.
- **No-clobber moves:** `archive-audio` verifies symlinks and `realpath` containment and moves atomically (appending ` - 2`, ` - 3` before extension if a destination file already exists; cross-filesystem fallback copies to a temp file and verifies byte size before unlinking source). Apply the same rule to `errors/`.
- **Why audio is stored outside the vault:** Audio files are large binaries. Storing hundreds of voice memos inside an Obsidian vault quickly consumes Obsidian Sync storage limits (or cloud drive bandwidth) and bloats mobile sync times. Moving them to an external local directory preserves high-fidelity audio while keeping the vault nimble.
- **Optional embedded playback:** Controlled by `EMBED_AUDIO_PLAYER=true|false` in `config.env`. When `true`, `write-note` embeds a percent-encoded, HTML-attribute-escaped `file://` URI pointing into `AUDIO_PROCESSED_DIR`. When `false`, the `<audio>` line is omitted cleanly.
- **Voice Memos deletion is intentionally manual:** The sync script only *copies* recordings from Apple Voice Memos. Deleting recordings from the Voice Memos app is left to the user to guarantee zero accidental data loss.
