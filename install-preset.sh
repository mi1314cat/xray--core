#!/usr/bin/env bash
# ============================================================
# install-preset.sh — 无交互预设安装（PCC / 终端 / CI 一条命令）
#
# 契约：handoff/_tasks/20261214-pcc-presets/output/CONTRACT-install-preset.md
#
# 三条铁律：
#   1. **不自己拼内核 JSON**：建节点一律转调 kctl.sh server node create
#      （它再转 conf/mknode.sh + deploy.py），本脚本只做默认值/参数/编排/回执。
#   2. **幂等**：同 tag 已存在 → 默认复用凭据（reused:true），不重新生成；
#      只有 --on-exist recreate / --force 才备份后删了重建。
#   3. **不接管系统**：不装包、不改 iptables / ~/.bashrc；--cdn 只做契约 §9
#      允许的 nginx 托管片段（经 conf/lib/nginx_apply.py），argo 只记录意图。
#
# 契约 §10「一整套」模式（--profile）：
#   --profile minimal|recommended|full|<自定义>   一次装一整套组合（名单在
#   presets/profiles.conf，PCC 只读不写；--list-profiles 输出同一份名单）。
#   · 与 --preset 互斥（同时给 → 退 2）；--profile 不吃 --port/--proto
#     （每档各自挑空闲端口、协议由预设表决定，避免互相撞车）。
#   · 逐档串行建节点，逐节点 ok/err；**需要域名/证书而本机没有的档进
#     skipped[]（带原因），不整单失败**（契约 §10.1）。
#   · 内部用途档（INTERNAL：socks/http）默认不进任何 profile，
#     要装必须显式 --include-internal。
#
# 优先级：命令行 > -f FILE > presets/defaults.conf > 脚本内建默认。
# 退出码：0 成功 / 2 参数错 / 3 不支持（缺依赖/内核未装/没有 nginx）
#         / 4 冲突（端口/重名/server_name） / 6 需要人工（证书/域名/nginx -t）
#         / 1 内部错。**不许失败却退 0**。
#
# 用法：bash install-preset.sh --help
# ============================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
KCTL="$HERE/kctl.sh"
DEFAULTS="$HERE/presets/defaults.conf"
PROJECT="xray"
SCHEMA=1

# --json 必须在任何错误之前知道：否则早期失败会走人类分支，调用方拿不到 JSON
JSON=0
for _a in "$@"; do [[ "$_a" == "--json" ]] && JSON=1; done

WORK="$(mktemp -d -t install-preset.XXXXXX)" || {
  echo "无法创建临时目录" >&2; exit 1; }
trap 'rm -rf "$WORK"' EXIT
: >"$WORK/nodes.jsonl"
: >"$WORK/errors.jsonl"
: >"$WORK/warnings.jsonl"
: >"$WORK/skipped.jsonl"

log()  { printf '%s\n' "$*" >&2; }
logf() { printf "$@" >&2; }

# ---------------------------------------------------------------- JSON 回执
_emit_env() {
  # 从 WORK 目录拼一封契约 §4 的信封；$1=ok(0/1) $2=code $3=message
  python3 - "$1" "$2" "$3" "$WORK" <<'PY'
import json, os, sys
ok = sys.argv[1] == "1"; code = sys.argv[2]; msg = sys.argv[3]; work = sys.argv[4]

def lines(name):
    p = os.path.join(work, name)
    out = []
    if os.path.isfile(p):
        for ln in open(p, encoding="utf-8"):
            ln = ln.strip()
            if ln:
                try:
                    out.append(json.loads(ln))
                except Exception:
                    pass
    return out

nodes = lines("nodes.jsonl")
errs = lines("errors.jsonl")
warns = lines("warnings.jsonl")
skips = lines("skipped.jsonl")
cdn = None
p = os.path.join(work, "cdn.json")
if os.path.isfile(p):
    try:
        cdn = json.load(open(p, encoding="utf-8"))
    except Exception:
        cdn = None
profile = os.environ.get("P_PROFILE", "")
data = {
    "project": "xray",
    # 契约 §10.2：profile 模式 preset 为 null（一整套，不是单档）
    "profile": profile,
    "preset": (None if profile else os.environ.get("P_PRESET", "")),
    "tier": os.environ.get("P_TIER", ""),
    "dry_run": os.environ.get("P_DRY", "0") == "1",
    "nodes": nodes,
    "count": len(nodes),
    "ok_count": sum(1 for n in nodes if n.get("ok") is True),
    "fail_count": sum(1 for n in nodes if n.get("ok") is False),
    "service": os.environ.get("P_SERVICE", "unchanged"),
    "cdn": cdn,
    "skipped": skips,
}
if errs:
    data["failed"] = errs
if warns:
    data["warnings"] = warns
if not profile:
    # 单档模式的旧形状：skipped 永远为空，但保持键存在便于调用方统一解析
    data.pop("skipped", None)
    data.pop("ok_count", None)
    data.pop("fail_count", None)
    data.pop("profile", None)
doc = {"ok": ok, "code": code, "message": msg, "data": data,
       "meta": {"schema": 1, "project": "xray"}}
sys.stdout.write(json.dumps(doc, ensure_ascii=False, separators=(",", ":")) + "\n")
PY
}

_human_emit() { # <ok> <code> <msg>
  python3 - "$1" "$2" "$3" "$WORK" <<'PY'
import json, os, sys
ok = sys.argv[1] == "1"; code = sys.argv[2]; msg = sys.argv[3]; work = sys.argv[4]
def lines(name):
    p = os.path.join(work, name)
    out = []
    if os.path.isfile(p):
        for ln in open(p, encoding="utf-8"):
            ln = ln.strip()
            if ln:
                try: out.append(json.loads(ln))
                except Exception: pass
    return out
print(("OK" if ok else "ERROR") + f"[{code}]: {msg}")
prof = os.environ.get("P_PROFILE", "")
if prof:
    print(f"  profile={prof}（一整套；每档串行）")
for n in lines("nodes.jsonl"):
    mark = "" if n.get("ok", True) else "FAILED "
    pre = (n.get("preset") or "") and f"{n.get('preset')} " or ""
    print(f"  {mark}{n.get('tag')}  {pre}{n.get('proto')}:{n.get('port')}  "
          f"{n.get('transport')}/{n.get('security')}  "
          f"{'reused' if n.get('reused') else 'created'}  {n.get('config','')}")
for s in lines("skipped.jsonl"):
    print(f"  SKIP {s.get('preset','')}: {s.get('reason','')}")
for e in lines("errors.jsonl"):
    print(f"  FAILED {e.get('tag','')}: {e.get('err','')}")
for w in lines("warnings.jsonl"):
    print(f"  WARN: {w.get('message','')}")
p = os.path.join(work, "cdn.json")
if os.path.isfile(p):
    c = json.load(open(p, encoding="utf-8"))
    print(f"  cdn={c.get('mode')} applied={c.get('applied')} "
          f"upstream={c.get('upstream','')} snippet={c.get('snippet','')}")
PY
}

_finish() { # <ok> <code> <msg> <exit>
  _cdn_patch "${CDN_DEGRADED:-0}" "${CDN_SKIP_REASON:-}" 2>/dev/null || true
  if [[ "$JSON" == "1" ]]; then _emit_env "$1" "$2" "$3"; else _human_emit "$1" "$2" "$3"; fi
  exit "$4"
}

_fail() { # <exit> <code> <msg>
  log "[错误] $3"
  _finish 0 "$2" "$3" "$1"
}

# 单条失败（批量时继续跑其它的，最后统一非 0）
_add_error() { # <tag> <message> [code]
  python3 - "$1" "$2" "${3:-INTERNAL}" >>"$WORK/errors.jsonl" <<'PY'
import json, sys
print(json.dumps({"tag": sys.argv[1], "err": sys.argv[2],
                  "code": sys.argv[3], "ok": False}, ensure_ascii=False))
PY
}

_add_warning() { # <field> <message> [reason]
  python3 - "$1" "$2" "${3:-}" >>"$WORK/warnings.jsonl" <<'PY'
import json, sys
print(json.dumps({"field": sys.argv[1], "message": sys.argv[2],
                  "reason": sys.argv[3]}, ensure_ascii=False))
PY
}

# profile 模式下"这一档本机装不了"（缺域名/证书）：进 skipped[] 但不算失败。
# 契约 §10.1：full 里需要域名/证书而本机没有的档跳过并如实记 skipped（带原因），
# 不许整单失败，也不许假装装成功。
_add_skip() { # <preset> <reason> [code]
  python3 - "$1" "$2" "${3:-NEED_MANUAL}" >>"$WORK/skipped.jsonl" <<'PY'
import json, sys
print(json.dumps({"preset": sys.argv[1], "reason": sys.argv[2],
                  "code": sys.argv[3]}, ensure_ascii=False))
PY
}

# 统一证书预检（vendored cert_preflight.py；与 PCC / 其它内核同一份规则）。
# 返回 0=通过；stdout 是完整 JSON（可含 warnings）。失败时调用方决定 fail/skip。
_cert_preflight() { # <profile>
  python3 "$HERE/conf/lib/cert_preflight.py" \
    --cert "$CERT_PATH" --key "$KEY_PATH" --domain "$DOMAIN" \
    --profile "$1" 2>>"$WORK/cert.err"
}

_cert_field() { # <json> <field>
  python3 -c 'import json,sys
try: d=json.loads(sys.argv[1])
except Exception: d={}
print(d.get(sys.argv[2]) or "")' "$1" "$2"
}

# 冒烟：显式给证时预检失败必须 fail-closed（绝不静默回退自签）。
_cert_require_or_fail() { # <profile>
  if [[ -z "$CERT_PATH" ]]; then
    if [[ "$1" == "nginx" ]]; then
      _fail 6 NEED_MANUAL "--cdn nginx 需要 --cert-path/--key-path（HTTPS 443 站点；不再生成明文 listen 80）"
    fi
    return 0
  fi
  local out code reason
  out="$(_cert_preflight "$1")" || {
    code="$(_cert_field "$out" code)"
    reason="$(_cert_field "$out" reason)"
    _fail 6 NEED_MANUAL "证书预检失败 [${code:-CERT_INVALID}]: ${reason:-未知原因}"
  }
  python3 - "$out" >>"$WORK/warnings.jsonl" <<'PY'
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception:
    raise SystemExit(0)
for w in (d.get("warnings") or []):
    print(json.dumps({"field": "cert", "message": str(w), "reason": ""},
                     ensure_ascii=False))
PY
}

