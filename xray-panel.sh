#!/usr/bin/env bash
# =============================================================
# xray-panel.sh —— catmi.xrayls 终端面板（kctl 薄壳）
#
# 设计约束（与 mihomo / sing-box / hy2 三块面板同风格）：
#   · 面板**自己不产数据**：不拼 JSON、不调 HTTP API、不 curl GitHub、
#     不自己解析 conf/*.json。所有数据与所有动作都是**一次 kctl 调用**：
#         bash kctl.sh <命令...> --json
#     于是"终端面板"和"Web 面板（PCC）"走同一条命令层，同一个功能不存在两套实现。
#   · 唯一的两个"非 kctl"入口都是有意保留的：
#       1) 建节点交互 → 转 conf/mknode.sh（字段/预置/校验的唯一真源，
#          kctl server node create 调的就是它）；
#       2) 日志 → journalctl / 安装根的 log/*.log（日志是流，kctl 没有 logs 命令）。
#   · 非交互安全：stdin 用尽（</dev/null、管道喂完按键、cron）一律**退出**，
#     不重画、不空转。旧版面板在这里踩过坑：`read` 返回非 0 后仍回到循环顶部，
#     表现是"刷屏刷到超时"。
#   · 不留残留：本脚本不建临时文件、不起后台进程。
#
# 历史（2026-12-10 重写）：
#   旧版是"curl 引导版" —— 面板自己维护一条 GitHub raw 镜像链
#   （xray_pick_source / _xray_curl_to / xray_run），每个菜单项都是
#   "现下载 conf/<名字>.sh 再执行"。两个硬伤：① 每次点菜单都要联网，国内网络下
#   点一下要等 25~30 秒；② 真机安装根里没有 conf/node.sh、conf/share.sh 等它要
#   调的文件，于是"面板打得开、一点就报取不到"。它更是从未被装到真机安装根。
#   现在的薄壳版：**零 curl**，面板与 kctl.sh 必须同目录（同一份安装）。
#
# 用法：
#   bash xray-panel.sh                 # 进交互面板
#   bash xray-panel.sh status          # 只打首屏（脚本 / 监控 / 巡检可用）
#   bash xray-panel.sh <kctl 参数...>  # 原样透传给 kctl.sh（面板不拦）
#   XRAY_ROOT=... KCTL_BIN=...         # 指定安装根 / kctl 路径（测试用）
#   XRAY_PANEL_RAW=1                   # 每次动作后打印 kctl 原始 JSON（排障用）
#
# 退出码：0 正常 / 1 环境问题（找不到 kctl 等）/ 其它 = 透传 kctl 的退出码
# =============================================================

set -u
set -o pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd -P)" || SELF_DIR="$PWD"

# ---------------------------------------------------------------- 颜色
# 只在**终端**上上色：`| head` / 重定向到文件时输出纯文本（日志、断言好处理）。
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    C_RST=$'\033[0m'; C_B=$'\033[1m'; C_RED=$'\033[31m'; C_GRN=$'\033[32m'
    C_YEL=$'\033[33m'; C_CYN=$'\033[36m'; C_DIM=$'\033[2m'
else
    C_RST=''; C_B=''; C_RED=''; C_GRN=''; C_YEL=''; C_CYN=''; C_DIM=''
fi

# ---------------------------------------------------------------- 定位安装根
# 判据与 kctl.sh 的 _is_root() 一致 —— 两边对"什么是安装根"不能有两种理解，
# 否则面板会对着一个 kctl 不认的目录干活。
_is_root() {
    [[ -n "${1:-}" && -d "$1" ]] || return 1
    [[ -d "$1/conf" || -d "$1/nodes" || -f "$1/kctl.sh" \
       || -f "$1/xray-panel.sh" || -f "$1/Client/bin/xbd" ]]
}

ROOT=''
if [[ -n "${XRAY_ROOT:-}" ]] && _is_root "$XRAY_ROOT"; then
    ROOT="$XRAY_ROOT"
else
    for _c in "$SELF_DIR" "${XRAY_BASE:-}" /root/catmi/xray /opt/xray-browser-dialer /usr/local/xray; do
        [[ -n "$_c" ]] || continue
        if _is_root "$_c"; then ROOT="$_c"; break; fi
    done
fi
ROOT="${ROOT:-$SELF_DIR}"
CONF_DIR="${CONF_DIR:-$ROOT/conf}"

# kctl 必须在**面板旁边**（同一份安装）。找不到就明确说清楚，不要假装能跑：
# 这是薄壳，没有 kctl 就没有任何数据来源 —— 旧版面板正是在这里"自己想办法"
# （去 curl GitHub）才把一行简单的取数变成了 25 秒的网络等待。
KCTL=''
for _c in "${KCTL_BIN:-}" "$SELF_DIR/kctl.sh" "$ROOT/kctl.sh" \
          /root/catmi/xray/kctl.sh /opt/xray/kctl.sh; do
    [[ -n "$_c" && -f "$_c" ]] && { KCTL="$_c"; break; }
