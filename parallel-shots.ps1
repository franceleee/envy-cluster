# Split a Phloem Godot screenshot batch across HP-ENVY (local) and HP-ENVY-4700U (worker) in parallel.
# Usage: .\parallel-shots.ps1 -Name all23 -Cell 480 -Columns 4 -Jobs @("attims@1460","aubreville@1460",...)

param(
    [Parameter(Mandatory = $true)][string]$Name,
    [int]$Cell = 480,
    [int]$Columns = 4,
    [Parameter(Mandatory = $true)][string[]]$Jobs,
    [string]$SourceDir = "E:\dev\ai_clones\Phloem-v2-rebuild",
    [string]$HostAlias = "worker"
)

$ErrorActionPreference = "Stop"
if ($Jobs.Count -lt 2) {
    Write-Host "Fewer than 2 jobs; running locally." -ForegroundColor Yellow
    & "$SourceDir\tools\shots.ps1" $Name $Cell $Columns @Jobs
    exit $LASTEXITCODE
}

$mid = [math]::Ceiling($Jobs.Count / 2)
$localJobs  = $Jobs[0..($mid - 1)]
$remoteJobs = $Jobs[$mid..($Jobs.Count - 1)]
$repoName   = Split-Path -Leaf $SourceDir

Write-Host "Splitting $($Jobs.Count) shots: $($localJobs.Count) on HP-ENVY, $($remoteJobs.Count) on $HostAlias..." -ForegroundColor Cyan

# Sync latest repo to worker first
& "$PSScriptRoot\worker-sync.ps1" -SourceDir $SourceDir -RepoName $repoName -HostAlias $HostAlias
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

# Launch remote half as a background PowerShell job
$remoteJobsArg = ($remoteJobs | ForEach-Object { "'$_'" }) -join ' '
$remoteCmd = @"
`$envFile = if (Test-Path E:\dev\worker\worker-env.json) { 'E:\dev\worker\worker-env.json' } else { 'C:\dev\worker\worker-env.json' }
`$cfg = Get-Content `$envFile | ConvertFrom-Json
`$root = Join-Path `$cfg.repos_dir '$repoName'
`$godot = Get-ChildItem -Path `$cfg.toolchains_dir -Recurse -Filter 'Godot_*_console.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not `$godot) { Write-Error 'Godot console exe not found on worker'; exit 1 }
New-Item -ItemType Directory -Path "`$root\scratch" -Force | Out-Null
& `$godot.FullName --path "`$root\godot_demo" --script res://tests/shots.gd -- "`$root\scratch\${Name}_part2.png" $Cell $Columns $remoteJobsArg
"@

$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($remoteCmd))
$remoteJob = Start-Job -ScriptBlock {
    param($h, $enc)
    ssh $h "powershell -NoProfile -EncodedCommand $enc"
} -ArgumentList $HostAlias, $encoded

# Run local half at the same time
Write-Host "[HP-ENVY] Rendering part 1 ($($localJobs.Count) shots)..."
& "$SourceDir\tools\shots.ps1" "${Name}_part1" $Cell $Columns @localJobs

# Wait for worker half
Write-Host "[$HostAlias] Waiting for part 2 ($($remoteJobs.Count) shots)..."
$remoteOut = Receive-Job -Job $remoteJob -Wait -AutoRemoveJob
$remoteOut

# Pull part 2 back to HP-ENVY
$remoteRoot = (ssh $HostAlias 'powershell -NoProfile -Command "if (Test-Path E:\dev\worker\worker-env.json) { (Get-Content E:\dev\worker\worker-env.json | ConvertFrom-Json).repos_dir } else { ''E:\dev\worker\repos'' }"' ).Trim()
$part1 = Join-Path $SourceDir "scratch\${Name}_part1.png"
$part2 = Join-Path $SourceDir "scratch\${Name}_part2.png"
scp "${HostAlias}:$remoteRoot/$repoName/scratch/${Name}_part2.png" "$part2"

Write-Host "Done! Saved:" -ForegroundColor Green
Write-Host "  Part 1 (HP-ENVY):       $part1"
Write-Host "  Part 2 (HP-ENVY-4700U): $part2"
