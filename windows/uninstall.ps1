#Requires -Version 5.1
<#
.SYNOPSIS
    Stops and removes devbox-pty auto-start and local files from Windows.
#>
param(
    [switch]$DeleteTunnel
)

$ErrorActionPreference = "Continue"
$installDir = Join-Path $env:USERPROFILE ".devbox-pty"
$taskName = "DevboxPtyAgent"

# 1. Remove Scheduled Task & HKCU Run entry
if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
    Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    Write-Host "Removed Scheduled Task '$taskName'."
}
Remove-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run" -Name $taskName -ErrorAction SilentlyContinue

# 2. Stop running supervisor / tunnel / server processes
foreach ($pf in @("supervisor.pid", "tunnel.pid", "server.pid")) {
    $pp = Join-Path $installDir $pf
    if (Test-Path $pp) {
        $p = (Get-Content -Raw $pp -ErrorAction SilentlyContinue)
        if ($p -and ($p.Trim() -match '^\d+$')) {
            Stop-Process -Id ([int]$p.Trim()) -Force -ErrorAction SilentlyContinue
        }
    }
}

# 3. Optionally delete the Azure Dev Tunnel
$cfgPath = Join-Path $installDir "config.json"
if ($DeleteTunnel -and (Test-Path $cfgPath)) {
    $cfg = Get-Content -Raw $cfgPath | ConvertFrom-Json
    if ($cfg.tunnel) {
        $dt = if ($cfg.devtunnelPath -and (Test-Path $cfg.devtunnelPath)) { $cfg.devtunnelPath } else { "devtunnel.exe" }
        & $dt delete $cfg.tunnel
    }
}

# 4. Remove install directory
if (Test-Path $installDir) {
    Remove-Item -Recurse -Force $installDir
    Write-Host "Removed $installDir."
}

Write-Host "devbox-pty uninstalled."
