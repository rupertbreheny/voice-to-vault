#!/usr/bin/env python3
"""Deterministic security helper for voice-to-vault.

Centralizes:
- Strict KEY=VALUE config parsing (no shell source/eval, allowlisted keys only)
- Symlink rejection and realpath containment checks
- Strict filename, keyword, tag, date, duration, and extension allowlists
- Safe audio probing (afinfo) and .qta -> .m4a conversion (afconvert)
- Safe YAML frontmatter serialization and Markdown/Obsidian sanitization
- Percent-encoded, HTML-attribute-escaped file:// audio URIs (optional)
- Atomic O_CREAT|O_EXCL note creation, sequential dream appends, safe archival

Compatible with Python 3.9+ standard library only. No network, no shell=True.
"""

import argparse
import datetime
import errno
import html
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import urllib.parse
from typing import Any, Dict, List, Optional, Set, Tuple

AFINFO_BIN = "/usr/bin/afinfo"
AFCONVERT_BIN = "/usr/bin/afconvert"

ACCEPTED_AUDIO_EXTS = {"m4a", "mp3", "wav", "aac", "qta"}
ALLOWED_DATE_SOURCES = {"corrected-week-year", "file-creation", "run-date"}
ALLOWED_CONFIG_KEYS = {
    "VAULT_DIR",
    "AUDIO_INGESTION_DIR",
    "AUDIO_PROCESSED_DIR",
    "VOICE_MEMOS_DIR",
    "SYNC_EXTENSIONS",
    "TRIGGER_WORDS",
    "SYNC_DREAM_TO_DAILY",
    "DAILY_NOTE_PATH_FORMAT",
    "BATCH_LIMIT",
    "EMBED_AUDIO_PLAYER",
    "LOG_FILE",
}
RESERVED_KEYWORDS = {"processed", "errors", "unsorted", ".", ".."}

RE_EXT = re.compile(r"^[a-z0-9]{1,10}$")
RE_KEYWORD = re.compile(r"^[a-z0-9][a-z0-9_-]{0,31}$")
RE_TAG = re.compile(r"^[a-z0-9][a-z0-9/_-]{0,49}$")
RE_CONFIG_LINE = re.compile(r"^([A-Z][A-Z0-9_]*)=(.*)$")
RE_DATE_ISO = re.compile(r"^(\d{4})-(\d{2})-(\d{2})$")
RE_DATE_LEADING = re.compile(r"^(\d{4})(\d{2})(\d{2})(?:\D|$)")
RE_DATE_EMBEDDED = re.compile(r"(?<!\d)(\d{4})[-_](\d{2})[-_](\d{2})(?!\d)")
RE_DURATION_DASH = re.compile(r"^(\d{2,3})-(\d{2})$")
RE_DURATION_DOT = re.compile(r"^(\d{2,3})\.(\d{2})$")
RE_TIMESTAMP_UTC = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")
RE_AFINFO_DURATION = re.compile(r"estimated duration:\s*([0-9]+(?:\.[0-9]+)?)\s*sec", re.I)
RE_SUMMARY_ALLOWED = re.compile(r"[^A-Za-z0-9 _-]+")
RE_MULTI_SPACE = re.compile(r"\s+")
RE_CONTROL_CHARS = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]")
RE_YAML_CONTROL = re.compile(r"[\x00-\x1f\x7f\u2028\u2029]")
RE_DAILY_FORMAT_SPEC = re.compile(r"%.")
RE_SHELL_META = re.compile(r"[`;|&<>]")
RE_BAD_VAR_EXP = re.compile(r"\$(\{[^}]*\}|[A-Za-z_][A-Za-z0-9_]*)")
RE_REF_DEF = re.compile(r"^(\s{0,3})\[([^\]]*)\]:", re.M)
RE_REF_USE = re.compile(r"\[([^\]]+)\]([ \t]*)\[([^\]]*)\]")
RE_INLINE_LINK = re.compile(r"\[([^\]]*)\]\(((?:[^()\n]|\([^()\n]*\))*)\)")
RE_DANGEROUS_SCHEME = re.compile(
    r"(?i)\b(j\s*a\s*v\s*a\s*s\s*c\s*r\s*i\s*p\s*t|"
    r"m\s*a\s*i\s*l\s*t\s*o|"
    r"o\s*b\s*s\s*i\s*d\s*i\s*a\s*n|"
    r"d\s*a\s*t\s*a|"
    r"v\s*b\s*s\s*c\s*r\s*i\s*p\s*t|"
    r"f\s*i\s*l\s*e)\s*:"
)

MAX_SUMMARY_LEN = 60
MAX_TAGS = 20
MAX_TAG_LEN = 50
MAX_TITLE_LEN = 120
MAX_DESC_LEN = 1000
MAX_BATCH_LIMIT = 500
MAX_COLLISION_ATTEMPTS = 999


class V2VError(Exception):
    """Controlled validation or security error."""


def _is_relative_to(child: str, parent: str) -> bool:
    child_norm = os.path.normpath(child)
    parent_norm = os.path.normpath(parent)
    try:
        return os.path.commonpath([child_norm, parent_norm]) == parent_norm
    except ValueError:
        return False


def _reject_symlink_components_below(root_real: str, path: str) -> None:
    """Reject symlinks for any existing path component strictly below root_real."""
    if not _is_relative_to(path, root_real):
        raise V2VError(f"Path escapes root directory: {path}")
    rel = os.path.relpath(path, root_real)
    if rel == ".":
        return
    cur = root_real
    for part in rel.split(os.sep):
        if part in ("", "."):
            continue
        if part == "..":
            raise V2VError(f"Path traversal rejected: {path}")
        cur = os.path.join(cur, part)
        if os.path.islink(cur):
            raise V2VError(f"Symlink component rejected: {cur}")


