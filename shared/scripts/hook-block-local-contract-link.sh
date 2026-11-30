#!/usr/bin/env bash
# PreToolUse hook: 依存宣言が link: / file: のままの package.json を commit しようとしたら deny
# 公式: https://code.claude.com/docs/en/hooks
# matcher: "Bash" 限定で settings.json から登録
#
# 位置づけ: link-contract.sh が張る git update-index --skip-worktree が第一ガードで、
# 本 hook は 2 枚目（それを張り忘れた場合と、他経路で link: / file: が混入した場合）。
# hook は Claude Code の Bash 経路しか守れず、手動 commit / IDE / lefthook / wrapper 経由の
# commit を素通しするため、単独では「最後の防波堤」を名乗れない。
#
# パッケージ名もリポジトリパスも持たない汎用パターンで判定する:
#   - settings.json は PUBLIC リポジトリにコミットされるため、引数にパスを書けない
#   - Claude Code は settings.json env の ${VAR} 展開を非サポートで、hook プロセスが
#     ~/.zshrc を source する保証も無いため、環境変数でも渡せない
#   - pnpm workspace は workspace: プロトコルを使うので、コミットされた package.json の
#     link: / file: はほぼ常に事故。汎用にすると適用範囲も広がる
#
# 検出は deny（確認ではない。Claude・Codex とも同じ）。file: を正規に使う commit は、ユーザーに確認したうえで
# 同じ単純コマンドの先頭に ALLOW_LOCAL_LINK=1 を付けて通す（hook-block-full-test.sh の ALLOW_FULL_TEST=1 と同じ形）。
# commit 先を静的に特定できないときは検査しない（ask も出さない）。30 日の実データで ask 58 件・検出 0 件だった

set -euo pipefail

INPUT=$(cat)
# malformed JSON は silent miss を生むため非ゼロ終了して可観測化
# オブジェクトでない入力（配列・tool_input が false 等）も止める。jq -e . は通し、後続の jq が exit 5 で落ちて素通しする
if ! echo "$INPUT" | jq -e 'type == "object" and ((.tool_input | type) | . == "object" or . == "null")' >/dev/null 2>&1; then
  echo "$(basename "$0"): malformed input JSON" >&2
  exit 2
fi
COMMAND=$(echo "$INPUT" | jq -r '.tool_input.command // ""')
CWD=$(echo "$INPUT" | jq -r '.cwd // ""')

trace() {
  if [[ -n "${CLAUDE_CODE_HOOK_TRACE:-}" ]]; then
    mkdir -p ~/.claude/logs
    echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $(basename "$0") $*" >> ~/.claude/logs/hook-trace.log
  fi
}

# 検出したら deny を出す（理由の末尾に抜け道を足す）
block() {  # $1=理由
  jq -n --arg reason "$1 正規の file: 依存なら、ユーザーに確認したうえで git commit の先頭に ALLOW_LOCAL_LINK=1 を付けてください。" '{
    hookSpecificOutput: {
      hookEventName: "PreToolUse",
      permissionDecision: "deny",
      permissionDecisionReason: $reason
    }
  }'
}

# パターン照合はすべてここを通す。grep -q / head -1 のように読み手が早期終了すると、
# 書き手（git / echo / printf）がまだ書いている途中なら SIGPIPE で死んで 141 を返し、
# set -o pipefail (:L21) がパイプライン全体を 141 にする。マッチしているのに if が偽になり、
# ガードが黙って開く。実測では --name-only が 64 KB（パイプバッファ）を超えた時点で発生した。
#
# 「echo は builtin だから SIGPIPE を受けない」は成立しない。bash はパイプラインの builtin も
# サブシェルとして fork するため、外部コマンドと同じく死ぬ。したがって「変数に受けてから
# printf | grep -q」では塞がらず、早期終了そのものをやめる必要がある。
# grep -c は入力を読み切るので SIGPIPE が起きず、|| true で「マッチ 0 件 = exit 1」も吸収する
matches() {  # $1=入力, $2=拡張正規表現
  [[ "$(printf '%s\n' "$1" | grep -cE "$2" || true)" -gt 0 ]]
}

if [[ -z "$COMMAND" ]]; then
  exit 0
fi

