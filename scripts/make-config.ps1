<#
.SYNOPSIS
  生成 netlayer 的 sing-box 配置（config.json）。
  本脚本不需要管理员权限，但安装目录（默认 C:\ProgramData\netlayer）通常只有管理员可写。
.DESCRIPTION
  读取 config\base.json 作为骨架，按你提供的协议/服务器信息生成出站，并把代理服务器 IP
  写进 route_exclude_address（否则 sing-box 拨号自己的节点会再次进入 TUN，形成环路）。

  默认开启两项对 DPI 有实际意义的客户端硬化：
    - tls.record_fragment = true   把 TLS ClientHello 拆成多个 TCP 段（抗按 SNI 匹配的简单 DPI）
    - uTLS 指纹（anytls / vless）  让握手特征接近真浏览器
  可用 -Fragment false / -Fingerprint '' 关掉。这两项只影响「你发出去的握手长什么样」，
  不改变你连代理节点这个事实，详见 docs\抗DPI.md。
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\scripts\make-config.ps1
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\scripts\make-config.ps1 -Protocol socks -Server 127.0.0.1 -Port 7897 -Mode whitelist
.EXAMPLE
  # 校园网：把学校认证门户/内网网段放直连，避免登录页被 TUN 接管
  powershell -ExecutionPolicy Bypass -File .\scripts\make-config.ps1 -CampusExclude "10.0.0.0/8,202.115.0.0/16,portal.example.edu.cn"
#>
param(
    [ValidateSet('anytls', 'hysteria2', 'vless', 'trojan', 'shadowsocks', 'socks', 'http')]
    [string]$Protocol = 'anytls',
    [string]$Server = '',
    [int]$Port = 0,
    [string]$Password = '',
    [string]$Uuid = '',
    [string]$Sni = '',
    [string]$RealityPublicKey = '',
    [string]$RealityShortId = '',
    [string]$Method = 'aes-256-gcm',
    [string]$BackupServer = '',
    [int]$BackupPort = 0,
    [string]$BackupPassword = '',
    [string]$BackupSni = '',
    [ValidateSet('whitelist', 'geoip')]
    [string]$Mode = 'whitelist',
    [int]$MixedPort = 1082,
    # --- 抗 DPI 硬化 ---
    [object]$Fragment = $true,          # TLS 记录分片；-Fragment false 可关（-File 调用接受字符串）
    [string]$Fingerprint = 'chrome',    # uTLS 指纹；空字符串关闭（只对 anytls/vless 生效）
    [string]$ObfsPassword = '',          # hysteria2 的 salamander 混淆密码（需服务端开启）
    # --- 校园网共存 ---
    [string[]]$CampusExclude = @(),      # 额外直连的 IP/CIDR/域名解析结果，如认证门户与内网
    [switch]$EnableIPv6,
    [switch]$NoPrompt,
    [string]$Dir = 'C:\ProgramData\netlayer'
)

# 用 -File 调脚本时所有参数都是字符串（-Fragment false 传进来是 "False"），这里统一转布尔
if ($Fragment -is [string]) { $Fragment = $Fragment.Trim() -notin @('false', '0', 'no', '') }
$Fragment = [bool]$Fragment
# 关指纹：-Fingerprint none（空字符串在 -File 调用里会被参数解析吃掉，所以给个显式名字）
if ($Fingerprint -in @('none', 'off', '-')) { $Fingerprint = '' }

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$baseFile = Join-Path $repo 'config\base.json'
if (-not (Test-Path $baseFile)) { throw "找不到配置骨架：$baseFile" }
if (-not (Test-Path (Join-Path $Dir 'bin\sing-box.exe'))) {
    throw "还没安装：$Dir\bin\sing-box.exe 不存在，先运行 scripts\install.ps1"
}
$probe = Join-Path $Dir ('.write-test-' + [guid]::NewGuid().ToString('N'))
try {
    [IO.File]::WriteAllText($probe, 'ok')
    Remove-Item $probe -Force
} catch {
    throw "没有写入 $Dir 的权限：请用「以管理员身份运行」执行，或换一个可写的 -Dir"
}

function Read-IfEmpty([string]$value, [string]$label, [string]$default = '') {
    if ($value) { return $value }
    if ($NoPrompt) {
        if ($default) { return $default }
        throw "缺少参数：$label（-NoPrompt 模式下不会交互提问）"
    }
    if ($default) {
        $v = Read-Host "$label [$default]"
        if (-not $v) { return $default }
        return $v
    }
    $v = Read-Host $label
    if (-not $v) { throw "$label 不能为空" }
    return $v
}
function Read-PortIfZero([int]$value, [string]$label, [int]$default) {
    if ($value -gt 0) { return $value }
    if ($NoPrompt) { return $default }
    $v = Read-Host "$label [$default]"
    if (-not $v) { return $default }
    return [int]$v
}

