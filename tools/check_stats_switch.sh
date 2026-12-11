#!/usr/bin/env bash
# ============================================================
# tools/check_stats_switch.sh — `kctl.sh server stats` 的沙箱自测（R3-B1）
#
# 为什么要有这个自测
#   面板那句 "xray 未开 api/stats（需追加 api+stats 配置并重启一次）" 背后是
#   一个**会写内核配置、会重启服务**的动作。这类动作最容易出三种事：
#     ① 默认就改了行为（没点开关，conf 已经不一样了）；
#     ② 写坏了不收拾（留下一个内核拒绝的片段）；
#     ③ 幂等是假的（连续 enable 两次重复写入/重复重启）。
#   所以这里全部在 mktemp 的假安装根里跑，用一个**内核桩**代替真 xray，
#   逐条钉住：默认关闭（sha256 逐字节不变）、回执形状（契约 §2.1 的 7 个键）、
#   片段内容（api/stats/policy/metrics/dokodemo，且**不带 routing**）、
#   两次 enable 不重写、失败必删文件回滚、别人的 90-api.json 不覆盖不删除、
#   disable 删完反而加载不了时**原样还原**。
#
#   真机（RN）上还要再验一遍"端口在听 + /debug/vars 真有 stats.inbound"，
#   那是本脚本替代不了的；本脚本只保证适配层逻辑不自相矛盾。
#
# 用法：bash tools/check_stats_switch.sh
# 退出码：0 全过 / 1 有失败
# ============================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
KCTL="$HERE/kctl.sh"
GATE="$HERE/tools/check_routing_single.sh"
[[ -f "$KCTL" ]] || { echo "找不到 kctl.sh: $KCTL" >&2; exit 1; }

TMP="$(mktemp -d -t kctl-stats.XXXXXX)" || exit 1
trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); printf '  ok    %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$*"; }
group() { printf '\n-- %s\n' "$*"; }
eq() { if [[ "$2" == "$3" ]]; then pass "$1 = $3"; else fail "$1 期望 [$2] 实际 [$3]"; fi; }

# ---------------------------------------------------------------- 假安装根
# 只造 stats 真正读的东西：conf/（00-base + 一个节点片段）+ 一个内核桩。
# 内核桩实现 kctl 用到的两件事：`version`、`run -test -confdir <dir>`。
#   * -test 会**真的**把目录里每个 *.json 解析一遍（非法 JSON / 空目录直接失败），
#     这比"永远回 Configuration OK."更接近内核，也才有资格测回滚；
#   * 根里有 FAIL_TEST 文件时一律回 23（模拟内核拒绝这份片段）。
make_root() { # <dir> [with_bin=1]
  local r="$1" withbin="${2:-1}"
  mkdir -p "$r/conf"
  printf '{"log":{"loglevel":"warning"},"outbounds":[{"protocol":"freedom"}]}\n' \
    >"$r/conf/00-base.json"
  cat >"$r/conf/10-node.json" <<'EOS'
{"inbounds":[{"tag":"x-test","protocol":"vless","listen":"0.0.0.0","port":30001,"settings":{"clients":[{"id":"11111111-1111-1111-1111-111111111111"}],"decryption":"none"}}]}
EOS
  if [[ "$withbin" == "1" ]]; then
    cat >"$r/xrayls" <<'EOS'
#!/usr/bin/env bash
# 内核桩（check_stats_switch.sh 专用）：version / run -test -confdir
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
case "${1:-}" in
  version) echo "Xray 0.0.0-stub (kctl sandbox)"; echo "stub"; exit 0 ;;
  run)
    dir=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        -test) shift ;;
        -confdir) dir="${2:-}"; shift 2 ;;
        *) shift ;;
      esac
    done
    if [[ -f "$here/FAIL_TEST" ]]; then
      echo "Failed to start: forced failure (stub)" >&2; exit 23
    fi
    [[ -d "$dir" ]] || { echo "Failed to start: confdir not found: $dir" >&2; exit 1; }
    python3 - "$dir" <<'PY' || { echo "Failed to start: invalid fragment" >&2; exit 1; }
import glob, json, os, sys
files = sorted(glob.glob(os.path.join(sys.argv[1], "*.json")))
if not files:
    raise SystemExit("no json fragment in confdir")
for p in files:
    json.load(open(p, encoding="utf-8"))
print("stub: loaded %d fragment(s)" % len(files))
PY
    echo "Configuration OK."
    exit 0 ;;
esac
exit 0
EOS
    chmod +x "$r/xrayls"
  fi
}