done
if [[ -z "$KCTL" ]]; then
    KCTL="$(command -v kctl.sh 2>/dev/null || true)"
fi

# ---------------------------------------------------------------- kctl 调用层
# 唯一的取数/动作入口。约定：
#   · 永远带 --json（调用方要的是结构化结果，渲染交给面板）；
#   · stdin 一律接 /dev/null：kctl 会往下调 node.sh / mknode.sh，那些脚本里有
#     `read`；不隔离的话子脚本会把用户在面板里敲的菜单键吃掉，表现是"选完
#     菜单项后主菜单乱跳"。需要交互的那一项（建节点 → mknode.sh）是直接调，
#     不经过这里。
#   · 失败不 abort：结果码放在 KC_RC，调用方自己决定怎么说。
KC_LAST=''
KC_RC=0
kc() {
    local out rc
    if [[ -z "$KCTL" ]]; then
        KC_LAST='{"ok": false, "code": "DEPENDENCY_MISSING", "message": "找不到 kctl.sh —— 面板是它的薄壳，两者必须在同一目录", "data": null}'
        KC_RC=7
        return 0
    fi
    out="$(bash "$KCTL" "$@" --json </dev/null 2>/dev/null)"
    rc=$?
    if [[ -z "$out" ]]; then
        out='{"ok": false, "code": "INTERNAL", "message": "kctl.sh 没有输出（见退出码）", "data": null}'
    fi
    KC_LAST="$out"
    KC_RC=$rc
    if [[ "${XRAY_PANEL_RAW:-0}" == "1" ]]; then
        printf '%s\n' "$KC_LAST" >&2
    fi
    return 0
}

# _jq <expr>：在 $KC_LAST 上求值，表达式里用 d（已解析的整个信封）。
# 只放开几个纯函数，不给 __builtins__ —— 表达式全是本文件里写死的。
_jq() {
    printf '%s' "$KC_LAST" | PANEL_EXPR="${1:-}" python3 -c '
import json, os, sys
raw = sys.stdin.read()
try:
    d = json.loads(raw)
except Exception:
    sys.exit(3)
env = {"d": d, "len": len, "str": str, "int": int, "bool": bool,
       "sorted": sorted, "set": set, "list": list}
try:
    v = eval(os.environ.get("PANEL_EXPR", ""), {"__builtins__": {}}, env)
except Exception:
    sys.exit(4)
if v is None:
    print("")
elif isinstance(v, bool):
    print("true" if v else "false")
elif isinstance(v, (dict, list)):
    print(json.dumps(v, ensure_ascii=False))
else:
    print(v)
'
}

_kc_ok()   { [[ "$(_jq 'd.get("ok")')" == "true" ]]; }
_kc_code() { _jq 'd.get("code")'; }
_kc_msg()  { _jq 'd.get("message")'; }

# 把 kctl 的失败信封说成人话（code 放括号里，便于对照文档/日志）
show_kc_err() {
    local c m
    c="$(_kc_code)"
    m="$(_kc_msg)"
    err "${m:-kctl 调用失败}${c:+（$c）}"
}

# ---------------------------------------------------------------- 输出小件
ok()   { printf '  %s✓%s %s\n' "$C_GRN" "$C_RST" "$*"; }
warn() { printf '  %s!%s %s\n' "$C_YEL" "$C_RST" "$*"; }
err()  { printf '  %s✗%s %s\n' "$C_RED" "$C_RST" "$*"; }
info() { printf '  %s%s%s\n' "$C_DIM" "$*" "$C_RST"; }
hint() { printf '  %s· %s%s\n' "$C_DIM" "$*" "$C_RST"; }

# 每一项动作结束都停一下；stdin 用尽就**退出面板**（EOF = 退出，不是重画）
pause() {
    printf '\n'
    read -r -p "  按回车返回..." _ || exit 0
}

clear_scr() {
    if [[ -t 1 && -n "${TERM:-}" ]]; then
        clear 2>/dev/null || true
    fi
    return 0
}

