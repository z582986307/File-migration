<#
.SYNOPSIS
    旧电脑迁移「导出端」脚本：把用户数据 + 自选目录 + 可迁移的配置 + 各种清单打包到一个目录。

.DESCRIPTION
    能搬走：用户文件、你自己指定的任意目录/文件、部分应用配置(AppData)、Wi-Fi 密码、
            打印机、计划任务、用户环境变量、自装字体、第三方驱动包、已安装软件清单、
            Windows 授权信息。
    搬不走：已安装桌面程序的本体（必须在新电脑重装）、Windows 系统本身、OEM 授权。

.NOTES
    请以「管理员身份运行」的 PowerShell 执行，否则驱动、授权、打印机三部分会失败。
    输出目录里含明文 Wi-Fi 密码和产品密钥，迁移完成后请删除，别长期放在移动硬盘上。

    自选目录三种给法（可叠加）：
      1) 命令行：  .\Export-PC.ps1 -Dest E:\PCMigrate -ExtraPaths 'D:\work','E:\素材'
      2) 清单文件：编辑脚本旁边的 extra-paths.txt（会自动读取），或用 -ExtraListFile 指定
      3) 交互式：  .\Export-PC.ps1 -Dest E:\PCMigrate -Interactive

.EXAMPLE
    .\Export-PC.ps1 -Dest E:\PCMigrate -ExtraPaths 'D:\claude-project','C:\Users\EDY\Pictures\手机照片'
    .\Export-PC.ps1 -Dest E:\PCMigrate -Interactive -IncludeLocalAppData
#>

[CmdletBinding()]
param(
    # 迁移包的存放位置（建议：移动硬盘 / 外置 SSD 的根目录）
    [Parameter(Mandatory = $true)][string]$Dest,

    # 你自己指定要搬的目录或文件，可以给多个
    [string[]]$ExtraPaths,

    # 清单文件：每行一个路径，可用「源路径 => 包内名字」起别名，# 开头是注释
    [string]$ExtraListFile,

    # 交互式：列出所有磁盘，手动输入要搬的目录
    [switch]$Interactive,

    # 额外排除的目录名 / 文件名（任意层级匹配），例如 -ExcludeNames 'node_modules','*.iso'
    [string[]]$ExcludeNames = @(),

    # 额外复制 AppData\Local 里的白名单（浏览器配置、OneDrive 缓存目录等）
    [switch]$IncludeLocalAppData,

    # 连 OneDrive 本地目录一起复制（默认不复制：新电脑登录账号后会重新同步，
    # 而且「仅在线」的文件会被强制下载，很慢很占空间）
    [switch]$IncludeOneDrive,

    # 跳过导出驱动包（驱动包通常几百 MB ~ 几 GB）
    [switch]$SkipDrivers,

    # 只导出配置清单，不复制用户文件和自选目录
    [switch]$SkipData
)

# ============ 可编辑配置 ============
# 整目录复制的用户文件夹
$KnownFolders = @('Desktop','Documents','Downloads','Pictures','Videos','Music',
                  'Favorites','Links','Contacts','Saved Games','Searches','3D Objects')

# 家目录下的点文件/点目录（开发与工具配置）
$DotEntries = @('.ssh','.gitconfig','.git-credentials','.aws','.kube','.docker',
                '.npmrc','.yarnrc','.wslconfig','.condarc','.vimrc','.config','.gnupg')

# 复制 AppData\Roaming 时要排除的缓存类目录（纯缓存，没有迁移价值）
$RoamingExcludeDirs = @('Cache','Cache2','Code Cache','GPUCache','CachedData','logs',
                        'Crashpad','tmp','Temp','Service Worker','DawnCache',
                        'ShaderCache','GrShaderCache','blob_storage')