# 给 cdn.json 补统一字段：requested / fallback / degraded / skipped。
# applied=true 只能来自真实成功（deploy.py ok 且 nginx -t + reload 成功）。
_cdn_patch() { # <degraded:0|1> <skip_reason>
  [[ -f "$WORK/cdn.json" ]] || return 0
  python3 - "$WORK/cdn.json" "${CDN_REQUESTED:-$CDN_MODE}" "$CDN_FALLBACK" \
      "${1:-0}" "${2:-}" "${AUTO_CDN_REASON:-}" <<'PY'
import json, sys
path, requested, fallback, degraded, skip_reason, auto_reason = sys.argv[1:7]
try:
    d = json.load(open(path, encoding="utf-8"))
except Exception:
    d = {}
degraded = degraded == "1"
d["requested"] = requested
d["fallback"] = fallback
d["degraded"] = bool(degraded or d.get("degraded") is True)
if skip_reason:
    d["skipped"] = list(d.get("skipped") or []) + [skip_reason]
    if not d.get("reason"):
        d["reason"] = skip_reason
if requested == "auto":
    if d.get("mode") == "nginx" and d.get("applied") is True:
        d["auto_selected"] = "nginx"
    else:
        d["auto_selected"] = "none"
        if not d.get("reason") and auto_reason:
            d["reason"] = auto_reason
json.dump(d, open(path, "w", encoding="utf-8"), ensure_ascii=False)
PY
}

# 失败节点：profile 模式写进 nodes[]（契约 §10.2 要 nodes[].ok/err），
# 单档模式保持老形状（只进 errors[]，nodes[] 仍是"装出来的节点"）。
_note_fail() { # <tag> <port> <preset> <proto> <action> <err>
  [[ "$_PROFILE_MODE" == "1" ]] || return 0
  _node_info "$1" "" 0 "$2" "$3" "$4" "${5:-create}" 0 "$6"
}

# 去掉某份 jsonl 的最后一行（端口冲突重试成功后，撤回刚写的失败记录）
_drop_last() { # <file>
  python3 - "$1" <<'PY'
import sys
p = sys.argv[1]
lines = [x for x in open(p, encoding="utf-8") if x.strip()]
if lines:
    lines = lines[:-1]
open(p, "w", encoding="utf-8").writelines(lines)
PY
}

# ---------------------------------------------------------------- 默认值
# 内建预设名 → 内核预置序号。名字是契约 §2 的"脚本内建的那一套"；
# 序号必须与 conf/lib/preset.sh 的 X_PRESETS 对齐（测试会拿 schema 对拍）。
_preset_map() { # <name> -> "proto kidx security"
  case "$1" in
    vless-reality)        printf 'vless 2 reality' ;;
    vless-reality-pq)     printf 'vless 1 reality' ;;
    vless-xhttp-tls)      printf 'vless 4 tls' ;;
    vless-xhttp-tls-ech)  printf 'vless 5 tls' ;;
    vless-xhttp-reality)  printf 'vless 6 reality' ;;
    trojan-reality)       printf 'trojan 1 reality' ;;
    vmess-xhttp-tls)      printf 'vmess 1 tls' ;;
    shadowsocks-reality)  printf 'shadowsocks 1 reality' ;;
    hysteria2)            printf 'hysteria2 1 tls' ;;
    socks)                printf 'socks 1 none' ;;
    http)                 printf 'http 1 none' ;;
    vless)                printf 'vless 1 reality' ;;
    trojan)               printf 'trojan 1 reality' ;;
    vmess)                printf 'vmess 1 tls' ;;
    shadowsocks)          printf 'shadowsocks 1 reality' ;;
    *) return 1 ;;
  esac
}

# 内建预设名全集（顺序 = `--list-presets` 的展示顺序）。
# 加预设时同时补 _preset_map 与本表，否则分组会漏项。
_preset_names() {
  printf '%s\n' \
    vless-reality vless-reality-pq vless-xhttp-tls vless-xhttp-tls-ech \
    vless-xhttp-reality trojan-reality vmess-xhttp-tls shadowsocks-reality \
    hysteria2 socks http
}

# 单档的展示注解：需不需要域名/证书、能不能挂 CDN、建议 tier。
# ★ 这是**展示文案**，不是判据：真判据在内核 conf/lib/preset.sh 的
#   _P_TIERS_table（core/cdn/compat/special）。两者不一致时以内核为准。
_preset_note() {
  case "$1" in
    vless-reality)        echo "直连REALITY+Vision  免域名免证书  挂CDN:否  → tier=public" ;;
    vless-reality-pq)     echo "直连+后量子ML-KEM   免域名免证书  挂CDN:否  → tier=public" ;;
    vless-xhttp-tls)      echo "XHTTP+TLS(CDN主推)  要域名要证书  挂CDN:是  → tier=loopback(回源)" ;;
    vless-xhttp-tls-ech)  echo "XHTTP+TLS+ECH       要域名要证书  挂CDN:是  → tier=loopback(回源)" ;;
    vless-xhttp-reality)  echo "REALITY+XHTTP分离   免域名免证书  挂CDN:否  → tier=public" ;;
    trojan-reality)       echo "直连REALITY+Vision  免域名免证书  挂CDN:否  → tier=public" ;;
    vmess-xhttp-tls)      echo "XHTTP+TLS(CDN)      要域名要证书  挂CDN:是  → tier=loopback(回源)" ;;
    shadowsocks-reality)  echo "直连REALITY         免域名免证书  挂CDN:否  → tier=public" ;;
    hysteria2)            echo "UDP+TLS(QUIC)       要域名要证书  挂CDN:否  → tier=public" ;;
    socks)                echo "SOCKS5 无认证       ★内部:本机/内网代理 → tier=loopback" ;;
    http)                 echo "HTTP 代理 无认证    ★内部:本机/内网代理 → tier=loopback" ;;
    *)                    echo "-" ;;
  esac
}