# ---------------------------------------------------------------- 首屏
# 三个 JSON 走 stdin（每行一个信封），避免在命令行上拼引号。
# 首屏四件套全部来自 kctl：
#   版本     ← kctl version        (data.core_version / project_version)
#   服务状态 ← kctl status         (data.units.<unit>.active / enabled)
#   节点数   ← kctl server nodes   (data.node_count；降级视图回退 status)
#   监听端口 ← kctl server nodes   (data.nodes[].port 去重)
render_head() {
    local v s n
    kc version;      v="$KC_LAST"
    kc status;       s="$KC_LAST"
    kc server nodes; n="$KC_LAST"
    printf '%s\n%s\n%s\n' "$v" "$s" "$n" \
      | PANEL_ROOT="$ROOT" PANEL_KCTL="${KCTL:-（未找到 kctl.sh）}" python3 -c '
import json, os, re, sys, unicodedata

lines = sys.stdin.read().splitlines()

def load(i):
    try:
        return json.loads(lines[i]) if i < len(lines) else {}
    except Exception:
        return {}

def get(doc, keys, default=None):
    cur = doc
    for k in keys:
        if not isinstance(cur, dict) or k not in cur:
            return default
        cur = cur[k]
    return default if cur is None else cur

def width(s):
    return sum(2 if unicodedata.east_asian_width(ch) in "WF" else 1 for ch in str(s))

def kv(label, value):
    pad = " " * max(1, 12 - width(label))
    sys.stdout.write("  " + label + pad + str(value) + "\n")

ver, st, nd = load(0), load(1), load(2)
tty = sys.stdout.isatty() and not os.environ.get("NO_COLOR")
G = "\033[32m" if tty else ""
R = "\033[31m" if tty else ""
Y = "\033[33m" if tty else ""
X = "\033[0m" if tty else ""

core = str(get(ver, ["data", "core_version"], "unknown") or "unknown")
m = re.search(r"(\d+(?:\.\d+)+)", core)
core_s = m.group(1) if m else core
if core.lower().startswith("xray "):
    core_s = "Xray " + core_s
pver = str(get(ver, ["data", "project_version"], "unknown") or "unknown")
role = str(get(st, ["data", "role"], "?") or "?")
root = str(get(st, ["data", "root"], os.environ.get("PANEL_ROOT", "?")) or "?")

units = get(st, ["data", "units"], {}) or {}
unit = "xray-client.service" if role == "client" else "xrayls.service"
u = units.get(unit)
if not isinstance(u, dict):
    u = next(iter(units.values()), {}) if units else {}
active = str((u or {}).get("active") or "unknown")
enabled = str((u or {}).get("enabled") or "unknown")
if active == "active":
    actext = G + "● 运行中" + X
elif active in ("failed", "inactive", "deactivating"):
    actext = R + "○ " + active + X
elif active in ("unknown", "activating", "reloading"):
    actext = Y + "○ " + active + "（systemctl 没给状态）" + X
else:
    actext = Y + "○ " + active + X

nodes = [x for x in (get(nd, ["data", "nodes"], []) or []) if isinstance(x, dict)]
cnt = get(nd, ["data", "node_count"], None)
if cnt is None:
    cnt = get(st, ["data", "node_count"], 0)
ports = sorted({x.get("port") for x in nodes if isinstance(x.get("port"), int)})
degraded = bool(get(nd, ["data", "degraded"], False))
src = str(get(nd, ["data", "source"], "") or "")

kv("安装根", root + "   （role=" + role + "）")
kv("内核版本", core_s)
kv("项目版本", pver)
kv("服务状态", actext + "   " + unit + " · enabled=" + enabled)
kv("节点数", str(cnt) + (("   （降级视图：" + src + "）") if degraded else ""))
kv("监听端口", (str(len(ports)) + " 个 · " + " ".join(str(p) for p in ports)) if ports else "0 个")
kv("数据来源", os.environ.get("PANEL_KCTL", "kctl.sh") + "（version / status / server nodes --json）")
'
}

# ---------------------------------------------------------------- 节点列表
# 一次 kctl server nodes 出表格；编号是**本次表格里的顺序**，不回写任何东西。
_nodes_table() {
    printf '%s' "$KC_LAST" | python3 -c '
import json, sys, unicodedata

raw = sys.stdin.read()
try:
    doc = json.loads(raw)
except Exception:
    print("  kctl 输出不是 JSON —— 无法列表")
    raise SystemExit(1)

if not doc.get("ok"):
    print("  [" + str(doc.get("code")) + "] " + str(doc.get("message")))
    raise SystemExit(1)

data = doc.get("data") or {}
nodes = [n for n in (data.get("nodes") or []) if isinstance(n, dict)]
if not nodes:
    print("  还没有节点（kctl server nodes 返回 0 个）")
    raise SystemExit(0)

def width(s):
    return sum(2 if unicodedata.east_asian_width(ch) in "WF" else 1 for ch in str(s))

rows = [("编号", "节点名", "协议", "端口", "传输/安全", "来源文件")]
for i, n in enumerate(nodes, 1):
    net = str(n.get("network") or "")
    sec = str(n.get("security") or "")
    rows.append((str(i), str(n.get("tag") or n.get("id") or "?"),
                 str(n.get("protocol") or "?"),
                 str(n.get("port") if n.get("port") is not None else "-"),
                 (net + "/" + sec).strip("/") or "-",
                 str(n.get("file") or n.get("source") or "-")))
w = [max(width(r[c]) for r in rows) for c in range(len(rows[0]))]
for r in rows:
    line = "  " + "  ".join(r[c] + " " * (w[c] - width(r[c])) for c in range(len(r)))
    print(line.rstrip())
if data.get("degraded"):
    print("  （降级视图：" + str(data.get("source")) + " —— 字段比 nodes.py 少，不影响计数）")
'
}

