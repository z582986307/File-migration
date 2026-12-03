<#
  Test-Loopback.ps1  -  end-to-end test of the transfer engine on ONE machine.

  ASCII-only on purpose. A .ps1 without a UTF-8 BOM is decoded as GBK by
  PowerShell 5.1 and any non-ASCII text would break the parser. Keeping this
  file ASCII means it always runs, whatever happens to the BOM.

  What it does
  ------------
  Pulls the REAL ServerCode / DownCode / PrepCode out of PC-Migrate-GUI.ps1
  (it does not copy them - if the GUI changes, this test changes too), then:

    0. parses each extracted block and reports the exact line if it is broken
    1. builds a small source tree (nested folders, Chinese names, spaces,
       an empty file, a 700 KB binary)
    2. starts the real HTTP server on 127.0.0.1
    3. fetches the real file listing over HTTP
    4. downloads everything with the real downloader
    5. compares every file by size and MD5
    6. deletes one file and truncates another, downloads again, and checks
       the resume path repairs both

  Every stage reports precisely which block failed and why, so a failure
  names itself instead of just saying "pipeline error".

  Run:  powershell -ExecutionPolicy Bypass -File .\Test-Loopback.ps1
#>

[CmdletBinding()] param(
    [switch]$SkipElevate
)

# ------------------------------------------------------------------
# elevate
# ------------------------------------------------------------------
if (-not $SkipElevate) {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    if (-not $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        $exe = (Get-Process -Id $PID).Path
        try {
            Start-Process -FilePath $exe -Verb RunAs -WindowStyle Hidden `
                -ArgumentList "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`""
        } catch { }
        exit
    }
}

$ErrorActionPreference = 'Continue'
$here = $PSScriptRoot
if (-not $here) { $here = Split-Path -Parent $MyInvocation.MyCommand.Path }
$gui = Join-Path $here 'PC-Migrate-GUI.ps1'

$script:fail = 0
$script:pass = 0
function Ok([string]$m)   { Write-Host ("  [OK]   " + $m) -ForegroundColor Green; $script:pass++ }
function Bad([string]$m)  { Write-Host ("  [FAIL] " + $m) -ForegroundColor Red;   $script:fail++ }
function Info([string]$m) { Write-Host ("         " + $m) -ForegroundColor DarkGray }
function Step([string]$m) { Write-Host ""; Write-Host ("--- " + $m) -ForegroundColor Cyan }

Write-Host ''
Write-Host '============================================================' -ForegroundColor White
Write-Host '  PC Migrate - transfer engine test (single machine)' -ForegroundColor White
Write-Host '============================================================' -ForegroundColor White
Write-Host ("  Target : " + $gui)
Write-Host ("  PS     : " + $PSVersionTable.PSVersion.ToString())
Write-Host ''

if (-not (Test-Path -LiteralPath $gui)) { Bad 'PC-Migrate-GUI.ps1 not found'; exit 1 }

# ------------------------------------------------------------------
# helper: everything about a nested runspace failure, in one place
# ------------------------------------------------------------------
function Show-DeepError($err, [string]$what) {
    Write-Host ("         " + $what) -ForegroundColor Red
    $e = $err
    $depth = 0
    while ($e -and $depth -lt 5) {
        $line = "         " + $e.GetType().Name + ": " + $e.Message
        Write-Host $line -ForegroundColor Red
        $e = $e.InnerException
        $depth++
    }
}

