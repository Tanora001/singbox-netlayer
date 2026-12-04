#Requires -RunAsAdministrator
<#
.SYNOPSIS
  准备规则集：geosite-cn / geoip-cn（官方分发）和 cn-whitelist（由 APNIC 数据现场生成）。
.DESCRIPTION
  cn-whitelist 的语义是「中国大陆 IP 名单」：白名单模式下，只有命中它的流量走直连，
  其余全部进隧道（fail-closed）——即使规则集没更新到某个新网站，也不会误直连。
  数据源：APNIC 官方分配表（ftp.apnic.net）。可加 -Refresh 强制重新下载。
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\scripts\build-whitelist.ps1
#>
param(
    [string]$Dir = 'C:\ProgramData\netlayer',
    [switch]$Refresh,
    [string]$CustomSource = ''
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Write-Step([string]$m) { Write-Host "==> $m" -ForegroundColor Cyan }
function Write-Ok([string]$m)   { Write-Host "  OK  $m" -ForegroundColor Green }

$rules  = Join-Path $Dir 'rulesets'
$sbExe  = Join-Path $Dir 'bin\sing-box.exe'
if (-not (Test-Path $sbExe)) { throw "还没安装：$sbExe 不存在，先运行 scripts\install.ps1" }
if (-not (Test-Path $rules)) { New-Item -ItemType Directory -Path $rules -Force | Out-Null }

function Save-Remote([string]$url, [string]$out) {
    $tmp = "$out.part"
    Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing -TimeoutSec 180
    Move-Item $tmp $out -Force
}
function Get-Remote([string]$primary, [string]$mirror, [string]$out, [switch]$Force) {
    if ((Test-Path $out) -and -not $Force) { Write-Ok "$(Split-Path -Leaf $out) 已存在，跳过"; return }
    foreach ($u in @($primary, $mirror)) {
        if (-not $u) { continue }
        try { Save-Remote $u $out; Write-Ok "$(Split-Path -Leaf $out) <- $u"; return }
        catch { Write-Host "    下载失败：$u`n      $($_.Exception.Message)" -ForegroundColor Yellow }
    }
    throw "无法下载 $out（可手动下载后放到 $rules）"
}

# ---------- 1. 官方 geosite-cn / geoip-cn ----------
Write-Step '获取官方规则集 geosite-cn / geoip-cn'
Get-Remote 'https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-cn.srs' `
           'https://cdn.jsdelivr.net/gh/SagerNet/sing-geosite@rule-set/geosite-cn.srs' `
           (Join-Path $rules 'geosite-cn.srs') -Force:$Refresh
Get-Remote 'https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-cn.srs' `
           'https://cdn.jsdelivr.net/gh/SagerNet/sing-geoip@rule-set/geoip-cn.srs' `
           (Join-Path $rules 'geoip-cn.srs') -Force:$Refresh

# ---------- 2. APNIC 分配表 ----------
Write-Step '下载 APNIC 分配表'
$apnic = Join-Path $env:TEMP 'delegated-apnic-latest.txt'
if ((Test-Path $apnic) -and -not $Refresh -and ((Get-Item $apnic).Length -gt 1MB)) {
    Write-Ok '使用已下载的 APNIC 表（要更新请加 -Refresh）'
} else {
    $urls = @('https://ftp.apnic.net/apnic/stats/apnic/delegated-apnic-latest',
              'https://ftp.apnic.net/stats/apnic/delegated-apnic-latest')
    $ok = $false
    foreach ($u in $urls) {
        try { Save-Remote $u $apnic; $ok = $true; break } catch { Write-Host "    失败：$u" -ForegroundColor Yellow }
    }
    if (-not $ok) { throw 'APNIC 分配表下载失败，请检查网络后重试' }
    Write-Ok "APNIC 表 $(('{0:N0}' -f (Get-Item $apnic).Length)) 字节"
}

# ---------- 3. 生成 CN CIDR 列表 ----------
Write-Step '解析中国大陆 IPv4/IPv6 网段'
$cidrs = New-Object System.Collections.Generic.List[string]

function ConvertTo-Prefix([double]$count) {
    $p = 32
    $n = 1.0
    while ($n -lt $count -and $p -gt 0) { $n *= 2; $p-- }
    return $p
}

$v4 = 0; $v6 = 0
foreach ($line in [IO.File]::ReadLines($apnic)) {
    if (-not $line.StartsWith('apnic|CN|')) { continue }
    $f = $line.Split('|')
    if ($f.Count -lt 5) { continue }
    $type = $f[2]; $start = $f[3]; $value = $f[4]
    if ($type -eq 'ipv4') {
        $count = [double]$value
        if ($count -lt 1) { continue }
        $prefix = ConvertTo-Prefix $count
        $cidrs.Add("$start/$prefix")
        $v4++
    } elseif ($type -eq 'ipv6') {
        $len = [int]$value
        if ($len -lt 1 -or $len -gt 128) { continue }
        $cidrs.Add("$start/$len")
        $v6++
    }
}
if ($cidrs.Count -lt 1000) { throw "解析结果异常：只有 $($cidrs.Count) 条" }
Write-Ok "CN 网段：IPv4 $v4 条 + IPv6 $v6 条 = $($cidrs.Count) 条"

if ($CustomSource) {
    if (-not (Test-Path $CustomSource)) { throw "找不到 -CustomSource 文件：$CustomSource" }
    $extra = 0
    foreach ($l in [IO.File]::ReadLines($CustomSource)) {
        $t = $l.Trim()
        if ($t -and -not $t.StartsWith('#') -and $t -match '^[0-9a-fA-F:.]+/\d+$') { $cidrs.Add($t); $extra++ }
    }
    Write-Ok "追加自定义条目 $extra 条"
}

# ---------- 4. 生成源文件并编译 ----------
Write-Step '生成 cn-whitelist.srs'
$jsonPath = Join-Path $rules 'cn-whitelist.json'
$sb = New-Object System.Text.StringBuilder
[void]$sb.Append('{"version":1,"rules":[{"ip_cidr":[')
for ($i = 0; $i -lt $cidrs.Count; $i++) {
    if ($i -gt 0) { [void]$sb.Append(',') }
    [void]$sb.Append('"').Append($cidrs[$i]).Append('"')
}
[void]$sb.Append(']}]}')
[IO.File]::WriteAllText($jsonPath, $sb.ToString(), (New-Object System.Text.UTF8Encoding($false)))
Write-Ok "源文件 $jsonPath ($(('{0:N0}' -f (Get-Item $jsonPath).Length)) 字节)"

$srsPath = Join-Path $rules 'cn-whitelist.srs'
& $sbExe rule-set compile $jsonPath -o $srsPath
if ($LASTEXITCODE -ne 0 -or -not (Test-Path $srsPath)) { throw 'cn-whitelist.srs 编译失败' }
Write-Ok "cn-whitelist.srs ($(('{0:N0}' -f (Get-Item $srsPath).Length)) 字节)"

Write-Host ''
Get-ChildItem $rules -Filter '*.srs' | Select-Object Name, Length, LastWriteTime | Format-Table -AutoSize
Write-Host '规则集就绪。下一步：' -ForegroundColor Green
Write-Host '  powershell -ExecutionPolicy Bypass -File .\scripts\apply.ps1'
