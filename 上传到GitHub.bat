@echo off
rem ============================================================
rem  File-migration - upload to GitHub
rem
rem  ASCII-only on purpose: cmd.exe reads .bat using the OEM code
rem  page, so non-ASCII text here would be mangled and executed as
rem  bogus commands.
rem
rem  Pushes the current state of this folder to
rem     https://github.com/z582986307/File-migration
rem
rem  Run it after the build bat has produced a working build.
rem ============================================================

setlocal
cd /d "%~dp0"
title File-migration - Upload

rem Do not pause inside the PowerShell helpers - this script decides
rem when to stop, so you are not asked to press Enter five times.
set PCMIGRATE_NOPAUSE=1

set REPO=https://github.com/z582986307/File-migration.git
set GITEXE=
set FAILED=0

echo.
echo ============================================================
echo    File-migration  -  upload to GitHub
echo ============================================================
echo.
echo    Target: %REPO%
echo.

rem ---- locate git ------------------------------------------------
rem `where git` only checks PATH. Git for Windows does not always add
rem itself to PATH, so fall back to the usual install locations.
for /f "delims=" %%G in ('where git 2^>nul') do if not defined GITEXE set GITEXE=%%G

if defined GITEXE goto :gitfound

for %%P in (
    "%ProgramFiles%\Git\cmd\git.exe"
    "%ProgramFiles(x86)%\Git\cmd\git.exe"
    "%LOCALAPPDATA%\Programs\Git\cmd\git.exe"
    "%USERPROFILE%\scoop\shims\git.exe"
    "%ProgramFiles%\Git\bin\git.exe"
    "%ProgramData%\chocolatey\bin\git.exe"
) do (
    if not defined GITEXE if exist %%P set GITEXE=%%~P
)

:gitfound
if not defined GITEXE goto :nogit

echo    Using git: %GITEXE%
"%GITEXE%" --version

rem ---- the repository itself ------------------------------------
rem Everything below has to happen INSIDE a repository: `git config`
rem without --global fails with "not in a git directory" until the
rem folder has been initialised, so the init comes first.
if exist ".git" goto :checkremote

:init
echo.
echo    First run - initialising the local repository...
echo.
"%GITEXE%" init
if errorlevel 1 goto :initfailed
"%GITEXE%" remote add origin %REPO%
"%GITEXE%" branch -M main
echo.

:checkremote
rem A folder that was initialised by something else may have no
rem remote yet, which makes the push fail with
rem "'origin' does not appear to be a git repository".
"%GITEXE%" remote get-url origin >nul 2>&1
if not errorlevel 1 goto :identity
echo.
echo    This repository has no "origin" remote yet - adding it.
"%GITEXE%" remote add origin %REPO%
echo.

:identity
rem A commit carries a name and an email. With neither, `git commit`
rem fails outright, and what it prints does not say so plainly -
rem which is why a missing identity so often shows up as a
rem confusing "push failed". Set a placeholder for THIS FOLDER
rem only when there is none, so the upload still works.
"%GITEXE%" config user.name >nul 2>&1
if not errorlevel 1 goto :identityname
"%GITEXE%" config user.name "PC-Migrate"
echo    No git identity in this folder yet - set a placeholder for
echo    THIS FOLDER ONLY. Your global git config was not touched.
echo.

:identityname
"%GITEXE%" config user.email >nul 2>&1
if not errorlevel 1 goto :identitydone
"%GITEXE%" config user.email "pcmigrate@localhost"

:identitydone
for /f "delims=" %%N in ('"%GITEXE%" config user.name 2^>nul') do set GITNAME=%%N
for /f "delims=" %%E in ('"%GITEXE%" config user.email 2^>nul') do set GITMAIL=%%E
echo    Commit identity: %GITNAME% ^<%GITMAIL%^>
echo    To use your own, run these two lines in this folder once:
echo      git config user.name  "Your Name"
echo      git config user.email "you@example.com"
echo.

:normal
rem The remote branch is called main. A repository created earlier,
rem or by another tool, may still sit on master, and pushing a
rem branch name that does not exist here fails with
rem "src refspec main does not match any". Renaming is a no-op once
rem the branch already is main.
"%GITEXE%" branch -M main >nul 2>&1

echo    Staging changes...
"%GITEXE%" add -A

echo.
echo    Files to upload:
"%GITEXE%" status --short
echo.

"%GITEXE%" diff --cached --quiet
if not errorlevel 1 goto :nothing

echo    Committing...
"%GITEXE%" commit -m "update: %DATE% %TIME%"
if errorlevel 1 goto :commitfailed

echo.
echo    Pushing to GitHub...
"%GITEXE%" push -u origin main
if errorlevel 1 goto :pushfailed

echo.
echo ============================================================
echo    DONE - pushed to GitHub
echo ============================================================
echo.
echo    https://github.com/z582986307/File-migration
echo.
goto :end

:nothing
echo    Nothing changed since the last upload. Nothing to do.
goto :end

:nogit
set FAILED=1
echo ============================================================
echo    Git was not found
echo ============================================================
echo.
echo    Checked PATH and these locations:
echo      %ProgramFiles%\Git\cmd\git.exe
echo      %ProgramFiles(x86)%\Git\cmd\git.exe
echo      %LOCALAPPDATA%\Programs\Git\cmd\git.exe
echo      %USERPROFILE%\scoop\shims\git.exe
echo.
echo    If git IS installed somewhere else, paste its full path here:
echo.
set /p GITEXE=    Path to git.exe:
if not defined GITEXE goto :end
if not exist "%GITEXE%" goto :nogit

echo.
echo    Using: %GITEXE%
"%GITEXE%" --version
echo.
echo    Re-run this script now - it will remember nothing, so you will
echo    have to paste the path again. To avoid that, add its folder to
echo    your PATH:
echo      setx PATH "%%PATH%%;%GITEXE:\git.exe=%"
echo.
goto :end

:initfailed
set FAILED=1
echo ============================================================
echo    COULD NOT CREATE THE REPOSITORY
echo ============================================================
echo.
echo    `git init` failed. Look at the message git printed just
echo    above - that is the real reason.
echo.
goto :end

:commitfailed
set FAILED=1
echo ============================================================
echo    COMMIT FAILED
echo ============================================================
echo.
echo    Git refused to make the commit. Look at the message git
echo    printed just above this block - that is the real reason.
echo    The usual ones:
echo      - git does not know your name / email
echo      - a file in this folder is locked by another program
echo.
goto :end

:pushfailed
set FAILED=1
echo ============================================================
echo    PUSH FAILED
echo ============================================================
echo.
echo    Common causes:
echo      - you have not signed in to GitHub yet
echo      - the remote branch has commits you do not have locally
echo.
echo    Try:
echo      git pull --rebase origin main
echo      git push -u origin main
echo.
echo    If it asks for a password, GitHub needs a token, not your
echo    account password. Create one at:
echo      https://github.com/settings/tokens
echo    (scopes needed: repo)
echo.
goto :end

:end
rem Only hold the window open if it was launched by double-clicking
rem (otherwise it would vanish before you could read anything), or if
rem something failed. Run from an open terminal, it just returns.
set DOUBLECLICK=1
echo %cmdcmdline% | find /i "%~nx0" >nul 2>&1
if errorlevel 1 set DOUBLECLICK=0
if "%FAILED%"=="1" goto :dopause
if "%DOUBLECLICK%"=="1" goto :dopause
goto :quietend

:dopause
echo.
pause

:quietend
endlocal