# ---------- 收集参数 ----------
$Server = Read-IfEmpty $Server '服务器地址（域名或 IP）'
$defaultPort = switch ($Protocol) { 'anytls' { 8443 } 'hysteria2' { 8443 } 'vless' { 443 } 'trojan' { 443 } 'shadowsocks' { 8388 } 'socks' { 7897 } 'http' { 7890 } }
$Port = Read-PortIfZero $Port '端口' $defaultPort

switch ($Protocol) {
    'anytls'       { $Password = Read-IfEmpty $Password '密码'; $Sni = Read-IfEmpty $Sni 'TLS server_name(SNI)' $Server }
    'hysteria2'    { $Password = Read-IfEmpty $Password '密码'; $Sni = Read-IfEmpty $Sni 'TLS server_name(SNI)' $Server
                     if (-not $ObfsPassword -and -not $NoPrompt) {
                         $o = Read-Host 'salamander 混淆密码（服务端没开就直接回车）'
                         if ($o) { $ObfsPassword = $o }
                     } }
    'vless'        { $Uuid = Read-IfEmpty $Uuid 'UUID'; $Sni = Read-IfEmpty $Sni 'TLS server_name(SNI)' $Server
                     $RealityPublicKey = Read-IfEmpty $RealityPublicKey 'REALITY public_key（没有就直接回车）' '(none)' }
    'trojan'       { $Password = Read-IfEmpty $Password '密码'; $Sni = Read-IfEmpty $Sni 'TLS server_name(SNI)' $Server }
    'shadowsocks'  { $Password = Read-IfEmpty $Password '密码'; $Method = Read-IfEmpty $Method '加密方式' 'aes-256-gcm' }
    'socks'        { }
    'http'         { }
}

# REALITY 公钥在 sing-box 里是 URL-safe base64（- _ ，不带 =）。粘贴成标准 base64 会被拒绝。
if ($RealityPublicKey -and $RealityPublicKey -ne '(none)' -and ($RealityPublicKey -match '[+/=]')) {
    Write-Host '警告: REALITY public_key 是标准 base64，sing-box 要 URL-safe 形式，正在自动转换' -ForegroundColor Yellow
    $RealityPublicKey = $RealityPublicKey.Replace('+', '-').Replace('/', '_').TrimEnd('=')
    Write-Host "      转换后: $RealityPublicKey" -ForegroundColor Yellow
}

$hasBackup = $false
if ($BackupServer) { $hasBackup = $true }
elseif (-not $NoPrompt) {
    $b = Read-Host '备用节点地址（没有直接回车）'
    if ($b) { $BackupServer = $b; $hasBackup = $true
              $BackupPort = Read-PortIfZero $BackupPort '备用端口' $Port
              if ($Protocol -in @('anytls', 'hysteria2', 'trojan', 'shadowsocks')) { $BackupPassword = Read-IfEmpty $BackupPassword '备用节点密码' $Password }
              if ($Protocol -in @('anytls', 'hysteria2', 'trojan', 'vless')) { $BackupSni = Read-IfEmpty $BackupSni '备用节点 SNI' $Sni } }
}

# ---------- 解析节点 IP（写进 route_exclude_address，避免环路） ----------
# route_exclude_address 只接受 CIDR，裸 IP 会被 sing-box 拒绝（ParsePrefix: no '/'）
function To-Prefix([string]$ip) {
    $parsed = $null
    if (-not [System.Net.IPAddress]::TryParse($ip, [ref]$parsed)) { return $ip }
    if ($parsed.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) { return "$ip/32" }
    return "$ip/128"
}

function Resolve-Addresses([string]$hostOrIp) {
    $list = New-Object System.Collections.Generic.List[string]
    $parsed = $null
    if ([System.Net.IPAddress]::TryParse($hostOrIp, [ref]$parsed)) { $list.Add((To-Prefix $hostOrIp)); return ,$list }
    try {
        Resolve-DnsName -Name $hostOrIp -Type A -ErrorAction Stop | Where-Object { $_.IPAddress } | ForEach-Object { $list.Add((To-Prefix $_.IPAddress)) }
    } catch { }
    if ($EnableIPv6) {
        try {
            Resolve-DnsName -Name $hostOrIp -Type AAAA -ErrorAction Stop | Where-Object { $_.IPAddress } | ForEach-Object { $list.Add((To-Prefix $_.IPAddress)) }
        } catch { }
    }
    if ($list.Count -eq 0) { throw "无法解析服务器地址：$hostOrIp（可先确认 DNS/vpn 是否正常）" }
    return ,$list
}