kctl() { # <root> <args...>
  local r="$1"; shift
  XRAY_ROOT="$r" XRAY_BASE="$r" bash "$KCTL" "$@"
}

snap() { # <root> -> "sha256  相对路径" 每行一个（仅 conf 顶层 *.json，按名排序）
  local d="$1/conf"
  [[ -d "$d" ]] || return 0
  ( cd "$d" && find . -maxdepth 1 -name '*.json' -printf '%f\n' | sort | while IFS= read -r f; do
      printf '%s  %s\n' "$(sha256sum "$f" | cut -d' ' -f1)" "$f"
    done )
}

md5() { md5sum "$1" 2>/dev/null | cut -d' ' -f1; }

# ---------------------------------------------------------------- 片段形状断言
# 逐条检查"我们写出去的东西"，任何一条不符都算失败（能力表之外的第二个谎言源）
json_shape() { # <path>
  python3 - "$1" <<'PY'
import json, sys
fails = []
def ck(name, cond, extra=""):
    if not cond:
        fails.append("%s %s" % (name, extra))

def walk_routing(o, path="root"):
    hits = []
    if isinstance(o, dict):
        for k, v in o.items():
            if k == "routing":
                hits.append(path + ".routing")
            hits += walk_routing(v, path + "." + str(k))
    elif isinstance(o, list):
        for i, v in enumerate(o):
            hits += walk_routing(v, "%s[%d]" % (path, i))
    return hits

try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception as e:
    print("FAIL  片段不是合法 JSON: %s" % e)
    raise SystemExit(0)

ck("顶层是对象", isinstance(d, dict))
api = d.get("api") if isinstance(d, dict) else None
ck("api.tag == api", isinstance(api, dict) and api.get("tag") == "api", api)
svc = api.get("services") if isinstance(api, dict) else None
ck("api.services 含 StatsService", isinstance(svc, list) and "StatsService" in svc, svc)
ck("api.services 含 HandlerService", isinstance(svc, list) and "HandlerService" in svc, svc)
ck("stats 是对象（启用量化）", isinstance(d.get("stats"), dict), d.get("stats"))
pol = d.get("policy") or {}
sysp = (pol.get("system") or {}) if isinstance(pol, dict) else {}
lk = (pol.get("levels") or {}).get("0") or {} if isinstance(pol, dict) else {}
ck("policy.system.statsInboundUplink", sysp.get("statsInboundUplink") is True)
ck("policy.system.statsInboundDownlink", sysp.get("statsInboundDownlink") is True)
ck("policy.levels.0.statsUserUplink", lk.get("statsUserUplink") is True)
met = d.get("metrics") or {}
ck("metrics.listen == 127.0.0.1:19001", isinstance(met, dict) and met.get("listen") == "127.0.0.1:19001", met)
ck("api.listen == 127.0.0.1:19011（gRPC 控制面，无需 routing）",
   isinstance(api, dict) and api.get("listen") == "127.0.0.1:19011", api.get("listen") if isinstance(api, dict) else api)
# 不带 dokodemo 入站：26.11.9 上 tag=api 的 dokodemo 要一条 routing(api->api)
# 才接得进 API，而独立片段不许带 routing → 那种入站只会把连接转回自己。
ck("没有 inbounds（不带 dokodemo：无 routing 时它只会自环）",
   not d.get("inbounds"))
hits = walk_routing(d)
ck("全文件没有 routing 键（confdir Override 闸门）", not hits, hits)
print("SHAPE_FAIL=%d" % len(fails))
for f in fails:
    print("  - %s" % f)
PY
}

receipt_keys() { # <json> -> 逗号分隔的 data 键（排序）
  printf '%s' "$1" | python3 -c 'import json,sys
d=json.load(sys.stdin)["data"]
print(",".join(sorted(d)))' 2>/dev/null
}

# ================================================================ 0) 默认关闭
group "0) 默认关闭：status 只读、conf 逐字节不变"
R="$TMP/root"; make_root "$R"
BASE="$(snap "$R")"
BASE_N="$(printf '%s\n' "$BASE" | grep -c . || true)"

out="$(kctl "$R" server stats status --json)"; rc=$?
eq "status 退出码" 0 "$rc"
eq "data 键 = 契约 §2.1 的 7 个" \
   "config_ref,enabled,endpoint,format,granularity,reason,secret_file" "$(receipt_keys "$out")"
