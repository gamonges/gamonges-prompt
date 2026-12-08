#!/usr/bin/env python3
"""STG 検証の前に、組織・権限・所属・合成データ・配備を読みだけで 1 つの表に出す CLI（preflight）。

    stg-preflight.py --product <owner/repo> --checks <checks.ini> --org <組織 ID> [--org …]
                     [--out <path>] [--timeout 30] [--dry-run] [--gateway http://127.0.0.1:18765/mcp]

Redash はローカルの gateway（MCP。鍵は gateway が持ち、このスクリプトは鍵を持たない）に話し、
確かめごとの保存済みクエリ（名前が `[preflight] …`。SQL の {org}・{email} は Redash のパラメータ）を
組織ごとに直列で実行する。配備は conf の経路ごとに `gh run list` で読む。設定・データは変えない
（Redash に保存済みクエリ（draft）を作るだけ。既存の同名のクエリは、一覧に載る SQL と data source が
今のものと一致するときだけ使い回し、違えば新しく作る）。

設定は 2 層（固有の値は repo の外に置く）:
  - 製品の conf: ${STG_PREFLIGHT_CONFIG_DIR:-${XDG_CONFIG_HOME:-~/.config}/gamonges-prompt/stg-preflight}/<owner>__<repo>.conf
    KEY=VALUE（source せず既知のキーだけ読む）。キー: REDASH_DATA_SOURCE・ALLOW_DATA_SOURCES（許可する
    data source の番号。無い・空は拒否）・APPROVED_ORGS・DEPLOY_TARGETS（<owner/repo>:<workflow>:<branch>
    のカンマ区切り）・VERIFIER_EMAIL・COMMON_CHECKS（共通の checks.ini のパス）
  - 検証ごとの checks.ini（--checks）: [check:<名>] に label・point（任意）・sql・expect（==0・>=1 など）・
    scope（org か global。既定 org）。sql は列 n の集計で、複数行でよい（`--` のコメントは行の終わりまで。改行は保たれ、検査した本文がそのまま送られる）
書式の見本は repo の shared/scripts/stg-preflight.example/（install 先には入らない）。

読みだけの守りは 3 重: (1) SQL の字句の検査（読みでない文・副作用のある関数は投げる前に拒否）
(2) data source の許可の一覧 (3) 最初に固定の確かめで接続が読み取り専用であることを確かめる。

配備の行: 進行中の run はブランチ・直近の件数で絞らずに数える（手動の配備の対象環境は workflow の入力で決まり、
ブランチでは識別できない。別の環境向けでも安全側の NG）。branch（第 3 項）は最新の成功 SHA の取得にだけ使う。

ジョブの終了を確かめられない失敗（execute の送信後の切断・本文が壊れた・時間切れの語の error）の後は、先行のジョブが
共有の Redash に残っているかもしれないので、後続を投げず `ERR（先行のクエリが残る）` で止める（時間切れそのもののセルは `ERR（期限）`）。DB のエラーで返った失敗は
そのセルだけ ERR で続ける。coordinator が先行のクエリの終了を確かめるまで流し直さない。

表のセルの語: OK / NG（値が期待に合わない・進行中の配備など）/ ERR（読めなかった）/ 要確認（承認外の組織・
ブラウザの接続・成功 run なし・DEPLOY_TARGETS が無い。人が確かめる）。

終了コード: 0 NG・ERR が無い（要確認の行は残りうる。rc に数えない）/ 1 NG・ERR あり /
2 引数・設定・SQL の不正（要求は 1 本も投げない。先頭の語で直す人が分かれる: 引数: は checks.ini・引数・SQL の誤りで
worker が直す。設定: は conf と conf が指す共通の checks の誤りで coordinator が直す）/ 4 前提（gateway が応答しない・conf が無い・
checks.ini を読めない・--out に書けない。NG・ERR があるときは rc=1 を優先し、書けなかったことは stderr に出す）/ 5 想定外。理由は stderr に 1 行で、先頭に固定の語
（引数: / 設定: / 前提: / 想定外:）を置く。

/usr/bin/python3（3.9）でも動かす。標準ライブラリだけを使う。
"""

import argparse
import configparser
import hashlib
import http.client
import json
import math
import os
import re
import socket
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request

