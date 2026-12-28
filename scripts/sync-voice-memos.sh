#!/usr/bin/env bash
# ==============================================================================
# sync-voice-memos.sh
#
# Copies new recordings out of the Apple Voice Memos container and into the
# transcription intake folder, ready for the voice-to-vault skill to process.
#
# Voice Memos does not only write .m4a. Depending on the recording format your
# device is set to, it also writes QuickTime audio (.qta) — commonly seen with
# stereo / spatial capture. Both are copied by default. The skill converts .qta
# to .m4a during intake.
#
# This script only ever COPIES. Nothing is deleted from Voice Memos, ever.
# ==============================================================================

set -euo pipefail

# Fixed PATH, so nothing planted earlier in the caller's PATH gets run.
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The installed copy keeps config.env beside itself; a repo checkout keeps it
# one level up.
CONFIG_FILE="$SCRIPT_DIR/config.env"
[ -f "$CONFIG_FILE" ] || CONFIG_FILE="$SCRIPT_DIR/../config.env"

# Read one KEY="value" from config.env. The file is parsed, never sourced: it
# must not be able to run code. Only a leading $HOME, ${HOME} or ~ is expanded.
config_value() {
    local v
    [ -f "$CONFIG_FILE" ] || return 0
    v="$(sed -n "s/^[[:space:]]*$1=//p" "$CONFIG_FILE" | tail -n 1 | tr -d '\r')"
    case "$v" in
        \"*) v="${v#\"}"; v="${v%%\"*}" ;;
        \'*) v="${v#\'}"; v="${v%%\'*}" ;;
        *)   v="${v%%[[:space:]]#*}" ;;
    esac
    case "$v" in
        '$HOME'*)   v="$HOME${v#\$HOME}" ;;
        '${HOME}'*) v="$HOME${v#\$\{HOME\}}" ;;
        '~'/*)      v="$HOME${v#\~}" ;;
    esac
    printf '%s' "$v"
}

cfg_source="$(config_value VOICE_MEMOS_DIR)"
cfg_dest="$(config_value AUDIO_INGESTION_DIR)"
cfg_ext="$(config_value SYNC_EXTENSIONS)"

SOURCE_DIR="${VOICE_MEMOS_DIR:-${cfg_source:-$HOME/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings}}"
DEST_DIR="${AUDIO_INGESTION_DIR:-${cfg_dest:-$HOME/Documents/Audio/transcription}}"
LOG_FILE="${LOG_FILE:-$HOME/Library/Logs/voice-memo-sync.log}"
SYNC_EXTENSIONS="${SYNC_EXTENSIONS:-${cfg_ext:-m4a,qta}}"

case "$DEST_DIR" in
    /*) ;;
    *) echo "Error: AUDIO_INGESTION_DIR must be an absolute path: $DEST_DIR" >&2; exit 1 ;;
esac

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

log() {
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $1"
    echo "$msg"
    append_log "$msg"
}

mkdir -p "$(dirname "$LOG_FILE")"
log "Sync triggered"

if [ -L "$DEST_DIR" ]; then
    log "Error: intake folder is a link, refusing to write through it: $DEST_DIR"
    exit 1
fi
mkdir -p "$DEST_DIR"

if [ ! -d "$SOURCE_DIR" ]; then
    log "Error: Voice Memos source directory not found or inaccessible: $SOURCE_DIR"
    log "Ensure Full Disk Access has been granted to your terminal / runner."
    log "See scripts/setup-permissions.md for the Automator wrapper approach."
    exit 1
fi

# Every filename already in the intake tree (including processed/ and errors/),
# held in memory rather than in a temporary file.
existing_index="$(find "$DEST_DIR" -type f ! -name '.*' -print 2>/dev/null | sed 's|.*/||')"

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
busy_count=0
refused_count=0

# Today, as YYYYMMDD, for the future-date sanity check below. Voice Memos
# filenames lead with the same compact form, so a plain integer compare works.
today_compact="$(date '+%Y%m%d')"

