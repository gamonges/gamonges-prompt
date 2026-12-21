#!/usr/bin/env python3
"""配備の直前に、配備順の前提を既存の証跡から読みだけで集め、確認済み・未確認・食い違いの表にする CLI。

    predeploy_check.py --checks <checks.ini> [--out <result.md>] [--timeout 30]

検査の定義（INI）は 1 節 1 前提で、節の名前は `premise:<名前>`。製品固有の値（repo・パス・前置詞・ARN）は
PUBLIC の repo に書かないので、定義は coordinator の作業ツリーの tmp/ に置く。書式の正典と例は
../reference/predeploy.md。コメントは独立した行だけ（行末のコメントは値に入り、値の形の検査で落ちる）。

kind: tag-contains / file-contains / deploy-run / aws-sns-filter / aws-ecs-old / record / contract-version。
対象（ref のタグか 40 桁の sha）は最初に git/ref/tags で SHA に解決し（注釈付きは剥がす）、以後はその SHA で
照合する。同名のブランチ・古い run を、今回の対象の証跡にしないため。record だけは記録の行の ref を
文字列で比べる（記録の側に SHA が無いことがある）。タグを付け直す配備では、記録と定義の ref に SHA を書く。

判定の語: 確認済み / 食い違い / 未確認（理由）。値が取れない・対象が決まっていない・観測が空のときの既定は
未確認で、合格にしない。「見たが無い」（証跡なし・run が無い・記録なし）と「見られない」（取得の失敗・資格なし）
を理由の語で分ける。GitHub は権限が無いときも 404 を返すので、404 は「証跡なし（または権限なし）」と書く。

読みだけの守り: 外の呼び出しは run_gh と run_aws だけを通り、gh は api（-H・--jq・--paginate とパス 1 つだけ）・
run list・run view・pr view、aws は sns get-subscription-attributes・ecs describe-services だけを、
シェルを通さず argv で呼ぶ。定義の誤りは 1 本目を投げる前に全部検査する。SSO のログインは起こさない。

終了コード: 0 全部確認済み / 1 食い違いがある / 3 食い違いは無く未確認がある / 2 引数・定義の誤り /
4 前提（gh が無い・--checks を読めない）/ 5 想定外。--out に書けないときは表を stdout に出し、stderr に
`前提: --out に書けない` を出して rc は表の結論のまま。stderr は 1 行で、先頭に固定の語
（引数: / 定義: / 前提: / 想定外:）を置く。

/usr/bin/python3（3.9）でも動かす。標準ライブラリだけを使う。
"""

import argparse
import configparser
import datetime
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

CONFIRMED = "確認済み"
MISMATCH = "食い違い"
UNKNOWN = "未確認"

R_UNDECIDED = "対象が未確定"
R_NOT_FOUND = "証跡なし（または権限なし）"
R_FAILED = "取得の失敗"
R_NO_CRED = "資格なし"
R_NO_RUN = "run が無い"
R_IN_PROGRESS = "進行中"
R_WAIT = "待ち"
R_ROLLING = "入れ替え中"
R_NO_RECORD = "記録なし"
R_OTHER_TRIAL = "別の試行の記録だけ"

RE_REPO = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
RE_REF = re.compile(r"^[A-Za-z0-9._/-]+$")
RE_SHA = re.compile(r"^[0-9a-f]{40}$")
RE_WORKFLOW = re.compile(r"^[A-Za-z0-9._-]+\.ya?ml$")
RE_ARN = re.compile(r"^arn:aws:sns:[a-z0-9-]+:\d{12}:[A-Za-z0-9_.:-]+$")
RE_TASKDEF = re.compile(r"^(arn:aws:ecs:[a-z0-9-]+:\d{12}:task-definition/[A-Za-z0-9_-]+:\d+|[A-Za-z0-9_-]+:\d+)$")
RE_TOKEN = re.compile(r"^[A-Za-z0-9_.-]+$")
RE_PACKAGE = re.compile(r"^(@[a-z0-9._-]+/)?[a-z0-9._-]+$")
RE_RECORD = re.compile(r"試験の投影:\s*env=(\S+)\s+ref=(\S+)\s+count=(\d+)")
RE_PUBLISHING = re.compile(r"Publishing (\d+(?:\.\d+)*)\b")
RE_PACKAGE_WORD = re.compile(r"@[a-z0-9._-]+/[a-z0-9._-]+")

# gh api は値を取るフラグ（-H・--jq）と --paginate とパス 1 つだけを通す。禁止の列挙では
# --method=POST・-XPOST のようにつなげた書き方が漏れるため、許可で閉じる
GH_API_VALUE_FLAGS = ("-H", "--jq")
GH_API_BARE_FLAGS = ("--paginate",)
GH_ALLOWED_SUB = (("run", "list"), ("run", "view"), ("pr", "view"))
AWS_ALLOWED = (("sns", "get-subscription-attributes"), ("ecs", "describe-services"))

