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

# 域名校验（server node set-endpoint 用）：只收**域名形态**。
# 拒绝 scheme / 路径 / 端口 / 空白 / 下划线 / IPv4 字面量 —— Argo 传的是隧道域名，
# 把 IP 也放进来会让"过 CDN"和"直连"两种意图混在一起，事后无从分辨。
# 正则只允许字母数字、连字符与点，且首尾标签必须是字母数字。
_kctl_domain_ok() { # <域名>
  local d="${1:-}" lbl
  [[ -n "$d" && ${#d} -le 253 ]] || return 1
  [[ "$d" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]] || return 1
  [[ "$d" =~ ^[0-9.]+$ ]] && return 1        # IPv4 字面量
  local IFS=.
  for lbl in $d; do
    [[ -n "$lbl" && ${#lbl} -le 63 ]] || return 1
  done
  return 0
}

# ---- 回落目标的本机判定 ------------------------------------------------
#
# ★ 2026-12-10 硬闸（用户明确要求）：fallback 的 dest **必须是本机**。
#   把 dest 指向远端真站，等于把"别人的域名/流量"经这台机器转发出去 ——
#   这台机器就成了别人的免费中转。所以只接受：
#     纯端口（= 127.0.0.1:<端口>）/ 127.0.0.0/8 / ::1 / 本机网卡地址 / localhost；
#   公网 IP 与任何域名一律 INVALID_ARGUMENT(2) + data.field=fallback_dest。
# ★ 注意与 Reality 的 dest 区分：Reality 的 dest 是**外部真实 TLS 站点**
#   （握手伪装目标，由内核域名池提供），与本函数的"只许本机"正好相反，
#   两套不要混用（见 docs/PCC-INTEGRATION.md §12）。
_kctl_local_addrs() {
  {
    printf '127.0.0.1\n::1\nlocalhost\n'
    if command -v ip >/dev/null 2>&1; then
      ip -o addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1
    fi
    hostname -I 2>/dev/null | tr ' ' '\n'
  } 2>/dev/null | sed -e 's/%.*$//' -e 's/[[:space:]]*$//' \
                  | tr 'A-Z' 'a-z' | grep -v '^$' | sort -u
}

_kctl_is_local_addr() { # <host>  -> 0 = 本机/回环
  local h
  h="$(printf '%s' "${1:-}" | tr 'A-Z' 'a-z')"
  [[ -n "$h" ]] || return 1
  # 127.0.0.0/8 整段都是回环（127.0.0.1 只是其中最常见的一个）
  if [[ "$h" =~ ^127\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
    return 0
  fi
  _kctl_local_addrs | grep -qxF -- "$h"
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
  # ★ 2026-12-10 修：这里以前把 5 个 client.* 全绑在一个 has_client 上，
  #   而它们的**真前提各不相同**（见下表）。一条标志代表一组命令 = 又一种
  #   "能力表撒谎"：装了 nodes/ 没有 xbd → client.remove 明明能用却报 false；
  #   有 xbd 没有 nodes/ → client.apply 明明能用却报 false。
  #   现在每个字段只按**它自己实现里那道 guard** 取值。
  #
  #   client.list / client.remove  → cmd_client_* 只要求 CLIENT_PREFIX（含 nodes/）
  #   client.import / client.apply → cmd_client_* 只要求 XBD_BIN
  #   client.check                 → 要求 XBD_BIN + $ROOT/Client/lib/genconfig.py 两个前提
  local client_prefix_ok="false" client_xbd_ok="false" client_check_ok="false"
  [[ -n "$CLIENT_PREFIX" && -d "$CLIENT_PREFIX/nodes" ]] && client_prefix_ok="true"
  [[ -n "$XBD_BIN" ]] && client_xbd_ok="true"
  # check 走 cmd_client_action check：先要求 xbd，再用 genconfig.py 生成校验。
  if [[ -n "$XBD_BIN" && -f "$ROOT/Client/lib/genconfig.py" ]]; then
    client_check_ok="true"
  fi

  # 服务端节点列表：真前提只有「conf/ 目录在」—— cmd_server_nodes 首选
  # conf/lib/nodes.py，缺失时退回只读解析 conf/*.json，**不依赖任何脚本文件**。
  # 这里以前错拿了 remove_ok（传参/解包错位）→ 补 conf/node.sh 之前 RN 报
  # server.nodes=false，而 `kctl server nodes` 明明是好的。
  local has_server="false"
  [[ -d "$ROOT/conf" ]] && has_server="true"

  # remove 的真实前提 = conf/node.sh **且**它能跑起来：
  # node.sh 入口就 `source lib/print.sh`（缺了直接 exit 1），删节点靠
  # lib/nodes.py 定位片段。只看 node.sh 存在会报"支持"，调用却 INTERNAL ——
  # 同样是撒谎。三个都齐才算真支持。
  local remove_ok="false"
  if [[ -f "$ROOT/conf/node.sh" && -r "$ROOT/conf/lib/print.sh" \
        && -r "$ROOT/conf/lib/nodes.py" ]]; then
    remove_ok="true"
  fi

  # create 的支持不能只靠 grep 两个旗标字符串（那只是"前端像新的"，不证明
  # 真能建）：mknode 的 mk_run 里 preset.sh / ports.sh 是 `|| return 1` 的硬依赖，
  # 少了就会先去 curl 取（离线必失败）。所以判据 = 前端标记 + 两个硬依赖在本地。
  local create_ok="false" create_protos="" mknode_argv_ok="false" preset_ok="false"
  [[ -r "$ROOT/conf/lib/preset.sh" ]] && preset_ok="true"
  if [[ -f "$ROOT/conf/mknode.sh" ]] && \
     grep -q -- '--proto' "$ROOT/conf/mknode.sh" 2>/dev/null && \
     grep -q -- '--json'  "$ROOT/conf/mknode.sh" 2>/dev/null; then
    mknode_argv_ok="true"
    # 协议清单从预置表现取 (单一真相来源, 适配层不留第二份)
    if [[ "$preset_ok" == "true" ]]; then
      create_protos="$(bash -c 'source "$1" 2>/dev/null; x_preset_protocols' _ \
                       "$ROOT/conf/lib/preset.sh" 2>/dev/null | paste -sd, -)"
    fi
    if [[ "$preset_ok" == "true" && -r "$ROOT/conf/lib/ports.sh" \
          && -n "$create_protos" ]]; then
      create_ok="true"
    fi
  fi
  # schema 的真实前提 = ① conf/mknode.sh（旗标真源）② conf/lib/preset.sh
  # （枚举/预置的唯一真源）③ 预置表**真的能解析出协议**（cmd_server_node_schema
  # 里 _kctl_preset_spec 读空就 UNSUPPORTED；只看文件在会报"支持"却导不出表）。
  # 缺一就报 supported:false —— 导不出一张和内核一致的字段表时，让 PCC 隐藏
  # "自定义建站"入口，而不是给它一张假表单。
  local schema_ok="false"
  if [[ "$mknode_argv_ok" == "true" && "$preset_ok" == "true" \
        && -n "$create_protos" ]]; then
    schema_ok="true"
  fi
  # ---- 两个只读子命令, supported 按**本机实况**报, 不预设 true (能力表不撒谎):
  #   validate 需要 ① conf/ 存在 ② 本机有 xray 二进制 (没有内核就没法 run -test)
  #            ③ 能加载到 conf/lib/deploy.py（cmd 里就是这么定位的；没有它
  #            连"逐片段归属"都跑不了，报了 supported 也只会在调用时 INTERNAL）;
  #   export   只需要 conf/ 存在 (纯读片段, 不需要内核)。
  local validate_ok="false" export_ok="false" xray_bin="" vreason="" c deploy_py=""
  if [[ -d "$ROOT/conf" ]]; then
    export_ok="true"
    for c in "$ROOT/conf/lib/deploy.py" "$_script_dir/conf/lib/deploy.py"; do
      [[ -f "$c" ]] && { deploy_py="$c"; break; }
    done
    # 候选表必须与 conf/lib/deploy.py:_xray_bin() **逐字一致**，否则能力表会
    # 报 supported 而 cmd 里 deploy 找不到同一个二进制（$ROOT/bin/xray 就不在
    # deploy 的候选里 —— 那是适配层自己臆想的路径）。
    local xbase="${XRAY_BASE:-/root/catmi/xray}"
    for c in "${XRAY_BIN:-}" "$xbase/xrayls" "$xbase/bin/xray" \
             /usr/local/bin/xray /usr/bin/xray; do
      [[ -n "$c" && -x "$c" ]] && { validate_ok="true"; xray_bin="$c"; break; }
    done
    if [[ "$validate_ok" != "true" ]]; then
      c="$(command -v xray 2>/dev/null || true)"
      [[ -n "$c" && -x "$c" ]] && { validate_ok="true"; xray_bin="$c"; }
    fi
    if [[ "$validate_ok" == "true" && -z "$deploy_py" ]]; then
      validate_ok="false"
      vreason="找不到 conf/lib/deploy.py（逐片段归属的实际入口）"
    elif [[ "$validate_ok" != "true" ]]; then
      vreason="本机找不到 xray 内核二进制（无法执行 xray run -test）"
    fi
  else
    vreason="服务端 conf/ 目录不存在（未安装）"
  fi
  # upgrade 的真实前提是「本机有一份可调用的 bin/xray_install.sh」：
  # 那就是面板「安装/更新内核」(xray-panel.sh:665) 的同一个入口。
  # 没有它就如实报 supported:false（能力表不撒谎），并说明缺什么。
  local upgrade_ok="false" upgrade_entry="" ureason=""
  if [[ -d "$ROOT/conf" ]]; then
    for c in "$ROOT/bin/xray_install.sh" "$_script_dir/bin/xray_install.sh"; do
      [[ -f "$c" ]] && { upgrade_ok="true"; upgrade_entry="$c"; break; }
    done
    [[ "$upgrade_ok" == "true" ]] || \
      ureason="缺少 bin/xray_install.sh（唯一的非交互升级入口；install.sh server update 只进交互式面板）"
  else
    ureason="服务端 conf/ 目录不存在（未安装）"
  fi
  # service.control 的真实前提是「角色判得出来」：cmd_service 在 role=unknown 时
  # 直接 UNSUPPORTED(3)，硬写 supported:true 就是撒谎（面板-only 的根会踩到）。
  local service_ok="false"
  [[ "$role" == "client" || "$role" == "server" ]] && service_ok="true"
  # server.stats：xray 用量接入（**默认关闭**）。真前提 = conf/ 目录在 +
  # 本机能跑 xray（写入后要 `xray run -test -confdir` 校验）。**不**要求
  # systemd 单元：沙箱/容器里照样能写片段+校验，只是不重启内核。
  local stats_ok="false" stats_reason=""
  if [[ -d "$ROOT/conf" ]]; then
    if [[ -n "$xray_bin" && -x "$xray_bin" ]]; then
      stats_ok="true"
    else
      stats_reason="本机找不到 xray 内核二进制（无法执行写入后的 xray run -test 校验）"
    fi
  else
    stats_reason="服务端 conf/ 目录不存在（未安装）"
  fi
  emit "$(python3 - "$role" "$has_server" "$remove_ok" "$SCHEMA" "$CLIENT_PREFIX" \
                          "$create_ok" "$create_protos" "$validate_ok" \
                          "$export_ok" "$xray_bin" "$vreason" \
                          "$upgrade_ok" "$upgrade_entry" "$ureason" \
                          "$schema_ok" "$client_prefix_ok" "$client_xbd_ok" \
                          "$client_check_ok" "$service_ok" \
                          "$stats_ok" "$stats_reason" "$ROOT" <<'PY'
import json, sys
role, hs, rok, schema, cprefix, cok, cprotos, vok, eok, kbin, vreason, \
    uok, uentry, ureason, sok, cprefix_ok, cxbd_ok, ccheck_ok, svc_ok, \
    stok, sreason, root = sys.argv[1:23]
b = lambda s: s == "true"
protos = [p for p in (cprotos or "").split(",") if p]
print(json.dumps({
  "schema": int(schema), "role": role, "client_prefix": cprefix,
  "commands": {
    "version":       {"supported": True, "since": 1},
    "status":        {"supported": True, "since": 1},
    "capabilities":  {"supported": True, "since": 1},
    # 五个 client.* 各按**自己命令里那道 guard** 报，不再共用一个 has_client。
    "client.list":   {"supported": b(cprefix_ok), "since": 1 if b(cprefix_ok) else None},
    # isolated：导入时把组名传给 xbd，它会在 runtime/subs.json 登记该来源
    # 并把本次新增的节点文件记进 nodes[]；删除按 nodes[] 精确移除。
    # 已在真实客户端目录副本上验证：两来源各自登记、删除其一节点数 12→11、另一来源完好。
    "client.import": {"supported": b(cxbd_ok), "since": 1 if b(cxbd_ok) else None,
                      "isolated": True if b(cxbd_ok) else False,
                      "isolation": "per-subscription-nodes-list" if b(cxbd_ok) else None,
                      "modes": ["url"] if b(cxbd_ok) else []},
    "client.remove": {"supported": b(cprefix_ok), "since": 1 if b(cprefix_ok) else None},
    "client.apply":  {"supported": b(cxbd_ok), "since": 1 if b(cxbd_ok) else None},
    "client.check":  {"supported": b(ccheck_ok), "since": 1 if b(ccheck_ok) else None},
    # server.nodes 只取决于「节点清单能力」本身：conf/ 在就能列（nodes.py 缺了
    # 还有只读 fallback）。**不再**错拿 remove_ok —— 那是两件不相干的事。
    "server.nodes":  {"supported": b(hs), "since": 1 if b(hs) else None},
    # upgrade：备份(二进制+conf/+单元) → 调 bin/xray_install.sh → 真实状态验证
    # (is-active / 端口三态 / xray run -test) → 失败自动回滚 → upgrade-history.jsonl。
    # 只装 latest：本仓入口没有版本参数，所以 --to 只接"等于 latest"的请求。
    "server.upgrade": ({"supported": True, "since": 1, "json": True,
                        "entry": uentry, "modes": ["--to", "--dry-run", "--status"],
                        "auto_rollback": True, "journal": "upgrade-history.jsonl",
                        "verify": ["unit_active", "port_listening", "config_valid"],
                        "pinnable": False} if b(uok) else
                       {"supported": False, "reason": ureason or "缺少升级入口"}),
    # create 由 conf/mknode.sh 的 argv 前端实现：UUID/密码/自签证书/REALITY 密钥对
    # 全部自动生成；落盘后走 deploy.py 的 kernel_check（xray run -test），失败删片段。
    "server.node.create": ({"supported": True, "since": 1, "protocols": protos,
                            "presets": True, "auto": ["uuid", "password",
                                                      "self_signed_cert",
                                                      "reality_keypair", "port_conflict_detection"],
                            "kernel_check": "xray run -test"}
                           if b(cok) else
                           {"supported": False,
                            "reason": "缺少 conf/mknode.sh 或其 argv 前端 / conf/lib/{preset.sh,ports.sh}"}),
    # schema：把 mknode 的 argv 前端 + 预置表**结构化导出**成字段表（只读、
    # 无副作用、非 root 可跑）。preset 的 values 由 x_preset_count/x_preset_field
    # 现算，所以上游改预置表不需要改适配层。
    "server.node.schema": ({"supported": True, "since": 2, "json": True,
                            "read_only": True, "protocols": protos,
                            "derived_fields": ["transport", "security", "flow", "enh"],
                            "show_if": ["preset", "tier", "security"],
                            "source": "conf/mknode.sh:479(mk_arg_usage)+conf/lib/preset.sh:X_PRESETS"}
                           if b(sok) else
                           {"supported": False,
                            "reason": "缺少 conf/mknode.sh / conf/lib/preset.sh，或预置表解析不出协议（schema 的真源）"}),
    # create --params：键名 = schema 的 fields[].name；未知键/只读键 →
    # INVALID_ARGUMENT(2)+data.field；简写覆盖同名键；回执带 used_defaults/effective。
    "server.node.create.params": ({"supported": True, "since": 2, "json": True,
                                   "merge": "shorthand_wins", "meta_merged": True,
                                   "unknown_field": "INVALID_ARGUMENT(2)+data.field",
                                   "receipt": ["used_defaults", "effective"],
                                   # 回落 (fallbacks)：内核侧在 node_build._fallbacks()，
                                   # 这里把非交互入口接出来（R2-3：从单条扩到多路）。
                                   # 通道是环境变量，不是 argv（mknode 的 argv 前端没有 --fallback*）。
                                   "fallback": {
                                       "fields": ["fallbacks", "fallback_dest",
                                                  "fallback_name", "fallback_alpn",
                                                  "fallback_path"],
                                       "wired": ["fallbacks", "fallback_dest"],
                                       "not_wired": ["fallback_name", "fallback_alpn",
                                                     "fallback_path"],
                                       "not_wired_reason": "单条回落的 name/alpn/path 分流已由 "
                                                           "fallbacks 数组每条自己的键表达",
                                       "entry_keys": ["dest", "name", "alpn", "path", "xver"],
                                       "alpn_values": ["h2", "http/1.1"],
                                       "dest_forms": ["port", "host:port", "/unix/path",
                                                      "@abstract"],
                                       "order": "数组顺序**原样**写入 settings.fallbacks；"
                                                "★ 内核按 (name,alpn,path) 三级精确匹配，不是按顺序"
                                                "（官方文档 match the most precise child element, "
                                                "regardless of the order；RN 实测见 docs §12.5）",
                                       "channel": "MK_FALLBACKS（JSON 数组）/ MK_FALLBACK_PORT（老字段，等价末尾追加）",
                                       "protocols": ["vless", "trojan"],
                                       "mutual_exclusions": ["security=tls",
                                                             "tier=cdn（nginx 档 Xray 不终结 TLS）",
                                                             "无 ML-KEM decryption"],
                                       # 前两条是硬拦（exit 2）；第三条按契约 §3.2 落成
                                       # "警告 + 不写 fallbacks + 回执 data.warnings"。
                                       "violation": "INVALID_ARGUMENT(2)+data.field=fallbacks（老通道 data.field=fallback_dest）",
                                       "decryption_conflict": "不写 fallbacks；data.warnings[] + "
                                                              "data.fallbacks.applied=0 + dropped=decryption_conflict",
                                       # 目标只能是本机：纯端口 / 127.0.0.0-8 / ::1 / 本机网卡 IP
                                       # / unix 路径。远程域名或公网 IP → INVALID_ARGUMENT(2)，
                                       # 否则这台机器就成了别人的免费中转（用户明确要求制止）。
                                       "dest_scope": "local-only",
                                       "dest_reject": "domain/public-ip -> INVALID_ARGUMENT(2)+data.field=fallbacks[i].dest",
                                       "receipt": "data.fallbacks{source,requested,applied,entries,dropped} + "
                                                  "data.fallbacks_source + data.warnings（老键 data.fallback 保留）"}}
                                  if b(cok) else
                                  {"supported": False,
                                   "reason": "缺少 conf/mknode.sh 或其 argv 前端 / conf/lib/{preset.sh,ports.sh}"}),
    "server.node.remove": {"supported": b(rok), "since": 1 if b(rok) else None,
                           "reason": None if b(rok) else
                                     "缺少 conf/node.sh 或其运行依赖 conf/lib/{print.sh,nodes.py}（删除入口）"},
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
    # set-endpoint：只改"客户端看到的东西"（分享链接 / 客户端产物 / 分享元数据），
    # **绝不写 conf/<tag>.json**。支持度按实况报：conf/ 在即可（纯读片段判节点是否存在）。
    # 节点没有客户端产物 / 是 UDP-QUIC / 是 REALITY 时如实回 UNSUPPORTED(3)。
    "server.node.set-endpoint": ({"supported": True, "since": 2, "json": True,
                                  "writes": ["share_link", "client_config", "share_meta"],
                                  "never_writes": ["conf/<tag>.json（listener/端口/证书/私钥/REALITY 目标）"],
                                  "backup": "<file>.bak-<ts>", "read_back_verify": True,
                                  "idempotent": "changed:false"}
                                 if b(eok) else
                                 {"supported": False,
                                  "reason": "服务端 conf/ 目录不存在（未安装）"}),
    # server.stats：xray 用量数据接入（**默认关闭**，不 enable 时 conf/ 一个
    # 字节都不写）。enable 写 conf/90-api.json（api tag=api +
    # StatsService/HandlerService + stats + policy + metrics 127.0.0.1:19001
    # + dokodemo-door tag=api 127.0.0.1:19011）→ `xray run -test -confdir`
    # 校验（失败删文件回滚）→ 重启 xrayls → 复核 19001 在听；disable 只删
    # **自己写的**那一个文件；status 只读。读数口径 =
    # GET http://127.0.0.1:19001/debug/vars 的 stats.inbound[tag]，
    # 粒度 per-inbound（xray-debug-vars）。片段**不带** routing（闸门）。
    "server.stats": ({"supported": True, "since": 3, "json": True,
                      "default": "off",
                      "actions": ["enable", "disable", "status"],
                      "endpoint": "http://127.0.0.1:19001",
                      "granularity": "per-inbound",
                      "format": "xray-debug-vars",
                      "secret_file": None,
                      "config_fragment": "90-api.json",
                      "config_ref": (root + "/conf/90-api.json") if root else None,
                      "grpc_api": "http://127.0.0.1:19011（dokodemo-door tag=api）",
                      "bind": "127.0.0.1-only",
                      "restart": "xrayls.service",
                      "verify": ["xray run -test -confdir",
                                 "port 127.0.0.1:19001 listening"],
                      "auto_rollback": True,
                      "idempotent": True,
                      "read_only": ["status"],
                      "writes": ["conf/90-api.json"],
                      "never_writes": ["conf/00-base.json", "conf/<节点>.json"]}
                     if b(stok) else
                     {"supported": False,
                      "reason": sreason or "缺少 xray 内核二进制或 conf/ 目录"}),
    # server.firewall.status：只读防火墙后端探测（不写规则、不改节点行为）。
    # server.firewall.plan：只读计划（计算后端/命令/是否已放行/引用风险，不写规则）。
    # apply 仍未实现。
    "server.firewall.status": {"supported": True, "since": 4, "json": True,
                               "read_only": True,
                               "actions": ["status"],
                               "detection_order": ["catSafety", "ufw", "firewalld", "nft", "iptables"],
                               "writes": [],
                               "plan": {"supported": True, "reason": "见 server.firewall.plan（只读）"},
                               "apply": {"supported": False, "reason": "未实现（本轮只提供 status/plan 只读）"}},
    "server.firewall.plan": {"supported": True, "since": 4, "json": True,
                             "read_only": True,
                             "actions": ["plan"],
                             "args": {"--op": "allow|deny", "--port": "1-65535",
                                      "--proto": "tcp|udp|both(default=tcp)", "--name": "optional"},
                             "detection_order": ["catSafety", "ufw", "firewalld", "nft", "iptables"],
                             "writes": [],
                             "apply": {"supported": False, "reason": "未实现（本轮只提供 status/plan 只读）"}},
    "service.control": ({"supported": True, "since": 1, "unit_role": role}
                        if b(svc_ok) else
                        {"supported": False,
                         "reason": "无法判定角色（既没有 conf/ 也没有 Client/nodes/）"}),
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

# ================================================ server stats（用量接入，默认关闭）
#
# `kctl.sh server stats enable|disable|status --json`
#
# 面板那句 "xray 未开 api/stats（需追加 api+stats 配置并重启一次）" 是对的，
# 但没人去做那一步 —— 这就是本开关存在的理由。默认**关闭**：不 enable 时
# conf/ 目录一个字节都不写，内核行为与开启前逐字节相同（用 sha256 对比钉住）。
#
# 回执形状按 R3 契约 §2.1 钉死（**只有这 7 个键**，不增不减）：
#   {enabled, endpoint, granularity:"per-inbound", format:"xray-debug-vars",
#    secret_file:null, config_ref, reason}
#
# ★ 两个端口，**不是**同一个（本机 + RN 上 Xray 26.11.9 实测后定的）：
#   * metrics.listen = 127.0.0.1:19001 → `GET /debug/vars`，一次拿到
#     stats.inbound[tag] / outbound / user 三层；这是 PCC 真正读的口径，
#     也就是回执里的 endpoint。
#   * api.listen = 127.0.0.1:19011 → gRPC 控制面（xray api statsquery /
#     statsonline / AddInbound…）。
#   为什么不用契约 §2.2 字面写的 "dokodemo-door 入站 tag=api"：
#     ① dokodemo 不是 HTTP 服务，`curl 19001/debug/vars` 只能拿到 0 字节
#        （实测日志是 "accepted tcp:…"：它在转发，不是在响应）；
#     ② 26.11.9 上要让 tag=api 的 dokodemo 真正接进 API，还得有一条
#        `routing{rules:[{inboundTag:["api"],outboundTag:"api"}]}` —— 而
#        confdir 是 Override 语义、本仓 `tools/check_routing_single.sh` 是硬
#        闸门，独立片段**不许**带 routing。实测无 routing 时该入站只把连接
#        转回自己（gRPC 客户端 dial 超时、内核不接单）。
#     所以控制面改用内核自带的 `api.listen`（不需要 routing，不需要入站）。
#   两个 listener 抢同一端口时 `xray run -test` 照样回 "Configuration OK."
#   （test 不 bind），到运行时必有一个起不来 —— 所以 enable 写完必须**真的**
#   复核端口在听，不能只信 -test。
#
# ★ 新片段不带 routing：confdir 是 Override 语义，`tools/check_routing_single.sh`
#   是硬闸门。本文件只碰 api / stats / policy / metrics / 一个 dokodemo 入站。
#
# ★ 只动自己写的 conf/90-api.json：不改 00-base.json、不碰任何节点片段；
#   disable 只删这一个文件，而且删完要再跑一次 -test 才算数。
_KCTL_STATS_PORT=19001
_KCTL_STATS_API_PORT=19011
_KCTL_STATS_ENDPOINT="http://127.0.0.1:19001"
_KCTL_STATS_TEST_TAIL=""

_kctl_stats_conf() { printf '%s' "$ROOT/conf/90-api.json"; }

# 这份 90-api.json 是不是**本开关**写的：ours / foreign / absent。
# 认领判据只看我们真正依赖的三件事（api.tag=api + StatsService + metrics
# 127.0.0.1:19001），不看"文件存在"这种弱证据 —— 否则别人手写的 api 片段
# 会被 enable 当成"已开启"，disable 又把它删掉（越界删别人的配置）。
_kctl_stats_state() {
  local f; f="$(_kctl_stats_conf)"
  [[ -f "$f" ]] || { printf 'absent'; return 0; }
  python3 - "$f" <<'PY' 2>/dev/null || printf 'foreign'
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    print("foreign")
    raise SystemExit(0)
if not isinstance(d, dict):
    print("foreign")
    raise SystemExit(0)
api = d.get("api")
met = d.get("metrics")
svc = api.get("services") if isinstance(api, dict) else None
ok = (isinstance(api, dict) and api.get("tag") == "api"
      and isinstance(svc, list) and "StatsService" in svc
      and isinstance(met, dict) and str(met.get("listen") or "") == "127.0.0.1:19001"
      and isinstance(d.get("stats"), dict))
print("ours" if ok else "foreign")
PY
}

# 片段内容。**字节稳定**：enable 幂等路径根本不重写文件（用 md5 证明），
# 这里的文本只在第一次 enable 时落盘。
#   * 不带 routing（闸门）；
#   * 不写 0.0.0.0（api 无鉴权：拿到端口=拿到内核控制权，只许回环）；
#   * policy 里 system 开入站上下行、levels.0 开用户上下行 + 在线统计
#     （statsonline 在回环来源下恒 0，这是内核行为，见 docs/PCC-INTEGRATION.md）。
_kctl_stats_payload() {
  cat <<'JSON'
{
  "api": {
    "tag": "api",
    "services": ["StatsService", "HandlerService"],
    "listen": "127.0.0.1:19011"
  },
  "stats": {},
  "policy": {
    "levels": {
      "0": {
        "statsUserUplink": true,
        "statsUserDownlink": true,
        "statsUserOnline": true
      }
    },
    "system": {
      "statsInboundUplink": true,
      "statsInboundDownlink": true
    }
  },
  "metrics": {
    "tag": "metrics",
    "listen": "127.0.0.1:19001"
  }
}
JSON
}

# 与 `server config validate` **同一条命令**（xray run -test -confdir），
# 只是这里要的是退出码 + 尾部原文，用来做"失败删文件回滚"的判据。
_kctl_stats_kernel_test() {   # 0=通过；非 0=内核拒绝（原因在 _KCTL_STATS_TEST_TAIL）
  local bin out rc
  bin="$(_kctl_kernel_bin 2>/dev/null || true)"
  if [[ -z "$bin" || ! -x "$bin" ]]; then
    _KCTL_STATS_TEST_TAIL="找不到 xray 内核二进制（XRAY_BIN / 单元 ExecStart / \$XRAY_BASE/xrayls / PATH）"
    return 127
  fi
  out="$(timeout 120 "$bin" run -test -confdir "$ROOT/conf" 2>&1)"; rc=$?
  _KCTL_STATS_TEST_TAIL="$(printf '%s' "$out" | tail -6 | tr '\n' ' ' | cut -c1-800)"
  return "$rc"
}

# 等端口**真的**在听（只等，不下结论：结论由调用方按三态给）。
_kctl_stats_wait_listen() { # <port> [tries] -> 0 在听 / 1 确认没在听 / 2 测不了
  local p="$1" tries="${2:-20}" i rc
  for ((i = 0; i < tries; i++)); do
    _kctl_port_probe "$p" tcp; rc=$?
    (( rc == 0 )) && return 0
    (( rc == 2 )) && return 2
    sleep 0.5
  done
  return 1
}

# 重启 xrayls 的口径与 create/upgrade 一致：只在**受管安装 + 单元在且 active**
# 时动服务；沙箱（XRAY_BASE 覆盖）一律不碰生产单元。
_kctl_stats_restart_unit() { # -> restarted|restart-failed|no-unit|unit-inactive|not-managed
  _kctl_has_unit "xrayls.service" || { printf 'no-unit'; return 0; }
  [[ "$(systemctl is-active xrayls 2>/dev/null | tr -d '[:space:]')" == "active" ]] \
    || { printf 'unit-inactive'; return 0; }
  _kctl_is_managed_install || { printf 'not-managed'; return 0; }
  if _kctl_upgrade_restart "xrayls.service"; then printf 'restarted'; else printf 'restart-failed'; fi
}

# 回执：契约 §2.1 的 7 个键，一个不多一个不少。
_kctl_stats_receipt() { # <true|false> <endpoint 或空> <reason>
  python3 - "$1" "${2:-}" "${3:-}" "$(_kctl_stats_conf)" <<'PY'
import json, sys
en, ep, reason, cref = sys.argv[1:5]
print(json.dumps({"enabled": en == "true",
                  "endpoint": ep or None,
                  "granularity": "per-inbound",
                  "format": "xray-debug-vars",
                  "secret_file": None,
                  "config_ref": cref,
                  "reason": reason or ""}, ensure_ascii=False))
PY
}

# 失败时把"这次写进去的东西"撤掉（只在自己写过之后调用）。
# 回滚 = 删文件 + 把内核拉回没开 stats 的形态，然后**再验一次**；回滚失败
# 不假装成功，message 里点名要人工介入。
_kctl_stats_rollback() { # <msg 前缀>
  local why="$1" svc
  rm -f "$(_kctl_stats_conf)" 2>/dev/null || true
  svc="$(_kctl_stats_restart_unit)"
  if ! _kctl_stats_kernel_test; then
    JSON=1
    _json_fail ROLLBACK_FAILED "$why；已删除 $(_kctl_stats_conf) 但回滚后 xray run -test 仍未通过：$_KCTL_STATS_TEST_TAIL。**需要人工介入**" "null" 1
  fi
  JSON=1
  _json_fail INTERNAL "$why；已删除 $(_kctl_stats_conf) 回滚（服务：$svc，回滚后 xray run -test 通过）" "null" 1
}

# ---------------------------------------------------------------- enable
_kctl_stats_enable() {
  [[ $# -eq 0 ]] || { JSON=1; _json_fail INVALID_ARGUMENT "server stats enable 不接受参数：$1" "null" 2; }
  local conf="$ROOT/conf" f; f="$(_kctl_stats_conf)"
  [[ -d "$conf" ]] || { JSON=1; _json_fail UNSUPPORTED "服务端未安装（缺少 $conf）：不写任何配置" "null" 3; }
  local bin; bin="$(_kctl_kernel_bin 2>/dev/null || true)"
  [[ -n "$bin" && -x "$bin" ]] || {
    JSON=1; _json_fail DEPENDENCY_MISSING \
      "本机找不到 xray 内核二进制（XRAY_BIN / 单元 ExecStart / \$XRAY_BASE/xrayls / PATH）：没有它就没法做写入后的 xray run -test 校验，拒绝开启" "null" 7; }
  local st; st="$(_kctl_stats_state)"
  [[ "$st" == "foreign" ]] && {
    JSON=1; _json_fail CONFLICT \
      "$f 已存在，但不是本开关写的形状（需 api.tag=api + StatsService + metrics 127.0.0.1:19001）：不覆盖别人的配置，请人工核对后再试" "null" 5; }

  local already=0 same=0 wrote=0 tmp="" pc=2 stale=0
  if [[ "$st" == "ours" ]]; then
    # 逐字节相同 = 真幂等（不重写、不重启）；只是"形状认领得上"但内容不同
    # （上一版片段 / 被手改过）= 更新它，不能让旧内容永远卡在那儿。
    if _kctl_stats_payload | cmp -s - "$f"; then same=1; else stale=1; fi
  fi
  already=$same
  if (( ! already )); then
    # 19001 已被别人占着就别写：写了 xrayls 也起不来，而 -test 不 bind、抓不到
    # 这种冲突（实测两个 listener 抢同一端口，-test 仍回 Configuration OK.）。
    # 只有"本来没有我们的片段"时才做这个预检：stale 时占着 19001 的正是旧片段。
    if [[ "$st" == "absent" ]]; then
      _kctl_port_probe "$_KCTL_STATS_PORT" tcp; pc=$?
      (( pc == 0 )) && {
        JSON=1; _json_fail CONFLICT \
          "127.0.0.1:$_KCTL_STATS_PORT 已被占用（不是本开关的配置）：不抢端口" "null" 5; }
    fi
    tmp="$(mktemp "$conf/.90-api.json.XXXXXX" 2>/dev/null)" || tmp=""
    [[ -n "$tmp" ]] || { JSON=1; _json_fail INTERNAL "无法在 $conf 里创建临时文件（权限？）" "null" 6; }
    if ! _kctl_stats_payload >"$tmp"; then
      rm -f "$tmp"; JSON=1; _json_fail INTERNAL "写临时片段失败：$tmp" "null" 1
    fi
    chmod 0644 "$tmp" 2>/dev/null || true
    if ! mv -f "$tmp" "$f"; then
      rm -f "$tmp"; JSON=1; _json_fail INTERNAL "片段落盘失败：$f" "null" 1
    fi
    wrote=1
  fi

  # ① 写入后立刻冷校验（与 server config validate 同一条命令）。
  if ! _kctl_stats_kernel_test; then
    local kt="$_KCTL_STATS_TEST_TAIL"
    if (( wrote )); then
      _kctl_stats_rollback "写入后 xray run -test 未通过：$kt"
    fi
    JSON=1
    _json_fail INVALID_CONFIG "现有 90-api.json 未通过 xray run -test（本次未改动文件）：$kt" "null" 1
  fi

  # ② 幂等：已经开着、且端口在听 → 不重写、不重启，只重复回执。
  local svc="noop" probe=2
  if (( ! already )); then
    svc=""                                   # 刚写进去的：必须重启才生效
  else
    _kctl_port_probe "$_KCTL_STATS_PORT" tcp; probe=$?
    (( probe == 0 )) || svc=""               # 文件在但端口没听：补一次重启（自愈）
  fi
  if [[ "$svc" != "noop" ]]; then
    svc="$(_kctl_stats_restart_unit)"
    case "$svc" in
      restarted)
        _kctl_stats_wait_listen "$_KCTL_STATS_PORT" 20; probe=$?
        if (( probe == 1 )); then
          if (( wrote )); then
            _kctl_stats_rollback "配置已写入且 xray run -test 通过，但 xrayls 重启后 127.0.0.1:$_KCTL_STATS_PORT 未监听（内核/端口层面拒绝了这份片段）"
          fi
          JSON=1
          _json_fail INTERNAL "配置在盘上，但重启后 127.0.0.1:$_KCTL_STATS_PORT 仍未监听：读数不可用（本次未改动文件）" "null" 1
        fi
        ;;
      restart-failed)
        if (( wrote )); then
          _kctl_stats_rollback "xrayls 重启失败（片段未生效）"
        fi
        JSON=1
        _json_fail INTERNAL "xrayls 重启失败：配置在盘上但内核没加载（本次未改动文件）" "null" 1
        ;;
      *) : ;;
    esac
  fi

  # ③ 回执：enabled 只看"文件在 + 端口在听"，服务没起来就如实说清楚。
  local enabled="true" ep="$_KCTL_STATS_ENDPOINT" reason="" msg=""
  case "$svc" in
    noop) msg="已处于开启状态：conf/90-api.json 未改动（逐字节相同）、xrayls 未重启；GET $_KCTL_STATS_ENDPOINT/debug/vars 可取 stats.inbound[tag]" ;;
    restarted) msg="已开启并重启 xrayls：GET $_KCTL_STATS_ENDPOINT/debug/vars 取 stats.inbound[tag]（per-inbound / xray-debug-vars）；gRPC API 在 127.0.0.1:$_KCTL_STATS_API_PORT" ;;
    no-unit) msg="已开启（本机没有 xrayls 单元：按纪律不重启任何服务，以 xray run -test 通过为准；内核下次启动才会监听 $_KCTL_STATS_ENDPOINT）"
             reason="配置已写入并通过 xray run -test，但本机没有 xrayls 单元，未重启、端口未验证" ;;
    unit-inactive) msg="已开启（xrayls 当前不是 active：按纪律不替你拉起服务；内核下次启动才会监听 $_KCTL_STATS_ENDPOINT）"
             reason="配置已写入并通过 xray run -test，但 xrayls 不是 active，未重启、端口未验证" ;;
    not-managed) msg="已开启（本次不是受管安装 / 沙箱：不重启生产单元，以 xray run -test 通过为准）"
             reason="配置已写入并通过 xray run -test，但本次判定为沙箱（非受管安装），未重启、端口未验证" ;;
    *) msg="已开启：GET $_KCTL_STATS_ENDPOINT/debug/vars 取 stats.inbound[tag]" ;;
  esac
  [[ "$svc" == "restarted" && "$probe" == "2" ]] && \
    msg="$msg；注：本机测不了端口监听（无 netlink / 无 /proc/net），以 /debug/vars 实读为准"
  if (( already )); then
    msg="$msg（重复 enable：未重复写入）"
  elif (( stale )); then
    msg="$msg（片段内容与当前版本不同，已按新形状重写）"
  fi
  emit "$(_kctl_stats_receipt "$enabled" "$ep" "$reason")" "$msg"
}

# ---------------------------------------------------------------- disable
_kctl_stats_disable() {
  [[ $# -eq 0 ]] || { JSON=1; _json_fail INVALID_ARGUMENT "server stats disable 不接受参数：$1" "null" 2; }
  local f; f="$(_kctl_stats_conf)"
  local st; st="$(_kctl_stats_state)"
  local reason
  case "$st" in
    absent) reason="未开启（$f 不存在）：无需关闭，未做任何改动" ;;
    foreign)
      JSON=1; _json_fail CONFLICT \
        "$f 存在，但不是本开关写的形状：按「只删自己写的文件」的约定，不删别人的配置，请人工核对" "null" 5 ;;
  esac
  if [[ "$st" == "absent" ]]; then
    emit "$(_kctl_stats_receipt "false" "" "$reason")" "已处于关闭状态（幂等：没有本开关写的片段，未做任何改动）"
    return 0
  fi

  # 删之前留一份内容：万一删完 conf 反而加载不了（例如只剩这一份片段），
  # 原样写回并如实报错 —— 不能把用户的可用性赌在"删文件不会出错"上。
  local bak="$f.kctl-bak"
  cp -f "$f" "$bak" 2>/dev/null || bak=""
  if ! rm -f "$f" 2>/dev/null || [[ -f "$f" ]]; then
    [[ -n "$bak" ]] && rm -f "$bak"
    JSON=1; _json_fail INTERNAL "删除 $f 失败（权限？）：未做改动" "null" 6
  fi
  if ! _kctl_stats_kernel_test; then
    local kt="$_KCTL_STATS_TEST_TAIL"
    if [[ -n "$bak" ]]; then cp -f "$bak" "$f" 2>/dev/null; chmod 0644 "$f" 2>/dev/null || true; rm -f "$bak"; fi
    JSON=1
    _json_fail INVALID_CONFIG "删除 $f 后 xray run -test 反而失败（conf 里没有别的片段？）：已原样还原，未重启服务。内核原文：$kt" "null" 1
  fi
  [[ -n "$bak" ]] && rm -f "$bak"

  local svc; svc="$(_kctl_stats_restart_unit)"
  local msg="已关闭：已删除 $f；xray run -test 通过"
  if [[ "$svc" == "restarted" ]]; then
    local i w=2
    for i in $(seq 1 20); do
      _kctl_port_probe "$_KCTL_STATS_PORT" tcp; w=$?
      (( w == 1 )) && break
      (( w == 2 )) && break
      sleep 0.5
    done
    if (( w == 0 )); then
      JSON=1; _json_fail INTERNAL \
        "已删除 $f 并重启 xrayls，但 127.0.0.1:$_KCTL_STATS_PORT 仍在监听（可能是别的进程占用该端口；请人工确认）" "null" 1
    fi
    msg="$msg；xrayls 已重启，127.0.0.1:$_KCTL_STATS_PORT 已不再监听"
    (( w == 2 )) && msg="$msg（注：本机测不了端口监听）"
  else
    msg="$msg；服务：$svc（未重启内核，内核下次启动才会卸掉该监听）"
  fi
  emit "$(_kctl_stats_receipt "false" "" "未开启（默认关闭）：已按 disable 删除 $f，内核行为回到开启前")" "$msg"
}

# ---------------------------------------------------------------- status（只读）
_kctl_stats_status() {
  [[ $# -eq 0 ]] || { JSON=1; _json_fail INVALID_ARGUMENT "server stats status 不接受参数：$1" "null" 2; }
  local f; f="$(_kctl_stats_conf)"
  local st enabled="false" ep="" reason="" probe=2
  st="$(_kctl_stats_state)"
  case "$st" in
    absent)
      reason="未开启（默认关闭）：$f 不存在，内核行为与开启前逐字节相同；执行 kctl.sh server stats enable 打开" ;;
    foreign)
      reason="$f 存在，但不是本开关写的形状（缺 api.tag=api / StatsService / metrics 127.0.0.1:19001）：不认领、也不删" ;;
    ours)
      # enabled = **开关状态**（片段在盘上、形状认领通过），与 systemd 的
      # is-enabled / is-active 分开：端口没在听时 enabled 仍是 true，但 reason
      # 必须点名"读数暂不可用"，不许让调用方以为已经能读到数。
      enabled="true"; ep="$_KCTL_STATS_ENDPOINT"
      _kctl_port_probe "$_KCTL_STATS_PORT" tcp; probe=$?
      if (( probe == 1 )); then
        reason="配置已在 $f，但 127.0.0.1:$_KCTL_STATS_PORT 未监听（xrayls 没重启 / 没在跑 / 内核拒了这份片段）：读数暂不可用"
      elif (( probe == 2 )); then
        reason="已开启；本机测不了端口监听（无 netlink / 无 /proc/net），以 GET /debug/vars 实读为准"
      fi ;;
  esac
  emit "$(_kctl_stats_receipt "$enabled" "$ep" "$reason")" "ok"
}

cmd_server_stats() {
  local act="${1:-status}"; shift || true
  case "$act" in
    enable)  _kctl_stats_enable "$@" ;;
    disable) _kctl_stats_disable "$@" ;;
    status)  _kctl_stats_status "$@" ;;
    *) JSON=1; _json_fail UNSUPPORTED "server stats ${act:-?} 未实现（只有 enable|disable|status）" "null" 3 ;;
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

# ------------------------------------------------- server node set-endpoint
# `kctl.sh server node set-endpoint --name <tag> --server <域名> [--sni <域名>]
#                                  [--port <1024-65535>] --json`
#
# 调用方是 Argo（handoff/design-2026-12-09/ARGO-KERNEL-ATTACH.md §3）：它要把节点的
# 对外地址改到自己的隧道域名上，但**不碰内核配置** —— 本命令改的是"客户端看到的东西"：
#   ① 分享元数据 out/share/<tag>.json（host/port/sni；订阅载荷就是按它重建的）
#   ② 客户端产物   out/<tag>.yaml、out/*-client-*.yaml、out/*-client-*.json
#   ③ 分享链接     out/*-share-*.txt
#
# ★ 绝不写 conf/<tag>.json：那里是服务端 listener、监听端口、证书、私钥与 REALITY
#   的握手目标。改它 = 把正在跑的入站改坏。自测用 sha256 前后比对钉住这一条。
# ★ 每个被改的文件先落 <file>.bak-<ts>；写后**读回校验**（再跑一次改写必须 no-op
#   且能读出目标值），校验不过按备份整体还原并回 INTERNAL —— 不能让调用方以为改成了。
# ★ 幂等：新值与产物里的旧值一致 → 一个字节都不写，changed=false。
#
# 退出码：0 OK / 2 参数 / 3 不支持（UDP-QUIC、REALITY、无客户端产物）/
#         4 节点不存在（data.available 列出可用节点名）/ 1 内部
cmd_server_node_set_endpoint() {
  local name="" server="" sni="" port=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name|--tag) _need_val "$1" "$#" "${2:-}"; name="$2";   shift 2 ;;
      --server)     _need_val "$1" "$#" "${2:-}"; server="$2"; shift 2 ;;
      --sni)        _need_val "$1" "$#" "${2:-}"; sni="$2";    shift 2 ;;
      --port)       _need_val "$1" "$#" "${2:-}"; port="$2";   shift 2 ;;
      --json)       JSON=1; shift ;;
      *) JSON=1; _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2 ;;
    esac
  done
  [[ -n "$name" ]] || { JSON=1; _json_fail INVALID_ARGUMENT "必须给 --name" "null" 2; }
  case "$name" in
    */*|.*) JSON=1; _json_fail INVALID_ARGUMENT "--name 不接受路径或隐藏文件: $name" "null" 2 ;;
  esac
  [[ -n "$server" ]] || { JSON=1; _json_fail INVALID_ARGUMENT "必须给 --server" "null" 2; }
  _kctl_domain_ok "$server" || {
    JSON=1; _json_fail INVALID_ARGUMENT \
      "--server 必须是域名形态（不含 scheme/路径/端口，也不是 IP）: $server" "null" 2; }
  server="$(printf '%s' "$server" | tr 'A-Z' 'a-z')"
  if [[ -n "$sni" ]]; then
    _kctl_domain_ok "$sni" || {
      JSON=1; _json_fail INVALID_ARGUMENT \
        "--sni 必须是域名形态（不含 scheme/路径/端口，也不是 IP）: $sni" "null" 2; }
    sni="$(printf '%s' "$sni" | tr 'A-Z' 'a-z')"
  else
    sni="$server"      # 走 CDN 时 SNI 就是隧道域名；Argo 两个都传，缺省按 server 走
  fi
  if [[ -n "$port" ]]; then
    [[ "$port" =~ ^[0-9]+$ ]] \
      || { JSON=1; _json_fail INVALID_ARGUMENT "--port 必须是数字: $port" "null" 2; }
    port=$(( 10#$port ))
    # 端口范围 1024-65535；**443 是唯一例外** —— Argo 契约里的默认值就是
    # --port 443（ARGO-KERNEL-ATTACH.md §3），过 CDN 的客户端只连 HTTPS。
    # 如果这里把 443 也拒掉，Argo 的 attach 每次都会 2，命令等于不可用。
    if [[ "$port" -ne 443 ]] && (( port < 1024 || port > 65535 )); then
      JSON=1; _json_fail INVALID_ARGUMENT "--port 范围 1024-65535（CDN 例外 443）: $port" "null" 2
    fi
  fi
  [[ -d "$ROOT/conf" ]] || {
    JSON=1; _json_fail UNSUPPORTED "服务端未安装（缺少 conf/ 目录）" "null" 3; }

  local out share st="" msg="" data=""
  out="${XRAY_OUT_DIR:-$ROOT/out}"
  share="${XRAY_SHARE_DIR:-$out/share}"
  # 引擎放在 heredoc 里：kctl.sh 是**单文件适配层**，不引入新分发文件
  # （conf/lib/ 由面板按清单取，新增文件漏同步会让装好的机器上直接没有它）。
  IFS=$'\t' read -r st msg data < <(python3 - "$ROOT" "$ROOT/conf" "$out" "$share" \
      "$name" "$server" "$sni" "${port:-0}" <<'PY'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""内核侧 set-endpoint 引擎（内嵌在 kctl.sh 的 heredoc 里执行）。

契约（Argo 调用方，见 handoff/design-2026-12-09/ARGO-KERNEL-ATTACH.md）：

    kctl.sh server node set-endpoint --name <节点> --server <域名> \
             [--sni <域名>] [--port 443] --json

本引擎只做**客户端可见地址**的一处变更：
  · 分享链接 out/*_share-*.txt / out/sb_share-*.txt 等；
  · 客户端配置产物 out/*_client* / out/<tag>.yaml / out/sb_client-*.json 等；
  · 节点元数据里的 host/sni/port（如 xray 的 out/share/<tag>.json）。
**绝不写服务端片段**：listener / 监听端口 / 证书 / 私钥 / reality 目标一个字都不碰。

安全与可验证性（不是口号，是下面代码在做的事）：
  1. 每个被改的文件先落 <file>.bak-<ts>；
  2. 写前先"演练"一遍（解析不了就一个字节都不写）；
  3. 写后**读回校验**：再跑一次同样的改写必须是 no-op，且能读出目标 server/port/sni；
  4. 校验失败按备份整体还原并回 INTERNAL —— 绝不让调用方以为改成功了。
  5. 幂等：新值与产物里的旧值一致 → 不写任何文件，changed=false。
"""

import base64
import binascii
import glob
import json
import os
import re
import shutil
import sys
import time

KERNEL = "xray"
ROOT, CONF, OUT, SHARE = sys.argv[1:5]
NAME, SERVER, SNI = sys.argv[5:8]
WANT_PORT = int(sys.argv[8] or 0)
TS = time.strftime("%Y%m%d-%H%M%S")

PORT = WANT_PORT              # 0 = 沿用产物里的旧端口（读不到才退 443）
OLD = {"host": None, "port": None, "sni": None}
FOLLOW = set()                # "跟随端点"的 Host 头白名单：旧 server / 旧 sni / 新 server
NOTES = []                    # 明确没动的东西（如上下行分离的下行腿）

# ================================================================== xray 适配层
def list_nodes():
    names = []
    for p in sorted(glob.glob(os.path.join(CONF, "*.json"))):
        b = os.path.basename(p)[:-5]
        if not b.startswith("00-"):
            names.append(b)
    return names


def fragment_path(name):
    p = os.path.join(CONF, name + ".json")
    return p if os.path.isfile(p) else None


def fragment_info(path, name):
    """读片段只为两件事：这个节点能不能改（协议/安全层）+ config 路径。**永不写它**。"""
    cfg = os.path.abspath(path)
    try:
        doc = json.loads(read(path))
    except (OSError, ValueError) as e:
        done("internal", "节点片段读不出来: %s" % e,
             {"kernel": KERNEL, "node": name, "config": cfg})
    ib = None
    for x in (doc.get("inbounds") or []):
        if isinstance(x, dict) and not str(x.get("tag") or "").endswith("-front"):
            ib = x
            break
    if ib is None:
        for x in (doc.get("inbounds") or []):
            if isinstance(x, dict):
                ib = x
                break
    ib = ib or {}
    proto = str(ib.get("protocol") or "").lower()
    ss = ib.get("streamSettings")
    security = str((ss or {}).get("security") or "").lower() if isinstance(ss, dict) else ""
    data = {"protocol": proto, "security": security, "config": cfg}
    if proto in ("hysteria", "hysteria2", "tuic"):
        data["reason"] = "UDP/QUIC 不能走 CDN（Argo 层已拒 hysteria2）"
        done("unsupported", "节点 %s 是 %s（UDP/QUIC），不能走 CDN —— 本命令不处理"
             % (name, proto), data)
    if security == "reality":
        data["reason"] = "REALITY 的 sni 是伪装站握手目标，改成 CDN 域名会让连接必坏"
        done("unsupported", "节点 %s 是 REALITY：那里的 sni 是握手目标，不能改成 CDN 域名" % name,
             data)
    return data


def artifacts(name):
    """节点 → [(kind, path, tag)]。xray 没有聚合产物，tag 恒为 None。"""
    found = []
    seen = set()

    def add(kind, path):
        p = os.path.abspath(path)
        if p in seen or not os.path.isfile(p):
            return
        seen.add(p)
        found.append((kind, p, None))

    # ① 分享元数据：对外地址（host/port/sni）的真源，订阅载荷就是按它重建的
    add("share_meta", os.path.join(SHARE, name + ".json"))
    # ② 以 tag 命名的产物（预置/部署路径）
    add("client_yaml", os.path.join(OUT, name + ".yaml"))
    add("client_json", os.path.join(OUT, name + ".json"))
    # ③ 旧协议脚本的编号产物：
    #    REALITY-01  → REALITY-share-01.txt / REALITY-client-01.yaml / REALITY-01.json
    #    vless-xhttp01 → vless-xhttp_share-01.txt / vless-xhttp_client-01.json
    m = re.match(r"^(.*?)(\d+)$", name)
    if m:
        stem = m.group(1).rstrip("-_")
        num = m.group(2)
        if stem:
            for sep in ("-", "_"):
                add("link", os.path.join(OUT, "%s%sshare-%s.txt" % (stem, sep, num)))
                add("client_yaml", os.path.join(OUT, "%s%sclient-%s.yaml" % (stem, sep, num)))
                add("client_json", os.path.join(OUT, "%s%sclient-%s.json" % (stem, sep, num)))
                add("client_json", os.path.join(OUT, "%s%s%s.json" % (stem, sep, num)))
    return found


# ================================================================== 通用工具
def done(status, message, data):
    """一行 TAB 分隔结果，交给 kctl.sh 翻译成 schema 1 信封与退出码。"""
    msg = re.sub(r"[\t\r\n]+", " ", str(message or ""))[:400]
    sys.stdout.write("\t".join([status, msg, json.dumps(data, ensure_ascii=False)]) + "\n")
    raise SystemExit(0)


def read(path):
    with open(path, "r", encoding="utf-8", errors="surrogateescape") as fh:
        return fh.read()


def port_val(v):
    if isinstance(v, bool) or v is None:
        return None
    if isinstance(v, int):
        return v
    s = str(v).strip()
    return int(s) if s.isdigit() else None


def indent_of(text, default=2):
    for line in text.splitlines():
        m = re.match(r"^(\s+)\S", line)
        if m:
            return len(m.group(1))
    return default


def b64_decode_tolerant(s):
    s = re.sub(r"\s+", "", s or "")
    s = s.replace("-", "+").replace("_", "/")
    s += "=" * (-len(s) % 4)
    try:
        return base64.b64decode(s)
    except (binascii.Error, ValueError):
        return b""


# ------------------------------------------------------------------ 地址/链接解析
def split_hostport(hp):
    """host:port → (host, port|None)；IPv6 带方括号与裸 IPv6 都认。"""
    hp = hp or ""
    if hp.startswith("["):
        j = hp.find("]")
        if j < 0:
            return hp, None
        h, rest = hp[1:j], hp[j + 1:]
        p = rest[1:] if rest.startswith(":") and rest[1:].isdigit() else ""
        return h, (int(p) if p else None)
    if hp.count(":") > 1:                      # 裸 IPv6（无端口）
        return hp, None
    h, sep, p = hp.rpartition(":")
    if sep and p.isdigit():
        return h, int(p)
    return hp, None


SCHEME_RE = re.compile(r"^([A-Za-z][A-Za-z0-9+.\-]*)://(.*)$", re.S)


def parse_link(line):
    s = (line or "").strip()
    m = SCHEME_RE.match(s)
    if not m:
        return None
    scheme, rest = m.group(1), m.group(2)
    body = rest.split("#", 1)[0]
    frag = rest[len(body):]
    if scheme.lower() == "vmess":
        try:
            obj = json.loads(b64_decode_tolerant(body))
        except (ValueError, UnicodeDecodeError):
            return None
        if not isinstance(obj, dict):
            return None
        return {"kind": "vmess", "scheme": scheme, "obj": obj, "frag": frag}
    base, qsep, query = body.partition("?")
    at = base.rfind("@")
    if at < 0:
        return None
    return {"kind": "uri", "scheme": scheme, "userinfo": base[:at + 1],
            "hostport": base[at + 1:], "query": query, "qsep": qsep, "frag": frag}


def link_parts(line):
    """→ (host, port, sni)，供旧值嗅探与读回校验。"""
    info = parse_link(line)
    if not info:
        return None, None, None
    if info["kind"] == "vmess":
        obj = info["obj"]
        return (obj.get("add") or None, port_val(obj.get("port")),
                obj.get("sni") or None)
    host, port = split_hostport(info["hostport"])
    sni = None
    for part in (info["query"] or "").split("&"):
        k, _, v = part.partition("=")
        if k.lower() in ("sni", "peer", "servername", "server_name") and v:
            sni = v
            break
    return host or None, port, sni


# ------------------------------------------------------------------ 读旧端点
Y_SERVER = re.compile(r"^(\s*)(server):\s*(\S+)\s*$")
Y_PORT = re.compile(r"^(\s*)port:\s*(\d+)\s*$")
Y_SNI = re.compile(r"^(\s*)(servername|sni):\s*(\S*)\s*$")
Y_HOST = re.compile(r"^(\s*)([Hh]ost):\s*(\S+)\s*$")


def _unquote(v):
    v = (v or "").strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
        return v[1:-1], v[0]
    return v, ""


def sniff_share_meta(text):
    doc = json.loads(text)
    if not isinstance(doc, dict):
        return None, None, None
    host = doc.get("host") if isinstance(doc.get("host"), str) else None
    return host or None, port_val(doc.get("port")), (doc.get("sni") or None)


def sniff_client_json(text, tag=None):
    doc = json.loads(text)
    host = port = sni = None
    obs = doc.get("outbounds") if isinstance(doc, dict) else None
    if not isinstance(obs, list):
        obs = [doc] if isinstance(doc, dict) else []
    for ob in obs:
        if not isinstance(ob, dict):
            continue
        if tag is not None and str(ob.get("tag") or "") != tag:
            continue
        st = ob.get("settings")
        if isinstance(st, dict):
            for key in ("vnext", "servers"):
                for v in st.get(key) or []:
                    if not isinstance(v, dict):
                        continue
                    if host is None and isinstance(v.get("address"), str):
                        host = v["address"]
                    if port is None:
                        port = port_val(v.get("port"))
        if host is None and isinstance(ob.get("server"), str):
            host = ob["server"]
        if port is None and "server_port" in ob:
            port = port_val(ob.get("server_port"))
        ss = ob.get("streamSettings")
        if isinstance(ss, dict):
            tl = ss.get("tlsSettings")
            if sni is None and isinstance(tl, dict) and isinstance(tl.get("serverName"), str):
                sni = tl["serverName"]
        tl2 = ob.get("tls")
        if isinstance(tl2, dict):
            if sni is None and isinstance(tl2.get("server_name"), str):
                sni = tl2["server_name"]
        tr = ob.get("transport")
        if sni is None and isinstance(tr, dict) and isinstance(tr.get("headers"), dict):
            hd = tr["headers"]
            for hk in hd:
                if str(hk).lower() == "host" and isinstance(hd[hk], str):
                    sni = hd[hk]
    return host, port, sni


def sniff_client_yaml(text, tag=None):
    host = port = sni = None
    inblk = tag is None
    base_indent = None
    name_re = re.compile(r"^(\s*)-\s+name:\s*(.+?)\s*$")
    plain_name_re = re.compile(r"^(\s*)name:\s*(.+?)\s*$")
    for line in text.splitlines():
        raw = line.rstrip("\r\n")
        if tag is not None:
            m = name_re.match(raw) or plain_name_re.match(raw)
            if m:
                base_indent = len(m.group(1))
                inblk = tag in m.group(2)
                continue
            if not inblk:
                continue
            if raw.strip():
                lead = len(raw) - len(raw.lstrip())
                if base_indent is not None and lead <= base_indent \
                        and not raw.lstrip().startswith("-"):
                    inblk = False
                    continue
        m = Y_SERVER.match(raw)
        if m and host is None:
            host = _unquote(m.group(3))[0] or None
            continue
        m = Y_PORT.match(raw)
        if m and port is None:
            port = int(m.group(2))
            continue
        m = Y_SNI.match(raw)
        if m and sni is None:
            sni = _unquote(m.group(3))[0] or None
            continue
    return host, port, sni


def sniff_link(text, tag=None):
    for line in text.splitlines():
        if tag is not None and tag not in line:
            continue
        h, p, s = link_parts(line)
        if h:
            return h, p, s
    return None, None, None


def sniff(kind, text, tag=None):
    try:
        if kind == "share_meta":
            return sniff_share_meta(text)
        if kind in ("client_json", "agg_json"):
            return sniff_client_json(text, tag)
        if kind in ("client_yaml", "agg_yaml"):
            return sniff_client_yaml(text, tag)
        if kind in ("link", "agg_link"):
            return sniff_link(text, tag)
    except Exception:                       # noqa: BLE001  产物坏 → 当作嗅不到
        return None, None, None
    return None, None, None


# ------------------------------------------------------------------ 改写：链接
def _hostport_str(host, port, had_port):
    h = "[%s]" % host if ":" in host else host
    if port is None:
        return h
    if not had_port and port == 443:
        return h                           # 原本没写端口且默认 443 → 不硬加
    return "%s:%d" % (h, port)


def patch_link(text, follow, tag=None):
    out = []
    ch = False
    for line in text.splitlines(keepends=True):
        if tag is not None and tag not in line:
            out.append(line)
            continue
        nl = "\n" if line.endswith("\n") else ""
        info = parse_link(line)
        if not info:
            out.append(line)
            continue
        if info["kind"] == "vmess":
            obj = info["obj"]
            if obj.get("add") != SERVER:
                obj["add"] = SERVER
                ch = True
            if "port" in obj and port_val(obj.get("port")) != PORT:
                obj["port"] = PORT if isinstance(obj.get("port"), int) else str(PORT)
                ch = True
            if isinstance(obj.get("sni"), str) and obj.get("sni") and obj["sni"] != SNI:
                obj["sni"] = SNI
                ch = True
            if isinstance(obj.get("host"), str) and obj["host"] in follow \
                    and obj["host"] != SERVER:
                obj["host"] = SERVER
                ch = True
            enc = base64.b64encode(
                json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
            ).decode("ascii")
            out.append("vmess://" + enc + info["frag"] + nl)
            continue
        host, port = split_hostport(info["hostport"])
        hp_new = _hostport_str(SERVER, PORT, port is not None)
        parts = []
        for part in (info["query"] or "").split("&"):
            k, sep, v = part.partition("=")
            kl = k.lower()
            if kl in ("sni", "peer", "servername", "server_name"):
                if v != SNI:
                    v = SNI
            elif kl == "host":
                if v in follow and v != SERVER:
                    v = SERVER
            parts.append(k + sep + v)
        query_new = "&".join(parts)
        qstr = ("?" + query_new) if info["qsep"] else ""
        newline = "%s://%s%s%s%s%s" % (info["scheme"], info["userinfo"], hp_new,
                                       qstr, info["frag"], nl)
        if newline != line:
            ch = True
        out.append(newline)
    return "".join(out), ch


# ------------------------------------------------------------------ 改写：JSON
def patch_share_meta(text, follow, tag=None):
    doc = json.loads(text)
    if not isinstance(doc, dict):
        return None, False
    ch = False
    if doc.get("host") != SERVER:
        doc["host"] = SERVER
        ch = True
    if port_val(doc.get("port")) != PORT:
        doc["port"] = PORT
        ch = True
    if doc.get("sni") != SNI:
        doc["sni"] = SNI
        ch = True
    # host_header 只在"跟着旧端点走"时改；故意写成别的域名的 Host 头不动。
    v = doc.get("host_header")
    if isinstance(v, str) and v in follow and v != SERVER:
        doc["host_header"] = SERVER
        ch = True
    for k in ("dl_sni", "dl_port", "dl_address", "dl_host"):
        if k in doc:
            NOTES.append("%s 字段（上下行分离的下行腿）按设计保持不变" % k)
    return json.dumps(doc, ensure_ascii=False, indent=indent_of(text, 2)) + "\n", ch


def patch_client_json_xray(text, follow, tag=None):
    doc = json.loads(text)
    ch = False
    obs = doc.get("outbounds") if isinstance(doc, dict) else None
    if not isinstance(obs, list):
        obs = [doc] if isinstance(doc, dict) else []
    for ob in obs:
        if not isinstance(ob, dict):
            continue
        st = ob.get("settings")
        if isinstance(st, dict):
            for key in ("vnext", "servers"):
                for v in st.get(key) or []:
                    if not isinstance(v, dict):
                        continue
                    if v.get("address") != SERVER:
                        v["address"] = SERVER
                        ch = True
                    if "port" in v and port_val(v.get("port")) != PORT:
                        v["port"] = PORT
                        ch = True
        ss = ob.get("streamSettings")
        if isinstance(ss, dict):
            tl = ss.get("tlsSettings")
            if isinstance(tl, dict) and "serverName" in tl and tl.get("serverName") != SNI:
                tl["serverName"] = SNI
                ch = True
            for nkey in ("wsSettings", "httpSettings", "xhttpSettings", "h2Settings"):
                blk = ss.get(nkey)
                if not isinstance(blk, dict):
                    continue
                if isinstance(blk.get("host"), str) and blk["host"] in follow \
                        and blk["host"] != SERVER:
                    blk["host"] = SERVER
                    ch = True
                hd = blk.get("headers")
                if isinstance(hd, dict):
                    for hk in list(hd):
                        if str(hk).lower() == "host" and isinstance(hd[hk], str) \
                                and hd[hk] in follow and hd[hk] != SERVER:
                            hd[hk] = SERVER
                            ch = True
    # realitySettings 一个字都不碰：那里的 serverName 是伪装站握手目标。
    return json.dumps(doc, ensure_ascii=False, indent=indent_of(text)) + "\n", ch


def patch_client_json_sb(text, follow, tag=None):
    doc = json.loads(text)
    ch = False
    obs = doc.get("outbounds") if isinstance(doc, dict) else None
    for ob in obs or []:
        if not isinstance(ob, dict):
            continue
        if tag is not None and str(ob.get("tag") or "") != tag:
            continue
        if isinstance(ob.get("server"), str) and ob["server"] != SERVER:
            ob["server"] = SERVER
            ch = True
        if "server_port" in ob and port_val(ob.get("server_port")) != PORT:
            ob["server_port"] = PORT
            ch = True
        tls = ob.get("tls")
        if isinstance(tls, dict):
            if isinstance(tls.get("server_name"), str) and tls["server_name"] != SNI:
                tls["server_name"] = SNI
                ch = True
            # reality 已在节点层拒掉；这里再兜一层，绝不动 handshake。
        tr = ob.get("transport")
        if isinstance(tr, dict):
            hd = tr.get("headers")
            if isinstance(hd, dict):
                for hk in list(hd):
                    if str(hk).lower() == "host" and isinstance(hd[hk], str) \
                            and hd[hk] in follow and hd[hk] != SERVER:
                        hd[hk] = SERVER
                        ch = True
            if isinstance(tr.get("host"), str) and tr["host"] in follow \
                    and tr["host"] != SERVER:
                tr["host"] = SERVER
                ch = True
    return json.dumps(doc, ensure_ascii=False, indent=indent_of(text)) + "\n", ch


# ------------------------------------------------------------------ 改写：YAML
def _patch_yaml_lines(lines, follow, i0=None):
    ch = False
    for i, line in enumerate(lines):
        if i0 is not None and i < i0:
            continue
        raw = line.rstrip("\r\n")
        m = Y_SERVER.match(raw)
        if m:
            val, q = _unquote(m.group(3))
            if val != SERVER:
                lines[i] = "%s%s: %s%s%s\n" % (m.group(1), m.group(2), q, SERVER, q)
                ch = True
            continue
        m = Y_PORT.match(raw)
        if m:
            if int(m.group(2)) != PORT:
                lines[i] = "%sport: %d\n" % (m.group(1), PORT)
                ch = True
            continue
        m = Y_SNI.match(raw)
        if m:
            val, q = _unquote(m.group(3))
            if val != SNI:
                lines[i] = "%s%s: %s%s%s\n" % (m.group(1), m.group(2), q, SNI, q)
                ch = True
            continue
        m = Y_HOST.match(raw)
        if m:
            val, q = _unquote(m.group(3))
            if val in follow and val != SERVER:
                lines[i] = "%s%s: %s%s%s\n" % (m.group(1), m.group(2), q, SERVER, q)
                ch = True
    return ch


def patch_client_yaml(text, follow, tag=None):
    """单节点 mihomo YAML：整个文件只有自己一个 proxy，直接全量改。"""
    if tag is None:
        lines = text.splitlines(keepends=True)
        ch = _patch_yaml_lines(lines, follow)
        return "".join(lines), ch
    # 合并 YAML：只改 name 里含 tag 的那个 proxy 块
    lines = text.splitlines(keepends=True)
    ch = False
    name_re = re.compile(r"^(\s*)-\s+name:\s*(.+?)\s*$")
    plain_name_re = re.compile(r"^(\s*)name:\s*(.+?)\s*$")
    inblk = False
    base_indent = None
    i = 0
    while i < len(lines):
        raw = lines[i].rstrip("\r\n")
        m = name_re.match(raw) or plain_name_re.match(raw)
        if m:
            base_indent = len(m.group(1))
            inblk = tag in m.group(2)
            i += 1
            continue
        if not inblk:
            i += 1
            continue
        if raw.strip():
            lead = len(raw) - len(raw.lstrip())
            if base_indent is not None and lead <= base_indent \
                    and not raw.lstrip().startswith("-"):
                inblk = False
                i += 1
                continue
        sub = [lines[i]]
        if _patch_yaml_lines(sub, follow):
            lines[i] = sub[0]
            ch = True
        i += 1
    return "".join(lines), ch


PATCHERS = {
    "share_meta": patch_share_meta,
    "client_json": None,        # 按内核在下面钉死（xray 形态 / sing-box 形态）
    "client_yaml": patch_client_yaml,
    "link": patch_link,
    "agg_json": patch_client_json_sb,
    "agg_yaml": patch_client_yaml,
    "agg_link": patch_link,
}
PATCHERS["client_json"] = patch_client_json_xray if KERNEL == "xray" else patch_client_json_sb

CATEGORY = {
    "share_meta": "share_meta",
    "client_json": "client_config",
    "client_yaml": "client_config",
    "agg_json": "client_config",
    "agg_yaml": "client_config",
    "link": "share_link",
    "agg_link": "share_link",
}
CAT_ORDER = ["client_config", "share_link", "share_meta"]


# ------------------------------------------------------------------ 备份 / 写盘
def backup(path):
    bak = "%s.bak-%s" % (path, TS)
    if not os.path.exists(bak):
        shutil.copy2(path, bak)
    return bak


def write(path, text):
    tmp = "%s.setep.tmp" % path
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(text)
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, path)


def restore(path, bak):
    try:
        shutil.copy2(bak, path)
        return True
    except OSError:
        return False


# ================================================================== 主流程
def main():
    global PORT
    frag = fragment_path(NAME)
    if not frag:
        names = list_nodes()
        done("not_found",
             "找不到节点 %s（%s 下没有同名片段）" % (NAME, CONF),
             {"kernel": KERNEL, "name": NAME, "searched": os.path.abspath(CONF),
              "available": names[:200], "available_count": len(names)})

    info = fragment_info(frag, NAME)          # 可能直接 done(unsupported/internal)
    protocol = info.get("protocol") or ""
    cfg = os.path.abspath(frag)

    arts = artifacts(NAME)
    if not arts:
        done("unsupported",
             "节点 %s 没有可回写的客户端产物（%s 下没有它的分享链接 / 客户端配置 / 分享元数据）"
             % (NAME, OUT),
             {"kernel": KERNEL, "node": NAME, "config": cfg, "protocol": protocol,
              "reason": "这个节点没有可回写的客户端产物"})

    # ---- ① 全部读进来；读不了就一个字节都不写
    texts = {}
    for kind, path, tag in arts:
        try:
            texts[path] = read(path)
        except OSError as e:
            done("internal", "客户端产物读不出来: %s" % e,
                 {"kernel": KERNEL, "node": NAME, "file": os.path.abspath(path)})

    # ---- ② 嗅旧端点（只信单节点产物；聚合文件里别的节点不能当成本节点的旧值）
    for kind, path, tag in arts:
        if kind.startswith("agg_"):
            continue
        h, p, s = sniff(kind, texts[path])
        if OLD["host"] is None and h:
            OLD["host"] = h
        if OLD["port"] is None and p:
            OLD["port"] = p
        if OLD["sni"] is None and s:
            OLD["sni"] = s
    if WANT_PORT == 0:
        PORT = OLD["port"] or 443
    if not OLD["host"] and OLD["port"] is None:
        done("unsupported",
             "节点 %s 的客户端产物里没有任何可回写的地址字段（server/port/sni）" % NAME,
             {"kernel": KERNEL, "node": NAME, "config": cfg, "protocol": protocol,
              "reason": "这个节点没有可回写的客户端产物"})
    FOLLOW.update(x for x in (OLD["host"], OLD["sni"], SERVER) if x)

    # ---- ③ 演练：解析不了的产品直接报 INTERNAL，不动任何文件
    planned = []
    for kind, path, tag in arts:
        fn = PATCHERS[kind]
        try:
            new, ch = fn(texts[path], FOLLOW, tag)
        except Exception as e:                 # noqa: BLE001
            done("internal", "客户端产物格式异常，拒绝改写: %s (%s)"
                 % (os.path.basename(path), e),
                 {"kernel": KERNEL, "node": NAME, "file": os.path.abspath(path)})
        if new is None:
            done("internal", "客户端产物格式异常，拒绝改写: %s" % os.path.basename(path),
                 {"kernel": KERNEL, "node": NAME, "file": os.path.abspath(path)})
        if ch:
            planned.append((kind, path, tag, new))

    if not planned:
        done("ok", "endpoint already set", {
            "kernel": KERNEL, "node": NAME, "server": SERVER, "sni": SNI,
            "port": PORT, "changed": False, "updated": [], "files": [],
            "backups": [], "config": cfg, "protocol": protocol,
            "notes": NOTES[:8] + ["新值与产物里的旧值一致，未写任何文件"],
        })

    # ---- ④ 备份 + 写 + 读回校验（失败整体还原）
    written = []
    for kind, path, tag, new in planned:
        try:
            bak = backup(path)
            write(path, new)
        except OSError as e:
            for p2, b2 in written:
                restore(p2, b2)
            done("internal", "写盘失败，已还原: %s (%s)" % (os.path.basename(path), e),
                 {"kernel": KERNEL, "node": NAME, "file": os.path.abspath(path)})
        written.append((path, bak))

    bad = []
    for kind, path, tag, _ in planned:
        try:
            cur = read(path)
            new2, ch2 = PATCHERS[kind](cur, FOLLOW, tag)
        except Exception as e:                 # noqa: BLE001
            bad.append("%s: 读回失败 %s" % (os.path.basename(path), e))
            continue
        if ch2:
            bad.append("%s: 读回后仍与目标值不一致" % os.path.basename(path))
            continue
        h, p, s = sniff(kind, cur, tag)
        if h != SERVER:
            bad.append("%s: 读回的 server=%r（期望 %r）" % (os.path.basename(path), h, SERVER))
        elif p is None and PORT != 443:
            bad.append("%s: 读不回端口（期望 %d）" % (os.path.basename(path), PORT))
        elif p is not None and p != PORT:
            bad.append("%s: 读回的 port=%r（期望 %d）" % (os.path.basename(path), p, PORT))
        elif s is not None and s != SNI:
            bad.append("%s: 读回的 sni=%r（期望 %r）" % (os.path.basename(path), s, SNI))
    if bad:
        for path, bak in written:
            restore(path, bak)
        done("internal", "读回校验失败，已按备份还原: " + "；".join(bad[:3]),
             {"kernel": KERNEL, "node": NAME, "errors": bad[:10],
              "restored": [os.path.abspath(p) for p, _ in written]})

    cats = []
    for c in CAT_ORDER:
        if any(CATEGORY[k] == c for k, _, _, _ in planned):
            cats.append(c)
    done("ok", "endpoint updated", {
        "kernel": KERNEL, "node": NAME, "server": SERVER, "sni": SNI,
        "port": PORT, "changed": True, "updated": cats,
        "files": [os.path.abspath(p) for _, p, _, _ in planned],
        "backups": [b for _, b in written],
        "config": cfg, "protocol": protocol, "notes": NOTES[:8],
    })


if __name__ == "__main__":
    main()
PY
)
  case "$st" in
    ok)          emit "$data" "${msg:-endpoint updated}" ;;
    unsupported) JSON=1; _json_fail UNSUPPORTED "$msg" "$data" 3 ;;
    not_found)   JSON=1; _json_fail NOT_FOUND "$msg" "$data" 4 ;;
    invalid)     JSON=1; _json_fail INVALID_ARGUMENT "$msg" "$data" 2 ;;
    *)           JSON=1; _json_fail INTERNAL "${msg:-回写失败}" "${data:-null}" 1 ;;
  esac
  return 0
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
  # 实现见 _kctl_unit_path（升级要备份/还原单元文件，需要具体路径）：
  # 搜索目录只留一份，免得两处端口清单漂移。
  _kctl_unit_path "${1:-xrayls.service}" >/dev/null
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

# =============================================================== server node schema
# `kctl.sh server node schema --proto <id> [--json]`
#
# 契约: handoff/design-2026-12-09/NODE-SCHEMA-CONTRACT.md (A)
#       + CUSTOM-NODE-DESIGN.md §4.2/§4.3
#
# 只读、无副作用、不需要 root、不碰任何服务。
#
# ★ 字段的**真源是内核自己**, 这里只做"结构化导出", 不另立第二份:
#     · 旗标清单  = conf/mknode.sh mk_arg_usage() (--help 的原文)
#     · 预置/枚举 = conf/lib/preset.sh 的 X_PRESETS, 一律用 x_preset_count /
#                   x_preset_field / _p_tier_of / x_preset_default_list **现算**
#                   (禁止手抄 30 行 —— 表会随内核升级增删, 抄一份就是等着漂移)
#   本文件里唯一的"字面枚举"是 mknode 自己那几个 case 白名单与 SS 加密方式
#   (没有函数可调), 出处写在 data.meta.literal_sources 里。

# 预置表的**唯一读出口**(schema 与 create 共用)。输出 TSV:
#   PROTOCOLS <空格分隔>                        x_preset_protocols
#   TRANSPORTS / SECURITY / REALITY_TRANSPORTS  _P_* 白名单变量
#   TIERDEFAULT <空格分隔档位>                  _P_TIER_DEFAULT（默认全协议取哪几档）
#   TIER   <协议:序号> <档位>                   _P_TIERS_table 整张（不抄内容）
#   COUNT  <n>                                  x_preset_count
#   ROW    <预置行原文>                         X_PRESETS 里属于该协议的行
#
# ★ 行内列**不在 shell 里切**：列分隔符是 `|`，而预置行尾可能没有第 6 列 ——
#   bash 的 read 会丢末尾空字段（preset.sh 文件头写明了这个坑），所以切列
#   交给消费方 python 的 split("|")（与 `cut -d'|' -fN` 同语义：空列保留，
#   缺列按空串）。这里只 printf 原文，不逐格 fork cut/awk —— 实测本机
#   一次 fork+exec ≈ 14ms，60 次 cut 就把 schema 拖到秒级。
# 用独立 `bash -s` 执行: 不在 kctl.sh 的命名空间里 source 预置表 —— 它定义
# X_PRESETS 与一堆 x_*/_p_* 函数, 混进适配层就等于在适配层又存了一份状态。
_kctl_preset_spec() { # <preset.sh> <proto>
  local ps="$1" p="$2"
  [[ -r "$ps" ]] || return 3
  bash -s "$ps" "$p" <<'EOS'
set -u
. "$1" 2>/dev/null || exit 3
proto="$2"
printf 'PROTOCOLS\t%s\n' "$(x_preset_protocols | paste -sd' ' -)"
printf 'TRANSPORTS\t%s\n' "${_P_TRANSPORTS:-}"
printf 'SECURITY\t%s\n' "${_P_SECURITY:-}"
printf 'REALITY_TRANSPORTS\t%s\n' "${_P_REALITY_TRANSPORTS:-}"
printf 'TIERDEFAULT\t%s\n' "${_P_TIER_DEFAULT:-}"
while IFS=' ' read -r _k _v; do
  [[ -n "${_k:-}" ]] && printf 'TIER\t%s\t%s\n' "$_k" "${_v:-}"
done < <(_P_TIERS_table)
[[ -n "$proto" ]] || exit 0
printf 'COUNT\t%s\n' "$(x_preset_count "$proto" 2>/dev/null)"
for _row in "${X_PRESETS[@]}"; do
  [[ "${_row%%|*}" == "$proto" ]] || continue
  printf 'ROW\t%s\n' "$_row"
done
EOS
}