# 输入编号后取回 tag（索引只在本次渲染里有意义 —— 每次动作都重取一次 nodes）
_pick_tag_by_index() { # <1-based 序号> -> 打印 tag
    _jq "d[\"data\"][\"nodes\"][$(($1 - 1))].get(\"tag\")"
}

_node_count_now() { _jq 'len(d["data"]["nodes"])'; }

# 统一"问编号"的解析：**只有 tag 走 stdout**（调用方要 `$(...)` 捕获它），
# 提示语和错误一律走 stderr —— 否则提示会被一起捕进 tag 变量，
# 后面 kctl 拿到的是"提示语+tag"，报 NOT_FOUND 却看不出为什么。
_ask_index_tag() { # <提示语>  -> stdout: tag
    local sel cnt tag
    cnt="$(_node_count_now)"
    if [[ "${cnt:-0}" == "0" ]]; then
        info "没有节点" >&2
        return 1
    fi
    printf '  %s（回车返回）: ' "$1" >&2
    read -r sel || return 1
    sel="${sel// /}"
    [[ -n "$sel" ]] || return 1
    case "$sel" in
        *[!0-9]*) warn "编号得是数字" >&2; return 1 ;;
    esac
    if [[ -z "$cnt" || "$sel" -lt 1 || "$sel" -gt "$cnt" ]]; then
        warn "编号超出范围（1-$cnt）" >&2
        return 1
    fi
    tag="$(_pick_tag_by_index "$sel")"
    if [[ -z "$tag" ]]; then
        warn "这一行没有 tag" >&2
        return 1
    fi
    printf '%s' "$tag"
}

act_nodes() {
    local tag
    kc server nodes
    _nodes_table || return 0   # 失败原因已经由表格自己说清楚了
    tag="$(_ask_index_tag "  输入编号看详情")" || return 0
    kc server node export --name "$tag"
    if ! _kc_ok; then
        show_kc_err
        return 0
    fi
    printf '%s' "$KC_LAST" | python3 -c '
import json, sys
doc = json.loads(sys.stdin.read())
data = doc.get("data") or {}
nodes = [n for n in (data.get("nodes") or []) if isinstance(n, dict)]
print()
for n in nodes:
    print("  节点名   " + str(n.get("name")))
    print("  协议     " + str(n.get("protocol") or "-"))
    print("  端口     " + str(n.get("port")))
    print("  片段     " + str(n.get("config") or "-"))
if not nodes:
    print("  （export 没有返回节点 —— 片段可能读不出来，见 kctl 原文）")
'
}

# ---------------------------------------------------------------- 建节点
# 两条路，都通向同一个真源（conf/mknode.sh）：
#   1) 交互式：把面板交给 mknode.sh 的原生菜单（字段/预置/校验全在那边）
#   2) 非交互：面板只收集 --proto/--port/--domain，剩下交给 kctl
_native_mknode() {
    local sh="$CONF_DIR/mknode.sh"
    if [[ ! -f "$sh" ]]; then
        err "没有 $sh —— 交互式建站入口缺失"
        hint "可改用 2) 非交互建站（kctl server node create），或先补装 conf/mknode.sh"
        return 0
    fi
    info "转入原生建节点菜单（conf/mknode.sh）—— 字段、预置、校验都由它负责"
    printf '\n'
    # 交互入口：故意**不**隔离 stdin（全脚本唯一需要人实时输入的子进程）
    bash "$sh" || warn "mknode.sh 退出码 $?"
    return 0
}

_create_machine() {
    local sup protos proto port dom
    local -a args
    kc capabilities
    sup="$(_jq 'd["data"]["commands"]["server.node.create"]["supported"]')"
    if [[ "$sup" != "true" ]]; then
        err "本机不支持非交互建站：$(_jq 'd["data"]["commands"]["server.node.create"].get("reason")')"
        hint "原因多半是 conf/mknode.sh 缺 argv 前端（--proto/--json）。用 1) 交互式建站。"
        return 0
    fi
    protos="$(_jq '",".join(d["data"]["commands"]["server.node.create"].get("protocols") or [])')"
    printf '\n  可建协议（kctl 自述）：%s\n' "${protos:-（kctl 没报协议表）}"
    printf '  协议 vless/trojan/vmess/shadowsocks/hysteria2/socks/http: '
    read -r proto || return 0
    proto="${proto// /}"
    [[ -n "$proto" ]] || { info "已取消"; return 0; }
    printf '  端口 (1024-65535，回车 = 内核自动挑): '
    read -r port || return 0
    port="${port// /}"
    if [[ -n "$port" ]]; then
        case "$port" in
            *[!0-9]*) warn "端口得是数字"; return 0 ;;
        esac
        if (( port < 1024 || port > 65535 )); then
            warn "端口必须在 1024-65535"
            return 0
        fi
    fi
    printf '  域名/SNI（可空，回车跳过）: '
    read -r dom || return 0
    dom="${dom// /}"

    args=(server node create --proto "$proto")
    [[ -n "$port" ]] && args+=(--port "$port")
    [[ -n "$dom" ]] && args+=(--domain "$dom")
    info "等价调用：kctl.sh ${args[*]} --json"
    kc "${args[@]}"
    if ! _kc_ok; then
        show_kc_err
        return 0
    fi
    printf '%s' "$KC_LAST" | python3 -c '