# TLS 出站的公共部分：记录分片 + 可选 uTLS。
# 1.13.12 实测：record_fragment 在 anytls/hysteria2/trojan/vless 上都可用；
#               uTLS 只给 anytls/vless 用（hysteria2 是 QUIC，trojan 用 Go 原生 TLS）。
function New-Tls([bool]$withUtls) {
    $t = [ordered]@{ enabled = $true; server_name = $Sni; insecure = $false }
    if ($Fragment) { $t.record_fragment = $true }
    if ($withUtls -and $Fingerprint) {
        $t.utls = [ordered]@{ enabled = $true; fingerprint = $Fingerprint }
    }
    return $t
}

function New-Outbound([string]$tag) {
    $ob = [ordered]@{ type = $Protocol; tag = $tag; server = $Server; server_port = $Port }
    switch ($Protocol) {
        'anytls' {
            $ob.password = $Password
            $ob.tls = New-Tls $true
        }
        'hysteria2' {
            $ob.password = $Password
            $ob.tls = New-Tls $false
            $ob.up_mbps = 50
            $ob.down_mbps = 200
            if ($ObfsPassword) { $ob.obfs = [ordered]@{ type = 'salamander'; password = $ObfsPassword } }
        }
        'vless' {
            $ob.uuid = $Uuid
            if ($RealityPublicKey -and $RealityPublicKey -ne '(none)') {
                $ob.flow = 'xtls-rprx-vision'
                $ob.tls = New-Tls $true
                $ob.tls.reality = [ordered]@{ enabled = $true; public_key = $RealityPublicKey; short_id = $RealityShortId }
            } else {
                $ob.tls = New-Tls $true
            }
        }
        'trojan' {
            $ob.password = $Password
            $ob.tls = New-Tls $false
        }
        'shadowsocks' { $ob.method = $Method; $ob.password = $Password }
        'socks' { $ob.version = '5' }
        'http' { }
    }
    return $ob
}

# ---------- 组装配置 ----------
# PS 5.1 里直接给 ConvertFrom-Json 的 PSCustomObject 空数组属性赋值会报 "Argument types do not match"，
# 所以先递归转成有序哈希表再改。
function ConvertTo-Hashtable($obj) {
    if ($null -eq $obj) { return $null }
    if ($obj -is [string] -or $obj -is [ValueType]) { return $obj }
    if ($obj -is [System.Collections.IDictionary]) {
        $h = [ordered]@{}
        foreach ($k in $obj.Keys) { $h[$k] = ConvertTo-Hashtable $obj[$k] }
        return $h
    }
    if ($obj -is [System.Collections.IEnumerable]) {
        $list = @()
        foreach ($item in $obj) { $list += ,(ConvertTo-Hashtable $item) }
        # 必须加一元逗号：否则单元素数组会被 PowerShell 拆成单个对象，JSON 里就变成对象而不是数组
        return ,$list
    }
    if ($obj -is [pscustomobject]) {
        $h = [ordered]@{}
        foreach ($p in $obj.PSObject.Properties) { $h[$p.Name] = ConvertTo-Hashtable $p.Value }
        return $h
    }
    return $obj
}

$cfg = ConvertTo-Hashtable (Get-Content $baseFile -Raw -Encoding UTF8 | ConvertFrom-Json)

$exclude = New-Object System.Collections.Generic.List[string]
foreach ($a in $cfg.inbounds[0].route_exclude_address) { $exclude.Add($a) }
foreach ($ip in (Resolve-Addresses $Server)) { if (-not $exclude.Contains($ip)) { $exclude.Add($ip) } }
if ($hasBackup) { foreach ($ip in (Resolve-Addresses $BackupServer)) { if (-not $exclude.Contains($ip)) { $exclude.Add($ip) } } }

# 校园网共存：认证门户/内网直连，否则 TUN 会把登录页也接管走。
# 支持 "10.0.0.0/8,202.115.0.0/16,portal.example.edu.cn" 这种逗号串，也支持 -CampusExclude a,b 的数组写法。
foreach ($c in $CampusExclude) {
    foreach ($part in ($c -split ',')) {
        $p = $part.Trim()
        if (-not $p) { continue }
        $items = if ($p -match '/') { @($p) } else { Resolve-Addresses $p }
        foreach ($it in $items) { if (-not $exclude.Contains($it)) { $exclude.Add($it) } }
    }
}

if ($EnableIPv6) {
    $cfg.inbounds[0].address = @('172.19.0.1/30', 'fdfe:dcba:9876::1/126')
    foreach ($a in @('::1/128', 'fc00::/7', 'fe80::/10')) { if (-not $exclude.Contains($a)) { $exclude.Add($a) } }
}
$cfg.inbounds[0].route_exclude_address = @($exclude)
$cfg.inbounds[1].listen_port = $MixedPort

