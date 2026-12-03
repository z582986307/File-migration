@echo off
rem ============================================================
rem  PC Migrate - launcher
rem
rem  ASCII-only on purpose: cmd.exe reads .bat/.cmd using the OEM
rem  code page, so non-ASCII here would be mangled and executed
rem  as bogus commands.
rem
rem  WHY THIS EXISTS
rem  The .exe build is a self-extracting launcher: it carries the
rem  whole script as a base64 blob, writes it to %TEMP% and starts
rem  an elevated PowerShell. That shape - anonymous binary,
rem  embedded payload, drops a script, asks to become administrator
rem  - is what 360's QVM heuristic flags as
rem  HEUR/QVM03.0.D251.Malware.Gen. It is a false positive, but it
rem  is a false positive triggered by the technique, not by a bug.
rem
rem  This launcher does none of that. It runs the plain .ps1 sitting
rem  next to it. Nothing is extracted, nothing is embedded, and the
rem  file itself is readable text.
rem
rem  Keep PC-Migrate-GUI.ps1 in the same folder as this file.
rem ============================================================

setlocal
cd /d "%~dp0"
title PC Migrate

set "SCRIPT=%~dp0PC-Migrate-GUI.ps1"

if not exist "%SCRIPT%" (
    echo.
    echo   Cannot find PC-Migrate-GUI.ps1 next to this file.
    echo.
    echo   This launcher and PC-Migrate-GUI.ps1 must stay in the
    echo   same folder. Copy the whole folder to both computers.
    echo.
    pause
    exit /b 1
)

rem -NoProfile   : no user profile scripts, so nothing else runs
rem -ExecutionPolicy Bypass : the .ps1 is unsigned; without this a
rem                  machine with a restrictive policy refuses it.
rem The script elevates itself, so no "runas" is needed here.
powershell -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"

rem Only reached if the script exits immediately (e.g. the user
rem cancelled the UAC prompt). Keep the window so the reason stays
rem readable instead of flashing away.
if errorlevel 1 (
    echo.
    echo   The program exited with an error. Read the message above.
    echo.
    pause
)
endlocal
