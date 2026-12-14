#!/usr/bin/env bash
# ============================================================
# tools/check_tier_loopback.sh — socks/http 的安全默认监听 + 自由度
#
# 用户原话：「socks/http 两个保持自由度，但它的默认值改成回环地址，
#            我也可以用公网地址。」
#
# 这条闸门钉住四件事：
#   ① schema 里 socks/http 的 tier 默认值是 loopback，其余协议仍是 cdn；
#      loopback 的显示标签要中性（"仅本机；可经 nginx 转发"），不能只写
#      "经 nginx 转发"—— socks/http 不走 nginx 也用这一档。
#   ② 真建一条 socks 节点、不给 --tier 时，片段必须 listen 127.0.0.1。
#   ③ 显式 --tier cdn 仍然能建出 0.0.0.0 —— 自由度没有被"安全默认"吃掉。
#   ④ --no-auth 建无认证节点时**不拒绝**，但 kctl 回执必须带 warnings，
#      且公网监听时明确说"开放代理"风险。
#
# 真实验证在**沙箱安装根**里做（复制仓库 conf + 指向已装内核的 xrayls），
# 不写生产 conf/、不重启生产服务；沙箱随 TMP 一起删掉。
#
# 用法：bash tools/check_tier_loopback.sh
# 退出码：0 全过 / 1 有失败
# ============================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
KCTL="$HERE/kctl.sh"
[[ -f "$KCTL" ]] || { echo "找不到 kctl.sh: $KCTL" >&2; exit 1; }

TMP="$(mktemp -d -t xray-tier-loopback.XXXXXX)" || exit 1
trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0; SKIP=0
pass() { PASS=$((PASS + 1)); printf '  ok    %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$*"; }
skip() { SKIP=$((SKIP + 1)); printf '  skip  %s\n' "$*"; }
group() { printf '\n-- %s\n' "$*"; }

json_py() { # <file> <python expr on d>
  python3 - "$1" "$2" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
d = doc
print(eval(sys.argv[2], {"json": json, "d": d}))
PY
}

# ---------------------------------------------------------------- ① schema
group "schema：按协议分默认档 + 中性标签"
for p in socks http vless; do
  f="$TMP/schema-$p.json"
  if ! bash "$KCTL" server node schema --proto "$p" --json >"$f" 2>"$TMP/schema-$p.err"; then
    fail "$p: schema 失败：$(head -2 "$TMP/schema-$p.err" | tr '\n' ' ')"
    continue
  fi
  python3 - "$f" "$p" >"$TMP/schema-$p.out" 2>&1 <<'PY'
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
proto = sys.argv[2]
data = doc.get("data") or {}
tier = next((f for f in (data.get("fields") or []) if f.get("name") == "tier"), {})
want = "loopback" if proto in ("socks", "http") else "cdn"
def say(ok, msg): print(("ok|" if ok else "FAIL|") + msg)
say(tier.get("default") == want, "tier.default = %s（实际 %r）" % (want, tier.get("default")))
say("loopback" in (tier.get("values") or []), "tier.values 含 loopback")
vl = tier.get("value_labels") or {}
say("loopback" in vl and "仅本机" in str(vl.get("loopback")),
    "loopback 标签中性（含“仅本机”）：%r" % (vl.get("loopback"),))
print("DONE|")
PY
  if ! grep -q '^DONE|' "$TMP/schema-$p.out"; then
    fail "$p: schema 断言没跑完：$(tail -2 "$TMP/schema-$p.out" | tr '\n' ' ')"
    continue
  fi
  while IFS='|' read -r st msg; do
    case "$st" in ok) pass "$p: $msg" ;; FAIL) fail "$p: $msg" ;; esac
  done < <(grep -E '^(ok|FAIL)\|' "$TMP/schema-$p.out" || true)
done

