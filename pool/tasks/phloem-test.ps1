# Runs a share of Phloem's Rust tests, such as "Tests 3 of 24": of the list of all tests, every 24th starting from the 3rd.
# $Slow are the tests that took longest last time, separated by ";". They come first in the list, so no PC starts a long one at the end.
# Leaves in $Out: ran.txt with the tests that passed and their seconds, all.txt with the whole list, and what the tests printed.
param([string]$Cache, [string]$Out, [string]$Share, [string]$Slow)

$ErrorActionPreference = "Continue"
if ($Share -notmatch '(\d+) of (\d+)$') { "not a share: $Share"; exit 1 }
$first = [int]$Matches[1] - 1; $of = [int]$Matches[2]
$all = [IO.File]::ReadAllLines("$Cache\tests.txt")
$early = @($Slow -split ";" | Where-Object { $_ -in $all })
$order = $early + @($all | Where-Object { $_ -notin $early })
$mine = @(for ($i = $first; $i -lt $order.Count; $i += $of) { $order[$i] })
$where = @{}; [IO.File]::ReadAllLines("$Cache\programs.txt") | ForEach-Object { $k, $v = $_ -split "\|"; $where[$k] = $v }

# Lets the test programs tell how long each test took. Set only here, because it would make cargo compile everything again.
$env:RUSTC_BOOTSTRAP = "1"
$ran = @(); $bad = @()
foreach ($program in $mine | Group-Object { ($_ -split " ")[0] }) {
    $names = @($program.Group | ForEach-Object { ($_ -split " ", 2)[1] })
    $said = & $where[$program.Name] --exact @names -Z unstable-options --report-time 2>&1 | ForEach-Object { "$_" }
    $code = $LASTEXITCODE
    [IO.File]::WriteAllLines("$Out\$($program.Name).txt", [string[]]$said)
    # An ignored test counts as seen: cargo test leaves it out too.
    $ok = @{}
    foreach ($line in $said) { if ($line -match '^test (.+?)( - should panic)? \.\.\. (ok|ignored).*?(<([\d.]+)s>)?$') { $ok[$Matches[1]] = if ($Matches[5]) { $Matches[5] } else { "0" } } }
    $ran += $ok.Keys | ForEach-Object { "$($program.Name) $_|$($ok[$_])" }
    $missing = @($names | Where-Object { -not $ok.ContainsKey($_) })
    if ($code -ne 0 -or $missing) {
        $why = @($said | Where-Object { $_ -match 'problems$|panicked at' } | Select-Object -First 2) -join " "
        $bad += "$($program.Name) $($missing -join ', '): exit code $code. $why"
    }
}
[IO.File]::WriteAllLines("$Out\ran.txt", [string[]]$ran)
[IO.File]::WriteAllLines("$Out\all.txt", [string[]]$all)
$bad | Select-Object -First 3
if ($bad) { exit 1 }
exit 0