DEFAULT_GATEWAY = "http://127.0.0.1:18765/mcp"
LOCAL_HOSTS = ("127.0.0.1", "localhost")
CONF_KEYS = (
    "REDASH_DATA_SOURCE", "ALLOW_DATA_SOURCES", "APPROVED_ORGS",
    "DEPLOY_TARGETS", "VERIFIER_EMAIL", "COMMON_CHECKS",
)
BUSY_ORDER = ("requested", "pending", "waiting", "queued", "in_progress")   # run が進む向きの順
BUSY = BUSY_ORDER
LIST_CAP = 100
# gateway の error の本文がジョブの時間切れ・未完了を言うときの語。実物の文言は未確認で、合わない言い方は取りこぼす
# （STG の実走で確かめて足す）。DB 側が取り消した statement timeout にも当たるが、止めすぎ（安全側）として許す
UNFINISHED_RE = re.compile(r"time(d)?[ -]?out|did not (finish|complete)|still (running|pending)|タイムアウト|期限", re.I)
ID_RE = re.compile(r"[A-Za-z0-9_-]+")
EMAIL_RE = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}")
EXPECT_RE = re.compile(r"^(==|!=|>=|<=|>|<)\s*(-?\d+)$")
PLACEHOLDER_RE = re.compile(r"\{[^{}]*\}")

# 読み取り専用の確かめ（固定）。has_table_privilege はロール経由の権限も数える
READONLY_SQL = (
    "SELECT (SELECT rolsuper FROM pg_roles WHERE rolname = current_user) AS su, "
    "current_setting('transaction_read_only') AS ro, "
    "(SELECT count(*) FROM pg_tables WHERE schemaname NOT IN ('pg_catalog','information_schema') "
    "AND has_table_privilege(current_user, format('%I.%I', schemaname, tablename), "
    "'INSERT,UPDATE,DELETE,TRUNCATE')) AS w"
)

FORBIDDEN_WORDS = (
    "INSERT", "UPDATE", "DELETE", "MERGE", "CREATE", "ALTER", "DROP", "TRUNCATE", "GRANT", "REVOKE",
    "COPY", "CALL", "DO", "VACUUM", "ANALYZE", "LOCK", "SET", "RESET", "REFRESH", "INTO", "RECURSIVE",
)
FORBIDDEN_WORD_RE = re.compile(r"\b(" + "|".join(FORBIDDEN_WORDS) + r")\b", re.I)
FORBIDDEN_LOCK_RE = re.compile(r"\bFOR\s+(NO\s+KEY\s+UPDATE|KEY\s+SHARE|UPDATE|SHARE)\b", re.I)
# 拒否リストは網羅ではない。関数の許可リストへ寄せるかは別の判断（checks.ini の書き手の自由度とのトレードオフ）
FORBIDDEN_FUNC_RE = re.compile(
    r"\b(pg_terminate_backend|pg_cancel_backend|set_config|nextval|setval|pg_(try_)?advisory\w*|dblink\w*|lo_\w*"
    r"|pg_sleep\w*|pg_notify|pg_read\w*|pg_ls_\w*|pg_stat_file|pg_stat_reset\w*|pg_logical\w*|txid_current\w*"
    # 文字列を SQL として実行する関数（リテラルの中身は検査しないのですり抜ける）と、状態を変える運用系の関数
    r"|(query|cursor|table|schema|database)_to_xml\w*|ts_stat"
    r"|pg_(reload_conf|rotate_logfile|switch_\w+|promote|export_snapshot|stat_statements_reset)"
    r"|pg_(create|drop|clear|restore)_\w*|pg_replication_(origin|slot_advance)\w*|pg_copy_\w*_replication_slot"
    r"|pg_wal_replay_\w*|pg_(backup|start_backup|stop_backup)\w*|pg_file_\w*)\b", re.I)


class Fail(Exception):
    def __init__(self, rc, msg):
        super().__init__(msg)
        self.rc = rc
        self.msg = msg


class QueryTimeout(Exception):
    pass


class QueryError(Exception):
    """表に出す理由（msg）と、stderr にだけ出す詳細（detail）。DB のエラー本文は値を含みうるので表に出さない。

    unfinished は「ジョブの終了を確かめられなかった」印。立てた失敗の後は、先行のジョブが共有の Redash に
    残っているかもしれないので、後続のクエリを投げない（QueryTimeout と同じ扱い）"""

    def __init__(self, msg, detail=None, unfinished=False):
        super().__init__(msg)
        self.detail = detail
        self.unfinished = unfinished


# ---------------------------------------------------------------- 設定

def config_dir():
    base = os.environ.get("STG_PREFLIGHT_CONFIG_DIR")
    if base:
        return base
    xdg = os.environ.get("XDG_CONFIG_HOME") or os.path.join(os.path.expanduser("~"), ".config")
    return os.path.join(xdg, "gamonges-prompt", "stg-preflight")


