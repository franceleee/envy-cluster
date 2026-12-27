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
# "films: 55 passed, 0 failed", or without the part in front.
$ending = '^(\w+: )?\d+ passed, \d+ failed'
Clear-Own
New-Item -ItemType Directory $own -Force | Out-Null
foreach ($d in Get-ChildItem $Files.Replace("/", "\") -Directory) { if ($d.Name -ne "saves") { New-Item -ItemType Junction "$own\$($d.Name)" -Target $d.FullName | Out-Null } }
# And the loose files, such as genera.json: without that one no game opens.
Get-ChildItem $Files.Replace("/", "\") -File | Copy-Item -Destination $own
# The demo wants a file for its picture, the films which part to do, the others a folder.
$runs = switch ($Check) { "verify_demo" { "$Out\demo.png" } "verify_films" { "films", "scenes" } default { $Out } }
$said = @(); $code = 0; $ends = 0
# Without sound (Dummy): a hidden desktop hides the window, but the game still played through the speakers. When a PC is
# switched off, its checks go on to the next one, and the noise went with them (Franz, 2026-12-26).
foreach ($to in @($runs)) {
    $one = @(& $Godot --audio-driver Dummy --path "$own\godot_demo" --script "res://tests/$Check.gd" -- $to 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { $code = $LASTEXITCODE }
    if ($one -match $ending) { $ends++ }
    $said += $one
}
Clear-Own
[IO.File]::WriteAllLines("$Out\$Check.txt", [string[]]$said)
$bad = @($said | Where-Object { $_ -match '^FAIL|SCRIPT ERROR|SHADER ERROR|Parse Error' })
$end = @($said | Where-Object { $_ -match $ending })
if ($ends -lt @($runs).Count) { $end += "it stopped before the end" }
if ($code -ne 0 -or $bad -or $ends -lt @($runs).Count) {
    $bad | Select-Object -First 2
    $end -join ", "
    exit 1
}
$end -join ", "
exit 0
