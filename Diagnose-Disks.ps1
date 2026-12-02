<#
  Diagnose-Disks.ps1  -  work out why the drive nodes show no folders.

  ASCII-only on purpose: this must run correctly even if the file has no
  UTF-8 BOM. A .ps1 without a BOM is decoded as GBK by PowerShell 5.1 and
  any Chinese text inside would blow up the parser.

  What it does: for every drive letter it reports the drive type, whether
  it is ready, how many sub-folders it can actually enumerate, the names of
  the first few, and the exact error message if enumeration fails.

  If the GUI shows an expand arrow but no folders, this tells you whether
  the disk is simply empty, or whether reading it throws an error.

  Run:  powershell -ExecutionPolicy Bypass -File .\Diagnose-Disks.ps1
#>

param([string]$OutFile)

$ErrorActionPreference = 'Continue'

$script:lines = New-Object System.Collections.Generic.List[string]
function Say([string]$m) {
    Write-Host $m
    $script:lines.Add($m)
}

Say ''
Say '============================================================'
Say '  Drive diagnostic'
Say '============================================================'
Say ("  Computer : " + $env:COMPUTERNAME)
Say ("  User     : " + $env:USERNAME)
Say ("  PSVersion: " + $PSVersionTable.PSVersion.ToString())
Say ("  SystemDrive: " + $env:SystemDrive)
Say ''

try {
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    Say ("  OS       : " + $os.Caption + " build " + $os.BuildNumber)
} catch { }

Say ''
Say '------------------------------------------------------------'
Say '  All drives'
Say '------------------------------------------------------------'
Say ''

$sysDrive = $env:SystemDrive.ToUpper()

foreach ($dv in [System.IO.DriveInfo]::GetDrives()) {
    $letter = $dv.Name.Substring(0, 1).ToUpper()
    $isSys  = ("$letter`:" -eq $sysDrive)

    Say ("[$letter`: ]  type=" + $dv.DriveType + "  ready=" + $dv.IsReady + $(if ($isSys) { '  (SYSTEM DRIVE - skipped by the GUI)' } else { '' }))

    if (-not $dv.IsReady) {
        Say '        not ready - insert media or check the drive'
        Say ''
        continue
    }

    try {
        $total = $dv.TotalSize
        $free  = $dv.AvailableFreeSpace
        Say ("        size=" + [math]::Round($total/1GB,1) + " GB   free=" + [math]::Round($free/1GB,1) + " GB")
    } catch {
        Say ("        size: unavailable (" + $_.Exception.Message + ")")
    }

    $root = "$letter`:\"

    # --- plain method, exactly what the GUI added ---
    $dirs = $null
    $err  = ''
    try {
        $di = [System.IO.DirectoryInfo]::new($root)
        $dirs = @($di.EnumerateDirectories())
    } catch {
        $err = $_.Exception.Message
    }

    if ($err) {
        Say '        EnumerateDirectories FAILED:'
        Say ("          " + $err)
    } else {
        Say ("        sub-folders readable: " + $dirs.Count)
        $shown = 0
        foreach ($d in $dirs) {
            $shown++
            if ($shown -gt 8) { Say ("          ... and " + ($dirs.Count - 8) + " more"); break }
            $attr = 'normal'
            try {
                if (($d.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { $attr = 'REPARSE POINT (skipped)' }
                elseif ($d.Name.StartsWith('.')) { $attr = 'dot-prefixed (skipped)' }
            } catch { $attr = 'attributes unreadable' }
            Say ("          " + $d.Name + "   [" + $attr + "]")
        }
        if ($dirs.Count -eq 0) { Say '          (this drive genuinely has no sub-folders)' }
    }

    # --- the old buggy method, for comparison ---
    $oldErr = ''
    try {
        $di2 = [System.IO.DirectoryInfo]::new("\\?\" + $root)
        $null = @($di2.EnumerateDirectories())
    } catch {
        $oldErr = $_.Exception.Message
    }
    if ($oldErr) {
        Say '        note: the old \\?\ prefix method fails here - that was the bug'
    } else {
        Say '        note: \\?\ prefix happens to work here too'
    }

    Say ''
}

Say '------------------------------------------------------------'
Say '  User profile folders'
Say '------------------------------------------------------------'
Say ''
foreach ($name in @('Desktop','Documents','Downloads','Pictures','Videos','Music')) {
    $p = Join-Path $env:USERPROFILE $name
    if (Test-Path -LiteralPath $p) {
        $n = -1; $e = ''
        try { $n = @([System.IO.DirectoryInfo]::new($p).EnumerateDirectories()).Count } catch { $e = $_.Exception.Message }
        if ($e) { Say ("  " + $name.PadRight(12) + " exists, listing failed: " + $e) }
        else    { Say ("  " + $name.PadRight(12) + " exists, " + $n + " sub-folders") }
    } else {
        Say ("  " + $name.PadRight(12) + " does not exist (redirection?)")
    }
}

Say ''
Say '============================================================'
Say '  Done. Copy this whole output back.'
Say '============================================================'
Say ''

if ($OutFile) { $script:lines -join "`r`n" | Set-Content -LiteralPath $OutFile -Encoding UTF8 }

# also drop it next to the script so it is easy to find
try {
    $side = Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) 'disk-diagnostic.txt'
    $script:lines -join "`r`n" | Set-Content -LiteralPath $side -Encoding UTF8
    Write-Host ("  Saved to: " + $side) -ForegroundColor Cyan
    Write-Host ''
} catch { }

if ($Host.Name -eq 'ConsoleHost' -and -not $env:PCMIGRATE_NOPAUSE) {
    Write-Host 'Press any key to close...'
    try { [void][System.Console]::ReadKey($true) } catch { }
}