# ---------------------------------------------------------------- ② 离线规划
group "deploy.plan：loopback=127.0.0.1 / cdn=0.0.0.0"
if python3 - "$HERE" >"$TMP/plan.out" 2>&1 <<'PY'
import sys
sys.path.insert(0, sys.argv[1] + "/conf/lib")
import deploy
r = deploy.plan("socks", "tcp", "none", {"port": 39001, "tag": "t-lb"}, "loopback")
def say(ok, msg): print(("ok|" if ok else "FAIL|") + msg)
say(not r["errors"], "loopback 规划无错误：%r" % (r["errors"][:1],))
if r["fragment"]:
    ib = r["fragment"]["inbounds"][0]
    say(ib.get("listen") == "127.0.0.1", "loopback 监听 127.0.0.1（实际 %r）" % (ib.get("listen"),))
    say(r["meta"].get("tier") == "loopback", "meta.tier = loopback（实际 %r）" % (r["meta"].get("tier"),))
r = deploy.plan("socks", "tcp", "none", {"port": 39002, "tag": "t-cdn"}, "cdn")
say(not r["errors"], "显式 cdn 规划无错误：%r" % (r["errors"][:1],))
if r["fragment"]:
    say(r["fragment"]["inbounds"][0].get("listen") == "0.0.0.0",
        "显式 cdn 监听 0.0.0.0")
print("DONE|")
PY
then
  while IFS='|' read -r st msg; do
    case "$st" in ok) pass "$msg" ;; FAIL) fail "$msg" ;; esac
  done < <(grep -E '^(ok|FAIL)\|' "$TMP/plan.out" || true)
  grep -q '^DONE|' "$TMP/plan.out" || fail "deploy.plan 断言没跑完：$(tail -2 "$TMP/plan.out" | tr '\n' ' ')"
else
  fail "deploy.plan 导入/执行失败：$(tail -2 "$TMP/plan.out" | tr '\n' ' ')"
fi

# ---------------------------------------------------------------- ③ 真建（沙箱）
group "真建节点：默认回环 / 显式公网 / 无认证 warnings"

XRAY_BIN=""
for c in /root/catmi/xray/xrayls /opt/xray/xrayls /usr/local/bin/xray "$(command -v xray 2>/dev/null || true)"; do
  [[ -n "$c" && -x "$c" ]] && { XRAY_BIN="$c"; break; }
done
if [[ -z "$XRAY_BIN" ]] || [[ ! -d "$HERE/conf/lib" ]]; then
  skip "本机没有可用内核（xrayls/xray）—— 跳过真建节点（RN 门禁上会跑）"
else
  BASE="$TMP/base"
  mkdir -p "$BASE"
  cp -a "$HERE/conf" "$BASE/conf"
  cp -f "$HERE/VERSION" "$BASE/VERSION" 2>/dev/null || true
  ln -sf "$XRAY_BIN" "$BASE/xrayls"
  # 让 REALITY 的对外地址解析走同一份安装信息（只在沙箱里用，不外泄）
  for f in /root/catmi/xray/install_info.env /root/catmi/catmi.env; do
    [[ -f "$f" ]] && cp -f "$f" "$BASE/$(basename "$f")"
  done
  export XRAY_ROOT="$BASE" XRAY_BASE="$BASE"

  free_port() { python3 - <<'PY'
import socket
s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()
PY
  }
  cap="$(bash "$KCTL" capabilities --json 2>/dev/null \
         | python3 -c 'import json,sys;d=json.load(sys.stdin);print((d.get("data") or {}).get("commands",{}).get("server.node.create",{}).get("supported"))' 2>/dev/null || echo False)"
  if [[ "$cap" != "True" ]]; then
    skip "kctl capabilities 说 server.node.create 不可用 —— 跳过真建节点"
  else
    # ---- 默认档 ----
    p1="$(free_port)"; tag1="pcc-tier-lb-$$"
    if bash "$KCTL" server node create --json --params \
         "{\"proto\":\"socks\",\"port\":$p1,\"tag\":\"$tag1\"}" \
         >"$TMP/lb.json" 2>"$TMP/lb.err"; then
      tier1="$(json_py "$TMP/lb.json" '(((d.get("data") or {}).get("effective") or {}).get("tier"))')"
      cfg1="$(json_py "$TMP/lb.json" '((d.get("data") or {}).get("config"))')"
      listen1="$(python3 - "$cfg1" <<'PY'
