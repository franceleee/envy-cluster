# One-shot setup script to enable OpenSSH Server on HP-ENVY (main laptop)
# so HP-ENVY-4700U (and later the 2080 Ti desktop) can SSH back into HP-ENVY.
# Run in PowerShell: powershell -ExecutionPolicy Bypass -File E:\dev\programs\envy-cluster\setup-main-sshd.ps1

$ErrorActionPreference = "Stop"

# Auto-elevate to Administrator if needed
$isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host "Requesting Administrator permission..." -ForegroundColor Yellow
    Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    exit 0
}

$WorkerPubKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAyynQ0/sNuqrMPxp4BihIti3bb3T+HbyDvl+Aq1vFA3 ranzc@HP-ENVY-4700U-cluster"

Write-Host "=== HP-ENVY (Main) OpenSSH Server Setup ===" -ForegroundColor Cyan

# 1. Install OpenSSH Server if missing (with winget fallback for Win 11 Insider Preview)
Write-Host "[1/5] Checking OpenSSH Server..."
if (-not (Get-Service sshd -ErrorAction SilentlyContinue)) {
    $cap = Get-WindowsCapability -Online | Where-Object Name -like "OpenSSH.Server*"
    if ($cap -and $cap.State -ne "Installed") {
        Write-Host "  Trying Windows Optional Feature OpenSSH.Server..."
        try { Add-WindowsCapability -Online -Name $cap.Name -ErrorAction Stop | Out-Null } catch {}
    }
}
if (-not (Get-Service sshd -ErrorAction SilentlyContinue)) {
    Write-Host "  Optional Feature did not register sshd; installing Microsoft.OpenSSH.Preview via winget..." -ForegroundColor Yellow
    winget install --id Microsoft.OpenSSH.Preview --accept-package-agreements --accept-source-agreements
    if (-not (Get-Service sshd -ErrorAction SilentlyContinue)) {
        $installScript = "C:\Program Files\OpenSSH\install-sshd.ps1"
        if (Test-Path $installScript) { & $installScript }
    }
}
if (-not (Get-Service sshd -ErrorAction SilentlyContinue)) {
    Write-Error "sshd service still not found after install."
    exit 1
}
Write-Host "  OpenSSH Server is installed." -ForegroundColor Green

# 2. Enable and start sshd
Write-Host "[2/5] Enabling sshd service..."
Set-Service -Name sshd -StartupType Automatic
Start-Service sshd
Write-Host "  sshd is running (Automatic startup)." -ForegroundColor Green

# 3. Allow SSH port 22 on Private (LAN) network only
Write-Host "[3/5] Configuring LAN firewall rule for port 22..."
$ruleName = "OpenSSH-Server-In-LAN"
$existing = Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue
if (-not $existing) {
    New-NetFirewallRule -Name $ruleName -DisplayName "OpenSSH Server (LAN Private)" -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 -Profile Private | Out-Null
} else {
    Set-NetFirewallRule -Name $ruleName -Enabled True -Profile Private | Out-Null
}
Write-Host "  Firewall rule active (TCP 22, Private LAN only)." -ForegroundColor Green

# 4. Set PowerShell as default SSH shell
Write-Host "[4/5] Setting PowerShell as default SSH shell..."
# Skip the Microsoft Store alias (WindowsApps\pwsh.exe): it is a 0-byte shortcut that sshd cannot run commands through.
$pwsh = Get-Command pwsh.exe -All -ErrorAction SilentlyContinue | Where-Object { $_.Source -notlike "*\WindowsApps\*" } | Select-Object -First 1
$shellPath = if ($pwsh) { $pwsh.Source } else { "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe" }
New-ItemProperty -Path "HKLM:\SOFTWARE\OpenSSH" -Name DefaultShell -Value $shellPath -PropertyType String -Force | Out-Null
Write-Host "  Default SSH shell: $shellPath" -ForegroundColor Green

# 5. Install HP-ENVY-4700U public key
Write-Host "[5/5] Installing HP-ENVY-4700U SSH public key..."
$adminKeysPath = "C:\ProgramData\ssh\administrators_authorized_keys"
if (-not (Test-Path "C:\ProgramData\ssh")) { New-Item -ItemType Directory -Path "C:\ProgramData\ssh" -Force | Out-Null }
$existingAdminKeys = if (Test-Path $adminKeysPath) { Get-Content $adminKeysPath -ErrorAction SilentlyContinue } else { @() }
if ($existingAdminKeys -notcontains $WorkerPubKey) {
    Add-Content -Path $adminKeysPath -Value $WorkerPubKey -Encoding UTF8
}
icacls.exe $adminKeysPath /inheritance:r /grant "Administrators:F" /grant "SYSTEM:F" | Out-Null

$userSshDir = Join-Path $env:USERPROFILE ".ssh"
$userKeysPath = Join-Path $userSshDir "authorized_keys"
if (-not (Test-Path $userSshDir)) { New-Item -ItemType Directory -Path $userSshDir -Force | Out-Null }
$existingUserKeys = if (Test-Path $userKeysPath) { Get-Content $userKeysPath -ErrorAction SilentlyContinue } else { @() }
if ($existingUserKeys -notcontains $WorkerPubKey) {
    Add-Content -Path $userKeysPath -Value $WorkerPubKey -Encoding UTF8
}
Restart-Service sshd
Write-Host "  Public key installed and sshd restarted." -ForegroundColor Green

Write-Host ""
Write-Host "=== Two-Way SSH Ready ===" -ForegroundColor Green
Write-Host "Test from HP-ENVY-4700U with:  ssh main hostname" -ForegroundColor Yellow
Read-Host "Press Enter to close"