# 自选目录默认排除的系统垃圾（避免选中 C:\ 或盘根目录时把回收站也搬走）
# 注意：这里一律用单引号，'$RECYCLE.BIN' 里的 $ 不能被 PowerShell 当变量展开
$ExtraJunkDirs  = @('$RECYCLE.BIN','System Volume Information','Config.Msi','Recovery',
                    'MSOCache','Windows.old','$WinREAgent','DumpStack.log.tmp')
$ExtraJunkFiles = @('pagefile.sys','hiberfil.sys','swapfile.sys','DumpStack.log',
                    'DumpStack.log.tmp')

# -IncludeLocalAppData 时要复制的 AppData\Local 白名单（相对 %LOCALAPPDATA% 的路径）
$LocalAllowList = @(
    'Google\Chrome\User Data',
    'Microsoft\Edge\User Data',
    'BraveSoftware\Brave-Browser\User Data',
    'Microsoft\OneDrive',
    'Microsoft\Windows\Fonts',
    'Microsoft\Windows\Themes',
    'Microsoft\Windows\CloudStore',
    'Packages'          # 商店/UWP 应用数据（微信、QQ 新版等），体积可能很大
)
# ====================================

$ErrorActionPreference = 'Continue'
$Home2   = $env:USERPROFILE
$me      = $env:USERNAME
$stamp   = Get-Date -Format 'yyyyMMdd-HHmm'
$root    = Join-Path $Dest "PCMigrate-$me-$stamp"
$dataDir = Join-Path $root "users\$me"
$extraDir = Join-Path $root 'extra'
$rcLog   = Join-Path $root 'robocopy.log'

function Section([string]$t) { Write-Host "`n=== $t ===" -ForegroundColor Cyan }
function Have([string]$c) { $null -ne (Get-Command $c -ErrorAction SilentlyContinue) }

function Copy-Tree {
    param(
        [string]$Src, [string]$Dst,
        [string[]]$ExcludeDirs = @(), [string[]]$ExcludeNames = @()
    )
    if (-not (Test-Path -LiteralPath $Src)) {
        Write-Host "  跳过（不存在）：$Src" -ForegroundColor DarkGray; return
    }
    $rc = @($Src, $Dst, '/E', '/COPY:DAT', '/DCOPY:DAT', '/R:1', '/W:1', '/XJ',
            '/MT:16', '/NFL', '/NDL', '/NP', "/LOG+:$rcLog")
    foreach ($d in $ExcludeDirs)  { $rc += @('/XD', $d) }
    foreach ($n in $ExcludeNames) { $rc += @('/XF', $n) }
    & robocopy @rc | Out-Null
    # robocopy: 0-7 是正常的各种"成功"，8 以上才是真出错
    if ($LASTEXITCODE -gt 7) { Write-Warning "robocopy 返回 $LASTEXITCODE：$Src" }
}

function Get-DirSizeMB([string]$p) {
    try {
        $b = (Get-ChildItem -LiteralPath $p -Recurse -File -Force -ErrorAction SilentlyContinue |
              Measure-Object -Property Length -Sum).Sum
        return [math]::Round($b / 1MB, 1)
    } catch { return -1 }
}

# 把绝对路径变成一个安全的包内名字：D:\claude-project -> D_claude-project
function Get-PackageName([string]$p) {
    $t = ($p -replace '[:\\/]+', '_').Trim('_')
    if (-not $t) { $t = 'root' }
    if ($t.Length -gt 80) { $t = $t.Substring(0, 80) }
    return $t
}

# ---------- 准备 ----------
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
        ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Warning '当前不是管理员权限。驱动导出、授权信息、打印机端口、hosts 可能失败。'
}
New-Item -ItemType Directory -Force -Path $root, $dataDir, $extraDir | Out-Null
Start-Transcript -Path (Join-Path $root 'export.log') -Append | Out-Null
Write-Host "导出到：$root" -ForegroundColor Green

# ---------- 0. 收集「自选目录」 ----------
# 优先级：命令行 -ExtraPaths  >  -ExtraListFile  >  脚本同目录的 extra-paths.txt
$extraItems = @()   # @{ Path = 绝对路径 ; Alias = 包内名字(可空) }

