#!/usr/bin/env bash
# ==============================================================================
# sync-voice-memos.sh
#
# Copies new recordings out of the Apple Voice Memos container and into the
# transcription intake folder, ready for the voice-to-vault skill to process.
#
# Security model:
# - Self-contained: does NOT call scripts inside any git repo or agent workspace.
# - Strict KEY=VALUE parser for config.env (located beside this script):
#   never runs `source` or `eval`, rejects symlinks and group/world-writable
#   config files, accepts only allowlisted keys, and expands only leading `~`
#   and `$HOME` / `${HOME}`.
# - Rejects symlinks, validates SYNC_EXTENSIONS strictly, uses `--` on POSIX
#   utilities, checks realpath containment, and copies atomically via temp file
#   without clobbering existing destinations.
#
# This script only ever COPIES. Nothing is deleted from Voice Memos, ever.
# ==============================================================================

set -euo pipefail
umask 077

# Resolve script directory (physical path)
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
CONFIG_FILE="$SCRIPT_DIR/config.env"

# Defaults
SOURCE_DIR="$HOME/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings"
DEST_DIR="$HOME/Documents/Audio/transcription"
LOG_FILE="$HOME/Library/Logs/voice-memo-sync.log"
SYNC_EXTENSIONS="m4a,qta"

# Check if a path is an existing regular non-symlink file and not group/world-writable.
is_safe_config_file() {
    local cfg="$1"
    [ -e "$cfg" ] || return 1
    [ ! -L "$cfg" ] || return 1
    [ -f "$cfg" ] || return 1
    local perm=""
    if stat -f '%Lp' "$cfg" >/dev/null 2>&1; then
        perm="$(stat -f '%Lp' "$cfg")"
    else
        perm="$(stat -c '%a' "$cfg")"
    fi
    # Reject group-writable (2,3,6,7) or world-writable (2,3,6,7)
    local group_digit="${perm: -2:1}"
    local other_digit="${perm: -1:1}"
    case "$group_digit" in 2|3|6|7) return 1 ;; esac
    case "$other_digit" in 2|3|6|7) return 1 ;; esac
    return 0
}