$outbounds = New-Object System.Collections.Generic.List[object]
$outbounds.Add((New-Outbound 'proxy'))
if ($hasBackup) {
    $backup = New-Outbound 'proxy-backup'
    $backup.server = $BackupServer
    $backup.server_port = $BackupPort
    if ($Protocol -in @('anytls', 'hysteria2', 'trojan')) {
        $backup.password = if ($BackupPassword) { $BackupPassword } else { $Password }
        $backup.tls.server_name = if ($BackupSni) { $BackupSni } else { $Sni }
    }
    $outbounds.Add($backup)
    $outbounds.Add([ordered]@{
        type = 'urltest'; tag = 'auto'; outbounds = @('proxy', 'proxy-backup')
        url = 'https://www.gstatic.com/generate_204'; interval = '3m'; tolerance = 5
    })
    $tag = 'auto'
} else {
    $tag = 'proxy'
}
$outbounds.Add([ordered]@{ type = 'direct'; tag = 'direct' })
# 注意：PS 5.1 里 @(<List 含 OrderedDictionary>) 会抛 "Argument types do not match"，
# 必须用 List.ToArray() 转成 object[] 再赋值。
$cfg.outbounds = $outbounds.ToArray()

foreach ($s in $cfg.dns.servers) { if ($s.detour -eq '__DNS_DETOUR__') { $s.detour = $tag } }
foreach ($r in $cfg.route.rules) { if ($r.outbound -eq '__PROXY_TAG__') { $r.outbound = $tag } }

if ($Mode -eq 'geoip') {
    $cfg.inbounds[0].route_exclude_address_set = @('geoip-cn')
} else {
    $cfg.inbounds[0].route_exclude_address_set = @('cn-whitelist')
}

$cfg.log.output = Join-Path $Dir 'logs\sing-box.log'
foreach ($rs in $cfg.route.rule_set) {
    if ($rs.type -eq 'local') { $rs.path = Join-Path $Dir ('rulesets\' + (Split-Path -Leaf $rs.path)) }
}

$json = $cfg | ConvertTo-Json -Depth 16
$outFile = Join-Path $Dir 'config.json'
[IO.File]::WriteAllText($outFile, $json, (New-Object System.Text.UTF8Encoding($false)))

$repoCopy = Join-Path $repo 'config\config.json'
try { [IO.File]::WriteAllText($repoCopy, $json, (New-Object System.Text.UTF8Encoding($false))) } catch { }

Write-Host ''
Write-Host "已生成: $outFile" -ForegroundColor Green
Write-Host "        $repoCopy" -ForegroundColor DarkGray
Write-Host "协议: $Protocol   节点: ${Server}:$Port   主备: $(if ($hasBackup) { '有（urltest auto）' } else { '无' })"
Write-Host "模式: $(if ($Mode -eq 'geoip') { '黑名单（geoip-cn 排除）' } else { '白名单（cn-whitelist 排除，fail-closed）' })"
$hardening = @()
if ($Fragment) { $hardening += 'TLS 记录分片' }
if ($Fingerprint -and $Protocol -in @('anytls', 'vless')) { $hardening += "uTLS=$Fingerprint" }
if ($ObfsPassword) { $hardening += 'salamander 混淆' }
if ($Protocol -in @('vless', 'trojan') ) { $hardening += 'multiplex 可用（默认未开）' }
Write-Host "抗 DPI: $(if ($hardening.Count) { $hardening -join '、' } else { '无' })"
Write-Host "排除表: $($cfg.inbounds[0].route_exclude_address -join ', ')" -ForegroundColor DarkGray
Write-Host '注意：分片/指纹只能让你发出的握手更不像裸代理，不会隐藏「你在连代理节点」这一事实。' -ForegroundColor DarkYellow
Write-Host '      详见 docs\抗DPI.md。' -ForegroundColor DarkYellow

# ---------- 预检 ----------
$sb = Join-Path $Dir 'bin\sing-box.exe'
Write-Host ''
Write-Host '预检 sing-box check ...' -ForegroundColor Cyan
& $sb check -c $outFile
if ($LASTEXITCODE -ne 0) { throw "配置校验失败，请检查上面的报错" }
Write-Host '配置校验通过。下一步：' -ForegroundColor Green
Write-Host '  powershell -ExecutionPolicy Bypass -File .\scripts\build-whitelist.ps1'
Write-Host '  powershell -ExecutionPolicy Bypass -File .\scripts\apply.ps1'