# 取预置的第 N 行 → "transport<TAB>security<TAB>enh"（第 2/3/6 列）。
#
# ---- 回落的数组归一（kctl 侧只做**形状搬运**，不重写生成逻辑） --------------
#
# 契约 R2-3 §3.2：数组顺序**原样**写进配置（注意内核是按 (name,alpn,path) 精确
# 匹配、不是按顺序 —— 见 docs/PCC-INTEGRATION.md §12.5）；老字段 fallback_dest /
# fallback_xver **等价追加到数组末尾**（不覆盖）。
#
# 为什么在 kctl 侧也做一次"追加"而不是把两个环境变量都丢给生成器：
#   MK_FALLBACK_PORT 在 mknode 里要过那道"目标端口没人听就再确认一次"的守卫，
#   非交互下那个 read 直接 EOF → 回落被**静默丢弃**（退出码仍是 0）。数组通道
#   不想要这种行为，所以老字段在这一侧就并进数组，只发 MK_FALLBACKS 一个变量。
#   ★ 归一后的形状与 conf/lib/node_build.py:_fb_legacy() 逐字节一致
#     （{"dest": 端口int 或 字符串, "xver": 0}），不会出现"回执与配置不同"。
_kctl_fb_merge() { # <数组JSON> <老字段dest 或空> <老字段xver>
  python3 -c '
import json, sys
arr = json.loads(sys.argv[1] or "[]")
if not isinstance(arr, list):
    sys.exit(2)
d = (sys.argv[2] or "").strip()
if d:
    try:
        x = int(sys.argv[3] or 0)
    except (TypeError, ValueError):
        x = 0
    arr.append({"dest": int(d) if d.isdigit() else d, "xver": x})
print(json.dumps(arr, ensure_ascii=False, separators=(",", ":")))' "$1" "${2:-}" "${3:-0}"
}

