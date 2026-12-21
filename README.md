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