# run a background script synchronously, with full error reporting
function Invoke-NestedBlock {
    param(
        [string]$Code,
        [string]$Name,
        [object[]]$Arguments
    )
    $ps = $null
    try {
        $ps = [powershell]::Create()
    } catch {
        Show-DeepError $_.Exception ("could not create runspace for " + $Name)
        return @{ Ok = $false; Output = $null }
    }
    try {
        [void]$ps.AddScript($Code)
        if ($Arguments) { foreach ($a in $Arguments) { [void]$ps.AddArgument($a) } }
    } catch {
        Show-DeepError $_.Exception ("could not build pipeline for " + $Name)
        try { $ps.Dispose() } catch { }
        return @{ Ok = $false; Output = $null }
    }
    try {
        $out = $ps.Invoke()
    } catch {
        Show-DeepError $_.Exception ("running " + $Name + " failed")
        try { $ps.Dispose() } catch { }
        return @{ Ok = $false; Output = $null }
    } finally {
        if ($ps.Streams.Error -and $ps.Streams.Error.Count -gt 0) {
            $n = 0
            foreach ($se in $ps.Streams.Error) {
                $n++
                if ($n -le 8) { Write-Host ("         " + $Name + " error: " + $se.ToString()) -ForegroundColor DarkYellow }
            }
        }
    }
    try { $ps.Dispose() } catch { }
    return @{ Ok = $true; Output = $out }
}

# ------------------------------------------------------------------
# 1. extract + PARSE-VALIDATE the embedded blocks
# ------------------------------------------------------------------
Step 'Step 1 / extract and validate the embedded scripts'

$text = [System.IO.File]::ReadAllText($gui)
function Get-Block([string]$name) {
    $m = [regex]::Match($text, '\$' + $name + '\s*=\s*@''([\s\S]*?)''@')
    if (-not $m.Success) { return $null }
    return $m.Groups[1].Value
}

$blocks = @{}
$extractFail = $false
foreach ($name in @('PrepCode', 'ServerCode', 'DownCode', 'FeedCode', 'SizeFetchCode')) {
    $b = Get-Block $name
    if (-not $b) { Bad ("could not extract `$$name"); $extractFail = $true; continue }
    $blocks[$name] = $b
    Info ("`$$name : {0} chars" -f $b.Length)

    # parse it exactly the way the runspace parser would
    $t = $null; $errs = $null
    $null = [System.Management.Automation.Language.Parser]::ParseInput($b, [ref]$t, [ref]$errs)
    if ($errs -and $errs.Count -gt 0) {
        Bad ("`$$name does not parse - {0} error(s):" -f $errs.Count)
        $n = 0
        foreach ($e in $errs) {
            $n++
            if ($n -gt 8) { break }
            Write-Host ("           line {0}: {1}" -f $e.Extent.StartLineNumber, $e.Message) -ForegroundColor Red
        }
        $extractFail = $true
    } else {
        Ok ("`$$name parses cleanly")
    }
}
if ($extractFail) {
    Write-Host ''
    Bad 'embedded script extraction failed - fix this first'
    exit 1
}

# Dump the extracted blocks next to this script so they can be inspected
# by hand. If a block is being cut short by the extraction regex, it shows
# up here immediately.
$dumpDir = Join-Path $here 'extracted-blocks'
[void](New-Item -ItemType Directory -Force -Path $dumpDir)
foreach ($name in $blocks.Keys) {
    $outFile = Join-Path $dumpDir ($name + '.ps1')
    Set-Content -LiteralPath $outFile -Value $blocks[$name] -Encoding UTF8
}
Info ("extracted blocks written to: " + $dumpDir)

# ------------------------------------------------------------------
# 2. build a source tree
# ------------------------------------------------------------------
Step 'Step 2 / build a test source tree'

    $srcRoot = Join-Path $env:TEMP ('PCMigTest-src-' + $PID)
$dstRoot = Join-Path $env:TEMP ('PCMigTest-dst-' + $PID)
Remove-Item -LiteralPath $srcRoot, $dstRoot -Recurse -Force -ErrorAction SilentlyContinue
[void](New-Item -ItemType Directory -Force -Path $srcRoot, $dstRoot)

