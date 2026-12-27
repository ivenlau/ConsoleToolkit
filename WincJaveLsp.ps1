# encoding: utf-8
<#
.SYNOPSIS
    WincJaveLsp.ps1 —— winc 编辑器 Java 语言服务器一键安装
    Eclipse JDT LS + JDK 25 运行时 + Lombok agent，写入 winc 自定义 LSP 配置并自动验证。

.DESCRIPTION
    winc（https://winc.si，DEEIX-AI 开源的 Rust 编辑器）没有内置 Java 语言服务器，
    需要在 %APPDATA%\winc\config.json 的 lsp.commands 中配置自定义启动命令。
    本工具完成全部安装与配置：

        1. 下载并校验（SHA256 / SHA1）三个组件：
              jdtls（Eclipse JDT Language Server）—— 语言服务器本体
              Temurin 25 JDK            —— 仅用于运行语言服务器
              lombok agent              —— 让 @Data/@Slf4j 生成成员对 LSP 可见
        2. 部署到 <ToolsRoot>（默认 D:\tools），生成启动器 jdtls.cmd
        3. 合并 winc 配置（先备份，仅改 lsp 相关键）：
              lsp.commands.java           自定义 LSP 启动命令
              lsp.servers.jdtls.settings  JavaSE-1.8 运行时映射
              lsp.initializeTimeout       300（默认 15 秒对 Maven 项目不够）
        4. 自动验证：LSP 握手 + Lombok 生成成员解析

    全流程幂等，可随时重跑；组件下载带缓存，重装不重复下载。语言服务器的运行时
    （JDK 25）与项目编译目标（1.8）相互独立，互不影响。

    已知坑（本脚本已处理，修改时勿踩回去）：
        - jdtls 1.64 的 bundle 要求 osgi.ee=JavaSE 25 才能启动（其自带版本检查
          仍写 21，已过时）；换 jdtls 版本先查它对运行 JDK 的要求
        - 启动入口是 bin\jdtls；bin\jdtls.py 是库模块没有 __main__，直接调用会静默退出 0
        - .cmd 必须 CRLF 换行，LF 换行的批处理在 cmd.exe 下会静默失灵
        - 解压用系统自带 System32\tar.exe：Git 的 GNU tar 会把盘符路径误判成远程主机语法
        - 哈希用 .NET 加密类而非 Get-FileHash：部分机器 PowerShell 模块路径被锁死
        - Lombok 必须以 -javaagent 挂在服务器 JVM 上，agent 版本与项目依赖版本无关

.NOTES
    用法：
        powershell -NoProfile -File .\WincJaveLsp.ps1             # 一键安装/重装
        powershell -NoProfile -File .\WincJaveLsp.ps1 -Force      # 强制重新下载并覆盖
        powershell -NoProfile -File .\WincJaveLsp.ps1 -SelfTest  # 只验证现有安装
        powershell -NoProfile -File .\WincJaveLsp.ps1 -ToolsRoot E:\tools
    界面风格参考 ConsoleToolkit（脚本同目录优先，其次已安装模块，均无则使用内置回退界面）