foreach ($p in $ExtraPaths) {
    if ($p) { $extraItems += [pscustomobject]@{ Path = $p.Trim(); Alias = $null } }
}

if (-not $ExtraListFile) {
    $defaultList = Join-Path $PSScriptRoot 'extra-paths.txt'
    if (Test-Path -LiteralPath $defaultList) { $ExtraListFile = $defaultList }
}
if ($ExtraListFile) {
    if (-not (Test-Path -LiteralPath $ExtraListFile)) {
        Write-Warning "清单文件不存在：$ExtraListFile"
    } else {
        Write-Host "读取目录清单：$ExtraListFile" -ForegroundColor DarkGray
        Get-Content -LiteralPath $ExtraListFile -Encoding UTF8 | ForEach-Object {
            $line = $_.Trim()
            if (-not $line -or $line.StartsWith('#')) { return }
            $parts = $line -split '=>', 2
            $item  = $parts[0].Trim().Trim('"')
            $alias = if ($parts.Count -gt 1) { $parts[1].Trim().Trim('"') } else { $null }
            if ($item) { $extraItems += [pscustomobject]@{ Path = $item; Alias = $alias } }
        }
    }
}

if ($Interactive) {
    Write-Host "`n当前磁盘：" -ForegroundColor Yellow
    Get-Volume | Where-Object { $_.DriveLetter -and $_.DriveType -eq 'Fixed' } |
        Sort-Object DriveLetter | ForEach-Object {
            Write-Host ("  {0}:  {1,-16} 可用 {2,8:N1} GB / 共 {3:N1} GB" -f `
                $_.DriveLetter, $_.FileSystemLabel, ($_.SizeRemaining/1GB), ($_.Size/1GB))
        }
    Get-Volume | Where-Object { $_.DriveLetter -and $_.DriveType -eq 'Removable' } |
        ForEach-Object { Write-Host ("  {0}:  {1,-16} (可移动，可用 {2:N1} GB)" -f $_.DriveLetter, $_.FileSystemLabel, ($_.SizeRemaining/1GB)) }
    Write-Host '输入要迁移的目录或文件（完整路径），一行一个，直接回车结束。' -ForegroundColor Yellow
    while ($true) {
        $line = Read-Host '路径'
        if (-not $line) { break }
        $extraItems += [pscustomobject]@{ Path = $line.Trim().Trim('"'); Alias = $null }
    }
}

# ---------- 1. 已安装软件清单 ----------
Section '1/14 已安装软件清单'
New-Item -ItemType Directory -Force -Path "$root\apps" | Out-Null
if (Have winget) {
    try {
        winget export -o "$root\apps\winget.json" --include-versions --accept-source-agreements |
            Out-File "$root\apps\winget-export.log"
        Write-Host '  已生成 winget.json（供新电脑 winget import 用）'
    } catch { Write-Warning "winget 导出失败：$_" }
} else { Write-Warning '未找到 winget（应用安装程序）。' }

$uninstallKeys = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
)
Get-ItemProperty $uninstallKeys -ErrorAction SilentlyContinue |
    Where-Object { $_.DisplayName } |
    Select-Object DisplayName, DisplayVersion, Publisher, InstallDate |
    Sort-Object DisplayName -Unique |
    Export-Csv "$root\apps\installed-software.csv" -NoTypeInformation -Encoding UTF8
Write-Host '  已生成 installed-software.csv（兜底清单，含 winget 不支持的软件）'

# ---------- 2. 用户文件 ----------
if (-not $SkipData) {
    Section '2/14 用户文件'
    foreach ($d in $KnownFolders) { Copy-Tree "$Home2\$d" "$dataDir\$d" }
    if ($IncludeOneDrive) { Copy-Tree "$Home2\OneDrive" "$dataDir\OneDrive" -ExcludeDirs @('.849C9593-D756-4E56-8D6E-42412F2A707B') }
    else { Write-Host '  已跳过 OneDrive（新电脑登录账号后会自行同步）' -ForegroundColor DarkGray }
} else { Section '2/14 用户文件（已跳过）' }

# ---------- 3. 自选目录 / 文件（核心） ----------
Section '3/14 自选目录与文件'
$rootFull = (Resolve-Path -LiteralPath $root).Path.TrimEnd('\')
$extraRecords = @()
$n = 0
if ($SkipData) {
    Write-Host '  -SkipData 已开启，跳过自选目录复制' -ForegroundColor DarkGray
} elseif ($extraItems.Count -eq 0) {
    Write-Host '  没有指定额外目录。用 -ExtraPaths / extra-paths.txt / -Interactive 都可以加。' -ForegroundColor DarkGray
} else {
    $usedNames = @{}
    foreach ($it in $extraItems) {
        $raw = $it.Path
        if (-not (Test-Path -LiteralPath $raw)) {
            Write-Warning "  跳过（不存在）：$raw"; continue
        }
        $srcFull = (Resolve-Path -LiteralPath $raw).Path.TrimEnd('\')
        $isDir   = (Get-Item -LiteralPath $srcFull -Force).PSIsContainer

        # 防止把迁移包自己拷进自己（选了 C:\ 或移动硬盘根目录时最容易踩）
        if ($srcFull -eq $rootFull -or $rootFull.StartsWith($srcFull + '\') -or
            $srcFull.StartsWith($rootFull + '\')) {
            Write-Warning "  跳过（与迁移包目录重叠，会造成无限递归）：$srcFull"; continue
        }

        $name = if ($it.Alias) { $it.Alias } else { Get-PackageName $srcFull }
        if ($usedNames.ContainsKey($name)) {
            $i = 2; while ($usedNames.ContainsKey("$name-$i")) { $i++ }
            $name = "$name-$i"
        }
        $usedNames[$name] = $true
        $pkgPath = "extra\$name"

        if ($isDir) {
            $sizeMB = Get-DirSizeMB $srcFull
            Write-Host ("  [目录] {0}  ({1:N1} MB)" -f $srcFull, $sizeMB) -ForegroundColor White
            Copy-Tree $srcFull (Join-Path $extraDir $name) `
                -ExcludeDirs ($ExtraJunkDirs + $ExcludeNames) -ExcludeNames ($ExtraJunkFiles + $ExcludeNames)
        } else {
            $sizeMB = [math]::Round((Get-Item -LiteralPath $srcFull -Force).Length / 1MB, 3)
            Write-Host ("  [文件] {0}  ({1:N3} MB)" -f $srcFull, $sizeMB) -ForegroundColor White
            New-Item -ItemType Directory -Force -Path (Join-Path $extraDir $name) | Out-Null
            Copy-Item -LiteralPath $srcFull -Destination (Join-Path $extraDir $name) -Force
        }

        $extraRecords += [pscustomobject]@{
            Index       = $n
            SourcePath  = $srcFull
            ItemType    = if ($isDir) { 'Dir' } else { 'File' }
            SizeMB      = $sizeMB
            PackagePath = $pkgPath
            Alias       = $name
        }
        $n++
    }
    if ($extraRecords.Count) {
        $extraRecords | Export-Csv "$root\extra-paths.csv" -NoTypeInformation -Encoding UTF8
        # 再写一份人类可读清单，方便对照检查
        $extraRecords | ForEach-Object { "{0}`t{1}`t{2} MB" -f $_.ItemType, $_.SourcePath, $_.SizeMB } |
            Set-Content "$root\extra-paths.txt" -Encoding UTF8
        Write-Host ("  自选部分共 {0} 项，索引已写入 extra-paths.csv" -f $extraRecords.Count) -ForegroundColor Green
    }
}

