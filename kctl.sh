#!/usr/bin/env bash
# kctl.sh —— xray--core 的统一 CLI 薄适配层（PCC Core CLI v1.0）
#
# 设计约束：
#   * 不实现任何协议生成 / 配置合并；
#   * 只做：参数校验 → 调用本项目已有入口（xbd / nodes.py / systemd）→ 输出 JSON；
#   * 既有脚本一行未改，本文件可随时删除。
#
# 关键事实（审计确认，写在这里避免后人再猜）：
#   * 客户端命令行入口是 `xbd`（Client/bin/xbd），26 个顶层命令 +
#     node/list/use/remove/apply/status --json 等；`xbd status --json` 原生支持。
#   * 订阅台账：`<prefix>/runtime/subs.json`，每条含
#       id / name / **prefix** / url / kind / **nodes[]** / added_at
#     （Client/lib/subs.py:35-135）。`nodes[]` 是该订阅带来的节点文件列表 →
#     按来源删除可以做到**精确**，不需要自建映射。
#   * 节点文件：`<prefix>/nodes/node-*.json`，`current` 是指向当前节点的软链。
#   * `xbd node remove` 接受 <编号|文件名>，且**拒绝删除当前节点**（要先 switch）。
#   * 服务端节点列表：`python3 conf/lib/nodes.py <conf_dir> json`（原生 JSON）。
#
# 退出码：0 OK / 2 参数 / 3 不支持 / 4 不存在 / 5 冲突 / 6 权限 / 7 缺依赖 / 8 超时 / 1 内部

set -u
set -o pipefail

SCHEMA=1
PROJECT="xray"

# --json 必须最先解析：否则早期错误会走人类可读分支，调用方拿不到 JSON
JSON=0
_args=()
for _a in "$@"; do
  if [[ "$_a" == "--json" ]]; then JSON=1; else _args+=("$_a"); fi
done
set -- ${_args[@]+"${_args[@]}"}

_json_fail() {  # code msg data exit
  python3 - "$1" "$2" "${3:-null}" "$PROJECT" "$SCHEMA" <<'PY'
import json, sys
code, msg, data, project, schema = sys.argv[1:6]
try:
    d = json.loads(data) if data and data != "null" else None
except Exception:
    d = None
sys.stdout.write(json.dumps({"ok": False, "code": code, "message": msg, "data": d,
                             "meta": {"schema": int(schema), "project": project}},
                            ensure_ascii=False) + "\n")
PY
  exit "${4:-1}"
}

_json_ok() { python3 - "$1" "${2:-}" "$PROJECT" "$SCHEMA" <<'PY'
import json, sys
data, msg, project, schema = sys.argv[1:5]
try:
    d = json.loads(data)
except Exception:
    d = None
sys.stdout.write(json.dumps({"ok": True, "code": "OK", "message": msg, "data": d,
                             "meta": {"schema": int(schema), "project": project}},
                            ensure_ascii=False) + "\n")
PY
}

_human() { python3 - "$1" <<'PY'
import json, sys
doc = json.loads(sys.argv[1]); d = doc.get("data")
if not doc.get("ok"):
    print(f"错误[{doc['code']}]: {doc.get('message','')}", file=sys.stderr); sys.exit(0)
if isinstance(d, dict):
    for k, v in d.items():
        print(f"{k}: {v}" if not isinstance(v, (dict, list))
              else f"{k}:\n{json.dumps(v, ensure_ascii=False, indent=2)}")
PY
}

emit() { if [[ "$JSON" == "1" ]]; then _json_ok "$1" "${2:-}"; else _human "$(_json_ok "$1" "${2:-}")"; fi; }

# 取值型选项的统一守卫。★ 不能写成 `x="${2:-}"; shift 2`：
# 只剩一个参数时 bash 的 `shift 2` 会**失败且不位移** → while 循环原地打转。
_need_val() { # <选项> <该选项后还剩几个参数> <值>
  [[ "${2:-0}" -ge 2 && -n "${3:-}" ]] && return 0
  JSON=1; _json_fail INVALID_ARGUMENT "$1 需要一个值" "null" 2
}

# ------------------------------------------------------------------ 路径发现
_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_is_root() {
  [[ -n "${1:-}" && -d "$1" ]] || return 1
  # 只要具备"服务端配置目录"或"客户端节点目录"就认为是安装根。
  # 不能要求 bin/ 存在——实测有的安装把二进制放在 /usr/local/bin，根目录里没有 bin/。
  [[ -d "$1/conf" || -d "$1/nodes" || -f "$1/xray-panel.sh" \
     || -f "$1/Client/bin/xbd" || -f "$1/Client/lib/actions.sh" ]]
}

ROOT=""
if [[ -n "${XRAY_ROOT:-}" ]]; then
  _is_root "$XRAY_ROOT" && ROOT="$XRAY_ROOT"
else
  for c in "$_script_dir/Client" "$_script_dir" /root/catmi/xray /opt/xray-browser-dialer /usr/local/xray; do
    if _is_root "$c"; then ROOT="$c"; break; fi
  done
fi
[[ -z "$ROOT" ]] && { JSON=1; _json_fail DEPENDENCY_MISSING "找不到 xray 安装目录（可用 XRAY_ROOT 指定）" "null" 7; }

# 客户端根：xbd 安装在 <PREFIX>，其 lib 在 Client/lib
CLIENT_PREFIX="${XBD_PREFIX:-}"
if [[ -z "$CLIENT_PREFIX" ]]; then
  for c in "$ROOT" /opt/xray-browser-dialer /root/catmi/xray; do
    [[ -d "$c/nodes" ]] && { CLIENT_PREFIX="$c"; break; }
  done
fi

XBD_BIN=""
for c in "$ROOT/Client/bin/xbd" "$CLIENT_PREFIX/bin/xbd" /opt/xray-browser-dialer/bin/xbd; do
  [[ -x "$c" ]] && { XBD_BIN="$c"; break; }
done

detect_role() {
  [[ -n "${KCTL_ROLE:-}" ]] && { printf '%s' "$KCTL_ROLE"; return; }
  if [[ -n "$CLIENT_PREFIX" && -d "$CLIENT_PREFIX/nodes" ]]; then printf 'client'; return; fi
  if [[ -d "$ROOT/conf" ]]; then printf 'server'; return; fi
  printf 'unknown'
}

cmd_version() {
  local ver="unknown" core="unknown" b
  for f in "$ROOT/VERSION" "$ROOT/Client/VERSION" "$_script_dir/VERSION"; do
    [[ -f "$f" ]] && { ver="$(head -1 "$f" 2>/dev/null)"; break; }
  done
  for b in "$ROOT/bin/xray" "$ROOT/xray" "$CLIENT_PREFIX/bin/xray" /usr/local/bin/xray; do
    [[ -x "$b" ]] && { core="$("$b" version 2>/dev/null | head -1)"; break; }
  done
  emit "$(python3 - "$PROJECT" "$ver" "$core" "$SCHEMA" <<'PY'
import json, sys
p, v, c, s = sys.argv[1:5]
print(json.dumps({"project": p, "project_version": v, "core_version": c, "schema": int(s)}))
PY
)" "ok"
}

