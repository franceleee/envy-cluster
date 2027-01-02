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
- `cluster.json` lists all nodes (`main`, `worker`, and `desktop`, which is Franz-Desktop with a GTX 1080) so agents can see which machines are available and route jobs appropriately.

## Everyday commands (run from `HP-ENVY`)
- `.\worker-status.ps1` — Check CPU, RAM, disk space, battery, and installed tools on `HP-ENVY-4700U`.
- `.\worker-run.ps1 "<command>"` — Run any PowerShell command on `HP-ENVY-4700U`.
- `.\worker-sync.ps1` — Fast-sync `Phloem-v2-rebuild` to the worker (skips `target\` and `.godot\`).
- `.\worker-check.ps1` — Sync code, run Rust build + tests + Godot headless `verify_demo.gd` on the worker, and pull `worker_demo.png` back.
- `.\parallel-shots.ps1 -Name all23 -Cell 480 -Columns 4 -Jobs @(...)` — Split a Godot screenshot batch 50/50 across both laptops simultaneously. `pool shots` does this better.

## Envy Pool (`pool`)
Every PC runs the same pool, and none is in charge. Hand in work on any of them, and each piece goes to a PC that has room for it now. It starts by itself at sign-in, without a window. Open **Envy Pool** from the desktop to see who does what, and **Usage and temperatures** there for how well they worked as one.

In the folder of any project:
- `pool run "cargo test"`: any command, on the PC with the most room. Shows its output and ends with its exit code.
- `pool run "python render.py {item}" -Items a,b,c`: one piece per item, spread over the PCs. `-Cores`, `-RamMB` and `-Gpu` say what one piece needs.
- `pool`: who is there and what is running. `pool cancel main-12`, `pool off worker`, `pool on worker`.
- `pool stop`: ends it on this PC until the next sign-in or `pool start`. The others go on. `pool stop all` ends all of them.

**`cargo` of an AI goes there by itself** (Franz, 2027-01-02). `bin\cargo.exe` stands before the real one in the PATH, see `pool/tasks/cargo.cs`:
- It only acts when an AI started it (such as `CLAUDECODE`). For people, the Autobuilder and the pool itself the real cargo gets the same words and nothing else happens.
- `cargo test`, `check` and `clippy` run in the pool, with the same words, exit code and the settings the program reads. All clones of a repository share their compiled files there.
- `cargo build` runs on the PC itself, because its result is needed there, but below normal priority. So do tests that name a folder of this PC, need a key, or are only built (`--no-run`).
- When no PC starts on it within a minute, or the pool is off, it runs on the PC itself below normal priority, and says why.
- When the AI stops waiting, the pool stops the job after a minute.
- `CARGO_HERE=1` keeps it on this PC. `pool/test/cargo/try.ps1` tries all of this with a pretended pool.
- Programs that were open before it was installed still know the old PATH: it works in Claude after Claude was closed and opened again.

For Phloem:
- `pool check`: compiles it, then runs all its Rust tests and Godot checks, as its own `tools\check.ps1` does. Changes nothing in that folder, except that the pictures of the Godot checks go in `scratch`, as with `tools\check.ps1`. `-Only rust,panel` runs only those. `-MaxWait 60` gives up with exit code 75 when no PC starts on it in that time.
- `pool build`: compiles it and puts `phloem_gdext.dll` in that folder's `target\debug`.
- `pool shots -Name all23 -Cell 480 -Columns 4 -Jobs ceiba_pentandra@1460,cocos_nucifera@1460`: Godot screenshots, put together in `scratch\all23.png`.

**A command runs in a copy** of the folder, without `.git`, `target`, `node_modules`, `.venv` and the like. What it leaves in those stays for the next time, so compiling takes long only once per PC. Files it makes or changes come back, but never over a file you changed meanwhile: that one gets `.from-pool` behind its name. `-Out target\release\app.exe` also brings back a file from a folder that is left out. A PC without the program is skipped. Whole drives, the user folder, pictures, videos and music are refused.

**A PC that somebody uses is left alone**, whichever of them it is (`pool/lib/pool/policy.ex`, looked at every 2 seconds). It counts as used when:
- it was touched in the last 3 minutes, or it plays sound (until a minute after the last sound),
- a full screen app is open, such as a game,
- a heavy program of yours runs for 10 seconds, such as a render: more than 35% of the processor or 30% of the graphics card. Also when you are away.

Then it gets no new jobs. Heavy jobs that run there (more than 2 threads, or graphics) stop within seconds and start again on another PC after 20 seconds, or wait if there is none. Under a game or a render the small ones stop as well. Only when somebody uses **every** PC, small jobs go on gently, where just the keyboard or sound is in use. Heavy ones wait.

Of a free PC the pool uses what other programs leave, less 1 thread and 1.5 GB of memory. On battery jobs wait, unless `battery_min` is set for that PC in `cluster.json`: then they run down to that percentage. Jobs run below normal priority.

**Who gets which piece** (`pool/lib/pool/plan.ex`):
- Franz's rule (2027-01-01): work goes where it makes sense for the use of electricity and for sharing the wear. The desktop must not win just because it is the fastest.
- The PC that needs the least electricity for the whole piece gets it: how long such pieces take there, times what a busy thread costs there (`watts` in `cluster.json`).
- Where that differs less than 15%, the PC that worked least in the last 7 days gets it. No PC does more than 55% of the work of a week if another economical one is free.
- A PC that needs more than 1.5 times as much electricity, in practice the desktop, only helps when the others are full and it would take more than 2 minutes without it, when they are in use or off, or when only it can do the work.
- `pool run -Nvidia` is for work that needs the NVIDIA card. It waits for the desktop.
- Each piece remembers why its PC got it. The Usage page shows that, with the part of the work each PC did. A test fails when the desktop gets work without such a reason.

Measured on 2027-01-01 from the records of the Energy Meter, processor only, all threads busy compared with at rest: `HP-ENVY` 20 W more, `HP-ENVY-4700U` 18 W, `Franz-Desktop` 45 W. For the same Phloem tests `HP-ENVY` took 0.96 and `HP-ENVY-4700U` 0.63 times as long as the desktop, partly because the desktop was in use. LADWP plan R-1A has the same price all day, so waiting for the night saves nothing.

- Of one job the pieces that took longest before go first. A long one that starts last keeps everybody waiting at the end.
- Of the jobs from one PC, the one with the least work left goes first. A long job moves up while it waits, so its turn always comes.
- A failure that would only come back is not tried again: `final` in a kind of task holds the words that say so.

**The Usage page** answers one question, for a day or the last 30: did the PCs work as one, and what held them back?
- A lane is one thread of a processor. While there was work, each lane was either at work for the pool, in use by your own programs, kept free for you, free although pieces were waiting, free because nothing was left to hand out, or of a PC that was not in the pool (`pool/lib/pool/lanes.ex`). That is counted per minute and is measured, not estimated.
- Jobs at the same time count once in "Jobs ran for".
- Under it: which other programs were in the way, each PC with its temperatures, each job, and which pieces still fail and why.
- "One PC: about" behind a job is the only estimate (`pool/lib/pool/saved.ex`): the same pieces on only the PC they were handed in on, from pieces that both PCs did before. With fewer than 5 of those there is no estimate.

**Temperatures** of the processor and the graphics card come from MSI Afterburner, which has to run on that PC. They are on the first page now, and on the Usage page over time. From 90 °C (processor) or 85 °C (graphics card) they are marked as hot. The pool only shows them. That is on purpose: Franz looks after the cooling, and the laptops limit themselves (2027-01-01). Do not build a limit.

**When a PC disappears:** every PC has the list of work, the files and the results. One of them, the lead, hands out the work. If it disappears, or its owner needs all of it for 30 seconds, the most capable PC that is available goes on.
- Pieces on the other PCs just keep running. What ran on the lost one starts again, divided over the ones that are left.
- If the PC where work was handed in is away at the end, another puts the results together and hands them over when it is back.
- PCs that lost sight of each other both go on, and make one list of it when they meet again.
- A pool that crashed is started again by another PC, unless you stopped it.
- A task of Phloem that fails is tried once more, on another PC if possible, and `check` says so when only the second try passed. A command of `pool run` is not repeated.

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

So it pays for large batches. A task has to take much longer than starting its program, which is why a task here makes 20 shots. These were measured before the PCs became equal; what a job does has not changed since.

**A ready-made kind of task** is only needed for work that has to be prepared or put together in a special way. It is a file in `pool/tasks`, see `godot-shots.json`:
- `files`: what to copy from the project. Tasks work on a copy from the moment the batch was handed in, so you can go on editing. Only files a PC does not have yet are sent.
- `run`: the program and its arguments. `{files}` is that copy, `{out}` the folder whose contents are sent back, `{items}` or `{item}` what to do, `{tool:godot}` a program from `cluster.json`, other names come from `params`.
- `needs`: `cores` (threads), `ram_mb` and `gpu`. `per_task`: items per task. `timeout_s`: time paused does not count.
- `expect`: files it must make. `fail_on`: words in its output that mean failure, for programs that report success anyway. `final`: words in the reason of a failure that mean another try is useless.
- `prepare`: a command that runs once per PC before the first task, such as compiling, see `phloem-tests.json`. It gets the folder `{cache}`, which stays for the next batch. Batches with other files wait until the ones using it are done. If it fails, the batch fails without trying it again for every task.
- `env`: variables for the programs. What only one PC needs, such as where its Rust is, goes under `tools` and `env` of that PC in `cluster.json`.
- `finish` and `result` (`{outputs}` are all files that were made, `{folders}` their folders): the command that puts everything together on the PC where it was handed in, and where the result goes.

Scripts for it go in the same folder, as `{tasks}`. Then run `.\pool\install.ps1` to install it, and add a command to `pool.ps1`.

**How the Phloem checks work**
- Each PC compiles for itself, because the test programs only work in the folder they were compiled in. That is always the same folder, `data\cache\phloem\project`: compiling after a small change takes seconds there, in a new folder a minute. It takes about 2.5 GB per PC.
- The tests are split into 24 shares. The ones that were slow last time (`data\phloem-slow-tests.txt`) start first. At the end the pool compares the list of all tests with what really ran, so a forgotten test fails the batch.
- Every Godot check gets its own `saves` folder. In a shared one `verify_setup` of Phloem before 0.3.32 fails now and then, because `verify_game` saves a test game just when the other looks whether nothing was saved. It holds links to the folders of the copy and the loose files next to them, such as `genera.json`.
- `verify_films` runs both of its parts, `films` and `scenes`.
- `HP-ENVY` compiles with the GNU version of Rust and the worker with Microsoft's, so a test that depends on one of them shows up. A build can come from either, the game loads both.

**How it works**
- `pool/lib` is one Elixir program, the same on every PC. `queue.ex` is the list of work and who hands it out, `merge.ex` makes one list of two, `host.ex` guards the own PC, `link.ex` connects each pair.
- The PCs talk through SSH tunnels with the existing keys, one per pair, from whichever side works. The pool only listens on `127.0.0.1`, so no port is opened on the network. They also share a secret in `data\cookie`.
- `pool/helper/pool-helper.cs` is the Windows side: it reads the load, and runs jobs on a hidden desktop, so no window pops up. Without a hidden desktop a job does not start. That does not mute them: every task that starts Godot has to say `--audio-driver Dummy`, and a test checks it. A job that makes sound anyway is stopped within a moment and not tried on another PC. If the pool dies, Windows ends the jobs with it.
- `usage.ex` keeps the history: per minute how much the pool and everything else used, the temperatures and the busiest other program, and every job. Each PC writes about itself in `data\usage` and copies what the others wrote, so every PC has all of it, for 400 days.
- Logs are in `logs\pool.log`. In SSH Usage the tunnel is listed as "Envy Pool link" under automatic check-ins. The pool's work itself is not counted there.
- `.\pool\install.ps1` on `HP-ENVY` tests and builds on the worker, then installs in `E:\dev\envy-pool` and `E:\dev\worker\envy-pool`. `-Release` also makes the download for other PCs. `-Uninstall` removes it. All PCs need the same version to work together.

**Adding a PC, such as the desktop**
1. On `HP-ENVY`, type `pool invite desktop`. This makes a key that opens nothing but the pool on both laptops, and puts `Envy Pool invitation.json` on the desktop.
2. On the new PC, download `Envy-Pool-Setup.zip` from the [releases](https://github.com/franceleee/envy-cluster/releases) and unpack it.
3. Bring the invitation on a USB stick, put it next to the installer, and start **Install Envy Pool.cmd**. It installs, starts and joins by itself, and deletes the invitation there. Delete the other copies too: it is a key.

A PC that can already log in to `HP-ENVY` by SSH can fetch both with `scp` instead of a USB stick. `Franz-Desktop` was added that way.

No admin rights, SSH server or open port are needed on the new PC. It connects to the laptops by itself, they cannot connect to it. For Phloem's work it needs Rust, installed as usual, and the folder `dev\toolchains\godot` of a laptop; the installer says what is missing. A later version installs over it without an invitation.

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