# ★ 为什么需要它: 「回落能不能用」取决于**预置派生出来的 security**（TLS-only），
#   而 security 是只读派生字段、不接受调用方直传 —— 所以 create 必须在调
#   mknode **之前**把预置行切出来自己判，等到内核报错就已经晚了一步。
#   切列口径与上面 schema 的 row_cols 一致（split("|")，缺列按空串）。
_kctl_preset_cols() { # <spec> <预置序号> -> transport\tsecurity\tenh
  local spec="${1:-}" idx="${2:-1}" _k _v _r _i=0
  [[ "$idx" =~ ^[0-9]+$ ]] || return 1
  while IFS=$'\t' read -r _k _v; do
    [[ "$_k" == "ROW" ]] || continue
    _i=$((_i + 1))
    [[ "$_i" == "$idx" ]] || continue
    _r="${_v#*|}"
    local tr="${_r%%|*}"; _r="${_r#*|}"
    local sec="${_r%%|*}"; _r="${_r#*|}"
    _r="${_r#*|}"; _r="${_r#*|}"
    local enh="${_r%%|*}"
    printf '%s\t%s\t%s\n' "$tr" "$sec" "$enh"
    return 0
  done <<< "$spec"
  return 1
}

# 客户端 uTLS 指纹白名单的唯一真源在 conf/lib/naming.sh。schema 现读它,
# 不在适配层再抄一份; 读不到时才回退到同表的字面量。
_kctl_utls_table() { # <naming.sh> → "值1 值2 ...<TAB>默认值"
  local nm="${1:-}"
  [[ -r "$nm" ]] || return 1
  bash -c 'source "$1" 2>/dev/null || exit 1
printf "%s\t%s" "${X_UTLS_FINGERPRINTS[*]:-chrome firefox edge safari 360 qq ios android random randomized}" "${X_DEFAULT_UTLS_FP:-chrome}"' _ "$nm"
}

cmd_server_node_schema() {
  local proto=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --proto|--protocol) _need_val "$1" "$#" "${2:-}"; proto="$2"; shift 2 ;;
      --json) JSON=1; shift ;;
      *) JSON=1; _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2 ;;
    esac
  done
  [[ -n "$proto" ]] || \
    { JSON=1; _json_fail INVALID_ARGUMENT "缺少 --proto" '{"field":"proto"}' 2; }

  local mk="$ROOT/conf/mknode.sh" ps="$ROOT/conf/lib/preset.sh"
  # 两个真源缺一就不"猜"一份字段表出来: 那样导出的枚举一定和内核对不上,
  # 而 schema 撒谎比 schema 不支持更糟 (PCC 会照着画一张假表单)。
  [[ -f "$mk" ]] || { JSON=1; _json_fail UNSUPPORTED \
    "缺少 conf/mknode.sh（服务端组件未安装？它是旗标真源）" '{"reason":"no_mknode"}' 3; }
  [[ -r "$ps" ]] || { JSON=1; _json_fail UNSUPPORTED \
    "缺少 conf/lib/preset.sh（预置表是 schema 的唯一真源）" '{"reason":"no_preset_table"}' 3; }

  local spec protos dj
  spec="$(_kctl_preset_spec "$ps" "$proto" 2>/dev/null)" || spec=""
  [[ -n "$spec" ]] || { JSON=1; _json_fail UNSUPPORTED \
    "读不出预置表: $ps" '{"reason":"preset_source_unreadable"}' 3; }
  protos="$(printf '%s\n' "$spec" | sed -n 's/^PROTOCOLS	//p')"
  if ! printf '%s\n' $protos | grep -qxF -- "$proto"; then
    dj="$(python3 -c 'import json,sys;print(json.dumps({"field":"proto","value":sys.argv[1],"allowed":sys.argv[2].split()},ensure_ascii=False))' "$proto" "$protos")"
    JSON=1; _json_fail UNSUPPORTED \
      "协议 $proto 不支持自定义建站（预置表里没有它；可用: $protos）" "$dj" 3
  fi

  local ver data utls
  ver="$(head -1 "$ROOT/VERSION" 2>/dev/null | tr -d '[:space:]')"
  utls="$(_kctl_utls_table "$ROOT/conf/lib/naming.sh" 2>/dev/null)" || utls=""
  # 字段表在 python 里拼: bash 拼 JSON 是引号地狱, 而 help 里全是中文标点。
  data="$(python3 - "$proto" "$ps" "$mk" "${ver:-unknown}" "$spec" "$utls" <<'PY'
import json, sys

proto, ps_path, mk_path, kern_ver = sys.argv[1:5]
# 数据走 argv 而不是 stdin: `python3 -` 已经把 stdin 用来读程序本身了，
# 再在程序里读 sys.stdin 只会拿到 EOF（实测：protocols/presets 静默为空）。
spec_text = sys.argv[5]
utls_arg = sys.argv[6] if len(sys.argv) > 6 else ""
_utls_parts = utls_arg.split("\t")
utls_values = (_utls_parts[0].split() if _utls_parts and _utls_parts[0].strip()
               else ["chrome", "firefox", "edge", "safari", "360", "qq",
                     "ios", "android", "random", "randomized"])
utls_default = (_utls_parts[1].strip() if len(_utls_parts) > 1
                and _utls_parts[1].strip() else "chrome")

spec = {}
rows = []
tiers = {}
for line in spec_text.splitlines():
    if not line:
        continue
    f = line.split("\t")
    if f[0] == "ROW":
        rows.append(f[1] if len(f) > 1 else "")
    elif f[0] == "TIER":
        tiers[f[1] if len(f) > 1 else ""] = f[2] if len(f) > 2 else ""
    else:
        spec[f[0]] = f[1] if len(f) > 1 else ""

# 列口径与 `cut -d'|' -fN` 一致：空列保留、缺列按空串（不顶位）。
# preset.sh 表头写明了"末尾空字段会被 read 丢掉"的坑，所以这里用 split("|")。
def row_cols(raw, n=6):
    cols = raw.split("|")
    while len(cols) < n:
        cols.append("")
    return cols


tier_default = (spec.get("TIERDEFAULT") or "").split()
presets = []
for idx, raw in enumerate(rows, start=1):
    c = row_cols(raw)
    presets.append({"id": str(idx), "transport": c[1], "security": c[2],
                    "enh": c[5], "label": c[3], "note": c[4],
                    "tier": tiers.get("%s:%d" % (proto, idx), "special")})
# 推荐档 = 档位落在 _P_TIER_DEFAULT 里的那些（与 _p_default_indexes 同一判据，
# 数据全部来自内核表：上两行刚倒出来的 TIERDEFAULT / _P_TIERS_table）。
recommended = [p["id"] for p in presets if p["tier"] in tier_default]

protos = (spec.get("PROTOCOLS") or "").split()
transports = (spec.get("TRANSPORTS") or "").split()
securities = (spec.get("SECURITY") or "").split()
reality_tr = (spec.get("REALITY_TRANSPORTS") or "").split()


def ids(pred):
    return [p["id"] for p in presets if pred(p)]


reality_ids = ids(lambda p: p["security"] == "reality")
tls_ids = ids(lambda p: p["security"] == "tls")
xhttp_ids = ids(lambda p: p["transport"] == "xhttp")
# 客户端 uTLS 指纹只对 vless/vmess/trojan 的 TLS/REALITY 有语义:
# hysteria2 的 Mihomo fingerprint 是证书 pin, 它没有 client-fingerprint。
fp_ids = (ids(lambda p: p["security"] in ("tls", "reality"))
          if proto in ("vless", "vmess", "trojan") else [])


def pick(i):
    for p in presets:
        if p["id"] == i:
            return p
    return None


# 内核的默认预置是**字面 1**（conf/mknode.sh 里 `mk_ni_preset "$proto"
# "${MK_ARG_PRESET:-1}"`），不是"推荐档里的第一个" —— 两者含义不同：
# 这里如实报 1，把推荐档另放到 presets[].recommended。
dpid = "1" if pick("1") else (presets[0]["id"] if presets else "1")
dp = pick(dpid) or {}


def flow_of(p):
    # 与 conf/mknode.sh:1547-1551 同一条规则: 只有 vless + 裸 TCP(raw/tcp) +
    # (reality 或预置第 6 列带 vision) 才补 xtls-rprx-vision。
    if not p:
        return None
    if proto == "vless" and p["transport"] in ("raw", "tcp") and \
       (p["security"] == "reality" or "vision" in p["enh"]):
        return "xtls-rprx-vision"
    return None


F = []


def fld(name, label, typ, default=None, required=False, group="basic",
        values=None, help="", advanced=False, secret=False, derived=False,
        show_if=None, value_labels=None, **extra):
    f = {"name": name, "label": label, "type": typ,
         "default": default, "required": required}
    if values is not None:
        f["values"] = values
    # value_labels（可选）= 枚举值的**显示标签**，值本身不变（提交的仍是 values
    # 里的原值）。只在 enum 上生效，不带它的枚举字段 JSON 形状与以前**逐字节
    # 一致**（向后兼容）；只保留 values 里真有的键 —— 标签表与枚举对不上时宁可
    # 让 UI 退回显示原值，也不许造出一个选不了/提交不了的下拉项。
    if value_labels and typ == "enum" and values is not None:
        _vl = {str(k): str(v) for k, v in value_labels.items()
               if str(k) in [str(x) for x in values] and str(v).strip()}
        if _vl:
            f["value_labels"] = _vl
    f["group"] = group
    if show_if:
        f["show_if"] = show_if
    if advanced:
        f["advanced"] = True
    if secret:
        f["secret"] = True
    if derived:
        f["derived"] = True
    f["help"] = help
    f.update(extra)
    F.append(f)