cmd_capabilities() {
  local role; role="$(detect_role)"
  local has_client="false" has_server="false"
  # 同理：必须有真实的客户端前缀目录（含 nodes/）才算具备客户端能力
  if [[ -n "$XBD_BIN" && -n "$CLIENT_PREFIX" && -d "$CLIENT_PREFIX/nodes" ]]; then
    has_client="true"
  fi
  [[ -d "$ROOT/conf" ]] && has_server="true"
  # remove 的真实前提是 conf/node.sh（删除动作全在它里面）。没有它就报 supported:false，
  # 不能靠"conf 目录存在"推断 —— RN 实测：能力表说 remove 支持，调用却回
  # "缺少 conf/node.sh"，这就是**能力表撒谎**，比不支持更糟。
  local remove_ok="false"
  [[ -f "$ROOT/conf/node.sh" ]] && remove_ok="true"
  # create 的支持由「conf/mknode.sh 有 argv 前端」决定, 不靠猜:
  # 老版本脚本 (没有 --help) 会 grep 不到, 于是这里如实报 supported:false。
  local create_ok="false" create_protos=""
  if [[ -f "$ROOT/conf/mknode.sh" ]] && \
     grep -q -- '--proto' "$ROOT/conf/mknode.sh" 2>/dev/null && \
     grep -q -- '--json'  "$ROOT/conf/mknode.sh" 2>/dev/null; then
    create_ok="true"
    # 协议清单从预置表现取 (单一真相来源, 适配层不留第二份)
    if [[ -r "$ROOT/conf/lib/preset.sh" ]]; then
      create_protos="$(bash -c 'source "$1" 2>/dev/null; x_preset_protocols' _ \
                       "$ROOT/conf/lib/preset.sh" 2>/dev/null | paste -sd, -)"
    fi
  fi
  # ---- 两个只读子命令, supported 按**本机实况**报, 不预设 true (能力表不撒谎):
  #   validate 需要 ① conf/ 存在 ② 本机有 xray 二进制 (没有内核就没法 run -test);
  #   export   只需要 conf/ 存在 (纯读片段, 不需要内核)。
  local validate_ok="false" export_ok="false" xray_bin="" vreason="" c
  if [[ -d "$ROOT/conf" ]]; then
    export_ok="true"
    for c in "${XRAY_BIN:-}" "${XRAY_BASE:-}/xrayls" "${XRAY_BASE:-}/bin/xray" \
             "$ROOT/bin/xray" /usr/local/bin/xray /usr/bin/xray; do
      [[ -n "$c" && -x "$c" ]] && { validate_ok="true"; xray_bin="$c"; break; }
    done
    if [[ "$validate_ok" != "true" ]]; then
      c="$(command -v xray 2>/dev/null || true)"
      [[ -n "$c" && -x "$c" ]] && { validate_ok="true"; xray_bin="$c"; }
    fi
    [[ "$validate_ok" == "true" ]] || \
      vreason="本机找不到 xray 内核二进制（无法执行 xray run -test）"
  else
    vreason="服务端 conf/ 目录不存在（未安装）"
  fi
  emit "$(python3 - "$role" "$has_client" "$remove_ok" "$SCHEMA" "$CLIENT_PREFIX" \
                          "$create_ok" "$create_protos" "$validate_ok" \
                          "$export_ok" "$xray_bin" "$vreason" <<'PY'
import json, sys
role, hc, hs, schema, cprefix, cok, cprotos, vok, eok, kbin, vreason = sys.argv[1:12]
b = lambda s: s == "true"
protos = [p for p in (cprotos or "").split(",") if p]
print(json.dumps({
  "schema": int(schema), "role": role, "client_prefix": cprefix,
  "commands": {
    "version":       {"supported": True, "since": 1},
    "status":        {"supported": True, "since": 1},
    "capabilities":  {"supported": True, "since": 1},
    "client.list":   {"supported": b(hc), "since": 1 if b(hc) else None},
    # isolated：导入时把组名传给 xbd，它会在 runtime/subs.json 登记该来源
    # 并把本次新增的节点文件记进 nodes[]；删除按 nodes[] 精确移除。
    # 已在真实客户端目录副本上验证：两来源各自登记、删除其一节点数 12→11、另一来源完好。
    "client.import": {"supported": b(hc), "since": 1 if b(hc) else None,
                      "isolated": True if b(hc) else False,
                      "isolation": "per-subscription-nodes-list" if b(hc) else None,
                      "modes": ["url"] if b(hc) else []},
    "client.remove": {"supported": b(hc), "since": 1 if b(hc) else None},
    "client.apply":  {"supported": b(hc), "since": 1 if b(hc) else None},
    "client.check":  {"supported": b(hc), "since": 1 if b(hc) else None},
    "server.nodes":  {"supported": b(hs), "since": 1 if b(hs) else None},
    # create 由 conf/mknode.sh 的 argv 前端实现：UUID/密码/自签证书/REALITY 密钥对
    # 全部自动生成；落盘后走 deploy.py 的 kernel_check（xray run -test），失败删片段。
    "server.node.create": ({"supported": True, "since": 1, "protocols": protos,
                            "presets": True, "auto": ["uuid", "password",
                                                      "self_signed_cert",
                                                      "reality_keypair", "port_conflict_detection"],
                            "kernel_check": "xray run -test"}
                           if b(cok) else
                           {"supported": False,
                            "reason": "conf/mknode.sh 缺少 argv 前端（旧版本脚本）"}),
    "server.node.remove": {"supported": b(hs), "since": 1 if b(hs) else None,
                           "reason": None if b(hs) else "缺少 conf/node.sh（删除入口）"},
    # validate：整目录 `xray run -test -confdir <conf>` 为准（能抓跨片段冲突），
    # 失败时用 conf/lib/deploy.py 的 kernel_check 逐片段归属；只读，不动服务。
    "server.config.validate": ({"supported": True, "since": 1, "json": True,
                                "read_only": True, "kernel_check": "xray run -test",
                                "kernel_bin": kbin or None}
                               if b(vok) else
                               {"supported": False, "reason": vreason or "缺少校验前提"}),
    # export：纯读 conf/*.json（排除 00-base.json），**白名单**只出
    # name/protocol/port/config，凭据从头到尾不读 → secrets_included:false。
    "server.node.export": ({"supported": True, "since": 1, "json": True,
                            "read_only": True, "secrets_included": False,
                            "excludes": ["00-base.json"],
                            "fields": ["name", "protocol", "port", "config"]}
                           if b(eok) else
                           {"supported": False,
                            "reason": "服务端 conf/ 目录不存在（未安装）"}),
    "service.control":    {"supported": True, "since": 1},
  },
  "prefix": {"server": "X_SERVER_NAME", "client": "由 xbd subs.json 的 prefix 提供"},
}, ensure_ascii=False))
PY
)" "ok"
}

cmd_status() {
  local role="${1:-$(detect_role)}" payload
  payload="$(python3 - "$role" "$ROOT" "$CLIENT_PREFIX" "$XBD_BIN" <<'PY'
import json, os, subprocess, sys, glob
role, root, cprefix, xbd = sys.argv[1:5]

def q(a):
    try: return subprocess.run(a, capture_output=True, text=True, timeout=8).stdout.strip()
    except Exception: return "unknown"

out = {"role": role, "root": root, "client_prefix": cprefix, "installed": False}
if role == "client":
    unit = "xray-client.service"
    nodes = glob.glob(os.path.join(cprefix, "nodes", "node-*.json")) if cprefix else []
    subs = []
    sp = os.path.join(cprefix or "", "runtime", "subs.json")
    if os.path.isfile(sp):
        try: subs = (json.load(open(sp, encoding="utf-8")).get("subs") or [])
        except Exception: subs = []
    out.update({"installed": bool(cprefix), "node_count": len(nodes),
                "subscription_count": len(subs), "units": {unit: {"active": q(["systemctl","is-active",unit]),
                                                                  "enabled": q(["systemctl","is-enabled",unit])}}})
else:
    unit = "xrayls.service"
    nodes = [f for f in glob.glob(os.path.join(root or "", "conf", "*.json"))
             if not os.path.basename(f).startswith("00-")]
    out.update({"installed": bool(root), "node_count": len(nodes),
                "units": {unit: {"active": q(["systemctl","is-active",unit]),
                                  "enabled": q(["systemctl","is-enabled",unit])}}})
print(json.dumps(out, ensure_ascii=False))
PY
)"
  emit "$payload" "ok"
}

# ------------------------------------------------------------------ client list
cmd_client_list() {
  [[ -n "$CLIENT_PREFIX" ]] || { JSON=1; _json_fail UNSUPPORTED "未安装客户端组件" "null" 3; }
  emit "$(python3 - "$CLIENT_PREFIX" <<'PY'
import json, os, sys, glob
cp = sys.argv[1]
sp = os.path.join(cp, "runtime", "subs.json")
subs = []
if os.path.isfile(sp):
    try: subs = (json.load(open(sp, encoding="utf-8")).get("subs") or [])
    except Exception: subs = []
out = []
for s in subs:
    files = s.get("nodes") or []
    exist = [f for f in files if os.path.exists(os.path.join(cp, "nodes", f))] if files else []
    out.append({
        "source_id": s.get("prefix") or s.get("id") or "",
        "name": s.get("name") or "",
        "prefix": s.get("prefix") or "",
        "url_set": bool(s.get("url")),
        "kind": s.get("kind") or "",
        "nodes_declared": len(files),
        "nodes_found": len(exist),
        "last_ok": s.get("last_ok") or 0,
        "last_error": s.get("last_error") or "",
    })
all_nodes = [os.path.basename(f) for f in glob.glob(os.path.join(cp, "nodes", "node-*.json"))]
print(json.dumps({"node_count": len(all_nodes),
                  "subscription_count": len(out), "subscriptions": out,
                  "nodes": sorted(all_nodes)[:300]}, ensure_ascii=False))
PY
)" "ok"
}