def ensure_safe_root_dir(raw_path: str, label: str, must_exist: bool = True) -> str:
    """Validate a configured root directory and return its canonical realpath.

    Rejects symlinked root paths (leaf check), relative paths, NUL bytes, and
    non-directory targets. Parent symlinks provided by macOS (e.g. /var -> /private/var)
    are resolved cleanly after verifying the leaf itself is not a symlink.
    """
    if not raw_path or "\x00" in raw_path:
        raise V2VError(f"Invalid {label}: empty or contains NUL")
    expanded = raw_path
    if not os.path.isabs(expanded):
        raise V2VError(f"Invalid {label}: must be an absolute path")
    trimmed = expanded.rstrip(os.sep) or os.sep
    if os.path.islink(trimmed):
        raise V2VError(f"Invalid {label}: symlink root rejected: {trimmed}")
    real = os.path.realpath(trimmed)
    if os.path.exists(trimmed):
        if not os.path.isdir(real):
            raise V2VError(f"Invalid {label}: not a directory: {trimmed}")
    elif must_exist:
        raise V2VError(f"Invalid {label}: directory does not exist: {trimmed}")
    return real


def check_regular_non_symlink(
    path: str,
    root_real: str,
    label: str,
    root_configured: Optional[str] = None,
) -> str:
    """Validate that path is a regular non-symlink file inside root_real.

    Handles macOS system parent aliases (e.g. /var -> /private/var) when
    root_configured is supplied while still rejecting any symlink at or below
    the configured root directory.
    """
    if not path or "\x00" in path:
        raise V2VError(f"Invalid {label}: empty or contains NUL")
    if not os.path.isabs(path):
        raise V2VError(f"Invalid {label}: must be an absolute path")
    norm_path = os.path.normpath(path)
    if os.path.islink(norm_path):
        raise V2VError(f"Symlink rejected for {label}: {norm_path}")
    if _is_relative_to(norm_path, root_real):
        _reject_symlink_components_below(root_real, norm_path)
    elif root_configured and _is_relative_to(norm_path, os.path.normpath(root_configured)):
        _reject_symlink_components_below(os.path.normpath(root_configured), norm_path)
    else:
        raise V2VError(f"{label} escapes root directory: {path}")
    real = os.path.realpath(norm_path)
    if not _is_relative_to(real, root_real) or real == root_real:
        raise V2VError(f"{label} resolved outside root directory: {real}")
    try:
        st = os.lstat(real)
    except OSError as exc:
        raise V2VError(f"Cannot stat {label}: {exc}") from exc
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
        raise V2VError(f"{label} is not a regular file: {real}")
    return real


def safe_mkdir_under(root_real: str, rel_dir: str) -> str:
    """Create relative directory path strictly under root_real without following symlinks."""
    parts = [p for p in rel_dir.split("/") if p]
    cur = root_real
    for part in parts:
        if part in (".", "..") or os.sep in part or "\\" in part or "\x00" in part:
            raise V2VError(f"Unsafe directory segment rejected: {part!r}")
        cur = os.path.join(cur, part)
        if os.path.islink(cur):
            raise V2VError(f"Symlink directory rejected: {cur}")
        if os.path.exists(cur):
            if not os.path.isdir(cur):
                raise V2VError(f"Non-directory exists at path: {cur}")
        else:
            os.mkdir(cur, 0o700)
        cur_real = os.path.realpath(cur)
        if not _is_relative_to(cur_real, root_real):
            raise V2VError(f"Directory escaped root: {cur}")
    return os.path.realpath(cur)


def _strip_matching_quotes(value: str) -> Tuple[str, str]:
    value = value.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in ("'", '"'):
        return value[1:-1], value[0]
    return value, ""


def _expand_config_value(key: str, raw_val: str, known: Dict[str, str]) -> str:
    val, quote = _strip_matching_quotes(raw_val)
    if "\x00" in val or "\n" in val or "\r" in val:
        raise V2VError(f"Control character rejected in config key {key}")
    if quote != "'":
        if "$(" in val or RE_SHELL_META.search(val):
            raise V2VError(f"Shell metacharacter or command substitution rejected in {key}")
        # Expand only allowlisted variables.
        allowed_vars: Dict[str, str] = {"HOME": os.path.expanduser("~")}
        if key == "AUDIO_PROCESSED_DIR" and "AUDIO_INGESTION_DIR" in known:
            allowed_vars["AUDIO_INGESTION_DIR"] = known["AUDIO_INGESTION_DIR"]

        def _replace_var(match: re.Match) -> str:
            token = match.group(1)
            if token.startswith("{") and token.endswith("}"):
                name = token[1:-1]
            else:
                name = token
            if name not in allowed_vars:
                raise V2VError(f"Disallowed variable expansion ${name} in config key {key}")
            return allowed_vars[name]

        val = RE_BAD_VAR_EXP.sub(_replace_var, val)
        if "$" in val:
            raise V2VError(f"Disallowed '$' expression in config key {key}")
        if val == "~":
            val = os.path.expanduser("~")
        elif val.startswith("~/"):
            val = os.path.join(os.path.expanduser("~"), val[2:])
    return val


