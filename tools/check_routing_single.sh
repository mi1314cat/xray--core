#!/usr/bin/env bash
# ============================================================
# tools/check_routing_single.sh — confdir routing 唯一性静态闸门
#
# 为什么要有这道闸门
#   `xray -confdir <dir>` 合并多个 JSON 片段时，**routing 是 Override 语义**：
#   后面按文件名顺序加载的片段只要带顶层 "routing"，就把前面整份 routing
#   **替换掉**（不是合并 rules）。上游报告见
#   https://github.com/XTLS/Xray-core/issues/4593
#   （原文: "overwrites the whole array by the last file where routing rules
#   mentioned"）；任务背景引用的 #1381 是同一族"配置热控制"讨论，
#   相关还有 #6642。
#
#   本项目的安装单元就是 `xrayls -confdir conf`（bin/xray_install.sh），
#   而"所有 routing 只放 conf/out-routing.json"过去**只是约定**。后果是：
#   一条新片段带了 routing → 整机分流规则被静默替换 → 节点看着在跑，
#   分流全错。属于"静默灾难"，必须静态挡住，不能等用户发现。
#
# 判据（红 = 阻断）
#   1) conf 下（含子目录）**非空 routing** 的 JSON 文件 > 1 份        → 红
#      （打印清单；非空 = rules 非空，或 routing 里还有 domainStrategy /
#        balancers 这类非空字段）
#   2) 顶层某个"空 routing"片段（{} / {"rules":[]}）按文件名顺序排在
#      唯一那份 routing **之后** → 红（实测：它会把 rules 整份清空）
#   3) 有 xray 二进制时跑 `xray run -dump -confdir <dir>`，把合并后的
#      routing.rules 条数与唯一那份 routing 文件的 rules 条数比较，
#      不一致 → 红（守恒被破坏 = 有片段在覆盖/截断）
#
#   没有 xray 二进制、或 conf 顶层没有 JSON 片段时，只做静态计数并注明
#   "未做 dump 校验"（不会假装验过）。
#
# 用法
#   bash tools/check_routing_single.sh [CONF_DIR]
#     CONF_DIR 省略时用仓库的 conf/。
#     XRAY_BIN=<路径> 可指定内核（比如 /usr/local/bin/xrayls）；
#     设为不存在的路径 = 模拟"本机没有内核"，用来验证纯静态路径。
#
# 退出码: 0 绿 / 1 红 / 2 用法或目录错误
# ============================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
CONF_DIR="${1:-$HERE/conf}"

case "$CONF_DIR" in
    -h|--help)
        sed -n '3,44p' "${BASH_SOURCE[0]:-$0}" | sed 's/^# \{0,1\}//'
        exit 0 ;;
esac

if [[ ! -d "$CONF_DIR" ]]; then
    printf '[RED] confdir 不存在: %s\n' "$CONF_DIR" >&2
    exit 2
fi
CONF_DIR="$(cd "$CONF_DIR" && pwd)"

# 内核定位顺序: 显式 XRAY_BIN > PATH 里的 xray > 常见安装位置。
# 找不到就是"没有"，不猜。
if [[ -n "${XRAY_BIN:-}" ]]; then
    BIN="$XRAY_BIN"
    [[ -x "$BIN" ]] || BIN=""            # 指定了但不可执行 = 视为没有
else
    BIN=""
    for c in xray xrayls; do
        if command -v "$c" >/dev/null 2>&1; then
            BIN="$(command -v "$c")"
            break
        fi
    done
    if [[ -z "$BIN" ]]; then
        for c in /usr/local/bin/xray /usr/local/bin/xrayls /root/catmi/xray/xrayls; do
            if [[ -x "$c" ]]; then BIN="$c"; break; fi
        done
    fi
fi

# 真正的判定全在 python3 里做（JSON 解析 + dump + 守恒比较）。用 python3
# 而不是 jq，是因为 conf/lib 本来就硬依赖 python3，而 jq 在维护机不一定有。
if ! command -v python3 >/dev/null 2>&1; then
    printf '[RED] 需要 python3 解析 JSON（本机没有 python3，无法判定）\n' >&2
    exit 2
fi
python3 - "$CONF_DIR" "$BIN" <<'PY'
import json
import os
import subprocess
import sys

conf = sys.argv[1]
binp = sys.argv[2] if len(sys.argv) > 2 else ""

RED = "[RED]"
GRN = "[OK]"
WRN = "[WARN]"
red = 0
warn = 0


def say(s=""):
    print(s)


def r(s):
    global red
    red += 1
    say("%s %s" % (RED, s))


def w(s):
    global warn
    warn += 1
    say("%s %s" % (WRN, s))


def rel(p):
    try:
        return os.path.relpath(p, conf)
    except ValueError:
        return p


def meaningful(v):
    if v is None:
        return False
    if isinstance(v, (str, list, dict)):
        return len(v) > 0
    return bool(v)