# Strip optional matching single/double quotes around a config value.
strip_quotes() {
    local v="$1"
    # Trim leading/trailing horizontal whitespace
    v="${v#"${v%%[![:space:]]*}"}"
    v="${v%"${v##*[![:space:]]}"}"
    if [[ "$v" == \"*\" ]] && [ "${#v}" -ge 2 ]; then
        printf '%s' "${v:1:${#v}-2}"
    elif [[ "$v" == \'*\' ]] && [ "${#v}" -ge 2 ]; then
        printf '%s' "${v:1:${#v}-2}"
    else
        printf '%s' "$v"
    fi
}

# Safely expand only leading ~ and $HOME / ${HOME}; reject shell metacharacters.
expand_safe_value() {
    local key="$1"
    local raw="$2"
    local val
    val="$(strip_quotes "$raw")"

    # Reject command substitution, backticks, separators, redirections, CR/LF
    case "$val" in
        *'$('*|*'`'*|*';'*|*'|'*|*'&'*|*'<'*|*'>'*|*$'\r'*|*$'\n'*)
            printf 'Error: disallowed shell metacharacter in config key %s\n' "$key" >&2
            exit 1
            ;;
    esac

    # Expand only $HOME and ${HOME}
    val="${val//\$\{HOME\}/$HOME}"
    val="${val//\$HOME/$HOME}"

    # Reject any remaining $ variable reference
    case "$val" in
        *'$'*)
            printf 'Error: disallowed variable expansion in config key %s\n' "$key" >&2
            exit 1
            ;;
    esac

    # Expand leading ~ or ~/
    if [ "$val" = "~" ]; then
        val="$HOME"
    elif [[ "$val" == "~/"* ]]; then
        val="$HOME/${val#\~/}"
    fi

    printf '%s' "$val"
}

# Strict KEY=VALUE config parser (only the 4 keys needed for syncing).
load_config() {
    local cfg="$1"
    if [ ! -e "$cfg" ] && [ ! -L "$cfg" ]; then
        return 0
    fi
    if ! is_safe_config_file "$cfg"; then
        printf 'Error: config.env must be a regular, non-symlink, non-group/world-writable file: %s\n' "$cfg" >&2
        exit 1
    fi

    local lineno=0
    local raw_line line key raw_val val
    while IFS= read -r raw_line || [ -n "$raw_line" ]; do
        lineno=$((lineno + 1))
        # Strip trailing CR if present
        line="${raw_line%$'\r'}"
        # Trim leading whitespace
        line="${line#"${line%%[![:space:]]*}"}"
        # Skip blank lines and comments
        [ -n "$line" ] || continue
        [[ "$line" == \#* ]] && continue

        if [[ ! "$line" =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]]; then
            printf 'Error: invalid config syntax at line %d\n' "$lineno" >&2
            exit 1
        fi
        key="${BASH_REMATCH[1]}"
        raw_val="${BASH_REMATCH[2]}"

        case "$key" in
            VOICE_MEMOS_DIR)
                val="$(expand_safe_value "$key" "$raw_val")"
                SOURCE_DIR="$val"
                ;;
            AUDIO_INGESTION_DIR)
                val="$(expand_safe_value "$key" "$raw_val")"
                DEST_DIR="$val"
                ;;
            LOG_FILE)
                val="$(expand_safe_value "$key" "$raw_val")"
                LOG_FILE="$val"
                ;;
            SYNC_EXTENSIONS)
                val="$(expand_safe_value "$key" "$raw_val")"
                SYNC_EXTENSIONS="$val"
                ;;
            *)
                # Ignore unrelated keys used only by the transcription skill
                ;;
        esac
    done < "$cfg"
}

# Strip control characters and newlines before writing untrusted strings to logs.
sanitize_for_log() {
    printf '%s' "$1" | tr '\r\n\t' '   ' | LC_ALL=C tr -cd '[:print:]'
}

# Resolve a directory's physical path while rejecting symlink leaves.
resolve_safe_dir() {
    local p="$1"
    local label="$2"
    if [ -z "$p" ] || [[ "$p" != /* ]]; then
        printf 'Error: %s must be an absolute path\n' "$label" >&2
        exit 1
    fi
    local trimmed="${p%/}"
    [ -n "$trimmed" ] || trimmed="/"
    if [ -L "$trimmed" ]; then
        printf 'Error: %s must not be a symlink: %s\n' "$label" "$trimmed" >&2
        exit 1
    fi
    if [ -e "$trimmed" ] && [ ! -d "$trimmed" ]; then
        printf 'Error: %s is not a directory: %s\n' "$label" "$trimmed" >&2
        exit 1
    fi
    if [ -d "$trimmed" ]; then
        (cd -- "$trimmed" && pwd -P)
    else
        printf '%s' "$trimmed"
    fi
}

load_config "$CONFIG_FILE"

# Validate LOG_FILE strictly: absolute, non-symlink, inside $HOME/Library/Logs.
LOG_ROOT="$HOME/Library/Logs"
if [ -L "$LOG_ROOT" ]; then
    printf 'Error: log root must not be a symlink: %s\n' "$LOG_ROOT" >&2
    exit 1
fi
mkdir -p -- "$LOG_ROOT"
LOG_ROOT_REAL="$(cd -- "$LOG_ROOT" && pwd -P)"
if [ -z "$LOG_FILE" ] || [[ "$LOG_FILE" != /* ]] || [[ "$LOG_FILE" == *"/../"* ]] || [[ "$LOG_FILE" == */.. ]]; then
    printf 'Error: invalid LOG_FILE path\n' >&2
    exit 1
fi
if [ -L "$LOG_FILE" ]; then
    printf 'Error: LOG_FILE must not be a symlink: %s\n' "$LOG_FILE" >&2
    exit 1
fi
LOG_PARENT="$(dirname -- "$LOG_FILE")"
if [ -L "$LOG_PARENT" ]; then
    printf 'Error: LOG_FILE parent directory must not be a symlink: %s\n' "$LOG_PARENT" >&2
    exit 1
fi
mkdir -p -- "$LOG_PARENT"
LOG_PARENT_REAL="$(cd -- "$LOG_PARENT" && pwd -P)"
case "$LOG_PARENT_REAL/" in
    "$LOG_ROOT_REAL/"*) ;;
    *)
        printf 'Error: LOG_FILE must reside inside %s\n' "$LOG_ROOT_REAL" >&2
        exit 1
        ;;