eq "status.enabled" "False" "$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["enabled"])')"
eq "status.endpoint" "None" "$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["endpoint"])')"
eq "status.granularity" "per-inbound" "$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["granularity"])')"
eq "status.format" "xray-debug-vars" "$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["format"])')"
eq "status.secret_file" "None" "$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["secret_file"])')"
eq "status.config_ref" "$R/conf/90-api.json" "$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["config_ref"])')"
rl="$(printf '%s' "$out" | python3 -c 'import json,sys;print(len(json.load(sys.stdin)["data"]["reason"] or ""))')"
[[ "${rl:-0}" -gt 0 ]] && pass "status.reason 非空（说明了为什么没开）" || fail "status.reason 为空"
eq "status 没写任何文件（文件数不变）" "$BASE_N" "$(snap "$R" | grep -c . || true)"
if [[ "$(snap "$R")" == "$BASE" ]]; then pass "status 后 conf 逐字节相同（sha256 一致）"; else fail "status 改动了 conf"; fi

cap="$(kctl "$R" capabilities --json)"
eq "capabilities.server.stats.supported" "True" \
   "$(printf '%s' "$cap" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["commands"]["server.stats"]["supported"])')"
# 缺 conf/（没装服务端）→ 必须 false + reason。这是"能力表不撒谎"的负向断言。
R4="$TMP/root-noconf"; mkdir -p "$R4"; : >"$R4/xray-panel.sh"
cap4="$(kctl "$R4" capabilities --json)"
eq "缺 conf/ → server.stats.supported" "False" \
   "$(printf '%s' "$cap4" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["commands"]["server.stats"]["supported"])')"
r4="$(printf '%s' "$cap4" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["commands"]["server.stats"].get("reason") or "")')"
[[ "$r4" == *"conf/"* ]] && pass "缺 conf/ → reason 点明缺 conf/：$r4" || fail "缺 conf/ 的 reason 不清楚：$r4"

# 缺内核二进制 → false。本机若在标准位置装了真 xray（/usr/local/bin/xray 等），
# 这个情形在沙箱里**造不出来**（kctl 的候选表会找到它）——那就如实 skip，
# 不假装测过。
if [[ -x /usr/local/bin/xray || -x /usr/bin/xray ]] || command -v xray >/dev/null 2>&1; then
  printf '  skip  本机标准位置有真实 xray（%s），无法在沙箱里模拟"缺内核"
' \
    "$(command -v xray 2>/dev/null || echo /usr/local/bin/xray)"
else
  R2="$TMP/root-nobin"; make_root "$R2" 0
  cap2="$(kctl "$R2" capabilities --json)"
  eq "缺内核二进制 → server.stats.supported" "False" \
     "$(printf '%s' "$cap2" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["commands"]["server.stats"]["supported"])')"
  [[ -n "$(printf '%s' "$cap2" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["commands"]["server.stats"].get("reason") or "")')" ]] \
    && pass "缺内核二进制 → 有 reason" || fail "缺内核二进制没有 reason"
fi

# ================================================================ 1) enable
group "1) enable：写片段 + 冷校验；节点文件逐字节不变"
out="$(kctl "$R" server stats enable --json)"; rc=$?
eq "enable 退出码" 0 "$rc"
eq "enable.enabled" "True" "$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["enabled"])')"
eq "enable.endpoint" "http://127.0.0.1:19001" "$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["endpoint"])')"
[[ -f "$R/conf/90-api.json" ]] && pass "conf/90-api.json 已写入" || fail "conf/90-api.json 没写出来"
shape="$(json_shape "$R/conf/90-api.json")"
printf '%s\n' "$shape" | sed -n '1,20p'
if [[ "$shape" == *"SHAPE_FAIL=0"* ]]; then pass "片段形状全部符合（api/api.listen/stats/policy/metrics + 无 routing）"
else fail "片段形状不符"; fi
NODE_SHA_OK=1
while IFS= read -r line; do
  [[ -n "$line" ]] || continue
  grep -qxF -- "$line" <<<"$BASE" || NODE_SHA_OK=0
done <<<"$(snap "$R" | grep -v '90-api.json')"
(( NODE_SHA_OK )) && pass "原有 conf 片段 sha256 全部未变（没碰 00-base / 节点片段）" || fail "原有片段被改动"
eq "conf 只多出 1 个文件" "$((BASE_N + 1))" "$(snap "$R" | grep -c . || true)"
MD5_1="$(md5 "$R/conf/90-api.json")"

