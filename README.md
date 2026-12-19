# mpv-config

My personal [mpv](https://mpv.io/) config for **Linux and Windows** (tested on mpv 0.42 with `gpu-next`). `uosc` and its icon fonts are bundled, so you just drop the folder in and open mpv — no installer script needed.

![mpv-config preview](preview.jpg)

## Install

**Windows**
1. Click **Code -> Download ZIP** (or `git clone https://github.com/Turki-Albarqi-yuwi/mpv-config.git`).
2. Copy everything inside into `%APPDATA%\mpv\` *(press `Win+R`, type `%APPDATA%\mpv`, hit Enter)* — or `portable_config\` next to `mpv.exe` if you use a portable build.
3. Open mpv.

**Linux**
```bash
git clone https://github.com/Turki-Albarqi-yuwi/mpv-config.git ~/.config/mpv
```
*(Or download the ZIP and extract its contents into `~/.config/mpv/`.)*

## What's included

- `mpv.conf` & `profiles.conf`: `gpu-next` with automatic Vulkan+VAAPI (Linux) or D3D11+D3D11VA (Windows), HDR tone-mapping, and auto resolution shaders (`Alt+v` to switch between SSSR/CfL/SSim, ArtCNN, Anime4K; `Ctrl+Alt+f` for Fast/battery mode).
- `scripts/subtitle_ai/`: Whisper speech-to-text (`Alt+w`) and subtitle translation (`Ctrl+t`) built in pure LuaJIT (no Python), with Arabic BiDi support.
- `scripts/autosubsync.lua`: auto-sync subtitles with `alass` (`Alt+k`), works on local files and HTTP streams, with undo in `Alt+a`.
- `scripts/custom-scripts.lua`: crop baked-in black bars (`Alt+c`), paste & play URLs (`Ctrl+v`), and auto-switch hwdec when using CPU filters.
- `scripts/jumpskip.lua`: skip intros, recaps, and sponsors (SponsorBlock, IntroDB, TheIntroDB, SkipDB, AniSkip) with `Ctrl+z` to undo.
- `input.conf`: common shortcuts work on both English and Arabic keyboard layouts.
- `srt-tools/`: standalone Python script to fix overlapping/rolling `.srt` files.

## AI Subtitles & Translation (`subtitle_ai`)

`Ctrl+t` translates subtitles right away using **Google Translate** (zero setup).

To also use **Whisper (`Alt+w`)** or **AI translation**:

1. Open [script-opts/subtitle_ai.conf](script-opts/subtitle_ai.conf) and paste your key:
   ```ini
   api_key=gsk_your_key_here
   ```
2. Press `Ctrl+Alt+i` inside mpv to verify it's active.

You don't need to configure URLs or models — the provider is detected automatically from the key:

- **Groq** (`gsk_...`, free at [console.groq.com/keys](https://console.groq.com/keys)) — Whisper (`Alt+w`, ~60 min/hr free via automatic `turbo -> v3` failover) + `qwen/qwen3.8-27b` translation *(recommended)*
- **OpenAI** (`sk-...`) — Whisper (`Alt+w`) + `gpt-5-mini` translation

You can also skip editing the file and set `GROQ_API_KEY` or `OPENAI_API_KEY` as an environment variable instead. If you're offline or hit API hourly limits, `Alt+w` automatically falls back to local `whisper.cpp` when a `ggml-*.bin` model is placed in `models/whisper/` (or trigger it directly from `Alt+a`). To pick a custom model, language pair (`target_lang` / `secondary_lang`), or `keep_terms`, edit [script-opts/subtitle_ai.conf](script-opts/subtitle_ai.conf).

## Shortcuts

Press `?` inside mpv to search all keybindings, or right-click for the menu.

| Action | Key | Arabic layout |
|---|---|---|
| AI Subtitles & Sync menu | `Alt+a` | `Alt+ش` |
| Transcribe audio (Whisper) / to English | `Alt+w` / `Alt+e` | `Alt+ص` / `Alt+ث` |
| Stop active AI job | `Alt+Shift+w` | `Alt+ً` |
| Translate subtitle / fresh re-translate | `Ctrl+t` / `Ctrl+Alt+t` | `Ctrl+ف` / `Ctrl+Alt+ف` |
| Check AI provider & model status | `Ctrl+Alt+i` | `Ctrl+Alt+ه` |
| Auto-sync subtitle (`alass`) | `Alt+k` | `Alt+ن` |
| Video / Subtitle settings | `Alt+v` / `Alt+s` | `Alt+ر` / `Alt+س` |
| Auto-crop black bars | `Alt+c` | `Alt+ؤ` |
| Fast mode / Picture-in-Picture | `Ctrl+Alt+f` / `Alt+p` | — / `Alt+ح` |
| Night Mode audio (`dynaudnorm`) | `Alt+d` | `Alt+ي` |
| Skip intro/sponsor · Toggle · Undo | `Alt+j` · `Ctrl+j` · `Ctrl+z` | `Alt+ت` · `Ctrl+ت` · `Ctrl+ئ` |
| Select subtitle track / Search lines | `Y` / `Ctrl+f` | — / `Ctrl+ب` |
| Download subtitles | `Ctrl+Shift+d` | — |
| Paste & play URL/path · Open recent | `Ctrl+v` · `h` | `Ctrl+ر` · `ا` |

## Requirements

| Tool | Needed for | Arch Linux | Ubuntu / Debian | Windows (`winget`) |
|---|---|---|---|---|
| `mpv` (0.40+) | Player | `pacman -S mpv` | `apt install mpv` | `winget install shinchiro.mpv` |
| `ffmpeg` | `subtitle_ai`, `autosubsync`, `auto-crop` | `pacman -S ffmpeg` | `apt install ffmpeg` | `winget install Gyan.FFmpeg` |
| `yt-dlp` | YouTube & web streams | `pacman -S yt-dlp` | `pipx install yt-dlp` | `winget install yt-dlp.yt-dlp` |
| `curl` | APIs & `jumpskip` | `pacman -S curl` | `apt install curl` | Already in Windows 10/11 |
| `Noto Sans` + `Noto Sans Arabic` *(optional)* | Subtitle/OSD font | `pacman -S noto-fonts` | `apt install fonts-noto-core` | [Google Fonts](https://fonts.google.com/noto) |
| `wl-clipboard` / `xclip` *(Linux optional)* | `Ctrl+v` fallback | `pacman -S wl-clipboard` | `apt install wl-clipboard` | Built into mpv |
| `alass` *(optional)* | Auto-sync (`Alt+k`) | AUR `alass` or `~/.local/bin/alass` | `~/.local/bin/alass` | Put `alass.exe` in `%APPDATA%\mpv\bin\` |
| `whisper.cpp` *(optional)* | Offline Whisper fallback (`ggml-*.bin` in `models/whisper/`) | `pacman -S whisper-cpp ggml-vulkan` *(or `ggml-cuda`)* | Build `whisper-cli` | Put `whisper-cli.exe` in `%APPDATA%\mpv\bin\` |

## Local overrides

If you want machine-specific settings (like NVIDIA `hwdec=nvdec,vulkan`, 4K YouTube, or browser cookies) without touching git-tracked files, create `local.conf` next to `mpv.conf` and uncomment `# include="~~/local.conf"` at the bottom of `mpv.conf`.

## License & Credits

Suggestions, bug reports, and PRs are welcome.

My configs, `scripts/subtitle_ai/`, `scripts/autosubsync.lua`, `scripts/custom-scripts.lua`, and `srt-tools/` are under the [MIT License](LICENSE). Third-party scripts and shaders keep their original licenses:

- **Scripts:** [uosc](https://github.com/tomasklaen/uosc) (LGPL-2.1), [thumbfast](https://github.com/po5/thumbfast) (MPL-2.0), [memo](https://github.com/po5/memo) (GPL-2.0), [evafast](https://github.com/po5/evafast) (MIT), [quality-menu](https://github.com/christoph-heinrich/mpv-quality-menu) (MIT), [reload](https://github.com/4e6/mpv-reload) (MIT), [trackselect](https://github.com/po5/trackselect) (MIT), [auto-save-state](https://github.com/AN3223/dotfiles) (Unlicense), `uosc_{video,subtitle}_settings` / `uosc_screenshot` (MIT), and [mpv-jumpskip](https://github.com/JumpSkip/mpv-jumpskip) fork (MIT).
- **Shaders:** [ArtCNN](https://github.com/Artoriuz/ArtCNN) (MIT), [SSimSuperRes / SSimDownscaler](https://gist.github.com/igv) (MIT/BSD), [CfL_Prediction](https://github.com/Artoriuz/glsl-chroma-from-luma-prediction) (MIT), [Anime4K](https://github.com/bloc97/Anime4K) (MIT).
