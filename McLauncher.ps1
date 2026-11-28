#requires -Version 5.1
<#
    McLauncher.ps1 —— Minecraft Java 26.1.2 + OptiFine 26.1.2_HD_U_K1_pre2 一键启动器
    设计目标：无核显 / 无独立显卡的服务器（AMD EPYC）上，用 CPU 软件渲染跑起来。

    第一次运行：装 JDK 25 -> 下原版 26.1.2 -> 下资源 -> 装 Mesa 软渲染 -> 装 OptiFine -> 启动
    之后运行  ：只做完整性校验（离线，不联网）-> 直接启动

    入口是 ..\start-minecraft.bat，一般不用直接调这个脚本。
#>
[CmdletBinding()]
param(
    [switch]$ForceUpdate,        # 强制重新校验官方版本清单 / 重下缺失文件
    [switch]$DeepVerify,         # 完整性校验时额外做 SHA1 比对（慢，但最严格）
    [switch]$CheckOnly,          # 只校验不启动
    [switch]$DryRun,             # 只打印启动命令行，不真的启动
    [switch]$ReinstallOptiFine,  # 强制重跑 OptiFine 安装器
    [switch]$SkipOptiFine,       # 本次启动原版（不加载 OptiFine）
    [switch]$SelfTest            # 跑内置自检（不需要联网）
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
Set-StrictMode -Version 2.0

# Windows Server / 老系统上 PowerShell 5.1 默认可能还是 TLS 1.0，Mojang / OptiFine / Adoptium 都会拒连
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
} catch { }

# =====================================================================
#  常量
# =====================================================================
$script:AppName        = 'Minecraft Launcher'
$script:AppVersion     = '1.0'
$script:VersionManifestUrl = 'https://launchermeta.mojang.com/mc/game/version_manifest_v2.json'
$script:ResourceBaseUrl    = 'https://resources.download.minecraft.net/'
$script:JdkApiUrl      = 'https://api.adoptium.net/v3/binary/latest/25/ga/windows/x64/jdk/hotspot/normal/eclipse'
$script:MesaApiUrl     = 'https://api.github.com/repos/pal1000/mesa-dist-win/releases/latest'

$script:Root       = $PSScriptRoot
$script:GameDir    = $null
$script:StateDir   = Join-Path $script:Root 'state'
$script:LogDir     = Join-Path $script:Root 'logs'
$script:LogFile    = $null
$script:Config     = @{}
$script:Arch       = 'x86_64'
$script:Downloaded = 0
$script:LastPercent = -1
$script:NeedSoftGlCache = $null

# =====================================================================
#  基础工具
# =====================================================================
function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $ts   = Get-Date -Format 'HH:mm:ss'
    $line = '[{0}] [{1,-5}] {2}' -f $ts, $Level, $Message
    switch ($Level) {
        'ERROR' { Write-Host $line -ForegroundColor Red }
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        'OK'    { Write-Host $line -ForegroundColor Green }
        'STEP'  { Write-Host ''; Write-Host $line -ForegroundColor Cyan }
        default { Write-Host $line }
    }
    if ($script:LogFile) {
        try { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 } catch { }
    }
}

function Write-Step([string]$Text) { Write-Log "== $Text ==" 'STEP' }

function Resolve-FullPath {
    param([string]$Path)
    if ([System.IO.Path]::IsPathRooted($Path)) { return [System.IO.Path]::GetFullPath($Path) }
    return [System.IO.Path]::GetFullPath((Join-Path $script:Root $Path))
}

function Ensure-Directory {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
}

function Read-JsonFile {
    param([string]$Path)
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    return ($raw | ConvertFrom-Json)
}

function Get-FileSha1 {
    param([string]$Path)
    $sha = [System.Security.Cryptography.SHA1]::Create()
    $fs  = [System.IO.File]::OpenRead($Path)
    try   { $bytes = $sha.ComputeHash($fs) }
    finally { $fs.Dispose(); $sha.Dispose() }
    return [System.BitConverter]::ToString($bytes).Replace('-', '').ToLowerInvariant()
}

function Get-BytesSha1 {
    param([byte[]]$Bytes)
    $sha = [System.Security.Cryptography.SHA1]::Create()
    try   { $hash = $sha.ComputeHash($Bytes) }
    finally { $sha.Dispose() }
    return [System.BitConverter]::ToString($hash).Replace('-', '').ToLowerInvariant()
}

# 单文件下载（带重试 / 校验 / 临时文件）
function Save-RemoteFile {
    param(
        [string]$Url,
        [string]$Destination,
        [string]$Sha1 = '',
        [long]$Size = 0,
        [int]$Retries = 3
    )
    if ((Test-Path -LiteralPath $Destination) -and $Sha1) {
        if ((Get-Item -LiteralPath $Destination).Length -eq $Size -or $Size -eq 0) {
            if ((Get-FileSha1 $Destination) -eq $Sha1) { return }
        }
    }
    $dir = Split-Path -Parent $Destination
    Ensure-Directory $dir
    $tmp = "$Destination.part"
    $lastErr = $null
    for ($i = 1; $i -le $Retries; $i++) {
        try {
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
            Invoke-WebRequest -Uri $Url -OutFile $tmp -UseBasicParsing -TimeoutSec 600 -ErrorAction Stop
            if ($Size -gt 0 -and (Get-Item -LiteralPath $tmp).Length -ne $Size) {
                throw "大小不符：期望 $Size，实际 $((Get-Item -LiteralPath $tmp).Length)"
            }
            if ($Sha1 -and (Get-FileSha1 $tmp) -ne $Sha1) { throw 'SHA1 校验失败' }
            if (Test-Path -LiteralPath $Destination) { Remove-Item -LiteralPath $Destination -Force }
            Move-Item -LiteralPath $tmp -Destination $Destination -Force
            return
        } catch {
            $lastErr = $_.Exception.Message
            if (Test-Path -LiteralPath $tmp) { try { Remove-Item -LiteralPath $tmp -Force } catch { } }
            if ($i -lt $Retries) { Start-Sleep -Seconds (2 * $i) }
        }
    }
    throw "下载失败（$Retries 次）：$Url`n  -> $lastErr"
}

function Show-DownloadProgress {
    param([int]$Done, [int]$Total)
    if ($Total -le 0) { return }
    $pct = [int](100.0 * $Done / $Total)
    if ($pct -eq $script:LastPercent) { return }
    $script:LastPercent = $pct
    if (($pct % 5) -eq 0 -and $pct -ne 0) {
        Write-Host ("    下载进度 {0,3}%  ({1}/{2})" -f $pct, $Done, $Total) -ForegroundColor DarkGray
    }
}

# =====================================================================
#  启动规则（Mojang 版本 JSON 里的 rules / arguments）
# =====================================================================
function Test-OsVersionRange {
    param($Range)
    $cur = [Environment]::OSVersion.Version
    if ($Range.PSObject.Properties['min']) {
        $min = [version]$Range.min
        if ($cur -lt $min) { return $false }
    }
    if ($Range.PSObject.Properties['max']) {
        $max = [version]$Range.max
        if ($cur -gt $max) { return $false }
    }
    return $true
}

function Test-RuleSet {
    param($Rules)
    if ($null -eq $Rules) { return $true }
    $arr = @($Rules)
    if ($arr.Count -eq 0) { return $true }

    $allowed = $false
    foreach ($r in $arr) {
        $match = $true
        if ($r.PSObject.Properties['os']) {
            $os = $r.os
            if ($os.PSObject.Properties['name'] -and $os.name -ne 'windows') { $match = $false }
            if ($match -and $os.PSObject.Properties['arch']) {
                if ($os.arch -ne $script:Arch) { $match = $false }
            }
            if ($match -and $os.PSObject.Properties['versionRange']) {
                if (-not (Test-OsVersionRange $os.versionRange)) { $match = $false }
            }
        }
        if ($match -and $r.PSObject.Properties['features']) {
            # 本启动器不使用任何可选功能（demo / 自定义分辨率 / 快速进入）
            foreach ($p in $r.features.PSObject.Properties) {
                if ($p.Value -ne $false) { $match = $false; break }
            }
        }
        if ($match) {
            if ($r.action -eq 'allow') { $allowed = $true } else { $allowed = $false }
        }
    }
    return $allowed
}

