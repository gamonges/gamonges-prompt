#!/usr/bin/env bash
# heavy-watch.py（重い処理の見張り）の挙動テスト。
#
# 守りたいのは次の 3 つ。どれも壊れても何も起きないので、普段の操作では気づけない:
#   - 見るだけで、ほかのプロセスに信号を送らない
#   - 重なり・大きいプロセス・メモリが危ない瞬間が、数え間違いなく残る
#   - 引数と環境変数の秘密が記録に入らない
#
# 見張りは `run --root <このテスト>` で起こし、模擬の処理だけを見る。模擬は自分で終わる。
# 置き場所・通知・メモリの水準はすべて一時のものに差し替える。
# 起動: bash shared/scripts/tests/test-heavy-watch.sh
#       ONLY=t_kinds,t_low で一部だけ流せる
set -uo pipefail
[ "$(uname)" = Darwin ] || { echo "macOS だけの道具なので飛ばします"; exit 0; }
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export HW="$SCRIPT_DIR/../heavy-watch.py" HEAVY_LOCK="$SCRIPT_DIR/../heavy-lock.sh"
# ロックの中から流されても、模擬に「ロックの印」が付かないようにする
unset HEAVY_LOCK_HELD
# exec しない。先祖の引数にこのスクリプトの名前が残っていないと、常駐の見張りが模擬を本物と数える
/usr/bin/python3 - <<'PY'
import ast, contextlib, importlib.util, json, os, re, shutil, signal, stat, subprocess, sys, tempfile, time, traceback

HW, LOCK, PY = os.path.realpath(os.environ["HW"]), os.path.realpath(os.environ["HEAVY_LOCK"]), sys.executable
# 模擬の中身。入口の python3 は Python.app を起こし直すときに、exec -a で付けた名前を捨てる
MOCK_PY = os.path.join(sys.base_prefix, "Resources/Python.app/Contents/MacOS/Python")
if not os.path.exists(MOCK_PY):
    MOCK_PY = PY
sys.dont_write_bytecode = True
WORK = os.path.realpath(tempfile.mkdtemp(prefix="hw-test-"))
counts = {"pass": 0, "fail": 0}
started = []


def check(name, ok, detail=""):
    counts["pass" if ok else "fail"] += 1
    print(("PASS " if ok else "FAIL ") + name + ("" if ok else f"\n     {str(detail)[:900]}"), flush=True)


def eq(name, want, got):
    check(name, want == got, f"期待: {want!r} 実際: {got!r}")


def until(f, sec=15):
    end = time.monotonic() + sec
    while time.monotonic() < end:
        v = f()
        if v:
            return v
        time.sleep(0.1)
    return f()


# 模擬の処理: mock.py <秒> [burn] [mb=N] [quiet=秒]。burn は CPU を使い、quiet はその秒だけ眠ってから使う
MOCK = WORK + "/mock.py"
with open(MOCK, "w") as f:
    f.write("""import sys, time
end = time.monotonic() + float(sys.argv[1])
opt = dict(a.partition("=")[::2] for a in sys.argv[2:])
keep = b"x" * (int(opt.get("mb") or 0) << 20)
time.sleep(float(opt.get("quiet") or 0))
while time.monotonic() < end:
    if "burn" in opt: sum(range(20000))
    else: time.sleep(0.05)
""")
FAKE = WORK + "/osascript"
with open(FAKE, "w") as f:
    f.write("""#!/bin/bash
echo "$*" >>"$FAKE_DIR/calls"
if [ -e "$FAKE_DIR/slow" ]; then sleep 6; fi
if [ -e "$FAKE_DIR/broken" ]; then exit 1; fi
exit 0
""")
os.chmod(FAKE, 0o755)


def spawn(argv, **kw):
    p = subprocess.Popen(argv, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, **kw)
    started.append(p)
    return p


def mock(name, *args, pre=(), env=None, **kw):
    """名前だけを変えた模擬を起こす。pre は包み（timeout・heavy-lock など）"""
    return spawn([*pre, "bash", "-c", 'n=$1; shift; exec -a "$n" "$@"', "_", name, MOCK_PY, MOCK, *map(str, args)],
                 env=dict(os.environ, **(env or {})), **kw)


def named_shell(name, script):
    """引数が `<name> <script> …` に見えるシェル。WORK の script を流して、重い処理の親を作る"""
    return spawn(["bash", "-c", 'n=$1; shift; exec -a "$n" bash "$@"', "_", name, script, MOCK_PY, MOCK], cwd=WORK)


class Watch:
    def __init__(self, name, level="60 1", script=None, root=None, **env):
        self.dir = f"{WORK}/{name}"
        os.makedirs(self.dir, exist_ok=True)
        self.log, self.level_file = self.dir + "/log", self.dir + "/level"
        self.level(level)
        self.env = dict(os.environ, FAKE_DIR=self.dir, HEAVY_WATCH_STATE_DIR=self.dir + "/state", HEAVY_WATCH_LOG=self.log,
                        HEAVY_WATCH_OSASCRIPT=FAKE, HEAVY_WATCH_LEVEL_FILE=self.level_file, HEAVY_WATCH_INTERVAL="0.3",
                        HEAVY_WATCH_CHECKS_DIR=self.dir + "/checks", **env)
        self.script, self.root, self.p = script or HW, str(root or os.getpid()), None

    def level(self, text):
        with open(self.level_file + ".new", "w") as f:
            f.write(text)
        os.replace(self.level_file + ".new", self.level_file)

    def start(self):
        n = len(self.rows("start"))
        self.p = subprocess.Popen(["/usr/bin/python3", self.script, "run", "--root", self.root], env=self.env)
        started.append(self.p)
        if not until(lambda: len(self.rows("start")) > n and os.path.exists(self.dir + "/state/beat")):
            raise RuntimeError("前提: 見張りが起きなかった")
        return self

    def rows(self, ev=None):
        out = []
        for name in (self.log + ".1", self.log):
            if os.path.exists(name):
                with open(name) as f:
                    out += [json.loads(x) for x in f if x.endswith("\n")]
        return [r for r in out if ev is None or r["ev"] == ev]

    def wait(self, ev, n=1, sec=15):
        until(lambda: len(self.rows(ev)) >= n, sec)
        rows = self.rows(ev)
        if len(rows) < n:
            raise RuntimeError(f"{ev} が {n} 行出なかった: {self.rows()[-4:]}")
        return rows

    def cli(self, *a):
        r = subprocess.run(["/usr/bin/python3", self.script, *a], env=self.env, stdout=subprocess.PIPE,
                           stderr=subprocess.STDOUT, universal_newlines=True)
        return r.returncode, r.stdout

    def rounds(self, n=3):
        """見張りが n 巡するのを待つ（「何も起きない」を確かめる前に、見る機会があったことを保証する）"""
        beat = self.dir + "/state/beat"
        for _ in range(n):
            t = os.stat(beat).st_mtime_ns
            if not until(lambda: os.stat(beat).st_mtime_ns != t):
                raise RuntimeError("見張りの巡が進まない")

    def calls(self):
        name = self.dir + "/calls"
        if not os.path.exists(name):
            return 0
        with open(name) as f:
            return len(f.read().splitlines())

    def stop(self):
        if self.p.poll() is None:
            self.p.send_signal(signal.SIGTERM)
        return self.p.wait()