def load_config(config_path: Optional[str]) -> Dict[str, Any]:
    """Strictly parse config.env using KEY=VALUE rules (no source/eval)."""
    home = os.path.expanduser("~")
    defaults = {
        "VAULT_DIR": os.path.join(home, "Documents/Obsidian/Main"),
        "AUDIO_INGESTION_DIR": os.path.join(home, "Documents/Audio/transcription"),
        "AUDIO_PROCESSED_DIR": "",
        "VOICE_MEMOS_DIR": os.path.join(
            home, "Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings"
        ),
        "SYNC_EXTENSIONS": "m4a,qta",
        "TRIGGER_WORDS": "idea,dream,todo,meeting,journal,note",
        "SYNC_DREAM_TO_DAILY": "false",
        "DAILY_NOTE_PATH_FORMAT": "daily/%Y/%m/%Y-%m-%d.md",
        "BATCH_LIMIT": "20",
        "EMBED_AUDIO_PLAYER": "true",
        "LOG_FILE": os.path.join(home, "Library/Logs/voice-memo-sync.log"),
    }

    parsed: Dict[str, str] = {}
    if config_path is None:
        repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        candidate = os.path.join(repo_root, "config.env")
        if os.path.lexists(candidate):
            config_path = candidate

    if config_path is not None:
        if os.path.islink(config_path):
            raise V2VError(f"Config file must not be a symlink: {config_path}")
        if not os.path.isfile(config_path):
            raise V2VError(f"Config file not found: {config_path}")
        st = os.lstat(config_path)
        if not stat.S_ISREG(st.st_mode):
            raise V2VError(f"Config file must be a regular file: {config_path}")
        if (st.st_mode & (stat.S_IWGRP | stat.S_IWOTH)) != 0:
            raise V2VError(f"Config file must not be group/world-writable: {config_path}")
        with open(config_path, "r", encoding="utf-8") as fh:
            for lineno, raw_line in enumerate(fh, start=1):
                line = raw_line.strip()
                if not line or line.startswith("#"):
                    continue
                match = RE_CONFIG_LINE.match(line)
                if not match:
                    raise V2VError(f"Invalid config syntax at line {lineno}")
                key, raw_val = match.group(1), match.group(2)
                if key not in ALLOWED_CONFIG_KEYS:
                    raise V2VError(f"Unknown config key at line {lineno}: {key}")
                # Track expanded AUDIO_INGESTION_DIR for AUDIO_PROCESSED_DIR.
                known = dict(defaults)
                known.update(parsed)
                parsed[key] = _expand_config_value(key, raw_val, known)

    merged = dict(defaults)
    merged.update(parsed)
    if not merged["AUDIO_PROCESSED_DIR"]:
        merged["AUDIO_PROCESSED_DIR"] = os.path.join(merged["AUDIO_INGESTION_DIR"], "processed")

    # Validate extensions
    raw_exts = [e.strip().lstrip(".").lower() for e in merged["SYNC_EXTENSIONS"].split(",")]
    exts = [e for e in raw_exts if e]
    if not exts:
        raise V2VError("SYNC_EXTENSIONS must contain at least one extension")
    for ext in exts:
        if not RE_EXT.match(ext):
            raise V2VError(f"Invalid extension in SYNC_EXTENSIONS: {ext!r}")

    # Validate trigger words
    raw_words = [w.strip().lower() for w in merged["TRIGGER_WORDS"].split(",")]
    words = [w for w in raw_words if w]
    seen_words: List[str] = []
    for word in words:
        if word in RESERVED_KEYWORDS or not RE_KEYWORD.match(word):
            raise V2VError(f"Invalid trigger word in TRIGGER_WORDS: {word!r}")
        if word not in seen_words:
            seen_words.append(word)

    # Validate booleans
    def _parse_bool(k: str) -> bool:
        v = merged[k].strip().lower()
        if v == "true":
            return True
        if v == "false":
            return False
        raise V2VError(f"{k} must be 'true' or 'false', got {merged[k]!r}")

    sync_dream = _parse_bool("SYNC_DREAM_TO_DAILY")
    embed_audio = _parse_bool("EMBED_AUDIO_PLAYER")

    # Validate batch limit
    try:
        batch_limit = int(merged["BATCH_LIMIT"].strip())
    except ValueError as exc:
        raise V2VError(f"BATCH_LIMIT must be an integer: {merged['BATCH_LIMIT']!r}") from exc
    if batch_limit < 1 or batch_limit > MAX_BATCH_LIMIT:
        raise V2VError(f"BATCH_LIMIT must be between 1 and {MAX_BATCH_LIMIT}")

    # Validate DAILY_NOTE_PATH_FORMAT
    fmt = merged["DAILY_NOTE_PATH_FORMAT"].strip()
    validate_daily_format(fmt)

    return {
        "VAULT_DIR": merged["VAULT_DIR"],
        "AUDIO_INGESTION_DIR": merged["AUDIO_INGESTION_DIR"],
        "AUDIO_PROCESSED_DIR": merged["AUDIO_PROCESSED_DIR"],
        "VOICE_MEMOS_DIR": merged["VOICE_MEMOS_DIR"],
        "SYNC_EXTENSIONS": exts,
        "TRIGGER_WORDS": seen_words,
        "SYNC_DREAM_TO_DAILY": sync_dream,
        "DAILY_NOTE_PATH_FORMAT": fmt,
        "BATCH_LIMIT": batch_limit,
        "EMBED_AUDIO_PLAYER": embed_audio,
        "LOG_FILE": merged["LOG_FILE"],
    }


def validate_daily_format(fmt: str) -> None:
    if not fmt or os.path.isabs(fmt) or "\\" in fmt or "\x00" in fmt:
        raise V2VError(f"DAILY_NOTE_PATH_FORMAT must be a safe relative POSIX path: {fmt!r}")
    if any(part in ("..", "") for part in fmt.split("/")):
        raise V2VError(f"DAILY_NOTE_PATH_FORMAT contains disallowed segment: {fmt!r}")
    for spec in RE_DAILY_FORMAT_SPEC.findall(fmt):
        if spec not in ("%Y", "%m", "%d"):
            raise V2VError(f"Disallowed strftime specifier in DAILY_NOTE_PATH_FORMAT: {spec!r}")
    if not fmt.endswith(".md"):
        raise V2VError("DAILY_NOTE_PATH_FORMAT must end with .md")


def _try_date(year: int, month: int, day: int) -> Optional[datetime.date]:
    try:
        return datetime.date(year, month, day)
    except ValueError:
        return None


def _file_creation_date(path: str) -> Optional[datetime.date]:
    try:
        st = os.lstat(path)
    except OSError:
        return None
    ts = getattr(st, "st_birthtime", None)
    if ts is None or ts <= 0:
        ts = st.st_ctime
    try:
        return datetime.date.fromtimestamp(ts)
    except (OSError, OverflowError, ValueError):
        return None