import json, sys
doc = json.loads(sys.stdin.read())
data = doc.get("data") or {}
eff = data.get("effective") or {}
tag = data.get("node") or data.get("tag") or eff.get("tag") or "?"
print()
print("  ✓ 节点已创建：" + str(tag))
for key, label in (("protocol", "协议"), ("port", "端口"), ("service", "服务"),
                   ("config", "片段"), ("file", "片段文件")):
    if data.get(key) not in (None, ""):
        print("  " + label + "  " + str(data.get(key)))
if eff:
    print("  生效字段  " + json.dumps(eff, ensure_ascii=False))
if data.get("used_defaults"):
    print("  默认值    " + ", ".join(str(x) for x in data["used_defaults"]))
'
}

_show_schema() {
    kc server node schema
    if ! _kc_ok; then
        show_kc_err
        return 0
    fi
    printf '%s' "$KC_LAST" | python3 -c '
import json, sys
doc = json.loads(sys.stdin.read())
data = doc.get("data") or {}
fields = [f for f in (data.get("fields") or []) if isinstance(f, dict)]
if not fields:
    print(json.dumps(data, ensure_ascii=False, indent=2)[:4000])
    raise SystemExit(0)
print()
print("  %-24s %-12s %-6s %s" % ("字段", "类型", "必填", "说明/枚举"))
for f in fields:
    enum = f.get("enum") or f.get("values") or ""
    if isinstance(enum, list):
        enum = ",".join(str(x) for x in enum)
    desc = str(f.get("label") or f.get("desc") or f.get("description") or "")
    if enum:
        desc = (desc + "  [" + str(enum) + "]").strip()
    if f.get("derived") or f.get("read_only"):
        desc = (desc + "  (只读/派生)").strip()
    print("  %-24s %-12s %-6s %s" % (str(f.get("name")),
                                     str(f.get("type") or "-"),
                                     "是" if f.get("required") else "否",
                                     desc))
'
}

act_create() {
    local c
    while :; do
        printf '\n  %s创建节点%s  %s（都走 conf/mknode.sh 这一份真源）%s\n' \
            "$C_B" "$C_RST" "$C_DIM" "$C_RST"
        printf '   1) 交互式建站     原生 mknode.sh 菜单（全部字段 / 预置档）\n'
        printf '   2) 非交互建站     proto + port [+ domain] → kctl server node create\n'
        printf '   3) 可建字段一览   kctl server node schema\n'
        printf '   0) 返回\n\n'
        printf '  请选择 [0-3]: '
        read -r c || return 0
        case "$c" in
            1) _native_mknode; pause ;;
            2) _create_machine; pause ;;
            3) _show_schema; pause ;;
            0|"") return 0 ;;
            *) warn "无效选项：$c" ;;
        esac
    done
}

# ---------------------------------------------------------------- 删节点
# 面板只做"选编号 + 二次确认"，真正的删除顺序（片段 → 校验 → 重载 → 吊销分享，
# 任一步失败回滚）全在 conf/node.sh 里，由 kctl server node remove 调它。
# 所以在缺 conf/node.sh 的机器上，这一项必须**明确报缺**，不能假装删了。
act_delete() {
    local tag ans tail
    kc server nodes
    _nodes_table || return 0   # 失败原因已经由表格自己说清楚了
    tag="$(_ask_index_tag "  删除哪个？输入编号")" || return 0

    warn "将删除节点：$tag（片段 → 校验 → 重载 → 吊销分享，任一步失败自动回滚）"
    printf '  输入 yes 确认，其它任意输入都取消: '
    read -r ans || return 0
    if [[ "${ans// /}" != "yes" ]]; then
        info "已取消"
        return 0
    fi

    kc server node remove --name "$tag"
    if _kc_ok; then
        ok "已删除：$tag"
        tail="$(_jq 'd["data"].get("log_tail")')"
        [[ -n "$tail" ]] && info "$tail"
    else
        show_kc_err
        if [[ "$(_kc_code)" == "UNSUPPORTED" ]]; then
            hint "删除入口是 conf/node.sh；本机没有它就是删不了（能力表也会自报 supported=false）"
            hint "装法：把仓库的 conf/node.sh 放到 $CONF_DIR/ 下"
        fi
    fi
}