# ---------- 4. AppData\Roaming ----------
if (-not $SkipData) {
    Section '4/14 应用配置 AppData\Roaming'
    Copy-Tree "$Home2\AppData\Roaming" "$dataDir\AppData\Roaming" -ExcludeDirs $RoamingExcludeDirs
}

# ---------- 5. AppData\Local 白名单 ----------
if ($IncludeLocalAppData -and -not $SkipData) {
    Section '5/14 应用配置 AppData\Local 白名单'
    foreach ($rel in $LocalAllowList) {
        $src = Join-Path $env:LOCALAPPDATA $rel
        if (Test-Path -LiteralPath $src) {
            Write-Host "  $rel"
            Copy-Tree $src (Join-Path "$dataDir\AppData\Local" $rel) -ExcludeDirs $RoamingExcludeDirs
        }
    }
} else { Section '5/14 AppData\Local（未启用，加 -IncludeLocalAppData 可开启）' }

# ---------- 6. 点文件 ----------
Section '6/14 开发/工具点文件'
foreach ($f in $DotEntries) {
    $p = Join-Path $Home2 $f
    if (-not (Test-Path -LiteralPath $p)) { continue }
    if ((Get-Item -LiteralPath $p -Force).PSIsContainer) { Copy-Tree $p "$dataDir\$f" }
    else { Copy-Item -LiteralPath $p -Destination "$dataDir\$f" -Force }
    Write-Host "  $f"
}

