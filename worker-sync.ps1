# Sync a local project folder to HP-ENVY-4700U over SSH (fast, skips target/ and .godot/).
# Usage: .\worker-sync.ps1 [-SourceDir "E:\dev\ai_clones\Phloem-v2-rebuild"] [-RepoName "Phloem-v2-rebuild"]

param(
    [string]$SourceDir = "E:\dev\ai_clones\Phloem-v2-rebuild",
    [string]$RepoName = "",
    [string]$HostAlias = "worker"
)

$ErrorActionPreference = "Stop"
if (-not (Test-Path $SourceDir)) {
    Write-Error "Source directory not found: $SourceDir"
    exit 1
}
if (-not $RepoName) {
    $RepoName = Split-Path -Leaf $SourceDir
}

# Ask worker where its repos dir is
$remoteRoot = (ssh $HostAlias 'powershell -NoProfile -Command "if (Test-Path E:\dev\worker\worker-env.json) { (Get-Content E:\dev\worker\worker-env.json | ConvertFrom-Json).repos_dir } elseif (Test-Path C:\dev\worker\worker-env.json) { (Get-Content C:\dev\worker\worker-env.json | ConvertFrom-Json).repos_dir } else { ''E:\dev\worker\repos'' }"' ).Trim()
$remoteDir = "$remoteRoot\$RepoName"

Write-Host "Syncing $SourceDir -> ${HostAlias}:$remoteDir ..." -ForegroundColor Cyan

# Ensure remote folder exists
ssh $HostAlias "powershell -NoProfile -Command `"New-Item -ItemType Directory -Path '$remoteDir' -Force | Out-Null`""

# Stream a tar archive over SSH (built-in Windows tar.exe), excluding heavy/generated dirs
$tarArgs = @(
    "-C", $SourceDir,
    "--exclude=.git",
    "--exclude=target",
    "--exclude=.godot",
    "--exclude=scratch",
    "--exclude=review",
    "--exclude=art_inbox",
    "-cf", "-", "."
)

& tar.exe @tarArgs | ssh $HostAlias "tar.exe -xf - -C `"$remoteDir`""
if ($LASTEXITCODE -ne 0) {
    Write-Error "Sync failed with exit code $LASTEXITCODE"
    exit $LASTEXITCODE
}

Write-Host "Sync complete." -ForegroundColor Green
