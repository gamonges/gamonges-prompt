#!/usr/bin/python3
"""重い処理（型検査・型情報を使う lint・vitest・build）の見張り。見て、記録して、知らせるだけ。

  heavy-watch.py run [--root PID]    見張り本体（launchd が呼ぶ。--root はテスト用で、その子孫だけを見る）
  heavy-watch.py status              動いているか・最後の巡からの秒数・今の線（動いていない・固まっているなら終了 1）
  heavy-watch.py summary [--days N]  記録の集計（既定 7 日）
  heavy-watch.py off | on            休ませる・戻す
  heavy-watch.py plist               launchd の plist を標準出力に出す（setup.sh が使う）

残すのは 3 つ: 重い処理が 2 本以上重なった間、1 つで 4GB を超えたプロセス、Mac のメモリが危なくなった瞬間
（このときだけ通知も出す）。記録は ~/Library/Logs/heavy-watch.log（1 行 1 件の JSON）。

守ること:
  - ほかのプロセスに信号を送らない。生きているかどうかも、読み取り専用の呼び出しで確かめる。標準ライブラリの
    「時間切れ」の引数も使わない（時間切れで子を止めるため）。通知の子は起こしたままにして、次の巡で終わりを見る
  - 引数・環境変数の値をそのまま書かない。書くのは道具・実行ファイル・スクリプトの名前、
    作業場所、セッションの ID だけ

終了コード: 0 成功 / 1 status で動いていないか固まっている / 2 引数不正 / 3 別の見張りが動いている / 5 想定外
"""
import argparse
import collections
import ctypes
import fcntl
import glob
import hashlib
import json
import os
import plistlib
import re
import signal
import struct
import subprocess
import sys
import threading
import time
from datetime import datetime

LABEL = "local.gamonges-prompt.heavy-watch"
HOME = os.path.expanduser("~")
ENV = os.environ.get
STATE_DIR = ENV("HEAVY_WATCH_STATE_DIR", HOME + "/.local/state/heavy-watch")
LOG = ENV("HEAVY_WATCH_LOG", HOME + "/Library/Logs/heavy-watch.log")
LOG_MAX = int(ENV("HEAVY_WATCH_LOG_MAX", 5 << 20))
OSASCRIPT = ENV("HEAVY_WATCH_OSASCRIPT", "/usr/bin/osascript")
INTERVAL = float(ENV("HEAVY_WATCH_INTERVAL", 2))
BIG_MB = int(ENV("HEAVY_WATCH_BIG_MB", 4096))
IDLE_SEC = float(ENV("HEAVY_WATCH_IDLE_SEC", 30))
LEVEL_FILE = ENV("HEAVY_WATCH_LEVEL_FILE")
# hook-pr-local-checks.sh と同じ解決（空文字は無いのと同じ）。launchd の下ではシェルの環境を継がないので、
# 常駐は既定の ~/.config を読む。hook だけが別の置き場所を使うと、常駐が記録する上限は既定の設定の値になる
CHECKS_DIR = (ENV("HEAVY_WATCH_CHECKS_DIR") or ENV("PR_LOCAL_CHECKS_CONFIG_DIR")
              or (ENV("XDG_CONFIG_HOME") or HOME + "/.config") + "/gamonges-prompt/pr-local-checks")
IDLE_CPU = 0.3  # IDLE_SEC の間に、木全体の CPU 時間がこの秒数も進まなければ「休み」
LOW, BACK = 20, 25  # 使える割合（%）。LOW 以下で危ない、BACK 以上で戻った
NOTIFY_EVERY = 600
STUCK_SEC = 60  # 最後の巡がこれより古ければ、固まっているとみなす
SAME_LOW_SEC = 300  # 見張りが起き直した直後の「危ない」を、前の続きとみなす秒数
DISABLED, BEAT, NOTIFIED, LOCK = (os.path.join(STATE_DIR, n) for n in ("disabled", "beat", "notified", "run.lock"))

# ---- プロセスを読む（libproc と sysctl。どれも読み取りだけ） ----

lib = ctypes.CDLL("/usr/lib/libSystem.dylib", use_errno=True)


class BSDInfo(ctypes.Structure):  # struct proc_bsdinfo（sys/proc_info.h）
    _fields_ = [(n, ctypes.c_uint32) for n in
                ("flags", "status", "xstatus", "pid", "ppid", "uid", "gid", "ruid", "rgid", "svuid", "svgid", "rfu")] + [
        ("comm", ctypes.c_char * 16), ("name", ctypes.c_char * 32),
        ("nfiles", ctypes.c_uint32), ("pgid", ctypes.c_uint32), ("pjobc", ctypes.c_uint32),
        ("tdev", ctypes.c_uint32), ("tpgid", ctypes.c_uint32), ("nice", ctypes.c_int32),
        ("start_sec", ctypes.c_uint64), ("start_usec", ctypes.c_uint64)]


class Unique(ctypes.Structure):  # struct proc_uniqidentifierinfo
    _fields_ = [("uuid", ctypes.c_uint8 * 16), ("uniqueid", ctypes.c_uint64), ("puniqueid", ctypes.c_uint64),
                ("idversion", ctypes.c_int32), ("orig", ctypes.c_int32), ("r2", ctypes.c_uint64), ("r3", ctypes.c_uint64)]