group "2) 幂等：第二次 enable 不重写、不重复"
SNAP1="$(snap "$R")"
out="$(kctl "$R" server stats enable --json)"; rc=$?
eq "第二次 enable 退出码" 0 "$rc"
eq "第二次 enable.enabled" "True" "$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["enabled"])')"
eq "90-api.json 内容逐字节相同（md5）" "$MD5_1" "$(md5 "$R/conf/90-api.json")"
if [[ "$(snap "$R")" == "$SNAP1" ]]; then pass "第二次 enable 后 conf 全部 sha256 不变"; else fail "第二次 enable 改动了 conf"; fi
msg="$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["message"])')"
[[ "$msg" == *"未改动"* || "$msg" == *"未重复写入"* ]] && pass "回执 message 说明了「没重复写入」" \
  || fail "第二次 enable 的 message 没说明幂等：$msg"

group "2b) 旧形状（上一版片段）→ 自动重写成当前形状"
python3 - "$R/conf/90-api.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p, encoding="utf-8"))
d["api"].pop("listen", None)          # 模拟上一版：api 没有 listen
d["inbounds"] = [{"tag": "api", "listen": "127.0.0.1", "port": 19011,
                  "protocol": "dokodemo-door", "settings": {"address": "127.0.0.1"}}]
json.dump(d, open(p, "w", encoding="utf-8"), ensure_ascii=False)
PY
OLD_MD5="$(md5 "$R/conf/90-api.json")"
out="$(kctl "$R" server stats enable --json)"; rc=$?
eq "旧形状上 enable 退出码" 0 "$rc"
[[ "$(md5 "$R/conf/90-api.json")" != "$OLD_MD5" ]] && pass "旧版片段被重写成当前形状（不会卡在旧内容上）" \
  || fail "旧版片段没被重写"
msg2="$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["message"])')"
[[ "$msg2" == *"已按新形状重写"* ]] && pass "回执说明了重写原因" || fail "回执没说明重写：$msg2"

group "3) enable 后 status"
out="$(kctl "$R" server stats status --json)"; rc=$?
eq "status 退出码" 0 "$rc"
eq "status.enabled" "True" "$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["enabled"])')"
eq "status.endpoint" "http://127.0.0.1:19001" "$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["endpoint"])')"
eq "status.config_ref 指向自己写的片段" "$R/conf/90-api.json" \
   "$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["config_ref"])')"
r="$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["reason"] or "")')"
# 沙箱里没有 xrayls 单元 → 端口不会在听 → reason 必须点名 19001（不许假装能读）
[[ "$r" == *"19001"* ]] && pass "status.reason 如实点出端口未监听（沙箱无单元）: $r" \
  || fail "status.reason 没点出端口状态：$r"

# ================================================================ 4) disable
group "4) disable：只删自己的文件，conf 逐字节回到开启前"
out="$(kctl "$R" server stats disable --json)"; rc=$?
eq "disable 退出码" 0 "$rc"
eq "disable.enabled" "False" "$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["enabled"])')"
[[ ! -f "$R/conf/90-api.json" ]] && pass "90-api.json 已删除" || fail "90-api.json 还在"
if [[ "$(snap "$R")" == "$BASE" ]]; then pass "disable 后 conf 与开启前逐字节相同（sha256 全部一致）"
else fail "disable 后 conf 与基线不一致"; diff <(printf '%s\n' "$BASE") <(snap "$R") || true; fi
out="$(kctl "$R" server stats disable --json)"; rc=$?
eq "第二次 disable 退出码（幂等）" 0 "$rc"
eq "第二次 disable.enabled" "False" "$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["enabled"])')"
if [[ "$(snap "$R")" == "$BASE" ]]; then pass "第二次 disable 仍无改动"; else fail "第二次 disable 改了 conf"; fi

# ================================================================ 5) 失败回滚
group "5) 写入后校验失败 → 删文件回滚"
: >"$R/FAIL_TEST"
out="$(kctl "$R" server stats enable --json)"; rc=$?
eq "内核拒绝时 enable 退出码" 1 "$rc"
eq "内核拒绝时 ok" "False" "$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["ok"])')"
[[ ! -f "$R/conf/90-api.json" ]] && pass "失败后 90-api.json 已删除（回滚）" || fail "失败后仍留着 90-api.json"
if [[ "$(snap "$R")" == "$BASE" ]]; then pass "回滚后 conf 与基线逐字节相同"; else fail "回滚后 conf 有残留"; fi
m="$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["message"])')"
[[ "$m" == *"回滚"* ]] && pass "失败回执说明了已回滚" || fail "失败回执没说回滚：$m"
rm -f "$R/FAIL_TEST"
out="$(kctl "$R" server stats enable --json)"; rc=$?
eq "撤掉故障后 enable 恢复可用" 0 "$rc"
kctl "$R" server stats disable --json >/dev/null 2>&1 || true

