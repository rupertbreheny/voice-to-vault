#!/bin/bash -p
# ==============================================================================
# sync-voice-memos.sh
#
# Copies new recordings out of the Apple Voice Memos container and into the
# transcription intake folder, ready for the voice-to-vault skill to process.
#
# Security model:
# - Fixed PATH and `bash -p` so caller environment variables cannot hijack commands.
# - Self-contained: does NOT call scripts inside any git repo or agent workspace.
# - Strict KEY=VALUE parser for config.env (beside this script, or one level up
#   in a repo checkout): never runs `source` or `eval`, rejects symlinks and
#   group/world-writable config files, accepts only allowlisted sync keys, and
#   expands only leading `~` and `$HOME` / `${HOME}`.
# - Audio-only extension allowlist (m4a, qta, mp3, wav, aac).
# - Rejects symlinks, unsafe filenames, and control chars; checks realpath
#   containment; skips in-progress/unreadable recordings and already-converted
#   .qta files.
# - Writes logs and copied audio through Perl with O_NOFOLLOW / O_EXCL and
#   atomic rename so planted links cannot redirect writes.
#
# This script only ever COPIES. Nothing is deleted from Voice Memos, ever.
# ==============================================================================

set -euo pipefail
umask 077

# Fixed PATH, so nothing planted earlier in the caller's PATH gets run.
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

# Resolve script directory (physical path).
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

# The installed copy keeps config.env beside itself; a repo checkout keeps it
# one level up. Never bypass a symlink sitting beside the script.
CONFIG_FILE="$SCRIPT_DIR/config.env"
if [ ! -e "$CONFIG_FILE" ] && [ ! -L "$CONFIG_FILE" ]; then
    CONFIG_FILE="$SCRIPT_DIR/../config.env"
fi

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

# SECURITY: this script may run with Full Disk Access, while the folders it
# writes to can be changed by any process running as you. A link planted there
# must never redirect a write. So every write goes through the Perl below (Perl
# ships with macOS), never through cp, ">" or ">>", and no temporary file with a
# guessable or reusable name is opened by the shell.

# Append one line to the log, unless the log is a symlink or hard link.
append_log() {
    /usr/bin/perl -MFcntl -e '
        sysopen(my $f, $ARGV[0], O_WRONLY|O_APPEND|O_CREAT|O_NOFOLLOW|O_NONBLOCK, 0600) or exit 0;
        my @s = stat $f;
        exit 0 unless -f _ && $s[3] == 1;
        print {$f} "$ARGV[1]\n";
    ' "$LOG_FILE" "$1" || true
}

# copy_new SOURCE FINAL
# Copies into a brand-new temporary file (O_EXCL: fails if anything, including a
# link, is already there), then renames it into place. rename never follows a
# link. Contents only, so no extended attributes are carried over.
# Exit: 0 copied, 3 destination exists, 4 source changed during copy, else error.
copy_new() {
    /usr/bin/perl -MFcntl -e '
        my ($src, $dst) = @ARGV;
        exit 3 if -e $dst || -l $dst;
        sysopen(my $in, $src, O_RDONLY|O_NOFOLLOW) or die "open source: $!\n";
        my $size = -s $in;
        (my $dir = $dst) =~ s{/[^/]*$}{};
        my $tmp = sprintf "%s/.v2v-partial.%d.%06d", $dir, $$, int rand 1e6;
        sysopen(my $out, $tmp, O_WRONLY|O_CREAT|O_EXCL, 0600) or die "create: $!\n";
        my ($buf, $total, $n) = ("", 0);
        while ($n = sysread($in, $buf, 1 << 20)) {
            my $off = 0;
            while ($off < $n) {
                my $w = syswrite($out, $buf, $n - $off, $off);
                unless (defined $w) { unlink $tmp; die "write: $!\n" }
                $off += $w;
            }
            $total += $n;
        }
        unless (defined $n && close $out) { unlink $tmp; die "copy failed: $!\n" }
        if ($total != $size || -s $in != $size) { unlink $tmp; exit 4 }
        if (-e $dst || -l $dst) { unlink $tmp; exit 3 }
        unless (rename $tmp, $dst) { unlink $tmp; die "rename: $!\n" }
    ' "$1" "$2"
}

load_config "$CONFIG_FILE"

