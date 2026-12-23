# Hands work to the Envy Pool, which picks the PC for each piece. Starts the pool if it is not running.
#   .\pool.ps1 shots -Name all23 -Cell 480 -Columns 4 -Jobs ceiba_pentandra@1460,cocos_nucifera@1460
#   .\pool.ps1 check -SourceDir E:\dev\ai_clones\Phloem    compiles Phloem, then runs all its Rust tests and Godot checks
#   .\pool.ps1 build -SourceDir E:\dev\ai_clones\Phloem    compiles Phloem and puts the library in that folder
#     (inside a Phloem folder, -SourceDir is not needed)
#   .\pool.ps1                 who is there and what is running
#   .\pool.ps1 open            the dashboard
#   .\pool.ps1 cancel 12       stops batch 12
#   .\pool.ps1 off worker      no new jobs for that PC, "on worker" undoes it
#   .\pool.ps1 stop            ends the pool on all PCs, running tasks start over next time

param(
    [Parameter(Position = 0)][ValidateSet("status", "shots", "check", "build", "open", "cancel", "on", "off", "start", "stop")][string]$Command = "status",
    [Parameter(Position = 1)][string]$Target,
    [string]$Name,
    [int]$Cell = 480,
    [int]$Columns = 4,
    [string[]]$Jobs,
    [string]$SourceDir,
    [switch]$NoWait
)

$ErrorActionPreference = "Stop"
$root = "E:\dev\envy-pool"
$url  = "http://127.0.0.1:4747"
if (-not (Test-Path "$root\data\token")) { throw "Envy Pool is not installed. Run .\pool\install.ps1 first." }

function Invoke-Pool([string]$Method, [string]$Path, $Body) {
    $ask = @{ Method = $Method; Uri = "$url/api/$Path"; TimeoutSec = 60; NoProxy = $true; SkipHttpErrorCheck = $true; StatusCodeVariable = "code"
        Headers = @{ "x-pool-token" = [IO.File]::ReadAllText("$root\data\token") } }
    if ($null -ne $Body) { $ask.Body = ConvertTo-Json $Body -Depth 6; $ask.ContentType = "application/json" }
    $answer = Invoke-RestMethod @ask
    if ($code -ge 400) { throw "Envy Pool: $($answer.error)" }
    $answer
}

function Test-Pool { try { Invoke-Pool GET state | Out-Null; $true } catch [System.Net.Http.HttpRequestException] { $false } }

# The folder of the game: given, or the one we are in, or its v2-growth-rebuild.
function Find-Phloem([string]$From) {
    for ($d = $From; $d; $d = Split-Path $d) {
        foreach ($p in $d, "$d\v2-growth-rebuild") { if ((Test-Path "$p\godot_demo\project.godot") -and (Test-Path "$p\Cargo.toml")) { return (Resolve-Path $p).ProviderPath } }
        if ($SourceDir) { break }
    }
}

# Waits for batches to end, and returns them.
function Wait-Batch([int[]]$Ids, [string]$Title) {
    do {
        Start-Sleep -Milliseconds 500
        $b = @((Invoke-Pool GET state).batches | Where-Object id -in $Ids)
        $done = ($b | Measure-Object done -Sum).Sum; $count = ($b | Measure-Object count -Sum).Sum
        Write-Progress "Envy Pool: $Title" -Status "$done of $count" -PercentComplete (100 * $done / $count)
    } while ($b.status | Where-Object { $_ -in "working", "finishing" })
    Write-Progress "Envy Pool: $Title" -Completed
    $b
}

function Get-Who($Batches) { ($Batches.tasks | Where-Object status -eq "done" | Group-Object node | Sort-Object Name | ForEach-Object { "$($_.Name) $($_.Count)" }) -join ", " }

$project = Find-Phloem ($SourceDir ? $SourceDir : (Get-Location).ProviderPath)
if (-not $project -and $Command -eq "shots" -and -not $SourceDir) { $project = "E:\dev\ai_clones\Phloem-v2-rebuild" }
if (-not $project -and $Command -in "shots", "check", "build") { throw "Which Phloem? Go to its folder, or give it with -SourceDir" }

if ($Command -eq "stop") {
    if (Test-Pool) { Invoke-Pool POST stop @{} | Out-Null; "The pool is stopped." } else { "The pool was not running." }
    return
}

if (-not (Test-Pool)) {
    Start-ScheduledTask "Envy Pool"
    $limit = (Get-Date).AddSeconds(40)
    while (-not (Test-Pool)) {
        if ((Get-Date) -gt $limit) { throw "The pool did not start. See $root\logs\pool.log" }
        Start-Sleep -Milliseconds 300
    }
}

