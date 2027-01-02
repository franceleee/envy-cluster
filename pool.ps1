# Hands work to the Envy Pool, which picks the PC for each piece. Works on every PC of the pool, starts it if it is not running.
#   pool run "cargo test"                       any command, in a copy of the folder you are in. Prints what it said, files it made come back
#   pool run "python render.py {item}" -Items a,b,c     one piece per item, spread over the PCs
#     -Cores 4 -RamMB 1500 -Gpu                 what one piece needs. -Nvidia: only on the desktop, for CUDA and the like
#     -Out target\release\app.exe               also bring back this, from a folder that is normally left out (target, node_modules, ...)
#   pool check                                  compiles Phloem, then runs all its Rust tests and Godot checks
#     -Only rust,panel                          only these. -MaxWait 60: gives up (exit code 75) when no PC starts on it in that time
#   pool build                                  compiles Phloem and puts the library in that folder
#   pool shots -Name all23 -Cell 480 -Columns 4 -Jobs ceiba_pentandra@1460,cocos_nucifera@1460
#     (for a folder you are not in: -SourceDir E:\dev\ai_clones\Phloem)
#   pool                 who is there and what is running
#   pool open            the dashboard
#   pool cancel main-12  stops a batch
#   pool off worker      no new jobs for that PC, "on worker" undoes it
#   pool stop            ends the pool on this PC until the next sign-in or "pool start". The others go on. "stop all" ends all
#   pool invite desktop  makes the invitation a new PC needs to join

param(
    [Parameter(Position = 0)][ValidateSet("status", "run", "shots", "check", "build", "cargo", "open", "cancel", "on", "off", "start", "stop", "invite")][string]$Command = "status",
    [Parameter(Position = 1)][string]$Target,
    [string]$Name,
    [int]$Cell = 480,
    [int]$Columns = 4,
    [string[]]$Jobs,
    [string[]]$Items,
    [string[]]$Out,
    [int]$Cores,
    [int]$RamMB,
    [switch]$Gpu,
    [switch]$Nvidia,
    [string[]]$Only,
    [int]$MaxWait,
    [string]$SourceDir,
    [switch]$NoWait
)

