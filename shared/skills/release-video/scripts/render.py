#!/usr/bin/env python3
# release-video のカード（cards/<id>.html）と重ね表示（overlay.js）を作り、rec.sh に埋める JSON 文字列を出す（jstr）。
# カードを撮る JS を書く（shoot）。動くカードのコマを mp4 にする（encode）。
# 編集したら: bash shared/scripts/tests/test-release-video.sh
# exit: 0=成功 / 1=入力やデータの誤り / 2=引数の誤り / 3=外部コマンドの失敗
import argparse
import json
import os
import re
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rv_common as rv  # noqa: E402


def cmd_card(args):
    ctx = rv.load_ctx(args.dir, args.profile)
    cards = [s for s in ctx.scenes if s["kind"] == "card"]
    credit = rv.credit_of(ctx)
    required = bool(ctx.voice and ctx.voice.get("terms", {}).get("credit_required"))
    if required and credit and not cards:
        raise rv.RvError("クレジットが要るのに kind: card のシーンが無く、載せる場所が無い")
    outdir = os.path.join(ctx.dir, "cards")
    for sc in cards:
        rv.atomic_write(os.path.join(outdir, sc["id"] + ".html"), rv.card_html(ctx, sc))
    print("card: %d 枚の html を作った（%s）。begin の後に png に撮り、確かめてから mark する" % (len(cards), outdir))
    return 0


# 撮るページそのもの（goto の応答の本文）の sha-256 を、対象の html の sha と照合する（127.0.0.1 は secure context）。
# 取り直して照合すると、取り直すまでに配る中身が変わったとき、撮るページの取り違えを見逃す。
# 別の id・別の作業ディレクトリを配っているサーバーを開いたら、撮らずに例外にする
_SHOOT_HEAD = """async page => {
  const url = %(url)s;
  const sha = %(sha)s;
  const out = %(out)s;
%(times)s  await page.setViewportSize({width: 1920, height: 1080});
  const resp = await page.goto(url);
  if (!resp || !resp.ok()) throw new Error("shoot: 応答が取れない（" + url + "）");
  const body = (await resp.body()).toString("base64");
  const got = await page.evaluate(async b64 => {
    const s = atob(b64);
    const u = new Uint8Array(s.length);
    for (let i = 0; i < s.length; i++) u[i] = s.charCodeAt(i);
    return [...new Uint8Array(await crypto.subtle.digest("SHA-256", u))].map(x => x.toString(16).padStart(2, "0")).join("");
  }, body);
  if (got !== sha) throw new Error("shoot: 開いたページが対象の html でない（" + url + "）");
"""
# 描画エンジンの解釈の誤り（python の検証の漏れ）は撮る前に、念のため撮った後にも読み直して例外にする
_SHOOT_READY = """  await page.waitForFunction(() => window.RV && window.RV.ready, null, {timeout: 30000});
  const errs = await page.evaluate(() => window.RV.errors);
  if (errs.length) throw new Error("card-engine: " + errs.join(" / "));
"""
_SHOOT_AFTER = """  const errs2 = await page.evaluate(() => window.RV.errors);
  if (errs2.length) throw new Error("card-engine: " + errs2.join(" / "));
  return JSON.stringify({frames: %(frames)s, warnings: await page.evaluate(() => window.RV.warnings)});
}
"""
_SHOOT_MOTION = """  for (let i = 0; i < times.length; i++) {
    await page.evaluate(t => window.RV.render(t), times[i]);
    await page.screenshot({path: out + String(i).padStart(5, "0") + ".jpg", type: "jpeg", quality: 90});
  }
"""
_SHOOT_DIAGRAM = """  await page.evaluate(() => window.RV.render(0));
  await page.screenshot({path: out, type: "png"});
"""
_SHOOT_STATIC = """  await page.screenshot({path: out, type: "png"});
  return JSON.stringify({frames: 1, warnings: []});
}
"""


