#Requires -RunAsAdministrator
<#
.SYNOPSIS
  安装/更新 netlayer 服务并应用配置；失败自动回滚。
.DESCRIPTION
  1) 备份现有 config.json 到 backups\
  2) 用 nssm 注册（或更新）服务 netlayer，开机自启
  3) 重启服务 -> 等 12 秒 -> 跑 verify.ps1 的检查
  4) 任一检查失败：恢复备份、重启服务、退出码 1
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\scripts\apply.ps1
#>
param(
    [string]$Dir = 'C:\ProgramData\netlayer',
    [int]$WaitSeconds = 12,
    [switch]$SkipVerify
)

$ErrorActionPreference = 'Stop'
$utf8 = New-Object System.Text.UTF8Encoding($false)
[Console]::OutputEncoding = $utf8
$OutputEncoding = $utf8

function Write-Step([string]$m) { Write-Host "==> $m" -ForegroundColor Cyan }
function Write-Ok([string]$m)   { Write-Host "  OK  $m" -ForegroundColor Green }
function Write-Bad([string]$m)  { Write-Host "  !!  $m" -ForegroundColor Red }

$service  = 'netlayer'
$config   = Join-Path $Dir 'config.json'
$sbExe    = Join-Path $Dir 'bin\sing-box.exe'
$nssm     = Join-Path $Dir 'bin\nssm.exe'
$backups  = Join-Path $Dir 'backups'
$logDir   = Join-Path $Dir 'logs'
$ts       = Get-Date -Format 'yyyyMMdd-HHmmss'
$logFile  = Join-Path $logDir "apply-$ts.log"

foreach ($p in @($Dir, (Join-Path $Dir 'bin'), (Join-Path $Dir 'rulesets'), $logDir, $backups)) {
    if (-not (Test-Path $p)) { New-Item -ItemType Directory -Path $p -Force | Out-Null }
}

function Log([string]$m) {
    $line = ('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $m)
    Write-Host $line
    Add-Content -Path $logFile -Value $line -Encoding UTF8
}

Write-Host ''
Write-Host '=============================================='
Write-Host ' 安装并应用 netlayer（sing-box 透明网关）'
Write-Host '=============================================='
Write-Host ''

foreach ($need in @($config, $sbExe, $nssm)) {
    if (-not (Test-Path $need)) { throw "缺少文件：$need（先跑 install.ps1 / make-config.ps1 / build-whitelist.ps1）" }
}

# --- 检查规则集是否齐 ---
$cfg = Get-Content $config -Raw -Encoding UTF8 | ConvertFrom-Json
$needSets = @()
foreach ($rs in $cfg.route.rule_set) { if ($rs.type -eq 'local') { $needSets += $rs.path } }
foreach ($p in $needSets) {
    if (-not (Test-Path $p)) { throw "缺少规则集：$p（先跑 build-whitelist.ps1）" }
}
if ($cfg.inbounds[0].route_exclude_address_set -contains 'cn-whitelist' -and
    -not (Test-Path (Join-Path $Dir 'rulesets\cn-whitelist.srs'))) {
    throw '白名单模式需要 rulesets\cn-whitelist.srs，先跑 build-whitelist.ps1'
}

# --- 备份 ---
Log "备份配置 -> backups\config-$ts.json"
Copy-Item $config (Join-Path $backups "config-$ts.json") -Force

# --- 预检 ---
Log '预检 sing-box check ...'
& $sbExe check -c $config
if ($LASTEXITCODE -ne 0) { throw '配置校验失败（sing-box check 非 0）' }

# --- 注册 / 更新服务 ---
$existing = Get-Service -Name $service -ErrorAction SilentlyContinue
if (-not $existing) {
    Log "注册服务 $service"
    & $nssm install $service $sbExe 'run' '-c' $config '-D' $Dir | Out-Null
    & $nssm set $service AppDirectory $Dir | Out-Null
    & $nssm set $service AppStdout (Join-Path $logDir 'service.out.log') | Out-Null
    & $nssm set $service AppStderr (Join-Path $logDir 'service.err.log') | Out-Null
    & $nssm set $service AppRotateFiles 1 | Out-Null
    & $nssm set $service AppRotateBytes 10485760 | Out-Null
    & $nssm set $service Start SERVICE_AUTO_START | Out-Null
    & $nssm set $service AppExit Default Restart | Out-Null
    & $nssm set $service AppRestartDelay 3000 | Out-Null
    & $nssm set $service Description 'sing-box transparent gateway (netlayer)' | Out-Null
} else {
    Log "服务已存在，更新参数后重启"
    & $nssm set $service Application $sbExe | Out-Null
    & $nssm set $service AppParameters ('run -c "{0}" -D "{1}"' -f $config, $Dir) | Out-Null
    & $nssm set $service AppDirectory $Dir | Out-Null
}

Log '启动/重启服务 ...'
& $nssm restart $service | Out-Null
Start-Sleep -Seconds $WaitSeconds

$svc = Get-Service -Name $service -ErrorAction SilentlyContinue
if (-not $svc -or $svc.Status -ne 'Running') {
    Write-Bad '服务没有在运行，回滚'
    Copy-Item (Join-Path $backups "config-$ts.json") $config -Force
    & $nssm restart $service | Out-Null
    Read-Host '按回车关闭'
    exit 1
}
Log "服务状态：$($svc.Status)"

Write-Host ''
Log '运行检查（verify.ps1）'
$verify = Join-Path $PSScriptRoot 'verify.ps1'
$code = 0
if (Test-Path $verify) {
    & powershell -NoProfile -ExecutionPolicy Bypass -File $verify -Dir $Dir
    $code = $LASTEXITCODE
} elseif ($SkipVerify) {
    Log '未找到 verify.ps1，跳过检查'
} else {
    Log '未找到 verify.ps1，跳过检查'
}

if ($code -ne 0) {
    Write-Host ''
    Write-Bad "检查未通过（退出码 $code），回滚到旧配置"
    Copy-Item (Join-Path $backups "config-$ts.json") $config -Force
    & $nssm restart $service | Out-Null
    Start-Sleep -Seconds 8
    Log "已回滚。备份: backups\config-$ts.json"
    Read-Host '按回车关闭'
    exit 1
}

Write-Host ''
Log '全部检查通过，netlayer 已生效。'
Log "备份: backups\config-$ts.json"
Log "日志: $logFile"
Write-Host ''
Write-Host '提示：' -ForegroundColor Cyan
Write-Host '  - 服务名 netlayer，开机自启；用 nssm restart netlayer 生效新配置。'
Write-Host '  - 回滚：scripts\apply.ps1 会自动备份；也可手动把 backups\config-<时间戳>.json 复制回 config.json。'
Write-Host '  - 卸载：scripts\uninstall.ps1'
Write-Host ''
Read-Host '按回车关闭'