TARGET_KEYS = {"ref", "sha"}
KINDS = {
    # kind: (必須のキー, 任意のキー)。tag-contains の prs/commits はどちらか 1 つ
    "tag-contains": ({"repo"}, TARGET_KEYS | {"prs", "commits"}),
    "file-contains": ({"repo", "path", "patterns"}, TARGET_KEYS),
    "deploy-run": ({"repo", "workflow", "title"}, TARGET_KEYS | {"job", "min_age_minutes"}),
    "aws-sns-filter": ({"profile", "region", "subscription_arn", "key", "prefixes"}, {"scope"}),
    "aws-ecs-old": ({"profile", "region", "cluster", "service"}, {"task_definition"}),
    "record": ({"file", "env"}, TARGET_KEYS | {"expect_count"}),
    "contract-version": (
        {"repo", "workflow", "commit", "package", "consumer_repo", "consumer_lockfile"},
        {"consumer_ref", "consumer_sha"},
    ),
}
COMMON_KEYS = {"kind", "label"}
NEEDS_GH = {"tag-contains", "file-contains", "deploy-run", "contract-version"}


class DefinitionError(Exception):
    pass


class PreconditionError(Exception):
    pass


class Unexpected(Exception):
    pass


class Fetch(Exception):
    """取得できなかった。reason は未確認の理由の語、detail は観測に書く 1 行。"""

    def __init__(self, reason, detail=""):
        Exception.__init__(self, reason)
        self.reason = reason
        self.detail = detail


class Obs(object):
    def __init__(self, verdict, observed, expected, evidence, reason=""):
        self.verdict = verdict
        self.reason = reason
        self.observed = observed
        self.expected = expected
        self.evidence = evidence

    def cell(self):
        return "%s（%s）" % (self.verdict, self.reason) if self.reason else self.verdict


def unknown(reason, observed, expected, evidence="—"):
    return Obs(UNKNOWN, observed, expected, evidence, reason)


# ---------------------------------------------------------------- 定義


def _lines(value):
    return [x.strip() for x in value.splitlines() if x.strip()]


def _check(name, key, value, pattern, what):
    if not pattern.match(value):
        raise DefinitionError("[%s] %s の形が不正（%s）: %r" % (name, key, what, value))


def _check_ref(name, key, value):
    _check(name, key, value, RE_REF, "英数字と ._/- だけ")
    if ".." in value or value.startswith("-"):
        raise DefinitionError("[%s] %s に .. か先頭の - がある: %r" % (name, key, value))


def _target(name, sec, ref_key="ref", sha_key="sha"):
    ref = sec.get(ref_key, "").strip()
    sha = sec.get(sha_key, "").strip()
    if ref and sha:
        raise DefinitionError("[%s] %s と %s の両方がある（どちらか 1 つ）" % (name, ref_key, sha_key))
    if ref:
        _check_ref(name, ref_key, ref)
    if sha:
        _check(name, sha_key, sha, RE_SHA, "40 桁の 16 進")
    return ref, sha


def load_definitions(path):
    cp = configparser.RawConfigParser(interpolation=None, strict=True)
    cp.optionxform = str
    try:
        with open(path, encoding="utf-8") as f:
            text = f.read()
    except OSError as e:
        raise PreconditionError("--checks を読めない: %s" % e)
    try:
        cp.read_string(text, source=path)
    except configparser.Error as e:
        raise DefinitionError("INI を読めない: %s" % str(e).splitlines()[0])
    if not cp.sections():
        raise DefinitionError("節が 0 個")
    defs = []
    for section in cp.sections():
        if not section.startswith("premise:") or not section[len("premise:"):]:
            raise DefinitionError("節の名前は premise:<名前>: [%s]" % section)
        name = section[len("premise:"):]
        sec = dict(cp.items(section))
        kind = sec.get("kind", "").strip()
        if kind not in KINDS:
            raise DefinitionError("[%s] 知らない kind: %r" % (name, kind))
        required, optional = KINDS[kind]
        missing = sorted(k for k in required if not sec.get(k, "").strip())
        if missing:
            raise DefinitionError("[%s] 足りないキー: %s" % (name, ", ".join(missing)))
        extra = sorted(set(sec) - required - optional - COMMON_KEYS)
        if extra:
            raise DefinitionError("[%s] 知らないキー: %s" % (name, ", ".join(extra)))
        d = {"name": name, "kind": kind, "label": sec.get("label", "").strip() or name}
        d.update(_validate(name, kind, sec))
        defs.append(d)
    return defs


