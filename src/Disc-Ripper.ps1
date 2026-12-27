<#
.SYNOPSIS
    Disc Ripper - Rip DVDs, Blu-rays and music CDs: films into a tidy library, CDs into tagged MP3s.

.DESCRIPTION
    PowerShell/WPF tool for ripping DVDs, Blu-rays and music CDs into a tidy film and music library.

    Two tabs. Films (DVD & Blu-ray) reads the disc with MakeMKV, ticks the main feature, looks the film
    up on TMDb (optional, free key) and queues it: each title is ripped to MKV with MakeMKV, shrunk
    with HandBrakeCLI and moved into the Films folder as "Film (Year)\Film (Year).mkv" (or the TV
    folder as "Show\Season 01\Show - S01E01.mkv"). The next disc can be ripped while the last one
    shrinks. Music CDs reads the CD's table of contents, works out its MusicBrainz Disc ID, looks it
    up on MusicBrainz, then reads each track straight off the CD and makes tagged MP3s (with the cover
    from the Cover Art Archive) with ffmpeg. When a disc goes in, the right tab is picked for it.

    Project layout (house style):
        <project>\Source\               the git repo (this script is in Source\src\)
        <project>\Source\assets\        icon (.ico) and logo (.png)
        <project>\Builds\               "Disc Ripper v<version>\" release folders, their zips and
                                        "Disc Ripper.lnk", made by Build.cmd (no exe)
    Settings and data: %APPDATA%\Disc Ripper

.NOTES
    Author:    Jason Rhodes
    Copyright: (c) 2026 Jason Rhodes - MIT licence (see LICENSE)
    Version:   see $script:AppVersion below and CHANGELOG.md
    Runs in Windows PowerShell 5.1 on an STA thread (WPF needs it).
#>

#Requires -Version 5.1

$ErrorActionPreference = 'Stop'

# The version lives here and in CHANGELOG.md; Build.cmd stops if they disagree.
# Two-digit minor: 1.00, 1.01 ... 1.10. The release folder is "Disc Ripper v<version>".
$script:AppName     = 'Disc Ripper'
$script:AppVersion  = '1.04'
$script:Description = 'PowerShell/WPF tool for ripping DVDs, Blu-rays and music CDs into a tidy film and music library'
$script:Copyright   = 'Copyright (c) 2026 Jason Rhodes'
$script:RepoUrl     = 'https://github.com/jason4bury/Disc-Ripper'
$script:IsPrivate   = $false   # private tools keep their data in <project>\Data, inside the vault
$script:AppId       = 'jason4bury.Disc-Ripper'   # taskbar ID; the shortcut made by New-DiscRipperShortcut.ps1 uses the same one

# The app's one colour, fixed at build time (no colour setting in the app). Change it here only;
# the light and dark shades are worked out from it. tools\Make-Icon.ps1 reads it to draw the icon.
$script:AccentColour = '#B87333'   # Copper (chosen at build time; no colour setting in the app)
$script:FillColour   = '#8E5420'   # a touch deeper, behind white text: 6.1:1, easy to read

# MusicBrainz asks every program to say who it is (https://musicbrainz.org/doc/MusicBrainz_API/Rate_Limiting).
$script:UserAgent = "DiscRipper/$($script:AppVersion) ( https://github.com/jason4bury/Disc-Ripper )"

# ---------------------------------------------------------------------------
#  Where is everything? No exe: this script runs from Source\src\ (while
#  developing) or from a release folder, Builds\Disc Ripper v<version>\ (or
#  wherever the release zip was unpacked), with assets\ beside it.
# ---------------------------------------------------------------------------
# WPF needs an STA thread. Started any other way, restart in Windows PowerShell with -STA.
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA' -and $env:DR_LIBRARY_ONLY -ne '1') {
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    Start-Process -FilePath $ps -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-WindowStyle', 'Hidden', '-File', "`"$PSCommandPath`"")
    return
}

# One taskbar button with the tool's own icon (not PowerShell's), and pinning it pins the tool.
if ($env:DR_LIBRARY_ONLY -ne '1') {
    try {
        Add-Type -Namespace 'HomeTool' -Name 'Shell' -MemberDefinition '[DllImport("shell32.dll", CharSet = CharSet.Unicode)] public static extern int SetCurrentProcessExplicitAppUserModelID(string appId);'
        [void][HomeTool.Shell]::SetCurrentProcessExplicitAppUserModelID($script:AppId)
    } catch { Write-Verbose "No taskbar ID: $($_.Exception.Message)" }
}

$script:ProgramDir = Split-Path -Parent $PSCommandPath
$script:AssetsDir  = @((Join-Path $script:ProgramDir 'assets'), (Join-Path (Split-Path -Parent $script:ProgramDir) 'assets')) |
    Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $script:AssetsDir) { $script:AssetsDir = Join-Path $script:ProgramDir 'assets' }

function Get-DataDir {
    <# Public tools: %APPDATA%\<App Name>. Never inside Source\ (keeps personal data out of git) or a
       release folder (each version has its own). DR_DATA_DIR overrides it (for tests). #>
    if ($env:DR_DATA_DIR) { return $env:DR_DATA_DIR }
    if (-not $script:IsPrivate) { return (Join-Path $env:APPDATA $script:AppName) }
    $up = Split-Path -Parent $script:ProgramDir
    if (@('Source', 'Builds') -contains (Split-Path -Leaf $up)) { return (Join-Path (Split-Path -Parent $up) 'Data') }
    return (Join-Path $script:ProgramDir 'Data')
}
$script:DataDir      = Get-DataDir
$script:SettingsPath = Join-Path $script:DataDir 'settings.json'
$script:QueuePath    = Join-Path $script:DataDir 'queue.json'
$script:LogPath      = Join-Path $script:DataDir "$($script:AppName).log"
if (-not (Test-Path -LiteralPath $script:DataDir)) { New-Item -ItemType Directory -Path $script:DataDir -Force | Out-Null }

# ---------------------------------------------------------------------------
#  The engine (C#, so ripping, shrinking and reading CDs run in the background
#  and the window stays responsive): file names, reading MakeMKV's and
#  HandBrake's output, the MusicBrainz Disc ID, reading audio CDs sector by
#  sector, and the films queue. tools\Test-Engine.ps1 tests this same text.
# ---------------------------------------------------------------------------
$script:EngineSource = @'
using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using Microsoft.Win32.SafeHandles;

namespace DiscRip {

    public class Bindable : INotifyPropertyChanged {
        public event PropertyChangedEventHandler PropertyChanged;
        protected void Changed(string name) { var h = PropertyChanged; if (h != null) h(this, new PropertyChangedEventArgs(name)); }
    }

    // -----------------------------------------------------------------------
    //  File and folder names: safe on Windows, Plex/Jellyfin style, never
    //  overwriting a file that's already there.
    // -----------------------------------------------------------------------
    public static class Names {
        static readonly string[] Reserved = { "CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
                                              "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9" };

        // One file or folder name: characters Windows won't take are swapped for close ones
        // (a colon becomes " -", a slash "-", a double quote a single one), the rest dropped.
        public static string Clean(string s) {
            if (s == null) s = "";
            var sb = new StringBuilder();
            foreach (char c in s.Normalize(NormalizationForm.FormC)) {
                if (c < 32) { sb.Append(' '); continue; }
                switch (c) {
                    case ':': sb.Append(" - "); break;
                    case '/': case '\\': case '|': sb.Append('-'); break;
                    case '"': sb.Append('\''); break;
                    case '<': case '>': case '*': case '?': break;
                    default: sb.Append(c); break;
                }
            }
            string r = Regex.Replace(sb.ToString(), @"\s+", " ");
            r = Regex.Replace(r, @"\s+-\s+-\s+", " - ").Trim();
            r = r.TrimEnd('.', ' ').TrimStart(' ');
            if (r.Length == 0) return "Untitled";
            string stem = r.Split('.')[0].ToUpperInvariant();
            if (Array.IndexOf(Reserved, stem) >= 0) r = "_" + r;
            if (r.Length > 120) r = r.Substring(0, 120).TrimEnd('.', ' ');
            return r;
        }

        // "Film (Year)" or "Film" when the year isn't known.
        public static string FilmName(string title, string year) {
            string t = Clean(title);
            string y = (year ?? "").Trim();
            return Regex.IsMatch(y, @"^\d{4}$") ? t + " (" + y + ")" : t;
        }

        // <Films folder>\Film (Year)\Film (Year).mkv
        public static string Film(string root, string title, string year) {
            string n = FilmName(title, year);
            return Path.Combine(root, n, n + ".mkv");
        }

        // An extra from the same disc: <Films folder>\Film (Year)\Other\<name>.mkv (Plex and Jellyfin both read "Other").
        public static string Extra(string root, string title, string year, string name) {
            return Path.Combine(root, FilmName(title, year), "Other", Clean(name) + ".mkv");
        }

        // <TV folder>\Show\Season 01\Show - S01E01.mkv
        public static string Tv(string root, string show, int season, int episode) {
            string s = Clean(show);
            return Path.Combine(root, s, "Season " + season.ToString("00"), string.Format("{0} - S{1:00}E{2:00}.mkv", s, season, episode));
        }

        // The path itself if nothing is there, else "name (2).ext", "name (3).ext" ...
        public static string Free(string path) {
            if (!File.Exists(path) && !Directory.Exists(path)) return path;
            string dir = Path.GetDirectoryName(path), stem = Path.GetFileNameWithoutExtension(path), ext = Path.GetExtension(path);
            for (int n = 2; n < 1000; n++) {
                string p = Path.Combine(dir, stem + " (" + n + ")" + ext);
                if (!File.Exists(p) && !Directory.Exists(p)) return p;
            }
            throw new IOException("Too many files named " + stem + " already.");
        }

        // A music file's path from the naming pattern, such as "{AlbumArtist}\{Album}\{Artist} - {Title}".
        // Fields: {AlbumArtist} {Artist} {Album} {Year} {Track} (01) {Disc} {Title} {Genre}.
        // Empty fields leave no empty brackets or dangling dashes behind.
        public static string Music(string root, string pattern, IDictionary<string, string> values) {
            if (string.IsNullOrWhiteSpace(pattern)) pattern = @"{AlbumArtist}\{Album}\{Artist} - {Title}";
            var parts = new List<string>();
            foreach (string seg in pattern.Replace('/', '\\').Split('\\')) {
                string s = Regex.Replace(seg, @"\{(\w+)\}", m => {
                    string v;
                    if (values != null && values.TryGetValue(m.Groups[1].Value, out v) && v != null) return v.Replace('\\', '-').Replace('/', '-');
                    return "";
                });
                s = Regex.Replace(s, @"\(\s*\)|\[\s*\]", "");
                s = Regex.Replace(s, @"^\s*[-.]\s*|\s*-\s*$", "");
                s = Regex.Replace(s, @"\s+-\s+-\s+", " - ").Trim();
                if (s.Length == 0) continue;
                parts.Add(Clean(s));
            }
            if (parts.Count == 0) parts.Add("Untitled");
            string rel = string.Join("\\", parts.ToArray());
            return Path.Combine(root, rel + ".mp3");
        }

        // A film name from a disc's volume label: "THE_LONG_VOYAGE_HOME_D1" -> "The Long Voyage Home".
        public static string FromLabel(string label) {
            if (string.IsNullOrWhiteSpace(label)) return "";
            string s = label.Replace('_', ' ').Replace('.', ' ').Trim();
            s = Regex.Replace(s, @"(?i)\b(DISC|DISK|D)\s*\d+\b|\b(BLU\s*RAY|BLURAY|BD|DVD|WS|FS|PAL|NTSC|UHD|4K|R\d|SE|CE|NEW)\b", " ");
            s = Regex.Replace(s, @"\s+", " ").Trim();
            if (s.Length == 0) return "";
            var ti = CultureInfo.GetCultureInfo("en-GB").TextInfo;
            string[] small = { "a", "an", "and", "as", "at", "but", "by", "for", "in", "of", "on", "or", "the", "to", "vs" };
            var words = ti.ToLower(s).Split(' ');
            for (int i = 0; i < words.Length; i++) {
                if (i > 0 && Array.IndexOf(small, words[i]) >= 0) continue;
                if (words[i].Length > 0) words[i] = char.ToUpper(words[i][0]) + words[i].Substring(1);
            }
            return string.Join(" ", words);
        }
    }

    // -----------------------------------------------------------------------
    //  Disc type from what's on it.
    // -----------------------------------------------------------------------
    public static class DiscType {
        // root: the drive's root folder. audioTracks: how many audio tracks its table of contents lists (0 if not read).
        public static string Detect(string root, int audioTracks) {
            try {
                if (!string.IsNullOrEmpty(root)) {
                    if (Directory.Exists(Path.Combine(root, "BDMV"))) return "bluray";
                    if (Directory.Exists(Path.Combine(root, "VIDEO_TS"))) return "dvd";
                }
            } catch (Exception) { /* the disc can't be looked at: decided from its tracks */ }
            if (audioTracks > 0) return "audio";
            return "data";
        }
        public static string Describe(string type) {
            switch (type) {
                case "bluray": return "Blu-ray";
                case "dvd": return "DVD";
                case "audio": return "Music CD";
                case "data": return "Data disc";
                default: return "Disc";
            }
        }
    }

    // -----------------------------------------------------------------------
    //  MakeMKV's robot output (makemkvcon -r): drives, the disc and its titles.
    // -----------------------------------------------------------------------
    public class TitleInfo : Bindable {
        public int Index { get; set; }
        public string Name { get; set; }
        public string Length { get; set; }
        public double Seconds { get; set; }
        public long Bytes { get; set; }
        public string Size { get; set; }
        public int Chapters { get; set; }
        public string Source { get; set; }
        public string Output { get; set; }
        public string Video { get; set; }
        public string Audio { get; set; }
        public string ChaptersText { get { return Chapters > 0 ? Chapters.ToString() : ""; } }
        public string Label { get { return "Title " + (Index + 1).ToString("00"); } }
        bool main, picked;
        public bool Main { get { return main; } set { main = value; Changed("Main"); Changed("MainVisible"); } }
        public string MainVisible { get { return main ? "Visible" : "Collapsed"; } }
        public bool Picked { get { return picked; } set { picked = value; Changed("Picked"); } }
    }

    public class DriveEntry {
        public int Index { get; set; }
        public string Letter { get; set; }
        public string DriveName { get; set; }
        public string DiscName { get; set; }
        public bool HasDisc { get; set; }
    }

    public class DiscInfo {
        public string Name = "";
        public string Kind = "";
        public string Volume = "";
        public List<TitleInfo> Titles = new List<TitleInfo>();
        public List<DriveEntry> Drives = new List<DriveEntry>();
        public List<string> Messages = new List<string>();
        public bool KeyExpired;
        public string ExpiredText = "";

        public static string[] Fields(string rest) {
            // Comma-separated values; strings in double quotes, with \" and \\ inside.
            var list = new List<string>();
            var sb = new StringBuilder();
            bool q = false;
            for (int i = 0; i < rest.Length; i++) {
                char c = rest[i];
                if (q) {
                    if (c == '\\' && i + 1 < rest.Length && (rest[i + 1] == '"' || rest[i + 1] == '\\')) { sb.Append(rest[++i]); }
                    else if (c == '"') q = false;
                    else sb.Append(c);
                } else if (c == '"') q = true;
                else if (c == ',') { list.Add(sb.ToString()); sb.Length = 0; }
                else sb.Append(c);
            }
            list.Add(sb.ToString());
            return list.ToArray();
        }

        static bool Expired(string text) {
            return Regex.IsMatch(text ?? "", @"(?i)too old|has expired|evaluation period|registration key|beta key");
        }

        public static DiscInfo Parse(string text) {
            var d = new DiscInfo();
            var titles = new SortedDictionary<int, TitleInfo>();
            foreach (string raw in (text ?? "").Split('\n')) {
                string line = raw.TrimEnd('\r');
                int colon = line.IndexOf(':');
                if (colon < 3) continue;
                string tag = line.Substring(0, colon), rest = line.Substring(colon + 1);
                string[] f = Fields(rest);
                int a, b;
                switch (tag) {
                    case "DRV":
                        if (f.Length >= 7 && int.TryParse(f[0], out a) && int.TryParse(f[1], out b) && b != 256 && f[6].Length > 0)
                            d.Drives.Add(new DriveEntry { Index = a, HasDisc = b == 2, DriveName = f[4], DiscName = f[5], Letter = f[6].TrimEnd('\\').ToUpperInvariant() });
                        break;
                    case "MSG":
                        if (f.Length >= 4) {
                            d.Messages.Add(f[3]);
                            int code; int.TryParse(f[0], out code);
                            if (code == 5021 || code == 5095 || Expired(f[3])) { d.KeyExpired = true; if (d.ExpiredText.Length == 0) d.ExpiredText = f[3]; }
                        }
                        break;
                    case "CINFO":
                        if (f.Length >= 3 && int.TryParse(f[0], out a)) {
                            if (a == 1) d.Kind = f[2];
                            else if (a == 2) d.Name = f[2];
                            else if (a == 32) d.Volume = f[2];
                        }
                        break;
                    case "TINFO":
                        if (f.Length >= 4 && int.TryParse(f[0], out a) && int.TryParse(f[1], out b)) {
                            TitleInfo t;
                            if (!titles.TryGetValue(a, out t)) { t = new TitleInfo { Index = a, Name = "", Length = "", Size = "", Source = "", Output = "", Video = "", Audio = "" }; titles[a] = t; }
                            string v = f[3];
                            switch (b) {
                                case 2: t.Name = v; break;
                                case 8: int ch; if (int.TryParse(v, out ch)) t.Chapters = ch; break;
                                case 9: t.Length = v; t.Seconds = ToSeconds(v); break;
                                case 10: t.Size = v; break;
                                case 11: long by; if (long.TryParse(v, out by)) t.Bytes = by; break;
                                case 16: t.Source = v; break;
                                case 27: t.Output = v; break;
                            }
                        }
                        break;
                    case "SINFO":
                        // SINFO:title,stream,code,id,"value": 19 = video size; 2/3/4 language of an audio stream.
                        if (f.Length >= 5 && int.TryParse(f[0], out a) && int.TryParse(f[2], out b)) {
                            TitleInfo t;
                            if (titles.TryGetValue(a, out t)) {
                                if (b == 19 && t.Video.Length == 0) t.Video = f[4];
                                if (b == 4 && f[4].Length > 0 && t.Audio.Split(',').Length < 4 && !t.Audio.Contains(f[4])) t.Audio = t.Audio.Length > 0 ? t.Audio + ", " + f[4] : f[4];
                            }
                        }
                        break;
                }
            }
            d.Titles.AddRange(titles.Values);
            MarkMain(d.Titles);
            return d;
        }

        // The main feature: the longest title (the biggest one when two are the same length).
        public static void MarkMain(IList<TitleInfo> titles) {
            TitleInfo best = null;
            foreach (var t in titles) {
                t.Main = false;
                if (best == null || t.Seconds > best.Seconds + 1 || (Math.Abs(t.Seconds - best.Seconds) <= 1 && t.Bytes > best.Bytes)) best = t;
            }
            if (best != null) { best.Main = true; best.Picked = true; }
        }

        public static double ToSeconds(string hms) {
            double total = 0;
            foreach (string p in (hms ?? "").Trim().Split(':')) { double n; if (!double.TryParse(p, NumberStyles.Float, CultureInfo.InvariantCulture, out n)) return 0; total = total * 60 + n; }
            return total;
        }

        public static int DriveIndex(string text, string letter) {
            var d = Parse(text);
            string want = (letter ?? "").TrimEnd('\\', ':').ToUpperInvariant() + ":";
            foreach (var e in d.Drives) if (e.Letter == want) return e.Index;
            return -1;
        }
    }

    // -----------------------------------------------------------------------
    //  Progress lines.
    // -----------------------------------------------------------------------
    public static class Progress {
        // MakeMKV: "PRGV:current,total,max" -> total as a percentage.
        public static double MakeMkv(string line) {
            if (line == null || !line.StartsWith("PRGV:")) return -1;
            string[] f = line.Substring(5).Split(',');
            double tot, max;
            if (f.Length < 3 || !double.TryParse(f[1], NumberStyles.Float, CultureInfo.InvariantCulture, out tot) || !double.TryParse(f[2], NumberStyles.Float, CultureInfo.InvariantCulture, out max) || max <= 0) return -1;
            return Math.Max(0, Math.Min(100, 100.0 * tot / max));
        }

        // HandBrakeCLI: "Encoding: task 1 of 1, 45.67 % (123.45 fps, avg 120.00 fps, ETA 00h12m34s)".
        public static double HandBrake(string line, out string eta) {
            eta = "";
            if (line == null) return -1;
            var m = Regex.Match(line, @"Encoding:\s*task\s*(\d+)\s*of\s*(\d+),\s*([\d.]+)\s*%(?:.*?ETA\s*(\d+)h(\d+)m(\d+)s)?");
            if (!m.Success) return -1;
            double pc = double.Parse(m.Groups[3].Value, CultureInfo.InvariantCulture);
            int task = int.Parse(m.Groups[1].Value), tasks = int.Parse(m.Groups[2].Value);
            if (tasks > 1) pc = ((task - 1) * 100.0 + pc) / tasks;
            if (m.Groups[4].Success) {
                int h = int.Parse(m.Groups[4].Value), mi = int.Parse(m.Groups[5].Value);
                eta = h > 0 ? string.Format("{0}h {1:00}m left", h, mi) : string.Format("{0} min left", Math.Max(1, mi));
            }
            return Math.Max(0, Math.Min(100, pc));
        }
    }

    // -----------------------------------------------------------------------
    //  Command-line arguments, quoted the way Windows programs read them.
    // -----------------------------------------------------------------------
    public static class Args {
        public static string Quote(string s) {
            if (s == null) s = "";
            if (s.Length > 0 && s.IndexOfAny(new[] { ' ', '\t', '"' }) < 0) return s;
            var sb = new StringBuilder("\"");
            int slashes = 0;
            foreach (char c in s) {
                if (c == '\\') { slashes++; continue; }
                if (c == '"') { sb.Append('\\', slashes * 2 + 1); sb.Append('"'); }
                else { sb.Append('\\', slashes); sb.Append(c); }
                slashes = 0;
            }
            sb.Append('\\', slashes * 2);
            sb.Append('"');
            return sb.ToString();
        }
    }

    // -----------------------------------------------------------------------
    //  Audio CDs: the table of contents, the MusicBrainz Disc ID, reading the
    //  music straight off the disc (IOCTL_CDROM_RAW_READ) and ejecting.
    // -----------------------------------------------------------------------
    public class Toc {
        public int First, Last;           // the music tracks (an enhanced CD's data track left out)
        public int LeadOut;               // where the music ends, in frames (75 a second, counting the 2-second lead-in)
        public int[] Offsets = new int[100];
        public bool[] IsData = new bool[100];
        public int DataTrack;             // an enhanced CD's data track (CDDB counts it), else 0
        public int FullLeadOut;           // the real lead-out, after any data track (CDDB uses it)
        public int Tracks { get { return Last - First + 1; } }
        public int Sectors(int track) { return (track < Last ? Offsets[track + 1] : LeadOut) - Offsets[track]; }
        public double Seconds(int track) { return Sectors(track) / 75.0; }

        // MusicBrainz Disc ID: SHA-1 of the first and last track, the lead-out and 99 offsets, in hex,
        // then Base64 with + / = swapped for . _ - (https://musicbrainz.org/doc/Disc_ID_Calculation).
        public string DiscId() {
            var sb = new StringBuilder();
            sb.Append(First.ToString("X2")).Append(Last.ToString("X2")).Append(LeadOut.ToString("X8"));
            for (int t = 1; t <= 99; t++) sb.Append((t >= First && t <= Last ? Offsets[t] : 0).ToString("X8"));
            using (var sha = SHA1.Create()) {
                return Convert.ToBase64String(sha.ComputeHash(Encoding.ASCII.GetBytes(sb.ToString()))).Replace('+', '.').Replace('/', '_').Replace('=', '-');
            }
        }
        // "first+last+leadout+offset1+offset2..." for MusicBrainz' fuzzy look-up and the Add to MusicBrainz page.
        public string TocString() {
            var p = new List<string> { First.ToString(), Last.ToString(), LeadOut.ToString() };
            for (int t = First; t <= Last; t++) p.Add(Offsets[t].ToString());
            return string.Join("+", p.ToArray());
        }

        // CDDB / GnuDB disc ID (8 hex figures): the digit sums of each track's start in seconds, the
        // playing time and the track count, every track counted (an enhanced CD's data track too).
        int CddbLeadOut { get { return FullLeadOut > 0 ? FullLeadOut : LeadOut; } }
        List<int> CddbOffsets() {
            var l = new List<int>();
            int last = DataTrack > 0 ? DataTrack : Last;
            for (int t = First; t <= last; t++) l.Add(Offsets[t]);
            return l;
        }
        static int DigitSum(int n) { int s = 0; while (n > 0) { s += n % 10; n /= 10; } return s; }
        public string CddbId() {
            var o = CddbOffsets();
            int n = 0; foreach (var x in o) n += DigitSum(x / 75);
            int t = CddbLeadOut / 75 - o[0] / 75;
            return (((uint)(n % 255) << 24) | ((uint)t << 8) | (uint)o.Count).ToString("x8");
        }
        // "discid count offset1 offset2 ... seconds", what a CDDB query asks with.
        public string CddbQuery() {
            var o = CddbOffsets();
            return CddbId() + " " + o.Count + " " + string.Join(" ", o.Select(x => x.ToString()).ToArray()) + " " + (CddbLeadOut / 75);
        }
        public static Toc FromString(string toc) {
            var n = toc.Split('+', ' ').Where(x => x.Length > 0).Select(int.Parse).ToArray();
            var r = new Toc { First = n[0], Last = n[1], LeadOut = n[2] };
            for (int t = r.First; t <= r.Last; t++) r.Offsets[t] = n[3 + t - r.First];
            return r;
        }
        // From the CDROM_TOC structure Windows gives back.
        public static Toc FromBytes(byte[] b) {
            var r = new Toc { First = b[2], Last = b[3] };
            if (r.Last < r.First || r.Last > 99) throw new InvalidDataException("The disc has no tracks that can be read.");
            int lead = 0;
            for (int n = 0; n <= r.Last - r.First + 1; n++) {
                int p = 4 + 8 * n;
                int t = b[p + 2];
                int off = (b[p + 5] * 60 + b[p + 6]) * 75 + b[p + 7];
                bool data = (b[p + 1] & 0x04) != 0;
                if (t == 0xAA) lead = off;
                else if (t >= 1 && t <= 99) { r.Offsets[t] = off; r.IsData[t] = data; }
            }
            r.LeadOut = lead; r.FullLeadOut = lead;
            // An enhanced CD ends with a data track: the music ends 11,400 frames before it (as MusicBrainz counts it).
            if (r.Last > r.First && r.IsData[r.Last]) { r.DataTrack = r.Last; r.LeadOut = r.Offsets[r.Last] - 11400; r.Last--; }
            int audio = 0;
            for (int t = r.First; t <= r.Last; t++) if (!r.IsData[t]) audio++;
            if (audio == 0) throw new InvalidDataException("This is a data disc, not a music CD.");
            return r;
        }
    }

    public static class CdDrive {
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool DeviceIoControl(SafeFileHandle h, uint code, IntPtr inBuf, uint inSize, IntPtr outBuf, uint outSize, out uint returned, IntPtr overlapped);

        const uint IOCTL_CDROM_READ_TOC = 0x00024000, IOCTL_CDROM_RAW_READ = 0x0002403E, IOCTL_STORAGE_EJECT_MEDIA = 0x002D4808, IOCTL_STORAGE_LOAD_MEDIA = 0x002D480C;
        public const int SectorBytes = 2352, SectorsPerRead = 20;