def _js(v):
    return json.dumps(v, ensure_ascii=True)


def cmd_shoot(args):
    if not 1 <= args.port <= 65535:
        raise rv.RvError("--port が 1〜65535 の整数でない: %d" % args.port, rv.EXIT_ARG)
    ctx = rv.load_ctx(args.dir, args.profile)
    sc = next((s for s in ctx.scenes if s["id"] == args.id), None)
    if sc is None:
        raise rv.RvError("id '%s' が scenes.json に無い" % args.id)
    if sc["kind"] != "card":
        raise rv.RvError("id '%s' の kind が %s で、カードでない" % (args.id, sc["kind"]))
    bad = rv.source_mismatch(ctx, "cards", sc)
    if bad:
        raise rv.RvError(bad)
    cards = os.path.join(ctx.dir, "cards")
    html_path = os.path.join(cards, sc["id"] + ".html")
    v = {"url": _js("http://127.0.0.1:%d/%s.html" % (args.port, sc["id"])), "sha": _js(rv.file_sha(html_path))}
    if rv.is_motion(sc):
        frames = os.path.join(cards, sc["id"] + ".frames")
        # 前の失敗で残ったコマを消してから撮る（encode が枚数を照合する）
        if os.path.isdir(frames):
            shutil.rmtree(frames)
        os.makedirs(frames)
        times = rv.frame_times(sc["card"])
        v.update(out=_js(frames + os.sep), times="  const times = %s;\n" % _js(times))
        js = (_SHOOT_HEAD % v) + _SHOOT_READY + _SHOOT_MOTION + (_SHOOT_AFTER % {"frames": "times.length"})
    else:
        v.update(out=_js(os.path.join(cards, rv.card_name(sc))), times="")
        if rv.has_diagram(sc):
            js = (_SHOOT_HEAD % v) + _SHOOT_READY + _SHOOT_DIAGRAM + (_SHOOT_AFTER % {"frames": "1"})
        else:
            js = (_SHOOT_HEAD % v) + _SHOOT_STATIC
    path = os.path.join(cards, sc["id"] + ".shoot.js")
    rv.atomic_write(path, js)
    print(path)
    return 0


def _frames_ok(names, n):
    """コマの名前がちょうど 00000.jpg からの n 枚か。%05d は 100000 から 6 桁になり文字列の順が数値の順と食い違うので、集合で比べる。"""
    return len(names) == n and set(names) == {"%05d.jpg" % i for i in range(n)}


def cmd_encode(args):
    ctx = rv.load_ctx(args.dir, args.profile)
    sc = next((s for s in ctx.scenes if s["id"] == args.id), None)
    if sc is None:
        raise rv.RvError("id '%s' が scenes.json に無い" % args.id)
    if not rv.is_motion(sc):
        raise rv.RvError("id '%s' は動くカード（steps のあるカード）でない" % args.id)
    cards = os.path.join(ctx.dir, "cards")
    frames = os.path.join(cards, sc["id"] + ".frames")
    n = rv.motion_frames(sc["card"])
    got = [x for x in os.listdir(frames) if x.endswith(".jpg")] if os.path.isdir(frames) else []
    # 足りないまま mp4 にすると短い映像が黙って記録され、尺が縮む
    if not _frames_ok(got, n):
        raise rv.RvError("コマが %d 枚（期待 %d 枚・00000.jpg〜%05d.jpg の連番）: %s。begin から撮り直す"
                         % (len(got), n, n - 1, frames))
    if not shutil.which("ffmpeg"):
        raise rv.fail_ext("ffmpeg が PATH に無い（導入の案内は recording.md）")
    out = os.path.join(cards, rv.card_name(sc))
    part = os.path.join(cards, sc["id"] + ".part.mp4")
    # 合成でもう 1 回 x264 を通るので、中間は高めの品質（crf 12）にする
    cmd = ["ffmpeg", "-y", "-hide_banner", "-loglevel", "error", "-framerate", "30", "-start_number", "0",
           "-i", os.path.join(frames, "%05d.jpg"), "-c:v", "libx264", "-preset", "veryfast", "-crf", "12",
           "-pix_fmt", "yuv420p", "-r", "30", part]
    try:
        rv.run_ffmpeg(cmd, "コマ → %s" % os.path.basename(out))
        os.replace(part, out)
    finally:
        if os.path.exists(part):
            os.unlink(part)
    shutil.rmtree(frames)
    print("encode: %s（%d コマ）。確かめてから mark する" % (out, n))
    return 0


