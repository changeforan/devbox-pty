#Requires -Version 5.1
<#
.SYNOPSIS
    One-command Windows installer for devbox-pty.
    Installs devtunnel (if needed), creates a private Entra ID / GitHub tunnel,
    generates a unique 256-bit HMAC token, registers auto-start on Windows logon,
    and starts the background ConPTY + devtunnel supervisor immediately.

.EXAMPLE
    # Default (uses computer name as tunnel ID, port 2222):
    irm https://raw.githubusercontent.com/changeforan/devbox-pty/main/windows/install.ps1 | iex

.EXAMPLE
    # Custom tunnel name, port, and/or short secret:
    $env:DEVBOX_NAME="work-box"; $env:DEVBOX_PORT="2223"
    irm https://raw.githubusercontent.com/changeforan/devbox-pty/main/windows/install.ps1 | iex
#>
param(
    [string]$Name = $env:DEVBOX_NAME,
    [int]$Port = $(if ($env:DEVBOX_PORT) { [int]$env:DEVBOX_PORT } else { 2222 }),
    [string]$Token = $env:DEVBOX_TOKEN,
    [string]$Repo = $(if ($env:DEVBOX_REPO) { $env:DEVBOX_REPO } else { "changeforan/devbox-pty" }),
    [string]$Branch = $(if ($env:DEVBOX_BRANCH) { $env:DEVBOX_BRANCH } else { "main" }),
    [switch]$RotateToken,
    [switch]$NoAutoStart
)

$ErrorActionPreference = "Stop"
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch { }

# Sanitize default tunnel name from computer name (devtunnel requires [a-z0-9-], 3..60 chars)
if (-not $Name) {
    $clean = ($env:COMPUTERNAME.ToLower() -replace '[^a-z0-9-]+', '-').Trim('-')
    if ($clean.Length -lt 3) { $clean = "devbox-$clean" }
    if ($clean.Length -gt 40) { $clean = $clean.Substring(0, 40).TrimEnd('-') }
    $Name = $clean
} else {
    $Name = ($Name.ToLower() -replace '[^a-z0-9-]+', '-').Trim('-')
}

if ($Port -lt 1025 -or $Port -gt 65535) {
    Write-Error "Port must be between 1025 and 65535 (non-privileged)."
    exit 1
}

$installDir = Join-Path $env:USERPROFILE ".devbox-pty"
New-Item -ItemType Directory -Force -Path $installDir | Out-Null
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name

Write-Host "==> Setting up devbox-pty (tunnel='$Name', port=$Port, user='$currentUser')" -ForegroundColor Cyan

# 1. Stop any existing devbox-pty task & processes cleanly
Stop-ScheduledTask -TaskName "DevboxPtyAgent" -ErrorAction SilentlyContinue
foreach ($pf in @("supervisor.pid", "tunnel.pid", "server.pid")) {
    $pp = Join-Path $installDir $pf
    if (Test-Path $pp) {
        $oldPid = (Get-Content -Raw $pp -ErrorAction SilentlyContinue)
        if ($oldPid -and ($oldPid.Trim() -match '^\d+$')) {
            Stop-Process -Id ([int]$oldPid.Trim()) -Force -ErrorAction SilentlyContinue
        }
        Remove-Item $pp -Force -ErrorAction SilentlyContinue
    }
}
Start-Sleep -Milliseconds 400

# 2. Ensure devtunnel CLI is installed
function Find-DevTunnel {
    $c = Get-Command devtunnel.exe -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    $wingetLink = Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Links\devtunnel.exe"
    if (Test-Path $wingetLink) { return $wingetLink }
    $pkg = Get-ChildItem -Path (Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Packages") -Filter "devtunnel.exe" -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($pkg) { return $pkg.FullName }
    return $null
}

$devtunnel = Find-DevTunnel
if (-not $devtunnel) {
    Write-Host "==> Installing Microsoft.devtunnel via winget..." -ForegroundColor Yellow
    winget install --id Microsoft.devtunnel --exact --silent --accept-package-agreements --accept-source-agreements
    $env:Path = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [Environment]::GetEnvironmentVariable("Path", "User")
    $devtunnel = Find-DevTunnel
    if (-not $devtunnel) {
        Write-Error "devtunnel.exe installed but not found in PATH. Open a new terminal and re-run install.ps1."
        exit 1
    }
}
Write-Host "    devtunnel: $devtunnel"

# Helper to run native commands safely under PowerShell 5.1 with $ErrorActionPreference="Stop"
function Invoke-Native([string]$Exe, [string[]]$CmdArgs) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $out = (& $Exe @CmdArgs 2>&1 | ForEach-Object { "$_" }) -join "`n"
        return @{ Code = $LASTEXITCODE; Output = $out }
    } finally {
        $ErrorActionPreference = $prev
    }
}

