# Installs Envy Pool.
#   On a new PC: unpack the download from GitHub and start "Install Envy Pool.cmd". The first time it needs an invitation,
#     made with "pool invite desktop" on a PC that is in the pool. Later versions install without one.
#   On HP-ENVY, from the source:
#   .\pool\install.ps1              tests and builds on the worker, then installs on both laptops
#   .\pool\install.ps1 -Release     the same, and makes the download for other PCs in pool\release
#   .\pool\install.ps1 -Uninstall   takes it off both (the saved queue in data\ stays)
#
# The build brings its own Erlang, so only the worker has Elixir, in E:\dev\toolchains. No admin rights needed.

param([switch]$Uninstall, [switch]$Release, [switch]$Setup, [string]$Invite, [string]$Root, [string]$OnThisPc, [string]$Node)

$ErrorActionPreference = "Stop"
$task = "Envy Pool"
$desk = Join-Path ([Environment]::GetFolderPath("Desktop")) "Envy Pool.lnk"

# Only this account and Windows itself may read the keys, or ssh refuses them. By number and not by name: on a PC that has the same
# name as its user, the name means the PC. That mistake of earlier versions is taken away.
function Protect-Folder([string]$Folder) {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    if ($sid.AccountDomainSid) { icacls $Folder /remove:g "*$($sid.AccountDomainSid.Value)" /Q | Out-Null }
    icacls $Folder /inheritance:r /grant:r "*$($sid.Value):(OI)(CI)F" "*S-1-5-18:(OI)(CI)F" /Q | Out-Null
}

# So that "pool" works in every new terminal. The other entries stay exactly as they are.
function Set-PoolPath([string]$Folder, [bool]$There) {
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("Environment", $true)
    $old = [string]$key.GetValue("Path", "", "DoNotExpandEnvironmentNames")
    $kind = if ($old) { $key.GetValueKind("Path") } else { "ExpandString" }
    $list = @($old -split ";" | Where-Object { $_ -and $_ -ne $Folder })
    if ($There) { $list += $Folder }
    if (($list -join ";") -ne $old.TrimEnd(";")) { $key.SetValue("Path", ($list -join ";"), $kind) }
    $key.Close()
    # This also tells running programs that something changed.
    [Environment]::SetEnvironmentVariable("ENVY_POOL", $(if ($There) { $Folder } else { $null }), "User")
}

# "cargo" for the AIs, see tasks\cargo.cs. Its folder comes first, before the real one. Not on a PC where cargo is no command.
function Set-CargoPath([string]$Folder, [bool]$There) {
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("Environment", $true)
    $old = [string]$key.GetValue("Path", "", "DoNotExpandEnvironmentNames")
    $kind = if ($old) { $key.GetValueKind("Path") } else { "ExpandString" }
    $list = @($old -split ";" | Where-Object { $_ -and $_ -ne $Folder })
    $real = $list | Where-Object { Test-Path (Join-Path ([Environment]::ExpandEnvironmentVariables($_)) "cargo.exe") }
    if ($There -and $real) { $list = @($Folder) + $list }
    if (($list -join ";") -ne $old.TrimEnd(";")) { $key.SetValue("Path", ($list -join ";"), $kind) }
    $key.Close()
}

