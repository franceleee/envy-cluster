"""Collects how the SSH setup between the two laptops is used. app.pyw shows it.

  python collect.py            fetch new entries from both PCs
  python collect.py --print    the same, and say whether it was used today

Runs every hour on HP-ENVY as the scheduled task "SSH usage tracker". It reads on each PC:
  1. the SSH server's own Windows log: every login, whoever or whatever made it
  2. the lines ssh-use-log.exe wrote: what each connection was for, how it ended and how much data it moved
  3. how busy the processor has been since the PC was started
  4. Token Monitor's totals per day and model
and on HP-ENVY the token counts in Claude's own session logs, to know what each connection cost.
Everything ends up in ssh-usage.db next to the installed copy of this file. Only numbers and labels
are stored: no commands, no prompts, no replies.
"""
import base64, bisect, collections, csv, glob, json, os, re, sqlite3, subprocess, sys
from datetime import datetime, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
DB = os.path.join(HERE, "ssh-usage.db")
SSH = r"C:\Windows\System32\OpenSSH\ssh.exe"
PCS = {"main": "HP-ENVY", "worker": "HP-ENVY-4700U"}
USES = {"main": r"E:\dev\ssh-usage\uses", "worker": r"E:\dev\worker\ssh-usage\uses"}
LEFT_OUT = "art catcher"  # Franz: does not count as use of the setup, so it is never shown
AUTOMATIC = {"species tracker", "usage tracker", "pool link"}
UNKNOWN = "not recorded"
WORK = {"build", "test", "render", "godot", "other"}  # what the worker does for you
MOVING = {"sync", "file copy"}                        # what it takes to get the work there and back
CHECKED = {"build", "test", "render", "godot"}        # kinds that pass or fail
CLAUDE_LOGS = os.path.expanduser(r"~\.claude\projects")
# Kept by the Phloem species tracker: seconds of building per turn, and how many of them on the worker
PHLOEM_TURNS = r"E:\dev\ai_clones\Phloem-v2-tracker\v2-growth-rebuild\tools\tracker\data\turns.csv"
SSH_OWN = 41000  # bytes ssh can read for itself (settings and keys) before it sends anything, so tiny amounts show as 0
# $ per million tokens: input, 5 minute cache write, 1 hour cache write, cache read, output.
# Same list as the Phloem species tracker, 2026-12-21. Gives the same totals as Token Monitor.
PRICES = {"claude-opus-5": (4, 5, 8, .2, 20), "claude-sonnet-5": (2, 2.5, 4, .1, 10), "claude-haiku-5": (.1, .125, .2, .01, .5), "claude-fable-5": (8, 10, 16, .2, 40)}
NO_WINDOW = 0x08000000

# ssh-usage: this name in the script is also how the logger recognises the tracker's own visit.
READ = r"""
$ProgressPreference='SilentlyContinue'; [Console]::OutputEncoding=[Text.Encoding]::UTF8
$last=__LAST__; $dir='__USES__'
"T`t"+[DateTime]::UtcNow.ToString('o')
$newest=(Get-WinEvent OpenSSH/Operational -MaxEvents 1 -ErrorAction SilentlyContinue).RecordId
if($newest -lt $last){$last=0}
Get-WinEvent -LogName OpenSSH/Operational -FilterXPath "*[System[EventRecordID>$last]]" -Oldest -ErrorAction SilentlyContinue | ForEach-Object { "E`t$($_.RecordId)`t$($_.TimeCreated.ToUniversalTime().ToString('o'))`t$($_.Message -replace '\s+',' ')" }
foreach($set in @('U',$dir),@('R',($dir -replace 'uses$','results'))){ if(Test-Path $set[1]){ Get-ChildItem $set[1] -Filter *.tsv | ForEach-Object {
  if($_.BaseName -ge '__SINCE__'){ $k=$set[0]; Get-Content $_.FullName -Encoding UTF8 | ForEach-Object { "$k`t$_" } }
  elseif($_.LastWriteTime -lt (Get-Date).AddDays(-14)){ Remove-Item $_.FullName } } } }
$c=Get-CimInstance Win32_PerfRawData_PerfOS_Processor -Filter "Name='_Total'"
if($c){ "C`t$($c.PercentProcessorTime/1e7)`t$(($c.PercentUserTime+$c.PercentPrivilegedTime)/1e7)" }
$f="$env:APPDATA\Token Monitor\daily-history-calendars.json"
if(Test-Path $f){ $h=Get-Content $f -Raw -Encoding UTF8 | ConvertFrom-Json; $days=$h.calendars.($h.activeCalendar).days
  if($days){ foreach($d in $days.PSObject.Properties){ foreach($o in $d.Value.observations.PSObject.Properties.Value){
    "K`t$($d.Name)`t$($o.client)`t$($o.modelId)`t$([long]$o.tokens)`t$([long]$o.cacheReadTokens)`t$([long]$o.outputTokens+[long]$o.reasoningTokens)`t$(([double]$o.cost).ToString([Globalization.CultureInfo]::InvariantCulture))" } } } }
"DONE"
"""