# ---------- 7. Wi-Fi ----------
Section '7/14 Wi-Fi 配置（含明文密码）'
New-Item -ItemType Directory -Force -Path "$root\wifi" | Out-Null
try {
    & netsh wlan export profile key=clear "folder=$root\wifi" | Out-Null
    $c = (Get-ChildItem "$root\wifi\*.xml" -ErrorAction SilentlyContinue).Count
    Write-Host "  已导出 $c 个 Wi-Fi 配置文件"
} catch { Write-Warning "Wi-Fi 导出失败：$_" }

# ---------- 8. 打印机 ----------
Section '8/14 打印机与端口'
try {
    Get-Printer -ErrorAction Stop | Select-Object Name, DriverName, PortName, Type, Shared, ShareName |
        Export-Csv "$root\printers.csv" -NoTypeInformation -Encoding UTF8
    Get-PrinterPort -ErrorAction SilentlyContinue |
        Select-Object Name, PrinterHostAddress, PortNumber, Protocol |
        Export-Csv "$root\printer-ports.csv" -NoTypeInformation -Encoding UTF8
    Write-Host '  已导出 printers.csv / printer-ports.csv'
} catch { Write-Warning "打印机导出失败：$_" }

# ---------- 9. 网络 ----------
Section '9/14 网络：映射盘 / hosts / DNS'
Get-SmbMapping -ErrorAction SilentlyContinue |
    Select-Object LocalPath, RemotePath, Status |
    Export-Csv "$root\mapped-drives.csv" -NoTypeInformation -Encoding UTF8
Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
    Where-Object { $_.ServerAddresses } |
    Select-Object InterfaceAlias, ServerAddresses |
    Export-Csv "$root\dns-servers.csv" -NoTypeInformation -Encoding UTF8
if (Test-Path "$env:WINDIR\System32\drivers\etc\hosts") {
    Copy-Item "$env:WINDIR\System32\drivers\etc\hosts" "$root\hosts" -Force
    Write-Host '  已复制 hosts'
}

# ---------- 10. 环境变量 ----------
Section '10/14 用户环境变量 / PATH'
[Environment]::GetEnvironmentVariables('User').GetEnumerator() |
    Select-Object Name, Value |
    Export-Csv "$root\user-env.csv" -NoTypeInformation -Encoding UTF8
Write-Host '  已导出 user-env.csv（含自定义 PATH 项）'

