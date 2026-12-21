<#
.SYNOPSIS
    Tests Disc Ripper's engine without a disc or a window (not in the release).

.DESCRIPTION
    Loads src\Disc-Ripper.ps1 as a library (DR_LIBRARY_ONLY=1: the engine and helpers, no window) and checks:
      - disc type from made-up BDMV / VIDEO_TS folders and track counts,
      - reading MakeMKV's robot output (samples\makemkv-info.txt, made up in its real format), the main
        feature, the drive number, and a run-out key (samples\makemkv-expired.txt),
      - MakeMKV and HandBrake progress lines,
      - file names: characters Windows won't take, reserved names, Film/TV/extra paths, the music naming
        pattern, names from disc labels and " (2)" instead of writing over a file,
      - the MusicBrainz Disc ID of the table of contents in MusicBrainz' own documentation, and from the raw
        CDROM_TOC bytes Windows gives back (an enhanced CD's data track left out),
      - reading a MusicBrainz answer (samples\mb-discid.json) and a TMDb answer (samples\tmdb-movie.json),
      - settings saved and read back, and the TMDb key encrypted and decrypted,
      - Also add to CD Catalogue on a made-up CD Catalogue folder (the real one is never touched),
      - ffmpeg making a tagged MP3 with its cover from a made-up WAV (when ffmpeg is on this PC),
      - the whole films queue (rip, shrink, move, " (2)", waiting for the disc, a run-out key) with the
        stand-in programs in tools\fakes\ (made-up MakeMKV and HandBrakeCLI .cmd files).
    Everything is made in a temporary folder and deleted afterwards. -Online also asks MusicBrainz about the
    documentation's Disc ID (one real request, with the app's own User-Agent).

.EXAMPLE
    powershell -NoProfile -STA -ExecutionPolicy Bypass -File .\tools\Test-Engine.ps1

.NOTES
    Copyright (c) 2026 Jason Rhodes - MIT licence (see LICENSE)
