#!/usr/bin/env bash
# ============================================================
# tools/check_hy2_client_fields.sh
# Hysteria2 新字段全链路: schema → create → share_meta → M YAML → 删节点清理
#   ① tag 命名: hysteria2 / REALITY / 裸 TCP 不带 -CDN; XHTTP/WS/HTTPUpgrade 保留
#   ② 接入默认档: hysteria2 默认 cdn = 0.0.0.0
#   ③ up/down, alpn, obfs/obfs-password, mport/ports+hop-interval,
#      masquerade, uTLS fingerprint (仅 vless/vmess/trojan)
#   ④ mport 无 iptables / iptables 失败必须明确失败并回滚片段
#   ⑤ 交互式 mknode 仍可按默认值走通 (pty)
#
# 全部在沙箱安装根里跑 (复制仓库 conf), 不写生产 conf/、不重启服务。
# 需要 iptables 的路径用 fake iptables, 不会碰本机防火墙。
#
# 用法: bash tools/check_hy2_client_fields.sh
# ============================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
KCTL="$HERE/kctl.sh"
[[ -f "$KCTL" ]] || { echo "找不到 kctl.sh: $KCTL" >&2; exit 1; }

TMP="$(mktemp -d -t xray-hy2fields.XXXXXX)" || exit 1
trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0; SKIP=0
pass() { PASS=$((PASS + 1)); printf '  ok    %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$*"; }
skip() { SKIP=$((SKIP + 1)); printf '  skip  %s\n' "$*"; }
group() { printf '\n-- %s\n' "$*"; }

# ---------------------------------------------------------------- 命名 (直接调函数)
group "命名: -CDN 只给真能走橙云的节点"
_nm() { bash -c "source '$HERE/conf/lib/naming.sh'; $1" 2>/dev/null; }
assert_eq() { [[ "$1" == "$2" ]] && pass "$3" || fail "$3 (得到 '$1', 期望 '$2')"; }
assert_eq "$(_nm 'x_node_tag hysteria2 1 tls cdn hysteria')" "x-hysteria201-TLS" "hysteria2 不带 -CDN"
assert_eq "$(_nm 'x_node_tag vless 1 reality cdn tcp')" "x-vless01-REALITY" "REALITY 不带 -CDN"
assert_eq "$(_nm 'x_node_tag vless 1 tls cdn tcp')" "x-vless01-TLS" "裸 TCP+TLS 不带 -CDN"
assert_eq "$(_nm 'x_node_tag vless 1 tls cdn xhttp')" "x-vless01-TLS-CDN" "XHTTP+TLS 保留 -CDN"
assert_eq "$(_nm 'x_node_tag vmess 1 tls cdn ws')" "x-vmess01-TLS-CDN" "WS+TLS 保留 -CDN"
assert_eq "$(_nm 'x_node_tag vless 1 tls cdn httpupgrade')" "x-vless01-TLS-CDN" "HTTPUpgrade+TLS 保留 -CDN"
assert_eq "$(_nm 'x_node_tag vmess 1 tls cdn')" "x-vmess01-TLS-CDN" "4 参数老调用不回归"
# x_utls 列表与 conf/share.sh 同表
_a="$(_nm 'printf "%s" "${X_UTLS_FINGERPRINTS[*]}"')"
_b="$(bash -c "source '$HERE/conf/share.sh'; printf '%s' \"\${X_UTLS_FINGERPRINTS[*]}\"" 2>/dev/null)"
assert_eq "$_a" "$_b" "naming.sh 与 share.sh 的 uTLS 指纹表一致"
[[ "$_a" == "chrome firefox edge safari 360 qq ios android random randomized" ]] \
  && pass "uTLS 列表为实测通过的 10 个" || fail "uTLS 列表异常: $_a"

# ---------------------------------------------------------------- schema
group "schema: 字段/default/枚举"
for p in hysteria2 vless; do
  bash "$KCTL" server node schema --proto "$p" --json >"$TMP/schema-$p.json" 2>"$TMP/schema-$p.err" \
    || fail "$p schema 失败: $(head -2 "$TMP/schema-$p.err" | tr '\n' ' ')"
done
python3 - "$TMP/schema-hysteria2.json" "$TMP/schema-vless.json" >"$TMP/schema.out" 2>&1 <<'PY'
import json, sys
h = json.load(open(sys.argv[1], encoding="utf-8"))["data"]
v = json.load(open(sys.argv[2], encoding="utf-8"))["data"]
def say(ok, msg): print(("ok|" if ok else "FAIL|") + msg)
def field(d, n):
    return next((f for f in (d.get("fields") or []) if f.get("name") == n), {})