#>
[CmdletBinding()]
param(
    # 安装根目录（默认 D:\tools，不占 C 盘）
    [string]$ToolsRoot = 'D:\tools',
    # JDK 1.8 家目录；留空自动探测，用于注册 JavaSE-1.8 运行时（老项目 javax.* 解析）
    [string]$Java8Home = '',
    # winc 配置文件路径；默认 %APPDATA%\winc\config.json
    [string]$WincConfig = '',
    # 自检模式：只验证现有安装（LSP 握手 + Lombok 解析），不做任何改动
    [switch]$SelfTest,
    # 跳过安装后的自动验证
    [switch]$SkipVerify,
    # 强制重新下载并覆盖安装（清空下载缓存）
    [switch]$Force
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# ==================== 版本锁定（升级时改这里） ====================

# jdtls 对运行 JDK 的要求随版本提升：1.64 起需 JDK 25
$script:JdtlsVersion  = '1.64.0'
$script:JdtlsBuild    = '202612071418'   # tar 包文件名中的构建戳
$script:JdtlsSha256   = '3621cbc4649c676873676bfde8bcf07bf3ed08da19e04bd98ab8aff5debdf6fd'
$script:LombokVersion = '1.18.48'
$script:LombokSha1    = '6858f13541bab505384f07053c5a7b539bbfd3e3'
$script:JdkMajor      = 25               # 运行语言服务器所需的大版本

$script:JdtlsUrl  = ('https://download.eclipse.org/jdtls/milestones/' + $script:JdtlsVersion + '/jdt-language-server-' + $script:JdtlsVersion + '-' + $script:JdtlsBuild + '.tar.gz')
$script:LombokUrl = ('https://repo1.maven.org/maven2/org/projectlombok/lombok/' + $script:LombokVersion + '/lombok-' + $script:LombokVersion + '.jar')
$script:JdkUrl    = ('https://api.adoptium.net/v3/binary/latest/' + $script:JdkMajor + '/ga/windows/x64/jdk/hotspot/normal/eclipse')

# ==================== 路径布局 ====================

$script:ToolsRoot = $ToolsRoot
$script:JdtlsDir  = Join-Path $ToolsRoot 'jdtls'
$script:JdkDir    = Join-Path $ToolsRoot ('jdk-' + $script:JdkMajor)
$script:LombokDir = Join-Path $ToolsRoot 'lombok'
$script:BinDir    = Join-Path $ToolsRoot 'lsp-bin'
$script:ProbeDir  = Join-Path $ToolsRoot 'lsp-probe'
$script:CacheDir  = Join-Path $ToolsRoot 'downloads'
$script:Launcher  = Join-Path $script:BinDir 'jdtls.cmd'
$script:LombokAgent = Join-Path $script:LombokDir ('lombok-' + $script:LombokVersion + '.jar')
$script:Stamp     = Get-Date -Format 'yyyyMMdd-HHmmss'


# ==================== 界面引导（ConsoleToolkit，找不到则内置回退） ====================

$script:UiModuleLoaded = $false
$localModule = Join-Path $PSScriptRoot 'ConsoleToolkit\ConsoleToolkit.psd1'
if ($PSScriptRoot -and (Test-Path -LiteralPath $localModule)) {
    try { Import-Module $localModule -Force -ErrorAction Stop; $script:UiModuleLoaded = $true } catch { }
}
if (-not $script:UiModuleLoaded) {
    $mod = Get-Module -ListAvailable -Name ConsoleToolkit -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($mod) {
        try { Import-Module $mod.Path -Force -ErrorAction Stop; $script:UiModuleLoaded = $true } catch { }
    }
}

if (-not $script:UiModuleLoaded) {
    # ---------- 内置回退界面（与 ConsoleToolkit 同名函数签名一致） ----------
    $script:FbHex    = @{ Primary = '#E3A44B'; Green = '#86B878'; Red = '#C6574B'; Taupe = '#A09B93' }
    $script:FbLegacy = @{ Primary = 'Yellow'; Green = 'Green'; Red = 'Red'; Taupe = 'DarkGray' }
    $script:FbRgb    = $null

    function Enable-RgbColor {
        if ($null -eq $script:FbRgb) {
            $script:FbRgb = $false
            try {
                if ($env:WT_SESSION -or $env:ConEmuANSI -eq 'ON' -or $env:COLORTERM -match 'truecolor|24bit' -or $Host.UI.SupportsVirtualTerminal) {
                    $script:FbRgb = $true
                }
            } catch { }
        }
        return $script:FbRgb
    }

    function Get-ColorHex {
        param([string]$Name = 'Primary')
        if ($script:FbHex.ContainsKey($Name)) { return $script:FbHex[$Name] }
        return $script:FbHex['Taupe']
    }

    function Write-ColorHost {
        param([string]$Text = '', [string]$fg = 'Taupe', [string]$bg = '', [switch]$NoNewline)
        if (Enable-RgbColor) {
            $esc = [string][char]27
            $pre = ''
            if ($fg -ne '') {
                $hex = Get-ColorHex $fg; $r = [Convert]::ToInt32($hex.Substring(1, 2), 16); $g = [Convert]::ToInt32($hex.Substring(3, 2), 16); $b = [Convert]::ToInt32($hex.Substring(5, 2), 16)
                $pre += $esc + "[38;2;$r;$g;$b" + 'm'
            }
            if ($bg -ne '') {
                $hex = Get-ColorHex $bg; $r = [Convert]::ToInt32($hex.Substring(1, 2), 16); $g = [Convert]::ToInt32($hex.Substring(3, 2), 16); $b = [Convert]::ToInt32($hex.Substring(5, 2), 16)
                $pre += $esc + "[48;2;$r;$g;$b" + 'm'
            }
            $out = $pre + $Text
            if ($pre -ne '') { $out += $esc + '[0m' }
            if ($NoNewline) { Write-Host $out -NoNewline } else { Write-Host $out }
        } else {
            $fc = 'Gray'; if ($script:FbLegacy.ContainsKey($fg)) { $fc = $script:FbLegacy[$fg] }
            if ($bg -ne '' -and $script:FbLegacy.ContainsKey($bg)) {
                if ($NoNewline) { Write-Host $Text -ForegroundColor $fc -BackgroundColor $script:FbLegacy[$bg] -NoNewline }
                else { Write-Host $Text -ForegroundColor $fc -BackgroundColor $script:FbLegacy[$bg] }
            } else {
                if ($NoNewline) { Write-Host $Text -ForegroundColor $fc -NoNewline }
                else { Write-Host $Text -ForegroundColor $fc }
            }
        }
    }

    function Format-RepeatChar {
        param([string]$Char = '-', [int]$Count = 1)
        if ($Count -le 0) { return '' }
        $sb = New-Object System.Text.StringBuilder
        for ($i = 0; $i -lt $Count; $i++) { [void]$sb.Append($Char) }
        return $sb.ToString()
    }

    function Get-DisplayWidth {
        param([string]$Text = '')
        $w = 0
        foreach ($c in $Text.ToCharArray()) {
            $cp = [int]$c
            if (($cp -ge 0x1100 -and $cp -le 0x115F) -or ($cp -ge 0x2E80 -and $cp -le 0xA4CF) -or
                ($cp -ge 0xAC00 -and $cp -le 0xD7A3) -or ($cp -ge 0xF900 -and $cp -le 0xFAFF) -or
                ($cp -ge 0xFE30 -and $cp -le 0xFE4F) -or ($cp -ge 0xFF00 -and $cp -le 0xFF60) -or
                ($cp -ge 0xFFE0 -and $cp -le 0xFFE6)) { $w += 2 } else { $w += 1 }
        }
        return $w
    }

    function Format-Pad {
        param([string]$Text = '', [int]$Width = 10, [string]$Align = 'Left')
        $pad = [Math]::Max(0, $Width - (Get-DisplayWidth $Text))
        switch ($Align.ToLower()) {
            'center' { $left = [int][Math]::Floor($pad / 2); return (Format-RepeatChar ' ' $left) + $Text + (Format-RepeatChar ' ' ($pad - $left)) }
            'right'  { return (Format-RepeatChar ' ' $pad) + $Text }
            default  { return $Text + (Format-RepeatChar ' ' $pad) }
        }
    }

    function Initialize-UiConsole {
        param([switch]$ClearHost)
        try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
        if ($ClearHost) { Clear-Host }
    }

    function Log {
        param([string]$Message = '', [string]$level = 'INFO')
        Write-ColorHost ('  [' + (Get-Date -Format 'HH:mm:ss') + ']') -fg 'Taupe' -NoNewline
        Write-ColorHost (' [' + $level + '] ') -fg 'Primary' -NoNewline
        Write-ColorHost $Message -fg 'Taupe'
    }
    function Debug   { param([string]$Message = '') Log $Message -level 'DEBUG' }
    function Success { param([string]$Message = '') Write-ColorHost ('  √ ' + $Message) -fg 'Green' }
    function Warning { param([string]$Message = '') Write-ColorHost ('  ▲ ' + $Message) -fg 'Primary' }
    function Error   { param([string]$Message = '') Write-ColorHost ('  × ' + $Message) -fg 'Red' }

    function Write-Section {
        param([string]$title = '')
        Write-Host ''
        $fill = 52 - (Get-DisplayWidth $title)
        if ($fill -lt 4) { $fill = 4 }
        Write-ColorHost ('  ━━ ' + $title + ' ') -fg 'Primary' -NoNewline
        Write-ColorHost (Format-RepeatChar '━' $fill) -fg 'Taupe'
    }

    function Write-Separator {
        param([string]$label = '', [int]$width = 60)
        Write-Host ''
        if ($label -ne '') {
            $fill = $width - (Get-DisplayWidth $label) - 6
            if ($fill -lt 2) { $fill = 2 }
            Write-ColorHost ('  ─── ' + $label + ' ') -fg 'Taupe' -NoNewline
            Write-ColorHost (Format-RepeatChar '─' $fill) -fg 'Taupe'
        } else {
            Write-ColorHost ('  ' + (Format-RepeatChar '─' $width)) -fg 'Taupe'
        }
    }

    function Write-Box {
        param([string]$title = '', [string[]]$lines = @())
        $inner = 0
        foreach ($l in $lines) { $w = Get-DisplayWidth $l; if ($w -gt $inner) { $inner = $w } }
        if ($title -ne '') { $tw = (Get-DisplayWidth $title) + 4; if ($tw -gt $inner) { $inner = $tw } }
        if ($title -ne '') {
            Write-ColorHost ('  ┌─ ' + $title + ' ' + (Format-RepeatChar '─' ([Math]::Max(1, $inner - (Get-DisplayWidth $title) - 1))) + '┐') -fg 'Taupe'
        } else {
            Write-ColorHost ('  ┌' + (Format-RepeatChar '─' ($inner + 2)) + '┐') -fg 'Taupe'
        }
        foreach ($l in $lines) {
            Write-ColorHost '  │ ' -fg 'Taupe' -NoNewline
            Write-ColorHost (Format-Pad $l $inner) -fg 'Taupe' -NoNewline
            Write-ColorHost ' │' -fg 'Taupe'
        }
        Write-ColorHost ('  └' + (Format-RepeatChar '─' ($inner + 2)) + '┘') -fg 'Taupe'
    }

    function Write-Alert {
        param([string]$message = '', [string]$type = 'INFO')
        $badge = @{ INFO = ' 信息 '; WARNING = ' 警告 '; SUCCESS = ' 完成 '; ERROR = ' 错误 ' }
        $color = @{ INFO = 'Primary'; WARNING = 'Primary'; SUCCESS = 'Green'; ERROR = 'Red' }
        $tag = ' 信息 '
        if ($badge.ContainsKey($type)) { $tag = $badge[$type] }
        $col = 'Primary'
        if ($color.ContainsKey($type)) { $col = $color[$type] }
        Write-Host '  ' -NoNewline
        Write-ColorHost $tag -fg 'Taupe' -bg $col -NoNewline
        Write-ColorHost (' ' + $message) -fg $col
    }

    function Write-KeyValue {
        param([string]$key = '', [string]$value = '')
        Write-Host '  ' -NoNewline
        Write-ColorHost (Format-Pad $key 12) -fg 'Primary' -NoNewline
        Write-ColorHost ('：' + $value) -fg 'Taupe'
    }

    function Write-Bullet {
        param([string]$message = '', [string]$icon = '•', [string]$iconColor = 'Taupe', [string]$color = 'Taupe')
        Write-Host '  ' -NoNewline
        Write-ColorHost ($icon + ' ') -fg $iconColor -NoNewline
        Write-ColorHost $message -fg $color
    }

    function Write-Step {
        param([int]$current = 1, [int]$total = 1, [string]$message = '')
        Write-Host '  ' -NoNewline
        Write-ColorHost ('[' + $current + '/' + $total + '] ') -fg 'Primary' -NoNewline
        Write-ColorHost $message -fg 'Taupe'
    }

    function Wait-Continue {
        param([string]$message = '按回车继续...')
        Read-Host ('  ' + $message) | Out-Null
    }

    function Exit-Program {
        param([string]$message = '按回车退出...', [int]$exitCode = 0)
        Wait-Continue $message
        exit $exitCode
    }
}

# ==================== 环境检测结果表（自绘表格，与 TidySys 同款） ====================

function Write-EnvTable {
    param([object[]]$rows)

    $wItem = 8
    $wStatus = 8
    foreach ($r in $rows) {
        $w = Get-DisplayWidth $r.Item
        if ($w -gt $wItem) { $wItem = $w }
        $w = Get-DisplayWidth ('√ ' + $r.Status)
        if ($w -gt $wStatus) { $wStatus = $w }
    }

    Write-Host '  ' -NoNewline
    Write-ColorHost (Format-Pad '检测项' $wItem) -fg 'Taupe' -NoNewline
    Write-ColorHost ('  ' + (Format-Pad '状态' $wStatus 'Center')) -fg 'Taupe' -NoNewline
    Write-ColorHost '  详情' -fg 'Taupe'
    Write-ColorHost ('  ' + (Format-RepeatChar '─' $wItem) + '  ' + (Format-RepeatChar '─' $wStatus) + '  ' + (Format-RepeatChar '─' 20)) -fg 'Taupe'

    foreach ($r in $rows) {
        switch ($r.Level) {
            'OK'    { $color = 'Green';   $icon = '√' }
            'WARN'  { $color = 'Primary'; $icon = '▲' }
            default { $color = 'Red';     $icon = '×' }
        }
        Write-Host '  ' -NoNewline
        Write-ColorHost (Format-Pad $r.Item $wItem) -fg 'Primary' -NoNewline
        Write-ColorHost ('  ' + (Format-Pad ('' + $icon + ' ' + $r.Status) $wStatus 'Center')) -fg $color -NoNewline
        Write-ColorHost ('  ' + $r.Detail) -fg 'Taupe'
    }
}

# ==================== 核心工具函数 ====================

function Format-Size {
    param([double]$Bytes = 0)
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N0} KB' -f ($Bytes / 1KB)) }
    return ('{0:N0} B' -f $Bytes)
}

