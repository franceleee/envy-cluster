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
- `.\parallel-shots.ps1 -Name all23 -Cell 480 -Columns 4 -Jobs @(...)` — Split a Godot screenshot batch 50/50 across both laptops simultaneously. `pool.ps1 shots` does this better.

## Envy Pool (`pool`)
Hand in work, and the pool picks the laptop for each piece. Open **Envy Pool** from the desktop of `HP-ENVY` to see who does what, or use the command line:

- `.\pool.ps1 shots -Name all23 -Cell 480 -Columns 4 -Jobs ceiba_pentandra@1460,cocos_nucifera@1460`: Godot screenshots, split over the PCs and put together in `scratch\all23.png`.
- `.\pool.ps1 check -SourceDir E:\dev\ai_clones\Phloem`: compiles Phloem on both PCs, then runs all its Rust tests and Godot checks, as its own `tools\check.ps1` does. Changes nothing in that folder.
- `.\pool.ps1 build -SourceDir E:\dev\ai_clones\Phloem`: compiles Phloem on the PC with the most room and puts `phloem_gdext.dll` in that folder's `target\debug`. Inside a Phloem folder, `-SourceDir` is not needed.
- `.\pool.ps1`: who is there and what is running.
- `.\pool.ps1 off worker` / `on worker`: stop or resume giving a PC jobs.
- `.\pool.ps1 cancel 12`, `.\pool.ps1 stop`

**What it may use of a PC** (the rules are in `pool/lib/pool/policy.ex`):

| The PC is | The pool takes |
|---|---|
| untouched for 2 minutes | all threads but one |
| in use | half the threads, below normal priority |
| running something full screen, or in heavy use for 6 seconds | nothing, running jobs are paused |
| on battery | nothing, running jobs are paused |

1.5 GB of memory always stays free. The pool's own load does not count as use. A job that stays paused for a minute starts again on another PC, if one has room.

**When something breaks:** the tasks of a PC that drops out go back in the queue: at once if its program crashes or the connection closes, after about 15 seconds if it goes silent, as in sleep. If the service on `HP-ENVY` stops, the queue is still on disk, and it goes on after a restart. A task that fails is tried once more, on the other PC if possible. `check` says so when a test passed only on the second try. It also names the folder with the full output of what failed.

**Is it faster?** Measured on 2026-12-23, against `tools\shots.ps1` on `HP-ENVY` alone:

| Shots | One PC | Pool |
|---|---|---|
| 28 | 4.7 s | 4 to 5 s |
| 280 | 35.7 s | 19 to 21 s |

All Phloem checks after a small change in its code (97 Rust tests, 4 Godot checks), against `tools\check.ps1`:

| One PC, all of it busy | Pool, half of `HP-ENVY` free |
|---|---|
| 145 s | 98 s |

The first check on a PC, or one after a long time, compiles everything and takes minutes longer. The slowest test alone takes about a minute, so more PCs will not make it much faster.

So it pays for large batches. A task has to take much longer than starting its program, which is why a task here makes 20 shots.

**A new kind of task** is a file in `pool/tasks`, see `godot-shots.json`:
- `files`: what to copy from the project. Tasks work on a copy from the moment the batch was handed in, so you can go on editing. Only files a PC does not have yet are sent.
- `run`: the program and its arguments. `{files}` is that copy, `{out}` the folder whose contents are sent back, `{items}` or `{item}` what to do, `{tool:godot}` a program from `cluster.json`, other names come from `params`.
- `needs`: `cores` (threads), `ram_mb` and `gpu`. `per_task`: items per task. `timeout_s`: time paused does not count.
- `expect`: files it must make. `fail_on`: words in its output that mean failure, for programs that report success anyway.
- `prepare`: a command that runs once per PC before the first task, such as compiling, see `phloem-tests.json`. It gets the folder `{cache}`, which stays for the next batch. Batches with other files wait until the ones using it are done. If it fails, the batch fails without trying it again for every task.
- `env`: variables for the programs. What only one PC needs, such as where its Rust is, goes under `tools` and `env` of that PC in `cluster.json`.
- `finish` and `result`: the command that puts everything together on `HP-ENVY`, and where the result goes.

Scripts for it go in the same folder, as `{tasks}`. Then run `.\pool\install.ps1` to install it, and add a command to `pool.ps1`.

**How the Phloem checks work**
- Each PC compiles for itself, because the test programs only work in the folder they were compiled in. That is always the same folder, `data\cache\phloem\project`: compiling after a small change takes seconds there, in a new folder a minute. It takes about 2.5 GB per PC.
- The tests are split into 24 shares. The ones that were slow last time (`data\phloem-slow-tests.txt`) start first. At the end the pool compares the list of all tests with what really ran, so a forgotten test fails the batch.
- Every Godot check gets its own `saves` folder. In a shared one `verify_setup` of Phloem before 0.3.32 fails now and then, because `verify_game` saves a test game just when the other looks whether nothing was saved.
- `HP-ENVY` compiles with the GNU version of Rust and the worker with Microsoft's, so a test that depends on one of them shows up. A build can come from either, the game loads both.

**How it works**
- `pool/lib` is one Elixir program on both PCs. `HP-ENVY` also has the queue, the dashboard and the connections (`link.ex`).
- The PCs talk through an SSH tunnel with the existing key. The pool only listens on `127.0.0.1`, so no port is opened on the network. They also share a secret in `data\cookie`.
- `pool/helper/pool-helper.cs` is the Windows side: it reads the load, and runs jobs on a hidden desktop, so no window pops up. If the pool dies, Windows ends the jobs with it.
- `.\pool\install.ps1` tests and builds on the worker, then installs in `E:\dev\envy-pool` and `E:\dev\worker\envy-pool`. `-Uninstall` removes it. Elixir is only on the worker, in `E:\dev\toolchains`; the build brings its own Erlang.
- Nothing starts with Windows. Starting the pool on `HP-ENVY` starts it on the worker, through a scheduled task without a schedule. Someone must be signed in there. The worker's part ends by itself 5 minutes after `HP-ENVY` is gone.
- Logs are in `logs\pool.log`. In SSH Usage the tunnel is listed as "Envy Pool link" under automatic check-ins. The pool's work itself is not counted there.

**Adding the desktop:** give it SSH as `ssh desktop`, fill in its `cluster.json` entry with `"status": "online"`, and extend `install.ps1`, which only knows the two laptops now.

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