def load():
    spec = importlib.util.spec_from_file_location("heavy_watch", HW)
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


def t_kinds():
    """種類の見分け方（AC-1）"""
    m, nm = load(), "/w/node_modules/"
    table = [
        ("typecheck", [nm + ".pnpm/x/tsrs", "-p", "."]),
        ("typecheck", ["node", nm + "typescript/bin/tsc", "--noEmit"]),
        ("typecheck", ["node", "--max-old-space-size=8192", nm + ".bin/tsgo"]),
        ("typecheck", ["node", nm + "typescript/lib/tsc.js"]),
        (None, ["tsrs", "--watch"]),
        (None, ["tsc", "-w"]),
        (None, ["tsrs", "--lsp", "--stdio"]),
        (None, ["node", nm + "typescript/lib/tsserver.js"]),
        ("lint", ["tsrs-lint"]),
        ("lint", ["tsrs", "--lint"]),
        ("lint?", ["node", nm + "oxlint/bin/oxlint", "-c", "x"]),
        ("lint?", ["node", nm + ".bin/eslint"]),
        ("test", ["node", nm + ".bin/../vitest/vitest.mjs", "run", "--config", "a.ts"]),
        ("test", ["node", nm + ".bin/../vitest/vitest.mjs"]),
        ("test", ["node", nm + "vitest/vitest.mjs", "--watch=false"]),
        (None, ["node", nm + "vitest/vitest.mjs", "--watch"]),
        (None, ["node", nm + "vitest/vitest.mjs", "watch"]),
        (None, ["node", "-e", "require('/w/vitest/vitest.mjs')"]),
        (None, ["bash", "-c", "tsc"]),
        (None, ["rg", "vitest"]),
        (None, []),
        ("build", ["node", nm + "pnpm/bin/pnpm.mjs", "build"]),
        ("build", ["pnpm", "--filter", "app", "run", "build:prod"]),
        ("build", ["pnpm", "-w", "build"]),
        ("build", ["npm", "-w", "app", "run", "build"]),
        ("build", ["bun", "run", "build"]),
        ("build", ["node", nm + "vite/bin/vite.js", "build"]),
        ("build", ["node", nm + "next/dist/bin/next", "build"]),
        ("build", ["turbo", "run", "lint", "build"]),
        ("build", ["esbuild", "a.ts", "--bundle"]),
        ("build", ["node", nm + ".bin/tsup"]),
        ("build", ["node", nm + ".pnpm/tsup@8/node_modules/tsup/dist/cli-default.js"]),
        ("build", ["node", nm + "rolldown/bin/cli.mjs", "-c"]),
        ("build", ["node", nm + "npm/bin/npm-cli.js", "run", "build"]),
        (None, ["pnpm", "run", "build:watch"]),
        (None, ["pnpm", "exec", "vitest"]),
        (None, ["node", nm + "vite/bin/vite.js"]),
        (None, ["esbuild", "--service=0.25.0", "--ping"]),
        (None, ["tsup", "--watch"]),
        (None, ["turbo", "daemon"]),
        (None, ["turbo", "watch", "build"]),
    ]
    for want, av in table:
        eq(f"種類 {want}: {' '.join(av)[:70]}", want, m.kind(av))


def t_outer():
    """外側の上限（AC-1）"""
    m, d = load(), WORK + "/conf"
    os.makedirs(d)
    m.CHECKS_DIR = d
    hook = ["bash", "/x/hook-pr-local-checks.sh"]
    ready = hook + ["--pre-ready"]

    def got(*chain):
        o = m.outer_of([(av, start, i) for i, (av, start) in enumerate(chain)])
        return o and (o["kind"], o["limit"])

    def conf(name, text):
        with open(f"{d}/{name}.conf", "w") as f:
            f.write(text)
    eq("timeout 590", ("timeout", 590), got((["timeout", "590", "pnpm"], 0)))
    eq("timeout -k 5 10m", ("timeout", 600), got((["/usr/bin/timeout", "-k", "5", "10m", "x"], 0)))
    eq("gtimeout --signal=KILL 1h", ("timeout", 3600), got((["gtimeout", "--signal=KILL", "1h", "x"], 0)))
    eq("timeout 0 は上限なし", None, got((["timeout", "0", "x"], 0)))
    eq("読めない値は不明", ("timeout", None), got((["timeout", "soon", "x"], 0)))
    eq("包みが無ければ無い", None, got((["bash", "-c", "timeout 5 x"], 0)))
    eq("ローカル検査: 設定が無ければ 1200", ("pr-checks", 1200), got((hook, 0)))
    conf("a", "LOCK=x\nTIMEOUT=900  # 上限\n")
    eq("ローカル検査: 設定の値", ("pr-checks", 900), got((hook, 0)))
    eq("--pre-ready は 420 まで", ("pr-checks", 420), got((ready, 0)))
    conf("a", "TIMEOUT=300\n")
    eq("--pre-ready でも設定の方が短ければその値", ("pr-checks", 300), got((ready, 0)))
    conf("a", "TIMEOUT=9999\n")
    eq("頭打ちは 1500", ("pr-checks", 1500), got((hook, 0)))
    conf("a", "TIMEOUT=abc\n")
    eq("数でない TIMEOUT は 1200", ("pr-checks", 1200), got((hook, 0)))
    conf("b", "TIMEOUT=600\n")
    eq("値の違う設定が 2 つなら不明", ("pr-checks", None), got((hook, 0)))
    eq("2 つでも --pre-ready なら 420 で揃う", ("pr-checks", 420), got((ready, 0)))
    eq("ローカル検査が入れ子なら、いちばん近い 1 つだけを見る", ("pr-checks", None), got((hook, 5), (ready, 0)))
    os.chmod(d + "/b.conf", 0)
    eq("読めない設定があれば、落ちずに不明", ("pr-checks", None), got((hook, 0)))
    os.chmod(d + "/b.conf", 0o600)
    eq("入れ子は期限が早い方（外の 60 秒）", ("timeout", 60), got((ready, 5), (["timeout", "60", "x"], 0)))
    eq("入れ子は期限が早い方（外の 600 秒より内の 420 秒）", ("pr-checks", 420), got((ready, 5), (["timeout", "600", "x"], 0)))
    eq("不明は、分かるものがあれば採らない", ("timeout", 60), got((["timeout", "soon"], 9), (["timeout", "60"], 0)))