import json,sys
doc=json.load(open(sys.argv[1],encoding="utf-8"))
print((doc.get("inbounds") or [{}])[0].get("listen"))
PY
)"
      [[ "$tier1" == "loopback" ]] && pass "默认 socks: effective.tier=loopback" \
        || fail "默认 socks: effective.tier=$tier1（期望 loopback）"
      [[ "$listen1" == "127.0.0.1" ]] && pass "默认 socks: 片段 listen=127.0.0.1" \
        || fail "默认 socks: 片段 listen=$listen1（期望 127.0.0.1）"
    else
      fail "默认 socks 建节点失败：$(tail -2 "$TMP/lb.err" | tr '\n' ' ')"
    fi

    # ---- 显式公网档 ----
    p2="$(free_port)"; tag2="pcc-tier-cdn-$$"
    if bash "$KCTL" server node create --json --tier cdn --params \
         "{\"proto\":\"socks\",\"port\":$p2,\"tag\":\"$tag2\"}" \
         >"$TMP/cdn.json" 2>"$TMP/cdn.err"; then
      tier2="$(json_py "$TMP/cdn.json" '(((d.get("data") or {}).get("effective") or {}).get("tier"))')"
      cfg2="$(json_py "$TMP/cdn.json" '((d.get("data") or {}).get("config"))')"
      listen2="$(python3 - "$cfg2" <<'PY'
import json,sys
doc=json.load(open(sys.argv[1],encoding="utf-8"))
print((doc.get("inbounds") or [{}])[0].get("listen"))
PY
)"
      [[ "$tier2" == "cdn" ]] && pass "显式 --tier cdn: effective.tier=cdn" \
        || fail "显式 --tier cdn: effective.tier=$tier2"
      [[ "$listen2" == "0.0.0.0" ]] && pass "显式 --tier cdn: 片段 listen=0.0.0.0" \
        || fail "显式 --tier cdn: 片段 listen=$listen2（期望 0.0.0.0）"
    else
      fail "显式 --tier cdn 建节点失败：$(tail -2 "$TMP/cdn.err" | tr '\n' ' ')"
    fi

    # ---- 无认证 + 公网：不拒绝，但必须有 warnings ----
    p3="$(free_port)"; tag3="pcc-tier-noauth-$$"
    if bash "$KCTL" server node create --json --no-auth --tier cdn --params \
         "{\"proto\":\"socks\",\"port\":$p3,\"tag\":\"$tag3\"}" \
         >"$TMP/noauth.json" 2>"$TMP/noauth.err"; then
      python3 - "$TMP/noauth.json" >"$TMP/noauth.out" 2>&1 <<'PY'
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
w = ((doc.get("data") or {}).get("warnings") or [])
def say(ok, msg): print(("ok|" if ok else "FAIL|") + msg)
say(bool(w), "无认证回执带 data.warnings（%d 条）" % len(w))
say(any(x.get("reason") == "no_auth" for x in w if isinstance(x, dict)),
    "warnings 里有 reason=no_auth")
say(any("无认证" in str(x.get("message", "")) for x in w if isinstance(x, dict)),
    "warnings 文案说明“无认证”")
say(any("开放代理" in str(x.get("message", "")) for x in w if isinstance(x, dict)),
    "公网监听时 warnings 说明“开放代理”风险")
print("DONE|")
PY
      while IFS='|' read -r st msg; do
        case "$st" in ok) pass "$msg" ;; FAIL) fail "$msg" ;; esac
      done < <(grep -E '^(ok|FAIL)\|' "$TMP/noauth.out" || true)
      grep -q '^DONE|' "$TMP/noauth.out" || fail "无认证断言没跑完：$(tail -2 "$TMP/noauth.out" | tr '\n' ' ')"
    else
      fail "无认证建节点失败（契约要求不拒绝）：$(tail -2 "$TMP/noauth.err" | tr '\n' ' ')"
    fi
  fi
fi

# ---------------------------------------------------------------- 收尾
printf '\n  通过 %d 项，失败 %d 项，跳过 %d 项\n' "$PASS" "$FAIL" "$SKIP"
if [[ $FAIL -eq 0 ]]; then
  echo "  tier 默认值自测全绿"
  exit 0
fi
echo "  tier 默认值自测有失败" >&2
exit 1
