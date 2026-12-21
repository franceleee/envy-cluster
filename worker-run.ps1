# Run any PowerShell command on the HP-ENVY-4700U worker laptop.
# Usage: .\worker-run.ps1 "cargo --version"

param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$Command,
    [string]$HostAlias = "worker"
)

$fullCmd = "`$ProgressPreference = 'SilentlyContinue'; $Command"
$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($fullCmd))
ssh $HostAlias "powershell -NoProfile -EncodedCommand $encoded"
exit $LASTEXITCODE