esac
LOG_FILE="$LOG_PARENT_REAL/$(basename -- "$LOG_FILE")"
if [ -L "$LOG_FILE" ]; then
    printf 'Error: LOG_FILE must not be a symlink\n' >&2
    exit 1
fi

log() {
    local clean
    clean="$(sanitize_for_log "$1")"
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $clean"
    printf '%s\n' "$msg"
    printf '%s\n' "$msg" >> "$LOG_FILE"
}

log "Sync triggered"

# Validate SOURCE_DIR and DEST_DIR
SOURCE_DIR="$(resolve_safe_dir "$SOURCE_DIR" "VOICE_MEMOS_DIR")"
if [ ! -d "$SOURCE_DIR" ]; then
    log "Error: Voice Memos source directory not found or inaccessible: $SOURCE_DIR"
    log "Ensure Full Disk Access has been granted to the isolated Automator wrapper."
    log "See scripts/setup-permissions.md for the isolated FDA wrapper approach."
    exit 1
fi

if [ -L "${DEST_DIR%/}" ]; then
    log "Error: AUDIO_INGESTION_DIR must not be a symlink"
    exit 1
fi
mkdir -p -- "$DEST_DIR"
DEST_DIR="$(resolve_safe_dir "$DEST_DIR" "AUDIO_INGESTION_DIR")"
if [ -L "$DEST_DIR/processed" ]; then
    log "Error: processed/ directory inside AUDIO_INGESTION_DIR must not be a symlink"
    exit 1
fi
mkdir -p -- "$DEST_DIR/processed"

# Validate SYNC_EXTENSIONS against strict allowlist ^[a-z0-9]{1,10}$.
IFS=',' read -r -a RAW_EXT_ARRAY <<< "$SYNC_EXTENSIONS"
SYNC_EXT_ARRAY=()
for raw_ext in "${RAW_EXT_ARRAY[@]}"; do
    ext="$(printf '%s' "$raw_ext" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
    ext="${ext#.}"
    [ -n "$ext" ] || continue
    if [[ ! "$ext" =~ ^[a-z0-9]{1,10}$ ]]; then
        log "Error: invalid extension in SYNC_EXTENSIONS: $ext"
        exit 1
    fi
    SYNC_EXT_ARRAY+=("$ext")
done
if [ "${#SYNC_EXT_ARRAY[@]}" -eq 0 ]; then
    log "Error: SYNC_EXTENSIONS must contain at least one valid extension"
    exit 1
fi

# Probe macOS `cp -X` support using an exclusive temp file (no predictable path).
CP_OPTS=()
xattr_probe="$(mktemp "$DEST_DIR/.cp-xattr-probe.XXXXXX")"
if cp -X -- /dev/null "$xattr_probe" 2>/dev/null; then
    CP_OPTS=(-X)
fi
rm -f -- "$xattr_probe"

# Build a NUL-delimited basename index of every regular file AND symlink already
# in DEST_DIR (including processed/ and errors/) so a pre-existing symlink cannot
# bypass dedup and get followed by `cp`.
existing_index="$(mktemp -t v2v-index.XXXXXX)"
tmp_copy=""
cleanup() {
    rm -f -- "$existing_index"
    if [ -n "$tmp_copy" ]; then
        rm -f -- "$tmp_copy"
    fi
}
trap cleanup EXIT

while IFS= read -r -d '' found_path; do
    printf '%s\0' "$(basename -- "$found_path")" >> "$existing_index"
done < <(find -P "$DEST_DIR" \( -type f -o -type l \) -print0 2>/dev/null)

index_contains() {
    local needle="$1"
    local entry
    while IFS= read -r -d '' entry; do
        if [ "$entry" = "$needle" ]; then
            return 0
        fi
    done < "$existing_index"
    return 1
}

copied_count=0
duplicate_count=0
placeholder_count=0
ignored_count=0
future_count=0
skipped_symlink_count=0

today_compact="$(date '+%Y%m%d')"

shopt -s nullglob nocaseglob

