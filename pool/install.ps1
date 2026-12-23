# Builds Envy Pool on the worker and installs it on both laptops. Run on HP-ENVY. Safe to run again. No admin rights needed.
#   .\pool\install.ps1              tests and builds on the worker, then installs on both
#   .\pool\install.ps1 -Uninstall   takes it off both (the saved queue in data\ stays)
#
# The build brings its own Erlang, so only the worker has Elixir, in E:\dev\toolchains.
# Nothing starts with Windows. The desktop icon or pool.ps1 starts the pool here, and that starts it on the worker.

param([switch]$Uninstall, [string]$OnThisPc, [string]$Node)

$ErrorActionPreference = "Stop"
$task = "Envy Pool"

# ---- The part that runs on each PC. $OnThisPc is the folder to install in.
if ($OnThisPc) {
    $root = $OnThisPc
    Stop-ScheduledTask $task -ErrorAction SilentlyContinue
    # Only the pool's own programs: those that run from its folder.
    Get-Process | Where-Object { $_.Path -and $_.Path.StartsWith("$root\", [StringComparison]::OrdinalIgnoreCase) } | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 800
    if ($Uninstall) {
        Unregister-ScheduledTask $task -Confirm:$false -ErrorAction SilentlyContinue
        foreach ($d in "app", "tasks", "logs", "data\blobs", "data\work", "data\cache", "data\results", "data\out") { if (Test-Path "$root\$d") { Remove-Item "$root\$d" -Recurse -Force } }
        Get-ChildItem $root -File | Remove-Item -Force
        Write-Output "${env:COMPUTERNAME}: Envy Pool is removed"
        return
    }
    foreach ($d in "app", "tasks") { if (Test-Path "$root\$d") { Remove-Item "$root\$d" -Recurse -Force } }
    New-Item -ItemType Directory "$root\data", "$root\logs", "$root\app" -Force | Out-Null
    & "$env:SystemRoot\System32\tar.exe" -xf "$root\new.tar" -C $root
    if ($LASTEXITCODE -ne 0) { throw "Could not unpack the build" }
    Remove-Item "$root\new.tar"
    $csc = "C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
    foreach ($b in @("exe", "pool-helper.exe"), @("winexe", "pool-start.exe")) {
        & $csc /nologo /optimize /platform:x64 "/target:$($b[0])" "/out:$root\$($b[1])" /r:System.Drawing.dll "/win32icon:$root\envy-pool.ico" "$root\pool-helper.cs"
        if ($LASTEXITCODE -ne 0) { throw "Could not build $($b[1])" }
    }
    # Only this account may read the shared secret.
    icacls "$root\data" /inheritance:r /grant:r "${env:USERNAME}:(OI)(CI)F" "SYSTEM:(OI)(CI)F" /Q | Out-Null
    # The new scripts may prepare in another way.
    Remove-Item "$root\data\cache\*\ready", "$root\data\cache\*\failed" -ErrorAction SilentlyContinue
    # Thousands of copied and compiled files that nobody searches for.
    attrib +I "$root\data" | Out-Null; attrib +I "$root\data\*" /S /D | Out-Null
    [IO.File]::WriteAllText("$root\start.cmd", "@echo off`r`nset POOL_HOME=$root`r`nset POOL_NODE=$Node`r`ncd /d `"$root`"`r`ncall app\bin\pool.bat start`r`n")
    $action = New-ScheduledTaskAction -Execute "$root\pool-start.exe" -Argument "start `"$root\logs\pool.log`" cmd.exe /d /c `"$root\start.cmd`"" -WorkingDirectory $root
    $who = New-ScheduledTaskPrincipal -UserId "$env:COMPUTERNAME\$env:USERNAME" -LogonType Interactive -RunLevel Limited
    $how = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -Priority 6
    Register-ScheduledTask $task -Action $action -Principal $who -Settings $how -Description "Lets this PC take jobs from the Envy Pool. Has no schedule: the pool starts it when needed." -Force | Out-Null
    Write-Output "${env:COMPUTERNAME}: Envy Pool is installed"
    return
}

# ---- The part that runs on HP-ENVY only.
if ($env:COMPUTERNAME -ne "HP-ENVY") { throw "Run this on HP-ENVY" }
$here   = "E:\dev\envy-pool"
$there  = "E:\dev\worker\envy-pool"
$build  = "E:\dev\worker\envy-pool-build"
$repo   = Split-Path $PSScriptRoot
$desk   = Join-Path ([Environment]::GetFolderPath("Desktop")) "Envy Pool.lnk"

function Invoke-Worker([string]$Script) {
    $full = "`$ProgressPreference = 'SilentlyContinue'; `$ErrorActionPreference = 'Stop'; $Script"
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($full))
    ssh -n worker "powershell -NoProfile -ExecutionPolicy Bypass -EncodedCommand $enc" 2>&1 | ForEach-Object { "$_" } | Where-Object { $_ -notmatch '^\*\*|CLIXML|^<Objs' } | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "That failed on the worker" }
}

if ($Uninstall) {
    if (Test-Path $desk) { Remove-Item $desk }
    & $PSCommandPath -OnThisPc $here -Uninstall
    scp -q $PSCommandPath "worker:$($there.Replace('\', '/'))/install.ps1"
    Invoke-Worker "& '$there\install.ps1' -OnThisPc '$there' -Uninstall"
    return
}

Write-Host "Testing and building on the worker..." -ForegroundColor Cyan
Invoke-Worker "New-Item -ItemType Directory '$build', '$there\data' -Force | Out-Null; if (Test-Path '$build\pool') { Get-ChildItem '$build\pool' -Exclude _build, deps | Remove-Item -Recurse -Force }"
$tar = Join-Path ([IO.Path]::GetTempPath()) "envy-pool-source.tar"
# By its full path: Git Bash has another tar, which takes C: for the name of a PC.
& "$env:SystemRoot\System32\tar.exe" -cf $tar -C $repo --exclude=_build --exclude=deps pool cluster.json
if ($LASTEXITCODE -ne 0) { throw "Could not pack the source" }
scp -q $tar "worker:$($build.Replace('\', '/'))/source.tar"
if ($LASTEXITCODE -ne 0) { throw "Could not copy the source to the worker" }
Remove-Item $tar
Invoke-Worker @"
`$t = 'E:\dev\toolchains'
`$env:PATH = "`$t\erlang-28.5.0.11\bin;`$t\elixir-1.20.5\bin;`$env:PATH"; `$env:MIX_HOME = "`$t\mix"; `$env:HEX_HOME = "`$t\hex"
tar.exe -xf '$build\source.tar' -C '$build'
Set-Location '$build\pool'
`$ErrorActionPreference = 'Continue'
mix.bat deps.get --check-locked | Out-Null; if (`$LASTEXITCODE) { throw 'packages' }
`$env:MIX_ENV = 'test'; mix.bat test; if (`$LASTEXITCODE) { throw 'tests' }
`$env:MIX_ENV = 'prod'; mix.bat release --overwrite --quiet; if (`$LASTEXITCODE) { throw 'release' }
`$ErrorActionPreference = 'Stop'
`$s = '$build\stage'; if (Test-Path `$s) { Remove-Item `$s -Recurse -Force }
New-Item -ItemType Directory `$s | Out-Null
Copy-Item '_build\prod\rel\pool' "`$s\app" -Recurse
Copy-Item 'tasks' "`$s\tasks" -Recurse
Copy-Item 'helper\pool-helper.cs', 'envy-pool.ico', 'install.ps1', '$build\cluster.json' `$s
tar.exe -cf '$there\new.tar' -C `$s .
Copy-Item "`$s\install.ps1" '$there\install.ps1' -Force
"@

New-Item -ItemType Directory "$here\data" -Force | Out-Null
scp -q "worker:$($there.Replace('\', '/'))/new.tar" "$here\new.tar"
if ($LASTEXITCODE -ne 0) { throw "Could not fetch the build" }

# The secret both PCs must know, and the one pool.ps1 shows to the service.
foreach ($f in "cookie", "token") {
    if (-not (Test-Path "$here\data\$f")) {
        $bytes = [byte[]]::new(32)
        [Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
        [IO.File]::WriteAllText("$here\data\$f", [Convert]::ToHexString($bytes))
    }
}
scp -q "$here\data\cookie" "worker:$($there.Replace('\', '/'))/data/cookie"
if ($LASTEXITCODE -ne 0) { throw "Could not copy the secret" }

& $PSCommandPath -OnThisPc $here -Node main
Invoke-Worker "& '$there\install.ps1' -OnThisPc '$there' -Node worker"

$link = (New-Object -ComObject WScript.Shell).CreateShortcut($desk)
$link.TargetPath = "$here\pool-start.exe"
$link.Arguments = "open http://127.0.0.1:4747/ `"$task`""
$link.WorkingDirectory = $here
$link.IconLocation = "$here\envy-pool.ico"
$link.Description = "Shows which PC is doing what, and starts the pool"
$link.Save()
Write-Host "Done. Open Envy Pool from the desktop." -ForegroundColor Green