# ================================================================ 6) 别人的片段
group "6) 已有别人的 90-api.json：不覆盖、不删除、不认领"
printf '{"inbounds":[{"tag":"api","protocol":"dokodemo-door","port":19999}]}\n' >"$R/conf/90-api.json"
FOREIGN_MD5="$(md5 "$R/conf/90-api.json")"
out="$(kctl "$R" server stats enable --json)"; rc=$?
eq "foreign 时 enable 退出码（CONFLICT）" 5 "$rc"
eq "foreign 时 enable.code" "CONFLICT" "$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["code"])')"
eq "foreign 文件内容未被覆盖" "$FOREIGN_MD5" "$(md5 "$R/conf/90-api.json")"
out="$(kctl "$R" server stats disable --json)"; rc=$?
eq "foreign 时 disable 退出码（不删别人的）" 5 "$rc"
[[ -f "$R/conf/90-api.json" ]] && pass "foreign 文件还在（没被 disable 删掉）" || fail "disable 删掉了别人的文件"
out="$(kctl "$R" server stats status --json)"; rc=$?
eq "foreign 时 status.enabled" "False" "$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["enabled"])')"
[[ "$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"]["reason"] or "")')" == *"不是本开关写的形状"* ]] \
  && pass "foreign 时 status.reason 说明了不认领" || fail "foreign 时 reason 没说明"
rm -f "$R/conf/90-api.json"

# ================================================================ 7) 删完反而坏
group "7) disable 删完反而加载不了 → 原样还原、不重启"
R3="$TMP/root-only"; mkdir -p "$R3/conf"
cp -a "$R/xrayls" "$R3/xrayls"
out="$(kctl "$R3" server stats enable --json)"; rc=$?
eq "空 conf 上 enable（只有你要写的片段）" 0 "$rc"
M1="$(md5 "$R3/conf/90-api.json")"
out="$(kctl "$R3" server stats disable --json)"; rc=$?
eq "删完 conf 为空 → disable 退出码（INVALID_CONFIG）" 1 "$rc"
[[ -f "$R3/conf/90-api.json" ]] && pass "片段已原样还原（没把用户搞成加载不了）" || fail "片段没还原"
eq "还原后的内容与原片段逐字节相同" "$M1" "$(md5 "$R3/conf/90-api.json")"

# ================================================================ 8) 参数
group "8) 参数校验"
out="$(kctl "$R" server stats foo --json)"; rc=$?
eq "未知子命令退出码（UNSUPPORTED）" 3 "$rc"
out="$(kctl "$R" server stats enable --bogus --json)"; rc=$?
eq "多余参数退出码（INVALID_ARGUMENT）" 2 "$rc"

# ================================================================ 9) routing 闸门
group "9) routing 唯一性闸门：我们的片段必须不参与 routing 覆盖"
RG="$TMP/root-routing"; make_root "$RG"
cat >"$RG/conf/out-routing.json" <<'EOS'
{"routing":{"domainStrategy":"IPIfNonMatch","rules":[{"type":"field","domain":["cdn.example.com"],"outboundTag":"direct"}]}}
EOS
kctl "$RG" server stats enable --json >/dev/null 2>&1 || true
xray_bin_off="$TMP/no-such-xray"
gout="$(XRAY_BIN="$xray_bin_off" bash "$GATE" "$RG/conf" 2>&1)"; grc=$?
eq "闸门退出码（有 routing 主 + 我们的片段）" 0 "$grc"
[[ "$gout" == *"只有 1 份非空 routing"* ]] && pass "闸门认定只有 1 份非空 routing" \
  || { fail "闸门没看到唯一 routing"; printf '%s\n' "$gout" | tail -5; }
# 负向对照：把 routing 塞进我们的片段 → 闸门必须红（证明上面那次绿不是空转）
python3 - "$RG/conf/90-api.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p, encoding="utf-8"))
d["routing"] = {"rules": [{"type": "field", "domain": ["cdn.example.com"], "outboundTag": "direct"}]}
json.dump(d, open(p, "w", encoding="utf-8"), ensure_ascii=False)
PY
gout2="$(XRAY_BIN="$xray_bin_off" bash "$GATE" "$RG/conf" 2>&1)"; grc2=$?
eq "负向对照（我们的片段带 routing）闸门退出码" 1 "$grc2"

# ================================================================ 结果
printf '\n\033[36m═══ 结果: %d 通过, %d 失败 ═══\033[0m\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