# ---- 协议 / 预置 ---------------------------------------------------------
fld("proto", "协议", "enum", required=True, group="basic", values=protos,
    help="建节点的协议。可选值来自 conf/lib/preset.sh 的预置表（内核唯一真源），"
         "不接受表外协议。创建后不可改。")

fld("preset", "预置档", "enum", default=dpid, group="preset",
    values=[p["id"] for p in presets],
    value_labels={p["id"]: p["label"] for p in presets},
    value_tiers={p["id"]: p["tier"] for p in presets},
    recommended=recommended,
    help="预置档 = 一次填好 transport/security/加密增强（下面的 derived 字段）。"
         "编号跳号是正常的：它就是预置序号（与命令行 `%s:4` 同一口径）。"
         "默认 1 是内核默认档，★ 推荐见 recommended。" % proto)

# ---- 由预置派生（只读） --------------------------------------------------
fld("transport", "传输", "enum", default=dp.get("transport"), group="transport",
    values=transports, derived=True,
    help="由 preset 派生（预置表第 2 列），只读。REALITY 只允许 %s —— "
         "ws/httpupgrade 属于\"校验通过但永远连不上\"，预置层就拦了。"
         % ("/".join(reality_tr) or "raw/tcp/xhttp/grpc"))

fld("security", "安全层", "enum", default=dp.get("security"), group="security",
    values=securities, derived=True,
    help="由 preset 派生（预置表第 3 列），只读。")

fld("flow", "Flow", "enum", default=flow_of(dp), group="advanced",
    values=["xtls-rprx-vision"], derived=True, advanced=True,
    help="由 preset + security 派生，只读。只有 vless 裸 TCP(raw/tcp) 且 "
         "reality 或预置带 vision 时才加 xtls-rprx-vision；null = 不加。"
         "套在 XHTTP/gRPC 上自相矛盾，内核不会加。")

fld("enh", "加密增强（预置第 6 列）", "text", default=dp.get("enh", ""),
    group="advanced", derived=True, advanced=True,
    help="预置表第 6 列的标记（mlkem / mldsa65 / vision / xhttp-auto / ech …），"
         "只读。真正的密钥在建节点那一刻由内核现生成，表里只有\"要哪一档\"——"
         "把密钥预置进表里等于让所有服务器共用同一把私钥。")

# ---- 基本 ----------------------------------------------------------------
fld("port", "监听端口", "port", group="basic",
    help="1-65535。留空 = 内核自动挑一个空闲端口（回执 used_defaults 会写 port）。"
         "已被占用 → exit 4 CONFLICT：内核不替你换端口，否则\"我让你开 30001\"和"
         "\"实际开在 3xxxx\"之间会出现一个没人知道的差。")

fld("tier", "接入方式", "enum",
    default=("loopback" if proto in ("socks", "http") else "cdn"),
    group="basic", values=["cdn", "nginx", "loopback"],
    value_labels={"cdn": "0.0.0.0（直连 / CDN 回源）",
                  "nginx": "127.0.0.1（经 nginx 转发）",
                  "loopback": "127.0.0.1（仅本机；可经 nginx 转发）"},
    help="★ 不是预置分档。cdn = Xray 监听 0.0.0.0，Cloudflare 回源到该端口；"
         "nginx = 只监听 127.0.0.1，由 nginx 统一入口转发；"
         "loopback = 只监听 127.0.0.1，**不配 nginx**（socks/http 的默认档，"
         "要公网请显式选 cdn）。取值为 mknode 的 case 白名单。"
         "☆ 下拉里显示的是**监听地址**（0.0.0.0 / 127.0.0.1），提交的值仍是 "
         "cdn / nginx / loopback —— 标签只影响显示，不改契约。")

fld("tag", "节点名", "text", group="basic",
    help="片段名/文件名。留空 = x-<协议><两位编号>-<安全>[-CDN]。"
         "-CDN 只加在真能走 Cloudflare 橙云的节点上（TLS + xhttp/ws/httpupgrade/grpc + "
         "vless/vmess/trojan）；hysteria2 / REALITY / 裸 TCP / 无加密 / Shadowsocks 不加。"
         "已存在 → exit 4；不能以 00- 开头（公共段命名空间，建出来是\"列表里看不见\"的节点）。")

# ---- 域名 / 证书 / REALITY -----------------------------------------------
fld("domain", "域名 / SNI", "domain", default="", group="security",
    show_if={"preset": tls_ids},
    help="TLS 档的域名。给了 cert 可留空（取证书 CN/SAN）；没给证书则按它自签"
         "（自签只在支持 pin 的客户端能连）。留空且算不出伪装域名 → 内核 exit 2，不会替你编一个。")

fld("dest", "REALITY 伪装目标", "domain", default="", group="security",
    show_if={"preset": reality_ids},
    help="REALITY 的 target/SNI，必须是真的在跑的 TLS 站点（建议 www.cloudflare.com）。"
         "留空 → 先取 domain，再取 install_info.env 的 dest_server；都没有 → 内核 exit 2。"
         "空 target 会让整机 confdir 起不来，所以内核绝不落空值。"
         "☆ 没标 required：这里是 OR(dest, domain, dest_server) 条件，而 required_if "
         "只能表达 AND，标成必填会挡掉合法提交。")

fld("cert", "证书文件", "path", default="", group="cert", show_if={"preset": tls_ids},
    help="真证书路径（PEM）。必须与 key 成对给出，缺一个 → exit 2（不会悄悄改自签）。"
         "留空 = 按域名自签。CDN 档 + 自签 = 回源必失败（Cloudflare 不收自签）。")

fld("key", "私钥文件", "path", default="", group="cert", advanced=True, secret=True,
    show_if={"preset": tls_ids},
    help="与 cert 配对的私钥路径。显式给了就必须配对（内核比对公钥；deploy.py 与 "
         "xray run -test 都不查这一对，只有真握手会失败）。委托给内核时留空即可。")

# ---- 客户端 uTLS 指纹 ----------------------------------------------------
# 与 conf/lib/naming.sh 的 X_UTLS_FINGERPRINTS / conf/share.sh 的同名数组同一张表
# （值来自 Sing-box 1.14.2 逐值 check 实测）。只在 vless/vmess/trojan 的
# TLS/REALITY 预置出现；hysteria2 不提供（它的 fingerprint 是证书 pin，
# Mihomo 的 hysteria2 出站没有 client-fingerprint 字段）。
if fp_ids:
    fld("fingerprint", "客户端指纹 (uTLS)", "enum", default=utls_default or "chrome",
        group="security", show_if={"preset": fp_ids}, values=utls_values,
        help="客户端 ClientHello 伪装：Mihomo YAML 写 client-fingerprint，"
             "分享链接写 fp=。只对 vless/vmess/trojan 的 TLS/REALITY 预置有意义。"
             "hysteria2 的 certificate pin 在 Mihomo 里也叫 fingerprint，但那是"
             "证书钉扎，不是客户端指纹，本字段不适用于它。")

# ---- 逐节点 Hysteria2 带宽 ----------------------------------------------
# ★ 留空 = 跟随全局 ${XRAY_BASE}/.hy2-bandwidth，再退到默认 60/200。
#   把默认值写进 default 的话，PCC 表单会把它当"已填"提交，全局覆盖文件就永远
#   轮不到 —— 所以 default 必须是空串，只有用户真的填了才写 share_meta。
if proto == "hysteria2":
    fld("upmbps", "上行带宽 (Mbps)", "text", default="", group="transport",
        help="逐节点 Brutal 上行带宽（1-100000 Mbps）。写进 share_meta，客户端 YAML 写 "
             "up: \"<值> Mbps\"，链接写 up=。留空 = 跟随全局 .hy2-bandwidth（默认 60）。")
    fld("downmbps", "下行带宽 (Mbps)", "text", default="", group="transport",
        help="逐节点 Brutal 下行带宽（1-100000 Mbps）。写进 share_meta，客户端 YAML 写 "
             "down: \"<值> Mbps\"，链接写 down=。留空 = 跟随全局 .hy2-bandwidth（默认 200）。")
    # 混淆: Xray 26.x 走 streamSettings.finalmask.udp.salamander (不是旧
    # settings.obfs)。pw 与开关必须成对; 只开不填密码会被内核接受但客户端连不上,
    # 所以这里标 required_if, mknode 也会再拦一次。
    fld("obfs", "Hysteria2 混淆", "enum", default="none", group="transport",
        values=["none", "salamander"],
        help="本次节点是否启用 salamander 混淆 (finalmask.udp)。"
             "Mihomo 侧写 obfs: salamander + obfs-password 成对字段。"
             "Xray 旧字段 settings.obfs 会被静默忽略 —— 这里走的是 finalmask。")
    fld("obfs_password", "混淆密码", "text", default="", group="transport",
        secret=True, show_if={"obfs": ["salamander"]},
        required_if={"obfs": ["salamander"]},
        help="salamander 密码；开关与密码必须成对。非交互必须显式给；"
             "交互向导里该项回车会自动生成一个强密码。")
    # 端口跳跃: 服务端是 iptables nat REDIRECT (Xray udphop 是 client only);
    # 写进 share_meta.mport, M YAML 写 ports/hop-interval, 删节点时摘规则。
    fld("mport", "UDP 端口跳跃范围", "text", default="", group="transport",
        help="例如 30000-31000。服务端会用 iptables 把该 UDP 端口段 REDIRECT 到节点端口"
             "（所以需要 iptables 权限；加不上会明确失败，不会只写一个假字段）。"
             "客户端 YAML 写 ports: <范围> + hop-interval: 10，链接写 mport=。")
    # 伪装: 内核 infra/conf/transport_method.go 的 Masquerade 支持 404/string/file/proxy。
    fld("masquerade_type", "伪装类型", "enum", default="404", group="transport",
        values=["404", "string", "file", "proxy"],
        help="非代理请求返回什么: 404=空响应(默认)；string=固定内容；file=本机目录；"
             "proxy=反代到 URL。Xray 的 settings.masquerade。")
    fld("masquerade_value", "伪装内容/目录/URL", "text", default="", group="transport",
        show_if={"masquerade_type": ["string", "file", "proxy"]},
        help="type=string 时是 content；file 时是 dir；proxy 时是 url（http/https）。"
             "404 不需要这个值。")

# ---- 回落 (fallbacks) ----------------------------------------------------
#
# ★ 内核侧**早就会**（conf/lib/node_build.py 的 _fallbacks()：按
#   opts["fallback_port"] 生成 settings.fallbacks[]，xver 默认 0）。
#   缺的只是**非交互入口** —— 以前 kctl 连键都没有，于是 PCC 批量建节点
#   和面板表单都拿不到这个能力。
# ★ 互斥三条与生成器**同源**（create 在调 mknode 之前就拦成 INVALID_ARGUMENT）：
#     ① 只在 TLS 入站上有意义（REALITY 有自己的 realitySettings.target）；
#     ② 内核只对 VLESS/Trojan 实现（_fallbacks() 里对其它协议直接抛）；
#     ③ 与 VLESS 会话加密 (decryption, ML-KEM) 内核级互斥。
#   schema 的 show_if 只能表达第 ①条的一半（TLS 档），其余由 create 报错。
# ★ fallback_name/alpn/path 三格是**占位**：生成器现在只发一条默认回落
#   （dest/xver），所以它们标 wired=false，填非空值 create 会**拒绝**而不是
#   静默丢弃（本项目最难查的缺陷就是"回执说有、配置里没有"）。
if proto in ("vless", "trojan"):
    # ★ 为什么按 **preset** 判而不是按 security: security/transport 是 derived
    #   字段，前端表单（PCC `initialValues`/`toParams`）与 PCC 后端
    #   （`effective_values`）都**不把 derived 放进联动求值** —— 写
    #   `{"security": ["tls"]}` 的结果是这几个字段**永远不显示**（用户视角：
    #   "回落那个选择根本没出现"）。preset 是内核给的普通枚举，且总有一个值，
    #   所以用 tls 档的预置 id 表（与上面的 domain/cert 同一套写法）。
    _fb_show = {"preset": tls_ids}
    # ★ 契约 R2-3 §3.3 的原文：多路回落是 type:"json" 的**数组字段**。
    #   type:"json" 是本轮新增的字段类型（PCC 侧同步支持），形状/键名钉死在
    #   §3.2，不自创：dest / name / alpn / path / xver。
    fld("fallbacks", "回落 (fallbacks)", "json", default=None,
        group="advanced", advanced=True, required=False,
        help="按 name/alpn/path 分流的回落数组；最后一条通常是不带匹配条件的"
             "默认回落。只在 TLS 入站、且 VLESS 未开会话加密时生效。")
    fld("fallback_dest", "回落目标（单条 · 老字段）", "text", default="", group="security",
        show_if=_fb_show, advanced=True, wired=True,
        help="非代理流量回落到哪：**只收本机端口** —— 纯端口 8080（等价 127.0.0.1:8080）、"
             "127.0.0.1:8080、[::1]:8080 或本机网卡地址；留空 = 不回落。"
             "★ **域名与公网 IP 一律拒绝**：dest 指向远端真站会让这台机器变成别人的免费中转。"
             "「静态目录」不需要 nginx —— PCC 内置静态服务把它跑在本机端口上（默认 127.0.0.1:18080）。"
             "★ 只对 VLESS/Trojan + TLS 入站有效，且与 ML-KEM 会话加密互斥；"
             "REALITY 用它的 target(--dest)（那是**外部真域名**，与本字段相反），两套别混用。"
             "★ 它等价于 fallbacks 数组**末尾**的一条 {\"dest\": <端口>, \"xver\": 0}；"
             "要按 SNI/ALPN/path 分流请用 fallbacks。")
    fld("fallback_name", "回落 SNI 名（已弃用）", "text", default="", group="security",
        show_if=_fb_show, wired=False,
        help="★ 不要再填：单条回落的 SNI 分流已由 fallbacks 数组每条自己的 "
             "name 键表达。填非空值 create 直接拒绝（不静默丢弃）。")
    fld("fallback_alpn", "回落 ALPN（已弃用）", "enum", default="", group="security",
        show_if=_fb_show, wired=False, values=["", "h2", "http/1.1"],
        help="★ 不要再填：ALPN 分流已由 fallbacks 数组的 alpn 键表达"
             "（只收 h2 / http/1.1）。填非空值会被拒绝。")
    fld("fallback_path", "回落 HTTP 路径（已弃用）", "path", default="", group="security",
        show_if=_fb_show, wired=False,
        help="★ 不要再填：路径分流已由 fallbacks 数组的 path 键表达"
             "（必须以 / 开头，内核只看首包 ≤55 字节，不支持 h2c）。填非空值会被拒绝。")

# ---- 凭据（按协议出现） --------------------------------------------------
if proto in ("vless", "vmess"):
    fld("uuid", "UUID", "secret", group="auth", advanced=True, secret=True,
        help="留空由内核生成（uuid4）。内核校验必须是标准 UUID。"
             "本项目不回显凭据 —— 创建后只能从客户端分享链接看，"
             "used_defaults 只报字段名不报值。")

if proto in ("trojan", "hysteria2", "shadowsocks", "socks", "http"):
    fld("password", "密码", "secret", group="auth", advanced=True, secret=True,
        help="留空由内核生成（ss/socks 按加密方式/协议定长度）。"
             "非交互默认带认证；要无认证的本地代理用 create --no-auth，"
             "回执会带 warnings（无认证暴露到公网等于开放代理）。")

if proto == "shadowsocks":
    fld("method", "SS 加密方式", "enum", default="2022-blake3-aes-128-gcm",
        group="auth", advanced=True,
        values=["2022-blake3-aes-128-gcm", "2022-blake3-aes-256-gcm",
                "aes-128-gcm", "aes-256-gcm", "chacha20-ietf-poly1305"],
        help="SS2022 三种 + 通用两种（mknode 的 ui_pick 行）。密码长度随之而定："
             "128 → 16 字节原文，256/chacha → 32 字节 —— 长度不对内核报 illegal base64，"
             "从字面完全看不出是这里。")

if proto in ("socks", "http"):
    fld("user", "认证用户名", "text", group="auth", advanced=True,
        help="留空由内核生成。只给用户名不给密码 = 建出\"认证表为空\"的节点："
             "谁认证都失败，而 xray run -test 完全放行（审计 X-05）。")

# ---- 传输开关 / 高级 -----------------------------------------------------
fld("xhttp_mode", "XHTTP 模式", "enum", group="transport",
    values=["stream-up", "packet-up", "stream-one", "auto"],
    show_if={"preset": xhttp_ids},
    help="留空 = reality→stream-up，其余 auto。REALITY 下 auto 会退化成 stream-one"
         "（合流）；要上下行真正分离必须显式选 stream-up。")

fld("ech", "ECH", "enum", default="off", group="advanced", advanced=True,
    values=["on", "off"], show_if={"tier": ["cdn"]},
    help="ECH（ClientHello 加密）：走橙云时不开，真实 SNI 会外泄。默认 off；"
         "预置自带 ech（如 ⑤）时内核强制 on。--ech 还接受 1/0/yes/no。")

fld("reality_key", "REALITY 私钥", "secret", group="advanced", advanced=True, secret=True,
    show_if={"preset": reality_ids},
    help="留空 = 内核用 xray x25519 现生成（推荐）。显式给必须与 reality_pub 成对且配对；"
         "不配对时配置校验全过，只有真握手失败。")

fld("reality_pub", "REALITY 公钥", "secret", group="advanced", advanced=True, secret=True,
    show_if={"preset": reality_ids},
    help="分享链接要用。留空由内核生成；公钥与私钥不配对时客户端会静默丢弃节点。")

writeable = [f["name"] for f in F if not f.get("derived")]
derived = [f["name"] for f in F if f.get("derived")]

presets_out = []
for p in presets:
    presets_out.append({
        "id": p["id"], "label": p["label"], "note": p["note"],
        "tier": p["tier"], "recommended": p["id"] in recommended,
        "params": {"transport": p["transport"], "security": p["security"],
                   "enh": p["enh"], "flow": flow_of(p)},
        "requires": (["dest"] if p["security"] == "reality"
                     else (["domain"] if p["security"] == "tls" else [])),
    })

data = {
    "kernel": "xray",
    "proto": proto,
    "protocol_label": proto.upper(),
    "protocols": protos,
    "presets": presets_out,
    "derived_enums": {"transport": transports, "security": securities,
                      "reality_transports": reality_tr,
                      "tier_access": ["cdn", "nginx", "loopback"],
                      "xhttp_mode": ["stream-up", "packet-up", "stream-one", "auto"]},
    "fields": F,
    "meta": {
        "schema": 1,
        "source": "conf/mknode.sh mk_arg_usage()（旗标原文）+ "
                  "conf/lib/preset.sh:X_PRESETS",
        "preset_source": "x_preset_count / x_preset_field / _p_tier_of / "
                         "x_preset_default_list 现算（本层不留第二份表）",
        "field_count": len(F),
        "writeable": writeable,
        "derived": derived,
        "excluded_flags": [
            {"flag": "--json", "reason": "传输层开关（stdout 只留一行 JSON），不是节点字段"},
            {"flag": "--yes", "reason": "非交互确认位，内核侧等价常开"},
            {"flag": "-h/--help", "reason": "帮助输出，不是节点字段"},
        ],
        "literal_sources": [
            "tier(access): conf/mknode.sh 的 case cdn|nginx|loopback",
            "xhttp_mode: conf/mknode.sh 的 case stream-up|packet-up|stream-one|auto",
            "ech: conf/mknode.sh 的 case on|off|1|0|yes|no",
            "method: conf/mknode.sh 的 ui_pick 行（SS 加密方式）",
        ],
        "notes": [
            "--tier 是**接入方式**(cdn|nginx|loopback)；presets[].tier 是**预置分档**"
            "(core|cdn|compat|special) —— 同名不同义，别混。socks/http 的默认"
            "接入方式是 loopback（只听 127.0.0.1），要公网必须显式选 cdn。",
            "fields[].value_labels（可选，只出现在 enum 上）是给 UI 的**显示标签**："
            "提交时仍然传 values 里的原值（如 tier 的 cdn / nginx / loopback，不许传标签文本）。"
            "不带它的枚举字段形状与以前完全一致，读不到就按原值显示。",
            "derived 字段（transport/security/flow/enh）只读；create --params 传它们会 "
            "INVALID_ARGUMENT(2)：手改它们等于绕过预置表的组合白名单。",
            "default=null 表示\"内核自动\"（端口/凭据/节点名）：UI 显示 <自动>，不要提交。",
            "secret=true 的字段不回显：创建后只能从分享链接看，used_defaults 只报字段名。",
            "未给 dest/domain 时内核还会尝试 install_info.env 的 dest_server；"
            "所以 schema 不把 dest 标成 required（required_if 的 AND 语法表达不了这个 OR）。",
            "★ dest/sni 只是 REALITY 的**伪装目标**（借证书的第三方站点），"
            "它**永远不会**被当成节点的对外地址；对外地址取本机地址"
            "（XRAY_PUBLIC_IP / install_info.env 的 link_ip / 网卡探测），取不到则建节点失败。",
            "★ REALITY 的 shortId：单用户节点由内核留空（shortIds: [\"\"]）。"
            "xray 允许空串（hex 解码成全零 sid，仍校验 REALITY 公钥），"
            "但空 sid 只适用于单用户/单客户端 —— 多用户区分要用非空 8 位十六进制。"
            "创建回执的 data.short_id 会如实回显，为空时 data.notes 里带这条限制。",
            "★ 客户端 uTLS 指纹 fingerprint 只在 vless/vmess/trojan 的 TLS/REALITY 预置出现；"
            "hysteria2 不提供（Mihomo hysteria2.go 没有 client-fingerprint，它的 fingerprint 是证书 pin）。",
            "★ hysteria2 的 upmbps/downmbps 是逐节点带宽，留空跟随全局 .hy2-bandwidth（默认 60/200）；"
            "用户显式填的值写进 share_meta 并优先于全局文件（不再静默被覆盖）。",
            "★ hysteria2 的 obfs=salamander 走 streamSettings.finalmask.udp（不是旧 settings.obfs）；"
            "obfs_password 必填且与开关成对。mport 会真的加 iptables REDIRECT 规则，加不上则建节点失败。",
            "★ hysteria2 的 masquerade_type/value 写 settings.masquerade；404=默认空响应。"
            "domain/SNI 仍由 domain 字段给（hy2 TLS 预置可见）。",
            "★ 回落 (fallbacks) 只有 vless/trojan 有（schema 别的协议里干脆没有这几个键）。"
            "fallbacks 是**数组**（type=json）：每条 {dest,name,alpn,path,xver}，"
            "数组顺序原样写进 settings.fallbacks（★ 内核按 (name,alpn,path) 精确匹配，"
            "不是按顺序）；dest 只收本机"
            "（纯端口 / host:port / unix 路径 / @abstract），name=SNI、alpn 只收 h2|http/1.1、"
            "path 必须以 / 开头。通道是 MK_FALLBACKS（环境变量，mknode 的 argv 前端没有 --fallback*）。",
            "fallback_dest 是**老的单条回落**，等价于 fallbacks 数组末尾追加一条 "
            "{dest,xver}（不覆盖）；两者同时给 = 数组 + 末尾追加，回执 data.fallbacks_source "
            "说明来源。不满足 TLS-only / VLESS·Trojan-only → INVALID_ARGUMENT(2)，"
            "data.field=fallbacks（老通道是 fallback_dest）。",
            "★ 与 ML-KEM decryption 的内核级互斥**不**是 exit 2：按契约 R2-3 §3.2 落成"
            "「不写 fallbacks + 回执 data.warnings + data.fallbacks.applied=0」，"
            "不许只在 stderr 里悄悄降级。",
            "fallback_name / fallback_alpn / fallback_path 已弃用（wired=false）："
            "分流请写 fallbacks 数组里每条自己的键，填非空值 create 直接拒绝（不静默丢弃）。",
        ],
        # 机器可读的两条口径（UI/PCC 不用再解析中文 notes）
        "share_host_policy": {
            "field": "data.public_host（创建回执）",
            "source_order": ["调用方显式 public_host/server_addr",
                             "TLS/nginx 档的域名",
                             "本机地址: XRAY_PUBLIC_IP > install_info.env link_ip/PUBLIC_IP > 网卡探测"],
            "never": "REALITY 的 dest/sni（伪装目标，不是本机地址）",
            "unresolved": "REALITY → 建节点失败并说明怎么给地址；其它档位 → 不发布该节点链接",
        },
        "short_id_policy": {
            "default": "",
            "legal": True,
            "meaning": "空 shortId 等价全零 sid：xray 合法（hex(\"\") 通过校验），"
                       "REALITY 公钥仍然必须匹配",
            "restriction": "单用户/单客户端；多用户区分需非空 8 位十六进制（<=16 位偶数）",
            "receipt": "data.short_id（空串时 data.notes 带限制说明）",
        },
        "kernel_version": kern_ver,
    },
}
print(json.dumps(data, ensure_ascii=False))
PY
)" || data=""
  [[ -n "$data" ]] || { JSON=1; _json_fail INTERNAL "生成 schema 失败" "null" 1; }
  emit "$data" "ok"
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
  local dest="" xhttp_mode="" ech="" no_reload=0 no_auth=0
  local fb_dest="" fb_name="" fb_alpn="" fb_path="" fb_arr="" fb_xver=""
  local params="" params_mode=0
  local _f="" _k="" _v="" _r="" _b="" _a="" _i=0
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
      # socks/http 显式建无认证节点（默认自动生成账号密码）。只影响这一个
      # 入口；--params 没有这个键（它是模式开关，不是节点字段）。
      --no-auth)          no_auth=1; shift ;;
      --ech)              _need_val "$1" "$#" "${2:-}"; ech="$2";    shift 2 ;;
      # 回落的简写：与 schema 的 fallback_dest 同一个字段（params 里也叫这个名）。
      --fallback-dest|--fallback)
                          _need_val "$1" "$#" "${2:-}"; fb_dest="$2";  shift 2 ;;
      # 契约 (B): 表单一次提交一整组字段。键名 = schema 的 fields[].name。
      --params)           _need_val "$1" "$#" "${2:-}"; params="$2"; params_mode=1; shift 2 ;;
      --timeout)          _need_val "$1" "$#" "${2:-}"; timeout="$2"; shift 2 ;;
      --json)             JSON=1; shift ;;
      *) JSON=1; _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2 ;;
    esac
  done

  # ------------------------------------------------------------ --params 透传
  # 契约 (B): `server node create --params '<json>'`
  #
  # 规矩（与 NODE-SCHEMA-CONTRACT.md / CUSTOM-NODE-DESIGN §4.2 一致）:
  #   · 键名 = `server node schema` 的 fields[].name，一个不多一个不少；
  #     未知键 / 只读键(derived) 一律 INVALID_ARGUMENT(2) + data.field —— 不静默丢参数。
  #   · 简写(--port/--domain/…)覆盖 params 同名键（后写者赢），被覆盖的键进 data.meta.merged；
  #   · 没给的字段一律用**内核默认值**（不是适配层的默认值），回执写进 used_defaults。
  #   · 值只做"内核一定会拒"的那层校验（端口范围/ech 布尔化），其余原样透传 ——
  #     语义校验只有 conf/mknode.sh 一份，这里不做第二份。
  local -a pargv=()
  local supplied="" overridden="" masked="{}" efftsv=""
  if (( params_mode )); then
    local pout
    pout="$(KCTL_LOCAL_ADDRS="$(_kctl_local_addrs | paste -sd, -)" \
             python3 - "$proto" "$port" "$domain" "$cert" \
             "$key" "$tag" "$preset" "$tier" "$dest" "$xhttp_mode" "$ech" \
             "$fb_dest" "$params" <<'PY'
import json, os, re, sys

# 简写旗标（显式给了才参与覆盖；空串 = 没给）
sh = {"proto": sys.argv[1], "port": sys.argv[2], "domain": sys.argv[3],
      "cert": sys.argv[4], "key": sys.argv[5], "tag": sys.argv[6],
      "preset": sys.argv[7], "tier": sys.argv[8], "dest": sys.argv[9],
      "xhttp_mode": sys.argv[10], "ech": sys.argv[11],
      "fallback_dest": sys.argv[12]}
sh = {k: v for k, v in sh.items() if v != ""}

# 键 → mknode 旗标。**这张表就是契约的落点**: 键名必须与 schema 的
# fields[].name 完全一致（测试脚本逐名字对拍）。顺序 = argv 顺序。
FLAGS = {"proto": "--proto", "preset": "--preset", "port": "--port",
         "tier": "--tier", "tag": "--tag", "domain": "--domain",
         "dest": "--dest", "cert": "--cert", "key": "--key",
         "uuid": "--uuid", "password": "--password", "method": "--method",
         "user": "--user", "xhttp_mode": "--xhttp-mode", "ech": "--ech",
         "reality_key": "--reality-key", "reality_pub": "--reality-pub",
         "fingerprint": "--fingerprint", "upmbps": "--upmbps",
         "downmbps": "--downmbps", "mport": "--mport", "obfs": "--obfs",
         "obfs_password": "--obfs-password",
         "masquerade_type": "--masquerade-type",
         "masquerade_value": "--masquerade-value"}
# ★ 回落 (fallbacks) **没有 argv 旗标**: conf/mknode.sh 的 argv 前端只有
#   --proto/--preset/--port/--tier/… 这张表里的那些，回落的唯一真源是
#   环境变量 MK_FALLBACK_PORT（mknode.sh 传进 python opts 的 fallback_port，
#   再由 conf/lib/node_build.py:_fallbacks() 生成 settings.fallbacks）。
#   所以这四个键走 FB 行单独送回 bash：dest 变成环境变量，其余三个由
#   bash 侧拒绝（生成器只发一条默认回落，见 schema 里的 wired=false）。
FBKEYS = ("fallback_dest", "fallback_name", "fallback_alpn", "fallback_path")
# ★ 契约 R2-3 §3.2 的**唯一**数组入口（schema 里 type=json 的那个字段）。
#   键名钉死: dest / name / alpn / path / xver —— 不自创、不多收。
ARRAYKEYS = ("fallbacks",)
FB_ENTRY_KEYS = ("dest", "name", "alpn", "path", "xver")
FB_ALPN = ("h2", "http/1.1")
_LOCAL = set(x for x in (os.environ.get("KCTL_LOCAL_ADDRS") or "").split(",") if x)
DERIVED = ("transport", "security", "flow", "enh")
# 回执里**回显值**的字段（其余只报字段名）。凭据与外层路径一律不回显。
ECHO = ("proto", "preset", "port", "tier", "tag", "domain", "dest",
        "xhttp_mode", "ech", "method", "user")
# 老简写方式在 bash 里已有同名变量, 覆盖后要把新值写回去（EFFV）。
# key 只写回 bash 变量（配对/存在性校验要用），**不**进 effective 回执。
EFF = ("proto", "preset", "port", "tier", "tag", "domain", "dest",
       "cert", "key", "xhttp_mode", "ech", "method", "user",
       "fallback_dest", "fingerprint", "upmbps", "downmbps", "mport",
       "obfs", "masquerade_type", "masquerade_value")


