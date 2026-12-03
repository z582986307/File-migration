<#
.SYNOPSIS
    电脑迁移助手 —— 图形界面，旧机「发送」、新机「接收」。

.DESCRIPTION
    旧机：在树里勾选要提供出去的内容
          · 每个分类前面有勾选框，点一下整组全选 / 全不选
          · 「其他磁盘」下的每个盘可以逐层展开，一直钻到具体文件夹，勾哪层搬哪层
          → 点「启动发送服务」→ 记下窗口上的 IP 和配对码。
    新机：输入旧机 IP 和配对码 → 连接 → 核对要搬的内容 → 开始迁移。

    数据通道：新机通过局域网 HTTP 直接从旧机原始位置拉取文件，旧机不必额外腾出大块磁盘，
    也不用输 Windows 账号密码（旧机的链接靠一次性配对码鉴权）。

    搬不走：已安装程序的本体（必须在新机重装，会带过去软件清单）。
             OEM 授权绑主板，也无法转移。

.NOTES
    需要管理员权限，脚本会自行提权。
    本文件必须保存为「UTF-8 带 BOM」，否则 PowerShell 5.1 会按 GBK 解码导致中文乱码。
    Build-EXE.ps1 会自动检测并补上 BOM。
#>

#Requires -Version 5.1
[CmdletBinding()] param()