# Works in Windows PowerShell 5.1 too: not every PC has a newer one.
$ErrorActionPreference = "Stop"
$root = @($PSScriptRoot, "E:\dev\envy-pool", "E:\dev\worker\envy-pool", "C:\dev\envy-pool") | Where-Object { Test-Path "$_\data\token" } | Select-Object -First 1
if (-not $root) { throw "Envy Pool is not installed on this PC." }
$url = "http://127.0.0.1:4747"
# Started with -File, a list arrives as one text.
$Jobs, $Items, $Out, $Only = foreach ($list in $Jobs, $Items, $Out, $Only) { , @($list | Where-Object { $_ } | ForEach-Object { $_ -split "," } | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }

function Invoke-Pool([string]$Method, [string]$Path, $Body) {
    $web = New-Object Net.WebClient
    $web.Proxy = $null; $web.Encoding = [Text.Encoding]::UTF8
    $web.Headers["x-pool-token"] = [IO.File]::ReadAllText("$root\data\token")
    try {
        if ($Method -eq "GET") { return $web.DownloadString("$url/api/$Path") | ConvertFrom-Json }
        $web.Headers["content-type"] = "application/json"
        $web.UploadString("$url/api/$Path", $Method, (ConvertTo-Json $Body -Depth 6)) | ConvertFrom-Json
    } catch {
        $answer = $_.Exception.GetBaseException().Response
        if (-not $answer) { $answer = $_.Exception.InnerException.Response }
        if (-not $answer) { throw }
        $text = (New-Object IO.StreamReader $answer.GetResponseStream()).ReadToEnd()
        throw "Envy Pool: $(try { ($text | ConvertFrom-Json).error } catch { $text })"
    }
}

function Test-Pool {
    $socket = New-Object Net.Sockets.TcpClient
    try { $socket.Connect("127.0.0.1", 4747); $true } catch { $false } finally { $socket.Dispose() }
}

# The folder of the game: given, or the one we are in, or its v2-growth-rebuild.
function Find-Phloem([string]$From) {
    for ($d = $From; $d; $d = Split-Path $d) {
        foreach ($p in $d, "$d\v2-growth-rebuild") { if ((Test-Path "$p\godot_demo\project.godot") -and (Test-Path "$p\Cargo.toml")) { return (Resolve-Path $p).ProviderPath } }
        if ($SourceDir) { break }
    }
}

# Waits for batches to end, and returns them.
# With -Wanted the pool stops the batch when this script is stopped.
function Wait-Batch([string[]]$Ids, [string]$Title, [switch]$Wanted) {
    $since = Get-Date; $told = $false
    do {
        Start-Sleep -Milliseconds 500
        $s = Invoke-Pool GET $(if ($Wanted) { "state?wanted=$Ids" } else { "state" })
        $b = @($s.batches | Where-Object { $_.id -in $Ids })
        # Waiting: no PC works on any of it. Also when PCs gave it back because they miss the program.
        $open = @($b.tasks | Where-Object { $_.status -notin "done", "failed", "cancelled" })
        if (-not $open -or ($open | Where-Object { $_.status -ne "queued" })) { $since = Get-Date; $told = $false }
        $waited = ((Get-Date) - $since).TotalSeconds
        if ($MaxWait -and $waited -gt $MaxWait) {
            foreach ($id in $Ids) { try { $null = Invoke-Pool POST "batches/$id/cancel" @{} } catch { } }
            Write-Host "[Envy Pool: no PC could start on this in $MaxWait seconds. $(Get-Why $s $b)]"; exit 75
        }
        if (-not $told -and $waited -gt 10) { $told = $true; Write-Host "[Envy Pool: waiting for a PC. $(Get-Why $s $b)]" }
        if (-not $b) { throw "The pool does not know $Ids any more" }
        $done = ($b | Measure-Object done -Sum).Sum; $count = ($b | Measure-Object count -Sum).Sum
        Write-Progress "Envy Pool: $Title" -Status "$done of $count" -PercentComplete (100 * $done / $count)
    } while ($b.status | Where-Object { $_ -in "working", "finishing" })
    Write-Progress "Envy Pool: $Title" -Completed
    $b
}

function Get-Why($State, $Batches) {
    $from = ($Batches | Measure-Object made -Minimum).Minimum
    $missing = @($State.events | Where-Object { $_.at -ge $from -and $_.text -match "is not on this PC, ($(($Batches | ForEach-Object { [regex]::Escape($_.name) }) -join '|')) goes" } | ForEach-Object { $_.text -replace ', \S+ goes elsewhere$' } | Select-Object -Unique)
    (@($missing) + @(@($State.nodes) | ForEach-Object { "$($_.hostname): $(if (-not $_.report) { 'off' } elseif (-not $_.on) { 'turned off for jobs' } elseif ($_.used) { $_.used } else { $_.mode })" })) -join ", "
}

function Get-Who($Batches) { ($Batches.tasks | Where-Object status -eq "done" | Group-Object node | Sort-Object Name | ForEach-Object { "$($_.Name) $($_.Count)" }) -join ", " }

$project = Find-Phloem $(if ($SourceDir) { $SourceDir } else { (Get-Location).ProviderPath })
if (-not $project -and $Command -eq "shots" -and -not $SourceDir -and (Test-Path "E:\dev\ai_clones\Phloem-v2-rebuild")) { $project = "E:\dev\ai_clones\Phloem-v2-rebuild" }
if (-not $project -and $Command -in "shots", "check", "build") { throw "Which Phloem? Go to its folder, or give it with -SourceDir" }

if ($Command -eq "stop") {
    if (Test-Pool) { Invoke-Pool POST stop @{ all = $Target -eq "all" } | Out-Null; "The pool is stopped on $(if ($Target -eq 'all') { 'all PCs' } else { 'this PC' })." } else { "The pool was not running." }
    return
}

if ($Command -eq "invite") {
    & "$root\install.ps1" -Invite $Target
    return
}

# Looking must not undo a stop.
if ($Command -eq "status" -and -not (Test-Pool)) { "The pool is not running on this PC. Start it with: pool start"; return }

if (-not (Test-Pool)) {
    Start-ScheduledTask "Envy Pool"
    $limit = (Get-Date).AddSeconds(40)
    while (-not (Test-Pool)) {
        if ((Get-Date) -gt $limit) { throw "The pool did not start. See $root\logs\pool.log" }
        Start-Sleep -Milliseconds 300
    }
}

switch ($Command) {
    "run" {
        if (-not $Target) { throw 'Give the command in quotes, such as pool run "cargo test"' }
        $dir = if ($SourceDir) { (Resolve-Path $SourceDir).ProviderPath } else { (Get-Location).ProviderPath }
        $needs = @{ gpu = [bool]($Gpu -or $Nvidia); nvidia = [bool]$Nvidia }
        # One command may use many threads by itself. Many pieces are better off side by side.
        if ($Cores) { $needs.cores = $Cores } elseif ($Items) { $needs.cores = 2 }; if ($RamMB) { $needs.ram_mb = $RamMB }
        if (-not $Name) { $Name = (($Target -replace '[^\w.-]+', '-').Trim("-_.") + "-").Substring(0, [Math]::Min(40, ($Target -replace '[^\w.-]+', '-').Trim("-_.").Length)); if (-not $Name) { $Name = "run" } }
        $pieces = if ($Items) { $Items } else { @($Target) }
        $id = (Invoke-Pool POST batches @{ type = "run"; name = $Name; project = $dir; items = @($pieces); params = @{ command = $Target }; needs = $needs; out = @($Out | ForEach-Object { $_ -replace '\\', '/' }) }).id
        if ($NoWait) { "Batch $id is handed in."; return }
        $b = Wait-Batch $id $Name
        foreach ($x in $b.tasks) {
            if ($Items) { "--- $($x.item): $($x.status)$(if ($x.node) { " on $($x.node)" })" }
            # What a piece printed on another PC arrives a moment after its failure.
            for ($i = 0; $x.log -and -not (Test-Path "$($x.log)\output.txt") -and $i -lt 40; $i++) { Start-Sleep -Milliseconds 250 }
            if ($x.log -and (Test-Path "$($x.log)\output.txt")) { [IO.File]::ReadAllText("$($x.log)\output.txt").TrimEnd() } elseif ($x.error) { $x.error }
        }
        Write-Host "[Envy Pool: $($b.status) in $($b.ended - $b.made) seconds ($(Get-Who $b))$(if ($b.result) { ", files are in $($b.result)" })]"
        if ($b.status -ne "done") {
            $code = if ("$($b.tasks.error)" -match 'exit code (\d+)') { [int]$Matches[1] } else { 1 }
            exit $code
        }
    }
    # From tasks\cargo.cs, which is "cargo" for the AIs. 75: the pool could not do it, so it has to run here.
    "cargo" {
        $MaxWait = 60
        try {
            $id = (Invoke-Pool POST batches @{ type = "cargo"; name = $env:POOL_CARGO_NAME; project = $env:POOL_CARGO_ROOT; like = $env:POOL_CARGO_LIKE; items = @($env:POOL_CARGO_NAME); params = @{ cargo = $env:POOL_CARGO } }).id
            $b = Wait-Batch $id $env:POOL_CARGO_NAME -Wanted
        } catch { [Console]::Error.WriteLine("[Envy Pool: $_]"); exit 75 }
        $x = $b.tasks[0]; $file = "$($x.log)\output.txt"
        for ($i = 0; $x.log -and -not (Test-Path $file) -and $i -lt 40; $i++) { Start-Sleep -Milliseconds 250 }
        $text = if ($x.log -and (Test-Path $file)) { [IO.File]::ReadAllText($file) } else { "" }
        $code = if ($b.status -eq "done") { 0 } elseif ("$($x.error)" -match '^exit code (\d+)') { [int]$Matches[1] } else { 75 }
        # It needs something outside of its folder, and that is only here.
        if ($code -and $text -match '(?m)^error: failed to (load|read|get|parse) [^\n]*(\r?\n[^\n]*){0,12}(os error [23]\)|failed to read)') { $code = 75 }
        if ($code -eq 75) { [Console]::Error.WriteLine("[Envy Pool: $(if ($x.error) { $x.error } else { $b.status })]"); exit 75 }
        [Console]::OutputEncoding = New-Object Text.UTF8Encoding $false
        [Console]::Out.Write($text)
        [Console]::Error.WriteLine("[Envy Pool: ran on $($x.node), $($b.ended - $b.made) seconds. With CARGO_HERE=1 it runs on this PC.]")
        exit $code
    }
    "start"  { "The pool is running: $url" }
    "open"   { Start-Process $url }
    "cancel" { Invoke-Pool POST "batches/$Target/cancel" @{} | Out-Null; "Batch $Target is cancelled." }
    { $_ -in "on", "off" } { Invoke-Pool POST "nodes/$Target" @{ on = $Command -eq "on" } | Out-Null; "$Target is $Command." }
    "status" {
        $s = Invoke-Pool GET state
        $s.nodes | Select-Object @{ n = "PC"; e = { $_.hostname } }, @{ n = "Mode"; e = { if ($_.on) { $_.mode } else { "off" } } }, @{ n = "Jobs"; e = { $_.jobs } }, @{ n = "Left alone because"; e = { $_.used } },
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
        $id = (Invoke-Pool POST batches @{ type = "phloem-build"; name = $(if ($Name) { $Name } else { "build" }); project = $project; items = @("Phloem library") }).id
        if ($NoWait) { "Batch $id is handed in."; return }
        $b = Wait-Batch $id "build"
        if ($b.status -ne "done") { throw "The build $($b.status). $(if ($b.tasks[0].error) { $b.tasks[0].error } else { $b.error })" }
        "Built in $($b.ended - $b.made) seconds on $($b.tasks[0].node): $($b.result)"
    }
    "check" {
        # As many shares as keep both PCs busy to the end, without starting the test programs too often.
        $shares = 24
        $title = if ($Name) { $Name } else { "check" }
        $godot = @((Get-ChildItem "$project\godot_demo\tests\verify_*.gd").BaseName)
        if (-not $godot) { throw "There are no Godot checks in $project\godot_demo\tests" }
        $tests = -not $Only -or "rust" -in $Only
        if ($Only) { $godot = @($godot | Where-Object { ($_ -replace "^verify_") -in $Only }) }
        if (-not $tests -and -not $godot) { throw "There is no check named $($Only -join ', ')" }
        $slow = if (Test-Path "$root\data\phloem-slow-tests.txt") { [IO.File]::ReadAllText("$root\data\phloem-slow-tests.txt") } else { "none" }
        # The Godot checks first: only two at a time per PC.
        $ids = @(
            if ($godot) { (Invoke-Pool POST batches @{ type = "phloem-godot"; name = "$title-godot"; project = $project; items = $godot }).id }
            if ($tests) { (Invoke-Pool POST batches @{ type = "phloem-tests"; name = "$title-tests"; project = $project; items = @(1..$shares | ForEach-Object { "Tests $_ of $shares" }); params = @{ slow = $slow } }).id }
        )
        if ($NoWait) { "Batches $($ids -join ' and ') are handed in."; return }
        $b = Wait-Batch $ids $title
        # When all went well the pool brought the pictures already. After a failure they are needed even more.
        foreach ($x in $b | Where-Object { $_.name -like "*-godot" -and $_.status -eq "failed" }) {
            $made = @(Get-ChildItem "$root\data\results" -Directory -Filter "$($x.id)-*" | Sort-Object LastWriteTime | ForEach-Object { $_.FullName })
            if ($made) { & powershell -NoProfile -ExecutionPolicy Bypass -File "$root\tasks\phloem-pictures.ps1" -Project $project @made }
        }
        foreach ($x in $b | Sort-Object id) {
            $what = if ($x.name -like "*-godot") { "Godot checks" } else { "Rust tests" }
            "$($what): $(if ($x.status -eq 'done') { 'passed' } else { $x.status })"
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