ht = field(h, "tier")
say(ht.get("default") == "cdn", "hysteria2 tier.default = cdn")
say(field(h, "upmbps").get("default") == "", "upmbps 留空默认 (跟随全局/60)")
say(field(h, "downmbps").get("default") == "", "downmbps 留空默认 (跟随全局/200)")
ob = field(h, "obfs")
say(ob.get("values") == ["none", "salamander"], "obfs 枚举 = none/salamander")
say(field(h, "obfs_password").get("secret") is True,
    "obfs_password 是 secret 字段")
say(bool(field(h, "mport")), "hysteria2 有 mport 字段")
mt = field(h, "masquerade_type")
say(mt.get("values") == ["404", "string", "file", "proxy"], "masquerade_type 枚举")
say(field(h, "domain").get("name") == "domain", "hysteria2 有 domain/SNI 字段")
say(not field(h, "fingerprint"), "hysteria2 不提供客户端 uTLS 指纹字段")
fv = field(v, "fingerprint")
say(fv.get("default") == "chrome", "vless fingerprint 默认 chrome")
say(fv.get("values") == ["chrome","firefox","edge","safari","360","qq","ios","android","random","randomized"],
    "vless fingerprint 是 10 个实测值")
# hysteria2 的字段不该出现在 vless
say(not field(v, "mport") and not field(v, "obfs"), "vless 没有 hy2 专用字段")
print("DONE|")
PY
if grep -q '^DONE|' "$TMP/schema.out"; then
  while IFS='|' read -r st msg; do
    case "$st" in ok) pass "$msg" ;; FAIL) fail "$msg" ;; esac
  done < <(grep -E '^(ok|FAIL)\|' "$TMP/schema.out" || true)
else
  fail "schema 断言没跑完: $(tail -3 "$TMP/schema.out" | tr '\n' ' ')"
fi

# ---------------------------------------------------------------- 沙箱
group "真建: schema → kctl create → share_meta / YAML / iptables"
BASE="$TMP/base"; mkdir -p "$BASE"
cp -a "$HERE/conf" "$BASE/conf"
cp -f "$HERE/VERSION" "$BASE/VERSION" 2>/dev/null || true
# fake iptables (成功): 记录规则到文件, -C/-A/-D 用同一 key
BIN="$TMP/bin"; mkdir -p "$BIN"
cat > "$BIN/iptables" <<'IPT'
#!/usr/bin/env bash
state="${FAKE_IPT_STATE:?}"
args="$*"; op=""
for a in "$@"; do case "$a" in -C|-A|-D) op="$a"; break;; esac; done
key="${args//-C /}"; key="${key//-A /}"; key="${key//-D /}"
echo "$op $key" >> "$state.log"
touch "$state" 2>/dev/null
case "$op" in
  -C) grep -qxF -- "$key" "$state" 2>/dev/null; exit $? ;;
  -A) grep -qxF -- "$key" "$state" 2>/dev/null || echo "$key" >> "$state"; exit 0 ;;
  -D) if grep -qxF -- "$key" "$state" 2>/dev/null; then grep -vxF -- "$key" "$state" > "$state.tmp"; mv "$state.tmp" "$state"; exit 0; fi; exit 1 ;;
esac
exit 0
IPT
chmod +x "$BIN/iptables"
# fake iptables (失败) —— 用来验证"加不上必须明确失败且回滚"
BIN2="$TMP/bin-fail"; mkdir -p "$BIN2"
cat > "$BIN2/iptables" <<'IPT'
#!/usr/bin/env bash
echo "simulated iptables failure" >&2
exit 1
IPT
chmod +x "$BIN2/iptables"

XRAY_BIN=""
for c in /root/catmi/xray/xrayls /usr/local/bin/xray /usr/bin/xray "$(command -v xray 2>/dev/null || true)"; do
  [[ -n "$c" && -x "$c" ]] && { XRAY_BIN="$c"; break; }
done
[[ -n "$XRAY_BIN" ]] && ln -sf "$XRAY_BIN" "$BASE/xrayls" || true

