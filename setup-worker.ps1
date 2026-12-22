# One-shot setup script for the HP-ENVY-4700U worker laptop.
# Safe to re-run anytime (including after an SSD swap or Windows reinstall).
# Right-click -> "Run with PowerShell" (it will ask for Admin permission automatically).

param(
    [string]$WorkRoot = ""
)

$ErrorActionPreference = "Stop"

# Auto-elevate to Administrator if not already running elevated
$isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host "Requesting Administrator permission..." -ForegroundColor Yellow
    $argList = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    if ($WorkRoot) { $argList += " -WorkRoot `"$WorkRoot`"" }
    Start-Process powershell.exe -Verb RunAs -ArgumentList $argList
    exit 0
}

$PubKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIvIgL81ePCms3za4OrnX9pZJ+VN4cLMuonGKrjCsk8n franz@HP-ENVY-cluster"

Write-Host "=== HP-ENVY-4700U Worker Setup ===" -ForegroundColor Cyan

# 1. Install OpenSSH Server if missing
Write-Host "[1/6] Checking OpenSSH Server..."
$cap = Get-WindowsCapability -Online | Where-Object Name -like "OpenSSH.Server*"
if ($cap.State -ne "Installed") {
    Write-Host "  Installing OpenSSH Server..."
    Add-WindowsCapability -Online -Name $cap.Name | Out-Null
}
Write-Host "  OpenSSH Server is installed." -ForegroundColor Green

# 2. Enable and start sshd service
Write-Host "[2/6] Enabling sshd service..."
Set-Service -Name sshd -StartupType Automatic
Start-Service sshd
Write-Host "  sshd is running (Automatic startup)." -ForegroundColor Green

# 3. Allow SSH port 22 on Private (LAN) network only
Write-Host "[3/6] Configuring LAN firewall rule for port 22..."
$ruleName = "OpenSSH-Server-In-LAN"
$existing = Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue
if (-not $existing) {
    New-NetFirewallRule -Name $ruleName -DisplayName "OpenSSH Server (LAN Private)" -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 -Profile Private | Out-Null
} else {
    Set-NetFirewallRule -Name $ruleName -Enabled True -Profile Private | Out-Null
}
Write-Host "  Firewall rule active (TCP 22, Private LAN only)." -ForegroundColor Green

# 4. Set PowerShell as default SSH shell
Write-Host "[4/6] Setting PowerShell as default SSH shell..."
# Skip the Microsoft Store alias (WindowsApps\pwsh.exe): it is a 0-byte shortcut that sshd cannot run commands through.
$pwsh = Get-Command pwsh.exe -All -ErrorAction SilentlyContinue | Where-Object { $_.Source -notlike "*\WindowsApps\*" } | Select-Object -First 1
$shellPath = if ($pwsh) { $pwsh.Source } else { "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe" }
New-ItemProperty -Path "HKLM:\SOFTWARE\OpenSSH" -Name DefaultShell -Value $shellPath -PropertyType String -Force | Out-Null
Write-Host "  Default SSH shell: $shellPath" -ForegroundColor Green

# 5. Install HP-ENVY public key (both Admin and User locations)
Write-Host "[5/6] Installing SSH public key..."
$adminKeysPath = "C:\ProgramData\ssh\administrators_authorized_keys"
if (-not (Test-Path "C:\ProgramData\ssh")) { New-Item -ItemType Directory -Path "C:\ProgramData\ssh" -Force | Out-Null }
$existingAdminKeys = if (Test-Path $adminKeysPath) { Get-Content $adminKeysPath -ErrorAction SilentlyContinue } else { @() }
if ($existingAdminKeys -notcontains $PubKey) {
    Add-Content -Path $adminKeysPath -Value $PubKey -Encoding UTF8
}
# Windows OpenSSH requires strict ACLs on administrators_authorized_keys
icacls.exe $adminKeysPath /inheritance:r /grant "Administrators:F" /grant "SYSTEM:F" | Out-Null

$userSshDir = Join-Path $env:USERPROFILE ".ssh"
$userKeysPath = Join-Path $userSshDir "authorized_keys"
if (-not (Test-Path $userSshDir)) { New-Item -ItemType Directory -Path $userSshDir -Force | Out-Null }
$existingUserKeys = if (Test-Path $userKeysPath) { Get-Content $userKeysPath -ErrorAction SilentlyContinue } else { @() }
if ($existingUserKeys -notcontains $PubKey) {
    Add-Content -Path $userKeysPath -Value $PubKey -Encoding UTF8
}
Restart-Service sshd
Write-Host "  SSH public key installed and sshd restarted." -ForegroundColor Green

# 6. Create worker directories mirroring E:\dev layout
Write-Host "[6/6] Preparing worker workspace directories..."
if (-not $WorkRoot) {
    $eDrive = Get-PSDrive -Name E -ErrorAction SilentlyContinue
    if ($eDrive -and $eDrive.Free -gt 20GB) {
        $WorkRoot = "E:\dev\worker"
        $ToolchainsDir = "E:\dev\toolchains"
    } else {
        $WorkRoot = "C:\dev\worker"
        $ToolchainsDir = "C:\dev\toolchains"
    }
} else {
    $ToolchainsDir = Join-Path (Split-Path $WorkRoot -Parent) "toolchains"
}
$dirs = @(
    $WorkRoot,
    (Join-Path $WorkRoot "repos"),
    (Join-Path $WorkRoot "cargo-target"),
    $ToolchainsDir
)
foreach ($d in $dirs) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

$envInfo = [ordered]@{
    hostname        = $env:COMPUTERNAME
    user            = $env:USERNAME
    work_root       = $WorkRoot
    repos_dir       = (Join-Path $WorkRoot "repos")
    cargo_target    = (Join-Path $WorkRoot "cargo-target")
    toolchains_dir  = $ToolchainsDir
    setup_timestamp = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
}
$envInfo | ConvertTo-Json | Set-Content -Path (Join-Path $WorkRoot "worker-env.json") -Encoding UTF8

# Report network + installed tools
Write-Host ""
Write-Host "=== Setup Complete ===" -ForegroundColor Green
$ips = Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -notlike "127.*" -and $_.IPAddress -notlike "169.254.*" } | Select-Object -ExpandProperty IPAddress
Write-Host "Hostname:   $env:COMPUTERNAME"
Write-Host "Username:   $env:USERNAME"
Write-Host "LAN IP(s):  $($ips -join ', ')"
Write-Host "Work Root:  $WorkRoot"
Write-Host ""
Write-Host "Installed tools check:" -ForegroundColor Cyan
foreach ($t in @("git", "cargo", "rustc", "python", "ffmpeg", "blender")) {
    $cmd = Get-Command $t -ErrorAction SilentlyContinue
    $status = if ($cmd) { "OK ($($cmd.Source))" } else { "not in PATH" }
    Write-Host ("  {0,-10} {1}" -f $t, $status)
}
Write-Host ""
Write-Host "You can now test from HP-ENVY with:  ssh worker hostname" -ForegroundColor Yellow
Read-Host "Press Enter to close"