def t_names():
    """名前の伏せ方（AC-8）と水準の読み取り"""
    m = load()
    table = [
        ("server.js", ["node", "/a/b/server.js", "--token=abc"]),
        ("run.py", ["python3", "-u", "/a/run.py"]),
        ("x.sh", ["bash", "/a/x.sh"]),
        (None, ["node", "-e", "fetch('https://u:p@h/x.js')"]),
        (None, ["python3", "-c", "x='s3cret.py'"]),
        (None, ["bash", "-lc", "/a/s3cret.sh"]),
        (None, ["node", "/w/.bin/mcp-server", "postgresql://root:pw@h/db.js"]),
        (None, ["curl", "https://u:pw@h/a.sh"]),
        (None, ["node", "--key", "s3cret"]),
        (None, []),
    ]
    for want, av in table:
        eq(f"スクリプト名 {want}: {' '.join(av)[:50]}", want, m.script_name(av))
    check("スクリプト名は 40 字まで", len(m.script_name(["node", "/a/" + "x" * 60 + ".js"]) or "") <= 40)
    level, pressure = m.read_level()
    check("この Mac の水準が読める（割合 1〜100・段階 1/2/4）", level and 1 <= level <= 100 and pressure in (1, 2, 4), (level, pressure))
    eq("読めない値は 0 ではなく不明", None, m.sysctl_int("kern.no_such_name_for_test"))


# 使っていれば「ほかのプロセスに手を出す」とみなす語
FORBIDDEN = {"kill", "killpg", "terminate", "send_signal", "setpriority", "system", "pthread_kill", "SIGSTOP", "SIGCONT", "SIGKILL"}


def touches_others(src):
    hits = []
    for n in ast.walk(ast.parse(src)):
        if isinstance(n, ast.keyword) and n.arg == "timeout":
            hits.append("timeout=")
        word = n.attr if isinstance(n, ast.Attribute) else n.id if isinstance(n, ast.Name) else ""
        if word in FORBIDDEN or word.startswith(("proc_signal", "proc_terminate")):
            hits.append(word)
        if isinstance(n, ast.Constant) and isinstance(n.value, str) and re.search(r"(?<![\w-])(p?kill|killall|launchctl)(?![\w-])|proc_signal|proc_terminate", n.value):
            hits.append(n.value)
    return hits


def t_no_signal():
    """ほかのプロセスに信号を送らない（AC-2）"""
    with open(HW) as f:
        src = f.read()
    eq("信号を送る書き方が無い", [], touches_others(src))
    for bad in ("os.kill(1, 9)", "os.killpg(1, 9)", "p.terminate()", "p.send_signal(2)", "p.kill()", "lib.proc_signal_with_audittoken(a)",
                "lib.proc_terminate(1)", "x = signal.SIGSTOP", "x = signal.SIGCONT", "subprocess.run(['a'], timeout=3)",
                "os.setpriority(0, 1, 9)", "os.system('true')", "subprocess.run(['pkill', 'x'])", "getattr(lib, 'proc_signal_delegate')"):
        check(f"検査が効く: {bad}", len(touches_others(src + "\n" + bad + "\n")) > len(touches_others(src)))


def t_low_rounds():
    """危なくなった最初の巡で数える（AC-6）"""
    m = load()

    def feed(*seq):
        rows = []
        w = m.Watcher(None)
        w.write = lambda ev, durable=False, **f: rows.append((ev, f.get("n")))
        w.notify = lambda *a: "started"
        job = {"kind": "test", "tool": "vitest", "pid": 1, "mb": 1, "via_lock": False, "outer": None, "from": {}}
        for level, n in seq:
            w.memory(level, [job] * n, [])
        return rows
    eq("1 巡目 2 本・2 巡目 1 本なら 2 本", [("low", 2)], feed(((15, 1), 2), ((15, 1), 1)))
    eq("1 巡だけなら出ない", [], feed(((15, 1), 2), ((60, 1), 0), ((15, 1), 1), ((60, 1), 0)))
    eq("境目の 20% は危ない", [("low", 0)], feed(((20, 1), 0), ((20, 1), 0)))
    eq("境目の 21% は危なくない", [], feed(((21, 1), 0), ((21, 1), 0)))
    eq("読めない巡が続いても出ない", [], feed(*[((None, None), 2)] * 4))
    eq("片方だけ読めればその値で決める", [("low", 1)], feed(((None, 4), 1), ((None, 4), 1)))
    eq("読めない巡では終わらない", [("low", 1)], feed(((15, 1), 1), ((15, 1), 1), *[((None, None), 0)] * 3))
    eq("25% が 2 巡続いて終わる", [("low", 1), ("low_end", None)],
       feed(((15, 1), 1), ((15, 1), 1), ((25, 1), 0), ((24, 1), 0), ((25, 1), 0), ((25, 1), 0)))


