@echo off
rem Made-up stand-in for MakeMKV's makemkvcon, for tools\Test-Engine.ps1 only (not in the release).
rem Called as: -r --progress=-same --noscan mkv disc:N <title> "<folder>". cmd splits "--progress=-same" at the =,
rem so the title is %7 and the folder %8. Title 9 acts as if the key has run out.
if "%~7"=="9" (
    echo MSG:5021,260,1,"This application version is too old. Please download the latest version or enter a registration key.","x"
    echo MSG:5004,0,0,"Copy complete. 0 titles saved.","x"
    exit /b 0
)
echo PRGT:5018,0,"Saving to MKV file"
echo PRGV:0,16384,65536
echo PRGV:0,32768,65536
for /l %%i in (1,1,60) do >>"%~8\title_t0%~7.mkv" echo made-up film data for title %~7, line %%i of 60
echo PRGV:0,65536,65536
echo MSG:5036,0,1,"Copy complete. 1 titles saved.","x"
exit /b 0