# PS 5.1 把外部程序的 stderr 包装成 ErrorRecord，在 Stop 偏好下会变成终止错误；
# 这两个包装器临时放宽偏好，让 stderr 以普通文本呈现
function Invoke-Native {
    param([string]$Exe, [string[]]$ArgList = @(), [switch]$Quiet)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        if ($Quiet) { & $Exe @ArgList 2>&1 | ForEach-Object { "$_" } | Out-Null }
        else { & $Exe @ArgList 2>&1 | ForEach-Object { Write-Host ("  $_") } }
        return $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
}

function Capture-Native {
    param([string]$Exe, [string[]]$ArgList = @())
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        return (& $Exe @ArgList 2>&1 | ForEach-Object { "$_" } | Out-String)
    } finally {
        $ErrorActionPreference = $prev
    }
}

function Get-JavaMajor {
    param([string]$JavaExe)
    $out = Capture-Native $JavaExe @('-version')
    if ($out -match 'version "(\d+)') {
        $major = [int]$Matches[1]
        if ($out -match 'version "1\.8') { return 8 }   # "1.8.0_xx" -> major 8
        return $major
    }
    return $null
}

function Get-Download {
    param([string]$Url, [string]$Dest)
    # 带缓存下载：已存在且非空则直接复用
    if ((Test-Path $Dest) -and ((Get-Item $Dest).Length -gt 1024)) {
        Log ('缓存命中：' + (Split-Path $Dest -Leaf) + '（' + (Format-Size (Get-Item $Dest).Length) + '）')
        return
    }
    Log ('下载中：' + $Url)
    New-Item -ItemType Directory -Force (Split-Path $Dest) | Out-Null
    Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $Dest
    if (-not (Test-Path $Dest) -or ((Get-Item $Dest).Length -le 1024)) {
        Error ('下载结果为空：' + $Dest)
        Exit-Program -message '下载失败，检查网络后重试；按回车退出...' -exitCode 1
    }
    Success ('下载完成：' + (Split-Path $Dest -Leaf) + '（' + (Format-Size (Get-Item $Dest).Length) + '）')
}

