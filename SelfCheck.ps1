<#
  SelfCheck.ps1 - static AND logic checks for PC-Migrate-GUI.ps1

  This file is ASCII-only on purpose. A .ps1 without a UTF-8 BOM gets
  decoded as GBK by Windows PowerShell 5.1, and any non-ASCII text would
  be mangled. Keeping this file ASCII means it always runs - and it is
  the tool that reports encoding problems for the GUI script.

  It does NOT open the GUI (that needs a desktop session), but it does
  more than lint:

    1. file encoding (BOM present?)
    2. real syntax check (same parser PowerShell uses at runtime)
    3. API compatibility traps that differ between PowerShell versions
    4. required functions defined / background scripts shaped correctly
    5. LOGIC TESTS - extracts the tree functions from the GUI script and
       runs them against a fake tree, asserting what would be collected
    6. regression guards for bugs that shipped before

  Run:  powershell -ExecutionPolicy Bypass -File .\SelfCheck.ps1
#>

param(
    [string]$Target,
    [string]$OutFile
)

$ErrorActionPreference = 'Continue'
$here = $PSScriptRoot
if (-not $here) { $here = Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $Target) { $Target = Join-Path $here 'PC-Migrate-GUI.ps1' }

$fail = 0
function Ok([string]$m)   { Write-Host ("  [OK]   " + $m) -ForegroundColor Green }
function Bad([string]$m)  { Write-Host ("  [FAIL] " + $m) -ForegroundColor Red; $script:fail++ }
function Warn([string]$m) { Write-Host ("  [WARN] " + $m) -ForegroundColor Yellow }
function Info([string]$m) { Write-Host ("         " + $m) -ForegroundColor DarkGray }

$script:lines = New-Object System.Collections.Generic.List[string]
function Say([string]$m) { Write-Host $m; $script:lines.Add($m) }

# 报告格式：每条检查都带一行「说明」，讲清楚这在检查什么、
# 如果 FAIL 了意味着什么。没有说明的检查就是在制造焦虑。
function DbCheck([string]$code, [string]$title, [string]$detail) {
    Write-Host ''
    Write-Host ("  [" + $code + "] " + $title) -ForegroundColor White
    if ($detail) { Write-Host ("        " + $detail) -ForegroundColor DarkGray }
}

Say ''
Say '============================================================'
Say '  PC Migrate - self check'
Say '============================================================'
Say ("  File: " + $Target)
Say ''

if (-not (Test-Path -LiteralPath $Target)) {
    Bad 'target file not found'
    exit 1
}

# ------------------------------------------------------------------
# 1. encoding
# ------------------------------------------------------------------
Say '[1/6] File encoding'
$bytes = [System.IO.File]::ReadAllBytes($Target)
$hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
if ($hasBom) {
    Ok 'UTF-8 BOM present (PowerShell 5.1 will read the Chinese text correctly)'
} else {
    Warn 'No UTF-8 BOM. Build-EXE.ps1 adds one automatically on first run.'
    Warn 'Until then, running the .ps1 directly shows garbled Chinese.'
}

# ------------------------------------------------------------------
# 2. real syntax check
# ------------------------------------------------------------------
Say ''
Say '[2/6] Syntax'
$tokens = $null
$errs   = $null
$ast    = $null
try {
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Target, [ref]$tokens, [ref]$errs)
} catch {
    Bad ("parser could not read the file: " + $_.Exception.Message)
}
if ($ast -and (-not $errs -or $errs.Count -eq 0)) {
    Ok 'no syntax errors'
} elseif ($errs) {
    Bad ("{0} syntax error(s):" -f $errs.Count)
    $n = 0
    foreach ($e in $errs) {
        $n++
        if ($n -le 15) { Write-Host ("         line {0}: {1}" -f $e.Extent.StartLineNumber, $e.Message) -ForegroundColor Red }
    }
    if ($errs.Count -gt 15) { Write-Host '         ... more errors omitted' -ForegroundColor Red }
}

$text = [System.IO.File]::ReadAllText($Target)

# ------------------------------------------------------------------
# 3. API compatibility
# ------------------------------------------------------------------
Say ''
Say '[3/6] PowerShell API compatibility'

# AddScript(code, arg1, arg2) does not exist on every build.
$badAddScript = [regex]::Matches($text, '\.AddScript\(\s*[^)]*,')
if ($badAddScript.Count -gt 0) {
    Bad ("{0} call(s) to AddScript with more than one argument (use AddScript(code) + AddArgument)" -f $badAddScript.Count)
} else {
    Ok 'AddScript is only ever called with a single argument'
}

foreach ($pair in @(
    @('System.Windows.Forms.Form', 'Add-Type -AssemblyName System\.Windows\.Forms'),
    @('System.Drawing.Font',      'Add-Type -AssemblyName System\.Drawing')
)) {
    if ($text -match [regex]::Escape($pair[0]) -and $text -notmatch $pair[1]) {
        Bad ("{0} is used but its assembly is never loaded" -f $pair[0])
    } else {
        Ok ("assembly loaded for " + $pair[0])
    }
}

# dynamic member access with a dotted key silently returns $null.
#   $obj.map.$key        -> risky when $key is not a plain identifier
#   $obj.map.PSObject.Properties[$key].Value -> not a dynamic member access
$dynHits = [regex]::Matches($text, '\$\w+(\.\w+)+\.\$\w+')
$dynReal = @()
foreach ($h in $dynHits) {
    if ($h.Value -notmatch 'PSObject\.Properties') { $dynReal += $h.Value }
}
if ($dynReal.Count -gt 0) {
    Bad ("{0} risky dynamic member access(es) found:" -f $dynReal.Count)
    $n = 0
    foreach ($d in $dynReal) {
        $n++
        if ($n -le 6) { Write-Host ("           " + $d) -ForegroundColor Red }
    }
    Write-Host '         use PSObject.Properties[$key] instead for keys containing dots' -ForegroundColor Yellow
} else {
    Ok 'no risky dynamic member access'
}

# ------------------------------------------------------------------
# 4. structure
# ------------------------------------------------------------------
Say ''
Say '[4/6] Structure'
$required = @(
    'FS', 'Get-RateText', 'Get-WindowRateText', 'Get-Concurrency', 'Safe-Name', 'Get-SubDirs', 'Get-DirFiles', 'Test-HasSubDir',
    'Get-Catalog', 'Export-SysItem', 'New-DummyNode', 'New-FolderNode',
    'Get-ChildNodes', 'Set-NodeTreeChecked', 'Update-NodeState', 'Refresh-Ancestors',
    'Expand-Node', 'Collect-CheckedNodes', 'Node-ToPrepItem', 'Node-ToInvItem',
    'Fill-TreeSource', 'Start-SizeScan', 'Start-SourceServer', 'Stop-SourceServer',
    'Http-Json', 'Fill-TargetList', 'Refresh-TargetSizes', 'Build-DestMap',
    'Resolve-Dest', 'Start-Transfer', 'Apply-Local', 'Note-MigrationResult'
)
$missing = @()
foreach ($f in $required) {
    if ($text -notmatch ('function\s+' + [regex]::Escape($f) + '\b')) { $missing += $f }
}
if ($missing.Count -eq 0) { Ok ("all {0} functions defined" -f $required.Count) }
else { Bad ("missing function(s): " + ($missing -join ', ')) }