def parse_recording_date(
    filename: str,
    file_path: str,
    today: Optional[datetime.date] = None,
) -> Dict[str, Optional[str]]:
    """Derive recording date from filename with mandatory future-date guard."""
    today = today or datetime.date.today()
    candidate: Optional[datetime.date] = None
    m = RE_DATE_LEADING.match(filename)
    if m:
        candidate = _try_date(int(m.group(1)), int(m.group(2)), int(m.group(3)))
    if candidate is None:
        m2 = RE_DATE_EMBEDDED.search(filename)
        if m2:
            candidate = _try_date(int(m2.group(1)), int(m2.group(2)), int(m2.group(3)))

    if candidate is not None and candidate <= today:
        return {
            "date": candidate.isoformat(),
            "date_source": None,
            "rejected_date": None,
            "reason": None,
        }

    if candidate is not None and candidate > today:
        rejected = candidate.isoformat()
        if candidate.month == 12 and 25 <= candidate.day <= 31:
            rolled = _try_date(candidate.year - 1, candidate.month, candidate.day)
            if rolled is not None and rolled <= today:
                return {
                    "date": rolled.isoformat(),
                    "date_source": "corrected-week-year",
                    "rejected_date": rejected,
                    "reason": "late-December future date; subtracted one year (week-year bug)",
                }
        created = _file_creation_date(file_path)
        if created is not None and created <= today:
            return {
                "date": created.isoformat(),
                "date_source": "file-creation",
                "rejected_date": rejected,
                "reason": "future date outside late-December rollover window; used file creation date",
            }
        return {
            "date": today.isoformat(),
            "date_source": "run-date",
            "rejected_date": rejected,
            "reason": "future date and unavailable/future creation date; used run date",
        }

    # No usable date in filename
    created = _file_creation_date(file_path)
    if created is not None and created <= today:
        return {
            "date": created.isoformat(),
            "date_source": "file-creation",
            "rejected_date": None,
            "reason": "no date in filename; used file creation date",
        }
    return {
        "date": today.isoformat(),
        "date_source": "run-date",
        "rejected_date": None,
        "reason": "no usable date in filename or metadata; used run date",
    }


def probe_duration_seconds(abs_path: str) -> float:
    """Measure audio duration using afinfo with canonicalized absolute path."""
    if not abs_path.startswith(os.sep):
        raise V2VError("afinfo requires an absolute path")
    if not os.path.isfile(AFINFO_BIN):
        raise V2VError(f"afinfo not found at {AFINFO_BIN}")
    proc = subprocess.run(
        [AFINFO_BIN, abs_path],
        capture_output=True,
        text=True,
        check=False,
        timeout=30,
    )
    if proc.returncode != 0:
        raise V2VError(f"afinfo failed (exit {proc.returncode}): {proc.stderr.strip()}")
    match = RE_AFINFO_DURATION.search(proc.stdout)
    if not match:
        raise V2VError("Could not parse estimated duration from afinfo output")
    return float(match.group(1))


def format_duration(seconds: float) -> Tuple[str, str]:
    total = max(0, int(round(seconds)))
    mins, secs = divmod(total, 60)
    return f"{mins:02d}-{secs:02d}", f"{mins:02d}.{secs:02d}"


def sanitize_filename_summary(summary: str) -> str:
    """Enforce a strict allowlist for the summary segment of a note filename."""
    cleaned = RE_YAML_CONTROL.sub(" ", summary or "")
    cleaned = cleaned.replace("/", " ").replace("\\", " ").replace("..", " ")
    cleaned = RE_SUMMARY_ALLOWED.sub("", cleaned)
    cleaned = RE_MULTI_SPACE.sub(" ", cleaned).strip(" .-_")
    if not cleaned:
        cleaned = "voice memo"
    if len(cleaned) > MAX_SUMMARY_LEN:
        cleaned = cleaned[:MAX_SUMMARY_LEN].rstrip(" .-_")
    if not cleaned or cleaned in (".", ".."):
        cleaned = "voice memo"
    return cleaned


def validate_keyword(raw_keyword: Optional[str], allowed_words: List[str]) -> str:
    if raw_keyword is None:
        return "unsorted"
    kw = raw_keyword.strip().lower()
    if not kw or kw == "unsorted":
        return "unsorted"
    if kw in RESERVED_KEYWORDS or not RE_KEYWORD.match(kw):
        return "unsorted"
    if kw not in allowed_words:
        return "unsorted"
    return kw


def validate_tags(raw_tags: Any) -> List[str]:
    if raw_tags is None:
        return []
    if not isinstance(raw_tags, list):
        raise V2VError("tags must be a list of strings")
    result: List[str] = []
    for item in raw_tags:
        if not isinstance(item, str):
            raise V2VError("Each tag must be a string")
        tag = item.strip().lower()
        if len(tag) > MAX_TAG_LEN or not RE_TAG.match(tag) or ".." in tag:
            raise V2VError(f"Invalid tag rejected by allowlist: {item!r}")
        if tag not in result:
            result.append(tag)
        if len(result) > MAX_TAGS:
            raise V2VError(f"Too many tags (max {MAX_TAGS})")
    return result


def yaml_double_quote(value: str) -> str:
    """Safely serialize a scalar string as a single-line YAML double-quoted value."""
    cleaned = RE_YAML_CONTROL.sub(" ", value or "")
    cleaned = RE_MULTI_SPACE.sub(" ", cleaned).strip()
    escaped = cleaned.replace("\\", "\\\\").replace('"', '\\"')
    return f'"{escaped}"'


def _block_dangerous_scheme(match: re.Match) -> str:
    scheme = re.sub(r"\s+", "", match.group(1))
    return f"{scheme} [scheme-blocked]:"


def sanitize_markdown(text: str) -> str:
    """Sanitize untrusted text for Obsidian/Markdown bodies.

    Ordering matters: escape backslashes FIRST so subsequent escapes are not
    double-escaped.
    """
    if not text:
        return ""
    s = text.replace("\r\n", "\n").replace("\r", "\n")
    s = RE_CONTROL_CHARS.sub("", s)
    # 1. Escape backslashes FIRST.
    s = s.replace("\\", "\\\\")
    # 2. Neutralize raw HTML/XML tags and angle-bracket autolinks.
    s = s.replace("<", "&lt;").replace(">", "&gt;")
    # 3. Neutralize Obsidian wikilinks/embeds and Markdown image syntax.
    s = s.replace("![", "\\!\\[")
    s = s.replace("[[", "\\[\\[").replace("]]", "\\]\\]")
    # 4. Neutralize reference-style link definitions ([label]: url).
    s = RE_REF_DEF.sub(r"\1\[\2\]:", s)
    # 5. Neutralize reference-style link usages ([text][ref]).
    s = RE_REF_USE.sub(r"\[\1\]\2\[\3\]", s)
    # 6. Block dangerous URI schemes anywhere (inline links or bare text).
    s = RE_DANGEROUS_SCHEME.sub(_block_dangerous_scheme, s)

    # 7. For remaining inline links, escape brackets unless scheme is absent or http(s).
    # Decode HTML entities and percent-encoding before checking schemes.
    def _guard_inline_link(match: re.Match) -> str:
        label, dest = match.group(1), match.group(2)
        dest_stripped = dest.strip()
        if "[scheme-blocked]:" in dest_stripped:
            return f"\\[{label}\\]\\({dest}\\)"
        normalized = html.unescape(urllib.parse.unquote(dest_stripped))
        normalized = re.sub(r"[\s\x00-\x1f]+", "", normalized)
        scheme_match = re.match(r"^([A-Za-z][A-Za-z0-9+.-]*):", normalized)
        if scheme_match and scheme_match.group(1).lower() not in ("http", "https"):
            return f"\\[{label}\\]\\({dest}\\)"
        return match.group(0)

    s = RE_INLINE_LINK.sub(_guard_inline_link, s)
    return s