def die(field, msg):
    msg = " ".join(str(msg).replace("\t", " ").replace("\n", " ").split())
    sys.stdout.write("ERR\t%s\t%s\n" % (field, msg))
    raise SystemExit(0)


def _is_local_host(host):
    """dest 的主机部分**必须**是本机（2026-12-10 用户硬要求，本轮不放宽）。

    指向远端真站 = 这台机器变成别人的免费中转。
    """
    h = (host or "").strip().lower()
    if not h:
        return False
    if h in _LOCAL or h in ("localhost", "::1"):
        return True
    if re.match(r"^127\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$", h):
        return True
    return False


def _fb_dest(v, where):
    """dest 归一: 纯端口 → int（内核视为 127.0.0.1:<port>）; 其余原样字符串。"""
    if v is None or isinstance(v, bool):
        die(where, "必须是端口 (如 80)、host:port (如 127.0.0.1:10001)、"
                   "unix 路径 (/run/xray.sock) 或 abstract (@xray-fb); 得到 %r" % (v,))
    if isinstance(v, float) and v.is_integer():
        v = int(v)
    if isinstance(v, int):
        if not 1 <= v <= 65535:
            die(where, "端口必须在 1-65535: %d" % v)
        return v
    if not isinstance(v, str):
        die(where, "必须是字符串或整数端口; 得到 %s" % type(v).__name__)
    t = v.strip()
    if not t:
        die(where, "不能是空串")
    if t.isdigit():
        p = int(t)
        if not 1 <= p <= 65535:
            die(where, "端口必须在 1-65535: %d" % p)
        return p
    if t[0] in ("/", "@"):
        if len(t) < 2:
            die(where, "unix/abstract 目标不能只有前缀: %r" % t)
        return t
    host, sep, port = t.rpartition(":")
    if not sep or not host or not port.isdigit():
        die(where, "既不是端口, 也不是 host:port / unix 路径 / @abstract: %r" % t)
    p = int(port)
    if not 1 <= p <= 65535:
        die(where, "端口必须在 1-65535: %d" % p)
    if not _is_local_host(host.strip("[]")):
        die(where, "回落目标 %s 指向的不是本机 —— 只能落到本机端口 (纯端口/127.0.0.1/::1/"
                   "本机网卡地址/unix 路径)。指向远端真站会让这台机器变成别人的免费中转。" % t)
    return t


def _norm_fallbacks(v):
    """按契约 §3.2 校验/归一 fallbacks 数组; 键序照契约示例: name/alpn/path/dest/xver。

    ★ v 可以是数组, 也可以是**合法 JSON 的字符串**（契约 §4.1：PCC 的 json 类型
      允许 dict/list/str, 字符串要能 json.loads）。
    """
    if isinstance(v, str):
        t = v.strip()
        if not t:
            return []
        try:
            v = json.loads(t)
        except Exception as e:
            die("fallbacks", "fallbacks 是字符串但不是合法 JSON: %s" % e)
    if not isinstance(v, list):
        die("fallbacks", 'fallbacks 必须是数组, 形如 [{"dest": 80}, '
                         '{"name": "example.com", "dest": 8080}]; 得到 %s'
                         % type(v).__name__)
    out = []
    for i, ent in enumerate(v):
        w = "fallbacks[%d]" % i
        if not isinstance(ent, dict):
            die(w, '必须是对象, 形如 {"dest": 80}; 得到 %s' % type(ent).__name__)
        unk = [k for k in ent if k not in FB_ENTRY_KEYS]
        if unk:
            die(w + "." + unk[0], "%s 里有未知键: %s —— 只认 %s (键名钉死, 不要自创)"
                % (w, ", ".join(unk), " / ".join(FB_ENTRY_KEYS)))
        if "dest" not in ent or ent.get("dest") in (None, ""):
            die(w + ".dest", '%s 缺少 dest —— 每条回落都要说清转到哪里' % w)
        item = {}
        name = ent.get("name")
        if name is not None:
            if not isinstance(name, str):
                die(w + ".name", "name 必须是字符串 (TLS SNI 匹配); 得到 %s"
                    % type(name).__name__)
            name = name.strip()
            if any(c in name for c in " \t\r\n"):
                die(w + ".name", "不能含空白: %r" % name)
            if name:            # 空串 = 任意 SNI（契约: 空 = 任意），不写进配置
                item["name"] = name
        alpn = ent.get("alpn")
        if alpn is not None:
            if not isinstance(alpn, str) or alpn not in FB_ALPN:
                die(w + ".alpn", "只收 %s（匹配的是 TLS 协商结果）; 得到 %r。"
                                 "不需要按 ALPN 分流就**整条键不写**, 空串也算错。"
                    % (" / ".join(FB_ALPN), alpn))
            item["alpn"] = alpn
        path = ent.get("path")
        if path is not None:
            if not isinstance(path, str) or not path.startswith("/"):
                die(w + ".path", "必须以 / 开头: %r" % (path,))
            item["path"] = path
        item["dest"] = _fb_dest(ent["dest"], w + ".dest")
        xver = ent.get("xver")
        if xver is not None:
            if isinstance(xver, bool):
                die(w + ".xver", "只能是 0/1/2; 得到 %r" % (xver,))
            try:
                xver = int(xver)
            except (TypeError, ValueError):
                die(w + ".xver", "只能是 0/1/2; 得到 %r" % (xver,))
            if xver not in (0, 1, 2):
                die(w + ".xver", "只能是 0/1/2; 得到 %d" % xver)
            item["xver"] = xver
        out.append(item)
    return out


raw = sys.argv[13].strip()      # 数据走 argv: stdin 已被 heredoc 程序占用
if not raw:
    die("params", "--params 是空的")
try:
    d = json.loads(raw)
except Exception as e:
    die("params", "--params 不是合法 JSON: %s" % e)
if not isinstance(d, dict):
    die("params", '--params 必须是 JSON 对象, 形如 {"proto":"vless","port":30001}')

# 1) 键校验
for k in d:
    if k in DERIVED:
        die(k, "%s 由预置派生（只读），不接受自定义; 请改 preset（预置层才拦得住非法组合）" % k)
    if k not in FLAGS and k not in FBKEYS and k not in ARRAYKEYS:
        die(k, "未知字段: %s（可用: %s）"
            % (k, ", ".join(list(FLAGS) + list(FBKEYS) + list(ARRAYKEYS))))

# 2) 类型 / 取值
out = {}
for k, v in d.items():
    if k == "port":
        if isinstance(v, bool) or not (isinstance(v, int) or
                                       (isinstance(v, str) and v.isdigit())):
            die(k, "port 必须是整数 1-65535: %r" % (v,))
        n = int(v)
        if not 1 <= n <= 65535:
            die(k, "port 必须在 1-65535: %d" % n)
        out[k] = str(n)
    elif k == "fallbacks":
        out[k] = _norm_fallbacks(v)
    elif k == "ech":
        if isinstance(v, bool):
            out[k] = "on" if v else "off"
        elif isinstance(v, str) and v in ("on", "off", "1", "0", "yes", "no"):
            out[k] = v
        else:
            die(k, "ech 只能是 on/off（或 true/false）: %r" % (v,))
    else:
        if isinstance(v, bool):
            die(k, "%s 需要字符串, 得到 bool" % k)
        if isinstance(v, (int, float)):
            v = str(v)
        if not isinstance(v, str):
            die(k, "%s 需要字符串, 得到 %s" % (k, type(v).__name__))
        if any(c in v for c in "\t\n\r"):
            die(k, "%s 不允许制表符/换行" % k)
        out[k] = v

# 3) 简写覆盖（后写者赢）
over = [k for k in out if k in sh]
merged = dict(out)
for k, v in sh.items():
    merged[k] = v

# 4) 输出
for k in FLAGS:
    if k in merged and merged[k] != "":
        sys.stdout.write("ARG\t%s\t%s\n" % (FLAGS[k], merged[k]))
# 回落四键：不进 argv（mknode 的 argv 前端没有 --fallback*），单独一行送回 bash，
# 由 bash 决定 fallback_dest → MK_FALLBACK_PORT、其余三个 → INVALID_ARGUMENT。
for k in FBKEYS:
    if k in merged:
        sys.stdout.write("FB\t%s\t%s\n" % (k, merged[k]))
# fallbacks 数组走单独一行（FBA）：它不是 argv 旗标，也不是老的单值键 ——
# bash 侧把它原样塞给 MK_FALLBACKS。键序已在 _norm_fallbacks 里钉死。
if "fallbacks" in merged:
    sys.stdout.write("FBA\t%s\n"
                     % json.dumps(merged["fallbacks"], ensure_ascii=False,
                                  separators=(",", ":")))
sys.stdout.write("SUPPLIED\t%s\n" % ",".join(
    k for k in (list(FLAGS) + list(FBKEYS) + list(ARRAYKEYS)) if k in merged))
sys.stdout.write("OVERRIDDEN\t%s\n" % ",".join(over))
for k in EFF:
    if k in merged:
        sys.stdout.write("EFFV\t%s\t%s\n" % (k, merged[k]))
# 只报"这个协议真有的"凭据（vless 没有 password，trojan 没有 uuid —— 报出来是噪音）。
# 协议↔凭据的对应关系与 conf/mknode.sh 的 mk_ni_credential 一致。
_p = merged.get("proto") or ""
mask = {}
if _p in ("vless", "vmess"):
    mask["uuid"] = "<provided>" if "uuid" in merged else "<auto>"
if _p in ("trojan", "hysteria2", "shadowsocks", "socks", "http"):
    mask["password"] = "<provided>" if "password" in merged else "<auto>"
for _k in ("reality_key", "reality_pub", "key"):
    if _k in merged:
        mask[_k] = "<provided>"
sys.stdout.write("MASKED\t%s\n" % json.dumps(mask, ensure_ascii=False))
PY
)" || pout=""
    if [[ -z "$pout" ]]; then
      JSON=1; _json_fail INTERNAL "解析 --params 失败（内部错误）" "null" 1
    fi
    local _k _a _b _djson
    while IFS=$'\t' read -r _k _a _b; do
      case "$_k" in
        ARG) pargv+=("$_a" "$_b") ;;
        SUPPLIED) supplied="$_a" ;;
        OVERRIDDEN) overridden="$_a" ;;
        EFFV)
          # effective 回执里**回显**的非密字段（key 之类只写回变量，不来回执）
          [[ "$_a" == "key" ]] || efftsv+="$_a"$'\t'"$_b"$'\n'
          case "$_a" in
            proto) proto="$_b" ;; port) port="$_b" ;; domain) domain="$_b" ;;
            cert) cert="$_b" ;; key) key="$_b" ;; tag) tag="$_b" ;;
            preset) preset="$_b" ;; tier) tier="$_b" ;; dest) dest="$_b" ;;
            xhttp_mode) xhttp_mode="$_b" ;; ech) ech="$_b" ;;
            fallback_dest) fb_dest="$_b" ;;
            method|user) : ;;   # 只透传给内核, 适配层不校验
          esac ;;
        FB)
          # 回落的四个键（schema 名字）→ bash 变量。dest 后面会变成
          # MK_FALLBACK_PORT；其余三个交给下面的互斥/占位校验。
          case "$_a" in
            fallback_dest) fb_dest="$_b" ;;
            fallback_name) fb_name="$_b" ;;
            fallback_alpn) fb_alpn="$_b" ;;
            fallback_path) fb_path="$_b" ;;
          esac ;;
        FBA)
          # fallbacks 数组（已由 python 侧校验/归一成 JSON 文本，键序钉死）
          fb_arr="$_a" ;;
        MASKED) masked="$_a" ;;
        ERR)
          _djson="$(python3 -c 'import json,sys;print(json.dumps({"field":sys.argv[1]},ensure_ascii=False))' "$_a")"
          JSON=1; _json_fail INVALID_ARGUMENT "$_b" "$_djson" 2 ;;
      esac
    done <<< "$pout"
  else
    # 老形态（不带 --params）: supplied 由显式旗标还原, 只为让 used_defaults 说真话。
    supplied="proto,port"
    [[ -n "$domain" ]]     && supplied+=",domain"
    [[ -n "$dest" ]]       && supplied+=",dest"
    [[ -n "$cert" ]]       && supplied+=",cert,key"
    [[ -n "$tag" ]]        && supplied+=",tag"
    [[ -n "$preset" ]]     && supplied+=",preset"
    [[ -n "$tier" ]]       && supplied+=",tier"
    [[ -n "$xhttp_mode" ]] && supplied+=",xhttp_mode"
    [[ -n "$ech" ]]        && supplied+=",ech"
    [[ -n "$fb_dest" ]]    && supplied+=",fallback_dest"
    masked='{}'
    # 老形态的 effective 只可能是这些非密字段（凭据一律内核自动）
    for _f in proto preset port tier tag domain dest cert xhttp_mode ech fallback_dest; do
      [[ -n "${!_f:-}" ]] && efftsv+="$_f"$'\t'"${!_f}"$'\n'
    done
  fi

  [[ -n "$proto" ]] || { JSON=1; _json_fail INVALID_ARGUMENT "缺少 --proto" '{"field":"proto"}' 2; }
  # --params 模式允许不给端口: 契约里 port 的 default=null 就是"内核自动挑空闲端口"。
  # 老形态（不带 --params）保持 v1 的硬要求，存量调用方的行为逐字节不变。
  if (( params_mode == 0 )); then
    [[ -n "$port" ]] || { JSON=1; _json_fail INVALID_ARGUMENT "缺少 --port" '{"field":"port"}' 2; }
  fi
  if [[ -n "$port" ]]; then
    [[ "$port" =~ ^[0-9]+$ ]] || \
      { JSON=1; _json_fail INVALID_ARGUMENT "端口必须是数字: $port" '{"field":"port"}' 2; }
    # 10# 前缀: 否则 "030001" 会被 bash 当八进制, 报一句看不懂的语法错
    (( 10#$port >= 1 && 10#$port <= 65535 )) || \
      { JSON=1; _json_fail INVALID_ARGUMENT "端口必须在 1-65535: $port" '{"field":"port"}' 2; }
  fi
  [[ "$timeout" =~ ^[0-9]+$ ]] && (( timeout >= 1 )) || \
    { JSON=1; _json_fail INVALID_ARGUMENT "--timeout 必须是正整数: $timeout" "null" 2; }
  # 接入档位的默认值**按协议**分: socks/http 是本地代理预置, 默认只绑
  # 127.0.0.1 (loopback); 其余协议保持原来的 cdn。显式 --tier cdn 仍然
  # 能开公网 —— 只是不再是"不选就中招"。
  if [[ -z "$tier" ]]; then
    case "$proto" in
      socks|http) tier="loopback" ;;
      *)          tier="cdn" ;;
    esac
  fi
  case "$tier" in
    cdn|nginx|loopback) ;;
    *) JSON=1; _json_fail INVALID_ARGUMENT "--tier 只能是 cdn / nginx / loopback: $tier" '{"field":"tier"}' 2 ;;
  esac
  if (( no_auth )); then
    case "$proto" in
      socks|http) ;;
      *) JSON=1; _json_fail INVALID_ARGUMENT "--no-auth 只对 socks/http 有意义: $proto" '{"field":"no_auth"}' 2 ;;
    esac
    case ",$supplied," in
      *",user,"*|*",password,"*)
        JSON=1; _json_fail INVALID_ARGUMENT "--no-auth 与 user/password 不能同时给" '{"field":"no_auth"}' 2 ;;
    esac
  fi
  [[ -z "$preset" ]] || [[ "$preset" =~ ^[0-9]+$ ]] || \
    { JSON=1; _json_fail INVALID_ARGUMENT "--preset 必须是数字: $preset" '{"field":"preset"}' 2; }
  if [[ -n "$domain" && ! "$domain" =~ ^[A-Za-z0-9.-]+$ ]]; then
    JSON=1; _json_fail INVALID_ARGUMENT "域名不合法: $domain (只要主机名)" '{"field":"domain"}' 2
  fi
  if [[ -n "$dest" && ! "$dest" =~ ^[A-Za-z0-9.-]+$ ]]; then
    JSON=1; _json_fail INVALID_ARGUMENT "--dest 不合法: $dest (只要主机名)" '{"field":"dest"}' 2
  fi
  case "${xhttp_mode:-}" in
    ""|stream-up|packet-up|stream-one|auto) ;;
    *) JSON=1; _json_fail INVALID_ARGUMENT "--xhttp-mode 只能是 stream-up/packet-up/stream-one/auto" '{"field":"xhttp_mode"}' 2 ;;
  esac
  case "${ech:-}" in
    ""|on|off|1|0|yes|no) ;;
    *) JSON=1; _json_fail INVALID_ARGUMENT "--ech 只能是 on 或 off" '{"field":"ech"}' 2 ;;
  esac
  [[ -z "$tag" ]] || [[ "$tag" =~ ^[A-Za-z0-9._-]+$ ]] || \
    { JSON=1; _json_fail INVALID_ARGUMENT "tag 不合法: $tag (字母数字 . _ -)" '{"field":"tag"}' 2; }
  # --cert/--key 必须成对: 只给一个就悄悄自签, 调用方会以为用了真证书
  if [[ -n "$cert" && -z "$key" ]] || [[ -n "$key" && -z "$cert" ]]; then
    JSON=1; _json_fail INVALID_ARGUMENT "--cert 与 --key 必须成对给出" '{"field":"key","pair_with":"cert"}' 2
  fi
  if [[ -n "$cert" && ! -f "$cert" ]]; then
    JSON=1; _json_fail INVALID_ARGUMENT "证书不存在: $cert" '{"field":"cert"}' 2
  fi
  if [[ -n "$key" && ! -f "$key" ]]; then
    JSON=1; _json_fail INVALID_ARGUMENT "私钥不存在: $key" '{"field":"key"}' 2
  fi

  # ------------------------------------------------------------ 回落 (fallbacks)
  #
  # 契约 R2-3 §3.2/§3.3（handoff/design-2026-12-12/R2-CONTRACT.md）：
  #   `fallbacks` 是**数组**，每条 {dest,name,alpn,path,xver}；数组顺序**原样**
  #   写进 settings.fallbacks（★ 内核按 (name,alpn,path) 精确匹配，不是按顺序，
  #   见 docs/PCC-INTEGRATION.md §12.5）。老字段 `fallback_dest` 保留，
  #   等价于一条只带 dest/xver 的回落，且**追加在数组末尾**（不覆盖）。
  #
  # 通道（为什么不是一个 argv 旗标）：
  #   conf/mknode.sh 的 argv 前端没有 --fallback*，回落的真源是环境变量：
  #     · MK_FALLBACKS    = JSON 数组文本（本轮新增；mknode 原样透传给
  #                         deploy.py → conf/lib/node_build.py:_fallbacks()）
  #     · MK_FALLBACK_PORT = 老通道（mknode 交互那一问 + 生成器末尾追加）
  #   校验/归一化只有一份真源（node_build._fallbacks）；这里做的是**参数层**的闸：
  #   把"内核一定会拒"或"一定会被静默丢弃"的输入拦在调 mknode 之前。
  #
  # 三条硬拦（契约 §3.2，一条都没放宽）：
  #   ① protocol ∉ {vless,trojan}   → INVALID_ARGUMENT(2)，data.field=fallbacks
  #   ② security != tls（含 REALITY）→ INVALID_ARGUMENT(2)，data.field=fallbacks
  #   ③ VLESS decryption(ML-KEM) 与 fallbacks 内核级互斥 → **不写 fallbacks**，
  #      并把这件事写进回执 data.warnings + data.fallbacks.applied=0。
  #      ★ 这里**不**用 exit 2：契约 §3.2 要的是"保持现有行为（警告 + 不写），
  #        但回执里必须出现 data.warnings"——拒掉整条 create 会让调用方连节点
  #        都建不出来，而"到底写没写进去"由回执的 applied/entries 说清楚。
  #      ★ 老通道（fallback_dest）原来对这一条是 exit 2；本轮按同一份契约统一成
  #        "警告 + 不写 + 回执告警"，不再有两套口径。
  local _fbc_tr="" _fbc_sec="" _fbc_enh=""
  IFS=$'\t' read -r _fbc_tr _fbc_sec _fbc_enh <<< \
    "$(_kctl_preset_cols "$(_kctl_preset_spec "$ROOT/conf/lib/preset.sh" "$proto" 2>/dev/null)" "${preset:-1}" 2>/dev/null)"
  local _fb_field="fallbacks" _fb_src="" _fb_drop="" _fb_warn="" _fb_expect="[]"
  local _fb_requested=0 _fb_applicable=0
  # 出错时 data.field 用哪个名字：调用方写的是 fallbacks 就报 fallbacks；
  # 只写了老字段就沿用 fallback_dest（PCC 侧对这两个名字都有处理）。
  [[ -n "$fb_arr" ]] || _fb_field="fallback_dest"
  # 「这条预置本来能不能回落」—— 只用来决定回执里要不要报 applied:0，不发任何东西。
  if [[ "$_fbc_sec" == "tls" && "${tier:-cdn}" == "cdn" \
        && ( "$proto" == "vless" || "$proto" == "trojan" ) ]]; then
    _fb_applicable=1
  fi
  if [[ -n "$fb_arr" || -n "$fb_dest$fb_name$fb_alpn$fb_path" ]]; then
    # ① 内核只对 VLESS/Trojan 实现了 fallbacks（node_build._fallbacks() 对其它协议直接抛）。
    #    这条**不看预置表**，所以排在最前面 —— 协议都不对时不该先抱怨读不到预置。
    if [[ "$proto" != "vless" && "$proto" != "trojan" ]]; then
      JSON=1; _json_fail INVALID_ARGUMENT \
        "回落 (fallbacks) 只有 VLESS / Trojan 有 —— 内核只对这两种协议实现了它，$proto 上写了也不会生效" \
        '{"field":"'"$_fb_field"'","reason":"protocol_not_supported","protocol":"'"$proto"'"}' 2
    fi
    if [[ -z "$_fbc_sec" ]]; then
      # 不知道这条预置是什么安全层, 就不猜 —— 猜错的后果是"回执与配置不一致"
      JSON=1; _json_fail UNSUPPORTED \
        "给了回落，但读不出预置表（$ROOT/conf/lib/preset.sh）—— 无法确认预置 ${preset:-1} 是不是 TLS 入站，不替你猜" \
        '{"field":"'"$_fb_field"'","reason":"preset_source_unreadable"}' 3
    fi
    # ② TLS-only：REALITY 有自己的 realitySettings.target，无加密入站判不出协议
    if [[ "$_fbc_sec" != "tls" ]]; then
      JSON=1; _json_fail INVALID_ARGUMENT \
        "回落只在 **TLS 入站**上有意义，而预置 ${preset:-1} 的安全层是 $_fbc_sec。\
REALITY 有它自己的回落（realitySettings.target，用 --dest 给伪装域名）；\
无加密入站连「是不是本协议」都判不了。两套不要混用 —— 要回落请选 TLS 预置（如 vless 预置 4/5/8）。" \
        '{"field":"'"$_fb_field"'","reason":"security_not_tls","security":"'"$_fbc_sec"'","preset":"'"${preset:-1}"'"}' 2
    fi
    # ③ nginx 档: TLS 由 nginx 终结，Xray 入站退化成明文（deploy.py 的
    #    eff_security=none）—— mknode 在这种档位下根本不会设 MK_FALLBACK_PORT。
    if [[ "${tier:-cdn}" == "nginx" ]]; then
      JSON=1; _json_fail INVALID_ARGUMENT \
        "回落要求 **Xray 自己终结 TLS**，而 --tier nginx 是 nginx 终结 TLS（Xray 入站退化成明文，\
deploy.py 算出来的 eff_security=none），mknode 在 nginx 档位下不会设回落 —— \
会被静默丢掉。要回落请用 --tier cdn。" \
        '{"field":"'"$_fb_field"'","reason":"tier_nginx","tier":"nginx"}' 2
    fi
    # ④ 老字段的三个占位键：它们的语义已经被 fallbacks 数组完全覆盖（按
    #    name/alpn/path 分流），四条回落里的"其中一条"表达不出来 —— 悄悄并进
    #    数组会让调用方以为"多了一条"。宁可报错，也不做假成功。
    local _fb_k _fb_v
    for _fb_k in fallback_name fallback_alpn fallback_path; do
      case "$_fb_k" in
        fallback_name) _fb_v="$fb_name" ;;
        fallback_alpn) _fb_v="$fb_alpn" ;;
        fallback_path) _fb_v="$fb_path" ;;
      esac
      if [[ -n "$_fb_v" ]]; then
        JSON=1; _json_fail INVALID_ARGUMENT \
          "$_fb_k=$_fb_v 不接受自定义：单条回落的 SNI/ALPN/路径分流已经由 \
**fallbacks 数组**表达（每条可带 name/alpn/path），老的三格只是历史占位。\
要分流请写 fallbacks；只想改默认回落就写 fallback_dest。" \
          '{"field":"'"$_fb_k"'","reason":"use_fallbacks_array","effective_key":"fallbacks"}' 2
      fi
    done
    # ⑤ 老字段 fallback_dest（如果数组也在，它就是要**追加到末尾**的那一条）：
    #    形态 + 本机硬闸与以前完全一致（2026-12-10 用户要求，没有放宽）。
    #    目标形态：纯端口（= 127.0.0.1:<端口>）/ [IPv6]:port / host:port。
    local _fb_ok=0 _fb_host="" _fb_p=""
    if [[ -n "$fb_dest" ]]; then
      if [[ "$fb_dest" =~ ^[0-9]+$ ]]; then
        (( 10#$fb_dest >= 1 && 10#$fb_dest <= 65535 )) && _fb_ok=1
      elif [[ "$fb_dest" =~ ^\[([0-9A-Fa-f:]+)\]:([0-9]{1,5})$ ]]; then
        _fb_host="${BASH_REMATCH[1]}"; _fb_p="${BASH_REMATCH[2]}"
        (( 10#${_fb_p} >= 1 && 10#${_fb_p} <= 65535 )) && _fb_ok=1
      elif [[ "$fb_dest" =~ ^([A-Za-z0-9._-]+):([0-9]{1,5})$ ]]; then
        _fb_host="${BASH_REMATCH[1]}"; _fb_p="${BASH_REMATCH[2]}"
        (( 10#${_fb_p} >= 1 && 10#${_fb_p} <= 65535 )) && _fb_ok=1
      fi
      if (( ! _fb_ok )); then
        JSON=1; _json_fail INVALID_ARGUMENT \
          "回落目标 $fb_dest 不合法：只收**本机端口**(如 8080，等价 127.0.0.1:8080)、\
**127.0.0.1:8080**、**[::1]:8080** 或本机网卡地址。unix socket / 目录路径请写进 \
fallbacks 数组的 dest（那里支持 /path 与 @abstract）；\
「静态目录」由 PCC 的内置静态服务跑在一个本机端口上（默认 127.0.0.1:18080）。" \
          '{"field":"fallback_dest","reason":"bad_dest","value":"'"$fb_dest"'"}' 2
      fi
      # **硬闸：回落目标必须是本机**。dest 指向远端真站 = 这台机器变成别人的
      # 免费中转 —— 公网 IP 与任何域名一律拒（纯端口已经等价 127.0.0.1）。
      if [[ -n "$_fb_host" ]] && ! _kctl_is_local_addr "$_fb_host"; then
        JSON=1; _json_fail INVALID_ARGUMENT \
          "回落目标 $_fb_host:$_fb_p 指向的不是本机 —— 回落目标必须是本机端口，不能指向外部站点，\
否则这台机器会变成别人的免费中转。本机写法：纯端口 8080（= 127.0.0.1:8080）、127.0.0.1:8080、\
[::1]:8080 或本机网卡地址；域名与公网 IP 一律不收。" \
          '{"field":"fallback_dest","reason":"remote_dest","value":"'"$fb_dest"'","host":"'"$_fb_host"'"}' 2
      fi
    fi
    # ⑥ 归一成"要写进配置的数组"（数组 + 末尾追加的老字段），老字段形状与
    #    node_build._fb_legacy() 逐字节一致：{"dest": <端口或字符串>, "xver": 0}。
    if [[ -n "$fb_arr" ]]; then
      _fb_src="fallbacks"
      [[ -n "$fb_dest" ]] && _fb_src="fallbacks+fallback_dest"
      _fb_expect="$(_kctl_fb_merge "$fb_arr" "${fb_dest:-}" "${fb_xver:-0}")"
      [[ -n "$_fb_expect" ]] || {
        JSON=1; _json_fail INTERNAL "合并 fallbacks 数组失败（内部错误）" "null" 1; }
    else
      _fb_src="fallback_dest"
      _fb_expect="$(_kctl_fb_merge "[]" "$fb_dest" "${fb_xver:-0}")"
      [[ -n "$_fb_expect" ]] || {
        JSON=1; _json_fail INTERNAL "归一 fallback_dest 失败（内部错误）" "null" 1; }
    fi
    _fb_requested="$(printf '%s' "$_fb_expect" | python3 -c \
      'import json,sys; print(len(json.load(sys.stdin)))' 2>/dev/null)" || _fb_requested=0
    # ⑦ 与 VLESS 会话加密 (decryption, ML-KEM) 内核级硬互斥。
    #    内核原文 (infra/conf/vless.go:155-157):
    #        VLESS settings: "fallbacks" can not be used together with "decryption"
    #    生成器遇到这组合是"警告 + 不写 fallbacks"，这里照同一份语义落：
    #    **不发**回落（所以片段里一定没有），并把警告放进回执 data.warnings。
    case ",$_fbc_enh," in
      *",mlkem,"*)
        _fb_drop="decryption_conflict"
        _fb_warn="预置 ${preset:-1} 带 ML-KEM 会话加密（decryption），它与回落 (fallbacks) 在内核里是**硬互斥**：VLESS settings: \"fallbacks\" can not be used together with \"decryption\"。本次**没有**写入任何回落（requested=$_fb_requested, applied=0）——要回落请换不带 ML-KEM 的 TLS 预置（vless 预置 4/8），要后量子就接受没有回落。"
        _fb_expect="[]" ;;
    esac
  fi

  # mknode / 片段的回落输入：**只有一条路**。
  #   · 数组通道 → MK_FALLBACKS（已把老字段追加到末尾，所以不再设 MK_FALLBACK_PORT：
  #     设了会被 mknode 的"目标端口没人听"守卫二次确认后静默丢弃）；
  #   · 老通道   → MK_FALLBACK_PORT（mknode 交互那一问的同一份输入）；
  #   · 互斥降级 → 两个都空。
  local _fb_env_arr="" _fb_env_port=""
  if [[ -n "$_fb_drop" ]]; then
    :
  elif [[ -n "$fb_arr" ]]; then
    _fb_env_arr="$_fb_expect"
  elif [[ -n "$fb_dest" ]]; then
    _fb_env_port="$fb_dest"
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
      JSON=1; _json_fail UNSUPPORTED "不支持的协议: $proto（可用: $protos）" '{"field":"proto"}' 3
    fi
  fi

  local -a argv=(--json --yes)
  if (( params_mode )); then
    # params 的键→argv 映射只在上面 pout 里有一份; 简写已经并入（覆盖）同名键,
    # 所以这里**不再**追加简写旗标 —— 追加了就是同一个旗标出现两次。
    argv+=(${pargv[@]+"${pargv[@]}"})
  else
    argv+=(--proto "$proto" --port "$port")
    [[ -n "$domain" ]] && argv+=(--domain "$domain")
    [[ -n "$dest"   ]] && argv+=(--dest "$dest")
    [[ -n "$xhttp_mode" ]] && argv+=(--xhttp-mode "$xhttp_mode")
    [[ -n "$ech"    ]] && argv+=(--ech "$ech")
    [[ -n "$cert"   ]] && argv+=(--cert "$cert" --key "$key")
    [[ -n "$tag"    ]] && argv+=(--tag "$tag")
    [[ -n "$preset" ]] && argv+=(--preset "$preset")
    [[ -n "$tier"   ]] && argv+=(--tier "$tier")
  fi
  # --params 模式里没有 tier 键时也要把**算好的默认档**显式交给内核 ——
  # 否则"kctl 回执说 loopback"与"mknode 自己又按 cdn 建"会各说各话。
  # 重复给同一个值没有副作用 (argv 后写者赢)。
  argv+=(--tier "$tier")
  (( no_auth )) && argv+=(--no-auth)

  local logf; logf="$(mktemp -t kctl-xray-create.XXXXXX 2>/dev/null)" || logf="/tmp/kctl-xray-create.$$"
  local out rc
  # stdin 一律 </dev/null: 交互 read 在管道下会 EOF, 让"其实还在等输入"变成
  # 一个立刻返回的空间 (mknode 侧已经全部走守卫, 这里是第二道保险)。
  #
  # ★ 回落走**环境变量**而不是 argv: conf/mknode.sh 的 argv 前端没有
  #   --fallback* 选项（拼进去只会撞上它的 `未知参数` 分支），它认的唯一
  #   真源就是 MK_FALLBACK_PORT。显式清空是为了"这次没要回落"时也不吃
  #   调用方环境里的残值。
  out="$(cd "$ROOT" && MK_FALLBACK_PORT="${_fb_env_port:-}" \
         MK_FALLBACKS="${_fb_env_arr:-}" \
         timeout "$timeout" bash "$mk" "${argv[@]}" 2>"$logf" </dev/null)"; rc=$?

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
  # 回落同样复核 —— 而且是**逐条逐字**复核（§R2-3）：
  #   ① 请求的数组（含末尾追加的老字段）必须与片段里的 settings.fallbacks **完全相等**
  #      （少一条/改一个键都是配置变化，不是"顺序无所谓"）;
  #   ② 契约 §3.2 要求"互斥降级"出现在回执 data.warnings 里 —— 这里连同
  #      data.fallbacks（source/requested/applied/entries/dropped）一起产出。
  local data
  data="$(printf '%s' "$out" | \
    KCTL_FB_EXPECT="${_fb_expect:-[]}" KCTL_FB_SOURCE="${_fb_src:-}" \
    KCTL_FB_DROP="${_fb_drop:-}" KCTL_FB_WARN="${_fb_warn:-}" \
    KCTL_FB_REQUESTED="${_fb_requested:-0}" KCTL_FB_APPLICABLE="${_fb_applicable:-0}" \
    python3 -c '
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
_passthru = {}
for _k in ("public_host", "public_host_source", "short_id", "notes"):
    _v = dd.get(_k)
    if _v is not None:
        _passthru[_k] = _v

# ---- 回落复验 + 回执 ----
# ★ 为什么读片段而不信退出码: mknode 的回落守卫有一条"目标端口上没人听就别回落"
#   的二次确认, 非交互下 read 直接 EOF, 于是回落被**静默丢弃**、退出码仍然是 0 ——
#   这正是本项目最恨的"回执说有、配置里没有"。
_raw_exp = (os.environ.get("KCTL_FB_EXPECT") or "").strip()
try:
    _expect = json.loads(_raw_exp) if _raw_exp else []
except Exception:
    print("ERR\t回落期望值不是合法 JSON（内部错误）: %r" % _raw_exp); sys.exit(0)
if not isinstance(_expect, list):
    print("ERR\t回落期望值不是数组（内部错误）: %r" % _raw_exp); sys.exit(0)
_drop = (os.environ.get("KCTL_FB_DROP") or "").strip()
_src = (os.environ.get("KCTL_FB_SOURCE") or "").strip()
_warn = (os.environ.get("KCTL_FB_WARN") or "").strip()
try:
    _req = int(os.environ.get("KCTL_FB_REQUESTED") or 0)
except (TypeError, ValueError):
    _req = 0
_applicable = (os.environ.get("KCTL_FB_APPLICABLE") or "0") == "1"
try:
    with open(cfg, encoding="utf-8") as _f:
        _frag = json.load(_f)
except Exception as e:
    print("ERR\t片段不是合法 JSON: %s (%s)" % (cfg, e)); sys.exit(0)
_inb = None
for _i in (_frag.get("inbounds") or []):
    if isinstance(_i, dict) and _i.get("tag") == node:
        _inb = _i; break
if _inb is None:
    _ibs = _frag.get("inbounds") or []
    _inb = _ibs[0] if _ibs else {}
_actual = ((_inb.get("settings") or {}).get("fallbacks")) or []
if not isinstance(_actual, list):
    print("ERR\t片段里的 fallbacks 不是数组: %r" % (_actual,)); sys.exit(0)
if _drop and _actual:
    print("ERR\t回落声明为互斥降级, 片段里却有 fallbacks: %s"
          % json.dumps(_actual, ensure_ascii=False)); sys.exit(0)
if _expect and _actual != _expect:
    print("ERRFB\t回落没有按请求落进片段: 期望 %s / 实际 %s"
          % (json.dumps(_expect, ensure_ascii=False),
             json.dumps(_actual, ensure_ascii=False))); sys.exit(0)
if not _expect and _actual:
    print("ERR\t没有请求回落, 片段里却有 fallbacks: %s"
          % json.dumps(_actual, ensure_ascii=False)); sys.exit(0)

_out = dict({"kernel": "xray", "node": node,
             "protocol": dd.get("protocol") or "",
             "port": int(port),
             "config": os.path.abspath(cfg)}, **_passthru)
# data.fallbacks：真实生效值（从片段里读回来的），不是"想要值"
if _applicable or _req or _actual:
    _out["fallbacks"] = {
        "source": _src or None,
        "requested": _req,
        "applied": len(_actual),
        "entries": _actual,
        "dropped": _drop or None,
        "channel": "MK_FALLBACKS / MK_FALLBACK_PORT → conf/mknode.sh → "
                   "conf/lib/deploy.py → node_build._fallbacks()",
    }
    _out["fallbacks_source"] = _src or None
# 老键 data.fallback 保留（PCC 已在读）：只表达"一条默认回落"的旧语义，
# dest 仍是**字符串**（老回执的类型，不改）。
_dflt = None
for _e in _actual:
    if "name" not in _e and "alpn" not in _e and "path" not in _e:
        _dflt = _e
if _dflt is None and _actual:
    _dflt = _actual[-1]
if _dflt is not None:
    _out["fallback"] = {"dest": str(_dflt.get("dest", "")),
                        "name": "", "alpn": "", "path": "",
                        "xver": _dflt.get("xver", 0), "applied": True}
elif _applicable and not _drop:
    _out["fallback"] = {"dest": "", "name": "", "alpn": "", "path": "",
                        "xver": 0, "applied": False}
# data.warnings：契约 §3.2 —— 互斥降级不许只留在 stderr 里
_warns = []
if _drop:
    _warns.append({"field": "fallbacks", "reason": _drop,
                   "requested": _req, "applied": 0, "message": _warn})
# ★ socks/http 无认证：不拒绝（用户要自由度），但必须让调用方在回执里
#   看见风险。以前只有交互路径能建出无认证节点，kctl 里一路静默；现在
#   --no-auth 是显式开关，这条警告就是它的"代价说明"。
_iproto = str(_inb.get("protocol") or dd.get("protocol") or "").lower()
if _iproto in ("socks", "http"):
    _acc = ((_inb.get("settings") or {}).get("accounts")) or []
    if not _acc:
        _listen = str(_inb.get("listen") or "").strip()
        _public = _listen in ("0.0.0.0", "::", "")
        _msg = ("该节点**无认证**：任何人都能用它。"
                + ("当前监听 0.0.0.0（公网可达）= 开放代理，请用防火墙/安全组"
                   "限制来源，或改成 --tier loopback 只给本机用。"
                   if _public else
                   "当前只监听 %s（仅本机/本机进程可达），"
                   "不要在没有认证的情况下改成公网监听。"
                   % (_listen or "127.0.0.1")))
        _warns.append({"field": "auth", "reason": "no_auth",
                       "listen": _listen or "127.0.0.1",
                       "public": _public, "message": _msg})
# ★ 内核实测语义（RN, xray 26.11.9）：fallbacks 按 (name, alpn, path) **三级精确匹配**，
#   不是按数组顺序。某个 (name, alpn) 组只要有带 path 的条目，就必须同组再有一条
#   path 为空的"组默认"，否则该组其它请求直接 failed to find the default "path"
#   config 被断开（配置能过 -test、请求进来就断）。这种半残状态必须在回执里说出来。
_groups = {}
for _e in _expect:
    if isinstance(_e, dict):
        _groups.setdefault((_e.get("name", ""), _e.get("alpn", "")),
                           []).append(_e.get("path", ""))
for (_gn, _ga), _paths in _groups.items():
    if any(_paths) and not any(not _p for _p in _paths):
        # 建议补法必须**可照做**（契约 §3.2 修订版）：dest 取同组第一条的 dest。
        _sug = {}
        for _e in _expect:
            if (isinstance(_e, dict) and _e.get("name", "") == _gn
                    and _e.get("alpn", "") == _ga):
                _sug = {"dest": _e.get("dest")}
                if _gn:
                    _sug = {"name": _gn, **_sug}
                if _ga:
                    _sug = {**_sug, "alpn": _ga}
                break
        _warns.append({
            "field": "fallbacks", "reason": "no_group_default",
            "name": _gn, "alpn": _ga, "suggested": _sug,
            "message": "回落分组 (name=%r, alpn=%r) 里有带 path 的条目，却没有同组 "
                       "path 为空的默认回落。内核按 (name, alpn, path) 三级精确匹配"
                       "（不是按数组顺序），该组其它 path 的请求会被直接断开："
                       "failed to find the default \"path\" config。"
                       "修法：同组再补一条不带 path 的回落，例如 %s"
                       "（dest 换成你真正想落的地方）。"
                       % (_gn, _ga, json.dumps(_sug, ensure_ascii=False))})
if _warns:
    _out["warnings"] = _warns
print("OK\t" + json.dumps(_out, ensure_ascii=False))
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
      # ------------------------------------------------ 回执: used_defaults / effective
      # 契约要求"哪些是你没填、我替你决定的"可见（对应 S-UI 的 generateSecrets，
      # 但更诚实）。派生值来自预置表**现算**，不在适配层写死一遍 flow/security。
      local _spec _k _v _r _i=0 _epreset="${preset:-1}"
      local _etr="" _esec="" _eflow="" _eenh=""
      _spec="$(_kctl_preset_spec "$ROOT/conf/lib/preset.sh" "$proto" 2>/dev/null)"
      # 取第 _epreset 个预置行 → 第 2/3/6 列（传输/安全层/加密增强）。
      # 纯参数扩展（`${x#*|}` / `${x%%|*}`），不 fork cut/awk：本机 fork+exec 很贵，
      # 一次 create 多花 200ms 不值得。列语义与 cut -f 一致（缺列=空串）。
      while IFS=$'\t' read -r _k _v; do
        [[ "$_k" == "ROW" ]] || continue
        _i=$((_i + 1))
        [[ "$_i" == "$_epreset" ]] || continue
        _r="${_v#*|}"
        _etr="${_r%%|*}"; _r="${_r#*|}"
        _esec="${_r%%|*}"; _r="${_r#*|}"
        _r="${_r#*|}"; _r="${_r#*|}"
        _eenh="${_r%%|*}"
        break
      done <<< "$_spec"
      case "$proto:$_etr" in
        vless:raw|vless:tcp)
          if [[ "$_esec" == "reality" || "$_eenh" == *vision* ]]; then
            _eflow="xtls-rprx-vision"
          fi ;;
      esac

      local -a _ud=()
      local _sup=",$supplied,"
      local _f
      for _f in preset port tier tag ech; do
        case "$_sup" in *",$_f,"*) ;; *) _ud+=("$_f") ;; esac
      done
      if [[ "$_esec" == "reality" ]]; then
        case "$_sup" in *",dest,"*) ;; *) _ud+=(dest) ;; esac
        case "$_sup" in *",reality_key,"*|*",reality_pub,"*) ;; *) _ud+=(reality_keypair) ;; esac
      elif [[ "$_esec" == "tls" ]]; then
        case "$_sup" in *",cert,"*) ;; *) _ud+=(cert) ;; esac
        case "$_sup" in *",domain,"*) ;; *) _ud+=(domain) ;; esac
      fi
      if [[ "$_etr" == "xhttp" ]]; then
        case "$_sup" in *",xhttp_mode,"*) ;; *) _ud+=(xhttp_mode) ;; esac
      fi
      # 回落: 只有"这条预置本来就能回落"时, "不回落"才算我替你决定的 ——
      # reality / none / nginx 档上它根本不是选项, 报出来就是噪音。
      # 字段名用**现在的** schema 名（fallbacks 数组；老键 fallback_dest 也算给了）。
      if [[ "$_esec" == "tls" && "$_etr" != "" && "${tier:-cdn}" == "cdn" \
            && ( "$proto" == "vless" || "$proto" == "trojan" ) ]]; then
        case "$_sup" in
          *",fallbacks,"*|*",fallback_dest,"*) ;;
          *) _ud+=(fallbacks) ;;
        esac
      fi
      case "$proto" in
        vless|vmess)       case "$_sup" in *",uuid,"*) ;; *) _ud+=(uuid) ;; esac ;;
        trojan|hysteria2)  case "$_sup" in *",password,"*) ;; *) _ud+=(password) ;; esac ;;
        shadowsocks)
          case "$_sup" in *",method,"*) ;; *) _ud+=(method) ;; esac
          case "$_sup" in *",password,"*) ;; *) _ud+=(password) ;; esac ;;
        socks|http)
          case "$_sup" in *",user,"*) ;; *) _ud+=(user) ;; esac
          case "$_sup" in *",password,"*) ;; *) _ud+=(password) ;; esac ;;
      esac
      local _udcsv; _udcsv="$(IFS=,; printf '%s' "${_ud[*]:-}")"

      emit "$(python3 - \
        "$_service" "$_udcsv" "$_etr" "$_esec" "$_eflow" "$_eenh" \
        "${preset:-}" "${tier:-}" "$masked" "$overridden" "$efftsv" \
        "${data#OK$'\t'}" "${fb_dest:-}" <<'PY'
import json, sys

(service, udcsv, etr, esec, eflow, eenh, preset, tier, masked,
 overridden, efftsv) = sys.argv[1:12]
d = json.loads(sys.argv[12])     # 数据走 argv: stdin 已被 heredoc 程序占用
fb_dest = (sys.argv[13] if len(sys.argv) > 13 else "").strip()
d["service"] = service
d["used_defaults"] = [x for x in udcsv.split(",") if x]
# effective = 这次**实际生效**的字段: proto/port/tag 用内核回来的真实值
# （端口可能是内核自动挑的、tag 可能是内核自动命名的），其余用合并后的入参 +
# 由预置派生的只读值。凭据一律不回显（"<auto>"/"<provided>"）。
eff = {"proto": d.get("protocol"), "preset": preset or "1",
       "port": d.get("port"), "tier": tier or "cdn",
       "tag": d.get("node")}
for k, v in (("transport", etr), ("security", esec), ("flow", eflow), ("enh", eenh)):
    if v:
        eff[k] = v
# 调用方显式给的非密字段（proto/port/tier/tag 已在上面用内核回来的真实值，这里只补
# 其余：domain/dest/cert/xhttp_mode/ech/method/user …）
for line in (efftsv or "").splitlines():
    k, _, v = line.partition("\t")
    if k and k not in ("proto", "port", "tier", "tag") and v != "":
        eff[k] = v
try:
    eff.update(json.loads(masked) if masked else {})
except Exception:
    pass
# 预置决定的那几项"内核会替你生成"的值：只在真的相关时出现
if esec == "reality":
    eff.setdefault("reality_key", "<auto>")
    eff.setdefault("reality_pub", "<auto>")
elif esec == "tls" and not eff.get("cert"):
    eff["cert"] = "<auto>"
d["effective"] = eff

# ---- 回落 (fallbacks): 回执里的值**已经由上面的片段复核产出** --------------
#
# 谁也别在这里再写一遍：data.fallback（老键）与 data.fallbacks（新键，含
# source/requested/applied/entries/dropped）都是**从落盘片段里读回来的真值**，
# 在 create 的成功分支前面由"片段逐条对拍"那一步生成。这里只补 effective：
#   · 老键 fallback_dest：把生效的默认回落回显进去（字符串，与老回执同型）;
#   · 新键 fallbacks：回显**生效条数**（数组本身放在 data.fallbacks.entries，
#     effective 里再放一遍会让回执膨胀一倍）。
_fbeff = d.get("fallbacks") or {}
if d.get("fallback", {}).get("applied") and d["fallback"].get("dest"):
    eff["fallback_dest"] = d["fallback"]["dest"]
elif (fb_dest or d.get("fallbacks_source")) and _fbeff.get("requested"):
    eff["fallback_dest"] = fb_dest or "<dropped:%s>" % (_fbeff.get("dropped") or "?")
if _fbeff:
    eff["fallbacks"] = _fbeff.get("applied")

# ---- REALITY shortId: 如实回执, 并在为空时把限制写在回执里 ----
# 空 shortId 在 xray 里是**合法**的 (infra/conf/transport_security.go:135-146
# 只拦 len>16 与非十六进制; 空串 hex 解码成全零 sid, 仍校验 REALITY 公钥),
# 单用户场景就是对的 —— 所以内核不为它编一个假 sid。代价是它不能区分多用户,
# 这一点必须在回执里说清 (报告 §7 F-5: 以前只有一句"能用但偏弱", 没有回执)。
if esec == "reality":
    _sid = d.get("short_id")
    d["short_id"] = "" if _sid is None else str(_sid)
    if d["short_id"] == "":
        _n = "REALITY shortId 为空串 (shortIds: [\"\"])：xray 合法 —— 解成全零 sid，"
        _n += "仍校验 REALITY 公钥；只适用于单用户/单客户端，多用户区分要用非空 8 位十六进制 sid。"
        _notes = [x for x in (d.get("notes") or []) if x]
        if not any("shortId" in x for x in _notes):
            _notes.append(_n)
        d["notes"] = _notes
elif d.get("short_id") is None:
    d.pop("short_id", None)

meta = {"schema": 1, "project": "xray"}
if overridden:
    # 后写者赢: 简写覆盖了 params 的同名键 —— 回执必须说清是哪几个
    meta["merged"] = [x for x in overridden.split(",") if x]
d["meta"] = meta
print(json.dumps(d, ensure_ascii=False))
PY
)" "created" ;;
    ERRFB$'\t'*)
      # 回落被要了、片段里却没有（或与请求不一致）—— 这是**参数层面**的失败
      # （回落目标不可用 / mknode 的监听守卫丢弃了它），不是内部错误：
      # exit 2，data.field 指到调用方真正写的那个键（fallbacks 或 fallback_dest）。
      local fbwhy="${data#ERRFB$'\t'}"
      JSON=1
      _json_fail INVALID_ARGUMENT \
        "$fbwhy —— 回落没有落进配置。先让回落目标（网站/反代）在本机那个端口上跑起来再建节点（探测者拿到 502 比不回落更显眼），或这次不填回落。" \
        "$(python3 -c 'import json,sys