function Test-Hash {
    param([string]$File, [string]$Algo, [string]$Expected)
    # 部分机器 PowerShell 模块路径被锁死、Get-FileHash 不可用，改用 .NET 加密类
    $hasher = switch ($Algo.ToUpper()) {
        'SHA256' { [System.Security.Cryptography.SHA256]::Create() }
        'SHA1'   { [System.Security.Cryptography.SHA1]::Create() }
        default  { throw ('不支持的哈希算法：' + $Algo) }
    }
    try {
        $stream = [System.IO.File]::OpenRead($File)
        try { $bytes = $hasher.ComputeHash($stream) } finally { $stream.Dispose() }
    } finally { $hasher.Dispose() }
    $actual = ([System.BitConverter]::ToString($bytes) -replace '-', '').ToLower()
    if ($actual -ne $Expected.ToLower()) {
        Error ('校验和不匹配：' + $File)
        Error ('  期望 ' + $Expected)
        Error ('  实际 ' + $actual)
        Exit-Program -message '文件可能损坏或被篡改；按回车退出...' -exitCode 1
    }
    Success ('校验通过：' + (Split-Path $File -Leaf))
}

function Get-JsonProp {
    # StrictMode 下访问缺失属性会抛错，统一用安全取值
    param($Obj, [string]$Name)
    if ($null -eq $Obj) { return $null }
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -eq $p) { return $null }
    return $p.Value
}

# ==================== 内嵌资源（诊断脚本 + 验证项目） ====================
# 单文件分发：安装时写出到 <ToolsRoot>，与 TidySys.ps1 自包含风格一致

$script:AssetSmokeTest = @'
"""Smoke test for the winc Java LSP setup: speaks LSP over stdio to jdtls.cmd.

Usage: python -I smoke_test.py <project-root>
Exits 0 if the server answers an initialize request with capabilities.
"""
import json
import os
import subprocess
import sys

LAUNCHER = os.environ.get("JDTLS_LAUNCHER", r"D:\tools\lsp-bin\jdtls.cmd")


def send(proc, msg):
    body = json.dumps(msg).encode("utf-8")
    proc.stdin.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
    proc.stdin.flush()


def recv(proc):
    headers = {}
    while True:
        line = proc.stdout.readline()
        if not line:
            return None
        line = line.strip()
        if not line:
            break
        key, _, value = line.partition(b":")
        headers[key.strip().lower()] = value.strip()
    length = int(headers.get(b"content-length", b"0"))
    body = b""
    while len(body) < length:
        chunk = proc.stdout.read(length - len(body))
        if not chunk:
            return None
        body += chunk
    return json.loads(body.decode("utf-8"))


def main():
    root = sys.argv[1].rstrip("\\/")
    root_uri = "file:///" + root.replace("\\", "/")
    proc = subprocess.Popen(
        [LAUNCHER],
        cwd=root,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    try:
        send(proc, {
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {
                "processId": None,
                "rootUri": root_uri,
                "capabilities": {},
                "workspaceFolders": [{"uri": root_uri, "name": root.rsplit("/", 1)[-1]}],
            },
        })
        reply = recv(proc)
        # skip server-initiated notifications (language/status etc.)
        while reply is not None and "id" not in reply:
            reply = recv(proc)
        if reply is None:
            err = proc.stderr.read(4000).decode("utf-8", "replace")
            print("FAIL: no reply. stderr:\n" + err)
            return 1
        caps = reply.get("result", {}).get("capabilities", {})
        name = reply.get("result", {}).get("serverInfo", {})
        print("OK: serverInfo=%s capabilities=%d keys" % (name, len(caps)))
        print("     has completion:", "completionProvider" in caps)
        print("     has definitionProvider:", caps.get("definitionProvider"))
        print("     has textDocumentSync:", "textDocumentSync" in caps)
        send(proc, {"jsonrpc": "2.0", "id": 2, "method": "shutdown"})
        recv(proc)
        send(proc, {"jsonrpc": "2.0", "method": "exit"})
        return 0
    finally:
        try:
            proc.kill()
        except Exception:
            pass


if __name__ == "__main__":
    sys.exit(main())

'@

$script:AssetLombokTest = @'
"""Verify lombok support in the winc Java LSP setup.

Usage: python -I lombok_test.py [project-root] [launcher-cmd]
Default root: D:\\tools\\lsp-probe (a tiny Maven project using @Data/@Builder).

Opens Main.java via the LSP protocol and waits for publishDiagnostics.
Success: no diagnostics mentioning generated members (getName/builder/...),
i.e. lombok symbols resolve. Prints all diagnostics for inspection.
"""
import json
import os
import subprocess
import sys
import time

LAUNCHER = os.environ.get("JDTLS_LAUNCHER", r"D:\tools\lsp-bin\jdtls.cmd")
DEFAULT_ROOT = r"D:\tools\lsp-probe"
DEFAULT_FILE = "src/main/java/probe/Main.java"


def send(proc, obj):
    body = json.dumps(obj).encode("utf-8")
    proc.stdin.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
    proc.stdin.flush()


def recv(proc):
    headers = {}
    while True:
        line = proc.stdout.readline()
        if not line:
            return None
        while line.strip():
            key, _, value = line.partition(b":")
            headers[key.strip().lower()] = value.strip()
            line = proc.stdout.readline()
        length = int(headers.get(b"content-length", b"0"))
        return json.loads(proc.stdout.read(length).decode("utf-8"))


def main():
    root = (sys.argv[1] if len(sys.argv) > 1 else DEFAULT_ROOT).rstrip("\\/")
    file_rel = sys.argv[2] if len(sys.argv) > 2 else DEFAULT_FILE
    uri = "file:///" + root.replace("\\", "/") + "/" + file_rel
    with open(root + "\\" + file_rel.replace("/", "\\"), encoding="utf-8") as f:
        text = f.read()

    proc = subprocess.Popen(
        [LAUNCHER],
        cwd=root,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
    )
    try:
        send(proc, {
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": {
                "processId": None,
                "rootUri": "file:///" + root.replace("\\", "/"),
                "capabilities": {"textDocument": {"publishDiagnostics": {}}},
                "workspaceFolders": [{"uri": "file:///" + root.replace("\\", "/"),
                                      "name": root.rsplit("/", 1)[-1]}],
            },
        })
        reply = recv(proc)
        while reply is not None and "id" not in reply:
            reply = recv(proc)
        if reply is None:
            print("FAIL: no initialize reply")
            return 1
        print("server: %s" % reply.get("result", {}).get("serverInfo"))

        send(proc, {"jsonrpc": "2.0", "method": "initialized", "params": {}})
        send(proc, {
            "jsonrpc": "2.0", "method": "textDocument/didOpen",
            "params": {"textDocument": {
                "uri": uri, "languageId": "java", "version": 1, "text": text,
            }},
        })

        deadline = time.time() + 240
        saw_diagnostics = False
        while time.time() < deadline:
            frame = recv(proc)
            if frame is None:
                print("FAIL: stdout EOF")
                return 1
            if frame.get("method") == "textDocument/publishDiagnostics":
                params = frame["params"]
                if params.get("uri") != uri:
                    continue
                diags = params.get("diagnostics", [])
                saw_diagnostics = True
                print("diagnostics on Main.java: %d" % len(diags))
                for d in diags:
                    print("  [%s] line %s: %s"
                          % (d.get("severity"), d.get("range", {}).get("start", {}).get("line"),
                             d.get("message", "")[:120]))
                # settle: if clean, or we've seen the post-import result
                if not diags:
                    print("PASS: no diagnostics - lombok generated members resolve")
                    return 0
                msgs = " ".join(d.get("message", "") for d in diags).lower()
                if not any(k in msgs for k in
                           ("cannot find symbol", "getter", "setter", "builder",
                            "getname", "setcount", "does not exist")):
                    print("PASS: diagnostics present but none reference lombok symbols")
                    return 0
                print("FAIL: lombok symbols appear unresolved (see above)")
                return 1
        if saw_diagnostics:
            return 1
        print("FAIL: no publishDiagnostics within 240 s")
        return 1
    finally:
        try:
            proc.kill()
        except Exception:
            pass


