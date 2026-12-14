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
cdn = None
p = os.path.join(work, "cdn.json")
if os.path.isfile(p):
    try:
        cdn = json.load(open(p, encoding="utf-8"))
    except Exception:
        cdn = None
data = {
    "project": "xray",
    "preset": os.environ.get("P_PRESET", ""),
    "tier": os.environ.get("P_TIER", ""),
    "dry_run": os.environ.get("P_DRY", "0") == "1",
    "nodes": nodes,
    "count": len(nodes),
    "service": os.environ.get("P_SERVICE", "unchanged"),
    "cdn": cdn,
}
if errs:
    data["failed"] = errs
if warns:
    data["warnings"] = warns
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
for n in lines("nodes.jsonl"):
    print(f"  {n.get('tag')}  {n.get('proto')}:{n.get('port')}  "
          f"{n.get('transport')}/{n.get('security')}  "
          f"{'reused' if n.get('reused') else 'created'}  {n.get('config','')}")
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

# 先放内建默认（最低优先级）
PRESET="vless-reality"
PROTO=""
TIER="loopback"
PORT=""
DOMAIN=""
TAG_PREFIX="pcc"
COUNT="1"
CDN_MODE="off"
ON_EXIST="reuse"

_apply_conf() { # <file>；只认大写 KV + 注释，绝不 source（不执行别人的命令）
  local f="$1" line k v n=0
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
      PRESET|PROTO|TIER|PORT|DOMAIN|TAG_PREFIX|COUNT|CDN_MODE|ON_EXIST)
        printf -v "$k" '%s' "$v" ;;
      # 分组名单（只给 --list-presets 用；不在建节点路径上消费）
      RECOMMENDED|INTERNAL) ;;
      *) log "[警告] $f:$n 未知键 $k（只认 PRESET/PROTO/TIER/PORT/DOMAIN/TAG_PREFIX/COUNT/CDN_MODE/ON_EXIST/RECOMMENDED/INTERNAL）" ;;
    esac
  done <"$f"
}

_usage() {
  cat <<'USAGE'
用法: install-preset.sh [-f FILE] [--preset NAME] [--proto P] [--port N]
                        [--domain D] [--tag-prefix S] [--tier loopback|public]
                        [--count N] [--cdn off|nginx|argo]
                        [--on-exist reuse|recreate] [--cdn-remove SLUG]
                        [--dry-run] [--json] [--force] [--list-presets] [-h|--help]

  -f FILE            额外的默认值文件（覆盖 presets/defaults.conf）
  --preset NAME      内建预设名（vless-reality / vless-xhttp-tls / socks / http …）
  --proto P          协议（与 PRESET 同协议；只给 PROTO 时用该协议第 1 档）
  --port N           监听端口；留空自动挑空闲端口
  --domain D         TLS/nginx 档的域名
  --tag-prefix S     节点名前缀（默认 pcc）
  --tier loopback|public
                     loopback = 127.0.0.1（默认，安全）；public = 0.0.0.0
  --count N          一次建几个（默认 1；tag 会自动加 -1/-2…）
  --cdn off|nginx|argo
                     off=只建节点；nginx=额外插入 pcc-<slug>.conf 并 reload；
                     argo=只把节点摆成回源形态，隧道由 PCC 负责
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

退出码：0 成功 / 2 参数错 / 3 不支持 / 4 冲突 / 6 需要人工 / 1 内部错
USAGE
}

# ---------------------------------------------------------------- 参数
CONF_FILES=()
declare -A CLI=()
CDN_REMOVE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -f) [[ $# -ge 2 ]] || _fail 2 INVALID_ARGUMENT "-f 需要一个文件"
        CONF_FILES+=("$2"); shift 2 ;;
    --preset) [[ $# -ge 2 ]] || _fail 2 INVALID_ARGUMENT "--preset 需要一个值"
        CLI[PRESET]="$2"; shift 2 ;;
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
_apply_conf "$DEFAULTS"
for _f in ${CONF_FILES[@]+"${CONF_FILES[@]}"}; do _apply_conf "$_f"; done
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

# ---------------------------------------------------------------- 校验
TIER="$(printf '%s' "$TIER" | tr 'A-Z' 'a-z')"
CDN_MODE="$(printf '%s' "$CDN_MODE" | tr 'A-Z' 'a-z')"
ON_EXIST="$(printf '%s' "$ON_EXIST" | tr 'A-Z' 'a-z')"

case "$TIER" in loopback|public) ;; *)
  _fail 2 INVALID_ARGUMENT "--tier 只能是 loopback 或 public: $TIER" ;; esac
case "$CDN_MODE" in off|nginx|argo) ;; *)
  _fail 2 INVALID_ARGUMENT "--cdn 只能是 off / nginx / argo: $CDN_MODE" ;; esac