def read_conf(path):
    """KEY=VALUE を読む。既知のキーだけ採り、source はしない。値の先頭の ~ は展開する"""
    conf = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.rstrip("\r\n")
            if "=" not in line:
                continue
            key, value = line.split("=", 1)
            key = key.strip()
            if not key or key.startswith("#") or key not in CONF_KEYS:
                continue
            value = re.split(r"\s#", value, maxsplit=1)[0].strip()
            conf[key] = value
    return conf


def csv(value):
    return [v.strip() for v in (value or "").split(",") if v.strip()]


# ---------------------------------------------------------------- SQL の字句の検査

def strip_literals(sql):
    """文字列リテラル・引用識別子・コメントを空にする。ドル引用符は本文を隠せるので拒否（Fail 2）"""
    if re.search(r"\$(?!\d)", sql):
        raise Fail(2, "引数: SQL にドル引用符（$ の直後が数字でない形）がある（本文を隠せるので使えない）")
    if "\\" in sql:
        raise Fail(2, "引数: SQL にバックスラッシュがある（文字列の境界の解釈が分かれるので使えない）")
    out, i, n = [], 0, len(sql)
    while i < n:
        c = sql[i]
        if sql.startswith("--", i):
            j = sql.find("\n", i)
            i = n if j < 0 else j
        elif sql.startswith("/*", i):
            j = sql.find("*/", i + 2)
            i = n if j < 0 else j + 2
            out.append(" ")
        elif c in ("'", '"'):
            prev = sql[max(0, i - 2):i]
            if (c == "'" and re.search(r"(?<![A-Za-z0-9_])[eE]$", prev)) or prev.lower().endswith("u&"):
                raise Fail(2, "引数: SQL に E'…'・U&'…' の形がある（脱出の解釈が分かれるので使えない）")
            j = i + 1
            while j < n:
                if sql[j] == c:
                    if j + 1 < n and sql[j + 1] == c:
                        j += 2
                        continue
                    break
                j += 1
            # 引用識別子は中身を残して検査する（"nextval"(…) のように関数名を隠せるため）。文字列は空にする
            out.append(c + c if c == "'" else " " + sql[i + 1:j] + " ")
            i = j + 1
        else:
            out.append(c)
            i += 1
    return "".join(out)


def check_read_only(name, sql):
    """読みでない SQL を投げる前に拒否する。列名・別名との誤検知は安全側として許す"""
    if re.search(r"[\x00-\x08\x0b-\x1f\x7f]", sql):
        raise Fail(2, "引数: check %s の SQL に制御文字がある（行コメントの終わりの解釈が分かれるので使えない）" % name)
    try:
        bare = strip_literals(sql)
    except Fail as e:
        raise Fail(2, "%s（check: %s）" % (e.msg, name))
    bare = bare.strip()
    if bare.endswith(";"):
        bare = bare[:-1].rstrip()
    head = re.match(r"\s*([A-Za-z]+)", bare)
    if not head or head.group(1).upper() not in ("SELECT", "WITH"):
        raise Fail(2, "引数: check %s の SQL は SELECT か WITH で始める" % name)
    if ";" in bare:
        raise Fail(2, "引数: check %s の SQL の文の途中に ; がある（位置 %d）" % (name, bare.index(";")))
    for rx in (FORBIDDEN_LOCK_RE, FORBIDDEN_WORD_RE, FORBIDDEN_FUNC_RE):
        m = rx.search(bare)
        if m:
            raise Fail(2, "引数: check %s の SQL に読みでない語 %s がある（位置 %d）" % (
                name, re.sub(r"\s+", " ", m.group(0).upper()) if rx is FORBIDDEN_LOCK_RE else m.group(0),
                m.start()))
    if re.search(r"[{}]", bare):
        raise Fail(2, "引数: check %s の置換子は文字列リテラルの中に '{org}' の形で書く" % name)
    # 置換子は文字列リテラルの中に書くので、リテラルを残した SQL（コメントだけ除く）で見る
    for m in PLACEHOLDER_RE.finditer(sql):
        if m.group(0) not in ("{org}", "{email}"):
            raise Fail(2, "引数: check %s の SQL の置換子 %s は使えない（{org}・{email} だけ）" % (name, m.group(0)))
    if re.search(r"[{}]", PLACEHOLDER_RE.sub("", sql)) or "{{" in sql:
        raise Fail(2, "引数: check %s の SQL に { か } がある（置換子は {org}・{email} だけ）" % name)


