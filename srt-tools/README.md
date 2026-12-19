# fix-srt-overlaps.py

Clean up SubRip (`.srt`) subtitle files: remove overlapping cues and
rolling-window text.

Lives at `~/.config/mpv/srt-tools/`.

## The problems

### 1. Overlapping cues

YouTube auto-generated subtitles use a **rolling window**: each cue often ends
*after* the next one starts. Players like mpv then draw two lines at once, so
the subtitles look messy and jump around.

`--sub-fix-timing` in mpv does **not** help here: it only fixes overlaps up to
210 ms by default, and it is disabled when `sub-ass-override=no`.

The default mode shortens each cue so it ends exactly when the next cue starts.

### 2. Rolling text (`--de-roll`)

The same rolling window also repeats the previous line **inside the next cue**:

```
00:00:01,200 --> 00:00:02,430
Hey guys, welcome to my channel. Today's   <- old line, stays
a little bit different video. I'm          <- new line, appears under it
```

That is why the old sentence stays on screen above the new one. `--de-roll`
removes the duplicate previous line, strips space-only lines, and drops the
10 ms transition cues YouTube inserts.

## What it changes

### Overlap fix (default)

Only the **end time on timestamp lines**. Cue numbers, text, blank lines,
spacing, line endings and encoding are preserved byte-for-byte.

```
before                              after
00:00:03,080 --> 00:00:08,120       00:00:03,080 --> 00:00:06,000
00:00:06,000 --> 00:00:10,240       00:00:06,000 --> 00:00:08,120
```

Cues that start at the **same** time are left alone, since they are meant to
be shown together.

### De-roll (`--de-roll`)

Removes only an **exact duplicate** of the previous cue's last line, and only
when the cue has at least two lines. Legitimate repeats such as `[music]` are
left alone. Cues that become empty are dropped; cues that are already empty in
the source are kept.

```
before                                   after
Hey guys, welcome to my channel. Today's  a little bit different video. I'm
a little bit different video. I'm
```

Timestamps, encoding and line endings are preserved.

## Requirements

- Python 3.6 or newer
- No external packages (standard library only)
- Works on Linux, macOS and Windows

## Usage

```bash
# Preview every .srt in the current folder and below (changes nothing)
python3 fix-srt-overlaps.py -n .

# Preview and list every change
python3 fix-srt-overlaps.py -n -v .

# Fix overlaps for real
python3 fix-srt-overlaps.py .

# Also remove rolling text
python3 fix-srt-overlaps.py --de-roll .

# Fix one file and keep a backup
python3 fix-srt-overlaps.py -b "video.en.srt"

# Fix only the subtitles that belong to one video
python3 fix-srt-overlaps.py --de-roll "video.mp4"

# Only print the summary
python3 fix-srt-overlaps.py -q .
```

On Windows, use `py` instead of `python3` if needed:

```bat
py fix-srt-overlaps.py .
```

### Example output

```
$ python3 fix-srt-overlaps.py -n -v --de-roll .
would fix 303 rolling lines, 305 cues dropped, 310 blank lines  video.en.srt
    cue 2: dropped 10 ms duplicate
    cue 3: removed Hey guys, welcome to my channel. Today's

1 file, 611 cues, 0 overlaps would be fixed, 1 file would change
de-roll: 303 rolling lines removed, 305 cues dropped, 310 blank lines removed
```

## Automatic use

### yt-dlp hook

`~/.config/yt-dlp/config`:

```conf
--exec 'python3 "$HOME/.config/mpv/srt-tools/fix-srt-overlaps.py" --de-roll {} || true'
```

This runs after every yt-dlp download and fixes only that video's `.srt` files.

### Shell function

Added to `~/.config/zsh/aliases.zsh`:

```zsh
subfix() {
  python3 "$HOME/.config/mpv/srt-tools/fix-srt-overlaps.py" "$@"
}
```

Use `subfix` for overlaps only, or `subfix --de-roll` to also remove rolling
text.

### YouTube subtitle downloader

The `ytsub` function in `~/.config/zsh/aliases.zsh` downloads subtitles only, then runs `subfix --de-roll --no-recursive .`:

```bash
ytsub 'https://www.youtube.com/watch?v=XXXXXXXXXXX'
```

## Options

| Option | Meaning |
|---|---|
| `-n`, `--dry-run` | Show what would change, write nothing |
| `-b`, `--backup` | Keep a `.bak` copy of each changed file |
| `-v`, `--verbose` | List every changed timestamp and cue |
| `-q`, `--quiet` | Only print the final summary (can't be combined with `-v`) |
| `--de-roll` | Remove the repeated previous line and transition cues |
| `--no-recursive` | Only scan the top level of directories |
| `--warn-short SECONDS` | Warn about cues shorter than this (e.g. `0.2`) |
| `--version` | Print version |

## Warnings

The summary also reports, when they occur:

- cues shorter than `--warn-short` (they may flash briefly)
- cues that end before they start (broken timing in the source file)
- files with no cues at all (not an SRT, or an unsupported encoding)

## Safety

- Run with `-n` first to see what will happen.
- Files are written **atomically** (temp file, then rename), so a crash or
  power loss never leaves a half-written subtitle.
- `-b` never overwrites an existing `.bak`, so the backup is always the
  first original.
- A file that can't be read or written is reported and skipped; the rest of
  the batch still runs. The exit code is `1` if any file failed.
- Finding no `.srt` files is **not** an error (exit `0`), so the yt-dlp hook
  never marks a download as failed.
- The script is **idempotent**: running it twice changes nothing the second time.
- Only files with actual changes are rewritten.
- De-roll is off by default, so anime SRTs are never changed by accident.

## Supported files

- UTF-8 (with or without BOM)
- UTF-16 LE / BE **with a BOM**
- Legacy single-byte encodings
- Any language, including Arabic, Chinese, etc.
  (lines are split only on real CR/LF, never on bytes inside UTF-8 text)
- Any line endings: CRLF, LF, CR, or a mix (each line keeps its own)

## mpv tip

If a video has both an embedded English track (`eng`) and a cleaned external
`.en.srt`, make mpv use the external one by putting `en` before `eng`:

```conf
script-opts-append=trackselect-preferred_sub_lang=en/eng/english
```

Anime embedded ASS subtitles still keep their own styling, because
`sub-ass-override=no` is set.

## License

No license has been added. Add one (for example MIT) if you plan to share or
publish this tool.
