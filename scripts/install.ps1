#Requires -RunAsAdministrator
<#
.SYNOPSIS
  下载 sing-box / wintun / nssm 到 C:\ProgramData\netlayer，供后续脚本使用。
.DESCRIPTION
  需要管理员权限（写入 ProgramData、安装服务都需要）。
  如果网络访问 GitHub / wintun.net 有困难，可先用浏览器下载三个包，再用 -OfflineDir 指向它们。
  离线包清单：
    sing-box-*-windows-amd64.zip   https://github.com/SagerNet/sing-box/releases
    wintun-0.14.1.zip              https://www.wintun.net/
    nssm-2.24.zip                  https://nssm.cc/download
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\scripts\install.ps1
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\scripts\install.ps1 -OfflineDir D:\downloads\netlayer
#>
param(
    [string]$Dir = 'C:\ProgramData\netlayer',
    [string]$Version = '',
    [string]$OfflineDir = ''
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Write-Step([string]$msg) { Write-Host "==> $msg" -ForegroundColor Cyan }
function Write-Ok([string]$msg)   { Write-Host "  OK  $msg" -ForegroundColor Green }
function Write-Warn2([string]$msg){ Write-Host "  !!  $msg" -ForegroundColor Yellow }

$bin     = Join-Path $Dir 'bin'
$rules   = Join-Path $Dir 'rulesets'
$logs    = Join-Path $Dir 'logs'
$backups = Join-Path $Dir 'backups'
foreach ($p in @($Dir, $bin, $rules, $logs, $backups)) {
    if (-not (Test-Path $p)) { New-Item -ItemType Directory -Path $p -Force | Out-Null }
}
$tmp = Join-Path $env:TEMP ('netlayer-install-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null

Add-Type -AssemblyName System.IO.Compression.FileSystem

function Expand-Zip([string]$zip, [string]$dest) {
    if (Test-Path $dest) { Remove-Item $dest -Recurse -Force }
    [System.IO.Compression.ZipFile]::ExtractToDirectory($zip, $dest)
}

function Save-File([string]$url, [string]$out) {
    Write-Host "      GET $url"
    try {
        Invoke-WebRequest -Uri $url -OutFile $out -UseBasicParsing -TimeoutSec 120
    } catch {
        throw "下载失败：$url`n$($_.Exception.Message)`n可以手动下载后用 -OfflineDir 安装。"
    }
    if (-not (Test-Path $out) -or (Get-Item $out).Length -lt 1024) { throw "下载的文件异常：$out" }
}

# ---------- 1. sing-box ----------
Write-Step '获取 sing-box'
$singboxExe = Join-Path $bin 'sing-box.exe'

if ($OfflineDir) {
    $offlineZip = Get-ChildItem $OfflineDir -Filter 'sing-box-*-windows-amd64.zip' -ErrorAction SilentlyContinue |
                  Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $offlineZip) { throw "在 $OfflineDir 里找不到 sing-box-*-windows-amd64.zip" }
    $zipPath = $offlineZip.FullName
    Write-Ok "使用离线包 $($offlineZip.Name)"
} else {
    $api = if ($Version) { "https://api.github.com/repos/SagerNet/sing-box/releases/tags/$Version" }
           else          { 'https://api.github.com/repos/SagerNet/sing-box/releases/latest' }
    $headers = @{ 'User-Agent' = 'singbox-netlayer-installer'; 'Accept' = 'application/vnd.github+json' }
    $rel = Invoke-RestMethod -Uri $api -Headers $headers -TimeoutSec 60
    $asset = $rel.assets | Where-Object { $_.name -match 'windows-amd64\.zip$' } | Select-Object -First 1
    if (-not $asset) { throw "没有在 release $($rel.tag_name) 里找到 windows-amd64 包" }
    Write-Ok "sing-box $($rel.tag_name)"
    $zipPath = Join-Path $tmp $asset.name
    Save-File $asset.browser_download_url $zipPath
}

Expand-Zip $zipPath (Join-Path $tmp 'singbox')
$exe = Get-ChildItem (Join-Path $tmp 'singbox') -Recurse -Filter 'sing-box.exe' | Select-Object -First 1
if (-not $exe) { throw 'sing-box.exe 不在压缩包里' }
Copy-Item $exe.FullName $singboxExe -Force
Write-Ok "sing-box.exe -> $singboxExe"

# ---------- 2. wintun ----------
Write-Step '获取 wintun.dll（TUN 网卡驱动）'
$wintun = Join-Path $bin 'wintun.dll'
if ($OfflineDir) {
    $p = Get-ChildItem $OfflineDir -Recurse -Filter 'wintun.dll' | Select-Object -First 1
    if ($p) { Copy-Item $p.FullName $wintun -Force }
    else {
        $z = Get-ChildItem $OfflineDir -Filter 'wintun-*.zip' | Select-Object -First 1
        if (-not $z) { throw "在 $OfflineDir 里找不到 wintun.dll 或 wintun-*.zip" }
        Expand-Zip $z.FullName (Join-Path $tmp 'wintun')
        $p = Get-ChildItem (Join-Path $tmp 'wintun') -Recurse -Filter 'wintun.dll' |
             Where-Object { $_.FullName -match 'amd64' } | Select-Object -First 1
        if (-not $p) { throw 'wintun 压缩包里没有 amd64/wintun.dll' }
        Copy-Item $p.FullName $wintun -Force
    }
} else {
    $zpath = Join-Path $tmp 'wintun.zip'
    Save-File 'https://www.wintun.net/builds/wintun-0.14.1.zip' $zpath
    Expand-Zip $zpath (Join-Path $tmp 'wintun')
    $p = Get-ChildItem (Join-Path $tmp 'wintun') -Recurse -Filter 'wintun.dll' |
         Where-Object { $_.FullName -match 'amd64' } | Select-Object -First 1
    if (-not $p) { throw 'wintun 压缩包里没有 amd64/wintun.dll' }
    Copy-Item $p.FullName $wintun -Force
}
Write-Ok "wintun.dll -> $wintun"

# ---------- 3. nssm ----------
Write-Step '获取 nssm（把 sing-box 做成开机自启的服务）'
$nssm = Join-Path $bin 'nssm.exe'
if ($OfflineDir) {
    $p = Get-ChildItem $OfflineDir -Recurse -Filter 'nssm.exe' | Select-Object -First 1
    if ($p) { Copy-Item $p.FullName $nssm -Force }
    else {
        $z = Get-ChildItem $OfflineDir -Filter 'nssm-*.zip' | Select-Object -First 1
        if (-not $z) { throw "在 $OfflineDir 里找不到 nssm.exe 或 nssm-*.zip" }
        Expand-Zip $z.FullName (Join-Path $tmp 'nssm')
        $p = Get-ChildItem (Join-Path $tmp 'nssm') -Recurse -Filter 'nssm.exe' |
             Where-Object { $_.FullName -match 'win64' } | Select-Object -First 1
        if (-not $p) { throw 'nssm 压缩包里没有 win64/nssm.exe' }
        Copy-Item $p.FullName $nssm -Force
    }
} else {
    $zpath = Join-Path $tmp 'nssm.zip'
    Save-File 'https://nssm.cc/release/nssm-2.24.zip' $zpath
    Expand-Zip $zpath (Join-Path $tmp 'nssm')
    $p = Get-ChildItem (Join-Path $tmp 'nssm') -Recurse -Filter 'nssm.exe' |
         Where-Object { $_.FullName -match 'win64' } | Select-Object -First 1
    if (-not $p) { throw 'nssm 压缩包里没有 win64/nssm.exe' }
    Copy-Item $p.FullName $nssm -Force
}
Write-Ok "nssm.exe -> $nssm"

# ---------- 4. 记录安装信息 ----------
Write-Step '校验'
$ver = (& $singboxExe version 2>&1 | Select-Object -First 1)
Write-Ok ([string]$ver)

$envFile = Join-Path $Dir 'env.json'
@{
    InstallDir  = $Dir
    BinDir      = $bin
    ConfigPath  = (Join-Path $Dir 'config.json')
    RulesetDir  = $rules
    LogDir      = $logs
    BackupDir   = $backups
    ServiceName = 'netlayer'
    SingBoxExe  = $singboxExe
    NssmExe     = $nssm
} | ConvertTo-Json -Depth 3 |
    ForEach-Object { [IO.File]::WriteAllText($envFile, $_, (New-Object System.Text.UTF8Encoding($false))) }
Write-Ok "安装信息 -> $envFile"

Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue

Write-Host ''
Write-Host '安装完成。下一步：' -ForegroundColor Cyan
Write-Host '  powershell -ExecutionPolicy Bypass -File .\scripts\make-config.ps1'
Write-Host '  powershell -ExecutionPolicy Bypass -File .\scripts\build-whitelist.ps1'
Write-Host '  powershell -ExecutionPolicy Bypass -File .\scripts\apply.ps1'