def load_checks(files):
    """files は (path, source) の並び。source は conf の COMMON_CHECKS が指す "common"（conf 側＝coordinator が直す）か
    "args"（--checks＝worker が直す）。入力元で rc=2 の先頭語を分ける（設定: / 引数:）"""
    checks = []
    seen = set()
    for path, source in files:
        lead = "設定:" if source == "common" else "引数:"
        cp = configparser.RawConfigParser()
        cp.optionxform = str
        try:
            with open(path, encoding="utf-8") as f:
                cp.read_file(f)
        except (OSError, configparser.Error, UnicodeDecodeError) as e:
            raise Fail(4 if isinstance(e, OSError) else 2, "%s checks を読めない（%s）: %s" % (
                "前提:" if isinstance(e, OSError) else lead, path, e))
        found = 0
        for sec in cp.sections():
            if not sec.startswith("check:"):
                raise Fail(2, "%s %s に未知のセクション [%s] がある（[check:<名>] の綴りを確かめる）" % (lead, path, sec))
        for sec in cp.sections():
            found += 1
            name = sec[len("check:"):]
            if name in seen:
                raise Fail(2, "%s check %s が重複している（%s）" % (lead, name, path))
            seen.add(name)
            g = lambda k, d=None: cp.get(sec, k, fallback=d)  # noqa: E731
            sql = (g("sql") or "").strip()
            expect = (g("expect") or "").strip()
            scope = (g("scope", "org") or "org").strip()
            if not sql or not expect:
                raise Fail(2, "%s check %s に sql・expect が要る（%s）" % (lead, name, path))
            if scope not in ("org", "global"):
                raise Fail(2, "%s check %s の scope は org か global（%s）" % (lead, name, path))
            m = EXPECT_RE.match(expect)
            if not m:
                raise Fail(2, "%s check %s の expect の形が違う（%s。==0・>=1 など。%s）" % (lead, name, expect, path))
            try:
                check_read_only(name, sql)
            except Fail as e:
                raise Fail(e.rc, e.msg.replace("引数:", lead, 1) + "（%s）" % path)
            if scope == "global" and "{org}" in sql:
                raise Fail(2, "%s check %s は scope = global なのに {org} を使っている（%s）" % (lead, name, path))
            checks.append({
                "name": name, "label": (g("label") or name).strip(), "point": (g("point") or "—").strip(),
                "sql": sql, "op": m.group(1), "num": int(m.group(2)), "scope": scope,
            })
        if not found:
            raise Fail(2, "%s %s に [check:<名>] が 1 つも無い（綴りを確かめる）" % (lead, path))
    return checks


def holds(op, value, num):
    return {"==": value == num, "!=": value != num, ">=": value >= num,
            "<=": value <= num, ">": value > num, "<": value < num}[op]


# ---------------------------------------------------------------- gateway（MCP）

# 環境変数・システムのプロキシを使わない（ローカルの gateway への POST を外へ出さない）
OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))


class Gateway:
    def __init__(self, url, timeout):
        self.url = url
        self.timeout = timeout
        self.session = None
        self.next_id = 0

    def _post(self, body, expect_reply=True):
        self.next_id += 1
        body = dict(body)
        if expect_reply:
            body["id"] = self.next_id
        headers = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream"}
        if self.session:
            headers["Mcp-Session-Id"] = self.session
        req = urllib.request.Request(self.url, data=json.dumps(body).encode("utf-8"), headers=headers, method="POST")
        try:
            with OPENER.open(req, timeout=self.timeout) as res:
                sid = res.headers.get("Mcp-Session-Id")
                if sid:
                    self.session = sid
                raw = res.read().decode("utf-8", "replace")
        except (socket.timeout, TimeoutError):
            raise QueryTimeout()
        except urllib.error.URLError as e:
            if isinstance(e.reason, (socket.timeout, TimeoutError)):
                raise QueryTimeout()
            raise
        if not expect_reply:
            return None
        return parse_reply(raw, self.next_id)

    def initialize(self):
        res = self._post({"jsonrpc": "2.0", "method": "initialize", "params": {
            "protocolVersion": "2025-06-18", "capabilities": {},
            "clientInfo": {"name": "stg-preflight", "version": "1"}}})
        if not isinstance(res, dict) or "serverInfo" not in (res.get("result") or {}):
            raise ValueError("serverInfo が無い")
        try:
            self._post({"jsonrpc": "2.0", "method": "notifications/initialized"}, expect_reply=False)
        except Exception:
            pass

    def call(self, tool, arguments):
        """tools/call の結果の本文（text を JSON として読んだもの）を返す。error は QueryError"""
        res = self._post({"jsonrpc": "2.0", "method": "tools/call", "params": {"name": tool, "arguments": arguments}})
        if not isinstance(res, dict):
            raise QueryError("応答の形が違う")
        if "error" in res:
            err = res["error"]
            body = err.get("message", "") if isinstance(err, dict) else err
            raise QueryError("gateway の error", short(body, 200), unfinished=bool(UNFINISHED_RE.search(str(body))))
        result = res.get("result") or {}
        content = result.get("content") or []
        text = content[0].get("text", "") if content and isinstance(content[0], dict) else ""
        if result.get("isError"):
            raise QueryError("tool の error", short(text, 200), unfinished=bool(UNFINISHED_RE.search(text)))
        try:
            return json.loads(text)
        except ValueError:
            raise QueryError("応答の本文が JSON でない", unfinished=True)