class Rusage2(ctypes.Structure):  # struct rusage_info_v2（sys/resource.h）
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [(n, ctypes.c_uint64) for n in (
        "user_time", "system_time", "pkg_idle_wkups", "interrupt_wkups", "pageins", "wired_size",
        "resident_size", "phys_footprint", "proc_start_abstime", "proc_exit_abstime",
        "child_user_time", "child_system_time", "child_pkg_idle_wkups", "child_interrupt_wkups",
        "child_pageins", "child_elapsed_abstime", "diskio_bytesread", "diskio_byteswritten")]


class Timebase(ctypes.Structure):
    _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]


_tb = Timebase()
lib.mach_timebase_info(ctypes.byref(_tb))
TICK = _tb.numer / _tb.denom / 1e9  # CPU 時間は mach の刻みで返る
ZOMBIE = 5
ARGS_MAX = 1 << 20
_args = ctypes.create_string_buffer(ARGS_MAX)


def pids():
    room = lib.proc_listallpids(None, 0) + 200
    buf = (ctypes.c_int * room)()
    return [p for p in buf[:max(0, lib.proc_listallpids(buf, ctypes.sizeof(buf)))] if p > 0]


def pidinfo(pid, flavor, struct_type):
    out = struct_type()
    n = lib.proc_pidinfo(pid, flavor, ctypes.c_uint64(0), ctypes.byref(out), ctypes.sizeof(out))
    return out if n == ctypes.sizeof(out) else None


def bsd(pid):
    b = pidinfo(pid, 3, BSDInfo)
    return b if b and b.status != ZOMBIE else None


def args_env(pid, keys=()):
    """(引数, keys の環境変数だけ)。読めなければ (None, {})"""
    size = ctypes.c_size_t(ARGS_MAX)
    if lib.sysctl((ctypes.c_int * 3)(1, 49, pid), 3, _args, ctypes.byref(size), None, 0) != 0 or size.value < 4:
        return None, {}
    raw = ctypes.string_at(_args, size.value)
    argc = struct.unpack("i", raw[:4])[0]
    i = raw.find(b"\0", 4)
    while 0 <= i < len(raw) and raw[i] == 0:
        i += 1
    parts = raw[i:].split(b"\0")
    env = {}
    for word in parts[argc:] if keys else ():
        k, eq, v = word.decode("utf-8", "replace").partition("=")
        if eq and k in keys:
            env.setdefault(k, v)
    return [a.decode("utf-8", "replace") for a in parts[:argc]], env


def cwd_of(pid):
    buf = (ctypes.c_char * 2352)()  # struct proc_vnodepathinfo。152 バイト目から 1024 バイトが作業場所
    if lib.proc_pidinfo(pid, 9, ctypes.c_uint64(0), buf, 2352) != 2352:
        return None
    return buf.raw[152:152 + 1024].split(b"\0")[0].decode("utf-8", "replace") or None


def sysctl_int(name):
    v, size = ctypes.c_int(0), ctypes.c_size_t(4)
    return v.value if lib.sysctlbyname(name.encode(), ctypes.byref(v), ctypes.byref(size), None, 0) == 0 else None


def read_level():
    """(使える割合 %, OS の段階 1/2/4)。読めないものは None"""
    if LEVEL_FILE:
        with open(LEVEL_FILE) as f:
            level, pressure = f.read().split()[:2]
        return int(level), int(pressure)
    return sysctl_int("kern.memorystatus_level"), sysctl_int("kern.memorystatus_vm_pressure_level")


# ---- 引数から見分ける。途中の文字列では決めず、実行ファイルかスクリプトの位置の語だけを見る ----

NODE_VALUE = {"-r", "--require", "--import", "--loader", "--experimental-loader", "-C", "--conditions", "--env-file"}
PACKAGE_MANAGERS = {
    "pnpm": {"-C", "--dir", "--filter", "-F", "--filter-prod"},
    "npm": {"-C", "--prefix", "-w", "--workspace"},
    "yarn": {"--cwd"},
    "bun": {"--cwd", "--filter", "-F"},
}
TYPECHECK = {"tsrs", "tsc", "tsgo"}
TYPED_LINT = {"tsrs-lint", "tsgolint"}
MAYBE_LINT = {"oxlint", "eslint"}
BUNDLERS = {"tsup", "tsdown", "rollup", "rolldown", "webpack", "esbuild"}
BUILD_SUBCOMMAND = {"vite", "next"}
SCRIPT_EXT = re.compile(r"\.([cm]?[jt]sx?|py|sh|bash|zsh)$")
IS_BUILD = re.compile(r"build(?![a-z])")


def base(word):
    return os.path.basename(word)