        public static SafeFileHandle Open(string letter) {
            var h = CreateFile(@"\\.\" + letter.TrimEnd('\\', ':') + ":", 0x80000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
            if (h.IsInvalid) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            return h;
        }

        public static Toc ReadToc(string letter) {
            using (var h = Open(letter)) {
                IntPtr buf = Marshal.AllocHGlobal(804);
                try {
                    uint got;
                    if (!DeviceIoControl(h, IOCTL_CDROM_READ_TOC, IntPtr.Zero, 0, buf, 804, out got, IntPtr.Zero)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
                    var b = new byte[804];
                    Marshal.Copy(buf, b, 0, 804);
                    return Toc.FromBytes(b);
                } finally { Marshal.FreeHGlobal(buf); }
            }
        }

        // Reads count sectors of music starting at lba (frames - 150) into buffer. False if the drive refused.
        public static bool ReadRaw(SafeFileHandle h, int lba, int count, byte[] buffer) {
            IntPtr inBuf = Marshal.AllocHGlobal(16), outBuf = Marshal.AllocHGlobal(count * SectorBytes);
            try {
                Marshal.WriteInt64(inBuf, 0, (long)lba * 2048);   // DiskOffset, in 2,048-byte units
                Marshal.WriteInt32(inBuf, 8, count);              // SectorCount
                Marshal.WriteInt32(inBuf, 12, 2);                 // TrackMode: CDDA
                uint got;
                if (!DeviceIoControl(h, IOCTL_CDROM_RAW_READ, inBuf, 16, outBuf, (uint)(count * SectorBytes), out got, IntPtr.Zero)) return false;
                Marshal.Copy(outBuf, buffer, 0, count * SectorBytes);
                return true;
            } finally { Marshal.FreeHGlobal(inBuf); Marshal.FreeHGlobal(outBuf); }
        }

        public static void Eject(string letter) {
            using (var h = Open(letter)) {
                uint got;
                if (!DeviceIoControl(h, IOCTL_STORAGE_EJECT_MEDIA, IntPtr.Zero, 0, IntPtr.Zero, 0, out got, IntPtr.Zero)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            }
        }
    }

    public static class Wav {
        public static void WriteHeader(Stream s, long dataBytes) {
            var w = new BinaryWriter(s);
            w.Write(Encoding.ASCII.GetBytes("RIFF")); w.Write((int)(36 + dataBytes)); w.Write(Encoding.ASCII.GetBytes("WAVE"));
            w.Write(Encoding.ASCII.GetBytes("fmt ")); w.Write(16); w.Write((short)1); w.Write((short)2); w.Write(44100); w.Write(44100 * 4); w.Write((short)4); w.Write((short)16);
            w.Write(Encoding.ASCII.GetBytes("data")); w.Write((int)dataBytes);
            w.Flush();
        }
    }

    // -----------------------------------------------------------------------
    //  Music CD ripping: each track read to a WAV in the work folder, then made
    //  into an MP3 by ffmpeg (tags, cover) while the next track is read.
    // -----------------------------------------------------------------------
    public class TrackRow : Bindable {
        public int Number { get; set; }
        public double Seconds { get; set; }
        public string Length { get { return string.Format("{0}:{1:00}", (int)Seconds / 60, (int)Seconds % 60); } }
        string title = "", artist = "", status = "";
        bool picked = true;
        public string Title { get { return title; } set { title = value ?? ""; Changed("Title"); } }
        public string Artist { get { return artist; } set { artist = value ?? ""; Changed("Artist"); } }
        public bool Picked { get { return picked; } set { picked = value; Changed("Picked"); } }
        public string Status { get { return status; } set { status = value ?? ""; Changed("Status"); } }
        public string NumberText { get { return Number.ToString("00"); } }
    }

    public class CdTrackJob {
        public int Number;
        public string Title = "", Artist = "", OutPath = "", Status = "", Final = "";
        public bool Done, Failed;
        public int BadSectors;
    }

    public class CdRipJob {
        public string Letter = "", WorkDir = "", Ffmpeg = "", Quality = "320", AlbumArtist = "", Album = "", Year = "", Genre = "", Cover = "", DiscText = "", MbAlbumId = "";
        public Toc Toc;
        public List<CdTrackJob> Tracks = new List<CdTrackJob>();
        public volatile bool Cancel, Finished;
        public volatile int Current;              // the track being read (0 when none)
        public double Percent;                    // the whole CD
        public double TrackPercent;
        public string Error = "";
        public DateTime Started;
        public int TotalTracks;
        Thread thread;
        Process encoder; CdTrackJob encoding; string encodingWav; StringBuilder encoderErr;

        public void Start() {
            Started = DateTime.Now;
            thread = new Thread(Run) { IsBackground = true, Name = "CD rip" };
            thread.Start();
        }

        void Run() {
            try {
                Directory.CreateDirectory(WorkDir);
                long totalSectors = 0, doneSectors = 0;
                foreach (var t in Tracks) totalSectors += Toc.Sectors(t.Number);
                using (var h = CdDrive.Open(Letter)) {
                    foreach (var t in Tracks) {
                        if (Cancel) break;
                        Current = t.Number;
                        t.Status = "Reading";
                        string wav = Path.Combine(WorkDir, string.Format("track{0:00}.wav", t.Number));
                        int start = Toc.Offsets[t.Number] - 150, count = Toc.Sectors(t.Number);
                        var buf = new byte[CdDrive.SectorsPerRead * CdDrive.SectorBytes];
                        using (var fs = new FileStream(wav, FileMode.Create, FileAccess.Write, FileShare.Read)) {
                            Wav.WriteHeader(fs, (long)count * CdDrive.SectorBytes);
                            int done = 0;
                            while (done < count && !Cancel) {
                                int n = Math.Min(CdDrive.SectorsPerRead, count - done);
                                bool ok = false;
                                for (int attempt = 0; attempt < 4 && !ok; attempt++) ok = CdDrive.ReadRaw(h, start + done, n, buf);
                                if (!ok) {
                                    // Read one sector at a time; one that still won't read becomes silence.
                                    for (int k = 0; k < n; k++) {
                                        var one = new byte[CdDrive.SectorBytes];
                                        bool got = false;
                                        for (int attempt = 0; attempt < 6 && !got; attempt++) got = CdDrive.ReadRaw(h, start + done + k, 1, one);
                                        if (!got) { Array.Clear(one, 0, one.Length); t.BadSectors++; }
                                        Buffer.BlockCopy(one, 0, buf, k * CdDrive.SectorBytes, CdDrive.SectorBytes);
                                    }
                                }
                                fs.Write(buf, 0, n * CdDrive.SectorBytes);
                                done += n; doneSectors += n;
                                TrackPercent = 100.0 * done / count;
                                Percent = 100.0 * doneSectors / Math.Max(1, totalSectors) * 0.97;
                            }
                        }
                        if (Cancel) { TryDelete(wav); break; }
                        WaitForEncoder();
                        StartEncoder(t, wav);
                    }
                }
                Current = 0;
                WaitForEncoder();
                if (Cancel) Error = "Stopped.";
            } catch (Exception e) {
                Error = e.Message;
                try { if (encoder != null && !encoder.HasExited) encoder.Kill(); } catch (Exception) { /* it has already stopped */ }
            } finally {
                Percent = 100;
                Finished = true;
            }
        }

        void StartEncoder(CdTrackJob t, string wav) {
            t.Status = "Making the MP3";
            string outPath = Names.Free(t.OutPath);
            Directory.CreateDirectory(Path.GetDirectoryName(outPath));
            var psi = new ProcessStartInfo(Ffmpeg, EncoderArgs(t, wav, outPath)) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardError = true, RedirectStandardOutput = true };
            encoderErr = new StringBuilder();
            encoder = new Process { StartInfo = psi };
            encoder.ErrorDataReceived += (s, e) => { if (e.Data != null) lock (encoderErr) { if (encoderErr.Length < 4000) encoderErr.AppendLine(e.Data); } };
            encoder.OutputDataReceived += (s, e) => { };
            encoder.Start();
            encoder.BeginErrorReadLine(); encoder.BeginOutputReadLine();
            encoding = t; encodingWav = wav; t.Final = outPath;
        }

        // ffmpeg's arguments for one track: the WAV (and the cover) in, a tagged MP3 out, never writing over a file.
        public string EncoderArgs(CdTrackJob t, string wav, string outPath) {
            var a = new StringBuilder("-hide_banner -nostdin -loglevel error -n -i " + Args.Quote(wav));
            bool cover = Cover.Length > 0 && File.Exists(Cover);
            if (cover) a.Append(" -i " + Args.Quote(Cover) + " -map 0:a -map 1:v -c:v copy -disposition:v attached_pic -metadata:s:v title=" + Args.Quote("Album cover") + " -metadata:s:v comment=" + Args.Quote("Cover (front)"));
            a.Append(" -c:a libmp3lame " + (Quality == "V0" ? "-q:a 0" : "-b:a 320k") + " -id3v2_version 3 -write_id3v1 1");
            Meta(a, "title", t.Title); Meta(a, "artist", t.Artist); Meta(a, "album_artist", AlbumArtist); Meta(a, "album", Album);
            Meta(a, "date", Year); Meta(a, "genre", Genre); Meta(a, "track", t.Number + "/" + TotalTracks); Meta(a, "disc", DiscText);
            if (MbAlbumId.Length > 0) Meta(a, "MusicBrainz Album Id", MbAlbumId);
            a.Append(" " + Args.Quote(outPath));
            return a.ToString();
        }

        static void Meta(StringBuilder a, string key, string value) {
            if (string.IsNullOrEmpty(value)) return;
            a.Append(" -metadata " + Args.Quote(key + "=" + value));
        }

        void WaitForEncoder() {
            if (encoder == null) return;
            encoder.WaitForExit();
            var t = encoding;
            if (encoder.ExitCode == 0 && File.Exists(t.Final)) { t.Done = true; t.Status = t.BadSectors > 0 ? "Done (" + t.BadSectors + " unreadable bits made silent)" : "Done"; TryDelete(encodingWav); }
            else {
                t.Failed = true;
                string err; lock (encoderErr) err = encoderErr.ToString().Trim();
                t.Status = "ffmpeg couldn't make it: " + (err.Length > 0 ? err.Split('\n').Last().Trim() : "exit code " + encoder.ExitCode);
                if (Error.Length == 0) Error = t.Status;
            }
            encoder.Dispose(); encoder = null; encoding = null;
        }

        static void TryDelete(string p) { try { File.Delete(p); } catch (Exception) { /* best effort: the file may be gone or in use */ } }
    }

    // -----------------------------------------------------------------------
    //  Running a program and keeping what it says (MakeMKV's disc scan).
    // -----------------------------------------------------------------------
    public class CaptureJob {
        public string Exe = "", Arguments = "";
        public volatile bool Finished, Cancel;
        public int ExitCode = -1;
        public string Error = "";
        public double Percent = -1;
        public string Step = "";
        readonly StringBuilder output = new StringBuilder();
        public string Output { get { lock (output) return output.ToString(); } }

        public void Start() { new Thread(Run) { IsBackground = true, Name = "capture" }.Start(); }

        void Run() {
            try {
                var psi = new ProcessStartInfo(Exe, Arguments) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true, StandardOutputEncoding = Encoding.UTF8 };
                using (var p = new Process { StartInfo = psi }) {
                    p.OutputDataReceived += (s, e) => {
                        if (e.Data == null) return;
                        double pc = Progress.MakeMkv(e.Data);
                        if (pc >= 0) { Percent = pc; return; }
                        if (e.Data.StartsWith("PRGT:") || e.Data.StartsWith("PRGC:")) { var f = DiscInfo.Fields(e.Data.Substring(5)); if (f.Length >= 3) Step = f[2]; return; }
                        lock (output) output.AppendLine(e.Data);
                    };
                    p.ErrorDataReceived += (s, e) => { if (e.Data != null) lock (output) output.AppendLine(e.Data); };
                    p.Start();
                    p.BeginOutputReadLine(); p.BeginErrorReadLine();
                    while (!p.WaitForExit(250)) { if (Cancel) { try { p.Kill(); } catch (Exception) { /* it ended by itself meanwhile */ } } }
                    p.WaitForExit();
                    ExitCode = p.ExitCode;
                }
            } catch (Exception e) { Error = e.Message; }
            finally { Finished = true; }
        }
    }

    // -----------------------------------------------------------------------
    //  The films queue. Each item is one title from a disc: Rip (MakeMKV, to
    //  the work folder) -> Shrink (HandBrakeCLI) -> Move into the library.
    //  One rip and one shrink run at a time, so the next disc can be ripped
    //  while the last one shrinks. Tick() runs on the window's thread; the
    //  programs' output arrives on other threads and is copied over in Tick().
    // -----------------------------------------------------------------------
    public class QueueItem : Bindable {
        public string Id { get; set; }
        public string Name { get; set; }          // "Film (2019)" or "Show - S01E02"
        public string Kind { get; set; }          // film, extra or tv
        public string DiscType { get; set; }      // bluray or dvd
        public string DiscKey { get; set; }       // the disc's label and serial number, to know it's back in the drive
        public string DiscLabel { get; set; }
        public string Drive { get; set; }         // "Z:"
        public int DriveIndex { get; set; }       // MakeMKV's disc:N
        public int TitleIndex { get; set; }
        public string TitleLength { get; set; }
        public long TitleBytes { get; set; }
        public string Preset { get; set; }        // a HandBrake preset, or "" for keep the MKV
        public bool AllTracks { get; set; }
        public string Dest { get; set; }          // where it ends up
        public string WorkDir { get; set; }
        public string Ripped { get; set; }        // the MKV MakeMKV made
        public string Shrunk { get; set; }        // the file HandBrake made
        public string Final { get; set; }         // where it was put
        string state = "Waiting", detail = "", eta = "";
        double percent; bool paused;
        public string State { get { return state; } set { state = value; Changed("State"); Changed("StepText"); Changed("IsActive"); Changed("StateColour"); } }
        public string Detail { get { return detail; } set { detail = value ?? ""; Changed("Detail"); } }
        public string Eta { get { return eta; } set { eta = value ?? ""; Changed("Eta"); } }
        public double Percent { get { return percent; } set { percent = value; Changed("Percent"); Changed("PercentText"); } }
        public bool Paused { get { return paused; } set { paused = value; Changed("Paused"); Changed("StepText"); } }
        public string PercentText { get { return IsActive ? percent.ToString("0") + "%" : ""; } }
        public bool IsActive { get { return state == "Ripping" || state == "Shrinking" || state == "Moving"; } }
        public string StateColour { get; set; }
        public string StepText {
            get {
                string s;
                switch (state) {
                    case "Waiting": s = "Waiting to rip"; break;
                    case "ToShrink": s = "Ripped, waiting to shrink"; break;
                    case "ToMove": s = "Waiting to move"; break;
                    default: s = state; break;
                }
                return paused && !IsActive && state != "Done" && state != "Failed" ? "Paused (" + s.ToLowerInvariant() + ")" : s;
            }
        }
        public string Where { get { return Final != null && Final.Length > 0 ? Final : Dest; } }
        // Written by the programs' threads, copied to the properties above by Tick().
        internal volatile string NewDetail; internal double NewPercent = -1; internal volatile string NewEta;
    }

    public class Runner {
        public ObservableCollection<QueueItem> Items = new ObservableCollection<QueueItem>();
        public string MakeMkv = "", HandBrake = "";
        public bool EjectAfterRip;
        public string Ejected = "";               // a drive ejected since the last look (the window says so)
        public string Message = "";               // something to tell the user (a step finished or failed)
        public bool KeyExpired;
        public string ExpiredText = "";
        public bool Changed;                      // the queue changed (save it)
        Process rip, shrink; QueueItem ripItem, shrinkItem, moveItem;
        StringBuilder ripLog = new StringBuilder(), shrinkLog = new StringBuilder();
        volatile bool moveDone; string moveError = "";
        public QueueItem Ripping { get { return ripItem; } }
        public QueueItem Shrinking { get { return shrinkItem; } }
        public bool Busy { get { return ripItem != null || shrinkItem != null || moveItem != null; } }
        public string RipDrive { get { return ripItem != null ? ripItem.Drive : ""; } }

        // discs: drive letter ("Z:") -> the key of the disc in it now.
        public void Tick(IDictionary<string, string> discs) {
            foreach (var it in Items) {
                if (it.NewDetail != null) { it.Detail = it.NewDetail; it.NewDetail = null; }
                if (it.NewEta != null) { it.Eta = it.NewEta; it.NewEta = null; }
                double p = it.NewPercent; if (p >= 0) { it.Percent = p; it.NewPercent = -1; }
            }
            if (ripItem != null && rip != null && rip.HasExited) FinishRip();
            if (shrinkItem != null && shrink != null && shrink.HasExited) FinishShrink();
            if (moveItem != null && moveDone) FinishMove();

            if (ripItem == null && MakeMkv.Length > 0) {
                foreach (var it in Items) {
                    if (it.State != "Waiting" || it.Paused) continue;
                    string key;
                    if (discs != null && discs.TryGetValue(it.Drive, out key) && key == it.DiscKey) { StartRip(it); break; }
                    string want = "Waiting for the disc " + (it.DiscLabel.Length > 0 ? "\"" + it.DiscLabel + "\"" : "") + " in " + it.Drive;
                    if (it.Detail != want) it.Detail = want;
                }
            }
            if (shrinkItem == null) {
                foreach (var it in Items) {
                    if (it.State != "ToShrink" || it.Paused) continue;
                    if (string.IsNullOrEmpty(it.Preset)) { it.State = "ToMove"; continue; }
                    if (HandBrake.Length == 0) { it.Detail = "Waiting for HandBrakeCLI (see Settings)"; continue; }
                    StartShrink(it); break;
                }
            }
            if (moveItem == null) {
                foreach (var it in Items) { if (it.State == "ToMove" && !it.Paused) { StartMove(it); break; } }
            }
        }

        static Process Launch(string exe, string args, StringBuilder log, Action<string> onLine) {
            var psi = new ProcessStartInfo(exe, args) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true };
            var p = new Process { StartInfo = psi };
            DataReceivedEventHandler h = (s, e) => {
                if (e.Data == null) return;
                onLine(e.Data);
                lock (log) { log.AppendLine(e.Data); if (log.Length > 200000) log.Remove(0, 100000); }
            };
            p.OutputDataReceived += h; p.ErrorDataReceived += h;
            p.Start();
            p.BeginOutputReadLine(); p.BeginErrorReadLine();
            try { p.PriorityClass = ProcessPriorityClass.BelowNormal; } catch (Exception) { /* runs at normal priority instead */ }
            return p;
        }

        void StartRip(QueueItem it) {
            Directory.CreateDirectory(it.WorkDir);
            foreach (var old in Directory.GetFiles(it.WorkDir, "*.mkv")) { try { File.Delete(old); } catch (Exception) { /* best effort: an old file in use is left */ } }
            it.State = "Ripping"; it.Percent = 0; it.Eta = ""; it.Detail = "Starting MakeMKV...";
            ripItem = it; ripLog = new StringBuilder();
            string src = it.DriveIndex >= 0 ? "disc:" + it.DriveIndex : "dev:" + it.Drive;
            string args = "-r --progress=-same --noscan mkv " + src + " " + it.TitleIndex + " " + Args.Quote(it.WorkDir);
            rip = Launch(MakeMkv, args, ripLog, line => {
                double pc = Progress.MakeMkv(line);
                if (pc >= 0) { it.NewPercent = pc; return; }
                if (line.StartsWith("PRGC:") || line.StartsWith("PRGT:")) { var f = DiscInfo.Fields(line.Substring(5)); if (f.Length >= 3 && f[2].Length > 0) it.NewDetail = f[2]; }
                else if (line.StartsWith("MSG:")) {
                    var f = DiscInfo.Fields(line.Substring(4));
                    if (f.Length >= 4) { int code; int.TryParse(f[0], out code); if (code == 5021 || code == 5095 || Regex.IsMatch(f[3], @"(?i)too old|has expired|evaluation period|beta key")) { KeyExpired = true; ExpiredText = f[3]; } }
                }
            });
            Changed = true;
        }

        void FinishRip() {
            var it = ripItem; string log; lock (ripLog) log = ripLog.ToString();
            int code = rip.ExitCode; rip.Dispose(); rip = null; ripItem = null;
            string file = null;
            try { file = Directory.GetFiles(it.WorkDir, "*.mkv").Select(f => new FileInfo(f)).Where(f => f.Length > 0).OrderByDescending(f => f.Length).Select(f => f.FullName).FirstOrDefault(); } catch (Exception) { /* folder can't be read: treated as nothing saved */ }
            bool saved = file != null && !Regex.IsMatch(log, @"(?i)\b0 titles? saved");
            if (it.State == "Ripping" && saved) {
                it.Ripped = file; it.Percent = 100; it.Eta = "";
                it.State = string.IsNullOrEmpty(it.Preset) ? "ToMove" : "ToShrink";
                it.Detail = "Ripped: " + Path.GetFileName(file) + " (" + Gb(new FileInfo(file).Length) + ")";
                Message = it.Name + " is ripped.";
            } else if (it.State == "Ripping") {
                it.State = "Failed"; it.Percent = 0;
                string why = KeyExpired ? "MakeMKV's key or beta period has run out: " + ExpiredText : LastMessage(log);
                it.Detail = "MakeMKV couldn't rip it" + (why.Length > 0 ? ": " + why : " (exit code " + code + ")");
                Message = it.Name + ": " + it.Detail;
            }
            if (EjectAfterRip && !Items.Any(x => x.DiscKey == it.DiscKey && x.Drive == it.Drive && (x.State == "Waiting" && !x.Paused))) {
                try { CdDrive.Eject(it.Drive); Ejected = it.Drive; } catch (Exception) { /* the disc stays in: ejecting is only a help */ }
            }
            Changed = true;
        }

        static string LastMessage(string log) {
            string last = "";
            foreach (string l in log.Split('\n')) {
                if (!l.StartsWith("MSG:")) continue;
                var f = DiscInfo.Fields(l.Substring(4).TrimEnd('\r'));
                if (f.Length >= 4 && Regex.IsMatch(f[3], @"(?i)fail|error|can't|cannot|unable|too old|expired")) last = f[3];
            }
            return last;
        }

        void StartShrink(QueueItem it) {
            it.Shrunk = Path.Combine(it.WorkDir, "shrunk.mkv");
            try { if (File.Exists(it.Shrunk)) File.Delete(it.Shrunk); } catch (Exception) { /* best effort: HandBrake writes over it */ }
            it.State = "Shrinking"; it.Percent = 0; it.Eta = ""; it.Detail = "HandBrake: " + it.Preset;
            shrinkItem = it; shrinkLog = new StringBuilder();
            string args = "-i " + Args.Quote(it.Ripped) + " -o " + Args.Quote(it.Shrunk) + " --preset " + Args.Quote(it.Preset);
            if (it.AllTracks) args += " --all-audio --all-subtitles";
            shrink = Launch(HandBrake, args, shrinkLog, line => {
                string eta; double pc = Progress.HandBrake(line, out eta);
                if (pc >= 0) { it.NewPercent = pc; if (eta.Length > 0) it.NewEta = eta; }
            });
            Changed = true;
        }

        void FinishShrink() {
            var it = shrinkItem; string log; lock (shrinkLog) log = shrinkLog.ToString();
            int code = shrink.ExitCode; shrink.Dispose(); shrink = null; shrinkItem = null;
            if (it.State != "Shrinking") { Changed = true; return; }
            bool ok = code == 0 && File.Exists(it.Shrunk) && new FileInfo(it.Shrunk).Length > 1024;
            if (ok) {
                it.State = "ToMove"; it.Percent = 100; it.Eta = "";
                it.Detail = "Shrunk from " + Gb(SafeLength(it.Ripped)) + " to " + Gb(SafeLength(it.Shrunk));
            } else {
                it.State = "Failed"; it.Percent = 0; it.Eta = "";
                string last = "";
                foreach (string l in log.Split('\n')) if (Regex.IsMatch(l, @"(?i)error|invalid|not found|failed")) last = l.Trim();
                it.Detail = "HandBrake couldn't shrink it" + (last.Length > 0 ? ": " + last : " (exit code " + code + ")") + ". The ripped MKV is kept in the work folder.";
                Message = it.Name + ": " + it.Detail;
            }
            Changed = true;
        }

        void StartMove(QueueItem it) {
            string from = string.IsNullOrEmpty(it.Preset) ? it.Ripped : it.Shrunk;
            it.State = "Moving"; it.Percent = 0; it.Detail = "Moving into the library...";
            moveItem = it; moveDone = false; moveError = "";
            new Thread(() => {
                try {
                    string to = Names.Free(it.Dest);
                    Directory.CreateDirectory(Path.GetDirectoryName(to));
                    if (string.Equals(Path.GetPathRoot(from), Path.GetPathRoot(to), StringComparison.OrdinalIgnoreCase)) File.Move(from, to);
                    else Copy(from, to, it);
                    it.Final = to;
                    // The work files go only once the film is safely in place.
                    try { Directory.Delete(it.WorkDir, true); } catch (Exception) { /* best effort: the film is safe; work files left behind can be deleted by hand */ }
                } catch (Exception e) { moveError = e.Message; }
                moveDone = true;
            }) { IsBackground = true, Name = "move" }.Start();
            Changed = true;
        }

        static void Copy(string from, string to, QueueItem it) {
            string part = to + ".partial";
            var buf = new byte[4 << 20];
            long total = new FileInfo(from).Length, done = 0;
            using (var i = new FileStream(from, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 16, FileOptions.SequentialScan))
            using (var o = new FileStream(part, FileMode.Create, FileAccess.Write)) {
                int n;
                while ((n = i.Read(buf, 0, buf.Length)) > 0) { o.Write(buf, 0, n); done += n; it.NewPercent = 100.0 * done / Math.Max(1, total); }
            }
            if (new FileInfo(part).Length != total) { File.Delete(part); throw new IOException("The copy came out the wrong size."); }
            File.Move(part, to);
            File.Delete(from);
        }

        void FinishMove() {
            var it = moveItem; moveItem = null;
            if (moveError.Length == 0) {
                it.State = "Done"; it.Percent = 100; it.Detail = "Saved as " + it.Final;
                Message = it.Name + " is done: " + it.Final;
            } else {
                it.State = "Failed"; it.Detail = "Couldn't move it into the library: " + moveError + ". It's still in the work folder.";
                Message = it.Name + ": " + it.Detail;
            }
            Changed = true;
        }

        // Stops whatever the item is doing now (its program is closed) and takes it off the list.
        public void Remove(QueueItem it) {
            if (it == ripItem) { it.State = "Removed"; try { rip.Kill(); } catch (Exception) { /* it has already stopped */ } }
            if (it == shrinkItem) { it.State = "Removed"; try { shrink.Kill(); } catch (Exception) { /* it has already stopped */ } }
            if (it == moveItem) throw new InvalidOperationException("It's being moved into the library. Wait a moment.");
            Items.Remove(it);
            Changed = true;
        }

        public void Stop() {
            try { if (rip != null && !rip.HasExited) rip.Kill(); } catch (Exception) { /* it has already stopped */ }
            try { if (shrink != null && !shrink.HasExited) shrink.Kill(); } catch (Exception) { /* it has already stopped */ }
        }

        public void Move(QueueItem it, int by) {
            int i = Items.IndexOf(it), j = i + by;
            if (i < 0 || j < 0 || j >= Items.Count) return;
            Items.Move(i, j);
            Changed = true;
        }

        static long SafeLength(string p) { try { return new FileInfo(p).Length; } catch (Exception) { return 0; /* file gone: counts as empty */ } }
        public static string Gb(long bytes) { return bytes >= 1L << 30 ? (bytes / (double)(1L << 30)).ToString("0.0") + " GB" : (bytes / (double)(1L << 20)).ToString("0") + " MB"; }
    }

    // -----------------------------------------------------------------------
    //  Watching the drives in the background (an optical drive can take a
    //  moment to answer, and the window mustn't stop while it does).
    // -----------------------------------------------------------------------
    public class DriveWatcher {
        public volatile bool Stop;
        public string Skip = "";                      // a drive being read sector by sector: left alone
        readonly Dictionary<string, string> keys = new Dictionary<string, string>();
        readonly Dictionary<string, string> labels = new Dictionary<string, string>();
        public void Start() { new Thread(Run) { IsBackground = true, Name = "drives" }.Start(); }
        public Dictionary<string, string> Keys() { lock (keys) return new Dictionary<string, string>(keys); }
        public string Label(string letter) { lock (keys) { string l; return labels.TryGetValue(letter, out l) ? l : ""; } }
        public static string[] Letters() { return DriveInfo.GetDrives().Where(d => d.DriveType == DriveType.CDRom).Select(d => d.Name.Substring(0, 2).ToUpperInvariant()).ToArray(); }

        // The disc's key: its label and serial number, or "" when the drive is empty.
        public static string KeyOf(string letter, out string label) {
            label = "";
            try {
                var d = new DriveInfo(letter);
                if (!d.IsReady) return "";
                label = d.VolumeLabel ?? "";
                uint serial, maxLen, flags;
                var name = new StringBuilder(261); var fs = new StringBuilder(261);
                GetVolumeInformation(letter.TrimEnd('\\') + "\\", name, 261, out serial, out maxLen, out flags, fs, 261);
                return label + "|" + serial.ToString("X8") + "|" + d.TotalSize;
            } catch (Exception) { return ""; /* drive not ready: no disc */ }
        }
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool GetVolumeInformation(string root, StringBuilder name, int nameSize, out uint serial, out uint maxLen, out uint flags, StringBuilder fs, int fsSize);

        void Run() {
            while (!Stop) {
                try {
                    foreach (string l in Letters()) {
                        if (string.Equals(l, Skip, StringComparison.OrdinalIgnoreCase)) continue;
                        string label; string k = KeyOf(l, out label);
                        lock (keys) { keys[l] = k; labels[l] = label; }
                    }
                } catch (Exception) { /* a drive that went away mid-look: looked at again in 2 seconds */ }
                for (int i = 0; i < 20 && !Stop; i++) Thread.Sleep(100);
            }
        }
    }
}
'@
if (-not ('DiscRip.Names' -as [type])) { Add-Type -TypeDefinition $script:EngineSource -ReferencedAssemblies System.Core }

# ---------------------------------------------------------------------------
#  Small helpers, settings and the programs Disc Ripper uses
# ---------------------------------------------------------------------------
$script:Dot = [string][char]0x00B7
$script:NoShrink = "Don't shrink - keep MKV"
$script:Presets = @('H.265 MKV 2160p60 4K', 'H.265 MKV 1080p30', 'H.265 MKV 720p30', 'H.265 MKV 576p25', 'H.265 MKV 480p30',
                    'H.264 MKV 1080p30', 'H.264 MKV 576p25', 'Fast 1080p30', 'HQ 1080p30 Surround', 'Super HQ 1080p30 Surround', 'Fast 576p25', $script:NoShrink)

function Write-AppLog {
    param([string]$Message)
    try { Add-Content -LiteralPath $script:LogPath -Value ('{0}  {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message) -Encoding UTF8 }
    catch { Write-Verbose "Couldn't write the log: $($_.Exception.Message)" }
}

function Get-Plural([int]$Count, [string]$One, [string]$Many) {
    if ($Count -eq 1) { return "1 $One" }
    return ('{0:N0} {1}' -f $Count, $Many)
}

function Get-DefaultSetting {
    return [ordered]@{
        Look          = 'System'   # Light, Dark or System (the same as Windows)
        FilmsFolder   = ''         # where films go: Film (Year)\Film (Year).mkv
        TvFolder      = ''         # where TV goes: Show\Season 01\Show - S01E01.mkv
        MusicFolder   = ''         # where MP3s go
        WorkFolder    = ''         # rips and shrinks in progress ('' = %LOCALAPPDATA%\Disc Ripper\Work)
        MakeMkvPath   = ''         # '' = found by itself
        HandBrakePath = ''
        FfmpegPath    = ''
        BluRayPreset  = 'H.265 MKV 1080p30'
        DvdPreset     = 'H.265 MKV 576p25'
        AllTracks     = $true      # keep every audio track and subtitle when shrinking
        Mp3Quality    = '320'      # 320 (320 kbps CBR) or V0 (best VBR)
        MusicPattern  = '{AlbumArtist}\{Album}\{Artist} - {Title}'
        CoverFile     = 'cover.jpg'   # the picture saved beside the MP3s: cover.jpg, folder.jpg, both or none
        TmdbKey       = ''         # encrypted for this Windows user (DPAPI)
        EjectAfterRip = $true
        EjectAfterCd  = $true
        AutoRead      = $true      # read a disc as soon as it goes in
        AlsoCdCatalogue = $false
        GnudbEmail    = ''         # optional: GnuDB (a second CD list) asks for an email it can reach; empty = GnuDB isn't used
        Drive         = ''
        LastTab       = 'films'
        SetupDone     = $false
        Window        = ''
    }
}

function Get-AppSetting {
    <# Settings from settings.json in the data folder, with the defaults for anything unset. #>
    $s = Get-DefaultSetting
    if (Test-Path -LiteralPath $script:SettingsPath) {
        try {
            $j = Get-Content -LiteralPath $script:SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in $j.PSObject.Properties) {
                if (-not $s.Contains($p.Name)) { continue }
                if ($s[$p.Name] -is [bool]) { $s[$p.Name] = [bool]$p.Value } else { $s[$p.Name] = [string]$p.Value }
            }
        } catch { Write-AppLog "settings.json couldn't be read: $($_.Exception.Message)" }
    }
    return $s
}

function Save-AppSetting {
    try {
        ConvertTo-Json -InputObject ([pscustomobject]$script:Settings) -Depth 4 | Set-Content -LiteralPath $script:SettingsPath -Encoding UTF8
    } catch { Write-AppLog "settings.json couldn't be saved: $($_.Exception.Message)" }
}

function Protect-Secret([string]$Text) {
    <# Encrypted for this Windows user on this PC (DPAPI), so the key isn't kept as plain text. #>
    if (-not $Text) { return '' }
    Add-Type -AssemblyName System.Security
    $bytes = [Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($Text), $null, 'CurrentUser')
    return [Convert]::ToBase64String($bytes)
}

function Unprotect-Secret([string]$Blob) {
    if (-not $Blob) { return '' }
    try {
        Add-Type -AssemblyName System.Security
        return [Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($Blob), $null, 'CurrentUser'))
    } catch { Write-AppLog "A saved key couldn't be read (saved on another PC or Windows account?): $($_.Exception.Message)"; return '' }
}

function Get-WorkFolder {
    if ($script:Settings.WorkFolder) { return $script:Settings.WorkFolder }
    $base = if ($env:DR_DATA_DIR) { $env:DR_DATA_DIR } else { Join-Path $env:LOCALAPPDATA $script:AppName }
    return (Join-Path $base 'Work')
}

