<p align="center">
  <img src="assets/icon_mac.png" width="160" height="160" alt="Player Icon" />
</p>

<h1 align="center">Player</h1>

<p align="center">
  A lightweight macOS media player built as a native successor to QuickTime Player, with in-process MKV/WebM playback, instant scrubbing previews, MetalFX upscaling, and web streams.
</p>

<p align="center">
  <a href="https://github.com/passs0/player/releases/latest"><img src="https://img.shields.io/github/v/release/passs0/player?label=Latest%20Release&color=007AFF" alt="Latest Release" /></a>
  <img src="https://img.shields.io/badge/macOS-13.0%2B%20%7C%20Apple%20Silicon-black?logo=apple" alt="macOS 13.0+" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="MIT License" /></a>
</p>

<p align="center">
  <img src="assets/preview.png" width="640" alt="Player Welcome" />
</p>

<p align="center">
  <img src="assets/preview_playing.png" width="640" alt="Player Playback" />
</p>

---

## What it does

- **Native Apple-first playback:** Plays MP4, MOV, M4V, MKV, and WebM directly on macOS hardware without spawning `ffmpeg` or `ffprobe` for supported codecs (H.264, HEVC, VP9, hardware AV1, AAC, Opus, AC-3, E-AC-3, FLAC, MP3, PCM), falling back to `ffmpeg` only when needed.
- **Fast scrubbing with previews:** Keeps a memory-bounded local frame cache for instant scrubbing and shows a floating thumbnail preview bubble for local videos and YouTube storyboards.
- **QuickTime-style window chrome:** Opens at each video's native size and aspect ratio with a hidden titlebar, fading traffic lights (respecting Reduce Motion), Light/Dark Mode welcome screen, Liquid Glass controls, and playback speeds from `0.25×` to `4×`.
- **Web streams:** Plays HLS streams directly with adaptive quality fallback, stall recovery, and quiet background caching for smooth scrubbing and faster speeds, using `yt-dlp` only for web page URLs.
- **Super-Resolution:** Real-time Apple MetalFX upscaling with an adjustable sharpness slider.
- **Subtitles and audio:** OpenSubtitles search (`⌥⌘S`), delay controls (`G` / `H`), placement toggle (`Z`), sidecar SRT/ASS/VTT/LRC files, surround sound, dialogue enhancement, and lossless audio with cover art and a waveform bar.
- **Queue, chapters & A–B loop:** Folder and multi-file **Up Next** sidebar (`⇧⌘U`) with continuous playback, chapter markers (`⌘[` / `⌘]`) with scrubber ticks, and A–B loop (`B`).

## How it compares

| | Player | QuickTime Player | IINA | VLC | Infuse |
| :--- | :---: | :---: | :---: | :---: | :---: |
| **App size** | ~3 MB download | Built-in | ~140 MB | ~140 MB | ~80 MB |
| **Price / License** | Free (MIT) | Free | Free (GPL) | Free (GPL) | Freemium / Sub |
| **Native Apple playback path** | Yes | Yes | No (`mpv`) | No (`libvlc`) | Custom Metal |
| **In-process MKV / WebM** | Yes (native Swift) | No | Yes (`mpv`) | Yes (`libvlc`) | Yes |
| **Scrubbing previews** | Local + YouTube | No | Local only | No | Local only |
| **Web URLs (`yt-dlp`)** | Built-in | No | Built-in | Limited | No |
| **Hardware upscaling** | Apple MetalFX | No | Custom shaders | Basic | Custom |
| **OpenSubtitles search** | Built-in | No | Plugin / built-in | Extension | Built-in |
| **SMB / Plex / Jellyfin library** | No | No | No | Yes | Yes |
| **Playlists & video editing** | Playlists (Up Next) | Trim / Split | Playlists | Playlists | Library |
| **Intel Mac support** | No (Apple Silicon) | Yes | Yes | Yes | Yes |

**Where Player falls short:**
- **No library or network shares:** It plays local files, folders, and URLs; no SMB, Plex or Jellyfin browsing.
- **No video trimming:** QuickTime trims and records; Player focuses on playback.
- **Optional helpers:** Web page URLs need `yt-dlp`, and rare non-native codecs fall back to `ffmpeg`.
- **Apple Silicon, macOS 13+ only:** No Intel build.

## Install

Download **`player-v1.9.0.dmg`** from [Releases](https://github.com/passs0/player/releases/latest) and drag `Player.app` to `/Applications`.

If Gatekeeper blocks the first launch:
```zsh
xattr -cr /Applications/Player.app
```

Or build from source:
```zsh
git clone https://github.com/passs0/player.git && cd player
./build_app.sh
```

## Credits

Built with [Google Antigravity](https://antigravity.google) — 100% AI-written code and UI, steered and tested by hand.

## License

[MIT](LICENSE)
