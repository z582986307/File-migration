<#
.SYNOPSIS
    新电脑迁移「导入端」脚本：读取 Export-PC.ps1 生成的迁移包并还原。

.DESCRIPTION
    还原用户文件、自选目录/文件、应用配置、Wi-Fi、环境变量、hosts、打印机、
    计划任务、字体、驱动，可选自动重装软件（winget）。
    强调：这里不还原「已安装的程序本体」——那只能重装，见 -InstallApps。

.NOTES
    请以「管理员身份运行」的 PowerShell 执行。

    自选目录的落点（按优先级）：
      默认          还原到旧电脑上的原绝对路径（例如 D:\claude-project）
      -DriveMap     旧盘符 → 新盘符，例如 -DriveMap @{ 'D' = 'E' } 把 D:\x 还原到 E:\x
      -ExtraRoot    全部塞到一个根目录下，例如 -ExtraRoot F:\Restored
                    （新电脑没有对应的 D 盘时最省事，程序按「包内名字」建子目录）

.EXAMPLE
    .\Import-PC.ps1 -Source E:\PCMigrate\PCMigrate-EDY-20261130-1030
    .\Import-PC.ps1 -Source E:\PCMigrate\PCMigrate-EDY-20261130-1030 -DriveMap @{ 'D' = 'E' }
    .\Import-PC.ps1 -Source E:\PCMigrate\PCMigrate-EDY-20261130-1030 -ExtraRoot F:\Restored -FixOldPaths
    .\Import-PC.ps1 -Source E:\PCMigrate\PCMigrate-EDY-20261130-1030 -InstallApps
#>

[CmdletBinding()]
param(
    # Export-PC.ps1 生成的那个迁移包目录本身
    [Parameter(Mandatory = $true)][string]$Source,

    # 旧盘符 → 新盘符，例如 @{ 'D' = 'E' ; 'E' = 'F' }
    [hashtable]$DriveMap,

    # 把自选目录全部还原到这个根目录下（优先于原绝对路径，DriveMap 仍优先于本项）
    [string]$ExtraRoot,

    # 不还原自选目录（只还原用户文件和配置）
    [switch]$SkipExtra,

    # 自动用 winget 批量重装软件（耗时很长，建议先手动跑一遍看清单）
    [switch]$InstallApps,

    # 在 AppData\Roaming 的文本配置里，把旧用户名路径替换成新用户名
    # （两台电脑用户名不同时才有用，属于尽力而为，会逐文件记录到日志）
    [switch]$FixOldPaths,

    # 不覆盖新电脑上已存在的同名文件（更保守）
    [switch]$NoOverwrite
)

$ErrorActionPreference = 'Continue'
$Home2 = $env:USERPROFILE
$rcLog = Join-Path $env:TEMP 'import-robocopy.log'

function Section([string]$t) { Write-Host "`n=== $t ===" -ForegroundColor Cyan }

function Copy-Back {
    param([string]$Src, [string]$Dst)
    if (-not (Test-Path -LiteralPath $Src)) { Write-Host "  跳过（不存在）：$Src" -ForegroundColor DarkGray; return }
    $rc = @($Src, $Dst, '/E', '/COPY:DAT', '/DCOPY:DAT', '/R:1', '/W:1', '/XJ',
            '/MT:16', '/NFL', '/NDL', '/NP', "/LOG+:$rcLog")
    if ($NoOverwrite) { $rc += '/XC' }   # 只补充新电脑上没有的文件
    & robocopy @rc | Out-Null
    if ($LASTEXITCODE -gt 7) { Write-Warning "robocopy 返回 $LASTEXITCODE：$Src" }
}

