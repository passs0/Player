<p align="center">
  <img src="assets/icon_mac.png" width="160" height="160" alt="Player Icon" />
</p>

<h1 align="center">Player</h1>

<p align="center">
  A lightweight macOS media player with QuickTime ergonomics and support for MKV, WebM, AV1, VP9, FLAC, and web streams.
</p>

<p align="center">
  <a href="https://github.com/passs0/Player/releases/latest"><img src="https://img.shields.io/github/v/release/passs0/Player?label=Latest%20Release&color=007AFF" alt="Latest Release" /></a>
  <img src="https://img.shields.io/badge/macOS-13.0%2B%20%7C%20Apple%20Silicon-black?logo=apple" alt="macOS 13.0+" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="MIT License" /></a>
</p>

<p align="center">
  <img src="assets/preview.png" width="640" alt="Player" />
</p>

---

## What it does

- **Native first:** Plays MP4 and MOV straight through AVPlayer, and remuxes MKV and WebM on the fly without re-encoding video.
- **Wide format support:** VP9, AV1, FLAC and web URLs work through ffmpeg and yt-dlp, downloaded automatically on first use.
- **Super-Resolution:** Real-time MetalFX upscaling with an adjustable sharpness slider.
- **Subtitles and audio:** OpenSubtitles search (`⌥⌘S`), delay controls (`G` / `H`), sidecar SRT, ASS and VTT files, surround sound, and lossless audio with cover art.

## How it compares

| | Player | QuickTime Player | IINA | VLC | Infuse |
| :--- | :---: | :---: | :---: | :---: | :---: |
| **App size** | ~3 MB download | Built-in | ~140 MB | ~140 MB | ~80 MB |
| **Price / License** | Free (MIT) | Free | Free (GPL) | Free (GPL) | Freemium / Sub |
| **Native `AVPlayer` path** | Yes | Yes | No (`mpv`) | No (`libvlc`) | Custom Metal |
| **MKV / WebM / VP9 / AV1** | Yes (via `ffmpeg`) | No | Yes | Yes | Yes |
| **Web URLs (`yt-dlp`)** | Built-in | No | Built-in | Limited | No |
| **Hardware upscaling** | Apple MetalFX | No | Custom shaders | Basic | Custom |
| **OpenSubtitles search** | Built-in (`MovieHash`) | No | Plugin / built-in | Extension | Built-in |
| **SMB / Plex / Jellyfin library** | No | No | No | Yes | Yes |
| **Playlists & video editing** | No | Trim / Split | Playlists | Playlists | Library |
| **Intel Mac support** | No (Apple Silicon) | Yes | Yes | Yes | Yes |

**Where Player falls short:**
- **No library or network shares:** It plays single files and URLs; no SMB, Plex or Jellyfin browsing.
- **No playlists or trimming:** QuickTime trims and records; IINA and VLC offer playlists and deeper scripting.
- **Helper download:** MKV, VP9, AV1 and web streams need ffmpeg and yt-dlp on first use.
- **Apple Silicon, macOS 13+ only:** No Intel build.

## Install

Download **`Player-v1.4.0.dmg`** from [Releases](https://github.com/passs0/Player/releases/latest) and drag `Player.app` to `/Applications`.

If Gatekeeper blocks the first launch:
```zsh
xattr -cr /Applications/Player.app
```

Or build from source:
```zsh
git clone https://github.com/passs0/Player.git && cd Player
./build_app.sh
cp -R build/Player.app /Applications/
```

## Credits

Built with [Google Antigravity](https://antigravity.google) — 100% AI-written code and UI, steered and tested by hand.

## License

[MIT](LICENSE)