def when(text):
    text = re.sub(r"(\.\d{6})\d+", r"\1", text.replace("Z", "+00:00"))
    return datetime.fromisoformat(text).timestamp()


def open_db(path=DB):
    db = sqlite3.connect(path, timeout=30)
    db.executescript("""
      create table if not exists logins(server text, raw_time text, port int, time real, ended real, ok int, primary key(server, raw_time, port));
      create table if not exists uses(pc text, raw_time text, pid int, time real, tool text, started_by text, script text, project text, kind text, primary key(pc, raw_time, pid));
      create table if not exists meta(key text primary key, value text);
      create table if not exists results(pc text, raw_time text, pid int, ended real, code int, sent int, received int, primary key(pc, raw_time, pid));
      create table if not exists cpu(pc text, time real, idle real, busy real, primary key(pc, time));
      create table if not exists tokens(pc text, day text, client text, model text, total int, reread int, written int, cost real, primary key(pc, day, client, model));
      create index if not exists logins_time on logins(server, time);
      create index if not exists uses_time on uses(pc, time);""")
    have = {c[1] for c in db.execute("pragma table_info(uses)")}
    for name, kind in (("session", "text"), ("tok_in", "real"), ("tok_out", "real"), ("tok_reread", "real"), ("cost", "real")):
        if name not in have:
            db.execute(f"alter table uses add column {name} {kind}")
    return db


def meta(db, key, default=None):
    row = db.execute("select value from meta where key=?", (key,)).fetchone()
    return row[0] if row else default


def keep(db, key, value):
    db.execute("insert or replace into meta values(?,?)", (key, str(value)))


