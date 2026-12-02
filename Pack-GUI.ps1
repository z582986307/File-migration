<#
.SYNOPSIS
    把 PC-Migrate-GUI.ps1 打包成 exe。

.DESCRIPTION
    优先用 ps2exe 模块（微软商店风格的第三方脚本打包器，本机装一次即可）。
    没装的话，本脚本会引导你安装，或者退回另一种方案：
    生成一个 .cmd 启动器（点它就运行，不再有黑色控制台窗口）。

.NOTES
    打包出来的 exe 只是「把脚本和 PowerShell 引擎封在一起」，它不是独立的原生程序：
    目标电脑仍需有 Windows PowerShell 5.1（Win10/11 都自带），但不需要装 .NET SDK 之类的东西。

.EXAMPLE
    .\Pack-GUI.ps1
    .\Pack-GUI.ps1 -NoConsole          # 彻底隐藏控制台窗口（推荐）
#>

[CmdletBinding()]
param(
    # 打包成无控制台窗口的 exe
    [switch]$NoConsole = $true,

    # 输出目录
    [string]$OutDir,

    # 生成 exe 后再生成一个带图标的快捷方式（需要图标文件）
    [string]$Icon
)

$ErrorActionPreference = 'Continue'
$here = $PSScriptRoot
$src  = Join-Path $here 'PC-Migrate-GUI.ps1'
if (-not (Test-Path $src)) { throw "找不到 $src" }
if (-not $OutDir) { $OutDir = $here }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

Write-Host '=== 电脑迁移助手 · 打包 ===' -ForegroundColor Cyan
Write-Host "源脚本：$src"

# ---------- 1. 检查 ps2exe ----------
$hasPs2Exe = $null -ne (Get-Module -ListAvailable -Name ps2exe)
if (-not $hasPs2Exe) {
    Write-Host '未检测到 ps2exe 模块，尝试安装…' -ForegroundColor Yellow
    try {
        Install-Module ps2exe -Scope CurrentUser -Force -AllowClobber -ErrorAction Stop
        $hasPs2Exe = $true
    } catch {
        Write-Warning "安装失败：$($_.Exception.Message)"
        Write-Host '  如果你装了 winget，也可以先执行：' -ForegroundColor Yellow
        Write-Host '    winget install Microsoft.PowerShell    # 可选，只要 5.1 也能打包' -ForegroundColor Yellow
        Write-Host '  或手动：Install-Module ps2exe -Scope CurrentUser' -ForegroundColor Yellow
    }
}

# ---------- 2. 打包 ----------
$exe = Join-Path $OutDir 'PC-Migrate-GUI.exe'
if ($hasPs2Exe) {
    Import-Module ps2exe -ErrorAction Stop
    $p = @{
        InputFile    = $src
        OutputFile   = $exe
        NoConsole    = [bool]$NoConsole
        Title        = '电脑迁移助手'
        Description  = '两台电脑之间的数据迁移工具（旧机发送 / 新机接收）'
        Company      = 'PC Migrate'
        Product      = '电脑迁移助手'
        Version      = '1.0.0.0'
        Copyright    = ''
        RequireAdmin = $true          # 关键：让 exe 自己弹 UAC
    }
    if ($Icon -and (Test-Path $Icon)) { $p.IconFile = $Icon }
    Invoke-PS2EXE @p
    Write-Host "已生成：$exe" -ForegroundColor Green
} else {
    Write-Host '改用 cmd 启动器方案。' -ForegroundColor Yellow
    $cmd = Join-Path $OutDir '电脑迁移助手.cmd'
    @"
@echo off
rem 以管理员身份静默启动迁移工具（不显示黑窗口）
setlocal
set "PS1=%~dp0PC-Migrate-GUI.ps1"
powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command ^
  "Start-Process -FilePath 'powershell' -ArgumentList '-NoProfile -ExecutionPolicy Bypass -File \""%PS1%\""' -Verb RunAs -WindowStyle Hidden"
endlocal
"@ | Set-Content -Path $cmd -Encoding Default
    Write-Host "已生成：$cmd" -ForegroundColor Green
    Write-Host '双击它即可运行（会自动请求管理员权限）。' -ForegroundColor Gray
}

Write-Host ''
Write-Host '小提示：' -ForegroundColor Yellow
Write-Host '  · exe 和 ps1 都建议放在同一个文件夹里，并把整个文件夹拷到两台电脑上'
Write-Host '  · 有些杀毒软件会对 ps2exe 生成的 exe 报"可疑脚本打包"，属误报；'
Write-Host '    遇到拦阻可改用 .cmd 启动器方案，或把文件夹加入白名单。'
Write-Host '  · 目标电脑不需要装 PowerShell 7，系统自带 5.1 就能跑。'