# ---------------------------------------------------------------- 升级内核
# 全部走 kctl server upgrade：备份（二进制 + conf + 单元）→ 调 bin/xray_install.sh
# → 真实状态验证（is-active / 端口在听 / xray run -test）→ 失败自动回滚 → 记账。
# 最后一项是"直接跑 bin/xray_install.sh"：同一个入口，kctl 不可用时的手动兜底。
_upgrade_status_view() {
    printf '%s' "$KC_LAST" | python3 -c '
import json, sys, time
doc = json.loads(sys.stdin.read())
if not doc.get("ok"):
    print("  [" + str(doc.get("code")) + "] " + str(doc.get("message")))
    raise SystemExit(0)
data = doc.get("data") or {}
print("  当前内核   " + str(data.get("current")))
print("  升级台账   " + str(data.get("journal")) + "（" + str(data.get("count")) + " 条）")
last = data.get("last")
if isinstance(last, dict):
    ts = last.get("ts") or 0
    when = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(ts)) if ts else "?"
    print("  最近一次   " + when + "  " + str(last.get("from")) + " → " + str(last.get("to"))
          + "  状态=" + str(last.get("state")))
    print("             执行者=" + str(last.get("actor") or "-") + "  备份=" + str(last.get("backup") or "-"))
else:
    print("  最近一次   （还没有升级记录）")
'
}

_upgrade_result_view() {
    printf '%s' "$KC_LAST" | python3 -c '
import json, sys
doc = json.loads(sys.stdin.read())
data = doc.get("data") if isinstance(doc.get("data"), dict) else {}
if not doc.get("ok"):
    print("  [" + str(doc.get("code")) + "] " + str(doc.get("message")))
    for k in ("state", "from", "to", "install_log", "backup", "reason"):
        if data.get(k):
            print("  " + k + ": " + str(data[k]))
    raise SystemExit(1)
print()
print("  状态    " + str(data.get("state")))
print("  版本    " + str(data.get("from")) + " → " + str(data.get("to")))
verify = data.get("verify") or {}
if isinstance(verify, dict) and verify:
    print("  验证    " + json.dumps(verify, ensure_ascii=False))
if data.get("duration_s") is not None:
    print("  耗时    " + str(data.get("duration_s")) + "s")
for k, label in (("backup", "备份"), ("install_log", "日志"), ("journal", "台账")):
    if data.get(k):
        print("  " + label + "    " + str(data.get(k)))
'
}

act_upgrade() {
    local c ans
    while :; do
        printf '\n  %s升级内核%s  %s（唯一入口 bin/xray_install.sh；kctl 管备份/校验/回滚）%s\n' \
            "$C_B" "$C_RST" "$C_DIM" "$C_RST"
        printf '   1) 版本与升级台账   kctl server upgrade --status\n'
        printf '   2) 预演（不落盘）   kctl server upgrade --dry-run\n'
        printf '   3) 执行升级         备份 → 安装 → 验证 → 失败自动回滚\n'
        printf '   4) 直接跑安装器     bash bin/xray_install.sh（kctl 不可用时兜底）\n'
        printf '   0) 返回\n\n'
        printf '  请选择 [0-4]: '
        read -r c || return 0
        case "$c" in
            1) kc server upgrade --status; _upgrade_status_view; pause ;;
            2) kc server upgrade --dry-run; _upgrade_result_view; pause ;;
            3)
                warn "升级会替换内核二进制并重启 xrayls；失败会自动回滚（备份先做）"
                printf '  输入 yes 确认升级: '
                read -r ans || return 0
                if [[ "${ans// /}" != "yes" ]]; then
                    info "已取消"
                    continue
                fi
                info "升级中（可能要几十秒：下载 + 校验 + 重启 + 复验）..."
                kc server upgrade
                _upgrade_result_view
                pause
                ;;
            4)
                if [[ ! -f "$ROOT/bin/xray_install.sh" ]]; then
                    err "没有 $ROOT/bin/xray_install.sh"
                else
                    info "直接执行 $ROOT/bin/xray_install.sh（与 kctl 升级同一个入口）"
                    bash "$ROOT/bin/xray_install.sh"
                fi
                pause
                ;;
            0|"") return 0 ;;
            *) warn "无效选项：$c" ;;
        esac
    done
}

# ---------------------------------------------------------------- 服务与配置
_svc_view() {
    printf '%s' "$KC_LAST" | python3 -c '
import json, sys
doc = json.loads(sys.stdin.read())
if not doc.get("ok"):
    print("  [" + str(doc.get("code")) + "] " + str(doc.get("message")))
    raise SystemExit(0)
data = doc.get("data") or {}
if data.get("unit"):
    print("  单元      " + str(data.get("unit")))
if "active" in data:
    print("  运行状态  " + str(data.get("active")) + "   enabled=" + str(data.get("enabled")))
if data.get("action"):
    print("  已执行    " + str(data.get("action")) + " → done=" + str(data.get("done")))
'
}

_validate_view() {
    printf '%s' "$KC_LAST" | python3 -c '
import json, sys
doc = json.loads(sys.stdin.read())
data = doc.get("data") if isinstance(doc.get("data"), dict) else {}
if not doc.get("ok"):
    print("  [" + str(doc.get("code")) + "] " + str(doc.get("message")))
if data:
    if data.get("cmd"):
        print("  判据      " + str(data.get("cmd")))
    if data.get("kernel_bin"):
        print("  内核      " + str(data.get("kernel_bin")))
    if "valid" in data:
        print("  结果      " + ("合法" if data.get("valid") else "不合法"))
    tail = str(data.get("output_tail") or "").strip()
    if tail:
        print("  内核原文（末尾）:")
        for line in tail.splitlines()[-12:]:
            print("    " + line)
'
}

