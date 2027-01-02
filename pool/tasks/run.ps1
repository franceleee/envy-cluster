# Runs one command for "pool run". It comes in through the environment, so quotes in it cannot go wrong.
[Console]::OutputEncoding = New-Object Text.UTF8Encoding $false
# The folder of the project comes last, so "go.cmd" works as well as ".\go.cmd".
$env:PATH = "$env:POOL_TOOLS;$env:PATH;$((Get-Location).ProviderPath)"
$command = $env:POOL_COMMAND.Replace("{item}", $env:POOL_ITEM)
$first = [Management.Automation.PSParser]::Tokenize($command, [ref]$null) | Where-Object { $_.Type -eq "Command" } | Select-Object -First 1
# 9009 tells the pool to try a PC that has it.
if ($first -and -not (Get-Command $first.Content -ErrorAction SilentlyContinue)) { [Console]::WriteLine("$($first.Content) is not on this PC"); exit 9009 }
$global:LASTEXITCODE = 0
try { Invoke-Expression $command 2>&1 | ForEach-Object { [Console]::WriteLine("$_") }; $ok = $? } catch { [Console]::WriteLine("$_"); exit 1 }
exit $LASTEXITCODE