# ------------------------------------------------------------------ client import
cmd_client_import() {
  [[ -n "$XBD_BIN" ]] || { JSON=1; _json_fail UNSUPPORTED "未找到 xbd 可执行文件" "null" 3; }
  local url="" name="" prefix="" sid="" dry=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --url) url="${2:-}"; shift 2 ;;
      --name) name="${2:-}"; shift 2 ;;
      --prefix) prefix="${2:-}"; shift 2 ;;
      --source-id) sid="${2:-}"; shift 2 ;;
      --dry-run) dry=1; shift ;;
      *) JSON=1; _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2 ;;
    esac
  done
  [[ -n "$url" ]] || { JSON=1; _json_fail INVALID_ARGUMENT "必须给 --url（xray 客户端只支持从订阅地址导入）" "null" 2; }
  local label="${prefix:-${sid:-${name:-}}}"

  if [[ "$dry" == "1" ]]; then
    emit "$(python3 - "$url" "$label" <<'PY'
import json, sys
print(json.dumps({"dry_run": True, "source": sys.argv[1], "prefix": sys.argv[2],
                  "would_call": "xbd node sub <url>"}))
PY
)" "dry-run"
    return 0
  fi

  local before after rc out
  before="$(ls "$CLIENT_PREFIX"/nodes/node-*.json 2>/dev/null | wc -l)"
  # 第二个位置参数是"组名"：传了它，xbd 才会在 runtime/subs.json 里登记这条订阅、
  # 并把本次新增的节点文件 stamp 进该组的 nodes[]。不传则只导入节点、不登记，
  # 之后无法按来源删除（实测过）。
  out="$(CLIENT_SUB_NAME="$label" "$XBD_BIN" node sub "$url" "${label:-}" 2>&1 </dev/null)"; rc=$?
  after="$(ls "$CLIENT_PREFIX"/nodes/node-*.json 2>/dev/null | wc -l)"
  local tail; tail="$(printf '%s' "$out" | tail -3 | tr '\n' ' ' | cut -c1-300)"
  if [[ $rc -ne 0 ]]; then
    _json_fail INTERNAL "导入失败: $tail" \
      "$(python3 -c 'import json,sys;print(json.dumps({"node_count_before":int(sys.argv[1]),"node_count_after":int(sys.argv[2])}))' "$before" "$after")" 1
  fi
  emit "$(python3 - "$label" "$before" "$after" "$tail" <<'PY'
import json, sys
lbl, b, a, log = sys.argv[1:5]
print(json.dumps({"source_id": lbl, "node_count_before": int(b), "node_count_after": int(a),
                  "log_tail": log}, ensure_ascii=False))
PY
)" "imported"
}

# ------------------------------------------------------------------ client remove
# 按 subs.json 里该订阅的 nodes[] 精确删除（不做前缀 glob，避免误删同名节点）
cmd_client_remove() {
  [[ -n "$CLIENT_PREFIX" ]] || { JSON=1; _json_fail UNSUPPORTED "未安装客户端组件" "null" 3; }
  local sid=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --source-id) sid="${2:-}"; shift 2 ;;
      *) JSON=1; _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2 ;;
    esac
  done
  [[ -n "$sid" ]] || { JSON=1; _json_fail INVALID_ARGUMENT "必须给 --source-id" "null" 2; }

  local payload rc=0
  payload="$(python3 - "$CLIENT_PREFIX" "$sid" <<'PY'
import json, os, sys
cp, sid = sys.argv[1:3]
sp = os.path.join(cp, "runtime", "subs.json")
doc = {"subs": []}
if os.path.isfile(sp):
    try: doc = json.load(open(sp, encoding="utf-8"))
    except Exception: doc = {"subs": []}
subs = doc.get("subs") or []
hit = [s for s in subs if (s.get("prefix") == sid or s.get("id") == sid)]
if not hit:
    print(json.dumps({"source_id": sid, "removed": False, "nodes_deleted": 0,
                      "reason": "source not found (idempotent)"}))
    sys.exit(0)
rec = hit[0]
deleted, missing = 0, 0
for rel in (rec.get("nodes") or []):
    p = os.path.join(cp, "nodes", rel) if not os.path.isabs(rel) else rel
    try:
        os.remove(p); deleted += 1
    except FileNotFoundError:
        missing += 1
    except OSError:
        missing += 1
doc["subs"] = [s for s in subs if s is not rec]
tmp = sp + ".kctl-tmp"
json.dump(doc, open(tmp, "w", encoding="utf-8"), ensure_ascii=False, indent=1)
os.replace(tmp, sp)
print(json.dumps({"source_id": rec.get("prefix") or sid, "removed": True,
                  "nodes_deleted": deleted, "nodes_missing": missing,
                  "log_tail": "已按 subs.json 的 nodes[] 精确删除"}, ensure_ascii=False))
PY
)" || rc=$?
  [[ -z "$payload" ]] && { JSON=1; _json_fail INTERNAL "删除失败" "null" 1; }
  emit "$payload" "removed"
  # 删除后重新生成运行配置（会 restart，失败不影响删除结果）
  [[ -n "$XBD_BIN" ]] && "$XBD_BIN" apply >/dev/null 2>&1 || true
}

cmd_client_action() {  # check|apply
  [[ -n "$XBD_BIN" ]] || { JSON=1; _json_fail UNSUPPORTED "未找到 xbd" "null" 3; }
  local act="$1" out rc
  if [[ "$act" == "check" ]]; then
    local gen="$ROOT/Client/lib/genconfig.py"
    [[ -f "$gen" ]] || { JSON=1; _json_fail UNSUPPORTED "缺少 genconfig.py" "null" 3; }
    out="$(python3 "$gen" --all-nodes --nodes-dir "$CLIENT_PREFIX/nodes" \
           --output /tmp/.kctl-xray-check.json --mode normal \
           --validate-with "$(command -v xray || echo "$ROOT/bin/xray")" 2>&1)"; rc=$?
  else
    out="$("$XBD_BIN" apply 2>&1 </dev/null)"; rc=$?
  fi
  local tail; tail="$(printf '%s' "$out" | tail -3 | tr '\n' ' ' | cut -c1-300)"
  [[ $rc -ne 0 ]] && _json_fail INTERNAL "$act 失败: $tail" "null" 1
  emit "$(python3 -c 'import json,sys;print(json.dumps({"action":sys.argv[1],"ok":True,"log_tail":sys.argv[2]},ensure_ascii=False))' "$act" "$tail")" "ok"
}

