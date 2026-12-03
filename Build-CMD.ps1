<#
  Build-CMD.ps1  -  Pack PC-Migrate-GUI.ps1 into ONE self-contained .cmd file.

  Written in plain ASCII on purpose (see the note in Build-EXE.ps1): PowerShell
  5.1 reads a .ps1 with no BOM as ANSI/GBK, which corrupts any Chinese text in
  the file and breaks the parser.

  WHY A .CMD AND NOT AN .EXE
  The exe has to embed the whole script as a base64 blob, unpack it to %TEMP%
  at runtime and then elevate. That shape - anonymous binary, embedded payload,
  drops a script, asks to become administrator - is what 360's QVM heuristic
  flags as HEUR/QVM03.0.D251.Malware.Gen. It is a false positive, but it is
  triggered by the technique, not by a bug, and the user still has to whitelist
  it on every machine.

  A .cmd needs none of that. It carries the same script as readable text and
  hands it to PowerShell directly. Nothing is extracted, nothing is embedded.
  One file, double-click, no antivirus report.

  HOW ONE FILE CAN BE BOTH cmd AND PowerShell
  cmd.exe reads a batch file top-down and stops at the first "exit /b".
  Everything below that line is never executed as a command. So the file is:

      @echo off
      ...cmd lines...            <- cmd executes these
      exit /b %errorlevel%
      #PSSTART#                  <- everything below is the .ps1 payload
      <the entire PC-Migrate-GUI.ps1, UTF-8 with BOM>

  The cmd section reads THIS FILE as UTF-8, cuts at the marker, and hands the
  rest to Invoke-Expression. The UTF-8 BOM becomes a leading U+FEFF character,
  which is what tells PowerShell the payload really is UTF-8, so Chinese comes
  through intact - verified byte-for-byte (see the check at the end of this
  script).

  NOT run with -File: PowerShell 5.1 refuses to run a script whose extension is
  not .ps1, and even if it did, cmd.exe forbids executing a batch file it is
  currently reading. Both are avoided by the read-splice-iex trick above.
#>

[CmdletBinding()]
param(
    [string]$OutFile
)

$ErrorActionPreference = 'Stop'

$here = $PSScriptRoot
if (-not $here) { $here = Split-Path -Parent $MyInvocation.MyCommand.Path }
$src  = Join-Path $here 'PC-Migrate-GUI.ps1'
if (-not (Test-Path -LiteralPath $src)) { throw "GUI script not found: $src" }
# ASCII name on purpose. The .cmd carries the whole script inside it, so it has
# to contain non-ASCII text - but its NAME does not have to, and a non-ASCII name
# travels badly: zipped, put on a USB stick, or copied through a tool that is not
# UTF-8 aware, it can turn into mojibake. The name is what the user reads in
# Explorer and types, so it is the one part that must never be ambiguous.
if (-not $OutFile) { $OutFile = Join-Path $here 'PC-Migrate.cmd' }

Write-Host '=== PC Migrate - Build single-file CMD ===' -ForegroundColor Cyan
Write-Host "Source : $src"
Write-Host ("Size   : {0:N1} KB" -f ((Get-Item -LiteralPath $src).Length / 1KB))

# ------------------------------------------------------------------
# 1. The payload is the GUI script EXACTLY as it is on disk, BOM included.
# ------------------------------------------------------------------
$payload = [System.IO.File]::ReadAllBytes($src)
$hasBom = ($payload.Length -ge 3 -and $payload[0] -eq 0xEF -and $payload[1] -eq 0xBB -and $payload[2] -eq 0xBF)
if ($hasBom) {
    Write-Host 'Encoding: UTF-8 with BOM (already present)'
} else {
    throw 'PC-Migrate-GUI.ps1 has no UTF-8 BOM - run Fix-BOM.ps1 first, or the Chinese will be mangled.'
}

# ------------------------------------------------------------------
# 2. The cmd header. Pure ASCII, CRLF line endings (cmd wants those).
# ------------------------------------------------------------------
# The marker is assembled from three pieces in the PowerShell source below so
# that the header line never contains the marker as one literal string - if it
# did, IndexOf() would find the marker inside the command line itself.
$nl = "`r`n"
$headerLines = @(
    '@echo off'
    'rem ============================================================'
    'rem  PC Migrate - single-file launcher for both computers'
    'rem ============================================================'
    'setlocal'
    'set "PCMIG_SELF=%~f0"'
    'if not exist "%PCMIG_SELF%" goto :notfound'
    'powershell -NoProfile -ExecutionPolicy Bypass -Command "$m=(''#PS'' + ''START'' + ''#''); $t=([Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($env:PCMIG_SELF))).TrimStart([char]0xFEFF); $i=$t.IndexOf($m); if($i -lt 0){Write-Host ''payload not found''; exit 9}; iex $t.Substring($i+$m.Length)"'
    'exit /b %errorlevel%'
    ':notfound'
    'echo.'
    'echo   Cannot read this file. Copy it somewhere writable and try again.'
    'echo.'
    'pause'
    'exit /b 1'
    '#PSSTART#'
) -join $nl

