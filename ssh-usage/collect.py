"""Answers "is the SSH setup being used?" and writes the answer to Obsidian.

  python collect.py            fetch new entries from both PCs, then update the note
  python collect.py --print    the same, and print the note

Runs every hour on HP-ENVY as the scheduled task "SSH usage tracker". It reads two things on each PC:
  1. the SSH server's own Windows log: every login, whoever or whatever made it
  2. the lines ssh-use-log.exe wrote: what each connection was for
Everything ends up in ssh-usage.db next to the installed copy of this file. No commands are stored.
"""
import base64, collections, json, os, re, sqlite3, subprocess, sys
from datetime import datetime, timedelta, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
DB = os.path.join(HERE, "ssh-usage.db")
NOTE = r"H:\My Drive\franz\AI\Projects\Envy Cluster\SSH Usage.md"
SSH = r"C:\Windows\System32\OpenSSH\ssh.exe"
PCS = {"main": "HP-ENVY", "worker": "HP-ENVY-4700U"}
USES = {"main": r"E:\dev\ssh-usage\uses", "worker": r"E:\dev\worker\ssh-usage\uses"}
LEFT_OUT = "art catcher"  # Franz: does not count as use of the setup, so it never reaches the note
AUTOMATIC = {"species tracker", "usage tracker"}
UNKNOWN = "not recorded"
NO_WINDOW = 0x08000000

# ssh-usage: this name in the script is also how the logger recognises the tracker's own visit.
READ = r"""
$ProgressPreference='SilentlyContinue'; [Console]::OutputEncoding=[Text.Encoding]::UTF8
$last=__LAST__; $dir='__USES__'
"T`t"+[DateTime]::UtcNow.ToString('o')
$newest=(Get-WinEvent OpenSSH/Operational -MaxEvents 1 -ErrorAction SilentlyContinue).RecordId
if($newest -lt $last){$last=0}
Get-WinEvent -LogName OpenSSH/Operational -FilterXPath "*[System[EventRecordID>$last]]" -Oldest -ErrorAction SilentlyContinue | ForEach-Object { "E`t$($_.RecordId)`t$($_.TimeCreated.ToUniversalTime().ToString('o'))`t$($_.Message -replace '\s+',' ')" }
if(Test-Path $dir){ Get-ChildItem $dir -Filter *.tsv | ForEach-Object {
  if($_.BaseName -ge '__SINCE__'){ Get-Content $_.FullName -Encoding UTF8 | ForEach-Object { "U`t$_" } }
  elseif($_.LastWriteTime -lt (Get-Date).AddDays(-14)){ Remove-Item $_.FullName } } }
"DONE"
"""


def when(text):
    text = re.sub(r"(\.\d{6})\d+", r"\1", text.replace("Z", "+00:00"))
    return datetime.fromisoformat(text).timestamp()


def open_db():
    db = sqlite3.connect(DB, timeout=30)
    db.executescript("""
      create table if not exists logins(server text, raw_time text, port int, time real, ended real, ok int, primary key(server, raw_time, port));
      create table if not exists uses(pc text, raw_time text, pid int, time real, tool text, started_by text, script text, project text, kind text, primary key(pc, raw_time, pid));
      create table if not exists meta(key text primary key, value text);""")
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
        elif part[0] == "U" and len(part) == 8:
            db.execute("insert or ignore into uses values(?,?,?,?,?,?,?,?,?)", (pc, part[1], int(part[2]), when(part[1]) - shift, *part[3:]))
            keep(db, f"uses_{pc}", part[1][:10])
    keep(db, f"read_{pc}", datetime.now().strftime("%Y-%m-%d %H:%M"))
    return None


def event(db, pc, raw, t, text):
    m = re.search(r"port (\d+)", text)
    if not m or "listening" in text:
        return
    port = int(m[1])
    if "Accepted " in text:
        db.execute("insert or ignore into logins values(?,?,?,?,null,1)", (pc, raw, port, t))
        return
    row = db.execute("select rowid, ok, ended from logins where server=? and port=? and time<=? order by time desc limit 1", (pc, port, t + 1)).fetchone()
    if row and row[1] and row[2] is None:
        db.execute("update logins set ended=? where rowid=?", (t, row[0]))
    elif re.search(r"Failed |Invalid user|preauth|authenticating|Connection (closed|reset) by", text):
        # several lines about one refused attempt share the port
        if not db.execute("select 1 from logins where server=? and port=? and abs(time-?)<120", (pc, port, t)).fetchone():
            db.execute("insert or ignore into logins values(?,?,?,?,?,0)", (pc, raw, port, t, t))


def joined(db):
    """Every login with the purpose noted for it on the PC it came from. Art Catcher logins are dropped."""
    out = []
    for server, client in (("worker", "main"), ("main", "worker")):
        uses = db.execute("select time, tool, started_by, script, project, kind from uses where pc=? order by time", (client,)).fetchall()
        i, waiting = 0, []
        for t, ended, ok in db.execute("select time, ended, ok from logins where server=? order by time", (server,)):
            while i < len(uses) and uses[i][0] <= t + 3:
                waiting.append(uses[i]); i += 1
            waiting = [u for u in waiting if u[0] >= t - 15]
            use = min(waiting, key=lambda u: abs(t - 0.4 - u[0])) if waiting and ok else None
            if use:
                waiting.remove(use)
            tool, by, script, project, kind = use[1:] if use else ("", "", "", "", UNKNOWN)
            if kind == LEFT_OUT:
                continue
            out.append(dict(time=t, server=server, ok=ok, secs=max(0, ended - t) if ended else 0, kind=kind, by=by, project=project))
    return sorted(out, key=lambda r: r["time"])


