<#
    Start test (not in the release). Run it with tools\Run-StartTest.ps1, which sets these and starts the app:
        DR_DATA_DIR    a temporary data folder (made-up settings: folders under D:\Media)
        DR_SELFTEST    this file
        DR_TEST_DRIVES a made-up drive letter (Q:) with no disc in it
        DR_OFFLINE=1   no look-ups on the internet; DR_AUTO_ANSWER=yes answers questions; DR_TEST_PICK=0 picks the first of a list
        DR_LOOK        Light or Dark, for the pictures
    Dot-sourced by the app just before its window shows. Checks the window with no disc, fills it with a
    made-up Blu-ray (tools\samples\makemkv-info.txt) and a made-up music CD, checks the names it would
    save, the queue, Clear buttons, a disc going in, then opens every window and saves pictures of them to
    the data folder. TEST lines go to the log; the last one says how many failed. Nothing is ripped and no
    real drive is touched.
#>
$script:TestStep = 0
$script:TestFails = 0
$script:TestDir = Split-Path -Parent $env:DR_SELFTEST
function Save-TestShot([string]$Name, $Visual = $script:Window) {
    if ($Visual -is [Windows.Window]) { $Visual = [Windows.Media.VisualTreeHelper]::GetChild($Visual, 0) }
    $Visual.UpdateLayout()
    $w = [int]$Visual.ActualWidth; $h = [int]$Visual.ActualHeight
    $rtb = New-Object Windows.Media.Imaging.RenderTargetBitmap $w, $h, 96, 96, ([Windows.Media.PixelFormats]::Pbgra32)
    $rtb.Render($Visual)
    $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder
    $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($rtb))
    $fs = [IO.File]::Create((Join-Path $script:DataDir $Name)); $enc.Save($fs); $fs.Close()
    Write-AppLog "TEST picture saved: $Name"
}
function Test-Check([string]$What, [bool]$Ok, [string]$Detail = '') {
    $script:TestFails += [int](-not $Ok)
    Write-AppLog ("TEST {0}: {1}{2}" -f $(if ($Ok) { 'PASS' } else { 'FAIL' }), $What, $(if ($Detail) { " ($Detail)" } else { '' }))
}
function Show-TestDialog([scriptblock]$Open, [string]$Name, [scriptblock]$Check) {
    <# Opens a dialog, saves a picture of it a moment later, runs Check on it and closes it. #>
    $script:TestShotName = $Name; $script:TestDialogCheck = $Check
    $dt = New-Object Windows.Threading.DispatcherTimer
    $dt.Interval = [TimeSpan]::FromMilliseconds(1200)
    $dt.Add_Tick({
            $this.Stop()
            try {
                $w = @($script:Window.OwnedWindows)[-1]
                Save-TestShot $script:TestShotName $w
                Test-Check "Window opens: $script:TestShotName" $true $w.Title
                if ($script:TestDialogCheck) { & $script:TestDialogCheck $w }
                $w.Close()
            } catch { Test-Check "Window opens: $script:TestShotName" $false $_.Exception.Message }
        })
    $dt.Start()
    $script:TestTimer.Stop()   # (no next step while the dialog is open)
    try { & $Open } catch { $dt.Stop(); Test-Check "Window opens: $Name" $false $_.Exception.Message }
    $script:TestTimer.Start()
}
function New-TestCover([string]$Path) {
    <# A made-up album cover: copper and dusk colours, paper lanterns and the made-up album's name. #>
    Add-Type -AssemblyName System.Drawing
    $bmp = New-Object Drawing.Bitmap 600, 600
    $g = [Drawing.Graphics]::FromImage($bmp); $g.SmoothingMode = 'AntiAlias'; $g.TextRenderingHint = 'AntiAliasGridFit'
    $br = New-Object Drawing.Drawing2D.LinearGradientBrush (New-Object Drawing.Rectangle 0, 0, 600, 600), ([Drawing.Color]::FromArgb(36, 30, 64)), ([Drawing.Color]::FromArgb(196, 110, 60)), 90.0
    $g.FillRectangle($br, 0, 0, 600, 600)
    $rnd = New-Object Random 7
    foreach ($i in 1..9) {
        $x = $rnd.Next(40, 520); $y = $rnd.Next(60, 330); $s = $rnd.Next(30, 70)
        $g.FillEllipse((New-Object Drawing.SolidBrush ([Drawing.Color]::FromArgb(70, 255, 200, 120))), $x - $s * 0.4, $y - $s * 0.4, $s * 1.8, $s * 1.8)
        $g.FillEllipse((New-Object Drawing.SolidBrush ([Drawing.Color]::FromArgb(235, 255, 186, 92))), $x, $y, $s, $s * 1.2)
        $g.DrawLine((New-Object Drawing.Pen ([Drawing.Color]::FromArgb(120, 255, 255, 255)), 2), $x + $s / 2, 0, $x + $s / 2, $y)
    }
    $f1 = New-Object Drawing.Font 'Segoe UI Semibold', 30; $f2 = New-Object Drawing.Font 'Segoe UI', 24
    $g.DrawString('PAPER LANTERNS', $f1, [Drawing.Brushes]::White, 40, 440)
    $g.DrawString('the kite theory', $f2, (New-Object Drawing.SolidBrush ([Drawing.Color]::FromArgb(230, 255, 230, 210))), 44, 506)
    $g.Dispose(); $bmp.Save($Path, [Drawing.Imaging.ImageFormat]::Jpeg); $bmp.Dispose()
}
function Set-FakeQueue {
    <# Made-up titles on the queue at different steps, for the pictures (no programs run for them). #>
    $script:Runner.Items.Clear()
    $rows = @(
        @{ Name = 'Harbour Lights (2019)'; State = 'Ripping'; Percent = 38; Eta = ''; Detail = 'Saving to MKV file' },
        @{ Name = 'Northern Lights (2016)'; State = 'Shrinking'; Percent = 64; Eta = '14 min left'; Detail = 'HandBrake: H.265 MKV 1080p30' },
        @{ Name = 'The Lighthouse Files - S01E02'; State = 'ToShrink'; Percent = 100; Eta = ''; Detail = 'Ripped: title_t02.mkv (1.4 GB)' },
        @{ Name = 'The Quiet Harbour (2008)'; State = 'Done'; Percent = 100; Eta = ''; Detail = 'Saved as D:\Media\Films\The Quiet Harbour (2008)\The Quiet Harbour (2008).mkv' })
    foreach ($r in $rows) {
        $it = New-Object DiscRip.QueueItem
        $it.Id = [guid]::NewGuid().ToString('N').Substring(0, 12); $it.Name = $r.Name; $it.Kind = 'film'; $it.Drive = 'Q:'; $it.DiscKey = 'made-up'; $it.DiscLabel = ''
        $it.Dest = "D:\Media\Films\$($r.Name)\$($r.Name).mkv"; $it.WorkDir = Join-Path $script:DataDir "work\$($it.Id)"; $it.Preset = 'H.265 MKV 1080p30'
        $it.State = $r.State; $it.Percent = $r.Percent; $it.Eta = $r.Eta; $it.Detail = $r.Detail
        if ($r.State -eq 'ToShrink') { $it.Paused = $true }   # (paused, so nothing would try to shrink it)
        $script:Runner.Items.Add($it)
    }
    Update-QueueView
}
function Set-FakeCd {
    <# A made-up ten-track CD and two made-up MusicBrainz versions of it. #>
    $offs = @(150, 18732, 35160, 52905, 69117, 88560, 104772, 121905, 138672, 157452)
    $toc = [DiscRip.Toc]::FromString(((@(1, 10, 176310) + $offs) -join '+'))
    Read-MusicCd 'Q:' $toc
    $titles = 'Glass City', 'Morning Tide', 'Radio Waves', 'Paper Lanterns', 'Night Ferry', 'Copper Sky', 'Slow Signal', 'Harbour Wall', 'Kite Season', 'The Long Way Home'
    $mk = { param($id, $year, $country, $label, $bar, $exact)
        [pscustomobject]@{ Id = $id; Title = 'Paper Lanterns'; Artist = 'The Kite Theory'; Date = $year; Year = $year; Country = $country; Label = $label; Barcode = $bar; Disambiguation = ''
            Format = 'CD'; DiscNo = 1; DiscCount = 1; TrackCount = 10; Exact = $exact
            Tracks = @(for ($i = 0; $i -lt 10; $i++) { [pscustomobject]@{ Number = $i + 1; Title = $titles[$i]; Artist = $(if ($i -eq 4) { 'The Kite Theory feat. Ada Lane' } else { 'The Kite Theory' }); Seconds = 200 } }) } }
    Show-Releases @((& $mk '00000000-0000-4000-8000-000000000001' '1986' 'GB' 'Northern Records' '5000000000017' $true), (& $mk '00000000-0000-4000-8000-000000000002' '1987' 'US' 'Harbour Sound' '' $false))
    $script:UI.TxtGenre.Text = 'Pop'
    $script:UI.TxtDisc.Text = "Music CD in Q:  $script:Dot  10 tracks"
}