# 从 Maven 坐标推导库文件相对路径（OptiFine 这类库常常不带 downloads 段）
function Get-MavenRelativePath {
    param([string]$Name)
    $p = $Name -split ':'
    if ($p.Count -lt 3) { return $null }
    $group = $p[0]; $artifact = $p[1]; $ver = $p[2]
    $classifier = ''
    if ($p.Count -ge 4 -and $p[3]) { $classifier = $p[3] }
    $file = "$artifact-$ver"
    if ($classifier) { $file = "$file-$classifier" }
    return (($group -replace '\.', '/') + "/$artifact/$ver/$file.jar")
}

function Test-LibraryAllowed {
    param($Library)
    $rules = $null
    if ($Library.PSObject.Properties['rules']) { $rules = $Library.rules }
    if (-not (Test-RuleSet $rules)) { return $false }

    $name = [string]$Library.name
    if ($name -match ':natives-([A-Za-z0-9\-]+)$') {
        $want = switch ($script:Arch) {
            'x86_64' { 'natives-windows' }
            'arm64'  { 'natives-windows-arm64' }
            'x86'    { 'natives-windows-x86' }
            default  { 'natives-windows' }
        }
        if (('natives-' + $Matches[1]) -ne $want) { return $false }
    }
    return $true
}

function Expand-ArgumentList {
    param($List, [hashtable]$Variables)
    $result = New-Object System.Collections.ArrayList
    if ($null -eq $List) { return @() }
    foreach ($el in @($List)) {
        if ($null -eq $el) { continue }
        if ($el -is [string]) { [void]$result.Add($el); continue }
        if ($el.PSObject.Properties['rules']) {
            if (-not (Test-RuleSet $el.rules)) { continue }
        }
        if ($el.PSObject.Properties['value']) {
            $v = $el.value
            if ($v -is [string] -or $v -is [int] -or $v -is [long]) {
                [void]$result.Add([string]$v)
            } else {
                foreach ($x in @($v)) { [void]$result.Add([string]$x) }
            }
        }
    }
    $final = New-Object System.Collections.ArrayList
    foreach ($a in $result) {
        $s = $a
        foreach ($k in $Variables.Keys) {
            $s = $s.Replace('${' + $k + '}', [string]$Variables[$k])
        }
        [void]$final.Add($s)
    }
    return $final.ToArray()
}

# =====================================================================
#  INI 配置
# =====================================================================
function Read-IniFile {
    param([string]$Path)
    $res = @{}
    if (-not (Test-Path -LiteralPath $Path)) { return $res }
    foreach ($line in (Get-Content -LiteralPath $Path -Encoding UTF8)) {
        $t = $line.Trim()
        if ($t -eq '') { continue }
        if ($t.StartsWith('#') -or $t.StartsWith(';') -or $t.StartsWith('[')) { continue }
        $i = $t.IndexOf('=')
        if ($i -lt 1) { continue }
        $k = $t.Substring(0, $i).Trim().ToLowerInvariant()
        $v = $t.Substring($i + 1).Trim()
        if ($v.Length -ge 2 -and $v.StartsWith('"') -and $v.EndsWith('"')) {
            $v = $v.Substring(1, $v.Length - 2)
        }
        $res[$k] = $v
    }
    return $res
}

function Get-Cfg {
    param([string]$Key, [string]$Default)
    if ($script:Config.ContainsKey($Key) -and $script:Config[$Key] -ne '') { return $script:Config[$Key] }
    return $Default
}

function Get-CfgBool {
    param([string]$Key, [bool]$Default)
    $v = Get-Cfg $Key ''
    if ($v -eq '') { return $Default }
    return ($v -match '^(1|true|yes|on|是)$')
}

# =====================================================================
#  JDK 25
# =====================================================================
function Test-JdkUsable {
    param([string]$JdkHome)
    $java = Join-Path $JdkHome 'bin\java.exe'
    if (-not (Test-Path -LiteralPath $java)) { return $false }
    try {
        $out = & $java '-version' 2>&1 | Out-String
    } catch { return $false }
    return ($out -match 'version\s+"25')
}

function Install-Jdk {
    $jdkDir = Resolve-FullPath (Get-Cfg 'jdk_dir' 'runtime\jdk25')
    if (Test-JdkUsable $jdkDir) {
        Write-Log "JDK 25 已就位：$jdkDir" 'OK'
        return $jdkDir
    }

    Write-Step '第 1 步 / 安装 JDK 25（Adoptium Temurin，OpenJDK 官方构建）'
    if ($DryRun) {
        Write-Log "DryRun：跳过 JDK 安装（预期路径 $jdkDir）" 'WARN'
        return $jdkDir
    }

    $zip = Join-Path $env:TEMP ('temurin25_' + [guid]::NewGuid().ToString('N') + '.zip')
    Write-Log "下载：$script:JdkApiUrl"
    try {
        Invoke-WebRequest -Uri $script:JdkApiUrl -OutFile $zip -UseBasicParsing -TimeoutSec 1800
    } catch {
        throw "JDK 下载失败：$($_.Exception.Message)`n可手动下载 OpenJDK 25 解压后把 java.exe 所在目录结构放到：$jdkDir"
    }

    $sizeMb = [math]::Round((Get-Item -LiteralPath $zip).Length / 1MB, 1)
    Write-Log "下载完成（$sizeMb MB），解压中……"

    $tmpDir = Join-Path $env:TEMP ('temurin25_' + [guid]::NewGuid().ToString('N'))
    Ensure-Directory $tmpDir
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [System.IO.Compression.ZipFile]::ExtractToDirectory($zip, $tmpDir)

    $inner = Get-ChildItem -LiteralPath $tmpDir -Directory | Select-Object -First 1
    if (-not $inner) { throw 'JDK 压缩包结构异常（没有顶层目录）' }

    Ensure-Directory (Split-Path -Parent $jdkDir)
    if (Test-Path -LiteralPath $jdkDir) { Remove-Item -LiteralPath $jdkDir -Recurse -Force }
    Move-Item -LiteralPath $inner.FullName -Destination $jdkDir
    Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue

    if (-not (Test-JdkUsable $jdkDir)) { throw "JDK 安装后校验失败：$jdkDir" }
    Write-Log "JDK 25 安装完成：$jdkDir" 'OK'
    return $jdkDir
}

# =====================================================================
#  原版 26.1.2：获取官方文件清单
# =====================================================================
function New-FileItem {
    param([string]$Url, [string]$Path, [string]$Sha1, [long]$Size)
    return [pscustomobject]@{
        url  = $Url
        path = $Path
        sha1 = $Sha1
        size = $Size
    }
}

function Get-ManifestEntry {
    param([string]$VersionId, [bool]$Force)

    $cache = Join-Path $script:StateDir 'version_manifest_v2.json'
    $need  = $true
    if ((-not $Force) -and (Test-Path -LiteralPath $cache)) {
        if ((Get-Item -LiteralPath $cache).LastWriteTime -gt (Get-Date).AddHours(-12)) { $need = $false }
    }
    if ($need) {
        Write-Log "获取官方版本清单……"
        Save-RemoteFile -Url $script:VersionManifestUrl -Destination $cache
    }
    $manifest = Read-JsonFile $cache
    $entry = @($manifest.versions | Where-Object { $_.id -eq $VersionId }) | Select-Object -First 1
    if (-not $entry) { throw "官方版本清单中找不到版本：$VersionId" }
    return $entry
}