def fetch(db, pc):
    script = (READ.replace("__LAST__", str(int(meta(db, f"last_{pc}", 0)))).replace("__USES__", USES[pc])
              .replace("__SINCE__", meta(db, f"uses_{pc}", "2000-01-01")))
    code = base64.b64encode(script.encode("utf-16-le")).decode()
    if pc == "main":
        cmd = ["powershell", "-NoProfile", "-OutputFormat", "Text", "-EncodedCommand", code]
    else:
        cmd = [SSH, "-n", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", pc, "powershell -NoProfile -OutputFormat Text -EncodedCommand " + code]
    before = datetime.now(timezone.utc).timestamp()
    try:
        r = subprocess.run(cmd, capture_output=True, timeout=300, creationflags=NO_WINDOW)
    except subprocess.TimeoutExpired:
        return f"{PCS[pc]} took too long to answer"
    lines = r.stdout.decode("utf-8", "replace").splitlines()
    if not lines or lines[-1].strip() != "DONE":
        return f"{PCS[pc]} could not be read"

    shift = 0.0
    for line in lines:
        part = line.lstrip("\ufeff").rstrip().split("\t")
        if part[0] == "T" and pc != "main":
            # The two clocks differ a little. The answer comes about a second after the call.
            shift = when(part[1]) - (before + 1.0)
            keep(db, "shift_worker", round(shift, 2))
        elif part[0] == "E":
            event(db, pc, part[2], when(part[2]) - shift, part[3])
            keep(db, f"last_{pc}", part[1])
        elif part[0] == "U" and len(part) >= 8:
            add_use(db, pc, part[1:], shift)
            keep(db, f"uses_{pc}", part[1][:10])
        elif part[0] == "R" and len(part) == 7:
            add_result(db, pc, part[1:], shift)
        elif part[0] == "C":
            db.execute("insert or replace into cpu values(?,?,?,?)", (pc, before, float(part[1].replace(",", ".")), float(part[2].replace(",", "."))))
        elif part[0] == "K" and len(part) == 8:
            db.execute("insert or replace into tokens values(?,?,?,?,?,?,?,?)", (pc, *part[1:4], int(part[4]), int(part[5]), int(part[6]), float(part[7])))
    keep(db, f"read_{pc}", datetime.now().strftime("%Y-%m-%d %H:%M"))
    return None


def fetch_all(db, pc):
    """fetch, saved as one step. Also remembers whether the PC answered, for the app."""
    asked = datetime.now().timestamp()
    with db:
        problem = fetch(db, pc)
        keep(db, f"tried_{pc}", asked)
        keep(db, f"problem_{pc}", problem or "")
        if not problem:
            keep(db, f"read_ts_{pc}", asked)
    return problem


def update(db):
    """Everything, from both PCs."""
    problems = [p for p in (fetch_all(db, pc) for pc in PCS) if p]
    with db:
        job_tokens(db)
    return problems


def add_use(db, pc, part, shift=0.0):
    part = (part + [""])[:8]
    return db.execute("insert or ignore into uses(pc,raw_time,pid,time,tool,started_by,script,project,kind,session) values(?,?,?,?,?,?,?,?,?,?)",
                      (pc, part[0], int(part[1]), when(part[0]) - shift, *part[2:])).rowcount


def add_result(db, pc, part, shift=0.0):
    code = int(part[3])
    if 256 <= code <= 0xFF00 and code % 256 == 0:
        code //= 256  # Git Bash's way of writing it, in lines from before 2026-12-22 08:00
    return db.execute("insert or ignore into results values(?,?,?,?,?,?,?)",
                      (pc, part[0], int(part[1]), when(part[2]) - shift, code, max(0, int(part[4]) - SSH_OWN), int(part[5]))).rowcount


def local_uses(db, folder=None):
    """Reads this PC's own notes straight from disk, so the app sees a new use at once.
    Returns how many new lines there are, without automatic ones."""
    new, since = 0, meta(db, "uses_main", "2000-01-01")
    folder = folder or USES["main"]
    with db:
        for kind, place in (("uses", folder), ("results", folder[:-4] + "results")):
            for path in sorted(glob.glob(os.path.join(place, "*.tsv"))):
                if os.path.basename(path)[:10] < since:
                    continue
                with open(path, encoding="utf-8") as f:
                    for line in f:
                        part = line.rstrip("\n").split("\t")
                        if not line.endswith("\n"):
                            continue
                        if kind == "results" and len(part) == 6:
                            new += add_result(db, "main", part)
                        elif kind == "uses" and len(part) >= 7:
                            added = add_use(db, "main", part)
                            new += added and part[6] not in AUTOMATIC and part[6] != LEFT_OUT
    return new


# ---------------------------------------------------------------- tokens per connection

def read_session(session):
    """The steps of one Claude session: for every reply its token counts, and when its commands ran."""
    out = []
    paths = glob.glob(os.path.join(CLAUDE_LOGS, "*", session + ".jsonl")) + glob.glob(os.path.join(CLAUDE_LOGS, "*", session, "**", "*.jsonl"), recursive=True)
    for path in paths:
        steps, by_id, calls, ends = [], {}, {}, {}
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                if '"usage"' not in line and '"tool_result"' not in line:
                    continue
                try:
                    j = json.loads(line)
                    m, t = j["message"], when(j["timestamp"])
                    if j["type"] == "assistant":
                        step = by_id.get(m["id"])
                        if step is None:
                            step = by_id[m["id"]] = dict(n=len(steps), model=m["model"], tools=0)
                            steps.append(step)
                        step["usage"] = m["usage"]  # the last line of a reply has the final count
                        for b in m["content"]:
                            if b["type"] == "tool_use":
                                step["tools"] += 1
                                if b["name"] in ("Bash", "PowerShell"):
                                    calls[b["id"]] = (t, step)
                    elif isinstance(m.get("content"), list):
                        for b in m["content"]:
                            if b.get("type") == "tool_result":
                                ends[b["tool_use_id"]] = t
                except (ValueError, KeyError, TypeError):
                    continue
        out += [dict(start=t, end=ends.get(i), id=i, step=step, steps=steps) for i, (t, step) in calls.items()]
    return sorted(out, key=lambda c: c["start"])


def price(model):
    return next((p for name, p in PRICES.items() if model.startswith(name)), None)


def job_tokens(db):
    """Gives each connection its share of the tokens Claude spent on it:
      out     what Claude wrote in the step that started it
      in      what was new to read in the step after it, which is where the result comes back
      reread  the conversation so far, read again from the cache in that step. Only shows up in the cost
    Steps that ran several commands, and commands that made several connections, are split evenly."""
    now = datetime.now().timestamp()
    skip = ",".join("'" + k + "'" for k in AUTOMATIC | {LEFT_OUT})
    waiting = db.execute(f"select distinct session from uses where pc='main' and session<>'' and tok_out is null and time>? and time<? and kind not in ({skip})", (now - 2 * 86400, now - 5)).fetchall()
    for (session,) in waiting:
        calls = read_session(session)
        if not calls:
            continue
        starts, jobs = [c["start"] for c in calls], collections.defaultdict(list)
        for rowid, t in db.execute(f"select rowid, time from uses where pc='main' and session=? and time>? and kind not in ({skip})", (session, now - 2 * 86400 - 3600)):
            before = calls[max(0, bisect.bisect_right(starts, t + 1) - 40):bisect.bisect_right(starts, t + 1)]
            during = [c for c in before if c["end"] is None or c["end"] >= t - 1]
            # a command left running in the background can connect after its step was over
            call = during[-1] if during else before[-1] if before and t - before[-1]["start"] < 600 else None
            if call:
                jobs[call["id"]].append((rowid, t, call))
        for found in jobs.values():
            call = found[0][2]
            step, share = call["step"], call["step"]["tools"] * len(found)
            after = call["steps"][step["n"] + 1] if step["n"] + 1 < len(call["steps"]) else None
            if after is None and now - found[0][1] < 3600:
                continue  # the answer has not been read yet
            out, new, again, cost = step["usage"].get("output_tokens", 0), 0, 0, 0.0
            p = price(step["model"])
            cost = out * p[4] if p else None
            if after:
                u, q = after["usage"], price(after["model"])
                hour = (u.get("cache_creation") or {}).get("ephemeral_1h_input_tokens", 0)
                made = u.get("cache_creation_input_tokens", 0)
                new, again = u.get("input_tokens", 0) + made, u.get("cache_read_input_tokens", 0)
                cost = cost + u.get("input_tokens", 0) * q[0] + (made - hour) * q[1] + hour * q[2] + again * q[3] if q and cost is not None else None
            for rowid, _, _ in found:
                db.execute("update uses set tok_in=?, tok_out=?, tok_reread=?, cost=? where rowid=?", (new / share, out / share, again / share, cost / 1e6 / share if cost is not None else None, rowid))


# ---------------------------------------------------------------- numbers over a period

def together(rows):
    """Seconds covered by the rows. Connections at the same time count once."""
    total, until = 0.0, 0.0
    for a, b in sorted((r["time"], r["time"] + (r["secs"] or 0)) for r in rows):
        total += max(0.0, b - max(a, until))
        until = max(until, b)
    return total


def processor(db, start, end):
    """How busy each PC was in that time, all programs together: {pc: share from 0 to 1}."""
    out = {}
    for pc in PCS:
        busy = idle = 0.0
        last = None
        for t, i, b in db.execute("select time, idle, busy from cpu where pc=? and time>=? order by time", (pc, start - 7 * 86400)):
            if last:
                # the counters start again at 0 when the PC does
                di, dg = (i, b) if i + b < last[1] + last[2] else (i - last[1], b - last[2])
                part = max(0.0, min(t, end) - max(last[0], start)) / max(t - last[0], 1e-9)
                idle += di * part
                busy += dg * part
            last = (t, i, b)
        if busy + idle > 60:
            out[pc] = busy / (busy + idle)
    return out


def token_totals(db, first_day, last_day):
    """Token Monitor's totals: {pc: (new to read, written, read again, $)}."""
    return {pc: (max(0, total - again - out), out, again, cost) for pc, total, again, out, cost in
            db.execute("select pc, sum(total), sum(reread), sum(written), sum(cost) from tokens where day>=? and day<=? group by pc", (first_day, last_day))}


def phloem_builds(first_day, last_day):
    """Seconds of Phloem building on the worker, and in all."""
    there = every = 0.0
    try:
        with open(PHLOEM_TURNS, encoding="utf-8") as f:
            for x in csv.DictReader(f):
                if first_day <= x["start"][:10] <= last_day:
                    there += float(x["worker_seconds"] or 0)
                    every += float(x["build_seconds"] or 0)
    except (OSError, KeyError, ValueError):
        return None
    return (there, every) if every else None


def event(db, pc, raw, t, text):
    m = re.search(r"port (\d+)", text)
    if not m or "listening" in text:
        return
    port = int(m[1])
    if "Accepted " in text:
        db.execute("insert or ignore into logins values(?,?,?,?,null,1)", (pc, raw, port, t))
        return
    row = db.execute("select rowid, ok, ended from logins where server=? and port=? and time<=? order by time desc limit 1", (pc, port, t + 1)).fetchone()
    if row and row[1] and (row[2] is None or abs(row[2] - t) < 5):  # one ending can take two lines
        if row[2] is None:
            db.execute("update logins set ended=? where rowid=?", (t, row[0]))
    elif re.search(r"Failed |Invalid user|preauth|authenticating|Connection (closed|reset) by", text):
        # several lines about one refused attempt share the port
        if not db.execute("select 1 from logins where server=? and port=? and abs(time-?)<120", (pc, port, t)).fetchone():
            db.execute("insert or ignore into logins values(?,?,?,?,?,0)", (pc, raw, port, t, t))


def measured(use):
    return dict(zip(("code", "sent", "received", "tok_in", "tok_out", "cost"), use[6:] if use else (None,) * 6))


def joined(db, since=0):
    """Every login since then, with the purpose noted for it on the PC it came from.
    Second result: uses noted after the worker was last read, whose login is still to be confirmed.
    Art Catcher logins are dropped."""
    out, waiting_for_log = [], []
    for server, client in (("worker", "main"), ("main", "worker")):
        uses = db.execute("""select u.time, u.tool, u.started_by, u.script, u.project, u.kind, r.code, r.sent, r.received, u.tok_in, u.tok_out, u.cost
            from uses u left join results r on r.pc=u.pc and r.raw_time=u.raw_time and r.pid=u.pid where u.pc=? and u.time>=? order by u.time""", (client, since - 15)).fetchall()
        read = float(meta(db, f"read_ts_{server}", 0))
        i, waiting = 0, []
        for t, ended, ok in db.execute("select time, ended, ok from logins where server=? and time>=? order by time", (server, since)):
            while i < len(uses) and uses[i][0] <= t + 3:
                waiting.append(uses[i]); i += 1
            waiting = [u for u in waiting if u[0] >= t - 15 or u[0] > read - 5]
            near = [u for u in waiting if u[0] >= t - 15] if ok else []
            use = min(near, key=lambda u: abs(t - 0.4 - u[0])) if near else None
            if use:
                waiting.remove(use)
            tool, by, script, project, kind = use[1:6] if use else ("", "", "", "", UNKNOWN)
            if kind == LEFT_OUT:
                continue
            out.append(dict(time=t, server=server, ok=ok, secs=max(0, ended - t) if ended else None, kind=kind, by=by, project=project, sure=True, **measured(use)))
        for u in waiting + uses[i:]:
            if u[0] > read - 5 and u[5] != LEFT_OUT:
                waiting_for_log.append(dict(time=u[0], server=server, ok=1, secs=None, kind=u[5], by=u[2], project=u[4], sure=False, **measured(u)))
    return sorted(out, key=lambda r: r["time"]), sorted(waiting_for_log, key=lambda r: r["time"])


def group(row):
    return "failed" if not row["ok"] else "auto" if row["kind"] in AUTOMATIC else "unknown" if row["kind"] == UNKNOWN else "real"


def main():
    db = open_db()
    problems = update(db)
    if "--print" in sys.argv:
        midnight = datetime.now().replace(hour=0, minute=0, second=0, microsecond=0).timestamp()
        real = [r for r in joined(db, midnight)[0] if group(r) == "real"]
        print(f"Used today: yes, {len(real)} times for real work" if real else "Used today: not for real work so far")
        for p in problems:
            print("Problem:", p)
    return 0


if __name__ == "__main__":
    sys.exit(main())