def _validate(name, kind, sec):
    v = {}
    if "repo" in sec:
        v["repo"] = sec["repo"].strip()
        _check(name, "repo", v["repo"], RE_REPO, "owner/repo")
    if kind in ("tag-contains", "file-contains", "deploy-run", "record"):
        v["ref"], v["sha"] = _target(name, sec)
    if kind == "tag-contains":
        prs = [x.strip() for x in sec.get("prs", "").split(",") if x.strip()]
        commits = [x.strip() for x in sec.get("commits", "").split(",") if x.strip()]
        if bool(prs) == bool(commits):
            raise DefinitionError("[%s] prs か commits のどちらか 1 つが要る" % name)
        for p in prs:
            if not p.isdigit():
                raise DefinitionError("[%s] prs は PR の番号: %r" % (name, p))
        for c in commits:
            _check(name, "commits", c, RE_SHA, "40 桁の 16 進")
        v["prs"], v["commits"] = prs, commits
    elif kind == "file-contains":
        v["path"] = sec["path"].strip()
        _check_ref(name, "path", v["path"])
        v["patterns"] = _lines(sec["patterns"])
        if not v["patterns"]:
            raise DefinitionError("[%s] patterns が空" % name)
    elif kind == "deploy-run":
        v["workflow"] = sec["workflow"].strip()
        _check(name, "workflow", v["workflow"], RE_WORKFLOW, "ファイル名.yaml")
        v["title"] = sec["title"].strip()
        try:
            v["title_re"] = re.compile(v["title"])
        except re.error as e:
            raise DefinitionError("[%s] title の正規表現が不正: %s" % (name, e))
        v["job"] = sec.get("job", "").strip()
        if "\n" in v["job"]:
            raise DefinitionError("[%s] job は 1 行" % name)
        age = sec.get("min_age_minutes", "0").strip() or "0"
        if not age.isdigit():
            raise DefinitionError("[%s] min_age_minutes は 0 以上の整数: %r" % (name, age))
        v["min_age"] = int(age)
    elif kind in ("aws-sns-filter", "aws-ecs-old"):
        for k in ("profile", "region"):
            v[k] = sec[k].strip()
            _check(name, k, v[k], RE_TOKEN, "英数字と ._-")
        if kind == "aws-sns-filter":
            v["arn"] = sec["subscription_arn"].strip()
            _check(name, "subscription_arn", v["arn"], RE_ARN, "SNS の購読の ARN")
            v["key"] = sec["key"].strip()
            _check(name, "key", v["key"], RE_TOKEN, "英数字と ._-")
            v["scope"] = sec.get("scope", "").strip() or "MessageAttributes"
            if v["scope"] not in ("MessageAttributes", "MessageBody"):
                raise DefinitionError("[%s] scope は MessageAttributes か MessageBody: %r" % (name, v["scope"]))
            v["prefixes"] = _lines(sec["prefixes"])
            if not v["prefixes"]:
                raise DefinitionError("[%s] prefixes が空" % name)
        else:
            for k in ("cluster", "service"):
                v[k] = sec[k].strip()
                _check(name, k, v[k], RE_TOKEN, "英数字と ._-")
            v["task_definition"] = sec.get("task_definition", "").strip()
            if v["task_definition"]:
                _check(name, "task_definition", v["task_definition"], RE_TASKDEF, "family:revision か ARN")
    elif kind == "record":
        v["file"] = sec["file"].strip()
        if not os.path.isabs(v["file"]):
            raise DefinitionError("[%s] file は絶対パス: %r" % (name, v["file"]))
        v["env"] = sec["env"].strip()
        _check(name, "env", v["env"], RE_TOKEN, "英数字と ._-")
        cnt = sec.get("expect_count", "1").strip() or "1"
        if not cnt.isdigit():
            raise DefinitionError("[%s] expect_count は 0 以上の整数: %r" % (name, cnt))
        v["expect_count"] = int(cnt)
    elif kind == "contract-version":
        v["workflow"] = sec["workflow"].strip()
        _check(name, "workflow", v["workflow"], RE_WORKFLOW, "ファイル名.yaml")
        v["commit"] = sec["commit"].strip()
        _check(name, "commit", v["commit"], RE_SHA, "40 桁の 16 進")
        v["package"] = sec["package"].strip()
        _check(name, "package", v["package"], RE_PACKAGE, "npm のパッケージ名")
        v["consumer_repo"] = sec["consumer_repo"].strip()
        _check(name, "consumer_repo", v["consumer_repo"], RE_REPO, "owner/repo")
        v["consumer_lockfile"] = sec["consumer_lockfile"].strip()
        _check_ref(name, "consumer_lockfile", v["consumer_lockfile"])
        v["consumer_ref"], v["consumer_sha"] = _target(name, sec, "consumer_ref", "consumer_sha")
    return v


# ---------------------------------------------------------------- 外の呼び出し



def _gh_api_args_ok(rest):
    paths = 0
    i = 0
    while i < len(rest):
        a = rest[i]
        if a in GH_API_VALUE_FLAGS and i + 1 < len(rest):
            i += 2
            continue
        if a in GH_API_BARE_FLAGS:
            i += 1
            continue
        if a.startswith("-"):
            return False
        paths += 1
        i += 1
    return paths == 1


