@echo off
rem Made-up stand-in for HandBrakeCLI, for tools\Test-Engine.ps1 only (not in the release).
rem Called as: -i "<in>" -o "<out>" --preset "<preset>" [--all-audio --all-subtitles]. Copies in to out.
echo Encoding: task 1 of 1, 25.00 %% (100.00 fps, avg 100.00 fps, ETA 00h01m00s)
echo Encoding: task 1 of 1, 75.00 %% (100.00 fps, avg 100.00 fps, ETA 00h00m20s)
copy /y "%~2" "%~4" >nul
echo Encode done!
exit /b 0