# ==================================================================
#  自提权
# ==================================================================
# 三种运行方式都要能提权：
#   1. 单个 .cmd（打包出来的，整个脚本就在那个 .cmd 里）
#   2. 单独的 .ps1（右键「使用 PowerShell 运行」）
#   3. exe（它把 .ps1 解到临时目录再跑）
# 第 3 种下 $PSCommandPath 指的就是解出来的 .ps1，重启它即可；第 1 种下
# 那是 .cmd，得让 cmd.exe 以管理员身份再跑一次那个 .cmd（它自己会重新解开、
# 重新转交，于是拿到权限）。怎么找出「我自己在哪」要分情况说：
#   · 单独跑 .ps1 / exe 时，$PSCommandPath 就是答案；
#   · 从 .cmd 里解出来执行时，脚本是被 Invoke-Expression 求值的，$PSCommandPath
#     实测为空（而且 iex 里根本看不到外层作用域的它）——那种情况下 .cmd 已经把
#     自己的完整路径放进环境变量 PCMIG_SELF 了，读它即可。
$__id = [Security.Principal.WindowsIdentity]::GetCurrent()
$__pr = New-Object Security.Principal.WindowsPrincipal($__id)
if (-not $__pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $__exe = (Get-Process -Id $PID).Path
    $__ok  = $false
    $__me  = $env:PCMIG_SELF
    if (-not $__me) { $__me = $PSCommandPath }
    if (-not $__me) { try { $__me = $MyInvocation.MyCommand.Path } catch { } }
    if ($__exe -match '(?i)(powershell|pwsh)(\.exe)?$' -and $__me -and (Test-Path -LiteralPath $__me)) {
        if ($__me -match '(?i)\.(cmd|bat)$') {
            # 单文件模式：这个进程本身就是那个 .cmd 转交过来的（它的头两行
            # 调用 powershell 执行同一份脚本）。提权就是让 cmd.exe 以管理员
            # 身份再跑一次那个 .cmd——它会重新解开、重新转交，于是拿到权限。
            # 注意这里必须起 cmd.exe，不能起 powershell.exe：/c 是 cmd 的开关。
            $__arg = '/c ""' + $__me + '""'
            try {
                Start-Process -FilePath $env:ComSpec -Verb RunAs -WindowStyle Hidden -ArgumentList $__arg
                $__ok = $true
            } catch { }
        } else {
            $__arg = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$__me`""
            try {
                Start-Process -FilePath $__exe -Verb RunAs -WindowStyle Hidden -ArgumentList $__arg
                $__ok = $true
            } catch {
                try {
                    Start-Process -FilePath $__exe -Verb RunAs `
                        -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$__me`""
                    $__ok = $true
                } catch { }
            }
        }
    }
    if (-not $__ok -and $__exe) {
        try { Start-Process -FilePath $__exe -Verb RunAs; $__ok = $true } catch { }
    }
    if (-not $__ok) {
        try {
            Add-Type -AssemblyName System.Windows.Forms
            [System.Windows.Forms.MessageBox]::Show(
                '这个程序需要管理员权限，但自动提权失败了。' + [Environment]::NewLine +
                '请右键选择「以管理员身份运行」。', '电脑迁移助手')
        } catch { }
    }
    exit
}

# ==================================================================
#  隐藏控制台黑窗口
# ==================================================================
try {
    if (-not ([System.Management.Automation.PSTypeName]'Win32.Con').Type) {
        Add-Type -Namespace Win32 -Name Con -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
'@
    }
    $__h = [Win32.Con]::GetConsoleWindow()
    if ($__h -ne [IntPtr]::Zero) { [void][Win32.Con]::ShowWindow($__h, 0) }
} catch { }

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()
[System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false)

# 进程一启动就把「每台主机最多几条并发 TCP」调到 64，必须在这里做，不能等到
# 点「开始迁移」——原因见下面 Set-HostConnectionLimit 的注释。
#
# 背景：新机的「连接」按钮要先发 /api/ping 和 /api/inventory，.NET 就在那一刻
# 为旧机建好了 ServicePoint，并按当时的 DefaultConnectionLimit（.NET 默认 2）
# 定死连接上限。之后再改 DefaultConnectionLimit 对已存在的 ServicePoint 完全
# 无效，16 个下载线程只能共用 2 条 TCP。实测（真实旧机 172.17.1.233:8788）：
#   DefaultConnectionLimit 在首次请求前 = 2
#   首次请求后 ServicePoint.ConnectionLimit = 2
#   改成 32 之后，同一个 ServicePoint 仍然是 2   ← 这就是「传一半不动了」的真凶
# 改成 64 之后，同一个 ServicePoint 立刻变 64。
try { [System.Net.ServicePointManager]::DefaultConnectionLimit = 64 } catch { }
# 线程池默认每 500 毫秒才新起一个线程，海量小文件时并发根本爬不起来。
try { [System.Threading.ThreadPool]::SetMinThreads(64, 64) } catch { }

# 把「到某台主机的最大并发连接数」调到 $n。
#
# 必须显式改 ServicePoint 上的数，光改 ServicePointManager.DefaultConnectionLimit
# 不够：后者只在第一次为某台主机创建 ServicePoint 时读一次，而新机在「连接」
# 那一步就已经把 ServicePoint 建好了（那时还没调大）。这里是补一刀，防止用户
# 先点过连接、再点开始迁移的顺序绕过初始化时的设置。
function Set-HostConnectionLimit([string]$ip, [int]$port, [int]$n) {
    if (-not $ip) { return }
    try {
        $u  = [uri]"http://$ip`:$port/"
        $sp = [System.Net.ServicePointManager]::FindServicePoint($u)
        if ($sp) { $sp.ConnectionLimit = $n }
    } catch { }
}

# ==================================================================
#  高速文件系统辅助类
#
#  为什么用 C#：PowerShell 循环遍历目录，每个文件都要包装成
#  FileInfo 对象、走管道，几十万文件时慢到离谱。同样的事情用
#  C# 写，快 10~30 倍。这里只编译一次（约 0.3 秒）。
# ==================================================================
try {
    if (-not ([System.Management.Automation.PSTypeName]'FastFS').Type) {
        Add-Type -Language CSharp -ErrorAction Stop -TypeDefinition @'
using System;
using System.IO;
using System.Collections.Generic;
using System.Diagnostics;

public static class FastFS
{
    // Windows 经典路径上限是 260 个字符。node_modules\.pnpm\... 这类目录一层层
    // 套下来很容易超过，一旦超过，不管是枚举、读取还是写入都直接抛异常——
    // 实测过一个真实例子：旧机源路径 269 字符、新机目标 271 字符，
    // 旧机读取时 DirectoryNotFoundException（服务端回 500），新机写入时同样失败，
    // 最后表现成「528 个文件失败」。
    //
    // 解法是给绝对路径加 \\?\ 前缀：它让 Win32 不再解析路径（不做 "." ".." "/"
    // 归一化、也不套 MAX_PATH），所以能操作任意长的路径。前提是传进去的路径已经
    // 是完整限定的、且用反斜杠——我们这里正好都是。
    //
    // 试过先翻 AppContext 的 Switch.System.IO.UseLegacyPathHandling / BlockLongPaths：
    // 开关确实翻成功了（读回来是 false），但文件照样创建失败，所以没用。
    // 只有显式加前缀这条路走得通。
    //
    // 只对「本地绝对路径」加；相对路径、已经是前缀的、UNC 的各自处理。
    public static string P(string path)
    {
        if (string.IsNullOrEmpty(path)) { return path; }
        if (path.StartsWith(@"\\?\")) { return path; }
        if (path.StartsWith(@"\\")) { return @"\\?\UNC\" + path.Substring(2); }
        if (path.Length > 2 && path[1] == ':' && path[2] == '\\') { return @"\\?\" + path; }
        return path;
    }

    // 去掉前缀，还原成普通路径。枚举出来的名字带前缀，但清单里的相对路径
    // 要按「普通路径」的长度去截，不然算出来的 rel 是错的。
    public static string UnP(string path)
    {
        if (string.IsNullOrEmpty(path)) { return path; }
        if (path.StartsWith(@"\\?\UNC\")) { return @"\\" + path.Substring(8); }
        if (path.StartsWith(@"\\?\")) { return path.Substring(4); }
        return path;
    }

    // 递归求目录总大小。budgetMs > 0 时超时就返回已统计的部分，
    // 避免在超大目录上无限期卡住。
    public static long DirSize(string path, int budgetMs)
    {
        if (string.IsNullOrEmpty(path)) { return 0; }
        long total = 0;
        Stack<string> stack = new Stack<string>();
        stack.Push(P(path));
        Stopwatch sw = Stopwatch.StartNew();
        while (stack.Count > 0)
        {
            string cur = stack.Pop();
            try
            {
                FileInfo[] files = new DirectoryInfo(cur).GetFiles();
                for (int i = 0; i < files.Length; i++) { total += files[i].Length; }
            }
            catch { }
            try
            {
                foreach (DirectoryInfo d in new DirectoryInfo(cur).EnumerateDirectories())
                {
                    try { if ((d.Attributes & FileAttributes.ReparsePoint) != 0) { continue; } }
                    catch { continue; }
                    stack.Push(d.FullName);
                }
            }
            catch { }
            if (budgetMs > 0 && sw.ElapsedMilliseconds > budgetMs) { break; }
        }
        return total;
    }

    // 列出子目录名，已滤掉符号链接、点开头的隐藏项和跳过名单里的名字
    public static string[] SubDirNames(string path, string[] skip)
    {
        List<string> list = new List<string>();
        try
        {
            foreach (DirectoryInfo d in new DirectoryInfo(P(path)).EnumerateDirectories())
            {
                try { if ((d.Attributes & FileAttributes.ReparsePoint) != 0) { continue; } }
                catch { continue; }
                if (d.Name.StartsWith(".")) { continue; }
                bool skipIt = false;
                if (skip != null)
                {
                    for (int i = 0; i < skip.Length; i++)
                    {
                        if (string.Equals(skip[i], d.Name, StringComparison.OrdinalIgnoreCase)) { skipIt = true; break; }
                    }
                }
                if (skipIt) { continue; }
                list.Add(d.Name);
            }
        }
        catch { }
        return list.ToArray();
    }

    // 有没有可显示的子目录，读到第一个就返回，不做完整枚举
    public static bool HasSubDir(string path)
    {
        try
        {
            foreach (DirectoryInfo d in new DirectoryInfo(P(path)).EnumerateDirectories())
            {
                try { if ((d.Attributes & FileAttributes.ReparsePoint) != 0) { continue; } }
                catch { continue; }
                if (d.Name.StartsWith(".")) { continue; }
                return true;
            }
        }
        catch { }
        return false;
    }

    // 递归列出目录下所有文件，返回 "长度\t完整路径" 形式的字符串。
    // 迁移前整理清单时用这个，比在 PowerShell 里遍历快一个数量级。
    // 路径一律带 \\?\ 前缀，否则超过 260 字符的那一层会被静默跳过（枚举时
    // new DirectoryInfo 抛异常被 catch 掉，那一整棵子树就没了）。
    public static long ListFiles(string root, out string[] entries)
    {
        // entries 兼作「成功与否」的标志：读不到根目录时置 null，调用方据此
        // 报错而不是当成空文件夹。返回值一直是「文件字节合计」，不兼职。
        entries = null;
        if (string.IsNullOrEmpty(root)) { return 0; }
        string rootP = P(root);

        // 根目录必须存在而且能读。
        // 以前不管什么情况都返回一个空数组，调用方就分不清「这个文件夹是空的」
        // 和「这个路径根本读不到」——用户勾了两个文件夹、对象那边只收到一个的
        // 数据时，界面上一个字都不提，只能靠猜。现在这两种情况能分开了。
        DirectoryInfo rootDi;
        try { rootDi = new DirectoryInfo(rootP); } catch { return 0; }
        if (!rootDi.Exists) { return 0; }
        // 存在还不够：权限不足时 EnumerateFileSystemInfos 才抛异常，
        // 那时候会返回空列表，又变成「看起来是个空文件夹」。
        try
        {
            using (IEnumerator<FileSystemInfo> probe = rootDi.EnumerateFileSystemInfos().GetEnumerator())
            {
                probe.MoveNext();
            }
        }
        catch { return 0; }

        List<string> list = new List<string>();
        long total = 0;
        Stack<string> stack = new Stack<string>();
        stack.Push(rootP);
        while (stack.Count > 0)
        {
            string cur = stack.Pop();
            DirectoryInfo di;
            try { di = new DirectoryInfo(cur); } catch { continue; }

            try
            {
                foreach (FileInfo f in di.EnumerateFiles())
                {
                    try
                    {
                        if ((f.Attributes & FileAttributes.ReparsePoint) != 0) { continue; }
                        long len = f.Length;
                        // 这里的名字带 \\?\ 前缀，清单里必须存普通路径：
                        // 调用方按 srcBase.Length 去截相对路径，多出 4 个字符
                        // 就会把 rel 算错。所以出去之前先摘掉前缀。
                        list.Add(len.ToString() + "\t" + UnP(f.FullName));
                        total += len;
                    }
                    catch { }
                }
            }
            catch { }

            try
            {
                foreach (DirectoryInfo d in di.EnumerateDirectories())
                {
                    try { if ((d.Attributes & FileAttributes.ReparsePoint) != 0) { continue; } }
                    catch { continue; }
                    stack.Push(d.FullName);
                }
            }
            catch { }
        }
        entries = list.ToArray();
        return total;
    }
}
'@
    }
} catch { }

# ==================================================================
#  常量
# ==================================================================
$script:AppName = '电脑迁移助手'
$script:Version = '1.2'
$script:DefPort = 8788
$script:Home    = $env:USERPROFILE
$script:User    = $env:USERNAME

$script:KnownFolders = @('Desktop','Documents','Downloads','Pictures','Videos','Music',
                         'Favorites','Links','Contacts','Saved Games','Searches','3D Objects')
$script:DotEntries = @('.ssh','.gitconfig','.git-credentials','.aws','.kube','.docker',
                       '.npmrc','.yarnrc','.wslconfig','.condarc','.vimrc','.config','.gnupg')
$script:JunkDirs = @('$RECYCLE.BIN','System Volume Information','Config.Msi','Recovery','MSOCache',
                     'Windows.old','$WinREAgent','node_modules','.git','__pycache__','.venv')
$script:LocalAllow = @('Google\Chrome\User Data','Microsoft\Edge\User Data',
                       'BraveSoftware\Brave-Browser\User Data','Microsoft\OneDrive',
                       'Microsoft\Windows\Themes')

# 磁盘上不列出来的系统目录
$script:SkipTop = @('Windows','Program Files','Program Files (x86)','ProgramData','Users',
                    '$RECYCLE.BIN','System Volume Information','Recovery','PerfLogs',
                    'Config.Msi','MSOCache','$WinREAgent','Intel','AMD','NVIDIA',
                    'Documents and Settings','OneDriveTemp','System32','SysWOW64')

# ---- 界面上显示的中文名（磁盘上的真实路径仍是英文，只改显示） ----
$script:FolderLabel = @{
    'Desktop' = '桌面'; 'Documents' = '文档'; 'Downloads' = '下载'; 'Pictures' = '图片'
    'Videos' = '视频'; 'Music' = '音乐'; 'Favorites' = '收藏夹'; 'Links' = '链接'
    'Contacts' = '联系人'; 'Saved Games' = '保存的游戏'; 'Searches' = '搜索记录'; '3D Objects' = '3D 对象'
}
$script:LocalLabel = @{
    'Google\Chrome\User Data'               = 'Chrome 浏览器数据'
    'Microsoft\Edge\User Data'              = 'Edge 浏览器数据'
    'BraveSoftware\Brave-Browser\User Data' = 'Brave 浏览器数据'
    'Microsoft\OneDrive'                    = 'OneDrive 本地缓存'
    'Microsoft\Windows\Themes'              = '桌面主题与壁纸'
}
$script:DotLabel = @{
    '.ssh' = 'SSH 密钥与配置'; '.gitconfig' = 'Git 配置'; '.git-credentials' = 'Git 登录凭据'
    '.aws' = 'AWS 命令行配置'; '.kube' = 'Kubernetes 配置'; '.docker' = 'Docker 配置'
    '.npmrc' = 'npm 配置'; '.yarnrc' = 'Yarn 配置'; '.wslconfig' = 'WSL 子系统配置'
    '.condarc' = 'conda 配置'; '.vimrc' = 'Vim 编辑器配置'; '.config' = '通用配置目录'
    '.gnupg' = 'GnuPG 加密密钥'
}

# ==================================================================
#  工作目录
#
#  全部按进程号隔离。因为这程序是允许「同一台机器双开」的
#  （一个当旧机、一个当新机，自己跟自己传），两个实例绝不能共用
#  同一个暂存目录，否则互相覆盖。
# ==================================================================
$script:RunRoot     = Join-Path $env:LOCALAPPDATA 'PCMigrate'
$script:RunDir      = Join-Path $script:RunRoot "run-$PID"
$script:InstanceDir = Join-Path $script:RunRoot 'instances'
$script:StageDir    = Join-Path $script:RunDir 'stage'
$script:TempSys     = Join-Path $script:RunDir 'ready'
$script:PortFile    = Join-Path $script:InstanceDir "$PID.json"

New-Item -ItemType Directory -Force -Path $script:RunDir, $script:InstanceDir | Out-Null

# ==================================================================
#  自动清理
#
#  程序自己负责收尾，不需要用户手动跑清理脚本：
#    · 启动时：把上次崩溃留下的残留（进程已死）清干净
#    · 退出时：删自己的暂存目录、防火墙规则、登记文件
#
#  安全前提：只清理「进程已经不存在」的残留。同机双开时，
#  另一个还活着的实例绝不会被误伤 —— 用户明确要求过这点。
# ==================================================================
function Test-PidAlive([int]$ProcessId) {
    try {
        return $null -ne (Get-Process -Id $ProcessId -ErrorAction Stop)
    } catch { return $false }
}

function Invoke-Housekeeping {
    $removed = 0

    # --- 1. 清掉死掉实例留下的登记文件和暂存目录 ---
    Get-ChildItem -LiteralPath $script:InstanceDir -Filter '*.json' -File -ErrorAction SilentlyContinue | ForEach-Object {
        $owner = 0
        try { $owner = [int]((Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json).pid) } catch { }
        if ($owner -gt 0 -and (Test-PidAlive $owner)) { return }   # 还活着，别动

        $port = 0
        try { $port = [int]((Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json).port) } catch { }
        if ($port -gt 0) {
            try { & netsh advfirewall firewall delete rule name="PCMigrate-$port" 2>$null | Out-Null } catch { }
            try { & netsh http delete urlacl url="http://+:$port/" 2>$null | Out-Null } catch { }
        }
        Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue

        # 同号的暂存目录也一并清掉
        $stale = Join-Path $script:RunRoot "run-$owner"
        if (Test-Path -LiteralPath $stale) {
            for ($i = 1; $i -le 3; $i++) {
                try { Remove-Item -LiteralPath $stale -Recurse -Force -ErrorAction Stop; $removed++; break }
                catch { Start-Sleep -Milliseconds 300 }
            }
        }
    }

    # --- 2. 清掉测试脚本留下的临时目录（超过一小时没人动过才算残留）---
    foreach ($pat in @('PCMigTest-src-*', 'PCMigTest-dst-*')) {
        Get-ChildItem -Path (Join-Path $env:TEMP $pat) -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            if ($_.LastWriteTime -lt (Get-Date).AddHours(-1)) {
                try { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction Stop; $removed++ } catch { }
            }
        }
    }

    # --- 3. 清掉没有归属的旧暂存目录 ---
    Get-ChildItem -LiteralPath $script:RunRoot -Directory -Filter 'run-*' -ErrorAction SilentlyContinue | ForEach-Object {
        if ($_.Name -eq "run-$PID") { return }
        $owner = 0
        [void][int]::TryParse(($_.Name -replace '^run-', ''), [ref]$owner)
        if ($owner -gt 0 -and (Test-PidAlive $owner)) { return }
        try { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction Stop; $removed++ } catch { }
    }

    return $removed
}

function Register-Instance([int]$port) {
    try {
        @{ pid = $PID; port = $port; started = (Get-Date).ToString('s') } |
            ConvertTo-Json -Compress | Set-Content -LiteralPath $script:PortFile -Encoding UTF8
    } catch { }
}

function Unregister-Instance {
    Remove-Item -LiteralPath $script:PortFile -Force -ErrorAction SilentlyContinue
}

# ==================================================================
#  工具函数
# ==================================================================
function FS([double]$b) {
    if ($b -ge 1GB) { return ('{0:N2} GB' -f ($b / 1GB)) }
    if ($b -ge 1MB) { return ('{0:N1} MB' -f ($b / 1MB)) }
    if ($b -ge 1KB) { return ('{0:N0} KB' -f ($b / 1KB)) }
    return ('{0:N0} B' -f $b)
}
#  实时速率的采样窗口（秒）。
#
#  以前是拿「这次 tick 和上次 tick」的字节差除以间隔，也就是 0.5 秒的瞬时值。
#  传输本身就是一阵一阵的（一个文件下完到下一个开始之间有间隙），0.5 秒的
#  采样大概率正好落在两次突发之间，取到的差就是 0——界面上速度长期显示
#  「0 B/s」，看着像根本没在跑，其实一直在传。
#
#  改成按最近 10 秒的滑动窗口算平均。窗口不能太短：传输本身就是一阵一阵的
#  （一批文件下完、正在写入磁盘、正在建下一条连接，中间会有好几秒没有新字节），
#  窗口短了会把这些正常间隙当成 0，界面上就是速度反复归零。10 秒足够盖住这些
#  间隙，又能在一分钟内看出快慢变化。真的彻底不动了，10 秒后照样会读到 0。
$script:RateWindowSec = 10.0

#  传进来的是该面板的采样列表（@{T=时刻; B=累计字节}），加上本次的读数。
#  丢掉超出窗口的旧样本后，用「窗口内字节增量 ÷ 实际跨度」算速率。
#  ArrayList 是引用类型，这里直接改调用方的那个列表。
function Get-WindowRateText($samples, [long]$bytes, [datetime]$now) {
    [void]$samples.Add(@{ T = $now; B = $bytes })
    while ($samples.Count -gt 0 -and ($now - $samples[0].T).TotalSeconds -gt $script:RateWindowSec) {
        $samples.RemoveAt(0)
    }
    # 只有一个样本（刚开传、或中间断了一大截）时没有跨度可言，这一拍先不显示，
    # 下一拍就有两个了。宁可空着，也不要显示一个假的 0 B/s。
    if ($samples.Count -lt 2) { return '' }
    $first = $samples[0]
    $span  = ($now - $first.T).TotalSeconds
    if ($span -lt 0.4) { return '' }
    return (Get-RateText ([double]($bytes - $first.B)) $span)
}

# 速率：传进来的是「两次采样之间新增的字节数」和「间隔秒数」。
# 界面上要的是一眼能看懂的读数，所以小于 1 MB/s 时退回 KB/s。
function Get-RateText([double]$deltaBytes, [double]$seconds) {
    if ($seconds -le 0) { return '' }
    $rate = $deltaBytes / $seconds
    if ($rate -ge 1MB) { return ('{0:N1} MB/s' -f ($rate / 1MB)) }
    if ($rate -ge 1KB) { return ('{0:N0} KB/s' -f ($rate / 1KB)) }
    return ('{0:N0} B/s' -f $rate)
}
# 把下拉框里的「自动」或具体数字解析成并发数。
# 自动 = CPU 核数 × 2，夹在 4..16 之间（再高只会互相抢磁盘和 CPU）。
function Get-Concurrency($combo) {
    $v = ''
    if ($combo) { $v = [string]$combo.SelectedItem }
    if ($v -eq '自动' -or -not $v) {
        return [Math]::Max(4, [Math]::Min(16, ([Environment]::ProcessorCount * 2)))
    }
    $n = 0
    if ([int]::TryParse($v, [ref]$n) -and $n -ge 1 -and $n -le 64) { return $n }
    return 4
}
# 只列出**内网其他电脑真的能连到**的本机地址。
#
# 以前是「所有非 127、非 169.254 的 IPv4 全列出来」。实测踩过坑：装了
# VPN（TAP-Windows 虚拟网卡）的机器会多出几个地址，比如 192.168.58.121，
# 而那是一个**没有默认网关**的虚拟网卡——路由表里根本没它通往别的主机的
# 路。旧机窗口把它排在第一个显示出来，用户照着填，新机报
# 「无法连接到远程服务器」，试半天试不对。
#
# 判据是有没有默认网关（0.0.0.0/0）：有网关的才是真正连着局域网的那块
# 网卡，别的电脑才可能路由过来。虚拟网卡、未插网线的网口、蓝牙 PAN 都
# 没有网关，自然被排除。顺带把有线的排在无线前面（有线更稳）。
function Get-LocalIPs {
    $out = New-Object 'System.Collections.Generic.List[string]'
    $gwIf = @{}
    try {
        foreach ($r in (Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue)) {
            $gwIf[[int]$r.InterfaceIndex] = $true
        }
    } catch { }

    $cands = @()
    foreach ($a in (Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue)) {
        if ($a.IPAddress -like '127.*' -or $a.IPAddress -like '169.254.*') { continue }
        if ($a.PrefixOrigin -eq 'WellKnown') { continue }   # 自动配置的地址不算
        $idx = [int]$a.InterfaceIndex
        # 网卡必须是 Up；虚拟网卡即使 Up 也因为没有网关而被下面的过滤挡掉
        $up = $false
        $ad = $null
        try {
            $ad = Get-NetAdapter -InterfaceIndex $idx -ErrorAction SilentlyContinue
            if ($ad) { $up = ($ad.Status -eq 'Up') }
        } catch { }
        if (-not $up) { continue }
        $virtual = $false
        try {
            if ($ad) { $virtual = ($ad.InterfaceDescription -match '(?i)virtual|tap|tunnel|vpn|loopback|hyper-v|vmware|virtualbox') }
        } catch { }
        $cands += [pscustomobject]@{
            IP       = [string]$a.IPAddress
            HasGw    = $gwIf.ContainsKey($idx)
            Virtual  = $virtual
            Wireless = ($ad -and $ad.InterfaceDescription -match '(?i)wireless|wi-?fi|802\.11')
        }
    }

    # 优先级：有网关 > 非虚拟 > 有线（有线的排前面）
    $ranked = @($cands | Sort-Object @{E={-not $_.HasGw}}, @{E={$_.Virtual}}, @{E={$_.Wireless}})
    $lan = @($ranked | Where-Object { $_.HasGw })
    foreach ($c in $lan) { [void]$out.Add($c.IP) }

    # 一个带网关的都没有（没连局域网）：退回列出真实的非虚拟地址，总比没有强
    if ($out.Count -eq 0) {
        foreach ($c in @($cands | Where-Object { -not $_.Virtual })) { [void]$out.Add($c.IP) }
    }
    return , $out.ToArray()
}
function Safe-Name([string]$p) {
    $t = ($p -replace '[:\\/]+', '_').Trim('_')
    if (-not $t) { $t = 'root' }
    if ($t.Length -gt 80) { $t = $t.Substring(0, 80) }
    return $t
}
function Test-Drive([string]$path) {
    try {
        if ($path -notmatch '^([A-Za-z]):') { return $true }
        return ([System.IO.DriveInfo]::new($Matches[1])).IsReady
    } catch { return $false }
}

# ------------------------------------------------------------------
#  目录枚举
#
#  这里踩过一个坑：为了突破 260 字符路径限制，代码曾经给路径加 \\?\ 前缀。
#  那是 Win32 API 的写法，.NET Framework 的 Path.GetFullPath 不认，
#  new DirectoryInfo() 会直接抛 ArgumentException。异常被 catch 吞掉后，
#  磁盘节点就一个子文件夹都读不出来 —— 表现出来就是「磁盘不能展开选文件夹」。
#  现在只用原路径；真读失败时把错误记进 $script:LastDirError，由调用方
#  显示出来，不再静默吞掉。
# ------------------------------------------------------------------
$script:LastDirError = ''

function Get-SubDirs {
    param([string]$Path)
    $script:LastDirError = ''
    $out = New-Object 'System.Collections.Generic.List[object]'
    try {
        $di = [System.IO.DirectoryInfo]::new($Path)
        foreach ($d in $di.EnumerateDirectories()) { $out.Add($d) }
    } catch {
        $script:LastDirError = $_.Exception.Message
    }
    return $out.ToArray()
}

function Get-DirFiles {
    param([string]$Path)
    $script:LastDirError = ''
    $out = New-Object 'System.Collections.Generic.List[object]'
    try {
        $di = [System.IO.DirectoryInfo]::new($Path)
        foreach ($f in $di.EnumerateFiles()) { $out.Add($f) }
    } catch {
        $script:LastDirError = $_.Exception.Message
    }
    return $out.ToArray()
}

# 枚举「值得显示」的子目录：滤掉符号链接、隐藏项、缓存目录和指定的系统目录。
# 实际工作交给 FastFS（C#），比 PowerShell 循环快得多。
function Get-VisibleSubDirs {
    param([string]$Path, [string[]]$Skip)
    if ($null -eq $Skip) { $Skip = @() }
    $out = New-Object 'System.Collections.Generic.List[object]'
    $names = $null
    if ([System.Management.Automation.PSTypeName]'FastFS'.Type) {
        $script:LastDirError = ''
        try {
            $names = [FastFS]::SubDirNames($Path, [string[]]($script:JunkDirs + $Skip))
        } catch {
            $script:LastDirError = $_.Exception.Message
        }
    }
    if ($null -eq $names) {
        # 退路：C# 类没编译出来时仍用原路径枚举（慢，但能用）
        $script:LastDirError = ''
        try {
            $di = [System.IO.DirectoryInfo]::new($Path)
            $names = @()
            foreach ($d in $di.EnumerateDirectories()) { $names += $d.Name }
        } catch {
            $script:LastDirError = $_.Exception.Message
            return $out.ToArray()
        }
    }
    foreach ($n in ($names | Sort-Object)) {
        $out.Add([pscustomobject]@{ Name = $n; FullName = (Join-Path $Path $n) })
    }
    return $out.ToArray()
}

# 该目录下有没有可显示的子目录。
# 用 FastFS 读到第一个合格项就返回；慢的老写法保留作退路。
function Test-HasSubDir {
    param([string]$Path, [string[]]$Skip)
    if ([System.Management.Automation.PSTypeName]'FastFS'.Type) {
        try { return [FastFS]::HasSubDir($Path) } catch { return $false }
    }
    $it = $null
    try {
        $di = [System.IO.DirectoryInfo]::new($Path)
        $it = $di.EnumerateDirectories().GetEnumerator()
        while ($it.MoveNext()) {
            $d = $it.Current
            try {
                if (($d.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                if ($d.Name.StartsWith('.')) { continue }
                if ($script:JunkDirs -contains $d.Name) { continue }
                return $true
            } catch { }
        }
    } catch {
    } finally {
        if ($it) { try { $it.Dispose() } catch { } }
    }
    return $false
}

# ==================================================================
#  构建「可迁移项」清单
# ==================================================================
function Get-Catalog {
    $catalog = New-Object 'System.Collections.Generic.List[object]'
    $u = $script:User

    # ---------- 用户文件 ----------
    $g = New-Object 'System.Collections.Generic.List[object]'
    foreach ($f in $script:KnownFolders) {
        $p = Join-Path $script:Home $f
        if (-not (Test-Path -LiteralPath $p)) { continue }
        $nm = if ($script:FolderLabel.ContainsKey($f)) { "$($script:FolderLabel[$f])（$f）" } else { $f }
        $g.Add(@{ Id = "user.$f"; Label = $nm; Type = 'Dir'; Src = $p; Rel = "users\$u\$f"; SysKey = '' })
    }
    $od = Join-Path $script:Home 'OneDrive'
    if (Test-Path -LiteralPath $od) {
        $g.Add(@{ Id = 'user.OneDrive'; Label = 'OneDrive 云盘文件（OneDrive）'; Type = 'Dir'
                  Src = $od; Rel = "users\$u\OneDrive"; SysKey = '' })
    }
    $catalog.Add(@{ Group = '用户文件'; Items = $g })

    # ---------- 应用配置 ----------
    $g = New-Object 'System.Collections.Generic.List[object]'
    $roam = Join-Path $script:Home 'AppData\Roaming'
    if (Test-Path -LiteralPath $roam) {
        $g.Add(@{ Id = 'appdata.roaming'; Label = '软件设置与账号配置（Roaming）'; Type = 'Dir'
                  Src = $roam; Rel = "users\$u\AppData\Roaming"; SysKey = '' })
    }
    foreach ($rel in $script:LocalAllow) {
        $p = Join-Path $env:LOCALAPPDATA $rel
        if (-not (Test-Path -LiteralPath $p)) { continue }
        $nm = if ($script:LocalLabel.ContainsKey($rel)) { $script:LocalLabel[$rel] } else { $rel }
        $g.Add(@{ Id = "appdata.local.$rel"; Label = $nm; Type = 'Dir'
                  Src = $p; Rel = "users\$u\AppData\Local\$rel"; SysKey = '' })
    }
    $catalog.Add(@{ Group = '应用配置'; Items = $g })

    # ---------- 开发配置 ----------
    $g = New-Object 'System.Collections.Generic.List[object]'
    foreach ($d in $script:DotEntries) {
        $p = Join-Path $script:Home $d
        if (-not (Test-Path -LiteralPath $p)) { continue }
        $kind = 'Dir'
        try { if (-not (Get-Item -LiteralPath $p -Force).PSIsContainer) { $kind = 'File' } } catch { }
        $nm = if ($script:DotLabel.ContainsKey($d)) { "$($script:DotLabel[$d])（$d）" } else { $d }
        $g.Add(@{ Id = "dot.$d"; Label = $nm; Type = $kind; Src = $p; Rel = "users\$u\$d"; SysKey = '' })
    }
    $catalog.Add(@{ Group = '开发配置'; Items = $g })

    # ---------- 系统设置 ----------
    $g = New-Object 'System.Collections.Generic.List[object]'
    foreach ($s in @(
        @{ K = 'wifi';     L = 'Wi-Fi 名称与密码' },
        @{ K = 'env';      L = '用户环境变量与 PATH' },
        @{ K = 'hosts';    L = 'hosts 域名解析文件' },
        @{ K = 'printers'; L = '打印机与端口' },
        @{ K = 'tasks';    L = '计划任务' },
        @{ K = 'fonts';    L = '自装字体' },
        @{ K = 'net';      L = '映射网盘与 DNS 设置' },
        @{ K = 'apps';     L = '已安装软件清单' },
        @{ K = 'license';  L = 'Windows 授权信息' }
    )) {
        $g.Add(@{ Id = "sys.$($s.K)"; Label = $s.L; Type = 'Sys'; Src = ''
                  Rel = "sys\$($s.K)"; SysKey = $s.K })
    }
    $catalog.Add(@{ Group = '系统设置'; Items = $g })

    # ---------- 软件与驱动 ----------
    $g = New-Object 'System.Collections.Generic.List[object]'
    $g.Add(@{ Id = 'sys.drivers'; Label = '第三方驱动包（体积大）'; Type = 'Sys'; Src = ''
              Rel = 'sys\drivers'; SysKey = 'drivers' })
    $catalog.Add(@{ Group = '软件与驱动'; Items = $g })

    # ---------- 其他磁盘 ----------
    # 每块非系统盘是一个节点，展开它就会列出盘上的真实文件夹，可以逐层往里钻。
    # 子目录在第一次展开时才去读，避免一打开就把整块盘遍历一遍。
    $sysDrive = $env:SystemDrive.ToUpper()
    $g = New-Object 'System.Collections.Generic.List[object]'
    foreach ($dv in [System.IO.DriveInfo]::GetDrives()) {
        if ($dv.DriveType -ne 'Fixed' -and $dv.DriveType -ne 'Removable') { continue }
        if (-not $dv.IsReady) { continue }
        $letter = $dv.Name.Substring(0, 1).ToUpper()
        if ("$letter`:" -eq $sysDrive) { continue }
        $tail = if ($dv.DriveType -eq 'Removable') { ' U 盘' } else { '' }
        $g.Add(@{ Id = "disk.$letter"; Label = "磁盘 $letter$tail"; Type = 'DiskRoot'
                  Src = "$letter`:\"; Rel = "extra\${letter}_root"; SysKey = ''
                  SkipNames = $script:SkipTop })
    }
    if ($g.Count -gt 0) { $catalog.Add(@{ Group = '其他磁盘'; Items = $g }) }

    return , $catalog
}

# ==================================================================
#  系统类项目现场导出
# ==================================================================
function Export-SysItem {
    param([string]$Key, [string]$OutDir)
    New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
    switch ($Key) {
        'wifi'     { & netsh wlan export profile key=clear "folder=$OutDir" 2>$null | Out-Null }
        'env'      {
            [Environment]::GetEnvironmentVariables('User').GetEnumerator() |
                Select-Object @{n='Name';e={$_.Key}}, @{n='Value';e={$_.Value}} |
                Export-Csv "$OutDir\user-env.csv" -NoTypeInformation -Encoding UTF8
        }
        'hosts'    {
            $h = "$env:WINDIR\System32\drivers\etc\hosts"
            if (Test-Path $h) { Copy-Item $h "$OutDir\hosts" -Force }
        }
        'printers' {
            Get-Printer -ErrorAction SilentlyContinue |
                Select-Object Name, DriverName, PortName, Type, Shared, ShareName |
                Export-Csv "$OutDir\printers.csv" -NoTypeInformation -Encoding UTF8
            Get-PrinterPort -ErrorAction SilentlyContinue |
                Select-Object Name, PrinterHostAddress, PortNumber, Protocol |
                Export-Csv "$OutDir\printer-ports.csv" -NoTypeInformation -Encoding UTF8
        }
        'tasks'    {
            $n = 0
            Get-ScheduledTask -ErrorAction SilentlyContinue |
                Where-Object { $_.TaskPath -notlike '\Microsoft\*' } | ForEach-Object {
                    try {
                        $tn = ($_.TaskName -replace '[\\/:*?"<>|]', '_')
                        Export-ScheduledTask -TaskName $_.TaskName -TaskPath $_.TaskPath |
                            Set-Content -Path "$OutDir\$tn.xml" -Encoding UTF8 -Force
                        $n++
                    } catch { }
                }
            "$n" | Set-Content "$OutDir\_count.txt"
        }
        'fonts'    {
            $fk = 'HKCU:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts'
            if (Test-Path $fk) {
                (Get-Item $fk).Property | ForEach-Object {
                    [pscustomobject]@{ FontName = $_; FontFile = (Get-ItemPropertyValue $fk $_) }
                } | Export-Csv "$OutDir\user-fonts.csv" -NoTypeInformation -Encoding UTF8
            }
            $fd = "$env:LOCALAPPDATA\Microsoft\Windows\Fonts"
            if (Test-Path $fd) { Copy-Item "$fd\*" $OutDir -Force -Recurse -ErrorAction SilentlyContinue }
        }
        'net'      {
            Get-SmbMapping -ErrorAction SilentlyContinue |
                Select-Object LocalPath, RemotePath, Status |
                Export-Csv "$OutDir\mapped-drives.csv" -NoTypeInformation -Encoding UTF8
            Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                Where-Object { $_.ServerAddresses } |
                Select-Object InterfaceAlias, @{n='ServerAddresses';e={$_.ServerAddresses -join ';'}} |
                Export-Csv "$OutDir\dns-servers.csv" -NoTypeInformation -Encoding UTF8
        }
        'apps'     {
            $keys = @(
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
                'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
            )
            Get-ItemProperty $keys -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName } |
                Select-Object DisplayName, DisplayVersion, Publisher, InstallDate |
                Sort-Object DisplayName -Unique |
                Export-Csv "$OutDir\installed-software.csv" -NoTypeInformation -Encoding UTF8
            if (Get-Command winget -ErrorAction SilentlyContinue) {
                try { winget export -o "$OutDir\winget.json" --include-versions --accept-source-agreements 2>$null | Out-Null } catch { }
            }
        }
        'license'  {
            try { cscript //nologo "$env:WINDIR\System32\slmgr.vbs" /dli | Out-File "$OutDir\license-windows.txt" -Encoding UTF8 } catch { }
            try {
                Get-CimInstance SoftwareLicensingService -ErrorAction SilentlyContinue |
                    Select-Object OA3xOriginalProductKey | Format-List |
                    Out-File "$OutDir\license-oem-key.txt" -Encoding UTF8
            } catch { }
        }
        'drivers'  {
            try { & pnputil /export-driver * "$OutDir" 2>$null | Out-File "$OutDir\export.log" } catch { }
        }
    }
}

# ==================================================================
#  后台脚本 A：统计各项大小
#  注意：一律用 AddScript(代码) 再逐个 AddArgument(参数)，因为
#        AddScript(代码, 参数1, 参数2) 这个重载在部分机器上不存在。
# ==================================================================
$SizeCode = @'
param($Items, $Table, $Flag)
foreach ($i in $Items) {
    $t = [long]0
    try {
        if ($i['Type'] -eq 'File') {
            $t = ([System.IO.FileInfo]::new([string]$i['Src'])).Length
        } elseif ([System.Management.Automation.PSTypeName]'FastFS'.Type) {
            # 每个目录最多花 8 秒，超时就先给个大概值，不让界面一直等
            $t = [FastFS]::DirSize([string]$i['Src'], 8000)
        } elseif (Test-Path -LiteralPath $i['Src']) {
            $base = ([string]$i['Src']).TrimEnd('\')
            $stk = New-Object 'System.Collections.Generic.Stack[string]'
            $stk.Push($base)
            while ($stk.Count -gt 0) {
                $cur = $stk.Pop()
                $di = $null
                try { $di = [System.IO.DirectoryInfo]::new([string]$cur) } catch { continue }
                try { foreach ($f in $di.EnumerateFiles()) { $t += $f.Length } } catch { }
                try {
                    foreach ($d in $di.EnumerateDirectories()) {
                        if (($d.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                        $stk.Push($d.FullName)
                    }
                } catch { }
            }
        }
    } catch { }
    $Table[$i['Id']] = $t
}
$Flag['Done'] = $true
'@

# ==================================================================
#  后台脚本 B：旧机文件清单
# ==================================================================
$PrepCode = @'
param($State, $Items)
# 索引表：序号 -> 源文件全路径。下载时只传序号，路径绝不进 URL。
$map    = New-Object 'System.Collections.Generic.Dictionary[int,string]'
$lines  = New-Object 'System.Collections.Generic.List[string]'
$total  = [long]0
$count  = 0
# 每一项实际排进来多少个文件。收完要对一遍：一个勾上的文件夹如果一个文件
# 都没排进来（空目录、路径读不到、权限不足），以前是彻底静默的——用户勾了
# 两项，新机上只出现一项的数据，界面上一个字都不提，只能靠猜。现在逐项
# 记数，0 文件的项在旧机日志里点名，新机那边也能看到。
$empties = New-Object 'System.Collections.Generic.List[string]'
foreach ($it in $Items) {
    $prefix = $it['Rel']
    $got    = [long]0
    try {
        $src = [string]$it['Src']
        $isFile = $false
        if ($it['Type'] -eq 'File') { $isFile = $true }
        else {
            # 只有「确实存在、而且确实是个文件」才算文件。
            # 以前这里写的是「DirectoryInfo 不存在就当文件」，于是一个被删掉的
            # 文件夹会被当成一个 0 字节文件，凭空冒出一条 extra\xxx\xxx 的记录，
            # 用户在新机上看到的是一个空文件，而不是「这个文件夹没了」。
            try {
                if (Test-Path -LiteralPath $src -PathType Leaf) { $isFile = $true }
            } catch { }
        }

        if ($isFile) {
            $fi  = [System.IO.FileInfo]::new($src)
            # 单个文件也可能已经不在了（用户勾完之后被删/改名）。FileInfo.Length
            # 对不存在的文件会抛异常，被外层 catch 吞掉，于是这一项无声消失。
            if ($fi.Exists) {
                $rel = "$prefix\" + $fi.Name
                $map[$count] = $src
                $lines.Add("$count`t$($fi.Length)`t$rel")
                $total += $fi.Length; $count++; $got = 1
            }
        } elseif (-not (Test-Path -LiteralPath $src)) {
            # 路径根本不在（文件夹被删了/改名了/盘不在）。以前这里会走进
            # 「当文件处理」的分支，或者被 FastFS 当成空文件夹，两种都是静默的。
            # 具体的报告由循环末尾统一做（$got 仍是 0），这里只负责别再往下走。
        } else {
            $srcBase = ([string]$it['Src']).TrimEnd('\')
            $useFast = $false
            try { $useFast = [bool]([System.Management.Automation.PSTypeName]'FastFS'.Type) } catch { }

            if ($useFast) {
                # C# 一次性把整棵目录树扫完，比 PowerShell 循环快得多
                $entries = $null
                $sub = [long]0
                try { $sub = [FastFS]::ListFiles($srcBase, [ref]$entries) } catch { $entries = $null }
                if ($null -ne $entries) {
                    foreach ($e in $entries) {
                        $tab = $e.IndexOf("`t")
                        if ($tab -lt 1) { continue }
                        $len   = $e.Substring(0, $tab)
                        $plain = $e.Substring($tab + 1)
                        $rel   = $prefix + '\' + $plain.Substring($srcBase.Length).TrimStart('\')
                        $map[$count] = $plain
                        $lines.Add("$count`t$len`t$rel")
                        $count++; $got++
                    }
                    $total += $sub
                }
                $State.FileCount = $count
            } else {
                $stk = New-Object 'System.Collections.Generic.Stack[string]'
                $stk.Push($srcBase)
                while ($stk.Count -gt 0) {
                    $cur = $stk.Pop()
                    $di  = $null
                    try { $di = [System.IO.DirectoryInfo]::new([string]$cur) } catch { continue }
                    try {
                        foreach ($f in $di.EnumerateFiles()) {
                            if (($f.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                            $plain = $f.FullName
                            $sub2  = $plain.Substring($srcBase.Length).TrimStart('\')
                            $rel   = "$prefix\$sub2"
                            $map[$count] = $plain
                            $lines.Add("$count`t$($f.Length)`t$rel")
                            $total += $f.Length; $count++; $got++
                        }
                    } catch { }
                    try {
                        foreach ($d in $di.EnumerateDirectories()) {
                            if (($d.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                            $stk.Push($d.FullName)
                        }
                    } catch { }
                    if (($count % 2000) -eq 0) { $State.FileCount = $count }
                }
            }
        }
    } catch { }
    if ($got -eq 0) {
        $lbl = [string]$it['Src']
        if ($it['Type'] -eq 'Sys') { $lbl = [string]$it['Rel'] }
        $empties.Add($lbl)
    }
}
$State.Map        = $map
$State.FileLines  = $lines
$State.FileCount  = $count
$State.TotalBytes = $total
$State.EmptyItems = $empties
$State.PrepDone   = $true
'@

# ==================================================================
#  后台脚本 C：旧机 HTTP 服务（单个工作线程）
#
#  监听器由主脚本建好传进来，这里只跑 GetContext 循环。
#  主脚本按并发数起 N 个 runspace 跑同一份代码，共享一个监听器
#  （HttpListener.GetContext 支持多线程并发调用），这样就能同时
#  处理多个下载请求。以前监听和处理挤在一个线程里，大文件量下
#  请求只能一个一个排队。
# ==================================================================
$ServerCode = @'
param($State, $Listener, $WorkerId)
function Send-Json($ctx, $obj) {
    $b = [System.Text.Encoding]::UTF8.GetBytes(($obj | ConvertTo-Json -Depth 8 -Compress))
    $ctx.Response.StatusCode      = 200
    $ctx.Response.ContentType     = 'application/json; charset=utf-8'
    $ctx.Response.ContentLength64 = $b.Length
    $ctx.Response.OutputStream.Write($b, 0, $b.Length)
}
function Send-Err($ctx, [int]$code, [string]$msg) {
    try {
        $b = [System.Text.Encoding]::UTF8.GetBytes((@{ ok = $false; error = $msg } | ConvertTo-Json -Compress))
        $ctx.Response.StatusCode      = $code
        $ctx.Response.ContentType     = 'application/json; charset=utf-8'
        $ctx.Response.ContentLength64 = $b.Length
        $ctx.Response.OutputStream.Write($b, 0, $b.Length)
    } catch { }
}

$State.Listening = $true
$svcKey = 's' + [string]$WorkerId
# 已发送的字节数用 'sb' + 线程号，和文件数（'s' + 线程号）区分开。
# 注意不能用大小写区分：PowerShell 的 @{} / Synchronized 哈希表默认
# 不区分大小写，'S1' 和 's1' 会当成同一个键，两个数会互相覆盖。
$svcBKey = 'sb' + [string]$WorkerId
$svcBytes = [long]0
# 1MB 缓冲区只分配一次，循环里反复用。以前每个请求都 New 一个 1MB 数组，
# 六百万个文件就是六百万次 1MB 分配，光 GC 就能把机器拖垮。
$buf = New-Object byte[] (1MB)

while (-not $State.Stop) {
    $ctx = $null
    try { $ctx = $Listener.GetContext() } catch { break }
    if ($null -eq $ctx) { continue }
    # 连接复用（KeepAlive）下，一个客户端连接会被同一条 TCP 反复使用；
    # 单个请求出问题不能让整个线程退出，否则并发数会越跑越少。
    # 下面的 catch 只吞掉当前请求的异常，循环继续。
    try {
        $req  = $ctx.Request
        $path = $req.Url.AbsolutePath.TrimEnd('/').ToLower()
        $code = $req.QueryString['code']

        if ($path -eq '/api/ping') {
            Send-Json $ctx @{ ok = $true; app = 'PCMigrate'; version = $State.Version;
                              machine = $State.Machine; oldUser = $State.OldUser }
        }
        elseif ($code -ne $State.Code) {
            Send-Err $ctx 403 '配对码不正确'
        }
        elseif ($path -eq '/api/inventory') {
            Send-Json $ctx @{ ok = $true; items = $State.Items }
        }
        elseif ($path -eq '/api/sizes') {
            Send-Json $ctx @{ ok = $true; ready = [bool]$State.SizeDone; sizes = $State.ItemSizes }
        }
        elseif ($path -eq '/api/status') {
            # empties：排进来 0 个文件的选中项（空目录、路径读不到、权限不足）。
            # 新机要靠它告诉用户「你勾的这一项什么都没有」，否则用户只会看到
            # 「勾了两项、只到一项」而界面上没有任何解释。
            Send-Json $ctx @{ ok = $true; ready = [bool]$State.PrepDone;
                              files = [long]$State.FileCount; bytes = [long]$State.TotalBytes;
                              empties = @($State.EmptyItems) }
        }
        elseif ($path -eq '/api/files') {
            # 流式发送。以前用 StringBuilder 把整份清单拼成一个大字符串
            # 再 GetBytes，一百多万个文件时这一个请求就要几百 MB 内存
            # （拼接 ~220MB + 字节数组 ~110MB）。改成 SendChunked 分批写，
            # 内存占用恒定。注意：设了 SendChunked 就不能再设 ContentLength64，
            # 两者互斥，会抛异常。
            if (-not $State.PrepDone) { Send-Err $ctx 503 '旧机仍在整理文件清单' }
            else {
                $ctx.Response.StatusCode      = 200
                $ctx.Response.ContentType     = 'text/plain; charset=utf-8'
                $ctx.Response.SendChunked     = $true
                $out = $ctx.Response.OutputStream
                $enc = [System.Text.Encoding]::UTF8
                $sb  = New-Object System.Text.StringBuilder
                [void]$sb.Append("$($State.FileCount)`n")
                $n = 0
                foreach ($l in $State.FileLines) {
                    [void]$sb.Append($l).Append("`n")
                    $n++
                    if ($n -ge 4096) {
                        $b = $enc.GetBytes($sb.ToString())
                        $out.Write($b, 0, $b.Length)
                        [void]$sb.Clear()
                        $n = 0
                    }
                }
                if ($sb.Length -gt 0) {
                    $b = $enc.GetBytes($sb.ToString())
                    $out.Write($b, 0, $b.Length)
                }
            }
        }
        elseif ($path -eq '/api/file') {
            # 只接受序号，路径绝不进 URL。
            # 以前用 ?rel=<路径> 传，HttpListener 会自动做 URL 解码，
            # 而键是手动 EscapeDataString 编码的，两边对不上，全部 404。
            # 改成序号后，中文、空格、反斜杠、加号都不会再出问题。
            $idxTxt = $req.QueryString['i']
            $src = $null
            $idx = -1
            if ($idxTxt -and [int]::TryParse($idxTxt, [ref]$idx)) {
                if ($State.Map.ContainsKey($idx)) { $src = $State.Map[$idx] }
            }
            if (-not $src) { Send-Err $ctx 404 '文件不在可迁移清单中' }
            else {
                $fs = $null
                try {
                    # 加 \\?\ 前缀。node_modules 那种深层目录很容易超过 260 字符，
                    # 实测过 269 字符的源路径：不加前缀这里抛
                    # DirectoryNotFoundException，上层 catch 回给新机一个 500，
                    # 界面上就是「528 个文件失败」。
                    $fs = [System.IO.FileStream]::new([FastFS]::P([string]$src), [System.IO.FileMode]::Open,
                            [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                    $len   = $fs.Length
                    $start = [long]0
                    $end   = $len - 1
                    $partial = $false
                    $range = $req.Headers['Range']
                    if ($range -and $range -match 'bytes=(\d+)-(\d*)') {
                        $start = [long]$Matches[1]
                        if ($Matches[2] -ne '') { $end = [long]$Matches[2] }
                        if ($start -lt $len) { $partial = $true } else { $start = 0; $end = $len - 1 }
                    }
                    $cnt = $end - $start + 1
                    if ($cnt -lt 0) { $cnt = 0 }
                    $ctx.Response.ContentType     = 'application/octet-stream'
                    $ctx.Response.StatusCode      = if ($partial) { 206 } else { 200 }
                    $ctx.Response.ContentLength64 = $cnt
                    if ($partial) { $ctx.Response.AddHeader('Content-Range', "bytes $start-$end/$len") }
                    $fs.Position = $start
                    $left = $cnt
                    $out  = $ctx.Response.OutputStream
                    while ($left -gt 0 -and -not $State.Stop) {
                        $want = [Math]::Min([long]$buf.Length, $left)
                        $read = $fs.Read($buf, 0, [int]$want)
                        if ($read -le 0) { break }
                        $out.Write($buf, 0, $read)
                        $left -= $read
                        $svcBytes += $read
                    }
                    # 只累加自己的键，避免多个线程同时读写同一个数
                    $State.Counters[$svcKey]  = [int]$State.Counters[$svcKey] + 1
                    $State.Counters[$svcBKey] = $svcBytes
                } finally { if ($fs) { $fs.Dispose() } }
            }
        }
        else { Send-Err $ctx 404 '未知接口' }
    } catch {
        try { Send-Err $ctx 500 $_.Exception.Message } catch { }
    } finally {
        try { $ctx.Response.OutputStream.Close() } catch { }
        try { $ctx.Response.Close() } catch { }
    }
}
$State.Listening = $false
'@

# ==================================================================
#  后台脚本 D：新机下载（单个工作线程）
#
#  任务放在一个线程安全的共享队列里，主脚本起 N 个 runspace 跑同一份
#  代码一起取任务。以前是一个 foreach 从头传到尾，一百多万个文件时
#  每个文件的往返和建连开销完全无法掩盖，慢到没法用。
#
#  每个工作线程只写自己的计数器键（b/d/f + workerId），主脚本求和显示，
#  这样不用加锁也不会丢数。
# ==================================================================
$DownCode = @'
param($State, $Queue, $Port, $IP, $Code, $WorkerId, $ConnLimit, $NoOverwrite)
$id   = [string]$WorkerId
$bKey = 'b' + $id
$dKey = 'd' + $id
$fKey = 'f' + $id
$bytes  = [long]0
$net    = [long]0
$done   = [long]0
$failed = [long]0
# n<id> = 真正从网络下载下来的字节数（不含「上次已经传好、这次跳过」的部分）。
# 进度条用的是 b<id>（把已完成的文件也算进去，续传时百分比才对得起来），
# 这个 n<id> 只用来验证「已传完的文件确实没有被重复下载」。
$nKey = 'n' + $id
# 1MB 缓冲区只分配一次，循环里反复用
$buf = New-Object byte[] (1MB)

# 每台主机的最大并发连接数在这里再确认一次。新机点「连接」时 .NET 就已经为旧机
# 建好 ServicePoint 并把上限按当时的值钉死了，主线程之后再改默认值对它无效——
# 16 个下载线程于是只能挤 2 条 TCP，每条都被一个大文件占住，其余的排在池子里
# 等到超时，看起来就是「传一半彻底不动」。只做一次，不进热循环。
try {
    $sp = [System.Net.ServicePointManager]::FindServicePoint([uri]"http://$IP`:$Port/")
    if ($sp -and $sp.ConnectionLimit -lt $ConnLimit) { $sp.ConnectionLimit = $ConnLimit }
} catch { }

while (-not $State.Stop) {
    $j = $null
    # 有界阻塞队列：空的时候这里会等，不会空转烧 CPU。
    # 取不到要分两种：队列还有活（超时）就继续等；主线程已经
    # CompleteAdding 且取空（IsCompleted）就说明干完了，线程退出。
    $took = $false
    try { $took = $Queue.TryTake([ref]$j, 1000) } catch { break }
    if (-not $took) {
        if ($Queue.IsCompleted) { break } else { continue }
    }
    if ($null -eq $j) { break }

    $rel  = [string]$j['Rel']
    $dest = [string]$j['Dest']
    $size = [long]$j['Size']
    $idx  = [int]$j['Idx']
    # 目标路径可能超过 260 字符（node_modules 那种深层目录），所以下面所有跟
    # 文件系统打交道的地方都走 [FastFS]::P() 加上 \\?\ 前缀。不加的话，实测
    # 271 字符的目标路径会在建目录和建文件时双双失败，那 528 个文件就是这么丢的。
    # 注意：$dest 本身保持普通写法，因为它是「给人看的路径」、也是 rel 计算基准。
    $destP = [FastFS]::P($dest)
    $dir   = Split-Path -Parent $dest
    try {
        $dirP = [FastFS]::P($dir)
        if (-not [System.IO.Directory]::Exists($dirP)) { [void][System.IO.Directory]::CreateDirectory($dirP) }
    } catch { }

    $ok   = $false
    $tryN = 0
    # 这个文件已经计进 $bytes 的字节数。半途失败再重试时，前面那部分不能
    # 重复累加，否则进度会一路虚涨；断点续传时要把它算进来，进度才不会倒退。
    $counted = [long]0
    # 目标目录下先写 xxx.part，传完再改名成正式名字。
    # 好处：断在中途时，正式文件名下永远是一个完整可用的文件，不会留下一个
    # 长度不对、内容缺半截的假文件；下次续传也从 .part 接着写，不碰正式文件。
    $partP = "$destP.part"
    while (-not $ok -and $tryN -lt 3 -and -not $State.Stop) {
        $tryN++
        $have = [long]0
        # 正式文件已经存在且大小对：说明上次已经传完了，直接跳过（不重复传）。
        $doneHere = $false
        try {
            $fi = [System.IO.FileInfo]::new($destP)
            if ($fi.Exists -and $fi.Length -eq $size -and $size -gt 0) { $doneHere = $true }
        } catch { }
        if ($doneHere) {
            $bytes += ($size - $counted); $counted = $size
            $State.Counters[$bKey] = $bytes
            $ok = $true; break
        }
        # 勾了「不覆盖新机上已有的同名文件」：只要这个文件在新机上已经有了
        # （哪怕大小和旧机不一样），就原样留着，不传也不改。
        if ($NoOverwrite) {
            $exists = $false
            try { $exists = [System.IO.File]::Exists($destP) } catch { }
            if ($exists) {
                $bytes += ($size - $counted); $counted = $size
                $State.Counters[$bKey] = $bytes
                $ok = $true; break
            }
        }
        # 没传完的临时文件就是断点，从它的长度接着传。
        try {
            $pfi = [System.IO.FileInfo]::new($partP)
            if ($pfi.Exists) { $have = $pfi.Length }
        } catch { }
        # 这里以前有一句「$have 比清单里的 size 大就当成残片丢掉」。那是错的：
        # 清单是几分钟前扫的，正在被写入的日志早就长大了，.part 比旧 size 大
        # 完全正常，丢掉等于白传几十上百 MB。长度合不合法由旧机说了算——
        # 它的 Range 处理里写着「起点 ≥ 文件当前长度就整份重发（回 200）」，
        # 下面正好有对应分支把 $have 归零重来。这里的判断是多余的。
        if ($have -gt $counted) { $bytes += ($have - $counted); $counted = $have; $State.Counters[$bKey] = $bytes }
        try {
            $url = "http://$IP`:$Port/api/file?code=$Code&i=$idx"
            $rq = [System.Net.HttpWebRequest]::Create($url)
            # Timeout 只管「从发出请求到响应头到达」这一段（实测确认：它不覆盖
            # 响应体，体上停顿多久都不会触发它）。30 秒是排队等连接 + 旧机开始
            # 响应的上限，足够了。
            $rq.Timeout = 30000
            # ReadWriteTimeout 是**每一次读**的超时（实测确认：服务端在响应体中间
            # 停 6 秒，这个值设 2 秒就恰好在 2.2 秒抛「操作已超时」）。所以这里
            # 必须是「多久没收到任何数据就认为断了」，而不是「整个文件多久传完」——
            # 以前写的是 24 小时，等于一旦对端哑火，工作线程就干等一整天，界面
            # 上看到的就是「传一半彻底不动」。60 秒足够容纳网络的正常抖动和 TCP
            # 重传，真停了就抛异常，交给下面的重试从断点接着传。
            # 大文件不受影响：只要数据在流动，每次 Read 都会很快返回。
            $rq.ReadWriteTimeout = 60000
            # 复用连接：一百多万个文件如果每个都重新建 TCP，光是握手就能耗掉几小时
            $rq.KeepAlive = $true
            # 只要 .part 里已经有字节就发 Range。**不要**拿它跟清单里的 size 比：
            # 两者的关系什么都说明不了。
            #   .part 比 size 短 → 正常续传，旧机回 206；
            #   .part 比 size 长 → 文件在清单之后长大了，旧机照旧回 206（起点仍
            #     在文件内）；
            #   .part 比文件的当前长度还长 → 文件被改短了，旧机回 200 整份重发，
            #     下面的分支会把 $have 归零重新写。
            # 三种情况旧机的 Range 处理都能判，客户端自己再判一次只会判错：
            # 以前写的是 $have -lt $size，于是「.part 比清单长」时干脆不发 Range，
            # 旧机回 200 又不符合「发过 Range」的复位条件，最后把整份新文件
            # Append 到旧 .part 后面，落一个永远对不上长度的垃圾文件。
            $wantRange = ($have -gt 0)
            if ($wantRange) { $rq.AddRange($have) }
            $rs  = $null; $in = $null; $outs = $null
            # 本次响应声明的「文件总长度」。200 时等于 Content-Length；
            # 206 时 Content-Length 只是这一段，真正的总长在 Content-Range 的
            # 「bytes 起点-终点/总长」里。判断传完没有必须以它为准——
            # 清单是几分钟前扫的，正在被写入的日志文件早就长大了，
            # 按清单里的旧 size 判就永远「大小不符」（实测 web.err.log
            # 从 154 MB 涨到 158 MB，每次都差一截，重试三次就放弃）。
            $totalLen = [long]-1
            try {
                $rs  = $rq.GetResponse()
                $in  = $rs.GetResponseStream()

                # 续传时旧机可能已经把文件改短了（日志被截断、镜像被重建）。
                # 那时 Range 起点比文件还长，服务端会当成「整份重发」，回 200
                # 而不是 206。若还按 Append 往 .part 后面接，就会得到
                # 「旧半截 + 新整份」的垃圾，长度永远对不上。
                if ($wantRange -and [int]$rs.StatusCode -ne 206) {
                    $have = [long]0
                    if ($counted -gt 0) { $bytes -= $counted; $counted = [long]0 }
                    $State.Counters[$bKey] = $bytes
                }

                if ([int]$rs.StatusCode -eq 206) {
                    $cr = $rs.Headers['Content-Range']
                    if ($cr -and $cr -match '/(\d+)\s*$') { $totalLen = [long]$Matches[1] }
                }
                # 206 却没给出可解析的 Content-Range（本程序不会这样，但别的服务端
                # 有可能）时不能退回 ContentLength：那只是「这一段」的长度，
                # 拿它当总长就会把一个刚续传完的文件判成没传完。既然我们是
                # 从 $have 接着要的，总长必然是 $have + 这一段。
                if ($totalLen -lt 0 -and $have -gt 0 -and [int]$rs.StatusCode -eq 206 -and $rs.ContentLength -ge 0) {
                    $totalLen = $have + [long]$rs.ContentLength
                }
                if ($totalLen -lt 0 -and $rs.ContentLength -ge 0) { $totalLen = [long]$rs.ContentLength }

                $mode = if ($have -gt 0) { [System.IO.FileMode]::Append } else { [System.IO.FileMode]::Create }
                $outs = [System.IO.FileStream]::new($partP, $mode, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
                while ($true) {
                    if ($State.Stop) { break }
                    $r = $in.Read($buf, 0, $buf.Length)
                    if ($r -le 0) { break }
                    $outs.Write($buf, 0, $r)
                    $bytes += $r; $counted += $r; $net += $r
                    $State.Counters[$bKey] = $bytes
                    $State.Counters[$nKey] = $net
                }
                # 把数据真正刷到盘上再改名：万一就在这会儿断电/重启，改名前
                # 的 .part 还是完好的断点，不会被当成传完。
                try { $outs.Flush($true) } catch { }
            } finally {
                # 必须保证关掉：以前读中途抛异常时这个 FileStream 一直开着，
                # 目标文件被本进程独占锁住，接着重试自己都打不开（别的程序
                # 想动这个文件也会被拒），盘的占用空间也一直挂着。
                if ($outs) { try { $outs.Dispose() } catch { } }
                if ($in)   { try { $in.Dispose() }   catch { } }
                if ($rs)   { try { $rs.Dispose() }   catch { } }
            }
            $now = ([System.IO.FileInfo]::new($partP)).Length
            # 以这次拿到的真实长度为准；服务端没给（本程序不会）才退回清单里的 size。
            # 注意不能要求 $now -gt 0：源文件本来就是空文件时两边都是 0，那也是一份
            # 完整的内容，拒绝它就等于永远传不完空文件。
            if ($totalLen -lt 0) { $totalLen = $size }
            if ($now -eq $totalLen) {
                # 长度正好，落成正式文件。半截的内容始终只在 .part 里，正式文件
                # 要么是上一版完整的、要么是这一版完整的，不会出现半截的。
                # 全走 \\?\ 前缀：长路径下不加前缀，Move/Replace 一样会失败，
                # 那样数据全传完了却在最后一步功亏一篑。
                if ([System.IO.File]::Exists($destP)) {
                    # File.Replace 的第三个参数是「备份文件路径」，不能传 $null：
                    # PowerShell 会把 $null 绑成空字符串，而空字符串不是合法路径，
                    # 于是 Replace 抛「路径的形式不合法」。以前这里就是传 $null，
                    # 靠下面 catch 里的 Copy 兜底才没露馅。现在传一个真的备份路径，
                    # 它是原子的；万一仍失败，再退回 Copy。
                    $bakP = "$destP.bak"
                    try {
                        [System.IO.File]::Replace($partP, $destP, $bakP)
                        try { [System.IO.File]::Delete($bakP) } catch { }
                    } catch {
                        [System.IO.File]::Copy($partP, $destP, $true)
                        try { [System.IO.File]::Delete($partP) } catch { }
                    }
                } else {
                    [System.IO.File]::Move($partP, $destP)
                }
                $ok = $true
            }
            else {
                # 报「实际拿到多少 / 这一份本该多长」——以前报的是清单里的 size，
                # 而清单是几分钟前扫的，正在写的日志文件早就长大了，两个数一对
                # 不上就让人以为是传输出了问题，其实是文件本身在变。
                $State.Errors.Add("$rel 只传了 $now / $totalLen 字节，下次接着传")
            }
        } catch {
            # 旧机出错时会回一个 JSON 体：{ ok:false, error:"<真正的例外信息>" }。
            # 以前这里只取 $_.Exception.Message，那对 HTTP 错误就是干巴巴的
            # 「远程服务器返回错误: (500) 内部服务器错误」——等于什么都没说。
            # 用户拿到一屏 500 也没法判断到底是文件被别的程序占着、路径读不到、
            # 还是权限不够。这里把服务端写的那句话读出来附在后面。
            #
            # 注意必须顺着 InnerException 往下找：PowerShell 调 .NET 方法失败时
            # 抛的是 MethodInvocationException，真正的 WebException（带着
            # .Response）在它里面。直接读 $_.Exception.Response 实测是 $null，
            # 整个「旧机说」就是一句废话——这里已经踩过一次，别再退回那样写。
            $msg = $_.Exception.Message
            try {
                $wresp = $null
                $cursor = $_.Exception
                for ($ei = 0; $ei -lt 4 -and $cursor -and -not $wresp; $ei++) {
                    try { $wresp = $cursor.Response } catch { }
                    if ($wresp) { break }
                    try { $cursor = $cursor.InnerException } catch { $cursor = $null }
                }
                if ($wresp) {
                    $srb = New-Object System.IO.StreamReader($wresp.GetResponseStream(), [System.Text.Encoding]::UTF8)
                    $body = $srb.ReadToEnd()
                    $srb.Dispose()
                    if ($body) {
                        $said = $body
                        try {
                            $jo = $body | ConvertFrom-Json
                            if ($jo.error) { $said = [string]$jo.error }
                        } catch { }
                        $msg = "$msg —— 旧机说：$said"
                    }
                    try { $wresp.Dispose() } catch { }
                }
            } catch { }
            $State.Errors.Add("$rel 第 $tryN 次失败：$msg")
            Start-Sleep -Seconds 2
        }
    }
    if ($ok) { $done++; $State.Counters[$dKey] = $done }
    else { $failed++; $State.Counters[$fKey] = $failed }
}
'@

# ==================================================================
#  后台脚本 E：新机取清单 + 派活（生产者线程）
#
#  以前这一段整个跑在 UI 线程上：轮询等旧机整理清单（可能几十分钟）、
#  再一条条读下上百万行的清单、逐条解析落点并入队。这期间窗口完全冻住，
#  拖不动、按钮没反应、点到也不激活——用户看到的就是「接收程序特别卡」。
#
#  现在丢到独立 runspace 里跑，UI 线程只从 $State 上的计数器读进度。
# ==================================================================
$FeedCode = @'
param($State, $Queue, $Port, $IP, $Code, $DestMap, $OldUser, $HomePath, $TempSysPath)

function Resolve-Dest([string]$rel, $destMap, [string]$oldUser) {
    $p = "users\$oldUser\"
    if ($rel.StartsWith($p)) { return (Join-Path $HomePath $rel.Substring($p.Length)) }
    if ($rel -like 'sys\*')  { return (Join-Path $TempSysPath $rel) }
    $best = $null; $bestLen = -1
    foreach ($k in $destMap.Keys) {
        if ($rel -eq $k) { return $destMap[$k].Base }
        if ($rel.StartsWith($k + '\') -and $k.Length -gt $bestLen) { $best = $k; $bestLen = $k.Length }
    }
    if ($best) { return (Join-Path $destMap[$best].Base $rel.Substring($best.Length + 1)) }
    return $null
}

try {
    # 1) 等旧机把清单整理好
    $State.Phase = 'wait'
    $ready = $false
    $dead = 0
    while (-not $State.Stop) {
        try {
            $rq = [System.Net.HttpWebRequest]::Create("http://$IP`:$Port/api/status?code=$Code")
            $rq.Timeout = 15000; $rq.KeepAlive = $false
            $rs = $rq.GetResponse()
            $sr = New-Object System.IO.StreamReader($rs.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $s  = $sr.ReadToEnd() | ConvertFrom-Json
            $sr.Dispose(); $rs.Dispose()
            $State.SourceFiles = [long]$s.files
            $State.SourceBytes = [long]$s.bytes
            # 旧机点名「这些勾选项里一个文件都没有」。必须带回来给用户看：
            # 否则勾了两项、只到一项时，新机这边没有任何线索可循。
            if ($s.empties) { $State.EmptyRemote = @($s.empties) }
            $dead = 0
            if ($s.ready) { $ready = $true; break }
        } catch {
            # 旧机中途关掉/掉线时不能死等：连续 20 次（约 10 秒）不通就报错退出。
            $dead++
            if ($dead -ge 20) {
                $State.FeedError = '和旧机失去联系，请确认旧机的服务还在运行。'
                break
            }
        }
        Start-Sleep -Milliseconds 500
    }
    if (-not $ready) { $State.FeedDone = $true; return }

    # 2) 拉清单，逐条解析落点后入队
    $State.Phase = 'listing'
    $rq = [System.Net.HttpWebRequest]::Create("http://$IP`:$Port/api/files?code=$Code")
    # 读清单：同样是「每一次读」的超时。几十万行的流式响应，只要数据在流动
    # 每次读都会很快返回，60 秒足够；真停了就报错，而不是像以前那样无限等下去
    # （以前这里写的是 Timeout.Infinite，旧机一旦哑火，界面就永远停在
    # 「正在整理待传清单…」，用户看到的就是「不传了」）。
    $rq.Timeout = 180000
    $rq.ReadWriteTimeout = 60000
    $rq.KeepAlive = $true
    $rs = $rq.GetResponse()
    $sr = New-Object System.IO.StreamReader($rs.GetResponseStream(), [System.Text.Encoding]::UTF8)

    $total   = [long]0
    $count   = 0
    $skipped = 0
    $null = $sr.ReadLine()          # 第一行是条数
    while ($null -ne ($line = $sr.ReadLine())) {
        if ($State.Stop) { break }
        if (-not $line) { continue }
        # 每行格式：序号 \t 大小 \t 相对路径
        $parts = $line -split "`t", 3
        if ($parts.Count -lt 3) { continue }
        $idx = 0
        if (-not [int]::TryParse($parts[0], [ref]$idx)) { continue }
        $size = [long]$parts[1]
        $rel  = $parts[2]
        $dest = Resolve-Dest $rel $DestMap $OldUser
        # 解析不出落点就说明这项没被勾上、或者新机上找不到对应盘。
        # 必须计数并报出来——以前是静默 continue，用户看到的是「没有文件」
        # 或者干脆显示「迁移完成」，却一个字节都没传。
        if (-not $dest) { $skipped++; continue }
        $job = @{ Rel = $rel; Idx = $idx; Size = $size; Dest = $dest }
        # 队列满了就在这等到有空位（背压）。用带超时的 TryAdd 而不是
        # Add，是为了在用户点「取消」时能及时醒过来——否则工作线程先退出了，
        # 这个线程会永远卡在 Add 上。
        $added = $false
        while (-not $added -and -not $State.Stop) {
            try { $added = $Queue.TryAdd($job, 500) } catch { break }
        }
        if (-not $added) { break }
        $total += $size; $count++
        $State.PlannedBytes = $total
        $State.PlannedCount = $count
    }
    $sr.Dispose(); $rs.Dispose()
    $State.Skipped = $skipped
} catch {
    $State.FeedError = $_.Exception.Message
} finally {
    # 告诉工作线程不会再有了；队列里剩余的它们接着做完
    try { $Queue.CompleteAdding() } catch { }
    $State.FeedDone = $true
}
'@

# ==================================================================
#  后台脚本 F：新机查询各项大小
#
#  以前这个请求由界面定时器每 500 毫秒同步发一次，单次最长等 15 秒。
#  旧机正忙着发文件时这个请求会排在后面，界面就一直卡在那儿。
# ==================================================================
$SizeFetchCode = @'
param($State, $Port, $IP, $Code, $Table, $Flag)
while (-not $State.Stop) {
    try {
        $rq = [System.Net.HttpWebRequest]::Create("http://$IP`:$Port/api/sizes?code=$Code")
        $rq.Timeout = 15000; $rq.KeepAlive = $false
        $rs = $rq.GetResponse()
        $sr = New-Object System.IO.StreamReader($rs.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $txt = $sr.ReadToEnd()
        $sr.Dispose(); $rs.Dispose()
        $r = $txt | ConvertFrom-Json
        foreach ($p in @($r.sizes.PSObject.Properties)) { $Table[$p.Name] = [long]$p.Value }
        if ($r.ready) { $Flag['Ready'] = $true; break }
    } catch { }
    Start-Sleep -Milliseconds 1000
}
$Flag['Stopped'] = $true
'@

# ==================================================================
#  状态
# ==================================================================
$script:State = [hashtable]::Synchronized(@{
    Version    = $script:Version
    Machine    = $env:COMPUTERNAME
    OldUser    = $script:User
    Code       = ''
    Stop       = $false
    Listening  = $false
    Fatal      = ''
    Listener   = $null
    PrepDone   = $false
    FileCount  = 0
    TotalBytes = [long]0
    # 排进来 0 个文件的选中项（空目录 / 路径读不到）。旧机靠它点名提醒，
    # 新机通过 /api/status 读到后也会提示——不然用户勾了两项、只到一项，
    # 界面上没有任何线索。
    EmptyItems = $null
    FileLines  = $null
    Map        = $null
    Served     = 0
    Items      = @()
    ItemSizes  = [hashtable]::Synchronized(@{})
    SizeDone   = $false
    Done       = 0
    Bytes      = [long]0
    Failed     = 0
    Finished   = $false
    Current    = ''
    Index      = 0
    Errors     = $null
    # 并发进度：每个工作线程只写自己的键（b/d/f/s + 线程号），
    # 主脚本按编号求和显示。这样不需要加锁也不会互相覆盖。
    # 旧机另有 sb+线程号 记已发送字节，用来算实时速率。
    Counters   = [hashtable]::Synchronized(@{})
    # 新机：出清单的线程（生产者）的进度，界面定时器只读这些。
    Phase        = ''
    SourceFiles  = [long]0
    SourceBytes  = [long]0
    PlannedBytes = [long]0
    PlannedCount = 0
    Skipped      = 0
    # 旧机点名「这些勾选项里一个文件都没有」，新机读到后要转告用户。
    EmptyRemote  = $null
    EmptyLogged  = $false
    FeedDone     = $false
    FeedError    = ''
})
$script:SizeFlag = [hashtable]::Synchronized(@{ Done = $false })
$script:SizeTable = [hashtable]::Synchronized(@{})
$script:SizeFetchFlag = [hashtable]::Synchronized(@{ Ready = $false; Stopped = $false })
$script:Cats     = $null
$script:SizePs   = $null
$script:PrepPs   = $null; $script:PrepHandle   = $null
$script:SrvWorkers  = @()   # 旧机：N 个服务 runspace
$script:DownWorkers = @()   # 新机：N 个下载 runspace
$script:FeedPs      = $null # 新机：出清单的生产者 runspace
$script:FeedHandle  = $null
$script:SizeFetchPs = $null # 新机：查询各项大小
$script:SizeFetchHandle = $null
$script:DownQueue   = $null
$script:Concurrency = 1
$script:DownJobs = $null
$script:DownTotal = [long]0
$script:DownCount = 0
$script:OldUserCache = $script:User
$script:SizesFilled = $false
$script:TreeGuard = $false
$script:NodeById  = @{}
$script:NextDynId = 0
$script:ActivePort = 0

# ==================================================================
#  界面
# ==================================================================
$form                 = New-Object System.Windows.Forms.Form
$form.Text            = "$($script:AppName) v$($script:Version)"
$form.ClientSize      = New-Object System.Drawing.Size(940, 700)
$form.StartPosition   = 'CenterScreen'
$form.FormBorderStyle = 'FixedDialog'
$form.MaximizeBox     = $false
$form.Font            = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$form.BackColor       = [System.Drawing.Color]::FromArgb(248, 249, 251)
$cAcc = [System.Drawing.Color]::FromArgb(0, 120, 212)
$cDim = [System.Drawing.Color]::FromArgb(105, 110, 118)

# ---------------- 面板 1：选择身份 ----------------
$pMode = New-Object System.Windows.Forms.Panel
$pMode.Dock = 'Fill'; $pMode.BackColor = $form.BackColor
$form.Controls.Add($pMode)

$pMode.Controls.Add((New-Object System.Windows.Forms.Label -Property @{
    Text = '两台电脑之间搬家，先选一下你现在坐的是哪台'
    Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 15, [System.Drawing.FontStyle]::Bold)
    Location = New-Object System.Drawing.Point(56, 52); Size = New-Object System.Drawing.Size(840, 40) }))
$pMode.Controls.Add((New-Object System.Windows.Forms.Label -Property @{
    Text = "旧机和新机都要打开本程序，两个窗口同时保持开着。`n新机连上旧机之后，可以在新机上核对要搬走的内容。"
    Location = New-Object System.Drawing.Point(60, 98); Size = New-Object System.Drawing.Size(840, 50)
    ForeColor = $cDim }))

function New-BigButton([string]$text, [string]$sub, [int]$x) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = "$text`n`n$sub"
    $b.Location = New-Object System.Drawing.Point($x, 180)
    $b.Size = New-Object System.Drawing.Size(380, 180)
    $b.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 12)
    $b.FlatStyle = 'Flat'
    $b.BackColor = [System.Drawing.Color]::White
    $b.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(215, 218, 224)
    $b.Cursor = 'Hand'
    return $b
}
$btnSrc = New-BigButton '我是旧电脑' "（发送端）`n把数据提供给新机" 56
$btnDst = New-BigButton '我是新电脑' "（接收端）`n把数据接收过来" 486
$pMode.Controls.Add($btnSrc); $pMode.Controls.Add($btnDst)

$pMode.Controls.Add((New-Object System.Windows.Forms.Label -Property @{
    Text = '提示：两台电脑接同一个路由器，优先用网线。旧机上的软件最好先关掉——正在写入的数据库类文件可能拷到不一致的状态。'
    Location = New-Object System.Drawing.Point(60, 400); Size = New-Object System.Drawing.Size(820, 40)
    ForeColor = [System.Drawing.Color]::FromArgb(150, 95, 30) }))

# ---------------- 面板 2：旧机 ----------------
$pSrc = New-Object System.Windows.Forms.Panel
$pSrc.Dock = 'Fill'; $pSrc.BackColor = $form.BackColor; $pSrc.Visible = $false
$form.Controls.Add($pSrc)

$lbSrcInfo = New-Object System.Windows.Forms.Label
$lbSrcInfo.Location = New-Object System.Drawing.Point(16, 10)
$lbSrcInfo.Size = New-Object System.Drawing.Size(908, 44)
$lbSrcInfo.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10)
$lbSrcInfo.Text = '尚未启动。勾选要提供出去的内容（点分类前的勾选框可整组全选/全不选；展开「其他磁盘」里的盘可以钻到具体文件夹），然后点「启动发送服务」。'
$pSrc.Controls.Add($lbSrcInfo)

$btnStart  = New-Object System.Windows.Forms.Button
$btnStart.Text = '启动发送服务'; $btnStart.Location = New-Object System.Drawing.Point(16, 58)
$btnStart.Size = New-Object System.Drawing.Size(128, 32)
$btnStopS  = New-Object System.Windows.Forms.Button
$btnStopS.Text = '停止'; $btnStopS.Location = New-Object System.Drawing.Point(152, 58)
$btnStopS.Size = New-Object System.Drawing.Size(70, 32); $btnStopS.Enabled = $false
$btnSize   = New-Object System.Windows.Forms.Button
$btnSize.Text = '重新计算大小'; $btnSize.Location = New-Object System.Drawing.Point(230, 58)
$btnSize.Size = New-Object System.Drawing.Size(118, 32)
$btnAddD   = New-Object System.Windows.Forms.Button
$btnAddD.Text = '添加自定义文件夹…'; $btnAddD.Location = New-Object System.Drawing.Point(356, 58)
$btnAddD.Size = New-Object System.Drawing.Size(158, 32)
foreach ($b in @($btnStart, $btnStopS, $btnSize, $btnAddD)) { $pSrc.Controls.Add($b) }

# 全选 / 全不选：勾上就把所有分类和子项一起勾上，取消就一起取消。
# 放在分类树的正上方、左对齐（和树的左边缘一条线），一眼就看得出它管的是
# 下面这棵树。它只是个开关，默认不勾——树里各项该勾的还勾着，用户手动改
# 树里的勾选也不会同步回来。
$chkAll = New-Object System.Windows.Forms.CheckBox
$chkAll.Text = '全选 / 全不选'
$chkAll.Location = New-Object System.Drawing.Point(16, 92)
$chkAll.Size = New-Object System.Drawing.Size(160, 22)
$chkAll.Checked = $false
$pSrc.Controls.Add($chkAll)

$treeSrc = New-Object System.Windows.Forms.TreeView
$treeSrc.Location = New-Object System.Drawing.Point(16, 116)
$treeSrc.Size = New-Object System.Drawing.Size(908, 302)
$treeSrc.CheckBoxes = $true
$treeSrc.ShowLines = $true
$treeSrc.ShowPlusMinus = $true
$treeSrc.ShowRootLines = $true
$treeSrc.HideSelection = $false
$treeSrc.BackColor = [System.Drawing.Color]::White
$treeSrc.ItemHeight = 22
$pSrc.Controls.Add($treeSrc)

# 并发数：同时开几个下载/服务线程。文件多但都很小时，并发数越大越能
# 掩盖每个文件的往返开销；单个大文件为主时，调大帮助不大。
$pSrc.Controls.Add((New-Object System.Windows.Forms.Label -Property @{
    Text = '并发数'; Location = New-Object System.Drawing.Point(16, 400); Size = New-Object System.Drawing.Size(56, 22) }))
$cmbSrvConc = New-Object System.Windows.Forms.ComboBox
$cmbSrvConc.DropDownStyle = 'DropDownList'
$cmbSrvConc.Location = New-Object System.Drawing.Point(76, 397); $cmbSrvConc.Size = New-Object System.Drawing.Size(110, 24)
[void]$cmbSrvConc.Items.AddRange(@('自动', '4', '8', '16', '32'))
$cmbSrvConc.SelectedIndex = 0
$pSrc.Controls.Add($cmbSrvConc)
$pSrc.Controls.Add((New-Object System.Windows.Forms.Label -Property @{
    Text = '（文件很多很小时调大，单个大文件为主时帮助不大）'
    Location = New-Object System.Drawing.Point(194, 400); Size = New-Object System.Drawing.Size(430, 22)
    ForeColor = $cDim }))

# 旧机也要有进度条：新机在传的时候，旧机窗口上只能看到「已发送 xx」的文字，
# 没有直观的进度。两边看到的是同一件事，就该都有进度条。
$prgSrc = New-Object System.Windows.Forms.ProgressBar
$prgSrc.Location = New-Object System.Drawing.Point(16, 426); $prgSrc.Size = New-Object System.Drawing.Size(908, 22)
$prgSrc.Minimum = 0; $prgSrc.Maximum = 1000
$pSrc.Controls.Add($prgSrc)

$lbSrcStatus = New-Object System.Windows.Forms.Label
$lbSrcStatus.Location = New-Object System.Drawing.Point(16, 454)
$lbSrcStatus.Size = New-Object System.Drawing.Size(908, 22)
$lbSrcStatus.ForeColor = $cDim
$lbSrcStatus.Text = '未启动'
$pSrc.Controls.Add($lbSrcStatus)

$txtSrcLog = New-Object System.Windows.Forms.TextBox
$txtSrcLog.Location = New-Object System.Drawing.Point(16, 480)
$txtSrcLog.Size = New-Object System.Drawing.Size(908, 204)
$txtSrcLog.Multiline = $true; $txtSrcLog.ReadOnly = $true; $txtSrcLog.ScrollBars = 'Vertical'
$txtSrcLog.BackColor = [System.Drawing.Color]::White
$pSrc.Controls.Add($txtSrcLog)

# ---------------- 面板 3：新机 ----------------
$pDst = New-Object System.Windows.Forms.Panel
$pDst.Dock = 'Fill'; $pDst.BackColor = $form.BackColor; $pDst.Visible = $false
$form.Controls.Add($pDst)

$pDst.Controls.Add((New-Object System.Windows.Forms.Label -Property @{
    Text = '旧机 IP'; Location = New-Object System.Drawing.Point(16, 16); Size = New-Object System.Drawing.Size(58, 24) }))
$txtIP = New-Object System.Windows.Forms.TextBox
$txtIP.Location = New-Object System.Drawing.Point(76, 13); $txtIP.Size = New-Object System.Drawing.Size(128, 24)
$txtIP.Text = '192.168.1.100'
$pDst.Controls.Add($txtIP)

$pDst.Controls.Add((New-Object System.Windows.Forms.Label -Property @{
    Text = '端口'; Location = New-Object System.Drawing.Point(212, 16); Size = New-Object System.Drawing.Size(36, 24) }))
$txtPort = New-Object System.Windows.Forms.TextBox
$txtPort.Location = New-Object System.Drawing.Point(250, 13); $txtPort.Size = New-Object System.Drawing.Size(58, 24)
$txtPort.Text = "$($script:DefPort)"
$pDst.Controls.Add($txtPort)

$pDst.Controls.Add((New-Object System.Windows.Forms.Label -Property @{
    Text = '配对码'; Location = New-Object System.Drawing.Point(316, 16); Size = New-Object System.Drawing.Size(54, 24) }))
$txtCode = New-Object System.Windows.Forms.TextBox
$txtCode.Location = New-Object System.Drawing.Point(372, 13); $txtCode.Size = New-Object System.Drawing.Size(84, 24)
$pDst.Controls.Add($txtCode)

$btnConn = New-Object System.Windows.Forms.Button
$btnConn.Text = '连接'; $btnConn.Location = New-Object System.Drawing.Point(466, 12)
$btnConn.Size = New-Object System.Drawing.Size(84, 27)
$pDst.Controls.Add($btnConn)

$lbDstInfo = New-Object System.Windows.Forms.Label
$lbDstInfo.Location = New-Object System.Drawing.Point(558, 15)
$lbDstInfo.Size = New-Object System.Drawing.Size(366, 40)
$lbDstInfo.ForeColor = $cDim
$lbDstInfo.Text = '（配对码显示在旧机窗口顶部）'
$pDst.Controls.Add($lbDstInfo)

# 并发数（和旧机面板同一个含义）。仍然放在右侧，和左边新加的
# 「全选 / 全不选」同一行——两者 x 不重叠（16..176 与 558 起）。
$pDst.Controls.Add((New-Object System.Windows.Forms.Label -Property @{
    Text = '并发数'; Location = New-Object System.Drawing.Point(558, 60); Size = New-Object System.Drawing.Size(56, 22) }))
$cmbDstConc = New-Object System.Windows.Forms.ComboBox
$cmbDstConc.DropDownStyle = 'DropDownList'
$cmbDstConc.Location = New-Object System.Drawing.Point(616, 57); $cmbDstConc.Size = New-Object System.Drawing.Size(110, 24)
[void]$cmbDstConc.Items.AddRange(@('自动', '4', '8', '16', '32'))
$cmbDstConc.SelectedIndex = 0
$pDst.Controls.Add($cmbDstConc)
$pDst.Controls.Add((New-Object System.Windows.Forms.Label -Property @{
    Text = '（同时下载几个文件）'
    Location = New-Object System.Drawing.Point(734, 60); Size = New-Object System.Drawing.Size(190, 22)
    ForeColor = $cDim }))

# 全选 / 全不选：和旧机面板同一个位置、同一个写法——分类列表正上方、与列表
# 左边缘对齐（16,60），一眼就看得出它管的是下面这个列表。默认不勾，只是个开关。
# 以前新机这边**根本没有**这个勾选框，几十项内容只能一项一项点，用户明确要求
# 两个面板保持一致。
$chkAllDst = New-Object System.Windows.Forms.CheckBox
$chkAllDst.Text = '全选 / 全不选'
$chkAllDst.Location = New-Object System.Drawing.Point(16, 60)
$chkAllDst.Size = New-Object System.Drawing.Size(160, 22)
$chkAllDst.Checked = $false
$pDst.Controls.Add($chkAllDst)

$lvDst = New-Object System.Windows.Forms.ListView
$lvDst.Location = New-Object System.Drawing.Point(16, 86)
$lvDst.Size = New-Object System.Drawing.Size(908, 288)
$lvDst.View = 'Details'; $lvDst.CheckBoxes = $true; $lvDst.FullRowSelect = $true
$lvDst.HeaderStyle = 'Nonclickable'; $lvDst.ShowGroups = $true
[void]$lvDst.Columns.Add('内容', 720)
[void]$lvDst.Columns.Add('大小', 150)
$pDst.Controls.Add($lvDst)

$grpDest     = New-Object System.Windows.Forms.GroupBox
$grpDest.Text = '自选文件夹与开发配置还原到哪里'
$grpDest.Location = New-Object System.Drawing.Point(16, 380)
$grpDest.Size = New-Object System.Drawing.Size(586, 106)
$pDst.Controls.Add($grpDest)

$rb1 = New-Object System.Windows.Forms.RadioButton
$rb1.Text = '还原到旧机上的原路径'; $rb1.Location = New-Object System.Drawing.Point(12, 22)
$rb1.Size = New-Object System.Drawing.Size(300, 22); $rb1.Checked = $true
$rb2 = New-Object System.Windows.Forms.RadioButton
$rb2.Text = '盘符映射  旧→新：'; $rb2.Location = New-Object System.Drawing.Point(12, 50)
$rb2.Size = New-Object System.Drawing.Size(150, 22)
$txtMap = New-Object System.Windows.Forms.TextBox
$txtMap.Location = New-Object System.Drawing.Point(164, 48); $txtMap.Size = New-Object System.Drawing.Size(56, 24)
$txtMap.Text = 'D=E'
$rb3 = New-Object System.Windows.Forms.RadioButton
$rb3.Text = '全部放到一个目录：'; $rb3.Location = New-Object System.Drawing.Point(236, 50)
$rb3.Size = New-Object System.Drawing.Size(146, 22)
$txtRoot = New-Object System.Windows.Forms.TextBox
$txtRoot.Location = New-Object System.Drawing.Point(384, 48); $txtRoot.Size = New-Object System.Drawing.Size(130, 24)
$btnRoot = New-Object System.Windows.Forms.Button
$btnRoot.Text = '…'; $btnRoot.Location = New-Object System.Drawing.Point(520, 47); $btnRoot.Size = New-Object System.Drawing.Size(30, 25)
$lbDestHint = New-Object System.Windows.Forms.Label
$lbDestHint.Text = '（用户文件始终还原到当前用户目录，这一项只影响自选文件夹和开发配置；找不到对应盘时会提示。）'
$lbDestHint.Location = New-Object System.Drawing.Point(12, 78); $lbDestHint.Size = New-Object System.Drawing.Size(566, 20)
$lbDestHint.ForeColor = $cDim
foreach ($c in @($rb1, $rb2, $txtMap, $rb3, $txtRoot, $btnRoot, $lbDestHint)) { $grpDest.Controls.Add($c) }

$chkApps = New-Object System.Windows.Forms.CheckBox
$chkApps.Text = '迁移完成后用 winget 自动重装软件（很慢）'
$chkApps.Location = New-Object System.Drawing.Point(618, 394); $chkApps.Size = New-Object System.Drawing.Size(310, 24)
$pDst.Controls.Add($chkApps)
$chkFix = New-Object System.Windows.Forms.CheckBox
$chkFix.Text = '修正配置里的旧用户名路径'
$chkFix.Location = New-Object System.Drawing.Point(618, 420); $chkFix.Size = New-Object System.Drawing.Size(310, 24)
$chkFix.Checked = $true
$pDst.Controls.Add($chkFix)
$chkNoOv = New-Object System.Windows.Forms.CheckBox
$chkNoOv.Text = '不覆盖新机上已有的同名文件'
$chkNoOv.Location = New-Object System.Drawing.Point(618, 446); $chkNoOv.Size = New-Object System.Drawing.Size(310, 24)
$pDst.Controls.Add($chkNoOv)

$btnGo = New-Object System.Windows.Forms.Button
$btnGo.Text = '开始迁移'; $btnGo.Location = New-Object System.Drawing.Point(16, 496)
$btnGo.Size = New-Object System.Drawing.Size(118, 34); $btnGo.Enabled = $false
$pDst.Controls.Add($btnGo)
$btnCancel = New-Object System.Windows.Forms.Button
$btnCancel.Text = '取消'; $btnCancel.Location = New-Object System.Drawing.Point(142, 496)
$btnCancel.Size = New-Object System.Drawing.Size(76, 34); $btnCancel.Enabled = $false
$pDst.Controls.Add($btnCancel)

$prg = New-Object System.Windows.Forms.ProgressBar
$prg.Location = New-Object System.Drawing.Point(228, 500); $prg.Size = New-Object System.Drawing.Size(696, 26)
$prg.Minimum = 0; $prg.Maximum = 1000
$pDst.Controls.Add($prg)

$txtDstLog = New-Object System.Windows.Forms.TextBox
$txtDstLog.Location = New-Object System.Drawing.Point(16, 538)
$txtDstLog.Size = New-Object System.Drawing.Size(908, 146)
$txtDstLog.Multiline = $true; $txtDstLog.ReadOnly = $true; $txtDstLog.ScrollBars = 'Vertical'
$txtDstLog.BackColor = [System.Drawing.Color]::White
$pDst.Controls.Add($txtDstLog)

# ==================================================================
#  日志
# ==================================================================
# 把各工作线程的计数器求和。
#
# 这里**不能**遍历 Counters 的键集合。它是 [hashtable]::Synchronized，加锁只
# 保证单次读/写原子，遍历期间别的线程插入一个新键仍然会让枚举器失效，
# 抛「集合已修改，可能无法执行枚举」。这个函数是界面定时器每 500 毫秒
# 调的，异常从 WinForms 的 Tick 处理器里冒出来没人接，进程当场退出——
# 表现就是「程序闪退、没有任何提示」。文件越多、传得越久，撞上的概率越高。
#
# 所以键在起线程之前就一次性建好（每线程一对固定键），这里按编号读。
# 不遍历、不加锁，怎么并发都不会抛。
function Get-CounterSums([int]$conc) {
    $sumB = [long]0; $sumD = [long]0; $sumF = [long]0; $sumS = [long]0; $sumN = [int]0; $sumNB = [long]0
    $c = $script:State.Counters
    for ($i = 1; $i -le $conc; $i++) {
        # 下载线程：b=字节 d=完成 f=失败
        if ($c.ContainsKey("b$i")) { $sumB += [long]$c["b$i"] }
        if ($c.ContainsKey("d$i")) { $sumD += [long]$c["d$i"] }
        if ($c.ContainsKey("f$i")) { $sumF += [long]$c["f$i"] }
        # 服务线程：s=已服务文件数 sb=已发送字节数
        if ($c.ContainsKey("s$i"))  { $sumN  += [int]$c["s$i"] }
        if ($c.ContainsKey("sb$i")) { $sumNB += [long]$c["sb$i"] }
    }
    return @{ Bytes = $sumB; Done = $sumD; Failed = $sumF; Served = $sumN; ServedBytes = $sumNB }
}

function Log-Src([string]$m) {
    $txtSrcLog.AppendText(("[{0}] {1}{2}" -f (Get-Date -Format 'HH:mm:ss'), $m, [Environment]::NewLine))
}
function Log-Dst([string]$m) {
    $txtDstLog.AppendText(("[{0}] {1}{2}" -f (Get-Date -Format 'HH:mm:ss'), $m, [Environment]::NewLine))
}
function Note([string]$m) { [void][System.Windows.Forms.MessageBox]::Show($m, $script:AppName) }

# 传输结束时的提示。以前无论传没传都弹「迁移完成」——一个字节没过去
# 也是这句话，用户以为搬完了。现在按实际结果说话。
function Note-MigrationResult($st) {
    if ($st.Done -eq 0 -and $st.Failed -eq 0) {
        if ($st.Skipped -gt 0) {
            Note ("一个文件都没传：{0} 个文件在新机上找不到对应位置。`n`n下面的「落点」选对了吗？`n· 旧机 D 盘的文件，新机也叫 D → 选「还原到旧机上的原路径」`n· 旧机 D 盘在新机叫 E → 选「盘符映射」填 D=E`n· 新机根本没有这个盘 → 选「全部放到一个目录」并指定一个文件夹" -f $st.Skipped)
        } else {
            Note '没有可传输的文件。请检查旧机上勾选的内容。'
        }
        return
    }
    if ($st.Failed -gt 0) {
        Note ("迁移结束，但有 {0} 个文件失败。`n`n窗口下面的日志里列出了原因，失败的文件重新点「开始迁移」会接着传。" -f $st.Failed)
        return
    }
    Note '迁移完成，详情见窗口下方日志。'
}

# ==================================================================
#  树形控件
#
#  节点 Tag 结构：
#    Group    @{ Kind='Group';    Key='用户文件' }
#    Item     @{ Kind='Item';     Cat=@{...}; Base='显示名' }
#    DiskRoot @{ Kind='DiskRoot'; Src='D:\'; Rel='extra\D_root'; SkipNames=@(...); Base='磁盘 D' }
#    Folder   @{ Kind='Folder';   Path='D:\x'; Base='x' }
#    Dummy    @{ Kind='Dummy' }   占位，用来显示展开箭头
# ==================================================================
function New-DummyNode {
    $n = New-Object System.Windows.Forms.TreeNode('正在读取…')
    $n.Tag = @{ Kind = 'Dummy' }
    return $n
}

function New-FolderNode {
    param([string]$Path, [string]$Text)
    $n = New-Object System.Windows.Forms.TreeNode($Text)
    $n.Tag = @{ Kind = 'Folder'; Path = $Path; Base = $Text }
    # 这里**故意不去探测**有没有子目录。
    # 探测的话，每建一个节点就要访问一次磁盘；展开一个含 N 个子目录的
    # 文件夹就是 N 次磁盘访问，大目录会卡死。统一挂个占位符，真展开时
    # 发现是空的再显示「（这个文件夹里没有子文件夹）」，代价小得多。
    [void]$n.Nodes.Add((New-DummyNode))
    return $n
}

function Get-ChildNodes($node) {
    $kids = New-Object 'System.Collections.Generic.List[object]'
    foreach ($c in $node.Nodes) {
        if ($c.Tag['Kind'] -eq 'Dummy') { continue }
        $kids.Add($c)
    }
    return , $kids
}

# 递归把勾选状态应用到所有子孙
function Set-NodeTreeChecked($node, [bool]$state) {
    foreach ($c in $node.Nodes) {
        if ($c.Tag['Kind'] -eq 'Dummy') { continue }
        if ($c.Checked -ne $state) { $c.Checked = $state }
        Set-NodeTreeChecked $c $state
    }
}

# 计算一个节点自己的勾选状态（只看直接子节点），并刷新分类文本
function Update-NodeState($node) {
    $kids = Get-ChildNodes $node
    $tot = $kids.Count
    $on  = 0
    foreach ($c in $kids) { if ($c.Checked) { $on++ } }

    # 赋值给 $node.Checked 会触发 AfterCheck，而 AfterCheck 的职责是把新状态
    # 「连带子孙」铺下去。这个方法只是照着子节点算父节点该显示成什么，绝不该
    # 反过来去动子节点：一旦父节点没被全选（比如用户只勾了 5 项里的 2 项），
    # 这里就会把它置成 $false，AfterCheck 立刻跟着把 5 项子节点全部取消——
    # 用户勾好的选择凭空消失。定时器在大小统计完成时会调这个方法，所以表现
    # 就是「勾完文件夹，过一会儿勾选自己没了」。
    # Refresh-Ancestors 那条路径本来就有 TreeGuard 挡着（见 AfterCheck），
    # 唯独定时器这条没有，所以这里自己兜住，并且要保存/恢复而不是硬置 $false，
    # 免得把外层已经置上的 TreeGuard 拆掉。
    $guard = $script:TreeGuard
    $script:TreeGuard = $true
    try {
        if ($node.Tag['Kind'] -eq 'Group') {
            $key = $node.Tag['Key']
            $node.Text = "$key          （已选 $on / $tot）"
            if ($tot -eq 0) { $node.Checked = $false } else { $node.Checked = ($on -eq $tot) }
        } elseif ($tot -gt 0) {
            $node.Checked = ($on -eq $tot)
        }
    } finally {
        $script:TreeGuard = $guard
    }
}

# 由下往上把所有祖先的勾选状态重算一遍
function Refresh-Ancestors($node) {
    $p = $node.Parent
    while ($p) {
        Update-NodeState $p
        $p = $p.Parent
    }
}

# 展开时按需读取子文件夹
function Expand-Node {
    param($node)
    if ($node.Nodes.Count -eq 0) { return }
    if ($node.Nodes[0].Tag['Kind'] -ne 'Dummy') { return }

    $kind = $node.Tag['Kind']
    $path = ''
    $skip = @()
    if ($kind -eq 'Item') {
        $path = $node.Tag['Cat']['Src']
    } elseif ($kind -eq 'DiskRoot') {
        $path = $node.Tag['Src']
        if ($node.Tag['SkipNames']) { $skip = $node.Tag['SkipNames'] }
    } elseif ($kind -eq 'Folder') {
        $path = $node.Tag['Path']
    } else {
        return
    }

    $wasChecked = $node.Checked
    # 展开前先确认路径在不在，能给个明确的提示而不是一个空节点
    if (-not (Test-Path -LiteralPath $path)) {
        $node.Nodes.Clear()
        $miss = New-Object System.Windows.Forms.TreeNode("（找不到：$path）")
        $miss.Tag = @{ Kind = 'Dummy' }
        $miss.ForeColor = [System.Drawing.Color]::Red
        [void]$node.Nodes.Add($miss)
        Log-Src "找不到路径：$path"
        return
    }

    $node.Nodes.Clear()
    $guard = $script:TreeGuard
    $script:TreeGuard = $true
    try {
        foreach ($d in (Get-VisibleSubDirs -Path $path -Skip $skip)) {
            $child = New-FolderNode $d.FullName $d.Name
            [void]$node.Nodes.Add($child)
            if ($wasChecked) { $child.Checked = $true }
        }
    } finally {
        $script:TreeGuard = $guard
    }

    if ($node.Nodes.Count -eq 0) {
        $msg = '（这个文件夹里没有子文件夹）'
        if ($script:LastDirError) { $msg = '（读取失败：' + $script:LastDirError + '）' }
        $empty = New-Object System.Windows.Forms.TreeNode($msg)
        $empty.Tag = @{ Kind = 'Dummy' }
        $empty.ForeColor = $cDim
        [void]$node.Nodes.Add($empty)
        if ($script:LastDirError) { Log-Src "读取失败 $path ：$($script:LastDirError)" }
    }
}

# 收集要迁移的节点。
#   · 勾着、且子节点也全勾着（或还没展开）→ 整个收下，只发一条记录
#   · 勾着、但有子节点被取消勾选 → 下钻，只收集被勾的那几个
#   · 自己没勾 → 不收集自己，但继续往下找有没有勾着的子孙
function Collect-CheckedNodes {
    $out   = New-Object 'System.Collections.Generic.List[object]'
    $stack = New-Object 'System.Collections.Generic.Stack[object]'
    foreach ($g in $treeSrc.Nodes) {
        foreach ($c in $g.Nodes) { $stack.Push($c) }
    }
    while ($stack.Count -gt 0) {
        $n = $stack.Pop()
        if ($null -eq $n.Tag) { continue }
        if ($n.Tag['Kind'] -eq 'Dummy') { continue }

        $kids = Get-ChildNodes $n

        if ($n.Checked) {
            $allOn = $true
            foreach ($k in $kids) { if (-not $k.Checked) { $allOn = $false; break } }
            if ($kids.Count -eq 0 -or $allOn) { $out.Add($n); continue }
        }
        foreach ($k in $kids) { $stack.Push($k) }
    }
    return , $out
}

# 树节点 → 后台用的「源路径 / 包内路径」
function Node-ToPrepItem($node) {
    $k = $node.Tag['Kind']
    if ($k -eq 'Item') {
        $cat = $node.Tag['Cat']
        return @{ Type = $cat['Type']; Src = $cat['Src']; Rel = $cat['Rel']; SysKey = $cat['SysKey'] }
    }
    if ($k -eq 'DiskRoot') {
        return @{ Type = 'Dir'; Src = $node.Tag['Src']; Rel = $node.Tag['Rel']; SysKey = '' }
    }
    if ($k -eq 'Folder') {
        $p = $node.Tag['Path']
        return @{ Type = 'Dir'; Src = $p; Rel = "extra\$(Safe-Name $p)"; SysKey = '' }
    }
    return $null
}

# 树节点 → 给新机看的清单条目
function Node-ToInvItem($node) {
    $k = $node.Tag['Kind']
    if ($k -eq 'Item') {
        $cat = $node.Tag['Cat']
        return @{ id = $cat['Id']; group = '已选内容'; label = $cat['Label']
                  rel = $cat['Rel']; src = $cat['Src']; size = 0 }
    }
    if ($k -eq 'DiskRoot') {
        return @{ id = "disk.$($node.Tag['Rel'])"; group = '已选内容'
                  label = "$($node.Tag['Base']) 整个盘"
                  rel = $node.Tag['Rel']; src = $node.Tag['Src']; size = 0 }
    }
    if ($k -eq 'Folder') {
        $p = $node.Tag['Path']
        return @{ id = "dyn.$(Safe-Name $p)"; group = '已选内容'; label = $p
                  rel = "extra\$(Safe-Name $p)"; src = $p; size = 0 }
    }
    return $null
}

# ==================================================================
#  填树 / 重算大小
# ==================================================================
function Fill-TreeSource {
    $script:Cats = Get-Catalog
    $treeSrc.BeginUpdate()
    $treeSrc.Nodes.Clear()
    $script:NodeById = @{}

    $guard = $script:TreeGuard
    $script:TreeGuard = $true
    try {
        foreach ($grp in $script:Cats) {
            $gNode = New-Object System.Windows.Forms.TreeNode("$($grp.Group)          （已选 0 / 0）")
            $gNode.Tag = @{ Kind = 'Group'; Key = $grp.Group }
            $gNode.NodeFont = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold)

            foreach ($cat in $grp.Items) {
                $iNode = New-Object System.Windows.Forms.TreeNode([string]$cat['Label'])
                if ($cat['Type'] -eq 'DiskRoot') {
                    $iNode.Tag = @{ Kind = 'DiskRoot'; Src = $cat['Src']; Rel = $cat['Rel']
                                    SkipNames = $cat['SkipNames']; Base = [string]$cat['Label'] }
                    [void]$iNode.Nodes.Add((New-DummyNode))          # 一定有子内容，直接给箭头
                } else {
                    $iNode.Tag = @{ Kind = 'Item'; Cat = $cat; Base = [string]$cat['Label'] }
                    if ($cat['Type'] -eq 'Dir' -and (Test-HasSubDir $cat['Src'])) {
                        [void]$iNode.Nodes.Add((New-DummyNode))
                    }
                    $script:NodeById[$cat['Id']] = $iNode
                }
                [void]$gNode.Nodes.Add($iNode)
            }
            [void]$treeSrc.Nodes.Add($gNode)
        }
        # 默认全不勾。以前是「除了整盘之外全都勾上」，用户一打开就发现自己要的
        # 和不想要的都被选上了，得一个个去取消。现在一律留空，由用户自己点。
        foreach ($g in $treeSrc.Nodes) {
            foreach ($c in $g.Nodes) { $c.Checked = $false }
        }
    } finally {
        $script:TreeGuard = $guard
    }
    foreach ($g in $treeSrc.Nodes) { Update-NodeState $g }
    $treeSrc.EndUpdate()

    # 全部保持折叠。以前这里会把分类和每块盘的第一层都展开，
    # 一打开就是满满一屏，反而看不清有多少分类、各选了多少。
    # 交给用户自己点箭头展开。
    Start-SizeScan
}

function Start-SizeScan {
    if (-not $script:Cats) { return }
    $sub = New-Object 'System.Collections.Generic.List[object]'
    foreach ($grp in $script:Cats) {
        foreach ($c in $grp.Items) {
            if ($c['Type'] -eq 'Sys')      { continue }
            if ($c['Type'] -eq 'DiskRoot') { continue }   # 整盘大小没意义，还特别慢
            $sub.Add(@{ Id = $c['Id']; Src = $c['Src']; Type = $c['Type'] })
        }
    }
    $script:State.ItemSizes.Clear()
    $script:SizeFlag.Done = $false
    $script:SizesFilled = $false
    $ps = [powershell]::Create()
    [void]$ps.AddScript($SizeCode)
    [void]$ps.AddArgument($sub)
    [void]$ps.AddArgument($script:State.ItemSizes)
    [void]$ps.AddArgument($script:SizeFlag)
    $script:SizePs = $ps
    [void]$ps.BeginInvoke()
}

# ==================================================================
#  旧机：启动 / 停止服务
# ==================================================================
function Start-SourceServer {
    if (-not $treeSrc.Nodes.Count) { Note '还没有加载内容。'; return }

    $nodes = Collect-CheckedNodes
    if ($nodes.Count -eq 0) { Note '至少勾选一项。'; return }

    $st = $script:State
    $st.Stop = $false; $st.PrepDone = $false; $st.Fatal = $null
    $st.FileCount = 0; $st.TotalBytes = 0; $st.FileLines = $null; $st.Map = $null
    $st.Code = (Get-Random -Minimum 100000 -Maximum 999999).ToString()

    Log-Src ("已勾选 {0} 项，正在准备…" -f $nodes.Count)
    Remove-Item -LiteralPath $script:StageDir -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $script:StageDir | Out-Null

    $prepItems = New-Object 'System.Collections.Generic.List[object]'
    $invItems  = New-Object 'System.Collections.Generic.List[object]'
    foreach ($n in $nodes) {
        $p = Node-ToPrepItem $n
        if (-not $p) { continue }
        if ($p.Type -eq 'Sys') {
            $out = Join-Path $script:StageDir "sys\$($p.SysKey)"
            Log-Src "导出：$($n.Text)"
            try { Export-SysItem -Key $p.SysKey -OutDir $out }
            catch { Log-Src "  失败：$($_.Exception.Message)" }
            if (Test-Path -LiteralPath $out) {
                $prepItems.Add(@{ Type = 'Dir'; Src = $out; Rel = "sys\$($p.SysKey)" })
            }
        } else {
            $prepItems.Add(@{ Type = $p.Type; Src = $p.Src; Rel = $p.Rel })
        }
        $iv = Node-ToInvItem $n
        if ($iv) {
            $sz = [long]0
            if ($n.Tag['Kind'] -eq 'Item') {
                $cid = $n.Tag['Cat']['Id']
                if ($st.ItemSizes.ContainsKey($cid)) { $sz = [long]$st.ItemSizes[$cid] }
            }
            $iv.size = $sz
            $invItems.Add($iv)
        }
    }
    $st.Items = $invItems
    if ($prepItems.Count -eq 0) { Note '没有可迁移的内容。'; return }

    # 后台整理文件清单
    $ps = [powershell]::Create()
    [void]$ps.AddScript($PrepCode)
    [void]$ps.AddArgument($st)
    [void]$ps.AddArgument($prepItems)
    $script:PrepPs = $ps
    $script:PrepHandle = $ps.BeginInvoke()
    Log-Src '正在统计文件清单（目录很大时要等一会儿）…'
    $btnStart.Enabled = $false

    # 放行防火墙 + 登记端口（退出时按这个端口删规则）
    $port = $script:DefPort
    $script:ActivePort = $port
    Register-Instance $port
    try { & netsh http delete urlacl url="http://+:$port/" 2>$null | Out-Null } catch { }
    try { & netsh http add urlacl url="http://+:$port/" user="s-1-1-0" 2>$null | Out-Null } catch { }
    try {
        & netsh advfirewall firewall delete rule name="PCMigrate-$port" 2>$null | Out-Null
        & netsh advfirewall firewall add rule name="PCMigrate-$port" dir=in action=allow protocol=TCP localport=$port 2>$null | Out-Null
    } catch { }

    # 监听器在主脚本里建，这样端口被占用之类的错误能同步报出来，
    # 不用再靠 $State.Fatal 异步回传。工作线程只跑 GetContext 循环。
    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add("http://+:$port/")
    try {
        $listener.Start()
    } catch {
        Log-Src "服务启动失败：$($_.Exception.Message)"
        Note "服务启动失败：`n$($_.Exception.Message)`n`n端口 $port 可能已被别的程序占用。"
        $btnStart.Enabled = $true
        return
    }
    $st.Listener  = $listener
    $st.Listening = $true

    $conc = Get-Concurrency $cmbSrvConc
    $script:Concurrency = $conc

    # 计数器的键必须在起线程之前一次性建好，之后工作线程只改写不新增。
    # 界面定时器按编号读这些键求和（不枚举），枚举会在并发插入时抛异常
    # 把进程带崩——见 Get-CounterSums 的注释。
    $st.Counters = [hashtable]::Synchronized(@{})
    for ($i = 1; $i -le $conc; $i++) { $st.Counters["s$i"] = 0; $st.Counters["sb$i"] = [long]0 }

    # 这个脚本里没有 C# 编译器可用，让 HttpListener 至少能同时接住这些连接
    try { [System.Threading.ThreadPool]::SetMinThreads(64, 64) } catch { }
    # 服务端每个请求耗时短，连接上限给足，客户端才敢复用连接
    try { [System.Net.ServicePointManager]::DefaultConnectionLimit = [Math]::Max(16, $conc * 2) } catch { }

    $script:SrvWorkers = @()
    for ($w = 1; $w -le $conc; $w++) {
        $wps = [powershell]::Create()
        [void]$wps.AddScript($ServerCode)
        [void]$wps.AddArgument($st)
        [void]$wps.AddArgument($listener)
        [void]$wps.AddArgument($w)
        try { $h = $wps.BeginInvoke() } catch { continue }
        $script:SrvWorkers += @{ Ps = $wps; Handle = $h }
    }
    Start-Sleep -Milliseconds 300

    if ($script:SrvWorkers.Count -eq 0) {
        Log-Src '服务未能启动：没有工作线程跑起来。'
        try { $listener.Stop() } catch { }
        $st.Listening = $false; $st.Listener = $null
        $btnStart.Enabled = $true
        return
    }
    if (-not $st.Listening) { Log-Src '服务未能监听。'; return }

    $ips = Get-LocalIPs
    $ipTxt = if ($ips.Count) { $ips -join '  或  ' } else { '（没检测到局域网 IP）' }
    $lbSrcInfo.Text = "本机 IP：$ipTxt      端口：$port      配对码：$($st.Code)"
    $lbSrcInfo.ForeColor = $cAcc
    $lbSrcInfo.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 12, [System.Drawing.FontStyle]::Bold)
    Log-Src "服务已启动，端口 $port，配对码 $($st.Code)，并发 $conc"
    Log-Src "在新机上输入 IP（$ipTxt）和配对码，然后点连接"
    $btnStopS.Enabled = $true
}

function Stop-SourceServer {
    $st = $script:State
    $st.Stop = $true
    if ($st.Listener) { try { $st.Listener.Close() } catch { } }
    Start-Sleep -Milliseconds 400
    foreach ($wk in @($script:SrvWorkers)) {
        if (-not $wk) { continue }
        try { if ($wk.Handle) { $wk.Ps.EndInvoke($wk.Handle) | Out-Null } } catch { }
        try { $wk.Ps.Dispose() } catch { }
    }
    $script:SrvWorkers = @()
    if ($script:PrepPs) {
        try { $script:PrepPs.EndInvoke($script:PrepHandle) | Out-Null } catch { }
        try { $script:PrepPs.Dispose() } catch { }
        $script:PrepPs = $null; $script:PrepHandle = $null
    }
    $st.Listener = $null; $st.Listening = $false
    $btnStart.Enabled = $true; $btnStopS.Enabled = $false
    $lbSrcInfo.Text = '已停止。'
    $lbSrcInfo.ForeColor = [System.Drawing.Color]::Black
    $lbSrcInfo.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10)
    Log-Src '服务已停止'
}

# ==================================================================
#  新机：连接 / 迁移
# ==================================================================
function Http-Json([string]$url) {
    $rq = [System.Net.HttpWebRequest]::Create($url)
    $rq.Timeout = 15000; $rq.KeepAlive = $false
    $rs = $rq.GetResponse()
    $sr = New-Object System.IO.StreamReader($rs.GetResponseStream(), [System.Text.Encoding]::UTF8)
    $txt = $sr.ReadToEnd()
    $sr.Dispose(); $rs.Dispose()
    return ($txt | ConvertFrom-Json)
}

function Fill-TargetList($inv) {
    $lvDst.BeginUpdate(); $lvDst.Items.Clear(); $lvDst.Groups.Clear()
    # 重新连接旧机就是一份全新的清单，全选框跟着回到不勾的状态，
    # 否则它会停在上一份清单的「已全选」上，和列表里实际全不勾对不上。
    $chkAllDst.Checked = $false
    $groups = @{}
    foreach ($it in $inv.items) {
        $g = [string]$it.group
        if (-not $groups.ContainsKey($g)) {
            $lg = New-Object System.Windows.Forms.ListViewGroup -ArgumentList $g, $g
            $lvDst.Groups.Add($lg) | Out-Null
            $groups[$g] = $lg
        }
        $li = New-Object System.Windows.Forms.ListViewItem([string]$it.label)
        $li.SubItems.Add('…') | Out-Null
        $li.Group = $groups[$g]
        # Tag 里放 id 和 rel 两个字符串：大小回填按 id 匹配，目标映射按 rel 匹配。
        # 以前只存了 id，而 Build-DestMap 却把它当 rel 去查 destMap，于是
        # 「其他磁盘 / 自定义文件夹」勾了也匹配不到落点，文件被静默丢掉，
        # 界面上还显示「迁移完成」。
        # 注意：$it 是 ConvertFrom-Json 出来的对象，只能用 .rel 取，
        # 不能用 $it['rel']（那种写法对 PSCustomObject 会返回空）。
        $li.Tag = @{ Id = [string]$it.id; Rel = [string]$it.rel }
        # 默认全不勾（原来是全勾）。新机一打开就是「什么都不要」，勾什么传什么，
        # 不会在用户没看清单之前就往新机上写东西，也不会去一个个取消。
        # 要全搬就点上方的「全选 / 全不选」。
        $li.Checked = $false
        $lvDst.Items.Add($li) | Out-Null
    }
    $lvDst.EndUpdate()
}

# 把后台线程查回来的大小回填到列表。这里只读内存里的表，不发网络请求——
# 以前是界面定时器每 500 毫秒同步发一次 HTTP，旧机忙的时候界面就卡住。
function Refresh-TargetSizes {
    $table = $script:SizeTable
    if ($script:SizeFetchFlag['Ready']) { $script:SizesReady = $true }
    if ($table.Count -eq 0) { return }
    foreach ($li in $lvDst.Items) {
        $id = [string]$li.Tag['Id']
        if ($table.ContainsKey($id)) {
            $v = [long]$table[$id]
            if ($v -gt 0) { $li.SubItems[1].Text = FS $v }
        }
    }
}

function Build-DestMap {
    $m = @{}
    foreach ($li in $lvDst.Items) {
        if (-not $li.Checked) { continue }
        $rel  = [string]$li.Tag['Rel']
        if ($rel -notlike 'extra\*') { continue }
        $meta = $script:InvMap[$rel]
        if (-not $meta) { continue }
        $alias = $rel.Substring(6)
        $base  = [string]$meta.src
        if ($rb2.Checked -and $txtMap.Text -match '^\s*([A-Za-z])\s*=\s*([A-Za-z])') {
            $ob = $Matches[1].ToUpper(); $nb = $Matches[2].ToUpper()
            if (($base.Substring(0,1)).ToUpper() -eq $ob) { $base = "$nb`:" + $base.Substring(2) }
        } elseif ($rb3.Checked -and $txtRoot.Text.Trim()) {
            $base = Join-Path $txtRoot.Text.Trim() $alias
        }
        $m[$rel] = @{ Base = $base }
    }
    return $m
}

function Resolve-Dest([string]$rel, $destMap, [string]$oldUser) {
    $p = "users\$oldUser\"
    if ($rel.StartsWith($p)) { return (Join-Path $script:Home $rel.Substring($p.Length)) }
    if ($rel -like 'sys\*')  { return (Join-Path $script:TempSys $rel) }
    $best = $null; $bestLen = -1
    foreach ($k in $destMap.Keys) {
        if ($rel -eq $k) { return $destMap[$k].Base }
        if ($rel.StartsWith($k + '\') -and $k.Length -gt $bestLen) { $best = $k; $bestLen = $k.Length }
    }
    if ($best) { return (Join-Path $destMap[$best].Base $rel.Substring($best.Length + 1)) }
    return $null
}

function Start-Transfer {
    $ip = $txtIP.Text.Trim()
    $port = 0
    if (-not [int]::TryParse($txtPort.Text.Trim(), [ref]$port)) { Note '端口号不对。'; return }
    $code = $txtCode.Text.Trim()
    $st = $script:State
    if (-not $script:InvMap) { Note '还没连接旧机。'; return }

    # 默认全不勾之后，「一项没勾就点开始迁移」变成很容易踩到的路径。以前默认
    # 全勾，点下去总有东西传；现在不检查的话，用户会看到进度条一动不动、
    # 日志也不吭声——像是程序卡住了。明确说一句。
    $picked = 0
    foreach ($li in $lvDst.Items) { if ($li.Checked) { $picked++ } }
    if ($picked -eq 0) {
        Note '还没有勾选要迁移的内容。勾上要搬的项，或者点上面的「全选 / 全不选」，再点开始迁移。'
        Log-Dst '已中止：一项都没有勾选。'
        return
    }

    $destMap = Build-DestMap
    $bad = @()
    foreach ($k in @($destMap.Keys)) {
        if (-not (Test-Drive $destMap[$k].Base)) {
            $bad += "$($script:InvMap[$k].src)  →  $($destMap[$k].Base)"
            $destMap.Remove($k)
        }
    }
    if ($bad.Count) {
        Note ("下面这些自选文件夹在新机上找不到落点：`n`n" + ($bad -join "`n") +
              "`n`n请在下方选「盘符映射」或「全部放到一个目录」，然后重新点开始迁移。")
        Log-Dst '已中止：自选文件夹的目标盘不存在。'
        return
    }

    $btnGo.Enabled = $false; $btnCancel.Enabled = $true
    $st.Stop = $false

    # 任务队列：有界阻塞队列，最多排 2 万条。
    # 用一个「无界」的普通队列，六百万个任务对象会一直堆在内存里；
    # 有界的队列一旦排满，生产线程就会在 Add 上等一等，等于自动做了背压，
    # 内存占用恒定。工作线程在队列为空时阻塞等待，不空转。
    $queue = New-Object 'System.Collections.Concurrent.BlockingCollection[object]' -ArgumentList 20000

    $conc = Get-Concurrency $cmbDstConc
    $script:Concurrency = $conc

    # 连接池上限。初始化时已经设过 DefaultConnectionLimit，但「连接」那一步
    # 早就把旧机的 ServicePoint 建出来了、上限已经被钉死成 2，所以这里必须
    # 再显式改一次那个 ServicePoint 上的值，否则 16 个下载线程只会分到 2 条
    # TCP——表现就是传一会儿彻底不动（每条连接都被一个大文件占住）。
    Set-HostConnectionLimit $ip $port ([Math]::Max(16, $conc * 2))
    try { [System.Net.ServicePointManager]::DefaultConnectionLimit = [Math]::Max(16, $conc * 2) } catch { }

    $st.Done = 0; $st.Bytes = 0; $st.Failed = 0; $st.Finished = $false; $st.Index = 0
    $st.Counters = [hashtable]::Synchronized(@{})
    # 每个下载线程的键先建好，工作线程只改写不新增，这样界面定时器可以按
    # 编号直接读，不用枚举——枚举在并发下会抛「集合已修改」把进程带崩。
    for ($i = 1; $i -le $conc; $i++) {
        $st.Counters["b$i"] = [long]0
        $st.Counters["d$i"] = [long]0
        $st.Counters["f$i"] = [long]0
        $st.Counters["n$i"] = [long]0
    }
    $st.Errors = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
    $st.Phase = 'wait'; $st.SourceFiles = [long]0; $st.SourceBytes = [long]0
    $st.EmptyRemote = $null; $st.EmptyLogged = $false
    $st.PlannedBytes = [long]0
    $st.PlannedCount = 0; $st.Skipped = 0; $st.FeedDone = $false; $st.FeedError = ''

    Remove-Item -LiteralPath $script:TempSys -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $script:TempSys | Out-Null

    # 先把工作线程起起来，它们会阻塞等待任务；这样一边读清单一边就在传了，
    # 不用等六百万条清单全部读完才开始。
    $script:DownQueue = $queue
    $script:DownWorkers = @()
    for ($w = 1; $w -le $conc; $w++) {
        $wps = [powershell]::Create()
        [void]$wps.AddScript($DownCode)
        [void]$wps.AddArgument($st)
        [void]$wps.AddArgument($queue)
        [void]$wps.AddArgument($port)
        [void]$wps.AddArgument($ip)
        [void]$wps.AddArgument($code)
        [void]$wps.AddArgument($w)
        [void]$wps.AddArgument([Math]::Max(16, $conc * 2))
        [void]$wps.AddArgument([bool]$chkNoOv.Checked)
        try { $h = $wps.BeginInvoke() } catch { continue }
        $script:DownWorkers += @{ Ps = $wps; Handle = $h }
    }
    Log-Dst ("开始迁移，并发 {0}" -f $conc)

    # 等清单 + 读清单 + 派活全部丢到这个线程里。
    # 以前这几步都跑在界面线程上：等旧机整理可能要几十分钟，读上百万行
    # 清单又是好几分钟，这期间窗口完全冻住——拖不动、点了也不激活。
    # 现在界面只从 $State 上读进度，全程可交互。
    $feed = [powershell]::Create()
    [void]$feed.AddScript($FeedCode)
    [void]$feed.AddArgument($st)
    [void]$feed.AddArgument($queue)
    [void]$feed.AddArgument($port)
    [void]$feed.AddArgument($ip)
    [void]$feed.AddArgument($code)
    [void]$feed.AddArgument($destMap)
    [void]$feed.AddArgument($script:OldUserCache)
    [void]$feed.AddArgument($script:Home)
    [void]$feed.AddArgument($script:TempSys)
    try {
        $fh = $feed.BeginInvoke()
        $script:FeedPs = $feed; $script:FeedHandle = $fh
    } catch {
        Log-Dst "出错：$($_.Exception.Message)"
        $st.FeedDone = $true; $st.FeedError = $_.Exception.Message
        try { $queue.CompleteAdding() } catch { }
    }
    Log-Dst '正在等待旧机整理文件清单…'
}

# ==================================================================
#  新机本机还原
# ==================================================================
function Apply-Local([string]$oldUser) {
    $root = $script:TempSys
    Log-Dst '--- 开始本机还原 ---'

    $wifi = Join-Path $root 'sys\wifi'
    if (Test-Path $wifi) {
        $ok = 0
        Get-ChildItem "$wifi\*.xml" -ErrorAction SilentlyContinue | ForEach-Object {
            & netsh wlan add profile "filename=$($_.FullName)" user=all 2>$null | Out-Null
            if ($LASTEXITCODE -eq 0) { $ok++ }
        }
        Log-Dst "Wi-Fi：已导入 $ok 个"
    }

    $envCsv = Join-Path $root 'sys\env\user-env.csv'
    if (Test-Path $envCsv) {
        $skip = @('TEMP','TMP','USERPROFILE','APPDATA','LOCALAPPDATA','HOMEPATH','HOMEDRIVE','USERNAME','USERDOMAIN')
        $n = 0
        Import-Csv $envCsv | ForEach-Object {
            if ($_.Name -and $skip -notcontains $_.Name) {
                try { [Environment]::SetEnvironmentVariable($_.Name, $_.Value, 'User'); $n++ } catch { }
            }
        }
        Log-Dst "环境变量：已还原 $n 项（重新登录后生效）"
    }

    $hosts = Join-Path $root 'sys\hosts\hosts'
    if (Test-Path $hosts) {
        $t = "$env:WINDIR\System32\drivers\etc\hosts"
        Copy-Item $t "$t.bak-$(Get-Date -Format yyyyMMddHHmm)" -Force -ErrorAction SilentlyContinue
        Copy-Item $hosts $t -Force -ErrorAction SilentlyContinue
        Log-Dst 'hosts：已还原（原文件已备份）'
    }

    $pc = Join-Path $root 'sys\printers'
    if (Test-Path $pc) {
        $pf = Join-Path $pc 'printer-ports.csv'
        if (Test-Path $pf) {
            Import-Csv $pf | Where-Object { $_.Protocol -eq 'TCP' -and $_.PrinterHostAddress } | ForEach-Object {
                try {
                    if (-not (Get-PrinterPort -Name $_.Name -ErrorAction SilentlyContinue)) {
                        Add-PrinterPort -Name $_.Name -PrinterHostAddress $_.PrinterHostAddress -ErrorAction Stop
                        Log-Dst "打印机端口：$($_.Name)"
                    }
                } catch { Log-Dst "端口失败 $($_.Name)：$($_.Exception.Message)" }
            }
        }
        $prf = Join-Path $pc 'printers.csv'
        if (Test-Path $prf) {
            Import-Csv $prf | ForEach-Object {
                try {
                    Add-Printer -Name $_.Name -DriverName $_.DriverName -PortName $_.PortName -ErrorAction Stop
                    Log-Dst "打印机：$($_.Name)"
                } catch { Log-Dst "打印机失败 $($_.Name)（多半要先装驱动）" }
            }
        }
    }

    $tk = Join-Path $root 'sys\tasks'
    if (Test-Path $tk) {
        $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $n = 0
        Get-ChildItem "$tk\*.xml" -ErrorAction SilentlyContinue | ForEach-Object {
            try {
                $xml = Get-Content $_.FullName -Raw
                $xml = $xml -replace 'S-1-5-21-\d+-\d+-\d+-\d+', $sid
                Register-ScheduledTask -Xml $xml -TaskName ([IO.Path]::GetFileNameWithoutExtension($_.Name)) `
                    -Force -ErrorAction Stop | Out-Null
                $n++
            } catch { Log-Dst "计划任务失败 $($_.Name)：$($_.Exception.Message)" }
        }
        Log-Dst "计划任务：已注册 $n 个"
    }

    $fo = Join-Path $root 'sys\fonts'
    if (Test-Path (Join-Path $fo 'user-fonts.csv')) {
        $ft = "$env:LOCALAPPDATA\Microsoft\Windows\Fonts"
        New-Item -ItemType Directory -Force -Path $ft | Out-Null
        Copy-Item "$fo\*.ttf","$fo\*.otf","$fo\*.ttc" $ft -Force -ErrorAction SilentlyContinue
        Log-Dst '字体：文件已复制（注销重登后生效）'
    }

    $nv = Join-Path $root 'sys\net'
    if (Test-Path $nv) {
        $md = Join-Path $nv 'mapped-drives.csv'
        if (Test-Path $md) {
            Import-Csv $md | ForEach-Object { Log-Dst "旧机映射盘：$($_.LocalPath) → $($_.RemotePath)（需手动重新映射）" }
        }
        $dn = Join-Path $nv 'dns-servers.csv'
        if (Test-Path $dn) {
            Import-Csv $dn | ForEach-Object { Log-Dst "旧机 DNS：$($_.InterfaceAlias) = $($_.ServerAddresses)" }
        }
    }

    $dr = Join-Path $root 'sys\drivers'
    if (Test-Path $dr) {
        try {
            & pnputil /add-driver "$dr\*.inf" /subdirs /install 2>$null |
                Out-File "$env:TEMP\pcmigrate-drivers.log"
            Log-Dst '驱动：已尝试导入（日志 %TEMP%\pcmigrate-drivers.log）'
        } catch { Log-Dst "驱动导入失败：$($_.Exception.Message)" }
    }

    if (Test-Path (Join-Path $root 'sys\license')) {
        Log-Dst "授权信息：已保存到 $root\sys\license\"
    }

    if ($chkFix.Checked -and $oldUser -and $oldUser -ne $script:User) {
        $roam = Join-Path $script:Home 'AppData\Roaming'
        if (Test-Path $roam) {
            $ext = @('.json','.js','.xml','.config','.ini','.txt','.cfg','.properties','.yml','.yaml','.toml','.env')
            $hits = 0
            Get-ChildItem -LiteralPath $roam -Recurse -File -ErrorAction SilentlyContinue |
                Where-Object { $_.Length -lt 1MB -and $ext -contains $_.Extension.ToLower() } | ForEach-Object {
                    try {
                        $raw = Get-Content -LiteralPath $_.FullName -Raw -ErrorAction Stop
                        if ($raw -match [regex]::Escape("Users\$oldUser")) {
                            Set-Content -LiteralPath $_.FullName -NoNewline -ErrorAction Stop `
                                -Value ($raw -replace [regex]::Escape("Users\$oldUser"), "Users\$($script:User)")
                            $hits++
                        }
                    } catch { }
                }
            Log-Dst "配置路径修正：改了 $hits 个文件"
        }
    }

    $apps = Join-Path $root 'sys\apps'
    $wj = Join-Path $apps 'winget.json'
    if (Test-Path $wj) {
        if ($chkApps.Checked -and (Get-Command winget -ErrorAction SilentlyContinue)) {
            Log-Dst '开始用 winget 批量重装软件（很慢，请耐心等）…'
            & winget import -i $wj --accept-package-agreements --accept-source-agreements 2>&1 |
                ForEach-Object { Log-Dst "  $_" }
            Log-Dst 'winget 批量安装结束'
        } else {
            Log-Dst '软件清单已保存，可稍后手动执行：'
            Log-Dst "  winget import -i `"$wj`""
        }
    }

    Log-Dst '--- 本机还原结束 ---'
    Log-Dst '还需手动处理：Windows/Office 重新登录激活；浏览器书签靠账号同步；商店应用需自行重装。'
}

# ==================================================================
#  定时器：刷新界面
# ==================================================================
$script:SizesReady = $false
# 实时速率的采样样本：每拍追加一条 @{T=时刻; B=累计字节}，只保留最近几秒。
# 两个面板各一套，互不干扰。用 ArrayList（引用类型），传给函数后能在里面就地裁剪。
$script:SrcRateSamples = New-Object System.Collections.ArrayList
$script:DstRateSamples = New-Object System.Collections.ArrayList
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 500
$timer.Add_Tick({
    $st = $script:State

    # 旧机：回填各项大小
    if ($script:SizeFlag.Done) {
        $st.SizeDone = $true
        if (-not $script:SizesFilled) {
            $script:SizesFilled = $true
            foreach ($k in @($script:NodeById.Keys)) {
                $node = $script:NodeById[$k]
                if (-not $node) { continue }
                $v = if ($st.ItemSizes.ContainsKey($k)) { [long]$st.ItemSizes[$k] } else { 0 }
                $base = [string]$node.Tag['Base']
                if (-not $base) { $base = $node.Text }
                if ($v -gt 0) { $node.Text = "$base    —    $(FS $v)" }
                else          { $node.Text = $base }
            }
            foreach ($g in $treeSrc.Nodes) { Update-NodeState $g }
        }
    }

    # 旧机：准备进度 / 服务状态（已发送数取各服务线程计数之和）
    if ($pSrc.Visible -and $st.Listening) {
        # 按编号读计数器的键，不枚举——见 Get-CounterSums 的注释。
        $cs = Get-CounterSums $script:Concurrency
        $srvServed = [int]$cs.Served
        $srvBytes  = [long]$cs.ServedBytes
        $st.Served = $srvServed

        # 实时速率：最近 3 秒窗口内的平均速度（见 Get-WindowRateText 的注释）
        $rateTxt = Get-WindowRateText $script:SrcRateSamples $srvBytes (Get-Date)

        if (-not $st.PrepDone) {
            $lbSrcStatus.Text = '正在统计要传输的文件…'
            $prgSrc.Value = 0
        } else {
            $line = ("已就绪：{0} 个文件，共 {1}；已发送 {2} 个文件、{3}" -f
                $st.FileCount, (FS $st.TotalBytes), $srvServed, (FS $srvBytes))
            if ($rateTxt) { $line += "　当前速度 $rateTxt" }
            $lbSrcStatus.Text = $line
            # 进度按「已发出的字节 / 清单总字节」算，和新机那边同一个口径，
            # 两台机器上看到的百分比是一样的。
            $pctS = 0
            if ($st.TotalBytes -gt 0) { $pctS = [int](1000.0 * ($srvBytes / $st.TotalBytes)) }
            if ($pctS -gt 1000) { $pctS = 1000 }
            if ($pctS -lt 0) { $pctS = 0 }
            $prgSrc.Value = $pctS
        }
        if ($script:PrepHandle -and $script:PrepPs -and $script:PrepHandle.IsCompleted) {
            try { $script:PrepPs.EndInvoke($script:PrepHandle) } catch { }
            $script:PrepPs.Dispose(); $script:PrepPs = $null; $script:PrepHandle = $null
            if ($st.FileCount -eq 0) { Log-Src '警告：清单是 0 个文件，检查一下勾选项。' }
            else { Log-Src ("清单就绪：{0} 个文件，共 {1}" -f $st.FileCount, (FS $st.TotalBytes)) }
            # 勾上了却一个文件都没排进来的项，必须点名。用户勾了两项、只到一项
            # 时，以前这里什么都不说，用户只能对着两边的目录自己猜。
            if ($st.EmptyItems -and @($st.EmptyItems).Count -gt 0) {
                Log-Src ("注意：下面 {0} 项没有找到任何文件，本次不会传它们：" -f @($st.EmptyItems).Count)
                foreach ($e in @($st.EmptyItems)) { Log-Src ("  · $e") }
                Log-Src '  文件夹是空的、或者路径已经不存在（被删/改名/盘没插）。要传就回去确认一下再重新点「开始迁移」。'
            }
        }
    }

    # 新机：回填各项大小（只读后台线程查回来的表，不发请求）
    if ($pDst.Visible -and -not $script:SizesReady -and $script:ConnIP) {
        Refresh-TargetSizes
    }

    # 新机：等清单 / 读清单阶段的提示（生产线程写在 $st 上，这里只读）
    if ($pDst.Visible -and $script:FeedHandle) {
        # 旧机点名过「这些勾选项里一个文件都没有」。这件事必须让用户看见：
        # 否则勾了两项只到一项时，用户在新机这边找不到任何解释。
        if ($st.EmptyRemote -and @($st.EmptyRemote).Count -gt 0 -and -not $st.EmptyLogged) {
            $st.EmptyLogged = $true
            Log-Dst ("注意：旧机上下面 {0} 项没找到任何文件，本次不会传：" -f @($st.EmptyRemote).Count)
            foreach ($e in @($st.EmptyRemote)) { Log-Dst ("  · $e") }
            Log-Dst '  可能是空文件夹、路径已不存在（被删/改名/盘没插），或权限不足。'
        }
        if ($st.Phase -eq 'wait') {
            $lbDstInfo.Text = ("旧机整理中…`n已统计 {0} 个文件" -f (FS $st.SourceFiles))
        } elseif ($st.Phase -eq 'listing') {
            $lbDstInfo.Text = ("正在整理待传清单…`n已排入 {0} 个文件、{1}" -f $st.PlannedCount, (FS $st.PlannedBytes))
        }
    }

    # 新机：传输进度（按编号读计数器求和，不枚举——见 Get-CounterSums）
    if ($pDst.Visible -and $script:DownWorkers.Count) {
        $cs = Get-CounterSums $script:Concurrency
        $sumB = [long]$cs.Bytes; $sumD = [long]$cs.Done; $sumF = [long]$cs.Failed
        $st.Bytes = $sumB; $st.Done = $sumD; $st.Failed = $sumF
        # 分母用「旧机声明的总量」，不是「已排入的量」。
        # PlannedBytes 是边读清单边累加的，清单读到哪就涨到哪，所以传输刚开始时
        # 它只有几 GB，和旧机窗口上那个 37.40 GB 对不上，看着像是漏了文件。
        # 旧机 /api/status 一上来就给全量总数，两边用同一个数才不会打架。
        # 真出现排不进去的情况（找不到落点的文件），下面会单独报出来。
        $tot = [long]$st.SourceBytes
        if ($tot -le 0) { $tot = [long]$st.PlannedBytes }
        # 文件数的分母同理：PlannedCount 是边读清单边累加的，读到哪涨到哪，
        # 拿它当分母会出现「383584 / 403966」这种一路在变的总数。
        # 旧机声明的是全量，两边用同一个数。
        $totN = [long]$st.SourceFiles
        if ($totN -le 0) { $totN = [long]$st.PlannedCount }
        $script:DownTotal = $tot
        $script:DownCount = [int]$totN
        $pct = if ($tot -gt 0) { [int](1000.0 * ($sumB / $tot)) } else { 0 }
        if ($pct -gt 1000) { $pct = 1000 }
        if ($pct -lt 0) { $pct = 0 }
        $prg.Value = $pct

        # 实时速率：最近 3 秒窗口内的平均速度（见 Get-WindowRateText 的注释）
        $rateTxt = Get-WindowRateText $script:DstRateSamples $sumB (Get-Date)

        $info = "{0} / {1} 个文件`n已传 {2} / {3}" -f $sumD, $totN, (FS $sumB), (FS $tot)
        if ($rateTxt) { $info += "　$rateTxt" }
        $lbDstInfo.Text = $info

        # 所有下载线程都结束就算传完。生产线程可能还在收尾，不等它。
        $allDone = $true
        foreach ($wk in $script:DownWorkers) {
            if ($wk.Handle -and -not $wk.Handle.IsCompleted) { $allDone = $false; break }
        }
        if ($allDone) {
            foreach ($wk in $script:DownWorkers) {
                try { if ($wk.Handle) { $wk.Ps.EndInvoke($wk.Handle) | Out-Null } } catch { }
                try { $wk.Ps.Dispose() } catch { }
            }
            $script:DownWorkers = @(); $script:DownQueue = $null
            $prg.Value = 1000
            if ($st.FeedError) { Log-Dst "整理清单出错：$($st.FeedError)" }
            Log-Dst ("传输结束：成功 {0} 个，失败 {1} 个，共 {2}" -f $sumD, $sumF, (FS $sumB))
            if ($st.Errors -and $st.Errors.Count) {
                $n = 0
                # @() 先取快照再遍历：Errors 是同步 ArrayList，它只保证单次
                # 读写原子，遍历期间别的线程 Add 一样会让枚举器失效。
                foreach ($e in @($st.Errors)) { $n++; if ($n -le 30) { Log-Dst "  ! $e" } }
                if ($st.Errors.Count -gt 30) { Log-Dst ("  … 另有 {0} 条" -f ($st.Errors.Count - 30)) }
            }
            $script:FeedPs = $null; $script:FeedHandle = $null
            $btnGo.Enabled = $true; $btnCancel.Enabled = $false
            # 用户点了取消：已经传完的文件都在，直接把进度整理一下收场，
            # 不当成「迁移完成」，也不跑本机还原那套。
            if ($st.Stop) {
                $lbDstInfo.Text = ("已取消。已传 {0} 个文件、{1}" -f $sumD, (FS $sumB))
                Log-Dst '已取消。已传完的文件保留在新机上，重新点「开始迁移」会接着传。'
            } else {
                try { Apply-Local $script:OldUserCache } catch { Log-Dst "还原出错：$($_.Exception.Message)" }
                Note-MigrationResult $st
            }
        }
    }
})
$timer.Start()

# ==================================================================
#  事件
# ==================================================================
# 勾选联动：勾自己连带子孙；状态变了再往上修正祖先
$treeSrc.Add_AfterCheck({
    param($sender, $e)
    if ($script:TreeGuard) { return }
    if ($null -eq $e.Node.Tag) { return }
    if ($e.Node.Tag['Kind'] -eq 'Dummy') { return }
    $script:TreeGuard = $true
    try {
        Set-NodeTreeChecked $e.Node $e.Node.Checked
        Refresh-Ancestors $e.Node
    } finally {
        $script:TreeGuard = $false
    }
})

$treeSrc.Add_BeforeExpand({
    param($sender, $e)
    try {
        Expand-Node $e.Node
    } catch {
        # 不能再默默吞掉了：展开失败必须让用户看到
        Log-Src ("展开失败：" + $e.Node.Text + " —— " + $_.Exception.Message)
        try {
            $e.Node.Nodes.Clear()
            $err = New-Object System.Windows.Forms.TreeNode('（展开出错：' + $_.Exception.Message + '）')
            $err.Tag = @{ Kind = 'Dummy' }
            $err.ForeColor = [System.Drawing.Color]::Red
            [void]$e.Node.Nodes.Add($err)
        } catch { }
    }
})

# 双击一个节点：目录类的就展开 / 折叠（勾选还是靠点勾选框）
$treeSrc.Add_NodeMouseDoubleClick({
    param($sender, $e)
    try {
        $k = $e.Node.Tag['Kind']
        if ($k -eq 'Group' -or $k -eq 'DiskRoot' -or $k -eq 'Folder' -or $k -eq 'Item') {
            if ($e.Node.Nodes.Count -gt 0) {
                if ($e.Node.IsExpanded) { $e.Node.Collapse() } else { $e.Node.Expand() }
            }
        }
    } catch { }
})

$btnSrc.Add_Click({
    $pSrc.Visible = $true; $pSrc.BringToFront(); $pMode.Visible = $false
    if (-not $script:Cats) {
        Log-Src '正在扫描磁盘和用户目录…'
        try { Fill-TreeSource } catch { Log-Src "扫描出错：$($_.Exception.Message)" }

        # 把磁盘情况直接写进日志，方便一眼看出到底有没有读到文件夹
        $diskCount = 0
        foreach ($g in $treeSrc.Nodes) {
            foreach ($c in $g.Nodes) {
                if ($c.Tag['Kind'] -eq 'DiskRoot') {
                    $diskCount++
                    $n = (Get-VisibleSubDirs -Path $c.Tag['Src'] -Skip $c.Tag['SkipNames']).Count
                    Log-Src ("  " + $c.Text + " → 读到 " + $n + " 个子文件夹")
                }
            }
        }
        if ($diskCount -eq 0) {
            Log-Src '  没有发现可迁移的其他磁盘（C 盘作为系统盘不列出）。'
        }
        Log-Src '扫描完成。展开「其他磁盘」里的盘，就能一层层挑到具体文件夹。'
    }
})

$btnDst.Add_Click({ $pDst.Visible = $true; $pDst.BringToFront(); $pMode.Visible = $false })

$chkAll.Add_Click({
    $want = $chkAll.Checked
    $guard = $script:TreeGuard
    $script:TreeGuard = $true
    $treeSrc.BeginUpdate()
    try {
        foreach ($g in $treeSrc.Nodes) {
            foreach ($c in $g.Nodes) {
                if ($c.Checked -ne $want) { $c.Checked = $want }
                Set-NodeTreeChecked $c $want
            }
            $g.Checked = $want
        }
    } finally {
        $treeSrc.EndUpdate()
        $script:TreeGuard = $guard
    }
    foreach ($g in $treeSrc.Nodes) { Update-NodeState $g }
    # 注意：不能写成 Log-Src (if ($want) { ... } else { ... })——if 在
    # PowerShell 5.1 里是语句不是表达式，当参数传会报「无法将 if 识别为 cmdlet」。
    $msg = '已全不选。'
    if ($want) { $msg = '已全选。' }
    Log-Src $msg
})

# 新机面板的「全选 / 全不选」。ListView 的勾选和 TreeView 不同：改
# `$li.Checked` 不会触发任何事件，所以这里不需要 TreeGuard，直接一次
# BeginUpdate/EndUpdate 批量改完即可。
$chkAllDst.Add_Click({
    $want = $chkAllDst.Checked
    $lvDst.BeginUpdate()
    try {
        foreach ($li in $lvDst.Items) { $li.Checked = $want }
    } finally {
        $lvDst.EndUpdate()
    }
    $msg = '已全不选。'
    if ($want) { $msg = '已全选。' }
    Log-Dst $msg
})

$btnSize.Add_Click({ Start-SizeScan; Log-Src '正在重新统计大小…' })

$btnAddD.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = '选择要一起迁移的文件夹'
    $dlg.ShowNewFolderButton = $false
    if ($dlg.ShowDialog() -ne 'OK') { return }
    $p = $dlg.SelectedPath.TrimEnd('\')

    $gNode = $null
    foreach ($n in $treeSrc.Nodes) {
        if ($n.Tag['Kind'] -eq 'Group' -and $n.Tag['Key'] -eq '自定义文件夹') { $gNode = $n; break }
    }
    if (-not $gNode) {
        $gNode = New-Object System.Windows.Forms.TreeNode('自定义文件夹          （已选 0 / 0）')
        $gNode.Tag = @{ Kind = 'Group'; Key = '自定义文件夹' }
        $gNode.NodeFont = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold)
        [void]$treeSrc.Nodes.Add($gNode)
    }
    foreach ($c in $gNode.Nodes) {
        if ($c.Tag['Kind'] -eq 'Item' -and $c.Tag['Cat']['Src'] -eq $p) {
            Note "这个文件夹已经在列表里了：`n$p"; return
        }
    }

    $script:NextDynId++
    $alias = Safe-Name $p
    $cat = @{ Id = "extra.dyn$($script:NextDynId)"; Label = $p; Type = 'Dir'
              Src = $p; Rel = "extra\$alias"; SysKey = '' }
    $iNode = New-Object System.Windows.Forms.TreeNode($p)
    $iNode.Tag = @{ Kind = 'Item'; Cat = $cat; Base = $p }
    if (Test-HasSubDir $p) { [void]$iNode.Nodes.Add((New-DummyNode)) }
    [void]$gNode.Nodes.Add($iNode)

    $guard = $script:TreeGuard
    $script:TreeGuard = $true
    try { $iNode.Checked = $true } finally { $script:TreeGuard = $guard }
    Update-NodeState $gNode
    $gNode.Expand()
    $script:NodeById[$cat.Id] = $iNode
    Log-Src "已添加：$p"

    $ps = [powershell]::Create()
    [void]$ps.AddScript($SizeCode)
    [void]$ps.AddArgument(@(@{ Id = $cat.Id; Src = $p; Type = 'Dir' }))
    [void]$ps.AddArgument($script:State.ItemSizes)
    [void]$ps.AddArgument($script:SizeFlag)
    $script:SizePs = $ps
    [void]$ps.BeginInvoke()
})

$btnStart.Add_Click({ try { Start-SourceServer } catch { Log-Src "出错：$($_.Exception.Message)" } })
$btnStopS.Add_Click({ try { Stop-SourceServer } catch { } })

$btnConn.Add_Click({
    try {
        $ip = $txtIP.Text.Trim()
        $port = 0
        if (-not [int]::TryParse($txtPort.Text.Trim(), [ref]$port)) { Note '端口号不对。'; return }
        $code = $txtCode.Text.Trim()
        if (-not $code) { Note '请输入旧机窗口上显示的配对码。'; return }
        $lbDstInfo.Text = '正在连接…'
        [System.Windows.Forms.Application]::DoEvents()

        $ping = Http-Json "http://$ip`:$port/api/ping"
        Log-Dst "已连接：$($ping.machine)（用户 $($ping.oldUser)）"
        $script:OldUserCache = [string]$ping.oldUser
        $inv = Http-Json "http://$ip`:$port/api/inventory?code=$code"

        $script:InvMap = @{}
        foreach ($it in $inv.items) { $script:InvMap[[string]$it.rel] = $it }
        Fill-TargetList $inv
        $script:ConnIP = $ip; $script:ConnPort = $port; $script:ConnCode = $code
        $script:SizesReady = $false
        $lbDstInfo.Text = "已连接 $($ping.machine)`n共 $($inv.items.Count) 项可选"
        $btnGo.Enabled = $true

        # 各项大小放到后台线程去查。以前是界面定时器每 500 毫秒同步发一次，
        # 旧机正忙时这个请求会排在后面，界面就一直卡着不刷新。
        try {
            $sps2 = [powershell]::Create()
            [void]$sps2.AddScript($SizeFetchCode)
            [void]$sps2.AddArgument($script:State)
            [void]$sps2.AddArgument($port)
            [void]$sps2.AddArgument($ip)
            [void]$sps2.AddArgument($code)
            [void]$sps2.AddArgument($script:SizeTable)
            [void]$sps2.AddArgument($script:SizeFetchFlag)
            $script:SizeFetchPs = $sps2
            $script:SizeFetchHandle = $sps2.BeginInvoke()
        } catch { }
    } catch [System.Net.WebException] {
        # 403 只有一个含义：配对码不对。旧机每次点「启动」都会重新随机生成配对码
        # （见 Start-SourceServer），所以旧机重启过之后，新机上还是旧码就会这样。
        # 以前这里跟网络连不上共用一句话，用户会被引去检查防火墙，白费功夫。
        $st = 0
        try { if ($_.Exception.Response) { $st = [int]$_.Exception.Response.StatusCode } } catch { }
        if ($st -eq 403) {
            $lbDstInfo.Text = '配对码不对'
            Log-Dst '连接失败：配对码不正确。旧机每次启动都会换一个新配对码，照旧机窗口上现在显示的那串 6 位数重新填写。'
            Note "配对码不对。`n`n旧机每启动一次就会重新生成配对码，请照旧机窗口上现在显示的那 6 位数重新填写，再点「连接」。"
        } else {
            $lbDstInfo.Text = '连接失败'
            Log-Dst "连接失败：$($_.Exception.Message)"
            Note "连接失败：`n$($_.Exception.Message)`n`n请检查：旧机的服务是否已启动、IP 和端口对不对、两台机是不是同一网段、防火墙有没有放行。"
        }
    } catch {
        $lbDstInfo.Text = '连接失败'
        Log-Dst "连接失败：$($_.Exception.Message)"
        Note "连接失败：`n$($_.Exception.Message)`n`n请检查：旧机的服务是否已启动、IP 和端口对不对、两台机是不是同一网段、防火墙有没有放行。"
    }
})

$btnGo.Add_Click({
    try { Start-Transfer }
    catch {
        Log-Dst "出错：$($_.Exception.Message)"
        $btnGo.Enabled = $true; $btnCancel.Enabled = $false
    }
})
$btnCancel.Add_Click({ $script:State.Stop = $true; Log-Dst '已请求取消…' })

$btnRoot.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = '选择自选文件夹要还原到的根目录'
    if ($dlg.ShowDialog() -eq 'OK') { $txtRoot.Text = $dlg.SelectedPath; $rb3.Checked = $true }
})

# ==================================================================
#  退出清理
#
#  要点：后台运行空间里跑着 HTTP 监听线程和下载循环。如果只是关窗口，
#  这些线程会吊住进程不放，任务管理器里就会残留一堆 powershell.exe，
#  机器越用越卡。所以退出时必须：
#    1) 置 Stop 标志，让循环自己退出
#    2) 关掉 HttpListener（否则 GetContext 会一直阻塞）
#    3) Stop() 掉每个运行空间，再 Dispose()
#    4) 延时兜底：若还有没退干净的，强制结束本进程
# ==================================================================
function Stop-AllWorkers {
    try { $script:State.Stop = $true } catch { }
    try { if ($script:State.Listener) { $script:State.Listener.Close() } } catch { }
    try { if ($script:State.Listener) { $script:State.Listener.Abort() } } catch { }

    # 旧机服务线程 + 新机下载线程：都是 N 个，逐个掐断
    $workers = @()
    foreach ($wk in @($script:SrvWorkers))  { if ($wk) { $workers += $wk } }
    foreach ($wk in @($script:DownWorkers)) { if ($wk) { $workers += $wk } }
    $workers += @{ Ps = $script:PrepPs; Handle = $script:PrepHandle }
    # 新机的两个单独线程：出清单的生产者、查大小。它们都盯着 State.Stop，
    # 上面置了标志就会自己退；这里仍然兜底 Stop() 一次，免得卡在网络等待上。
    $workers += @{ Ps = $script:FeedPs; Handle = $script:FeedHandle }
    $workers += @{ Ps = $script:SizeFetchPs; Handle = $script:SizeFetchHandle }
    foreach ($wk in $workers) {
        $ps = $wk.Ps
        if (-not $ps) { continue }
        try { $ps.Stop() } catch { }            # 立刻掐断，不等它自己收尾
        try { if ($wk.Handle) { $ps.EndInvoke($wk.Handle) | Out-Null } } catch { }
        try { $ps.Dispose() } catch { }
    }
    try { if ($script:SizePs) { $script:SizePs.Stop(); $script:SizePs.Dispose() } } catch { }

    $script:SrvWorkers = @(); $script:DownWorkers = @()
    $script:DownQueue = $null; $script:SizePs = $null
    $script:PrepPs = $null; $script:PrepHandle = $null
    $script:FeedPs = $null; $script:FeedHandle = $null
    $script:SizeFetchPs = $null; $script:SizeFetchHandle = $null
}

function Remove-NetRules([int]$port) {
    if ($port -le 0) { return }
    try { & netsh advfirewall firewall delete rule name="PCMigrate-$port" 2>$null | Out-Null } catch { }
    try { & netsh http delete urlacl url="http://+:$port/" 2>$null | Out-Null } catch { }
}

# 本进程自己的收尾：停线程 → 删规则 → 删暂存目录 → 注销登记
function Remove-OwnLeftovers {
    Stop-AllWorkers
    Remove-NetRules $script:ActivePort
    Unregister-Instance
    for ($i = 1; $i -le 5; $i++) {
        try { Remove-Item -LiteralPath $script:RunDir -Recurse -Force -ErrorAction Stop; break }
        catch { Start-Sleep -Milliseconds 400 }
    }
}

$form.Add_FormClosing({
    param($sender, $e)
    # 正在传的时候直接关窗口，等于把传到一半的文件丢在那儿。先问一句。
    $busy = $false
    try { if ($script:State -and -not $script:State.Stop -and @($script:DownWorkers).Count -gt 0) { $busy = $true } } catch { }
    if ($busy) {
        $r = [System.Windows.Forms.MessageBox]::Show(
            "正在传输中，现在关闭会中断传输。`n`n已传完的文件会保留，下次点「开始迁移」会从断点接着传，不会重头再来、也不会损坏已经传好的文件。`n`n确定要关闭吗？",
            $script:AppName, [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Warning, [System.Windows.Forms.MessageBoxDefaultButton]::Button2)
        if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { $e.Cancel = $true; return }
        try { $script:State.Stop = $true } catch { }
    }
    try { $timer.Stop() } catch { }
    Remove-OwnLeftovers
})

# ==================================================================
#  运行
# ==================================================================
# 启动时先把上回的残留清掉（只清进程已死的，双开的另一个实例不动）
try {
    $cleaned = Invoke-Housekeeping
    if ($cleaned -gt 0) { Write-Host "清理了 $cleaned 处上次的残留" }
} catch { }

Register-Instance 0     # 先登记，端口确定后再更新

[void]$form.ShowDialog()

Remove-OwnLeftovers
try { $timer.Dispose() } catch { }

# 给后台线程 300 ms 收尾；还没退干净的，下面强制结束
Start-Sleep -Milliseconds 300

try { [System.GC]::Collect() } catch { }
[Environment]::Exit(0)