for ext in "${SYNC_EXT_ARRAY[@]}"; do
    for file in "$SOURCE_DIR"/*."$ext"; do
        # Reject symlinks and non-regular files
        if [ -L "$file" ]; then
            skipped_symlink_count=$((skipped_symlink_count + 1))
            log "Skipped symlink in source directory: $(basename -- "$file")"
            continue
        fi
        [ -f "$file" ] || continue

        # Verify source resolves directly inside SOURCE_DIR
        file_parent_real="$(cd -- "$(dirname -- "$file")" && pwd -P)"
        if [ "$file_parent_real" != "$SOURCE_DIR" ]; then
            log "Skipped file outside source directory: $(basename -- "$file")"
            continue
        fi

        filename="$(basename -- "$file")"

        if index_contains "$filename"; then
            duplicate_count=$((duplicate_count + 1))
            continue
        fi

        if [ -e "$DEST_DIR/$filename" ] || [ -L "$DEST_DIR/$filename" ]; then
            duplicate_count=$((duplicate_count + 1))
            continue
        fi

        # Sanity-check leading YYYYMMDD date for future-date warning.
        if [[ "$filename" =~ ^([0-9]{8}) ]]; then
            file_date="${BASH_REMATCH[1]}"
            if [ "$file_date" -gt "$today_compact" ]; then
                log "Warning: future-dated filename, will be corrected at intake: $filename"
                future_count=$((future_count + 1))
            fi
        fi

        # Copy to exclusive temp file inside DEST_DIR, then move without clobbering.
        tmp_copy="$(mktemp "$DEST_DIR/.v2v-copy.XXXXXX")"
        if [ "${#CP_OPTS[@]}" -gt 0 ]; then
            cp "${CP_OPTS[@]}" -- "$file" "$tmp_copy"
        else
            cp -- "$file" "$tmp_copy"
        fi
        chmod 600 "$tmp_copy"

        if [ -e "$DEST_DIR/$filename" ] || [ -L "$DEST_DIR/$filename" ]; then
            rm -f -- "$tmp_copy"
            tmp_copy=""
            duplicate_count=$((duplicate_count + 1))
            continue
        fi
        mv -n -- "$tmp_copy" "$DEST_DIR/$filename"
        if [ -e "$tmp_copy" ]; then
            rm -f -- "$tmp_copy"
            tmp_copy=""
            duplicate_count=$((duplicate_count + 1))
            continue
        fi
        tmp_copy=""

        log "Copied: $filename"
        printf '%s\0' "$filename" >> "$existing_index"
        copied_count=$((copied_count + 1))
    done
done

# Report iCloud-offloaded placeholders without copying them.
for stub in "$SOURCE_DIR"/.*.icloud; do
    [ -L "$stub" ] && continue
    [ -f "$stub" ] || continue
    placeholder_count=$((placeholder_count + 1))
    log "Not downloaded (iCloud placeholder), skipped: $(basename -- "$stub")"
done

# Count non-matching regular files.
for entry in "$SOURCE_DIR"/*; do
    [ -L "$entry" ] && continue
    [ -f "$entry" ] || continue
    entry_name="$(basename -- "$entry")"
    matched=0
    if [[ "$entry_name" == *.* ]]; then
        entry_ext="$(printf '%s' "${entry_name##*.}" | tr '[:upper:]' '[:lower:]')"
        for ext in "${SYNC_EXT_ARRAY[@]}"; do
            if [ "$entry_ext" = "$ext" ]; then
                matched=1
                break
            fi
        done
    fi
    [ "$matched" -eq 0 ] && ignored_count=$((ignored_count + 1))
done

shopt -u nullglob nocaseglob

log "Sync finished — copied $copied_count, already present $duplicate_count, not downloaded $placeholder_count, symlinks skipped $skipped_symlink_count, non-audio entries ignored $ignored_count"

if [ "$future_count" -gt 0 ]; then
    log "Warning: $future_count copied recording(s) carry a future date in their filename."
    log "The skill will correct these at intake and flag them in its run report."
fi

if [ "$placeholder_count" -gt 0 ]; then
    log "Warning: $placeholder_count recording(s) are in iCloud but not on this Mac."
    log "Open them in Voice Memos to download, then re-run to capture them."
fi