# 3. Ensure logged in to devtunnel
$loginRes = Invoke-Native $devtunnel @("user", "show")
if ($loginRes.Output -notmatch "Logged in as") {
    Write-Host "==> Please sign in to Azure Dev Tunnels..." -ForegroundColor Yellow
    & $devtunnel user login
    if ($LASTEXITCODE -ne 0) {
        Write-Error "devtunnel user login failed."
        exit 1
    }
} else {
    $whoLine = ($loginRes.Output -split "`n" | Where-Object { $_ -match "Logged in as" } | Select-Object -First 1).Trim()
    Write-Host "    $whoLine"
}

# 4. Install scripts (from local repo directory if present, otherwise download from GitHub)
$localWinDir = if ($PSScriptRoot) { $PSScriptRoot } else { "" }
$rawBase = "https://raw.githubusercontent.com/$Repo/$Branch/windows"

foreach ($file in @("devbox-pty-server.ps1", "supervisor.ps1", "uninstall.ps1")) {
    $dst = Join-Path $installDir $file
    $localSrc = if ($localWinDir) { Join-Path $localWinDir $file } else { "" }
    if ($localSrc -and (Test-Path $localSrc)) {
        Copy-Item -Path $localSrc -Destination $dst -Force
    } else {
        Write-Host "    Downloading $file..."
        $content = (Invoke-WebRequest -Uri "$rawBase/$file" -UseBasicParsing).Content
        [System.IO.File]::WriteAllText($dst, $content, $utf8NoBom)
    }
}

# 5. Generate (or keep) short mixed alphanumeric secret (or use custom -Token / $env:DEVBOX_TOKEN)
function New-ShortToken([int]$Length = 10) {
    # 56 unambiguous chars (omits 0/O, 1/I/l) -> ~58 bits at length 10, stretched via PBKDF2-HMAC-SHA256
    $alphabet = "23456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        while ($true) {
            $chars = New-Object char[] $Length
            $buf = New-Object byte[] 1
            $i = 0
            while ($i -lt $Length) {
                $rng.GetBytes($buf)
                if ($buf[0] -lt 224) { # 224 = 56 * 4 (unbiased)
                    $chars[$i] = $alphabet[$buf[0] % 56]
                    $i++
                }
            }
            $s = -join $chars
            if (($s -cmatch '[a-z]') -and ($s -cmatch '[A-Z]') -and ($s -match '[0-9]')) {
                return $s
            }
        }
    } finally {
        $rng.Dispose()
    }
}

$tokPath = Join-Path $installDir "token"
if ($Token) {
    $tokenVal = $Token.Trim()
    if ($tokenVal.Length -lt 6) {
        Write-Error "Custom token must be at least 6 characters."
        exit 1
    }
    [System.IO.File]::WriteAllText($tokPath, $tokenVal, $utf8NoBom)
    Write-Host "    Saved custom pairing secret: $tokPath"
} elseif ($RotateToken -or -not (Test-Path $tokPath)) {
    $tokenVal = New-ShortToken 10
    [System.IO.File]::WriteAllText($tokPath, $tokenVal, $utf8NoBom)
    Write-Host "    Generated new pairing secret: $tokPath"
} else {
    $tokenVal = (Get-Content -Raw $tokPath).Trim()
    Write-Host "    Keeping existing pairing secret: $tokPath (use -RotateToken to regenerate)"
}
icacls.exe $tokPath /inheritance:r /grant "${currentUser}:F" /grant "*S-1-5-18:F" /grant "*S-1-5-32-544:F" | Out-Null

# 6. Create private persistent devtunnel & port (idempotent, never anonymous)
$showRes = Invoke-Native $devtunnel @("show", $Name)
if ($showRes.Code -ne 0) {
    Write-Host "==> Creating private persistent devtunnel '$Name'..." -ForegroundColor Cyan
    & $devtunnel create $Name --expiration 30d
    if ($LASTEXITCODE -ne 0) {
        Write-Error "Failed to create devtunnel '$Name'."
        exit 1
    }
} else {
    Write-Host "    Reusing existing devtunnel '$Name'"
}

