# Topic Routing & Keyword Conventions

How spoken keywords dictate note organization, folder hierarchy, and optional integrations.

## 1. The Spoken Keyword Habit
When dictating memos, the user can prefix recordings with a topic keyword:
1. Speak the keyword clearly as the first word (e.g., *"Todo."*, *"Idea."*, *"Dream."*).
2. Pause briefly for 1–2 seconds.
3. Speak the main body of the note.

## 2. Trigger Word Registry
Configured via `TRIGGER_WORDS` in `config.env`.

Default recognized trigger words:
- `idea`
- `dream`
- `todo`
- `meeting`
- `journal`
- `note`

`scripts/v2v_helper.py` validates every entry in `TRIGGER_WORDS` against `^[a-z0-9][a-z0-9_-]{0,31}$` and rejects reserved names (`processed`, `errors`, `unsorted`, `.`, `..`).

### Extraction Logic:
1. Extract the first word of the transcript.
2. Strip surrounding punctuation (`"Idea,"` → `Idea`, `Todo.` → `Todo`).
3. Lowercase the word (`idea`).
4. Pass it to `v2v_helper.py write-note` as `keyword`. The helper deterministically verifies membership in `TRIGGER_WORDS`; any unknown, malformed, or path-like keyword falls back safely to `unsorted`.

Spoken audio can never override routing outside `TRIGGER_WORDS` or escape `{VAULT_DIR}/transcription/`.

---

## 3. Destination Routing

### A. Routed (Trigger Word Found)
* **Destination Folder**: `{VAULT_DIR}/transcription/{keyword}/` (symlink-free, `realpath`-verified inside `VAULT_DIR`)
* **Filename**:
  ```
  {YYYY-MM-DD} - {mm-ss} - {keyword} - {sanitized summary}.md
  ```
* `v2v_helper.py` creates the destination folder safely (`0700`) if it does not already exist.

### B. Fallback (No Keyword Dictated)
If the memo starts mid-thought or opens with an unlisted word:
* **Destination Folder**: `{VAULT_DIR}/transcription/unsorted/`
* **Filename**:
  ```
  {YYYY-MM-DD} - {mm-ss} - {sanitized summary}.md
  ```
* List all fallback notes in the run summary so they are easy to review and file manually.

---

## 4. Optional Integration: Dream Notes to Daily Note

When enabled (`SYNC_DREAM_TO_DAILY=true` in `config.env`):
* Memos routed under `dream` are appended to the daily note corresponding to the **day before** the audio recording date.
* **Sequential orchestrator phase only (Step 5):** Parallel workers are **create-only** and MUST NOT edit daily notes. After workers finish, the orchestrator calls `python3 scripts/v2v_helper.py append-dream` sequentially (oldest to newest) to prevent concurrent write races.
* **Path safety & format:** `DAILY_NOTE_PATH_FORMAT` (strftime format, e.g. `daily/%Y/%m/%Y-%m-%d.md`) may contain only `%Y`, `%m`, `%d` specifiers, must be relative with no `..` or symlinks, and must resolve inside `VAULT_DIR`. The transcript is sanitized with the same Markdown/Obsidian rules and written atomically via temp file + replace beneath the `# dream` heading.