def routing_state(path):
    """('none'|'nonempty'|'empty'|'badtype', rules_count, other_keys, err)"""
    try:
        with open(path, "r", encoding="utf-8") as fh:
            obj = json.load(fh)
    except Exception as exc:                      # JSON 坏了: 交给 -test / prepush
        return ("badjson", 0, [], str(exc))
    if not isinstance(obj, dict) or "routing" not in obj:
        return ("none", 0, [], "")
    rt = obj["routing"]
    if not isinstance(rt, dict):
        return ("badtype", 0, [], "")
    rules = rt.get("rules")
    n = len(rules) if isinstance(rules, list) else 0
    other = [k for k, v in rt.items() if k != "rules" and meaningful(v)]
    if n > 0 or other:
        return ("nonempty", n, sorted(other), "")
    return ("empty", 0, [], "")


# ---- 枚举: 顶层 = 内核真的会加载的；递归 = 约定口径（只许 out-routing.json）
top = []
for name in os.listdir(conf):
    p = os.path.join(conf, name)
    if name.endswith(".json") and os.path.isfile(p):
        top.append(p)
top.sort(key=lambda p: os.path.basename(p))       # 内核/Go filepath.Glob 是字典序
allf = []
for dirpath, dirnames, filenames in os.walk(conf):
    dirnames.sort()
    for fn in filenames:
        if fn.endswith(".json"):
            allf.append(os.path.join(dirpath, fn))
allf.sort(key=rel)

say("== routing 唯一性闸门 (confdir 是 Override 语义) ==")
say("confdir: %s" % conf)
say("顶层 json: %d 个；含子目录共 %d 个" % (len(top), len(allf)))
say("")

owners = []       # 非空 routing（递归口径，按约定计数）
top_owners = []   # 非空 routing 且真的会被 confdir 加载
bad = []
empties = []      # 空 routing 片段
for p in allf:
    state, n, other, err = routing_state(p)
    if state == "nonempty":
        owners.append((rel(p), n, other, p in top, p))
        if p in top:
            top_owners.append((rel(p), n, other, p))
    elif state == "empty":
        empties.append((rel(p), p in top, p))
    elif state == "badjson":
        bad.append((rel(p), err))

say("非空 routing 文件数量: %d" % len(owners))
for name, n, other, is_top, _p in owners:
    tail = "rules=%d" % n
    if other:
        tail += " 其它字段=%s" % ",".join(other)
    tail += "" if is_top else "  (在子目录里: confdir 不加载，实测不递归)"
    say("  - %s  %s" % (name, tail))
if not owners:
    say("  (无)")

# ---- 判据 1: 多份非空 routing
if len(owners) > 1:
    r("%d 份非空 routing —— confdir 是 Override 语义，多份 routing 会互相覆盖（不是合并）。" % len(owners))
    say("    后加载（文件名靠后）的那份整份替换前面的 → 其余片段的分流规则**静默消失**。")
    say("    上游报告: https://github.com/XTLS/Xray-core/issues/4593")
    say("    修法: 只留 conf/out-routing.json 一份，把别的片段的 routing 并进去。")
elif len(owners) == 1:
    say("%s 只有 1 份非空 routing: %s" % (GRN, owners[0][0]))
    if not owners[0][3]:
        w("%s 是子目录里的片段：xray -confdir 只读顶层 *.json（本机实测不递归），"
          "它不会被加载 → 这份 routing 等于没写。" % owners[0][0])
else:
    say("%s 没有非空 routing 片段（0 份），不存在互相覆盖" % GRN)

# ---- 判据 2: 空 routing 排在 owner 之后 → 会把 rules 清空（实测）
if empties:
    say("")
    say("空 routing 片段（{} 或 {\"rules\":[]}）: %d 个" % len(empties))
    last_owner = top_owners[-1][0] if top_owners else ""
    last_key = os.path.basename(top_owners[-1][3]) if top_owners else ""
    for name, is_top, _p in empties:
        base = os.path.basename(_p)
        if not is_top:
            continue
        if last_key and base > last_key:
            r("%s 带空 routing，且按文件名顺序排在 %s 之后加载 → 会把它的 rules 整份清空"
              "（实测: 合并后 rules=0，等价于整机分流全丢）。" % (name, last_owner))
        elif last_key:
            w("%s 带空 routing，但排在 %s 之前加载，当前无害；改个文件名就会翻车 → 建议删掉这个空 routing 键。"
              % (name, last_owner))
        else:
            w("%s 带空 routing，不产生任何规则（conf 里本来也没有非空 routing）。" % name)

# ---- 判据 3: dump 守恒
say("")
say("-- dump 校验 --")
if not binp:
    say("%s 未做 dump 校验：本机没有 xray 二进制（只做了静态计数）。" % WRN)
elif not top:
    say("%s 未做 dump 校验：conf 顶层没有 json 片段，confdir 无法 dump。" % WRN)