cmd_server_nodes() {
  # 首选项目自带的 nodes.py（原生 JSON 输出）；没有就退回只读解析 conf/*.json。
  # 实测：有的安装目录里没有 conf/lib/nodes.py，直接报错会让 PCC 误判为"不具备该能力"。
  #
  # ★ 两条路径的**计数口径必须一致**，且都必须自己说明"我是不是降级视图"。
  #   理由：生产上 fallback 才是常态（install.sh 不铺 conf/，conf/ 由面板取到
  #   /tmp 缓存，重启即空），所以 PCC 看到的 node_count 基本上来自 fallback。
  #   以前 fallback 不跳 `*-front`（nodes.py:283 会跳），而 REALITY 前置是同一
  #   片段里的第二个入站、**不是节点** —— 每个跨层分离节点因此多算一条，
  #   面板上的节点数比真实的、客户端能连的多 (V-73)。
  #   字段仍比 nodes.py 薄（无 sni/path/凭据/分享链接），所以两路都显式带
  #   degraded / rich：调用方不必靠"字段缺没缺"猜自己在看哪个视图。
  local npy="$ROOT/conf/lib/nodes.py" out rc
  if [[ -f "$npy" ]]; then
    out="$(python3 "$npy" "$ROOT/conf" json 2>/dev/null)"; rc=$?
    if [[ $rc -eq 0 && -n "$out" ]]; then
      # 统一信封：主路径补 node_count（nodes.py 只给 nodes/unreadable）与
      # 非降级标记。解析失败就落到 fallback，不把半截输出发给调用方。
      out="$(printf '%s' "$out" | python3 -c '
import json, sys
d = json.load(sys.stdin)
if not isinstance(d, dict):
    sys.exit(1)
d["node_count"] = len(d.get("nodes") or [])
d["source"] = "conf/lib/nodes.py"
d["degraded"] = False
d["rich"] = True
print(json.dumps(d, ensure_ascii=False))
' 2>/dev/null)" || out=""
      [[ -n "$out" ]] && { emit "$out" "ok"; return 0; }
    fi
  fi
  out="$(python3 - "$ROOT/conf" <<'PY'
import json, os, sys, glob
cdir = sys.argv[1]
nodes, bad = [], []
for p in sorted(glob.glob(os.path.join(cdir, "*.json"))):
    base = os.path.basename(p)
    if base.startswith("00-"):
        continue
    try:
        doc = json.load(open(p, encoding="utf-8"))
    except Exception as e:
        bad.append([base, str(e)[:120]])
        continue
    if not isinstance(doc, dict):
        bad.append([base, "顶层不是对象"])
        continue
    for ib in (doc.get("inbounds") or []):
        tag = ib.get("tag") or base[:-5]
        # REALITY 前置 (#4118) 只做握手再 fallback 进同一个 xhttp 入站，
        # 不是节点：算进来会让 node_count 偏大，且它没有公钥/路径。
        # 判据与 nodes.py:283 完全一致（取入站 tag，不看文件名）。
        if str(ib.get("tag") or "").endswith("-front"):
            continue
        nodes.append({"id": tag, "tag": tag, "protocol": ib.get("protocol", ""),
                      "port": ib.get("port"), "file": base})
print(json.dumps({"node_count": len(nodes), "nodes": nodes, "unreadable": bad,
                  "source": "conf/*.json (fallback)",
                  "degraded": True, "rich": False,
                  "degraded_reason": "conf/lib/nodes.py 缺失或不可用：只读解析 conf/*.json，"
                                     "无 sni/path/凭据/分享链接字段"},
                 ensure_ascii=False))
PY
)"; rc=$?
  [[ $rc -ne 0 || -z "$out" ]] && { JSON=1; _json_fail INTERNAL "读取服务端节点失败" "null" 1; }
  emit "$out" "ok"
}

# ------------------------------------------------- server config validate
# `kctl.sh server config validate --json`
#
# 判据只有一条: **内核自己怎么说**。适配层不做 JSON schema 校验、不猜字段 ——
# 第二套校验迟早和内核漂移, 还会把内核能跑过的配置判成坏 (假失败)。
#
# 两个层次, 各有分工 (实测都必要):
#   ① 整目录 `xray run -test -confdir <conf>`: 与 xrayls.service 的加载形态
#      逐字一致, 能抓出**跨片段**的错 (重复 tag/端口、合并后字段打架) ——
#      逐片段隔离校验永远看不到这类错, 会把真坏配置报成 valid, 那是假成功。
#   ② 整目录失败时, 再用仓库既有 `conf/lib/deploy.py:525 kernel_check()`
#      **逐片段**复跑, 把错误归属到具体文件; 输出仍是内核原文, 不翻译、不改写。
#   二进制定位复用 deploy.py 的 `_xray_bin()` (XRAY_BIN → $XRAY_BASE/xrayls →
#   $XRAY_BASE/bin/xray → /usr/local/bin/xray …), 与建节点时的校验同一套口径,
#   适配层不自己再排一遍候选表。
cmd_server_config_validate() {
  # 只读子命令, 没有选项; 多给的参数一律报错 (静默忽略 = 调用方以为改了行为)
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --json) JSON=1; shift ;;
      *) JSON=1; _json_fail INVALID_ARGUMENT "server config validate 不接受参数: $1" "null" 2 ;;
    esac
  done
  local conf="$ROOT/conf"
  # 未安装: 没有 conf/ 目录 = 没有服务端组件, 不是"配置坏了"
  [[ -d "$conf" ]] || { JSON=1; _json_fail UNSUPPORTED "服务端未安装（缺少 conf/ 目录）" "null" 3; }
  # deploy.py 在安装目录的 conf/lib 里；沙箱 (XRAY_ROOT=/tmp/...) 里没有时退回
  # kctl.sh 自己所在仓库的 conf/lib —— 两边都是**同一份** deploy.py, 不复制。
  local lib="$conf/lib"
  [[ -d "$lib" ]] || lib="$_script_dir/conf/lib"
  local st="" msg="" data=""
  IFS=$'\t' read -r st msg data < <(python3 - "$conf" "$lib" <<'PY'
import glob, json, os, subprocess, sys
confdir, libdir = sys.argv[1], sys.argv[2]
sys.path.insert(0, libdir)

def out(status, message, data):
    # 单行 TSV: status \t message \t data(compact JSON)。data 里的 \t 已被
    # json.dumps 转义成 \\t, 所以 read -r 三个变量不会被内核原文切断。
    print("\t".join([status, message, json.dumps(data, ensure_ascii=False)]))
    raise SystemExit(0)

try:
    import deploy                      # 仓库既有: conf/lib/deploy.py
except Exception as e:                 # noqa: BLE001
    out("internal", "无法加载 conf/lib/deploy.py: %s" % e, None)

confdir = os.path.abspath(confdir)
files = sorted(glob.glob(os.path.join(confdir, "*.json")))

def tail(s, n=600):
    s = (s or "").strip()
    return s if len(s) <= n else "…" + s[-n:]

data = {"kernel": "xray", "config": confdir, "valid": False,
        "cmd": "xray run -test -confdir %s" % confdir,
        "output_tail": "", "files": [os.path.basename(p) for p in files]}

if not files:
    # 空 confdir 不是"配置合法": 内核在空目录上会以 EOF 失败, 但那是"没装/没生成",
    # 报 INVALID_CONFIG 会让调用方以为自己的配置写错了。
    data["installed"] = False
    out("unsupported", "conf 目录里没有任何 *.json 配置文件（未安装 / 尚未生成节点）", data)

exe = deploy._xray_bin()
if not exe:
    data["output_tail"] = ("找不到 xray 内核二进制（XRAY_BIN / $XRAY_BASE/xrayls / "
                           "$XRAY_BASE/bin/xray / PATH 里的 xray）：无法校验")
    out("unsupported", "本机没有 xray 内核二进制，无法执行 xray run -test", data)

try:
    # stderr 并进 stdout: 内核自己的行序被保留, 末尾就是真正的结论
    # ("Configuration OK." 或 "Failed to start: …" 那一段)。
    p = subprocess.run([exe, "run", "-test", "-confdir", confdir],
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                       text=True, timeout=90)
except Exception as e:                 # noqa: BLE001
    data["output_tail"] = "内核校验没跑起来: %s" % e
    out("unsupported", "xray run -test 没跑起来: %s" % e, data)

raw = (p.stdout or "").strip()
data["kernel_bin"] = exe
data["output_tail"] = tail(raw)

if p.returncode == 0 and "Configuration OK." in raw:
    data["valid"] = True
    out("ok", "valid", data)

# ---- 整目录被拒: 逐层归属到文件 (复用 kernel_check, 不另写校验) ----
# 先单独验 00-base.json: 它坏了会让每个片段都跟着失败, 先验才不会把锅甩给片段。
details, bad_file = [], ""
base_ok, base_out = deploy.kernel_check({"inbounds": []}, confdir)
if base_ok is False:
    bad_file = "00-base.json"
    details.append({"file": "00-base.json", "ok": False,
                    "output_tail": tail(base_out, 500)})
else:
    for path in files:
        name = os.path.basename(path)
        if name.startswith("00-"):
            continue
        try:
            doc = json.load(open(path, encoding="utf-8"))
        except Exception as e:         # noqa: BLE001
            if not bad_file:
                bad_file = name
            details.append({"file": name, "ok": False,
                            "output_tail": "JSON 解析失败: %s" % e})
            continue
        ok, fout = deploy.kernel_check(doc, confdir)
        details.append({"file": name, "ok": ok, "output_tail": tail(fout, 500)})
        if ok is False and not bad_file:
            bad_file = name

data["fragments"] = details
data["file"] = bad_file or None
if bad_file:
    msg = "配置无效: %s（内核拒绝）" % bad_file
    # output_tail 保留**整目录**的原文(引用的是真实 conf 路径, 好读);
    # 归属文件的内核原文在 fragments[] 里, 两条都在, 不互相覆盖。
    if not data["output_tail"]:
        for d in details:
            if d["file"] == bad_file and d["output_tail"]:
                data["output_tail"] = d["output_tail"]
                break
else:
    msg = "配置无效: 合并后内核拒绝（各片段单独均通过，疑似跨片段冲突）"
out("invalid", msg, data)
PY
)
  case "$st" in
    ok)   emit "$data" "valid" ;;
    invalid) JSON=1; _json_fail INVALID_CONFIG "$msg" "$data" 1 ;;
    unsupported) JSON=1; _json_fail UNSUPPORTED "$msg" "$data" 3 ;;
    *) JSON=1; _json_fail INTERNAL "${msg:-校验没跑起来}" "${data:-null}" 1 ;;
  esac
}