def _node_ok():
    if not shutil.which("node"):
        return False
    try:
        r = subprocess.run(["node", "--version"], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except OSError:
        return False
    return r.returncode == 0


def check_patterns(patterns):
    for p in patterns:
        try:
            re.compile(p)
        except re.error as e:
            raise rv.RvError("blur_patterns: 式 %r が python で通らない（%s）" % (p, e))
    if not patterns:
        return "ぼかしの式なし"
    if not _node_ok():
        return "JS での検証を省略（node が無い）"
    prog = "for (const p of process.argv.slice(1)) new RegExp(p, 'i')"
    r = subprocess.run(["node", "-e", prog, "--"] + list(patterns),
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True)
    if r.returncode != 0:
        first = ((r.stderr or "").strip().splitlines() or ["不明"])[-1]
        raise rv.RvError("blur_patterns: JS の RegExp で通らない式がある（%s）" % first)
    return "JS でも検証した"


def cmd_overlay(args):
    ctx = rv.load_ctx(args.dir, args.profile, need_scenes=False)
    note = check_patterns(ctx.eff["blur_patterns"])
    rv.atomic_write(os.path.join(ctx.dir, "overlay.js"), rv.overlay_text(ctx))
    print("overlay: overlay.js を作った（%s）" % note)
    return 0


def cmd_jstr(args):
    # 値を JS・JSON の文字列として安全に埋めるための出力。rec.sh はこれを変数へ代入してから使う。
    # ensure_ascii は U+2028・U+2029 を JS の行区切りにしないため
    if (args.value is None) == (args.telop is None):
        rv.die(rv.RvError("値か --telop <id> のどちらか 1 つを渡す", rv.EXIT_ARG))
    value = args.value
    if args.telop is not None:
        ctx = rv.load_ctx(args.dir, args.profile)
        sc = next((s for s in ctx.scenes if s["id"] == args.telop), None)
        if sc is None:
            raise rv.RvError("id '%s' が scenes.json に無い" % args.telop)
        value = sc["telop"]
    print(json.dumps(value, ensure_ascii=True))
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(prog="render.py", description="release-video のカードと重ね表示")
    sub = ap.add_subparsers(dest="cmd")
    sub.required = True
    for name, fn in (("card", cmd_card), ("overlay", cmd_overlay), ("jstr", cmd_jstr), ("shoot", cmd_shoot),
                     ("encode", cmd_encode)):
        p = sub.add_parser(name)
        p.add_argument("--dir", default=None)
        p.add_argument("--profile", default=None)
        p.set_defaults(fn=fn)
        if name == "jstr":
            p.add_argument("value", nargs="?", default=None, help="JSON 文字列にする値")
            p.add_argument("--telop", default=None, help="scenes.json のこの id の telop を値にする")
        if name in ("shoot", "encode"):
            p.add_argument("--id", required=True)
        if name == "shoot":
            p.add_argument("--port", required=True, type=int, help="cards を配る 127.0.0.1 のサーバーの port")
    args = ap.parse_args(argv)
    try:
        return args.fn(args)
    except rv.RvError as e:
        rv.die(e)
    except OSError as e:
        rv.die(rv.RvError("ファイルを読み書きできない（%s）" % e))


if __name__ == "__main__":
    sys.exit(main())