else:
    def run_dump(d):
        try:
            cp = subprocess.run([binp, "run", "-dump", "-confdir", d],
                                capture_output=True, text=True, timeout=90)
        except Exception as exc:
            return ("exc", str(exc))
        if cp.returncode != 0:
            err = (cp.stderr or cp.stdout or "").strip().splitlines()
            return ("rc", "rc=%d: %s" % (cp.returncode, err[0] if err else "无输出"))
        try:
            return ("ok", json.loads(cp.stdout))
        except Exception:
            return ("badjson", "dump 输出不是合法 JSON")

    def rules_of(obj):
        """(True, 条数) = dump 里有 routing.rules；(False, None) = 没有这个键"""
        if not isinstance(obj, dict):
            return (False, None)
        rt = obj.get("routing")
        if not isinstance(rt, dict) or "rules" not in rt:
            return (False, None)
        rules = rt["rules"]
        return (True, len(rules) if isinstance(rules, list) else 0)

    kind, payload = run_dump(conf)
    if kind != "ok":
        w("dump 失败（%s），未做 rules 守恒校验" % payload)
    else:
        has_rules, merged_n = rules_of(payload)
        merged_known = has_rules
        if not has_rules and not top_owners:
            # 顶层压根没有 routing 片段 → 合并结果必然是 0 条，不存在歧义
            merged_known, merged_n = True, 0
        if not has_rules and top_owners and not merged_known:
            if max(o[1] for o in top_owners) == 0:
                # 唯一那份 routing 本身 0 条规则（只有 domainStrategy 之类），
                # 合并后 rules 必然也是 0 —— 不涉及"dump 丢规则"的歧义
                merged_known, merged_n = True, 0
            else:
                # 两种可能必须分清，否则这道闸门会在两个方向上错：
                #   (a) 该版本 dump 根本不打印 rules（26.2.6 的报告 #6642）→ 当成红会误杀；
                #   (b) routing 真的被清空/没加载 → 当成"无法判定"会漏掉静默灾难。
                # 判据: 把最后那份 routing 文件单独 dump 一次。单独 dump 能显示 rules
                #       且条数对得上，说明这个二进制的 dump 可信 → 合并结果就是 0 条。
                probe_ok = False
                import shutil
                import tempfile
                td = tempfile.mkdtemp(prefix="rtgate.")
                try:
                    src = top_owners[-1][3]
                    shutil.copy2(src, os.path.join(td, os.path.basename(src)))
                    pk, pv = run_dump(td)
                    if pk == "ok":
                        pk_has, pk_n = rules_of(pv)
                        probe_ok = bool(pk_has) and pk_n == top_owners[-1][1]
                finally:
                    shutil.rmtree(td, ignore_errors=True)
                if probe_ok:
                    say("dump 里没有 routing.rules，但把该 routing 文件单独 dump 能正常显示 "
                        "rules → 判定合并结果就是 0 条")
                    merged_known, merged_n = True, 0
                else:
                    w("dump 输出里没有 routing.rules；该版本的 dump 可能不打印 rules"
                      "（见 https://github.com/XTLS/Xray-core/issues/6642），未做守恒断言")
        if merged_known:
            say("dump 合并后 routing.rules: %d 条（xray=%s）" % (merged_n, binp))
            if len(top_owners) == 1:
                name, own_n, _o, _p = top_owners[0]
                if merged_n == own_n:
                    say("%s 与唯一 routing 文件 %s 的 rules=%d 一致（守恒）"
                        % (GRN, name, own_n))
                else:
                    r("合并后 routing.rules=%d ≠ 唯一 routing 文件 %s 的 rules=%d"
                      % (merged_n, name, own_n))
                    say("    说明有别的片段在覆盖/截断这份 routing（Override 语义），"
                      "节点会看着在跑但分流错。")
            elif len(top_owners) == 0:
                if merged_n > 0:
                    r("静态扫描没找到非空 routing，但 dump 合并出 %d 条规则"
                      "（扫描口径漏了，闸门需修）" % merged_n)
                else:
                    say("%s 合并后也没有 routing.rules，与静态 0 份一致" % GRN)
            else:
                # 已经因为多份而红了，这里补一条"实际生效的是哪份"
                name, own_n, _o, _p = top_owners[-1]
                say("    实际生效的是最后加载的 %s（rules=%d）；dump 合并后 rules=%d"
                    % (name, own_n, merged_n))
                if merged_n != own_n:
                    r("dump rules=%d ≠ 最后加载的 %s 的 rules=%d（连'最后一份赢'都不成立，"
                      "合并结果不可预期）" % (merged_n, name, own_n))

for name, err in bad:
    w("无法解析，跳过计数: %s (%s)" % (name, err))

say("")
if red:
    say("结果: 红 —— 有 %d 项阻断问题（routing 覆盖会让整机分流静默失效）" % red)
    sys.exit(1)
say("结果: 绿 —— confdir 里最多一份非空 routing，且没有排在它后面的空 routing")
sys.exit(0)
PY
rc=$?
if [[ "$rc" -gt 2 ]]; then
    # python 异常退出（不是我们的 0/1）也不能当绿
    printf '[RED] 闸门内部错误（python rc=%d）\n' "$rc" >&2
    exit 1
fi
exit "$rc"