# ---- The part that runs on each PC. $OnThisPc is the folder to install in.
if ($OnThisPc) {
    $root = $OnThisPc
    Stop-ScheduledTask $task -ErrorAction SilentlyContinue
    # Only the pool's own programs: those that run from its folder, plus any orphaned pool SSH tunnels.
    Get-Process | Where-Object { $_.Path -and $_.Path.StartsWith("$root\", [StringComparison]::OrdinalIgnoreCase) -and -not $_.Path.StartsWith("$root\bin\", [StringComparison]::OrdinalIgnoreCase) } | Stop-Process -Force -ErrorAction SilentlyContinue
    Get-CimInstance Win32_Process -Filter "Name='ssh.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match '127\.0\.0\.1:4770\d:127\.0\.0\.1:4770\d' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Milliseconds 800
    if ($Uninstall) {
        Unregister-ScheduledTask $task -Confirm:$false -ErrorAction SilentlyContinue
        foreach ($d in "app", "tasks", "logs", "data\blobs", "data\work", "data\run", "data\cache", "data\results", "data\out") { if (Test-Path "$root\$d") { Remove-Item "$root\$d" -Recurse -Force } }
        Get-ChildItem $root -File | Remove-Item -Force
        if (Test-Path $desk) { Remove-Item $desk }
        Set-CargoPath "$root\bin" $false
        if (Test-Path "$root\bin") { Remove-Item "$root\bin" -Recurse -Force }
        Set-PoolPath $root $false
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
    # An AI may be using the old one right now. A program that runs can be renamed, not replaced.
    New-Item -ItemType Directory "$root\bin" -Force | Out-Null
    Get-ChildItem "$root\bin\cargo-old-*" | Remove-Item -Force -ErrorAction SilentlyContinue
    if (Test-Path "$root\bin\cargo.exe") { Rename-Item "$root\bin\cargo.exe" "cargo-old-$([DateTime]::Now.Ticks).exe" }
    & $csc /nologo /optimize "/out:$root\bin\cargo.exe" "$root\tasks\cargo.cs"
    if ($LASTEXITCODE -ne 0) { throw "Could not build cargo.exe" }
    Set-CargoPath "$root\bin" $true
    # Only this account may read the shared secret.
    Protect-Folder "$root\data"
    # The new scripts may prepare in another way.
    Remove-Item "$root\data\cache\*\ready", "$root\data\cache\*\failed" -ErrorAction SilentlyContinue
    # Thousands of copied and compiled files that nobody searches for.
    attrib +I "$root\data" | Out-Null; attrib +I "$root\data\*" /S /D | Out-Null
    if (-not (Test-Path "$root\data\token")) {
        $bytes = New-Object byte[] 32
        (New-Object Security.Cryptography.RNGCryptoServiceProvider).GetBytes($bytes)
        [IO.File]::WriteAllText("$root\data\token", ([BitConverter]::ToString($bytes) -replace "-"))
    }
    $cpu = ((Get-CimInstance Win32_Processor | Select-Object -First 1).Name -replace '[^\w .()-]', '').Trim()
    [IO.File]::WriteAllText("$root\start.cmd", "@echo off`r`nset POOL_HOME=$root`r`nset POOL_NODE=$Node`r`nset `"POOL_CPU=$cpu`"`r`ncd /d `"$root`"`r`nif exist data\stopped del data\stopped`r`ncall app\bin\pool.bat start`r`n")
    [IO.File]::WriteAllText("$root\pool.cmd", "@powershell -NoProfile -ExecutionPolicy Bypass -File `"%~dp0pool.ps1`" %*`r`n")
    $action = New-ScheduledTaskAction -Execute "$root\pool-start.exe" -Argument "start `"$root\logs\pool.log`" cmd.exe /d /c `"$root\start.cmd`"" -WorkingDirectory $root
    $me = "$env:COMPUTERNAME\$env:USERNAME"
    $who = New-ScheduledTaskPrincipal -UserId $me -LogonType Interactive -RunLevel Limited
    $how = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -Priority 6
    # Signing in is busy enough by itself.
    $when = New-ScheduledTaskTrigger -AtLogOn -User $me
    $when.Delay = "PT20S"
    Register-ScheduledTask $task -Action $action -Principal $who -Settings $how -Trigger $when -Description "Envy Pool: shares heavy work with the other PCs. Starts when you sign in, without a window." -Force | Out-Null
    Set-PoolPath $root $true
    $link = (New-Object -ComObject WScript.Shell).CreateShortcut($desk)
    $link.TargetPath = "$root\pool-start.exe"
    $link.Arguments = "open http://127.0.0.1:4747/ `"$task`""
    $link.WorkingDirectory = $root
    $link.IconLocation = "$root\envy-pool.ico"
    $link.Description = "Shows which PC is doing what, and starts the pool"
    $link.Save()
    Write-Output "${env:COMPUTERNAME}: Envy Pool is installed"
    return
}

# ---- An invitation: what a new PC needs to join. Runs on a PC that is in the pool.
if ($Invite) {
    $root = $PSScriptRoot
    # Windows PowerShell takes every remark of ssh for an error, also a harmless one.
    $ErrorActionPreference = "Continue"
    $mine = [regex]::Match([IO.File]::ReadAllText("$root\start.cmd"), 'POOL_NODE=(\S+)').Groups[1].Value
    $pcs = @(([IO.File]::ReadAllText("$root\cluster.json") | ConvertFrom-Json).nodes)
    if ($Invite -notin $pcs.alias -or $Invite -eq $mine) { throw "Which PC? One of: $(($pcs.alias | Where-Object { $_ -ne $mine }) -join ', ')" }
    $known = @($pcs | Where-Object { $_.status -eq "online" -and $_.ip -ne "TBD" -and $_.alias -ne $Invite })
    $key = Join-Path ([IO.Path]::GetTempPath()) "envy-pool-$PID"
    cmd /c "ssh-keygen -q -t ed25519 -N `"`" -C envy-pool-$Invite -f `"$key`""
    if ($LASTEXITCODE -ne 0) { throw "Could not make a key" }
    try {
        $public = [IO.File]::ReadAllText("$key.pub").Trim()
        $hosts = foreach ($pc in $known) {
            # The key opens nothing but the door to the pool. A new invitation replaces the one before.
            $line = "restrict,port-forwarding,permitopen=`"127.0.0.1:$($pc.pool.port)`",command=`"exit`" $public"
            $add = @"
`$f = 'C:\ProgramData\ssh\administrators_authorized_keys'
`$old = @(Get-Content `$f | Where-Object { `$_ -and `$_ -notmatch ' envy-pool-$Invite`$' })
[IO.File]::WriteAllLines(`$f, [string[]](`$old + '$line'))
'added'
"@
            $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($add))
            $call = "powershell -NoProfile -EncodedCommand $enc"
            # That file is for administrators only, and a connection by ssh has those rights. For this PC it takes a detour over another one.
            if ($pc.alias -ne $mine) { $said = ssh -n -o BatchMode=yes -o ConnectTimeout=8 $pc.alias $call 2>$null }
            else { $said = ssh -n -o BatchMode=yes -o ConnectTimeout=8 ($known | Where-Object { $_.alias -ne $mine } | Select-Object -First 1).alias "ssh -n -o BatchMode=yes $mine '$call'" 2>$null }
            if ("$said" -notmatch "added") { Write-Warning "$($pc.hostname) did not accept the key. Is it on? The new PC cannot reach it until you make another invitation."; continue }
            ssh-keyscan -t ed25519 $pc.ip 2>$null | Where-Object { $_ -match "^\S+ ssh-" }
        }
        if (-not $hosts) { throw "No PC accepted the key" }
        $file = Join-Path ([Environment]::GetFolderPath("Desktop")) "Envy Pool invitation.json"
        $what = [ordered]@{ for = $Invite; cookie = [IO.File]::ReadAllText("$root\data\cookie").Trim(); key = [IO.File]::ReadAllText($key); known_hosts = ($hosts -join "`n") + "`n"
            pcs = @($known | ForEach-Object { [ordered]@{ alias = $_.alias; ip = $_.ip; user = $_.user } }) }
        [IO.File]::WriteAllText($file, (ConvertTo-Json $what -Depth 4))
        "The invitation is on your desktop: $file"
        "Bring it to the new PC on a USB stick and put it next to the installer. It is a key to your pool: do not mail it, and delete it here afterwards."
    } finally { Remove-Item $key, "$key.pub" -ErrorAction SilentlyContinue }
    return
}

# ---- A new PC, or a new version on one, from the download.
if ($Setup) {
    if (-not (Test-Path "$PSScriptRoot\new.tar")) { throw "new.tar is missing. Unpack the whole download first" }
    # Another folder can be given with -Root. Otherwise the one from before, or the usual one.
    $want = $Root
    $root = @($(if ($want) { $want } else { "E:\dev\envy-pool", "E:\dev\worker\envy-pool", "C:\dev\envy-pool" })) | Where-Object { Test-Path "$_\data\cookie" } | Select-Object -First 1
    if ($root) {
        $Node = [regex]::Match([IO.File]::ReadAllText("$root\start.cmd"), 'POOL_NODE=(\S+)').Groups[1].Value
    } else {
        $places = $PSScriptRoot, (Split-Path $PSScriptRoot), [Environment]::GetFolderPath("Desktop"), "$HOME\Downloads"
        $file = $places | ForEach-Object { Join-Path $_ "Envy Pool invitation.json" } | Where-Object { Test-Path $_ } | Select-Object -First 1
        if (-not $file) { throw "There is no invitation here. On one of the laptops, type: pool invite desktop. Then bring `"Envy Pool invitation.json`" from its desktop, and put it next to this installer" }
        $invitation = [IO.File]::ReadAllText($file) | ConvertFrom-Json
        $Node = $invitation.for
        $root = if ($want) { $want } elseif (Test-Path "E:\") { "E:\dev\envy-pool" } else { "C:\dev\envy-pool" }
        New-Item -ItemType Directory "$root\data\ssh" -Force | Out-Null
        Protect-Folder "$root\data"
        [IO.File]::WriteAllText("$root\data\ssh\key", $invitation.key)
        [IO.File]::WriteAllText("$root\data\ssh\known_hosts", $invitation.known_hosts)
        $here = "$root\data\ssh".Replace("\", "/")
        $config = foreach ($pc in $invitation.pcs) { "Host $($pc.alias)`n  HostName $($pc.ip)`n  User $($pc.user)`n  IdentityFile $here/key`n  IdentitiesOnly yes`n  UserKnownHostsFile $here/known_hosts`n  StrictHostKeyChecking yes`n" }
        [IO.File]::WriteAllText("$root\data\ssh\config", ($config -join "`n"))
        [IO.File]::WriteAllText("$root\data\cookie", $invitation.cookie)
    }
    if (-not (Get-Command ssh -ErrorAction SilentlyContinue)) { throw "Windows' OpenSSH client is missing. Add it under Settings, System, Optional features, and start this again" }
    New-Item -ItemType Directory $root -Force | Out-Null
    Copy-Item "$PSScriptRoot\new.tar" "$root\new.tar" -Force
    & $PSCommandPath -OnThisPc $root -Node $Node
    # From here on it is of no use, and it is a key.
    if ($file) { Remove-Item $file }
    $drive = $root.Substring(0, 1)
    if (-not (Test-Path "${drive}:\dev\toolchains\godot\*\Godot_*_console.exe")) { "Godot is not in ${drive}:\dev\toolchains\godot: this PC joins, but gets no Phloem screenshots and checks. Copy that folder from a laptop." }
    if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) { "Rust is not installed: this PC joins, but compiles nothing. Get it from https://rustup.rs" }
    & "$root\pool-start.exe" open http://127.0.0.1:4747/ $task
    "Done. Envy Pool starts by itself from now on, and there is an icon on the desktop."
    return
}

# ---- The part that runs on HP-ENVY only.
if ($env:COMPUTERNAME -ne "HP-ENVY") { throw "Run this on HP-ENVY" }
$here   = "E:\dev\envy-pool"
$there  = "E:\dev\worker\envy-pool"
$build  = "E:\dev\worker\envy-pool-build"
$repo   = Split-Path $PSScriptRoot

function Invoke-Worker([string]$Script) {
    $full = "`$ProgressPreference = 'SilentlyContinue'; `$ErrorActionPreference = 'Stop'; $Script"
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($full))
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        ssh -n worker "powershell -NoProfile -ExecutionPolicy Bypass -EncodedCommand $enc" 2>&1 | ForEach-Object { "$_" } | Where-Object { $_ -notmatch '^\*\*|CLIXML|^<Objs' } | Out-Host
    } finally {
        $ErrorActionPreference = $prev
    }
    if ($LASTEXITCODE -ne 0) { throw "That failed on the worker" }
}

if ($Uninstall) {
    & $PSCommandPath -OnThisPc $here -Uninstall
    scp -q $PSCommandPath "worker:$($there.Replace('\', '/'))/install.ps1"
    Invoke-Worker "& '$there\install.ps1' -OnThisPc '$there' -Uninstall"
    return
}

Write-Host "Testing and building on the worker..." -ForegroundColor Cyan
Invoke-Worker "New-Item -ItemType Directory '$build', '$there\data' -Force | Out-Null; if (Test-Path '$build\pool') { Get-ChildItem '$build\pool' -Exclude _build, deps | Remove-Item -Recurse -Force }"
$tar = Join-Path ([IO.Path]::GetTempPath()) "envy-pool-source.tar"
# By its full path: Git Bash has another tar, which takes C: for the name of a PC.
& "$env:SystemRoot\System32\tar.exe" -cf $tar -C $repo --exclude=_build --exclude=deps --exclude=release pool pool.ps1 cluster.json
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
# Without what an earlier version left there.
if (Test-Path '_build\prod\rel') { Remove-Item '_build\prod\rel' -Recurse -Force }
`$env:MIX_ENV = 'prod'; mix.bat release --overwrite --quiet; if (`$LASTEXITCODE) { throw 'release' }
`$ErrorActionPreference = 'Stop'
`$s = '$build\stage'; if (Test-Path `$s) { Remove-Item `$s -Recurse -Force }
New-Item -ItemType Directory `$s | Out-Null
Copy-Item '_build\prod\rel\pool' "`$s\app" -Recurse
Copy-Item 'tasks' "`$s\tasks" -Recurse
Copy-Item 'helper\pool-helper.cs', 'envy-pool.ico', 'install.ps1', '$build\cluster.json', '$build\pool.ps1' `$s
tar.exe -cf '$there\new.tar' -C `$s .
Copy-Item "`$s\install.ps1" '$there\install.ps1' -Force
"@

New-Item -ItemType Directory "$here\data" -Force | Out-Null
scp -q "worker:$($there.Replace('\', '/'))/new.tar" "$here\new.tar"
if ($LASTEXITCODE -ne 0) { throw "Could not fetch the build" }

# The secret all PCs must know.
if (-not (Test-Path "$here\data\cookie")) {
    $bytes = [byte[]]::new(32)
    [Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
    [IO.File]::WriteAllText("$here\data\cookie", [Convert]::ToHexString($bytes))
}
if ($Release) {
    $out = "$PSScriptRoot\release"; $pack = "$out\Envy Pool"
    if (Test-Path $out) { Remove-Item $out -Recurse -Force }
    New-Item -ItemType Directory $pack -Force | Out-Null
    Copy-Item "$here\new.tar", $PSCommandPath $pack
    [IO.File]::WriteAllText("$pack\Install Envy Pool.cmd", "@echo off`r`npowershell -NoProfile -ExecutionPolicy Bypass -File `"%~dp0install.ps1`" -Setup`r`npause`r`n")
    Compress-Archive $pack "$out\Envy-Pool-Setup.zip"
}
scp -q "$here\data\cookie" "worker:$($there.Replace('\', '/'))/data/cookie"
if ($LASTEXITCODE -ne 0) { throw "Could not copy the secret" }

& $PSCommandPath -OnThisPc $here -Node main
Invoke-Worker "& '$there\install.ps1' -OnThisPc '$there' -Node worker"

# Both run again right away, not only after the next sign-in.
Start-ScheduledTask $task
Invoke-Worker "Start-ScheduledTask '$task'"
Write-Host "Done. Open Envy Pool from the desktop." -ForegroundColor Green