def short(s, n=60):
    s = " ".join(str(s).split())
    return s[:n]


def parse_reply(raw, want_id):
    """text/event-stream の data: 行（または素の JSON）から JSON-RPC の応答を取る"""
    candidates = []
    for line in raw.splitlines():
        if line.startswith("data:"):
            candidates.append(line[5:].strip())
    if not candidates:
        candidates = [raw.strip()]
    for c in candidates:
        try:
            obj = json.loads(c)
        except ValueError:
            continue
        if isinstance(obj, dict) and obj.get("id") == want_id:
            return obj
    return None


# ---------------------------------------------------------------- 保存済みクエリ

class Saved:
    """確かめごとに保存済みクエリを 1 本用意する（同じ名前があれば使い回し、SQL が変われば hash で新しくなる）"""

    def __init__(self, gw, product, data_source):
        self.gw, self.product, self.ds = gw, product, data_source
        self.ids = {}
        self.existing = None

    def _existing(self):
        if self.existing is None:
            self.existing = {}
            try:
                data = self.gw.call("list_redash_queries", {})
            except QueryTimeout:
                raise
            except Exception as e:
                print("詳細: list_redash_queries が失敗した（既存の保存済みクエリを使い回さず作り直す）: %s" % short(
                    getattr(e, "detail", None) or e), file=sys.stderr)
                data = []
            items = data.get("results") if isinstance(data, dict) else data
            if not isinstance(items, list):
                print("詳細: list_redash_queries の応答の形が違う（既存の保存済みクエリを使い回さず作り直す）", file=sys.stderr)
                items = []
            for it in items:
                if isinstance(it, dict) and "name" in it and "id" in it:
                    self.existing[it["name"]] = it
        return self.existing

    def ensure(self, label, sql):
        param_sql = sql.replace("{org}", "{{org}}").replace("{email}", "{{email}}")
        digest = hashlib.sha1(param_sql.encode("utf-8")).hexdigest()[:8]
        name = "[preflight] %s %s %s" % (self.product, label, digest)
        if name in self.ids:
            return self.ids[name]
        found = self._existing().get(name)
        # 名前だけでは使い回さない。一覧に SQL と data source が載っていて、どちらも今のものと一致するものだけ。
        # 一覧に data_source_id が無い・違うものは別の data source を指しうる（実行は保存済みクエリの ID だけを渡し、
        # 許可の一覧は作るときにしか効かない）ので、使い回さず作り直す
        qid = None
        reason = None
        if found:
            if found.get("query") != param_sql:
                reason = "SQL が一覧と違う"
            elif found.get("data_source_id") is None:
                reason = "data_source_id が一覧に無い"
            elif str(found["data_source_id"]) != str(self.ds):
                reason = "data_source_id が一覧と違う"
            else:
                qid = found["id"]
        if reason:
            print("詳細: %s: 同名の保存済みクエリを使い回さず作り直す（理由: %s）" % (label, reason), file=sys.stderr)
        if qid is None:
            try:
                data = self.gw.call("create_redash_query", {"name": name, "query": param_sql, "data_source_id": self.ds})
            except QueryError as e:
                e.unfinished = False   # 保存済みクエリの作成はジョブを残さない
                raise
            qid = data.get("id") if isinstance(data, dict) else None
            if qid is None:
                raise QueryError("保存済みクエリの ID が返らない")
        self.ids[name] = qid
        return qid

    def run(self, label, sql, params):
        qid = self.ensure(label, sql)
        args = {"query_id": qid}
        if params:
            args["parameters"] = params
        try:
            data = self.gw.call("execute_redash_query", args)
        except (OSError, http.client.HTTPException) as e:
            # 送信後の切断は、ジョブが終わったか分からない
            raise QueryError("通信が切れた（%s）" % short(e), unfinished=True)
        except QueryError as e:
            if str(e) == "応答の形が違う":
                e.unfinished = True   # 送信の後に返事の形が崩れたら、ジョブの終わりを確かめられない
            raise
        try:
            rows = data["query_result"]["data"]["rows"]
        except (KeyError, TypeError):
            # 結果ではなくジョブの状態が返ったときなど。ジョブの終わりを確かめられない
            raise QueryError("結果の形が違う", unfinished=True)
        if not rows:
            raise QueryError("行なし")
        if len(rows) != 1:
            raise QueryError("複数行（%d）" % len(rows))
        return rows[0]