# パス引数のパターン。引用符付きの候補を先に並べるのは、スペースを含むパスを途中で切らないため。
# 切ると (a) git commit の判定でオプションを読み飛ばせず `commit` に到達できない、
# (b) 基点が誤ったパスになり手順 4 の足切りで素通しする（どちらも fail-open）。
# 3 つ目の候補が `\ ` でエスケープした空白を含むのは、bash で最も普通の書き方だから
# （`cd /path/my\ repo`）。引用符の 2 形だけを見ていた頃はこの形を途中で切っていた
PATH_ARG='("[^"]*"|'"'"'[^'"'"']*'"'"'|(\\.|[^[:space:]\\])+)'
GIT_GLOBAL_OPT="(-[Cc][[:space:]]+$PATH_ARG|--[^[:space:]]+)"

# 1. git commit か判定する（コマンド境界を考慮。git の後に来られるのはグローバルオプションのみに絞り、
#    `git add foo commit` のような偽陽性を避ける）。
#
#    先頭境界は「英数字・記号の一部以外」まで緩める。区切り文字だけを許すと
#    `VAR=x git commit` / `sudo git commit` / `if true; then git commit; fi` が素通しし、
#    1 つ目の形はこの repo のテスト自身が fixture 生成に使っている。
#    末尾境界も区切り文字まで広げる。空白か行末だけを許すと `echo $(git commit)` の
#    閉じ括弧や `git commit;` のセミコロンで落ち、直上のコメントが「防げる」と書いていた形が
#    まさに素通ししていた。
#
#    既知の残存穴: フルパス起動 `/usr/bin/git commit` は検知しない（除外文字に / を含むため）。
#    外すとパス中の git を拾って過剰検知が増えるので、トレードオフとして塞がない
GIT_COMMIT_RE="(^|[^A-Za-z0-9_./-])[[:space:]]*git[[:space:]]+(${GIT_GLOBAL_OPT}[[:space:]]+)*commit([[:space:]]|[;&|)\`]|\$)"
if ! matches "$COMMAND" "$GIT_COMMIT_RE"; then
  exit 0
fi

extract_path() {
  local raw="$1"
  # 引用符を外す（'path' / "path" の両方）
  raw="${raw%\"}"; raw="${raw#\"}"
  raw="${raw%\'}"; raw="${raw#\'}"
  if [[ "$raw" == *'$'* || "$raw" == *'`'* || -z "$raw" ]]; then
    echo ""
    return
  fi
  # バックスラッシュエスケープを外す（`cd /path/my\ repo` → `/path/my repo`）。
  # $ / backtick の判定より後に置くのは、`\$` のような形を先に「展開できない」として
  # 弾いておくため。順序を入れ替えるとリテラル化された $ が展開対象に見えてしまう
  raw=$(printf '%s' "$raw" | sed -E 's/\\(.)/\1/g')
  # ~ は hook プロセスと同じ HOME で展開して差し支えない
  raw="${raw/#\~/$HOME}"
  echo "$raw"
}

