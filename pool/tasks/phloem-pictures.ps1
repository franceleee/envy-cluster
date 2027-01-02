# Puts what Phloem's Godot checks made in the project, where its own check.ps1 puts it: scratch\panel, scratch\demo.png.
# Phloem's rules say to look at those pictures. Each result folder holds the log of its check, which gives the name.
param([string]$Project, [Parameter(ValueFromRemainingArguments = $true)][string[]]$Folders)

$ErrorActionPreference = "Stop"
foreach ($from in $Folders | ForEach-Object { $_.Replace("/", "\") }) {
    $log = Get-ChildItem -LiteralPath $from -Filter "verify_*.txt" | Select-Object -First 1
    if (-not $log) { continue }
    $name = $log.BaseName -replace '^verify_'
    $to = if ($name -eq "demo") { "$Project\scratch" } else { "$Project\scratch\$name" }
    $to = $to.Replace("/", "\")
    New-Item -ItemType Directory -Force $to | Out-Null
    # Only what was made, next to what is there.
    Get-ChildItem -LiteralPath $from | ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $to -Recurse -Force }
}
exit 0
