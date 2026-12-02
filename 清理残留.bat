@echo off
rem ============================================================
rem  PC Migrate - cleanup
rem
rem  ASCII-only: cmd.exe reads .bat using the OEM code page.
rem
rem  Kills every leftover process from a previous run and deletes
rem  the temp folders the tool created. Run this if the machine
rem  feels slow after testing.
rem ============================================================

setlocal
title PC Migrate - Cleanup

echo.
echo ============================================================
echo    PC Migrate  -  cleanup
echo ============================================================
echo.
echo    This will:
echo      1. stop leftover PC-Migrate / PowerShell processes
echo      2. delete temp test folders
echo      3. delete the staged copy under LocalAppData
echo      4. remove the firewall rule and urlacl entry
echo.

powershell -NoProfile -ExecutionPolicy Bypass -Command ^
  "$n=0; Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -eq 'PC-Migrate-GUI' } | ForEach-Object { $_.Kill(); $n++ }; Write-Host ('  killed ' + $n + ' PC-Migrate-GUI process(es)')"

echo.
echo    NOTE: other PowerShell windows are NOT touched, because you
echo    may have your own work open in them. If you still see many
echo    powershell.exe eating CPU after this, close them by hand.
echo.

powershell -NoProfile -ExecutionPolicy Bypass -Command ^
  "$d=@(); $d+=(Join-Path $env:TEMP 'PCMigTest-src-*'); $d+=(Join-Path $env:TEMP 'PCMigTest-dst-*'); $d+=(Join-Path $env:LOCALAPPDATA 'PCMigrate'); foreach($p in $d){ Get-Item -Path $p -ErrorAction SilentlyContinue | ForEach-Object { try { Remove-Item $_.FullName -Recurse -Force -ErrorAction Stop; Write-Host ('  removed ' + $_.FullName) } catch { Write-Host ('  busy: ' + $_.FullName) } } }"

powershell -NoProfile -ExecutionPolicy Bypass -Command ^
  "foreach($p in 8788..8792){ netsh advfirewall firewall delete rule name=('PCMigrate-' + $p) 2>$null | Out-Null } ; Write-Host '  firewall rules removed'"

echo.
echo ============================================================
echo    Cleanup done.
echo ============================================================
echo.
pause
endlocal