if __name__ == "__main__":
    sys.exit(main())

'@

$script:AssetInitLatency = @'
"""Measure how long jdtls takes to answer the LSP initialize request.

Usage: python -I init_latency.py <project-root>
Prints a timestamped line per protocol frame; exits after the initialize
response (or after 10 minutes). Useful to calibrate winc's lsp.initializeTimeout.
"""
import json
import os
import subprocess
import sys
import time

LAUNCHER = os.environ.get("JDTLS_LAUNCHER", r"D:\tools\lsp-bin\jdtls.cmd")


def main():
    root = sys.argv[1].rstrip("\\/")
    uri = "file:///" + root.replace("\\", "/")
    body = json.dumps({
        "jsonrpc": "2.0",
        "id": 1,
        "method": "initialize",
        "params": {
            "processId": None,
            "rootUri": uri,
            "capabilities": {},
            "workspaceFolders": [{"uri": uri, "name": root.rsplit("/", 1)[-1]}],
        },
    }).encode("utf-8")
    msg = b"Content-Length: %d\r\n\r\n" % len(body) + body

    t0 = time.time()
    p = subprocess.Popen(
        [LAUNCHER],
        cwd=root,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
    )
    p.stdin.write(msg)
    p.stdin.flush()
    try:
        while time.time() - t0 < 600:
            headers = {}
            line = p.stdout.readline()
            if not line:
                print("[%.1fs] stdout EOF" % (time.time() - t0))
                return 1
            while line.strip():
                key, _, value = line.partition(b":")
                headers[key.strip().lower()] = value.strip()
                line = p.stdout.readline()
            length = int(headers.get(b"content-length", b"0"))
            frame = json.loads(p.stdout.read(length).decode("utf-8"))
            elapsed = time.time() - t0
            tag = frame.get("method") or ("REPLY id=%s" % frame.get("id"))
            print("[%6.1fs] %s" % (elapsed, tag))
            if frame.get("id") == 1:
                print("initialize answered after %.1f s" % elapsed)
                return 0
        print("no initialize reply within 600 s")
        return 1
    finally:
        p.kill()


if __name__ == "__main__":
    sys.exit(main())

'@

$script:AssetProbePom = @'
<?xml version="1.0" encoding="UTF-8"?>
<project xmlns="http://maven.apache.org/POM/4.0.0"
         xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
         xsi:schemaLocation="http://maven.apache.org/POM/4.0.0 http://maven.apache.org/xsd/maven-4.0.0.xsd">
    <modelVersion>4.0.0</modelVersion>
    <groupId>probe</groupId>
    <artifactId>lombok-probe</artifactId>
    <version>1.0</version>
    <properties>
        <maven.compiler.source>1.8</maven.compiler.source>
        <maven.compiler.target>1.8</maven.compiler.target>
        <project.build.sourceEncoding>UTF-8</project.build.sourceEncoding>
    </properties>
    <dependencies>
        <dependency>
            <groupId>org.projectlombok</groupId>
            <artifactId>lombok</artifactId>
            <version>1.18.38</version>
            <scope>provided</scope>
        </dependency>
    </dependencies>
</project>

'@

$script:AssetProbeLombok = @'
package probe;

import lombok.AllArgsConstructor;
import lombok.Builder;
import lombok.Data;
import lombok.NoArgsConstructor;

@Data
@Builder
@NoArgsConstructor
@AllArgsConstructor
public class LombokProbe {
    private String name;
    private Integer count;

    public String describe() {
        return getName() + ":" + getCount();
    }
}

'@

$script:AssetProbeMain = @'
package probe;

public class Main {
    public static void main(String[] args) {
        LombokProbe p = LombokProbe.builder().name("winc").count(1).build();
        System.out.println(p.getName());
        System.out.println(p.toString());
        p.setCount(2);
        System.out.println(p.equals(LombokProbe.builder().name("winc").count(2).build()));
        System.out.println(p.describe());
    }
}

'@

# ==================== 预检解析 ====================

function Initialize-Preflight {
    # Python（jdtls 的 bin\jdtls 启动脚本依赖它）
    $script:PythonExe = $null
    $py = Get-Command python -ErrorAction SilentlyContinue
    if ($py) { $script:PythonExe = (Get-Item $py.Source).FullName }

    # 解压工具：必须用系统自带 bsdtar——Git 的 GNU tar 会把 D:\... 误判成远程主机语法
    $script:TarExe = Join-Path $env:SystemRoot 'System32\tar.exe'
    if (-not (Test-Path -LiteralPath $script:TarExe)) {
        $t = Get-Command tar -ErrorAction SilentlyContinue
        if ($t) { $script:TarExe = $t.Source }
    }

    # winc 配置路径
    if ([string]::IsNullOrWhiteSpace($WincConfig)) {
        $script:WincConfig = Join-Path $env:APPDATA 'winc\config.json'
    } else {
        $script:WincConfig = $WincConfig
    }

    # JDK 1.8（JavaSE-1.8 运行时映射）：显式传入优先，否则自动探测
    if (-not [string]::IsNullOrWhiteSpace($Java8Home)) {
        if (-not (Test-Path -LiteralPath (Join-Path $Java8Home 'bin\java.exe'))) {
            Stop-Install ('-Java8Home 指定的目录没有 bin\java.exe：' + $Java8Home)
        }
        $script:Java8Home = $Java8Home
        return
    }
    $script:Java8Home = $null
    $candidates = @()
    if ($env:JAVA_HOME) { $candidates += $env:JAVA_HOME }
    $candidates += @(
        'D:\Program Files\Java\jdk1.8.0_92',
        'D:\Program Files\Java',
        'C:\Program Files\Java'
    )
    foreach ($base in $candidates) {
        $direct = Join-Path $base 'bin\java.exe'
        if (Test-Path -LiteralPath $direct) {
            if ((Get-JavaMajor $direct) -eq 8) { $script:Java8Home = $base; return }
        } elseif (Test-Path -LiteralPath $base) {
            # 形如 Program Files\Java 的父目录：取第一个 jdk1.8* 子目录
            $child = Get-ChildItem $base -Directory -ErrorAction SilentlyContinue |
                     Where-Object { $_.Name -like 'jdk1.8*' -or $_.Name -like 'jdk-8*' } |
                     Select-Object -First 1
            if ($child -and ((Get-JavaMajor (Join-Path $child.FullName 'bin\java.exe')) -eq 8)) {
                $script:Java8Home = $child.FullName; return
            }
        }
    }
}