def t_summary():
    """summary の集計（AC-11）"""
    w = Watch("summary")
    now = time.time()
    day = 86400
    table = [
        (9 * day, dict(ev="low", n=5)), (9 * day, dict(ev="start")),
        (9000, dict(ev="start")),
        (8900, dict(ev="low", n=2, notify="started")), (8890, dict(ev="notify", rc=0)), (8800, dict(ev="low_end")),
        (8000, dict(ev="low", n=1, notify="suppressed")), (7900, dict(ev="low_end")),
        (7000, dict(ev="low", n=0, notify="suppressed")), (6900, dict(ev="low_end", cut=True)),
        # 見張りが起き直した直後の続き。1 回と数え、本数は多い方を採る
        (6890, dict(ev="start")), (6880, dict(ev="low", n=3, notify="suppressed")),
        (5000, dict(ev="overlap", id="a", n=2)), (4990, dict(ev="overlap", id="a", n=3)),
        (4900, dict(ev="overlap_end", id="a", sec=100, max_mb=9000, kinds="test+typecheck", via_lock=1)),
        (4000, dict(ev="overlap", id="b", n=2)),
        (3000, dict(ev="overlap", id="c", n=2)), (2990, dict(ev="overlap_end", id="c", sec=20, max_mb=700, kinds="build+test", via_lock=0)),
        (2000, dict(ev="outer_end", outer="pr-checks", limit=1200, sec=1150, overlap_sec=50)),
        (1900, dict(ev="outer_end", outer="pr-checks", limit=1200, sec=100, overlap_sec=50)),
        (1800, dict(ev="outer_end", outer="timeout", limit=None, sec=10, overlap_sec=5)),
        (1700, dict(ev="outer_end", outer="timeout", limit=60, sec=61, overlap_sec=5)),
        (1000, dict(ev="big", name="node", script="a.js", mb=4200)), (900, dict(ev="big_end", name="node", script="a.js", max_mb=5000)),
        (800, dict(ev="big", name="node", script="a.js", mb=4300)),
        (500, dict(ev="alive", level_min=31)), (400, dict(ev="alive", level_min=18)),
    ]
    with open(w.log, "w") as f:
        for i, (ago, row) in enumerate(table):
            t = time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(now - ago))
            f.write(json.dumps(dict(t=t, **row)) + "\n")
            if i == 5:
                f.write("{broken\n[]\n")
    rc, out = w.cli("summary")
    eq("終了 0", 0, rc)
    for want in ("メモリが危なくなった: 3 回（重い処理が 2 本以上 2 回・1 本 1 回・0 本 0 回）",
                 "通知: 出した 1 回・間引いた 3 回・失敗 0 回",
                 "重なり: 3 回・合計 120 秒・最大の合計 9000MB・ロックの印ありを含む 1 回・終わりが不明 1 回",
                 "test+typecheck 1 回 100 秒", "build+test 1 回 20 秒",
                 "pr-checks: 2 件・実際の秒＋重なった秒が上限に届く 1 件（うち重なりが無くても届く 0 件）・上限が不明 0 件",
                 "timeout: 2 件・実際の秒＋重なった秒が上限に届く 1 件（うち重なりが無くても届く 1 件）・上限が不明 1 件",
                 "node a.js 2 回 最大 5000MB", "見張りの起動: 2 回", "使える割合の最小 18%"):
        check(f"集計: {want[:40]}", want in out, out)
    check("期間を延ばすと古い行も入る", "メモリが危なくなった: 4 回" in w.cli("summary", "--days", "30")[1])
    rc, out = Watch("empty").cli("summary")
    check("記録が無ければそう言う", rc == 0 and "記録がありません" in out, (rc, out))

    def summary_of(name, rows, *a):
        w = Watch(name)
        with open(w.log, "w") as f:
            for ago, row in rows:
                f.write(json.dumps(dict(t=time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(now - ago)), **row)) + "\n")
        rc, out = w.cli("summary", *a)
        return rc, "\n".join(out.splitlines()[1:])  # 1 行目は記録の場所で、名前ごとに違う

    # regression: 始まりの行が期間の外にある危ない間の、期間内の「切れた終わり」と続きの行
    rc, out = summary_of("summary-edge", [(2 * day, dict(ev="low", n=2)), (80000, dict(ev="low_end", cut=True)),
                                          (79990, dict(ev="start")), (79980, dict(ev="low", n=1, notify="suppressed"))], "--days", "1")
    check("期間の境界: 前の行が無い続きは新しい 1 回", rc == 0 and "メモリが危なくなった: 1 回" in out, (rc, out[-300:]))

    # regression: 欄の欠けた行は、集計に途中まで入れずに飛ばす（正常な行だけの集計と同じになる）
    good = [(9000, dict(ev="start")), (8900, dict(ev="low", n=2, notify="started")), (8800, dict(ev="low_end")),
            (5000, dict(ev="overlap", id="a", n=2)),
            (4900, dict(ev="overlap_end", id="a", sec=100, max_mb=900, kinds="test+typecheck", via_lock=0)),
            (2000, dict(ev="outer_end", outer="pr-checks", limit=1200, sec=100, overlap_sec=50)),
            (1000, dict(ev="big", name="node", script="a.js", mb=4200)), (900, dict(ev="big_end", name="node", script="a.js", max_mb=5000))]
    outer = dict(ev="outer_end", outer="timeout", limit=60, sec=61, overlap_sec=5)
    broken = [(1500, {k: v for k, v in outer.items() if k != drop}) for drop in ("outer", "limit", "sec", "overlap_sec")] + [
        (4800, dict(ev="overlap_end", id="z", max_mb=99999, kinds="build", via_lock=3)),
        (4700, dict(ev="overlap_end", id="a", max_mb=99999, kinds="build", via_lock=3)),
        (800, dict(ev="big", script="b.js", mb=99999)), (700, dict(ev="big_end", script="b.js", max_mb=99999)),
        (4600, dict(ev="overlap", n=9)), (4500, dict(ev="overlap_end", id="a", sec="x", max_mb=99999, kinds="build", via_lock=3)),
        (1400, dict(outer, sec="x")), (1300, dict(outer, overlap_sec=None)), (1200, dict(outer, limit="x")),
        (1100, dict(outer, outer=1)), (600, dict(ev="big", name=1, script="c.js", mb=99999)),
        (4400, dict(ev="overlap_end", sec=100, max_mb=99999, kinds="build", via_lock=3)),
        (4300, dict(ev="overlap_end", id="a", sec=True, max_mb=99999, kinds="build", via_lock=3)),
        (500, dict(ev="big_end", name=1, script="a.js", max_mb=99999))]
    want = summary_of("summary-good", good)
    got = summary_of("summary-broken", good + broken)
    eq("欄の欠けた行を混ぜても、正常な行だけの集計と同じ", want, got)
    check("前提: 正常な行だけの集計が出る", want[0] == 0 and "重なり: 1 回" in want[1], want)


