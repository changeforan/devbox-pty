#Requires -Version 5.1
<#
.SYNOPSIS
    Self-healing background supervisor for devbox-pty-server.ps1 and `devtunnel host`.
    Automatically restarts either process on exit (e.g. after hibernation or network drops).
#>
param(
    [string]$ConfigDir = (Join-Path $env:USERPROFILE ".devbox-pty")
)

$ErrorActionPreference = "Continue"

$cfgPath = Join-Path $ConfigDir "config.json"
if (-not (Test-Path $cfgPath)) {
    Write-Error "Config not found: $cfgPath. Run install.ps1 first."
    exit 1
}

$cfg = Get-Content -Raw $cfgPath | ConvertFrom-Json
$tunnel = [string]$cfg.tunnel
$port = [int]$cfg.port
$devtunnel = [string]$cfg.devtunnelPath
if (-not $devtunnel -or -not (Test-Path $devtunnel)) {
    $cmd = Get-Command devtunnel.exe -ErrorAction SilentlyContinue
    if ($cmd) { $devtunnel = $cmd.Source }
    elseif (Test-Path "$env:LOCALAPPDATA\Microsoft\WinGet\Links\devtunnel.exe") {
        $devtunnel = "$env:LOCALAPPDATA\Microsoft\WinGet\Links\devtunnel.exe"
    } else {
        $devtunnel = "devtunnel.exe"
    }
}

$srvScript = Join-Path $ConfigDir "devbox-pty-server.ps1"
$tokFile = Join-Path $ConfigDir "token"
$logFile = Join-Path $ConfigDir "supervisor.log"
$srvLog = Join-Path $ConfigDir "server.log"
$srvErrLog = Join-Path $ConfigDir "server.err.log"
$tunLog = Join-Path $ConfigDir "tunnel.log"
$tunErrLog = Join-Path $ConfigDir "tunnel.err.log"

function Write-Log([string]$msg) {
    $line = "[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $msg
    try {
        if ((Test-Path $logFile) -and ((Get-Item $logFile).Length -gt 1048576)) {
            $tail = Get-Content $logFile -Tail 200
            Set-Content -Path $logFile -Value $tail -Encoding UTF8
        }
        Add-Content -Path $logFile -Value $line -Encoding UTF8
    } catch { }
}

# Singleton mutex so only one supervisor runs per user/port
$createdNew = $false
$mutexName = "Local\DevboxPtySupervisor_$port"
$mutex = New-Object System.Threading.Mutex($true, $mutexName, [ref]$createdNew)
if (-not $createdNew) {
    Write-Log "Another supervisor instance is already running ($mutexName). Exiting."
    exit 0
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText((Join-Path $ConfigDir "supervisor.pid"), "$PID", $utf8NoBom)

$srvProc = $null
$tunProc = $null

function Start-PtyServer {
    $psExe = (Get-Command powershell.exe).Source
    $args = @(
        "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden",
        "-ExecutionPolicy", "Bypass",
        "-File", "`"$srvScript`"",
        "-Port", "$port",
        "-TokenFile", "`"$tokFile`""
    )
    Write-Log "Starting ConPTY server on 127.0.0.1:$port..."
    $p = Start-Process -FilePath $psExe -ArgumentList $args -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput $srvLog -RedirectStandardError $srvErrLog
    [System.IO.File]::WriteAllText((Join-Path $ConfigDir "server.pid"), "$($p.Id)", $utf8NoBom)
    return $p
}

function Start-DevTunnel {
    Write-Log "Starting devtunnel host '$tunnel'..."
    $p = Start-Process -FilePath $devtunnel -ArgumentList @("host", $tunnel) -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput $tunLog -RedirectStandardError $tunErrLog
    [System.IO.File]::WriteAllText((Join-Path $ConfigDir "tunnel.pid"), "$($p.Id)", $utf8NoBom)
    return $p
}

Write-Log "Supervisor started (pid=$PID, tunnel=$tunnel, port=$port, user=$([System.Security.Principal.WindowsIdentity]::GetCurrent().Name))."

try {
    $srvProc = Start-PtyServer
    Start-Sleep -Seconds 1
    $tunProc = Start-DevTunnel

    while ($true) {
        Start-Sleep -Seconds 3

        if ($null -eq $srvProc -or $srvProc.HasExited) {
            $code = if ($srvProc) { $srvProc.ExitCode } else { -1 }
            Write-Log "ConPTY server exited (code=$code). Restarting in 3s..."
            Start-Sleep -Seconds 3
            $srvProc = Start-PtyServer
        }

        if ($null -eq $tunProc -or $tunProc.HasExited) {
            $code = if ($tunProc) { $tunProc.ExitCode } else { -1 }
            Write-Log "devtunnel host exited (code=$code). Restarting in 5s..."
            Start-Sleep -Seconds 5
            $tunProc = Start-DevTunnel
        }
    }
}
finally {
    Write-Log "Supervisor stopping..."
    foreach ($p in @($tunProc, $srvProc)) {
        if ($p -and -not $p.HasExited) {
            try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
    try { $mutex.ReleaseMutex() } catch { }
    try { $mutex.Dispose() } catch { }
}