class Runner(object):
    def __init__(self, timeout):
        self.timeout = timeout
        self.gh = shutil.which("gh")
        self.aws = shutil.which("aws")
        self._resolved = {}

    def _run(self, exe, args):
        try:
            p = subprocess.run([exe] + args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=self.timeout)
        except subprocess.TimeoutExpired:
            raise Fetch(R_FAILED, "時間切れ（%d 秒）" % self.timeout)
        except OSError as e:
            raise Fetch(R_FAILED, str(e))
        out = p.stdout.decode("utf-8", "replace")
        err = p.stderr.decode("utf-8", "replace")
        return p.returncode, out, err

    def run_gh(self, args):
        if args[:1] == ["api"]:
            if not _gh_api_args_ok(args[1:]):
                raise Unexpected("gh api に許可していない引数: %r" % args)
        elif tuple(args[:2]) not in GH_ALLOWED_SUB:
            raise Unexpected("許可していない gh の操作: %r" % args[:2])
        if not self.gh:
            raise Fetch(R_FAILED, "gh が無い")
        rc, out, err = self._run(self.gh, args)
        if rc != 0:
            first = (err.strip().splitlines() or ["rc=%d" % rc])[0]
            if "HTTP 404" in err:
                raise Fetch(R_NOT_FOUND, first)
            raise Fetch(R_FAILED, first)
        return out

    def gh_json(self, args):
        out = self.run_gh(args)
        try:
            return json.loads(out)
        except ValueError:
            raise Fetch(R_FAILED, "応答が JSON でない")

    def run_aws(self, service, op, args):
        if (service, op) not in AWS_ALLOWED:
            raise Unexpected("許可していない aws の操作: %s %s" % (service, op))
        if not self.aws:
            raise Fetch(R_NO_CRED, "aws が無い")
        rc, out, err = self._run(self.aws, [service, op] + args + ["--output", "json"])
        if rc != 0:
            first = (err.strip().splitlines() or ["rc=%d" % rc])[0]
            # 権限不足の文面は SSO のロール名（AWSReservedSSO_…）を含むので、資格の判定より先に取得の失敗へ分ける。
            # 資格なしは、ログインし直せば直る期限切れ・未ログインの定型文だけにする
            if re.search(r"is not authorized|AccessDenied", err):
                raise Fetch(R_FAILED, first)
            if re.search(r"Token has expired|Unable to locate credentials|ExpiredToken|The SSO session associated with this profile"
                         r"|Error loading SSO Token|Error when retrieving token from sso", err):
                raise Fetch(R_NO_CRED, first)
            raise Fetch(R_FAILED, first)
        try:
            return json.loads(out)
        except ValueError:
            raise Fetch(R_FAILED, "応答が JSON でない")

    def resolve(self, repo, ref, sha):
        """対象を 40 桁の SHA にする。(sha, 表示名)。決まらなければ Fetch。"""
        if sha:
            return sha, sha[:10]
        if not ref:
            raise Fetch(R_UNDECIDED, "ref・sha が空")
        key = (repo, ref)
        if key not in self._resolved:
            try:
                data = self.gh_json(["api", "repos/%s/git/ref/tags/%s" % (repo, ref)])
                obj = data.get("object") or {}
                if obj.get("type") == "tag":
                    data = self.gh_json(["api", "repos/%s/git/tags/%s" % (repo, obj.get("sha", ""))])
                    obj = data.get("object") or {}
                got = obj.get("sha", "")
                if obj.get("type") != "commit" or not RE_SHA.match(got):
                    raise Fetch(R_FAILED, "タグ %s がコミットに解決しない" % ref)
                self._resolved[key] = got
            except Fetch as e:
                self._resolved[key] = e
        got = self._resolved[key]
        if isinstance(got, Fetch):
            raise got
        return got, "%s（%s）" % (ref, got[:7])


# ---------------------------------------------------------------- kind ごとの照合


def _target_text(d):
    return d.get("ref") or d.get("sha") or "（未確定）"


def check_tag_contains(d, r):
    items = ["#" + p for p in d["prs"]] or [c[:10] for c in d["commits"]]
    expected = "%s を %s が含む" % ("・".join(items), _target_text(d))
    try:
        target, shown = r.resolve(d["repo"], d["ref"], d["sha"])
    except Fetch as e:
        return unknown(e.reason, e.detail, expected)
    merges = []
    for p in d["prs"]:
        try:
            pr = r.gh_json(["pr", "view", p, "--repo", d["repo"], "--json", "state,mergeCommit"])
        except Fetch as e:
            return unknown(e.reason, "#%s: %s" % (p, e.detail), expected)
        oid = ((pr.get("mergeCommit") or {}).get("oid")) or ""
        if pr.get("state") != "MERGED" or not RE_SHA.match(oid):
            return unknown("未マージ", "#%s は %s" % (p, pr.get("state") or "状態不明"), expected)
        merges.append(("#" + p, oid))
    merges += [(c[:10], c) for c in d["commits"]]
    missing = []
    evidence = "gh api repos/%s/compare/<merge>...%s" % (d["repo"], target[:10])
    for label, m in merges:
        try:
            cmp_ = r.gh_json(["api", "repos/%s/compare/%s...%s" % (d["repo"], m, target)])
        except Fetch as e:
            return unknown(e.reason, "%s: %s" % (label, e.detail), expected, evidence)
        behind = cmp_.get("behind_by")
        status = cmp_.get("status")
        if not isinstance(behind, int) or status not in ("ahead", "identical", "behind", "diverged"):
            return unknown(R_FAILED, "%s: compare の応答が読めない" % label, expected, evidence)
        if not (behind == 0 and status in ("ahead", "identical")):
            missing.append("%s（behind_by=%d）" % (label, behind))
    if missing:
        return Obs(MISMATCH, "%s に無い: %s" % (shown, "・".join(missing)), expected, evidence)
    return Obs(CONFIRMED, "%s が全部を含む" % shown, expected, evidence)