def t_status():
    """status・二重起動・版の入れ替え・記録の回し方（AC-9・12）"""
    copy = WORK + "/heavy-watch.py"
    with open(HW) as f:
        src = f.read()

    def replace(text):
        with open(copy + ".new", "w") as f:
            f.write(text)
        os.replace(copy + ".new", copy)
    replace(src)
    w = Watch("status", script=copy)
    rc, out = w.cli("status")
    check("起きていなければ終了 1", rc == 1 and "動いていません" in out, (rc, out))
    w.start()
    rc, out = w.cli("status")
    check("動作中は終了 0・最後の巡からの秒数と pid", rc == 0 and re.search(r"動作中（最後の巡から \d+ 秒）", out) and str(w.p.pid) in out, (rc, out))
    second = spawn(["/usr/bin/python3", copy, "run", "--root", str(os.getpid())], env=w.env)
    until(lambda: second.poll() is not None)  # 終わるのを待ち続けない（二重に動ける退行で、テストごと固まる）
    eq("二重の run は終了 3", 3, second.poll())
    eq("後から来た方は記録に何も書かない", 1, len(w.rows("start")))
    replace(src)
    w.rounds()
    check("同じ中身で置き換えても続く", w.p.poll() is None)
    replace(src + "\n# v2\n")
    until(lambda: w.p.poll() is not None)
    eq("中身が変わると終了 0", (0, "updated"), (w.p.poll(), w.rows("stop")[-1]["reason"]))

    # 固まった見張り: pid の主は生きているが最後の巡が古い。見張りの引数を持ち、巡をしない身代わりで作る
    dummy = spawn([PY, "-c", "import time; time.sleep(20)", "heavy-watch.py"])
    beat = w.dir + "/state/beat"
    with open(beat, "w") as f:
        f.write(str(dummy.pid))
    os.utime(beat, (time.time() - 500,) * 2)
    rc, out = w.cli("status")
    check("固まっているときは終了 1・秒数つき", rc == 1 and "固まっている" in out and re.search(r"50\d 秒", out), (rc, out))
    with open(beat, "w") as f:
        f.write(str(os.getpid()))
    rc, out = w.cli("status")
    check("pid が別のプロセスに使われていれば、動いていない", rc == 1 and "動いていません" in out, (rc, out))
    eq("引数が違えば終了 2", [2] * 5, [w.cli(*a)[0] for a in ([], ["stop"], *(["summary", "--days", n] for n in ("x", "0", "3651")))])

    parent = spawn(["sleep", "2"])
    g = Watch("root", root=parent.pid).start()
    parent.wait()
    until(lambda: g.p.poll() is not None)
    eq("root が消えたら終わる", (0, "root"), (g.p.poll(), g.rows("stop")[-1]["reason"]))

    r = Watch("rotate", HEAVY_WATCH_LOG_MAX="600").start()
    for _ in range(8):
        for cmd in ("off", "on"):
            r.cli(cmd)
            until(lambda: r.rows() and r.rows()[-1]["ev"] == cmd)
    files = sorted(f for f in os.listdir(r.dir) if f.startswith("log"))
    check("上限を超えたら 1 世代だけずらす", files == ["log", "log.1"] and all(os.path.getsize(f"{r.dir}/{f}") < 900 for f in files), files)
    r.stop()

    bad = Watch("crash").start()
    bad.level("not-a-number s3cret")
    until(lambda: bad.p.poll() is not None)
    check("想定外は終了 5 と、型と行番号だけの理由", bad.p.poll() == 5 and re.fullmatch(r"ValueError L\d+", bad.rows("stop")[-1]["reason"]), bad.rows()[-1])


def t_alive():
    """1 時間ごとの行と、記録を書けないとき（AC-12）"""
    m = load()
    m.DISABLED, rows = WORK + "/none", []
    w = m.Watcher(os.getpid())
    w.write = lambda ev, durable=False, **f: rows.append((ev, f))
    w.round()
    eq("1 時間たつまでは出さない", [], [r for r in rows if r[0] == "alive"])
    w.alive["since"] -= 3600
    w.round(), w.round()
    alive = [f for ev, f in rows if ev == "alive"]
    check("1 時間たつと 1 行だけ、巡の数と割合の最小を残す", len(alive) == 1 and alive[0]["rounds"] == 2 and 1 <= alive[0]["level_min"] <= 100, rows)

    x = Watch("unwritable").start()
    os.unlink(x.log)
    os.mkdir(x.log)
    eq("終わるときに記録を書けなければ終了 5", 5, x.stop())
    rc, out = x.cli("run", "--root", str(os.getpid()))
    check("起動のときに書けなければ終了 5 と理由", rc == 5 and "起動できません" in out, (rc, out))


