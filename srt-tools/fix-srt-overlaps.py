#!/usr/bin/env python3
"""fix-srt-overlaps.py - clean up SubRip (.srt) subtitle files.

Two fixes:

1. Overlaps (default): YouTube auto-generated subtitles use a "rolling
   window": each cue often ends after the next one starts. This shortens
   each cue so it ends exactly when the next cue starts.

2. Rolling text (--de-roll): each cue repeats the previous line above the
   new one. This removes the duplicate previous line, strips space-only
   lines, and drops the 10 ms transition cues YouTube inserts.

The overlap fix only rewrites timestamp lines. The de-roll fix also rewrites
cue text and numbers, but keeps timestamps, encoding and line endings.

Works on Linux, macOS and Windows with Python 3.6+ (standard library only).

Usage:
    python3 fix-srt-overlaps.py .                 # fix every .srt under here
    python3 fix-srt-overlaps.py video.en.srt      # fix one file
    python3 fix-srt-overlaps.py video.mp4         # fix that video's .srt files
    python3 fix-srt-overlaps.py --de-roll .       # also remove rolling text
    python3 fix-srt-overlaps.py -n -v .           # preview each change
    python3 fix-srt-overlaps.py -b .              # keep .bak copies

Run with -h for all options.
"""

import argparse
import codecs
import collections
import os
import re
import shutil
import sys
import tempfile
from pathlib import Path

VERSION = "1.4.0"

# A timestamp line. re.ASCII keeps \d from matching non-ASCII digits.
TS_LINE = re.compile(
    r'^(?P<indent>[ \t]*)'
    r'(?P<start>\d{1,3}:\d{2}:\d{2}[,.]\d{1,3})'
    r'(?P<arrow>[ \t]*-->[ \t]*)'
    r'(?P<end>\d{1,3}:\d{2}:\d{2}[,.]\d{1,3})'
    r'(?P<rest>.*)$',
    re.ASCII,
)

TS_PARTS = re.compile(r'(\d{1,3}):(\d{2}):(\d{2})[,.](\d{1,3})', re.ASCII)

# Splitting with a capture group keeps each line's own ending, so files with
# CRLF, LF, CR or a mix of them are rebuilt exactly.
LINE_BREAK = re.compile(r'(\r\n|\r|\n)')


def split_lines(text):
    """Split on CR/LF only, keeping each line's ending.

    str.splitlines() also breaks on bytes such as 0x85, 0x0b and 0x0c.
    Files are decoded as latin-1, so those bytes appear inside UTF-8 text
    and would cut Arabic and other non-ASCII lines in half.
    """
    parts = LINE_BREAK.split(text)
    lines = []
    for i in range(0, len(parts) - 1, 2):
        lines.append(parts[i] + parts[i + 1])
    if parts[-1]:
        lines.append(parts[-1])
    return lines


def for_display(text):
    """Decode latin-1 text back to UTF-8 so verbose output is readable."""
    try:
        return text.encode("latin-1").decode("utf-8")
    except (UnicodeEncodeError, UnicodeDecodeError):
        return text


FixResult = collections.namedtuple(
    "FixResult", "text cues fixed short backwards changes")

DerollResult = collections.namedtuple(
    "DerollResult", "text cues kept dropped derolled whitespace changes")


def parse_ms(stamp):
    """Convert 'HH:MM:SS,mmm' to integer milliseconds."""
    h, m, s, ms = TS_PARTS.match(stamp).groups()
    return ((int(h) * 60 + int(m)) * 60 + int(s)) * 1000 + int(ms.ljust(3, "0")[:3])


def format_ms(total_ms, like):
    """Format milliseconds using the same separator and hour width as `like`."""
    sep = "," if "," in like else "."
    hour_width = len(like.split(":", 1)[0])
    total_ms = max(total_ms, 0)
    h, rem = divmod(total_ms, 3600000)
    m, rem = divmod(rem, 60000)
    s, ms = divmod(rem, 1000)
    return f"{h:0{hour_width}d}:{m:02d}:{s:02d}{sep}{ms:03d}"


