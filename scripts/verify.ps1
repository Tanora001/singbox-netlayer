<#
.SYNOPSIS
  检查 netlayer 是否真的生效（分流、出口、DNS、IPv6 泄露面）。
.DESCRIPTION
  不需要管理员权限（只读检查）。任何一项失败退出码为 1，apply.ps1 会据此自动回滚。
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\scripts\verify.ps1
#>
param(
    [string]$Dir = 'C:\ProgramData\netlayer',
    [string]$ServiceName = 'netlayer',
    [switch]$Deep
)

$ErrorActionPreference = 'Continue'
$utf8 = New-Object System.Text.UTF8Encoding($false)
[Console]::OutputEncoding = $utf8
$OutputEncoding = $utf8

$fail = 0
function Pass2([string]$m) { Write-Host "  [PASS] $m" -ForegroundColor Green }
function Fail2([string]$m) { Write-Host "  [FAIL] $m" -ForegroundColor Red; $script:fail++ }
function Warn2([string]$m) { Write-Host "  [WARN] $m" -ForegroundColor Yellow }
function Info2([string]$m) { Write-Host "         $m" -ForegroundColor DarkGray }

function Get-Text([string]$url, [string]$proxy = '') {
    $a = @('-s', '--max-time', '25')
    if ($proxy) { $a += @('-x', $proxy) }
    $a += $url
    return ((& curl.exe @a 2>$null) -join '').Trim()
}
function Get-Field([string]$url, [string]$fmt, [string]$proxy = '') {
    $a = @('-s', '-o', 'NUL', '-w', $fmt, '--max-time', '25')
    if ($proxy) { $a += @('-x', $proxy) }
    $a += $url
    return ((& curl.exe @a 2>$null) -join '').Trim()
}

$config = Join-Path $Dir 'config.json'
if (-not (Test-Path $config)) { Write-Host "找不到配置：$config" -ForegroundColor Red; exit 1 }
$cfg = Get-Content $config -Raw -Encoding UTF8 | ConvertFrom-Json

$mixedPorts = @()
foreach ($i in $cfg.inbounds) { if ($i.type -eq 'mixed') { $mixedPorts += [int]$i.listen_port } }
if ($mixedPorts.Count -eq 0) { $mixedPorts = @(1082) }
$mixedPorts = @($mixedPorts | Sort-Object -Unique)
$tunIp = ''
foreach ($i in $cfg.inbounds) { if ($i.type -eq 'tun') { $tunIp = ([string]$i.address[0]).Split('/')[0] } }
$tunAlias = ''
if ($tunIp) {
    $addr = Get-NetIPAddress -IPAddress $tunIp -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($addr) { $tunAlias = $addr.InterfaceAlias }
}
if (-not $tunAlias) {
    $tunAlias = (Get-NetAdapter -ErrorAction SilentlyContinue |
                 Where-Object { $_.InterfaceDescription -match 'sing-tun|sing-box|Wintun' } |
                 Select-Object -First 1).Name
}

Write-Host ''
Write-Host '=============================================='
Write-Host " netlayer 检查（配置: $config）"
Write-Host '=============================================='
Write-Host ''

# 1) 服务与进程
$svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
$procs = @(Get-Process -Name 'sing-box' -ErrorAction SilentlyContinue)
if ($svc -and $svc.Status -eq 'Running') { Pass2 "服务 $ServiceName 正在运行" }
else { Fail2 "服务 $ServiceName 未运行（可执行 nssm start $ServiceName）" }
if ($procs.Count -ge 1) { Pass2 "sing-box 进程存在（$($procs.Count) 个）" } else { Fail2 '没有 sing-box 进程' }
if ($tunAlias) { Pass2 "TUN 网卡：$tunAlias（$tunIp）" } else { Fail2 '找不到 TUN 网卡，隧道没有建立' }

# 2) 出口：直连（走 TUN）与本地代理端口应一致
$ipDirect = Get-Text 'https://api.ipify.org'
if ($ipDirect -match '^\d+\.\d+\.\d+\.\d+$') { Pass2 "隧道出口 IP：$ipDirect" }
else { Fail2 "取不到出口 IP（返回：$ipDirect）" }

$info = Get-Text 'https://ipinfo.io/json'
if ($info) {
    try {
        $j = $info | ConvertFrom-Json
        Info2 ("出口信息：{0} / {1} / {2} / {3}" -f $j.ip, $j.city, $j.country, $j.org)
    } catch { Info2 "ipinfo 返回无法解析" }
}

$mixedOk = $false
$mixedDetail = @()
foreach ($p in $mixedPorts) {
    $ip = Get-Text 'https://api.ipify.org' ("http://127.0.0.1:{0}" -f $p)
    $mixedDetail += ("{0} -> {1}" -f $p, $ip)
    if ($ip -and $ip -eq $ipDirect) { $mixedOk = $true }
}
if ($mixedOk) { Pass2 "本地代理端口出口一致（$($mixedDetail -join '；')）" }
else { Fail2 "本地代理端口出口异常（$($mixedDetail -join '；')，隧道出口 $ipDirect）" }

# 3) 国内直连
$code = Get-Field 'https://www.baidu.com' '%{http_code}'
$rip  = Get-Field 'https://www.baidu.com' '%{remote_ip}'
if ($code -eq '200') { Pass2 "国内网站可访问（百度 http_code=200，remote_ip=$rip）" }
else { Fail2 "国内网站访问失败（百度 http_code=$code）" }
if ($ipDirect -and $rip -eq $ipDirect) { Fail2 '国内目标竟然走了隧道出口（分流规则可能没生效）' }