def t_overlap():
    """重なりの記録（AC-2・3・8・12）"""
    w = Watch("overlap").start()
    mock("tsrs", 2, "burn").wait()
    w.rounds()
    eq("1 本だけなら重なりは無い", [], w.rows("overlap"))
    # 親（pnpm build）と子（tsrs・tsc）は 1 本。監視・型検査を子に持たない lint・見張りのテストの木は数えない
    tree = WORK + "/test-heavy-watch.sh"
    with open(tree, "w") as f:
        f.write('(exec -a vitest "$1" "$2" 3 burn) & wait\n')
    with open(WORK + "/build", "w") as f:
        f.write('(exec -a tsrs "$1" "$2" 3 burn) & (exec -a tsc "$1" "$2" 3 burn) & wait\n')
    quiet = [named_shell("pnpm", "build"), mock("tsc", 3, "burn", "--watch"), mock("oxlint", 3, "burn"), spawn(["bash", tree, MOCK_PY, MOCK])]
    for p in quiet:
        p.wait()
    w.rounds()
    eq("親子の 1 本・監視・素の lint・見張りのテストの木では重ならない", [], w.rows("overlap"))

    secret = "s3cretVALUE"
    env = {"HEAVY_LOCK_DIR": WORK + "/locks", "HEAVY_LOCK_CONFIG_DIR": WORK + "/none", "SECRET_TOKEN": secret, "CLAUDE_CODE_SESSION_ID": "sess-123"}
    a = mock("tsrs", 8, "burn", f"--token={secret}", f"https://u:{secret}@h/", pre=["bash", LOCK], env=env, cwd=WORK)
    b = mock("vitest", 5, "burn", pre=["/usr/bin/timeout", "40"], env={"SECRET_TOKEN": secret})
    rows = w.wait("overlap")
    stopped = []
    while b.poll() is None or a.poll() is None:
        ps = subprocess.run(["ps", "-axo", "stat=,command="], stdout=subprocess.PIPE, universal_newlines=True).stdout
        stopped += [x for x in ps.splitlines() if MOCK in x and x.startswith("T")]
        time.sleep(0.3)
    end, outer = w.wait("overlap_end"), w.wait("outer_end")
    eq("重なりの始まりが 1 行", 1, len(w.rows("overlap")))
    jobs = {j["kind"]: j for j in rows[0]["jobs"]}
    eq("2 本の種類", ["test", "typecheck"], sorted(jobs))
    t, v = jobs["typecheck"], jobs["test"]
    eq("道具の名前", ("tsrs", "vitest"), (t["tool"], v["tool"]))
    eq("ロックの印", (True, False), (t["via_lock"], v["via_lock"]))
    eq("外側の上限", (None, {"kind": "timeout", "limit": 40}), (t["outer"], v["outer"]))
    check("起動元に先祖の名前・作業場所・セッション", "bash" in t["from"]["chain"] and t["from"]["cwd"] == WORK and t["from"]["session"] == "sess-123", t["from"])
    check("起動元に timeout が見える", "timeout" in v["from"]["chain"], v["from"])
    check("合計の MB は 2 本の和", rows[0]["total_mb"] == t["mb"] + v["mb"] and t["mb"] > 0, rows[0])
    eq("終わりが 1 行", 1, len(end))
    # 短い方の模擬は 5 秒。起動の差と巡の間隔の分だけ幅を持たせる
    check("重なった秒は短い方の長さ（5 秒前後）", 3 <= end[0]["sec"] <= 6.5, end[0])
    eq("最大の本数・種類の組・ロックの印ありの本数", (2, "test+typecheck", 1), (end[0]["max_n"], end[0]["kinds"], end[0]["via_lock"]))
    eq("外側の終わりが 1 行・上限", (1, "timeout", 40), (len(outer), outer[0]["outer"], outer[0]["limit"]))
    check("外側の実際の秒と、そのうち重なった秒", 4.5 <= outer[0]["sec"] <= 8 and 2.5 <= outer[0]["overlap_sec"] <= outer[0]["sec"], outer[0])
    eq("重ねた 2 つはどちらも終了 0", (0, 0), (a.returncode, b.returncode))
    eq("一度も停止中にならない", [], stopped)
    with open(w.log) as f:
        text = f.read() + w.cli("status")[1] + w.cli("summary")[1]
    check("引数・URL・環境変数の秘密が、記録にも表示にも出ない", "tsrs" in text and secret not in text and "SECRET_TOKEN" not in text)
    eq("記録の権限は 0600", 0o600, stat.S_IMODE(os.stat(w.log).st_mode))

    # 型検査を子に持つ lint は 1 本。起動から時間がたったシェルが exec で型検査に変わっても数える
    with open(WORK + "/oxlint-children", "w") as f:
        f.write('(exec -a tsrs-lint "$1" "$2" 9 burn) & wait\n')
    lint = named_shell("oxlint", "oxlint-children")
    late = spawn(["bash", "-c", 'sleep 2; exec -a tsc "$1" "$2" 3 burn', "_", MOCK_PY, MOCK])
    rows = w.wait("overlap", 2)
    eq("lint の親子は 1 本・後から exec した型検査も数える", ["lint:oxlint", "typecheck:tsc"], sorted(f"{j['kind']}:{j['tool']}" for j in rows[-1]["jobs"]))
    lint.wait(), late.wait()
    w.stop()


def t_idle():
    """休みの判定と、off・on（AC-4・10）"""
    w = Watch("idle", HEAVY_WATCH_IDLE_SEC="2").start()
    quiet = mock("vitest", 18, "burn", "quiet=8")
    time.sleep(3.5)
    busy = mock("tsrs", 15, "burn")
    until(lambda: w.rows("overlap"), 2)
    eq("CPU を使わないままのものは重なりに数えない", [], w.rows("overlap"))
    eq("使い始めたら数える", 1, len(w.wait("overlap")))
    eq("off は終了 0", 0, w.cli("off")[0])
    w.wait("off")
    end = w.rows("overlap_end")
    check("off で重なりが cut で閉じる", len(end) == 1 and end[0].get("cut") is True, end)
    n = len(w.rows())
    w.rounds(4)
    eq("休みの間は記録が増えない", n, len(w.rows()))
    check("休みの間も見張りは生きている", w.p.poll() is None)
    rc, out = w.cli("status")
    check("status に休みと出る（終了 0）", rc == 0 and "休み" in out, (rc, out))
    time.sleep(1.5)
    w.cli("on")
    resumed = time.monotonic()
    eq("on で戻り、新しい重なりとして数える", 2, len(w.wait("overlap", 2)))
    busy.wait()
    end = w.wait("overlap_end", 2)
    check("休んだ時間が秒に入らない", end[1]["sec"] <= time.monotonic() - resumed, end)
    quiet.wait()
    w.stop()