# --------------------------------------------------------- server node export
# `kctl.sh server node export [--name <tag>] --json`
#
# 只导"看得见的骨架": name(文件名去 .json) / protocol / port / config 绝对路径。
# **绝不输出凭据**: 这里不是"过滤敏感字段", 而是**白名单重建** —— 只从片段里挑
# inbounds[0].protocol 与 inbounds[0].port 两个值, settings/clients/streamSettings
# (uuid、密码、私钥、reality privateKey、证书私钥) 从头到尾没被读到, 结构上就不
# 可能泄进输出 (测试对全输出 grep uuid/privateKey/PEM 断言, 见交接报告)。
cmd_server_node_export() {
  local name=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name|--tag) _need_val "$1" "$#" "${2:-}"; name="$2"; shift 2 ;;
      --json) JSON=1; shift ;;
      *) JSON=1; _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2 ;;
    esac
  done
  local conf="$ROOT/conf"
  [[ -d "$conf" ]] || { JSON=1; _json_fail UNSUPPORTED "服务端未安装（缺少 conf/ 目录）" "null" 3; }
  local st="" msg="" data=""
  IFS=$'\t' read -r st msg data < <(python3 - "$conf" "$name" <<'PY'
import glob, json, os, sys
confdir, want = sys.argv[1], sys.argv[2]
confdir = os.path.abspath(confdir)

def out(status, message, data):
    print("\t".join([status, message, json.dumps(data, ensure_ascii=False)]))
    raise SystemExit(0)

# 节点 = conf/*.json, 排除 00-base.json (公共段: 日志/出站, 不是节点)
files = [p for p in sorted(glob.glob(os.path.join(confdir, "*.json")))
         if not os.path.basename(p).startswith("00-")]

if want:
    sel = [p for p in files if os.path.basename(p)[:-5] == want]
    if not sel:
        out("not_found", "找不到节点 %s（%s 下没有 %s.json）" % (want, confdir, want),
            {"name": want, "searched": confdir})
    files = sel

nodes, unreadable = [], []
for path in files:
    name = os.path.basename(path)[:-5]
    try:
        doc = json.load(open(path, encoding="utf-8"))
    except Exception as e:             # noqa: BLE001
        unreadable.append({"name": name, "reason": "JSON 解析失败: %s" % str(e)[:160]})
        continue
    ibs = doc.get("inbounds") if isinstance(doc, dict) else None
    ib = ibs[0] if isinstance(ibs, list) and ibs and isinstance(ibs[0], dict) else {}
    # ★ 白名单重建: 只写这四个字段。不复制 doc/ib, 凭据不可能被顺手带出去。
    nodes.append({"name": name,
                  "protocol": ib.get("protocol") or "",
                  "port": ib.get("port"),
                  "config": os.path.abspath(path)})

if want and not nodes:
    # 点名的片段读不出来 → 不能报 NOT_FOUND (文件明明在), 那是骗调用方
    out("internal", "节点 %s 的片段读不出来: %s" % (want, unreadable[0]["reason"] if unreadable else "未知"),
        {"name": want, "unreadable": unreadable})

payload = {"kernel": "xray", "secrets_included": False,
           "nodes": nodes, "unreadable": unreadable}
if want:
    payload["exported"] = 1
out("ok", "exported", payload)
PY
)
  case "$st" in
    ok)        emit "$data" "exported" ;;
    not_found) JSON=1; _json_fail NOT_FOUND "$msg" "$data" 4 ;;
    *)         JSON=1; _json_fail INTERNAL "${msg:-导出失败}" "${data:-null}" 1 ;;
  esac
}

cmd_server_node_remove() {
  local id=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      # --name 是 --id 的别名：团队真机验收脚本 verify.sh 用的是 --name，
      # 两个内核叫法不同，这里两个都收（节点 tag 就是 --id）。
      --id|--name|--tag) id="${2:-}"; shift 2 ;;
      *) JSON=1; _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2 ;;
    esac
  done
  [[ -n "$id" ]] || { JSON=1; _json_fail INVALID_ARGUMENT "必须给 --id" "null" 2; }
  local sh="$ROOT/conf/node.sh"
  [[ -f "$sh" ]] || { JSON=1; _json_fail UNSUPPORTED "缺少 conf/node.sh" "null" 3; }
  local out rc
  out="$(bash "$sh" delete "$id" 2>&1 </dev/null)"; rc=$?
  local tail; tail="$(printf '%s' "$out" | tail -3 | tr '\n' ' ' | cut -c1-300)"
  [[ $rc -ne 0 ]] && _json_fail INTERNAL "删除节点失败: $tail" "null" 1
  emit "$(python3 -c 'import json,sys;print(json.dumps({"id":sys.argv[1],"deleted":True,"log_tail":sys.argv[2]},ensure_ascii=False))' "$id" "$tail")" "ok"
}

# 这次是不是"受管安装"（真在系统里跑 xrayls.service、且它读的就是这个 $ROOT/conf）。
#
# 为什么不能拿 "$ROOT/conf" 直接比：`XRAY_BASE=/tmp/xr-verify` 时 $ROOT 会跟着变成
# /tmp/xr-verify，于是"写入目录 == $ROOT/conf"恒成立 —— 沙箱被误判成真安装，
# 结果去 restart 生产单元（RN 实测把 ActiveEnterTimestamp 刷了），再因为生产的
# conf 里没有这个新节点而报"端口未监听"，一次成功被判成失败。
#
# 判据（任一成立才算受管，否则一律按沙箱处理、不碰任何服务）：
#   1. 没有显式覆盖根（XRAY_BASE 未设置）；
#   2. $ROOT 落在已知的标准安装位置；
#   3. 单元 ExecStart 的 -confdir 与 $ROOT/conf 是同一目录（自定义安装位置）。
_kctl_is_managed_install() {
  [[ -n "${XRAY_BASE:-}" || -n "${KCTL_SANDBOX:-}" ]] && return 1
  local r; r="$(python3 -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "$ROOT" 2>/dev/null || printf '%s' "$ROOT")"
  case "$r" in
    /root/catmi/xray|/opt/xray|/usr/local/xray|/opt/xray-core) return 0 ;;
  esac
  local uconf=""
  uconf="$(systemctl show -p ExecStart --value xrayls.service 2>/dev/null \
           | grep -o -- '-confdir[= ][^ ;"]*' | head -1 | sed 's/^-confdir[= ]//')"
  [[ -n "$uconf" ]] || return 1
  [[ "$(python3 -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "$uconf" 2>/dev/null || printf '%s' "$uconf")" == "$r/conf" ]]
}

