# Sync Phloem-v2-rebuild to HP-ENVY-4700U, run Rust + Godot checks there, and pull demo.png back.
# Keeps HP-ENVY completely free for coding and interactive work.
# Usage: .\worker-check.ps1 [-SourceDir "E:\dev\ai_clones\Phloem-v2-rebuild"]

param(
    [string]$SourceDir = "E:\dev\ai_clones\Phloem-v2-rebuild",
    [string]$HostAlias = "worker"
)

$ErrorActionPreference = "Stop"
$repoName = Split-Path -Leaf $SourceDir

# 1. Sync source tree (skips target/ and .godot/)
& "$PSScriptRoot\worker-sync.ps1" -SourceDir $SourceDir -RepoName $repoName -HostAlias $HostAlias
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

# 2. Run Rust build + tests + Godot headless verification on worker
Write-Host "Running build & checks on $HostAlias..." -ForegroundColor Cyan
$remoteCmd = @"
`$envFile = if (Test-Path E:\dev\worker\worker-env.json) { 'E:\dev\worker\worker-env.json' } else { 'C:\dev\worker\worker-env.json' }
`$cfg = Get-Content `$envFile | ConvertFrom-Json
`$root = Join-Path `$cfg.repos_dir '$repoName'
`$env:CARGO_TARGET_DIR = `$cfg.cargo_target
if (Test-Path (Join-Path `$cfg.toolchains_dir 'cargo-home\bin')) {
    `$env:CARGO_HOME = Join-Path `$cfg.toolchains_dir 'cargo-home'
    `$env:RUSTUP_HOME = Join-Path `$cfg.toolchains_dir 'rustup-home'
    `$env:PATH = "`$env:CARGO_HOME\bin;`$env:PATH"
}

Write-Host '[worker] cargo build --workspace'
cargo build --workspace --manifest-path "`$root\Cargo.toml"
if (`$LASTEXITCODE -ne 0) { exit `$LASTEXITCODE }

Write-Host '[worker] cargo test --workspace'
cargo test --workspace --manifest-path "`$root\Cargo.toml"
if (`$LASTEXITCODE -ne 0) { exit `$LASTEXITCODE }

`$godot = Get-ChildItem -Path `$cfg.toolchains_dir -Recurse -Filter 'Godot_*_console.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
if (`$godot) {
    Write-Host "[worker] Godot verify_demo (`$(`$godot.Name))"
    New-Item -ItemType Directory -Path "`$root\scratch" -Force | Out-Null
    & `$godot.FullName --path "`$root\godot_demo" --script res://tests/verify_demo.gd -- "`$root\scratch\demo.png"
    exit `$LASTEXITCODE
} else {
    Write-Host '[worker] Godot console exe not found in toolchains dir; skipping Godot check.' -ForegroundColor Yellow
}
"@

& "$PSScriptRoot\worker-run.ps1" -Command $remoteCmd -HostAlias $HostAlias
$code = $LASTEXITCODE

# 3. Pull back worker demo.png if generated
$remoteRoot = (ssh $HostAlias 'powershell -NoProfile -Command "if (Test-Path E:\dev\worker\worker-env.json) { (Get-Content E:\dev\worker\worker-env.json | ConvertFrom-Json).repos_dir } else { ''E:\dev\worker\repos'' }"' ).Trim()
$localOut = Join-Path $SourceDir "scratch\worker_demo.png"
scp "${HostAlias}:$remoteRoot/$repoName/scratch/demo.png" "$localOut" 2>$null
if ($LASTEXITCODE -eq 0) {
    Write-Host "Saved worker screenshot to: $localOut" -ForegroundColor Green
}

exit $code