# ---------- 准备 ----------
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
        ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Warning '当前不是管理员权限：hosts、打印机、驱动、计划任务会失败。'
}
$Source = (Resolve-Path -LiteralPath $Source).Path.TrimEnd('\')
$usersDir = Join-Path $Source 'users'
if (-not (Test-Path $usersDir)) { throw "这不像一个迁移包目录（找不到 users 子目录）：$Source" }

$oldUserDir = Get-ChildItem $usersDir -Directory | Select-Object -First 1
$oldName    = $oldUserDir.Name
$oldHome    = $oldUserDir.FullName
$stamp      = Get-Date -Format 'yyyyMMdd-HHmm'
Start-Transcript -Path (Join-Path $env:TEMP "import-$stamp.log") -Append | Out-Null

Write-Host "迁移包：$Source" -ForegroundColor Green
Write-Host "源用户名：$oldName  →  当前用户名：$($env:USERNAME)"
if ($oldName -ne $env:USERNAME) {
    Write-Warning '两台电脑用户名不同：应用配置里的绝对路径可能指向旧用户名。'
    Write-Warning '多数软件会重建配置；如需修复，可加 -FixOldPaths 重跑这一步。'
}
if ($DriveMap) {
    Write-Host ("盘符映射：{0}" -f (($DriveMap.GetEnumerator() | ForEach-Object { "$($_.Key):→$($_.Value):" }) -join '  '))
}

# ---------- 1. 用户文件 ----------
Section '1/10 用户文件'
$KnownFolders = @('Desktop','Documents','Downloads','Pictures','Videos','Music',
                  'Favorites','Links','Contacts','Saved Games','Searches','3D Objects')
foreach ($d in $KnownFolders) { Copy-Back (Join-Path $oldHome $d) (Join-Path $Home2 $d) }
if (Test-Path (Join-Path $oldHome 'OneDrive')) { Copy-Back (Join-Path $oldHome 'OneDrive') (Join-Path $Home2 'OneDrive') }

# ---------- 2. 自选目录 / 文件（核心） ----------
Section '2/10 自选目录与文件'
$extraCsv = Join-Path $Source 'extra-paths.csv'
if ($SkipExtra) {
    Write-Host '  -SkipExtra 已开启，跳过' -ForegroundColor DarkGray
} elseif (-not (Test-Path $extraCsv)) {
    Write-Host '  迁移包里没有自选目录（未使用 -ExtraPaths / extra-paths.txt）' -ForegroundColor DarkGray
} else {
    $records = Import-Csv $extraCsv
    Write-Host ("  共 {0} 项，开始还原…" -f $records.Count) -ForegroundColor White
    $okCount = 0; $failCount = 0
    foreach ($r in $records) {
        $srcPath = $r.SourcePath
        $pkgPath = Join-Path $Source $r.PackagePath
        if (-not (Test-Path -LiteralPath $pkgPath)) {
            Write-Warning "  包内缺失：$($r.PackagePath)（源：$srcPath）"; $failCount++; continue
        }

        # 决定还原到哪儿
        $dest = $null
        if ($DriveMap -and $srcPath -match '^([A-Za-z]):(.*)$') {
            $oldDrive = $Matches[1].ToUpper()
            $rest     = $Matches[2]
            if ($DriveMap.ContainsKey($oldDrive) -or $DriveMap.ContainsKey($oldDrive.ToLower())) {
                $newDrive = if ($DriveMap.ContainsKey($oldDrive)) { $DriveMap[$oldDrive] } else { $DriveMap[$oldDrive.ToLower()] }
                $newDrive = $newDrive.ToString().TrimEnd(':').ToUpper()
                $dest = "$newDrive`:$rest"
            }
        }
        if (-not $dest -and $ExtraRoot) {
            $dest = Join-Path $ExtraRoot $r.Alias
        }
        if (-not $dest) {
            # 默认：原绝对路径
            $dest = $srcPath
            $drive = if ($dest -match '^([A-Za-z]):') { $Matches[1].ToUpper() } else { $null }
            if ($drive -and -not (Test-Path "$drive`:\")) {
                Write-Warning ("  目标盘 {0}: 不存在：{1}" -f $drive, $dest)
                Write-Warning  "    → 请加 -DriveMap @{ '$drive' = '新盘符' } 或 -ExtraRoot <根目录> 后重跑"
                $failCount++; continue
            }
        }

        try {
            if ($r.ItemType -eq 'File') {
                $parent = Split-Path -Parent $dest
                New-Item -ItemType Directory -Force -Path $parent | Out-Null
                Copy-Item -LiteralPath (Get-ChildItem -LiteralPath $pkgPath -File | Select-Object -First 1).FullName `
                    -Destination $dest -Force
            } else {
                Copy-Back $pkgPath $dest
            }
            Write-Host ("  ✔ {0}`n      → {1}" -f $srcPath, $dest) -ForegroundColor Green
            $okCount++
        } catch {
            Write-Warning ("  还原失败 {0} → {1}：{2}" -f $srcPath, $dest, $_.Exception.Message)
            $failCount++
        }
    }
    Write-Host ("  完成：成功 {0} 项，失败 {1} 项" -f $okCount, $failCount) -ForegroundColor Green
}

# ---------- 3. 应用配置 ----------
Section '3/10 应用配置 AppData'
Copy-Back (Join-Path $oldHome 'AppData\Roaming') (Join-Path $Home2 'AppData\Roaming')
foreach ($d in @('AppData\Local')) {
    $src = Join-Path $oldHome $d
    if (Test-Path $src) { Copy-Back $src (Join-Path $Home2 $d) }
}

# ---------- 4. 点文件 ----------
Section '4/10 开发/工具点文件'
foreach ($f in @('.ssh','.gitconfig','.git-credentials','.aws','.kube','.docker',
                 '.npmrc','.yarnrc','.wslconfig','.condarc','.vimrc','.config','.gnupg')) {
    Copy-Back (Join-Path $oldHome $f) (Join-Path $Home2 $f)
}

# ---------- 5. 可选：修复旧用户名路径 ----------
if ($FixOldPaths -and $oldName -ne $env:USERNAME) {
    Section '5/10 修复配置文件中的旧用户名路径'
    $textExt = @('.json','.js','.xml','.config','.ini','.txt','.cfg','.properties',
                 '.yml','.yaml','.toml','.ps1','.cmd','.bat','.env')
    $roaming = Join-Path $Home2 'AppData\Roaming'
    $hits = 0
    Get-ChildItem -LiteralPath $roaming -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Length -lt 1MB -and $textExt -contains $_.Extension.ToLower() } |
        ForEach-Object {
            try {
                $raw = Get-Content -LiteralPath $_.FullName -Raw -ErrorAction Stop
                if ($raw -match [regex]::Escape("Users\$oldName")) {
                    $new = $raw -replace [regex]::Escape("Users\$oldName"), "Users\$($env:USERNAME)"
                    Set-Content -LiteralPath $_.FullName -Value $new -NoNewline -ErrorAction Stop
                    $hits++
                    Write-Host "  已修复：$($_.FullName)" -ForegroundColor DarkGray
                }
            } catch { Write-Warning "  跳过 $($_.FullName)：$_" }
        }
    Write-Host "  共修复 $hits 个文件"
}

# ---------- 6. Wi-Fi ----------
Section '6/10 Wi-Fi 配置'
$wifi = Join-Path $Source 'wifi'
if (Test-Path $wifi) {
    $ok = 0
    Get-ChildItem "$wifi\*.xml" -ErrorAction SilentlyContinue | ForEach-Object {
        & netsh wlan add profile "filename=$($_.FullName)" user=all 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) { $ok++ }
    }
    Write-Host "  已导入 $ok 个 Wi-Fi 配置"
} else { Write-Host '  迁移包里没有 wifi 目录' -ForegroundColor DarkGray }

# ---------- 7. 环境变量 + hosts ----------
Section '7/10 环境变量与 hosts'
$envCsv = Join-Path $Source 'user-env.csv'
if (Test-Path $envCsv) {
    Import-Csv $envCsv | ForEach-Object {
        if ($_.Name -and $_.Name -notin @('TEMP','TMP','USERPROFILE','APPDATA','LOCALAPPDATA','HOMEPATH','HOMEDRIVE','USERNAME','USERDOMAIN')) {
            try { [Environment]::SetEnvironmentVariable($_.Name, $_.Value, 'User') }
            catch { Write-Warning "  环境变量设置失败：$($_.Name)" }
        }
    }
    Write-Host '  已还原用户环境变量'
}
$hosts = Join-Path $Source 'hosts'
if (Test-Path $hosts) {
    $target = "$env:WINDIR\System32\drivers\etc\hosts"
    Copy-Item $target "$target.bak-$stamp" -Force -ErrorAction SilentlyContinue
    Copy-Item $hosts $target -Force -ErrorAction SilentlyContinue
    Write-Host "  已还原 hosts（原文件已备份为 hosts.bak-$stamp）"
}

# ---------- 8. 打印机 ----------
Section '8/10 打印机（尽力而为）'
$portsCsv = Join-Path $Source 'printer-ports.csv'
if (Test-Path $portsCsv) {
    Import-Csv $portsCsv | Where-Object { $_.Protocol -eq 'TCP' -and $_.PrinterHostAddress } | ForEach-Object {
        try {
            if (-not (Get-PrinterPort -Name $_.Name -ErrorAction SilentlyContinue)) {
                Add-PrinterPort -Name $_.Name -PrinterHostAddress $_.PrinterHostAddress -ErrorAction Stop
                Write-Host "  已建端口：$($_.Name)"
            }
        } catch { Write-Warning "  端口失败 $($_.Name)：$_" }
    }
}
$printersCsv = Join-Path $Source 'printers.csv'
if (Test-Path $printersCsv) {
    Import-Csv $printersCsv | ForEach-Object {
        try {
            Add-Printer -Name $_.Name -DriverName $_.DriverName -PortName $_.PortName -ErrorAction Stop
            Write-Host "  已添加打印机：$($_.Name)"
        } catch { Write-Warning "  打印机失败 $($_.Name)（通常要先装驱动）：$($_.Exception.Message)" }
    }
}

# ---------- 9. 计划任务 + 字体 ----------
Section '9/10 计划任务与字体'
$tasksDir = Join-Path $Source 'tasks'
if (Test-Path $tasksDir) {
    $mySid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $n = 0
    Get-ChildItem "$tasksDir\*.xml" -ErrorAction SilentlyContinue | ForEach-Object {
        try {
            $xml = Get-Content $_.FullName -Raw
            # 任务 XML 里带旧机器的用户 SID，换成新机器的，否则注册会失败
            $xml = $xml -replace 'S-1-5-21-\d+-\d+-\d+-\d+', $mySid
            Register-ScheduledTask -Xml $xml -TaskName ([IO.Path]::GetFileNameWithoutExtension($_.Name)) `
                -Force -ErrorAction Stop | Out-Null
            $n++
        } catch { Write-Warning "  任务注册失败 $($_.Name)：$($_.Exception.Message)" }
    }
    Write-Host "  已注册 $n 个计划任务"
}

$fontsCsv = Join-Path $Source 'fonts\user-fonts.csv'
$fontTarget = "$env:LOCALAPPDATA\Microsoft\Windows\Fonts"
if (Test-Path $fontsCsv) {
    New-Item -ItemType Directory -Force -Path $fontTarget | Out-Null
    Copy-Item "$Source\fonts\*.ttf","$Source\fonts\*.otf","$Source\fonts\*.ttc" $fontTarget -Force -ErrorAction SilentlyContinue
    if (-not ('Mig.Font' -as [type])) {
        Add-Type -Namespace Mig -Name Font -MemberDefinition @'
[DllImport("gdi32.dll")] public static extern int AddFontResourceEx(string lpFileName, uint fl, IntPtr pdv);
[DllImport("user32.dll")] public static extern int SendMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
'@
    }
    $fk = 'HKCU:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts'
    New-Item -Path $fk -Force | Out-Null
    $cnt = 0
    Import-Csv $fontsCsv | ForEach-Object {
        $fileName = Split-Path $_.FontFile -Leaf
        $newPath  = Join-Path $fontTarget $fileName
        if (Test-Path -LiteralPath $newPath) {
            New-ItemProperty -Path $fk -Name $_.FontName -Value $newPath -PropertyType String -Force | Out-Null
            [Mig.Font]::AddFontResourceEx($newPath, 0x10, [IntPtr]::Zero) | Out-Null
            $cnt++
        }
    }
    [Mig.Font]::SendMessage([IntPtr]0xffff, 0x001D, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null
    Write-Host "  已注册 $cnt 个用户字体"
}

# ---------- 10. 驱动 + 软件 ----------
Section '10/10 驱动与软件'
$drvDir = Join-Path $Source 'drivers'
if (Test-Path $drvDir) {
    try {
        pnputil /add-driver "$drvDir\*.inf" /subdirs /install | Out-File "$env:TEMP\driver-import.log"
        Write-Host "  驱动导入完成（日志：$env:TEMP\driver-import.log）"
    } catch { Write-Warning "  驱动导入失败：$_" }
}

$wingetJson = Join-Path $Source 'apps\winget.json'
if ($InstallApps -and (Test-Path $wingetJson)) {
    Write-Host '  正在用 winget 批量重装软件，这一步会很慢…' -ForegroundColor Yellow
    winget import -i $wingetJson --accept-package-agreements --accept-source-agreements
} else {
    Write-Host '  软件未自动安装。清单在 apps\installed-software.csv，' -ForegroundColor Yellow
    Write-Host '  确认无误后可用：winget import -i "<迁移包>\apps\winget.json"' -ForegroundColor Yellow
}

# ---------- 收尾清单 ----------
Section '还需要你手动做的事'
@'
  1. Windows 激活：数字许可证跟微软账号走的（登录同一账号即可）；OEM 授权绑主板，无法转移。
  2. Office / Adobe / 各种付费软件：重新登录激活（密钥在 license-*.txt 里可查）。
  3. 浏览器：登录账号同步书签；若曾用 -IncludeLocalAppData 迁移过配置，注意配置目录版本兼容。
  4. 商店应用（微信、QQ UWP、Netflix 等）：从 Microsoft Store 重新安装。
  5. 检查设备管理器有无黄叹号，必要时用 drivers 目录里的驱动包补装。
  6. 全部确认无误后，删除迁移包（含明文 Wi-Fi 密码和产品密钥）。
'@ | Write-Host
Stop-Transcript | Out-Null