function Get-VanillaPlan {
    param([string]$VersionId)

    $entry = Get-ManifestEntry -VersionId $VersionId -Force:$ForceUpdate

    $vjsonRel = "versions/$VersionId/$VersionId.json"
    $vjsonAbs = Join-Path $script:GameDir $vjsonRel.Replace('/', '\')
    Save-RemoteFile -Url $entry.url -Destination $vjsonAbs -Sha1 $entry.sha1

    $vj = Read-JsonFile $vjsonAbs

    $files = New-Object System.Collections.ArrayList
    [void]$files.Add((New-FileItem $entry.url $vjsonRel $entry.sha1 0))
    [void]$files.Add((New-FileItem $vj.downloads.client.url $vjsonRel.Replace('json', 'jar') $vj.downloads.client.sha1 ([long]$vj.downloads.client.size)))

    # 依赖库（按平台规则 + 架构过滤）
    foreach ($lib in @($vj.libraries)) {
        if (-not (Test-LibraryAllowed $lib)) { continue }
        if (-not $lib.PSObject.Properties['downloads']) { continue }
        if (-not $lib.downloads.PSObject.Properties['artifact']) { continue }
        $art = $lib.downloads.artifact
        if (-not $art.PSObject.Properties['url'] -or -not $art.url) { continue }
        [void]$files.Add((New-FileItem $art.url ("libraries/" + $art.path) $art.sha1 ([long]$art.size)))
    }

    # 资源索引
    $assetIndexId = [string]$vj.assetIndex.id
    $idxRel = "assets/indexes/$assetIndexId.json"
    $idxAbs = Join-Path $script:GameDir $idxRel.Replace('/', '\')
    [void]$files.Add((New-FileItem $vj.assetIndex.url $idxRel $vj.assetIndex.sha1 ([long]$vj.assetIndex.size)))
    Save-RemoteFile -Url $vj.assetIndex.url -Destination $idxAbs -Sha1 $vj.assetIndex.sha1

    # 日志配置
    $logRel = $null
    if ($vj.PSObject.Properties['logging'] -and $vj.logging.PSObject.Properties['client']) {
        $lf = $vj.logging.client.file
        if ($lf) {
            $logRel = "assets/log_configs/$($lf.id)"
            [void]$files.Add((New-FileItem $lf.url $logRel $lf.sha1 ([long]$lf.size)))
        }
    }

    # 资源对象
    $idx = Read-JsonFile $idxAbs
    foreach ($p in $idx.objects.PSObject.Properties) {
        $h = [string]$p.Value.hash
        $prefix = $h.Substring(0, 2)
        [void]$files.Add((New-FileItem ($script:ResourceBaseUrl + $prefix + '/' + $h) ("assets/objects/$prefix/$h") $h ([long]$p.Value.size)))
    }

    return [pscustomobject]@{
        versionId  = $VersionId
        jsonPath   = $vjsonRel
        jarPath    = $vjsonRel.Replace('json', 'jar')
        assetIndex = $assetIndexId
        logConfig  = $logRel
        files      = $files.ToArray()
    }
}

# =====================================================================
#  批量下载
# =====================================================================
function Invoke-DownloadPlan {
    param([object[]]$Files, [int]$BatchSize = 48)

    $need = New-Object System.Collections.ArrayList
    foreach ($f in $Files) {
        $abs = Join-Path $script:GameDir $f.path.Replace('/', '\')
        if (-not (Test-Path -LiteralPath $abs)) { [void]$need.Add($f); continue }
        if ($f.size -gt 0 -and (Get-Item -LiteralPath $abs).Length -ne [long]$f.size) { [void]$need.Add($f) }
    }
    $total = $need.Count
    if ($total -eq 0) { return }

    Write-Log ("需要下载 {0} 个文件" -f $total)

    Add-Type -AssemblyName System.Net.Http
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.MaxConnectionsPerServer = 32
    $client  = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromSeconds(600)

    $done  = 0
    $fails = New-Object System.Collections.ArrayList

    try {
        for ($i = 0; $i -lt $total; $i += $BatchSize) {
            $end   = [Math]::Min($i + $BatchSize - 1, $total - 1)
            $batch = @($need[$i..$end])
            $tasks = @()
            foreach ($f in $batch) {
                $t = $client.GetByteArrayAsync($f.url)
                $tasks += [pscustomobject]@{ Task = $t; File = $f }
            }
            foreach ($item in $tasks) {
                try {
                    $item.Task.Wait()
                    $bytes = $item.Task.Result
                    if ($item.File.sha1 -and (Get-BytesSha1 $bytes) -ne $item.File.sha1) {
                        throw 'SHA1 不匹配'
                    }
                    $abs = Join-Path $script:GameDir $item.File.path.Replace('/', '\')
                    Ensure-Directory (Split-Path -Parent $abs)
                    [System.IO.File]::WriteAllBytes($abs, $bytes)
                    $done++
                } catch {
                    [void]$fails.Add($item.File)
                }
            }
            Show-DownloadProgress -Done ($done + $fails.Count) -Total $total
        }
    } finally {
        $client.Dispose()
    }

    foreach ($f in $fails) {
        $abs = Join-Path $script:GameDir $f.path.Replace('/', '\')
        Save-RemoteFile -Url $f.url -Destination $abs -Sha1 $f.sha1 -Size $f.size
        $done++
        Show-DownloadProgress -Done $done -Total $total
    }
    Write-Log ("资源下载完成：{0} 个文件" -f $total) 'OK'
}

# =====================================================================
#  安装清单（第二次启动只靠它做离线校验）
# =====================================================================
function Get-InstallManifestPath { return (Join-Path $script:StateDir 'install-manifest.json') }

function Save-InstallManifest {
    param($Plan)
    Ensure-Directory $script:StateDir
    $obj = [ordered]@{
        schema    = 1
        created   = (Get-Date).ToString('o')
        version   = $Plan.versionId
        assetIndex = $Plan.assetIndex
        files     = $Plan.files
    }
    $json = $obj | ConvertTo-Json -Depth 6 -Compress
    Set-Content -LiteralPath (Get-InstallManifestPath) -Value $json -Encoding UTF8
}

function Read-InstallManifest {
    $p = Get-InstallManifestPath
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    try { return (Read-JsonFile $p) } catch { return $null }
}

# 返回 @{ Ok=$bool; Missing=@(); Corrupt=@() }
function Test-InstallIntegrity {
    param($Manifest, [bool]$Deep)

    $missing = New-Object System.Collections.ArrayList
    $corrupt = New-Object System.Collections.ArrayList
    $checked = 0
    $rootPrefix = $script:GameDir.TrimEnd('\') + '\'

    foreach ($f in @($Manifest.files)) {
        $abs = $rootPrefix + $f.path.Replace('/', '\')
        if (-not [System.IO.File]::Exists($abs)) { [void]$missing.Add($f); continue }
        $info = New-Object System.IO.FileInfo $abs
        if ($f.size -gt 0 -and $info.Length -ne [long]$f.size) { [void]$corrupt.Add($f); continue }
        if ($Deep -and $f.sha1) {
            if ((Get-FileSha1 $abs) -ne $f.sha1) { [void]$corrupt.Add($f) }
        }
        $checked++
        if (($checked % 500) -eq 0) { Write-Host ("    已校验 {0}/{1}" -f $checked, @($Manifest.files).Count) -ForegroundColor DarkGray }
    }
    return [pscustomobject]@{
        Ok      = (($missing.Count + $corrupt.Count) -eq 0)
        Missing = $missing.ToArray()
        Corrupt = $corrupt.ToArray()
        Checked = $checked
    }
}

# =====================================================================
#  Mesa3D 软件渲染（无显卡时用 CPU 当 GPU）
# =====================================================================
function Get-GpuInfo {
    try {
        $cards = @(Get-CimInstance -ClassName Win32_VideoController -ErrorAction Stop)
        return ($cards | ForEach-Object { $_.Name }) -join ' / '
    } catch { return '' }
}

function Test-NeedSoftwareGl {
    if ($null -ne $script:NeedSoftGlCache) { return $script:NeedSoftGlCache }

    $mode = (Get-Cfg 'software_gl' 'auto').ToLowerInvariant()
    if ($mode -eq 'always' -or $mode -eq '1' -or $mode -eq 'true') { $script:NeedSoftGlCache = $true; return $true }
    if ($mode -eq 'never' -or $mode -eq '0' -or $mode -eq 'false') { $script:NeedSoftGlCache = $false; return $false }

    # 白名单判定：只有探测到真正的桌面/独显厂商才认「有显卡」。
    # 服务器 BMC（ASPEED/AST2500）、Microsoft Basic Display、Hyper-V/VMware/QXL 虚拟显卡
    # 都只有 OpenGL 1.1，跑不了 MC，必须走 Mesa。
    $gpu = Get-GpuInfo
    if (-not $gpu) { $script:NeedSoftGlCache = $true; return $true }

    $real = $false
    foreach ($g in ($gpu -split ' / ')) {
        if ($g -match 'NVIDIA|GeForce|Quadro|RTX|GTX|Radeon|Advanced Micro Devices|AMD [A-Z]|Intel\(R\)|Intel Corporation|Intel Graphics|Arc\(TM\)') {
            $real = $true
        }
    }
    $script:NeedSoftGlCache = (-not $real)
    return $script:NeedSoftGlCache
}

function Install-MesaSoftwareGl {
    param([string]$JdkDir)
    $binDir = Join-Path $JdkDir 'bin'
    $marker = Join-Path $script:StateDir 'mesa.done'
    $openGlTarget = Join-Path $binDir 'opengl32.dll'

    if (Test-Path -LiteralPath $marker) {
        if (Test-Path -LiteralPath $openGlTarget) {
            Write-Log "Mesa 软件渲染已就位：$binDir" 'OK'
            return $true
        }
    }
    if (-not (Test-NeedSoftwareGl)) {
        Write-Log '检测到可用显卡，跳过 Mesa 软件渲染。' 'OK'
        return $false
    }
    if ($DryRun) { return $true }

    Write-Step '第 4 步 / 安装 Mesa3D 软件渲染（把 CPU 当虚拟 GPU）'
    Write-Log "当前显示适配器：$(Get-GpuInfo)"

    $sevenZip = $null
    foreach ($cand in @("$env:ProgramFiles\7-Zip\7z.exe", "${env:ProgramFiles(x86)}\7-Zip\7z.exe")) {
        if (Test-Path -LiteralPath $cand) { $sevenZip = $cand; break }
    }

    $api = $null
    try {
        $api = Invoke-RestMethod -Uri $script:MesaApiUrl -UseBasicParsing -TimeoutSec 120 -Headers @{ 'User-Agent' = 'mc-launcher' }
    } catch {
        throw "获取 Mesa 版本信息失败：$($_.Exception.Message)`n可以手动下载 https://github.com/pal1000/mesa-dist-win/releases 里的 x64 版 opengl32.dll 放到：$binDir"
    }

    $asset = @($api.assets | Where-Object { $_.name -match 'release-msvc\.7z$' }) | Select-Object -First 1
    if (-not $asset) {
        $asset = @($api.assets | Where-Object { $_.name -match '\.7z$' }) | Select-Object -First 1
    }
    if (-not $asset) { throw 'Mesa 发布页里没找到 .7z 包，请手动安装' }

    $archive = Join-Path $env:TEMP ('mesa_' + [guid]::NewGuid().ToString('N') + '.7z')
    Write-Log "下载：$($asset.name)"
    Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $archive -UseBasicParsing -TimeoutSec 1800 -Headers @{ 'User-Agent' = 'mc-launcher' }

    $outDir = Join-Path $env:TEMP ('mesa_' + [guid]::NewGuid().ToString('N'))
    Ensure-Directory $outDir

    $extracted = $false
    if ($sevenZip) {
        & $sevenZip 'x' $archive ('-o' + $outDir) '-y' | Out-Null
        $extracted = $true
    } else {
        # Win10 1803+ 自带的 bsdtar 能解 7z
        $tar = Join-Path $env:SystemRoot 'System32\tar.exe'
        if (Test-Path -LiteralPath $tar) {
            try { & $tar '-xf' $archive '-C' $outDir; if ($LASTEXITCODE -eq 0) { $extracted = $true } } catch { }
        }
    }
    if (-not $extracted) {
        throw "无法解压 Mesa 包（$archive）。请安装 7-Zip 后重试，或手动把 x64\opengl32.dll 等 dll 复制到：$binDir"
    }

    $x64 = Join-Path $outDir 'x64'
    if (-not (Test-Path -LiteralPath $x64)) {
        $cand = Get-ChildItem -LiteralPath $outDir -Directory -Recurse -Filter 'x64' | Select-Object -First 1
        if ($cand) { $x64 = $cand.FullName }
    }
    if (-not (Test-Path -LiteralPath $x64)) { throw 'Mesa 包里没有 x64 目录' }

    $copied = 0
    foreach ($dll in (Get-ChildItem -LiteralPath $x64 -Filter '*.dll')) {
        Copy-Item -LiteralPath $dll.FullName -Destination (Join-Path $binDir $dll.Name) -Force
        $copied++
    }
    if ($copied -eq 0) { throw 'Mesa x64 目录里没有 dll' }

    Set-Content -LiteralPath $marker -Value (Get-Date).ToString('o') -Encoding UTF8
    Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $outDir -Recurse -Force -ErrorAction SilentlyContinue

    Write-Log "已把 $copied 个 Mesa DLL 放进 $binDir（llvmpipe 软件渲染）" 'OK'
    return $true
}

# =====================================================================
#  OptiFine
# =====================================================================
function Get-OptiFineJarPath {
    $dir = Join-Path $script:GameDir 'optifine'
    return (Join-Path $dir (Get-Cfg 'optifine_file' 'preview_OptiFine_26.1.2_HD_U_K1_pre2.jar'))
}

function Save-OptiFineJar {
    $dest = Get-OptiFineJarPath
    if ((Test-Path -LiteralPath $dest) -and (Get-Item -LiteralPath $dest).Length -gt 500KB) {
        Write-Log "OptiFine 安装包已存在：$dest" 'OK'
        return $dest
    }
    if ($DryRun) { return $dest }

    Write-Step '第 3 步 / 下载 OptiFine（官方源 optifine.net）'
    $fileName = Split-Path -Leaf $dest
    Ensure-Directory (Split-Path -Parent $dest)

    $session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
    $tmp = "$dest.part"

    try {
        # 官方下载链路：downloads 页 -> adloadx（广告中间页）-> downloadx 才给 jar。
        # 令牌 x 每次会话不同，必须从页面里现取，不能写死。
        $page = Invoke-WebRequest -Uri 'https://optifine.net/downloads' -UseBasicParsing -WebSession $session -TimeoutSec 120
        $escaped = [regex]::Escape($fileName)
        $m = [regex]::Match($page.Content, 'adloadx\?f=' + $escaped + '(?:&amp;|&)x=([A-Za-z0-9]+)')
        if (-not $m.Success) {
            $m = [regex]::Match($page.Content, 'adloadx\?f=' + $escaped)
        }
        if (-not $m.Success) { throw "下载页里找不到 $fileName（可能已被官方下架）" }

        $x = ''
        if ($m.Groups.Count -gt 1) { $x = $m.Groups[1].Value }
        $adUrl = "https://optifine.net/adloadx?f=$fileName"
        if ($x) { $adUrl += "&x=$x" }

        $dlUrl = $null
        try {
            $adResp = Invoke-WebRequest -Uri $adUrl -UseBasicParsing -WebSession $session -TimeoutSec 120 -MaximumRedirection 5 -Headers @{ 'Referer' = 'https://optifine.net/downloads' }
            # 中间页里找真正的 downloadx 链接（不能写死令牌）
            $dm = [regex]::Match($adResp.Content, 'downloadx\?f=' + $escaped + '(?:&amp;|&)x=([A-Za-z0-9]+)')
            if ($dm.Success) {
                $dlUrl = "https://optifine.net/downloadx?f=$fileName&x=" + $dm.Groups[1].Value
            } else {
                $dm2 = [regex]::Match($adResp.Content, '(?:href|src|action)\s*=\s*["'']([^"'']*downloadx[^"'']*)["'']')
                if ($dm2.Success) {
                    $u = $dm2.Groups[1].Value -replace '&amp;', '&'
                    if ($u -match '^https?://') { $dlUrl = $u }
                    elseif ($u.StartsWith('/')) { $dlUrl = 'https://optifine.net' + $u }
                    else { $dlUrl = 'https://optifine.net/' + $u }
                }
            }
        } catch {
            Write-Log "adloadx 跳转失败，改用直连尝试：$($_.Exception.Message)" 'WARN'
        }

        if (-not $dlUrl) {
            $dlUrl = "https://optifine.net/downloadx?f=$fileName"
            if ($x) { $dlUrl += "&x=$x" }
        }

        Write-Log "OptiFine 下载地址：$dlUrl"
        Invoke-WebRequest -Uri $dlUrl -OutFile $tmp -UseBasicParsing -WebSession $session -TimeoutSec 900 -Headers @{ 'Referer' = 'https://optifine.net/downloads' }

        $bytes = [System.IO.File]::ReadAllBytes($tmp)
        if ($bytes.Length -lt 200000 -or $bytes[0] -ne 0x50 -or $bytes[1] -ne 0x4B) {
            throw '服务器返回的是广告页而不是 jar（OptiFine 把下载链在广告后面，脚本不保证能绕过）'
        }
        Move-Item -LiteralPath $tmp -Destination $dest -Force
        Write-Log "OptiFine 下载完成：$dest" 'OK'
    } catch {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        throw "OptiFine 下载失败：$($_.Exception.Message)`n请手动从 https://optifine.net/downloads 下载 $fileName`n放到：$dest 后重新运行。"
    }
    return $dest
}

function Get-InstalledOptiFineVersion {
    param([string]$McVersion)
    $vd = Join-Path $script:GameDir 'versions'
    if (-not (Test-Path -LiteralPath $vd)) { return $null }
    $hit = Get-ChildItem -LiteralPath $vd -Directory |
        Where-Object { $_.Name -match 'OptiFine' -and $_.Name -match [regex]::Escape($McVersion) } |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
    if ($hit) { return $hit.Name }
    return $null
}

function New-LauncherProfilesFile {
    $p = Join-Path $script:GameDir 'launcher_profiles.json'
    if (Test-Path -LiteralPath $p) { return }
    $json = @'
{"profiles":{},"settings":{"enableSnapshots":false,"enableAdvanced":false},"version":3}
'@
    Set-Content -LiteralPath $p -Value $json -Encoding UTF8
}

# OptiFine 官方安装器没有静默参数，只能弹 GUI 点一次 Install。
# 这里负责：准备好目录 -> 拉起安装器 -> 轮询等待 -> 自动接着启动。
function Install-OptiFineProfile {
    param([string]$JdkDir, [string]$McVersion)

    $existing = Get-InstalledOptiFineVersion $McVersion
    if ($existing -and -not $ReinstallOptiFine) {
        Write-Log "OptiFine 已安装：$existing" 'OK'
        return $existing
    }
    if ($DryRun) { return $null }

    $jar = Get-OptiFineJarPath
    if (-not (Test-Path -LiteralPath $jar)) { throw "OptiFine 安装包不存在：$jar" }

    Write-Step '第 5 步 / 安装 OptiFine（这一步需要你点一次按钮）'
    New-LauncherProfilesFile

    # 安装器默认往 %APPDATA%\.minecraft 装；若该目录不存在，用目录联接把它指向本目录，
    # 这样点 Install 就会装到我们这边，不需要你手动改路径。
    $defaultMc = Join-Path $env:APPDATA '.minecraft'
    $junctionMade = $false
    if (-not (Test-Path -LiteralPath $defaultMc)) {
        try {
            New-Item -ItemType Junction -Path $defaultMc -Target $script:GameDir -ErrorAction Stop | Out-Null
            $junctionMade = $true
            Write-Log "已临时把 $defaultMc 联接指向 $script:GameDir"
        } catch {
            Write-Log "创建目录联接失败（$($_.Exception.Message)），将需要你手动填写路径" 'WARN'
        }
    }

    $javaW = Join-Path $JdkDir 'bin\javaw.exe'
    Write-Host ''
    Write-Host '  ------------------------------------------------------------' -ForegroundColor Yellow
    Write-Host '   OptiFine 安装器即将打开，请在弹出的窗口里：' -ForegroundColor Yellow
    Write-Host '     1) 确认 "Minecraft directory" 指向：' -ForegroundColor Yellow
    Write-Host "        $script:GameDir" -ForegroundColor White
    Write-Host '     2) 点 Install' -ForegroundColor Yellow
    Write-Host '   装好后本窗口会自动继续，无需手动操作。' -ForegroundColor Yellow
    Write-Host '  ------------------------------------------------------------' -ForegroundColor Yellow
    Write-Host ''

    $proc = Start-Process -FilePath $javaW -ArgumentList @('-jar', ('"' + $jar + '"')) -PassThru

    $deadline = (Get-Date).AddMinutes(20)
    $found = $null
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        $found = Get-InstalledOptiFineVersion $McVersion
        if ($found) { break }
        if ($proc.HasExited) {
            Start-Sleep -Seconds 2
            $found = Get-InstalledOptiFineVersion $McVersion
            break
        }
    }

    if ($junctionMade) {
        try { (Get-Item -LiteralPath $defaultMc -Force).Delete() } catch { }
    }

    # 万一安装器装到了别处（%APPDATA%\.minecraft 本来就存在的情况），把结果搬回来
    if (-not $found) {
        $other = Join-Path $defaultMc 'versions'
        if (Test-Path -LiteralPath $other) {
            $hit = Get-ChildItem -LiteralPath $other -Directory |
                Where-Object { $_.Name -match 'OptiFine' -and $_.Name -match [regex]::Escape($McVersion) } |
                Select-Object -First 1
            if ($hit) {
                $dst = Join-Path $script:GameDir ('versions\' + $hit.Name)
                Copy-Item -LiteralPath $hit.FullName -Destination $dst -Recurse -Force
                $libSrc = Join-Path $defaultMc 'libraries\optifine'
                if (Test-Path -LiteralPath $libSrc) {
                    $libDst = Join-Path $script:GameDir 'libraries\optifine'
                    Ensure-Directory (Split-Path -Parent $libDst)
                    Copy-Item -LiteralPath $libSrc -Destination $libDst -Recurse -Force
                }
                $found = $hit.Name
                Write-Log "已从 $defaultMc 把 OptiFine 安装结果复制过来：$found" 'WARN'
            }
        }
    }

    if (-not $found) {
        Write-Log '没有检测到 OptiFine 安装结果（可能你点了 Cancel 或超时）。本次先启动原版。' 'WARN'
        return $null
    }

    Write-Log "OptiFine 安装成功：$found" 'OK'
    return $found
}

# =====================================================================
#  版本解析（处理 inheritsFrom，OptiFine 装的版本要用）
# =====================================================================
function Resolve-VersionChain {
    param([string]$VersionId)
    $chain = New-Object System.Collections.ArrayList
    $cur = $VersionId
    for ($i = 0; $i -lt 8; $i++) {
        $p = Join-Path $script:GameDir ("versions\$cur\$cur.json")
        if (-not (Test-Path -LiteralPath $p)) {
            if ($i -eq 0) { throw "版本文件不存在：$p" }
            break
        }
        $j = Read-JsonFile $p
        [void]$chain.Add([pscustomobject]@{ id = $cur; json = $j })
        if ($j.PSObject.Properties['inheritsFrom'] -and $j.inheritsFrom) { $cur = [string]$j.inheritsFrom } else { break }
    }
    return $chain.ToArray()
}

function Build-Classpath {
    param([object[]]$Chain)

    # 父 -> 子 合并，子覆盖父
    $libs = New-Object System.Collections.ArrayList
    $mainClass = $null
    $assetIndex = $null
    $logConfigId = $null
    $jvmArgs = New-Object System.Collections.ArrayList
    $gameArgs = New-Object System.Collections.ArrayList
    $defaultUserJvm = $null

    for ($i = $Chain.Count - 1; $i -ge 0; $i--) {
        $j = $Chain[$i].json
        if ($j.PSObject.Properties['mainClass'] -and $j.mainClass) { $mainClass = [string]$j.mainClass }
        if ($j.PSObject.Properties['assetIndex'] -and $j.assetIndex) { $assetIndex = $j.assetIndex }
        if ($j.PSObject.Properties['logging'] -and $j.logging -and $j.logging.PSObject.Properties['client']) {
            $logConfigId = [string]$j.logging.client.file.id
        }
        if ($j.PSObject.Properties['arguments']) {
            if ($j.arguments.PSObject.Properties['jvm']) { foreach ($a in @($j.arguments.jvm)) { [void]$jvmArgs.Add($a) } }
            if ($j.arguments.PSObject.Properties['game']) { foreach ($a in @($j.arguments.game)) { [void]$gameArgs.Add($a) } }
            if ($j.arguments.PSObject.Properties['default-user-jvm']) { $defaultUserJvm = $j.arguments.'default-user-jvm' }
        }
        if ($j.PSObject.Properties['libraries']) { foreach ($l in @($j.libraries)) { [void]$libs.Add($l) } }
    }

    # 游戏主 jar
    $jarId = $null
    foreach ($c in $Chain) {
        $j = $c.json
        if ($j.PSObject.Properties['jar'] -and $j.jar) { $jarId = [string]$j.jar; break }
        if (Test-Path -LiteralPath (Join-Path $script:GameDir ("versions\$($c.id)\$($c.id).jar"))) { $jarId = $c.id; break }
    }
    if (-not $jarId) { $jarId = $Chain[$Chain.Count - 1].id }

    $cp = New-Object System.Collections.ArrayList
    $nativesJars = New-Object System.Collections.ArrayList
    $missing = New-Object System.Collections.ArrayList
    foreach ($lib in $libs) {
        if (-not (Test-LibraryAllowed $lib)) { continue }

        $relPath = $null
        if ($lib.PSObject.Properties['downloads'] -and $lib.downloads.PSObject.Properties['artifact']) {
            $art = $lib.downloads.artifact
            if ($art.PSObject.Properties['path'] -and $art.path) { $relPath = [string]$art.path }
        }
        if (-not $relPath) { $relPath = Get-MavenRelativePath ([string]$lib.name) }
        if (-not $relPath) { continue }

        $abs = Join-Path $script:GameDir ('libraries\' + $relPath.Replace('/', '\'))
        if (-not (Test-Path -LiteralPath $abs)) {
            [void]$missing.Add($abs)
            continue
        }
        [void]$cp.Add($abs)
        if ([string]$lib.name -match ':natives-') { [void]$nativesJars.Add($abs) }
    }
    $gameJar = Join-Path $script:GameDir ("versions\$jarId\$jarId.jar")
    if (-not (Test-Path -LiteralPath $gameJar)) { [void]$missing.Add($gameJar) }
    [void]$cp.Add($gameJar)

    return [pscustomobject]@{
        MainClass     = $mainClass
        Classpath     = $cp.ToArray()
        NativesJars   = $nativesJars.ToArray()
        Missing       = $missing.ToArray()
        AssetIndex    = $assetIndex
        LogConfigId   = $logConfigId
        JvmArgs       = $jvmArgs.ToArray()
        GameArgs      = $gameArgs.ToArray()
        DefaultUserJvm = $defaultUserJvm
        JarId         = $jarId
    }
}

function Expand-NativeLibraries {
    param([object[]]$NativesJars, [string]$NativesDir)
    Ensure-Directory $NativesDir
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    foreach ($jar in $NativesJars) {
        try {
            $zip = [System.IO.Compression.ZipFile]::OpenRead($jar)
            try {
                foreach ($entry in $zip.Entries) {
                    if ($entry.Name -match '\.(dll|so|dylib)$') {
                        $target = Join-Path $NativesDir $entry.Name
                        [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $target, $true)
                    }
                }
            } finally { $zip.Dispose() }
        } catch {
            Write-Log "解压本地库失败（可忽略，LWJGL 会自行解压）：$jar" 'WARN'
        }
    }
}

# =====================================================================
#  离线 UUID（Java 版 OfflinePlayer 算法）
# =====================================================================
function Get-OfflineUuid {
    param([string]$Name)
    $md5 = [System.Security.Cryptography.MD5]::Create()
    try { $h = $md5.ComputeHash([System.Text.Encoding]::UTF8.GetBytes("OfflinePlayer:$Name")) }
    finally { $md5.Dispose() }
    $h[6] = [byte](($h[6] -band 0x0F) -bor 0x30)
    $h[8] = [byte](($h[8] -band 0x3F) -bor 0x80)
    $hex = [System.BitConverter]::ToString($h).Replace('-', '').ToLowerInvariant()
    return '{0}-{1}-{2}-{3}-{4}' -f $hex.Substring(0, 8), $hex.Substring(8, 4), $hex.Substring(12, 4), $hex.Substring(16, 4), $hex.Substring(20, 12)
}

# =====================================================================
#  启动
# =====================================================================
function ConvertTo-CommandLineArg {
    param([string]$Arg)
    if ($Arg -eq '') { return '""' }
    if ($Arg -match '[\s"]') {
        return '"' + ($Arg -replace '(\\*)"', '$1$1\"') + '"'
    }
    return $Arg
}

function Build-LaunchCommandLine {
    param([string]$VersionId, [string]$JdkDir)

    $chain = Resolve-VersionChain $VersionId
    $plan  = Build-Classpath $chain
    if ($plan.Missing.Count -gt 0) {
        $list = ($plan.Missing | Select-Object -First 5) -join "`n  "
        throw "启动所需的文件缺失（共 $($plan.Missing.Count) 个）：`n  $list`n请用 -ForceUpdate 重新运行修复。"
    }
    if (-not $plan.MainClass) { throw '版本 JSON 里没有 mainClass' }

    $nativesDir = Join-Path $script:GameDir 'natives'
    Expand-NativeLibraries -NativesJars $plan.NativesJars -NativesDir $nativesDir

    $userName = Get-Cfg 'username' 'Steve'
    $vars = @{
        'auth_player_name'  = $userName
        'auth_uuid'         = (Get-OfflineUuid $userName)
        'auth_access_token' = '0'
        'clientid'          = ''
        'auth_xuid'         = ''
        'user_type'         = 'legacy'
        'version_name'      = $VersionId
        'version_type'      = 'release'
        'game_directory'    = $script:GameDir
        'assets_root'       = (Join-Path $script:GameDir 'assets')
        'assets_index_name' = [string]$plan.AssetIndex.id
        'natives_directory' = $nativesDir
        'launcher_name'     = 'mc-launcher'
        'launcher_version'  = $script:AppVersion
        'classpath'         = ($plan.Classpath -join ';')
        'classpath_separator' = ';'
        'library_directory' = (Join-Path $script:GameDir 'libraries')
    }

    $argv = New-Object System.Collections.ArrayList

    # 1) 用户自定义 JVM 参数
    $extra = (Get-Cfg 'java_extra_args' '').Trim()
    if ($extra) { foreach ($t in ($extra -split '\s+')) { if ($t) { [void]$argv.Add($t) } } }

    # 2) 官方 default-user-jvm（内存 / GC），内存量按配置覆盖
    if ($plan.DefaultUserJvm) {
        $du = Expand-ArgumentList -List $plan.DefaultUserJvm -Variables $vars
        $minMb = [int](Get-Cfg 'min_memory_mb' '2048')
        $maxMb = [int](Get-Cfg 'max_memory_mb' '4096')
        foreach ($a in $du) {
            if ($a -match '^-Xm[sx]') { continue }
            [void]$argv.Add($a)
        }
        [void]$argv.Add("-Xms${minMb}M")
        [void]$argv.Add("-Xmx${maxMb}M")
    }

    # 3) 版本 JSON 的 jvm 参数
    foreach ($a in (Expand-ArgumentList -List $plan.JvmArgs -Variables $vars)) { [void]$argv.Add($a) }

    # 4) 日志配置
    if ($plan.LogConfigId) {
        $logCfg = Join-Path $script:GameDir ("assets\log_configs\$($plan.LogConfigId)")
        if (Test-Path -LiteralPath $logCfg) {
            [void]$argv.Add("-Dlog4j.configurationFile=$logCfg")
        }
    }

    # 5) 主类 + 游戏参数
    [void]$argv.Add($plan.MainClass)
    foreach ($a in (Expand-ArgumentList -List $plan.GameArgs -Variables $vars)) { [void]$argv.Add($a) }

    $gameExtra = (Get-Cfg 'game_extra_args' '').Trim()
    if ($gameExtra) { foreach ($t in ($gameExtra -split '\s+')) { if ($t) { [void]$argv.Add($t) } } }

    $exe = Join-Path $JdkDir 'bin\javaw.exe'
    if (Get-CfgBool 'keep_console' $false) { $exe = Join-Path $JdkDir 'bin\java.exe' }

    $cmd = ($argv | ForEach-Object { ConvertTo-CommandLineArg $_ }) -join ' '
    return [pscustomobject]@{
        Exe       = $exe
        Arguments = $cmd
        WorkingDir = $script:GameDir
        NativesDir = $nativesDir
        JavaHome   = $JdkDir
    }
}

function Start-Game {
    param($Launch)

    $envs = @{}
    if (Test-NeedSoftwareGl) {
        $envs['GALLIUM_DRIVER'] = Get-Cfg 'mesa_driver' 'llvmpipe'
        $envs['LIBGL_ALWAYS_SOFTWARE'] = '1'
        $override = Get-Cfg 'mesa_gl_version' ''
        if ($override) { $envs['MESA_GL_VERSION_OVERRIDE'] = $override }
    }

    if ($DryRun) {
        Write-Host ''
        Write-Host '--- 启动命令行（DryRun，不执行）---' -ForegroundColor Cyan
        Write-Host ("工作目录: " + $Launch.WorkingDir)
        foreach ($k in $envs.Keys) { Write-Host ("env {0}={1}" -f $k, $envs[$k]) }
        Write-Host ($Launch.Exe + ' ' + $Launch.Arguments)
        Write-Host '-----------------------------------' -ForegroundColor Cyan
        return 0
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName         = $Launch.Exe
    $psi.Arguments        = $Launch.Arguments
    $psi.WorkingDirectory = $Launch.WorkingDir
    $psi.UseShellExecute  = $false
    foreach ($k in $envs.Keys) { $psi.EnvironmentVariables[$k] = $envs[$k] }

    Write-Log "启动：$($Launch.Exe)" 'OK'
    $proc = [System.Diagnostics.Process]::Start($psi)
    return $proc
}

# =====================================================================
#  自检
# =====================================================================
function Invoke-SelfTest {
    Write-Host '=== 自检 ===' -ForegroundColor Cyan
    $script:SelfTestFailed = $false
    $script:NeedSoftGlCache = $null

    $fixture = @'
{
  "id": "26.1.2", "mainClass": "net.minecraft.client.main.Main",
  "assetIndex": { "id": "30", "sha1": "x", "size": 1, "url": "https://example/30.json" },
  "arguments": {
    "default-user-jvm": [ {"value": ["-Xms2G","-Xmx4G"]}, {"rules":[{"action":"allow","os":{"name":"windows","versionRange":{"min":"10.0.17134"}}}],"value":["-XX:+UseZGC"]} ],
    "jvm": [ "-Djava.library.path=${natives_directory}", {"rules":[{"action":"allow","os":{"name":"windows"}}],"value":"-XX:HeapDumpPath=x"}, {"rules":[{"action":"allow","os":{"name":"osx"}}],"value":["-XstartOnFirstThread"]}, "-cp", "${classpath}" ],
    "game": [ "--username", "${auth_player_name}", {"rules":[{"action":"allow","features":{"is_demo_user":true}}],"value":"--demo"} ]
  },
  "libraries": [
    {"name":"org.lwjgl:lwjgl:3.4.1","downloads":{"artifact":{"path":"org/lwjgl/lwjgl/3.4.1/lwjgl-3.4.1.jar","url":"https://example/a.jar","sha1":"s","size":1}}},
    {"name":"org.lwjgl:lwjgl:3.4.1:natives-windows","downloads":{"artifact":{"path":"org/lwjgl/lwjgl/3.4.1/lwjgl-3.4.1-natives-windows.jar","url":"https://example/b.jar","sha1":"s","size":1}},"rules":[{"action":"allow","os":{"name":"windows"}}]},
    {"name":"org.lwjgl:lwjgl:3.4.1:natives-windows-x86","downloads":{"artifact":{"path":"org/lwjgl/lwjgl/3.4.1/lwjgl-3.4.1-natives-windows-x86.jar","url":"https://example/c.jar","sha1":"s","size":1}},"rules":[{"action":"allow","os":{"name":"windows"}}]},
    {"name":"org.lwjgl:lwjgl:3.4.1:natives-linux","downloads":{"artifact":{"path":"org/lwjgl/lwjgl/3.4.1/lwjgl-3.4.1-natives-linux.jar","url":"https://example/d.jar","sha1":"s","size":1}},"rules":[{"action":"allow","os":{"name":"linux"}}]}
  ]
}
'@
    $j = $fixture | ConvertFrom-Json

    $ok = $true
    function Check([string]$Name, [bool]$Cond) {
        if ($Cond) { Write-Host ("  [PASS] " + $Name) -ForegroundColor Green }
        else { Write-Host ("  [FAIL] " + $Name) -ForegroundColor Red; $script:SelfTestFailed = $true }
    }

    $script:Arch = 'x86_64'

    $libs = @($j.libraries | Where-Object { Test-LibraryAllowed $_ })
    Check '依赖过滤：Linux 变体被排除' (-not ($libs.name -match 'natives-linux'))
    Check '依赖过滤：x86 变体被排除'   (-not ($libs.name -match 'natives-windows-x86'))
    Check '依赖过滤：x64 变体保留'      ([bool]($libs.name -match 'natives-windows$'))

    $vars = @{ 'natives_directory' = 'C:\n'; 'classpath' = 'a.jar;b.jar' }
    $jvm = Expand-ArgumentList -List $j.arguments.jvm -Variables $vars
    Check 'macOS 专属参数被排除' (-not ($jvm -contains '-XstartOnFirstThread'))
    Check 'Windows 专属参数保留' ([bool]($jvm -match 'HeapDumpPath')) 
    Check '占位符替换生效'       ($jvm -contains '-Djava.library.path=C:\n')
    Check 'classpath 替换生效'   ($jvm -contains 'a.jar;b.jar')

    $gv = @{ 'auth_player_name' = 'Steve' }
    $game = Expand-ArgumentList -List $j.arguments.game -Variables $gv
    Check 'demo 参数被排除' ($game -notcontains '--demo')
    Check '游戏参数替换'    ($game -contains 'Steve')

    $du = Expand-ArgumentList -List $j.arguments.'default-user-jvm' -Variables @{}
    Check 'default-user-jvm 解析' (($du -contains '-Xmx4G') -and ($du -contains '-XX:+UseZGC'))

    $uuid = Get-OfflineUuid 'Notch'
    Check '离线 UUID 算法' ($uuid -eq 'b50ad385-829d-3141-a216-7e7d7539ba7f')

    $q = ConvertTo-CommandLineArg 'C:\Program Files\x.jar'
    Check '带空格参数加引号' ($q -eq '"C:\Program Files\x.jar"')

    if ($script:SelfTestFailed) { Write-Host '=== 自检失败 ===' -ForegroundColor Red; return 1 }
    Write-Host '=== 自检全部通过 ===' -ForegroundColor Green
    return 0
}

# =====================================================================
#  主流程
# =====================================================================
function Main {
    Write-Host ''
    Write-Host '  Minecraft Java 26.1.2' -ForegroundColor White
    Write-Host ("  " + $script:AppName + " v" + $script:AppVersion) -ForegroundColor DarkGray
    Write-Host ''

    if ($env:PROCESSOR_ARCHITEW6432) {
        $archRaw = $env:PROCESSOR_ARCHITEW6432
    } else {
        $archRaw = $env:PROCESSOR_ARCHITECTURE
    }
    switch ($archRaw) {
        'AMD64' { $script:Arch = 'x86_64' }
        'ARM64' { $script:Arch = 'arm64' }
        'x86'   { $script:Arch = 'x86' }
        default { $script:Arch = 'x86_64' }
    }

    $script:Config = Read-IniFile (Join-Path $script:Root 'config.ini')
    $script:GameDir = Resolve-FullPath (Get-Cfg 'minecraft_dir' '.minecraft')
    Ensure-Directory $script:StateDir
    Ensure-Directory $script:LogDir
    Ensure-Directory $script:GameDir
    $script:LogFile = Join-Path $script:LogDir ('launcher-' + (Get-Date -Format 'yyyyMMdd') + '.log')

    $mcVersion = Get-Cfg 'mc_version' '26.1.2'
    Write-Log "游戏目录：$script:GameDir"
    Write-Log "目标版本：$mcVersion   CPU 架构：$($script:Arch)"

    # ---- 已装过？走「只校验 + 启动」快路径 ----
    $manifest = Read-InstallManifest
    $needInstall = $ForceUpdate -or ($null -eq $manifest) -or ($manifest.version -ne $mcVersion)

    if (-not $needInstall) {
        Write-Step '第 2 步 / 完整性校验（离线，不联网）'
        $res = Test-InstallIntegrity -Manifest $manifest -Deep:$DeepVerify
        if ($res.Ok) {
            Write-Log ("校验通过：{0} 个文件一致{1}" -f $res.Checked, $(if ($DeepVerify) { '（含 SHA1）' } else { '' })) 'OK'
        } else {
            Write-Log ("发现 {0} 个缺失、{1} 个损坏，开始修复……" -f $res.Missing.Count, $res.Corrupt.Count) 'WARN'
            $plan = Get-VanillaPlan -VersionId $mcVersion
            Invoke-DownloadPlan -Files $plan.files
            Save-InstallManifest -Plan $plan
            Write-Log '修复完成' 'OK'
        }
    } else {
        # ---- 首次安装 ----
        $jdkDir = Install-Jdk
        Write-Step '第 2 步 / 下载原版 Minecraft 26.1.2（官方 piston-meta / piston-data）'
        $plan = Get-VanillaPlan -VersionId $mcVersion
        Write-Log ("需要 {0} 个文件，其中资源对象来自 resources.download.minecraft.net" -f $plan.files.Count)
        Invoke-DownloadPlan -Files $plan.files
        Save-InstallManifest -Plan $plan
        Write-Log '原版安装完成' 'OK'
    }

    $jdkDir = Install-Jdk
    if (-not $needInstall) { Write-Step '第 3 步 / 检查 OptiFine 与运行环境' }

    $null = Install-MesaSoftwareGl -JdkDir $jdkDir

    # ---- OptiFine：可选，且任何失败都不影响启动原版 ----
    $useOptiFine = (-not $SkipOptiFine) -and (Get-CfgBool 'use_optifine' $false)
    $optiVersion = $null

    if (-not $useOptiFine) {
        Write-Log 'OptiFine 未启用（config.ini 里 use_optifine = false），直接启动原版。'
    } else {
        try {
            if (-not (Test-Path -LiteralPath (Get-OptiFineJarPath))) { $null = Save-OptiFineJar }
            if ($needInstall -or $ReinstallOptiFine) {
                $optiVersion = Install-OptiFineProfile -JdkDir $jdkDir -McVersion $mcVersion
            } else {
                $optiVersion = Get-InstalledOptiFineVersion $mcVersion
                if (-not $optiVersion) {
                    Write-Log '没有检测到 OptiFine 安装，开始安装……' 'WARN'
                    $optiVersion = Install-OptiFineProfile -JdkDir $jdkDir -McVersion $mcVersion
                } else {
                    Write-Log "OptiFine 已安装：$optiVersion" 'OK'
                }
            }
        } catch {
            Write-Log ("OptiFine 环节失败，已跳过：{0}" -f $_.Exception.Message) 'WARN'
            $optiVersion = $null
        }
        if (-not $optiVersion) {
            Write-Log '本次以原版 26.1.2 启动。想以后再试 OptiFine，把 config.ini 的 use_optifine 改回 true。' 'WARN'
        }
    }

    $launchVersion = $mcVersion
    if ($optiVersion) { $launchVersion = $optiVersion }

    Write-Step ("第 6 步 / 启动（" + $launchVersion + "）")
    $launch = Build-LaunchCommandLine -VersionId $launchVersion -JdkDir $jdkDir

    if ($CheckOnly) {
        Write-Log '资源校验通过（-CheckOnly 指定只校验），文件齐全，可以启动。' 'OK'
        Write-Host ''
        Write-Host ('  将使用 Java：' + $launch.Exe) -ForegroundColor DarkGray
        Write-Host ('  工作目录    ：' + $launch.WorkingDir) -ForegroundColor DarkGray
        return
    }

    $proc = Start-Game -Launch $launch
    if ($DryRun) { return }

    if (Get-CfgBool 'wait_for_exit' $false) {
        Write-Log '等待游戏退出……（关闭游戏后本窗口才会结束）'
        $proc.WaitForExit()
        Write-Log ("游戏进程退出码：{0}" -f $proc.ExitCode) 'OK'
        if ($proc.ExitCode -ne 0) {
            Write-Log ("启动失败，请看日志：{0}" -f (Join-Path $script:GameDir 'logs\latest.log')) 'ERROR'
        }
    } else {
        Write-Log '已启动。若没看到窗口，请检查：是否在远程桌面会话里、日志 logs\latest.log。' 'OK'
        Write-Host ''
        Write-Host '  提示：无显卡时是 CPU 软渲染，1080p 大概只有几帧到十几帧，' -ForegroundColor DarkGray
        Write-Host '        F3 看显卡应该是 llvmpipe / Mesa。' -ForegroundColor DarkGray
    }
}

# =====================================================================
if ($SelfTest) {
    $code = Invoke-SelfTest
    exit $code
}

try {
    Main
} catch {
    Write-Log $_.Exception.Message 'ERROR'
    if ($_.ScriptStackTrace) { Write-Log $_.ScriptStackTrace 'ERROR' }
    Write-Host ''
    Write-Host '  运行失败，详见上面的错误信息。' -ForegroundColor Red
    exit 1
}