#>
[CmdletBinding()]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'A console test: coloured pass and fail lines')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '', Justification = 'A stand-in Invoke-WebRequest, so the busy-server tests need no internet')]
param([switch]$Online, [switch]$Keep)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = Split-Path -Parent $here
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('DiscRipperTest-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmp | Out-Null

$env:DR_LIBRARY_ONLY = '1'
$env:DR_DATA_DIR = Join-Path $tmp 'Data'
. (Join-Path $root 'src\Disc-Ripper.ps1')
$script:Settings = Get-AppSetting

$script:Fails = 0; $script:Passes = 0
function Get-ListCount([string]$Path) { $p = [IO.File]::ReadAllText($Path) | ConvertFrom-Json; return @($p).Count }
function Test-That([string]$What, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { $script:Passes++; Write-Host "  PASS  $What" -ForegroundColor Green }
    else { $script:Fails++; Write-Host "  FAIL  $What $(if ($Detail) { "($Detail)" })" -ForegroundColor Red }
}

try {
    Write-Host 'Disc type' -ForegroundColor Cyan
    foreach ($d in 'bd\BDMV\STREAM', 'dvd\VIDEO_TS', 'data\Photos', 'empty') { New-Item -ItemType Directory -Path (Join-Path $tmp "discs\$d") -Force | Out-Null }
    Test-That 'BDMV folder = Blu-ray' ([DiscRip.DiscType]::Detect("$tmp\discs\bd", 0) -eq 'bluray')
    Test-That 'VIDEO_TS folder = DVD' ([DiscRip.DiscType]::Detect("$tmp\discs\dvd", 0) -eq 'dvd')
    Test-That 'Files only = data disc' ([DiscRip.DiscType]::Detect("$tmp\discs\data", 0) -eq 'data')
    Test-That 'No file system, 12 audio tracks = music CD' ([DiscRip.DiscType]::Detect("$tmp\discs\empty", 12) -eq 'audio')
    Test-That 'BDMV wins over audio tracks' ([DiscRip.DiscType]::Detect("$tmp\discs\bd", 3) -eq 'bluray')
    Test-That 'Missing drive = data, no error' ([DiscRip.DiscType]::Detect('Q:\no\such\drive', 0) -eq 'data')

    Write-Host 'MakeMKV output' -ForegroundColor Cyan
    $txt = [IO.File]::ReadAllText((Join-Path $here 'samples\makemkv-info.txt'))
    $info = [DiscRip.DiscInfo]::Parse($txt)
    Test-That 'Four titles' ($info.Titles.Count -eq 4) "$($info.Titles.Count)"
    Test-That 'Disc name and label' ($info.Name -eq 'Harbour Lights' -and $info.Volume -eq 'HARBOUR_LIGHTS_BLURAY' -and $info.Kind -eq 'Blu-ray disc') "$($info.Name) / $($info.Volume) / $($info.Kind)"
    $t0 = $info.Titles[0]
    Test-That 'Title 0: length, seconds, size, bytes, chapters' ($t0.Length -eq '1:52:07' -and $t0.Seconds -eq 6727 -and $t0.Size -eq '27.4 GB' -and $t0.Bytes -eq 29420191744 -and $t0.Chapters -eq 28) "$($t0.Length) $($t0.Seconds) $($t0.Size) $($t0.Bytes) $($t0.Chapters)"
    Test-That 'Title 0: picture and sound' ($t0.Video -eq '1920x1080' -and $t0.Audio -eq 'English, French') "$($t0.Video) / $($t0.Audio)"
    $mains = @($info.Titles | Where-Object { $_.Main })
    Test-That 'Main feature: the longest, and the bigger of two the same length' ($mains.Count -eq 1 -and $mains[0].Index -eq 0 -and $mains[0].Picked) "$(@($mains | ForEach-Object Index) -join ',')"
    Test-That 'Only the main feature is ticked' (@($info.Titles | Where-Object { $_.Picked }).Count -eq 1)
    Test-That 'Drives listed (an empty slot left out)' ($info.Drives.Count -eq 1 -and $info.Drives[0].Letter -eq 'Q:' -and $info.Drives[0].HasDisc)
    Test-That 'Drive number from its letter' ([DiscRip.DiscInfo]::DriveIndex($txt, 'q') -eq 0 -and [DiscRip.DiscInfo]::DriveIndex($txt, 'R:') -eq -1)
    Test-That 'Not run out' (-not $info.KeyExpired)
    $exp = [DiscRip.DiscInfo]::Parse([IO.File]::ReadAllText((Join-Path $here 'samples\makemkv-expired.txt')))
    Test-That 'Run-out key spotted, with its message' ($exp.KeyExpired -and $exp.ExpiredText -like 'This application version is too old*')
    $f = [DiscRip.DiscInfo]::Fields('2,0,"A \"quoted\", comma\\name",x')
    Test-That 'Quoted fields with \" , and \\' ($f.Count -eq 4 -and $f[2] -eq 'A "quoted", comma\name') ($f -join ' | ')
    Test-That 'Hours:minutes:seconds' ([DiscRip.DiscInfo]::ToSeconds('2:01:30') -eq 7290 -and [DiscRip.DiscInfo]::ToSeconds('0:45') -eq 45 -and [DiscRip.DiscInfo]::ToSeconds('x') -eq 0)

    Write-Host 'Progress lines' -ForegroundColor Cyan
    Test-That 'MakeMKV PRGV total' ([DiscRip.Progress]::MakeMkv('PRGV:100,32768,65536') -eq 50)
    Test-That 'MakeMKV other lines ignored' ([DiscRip.Progress]::MakeMkv('PRGT:1,2,"x"') -eq -1)
    $eta = ''
    $pc = [DiscRip.Progress]::HandBrake('Encoding: task 1 of 1, 45.67 % (123.45 fps, avg 120.00 fps, ETA 00h12m34s)', [ref]$eta)
    Test-That 'HandBrake percent and time left' ($pc -eq 45.67 -and $eta -eq '12 min left') "$pc $eta"
    $pc = [DiscRip.Progress]::HandBrake('Encoding: task 2 of 2, 50.00 % (99 fps, avg 99 fps, ETA 01h05m00s)', [ref]$eta)
    Test-That 'HandBrake two passes count as one bar' ($pc -eq 75 -and $eta -eq '1h 05m left') "$pc $eta"
    $pc = [DiscRip.Progress]::HandBrake('Encoding: task 1 of 1, 3.10 %', [ref]$eta)
    Test-That 'HandBrake early line (no ETA yet)' ($pc -eq 3.1 -and $eta -eq '') "$pc '$eta'"
    Test-That 'HandBrake log lines ignored' ([DiscRip.Progress]::HandBrake('[12:00:01] hb_init: starting libhb thread', [ref]$eta) -eq -1)

    Write-Host 'Names' -ForegroundColor Cyan
    $c = [DiscRip.Names]::Clean('AC/DC: Live at Donington? <1990> *|"Best"')
    Test-That 'Characters Windows won''t take are swapped or dropped' ($c -eq "AC-DC - Live at Donington 1990 -'Best'") $c
    Test-That 'No illegal characters left' ($c.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -lt 0)
    Test-That 'Reserved names (CON, nul.txt)' ([DiscRip.Names]::Clean('CON') -eq '_CON' -and [DiscRip.Names]::Clean('nul.txt') -eq '_nul.txt')
    Test-That 'Trailing dots and spaces, empty' ([DiscRip.Names]::Clean('  Wait... ') -eq 'Wait' -and [DiscRip.Names]::Clean(' ?* ') -eq 'Untitled')
    Test-That 'Very long names cut at 120' ([DiscRip.Names]::Clean('x' * 300).Length -eq 120)
    Test-That 'Film path (Plex/Jellyfin)' ([DiscRip.Names]::Film('X:\Films', 'Alien: Resurrection', '1997') -eq 'X:\Films\Alien - Resurrection (1997)\Alien - Resurrection (1997).mkv')
    Test-That 'Film with no year' ([DiscRip.Names]::Film('X:\Films', 'Harbour Lights', '') -eq 'X:\Films\Harbour Lights\Harbour Lights.mkv')
    Test-That 'Extra in the Other folder' ([DiscRip.Names]::Extra('X:\Films', 'Harbour Lights', '2019', 'Title 02 (0.12.31)') -eq 'X:\Films\Harbour Lights (2019)\Other\Title 02 (0.12.31).mkv')
    Test-That 'TV episode path' ([DiscRip.Names]::Tv('X:\TV', 'The Lighthouse: Files', 1, 7) -eq 'X:\TV\The Lighthouse - Files\Season 01\The Lighthouse - Files - S01E07.mkv')
    Test-That 'Names from disc labels' ([DiscRip.Names]::FromLabel('THE_LONG_VOYAGE_HOME_D1') -eq 'The Long Voyage Home' -and [DiscRip.Names]::FromLabel('HARBOUR_LIGHTS_BLURAY') -eq 'Harbour Lights' -and [DiscRip.Names]::FromLabel('A_MAN_OF_THE_SEA_DISC_2') -eq 'A Man of the Sea') "$([DiscRip.Names]::FromLabel('THE_LONG_VOYAGE_HOME_D1')) / $([DiscRip.Names]::FromLabel('A_MAN_OF_THE_SEA_DISC_2'))"
    $v = New-Object 'Collections.Generic.Dictionary[string,string]'
    $v['AlbumArtist'] = 'AC/DC'; $v['Artist'] = 'AC/DC'; $v['Album'] = 'Back: In Black'; $v['Year'] = ''; $v['Track'] = '03'; $v['Title'] = 'What Do You Do?'; $v['Disc'] = '1'
    $m = [DiscRip.Names]::Music('M:\Music', '{AlbumArtist}\{Album}\{Artist} - {Title}', $v)
    Test-That 'Music: the usual pattern' ($m -eq 'M:\Music\AC-DC\Back - In Black\AC-DC - What Do You Do.mp3') $m
    $m = [DiscRip.Names]::Music('M:\Music', '{Artist}\{Album} ({Year})\{Track} - {Title}', $v)
    Test-That 'Music: an empty year leaves no ()' ($m -eq 'M:\Music\AC-DC\Back - In Black\03 - What Do You Do.mp3') $m
    $v['Year'] = '1980'
    $m = [DiscRip.Names]::Music('M:\Music', '{Artist}\{Album} ({Year})\{Track} - {Title}', $v)
    Test-That 'Music: with the year' ($m -eq 'M:\Music\AC-DC\Back - In Black (1980)\03 - What Do You Do.mp3') $m
    Test-That 'Music: an empty pattern uses the usual one' ([DiscRip.Names]::Music('M:\Music', '', $v) -eq 'M:\Music\AC-DC\Back - In Black\AC-DC - What Do You Do.mp3')
    $dir = Join-Path $tmp 'free'; New-Item -ItemType Directory -Path $dir | Out-Null
    $p = Join-Path $dir 'Film (2019).mkv'
    Test-That 'Free: the name itself when nothing is there' ([DiscRip.Names]::Free($p) -eq $p)
    Set-Content -LiteralPath $p -Value 'x'
    Test-That 'Free: " (2)" when it''s taken' ([DiscRip.Names]::Free($p) -eq (Join-Path $dir 'Film (2019) (2).mkv'))
    Set-Content -LiteralPath (Join-Path $dir 'Film (2019) (2).mkv') -Value 'x'
    Test-That 'Free: " (3)" next' ([DiscRip.Names]::Free($p) -eq (Join-Path $dir 'Film (2019) (3).mkv'))
    Test-That 'Arguments quoted the Windows way' ([DiscRip.Args]::Quote('C:\My Films\') -eq '"C:\My Films\\"' -and [DiscRip.Args]::Quote('say "hi"') -eq '"say \"hi\""' -and [DiscRip.Args]::Quote('plain') -eq 'plain' -and [DiscRip.Args]::Quote('') -eq '""')

    Write-Host 'MusicBrainz Disc ID' -ForegroundColor Cyan
    # The example in MusicBrainz' own web service documentation (/ws/2/discid/I5l9cCSFccLKFEKS.7wqSZAorPU-?toc=...).
    $docToc = '1+12+267257+150+22767+41887+58317+72102+91375+104652+115380+132165+143932+159870+174597'
    $toc = [DiscRip.Toc]::FromString($docToc)
    Test-That 'Disc ID of the documentation''s example' ($toc.DiscId() -eq 'I5l9cCSFccLKFEKS.7wqSZAorPU-') $toc.DiscId()
    Test-That 'TOC string back again' ($toc.TocString() -eq $docToc)
    Test-That 'Track lengths' ($toc.Tracks -eq 12 -and [Math]::Round($toc.Seconds(1), 2) -eq 301.56 -and $toc.Sectors(12) -eq (267257 - 174597)) "$($toc.Seconds(1))"
    # The same CD as Windows gives it (CDROM_TOC bytes, addresses as minutes:seconds:frames), plus a data track: an enhanced CD.
    $b = New-Object byte[] 804
    $b[2] = 1; $b[3] = 13
    $offs = @(150, 22767, 41887, 58317, 72102, 91375, 104652, 115380, 132165, 143932, 159870, 174597, (267257 + 11400))
    for ($i = 0; $i -le 13; $i++) {
        $p = 4 + 8 * $i
        if ($i -lt 13) { $b[$p + 2] = $i + 1; $fr = $offs[$i]; $b[$p + 1] = $(if ($i -eq 12) { 0x14 } else { 0x10 }) } else { $b[$p + 2] = 0xAA; $fr = 300000; $b[$p + 1] = 0x14 }
        $b[$p + 5] = [byte][Math]::Floor($fr / 4500); $b[$p + 6] = [byte][Math]::Floor(($fr % 4500) / 75); $b[$p + 7] = [byte]($fr % 75)
    }
    $raw = [DiscRip.Toc]::FromBytes($b)
    Test-That 'From Windows'' bytes: data track left out, same Disc ID' ($raw.Last -eq 12 -and $raw.LeadOut -eq 267257 -and $raw.DiscId() -eq 'I5l9cCSFccLKFEKS.7wqSZAorPU-') "$($raw.Last) $($raw.LeadOut) $($raw.DiscId())"
    $data = New-Object byte[] 804; $data[2] = 1; $data[3] = 1; $data[5] = 0x14; $data[6] = 1; $data[13] = 0x14; $data[14] = 0xAA; $data[17] = 20
    $err = ''; try { [void][DiscRip.Toc]::FromBytes($data) } catch { $err = $_.Exception.InnerException.Message }
    Test-That 'A data-only disc is not a music CD' ($err -like '*data disc*') $err
    Test-That 'Add to MusicBrainz link' ((Get-MbAddUrl $toc) -eq "https://musicbrainz.org/cdtoc/attach?id=I5l9cCSFccLKFEKS.7wqSZAorPU-&tracks=12&toc=$docToc")

    Write-Host 'GnuDB (CDDB) disc ID' -ForegroundColor Cyan
    # MusicBrainz' page for the same CD gives its FreeDB ID: a70de90c.
    Test-That 'CDDB ID of the documentation''s CD' ($toc.CddbId() -eq 'a70de90c') $toc.CddbId()
    Test-That 'CDDB query: ID, count, offsets, seconds' ($toc.CddbQuery() -eq 'a70de90c 12 150 22767 41887 58317 72102 91375 104652 115380 132165 143932 159870 174597 3563') $toc.CddbQuery()
    Test-That 'Enhanced CD: CDDB counts the data track and the real end' ($raw.DataTrack -eq 13 -and $raw.CddbId() -eq 'b70f9e0d' -and $raw.CddbQuery() -like 'b70f9e0d 13 150 * 278657 4000') $raw.CddbQuery()
    Test-That 'Hello: from the email in Settings, then the program' ((Get-CddbHello ' someone@example.com ') -eq "someone+example.com+DiscRipper+$($script:AppVersion)") (Get-CddbHello 'someone@example.com')

    Write-Host 'GnuDB answers' -ForegroundColor Cyan
    $m = ConvertFrom-CddbMatch "200 rock 2a0b2e03 The Kite Theory / Paper Lanterns"
    Test-That 'One exact match (200)' ($m.Count -eq 1 -and $m[0].Category -eq 'rock' -and $m[0].DiscId -eq '2a0b2e03' -and $m[0].Title -eq 'The Kite Theory / Paper Lanterns')
    $m = ConvertFrom-CddbMatch "211 Found inexact matches, list follows (until terminating ``.')`r`nrock 2a0b2e03 The Kite Theory / Paper Lanterns`r`nmisc 2a0b2e04 The Kite Theory / Paper Lanterns (US)`r`n.`r`n"
    Test-That 'A list of matches (211)' ($m.Count -eq 2 -and $m[1].Category -eq 'misc' -and $m[1].DiscId -eq '2a0b2e04')
    $m = ConvertFrom-CddbMatch "202 No match for disc ID 2a0b2e03.`r`n"
    Test-That 'No match (202) = nothing, no error' ($m.Count -eq 0)
    $err = ''; try { [void](ConvertFrom-CddbMatch "210 Found exact matches, list follows (until terminating ``.')`r`ndata 940aa213 500 Unknown application / developer email for DiscRipper 1.00 see https://gnudb.org/howtognudb.php`r`n.`r`n") } catch { $err = $_.Exception.Message }
    Test-That 'GnuDB turning the program down is an error, not a CD' ($err -like 'GnuDB: 500 Unknown application*') $err
    $err = ''; try { [void](ConvertFrom-CddbMatch "403 Database entry is corrupt.") } catch { $err = $_.Exception.Message }
    Test-That 'Other refusals are errors' ($err -eq 'GnuDB: 403 Database entry is corrupt.') $err
    $g = ConvertFrom-CddbEntry -Text ([IO.File]::ReadAllText((Join-Path $here 'samples\gnudb-read.txt'))) -First 1 -Tracks 3 -Category 'rock'
    Test-That 'Entry: artist, album, year, genre, from GnuDB' ($g.Artist -eq 'The Kite Theory' -and $g.Title -eq 'Paper Lanterns' -and $g.Year -eq '1986' -and $g.Genre -eq 'Pop' -and $g.Source -eq 'GnuDB' -and $g.Id -eq '')
    Test-That 'Entry: tracks, a title over two lines joined' ($g.Tracks.Count -eq 3 -and $g.Tracks[1].Title -eq 'Morning Tide (A Very Long Title That GnuDB Splits Over Two Lines)' -and $g.Tracks[2].Number -eq 3 -and $g.Tracks[0].Artist -eq 'The Kite Theory') $g.Tracks[1].Title
    $v = ConvertFrom-CddbEntry -Text ([IO.File]::ReadAllText((Join-Path $here 'samples\gnudb-various.txt'))) -First 1 -Tracks 2 -Category 'misc'
    Test-That 'Various artists: each track''s artist split off' ($v.Artist -eq 'Various' -and $v.Tracks[0].Artist -eq 'Ada Lane' -and $v.Tracks[0].Title -eq 'Night Ferry' -and $v.Tracks[1].Artist -eq 'The Kite Theory' -and $v.Tracks[1].Title -eq 'Copper Sky' -and $v.Genre -eq '' -and $v.Year -eq '')

    Write-Host 'Busy servers (a stand-in for the web)' -ForegroundColor Cyan
    # Invoke-WebRequest is swapped for a stand-in here; nothing goes on the internet.
    $script:RetryDelays = @(0, 0, 0)
    $script:Fake = @{ Calls = 0; FailFor = 0; Code = 503; Notes = @(); Urls = @() }
    function Invoke-WebRequest {
        param($Uri, $UserAgent, [switch]$UseBasicParsing, $TimeoutSec, $Headers)
        $script:Fake.Calls++; $script:Fake.Urls += $Uri; $script:Fake.Notes += [string]$script:WebShared.Note
        $script:Fake.Agent = $UserAgent; $script:Fake.Accept = $Headers.Accept
        if ($script:Fake.Calls -le $script:Fake.FailFor) {
            if ($script:Fake.Code -eq 0) { throw (New-Object Net.WebException 'The operation has timed out') }
            throw (New-Object Net.WebException "The remote server returned an error: ($($script:Fake.Code)) Server Unavailable.")
        }
        $body = if ($Uri -like '*cddb+query*') { "200 rock 2a0b2e03 The Kite Theory / Paper Lanterns" } elseif ($Uri -like '*cddb+read*') { [IO.File]::ReadAllText((Join-Path $here 'samples\gnudb-read.txt')) } else { '{"ok":true}' }
        [pscustomobject]@{ RawContentStream = (New-Object IO.MemoryStream (, [Text.Encoding]::UTF8.GetBytes($body))) }
    }
    $script:Fake.FailFor = 2
    $t0 = Get-Date
    $txt = Invoke-WebJson 'https://musicbrainz.org/ws/2/test'
    Test-That 'Busy twice (503), then it answers: asked 3 times' ($txt -eq '{"ok":true}' -and $script:Fake.Calls -eq 3) "$($script:Fake.Calls) calls"
    Test-That 'It says it''s trying again (2 of 4, 3 of 4)' ($script:Fake.Notes[1] -eq 'MusicBrainz is busy, trying again (2 of 4)...' -and $script:Fake.Notes[2] -eq 'MusicBrainz is busy, trying again (3 of 4)...' -and $script:WebShared.Note -eq '') ($script:Fake.Notes -join ' | ')
    Test-That 'No more than one request a second' (((Get-Date) - $t0).TotalSeconds -ge 2.1) "$([Math]::Round(((Get-Date) - $t0).TotalSeconds, 1)) s for 3 requests"
    Test-That 'Names the program (User-Agent) and asks for JSON' ($script:Fake.Agent -eq "DiscRipper/$($script:AppVersion) ( https://github.com/jason4bury/Disc-Ripper )" -and $script:Fake.Accept -eq 'application/json') $script:Fake.Agent
    $script:Fake.Calls = 0; $script:Fake.FailFor = 9; $script:Fake.Notes = @()
    $err = ''; try { [void](Invoke-WebJson 'https://musicbrainz.org/ws/2/test') } catch { $err = $_.Exception.Message }
    Test-That 'Still busy after 4 tries: gives up with the reason' ($script:Fake.Calls -eq 4 -and $err -like '*(503)*' -and $script:WebShared.Note -eq '') "$($script:Fake.Calls) calls: $err"
    $script:Fake.Calls = 0; $script:Fake.FailFor = 1; $script:Fake.Code = 0
    $txt = Invoke-WebJson 'https://musicbrainz.org/ws/2/test'
    Test-That 'A time-out is tried again too' ($script:Fake.Calls -eq 2 -and $txt -eq '{"ok":true}') "$($script:Fake.Calls) calls"
    $script:Fake.Calls = 0; $script:Fake.FailFor = 1; $script:Fake.Code = 404
    $err = ''; try { [void](Invoke-WebJson 'https://musicbrainz.org/ws/2/test') } catch { $err = $_.Exception.Message }
    Test-That 'Not found (404) isn''t asked again' ($script:Fake.Calls -eq 1 -and $err -like '*(404)*') "$($script:Fake.Calls) calls"
    $script:Fake.Calls = 0; $script:Fake.FailFor = 1; $script:Fake.Code = 404
    $none = Find-CdOnMusicBrainz $toc
    Test-That 'MusicBrainz 404 = it doesn''t know the CD (no error)' ($none.Count -eq 0)
    $script:Fake.Calls = 0; $script:Fake.FailFor = 0; $script:Fake.Urls = @()
    $gr = Find-CdOnGnudb -Query $toc.CddbQuery() -Email 'someone@example.com' -First 1 -Tracks 3
    Test-That 'GnuDB look-up: query, then read the match' ($gr.Count -eq 1 -and $gr[0].Title -eq 'Paper Lanterns' -and $script:Fake.Calls -eq 2 -and $script:Fake.Accept -eq 'text/plain') "$($gr.Count) found, $($script:Fake.Calls) calls"
    Test-That 'GnuDB URLs: the query and the hello with that email' ($script:Fake.Urls[0] -like 'https://gnudb.gnudb.org/~cddb/cddb.cgi?hello=someone+example.com+DiscRipper+*&proto=6&cmd=cddb+query+a70de90c+12+150+22767+*+3563' -and $script:Fake.Urls[1] -like '*&cmd=cddb+read+rock+2a0b2e03') ($script:Fake.Urls -join ' | ')
    Remove-Item function:Invoke-WebRequest
    $script:RetryDelays = @(2, 4, 8)

    Write-Host 'MusicBrainz and TMDb answers' -ForegroundColor Cyan
    $rels = ConvertFrom-MbDiscId ([IO.File]::ReadAllText((Join-Path $here 'samples\mb-discid.json'))) 'testDiscId0000000000000000-' 3
    Test-That 'Two versions with three tracks (an 11-track one left out)' ($rels.Count -eq 2) "$($rels.Count)"
    $r = $rels[0]
    Test-That 'Version 1: album, artist, year, country, label, barcode' ($r.Title -eq 'Paper Lanterns' -and $r.Artist -eq 'The Kite Theory' -and $r.Year -eq '1986' -and $r.Country -eq 'GB' -and $r.Label -eq 'Northern Records' -and $r.Barcode -eq '5000000000017' -and $r.Exact)
    Test-That 'Track titles, lengths and a guest artist' ($r.Tracks.Count -eq 3 -and $r.Tracks[1].Title -eq 'Morning Tide' -and $r.Tracks[1].Artist -eq 'The Kite Theory feat. Ada Lane' -and $r.Tracks[0].Seconds -eq 241) "$($r.Tracks[1].Artist)"
    Test-That 'Version 2 matched by track count, tracks take the album artist' (-not $rels[1].Exact -and $rels[1].Tracks[2].Artist -eq 'The Kite Theory' -and $rels[1].Disambiguation -eq 'US pressing')
    $tm = ConvertFrom-TmdbSearch ([IO.File]::ReadAllText((Join-Path $here 'samples\tmdb-movie.json')))
    Test-That 'TMDb: three films, years and original titles' ($tm.Count -eq 3 -and $tm[0].Year -eq '2019' -and $tm[1].Original -eq 'Les Feux du Port' -and $tm[2].Year -eq '' -and $tm[0].Original -eq '')

    Write-Host 'Settings' -ForegroundColor Cyan
    $script:Settings.FilmsFolder = 'X:\Films'; $script:Settings.EjectAfterRip = $false; $script:Settings.Mp3Quality = 'V0'
    $script:Settings.TmdbKey = Protect-Secret 'made-up-key-123'
    Save-AppSetting
    $back = Get-AppSetting
    Test-That 'Saved and read back' ($back.FilmsFolder -eq 'X:\Films' -and $back.EjectAfterRip -eq $false -and $back.Mp3Quality -eq 'V0' -and $back.AutoRead -eq $true) "$($back.FilmsFolder) $($back.EjectAfterRip) $($back.Mp3Quality)"
    Test-That 'TMDb key not kept as plain text' (-not ([IO.File]::ReadAllText($script:SettingsPath)).Contains('made-up-key-123'))
    Test-That 'TMDb key decrypts' ((Unprotect-Secret $back.TmdbKey) -eq 'made-up-key-123')
    Test-That 'A broken key gives nothing, not an error' ((Unprotect-Secret 'not-a-key') -eq '')
    Set-Content -LiteralPath $script:SettingsPath -Value '{ not json'
    Test-That 'A broken settings file gives the defaults' ((Get-AppSetting).MusicPattern -eq '{AlbumArtist}\{Album}\{Artist} - {Title}')

    Write-Host 'Also add to CD Catalogue (a made-up CD Catalogue folder)' -ForegroundColor Cyan
    $env:DR_TEST_CATALOGUE = '1'
    $cat = Join-Path $tmp 'CD Catalogue'; New-Item -ItemType Directory -Path $cat | Out-Null
    $start = ConvertTo-Json -Depth 3 -InputObject @(
        [pscustomobject][ordered]@{ Id = 'a1'; Barcode = ''; Artist = 'Made-up Band'; Album = 'First'; Year = '1980'; Mbid = '-'; Tracks = 10; Discs = 1 },
        [pscustomobject][ordered]@{ Id = 'a2'; Barcode = ''; Artist = 'Other Made-up'; Album = 'Second'; Year = '1990'; Mbid = 'm2'; Tracks = 12; Discs = 1 })
    [IO.File]::WriteAllText((Join-Path $cat 'catalogue.json'), $start, (New-Object Text.UTF8Encoding $true))
    Add-Type -AssemblyName System.Drawing
    $jpg = Join-Path $tmp 'cover.jpg'
    $bmp = New-Object Drawing.Bitmap 300, 300; $g = [Drawing.Graphics]::FromImage($bmp); $g.Clear([Drawing.Color]::FromArgb(184, 115, 51)); $g.Dispose(); $bmp.Save($jpg, [Drawing.Imaging.ImageFormat]::Jpeg); $bmp.Dispose()
    $msg = Add-ToCdCatalogue -Release $r -Cover $jpg -CatalogueDir $cat
    $after = [IO.File]::ReadAllText((Join-Path $cat 'catalogue.json'))
    $parsed = $after | ConvertFrom-Json; $list = @($parsed)
    Test-That 'Added: three CDs now' ($list.Count -eq 3 -and $msg -like 'Added*') $msg
    Test-That 'The CDs already there are unchanged' ($list[0].Album -eq 'First' -and $list[1].Mbid -eq 'm2' -and $after.Contains('"Album":  "First"'))
    $new = $list[2]
    Test-That 'The new CD: artist, album, year, tracks, MusicBrainz id, cover' ($new.Artist -eq 'The Kite Theory' -and $new.Album -eq 'Paper Lanterns' -and $new.Year -eq '1986' -and $new.Tracks -eq 3 -and $new.Mbid -eq $r.Id -and (Test-Path -LiteralPath $new.Cover)) "$($new.Cover)"
    Test-That 'Its track names for searching' ((Get-Content -LiteralPath (Join-Path $cat "Tracks\$($r.Id).txt")) -contains 'Morning Tide')
    Test-That 'A backup made first' (@(Get-ChildItem -LiteralPath (Join-Path $script:DataDir 'CD Catalogue backups') -Filter 'catalogue-*.json').Count -eq 1)
    $msg2 = Add-ToCdCatalogue -Release $r -Cover $jpg -CatalogueDir $cat
    Test-That 'Never added twice' ($msg2 -like '*already*' -and (Get-ListCount (Join-Path $cat 'catalogue.json')) -eq 3) $msg2
    $one = Join-Path $tmp 'CD One'; New-Item -ItemType Directory -Path $one | Out-Null
    [IO.File]::WriteAllText((Join-Path $one 'catalogue.json'), '{ "Id": "only", "Album": "Only One", "Mbid": "-" }')
    [void](Add-ToCdCatalogue -Release $r -Cover '' -CatalogueDir $one)
    Test-That 'A list of one CD (saved as a single item) becomes a list of two' ((Get-ListCount (Join-Path $one 'catalogue.json')) -eq 2)
    Test-That 'No CD Catalogue folder: nothing written' ((Add-ToCdCatalogue -Release $r -CatalogueDir (Join-Path $tmp 'nope')) -like "*isn't set up*" -and -not (Test-Path (Join-Path $tmp 'nope')))
    Remove-Item Env:DR_TEST_CATALOGUE

    Write-Host 'ffmpeg: a tagged MP3 with its cover' -ForegroundColor Cyan
    $ff = Find-Tool 'Ffmpeg'
    $probe = if ($ff) { @((Join-Path (Split-Path -Parent $ff) 'ffprobe.exe'), (Get-Command ffprobe.exe -ErrorAction SilentlyContinue).Source) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1 }
    if (-not $ff -or -not $probe) { Write-Host '  (skipped: ffmpeg or ffprobe is not on this PC)' -ForegroundColor Yellow }
    else {
        $wav = Join-Path $tmp 'track01.wav'
        $fs = [IO.File]::Create($wav); [DiscRip.Wav]::WriteHeader($fs, 176400 * 2); $fs.Write((New-Object byte[] (176400 * 2)), 0, 176400 * 2); $fs.Close()
        $job = New-Object DiscRip.CdRipJob
        $job.Ffmpeg = $ff; $job.Quality = '320'; $job.AlbumArtist = 'The Kite Theory'; $job.Album = 'Paper Lanterns'; $job.Year = '1986'; $job.Genre = 'Pop'; $job.Cover = $jpg; $job.TotalTracks = 3; $job.DiscText = '1/2'; $job.MbAlbumId = $r.Id
        $t = New-Object DiscRip.CdTrackJob; $t.Number = 2; $t.Title = 'Don''t Stop "Me" \ Now'; $t.Artist = 'The Kite Theory feat. Ada Lane'
        $out = Join-Path $tmp 'Music\The Kite Theory\Paper Lanterns\02.mp3'
        New-Item -ItemType Directory -Path (Split-Path -Parent $out) -Force | Out-Null
        $p = Start-Process -FilePath $ff -ArgumentList $job.EncoderArgs($t, $wav, $out) -NoNewWindow -Wait -PassThru -RedirectStandardError (Join-Path $tmp 'ff.txt')
        Test-That 'ffmpeg made the MP3' ($p.ExitCode -eq 0 -and (Test-Path -LiteralPath $out)) (Get-Content (Join-Path $tmp 'ff.txt') -Raw)
        if (Test-Path -LiteralPath $out) {
            $j = & $probe -v error -show_entries 'format_tags:stream=codec_type,codec_name,bit_rate' -of json $out | Out-String | ConvertFrom-Json
            $tags = $j.format.tags
            Test-That 'Tags: title with quotes and a backslash, artist, album artist, album, year, track, disc, genre' ($tags.title -eq 'Don''t Stop "Me" \ Now' -and $tags.artist -eq 'The Kite Theory feat. Ada Lane' -and $tags.album_artist -eq 'The Kite Theory' -and $tags.album -eq 'Paper Lanterns' -and $tags.date -eq '1986' -and $tags.track -eq '2/3' -and $tags.disc -eq '1/2' -and $tags.genre -eq 'Pop') ($tags | ConvertTo-Json -Compress)
            $audio = @($j.streams | Where-Object { $_.codec_type -eq 'audio' })[0]
            Test-That 'MP3 at 320 kbps' ($audio.codec_name -eq 'mp3' -and [int]$audio.bit_rate -eq 320000) "$($audio.codec_name) $($audio.bit_rate)"
            Test-That 'Cover inside it' (@($j.streams | Where-Object { $_.codec_type -eq 'video' -and $_.codec_name -eq 'mjpeg' }).Count -eq 1)
            $p = Start-Process -FilePath $ff -ArgumentList $job.EncoderArgs($t, $wav, $out) -NoNewWindow -Wait -PassThru -RedirectStandardError (Join-Path $tmp 'ff2.txt')
            Test-That 'ffmpeg never writes over a file (-n)' ($p.ExitCode -ne 0)
        }
    }

    Write-Host 'The films queue (stand-in MakeMKV and HandBrakeCLI)' -ForegroundColor Cyan
    $films = Join-Path $tmp 'Films'; $work = Join-Path $tmp 'Work'
    $taken = [DiscRip.Names]::Film($films, 'Harbour Lights', '2019')
    New-Item -ItemType Directory -Path (Split-Path -Parent $taken) -Force | Out-Null
    Set-Content -LiteralPath $taken -Value 'a film that was already there'
    $run = New-Object DiscRip.Runner
    $run.MakeMkv = Join-Path $here 'fakes\makemkvcon.cmd'; $run.HandBrake = Join-Path $here 'fakes\HandBrakeCLI.cmd'
    function New-TestItem($Name, $Title, $Dest, $Preset, $Key = 'K1') {
        $it = New-Object DiscRip.QueueItem
        $it.Id = [guid]::NewGuid().ToString('N').Substring(0, 12); $it.Name = $Name; $it.Kind = 'film'; $it.DiscType = 'bluray'
        $it.DiscKey = $Key; $it.DiscLabel = 'HARBOUR_LIGHTS'; $it.Drive = 'Q:'; $it.DriveIndex = 0; $it.TitleIndex = $Title
        $it.Preset = $Preset; $it.AllTracks = $true; $it.Dest = $Dest; $it.WorkDir = Join-Path $work $it.Id
        $run.Items.Add($it); return $it
    }
    $a = New-TestItem 'Harbour Lights (2019)' 0 $taken 'H.265 MKV 1080p30'
    $bb = New-TestItem 'Harbour Lights (2019) - Title 02' 1 ([DiscRip.Names]::Extra($films, 'Harbour Lights', '2019', 'Title 02')) ''
    $other = New-TestItem 'Another disc' 2 (Join-Path $films 'Other Film\Other Film.mkv') '' 'K2'
    $old = New-TestItem 'Run-out key' 9 (Join-Path $films 'Never\Never.mkv') ''
    $old.Paused = $true
    $discs = New-Object 'Collections.Generic.Dictionary[string,string]'; $discs['Q:'] = 'K1'
    $seen = @{}
    $until = (Get-Date).AddSeconds(60)
    while ((Get-Date) -lt $until) {
        $run.Tick($discs)
        foreach ($it in $a, $bb) { $seen["$($it.Name)|$($it.State)"] = $true }
        if ($a.State -in 'Done', 'Failed' -and $bb.State -in 'Done', 'Failed') { break }
        Start-Sleep -Milliseconds 150
    }
    Test-That 'Film ripped, shrunk and moved' ($a.State -eq 'Done') "$($a.State): $($a.Detail)"
    Test-That 'It went through every step' ($seen['Harbour Lights (2019)|Ripping'] -and $seen['Harbour Lights (2019)|Shrinking'] -and $seen['Harbour Lights (2019)|Done']) (($seen.Keys | Sort-Object) -join ', ')
    $two = Join-Path (Split-Path -Parent $taken) 'Harbour Lights (2019) (2).mkv'
    Test-That 'The film already there was not written over; the new one is " (2)"' ($a.Final -eq $two -and (Test-Path -LiteralPath $two) -and (Get-Content -LiteralPath $taken) -eq 'a film that was already there') $a.Final
    Test-That 'Work files deleted once it was in place' (-not (Test-Path -LiteralPath $a.WorkDir))
    Test-That 'Keep MKV: not shrunk, moved to Other' ($bb.State -eq 'Done' -and $bb.Final -like '*\Other\Title 02.mkv' -and -not $seen['Harbour Lights (2019) - Title 02|Shrinking']) "$($bb.State) $($bb.Final)"
    Test-That 'A title whose disc isn''t in the drive waits' ($other.State -eq 'Waiting' -and $other.Detail -like 'Waiting for the disc*') "$($other.State): $($other.Detail)"
    Test-That 'A paused title waits' ($old.State -eq 'Waiting')
    $old.Paused = $false
    $until = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $until -and $old.State -ne 'Failed' -and $old.State -ne 'Done') { $run.Tick($discs); Start-Sleep -Milliseconds 150 }
    Test-That 'A run-out MakeMKV key fails the title and says why' ($old.State -eq 'Failed' -and $run.KeyExpired -and $old.Detail -like '*key or beta period has run out*') "$($old.State): $($old.Detail)"
    $discs['Q:'] = 'K2'
    $until = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $until -and $other.State -ne 'Done') { $run.Tick($discs); Start-Sleep -Milliseconds 150 }
    Test-That 'It starts once its disc goes in' ($other.State -eq 'Done') "$($other.State): $($other.Detail)"
    $run.Move($other, -2)
    Test-That 'Move up' ($run.Items.IndexOf($other) -eq 0)
    $run.Remove($other)
    Test-That 'Remove' ($run.Items.Count -eq 3)

    # Films on another drive than the work folder: copied (with a .partial file while copying), then the work files go.
    $otherRoot = Join-Path (Split-Path -Parent $root) '_test-copy'
    if ([IO.Path]::GetPathRoot($otherRoot) -ne [IO.Path]::GetPathRoot($tmp)) {
        $far = New-TestItem 'Far Film (2001)' 3 (Join-Path $otherRoot 'Films\Far Film (2001)\Far Film (2001).mkv') ''
        $discs['Q:'] = 'K1'
        $until = (Get-Date).AddSeconds(30)
        while ((Get-Date) -lt $until -and $far.State -notin 'Done', 'Failed') { $run.Tick($discs); Start-Sleep -Milliseconds 150 }
        Test-That "Copied to another drive ($([IO.Path]::GetPathRoot($otherRoot)))" ($far.State -eq 'Done' -and (Test-Path -LiteralPath $far.Final) -and (Get-Item -LiteralPath $far.Final).Length -gt 1024 -and -not (Test-Path -LiteralPath "$($far.Final).partial") -and -not (Test-Path -LiteralPath $far.WorkDir)) "$($far.State): $($far.Detail)"
        Remove-Item -LiteralPath $otherRoot -Recurse -Force -ErrorAction SilentlyContinue
    } else { Write-Host '  (skipped the copy to another drive: the temp folder is on the same drive)' -ForegroundColor Yellow }

    if ($Online) {
        Write-Host 'MusicBrainz (one real request)' -ForegroundColor Cyan
        $res = Find-CdOnMusicBrainz $toc
        Test-That 'MusicBrainz knows the documentation''s Disc ID' ($res.Count -ge 1 -and @($res | Where-Object { $_.Exact }).Count -ge 1) ("{0} found: {1}" -f $res.Count, (($res | Select-Object -First 2 | ForEach-Object { "$($_.Artist) - $($_.Title)" }) -join '; '))
    }
} catch {
    $script:Fails++
    Write-Host "  FAIL  $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)" -ForegroundColor Red
} finally {
    if (-not $Keep) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue } else { Write-Host "Kept: $tmp" }
}
Write-Host ''
Write-Host ("{0} passed, {1} failed" -f $script:Passes, $script:Fails) -ForegroundColor $(if ($script:Fails) { 'Red' } else { 'Green' })
if ($script:Fails) { exit 1 }