# 读一个只认大写 KV 的 conf 文件的某个键（不 source，和 _apply_conf 同口径）。
_conf_value() { # <file> <KEY>
  local f="$1" key="$2" line k v
  [[ -f "$f" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]] || continue
    k="${BASH_REMATCH[1]}"; v="${BASH_REMATCH[2]}"
    [[ "$k" == "$key" ]] || continue
    if [[ ${#v} -ge 2 ]]; then
      if [[ "${v:0:1}" == '"' && "${v: -1}" == '"' ]]; then v="${v:1:${#v}-2}"
      elif [[ "${v:0:1}" == "'" && "${v: -1}" == "'" ]]; then v="${v:1:${#v}-2}"; fi
    fi
    printf '%s' "$v"; return 0
  done <"$f"
  return 1
}

# 算三类分组，每行 "<组>\t<名字>\t<proto 序号 加密>\t<注解>"。
# 唯一的分组判据来源，人类输出与 --json 都吃它，免得两边算得不一样。
_preset_groups() {
  local pf="$HERE/presets/profiles.conf" rec int name grp
  rec="$(_conf_value "$pf" PROFILE_RECOMMENDED || true)"
  int="$(_conf_value "$pf" INTERNAL || true)"
  [[ -z "$rec" ]] && rec="$(_conf_value "$DEFAULTS" RECOMMENDED || true)"
  [[ -z "$int" ]] && int="$(_conf_value "$DEFAULTS" INTERNAL || true)"
  # 归一成 ",a,b,c," 便于整词匹配；空格与逗号都当分隔符
  rec=",$(printf '%s' "$rec" | tr ', ' '\n\n' | tr '\n' ','),"
  int=",$(printf '%s' "$int" | tr ', ' '\n\n' | tr '\n' ','),"
  while [[ "$rec" == *",,"* ]]; do rec="${rec//,,/,}"; done
  while [[ "$int" == *",,"* ]]; do int="${int//,,/,}"; done
  for name in $(_preset_names); do
    if [[ "$int" == *",$name,"* ]]; then grp="internal"
    elif [[ "$rec" == *",$name,"* ]]; then grp="recommended"
    else grp="advanced"; fi
    printf '%s\t%s\t%s\t%s\n' "$grp" "$name" "$(_preset_map "$name")" "$(_preset_note "$name")"
  done
}

# --list-presets（人类可读）：三类分组（推荐 / 高级 / 内部）。
#   推荐 = profiles.conf 的 PROFILE_RECOMMENDED（回落 defaults.conf 的 RECOMMENDED）
#   内部 = profiles.conf 的 INTERNAL（回落 defaults.conf 的 INTERNAL）
#   高级 = 内建预设全集 − 推荐 − 内部（不单独维护名单，避免两份真源打架）
# 用户最初问的"默认档里怎么有 socks"：socks/http 归到内部，默认不出现在推荐里。
_list_presets() {
  local grp name map note n=0 r=0 a=0 i=0
  n=$(_preset_names | wc -l | tr -d ' ')
  printf 'xray 内建预设 %s 个 —— 分三类（推荐 / 高级 / 内部）\n' "$n"
  printf '名单真源: presets/profiles.conf (PROFILE_RECOMMENDED / INTERNAL)\n'
  printf '档位判据: 内核 conf/lib/preset.sh 的 _P_TIERS_table (core/cdn/compat/special)\n'

  printf '\n★ 推荐 recommended（默认档，普通用户只从这里选）\n'
  while IFS=$'\t' read -r grp name map note; do
    [[ "$grp" == "recommended" ]] || continue
    r=$((r + 1)); printf '  %-20s %-22s %s\n' "$name" "$map" "$note"
  done < <(_preset_groups)
  [[ $r -eq 0 ]] && printf '  (空 —— profiles.conf 的 PROFILE_RECOMMENDED 没写东西)\n'

  printf '\n· 高级 advanced（能用，但要懂参数；不进默认档）\n'
  while IFS=$'\t' read -r grp name map note; do
    [[ "$grp" == "advanced" ]] || continue
    a=$((a + 1)); printf '  %-20s %-22s %s\n' "$name" "$map" "$note"
  done < <(_preset_groups)
  [[ $a -eq 0 ]] && printf '  (无)\n'

  printf '\n⊘ 内部 internal（内部/特殊用途；默认装不到，要装请显式 --preset）\n'
  while IFS=$'\t' read -r grp name map note; do
    [[ "$grp" == "internal" ]] || continue
    i=$((i + 1)); printf '  %-20s %-22s %s\n' "$name" "$map" "$note"
  done < <(_preset_groups)
  [[ $i -eq 0 ]] && printf '  (无)\n'

  printf '\n合计 推荐 %s / 高级 %s / 内部 %s ＝ 内建 %s\n' "$r" "$a" "$i" "$n"
  printf '下一步: install-preset.sh --preset <名字> [--tier loopback|public] [--cdn off|nginx|argo] [--dry-run]\n'
  return 0
}

# --list-presets --json：stdout 只有一个 JSON 信封（和别的命令同规矩）
_list_presets_json() {
  _preset_groups | python3 -c '
import json, sys
g = {"recommended": [], "advanced": [], "internal": []}
for ln in sys.stdin:
    p = ln.rstrip("\n").split("\t")
    if len(p) < 4:
        continue
    g[p[0]].append({"name": p[1], "map": p[2].strip(), "note": p[3].strip()})
print(json.dumps({"ok": True, "code": "OK", "message": "list-presets",
                  "data": {"project": "xray", "groups": g,
                           "count": sum(len(v) for v in g.values()),
                           "source": "presets/profiles.conf",
                           "tier_source": "conf/lib/preset.sh:_P_TIERS_table"},
                  "meta": {"schema": 1, "project": "xray"}},
                 ensure_ascii=False, separators=(",", ":")))
'
  return 0
}

# ---------------------------------------------------------------- profile 表（契约 §10）
# 名单真源 = presets/profiles.conf（P5 已交付）：PROFILE_<NAME>="a,b,…" + INTERNAL="…"。
# 本脚本**只读**；同一份名单既驱动 --profile 也驱动 --list-profiles，不做第二份。
PROFILE_FILE="$HERE/presets/profiles.conf"
declare -A PROFILES=()
PROFILE_ORDER=()
INTERNAL_LIST=""
_PROF_ERR=""

# 逗号表归一：去空格、去空项，输出空格分隔（调用方按整词匹配）
_prof_tokens() { # <comma-list> -> "a b c"
  printf '%s' "$1" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -v '^$' | paste -sd' ' -
}

_is_internal() { # <preset>
  case "$( _prof_tokens "$INTERNAL_LIST" )" in
    *" $1 "*) return 0 ;;
  esac
  return 1
}

# 读一个 profile 文件（不 source）。quiet=1 时只挑 PROFILE_*/INTERNAL，其它键当默认值忽略。
_apply_profile_file() { # <file> <label> <quiet>
  local f="$1" label="$2" quiet="${3:-0}" line k v n=0 name
  [[ -f "$f" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    n=$((n + 1))
    line="${line%$'\r'}"
    [[ -z "$line" ]] && continue
    [[ "$line" == \#* ]] && continue
    if [[ ! "$line" =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]]; then
      (( quiet )) && continue
      _PROF_ERR="$label:$n 不是大写的 KEY=VALUE：$line"
      return 1
    fi
    k="${BASH_REMATCH[1]}"; v="${BASH_REMATCH[2]}"
    # 只做字面解析，不 eval；出现命令替换说明这份文件按 §2 就是非法的
    if [[ "$v" == *'$('* || "$v" == *'`'* ]]; then
      (( quiet )) && continue
      _PROF_ERR="$label:$n 的值里出现命令替换，拒绝解析"
      return 1
    fi
    if [[ ${#v} -ge 2 ]]; then
      if [[ "${v:0:1}" == '"' && "${v: -1}" == '"' ]]; then v="${v:1:${#v}-2}"
      elif [[ "${v:0:1}" == "'" && "${v: -1}" == "'" ]]; then v="${v:1:${#v}-2}"; fi
    fi
    case "$k" in
      INTERNAL) INTERNAL_LIST="$v" ;;
      PROFILE_*)
        name="$(printf '%s' "${k#PROFILE_}" | tr 'A-Z' 'a-z' | tr '_' '-')"
        [[ -z "$name" ]] && continue
        PROFILES["$name"]="$v"
        case " ${PROFILE_ORDER[*]:-} " in
          *" $name "*) ;;
          *) PROFILE_ORDER+=("$name") ;;
        esac ;;
      *)
        (( quiet )) && continue
        _PROF_ERR="$label:$n 未知键 $k（profile 文件只认 PROFILE_* 与 INTERNAL）"
        return 1 ;;
    esac
  done <"$f"
  return 0
}

_load_profiles() {
  [[ -f "$PROFILE_FILE" ]] || \
    _fail 3 UNSUPPORTED "缺少 $PROFILE_FILE（一整套模式的名单真源；见契约 §10）"
  _apply_profile_file "$PROFILE_FILE" "profiles.conf" 0 || \
    _fail 2 INVALID_ARGUMENT "presets/profiles.conf 格式错误：$_PROF_ERR"
  local f
  for f in ${CONF_FILES[@]+"${CONF_FILES[@]}"}; do
    _apply_profile_file "$f" "-f $f" 1 || \
      _fail 2 INVALID_ARGUMENT "-f 文件里的 profile 定义非法：$_PROF_ERR"
  done
}

# 档位成员 → "名字(proto:预置序号)"，真机 schema 里查得到才这么写
_member_label() {
  local pm p k s
  if ! pm="$(_preset_map "$1")"; then printf '%s(未知)' "$1"; return 0; fi
  read -r p k s <<<"$pm"
  printf '%s(%s:%s)' "$1" "$p" "$k"
}

_list_profiles() { # 人类可读
  local name v toks n
  printf 'xray profile 三档 —— 一次装一整套（契约 §10）\n'
  printf '名单真源: presets/profiles.conf（PCC 只读，不在别处维护第二份）\n'
  for name in "${PROFILE_ORDER[@]}"; do
    v="${PROFILES[$name]}"
    toks="$(_prof_tokens "$v")"
    n=0; for _x in $toks; do n=$((n + 1)); done
    printf '\n  %-12s %2s 档: ' "$name" "$n"
    if [[ -z "$toks" ]]; then
      printf '(空)\n'
    else
      local first=1 l
      for _x in $toks; do
        l="$(_member_label "$_x")"
        if (( first )); then printf '%s' "$l"; first=0; else printf ', %s' "$l"; fi
      done
      printf '\n'
    fi
  done
  printf '\n  内部档 INTERNAL（默认不进任何 profile；要装加 --include-internal）：%s\n' \
    "${INTERNAL_LIST:-（无）}"
  printf '  用法: install-preset.sh --profile <名字> [--tier loopback|public] [--cdn off|nginx|argo] [--dry-run]\n'
  return 0
}

_list_profiles_json() {
  local name toks members items="" x pm p k PROFILES_JSON INT_JSON
  PROFILES_JSON="$(
    for name in "${PROFILE_ORDER[@]}"; do
      toks="$(_prof_tokens "${PROFILES[$name]}")"
      members=""
      for x in $toks; do
        if pm="$(_preset_map "$x")"; then read -r p k _ <<<"$pm"; else p=""; k=""; fi
        [[ -n "$members" ]] && members+=","
        members+="{\"preset\":\"$x\",\"proto\":\"$p\",\"preset_id\":\"$k\"}"
      done
      [[ -n "$items" ]] && items+=","
      items+="{\"name\":\"$name\",\"members\":[${members}]}"
    done
    printf '%s' "$items"
  )"
  INT_JSON=""
  for x in $(_prof_tokens "$INTERNAL_LIST"); do
    if pm="$(_preset_map "$x")"; then read -r p k _ <<<"$pm"; else p=""; k=""; fi
    [[ -n "$INT_JSON" ]] && INT_JSON+=","
    INT_JSON+="{\"preset\":\"$x\",\"proto\":\"$p\",\"preset_id\":\"$k\"}"
  done
  python3 - "$PROFILES_JSON" "$INT_JSON" <<'PY'
import json, sys
profiles = json.loads("[" + sys.argv[1] + "]") if sys.argv[1].strip() else []
internal = json.loads("[" + sys.argv[2] + "]") if sys.argv[2].strip() else []
for p in profiles:
    p["count"] = len(p.get("members") or [])
doc = {"ok": True, "code": "OK", "message": "list-profiles",
       "data": {"project": "xray", "profiles": profiles, "internal": internal,
                "count": len(profiles), "source": "presets/profiles.conf"},
       "meta": {"schema": 1, "project": "xray"}}
sys.stdout.write(json.dumps(doc, ensure_ascii=False, separators=(",", ":")) + "\n")
PY
  return 0
}

# 先放内建默认（最低优先级）
PRESET="vless-reality"
PROTO=""
TIER="loopback"
PORT=""
DOMAIN=""
TAG_PREFIX="pcc"
COUNT="1"
CDN_MODE="off"
CDN_FALLBACK="fail"
CERT_PATH=""
KEY_PATH=""
ON_EXIST="reuse"
PROFILE=""
INCLUDE_INTERNAL="0"
LIST_PROFILES=0
_PROFILE_MODE=0
_EXPLICIT_PRESET=0

_apply_conf() { # <file> [explicit 0/1]；只认大写 KV + 注释，绝不 source（不执行别人的命令）
  local f="$1" explicit="${2:-0}" line k v n=0
  [[ -f "$f" ]] || { log "[警告] 默认值文件不存在，跳过: $f"; return 0; }
  while IFS= read -r line || [[ -n "$line" ]]; do
    n=$((n + 1))
    line="${line%$'\r'}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    if [[ ! "$line" =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]]; then
      log "[警告] $f:$n 不是大写的 KV 赋值，已忽略"
      continue
    fi
    k="${BASH_REMATCH[1]}"; v="${BASH_REMATCH[2]}"
    # 去掉成对引号（允许 PRESET="vless-reality" 这种写法）
    if [[ ${#v} -ge 2 ]]; then
      if [[ "${v:0:1}" == '"' && "${v: -1}" == '"' ]]; then v="${v:1:${#v}-2}";
      elif [[ "${v:0:1}" == "'" && "${v: -1}" == "'" ]]; then v="${v:1:${#v}-2}"; fi
    fi
    case "$k" in
      PRESET)
        printf -v PRESET '%s' "$v"
        # -f 层显式写了非空 PRESET：--profile 就不许再给（契约 §10 互斥）
        [[ "$explicit" == "1" && -n "$v" ]] && _EXPLICIT_PRESET=1 ;;
      PROTO|TIER|PORT|DOMAIN|TAG_PREFIX|COUNT|CDN_MODE|ON_EXIST|CDN_FALLBACK|CERT_PATH|KEY_PATH)
        printf -v "$k" '%s' "$v" ;;
      PROFILE)
        printf -v PROFILE '%s' "$v" ;;
      INCLUDE_INTERNAL)
        printf -v INCLUDE_INTERNAL '%s' "$v" ;;
      # 分组名单（由 _apply_profile_file 单独解析；这里不消费）
      RECOMMENDED|INTERNAL) ;;
      # profile 组合表也允许写在 -f 里（自定义档位），交给 _apply_profile_file
      PROFILE_*) ;;
      *) log "[警告] $f:$n 未知键 $k（只认 PRESET/PROTO/TIER/PORT/DOMAIN/TAG_PREFIX/COUNT/CDN_MODE/ON_EXIST/PROFILE/INCLUDE_INTERNAL/RECOMMENDED/INTERNAL）" ;;
    esac
  done <"$f"
}