def t_big():
    """大きいプロセス（AC-5）"""
    w = Watch("big", HEAVY_WATCH_BIG_MB="150").start()
    small = mock("node", 3, "mb=20")
    large = mock("python3", 4, "mb=200")
    rows = w.wait("big")
    large.wait(), small.wait()
    end = w.wait("big_end")
    eq("超えた瞬間と終わりが 1 行ずつ", (1, 1), (len(w.rows("big")), len(end)))
    eq("スクリプト名と PID が残る", ("mock.py", large.pid), (rows[0]["script"], rows[0]["pid"]))
    check("起動元と大きさが残る", rows[0]["from"]["cwd"] == os.getcwd() and 150 <= rows[0]["mb"] <= end[0]["max_mb"] < 400, (rows, end))
    check("既定の線は 4096MB", "4096MB" in Watch("default").cli("status")[1])
    w.stop()


def t_low():
    """メモリが危ないときの記録と通知（AC-6・7）"""
    w = Watch("low").start()
    w.rounds()
    eq("普段は記録も通知も無い", ([], 0), (w.rows("low"), w.calls()))
    w.level("12 1")
    low = w.wait("low")
    eq("危ない水準が続くと記録が 1 行・通知は出し始め", (1, "started", 12), (len(low), low[0]["notify"], low[0]["level"]))
    check("上位のプロセスと名前ごとの合計が残る", low[0]["top"] and low[0]["top"][0]["mb"] >= low[0]["top"][-1]["mb"] and low[0]["by_name"], low[0])
    eq("通知の結果が残る", 0, w.wait("notify")[0]["rc"])
    w.rounds()
    eq("続いている間は増えない", (1, 1), (len(w.rows("low")), w.calls()))
    w.level("22 1")
    w.rounds()
    eq("20% と 25% の間では終わらない", [], w.rows("low_end"))
    w.level("40 1")
    eq("戻ると終わりが 1 行", 1, len(w.wait("low_end")))
    w.stop()
    w.level("60 4")
    w.start()
    low = w.wait("low", 2)
    eq("段階 4 だけでも危ない・起き直しても 10 分は通知しない", ("suppressed", 4, 1), (low[-1]["notify"], low[-1]["pressure"], w.calls()))
    eq("TERM で終了 0", 0, w.stop())
    check("終わるときは開いた行を閉じてから stop", [r["ev"] for r in w.rows()][-2:] == ["low_end", "stop"] and w.rows("low_end")[-1].get("cut") is True, w.rows()[-3:])

    w = Watch("low-slow", level="5 1")
    open(w.dir + "/slow", "w").close()
    w.start()
    w.wait("low")
    w.level("90 1")
    w.wait("low_end")
    w.level("5 1")
    eq("前の通知が終わっていなければ重ねない", "busy", w.wait("low", 2)[-1]["notify"])
    w.rounds()
    eq("通知が終わらなくても巡は続き、通知は 1 回だけ", (None, 1), (w.p.poll(), w.calls()))
    w.wait("notify")
    w.stop()

    w = Watch("low-fail", level="5 1")
    open(w.dir + "/broken", "w").close()
    w.start()
    eq("通知の失敗が残り、見張りは続く", (1, None), (w.wait("notify")[0]["rc"], w.p.poll()))
    w.stop()

    w = Watch("low-none", level="5 1")
    w.env["HEAVY_WATCH_OSASCRIPT"] = WORK + "/no-such"
    w.start()
    eq("通知の道具が無くても記録は残る", "failed", w.wait("low")[0]["notify"])
    w.rounds()
    check("通知の道具が無くても巡は続く", w.p.poll() is None)
    w.stop()


def t_parse_fail():
    """regression: 1 本の引数の解析の失敗で、巡全体を止めない"""
    m = load()
    try:
        i = m.Info(["   "])  # 表示名を空白で書き換えたプロセス。分けると 0 語になる
        eq("空白だけの表示名は道具なし・重い処理に数えない", ("", None), (i.tool, i.kind))
    except Exception as e:
        check("空白だけの表示名で例外を出さない", False, repr(e))
    # 自然には作れない解析の失敗を、目印の語のときだけ起こす。空と正常な引数は本物に委ねる
    words = m.words

    def failing(av):
        if "hw-parse-fail" in av:
            raise RuntimeError("解析の失敗の模擬")
        return words(av)
    bad, good = mock("vitest", 8, "hw-parse-fail"), mock("vitest", 8)
    w = m.Watcher(os.getpid())
    ready = until(lambda: all((m.args_env(p.pid)[0] or [""])[0] == "vitest" for p in (bad, good)))
    check("前提: 模擬の引数が読める", ready)
    m.words = failing
    try:
        procs = w.scan()
        eq("解析に失敗したものは重い処理に数えない", None, procs[bad.pid].info.kind if bad.pid in procs else "見えない")
        eq("後続の重い処理は読める", "test", procs[good.pid].info.kind if good.pid in procs else "見えない")
    except Exception as e:
        check("解析の失敗で scan が止まらない", False, repr(e))
    finally:
        m.words = words
    bad.wait()
    good.wait()


def t_outer_overlap():
    """regression: 外側の「重なった秒」に、重なりが終わった巡までの区間が入る"""

    class J:  # 重い処理 1 本の偽物。track_overlap・track_outer が読む属性だけを持つ
        def __init__(self, outer):
            self.outer, self.kind, self.mb, self.via_lock = outer, "test", 100, False

        def row(self):
            return {"kind": self.kind}

    class P:
        def __init__(self, key):
            self.key = key

    def run(case):
        m = load()
        rows = []
        w = m.Watcher(None)
        w.write = lambda ev, durable=False, **f: rows.append(dict(f, ev=ev))
        base = time.monotonic() - 100
        x = {"kind": "timeout", "limit": 60, "start": 0, "key": (9001, 1.0)}
        alive = {9001: P((9001, 1.0))}

        def step(sec, jobs, procs):  # round() と同じ順で呼ぶ
            w.track_overlap(jobs, None, base + sec)
            w.track_outer(jobs, procs, base + sec)
            w.last = base + sec
        a, b, plain = J(x), J(x), J(None)
        if case == "解消":
            step(0, [a, b], alive), step(2, [a, b], alive), step(4, [a], alive), step(6, [], {})
        elif case == "外側の処理が先に終わる":
            step(0, [a, plain], alive), step(2, [a, plain], alive), step(4, [plain], {})
        else:
            step(0, [a, plain], alive), step(2, [a, plain], alive)
            w.close_all()
        get = lambda ev, k: [r[k] for r in rows if r["ev"] == ev]
        return get("overlap_end", "sec"), get("outer_end", "overlap_sec")
    eq("2 本 → 2 本 → 1 本で解消: 重なった秒は重なりと同じ", ([4.0], [4.0]), run("解消"))
    eq("外側に包まれた処理が先に終わっても、最後の区間が入る", ([4.0], [4.0]), run("外側の処理が先に終わる"))
    (sec,), (outer,) = run("途中で閉じる")
    check("途中で閉じても、閉じた時刻までの区間が入る", sec >= 99 and abs(sec - outer) <= 0.2, (sec, outer))