def check_file_contains(d, r):
    expected = "%s の %s に %d 本すべてある" % (_target_text(d), d["path"], len(d["patterns"]))
    try:
        target, shown = r.resolve(d["repo"], d["ref"], d["sha"])
    except Fetch as e:
        return unknown(e.reason, e.detail, expected)
    evidence = "gh api repos/%s/contents/%s?ref=%s" % (d["repo"], d["path"], target[:10])
    try:
        body = r.run_gh(["api", "-H", "Accept: application/vnd.github.raw",
                         "repos/%s/contents/%s?ref=%s" % (d["repo"], d["path"], target)])
    except Fetch as e:
        return unknown(e.reason, e.detail, expected, evidence)
    if not body.strip():
        return unknown(R_NOT_FOUND, "本文が空", expected, evidence)
    missing = [p for p in d["patterns"] if p not in body]
    if missing:
        return Obs(MISMATCH, "%s に無い: %s" % (shown, "・".join(missing)), expected, evidence)
    return Obs(CONFIRMED, "%s に %d 本すべてある" % (shown, len(d["patterns"])), expected, evidence)


def _parse_time(s):
    s = (s or "").strip()
    if not s:
        return None
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    try:
        return datetime.datetime.fromisoformat(s)
    except ValueError:
        return None


def check_deploy_run(d, r, now):
    expected = "%s の %s で「%s」の run が成功%s%s" % (
        _target_text(d), d["workflow"], d["title"],
        "・ジョブ「%s」が成功" % d["job"] if d["job"] else "",
        "・完了から %d 分以上" % d["min_age"] if d["min_age"] else "")
    try:
        target, shown = r.resolve(d["repo"], d["ref"], d["sha"])
    except Fetch as e:
        return unknown(e.reason, e.detail, expected)
    evidence = "gh run list --repo %s --workflow %s --commit %s" % (d["repo"], d["workflow"], target[:10])
    try:
        runs = r.gh_json(["run", "list", "--repo", d["repo"], "--workflow", d["workflow"], "--commit", target,
                          "--limit", "50", "--json", "databaseId,displayTitle,status,conclusion,createdAt,updatedAt,url,headSha"])
    except Fetch as e:
        return unknown(e.reason, e.detail, expected, evidence)
    if not isinstance(runs, list):
        return unknown(R_FAILED, "run list の応答が読めない", expected, evidence)
    hits = [x for x in runs if x.get("headSha") == target and d["title_re"].search(x.get("displayTitle") or "")]
    if not hits:
        return unknown(R_NO_RUN, "%s で当たる run が 0 件" % shown, expected, evidence)
    # 同じ SHA に動いている run があれば、先に終わった run の成功は今の環境の証跡にならない
    moving = [x for x in hits if x.get("status") != "completed"]
    if moving:
        run = moving[0]
        return unknown(R_IN_PROGRESS, "run %s は %s" % (run.get("databaseId"), run.get("status")),
                       expected, run.get("url") or evidence)
    # 先行 run が後で終わると updatedAt が逆転するので、最新は作成の時刻で選ぶ
    if len(hits) > 1 and not all(x.get("createdAt") for x in hits):
        return unknown(R_FAILED, "作成の時刻が無く、%d 件の run から最新を決められない" % len(hits), expected, evidence)
    hits.sort(key=lambda x: x.get("createdAt") or "", reverse=True)
    run = hits[0]
    evidence = run.get("url") or "run %s" % run.get("databaseId")
    title = run.get("displayTitle") or ""
    if run.get("status") != "completed":
        return unknown(R_IN_PROGRESS, "run %s は %s" % (run.get("databaseId"), run.get("status")), expected, evidence)
    if run.get("conclusion") != "success":
        return Obs(MISMATCH, "最新の run %s（%s）は %s" % (run.get("databaseId"), title, run.get("conclusion")), expected, evidence)
    if d["job"]:
        try:
            out = r.run_gh(["api", "repos/%s/actions/runs/%s/jobs" % (d["repo"], run.get("databaseId")),
                            "--paginate", "--jq", ".jobs[]"])
        except Fetch as e:
            return unknown(e.reason, e.detail, expected, evidence)
        jobs = []
        for line in out.splitlines():
            line = line.strip()
            if not line:
                continue
            try:
                jobs.append(json.loads(line))
            except ValueError:
                return unknown(R_FAILED, "jobs の応答が読めない", expected, evidence)
        match = [j for j in jobs if j.get("name") == d["job"] or (j.get("name") or "").endswith(" / " + d["job"])]
        if not match:
            return unknown(R_NOT_FOUND, "run %s にジョブ「%s」が無い" % (run.get("databaseId"), d["job"]), expected, evidence)
        bad = [j for j in match if j.get("conclusion") != "success"]
        if bad:
            return Obs(MISMATCH, "ジョブ「%s」は %s" % (bad[0].get("name"), bad[0].get("conclusion")), expected, evidence)
    done = _parse_time(run.get("updatedAt"))
    if d["min_age"]:
        if done is None:
            return unknown(R_FAILED, "完了の時刻が読めない", expected, evidence)
        age = (now - done).total_seconds() / 60.0
        if age < d["min_age"]:
            return unknown(R_WAIT, "完了から %d 分（%d 分まで待つ）" % (int(age), d["min_age"]), expected, evidence)
    return Obs(CONFIRMED, "run %s（%s）が成功・完了 %s" % (run.get("databaseId"), title, run.get("updatedAt")), expected, evidence)


