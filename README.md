<div align="center">
  <img src="Branding/logo.png" alt="Tide" width="120">
  <h1>Tide</h1>
  <p><b>YouTube Music as a real Mac app.</b><br>Unofficial, free and open source.</p>

  <p>
    <a href="https://github.com/bonkedbythonk/tide/releases/latest"><b>Download for Mac</b></a>
    &nbsp;·&nbsp; <a href="#install">Install</a>
    &nbsp;·&nbsp; <a href="PRIVACY.md">Privacy</a>
  </p>

  <p>
    <img src="https://img.shields.io/github/v/release/bonkedbythonk/tide?style=flat-square&label=latest" alt="Latest release">
    <img src="https://img.shields.io/badge/macOS%2015%2B-Apple%20silicon-lightgrey?style=flat-square" alt="macOS 15 or later, Apple silicon">
    <img src="https://img.shields.io/badge/license-GPLv3-blue?style=flat-square" alt="GPLv3 license">
  </p>

  <img src="docs/screenshots/home.webp" alt="Tide's Home page" width="820">
</div>

## What you get

- **Your library.** Home, Search, Liked Songs, albums, playlists and artists, from your own YouTube Music account.
- **Songs that flow.** Gapless, crossfade, or Auto, which picks where to blend two songs and lines up the beats when tempos are close. Loudness is matched between songs.
- **Lyrics and video.** Synced lyrics, and a switch between the song and its music video while it plays.
- **Music that keeps going.** A song that won't play is retried, then skipped. Tide picks up where you left off and carries on with similar songs when the queue runs out.
- **Made for the keyboard.** Cmd-K finds anything; press ? for every shortcut.
- **Your look.** A wallpaper from your own image, the song's cover, or a [Pinstill](https://github.com/bonkedbythonk/pinstill) board, matched to each song's colours.

<table>
  <tr>
    <td><img src="docs/screenshots/nowplaying.webp" alt="Now Playing with synced lyrics" width="440"></td>
    <td><img src="docs/screenshots/playlist.webp" alt="A playlist" width="440"></td>
  </tr>
</table>

<sub>The screenshots use made-up songs and covers.</sub>

## Install

You need a Mac with Apple silicon and macOS 15 or later. Paste this into Terminal:

```bash
curl -fsSL https://raw.githubusercontent.com/bonkedbythonk/tide/main/Scripts/install.sh | bash
```

Run the same line again to update Tide.

On first launch Tide shows a short setup page: it downloads its player (about 95 MB)
and you sign in with Google. After that it keeps the player up to date by itself.

<details>
<summary>Rather download it yourself?</summary>

1. Get `Tide-<version>.zip` from the [latest release](https://github.com/bonkedbythonk/tide/releases/latest), unzip it and drag Tide to Applications.
2. Open Tide. macOS blocks it the first time, because Tide is not notarized by Apple.
3. Go to System Settings > Privacy & Security, scroll down and click **Open Anyway**.

</details>

## Questions

**Is this made by Google or YouTube?** No. Tide is an unofficial app that plays from
your own account on your own Mac. Using it is subject to YouTube's Terms of Service
and at your own risk; see the [disclaimer](DISCLAIMER.md).

**What happens to my sign-in?** It stays on your Mac. Tide has no server, no account of
its own and no analytics. [PRIVACY.md](PRIVACY.md) lists every site it talks to.

**What is the player it downloads?** [yt-dlp](https://github.com/yt-dlp/yt-dlp) and
[deno](https://github.com/denoland/deno), from their official GitHub releases and checked
against their checksums. If you already have them from Homebrew, Tide uses those, and you
update them with `brew upgrade yt-dlp deno`.

**A song won't play.** Reopen Tide, which also checks for a newer player. If it still
fails, Settings > Help > Playback log says why, and an
[issue](https://github.com/bonkedbythonk/tide/issues) is welcome.

**Auto says it needs ffmpeg.** Mixing on the beat uses it: `brew install ffmpeg`.
Without it, songs crossfade.

## More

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

## About

Personal project, no support promised. Building and contributing are in
[CONTRIBUTING.md](CONTRIBUTING.md). If you like it:
[ko-fi.com/bonkedbythonk](https://ko-fi.com/bonkedbythonk).

Copyright (C) 2026 Thomas. Licensed under [GPLv3](LICENSE). Tide includes
libmpv, FFmpeg and other libraries under their own licenses; see
[THIRD_PARTY_NOTICES.txt](THIRD_PARTY_NOTICES.txt), also inside the app.