def t_notify_mark():
    """regression: 通知の印を読めない・書けないときも、通知と記録を続ける"""
    m = load()
    m.OSASCRIPT = "/usr/bin/true"
    low = {"level": 15, "n": 0, "by_name": []}
    m.NOTIFIED = WORK + "/no-such-dir/notified"
    w = m.Watcher(None)
    try:
        eq("印を書けなくても通知は出す", "started", w.notify(low))
    except Exception as e:
        check("印を書けなくても例外を出さない", False, repr(e))
    if w.child:
        w.child.wait()
    m.NOTIFIED = WORK + "/loop-notified"
    os.symlink(m.NOTIFIED, m.NOTIFIED)  # 自分を指す（読むと ELOOP）
    rows = []
    w = m.Watcher(None)
    w.write = lambda ev, durable=False, **f: rows.append((ev, f.get("notify")))
    try:
        for _ in range(2):
            w.memory((15, 1), [], [])
        eq("印を読めなければ間引かずに通知し、危ない瞬間を残す", [("low", "started")], rows)
    except Exception as e:
        check("印を読めなくても例外を出さない", False, repr(e))
    if w.child:
        w.child.wait()


def t_status_race():
    """regression: status が beat を読んだ直後に消えても、落ちずに「動いていない」と返す"""
    m = load()
    os.makedirs(WORK + "/race")
    m.BEAT = WORK + "/race/beat"
    p = spawn([MOCK_PY, MOCK, "4", "/x/heavy-watch.py"])  # 引数の名前の照合を通る模擬
    check("前提: 模擬の引数が読める", until(lambda: "/x/heavy-watch.py" in (m.args_env(p.pid)[0] or [])))
    with open(m.BEAT, "w") as f:
        f.write(str(p.pid))
    with contextlib.redirect_stdout(open(os.devnull, "w")):
        eq("前提: 差し替える前は動作中と読む", 0, m.status())
    stat = m.os.stat

    def gone(path, *a, **k):
        if path == m.BEAT:
            raise FileNotFoundError(path)
        return stat(path, *a, **k)
    m.os.stat = gone
    try:
        with contextlib.redirect_stdout(open(os.devnull, "w")):
            eq("beat が消えたら動いていない（終了 1）", 1, m.status())
    except Exception as e:
        check("beat が消えても例外を出さない", False, repr(e))
    finally:
        m.os.stat = stat
    p.wait()


def t_checks_dir():
    """PR のローカル検査の設定の置き場所を hook と同じ順で決める"""
    keys = ("HEAVY_WATCH_CHECKS_DIR", "PR_LOCAL_CHECKS_CONFIG_DIR", "XDG_CONFIG_HOME")
    code = ("import importlib.util, sys\nspec = importlib.util.spec_from_file_location('h', sys.argv[1])\n"
            "m = importlib.util.module_from_spec(spec)\nspec.loader.exec_module(m)\nprint(m.CHECKS_DIR)")

    def got(**env):
        base = {k: v for k, v in os.environ.items() if k not in keys}
        r = subprocess.run([PY, "-c", code, HW], env=dict(base, **env), stdout=subprocess.PIPE, universal_newlines=True)
        return r.stdout.strip()
    tail = "/gamonges-prompt/pr-local-checks"
    eq("PR_LOCAL_CHECKS_CONFIG_DIR があればそれ", "/p", got(PR_LOCAL_CHECKS_CONFIG_DIR="/p"))
    eq("無ければ XDG_CONFIG_HOME の下", "/x" + tail, got(XDG_CONFIG_HOME="/x"))
    eq("空文字は無いのと同じ", os.path.expanduser("~") + "/.config" + tail,
       got(PR_LOCAL_CHECKS_CONFIG_DIR="", XDG_CONFIG_HOME="", HEAVY_WATCH_CHECKS_DIR=""))
    eq("HEAVY_WATCH_CHECKS_DIR が最優先", "/h", got(HEAVY_WATCH_CHECKS_DIR="/h", PR_LOCAL_CHECKS_CONFIG_DIR="/p"))
    eq("PR_LOCAL_CHECKS_CONFIG_DIR は XDG_CONFIG_HOME より先", "/p", got(PR_LOCAL_CHECKS_CONFIG_DIR="/p", XDG_CONFIG_HOME="/x"))


try:
    only = os.environ.get("ONLY")
    for f in (t_kinds, t_outer, t_names, t_no_signal, t_low_rounds, t_summary, t_status, t_alive, t_overlap, t_idle, t_big, t_low,
              t_parse_fail, t_outer_overlap, t_notify_mark, t_status_race, t_checks_dir):
        if only and f.__name__ not in only.split(","):
            continue
        print(f"\n== {f.__doc__}", flush=True)
        try:
            f()
        except Exception:
            check(f"{f.__name__}: 最後まで流れる", False, traceback.format_exc()[-800:])
finally:
    for p in started:  # 自分が起こして控えたものだけを片づける
        with contextlib.suppress(Exception):
            if p.poll() is None:
                p.terminate()
            p.wait(timeout=20)
    shutil.rmtree(WORK, ignore_errors=True)
print(f"\n{counts['pass']} passed / {counts['fail']} failed")
sys.exit(1 if counts["fail"] else 0)
PY
