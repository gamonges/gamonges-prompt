// release-video の動くカード・図の描画エンジン。render.py card が cards/<id>.html に埋める。
// 時刻 t を渡すと絵が一意に決まる（Date・Math.random・CSS の transition・animation を使わない）。
// 台本の検証は python（rv_common._validate_card）が正本。ここは検証済みの入力を受け、
// 解釈できないもの（検証の漏れ）は ready の前に errors に積む。render(t) は errors を増やさない。
// 描けるが見た目が崩れうるもの（ラベルの切り詰め・箱の重なり・格子の外・本文と図の重なり）は warnings に積む。
(function () {
  "use strict";
  var RV = (window.RV = { ready: false, errors: [], warnings: [], render: function () {} });
  var C = window.__rvCard;
  var GRID = { x: 160, y: 440, w: 1600, h: 540 };
  var BOX = { w: 240, h: 120, pad: 12 };
  var LABEL = { max: 36, min: 24, lines: 2, lineHeight: 1.25 };
  var DOT = { r: 14, labelMax: 36, labelMin: 24, labelWidth: 480 };
  var HEAD = 20;
  var SVGNS = "http://www.w3.org/2000/svg";

  function ease(p) {
    return p < 0.5 ? 4 * p * p * p : 1 - Math.pow(-2 * p + 2, 3) / 2;
  }
  // 動作の進み（0〜1）。t が終わり（at + dur と同じ式の値）以上なら必ず 1（最後のコマで完了した絵にする）
  function prog(st, t) {
    if (t >= st.at + st.dur) return 1;
    if (t <= st.at) return 0;
    return ease((t - st.at) / st.dur);
  }
  function lerp(a, b, p) {
    return a + (b - a) * p;
  }
  function center(at) {
    var cw = GRID.w / C.grid.cols;
    var ch = GRID.h / C.grid.rows;
    return [GRID.x + (at[0] + 0.5) * cw, GRID.y + (at[1] + 0.5) * ch];
  }
  function svg(tag, attrs) {
    var e = document.createElementNS(SVGNS, tag);
    for (var k in attrs) e.setAttribute(k, attrs[k]);
    return e;
  }
  function err(msg) {
    RV.errors.push(C && C.id ? C.id + ": " + msg : msg);
  }
  function warn(msg) {
    RV.warnings.push(C.id + msg);
  }

  // id を鍵にする辞書は継承なしで作る（{} だと constructor・toString などの id が継承のプロパティに当たる）
  var nodes = Object.create(null); // id → {def, el, label}
  var edges = Object.create(null); // id → {def, line, head}
  var texts = Object.create(null); // id → 要素（kicker・sub・lines・lines.<n>）
  var flows = []; // {st, ids, dot, text}
  var steps = [];
  var hasShow = Object.create(null);

  function setup() {
    if (!C || typeof C !== "object") {
      err("window.__rvCard が無い");
      return;
    }
    steps = (C.steps || []).map(function (st, i) {
      return { i: i, do: st.do, id: st.id, at: st.at, dur: st.dur, to: st.to, set: st.set, label: st.label };
    });
    // at の昇順（同じ at は書いた順）に畳み込む
    steps.sort(function (a, b) {
      return a.at - b.at || a.i - b.i;
    });
    var els = document.querySelectorAll("[data-rv]");
    for (var i = 0; i < els.length; i++) texts[els[i].getAttribute("data-rv")] = els[i];
    if (C.nodes) buildDiagram();
    steps.forEach(function (st) {
      if (st.do === "show") hasShow[st.id] = true;
      var ok;
      if (st.do === "flow") {
        var ids = Array.isArray(st.id) ? st.id : [st.id];
        ok = ids.length > 0 && ids.every(function (x) { return edges[x]; });
      } else if (st.do === "move" || st.do === "text") {
        ok = !!nodes[st.id];
      } else {
        ok = ["show", "hide", "emph"].indexOf(st.do) >= 0 && !!(texts[st.id] || nodes[st.id] || edges[st.id]);
      }
      if (!ok) err("steps[" + st.i + "]: 解釈できない（" + st.do + " " + JSON.stringify(st.id) + "）");
    });
  }

  function buildDiagram() {
    if (!C.grid) {
      err("nodes があるのに grid が無い");
      return;
    }
    var layer = document.createElement("div");
    layer.id = "rv-d";
    var s = svg("svg", { width: 1920, height: 1080, viewBox: "0 0 1920 1080" });
    layer.appendChild(s);
    C.nodes.forEach(function (n) {
      var el = document.createElement("div");
      el.className = "rv-n";
      el.setAttribute("data-rv", n.id);
      var lab = document.createElement("div");
      lab.className = "rv-l";
      el.appendChild(lab);
      layer.appendChild(el);
      nodes[n.id] = { def: n, el: el, label: lab, texts: Object.create(null) };
    });
    (C.edges || []).forEach(function (e) {
      if (!nodes[e.from] || !nodes[e.to]) {
        err("edges " + e.id + ": 端点の箱が無い");
        return;
      }
      var g = svg("g", { "data-rv": e.id });
      var line = svg("line", { stroke: C.colors.accent, "stroke-width": 6, "stroke-linecap": "round" });
      var head = svg("polygon", { fill: C.colors.accent });
      g.appendChild(line);
      g.appendChild(head);
      s.appendChild(g);
      edges[e.id] = { def: e, g: g, line: line, head: head };
    });
    steps.forEach(function (st) {
      if (st.do !== "flow") return;
      var g = svg("g", {});
      var dot = svg("circle", { r: DOT.r, fill: C.colors.emphasis });
      var tx = svg("text", { "text-anchor": "middle", fill: "currentColor", "font-weight": 600 });
      tx.textContent = typeof st.label === "string" ? st.label : "";
      g.appendChild(dot);
      g.appendChild(tx);
      s.appendChild(g);
      flows.push({ st: st, ids: Array.isArray(st.id) ? st.id : [st.id], g: g, dot: dot, text: tx });
    });
    document.body.appendChild(layer);
  }

  // ---------------------------------------------------------------- ラベルの大きさ（ready の前に 1 回だけ）
  var measureCtx = null;
  var family = "";
  function width(s, size) {
    measureCtx.font = "600 " + size + "px " + family;
    return measureCtx.measureText(s).width;
  }
  // 1 文字ずつの貪欲法で折り返す（日本語に語の切れ目が無いため。空白も 1 文字として残す）
  function wrap(chars, size, maxW) {
    var lines = [];
    var cur = "";
    for (var i = 0; i < chars.length; i++) {
      if (cur && width(cur + chars[i], size) > maxW) {
        lines.push(cur);
        cur = chars[i];
      } else {
        cur += chars[i];
      }
    }
    lines.push(cur);
    return lines;
  }
  function fits(chars, size) {
    return wrap(chars, size, BOX.w - 2 * BOX.pad).length <= LABEL.lines;
  }
  function fitLabels() {
    var canvas = document.createElement("canvas");
    measureCtx = canvas.getContext("2d");
    family = getComputedStyle(document.body).fontFamily;
    var all = []; // {node, text}
    Object.keys(nodes).forEach(function (id) {
      all.push({ node: id, text: nodes[id].def.label });
    });
    steps.forEach(function (st) {
      if (st.do === "text" && nodes[st.id]) all.push({ node: st.id, text: st.set });
    });
    var size = LABEL.min;
    for (var s = LABEL.max; s >= LABEL.min; s--) {
      if (all.every(function (a) { return fits(Array.from(a.text), s); })) {
        size = s;
        break;
      }
    }
    LABEL.size = size;
    all.forEach(function (a) {
      var chars = Array.from(a.text);
      var shown = chars;
      if (!fits(chars, size)) {
        var k = chars.length - 1;
        while (k > 0 && !fits(chars.slice(0, k).concat(["…"]), size)) k--;
        shown = chars.slice(0, k).concat(["…"]);
        warn("/" + a.node + ": ラベル「" + a.text + "」を " + k + " 字で切った（下限 " + LABEL.min + "px・" + LABEL.lines + " 行）");
      }
      nodes[a.node].texts[a.text] = wrap(shown, size, BOX.w - 2 * BOX.pad);
    });
    flows.forEach(function (f) {
      var t = f.text.textContent;
      var fs = DOT.labelMin;
      for (var s = DOT.labelMax; s >= DOT.labelMin; s--) {
        if (width(t, s) <= DOT.labelWidth) {
          fs = s;
          break;
        }
      }
      if (t && width(t, fs) > DOT.labelWidth) {
        warn("/" + f.ids.join("+") + ": 点のラベル「" + t + "」が " + DOT.labelMin + "px でも 1 行（幅 " + DOT.labelWidth + "px）に入らない");
      }
      f.text.setAttribute("font-size", fs);
    });
  }
  function setLabel(n, text) {
    if (n.shown === text) return;
    n.shown = text;
    var lines = n.texts[text] || [text];
    n.label.textContent = "";
    lines.forEach(function (l) {
      var sp = document.createElement("span");
      sp.textContent = l;
      n.label.appendChild(sp);
    });
    n.label.style.fontSize = LABEL.size + "px";
  }

  // ---------------------------------------------------------------- 時刻 t の状態
  function visible(id, t) {
    var v = hasShow[id] ? 0 : 1;
    steps.forEach(function (st) {
      if (st.id !== id || (st.do !== "show" && st.do !== "hide") || t < st.at) return;
      v = lerp(v, st.do === "show" ? 1 : 0, prog(st, t));
    });
    return v;
  }
  function emphasis(id, t) {
    var on = false;
    var pulse = 0;
    steps.forEach(function (st) {
      if (st.id !== id || st.do !== "emph" || t < st.at) return;
      on = true;
      var p = t >= st.at + st.dur ? 1 : (t - st.at) / st.dur;
      pulse = Math.max(pulse, Math.sin(Math.PI * p));
    });
    return { on: on, scale: 1 + 0.12 * pulse };
  }
  function posAt(id, t) {
    var at = nodes[id].def.at.slice();
    steps.forEach(function (st) {
      if (st.id !== id || st.do !== "move" || t < st.at) return;
      var p = prog(st, t);
      at = [lerp(at[0], st.to[0], p), lerp(at[1], st.to[1], p)];
    });
    return center(at);
  }
  function labelAt(id, t) {
    var text = nodes[id].def.label;
    var alpha = 1;
    steps.forEach(function (st) {
      if (st.id !== id || st.do !== "text" || t < st.at) return;
      var p = t >= st.at + st.dur ? 1 : (t - st.at) / st.dur;
      if (p < 0.5) {
        alpha = 1 - ease(p * 2);
      } else {
        text = st.set;
        alpha = ease(p * 2 - 1);
      }
    });
    return { text: text, alpha: alpha };
  }
  // 箱の中心から中心への線を、両端の箱の縁で切った端点。縁は emph で拡大した大きさ（端ごとに拡大率が違う）
  function ends(e, t) {
    var a = posAt(e.def.from, t);
    var b = posAt(e.def.to, t);
    var dx = b[0] - a[0];
    var dy = b[1] - a[1];
    function cut(s) {
      return Math.min(dx ? (BOX.w / 2) * s / Math.abs(dx) : Infinity, dy ? (BOX.h / 2) * s / Math.abs(dy) : Infinity);
    }
    var fa = cut(emphasis(e.def.from, t).scale);
    var fb = cut(emphasis(e.def.to, t).scale);
    if (!isFinite(fa) || !isFinite(fb) || fa + fb >= 1) return [a, a];
    return [[a[0] + dx * fa, a[1] + dy * fa], [b[0] - dx * fb, b[1] - dy * fb]];
  }
  function grown(id, t) {
    var g = hasShow[id] ? 0 : 1;
    steps.forEach(function (st) {
      if (st.id !== id || st.do !== "show" || t < st.at) return;
      g = lerp(g, 1, prog(st, t));
    });
    return g;
  }
  function hidden(id, t) {
    var a = 1;
    steps.forEach(function (st) {
      if (st.id !== id || (st.do !== "hide" && st.do !== "show") || t < st.at) return;
      if (st.do === "hide") a = lerp(a, 0, prog(st, t));
      else a = lerp(a, 1, prog(st, t));
    });
    return a;
  }

  function render(t) {
    Object.keys(texts).forEach(function (id) {
      if (nodes[id] || edges[id]) return;
      var el = texts[id];
      el.style.opacity = String(visible(id, t));
      var em = emphasis(id, t);
      if (em.on) {
        el.style.color = C.colors.emphasis;
        el.style.transform = "scale(" + em.scale + ")";
      } else {
        el.style.removeProperty("color");
        el.style.removeProperty("transform");
      }
    });
    Object.keys(nodes).forEach(function (id) {
      var n = nodes[id];
      var c = posAt(id, t);
      var em = emphasis(id, t);
      n.el.style.opacity = String(visible(id, t));
      n.el.style.transform = "translate(" + (c[0] - BOX.w / 2) + "px," + (c[1] - BOX.h / 2) + "px) scale(" + em.scale + ")";
      n.el.style.borderColor = em.on ? C.colors.emphasis : C.colors.accent;
      var lab = labelAt(id, t);
      setLabel(n, lab.text);
      n.label.style.opacity = String(lab.alpha);
    });
    Object.keys(edges).forEach(function (id) {
      var e = edges[id];
      var p = ends(e, t);
      var len = Math.hypot(p[1][0] - p[0][0], p[1][1] - p[0][1]);
      var g = grown(id, t);
      var em = emphasis(id, t);
      var color = em.on ? C.colors.emphasis : C.colors.accent;
      var ux = len ? (p[1][0] - p[0][0]) / len : 0;
      var uy = len ? (p[1][1] - p[0][1]) / len : 0;
      var head = HEAD * em.scale;
      var tip = [p[0][0] + ux * len * g, p[0][1] + uy * len * g];
      var base = [tip[0] - ux * head, tip[1] - uy * head];
      // 線は始点から矢じりの根元まで（伸びた長さが矢じりより短い間は矢じりだけ）
      var lineEnd = len * g >= head ? base : p[0];
      e.line.setAttribute("x1", p[0][0]);
      e.line.setAttribute("y1", p[0][1]);
      e.line.setAttribute("x2", lineEnd[0]);
      e.line.setAttribute("y2", lineEnd[1]);
      e.line.setAttribute("stroke", color);
      e.line.setAttribute("stroke-width", 6 * em.scale);
      e.head.setAttribute("points", [
        tip[0] + "," + tip[1],
        base[0] - uy * head * 0.6 + "," + (base[1] + ux * head * 0.6),
        base[0] + uy * head * 0.6 + "," + (base[1] - ux * head * 0.6),
      ].join(" "));
      e.head.setAttribute("fill", color);
      e.head.style.opacity = String(g > 0 ? 1 : 0);
      e.g.style.opacity = String(g > 0 ? hidden(id, t) : 0);
    });
    flows.forEach(function (f) {
      var st = f.st;
      // 点は動きの途中の表現なので、終わりの時刻ちょうど（最後のコマになりうる）で消す
      if (t < st.at || t >= st.at + st.dur) {
        f.g.style.opacity = "0";
        return;
      }
      // 矢印を続けて流すときは、前の矢印の終点から次の矢印の始点（間の箱の中）も 1 区間にした折れ線に沿って進む
      var pts = [];
      f.ids.forEach(function (id) {
        var s = ends(edges[id], t);
        pts.push(s[0], s[1]);
      });
      var lens = [];
      for (var i = 1; i < pts.length; i++) lens.push(Math.hypot(pts[i][0] - pts[i - 1][0], pts[i][1] - pts[i - 1][1]));
      var total = lens.reduce(function (a, b) { return a + b; }, 0);
      var d = total * prog(st, t);
      var k = 0;
      while (k < lens.length - 1 && d > lens[k]) {
        d -= lens[k];
        k++;
      }
      var q = lens[k] ? Math.min(1, d / lens[k]) : 0;
      var x = lerp(pts[k][0], pts[k + 1][0], q);
      var y = lerp(pts[k][1], pts[k + 1][1], q);
      f.dot.setAttribute("cx", x);
      f.dot.setAttribute("cy", y);
      f.text.setAttribute("x", x);
      f.text.setAttribute("y", y - DOT.r - 12);
      f.g.style.opacity = "1";
    });
  }

  // ---------------------------------------------------------------- 警告（ready の前に 1 回だけ）
  function checkLayout() {
    if (!C.grid) return;
    var cols = C.grid.cols;
    var rows = C.grid.rows;
    function outside(where, at) {
      if (at[0] < 0 || at[0] > cols - 1 || at[1] < 0 || at[1] > rows - 1) {
        warn("/" + where + ": 番地 [" + at[0] + ", " + at[1] + "] が格子（" + cols + " 列 × " + rows + " 行）の外");
      }
    }
    Object.keys(nodes).forEach(function (id) { outside(id, nodes[id].def.at); });
    steps.forEach(function (st) { if (st.do === "move" && nodes[st.id]) outside(st.id, st.to); });
    var times = [0];
    steps.forEach(function (st) { times.push(st.at, st.at + st.dur); });
    var ids = Object.keys(nodes);
    var seen = Object.create(null);
    times.forEach(function (t) {
      for (var i = 0; i < ids.length; i++) {
        for (var j = i + 1; j < ids.length; j++) {
          var key = ids[i] + "・" + ids[j];
          if (seen[key]) continue;
          var a = posAt(ids[i], t);
          var b = posAt(ids[j], t);
          if (Math.abs(a[0] - b[0]) < BOX.w && Math.abs(a[1] - b[1]) < BOX.h) {
            seen[key] = true;
            warn("/" + key + ": 箱が重なる（t=" + t + "）");
          }
        }
      }
    });
    var bottom = 0;
    ["kicker", "lines", "sub"].forEach(function (id) {
      if (texts[id]) bottom = Math.max(bottom, texts[id].getBoundingClientRect().bottom);
    });
    if (bottom > GRID.y) {
      warn(": 本文の下端（" + Math.round(bottom) + "px）が図の上端（" + GRID.y + "px）より下にある");
    }
  }

  try {
    setup();
  } catch (e) {
    err("解釈できない（" + e + "）");
  }
  RV.render = function (t) {
    if (!RV.errors.length) render(t);
  };
  var fonts = document.fonts && document.fonts.ready ? document.fonts.ready : Promise.resolve();
  fonts.then(function () {
    try {
      if (!RV.errors.length) {
        fitLabels();
        checkLayout();
        render(0);
      }
    } catch (e) {
      err("解釈できない（" + e + "）");
    }
    RV.ready = true;
  });
})();