_usage() {
  cat <<'USAGE'
用法: install-preset.sh [-f FILE] [--preset NAME | --profile NAME] [--proto P] [--port N]
                        [--domain D] [--tag-prefix S] [--tier loopback|public]
                        [--count N] [--cdn none|auto|nginx|argo]
                        [--cdn-fallback fail|skip]
                        [--cert-path FILE --key-path FILE]
                        [--on-exist reuse|recreate] [--cdn-remove SLUG]
                        [--dry-run] [--json] [--force] [--list-presets]
                        [--list-profiles] [--include-internal] [-h|--help]

  -f FILE            额外的默认值文件（覆盖 presets/defaults.conf）
  --preset NAME      内建预设名（vless-reality / vless-xhttp-tls / socks / http …）
  --profile NAME     一整套组合（契约 §10）：minimal / recommended / full / 自定义档。
                     与 --preset 互斥；逐档串行建节点，逐节点 ok/err；
                     缺域名/证书的档进 skipped[] 而不是整单失败。
                     名单真源 presets/profiles.conf，用 --list-profiles 看组合。
  --list-profiles    列出 profile 三档及每档的组合（退出码 0；--json 时给信封）
  --include-internal --profile 时把 INTERNAL 档（socks/http）也带上；默认不带
  --proto P          协议（与 PRESET 同协议；只给 PROTO 时用该协议第 1 档）
  --port N           监听端口；留空自动挑空闲端口（--profile 模式不接受）
  --domain D         TLS/nginx 档的域名
  --tag-prefix S     节点名前缀（默认 pcc）
  --tier loopback|public
                     loopback = 127.0.0.1（默认，安全）；public = 0.0.0.0
  --count N          一次建几个（默认 1；tag 会自动加 -1/-2…；profile 模式每档各 N 个）
  --cdn none|auto|nginx|argo
                     none(旧 off)=只建节点；auto=只读探测，有可用 nginx+证书才
                     选 nginx，否则按 none（绝不装 nginx/Argo，不登录不建隧道）；
                     nginx=写独立 pcc-<slug>.conf（HTTPS 443，需 --cert-path/--key-path）
                     并 reload；argo=只把节点摆成回源形态，隧道由 PCC 挂（内核不自动
                     登录/创建/启动 Argo，需要 PCC 已有授权隧道 + attach）
  --cdn-fallback fail|skip
                     显式 --cdn nginx 失败时默认 fail（非 0）；skip=只跳过 CDN 入口，
                     保留已建节点并在回执标 applied=false/degraded=true
  --cert-path FILE   TLS 证书路径（显式指定；无效/过期/不配对/域名不符即失败，不回退自签）
  --key-path FILE    TLS 私钥路径（与 --cert-path 成对；省略时按证书同目录约定名推导）
  --on-exist reuse|recreate
                     同 tag 已存在时复用凭据（默认）或备份后删了重建
  --cdn-remove SLUG  只删除带 `# pcc-managed: <slug>` 标记的 nginx 片段
  --dry-run          只打印会做什么，不建/不改/不重启
  --list-presets     列出内建预设，分「推荐 / 高级 / 内部」三类（退出码 0）
  --json             stdout 只有一个 JSON 信封；日志走 stderr
  --force            等价于 --on-exist recreate
  -h, --help         本帮助

预设名：见 --list-presets。推荐档（默认该看的那几个）：
        vless-reality / vless-reality-pq / vless-xhttp-tls /
        vless-xhttp-tls-ech / vless-xhttp-reality / trojan-reality /
        vmess-xhttp-tls / shadowsocks-reality / hysteria2
内部档（本地/内网代理，默认不推荐）：socks / http

profile 三档（组合见 --list-profiles）：
  minimal       1 档，免域名免证书，最少能用
  recommended   默认档，普通用户一条命令就够（直连 + CDN + 回源 + UDP）
  full          本内核推荐档全量（不含内部档）

退出码：0 成功 / 2 参数错 / 3 不支持 / 4 冲突 / 6 需要人工 / 1 内部错
USAGE
}

# ---------------------------------------------------------------- 参数
CONF_FILES=()
declare -A CLI=()
CDN_REMOVE=""
while [[ $# -gt 0 ]]; do
  # 统一支持 --name=value 与 --name value 两种写法（--cdn=argo 不再 unknown arg）
  if [[ "$1" == --*=* ]]; then
    _eq_k="${1%%=*}"; _eq_v="${1#*=}"
    set -- "$_eq_k" "$_eq_v" "${@:2}"
  fi
  case "$1" in
    -f) [[ $# -ge 2 ]] || _fail 2 INVALID_ARGUMENT "-f 需要一个文件"
        CONF_FILES+=("$2"); shift 2 ;;
    --preset) [[ $# -ge 2 ]] || _fail 2 INVALID_ARGUMENT "--preset 需要一个值"
        CLI[PRESET]="$2"; shift 2 ;;
    --profile) [[ $# -ge 2 ]] || _fail 2 INVALID_ARGUMENT "--profile 需要一个值"
        CLI[PROFILE]="$2"; shift 2 ;;
    --include-internal) CLI[INCLUDE_INTERNAL]="1"; shift ;;
    --list-profiles) LIST_PROFILES=1; shift ;;
    --proto) [[ $# -ge 2 ]] || _fail 2 INVALID_ARGUMENT "--proto 需要一个值"
        CLI[PROTO]="$2"; shift 2 ;;
    --port) [[ $# -ge 2 ]] || _fail 2 INVALID_ARGUMENT "--port 需要一个值"
        CLI[PORT]="$2"; shift 2 ;;
    --domain) [[ $# -ge 2 ]] || _fail 2 INVALID_ARGUMENT "--domain 需要一个值"
        CLI[DOMAIN]="$2"; shift 2 ;;
    --tag-prefix) [[ $# -ge 2 ]] || _fail 2 INVALID_ARGUMENT "--tag-prefix 需要一个值"
        CLI[TAG_PREFIX]="$2"; shift 2 ;;
    --tier) [[ $# -ge 2 ]] || _fail 2 INVALID_ARGUMENT "--tier 需要一个值"
        CLI[TIER]="$2"; shift 2 ;;
    --count) [[ $# -ge 2 ]] || _fail 2 INVALID_ARGUMENT "--count 需要一个值"
        CLI[COUNT]="$2"; shift 2 ;;
    --cdn) [[ $# -ge 2 ]] || _fail 2 INVALID_ARGUMENT "--cdn 需要一个值"
        CLI[CDN_MODE]="$2"; shift 2 ;;
    --cdn-fallback) [[ $# -ge 2 ]] || _fail 2 INVALID_ARGUMENT "--cdn-fallback 需要一个值"
        CLI[CDN_FALLBACK]="$2"; shift 2 ;;
    --cert-path) [[ $# -ge 2 ]] || _fail 2 INVALID_ARGUMENT "--cert-path 需要一个值"
        CLI[CERT_PATH]="$2"; shift 2 ;;
    --key-path) [[ $# -ge 2 ]] || _fail 2 INVALID_ARGUMENT "--key-path 需要一个值"
        CLI[KEY_PATH]="$2"; shift 2 ;;
    --on-exist) [[ $# -ge 2 ]] || _fail 2 INVALID_ARGUMENT "--on-exist 需要一个值"
        CLI[ON_EXIST]="$2"; shift 2 ;;
    --cdn-remove) [[ $# -ge 2 ]] || _fail 2 INVALID_ARGUMENT "--cdn-remove 需要一个值"
        CDN_REMOVE="$2"; shift 2 ;;
    --force) CLI[ON_EXIST]="recreate"; shift ;;
    --dry-run) CLI[DRY_RUN]="1"; shift ;;
    --list-presets)
      if [[ "$JSON" == "1" ]]; then _list_presets_json; else _list_presets; fi
      exit 0 ;;
    --json) JSON=1; shift ;;
    -h|--help) _usage; exit 0 ;;
    *)
      # 契约：未知参数退 2，stderr 一行 `unknown arg: --xxx`，不许静默忽略
      printf 'unknown arg: %s\n' "$1" >&2
      _finish 0 INVALID_ARGUMENT "unknown arg: $1" 2 ;;
  esac
done

# 优先级：内建默认 → presets/defaults.conf → -f → CLI
_apply_conf "$DEFAULTS" 0
for _f in ${CONF_FILES[@]+"${CONF_FILES[@]}"}; do _apply_conf "$_f" 1; done
for _k in "${!CLI[@]}"; do
  [[ "$_k" == "DRY_RUN" ]] && continue
  printf -v "$_k" '%s' "${CLI[$_k]}"
done
DRY=0; [[ "${CLI[DRY_RUN]:-0}" == "1" ]] && DRY=1

# 优先级不只是"后写覆盖同名变量"：CLI 给了 --preset，就不该被 -f 里的
# PROTO 反过来顶掉；CLI 给了 --proto，也不该被 -f 里的 PRESET 顶掉。
# 两个都显式给且互相矛盾时，下面的预设解析会报 2（不替用户猜）。
if [[ -n "${CLI[PRESET]:-}" && -z "${CLI[PROTO]:-}" ]]; then PROTO=""; fi
if [[ -n "${CLI[PROTO]:-}" && -z "${CLI[PRESET]:-}" ]]; then PRESET=""; fi

# ---------------------------------------------------------------- profile（契约 §10）
# 互斥与"不吃单档参数"的检查放在读 profile 表之前：参数错就别再去读文件。
if [[ -n "$PROFILE" ]]; then
  _PROFILE_MODE=1
  [[ -z "${CLI[PRESET]:-}" && "$_EXPLICIT_PRESET" != "1" ]] || \
    _fail 2 INVALID_ARGUMENT "--profile 与 --preset 互斥：一次要么装一整套（--profile），要么装单档（--preset）"
  [[ -z "$PROTO" ]] || \
    _fail 2 INVALID_ARGUMENT "--profile 不能与 --proto 同时给（每个档的协议由预设表决定）"
  [[ -z "$PORT" ]] || \
    _fail 2 INVALID_ARGUMENT "--profile 模式不能用 --port（每档各自挑空闲端口，避免互相撞车）"
fi

if [[ -n "$PROFILE" || "$LIST_PROFILES" == "1" ]]; then
  _load_profiles
fi
if [[ "$LIST_PROFILES" == "1" ]]; then
  if [[ "$JSON" == "1" ]]; then _list_profiles_json; else _list_profiles; fi
  exit 0
fi

# ---------------------------------------------------------------- 校验
TIER="$(printf '%s' "$TIER" | tr 'A-Z' 'a-z')"
CDN_MODE="$(printf '%s' "$CDN_MODE" | tr 'A-Z' 'a-z')"
CDN_FALLBACK="$(printf '%s' "${CDN_FALLBACK:-fail}" | tr 'A-Z' 'a-z')"
CDN_REQUESTED="$CDN_MODE"
case "$CDN_MODE" in
  off|none) CDN_MODE="off" ;;
esac
ON_EXIST="$(printf '%s' "$ON_EXIST" | tr 'A-Z' 'a-z')"

case "$TIER" in loopback|public) ;; *)
  _fail 2 INVALID_ARGUMENT "--tier 只能是 loopback 或 public: $TIER" ;; esac
case "$CDN_MODE" in off|auto|nginx|argo) ;; *)
  _fail 2 INVALID_ARGUMENT "--cdn 只能是 none / auto / nginx / argo（off 为 none 的兼容别名）: $CDN_REQUESTED" ;; esac
case "$CDN_FALLBACK" in fail|skip) ;; *)
  _fail 2 INVALID_ARGUMENT "--cdn-fallback 只能是 fail / skip: $CDN_FALLBACK" ;; esac
if [[ -n "$CERT_PATH" || -n "$KEY_PATH" ]]; then
  [[ -n "$CERT_PATH" && -n "$KEY_PATH" ]] || \
    _fail 2 INVALID_ARGUMENT "--cert-path 与 --key-path 必须成对给出"
  [[ -f "$CERT_PATH" ]] || _fail 6 NEED_MANUAL "证书不存在: $CERT_PATH"
  [[ -f "$KEY_PATH" ]] || _fail 6 NEED_MANUAL "私钥不存在: $KEY_PATH"
fi
case "$ON_EXIST" in reuse|recreate) ;; *)
  _fail 2 INVALID_ARGUMENT "--on-exist 只能是 reuse 或 recreate: $ON_EXIST" ;; esac
