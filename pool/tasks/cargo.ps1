# Runs what cargo.cs handed in, in the copy of the project. $env:POOL_CARGO: the folder in it, the words for cargo, and settings.
param([string]$Cargo, [string]$Files)
$all = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($env:POOL_CARGO)) -split "`n"
foreach ($x in $all | Select-Object -Skip 2) { $n, $v = $x -split "=", 2; [Environment]::SetEnvironmentVariable($n, $v) }
$env:POOL_CARGO = $null
$env:PATH = "$(Split-Path $Cargo);$env:PATH"
$how = New-Object Diagnostics.ProcessStartInfo $Cargo.Replace("/", "\"), $all[1]
$how.UseShellExecute = $false
$how.WorkingDirectory = (Join-Path $Files $all[0]).Replace("/", "\")
$p = [Diagnostics.Process]::Start($how); $p.WaitForExit()
exit $p.ExitCode