resolve_base() {
  local candidate="$1"
  if [[ "$candidate" == /* ]]; then
    echo "$candidate"
  elif [[ -n "$CWD" ]]; then
    echo "$CWD/$candidate"
  else
    echo ""
  fi
}

count_matches() {
  if [[ -z "$1" ]]; then
    echo 0
  else
    printf '%s\n' "$1" | wc -l | tr -d ' '
  fi
}

# 先頭に付く区切り文字（; & | と、サブシェルの開き括弧）と空白を落としてから cd を落とす。
# 1 回の貪欲マッチ（s/^.*cd[[:space:]]+//）で済ませるとパス中の "cd " で切れる
# （例: /path/abcd efg → efg）。アンカーを効かせ、剥がす対象を 2 段に分けて明示する
strip_cd_prefix() {
  printf '%s\n' "$1" | sed -E 's/^[;&|(]?[[:space:]]*cd[[:space:]]+//'
}

# 解決した基点を採用してよいか。実在するディレクトリであることを条件にするのは、
# 静的に解決できない形（cd - のような直前ディレクトリ参照、タイプミス、取り逃した展開）を
# まとめて「確定できなかった」に落とすため。存在しないパスを基点にすると、足切りが
# そこに pnpm-lock.yaml を見つけられず「pnpm 非使用」と誤判定して素通しする
usable_base() {
  [[ -n "$1" && -d "$1" ]]
}

# サブシェル形 ( cd repo && git commit ) は本 repo の script 自身が使う記法なので、
# 先頭の許容文字に開き括弧を含める
CD_RE="(^|[;&|(])[[:space:]]*cd[[:space:]]+$PATH_ARG"
GIT_C_RE="git[[:space:]]+-C[[:space:]]+$PATH_ARG"

# 基点候補の抽出元は cd と git -C で分ける。cd は git commit の前に置かれる別コマンドなので
# 位置関係が意味を持ち、-C は git commit 呼び出しそのものの引数なので呼び出しの内側にある。
# 対称に扱って両方をコマンド全体から取ると、git commit より後ろの cd が基点を上書きする。
# 逆に両方を手前 (prefix) から取ると、git -C <path> commit の -C はマッチの内側にあるため
# 基点解決が働かなくなる。どちらも足切りを「pnpm 非使用」に倒して素通しさせる
#
# この正規表現を bash の [[ =~ ]] で照合してはならない。grep は行単位、bash は文字列全体で
# ^ を解釈するため、改行区切りの git commit が bash 側で一致せず hook が丸ごとスキップされる。
# 境界クラスに改行を足す回避も、改行入りパターンを grep が複数パターンとして解釈するので採れない

# 1 つの `git commit` 一致について手順 2-9 を実行する。
# 戻り値: 0 = deny を出していない（次の一致へ進んでよい） / 1 = deny を出した（打ち切る）。
# 一致ごとに独立した基点を持つため、状態はすべて local にする
check_commit() {  # $1=git commit の一致文字列
  local matched="$1"
  local prefix base base_resolved GIT_C_MATCHES CD_MATCHES extracted resolved toplevel
  local COMMIT_ARGS scope_label changed pkg_diff lock_diff ws_diff commit_dir
  local -a DIFF_SCOPE

  # 2-3. 基点を決める。既定は .cwd で、コマンドから静的に抽出できれば上書きする。
  #      $ やバッククォートを含むパスは展開できないので「確定できていない」として扱う
  base="$CWD"
  base_resolved=1

  # リテラルの最初の出現で切るため、同じ文字列が手前にあると prefix が短くなる。
  # その場合の結果は「基点を上書きしない」= 安全側
  # 手前と後ろは、一致のループが読み進めた位置から取る（MATCH_PREFIX・MATCH_REST）。最初の出現で切ると、同じ
  # 一致文字列の 2 本目が 1 本目の手前（代入・cd）を拾う
  prefix="$MATCH_PREFIX"

  GIT_C_MATCHES=$(echo "$matched" | grep -oE "$GIT_C_RE" || true)
  CD_MATCHES=$(echo "$prefix" | grep -oE "$CD_RE" || true)

  # 基点の候補を 1 つに絞れないときは base を上書きしない（.cwd のまま残す）。
  # 誤った値で上書きすると、手順 4 の足切りがその誤った base を見て「pnpm 非使用」と判定し、
  # 手順 5 の fail-closed に到達する前に exit 0 する。フラグを立てるだけでは安全側に倒れない
  if [[ -n "$GIT_C_MATCHES" ]]; then
    if [[ "$(count_matches "$GIT_C_MATCHES")" -gt 1 ]]; then
      base_resolved=0
    else
      extracted=$(extract_path "$(echo "$GIT_C_MATCHES" | sed -E 's/^git[[:space:]]+-C[[:space:]]+//')")
      resolved=$(resolve_base "$extracted")
      if [[ -n "$extracted" ]] && usable_base "$resolved"; then
        base="$resolved"
      else
        base_resolved=0
      fi
    fi
  elif [[ -n "$CD_MATCHES" ]]; then
    if [[ "$(count_matches "$CD_MATCHES")" -gt 1 ]]; then
      base_resolved=0
    else
      extracted=$(extract_path "$(strip_cd_prefix "$CD_MATCHES")")
      resolved=$(resolve_base "$extracted")
      if [[ -n "$extracted" ]] && usable_base "$resolved"; then
        base="$resolved"
      else
        base_resolved=0
      fi
    fi
  fi

  # 基点をリポジトリルートへ解決する。守る対象は apps/<app>/package.json であり、その app
  # ディレクトリで作業して commit するのは例外ではなく主経路。サブディレクトリを起点に
  # pnpm-lock.yaml を探すと「pnpm 非使用」と誤判定してガードが全面素通しする。
  # 解決できない場合（git 管理外）は素通しでよい。ここを ask にすると非 git ディレクトリでの
  # commit 全般が ask になり、手順 4 が避けている ask 疲れを招く
  commit_dir="$base"
  if [[ -n "$base" ]] && toplevel=$(git -C "$base" rev-parse --show-toplevel 2>/dev/null); then
    base="$toplevel"
  fi

  # 4. 足切り: pnpm を使わないリポジトリは対象外。
  #    fail-closed（手順 5）より前に置く。逆順にすると、変数展開を含む commit が pnpm 非使用の
  #    リポジトリでも ask になり、日常的に出るプロンプトが「中身を読まずに承認する習慣」を育てる。
  #    それは fail-open とは別方向で、同じくガードを無効化する。
  #    基点が確定していない場合は .cwd を足切りの材料に使う（cd 先が pnpm リポジトリかは分からないが、
  #    コマンドを打った場所が pnpm と無縁なら、その commit も無縁である可能性が高い）
  if [[ -z "$base" || ! -f "$base/pnpm-lock.yaml" ]]; then
    trace "matched=false reason=not-pnpm-repo base=${base:-none}"
    return 0
  fi

  # 5. 基点を確定できていなければ検査しない（cwd の repo で代わりに判定すると、別の repo への正常な commit を
  #    deny しうる。deny は承認で進めない）。第一ガードは link-contract.sh の skip-worktree
  if [[ "$base_resolved" -eq 0 ]]; then
    trace "matched=false reason=base-unresolved-skip"
    return 0
  fi

  # 抜け道: 一致した git commit と同じ単純コマンドの先頭の代入に ALLOW_LOCAL_LINK=1 がある
  # 一致は先頭の境界の 1 文字（; や改行）から始まりうるので、それも含めて区切る
  # git の前が「引用・$・バッククォートを含まない単純な代入の並び」で、その中に ALLOW_LOCAL_LINK=1 があるときだけ。
  # echo の引数や、別の代入の引用された値の中の文字列を抜け道にしない
  local simple="${prefix}${matched:0:1}"
  simple="${simple##*[;&|(]}"
  simple="${simple##*$'\n'}"
  local allow_re='^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*=[^[:space:]"'"'"'`$]*[[:space:]]+)*ALLOW_LOCAL_LINK=1[[:space:]]+([A-Za-z_][A-Za-z0-9_]*=[^[:space:]"'"'"'`$]*[[:space:]]+)*$'
  if [[ "$simple " =~ $allow_re ]]; then
    trace "matched=false reason=allow-local-link"
    return 0
  fi

  # 6. commit の対象範囲を決める。
  #    commit -a / -am / --all は staged していない変更も取り込むため、--cached だけを見ると
  #    素通しする。link-contract.sh は skip-worktree の効能として commit -a を挙げており、
  #    本 hook はそれを張り忘れた場合の 2 枚目なので、この経路を見ないと 2 枚目の意味が薄れる。
  #    --amend は -a ではないので拾わない（2 文字目の - は [A-Za-z] に該当せず短縮形にマッチしない）
  #    起点は検出済みの $matched の直後にする。生の $COMMAND から `#*commit` で切ると最短一致に
  #    なり、`cd ~/repos/commit-abc && git commit` のようにパス中の commit で切れてスコープが化ける。
  #    さらにメッセージ本文で打ち切る。本文まで読むと `git commit -m "fix -a flag"` の -a に
  #    誤爆して diff HEAD に広がり、staged していない link: で ask が出る（過剰検知）
  COMMIT_ARGS="$MATCH_REST"
  COMMIT_ARGS="${COMMIT_ARGS%%[\"\']*}"
  if matches "$COMMIT_ARGS" '(^|[[:space:]])(--all([[:space:]]|=|$)|-[A-Za-z]*a[A-Za-z]*([[:space:]]|$))'; then
    DIFF_SCOPE=(diff HEAD)
    scope_label=diff-head
  else
    DIFF_SCOPE=(diff --cached)
    scope_label=diff-cached
  fi
  # --include（-i）は指定したパスの作業ツリーの変更に加えて staged も commit する。指定パスに絞らず、作業ツリーと
  # HEAD の差分の全体を見る（-a と同じ。指定パスの外の未ステージも見る分だけ広いが、止める側に広いだけ）
  local include=0
  if matches "$COMMIT_ARGS" '(^|[[:space:]])(--include([[:space:]]|=|$)|-[A-Za-z]*i[A-Za-z]*([[:space:]]|$))'; then
    include=1
    DIFF_SCOPE=(diff HEAD)
    scope_label=include
  fi
  # パスを指定した commit（git commit … -- <paths>）は、指定したパスの作業ツリーの内容だけを commit する。
  # index の他の staged を理由に止めない。読めない形（$・バッククォート・glob・引用）なら全体のまま（安全側）
  local -a PATHSPEC=()
  local commit_rest="$MATCH_REST"
  commit_rest="${commit_rest%%[;&|]*}"
  commit_rest="${commit_rest%%$'\n'*}"
  if [[ "$include" -eq 0 && " $commit_rest " == *" -- "* ]]; then
    local spec_text="${commit_rest#* -- }"
    if [[ "$spec_text" != *[\$\`*?\[\"\']* && -n "${spec_text// /}" ]]; then
      read -r -a PATHSPEC <<<"$spec_text"
      DIFF_SCOPE=(diff HEAD)
      scope_label=pathspec
    fi
  fi

  # 7. 対象に package.json / pnpm-lock.yaml が含まれるか
  if [[ ${#PATHSPEC[@]} -gt 0 ]]; then
    # パスは commit したディレクトリからの相対。出力の名前は repo のルートからの相対
    changed=$(git -C "$commit_dir" "${DIFF_SCOPE[@]}" --name-only -- "${PATHSPEC[@]}" 2>/dev/null) || {
      trace "matched=false reason=git-failed base=$base scope=$scope_label"
      return 0
    }
  elif ! changed=$(git -C "$base" "${DIFF_SCOPE[@]}" --name-only 2>/dev/null); then
    trace "matched=false reason=git-failed base=$base scope=$scope_label"
    return 0
  fi
  if ! matches "$changed" '(^|/)(package\.json|pnpm-lock\.yaml|pnpm-workspace\.yaml)$'; then
    trace "matched=false reason=no-manifest-changed base=$base scope=$scope_label"
    return 0
  fi

  # 8. 追加行に link: / file: の依存宣言があるか。既存行は事故ではないので追加行（^+）だけを見る。
  #    package.json と lockfile は表現が異なるため（"name": "link:..." と specifier: link:...）
  #    同じパターンを使い回すと lockfile 側が一致せず静かに素通しする。
  #    lockfile 側で見るのは specifier:（宣言）だけで version:（解決結果）は見ない。
  #    workspace 依存は version: link:../pkg という正しい姿を取るため、version: を見ると
  #    正常な commit で日常的に ask が出る。読まずに承認する習慣は fail-open と同じくガードを殺す。
  #
  #    対象は pnpm 8+ の lockfile 形式（specifier: 単数）に限る。v6-v7 の specifiers:（複数形）
  #    マップは対象外にしている。あちらは正常な workspace 依存も dependencies: セクションで
  #    link: を値に取り、行単位の grep ではセクションを判別できないため、拾おうとすると
  #    上と同じ過剰検知になる。v6-v7 でも pnpm link は package.json を書き換えるので、
  #    直上の package.json 検査で捕まる
  pkg_diff=$(scope_diff '*package.json' 'package\.json' || true)
  if matches "$pkg_diff" '^\+[^+].*"[^"]+"[[:space:]]*:[[:space:]]*"(link:|file:)'; then
    block "commit 対象の package.json に link: / file: のローカル依存宣言が含まれています。ローカル結合のまま commit すると CI の --frozen-lockfile が壊れます。unlink-contract.sh で復元してから commit してください。"
    trace "matched=true decision=deny reason=local-link-package-json base=$base scope=$scope_label"
    return 1
  fi

  lock_diff=$(scope_diff '*pnpm-lock.yaml' 'pnpm-lock\.yaml' || true)
  if matches "$lock_diff" '^\+[^+].*specifier:[[:space:]]*['"'"'"]?(link:|file:)'; then
    block "commit 対象の pnpm-lock.yaml に link: / file: のローカル解決が含まれています。ローカル結合のまま commit すると CI の --frozen-lockfile が壊れます。unlink-contract.sh で復元してから commit してください。"
    trace "matched=true decision=deny reason=local-link-lockfile base=$base scope=$scope_label"
    return 1
  fi

  # 9. pnpm-workspace.yaml の overrides。pnpm 10 以降の `pnpm link` は依存宣言を
  #    ここへ書くため、package.json / lockfile だけを見ると素通しする。
  #    非 workspace 形状ではこのファイルが新規作成されて index に無く、第一ガード
  #    （skip-worktree）を張れないため、その構成では本検査が唯一の防御になる
  ws_diff=$(scope_diff '*pnpm-workspace.yaml' 'pnpm-workspace\.yaml' || true)
  if matches "$ws_diff" '^\+[^+].*['"'"'"]?[^[:space:]'"'"'"]+['"'"'"]?:[[:space:]]*['"'"'"]?(link:|file:)'; then
    block "commit 対象の pnpm-workspace.yaml に link: / file: のローカル結合（overrides）が含まれています。ローカル結合のまま commit すると CI の --frozen-lockfile が壊れます。unlink-contract.sh で復元してから commit してください。"
    trace "matched=true decision=deny reason=local-link-workspace base=$base scope=$scope_label"
    return 1
  fi

  trace "matched=false reason=no-local-link base=$base"
  return 0
}

# 種類ごとの差分。パス指定の commit では、指定したパスの中で変わったファイルのうち、その種類のものだけを見る
# （git の pathspec は和なので、'*package.json' と指定したパスを並べると絞れない）
scope_diff() {  # $1=pathspec の glob, $2=ファイル名の正規表現。呼び出し元の base・DIFF_SCOPE・PATHSPEC・changed を使う
  if [[ ${#PATHSPEC[@]} -eq 0 ]]; then
    git -C "$base" "${DIFF_SCOPE[@]}" -- "$1" 2>/dev/null
    return
  fi
  local -a files=()
  local f
  while IFS= read -r f; do
    [[ -n "$f" ]] && files+=("$f")
  done < <(printf '%s\n' "$changed" | grep -E "(^|/)$2\$" || true)
  [[ ${#files[@]} -gt 0 ]] || return 0
  git -C "$base" "${DIFF_SCOPE[@]}" -- "${files[@]}" 2>/dev/null
}

# `git commit` の全一致を検査する。先頭一致だけを使うと、1 本目が非 pnpm リポジトリのときに
# 手順 4 の足切りで exit 0 し、`git -C <非pnpm> commit && git -C <pnpm> commit` の 2 本目が
# 守るべきリポジトリでも素通しする。
#
# head -1 を挟んではならない — 読み手が早期終了すると書き手が SIGPIPE で死に、pipefail + set -e
# でスクリプトごと落ちる。hook が無出力で終わると non-blocking 扱いになりガードが黙って開く。
# 同じ機序は grep -q でも起きる（早期終了するのが head か grep かの違いでしかない）ため、
# 真偽を返す照合はすべて matches() を通す。この原理を head -1 についてだけ書いて隣の行の
# grep -q に適用し損ねていたことが、5 箇所の fail-open を残した直接の原因だった
# 一致は出現順に並ぶので、読み進めた位置（CONSUMED・REMAINING）から各一致の手前と後ろを取る
CONSUMED=""
REMAINING="$COMMAND"
while IFS= read -r one_match; do
  [[ -z "$one_match" ]] && continue
  if [[ "$REMAINING" == *"$one_match"* ]]; then
    MATCH_PREFIX="${CONSUMED}${REMAINING%%"$one_match"*}"
    MATCH_REST="${REMAINING#*"$one_match"}"
    CONSUMED="${MATCH_PREFIX}${one_match}"
    REMAINING="$MATCH_REST"
  else
    MATCH_PREFIX="${COMMAND%%"$one_match"*}"
    MATCH_REST="${COMMAND#*"$one_match"}"
  fi
  # deny を出したら打ち切る。同じ commit 群に複数の該当があっても、止めるのは 1 回で足りる
  check_commit "$one_match" || exit 0
done < <(printf '%s\n' "$COMMAND" | grep -oE "$GIT_COMMIT_RE" || true)

exit 0