# 本次是不是写进了 xrayls.service 真正读的目录（保留：给"自定义安装位置"的二次确认）。
_kctl_written_into_service_conf() { # <data-json>
  python3 - "$1" "$ROOT" <<'PY'
import json, os, sys
raw, root = sys.argv[1], sys.argv[2]
try:
    cfg = (json.loads(raw) or {}).get("config") or ""
except Exception:
    sys.exit(1)
if not cfg:
    sys.exit(1)
def real(p):
    try:
        return os.path.realpath(p)
    except OSError:
        return p
sys.exit(0 if real(os.path.dirname(cfg)) == real(os.path.join(root, "conf")) else 1)
PY
}

# 服务单元是否存在。看文件而不是 `systemctl list-unit-files` ——
# 后者在本机要 7.5 秒 (dbus 探测), 而 create 是会被 PCC 连续调用的命令。
_kctl_has_unit() { # <unit 名, 如 xrayls.service>
  local u="${1:-xrayls.service}" d
  [[ -n "${KCTL_UNIT_DIR:-}" && -f "$KCTL_UNIT_DIR/$u" ]] && return 0
  for d in /etc/systemd/system /run/systemd/system /lib/systemd/system            /usr/lib/systemd/system /usr/local/lib/systemd/system; do
    [[ -f "$d/$u" ]] && return 0
  done
  return 1
}

# 端口是否在监听 —— **三态**而非布尔: 0=在听 / 1=确认不在听 / 2=本机测不了。
#
# 为什么要三态: 本机 (容器) `ss` 打不开 netlink、`/proc/net/tcp` 又是空的,
# 任何"要么在听要么失败"的判据都会把成功判成失败 —— 那正是父代理在 RN 沙箱
# 上遇到的假失败。测不了就说测不了, 不能凭空判死。
#
# 判据顺序: /proc/net/{tcp,udp}(|6) 里有没有该端口的 LISTEN
#           → TCP 就再真连一次 127.0.0.1:port（节点只绑 0.0.0.0 或 127.0.0.1,
#             两种都能连到）
#           → 都不成立 = 测不了 (UDP 没有连接探测)。
_kctl_port_probe() { # <port> <tcp|udp>
  python3 - "$1" "${2:-tcp}" <<'PY'
import errno, socket, sys
port = int(sys.argv[1]); udp = sys.argv[2] == "udp"
hexp = ":%04X" % port
def from_proc():
    seen = False
    paths = ("/proc/net/udp", "/proc/net/udp6") if udp else ("/proc/net/tcp", "/proc/net/tcp6")
    for path in paths:
        try:
            with open(path) as fh:
                lines = fh.readlines()
        except OSError:
            continue
        if len(lines) > 1:
            seen = True
        for line in lines[1:]:
            f = line.split()
            if len(f) > 3 and f[1].endswith(hexp):
                if udp or f[3] == "0A":          # tcp 的 0A 才是 LISTEN
                    return 0
    return None if not seen else 1
r = from_proc()
if r is not None:
    sys.exit(r)
if udp:
    sys.exit(2)                                  # UDP 无法用 connect 探测
s = socket.socket()
s.settimeout(2.0)
try:
    s.connect(("127.0.0.1", port))
    sys.exit(0)
except OSError as e:
    sys.exit(1 if e.errno == errno.ECONNREFUSED else 2)
finally:
    s.close()
PY
}

# --------------------------------------------------------------- server node create
# 非交互建节点。**不重写任何生成逻辑**: 只把 argv 翻译成
# `conf/mknode.sh --json --yes ...` 并把它那一行 JSON 传成契约的形状。
#
# 为什么不让 kctl 自己拼配置: 生成的片段是共享 confdir 的一部分, 一个坏片段
# 会让整机 inbound 全部起不来。生成 → 落盘 → `xray run -test` 这条链只在
# mknode.sh + deploy.py 里有一份, 复制到适配层必然漂移。
cmd_server_node_create() {
  local proto="" port="" domain="" cert="" key="" tag="" preset="" tier=""
  local dest="" xhttp_mode="" ech="" no_reload=0
  local timeout="${KCTL_CREATE_TIMEOUT:-180}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --proto|--protocol) _need_val "$1" "$#" "${2:-}"; proto="$2";  shift 2 ;;
      --port)             _need_val "$1" "$#" "${2:-}"; port="$2";   shift 2 ;;
      --domain)           _need_val "$1" "$#" "${2:-}"; domain="$2"; shift 2 ;;
      --cert)             _need_val "$1" "$#" "${2:-}"; cert="$2";   shift 2 ;;
      --key)              _need_val "$1" "$#" "${2:-}"; key="$2";    shift 2 ;;
      --tag)              _need_val "$1" "$#" "${2:-}"; tag="$2";    shift 2 ;;
      --preset)           _need_val "$1" "$#" "${2:-}"; preset="$2"; shift 2 ;;
      --tier)             _need_val "$1" "$#" "${2:-}"; tier="$2";   shift 2 ;;
      --dest|--sni)       _need_val "$1" "$#" "${2:-}"; dest="$2";   shift 2 ;;
      --xhttp-mode)       _need_val "$1" "$#" "${2:-}"; xhttp_mode="$2"; shift 2 ;;
      --no-reload)        no_reload=1; shift ;;
      --ech)              _need_val "$1" "$#" "${2:-}"; ech="$2";    shift 2 ;;
      --timeout)          _need_val "$1" "$#" "${2:-}"; timeout="$2"; shift 2 ;;
      --json)             JSON=1; shift ;;
      *) JSON=1; _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2 ;;
    esac
  done

  [[ -n "$proto" ]] || { JSON=1; _json_fail INVALID_ARGUMENT "缺少 --proto" "null" 2; }
  [[ -n "$port" ]]  || { JSON=1; _json_fail INVALID_ARGUMENT "缺少 --port" "null" 2; }
  [[ "$port" =~ ^[0-9]+$ ]] || { JSON=1; _json_fail INVALID_ARGUMENT "端口必须是数字: $port" "null" 2; }
  (( port >= 1 && port <= 65535 )) || \
    { JSON=1; _json_fail INVALID_ARGUMENT "端口必须在 1-65535: $port" "null" 2; }
  [[ "$timeout" =~ ^[0-9]+$ ]] && (( timeout >= 1 )) || \
    { JSON=1; _json_fail INVALID_ARGUMENT "--timeout 必须是正整数: $timeout" "null" 2; }
  case "${tier:-cdn}" in
    cdn|nginx) ;;
    *) JSON=1; _json_fail INVALID_ARGUMENT "--tier 只能是 cdn 或 nginx: $tier" "null" 2 ;;
  esac
  [[ -z "$preset" ]] || [[ "$preset" =~ ^[0-9]+$ ]] || \
    { JSON=1; _json_fail INVALID_ARGUMENT "--preset 必须是数字: $preset" "null" 2; }
  if [[ -n "$domain" && ! "$domain" =~ ^[A-Za-z0-9.-]+$ ]]; then
    JSON=1; _json_fail INVALID_ARGUMENT "域名不合法: $domain (只要主机名)" "null" 2
  fi
  if [[ -n "$dest" && ! "$dest" =~ ^[A-Za-z0-9.-]+$ ]]; then
    JSON=1; _json_fail INVALID_ARGUMENT "--dest 不合法: $dest (只要主机名)" "null" 2
  fi
  case "${xhttp_mode:-}" in
    ""|stream-up|packet-up|stream-one|auto) ;;
    *) JSON=1; _json_fail INVALID_ARGUMENT "--xhttp-mode 只能是 stream-up/packet-up/stream-one/auto" "null" 2 ;;
  esac
  case "${ech:-}" in
    ""|on|off|1|0|yes|no) ;;
    *) JSON=1; _json_fail INVALID_ARGUMENT "--ech 只能是 on 或 off" "null" 2 ;;
  esac
  [[ -z "$tag" ]] || [[ "$tag" =~ ^[A-Za-z0-9._-]+$ ]] || \
    { JSON=1; _json_fail INVALID_ARGUMENT "tag 不合法: $tag (字母数字 . _ -)" "null" 2; }
  # --cert/--key 必须成对: 只给一个就悄悄自签, 调用方会以为用了真证书
  if [[ -n "$cert" && -z "$key" ]] || [[ -n "$key" && -z "$cert" ]]; then
    JSON=1; _json_fail INVALID_ARGUMENT "--cert 与 --key 必须成对给出" "null" 2
  fi
  if [[ -n "$cert" && ! -f "$cert" ]]; then
    JSON=1; _json_fail INVALID_ARGUMENT "证书不存在: $cert" "null" 2
  fi
  if [[ -n "$key" && ! -f "$key" ]]; then
    JSON=1; _json_fail INVALID_ARGUMENT "私钥不存在: $key" "null" 2
  fi

  local mk="$ROOT/conf/mknode.sh"
  [[ -f "$mk" ]] || { JSON=1; _json_fail UNSUPPORTED "缺少 conf/mknode.sh（服务端组件未安装？）" "null" 3; }
  # 协议白名单**从预置表现取**: 复制一份到适配层, 上游加协议时这里一定忘改。
  local protos=""
  if [[ -r "$ROOT/conf/lib/preset.sh" ]]; then
    protos="$(bash -c 'source "$1" 2>/dev/null; x_preset_protocols' _ \
              "$ROOT/conf/lib/preset.sh" 2>/dev/null | paste -sd' ' -)"
  fi
  if [[ -n "$protos" ]]; then
    if ! printf '%s\n' $protos | grep -qxF -- "$proto"; then
      JSON=1; _json_fail UNSUPPORTED "不支持的协议: $proto（可用: $protos）" "null" 3
    fi
  fi

  local -a argv=(--json --yes --proto "$proto" --port "$port")
  [[ -n "$domain" ]] && argv+=(--domain "$domain")
  [[ -n "$dest"   ]] && argv+=(--dest "$dest")
  [[ -n "$xhttp_mode" ]] && argv+=(--xhttp-mode "$xhttp_mode")
  [[ -n "$ech"    ]] && argv+=(--ech "$ech")
  [[ -n "$cert"   ]] && argv+=(--cert "$cert" --key "$key")
  [[ -n "$tag"    ]] && argv+=(--tag "$tag")
  [[ -n "$preset" ]] && argv+=(--preset "$preset")
  [[ -n "$tier"   ]] && argv+=(--tier "$tier")

  local logf; logf="$(mktemp -t kctl-xray-create.XXXXXX 2>/dev/null)" || logf="/tmp/kctl-xray-create.$$"
  local out rc
  # stdin 一律 </dev/null: 交互 read 在管道下会 EOF, 让"其实还在等输入"变成
  # 一个立刻返回的空间 (mknode 侧已经全部走守卫, 这里是第二道保险)。
  out="$(cd "$ROOT" && timeout "$timeout" bash "$mk" "${argv[@]}" 2>"$logf" </dev/null)"; rc=$?

  local tail3=""
  tail3="$(grep -v '^[[:space:]]*$' "$logf" 2>/dev/null | tail -3 | tr '\n' ' ' | cut -c1-400)"
  rm -f "$logf"

  if [[ $rc -ne 0 ]]; then
    # 优先用 mknode 自己给的那行 JSON 里的 code/理由 —— 这样"端口冲突(4)"和
    # "参数写错(2)"不会在适配层被抹平成 INTERNAL, PCC 才有得区分。
    local parsed
    parsed="$(printf '%s' "$out" | python3 -c '
