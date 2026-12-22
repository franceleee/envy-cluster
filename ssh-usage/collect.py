"""Collects how the SSH setup between the two laptops is used. app.pyw shows it.

  python collect.py            fetch new entries from both PCs
  python collect.py --print    the same, and say whether it was used today

Runs every hour on HP-ENVY as the scheduled task "SSH usage tracker". It reads two things on each PC:
  1. the SSH server's own Windows log: every login, whoever or whatever made it
  2. the lines ssh-use-log.exe wrote: what each connection was for
Everything ends up in ssh-usage.db next to the installed copy of this file. No commands are stored.
"""
import base64, glob, os, re, sqlite3, subprocess, sys
from datetime import datetime, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
DB = os.path.join(HERE, "ssh-usage.db")
SSH = r"C:\Windows\System32\OpenSSH\ssh.exe"
PCS = {"main": "HP-ENVY", "worker": "HP-ENVY-4700U"}
USES = {"main": r"E:\dev\ssh-usage\uses", "worker": r"E:\dev\worker\ssh-usage\uses"}
LEFT_OUT = "art catcher"  # Franz: does not count as use of the setup, so it is never shown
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


def open_db(path=DB):
    db = sqlite3.connect(path, timeout=30)
    db.executescript("""
      create table if not exists logins(server text, raw_time text, port int, time real, ended real, ok int, primary key(server, raw_time, port));
      create table if not exists uses(pc text, raw_time text, pid int, time real, tool text, started_by text, script text, project text, kind text, primary key(pc, raw_time, pid));
      create table if not exists meta(key text primary key, value text);
      create index if not exists logins_time on logins(server, time);
      create index if not exists uses_time on uses(pc, time);""")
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


def local_uses(db, folder=None):
    """Reads this PC's own purpose notes straight from disk, so the app sees a new use at once.
    Returns how many new ones there are, without automatic ones."""
    new, since = 0, meta(db, "uses_main", "2000-01-01")
    with db:
        for path in sorted(glob.glob(os.path.join(folder or USES["main"], "*.tsv"))):
            if os.path.basename(path)[:10] < since:
                continue
            with open(path, encoding="utf-8") as f:
                for line in f:
                    part = line.rstrip("\n").split("\t")
                    if len(part) == 7 and line.endswith("\n"):
                        added = db.execute("insert or ignore into uses values(?,?,?,?,?,?,?,?,?)", ("main", part[0], int(part[1]), when(part[0]), *part[2:])).rowcount
                        new += added and part[6] not in AUTOMATIC and part[6] != LEFT_OUT
    return new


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


def joined(db, since=0):
    """Every login since then, with the purpose noted for it on the PC it came from.
    Second result: uses noted after the worker was last read, whose login is still to be confirmed.
    Art Catcher logins are dropped."""
    out, waiting_for_log = [], []
    for server, client in (("worker", "main"), ("main", "worker")):
        uses = db.execute("select time, tool, started_by, script, project, kind from uses where pc=? and time>=? order by time", (client, since - 15)).fetchall()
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
            tool, by, script, project, kind = use[1:] if use else ("", "", "", "", UNKNOWN)
            if kind == LEFT_OUT:
                continue
            out.append(dict(time=t, server=server, ok=ok, secs=max(0, ended - t) if ended else None, kind=kind, by=by, project=project, sure=True))
        for u in waiting + uses[i:]:
            if u[0] > read - 5 and u[5] != LEFT_OUT:
                waiting_for_log.append(dict(time=u[0], server=server, ok=1, secs=None, kind=u[5], by=u[2], project=u[4], sure=False))
    return sorted(out, key=lambda r: r["time"]), sorted(waiting_for_log, key=lambda r: r["time"])


def group(row):
    return "failed" if not row["ok"] else "auto" if row["kind"] in AUTOMATIC else "unknown" if row["kind"] == UNKNOWN else "real"


def main():
    db = open_db()
    problems = [p for p in (fetch_all(db, pc) for pc in PCS) if p]
    if "--print" in sys.argv:
        midnight = datetime.now().replace(hour=0, minute=0, second=0, microsecond=0).timestamp()
        real = [r for r in joined(db, midnight)[0] if group(r) == "real"]
        print(f"Used today: yes, {len(real)} times for real work" if real else "Used today: not for real work so far")
        for p in problems:
            print("Problem:", p)
    return 0


if __name__ == "__main__":
    sys.exit(main())