print(json.dumps({"field":sys.argv[1],"reason":"not_in_fragment","expected":sys.argv[2]},ensure_ascii=False))' "${_fb_field:-fallbacks}" "${_fb_expect:-[]}")" 2 ;;
    *)
      local why="$data"
      [[ "$why" == ERR$'\t'* ]] && why="${why#ERR$'\t'}"
      JSON=1
      _json_fail INTERNAL "创建结果复核失败: ${why:-无输出}${tail3:+ | $tail3}" "null" 1 ;;
  esac
}

# =============================================================== server upgrade
# `kctl.sh server upgrade [--to <ver>] [--dry-run] [--status] --json`
#
# 契约：handoff/design-2026-12-09/UPGRADE-CONTRACT.md
# 用户原话：「更新内核导致无法运行时要自动回退、明确告诉我是升级导致的、
#           有日志、Web 能看到。」
#
# 三条不许妥协的规矩（契约「铁律」）：
#   1. 先备份再动：二进制 + conf/ + 单元文件；备份不成就**不升级**（fail-closed）。
#   2. 验证必须来自真实状态：`systemctl is-active`、单元该有的端口真的在听
#      （`_kctl_port_probe` 三态：测不了 ≠ 没在听）、内核自己
#      `xray run -test -confdir` 的退出码。任一项不过 → 自动回滚 → **再验一次**。
#   3. 回滚失败不许假装：state=failed + ROLLBACK_FAILED + 人话说"需要人工介入"。
#
# ★ 升级动作**不另造下载器**：唯一入口是仓库既有的 `bin/xray_install.sh`
#   （面板 xray-panel.sh:665 的「安装/更新内核」调的就是它；`install.sh
#   server update` 只是 exec 进**交互式**面板，无人值守用不了，所以不用它）。
#   本文件不下载、不解压、不校验任何内核包 —— 那部分只有一份实现，在安装器里。
#
# ★ 为什么整块塞在 kctl.sh 而不放 tools/：install.sh 的 kctl_land() 只把
#   **kctl.sh 这一个文件**落到安装根（install.sh:495-556）。放到 tools/ 的
#   辅助文件在生产机上根本不存在 —— 那样写出来的命令只在开发机上能用。
#
# ★ 三个"假的成功"这里必须挡住：
#   ① 端口"测不了"当成"在听" → 不判死（三态），但不给 true；
#   ② 升级前服务就已经不健康 → 回滚后 message 必须说清"不是升级造成的"
#      （归因不能栽赃，见 `_kctl_upgrade_preexisting_note`）；
#   ③ 安装器退出码 0 但版本没变 / 没装到 --to 指定的版本 → 不当成功。

# 系统里那个单元文件在哪（找不到就返回 1）。`_kctl_has_unit` 实现同一件事，
# 这里多返回路径 —— 备份/还原单元文件需要具体路径。
_kctl_unit_path() { # <unit 名> -> 绝对路径
  local u="${1:-xrayls.service}" d
  [[ -n "${KCTL_UNIT_DIR:-}" && -f "$KCTL_UNIT_DIR/$u" ]] && { printf '%s' "$KCTL_UNIT_DIR/$u"; return 0; }
  for d in /etc/systemd/system /run/systemd/system /lib/systemd/system \
           /usr/lib/systemd/system /usr/local/lib/systemd/system; do
    [[ -f "$d/$u" ]] && { printf '%s' "$d/$u"; return 0; }
  done
  return 1
}

# 单元的 ExecStart 指向的二进制 —— "正在跑的那个"，比任何路径猜测都权威。
_kctl_unit_execstart() { # <unit> -> 可执行文件路径
  local u="${1:-xrayls.service}" line="" f=""
  line="$(systemctl show -p ExecStart --value "$u" 2>/dev/null)"
  f="$(printf '%s' "$line" | sed -n 's/.*path=\([^ ;]*\).*/\1/p' | head -1)"
  if [[ -z "$f" ]]; then
    f="$(_kctl_unit_path "$u" 2>/dev/null || true)"
    [[ -n "$f" ]] && f="$(sed -n 's/^ExecStart=\([^ ]*\).*/\1/p' "$f" 2>/dev/null | head -1)"
  fi
  [[ -n "$f" ]] || return 1
  f="${f#[-@:+!]}"                      # ExecStart=-/path（容错前缀）要去掉
  printf '%s' "$f"
}

# 单元实际加载的配置目录（-confdir）。升级/验证都按**单元读的那个目录**，
# 不按 $ROOT/conf 猜 —— 自定义安装位置时两者可能不同。
_kctl_unit_confdir() { # <unit> -> 路径
  local u="${1:-xrayls.service}" line="" d=""
  line="$(systemctl show -p ExecStart --value "$u" 2>/dev/null)"
  if [[ -z "$line" ]]; then
    local p; p="$(_kctl_unit_path "$u" 2>/dev/null || true)"
    [[ -n "$p" ]] && line="$(cat "$p" 2>/dev/null)"
  fi
  d="$(printf '%s' "$line" | grep -o -- '-confdir[= ][^ ;"]*' | head -1 | sed 's/^-confdir[= ]//')"
  [[ -n "$d" ]] || return 1
  printf '%s' "$d"
}

# 内核二进制：XRAY_BIN → 单元 ExecStart → $XRAY_BASE/xrayls → $ROOT/xrayls → ...
_kctl_kernel_bin() {
  local c
  if _kctl_has_unit "xrayls.service"; then
    c="$(_kctl_unit_execstart "xrayls.service" 2>/dev/null || true)"
    [[ -n "$c" && -x "$c" ]] && { printf '%s' "$c"; return 0; }
  fi
  for c in "${XRAY_BIN:-}" "${XRAY_BASE:-}/xrayls" "$ROOT/xrayls" \
           "$ROOT/bin/xray" /usr/local/bin/xray /usr/bin/xray; do
    [[ -n "$c" && -x "$c" ]] && { printf '%s' "$c"; return 0; }
  done
  return 1
}

# 内核版本。xray 两种写法都吃过（`version` 与 `-version`），都试。
_kctl_kernel_version() { # <bin> -> 版本号（拿不到打 unknown 并返回 1）
  local b="${1:-}" v=""
  [[ -n "$b" && -x "$b" ]] || { printf 'unknown'; return 1; }
  v="$(timeout 15 "$b" version 2>/dev/null | head -1 | awk '{print $2; exit}')"
  [[ -z "$v" ]] && v="$(timeout 15 "$b" -version 2>/dev/null | head -1 | awk '{print $2; exit}')"
  [[ -z "$v" ]] && { printf 'unknown'; return 1; }
  printf '%s' "$v"
  return 0
}

# 远端 latest 版本号。★ **从安装器自己的源码里取出 URL**（XRAY_REPO_API），
# 不在这里抄一份 —— 抄一份就是第二份真相，早晚和安装器漂移。
# 拿不到就返回 1（离线/限流）：这不是失败，只是"目标版本未知"。
_kctl_upgrade_latest_version() { # <installer 路径> -> stdout 版本号
  # 返回：0=拿到 / 1=没有安装器文件 / 2=安装器里没有 latest 地址 / 7=查询失败
  local inst="${1:-}" api="" tag=""
  [[ -n "$inst" && -f "$inst" ]] || return 1
  api="$(grep -oE 'https?://[A-Za-z0-9._:/-]+/releases/latest' "$inst" 2>/dev/null | head -1)"
  [[ -n "$api" ]] || return 2
  tag="$(curl -fsSL --max-time 12 "$api" 2>/dev/null | grep -m1 '"tag_name"' | cut -d'"' -f4)"
  tag="${tag#v}"
  [[ "$tag" =~ ^[0-9][0-9A-Za-z._-]*$ ]] || return 7
  printf '%s' "$tag"
  return 0
}

# conf 里声明的 inbound 端口（只认数字端口，区间/占位不猜）。
# 每行 "端口<TAB>tcp|udp<TAB>tag"；端口去重。
_kctl_upgrade_ports() { # <confdir>
  python3 - "${1:-}" <<'PY'
import glob, json, os, sys
confdir = sys.argv[1] if len(sys.argv) > 1 else ""
rows, seen = [], set()
files = sorted(glob.glob(os.path.join(confdir, "*.json"))) if confdir else []
for path in files:
    try:
        doc = json.load(open(path, encoding="utf-8"))
    except Exception:
        continue
    if not isinstance(doc, dict):
        continue
    base = os.path.basename(path)[:-5]
    for ib in (doc.get("inbounds") or []):
        if not isinstance(ib, dict):
            continue
        port = ib.get("port")
        if isinstance(port, str) and port.isdigit():
            port = int(port)
        if not isinstance(port, int) or not (0 < port < 65536):
            continue                      # 端口区间 / "env.PORT" 之类：不猜
        # UDP 类协议必须按 UDP 探 —— 漏一个就会把"其实是 UDP"的 inbound 当 TCP 去连，
        # 结果永远连不上、判定"端口未监听"、进而把一次成功的升级判成失败并回滚。
        # RN 实战：本机 hysteria-01 只监听 UDP 25503，旧名单漏了 hysteria(v1) →
        # 该机器上**任何** xray 升级都会假回滚（rollback_failed）。
        _proto = str(ib.get("protocol") or "").lower()
        kind = "udp" if _proto in ("wireguard", "hysteria", "hysteria2", "tuic") else "tcp"
        tag = str(ib.get("tag") or base)
        key = (port, kind, tag)
        if key in seen:
            continue
        seen.add(key)
        rows.append((port, kind, tag))
for port, kind, tag in rows:
    print("%d\t%s\t%s" % (port, kind, tag))
PY
}