$script:Window.Add_ContentRendered({
        $t = New-Object Windows.Threading.DispatcherTimer
        $t.Interval = [TimeSpan]::FromMilliseconds(500)
        $script:TestTimer = $t
        $t.Add_Tick({
                $script:TestStep++
                try {
                    $ui = $script:UI
                    switch ($script:TestStep) {
                        2 {
                            Test-Check 'Title bar shows the version' ($script:Window.Title -eq "$script:AppName v$script:AppVersion") $script:Window.Title
                            Test-Check 'Window icon has every size' ($script:Window.Icon -and $script:Window.Icon.Decoder.Frames.Count -ge 8) "$($script:Window.Icon.Decoder.Frames.Count) frames"
                            Test-Check 'Starts on the Films tab with nothing read' ($ui.PanelFilms.Visibility -eq 'Visible' -and $ui.PanelNoTitles.Visibility -eq 'Visible' -and -not $ui.BtnAddQueue.IsEnabled) ''
                            Test-Check 'The made-up drive is listed' ($ui.CmbDrive.Items.Count -eq 1 -and (Get-Drive) -eq 'Q:') "$($ui.CmbDrive.SelectedItem.Content)"
                            Test-Check 'Queue empty' ($ui.TxtQueueEmpty.Visibility -eq 'Visible') ''
                            Save-TestShot 'shot-start.png'
                            Read-Disc
                            Test-Check 'Read disc with no disc in: says so' ($ui.TxtStatus.Text -like "There's no disc in Q:*" -and $ui.TxtDisc.Text -eq 'No disc in Q:') $ui.TxtStatus.Text
                            Select-Tab 'music'
                            Test-Check 'Music tab: no CD yet' ($ui.PanelMusic.Visibility -eq 'Visible' -and $ui.PanelNoCd.Visibility -eq 'Visible' -and -not $ui.BtnRipCd.IsEnabled) ''
                            Select-Tab 'films'
                        }
                        3 {
                            # A disc going in is noticed and read (with a stand-in for the drive watcher).
                            $real = $script:Watcher
                            $script:FakeKeys = New-Object 'Collections.Generic.Dictionary[string,string]'; $script:FakeKeys['Q:'] = ''
                            $fake = New-Object psobject; $fake | Add-Member -MemberType ScriptMethod -Name Keys -Value { return $script:FakeKeys }
                            $script:Watcher = $fake
                            Watch-Drives
                            $ui.TxtStatus.Text = ''
                            $script:FakeKeys['Q:'] = 'MADE_UP|1234ABCD|1000'
                            Watch-Drives
                            Test-Check 'A disc going in is read straight away' ($ui.TxtStatus.Text -like "There's no disc in Q:*") $ui.TxtStatus.Text
                            $script:Watcher = $real
                        }
                        4 {
                            # A made-up Blu-ray, as MakeMKV would describe it.
                            $script:DiscType = 'bluray'; $script:DiscKey = 'MADE_UP|1234ABCD|1000'; $script:DiscLabel = 'HARBOUR_LIGHTS_BLURAY'; $script:DiscDrive = 'Q:'; $script:DiscIndex = 0
                            $info = [DiscRip.DiscInfo]::Parse([IO.File]::ReadAllText((Join-Path $script:TestDir 'samples\makemkv-info.txt')))
                            Show-Titles $info
                            $ui.TxtFilmName.Text = [DiscRip.Names]::FromLabel($info.Volume)
                            Set-PresetForDisc
                            $ui.TxtDisc.Text = "Blu-ray in Q:  $script:Dot  HARBOUR_LIGHTS_BLURAY"
                            Test-Check 'Four titles listed, main feature ticked' ($ui.GridTitles.Items.Count -eq 4 -and $ui.GridTitles.Items[0].Main -and $ui.GridTitles.Items[0].Picked) ''
                            Test-Check 'Film name from the disc label' ($ui.TxtFilmName.Text -eq 'Harbour Lights') $ui.TxtFilmName.Text
                            Test-Check 'Blu-ray preset picked' ($ui.CmbPreset.SelectedItem -eq 'H.265 MKV 1080p30') "$($ui.CmbPreset.SelectedItem)"
                            Test-Check 'Saved-as preview (no year yet)' ($ui.TxtSaveAs.Text -like 'Saved as D:\Media\Films\Harbour Lights\Harbour Lights.mkv*' -and $ui.BtnAddQueue.IsEnabled) $ui.TxtSaveAs.Text
                            $ui.TxtYear.Text = '19'
                            Test-Check 'A two-figure year is refused' (-not $ui.BtnAddQueue.IsEnabled -and $ui.TxtSaveAs.Text -like '*four figures*') $ui.TxtSaveAs.Text
                            $ui.TxtYear.Text = '2019'
                            $info.Titles[1].Picked = $true
                            Test-Check 'Year and an extra in the preview' ($ui.TxtSaveAs.Text -like 'Saved as D:\Media\Films\Harbour Lights (2019)\Harbour Lights (2019).mkv*1 more title in its Other folder*') $ui.TxtSaveAs.Text
                            $ui.RbTv.IsChecked = $true
                            Test-Check 'TV: Show - S01E01 in the TV folder' ($ui.TxtSaveAs.Text -like 'Saved as D:\Media\TV\Harbour Lights\Season 01\Harbour Lights - S01E01.mkv*as the next episodes*') $ui.TxtSaveAs.Text
                            $ui.RbFilm.IsChecked = $true
                            $clr = $ui.TxtFilmName.Tag
                            Test-Check 'Clear button beside the film name' ($clr -is [Windows.Controls.Button] -and $clr.IsEnabled) ''
                            $clr.RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
                            Test-Check 'Clear empties it (and Add to queue waits for a name)' ($ui.TxtFilmName.Text -eq '' -and -not $ui.BtnAddQueue.IsEnabled -and -not $clr.IsEnabled) ''
                            $ui.TxtFilmName.Text = 'Harbour Lights'
                            Add-ToQueue
                            Test-Check 'Add to queue: the film and the extra' ($script:Runner.Items.Count -eq 2 -and $script:Runner.Items[0].Name -eq 'Harbour Lights (2019)' -and $script:Runner.Items[1].Kind -eq 'extra' -and $script:Runner.Items[0].DriveIndex -eq 0) (($script:Runner.Items | ForEach-Object { "$($_.Name) [$($_.State)]" }) -join '; ')
                            $saved = Get-Content -LiteralPath $script:QueuePath -Raw | ConvertFrom-Json
                            Test-Check 'The queue is saved' (@($saved).Count -eq 2 -and @($saved)[0].Dest -like '*Harbour Lights (2019).mkv') ''
                            $boxes = @('TxtFilmName', 'TxtYear', 'TxtShow', 'TxtSeason', 'TxtEpisode', 'TxtAlbumArtist', 'TxtAlbum', 'TxtCdYear', 'TxtGenre') | Where-Object { -not ($ui[$_].Tag -is [Windows.Controls.Button]) }
                            Test-Check 'Every type-in box has its Clear button' ($boxes.Count -eq 0) ($boxes -join ', ')
                            Set-FakeQueue
                            $info.Titles[1].Picked = $false
                            $ui.BarFilmsMissing.Visibility = 'Collapsed'   # (for the picture: this PC may not have every program)
                            $ui.TxtStatus.Text = 'Found 4 titles on the disc. The main feature is Title 01 (1:52:07, 27.4 GB).'; $ui.TxtStatus.Foreground = Get-Brush 'Good'
                            $ui.LstQueue.SelectedIndex = 1
                        }
                        5 {
                            Test-Check 'Queue buttons for a running title' ($ui.BtnPause.IsEnabled -and $ui.BtnRemove.IsEnabled -and $ui.BtnUp.IsEnabled -and $ui.BtnDown.IsEnabled) ''
                            Test-Check 'Queue counts' ($ui.TxtQueueInfo.Text -eq "3 to do  $script:Dot  1 done" -and $ui.TxtTabFilms.Text -eq 'Films (DVD & Blu-ray)  3') "$($ui.TxtQueueInfo.Text) / $($ui.TxtTabFilms.Text)"
                            $ui.LstQueue.SelectedIndex = -1
                            Save-TestShot 'shot-films.png'
                            Select-Tab 'music'
                            $cover = Join-Path $script:DataDir 'made-up-cover.jpg'
                            New-TestCover $cover
                            Set-FakeCd
                            $script:CoverPath = $cover; $ui.ImgCover.Source = Get-FileImage $cover 600
                        }
                        6 {
                            Test-Check 'Ten tracks from the table of contents' ($ui.GridTracks.Items.Count -eq 10 -and $ui.PanelNoCd.Visibility -eq 'Collapsed') "$($ui.GridTracks.Items.Count)"
                            Test-Check 'Two versions: the picker shows, the first is used' ($ui.BtnVersions.Visibility -eq 'Visible' -and $script:Release.Country -eq 'GB' -and $ui.TxtAlbum.Text -eq 'Paper Lanterns' -and $ui.TxtCdYear.Text -eq '1986' -and $ui.TxtMbInfo.Text -like 'Found on MusicBrainz: 1986, GB, Northern Records*Disc ID *') "$($ui.TxtMbInfo.Text)"
                            Test-Check 'Track names and a guest artist filled in' ($script:Tracks[4].Title -eq 'Night Ferry' -and $script:Tracks[4].Artist -eq 'The Kite Theory feat. Ada Lane') ''
                            Test-Check 'MP3 name preview' ($ui.TxtMusicSaveAs.Text -like '*D:\Media\Music\The Kite Theory\Paper Lanterns\The Kite Theory - Glass City.mp3') $ui.TxtMusicSaveAs.Text
                            $script:Tracks[0].Picked = $false
                            Test-Check 'Unticked tracks are left out' ($ui.TxtMusicSaveAs.Text -like '9 tracks*Morning Tide.mp3') $ui.TxtMusicSaveAs.Text
                            $script:Tracks[0].Picked = $true
                            # For the picture: as if the CD were half ripped.
                            foreach ($i in 0..9) { $script:Tracks[$i].Status = $(if ($i -lt 3) { 'Done' } elseif ($i -eq 3) { 'Reading 63%' } else { 'Waiting' }) }
                            $ui.BarCd.Visibility = 'Visible'; $ui.BarCd.Value = 34
                            $ui.BarMusicMissing.Visibility = 'Collapsed'
                            $ui.TxtStatus.Text = 'Reading track 4 (63%), 34% of the CD done'; $ui.TxtStatus.Foreground = Get-Brush 'Soft'
                        }
                        7 {
                            Save-TestShot 'shot-music.png'
                            foreach ($r in $script:Tracks) { $r.Status = '' }
                            $ui.BarCd.Visibility = 'Collapsed'
                            Show-Releases @()
                            Test-Check 'Not on MusicBrainz: Add to MusicBrainz link' ($ui.TxtMbAdd.Visibility -eq 'Visible' -and "$($ui.LnkMbAdd.NavigateUri)" -like 'https://musicbrainz.org/cdtoc/attach?id=*&tracks=10&toc=1+10+176310+150*') "$($ui.LnkMbAdd.NavigateUri)"
                            Show-NotFound @{ MbError = 'The remote server returned an error: (503) Server Unavailable.'; GnuError = ''; GnuTried = $false }
                            $id = $script:Toc.DiscId()
                            Test-Check 'MusicBrainz busy: Disc ID on its own line, then why and what to do' ($ui.TxtMbInfo.Text -like "Disc ID $id`n`nMusicBrainz couldn't be reached (*(503)*).`n*press Read disc to try again*Tip: put your email in Settings*" -and $ui.TxtMbAdd.Visibility -eq 'Collapsed') $ui.TxtMbInfo.Text
                            $script:LookingUp = $true; $script:WebShared.Note = 'MusicBrainz is busy, trying again (2 of 4)...'
                            Show-LookupNote
                            Test-Check 'While it''s tried again, it says so' ($ui.TxtMbInfo.Text -eq "Disc ID $id`n`nMusicBrainz is busy, trying again (2 of 4)..." -and $ui.TxtStatus.Text -eq $script:WebShared.Note) $ui.TxtMbInfo.Text
                            $script:LookingUp = $false; $script:WebShared.Note = ''; Show-LookupNote
                            Show-NotFound @{ MbError = ''; GnuError = ''; GnuTried = $true }
                            Test-Check 'Not on MusicBrainz or GnuDB' ($ui.TxtMbInfo.Text -like "*doesn't know this CD.`nGnuDB doesn't know it either.*" -and $ui.TxtMbAdd.Visibility -eq 'Visible') $ui.TxtMbInfo.Text
                            $g = ConvertFrom-CddbEntry -Text ([IO.File]::ReadAllText((Join-Path $script:TestDir 'samples\gnudb-read.txt'))) -First 1 -Tracks 10 -Category 'rock'
                            Show-Releases @($g)
                            Test-Check 'Found on GnuDB: details filled in, says where from' ($ui.TxtMbInfo.Text -like 'Found on GnuDB: 1986*Disc ID *GnuDB has no covers*' -and $ui.TxtAlbum.Text -eq 'Paper Lanterns' -and $ui.TxtGenre.Text -eq 'Pop' -and $script:Tracks[1].Title -like 'Morning Tide (A Very Long*') $ui.TxtMbInfo.Text
                            Test-Check 'Music folder set: no Settings link' ($ui.TxtMusicSetLink.Visibility -eq 'Collapsed') ''
                            $keep = $script:Settings.MusicFolder; $script:Settings.MusicFolder = ''; Update-MusicPreview
                            Test-Check 'No Music folder: an Open Settings link under the note' ($ui.TxtMusicSetLink.Visibility -eq 'Visible' -and $ui.TxtMusicSaveAs.Text -eq 'Pick your Music folder in Settings first.') ''
                            $script:Settings.MusicFolder = $keep; Update-MusicPreview
                            Select-Tab 'films'
                            $keep = $script:Settings.FilmsFolder; $script:Settings.FilmsFolder = ''; Update-FilmPreview
                            Test-Check 'No Films folder: an Open Settings link' ($ui.TxtFilmsSetLink.Visibility -eq 'Visible' -and $ui.LnkFilmsSet.Inlines.FirstInline.Text -like '*Films folder') ''
                            $script:Settings.FilmsFolder = $keep; Update-FilmPreview
                            Test-Check 'Films folder set: no link' ($ui.TxtFilmsSetLink.Visibility -eq 'Collapsed') ''
                        }
                        9 { Show-TestDialog { Show-Help } 'shot-help.png' }
                        10 { Show-TestDialog { Show-About -Owner $script:Window } 'shot-about.png' { param($w) Test-Check 'About description matches the README' ($w.FindName('AboutDescription').Text -eq "$script:Description.") } }
                        11 {
                            Show-TestDialog { Show-Settings -Focus 'TxtMusic' } 'shot-settings.png' {
                                param($w)
                                Test-Check 'Settings opened at the Music folder' ($w.FindName('TxtMusic').IsKeyboardFocusWithin) ''
                                Test-Check 'GnuDB email box with its Clear button' ($w.FindName('TxtGnudb').Tag -is [Windows.Controls.Button]) ''
                                Test-Check 'Settings: Cancel before saving' ($w.FindName('BtnClose').Content -eq 'Cancel') ''
                                $w.FindName('BtnSave').RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
                                Test-Check 'Settings stay open after Save, Cancel becomes Close' ($w.IsVisible -and $w.FindName('BtnClose').Content -eq 'Close' -and $w.FindName('TxtSaved').Text -like 'Saved*') "$($w.FindName('TxtSaved').Text)"
                                $w.FindName('TxtGnudb').Text = 'not an email'
                                $w.FindName('BtnSave').RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
                                Test-Check 'A GnuDB email that isn''t one isn''t saved' ($w.FindName('TxtSaved').Text -like 'Not saved: the GnuDB email*' -and -not $script:Settings.GnudbEmail) $w.FindName('TxtSaved').Text
                                $w.FindName('TxtGnudb').Text = 'someone@example.com'
                                $w.FindName('BtnSave').RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
                                Test-Check 'A GnuDB email is saved' ($script:Settings.GnudbEmail -eq 'someone@example.com') "$($script:Settings.GnudbEmail)"
                                Test-Check 'Pattern example in Settings' ($w.FindName('TxtPatternShow').Text -eq 'Such as: D:\Media\Music\The Band\The Album\The Band - The Song.mp3') $w.FindName('TxtPatternShow').Text
                                $script:Runner.MakeMkv = ''; $script:Runner.HandBrake = ''   # (Save looked for the programs again: nothing is to run in this test)
                            }
                        }
                        12 { Show-TestDialog { [void](Show-Setup) } 'shot-setup.png' }
                        13 {
                            $env:DR_TEST_PICK = ''
                            Show-TestDialog { [void](Show-PickList -Title 'Look up on TMDb' -Intro 'Which one is it? (3 matches on The Movie Database)' -Items @(
                                            @{ Main = 'Harbour Lights (2019)'; Sub = ''; Note = 'A made-up film about a lighthouse keeper and the town below.' },
                                            @{ Main = 'Harbour Lights (1951)'; Sub = 'Original title: Les Feux du Port'; Note = 'A made-up older film of the same name.' },
                                            @{ Main = 'Harbour Lights Live'; Sub = ''; Note = '' })) } 'shot-picklist.png'
                        }
                        14 {
                            $env:DR_AUTO_ANSWER = ''
                            Show-TestDialog { [void](Show-AppMessage 'Take Northern Lights (2016) off the queue? It''s shrinking now: that stops, and its work files are deleted.' -YesText 'Remove it' -NoText 'Keep it') } 'shot-message.png'
                        }
                        15 {
                            $script:Runner.Items.Clear(); Save-Queue
                            Write-AppLog ("TEST DONE: {0} failed" -f $script:TestFails)
                            $this.Stop()
                            if ($env:DR_TEST_KEEP -ne '1') { $script:Window.Close() }
                        }
                    }
                } catch { Test-Check "Step $script:TestStep" $false "$($_.Exception.Message) $($_.InvocationInfo.PositionMessage)" }
            })
        $t.Start()
    })