function Find-Tool {
    <# Where MakeMKV's makemkvcon64.exe, HandBrakeCLI.exe or ffmpeg.exe is: the path in Settings, then the usual places. '' if not found. #>
    param([ValidateSet('MakeMkv', 'HandBrake', 'Ffmpeg')][string]$Tool)
    $set = switch ($Tool) { 'MakeMkv' { $script:Settings.MakeMkvPath } 'HandBrake' { $script:Settings.HandBrakePath } 'Ffmpeg' { $script:Settings.FfmpegPath } }
    if ($set -and (Test-Path -LiteralPath $set -PathType Leaf)) { return $set }
    if ($env:DR_NO_TOOLS -eq '1') { return '' }   # tests: as if nothing were installed
    $pf = @(${env:ProgramFiles(x86)}, $env:ProgramFiles) | Where-Object { $_ }
    $links = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links'
    $packages = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'
    $try = switch ($Tool) {
        'MakeMkv' { foreach ($p in $pf) { Join-Path $p 'MakeMKV\makemkvcon64.exe'; Join-Path $p 'MakeMKV\makemkvcon.exe' } }
        'HandBrake' {
            (Get-Command HandBrakeCLI.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
            Join-Path $links 'HandBrakeCLI.exe'
            foreach ($p in $pf) { Join-Path $p 'HandBrake\HandBrakeCLI.exe'; Join-Path $p 'HandBrakeCLI\HandBrakeCLI.exe' }
            if (Test-Path -LiteralPath $packages) { Get-ChildItem -LiteralPath $packages -Directory -Filter 'HandBrake.HandBrake.CLI*' -ErrorAction SilentlyContinue | ForEach-Object { Join-Path $_.FullName 'HandBrakeCLI.exe' } }
        }
        'Ffmpeg' {
            (Get-Command ffmpeg.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
            Join-Path $links 'ffmpeg.exe'
            if (Test-Path -LiteralPath $packages) { Get-ChildItem -LiteralPath $packages -Directory -Filter '*FFmpeg*' -ErrorAction SilentlyContinue | ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -Recurse -Filter ffmpeg.exe -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty FullName } }
        }
    }
    foreach ($p in $try) { if ($p -and (Test-Path -LiteralPath $p -PathType Leaf)) { return $p } }
    return ''
}

# What winget installs when you click Install in Settings (you see winget's own window and answer its questions).
$script:WingetIds = @{ MakeMkv = 'GuinpinSoft.MakeMKV'; HandBrake = 'HandBrake.HandBrake.CLI'; Ffmpeg = 'Gyan.FFmpeg' }
$script:ToolNames = @{ MakeMkv = 'MakeMKV'; HandBrake = 'HandBrakeCLI'; Ffmpeg = 'ffmpeg' }

# ---------------------------------------------------------------------------
#  MusicBrainz (music CDs, by Disc ID) and the Cover Art Archive
# ---------------------------------------------------------------------------
function Get-ArtistCredit($Names) {
    <# "Artist A & Artist B" from a MusicBrainz artist-credit list. #>
    $sb = New-Object Text.StringBuilder
    foreach ($c in @($Names)) { if ($c) { [void]$sb.Append([string]$c.name).Append([string]$c.joinphrase) } }
    return $sb.ToString().Trim()
}

function ConvertFrom-MbDiscId {
    <# The releases in a MusicBrainz discid answer, each with the tracks of the disc that matches (by Disc ID, else by track count). #>
    param([string]$Json, [string]$DiscId, [int]$Tracks)
    $j = $Json | ConvertFrom-Json
    $out = New-Object Collections.Generic.List[object]
    foreach ($r in @($j.releases)) {
        if (-not $r) { continue }
        $media = @($r.media | Where-Object { $_ })
        $m = $media | Where-Object { @($_.discs | Where-Object { $_.id -eq $DiscId }).Count } | Select-Object -First 1
        if (-not $m) { $m = $media | Where-Object { [int]$_.'track-count' -eq $Tracks } | Select-Object -First 1 }
        if (-not $m) { continue }
        $albumArtist = Get-ArtistCredit $r.'artist-credit'
        $list = foreach ($t in @($m.tracks | Where-Object { $_ })) {
            $ta = Get-ArtistCredit $t.'artist-credit'
            [pscustomobject]@{ Number = [int]$t.position; Title = [string]$t.title; Artist = $(if ($ta) { $ta } else { $albumArtist }); Seconds = [double]$t.length / 1000 }
        }
        $date = [string]$r.date
        $label = (@($r.'label-info' | Where-Object { $_.label } | ForEach-Object { $_.label.name }) | Select-Object -Unique) -join ', '
        $out.Add([pscustomobject]@{
                Id = [string]$r.id; Source = 'MusicBrainz'; Genre = ''; Title = [string]$r.title; Artist = $albumArtist; Date = $date; Year = $(if ($date -match '^(\d{4})') { $Matches[1] } else { '' })
                Country = [string]$r.country; Label = $label; Barcode = [string]$r.barcode; Disambiguation = [string]$r.disambiguation
                Format = [string]$m.format; DiscNo = [int]$m.position; DiscCount = $media.Count; TrackCount = @($list).Count
                Tracks = @($list); Exact = [bool](@($m.discs | Where-Object { $_.id -eq $DiscId }).Count)
            })
    }
    return , $out.ToArray()
}

function ConvertFrom-CddbEntry {
    <# A CDDB (xmcd) entry from GnuDB, as a release like the MusicBrainz ones. First = the CD's first track number. #>
    param([string]$Text, [int]$First = 1, [int]$Tracks = 99, [string]$Category = '')
    $f = [ordered]@{}
    foreach ($line in ($Text -split "\r?\n")) {
        if ($line -match '^([A-Z]+\d*)=(.*)$') { $k = $Matches[1]; $f[$k] = "$($f[$k])$($Matches[2])" }   # a long field goes on over several lines
    }
    $dt = [string]$f['DTITLE']
    $artist, $album = if ($dt -match '^(.*?) / (.*)$') { $Matches[1].Trim(), $Matches[2].Trim() } else { $dt.Trim(), $dt.Trim() }
    $various = $artist -match '^(?i)various( artists)?$'
    $list = for ($i = 0; $i -lt $Tracks; $i++) {
        if (-not $f.Contains("TTITLE$i")) { break }
        $title = ([string]$f["TTITLE$i"]).Trim(); $ta = $artist
        if ($various -and $title -match '^(.*?) [/-] (.*)$') { $ta = $Matches[1].Trim(); $title = $Matches[2].Trim() }
        [pscustomobject]@{ Number = $First + $i; Title = $title; Artist = $ta; Seconds = 0 }
    }
    $year = if ([string]$f['DYEAR'] -match '^\s*(\d{4})') { $Matches[1] } else { '' }
    $genre = if ($f['DGENRE']) { ([string]$f['DGENRE']).Trim() } elseif ($Category -and $Category -ne 'misc') { (Get-Culture).TextInfo.ToTitleCase($Category) } else { '' }
    return [pscustomobject]@{
        Id = ''; Source = 'GnuDB'; Title = $album; Artist = $artist; Date = $year; Year = $year; Genre = $genre
        Country = ''; Label = ''; Barcode = ''; Disambiguation = ''; Format = 'CD'; DiscNo = 1; DiscCount = 1
        TrackCount = @($list).Count; Tracks = @($list); Exact = $true
    }
}

function ConvertFrom-CddbMatch([string]$Text) {
    <# The matches in a CDDB query answer: @{ Category; DiscId; Title }. Throws GnuDB's words when it refused. #>
    $lines = @($Text -split "\r?\n" | Where-Object { $_.Trim() -and $_.Trim() -ne '.' })
    if (-not $lines.Count) { throw "GnuDB didn't answer." }
    $code = ($lines[0] -split ' ')[0]
    if ($code -eq '202') { return , @() }
    $rows = if ($code -eq '200') { , ($lines[0].Substring(4)) } elseif ($code -in '210', '211') { $lines | Select-Object -Skip 1 } else { throw "GnuDB: $($lines[0])" }
    $out = foreach ($r in $rows) {
        # GnuDB puts a refusal in the list as if it were a match: "data 940aa213 500 Unknown application ... see https://gnudb.org/...".
        if ($r -match '^\S+ \S+ ([45]\d\d .*)$' -and $Matches[1] -match '(?i)gnudb\.org|application|e-?mail|hello') { throw "GnuDB: $($r -replace '^\S+ \S+ ', '')" }
        if ($r -match '^(\S+) ([0-9a-f]{8}) (.*)$') { [pscustomobject]@{ Category = $Matches[1]; DiscId = $Matches[2]; Title = $Matches[3].Trim() } }
    }
    return , @($out)
}

function Get-CddbHello([string]$Email) {
    <# GnuDB wants a way to reach whoever's asking: user+host from the email in Settings, then the program and version. #>
    $user, $hostName = $Email.Trim() -split '@', 2
    return '{0}+{1}+DiscRipper+{2}' -f [uri]::EscapeDataString($user), [uri]::EscapeDataString($hostName), $script:AppVersion
}

function Find-CdOnGnudb {
    <# The releases GnuDB (the free CDDB list) has for this CD, at most 5. Query = Toc.CddbQuery(). #>
    param([string]$Query, [string]$Email, [int]$First = 1, [int]$Tracks = 99)
    $base = 'https://gnudb.gnudb.org/~cddb/cddb.cgi?hello={0}&proto=6&cmd=' -f (Get-CddbHello $Email)
    $found = ConvertFrom-CddbMatch (Invoke-WebJson -Url ($base + 'cddb+query+' + ($Query -replace ' ', '+')) -Name 'GnuDB' -Accept 'text/plain')
    $out = foreach ($m in @($found | Select-Object -First 5)) {
        $text = Invoke-WebJson -Url ($base + "cddb+read+$($m.Category)+$($m.DiscId)") -Name 'GnuDB' -Accept 'text/plain'
        if ($text -match '^210') { ConvertFrom-CddbEntry -Text $text -First $First -Tracks $Tracks -Category $m.Category }
    }
    return , @($out | Where-Object { $_ -and $_.Tracks.Count })
}

function Get-MbAddUrl([DiscRip.Toc]$Toc) {
    <# MusicBrainz' own page for adding a CD it doesn't know (you log in there and pick or add the album). #>
    return "https://musicbrainz.org/cdtoc/attach?id=$($Toc.DiscId())&tracks=$($Toc.Tracks)&toc=$($Toc.TocString())"
}

# Shared by every look-up, in the window and in the background: when the last request went (MusicBrainz
# asks for no more than one a second) and a note to show while a busy server is being asked again.
$script:WebShared = [hashtable]::Synchronized(@{ LastCall = [datetime]::MinValue; Note = '' })
$script:RetryDelays = @(2, 4, 8)   # seconds to wait before trying a busy server again (4 tries in all)

function Get-WebStatus($Exception) {
    <# The HTTP status of a failed request (503 and so on), or 0 when there was no answer at all. #>
    $code = 0
    try { if ($Exception.Response) { $code = [int]$Exception.Response.StatusCode } } catch { Write-Verbose 'no status' }
    if (-not $code -and "$($Exception.Message)" -match '\((\d{3})\)') { $code = [int]$Matches[1] }
    return $code
}

function Test-WebRetry($Exception) {
    <# $true for a busy or slow server worth asking again: 429, 500, 502, 503, 504, a time-out or a dropped connection. #>
    $code = Get-WebStatus $Exception
    if ($code) { return ($code -in 429, 500, 502, 503, 504) }
    return ("$($Exception.Message)" -match '(?i)timed? ?out|connection|underlying|remote name could not be resolved|unable to connect|closed')
}

function Invoke-WebJson {
    <# A web request with the program's name (MusicBrainz asks for it), no more than one a second, asked again up to 3 times if the server's busy. #>
    param([string]$Url, [int]$TimeoutSec = 20, [string]$Name = 'MusicBrainz', [string]$Accept = 'application/json')
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $tries = $script:RetryDelays.Count + 1
    for ($try = 1; ; $try++) {
        $wait = 1100 - ((Get-Date) - $script:WebShared.LastCall).TotalMilliseconds
        if ($wait -gt 0) { Start-Sleep -Milliseconds ([int]$wait) }
        try {
            $r = Invoke-WebRequest -Uri $Url -UserAgent $script:UserAgent -UseBasicParsing -TimeoutSec $TimeoutSec -Headers @{ Accept = $Accept }
            $script:WebShared.Note = ''
            return [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray())
        } catch {
            $ex = $_.Exception
            if ($try -ge $tries -or -not (Test-WebRetry $ex)) { $script:WebShared.Note = ''; throw }
            $script:WebShared.Note = "$Name is busy, trying again ($($try + 1) of $tries)..."
            Write-AppLog "$Name didn't answer ($($ex.Message)): trying again ($($try + 1) of $tries)"
            Start-Sleep -Seconds $script:RetryDelays[$try - 1]
        } finally { $script:WebShared.LastCall = Get-Date }
    }
}

function Find-CdOnMusicBrainz([DiscRip.Toc]$Toc) {
    <# The releases MusicBrainz has for this CD (exact Disc ID first, else ones with the same track layout). Empty when it knows none. #>
    $id = $Toc.DiscId()
    $url = "https://musicbrainz.org/ws/2/discid/$id`?toc=$($Toc.TocString())&cdstubs=no&inc=artist-credits+recordings+labels&fmt=json"
    try { $json = Invoke-WebJson $url }
    catch {
        if ((Get-WebStatus $_.Exception) -eq 404) { return , @() }
        throw
    }
    return , (ConvertFrom-MbDiscId $json $id $Toc.Tracks)
}

function Save-CoverArt {
    <# The release's front cover from the Cover Art Archive into Path. $false when there's none. #>
    param([string]$ReleaseId, [string]$Path)
    if (-not $ReleaseId) { return $false }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri "https://coverartarchive.org/release/$ReleaseId/front-500" -UserAgent $script:UserAgent -UseBasicParsing -TimeoutSec 30 -OutFile $Path
        return (Test-Path -LiteralPath $Path) -and (Get-Item -LiteralPath $Path).Length -gt 1000
    } catch { Write-AppLog "No cover for $ReleaseId`: $($_.Exception.Message)"; return $false }
}

# ---------------------------------------------------------------------------
#  TMDb (films and TV, optional: needs your own free key)
# ---------------------------------------------------------------------------
function ConvertFrom-TmdbSearch {
    <# Title, year and a short summary for each TMDb search result (films or TV shows). #>
    param([string]$Json, [switch]$Tv)
    $j = $Json | ConvertFrom-Json
    $out = foreach ($r in @($j.results | Where-Object { $_ } | Select-Object -First 20)) {
        $date = if ($Tv) { [string]$r.first_air_date } else { [string]$r.release_date }
        $title = if ($Tv) { [string]$r.name } else { [string]$r.title }
        $orig = if ($Tv) { [string]$r.original_name } else { [string]$r.original_title }
        $ov = [string]$r.overview
        if ($ov.Length -gt 220) { $ov = $ov.Substring(0, 217).TrimEnd() + '...' }
        [pscustomobject]@{ Id = [int]$r.id; Title = $title; Year = $(if ($date -match '^(\d{4})') { $Matches[1] } else { '' }); Original = $(if ($orig -and $orig -ne $title) { $orig } else { '' }); Overview = $ov }
    }
    return , @($out)
}

function Find-OnTmdb {
    param([string]$Query, [switch]$Tv, [string]$Key)
    $what = if ($Tv) { 'tv' } else { 'movie' }
    $url = "https://api.themoviedb.org/3/search/$what`?api_key=$([uri]::EscapeDataString($Key))&query=$([uri]::EscapeDataString($Query))&include_adult=false&language=en-GB"
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $r = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 20 -UserAgent $script:UserAgent
    return , (ConvertFrom-TmdbSearch ([Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray())) -Tv:$Tv)
}

# ---------------------------------------------------------------------------
#  Also add to CD Catalogue (another Home tool). Its list is a JSON array in
#  %APPDATA%\CD Catalogue\catalogue.json: the new CD is added to the end as
#  text (nothing else in the file changes), after a backup, and only while
#  CD Catalogue is closed (it would save over it otherwise).
# ---------------------------------------------------------------------------
function Add-ToCdCatalogue {
    <# Returns what happened, in words. #>
    param([Parameter(Mandatory)]$Release, [string]$Cover, [string]$CatalogueDir = (Join-Path $env:APPDATA 'CD Catalogue'))
    $path = Join-Path $CatalogueDir 'catalogue.json'
    if (-not (Test-Path -LiteralPath $CatalogueDir)) { return "CD Catalogue isn't set up on this PC, so the CD wasn't added to it." }
    $open = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match 'CD-Catalogue\.ps1' })
    if ($open.Count -and $env:DR_TEST_CATALOGUE -ne '1') { return 'CD Catalogue is open, so the CD wasn''t added to it (it would save over the change). Close it and add the CD there with Read CD.' }
    $text = if (Test-Path -LiteralPath $path) { [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8) } else { '' }
    $mbid = [string]$Release.Id
    if ($mbid -and $text) {
        $have = @(($text | ConvertFrom-Json) | Where-Object { $_.Mbid -eq $mbid })
        if ($have.Count) { return "$($Release.Artist) - $($Release.Title) is already in CD Catalogue." }
    }
    # A backup of the list as it was, in Disc Ripper's own folder.
    if ($text) {
        $bak = Join-Path $script:DataDir 'CD Catalogue backups'
        if (-not (Test-Path -LiteralPath $bak)) { New-Item -ItemType Directory -Path $bak -Force | Out-Null }
        Copy-Item -LiteralPath $path -Destination (Join-Path $bak ('catalogue-{0}.json' -f (Get-Date).ToString('yyyyMMdd-HHmmss'))) -Force
        Get-ChildItem -LiteralPath $bak -Filter 'catalogue-*.json' | Sort-Object Name -Descending | Select-Object -Skip 10 | Remove-Item -Force -ErrorAction SilentlyContinue
    }
    $coverPath = ''
    if ($Cover -and (Test-Path -LiteralPath $Cover) -and $mbid) {
        $dir = Join-Path $CatalogueDir 'Covers'
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $coverPath = Join-Path $dir "$mbid.jpg"
        if (-not (Test-Path -LiteralPath $coverPath)) { Copy-Item -LiteralPath $Cover -Destination $coverPath }
    }
    if ($mbid) {
        $tdir = Join-Path $CatalogueDir 'Tracks'
        if (-not (Test-Path -LiteralPath $tdir)) { New-Item -ItemType Directory -Path $tdir -Force | Out-Null }
        [IO.File]::WriteAllText((Join-Path $tdir "$mbid.txt"), ((@($Release.Tracks) | ForEach-Object { $_.Title }) -join "`r`n"), (New-Object Text.UTF8Encoding $false))
    }
    $item = [ordered]@{
        Id = [guid]::NewGuid().ToString('N'); Barcode = [string]$Release.Barcode; Artist = [string]$Release.Artist; Album = [string]$Release.Title
        Year = [string]$Release.Year; Genre = ''; Label = [string]$Release.Label; Country = [string]$Release.Country; Cover = $coverPath
        Notes = ''; Added = (Get-Date).ToString('s'); Mbid = $(if ($mbid) { $mbid } else { '-' }); Disc = ''; DiscOf = ''; DiscWhen = ''; Shelf = ''
        Tracks = @($Release.Tracks).Count; Discs = [Math]::Max(1, [int]$Release.DiscCount)
    }
    $one = ConvertTo-Json -InputObject ([pscustomobject]$item) -Depth 3
    $t = $text.Trim()
    $new = if (-not $t) { "[`r`n$one`r`n]" }
           elseif ($t.StartsWith('[')) { $inner = $t.Substring(1, $t.LastIndexOf(']') - 1).Trim(); if ($inner) { "[`r`n$inner,`r`n$one`r`n]" } else { "[`r`n$one`r`n]" } }
           else { "[`r`n$t,`r`n$one`r`n]" }
    $parsed = $new | ConvertFrom-Json     # stops here (nothing written) if the result isn't a proper list
    $check = @($parsed)                   # (kept in a variable: Windows PowerShell passes a JSON array on as one item)
    if ($t -and $check.Count -lt 2) { throw 'The CD Catalogue list came out wrong, so nothing was changed.' }
    [IO.File]::WriteAllText($path, $new, (New-Object Text.UTF8Encoding $true))
    return "Added $($Release.Artist) - $($Release.Title) to CD Catalogue."
}

# Tests load everything above (the engine and the helpers) without opening a window.
if ($env:DR_LIBRARY_ONLY -eq '1') { return }

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml

# Folder picker: when this tool needs the user to choose a folder, use
#   $dlg = New-Object HomeTools.FolderDialog; $dlg.Description = '...'; if ($dlg.ShowDialog() -eq 'OK') { $dlg.SelectedPath }
# (Windows' own Explorer-style box), never System.Windows.Forms.FolderBrowserDialog.
# ---------------------------------------------------------------------------
#  Home Tools folder picker (shared helper, v1.00)
#
#  Windows' own Explorer-style "Select Folder" box (IFileOpenDialog with
#  FOS_PICKFOLDERS) in place of the old "Browse For Folder" tree.
#
#  HomeTools.FolderDialog has the same members as
#  System.Windows.Forms.FolderBrowserDialog, so a tool swaps
#      New-Object System.Windows.Forms.FolderBrowserDialog
#  for
#      New-Object HomeTools.FolderDialog
#  and keeps the rest of its code (Description, SelectedPath, ShowDialog,
#  Dispose, the "-eq 'OK'" checks).
#
#  - Description becomes the box's title; SelectedPath is where it opens
#    (or the nearest folder above it that still exists).
#  - ShowDialog() / ShowDialog($owner): $owner can be a WinForms form, a WPF
#    window, a window handle or nothing (then the active window owns it).
#  - Returns [System.Windows.Forms.DialogResult] OK / Cancel when WinForms is
#    loaded, or the text 'OK' / 'Cancel' when it isn't (compares the same).
#  - No generic collections, so it compiles in Windows PowerShell 5.1 and
#    PowerShell 7 alike.
#
#  Canonical copy: E:\Created\_shared\Folder-Picker\Folder-Picker.ps1.
#  Tools are single-file builds, so each tool carries its own copy of this block.
# ---------------------------------------------------------------------------
if (-not ('HomeTools.FolderDialog' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
namespace HomeTools {
    [ComImport, Guid("DC1C5A9C-E88A-4dde-A5A1-60F82A20AEF7")] internal class FileOpenDialogCom { }
    [ComImport, Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IShellItem {
        void BindToHandler(IntPtr pbc, ref Guid bhid, ref Guid riid, out IntPtr ppv);
        void GetParent(out IShellItem ppsi);
        void GetDisplayName(uint sigdnName, [MarshalAs(UnmanagedType.LPWStr)] out string ppszName);
        void GetAttributes(uint sfgaoMask, out uint psfgaoAttribs);
        void Compare(IShellItem psi, uint hint, out int piOrder);
    }
    [ComImport, Guid("42f85136-db7e-439c-85f1-e4075d135fc8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IFileOpenDialog {
        [PreserveSig] int Show(IntPtr parent);
        void SetFileTypes(uint cFileTypes, IntPtr rgFilterSpec);
        void SetFileTypeIndex(uint iFileType);
        void GetFileTypeIndex(out uint piFileType);
        void Advise(IntPtr pfde, out uint pdwCookie);
        void Unadvise(uint dwCookie);
        void SetOptions(uint fos);
        void GetOptions(out uint pfos);
        void SetDefaultFolder(IShellItem psi);
        void SetFolder(IShellItem psi);
        void GetFolder(out IShellItem ppsi);
        void GetCurrentSelection(out IShellItem ppsi);
        void SetFileName([MarshalAs(UnmanagedType.LPWStr)] string pszName);
        void GetFileName([MarshalAs(UnmanagedType.LPWStr)] out string pszName);
        void SetTitle([MarshalAs(UnmanagedType.LPWStr)] string pszTitle);
        void SetOkButtonLabel([MarshalAs(UnmanagedType.LPWStr)] string pszText);
        void SetFileNameLabel([MarshalAs(UnmanagedType.LPWStr)] string pszLabel);
        void GetResult(out IShellItem ppsi);
    }
    public class FolderDialog : IDisposable {
        [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
        private static extern void SHCreateItemFromParsingName(string pszPath, IntPtr pbc, ref Guid riid, out IShellItem ppv);
        [DllImport("user32.dll")] private static extern IntPtr GetActiveWindow();

        public string Description = "";
        public string SelectedPath = "";
        public string InitialDirectory = "";
        public string OkButtonLabel = "";
        public bool ShowNewFolderButton = true;      // kept for FolderBrowserDialog code; the new box always has New folder
        public bool UseDescriptionForTitle = true;
        public bool AutoUpgradeEnabled = true;      // kept for FolderBrowserDialog code; always the new box
        public object RootFolder;                    // kept for FolderBrowserDialog code; not used
        public object Tag;

        public object ShowDialog() { return ShowDialog(null); }

        public object ShowDialog(object owner) {
            IFileOpenDialog dlg = (IFileOpenDialog)new FileOpenDialogCom();
            try {
                uint options;
                dlg.GetOptions(out options);
                dlg.SetOptions(options | 0x20 | 0x40 | 0x800);   // pick folders, file system only, must exist
                if (!string.IsNullOrEmpty(Description)) { dlg.SetTitle(Description.Replace("\r", " ").Replace("\n", " ")); }
                if (!string.IsNullOrEmpty(OkButtonLabel)) { dlg.SetOkButtonLabel(OkButtonLabel); }
                string start = NearestFolder(string.IsNullOrEmpty(SelectedPath) ? InitialDirectory : SelectedPath);
                if (start != null) {
                    try { Guid g = typeof(IShellItem).GUID; IShellItem item; SHCreateItemFromParsingName(start, IntPtr.Zero, ref g, out item); dlg.SetFolder(item); }
                    catch (Exception) { }
                }
                if (dlg.Show(OwnerHandle(owner)) != 0) { return Result("Cancel"); }
                IShellItem result;
                dlg.GetResult(out result);
                string path;
                result.GetDisplayName(0x80058000, out path);   // SIGDN_FILESYSPATH
                SelectedPath = path;
                return Result("OK");
            } finally { Marshal.ReleaseComObject(dlg); }
        }

        public void Reset() { Description = ""; SelectedPath = ""; InitialDirectory = ""; OkButtonLabel = ""; }
        public void Dispose() { }

        private static string NearestFolder(string path) {
            try {
                string p = string.IsNullOrEmpty(path) ? null : path.Trim().Trim('"');
                while (!string.IsNullOrEmpty(p)) {
                    if (Directory.Exists(p)) { return p; }
                    p = Path.GetDirectoryName(p);
                }
            } catch (Exception) { }
            return null;
        }

        private static IntPtr OwnerHandle(object owner) {
            try {
                if (owner is IntPtr) { return (IntPtr)owner; }
                if (owner != null) {
                    PropertyInfo h = owner.GetType().GetProperty("Handle");
                    if (h != null && h.PropertyType == typeof(IntPtr)) { return (IntPtr)h.GetValue(owner, null); }
                    Type helper = FindType("System.Windows.Interop.WindowInteropHelper");   // WPF window
                    if (helper != null) {
                        object w = Activator.CreateInstance(helper, new object[] { owner });
                        return (IntPtr)helper.GetProperty("Handle").GetValue(w, null);
                    }
                }
            } catch (Exception) { }
            return GetActiveWindow();
        }

        private static object Result(string name) {
            Type t = FindType("System.Windows.Forms.DialogResult");
            if (t != null) { return Enum.Parse(t, name); }
            return name;
        }

        private static Type FindType(string fullName) {
            foreach (Assembly a in AppDomain.CurrentDomain.GetAssemblies()) {
                Type t = a.GetType(fullName, false);
                if (t != null) { return t; }
            }
            return null;
        }
    }
}
'@
}

function Get-AssetImage {
    <# A frozen image for a WPF Image or window Icon, or $null if the asset is missing. #>
    param([string]$Name)
    $path = Join-Path $script:AssetsDir $Name
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    if ($Name -like '*.ico') { return [Windows.Media.Imaging.BitmapFrame]::Create((New-Object IO.MemoryStream (, [IO.File]::ReadAllBytes($path))), 'None', 'OnLoad') }   # every size of the .ico, so the taskbar and title bar get a sharp, full-size icon
    return (Get-FileImage $path)
}

function Get-FileImage([string]$Path, [int]$Width = 0) {
    <# A picture file as a frozen image (the file isn't kept open), or $null. #>
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        $img = New-Object Windows.Media.Imaging.BitmapImage
        $img.BeginInit()
        $img.StreamSource = New-Object IO.MemoryStream (, [IO.File]::ReadAllBytes($Path))
        $img.CacheOption = 'OnLoad'
        if ($Width) { $img.DecodePixelWidth = $Width }
        $img.EndInit(); $img.Freeze()
        return $img
    } catch { return $null }   # a picture that can't be read: none shown
}

# ---------------------------------------------------------------------------
#  Look: Light, Dark or System (follow Windows, the default), used from the next start.
#  The colour is $script:AccentColour at the top; there is no colour setting.
# ---------------------------------------------------------------------------
$script:Settings = Get-AppSetting
function Test-DarkLook {
    switch ($script:Settings.Look) {
        'Dark' { return $true }
        'Light' { return $false }
        default {
            try { return ([int](Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name AppsUseLightTheme -ErrorAction Stop).AppsUseLightTheme -eq 0) }
            catch { return $false }   # no Windows look setting to read: use the light look
        }
    }
}
$script:Dark = Test-DarkLook
if ($env:DR_LOOK -eq 'Dark') { $script:Dark = $true } elseif ($env:DR_LOOK -eq 'Light') { $script:Dark = $false }   # only for screenshots
function Get-Mix([string]$A, [string]$B, [double]$Part) {
    <# Colour A mixed with colour B: Part 0 is all B, 1 is all A. #>
    $ca = [Windows.Media.ColorConverter]::ConvertFromString($A); $cb = [Windows.Media.ColorConverter]::ConvertFromString($B)
    $m = { param($x, $y) [byte][Math]::Round($x * $Part + $y * (1 - $Part)) }
    return '#{0:X2}{1:X2}{2:X2}' -f (& $m $ca.R $cb.R), (& $m $ca.G $cb.G), (& $m $ca.B $cb.B)
}
$tint = if ($script:Dark) {
    @{ Accent = '#E3A46E'; Select = (Get-Mix $script:AccentColour '#17120E' 0.46); Hover = (Get-Mix $script:AccentColour '#17120E' 0.16); Band = (Get-Mix $script:AccentColour '#17120E' 0.06) }
} else {
    @{ Accent = $script:FillColour; Select = (Get-Mix $script:AccentColour '#FFFFFF' 0.30); Hover = (Get-Mix $script:AccentColour '#FFFFFF' 0.08); Band = (Get-Mix $script:AccentColour '#FFFFFF' 0.04) }
}
$script:Palette = if ($script:Dark) {
    @{ Page = '#17120E'; Card = '#211A15'; Line = '#3B2F26'; ScrollThumb = '#3B2F26'; Ink = '#F5F1EE'; Soft = '#CDC3BB'; AccentInk = '#FFFFFF'
       Field = '#120E0B'; Good = '#6CC796'; Warn = '#E8B04E'; Bad = '#F07D7D' }
} else {
    @{ Page = '#F7F1EC'; Card = '#FFFFFF'; Line = '#E3D5C9'; ScrollThumb = '#93877C'; Ink = '#1C140E'; Soft = '#54493F'; AccentInk = '#FFFFFF'
       Field = '#FFFFFF'; Good = '#1F7A4D'; Warn = '#9A5B00'; Bad = '#B3261E' }
}
foreach ($k in $tint.Keys) { $script:Palette[$k] = $tint[$k] }
$script:Palette['Fill'] = $script:FillColour   # buttons, ticks and marks: white text on it stays readable in both looks
$script:BrushConv = New-Object Windows.Media.BrushConverter
function Get-Brush([string]$Key) { return $script:BrushConv.ConvertFromString($script:Palette[$Key]) }

function Set-TitleBar([Windows.Window]$Window) {
    <# A dark title bar in the dark look (Windows 10 20H1 and later; older Windows ignores it). #>
    if (-not $script:Dark) { return }
    try {
        if (-not ('DrDwm' -as [type])) { Add-Type -Namespace '' -Name 'DrDwm' -MemberDefinition '[DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(System.IntPtr h, int a, ref int v, int s);' }
        $h = (New-Object Windows.Interop.WindowInteropHelper $Window).EnsureHandle()
        $on = 1; [void][DrDwm]::DwmSetWindowAttribute($h, 20, [ref]$on, 4)
    } catch { Write-Verbose 'no dark title bar' }
}

function Expand-Xaml([string]$Xaml) {
    <# Puts the look's colours into a window's XAML ({Page}, {Ink} ...) and the shared styles in place of STYLES. #>
    $Xaml = $Xaml.Replace('STYLES', $script:Styles)
    foreach ($k in $script:Palette.Keys) { $Xaml = $Xaml.Replace("{$k}", $script:Palette[$k]) }
    return $Xaml
}

function New-XamlWindow {
    param([Parameter(Mandatory)][string]$Xaml, [Windows.Window]$Owner)
    $w = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader ([xml](Expand-Xaml $Xaml))))
    if ($Owner) { $w.Owner = $Owner; $w.Icon = $Owner.Icon }
    elseif ($script:AppIcon) { $w.Icon = $script:AppIcon }
    $w.Add_SourceInitialized({ Set-TitleBar $this })
    return $w
}
$script:AppIcon = Get-AssetImage 'Disc-Ripper.ico'

# Shared styles: rounded buttons, slim scroll bars (as the Home Launcher's), text boxes, drop-downs, tick
# boxes, round choice buttons, the tab pills, list rows, menus, progress bars and tables.
$script:Styles = @'
    <Style TargetType="Button">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Background" Value="{Card}"/><Setter Property="BorderBrush" Value="{Line}"/>
      <Setter Property="Padding" Value="14,6"/><Setter Property="Margin" Value="0,0,8,0"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="B" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="6" Padding="{TemplateBinding Padding}" RenderTransformOrigin="0.5,0.5">
          <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsPressed" Value="True">
            <Setter TargetName="B" Property="Background" Value="{Select}"/><Setter TargetName="B" Property="BorderBrush" Value="{Accent}"/>
            <Setter TargetName="B" Property="RenderTransform"><Setter.Value><ScaleTransform ScaleX="0.96" ScaleY="0.96"/></Setter.Value></Setter>
          </Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.5"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Accent" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Background" Value="{Fill}"/><Setter Property="Foreground" Value="{AccentInk}"/><Setter Property="BorderBrush" Value="{Fill}"/><Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="B" Background="{TemplateBinding Background}" BorderThickness="0" CornerRadius="6" Padding="{TemplateBinding Padding}" RenderTransformOrigin="0.5,0.5">
          <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Opacity" Value="0.88"/></Trigger>
          <Trigger Property="IsPressed" Value="True">
            <Setter TargetName="B" Property="Opacity" Value="0.7"/>
            <Setter TargetName="B" Property="RenderTransform"><Setter.Value><ScaleTransform ScaleX="0.96" ScaleY="0.96"/></Setter.Value></Setter>
          </Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.45"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Small" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Padding" Value="10,4"/><Setter Property="Margin" Value="0,0,6,0"/><Setter Property="FontSize" Value="13"/>
    </Style>
    <Style x:Key="BuThumb" TargetType="Thumb">
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Thumb">
        <Border x:Name="T" CornerRadius="4" Background="{ScrollThumb}"/>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="T" Property="Background" Value="{Soft}"/></Trigger>
          <Trigger Property="IsDragging" Value="True"><Setter TargetName="T" Property="Background" Value="{Accent}"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="BuPage" TargetType="RepeatButton">
      <Setter Property="Focusable" Value="False"/><Setter Property="IsTabStop" Value="False"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="RepeatButton"><Border Background="Transparent"/></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ScrollBar">
      <Setter Property="Background" Value="Transparent"/>
      <Style.Triggers>
        <Trigger Property="Orientation" Value="Vertical">
          <Setter Property="Width" Value="12"/><Setter Property="MinWidth" Value="12"/>
          <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ScrollBar">
            <Grid Background="Transparent">
              <Track x:Name="PART_Track" IsDirectionReversed="True" Width="6" HorizontalAlignment="Center" Margin="0,3">
                <Track.DecreaseRepeatButton><RepeatButton Style="{StaticResource BuPage}" Command="ScrollBar.PageUpCommand"/></Track.DecreaseRepeatButton>
                <Track.Thumb><Thumb Style="{StaticResource BuThumb}"/></Track.Thumb>
                <Track.IncreaseRepeatButton><RepeatButton Style="{StaticResource BuPage}" Command="ScrollBar.PageDownCommand"/></Track.IncreaseRepeatButton>
              </Track>
            </Grid>
            <ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="PART_Track" Property="Width" Value="9"/></Trigger></ControlTemplate.Triggers>
          </ControlTemplate></Setter.Value></Setter>
        </Trigger>
        <Trigger Property="Orientation" Value="Horizontal">
          <Setter Property="Height" Value="12"/><Setter Property="MinHeight" Value="12"/>
          <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ScrollBar">
            <Grid Background="Transparent">
              <Track x:Name="PART_Track" Height="6" VerticalAlignment="Center" Margin="3,0">
                <Track.DecreaseRepeatButton><RepeatButton Style="{StaticResource BuPage}" Command="ScrollBar.PageLeftCommand"/></Track.DecreaseRepeatButton>
                <Track.Thumb><Thumb Style="{StaticResource BuThumb}"/></Track.Thumb>
                <Track.IncreaseRepeatButton><RepeatButton Style="{StaticResource BuPage}" Command="ScrollBar.PageRightCommand"/></Track.IncreaseRepeatButton>
              </Track>
            </Grid>
            <ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="PART_Track" Property="Height" Value="9"/></Trigger></ControlTemplate.Triggers>
          </ControlTemplate></Setter.Value></Setter>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style TargetType="ProgressBar">
      <Setter Property="Height" Value="4"/><Setter Property="Minimum" Value="0"/><Setter Property="Maximum" Value="100"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ProgressBar">
        <Grid>
          <Border x:Name="PART_Track" CornerRadius="2" Background="{Line}"/>
          <Border x:Name="PART_Indicator" CornerRadius="2" Background="{Accent}" HorizontalAlignment="Left"/>
        </Grid>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="TextBox">
      <Setter Property="Background" Value="{Field}"/><Setter Property="Foreground" Value="{Ink}"/><Setter Property="BorderBrush" Value="{Line}"/>
      <Setter Property="CaretBrush" Value="{Ink}"/><Setter Property="Padding" Value="8,0"/><Setter Property="VerticalContentAlignment" Value="Center"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="TextBox">
        <Border x:Name="B" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="6">
          <ScrollViewer x:Name="PART_ContentHost" Margin="{TemplateBinding Padding}" VerticalAlignment="{TemplateBinding VerticalContentAlignment}"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="B" Property="BorderBrush" Value="{Accent}"/></Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.5"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ListBox"><Setter Property="Foreground" Value="{Ink}"/></Style>
    <Style TargetType="ListBoxItem">
      <Setter Property="Padding" Value="0"/><Setter Property="HorizontalContentAlignment" Value="Stretch"/><Setter Property="Foreground" Value="{Ink}"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ListBoxItem">
        <Border x:Name="B" Background="Transparent" Padding="10,7" CornerRadius="6" Margin="0,0,0,2"><ContentPresenter/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsSelected" Value="True"><Setter TargetName="B" Property="Background" Value="{Select}"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="RadioButton">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Margin" Value="0,8,0,0"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="RadioButton">
        <StackPanel Orientation="Horizontal" Background="Transparent">
          <Border x:Name="Ring" Width="18" Height="18" CornerRadius="9" Background="{Field}" BorderBrush="{Line}" BorderThickness="1" VerticalAlignment="Center">
            <Ellipse x:Name="Dot" Width="8" Height="8" Fill="{AccentInk}" Visibility="Collapsed"/>
          </Border>
          <ContentPresenter Margin="10,0,0,0" VerticalAlignment="Center" TextElement.Foreground="{TemplateBinding Foreground}"/>
        </StackPanel>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Ring" Property="BorderBrush" Value="{Accent}"/></Trigger>
          <Trigger Property="IsChecked" Value="True">
            <Setter TargetName="Ring" Property="Background" Value="{Fill}"/><Setter TargetName="Ring" Property="BorderBrush" Value="{Fill}"/>
            <Setter TargetName="Dot" Property="Visibility" Value="Visible"/>
          </Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="TabPill" TargetType="RadioButton">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Margin" Value="0,0,6,0"/><Setter Property="Cursor" Value="Hand"/><Setter Property="GroupName" Value="Tabs"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="RadioButton">
        <Border x:Name="B" Background="{Card}" BorderBrush="{Line}" BorderThickness="1" CornerRadius="17" Padding="14,7">
          <ContentPresenter VerticalAlignment="Center" TextElement.Foreground="{TemplateBinding Foreground}"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsChecked" Value="True">
            <Setter TargetName="B" Property="Background" Value="{Fill}"/><Setter TargetName="B" Property="BorderBrush" Value="{Fill}"/>
            <Setter Property="Foreground" Value="{AccentInk}"/><Setter Property="FontWeight" Value="SemiBold"/>
          </Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="CheckBox">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="CheckBox">
        <StackPanel Orientation="Horizontal" Background="Transparent">
          <Border x:Name="Box" Width="18" Height="18" CornerRadius="4" Background="{Field}" BorderBrush="{Line}" BorderThickness="1" VerticalAlignment="Center">
            <TextBlock x:Name="Tick" Text="&#xE73E;" FontFamily="Segoe MDL2 Assets" FontSize="11" Foreground="{AccentInk}" HorizontalAlignment="Center" VerticalAlignment="Center" Visibility="Collapsed"/>
          </Border>
          <ContentPresenter Margin="10,0,0,0" VerticalAlignment="Center" TextElement.Foreground="{TemplateBinding Foreground}"/>
        </StackPanel>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Box" Property="BorderBrush" Value="{Accent}"/></Trigger>
          <Trigger Property="IsChecked" Value="True">
            <Setter TargetName="Box" Property="Background" Value="{Fill}"/><Setter TargetName="Box" Property="BorderBrush" Value="{Fill}"/>
            <Setter TargetName="Tick" Property="Visibility" Value="Visible"/>
          </Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ContextMenu">
      <Setter Property="Background" Value="{Card}"/><Setter Property="Foreground" Value="{Ink}"/><Setter Property="BorderBrush" Value="{Line}"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ContextMenu">
        <Border Background="{Card}" BorderBrush="{Line}" BorderThickness="1" CornerRadius="6" Padding="4"><StackPanel IsItemsHost="True"/></Border>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="MenuItem">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="MenuItem">
        <Border x:Name="Bd" Background="Transparent" CornerRadius="4" Padding="12,6"><ContentPresenter ContentSource="Header"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsHighlighted" Value="True"><Setter TargetName="Bd" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="Bd" Property="Opacity" Value="0.45"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="Separator">
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Separator"><Border Height="1" Background="{Line}" Margin="6,4"/></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Card" TargetType="Border">
      <Setter Property="Background" Value="{Card}"/><Setter Property="BorderBrush" Value="{Line}"/><Setter Property="BorderThickness" Value="1"/><Setter Property="CornerRadius" Value="8"/>
    </Style>
    <Style x:Key="Section" TargetType="TextBlock">
      <Setter Property="FontSize" Value="13"/><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="Foreground" Value="{Accent}"/><Setter Property="Margin" Value="0,18,0,6"/>
    </Style>
    <Style x:Key="IconText" TargetType="TextBlock">
      <Setter Property="FontFamily" Value="Segoe MDL2 Assets"/><Setter Property="FontSize" Value="13"/><Setter Property="VerticalAlignment" Value="Center"/><Setter Property="Margin" Value="0,1,8,0"/>
    </Style>
    <Style TargetType="ToolTip">
      <Setter Property="Background" Value="{Card}"/><Setter Property="Foreground" Value="{Ink}"/><Setter Property="BorderBrush" Value="{Line}"/>
    </Style>
    <Style x:Key="Pill" TargetType="Border">
      <Setter Property="CornerRadius" Value="10"/><Setter Property="Padding" Value="9,2,9,3"/><Setter Property="HorizontalAlignment" Value="Left"/><Setter Property="VerticalAlignment" Value="Center"/>
    </Style>
    <Style x:Key="PillText" TargetType="TextBlock">
      <Setter Property="Foreground" Value="#FFFFFF"/><Setter Property="FontSize" Value="12"/><Setter Property="FontWeight" Value="Bold"/>
    </Style>
    <Style x:Key="ComboToggle" TargetType="ToggleButton">
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ToggleButton">
        <Border x:Name="B" Background="{Field}" BorderBrush="{Line}" BorderThickness="1" CornerRadius="6">
          <TextBlock Text="&#xE70D;" FontFamily="Segoe MDL2 Assets" FontSize="10" Foreground="{Soft}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,12,0"/>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="BorderBrush" Value="{Accent}"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ComboBox">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Height" Value="34"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ComboBox">
        <Grid>
          <ToggleButton Style="{StaticResource ComboToggle}" Focusable="False" ClickMode="Press"
                        IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}"/>
          <ContentPresenter Content="{TemplateBinding SelectionBoxItem}" Margin="10,0,32,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
          <Popup IsOpen="{TemplateBinding IsDropDownOpen}" Placement="Bottom" AllowsTransparency="True" Focusable="False" PopupAnimation="Fade">
            <Border Background="{Card}" BorderBrush="{Line}" BorderThickness="1" CornerRadius="6" Padding="4" Margin="0,4,0,0"
                    MinWidth="{Binding ActualWidth, RelativeSource={RelativeSource TemplatedParent}}">
              <ScrollViewer MaxHeight="360" VerticalScrollBarVisibility="Auto"><ItemsPresenter/></ScrollViewer>
            </Border>
          </Popup>
        </Grid>
      </ControlTemplate></Setter.Value></Setter>
      <Style.Triggers><Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.5"/></Trigger></Style.Triggers>
    </Style>
    <Style TargetType="ComboBoxItem">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ComboBoxItem">
        <Border x:Name="B" Background="Transparent" Padding="10,7" CornerRadius="4"><ContentPresenter/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsHighlighted" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsSelected" Value="True"><Setter TargetName="B" Property="Background" Value="{Select}"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Label" TargetType="TextBlock">
      <Setter Property="Foreground" Value="{Soft}"/><Setter Property="FontSize" Value="12.5"/><Setter Property="Margin" Value="0,10,0,4"/>
    </Style>
    <Style x:Key="Field" TargetType="TextBox" BasedOn="{StaticResource {x:Type TextBox}}">
      <Setter Property="Height" Value="34"/>
    </Style>