def check_sns(d, r):
    expected = "%s の %s に prefix %d 本（scope %s）" % (d["arn"].split(":")[-1], d["key"], len(d["prefixes"]), d["scope"])
    evidence = "aws sns get-subscription-attributes --subscription-arn %s --profile %s" % (d["arn"], d["profile"])
    try:
        data = r.run_aws("sns", "get-subscription-attributes",
                         ["--subscription-arn", d["arn"], "--profile", d["profile"], "--region", d["region"]])
    except Fetch as e:
        return unknown(e.reason, e.detail, expected, evidence)
    attrs = data.get("Attributes") if isinstance(data, dict) else None
    if not isinstance(attrs, dict):
        return unknown(R_FAILED, "Attributes が無い", expected, evidence)
    raw = attrs.get("FilterPolicy")
    if not raw:
        return Obs(MISMATCH, "FilterPolicy が無い", expected, evidence)
    scope = attrs.get("FilterPolicyScope") or "MessageAttributes"
    if scope != d["scope"]:
        return Obs(MISMATCH, "scope が %s" % scope, expected, evidence)
    try:
        policy = json.loads(raw)
    except ValueError:
        return unknown(R_FAILED, "FilterPolicy が JSON でない", expected, evidence)
    rules = policy.get(d["key"]) if isinstance(policy, dict) else None
    have = set()
    if isinstance(rules, list):
        for x in rules:
            # 肯定の prefix だけを数える（anything-but の中の prefix は除外の条件）
            if isinstance(x, dict) and set(x) == {"prefix"} and isinstance(x["prefix"], str):
                have.add(x["prefix"])
    missing = [p for p in d["prefixes"] if p not in have]
    if missing:
        return Obs(MISMATCH, "%s に無い: %s" % (d["key"], "・".join(missing)), expected, evidence)
    return Obs(CONFIRMED, "%s に %d 本すべてある" % (d["key"], len(d["prefixes"])), expected, evidence)


def _taskdef_matches(actual, expected):
    if expected.startswith("arn:"):
        return actual == expected
    return actual == expected or actual.endswith("/" + expected)


def check_ecs(d, r):
    td = d["task_definition"]
    expected = "PRIMARY が %s・旧タスク 0・COMPLETED" % (td or "（未確定）")
    evidence = "aws ecs describe-services --cluster %s --services %s --profile %s" % (d["cluster"], d["service"], d["profile"])
    if not td:
        return unknown(R_UNDECIDED, "task_definition が空", expected)
    try:
        data = r.run_aws("ecs", "describe-services",
                         ["--cluster", d["cluster"], "--services", d["service"], "--profile", d["profile"], "--region", d["region"]])
    except Fetch as e:
        return unknown(e.reason, e.detail, expected, evidence)
    services = data.get("services") if isinstance(data, dict) else None
    if not services:
        return unknown(R_NOT_FOUND, "サービスが無い", expected, evidence)
    deps = services[0].get("deployments") or []
    primary = [x for x in deps if x.get("status") == "PRIMARY"]
    if len(primary) != 1:
        return unknown(R_FAILED, "PRIMARY が %d 個" % len(primary), expected, evidence)
    p = primary[0]
    actual = p.get("taskDefinition") or ""
    if not _taskdef_matches(actual, td):
        return Obs(MISMATCH, "PRIMARY は %s" % actual.split("/")[-1], expected, evidence)
    old = sum(int(x.get("runningCount") or 0) for x in deps if x.get("status") != "PRIMARY")
    if old > 0:
        return Obs(MISMATCH, "旧タスクが %d 個動いている" % old, expected, evidence)
    state = p.get("rolloutState")
    if state == "IN_PROGRESS":
        return unknown(R_ROLLING, "rolloutState が IN_PROGRESS", expected, evidence)
    if state == "FAILED":
        # AWS が答えた失敗で、取れなかった値ではない
        return Obs(MISMATCH, "rolloutState が FAILED", expected, evidence)
    if state != "COMPLETED":
        return unknown(R_FAILED, "rolloutState が %s" % (state or "無い"), expected, evidence)
    return Obs(CONFIRMED, "PRIMARY は %s・旧タスク 0・COMPLETED" % actual.split("/")[-1], expected, evidence)


