# envy-cluster

Two-laptop LAN worker setup pairing **HP-ENVY** (Ryzen 5 5625U, 32 GB RAM) with **HP-ENVY-4700U** (Ryzen 7 4700U, 16 GB RAM) over passwordless OpenSSH so builds, tests, Godot headless checks, and batch renders can run across both machines (14 cores / 48 GB RAM combined).

## One-time setup on `HP-ENVY-4700U`
1. Copy `setup-worker.ps1` to `HP-ENVY-4700U`.
2. Right-click `setup-worker.ps1` and choose **Run with PowerShell** (accept the Administrator prompt).
   - Enables Windows 11's built-in OpenSSH Server (`sshd`, automatic startup).
   - Opens TCP port 22 on **Private (LAN)** networks only.
   - Sets PowerShell as the default SSH shell.
   - Installs `HP-ENVY`'s SSH public key.
   - Creates `E:\dev\worker` and `E:\dev\toolchains` (mirroring `HP-ENVY`'s `E:\dev` layout, falling back to `C:\dev` if `E:\` has less than 20 GB free) with a single shared `cargo-target` directory so multiple branches don't bloat the SSD.
   - Safe to re-run after an SSD swap or Windows reinstall.

## Two-way SSH (`HP-ENVY` ↔ `HP-ENVY-4700U`)
- Run `setup-main-sshd.ps1` once as Administrator on `HP-ENVY` (includes automatic `winget` fallback to `Microsoft.OpenSSH.Preview` for Windows 11 Insider Preview).
- `HP-ENVY` connects to `HP-ENVY-4700U` via `ssh worker` (`192.168.86.194`).
- `HP-ENVY-4700U` connects back to `HP-ENVY` via `ssh main` (`192.168.86.196`).
- `cluster.json` lists all nodes (`main`, `worker`, and the placeholder `desktop` 2080 Ti node) so agents can see which machines are available and route jobs appropriately.

## Everyday commands (run from `HP-ENVY`)
- `.\worker-status.ps1` — Check CPU, RAM, disk space, battery, and installed tools on `HP-ENVY-4700U`.
- `.\worker-run.ps1 "<command>"` — Run any PowerShell command on `HP-ENVY-4700U`.
- `.\worker-sync.ps1` — Fast-sync `Phloem-v2-rebuild` to the worker (skips `target\` and `.godot\`).
- `.\worker-check.ps1` — Sync code, run Rust build + tests + Godot headless `verify_demo.gd` on the worker, and pull `worker_demo.png` back.
- `.\parallel-shots.ps1 -Name all23 -Cell 480 -Columns 4 -Jobs @(...)` — Split a Godot screenshot batch 50/50 across both laptops simultaneously.

## Is it being used? (`ssh-usage`)
Open **SSH Usage** from the Start menu on `HP-ENVY`. It says whether the setup was used today, shows real work per day, and lists every connection. A new connection from `HP-ENVY` shows up within seconds and is confirmed from the worker's log about 20 seconds later.

What it measures, for the last 30 days or any single day, type or project:
- **Work done on the worker:** time spent on builds, tests, renders and commands there. Jobs at the same time count once. Copying files is shown apart. The share of Phloem build time comes from the Phloem species tracker, if it is there.
- **Results:** passed or failed, from the exit code that ssh returns. Runs that were cut short count as neither. Git Bash stores these codes in its own way, so the logger translates them first.
- **Data moved**, sent and received.
- **Tokens for these jobs:** *out* is what Claude wrote to start the job, *in* is what was new to read when the result came back. Read from Claude's session logs on `HP-ENVY` and split evenly when one step ran several commands. The cost also includes rereading the conversation. Antigravity does not say which job is its own, so it has no numbers per job.
- **All AI tokens:** Token Monitor's own totals on both laptops, whatever they were used for.
- **Processor in use:** average load of each laptop, all programs together.

Parts:
- `app.pyw` is the window (Python and tkinter, nothing to install). `python app.pyw --demo FILE` opens another database without contacting the laptops.
- `collect.py` reads the SSH login logs of both laptops and matches them with the notes below. The scheduled task `SSH usage tracker` runs it every hour. The history is in `E:\dev\ssh-usage\ssh-usage.db` on `HP-ENVY`, not in this repo.
- `ssh-use-log.cs` notes what each connection is for (build, test, sync, file copy...), who started it and which project, then waits for it to end to note the exit code and data size. It is started by a `Match` line at the end of the ssh config on both laptops. Commands are never stored, and if the logger is missing ssh still connects.
- The Phloem Art Catcher is left out of the numbers. One sync counts as three connections.
- Turn on: `.\ssh-usage\install.ps1` on `HP-ENVY` (does both laptops). Turn off: add `-Uninstall`.
- After changing a file in `ssh-usage`, run `install.ps1` again (`-ThisPcOnly` is enough for the app). The installed copies are in `E:\dev\ssh-usage` and `E:\dev\worker\ssh-usage`.