# ---------------------------------------------------------------- 配備

class GhError(Exception):
    """gh を読めなかった理由（表のセルに出す短い語）"""


def gh_list(repo, workflow, extra, fields):
    try:
        p = subprocess.run(
            ["gh", "run", "list", "--repo", repo, "--workflow", workflow] + extra + ["--json", fields],
            capture_output=True, text=True, timeout=30)
    except FileNotFoundError:
        raise GhError("gh が無い")
    except subprocess.TimeoutExpired:
        raise GhError("gh 期限")
    if p.returncode != 0:
        raise GhError("gh 失敗")
    try:
        runs = json.loads(p.stdout)
        if not isinstance(runs, list) or not all(isinstance(r, dict) for r in runs):
            raise TypeError("run の一覧でない")
    except (ValueError, TypeError):
        raise GhError("gh の出力の形")
    return runs


def deploy_cell(target):
    """配備の経路の行。進行中の run を、ブランチでも直近の件数でも絞らずに数える。

    手動の配備は対象の環境を workflow の入力で選ぶので、ブランチでは識別できない。同じ workflow の進行中の run は、
    別の環境へのものでも安全側（NG）に倒す。進行中の状態は run が進む向き（BUSY_ORDER）に、状態ごとに照会する。
    早い状態から先に読めば、照会の間に先の状態へ進んだ run も後の照会で見える。最後に状態を絞らない一覧でも
    数える（二重の守り。履歴の長い workflow は 100 件を超えるので、この一覧の件数の上限は NG にしない）。
    branch（第 3 項）は最新の成功 SHA の取得にだけ使う。
    """
    repo, workflow, branch = target
    busy_ids = set()
    capped = None
    err = None
    success = None
    fields = "databaseId,status,conclusion,headSha"
    try:
        for st in BUSY_ORDER:
            runs = gh_list(repo, workflow, ["--status", st, "--limit", str(LIST_CAP)], fields)
            busy_ids.update(r.get("databaseId") for r in runs if r.get("status") in BUSY)
            if len(runs) >= LIST_CAP and capped is None:
                capped = st
        for r in gh_list(repo, workflow, ["--limit", str(LIST_CAP)], fields):
            if r.get("status") in BUSY:
                busy_ids.add(r.get("databaseId"))
        if not busy_ids and capped is None:
            found = gh_list(repo, workflow, ["--branch", branch, "--status", "success", "--limit", "1"],
                            "databaseId,headSha")
            success = found[0] if found else None
    except GhError as e:
        err = str(e)
    if capped is not None:
        return "NG（進行中の照会が %d 件に達した（状態 %s）・数え切れない・投入しない）" % (LIST_CAP, capped)
    if busy_ids:
        return "NG（進行中 %d・投入しない）" % len(busy_ids)
    if err:
        return "ERR（%s）" % err
    if success is None:
        return "要確認（成功 run なし）"
    return "OK（最新の成功 run の SHA %s・進行中なし）" % str(success.get("headSha", ""))[:7]


# ---------------------------------------------------------------- 表

def note_detail(name, exc):
    detail = getattr(exc, "detail", None)
    if detail:
        print("詳細: %s: %s" % (name, detail), file=sys.stderr)


def cell_state(cell):
    for s in ("OK", "NG", "ERR", "要確認"):
        if cell.startswith(s):
            return s
    return ""


def render(orgs, rows):
    head = ["確かめ", "問い"] + orgs
    lines = ["| " + " | ".join(head) + " |", "|" + "---|" * len(head)]
    for label, point, cells in rows:
        cells = list(cells) + [""] * (len(orgs) - len(cells))
        lines.append("| " + " | ".join(c.replace("|", "/") for c in [label, point] + cells) + " |")
    issues = []
    for label, _p, cells in rows:
        for i, c in enumerate(cells):
            if cell_state(c) in ("NG", "ERR", "要確認"):
                issues.append("- %s（%s）: %s" % (label, orgs[i] if len(cells) == len(orgs) else "組織なし", c))
    lines.append("")
    lines.append("NG・ERR・要確認:" if issues else "NG・ERR・要確認: なし")
    lines.extend(issues)
    return "\n".join(lines) + "\n"


# ---------------------------------------------------------------- 本体

class _Parser(argparse.ArgumentParser):
    """引数の誤りで usage を stderr の先頭に出さない（stderr の先頭の固定の語で、worker が枝を分けるため）"""

    def error(self, message):
        raise Fail(2, "引数: %s（--help を見る）" % message)