free_port() { python3 - <<'PYF'
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()
PYF
}
kc_create() { # <base> <path-prefix> <params-json> <out-json>
  XRAY_ROOT="$1" XRAY_BASE="$1" XRAY_CONF_DIR="$1/conf" \
  XRAY_SHARE_DIR="$1/out/share" XRAY_OUT_DIR="$1/out" \
  PATH="$2:$PATH" FAKE_IPT_STATE="$TMP/ipt.state" \
  bash "$KCTL" server node create --json --no-reload --params "$3" >"$4" 2>"$4.err"
}
jget() { python3 -c 'import json,sys
d=json.load(open(sys.argv[1],encoding="utf-8"))
print(eval(sys.argv[2],{"d":d}))' "$1" "$2" 2>/dev/null; }

# ---- ① hy2 带全部新字段 (成功) ----
P1="$(free_port)"
kc_create "$BASE" "$BIN" \
  "{\"proto\":\"hysteria2\",\"port\":$P1,\"domain\":\"hy2.example\",\"upmbps\":45,\"downmbps\":200,\"obfs\":\"salamander\",\"obfs_password\":\"obfspw\",\"masquerade_type\":\"string\",\"masquerade_value\":\"hello\",\"mport\":\"30000-31000\"}" \
  "$TMP/hy2.json"
RC=$?
[[ $RC -eq 0 ]] && pass "kctl create hy2 (obfs/mport/masquerade/up/down) 成功" \
  || fail "kctl create hy2 失败 rc=$RC: $(tail -3 "$TMP/hy2.json.err" | tr '\n' ' ')"
TAG="$(jget "$TMP/hy2.json" '((d.get("data") or {}).get("node") or "")')"
[[ "$TAG" == "x-hysteria201-TLS" ]] && pass "默认 tag = x-hysteria201-TLS (无 -CDN)" \
  || fail "hy2 默认 tag 异常: $TAG"
[[ "$(jget "$TMP/hy2.json" '(((d.get("data") or {}).get("effective") or {}).get("tier") or "")')" == "cdn" ]] \
  && pass "hy2 effective.tier = cdn" || fail "hy2 effective.tier 不是 cdn"
# 片段
python3 - "$BASE" "$TAG" >"$TMP/frag.out" 2>&1 <<'PY'
import json, os, sys
base, tag = sys.argv[1:3]
frag = json.load(open(os.path.join(base, "conf", tag + ".json"), encoding="utf-8"))
ib = frag["inbounds"][0]
def say(ok, msg): print(("ok|" if ok else "FAIL|") + msg)
say(ib.get("listen") == "0.0.0.0", "hy2 默认监听 0.0.0.0")
say((ib.get("settings") or {}).get("masquerade") == {"type": "string", "content": "hello"},
    "settings.masquerade 落盘")
fm = ((ib.get("streamSettings") or {}).get("finalmask") or {}).get("udp") or []
say(bool(fm) and fm[0].get("type") == "salamander", "finalmask.udp.salamander 落盘")
print("DONE|")
PY
while IFS='|' read -r st msg; do
  case "$st" in ok) pass "$msg" ;; FAIL) fail "$msg" ;; esac
done < <(grep -E '^(ok|FAIL)\|' "$TMP/frag.out" || true)
grep -q '^DONE|' "$TMP/frag.out" || fail "片段断言没跑完: $(tail -2 "$TMP/frag.out" | tr '\n' ' ')"
# meta
python3 - "$BASE" "$TAG" >"$TMP/meta.out" 2>&1 <<'PY'
import json, os, sys
base, tag = sys.argv[1:3]
m = json.load(open(os.path.join(base, "out/share", tag + ".json"), encoding="utf-8"))
def say(ok, msg): print(("ok|" if ok else "FAIL|") + msg)
say(m.get("upmbps") == 45 and m.get("downmbps") == 200, "share_meta 逐节点 up/down = 45/200")
say(m.get("mport") == "30000-31000", "share_meta.mport = 30000-31000")
say("fingerprint" not in m, "hy2 不写客户端 fingerprint 到 share_meta")
print("DONE|")
PY
while IFS='|' read -r st msg; do
  case "$st" in ok) pass "$msg" ;; FAIL) fail "$msg" ;; esac
