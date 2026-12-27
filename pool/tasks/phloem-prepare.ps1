# Compiles a copy of Phloem on this PC, for all tasks of a batch. Pool.Lock makes sure that nothing else uses $Cache meanwhile.
# In $Cache:
#   project       the copy, always in this same folder: only then compiling after a small change takes seconds. The tests read their plants there.
#   target        what was compiled
#   tests.txt     all tests, programs.txt where the program of each is
# The library also goes into $Files, where Godot looks for it.
param([string]$Files, [string]$Cache, [string]$Cargo, [string]$Godot, [int]$Threads)

$ErrorActionPreference = "Continue"
$Files = $Files.Replace("/", "\"); $Cache = $Cache.Replace("/", "\"); $src = "$Cache\project"
$env:CARGO_TARGET_DIR = "$Cache\target"
$env:PATH = "$(Split-Path $Cargo);$env:PATH"
$clock = [Diagnostics.Stopwatch]::StartNew()
Remove-Item "$Cache\times.txt" -ErrorAction SilentlyContinue
function Write-Time([string]$What) { Add-Content "$Cache\times.txt" "$([math]::Round($clock.Elapsed.TotalSeconds, 1)) s: $What" }
function Stop-Here([string[]]$Why) { $Why | ForEach-Object { [Console]::WriteLine($_) }; exit 1 }

# Code by content, with a new date only for what differs: that is how cargo knows what to compile.
New-Item -ItemType Directory "$src\crates" -Force | Out-Null
$code = @(Get-ChildItem "$Files\crates" -Recurse -File) + @(Get-Item "$Files\Cargo.toml", "$Files\Cargo.lock")
$keep = @{}
foreach ($f in $code) {
    $to = $src + $f.FullName.Substring((Get-Item $Files).FullName.Length)
    $keep[$to] = $true
    if ((Test-Path -LiteralPath $to) -and (Get-FileHash -LiteralPath $to).Hash -eq (Get-FileHash -LiteralPath $f.FullName).Hash) { continue }
    New-Item -ItemType Directory (Split-Path $to) -Force | Out-Null
    [IO.File]::WriteAllBytes($to, [IO.File]::ReadAllBytes($f.FullName))
}
Get-ChildItem "$src\crates" -Recurse -File | Where-Object { -not $keep[$_.FullName] } | Remove-Item -Force
# An empty folder left behind would still count as a crate.
Get-ChildItem "$src\crates" -Directory | Where-Object { -not (Test-Path "$Files\crates\$($_.Name)") } | Remove-Item -Recurse -Force
# The rest simply the same as in the copy.
robocopy $Files $src /MIR /MT:8 /XD "$Files\crates" "$src\crates" "$Files\target" /XF Cargo.toml Cargo.lock /R:2 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null
if ($LASTEXITCODE -ge 8) { Stop-Here "could not copy the files ($LASTEXITCODE)" }
Write-Time "files ready"

$words = "build", "--workspace", "--all-targets", "--locked", "--jobs", $Threads, "--manifest-path", "$src\Cargo.toml"
$out = & $Cargo @words --message-format json 2>$null
$code = $LASTEXITCODE
$said = @($out | Where-Object { $_ -like '{*' } | ForEach-Object { $_ | ConvertFrom-Json })
if ($code -ne 0) {
    $wrong = @($said | Where-Object { $_.message.level -eq "error" -and $_.message.spans } |
        ForEach-Object { "$($_.message.spans[0].file_name):$($_.message.spans[0].line_start): $($_.message.message)" } | Select-Object -Unique -First 3)
    # Not about the code, such as a lock file that does not fit.
    if (-not $wrong) { $wrong = @(& $Cargo @words 2>&1 | ForEach-Object { "$_" } | Where-Object { $_ -match "^error" } | Select-Object -First 3) }
    Stop-Here $wrong
}
Write-Time "compiled"

$programs = @(); $tests = @()
foreach ($t in $said | Where-Object { $_.executable -and $_.profile.test }) {
    # Such as phloem_sim-growth: the crate and the file with tests.
    $name = "$(Split-Path (Split-Path $t.manifest_path) -Leaf)-$($t.target.name)"
    if ($t.target.kind -contains "bin") { $name += "-bin" }
    $programs += "$name|$($t.executable)"
    $tests += & $t.executable --list 2>$null | Where-Object { $_ -match ": test$" } | ForEach-Object { "$name $($_ -replace ': test$')" }
}
if (-not $tests) { Stop-Here "found no tests" }
[IO.File]::WriteAllLines("$Cache\programs.txt", [string[]]$programs)
[Array]::Sort($tests, [StringComparer]::Ordinal)
[IO.File]::WriteAllLines("$Cache\tests.txt", [string[]]$tests)
Write-Time "tests listed"

# The library is large, so only the copy in use has one. The mark says that it came from here, not with the files.
foreach ($mark in Get-ChildItem "$(Split-Path $Files)\*\target\from-pool") { Remove-Item "$($mark.DirectoryName)\debug\phloem_gdext.dll", $mark.FullName -ErrorAction SilentlyContinue }
New-Item -ItemType Directory "$Files\target\debug" -Force | Out-Null
[IO.File]::WriteAllText("$Files\target\from-pool", "")
Copy-Item "$Cache\target\debug\phloem_gdext.dll" "$Files\target\debug"
if (-not (Test-Path "$Files\target\debug\phloem_gdext.dll")) { Stop-Here "no phloem_gdext.dll was made" }

# Godot only learns the names in new scripts in its editor. If the copy came without some, it has to look.
$known = "$Files\godot_demo\.godot\global_script_class_cache.cfg"
$names = @(Get-ChildItem "$Files\godot_demo" -Recurse -Filter *.gd | Select-String '^class_name\s+(\w+)' | ForEach-Object { $_.Matches[0].Groups[1].Value })
$has = if (Test-Path $known) { [IO.File]::ReadAllText($known) } else { "" }
if (-not (Test-Path "$Files\godot_demo\.godot\extension_list.cfg") -or ($names | Where-Object { $has -notmatch "&`"$_`"" })) {
    & $Godot --headless --audio-driver Dummy --path "$Files\godot_demo" --import 2>&1 | Out-Null
    Write-Time "Godot looked for new scripts"
}
Write-Time "done"
exit 0
