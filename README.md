<p align="center">
  <img src="assets/Disc-Ripper.png" alt="Disc Ripper icon" width="128">
</p>

# Disc Ripper

Rip DVDs, Blu-rays and music CDs: films into a tidy library, CDs into tagged MP3s.

![Version](https://img.shields.io/badge/version-v1.01-blue) ![Platform](https://img.shields.io/badge/platform-Windows-0078D6) ![PowerShell](https://img.shields.io/badge/PowerShell-5.1-5391FE) ![Licence](https://img.shields.io/badge/licence-MIT-green) ![Last commit](https://img.shields.io/github/last-commit/jason4bury/Disc-Ripper)

## ✨ Features

Disc Ripper is a PowerShell/WPF tool for ripping DVDs, Blu-rays and music CDs into a tidy film and music library. Put a disc in and it picks the right tab by itself: **Films** for a DVD or Blu-ray, **Music CDs** for a music CD.

**Films (DVD & Blu-ray)**

- **Reads the disc with MakeMKV** and lists its titles with their length, size, chapters, picture size and sound. The longest is ticked as the **Main feature**.
- **Named for Plex, Jellyfin and Emby**: a film is saved as `Films\Film (Year)\Film (Year).mkv`, extras in its `Other` folder, TV as `TV\Show\Season 01\Show - S01E01.mkv`. The name starts from the disc's label; **Look up on TMDb** fills in the proper name and year (with your own free TMDb key).
- **A queue**: each title is ripped, shrunk with HandBrakeCLI (a preset for Blu-rays and one for DVDs, or keep MakeMKV's copy as it is) and moved into place. One title rips while another shrinks, so the next disc can go in as soon as the last one is ripped. Pause, move up and down, remove; the queue is kept when you close it.
- **Safe**: a file is never written over (`" (2)"` is added), work files are deleted only once the film is safely in place, and the drive can eject by itself after ripping. If MakeMKV's key or beta has run out, it says so plainly.

**Music CDs**

- **Finds the CD on MusicBrainz** by its Disc ID (worked out from the CD's table of contents), with **Which version is yours?** when there are several, and the cover from the Cover Art Archive.
- **Busy or unknown?** If MusicBrainz is busy it's asked again by itself (up to four times). Put your email in Settings and [GnuDB](https://gnudb.org/), a second free CD list, is asked too when MusicBrainz can't help (GnuDB asks every program for an email it can reach the user at).
- **Everything can be changed**: artist, album, year, genre and each track's title and artist. Not on MusicBrainz? Type the details in, and **Add to MusicBrainz** opens the page for adding it.
- **Tagged MP3s**: each track is read straight off the CD (a scratched bit is tried again, then left as a moment of silence) and made into an MP3 with ffmpeg: 320 kbps or V0, ID3 tags and the cover inside, plus `cover.jpg` beside them.
- **Your naming pattern**, such as `{AlbumArtist}\{Album}\{Artist} - {Title}`, with a live example in Settings.
- **Also add to CD Catalogue**: if you use CD Catalogue (another Home tool), the CD can go on its list too, with a backup made first.

**Everywhere**

- **Light or dark**: Light, Dark or the same as Windows.
- **Your discs are only read**, never changed.

## 🖼️ Screenshots

![Disc Ripper Films tab](docs/screenshots/films-light.png)

![Disc Ripper Music CDs tab](docs/screenshots/music-light.png)

![Disc Ripper in the dark look](docs/screenshots/films-dark.png)

## 📋 Requirements

- Windows 10 or 11, and a DVD, Blu-ray or CD drive.
- Windows PowerShell 5.1 (built into Windows) with .NET Framework 4.7.2 or later.
- For films: [MakeMKV](https://www.makemkv.com/) (free while in beta, with its current beta key, or a bought key) and HandBrakeCLI, the command-line version of [HandBrake](https://handbrake.fr/) (free).
- For music CDs: [ffmpeg](https://ffmpeg.org/) (free).
- Disc Ripper finds them by itself in the usual places, and **Settings** has an **Install** button for each (it opens winget, Windows' own installer).
- Optional: a free [TMDb API key](https://www.themoviedb.org/settings/api) for film look-ups.
- A Blu-ray needs up to 50 GB free in the work folder while it's being ripped.

## 📦 Installation

1. Download `Disc-Ripper-v1.01.zip` from the [latest release](../../releases/latest) and unzip it wherever you like to keep it.
2. Double-click **Disc Ripper.cmd** in the unzipped folder. It makes a **Disc Ripper** shortcut there and in the Start menu, and starts the tool. From then on, use the shortcut, the Start menu or a pinned taskbar button.

Nothing is installed and no Windows settings are changed. The shortcut runs the script with PowerShell's execution policy bypassed for that run only.

**From the repo:** clone it and double-click **Start Disc Ripper.cmd**.

### Why no exe

Home tools used to ship as PS2EXE exes, and antivirus programs (ESET among them) kept flagging those exes as generic trojans by mistake. A plain script and a shortcut give the same one-click start without the false alarms, and you can read exactly what runs.

### Build a release

Double-click **Build.cmd** in the repo folder. It reads `build.json`, checks every script for syntax errors and that `$script:AppVersion` matches the newest `CHANGELOG.md` entry, runs PSScriptAnalyzer if it's installed, copies the release files into `..\Builds\Disc Ripper v<version>\`, zips that folder for the GitHub release, refreshes `..\Builds\Disc Ripper.lnk` (what the Home Launcher starts) and scans the result with ESET's command-line scanner if it's installed.

## 🚀 Usage

1. Start Disc Ripper (the shortcut, the Start menu, or **Disc Ripper.cmd**). The first time, it asks where your Films, TV and Music folders are and shows which programs it found. Skipped it? The Films and Music tabs show an **Open Settings** link until a folder is picked.
2. Put a disc in. Disc Ripper reads it and opens the right tab (or press **Read disc**, F5). With more than one drive, pick it at the top.
3. **A film**: check the ticked titles, the name and the year (**Look up on TMDb** helps), or choose **TV episodes** and type the show, season and first episode. Pick how to shrink it and press **Add to queue**. The queue does the rest; put the next disc in when a title says it's ripped.
4. **A music CD**: check the album and track names (**Which version is yours?** if there are several), untick any tracks you don't want and press **Rip CD**.
5. **Help** (F1) explains every part.

## ⚙️ Configuration

**Where settings live:** `%APPDATA%\Disc Ripper\settings.json` (folders, programs, presets, MP3 quality, naming pattern, eject choices, the GnuDB email and the look), `queue.json` (the films queue) and a log. Your TMDb key is kept encrypted for your Windows account. Rips in progress are in the work folder, `%LOCALAPPDATA%\Disc Ripper\Work` unless you choose another. Nothing is inside the repo or the `Builds\` folder, so rebuilding or updating can't touch it.

**Settings** in the app sets all of it; it stays open after **Save**. Look-ups go only to MusicBrainz, the Cover Art Archive, TMDb (if you've given a key) and GnuDB (if you've given your email, which is sent with each GnuDB look-up).

## 📝 Changelog

See [CHANGELOG.md](CHANGELOG.md).

## 📄 Licence

[MIT](LICENSE). Copyright (c) 2026 Jason Rhodes.

Only copy discs you own, for your own use, as the law where you live allows.

This product uses the TMDB API but is not endorsed or certified by TMDB. Album details and Disc IDs come from [MusicBrainz](https://musicbrainz.org/) (and [GnuDB](https://gnudb.org/), if you use it) and covers from the [Cover Art Archive](https://coverartarchive.org/). MakeMKV, HandBrake and ffmpeg are separate programs with their own licences; Disc Ripper only runs them. DVD and Blu-ray are trademarks of their owners.

Created by Jason Rhodes, built with Claude (Anthropic).
