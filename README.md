<div align="center">
  <img src="Branding/logo.png" alt="Tide" width="140">
  <h1>Tide</h1>
  <p>A fast, native Mac app for YouTube Music.</p>

  <p>
    <img src="https://img.shields.io/github/v/release/bonkedbythonk/tide?style=flat-square&label=latest" alt="Latest Release">
    <img src="https://img.shields.io/badge/platform-macOS%2015%2B-lightgrey?style=flat-square" alt="Platform">
    <img src="https://img.shields.io/badge/license-GPLv3-blue?style=flat-square" alt="License">
  </p>

  <img src="docs/screenshots/home.webp" alt="Tide home screen" width="720">
</div>

## Features

- Your YouTube Music library: Home, Search, Liked Songs, albums, playlists and artist pages.
- Plays through libmpv: gapless, crossfade or beat-matched mixes, and loudness matching.
- A song that won't play gets a fresh link, then is skipped; music carries on when the internet is back.
- Switch between the song and its music video without the audio stopping.
- Picks up where you left off, and keeps going with similar songs when the queue runs out.
- Synced lyrics, a command palette (Cmd-K) and keyboard shortcuts for everything (press ?).
- Wallpapers from your own image, the song's cover, or a [Pinstill](https://github.com/bonkedbythonk/pinstill) board, matched to each song's colours.

## Screenshots

<table>
  <tr>
    <td><img src="docs/screenshots/playlist.webp" alt="A playlist" width="440"></td>
    <td><img src="docs/screenshots/nowplaying.webp" alt="Now Playing with synced lyrics" width="440"></td>
  </tr>
</table>

<img src="docs/screenshots/settings.webp" alt="Settings" width="440">

The screenshots use made-up songs and covers (`Scripts/demo.sh`).

## Install

**Mac** (Apple silicon, macOS 15 or later). Paste into Terminal:

```bash
curl -fsSL https://raw.githubusercontent.com/bonkedbythonk/tide/main/Scripts/install.sh | bash
```

Run the same line again to update. It also installs yt-dlp through
[Homebrew](https://brew.sh), which Tide plays through. Sign in with your Google
account on first launch.

<details>
<summary>Install by hand</summary>

Run `brew install yt-dlp deno`, then download `Tide-<version>.zip` from
[Releases](https://github.com/bonkedbythonk/tide/releases), unzip it and drag
Tide to Applications. The app is not notarized, so macOS blocks the first
launch: go to System Settings > Privacy & Security and click **Open Anyway**,
or run `xattr -dr com.apple.quarantine /Applications/Tide.app`.

</details>

Keep yt-dlp current with `brew upgrade yt-dlp`; most playback failures are an
outdated yt-dlp.

<details>
<summary>Build from source</summary>

```bash
git clone https://github.com/bonkedbythonk/tide.git
cd tide
./run.sh --install
```

This builds a release binary and puts `Tide.app` in Applications. Needs the
Xcode command line tools.

</details>

<details>
<summary>Apple TV</summary>

Tide on Apple TV plays through Tide on your Mac, over your home network, so you
need both.

1. Build and open the Mac app from source (above), then in Settings turn on
   "Let Tide on Apple TV play through this Mac".
2. Open `TV/TideTV.xcodeproj` in Xcode. Under Signing & Capabilities pick your
   own team (a free Apple ID works) and change the bundle identifier to
   something of your own, such as `com.yourname.tide.tv`.
3. Pair the Apple TV with Xcode (Window > Devices and Simulators), pick it as
   the run destination and press Run.
4. The first time, enter the code from Tide's Settings on the Mac on the TV.

With a free Apple ID the app stops opening after 7 days; press Run again to
renew it. Keep the Mac awake while you listen.

</details>

## Disclaimer

Tide is an unofficial client, not made by or affiliated with Google or YouTube. It
plays music from your own YouTube Music account, through your own sign-in, on your
own machine. More in [DISCLAIMER.md](DISCLAIMER.md) and [PRIVACY.md](PRIVACY.md).

Personal project, no support promised. Building and contributing are in
[CONTRIBUTING.md](CONTRIBUTING.md). If you like it:
[ko-fi.com/bonkedbythonk](https://ko-fi.com/bonkedbythonk).

Copyright (C) 2026 Thomas. Licensed under [GPLv3](LICENSE). Tide includes
libmpv, FFmpeg and other libraries under their own licenses; see
[THIRD_PARTY_NOTICES.txt](THIRD_PARTY_NOTICES.txt), also inside the app.
