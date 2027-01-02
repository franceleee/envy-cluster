# Tries tasks\cargo.cs with a pretended pool and a pretended cargo: who goes where, with which words, settings and exit code.
# powershell -File try.ps1. Nothing real is started or changed.
$t = Join-Path ([IO.Path]::GetTempPath()) "cargo-try-$PID"; $csc = "C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
foreach ($d in "pool\bin", "pool\data", "real", "repo\.git", "repo\app\src", "repo\app\target", "web\src-tauri", "none") { $null = New-Item -ItemType Directory -Force "$t\$d" }
& $csc /nologo "/out:$t\pool\bin\cargo.exe" "$PSScriptRoot\..\..\tasks\cargo.cs"; if ($LASTEXITCODE) { exit 1 }
$fake = 'class P { static int Main() { var p = System.Diagnostics.Process.GetCurrentProcess(); string l = System.Environment.CommandLine; System.Console.WriteLine("REAL " + p.PriorityClass + " " + l.Substring(l.IndexOf(".exe") + 4).TrimStart((char)34, (char)32)); string s = System.Console.IsInputRedirected ? System.Console.In.ReadToEnd() : ""; if (s.Trim() != "") System.Console.WriteLine("IN " + s.Trim()); return 42; } }'
[IO.File]::WriteAllText("$t\real.cs", $fake); & $csc /nologo "/out:$t\real\cargo.exe" "$t\real.cs"
[IO.File]::WriteAllText("$t\pool\pool.ps1", @'
param([string]$Command)
$x = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($env:POOL_CARGO)) -split "`n"
"POOL $($env:POOL_CARGO_NAME) root=$(Split-Path $env:POOL_CARGO_ROOT -Leaf) like=$($env:POOL_CARGO_LIKE) in=[$($x[0])] words=[$($x[1])] set=[$(($x | Select-Object -Skip 2 | Sort-Object) -join ';')]"
exit [int]$env:FAKE_CODE
'@)
[IO.File]::WriteAllText("$t\repo\.git\config", "[remote `"origin`"]`n`turl = https://github.com/Some/Thing.git`n")
"[package]" | Set-Content "$t\repo\app\Cargo.toml"; "[package]" | Set-Content "$t\web\src-tauri\Cargo.toml"; "{}" | Set-Content "$t\web\package.json"
'fn x() { std::env::var("MY_SWITCH"); std::env::var("MY_API_KEY"); }' | Set-Content "$t\repo\app\src\lib.rs"
$script:bad = 0
function Try-It([string]$What, [string]$In, [string]$Words, [hashtable]$Set, [string]$Want, [int]$Code) {
    $p = New-Object Diagnostics.ProcessStartInfo "$t\pool\bin\cargo.exe", $Words
    $p.UseShellExecute = $false; $p.CreateNoWindow = $true; $p.RedirectStandardOutput = $true; $p.RedirectStandardError = $true; $p.RedirectStandardInput = $true; $p.WorkingDirectory = "$t\$In"
    foreach ($n in "CLAUDECODE", "AI_AGENT", "GEMINI_CLI", "CARGO", "CARGO_HERE", "POOL_HOME", "RUSTFLAGS", "RUST_BACKTRACE", "CODEX_THREAD_ID", "CURSOR_AGENT", "ANTIGRAVITY_AGENT", "CODEX_SANDBOX") { $p.EnvironmentVariables.Remove($n) }
    $p.EnvironmentVariables["PATH"] = "$t\pool\bin;$t\real;$env:SystemRoot\System32"; $p.EnvironmentVariables["FAKE_CODE"] = "0"
    foreach ($k in $Set.Keys) { $p.EnvironmentVariables[$k] = $Set[$k] }
    $r = [Diagnostics.Process]::Start($p); $r.StandardInput.WriteLine("hello"); $r.StandardInput.Close()
    $err = $r.StandardError.ReadToEndAsync(); $out = $r.StandardOutput.ReadToEnd(); $r.WaitForExit(); $all = ($out + $err.Result).Trim() -replace "\r?\n", " | "
    $ok = $all -match $Want -and $r.ExitCode -eq $Code
    if (-not $ok) { $script:bad++ }
    "$(if ($ok) { 'ok  ' } else { 'FAIL' }) $What$(if (-not $ok) { ": exit $($r.ExitCode), $all" })"
}
$ai = @{ CLAUDECODE = "1" }
function With([hashtable]$More) { $h = $ai.Clone(); foreach ($k in $More.Keys) { $h[$k] = $More[$k] }; $h }
Try-It "a person: the real one, same words, usual priority" "repo\app" 'test -- "a b"  c' @{} '^REAL Normal test -- "a b"  c \| IN hello$' 42
Try-It "an AI's test goes to the pool, words untouched" "repo\app" 'test -p x -- "a b"  c' $ai 'POOL cargo-test root=app like=github.com/some/thing\\app in=\[\] words=\[test -p x -- "a b"  c\] set=\[\]$' 0
Try-It "a failed test fails here too" "repo\app" 'test' (With @{ FAKE_CODE = "101" }) '^POOL' 101
Try-It "the pool cannot: here, gently" "repo\app" 'test' (With @{ FAKE_CODE = "75" }) 'could not do it.*' 42
Try-It "  and with low priority" "repo\app" 'test' (With @{ FAKE_CODE = "75" }) 'REAL BelowNormal test' 42
Try-It "from a folder inside" "repo\app\src" 'check' $ai 'POOL cargo-check root=app .*in=\[src\]' 0
Try-It "a build stays, gently" "repo\app" 'build --release' $ai '^REAL BelowNormal build --release' 42
Try-It "running stays at the usual priority" "repo\app" 'run' $ai '^REAL Normal run' 42
Try-It "tests that are only built stay" "repo\app" 'test --no-run' $ai 'REAL BelowNormal' 42
Try-It "--no-run behind -- is for the test" "repo\app" 'test -- --no-run' $ai '^POOL' 0
Try-It "a folder of this PC in it stays" "repo\app" 'test --manifest-path E:\x\Cargo.toml' $ai 'named in it.*' 42
Try-It "CARGO_HERE" "repo\app" 'test' (With @{ CARGO_HERE = "1" }) '^REAL' 42
Try-It "inside of cargo" "repo\app" 'test' (With @{ CARGO = "x" }) '^REAL' 42
Try-It "inside of the pool" "repo\app" 'test' (With @{ POOL_HOME = "x" }) '^REAL' 42
Try-It "settings go along, others do not" "repo\app" 'test' (With @{ MY_SWITCH = "on"; RUST_BACKTRACE = "1"; OTHER = "no" }) 'set=\[MY_SWITCH=on;RUST_BACKTRACE=1\]$' 0
Try-It "a secret never leaves" "repo\app" 'test' (With @{ MY_API_KEY = "abc" }) 'MY_API_KEY is set' 42
Try-It "a setting with a folder stays" "repo\app" 'test' (With @{ MY_SWITCH = "E:\data" }) 'MY_SWITCH is set' 42
Try-It "a Tauri program goes as a whole" "web\src-tauri" 'test' $ai 'root=web .*in=\[src-tauri\]' 0
Try-It "  also from the folder above" "web" 'test --manifest-path src-tauri/Cargo.toml' $ai 'root=web .*in=\[\]' 0
Try-It "no Rust here" "none" 'test' $ai 'no Cargo.toml.*' 42
"x" | Set-Content "$t\pool\data\stopped"
Try-It "the pool was stopped by somebody" "repo\app" 'test' $ai 'could not do it' 42
Remove-Item $t -Recurse -Force
if ($script:bad) { "$($script:bad) FAILED"; exit 1 }; "all passed"
