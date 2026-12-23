# Hands work to the Envy Pool, which picks the PC for each piece. Starts the pool if it is not running.
#   .\pool.ps1 shots -Name all23 -Cell 480 -Columns 4 -Jobs ceiba_pentandra@1460,cocos_nucifera@1460
#   .\pool.ps1                 who is there and what is running
#   .\pool.ps1 open            the dashboard
#   .\pool.ps1 cancel 12       stops batch 12
#   .\pool.ps1 off worker      no new jobs for that PC, "on worker" undoes it
#   .\pool.ps1 stop            ends the pool on all PCs, running tasks start over next time

param(
    [Parameter(Position = 0)][ValidateSet("status", "shots", "open", "cancel", "on", "off", "start", "stop")][string]$Command = "status",
    [Parameter(Position = 1)][string]$Target,
    [string]$Name,
    [int]$Cell = 480,
    [int]$Columns = 4,
    [string[]]$Jobs,
    [string]$SourceDir = "E:\dev\ai_clones\Phloem-v2-rebuild",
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
        $id = (Invoke-Pool POST batches @{ type = "godot-shots"; name = $Name; project = $SourceDir; items = $items
            params = @{ cell = $Cell; columns = $Columns; options = $options } }).id
        if ($NoWait) { "Batch $id is handed in."; return }
        do {
            Start-Sleep -Milliseconds 500
            $b = (Invoke-Pool GET state).batches | Where-Object id -eq $id
            Write-Progress "Envy Pool: $Name" -Status "$($b.done) of $($b.count)" -PercentComplete (100 * $b.done / $b.count)
        } while ($b.status -in "working", "finishing")
        Write-Progress "Envy Pool: $Name" -Completed
        if ($b.status -ne "done") { throw "$($Name): $($b.status). $($b.error)" }
        $who = $b.tasks | Group-Object node | ForEach-Object { "$($_.Name) $($_.Count)" }
        "Done in $($b.ended - $b.made) seconds ($($who -join ', ')): $($b.result)"
    }
}