switch ($Command) {
    "start"  { "The pool is running: $url" }
    "open"   { Start-Process $url }
    "cancel" { Invoke-Pool POST "batches/$Target/cancel" @{} | Out-Null; "Batch $Target is cancelled." }
    { $_ -in "on", "off" } { Invoke-Pool POST "nodes/$Target" @{ on = $Command -eq "on" } | Out-Null; "$Target is $Command." }
    "status" {
        $s = Invoke-Pool GET state
        $s.nodes | Select-Object @{ n = "PC"; e = { $_.hostname } }, @{ n = "Mode"; e = { if ($_.on) { $_.mode } else { "off" } } }, @{ n = "Jobs"; e = { $_.jobs } },
            @{ n = "Threads"; e = { "$($_.cores_used) of $($_.cores_may)" } }, @{ n = "CPU %"; e = { $_.report.cpu } }, @{ n = "Free GB"; e = { if ($_.report) { [math]::Round($_.report.ram_free / 1024, 1) } } } | Format-Table
        $s.batches | Select-Object -First 10 id, name, status, done, count, error | Format-Table
    }
    "shots" {
        if (-not $Name -or -not $Jobs) { throw "Give a -Name and -Jobs, such as ceiba_pentandra@1460" }
        # Words without a day, such as bare or seed=2, count for every shot, as in shots.ps1.
        $items = @($Jobs | Where-Object { $_ -match "@" })
        $options = @($Jobs | Where-Object { $_ -notmatch "@" })
        $id = (Invoke-Pool POST batches @{ type = "godot-shots"; name = $Name; project = $project; items = $items
            params = @{ cell = $Cell; columns = $Columns; options = $options } }).id
        if ($NoWait) { "Batch $id is handed in."; return }
        $b = Wait-Batch $id $Name
        if ($b.status -ne "done") { throw "$($Name): $($b.status). $($b.error)" }
        "Done in $($b.ended - $b.made) seconds ($(Get-Who $b)): $($b.result)"
    }
    "build" {
        $id = (Invoke-Pool POST batches @{ type = "phloem-build"; name = ($Name ? $Name : "build"); project = $project; items = @("Phloem library") }).id
        if ($NoWait) { "Batch $id is handed in."; return }
        $b = Wait-Batch $id "build"
        if ($b.status -ne "done") { throw "The build $($b.status). $($b.tasks[0].error ?? $b.error)" }
        "Built in $($b.ended - $b.made) seconds on $($b.tasks[0].node): $($b.result)"
    }
    "check" {
        # As many shares as keep both PCs busy to the end, without starting the test programs too often.
        $shares = 24
        $title = $Name ? $Name : "check"
        $godot = @((Get-ChildItem "$project\godot_demo\tests\verify_*.gd").BaseName)
        if (-not $godot) { throw "There are no Godot checks in $project\godot_demo\tests" }
        $slow = if (Test-Path "$root\data\phloem-slow-tests.txt") { [IO.File]::ReadAllText("$root\data\phloem-slow-tests.txt") } else { "none" }
        # The Godot checks first: only two at a time per PC.
        $ids = @(
            (Invoke-Pool POST batches @{ type = "phloem-godot"; name = "$title-godot"; project = $project; items = $godot }).id
            (Invoke-Pool POST batches @{ type = "phloem-tests"; name = "$title-tests"; project = $project; items = @(1..$shares | ForEach-Object { "Tests $_ of $shares" }); params = @{ slow = $slow } }).id
        )
        if ($NoWait) { "Batches $($ids -join ' and ') are handed in."; return }
        $b = Wait-Batch $ids $title
        foreach ($x in $b | Sort-Object id) {
            $what = if ($x.name -like "*-godot") { "Godot checks" } else { "Rust tests" }
            "$($what): $($x.status -eq 'done' ? 'passed' : $x.status)"
            foreach ($e in @($x.tasks | Where-Object status -eq "failed" | Group-Object error)) {
                "  $(($e.Group | Select-Object -First 3 | ForEach-Object { $_.item }) -join ', '): $($e.Name)"
                if ($e.Group[0].log) { "    log: $($e.Group[0].log)" }
            }
            if ($x.status -eq "failed" -and "failed" -notin $x.tasks.status) { "  $($x.error)" }
            # Passed on the second try, on the other PC: that is not simply fine.
            foreach ($e in $x.tasks | Where-Object { $_.status -eq "done" -and $_.earlier }) { "  $($e.item) passed on $($e.node), but first failed on $($e.earlier)" }
        }
        $took = ($b.ended | Measure-Object -Maximum).Maximum - ($b.made | Measure-Object -Minimum).Minimum
        if ($b.status | Where-Object { $_ -ne "done" }) { "CHECKS FAILED after $took seconds"; exit 1 }
        "ALL CHECKS PASSED in $took seconds ($(Get-Who $b))"
    }
}