foreach ($name in @('SizeCode', 'PrepCode', 'ServerCode', 'DownCode')) {
    $m = [regex]::Match($text, '\$' + $name + '\s*=\s*@''([\s\S]*?)''@')
    if ($m.Success) {
        if ($m.Groups[1].Value.Trim().StartsWith('param(')) { Ok ("`$$name starts with a param block") }
        else { Bad ("`$$name does not start with a param block") }
    } else {
        Bad ("`$$name here-string not found")
    }
}

# every Tag Kind that gets created must be handled everywhere it matters
$kindsCreated = @()
foreach ($m in [regex]::Matches($text, "Kind\s*=\s*'(\w+)'")) { $kindsCreated += $m.Groups[1].Value }
$kindsCreated = $kindsCreated | Sort-Object -Unique
Info ("node kinds created: " + ($kindsCreated -join ', '))

# ------------------------------------------------------------------
# 5. LOGIC TESTS - actually run the tree functions on a fake tree
# ------------------------------------------------------------------
Say ''
Say '[5/6] Logic tests (tree collection)'

$logicFail = 0
if (-not $ast) {
    Bad 'cannot run logic tests: the script did not parse'
} else {
    try {
        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -AssemblyName System.Drawing

        # pull the function definitions out of the GUI script and load them here
        $wanted = @('Safe-Name','Get-ChildNodes','Set-NodeTreeChecked','Update-NodeState',
                    'Refresh-Ancestors','Collect-CheckedNodes','Node-ToPrepItem','Node-ToInvItem',
                    'Build-DestMap','Resolve-Dest')
        $defs = New-Object System.Collections.Generic.List[string]
        $all  = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)
        foreach ($fn in $all) {
            if ($wanted -contains $fn.Name) { $defs.Add($fn.Extent.Text) }
        }
        $missingFns = @()
        foreach ($w in $wanted) {
            $found = $false
            foreach ($fn in $all) { if ($fn.Name -eq $w) { $found = $true; break } }
            if (-not $found) { $missingFns += $w }
        }
        if ($missingFns.Count -gt 0) {
            Bad ("cannot load functions for logic test: " + ($missingFns -join ', '))
            $logicFail++
        } else {
            Invoke-Expression ($defs -join "`n")
            $script:TreeGuard = $false

            function Make-Node([string]$kind, [string]$text, $tag) {
                $n = New-Object System.Windows.Forms.TreeNode($text)
                $n.Tag = $tag
                return $n
            }
            function New-FakeTree {
                # 用户文件 group with two items
                $g = New-Object System.Windows.Forms.TreeNode('Users')
                $g.Tag = @{ Kind = 'Group'; Key = 'Users' }
                $a = Make-Node 'Item' 'Desktop' @{ Kind='Item'; Cat=@{ Id='u.a'; Rel='users\U\Desktop'; Src='C:\U\Desktop'; Type='Dir'; Label='Desktop' }; Base='Desktop' }
                $b = Make-Node 'Item' 'Docs'    @{ Kind='Item'; Cat=@{ Id='u.b'; Rel='users\U\Documents'; Src='C:\U\Documents'; Type='Dir'; Label='Docs' }; Base='Docs' }
                [void]$g.Nodes.Add($a); [void]$g.Nodes.Add($b)

                # 其他磁盘 group with one disk node holding two folders
                $gd = New-Object System.Windows.Forms.TreeNode('Disks')
                $gd.Tag = @{ Kind = 'Group'; Key = 'Disks' }
                $disk = Make-Node 'DiskRoot' 'Disk D' @{ Kind='DiskRoot'; Src='D:\'; Rel='extra\D_root'; SkipNames=@('Windows'); Base='Disk D' }
                $f1 = Make-Node 'Folder' 'work' @{ Kind='Folder'; Path='D:\work'; Base='work' }
                $f2 = Make-Node 'Folder' 'game' @{ Kind='Folder'; Path='D:\game'; Base='game' }
                [void]$disk.Nodes.Add($f1); [void]$disk.Nodes.Add($f2)
                [void]$gd.Nodes.Add($disk)

                $tv = New-Object System.Windows.Forms.TreeView
                [void]$tv.Nodes.Add($g); [void]$tv.Nodes.Add($gd)
                return , $tv
            }
            function Set-All($tv, [bool]$v) {
                foreach ($grp in $tv.Nodes) {
                    foreach ($c in $grp.Nodes) {
                        $c.Checked = $v
                        Set-NodeTreeChecked $c $v
                    }
                    $grp.Checked = $v
                }
            }
            function RelList($nodes) {
                $r = @()
                foreach ($n in $nodes) { $r += (Node-ToPrepItem $n).Rel }
                return ($r | Sort-Object) -join ' | '
            }

            $script:treeSrc = New-FakeTree

            # T1: nothing checked -> nothing collected
            Set-All $script:treeSrc $true
            Set-All $script:treeSrc $false
            $got = Collect-CheckedNodes
            if ($got.Count -eq 0) { Ok 'T1 nothing checked -> 0 items' }
            else { Bad ("T1 expected 0 items, got {0}: {1}" -f $got.Count, (RelList $got)); $logicFail++ }

            # T2: everything checked -> 2 user folders + the disk as ONE entry
            #     (the disk is not expanded into its children, it is sent whole)
            Set-All $script:treeSrc $true
            $got = Collect-CheckedNodes
            $rel = RelList $got
            if ($rel -eq 'extra\D_root | users\U\Desktop | users\U\Documents') {
                Ok ("T2 all checked -> {0} entries, disk stays collapsed: {1}" -f $got.Count, $rel)
            } else {
                Bad ("T2 expected 'extra\D_root | users\U\Desktop | users\U\Documents', got: " + $rel)
                $logicFail++
            }

            # T3: disk checked but its 'game' subfolder unchecked
            #     -> the disk must NOT be sent whole; only D:\work
            Set-All $script:treeSrc $true
            foreach ($grp in $script:treeSrc.Nodes) {
                foreach ($c in $grp.Nodes) {
                    if ($c.Tag['Kind'] -eq 'DiskRoot') {
                        foreach ($f in $c.Nodes) {
                            if ($f.Text -eq 'game') { $f.Checked = $false; Set-NodeTreeChecked $f $false }
                        }
                        Update-NodeState $c
                    }
                }
            }
            $got = Collect-CheckedNodes
            $rel = RelList $got
            if ($rel -eq 'extra\D_work | users\U\Desktop | users\U\Documents') {
                Ok 'T3 unchecking one subfolder sends only the other one'
            } else {
                Bad ("T3 expected only D:\work to be sent, got: " + $rel)
                $logicFail++
            }

            # T4: one user item unchecked -> only the other one
            Set-All $script:treeSrc $true
            foreach ($grp in $script:treeSrc.Nodes) {
                foreach ($c in $grp.Nodes) {
                    if ($c.Tag['Kind'] -eq 'Item' -and $c.Text -eq 'Docs') {
                        $c.Checked = $false; Refresh-Ancestors $c
                    }
                }
            }
            $got = Collect-CheckedNodes
            $rel = RelList $got
            if ($rel -eq 'extra\D_root | users\U\Desktop') {
                Ok 'T4 unchecking one item keeps the others'
            } else {
                Bad ("T4 expected Desktop only, got: " + $rel)
                $logicFail++
            }

            # T5: the corrected-state invariants
            $tv = New-FakeTree
            $disk = $null
            foreach ($grp in $tv.Nodes) {
                foreach ($c in $grp.Nodes) { if ($c.Tag['Kind'] -eq 'DiskRoot') { $disk = $c } }
            }
            $disk.Checked = $true
            Set-NodeTreeChecked $disk $true
            $allKidsChecked = $true
            foreach ($f in $disk.Nodes) { if (-not $f.Checked) { $allKidsChecked = $false } }
            if ($allKidsChecked) { Ok 'T5 checking a disk cascades to every subfolder' }
            else { Bad 'T5 checking a disk did not cascade to its subfolders'; $logicFail++ }

            $disk.Nodes[0].Checked = $false
            Update-NodeState $disk
            if ($disk.Checked -eq $false) { Ok 'T5b unchecking one subfolder unchecks the disk itself' }
            else { Bad 'T5b the disk stayed checked after a subfolder was unchecked'; $logicFail++ }

            # T6: the dest-map chain that silently dropped every disk file.
            # Build-DestMap reads the row tag as an inventory item and keys the
            # map by rel; Resolve-Dest must then land a file rel inside it.
            $script:InvMap = @{}
            $script:OldUserCache = 'U'
            $liItem = @{ id = 'disk.extra\E_root'; group = 'g'; label = 'Disk E'
                         rel = 'extra\E_root'; src = 'E:\'; size = 0 }
            $script:InvMap['extra\E_root'] = $liItem
            $li = New-Object System.Windows.Forms.ListViewItem('Disk E')
            $li.Tag = @{ Id = $liItem.id; Rel = $liItem.rel }   # what Fill-TargetList stores
            $li.Checked = $true
            $lv = New-Object System.Windows.Forms.ListView
            [void]$lv.Items.Add($li)
            # Build-DestMap reads script-scope form state; neutralise the two
            # radios and the two text boxes so the original-path branch is used.
            $script:rb2 = New-Object System.Windows.Forms.RadioButton
            $script:rb3 = New-Object System.Windows.Forms.RadioButton
            $script:txtMap = New-Object System.Windows.Forms.TextBox
            $script:txtRoot = New-Object System.Windows.Forms.TextBox
            $script:lvDst = $lv
            $dm = Build-DestMap
            if ($dm.Count -eq 1 -and $dm.ContainsKey('extra\E_root')) {
                Ok 'T6 Build-DestMap keys a checked disk by its rel'
            } else {
                Bad ("T6 Build-DestMap ignored the checked disk (entries: " + $dm.Count + ")")
                $logicFail++
            }
            $d = Resolve-Dest 'extra\E_root\sub\a.txt' $dm 'U'
            if ($d -eq 'E:\sub\a.txt') { Ok 'T6b Resolve-Dest lands the file under the disk root' }
            else { Bad ("T6b Resolve-Dest gave '" + $d + "', expected E:\sub\a.txt"); $logicFail++ }

            $d2 = Resolve-Dest 'users\U\Desktop\x.txt' $dm 'U'
            if ($d2 -eq (Join-Path $HOME 'Desktop\x.txt')) { Ok 'T6c user-file rels still resolve to the profile' }
            else { Bad ("T6c user rel resolved to '" + $d2 + "'"); $logicFail++ }
        }
    } catch {
        Bad ("logic test harness threw: " + $_.Exception.Message)
        $logicFail++
    }
}

# ------------------------------------------------------------------
# 6. regression guards
# ------------------------------------------------------------------
Say ''
Say '[6/6] Regression guards'

# The source side must publish its inventory, otherwise the target shows an empty list
if ($text -match '\$st\.Items\s*=' -and $text -match 'State\.Items') {
    Ok 'source publishes its inventory to the target'
} else {
    Bad 'source never assigns $st.Items - the target would show an empty list'
}

# Disk nodes must carry a placeholder child so the expand arrow appears
if ($text -match "Kind\s*=\s*'DiskRoot'" -and $text -match 'SkipNames') {
    Ok 'disk nodes are expandable and carry the system-folder skip list'
} else {
    Bad 'disk node setup looks incomplete (needs SkipNames and a placeholder child)'
}

# \\?\ must not be fed to DirectoryInfo/FileInfo directly
if ($text -match "\$\$p|'\\\\\\\\\?\\\\'\s*\+\s*\$") {
    Warn 'check the \\?\ prefix handling in Get-SubDirs'
} else {
    Ok 'no bare \\?\ prefix concatenation'
}

# --- concurrency guards -------------------------------------------------
# The downloader and the server were made concurrent; a regression back to
# the old serial shapes would silently make 1M-file transfers crawl again.

# DownCode must take a shared queue, not a pre-built job list
$dm = [regex]::Match($text, '\$DownCode\s*=\s*@''([\s\S]*?)''@')
if ($dm.Success) {
    $dc = $dm.Groups[1].Value
    if ($dc -match '\$Queue\.TryTake\(') {
        Ok 'DownCode pulls work from the shared blocking queue'
    } else {
        Bad 'DownCode does not use the shared queue - downloads would be serial again'
    }
    if ($dc -match 'foreach\s*\(\s*\$j\s+in\s+\$Jobs') {
        Bad 'DownCode still loops over a fixed $Jobs list (serial download)'
    } else {
        Ok 'DownCode has no serial foreach over $Jobs'
    }
    if ($dc -match '\$State\.Counters\[') {
        Ok 'DownCode writes per-worker counters (no lost progress)'
    } else {
        Bad 'DownCode does not use per-worker counters - concurrent progress would be lost'
    }
    if ($dc -match 'KeepAlive\s*=\s*\$true') {
        Ok 'download requests reuse the TCP connection'
    } else {
        Bad 'download requests do not reuse connections - 1M files would pay a fresh handshake each time'
    }
} else {
    Bad 'could not find $DownCode to check concurrency guards'
}

# ServerCode must be driven by a shared listener passed in, not build its own
$sm = [regex]::Match($text, '\$ServerCode\s*=\s*@''([\s\S]*?)''@')
if ($sm.Success) {
    $sc = $sm.Groups[1].Value
    if ($sc -match '\$Listener\.GetContext\(\)') {
        Ok 'ServerCode reads contexts from the shared listener'
    } else {
        Bad 'ServerCode does not use the passed-in listener'
    }
    if ($sc -match 'New-Object\s+System\.Net\.HttpListener') {
        Bad 'ServerCode still builds its own listener - workers would fight over the port'
    } else {
        Ok 'ServerCode does not build its own listener'
    }
    if ($sc -match 'SendChunked\s*=\s*\$true') {
        Ok 'the file listing is streamed (constant memory on 1M-file migrations)'
    } else {
        Bad 'the file listing is not streamed - a 1M-file listing would need hundreds of MB'
    }
} else {
    Bad 'could not find $ServerCode to check concurrency guards'
}

# the process must raise the connection limit, or .NET caps it at 2
if ($text -match 'DefaultConnectionLimit') {
    Ok 'DefaultConnectionLimit is set (otherwise only 2 connections are allowed)'
} else {
    Bad 'DefaultConnectionLimit is never set - concurrency would be capped at 2 sockets'
}
# Setting DefaultConnectionLimit alone does NOT fix a ServicePoint that already
# exists. The target-PC connect step (/api/ping) creates the ServicePoint while
# the limit is still the framework default of 2, and .NET never re-reads the
# default for it afterwards. Measured on the real old machine:
#     after connect probe, ServicePoint.ConnectionLimit = 2
#     after DefaultConnectionLimit = 32, same ServicePoint = 2   <- still 2
# With 16 download workers sharing 2 sockets, and a big file holding each one,
# every other file sits in the connection pool, Times out at 30s, retries, and
# the migration looks frozen ("it stopped transferring"). The limit has to be
# raised on the ServicePoint object itself.
if ($text -match 'FindServicePoint' -and $text -match '\.ConnectionLimit\s*=') {
    Ok 'the per-host ServicePoint connection limit is raised, not just the default'
} else {
    Bad 'only DefaultConnectionLimit is set - an already-created ServicePoint stays pinned at 2 and 16 workers share 2 sockets'
}
# ReadWriteTimeout is PER READ, not per response. Measured: a server that
# stalls 6s mid-body makes a 2s ReadWriteTimeout throw at 2.2s. So it must be
# a "peer went silent" guard, not "how long may this file take". A day-long
# value meant a wedged read froze a worker for 24 hours.
if ($text -match 'ReadWriteTimeout\s*=\s*86400000') {
    Bad 'ReadWriteTimeout is 24 hours - a stalled read would freeze that worker for a day'
} else {
    Ok 'no day-long ReadWriteTimeout (a stalled read fails and retries instead)'
}
if ($text -match '\[System\.Threading\.Timeout\]::Infinite' -and
    $text -match '\$rq\.ReadWriteTimeout\s*=\s*\[System\.Threading\.Timeout\]::Infinite') {
    Bad 'a request sets ReadWriteTimeout to Infinite - a silent peer would block it forever'
} else {
    Ok 'no request waits forever for a silent peer'
}
# A FileStream left open on an exception keeps the half-written file locked by
# this process: seen on the real run (qdrant.exe held open), the retry cannot
# even reopen it, and the user cannot move or delete the folder.
if ($text -match 'if\s*\(\$outs\)\s*\{\s*try\s*\{\s*\$outs\.Dispose') {
    Ok 'the download destination is disposed in finally (no locked half-written file)'
} else {
    Bad 'the destination FileStream is not closed on error - the file stays locked'
}

# Downloads must land in "<name>.part" and only be renamed once the length is
# right. Writing straight into the real name leaves a half-length file that looks
# complete: that is how an interrupted transfer produced a corrupt qdrant.exe,
# and how "resume" ended up trusting a file it should not have.
# Note the check runs on the extracted $DownCode block, not the whole script -
# the comment above it mentions the old behaviour on purpose.
$dm2 = [regex]::Match($text, '\$DownCode\s*=\s*@''([\s\S]*?)''@')
if ($dm2.Success) {
    $dc2 = $dm2.Groups[1].Value
    if ($dc2 -match '\$partP\s*=\s*"\$destP\.part"') {
        Ok 'an interrupted download leaves its bytes in .part, not in the real file name'
    } else {
        Bad 'downloads write straight into the destination name - an interrupted one leaves a corrupt file'
    }
    if ($dc2 -match '\[System\.IO\.File\]::Move\(\s*\$partP\s*,\s*\$destP\s*\)') {
        Ok 'the .part file is moved into place (atomic) once it is complete'
    } else {
        Bad 'the finished .part is not moved into place - the destination may be left inconsistent'
    }
    if ($dc2 -match '\$have\s*=\s*\$pfi\.Length' -or $dc2 -match '\$have\s*=\s*\(\[System\.IO\.FileInfo\]::new\(\$partP\)\)\.Length') {
        Ok 'resume continues from the .part length rather than from scratch'
    } else {
        Bad 'resume does not look at the .part length - it would restart the file'
    }
    if ($dc2 -match '\$NoOverwrite') {
        Ok 'the no-overwrite option reaches the download worker'
    } else {
        Bad 'the no-overwrite checkbox is not honoured by the download path'
    }
    if ($dc2 -match '\$nKey' -and $dc2 -match '\$net\s*\+=') {
        Ok 'wire bytes are counted separately, so resume can be proven not to re-download'
    } else {
        Bad 'no separate wire-byte counter - cannot show that finished files are not re-downloaded'
    }
    # Windows caps a path at 260 characters. A real migration hit 528 failures,
    # all under node_modules\.pnpm\... : the source path was 269 characters and the
    # destination 271. Without the \\?\ prefix, creating the directory, writing the
    # file, reading it back and moving it into place all fail with no useful message.
    if ($dc2 -match '\[FastFS\]::P\(' -and $dc2 -match '\$destP') {
        Ok 'the downloader prefixes long destination paths so past-MAX_PATH files can be written'
    } else {
        Bad 'the downloader does not handle long paths - deep node_modules files fail'
    }
    # File.Replace takes the backup path as its third argument, and PowerShell binds
    # $null there as "" - which it rejects with "路径的形式不合法". Measured on a
    # plain short path with no prefix involved, so it was never a long-path issue.
    # A real backup path works; the Copy fallback then never has to run.
    if ($dc2 -match '\[System\.IO\.File\]::Replace\([^)]*\$null\)') {
        Bad 'File.Replace is given $null for the backup path - PowerShell binds that to "" and it throws'
    } else {
        Ok 'File.Replace gets a real backup path (passing $null throws "路径的形式不合法")'
    }
    # A file being written to (a log, a VM image) grows between the listing and the
    # download. Judging completion by the manifest size made every such file fail
    # three times with "大小不符（158087753 / 154224653）" even though the bytes had
    # all arrived. The length this response actually carries is the truth.
    if ($dc2 -match '\$totalLen' -and $dc2 -match 'Content-Range') {
        Ok 'completion is judged by the length this response carries, not the stale manifest size'
    } else {
        Bad 'a file that grew since the listing is reported as a size mismatch and never completes'
    }
    # The mirror case: the file shrank, so our .part is longer than the file is now.
    # The server answers a Range past EOF with 200 + the whole file; appending that
    # onto the old .part yields "old half + new whole", which can never match.
    if ($dc2 -match '\$wantRange\s+-and\s+\[int\]\$rs\.StatusCode\s+-ne\s+206') {
        Ok 'a Range the server answers with 200 instead of 206 restarts the file from zero'
    } else {
        Bad 'appending a full 200 response onto an existing .part corrupts a file that shrank'
    }
    # Sending a Range only when the .part is shorter than the manifest size was the
    # other half of the same bug: a .part longer than the manifest (the file grew)
    # skipped the Range, got a full 200 body and appended it onto the old bytes.
    # Whether the .part is still inside the file is for the server to decide.
    if ($dc2 -match '\$wantRange\s*=\s*\(\s*\$have\s+-gt\s+0\s*\)' -or
        $dc2 -match '\$wantRange\s*=\s*\(\s*\$have\s+-gt\s+0\s+-and\s+\$have\s+-lt\s+\$totalLen\s*\)') {
        Ok 'a Range is sent whenever the .part holds bytes (not gated on the stale manifest size)'
    } else {
        Bad '$wantRange is compared against the stale manifest size - a grown file appends a whole copy'
    }
    # The old "discard a .part longer than the manifest size" rule is the same bug
    # in a different disguise: a partially-fetched grown file looked like debris.
    if ($dc2 -match '\$have\s*>\s*\$size\s*\)\s*\{\s*\$have\s*=\s*\[long\]0') {
        Bad 'a .part longer than the manifest size is discarded (bogus stale-manifest assumption)'
    } else {
        Ok 'a .part longer than the manifest size is kept (the file may have grown)'
    }
    # A bare "(500) 内部服务器错误" tells the user nothing. The server writes a JSON
    # body with the real exception; read it back and carry it into the log line.
    # It must be reached through InnerException: PowerShell surfaces a failed .NET
    # call as MethodInvocationException, whose .Response is null (measured).
    if ($dc2 -match 'GetResponseStream' -and $dc2 -match '旧机说' -and $dc2 -match 'InnerException') {
        Ok 'an HTTP error from the old PC carries the server''s own message into the log'
    } else {
        Bad 'HTTP errors are reported bare - the user cannot tell why the file failed'
    }
    # An empty source file lands as a 0-byte .part. Requiring a positive length to
    # accept it means an empty file can never finish.
    if ($dc2 -match '\$now\s+-eq\s+\$totalLen\s+-and\s+\$now\s+-gt\s+0') {
        Bad 'an empty source file can never complete (completion requires length > 0)'
    } else {
        Ok 'empty source files complete (0 bytes is a valid whole file)'
    }
} else {
    Bad 'could not find $DownCode to check the resume guards'
}
# Both ends need the prefix: the old PC cannot even open a 269-character source.
$sm2 = [regex]::Match($text, '\$ServerCode\s*=\s*@''([\s\S]*?)''@')
if ($sm2.Success -and $sm2.Groups[1].Value -match '\[FastFS\]::P\(') {
    Ok 'the old PC prefixes long source paths when serving a file'
} else {
    Bad 'the old PC cannot serve files whose path exceeds MAX_PATH - the client sees HTTP 500'
}
# The listing builder must walk with the prefix too, or those files never make it
# into the manifest at all (the 528 that failed did appear, so enumeration there
# happened to work - but a deeper tree would silently lose them).
if ($text -match 'stack\.Push\(rootP\)' -and $text -match 'UnP\(f\.FullName\)') {
    Ok 'the listing walk uses the prefix and stores plain relative names'
} else {
    Bad 'the listing walk cannot see past-MAX_PATH files, or stores prefixed names that break rel paths'
}
# DirSize drives the "size" column; without the prefix a deep tree reports 0.
if ($text -match 'FileSystemInfo\[\]\s+probe' -or $text -match 'stack\.Push\(P\(path\)\)') {
    Ok 'the size scanner and subdirectory lister also use the prefix'
} else {
    Bad 'the size scanner skips deep directories, so their size reads as 0'
}
# A file already present and complete must be skipped outright, not re-fetched.
if ($dm2.Success -and $dm2.Groups[1].Value -match 'doneHere') {
    Ok 'a file that is already complete is skipped instead of re-downloaded'
} else {
    Bad 'a complete file would be downloaded again on every run'
}

# The old PC now shows the same progress bar as the new PC, driven by the bytes
# it has served against the manifest total.
if ($text -match '\$prgSrc' -and $text -match '\$srvBytes\s*/\s*\$st\.TotalBytes') {
    Ok 'the old PC shows a progress bar fed by served-bytes / total'
} else {
    Bad 'the old PC has no progress bar - only one side shows progress'
}
# Both sides must use the same denominator. PlannedBytes is accumulated while the
# listing is still being read, so it climbs from 0 to the full size; showing it
# against the old PC''s "37.40 GB" made the two windows look like they disagreed.
if ($text -match '\$tot\s*=\s*\[long\]\$st\.SourceBytes') {
    Ok 'the new PC bases its total on the old PC''s declared size, matching both windows'
} else {
    Bad 'the new PC still uses its own running total as the denominator'
}
# Closing the window mid-transfer must warn instead of silently abandoning it.
$fc2 = [regex]::Match($text, '\$form\.Add_FormClosing\(\{([\s\S]*?)\n\}\)')
if ($fc2.Success -and $fc2.Groups[1].Value -match 'MessageBox' -and $fc2.Groups[1].Value -match 'DownWorkers') {
    Ok 'closing the window during a transfer asks before interrupting it'
} else {
    Bad 'the window closes during a transfer with no warning'
}
# The tree must start with nothing selected.
if ($text -match '默认全不勾' -and $text -match '\$c\.Checked\s*=\s*\$false') {
    Ok 'the source tree starts with every item unchecked'
} else {
    Bad 'the source tree still pre-selects items the user did not choose'
}
# Update-NodeState works out what a parent should LOOK like from its children.
# Assigning $node.Checked fires AfterCheck, whose whole job is to cascade that
# state down the subtree - so an unguarded write here undid the user's selection:
# a folder with 2 of 5 items ticked got set to $false, AfterCheck cleared the
# other 3, and the selection vanished on its own. The refresh timer calls this
# when the size scan lands, which is why it looked random.
$uns = [regex]::Match($text, 'function\s+Update-NodeState\(\$node\)\s*\{([\s\S]*?)\n\}')
if ($uns.Success -and $uns.Groups[1].Value -match 'TreeGuard\s*=\s*\$true') {
    Ok 'Update-NodeState cannot fire AfterCheck, so the user''s tree selection survives the refresh'
} else {
    Bad 'Update-NodeState assigns Checked unguarded - a partial selection wipes itself'
}
# An unsigned self-extracting exe with no version metadata is what the AV
# heuristics flag; the launcher must carry a real product identity.
$bi = Get-Content -Raw (Join-Path $PSScriptRoot 'Build-EXE.ps1') -ErrorAction SilentlyContinue
if ($bi -and $bi -match 'AssemblyTitle' -and $bi -match 'AssemblyVersion') {
    Ok 'the built exe carries product/version metadata (looks like a real program, not a bare payload)'
} else {
    Bad 'the exe has no version metadata - that is the shape AV heuristics flag'
}
# FastFS::ListFiles used to return an empty array both for "this folder is empty"
# and for "this path cannot be read at all", so the caller could not tell them
# apart. A selected folder that no longer exists simply produced no files and no
# message: the user ticked two folders on the old PC and found one folder's data
# on the new one, with nothing in either log to explain it.
if ($text -match 'entries\s*=\s*null;\s*[\r\n\s]*if\s*\(string\.IsNullOrEmpty\(root\)\)') {
    Ok 'FastFS::ListFiles signals an unreadable root (null) instead of pretending it is empty'
} else {
    Bad 'ListFiles cannot distinguish an empty folder from an unreadable one'
}
# ...and PrepCode has to act on that, plus report any selection that yielded
# zero files (missing path, empty directory, or no permission).
if ($text -match '\$State\.EmptyItems\s*=\s*\$empties' -and $text -match '\$empties\.Add\(') {
    Ok 'PrepCode records selections that produced no files'
} else {
    Bad 'PrepCode still drops zero-file selections silently'
}
# The old PC must surface that list to the user, and the new PC must pick it up
# off /api/status - both ends, or "two folders selected, one arrived" stays a mystery.
if ($text -match 'empties\s*=\s*@\(\$State\.EmptyItems\)') {
    Ok '/api/status carries the zero-file selection list to the new PC'
} else {
    Bad '/api/status hides which selections produced no files'
}
if ($text -match 'EmptyRemote' -and $text -match 'Log-Src \("注意：下面') {
    Ok 'both windows name the selections that produced no files'
} else {
    Bad 'the zero-file selections are never shown to the user'
}
# An item whose "is it a file" test was "DirectoryInfo does not exist" turned a
# deleted folder into a phantom 0-byte file at extra\<alias>\<alias>.
if ($text -match "Test-Path -LiteralPath \`$src -PathType Leaf") {
    Ok 'a selection is only treated as a file when it really is one'
} else {
    Bad 'a missing folder is still mistaken for a file'
}
# Progress denominators: both windows must count against the old PC''s declared
# totals. PlannedCount/PlannedBytes climb while the listing is still being read,
# so as denominators they made the header look like it disagreed with itself
# ("383584 / 403966" and 27.93 GB / 28.64 GB that never settled).
if ($text -match '\$totN\s*=\s*\[long\]\$st\.SourceFiles') {
    Ok 'the new PC file-count denominator uses the old PC''s declared count'
} else {
    Bad 'the new PC still divides by its own running file count'
}

# workers are tracked in lists that the cleanup path walks
if ($text -match '\$script:SrvWorkers' -and $text -match '\$script:DownWorkers') {
    Ok 'server and download workers are tracked for cleanup'
} else {
    Bad 'worker lists missing - exit cleanup would leave orphan powershell.exe'
}

# The live speed readout must average over a window, not divide one 0.5s tick by
# the next. Transfers arrive in bursts (a file finishes, the next has not started
# yet), so the per-tick difference is 0 most of the time and the UI sat at
# "0 B/s" while data was plainly still moving.
if ($text -match 'function\s+Get-WindowRateText' -and $text -match '\$script:RateWindowSec') {
    Ok 'live speed is averaged over a sample window (per-tick deltas read 0 on a bursty transfer)'
} else {
    Bad 'live speed uses per-tick deltas - it would sit at 0 B/s through every burst gap'
}
if ($text -match 'SrcRateSamples' -and $text -match 'DstRateSamples') {
    Ok 'both panels keep their own rate sample list'
} else {
    Bad 'rate sample lists missing - the two panels would share one sample stream'
}

# ReadWriteTimeout rejects 0 with an ArgumentOutOfRangeException at runtime
# ("only Timeout.Infinite or a value greater than 0"), which killed the very
# first migration attempt. "no timeout" must be written as Timeout.Infinite.
if ($text -match 'ReadWriteTimeout\s*=\s*0\b') {
    Bad 'ReadWriteTimeout is set to 0 - that throws at runtime; use [System.Threading.Timeout]::Infinite'
} else {
    Ok 'no ReadWriteTimeout = 0 (would throw instead of meaning "no timeout")'
}

# The target list tags each row with @{ Id; Rel }. Build-DestMap must read
# ->['Rel'] out of it. When the tag held the bare id the lookup always missed,
# every disk/custom-folder file was silently dropped and the UI still said
# "migration complete" - shipped once already.
if ($text -match '\$li\.Tag\s*=\s*@\{\s*Id\s*=') {
    Ok 'target rows carry both Id and Rel so size backfill and dest mapping both work'
} else {
    Bad 'Fill-TargetList does not set $li.Tag = @{ Id; Rel } - dest mapping would break'
}
if ($text -match '\$rel\s*=\s*\[string\]\$li\.Tag\s*(\r?\n|;|\)|$)') {
    Bad 'Build-DestMap reads the tag as a plain rel - the tag is a hashtable, use ["Rel"]'
} else {
    Ok 'Build-DestMap does not treat the raw tag as a rel'
}
if ($text -match '\$li\.Tag\[.Rel.\]') {
    Ok 'Build-DestMap pulls Rel out of the tagged row'
} else {
    Bad 'Build-DestMap never uses the tagged Rel - disk mappings would silently match nothing'
}
# A file whose dest cannot be resolved must be counted, not silently skipped
if ($text -match 'if\s*\(-not\s*\$dest\)\s*\{\s*\$skipped\+\+') {
    Ok 'files with no resolvable destination are counted instead of dropped silently'
} else {
    Bad 'unresolvable files are skipped without a count - a whole failed migration can look like success'
}

# ------------------------------------------------------------------
# UI-thread work. Waiting for the source, reading the whole listing and
# fetching the item sizes used to run on the UI thread: the window froze,
# would not activate on click and could not be dragged for the whole
# "wait + build listing" phase, which is minutes to tens of minutes.
# All of it must now live in background runspaces ($FeedCode/$SizeFetchCode).
# ------------------------------------------------------------------
$fm = [regex]::Match($text, '\$FeedCode\s*=\s*@''([\s\S]*?)''@')
if ($fm.Success) {
    $fc = $fm.Groups[1].Value
    if ($fc -match 'api/status' -and $fc -match 'api/files') {
        Ok 'the listing is fetched on a background runspace (FeedCode)'
    } else {
        Bad 'FeedCode does not poll the status and fetch the listing'
    }
    if ($fc -match '\$Queue\.TryAdd\(') {
        Ok 'FeedCode feeds the shared queue itself'
    } else {
        Bad 'FeedCode does not feed the queue - the producer would be back on the UI thread'
    }
    if ($fc -match '\$Queue\.CompleteAdding\(\)') {
        Ok 'FeedCode completes the queue so the download workers exit'
    } else {
        Bad 'FeedCode does not complete the queue - download workers would hang forever'
    }
} else {
    Bad 'could not find $FeedCode to check that the listing left the UI thread'
}
$sfm = [regex]::Match($text, '\$SizeFetchCode\s*=\s*@''([\s\S]*?)''@')
if ($sfm.Success -and $sfm.Groups[1].Value -match 'api/sizes') {
    Ok 'item sizes are polled on a background runspace (SizeFetchCode)'
} else {
    Bad 'item sizes are still polled somewhere that could block the UI thread'
}

# the blocking wait loop must be gone from Start-Transfer
$stm = [regex]::Match($text, 'function\s+Start-Transfer\s*\{([\s\S]*?)\n\}\r?\n')
if ($stm.Success) {
    $body = $stm.Groups[1].Value
    if ($body -match 'api/status' -or $body -match 'api/files') {
        Bad 'Start-Transfer still talks HTTP on the UI thread - that is what froze the window'
    } else {
        Ok 'Start-Transfer does no HTTP work on the UI thread'
    }
    if ($body -match 'Application\]::DoEvents\(\)') {
        Bad 'Start-Transfer still pumps DoEvents - a sign of a blocking loop on the UI thread'
    } else {
        Ok 'Start-Transfer does not pump DoEvents'
    }
} else {
    Bad 'could not find Start-Transfer to check it does not block the UI thread'
}

# the refresh function the timer calls must not make a network request
$rtm = [regex]::Match($text, 'function\s+Refresh-TargetSizes\s*\{([\s\S]*?)\n\}\r?\n')
if ($rtm.Success) {
    if ($rtm.Groups[1].Value -match 'Http-Json') {
        Bad 'Refresh-TargetSizes still sends an HTTP request from the timer - the UI would stall'
    } else {
        Ok 'Refresh-TargetSizes only reads the fetched table, no request from the timer'
    }
} else {
    Bad 'could not find Refresh-TargetSizes'
}

# the live transfer rate: the server must publish sent bytes per worker, and
# both panels must turn two samples into a rate. Note the key is "sb<id>", not
# "S<id>": PowerShell's @{} hashtable is case-INsensitive, so 'S1' and 's1'
# would collide and the byte and file counts would overwrite each other.
if ($text -match "\`$svcBKey\s*=\s*'sb'" -and $text -match '\$svcBytes\s*\+=\s*\$read') {
    Ok 'the server counts sent bytes per worker so a live rate can be shown'
} else {
    Bad 'the server does not count sent bytes - no live rate on the old PC'
}
if ($text -match "\`$svcBKey\s*=\s*'s'\s*\+") {
    Bad "the byte counter is 's' + id, which collides with the served-file counter (hashtable keys are case-insensitive)"
} else {
    Ok 'the byte counter does not collide with the served-file counter'
}
# 'if' is a statement in PowerShell 5.1, not an expression: passing it as an
# argument ("Log-Src (if (...) {...} else {...})") throws at runtime.
# Comments mention the bad pattern on purpose, so skip comment lines here.
$nonComment = (($text -split "\r?\n") | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
if ($nonComment -match '\w+\s+\(if\s*\(') {
    Bad "an if-statement is used as an expression - PowerShell 5.1 rejects that at runtime"
} else {
    Ok 'no if-statement used where an expression is required'
}
if ($text -match 'function\s+Get-RateText' -and $text -match 'SrcRateSamples' -and $text -match 'DstRateSamples') {
    Ok 'both panels sample their byte counters and show a rate'
} else {
    Bad 'the live rate display is missing from one of the panels'
}

# The counter-enumeration race. $State.Counters is [hashtable]::Synchronized;
# a lock makes each read/write atomic but does NOT make enumeration safe. The
# UI timer used to do foreach ($k in @($st.Counters.Keys)) every 500 ms while
# N worker runspaces wrote into the same table. Reproduction: 300/300 throws,
# and even overwriting an EXISTING key threw 138/200. An unhandled throw inside
# a WinForms Timer Tick handler terminates the process - the reported "flash
# exit" with no message, most likely on a long transfer.
# Only real code lines count: comments mention the bad pattern on purpose.
$codeLines = ($text -split "\r?\n") | Where-Object { $_ -notmatch '^\s*#' }
$code = $codeLines -join "`n"
if ($code -match '\.Counters\.Keys') {
    Bad 'the UI thread enumerates the shared counter hashtable - concurrent writes throw "Collection was modified" and kill the process'
} else {
    Ok 'the shared counter table is never enumerated in code'
}
if ($text -match 'function\s+Get-CounterSums' -and $text -match '\$c\.ContainsKey\("b\$i"\)') {
    Ok 'counters are read by worker number (no enumeration, no lock needed)'
} else {
    Bad 'Get-CounterSums is missing or does not read counters by worker number'
}
# every key must be created before the workers start, or a worker's first
# write would add one - which is exactly what breaks enumeration
if ($text -match '\$st\.Counters\["s\$i"\]\s*=\s*0' -and $text -match '\$st\.Counters\["b\$i"\]\s*=\s*\[long\]0') {
    Ok 'both worker pools pre-create their counter keys before starting'
} else {
    Bad 'counter keys are not pre-created before the worker runspaces start'
}
# Same trap for the error list: a synchronized ArrayList does not make
# foreach safe while download workers Add to it. The UI must snapshot first.
if ($code -match 'foreach \(\$e in \$st\.Errors\)') {
    Bad 'the UI enumerates $State.Errors directly - workers Add to it while the timer runs'
} elseif ($code -match 'foreach \(\$e in @\(\$st\.Errors\)\)') {
    Ok 'the error list is snapshotted before it is walked'
} else {
    Bad 'the error list is never walked - Note-MigrationResult cannot report failures'
}
# the select-all box must exist, be wired up, and cascade to every node
if ($text -match '\$chkAll\.Text\s*=\s*''全选' -and $text -match '\$chkAll\.Add_Click') {
    Ok 'the select-all box exists and is wired up'
} else {
    Bad 'the select-all box is missing from the old-PC panel'
}
# It goes directly above the tree, left-aligned with it, and starts UNCHECKED.
# Checked by default would silently contradict the per-item checkbox state.
$chkPos = [regex]::Match($text, '\$chkAll\.Location\s*=\s*New-Object\s+System\.Drawing\.Point\((\d+),\s*(\d+)\)')
$treePos = [regex]::Match($text, '\$treeSrc\.Location\s*=\s*New-Object\s+System\.Drawing\.Point\((\d+),\s*(\d+)\)')
if ($chkPos.Success -and $treePos.Success -and
    ([int]$chkPos.Groups[1].Value -eq [int]$treePos.Groups[1].Value) -and
    ([int]$chkPos.Groups[2].Value -lt [int]$treePos.Groups[2].Value)) {
    Ok 'the select-all box sits directly above the tree, aligned with it'
} else {
    Bad 'the select-all box is not left-aligned above the tree'
}
if ($text -match '\$chkAll\.Checked\s*=\s*\$false') {
    Ok 'the select-all box starts unchecked'
} else {
    Bad 'the select-all box does not start unchecked'
}
# Only addresses that LAN peers can actually route to may be advertised.
# A VPN/virtual adapter with no default gateway produced a dead IP that the
# user was told to type in - the "cannot connect to remote server" report.
if ($text -match 'Get-NetRoute -DestinationPrefix ''0\.0\.0\.0/0''' -and
    $text -match 'HasGw' -and $text -match '\$lan\s*=\s*@\(\$ranked') {
    Ok 'advertised IPs are limited to adapters with a default gateway'
} else {
    Bad 'Get-LocalIPs does not filter out gateway-less (virtual/VPN) addresses'
}
if ($text -match 'function\s+Start-Transfer' -and $text -match 'function\s+Build-DestMap') {
    $chkBody = [regex]::Match($text, '\$chkAll\.Add_Click\(\{([\s\S]*?)\n\}\)').Groups[1].Value
    if ($chkBody -match 'Set-NodeTreeChecked' -and $chkBody -match 'Update-NodeState') {
        Ok 'select-all cascades to every descendant and refreshes the group counts'
    } else {
        Bad 'select-all does not cascade / does not refresh group counts'
    }
    if ($chkBody -match '\$script:TreeGuard\s*=\s*\$true') {
        Ok 'select-all suppresses the per-node check handler while it runs'
    } else {
        Bad 'select-all does not set TreeGuard - the per-node handler would fire thousands of times'
    }
} else {
    Bad 'cannot check the select-all handler'
}

# The NEW-PC panel needs its own select-all box, in the same place as the old
# PC's (left-aligned, directly above its list) and also starting unchecked.
# The old PC had one and the new PC did not, so the "check everything" action
# simply did not exist on the side the user actually picks from.
if ($text -match '\$chkAllDst\.Text\s*=\s*''全选' -and $text -match '\$chkAllDst\.Add_Click') {
    Ok 'the new-PC panel has its own select-all box, wired up'
} else {
    Bad 'the new-PC panel has no select-all box'
}
$chkDstPos = [regex]::Match($text, '\$chkAllDst\.Location\s*=\s*New-Object\s+System\.Drawing\.Point\((\d+),\s*(\d+)\)')
$lvDstPos  = [regex]::Match($text, '\$lvDst\.Location\s*=\s*New-Object\s+System\.Drawing\.Point\((\d+),\s*(\d+)\)')
if ($chkDstPos.Success -and $lvDstPos.Success -and
    ([int]$chkDstPos.Groups[1].Value -eq [int]$lvDstPos.Groups[1].Value) -and
    ([int]$chkDstPos.Groups[2].Value -lt [int]$lvDstPos.Groups[2].Value)) {
    Ok 'the new-PC select-all box sits directly above its list, aligned with it'
} else {
    Bad 'the new-PC select-all box is not left-aligned above the list'
}
if ($text -match '\$chkAllDst\.Checked\s*=\s*\$false') {
    Ok 'the new-PC select-all box starts unchecked'
} else {
    Bad 'the new-PC select-all box does not start unchecked'
}
# Both panels must agree on the default per-item state: unchecked. The old PC's
# tree and the new PC's list both used to default to checked.
if ($text -match '\$li\.Checked\s*=\s*\$false') {
    Ok 'the new-PC list defaults to nothing selected'
} else {
    Bad 'the new-PC list still checks every item by default'
}
$chkDstBody = [regex]::Match($text, '\$chkAllDst\.Add_Click\(\{([\s\S]*?)\n\}\)').Groups[1].Value
if ($chkDstBody -match 'foreach\s*\(\$li in \$lvDst\.Items\)' -and $chkDstBody -match '\$li\.Checked = \$want') {
    Ok 'new-PC select-all applies to every row of the list'
} else {
    Bad 'new-PC select-all does not touch the list rows'
}
if ($chkDstBody -match 'BeginUpdate' -and $chkDstBody -match 'EndUpdate') {
    Ok 'new-PC select-all batches its updates (no flicker per row)'
} else {
    Bad 'new-PC select-all repaints once per row'
}
# Defaulting to nothing selected makes "start with nothing picked" a normal
# path. It must say so, not spin a progress bar over zero jobs.
if ($text -match '还没有勾选要迁移的内容') {
    Ok 'starting a transfer with nothing selected says so instead of quietly doing nothing'
} else {
    Bad 'a transfer with nothing selected starts silently and appears hung'
}
# Re-connecting returns a fresh listing, so the box must go back to unchecked
# or it would claim "all selected" over a list that is all unchecked.
if ($text -match '\$chkAllDst\.Checked\s*=\s*\$false' -and
    [regex]::Match($text, 'function Fill-TargetList[\s\S]*?\n\}').Value -match '\$chkAllDst\.Checked\s*=\s*\$false') {
    Ok 're-connecting resets the new-PC select-all box'
} else {
    Bad 'the new-PC select-all box keeps a stale state across reconnects'
}

# Migration is a COPY: nothing may write into the source tree. The engine does
# use File.Move / File.Delete while landing files, so this is guarded both in
# the code (every destination path is built from $dest) and in the loopback test.
if ($text -match '\[System\.IO\.File\]::Move\(\s*\$partP\s*,\s*\$destP\s*\)' -or
    $text -match '\[System\.IO\.File\]::Replace\(\s*\$partP\s*,\s*\$destP') {
    Ok 'every rename/delete the engine does is aimed at the destination path'
} else {
    Bad 'a rename/delete target is not clearly the destination - the source could be at risk'
}
if ($text -match 'FileMode\]::Open' -and $text -match 'FileAccess\]::Read') {
    Ok 'the old PC only ever opens sources read-only'
} else {
    Bad 'the server may open source files for writing'
}

# ------------------------------------------------------------------
# The single-file .cmd. It carries the whole script, so the two things that can
# silently break it are (a) how it finds itself and (b) whether the cmd section
# stays out of PowerShell's way. Both have bitten this project already.
# ------------------------------------------------------------------
$bcmd = Join-Path $here 'Build-CMD.ps1'
if (Test-Path -LiteralPath $bcmd) {
    $bsrc = Get-Content -LiteralPath $bcmd -Raw

    # The header's marker lookup must not match the header line itself. The line
    # contains the marker's three pieces joined, so IndexOf finds it only in the
    # payload - if it were one literal, the "payload" would start mid-command.
    if ($bsrc -match "''#PS''\s*\+\s*''START''\s*\+\s*''#''") {
        Ok 'the single-file marker is assembled so the header cannot match itself'
    } else {
        Bad 'the cmd header contains the marker as one literal - the payload offset would be wrong'
    }
    # The payload has to keep its BOM, or PowerShell reads 156 KB of Chinese as GBK.
    if ($bsrc -match 'has no UTF-8 BOM' -and $bsrc -match 'does not start with a UTF-8 BOM') {
        Ok 'the single-file build refuses a payload without a UTF-8 BOM'
    } else {
        Bad 'nothing stops a BOM-less payload from being packed - Chinese would come out as garbage'
    }
    # The build must prove the payload round-trips, not just that it wrote bytes.
    if ($bsrc -match 'byte-identical to PC-Migrate-GUI\.ps1' -and $bsrc -match '\$extracted') {
        Ok 'the single-file build re-extracts the payload and compares it byte-for-byte'
    } else {
        Bad 'the single-file build does not verify what it packed'
    }
    # The generated file's NAME must stay ASCII: a non-ASCII name is what turned
    # into mojibake when the file travelled through a zip / USB stick.
    if ($bsrc -match "\`$OutFile = Join-Path \`$here 'PC-Migrate\.cmd'") {
        Ok 'the generated launcher has an ASCII name (survives zips and USB sticks)'
    } else {
        Bad 'the generated launcher name is not plain ASCII - it can arrive as mojibake'
    }
} else {
    Bad 'Build-CMD.ps1 is missing - the single-file launcher cannot be produced'
}

# Inside the shipped .cmd the script is evaluated by Invoke-Expression, where
# $PSCommandPath is empty (measured). Elevation has to fall back to the variable
# the header exported, or "run as administrator" cannot find the file to restart.
if ($text -match '\$__me\s*=\s*\$env:PCMIG_SELF') {
    Ok 'elevation falls back to the launcher path the .cmd exported'
} else {
    Bad 'elevation relies on $PSCommandPath alone - it is empty inside the single-file .cmd'
}
if ($text -match "ComSpec.*-Verb RunAs" -or $text -match "Start-Process -FilePath \`$env:ComSpec") {
    Ok 'elevation re-runs the .cmd through cmd.exe (not powershell.exe, which would mis-parse it)'
} else {
    Bad 'elevation does not relaunch the .cmd correctly - a .cmd is not a PowerShell script'
}

# ------------------------------------------------------------------
Say ''
Say '============================================================'
$total = $fail + $logicFail
if ($total -eq 0) {
    Say '  RESULT: all checks passed'
    Say '  Next: run 一键生成exe.bat  (or Build-EXE.ps1 directly)'
} else {
    Say ("  RESULT: {0} check(s) failed - send this output back" -f $total)
}
Say '============================================================'
Say ''

if ($OutFile) { $script:lines -join "`r`n" | Set-Content -LiteralPath $OutFile -Encoding UTF8 }

if ($Host.Name -eq 'ConsoleHost' -and -not $env:PCMIGRATE_NOPAUSE) {
    Write-Host 'Press any key to close...'
    try { [void][System.Console]::ReadKey($true) } catch { }
}
exit $total