case "$ON_EXIST" in reuse|recreate) ;; *)
  _fail 2 INVALID_ARGUMENT "--on-exist 只能是 reuse 或 recreate: $ON_EXIST" ;; esac
[[ "$COUNT" =~ ^[0-9]+$ ]] && (( 10#$COUNT >= 1 )) || \
  _fail 2 INVALID_ARGUMENT "--count 必须是正整数: $COUNT"
[[ -z "$PORT" || ( "$PORT" =~ ^[0-9]+$ && 10#$PORT -ge 1 && 10#$PORT -le 65535 ) ]] || \
  _fail 2 INVALID_ARGUMENT "--port 必须在 1-65535: $PORT"
[[ "$TAG_PREFIX" =~ ^[A-Za-z0-9._-]+$ ]] || \
  _fail 2 INVALID_ARGUMENT "--tag-prefix 只允许字母数字 . _ -: $TAG_PREFIX"

# 预设解析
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
fi
if [[ "$P_SEC" == "tls" && "$CDN_MODE" != "nginx" && -z "$DOMAIN" ]]; then
  _fail 6 NEED_MANUAL "预设 $PRESET 是 TLS 档，需要 --domain（证书/站点都按它配）"
fi
case "$EFF_TIER" in
  public) KCTL_TIER="cdn" ;;
  loopback)
    if [[ "$CDN_MODE" == "nginx" ]]; then KCTL_TIER="nginx"; else KCTL_TIER="loopback"; fi ;;
esac

export P_PRESET="$PRESET" P_TIER="$EFF_TIER" P_DRY="$DRY"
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

# 从片段读回 transport/security/enc/path（不信任任何"想要值"）
_node_info() { # <tag> <cfg> <reused 0/1> <port> -> nodes.jsonl
  python3 - "$1" "$2" "$3" "$4" >>"$WORK/nodes.jsonl" <<'PY'
import json, os, sys
tag, cfg, reused, port = sys.argv[1:5]
transport, security, enc, path = "tcp", "none", False, "/"
if cfg and os.path.isfile(cfg):
    try:
        doc = json.load(open(cfg, encoding="utf-8"))
        ibs = [x for x in (doc.get("inbounds") or [])
               if isinstance(x, dict) and not str(x.get("tag") or "").endswith("-front")]
        ib = ibs[0] if ibs else {}
        ss = ib.get("streamSettings") or {}
        transport = ss.get("network") or "tcp"
        security = ss.get("security") or "none"
        dec = (ib.get("settings") or {}).get("decryption")
        enc = bool(dec and dec != "none")
        for k in ("xhttpSettings", "wsSettings", "httpupgradeSettings", "grpcSettings"):
            p = (ss.get(k) or {}).get("path")
            if p:
                path = p if str(p).startswith("/") else "/" + str(p)
                break
    except Exception:
        pass
print(json.dumps({"tag": tag, "proto": "", "port": int(port) if str(port).isdigit() else port,
                  "transport": transport, "security": security, "enc": bool(enc),
                  "reused": reused == "1", "config": os.path.abspath(cfg) if cfg else "",
                  "path": path}, ensure_ascii=False))
PY
}

# ---------------------------------------------------------------- 计划
declare -a TAGS=() ACTIONS=() PORTS=()
_i=0
while (( _i < 10#$COUNT )); do
  _i=$((_i + 1))
  if (( 10#$COUNT == 1 )); then _tag="$TAG_PREFIX-$PRESET"; else _tag="$TAG_PREFIX-$PRESET-$_i"; fi
  TAGS+=("$_tag")
  if _tag_exists "$_tag"; then
    if [[ "$ON_EXIST" == "reuse" ]]; then
      ACTIONS+=("reuse")
      PORTS+=("$(_existing_port "$_tag")")
    else
      ACTIONS+=("recreate")
      PORTS+=("$(if [[ -n "$PORT" ]]; then printf '%s' $((10#$PORT + _i - 1)); else _free_port; fi)")
    fi
  else
    ACTIONS+=("create")
    PORTS+=("$(if [[ -n "$PORT" ]]; then printf '%s' $((10#$PORT + _i - 1)); else _free_port; fi)")
  fi
done

# ---------------------------------------------------------------- dry-run
if [[ "$DRY" == "1" ]]; then
  log "── dry-run：以下动作不会执行 ──"
  if [[ "$CDN_MODE" == "nginx" ]]; then
    _slug="$(printf '%s' "${DOMAIN:-$PRESET}" | tr 'A-Z' 'a-z' | sed 's/[^a-z0-9.-]/-/g;s/^[-.]*//;s/[-.]*$//')"
    _dp="$HERE/conf/lib/deploy.py"
    if [[ -f "$_dp" ]]; then
      _spec="$(python3 -c 'import json,sys;print(json.dumps({"domain":sys.argv[1],"port":int(sys.argv[2]),"transport":sys.argv[3],"path":sys.argv[4],"slug":sys.argv[5],"dry_run":True},ensure_ascii=False))' \
        "$DOMAIN" "${PORTS[0]}" "xhttp" "/" "$_slug")"
      if _r="$(python3 "$_dp" --apply-plan-json "$_spec" 2>/dev/null)"; then :; fi
      [[ -n "${_r:-}" ]] && printf '%s' "$_r" >"$WORK/cdn.json"
    fi
  elif [[ "$CDN_MODE" == "argo" ]]; then
    python3 - "${PORTS[0]}" >"$WORK/cdn.json" <<'PY'
import json, sys
print(json.dumps({"mode": "argo", "applied": False,
                  "upstream": "127.0.0.1:%s" % sys.argv[1],
                  "reason": "隧道与域名回写由 PCC 负责"}, ensure_ascii=False))
PY
  else
    printf '%s' '{"mode":"off","applied":false,"reason":""}' >"$WORK/cdn.json"
  fi
  for _idx in "${!TAGS[@]}"; do
    _tag="${TAGS[$_idx]}"; _act="${ACTIONS[$_idx]}"; _port="${PORTS[$_idx]}"
    log "  [$_act] tag=$_tag proto=$PROTO port=$_port tier=$EFF_TIER"
    python3 - "$_tag" "$PROTO" "$_port" "$_act" >>"$WORK/nodes.jsonl" <<'PY'
import json, sys
tag, proto, port, act = sys.argv[1:5]
print(json.dumps({"tag": tag, "proto": proto,
                  "port": int(port) if str(port).isdigit() else port,
                  "transport": "", "security": "", "enc": False,
                  "reused": act == "reuse", "config": "",
                  "action": act}, ensure_ascii=False))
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
  _slug="$(printf '%s' "${DOMAIN:-$PRESET}" | tr 'A-Z' 'a-z' | sed 's/[^a-z0-9.-]/-/g;s/^[-.]*//;s/[-.]*$//')"
  [[ -n "$_slug" ]] || _slug="site"
  _spec="$(python3 -c 'import json,sys;print(json.dumps({"domain":sys.argv[1],"port":int(sys.argv[2]),"transport":"xhttp","path":"/","slug":sys.argv[3],"dry_run":True},ensure_ascii=False))' \
    "$DOMAIN" "${PORTS[0]}" "$_slug")"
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
    _finish 0 "$(case "$_rc" in 3) echo UNSUPPORTED;; 4) echo CONFLICT;; 6) echo NEED_MANUAL;; *) echo INTERNAL;; esac)" "$_msg" "$(case "$_rc" in 3|4|6|2) echo "$_rc";; *) echo 1;; esac)"
  fi
fi

# ---------------------------------------------------------------- 执行
_created=0; _had_err=0
for _idx in "${!TAGS[@]}"; do
  _tag="${TAGS[$_idx]}"; _act="${ACTIONS[$_idx]}"; _port="${PORTS[$_idx]}"
  if [[ "$_act" == "reuse" ]]; then
    _cfg="$(_existing_cfg "$_tag")"
    if [[ -z "$_cfg" || ! -f "$_cfg" ]]; then
      # 台账有、片段不在 = 不能假装复用成功
      _add_error "$_tag" "现有节点台账存在但片段文件不在：$_cfg" "INTERNAL"
      _had_err=1; continue
    fi
    _node_info "$_tag" "$_cfg" 1 "$_port"
    _proto="$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print((d.get("inbounds") or [{}])[0].get("protocol") or "")' "$_cfg" 2>/dev/null || true)"
    python3 - "$WORK/nodes.jsonl" "$_tag" "$_proto" <<'PY'
import json, sys
p, tag, proto = sys.argv[1:4]
lines = [json.loads(x) for x in open(p, encoding="utf-8") if x.strip()]
lines[-1]["proto"] = proto
open(p, "w", encoding="utf-8").write("".join(json.dumps(x, ensure_ascii=False) + "\n" for x in lines))
PY
    continue
  fi

  if [[ "$_act" == "recreate" ]]; then
    _cfg="$(_existing_cfg "$_tag")"
    if [[ -n "$_cfg" && -f "$_cfg" ]]; then
      _bd="/var/backups/pcc-xray/$(date -u +%Y%m%dT%H%M%SZ)-$$"
      mkdir -p "$_bd" 2>/dev/null && cp -a "$_cfg" "$_bd/" 2>/dev/null || {
        _add_error "$_tag" "重建前备份片段失败：$_cfg" "NEED_MANUAL"
        _had_err=1; continue; }
      log "  已备份旧片段: $_bd/$(basename "$_cfg")"
    fi
    _run_kctl server node remove --json --id "$_tag"
    if [[ $KRC -ne 0 ]]; then
      _add_error "$_tag" "删除旧节点失败：$(_kmsg || tail -1 "$WORK/kctl.err")" "$(_kcode || echo INTERNAL)"
      _had_err=1; continue
    fi
  fi

  _args=(server node create --json --no-reload --proto "$PROTO" --preset "$P_KIDX"
         --tier "$KCTL_TIER" --tag "$_tag" --port "$_port")
  [[ -n "$DOMAIN" ]] && _args+=(--domain "$DOMAIN")

  _run_kctl "${_args[@]}"
  if [[ $KRC -ne 0 ]]; then
    _code="$(_kcode || echo INTERNAL)"; _msg="$(_kmsg || tail -1 "$WORK/kctl.err")"
    _add_error "$_tag" "$_msg" "$_code"
    _had_err=1
    # 端口冲突：重试一次自动端口（只在我们自己挑了端口时）
    if [[ "$_code" == "CONFLICT" && -z "$PORT" ]]; then
      _p2="$(_free_port)"
      _args[${#_args[@]}-1]="$_p2"
      _run_kctl "${_args[@]}"
      if [[ $KRC -eq 0 ]]; then
        # 去掉刚追加的失败记录
        python3 - "$WORK/errors.jsonl" <<'PY'
import sys
p = sys.argv[1]
lines = [x for x in open(p, encoding="utf-8") if x.strip()]
if lines: lines = lines[:-1]
open(p, "w", encoding="utf-8").writelines(lines)
PY
        _port="$_p2"
      fi
    fi
    [[ $KRC -ne 0 ]] && continue
  fi
  _cfg="$(_kexpr '((d.get("data") or {}).get("config")) or ""')"
  _port="$(python3 -c 'import json,sys;d=json.load(sys.stdin);print(((d.get("data") or {}).get("effective") or {}).get("port") or (d.get("data") or {}).get("port") or "")' <<<"$KOUT" 2>/dev/null || printf '%s' "$_port")"
  [[ -z "$_cfg" || ! -f "$_cfg" ]] && {
    _add_error "$_tag" "kctl 报成功但片段不存在：$_cfg" "INTERNAL"; _had_err=1; continue; }
  _node_info "$_tag" "$_cfg" 0 "$_port"
  _proto="$(_kexpr '((d.get("data") or {}).get("protocol")) or ""')"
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
  python3 - "$WORK/nodes.jsonl" "$_tag" "$_proto" <<'PY'
import json, sys
p, tag, proto = sys.argv[1:4]
lines = [json.loads(x) for x in open(p, encoding="utf-8") if x.strip()]
for x in lines:
    if x.get("tag") == tag:
        x["proto"] = proto
open(p, "w", encoding="utf-8").write("".join(json.dumps(x, ensure_ascii=False) + "\n" for x in lines))
PY
  _created=$((_created + 1))
  log "  已建节点: $_tag ($PROTO:$_port, tier=$EFF_TIER)"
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
# 一个节点都没成功时不要再去找 nginx：那只会把真实的建节点错误盖成
# 一条"deploy.py 无输出"，让调用方更难定位。
if [[ "$CDN_MODE" == "nginx" && ! -s "$WORK/nodes.jsonl" ]]; then
  _finish 0 INTERNAL "没有成功创建/复用的节点，跳过 nginx" 1
fi
if [[ "$CDN_MODE" == "off" ]]; then
  printf '%s' '{"mode":"off","applied":false,"reason":""}' >"$WORK/cdn.json"
elif [[ "$CDN_MODE" == "argo" ]]; then
  _port0="$(python3 - "$WORK/nodes.jsonl" <<'PY'
import json, sys
lines = [json.loads(x) for x in open(sys.argv[1], encoding="utf-8") if x.strip()]
print(lines[0]["port"] if lines else "")
PY
)"
  python3 - "$_port0" >"$WORK/cdn.json" <<'PY'
import json, sys
print(json.dumps({"mode": "argo", "applied": False,
                  "upstream": "127.0.0.1:%s" % sys.argv[1],
                  "reason": "隧道与域名回写由 PCC 负责"}, ensure_ascii=False))
PY
else
  # --cdn nginx：建好节点后调用 deploy.apply_plan()（内部转 nginx_apply 的
  # apply_managed_site；生成/校验/备份/reload 全在那一个真源里）。
  _dp="$HERE/conf/lib/deploy.py"
  [[ -f "$_dp" ]] || _fail 3 UNSUPPORTED "缺少 conf/lib/deploy.py（服务端组件未安装？）"
  _info="$(python3 - "$WORK/nodes.jsonl" <<'PY'
import json, sys
lines = [json.loads(x) for x in open(sys.argv[1], encoding="utf-8") if x.strip()]
n = lines[0] if lines else {}
print(json.dumps({"port": n.get("port"), "transport": n.get("transport") or "xhttp",
                  "path": n.get("path") or "/", "tag": n.get("tag") or ""},
                 ensure_ascii=False))
PY
)"
  _port0="$(python3 -c 'import json,sys;print(json.loads(sys.argv[1]).get("port") or "")' "$_info")"
  _tr0="$(python3 -c 'import json,sys;print(json.loads(sys.argv[1]).get("transport") or "xhttp")' "$_info")"
  _path0="$(python3 -c 'import json,sys;print(json.loads(sys.argv[1]).get("path") or "/")' "$_info")"
  _slug="$(printf '%s' "${DOMAIN:-$PRESET}" | tr 'A-Z' 'a-z' | sed 's/[^a-z0-9.-]/-/g;s/^[-.]*//;s/[-.]*$//')"
  [[ -n "$_slug" ]] || _slug="site"
  _spec="$(python3 -c 'import json,sys;print(json.dumps({"domain":sys.argv[1],"port":int(sys.argv[2]),"transport":sys.argv[3],"path":sys.argv[4],"slug":sys.argv[5]},ensure_ascii=False))' \
    "$DOMAIN" "$_port0" "$_tr0" "$_path0" "$_slug")"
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
    _finish 0 "$_code" "$_msg" "$(case "$_rc" in 3|4|6|2) echo "$_rc";; *) echo 1;; esac)"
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
