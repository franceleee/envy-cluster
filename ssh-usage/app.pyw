"""SSH Usage: a window that shows whether the SSH setup between the two laptops is being used, and what it is worth.

  pythonw app.pyw              the app
  python app.pyw --demo FILE   open another database, and never contact the laptops (for testing)

collect.py does the reading. The scheduled task keeps running it every hour when this window is closed.
"""
import collections, ctypes, math, os, queue, sys, threading, time, tkinter as tk, winreg
from datetime import datetime, timedelta
from tkinter import ttk

import collect

HERE = os.path.dirname(os.path.abspath(__file__))
TITLE = "SSH Usage"
DAYS = 14            # bars in the chart
KEEP_DAYS = 30       # how far back the numbers and the list go
READ_EVERY = 600     # seconds between visits to the worker while the window is open
MAX_ROWS = 2000

DARK = dict(page="#111111", card="#191919", line="#2e2e2e", ink="#efefef", soft="#9c9c9c", bar="#338ced", bar_hot="#6aabf1",
            pick="#24384f", good="#0aac23", bad="#fbb315", field="#242424")
LIGHT = dict(page="#f4f4f4", card="#ffffff", line="#e2e2e2", ink="#191919", soft="#666666", bar="#257de0", bar_hot="#1b64be",
             pick="#cce3fd", good="#006c10", bad="#a35a00", field="#ffffff")

KINDS = {"other": "Other command", "interactive": "Terminal session", "usage tracker": "Tracker check-in",
         "species tracker": "Species tracker", "pool link": "Envy Pool link", collect.UNKNOWN: "Not recorded"}
ALL_REAL, ALL_AUTO, ALL_UNKNOWN, ALL_FAILED = "All real work", "Automatic check-ins", "Purpose not recorded", "Refused or dropped"
ANY_DAY, ANY_PROJECT, NO_PROJECT = "All days", "All projects", "No project"
BY_TIME, BY_COUNT, BY_DATA, BY_TOKENS, BY_COST = "Time worked", "Connections", "Data moved", "Tokens for the jobs", "Cost of the jobs"
STOPPED = {-1, 129, 130, 137, 141, 143, -1073741510, 3221225786}  # someone pressed Ctrl+C, or the program that ran it cut it short


def kind_name(kind):
    return KINDS.get(kind, kind[:1].upper() + kind[1:])


def day_of(t):
    return datetime.fromtimestamp(t).strftime("%Y-%m-%d")


def length(secs):
    if secs is None:
        return "still open"
    return "under 1 s" if secs < 1 else f"{secs:.0f} s" if secs < 90 else f"{secs / 60:.0f} min" if secs < 5400 else f"{secs / 3600:.1f} h"


def short(n, units, step):
    """1234567 -> 1.2M"""
    i = 0
    while n >= step * 0.9995 and i < len(units) - 1:
        n /= step
        i += 1
    return (f"{n:.0f}" if i == 0 or n >= 100 else f"{n:.1f}") + units[i]


def size(n):
    return "–" if n is None else short(n, (" B", " KB", " MB", " GB"), 1024)


def tokens(n):
    return "–" if n is None else short(n, ("", "K", "M", "B"), 1000)


def dollars(n):
    return "–" if n is None else "under $0.01" if 0 < n < 0.01 else f"${n:,.2f}"


def result(r):
    code = r["code"]
    if r["group"] == "failed":
        return "no login"
    if code is None or r["kind"] == "interactive":
        return "–"
    if code in STOPPED:
        return "stopped"
    if code == 255:
        return "connection lost"
    if r["kind"] in collect.CHECKED:
        return "passed" if code == 0 else f"failed ({code})"
    return "ok" if code == 0 else f"error ({code})"


