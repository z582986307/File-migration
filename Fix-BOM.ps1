<#
  Fix-BOM.ps1  -  add a UTF-8 BOM to every .ps1 in this folder.

  ASCII-only on purpose. Windows PowerShell 5.1 decodes a .ps1 using the
  system ANSI code page (GBK on a Chinese system) when the file has no BOM.
  Chinese text then turns into garbage and takes the parser down with it.

  Run this first; it is safe to run repeatedly.
#>

param([string]$Dir)

$ErrorActionPreference = 'Continue'
if (-not $Dir) {
    $Dir = $PSScriptRoot
    if (-not $Dir) { $Dir = Split-Path -Parent $MyInvocation.MyCommand.Path }
}

Write-Host ''
Write-Host '  Fixing UTF-8 BOM on PowerShell scripts in:'
Write-Host ("    " + $Dir)

$fixed = 0
$ok    = 0
$skipped = 0

Get-ChildItem -LiteralPath $Dir -Filter '*.ps1' -File -ErrorAction SilentlyContinue | ForEach-Object {
    $name = $_.Name
    try {
        $b = [System.IO.File]::ReadAllBytes($_.FullName)
    } catch {
        Write-Host ("    [SKIP] " + $name + " (cannot read)")
        $script:skipped++
        return
    }
    $hasBom = ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF)
    if ($hasBom) {
        Write-Host ("    [ok]   " + $name)
        $ok++
        return
    }
    # only bother if the file actually contains non-ASCII bytes
    $nonAscii = $false
    foreach ($x in $b) { if ($x -gt 0x7F) { $nonAscii = $true; break } }
    if (-not $nonAscii) {
        Write-Host ("    [ascii] " + $name + " - no BOM needed")
        $ok++
        return
    }
    try {
        $new = New-Object byte[] ($b.Length + 3)
        $new[0] = 0xEF; $new[1] = 0xBB; $new[2] = 0xBF
        [Array]::Copy($b, 0, $new, 3, $b.Length)
        Copy-Item -LiteralPath $_.FullName -Destination ($_.FullName + '.bak') -Force
        [System.IO.File]::WriteAllBytes($_.FullName, $new)
        Write-Host ("    [FIXED] " + $name + " - BOM added, backup .bak")
        $fixed++
    } catch {
        Write-Host ("    [FAIL] " + $name + " - " + $_.Exception.Message)
        $script:skipped++
    }
}

Write-Host ''
Write-Host ("  Result: {0} fixed, {1} already ok, {2} skipped" -f $fixed, $ok, $skipped)
Write-Host ''
exit $skipped