import json, sys
raw = sys.stdin.read().strip()
try:
    d = json.loads(raw)
except Exception:
    sys.exit(1)
if not isinstance(d, dict) or d.get("ok"):
    sys.exit(1)
print("%s\t%s" % (d.get("code") or "", (d.get("message") or "").replace("\n", " ")))
' 2>/dev/null)" || parsed=""
    local code="" msg="" exitc=1
    if [[ -n "$parsed" ]]; then
      code="${parsed%%$'\t'*}"
      msg="${parsed#*$'\t'}"; msg="${msg# }"
    fi
    case "$code" in
      INVALID_ARGUMENT) exitc=2 ;;
      UNSUPPORTED)      exitc=3 ;;
      CONFLICT)         exitc=4 ;;
      TIMEOUT)          exitc=6 ;;
      INTERNAL|"")      exitc=1 ;;
      *)                exitc=1 ;;
    esac
    if [[ -z "$code" ]]; then
      # mknode 没给出可解析的 JSON: 按退出码/超时兜底
      if [[ $rc -eq 124 ]]; then code=TIMEOUT; exitc=6; msg="建节点超时（${timeout}s）: $tail3"
      elif [[ $rc -eq 2 ]]; then code=INVALID_ARGUMENT; exitc=2; msg="参数不合法: $tail3"
      elif [[ $rc -eq 3 ]]; then code=UNSUPPORTED; exitc=3; msg="不支持: $tail3"
      elif [[ $rc -eq 4 ]]; then code=CONFLICT; exitc=4; msg="冲突: $tail3"
      else code=INTERNAL; exitc=1; msg="创建失败（mknode 退出码 $rc）: ${tail3:-无输出}"; fi
    fi
    [[ -n "$msg" ]] || msg="创建失败（mknode 退出码 $rc）: ${tail3:-无输出}"
    JSON=1; _json_fail "$code" "$msg" "null" "$exitc"
  fi

  # 成功也必须复核产物: "退出码 0 但文件不在"是本项目踩过的坑。
  local data
  data="$(printf '%s' "$out" | python3 -c '
import json, os, sys
raw = sys.stdin.read().strip()
try:
    d = json.loads(raw)
except Exception as e:
    print("ERR\tmknode 的 stdout 不是单行 JSON: %s" % e); sys.exit(0)
if not isinstance(d, dict) or not d.get("ok"):
    print("ERR\tmknode 报了 ok=false: %s" % (d.get("message") if isinstance(d, dict) else raw[:200]))
    sys.exit(0)
dd = d.get("data") or {}
cfg = dd.get("config") or ""
node = dd.get("node") or ""
port = dd.get("port")
if not cfg or not os.path.isfile(cfg):
    print("ERR\tconfig 不存在: %s" % cfg); sys.exit(0)
if not node:
    print("ERR\tmknode 没给出节点 tag"); sys.exit(0)
if port is None:
    print("ERR\tmknode 没给出端口"); sys.exit(0)
print("OK\t" + json.dumps({"kernel": "xray", "node": node,
                           "protocol": dd.get("protocol") or "",
                           "port": int(port),
                           "config": os.path.abspath(cfg)}, ensure_ascii=False))