function Write-EmbeddedAssets {
    # 诊断脚本
    [System.IO.File]::WriteAllText((Join-Path $script:BinDir 'smoke_test.py'), $script:AssetSmokeTest)
    [System.IO.File]::WriteAllText((Join-Path $script:BinDir 'lombok_test.py'), $script:AssetLombokTest)
    [System.IO.File]::WriteAllText((Join-Path $script:BinDir 'init_latency.py'), $script:AssetInitLatency)
    # 验证项目（lombok 探针：@Data/@Builder 生成成员可被 LSP 解析）
    $pkgDir = Join-Path $script:ProbeDir 'src\main\java\probe'
    New-Item -ItemType Directory -Force $pkgDir | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $script:ProbeDir 'pom.xml'), $script:AssetProbePom)
    [System.IO.File]::WriteAllText((Join-Path $pkgDir 'LombokProbe.java'), $script:AssetProbeLombok)
    [System.IO.File]::WriteAllText((Join-Path $pkgDir 'Main.java'), $script:AssetProbeMain)
}

function Stop-Install {
    param([string]$Message = '', [int]$ExitCode = 1)
    if ($Message -ne '') { Error $Message }
    Exit-Program -message '无法继续，按回车退出...' -exitCode $ExitCode
}

# ==================== 启动器 ====================

function Write-Launcher {
    # jdtls.cmd：CRLF 换行（LF 批处理在 cmd.exe 下静默失灵）；入口是 bin\jdtls
    #（bin\jdtls.py 是库模块，直接调用会静默退出 0）；lombok 以 -javaagent 挂入
    $lines = @(
        '@echo off',
        ('rem Winc Java LSP launcher: Eclipse JDT Language Server ' + $script:JdtlsVersion),
        ('rem   server : ' + $script:JdtlsDir),
        ('rem   runtime: ' + $script:JdkDir + ' (Temurin ' + $script:JdkMajor + ', runs the server only;'),
        ('rem            jdtls ' + $script:JdtlsVersion + ' bundles require osgi.ee=JavaSE ' + $script:JdkMajor + ')'),
        ('rem   lombok : ' + $script:LombokAgent + ' (-javaagent rewrites the JDT compiler AST'),
        'rem            so generated getters/setters/log are visible to the server)',
        'rem   python : pinned below (bin\jdtls is the upstream launcher entry)',
        'rem winc starts this with cwd = project root, so the launcher derives a',
        'rem per-project -data workspace automatically.',
        ('"' + $script:PythonExe + '" -I "' + $script:JdtlsDir + '\bin\jdtls" --java-executable "' + $script:JdkDir + '\bin\java.exe" "--jvm-arg=-javaagent:' + $script:LombokAgent + '" %*'),
        ''
    )
    [System.IO.File]::WriteAllText($script:Launcher, (($lines -join "`r`n") + "`r`n"))
}

# ==================== winc 配置合并 ====================

function Set-Prop {
    param($Obj, [string]$Name, $Value)
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -eq $p) { $Obj | Add-Member -NotePropertyName $Name -NotePropertyValue $Value }
    else { $Obj.$Name = $Value }
}

function Ensure-Obj {
    param($Parent, [string]$Name)
    $p = $Parent.PSObject.Properties[$Name]
    if ($null -eq $p -or $null -eq $Parent.$Name) {
        $o = New-Object psobject
        Set-Prop $Parent $Name $o
        return $o
    }
    return $Parent.$Name
}

function Update-WincConfig {
    # 合并写入 winc 配置：只动 lsp 相关键，其余设置原样保留；写前备份，写后校验
    $backup = $null
    if (-not (Test-Path -LiteralPath $script:WincConfig)) {
        $cfg = New-Object psobject
    } else {
        $backup = $script:WincConfig + '.bak-' + $script:Stamp
        Copy-Item -LiteralPath $script:WincConfig $backup
        Write-KeyValue -key '备份' -value $backup
        try {
            $cfg = Get-Content -LiteralPath $script:WincConfig -Raw | ConvertFrom-Json
        } catch {
            Stop-Install ('现有 config.json 不是合法 JSON：' + $_.Exception.Message)
        }
    }

    $lsp = Ensure-Obj $cfg 'lsp'
    Set-Prop $lsp 'enabled' $true
    Set-Prop $lsp 'autoStart' $true
    Set-Prop $lsp 'problems' $true
    Set-Prop $lsp 'initializeTimeout' 300
    $commands = Ensure-Obj $lsp 'commands'
    Set-Prop $commands 'java' $script:Launcher

    $servers = Ensure-Obj $lsp 'servers'
    $jdtlsSrv = Ensure-Obj $servers 'jdtls'
    $settings = Ensure-Obj $jdtlsSrv 'settings'
    $javaCfg = Ensure-Obj (Ensure-Obj $settings 'java') 'configuration'
    $runtimes = @()
    if ($script:Java8Home) {
        $runtimes += [pscustomobject]@{ name = 'JavaSE-1.8'; path = $script:Java8Home; default = $true }
    }
    Set-Prop $javaCfg 'runtimes' $runtimes

    $json = $cfg | ConvertTo-Json -Depth 20
    [System.IO.File]::WriteAllText($script:WincConfig, $json)   # UTF-8 无 BOM

    # 回读校验（含数组形状；失败自动还原备份）。
    # 直接属性访问而非 Get-JsonProp：函数返回值会把单元素数组拆包成标量，误判形状
    try {
        $check = Get-Content -LiteralPath $script:WincConfig -Raw | ConvertFrom-Json
    } catch {
        if ($backup) { Copy-Item -LiteralPath $backup $script:WincConfig -Force }
        Stop-Install ('合并后的 config.json 无法解析，已还原备份：' + $_.Exception.Message)
    }
    try {
        # StrictMode 下访问缺失属性会抛错，恰好作为缺项检测
        if ([int]$check.lsp.initializeTimeout -ne 300) { throw 'initializeTimeout' }
        if (-not $check.lsp.commands.java) { throw 'commands.java' }
        $rt = $check.lsp.servers.jdtls.settings.java.configuration.runtimes
        if ($null -eq $rt -or $rt -isnot [System.Array]) { throw 'runtimes 不是数组' }
    } catch {
        if ($backup) { Copy-Item -LiteralPath $backup $script:WincConfig -Force }
        Stop-Install ('配置校验失败（' + $_.Exception.Message + '），已还原备份')
    }
    Write-KeyValue -key 'lsp' -value 'commands.java、servers.jdtls、initializeTimeout=300 已写入'
}