def words(av):
    """引数を (道具の名前, 残りの引数) に直す。`node …/vitest.mjs run` は ("vitest", ["run"])"""
    if not av or not av[0]:
        return "", []
    name, i = base(av[0]), 0
    if " " in name:  # 自分の表示名を書き換えるもの（`npm run build` が 1 語になる）
        av = name.split() + av[1:]
        if not av:  # 表示名が空白だけ
            return "", []
        name = av[0]
    if name in ("node", "bun"):
        i = 1
        while i < len(av) and av[i].startswith("-"):
            if re.match(r"-[pe]+$|--(eval|print)", av[i]):
                return name, []
            i += 2 if av[i] in NODE_VALUE else 1
        if i >= len(av):
            return name, []
        if name == "bun" and "/" not in av[i] and not SCRIPT_EXT.search(av[i]):
            return name, av[1:]  # bun run build・bun build
        name = re.sub(r"(-cli)?\.[cm]?js$", "", base(av[i]))
        package = re.match(r".*/node_modules/(?:@[^/]+/)?([^/]+)/", av[i])
        if package and package.group(1) in BUNDLERS | {"vitest"}:
            name = package.group(1)  # tsup/dist/cli-default.js のように、ファイル名が道具の名前でないもの
    return name, av[i + 1:]


def kind(av):
    """typecheck・lint・test・build・"lint?"（子孫に型検査がいるときだけ lint）・None"""
    tool, rest = words(av)
    if tool in PACKAGE_MANAGERS:
        pos, i = [], 0
        while i < len(rest):
            if rest[i] in PACKAGE_MANAGERS[tool]:
                i += 1
            elif not rest[i].startswith("-"):
                pos.append(rest[i])
            i += 1
        if tool == "yarn" and pos[:1] == ["workspace"]:
            pos = pos[2:]
        if pos[:1] in (["run"], ["run-script"]):
            pos = pos[1:]
        return "build" if pos and IS_BUILD.match(pos[0]) and "watch" not in pos[0] else None
    if any(x in ("--watch", "-w", "--lsp", "--stdio") or (x.startswith("--watch=") and x != "--watch=false") for x in rest):
        return None
    pos = [x for x in rest if not x.startswith("-")]
    if tool in TYPED_LINT or (tool == "tsrs" and "--lint" in rest):
        return "lint"
    if tool in TYPECHECK:
        return "typecheck"
    if tool in MAYBE_LINT:
        return "lint?"
    if tool == "vitest":
        return None if pos[:1] in (["watch"], ["dev"]) else "test"
    if tool == "turbo":
        return "build" if pos[:1] not in (["watch"], ["daemon"]) and any(IS_BUILD.match(x) for x in pos) else None
    if tool in BUILD_SUBCOMMAND:
        return "build" if pos[:1] == ["build"] else None
    if tool in BUNDLERS:
        return None if any(x.startswith(("--service", "--ping")) for x in rest) else "build"
    return None


def script_name(av):
    """インタプリタが開いたスクリプトのファイル名。コードを直接渡す形や、拡張子の無いものは None（秘密を拾わない）"""
    name = base(av[0]) if av else ""
    if re.match(r"(node|bun|deno)$", name):
        code, value = r"-[pe]+$|--(eval|print)", NODE_VALUE
    elif re.match(r"[Pp]ython[\d.]*$", name):
        code, value = r"-[A-Za-z]*[cm]", {"-W", "-X"}
    elif name.lstrip("-") in ("bash", "sh", "zsh"):
        code, value = r"-[A-Za-z]*c", {"-o", "-O"}
    else:
        return None
    i = 1
    while i < len(av) and av[i].startswith("-"):
        if re.match(code, av[i]):
            return None
        i += 2 if av[i] in value else 1
    found = base(av[i]) if i < len(av) else ""
    return "".join(c for c in found if c.isprintable())[:40] if SCRIPT_EXT.search(found) else None


def seconds(word):
    m = re.match(r"(\d+(?:\.\d+)?)([smhd]?)\Z", word)
    return float(m.group(1)) * {"": 1, "s": 1, "m": 60, "h": 3600, "d": 86400}[m.group(2)] if m else None


def checks_limit(pre_ready):
    """PR のローカル検査の上限。hook-pr-local-checks.sh と同じ既定（1200）・頭打ち（1500）・Ready の前（420）"""
    found = set()
    for path in glob.glob(glob.escape(CHECKS_DIR) + "/*.conf"):
        limit = 1200
        try:
            with open(path, errors="replace") as f:
                lines = f.readlines()
        except OSError:
            return None
        for line in lines:
            key, eq, value = line.partition("=")
            if eq and key.strip() == "TIMEOUT":
                value = value.split(" #")[0].strip()
                limit = min(int(value), 1500) if re.match(r"[0-9]+\Z", value) else 1200
        found.add(limit)
    found = {min(x, 420) if pre_ready else x for x in found or {1200}}
    return found.pop() if len(found) == 1 else None  # どの repo の設定かは見分けないので、割れたら不明


def outer_of(chain):
    """包んでいる側の上限のうち、期限がいちばん早いもの。chain は近い先祖から順の (引数, 開始, 見分ける鍵)"""
    found, checks_seen = [], False
    for av, start, key in chain:
        limit = None
        if not checks_seen and "hook-pr-local-checks.sh" in map(base, av[:3]):
            checks_seen = True  # いちばん近い 1 つが、ロックを起こした副シェル。その開始が hook の数え始めと同じ
            what, limit = "pr-checks", checks_limit("--pre-ready" in av)
        elif av and base(av[0]) in ("timeout", "gtimeout"):
            what, i = "timeout", 1
            while i < len(av) and av[i].startswith("-"):
                i += 2 if av[i] in ("-k", "--kill-after", "-s", "--signal") else 1
            limit = seconds(av[i]) if i < len(av) else None
            if limit == 0:
                continue
        else:
            continue
        found.append({"kind": what, "limit": limit, "start": start, "key": key})
    return min(found, key=lambda o: o["start"] + o["limit"] if o["limit"] is not None else float("inf")) if found else None