def check_record(d, r):
    target = d["ref"] or d["sha"]
    expected = "%s の %s の試験の投影が %d 件" % (d["env"], target or "（未確定）", d["expect_count"])
    evidence = d["file"]
    if not target:
        return unknown(R_UNDECIDED, "ref・sha が空", expected)
    try:
        with open(d["file"], encoding="utf-8") as f:
            text = f.read()
    except OSError:
        return unknown(R_NO_RECORD, "ファイルが無い", expected, evidence)
    rows = [m.groups() for m in RE_RECORD.finditer(text)]
    if not rows:
        return unknown(R_NO_RECORD, "「試験の投影:」の行が無い", expected, evidence)
    same = [x for x in rows if x[0] == d["env"] and x[1] == target]
    if not same:
        others = sorted(set(x[1] for x in rows if x[0] == d["env"]))
        return unknown(R_OTHER_TRIAL, "%s の記録は %s だけ" % (d["env"], "・".join(others) or "無い"), expected, evidence)
    count = int(same[-1][2])
    if count != d["expect_count"]:
        return Obs(MISMATCH, "最新の記録は count=%d" % count, expected, evidence)
    return Obs(CONFIRMED, "最新の記録は count=%d" % count, expected, evidence)


def _version_tuple(s):
    try:
        return tuple(int(x) for x in s.split("."))
    except ValueError:
        return None


def lockfile_versions(text, package):
    """pnpm-lock.yaml の importers の下で、package の version: を全部集める。"""
    out = []
    in_importers = False
    lines = text.splitlines()
    names = ("'%s':" % package, "%s:" % package, '"%s":' % package)
    for i, line in enumerate(lines):
        if line and not line[0].isspace():
            in_importers = line.rstrip() == "importers:"
            continue
        if not in_importers or line.strip() not in names:
            continue
        depth = len(line) - len(line.lstrip())
        for nxt in lines[i + 1:]:
            s = nxt.strip()
            # 字下げがキーの深さに戻ったら次のエントリ（その version: を拾わない）
            if s and len(nxt) - len(nxt.lstrip()) <= depth:
                break
            if s.startswith("version:"):
                out.append(s[len("version:"):].strip().strip("'\""))
                break
    return out


def check_contract(d, r):
    expected = "%s の発行版以上を %s が使う" % (d["commit"][:10], d["consumer_ref"] or d["consumer_sha"] or "（未確定）")
    evidence = "gh run list --repo %s --workflow %s --commit %s" % (d["repo"], d["workflow"], d["commit"][:10])
    try:
        runs = r.gh_json(["run", "list", "--repo", d["repo"], "--workflow", d["workflow"], "--commit", d["commit"],
                          "--event", "push", "--limit", "20", "--json", "databaseId,status,conclusion,url"])
    except Fetch as e:
        return unknown(e.reason, e.detail, expected, evidence)
    if not isinstance(runs, list) or not runs:
        return unknown(R_NO_RUN, "発行の run が 0 件", expected, evidence)
    run = runs[0]
    evidence = run.get("url") or evidence
    if run.get("status") != "completed":
        return unknown(R_IN_PROGRESS, "run %s は %s" % (run.get("databaseId"), run.get("status")), expected, evidence)
    if run.get("conclusion") != "success":
        return Obs(MISMATCH, "発行の run %s は %s" % (run.get("databaseId"), run.get("conclusion")), expected, evidence)
    try:
        log = r.run_gh(["run", "view", str(run.get("databaseId")), "--repo", d["repo"], "--log"])
    except Fetch as e:
        return unknown(e.reason, e.detail, expected, evidence)
    found = set()
    for line in log.splitlines():
        # log の行は「ジョブ名\tステップ名\t時刻 本文」。ジョブ名・ステップ名は発行対象を表さないので本文だけを見る。
        # 本文はツールの出力でタブを含みうるので、最後のタブでは切らない
        cols = line.split("\t", 2)
        body = cols[2] if len(cols) == 3 else line
        m = RE_PUBLISHING.search(body)
        if not m:
            continue
        # 本文に別のパッケージ名が載っていれば（版の前でも後でも）、その版は対象のものではない
        named = RE_PACKAGE_WORD.findall(body)
        if named and d["package"] not in named:
            continue
        found.add(m.group(1))
    found = sorted(found)
    if not found:
        return unknown(R_NOT_FOUND, "log に Publishing の版が無い", expected, evidence)
    if len(found) > 1:
        # 1 つの run が複数を発行すると、どれが対象のパッケージかを log の行からは決められない
        return unknown(R_FAILED, "log の Publishing の版が 1 つに決まらない: %s" % "・".join(found), expected, evidence)
    published = found[0]
    try:
        target, shown = r.resolve(d["consumer_repo"], d["consumer_ref"], d["consumer_sha"])
    except Fetch as e:
        return unknown(e.reason, "発行版 %s・消費側: %s" % (published, e.detail), expected, evidence)
    try:
        lock = r.run_gh(["api", "-H", "Accept: application/vnd.github.raw",
                         "repos/%s/contents/%s?ref=%s" % (d["consumer_repo"], d["consumer_lockfile"], target)])
    except Fetch as e:
        return unknown(e.reason, "発行版 %s・lockfile: %s" % (published, e.detail), expected, evidence)
    versions = lockfile_versions(lock, d["package"])
    if not versions:
        return unknown(R_NOT_FOUND, "%s の lockfile に %s が無い" % (shown, d["package"]), expected, evidence)
    local = [v for v in versions if v.startswith(("link:", "file:"))]
    if local:
        return Obs(MISMATCH, "%s の lockfile に %s" % (shown, local[0]), expected, evidence)
    tuples = [_version_tuple(v.split("(")[0]) for v in versions]
    if any(t is None for t in tuples) or _version_tuple(published) is None:
        return unknown(R_FAILED, "版を比べられない: %s" % "・".join(versions), expected, evidence)
    lowest = min(tuples)
    shown_low = ".".join(str(x) for x in lowest)
    if lowest < _version_tuple(published):
        return Obs(MISMATCH, "発行版 %s・%s の最小は %s" % (published, shown, shown_low), expected, evidence)
    return Obs(CONFIRMED, "発行版 %s・%s の最小は %s" % (published, shown, shown_low), expected, evidence)


