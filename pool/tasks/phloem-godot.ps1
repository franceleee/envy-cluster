# Runs one of Phloem's Godot checks, such as verify_game. Leaves its log and pictures in $Out.
param([string]$Files, [string]$Cache, [string]$Out, [string]$Godot, [string]$Check)

$ErrorActionPreference = "Continue"
# Its own folder with links to the copy, so every check has its own saves. Together they fail now and then:
# verify_game saves a test game while verify_setup looks whether nothing was saved.
$own = "$Cache\godot\$Check".Replace("/", "\")
function Clear-Own {
    if (-not (Test-Path $own)) { return }
    # Delete takes away a link itself, never what it points to.
    foreach ($d in Get-ChildItem $own -Directory -Force) { if ($d.Attributes -band [IO.FileAttributes]::ReparsePoint) { [IO.Directory]::Delete($d.FullName) } }
    if (-not (Get-ChildItem $own -Directory -Force | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint })) { Remove-Item $own -Recurse -Force }
}
Clear-Own
New-Item -ItemType Directory $own -Force | Out-Null
foreach ($d in Get-ChildItem $Files.Replace("/", "\") -Directory) { if ($d.Name -ne "saves") { New-Item -ItemType Junction "$own\$($d.Name)" -Target $d.FullName | Out-Null } }
# And the loose files, such as genera.json: without that one no game opens.
Get-ChildItem $Files.Replace("/", "\") -File | Copy-Item -Destination $own
# The demo wants a file for its picture, the others a folder.
$to = if ($Check -eq "verify_demo") { "$Out\demo.png" } else { $Out }
$said = & $Godot --path "$own\godot_demo" --script "res://tests/$Check.gd" -- $to 2>&1 | ForEach-Object { "$_" }
$code = $LASTEXITCODE
Clear-Own
[IO.File]::WriteAllLines("$Out\$Check.txt", [string[]]$said)
$bad = @($said | Where-Object { $_ -match '^FAIL|SCRIPT ERROR|SHADER ERROR|Parse Error' })
$end = @($said | Where-Object { $_ -match '^\d+ passed, \d+ failed' })
if ($code -ne 0 -or $bad -or -not $end) {
    $bad | Select-Object -First 2
    if ($end) { $end[-1] } else { "it stopped before the end" }
    exit 1
}
$end[-1]
exit 0