# ==================== 自动验证 ====================

function Invoke-AutoVerify {
    $env:JDTLS_LAUNCHER = $script:Launcher
    Write-Step -current 1 -total 2 -message 'LSP 握手（smoke_test.py）'
    $code = Invoke-Native $script:PythonExe @('-I', (Join-Path $script:BinDir 'smoke_test.py'), $script:ProbeDir)
    if ($code -ne 0) { Stop-Install 'LSP 握手失败——语言服务器未正常应答' }
    Write-Step -current 2 -total 2 -message 'Lombok 生成成员解析（lombok_test.py）'
    $code = Invoke-Native $script:PythonExe @('-I', (Join-Path $script:BinDir 'lombok_test.py'), $script:ProbeDir)
    if ($code -ne 0) { Stop-Install 'Lombok 验证失败——生成的 getter/setter 未被解析' }
    Success '自动验证通过（握手 + Lombok）'
}

# ==================== 主程序 ====================

function Main {
    Initialize-Preflight
    Initialize-UiConsole -ClearHost

    # ==================== 欢迎 ====================
    Write-Box -title 'WincJaveLsp' -lines @(
        'winc 编辑器 Java 语言服务器一键安装',
        'Eclipse JDT LS + JDK 25 运行时 + Lombok agent',
        '服务器运行时独立于项目——项目照旧按 1.8 编译'
    )
    Write-Alert -message '安装会停止正在运行的 jdtls 进程并重装组件；结束后重启 winc 生效' -type 'WARNING'

    # ==================== 环境检查 ====================
    Write-Section -title '环境检查'
    $rows = @(
        @{ Item = '操作系统';   Status = '通过'; Level = 'OK'; Detail = [System.Environment]::OSVersion.VersionString },
        @{ Item = 'PowerShell'; Status = '通过'; Level = 'OK'; Detail = ($PSVersionTable.PSVersion.ToString() + ' / ' + $PSVersionTable.PSEdition) },
        @{ Item = '界面组件';   Status = $(if ($script:UiModuleLoaded) { '通过' } else { '回退' }); Level = $(if ($script:UiModuleLoaded) { 'OK' } else { 'WARN' }); Detail = $(if ($script:UiModuleLoaded) { 'ConsoleToolkit 已加载' } else { '未找到 ConsoleToolkit，使用内置界面' }) }
    )

    if ($script:PythonExe) {
        $ver = (Capture-Native $script:PythonExe @('-c', 'import sys; print(sys.version.split()[0])')).Trim()
        $rows += @{ Item = 'Python'; Status = '通过'; Level = 'OK'; Detail = ('Python ' + $ver + '（' + $script:PythonExe + '）') }
    } else {
        $rows += @{ Item = 'Python'; Status = '缺失'; Level = 'FAIL'; Detail = '需要 Python 3（jdtls 启动脚本依赖）' }
    }

    if ($script:TarExe -like '*System32*') {
        $rows += @{ Item = '解压工具'; Status = '通过'; Level = 'OK'; Detail = $script:TarExe }
    } else {
        $rows += @{ Item = '解压工具'; Status = '注意'; Level = 'WARN'; Detail = ($script:TarExe + '（非系统 tar，可能误判盘符路径）') }
    }

    $driveLetter = (Split-Path $script:ToolsRoot -Qualifier).TrimEnd(':')
    $drive = Get-PSDrive -Name $driveLetter -ErrorAction SilentlyContinue
    $freeTxt = '未知'
    if ($drive) { $freeTxt = ('剩余 ' + (Format-Size $drive.Free)) }
    $rows += @{ Item = '安装盘'; Status = '通过'; Level = 'OK'; Detail = ($driveLetter + ': ' + $freeTxt) }

    $cfgLevel = 'OK'; $cfgStatus = '通过'; $cfgDetail = $script:WincConfig
    if (-not (Test-Path -LiteralPath $script:WincConfig)) {
        if (Test-Path -LiteralPath (Split-Path $script:WincConfig -Parent)) {
            $cfgLevel = 'WARN'; $cfgStatus = '新建'
            $cfgDetail = $script:WincConfig + '（不存在，将创建）'
        } else {
            $cfgLevel = 'FAIL'; $cfgStatus = '缺失'
            $cfgDetail = ((Split-Path $script:WincConfig -Parent) + '（不存在，请先启动一次 winc）')
        }
    }
    $rows += @{ Item = 'winc 配置'; Status = $cfgStatus; Level = $cfgLevel; Detail = $cfgDetail }

    if ($script:Java8Home) {
        $rows += @{ Item = 'JDK 1.8'; Status = '通过'; Level = 'OK'; Detail = ($script:Java8Home + '（注册为 JavaSE-1.8 运行时）') }
    } else {
        $rows += @{ Item = 'JDK 1.8'; Status = '未找到'; Level = 'WARN'; Detail = '将省略 JavaSE-1.8 映射，老项目 javax.* 可能误报' }
    }
    Write-EnvTable -rows $rows

    if ($cfgLevel -eq 'FAIL') { Stop-Install 'winc 配置目录不可用' }
    if (-not $script:PythonExe) { Stop-Install '缺少 Python 3：winget install Python.Python.3.13' }
    if (-not (Test-Path -LiteralPath $script:TarExe)) { Stop-Install '缺少 tar.exe（Windows 10 1803+ 自带）' }
    Write-Host ''
    Success '环境检查通过'

    if ($SelfTest) {
        # ==================== 仅验证 ====================
        Write-Section -title '自动验证'
        if (-not (Test-Path -LiteralPath $script:Launcher)) { Stop-Install ('启动器不存在：' + $script:Launcher) }
        if (-not (Test-Path -LiteralPath (Join-Path $script:BinDir 'smoke_test.py'))) {
            New-Item -ItemType Directory -Force $script:BinDir | Out-Null
            Write-EmbeddedAssets
        }
        Invoke-AutoVerify
        Write-Alert -message '验证通过' -type 'SUCCESS'
        Exit-Program -message '按回车退出...' -exitCode 0
    }

    # ==================== 组件下载与校验 ====================
    Write-Section -title '组件下载与校验'
    Write-Step -current 1 -total 3 -message ('jdtls ' + $script:JdtlsVersion)
    $jdtlsTgz = Join-Path $script:CacheDir ('jdt-language-server-' + $script:JdtlsVersion + '-' + $script:JdtlsBuild + '.tar.gz')
    Get-Download -Url $script:JdtlsUrl -Dest $jdtlsTgz
    Test-Hash -File $jdtlsTgz -Algo 'SHA256' -Expected $script:JdtlsSha256

    Write-Step -current 2 -total 3 -message ('lombok ' + $script:LombokVersion + '（agent）')
    $lombokJar = Join-Path $script:CacheDir ('lombok-' + $script:LombokVersion + '.jar')
    Get-Download -Url $script:LombokUrl -Dest $lombokJar
    Test-Hash -File $lombokJar -Algo 'SHA1' -Expected $script:LombokSha1

    Write-Step -current 3 -total 3 -message ('Temurin JDK ' + $script:JdkMajor + '（仅运行 LSP）')
    $needJdk = $true
    if (-not $Force -and (Test-Path -LiteralPath (Join-Path $script:JdkDir 'bin\java.exe'))) {
        $have = Get-JavaMajor (Join-Path $script:JdkDir 'bin\java.exe')
        if ($null -ne $have -and $have -ge $script:JdkMajor) {
            Log ('已安装：' + $script:JdkDir)
            $needJdk = $false
        }
    }
    $jdkZip = Join-Path $script:CacheDir ('temurin-' + $script:JdkMajor + '-jdk.zip')
    if ($needJdk) { Get-Download -Url $script:JdkUrl -Dest $jdkZip }

    # ==================== 安装部署 ====================
    Write-Section -title '安装部署'
    Write-Step -current 1 -total 4 -message ('解压 jdtls → ' + $script:JdtlsDir)
    Remove-Item -LiteralPath $script:JdtlsDir -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force $script:JdtlsDir | Out-Null
    # 停掉占用安装目录的 jdtls 进程
    Get-CimInstance Win32_Process -Filter "Name='java.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and $_.CommandLine.Contains($script:JdtlsDir) } |
        ForEach-Object { Log ('停止 jdtls 进程 ' + $_.ProcessId); Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    $tarCode = Invoke-Native $script:TarExe @('-xzf', $jdtlsTgz, '-C', $script:JdtlsDir) -Quiet
    if ($tarCode -ne 0) { Stop-Install ('解压失败：' + $jdtlsTgz) }
    if (-not (Test-Path -LiteralPath (Join-Path $script:JdtlsDir 'bin\jdtls'))) { Stop-Install '解压结果缺少 bin\jdtls' }
    Success 'jdtls 就绪'

    Write-Step -current 2 -total 4 -message ('部署 lombok agent → ' + $script:LombokDir)
    Remove-Item -LiteralPath $script:LombokDir -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force $script:LombokDir | Out-Null
    Copy-Item -LiteralPath $lombokJar $script:LombokAgent
    Success 'lombok agent 就绪'

    Write-Step -current 3 -total 4 -message ('安装 JDK ' + $script:JdkMajor + ' → ' + $script:JdkDir)
    if ($needJdk) {
        $tmpExtract = Join-Path $script:CacheDir ('jdk-extract-' + $script:Stamp)
        Remove-Item -LiteralPath $tmpExtract -Recurse -Force -ErrorAction SilentlyContinue
        Expand-Archive -Path $jdkZip -DestinationPath $tmpExtract -Force
        $inner = Get-ChildItem $tmpExtract -Directory | Select-Object -First 1
        if (-not $inner) { Stop-Install 'JDK 压缩包内没有顶层目录' }
        Remove-Item -LiteralPath $script:JdkDir -Recurse -Force -ErrorAction SilentlyContinue
        Move-Item $inner.FullName $script:JdkDir
        Remove-Item -LiteralPath $tmpExtract -Recurse -Force -ErrorAction SilentlyContinue
        $check = Get-JavaMajor (Join-Path $script:JdkDir 'bin\java.exe')
        if ($null -eq $check -or $check -lt $script:JdkMajor) { Stop-Install ('安装的 JDK 版本不符：' + $check) }
        Success ('JDK 就绪（' + $check + '）')
    } else {
        Log '跳过（已安装）'
    }

    Write-Step -current 4 -total 4 -message '生成启动器与内置资源'
    Write-Launcher
    Write-EmbeddedAssets
    Success ('启动器 ' + $script:Launcher + '（CRLF）')

    # ==================== winc 配置 ====================
    Write-Section -title 'winc 配置'
    Write-Step -current 1 -total 1 -message ('合并 ' + $script:WincConfig)
    Update-WincConfig
    Success 'winc 配置已更新'

    # ==================== 自动验证 ====================
    Write-Section -title '自动验证'
    if ($SkipVerify) {
        Warning '已按 -SkipVerify 跳过；建议稍后用 -SelfTest 验证'
    } else {
        Invoke-AutoVerify
    }

    # ==================== 完成 ====================
    Write-Section -title '安装摘要'
    Write-KeyValue -key 'jdtls' -value ($script:JdtlsVersion + '  →  ' + $script:JdtlsDir)
    Write-KeyValue -key '运行时' -value ('Temurin ' + $script:JdkMajor + '  →  ' + $script:JdkDir)
    Write-KeyValue -key 'lombok' -value ($script:LombokVersion + '  →  ' + $script:LombokAgent)
    Write-KeyValue -key '启动器' -value $script:Launcher
    Write-KeyValue -key '诊断脚本' -value (Join-Path $script:BinDir '*.py')
    Write-KeyValue -key '验证项目' -value $script:ProbeDir
    if ($script:Java8Home) { Write-KeyValue -key 'JDK 1.8' -value ($script:Java8Home + '（JavaSE-1.8 运行时映射）') }
    Write-Host ''
    Write-Alert -message '安装完成；重启 winc（或在其 LSP 面板重启服务器）后生效' -type 'SUCCESS'
    Exit-Program -message '按回车退出...' -exitCode 0
}

# ==================== 入口 ====================

Initialize-UiConsole   # 确保输出编码正确（SelfTest 模式下也会用到）

$logPath = Join-Path $env:TEMP ('WincJaveLsp-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log')
$transcribing = $false
try { Start-Transcript -Path $logPath -ErrorAction SilentlyContinue | Out-Null; $transcribing = $true } catch { }

$exitCode = 0
try {
    Main
} catch {
    Write-Host ''
    Error ('发生未预期错误：' + $_.Exception.Message)
    Error ('行号 ' + $_.InvocationInfo.ScriptLineNumber + '：' + $_.InvocationInfo.Line)
    $exitCode = 1
    try { Wait-Continue -message '按回车退出...' } catch { }
} finally {
    if ($transcribing) { try { Stop-Transcript | Out-Null } catch { } }
}
exit $exitCode