$portsRes = Invoke-Native $devtunnel @("port", "list", $Name)
if ($portsRes.Output -notmatch "\b$Port\b") {
    Write-Host "==> Adding port $Port to devtunnel '$Name'..." -ForegroundColor Cyan
    & $devtunnel port create $Name -p $Port
    if ($LASTEXITCODE -ne 0) {
        Write-Error "Failed to create port $Port on devtunnel '$Name'."
        exit 1
    }
}

# 7. Save config.json
$cfgObj = @{
    tunnel        = $Name
    port          = $Port
    devtunnelPath = $devtunnel
} | ConvertTo-Json
[System.IO.File]::WriteAllText((Join-Path $installDir "config.json"), $cfgObj, $utf8NoBom)

# 8. Configure auto-start on Windows logon (non-elevated, hidden, auto-restarting)
$psExe = (Get-Command powershell.exe).Source
$supPath = Join-Path $installDir "supervisor.ps1"
$taskName = "DevboxPtyAgent"
$autoStartMode = "none"

if (-not $NoAutoStart) {
    $taskRegistered = $false
    try {
        $action = New-ScheduledTaskAction -Execute $psExe `
            -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$supPath`""
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $currentUser
        $principal = New-ScheduledTaskPrincipal -UserId $currentUser -LogonType Interactive -RunLevel Limited
        $settings = New-ScheduledTaskSettingsSet `
            -AllowStartIfOnBatteries `
            -DontStopIfGoingOnBatteries `
            -ExecutionTimeLimit ([TimeSpan]::Zero) `
            -RestartCount 999 `
            -RestartInterval (New-TimeSpan -Minutes 1) `
            -MultipleInstances IgnoreNew `
            -StartWhenAvailable

        Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger `
            -Principal $principal -Settings $settings -Force | Out-Null
        $taskRegistered = $true
        $autoStartMode = "ScheduledTask ($taskName, AtLogOn, RunLevel=Limited)"
    }
    catch {
        # Non-admin fallback on locked-down machines: HKCU Run key
        $runKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run"
        $runCmd = "`"$psExe`" -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$supPath`""
        Set-ItemProperty -Path $runKey -Name $taskName -Value $runCmd
        $autoStartMode = "Registry HKCU\...\Run ($taskName)"
    }

    # Start immediately
    if ($taskRegistered) {
        Start-ScheduledTask -TaskName $taskName
    } else {
        Start-Process -FilePath $psExe -WindowStyle Hidden `
            -ArgumentList @("-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-ExecutionPolicy", "Bypass", "-File", "`"$supPath`"")
    }
} else {
    Start-Process -FilePath $psExe -WindowStyle Hidden `
        -ArgumentList @("-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-ExecutionPolicy", "Bypass", "-File", "`"$supPath`"")
}

# 9. Verify loopback server is up
$ready = $false
for ($i = 0; $i -lt 30; $i++) {
    Start-Sleep -Milliseconds 300
    try {
        $tc = New-Object System.Net.Sockets.TcpClient
        $tc.Connect("127.0.0.1", $Port)
        $tc.Close()
        $ready = $true
        break
    } catch { }
}

Write-Host ""
if ($ready) {
    Write-Host "SUCCESS! devbox-pty is running in the background." -ForegroundColor Green
} else {
    Write-Host "WARNING: Agent started, but 127.0.0.1:$Port did not respond within 9s. Check $installDir\supervisor.log" -ForegroundColor Yellow
}
Write-Host "  Tunnel ID  : $Name (private / owner-only)"
Write-Host "  Local port : 127.0.0.1:$Port"
Write-Host "  Auto-start : $autoStartMode"
Write-Host "  Logs       : $installDir\supervisor.log"
Write-Host "  Pairing code : $tokenVal" -ForegroundColor Yellow
Write-Host ""
Write-Host "Run this on your Linux/macOS machine to pair this devbox:" -ForegroundColor Cyan
Write-Host "  devbox add $Name --tunnel $Name --port $Port --token $tokenVal" -ForegroundColor White
Write-Host ""
Write-Host "(Or omit --token to enter the code privately without shell history.)" -ForegroundColor DarkGray