def parse_args(argv):
    ap = _Parser(
        prog="stg-preflight.py",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        description="STG 検証の前に、組織・権限・所属・合成データ・配備を読みだけで 1 表に出す。\n"
                    "conf・checks.ini の書式の見本（install 先には入らない）:\n"
                    "  shared/scripts/stg-preflight.example/",
    )
    ap.add_argument("--product", required=True, help="owner/repo（conf のファイル名に使う）")
    ap.add_argument("--checks", help="検証ごとの checks.ini")
    ap.add_argument("--org", action="append", default=[], help="候補の組織 ID（繰り返せる）")
    ap.add_argument("--out", help="表をこのファイルにも書く")
    ap.add_argument("--timeout", type=float, default=30.0, help="1 本のクエリの期限（秒）")
    ap.add_argument("--dry-run", action="store_true", help="要求を投げず、置換後の SQL と検査の結果だけを出す")
    ap.add_argument("--gateway", default=DEFAULT_GATEWAY)
    return ap.parse_args(argv)


def main(argv):
    a = parse_args(argv)
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", a.product):
        raise Fail(2, "引数: --product は owner/repo の形")
    if not a.org:
        raise Fail(2, "引数: --org が 1 つ以上要る")
    if not a.checks:
        raise Fail(2, "引数: --checks が要る")
    for o in a.org:
        if not ID_RE.fullmatch(o):
            raise Fail(2, "引数: 組織 ID の形が違う（英数字と - _ だけ）")
    if not math.isfinite(a.timeout) or a.timeout <= 0:
        raise Fail(2, "引数: --timeout は正の数")
    host = urllib.parse.urlparse(a.gateway).hostname
    if host not in LOCAL_HOSTS:
        raise Fail(2, "引数: gateway はローカル（127.0.0.1・localhost）だけ")

    conf_path = os.path.join(config_dir(), a.product.replace("/", "__") + ".conf")
    if not os.path.isfile(conf_path):
        raise Fail(4, "前提: 製品の conf が無い（%s）" % conf_path)
    try:
        conf = read_conf(conf_path)
    except (OSError, UnicodeDecodeError) as e:
        raise Fail(4, "前提: 製品の conf を読めない（%s）: %s" % (conf_path, e))

    ds = conf.get("REDASH_DATA_SOURCE", "")
    allow = csv(conf.get("ALLOW_DATA_SOURCES"))
    if not allow:
        raise Fail(2, "設定: conf の ALLOW_DATA_SOURCES が無い・空（許可の一覧が要る）")
    if not re.fullmatch(r"[0-9]+", ds) or ds not in allow:
        raise Fail(2, "設定: REDASH_DATA_SOURCE が ALLOW_DATA_SOURCES に無い")
    email = conf.get("VERIFIER_EMAIL", "")
    if email and not EMAIL_RE.fullmatch(email):
        raise Fail(2, "設定: conf の VERIFIER_EMAIL の形が違う")
    approved = csv(conf.get("APPROVED_ORGS"))
    for o in approved:
        if not ID_RE.fullmatch(o):
            raise Fail(2, "設定: conf の APPROVED_ORGS の組織 ID の形が違う")
    targets = []
    for t in csv(conf.get("DEPLOY_TARGETS")):
        parts = t.split(":")
        if len(parts) != 3 or not all(parts) or "/" not in parts[0]:
            raise Fail(2, "設定: DEPLOY_TARGETS の形が違う（<owner/repo>:<workflow>:<branch>）")
        targets.append(tuple(parts))

    files = []
    if conf.get("COMMON_CHECKS"):
        files.append((os.path.expanduser(conf["COMMON_CHECKS"]), "common"))
    files.append((a.checks, "args"))
    checks = load_checks(files)
    if not checks:
        raise Fail(2, "引数: checks に [check:<名>] が 1 つも無い（綴りを確かめる）")
    if any("{email}" in c["sql"] for c in checks) and not email:
        raise Fail(2, "設定: SQL が {email} を使うが conf に VERIFIER_EMAIL が無い")

    def subst(sql, org):
        return sql.replace("{org}", org).replace("{email}", email)

    if a.dry_run:
        lines = ["dry-run: 要求は投げない", "接続先: data source %s（許可の一覧 %s）" % (ds, ",".join(allow)),
                 "gateway: %s" % a.gateway, "組織: %s" % ", ".join(a.org), ""]
        for c in checks:
            org = a.org[0] if c["scope"] == "org" else "（global）"
            lines.append("[%s] %s（%s・字句の検査 OK）" % (c["name"], c["label"], c["scope"]))
            shown = subst(c["sql"], a.org[0] if c["scope"] == "org" else "")
            lines.extend("  " + ln for ln in shown.split("\n"))
            if len(a.org) > 1 and c["scope"] == "org":
                lines.append("  （ほか %d 組織は {org} だけが違う。先頭 %s）" % (len(a.org) - 1, org))
        for t in targets:
            lines.append("配備: %s:%s:%s" % t)
        print("\n".join(lines))
        return 0

    gw = Gateway(a.gateway, a.timeout)
    try:
        gw.initialize()
    except Exception:
        raise Fail(4, "前提: Redash の gateway が応答しない。起動は coordinator が行う（gamonges-prompt の shared/mcp/redash-gateway/start.sh。鍵の環境変数が要る。worker は起動しない）")

    saved = Saved(gw, a.product, int(ds))
    n = len(a.org)
    rows = []
    rows.append(("Redash に届く", "—", ["OK"]))

    # 読み取り専用の接続（最初に流す。NG なら残りの Redash の確かめを投げない）
    stopped = None   # None か、残りのセルに入れる理由
    try:
        r = saved.run("読み取り専用の接続", READONLY_SQL, None)
        su, ro, w = r.get("su"), r.get("ro"), r.get("w")
        ok = (su is False or su == "f" or su == "false") and (str(ro) == "on" or str(w) == "0")
        cell = "OK" if ok else "NG（su=%s・ro=%s・書ける表=%s）" % (su, ro, w)
        if not ok:
            stopped = "読み取り専用でないため未実施"
    except QueryTimeout:
        cell, stopped = "ERR（期限）", "先行のクエリが残る"
    except (QueryError, urllib.error.URLError, OSError, http.client.HTTPException, AttributeError) as e:
        cell, stopped = "ERR（%s）" % short(e), "読み取り専用を確かめられないため未実施"
        if getattr(e, "unfinished", False):
            stopped = "先行のクエリが残る"
        note_detail("読み取り専用の接続", e)
    rows.append(("読み取り専用の接続", "—", [cell]))

    rows.append(("検証用の組織", "—", ["OK" if o in approved else "要確認" for o in a.org]))

    for c in checks:
        cells = []
        scope_orgs = a.org if c["scope"] == "org" else [None]
        for org in scope_orgs:
            if stopped:
                cells.append("ERR（%s）" % stopped if stopped.startswith("先行") else "ERR（未実施）")
                continue
            params = {}
            if "{org}" in c["sql"]:
                params["org"] = org
            if "{email}" in c["sql"]:
                params["email"] = email
            try:
                row = saved.run(c["name"], c["sql"], params)
                value = row.get("n")
                if isinstance(value, bool) or not isinstance(value, (int, float)):
                    try:
                        value = int(str(value))
                    except ValueError:
                        raise QueryError("n が数でない")
                cells.append("OK" if holds(c["op"], value, c["num"]) else "NG（%s）" % value)
            except QueryTimeout:
                cells.append("ERR（期限）")
                stopped = "先行のクエリが残る"
            except (QueryError, urllib.error.URLError, OSError, http.client.HTTPException, AttributeError) as e:
                cells.append("ERR（%s）" % short(e))
                note_detail(c["name"], e)
                if getattr(e, "unfinished", False):
                    stopped = "先行のクエリが残る"
        rows.append((c["label"], c["point"], cells))

    rows.append(("ブラウザの接続", "—", ["要確認"]))
    for t in targets:
        rows.append(("配備 %s:%s" % (t[0], t[1]), "—", [deploy_cell(t)]))
    if not targets:
        rows.append(("配備", "—", ["要確認（DEPLOY_TARGETS が無い。進行中の配備を見ていない）"]))

    table = render(a.org, rows)
    sys.stdout.write(table)
    out_error = None
    if a.out:
        try:
            with open(a.out, "w", encoding="utf-8") as f:
                f.write(table)
        except OSError as e:
            out_error = "前提: --out に書けない（%s）" % e
    bad = any(cell_state(c) in ("NG", "ERR") for _l, _p, cells in rows for c in cells)
    if out_error:
        if not bad:
            raise Fail(4, out_error)
        print(out_error, file=sys.stderr)   # NG・ERR の rc=1 を隠さない（表は stdout に出ている）
    return 1 if bad else 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Fail as e:
        print(e.msg, file=sys.stderr)
        sys.exit(e.rc)
    except BrokenPipeError:
        sys.exit(0)
    except Exception as e:  # noqa: BLE001  捕まえていない例外を python の既定の rc=1 と取り違えない
        print("想定外: %s: %s" % (type(e).__name__, e), file=sys.stderr)
        sys.exit(5)