# ---- 見張り ----

SESSION_KEYS = ("CLAUDE_CODE_SESSION_ID", "ORCA_AGENT_SESSION_ID", "CODEX_THREAD_ID")
LOCK_SCRIPTS = {"heavy-lock.sh", "heavy-task-lock.sh"}
OWN_TESTS = {"test-heavy-watch.sh", "heavy-watch-launchd.sh"}


class Info:
    """引数から分かったこと。引数そのものは、外側の上限に要るものだけ控える"""

    def __init__(self, av):
        head = set(map(base, av[:3]))
        self.kind, self.tool, self.script = kind(av), words(av)[0], script_name(av)
        self.lock, self.own_test = bool(head & LOCK_SCRIPTS), bool(head & OWN_TESTS)
        self.wrapper = av if head & {"hook-pr-local-checks.sh", "timeout", "gtimeout"} else []


class Proc:
    __slots__ = ("pid", "ppid", "start", "name", "info", "mb", "cpu")

    @property
    def key(self):
        return self.pid, self.start


def ancestors(procs, p):
    seen = {p.pid}
    while p.ppid in procs and p.ppid not in seen:
        p = procs[p.ppid]
        seen.add(p.pid)
        yield p


def origin(procs, p):
    _, env = args_env(p.pid, SESSION_KEYS)
    ids = [env[k] for k in SESSION_KEYS if re.match(r"[A-Za-z0-9_:-]{1,80}\Z", env.get(k, ""))]
    return {"chain": [a.name for a in ancestors(procs, p)][:6], "cwd": cwd_of(p.pid), "session": ids[0] if ids else None}


class Job:
    """重い処理 1 本。起動元と外側は初めて見た巡で控える（親が先に終わると先祖が消えるため）"""

    def __init__(self, procs, top, what, now):
        chain = list(ancestors(procs, top))
        self.kind, self.tool, self.pid, self.mb = what, top.info.tool, top.pid, 0
        self.via_lock = args_env(top.pid, ("HEAVY_LOCK_HELD",))[1].get("HEAVY_LOCK_HELD") == "1" or any(a.info.lock for a in chain)
        self.outer = outer_of([(a.info.wrapper, a.start, a.key) for a in chain])
        self.origin = origin(procs, top)
        self.cpu, self.used, self.history = {}, 0.0, collections.deque([(now, 0.0)])

    def update(self, tree, now):
        self.mb = round(sum(p.mb for p in tree))
        # 終わった子の分が減らないよう、プロセスごとの増えた分を足していく
        self.used += sum(max(0.0, p.cpu - self.cpu.get(p.key, 0.0 if self.cpu else p.cpu)) for p in tree)
        self.cpu = {p.key: p.cpu for p in tree}
        self.history.append((now, self.used))
        while len(self.history) > 1 and self.history[1][0] <= now - IDLE_SEC:
            self.history.popleft()

    @property
    def idle(self):
        (since, before), (now, used) = self.history[0], self.history[-1]
        return now - since >= IDLE_SEC and used - before < IDLE_CPU

    def row(self):
        return {"kind": self.kind, "tool": self.tool, "pid": self.pid, "mb": self.mb, "via_lock": self.via_lock,
                "outer": self.outer and {k: self.outer[k] for k in ("kind", "limit")}, "from": self.origin}


def lowest(*values):
    return min((v for v in values if v is not None), default=None)