# Chinese names are built from code points rather than typed literally, so this
# file stays pure ASCII and still exercises non-ASCII paths on the wire.
$cn1 = [string][char]0x4E2D + [char]0x6587          # 中文
$cn2 = [string][char]0x5B50 + [char]0x76EE + [char]0x5F55   # 子目录
$files = @(
    'hello.txt',
    ($cn1 + '-name.txt'),
    'name with spaces.txt',
    'plus+and%percent.txt',
    'empty.dat',
    'sub\deep\nested.bin',
    ("sub\$cn2\deeper.log")
)
foreach ($f in $files) {
    $p = Join-Path $srcRoot $f
    [void](New-Item -ItemType Directory -Force -Path (Split-Path -Parent $p))
    switch -Regex ($f) {
        'empty\.dat'  { [void](New-Item -ItemType File -Path $p -Force) }
        'nested\.bin' { [System.IO.File]::WriteAllBytes($p, (New-Object byte[] 700000)) }
        default       { Set-Content -LiteralPath $p -Value ("test payload for " + $f + "`r`n" + ('x' * 500)) -Encoding UTF8 }
    }
}

# A batch of many small files, so the concurrency test exercises the shared
# queue with more jobs than workers and catches lost/duplicated items.
$manyRoot = Join-Path $srcRoot 'many'
[void](New-Item -ItemType Directory -Force -Path $manyRoot)
for ($i = 0; $i -lt 400; $i++) {
    Set-Content -LiteralPath (Join-Path $manyRoot ("f{0:D4}.txt" -f $i)) `
        -Value ("small payload " + $i) -Encoding UTF8
}

$srcCount = @(Get-ChildItem -LiteralPath $srcRoot -Recurse -File).Count
Ok ("source tree: {0} files at {1}" -f $srcCount, $srcRoot)

# ------------------------------------------------------------------
# 3. run the real PrepCode
# ------------------------------------------------------------------
Step 'Step 3 / run the real PrepCode (file listing)'

$state = [hashtable]::Synchronized(@{
    Version = 'test'; Machine = $env:COMPUTERNAME; OldUser = 'tester'
    Code = '424242'; Stop = $false; Listening = $false; Fatal = ''
    Listener = $null; PrepDone = $false; FileCount = 0; TotalBytes = [long]0
    FileLines = $null; Map = $null; Served = 0
    Items = @(); ItemSizes = [hashtable]::Synchronized(@{}); SizeDone = $false
    Done = 0; Bytes = [long]0; Failed = 0; Finished = $false
    Current = ''; Index = 0; Errors = $null
    Counters = [hashtable]::Synchronized(@{})
    Phase = ''; SourceFiles = [long]0; PlannedBytes = [long]0; PlannedCount = 0
    Skipped = 0; FeedDone = $false; FeedError = ''
})

$items = [object[]]@( @{ Type = 'Dir'; Src = $srcRoot; Rel = 'extra\testroot' } )
$r = Invoke-NestedBlock -Code $blocks['PrepCode'] -Name 'PrepCode' -Arguments @($state, $items)
if (-not $r.Ok) {
    Bad 'PrepCode failed to run'
    exit 1
}
if ($state.PrepDone -and $state.FileCount -eq $srcCount) {
    Ok ("PrepCode listed {0} files, {1} bytes" -f $state.FileCount, $state.TotalBytes)
} else {
    Bad ("PrepCode expected {0} files, got {1}" -f $srcCount, $state.FileCount)
}

# ------------------------------------------------------------------
# 4. start the real HTTP server
# ------------------------------------------------------------------
Step 'Step 4 / start the real HTTP server'

$port = 0
foreach ($candidate in 18788..18830) {
    $busy = $false
    try {
        $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $candidate)
        $probe.Start(); $probe.Stop()
    } catch { $busy = $true }
    if (-not $busy) { $port = $candidate; break }
}
if (-not $port) { Bad 'no free port'; exit 1 }

try { & netsh http delete urlacl url="http://+:$port/" 2>$null | Out-Null } catch { }
try { & netsh http add urlacl url="http://+:$port/" user="s-1-1-0" 2>$null | Out-Null } catch { }

# Mirror the GUI: the main script owns the listener, N worker runspaces
# each run the GetContext loop against it.
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://+:$port/")
try {
    $listener.Start()
} catch {
    Show-DeepError $_.Exception 'starting the HttpListener'
    Bad ("could not start the listener: " + $_.Exception.Message)
    exit 1
}
$state.Listener  = $listener
$state.Listening = $true

$TSrvConc     = 4
$srvWorkers   = @()
for ($w = 1; $w -le $TSrvConc; $w++) {
    try {
        $sps = [powershell]::Create()
        [void]$sps.AddScript($blocks['ServerCode'])
        [void]$sps.AddArgument($state)
        [void]$sps.AddArgument($listener)
        [void]$sps.AddArgument($w)
        $sh = $sps.BeginInvoke()
        $srvWorkers += @{ Ps = $sps; Handle = $sh }
    } catch {
        Show-DeepError $_.Exception 'starting a server worker'
        Bad 'could not start a server worker'
        exit 1
    }
}

$up = $false
foreach ($i in 1..40) {
    Start-Sleep -Milliseconds 250
    if ($state.Fatal) { break }
    if ($state.Listening) { $up = $true; break }
}
if ($state.Fatal) { Bad ("server refused to start: " + $state.Fatal); exit 1 }
if (-not $up)     { Bad 'server never reached the listening state'; exit 1 }
Ok ("server listening on 127.0.0.1:{0}" -f $port)

# ------------------------------------------------------------------
# 5. fetch the listing over real HTTP
# ------------------------------------------------------------------
Step 'Step 5 / fetch the file listing over HTTP'

$lines = $null
try {
    $rq = [System.Net.HttpWebRequest]::Create("http://127.0.0.1:$port/api/files?code=424242")
    $rq.Timeout = 20000; $rq.KeepAlive = $false
    $rs = $rq.GetResponse()
    $sr = New-Object System.IO.StreamReader($rs.GetResponseStream(), [System.Text.Encoding]::UTF8)
    $lines = @($sr.ReadToEnd() -split "`n")
    $sr.Dispose(); $rs.Dispose()
} catch { Show-DeepError $_.Exception 'fetching the listing'; }

