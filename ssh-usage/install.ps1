# Turns the SSH usage tracker on for the PC it runs on. Safe to run again. No admin rights needed.
#   .\install.ps1              on HP-ENVY: installs here, then on the worker through ssh
#   .\install.ps1 -ThisPcOnly  leaves the worker alone, enough after a change to the app
#   .\install.ps1 -Uninstall   the same, but takes the tracking out again (the recorded history stays)
#
# The installed copy lives outside the repo, so switching branches does not stop the tracking.

param([switch]$Uninstall, [switch]$ThisPcOnly)

$ErrorActionPreference = "Stop"
$isMain = $env:COMPUTERNAME -eq "HP-ENVY"
if (-not $isMain -and $env:COMPUTERNAME -ne "HP-ENVY-4700U") { throw "Unknown PC: $env:COMPUTERNAME" }
$dir    = if ($isMain) { "E:\dev\ssh-usage" } else { "E:\dev\worker\ssh-usage" }
$other  = if ($isMain) { "worker,192.168.86.194" } else { "main,192.168.86.196" }
$config = Join-Path $HOME ".ssh\config"
$task   = "SSH usage tracker"

# 1. The line in the ssh config. It only starts the logger and changes no setting of the connection.
$mark = "# ssh-usage tracker (envy-cluster repo). Notes what each connection is for."
$text = [IO.File]::ReadAllText($config)
$clean = [regex]::Replace($text, "(\r?\n)*" + [regex]::Escape($mark) + "\r?\nMatch [^\r\n]*(\r?\n)?", "`n")
$new = $clean.TrimEnd() + "`n"
if (-not $Uninstall) {
    # 2. The logger, built with the compiler that comes with Windows
    New-Item -ItemType Directory $dir -Force | Out-Null
    $exe = Join-Path $dir "ssh-use-log.exe"
    $source = "$PSScriptRoot\ssh-use-log.cs"
    if (-not (Test-Path $exe) -or (Get-Item $source).LastWriteTime -gt (Get-Item $exe).LastWriteTime) {
        $fresh = Join-Path $dir "fresh.exe"
        & "C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /optimize /platform:x64 /target:exe "/out:$fresh" $source
        if ($LASTEXITCODE -ne 0) { throw "Could not build the logger" }
        # The old one may be busy measuring a connection. A running program cannot be overwritten, but it can be renamed.
        if (Test-Path $exe) { Move-Item $exe (Join-Path $dir "old-$(Get-Date -Format yyyyMMddHHmmss).exe") }
        Move-Item $fresh $exe
    }
    Get-ChildItem $dir -Filter "old-*.exe" | Remove-Item -ErrorAction SilentlyContinue
    $new += "`n$mark`nMatch host $other exec `"$($exe.Replace('\', '/'))`"`n"
}
if ($new -ne $text) {
    $backup = "$config.before-ssh-usage"
    if (-not (Test-Path $backup)) { Copy-Item $config $backup }
    [IO.File]::WriteAllText($config, $new)   # writes into the same file, so its permissions stay
}

# 3. The app, its Start menu icon and the hourly reading, on HP-ENVY only
if ($isMain) {
    $shortcut = Join-Path ([Environment]::GetFolderPath("Programs")) "SSH Usage.lnk"
    if ($Uninstall) {
        Unregister-ScheduledTask $task -Confirm:$false -ErrorAction SilentlyContinue
        if (Test-Path $shortcut) { Remove-Item $shortcut }
    } else {
        Copy-Item "$PSScriptRoot\collect.py", "$PSScriptRoot\app.pyw", "$PSScriptRoot\ssh-usage.ico" $dir -Force
        $python = (Get-Command pythonw.exe).Source
        $link = (New-Object -ComObject WScript.Shell).CreateShortcut($shortcut)
        $link.TargetPath = $python
        $link.Arguments = "`"$dir\app.pyw`""
        $link.WorkingDirectory = $dir
        $link.IconLocation = "$dir\ssh-usage.ico"
        $link.Description = "Shows whether the SSH setup between the two laptops is being used"
        $link.Save()
        $action = New-ScheduledTaskAction -Execute $python -Argument "`"$dir\collect.py`"" -WorkingDirectory $dir
        $start = (Get-Date).Date.AddHours((Get-Date).Hour + 1)
        $trigger = New-ScheduledTaskTrigger -Once -At $start -RepetitionInterval (New-TimeSpan -Hours 1)
        $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 15)
        Register-ScheduledTask $task -Action $action -Trigger $trigger -Settings $settings -Description "Reads the SSH logs of both laptops for the SSH Usage app." -Force | Out-Null
    }
}
Write-Output "${env:COMPUTERNAME}: tracking is $(if ($Uninstall) { 'off' } else { 'on' })"

# 4. The worker
if ($isMain -and -not $ThisPcOnly) {
    ssh -n worker "New-Item -ItemType Directory E:\dev\worker\ssh-usage\setup -Force | Out-Null"
    scp -q "$PSScriptRoot\install.ps1" "$PSScriptRoot\ssh-use-log.cs" "worker:E:/dev/worker/ssh-usage/setup/"
    if ($LASTEXITCODE -ne 0) { throw "Could not copy the files to the worker" }
    $flag = if ($Uninstall) { "-Uninstall" } else { "" }
    ssh -n worker "powershell -NoProfile -ExecutionPolicy Bypass -File E:\dev\worker\ssh-usage\setup\install.ps1 $flag"
    if ($LASTEXITCODE -ne 0) { throw "The worker setup failed" }
}