[[ "$COUNT" =~ ^[0-9]+$ ]] && (( 10#$COUNT >= 1 )) || \
  _fail 2 INVALID_ARGUMENT "--count 必须是正整数: $COUNT"
[[ -z "$PORT" || ( "$PORT" =~ ^[0-9]+$ && 10#$PORT -ge 1 && 10#$PORT -le 65535 ) ]] || \
  _fail 2 INVALID_ARGUMENT "--port 必须在 1-65535: $PORT"
[[ "$TAG_PREFIX" =~ ^[A-Za-z0-9._-]+$ ]] || \
  _fail 2 INVALID_ARGUMENT "--tag-prefix 只允许字母数字 . _ -: $TAG_PREFIX"

# 预设解析：单档 = 一个成员；--profile = profiles.conf 里的成员表
RUN_PRESETS=()
P_PROTO=""; P_KIDX=""; P_SEC=""
if [[ "$_PROFILE_MODE" == "1" ]]; then
  [[ -n "${PROFILES[$PROFILE]+x}" ]] || \
    _fail 2 INVALID_ARGUMENT "未知档位: $PROFILE（可用: ${PROFILE_ORDER[*]:-空}；看全部用 --list-profiles）"
  for _m in $( _prof_tokens "${PROFILES[$PROFILE]}" ); do
    if ! _pm="$(_preset_map "$_m")"; then
      _fail 2 INVALID_ARGUMENT "档位 $PROFILE 引用了未知预设: $_m（见 --list-presets / presets/profiles.conf）"
    fi
    if _is_internal "$_m" && [[ "${INCLUDE_INTERNAL:-0}" != "1" ]]; then
      _fail 2 INVALID_ARGUMENT "档位 $PROFILE 含内部档 $_m（本地/内网代理）；确实要装请加 --include-internal"
    fi
    case " ${RUN_PRESETS[*]:-} " in
      *" $_m "*) ;;                       # 同一档写了两遍只装一次
      *) RUN_PRESETS+=("$_m") ;;
    esac
  done
  if [[ "${INCLUDE_INTERNAL:-0}" == "1" ]]; then
    for _m in $( _prof_tokens "$INTERNAL_LIST" ); do
      _preset_map "$_m" >/dev/null 2>&1 || continue
      case " ${RUN_PRESETS[*]:-} " in
        *" $_m "*) ;;
        *) RUN_PRESETS+=("$_m") ;;
      esac
    done
    [[ -n "$INTERNAL_LIST" ]] && log "[提示] 已按 --include-internal 带上内部档: $INTERNAL_LIST"
  fi
  ((${#RUN_PRESETS[@]} > 0)) || \
    _fail 2 INVALID_ARGUMENT "档位 $PROFILE 是空的（$PROFILE_FILE 里 ${PROFILE} 没有成员）"
  PRESET=""                                # 回执里 preset=null（契约 §10.2）
else
  if [[ -z "$PRESET" ]]; then
    if [[ -n "$PROTO" ]]; then PRESET="$PROTO"; else PRESET="vless-reality"; fi
  fi
  if ! _pm="$(_preset_map "$PRESET")"; then
    _fail 2 INVALID_ARGUMENT "未知预设: $PRESET（见 --help）"
  fi
  read -r P_PROTO P_KIDX P_SEC <<<"$_pm"
  if [[ -n "$PROTO" && "$PROTO" != "$P_PROTO" ]]; then
    _fail 2 INVALID_ARGUMENT "预设 $PRESET 属于 $P_PROTO，与 --proto $PROTO 冲突"
  fi
  PROTO="$P_PROTO"
  RUN_PRESETS=("$PRESET")
fi

# CDN 模式对档位/域名的硬要求
EFF_TIER="$TIER"
KCTL_TIER="loopback"
if [[ "$CDN_MODE" == "nginx" || "$CDN_MODE" == "argo" ]]; then
  EFF_TIER="loopback"
  if [[ "$TIER" == "public" ]]; then
    log "[警告] --cdn $CDN_MODE 需要回源到 127.0.0.1，已忽略 public 档"
  fi
fi
if [[ "$CDN_MODE" == "nginx" ]]; then
  [[ -n "$DOMAIN" ]] || _fail 6 NEED_MANUAL "--cdn nginx 需要 --domain（nginx 的 server_name）"
elif [[ "$CDN_MODE" == "argo" ]]; then
  # Argo 默认 HTTP 回源，不需要本地源站证书；若显式给了证书仍按对/有效期/域名校验。
  _cert_require_or_fail argo
else
  _cert_require_or_fail direct
fi
# 单档模式：TLS 档没域名直接退 6（老行为）。
# profile 模式：不整单失败 —— 那一档在真实执行时进 skipped[]（契约 §10.1）。
if [[ "$_PROFILE_MODE" == "0" && "$P_SEC" == "tls" && "$CDN_MODE" != "nginx" && -z "$DOMAIN" ]]; then
  _fail 6 NEED_MANUAL "预设 $PRESET 是 TLS 档，需要 --domain（证书/站点都按它配）"
fi
case "$EFF_TIER" in
  public) KCTL_TIER="cdn" ;;
  loopback)
    if [[ "$CDN_MODE" == "nginx" ]]; then KCTL_TIER="nginx"; else KCTL_TIER="loopback"; fi ;;
esac

export P_PRESET="$PRESET" P_PROFILE="$PROFILE" P_TIER="$EFF_TIER" P_DRY="$DRY"
# --cdn nginx 由本脚本在下面调用 deploy.apply_plan() 写独立的 pcc-<slug>.conf；
# 不让 deploy._write_plan 再走旧的"插 location 进已有站点"（那会写两遍）。
[[ "$CDN_MODE" == "nginx" ]] && export XRAY_SKIP_NGINX_AUTO=1

# ---------------------------------------------------------------- --cdn-remove
if [[ -n "$CDN_REMOVE" ]]; then
  _dp="$HERE/conf/lib/deploy.py"
  [[ -f "$_dp" ]] || _fail 3 UNSUPPORTED "缺少 conf/lib/deploy.py（服务端组件未安装？）"
  _args=(--remove-plan "$CDN_REMOVE")
  [[ "$DRY" == "1" ]] && _args+=(--plan-dry-run)
  if _r="$(python3 "$_dp" "${_args[@]}" 2>"$WORK/nginx.err")"; then _rc=0; else _rc=$?; fi
  [[ -n "$_r" ]] || _r='{"ok":false,"code":"INTERNAL","message":"deploy.py 无输出"}'
  python3 - "$_r" "$WORK" "$JSON" <<'PY'
import json, sys
r = json.loads(sys.argv[1]); work = sys.argv[2]
json.dump(r, open(work + "/cdn.json", "w", encoding="utf-8"), ensure_ascii=False)
PY
  if [[ "$_rc" -ne 0 ]]; then
    _msg="$(python3 -c 'import json,sys;d=json.loads(sys.argv[1]);print(d.get("message") or "nginx 卸载失败")' "$_r")"
    log "$(cat "$WORK/nginx.err" 2>/dev/null)"
    _code="$(case "$_rc" in 3) echo UNSUPPORTED;; 4) echo CONFLICT;; 6) echo NEED_MANUAL;; 2) echo INVALID_ARGUMENT;; *) echo INTERNAL;; esac)"
    _fail "$_rc" "$_code" "$_msg"
  fi
  _finish 1 OK "cdn removed" 0
fi

# ---------------------------------------------------------------- kctl 调用
KOUT=""; KRC=0
_run_kctl() {
  : >"$WORK/kctl.err"
  KOUT="$(bash "$KCTL" "$@" 2>"$WORK/kctl.err")"; KRC=$?
  return "$KRC"
}
_kexpr() { # <python expr on d>
  python3 - "$KOUT" "$1" <<'PY'
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception:
    print("")
    raise SystemExit(0)
print(eval(sys.argv[2], {"json": json, "d": d}))
PY
}
_kcode() { _kexpr 'd.get("code") or ""'; }
_kmsg()  { _kexpr 'd.get("message") or ""'; }

_kfail_map() { # <rc> -> 契约退出码
  case "$1" in
    2) printf '2' ;; 3) printf '3' ;; 4) printf '4' ;; 6) printf '6' ;; *) printf '1' ;;
  esac
}