'@

#region MESSAGES
# ---------------------------------------------------------------------------
#  Messages and questions in the app's own look (not Windows' grey MessageBox)
# ---------------------------------------------------------------------------
$script:MessageXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        SizeToContent="Height" Width="580" ResizeMode="NoResize" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="14" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <StackPanel Margin="22,18,22,16">
    <TextBlock x:Name="MsgText" TextWrapping="Wrap" LineHeight="21"/>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,18,0,0">
      <Button x:Name="MsgYes" Style="{StaticResource Accent}" MinWidth="84" IsDefault="True"/>
      <Button x:Name="MsgNo" MinWidth="84" Margin="0" IsCancel="True"/>
    </StackPanel>
  </StackPanel>
</Window>
'@

function Show-AppMessage {
    <# A message, or a question (with -NoText: $true for the first button). #>
    param([Parameter(Mandatory)][string]$Text, [string]$Title = $script:AppName, [string]$YesText = 'OK', [string]$NoText,
          [Windows.Window]$Owner = $script:Window)
    if ($env:DR_AUTO_ANSWER) { Write-AppLog "TEST message: $Text"; return ($env:DR_AUTO_ANSWER -eq 'yes') }   # tests: no dialog
    $w = New-XamlWindow $script:MessageXaml $Owner
    if (-not $Owner) { $w.WindowStartupLocation = 'CenterScreen' }
    $w.Title = $Title
    $w.FindName('MsgText').Text = $Text
    $yes = $w.FindName('MsgYes'); $no = $w.FindName('MsgNo')
    $yes.Content = $YesText
    if ($NoText) { $no.Content = $NoText } else { $no.Visibility = 'Collapsed'; $yes.Margin = '0'; $yes.IsCancel = $true }
    $script:MsgAnswer = $false
    $yes.Add_Click({ $script:MsgAnswer = $true; [Windows.Window]::GetWindow($this).Close() })
    $no.Add_Click({ [Windows.Window]::GetWindow($this).Close() })
    [void]$w.ShowDialog()
    return $script:MsgAnswer
}
#endregion MESSAGES

#region ABOUT-BOX
# ---------------------------------------------------------------------------
#  About box (house style): logo, name, version, the one-line description,
#  the copyright and MIT licence, the repo link and where settings live.
# ---------------------------------------------------------------------------
$script:AboutXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        SizeToContent="WidthAndHeight" ResizeMode="NoResize" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="13" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <StackPanel Margin="24" MaxWidth="600">
    <StackPanel Orientation="Horizontal">
      <Image x:Name="AboutLogo" Width="64" Height="64" Margin="0,0,16,0" RenderOptions.BitmapScalingMode="HighQuality"/>
      <StackPanel VerticalAlignment="Center">
        <TextBlock x:Name="AboutName" FontSize="20" FontWeight="SemiBold" TextWrapping="Wrap"/>
        <TextBlock x:Name="AboutVersion" Foreground="{Soft}"/>
      </StackPanel>
    </StackPanel>
    <TextBlock x:Name="AboutDescription" TextWrapping="Wrap" Margin="0,14,0,0"/>
    <TextBlock x:Name="AboutWhat" TextWrapping="Wrap" Margin="0,10,0,0"/>
    <TextBlock x:Name="AboutData" TextWrapping="Wrap" Margin="0,10,0,0" Foreground="{Soft}"/>
    <TextBlock Margin="0,10,0,0"><Hyperlink x:Name="AboutRepo" Foreground="{Accent}"><Run x:Name="AboutRepoText"/></Hyperlink></TextBlock>
    <TextBlock x:Name="AboutCopyright" Margin="0,4,0,0" Foreground="{Soft}"/>
    <Button x:Name="AboutClose" Content="Close" HorizontalAlignment="Right" MinWidth="80" Margin="0,16,0,0" IsDefault="True" IsCancel="True"/>
  </StackPanel>
</Window>
'@

function Show-About {
    param([Windows.Window]$Owner)
    $w = New-XamlWindow $script:AboutXaml $Owner
    $w.Title = "About $script:AppName"
    $w.FindName('AboutLogo').Source       = Get-AssetImage 'Disc-Ripper.png'
    $w.FindName('AboutName').Text         = $script:AppName
    $w.FindName('AboutVersion').Text      = "Version $script:AppVersion"
    $w.FindName('AboutDescription').Text  = "$script:Description."
    $w.FindName('AboutWhat').Text         = 'Films (DVD & Blu-ray) rips with MakeMKV, shrinks with HandBrake and files each film as "Film (Year)\Film (Year).mkv" (TV as "Show\Season 01\Show - S01E01.mkv"), one disc ripping while the last one shrinks. Music CDs looks the CD up on MusicBrainz and makes tagged MP3s with the cover, using ffmpeg. When a disc goes in, the right tab is picked for it.'
    $w.FindName('AboutData').Text         = "Your settings and the films queue: $script:DataDir`nRips and shrinks in progress: $(Get-WorkFolder)`nIt uses the internet only to look discs up (MusicBrainz, the Cover Art Archive and, with your own key, TMDb). Your discs are only read."
    $w.FindName('AboutRepoText').Text     = $script:RepoUrl
    $w.FindName('AboutRepo').NavigateUri  = [Uri]$script:RepoUrl
    $w.FindName('AboutRepo').Add_RequestNavigate({ param($s, $e) Start-Process $e.Uri.AbsoluteUri; $e.Handled = $true })
    $w.FindName('AboutCopyright').Text    = "$script:Copyright  $script:Dot  MIT licence"
    $w.FindName('AboutClose').Add_Click({ [Windows.Window]::GetWindow($this).Close() })
    [void]$w.ShowDialog()
}
#endregion ABOUT-BOX

