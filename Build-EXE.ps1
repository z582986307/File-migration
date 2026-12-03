<#
  Build-EXE.ps1  -  Compile PC-Migrate-GUI.ps1 into a standalone exe.

  This script is written in plain ASCII on purpose.
  PowerShell 5.1 reads .ps1 files as ANSI (GBK on a Chinese system) when the
  file has no UTF-8 BOM, which corrupts any non-ASCII text in the file and
  breaks the parser. Keeping this file ASCII-only makes it run correctly
  no matter which encoding it is saved in.

  The GUI script itself IS full of Chinese, so when it gets embedded below
  it is re-encoded to UTF-8 *with* BOM. That way PowerShell reads it back
  correctly at runtime and the interface shows proper Chinese.

  No downloads, no modules, no internet needed - just the .NET compiler
  that ships with Windows.
#>

[CmdletBinding()]
param(
    [string]$OutFile,
    [switch]$KeepSource
)

$ErrorActionPreference = 'Stop'

$here = $PSScriptRoot
if (-not $here) { $here = Split-Path -Parent $MyInvocation.MyCommand.Path }
$src  = Join-Path $here 'PC-Migrate-GUI.ps1'
if (-not (Test-Path -LiteralPath $src)) { throw "GUI script not found: $src" }
if (-not $OutFile) { $OutFile = Join-Path $here 'PC-Migrate-GUI.exe' }

Write-Host '=== PC Migrate - Build EXE ===' -ForegroundColor Cyan
Write-Host "Source : $src"
Write-Host ("Size   : {0:N1} KB" -f ((Get-Item $src).Length / 1KB))

# ------------------------------------------------------------------
# 1. Read the GUI script and make sure it carries a UTF-8 BOM
#    (so PowerShell 5.1 decodes the Chinese text correctly at runtime)
# ------------------------------------------------------------------
$raw = [System.IO.File]::ReadAllBytes($src)
$hasBom = ($raw.Length -ge 3 -and $raw[0] -eq 0xEF -and $raw[1] -eq 0xBB -and $raw[2] -eq 0xBF)
if ($hasBom) {
    $payload = $raw
    Write-Host 'Encoding: UTF-8 with BOM (already present)'
} else {
    $payload = New-Object byte[] ($raw.Length + 3)
    $payload[0] = 0xEF; $payload[1] = 0xBB; $payload[2] = 0xBF
    [Array]::Copy($raw, 0, $payload, 3, $raw.Length)
    Write-Host 'Encoding: UTF-8 with BOM (added automatically)'
    # Repair the source file too, so that double-clicking the .ps1 directly
    # also works (PowerShell 5.1 would otherwise decode it as ANSI/GBK and
    # the Chinese interface text would come out as garbage).
    try {
        Copy-Item -LiteralPath $src -Destination ($src + '.bak') -Force -ErrorAction SilentlyContinue
        [System.IO.File]::WriteAllBytes($src, $payload)
        Write-Host 'Source file re-saved with BOM (backup kept as .ps1.bak)'
    } catch {
        Write-Host 'Could not update the source file (harmless - the exe is still built correctly).'
    }
}

$b64 = [Convert]::ToBase64String($payload)
Write-Host ("Packed : {0:N0} characters" -f $b64.Length)

# ------------------------------------------------------------------
# 2. Build the tiny C# launcher
#    Single-quoted here-string, so PowerShell leaves the C# alone.
#    C# 5 syntax only (that is what the .NET Framework compiler accepts).
# ------------------------------------------------------------------
$cs = @'
using System;
using System.IO;
using System.Diagnostics;
using System.Reflection;

// Give the binary a real identity. An exe with no company/product/version
// information looks anonymous, and "anonymous self-extracting launcher that
// drops a .ps1 and starts PowerShell" is exactly the shape heuristics flag.
// Version info does not make a file trusted, but it does stop the "no publisher
// and no metadata at all" pattern, and it lets the user recognise the program
// in the whitelist dialogs.
[assembly: AssemblyTitle("PC-Migrate-GUI")]
[assembly: AssemblyProduct("PC Migrate")]
[assembly: AssemblyDescription("PC Migrate - transfer files between two Windows PCs over the LAN")]
[assembly: AssemblyCompany("PC Migrate")]
[assembly: AssemblyCopyright("PC Migrate")]
[assembly: AssemblyVersion("1.2.0.0")]
[assembly: AssemblyFileVersion("1.2.0.0")]