# ---------------------------------------------------------------- 验证（真实状态）
# 打印一行紧凑 JSON：
#   unit_active   null=不适用 / true / false
#   port_listening null=测不了或不适用 / true / false
#   config_valid  「xray run -test -confdir」退出码
#   healthy       三项里"必判项"是否全过；failed[] 说明哪几项没过（归因用）
#
# 判据口径（与 `server config validate` 的差别，故意的）：
#   validate 是**只读诊断**，口径是 rc==0 且输出里有 "Configuration OK."；
#   这里要做"要不要自动回滚"的决定，用**内核自己的退出码**为准（安装器
#   xray_install.sh:458 也是这么判的）—— 各版本 xray 的成功横幅不统一，
#   按横幅判会在正常升级上误触发回滚，那是拿用户的可用性换死板。
#
# 端口三态复用 `_kctl_port_probe`：1="确认不在听" 才算异常；2="本机测不了"
# （容器里没有 netlink / /proc/net 是空的）不判死，只如实标 null。
_kctl_upgrade_verify_json() { # <confdir> <bin> <unit> -> 单行 JSON
  local conf="${1:-}" bin="${2:-}" unit="${3:-xrayls.service}"
  local upath="" uexist=0 uactive=""
  upath="$(_kctl_unit_path "$unit" 2>/dev/null || true)"
  [[ -n "$upath" ]] && uexist=1
  if (( uexist )); then
    uactive="$(timeout 20 systemctl is-active "$unit" 2>/dev/null | tr -d '[:space:]')"
    [[ -n "$uactive" ]] || uactive="unknown"
  fi
  local rows="" probes="" p k t rc
  rows="$(_kctl_upgrade_ports "$conf" 2>/dev/null || true)"
  while IFS=$'\t' read -r p k t; do
    [[ -n "${p:-}" ]] || continue
    _kctl_port_probe "$p" "$k"; rc=$?
    probes="${probes}${p}:${k}:${rc}:${t};"
  done <<< "$rows"
  local crc=1 ctail=""
  if [[ -z "$bin" ]]; then
    crc=127; ctail="找不到内核二进制：无法执行 xray run -test"
  elif [[ ! -x "$bin" ]]; then
    crc=126; ctail="内核二进制不可执行：$bin"
  elif [[ ! -d "$conf" ]]; then
    crc=126; ctail="配置目录不存在：$conf"
  else
    # stderr 并进 stdout：内核自己的行序保留，末尾就是结论
    ctail="$(timeout 120 "$bin" run -test -confdir "$conf" 2>&1)"; crc=$?
  fi
  python3 - "$uexist" "$uactive" "$unit" "$conf" "$bin" "$probes" "$crc" "$ctail" <<'PY'
import json, sys
uexist, uactive, unit, conf, binp, probes, crc, ctail = sys.argv[1:9]
uexist = (uexist == "1")
try:
    crc = int(crc)
except Exception:
    crc = 1
ports = []
for item in (probes or "").split(";"):
    if not item:
        continue
    parts = item.split(":")
    if len(parts) < 4:
        continue
    port, kind, rc, tag = parts[0], parts[1], parts[2], ":".join(parts[3:])
    ports.append({"port": int(port) if port.isdigit() else port,
                  "kind": kind,
                  "probe": int(rc) if rc.lstrip("-").isdigit() else -1,
                  "tag": tag})
notes = []
unit_active = None
if uexist:
    unit_active = (uactive == "active")
    if not unit_active:
        notes.append("unit %s 当前是 %s（不是 active）" % (unit, uactive or "unknown"))
else:
    notes.append("本机没有 %s 单元文件：不重启服务，unit/端口两项不据此判死" % unit)

rs = [p["probe"] for p in ports]
port_listening = None
if not ports:
    notes.append("conf 里没有带数字端口的 inbound：无法做端口断言")
elif any(r == 1 for r in rs):
    port_listening = False
    notes.append("端口未监听：%s" % ", ".join(str(p["port"]) for p in ports if p["probe"] == 1))
elif all(r == 0 for r in rs):
    port_listening = True
elif all(r == 2 for r in rs):
    notes.append("本机测不了端口监听状态（无 netlink / 无 /proc/net）：不判死")
else:
    notes.append("部分端口测不了、只有部分是确定的：不据此判死")
if port_listening is False and not uexist:
    port_listening = None
    notes.append("没有 systemd 单元，端口不在听不能归因于升级：不判死")

config_valid = (crc == 0)
if not config_valid:
    notes.append("xray run -test 退出码 %d" % crc)
failed = []
if unit_active is False:
    failed.append("unit")
if port_listening is False:
    failed.append("port")
if not config_valid:
    failed.append("config")
print(json.dumps({"unit_active": unit_active,
                  "port_listening": port_listening,
                  "config_valid": config_valid,
                  "healthy": not failed,
                  "failed": failed,
                  "unit": unit,
                  "unit_exists": uexist,
                  "unit_state": (uactive or None) if uexist else None,
                  "confdir": conf,
                  "kernel_bin": binp or None,
                  "config_rc": crc,
                  "config_output_tail": (ctail or "").strip()[-600:],
                  "ports": ports,
                  "notes": notes}, ensure_ascii=False))
PY
}

# 失败判据的人话（message 里必须说清"哪项 verify 没过"）
_kctl_upgrade_failed_desc() { # <verify-json>
  printf '%s' "${1:-}" | python3 -c '
import json, sys
raw = sys.stdin.read().strip()
try:
    d = json.loads(raw) if raw else {}
except Exception:
    d = {}
names = {"unit": "unit xrayls 未 active", "port": "端口未监听",
         "config": "xray run -test 未通过"}
failed = list(d.get("failed") or [])
if not failed:
    for k, v in (("unit", d.get("unit_active")), ("port", d.get("port_listening")),
                 ("config", d.get("config_valid"))):
        if v is False:
            failed.append(k)
print("、".join(names.get(x, x) for x in failed) or "未知项")' 2>/dev/null || printf '未知项'
}

# 升级前就有的问题要单独点出来 —— 否则一次"本来就坏"的状态会被算成升级的锅。
# 只在"同一项升级前后都不通过"时给附注。
_kctl_upgrade_preexisting_note() { # <pre-json> <post-json>
  printf '%s\n%s\n' "${1:-}" "${2:-}" | python3 -c '
import json, sys
lines = sys.stdin.read().split("\n")
def load(s):
    try:
        return json.loads(s) if s.strip() else {}
    except Exception:
        return {}
pre, post = load(lines[0]), load(lines[1]) if len(lines) > 1 else {}
names = {"unit": "unit 未 active", "port": "端口未监听", "config": "xray run -test 未通过"}
both = [x for x in (post.get("failed") or []) if x in (pre.get("failed") or [])]
if not both:
    print("")
else:
    print("；注意：升级前 %s 就已经不通过，该问题不是本次升级造成的" %
          "、".join(names.get(x, x) for x in both))' 2>/dev/null || true
}

# 等端口起来（只等，不下结论；结论一律由 verify 给）
_kctl_upgrade_wait_ports() { # <confdir> [tries]
  local conf="${1:-}" tries="${2:-20}" i rows p k t rc pending
  rows="$(_kctl_upgrade_ports "$conf" 2>/dev/null || true)"
  [[ -n "$rows" ]] || return 0
  for ((i = 0; i < tries; i++)); do
    pending=0
    while IFS=$'\t' read -r p k t; do
      [[ -n "${p:-}" ]] || continue
      _kctl_port_probe "$p" "$k"; rc=$?
      (( rc == 1 )) && pending=1
    done <<< "$rows"
    (( pending == 0 )) && return 0
    sleep 0.5
  done
  return 0
}

# 重启单元：0=已重启 1=重启失败 2=本机没有这个单元（不适用，不是失败）
_kctl_upgrade_restart() { # <unit>
  local unit="${1:-xrayls.service}" i st
  _kctl_has_unit "$unit" || return 2
  timeout 90 systemctl restart "$unit" >/dev/null 2>&1 || return 1
  for i in $(seq 1 20); do
    st="$(timeout 10 systemctl is-active "$unit" 2>/dev/null | tr -d '[:space:]')"
    [[ "$st" == "active" ]] && return 0
    sleep 0.5
  done
  return 1
}

# 还原备份。**只覆盖备份里有的文件，不删除升级期间新增的文件** ——
# 回滚是"退回去"，不是"删掉用户这期间建的东西"（铁律 5：不删用户数据）。
# 代价是"新版本多写进去的坏片段会留下来"，这种情形由回滚后的**再验证**发现，
# 然后如实报 ROLLBACK_FAILED（宁可报需要人工介入，也不悄悄 rm 用户的 conf）。
_kctl_upgrade_restore() { # <backupdir> <bin> <confdir> <unit> <unitpath>
  local bdir="$1" bin="$2" conf="$3" unit="${4:-}" upath="${5:-}"
  local restored="" err="" bb=""
  KCTL_UPGRADE_RESTORED=""
  KCTL_UPGRADE_RESTORE_ERR=""
  bb="$(ls -1 "$bdir/bin" 2>/dev/null | head -1)"
  if [[ -n "$bb" && -n "$bin" ]]; then
    if cp -f "$bdir/bin/$bb" "$bin" 2>/dev/null; then
      chmod +x "$bin" 2>/dev/null || true
      restored="${restored}binary,"
    else
      err="二进制写不回 $bin"
    fi
  elif [[ -n "$bb" ]]; then
    err="备份里有内核二进制，但升级前没有可还原的路径"
  fi
  if [[ -z "$err" && -d "$bdir/conf" ]]; then
    mkdir -p "$conf" 2>/dev/null || true
    if cp -a "$bdir/conf/." "$conf/" 2>/dev/null; then
      restored="${restored}conf,"
    else
      err="配置目录写不回 $conf"
    fi
  fi
  if [[ -z "$err" && -n "$upath" && -f "$bdir/unit/$unit" ]]; then
    if cp -f "$bdir/unit/$unit" "$upath" 2>/dev/null; then
      restored="${restored}unit,"
      timeout 60 systemctl daemon-reload >/dev/null 2>&1 || true
    else
      err="单元文件写不回 $upath"
    fi
  fi
  KCTL_UPGRADE_RESTORED="${restored%,}"
  KCTL_UPGRADE_RESTORE_ERR="$err"
  [[ -z "$err" ]]
}

