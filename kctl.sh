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
  emit "$(python3 - "$role" "$has_client" "$has_server" "$SCHEMA" "$CLIENT_PREFIX" <<'PY'
import json, sys
role, hc, hs, schema, cprefix = sys.argv[1:6]
b = lambda s: s == "true"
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
    "server.node.create": {"supported": False,
      "reason": "conf/mknode.sh 为纯交互菜单，需上游增加 argv（设计报告 P6）"},
    "server.node.remove": {"supported": b(hs), "since": 1 if b(hs) else None},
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

cmd_server_node_remove() {
  local id=""
  while [[ $# -gt 0 ]]; do
    case "$1" in --id) id="${2:-}"; shift 2 ;; *) JSON=1; _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2 ;; esac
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
      node)
        act="${1:-}"; shift || true
        case "$act" in
          remove) cmd_server_node_remove "$@" ;;
          create) JSON=1; _json_fail UNSUPPORTED "server node create 需要上游把 conf/mknode.sh 参数化（见设计报告 P6）" "null" 3 ;;
          *) JSON=1; _json_fail UNSUPPORTED "server node ${act:-?} 未实现" "null" 3 ;;
        esac ;;
      *) JSON=1; _json_fail UNSUPPORTED "server ${sub:-?} 未实现" "null" 3 ;;
    esac ;;
  service) cmd_service "${1:-status}" ;;
  *) JSON=1; _json_fail UNSUPPORTED "未知命令: ${CMD:-?}" "null" 3 ;;
esac