case "$DEST_DIR" in
    /*) ;;
    *) printf 'Error: AUDIO_INGESTION_DIR must be an absolute path: %s\n' "$DEST_DIR" >&2; exit 1 ;;
esac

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
    append_log "$msg"
}

log "Sync triggered"

# Validate SOURCE_DIR and DEST_DIR
SOURCE_DIR="$(resolve_safe_dir "$SOURCE_DIR" "VOICE_MEMOS_DIR")"
if [ ! -d "$SOURCE_DIR" ]; then
    log "Error: Voice Memos source directory not found or inaccessible: $SOURCE_DIR"
    log "Ensure Full Disk Access has been granted to the root-owned Automator wrapper."
    log "See scripts/setup-permissions.md for setup instructions."
    exit 1
fi

if [ -L "${DEST_DIR%/}" ]; then
    log "Error: intake folder is a link, refusing to write through it: $DEST_DIR"
    exit 1
fi
mkdir -p -- "$DEST_DIR"
DEST_DIR="$(resolve_safe_dir "$DEST_DIR" "AUDIO_INGESTION_DIR")"
if [ -L "$DEST_DIR/processed" ]; then
    log "Error: processed/ directory inside AUDIO_INGESTION_DIR must not be a symlink"
    exit 1
fi
mkdir -p -- "$DEST_DIR/processed"

# Validate SYNC_EXTENSIONS strictly: valid format AND audio-only allowlist.
# With Full Disk Access, any other extension would let this script copy private databases.
IFS=',' read -r -a RAW_EXT_ARRAY <<< "$SYNC_EXTENSIONS"
SYNC_EXT_ARRAY=()
for raw_ext in "${RAW_EXT_ARRAY[@]}"; do
    ext="$(printf '%s' "$raw_ext" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
    ext="${ext#.}"
    [ -n "$ext" ] || continue
    if [[ ! "$ext" =~ ^[a-z0-9]{1,10}$ ]]; then
        log "Error: invalid extension in SYNC_EXTENSIONS: $ext"
        continue
    fi
    case "$ext" in
        m4a|qta|mp3|wav|aac) SYNC_EXT_ARRAY+=("$ext") ;;
        *) log "Error: refusing non-audio extension in SYNC_EXTENSIONS: $ext" ;;
    esac
done
if [ "${#SYNC_EXT_ARRAY[@]}" -eq 0 ]; then
    log "Error: SYNC_EXTENSIONS must contain at least one allowed audio extension"
    exit 1
fi

# Every filename (and symlink name) already in the intake tree (including
# processed/ and errors/), held in memory rather than in a temporary file.
existing_index="$(find -P "$DEST_DIR" \( -type f -o -type l \) ! -name '.*' -print 2>/dev/null | sed 's|.*/||' || true)"

# Exact, case-insensitive, whole-line match. Not `grep -q`: with pipefail an
# early exit would read as "not found".
indexed() {
    printf '%s\n' "$existing_index" | grep -Fxi -e "$1" >/dev/null
}

copied_count=0
duplicate_count=0
placeholder_count=0
ignored_count=0
future_count=0
skipped_symlink_count=0
busy_count=0
refused_count=0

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

        # Names end up in notes and agent commands. Voice Memos never uses
        # these characters, so anything containing them is not copied.
        case "$filename" in
            *[\$\`\"\\\<\>\|\;\&]*|*[[:cntrl:]]*|-*)
                log "Skipped, unsafe characters in filename: $filename"
                refused_count=$((refused_count + 1))
                continue ;;
        esac

        # Skip if this name is already here, or if it is a .qta that intake has
        # already converted to .m4a.
        is_dup=0
        if indexed "$filename"; then is_dup=1; fi
        case "$filename" in
            *.[qQ][tT][aA]) if indexed "${filename%.*}.m4a"; then is_dup=1; fi ;;
        esac
        if [ "$is_dup" -eq 1 ]; then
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

        # A file written in the last minute may still be recording or
        # downloading. Leave it for the next run.
        if [ -n "$(find "$file" -mmin -1 2>/dev/null)" ]; then
            log "Still being written, will copy next run: $filename"
            busy_count=$((busy_count + 1))
            continue
        fi

        # An old timestamp does not prove a download finished. Where afinfo
        # exists (macOS), require the audio to be readable.
        if [ -x /usr/bin/afinfo ] && ! /usr/bin/afinfo "$file" >/dev/null 2>&1; then
            log "Unreadable or incomplete audio, will retry next run: $filename"
            busy_count=$((busy_count + 1))
            continue
        fi

        status=0
        copy_new "$file" "$DEST_DIR/$filename" || status=$?
        case "$status" in
            0) log "Copied: $filename" ;;
            3) log "Not copied, destination already exists: $filename"
               duplicate_count=$((duplicate_count + 1)); continue ;;
            4) log "Changed while copying, will retry next run: $filename"
               busy_count=$((busy_count + 1)); continue ;;
            *) log "Error: copy failed: $filename"; continue ;;
        esac
        existing_index="$existing_index
$filename"
        # Deliberately not ((copied_count++)): post-increment returns the old
        # value, so the first increment exits non-zero and aborts the whole run
        # under `set -e` on bash 4+ (Homebrew bash, most Linux distros).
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

log "Sync finished - copied $copied_count, already present $duplicate_count, not downloaded $placeholder_count, symlinks skipped $skipped_symlink_count, non-audio entries ignored $ignored_count, still being written $busy_count, refused $refused_count"

if [ "$future_count" -gt 0 ]; then
    log "Warning: $future_count copied recording(s) carry a future date in their filename."
    log "The skill will correct these at intake and flag them in its run report."
fi

if [ "$placeholder_count" -gt 0 ]; then
    log "Warning: $placeholder_count recording(s) are in iCloud but not on this Mac."
    log "Open them in Voice Memos to download, then re-run to capture them."
fi