def span(secs):
    return f"{secs:.0f} s" if secs < 90 else f"{secs / 60:.0f} min" if secs < 5400 else f"{secs / 3600:.1f} h"


def report(db, problems):
    rows = joined(db)
    now = datetime.now()
    today = now.strftime("%Y-%m-%d")
    for r in rows:
        r["day"] = datetime.fromtimestamp(r["time"]).strftime("%Y-%m-%d")
        r["group"] = "failed" if not r["ok"] else "auto" if r["kind"] in AUTOMATIC else "unknown" if r["kind"] == UNKNOWN else "real"
    real = [r for r in rows if r["group"] == "real"]
    here = [r for r in real if r["day"] == today]
    if here:
        top = f"**Used today: yes, {len(here)} times for real work.**"
    elif real:
        top = "**Used today: not for real work so far.**"
    else:
        top = "**No real work recorded yet.**"
    if real:
        r = real[-1]
        top += f" Last use: {datetime.fromtimestamp(r['time']):%Y-%m-%d %H:%M}, {r['kind']}" + (f" for {r['project']}" if r["project"] else "") + (f", started by {r['by']}" if r["by"] else "") + "."

    days = collections.defaultdict(collections.Counter)
    for r in rows:
        days[r["day"]][r["group"]] += 1
        if r["group"] == "real":
            days[r["day"]]["to_" + r["server"]] += 1
            days[r["day"]]["secs"] += r["secs"]
    out = ["---", "tags:", "  - homelab", "  - networking", 'author: "[[Franz]]"', "---", "# SSH Usage", "",
           "Is the SSH link between the two laptops being used? Updated every hour by a script, so do not edit by hand.", "", top, ""]
    out += [f"> [!warning] {p}. The numbers below may be behind." for p in problems] + ([""] if problems else [])
    out += ["## By day, last 14 days with activity", "| day | real work | time connected | to the worker | to HP-ENVY | automatic check-ins | purpose not recorded | refused or dropped |", "|---|---|---|---|---|---|---|---|"]
    for d in sorted(days, reverse=True)[:14]:
        c = days[d]
        out.append(f"| {d} | **{c['real']}** | {span(c['secs'])} | {c['to_worker']} | {c['to_main']} | {c['auto']} | {c['unknown']} | {c['failed']} |")

    week = (now - timedelta(days=6)).strftime("%Y-%m-%d")
    for title, groups in (("What the real work was, last 7 days", {"real"}), ("Automatic check-ins, last 7 days", {"auto"})):
        sums = collections.defaultdict(lambda: [0, 0.0, 0.0])
        for r in rows:
            if r["group"] in groups and r["day"] >= week:
                s = sums[(r["kind"], r["project"] or "-", r["by"] or "-", PCS[r["server"]])]
                s[0] += 1; s[1] += r["secs"]; s[2] = r["time"]
        out += ["", "## " + title, "| what | project | started by | ran on | times | time connected | last |", "|---|---|---|---|---|---|---|"]
        for k, s in sorted(sums.items(), key=lambda x: -x[1][0])[:25]:
            out.append("| " + " | ".join(x.replace("|", "/") for x in k) + f" | {s[0]} | {span(s[1])} | {datetime.fromtimestamp(s[2]):%m-%d %H:%M} |")
        if not sums:
            out.append("| nothing yet | | | | | | |")
    out += ["", "## How to read it",
            "- **Real work** is one connection each: a build, test, sync, file copy or command. One sync makes three connections.",
            "- **Automatic check-ins** are the species tracker and this tracker. They do not count as real work.",
            "- **The Art Catcher is left out** of every number, except for old logins under *purpose not recorded*, where it cannot be told apart.",
            "- **Purpose not recorded:** the login happened, but nothing said what it was for. That is every login before the tracker was turned on (2026-12-22).",
            "- Commands are never stored, only the kind of work.",
            f"- Last read: HP-ENVY {meta(db, 'read_main', 'never')}, HP-ENVY-4700U {meta(db, 'read_worker', 'never')}.",
            "", "Scripts: `ssh-usage` in https://github.com/franceleee/envy-cluster. Related: [[Two-Laptop LAN Worker Cluster]]", ""]
    return "\n".join(out)


def main():
    db = open_db()
    problems = []
    for pc in PCS:
        with db:
            p = fetch(db, pc)
        if p:
            problems.append(p)
    text = report(db, problems)
    if os.path.isdir(os.path.dirname(NOTE)):
        with open(NOTE + ".tmp", "w", encoding="utf-8", newline="\n") as f:
            f.write(text)
        os.replace(NOTE + ".tmp", NOTE)
    if "--print" in sys.argv:
        sys.stdout.reconfigure(encoding="utf-8")
        print(text)
    return 1 if "main" in str(problems) else 0


if __name__ == "__main__":
    sys.exit(main())