class Watcher:
    def __init__(self, root):
        self.root, self.uid, self.infos, self.count = root, os.getuid(), {}, 0
        self.child = None
        self.paused = False
        self.reset()
        self.reset_alive()

    def reset(self):
        self.jobs, self.big, self.outers = {}, {}, {}
        self.overlap_outers = set()  # 前の巡で重なりに加わっていた外側。前の巡から今の巡までの区間はこれに足す
        self.overlap = self.low = self.first_low = None
        self.good = 0
        self.last = time.monotonic()

    def reset_alive(self):
        self.alive = {"since": time.monotonic(), "rounds": 0, "level_min": None, "max_ms": 0}

    # -- 記録 --

    def write(self, ev, durable=False, **fields):
        """1 行足す。始まりの行は durable（電源を切ると、ディスクに届いていない行は消えるため）"""
        line = (json.dumps(dict({"t": datetime.now().astimezone().strftime("%Y-%m-%dT%H:%M:%S%z"), "ev": ev}, **fields),
                           ensure_ascii=False) + "\n").encode("utf-8", "replace")
        try:
            if os.stat(LOG).st_size + len(line) > LOG_MAX:
                os.replace(LOG, LOG + ".1")
        except FileNotFoundError:
            pass
        fd = os.open(LOG, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
        try:
            os.fchmod(fd, 0o600)
            os.write(fd, line)
            if durable:
                os.fsync(fd)
        finally:
            os.close(fd)

    # -- 読む --

    def scan(self):
        raw = {}
        for pid in pids():
            b = bsd(pid)
            if b and b.uid == self.uid:
                raw[pid] = b
        if self.root:
            children = collections.defaultdict(list)
            for pid, b in raw.items():
                children[b.ppid].append(pid)
            keep, todo = {}, list(children[self.root])
            while todo:
                pid = todo.pop()
                if pid not in keep:
                    keep[pid] = raw[pid]
                    todo += children[pid]
            raw = keep
        procs, infos = {}, {}
        for pid, b in raw.items():
            unique, usage = pidinfo(pid, 17, Unique), Rusage2()
            if not unique or lib.proc_pid_rusage(pid, 2, ctypes.byref(usage)) != 0:
                continue
            p = Proc()
            p.pid, p.ppid, p.start = pid, b.ppid, b.start_sec + b.start_usec / 1e6
            p.name = (b.name or b.comm).decode("utf-8", "replace")
            p.mb, p.cpu = usage.phys_footprint / (1 << 20), (usage.user_time + usage.system_time) * TICK
            # 世代番号は同じ名前への exec でも変わるので、後から重い処理に変わったシェルも読み直す
            key = (pid, unique.idversion)
            p.info = self.infos.get(key)
            if p.info is None:
                av, _ = args_env(pid)
                try:
                    p.info = Info(av or [])
                except Exception:  # 1 本の引数の解析の失敗で、巡全体を止めない
                    p.info = Info([])
                if av is None and time.time() - p.start < 10:  # 起動の途中は読めないことがある。次の巡で読み直す
                    key = None
            if key:
                infos[key] = p.info
            procs[pid] = p
        self.infos = infos
        return procs

    def find_jobs(self, procs, now):
        """いちばん上の重い処理ごとに、子孫までを 1 本にまとめる。休みのものは除いて返す"""
        children = collections.defaultdict(list)
        for p in procs.values():
            children[p.ppid].append(p)

        def tree(p):
            out, todo = [], [p]
            while todo:
                q = todo.pop()
                out.append(q)
                todo += children[q.pid]
            return out
        found = {}
        for p in procs.values():
            if p.info.kind:
                members = tree(p)
                what = p.info.kind
                if what == "lint?":
                    what = "lint" if any(q.info.kind in ("typecheck", "lint") for q in members) else None
                if what:
                    found[p.pid] = (p, what, members)
        jobs = {}
        for p, what, members in found.values():
            chain = list(ancestors(procs, p))
            if any(a.pid in found or a.info.own_test for a in chain):
                continue
            job = self.jobs.get(p.key) or Job(procs, p, what, now)
            job.update(members, now)
            jobs[p.key] = job
        self.jobs = jobs
        return [j for j in jobs.values() if not j.idle]

    # -- 1 巡 --

    def round(self):
        """続けるなら None、終わるなら理由"""
        self.poll_notify()
        if self.root and not bsd(self.root):
            return "root"
        if os.path.exists(DISABLED):
            if not self.paused:
                self.close_all()
                self.write("off")
                self.paused = True
            return None
        if self.paused:
            self.paused = False
            self.reset()
            self.write("on")
        began = now = time.monotonic()
        procs = self.scan()
        level = read_level()
        jobs = self.find_jobs(procs, now)
        self.track_overlap(jobs, level[0], now)
        self.track_outer(jobs, procs, now)
        self.track_big(procs, now)
        self.memory(level, [j.row() for j in jobs], list(procs.values()))
        self.last = now
        a = self.alive
        a["rounds"] += 1
        a["level_min"] = lowest(a["level_min"], level[0])
        a["max_ms"] = max(a["max_ms"], round((time.monotonic() - began) * 1000))
        if now - a["since"] >= 3600:
            self.write("alive", **{k: a[k] for k in ("rounds", "level_min", "max_ms")})
            self.reset_alive()
        return None

    def track_overlap(self, jobs, level, now):
        o = self.overlap
        if len(jobs) < 2:
            self.close_overlap(now)
            return
        total = sum(j.mb for j in jobs)
        if o is None:
            self.count += 1
            o = self.overlap = {"id": f"{int(time.time())}-{os.getpid()}-{self.count}", "since": now, "max_n": 0,
                                "max_mb": 0, "level_min": None, "kinds": "", "via_lock": 0}
        o["max_mb"], o["level_min"] = max(o["max_mb"], total), lowest(o["level_min"], level)
        o["via_lock"] = max(o["via_lock"], sum(j.via_lock for j in jobs))
        if len(jobs) > o["max_n"]:
            o["max_n"], o["kinds"] = len(jobs), "+".join(sorted(j.kind for j in jobs))
            self.write("overlap", durable=True, id=o["id"], n=len(jobs), kinds=o["kinds"], total_mb=total, level=level,
                       jobs=[j.row() for j in jobs])

    def close_overlap(self, now, **cut):
        o, self.overlap = self.overlap, None
        if o:
            self.write("overlap_end", sec=round(now - o.pop("since"), 1), **o, **cut)

    def track_outer(self, jobs, procs, now):
        """重なりを経験した外側の、実際の秒と重なった秒"""
        # 足すのは前の巡で重なっていた外側。今の巡の jobs から探すと、重なりが終わった巡や、
        # 外側の処理が先に終わった巡の区間が抜ける
        self.add_overlap_sec(now)
        self.overlap_outers = set()
        if self.overlap:
            for key, outer in {j.outer["key"]: j.outer for j in jobs if j.outer}.items():
                self.outers.setdefault(key, dict(outer, overlap_sec=0.0))
                self.overlap_outers.add(key)
        for key in list(self.outers):
            if key[0] not in procs or procs[key[0]].key != key:
                self.close_outer(key)

    def add_overlap_sec(self, now):
        for key in self.overlap_outers & self.outers.keys():
            self.outers[key]["overlap_sec"] += now - self.last

    def close_outer(self, key, **cut):
        o = self.outers.pop(key)
        self.write("outer_end", outer=o["kind"], limit=o["limit"], sec=round(time.time() - o["start"], 1),
                   overlap_sec=round(o["overlap_sec"], 1), **cut)

    def track_big(self, procs, now):
        over = {p.key: p for p in procs.values() if p.mb >= BIG_MB}
        for key, p in over.items():
            if key in self.big:
                self.big[key]["max_mb"] = max(self.big[key]["max_mb"], round(p.mb))
            else:
                self.big[key] = {"name": p.name, "script": p.info.script, "pid": p.pid, "max_mb": round(p.mb), "since": now}
                self.write("big", durable=True, name=p.name, script=p.info.script, pid=p.pid, mb=round(p.mb),
                           **{"from": origin(procs, p)})
        for key in [k for k in self.big if k not in over]:
            self.close_big(key, now)

    def close_big(self, key, now, **cut):
        b = self.big.pop(key)
        self.write("big_end", sec=round(now - b.pop("since"), 1), **b, **cut)

    def memory(self, level, jobs, procs):
        """2 巡続いて危なければ始まり、2 巡続いて戻れば終わり。両方読めない巡では、どちらにも進めない"""
        free, pressure = level
        if free is None and pressure is None:
            return
        bad = (free is not None and free <= LOW) or pressure == 4
        if self.low:
            self.low["level_min"] = lowest(self.low["level_min"], free)
            self.good = self.good + 1 if not bad and (free is None or free >= BACK) else 0
            if self.good >= 2:
                self.close_low()
        elif not bad:
            self.first_low = None
        elif self.first_low is None:
            # 数えるのは線を最初に割ったこの巡。次の巡までに重い処理が落ちて、本数が減ることがあるため
            by_name = collections.Counter()
            for p in procs:
                by_name[p.name] += p.mb
            top = sorted(procs, key=lambda p: -p.mb)[:10]
            self.first_low = {"level": free, "pressure": pressure, "n": len(jobs), "jobs": jobs,
                              "top": [{"name": p.name, "script": p.info.script, "pid": p.pid, "mb": round(p.mb)} for p in top],
                              "by_name": [{"name": n, "mb": round(mb)} for n, mb in by_name.most_common(5)]}
        else:
            first, self.first_low, self.good = self.first_low, None, 0
            self.low = {"since": time.monotonic(), "level_min": lowest(first["level"], free)}
            self.write("low", durable=True, notify=self.notify(first), **first)

    def close_low(self, **cut):
        low, self.low, self.good = self.low, None, 0
        self.write("low_end", sec=round(time.monotonic() - low["since"], 1), level_min=low["level_min"], **cut)

    def close_all(self):
        now = time.monotonic()
        self.close_overlap(now, cut=True)
        self.add_overlap_sec(now)
        self.overlap_outers = set()
        for key in list(self.outers):
            self.close_outer(key, cut=True)
        for key in list(self.big):
            self.close_big(key, now, cut=True)
        if self.low:
            self.close_low(cut=True)

    # -- 通知 --

    def notify(self, low):
        if self.child:
            return "busy"
        try:
            if 0 <= time.time() - os.stat(NOTIFIED).st_mtime < NOTIFY_EVERY:
                return "suppressed"
        except OSError:  # 印が無い・読めないときは間引かない
            pass
        free = "不明" if low["level"] is None else f"{low['level']}%"
        biggest = "・".join(f"{b['name']} {b['mb'] / 1024:.1f}GB" for b in low["by_name"][:2])
        # 文は引数で渡す（AppleScript の文字列に埋めると、プロセスの名前がコードとして読まれうる）
        script = ["on run argv", "display notification (item 1 of argv) with title (item 2 of argv)", "end run"]
        try:
            self.child = subprocess.Popen(
                [OSASCRIPT, *(x for line in script for x in ("-e", line)),
                 f"使える割合 {free}・重い処理 {low['n']} 本・大きい順に {biggest}", "Mac のメモリが危なくなっています"],
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except OSError:
            return "failed"
        try:
            with open(NOTIFIED, "a"):
                os.utime(NOTIFIED)
        except OSError:  # 書けなくても、次の通知が間引かれないだけ
            pass
        return "started"

    def poll_notify(self):
        rc = self.child.poll() if self.child else None
        if rc is not None:
            self.child = None
            self.write("notify", rc=rc)


def own_version():
    with open(os.path.abspath(__file__), "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()[:12]


def own_stat():
    try:
        s = os.stat(os.path.abspath(__file__))
        return s.st_mtime_ns, s.st_size, s.st_ino
    except FileNotFoundError:  # 置き換えの途中
        return None


def touch_beat():
    try:
        os.utime(BEAT)
    except FileNotFoundError:
        with open(BEAT, "w") as f:
            f.write(str(os.getpid()))


def run(root):
    os.makedirs(STATE_DIR, 0o700, exist_ok=True)
    os.makedirs(os.path.dirname(LOG), exist_ok=True)
    lock = open(LOCK, "a")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        print("別の見張りが動いています", file=sys.stderr)
        return 3
    stop = threading.Event()
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, lambda *_: stop.set())
    with open(BEAT, "w") as f:
        f.write(str(os.getpid()))
    seen, version = own_stat(), own_version()
    watcher, reason, rc = Watcher(root), None, 0
    watcher.write("start", version=version, pid=os.getpid())
    try:
        while reason is None:
            reason = watcher.round()
            touch_beat()
            now = own_stat()
            if now and now != seen:
                seen = now
                if own_version() != version:
                    reason = "updated"  # launchd が新しい版で起こし直す
            if reason is None and stop.wait(INTERVAL):
                reason = "signal"
    except Exception as e:
        tb = e.__traceback__
        while tb.tb_next:
            tb = tb.tb_next
        reason, rc = f"{type(e).__name__} L{tb.tb_lineno}", 5  # 文は書かない（読んだ値が混ざりうる）
    try:
        watcher.close_all()
        a = watcher.alive
        watcher.write("stop", reason=reason, version=version, rounds=a["rounds"], level_min=a["level_min"])
    except OSError as e:
        print(f"記録を書けません: {type(e).__name__}", file=sys.stderr)
        rc = 5
    return rc


# ---- 人が打つもの ----

def short(path):
    return "~" + path[len(HOME):] if path.startswith(HOME + "/") else path


def status():
    pid = age = None
    try:
        with open(BEAT) as f:
            beat_pid = int(f.read() or 0)
        # 読んだ直後に消えることがあるので、両方取れたときだけ採る
        pid, age = beat_pid, max(0, round(time.time() - os.stat(BEAT).st_mtime))
    except (FileNotFoundError, ValueError):
        pass
    # PID は別のプロセスに使い回されうるので、引数に見張りの名前があることも確かめる
    running = bool(pid and bsd(pid) and base(__file__) in map(base, args_env(pid)[0] or []))
    paused = os.path.exists(DISABLED)
    if not running:
        print("見張り: 動いていません" + ("（休みの印あり。戻すのは on）" if paused else ""))
    elif age > STUCK_SEC:
        print(f"見張り: 固まっている（最後の巡から {age} 秒） / pid {pid}")
    else:
        print(f"見張り: {'休み。戻すのは on' if paused else '動作中'}（最後の巡から {age} 秒） / pid {pid}")
    print(f"線: {INTERVAL:g} 秒ごと・1 つ {BIG_MB}MB・使える割合 {LOW}% 以下が 2 巡か OS の段階 4・通知は {NOTIFY_EVERY // 60} 分に 1 回")
    print(f"記録: {short(LOG)}")
    return 0 if running and age <= STUCK_SEC else 1


def read_rows(since):
    for path in (LOG + ".1", LOG):
        try:
            f = open(path, errors="replace")
        except FileNotFoundError:
            continue
        with f:
            for line in f:
                try:
                    row = json.loads(line)
                    t = datetime.strptime(row["t"], "%Y-%m-%dT%H:%M:%S%z").timestamp()
                    row["ev"]
                except (ValueError, KeyError, TypeError):  # 電源が落ちたときの書きかけの行
                    continue
                if t >= since:
                    yield t, row


def _number(x):
    return isinstance(x, (int, float)) and not isinstance(x, bool)


# summary が後段で使う欄。欠けた行は、集計に途中まで入れずに飛ばす（read_rows が読めない行を飛ばすのと同じ方針）
ROW_OK = {
    "overlap": lambda r: "id" in r,
    "overlap_end": lambda r: "id" in r and _number(r.get("sec")),
    "outer_end": lambda r: isinstance(r.get("outer"), str) and "limit" in r and (r["limit"] is None or _number(r["limit"]))
    and _number(r.get("sec")) and _number(r.get("overlap_sec")),
    "big": lambda r: isinstance(r.get("name"), str),
    "big_end": lambda r: isinstance(r.get("name"), str),
}


def summary(days):
    lows, notes, starts = [], collections.Counter(), 0
    overlaps, outers, bigs, levels = {}, collections.defaultdict(list), {}, []
    last_low, rows = None, 0
    for t, r in read_rows(time.time() - days * 86400):
        ev = r["ev"]
        if not ROW_OK.get(ev, lambda _: True)(r):
            continue
        rows += 1
        levels.append(lowest(r.get("level"), r.get("level_min")))
        if ev == "start":
            starts += 1
        elif ev == "low":
            # 見張りが途中で切れて起き直すと、同じ 1 回が 2 行になる
            if lows and last_low is not None and t - last_low <= SAME_LOW_SEC:
                lows[-1] = max(lows[-1], r.get("n", 0))
            else:
                lows.append(r.get("n", 0))
            last_low = t
            notes[r.get("notify")] += 1
        elif ev == "low_end":
            last_low = t if r.get("cut") else None
        elif ev == "notify":
            notes["failed"] += r.get("rc") != 0
        elif ev in ("overlap", "overlap_end"):
            o = overlaps.setdefault(r.get("id"), {"sec": None, "mb": 0, "kinds": "不明", "lock": 0})
            o["mb"] = max(o["mb"], r.get("max_mb", r.get("total_mb", 0)))
            o["kinds"] = r.get("kinds", o["kinds"])
            o["lock"] = max(o["lock"], r.get("via_lock", sum(j["via_lock"] for j in r.get("jobs", []))))
            if ev == "overlap_end":
                o["sec"] = r["sec"]
        elif ev == "outer_end":
            outers[r["outer"]].append(r)
        elif ev in ("big", "big_end"):
            b = bigs.setdefault(" ".join(filter(None, (r["name"], r.get("script")))), [0, 0])
            b[0] += ev == "big"
            b[1] = max(b[1], r.get("mb", 0), r.get("max_mb", 0))
    if not rows:
        print(f"直近 {days} 日の記録がありません: {short(LOG)}")
        return 0
    many, one = sum(n >= 2 for n in lows), sum(n == 1 for n in lows)
    print(f"直近 {days} 日の記録（{short(LOG)}）")
    print(f"メモリが危なくなった: {len(lows)} 回（重い処理が 2 本以上 {many} 回・1 本 {one} 回・0 本 {len(lows) - many - one} 回）")
    print(f"通知: 出した {notes['started']} 回・間引いた {notes['suppressed'] + notes['busy']} 回・失敗 {notes['failed']} 回")
    os_ = overlaps.values()
    print(f"重なり: {len(os_)} 回・合計 {sum(o['sec'] or 0 for o in os_):.0f} 秒・最大の合計 {max((o['mb'] for o in os_), default=0)}MB・"
          f"ロックの印ありを含む {sum(o['lock'] > 0 for o in os_)} 回・終わりが不明 {sum(o['sec'] is None for o in os_)} 回")
    kinds = collections.defaultdict(list)
    for o in os_:
        kinds[o["kinds"]].append(o["sec"] or 0)
    for name, secs in sorted(kinds.items(), key=lambda x: -sum(x[1])):
        print(f"  {name} {len(secs)} 回 {sum(secs):.0f} 秒")
    print("重なりを経験した外側の上限（待たせていたら時間切れになりえたか）:" + ("" if outers else " なし"))
    for name, found in sorted(outers.items()):
        known = [r for r in found if r["limit"] is not None]
        print(f"  {name}: {len(found)} 件・実際の秒＋重なった秒が上限に届く {sum(r['sec'] + r['overlap_sec'] >= r['limit'] for r in known)} 件"
              f"（うち重なりが無くても届く {sum(r['sec'] >= r['limit'] for r in known)} 件）・上限が不明 {len(found) - len(known)} 件")
    print(f"1 つで {BIG_MB}MB を超えたもの:" + ("" if bigs else " なし"))
    for name, (n, mb) in sorted(bigs.items(), key=lambda x: -x[1][1]):
        print(f"  {name} {n} 回 最大 {mb}MB")
    level = lowest(*levels)
    print(f"見張りの起動: {starts} 回・使える割合の最小 {'不明' if level is None else f'{level}%'}")
    return 0


def plist():
    log = HOME + "/Library/Logs/heavy-watch.launchd.log"
    sys.stdout.buffer.write(plistlib.dumps({
        "Label": LABEL,
        "ProgramArguments": ["/usr/bin/python3", HOME + "/.claude/scripts/heavy-watch.py", "run"],
        "RunAtLoad": True,
        "KeepAlive": True,
        "ProcessType": "Interactive",  # 既定だと CPU を絞られ、Mac が重いときほど巡が遅れる
        "StandardOutPath": log,
        "StandardErrorPath": log,
    }))
    return 0


def positive(word):
    n = int(word)
    if not 1 <= n <= 3650:
        raise ValueError
    return n


def main():
    parser = argparse.ArgumentParser(prog="heavy-watch.py", description="重い処理の重なり・大きいプロセス・メモリ不足の見張り（記録と通知だけ）")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("run", help="見張り本体（launchd が呼ぶ）").add_argument("--root", type=int)
    sub.add_parser("status", help="動いているか")
    sub.add_parser("summary", help="記録の集計").add_argument("--days", type=positive, default=7)
    for name, text in (("off", "休ませる"), ("on", "戻す"), ("plist", "launchd の plist を出す")):
        sub.add_parser(name, help=text)
    a = parser.parse_args()
    if a.command == "run":
        try:
            return run(a.root)
        except OSError as e:  # 起動のときに置き場所を作れない・記録を書けない。1 は status の「動いていない」と紛れる
            print(f"見張りを起動できません: {type(e).__name__}", file=sys.stderr)
            return 5
    if a.command == "status":
        return status()
    if a.command == "summary":
        return summary(a.days)
    if a.command == "plist":
        return plist()
    os.makedirs(STATE_DIR, 0o700, exist_ok=True)
    if a.command == "off":
        open(DISABLED, "a").close()
        print("見張りを休ませました（戻すのは on）")
    else:
        try:
            os.unlink(DISABLED)
        except FileNotFoundError:
            pass
        print("見張りを戻しました")
    return 0


if __name__ == "__main__":
    sys.exit(main())