# 4) 分流：外国 IP 进 TUN，国内 IP 不进 TUN
if ($tunAlias) {
    $ifForeign = (Find-NetRoute -RemoteIPAddress '1.1.1.1' -ErrorAction SilentlyContinue | Select-Object -First 1).InterfaceAlias
    $ifChina   = (Find-NetRoute -RemoteIPAddress '157.148.69.151' -ErrorAction SilentlyContinue | Select-Object -First 1).InterfaceAlias
    if ($ifForeign -eq $tunAlias) { Pass2 "外国 IP 走隧道（1.1.1.1 -> $ifForeign）" }
    else { Fail2 "外国 IP 没有走隧道（1.1.1.1 -> $ifForeign，期望 $tunAlias）" }
    if ($ifChina -and $ifChina -ne $tunAlias) { Pass2 "国内 IP 直连（157.148.69.151 -> $ifChina）" }
    else { Fail2 "国内 IP 也进了隧道（157.148.69.151 -> $ifChina）" }
}

# 5) DNS
foreach ($domain in @('api.anthropic.com', 'www.baidu.com')) {
    $r = @(Resolve-DnsName -Name $domain -Type A -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress })
    if ($r.Count -gt 0) { Pass2 "DNS 解析 $domain -> $($r[0].IPAddress)" }
    else { Fail2 "DNS 解析失败：$domain" }
}

# 5.5) UDP（-Deep）：STUN 映射地址应等于隧道出口，说明 UDP 也走了隧道
if ($Deep) {
    Write-Host '        正在做 STUN 测试（UDP）...' -ForegroundColor DarkGray
    $stun = $null
    try {
        $udp = New-Object System.Net.Sockets.UdpClient
        $udp.Client.ReceiveTimeout = 4000
        $targets = @()
        try { $targets = [System.Net.Dns]::GetHostAddresses('stun.l.google.com') | Where-Object { $_.AddressFamily -eq 'InterNetwork' } } catch { }
        if ($targets.Count -gt 0) {
            $ep = New-Object System.Net.IPEndPoint($targets[0], 19302)
            $req = New-Object byte[] 20
            $req[0] = 0; $req[1] = 1; $req[2] = 0; $req[3] = 0
            $req[4] = 0x21; $req[5] = 0x12; $req[6] = 0xA4; $req[7] = 0x42
            for ($i = 8; $i -lt 20; $i++) { $req[$i] = Get-Random -Minimum 0 -Maximum 256 }
            [void]$udp.Send($req, $req.Length, $ep)
            $remote = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
            try { $resp = $udp.Receive([ref]$remote) } catch { $resp = $null }
            if ($resp -and $resp.Length -ge 20) {
                $i = 20
                while ($i + 4 -le $resp.Length) {
                    $type = ($resp[$i] -shl 8) -bor $resp[$i + 1]
                    $len  = ($resp[$i + 2] -shl 8) -bor $resp[$i + 3]
                    if ($type -eq 0x0020 -and $len -ge 8) {
                        $fam = $resp[$i + 5]
                        if ($fam -eq 1) {
                            $xport = (($resp[$i + 6] -shl 8) -bor $resp[$i + 7]) -bxor 0x2112
                            $ip = New-Object System.Net.IPAddress (,([byte[]]@(
                                ($resp[$i + 8] -bxor 0x21), ($resp[$i + 9] -bxor 0x12),
                                ($resp[$i + 10] -bxor 0xA4), ($resp[$i + 11] -bxor 0x42))))
                            $stun = [pscustomobject]@{ Ip = $ip.ToString(); Port = $xport }
                        }
                        break
                    }
                    $i += 4 + $len + ((4 - ($len % 4)) % 4)
                }
            }
        }
        $udp.Close()
    } catch { }

    if ($stun) {
        if ($ipDirect -and $stun.Ip -eq $ipDirect) {
            Pass2 "UDP 走隧道（STUN 映射 $($stun.Ip):$($stun.Port) = 隧道出口）"
        } else {
            Fail2 "UDP 可能没走隧道（STUN 映射 $($stun.Ip):$($stun.Port)，隧道出口 $ipDirect）"
        }
    } else {
        Warn2 'STUN 测试没有拿到响应（节点/网络可能封 UDP，或 19302 不可达）'
    }
}

# 6) IPv6 泄露面（只警告）
$global6 = @(Get-NetIPAddress -AddressFamily IPv6 -ErrorAction SilentlyContinue |
             Where-Object { $_.IPAddress -notmatch '^(fe80|::1)' -and $_.PrefixOrigin -ne 'WellKnown' })
$tunHas6 = $false
foreach ($i in $cfg.inbounds) {
    if ($i.type -eq 'tun') {
        foreach ($a in $i.address) { if ($a -match ':') { $tunHas6 = $true } }
    }
}
if ($global6.Count -gt 0 -and -not $tunHas6) {
    Warn2 "系统有全局 IPv6 地址，但 TUN 只有 IPv4：支持 IPv6 的程序可能绕过隧道"
    Info2 "解决办法：禁用 IPv6，或用 make-config.ps1 -EnableIPv6 重新生成配置"
} elseif ($global6.Count -eq 0) {
    Pass2 '没有全局 IPv6 地址（无 IPv6 泄露面）'
} else {
    Pass2 'TUN 已启用 IPv6'
}

Write-Host ''
if ($fail -eq 0) {
    Write-Host '全部检查通过。' -ForegroundColor Green
    exit 0
}
Write-Host "有 $fail 项检查未通过。" -ForegroundColor Red
exit 1