_free_port() {
  python3 - <<'PY'
import socket
s = socket.socket(); s.bind(("127.0.0.1", 0))
print(s.getsockname()[1]); s.close()
PY
}

# 现有节点：tag -> {protocol,port,file}
_run_kctl server nodes --json || \
  _fail "$(_kfail_map "$KRC")" "$(_kcode || echo UNSUPPORTED)" \
        "读取现有节点失败：$(tail -2 "$WORK/kctl.err" 2>/dev/null | tr '\n' ' ')"
python3 - "$KOUT" >"$WORK/existing.json" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
out = {}
for n in ((d.get("data") or {}).get("nodes") or []):
    tag = n.get("tag") or n.get("id")
    if tag:
        out[tag] = n
print(json.dumps(out, ensure_ascii=False))
PY

_tag_exists() { # <tag>
  python3 - "$WORK/existing.json" "$1" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
raise SystemExit(0 if sys.argv[2] in d else 1)
PY
}

_existing_port() { # <tag>
  python3 - "$WORK/existing.json" "$1" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
print((d.get(sys.argv[2]) or {}).get("port") or "")
PY
}
CONF_DIR="${XRAY_CONF_DIR:-${XRAY_BASE:-$HERE}/conf}"
_existing_cfg() { # <tag>
  # kctl server nodes 的 file 只有 basename；片段口径固定是 <conf>/<tag>.json
  printf '%s/%s.json' "$CONF_DIR" "$1"
}

# 从片段读回 transport/security/enc/path/protocol（不信任任何"想要值"）
_node_info() { # <tag> <cfg> <reused 0/1> <port> <preset> <proto hint> <action> <ok> <err>
  python3 - "$1" "$2" "$3" "$4" "$5" "$6" "${7:-create}" "${8:-1}" "${9:-}" >>"$WORK/nodes.jsonl" <<'PY'
import json, os, sys
tag, cfg, reused, port, preset, hint, action, ok, err = sys.argv[1:10]
transport, security, enc, path, proto = "tcp", "none", False, "/", (hint or "")
if cfg and os.path.isfile(cfg):
    try:
        doc = json.load(open(cfg, encoding="utf-8"))
        ibs = [x for x in (doc.get("inbounds") or [])
               if isinstance(x, dict) and not str(x.get("tag") or "").endswith("-front")]
        ib = ibs[0] if ibs else {}
        ss = ib.get("streamSettings") or {}
        transport = ss.get("network") or "tcp"
        security = ss.get("security") or "none"
        # 回执里的 proto 用**对外的协议名**（预设表口径，如 hysteria2），
        # 不用片段里的内核协议名（hy2 片段写的是 "hysteria"，与 kctl/schema 不一致）
        proto = proto or (ib.get("protocol") or "")
        dec = (ib.get("settings") or {}).get("decryption")
        enc = bool(dec and dec != "none")
        for k in ("xhttpSettings", "wsSettings", "httpupgradeSettings", "grpcSettings"):
            p = (ss.get(k) or {}).get("path")
            if p:
                path = p if str(p).startswith("/") else "/" + str(p)
                break
    except Exception:
        pass
print(json.dumps({"tag": tag, "preset": preset, "proto": proto,
                  "port": int(port) if str(port).isdigit() else port,
                  "transport": transport, "security": security, "enc": bool(enc),
                  "reused": reused == "1", "config": os.path.abspath(cfg) if cfg else "",
                  "path": path, "action": action, "ok": ok == "1", "err": err},
                 ensure_ascii=False))
PY
}

