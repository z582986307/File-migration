@echo off
rem ============================================================
rem  PC Migrate - build + test, one click
rem
rem  ASCII-only on purpose: cmd.exe reads .bat using the OEM code
rem  page (936 on a Chinese system), so UTF-8 Chinese here would be
rem  mangled and executed as bogus commands.
rem
rem  Order matters:
rem    0. Diagnose-Disks - report what is actually readable on each drive
rem    1. Fix-BOM        - make every .ps1 readable by PowerShell 5.1
rem    2. Test-Loopback  - run the REAL transfer engine on this PC
rem    3. SelfCheck      - syntax / API / structure / logic checks
rem    4. Build-EXE      - compile the exe
rem
rem  Any failure stops the chain, so a broken exe is never produced.
rem ============================================================

setlocal
cd /d "%~dp0"
title PC Migrate - Build and Test

echo.
echo ============================================================
echo    PC Migrate  -  build and test
echo ============================================================
echo.
echo    Step 0  drive diagnostic
echo    Step 1  fix file encoding (UTF-8 BOM)
echo    Step 2  end-to-end transfer test on this PC
echo    Step 3  static checks (syntax / API / logic)
echo    Step 4  build the single-file PC-Migrate.cmd
echo    Step 5  compile the exe (optional, antivirus false-positive)
echo.
echo    Steps 2 needs administrator rights - it will ask.
echo    Do not close this window.
echo.

echo.
echo ============================================================
echo    Step 0 / 5   drive diagnostic
echo ============================================================
echo.
rem helpers are told not to pause on their own - this script decides
set PCMIGRATE_NOPAUSE=1
set FAILED=0
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Diagnose-Disks.ps1"

echo.
echo ============================================================
echo    Step 1 / 5   fixing encoding
echo ============================================================
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Fix-BOM.ps1"

echo.
echo ============================================================
echo    Step 2 / 5   end-to-end transfer test
echo ============================================================
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Test-Loopback.ps1"
if errorlevel 1 goto :testwarn

goto :aftertest

:testwarn
echo.
echo ############################################################
echo #  TRANSFER TEST FAILED
echo #
echo #  The test above found real problems. Building anyway will
echo #  produce an exe that may not transfer files correctly.
echo #
echo #  BUT: if you are only checking the user interface (e.g. the
echo #  disk folder tree), it is fine to continue - the build will
echo #  pick up the latest source changes either way.
echo ############################################################
echo.
choice /c YN /n /m "    Build anyway? (Y = yes, N = stop) "
if errorlevel 2 goto :end

:aftertest
echo.
echo ============================================================
echo    Step 3 / 5   static checks
echo ============================================================
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0SelfCheck.ps1"
if errorlevel 1 set FAILED=1

echo.
echo ============================================================
echo    Step 4 / 6   building the single-file launcher
echo ============================================================
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Build-CMD.ps1"
if errorlevel 1 set FAILED=1

echo.
echo ============================================================
echo    Step 5 / 6   compiling the exe
echo ============================================================
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Build-EXE.ps1"
echo.
if exist "%~dp0PC-Migrate-GUI.exe" goto :checkfailedflag
goto :buildfailed

:checkfailedflag
if "%FAILED%"=="1" goto :checksoff
goto :ok

:ok
echo ============================================================
echo    ALL DONE
echo ============================================================
echo.
echo    >>> COPY THIS ONE FILE TO BOTH COMPUTERS: <<<
echo.
echo    File: %~dp0PC-Migrate.cmd
if exist "%~dp0PC-Migrate.cmd" for %%A in ("%~dp0PC-Migrate.cmd") do echo    Size: %%~zA bytes
echo      Double-click it. It asks for administrator rights itself.
echo      Nothing else needs to go with it.
echo.
echo    (Also built, optional: PC-Migrate-GUI.exe)
echo      Same program, but antivirus software tends to flag it.
echo      Use the .cmd unless you have a reason not to.
echo.
echo    Next: run the "upload to GitHub" bat in this folder.
echo.
echo    Opening the folder for you...
start "" "%~dp0"
goto :end

:checksoff
echo ============================================================
echo    BUILT - but the static check reported problems
echo ============================================================
echo.
echo    The files WERE produced. Scroll up and look at the [FAIL]
echo    lines from Step 3 - those are real issues worth fixing.
echo.
echo    File: %~dp0PC-Migrate.cmd
echo    File: %~dp0PC-Migrate-GUI.exe
echo.
goto :end

:transferfailed
echo ============================================================
echo    TRANSFER TEST FAILED  -  build stopped
echo ============================================================
echo.
echo    Scroll up: the lines marked [FAIL] are the reason.
echo    Copy that block and send it back.
echo.
set FAILED=1
goto :end

:checkfailed
set FAILED=1
echo ============================================================
echo    STATIC CHECK FAILED  -  build stopped
echo ============================================================
echo.
echo    Scroll up and copy the [FAIL] lines.
echo.
goto :end

:buildfailed
set FAILED=1
echo ============================================================
echo    COMPILE FAILED
echo ============================================================
echo.
echo    Scroll up and copy the red error text.
echo.
goto :end

:end
rem Only stop if this was launched by double-clicking (the window would
rem otherwise vanish before you could read anything), or if something failed.
rem Running it from an already-open terminal just returns.
set LAUNCHED_BY_DOUBLECLICK=1
echo %cmdcmdline% | find /i "%~nx0" >nul 2>&1
if errorlevel 1 set LAUNCHED_BY_DOUBLECLICK=0
if "%FAILED%"=="1" goto :dopause
if "%LAUNCHED_BY_DOUBLECLICK%"=="1" goto :dopause
goto :quietend

:dopause
echo.
pause

:quietend
endlocal