def ago(t):
    s = max(0, time.time() - t)
    if s < 60:
        return "just now"
    for size, name in ((86400, "day"), (3600, "hour"), (60, "minute")):
        if s >= size:
            n = int(s // size)
            return f"{n} {name}{'s' if n > 1 else ''} ago"


def times(n):
    return "once" if n == 1 else "twice" if n == 2 else f"{n} times"


def windows_is_dark():
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize") as k:
            return winreg.QueryValueEx(k, "AppsUseLightTheme")[0] == 0
    except OSError:
        return False


def tracking_on():
    try:
        with open(os.path.expanduser(r"~\.ssh\config"), encoding="utf-8-sig") as f:
            return "ssh-use-log.exe" in f.read() and os.path.exists(os.path.join(HERE, "ssh-use-log.exe"))
    except OSError:
        return False


class Reader(threading.Thread):
    """Does everything slow, so the window never freezes. Sends finished snapshots to the window."""

    def __init__(self, out, demo):
        super().__init__(daemon=True)
        self.out, self.demo, self.ask = out, demo, threading.Event()

    def run(self):
        db = collect.open_db(self.demo or collect.DB)
        next_read, seen = 0, None
        self.send(db)
        while True:
            try:
                if self.demo:
                    self.ask.wait(1)
                    if self.ask.is_set():
                        self.ask.clear()
                        self.send(db)
                    continue
                if self.ask.is_set() or time.time() >= next_read:
                    self.ask.clear()
                    self.out.put(("busy", True))
                    collect.update(db)
                    next_read = time.time() + READ_EVERY
                    self.send(db)
                    self.out.put(("busy", False))
                now = self.stamp()
                if now != seen:
                    seen = now
                    if collect.local_uses(db):
                        self.send(db)
                        # look at the worker's log soon, to confirm that the connection was made
                        next_read = min(next_read, time.time() + 20)
            except Exception as e:  # keep the app alive and say what happened
                self.out.put(("busy", False))
                self.out.put(("error", str(e)))
                next_read = max(next_read, time.time() + 60)
            self.ask.wait(2)

    @staticmethod
    def stamp():
        seen = []
        for folder in (collect.USES["main"], collect.USES["main"][:-4] + "results"):
            try:
                with os.scandir(folder) as d:
                    seen.append(max(((e.name, e.stat().st_size) for e in d), default=None))
            except OSError:
                seen.append(None)
        return seen

    def send(self, db):
        start = datetime.now().replace(hour=0, minute=0, second=0, microsecond=0) - timedelta(days=KEEP_DAYS)
        rows, unsure = collect.joined(db, start.timestamp())
        for r in rows + unsure:
            r["day"], r["group"] = day_of(r["time"]), collect.group(r)
        info = {k: collect.meta(db, k) for k in ("read_ts_worker", "problem_worker", "problem_main")}
        periods = {ANY_DAY: (start, datetime.now())}
        for i in range(KEEP_DAYS + 1):
            d = start + timedelta(days=i)
            periods[d.strftime("%Y-%m-%d")] = (d, d + timedelta(days=1))
        more = {}
        for name, (a, b) in periods.items():
            days = (a.strftime("%Y-%m-%d"), (b - timedelta(seconds=1)).strftime("%Y-%m-%d"))
            more[name] = dict(cpu=collect.processor(db, a.timestamp(), b.timestamp()), tokens=collect.token_totals(db, *days), phloem=collect.phloem_builds(*days))
        self.out.put(("data", rows, unsure, info, more))


class App:
    def __init__(self, root, demo=None):
        self.root, self.demo = root, demo
        self.c = DARK if windows_is_dark() else LIGHT
        self.s = root.winfo_fpixels("1i") / 96
        self.rows, self.unsure, self.info, self.more, self.error = [], [], {}, {}, ""
        self.bars, self.hot = [], None
        self.style()
        self.build()
        self.inbox = queue.Queue()
        self.reader = Reader(self.inbox, demo)
        self.reader.start()
        self.root.after(100, self.listen)
        self.root.after(30000, self.tick)

    def px(self, n):
        return round(n * self.s)

    # ------------------------------------------------------------ looks

    def style(self):
        c, st = self.c, ttk.Style()
        st.theme_use("clam")
        self.root.configure(bg=c["page"])
        font = ("Segoe UI", 10)
        st.configure(".", background=c["page"], foreground=c["ink"], font=font)
        st.configure("Treeview", background=c["card"], fieldbackground=c["card"], foreground=c["ink"], borderwidth=0, relief="flat", rowheight=self.px(28), font=font)
        st.map("Treeview", background=[("selected", c["pick"])], foreground=[("selected", c["ink"])])
        st.configure("Treeview.Heading", background=c["card"], foreground=c["soft"], relief="flat", borderwidth=0, font=("Segoe UI", 9), padding=(self.px(4), self.px(6)))
        st.map("Treeview.Heading", background=[("active", c["card"])])
        st.layout("Treeview", [("Treeview.treearea", {"sticky": "nswe"})])
        st.configure("TCombobox", fieldbackground=c["field"], background=c["field"], foreground=c["ink"], arrowcolor=c["soft"], bordercolor=c["line"],
                     lightcolor=c["field"], darkcolor=c["field"], selectbackground=c["field"], selectforeground=c["ink"], padding=self.px(4))
        st.map("TCombobox", fieldbackground=[("readonly", c["field"])], foreground=[("readonly", c["ink"])], bordercolor=[("focus", c["bar"])],
               selectbackground=[("readonly", c["field"])], selectforeground=[("readonly", c["ink"])], background=[("active", c["line"])])
        for key, value in (("background", c["field"]), ("foreground", c["ink"]), ("selectBackground", c["pick"]), ("selectForeground", c["ink"]), ("font", "{Segoe UI} 10")):
            self.root.option_add("*TCombobox*Listbox." + key, value)
        st.configure("TButton", background=c["field"], foreground=c["ink"], bordercolor=c["line"], lightcolor=c["field"], darkcolor=c["field"], focuscolor=c["bar"], padding=(self.px(14), self.px(5)))
        st.map("TButton", background=[("active", c["line"])], foreground=[("disabled", c["soft"])])
        st.configure("Vertical.TScrollbar", background=c["line"], troughcolor=c["card"], bordercolor=c["card"], lightcolor=c["line"], darkcolor=c["line"], arrowcolor=c["soft"], gripcount=0)
        st.map("Vertical.TScrollbar", background=[("disabled", c["card"]), ("active", c["soft"])], arrowcolor=[("disabled", c["card"])])

    def label(self, parent, size=10, weight="normal", ink="ink", bg="page", **kw):
        return tk.Label(parent, bg=self.c[bg], fg=self.c[ink], font=("Segoe UI Semibold" if weight == "bold" else "Segoe UI", size), anchor="w", justify="left", **kw)

    def build(self):
        c, px, pad = self.c, self.px, self.px(20)
        top = tk.Frame(self.root, bg=c["page"])
        top.pack(fill="x", padx=pad, pady=(px(16), 0))
        self.refresh = ttk.Button(top, text="Refresh", command=self.ask_refresh)
        self.refresh.pack(side="right", anchor="n", pady=(px(6), 0))
        words = tk.Frame(top, bg=c["page"])
        words.pack(side="left", fill="x", expand=True)
        self.headline = self.label(words, 24, "bold", text="Reading…")
        self.headline.pack(fill="x")
        self.detail = self.label(words, 11, ink="soft", text=" ")
        self.detail.pack(fill="x")

        state = tk.Frame(self.root, bg=c["page"])
        state.pack(fill="x", padx=pad, pady=(px(8), 0))
        self.worker_state = self.label(state, 10, text=" ")
        self.worker_state.pack(side="left")
        self.track_state = self.label(state, 10, text=" ")
        self.track_state.pack(side="left", padx=(px(22), 0))
        self.period = self.label(state, 10, ink="soft", text=" ")
        self.period.pack(side="right")

        grid = tk.Frame(self.root, bg=c["page"])
        grid.pack(fill="x", padx=pad, pady=(px(12), 0))
        self.tiles = {}
        for i, (key, name) in enumerate((("work", "Work done on the worker"), ("checks", "Builds, tests and renders"), ("data", "Data moved"),
                                         ("jobs", "Tokens for these jobs"), ("tokens", "All AI tokens, Token Monitor"), ("cpu", "Processor in use"))):
            tile = tk.Frame(grid, bg=c["card"], highlightthickness=1, highlightbackground=c["line"])
            tile.grid(row=i // 3, column=i % 3, sticky="nsew", padx=(0 if i % 3 == 0 else px(10), 0), pady=(0 if i < 3 else px(10), 0))
            grid.columnconfigure(i % 3, weight=1, uniform="tile")
            self.label(tile, 9, ink="soft", bg="card", text=name).pack(fill="x", padx=px(12), pady=(px(6), 0))
            big = self.label(tile, 15, "bold", bg="card", text="–")
            big.pack(fill="x", padx=px(12))
            small = self.label(tile, 9, ink="soft", bg="card", text=" ")
            small.pack(fill="x", padx=px(12), pady=(0, px(7)))
            self.tiles[key] = (big, small)

        card = tk.Frame(self.root, bg=c["card"], highlightthickness=1, highlightbackground=c["line"])
        card.pack(fill="x", padx=pad, pady=(px(10), 0))
        head = tk.Frame(card, bg=c["card"])
        head.pack(fill="x", padx=px(14), pady=(px(8), 0))
        self.measure = tk.StringVar(value=BY_TIME)
        pick = ttk.Combobox(head, textvariable=self.measure, state="readonly", width=19, values=(BY_TIME, BY_COUNT, BY_DATA, BY_TOKENS, BY_COST))
        pick.pack(side="right")
        pick.bind("<<ComboboxSelected>>", lambda e: (e.widget.selection_clear(), self.draw()))
        self.label(head, 10, "bold", bg="card", text="Per day").pack(side="left")
        self.label(head, 9, ink="soft", bg="card", text=f"Real work, last {DAYS} days. Click a day to see only that day.").pack(side="left", padx=(px(10), 0))
        self.chart = tk.Canvas(card, height=px(135), bg=c["card"], highlightthickness=0)
        self.chart.pack(fill="x", padx=px(14), pady=(px(2), px(6)))
        self.chart.bind("<Configure>", lambda e: self.draw())
        self.chart.bind("<Motion>", self.hover)
        self.chart.bind("<Leave>", lambda e: self.hover(None))
        self.chart.bind("<Button-1>", self.click)

        bar = tk.Frame(self.root, bg=c["page"])
        bar.pack(fill="x", padx=pad, pady=(px(10), px(6)))
        self.day, self.kind, self.project = (tk.StringVar(value=v) for v in (ANY_DAY, ALL_REAL, ANY_PROJECT))
        self.boxes = {}
        for name, var, width in (("Day", self.day, 13), ("Type", self.kind, 21), ("Project", self.project, 21)):
            self.label(bar, 9, ink="soft", text=name).pack(side="left", padx=(0, px(6)))
            box = self.boxes[name] = ttk.Combobox(bar, textvariable=var, state="readonly", width=width)
            box.pack(side="left", padx=(0, px(14)))
            box.bind("<<ComboboxSelected>>", lambda e: (e.widget.selection_clear(), self.show()))
        self.clear = ttk.Button(bar, text="Clear", command=self.clear_filters)
        self.count = self.label(bar, 9, ink="soft", text="")
        self.count.pack(side="right")

        low = tk.Frame(self.root, bg=c["card"], highlightthickness=1, highlightbackground=c["line"])
        low.pack(fill="both", expand=True, padx=pad, pady=(0, pad))
        cols = (("time", "Time", 122), ("kind", "What", 118), ("project", "Project", 145), ("by", "Started by", 95), ("server", "Ran on", 118), ("secs", "Took", 78),
                ("result", "Result", 100), ("data", "Data", 72), ("tin", "Tokens in", 72), ("tout", "Tokens out", 76), ("cost", "Cost", 80))
        self.list = ttk.Treeview(low, columns=[x[0] for x in cols], show="headings", selectmode="browse")
        for key, name, width in cols:
            self.list.heading(key, text=name, anchor="w")
            self.list.column(key, width=px(width), minwidth=px(50), anchor="w")
        scroll = ttk.Scrollbar(low, command=self.list.yview)
        self.list.configure(yscrollcommand=scroll.set)
        scroll.pack(side="right", fill="y")
        self.list.pack(side="left", fill="both", expand=True, padx=(px(8), 0), pady=(px(2), px(4)))
        self.list.tag_configure("unsure", foreground=c["soft"])
        self.empty = self.label(low, 10, ink="soft", bg="card")

        self.root.bind("<F5>", lambda e: self.ask_refresh())

    # ------------------------------------------------------------ data in

    def listen(self):
        try:
            while True:
                kind, *rest = self.inbox.get_nowait()
                if kind == "data":
                    self.rows, self.unsure, self.info, self.more = rest
                    self.error = ""
                    self.show()
                elif kind == "busy":
                    self.refresh.configure(text="Reading…" if rest[0] else "Refresh", state="disabled" if rest[0] else "normal")
                elif kind == "error":
                    self.error = rest[0]
                    self.show_state()
        except queue.Empty:
            pass
        self.root.after(200, self.listen)

    def tick(self):
        """Keeps 'minutes ago' and the change of day right while nothing happens."""
        self.show_top(); self.show_state(); self.fill_tiles(); self.draw()
        self.root.after(30000, self.tick)

    def ask_refresh(self):
        if str(self.refresh["state"]) != "disabled":
            self.reader.ask.set()

    # ------------------------------------------------------------ data out

    def show(self):
        self.show_top(); self.show_state(); self.fill_boxes(); self.fill_tiles(); self.fill_list(); self.draw()

    def fill_tiles(self):
        def put(key, big, small):
            for widget, text in zip(self.tiles[key], (big, small)):
                widget.configure(text=text)
        day = self.day.get()
        self.period.configure(text="Numbers for " + (f"the last {KEEP_DAYS} days" if day == ANY_DAY else "today" if day == day_of(time.time()) else datetime.strptime(day, "%Y-%m-%d").strftime("%A, %b ") + str(int(day[8:]))))
        rows = [r for r in self.rows if self.wanted(r)]
        more = self.more.get(self.day.get()) or dict(cpu={}, tokens={}, phloem=None)
        added = lambda key: sum(r[key] or 0 for r in rows)
        there = [r for r in rows if r["server"] == "worker"]
        work = collect.together(r for r in there if r["kind"] in collect.WORK)
        moving = collect.together(r for r in there if r["kind"] in collect.MOVING)
        text = [f"plus {length(moving)} copying files"] if moving else []
        if more["phloem"]:
            text.append(f"{more['phloem'][0] / more['phloem'][1]:.0%} of Phloem build time")
        put("work", length(work) if work else "none", "  ·  ".join(text) or "builds, tests, renders and commands")

        done = [r["code"] for r in rows if r["kind"] in collect.CHECKED and r["code"] is not None and r["code"] not in STOPPED]
        good = done.count(0)
        put("checks", f"{good} passed, {len(done) - good} failed" if done else "none", f"{good / len(done):.0%} passed" if done else "none measured in this period")

        put("data", size(added("sent") + added("received")) if any(r["sent"] is not None for r in rows) else "none", f"{size(added('sent'))} sent  ·  {size(added('received'))} received")

        jobs = [r for r in rows if r["tok_out"] is not None]
        put("jobs", f"{tokens(added('tok_in'))} in  ·  {tokens(added('tok_out'))} out" if jobs else "none",
            f"{dollars(added('cost'))} at API prices  ·  {len(jobs)} of {len(rows)} connections" if jobs else "counted for jobs that Claude starts")

        t = more["tokens"]
        put("tokens", f"{tokens(sum(x[0] for x in t.values()))} in  ·  {tokens(sum(x[1] for x in t.values()))} out" if t else "none",
            "  ·  ".join(f"{'Worker' if pc == 'worker' else 'HP-ENVY'} {dollars(t[pc][3])}" for pc in ("main", "worker") if pc in t) + " at API prices" if t else "nothing from Token Monitor")

        c = more["cpu"]
        share = lambda pc: f"{c[pc]:.0%}" if pc in c else "–"
        put("cpu", f"Worker {share('worker')}  ·  HP-ENVY {share('main')}" if c else "–", "average of the whole laptop, all programs" if c else "needs two readings, so give it some minutes")

    def show_top(self):
        real = [r for r in self.rows if r["group"] == "real"]
        today = [r for r in real if r["day"] == day_of(time.time())]
        self.headline.configure(text="Used today: yes" if today else "Used today: no")
        if not real:
            self.detail.configure(text="No real work recorded yet.")
            return
        r = real[-1]
        work = collect.together(r for r in today if r["kind"] in collect.WORK and r["server"] == "worker")
        text = f"{times(len(today)).capitalize()} for real work" + (f", {length(work)} on the worker. " if work >= 1 else ". ") if today else ""
        text += f"Last use: {kind_name(r['kind']).lower()}" + (f" for {r['project']}" if r["project"] else "") + f", {ago(r['time'])}."
        self.detail.configure(text=text)

    def show_state(self):
        read, problem = float(self.info.get("read_ts_worker") or 0), self.info.get("problem_worker")
        clock = lambda t: datetime.fromtimestamp(t).strftime("%H:%M" if day_of(t) == day_of(time.time()) else "%b %d, %H:%M")
        def state(widget, good, text):
            widget.configure(text=("✓  " if good else "⚠  ") + text, fg=self.c["good" if good else "bad"])
        if self.error:
            state(self.worker_state, False, "Could not read: " + self.error[:90])
        elif problem:
            state(self.worker_state, False, f"Worker did not answer. Last read {clock(read) if read else 'never'}")
        elif read:
            state(self.worker_state, True, f"Worker answered at {clock(read)}")
        on = bool(self.demo) or tracking_on()
        state(self.track_state, on, "Tracking is on" if on else "Tracking is off. Run install.ps1")

    def fill_boxes(self):
        days = sorted({r["day"] for r in self.rows + self.unsure}, reverse=True)
        kinds = sorted({kind_name(r["kind"]) for r in self.rows if r["group"] == "real"})
        rest = [name for name, g in ((ALL_AUTO, "auto"), (ALL_UNKNOWN, "unknown"), (ALL_FAILED, "failed")) if any(r["group"] == g for r in self.rows)]
        projects = sorted({r["project"] or NO_PROJECT for r in self.rows + self.unsure if r["group"] == "real"}, key=str.lower)
        for name, var, values in (("Day", self.day, [ANY_DAY] + days), ("Type", self.kind, [ALL_REAL] + kinds + rest), ("Project", self.project, [ANY_PROJECT] + projects)):
            if var.get() not in values:
                values.append(var.get())
            self.boxes[name].configure(values=values)

    def wanted(self, r, any_day=False):
        day, kind, project = self.day.get(), self.kind.get(), self.project.get()
        group = {ALL_REAL: "real", ALL_AUTO: "auto", ALL_UNKNOWN: "unknown", ALL_FAILED: "failed"}.get(kind)
        return ((any_day or day == ANY_DAY or r["day"] == day) and (project == ANY_PROJECT or (r["project"] or NO_PROJECT) == project)
                and (r["group"] == group if group else r["group"] == "real" and kind_name(r["kind"]) == kind))

    def fill_list(self):
        rows = sorted((r for r in self.rows + self.unsure if self.wanted(r)), key=lambda r: -r["time"])
        at = self.list.yview()[0]
        self.list.delete(*self.list.get_children())
        today = day_of(time.time())
        for r in rows[:MAX_ROWS]:
            t = datetime.fromtimestamp(r["time"])
            what = "Dropped before login" if r["group"] == "failed" else kind_name(r["kind"])
            self.list.insert("", "end", tags=() if r["sure"] else ("unsure",), values=(
                t.strftime("Today %H:%M:%S" if r["day"] == today else "%b %d, %H:%M:%S"), what, r["project"] or "–",
                r["by"] or "–", collect.PCS[r["server"]], length(r["secs"]) if r["sure"] else "checking…", result(r),
                size(r["sent"] + r["received"]) if r["sent"] is not None else "–", tokens(r["tok_in"]), tokens(r["tok_out"]), dollars(r["cost"])))
        self.list.yview_moveto(at)
        filtered = (self.day.get(), self.kind.get(), self.project.get()) != (ANY_DAY, ALL_REAL, ANY_PROJECT)
        self.clear.pack(side="left") if filtered else self.clear.pack_forget()
        self.count.configure(text=f"{len(rows):,} connection{'' if len(rows) == 1 else 's'}" + (f", newest {MAX_ROWS:,} shown" if len(rows) > MAX_ROWS else ""))
        if rows:
            self.empty.place_forget()
        else:
            self.empty.configure(text="Nothing matches these filters." if filtered else "Nothing yet. The next build, test, sync or file copy between the laptops shows up here.")
            self.empty.place(relx=0.5, rely=0.5, anchor="center")

    def clear_filters(self):
        self.day.set(ANY_DAY); self.kind.set(ALL_REAL); self.project.set(ANY_PROJECT)
        self.show()

    # ------------------------------------------------------------ chart

    def draw(self):
        c, px, cv = self.c, self.px, self.chart
        cv.delete("all")
        w, h = cv.winfo_width(), cv.winfo_height()
        if w < 50:
            return
        per_day = collections.defaultdict(list)
        for r in self.rows:
            if self.wanted(r, any_day=True):
                per_day[r["day"]].append(r)
        now = datetime.now()
        days = [now - timedelta(days=DAYS - 1 - i) for i in range(DAYS)]
        values = {d.strftime("%Y-%m-%d"): self.value(per_day[d.strftime("%Y-%m-%d")]) for d in days}
        most = max(values.values())
        unit, name, form = self.unit(most)
        most /= unit
        lowest = 1 if self.measure.get() == BY_COUNT else 0.01
        step = next(s for e in range(-2, 9) for s in (10.0 ** e, 2 * 10.0 ** e, 5 * 10.0 ** e) if s >= lowest and most / s <= 3) if most else 1
        lines = max(1, math.ceil(round(most / step, 6)))
        ceiling = step * lines
        left, base, high = px(48), h - px(20), px(18)
        y = lambda v: base - (base - high) * v / ceiling
        for k in range(lines + 1):
            v = k * step
            cv.create_line(left, y(v), w, y(v), fill=c["line"])
            cv.create_text(left - px(8), y(v), text=name.format(f"{v:,.10g}"), anchor="e", fill=c["soft"], font=("Segoe UI", 8))
        slot = (w - left) / DAYS
        thick = min(slot - px(8), px(34))
        self.bars = []
        for i, d in enumerate(days):
            key, x = d.strftime("%Y-%m-%d"), left + slot * (i + 0.5)
            n, last = values[key] / unit, i == DAYS - 1
            picked = self.day.get() == key
            if picked:
                cv.create_rectangle(x - slot / 2 + 1, high - px(14), x + slot / 2 - 1, h, fill=c["pick"], outline="")
            if n:
                x0, x1, y0 = round(x - thick / 2), round(x + thick / 2), min(round(y(n)), base - 2)
                r = min(px(4), (base - y0) // 2)
                color = c["bar_hot"] if self.hot == i else c["bar"]
                for ox in (x0, x1 - 2 * r):
                    cv.create_oval(ox, y0, ox + 2 * r, y0 + 2 * r, fill=color, outline="")
                cv.create_rectangle(x0 + r, y0, x1 - r, base, fill=color, outline="")
                cv.create_rectangle(x0, y0 + r, x1, base, fill=color, outline="")
                if last or n == most or self.hot == i:
                    cv.create_text(x, y0 - px(8), text=form(values[key]), fill=c["ink"], font=("Segoe UI Semibold", 9))
            cv.create_text(x, base + px(12), text="Today" if last else d.strftime("%b %d").replace(" 0", " "), fill=c["ink"] if last or picked else c["soft"], font=("Segoe UI Semibold" if last else "Segoe UI", 8))
            self.bars.append((x - slot / 2, x + slot / 2, key, per_day[key]))
        if self.hot is not None:
            self.tip()

    def value(self, rows):
        """What one bar stands for."""
        by = self.measure.get()
        if by == BY_TIME:
            return collect.together(r for r in rows if r["kind"] in collect.WORK and r["server"] == "worker")
        if by == BY_COUNT:
            return len(rows)
        keys = {BY_DATA: ("sent", "received"), BY_TOKENS: ("tok_in", "tok_out"), BY_COST: ("cost",)}[by]
        return sum(r[k] or 0 for r in rows for k in keys)

    def unit(self, most):
        """Size of the axis unit, how to write it on the axis, and how to write a value above a bar."""
        by = self.measure.get()
        if by == BY_TIME:
            return (1, "{} s", length) if most < 120 else (60, "{} min", length) if most < 7200 else (3600, "{} h", length)
        if by == BY_DATA:
            return next(((n, "{} " + u, size) for n, u in ((1024 ** 3, "GB"), (1024 ** 2, "MB"), (1024, "KB")) if most >= n), (1, "{} B", size))
        if by == BY_TOKENS:
            return next(((n, "{}" + u, tokens) for n, u in ((1e6, "M"), (1e3, "K")) if most >= n), (1, "{}", tokens))
        return (1, "${}", dollars) if by == BY_COST else (1, "{}", "{:,}".format)

    def tip(self):
        c, px, cv = self.c, self.px, self.chart
        x0, x1, key, mine = self.bars[self.hot]
        n = len(mine)
        lines = [datetime.strptime(key, "%Y-%m-%d").strftime("%A, %B ") + str(int(key[8:])), f"{n:,} connection{'' if n == 1 else 's'}" if n else "Nothing"]
        if n:
            work = collect.together(r for r in mine if r["kind"] in collect.WORK and r["server"] == "worker")
            lines.append(f"{length(work) if work else 'no time'} of work, {size(sum((r['sent'] or 0) + (r['received'] or 0) for r in mine))} moved")
            lines += [f"{kind_name(k)}: {v:,}" for k, v in collections.Counter(r["kind"] for r in mine).most_common(3)]
        text = cv.create_text(0, 0, text="\n".join(lines), anchor="nw", fill=c["ink"], font=("Segoe UI", 9))
        a, b, wide, tall = cv.bbox(text)
        wide, tall = wide - a, tall - b
        x = x1 + px(10) if x1 + wide + px(30) < cv.winfo_width() else x0 - wide - px(22)
        cv.coords(text, x + px(8), px(8))
        cv.tag_lower(cv.create_rectangle(x, px(2), x + wide + px(16), tall + px(14), fill=c["field"], outline=c["line"]), text)

    def at(self, e):
        return next((i for i, b in enumerate(self.bars) if b[0] <= e.x < b[1]), None) if e else None

    def hover(self, e):
        hot = self.at(e)
        if hot != self.hot:
            self.hot = hot
            self.chart.configure(cursor="hand2" if hot is not None else "")
            self.draw()

    def click(self, e):
        i = self.at(e)
        if i is not None:
            key = self.bars[i][2]
            self.day.set(ANY_DAY if self.day.get() == key else key)
            self.show()


def main():
    demo = sys.argv[sys.argv.index("--demo") + 1] if "--demo" in sys.argv else None
    u32, k32 = ctypes.windll.user32, ctypes.WinDLL("kernel32", use_last_error=True)
    if not demo:
        main.lock = k32.CreateMutexW(None, False, "ssh-usage-app")
        if ctypes.get_last_error() == 183:  # already open: bring that window forward
            u32.FindWindowW.restype = ctypes.c_void_p
            window = ctypes.c_void_p(u32.FindWindowW(None, TITLE))
            u32.ShowWindow(window, 9)
            u32.SetForegroundWindow(window)
            return
    ctypes.windll.shcore.SetProcessDpiAwareness(1)
    ctypes.windll.shell32.SetCurrentProcessExplicitAppUserModelID("franz.ssh-usage")
    root = tk.Tk()
    root.withdraw()
    root.title(TITLE + (" (test data)" if demo else ""))
    icon = os.path.join(HERE, "ssh-usage.ico")
    if os.path.exists(icon):
        root.iconbitmap(default=icon)
    app = App(root, demo)
    w, h = min(app.px(1130), root.winfo_screenwidth() - app.px(40)), min(app.px(800), root.winfo_screenheight() - app.px(80))
    root.geometry(f"{w}x{h}+{(root.winfo_screenwidth() - w) // 2}+{max(0, (root.winfo_screenheight() - h) // 2 - app.px(24))}")
    root.minsize(app.px(900), app.px(640))
    root.update_idletasks()
    if app.c is DARK:
        frame = ctypes.c_void_p(u32.GetParent(root.winfo_id()))
        ctypes.windll.dwmapi.DwmSetWindowAttribute(frame, 20, ctypes.byref(ctypes.c_int(1)), 4)
    root.deiconify()
    root.mainloop()


if __name__ == "__main__":
    main()
