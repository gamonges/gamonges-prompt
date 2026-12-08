#!/usr/bin/env python3
"""stg-preflight のテスト用の偽の Redash gateway（MCP の streamable HTTP。応答は SSE の JSON-RPC）。

    fake_gateway.py <scenario.json> <port の書き出し先> <要求ログ>

127.0.0.1 の空きポートで待ち、受けた要求を JSON 1 行ずつ要求ログに足す。同時に処理した要求の最大数は
<要求ログ>.max に書く。シナリオの形は test-stg-preflight.sh を見る。標準ライブラリだけ。
"""
import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

scenario = json.load(open(sys.argv[1], encoding="utf-8"))
port_file, log_file = sys.argv[2], sys.argv[3]
lock = threading.Lock()
state = {"next_id": 100, "queries": {}, "active": 0, "max": 0}


class DropConnection(Exception):
    """応答を返さずに接続を閉じる（execute の送信後の切断を再現する）"""


def log(entry):
    with lock:
        with open(log_file, "a", encoding="utf-8") as f:
            f.write(json.dumps(entry, ensure_ascii=False) + "\n")


def text_result(rid, obj, is_error=False):
    body = obj if isinstance(obj, str) else json.dumps(obj, ensure_ascii=False)
    res = {"content": [{"type": "text", "text": body}]}
    if is_error:
        res["isError"] = True
    return {"jsonrpc": "2.0", "id": rid, "result": res}


def pick_rows(sql, params):
    if "rolsuper" in sql:
        return [scenario.get("readonly", {"su": False, "ro": "on", "w": 0})], scenario.get("readonly_delay"), scenario.get("readonly_error")
    for rule in scenario.get("rules", []):
        if rule["match"] in sql:
            org = params.get("org")
            val = rule.get("by_org", {}).get(org, rule.get("default", 0))
            rows = rule["raw_rows"] if "raw_rows" in rule else [{"n": val}]
            return rows, rule.get("delay"), rule.get("error")
    return [{"n": 0}], None, None


def call(rid, name, args):
    if name == "create_redash_query":
        ce = scenario.get("create_error")
        if ce == "jobtimeout":
            return text_result(rid, "job did not finish: timed out", True)
        if ce == "badtext":
            return text_result(rid, "not json")
        with lock:
            qid = state["next_id"]
            state["next_id"] += 1
            state["queries"][qid] = args["query"]
            state.setdefault("names", {})[qid] = args["name"]
        return text_result(rid, {"id": qid, "name": args["name"]})
    if name == "list_redash_queries":
        if scenario.get("list_error"):
            return text_result(rid, scenario["list_error"] if isinstance(scenario["list_error"], str) else "boom", True)
        if "list_raw" in scenario:
            return text_result(rid, scenario["list_raw"])
        items = list(scenario.get("existing", []))
        return text_result(rid, items)
    if name == "execute_redash_query":
        qid = args["query_id"]
        sql = state["queries"].get(qid)
        if sql is None:
            for it in scenario.get("existing", []):
                if it["id"] == qid:
                    sql = it.get("query", "")
        if sql is None:
            return text_result(rid, "unknown query_id", True)
        params = args.get("parameters", {})
        rows, delay, error = pick_rows(sql or "", params)
        if delay:
            time.sleep(delay)
        if error == "iserror":
            return text_result(rid, "boom", True)
        if error == "dberr":
            return text_result(rid, "error: column x does not exist", True)
        if error == "jobtimeout":
            return text_result(rid, "job did not finish: timed out while polling", True)
        if error == "rpctimeout":
            return {"jsonrpc": "2.0", "id": rid, "error": {"code": -32000, "message": "Timeout waiting for job"}}
        if error == "drop":
            raise DropConnection()
        if error == "wrongid":
            return {"jsonrpc": "2.0", "id": "other-%s" % rid, "result": {}}
        if error == "nojob":
            return text_result(rid, {"job": {"status": 1}})
        if error == "badtext":
            return text_result(rid, "not json")
        if error == "rpc":
            return {"jsonrpc": "2.0", "id": rid, "error": {"code": -32000, "message": "boom"}}
        return text_result(rid, {"query_result": {"data": {"rows": rows}}})
    return {"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": "unknown tool"}}


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        req = json.loads(self.rfile.read(n) or b"{}")
        method = req.get("method")
        with lock:
            state["active"] += 1
            state["max"] = max(state["max"], state["active"])
            open(log_file + ".max", "w").write(str(state["max"]))
        try:
            entry = {"method": method}
            if method == "tools/call":
                p = req["params"]
                entry.update(tool=p["name"], args=p.get("arguments", {}))
            log(entry)
            if method == "notifications/initialized":
                self.send_response(202)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            if method == "initialize":
                res = {"jsonrpc": "2.0", "id": req["id"], "result": {"protocolVersion": "2025-06-18", "capabilities": {}}}
                if scenario.get("serverInfo", True):
                    res["result"]["serverInfo"] = {"name": "fake", "version": "0"}
            elif method == "tools/call":
                try:
                    res = call(req["id"], req["params"]["name"], req["params"].get("arguments", {}))
                except DropConnection:
                    self.close_connection = True
                    return
            else:
                res = {"jsonrpc": "2.0", "id": req.get("id"), "error": {"code": -32601, "message": "unknown"}}
            body = ("event: message\ndata: " + json.dumps(res, ensure_ascii=False) + "\n\n").encode("utf-8")
            try:
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass
        finally:
            with lock:
                state["active"] -= 1


srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
srv.daemon_threads = True
open(port_file, "w").write(str(srv.server_address[1]))
srv.serve_forever()