done < <(grep -E '^(ok|FAIL)\|' "$TMP/meta.out" || true)
grep -q '^DONE|' "$TMP/meta.out" || fail "meta 断言没跑完: $(tail -2 "$TMP/meta.out" | tr '\n' ' ')"
# YAML
python3 - "$BASE" "$TAG" >"$TMP/yaml.out" 2>&1 <<'PY'
import sys, os
import yaml
base, tag = sys.argv[1:3]
doc = yaml.safe_load(open(os.path.join(base, "out", tag + ".yaml"), encoding="utf-8"))
p = (doc.get("proxies") or [{}])[0]
def say(ok, msg): print(("ok|" if ok else "FAIL|") + msg)
say(p.get("up") == "45 Mbps" and p.get("down") == "200 Mbps", "YAML up/down = 45/200 Mbps")
say(p.get("alpn") == ["h3"], "YAML alpn = [h3]")
say(p.get("obfs") == "salamander" and p.get("obfs-password") == "obfspw", "YAML obfs 成对")
say(p.get("ports") == "30000-31000" and p.get("hop-interval") == 10, "YAML ports + hop-interval")
say("tls" not in p, "YAML hy2 不写无效的 tls: true")
say("client-fingerprint" not in p, "YAML hy2 不写 client-fingerprint")
say(len(str(p.get("fingerprint") or "")) == 64, "自签时 fingerprint 是证书 pin (hex sha256)")
print("DONE|")
PY
while IFS='|' read -r st msg; do
  case "$st" in ok) pass "$msg" ;; FAIL) fail "$msg" ;; esac
done < <(grep -E '^(ok|FAIL)\|' "$TMP/yaml.out" || true)
grep -q '^DONE|' "$TMP/yaml.out" || fail "YAML 断言没跑完: $(tail -2 "$TMP/yaml.out" | tr '\n' ' ')"
# iptables 规则
# fake iptables 存的是去掉操作符的规则 key (-C/-A/-D 共用)
grep -q -- "-t nat PREROUTING -p udp --dport 30000-31000 -j REDIRECT --to-ports $P1" "$TMP/ipt.state" \
  && pass "iptables PREROUTING 规则已加" || fail "iptables PREROUTING 规则缺失"
grep -q -- "-t nat OUTPUT -p udp --dport 30000-31000 -j REDIRECT --to-ports $P1" "$TMP/ipt.state" \
  && pass "iptables OUTPUT 规则已加" || fail "iptables OUTPUT 规则缺失"

# ---- ② 删节点时摘规则 (直接验 cleanup 钩子; 完整 delete 还需 systemd) ----
XRAY_BASE="$BASE" XRAY_CONF_DIR="$BASE/conf" XRAY_SHARE_DIR="$BASE/out/share" \
FAKE_IPT_STATE="$TMP/ipt.state" PATH="$BIN:$PATH" \
bash -c "source '$HERE/conf/node.sh'; cleanup_hy2_hop_for '$TAG' \"\$XRAY_CONF_DIR/$TAG.json\"" \
  >"$TMP/clean.out" 2>&1
[[ ! -s "$TMP/ipt.state" ]] && pass "cleanup_hy2_hop_for 摘掉了 PREROUTING+OUTPUT 规则" \
  || fail "规则没摘干净: $(cat "$TMP/ipt.state" | tr '\n' ' ')"

# ---- ③ mport 加不上时必须明确失败且不留片段/元数据 ----
P2="$(free_port)"; TAG2="x-hy2fail-TLS"
kc_create "$BASE" "$BIN2" \
  "{\"proto\":\"hysteria2\",\"port\":$P2,\"domain\":\"hy2f.example\",\"tag\":\"$TAG2\",\"mport\":\"32000-32100\"}" \
  "$TMP/hopfail.json"
RC=$?
[[ $RC -ne 0 ]] && pass "iptables 失败时 create 返回非 0" || fail "iptables 失败却 create 成功"
grep -qi 'iptables\|端口跳跃' "$TMP/hopfail.json" "$TMP/hopfail.json.err" \
  && pass "失败原因提到 iptables/端口跳跃" || fail "失败原因没说明是 iptables: $(head -c 300 "$TMP/hopfail.json")"
[[ ! -f "$BASE/conf/$TAG2.json" ]] && pass "失败后片段已回滚 (不存在)" \
  || fail "失败后片段仍在: $BASE/conf/$TAG2.json"
[[ ! -f "$BASE/out/share/$TAG2.json" ]] && pass "失败后元数据未写入" \
  || fail "失败后元数据仍在"

# ---- ④ vless TLS + 指纹: client-fingerprint + tag 仍带 -CDN ----
P3="$(free_port)"
kc_create "$BASE" "$BIN" \
  "{\"proto\":\"vless\",\"preset\":4,\"port\":$P3,\"domain\":\"v.example\",\"fingerprint\":\"firefox\"}" \
  "$TMP/vless.json"
RC=$?
[[ $RC -eq 0 ]] && pass "kctl create vless xhttp+tls + fingerprint=firefox 成功" \
  || fail "vless create 失败: $(tail -3 "$TMP/vless.json.err" | tr '\n' ' ')"