' 2>/dev/null)" || data=""
  case "$data" in
    OK$'\t'*)
      local _port _proto _kind="tcp"
      _port="$(printf '%s' "${data#OK$'\t'}" | python3 -c 'import json,sys;print(json.load(sys.stdin)["port"])')"
      _proto="$(printf '%s' "${data#OK$'\t'}" | python3 -c 'import json,sys;print(json.load(sys.stdin)["protocol"])')"
      case "$_proto" in hysteria2|tuic) _kind="udp" ;; esac
      # ---- 让内核真的加载它 ----
      #
      # ★ 为什么 create 必须带这一步: 片段落盘 ≠ 节点在跑。项目自己的收尾
      #   (菜单 8 → 2) 是 `conf/verify.sh` 的 restart_xrayls: 重启 + 逐个核对
      #   端口绑上。这里复用**同一个入口**, 不在适配层另写一套 systemctl 逻辑。
      #   团队验收脚本 verify.sh 也是靠"端口在监听"判成功, 所以这一步不能省。
      #   批量建多个节点时用 --no-reload, 最后统一 service restart 一次。
      #
      # ★★ 只在"**真安装**"上动服务: 单元存在 **且 处于 active** **且** 本次写进去的
      #    就是该服务真正读的目录 ($ROOT/conf)。三者缺一 → 一律不 restart、不做
      #    端口监听断言, 以 `xray run -test` 的结果为准, 并在 data 里如实写
      #    "service":"not-managed"。
      #    为什么(父代理在 RN 沙箱上实测到的假失败): 沙箱 `XRAY_BASE=/tmp/...` 时
      #    写的是 /tmp/.../conf, 而当时我们照样重启了生产的 xrayls 单元, 重启后
      #    服务读的是 /root/catmi/xray/conf —— 那里根本没有这个新节点, 于是
      #    "端口没在听"把一次成功创建判成 INTERNAL。那是**假失败**, 与"不做假成功"
      #    是同一个问题的反面。
      local _service="not-managed"
      if (( no_reload )); then
        echo "[提示] --no-reload: 节点已写入但未加载, 生效需 kctl.sh service restart" >&2
      elif ! _kctl_has_unit "xrayls.service"; then
        # 没有 systemd 单元 (容器/CI/纯沙箱) → 不去重建内核进程。项目自己的
        # verify.sh 在"无单元"时用 nohup 兜底拉起 —— 那是给面板/交互用的;
        # 适配层静默 spawn 内核会把"我建了个节点"变成"我改了整机运行态"。
        echo "[警告] 本机没有 xrayls.service: 不重启任何服务, 以 xray run -test 的结果为准" >&2
      elif [[ "$(systemctl is-active xrayls 2>/dev/null | tr -d '[:space:]')" != "active" ]]; then
        # 单元在但没跑 (维护中/被手动停掉) → 不替操作员把它拉起来。
        echo "[警告] xrayls.service 未处于 active: 不重启任何服务, 以 xray run -test 的结果为准" >&2
      elif ! _kctl_is_managed_install; then
        # ★ 沙箱判据: 显式指定了根（XRAY_BASE=/tmp/...）或 $ROOT 不是标准安装位置。
        #   这时重启服务既不会加载这个节点, 又会中断生产节点 —— 纯副作用。
        echo "[警告] 本次不是受管安装（$ROOT）, 判定为沙箱:" >&2
        echo "        不重启任何服务, 以 xray run -test 的结果为准" >&2
      else
        local vsh="$ROOT/conf/verify.sh" rout rrc
        if [[ ! -f "$vsh" ]]; then
          # 老安装（或精简安装）里没有 conf/verify.sh —— 但它仍然是**受管安装**：
          # 只写片段不重启，等于"建了但没生效"，用户看到的是"节点在哪"。
          # 所以直接走最朴素的重启，再做端口复核；失败如实报错，不假装成功。
          echo "[提示] 没有 conf/verify.sh：直接 systemctl restart xrayls" >&2
          if systemctl restart xrayls 2>/dev/null && \
             [[ "$(systemctl is-active xrayls 2>/dev/null | tr -d '[:space:]')" == "active" ]]; then
            local _w=2 _i
            for _i in $(seq 1 20); do
              _kctl_port_probe "$_port" "$_kind"; _w=$?
              (( _w == 0 )) && break
              (( _w == 1 )) && { sleep 0.5; continue; }
              break
            done
            if (( _w == 1 )); then
              _json_fail INTERNAL "节点已写入、xrayls 已重启，但端口 $_port/$_kind 未监听（内核拒绝了该片段？）" "null" 1
            fi
            _service="restarted"
          else
            _json_fail INTERNAL "节点已写入，但 xrayls 重启失败（片段未生效）" "null" 1
          fi
        else
          # ★ 落文件而不是 $(...) 捕获: verify.sh 在"无单元"时会 nohup 拉起内核,
          #   后台子进程会继承命令替换的管道 → 父进程一直等管道关闭 (实测挂死)。
          local rlog; rlog="$(mktemp -t kctl-reload.XXXXXX 2>/dev/null)" || rlog=""
          if [[ -n "$rlog" ]]; then
            ( cd "$ROOT" && timeout 90 bash "$vsh" restart >"$rlog" 2>&1 </dev/null ); rrc=$?
            rout="$(tail -20 "$rlog" 2>/dev/null)"; rm -f "$rlog"
          else
            ( cd "$ROOT" && timeout 90 bash "$vsh" restart >/dev/null 2>&1 </dev/null ); rrc=$?
            rout=""
          fi
          if [[ $rrc -ne 0 ]]; then
            JSON=1
            _json_fail INTERNAL "节点已写入但重载失败: $(printf '%s' "$rout" | tail -2 | tr '\n' ' ')" "null" 1
          fi
          # 真安装: 重载后核对"这个端口真的在听" —— restart_xrayls 只对整体告警,
          # 不针对本次要的端口。验收脚本 verify.sh 也正是这么判的。
          local _w=2 _i
          for _i in $(seq 1 20); do
            _kctl_port_probe "$_port" "$_kind"; _w=$?
            (( _w == 0 )) && break
            (( _w == 1 )) && { sleep 0.5; continue; }
            break                       # 2 = 本机测不了, 再等也没用
          done
          if (( _w == 1 )); then
            JSON=1
            _json_fail INTERNAL "节点已写入且服务重启成功, 但端口 $_port/$_kind 未监听（内核可能拒绝了这个片段）" "null" 1
          fi
          if (( _w == 2 )); then
            echo "[警告] 本机测不了端口 $_port/$_kind 的监听状态 (无 netlink / 无 /proc/net), 以 xray run -test + 服务重启结果为准" >&2
          fi
          _service="restarted"
        fi
      fi
      emit "$(printf '%s' "${data#OK$'\t'}" | python3 -c '
import json, sys
d = json.load(sys.stdin); d["service"] = sys.argv[1]
print(json.dumps(d, ensure_ascii=False))' "$_service")" "created" ;;
    *)
      local why="$data"
      [[ "$why" == ERR$'\t'* ]] && why="${why#ERR$'\t'}"
      JSON=1
      _json_fail INTERNAL "创建结果复核失败: ${why:-无输出}${tail3:+ | $tail3}" "null" 1 ;;
  esac
}

cmd_service() {
  local op="${1:-status}" role unit
  role="$(detect_role)"
  case "$role" in
    client) unit="xray-client.service" ;;
    server) unit="xrayls.service" ;;
    *) JSON=1; _json_fail UNSUPPORTED "无法判定角色" "null" 3 ;;
  esac
  if [[ "$op" == "status" ]]; then
    emit "$(python3 -c 'import json,subprocess,sys
u=sys.argv[1]
def q(a):
    try: return subprocess.run(a,capture_output=True,text=True,timeout=8).stdout.strip()
    except Exception: return "unknown"
print(json.dumps({"unit":u,"active":q(["systemctl","is-active",u]),"enabled":q(["systemctl","is-enabled",u])}))' "$unit")" "ok"
    return 0
  fi
  case "$op" in start|stop|restart) ;; *) JSON=1; _json_fail INVALID_ARGUMENT "未知操作: $op" "null" 2 ;; esac
  systemctl "$op" "$unit" >/dev/null 2>&1 || _json_fail INTERNAL "systemctl $op $unit 失败" "null" 1
  emit "$(python3 -c 'import json,sys;print(json.dumps({"unit":sys.argv[1],"action":sys.argv[2],"done":True}))' "$unit" "$op")" "ok"
}

CMD="${1:-}"; shift || true
case "$CMD" in
  version)      cmd_version ;;
  capabilities) cmd_capabilities ;;
  status)
    role=""
    if [[ ${1:-} == "--role" ]]; then role="${2:-}"; shift 2 || true; fi
    cmd_status "${role:-}" ;;
  client)
    sub="${1:-}"; shift || true
    case "$sub" in
      list)   cmd_client_list ;;
      import) cmd_client_import "$@" ;;
      remove) cmd_client_remove "$@" ;;
      check)  cmd_client_action check ;;
      apply)  cmd_client_action apply ;;
      *) JSON=1; _json_fail UNSUPPORTED "client ${sub:-?} 未实现" "null" 3 ;;
    esac ;;
  server)
    sub="${1:-}"; shift || true
    case "$sub" in
      nodes) cmd_server_nodes ;;
      config)
        act="${1:-}"; shift || true
        case "$act" in
          validate) cmd_server_config_validate "$@" ;;
          *) JSON=1; _json_fail UNSUPPORTED "server config ${act:-?} 未实现" "null" 3 ;;
        esac ;;
      node)
        act="${1:-}"; shift || true
        case "$act" in
          remove) cmd_server_node_remove "$@" ;;
          create) cmd_server_node_create "$@" ;;
          export) cmd_server_node_export "$@" ;;
          *) JSON=1; _json_fail UNSUPPORTED "server node ${act:-?} 未实现" "null" 3 ;;
        esac ;;
      *) JSON=1; _json_fail UNSUPPORTED "server ${sub:-?} 未实现" "null" 3 ;;
    esac ;;
  service) cmd_service "${1:-status}" ;;
  *) JSON=1; _json_fail UNSUPPORTED "未知命令: ${CMD:-?}" "null" 3 ;;
esac