act_service() {
    local c ans
    while :; do
        printf '\n  %s服务与配置%s\n' "$C_B" "$C_RST"
        printf '   1) 服务状态       kctl service status\n'
        printf '   2) 启动           kctl service start\n'
        printf '   3) 重启           kctl service restart\n'
        printf '   4) 停止           kctl service stop（需确认）\n'
        printf '   5) 校验配置       kctl server config validate（内核 xray run -test）\n'
        printf '   0) 返回\n\n'
        printf '  请选择 [0-5]: '
        read -r c || return 0
        case "$c" in
            1) kc service status; _svc_view; pause ;;
            2) kc service start; _svc_view; pause ;;
            3) kc service restart; _svc_view; pause ;;
            4)
                printf '  输入 yes 确认停止 xrayls: '
                read -r ans || return 0
                if [[ "${ans// /}" != "yes" ]]; then
                    info "已取消"
                    continue
                fi
                kc service stop
                _svc_view
                pause
                ;;
            5) kc server config validate; _validate_view; pause ;;
            0|"") return 0 ;;
            *) warn "无效选项：$c" ;;
        esac
    done
}

# ---------------------------------------------------------------- 日志
# kctl 没有 logs 命令（日志是流，不是状态），所以这一项直接读系统日志。
# 只读本地 journal / 文件，不联网、不写盘。
act_logs() {
    local c
    while :; do
        printf '\n  %s日志%s\n' "$C_B" "$C_RST"
        printf '   1) 最近 60 行     journalctl -u xrayls（没有就退回 log/error.log）\n'
        printf '   2) 错误日志       tail log/error.log\n'
        printf '   3) 实时跟随       journalctl -f（Ctrl-C 退出）\n'
        printf '   0) 返回\n\n'
        printf '  请选择 [0-3]: '
        read -r c || return 0
        case "$c" in
            1)
                if command -v journalctl >/dev/null 2>&1 \
                   && journalctl -u xrayls.service -n 60 --no-pager 2>/dev/null; then
                    :
                elif [[ -f "$ROOT/log/error.log" ]]; then
                    warn "读不到 journal，退回 $ROOT/log/error.log"
                    tail -n 60 "$ROOT/log/error.log"
                else
                    err "既没有 journalctl 也没有 $ROOT/log/error.log"
                fi
                pause
                ;;
            2)
                if [[ -f "$ROOT/log/error.log" ]]; then
                    tail -n 60 "$ROOT/log/error.log"
                else
                    err "没有 $ROOT/log/error.log"
                fi
                pause
                ;;
            3)
                if command -v journalctl >/dev/null 2>&1; then
                    info "实时跟随（Ctrl-C 退出）"
                    journalctl -u xrayls.service -f --no-pager
                else
                    err "本机没有 journalctl"
                fi
                pause
                ;;
            0|"") return 0 ;;
            *) warn "无效选项：$c" ;;
        esac
    done
}

# ---------------------------------------------------------------- 能力自检
# 直接展示 kctl 的自述能力表：哪些动作**在本机真的可用**、不可用原因是什么。
# 这是"面板点得动、但底层缺件"的唯一自查入口 —— 比如缺 conf/node.sh 时
# server.node.remove 会在这里显式 supported=false + 原因，而不是等用户点了才报错。
act_caps() {
    kc capabilities
    if ! _kc_ok; then
        show_kc_err
        return 0
    fi
    printf '%s' "$KC_LAST" | python3 -c '
import json, sys
doc = json.loads(sys.stdin.read())
data = doc.get("data") or {}
cmds = data.get("commands") or {}
role = str(data.get("role"))
print()
print("  role = " + role)

# 服务端机器上 client.* 恒为 false（没装客户端组件）—— 那不是故障，是没装。
# 摊开 5 行"不可用"只会把真正该看的那条（比如 node.remove 缺 conf/node.sh）淹掉。
skip = "client." if role != "client" else "server."
hidden = [k for k in cmds if k.startswith(skip)]
okc, noc = [], []
for k, v in cmds.items():
    if not isinstance(v, dict) or k.startswith(skip):
        continue
    (okc if v.get("supported") else noc).append(k)
print("  可用（" + str(len(okc)) + "）: " + ", ".join(sorted(okc)))
if hidden:
    print("  与本机角色无关, 已隐藏: " + ", ".join(sorted(hidden)))
for k in sorted(noc):
    v = cmds.get(k) or {}
    print("  不可用  " + k + "  → " + str(v.get("reason") or "（kctl 没给原因）"))
up = cmds.get("server.upgrade") or {}
if up.get("entry"):
    print("  升级入口  " + str(up.get("entry")) + "  modes=" + ",".join(up.get("modes") or []))
'
}