# ---------------------------------------------------------------------------
#  Help
# ---------------------------------------------------------------------------
$script:HelpText = @'
=== Getting started
## What it does
Disc Ripper copies your own DVDs, Blu-rays and music CDs onto your PC. Films and TV go into a tidy library that Plex, Jellyfin and Emby understand; music CDs become MP3s with their names, album details and cover filled in. Your discs are only read, never changed.
## What you need
- Films: MakeMKV (makemkv.com) reads DVDs and Blu-rays, and HandBrakeCLI (HandBrake's command-line version, free) shrinks them.
- Music CDs: ffmpeg (free) makes the MP3s.
- Disc Ripper finds them by itself in the usual places; Settings shows what it found, lets you point at them, and has an Install button for each (it opens winget, Windows' own installer, in its own window, so you see and answer its questions).
MakeMKV is free while in beta; it needs its current beta key (from the makemkv.com forum) or a bought key. If its key or beta has run out, Disc Ripper says so: enter a new key in MakeMKV's own window (Help, Register), then rip again.
## First time
1. The first time, Disc Ripper asks where your Films, TV and Music folders are. Pick them, then click Save and start (Later skips it for now). You can change them any time in Settings.
2. Put a disc in. Disc Ripper notices and reads it (you can turn that off in Settings and press Read disc instead), and picks the right tab: Films for a DVD or Blu-ray, Music CDs for a music CD.
If the PC has more than one disc drive, pick the one to use at the top. Eject opens the drive.

=== Films
## Reading the disc
Read disc asks MakeMKV what's on the disc (it takes a minute or so, longer for a Blu-ray). Each title is listed with its length, size and chapters. The longest one is ticked as the Main feature; that's usually the film. Tick any others you want too (extras, or each episode of a TV disc).
## Naming a film
- Film: type the film's name (it's filled in from the disc's label as a start; Clear empties it) and its year.
- Look up on TMDb finds the film on The Movie Database and fills in the proper name and year: it needs your own free TMDb key, which you put in Settings (Get a key opens the page). Without one, just type the name and year.
- The film is saved as Films\Film (Year)\Film (Year).mkv. Other ticked titles go in Films\Film (Year)\Other\, which Plex and Jellyfin show as extras.
## TV episodes
Type the show's name, the season and the first episode's number. Each ticked title becomes the next episode, in order: TV\Show\Season 01\Show - S01E01.mkv, S01E02 and so on.
## Shrinking
Shrink with: the HandBrake preset used to make the files smaller (Settings has one for Blu-rays and one for DVDs). "Don't shrink - keep MKV" keeps MakeMKV's copy as it is: the best quality, but a Blu-ray film can be 25 to 40 GB.
Add to queue puts each ticked title on the queue. A file is never written over: if the name's taken, " (2)" is added.

=== The queue
## How it works
Each title is ripped (MakeMKV copies it off the disc into the work folder), then shrunk (HandBrakeCLI), then moved into your library under its proper name.
- One title rips while another shrinks, so you can put the next disc in as soon as the last one is ripped; it doesn't have to wait for the shrinking.
- A title waits if its disc isn't in the drive, and starts when you put it back.
## The buttons
- The bars show how far each step has got.
- Pause holds a title before its next step (a running step finishes first); Resume lets it go on.
- Move up and Move down change the order.
- Remove takes a title off the list, stopping it if it's running, and its work files are deleted.
- Open folder shows where it went. Clear finished takes the titles that have finished (or failed) off the list.
- Eject after ripping (Settings) opens the drive when the last title from a disc has been ripped.
## Safe by design
The work files are deleted only once the film is safely in its place. If shrinking fails, the ripped MKV stays in the work folder. The queue is kept if you close Disc Ripper: titles that were running start their step again next time.

=== Music CDs
## Reading the CD
Read disc reads the CD's table of contents (where each track starts) and works out its MusicBrainz Disc ID, then asks MusicBrainz (musicbrainz.org, a free music encyclopedia) which album it is. If MusicBrainz knows several versions (different countries or years), Which version is yours? lists them with their year, country, label and barcode to pick from. The cover comes from the Cover Art Archive.
## Checking the details
The artist, album, year and genre, and each track's title and artist, can all be changed. Untick any tracks you don't want; Tick all and Untick all tick or untick every track at once.
## When it isn't found
- Busy: MusicBrainz is sometimes too busy to answer. Disc Ripper asks again by itself (up to four times, waiting a little longer each time) and says so; if it still can't get an answer, press Read disc again a minute later.
- GnuDB: a second free list of CDs, asked when MusicBrainz is busy or doesn't know a CD. GnuDB asks every program for an email address it could reach the user at, so it's only used once you've put your email in Settings (it's sent with each GnuDB look-up). GnuDB's names are typed in by its users and it has no covers, so check them.
- Not found: if neither knows the CD, type the details in yourself. Add to MusicBrainz opens MusicBrainz' own page for adding this CD (you'd need a free account there), so the next person finds it.
## Ripping
Rip CD reads each track straight off the CD and makes an MP3 of it with ffmpeg, with its tags (title, artist, album artist, album, year, genre, track and disc number) and the cover inside it.
- The cover is also saved beside the MP3s (cover.jpg, folder.jpg, both or neither: Settings).
- Stop stops after the track being read. With Eject the CD when it's been ripped ticked (Settings), the drive opens once every track is done.
- A scratched CD: each bit is read up to six times; a bit that still won't read becomes a moment of silence, and the track says how many.
## Where the MP3s go
The Music folder, named by the pattern in Settings. The usual one is {AlbumArtist}\{Album}\{Artist} - {Title}, such as Music\The Band\The Album\The Band - The Song.mp3.
- The fields you can use are {AlbumArtist}, {Artist}, {Album}, {Year}, {Track} (01, 02 ...), {Disc}, {Title} and {Genre}; a backslash makes a folder.
- Anything Windows doesn't allow in a name is swapped or left out.
- Quality (Settings): 320 kbps (plays everywhere), the same size for every second and the most widely played, or V0 (the best variable bit rate, a little smaller).
## Also add to CD Catalogue
If you use CD Catalogue (another Home tool), tick this and the CD is added to its list too, with its tracks and cover. That only happens while CD Catalogue is closed, a backup of its list is made first (in Disc Ripper's folder) and a CD that's already there isn't added twice.

=== More
## Keyboard
- F1: this Help.
- F5: Read disc.
- Esc in a type-in box: clear it.
## Settings
- Folders: Films, TV, Music and the work folder (rips in progress; a Blu-ray needs up to 50 GB free there).
- Programs: where MakeMKV, HandBrakeCLI and ffmpeg are, with Install buttons.
- Shrinking: the presets for Blu-rays and DVDs, and whether to keep every audio track and subtitle (otherwise HandBrake keeps its usual choice).
- Music: quality, naming pattern, the cover picture's name and your email for GnuDB (optional).
- TMDb key.
- Eject after ripping, eject after a CD, and read discs as soon as they go in.
- Look: Light, Dark or the same as Windows (used from the next start).
- Settings stays open after Save; Close shuts it.
## Where things are kept
Your settings, TMDb key (encrypted for your Windows account) and the films queue are in %APPDATA%\Disc Ripper. Rips in progress are in the work folder (Settings). About shows the full paths.
## Please note
Only copy discs you own, for your own use, as the law where you live allows.
This product uses the TMDB API but is not endorsed or certified by TMDB. Album details and Disc IDs come from MusicBrainz (and GnuDB, if you use it) and covers from the Cover Art Archive. MakeMKV, HandBrake and ffmpeg are separate programs with their own licences; Disc Ripper only runs them.
'@

function Show-Help {
    <# Help, one page per topic (buttons along the top). -Topic opens a page, such as More. #>
    param([string]$Topic = 'Getting started', $Owner = $script:Window)
    $x = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="1100" Height="880" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="14.5" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <DockPanel Margin="24,18,24,16">
    <WrapPanel x:Name="HelpTabs" DockPanel.Dock="Top" Margin="0,0,0,14"/>
    <Button x:Name="HelpClose" DockPanel.Dock="Bottom" Content="Close" HorizontalAlignment="Right" MinWidth="80" Margin="0,14,0,0" IsCancel="True" IsDefault="True"/>
    <Border BorderBrush="{Line}" BorderThickness="0,1,0,0" Padding="0,10,0,0">
      <ScrollViewer x:Name="HelpScroll" VerticalScrollBarVisibility="Auto"><StackPanel x:Name="HelpHost" Margin="0,0,14,0" MaxWidth="880" HorizontalAlignment="Left"/></ScrollViewer>
    </Border>
  </DockPanel>
</Window>
'@
    $w = New-XamlWindow $x $Owner
    $w.Title = "$script:AppName Help"
    $pages = [ordered]@{}
    $name = ''
    foreach ($line in ($script:HelpText -split "`r?`n")) {
        if ($line -match '^=== (.+)$') { $name = $Matches[1]; $pages[$name] = New-Object System.Collections.Generic.List[string]; continue }
        if ($name) { $pages[$name].Add($line) }
    }
    $state = @{ Window = $w; Pages = $pages; Host = $w.FindName('HelpHost'); Scroll = $w.FindName('HelpScroll'); Tabs = $w.FindName('HelpTabs'); Buttons = @{} }
    $state.Show = {
        param($st, [string]$Page)
        $hostPanel = $st.Host
        $hostPanel.Children.Clear()
        foreach ($k in $st.Buttons.Keys) {
            $b = $st.Buttons[$k]
            if ($k -eq $Page) { $b.Style = $st.Window.FindResource('Accent') } else { $b.ClearValue([Windows.FrameworkElement]::StyleProperty) }
        }
        $title = New-Object Windows.Controls.TextBlock
        $title.Text = $Page; $title.FontSize = 22; $title.FontWeight = 'SemiBold'; $title.Margin = '0,0,0,4'
        [void]$hostPanel.Children.Add($title)
        foreach ($line in $st.Pages[$Page]) {
            if (-not $line.Trim()) { continue }
            $tb = New-Object Windows.Controls.TextBlock
            $tb.TextWrapping = 'Wrap'; $tb.LineHeight = 22
            if ($line -match '^## (.+)$') {
                $tb.Text = $Matches[1]; $tb.FontWeight = 'SemiBold'; $tb.FontSize = 16; $tb.Foreground = Get-Brush 'Accent'; $tb.Margin = '0,16,0,6'
                [void]$hostPanel.Children.Add($tb); continue
            }
            $mark = ''
            if ($line -match '^(\d+)\. (.+)$') { $mark = "$($Matches[1])."; $line = $Matches[2] }
            elseif ($line -match '^- (.+)$') { $mark = [string][char]0x2022; $line = $Matches[1] }
            if ($mark) {
                $row = New-Object Windows.Controls.DockPanel
                $row.Margin = '6,2,0,4'
                $m = New-Object Windows.Controls.TextBlock
                $m.Text = $mark; $m.Width = 26; $m.Foreground = Get-Brush 'Accent'; $m.FontWeight = 'SemiBold'; $m.LineHeight = 22
                [Windows.Controls.DockPanel]::SetDock($m, 'Left')
                $tb.Text = $line
                [void]$row.Children.Add($m); [void]$row.Children.Add($tb)
                [void]$hostPanel.Children.Add($row); continue
            }
            $tb.Text = $line; $tb.Margin = '0,0,0,6'
            [void]$hostPanel.Children.Add($tb)
        }
        $st.Scroll.ScrollToTop()
    }
    foreach ($p in $pages.Keys) {
        $b = New-Object Windows.Controls.Button
        $b.Content = $p; $b.Margin = '0,0,8,8'; $b.MinWidth = 90; $b.Tag = @{ St = $state; Page = $p }
        $b.Add_Click({ & $this.Tag.St.Show $this.Tag.St $this.Tag.Page })
        $state.Buttons[$p] = $b
        [void]$state.Tabs.Children.Add($b)
    }
    if (-not $pages.Contains($Topic)) { $Topic = @($pages.Keys)[0] }
    & $state.Show $state $Topic
    $w.FindName('HelpClose').Add_Click({ [Windows.Window]::GetWindow($this).Close() })
    [void]$w.ShowDialog()
}

# ---------------------------------------------------------------------------
#  Type-in boxes: every one has a Clear button beside it (Esc clears it too).
#  Name a box TxtX and its button ClrTxtX; Register-ClearButtons wires them up.
# ---------------------------------------------------------------------------
function Get-BoxXaml([string]$Name, [string]$Width = '', [string]$Tip = '') {
    $w = if ($Width) { " Width=`"$Width`"" } else { '' }
    $t = if ($Tip) { " ToolTip=`"$Tip`"" } else { '' }
    return "<DockPanel><Button x:Name=`"Clr$Name`" DockPanel.Dock=`"Right`" Content=`"Clear`" Style=`"{StaticResource Small}`" Margin=`"6,0,0,0`" IsEnabled=`"False`" ToolTip=`"Empty this box (Esc)`"/><TextBox x:Name=`"$Name`" Style=`"{StaticResource Field}`"$w$t HorizontalAlignment=`"Stretch`"/></DockPanel>"
}

function Expand-Boxes([string]$Xaml) {
    <# BOX:Name or BOX:Name:Width in a window's XAML becomes a box with its Clear button. #>
    return [regex]::Replace($Xaml, 'BOX:(\w+)(?::(\d+))?', { param($m) Get-BoxXaml $m.Groups[1].Value $m.Groups[2].Value })
}

function Register-ClearButtons([Windows.Window]$Window) {
    $find = {
        param($node)
        foreach ($c in [Windows.LogicalTreeHelper]::GetChildren($node)) {
            if ($c -is [Windows.Controls.Button] -and $c.Name -like 'ClrTxt*') { $c }
            if ($c -is [Windows.DependencyObject]) { & $find $c }
        }
    }
    foreach ($b in @(& $find $Window)) {
        $box = $Window.FindName($b.Name.Substring(3))
        if (-not $box) { continue }
        $b.Tag = $box; $box.Tag = $b
        $b.IsEnabled = [bool]$box.Text
        $b.Add_Click({ $this.Tag.Clear(); [void]$this.Tag.Focus() })
        $box.Add_TextChanged({ if ($this.Tag -is [Windows.Controls.Button]) { $this.Tag.IsEnabled = [bool]$this.Text } })
        $box.Add_PreviewKeyDown({ param($s, $e) if ($e.Key -eq 'Escape' -and $s.Text) { $s.Clear(); $e.Handled = $true } })
    }
}

function Select-Folder([string]$Title, [string]$Start, $Owner) {
    $dlg = New-Object HomeTools.FolderDialog
    $dlg.Description = $Title
    if ($Start) { $dlg.SelectedPath = $Start }
    if ($dlg.ShowDialog($Owner) -ne 'OK') { return $null }
    $p = $dlg.SelectedPath.TrimEnd('\')
    if ($p.Length -eq 2) { $p += '\' }
    return $p
}

function Select-ExeFile([string]$Title, [string]$FileName, [string]$Start, $Owner) {
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Title = $Title
    $dlg.Filter = "$FileName|$FileName|Programs (*.exe)|*.exe"
    if ($Start -and (Test-Path -LiteralPath (Split-Path -Parent $Start))) { $dlg.InitialDirectory = Split-Path -Parent $Start }
    if (-not $dlg.ShowDialog($Owner)) { return $null }
    return $dlg.FileName
}

# ---------------------------------------------------------------------------
#  Background work (look-ups on the internet), so the window never stops.
#  The helpers it needs are copied into its own runspace; Done runs back on
#  the window's thread with the answer (or the error).
# ---------------------------------------------------------------------------
$script:Works = New-Object Collections.ArrayList
function Start-Work {
    param([scriptblock]$Work, [object[]]$Arguments = @(), [scriptblock]$Done)
    $iss = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    foreach ($n in 'Write-AppLog', 'Invoke-WebJson', 'Get-WebStatus', 'Test-WebRetry', 'Find-CdOnMusicBrainz', 'ConvertFrom-MbDiscId', 'Get-ArtistCredit', 'Save-CoverArt', 'Find-OnTmdb', 'ConvertFrom-TmdbSearch',
                'Find-CdOnGnudb', 'ConvertFrom-CddbMatch', 'ConvertFrom-CddbEntry', 'Get-CddbHello') {
        $iss.Commands.Add((New-Object Management.Automation.Runspaces.SessionStateFunctionEntry $n, (Get-Item "function:$n").Definition))
    }
    foreach ($v in 'UserAgent', 'LogPath', 'WebShared', 'RetryDelays', 'AppVersion') {
        $iss.Variables.Add((New-Object Management.Automation.Runspaces.SessionStateVariableEntry $v, (Get-Variable -Scope Script -Name $v).Value, ''))
    }
    $rs = [runspacefactory]::CreateRunspace($iss); $rs.Open()
    $ps = [powershell]::Create(); $ps.Runspace = $rs
    [void]$ps.AddScript($Work.ToString())
    foreach ($a in $Arguments) { [void]$ps.AddArgument($a) }
    [void]$script:Works.Add([pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke(); Done = $Done; RS = $rs })
}

function Watch-Work {
    foreach ($w in @($script:Works)) {
        if (-not $w.Handle.IsCompleted) { continue }
        $script:Works.Remove($w)
        $result = $null; $err = $null
        try {
            $result = @($w.PS.EndInvoke($w.Handle)) | Select-Object -Last 1
            if ($w.PS.Streams.Error.Count) { $err = $w.PS.Streams.Error[0].Exception.Message }
        } catch { $err = if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message } }
        finally { $w.PS.Dispose(); $w.RS.Dispose() }
        & $w.Done $result $err
    }
}

# ---------------------------------------------------------------------------
#  Pick one from a list (TMDb results, MusicBrainz versions)
# ---------------------------------------------------------------------------
function Show-PickList {
    <# Returns the index picked, or -1. Each item: @{ Main; Sub; Note }. #>
    param([string]$Title, [string]$Intro, [object[]]$Items, [string]$PickText = 'Use this one')
    $x = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="760" Height="620" MinWidth="560" MinHeight="420" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="14" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <DockPanel Margin="22,18,22,16">
    <TextBlock x:Name="PickIntro" DockPanel.Dock="Top" TextWrapping="Wrap" Margin="0,0,0,12"/>
    <StackPanel DockPanel.Dock="Bottom" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,14,0,0">
      <Button x:Name="PickOk" Style="{StaticResource Accent}" MinWidth="110" IsDefault="True" IsEnabled="False"/>
      <Button x:Name="PickCancel" Content="Cancel" MinWidth="84" Margin="0" IsCancel="True"/>
    </StackPanel>
    <Border Style="{StaticResource Card}" Background="{Field}" Padding="6">
      <ListBox x:Name="PickList" Background="Transparent" BorderThickness="0" ScrollViewer.HorizontalScrollBarVisibility="Disabled">
        <ListBox.ItemTemplate><DataTemplate>
          <StackPanel>
            <TextBlock Text="{Binding Main}" FontWeight="SemiBold" TextWrapping="Wrap"/>
            <TextBlock Text="{Binding Sub}" Foreground="{Soft}" FontSize="12.5" TextWrapping="Wrap" Margin="0,2,0,0"/>
            <TextBlock Text="{Binding Note}" Foreground="{Soft}" FontSize="12.5" TextWrapping="Wrap" Margin="0,4,0,0"/>
          </StackPanel>
        </DataTemplate></ListBox.ItemTemplate>
      </ListBox>
    </Border>
  </DockPanel>
</Window>
'@
    $w = New-XamlWindow $x $script:Window
    $w.Title = $Title
    $w.FindName('PickIntro').Text = $Intro
    $lst = $w.FindName('PickList'); $ok = $w.FindName('PickOk')
    $ok.Content = $PickText
    $lst.ItemsSource = @($Items | ForEach-Object { [pscustomobject]@{ Main = [string]$_.Main; Sub = [string]$_.Sub; Note = [string]$_.Note } })
    $script:PickIndex = -1
    $lst.Add_SelectionChanged({ $ok.IsEnabled = $lst.SelectedIndex -ge 0 })
    $lst.Add_MouseDoubleClick({ if ($lst.SelectedIndex -ge 0) { $script:PickIndex = $lst.SelectedIndex; $w.Close() } })
    $ok.Add_Click({ $script:PickIndex = $lst.SelectedIndex; $w.Close() })
    $w.FindName('PickCancel').Add_Click({ $w.Close() })
    if (@($Items).Count) { $lst.SelectedIndex = 0 }
    if ($env:DR_TEST_PICK) { $w.Add_ContentRendered({ $script:PickIndex = [int]$env:DR_TEST_PICK; $w.Close() }) }
    [void]$w.ShowDialog()
    return $script:PickIndex
}

#region FORMS
# ---------------------------------------------------------------------------
#  Settings and the first-run setup
# ---------------------------------------------------------------------------
function Get-ToolStatus([string]$Tool, [string]$Typed) {
    if ($Typed) { if (Test-Path -LiteralPath $Typed -PathType Leaf) { return @{ Ok = $true; Text = 'Found' } } return @{ Ok = $false; Text = 'Not found there' } }
    $found = Find-Tool $Tool
    if ($found) { return @{ Ok = $true; Text = "Found: $found" } }
    return @{ Ok = $false; Text = 'Not found. Install it, or Browse... to where it is.' }
}

function Start-ToolInstall([string]$Tool, $Owner) {
    <# Opens winget in its own window to install one of the programs (you see and answer its questions). #>
    $winget = (Get-Command winget.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    $name = $script:ToolNames[$Tool]
    if (-not $winget) {
        $page = switch ($Tool) { 'MakeMkv' { 'https://www.makemkv.com/download/' } 'HandBrake' { 'https://handbrake.fr/downloads2.php' } 'Ffmpeg' { 'https://www.gyan.dev/ffmpeg/builds/' } }
        if (Show-AppMessage "winget (Windows' own installer) isn't on this PC, so $name can't be installed from here. Open $name's download page?" -YesText 'Open the page' -NoText 'Not now' -Owner $Owner) { Start-Process $page }
        return
    }
    if (-not (Show-AppMessage "Install $name with winget? A window opens where winget installs it (package $($script:WingetIds[$Tool])); answer its questions there. Disc Ripper finds it once it's done." -YesText 'Install it' -NoText 'Cancel' -Owner $Owner)) { return }
    $p = Start-Process -FilePath $winget -ArgumentList @('install', '--id', $script:WingetIds[$Tool], '-e') -PassThru
    $script:Installing = [pscustomobject]@{ Process = $p; Tool = $Tool }
    Write-AppLog "Installing $name with winget"
}

function Show-Settings {
    param([string]$Focus)   # a box to start in, such as TxtMusic
    $x = Expand-Boxes @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="900" Height="900" MinWidth="700" MinHeight="600" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="14" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <DockPanel Margin="22,14,22,16">
    <DockPanel DockPanel.Dock="Bottom" Margin="0,14,0,0">
      <StackPanel DockPanel.Dock="Right" Orientation="Horizontal">
        <Button x:Name="BtnSave" Content="Save" Style="{StaticResource Accent}" MinWidth="84" IsDefault="True"/>
        <Button x:Name="BtnClose" Content="Cancel" MinWidth="84" Margin="0" IsCancel="True"/>
      </StackPanel>
      <TextBlock x:Name="TxtSaved" Foreground="{Good}" VerticalAlignment="Center" TextWrapping="Wrap" Margin="0,0,12,0"/>
    </DockPanel>
    <ScrollViewer VerticalScrollBarVisibility="Auto">
      <StackPanel Margin="0,0,10,0">
        <TextBlock Text="Folders" Style="{StaticResource Section}" Margin="0,4,0,0"/>
        <TextBlock Text="Films (each film gets a folder: Film (Year)\Film (Year).mkv)" Style="{StaticResource Label}"/>
        <DockPanel><Button x:Name="BrFilms" DockPanel.Dock="Right" Content="Browse..." Style="{StaticResource Small}" Margin="6,0,0,0"/>BOX:TxtFilms</DockPanel>
        <TextBlock Text="TV (Show\Season 01\Show - S01E01.mkv)" Style="{StaticResource Label}"/>
        <DockPanel><Button x:Name="BrTv" DockPanel.Dock="Right" Content="Browse..." Style="{StaticResource Small}" Margin="6,0,0,0"/>BOX:TxtTv</DockPanel>
        <TextBlock Text="Music (MP3s from CDs)" Style="{StaticResource Label}"/>
        <DockPanel><Button x:Name="BrMusic" DockPanel.Dock="Right" Content="Browse..." Style="{StaticResource Small}" Margin="6,0,0,0"/>BOX:TxtMusic</DockPanel>
        <TextBlock x:Name="LblWork" Style="{StaticResource Label}" TextWrapping="Wrap"/>
        <DockPanel><Button x:Name="BrWork" DockPanel.Dock="Right" Content="Browse..." Style="{StaticResource Small}" Margin="6,0,0,0"/>BOX:TxtWork</DockPanel>

        <TextBlock Text="Programs" Style="{StaticResource Section}"/>
        <TextBlock TextWrapping="Wrap" Foreground="{Soft}" FontSize="12.5" Text="Leave a box empty and Disc Ripper looks in the usual places by itself. Install opens winget (Windows' own installer) in its own window."/>
        <TextBlock Text="MakeMKV (makemkvcon64.exe): reads DVDs and Blu-rays" Style="{StaticResource Label}"/>
        <DockPanel>
          <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" Margin="6,0,0,0">
            <Button x:Name="BrMakeMkv" Content="Browse..." Style="{StaticResource Small}"/>
            <Button x:Name="InMakeMkv" Content="Install" Style="{StaticResource Small}" Margin="0"/>
          </StackPanel>BOX:TxtMakeMkv</DockPanel>
        <TextBlock x:Name="StMakeMkv" FontSize="12.5" Margin="0,4,0,0" TextWrapping="Wrap"/>
        <TextBlock FontSize="12.5" Margin="0,2,0,0"><Hyperlink x:Name="LnkBetaKey" Foreground="{Accent}" NavigateUri="https://forum.makemkv.com/forum/viewtopic.php?t=1053">MakeMKV's current free beta key</Hyperlink></TextBlock>
        <TextBlock Text="HandBrakeCLI (HandBrakeCLI.exe): shrinks films" Style="{StaticResource Label}"/>
        <DockPanel>
          <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" Margin="6,0,0,0">
            <Button x:Name="BrHandBrake" Content="Browse..." Style="{StaticResource Small}"/>
            <Button x:Name="InHandBrake" Content="Install" Style="{StaticResource Small}" Margin="0"/>
          </StackPanel>BOX:TxtHandBrake</DockPanel>
        <TextBlock x:Name="StHandBrake" FontSize="12.5" Margin="0,4,0,0" TextWrapping="Wrap"/>
        <TextBlock Text="ffmpeg (ffmpeg.exe): makes MP3s" Style="{StaticResource Label}"/>
        <DockPanel>
          <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" Margin="6,0,0,0">
            <Button x:Name="BrFfmpeg" Content="Browse..." Style="{StaticResource Small}"/>
            <Button x:Name="InFfmpeg" Content="Install" Style="{StaticResource Small}" Margin="0"/>
          </StackPanel>BOX:TxtFfmpeg</DockPanel>
        <TextBlock x:Name="StFfmpeg" FontSize="12.5" Margin="0,4,0,0" TextWrapping="Wrap"/>

        <TextBlock Text="Films" Style="{StaticResource Section}"/>
        <Grid>
          <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="16"/><ColumnDefinition/></Grid.ColumnDefinitions>
          <StackPanel><TextBlock Text="Shrink Blu-rays with" Style="{StaticResource Label}" Margin="0,0,0,4"/><ComboBox x:Name="CmbBluRay"/></StackPanel>
          <StackPanel Grid.Column="2"><TextBlock Text="Shrink DVDs with" Style="{StaticResource Label}" Margin="0,0,0,4"/><ComboBox x:Name="CmbDvd"/></StackPanel>
        </Grid>
        <CheckBox x:Name="ChkAllTracks" Content="Keep every audio track and subtitle when shrinking" Margin="0,12,0,0"/>
        <CheckBox x:Name="ChkEject" Content="Eject the disc when the last title from it has been ripped" Margin="0,10,0,0"/>

        <TextBlock Text="Music CDs" Style="{StaticResource Section}"/>
        <TextBlock Text="MP3 quality" Style="{StaticResource Label}" Margin="0,0,0,0"/>
        <StackPanel Orientation="Horizontal">
          <RadioButton x:Name="Rb320" Content="320 kbps (plays everywhere)" GroupName="Q" Margin="0,4,24,0"/>
          <RadioButton x:Name="RbV0" Content="V0 (best variable rate, a little smaller)" GroupName="Q" Margin="0,4,0,0"/>
        </StackPanel>
        <TextBlock Text="Naming pattern: {AlbumArtist} {Artist} {Album} {Year} {Track} {Disc} {Title} {Genre}, a backslash makes a folder" Style="{StaticResource Label}" TextWrapping="Wrap"/>
        <DockPanel><Button x:Name="BtnUsual" DockPanel.Dock="Right" Content="The usual" Style="{StaticResource Small}" Margin="6,0,0,0" ToolTip="{}{AlbumArtist}\{Album}\{Artist} - {Title}"/>BOX:TxtPattern</DockPanel>
        <TextBlock x:Name="TxtPatternShow" Foreground="{Soft}" FontSize="12.5" Margin="0,4,0,0" TextWrapping="Wrap"/>
        <Grid Margin="0,4,0,0">
          <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="16"/><ColumnDefinition/></Grid.ColumnDefinitions>
          <StackPanel><TextBlock Text="Cover picture beside the MP3s" Style="{StaticResource Label}"/><ComboBox x:Name="CmbCover"/></StackPanel>
        </Grid>
        <CheckBox x:Name="ChkEjectCd" Content="Eject the CD when it's been ripped" Margin="0,12,0,0"/>
        <TextBlock Text="Your email for GnuDB (optional)" Style="{StaticResource Label}"/>
        <TextBlock TextWrapping="Wrap" Foreground="{Soft}" FontSize="12.5" Margin="0,0,0,6" Text="GnuDB is a second free list of CDs, asked when MusicBrainz is busy or doesn't know a CD. It asks every program for an email address it could reach the user at, and it's sent with each GnuDB look-up. Leave it empty and GnuDB isn't used."/>
        BOX:TxtGnudb

        <TextBlock Text="TMDb (film and TV names)" Style="{StaticResource Section}"/>
        <TextBlock TextWrapping="Wrap" Foreground="{Soft}" FontSize="12.5" Text="Optional. Look up on TMDb needs your own free key (an API key, 'v3 auth'). It's kept encrypted for your Windows account."/>
        <DockPanel Margin="0,8,0,0"><TextBlock DockPanel.Dock="Right" Margin="10,0,0,0" VerticalAlignment="Center"><Hyperlink x:Name="LnkTmdb" Foreground="{Accent}" NavigateUri="https://www.themoviedb.org/settings/api">Get a key</Hyperlink></TextBlock>BOX:TxtTmdb</DockPanel>

        <TextBlock Text="Discs" Style="{StaticResource Section}"/>
        <CheckBox x:Name="ChkAutoRead" Content="Read a disc as soon as it goes in (and pick the right tab)"/>

        <TextBlock Text="Look" Style="{StaticResource Section}"/>
        <StackPanel Orientation="Horizontal">
          <RadioButton x:Name="RbSystem" Content="Same as Windows" GroupName="Look" Margin="0,4,24,0"/>
          <RadioButton x:Name="RbLight" Content="Light" GroupName="Look" Margin="0,4,24,0"/>
          <RadioButton x:Name="RbDark" Content="Dark" GroupName="Look" Margin="0,4,0,0"/>
        </StackPanel>
        <TextBlock Text="Used from the next start." Foreground="{Soft}" FontSize="12.5" Margin="0,6,0,4"/>
      </StackPanel>
    </ScrollViewer>
  </DockPanel>
</Window>
'@
    $w = New-XamlWindow $x $script:Window
    $w.Title = "Settings - $script:AppName"
    $f = @{}
    foreach ($n in 'TxtFilms', 'TxtTv', 'TxtMusic', 'TxtWork', 'LblWork', 'BrFilms', 'BrTv', 'BrMusic', 'BrWork', 'TxtMakeMkv', 'TxtHandBrake', 'TxtFfmpeg', 'BrMakeMkv', 'BrHandBrake', 'BrFfmpeg',
                   'InMakeMkv', 'InHandBrake', 'InFfmpeg', 'StMakeMkv', 'StHandBrake', 'StFfmpeg', 'LnkBetaKey', 'CmbBluRay', 'CmbDvd', 'ChkAllTracks', 'ChkEject', 'Rb320', 'RbV0',
                   'TxtPattern', 'BtnUsual', 'TxtPatternShow', 'CmbCover', 'ChkEjectCd', 'TxtGnudb', 'TxtTmdb', 'LnkTmdb', 'ChkAutoRead', 'RbSystem', 'RbLight', 'RbDark', 'BtnSave', 'BtnClose', 'TxtSaved') {
        $f[$n] = $w.FindName($n)
        if (-not $f[$n]) { throw "Settings has no $n." }
    }
    $s = $script:Settings
    $f.TxtFilms.Text = $s.FilmsFolder; $f.TxtTv.Text = $s.TvFolder; $f.TxtMusic.Text = $s.MusicFolder; $f.TxtWork.Text = $s.WorkFolder
    $f.LblWork.Text = "Work folder (rips and shrinks in progress; a Blu-ray needs up to 50 GB free). Empty: $(Join-Path $env:LOCALAPPDATA "$script:AppName\Work")"
    $f.TxtMakeMkv.Text = $s.MakeMkvPath; $f.TxtHandBrake.Text = $s.HandBrakePath; $f.TxtFfmpeg.Text = $s.FfmpegPath
    foreach ($c in $f.CmbBluRay, $f.CmbDvd) { foreach ($p in $script:Presets) { [void]$c.Items.Add($p) } }
    $f.CmbBluRay.SelectedItem = $(if ($s.BluRayPreset) { $s.BluRayPreset } else { $script:NoShrink })
    $f.CmbDvd.SelectedItem = $(if ($s.DvdPreset) { $s.DvdPreset } else { $script:NoShrink })
    if ($f.CmbBluRay.SelectedIndex -lt 0) { $f.CmbBluRay.SelectedItem = 'H.265 MKV 1080p30' }
    if ($f.CmbDvd.SelectedIndex -lt 0) { $f.CmbDvd.SelectedItem = 'H.265 MKV 576p25' }
    $f.ChkAllTracks.IsChecked = [bool]$s.AllTracks; $f.ChkEject.IsChecked = [bool]$s.EjectAfterRip; $f.ChkEjectCd.IsChecked = [bool]$s.EjectAfterCd; $f.ChkAutoRead.IsChecked = [bool]$s.AutoRead
    if ($s.Mp3Quality -eq 'V0') { $f.RbV0.IsChecked = $true } else { $f.Rb320.IsChecked = $true }
    $f.TxtPattern.Text = $s.MusicPattern
    foreach ($c in 'cover.jpg', 'folder.jpg', 'Both (cover.jpg and folder.jpg)', 'None (only inside the MP3s)') { [void]$f.CmbCover.Items.Add($c) }
    $f.CmbCover.SelectedIndex = switch ($s.CoverFile) { 'folder.jpg' { 1 } 'both' { 2 } 'none' { 3 } default { 0 } }
    $f.TxtTmdb.Text = Unprotect-Secret $s.TmdbKey
    $f.TxtGnudb.Text = $s.GnudbEmail
    switch ($s.Look) { 'Light' { $f.RbLight.IsChecked = $true } 'Dark' { $f.RbDark.IsChecked = $true } default { $f.RbSystem.IsChecked = $true } }

    $showTools = {
        foreach ($t in 'MakeMkv', 'HandBrake', 'Ffmpeg') {
            $st = Get-ToolStatus $t $f["Txt$t"].Text.Trim()
            $f["St$t"].Text = $st.Text
            $f["St$t"].Foreground = Get-Brush $(if ($st.Ok) { 'Good' } else { 'Warn' })
            $f["In$t"].IsEnabled = -not $st.Ok
        }
    }
    & $showTools
    $showPattern = {
        $v = New-Object 'Collections.Generic.Dictionary[string,string]'
        $v['AlbumArtist'] = 'The Band'; $v['Artist'] = 'The Band'; $v['Album'] = 'The Album'; $v['Year'] = '1984'; $v['Track'] = '01'; $v['Disc'] = '1'; $v['Title'] = 'The Song'; $v['Genre'] = 'Pop'
        $root = if ($f.TxtMusic.Text.Trim()) { $f.TxtMusic.Text.Trim() } else { 'Music' }
        $f.TxtPatternShow.Text = 'Such as: ' + [DiscRip.Names]::Music($root, $f.TxtPattern.Text, $v)
    }
    & $showPattern
    $f.TxtPattern.Add_TextChanged({ & $showPattern })
    $f.TxtMusic.Add_TextChanged({ & $showPattern })
    $f.BtnUsual.Add_Click({ $f.TxtPattern.Text = (Get-DefaultSetting).MusicPattern })
    foreach ($t in 'MakeMkv', 'HandBrake', 'Ffmpeg') { $f["Txt$t"].Add_TextChanged({ & $showTools }) }
    $pick = @{ BrFilms = @('TxtFilms', 'Pick the folder your films go in'); BrTv = @('TxtTv', 'Pick the folder your TV shows go in'); BrMusic = @('TxtMusic', 'Pick the folder your music goes in'); BrWork = @('TxtWork', 'Pick a work folder (rips in progress) on a drive with plenty of space') }
    foreach ($k in $pick.Keys) {
        $f[$k].Tag = $pick[$k]
        $f[$k].Add_Click({ $p = Select-Folder $this.Tag[1] $f[$this.Tag[0]].Text $w; if ($p) { $f[$this.Tag[0]].Text = $p } })
    }
    $exes = @{ BrMakeMkv = @('TxtMakeMkv', 'makemkvcon64.exe', 'MakeMkv'); BrHandBrake = @('TxtHandBrake', 'HandBrakeCLI.exe', 'HandBrake'); BrFfmpeg = @('TxtFfmpeg', 'ffmpeg.exe', 'Ffmpeg') }
    foreach ($k in $exes.Keys) {
        $f[$k].Tag = $exes[$k]
        $f[$k].Add_Click({ $start = if ($f[$this.Tag[0]].Text) { $f[$this.Tag[0]].Text } else { Find-Tool $this.Tag[2] }; $p = Select-ExeFile "Where is $($this.Tag[1])?" $this.Tag[1] $start $w; if ($p) { $f[$this.Tag[0]].Text = $p } })
    }
    foreach ($t in 'MakeMkv', 'HandBrake', 'Ffmpeg') { $f["In$t"].Tag = $t; $f["In$t"].Add_Click({ Start-ToolInstall $this.Tag $w }) }
    foreach ($l in $f.LnkBetaKey, $f.LnkTmdb) { $l.Add_RequestNavigate({ param($sd, $e) Start-Process $e.Uri.AbsoluteUri; $e.Handled = $true }) }
    Register-ClearButtons $w
    $script:SettingsWindowTools = $showTools
    $f.BtnSave.Add_Click({
            $bad = @(foreach ($n in 'TxtFilms', 'TxtTv', 'TxtMusic', 'TxtWork') { $p = $f[$n].Text.Trim(); if ($p -and -not [IO.Path]::IsPathRooted($p)) { $p } })
            if ($bad.Count) { $f.TxtSaved.Foreground = Get-Brush 'Bad'; $f.TxtSaved.Text = "Not saved: a folder needs its full path, such as D:\Films ($($bad -join ', '))."; return }
            $s = $script:Settings
            $s.FilmsFolder = $f.TxtFilms.Text.Trim(); $s.TvFolder = $f.TxtTv.Text.Trim(); $s.MusicFolder = $f.TxtMusic.Text.Trim(); $s.WorkFolder = $f.TxtWork.Text.Trim()
            $s.MakeMkvPath = $f.TxtMakeMkv.Text.Trim().Trim('"'); $s.HandBrakePath = $f.TxtHandBrake.Text.Trim().Trim('"'); $s.FfmpegPath = $f.TxtFfmpeg.Text.Trim().Trim('"')
            $s.BluRayPreset = if ($f.CmbBluRay.SelectedItem -eq $script:NoShrink) { '' } else { [string]$f.CmbBluRay.SelectedItem }
            $s.DvdPreset = if ($f.CmbDvd.SelectedItem -eq $script:NoShrink) { '' } else { [string]$f.CmbDvd.SelectedItem }
            $s.AllTracks = [bool]$f.ChkAllTracks.IsChecked; $s.EjectAfterRip = [bool]$f.ChkEject.IsChecked; $s.EjectAfterCd = [bool]$f.ChkEjectCd.IsChecked; $s.AutoRead = [bool]$f.ChkAutoRead.IsChecked
            $s.Mp3Quality = if ($f.RbV0.IsChecked) { 'V0' } else { '320' }
            $s.MusicPattern = if ($f.TxtPattern.Text.Trim()) { $f.TxtPattern.Text.Trim() } else { (Get-DefaultSetting).MusicPattern }
            $s.CoverFile = @('cover.jpg', 'folder.jpg', 'both', 'none')[[Math]::Max(0, $f.CmbCover.SelectedIndex)]
            $mail = $f.TxtGnudb.Text.Trim()
            if ($mail -and $mail -notmatch '^[^@\s]+@[^@\s]+\.[^@\s]+$') { $f.TxtSaved.Foreground = Get-Brush 'Bad'; $f.TxtSaved.Text = 'Not saved: the GnuDB email doesn''t look like an email address (or leave it empty).'; return }
            $s.GnudbEmail = $mail
            $s.TmdbKey = Protect-Secret $f.TxtTmdb.Text.Trim()
            $s.Look = if ($f.RbLight.IsChecked) { 'Light' } elseif ($f.RbDark.IsChecked) { 'Dark' } else { 'System' }
            Save-AppSetting
            Update-Tools
            $f.TxtSaved.Foreground = Get-Brush 'Good'
            $f.TxtSaved.Text = 'Saved. A change of look shows from the next start.'
            $f.BtnClose.Content = 'Close'
        })
    $f.BtnClose.Add_Click({ $w.Close() })
    $w.Add_Closed({ $script:SettingsWindowTools = $null })
    if ($Focus -and $f[$Focus]) { $script:SettingsFocus = $f[$Focus]; $w.Add_ContentRendered({ $script:SettingsFocus.BringIntoView(); [void]$script:SettingsFocus.Focus() }) }
    [void]$w.ShowDialog()
    if ($script:UI) { Update-FilmPreview; Update-MusicPreview }
}

function Show-Setup {
    <# The first start: where films, TV and music go. Returns $true when saved. #>
    $x = Expand-Boxes @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="760" SizeToContent="Height" ResizeMode="NoResize" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="14" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <StackPanel Margin="26,20,26,18">
    <StackPanel Orientation="Horizontal">
      <Image x:Name="SetLogo" Width="56" Height="56" Margin="0,0,14,0" RenderOptions.BitmapScalingMode="HighQuality"/>
      <StackPanel VerticalAlignment="Center">
        <TextBlock Text="Welcome to Disc Ripper" FontSize="20" FontWeight="SemiBold"/>
        <TextBlock Text="Where should your films, TV and music go?" Foreground="{Soft}"/>
      </StackPanel>
    </StackPanel>
    <TextBlock TextWrapping="Wrap" Margin="0,16,0,0" LineHeight="20" Text="Pick a folder for each. Films and TV are filed the way Plex, Jellyfin and Emby like them; music as Artist\Album\Artist - Song.mp3. You can change these any time in Settings, and leave out any you won't use."/>
    <TextBlock Text="Films" Style="{StaticResource Label}"/>
    <DockPanel><Button x:Name="SetBrFilms" DockPanel.Dock="Right" Content="Browse..." Style="{StaticResource Small}" Margin="6,0,0,0"/>BOX:TxtSetFilms</DockPanel>
    <TextBlock Text="TV" Style="{StaticResource Label}"/>
    <DockPanel><Button x:Name="SetBrTv" DockPanel.Dock="Right" Content="Browse..." Style="{StaticResource Small}" Margin="6,0,0,0"/>BOX:TxtSetTv</DockPanel>
    <TextBlock Text="Music" Style="{StaticResource Label}"/>
    <DockPanel><Button x:Name="SetBrMusic" DockPanel.Dock="Right" Content="Browse..." Style="{StaticResource Small}" Margin="6,0,0,0"/>BOX:TxtSetMusic</DockPanel>
    <TextBlock x:Name="SetTools" TextWrapping="Wrap" Margin="0,16,0,0" FontSize="13" LineHeight="20"/>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,18,0,0">
      <Button x:Name="SetSave" Content="Save and start" Style="{StaticResource Accent}" MinWidth="120" IsDefault="True"/>
      <Button x:Name="SetLater" Content="Later" MinWidth="84" Margin="0" IsCancel="True"/>
    </StackPanel>
  </StackPanel>
</Window>
'@
    $w = New-XamlWindow $x $script:Window
    $w.Title = "Welcome - $script:AppName"
    $g = @{}
    foreach ($n in 'SetLogo', 'TxtSetFilms', 'TxtSetTv', 'TxtSetMusic', 'SetBrFilms', 'SetBrTv', 'SetBrMusic', 'SetTools', 'SetSave', 'SetLater') { $g[$n] = $w.FindName($n) }
    $g.SetLogo.Source = Get-AssetImage 'Disc-Ripper.png'
    $g.TxtSetFilms.Text = $script:Settings.FilmsFolder; $g.TxtSetTv.Text = $script:Settings.TvFolder; $g.TxtSetMusic.Text = $script:Settings.MusicFolder
    $lines = foreach ($t in 'MakeMkv', 'HandBrake', 'Ffmpeg') { $p = Find-Tool $t; '{0} {1}: {2}' -f $(if ($p) { [char]0x2713 } else { [char]0x2022 }), $script:ToolNames[$t], $(if ($p) { 'found' } else { 'not found yet (Settings has an Install button)' }) }
    $g.SetTools.Text = "The programs it uses:`n" + ($lines -join "`n")
    foreach ($k in 'Films', 'Tv', 'Music') {
        $g["SetBr$k"].Tag = $k
        $g["SetBr$k"].Add_Click({ $box = $g["TxtSet$($this.Tag)"]; $p = Select-Folder "Pick the folder your $($this.Tag.ToLower().Replace('tv','TV shows')) go in" $box.Text $w; if ($p) { $box.Text = $p } })
    }
    Register-ClearButtons $w
    $script:SetupSaved = $false
    $g.SetSave.Add_Click({
            $script:Settings.FilmsFolder = $g.TxtSetFilms.Text.Trim(); $script:Settings.TvFolder = $g.TxtSetTv.Text.Trim(); $script:Settings.MusicFolder = $g.TxtSetMusic.Text.Trim()
            $script:Settings.SetupDone = $true
            Save-AppSetting
            $script:SetupSaved = $true
            $w.Close()
        })
    $g.SetLater.Add_Click({ $script:Settings.SetupDone = $true; Save-AppSetting; $w.Close() })
    Show-OverWindow $w   # (not ShowDialog: the app can still be closed while it's open)
    return $script:SetupSaved
}
#endregion FORMS

#region CLOSE-REQUESTS
# ---------------------------------------------------------------------------
#  Close requests from outside the window: Windows shutting down or signing
#  out, or a program or script asking the app to close. A dialog that's open
#  disables the main window, so a close request that comes then closes the
#  dialogs first (as Cancel) and then the window, the way its X does. The
#  first-start dialog leaves the main window enabled (Show-OverWindow), so
#  Windows' "close this window" reaches it even then.
# ---------------------------------------------------------------------------
if (-not ('HomeTools.CloseRequest' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

namespace HomeTools {
    public class CloseRequest {
        public event EventHandler CloseWhileBusy;   // WM_CLOSE came while a dialog has the window disabled
        public event EventHandler SessionEnding;    // Windows is shutting down or signing out
        public bool Ending;                         // Windows has asked whether the session may end

        // Hooked into the main window's messages (HwndSource.AddHook).
        public IntPtr Hook(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled) {
            if (msg == 0x0010 && !IsWindowEnabled(hwnd)) {            // WM_CLOSE while a dialog is open
                handled = true;
                if (CloseWhileBusy != null) CloseWhileBusy(this, EventArgs.Empty);
            } else if (msg == 0x0011) {                               // WM_QUERYENDSESSION: Windows' own answer (yes) stands
                Ending = true;
            } else if (msg == 0x0016) {                               // WM_ENDSESSION
                if (wParam == IntPtr.Zero) Ending = false;             // the shut-down was called off
                else if (SessionEnding != null) SessionEnding(this, EventArgs.Empty);
            }
            return IntPtr.Zero;
        }

        public static bool IsEnabled(IntPtr hwnd) { return IsWindowEnabled(hwnd); }

        // Asks Windows' own dialogs on this thread (a folder picker, a message box) to close, as Cancel.
        public static int CloseNativeDialogs() {
            List<IntPtr> found = new List<IntPtr>();
            EnumThreadWindows(GetCurrentThreadId(), delegate (IntPtr h, IntPtr l) {
                StringBuilder c = new StringBuilder(64);
                GetClassName(h, c, c.Capacity);
                if (IsWindowVisible(h) && c.ToString() == "#32770") found.Add(h);
                return true;
            }, IntPtr.Zero);
            foreach (IntPtr h in found) PostMessage(h, 0x0010, IntPtr.Zero, IntPtr.Zero);
            return found.Count;
        }

        delegate bool EnumProc(IntPtr hwnd, IntPtr lParam);
        [DllImport("user32.dll")] static extern bool EnumThreadWindows(uint threadId, EnumProc proc, IntPtr lParam);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr hwnd, StringBuilder name, int size);
        [DllImport("user32.dll")] static extern bool IsWindowEnabled(IntPtr hwnd);
        [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hwnd);
        [DllImport("user32.dll")] static extern bool PostMessage(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam);
        [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
    }
}
'@
}

function Show-OverWindow([Windows.Window]$Dialog) {
    <# Shows a first-start dialog over the main window and waits for it, like ShowDialog, but without
       disabling the main window, so Windows (or a script) can still close the app while it's open. The
       main window takes no clicks or keys meanwhile. #>
    $content = $script:Window.Content
    $content.IsEnabled = $false
    $script:OverFrame = New-Object Windows.Threading.DispatcherFrame
    $Dialog.Add_Closed({ $script:OverFrame.Continue = $false })
    $Dialog.Show()
    [Windows.Threading.Dispatcher]::PushFrame($script:OverFrame)
    $content.IsEnabled = $true
}

function Get-OpenDialog([Windows.Window]$Owner) {
    <# The app's own windows open over $Owner, innermost first. #>
    foreach ($o in @($Owner.OwnedWindows)) {
        Get-OpenDialog $o
        if ($o.IsVisible) { $o }
    }
}

function Request-AppClose([switch]$Force) {
    <# A close request that came while a dialog was open (or Windows shutting down): close the dialogs
       (as Cancel), then the main window the way its X does. Tried a few times a second for up to 6 s. #>
    if ($script:AskingToClose -and -not $Force) { return }   # the "close anyway?" question is already showing (-Force: Windows is shutting down)
    $script:CloseTries = 0
    if (-not $script:CloseTimer) {
        $script:CloseTimer = New-Object Windows.Threading.DispatcherTimer
        $script:CloseTimer.Interval = [TimeSpan]::FromMilliseconds(150)
        $script:CloseTimer.Add_Tick({
                try {
                    $script:CloseTries++
                    $hwnd = (New-Object Windows.Interop.WindowInteropHelper $script:Window).Handle
                    if (-not $script:Window.IsVisible) { $script:CloseTimer.Stop() }
                    elseif ([HomeTools.CloseRequest]::IsEnabled($hwnd) -and -not @(Get-OpenDialog $script:Window).Count) { $script:CloseTimer.Stop(); $script:Window.Close() }
                    elseif ($script:CloseTries -gt 40) { $script:CloseTimer.Stop(); Write-AppLog 'A close request came, but a dialog would not close.' }
                    else {
                        foreach ($d in @(Get-OpenDialog $script:Window)) { $d.Close() }
                        [void][HomeTools.CloseRequest]::CloseNativeDialogs()
                    }
                } catch { $script:CloseTimer.Stop(); Write-AppLog "Closing on request: $($_.Exception.Message)" }
            })
    }
    $script:CloseTimer.Start()
}

function Register-CloseRequest([Windows.Window]$Window) {
    <# Hooks the main window's messages once it has a handle (call before it shows). #>
    $script:CloseRequest = New-Object HomeTools.CloseRequest
    $script:CloseRequest.add_CloseWhileBusy({ try { Write-AppLog 'Asked to close while a dialog was open.'; Request-AppClose } catch { Write-AppLog "Close request: $($_.Exception.Message)" } })
    $script:CloseRequest.add_SessionEnding({
            try {
                Write-AppLog 'Windows is shutting down or signing out: stopping and saving.'
                Close-AppWork
                Request-AppClose -Force
            } catch { Write-AppLog "Shutting down: $($_.Exception.Message)" }
        })
    $script:CloseHook = [Delegate]::CreateDelegate([Windows.Interop.HwndSourceHook], $script:CloseRequest, 'Hook')   # (kept: the window holds hooks weakly)
    $Window.Add_SourceInitialized({ [Windows.Interop.HwndSource]::FromHwnd((New-Object Windows.Interop.WindowInteropHelper $this).Handle).AddHook($script:CloseHook) })
}
#endregion CLOSE-REQUESTS

#region SCREEN
# ---------------------------------------------------------------------------
#  Main window: the drive and Read disc on top, the Films and Music CDs tabs,
#  and under them what's on the disc, how to save it and the queue.
# ---------------------------------------------------------------------------
$mainXaml = Expand-Boxes @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="1500" Height="960" MinWidth="1180" MinHeight="740" WindowStartupLocation="CenterScreen"
        FontFamily="Segoe UI" FontSize="14" Background="{Page}" Foreground="{Ink}">
  <Window.Resources>
STYLES
    <Style x:Key="GripThumb" TargetType="Thumb">
      <Setter Property="Width" Value="8"/><Setter Property="Cursor" Value="SizeWE"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Thumb"><Border Background="Transparent"/></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="DataGridColumnHeader">
      <Setter Property="Foreground" Value="{Soft}"/><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="FontSize" Value="13"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="DataGridColumnHeader">
        <Grid>
          <Border Background="{Card}" BorderBrush="{Line}" BorderThickness="0,0,0,1" Padding="10,9,10,9"><ContentPresenter VerticalAlignment="Center"/></Border>
          <Thumb x:Name="PART_LeftHeaderGripper" HorizontalAlignment="Left" Style="{StaticResource GripThumb}"/>
          <Thumb x:Name="PART_RightHeaderGripper" HorizontalAlignment="Right" Style="{StaticResource GripThumb}"/>
        </Grid>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="DataGridRow">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Background" Value="Transparent"/>
      <Style.Triggers>
        <Trigger Property="ItemsControl.AlternationIndex" Value="1"><Setter Property="Background" Value="{Band}"/></Trigger>
        <Trigger Property="IsMouseOver" Value="True"><Setter Property="Background" Value="{Hover}"/></Trigger>
        <Trigger Property="IsSelected" Value="True"><Setter Property="Background" Value="{Select}"/></Trigger>
      </Style.Triggers>
    </Style>
    <Style TargetType="DataGridCell">
      <Setter Property="Foreground" Value="{Ink}"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="DataGridCell">
        <Border Background="Transparent" Padding="10,0"><ContentPresenter VerticalAlignment="Center"/></Border>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Grid" TargetType="DataGrid">
      <Setter Property="AutoGenerateColumns" Value="False"/><Setter Property="HeadersVisibility" Value="Column"/><Setter Property="GridLinesVisibility" Value="None"/>
      <Setter Property="Background" Value="Transparent"/><Setter Property="AlternationCount" Value="2"/><Setter Property="BorderThickness" Value="0"/><Setter Property="Foreground" Value="{Ink}"/>
      <Setter Property="SelectionMode" Value="Single"/><Setter Property="SelectionUnit" Value="FullRow"/><Setter Property="CanUserAddRows" Value="False"/><Setter Property="CanUserDeleteRows" Value="False"/>
      <Setter Property="CanUserResizeRows" Value="False"/><Setter Property="CanUserSortColumns" Value="False"/><Setter Property="RowHeight" Value="38"/><Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="HorizontalScrollBarVisibility" Value="Disabled"/>
    </Style>
    <Style x:Key="CellBox" TargetType="TextBox" BasedOn="{StaticResource {x:Type TextBox}}">
      <Setter Property="Height" Value="28"/><Setter Property="Padding" Value="6,0"/>
    </Style>
    <Style x:Key="QueueRow" TargetType="ListBoxItem" BasedOn="{StaticResource {x:Type ListBoxItem}}">
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ListBoxItem">
        <Border x:Name="B" Background="Transparent" BorderBrush="{Line}" BorderThickness="0,0,0,1" Padding="12,9"><ContentPresenter/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsSelected" Value="True"><Setter TargetName="B" Property="Background" Value="{Select}"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
  </Window.Resources>
  <DockPanel>
    <!-- Top: name, the drive, Read disc and Eject -->
    <Border DockPanel.Dock="Top" Background="{Card}" BorderBrush="{Line}" BorderThickness="0,0,0,1" Padding="18,12">
      <DockPanel>
        <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" VerticalAlignment="Center">
          <TextBlock Text="Drive" Foreground="{Soft}" VerticalAlignment="Center" Margin="0,0,8,0"/>
          <ComboBox x:Name="CmbDrive" Width="300" Margin="0,0,10,0"/>
          <Button x:Name="BtnRead" Style="{StaticResource Accent}" ToolTip="Read what's on the disc (F5)">
            <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE958;" Style="{StaticResource IconText}"/><TextBlock Text="Read disc"/></StackPanel>
          </Button>
          <Button x:Name="BtnEject" Margin="0" ToolTip="Open the drive">
            <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE7E8;" Style="{StaticResource IconText}"/><TextBlock Text="Eject"/></StackPanel>
          </Button>
        </StackPanel>
        <StackPanel Orientation="Horizontal">
          <Image x:Name="ImgLogo" Width="38" Height="38" Margin="0,0,12,0" RenderOptions.BitmapScalingMode="HighQuality"/>
          <StackPanel VerticalAlignment="Center">
            <TextBlock Text="Disc Ripper" FontSize="20" FontWeight="SemiBold"/>
            <TextBlock Text="DVDs and Blu-rays into your film library, CDs into tagged MP3s" Foreground="{Soft}" FontSize="12"/>
          </StackPanel>
        </StackPanel>
      </DockPanel>
    </Border>

    <!-- Bottom: what's happening, Settings, Help and About -->
    <Border DockPanel.Dock="Bottom" Background="{Card}" BorderBrush="{Line}" BorderThickness="0,1,0,0" Padding="18,8">
      <DockPanel VerticalAlignment="Center">
        <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" VerticalAlignment="Center">
          <Button x:Name="BtnSettings" Content="Settings" Style="{StaticResource Small}"/>
          <Button x:Name="BtnHelp" Content="Help" Style="{StaticResource Small}" ToolTip="F1"/>
          <Button x:Name="BtnAbout" Content="About" Style="{StaticResource Small}" Margin="0"/>
        </StackPanel>
        <StackPanel x:Name="PanelBusy" DockPanel.Dock="Left" Orientation="Horizontal" VerticalAlignment="Center" Visibility="Collapsed" Margin="0,0,14,0">
          <ProgressBar x:Name="BarBusy" Width="160" VerticalAlignment="Center" Margin="0,0,10,0"/>
          <Button x:Name="BtnCancelRead" Content="Cancel" Style="{StaticResource Small}" Margin="0"/>
        </StackPanel>
        <TextBlock x:Name="TxtStatus" VerticalAlignment="Center" TextTrimming="CharacterEllipsis" Foreground="{Soft}" Margin="0,0,16,0"/>
      </DockPanel>
    </Border>

    <Grid Margin="16,12,16,14">
      <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
      <DockPanel Margin="0,0,0,12">
        <TextBlock x:Name="TxtDisc" DockPanel.Dock="Right" VerticalAlignment="Center" Foreground="{Soft}" TextTrimming="CharacterEllipsis" MaxWidth="700"/>
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
          <RadioButton x:Name="TabFilms" Style="{StaticResource TabPill}" Tag="films">
            <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE8B2;" Style="{StaticResource IconText}"/><TextBlock x:Name="TxtTabFilms" Text="Films (DVD &amp; Blu-ray)"/></StackPanel>
          </RadioButton>
          <RadioButton x:Name="TabMusic" Style="{StaticResource TabPill}" Tag="music">
            <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE8D6;" Style="{StaticResource IconText}"/><TextBlock Text="Music CDs"/></StackPanel>
          </RadioButton>
        </StackPanel>
      </DockPanel>

      <!-- ===================== Films ===================== -->
      <Grid x:Name="PanelFilms" Grid.Row="1">
        <Grid.RowDefinitions><RowDefinition Height="*" MinHeight="250"/><RowDefinition Height="14"/><RowDefinition Height="300"/></Grid.RowDefinitions>
        <Grid>
          <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="14"/><ColumnDefinition Width="430"/></Grid.ColumnDefinitions>
          <Border Style="{StaticResource Card}" ClipToBounds="True">
            <DockPanel>
              <Border DockPanel.Dock="Top" BorderBrush="{Line}" BorderThickness="0,0,0,1" Padding="14,10">
                <DockPanel>
                  <TextBlock x:Name="TxtTitlesInfo" DockPanel.Dock="Right" Foreground="{Soft}" VerticalAlignment="Center"/>
                  <TextBlock Text="On the disc" FontWeight="SemiBold" FontSize="15" VerticalAlignment="Center"/>
                </DockPanel>
              </Border>
              <Border x:Name="BarFilmsMissing" DockPanel.Dock="Top" Background="{Band}" BorderBrush="{Line}" BorderThickness="0,0,0,1" Padding="14,8" Visibility="Collapsed">
                <DockPanel>
                  <Button x:Name="BtnFilmsTools" DockPanel.Dock="Right" Content="Settings..." Style="{StaticResource Small}" Margin="10,0,0,0"/>
                  <TextBlock x:Name="TxtFilmsMissing" TextWrapping="Wrap" Foreground="{Warn}" VerticalAlignment="Center"/>
                </DockPanel>
              </Border>
              <Grid>
                <DataGrid x:Name="GridTitles" Style="{StaticResource Grid}">
                  <DataGrid.Resources><SolidColorBrush x:Key="{x:Static SystemColors.ControlBrushKey}" Color="Transparent"/></DataGrid.Resources>
                  <DataGrid.Columns>
                    <DataGridTemplateColumn Header="" Width="46">
                      <DataGridTemplateColumn.CellTemplate><DataTemplate><CheckBox IsChecked="{Binding Picked, Mode=TwoWay, UpdateSourceTrigger=PropertyChanged}" HorizontalAlignment="Center"/></DataTemplate></DataGridTemplateColumn.CellTemplate>
                    </DataGridTemplateColumn>
                    <DataGridTemplateColumn Header="Title" Width="1.4*" MinWidth="170">
                      <DataGridTemplateColumn.CellTemplate><DataTemplate>
                        <StackPanel Orientation="Horizontal">
                          <TextBlock Text="{Binding Label}" VerticalAlignment="Center"/>
                          <Border Style="{StaticResource Pill}" Background="{Fill}" Margin="10,0,0,0" Visibility="{Binding MainVisible}"><TextBlock Style="{StaticResource PillText}" Text="Main feature"/></Border>
                        </StackPanel>
                      </DataTemplate></DataGridTemplateColumn.CellTemplate>
                    </DataGridTemplateColumn>
                    <DataGridTextColumn Header="Length" Binding="{Binding Length}" Width="96"/>
                    <DataGridTextColumn Header="Size" Binding="{Binding Size}" Width="96"/>
                    <DataGridTextColumn Header="Chapters" Binding="{Binding ChaptersText}" Width="90"/>
                    <DataGridTextColumn Header="Picture" Binding="{Binding Video}" Width="110"/>
                    <DataGridTextColumn Header="Sound" Binding="{Binding Audio}" Width="1*" MinWidth="120"/>
                  </DataGrid.Columns>
                </DataGrid>
                <StackPanel x:Name="PanelNoTitles" VerticalAlignment="Center" HorizontalAlignment="Center" MaxWidth="520">
                  <Image x:Name="ImgBig" Width="88" Height="88" Margin="0,0,0,14" RenderOptions.BitmapScalingMode="HighQuality"/>
                  <TextBlock x:Name="TxtNoTitles" TextWrapping="Wrap" TextAlignment="Center" FontSize="15" LineHeight="23" Foreground="{Soft}"/>
                </StackPanel>
              </Grid>
            </DockPanel>
          </Border>

          <Border Grid.Column="2" Style="{StaticResource Card}" Padding="16,12">
            <DockPanel>
              <StackPanel DockPanel.Dock="Bottom" Margin="0,12,0,0">
                <TextBlock x:Name="TxtSaveAs" TextWrapping="Wrap" Foreground="{Soft}" FontSize="12.5" Margin="0,0,0,10"/>
                <TextBlock x:Name="TxtFilmsSetLink" Margin="0,-6,0,10" Visibility="Collapsed"><Hyperlink x:Name="LnkFilmsSet" Foreground="{Accent}">Open Settings to pick the folder</Hyperlink></TextBlock>
                <Button x:Name="BtnAddQueue" Style="{StaticResource Accent}" HorizontalAlignment="Left" Margin="0" IsEnabled="False" ToolTip="Rip, shrink and file the ticked titles">
                  <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE710;" Style="{StaticResource IconText}"/><TextBlock Text="Add to queue"/></StackPanel>
                </Button>
              </StackPanel>
              <ScrollViewer VerticalScrollBarVisibility="Auto">
                <StackPanel Margin="0,0,6,0">
                  <TextBlock Text="Save as" FontWeight="SemiBold" FontSize="15"/>
                  <StackPanel Orientation="Horizontal" Margin="0,2,0,0">
                    <RadioButton x:Name="RbFilm" Content="Film" GroupName="Kind" Margin="0,8,24,0" IsChecked="True"/>
                    <RadioButton x:Name="RbTv" Content="TV episodes" GroupName="Kind"/>
                  </StackPanel>
                  <StackPanel x:Name="PanelFilm">
                    <TextBlock Text="Film name" Style="{StaticResource Label}"/>
                    BOX:TxtFilmName
                    <TextBlock Text="Year" Style="{StaticResource Label}"/>
                    <DockPanel>
                      <Button x:Name="BtnTmdbFilm" DockPanel.Dock="Right" Content="Look up on TMDb" Style="{StaticResource Small}" Margin="10,0,0,0" ToolTip="Find the film's proper name and year on The Movie Database"/>
                      <StackPanel Orientation="Horizontal">BOX:TxtYear:84</StackPanel>
                    </DockPanel>
                  </StackPanel>
                  <StackPanel x:Name="PanelTv" Visibility="Collapsed">
                    <TextBlock Text="Show name" Style="{StaticResource Label}"/>
                    BOX:TxtShow
                    <StackPanel Orientation="Horizontal">
                      <StackPanel Margin="0,0,16,0"><TextBlock Text="Season" Style="{StaticResource Label}"/><StackPanel Orientation="Horizontal">BOX:TxtSeason:64</StackPanel></StackPanel>
                      <StackPanel><TextBlock Text="First episode" Style="{StaticResource Label}"/><StackPanel Orientation="Horizontal">BOX:TxtEpisode:64</StackPanel></StackPanel>
                    </StackPanel>
                    <Button x:Name="BtnTmdbTv" Content="Look up on TMDb" Style="{StaticResource Small}" HorizontalAlignment="Left" Margin="0,10,0,0" ToolTip="Find the show's proper name on The Movie Database"/>
                  </StackPanel>
                  <TextBlock Text="Shrink with" Style="{StaticResource Label}" Margin="0,14,0,4"/>
                  <ComboBox x:Name="CmbPreset"/>
                </StackPanel>
              </ScrollViewer>
            </DockPanel>
          </Border>
        </Grid>

        <!-- The queue -->
        <Border Grid.Row="2" Style="{StaticResource Card}" ClipToBounds="True">
          <DockPanel>
            <Border DockPanel.Dock="Top" BorderBrush="{Line}" BorderThickness="0,0,0,1" Padding="14,8">
              <DockPanel>
                <StackPanel DockPanel.Dock="Right" Orientation="Horizontal">
                  <Button x:Name="BtnPause" Content="Pause" Style="{StaticResource Small}" IsEnabled="False" ToolTip="Hold it before its next step (or let it go on)"/>
                  <Button x:Name="BtnUp" Style="{StaticResource Small}" IsEnabled="False" ToolTip="Move up"><TextBlock Text="&#xE74A;" FontFamily="Segoe MDL2 Assets" FontSize="12"/></Button>
                  <Button x:Name="BtnDown" Style="{StaticResource Small}" IsEnabled="False" ToolTip="Move down"><TextBlock Text="&#xE74B;" FontFamily="Segoe MDL2 Assets" FontSize="12"/></Button>
                  <Button x:Name="BtnRemove" Content="Remove" Style="{StaticResource Small}" IsEnabled="False"/>
                  <Button x:Name="BtnOpenFolder" Content="Open folder" Style="{StaticResource Small}" IsEnabled="False"/>
                  <Button x:Name="BtnClearDone" Content="Clear finished" Style="{StaticResource Small}" Margin="0" IsEnabled="False"/>
                </StackPanel>
                <TextBlock Text="Queue" FontWeight="SemiBold" FontSize="15" VerticalAlignment="Center"/>
                <TextBlock x:Name="TxtQueueInfo" Foreground="{Soft}" VerticalAlignment="Center" Margin="12,0,0,0" TextTrimming="CharacterEllipsis"/>
              </DockPanel>
            </Border>
            <Grid>
              <ListBox x:Name="LstQueue" Background="Transparent" BorderThickness="0" ItemContainerStyle="{StaticResource QueueRow}" ScrollViewer.HorizontalScrollBarVisibility="Disabled">
                <ListBox.ItemTemplate><DataTemplate>
                  <Grid>
                    <Grid.ColumnDefinitions><ColumnDefinition Width="2*"/><ColumnDefinition Width="230"/><ColumnDefinition Width="3*"/></Grid.ColumnDefinitions>
                    <StackPanel VerticalAlignment="Center" Margin="0,0,14,0">
                      <TextBlock Text="{Binding Name}" FontWeight="SemiBold" TextTrimming="CharacterEllipsis" ToolTip="{Binding Where}"/>
                      <TextBlock Text="{Binding StepText}" Foreground="{Soft}" FontSize="12.5" Margin="0,2,0,0"/>
                    </StackPanel>
                    <StackPanel Grid.Column="1" VerticalAlignment="Center" Margin="0,0,14,0">
                      <ProgressBar Value="{Binding Percent, Mode=OneWay}" Height="6"/>
                      <DockPanel Margin="0,3,0,0">
                        <TextBlock DockPanel.Dock="Right" Text="{Binding Eta}" Foreground="{Soft}" FontSize="12"/>
                        <TextBlock Text="{Binding PercentText}" Foreground="{Soft}" FontSize="12"/>
                      </DockPanel>
                    </StackPanel>
                    <TextBlock Grid.Column="2" Text="{Binding Detail}" Foreground="{Soft}" FontSize="12.5" TextTrimming="CharacterEllipsis" VerticalAlignment="Center" ToolTip="{Binding Detail}"/>
                  </Grid>
                </DataTemplate></ListBox.ItemTemplate>
              </ListBox>
              <TextBlock x:Name="TxtQueueEmpty" Text="Nothing queued. Read a DVD or Blu-ray, tick what you want and press Add to queue." Foreground="{Soft}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Grid>
          </DockPanel>
        </Border>
      </Grid>

      <!-- ===================== Music CDs ===================== -->
      <Grid x:Name="PanelMusic" Grid.Row="1" Visibility="Collapsed">
        <Grid.ColumnDefinitions><ColumnDefinition Width="360"/><ColumnDefinition Width="14"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
        <Border Style="{StaticResource Card}" Padding="16,14">
          <ScrollViewer VerticalScrollBarVisibility="Auto">
            <StackPanel Margin="0,0,6,0">
              <Border Width="300" Height="300" HorizontalAlignment="Left" CornerRadius="6" Background="{Band}" BorderBrush="{Line}" BorderThickness="1" ClipToBounds="True">
                <Grid>
                  <TextBlock Text="&#xE93C;" FontFamily="Segoe MDL2 Assets" FontSize="96" Foreground="{Line}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                  <Image x:Name="ImgCover" Stretch="UniformToFill" RenderOptions.BitmapScalingMode="HighQuality"/>
                </Grid>
              </Border>
              <TextBlock Text="Album artist" Style="{StaticResource Label}" Margin="0,14,0,4"/>
              BOX:TxtAlbumArtist
              <TextBlock Text="Album" Style="{StaticResource Label}"/>
              BOX:TxtAlbum
              <Grid>
                <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="12"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                <StackPanel><TextBlock Text="Year" Style="{StaticResource Label}"/><StackPanel Orientation="Horizontal">BOX:TxtCdYear:70</StackPanel></StackPanel>
                <StackPanel Grid.Column="2"><TextBlock Text="Genre" Style="{StaticResource Label}"/>BOX:TxtGenre</StackPanel>
              </Grid>
              <TextBlock x:Name="TxtMbInfo" TextWrapping="Wrap" Foreground="{Soft}" FontSize="12.5" Margin="0,14,0,0" LineHeight="19"/>
              <TextBlock x:Name="TxtMbAdd" Margin="0,6,0,0" Visibility="Collapsed"><Hyperlink x:Name="LnkMbAdd" Foreground="{Accent}">Add this CD to MusicBrainz</Hyperlink></TextBlock>
              <Button x:Name="BtnVersions" Content="Which version is yours?" Style="{StaticResource Small}" HorizontalAlignment="Left" Margin="0,10,0,0" Visibility="Collapsed"/>
            </StackPanel>
          </ScrollViewer>
        </Border>

        <Border Grid.Column="2" Style="{StaticResource Card}" ClipToBounds="True">
          <DockPanel>
            <Border DockPanel.Dock="Top" BorderBrush="{Line}" BorderThickness="0,0,0,1" Padding="14,10">
              <DockPanel>
                <StackPanel DockPanel.Dock="Right" Orientation="Horizontal">
                  <Button x:Name="BtnAllTracks" Content="Tick all" Style="{StaticResource Small}"/>
                  <Button x:Name="BtnNoTracks" Content="Untick all" Style="{StaticResource Small}" Margin="0"/>
                </StackPanel>
                <TextBlock Text="Tracks" FontWeight="SemiBold" FontSize="15" VerticalAlignment="Center"/>
                <TextBlock x:Name="TxtTracksInfo" Foreground="{Soft}" VerticalAlignment="Center" Margin="12,0,0,0"/>
              </DockPanel>
            </Border>
            <Border x:Name="BarMusicMissing" DockPanel.Dock="Top" Background="{Band}" BorderBrush="{Line}" BorderThickness="0,0,0,1" Padding="14,8" Visibility="Collapsed">
              <DockPanel>
                <Button x:Name="BtnMusicTools" DockPanel.Dock="Right" Content="Settings..." Style="{StaticResource Small}" Margin="10,0,0,0"/>
                <TextBlock x:Name="TxtMusicMissing" TextWrapping="Wrap" Foreground="{Warn}" VerticalAlignment="Center"/>
              </DockPanel>
            </Border>
            <Border DockPanel.Dock="Bottom" BorderBrush="{Line}" BorderThickness="0,1,0,0" Padding="14,10">
              <DockPanel>
                <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" VerticalAlignment="Center">
                  <CheckBox x:Name="ChkCdCatalogue" Content="Also add to CD Catalogue" Margin="0,0,16,0" VerticalAlignment="Center" ToolTip="Adds the CD to CD Catalogue's list too (while CD Catalogue is closed)"/>
                  <Button x:Name="BtnStopCd" Content="Stop" IsEnabled="False"/>
                  <Button x:Name="BtnRipCd" Style="{StaticResource Accent}" Margin="0" IsEnabled="False">
                    <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE896;" Style="{StaticResource IconText}"/><TextBlock Text="Rip CD"/></StackPanel>
                  </Button>
                </StackPanel>
                <StackPanel VerticalAlignment="Center" Margin="0,0,16,0">
                  <ProgressBar x:Name="BarCd" Height="6" Visibility="Collapsed" Margin="0,0,0,6"/>
                  <TextBlock x:Name="TxtMusicSaveAs" TextWrapping="Wrap" Foreground="{Soft}" FontSize="12.5"/>
                  <TextBlock x:Name="TxtMusicSetLink" Margin="0,4,0,0" Visibility="Collapsed"><Hyperlink x:Name="LnkMusicSet" Foreground="{Accent}">Open Settings to pick your Music folder</Hyperlink></TextBlock>
                </StackPanel>
              </DockPanel>
            </Border>
            <Grid>
              <DataGrid x:Name="GridTracks" Style="{StaticResource Grid}" RowHeight="40">
                <DataGrid.Resources><SolidColorBrush x:Key="{x:Static SystemColors.ControlBrushKey}" Color="Transparent"/></DataGrid.Resources>
                <DataGrid.Columns>
                  <DataGridTemplateColumn Header="" Width="46">
                    <DataGridTemplateColumn.CellTemplate><DataTemplate><CheckBox IsChecked="{Binding Picked, Mode=TwoWay, UpdateSourceTrigger=PropertyChanged}" HorizontalAlignment="Center"/></DataTemplate></DataGridTemplateColumn.CellTemplate>
                  </DataGridTemplateColumn>
                  <DataGridTextColumn Header="No." Binding="{Binding NumberText}" Width="54"/>
                  <DataGridTemplateColumn Header="Title" Width="2*" MinWidth="200">
                    <DataGridTemplateColumn.CellTemplate><DataTemplate><TextBox Style="{StaticResource CellBox}" Text="{Binding Title, Mode=TwoWay, UpdateSourceTrigger=PropertyChanged}" ToolTip="Esc empties it"/></DataTemplate></DataGridTemplateColumn.CellTemplate>
                  </DataGridTemplateColumn>
                  <DataGridTemplateColumn Header="Artist" Width="1.3*" MinWidth="140">
                    <DataGridTemplateColumn.CellTemplate><DataTemplate><TextBox Style="{StaticResource CellBox}" Text="{Binding Artist, Mode=TwoWay, UpdateSourceTrigger=PropertyChanged}" ToolTip="Esc empties it"/></DataTemplate></DataGridTemplateColumn.CellTemplate>
                  </DataGridTemplateColumn>
                  <DataGridTextColumn Header="Length" Binding="{Binding Length}" Width="76"/>
                  <DataGridTextColumn Header="" Binding="{Binding Status}" Width="1*" MinWidth="110"/>
                </DataGrid.Columns>
              </DataGrid>
              <StackPanel x:Name="PanelNoCd" VerticalAlignment="Center" HorizontalAlignment="Center" MaxWidth="520">
                <TextBlock Text="&#xE93C;" FontFamily="Segoe MDL2 Assets" FontSize="64" Foreground="{Line}" HorizontalAlignment="Center" Margin="0,0,0,12"/>
                <TextBlock x:Name="TxtNoCd" TextWrapping="Wrap" TextAlignment="Center" FontSize="15" LineHeight="23" Foreground="{Soft}"/>
              </StackPanel>
            </Grid>
          </DockPanel>
        </Border>
      </Grid>
    </Grid>
  </DockPanel>
</Window>
'@

function Set-Status([string]$Text, [string]$Tone = 'Soft') {
    $script:UI.TxtStatus.Text = $Text
    $script:UI.TxtStatus.Foreground = Get-Brush $Tone
    $script:UI.TxtStatus.ToolTip = $Text
}

function Invoke-Safely([scriptblock]$Action) {
    try { & $Action }
    catch {
        Write-AppLog "Error: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
        Set-Status "Something went wrong: $($_.Exception.Message)" 'Bad'
    }
}

# ---------------------------------------------------------------------------
#  The programs, the drives and the tabs
# ---------------------------------------------------------------------------
function Update-Tools {
    $script:Tools = @{ MakeMkv = Find-Tool 'MakeMkv'; HandBrake = Find-Tool 'HandBrake'; Ffmpeg = Find-Tool 'Ffmpeg' }
    $script:Runner.MakeMkv = $script:Tools.MakeMkv
    $script:Runner.HandBrake = $script:Tools.HandBrake
    $ui = $script:UI
    if (-not $ui) { return }
    $miss = @()
    if (-not $script:Tools.MakeMkv) { $miss += 'MakeMKV (to read DVDs and Blu-rays)' }
    if (-not $script:Tools.HandBrake) { $miss += 'HandBrakeCLI (to shrink them; without it, choose "Don''t shrink")' }
    $ui.TxtFilmsMissing.Text = if ($miss.Count) { "Not found on this PC: $($miss -join ', and '). Settings has an Install button for each." } else { '' }
    $ui.BarFilmsMissing.Visibility = $(if ($miss.Count) { 'Visible' } else { 'Collapsed' })
    $ui.TxtMusicMissing.Text = if (-not $script:Tools.Ffmpeg) { 'ffmpeg (which makes the MP3s) isn''t on this PC. Settings has an Install button for it.' } else { '' }
    $ui.BarMusicMissing.Visibility = $(if ($script:Tools.Ffmpeg) { 'Collapsed' } else { 'Visible' })
    Update-MusicButtons
}

function Update-Drives {
    $ui = $script:UI
    $keep = Get-Drive
    $ui.CmbDrive.Items.Clear()
    $names = @{}
    try { foreach ($d in @(Get-CimInstance Win32_CDROMDrive -ErrorAction Stop)) { if ($d.Drive) { $names[[string]$d.Drive] = [string]$d.Caption } } } catch { Write-AppLog "Couldn't list the drives: $($_.Exception.Message)" }
    $letters = @([DiscRip.DriveWatcher]::Letters())
    if ($env:DR_TEST_DRIVES) { $letters = @($env:DR_TEST_DRIVES -split ',') }   # tests: made-up drives
    foreach ($l in $letters) {
        $item = New-Object Windows.Controls.ComboBoxItem
        $item.Content = $(if ($names[$l]) { "$l  $($names[$l])" } else { "$l  Disc drive" })
        $item.Tag = $l
        [void]$ui.CmbDrive.Items.Add($item)
    }
    if (-not $letters.Count) {
        $item = New-Object Windows.Controls.ComboBoxItem; $item.Content = 'No disc drive found'; $item.Tag = ''
        [void]$ui.CmbDrive.Items.Add($item)
    }
    $want = if ($keep) { $keep } else { $script:Settings.Drive }
    $ui.CmbDrive.SelectedIndex = 0
    for ($i = 0; $i -lt $ui.CmbDrive.Items.Count; $i++) { if ($ui.CmbDrive.Items[$i].Tag -eq $want) { $ui.CmbDrive.SelectedIndex = $i } }
    $ui.BtnRead.IsEnabled = [bool]$letters.Count
    $ui.BtnEject.IsEnabled = [bool]$letters.Count
}

function Get-Drive {
    $it = $script:UI.CmbDrive.SelectedItem
    if ($it) { return [string]$it.Tag }
    return ''
}

function Select-Tab([string]$Tab) {
    $ui = $script:UI
    $script:Tab = $Tab
    $script:Settings.LastTab = $Tab
    $ui.PanelFilms.Visibility = $(if ($Tab -eq 'films') { 'Visible' } else { 'Collapsed' })
    $ui.PanelMusic.Visibility = $(if ($Tab -eq 'music') { 'Visible' } else { 'Collapsed' })
    $rb = if ($Tab -eq 'music') { $ui.TabMusic } else { $ui.TabFilms }
    if (-not $rb.IsChecked) { $rb.IsChecked = $true }
}

# ---------------------------------------------------------------------------
#  Read disc: what kind it is, then the right tab
# ---------------------------------------------------------------------------
function Read-Disc {
    $ui = $script:UI
    $letter = Get-Drive
    if (-not $letter) { Set-Status 'This PC has no DVD, Blu-ray or CD drive that Windows can see.' 'Warn'; return }
    if ($script:InfoJob) { Set-Status 'Already reading a disc. Cancel stops it.'; return }
    if ($script:CdJob -and -not $script:CdJob.Finished) { Set-Status "A CD is being ripped in $($script:CdJob.Letter)." 'Warn'; return }
    if ($script:Runner.RipDrive -eq $letter) { Set-Status "$letter is busy: a title is being ripped from it. It can be read again once the rip is done." 'Warn'; return }
    $label = ''
    $key = [DiscRip.DriveWatcher]::KeyOf($letter, [ref]$label)
    if (-not $key) { $ui.TxtDisc.Text = "No disc in $letter"; Set-Status "There's no disc in $letter (or it's still spinning up: try again in a moment)." 'Warn'; return }
    $tracks = 0; $toc = $null
    $root = "$letter\"
    $type = [DiscRip.DiscType]::Detect($root, 0)
    if ($type -eq 'data') {
        try { $toc = [DiscRip.CdDrive]::ReadToc($letter); $tracks = $toc.Tracks } catch { Write-AppLog "TOC of $letter`: $($_.Exception.Message)" }
        $type = [DiscRip.DiscType]::Detect($root, $tracks)
    }
    $script:DiscKey = $key; $script:DiscLabel = $label; $script:DiscType = $type; $script:DiscDrive = $letter
    $ui.TxtDisc.Text = '{0} in {1}{2}' -f [DiscRip.DiscType]::Describe($type), $letter, $(if ($label -and $type -ne 'audio') { "  $script:Dot  $label" } else { '' })
    Write-AppLog "Read disc $letter`: $type, label '$label'"
    switch ($type) {
        { $_ -in 'bluray', 'dvd' } { Select-Tab 'films'; Start-FilmScan $letter }
        'audio' { Select-Tab 'music'; Read-MusicCd $letter $toc }
        default { Set-Status "The disc in $letter is a data disc (no film or music on it that Disc Ripper can rip)." 'Warn' }
    }
}

function Invoke-Eject {
    $letter = Get-Drive
    if (-not $letter) { return }
    if ($script:Runner.RipDrive -eq $letter) { Set-Status "A title is being ripped from $letter. Remove it from the queue first, or wait." 'Warn'; return }
    if ($script:CdJob -and -not $script:CdJob.Finished -and $script:CdJob.Letter -eq $letter) { Set-Status 'A CD is being ripped. Stop it first.' 'Warn'; return }
    try { [DiscRip.CdDrive]::Eject($letter); Set-Status "Ejected $letter." }
    catch {
        try { (New-Object -ComObject Shell.Application).Namespace(17).ParseName("$letter\").InvokeVerb('Eject'); Set-Status "Ejected $letter." }
        catch { Set-Status "Couldn't eject $letter`: $($_.Exception.Message)" 'Warn' }
    }
}

function Watch-Drives {
    <# A disc going in or coming out (the watcher checks the drives every couple of seconds in the background). #>
    $keys = $script:Watcher.Keys()
    foreach ($l in @($keys.Keys)) {
        $now = [string]$keys[$l]
        $was = if ($script:SeenKeys.ContainsKey($l)) { [string]$script:SeenKeys[$l] } else { $null }
        $script:SeenKeys[$l] = $now
        if ($now -eq $was) { continue }
        $first = $null -eq $was
        if ($now -and -not $first) {
            # A disc went in: use that drive, and read it if that's set.
            if ((Get-Drive) -ne $l) { for ($i = 0; $i -lt $script:UI.CmbDrive.Items.Count; $i++) { if ($script:UI.CmbDrive.Items[$i].Tag -eq $l) { $script:UI.CmbDrive.SelectedIndex = $i } } }
            if ($script:Settings.AutoRead -and -not $script:InfoJob -and -not ($script:CdJob -and -not $script:CdJob.Finished) -and $script:Runner.RipDrive -ne $l) { Read-Disc }
            elseif (-not $script:Settings.AutoRead) { Set-Status "A disc went into $l. Press Read disc to see what's on it." }
        } elseif ($now -and $first -and $script:Settings.AutoRead -and $script:StartRead -and (Get-Drive) -eq $l -and -not $script:Runner.Busy) {
            $script:StartRead = $false
            Read-Disc
        } elseif (-not $now -and -not $first -and $l -eq $script:DiscDrive) {
            $script:UI.TxtDisc.Text = "No disc in $l"
            if ($script:InfoJob) { $script:InfoJob.Cancel = $true }
        }
    }
}

# ---------------------------------------------------------------------------
#  Films: MakeMKV's disc scan, the titles, the name and the queue
# ---------------------------------------------------------------------------
function Start-FilmScan([string]$Letter) {
    $ui = $script:UI
    if (-not $script:Tools.MakeMkv) {
        Show-Titles $null
        $ui.TxtNoTitles.Text = 'MakeMKV is needed to read DVDs and Blu-rays, and it isn''t on this PC. Settings has an Install button, or Browse... to where it is.'
        Set-Status 'MakeMKV not found: see Settings.' 'Warn'
        return
    }
    $job = New-Object DiscRip.CaptureJob
    $job.Exe = $script:Tools.MakeMkv
    $job.Arguments = '-r --cache=1 info disc:9999'   # the drives only (quick), to find this drive's number
    $script:InfoJob = $job; $script:InfoStage = 'drives'; $script:InfoLetter = $Letter
    $job.Start()
    Show-Titles $null
    $ui.TxtNoTitles.Text = "Reading the $([DiscRip.DiscType]::Describe($script:DiscType)) with MakeMKV..."
    $ui.PanelBusy.Visibility = 'Visible'; $ui.BarBusy.IsIndeterminate = $true; $ui.BtnCancelRead.Visibility = 'Visible'
    Set-Status "MakeMKV is reading the disc in $Letter. A DVD takes about a minute, a Blu-ray a little longer."
}

function Watch-FilmScan {
    $job = $script:InfoJob
    if (-not $job) { return }
    $ui = $script:UI
    if (-not $job.Finished) {
        if ($job.Percent -ge 0) { $ui.BarBusy.IsIndeterminate = $false; $ui.BarBusy.Value = $job.Percent }
        if ($job.Step) { Set-Status "MakeMKV: $($job.Step)" }
        return
    }
    $script:InfoJob = $null
    if ($job.Cancel) { $ui.PanelBusy.Visibility = 'Collapsed'; Set-Status 'Stopped reading the disc.' 'Warn'; $ui.TxtNoTitles.Text = 'Press Read disc to read it again.'; return }
    if ($job.Error) { $ui.PanelBusy.Visibility = 'Collapsed'; Set-Status "MakeMKV couldn't be started: $($job.Error)" 'Bad'; return }
    $info = [DiscRip.DiscInfo]::Parse($job.Output)
    if ($info.KeyExpired) { $ui.PanelBusy.Visibility = 'Collapsed'; Show-KeyExpired $info.ExpiredText; return }
    if ($script:InfoStage -eq 'drives') {
        $script:InfoIndex = [DiscRip.DiscInfo]::DriveIndex($job.Output, $script:InfoLetter)
        $src = if ($script:InfoIndex -ge 0) { "disc:$script:InfoIndex" } else { "dev:$script:InfoLetter" }
        $next = New-Object DiscRip.CaptureJob
        $next.Exe = $job.Exe
        $next.Arguments = "-r --progress=-same info $src"
        $script:InfoJob = $next; $script:InfoStage = 'titles'
        $next.Start()
        return
    }
    $ui.PanelBusy.Visibility = 'Collapsed'
    if (-not $info.Titles.Count) {
        Show-Titles $null
        $why = ($info.Messages | Where-Object { $_ -match '(?i)fail|error|can''t|cannot|no disc|protect' } | Select-Object -Last 1)
        $ui.TxtNoTitles.Text = "MakeMKV found no titles to rip on this disc.$(if ($why) { " It said: $why" })"
        Set-Status 'No titles found on the disc.' 'Warn'
        Write-AppLog "No titles: $(($info.Messages | Select-Object -Last 3) -join ' | ')"
        return
    }
    Show-Titles $info
    $script:DiscInfo = $info
    $script:DiscIndex = $script:InfoIndex
    $name = [DiscRip.Names]::FromLabel($(if ($info.Volume) { $info.Volume } elseif ($script:DiscLabel) { $script:DiscLabel } else { $info.Name }))
    if (-not $name -and $info.Name) { $name = $info.Name }
    $ui.TxtFilmName.Text = $name; $ui.TxtYear.Text = ''
    # Three or more titles of episode length and no film-length one: probably TV.
    $eps = @($info.Titles | Where-Object { $_.Seconds -ge 900 -and $_.Seconds -le 4500 })
    $long = @($info.Titles | Where-Object { $_.Seconds -gt 4800 })
    if ($eps.Count -ge 3 -and -not $long.Count) {
        $ui.RbTv.IsChecked = $true; $ui.TxtShow.Text = $name; $ui.TxtSeason.Text = '1'; $ui.TxtEpisode.Text = '1'
        foreach ($t in $eps) { $t.Picked = $true }
    } else { $ui.RbFilm.IsChecked = $true }
    Set-PresetForDisc
    $main = @($info.Titles | Where-Object { $_.Main })[0]
    Set-Status ("Found {0} on the disc. The main feature is {1} ({2}, {3})." -f (Get-Plural $info.Titles.Count 'title' 'titles'), $main.Label, $main.Length, $main.Size) 'Good'
    if ($script:Settings.TmdbKey -and $name -and $ui.RbFilm.IsChecked) { Find-FilmOnTmdb -Quiet }
}

function Show-KeyExpired([string]$Text) {
    Set-Status "MakeMKV's key or beta period has run out." 'Bad'
    $script:UI.TxtNoTitles.Text = "MakeMKV won't read discs until it has a current key.`n$Text"
    if (Show-AppMessage "MakeMKV says its key or free beta period has run out:`n`n$Text`n`nMakeMKV is free while in beta: the current beta key is on MakeMKV's forum. Open MakeMKV, choose Help, Register and paste the key in, then press Read disc again. (Or update MakeMKV to its newest version.)" -YesText 'Open the beta key page' -NoText 'Close') {
        Start-Process 'https://forum.makemkv.com/forum/viewtopic.php?t=1053'
    }
}

function Show-Titles($Info) {
    $ui = $script:UI
    if (-not $Info) {
        $ui.GridTitles.ItemsSource = $null
        $ui.PanelNoTitles.Visibility = 'Visible'
        $ui.TxtTitlesInfo.Text = ''
        $script:DiscInfo = $null
    } else {
        $script:DiscInfo = $Info
        $ui.GridTitles.ItemsSource = $Info.Titles
        $ui.PanelNoTitles.Visibility = 'Collapsed'
        $ui.TxtTitlesInfo.Text = '{0} {1} {2}' -f (Get-Plural $Info.Titles.Count 'title' 'titles'), $script:Dot, $(if ($Info.Name) { $Info.Name } else { $script:DiscLabel })
        foreach ($t in $Info.Titles) { $t.Add_PropertyChanged({ Update-FilmPreview }) }
    }
    Update-FilmPreview
}

function Set-PresetForDisc {
    $want = if ($script:DiscType -eq 'dvd') { $script:Settings.DvdPreset } else { $script:Settings.BluRayPreset }
    $script:UI.CmbPreset.SelectedItem = $(if ($want) { $want } else { $script:NoShrink })
    if ($script:UI.CmbPreset.SelectedIndex -lt 0) { $script:UI.CmbPreset.SelectedItem = $script:NoShrink }
}

function Get-FilmPlan {
    <# What each ticked title becomes: @{ Title; Kind; Name; Dest }, or a reason it can't be queued yet (Problem). #>
    $ui = $script:UI
    $info = $script:DiscInfo
    $plan = New-Object Collections.Generic.List[object]
    if (-not $info) { return @{ Problem = 'Read a DVD or Blu-ray first.'; Items = $plan } }
    $picked = @($info.Titles | Where-Object { $_.Picked })
    if (-not $picked.Count) { return @{ Problem = 'Tick the titles to rip.'; Items = $plan } }
    if ($ui.RbTv.IsChecked) {
        $show = $ui.TxtShow.Text.Trim()
        if (-not $show) { return @{ Problem = 'Type the show''s name.'; Items = $plan } }
        $season = 0; $ep = 0
        if (-not [int]::TryParse($ui.TxtSeason.Text.Trim(), [ref]$season) -or $season -lt 0 -or $season -gt 99) { return @{ Problem = 'The season needs to be a number (0 to 99).'; Items = $plan } }
        if (-not [int]::TryParse($ui.TxtEpisode.Text.Trim(), [ref]$ep) -or $ep -lt 1 -or $ep -gt 999) { return @{ Problem = 'The first episode needs to be a number.'; Items = $plan } }
        $root = $script:Settings.TvFolder
        if (-not $root) { return @{ Problem = 'Pick your TV folder in Settings first.'; Items = $plan } }
        foreach ($t in $picked) {
            $dest = [DiscRip.Names]::Tv($root, $show, $season, $ep)
            $plan.Add(@{ Title = $t; Kind = 'tv'; Name = [IO.Path]::GetFileNameWithoutExtension($dest); Dest = $dest })
            $ep++
        }
    } else {
        $film = $ui.TxtFilmName.Text.Trim()
        if (-not $film) { return @{ Problem = 'Type the film''s name.'; Items = $plan } }
        $year = $ui.TxtYear.Text.Trim()
        if ($year -and $year -notmatch '^(18|19|20)\d\d$') { return @{ Problem = 'The year needs four figures, such as 1984 (or leave it empty).'; Items = $plan } }
        $root = $script:Settings.FilmsFolder
        if (-not $root) { return @{ Problem = 'Pick your Films folder in Settings first.'; Items = $plan } }
        $main = @($picked | Where-Object { $_.Main })[0]
        if (-not $main) { $main = $picked[0] }
        $filmName = [DiscRip.Names]::FilmName($film, $year)
        foreach ($t in $picked) {
            if ($t -eq $main) { $plan.Add(@{ Title = $t; Kind = 'film'; Name = $filmName; Dest = [DiscRip.Names]::Film($root, $film, $year) }) }
            else { $plan.Add(@{ Title = $t; Kind = 'extra'; Name = "$filmName - $($t.Label)"; Dest = [DiscRip.Names]::Extra($root, $film, $year, "$($t.Label) ($($t.Length))".Replace(':', '.')) }) }
        }
    }
    return @{ Problem = ''; Items = $plan }
}

function Update-FilmPreview {
    $ui = $script:UI
    if (-not $ui) { return }
    $p = Get-FilmPlan
    $ui.BtnAddQueue.IsEnabled = -not $p.Problem
    $ui.TxtFilmsSetLink.Visibility = $(if ($p.Problem -like '*in Settings first*') { 'Visible' } else { 'Collapsed' })
    $ui.LnkFilmsSet.Inlines.Clear(); $ui.LnkFilmsSet.Inlines.Add($(if ($ui.RbTv.IsChecked) { 'Open Settings to pick your TV folder' } else { 'Open Settings to pick your Films folder' }))
    if ($p.Problem) { $ui.TxtSaveAs.Text = $p.Problem; return }
    $first = $p.Items[0].Dest
    $free = [DiscRip.Names]::Free($first)
    $txt = "Saved as $first"
    if ($free -ne $first) { $txt += "`n(That name is taken, so it'll be $([IO.Path]::GetFileName($free)).)" }
    if ($p.Items.Count -gt 1) { $txt += "`nand $(Get-Plural ($p.Items.Count - 1) 'more title' 'more titles')$(if ($ui.RbFilm.IsChecked) { ' in its Other folder (extras)' } else { ' as the next episodes' })." }
    $preset = [string]$ui.CmbPreset.SelectedItem
    $txt += "`n$(if ($preset -eq $script:NoShrink) { 'Kept as MakeMKV rips it (not shrunk).' } else { "Shrunk with HandBrake: $preset." })"
    $ui.TxtSaveAs.Text = $txt
}

function Add-ToQueue {
    $ui = $script:UI
    $p = Get-FilmPlan
    if ($p.Problem) { Set-Status $p.Problem 'Warn'; return }
    $work = Get-WorkFolder
    $need = ($p.Items | ForEach-Object { $_.Title.Bytes } | Measure-Object -Sum).Sum
    try {
        if (-not (Test-Path -LiteralPath $work)) { New-Item -ItemType Directory -Path $work -Force | Out-Null }
        $free = (New-Object IO.DriveInfo ([IO.Path]::GetPathRoot($work))).AvailableFreeSpace
        if ($need -gt 0 -and $free -lt $need * 1.05) {
            if (-not (Show-AppMessage ("The work folder's drive has {0} free, and ripping these needs about {1}. Queue them anyway? (Settings can move the work folder to a bigger drive.)" -f [DiscRip.Runner]::Gb($free), [DiscRip.Runner]::Gb($need)) -YesText 'Queue them' -NoText 'Cancel')) { return }
        }
    } catch { Write-AppLog "Free space: $($_.Exception.Message)" }
    $preset = [string]$ui.CmbPreset.SelectedItem
    if ($preset -eq $script:NoShrink) { $preset = '' }
    if ($preset -and -not $script:Tools.HandBrake) {
        if (-not (Show-AppMessage 'HandBrakeCLI isn''t on this PC, so these will wait after ripping until it is (Settings has an Install button). Queue them anyway?' -YesText 'Queue them' -NoText 'Cancel')) { return }
    }
    foreach ($x in $p.Items) {
        $it = New-Object DiscRip.QueueItem
        $it.Id = [guid]::NewGuid().ToString('N').Substring(0, 12)
        $it.Name = $x.Name; $it.Kind = $x.Kind; $it.DiscType = $script:DiscType
        $it.DiscKey = $script:DiscKey; $it.DiscLabel = $script:DiscLabel; $it.Drive = $script:DiscDrive; $it.DriveIndex = [int]$script:DiscIndex
        $it.TitleIndex = $x.Title.Index; $it.TitleLength = $x.Title.Length; $it.TitleBytes = $x.Title.Bytes
        $it.Preset = $preset; $it.AllTracks = [bool]$script:Settings.AllTracks
        $it.Dest = $x.Dest; $it.WorkDir = Join-Path $work $it.Id
        $it.State = 'Waiting'; $it.Detail = 'Waiting to rip'
        $script:Runner.Items.Add($it)
    }
    $script:Runner.EjectAfterRip = [bool]$script:Settings.EjectAfterRip
    Save-Queue
    Update-QueueView
    Set-Status "Queued $(Get-Plural $p.Items.Count 'title' 'titles'). Ripping starts now; you can keep using Disc Ripper." 'Good'
    Write-AppLog "Queued: $(($p.Items | ForEach-Object { $_.Name }) -join '; ')"
}

$script:QueueFields = 'Id', 'Name', 'Kind', 'DiscType', 'DiscKey', 'DiscLabel', 'Drive', 'DriveIndex', 'TitleIndex', 'TitleLength', 'TitleBytes', 'Preset', 'AllTracks', 'Dest', 'WorkDir', 'Ripped', 'Shrunk', 'Final', 'State', 'Detail', 'Paused'
function Save-Queue {
    try {
        $rows = @($script:Runner.Items | Where-Object { $_.State -ne 'Removed' } | Select-Object $script:QueueFields)
        ConvertTo-Json -InputObject $rows -Depth 3 | Set-Content -LiteralPath $script:QueuePath -Encoding UTF8
    } catch { Write-AppLog "queue.json couldn't be saved: $($_.Exception.Message)" }
}

function Import-Queue {
    if (-not (Test-Path -LiteralPath $script:QueuePath)) { return }
    try {
        $rows = Get-Content -LiteralPath $script:QueuePath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($r in @($rows)) {
            if (-not $r -or -not $r.Id) { continue }
            $it = New-Object DiscRip.QueueItem
            foreach ($f in $script:QueueFields) {
                if ($null -eq $r.$f) { continue }
                switch ($f) {
                    { $_ -in 'DriveIndex', 'TitleIndex' } { $it.$f = [int]$r.$f }
                    'TitleBytes' { $it.$f = [long]$r.$f }
                    { $_ -in 'AllTracks', 'Paused' } { $it.$f = [bool]$r.$f }
                    default { $it.$f = [string]$r.$f }
                }
            }
            # A step that was running when Disc Ripper closed starts again.
            switch ($it.State) {
                'Ripping' { $it.State = 'Waiting'; $it.Detail = 'Ripping starts again (Disc Ripper was closed)' }
                'Shrinking' { $it.State = 'ToShrink'; $it.Detail = 'Shrinking starts again (Disc Ripper was closed)' }
                'Moving' { $it.State = 'ToMove' }
            }
            $script:Runner.Items.Add($it)
        }
    } catch { Write-AppLog "queue.json couldn't be read: $($_.Exception.Message)" }
}

function Update-QueueView {
    $ui = $script:UI
    $items = @($script:Runner.Items)
    $ui.TxtQueueEmpty.Visibility = $(if ($items.Count) { 'Collapsed' } else { 'Visible' })
    $left = @($items | Where-Object { $_.State -notin 'Done', 'Failed' }).Count
    $done = @($items | Where-Object { $_.State -eq 'Done' }).Count
    $failed = @($items | Where-Object { $_.State -eq 'Failed' }).Count
    $bits = @()
    if ($left) { $bits += "$left to do" }
    if ($done) { $bits += "$done done" }
    if ($failed) { $bits += "$failed failed" }
    $ui.TxtQueueInfo.Text = $bits -join "  $script:Dot  "
    $ui.TxtTabFilms.Text = if ($left) { "Films (DVD & Blu-ray)  $left" } else { 'Films (DVD & Blu-ray)' }
    $ui.BtnClearDone.IsEnabled = [bool]($done + $failed)
    Update-QueueButtons
}

function Update-QueueButtons {
    $ui = $script:UI
    $it = $ui.LstQueue.SelectedItem
    $on = $null -ne $it
    $ui.BtnRemove.IsEnabled = $on -and $it.State -ne 'Moving'
    $ui.BtnPause.IsEnabled = $on -and $it.State -notin 'Done', 'Failed'
    $ui.BtnPause.Content = if ($on -and $it.Paused) { 'Resume' } else { 'Pause' }
    $i = if ($on) { $ui.LstQueue.SelectedIndex } else { -1 }
    $ui.BtnUp.IsEnabled = $on -and $i -gt 0
    $ui.BtnDown.IsEnabled = $on -and $i -lt $ui.LstQueue.Items.Count - 1
    $ui.BtnOpenFolder.IsEnabled = $on
}

function Remove-QueueItem {
    $it = $script:UI.LstQueue.SelectedItem
    if (-not $it) { return }
    if ($it.State -notin 'Done', 'Failed') {
        $what = if ($it.IsActive) { "It's $($it.State.ToLower()) now: that stops, and its work files are deleted." } else { 'Its work files (if any) are deleted.' }
        if (-not (Show-AppMessage "Take $($it.Name) off the queue? $what" -YesText 'Remove it' -NoText 'Keep it')) { return }
    }
    try { $script:Runner.Remove($it) } catch { Set-Status $_.Exception.InnerException.Message 'Warn'; return }
    if ($it.State -ne 'Done' -and $it.WorkDir -and (Test-Path -LiteralPath $it.WorkDir)) {
        # A program that was just stopped can hold its file for a moment: deleted a few seconds later.
        [void]$script:ToDelete.Add([pscustomobject]@{ Path = $it.WorkDir; At = (Get-Date).AddSeconds(3) })
    }
    Save-Queue; Update-QueueView
    Set-Status "Removed $($it.Name) from the queue."
}

function Open-QueueFolder {
    $it = $script:UI.LstQueue.SelectedItem
    if (-not $it) { return }
    foreach ($p in @($it.Final, $it.Shrunk, $it.Ripped)) { if ($p -and (Test-Path -LiteralPath $p)) { Start-Process explorer.exe -ArgumentList "/select,`"$p`""; return } }
    $dir = Split-Path -Parent $it.Dest
    if (Test-Path -LiteralPath $dir) { Start-Process explorer.exe -ArgumentList "`"$dir`""; return }
    $top = Split-Path -Parent $dir
    if ($top -and (Test-Path -LiteralPath $top)) { Start-Process explorer.exe -ArgumentList "`"$top`""; return }
    Set-Status "Its folder isn't there yet: $dir" 'Warn'
}

function Watch-Queue {
    $r = $script:Runner
    $r.EjectAfterRip = [bool]$script:Settings.EjectAfterRip
    $r.Tick($script:Watcher.Keys())
    if ($r.Message) { Set-Status $r.Message $(if ($r.Message -match "couldn't|failed") { 'Warn' } else { 'Good' }); Write-AppLog "Queue: $($r.Message)"; $r.Message = '' }
    if ($r.Ejected) { Write-AppLog "Ejected $($r.Ejected) after ripping"; $r.Ejected = '' }
    if ($r.KeyExpired -and -not $script:KeyShown) { $script:KeyShown = $true; Show-KeyExpired $r.ExpiredText }
    if ($r.Changed) { $r.Changed = $false; Save-Queue; Update-QueueView }
}

function Find-FilmOnTmdb([switch]$Quiet) {
    $ui = $script:UI
    $tv = [bool]$ui.RbTv.IsChecked
    $q = if ($tv) { $ui.TxtShow.Text.Trim() } else { $ui.TxtFilmName.Text.Trim() }
    $key = Unprotect-Secret $script:Settings.TmdbKey
    if (-not $key) {
        if (-not $Quiet -and (Show-AppMessage 'Looking up on TMDb needs your own free TMDb key (it takes a couple of minutes to get one). Put it in Settings. Open Settings now?' -YesText 'Open Settings' -NoText 'Not now')) { Show-Settings }
        return
    }
    if (-not $q) { Set-Status "Type the $(if ($tv) { 'show''s' } else { 'film''s' }) name first." 'Warn'; return }
    Set-Status "Looking for `"$q`" on TMDb..."
    $script:TmdbTv = $tv
    Start-Work -Work { param($q, $tv, $key) Find-OnTmdb -Query $q -Tv:$tv -Key $key } -Arguments @($q, $tv, $key) -Done {
        param($res, $err)
        if ($err) {
            Set-Status $(if ($err -match '401') { 'TMDb didn''t accept the key. Check it in Settings.' } else { "TMDb couldn't be reached: $err" }) 'Warn'
            return
        }
        $list = @($res | Where-Object { $_ })
        if (-not $list.Count) { Set-Status 'TMDb found nothing by that name. Check the spelling, or type the name and year yourself.' 'Warn'; return }
        $items = foreach ($r in $list) { @{ Main = $(if ($r.Year) { "$($r.Title) ($($r.Year))" } else { $r.Title }); Sub = $(if ($r.Original) { "Original title: $($r.Original)" } else { '' }); Note = $r.Overview } }
        $i = Show-PickList -Title 'Look up on TMDb' -Intro "Which one is it? ($(Get-Plural $list.Count 'match' 'matches') on The Movie Database)" -Items $items
        if ($i -lt 0) { Set-Status 'Nothing changed.'; return }
        $pick = $list[$i]
        if ($script:TmdbTv) { $script:UI.TxtShow.Text = $pick.Title }
        else { $script:UI.TxtFilmName.Text = $pick.Title; $script:UI.TxtYear.Text = $pick.Year }
        Set-Status "Using $($items[$i].Main) from TMDb." 'Good'
    }
}

# ---------------------------------------------------------------------------
#  Music CDs: the CD's tracks, MusicBrainz, then ripping to MP3
# ---------------------------------------------------------------------------
function Read-MusicCd([string]$Letter, [DiscRip.Toc]$Toc) {
    $ui = $script:UI
    if ($script:CdJob -and -not $script:CdJob.Finished) { Set-Status 'A CD is being ripped.' 'Warn'; return }
    $script:Toc = $Toc; $script:CdLetter = $Letter
    $script:Releases = @(); $script:Release = $null
    $rows = New-Object 'Collections.ObjectModel.ObservableCollection[DiscRip.TrackRow]'
    for ($t = $Toc.First; $t -le $Toc.Last; $t++) {
        $r = New-Object DiscRip.TrackRow
        $r.Number = $t; $r.Seconds = $Toc.Seconds($t); $r.Title = 'Track {0:00}' -f $t
        $rows.Add($r)
    }
    $script:Tracks = $rows
    $ui.GridTracks.ItemsSource = $rows
    $ui.PanelNoCd.Visibility = 'Collapsed'
    foreach ($r in $rows) { $r.Add_PropertyChanged({ param($s, $e) if ($e.PropertyName -ne 'Status') { Update-MusicPreview } }) }
    $ui.TxtAlbumArtist.Text = ''; $ui.TxtAlbum.Text = ''; $ui.TxtCdYear.Text = ''; $ui.TxtGenre.Text = ''
    $ui.ImgCover.Source = $null; $script:CoverPath = ''
    $ui.BtnVersions.Visibility = 'Collapsed'; $ui.TxtMbAdd.Visibility = 'Collapsed'
    $total = 0; for ($t = $Toc.First; $t -le $Toc.Last; $t++) { $total += $Toc.Seconds($t) }
    $ui.TxtTracksInfo.Text = '{0} {1} {2}:{3:00}' -f (Get-Plural $Toc.Tracks 'track' 'tracks'), $script:Dot, [int][Math]::Floor($total / 60), [int]($total % 60)
    $ui.TxtMbInfo.Text = "Disc ID $($Toc.DiscId())`n`nLooking it up on MusicBrainz..."
    Set-Status 'Asking MusicBrainz which CD this is...'
    Update-MusicPreview
    if ($env:DR_OFFLINE -eq '1') { return }
    $script:LookingUp = $true; $script:WebShared.Note = ''
    $work = {
        param($toc, $query, $email)
        $t = [DiscRip.Toc]::FromString($toc)
        $out = @{ Releases = @(); Source = ''; MbError = ''; GnuError = ''; GnuTried = $false }
        try { $out.Releases = @(Find-CdOnMusicBrainz $t | Where-Object { $_ }); if ($out.Releases.Count) { $out.Source = 'MusicBrainz' } }
        catch { $out.MbError = $_.Exception.Message }
        if (-not $out.Releases.Count -and $email) {
            $out.GnuTried = $true
            try { $out.Releases = @(Find-CdOnGnudb -Query $query -Email $email -First $t.First -Tracks $t.Tracks | Where-Object { $_ }); if ($out.Releases.Count) { $out.Source = 'GnuDB' } }
            catch { $out.GnuError = $_.Exception.Message }
        }
        , $out
    }
    Start-Work -Work $work -Arguments @($Toc.TocString(), $Toc.CddbQuery(), [string]$script:Settings.GnudbEmail) -Done {
        param($res, $err)
        $script:LookingUp = $false
        if ($null -eq $script:Toc) { return }
        if ($err -or -not $res) { $res = @{ Releases = @(); MbError = "$err"; GnuError = ''; GnuTried = $false } }
        if (@($res.Releases).Count) { Show-Releases @($res.Releases) } else { Show-NotFound $res }
    }
}

function Show-NotFound($Result) {
    <# Neither MusicBrainz nor GnuDB had it (or couldn't be asked): say why, and how to go on. #>
    $ui = $script:UI
    $lines = New-Object Collections.Generic.List[string]
    if ($Result.MbError) { $lines.Add("MusicBrainz couldn't be reached ($($Result.MbError)).") }
    else { $lines.Add("MusicBrainz doesn't know this CD.") }
    if ($Result.GnuError) { $lines.Add("GnuDB couldn't be asked ($($Result.GnuError)).") }
    elseif ($Result.GnuTried) { $lines.Add("GnuDB doesn't know it either.") }
    $lines.Add($(if ($Result.MbError) { 'Type the details in yourself, or press Read disc to try again in a minute.' } else { 'Type the artist, album and track names in yourself, then Rip CD.' }))
    if (-not $Result.GnuTried -and -not $script:Settings.GnudbEmail) { $lines.Add('(Tip: put your email in Settings to ask GnuDB too.)') }
    $ui.TxtMbInfo.Text = "Disc ID $($script:Toc.DiscId())`n`n" + ($lines -join "`n")
    if (-not $Result.MbError) {
        $ui.TxtMbAdd.Visibility = 'Visible'
        $ui.LnkMbAdd.NavigateUri = [Uri](Get-MbAddUrl $script:Toc)
        Set-Status 'Not found: type the details in.' 'Warn'
    } else { $ui.TxtMbAdd.Visibility = 'Collapsed'; Set-Status "MusicBrainz couldn't be reached: $($Result.MbError)" 'Warn' }
}

function Show-LookupNote {
    <# While a busy server's being asked again, say so (called by the timer). #>
    $note = [string]$script:WebShared.Note
    if ($note -eq $script:LookupNoteShown) { return }
    $script:LookupNoteShown = $note
    if (-not $note -or -not $script:LookingUp -or -not $script:Toc) { return }
    $script:UI.TxtMbInfo.Text = "Disc ID $($script:Toc.DiscId())`n`n$note"
    Set-Status $note 'Warn'
}

function Show-Releases([object[]]$Releases) {
    $ui = $script:UI
    $script:Releases = @($Releases | Sort-Object @{ e = { -not $_.Exact } }, @{ e = { if ($_.Date) { $_.Date } else { '9999' } } })
    if (-not $script:Releases.Count) { Show-NotFound @{ MbError = ''; GnuError = ''; GnuTried = $false }; return }
    $pick = 0
    if ($script:Releases.Count -gt 1) {
        $ui.BtnVersions.Visibility = 'Visible'
        $pick = Show-Versions
        if ($pick -lt 0) { $pick = 0 }
    }
    Use-Release $script:Releases[$pick]
}

function Show-Versions {
    $items = foreach ($r in $script:Releases) {
        $sub = @($r.Year, $r.Country, $r.Label, $(if ($r.Barcode) { "barcode $($r.Barcode)" }), $r.Format) | Where-Object { $_ }
        $note = (@($(if ($r.DiscCount -gt 1) { "Disc $($r.DiscNo) of $($r.DiscCount)" }), $r.Disambiguation, $(if (-not $r.Exact) { 'Same track layout (not this exact pressing)' })) | Where-Object { $_ }) -join "  $script:Dot  "
        @{ Main = "$($r.Artist) - $($r.Title)"; Sub = ($sub -join "  $script:Dot  "); Note = $note }
    }
    return (Show-PickList -Title 'Which version is yours?' -Intro "$($script:Releases[0].Source) knows $(Get-Plural $script:Releases.Count 'version' 'versions') of this CD. The track names are usually the same; the year, label and cover can differ. Which one do you have?" -Items $items)
}

function Use-Release($Release) {
    $ui = $script:UI
    $script:Release = $Release
    $ui.TxtAlbumArtist.Text = $Release.Artist; $ui.TxtAlbum.Text = $Release.Title; $ui.TxtCdYear.Text = $Release.Year
    foreach ($t in $Release.Tracks) {
        $row = $script:Tracks | Where-Object { $_.Number -eq $t.Number } | Select-Object -First 1
        if ($row) { $row.Title = $t.Title; $row.Artist = $t.Artist }
    }
    $about = (@($Release.Year, $Release.Country, $Release.Label) | Where-Object { $_ }) -join ', '
    $discOf = if ($Release.DiscCount -gt 1) { "  $script:Dot  disc $($Release.DiscNo) of $($Release.DiscCount)" } else { '' }
    $from = if ($Release.Source) { $Release.Source } else { 'MusicBrainz' }
    $ui.TxtMbInfo.Text = "Found on ${from}: $about$discOf`nDisc ID $($script:Toc.DiscId())"
    if ($from -eq 'GnuDB') { $ui.TxtMbInfo.Text += "`n(GnuDB has no covers or labels: check the names, they're typed in by its users.)" }
    if ($Release.Genre) { $ui.TxtGenre.Text = $Release.Genre }
    $ui.ImgCover.Source = $null; $script:CoverPath = ''
    Set-Status "This is $($Release.Artist) - $($Release.Title). Check the names, then Rip CD." 'Good'
    Update-MusicPreview
    if ($env:DR_OFFLINE -eq '1' -or -not $Release.Id) { return }   # (GnuDB has no covers)
    $cover = Join-Path (Get-WorkFolder) "cover-$($Release.Id).jpg"
    if (Test-Path -LiteralPath $cover) { $script:CoverPath = $cover; $ui.ImgCover.Source = Get-FileImage $cover 600; return }
    $dir = Split-Path -Parent $cover
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Start-Work -Work { param($id, $path) Save-CoverArt -ReleaseId $id -Path $path; $path } -Arguments @($Release.Id, $cover) -Done {
        param($res, $err)
        $p = [string]$res
        if (-not $err -and $p -and (Test-Path -LiteralPath $p) -and $script:Release -and $p -like "*$($script:Release.Id)*") {
            $script:CoverPath = $p; $script:UI.ImgCover.Source = Get-FileImage $p 600
        }
    }
}

function Get-MusicValues($Row) {
    $ui = $script:UI
    $v = New-Object 'Collections.Generic.Dictionary[string,string]'
    $aa = $ui.TxtAlbumArtist.Text.Trim(); if (-not $aa) { $aa = 'Unknown Artist' }
    $al = $ui.TxtAlbum.Text.Trim(); if (-not $al) { $al = 'Unknown Album' }
    $v['AlbumArtist'] = $aa; $v['Album'] = $al; $v['Year'] = $ui.TxtCdYear.Text.Trim(); $v['Genre'] = $ui.TxtGenre.Text.Trim()
    $v['Artist'] = $(if ($Row -and $Row.Artist.Trim()) { $Row.Artist.Trim() } else { $aa })
    $v['Title'] = $(if ($Row -and $Row.Title.Trim()) { $Row.Title.Trim() } elseif ($Row) { 'Track {0:00}' -f $Row.Number } else { 'Title' })
    $v['Track'] = $(if ($Row) { $Row.Number.ToString('00') } else { '01' })
    $v['Disc'] = $(if ($script:Release -and $script:Release.DiscNo) { [string]$script:Release.DiscNo } else { '1' })
    return $v
}

function Update-MusicPreview {
    $ui = $script:UI
    if (-not $ui) { return }
    $rows = @($script:Tracks | Where-Object { $_ -and $_.Picked })
    if (-not $script:Tracks) { $ui.TxtMusicSaveAs.Text = ''; $ui.TxtMusicSetLink.Visibility = 'Collapsed'; Update-MusicButtons; return }
    $ui.TxtMusicSetLink.Visibility = $(if ($script:Settings.MusicFolder) { 'Collapsed' } else { 'Visible' })
    if (-not $script:Settings.MusicFolder) { $ui.TxtMusicSaveAs.Text = 'Pick your Music folder in Settings first.' }
    elseif (-not $rows.Count) { $ui.TxtMusicSaveAs.Text = 'Tick the tracks to rip.' }
    else {
        $p = [DiscRip.Names]::Music($script:Settings.MusicFolder, $script:Settings.MusicPattern, (Get-MusicValues $rows[0]))
        $ui.TxtMusicSaveAs.Text = "$(Get-Plural $rows.Count 'track' 'tracks') to MP3 ($(if ($script:Settings.Mp3Quality -eq 'V0') { 'V0' } else { '320 kbps' })), such as`n$p"
    }
    Update-MusicButtons
}

function Update-MusicButtons {
    $ui = $script:UI
    $busy = $script:CdJob -and -not $script:CdJob.Finished
    $ready = $script:Tracks -and @($script:Tracks | Where-Object { $_.Picked }).Count -and $script:Settings.MusicFolder -and $script:Tools.Ffmpeg
    $ui.BtnRipCd.IsEnabled = [bool]$ready -and -not $busy
    $ui.BtnStopCd.IsEnabled = [bool]$busy
}

function Start-CdRip {
    $ui = $script:UI
    if (-not $script:Toc) { return }
    $rows = @($script:Tracks | Where-Object { $_.Picked })
    if (-not $rows.Count) { return }
    $root = $script:Settings.MusicFolder
    $job = New-Object DiscRip.CdRipJob
    $job.Letter = $script:CdLetter; $job.Toc = $script:Toc; $job.Ffmpeg = $script:Tools.Ffmpeg; $job.Quality = $script:Settings.Mp3Quality
    $job.WorkDir = Join-Path (Get-WorkFolder) ('cd-' + ($script:Toc.DiscId() -replace '[^A-Za-z0-9]', '_'))
    $first = Get-MusicValues $rows[0]
    $job.AlbumArtist = $first['AlbumArtist']; $job.Album = $first['Album']; $job.Year = $first['Year']; $job.Genre = $first['Genre']
    $job.Cover = [string]$script:CoverPath; $job.TotalTracks = $script:Toc.Tracks
    if ($script:Release) { $job.MbAlbumId = $script:Release.Id; if ($script:Release.DiscCount -gt 1) { $job.DiscText = "$($script:Release.DiscNo)/$($script:Release.DiscCount)" } }
    $there = 0
    foreach ($r in $rows) {
        $t = New-Object DiscRip.CdTrackJob
        $v = Get-MusicValues $r
        $t.Number = $r.Number; $t.Title = $v['Title']; $t.Artist = $v['Artist']
        $t.OutPath = [DiscRip.Names]::Music($root, $script:Settings.MusicPattern, $v)
        if (Test-Path -LiteralPath $t.OutPath) { $there++ }
        $job.Tracks.Add($t)
        $r.Status = 'Waiting'
    }
    if ($there -and -not (Show-AppMessage "$(Get-Plural $there 'of these MP3s is' 'of these MP3s are') already in your Music folder. Nothing is written over: new copies get "" (2)"" on the end. Rip anyway?" -YesText 'Rip anyway' -NoText 'Cancel')) { foreach ($r in $rows) { $r.Status = '' }; return }
    $script:CdJob = $job
    $script:CdRows = $rows
    $script:Watcher.Skip = $job.Letter
    $job.Start()
    $ui.BarCd.Visibility = 'Visible'; $ui.BarCd.Value = 0
    Update-MusicButtons
    Set-Status "Ripping $(Get-Plural $rows.Count 'track' 'tracks') from $($job.Album)..."
    Write-AppLog "CD rip: $($job.AlbumArtist) - $($job.Album), $($rows.Count) tracks, $($job.Quality)"
}

function Watch-CdRip {
    $job = $script:CdJob
    if (-not $job) { return }
    $ui = $script:UI
    foreach ($t in $job.Tracks) {
        $row = $script:CdRows | Where-Object { $_.Number -eq $t.Number } | Select-Object -First 1
        if (-not $row) { continue }
        $st = if ($t.Status -eq 'Reading' -and $job.Current -eq $t.Number) { 'Reading {0:0}%' -f $job.TrackPercent } else { $t.Status }
        if ($row.Status -ne $st) { $row.Status = $st }
    }
    $ui.BarCd.Value = $job.Percent
    if (-not $job.Finished) {
        if ($job.Current) { Set-Status ('Reading track {0} ({1:0}%), {2:0}% of the CD done' -f $job.Current, $job.TrackPercent, $job.Percent) }
        return
    }
    $script:CdJob = $null
    $script:Watcher.Skip = ''
    $ui.BarCd.Visibility = 'Collapsed'
    $done = @($job.Tracks | Where-Object { $_.Done })
    $bad = ($job.Tracks | Measure-Object BadSectors -Sum).Sum
    # The cover beside the MP3s.
    if ($done.Count -and $job.Cover -and (Test-Path -LiteralPath $job.Cover) -and $script:Settings.CoverFile -ne 'none') {
        $names = switch ($script:Settings.CoverFile) { 'both' { 'cover.jpg', 'folder.jpg' } 'folder.jpg' { 'folder.jpg' } default { 'cover.jpg' } }
        foreach ($dir in @($done | ForEach-Object { Split-Path -Parent $_.Final } | Select-Object -Unique)) {
            foreach ($n in $names) { $p = Join-Path $dir $n; if (-not (Test-Path -LiteralPath $p)) { Copy-Item -LiteralPath $job.Cover -Destination $p } }
        }
    }
    $msg = "Ripped $(Get-Plural $done.Count 'track' 'tracks') of $($job.Tracks.Count)"
    if ($done.Count) { $msg += " to $(Split-Path -Parent $done[0].Final)" }
    if ($bad) { $msg += ". $bad unreadable bits (scratches?) were made silent" }
    if ($job.Error -and $job.Error -ne 'Stopped.') { $msg += ". $($job.Error)" }
    if ($job.Cancel) { $msg = "Stopped. $msg" }
    $tone = if ($done.Count -eq $job.Tracks.Count -and -not $bad) { 'Good' } else { 'Warn' }
    if ($done.Count -eq $job.Tracks.Count -and $ui.ChkCdCatalogue.IsChecked) {
        $rel = if ($script:Release) { $script:Release } else { [pscustomobject]@{ Id = ''; Barcode = ''; Country = ''; Label = ''; DiscCount = 1 } }
        $rel = [pscustomobject]@{ Id = $rel.Id; Barcode = $rel.Barcode; Country = $rel.Country; Label = $rel.Label; DiscCount = $rel.DiscCount
                                  Artist = $job.AlbumArtist; Title = $job.Album; Year = $job.Year; Tracks = @($script:Tracks | ForEach-Object { [pscustomobject]@{ Title = $_.Title } }) }
        try { $msg += ". " + (Add-ToCdCatalogue -Release $rel -Cover $job.Cover) } catch { $msg += ". Not added to CD Catalogue: $($_.Exception.Message)"; $tone = 'Warn' }
    }
    Set-Status $msg $tone
    Write-AppLog "CD rip done: $msg"
    if ($done.Count -eq $job.Tracks.Count -and -not $job.Cancel -and $script:Settings.EjectAfterCd) { try { [DiscRip.CdDrive]::Eject($job.Letter) } catch { Write-AppLog "Eject: $($_.Exception.Message)" } }
    Update-MusicButtons
}
#endregion SCREEN

# ---------------------------------------------------------------------------
#  Start
# ---------------------------------------------------------------------------
try {
    $window = New-XamlWindow $mainXaml
    $script:Window = $window
    $window.Title = "$script:AppName v$script:AppVersion"   # name and version, so the title bar always shows which build is running
    $ui = @{}
    foreach ($n in 'CmbDrive', 'BtnRead', 'BtnEject', 'ImgLogo', 'BtnSettings', 'BtnHelp', 'BtnAbout', 'PanelBusy', 'BarBusy', 'BtnCancelRead', 'TxtStatus', 'TxtDisc', 'TabFilms', 'TabMusic', 'TxtTabFilms',
                   'PanelFilms', 'TxtTitlesInfo', 'BarFilmsMissing', 'BtnFilmsTools', 'TxtFilmsMissing', 'GridTitles', 'PanelNoTitles', 'ImgBig', 'TxtNoTitles', 'TxtSaveAs', 'BtnAddQueue',
                   'RbFilm', 'RbTv', 'PanelFilm', 'TxtFilmName', 'TxtYear', 'BtnTmdbFilm', 'PanelTv', 'TxtShow', 'TxtSeason', 'TxtEpisode', 'BtnTmdbTv', 'CmbPreset',
                   'BtnPause', 'BtnUp', 'BtnDown', 'BtnRemove', 'BtnOpenFolder', 'BtnClearDone', 'TxtQueueInfo', 'LstQueue', 'TxtQueueEmpty',
                   'PanelMusic', 'ImgCover', 'TxtAlbumArtist', 'TxtAlbum', 'TxtCdYear', 'TxtGenre', 'TxtMbInfo', 'TxtMbAdd', 'LnkMbAdd', 'TxtMusicSetLink', 'LnkMusicSet', 'TxtFilmsSetLink', 'LnkFilmsSet', 'BtnVersions', 'BtnAllTracks', 'BtnNoTracks', 'TxtTracksInfo',
                   'BarMusicMissing', 'BtnMusicTools', 'TxtMusicMissing', 'ChkCdCatalogue', 'BtnStopCd', 'BtnRipCd', 'BarCd', 'TxtMusicSaveAs', 'GridTracks', 'PanelNoCd', 'TxtNoCd') {
        $ui[$n] = $window.FindName($n)
        if (-not $ui[$n]) { throw "The window has no $n." }
    }
    $script:UI = $ui
    $ui.ImgLogo.Source = Get-AssetImage 'Disc-Ripper.png'
    $ui.ImgBig.Source = $ui.ImgLogo.Source
    $ui.TxtNoTitles.Text = "Put a DVD or Blu-ray in.`nDisc Ripper reads it with MakeMKV and lists what's on it."
    $ui.TxtNoCd.Text = "Put a music CD in.`nDisc Ripper looks it up on MusicBrainz and lists its tracks."
    foreach ($p in $script:Presets) { [void]$ui.CmbPreset.Items.Add($p) }
    $ui.CmbPreset.SelectedItem = $(if ($script:Settings.BluRayPreset) { $script:Settings.BluRayPreset } else { $script:NoShrink })
    $ui.ChkCdCatalogue.IsChecked = [bool]$script:Settings.AlsoCdCatalogue
    $ui.ChkCdCatalogue.Visibility = $(if (Test-Path -LiteralPath (Join-Path $env:APPDATA 'CD Catalogue')) { 'Visible' } else { 'Collapsed' })
    Register-ClearButtons $window
    $script:Runner = New-Object DiscRip.Runner
    $script:Watcher = New-Object DiscRip.DriveWatcher
    $script:SeenKeys = @{}
    $script:ToDelete = New-Object Collections.ArrayList
    $script:StartRead = $true
    $script:Tracks = $null
    $ui.LstQueue.ItemsSource = $script:Runner.Items
    Update-Tools

    # Where the window was last (kept on screen).
    if ($script:Settings.Window -match '^(-?\d+),(-?\d+),(\d+),(\d+),([01])$') {
        $l = [double]$Matches[1]; $t = [double]$Matches[2]; $wd = [double]$Matches[3]; $ht = [double]$Matches[4]
        $vl = [Windows.SystemParameters]::VirtualScreenLeft; $vt = [Windows.SystemParameters]::VirtualScreenTop
        $vw = [Windows.SystemParameters]::VirtualScreenWidth; $vh = [Windows.SystemParameters]::VirtualScreenHeight
        if ($wd -ge $window.MinWidth -and $ht -ge $window.MinHeight -and $l + 100 -lt $vl + $vw -and $t + 50 -lt $vt + $vh -and $l + $wd -gt $vl + 100 -and $t -ge $vt - 10) {
            $window.WindowStartupLocation = 'Manual'
            $window.Left = $l; $window.Top = $t; $window.Width = [Math]::Min($wd, $vw); $window.Height = [Math]::Min($ht, $vh)
            if ($Matches[5] -eq '1') { $window.WindowState = 'Maximized' }
        }
    }

    # Top bar and tabs.
    $ui.BtnRead.Add_Click({ Invoke-Safely { Read-Disc } })
    $ui.BtnEject.Add_Click({ Invoke-Safely { Invoke-Eject } })
    $ui.CmbDrive.Add_SelectionChanged({ $d = Get-Drive; if ($d) { $script:Settings.Drive = $d } })
    $ui.TabFilms.Add_Checked({ Invoke-Safely { Select-Tab 'films' } })
    $ui.TabMusic.Add_Checked({ Invoke-Safely { Select-Tab 'music' } })
    $ui.BtnCancelRead.Add_Click({ if ($script:InfoJob) { $script:InfoJob.Cancel = $true; Set-Status 'Stopping MakeMKV...' } })
    $ui.BtnSettings.Add_Click({ Invoke-Safely { Show-Settings } })
    $ui.LnkMusicSet.Add_Click({ Invoke-Safely { Show-Settings -Focus 'TxtMusic' } })
    $ui.LnkFilmsSet.Add_Click({ Invoke-Safely { Show-Settings -Focus $(if ($script:UI.RbTv.IsChecked) { 'TxtTv' } else { 'TxtFilms' }) } })
    $ui.BtnFilmsTools.Add_Click({ Invoke-Safely { Show-Settings } })
    $ui.BtnMusicTools.Add_Click({ Invoke-Safely { Show-Settings } })
    $ui.BtnHelp.Add_Click({ Show-Help })
    $ui.BtnAbout.Add_Click({ Show-About -Owner $window })

    # Films.
    $ui.RbFilm.Add_Checked({ $ui.PanelFilm.Visibility = 'Visible'; $ui.PanelTv.Visibility = 'Collapsed'; Update-FilmPreview })
    $ui.RbTv.Add_Checked({
            $ui.PanelFilm.Visibility = 'Collapsed'; $ui.PanelTv.Visibility = 'Visible'
            if (-not $ui.TxtShow.Text) { $ui.TxtShow.Text = $ui.TxtFilmName.Text }
            if (-not $ui.TxtSeason.Text) { $ui.TxtSeason.Text = '1' }
            if (-not $ui.TxtEpisode.Text) { $ui.TxtEpisode.Text = '1' }
            Update-FilmPreview
        })
    foreach ($b in $ui.TxtFilmName, $ui.TxtYear, $ui.TxtShow, $ui.TxtSeason, $ui.TxtEpisode) { $b.Add_TextChanged({ Invoke-Safely { Update-FilmPreview } }) }
    $ui.CmbPreset.Add_SelectionChanged({ Invoke-Safely { Update-FilmPreview } })
    $ui.BtnTmdbFilm.Add_Click({ Invoke-Safely { Find-FilmOnTmdb } })
    $ui.BtnTmdbTv.Add_Click({ Invoke-Safely { Find-FilmOnTmdb } })
    $ui.BtnAddQueue.Add_Click({ Invoke-Safely { Add-ToQueue } })
    $ui.LstQueue.Add_SelectionChanged({ Update-QueueButtons })
    $ui.BtnPause.Add_Click({ $it = $ui.LstQueue.SelectedItem; if ($it) { $it.Paused = -not $it.Paused; Save-Queue; Update-QueueButtons; Set-Status $(if ($it.Paused) { "$($it.Name) is paused$(if ($it.IsActive) { ' after this step' })." } else { "$($it.Name) goes on." }) } })
    $ui.BtnUp.Add_Click({ $it = $ui.LstQueue.SelectedItem; if ($it) { $script:Runner.Move($it, -1); $ui.LstQueue.SelectedItem = $it; Save-Queue; Update-QueueButtons } })
    $ui.BtnDown.Add_Click({ $it = $ui.LstQueue.SelectedItem; if ($it) { $script:Runner.Move($it, 1); $ui.LstQueue.SelectedItem = $it; Save-Queue; Update-QueueButtons } })
    $ui.BtnRemove.Add_Click({ Invoke-Safely { Remove-QueueItem } })
    $ui.BtnOpenFolder.Add_Click({ Invoke-Safely { Open-QueueFolder } })
    $ui.LstQueue.Add_MouseDoubleClick({ Invoke-Safely { Open-QueueFolder } })
    $ui.BtnClearDone.Add_Click({ foreach ($it in @($script:Runner.Items | Where-Object { $_.State -in 'Done', 'Failed' })) { [void]$script:Runner.Items.Remove($it) }; Save-Queue; Update-QueueView })

    # Music CDs.
    foreach ($b in $ui.TxtAlbumArtist, $ui.TxtAlbum, $ui.TxtCdYear, $ui.TxtGenre) { $b.Add_TextChanged({ Invoke-Safely { Update-MusicPreview } }) }
    $ui.BtnVersions.Add_Click({ Invoke-Safely { $i = Show-Versions; if ($i -ge 0) { Use-Release $script:Releases[$i] } } })
    $ui.LnkMbAdd.Add_RequestNavigate({ param($s, $e) Start-Process $e.Uri.AbsoluteUri; $e.Handled = $true })
    $ui.BtnAllTracks.Add_Click({ foreach ($r in @($script:Tracks)) { if ($r) { $r.Picked = $true } } })
    $ui.BtnNoTracks.Add_Click({ foreach ($r in @($script:Tracks)) { if ($r) { $r.Picked = $false } } })
    $ui.BtnRipCd.Add_Click({ Invoke-Safely { Start-CdRip } })
    $ui.BtnStopCd.Add_Click({ if ($script:CdJob) { $script:CdJob.Cancel = $true; Set-Status 'Stopping after this bit of the CD...' } })
    $ui.ChkCdCatalogue.Add_Click({ $script:Settings.AlsoCdCatalogue = [bool]$ui.ChkCdCatalogue.IsChecked; Save-AppSetting })
    $ui.GridTracks.Add_PreviewKeyDown({ param($s, $e) if ($e.Key -eq 'Escape' -and $e.OriginalSource -is [Windows.Controls.TextBox] -and $e.OriginalSource.Text) { $e.OriginalSource.Clear(); $e.Handled = $true } })

    $window.Add_PreviewKeyDown({
            param($s, $e)
            if (-not $window.Content.IsEnabled) { return }   # (the first-start dialog is open)
            if ($e.Key -eq 'F1') { $e.Handled = $true; Show-Help }
            elseif ($e.Key -eq 'F5') { $e.Handled = $true; Invoke-Safely { Read-Disc } }
        })

    # Background work is looked at a few times a second.
    $script:Timer = New-Object Windows.Threading.DispatcherTimer
    $script:Timer.Interval = [TimeSpan]::FromMilliseconds(300)
    $script:Ticks = 0
    $script:Timer.Add_Tick({
            Invoke-Safely {
                $script:Ticks++
                Watch-Work; Show-LookupNote; Watch-FilmScan; Watch-CdRip; Watch-Queue
                if ($script:Ticks % 3 -eq 0) { Watch-Drives }
                foreach ($d in @($script:ToDelete | Where-Object { $_.At -lt (Get-Date) })) {
                    $script:ToDelete.Remove($d)
                    Remove-Item -LiteralPath $d.Path -Recurse -Force -ErrorAction SilentlyContinue
                }
                if ($script:Installing -and $script:Installing.Process.HasExited) {
                    $tool = $script:Installing.Tool; $name = $script:ToolNames[$tool]; $script:Installing = $null
                    Update-Tools
                    if ($script:SettingsWindowTools) { & $script:SettingsWindowTools }
                    Set-Status "winget has finished. $name is $(if ($script:Tools[$tool]) { 'ready' } else { 'still not found: Settings can point at it' })."
                }
            }
        })

    $window.Add_ContentRendered({
            Invoke-Safely {
                Update-Drives
                Import-Queue
                Update-QueueView
                Select-Tab $(if ($script:Settings.LastTab -eq 'music') { 'music' } else { 'films' })
                if (-not $script:Settings.SetupDone -and -not $env:DR_SELFTEST) { [void](Show-Setup); if (-not $window.IsVisible) { return }; Update-FilmPreview; Update-MusicPreview }
                $waiting = @($script:Runner.Items | Where-Object { $_.State -notin 'Done', 'Failed' }).Count
                if ($waiting) { Set-Status "$(Get-Plural $waiting 'title is' 'titles are') on the queue from last time." }
                elseif (-not @([DiscRip.DriveWatcher]::Letters()).Count) { Set-Status 'No DVD, Blu-ray or CD drive was found on this PC.' 'Warn' }
                else { Set-Status 'Put a disc in to begin.' }
                if (-not $env:DR_SELFTEST) { $script:Watcher.Start() }
                $script:Timer.Start()
            }
        })
    $window.Add_Closing({
            param($s, $e)
            if ($script:WorkClosed) { return }   # (Windows is shutting down: already stopped and saved)
            if (($script:Runner.Ripping -or $script:Runner.Shrinking -or ($script:CdJob -and -not $script:CdJob.Finished)) -and -not $env:DR_SELFTEST -and -not $script:CloseRequest.Ending) {
                $script:AskingToClose = $true
                try { $go = Show-AppMessage 'Something is being ripped or shrunk. Close anyway? It stops now, and starts that step again next time.' -YesText 'Close' -NoText 'Keep going' }
                finally { $script:AskingToClose = $false }
                if (-not $go) { $e.Cancel = $true; return }
            }
            Close-AppWork
        })
    Register-CloseRequest $window
    function Close-AppWork {
        <# Closing for good: stops the work (a rip or shrink starts that step again next time), remembers
           the window and saves. Also run when Windows shuts down, with no question. #>
        $script:WorkClosed = $true
        $script:Runner.Stop()
        if ($script:CdJob) { $script:CdJob.Cancel = $true }
        if ($script:InfoJob) { $script:InfoJob.Cancel = $true }
        $script:Watcher.Stop = $true
        $b = $window.RestoreBounds
        if ($b.Width -gt 0 -and $b.Height -gt 0 -and -not [double]::IsInfinity($b.Width)) {
            $script:Settings.Window = '{0},{1},{2},{3},{4}' -f [int]$b.Left, [int]$b.Top, [int]$b.Width, [int]$b.Height, $(if ($window.WindowState -eq 'Maximized') { 1 } else { 0 })
        }
        Save-AppSetting
        Save-Queue
        $script:Timer.Stop()
    }
    if ($env:DR_SELFTEST -and (Test-Path -LiteralPath $env:DR_SELFTEST)) { . $env:DR_SELFTEST }   # tests only (tools\Test-Start.ps1, not in the release)
    Write-AppLog "Started v$script:AppVersion from $script:ProgramDir"
    [void]$window.ShowDialog()
} catch {
    $inner = $_.Exception.InnerException
    $where = if ($inner -and $inner.ErrorRecord) { $inner.ErrorRecord.InvocationInfo.PositionMessage + ' ' + $inner.ErrorRecord.ScriptStackTrace } else { $_.InvocationInfo.PositionMessage }
    Write-AppLog "Error: $($_.Exception.Message) $where"
    [void](Show-AppMessage "$script:AppName couldn't start:`n`n$($_.Exception.Message)`n`nDetails are in $script:LogPath" -Owner $null)
    exit 1
}