# 升级备份只留最近 5 份（一个二进制 30-40MB；与 bin/xray_install.sh 的
# CORE_BACKUP_KEEP=5 同一口径）。删的是**我们自己生成的升级备份**，不是用户数据。
_kctl_upgrade_prune_backups() { # [keep]
  local keep="${1:-5}" dir="$ROOT/backup/upgrade" n=0 d
  [[ -d "$dir" ]] || return 0
  while IFS= read -r d; do
    [[ -n "$d" ]] || continue
    n=$((n + 1))
    (( n > keep )) && rm -rf "$d" 2>/dev/null
  done < <(ls -1dt "$dir"/* 2>/dev/null)
  return 0
}

# ---------------------------------------------------- 结果组装 / 升级日志（写盘）
# 分隔符用 TAB 的 key/value 暂存文件：结果字段多（含两个嵌套 JSON），
# 用 bash 拼 JSON 迟早被引号咬；用 argv 又要 20 个位置参数。
_KCTL_UP_FILE=""
_kctl_up_reset() {
  _KCTL_UP_FILE="$(mktemp -t kctl-upgrade-kv.XXXXXX 2>/dev/null)" \
    || _KCTL_UP_FILE="/tmp/.kctl-upgrade-kv.$$"
  : > "$_KCTL_UP_FILE" 2>/dev/null || true
}
_kctl_up_set() { # <key> <value>
  local k="$1" v="${2:-}"
  v="$(printf '%s' "$v" | tr '\n\t' '  ')"   # 值里绝不能带 TAB/换行（TSV）
  printf '%s\t%s\n' "$k" "$v" >> "$_KCTL_UP_FILE" 2>/dev/null || true
}

# 组装最终 data + 追加一行升级日志 + 输出 "code<TAB>exit<TAB>message<TAB>data"
# 日志字段严格按契约：ts/from/to/state/cause/verify/backup/actor，
# 保留最近 50 条（超了滚动删最旧），**永不清空** —— 这是"这个项目需要更新"的证据链。
_kctl_upgrade_emit() {
  local out="" code="" ec="" msg="" data=""
  out="$(python3 - "$_KCTL_UP_FILE" <<'PY'
import json, os, sys, time

kvpath = sys.argv[1]
kv = {}
try:
    with open(kvpath, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            line = line.rstrip("\n")
            if not line:
                continue
            k, _, v = line.partition("\t")
            kv[k] = v
except OSError:
    kv = {}


def g(key, default=""):
    v = kv.get(key)
    return default if v is None else v


def jload(raw):
    raw = (raw or "").strip()
    if not raw or raw == "null":
        return None
    try:
        return json.loads(raw)
    except Exception:
        return None


verify = jload(g("verify"))
if not isinstance(verify, dict):
    verify = {}
pre = jload(g("pre_verify"))
state = g("state") or "failed"
frm = g("from") or "unknown"
to = g("to") or "unknown"
bdir = g("backup")
journal = g("journal")
try:
    now = int(g("ts") or 0)
except Exception:
    now = 0
if not now:
    now = int(time.time())
steps = [s for s in (g("steps") or "").split(",") if s]

data = {"kernel": "xray", "from": frm, "to": to, "state": state,
        "backup": bdir or None, "steps": steps, "verify": verify,
        "journal": journal or None, "ts": now}
if isinstance(pre, dict):
    data["pre_verify"] = pre
for key in ("upgrade_path", "install_log"):
    if g(key):
        data[key] = g(key)
if g("duration"):
    try:
        data["duration_s"] = round(float(g("duration")), 2)
    except Exception:
        pass
if g("changed") in ("0", "1"):
    data["changed"] = (g("changed") == "1")
if g("cause") == "upgrade":
    data["cause"] = "upgrade"
if g("rolled_back_to"):
    data["rolled_back_to"] = g("rolled_back_to")
    data["rolled_back"] = (g("rolled_back") == "1")
    data["cause"] = g("cause") or "upgrade"
if g("rollback_ok") in ("0", "1"):
    data["rollback"] = {"ok": (g("rollback_ok") == "1"),
                        "restored": [x for x in (g("restored") or "").split(",") if x],
                        "error": g("rollback_error") or None}
rv = jload(g("rollback_verify"))
if isinstance(rv, dict) and "rollback" in data:
    data["rollback"]["verify"] = rv
if g("setup_error"):
    data["reason"] = g("setup_error")

rec = {"ts": now, "from": frm, "to": to, "state": state,
       "cause": g("cause") or ("ok" if state == "ok" else ""),
       "verify": {k: verify.get(k) for k in
                  ("unit_active", "port_listening", "config_valid")},
       "backup": bdir or "", "actor": g("actor") or "kctl"}
jerr = ""
if journal:
    try:
        old = []
        if os.path.isfile(journal):
            with open(journal, encoding="utf-8", errors="replace") as fh:
                old = [x.rstrip("\n") for x in fh if x.strip()]
        old.append(json.dumps(rec, ensure_ascii=False))
        if len(old) > 50:
            old = old[-50:]                 # 滚动保留最近 50 条，永不整体清空
        os.makedirs(os.path.dirname(journal) or ".", exist_ok=True)
        tmp = journal + ".kctl-tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            fh.write("\n".join(old) + "\n")
        os.replace(tmp, journal)
    except Exception as exc:               # 日志写不进去不能吃掉升级结论
        jerr = str(exc)[:200]
if jerr:
    data["journal_error"] = jerr

code = g("code") or ("OK" if state == "ok" else "INTERNAL")
ec = g("exit") or ("0" if code == "OK" else "1")
msg = g("msg") or ("upgraded %s → %s" % (frm, to) if state == "ok" else "upgrade failed")
print("\t".join([code, ec, msg.replace("\t", " "),
                 json.dumps(data, ensure_ascii=False)]))
PY
)" || out=""
  if [[ -z "$out" ]]; then
    JSON=1; _json_fail INTERNAL "升级结果组装失败（内部错误）" "null" 1
  fi
  IFS=$'\t' read -r code ec msg data <<< "$out"
  local jf="$_KCTL_UP_FILE"
  [[ -n "$jf" ]] && rm -f "$jf" 2>/dev/null
  if [[ "$code" == "OK" ]]; then
    emit "$data" "$msg"
  else
    JSON=1; _json_fail "$code" "$msg" "$data" "$ec"
  fi
}

# ------------------------------------------------------------------ --status
# 只读升级日志，**不执行任何升级**。面板靠它回答"上次升级怎么了"。
cmd_server_upgrade_status() {
  local journal="$ROOT/upgrade-history.jsonl" bin="" cur="unknown"
  bin="$(_kctl_kernel_bin 2>/dev/null || true)"
  [[ -n "$bin" ]] && cur="$(_kctl_kernel_version "$bin" 2>/dev/null || printf 'unknown')"
  local data="" msg="ok"
  data="$(python3 - "$journal" "$cur" <<'PY'
import json, os, sys
path, cur = sys.argv[1], sys.argv[2]
recs = []
if os.path.isfile(path):
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                d = json.loads(line)
            except Exception:
                continue                    # 半截行（写盘被打断）不该让整条命令失败
            if isinstance(d, dict):
                recs.append(d)
print(json.dumps({"kernel": "xray", "current": cur or "unknown",
                  "journal": path, "count": len(recs),
                  "last": recs[-1] if recs else None,
                  "history": recs[-20:]}, ensure_ascii=False))
PY
)" || data=""
  [[ -n "$data" ]] || { JSON=1; _json_fail INTERNAL "读取升级日志失败: $journal" "null" 1; }
  [[ -s "$journal" ]] || msg="还没有任何升级记录"
  emit "$data" "$msg"
}

# ------------------------------------------------------------- server upgrade
cmd_server_upgrade() {
  local to="" dry=0 want_status=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --to)      _need_val "$1" "$#" "${2:-}"; to="$2";   shift 2 ;;
      --dry-run) dry=1;        shift ;;
      --status)  want_status=1; shift ;;
      --json)    JSON=1;       shift ;;
      *) JSON=1; _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2 ;;
    esac
  done
  [[ -d "$ROOT/conf" ]] || { JSON=1; _json_fail UNSUPPORTED "服务端未安装（缺少 conf/ 目录）" "null" 3; }
  if [[ -n "$to" && ! "$to" =~ ^[0-9A-Za-z][0-9A-Za-z._-]*$ ]]; then
    JSON=1; _json_fail INVALID_ARGUMENT "版本号不合法: $to（只要 0-9A-Za-z . _ -）" "null" 2
  fi
  if (( want_status )); then
    if [[ -n "$to" || $dry -eq 1 ]]; then
      JSON=1; _json_fail INVALID_ARGUMENT "--status 只读日志，不能与 --to/--dry-run 同时使用" "null" 2
    fi
    cmd_server_upgrade_status
    return 0
  fi
  _kctl_upgrade_execute "$to" "$dry"
}

_kctl_upgrade_execute() { # <to> <dry-run>
  local to="${1:-}" dry="${2:-0}"
  local unit="xrayls.service" journal="$ROOT/upgrade-history.jsonl"
  local bin="" conf="" upath="" installer="" entry="bin/xray_install.sh"
  local from="unknown" target="" target_known=0
  local actor="${KCTL_ACTOR:-${PCC_ACTOR:-kctl}}"

  actor="$(printf '%s' "$actor" | tr -d '\t\n\r' | cut -c1-64)"
  [[ -n "$actor" ]] || actor="kctl"
  bin="$(_kctl_kernel_bin 2>/dev/null || true)"
  conf="$(_kctl_upgrade_confdir 2>/dev/null || printf '%s' "$ROOT/conf")"
  upath="$(_kctl_unit_path "$unit" 2>/dev/null || true)"
  from="$(_kctl_kernel_version "$bin" 2>/dev/null || printf 'unknown')"
  local c
  for c in "$ROOT/bin/xray_install.sh" "$_script_dir/bin/xray_install.sh"; do
    [[ -f "$c" ]] && { installer="$c"; break; }
  done
  # ★ target 与 requested 必须分开：target 是"安装器**会**装到的版本"（它自己
  # 解析的 latest），requested 是用户 --to 要的版本。合成一个变量的话，
  # 「--to 只能是 latest」那条守卫就永远成立不了 —— 实测踩过：--to 26.99.99
  # 会照样跑升级，然后拿 26.99.99 当"目标版本"记账，等于默认自己能钉版本。
  local requested="$to" latest="" lrc=0 lerr=""
  latest="$(_kctl_upgrade_latest_version "$installer")"; lrc=$?
  case "$lrc" in
    0) target_known=1 ;;
    2) lerr="安装器源码里找不到 releases/latest 地址" ;;
    1) lerr="没有可用的安装器文件" ;;
    *) lerr="查询 latest 失败（离线 / GitHub 限流 / 返回不可解析）" ;;
  esac
  [[ -n "$latest" ]] && target_known=1
  if [[ -n "$requested" ]]; then target="$requested"; else target="$latest"; fi

  # ---- --dry-run：只报告"能不能升 / 当前·目标版本 / 会重启什么"，一个字节都不动 ----
  if (( dry )); then
    local can="true" why=""
    if [[ -z "$installer" ]]; then
      can="false"; why="本机找不到 bin/xray_install.sh（仓库唯一的非交互升级入口）"
    fi
    if [[ -n "$to" && "$to" != "$from" ]]; then
      if (( target_known == 0 )); then
        can="false"
        why="拿不到远端 latest 版本号（$lerr），无法确认安装器会装到 $to；本仓入口只能装 latest"
      elif [[ "$latest" != "$to" ]]; then
        can="false"
        why="本仓库升级入口只装 GitHub latest（现在是 $latest），要钉到 $to 必须另造下载器 —— 适配层不做"
      fi
    fi
    local ddata=""
    ddata="$(python3 - "$from" "$target" "$target_known" "$installer" "$entry" \
                        "$unit" "$upath" "$conf" "$bin" "$journal" "$can" "$why" <<'PY'
import json, subprocess, sys
(frm, target, tknown, inst, entry, unit, upath, conf, binp, journal,
 can, why) = sys.argv[1:13]
active = None
if upath:
    try:
        active = subprocess.run(["systemctl", "is-active", unit], capture_output=True,
                                text=True, timeout=20).stdout.strip() or "unknown"
    except Exception:
        active = "unknown"
print(json.dumps({
    "kernel": "xray", "current": frm,
    "target": target or None, "target_known": tknown == "1",
    "can_upgrade": can == "true",
    "reason": why or None,
    "upgrade_path": inst or None, "entry": entry,
    "would": {"backup": "二进制 + %s + 单元文件 %s" % ((conf or "conf/"),
               ("/" + unit) if upath else "（本机没有）"),
              "restart": ("systemctl restart " + unit) if upath else "不重启（本机没有该单元）",
              "download": "由 %s 自己完成（本适配层不下载）" % (entry if inst else "（无入口）"),
              "verify": "is-active + 端口监听(_kctl_port_probe) + xray run -test -confdir"},
    "unit": {"name": unit, "exists": bool(upath), "active": active,
             "confdir": conf, "file": upath or None},
    "kernel_bin": binp or None,
    "journal": journal}, ensure_ascii=False))
PY
)"
    [[ -n "$ddata" ]] || { JSON=1; _json_fail INTERNAL "dry-run 组装失败" "null" 1; }
    if [[ "$can" == "true" ]]; then
      emit "$ddata" "dry-run: 可以升级"
    else
      emit "$ddata" "dry-run: 当前不能升级 —— $why"
    fi
    return 0
  fi

  # ---- 入口缺失：如实报 UNSUPPORTED(3)，绝不假装升级成功 ----
  if [[ -z "$installer" ]]; then
    JSON=1
    _json_fail UNSUPPORTED \
"本仓库没有可用的非交互升级入口：$ROOT/bin/xray_install.sh 与 $_script_dir/bin/xray_install.sh 都不存在。缺的是 bin/xray_install.sh —— 面板 xray-panel.sh 的「安装/更新内核」调的就是它；install.sh 的 server update 只是 exec 进交互式面板，无人值守跑不了。把 bin/xray_install.sh 放到安装根后重试" \
      "$(python3 - "$from" "$to" "$conf" "$journal" <<'PY'
import json, sys
frm, to, conf, journal = sys.argv[1:5]
print(json.dumps({"kernel": "xray", "current": frm,
                  "target": to or None, "state": "failed",
                  "confdir": conf, "journal": journal,
                  "missing": "bin/xray_install.sh"}, ensure_ascii=False))
PY
)" 3
  fi

  # ---- --to 的可行性必须在动任何东西之前判死 ----
  if [[ -n "$to" && "$to" != "$from" ]]; then
    if (( target_known == 0 )); then
      JSON=1
      _json_fail UNSUPPORTED \
"拿不到远端 latest 版本号（$lerr），无法确认 $installer 会装到 $to。本仓库升级入口只能装 latest —— 要钉版本必须另造下载器，适配层不做。请去掉 --to 或恢复网络后重试" \
        "$(python3 -c 'import json,sys;print(json.dumps({"kernel":"xray","current":sys.argv[1],"target":sys.argv[2],"target_known":False}))' "$from" "$to")" 3
    fi
    if [[ "$latest" != "$to" ]]; then
      JSON=1
      _json_fail UNSUPPORTED \
"$installer 只能装 GitHub latest（现在是 $latest），装不到指定的 $to。要钉版本必须另造下载器 —— 适配层不做（不做假升级）。当前 $from，可直接 server upgrade 升到 $latest" \
        "$(python3 -c 'import json,sys;print(json.dumps({"kernel":"xray","current":sys.argv[1],"latest":sys.argv[2],"requested":sys.argv[3],"target_known":True}))' "$from" "$latest" "$to")" 3
    fi
  fi

  # ---- 已经在目标版本上：不备份、不动，只把当前真实状态报给你 ----
  if [[ -n "$to" && "$to" == "$from" ]]; then
    local vnoop; vnoop="$(_kctl_upgrade_verify_json "$conf" "$bin" "$unit")"
    _kctl_up_reset
    _kctl_up_set code OK; _kctl_up_set exit 0; _kctl_up_set state ok
    _kctl_up_set from "$from"; _kctl_up_set to "$from"
    _kctl_up_set changed 0; _kctl_up_set cause ""
    _kctl_up_set verify "$vnoop"; _kctl_up_set pre_verify "$vnoop"
    _kctl_up_set backup ""; _kctl_up_set steps ""
    _kctl_up_set upgrade_path "$installer"; _kctl_up_set journal "$journal"
    _kctl_up_set actor "$actor"; _kctl_up_set ts "$(date +%s)"
    _kctl_up_set msg "已经是 $from，无需升级（已复核当前状态）"
    _kctl_upgrade_emit
    return 0
  fi

  # ---- 并发保护：两个升级同时跑会把备份/回滚搅在一起 ----
  local lockf="$ROOT/.upgrade.lock"
  if command -v flock >/dev/null 2>&1; then
    exec 8>"$lockf" 2>/dev/null || true
    if ! flock -n 8 2>/dev/null; then
      JSON=1
      _json_fail CONFLICT "另一个升级正在进行（$lockf 被占用），本次不执行" "null" 5
    fi
  fi

  local t0; t0="$(date +%s)"
  local pre=""; pre="$(_kctl_upgrade_verify_json "$conf" "$bin" "$unit")"

  # ================= 1) 备份（fail-closed：备不成就不升级） =================
  local bname="${from}-to-${target:-latest}"
  bname="$(printf '%s' "$bname" | tr -c '0-9A-Za-z._-' '-')"
  local bdir
  bdir="$ROOT/backup/upgrade/$(date +%Y%m%d-%H%M%S)-${bname}"
  local berr="" bbin=""
  local steps="backup"
  if ! mkdir -p "$bdir/bin" "$bdir/conf" "$bdir/unit" 2>/dev/null; then
    berr="建不出备份目录 $bdir（磁盘满 / 权限不足？）"
  fi
  if [[ -z "$berr" ]]; then
    if [[ -n "$bin" && -f "$bin" ]]; then
      bbin="$(basename "$bin")"
      if cp -f "$bin" "$bdir/bin/$bbin" 2>/dev/null && chmod +x "$bdir/bin/$bbin" 2>/dev/null; then
        # 备份出来的二进制必须真的能跑 —— 跑不起来的备份不是回滚源
        _kctl_kernel_version "$bdir/bin/$bbin" >/dev/null 2>&1 \
          || berr="备份出来的内核二进制无法执行，不能当回滚源"
      else
        berr="内核二进制备份失败: $bin"
      fi
    elif [[ -n "$bin" ]]; then
      berr="内核路径存在但不是普通文件: $bin"
    fi
  fi
  if [[ -z "$berr" && -d "$conf" ]]; then
    cp -a "$conf/." "$bdir/conf/" 2>/dev/null || berr="配置目录备份失败: $conf"
    if [[ -z "$berr" ]]; then
      local n_src n_dst
      n_src="$(find "$conf" -type f 2>/dev/null | wc -l | tr -d ' ')"
      n_dst="$(find "$bdir/conf" -type f 2>/dev/null | wc -l | tr -d ' ')"
      [[ "$n_src" == "$n_dst" ]] \
        || berr="配置目录备份不完整（$n_dst/$n_src 个文件）"
    fi
  fi
  if [[ -z "$berr" && -n "$upath" ]]; then
    cp -f "$upath" "$bdir/unit/$unit" 2>/dev/null || berr="单元文件备份失败: $upath"
  fi
  if [[ -z "$berr" ]]; then
    python3 - "$bdir/meta.json" "$bin" "$bbin" "$conf" "$upath" "$from" \
             "$target" "$installer" "$actor" <<'PY' >/dev/null 2>&1 || true
import json, sys, time
path, binp, bbin, conf, upath, frm, target, inst, actor = sys.argv[1:10]
json.dump({"ts": int(time.time()), "kernel": "xray", "bin": binp or None,
           "backup_bin": bbin or None, "confdir": conf, "unit_file": upath or None,
           "from": frm, "target": target or None, "installer": inst, "actor": actor},
          open(path, "w", encoding="utf-8"), ensure_ascii=False, indent=1)
PY
  fi
  if [[ -n "$berr" ]]; then
    _kctl_up_reset
    _kctl_up_set code BACKUP_FAILED; _kctl_up_set exit 1; _kctl_up_set state failed
    _kctl_up_set from "$from"; _kctl_up_set to "${target:-latest}"
    _kctl_up_set cause "backup failed: $berr"
    _kctl_up_set verify "$pre"; _kctl_up_set pre_verify "$pre"
    _kctl_up_set backup ""; _kctl_up_set steps "$steps"
    _kctl_up_set upgrade_path "$installer"; _kctl_up_set journal "$journal"
    _kctl_up_set actor "$actor"; _kctl_up_set ts "$(date +%s)"
    _kctl_up_set setup_error "$berr"
    _kctl_up_set msg "备份失败，已中止升级（一个字节都没改）：$berr。先备份再动是铁律，备份不成不许升级"
    _kctl_upgrade_emit
    return 0
  fi

  # ================= 2) 安装：原样交给仓库既有入口 =================
  # 非交互：</dev/null（安装器在无 tty 时不该停在等输入）+ 总时限。
  # 目标目录通过它自己的开关传（XRAY_INSTALL_DIR），适配层不复制它的路径知识。
  local logdir="$ROOT/log" ilog=""
  mkdir -p "$logdir" 2>/dev/null || logdir=""
  if [[ -n "$logdir" ]]; then
    ilog="$logdir/upgrade-$(date +%Y%m%d-%H%M%S).log"
  else
    ilog="$(mktemp -t kctl-upgrade.XXXXXX 2>/dev/null)" || ilog="/tmp/kctl-upgrade.$$.log"
  fi
  local itimeout="${KCTL_UPGRADE_TIMEOUT:-900}" irc=0
  steps="${steps},install"
  ( cd "$ROOT" && XRAY_INSTALL_DIR="$ROOT" timeout "$itimeout" \
      bash "$installer" >"$ilog" 2>&1 </dev/null )
  irc=$?
  local ilog_tail
  ilog_tail="$(tail -6 "$ilog" 2>/dev/null | tr '\n' ' ' | cut -c1-400)"

  # 内核可能被换到别的路径（安装器自己决定落点）→ 重新解析
  local newbin="" newver="unknown"
  newbin="$(_kctl_kernel_bin 2>/dev/null || true)"
  [[ -n "$newbin" ]] && newver="$(_kctl_kernel_version "$newbin" 2>/dev/null || printf 'unknown')"

  # ================= 3) 重启 + 4) 验证（真实状态） =================
  local rst=0 rstep=""
  _kctl_upgrade_restart "$unit"; rst=$?
  case "$rst" in
    0) rstep="restarted" ;;
    2) rstep="skipped-no-unit" ;;
    *) rstep="failed" ;;
  esac
  [[ "$rstep" == "restarted" ]] && _kctl_upgrade_wait_ports "$conf"
  steps="${steps},restart($rstep),verify"
  local post; post="$(_kctl_upgrade_verify_json "$conf" "$newbin" "$unit")"
  local healthy=0
  healthy="$(printf '%s' "$post" | python3 -c 'import json,sys
try:
    print("1" if json.load(sys.stdin).get("healthy") else "0")
except Exception:
    print("0")' 2>/dev/null || echo 0)"
  local dur=$(( $(date +%s) - t0 ))
  local changed=1
  [[ "$newver" == "$from" ]] && changed=0

  # ---- 升级后健康：再核两个"假的成功" ----
  if [[ "$healthy" == "1" ]]; then
    # ① --to 指定了版本，就必须真的装到那个版本
    if [[ -n "$to" && "$newver" != "$to" ]]; then
      _kctl_upgrade_rollback "$installer" "$journal" "$actor" "$bin" "$conf" \
        "$unit" "$upath" "$bdir" "$from" "$newver" "$post" "$pre" "$ilog" \
        "$steps" "$dur" "安装器没有装到指定的 $to（实际装成了 $newver）" 1
      return 0
    fi
    # ② 安装器退出码非 0 却"看起来健康"：不记成功，如实报依赖/下载失败
    if [[ $irc -ne 0 ]]; then
      _kctl_up_reset
      _kctl_up_set code DEPENDENCY_MISSING; _kctl_up_set exit 7
      _kctl_up_set state failed
      _kctl_up_set from "$from"; _kctl_up_set to "${target:-$newver}"
      _kctl_up_set cause "installer exit $irc"
      _kctl_up_set verify "$post"; _kctl_up_set pre_verify "$pre"
      _kctl_up_set backup "$bdir"; _kctl_up_set steps "$steps"
      _kctl_up_set upgrade_path "$installer"; _kctl_up_set install_log "$ilog"
      _kctl_up_set journal "$journal"; _kctl_up_set actor "$actor"
      _kctl_up_set ts "$(date +%s)"; _kctl_up_set duration "$dur"
      _kctl_up_set changed "$changed"
      _kctl_up_set setup_error "installer exit $irc"
      _kctl_up_set msg "升级没完成（安装器退出码 $irc）：${ilog_tail:-无输出}。当前内核 $newver 仍在运行且校验通过，本次未回滚（没坏到需要回滚）；安装日志 $ilog"
      _kctl_upgrade_emit
      return 0
    fi
    _kctl_up_reset
    _kctl_up_set code OK; _kctl_up_set exit 0; _kctl_up_set state ok
    _kctl_up_set from "$from"; _kctl_up_set to "$newver"
    _kctl_up_set cause ""; _kctl_up_set changed "$changed"
    _kctl_up_set verify "$post"; _kctl_up_set pre_verify "$pre"
    _kctl_up_set backup "$bdir"; _kctl_up_set steps "$steps"
    _kctl_up_set upgrade_path "$installer"; _kctl_up_set install_log "$ilog"
    _kctl_up_set journal "$journal"; _kctl_up_set actor "$actor"
    _kctl_up_set ts "$(date +%s)"; _kctl_up_set duration "$dur"
    if [[ "$changed" == "1" ]]; then
      _kctl_up_set msg "upgraded $from → $newver（verify 三项通过）"
    else
      _kctl_up_set msg "安装器判定已是最新（$newver），内核未变；verify 三项通过"
    fi
    _kctl_upgrade_prune_backups 5
    _kctl_upgrade_emit
    return 0
  fi

  # ================= 失败：自动回滚 =================
  local whydesc; whydesc="$(_kctl_upgrade_failed_desc "$post")"
  _kctl_upgrade_rollback "$installer" "$journal" "$actor" "$bin" "$conf" \
    "$unit" "$upath" "$bdir" "$from" "$newver" "$post" "$pre" "$ilog" \
    "$steps" "$dur" "$whydesc" 0
  return 0
}

# 回滚 + 回滚后再验证 + 记账。pinned_miss=1 表示"版本没装对"（不是服务坏了）。
_kctl_upgrade_rollback() { # installer journal actor bin conf unit upath bdir
                           # from newver post pre ilog steps dur why pinned_miss
  local installer="$1" journal="$2" actor="$3" bin="$4" conf="$5" unit="$6"
  local upath="$7" bdir="$8" from="$9" newver="${10}" post="${11}" pre="${12}"
  local ilog="${13}" steps="${14}" dur="${15}" why="${16}" pinned_miss="${17:-0}"
  local rrest=0
  steps="${steps},rollback"
  _kctl_upgrade_restore "$bdir" "$bin" "$conf" "$unit" "$upath"; rrest=$?
  local restored="$KCTL_UPGRADE_RESTORED" rerr="$KCTL_UPGRADE_RESTORE_ERR"
  local rst2=0
  _kctl_upgrade_restart "$unit" >/dev/null 2>&1; rst2=$?
  [[ "$rst2" == "0" ]] && _kctl_upgrade_wait_ports "$conf"
  steps="${steps},restart,verify"
  local rbin="" rver="unknown" post2=""
  rbin="$(_kctl_kernel_bin 2>/dev/null || true)"
  [[ -n "$rbin" ]] && rver="$(_kctl_kernel_version "$rbin" 2>/dev/null || printf 'unknown')"
  post2="$(_kctl_upgrade_verify_json "$conf" "$rbin" "$unit")"
  # 还原后的**实际**内核版本要核对：cp 失败/被别的东西盖回去都要能看见
  local rver_note=""
  if [[ "$rver" != "unknown" && "$rver" != "$from" ]]; then
    rver_note="（注意：还原后实际内核版本是 $rver，不是 $from，请核对）"
  fi
  local healthy2=0
  healthy2="$(printf '%s' "$post2" | python3 -c 'import json,sys
try:
    print("1" if json.load(sys.stdin).get("healthy") else "0")
except Exception:
    print("0")' 2>/dev/null || echo 0)"

  if (( rrest != 0 )); then
    _kctl_up_reset
    _kctl_up_set code ROLLBACK_FAILED; _kctl_up_set exit 1; _kctl_up_set state failed
    _kctl_up_set from "$from"; _kctl_up_set to "$newver"
    _kctl_up_set cause "upgrade"
    _kctl_up_set verify "$post"; _kctl_up_set pre_verify "$pre"
    _kctl_up_set rollback_verify "$post2"
    _kctl_up_set backup "$bdir"; _kctl_up_set steps "$steps"
    _kctl_up_set upgrade_path "$installer"; _kctl_up_set install_log "$ilog"
    _kctl_up_set journal "$journal"; _kctl_up_set actor "$actor"
    _kctl_up_set ts "$(date +%s)"; _kctl_up_set duration "$dur"
    _kctl_up_set rollback_ok 0; _kctl_up_set restored "$restored"
    _kctl_up_set rollback_error "$rerr"
    _kctl_up_set setup_error "rollback failed: $rerr"
    _kctl_up_set msg "回滚失败（$rerr）：升级后服务未起来（$why），而备份也没能还原（已还原：${restored:-无}）。**需要人工介入**：备份在 $bdir，安装日志 $ilog，升级日志 $journal"
    _kctl_upgrade_emit
    return 0
  fi

  if [[ "$healthy2" == "1" ]]; then
    local pnote=""; pnote="$(_kctl_upgrade_preexisting_note "$pre" "$post")"
    _kctl_up_reset
    _kctl_up_set code ROLLED_BACK; _kctl_up_set exit 1; _kctl_up_set state rolled_back
    _kctl_up_set from "$from"; _kctl_up_set to "$newver"
    _kctl_up_set cause "upgrade"
    _kctl_up_set verify "$post"; _kctl_up_set pre_verify "$pre"
    _kctl_up_set rollback_verify "$post2"
    _kctl_up_set backup "$bdir"; _kctl_up_set steps "$steps"
    _kctl_up_set upgrade_path "$installer"; _kctl_up_set install_log "$ilog"
    _kctl_up_set journal "$journal"; _kctl_up_set actor "$actor"
    _kctl_up_set ts "$(date +%s)"; _kctl_up_set duration "$dur"
    _kctl_up_set rollback_ok 1; _kctl_up_set restored "$restored"
    _kctl_up_set rolled_back_to "$from"; _kctl_up_set rolled_back 1
    if [[ "$pinned_miss" == "1" ]]; then
      _kctl_up_set msg "已回滚到 $from（本次失败由升级导致：$why）。变更已全部撤销，服务按 $from 重新验证通过$rver_note；备份 $bdir，安装日志 $ilog"
    else
      _kctl_up_set msg "升级后服务未起来，已回滚到 $from（本次故障由升级导致：$why）$pnote。回滚后已重新验证通过$rver_note；备份 $bdir，安装日志 $ilog"
    fi
    _kctl_upgrade_emit
    return 0
  fi

  # 回滚动作本身成功，但服务仍然不健康 → 不许假装
  local whydesc2; whydesc2="$(_kctl_upgrade_failed_desc "$post2")"
  local wsuffix=""
  [[ "$whydesc2" != "$why" ]] && wsuffix="（升级后那次失败是：$why）"
  _kctl_up_reset
  _kctl_up_set code ROLLBACK_FAILED; _kctl_up_set exit 1; _kctl_up_set state failed
  _kctl_up_set from "$from"; _kctl_up_set to "$newver"
  _kctl_up_set cause "upgrade"
  _kctl_up_set verify "$post"; _kctl_up_set pre_verify "$pre"
  _kctl_up_set rollback_verify "$post2"
  _kctl_up_set backup "$bdir"; _kctl_up_set steps "$steps"
  _kctl_up_set upgrade_path "$installer"; _kctl_up_set install_log "$ilog"
  _kctl_up_set journal "$journal"; _kctl_up_set actor "$actor"
  _kctl_up_set ts "$(date +%s)"; _kctl_up_set duration "$dur"
  _kctl_up_set rollback_ok 1; _kctl_up_set restored "$restored"
  _kctl_up_set rolled_back_to "$from"; _kctl_up_set rolled_back 0
  _kctl_up_set setup_error "still unhealthy after rollback: $whydesc2"
  _kctl_up_set msg "回滚后仍然不健康：已把 $from 的二进制/配置/单元还原（${restored:-无}）并重启，但 $whydesc2$wsuffix$rver_note。**需要人工介入**：备份 $bdir，安装日志 $ilog，升级日志 $journal。注意回滚只还原备份里有的文件，升级期间新增的配置不会被删除（$conf 下多出来的片段请人工确认）"
  _kctl_upgrade_emit
  return 0
}

# --------------------------------------------------------- server firewall status/plan
# 只读探测/计划：不写任何规则、不改任何节点行为。PCC 侧用来决定是否展示/启用防火墙
# 联动能力。检测顺序优先 catSafety（与 conf/hysteria2.sh 现有联动口径一致）。
# plan 仅计算后端/命令/是否已放行/引用风险，不执行。
cmd_server_firewall() {
  local act="${1:-}"; shift || true
  case "$act" in
    status|plan) ;;
    "" ) act="status" ;;
    *) JSON=1; _json_fail UNSUPPORTED "server firewall ${act} 未实现（当前只支持 status/plan；不提供 apply）" "null" 3 ;;
  esac

  local name="" op="" port="" proto="tcp"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name)  _need_val "$1" "$#" "${2:-}"; name="$2"; shift 2 ;;
      --op)    _need_val "$1" "$#" "${2:-}"; op="$2"; shift 2 ;;
      --port)  _need_val "$1" "$#" "${2:-}"; port="$2"; shift 2 ;;
      --proto) _need_val "$1" "$#" "${2:-}"; proto="$2"; shift 2 ;;
      --json)  JSON=1; shift ;;
      *) JSON=1; _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2 ;;
    esac
  done

  if [[ "$act" == "plan" ]]; then
    [[ -n "$op" ]] || { JSON=1; _json_fail INVALID_ARGUMENT "server firewall plan 需要 --op allow|deny" "null" 2; }
    case "$op" in allow|deny) ;; *) JSON=1; _json_fail INVALID_ARGUMENT "--op 仅支持 allow|deny" "null" 2 ;; esac
    [[ -n "$port" ]] || { JSON=1; _json_fail INVALID_ARGUMENT "server firewall plan 需要 --port <1-65535>" "null" 2; }
    [[ "$port" =~ ^[0-9]+$ && "$port" -ge 1 && "$port" -le 65535 ]] || { JSON=1; _json_fail INVALID_ARGUMENT "--port 必须是 1-65535 的整数" "null" 2; }
    case "$proto" in tcp|udp|both) ;; *) JSON=1; _json_fail INVALID_ARGUMENT "--proto 仅支持 tcp|udp|both" "null" 2 ;; esac
  fi

  emit "$(python3 - "$act" "$name" "$op" "$port" "$proto" "$ROOT" <<'PY'
import json, os, shutil, subprocess, sys

act = sys.argv[1]
name = sys.argv[2] or None
op = sys.argv[3] or None
port_s = sys.argv[4] or None
proto = sys.argv[5] or "tcp"
root = sys.argv[6]

def has(cmd):
    return shutil.which(cmd) is not None

def run(args, timeout=3):
    try:
        r = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
        return r.returncode, (r.stdout or "").strip(), (r.stderr or "").strip()
    except Exception as e:
        return 127, "", str(e)[:160]

is_root = (os.geteuid() == 0)

# --- catSafety (优先) ---
catsafety_cli = has("catSafety")
catsafety_api = os.path.isfile("/opt/catSafety/api.sh")
catsafety_available = bool(catsafety_cli or catsafety_api)
catsafety_detail = []
if catsafety_cli:
    catsafety_detail.append("catSafety CLI")
if catsafety_api:
    catsafety_detail.append("/opt/catSafety/api.sh")
catsafety = {
    "available": catsafety_available,
    "cli": catsafety_cli,
    "api_sh": catsafety_api,
    "detail": " ".join(catsafety_detail) if catsafety_detail else "not found",
}

# --- ufw ---
ufw_bin = has("ufw")
ufw_active = False
ufw_detail = "not found"
ufw_status_out = ""
if ufw_bin:
    rc, out, _ = run(["ufw", "status"])
    ufw_status_out = out
    ufw_active = ("Status: active" in out)
    ufw_detail = "active" if ufw_active else ("inactive" if rc == 0 else "present")
ufw = {"available": ufw_bin, "active": ufw_active, "detail": ufw_detail}

# --- firewalld ---
firewall_cmd = has("firewall-cmd")
firewalld_running = False
firewalld_detail = "not found"
if firewall_cmd:
    rc, out, _ = run(["firewall-cmd", "--state"])
    firewalld_running = (rc == 0 and out.strip() == "running")
    firewalld_detail = "running" if firewalld_running else ("present" if rc == 0 else "present/not-running")
firewalld = {"available": firewall_cmd, "running": firewalld_running, "detail": firewalld_detail}

# --- nft ---
nft_bin = has("nft")
nft_detail = "not found"
nft_works = False
if nft_bin:
    rc, _, _ = run(["nft", "list", "tables"])
    nft_works = (rc == 0)
    nft_detail = "usable" if nft_works else "present"
nft = {"available": nft_bin, "usable": nft_works, "detail": nft_detail}

# --- iptables ---
iptables_bin = has("iptables")
iptables_detail = "not found"
iptables_works = False
if iptables_bin:
    rc, _, _ = run(["iptables", "-S"])
    iptables_works = (rc == 0)
    iptables_detail = "usable" if iptables_works else "present"
iptables = {"available": iptables_bin, "usable": iptables_works, "detail": iptables_detail}

# 选择后端：优先 catSafety；然后 ufw(激活)/firewalld(运行中)/nft/iptables。
# 这是"状态探测/计划"的推荐后端，不代表已写任何规则。
backend = "none"
reason = ""
writable = False
notes = []

if catsafety_available:
    backend = "catSafety"
    writable = bool(is_root)  # 能否实际执行取决于 catSafety 自身权限/状态；这里只做保守探测
    reason = "检测到 catSafety（优先）" + ("；当前为 root，可尝试调用" if is_root else "；当前非 root，写入能力未知/受限")
    if not is_root:
        notes.append("catSafety 已检测到，但当前进程非 root；实际写入需按 catSafety 权限模型判定")
elif ufw_bin and ufw_active:
    backend = "ufw"
    writable = bool(is_root)
    reason = "ufw 已安装且处于 active" + ("；当前为 root" if is_root else "；当前非 root，不可写")
elif firewall_cmd and firewalld_running:
    backend = "firewalld"
    writable = bool(is_root)
    reason = "firewalld 已安装且 running" + ("；当前为 root" if is_root else "；当前非 root，不可写")
elif nft_bin and nft_works:
    backend = "nft"
    writable = bool(is_root)
    reason = "nft 已安装且可用" + ("；当前为 root" if is_root else "；当前非 root，不可写")
elif iptables_bin and iptables_works:
    backend = "iptables"
    writable = bool(is_root)
    reason = "iptables 已安装且可用" + ("；当前为 root" if is_root else "；当前非 root，不可写")
elif nft_bin:
    backend = "nft"
    writable = False
    reason = "nft 已安装但探测命令未成功" + ("；当前为 root" if is_root else "；当前非 root")
    notes.append("nft 命令存在但 `nft list tables` 未成功（可能缺权限/内核支持）")
elif iptables_bin:
    backend = "iptables"
    writable = False
    reason = "iptables 已安装但探测命令未成功" + ("；当前为 root" if is_root else "；当前非 root")
    notes.append("iptables 命令存在但 `iptables -S` 未成功（可能缺权限/内核支持）")
else:
    backend = "none"
    writable = False
    reason = "未检测到可用防火墙后端（catSafety/ufw/firewalld/nft/iptables）"

notes.append("只读探测：未修改任何防火墙规则")
notes.append("检测顺序：catSafety > ufw(active) > firewalld(running) > nft > iptables")

if act == "status":
    notes.append("本命令不提供 apply；plan 为只读计算（见 server firewall plan）")
    out = {
        "name": name,
        "backend": backend,
        "writable": writable,
        "reason": reason,
        "notes": notes,
        "detection_order": ["catSafety", "ufw", "firewalld", "nft", "iptables"],
        "backends": {
            "catSafety": catsafety,
            "ufw": ufw,
            "firewalld": firewalld,
            "nft": nft,
            "iptables": iptables,
        },
    }
    print(json.dumps(out, ensure_ascii=False))
    sys.exit(0)

# --- plan（只读）：复用上面的后端探测，不写任何规则 ---
# 参数已在 bash 层校验；这里做防御性校验。
def _bad(msg, field=None, value=None):
    err = {"ok": False, "code": "INVALID_ARGUMENT", "message": msg,
           "data": {"field": field, "value": value} if field else None}
    print(json.dumps(err, ensure_ascii=False))
    sys.exit(0)

if op not in ("allow", "deny"):
    _bad("--op 仅支持 allow|deny", "op", op)
try:
    port = int(port_s or "")
except Exception:
    port = -1
if not (1 <= port <= 65535):
    _bad("--port 必须是 1-65535 的整数", "port", port_s)
if proto not in ("tcp", "udp", "both"):
    _bad("--proto 仅支持 tcp|udp|both", "proto", proto)

protos = ["tcp", "udp"] if proto == "both" else [proto]

# 引用风险（只读）：扫描 conf/*.json 是否引用该端口（节点监听/配置中出现该端口值）。
port_refs = []
conf_dir = os.path.join(root, "conf")
if os.path.isdir(conf_dir):
    needle = str(port)
    for fn in sorted(os.listdir(conf_dir)):
        if not fn.endswith('.json'):
            continue
        fp = os.path.join(conf_dir, fn)
        try:
            txt = open(fp, 'r', encoding='utf-8', errors='ignore').read()
        except Exception:
            continue
        if ('"port": ' + needle) in txt or ('"port":' + needle) in txt or ('"port": "' + needle + '"') in txt:
            port_refs.append({"file": fp, "match": "port"})
        elif (':' + needle + '"') in txt:
            port_refs.append({"file": fp, "match": "endpoint"})

reference_risk = {
    "level": "high" if (port_refs and op == "deny") else ("medium" if port_refs else "low"),
    "port_referenced_in_conf": bool(port_refs),
    "refs": port_refs[:20],
    "note": ("该端口在 conf/*.json 中出现过引用；deny/close 可能影响现有节点/服务" if (port_refs and op == "deny")
             else ("该端口在 conf/*.json 中出现过引用；执行前请确认影响范围" if port_refs
             else "未在 conf/*.json 中发现该端口的直接引用（粗略扫描，非完整语义分析）")),
}

# 已放行检查（只读、best-effort）
def check_already_allowed_one(p, pr):
    # 返回 (bool|None, detail)
    if backend == "catSafety":
        if catsafety_cli:
            for args in (["catSafety", "port", "list"], ["catSafety", "status"]):
                rc, out, err = run(args, timeout=4)
                if rc == 0 and out:
                    hay = out.lower()
                    token = str(p)
                    if token in hay and (pr in hay or ("tcp" not in hay and "udp" not in hay)):
                        return None, {"method": " ".join(args), "result": "port mentioned (ambiguous)", "evidence": out[:300]}
                    return False, {"method": " ".join(args), "result": "port not mentioned", "evidence": out[:300]}
            return None, {"method": "catSafety port list/status", "result": "unknown (no readable list output)"}
        return None, {"method": "catSafety api.sh", "result": "unknown (no CLI list command)"}
    if backend == "ufw":
        if not ufw_bin:
            return None, {"method": "ufw status", "result": "ufw not found"}
        rc, out, _ = run(["ufw", "status"])
        if rc != 0:
            return None, {"method": "ufw status", "result": "ufw status failed"}
        needle = f"{p}/{pr}".lower()
        for line in out.splitlines():
            l = line.strip().lower()
            if needle in l and "allow" in l:
                return True, {"method": "ufw status", "result": "allow rule present", "evidence": line.strip()[:200]}
        return False, {"method": "ufw status", "result": "no allow rule matched"}
    if backend == "firewalld":
        if not firewall_cmd:
            return None, {"method": "firewall-cmd --query-port", "result": "firewall-cmd not found"}
        rc, out, err = run(["firewall-cmd", "--query-port=" + f"{p}/{pr}"])
        if rc == 0:
            return True, {"method": f"firewall-cmd --query-port={p}/{pr}", "result": "yes", "evidence": (out or "yes")[:200]}
        if rc == 1:
            return False, {"method": f"firewall-cmd --query-port={p}/{pr}", "result": "no", "evidence": (out or err or "no")[:200]}
        return None, {"method": f"firewall-cmd --query-port={p}/{pr}", "result": "unknown", "evidence": (out or err)[:200]}
    if backend == "iptables":
        if not iptables_bin:
            return None, {"method": "iptables -C", "result": "iptables not found"}
        rc, out, err = run(["iptables", "-C", "INPUT", "-p", pr, "--dport", str(p), "-j", "ACCEPT"])
        if rc == 0:
            return True, {"method": f"iptables -C INPUT -p {pr} --dport {p} -j ACCEPT", "result": "rule present"}
        if rc == 1:
            return False, {"method": f"iptables -C INPUT -p {pr} --dport {p} -j ACCEPT", "result": "rule not present"}
        return None, {"method": "iptables -C", "result": "unknown", "evidence": (err or out)[:200]}
    if backend == "nft":
        if not nft_bin:
            return None, {"method": "nft list ruleset", "result": "nft not found"}
        rc, out, err = run(["nft", "list", "ruleset"], timeout=4)
        if rc != 0:
            return None, {"method": "nft list ruleset", "result": "nft list ruleset failed", "evidence": (err or out)[:200]}
        token_port = f"dport {p}"
        if token_port in out and pr in out:
            return None, {"method": "nft list ruleset", "result": "port/proto mentioned (ambiguous)", "evidence": token_port}
        return False, {"method": "nft list ruleset", "result": "no obvious dport match"}
    return None, {"method": "none", "result": "no backend"}

already_allowed = []
for pr in protos:
    v, detail = check_already_allowed_one(port, pr)
    already_allowed.append({"proto": pr, "already_allowed": v, "detail": detail})

# 计划命令（只读计算，不执行）
def plan_commands_for(backend_name, p, pr, op_name):
    # 按 xray 现有约定：allow=open(放行)；deny=close(撤销放行/关闭)，不是插入黑名单拒绝。
    if backend_name == "catSafety":
        action = "open" if op_name == "allow" else "close"
        primary = ["catSafety", "port", action, "xray", str(p), "--proto", pr, "--family", "both"]
        fallback = ["catSafety", "port", action, "xray", str(p), "--proto", pr]
        api_note = "若无 catSafety CLI 但有 /opt/catSafety/api.sh：source 后调用 " + ("catsafety_open" if op_name == "allow" else "catsafety_close") + " xray " + pr + ":" + str(p) + " [--family both]"
        return {
            "backend": "catSafety",
            "semantic": "open_allow" if op_name == "allow" else "close_allow",
            "commands": [primary, fallback],
            "api_fallback": api_note,
            "notes": ["按 conf/hysteria2.sh 现有 catSafety 契约计算", "优先 --family both，失败再兼容不带 --family"],
        }
    if backend_name == "ufw":
        if op_name == "allow":
            return {
                "backend": "ufw",
                "semantic": "open_allow",
                "commands": [["ufw", "allow", f"{p}/{pr}"]],
                "notes": ["与现有 xray_fw_open 的 ufw 分支一致"],
            }
        return {
            "backend": "ufw",
            "semantic": "close_allow",
            "commands": [["ufw", "delete", "allow", f"{p}/{pr}"]],
            "notes": ["现有 xray 脚本在无 catSafety 时对 close/撤销采取保守跳过（避免误伤通用规则）；此为等价手工参考命令，不会自动执行"],
            "manual_review_recommended": True,
        }
    if backend_name == "firewalld":
        if op_name == "allow":
            return {
                "backend": "firewalld",
                "semantic": "open_allow",
                "commands": [["firewall-cmd", "--zone=public", f"--add-port={p}/{pr}", "--permanent"], ["firewall-cmd", "--reload"]],
                "notes": ["与现有 xray_fw_open 的 firewalld 分支一致"],
            }
        return {
            "backend": "firewalld",
            "semantic": "close_allow",
            "commands": [["firewall-cmd", "--zone=public", f"--remove-port={p}/{pr}", "--permanent"], ["firewall-cmd", "--reload"]],
            "notes": ["现有 xray 脚本在无 catSafety 时对 close/撤销采取保守跳过（避免误伤通用规则）；此为等价手工参考命令，不会自动执行"],
            "manual_review_recommended": True,
        }
    if backend_name == "iptables":
        if op_name == "allow":
            return {
                "backend": "iptables",
                "semantic": "open_allow",
                "commands": [["sh", "-c", f"iptables -C INPUT -p {pr} --dport {p} -j ACCEPT || iptables -I INPUT -p {pr} --dport {p} -j ACCEPT"]],
                "notes": ["与现有 xray_fw_open 的 iptables 分支一致（先检查再插入）"],
            }
        return {
            "backend": "iptables",
            "semantic": "close_allow",
            "commands": [["sh", "-c", f"iptables -D INPUT -p {pr} --dport {p} -j ACCEPT"]],
            "notes": ["现有 xray 脚本在无 catSafety 时对 close/撤销采取保守跳过（避免误伤通用规则）；此为等价手工参考命令，不会自动执行"],
            "manual_review_recommended": True,
        }
    if backend_name == "nft":
        if op_name == "allow":
            return {
                "backend": "nft",
                "semantic": "open_allow",
                "commands": [],
                "notes": ["检测到 nft 后端，但现有 xray 自动放行逻辑未内置 nft 分支；需人工确认表/链/规则集后再操作"],
                "manual_review_recommended": True,
            }
        return {
            "backend": "nft",
            "semantic": "close_allow",
            "commands": [],
            "notes": ["检测到 nft 后端，但现有 xray 自动撤销逻辑未内置 nft 分支；需人工确认表/链/规则集后再操作"],
            "manual_review_recommended": True,
        }
    return {
        "backend": "none",
        "semantic": "open_allow" if op_name == "allow" else "close_allow",
        "commands": [],
        "notes": ["未检测到可用防火墙后端；无可执行计划命令"],
        "manual_review_recommended": True,
    }

plan_items = [plan_commands_for(backend, port, pr, op) for pr in protos]

risks = []
if backend == "none":
    risks.append("no_backend_detected")
if op == "deny" and reference_risk["port_referenced_in_conf"]:
    risks.append("port_referenced_in_conf")
if op == "deny" and backend != "catSafety":
    risks.append("non_catsafety_deny_requires_manual_review")
if not is_root:
    risks.append("not_root")
if proto == "both":
    risks.append("both_proto_expands_to_two_operations")
for item in already_allowed:
    if op == "allow" and item.get("already_allowed") is True:
        risks.append("already_allowed")
        break
    if op == "deny" and item.get("already_allowed") is False:
        risks.append("already_not_allowed")
        break

plan_notes = list(notes)
plan_notes.append("只读 plan：未执行任何命令、未修改任何防火墙规则")
plan_notes.append("deny 语义按 xray 现有约定映射为 close/撤销放行（非插入黑名单拒绝规则）")
plan_notes.append("apply 未实现；如需实际变更请走受控人工流程")

out = {
    "name": name,
    "op": op,
    "port": port,
    "proto": proto,
    "protos": protos,
    "backend": backend,
    "writable": writable,
    "reason": reason,
    "semantic": "open_allow" if op == "allow" else "close_allow",
    "planned": plan_items,
    "already_allowed": already_allowed,
    "reference_risk": reference_risk,
    "risks": sorted(set(risks)),
    "notes": plan_notes,
    "detection_order": ["catSafety", "ufw", "firewalld", "nft", "iptables"],
    "backends": {
        "catSafety": catsafety,
        "ufw": ufw,
        "firewalld": firewalld,
        "nft": nft,
        "iptables": iptables,
    },
}
print(json.dumps(out, ensure_ascii=False))
PY
)" "ok"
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
      # 升级：备份 → 走仓库既有安装器 → 真实状态验证 → 失败自动回滚 → 记日志
      upgrade) cmd_server_upgrade "$@" ;;
      config)
        act="${1:-}"; shift || true
        case "$act" in
          validate) cmd_server_config_validate "$@" ;;
          *) JSON=1; _json_fail UNSUPPORTED "server config ${act:-?} 未实现" "null" 3 ;;
        esac ;;
      node)
        act="${1:-}"; shift || true
        case "$act" in
          schema) cmd_server_node_schema "$@" ;;
          remove) cmd_server_node_remove "$@" ;;
          create) cmd_server_node_create "$@" ;;
          export) cmd_server_node_export "$@" ;;
          set-endpoint) cmd_server_node_set_endpoint "$@" ;;
          *) JSON=1; _json_fail UNSUPPORTED "server node ${act:-?} 未实现" "null" 3 ;;
        esac ;;
      # 用量接入开关：enable 写片段+冷校验+重启+复查端口；disable 只删自己
      # 写的那一个文件；status 只读。回执形状见 R3 契约 §2.1。
      stats) cmd_server_stats "$@" ;;
      # 防火墙状态（只读探测）：不写规则、不提供 plan/apply。
      firewall) cmd_server_firewall "$@" ;;
      *) JSON=1; _json_fail UNSUPPORTED "server ${sub:-?} 未实现" "null" 3 ;;
    esac ;;
  service) cmd_service "${1:-status}" ;;
  *) JSON=1; _json_fail UNSUPPORTED "未知命令: ${CMD:-?}" "null" 3 ;;
esac