# ---------------------------------------------------------------- 按预设安装
# 只做"问一个档位 + 交给 install-preset.sh"，档位名不在这里硬编码：
# 判据在 presets/profiles.conf，自定义档名由脚本自己校验。
# stdin 显式接 /dev/null：install-preset.sh 本身不读 stdin，隔离后即使以后
# 加交互也不会把面板菜单键吃掉。
act_preset() {
    local ips="$ROOT/install-preset.sh" p
    [[ -f "$ips" ]] || {
        warn "找不到 $ips（请重跑 install.sh 把分发文件落到安装根）"
        return 0
    }
    printf '\n  %s按预设安装%s  %s（install-preset.sh --profile · 一整套）%s\n' \
        "$C_B" "$C_RST" "$C_DIM" "$C_RST"
    printf '  档位（回车=recommended；q=取消；可用档位见 --list-profiles）: '
    read -r p || return 0
    case "$p" in
        q|Q) info "已取消"; return 0 ;;
        "")  p=recommended ;;
    esac
    bash "$ips" --profile "$p" </dev/null
    local rc=$?
    (( rc == 0 )) || warn "install-preset 退出码 $rc"
}

# ---------------------------------------------------------------- 主菜单
main_menu() {
    local c
    while :; do
        clear_scr
        printf '\n  %scatmi.xrayls%s  ·  xray 终端面板  %s（kctl 薄壳）%s\n' \
            "$C_B" "$C_RST" "$C_DIM" "$C_RST"
        printf '  %s--------------------------------------------%s\n' "$C_DIM" "$C_RST"
        render_head
        printf '\n  %s节点%s\n' "$C_CYN" "$C_RST"
        printf '   1) 节点列表        列表 / 详情（kctl server nodes · node export）\n'
        printf '   2) 创建节点        交互 mknode.sh · 或 kctl server node create\n'
        printf '   3) 删除节点        kctl server node remove（conf/node.sh 执行删除）\n'
        printf '\n  %s内核与服务%s\n' "$C_CYN" "$C_RST"
        printf '   4) 升级内核        kctl server upgrade（状态 / 预演 / 执行 / 回滚）\n'
        printf '   5) 服务与配置      kctl service · server config validate\n'
        printf '\n  %s诊断%s\n' "$C_CYN" "$C_RST"
        printf '   6) 日志            journalctl -u xrayls · log/error.log\n'
        printf '   7) 能力自检        kctl capabilities（本机哪些动作真的可用）\n'
        printf '\n  %s安装%s\n' "$C_CYN" "$C_RST"
        printf '   8) 按预设安装        install-preset.sh · profile 一整套（无交互）\n'
        printf '   0) 退出\n\n'
        printf '  %s--------------------------------------------%s\n' "$C_DIM" "$C_RST"
        printf '  请选择 [0-8]: '
        # ★ EOF 必须当退出：</dev/null、管道喂完按键、cron 都会走到这里。
        #   旧版在这一行只看 read 的返回值、却仍回到循环顶部 → 无限刷屏。
        read -r c || exit 0
        # 一次性动作（列表/删除/自检）在这里停一下，别让输出被下一屏盖掉；
        # 子菜单型动作（建节点/升级/服务/日志）自己每项都有 pause，返回主菜单
        # 时不再多要一次回车。
        case "$c" in
            1) act_nodes;  pause ;;
            2) act_create ;;
            3) act_delete; pause ;;
            4) act_upgrade ;;
            5) act_service ;;
            6) act_logs ;;
            7) act_caps;   pause ;;
            8) act_preset; pause ;;
            0|"") clear_scr; exit 0 ;;
            *) warn "无效选项：$c"; continue ;;
        esac
    done
}

# ---------------------------------------------------------------- 入口
case "${1:-}" in
    ''|menu|--menu)
        if [[ -z "$KCTL" ]]; then
            printf '  %s[Error]%s 找不到 kctl.sh —— 面板是它的薄壳。\n' "$C_RED" "$C_RST" >&2
            printf '  期望位置：%s/kctl.sh（与 xray-panel.sh 同目录）\n' "$ROOT" >&2
            printf '  也可显式指定：KCTL_BIN=/path/to/kctl.sh bash xray-panel.sh\n' >&2
            exit 1
        fi
        main_menu
        ;;
    status|screen|overview)
        render_head
        exit 0
        ;;
    -h|--help|help)
        sed -n '2,40p' "${BASH_SOURCE[0]:-$0}" | sed 's/^# \{0,1\}//'
        exit 0
        ;;
    *)
        # 面板不拦 kctl：`bash xray-panel.sh server nodes --json` 直接透传，
        # 这样"面板 = kctl 薄壳"在命令行上也成立，不需要记两套入口。
        if [[ -z "$KCTL" ]]; then
            printf '  %s[Error]%s 找不到 kctl.sh，无法透传命令。\n' "$C_RED" "$C_RST" >&2
            exit 1
        fi
        exec bash "$KCTL" "$@"
        ;;
esac
