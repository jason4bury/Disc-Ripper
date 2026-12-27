# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), with versions numbered
`<major>.<minor>` and a two-digit minor (v1.00, v1.01 ... v1.10) to match the release folder names.

## [Unreleased]

## [1.04] - 2026-12-27

### Changed
- **Help** has a new look, like Download Queue Board's: buttons along the top for each topic (Getting started, Films, The queue, Music CDs and More), a big title for the page, headings in the app's colour, and lists with bullets and numbers so the steps are easier to follow. The wording is the same, just grouped into pages.

## [1.03] - 2026-12-26

### Changed
- Easier-to-see scrollbars in the light look: the scrollbar handle is now a darker shade, so it stands out from the window behind it. The dark look is unchanged.

### Fixed
- When Windows (or another program) asks Disc Ripper to close, it now closes, as if you'd pressed its X, instead of staying open. Before, the welcome window on the first start, or any other window that was open, stopped the request from getting through. A close request that comes while a window is open closes that window first (as if you'd pressed its Cancel), then asks "Close anyway?" as usual if something is being ripped or shrunk.
- When Windows shuts down or signs you out, Disc Ripper stops a rip or shrink and saves the queue and settings straight away (without asking), so that step starts again next time.

## [1.02] - 2026-12-26
### Changed
- When something goes wrong quietly behind the scenes (for example a saved TMDB key that can't be read), it's now written to the log, so it's easier to find out why. Nothing else changes in how the app works.

## [1.01] - 2026-12-25

### Changed
- **Help** now names every button: Save and start, Clear finished, Tick all, Untick all, Eject the CD when it's been ripped and the 320 kbps (plays everywhere) choice.

## [1.00] - 2026-12-21
First release.

### Added
- Films (DVD & Blu-ray) and Music CDs tabs; the right one is picked when a disc goes in (Blu-ray, DVD or audio CD), with a drive list, Read disc and Eject.
- Films: titles read with MakeMKV (longest ticked as the main feature), name from the disc label, TMDb look-up with your own key, film or TV episodes (Show - S01E01), named Film (Year)\Film (Year).mkv with extras in Other.
- Films queue: rip with MakeMKV, shrink with a HandBrakeCLI preset (or keep the MKV), move into the library; one rip and one shrink at a time, progress bars, pause, move up and down, remove; kept between runs.
- Never writes over a file (adds " (2)"); work files deleted only after a safe move; eject after ripping; a plain message when MakeMKV's key or beta has run out; free-space check.
- Music CDs: MusicBrainz Disc ID from the CD's table of contents, look-up with "Which version is yours?", Cover Art Archive cover, editable details, Add to MusicBrainz link when it isn't known. A busy MusicBrainz is asked again by itself (up to 4 tries, saying so), and GnuDB is asked too when you've put your email in Settings.
- CD ripping straight off the disc (retries, silence for unreadable bits) to MP3 with ffmpeg: 320 kbps or V0, ID3 tags, embedded cover and cover.jpg beside the MP3s, naming pattern in Settings.
- Optional "Also add to CD Catalogue", with a backup first and no duplicates.
- Open Settings links under the Films and Music notes when a folder isn't picked yet.
- Settings (stays open after Save), first-run setup, Install buttons (winget) for MakeMKV, HandBrakeCLI and ffmpeg, Help, About, Light / Dark / same as Windows, copper look and icon.
