#Requires -RunAsAdministrator
<#
.SYNOPSIS
  停止并卸载 netlayer 服务；可选删除安装目录和 TUN 网卡残留。
.DESCRIPTION
  卸载后网络恢复成操作系统默认状态（不再有透明代理）。
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\scripts\uninstall.ps1
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\scripts\uninstall.ps1 -KeepFiles
#>
param(
    [string]$Dir = 'C:\ProgramData\netlayer',
    [string]$ServiceName = 'netlayer',
    [switch]$KeepFiles
)

$ErrorActionPreference = 'Continue'

$nssm = Join-Path $Dir 'bin\nssm.exe'
$svc  = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue

Write-Host ''
Write-Host '=============================================='
Write-Host " 卸载 netlayer（服务名: $ServiceName）"
Write-Host '=============================================='
Write-Host ''

if ($svc) {
    Write-Host "==> 停止服务 $ServiceName"
    if (Test-Path $nssm) { & $nssm stop $ServiceName | Out-Null }
    else { Stop-Service -Name $ServiceName -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Seconds 3

    Write-Host "==> 删除服务 $ServiceName"
    if (Test-Path $nssm) {
        & $nssm remove $ServiceName confirm | Out-Null
    } else {
        & sc.exe delete $ServiceName | Out-Null
    }
    Start-Sleep -Seconds 2
    $left = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if ($left) { Write-Host "  !! 服务仍在，请手动执行: sc delete $ServiceName" -ForegroundColor Yellow }
    else { Write-Host '  服务已删除' -ForegroundColor Green }
} else {
    Write-Host "  服务 $ServiceName 不存在，跳过" -ForegroundColor DarkGray
}

# 清理 TUN 网卡残留（sing-box 正常停止会自己删；异常退出可能留下）
$adapters = @(Get-NetAdapter -ErrorAction SilentlyContinue |
              Where-Object { $_.InterfaceDescription -match 'sing-tun|sing-box|Wintun' -and $_.Status -ne 'Not Present' })
foreach ($a in $adapters) {
    Write-Host "==> 删除残留网卡 $($a.Name)（$($a.InterfaceDescription)）"
    & pnputil.exe /remove-device $a.PnPDeviceID | Out-Null
}

if (-not $KeepFiles) {
    if (Test-Path $Dir) {
        Write-Host ''
        $ans = Read-Host "是否删除安装目录 $Dir ？（会连同配置、日志、备份一起删除，输入 DELETE 确认）"
        if ($ans -eq 'DELETE') {
            Remove-Item $Dir -Recurse -Force -ErrorAction SilentlyContinue
            Write-Host '  安装目录已删除' -ForegroundColor Green
        } else {
            Write-Host '  保留安装目录' -ForegroundColor DarkGray
        }
    }
}

Write-Host ''
Write-Host '卸载完成。当前网络已恢复为系统默认（没有透明代理）。' -ForegroundColor Green