# ---------------------------------------------------------------- 计划
# 每档各自展开：--profile 是"多档串行"，--count 是"每档几个"，两者相乘。
declare -a N_PRESET=() N_TAG=() N_ACT=() N_PORT=() N_PROTO=() N_KIDX=() N_SEC=()
for _pr in "${RUN_PRESETS[@]}"; do
  _pm="$(_preset_map "$_pr")" || _fail 2 INVALID_ARGUMENT "未知预设: $_pr"
  read -r _pp _pk _ps <<<"$_pm"
  _i=0
  while (( _i < 10#$COUNT )); do
    _i=$((_i + 1))
    if (( 10#$COUNT == 1 )); then _tag="$TAG_PREFIX-$_pr"; else _tag="$TAG_PREFIX-$_pr-$_i"; fi
    if _tag_exists "$_tag"; then
      if [[ "$ON_EXIST" == "reuse" ]]; then
        _act="reuse"
        _np="$(_existing_port "$_tag")"
      else
        _act="recreate"
        _np="$(if [[ -n "$PORT" ]]; then printf '%s' $((10#$PORT + _i - 1)); else _free_port; fi)"
      fi
    else
      _act="create"
      _np="$(if [[ -n "$PORT" ]]; then printf '%s' $((10#$PORT + _i - 1)); else _free_port; fi)"
    fi
    N_PRESET+=("$_pr"); N_TAG+=("$_tag"); N_ACT+=("$_act"); N_PORT+=("$_np")
    N_PROTO+=("$_pp"); N_KIDX+=("$_pk"); N_SEC+=("$_ps")
  done
done

# 回源/入口该指哪个节点：profile 模式优先挑 TLS 档（REALITY 没法被 nginx 回源），
# 单档模式保持老行为（就是那唯一一个节点）。
_planned_cdn_idx() {
  local i
  if [[ "$_PROFILE_MODE" == "1" ]]; then
    for i in "${!N_SEC[@]}"; do
      [[ "${N_SEC[$i]}" == "tls" ]] && { printf '%s' "$i"; return 0; }
    done
  fi
  printf '0'
}
_plan_slug() {
  printf '%s' "${DOMAIN:-${PRESET:-$PROFILE}}" | tr 'A-Z' 'a-z' \
    | sed 's/[^a-z0-9.-]/-/g;s/^[-.]*//;s/[-.]*$//'
}

# ---------------------------------------------------------------- --cdn auto
# 只读探测：有 nginx + 目标域名可写 + 受信证书，才解析为 nginx；否则解析为 none。
# 绝不安装 nginx，绝不登录/创建/启动 Argo（Argo 必须显式 --cdn argo + PCC attach）。
AUTO_CDN_REASON=""
if [[ "$CDN_MODE" == "auto" ]]; then
  _auto_ci="$(_planned_cdn_idx)"
  _auto_port="${N_PORT[$_auto_ci]:-0}"
  if [[ -z "$DOMAIN" ]]; then
    AUTO_CDN_REASON="缺 --domain"
  elif [[ -z "$CERT_PATH" || -z "$KEY_PATH" ]]; then
    AUTO_CDN_REASON="缺 --cert-path/--key-path（CDN/Nginx 需要 HTTPS 证书）"
  elif [[ ! -f "$HERE/conf/lib/deploy.py" ]]; then
    AUTO_CDN_REASON="缺少 conf/lib/deploy.py"
  elif [[ ! "$_auto_port" =~ ^[0-9]+$ ]]; then
    AUTO_CDN_REASON="没有可用的计划节点"
  else
    _auto_out="$(_cert_preflight nginx)"
    if [[ $? -ne 0 ]]; then
      AUTO_CDN_REASON="证书预检失败 [$( _cert_field "$_auto_out" code )] $( _cert_field "$_auto_out" reason )"
    else
      _auto_slug="$(_plan_slug)"
      [[ -n "$_auto_slug" ]] || _auto_slug="site"
      _auto_spec="$(python3 -c 'import json,sys
print(json.dumps({"domain":sys.argv[1],"port":int(sys.argv[2]),"transport":"xhttp","path":"/","slug":sys.argv[3],"dry_run":True,"cert":sys.argv[4],"key":sys.argv[5]},ensure_ascii=False))' "$DOMAIN" "$_auto_port" "$_auto_slug" "$CERT_PATH" "$KEY_PATH")"
      _auto_r=""
      _auto_rc=0
      _auto_r="$(python3 "$HERE/conf/lib/deploy.py" --apply-plan-json "$_auto_spec" 2>>"$WORK/cert.err")" || _auto_rc=$?
      _auto_ok="$(python3 -c 'import json,sys
try: print(json.loads(sys.argv[1]).get("ok"))
except Exception: print(False)' "${_auto_r:-{}}")"
      if [[ "$_auto_ok" == "True" ]]; then
        CDN_MODE="nginx"
        EFF_TIER="loopback"
        KCTL_TIER="nginx"
        export XRAY_SKIP_NGINX_AUTO=1
      else
        AUTO_CDN_REASON="nginx 不可用或站点不可写: $(python3 -c 'import json,sys
try: print(json.loads(sys.argv[1]).get("message") or "预检未通过")
except Exception: print("预检未通过")' "${_auto_r:-{}}")"
      fi
    fi
  fi
  if [[ "$CDN_MODE" == "auto" ]]; then
    CDN_MODE="off"
    _cert_require_or_fail direct
  fi
fi

# ---------------------------------------------------------------- dry-run
if [[ "$DRY" == "1" ]]; then
  log "── dry-run：以下动作不会执行 ──"
  _ci="$(_planned_cdn_idx)"; _cport="${N_PORT[$_ci]:-}"
  if [[ "$CDN_MODE" == "nginx" ]]; then
    _slug="$(_plan_slug)"
    _dp="$HERE/conf/lib/deploy.py"
    if [[ -f "$_dp" ]]; then
      _spec="$(python3 -c 'import json,sys;print(json.dumps({"domain":sys.argv[1],"port":int(sys.argv[2]),"transport":sys.argv[3],"path":sys.argv[4],"slug":sys.argv[5],"dry_run":True,"cert":sys.argv[6],"key":sys.argv[7]},ensure_ascii=False))' \
        "$DOMAIN" "$_cport" "xhttp" "/" "$_slug" "$CERT_PATH" "$KEY_PATH")"
      if _r="$(python3 "$_dp" --apply-plan-json "$_spec" 2>/dev/null)"; then :; fi
      [[ -n "${_r:-}" ]] && printf '%s' "$_r" >"$WORK/cdn.json"
    fi
  elif [[ "$CDN_MODE" == "argo" ]]; then
    python3 - "$_cport" >"$WORK/cdn.json" <<'PY'
import json, sys
print(json.dumps({"mode": "argo", "applied": False,
                  "upstream": "127.0.0.1:%s" % sys.argv[1],
                  "reason": "隧道与域名回写由 PCC 负责"}, ensure_ascii=False))
PY
  else
    printf '%s' '{"mode":"off","applied":false,"reason":""}' >"$WORK/cdn.json"
  fi
  for _idx in "${!N_TAG[@]}"; do
    _tag="${N_TAG[$_idx]}"; _act="${N_ACT[$_idx]}"; _port="${N_PORT[$_idx]}"
    _pre="${N_PRESET[$_idx]}"; _proto="${N_PROTO[$_idx]}"; _sec="${N_SEC[$_idx]}"
    _would_skip=""
    if [[ "$_PROFILE_MODE" == "1" && "$_sec" == "tls" && "$CDN_MODE" != "nginx" && -z "$DOMAIN" ]]; then
      _would_skip="（真装会进 skipped：TLS 档缺 --domain）"
    fi
    log "  [$_act] tag=$_tag preset=$_pre proto=$_proto port=$_port tier=$EFF_TIER${_would_skip:+  $_would_skip}"
    python3 - "$_tag" "$_pre" "$_proto" "$_port" "$_act" >>"$WORK/nodes.jsonl" <<'PY'
import json, sys
tag, preset, proto, port, act = sys.argv[1:6]
print(json.dumps({"tag": tag, "preset": preset, "proto": proto,
                  "port": int(port) if str(port).isdigit() else port,
                  "transport": "", "security": "", "enc": False,
                  "reused": act == "reuse", "config": "",
                  "action": act, "ok": True, "err": ""}, ensure_ascii=False))
PY
  done
  P_SERVICE="unchanged" _finish 1 OK "dry-run" 0
fi

# ---------------------------------------------------------------- CDN 预检
# --cdn nginx 先做一次**只读**预检：没有可用 nginx / server_name 冲突 /
# 现有配置坏了，在动任何节点之前就退 3/4/6 —— 否则会先建出节点再报 nginx 失败，
# 留下一个"建了但入口没配上"的半成品。
if [[ "$CDN_MODE" == "nginx" ]]; then
  _dp="$HERE/conf/lib/deploy.py"
  [[ -f "$_dp" ]] || _fail 3 UNSUPPORTED "缺少 conf/lib/deploy.py（服务端组件未安装？）"
  _slug="$(_plan_slug)"
  [[ -n "$_slug" ]] || _slug="site"
  _ci="$(_planned_cdn_idx)"
  # 证书缺失时先用 /dev/null 只探测"nginx 是否可用/站点是否冲突"，
  # 真正的证书信任等级预检在下面 ok 之后单独做（保证"没 nginx"仍退 3）。
  _spec="$(python3 -c 'import json,sys;print(json.dumps({"domain":sys.argv[1],"port":int(sys.argv[2]),"transport":"xhttp","path":"/","slug":sys.argv[3],"dry_run":True,"cert":sys.argv[4],"key":sys.argv[5]},ensure_ascii=False))' \
    "$DOMAIN" "${N_PORT[$_ci]}" "$_slug" "${CERT_PATH:-/dev/null}" "${KEY_PATH:-/dev/null}")"
  _r=""; _rc=0
  if _r="$(python3 "$_dp" --apply-plan-json "$_spec" 2>"$WORK/nginx-pre.err")"; then _rc=0; else _rc=$?; fi
  _ok="$(python3 -c 'import json,sys
try: print(json.loads(sys.argv[1]).get("ok"))
except Exception: print(False)' "${_r:-{\}}")"
  if [[ "$_ok" != "True" ]]; then
    _msg="$(python3 -c 'import json,sys
try: print(json.loads(sys.argv[1]).get("message") or "nginx 预检失败")
except Exception: print("nginx 预检失败")' "${_r:-{\}}")"
    log "$(cat "$WORK/nginx-pre.err" 2>/dev/null)"
    if [[ "$CDN_FALLBACK" == "skip" ]]; then
      # 只跳过 CDN 入口：节点按原始 tier 继续建（默认 loopback 直连形态），
      # 回执 applied=false + degraded=true，绝不声称 CDN 已配上。
      log "[警告] --cdn nginx 预检失败，按 --cdn-fallback=skip 跳过 CDN 入口: $_msg"
      CDN_SKIP_REASON="$_msg"
      CDN_DEGRADED=1
      CDN_MODE="off"
      EFF_TIER="$TIER"
      if [[ "$TIER" == "public" ]]; then KCTL_TIER="cdn"; else KCTL_TIER="loopback"; fi
      unset XRAY_SKIP_NGINX_AUTO
      _cert_require_or_fail direct
    else
      _finish 0 "$(case "$_rc" in 3) echo UNSUPPORTED;; 4) echo CONFLICT;; 6) echo NEED_MANUAL;; *) echo INTERNAL;; esac)" "$_msg" "$(case "$_rc" in 3|4|6|2) echo "$_rc";; *) echo 1;; esac)"
    fi
  else
    _cert_require_or_fail nginx
  fi
fi

# ---------------------------------------------------------------- 执行
_created=0; _had_err=0
for _idx in "${!N_TAG[@]}"; do
  _tag="${N_TAG[$_idx]}"; _act="${N_ACT[$_idx]}"; _port="${N_PORT[$_idx]}"
  _pre="${N_PRESET[$_idx]}"; _proto="${N_PROTO[$_idx]}"
  _kidx="${N_KIDX[$_idx]}"; _sec="${N_SEC[$_idx]}"

  # 契约 §10.1：profile 模式下"这一档需要域名/证书而本机没有"→ skipped[]（带原因），
  # 不建、也不算失败；其它档照常装。已存在的节点（reuse）不需要域名，照常复用。
  if [[ "$_PROFILE_MODE" == "1" && "$_act" != "reuse" && "$_sec" == "tls" \
        && "$CDN_MODE" != "nginx" && -z "$DOMAIN" ]]; then
    _add_skip "$_pre" "缺域名/证书（TLS 档需要 --domain 或 --cert，没建这一档）" NEED_MANUAL
    log "  [跳过] $_tag preset=$_pre：缺域名/证书（TLS 档）"
    continue
  fi

  if [[ "$_act" == "reuse" ]]; then
    _cfg="$(_existing_cfg "$_tag")"
    if [[ -z "$_cfg" || ! -f "$_cfg" ]]; then
      # 台账有、片段不在 = 不能假装复用成功
      _msg="现有节点台账存在但片段文件不在：$_cfg"
      _add_error "$_tag" "$_msg" "INTERNAL"
      _note_fail "$_tag" "$_port" "$_pre" "$_proto" reuse "$_msg"
      _had_err=1; continue
    fi
    _node_info "$_tag" "$_cfg" 1 "$_port" "$_pre" "$_proto" reuse 1 ""
    continue
  fi

  if [[ "$_act" == "recreate" ]]; then
    _cfg="$(_existing_cfg "$_tag")"
    if [[ -n "$_cfg" && -f "$_cfg" ]]; then
      _bd="/var/backups/pcc-xray/$(date -u +%Y%m%dT%H%M%SZ)-$$"
      if ! { mkdir -p "$_bd" 2>/dev/null && cp -a "$_cfg" "$_bd/" 2>/dev/null; }; then
        _msg="重建前备份片段失败：$_cfg"
        _add_error "$_tag" "$_msg" "NEED_MANUAL"
        _note_fail "$_tag" "$_port" "$_pre" "$_proto" recreate "$_msg"
        _had_err=1; continue
      fi
      log "  已备份旧片段: $_bd/$(basename "$_cfg")"
    fi
    _run_kctl server node remove --json --id "$_tag"
    if [[ $KRC -ne 0 ]]; then
      _msg="删除旧节点失败：$(_kmsg || tail -1 "$WORK/kctl.err")"
      _add_error "$_tag" "$_msg" "$(_kcode || echo INTERNAL)"
      _note_fail "$_tag" "$_port" "$_pre" "$_proto" recreate "$_msg"
      _had_err=1; continue
    fi
  fi

  _args=(server node create --json --no-reload --proto "$_proto" --preset "$_kidx"
         --tier "$KCTL_TIER" --tag "$_tag" --port "$_port")
  [[ -n "$DOMAIN" ]] && _args+=(--domain "$DOMAIN")
  [[ -n "$CERT_PATH" ]] && _args+=(--cert "$CERT_PATH" --key "$KEY_PATH")

  _run_kctl "${_args[@]}"
  if [[ $KRC -ne 0 ]]; then
    _code="$(_kcode || echo INTERNAL)"; _msg="$(_kmsg || tail -1 "$WORK/kctl.err")"
    _add_error "$_tag" "$_msg" "$_code"
    _note_fail "$_tag" "$_port" "$_pre" "$_proto" "$_act" "$_msg"
    _had_err=1
    # 端口冲突：重试一次自动端口（只在我们自己挑了端口时）
    if [[ "$_code" == "CONFLICT" && -z "$PORT" ]]; then
      _p2="$(_free_port)"
      _args[${#_args[@]}-1]="$_p2"
      _run_kctl "${_args[@]}"
      if [[ $KRC -eq 0 ]]; then
        # 去掉刚追加的失败记录（errors 必有；nodes 只有 profile 模式会写）
        _drop_last "$WORK/errors.jsonl"
        [[ "$_PROFILE_MODE" == "1" ]] && _drop_last "$WORK/nodes.jsonl"
        _port="$_p2"
      fi
    fi
    [[ $KRC -ne 0 ]] && continue
  fi
  _cfg="$(_kexpr '((d.get("data") or {}).get("config")) or ""')"
  _port="$(python3 -c 'import json,sys;d=json.load(sys.stdin);print(((d.get("data") or {}).get("effective") or {}).get("port") or (d.get("data") or {}).get("port") or "")' <<<"$KOUT" 2>/dev/null || printf '%s' "$_port")"
  if [[ -z "$_cfg" || ! -f "$_cfg" ]]; then
    _msg="kctl 报成功但片段不存在：$_cfg"
    _add_error "$_tag" "$_msg" "INTERNAL"
    _note_fail "$_tag" "$_port" "$_pre" "$_proto" "$_act" "$_msg"
    _had_err=1; continue
  fi
  _node_info "$_tag" "$_cfg" 0 "$_port" "$_pre" "$_proto" "$_act" 1 ""
  # kctl 回执里的 warnings 原样带出来（无认证 / 回落降级等）
  python3 - "$KOUT" "$WORK/warnings.jsonl" <<'PY'
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception:
    raise SystemExit(0)
for w in (((d.get("data") or {}).get("warnings")) or []):
    if isinstance(w, dict):
        open(sys.argv[2], "a", encoding="utf-8").write(
            json.dumps(w, ensure_ascii=False) + "\n")
PY
  _created=$((_created + 1))
  log "  已建节点: $_tag preset=$_pre（$_proto:$_port, tier=$EFF_TIER）"
done

# ---------------------------------------------------------------- 服务重载（一次）
_service="unchanged"
if (( _created > 0 )); then
  if [[ -n "${XRAY_BASE:-}" ]]; then
    _service="not-managed"
  else
    _run_kctl service status --json
    _active="$(_kexpr '((d.get("data") or {}).get("active") or "").strip()')"
    if [[ "$_active" == "active" ]]; then
      _run_kctl service restart --json
      if [[ $KRC -ne 0 ]]; then
        _add_error "" "节点已写入，但 xrayls 重启失败" "INTERNAL"
        _had_err=1; _service="restart_failed"
      else
        _service="reloaded"
      fi
    else
      _service="not-managed"
    fi
  fi
fi

# ---------------------------------------------------------------- CDN
# 一个可用节点都没有时不要再去找 nginx/argo：那只会把真实的建节点错误盖成
# 一条"deploy.py 无输出"，让调用方更难定位。
_ok_n="$(python3 - "$WORK/nodes.jsonl" <<'PY'
import json, sys
n = 0
for ln in open(sys.argv[1], encoding="utf-8"):
    ln = ln.strip()
    if not ln:
        continue
    try:
        d = json.loads(ln)
    except Exception:
        continue
    if d.get("ok") is not False:
        n += 1
print(n)
PY
)"
if [[ "$CDN_MODE" != "off" && "$_ok_n" == "0" ]]; then
  _finish 0 INTERNAL "没有成功创建/复用的节点，跳过 $CDN_MODE" 1
fi

# 回源/入口挑哪个节点：profile 模式下优先 TLS（REALITY 没法被 nginx 回源），
# 单档模式仍是那唯一一个节点。挑不到 TLS 就退回第一个可用节点。
_pick_cdn_node() {
  python3 - "$WORK/nodes.jsonl" "$_PROFILE_MODE" <<'PY'
import json, sys
mode = sys.argv[2] == "1"
lines = []
for ln in open(sys.argv[1], encoding="utf-8"):
    ln = ln.strip()
    if not ln:
        continue
    try:
        d = json.loads(ln)
    except Exception:
        continue
    if d.get("ok") is False:
        continue
    lines.append(d)
pick = lines[0] if lines else {}
if mode:
    proxiable = ("xhttp", "ws", "httpupgrade", "h2", "grpc")
    for d in lines:
        if d.get("security") == "tls" and (d.get("transport") in proxiable):
            pick = d; break
    else:
        for d in lines:
            if d.get("security") == "tls":
                pick = d; break
print(json.dumps({"port": pick.get("port"),
                  "transport": pick.get("transport") or "xhttp",
                  "path": pick.get("path") or "/",
                  "tag": pick.get("tag") or ""}, ensure_ascii=False))
PY
}

if [[ "$CDN_MODE" == "off" ]]; then
  printf '%s' '{"mode":"off","applied":false,"reason":""}' >"$WORK/cdn.json"
elif [[ "$CDN_MODE" == "argo" ]]; then
  _info="$(_pick_cdn_node)"
  _port0="$(python3 -c 'import json,sys;print(json.loads(sys.argv[1]).get("port") or "")' "$_info")"
  python3 - "$_port0" >"$WORK/cdn.json" <<'PY'
import json, sys
print(json.dumps({"mode": "argo", "applied": False,
                  "deployed": False, "tunnel_required": True,
                  "upstream": "127.0.0.1:%s" % sys.argv[1],
                  "reason": "内核不自动登录/创建/启动 Argo 隧道；需要 PCC 用已有授权"
                            "隧道调用 tunnel attach（需要 --argo-tunnel/--argo-host 与"
                            " landing 登记），内核仅把节点摆成 127.0.0.1 回源形态"},
                 ensure_ascii=False))
PY
else
  # --cdn nginx：建好节点后调用 deploy.apply_plan()（内部转 nginx_apply 的
  # apply_managed_site；生成/校验/备份/reload 全在那一个真源里）。
  _dp="$HERE/conf/lib/deploy.py"
  [[ -f "$_dp" ]] || _fail 3 UNSUPPORTED "缺少 conf/lib/deploy.py（服务端组件未安装？）"
  _info="$(_pick_cdn_node)"
  _port0="$(python3 -c 'import json,sys;print(json.loads(sys.argv[1]).get("port") or "")' "$_info")"
  _tr0="$(python3 -c 'import json,sys;print(json.loads(sys.argv[1]).get("transport") or "xhttp")' "$_info")"
  _path0="$(python3 -c 'import json,sys;print(json.loads(sys.argv[1]).get("path") or "/")' "$_info")"
  _slug="$(_plan_slug)"
  [[ -n "$_slug" ]] || _slug="site"
  _spec="$(python3 -c 'import json,sys;print(json.dumps({"domain":sys.argv[1],"port":int(sys.argv[2]),"transport":sys.argv[3],"path":sys.argv[4],"slug":sys.argv[5],"cert":sys.argv[6],"key":sys.argv[7]},ensure_ascii=False))' \
    "$DOMAIN" "$_port0" "$_tr0" "$_path0" "$_slug" "$CERT_PATH" "$KEY_PATH")"
  _r=""; _rc=0
  if _r="$(python3 "$_dp" --apply-plan-json "$_spec" 2>"$WORK/nginx.err")"; then _rc=0; else _rc=$?; fi
  [[ -n "$_r" ]] || _r='{"ok":false,"code":"INTERNAL","message":"deploy.py 无输出"}'
  python3 - "$_r" "$_port0" "$WORK" <<'PY'
import json, sys
r = json.loads(sys.argv[1]); port = sys.argv[2]; work = sys.argv[3]
r["upstream"] = "127.0.0.1:%s" % port
json.dump(r, open(work + "/cdn.json", "w", encoding="utf-8"), ensure_ascii=False)
PY
  if [[ "$_rc" -ne 0 || "$(python3 -c 'import json,sys;print(json.loads(sys.argv[1]).get("ok"))' "$_r")" != "True" ]]; then
    _msg="$(python3 -c 'import json,sys;print(json.loads(sys.argv[1]).get("message") or "nginx 配置失败")' "$_r")"
    log "$(cat "$WORK/nginx.err" 2>/dev/null)"
    _code="$(case "$_rc" in 3) echo UNSUPPORTED;; 4) echo CONFLICT;; 6) echo NEED_MANUAL;; 2) echo INVALID_ARGUMENT;; *) echo INTERNAL;; esac)"
    if (( _had_err )); then
      _add_error "" "$_msg" "$_code"
    fi
    if [[ "$CDN_FALLBACK" == "skip" ]]; then
      log "[警告] --cdn nginx 落地失败，按 --cdn-fallback=skip 跳过 CDN 入口: $_msg"
      CDN_SKIP_REASON="$_msg"
      CDN_DEGRADED=1
    else
      _finish 0 "$_code" "$_msg" "$(case "$_rc" in 3|4|6|2) echo "$_rc";; *) echo 1;; esac)"
    fi
  fi
fi

# ---------------------------------------------------------------- 收尾
if (( _had_err )); then
  _code0="$(python3 - "$WORK/errors.jsonl" <<'PY'
import json, sys
for ln in open(sys.argv[1], encoding="utf-8"):
    ln = ln.strip()
    if ln:
        try:
            print(json.loads(ln).get("code") or "INTERNAL"); break
        except Exception:
            pass
else:
    print("INTERNAL")
PY
)"
  _exit0="$(case "$_code0" in CONFLICT) echo 4;; NEED_MANUAL) echo 6;; UNSUPPORTED) echo 3;; INVALID_ARGUMENT) echo 2;; *) echo 1;; esac)"
  _finish 0 "$_code0" "partially installed" "$_exit0"
fi
P_SERVICE="$_service" _finish 1 OK "installed" 0