def build_audio_uri(processed_dir_real: str, audio_filename: str) -> str:
    """Validate audio basename inside processed_dir_real and return safe HTML-escaped file:// URI."""
    if (
        not audio_filename
        or "\x00" in audio_filename
        or "/" in audio_filename
        or "\\" in audio_filename
        or audio_filename in (".", "..")
        or RE_YAML_CONTROL.search(audio_filename)
    ):
        raise V2VError(f"Invalid audio filename: {audio_filename!r}")
    target = os.path.normpath(os.path.join(processed_dir_real, audio_filename))
    if not _is_relative_to(target, processed_dir_real) or target == processed_dir_real:
        raise V2VError("Audio path escapes AUDIO_PROCESSED_DIR")
    if os.path.islink(target):
        raise V2VError(f"Refusing to embed symlinked audio path: {target}")
    encoded = urllib.parse.quote(target, safe="/")
    uri = f"file://{encoded}"
    return html.escape(uri, quote=True)


def _atomic_create_unique(dir_real: str, stem: str, content: str) -> str:
    """Atomically create a new .md note using O_CREAT|O_EXCL (never overwrites)."""
    for idx in range(1, MAX_COLLISION_ATTEMPTS + 1):
        name = f"{stem}.md" if idx == 1 else f"{stem} - {idx}.md"
        candidate = os.path.join(dir_real, name)
        if not _is_relative_to(candidate, dir_real) or os.path.dirname(candidate) != dir_real:
            raise V2VError("Note path escapes destination directory")
        try:
            fd = os.open(candidate, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        except OSError as exc:
            if exc.errno == errno.EEXIST:
                continue
            raise V2VError(f"Failed creating note {candidate}: {exc}") from exc
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(content)
            fh.flush()
            os.fsync(fh.fileno())
        return candidate
    raise V2VError(f"Too many filename collisions for {stem}.md")


def _atomic_move_no_clobber(src_real: str, dst_dir_real: str, desired_name: str) -> str:
    """Move src_real into dst_dir_real without overwriting any existing file or symlink."""
    base, ext = os.path.splitext(desired_name)
    for idx in range(1, MAX_COLLISION_ATTEMPTS + 1):
        name = desired_name if idx == 1 else f"{base} - {idx}{ext}"
        dst = os.path.join(dst_dir_real, name)
        if os.path.dirname(dst) != dst_dir_real:
            raise V2VError("Destination path escapes target directory")
        if os.path.lexists(dst):
            continue
        try:
            os.link(src_real, dst)
        except OSError as exc:
            if exc.errno == errno.EEXIST:
                continue
            if exc.errno != errno.EXDEV:
                raise V2VError(f"Failed moving audio file: {exc}") from exc
            # Cross-filesystem fallback: copy to exclusive temp file, verify size, link, unlink src.
            src_size = os.lstat(src_real).st_size
            fd, tmp_path = tempfile.mkstemp(prefix=".v2v-move-", dir=dst_dir_real)
            try:
                with open(src_real, "rb") as src_fh, os.fdopen(fd, "wb") as dst_fh:
                    shutil.copyfileobj(src_fh, dst_fh)
                    dst_fh.flush()
                    os.fsync(dst_fh.fileno())
                if os.lstat(tmp_path).st_size != src_size:
                    raise V2VError("Copied file size mismatch; keeping source")
                try:
                    os.link(tmp_path, dst)
                except OSError as link_exc:
                    if link_exc.errno == errno.EEXIST:
                        os.unlink(tmp_path)
                        continue
                    raise
                os.unlink(tmp_path)
            except Exception:
                if os.path.lexists(tmp_path):
                    os.unlink(tmp_path)
                raise
        os.unlink(src_real)
        return dst
    raise V2VError(f"Too many destination collisions for {desired_name}")


def _validate_filename_basename(filename: str, label: str) -> str:
    if (
        not filename
        or "\x00" in filename
        or "/" in filename
        or "\\" in filename
        or filename in (".", "..")
    ):
        raise V2VError(f"Invalid {label}: {filename!r}")
    return filename


def _read_json_payload(input_path: Optional[str]) -> Dict[str, Any]:
    raw = sys.stdin.read() if input_path is None else open(input_path, "r", encoding="utf-8").read()
    try:
        data = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise V2VError(f"Invalid JSON input: {exc}") from exc
    if not isinstance(data, dict):
        raise V2VError("JSON payload must be an object")
    return data


def cmd_parse_config(args: argparse.Namespace) -> Dict[str, Any]:
    return load_config(args.config)


def cmd_scan(args: argparse.Namespace) -> Dict[str, Any]:
    cfg = load_config(args.config)
    intake_real = ensure_safe_root_dir(cfg["AUDIO_INGESTION_DIR"], "AUDIO_INGESTION_DIR")
    today = _parse_today(args.today)
    entries: List[Dict[str, Any]] = []
    skipped_symlinks: List[str] = []

    with os.scandir(intake_real) as it:
        for entry in it:
            if entry.is_symlink():
                skipped_symlinks.append(entry.name)
                continue
            if not entry.is_file(follow_symlinks=False):
                continue
            _, ext = os.path.splitext(entry.name)
            ext_lower = ext.lstrip(".").lower()
            if ext_lower not in ACCEPTED_AUDIO_EXTS:
                continue
            real = check_regular_non_symlink(entry.path, intake_real, "audio file")
            date_info = parse_recording_date(entry.name, real, today=today)
            entries.append(
                {
                    "filename": entry.name,
                    "path": real,
                    "ext": ext_lower,
                    **date_info,
                }
            )

    entries.sort(key=lambda e: (e["date"], e["filename"]))
    batch = entries[-cfg["BATCH_LIMIT"] :] if len(entries) > cfg["BATCH_LIMIT"] else entries
    return {
        "intake_dir": intake_real,
        "total_found": len(entries),
        "batch_limit": cfg["BATCH_LIMIT"],
        "batch": batch,
        "skipped_symlinks": skipped_symlinks,
    }


def cmd_convert_qta(args: argparse.Namespace) -> Dict[str, Any]:
    cfg = load_config(args.config)
    intake_real = ensure_safe_root_dir(cfg["AUDIO_INGESTION_DIR"], "AUDIO_INGESTION_DIR")
    src_real = check_regular_non_symlink(
        args.file, intake_real, "source .qta file", root_configured=cfg["AUDIO_INGESTION_DIR"]
    )
    if os.path.dirname(src_real) != intake_real:
        raise V2VError("Source .qta must reside directly in AUDIO_INGESTION_DIR root")
    base, ext = os.path.splitext(os.path.basename(src_real))
    if ext.lower() != ".qta":
        raise V2VError(f"Expected .qta file, got {ext!r}")
    dst_m4a_name = f"{base}.m4a"
    dst_m4a = os.path.join(intake_real, dst_m4a_name)
    dst_m4a_lower = dst_m4a_name.lower()

    existing_matches: List[str] = []
    for entry in os.listdir(intake_real):
        if entry.lower() == dst_m4a_lower:
            existing_matches.append(os.path.join(intake_real, entry))
    processed_real = ensure_safe_root_dir(
        cfg["AUDIO_PROCESSED_DIR"], "AUDIO_PROCESSED_DIR", must_exist=False
    )
    if os.path.isdir(processed_real):
        for entry in os.listdir(processed_real):
            if entry.lower() == dst_m4a_lower:
                existing_matches.append(os.path.join(processed_real, entry))

    if existing_matches:
        errors_dir = safe_mkdir_under(intake_real, "errors")
        moved = _atomic_move_no_clobber(src_real, errors_dir, os.path.basename(src_real))
        raise V2VError(
            f"Target .m4a already exists ({', '.join(existing_matches)}); moved .qta to {moved}"
        )
    if not os.path.isfile(AFCONVERT_BIN):
        raise V2VError(f"afconvert not found at {AFCONVERT_BIN}")

    fd, tmp_m4a = tempfile.mkstemp(prefix=".v2v-qta-", suffix=".m4a", dir=intake_real)
    os.close(fd)
    try:
        src_duration = probe_duration_seconds(src_real)
        # Note: afconvert rejects `--`; canonicalized absolute paths prevent option parsing.
        proc = subprocess.run(
            [AFCONVERT_BIN, "-f", "m4af", "-d", "aac", src_real, tmp_m4a],
            capture_output=True,
            text=True,
            check=False,
            timeout=300,
        )
        ok = proc.returncode == 0 and os.path.isfile(tmp_m4a) and os.lstat(tmp_m4a).st_size > 0
        if not ok:
            raise V2VError(f"afconvert failed (exit {proc.returncode}): {proc.stderr.strip()}")
        out_duration = probe_duration_seconds(tmp_m4a)
        if abs(out_duration - src_duration) > 1.0:
            raise V2VError(
                f"Converted .m4a duration ({out_duration:.2f}s) differs from .qta ({src_duration:.2f}s) by > 1s"
            )
        try:
            os.link(tmp_m4a, dst_m4a)
        except OSError as exc:
            if exc.errno == errno.EEXIST:
                raise V2VError(f"Target .m4a appeared concurrently: {dst_m4a}") from exc
            raise
        os.unlink(tmp_m4a)
    except Exception as exc:
        if os.path.lexists(tmp_m4a):
            os.unlink(tmp_m4a)
        errors_dir = safe_mkdir_under(intake_real, "errors")
        moved = _atomic_move_no_clobber(src_real, errors_dir, os.path.basename(src_real))
        raise V2VError(f"{exc}; kept .qta at {moved}") from exc

    # Verified replacement is now in place; remove intermediate .qta.
    os.unlink(src_real)
    return {
        "source_qta": src_real,
        "converted_m4a": dst_m4a,
        "source_duration_seconds": src_duration,
        "converted_duration_seconds": out_duration,
    }


def cmd_probe_audio(args: argparse.Namespace) -> Dict[str, Any]:
    cfg = load_config(args.config)
    intake_real = ensure_safe_root_dir(cfg["AUDIO_INGESTION_DIR"], "AUDIO_INGESTION_DIR")
    src_real = check_regular_non_symlink(
        args.file, intake_real, "audio file", root_configured=cfg["AUDIO_INGESTION_DIR"]
    )
    if os.path.dirname(src_real) != intake_real:
        raise V2VError("Audio file must reside directly in AUDIO_INGESTION_DIR root")
    today = _parse_today(args.today)
    seconds = probe_duration_seconds(src_real)
    dur_dash, dur_dot = format_duration(seconds)
    date_info = parse_recording_date(os.path.basename(src_real), src_real, today=today)
    return {
        "filename": os.path.basename(src_real),
        "path": src_real,
        "duration_seconds": seconds,
        "duration_dash": dur_dash,
        "duration_dot": dur_dot,
        **date_info,
    }


def cmd_write_note(args: argparse.Namespace) -> Dict[str, Any]:
    cfg = load_config(args.config)
    vault_real = ensure_safe_root_dir(cfg["VAULT_DIR"], "VAULT_DIR")
    payload = _read_json_payload(args.input)

    keyword = validate_keyword(payload.get("keyword"), cfg["TRIGGER_WORDS"])
    summary = sanitize_filename_summary(str(payload.get("summary", "")))

    raw_date = str(payload.get("date", "")).strip()
    m_date = RE_DATE_ISO.match(raw_date)
    if not m_date:
        raise V2VError(f"Invalid date format (expected YYYY-MM-DD): {raw_date!r}")
    note_date = _try_date(int(m_date.group(1)), int(m_date.group(2)), int(m_date.group(3)))
    if note_date is None:
        raise V2VError(f"Invalid calendar date: {raw_date!r}")
    if note_date > datetime.date.today():
        raise V2VError(f"Refusing to write future-dated note: {raw_date}")

    dur_dash = str(payload.get("duration_dash", "")).strip()
    dur_dot = str(payload.get("duration_dot", "")).strip()
    m_dash = RE_DURATION_DASH.match(dur_dash)
    m_dot = RE_DURATION_DOT.match(dur_dot)
    if not m_dash or int(m_dash.group(2)) >= 60:
        raise V2VError(f"Invalid duration_dash (expected mm-ss): {dur_dash!r}")
    if not m_dot or int(m_dot.group(2)) >= 60:
        raise V2VError(f"Invalid duration_dot (expected mm.ss): {dur_dot!r}")

    timestamp = str(
        payload.get("timestamp") or datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    ).strip()
    if not RE_TIMESTAMP_UTC.match(timestamp):
        raise V2VError(f"Invalid UTC ISO 8601 timestamp: {timestamp!r}")

    date_source = payload.get("date_source")
    if date_source is not None:
        date_source = str(date_source).strip()
        if date_source not in ALLOWED_DATE_SOURCES:
            raise V2VError(f"Disallowed date_source: {date_source!r}")

    tags = validate_tags(payload.get("tags"))
    description_raw = str(payload.get("description", ""))[:MAX_DESC_LEN]
    transcript_raw = str(payload.get("transcript", ""))

    if keyword != "unsorted":
        stem = f"{raw_date} - {dur_dash} - {keyword} - {summary}"
    else:
        stem = f"{raw_date} - {dur_dash} - {summary}"
    if len(stem) > MAX_TITLE_LEN:
        stem = stem[:MAX_TITLE_LEN].rstrip(" .-_")

    dest_dir_real = safe_mkdir_under(vault_real, f"transcription/{keyword}")

    # Build YAML frontmatter deterministically
    fm_lines = [
        "---",
        "type: transcription",
        f"title: {yaml_double_quote(stem)}",
        f"description: {yaml_double_quote(description_raw)}",
    ]
    if tags:
        fm_lines.append("tags:")
        for tag in tags:
            fm_lines.append(f"  - {tag}")
    else:
        fm_lines.append("tags: []")
    fm_lines.extend(
        [
            f"timestamp: {timestamp}",
            f"date: {raw_date}",
            f"duration: {dur_dot}",
        ]
    )
    if date_source:
        fm_lines.append(f"date_source: {date_source}")
    fm_lines.append("---")

    # Date link heading: dream notes point to the previous day.
    link_date = (note_date - datetime.timedelta(days=1)).isoformat() if keyword == "dream" else raw_date
    body_lines = [f"# [[{link_date}]]"]

    audio_filename = payload.get("audio_filename")
    if cfg["EMBED_AUDIO_PLAYER"] and audio_filename:
        processed_real = ensure_safe_root_dir(
            cfg["AUDIO_PROCESSED_DIR"], "AUDIO_PROCESSED_DIR", must_exist=False
        )
        safe_audio_name = _validate_filename_basename(str(audio_filename), "audio_filename")
        audio_uri = build_audio_uri(processed_real, safe_audio_name)
        body_lines.append(f'<audio controls src="{audio_uri}"></audio>')

    body_lines.extend(
        [
            "",
            "# overview",
            sanitize_markdown(description_raw).strip(),
            "",
            "# transcript",
            sanitize_markdown(transcript_raw).strip(),
            "",
        ]
    )

    content = "\n".join(fm_lines) + "\n\n" + "\n".join(body_lines)
    note_path = _atomic_create_unique(dest_dir_real, stem, content)
    return {
        "note_path": note_path,
        "keyword": keyword,
        "title": os.path.splitext(os.path.basename(note_path))[0],
        "embedded_audio": bool(cfg["EMBED_AUDIO_PLAYER"] and audio_filename),
    }


def cmd_append_dream(args: argparse.Namespace) -> Dict[str, Any]:
    cfg = load_config(args.config)
    if not cfg["SYNC_DREAM_TO_DAILY"]:
        return {"skipped": True, "reason": "SYNC_DREAM_TO_DAILY is false"}

    vault_real = ensure_safe_root_dir(cfg["VAULT_DIR"], "VAULT_DIR")
    payload = _read_json_payload(args.input)

    raw_date = str(payload.get("date", "")).strip()
    m_date = RE_DATE_ISO.match(raw_date)
    if not m_date:
        raise V2VError(f"Invalid date format (expected YYYY-MM-DD): {raw_date!r}")
    note_date = _try_date(int(m_date.group(1)), int(m_date.group(2)), int(m_date.group(3)))
    if note_date is None:
        raise V2VError(f"Invalid calendar date: {raw_date!r}")

    target_date = note_date - datetime.timedelta(days=1)
    rel_path = target_date.strftime(cfg["DAILY_NOTE_PATH_FORMAT"])
    validate_daily_format(rel_path)

    parent_rel = os.path.dirname(rel_path)
    filename = os.path.basename(rel_path)
    parent_real = safe_mkdir_under(vault_real, parent_rel) if parent_rel else vault_real
    daily_path = os.path.join(parent_real, filename)
    if os.path.islink(daily_path):
        raise V2VError(f"Refusing to append to symlinked daily note: {daily_path}")
    if not _is_relative_to(daily_path, vault_real):
        raise V2VError("Daily note path escapes VAULT_DIR")

    sanitized = sanitize_markdown(str(payload.get("transcript", ""))).strip()
    if not sanitized:
        raise V2VError("Dream transcript is empty")

    mode = 0o600
    existing = ""
    if os.path.exists(daily_path):
        st = os.lstat(daily_path)
        if not stat.S_ISREG(st.st_mode):
            raise V2VError(f"Daily note is not a regular file: {daily_path}")
        mode = stat.S_IMODE(st.st_mode)
        with open(daily_path, "r", encoding="utf-8") as fh:
            existing = fh.read()

    if not existing:
        updated = f"# dream\n\n{sanitized}\n"
    else:
        lines = existing.splitlines(keepends=True)
        dream_idx: Optional[int] = None
        insert_idx: Optional[int] = None
        for i, line in enumerate(lines):
            if line.strip() == "# dream":
                dream_idx = i
                continue
            if dream_idx is not None and line.startswith("# "):
                insert_idx = i
                break
        if dream_idx is None:
            sep = "" if existing.endswith("\n\n") else ("\n" if existing.endswith("\n") else "\n\n")
            updated = f"{existing}{sep}# dream\n\n{sanitized}\n"
        elif insert_idx is None:
            sep = "" if existing.endswith("\n\n") else ("\n" if existing.endswith("\n") else "\n\n")
            updated = f"{existing}{sep}{sanitized}\n"
        else:
            before = "".join(lines[:insert_idx])
            after = "".join(lines[insert_idx:])
            sep = "" if before.endswith("\n\n") else ("\n" if before.endswith("\n") else "\n\n")
            updated = f"{before}{sep}{sanitized}\n\n{after}"

    fd, tmp_path = tempfile.mkstemp(prefix=".v2v-dream-", dir=parent_real)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(updated)
            fh.flush()
            os.fsync(fh.fileno())
        os.chmod(tmp_path, mode)
        os.replace(tmp_path, daily_path)
    except Exception:
        if os.path.lexists(tmp_path):
            os.unlink(tmp_path)
        raise

    return {"skipped": False, "daily_note": daily_path, "target_date": target_date.isoformat()}


def cmd_archive_audio(args: argparse.Namespace) -> Dict[str, Any]:
    cfg = load_config(args.config)
    intake_real = ensure_safe_root_dir(cfg["AUDIO_INGESTION_DIR"], "AUDIO_INGESTION_DIR")
    src_real = check_regular_non_symlink(
        args.file, intake_real, "audio file", root_configured=cfg["AUDIO_INGESTION_DIR"]
    )
    if os.path.dirname(src_real) != intake_real:
        raise V2VError("Audio file must reside directly in AUDIO_INGESTION_DIR root")

    if args.dest == "processed":
        processed_raw = cfg["AUDIO_PROCESSED_DIR"]
        if not os.path.exists(processed_raw) and _is_relative_to(processed_raw, intake_real):
            rel = os.path.relpath(processed_raw, intake_real)
            dst_dir_real = safe_mkdir_under(intake_real, rel)
        else:
            dst_dir_real = ensure_safe_root_dir(processed_raw, "AUDIO_PROCESSED_DIR", must_exist=False)
            if not os.path.exists(dst_dir_real):
                os.makedirs(dst_dir_real, mode=0o700, exist_ok=True)
    elif args.dest == "errors":
        dst_dir_real = safe_mkdir_under(intake_real, "errors")
    else:
        raise V2VError(f"Invalid archive destination: {args.dest!r}")

    moved = _atomic_move_no_clobber(src_real, dst_dir_real, os.path.basename(src_real))
    return {"source": src_real, "archived_to": moved, "dest": args.dest}


def _parse_today(raw: Optional[str]) -> datetime.date:
    if not raw:
        return datetime.date.today()
    m = RE_DATE_ISO.match(raw)
    if m:
        d = _try_date(int(m.group(1)), int(m.group(2)), int(m.group(3)))
        if d:
            return d
    m2 = re.match(r"^(\d{4})(\d{2})(\d{2})$", raw)
    if m2:
        d = _try_date(int(m2.group(1)), int(m2.group(2)), int(m2.group(3)))
        if d:
            return d
    raise V2VError(f"Invalid --today value: {raw!r}")


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Deterministic security helper for voice-to-vault.")
    parser.add_argument("--config", help="Path to config.env (defaults to repo config.env if present)")
    sub = parser.add_subparsers(dest="command", required=True)

    sub.add_parser("parse-config", help="Validate and dump parsed config as JSON")

    p_scan = sub.add_parser("scan", help="List and batch audio files in AUDIO_INGESTION_DIR root")
    p_scan.add_argument("--today", help="Override today's date (YYYY-MM-DD or YYYYMMDD) for tests")

    p_qta = sub.add_parser("convert-qta", help="Convert a .qta file to .m4a safely")
    p_qta.add_argument("--file", required=True, help="Path to .qta file inside AUDIO_INGESTION_DIR")

    p_probe = sub.add_parser("probe-audio", help="Measure duration and apply future-date guard")
    p_probe.add_argument("--file", required=True, help="Path to audio file inside AUDIO_INGESTION_DIR")
    p_probe.add_argument("--today", help="Override today's date (YYYY-MM-DD or YYYYMMDD) for tests")

    p_write = sub.add_parser("write-note", help="Validate, sanitize, and atomically write a note")
    p_write.add_argument("--input", help="JSON payload file (defaults to stdin)")

    p_dream = sub.add_parser("append-dream", help="Sequentially append a dream transcript to daily note")
    p_dream.add_argument("--input", help="JSON payload file (defaults to stdin)")

    p_arch = sub.add_parser("archive-audio", help="Move audio safely to processed/ or errors/")
    p_arch.add_argument("--file", required=True, help="Path to audio file inside AUDIO_INGESTION_DIR")
    p_arch.add_argument("--dest", required=True, choices=["processed", "errors"])

    return parser


def main(argv: Optional[List[str]] = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    dispatch = {
        "parse-config": cmd_parse_config,
        "scan": cmd_scan,
        "convert-qta": cmd_convert_qta,
        "probe-audio": cmd_probe_audio,
        "write-note": cmd_write_note,
        "append-dream": cmd_append_dream,
        "archive-audio": cmd_archive_audio,
    }
    try:
        result = dispatch[args.command](args)
    except V2VError as exc:
        print(json.dumps({"ok": False, "error": str(exc)}), file=sys.stderr)
        return 1
    print(json.dumps({"ok": True, **result}, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