# nullglob: an unmatched pattern expands to nothing rather than to itself.
# nocaseglob: tolerate .M4A / .QTA from non-Apple recorders and manual drops.
shopt -s nullglob nocaseglob

# Split the configured extension list on commas.
IFS=',' read -r -a SYNC_EXT_ARRAY <<< "$SYNC_EXTENSIONS"

for raw_ext in "${SYNC_EXT_ARRAY[@]}"; do
    # Trim whitespace and any leading dot, so "m4a", " m4a" and ".m4a" all work.
    ext="$(echo "$raw_ext" | tr -d '[:space:]')"
    ext="${ext#.}"
    [ -n "$ext" ] || continue

    # Audio only, whatever the config says: with Full Disk Access, any other
    # extension would let this script copy private databases.
    case "$(echo "$ext" | tr '[:upper:]' '[:lower:]')" in
        m4a|qta|mp3|wav|aac) ;;
        *) log "Error: refusing non-audio extension in SYNC_EXTENSIONS: $ext"; continue ;;
    esac

    for file in "$SOURCE_DIR"/*."$ext"; do
        [ -f "$file" ] && [ ! -L "$file" ] || continue

        filename="$(basename "$file")"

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

        # Sanity-check the date Apple stamped into the filename. A recording
        # cannot have been made in the future, so a future date means the name
        # is wrong — most often the classic week-year bug, where a formatter
        # used YYYY (ISO week-year) instead of yyyy (calendar year) and rolled
        # late-December recordings into the following year.
        #
        # The file is still copied; the skill corrects the date at intake. This
        # is an early warning so a bad batch is visible before transcription.
        file_date="$(echo "$filename" | sed -n 's/^\([0-9]\{8\}\).*/\1/p')"
        if [ -n "$file_date" ] && [ "$file_date" -gt "$today_compact" ]; then
            log "Warning: future-dated filename, will be corrected at intake: $filename"
            future_count=$((future_count + 1))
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
            3) log "Not copied, destination already exists: $filename"; continue ;;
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

# Recordings that iCloud has offloaded are not on disk — macOS leaves a hidden
# placeholder in their place. Copying one would yield a stub, not audio, so they
# are reported rather than copied. Open the recording in Voice Memos to download
# it, then re-run this script.
for stub in "$SOURCE_DIR"/.*.icloud; do
    [ -f "$stub" ] || continue
    placeholder_count=$((placeholder_count + 1))
    log "Not downloaded (iCloud placeholder), skipped: $(basename "$stub")"
done

# Anything else in the container — CloudRecordings.db and its -wal/-shm files,
# waveform caches, plists — is metadata, not audio, and is correctly left alone.
# It is counted so an unexpected new format cannot go unnoticed.
for entry in "$SOURCE_DIR"/*; do
    [ -f "$entry" ] || continue
    entry_ext="${entry##*.}"
    matched=0
    for raw_ext in "${SYNC_EXT_ARRAY[@]}"; do
        ext="$(echo "$raw_ext" | tr -d '[:space:]')"
        ext="${ext#.}"
        [ -n "$ext" ] || continue
        # Case-insensitive compare, for parity with nocaseglob above.
        if [ "$(echo "$entry_ext" | tr '[:upper:]' '[:lower:]')" = "$(echo "$ext" | tr '[:upper:]' '[:lower:]')" ]; then
            matched=1
            break
        fi
    done
    [ "$matched" -eq 0 ] && ignored_count=$((ignored_count + 1))
done

shopt -u nullglob nocaseglob

log "Sync finished — copied $copied_count, already present $duplicate_count, not downloaded $placeholder_count, non-audio entries ignored $ignored_count, still being written $busy_count, refused $refused_count"

if [ "$future_count" -gt 0 ]; then
    log "Warning: $future_count copied recording(s) carry a future date in their filename."
    log "The skill will correct these at intake and flag them in its run report."
fi

if [ "$placeholder_count" -gt 0 ]; then
    log "Warning: $placeholder_count recording(s) are in iCloud but not on this Mac."
    log "Open them in Voice Memos to download, then re-run to capture them."
fi