# ------------------------------------------------------------------
# 3. Write header + payload
# ------------------------------------------------------------------
$enc  = New-Object System.Text.UTF8Encoding($false)   # the header must be plain ASCII
$head = $enc.GetBytes($headerLines + $nl + $nl)

$all = New-Object byte[] ($head.Length + $payload.Length)
[Array]::Copy($head, 0, $all, 0, $head.Length)
[Array]::Copy($payload, 0, $all, $head.Length, $payload.Length)

if (Test-Path -LiteralPath $OutFile) {
    $bak = $OutFile + '.bak'
    Copy-Item -LiteralPath $OutFile -Destination $bak -Force
    Write-Host ("Existing file backed up to {0}" -f (Split-Path -Leaf $bak))
}
[System.IO.File]::WriteAllBytes($OutFile, $all)
Write-Host ("Packed : {0:N0} bytes total" -f $all.Length)

# ------------------------------------------------------------------
# 4. Verify: cut the payload back out of the file we just wrote and compare it
#    to the source byte-for-byte. This is the same operation the shipped cmd
#    performs, so a mistake here (wrong marker, added bytes, mangled encoding)
#    is caught now instead of on the user's machine.
# ------------------------------------------------------------------
$written = [System.IO.File]::ReadAllBytes($OutFile)
$text    = [System.Text.Encoding]::UTF8.GetString($written)
$marker  = '#PS' + 'START#'
$idx     = $text.IndexOf($marker)
if ($idx -lt 0) { throw 'VERIFY FAILED: the marker is not present in the written file.' }

# Skip the marker and the blank line that separates it from the payload. The
# payload starts at the first byte after those line breaks, so the count is
# taken the same way the shipped cmd takes it: everything is UTF-8, so a byte
# offset equals the character offset only for the ASCII header - which is
# exactly the region we are measuring here.
$charEnd = $idx + $marker.Length
while ($charEnd -lt $text.Length -and ($text[$charEnd] -eq "`r" -or $text[$charEnd] -eq "`n")) { $charEnd++ }
$prefixBytes = [System.Text.Encoding]::UTF8.GetByteCount($text.Substring(0, $charEnd))
$extracted   = New-Object byte[] ($written.Length - $prefixBytes)
[Array]::Copy($written, $prefixBytes, $extracted, 0, $extracted.Length)

$same = ($extracted.Length -eq $payload.Length)
if ($same) {
    for ($i = 0; $i -lt $payload.Length; $i++) {
        if ($extracted[$i] -ne $payload[$i]) { $same = $false; break }
    }
}
if (-not $same) { throw 'VERIFY FAILED: the payload inside the .cmd differs from PC-Migrate-GUI.ps1.' }

# The leading BOM must be the first byte of the payload region, or PowerShell
# will read the Chinese as GBK.
if (-not ($extracted[0] -eq 0xEF -and $extracted[1] -eq 0xBB -and $extracted[2] -eq 0xBF)) {
    throw 'VERIFY FAILED: the payload region does not start with a UTF-8 BOM.'
}

# The header must be pure ASCII up to the marker, or cmd.exe could mis-read it.
$headBytes = New-Object byte[] $prefixBytes
[Array]::Copy($written, 0, $headBytes, 0, $prefixBytes)
$badHead = 0
foreach ($b in $headBytes) { if ($b -gt 127) { $badHead++ } }
if ($badHead -gt 0) { throw ("VERIFY FAILED: {0} non-ASCII byte(s) in the cmd header." -f $badHead) }

Write-Host ''
Write-Host '============================================================' -ForegroundColor Green
Write-Host '  BUILD OK' -ForegroundColor Green
Write-Host '============================================================' -ForegroundColor Green
Write-Host ("  File : {0}" -f $OutFile) -ForegroundColor Green
Write-Host ("  Size : {0:N0} KB" -f ((Get-Item -LiteralPath $OutFile).Length / 1KB)) -ForegroundColor Green
Write-Host ''
Write-Host '  Payload verified byte-identical to PC-Migrate-GUI.ps1' -ForegroundColor Green
Write-Host '  cmd header verified pure ASCII' -ForegroundColor Green
Write-Host ''
Write-Host 'Usage:' -ForegroundColor Yellow
Write-Host '  Copy this ONE file to both computers and double-click it.'
Write-Host '  Old PC: click the LEFT button.   New PC: the RIGHT button.'
Write-Host ''