VTAG="$(jget "$TMP/vless.json" '((d.get("data") or {}).get("node") or "")')"
[[ "$VTAG" == x-vless*-TLS-CDN ]] && pass "XHTTP+TLS 默认 tag 仍带 -CDN ($VTAG)" \
  || fail "vless xhttp+tls tag 异常: $VTAG"
python3 - "$BASE" "$VTAG" >"$TMP/vless.out" 2>&1 <<'PY'
import json, os, sys
import yaml
base, tag = sys.argv[1:3]
m = json.load(open(os.path.join(base, "out/share", tag + ".json"), encoding="utf-8"))
p = (yaml.safe_load(open(os.path.join(base, "out", tag + ".yaml"), encoding="utf-8")).get("proxies") or [{}])[0]
def say(ok, msg): print(("ok|" if ok else "FAIL|") + msg)
say(m.get("fingerprint") == "firefox", "share_meta.fingerprint = firefox")
say(p.get("client-fingerprint") == "firefox", "YAML client-fingerprint = firefox")
print("DONE|")
PY
while IFS='|' read -r st msg; do
  case "$st" in ok) pass "$msg" ;; FAIL) fail "$msg" ;; esac
done < <(grep -E '^(ok|FAIL)\|' "$TMP/vless.out" || true)

# ---- ⑤ hy2 给 --fingerprint 必须明确拒绝 (不能静默丢) ----
P4="$(free_port)"
kc_create "$BASE" "$BIN" \
  "{\"proto\":\"hysteria2\",\"port\":$P4,\"domain\":\"hy2fp.example\",\"fingerprint\":\"firefox\"}" \
  "$TMP/hy2fp.json"
RC=$?
[[ $RC -ne 0 ]] && pass "hy2 + fingerprint 被明确拒绝" || fail "hy2 接受了 fingerprint (应拒绝)"
grep -q 'fingerprint' "$TMP/hy2fp.json" "$TMP/hy2fp.json.err" \
  && pass "拒绝原因点名 fingerprint" || fail "拒绝原因不提 fingerprint: $(head -c 300 "$TMP/hy2fp.json")"

# ---- ⑥ 交互式 mknode (pty): 新提问全部回车跳过也能建出节点 ----
group "交互式 mknode (pty): 按默认值走完 hy2"
B3="$TMP/ptybase"; mkdir -p "$B3"
cp -a "$HERE/conf" "$B3/conf"
cp -f "$HERE/VERSION" "$B3/VERSION" 2>/dev/null || true
[[ -n "$XRAY_BIN" ]] && ln -sf "$XRAY_BIN" "$B3/xrayls" || true
python3 "$HERE/tools/pty_journey.py" --repo "$HERE" --base "$B3" \
  --script conf/mknode.sh --quiet 0.6 --budget 180 \
  --keys '5 1 \n \n \n \n \n \n \n \n 3 hy2.example y :wait:6' \
  >"$TMP/pty.log" 2>&1
if [[ -f "$B3/conf/x-hysteria201-TLS.json" ]]; then
  pass "pty 交互按回车走完并建出 x-hysteria201-TLS (无 -CDN)"
else
  fail "pty 交互没建出节点: $(tail -5 "$TMP/pty.log" | tr '\n' ' ')"
fi
if [[ -f "$B3/out/x-hysteria201-TLS.yaml" ]]; then
  python3 - "$B3/out/x-hysteria201-TLS.yaml" >"$TMP/ptyyaml.out" 2>&1 <<'PY'
import sys, yaml
p = (yaml.safe_load(open(sys.argv[1], encoding="utf-8")).get("proxies") or [{}])[0]
def say(ok, msg): print(("ok|" if ok else "FAIL|") + msg)
say(p.get("up") == "60 Mbps" and p.get("down") == "200 Mbps", "交互默认 YAML up/down = 60/200 Mbps")
say(p.get("alpn") == ["h3"], "交互默认 YAML alpn = [h3]")
print("DONE|")
PY
  while IFS='|' read -r st msg; do
    case "$st" in ok) pass "$msg" ;; FAIL) fail "$msg" ;; esac
  done < <(grep -E '^(ok|FAIL)\|' "$TMP/ptyyaml.out" || true)
else
  fail "pty 交互没有生成 YAML"
fi

printf '\n  通过 %d 项，失败 %d 项，跳过 %d 项\n' "$PASS" "$FAIL" "$SKIP"
if [[ $FAIL -eq 0 ]]; then
  echo "  hy2 客户端字段自测全绿"
  exit 0
fi
echo "  hy2 客户端字段自测有失败" >&2
exit 1