class PCMigrateLauncher
{
    const string B64 = "___B64_PLACEHOLDER___";
    const string TMPNAME = "PC-Migrate-GUI.ps1";

    [STAThread]
    static void Main()
    {
        string script = Path.Combine(Path.GetTempPath(), TMPNAME);

        try
        {
            byte[] data = Convert.FromBase64String(B64);
            File.WriteAllBytes(script, data);
        }
        catch (Exception ex)
        {
            Fail("Could not unpack the program to the temp folder:" + Environment.NewLine + ex.Message);
            return;
        }

        string ps = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.System),
            "WindowsPowerShell\\v1.0\\powershell.exe");
        if (!File.Exists(ps)) { ps = "powershell.exe"; }

        string args = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + script + "\"";
        try
        {
            ProcessStartInfo psi = new ProcessStartInfo(ps, args);
            psi.UseShellExecute = true;
            psi.Verb = "runas";
            psi.WindowStyle = ProcessWindowStyle.Hidden;
            Process.Start(psi);
        }
        catch (Exception ex)
        {
            Fail("Failed to start (did you cancel the UAC prompt?):" + Environment.NewLine + ex.Message);
        }
    }

    static void Fail(string msg)
    {
        try
        {
            System.Windows.Forms.MessageBox.Show(msg, "PC Migrate");
        }
        catch
        {
            try { File.WriteAllText(Path.Combine(Path.GetTempPath(), "pcmigrate-error.txt"), msg); } catch { }
        }
    }
}
'@

$cs = $cs.Replace('___B64_PLACEHOLDER___', $b64)

$csFile = Join-Path ([System.IO.Path]::GetTempPath()) 'pcmigrate-launcher.cs'
[System.IO.File]::WriteAllText($csFile, $cs, [System.Text.Encoding]::UTF8)
Write-Host "C# src : $csFile"

# ------------------------------------------------------------------
# 3. Compile
# ------------------------------------------------------------------
if (Test-Path -LiteralPath $OutFile) { Remove-Item -LiteralPath $OutFile -Force }

$refs = @(
    'System.dll'
    'System.Core.dll'
    'System.Windows.Forms.dll'
    'System.Drawing.dll'
)

Write-Host 'Compiling...'
try {
    Add-Type -TypeDefinition $cs -Language CSharp -OutputAssembly $OutFile `
        -OutputType WindowsApplication -ReferencedAssemblies $refs -ErrorAction Stop
} catch {
    Write-Host ''
    Write-Host 'COMPILE FAILED' -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red
    Write-Host ''
    Write-Host 'If you are running this in PowerShell 7, retry with the' -ForegroundColor Yellow
    Write-Host 'built-in Windows PowerShell 5.1 instead (PowerShell 7 uses' -ForegroundColor Yellow
    Write-Host 'a different compiler).' -ForegroundColor Yellow
    throw
}

if (-not $KeepSource) { Remove-Item -LiteralPath $csFile -Force -ErrorAction SilentlyContinue }

# ------------------------------------------------------------------
# 4. Result
# ------------------------------------------------------------------
if (-not (Test-Path -LiteralPath $OutFile)) { throw 'Compiler finished but no output file was produced.' }

$kb = (Get-Item $OutFile).Length / 1KB
Write-Host ''
Write-Host '============================================================' -ForegroundColor Green
Write-Host '  BUILD OK' -ForegroundColor Green
Write-Host '============================================================' -ForegroundColor Green
Write-Host ("  File : {0}" -f $OutFile) -ForegroundColor Green
Write-Host ("  Size : {0:N0} KB" -f $kb) -ForegroundColor Green
Write-Host ''
Write-Host 'Usage:' -ForegroundColor Yellow
Write-Host '  Copy this single exe to both computers and double-click it.'
Write-Host '  Old PC: click the LEFT button.'
Write-Host '  New PC: click the RIGHT button.'
Write-Host ''
Write-Host 'Note:' -ForegroundColor Yellow
Write-Host '  First launch may show "Unknown publisher" from SmartScreen.'
Write-Host '  Choose "More info" then "Run anyway" - that is normal for'
Write-Host '  an unsigned exe.'
Write-Host ''