def read_srt(path):
    """Return (text, encoding, bom). Decoding is lossless for re-encoding."""
    raw = path.read_bytes()

    for bom, encoding in ((codecs.BOM_UTF16_LE, "utf-16-le"),
                          (codecs.BOM_UTF16_BE, "utf-16-be")):
        if raw.startswith(bom):
            return raw[len(bom):].decode(encoding), encoding, bom

    bom = codecs.BOM_UTF8 if raw.startswith(codecs.BOM_UTF8) else b""
    # latin-1 maps every byte to one char, so decoding + re-encoding is
    # byte-identical even for UTF-8 or legacy encodings. Timestamps are ASCII.
    return raw[len(bom):].decode("latin-1"), "latin-1", bom


def fix_text(text, warn_short_ms=0):
    """Shorten overlapping cues. Returns a FixResult."""
    # parts = [line, ending, line, ending, ..., line]; lines sit at even indices.
    parts = LINE_BREAK.split(text)

    cues = []  # (part_index, match, start_ms, end_ms)
    for i in range(0, len(parts), 2):
        m = TS_LINE.match(parts[i])
        if m:
            cues.append((i, m, parse_ms(m.group("start")), parse_ms(m.group("end"))))

    fixed = short = backwards = 0
    changes = []  # (line_number, start, old_end, new_end)

    # Track the next cue with a strictly later start time so simultaneous captions
    # stay paired with each other while still being clamped before the next cue.
    j = 0
    for n, (i, m, start, end) in enumerate(cues):
        if j <= n:
            j = n + 1
        while j < len(cues) and cues[j][2] <= start:
            j += 1
        if j < len(cues):
            next_start = cues[j][2]
            if start < next_start < end:
                new_end = format_ms(next_start, m.group("end"))
                parts[i] = (m.group("indent") + m.group("start") + m.group("arrow")
                            + new_end + m.group("rest"))
                changes.append((i // 2 + 1, m.group("start"), m.group("end"), new_end))
                end = next_start
                fixed += 1

        if end < start:
            backwards += 1
        elif warn_short_ms and end - start < warn_short_ms:
            short += 1

    return FixResult("".join(parts), len(cues), fixed, short, backwards, changes)


def deroll_text(text, drop_short_ms=80):
    """Remove rolling-window text. Returns a DerollResult, or None if not SRT.

    A rolling cue repeats the previous cue's last line above the new line:

        00:00:01,200 --> 00:00:02,430
        Hey guys, welcome to my channel. Today's   <- previous line
        a little bit different video. I'm          <- new line

    The first line is removed when it exactly matches the previous cue's
    last line and the cue has at least two lines. Cues that become empty,
    or that are shorter than `drop_short_ms` and only repeat the previous
    line, are dropped.
    """
    lines = split_lines(text)

    # Find cue starts first: an index line followed by a timestamp line.
    # This survives empty cues that contain a stray blank line.
    starts = [i for i in range(len(lines) - 1)
              if lines[i].strip().isdigit()
              and TS_LINE.match(lines[i + 1].rstrip("\r\n"))]
    if not starts:
        return None
    if any(lines[k].rstrip("\r\n") != "" for k in range(starts[0])):
        return None  # non-blank preamble; leave the file alone

    cues = []
    for n, start in enumerate(starts):
        end = starts[n + 1] if n + 1 < len(starts) else len(lines)
        body = lines[start + 2:end]
        sep = []
        while body and body[-1].rstrip("\r\n") == "":
            sep.insert(0, body.pop())
        cues.append({"idx": lines[start], "ts": lines[start + 1],
                     "body": body, "sep": sep})

    out = []
    kept = derolled = dropped = whitespace = 0
    changes = []  # (cue_number, action, detail)
    prev_last = None

    for n, cue in enumerate(cues, 1):
        m = TS_LINE.match(cue["ts"].rstrip("\r\n"))
        start = parse_ms(m.group("start"))
        end = parse_ms(m.group("end"))

        raw_body = cue["body"]
        body_text = [line.rstrip("\r\n") for line in raw_body]
        keep_idx = [k for k, value in enumerate(body_text) if value.strip()]
        whitespace += len(raw_body) - len(keep_idx)
        kept_lines = [raw_body[k] for k in keep_idx]
        texts = [body_text[k].strip() for k in keep_idx]

        if len(texts) >= 2 and prev_last is not None and texts[0] == prev_last:
            removed = texts[0]
            kept_lines = kept_lines[1:]
            texts = texts[1:]
            derolled += 1
            changes.append((n, "removed", removed))

        if not texts:
            if raw_body:
                # Became empty only because it held whitespace lines.
                dropped += 1
                changes.append((n, "dropped", "empty cue"))
                continue
            # Already empty in the source: keep it, change nothing.
            out.append({"idx": cue["idx"], "ts": cue["ts"],
                        "body": [], "sep": cue["sep"]})
            kept += 1
            continue
        if (end - start) < drop_short_ms and len(texts) == 1 and texts[0] == prev_last:
            dropped += 1
            changes.append((n, "dropped", f"{end - start} ms duplicate"))
            continue

        prev_last = texts[-1]
        out.append({"idx": cue["idx"], "ts": cue["ts"],
                    "body": kept_lines, "sep": cue["sep"]})
        kept += 1

    rebuilt = []
    for number, cue in enumerate(out, 1):
        idx_line = cue["idx"]
        ending = idx_line[len(idx_line.rstrip("\r\n")):]
        rebuilt.append(str(number) + ending)
        rebuilt.append(cue["ts"])
        rebuilt.extend(cue["body"])
        rebuilt.extend(cue["sep"])

    return DerollResult("".join(rebuilt), len(cues), kept, dropped,
                        derolled, whitespace, changes)


def write_srt(path, text, encoding, bom, make_backup):
    """Write atomically: a crash mid-write never leaves a half-written file."""
    data = bom + text.encode(encoding)

    if make_backup:
        backup = path.with_name(path.name + ".bak")
        if not backup.exists():  # keep the first original, never overwrite it
            shutil.copy2(str(path), str(backup))

    fd, tmp = tempfile.mkstemp(prefix=path.name + ".", suffix=".tmp",
                               dir=str(path.parent))
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        shutil.copymode(str(path), tmp)
        os.replace(tmp, str(path))
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def collect_files(paths, recursive=True):
    files = []
    for p in map(Path, paths):
        if p.is_dir():
            walker = p.rglob("*") if recursive else p.iterdir()
            files.extend(sorted(f for f in walker
                                if f.is_file() and f.suffix.lower() == ".srt"))
        elif p.is_file() and p.suffix.lower() == ".srt":
            files.append(p)
        elif p.is_file():
            # A video path: only fix its matching subtitle files (case-insensitive extension).
            stem = p.stem
            for f in sorted(p.parent.iterdir()):
                if (f.is_file() and f.suffix.lower() == ".srt"
                        and (f.stem == stem or f.stem.startswith(stem + "."))):
                    files.append(f)
        else:
            print(f"skip (not found): {p}", file=sys.stderr)

    seen = set()
    unique = []
    for f in files:
        key = f.resolve()
        if key not in seen:
            seen.add(key)
            unique.append(f)
    return unique


def plural(count, word):
    return f"{count} {word}" + ("" if count == 1 else "s")


def parse_args():
    parser = argparse.ArgumentParser(
        description="Remove overlapping cues from SubRip (.srt) subtitle files.",
        epilog="Example: python3 fix-srt-overlaps.py -n -v --de-roll .",
    )
    parser.add_argument("paths", nargs="*", default=["."],
                        help="files or directories to scan (default: current dir)")
    parser.add_argument("-n", "--dry-run", action="store_true",
                        help="show what would change without writing files")
    parser.add_argument("-b", "--backup", action="store_true",
                        help="keep a .bak copy of each file that changes")
    parser.add_argument("--de-roll", action="store_true",
                        help="remove rolling text (previous line repeated above the new one)")
    parser.add_argument("--no-recursive", action="store_true",
                        help="when scanning directories, only check the top level")
    output = parser.add_mutually_exclusive_group()
    output.add_argument("-q", "--quiet", action="store_true",
                        help="only print the final summary")
    output.add_argument("-v", "--verbose", action="store_true",
                        help="list every changed timestamp")
    parser.add_argument("--warn-short", type=float, default=0.0, metavar="SECONDS",
                        help="warn about cues shorter than this (default: off)")
    parser.add_argument("--version", action="version",
                        version=f"%(prog)s {VERSION}")
    return parser.parse_args()


def main():
    args = parse_args()

    try:
        sys.stdout.reconfigure(errors="replace")  # Python 3.7+
    except Exception:
        pass

    files = collect_files(args.paths, recursive=not args.no_recursive)
    if not files:
        if not args.quiet:
            print("No .srt files found.")
        return 0

    warn_short_ms = int(args.warn_short * 1000)
    totals = collections.Counter()

    for path in files:
        deroll = None
        try:
            text, encoding, bom = read_srt(path)
            result = fix_text(text, warn_short_ms)
            new_text = result.text
            if args.de_roll:
                deroll = deroll_text(new_text)
                if deroll is not None:
                    new_text = deroll.text
                    # Dropping empty/transition cues can expose overlaps between newly adjacent cues.
                    if deroll.dropped:
                        post = fix_text(new_text, warn_short_ms)
                        new_text = post.text
                        result = FixResult(
                            new_text,
                            post.cues,
                            result.fixed + post.fixed,
                            post.short,
                            post.backwards,
                            result.changes + post.changes,
                        )
                elif not args.quiet:
                    print(f"warning: skipped de-roll (not a plain SRT)  {path}",
                          file=sys.stderr)

            changed = result.fixed or (deroll is not None
                                       and (deroll.dropped or deroll.derolled
                                            or deroll.whitespace))
            if changed and not args.dry_run:
                write_srt(path, new_text, encoding, bom, args.backup)
        except Exception as exc:
            print(f"ERROR {path}: {exc}", file=sys.stderr)
            totals["errors"] += 1
            continue

        totals["files"] += 1
        totals["cues"] += result.cues
        totals["fixed"] += result.fixed
        totals["short"] += result.short
        totals["backwards"] += result.backwards
        if deroll is not None:
            totals["kept"] += deroll.kept
            totals["derolled"] += deroll.derolled
            totals["dropped"] += deroll.dropped
            totals["whitespace"] += deroll.whitespace

        if result.cues == 0:
            totals["empty"] += 1
            if not args.quiet:
                print(f"warning: no cues found  {path}", file=sys.stderr)

        if changed:
            totals["changed"] += 1
            if not args.quiet:
                parts = []
                if result.fixed:
                    parts.append(plural(result.fixed, "overlap"))
                if deroll is not None:
                    if deroll.derolled:
                        parts.append(plural(deroll.derolled, "rolling line"))
                    if deroll.dropped:
                        parts.append(plural(deroll.dropped, "cue") + " dropped")
                    if deroll.whitespace:
                        parts.append(plural(deroll.whitespace, "blank line"))
                verb = "would fix" if args.dry_run else "fixed"
                print(f"{verb} {', '.join(parts)}  {path}")

        if args.verbose:
            if result.fixed:
                for line_no, start, old_end, new_end in result.changes:
                    print(f"    line {line_no}: {start} --> {old_end}  =>  {new_end}")
            if deroll is not None:
                for cue_no, action, detail in deroll.changes:
                    print(f"    cue {cue_no}: {action} {for_display(detail)}")

    verb = "would be fixed" if args.dry_run else "fixed"
    change = "would change" if args.dry_run else "changed"
    print(f"\n{plural(totals['files'], 'file')}, {plural(totals['cues'], 'cue')}, "
          f"{plural(totals['fixed'], 'overlap')} {verb}, "
          f"{plural(totals['changed'], 'file')} {change}")
    if args.de_roll:
        print(f"de-roll: {plural(totals['derolled'], 'rolling line')} removed, "
              f"{plural(totals['dropped'], 'cue')} dropped, "
              f"{plural(totals['whitespace'], 'blank line')} removed")
    if totals["short"]:
        print(f"Warning: {plural(totals['short'], 'cue')} shorter than "
              f"{args.warn_short:g}s (they may flash briefly).")
    if totals["backwards"]:
        print(f"Warning: {plural(totals['backwards'], 'cue')} end before they start.")
    if totals["empty"]:
        print(f"Warning: {plural(totals['empty'], 'file')} with no cues "
              f"(not an SRT, or an unsupported encoding such as UTF-16 without a BOM).")
    if totals["errors"]:
        print(f"{plural(totals['errors'], 'file')} could not be processed.",
              file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