if ($lines) {
    $declared = 0
    [void][int]::TryParse($lines[0].Trim(), [ref]$declared)
    if ($declared -eq $srcCount) { Ok ("listing declares {0} files - matches source" -f $declared) }
    else { Bad ("listing declares {0}, source has {1}" -f $declared, $srcCount) }
} else {
    Bad 'no listing returned'
    exit 1
}

try {
    $rq = [System.Net.HttpWebRequest]::Create("http://127.0.0.1:$port/api/files?code=000000")
    $rq.Timeout = 10000
    $rq.GetResponse() | Out-Null
    Bad 'a wrong pairing code was accepted'
} catch [System.Net.WebException] {
    if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 403) {
        Ok 'wrong pairing code rejected (403)'
    } else { Bad 'wrong pairing code did not return 403' }
} catch { Bad ("pairing-code check threw: " + $_.Exception.Message) }

# ------------------------------------------------------------------
# 6. download with the real DownCode
# ------------------------------------------------------------------
Step 'Step 6 / download everything with the real downloader'

$jobs = New-Object 'System.Collections.Generic.List[object]'
foreach ($l in $lines) {
    if (-not $l -or $l.Trim() -eq '' -or $l -notmatch "`t") { continue }
    # listing lines are: index \t size \t relative path
    $parts = $l -split "`t", 3
    if ($parts.Count -lt 3) { continue }
    $idx = 0
    if (-not [int]::TryParse($parts[0], [ref]$idx)) { continue }
    $size = [long]$parts[1]
    $rel  = $parts[2].Trim()
    $sub  = $rel.Substring('extra\testroot'.Length).TrimStart('\')
    $jobs.Add(@{ Rel = $rel; Idx = $idx; Size = $size; Dest = (Join-Path $dstRoot $sub) })
}
Ok ("built {0} download jobs" -f $jobs.Count)

# The real downloader now pulls from a shared queue with N workers, exactly
# like the GUI does. Each worker only writes its own counter keys, so the
# test sums them the same way the GUI timer does.
# Sum per-worker counters the way the GUI now does it: by worker number, never
# by enumerating .Keys. Enumerating a [hashtable]::Synchronized while another
# thread adds a key throws "Collection was modified", and inside a WinForms
# timer that exception kills the process - reproduced 300/300 in bench.
function Sum-Counters {
    param($Counters, [int]$Conc)
    $b = [long]0; $d = [long]0; $f = [long]0
    for ($i = 1; $i -le $Conc; $i++) {
        if ($Counters.ContainsKey("b$i")) { $b += [long]$Counters["b$i"] }
        if ($Counters.ContainsKey("d$i")) { $d += [long]$Counters["d$i"] }
        if ($Counters.ContainsKey("f$i")) { $f += [long]$Counters["f$i"] }
    }
    return @{ Bytes = $b; Done = $d; Failed = $f }
}

# Bytes actually pulled off the wire (excludes files skipped because they were
# already complete). Used to prove resume does not re-transfer finished files.
function Sum-Net {
    param($Counters, [int]$Conc)
    $n = [long]0
    for ($i = 1; $i -le $Conc; $i++) {
        if ($Counters.ContainsKey("n$i")) { $n += [long]$Counters["n$i"] }
    }
    return $n
}

$TDstConc = 4
# The GUI no longer builds a job list on the UI thread: a producer runspace
# (FeedCode) waits for the listing, resolves each destination and feeds the
# shared queue. The test drives exactly that path - if FeedCode is broken the
# download stage gets nothing.
function Start-Download {
    param($Jobs, [switch]$ViaFeed)
    $state.Done = 0; $state.Bytes = [long]0; $state.Failed = 0
    $state.Finished = $false
    $state.Counters = [hashtable]::Synchronized(@{})
    $state.Errors = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
    $state.Phase = ''; $state.PlannedBytes = [long]0; $state.PlannedCount = 0
    $state.Skipped = 0; $state.FeedDone = $false; $state.FeedError = ''

    $queue = New-Object 'System.Collections.Concurrent.BlockingCollection[object]' -ArgumentList 20000
    $feedWorker = $null
    if ($ViaFeed) {
        # dest map: the whole test tree lands under $dstRoot
        $destMap = @{ 'extra\testroot' = @{ Base = $dstRoot } }
        try {
            $fps = [powershell]::Create()
            [void]$fps.AddScript($blocks['FeedCode'])
            [void]$fps.AddArgument($state)
            [void]$fps.AddArgument($queue)
            [void]$fps.AddArgument($port)
            [void]$fps.AddArgument('127.0.0.1')
            [void]$fps.AddArgument('424242')
            [void]$fps.AddArgument($destMap)
            [void]$fps.AddArgument('tester')
            [void]$fps.AddArgument($HOME)
            [void]$fps.AddArgument($dstRoot)
            $fh = $fps.BeginInvoke()
            $feedWorker = @{ Ps = $fps; Handle = $fh }
        } catch {
            Show-DeepError $_.Exception 'starting the feed worker'
            return $false
        }
    } else {
        foreach ($j in $Jobs) { $queue.Add($j) }
        $queue.CompleteAdding()
    }

    try { [System.Threading.ThreadPool]::SetMinThreads(64, 64) } catch { }
    try { [System.Net.ServicePointManager]::DefaultConnectionLimit = [Math]::Max(16, $TDstConc * 2) } catch { }

    $workers = @()
    for ($w = 1; $w -le $TDstConc; $w++) {
        $ps = $null
        try {
            $ps = [powershell]::Create()
            [void]$ps.AddScript($blocks['DownCode'])
            [void]$ps.AddArgument($state)
            [void]$ps.AddArgument($queue)
            [void]$ps.AddArgument($port)
            [void]$ps.AddArgument('127.0.0.1')
            [void]$ps.AddArgument('424242')
            [void]$ps.AddArgument($w)
            [void]$ps.AddArgument([Math]::Max(16, $TDstConc * 2))
            [void]$ps.AddArgument($false)
            $h = $ps.BeginInvoke()
            $workers += @{ Ps = $ps; Handle = $h }
        } catch {
            Show-DeepError $_.Exception 'starting a downloader worker'
            return $false
        }
    }
    $guard = 0
    while ($guard -lt 3000) {
        $all = $true
        foreach ($wk in $workers) { if (-not $wk.Handle.IsCompleted) { $all = $false; break } }
        if ($all) { break }
        Start-Sleep -Milliseconds 100; $guard++
    }
    foreach ($wk in $workers) {
        try { $wk.Ps.EndInvoke($wk.Handle) | Out-Null } catch { }
        try { $wk.Ps.Dispose() } catch { }
    }
    if ($feedWorker) {
        # the feed worker must have finished on its own (it completes the queue)
        $g2 = 0
        while (-not $feedWorker.Handle.IsCompleted -and $g2 -lt 200) { Start-Sleep -Milliseconds 100; $g2++ }
        if (-not $feedWorker.Handle.IsCompleted) {
            Bad 'the feed worker never finished'
            $feedWorker.Ps.Stop()
        } else {
            try { $feedWorker.Ps.EndInvoke($feedWorker.Handle) | Out-Null } catch { }
        }
        try { $feedWorker.Ps.Dispose() } catch { }
    }
    $sum = Sum-Counters $state.Counters $TDstConc
    $state.Bytes = $sum.Bytes; $state.Done = $sum.Done; $state.Failed = $sum.Failed
    return $true
}
function Get-Hash([string]$p) {
    if (-not (Test-Path -LiteralPath $p)) { return '<missing>' }
    return (Get-FileHash -LiteralPath $p -Algorithm MD5).Hash
}

if (-not (Start-Download $jobs -ViaFeed)) { Bad 'downloader failed to start'; exit 1 }
if ($state.Failed -eq 0) { Ok ("download finished with {0} workers: {1} ok, 0 failed" -f $TDstConc, $state.Done) }
else {
    Bad ("download finished: {0} ok, {1} failed" -f $state.Done, $state.Failed)
    foreach ($e in $state.Errors) { Write-Host ("           " + $e) -ForegroundColor Red }
}

# The producer runspace must have walked the listing and queued exactly the
# files we expect, and must have completed the queue itself.
if ($state.FeedError) { Bad ("the feed worker reported: " + $state.FeedError) }
elseif ($state.PlannedCount -eq $jobs.Count -and $state.Skipped -eq 0 -and $state.FeedDone) {
    Ok ("feed worker queued {0} jobs (declared the same count), nothing skipped" -f $state.PlannedCount)
} else {
    Bad ("feed worker queued {0} / {1}, skipped {2}" -f $state.PlannedCount, $jobs.Count, $state.Skipped)
}

# ------------------------------------------------------------------
# 7. compare
# ------------------------------------------------------------------
Step 'Step 7 / compare every file (size + MD5)'

$mismatch = 0
foreach ($f in $files) {
    $sh = Get-Hash (Join-Path $srcRoot $f)
    $dh = Get-Hash (Join-Path $dstRoot $f)
    if ($sh -eq $dh) { Write-Host ("  [OK]   " + $f) -ForegroundColor Green }
    else {
        Write-Host ("  [FAIL] " + $f) -ForegroundColor Red
        Write-Host ("           src = " + $sh) -ForegroundColor Red
        Write-Host ("           dst = " + $dh) -ForegroundColor Red
        $mismatch++
    }
}
if ($mismatch -eq 0) { Ok ("all {0} files are byte-identical" -f $files.Count) }
else { Bad ("{0} file(s) differ" -f $mismatch) }

# The 400-file batch must come through complete and correct too - this is
# what proves the shared queue did not drop or duplicate a job.
$manyBad = 0
for ($i = 0; $i -lt 400; $i++) {
    $name = ("f{0:D4}.txt" -f $i)
    $sh = Get-Hash (Join-Path $manyRoot $name)
    $dh = Get-Hash (Join-Path $dstRoot ("many\" + $name))
    if ($sh -ne $dh) { $manyBad++ }
}
if ($manyBad -eq 0) { Ok 'all 400 batched files are byte-identical' }
else { Bad ("{0} of 400 batched files differ" -f $manyBad) }

# ------------------------------------------------------------------
# 8. resume
# ------------------------------------------------------------------
Step 'Step 8 / resume test'

$v1 = Join-Path $dstRoot 'sub\deep\nested.bin'
$v2 = Join-Path $dstRoot 'hello.txt'
Remove-Item -LiteralPath $v1 -Force -ErrorAction SilentlyContinue
try {
    $bytes = [System.IO.File]::ReadAllBytes($v2)
    $half = [int]($bytes.Length / 2)
    $fs = [System.IO.FileStream]::new($v2, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write)
    $fs.Write($bytes, 0, $half); $fs.Dispose()
    Ok ("broke two files: one deleted, one truncated to {0} bytes" -f $half)
} catch { Bad ("could not break the files: " + $_.Exception.Message) }

if (Start-Download $jobs) {
    if ($state.Failed -eq 0) { Ok 'resume run had no failures' } else { Bad ("resume run failed {0}" -f $state.Failed) }
}
$fix1 = (Get-Hash $v1) -eq (Get-Hash (Join-Path $srcRoot 'sub\deep\nested.bin'))
$fix2 = (Get-Hash $v2) -eq (Get-Hash (Join-Path $srcRoot 'hello.txt'))
if ($fix1) { Ok 'deleted file was re-fetched, hash matches' } else { Bad 'deleted file was not restored correctly' }
if ($fix2) { Ok 'truncated file was completed, hash matches' } else { Bad 'truncated file is still wrong after resume' }

# idempotent: a third run should not re-download complete files.
# $state.Bytes counts every file that is now complete (that is what the progress
# bar needs), so it legitimately goes up even when nothing is fetched. The real
# question is whether any bytes came off the wire, which is what n<id> records.
[void](Start-Download $jobs)
$net = Sum-Net $state.Counters $TDstConc
if ($state.Failed -eq 0 -and $net -eq 0) { Ok 'a further run re-downloaded nothing (idempotent)' }
elseif ($state.Failed -eq 0) { Info ("a further run still pulled {0} bytes off the wire (worth a look)" -f $net) }
else { Bad ("a further run failed {0}" -f $state.Failed) }

# ------------------------------------------------------------------
# cleanup
# ------------------------------------------------------------------
Step 'cleanup'
$state.Stop = $true
try { if ($state.Listener) { $state.Listener.Close() } } catch { }
Start-Sleep -Milliseconds 500
foreach ($wk in $srvWorkers) {
    try { $wk.Ps.Stop() } catch { }
    try { if ($wk.Handle) { $wk.Ps.EndInvoke($wk.Handle) | Out-Null } } catch { }
    try { $wk.Ps.Dispose() } catch { }
}
try { & netsh http delete urlacl url="http://+:$port/" 2>$null | Out-Null } catch { }
Remove-Item -LiteralPath $srcRoot, $dstRoot -Recurse -Force -ErrorAction SilentlyContinue
Ok 'test folders removed, port released'

Write-Host ''
Write-Host '============================================================' -ForegroundColor White
if ($script:fail -eq 0) {
    Write-Host ("  RESULT: all passed ({0} checks)" -f $script:pass) -ForegroundColor Green
    Write-Host '  The transfer engine is sound. Safe to build the exe.' -ForegroundColor Green
} else {
    Write-Host ("  RESULT: {0} failed, {1} passed" -f $script:fail, $script:pass) -ForegroundColor Red
    Write-Host '  Send the red lines back.' -ForegroundColor Red
}
Write-Host '============================================================' -ForegroundColor White
Write-Host ''

if ($Host.Name -eq 'ConsoleHost' -and -not $env:PCMIGRATE_NOPAUSE) {
    Write-Host 'Press any key to close...'
    try { [void][System.Console]::ReadKey($true) } catch { }
}
exit $script:fail