# ---------- 11. 计划任务 ----------
Section '11/14 计划任务（非系统自带）'
New-Item -ItemType Directory -Force -Path "$root\tasks" | Out-Null
$taskCount = 0
Get-ScheduledTask -ErrorAction SilentlyContinue |
    Where-Object { $_.TaskPath -notlike '\Microsoft\*' } |
    ForEach-Object {
        try {
            $tn = ($_.TaskName -replace '[\\/:*?"<>|]', '_')
            Export-ScheduledTask -TaskName $_.TaskName -TaskPath $_.TaskPath |
                Set-Content -Path (Join-Path "$root\tasks" "$tn.xml") -Encoding UTF8 -Force
            $taskCount++
        } catch { Write-Warning "  任务导出失败：$($_.TaskName)" }
    }
Write-Host "  已导出 $taskCount 个任务 XML"

# ---------- 12. 字体 ----------
Section '12/14 用户自装字体'
New-Item -ItemType Directory -Force -Path "$root\fonts" | Out-Null
$fontKey = 'HKCU:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts'
if (Test-Path $fontKey) {
    (Get-Item $fontKey).Property | ForEach-Object {
        [pscustomobject]@{ FontName = $_; FontFile = (Get-ItemPropertyValue $fontKey $_) }
    } | Export-Csv "$root\fonts\user-fonts.csv" -NoTypeInformation -Encoding UTF8
}
$userFontDir = "$env:LOCALAPPDATA\Microsoft\Windows\Fonts"
if (Test-Path $userFontDir) {
    Copy-Item "$userFontDir\*" "$root\fonts\" -Force -Recurse -ErrorAction SilentlyContinue
    Write-Host '  已复制用户字体文件'
}

# ---------- 13. 驱动 ----------
if (-not $SkipDrivers) {
    Section '13/14 第三方驱动包'
    New-Item -ItemType Directory -Force -Path "$root\drivers" | Out-Null
    try {
        pnputil /export-driver * "$root\drivers" | Out-File "$root\drivers\export.log"
        Write-Host '  已导出驱动包（新电脑可用 pnputil /add-driver 安装）'
    } catch { Write-Warning "驱动导出失败：$_（需要管理员权限）" }
} else { Section '13/14 驱动（已跳过）' }

# ---------- 14. 授权 ----------
Section '14/14 授权信息'
try {
    cscript //nologo "$env:WINDIR\System32\slmgr.vbs" /dli | Out-File "$root\license-windows.txt" -Encoding UTF8
} catch { Write-Warning "slmgr 执行失败：$_" }
Get-CimInstance -ClassName SoftwareLicensingService -ErrorAction SilentlyContinue |
    Select-Object OA3xOriginalProductKey |
    Format-List | Out-File "$root\license-oem-key.txt" -Encoding UTF8

# ---------- 收尾 ----------
Section '导出完成'
$sum = (Get-ChildItem $root -Recurse -File -ErrorAction SilentlyContinue |
        Measure-Object -Property Length -Sum).Sum
Write-Host ("迁移包目录：{0}" -f $root) -ForegroundColor Green
Write-Host ("总大小：{0:N2} GB" -f ($sum / 1GB)) -ForegroundColor Green
if ($extraRecords.Count) {
    Write-Host "`n自选目录对照：" -ForegroundColor Yellow
    $extraRecords | ForEach-Object { Write-Host ("  {0}  ->  {1}" -f $_.SourcePath, $_.Alias) }
}
Write-Host ''
Write-Host '下一步：' -ForegroundColor Yellow
Write-Host '  1) 把整个迁移包目录拷到新电脑（移动硬盘 / SMB 共享 / 直连网线都行）'
Write-Host '  2) 在新电脑上以管理员身份运行 Import-PC.ps1 -Source <迁移包目录>'
Write-Host '     新电脑没有对应盘符时，加 -DriveMap @{''D''=''E''} 或 -ExtraRoot F:\Restored'
Write-Host '  3) 迁移完成后删除迁移包（里面有明文 Wi-Fi 密码和密钥）'
Stop-Transcript | Out-Null