CHECKS = {
    "tag-contains": lambda d, r, now: check_tag_contains(d, r),
    "file-contains": lambda d, r, now: check_file_contains(d, r),
    "deploy-run": check_deploy_run,
    "aws-sns-filter": lambda d, r, now: check_sns(d, r),
    "aws-ecs-old": lambda d, r, now: check_ecs(d, r),
    "record": lambda d, r, now: check_record(d, r),
    "contract-version": lambda d, r, now: check_contract(d, r),
}


# ---------------------------------------------------------------- 出力


def _cell(s):
    s = " ".join(str(s).splitlines())
    return s.replace("|", "／").strip() or "—"


def render(results, now):
    lines = ["# 配備の前提の照合（%s）" % now.isoformat(), "",
             "| 前提 | 判定 | 観測 | 期待 | 証跡 |", "|------|------|------|------|------|"]
    counts = {CONFIRMED: 0, MISMATCH: 0, UNKNOWN: 0}
    for d, o in results:
        counts[o.verdict] += 1
        lines.append("| %s | %s | %s | %s | %s |" % (
            _cell(d["label"]), _cell(o.cell()), _cell(o.observed), _cell(o.expected), _cell(o.evidence)))
    if counts[MISMATCH]:
        overall = MISMATCH
    elif counts[UNKNOWN]:
        overall = UNKNOWN
    else:
        overall = CONFIRMED
    lines += ["", "全体: %s（食い違い %d・未確認 %d・確認済み %d）" % (
        overall, counts[MISMATCH], counts[UNKNOWN], counts[CONFIRMED])]
    return "\n".join(lines) + "\n", overall


def write_atomic(path, text):
    d = os.path.dirname(os.path.abspath(path))
    fd, tmp = tempfile.mkstemp(prefix=".predeploy-", dir=d)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def _now():
    fixed = os.environ.get("PREDEPLOY_CHECK_NOW", "").strip()
    if fixed:
        t = _parse_time(fixed)
        if t is None:
            raise DefinitionError("PREDEPLOY_CHECK_NOW が読めない: %r" % fixed)
        return t
    return datetime.datetime.now(datetime.timezone.utc).astimezone()


def main(argv=None):
    ap = argparse.ArgumentParser(description="配備の前提を証跡から照合する（読みだけ）")
    ap.add_argument("--checks", required=True)
    ap.add_argument("--out")
    ap.add_argument("--timeout", type=int, default=30)
    try:
        args = ap.parse_args(argv)
    except SystemExit as e:
        if e.code:
            sys.stderr.write("引数: 引数が不正（--help を見る）\n")
            return 2
        return 0
    if args.timeout <= 0:
        sys.stderr.write("引数: --timeout は 1 以上\n")
        return 2
    try:
        defs = load_definitions(args.checks)
        now = _now()
    except PreconditionError as e:
        sys.stderr.write("前提: %s\n" % e)
        return 4
    except DefinitionError as e:
        sys.stderr.write("定義: %s\n" % e)
        return 2
    runner = Runner(args.timeout)
    if any(d["kind"] in NEEDS_GH for d in defs) and not runner.gh:
        sys.stderr.write("前提: gh が PATH に無い\n")
        return 4
    results = []
    try:
        for d in defs:
            results.append((d, CHECKS[d["kind"]](d, runner, now)))
    except Unexpected as e:
        sys.stderr.write("想定外: %s\n" % e)
        return 5
    text, overall = render(results, now)
    sys.stdout.write(text)
    rc = {CONFIRMED: 0, MISMATCH: 1, UNKNOWN: 3}[overall]
    if args.out:
        try:
            write_atomic(args.out, text)
        except OSError as e:
            sys.stderr.write("前提: --out に書けない（%s）\n" % e)
    return rc


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as e:  # noqa: BLE001 — 終了コード 5 に寄せる（1 は「食い違い」と衝突する）
        sys.stderr.write("想定外: %s: %s\n" % (type(e).__name__, e))
        sys.exit(5)
