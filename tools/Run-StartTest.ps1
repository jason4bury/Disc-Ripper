<#
    Starts Disc Ripper with tools\Test-Start.ps1 in a made-up data folder (no disc and no real drive needed),
    once in the light look and once in the dark, and prints the TEST lines from its log.
    -Pictures copies the main window pictures to docs\screenshots (and -CopyTo, such as E:\Downloads).
    Not in the release.
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'A console test: coloured pass and fail lines')]
param([switch]$Pictures, [string]$CopyTo = '', [switch]$Keep)
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$app = Join-Path (Split-Path -Parent $here) 'src\Disc-Ripper.ps1'
$failed = 0
foreach ($look in 'Light', 'Dark') {
    $data = Join-Path ([IO.Path]::GetTempPath()) ("DiscRipperStart-$look-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
    New-Item -ItemType Directory -Path $data | Out-Null
    # Made-up folders (nothing is written to them: nothing is ripped).
    [ordered]@{ FilmsFolder = 'D:\Media\Films'; TvFolder = 'D:\Media\TV'; MusicFolder = 'D:\Media\Music'; WorkFolder = (Join-Path $data 'work')
        SetupDone = $true; AutoRead = $true; Look = $look } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $data 'settings.json') -Encoding UTF8
    $env:DR_DATA_DIR = $data; $env:DR_SELFTEST = Join-Path $here 'Test-Start.ps1'; $env:DR_TEST_DRIVES = 'Q:'; $env:DR_OFFLINE = '1'
    $env:DR_AUTO_ANSWER = 'yes'; $env:DR_TEST_PICK = '0'; $env:DR_LOOK = $look; $env:DR_NO_TOOLS = ''; $env:DR_TEST_KEEP = $(if ($Keep) { '1' } else { '' })
    Write-Host "Disc Ripper start test ($look)" -ForegroundColor Cyan
    $p = Start-Process powershell.exe -ArgumentList '-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-File', "`"$app`"" -PassThru
    if (-not $p.WaitForExit(180000)) { Stop-Process -Id $p.Id -Force; Write-Host '  FAIL  It did not finish in 3 minutes' -ForegroundColor Red; $failed++ }
    $log = Join-Path $data 'Disc Ripper.log'
    $lines = if (Test-Path -LiteralPath $log) { @(Get-Content -LiteralPath $log -Encoding UTF8 | Where-Object { $_ -match '  TEST (PASS|FAIL|DONE)' }) } else { @() }
    foreach ($l in $lines) {
        $t = ($l -split '  TEST ', 2)[1]
        Write-Host "  $t" -ForegroundColor $(if ($t -like 'FAIL*') { 'Red' } elseif ($t -like 'DONE*') { 'Cyan' } else { 'Green' })
    }
    $done = $lines | Where-Object { $_ -match 'TEST DONE: (\d+) failed' } | Select-Object -Last 1
    if (-not $done) { Write-Host '  FAIL  The test did not reach its end' -ForegroundColor Red; $failed++; if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log -Tail 15 } }
    elseif ($done -match 'DONE: (\d+)') { $failed += [int]$Matches[1] }
    if ($Pictures) {
        $shots = Join-Path (Split-Path -Parent $here) 'docs\screenshots'
        $low = $look.ToLower()
        foreach ($s in 'films', 'music') { Copy-Item -LiteralPath (Join-Path $data "shot-$s.png") -Destination (Join-Path $shots "$s-$low.png") -Force }
        # (not Settings: it shows this PC's own folders)
        if ($CopyTo) { Copy-Item -LiteralPath (Join-Path $data 'shot-films.png') -Destination (Join-Path $CopyTo "Disc-Ripper-$low.png") -Force }
    }
    Write-Host "  (pictures and log in $data)"
}
foreach ($v in 'DR_DATA_DIR', 'DR_SELFTEST', 'DR_TEST_DRIVES', 'DR_OFFLINE', 'DR_AUTO_ANSWER', 'DR_TEST_PICK', 'DR_LOOK', 'DR_NO_TOOLS', 'DR_TEST_KEEP') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
Write-Host $(if ($failed) { "$failed failed" } else { 'All passed' }) -ForegroundColor $(if ($failed) { 'Red' } else { 'Green' })
exit $failed
