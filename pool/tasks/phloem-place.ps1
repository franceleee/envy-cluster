# Puts the library that a build made where Godot looks for it.
param([string]$Library, [string]$To)

$ErrorActionPreference = "Stop"
trap { [Console]::WriteLine($_.Exception.Message); exit 1 }
New-Item -ItemType Directory (Split-Path $To) -Force | Out-Null
if (Test-Path $To) {
    # A running game keeps its library open. It can be renamed then, not replaced.
    $old = $To -replace '\.dll$', '.old.dll'
    try { if (Test-Path $old) { Remove-Item $old -Force } } catch { $old = $To -replace '\.dll$', ".old-$(Get-Date -Format HHmmss).dll" }
    Move-Item $To $old
}
Copy-Item $Library $To
