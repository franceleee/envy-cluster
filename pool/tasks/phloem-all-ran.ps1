# The last word on a batch of tests: did every test run, and did all PCs find the same tests? Remembers the slow ones for next time.
param([string]$SlowFile, [Parameter(ValueFromRemainingArguments)][string[]]$Outputs)

$ErrorActionPreference = "Stop"
$all = @(); $ran = @{}
foreach ($f in $Outputs) {
    if ($f -match '[\\/]all\.txt$') { $all += , [IO.File]::ReadAllLines($f) }
    if ($f -match '[\\/]ran\.txt$') { [IO.File]::ReadAllLines($f) | ForEach-Object { $k, $v = $_ -split "\|"; $ran[$k] = [double]::Parse($v, [cultureinfo]::InvariantCulture) } }
}
if (-not $all -or -not $all[0]) { "no list of tests"; exit 1 }
foreach ($list in $all) { if (Compare-Object $all[0] $list) { "the PCs do not have the same tests"; exit 1 } }
$missing = @($all[0] | Where-Object { -not $ran.ContainsKey($_) })
if ($missing) { "$($missing.Count) of $($all[0].Count) tests did not run: $(($missing | Select-Object -First 3) -join ', ')"; exit 1 }
$slow = @($ran.GetEnumerator() | Where-Object Value -gt 3 | Sort-Object Value -Descending | Select-Object -First 40 | ForEach-Object Key)
# Never empty: an empty word would get lost on a command line.
if ($slow) { [IO.File]::WriteAllText($SlowFile, ($slow -join ";")) }
exit 0
