#!/usr/bin/env bash
# 自测：xray 回落 (fallbacks) —— 多路数组 + 本机硬闸 + 内核互斥（R2-3）。
#
# 契约：handoff/design-2026-12-12/R2-CONTRACT.md §3.2（形状/规则）、
#       §3.3（schema 字段）、§3.4-2（本脚本就是那一条的验收物）。
#
# 全程**不联网**、不碰本机内核安装、不重启任何服务、不写 /root/catmi：
#   · 安装根 = mktemp 目录（XRAY_ROOT 指过去）；
#   · `mknode` 是"真生成器 + 假入口"的小桥：它直接调 conf/lib/node_build.py
#     生成片段，所以断言的是**真 JSON**，不是手抄的样例；
#   · 内核校验用本机 `xray run -test`（本机没有 xray 二进制就 SKIP，不算通过）。
#
# 覆盖：
#   [1]-[5] 老字段 fallback_dest 的本机硬闸（2026-12-10 的验收，原样保留）
#   [6]     生成器：3 条 fallback（alpn + path + 默认，默认放最后）→
#           `xray run -test` 通过，且数组顺序/键值**逐字**相符
#   [7]     生成器：REALITY / alpn=quic / 缺 dest / decryption≠none
#   [8]     kctl --params：同一个 3 条数组（数组形态 + JSON 字符串形态）
#   [9]     kctl --params：4 个非法用例的 code / data.field
#   [10]    兼容性：fallbacks + fallback_dest（末尾追加）/ 只给 fallback_dest
#
# 用法：bash tools/check_fallback_local.sh
# 退出码：0 全通过 / 1 有失败
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KCTL="$HERE/kctl.sh"
[[ -f "$KCTL" ]] || { echo "找不到 kctl.sh: $KCTL" >&2; exit 1; }
NB="$HERE/conf/lib/node_build.py"
[[ -f "$NB" ]] || { echo "找不到生成器: $NB" >&2; exit 1; }

TMP="$(mktemp -d -t kctl-fbcheck.XXXXXX)" || exit 1
trap 'rm -rf "$TMP"' EXIT
ROOT="$TMP/root"
mkdir -p "$ROOT/conf/lib"
printf 'selftest\n' > "$ROOT/VERSION"

# 自签证书：片段里有真 certificates，`xray run -test` 才有意义。
CERT="$TMP/tls.crt"; KEY="$TMP/tls.key"
if command -v openssl >/dev/null 2>&1; then
  openssl req -x509 -newkey rsa:2048 -nodes -keyout "$KEY" -out "$CERT" \
    -days 1 -subj "/CN=example.com" >/dev/null 2>&1
fi

# ---- 假预置表：行格式 proto|transport|security|label|note|enh -----------------
# 1 vless tcp tls          2 vless xhttp tls    3 vless tcp reality
# 4 vless xhttp tls mlkem  5 trojan tcp tls
cat > "$ROOT/conf/lib/preset.sh" <<'EOS'
x_preset_protocols() { printf 'vless trojan\n'; }
x_preset_count() { printf '4\n'; }
X_PRESETS=("vless|tcp|tls|||" "vless|xhttp|tls|||" "vless|tcp|reality|||" \
           "vless|xhttp|tls|||mlkem" "trojan|tcp|tls|||")
EOS

# ---- 假 mknode：入口是假，生成器是**真** ------------------------------------
# kctl 只通过环境变量交回落（MK_FALLBACKS / MK_FALLBACK_PORT），这里按真
# mknode 的 python 桥同样的口径把 env 翻成 opts，再调 node_build 生成片段。
cat > "$ROOT/conf/mknode.sh" <<'EOS'
#!/usr/bin/env bash
set -uo pipefail
proto=vless; port=30443; tag=x-selftest; preset=1; domain=""; cert=""; key=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --proto|--protocol) proto="${2:-vless}"; shift 2 ;;
    --port)             port="${2:-30443}";  shift 2 ;;
    --tag)              tag="${2:-x-selftest}"; shift 2 ;;
    --preset)           preset="${2:-1}";    shift 2 ;;
    --domain)           domain="${2:-}";     shift 2 ;;
    --cert)             cert="${2:-}";       shift 2 ;;
    --key)              key="${2:-}";        shift 2 ;;
    *) shift ;;
  esac
done
# 假预置表：序号 → transport|security（与 preset.sh 的 6 列口径一致）
case "$preset" in
  1) tr=tcp;    sec=tls ;;
  2) tr=xhttp;  sec=tls ;;
  3) tr=tcp;    sec=reality ;;
  4) tr=xhttp;  sec=tls ;;
  5) tr=tcp;    sec=tls ;;
  *) tr=tcp;    sec=tls ;;
esac
cfg="$PWD/conf/$tag.json"
python3 - "$proto" "$tr" "$sec" "$port" "$tag" "$domain" "$cert" "$key" "$cfg" <<'PY' || exit 1
import json, os, sys
proto, tr, sec, port, tag, domain, cert, key, cfg = sys.argv[1:10]
sys.path.insert(0, "__NODEBUILD_LIB__")
import node_build as NB

opts = {"listen": "0.0.0.0", "port": int(port), "tag": tag}
if proto in ("vless", "vmess"):
    opts["uuid"] = "11111111-1111-1111-1111-111111111111"
else:
    opts["password"] = "selftest-password"
if domain:
    opts["domain"] = domain
    opts["sni"] = domain
if cert and key:
    opts["cert_file"] = cert
    opts["key_file"] = key
if sec == "reality":
    opts["private_key"] = "A" * 43
    opts["public_key"] = "B" * 43
    opts["short_id"] = "ab"
    opts["sni"] = domain or "example.com"
    opts["dest"] = "example.com:443"
# ---- 回落：与真 mknode 的 python 桥同一口径 ----
_fb = (os.environ.get("MK_FALLBACK_PORT") or "").strip()
if _fb:
    opts["fallback_port"] = _fb
_fbs = (os.environ.get("MK_FALLBACKS") or "").strip()
if _fbs:
    opts["fallbacks"] = json.loads(_fbs)
spec = NB.build(proto, tr, sec, opts)
NB.write(cfg, spec)
PY
printf '{"ok":true,"code":"OK","message":"fake mknode (real node_build)","data":{"node":"%s","config":"%s","protocol":"%s","port":%s},"meta":{"schema":1,"project":"xray"}}\n' \
  "$tag" "$cfg" "$proto" "$port"
EOS
# 假根里没有生成器：把**仓库**的 conf/lib 路径钉进小桥（真生成器，假入口）。
sed -i "s|__NODEBUILD_LIB__|$HERE/conf/lib|" "$ROOT/conf/mknode.sh"
chmod +x "$ROOT/conf/mknode.sh"

OUT=""; RC=0
call() { # <args...>
  OUT="$(XRAY_ROOT="$ROOT" bash "$KCTL" "$@" 2>/dev/null)"
  RC=$?
}

FAIL=0
pass() { printf '  ok    %s\n' "$1"; }
fail() { printf '  FAIL  %s\n' "$1"; FAIL=$((FAIL + 1)); }
skip() { printf '  SKIP  %s\n' "$1"; }

create() { # 老形态（显式旗标）
  call server node create --proto vless --port 30443 --preset 1 --tier cdn \
       --domain example.com --tag x-selftest --no-reload "$@"
}

expect_ok() { # <label> <args...>
  local label="$1"; shift
  create "$@"
  if (( RC == 0 )); then
    pass "$label"
  else
    fail "$label（期望通过，实得 rc=$RC: $OUT）"
  fi
}

# 用 python 解析信封，不靠字符串/空格形态（json.dumps 的 ": " 会变）
_json_probe() { # <field> -> 打印 data.<field>
  printf '%s' "$OUT" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("", end="")
    sys.exit(0)
print((d.get("data") or {}).get(sys.argv[1]) or "", end="")' "$1" 2>/dev/null
}

# 深层取值：<python 表达式>，d 是 data
_json_expr() { # <expr>
  printf '%s' "$OUT" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
data = d.get("data") or {}
try:
    print(eval(sys.argv[1]), end="")
except Exception as e:
    print("", end="")' "$1" 2>/dev/null
}

expect_reject() { # <label> <reason> <args...>
  local label="$1" reason="$2"; shift 2
  create "$@"
  if (( RC != 2 )); then
    fail "$label（期望 rc=2，实得 rc=$RC: $OUT）"
    return
  fi
  local got_field got_reason
  got_field="$(_json_probe field)"
  got_reason="$(_json_probe reason)"
  if [[ "$got_field" != "fallback_dest" ]]; then
    fail "$label（data.field=$got_field，期望 fallback_dest）"
    return
  fi
  if [[ "$got_reason" != "$reason" ]]; then
    fail "$label（reason=$got_reason，期望 $reason）"
    return
  fi
  pass "$label"
}

printf '\n[1] 本机目标必须通过（老字段 fallback_dest）\n'
expect_ok '纯端口 18080'            --fallback-dest 18080
expect_ok '127.0.0.1:18080'         --fallback-dest 127.0.0.1:18080
expect_ok '[::1]:18080'             --fallback-dest '[::1]:18080'
# ★ 不用 `| head -1`：它会早退，产出方在 pipefail 下吃 SIGPIPE(141)（check_libs 的硬门禁）
LOCAL4="$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.' | sed -n '1p')"
if [[ -n "$LOCAL4" ]]; then
  expect_ok "本机网卡地址 $LOCAL4:18080" --fallback-dest "$LOCAL4:18080"
else
  skip '本机网卡地址（本机读不到 IPv4 地址）'
fi

printf '\n[2] 远端目标必须被拒（域名 / 公网 IP）\n'
expect_reject '域名 example.com:18080'        remote_dest --fallback-dest example.com:18080
expect_reject '域名 www.example.org:443'      remote_dest --fallback-dest www.example.org:443
expect_reject '公网 IP 198.51.100.10:8080'    remote_dest --fallback-dest 198.51.100.10:8080
expect_reject '公网 IP 8.8.8.8:443'           remote_dest --fallback-dest 8.8.8.8:443
expect_reject 'IPv6 公网 [2001:db8::1]:443'   remote_dest --fallback-dest '[2001:db8::1]:443'

printf '\n[3] 形态错误仍是 bad_dest\n'
expect_reject '端口 0'            bad_dest --fallback-dest 0
expect_reject '端口 70000'        bad_dest --fallback-dest 70000
expect_reject '只有 IP 没端口'    bad_dest --fallback-dest 127.0.0.1
expect_reject '非数字端口'        bad_dest --fallback-dest 127.0.0.1:abc
expect_reject '目录路径'          bad_dest --fallback-dest /var/www/html
expect_reject 'unix socket'       bad_dest --fallback-dest /run/landing.sock

printf '\n[4] --params 通道同样受闸（PCC 走的就是这条）\n'
call server node create --params '{"proto":"vless","port":30443,"preset":1,"tier":"cdn","domain":"example.com","tag":"x-params-ok","fallback_dest":"18080"}' --no-reload --json
(( RC == 0 )) && pass '--params fallback_dest=18080' \
              || fail "--params fallback_dest=18080（rc=$RC: $OUT）"
call server node create --params '{"proto":"vless","port":30443,"preset":1,"tier":"cdn","domain":"example.com","tag":"x-params-bad","fallback_dest":"example.net:8080"}' --no-reload --json
if (( RC == 2 )) && [[ "$(_json_probe field)" == "fallback_dest" \
     && "$(_json_probe reason)" == "remote_dest" ]]; then
  pass '--params 远端目标被拒'
else
  fail "--params 远端目标被拒（rc=$RC: $OUT）"
fi

printf '\n[5] 片段复核：通过的用例里真的写了 fallbacks\n'
if grep -q '"fallbacks"' "$ROOT/conf/x-selftest.json" 2>/dev/null; then
  pass '片段包含 fallbacks'
else
  fail '片段里没有 fallbacks（回执说成功、配置里没有 = 假成功）'
fi

# ================================================================ R2-3 多路回落
#
# 3 条 fallback（契约 §3.2 修订版的正确形状）：
#   ① 带 name+alpn+path 的分流条目  ② **同组组默认**（name+alpn，path 空）
#   ③ 全局默认（name/alpn/path 全空）
# ★ 为什么必须有 ②：内核按 (name, alpn, path) 三级精确匹配，某组只要有带 path 的
#   条目而缺同组 path 空的默认，该组其它请求会 000（failed to find the default
#   "path" config）。顺序本身不决定优先级（RN 实测，见 docs §12.5）。
FB3='[{"name":"example.com","alpn":"http/1.1","path":"/vl","dest":"127.0.0.1:10001","xver":1},{"name":"example.com","alpn":"http/1.1","dest":"127.0.0.1:10002"},{"dest":80}]'

printf '\n[6] 生成器：3 条 fallback → 数组逐字相符 + xray run -test\n'
if [[ -s "$CERT" && -s "$KEY" ]]; then
  GEN="$TMP/gen.json"
  python3 - "$HERE" "$CERT" "$KEY" "$GEN" <<'PY'
import json, os, sys
here, cert, key, out = sys.argv[1:5]
sys.path.insert(0, os.path.join(here, "conf", "lib"))
import node_build as NB

fb = [{"name": "example.com", "alpn": "http/1.1", "path": "/vl",
       "dest": "127.0.0.1:10001", "xver": 1},
      {"name": "example.com", "alpn": "http/1.1", "dest": "127.0.0.1:10002"},
      {"dest": 80}]
spec = NB.build("vless", "tcp", "tls",
                {"listen": "127.0.0.1", "port": 36500,
                 "uuid": "11111111-1111-1111-1111-111111111111",
                 "cert_file": cert, "key_file": key, "sni": "example.com",
                 "fallbacks": fb})
NB.write(out, spec)
PY
  GOT="$(python3 -c 'import json,sys
d=json.load(open(sys.argv[1]))
print(json.dumps(d["inbounds"][0]["settings"]["fallbacks"], ensure_ascii=False, separators=(",", ":")))' "$GEN" 2>/dev/null)"
  # 回落里带 alpn → 入站 TLS 必须自己声明该 alpn（内核匹配的是协商结果）
  _ta="$(python3 -c 'import json,sys
d=json.load(open(sys.argv[1]))
print(json.dumps((d["inbounds"][0]["streamSettings"].get("tlsSettings") or {}).get("alpn")))' "$GEN" 2>/dev/null)"
  # 这组 fixture 的回落 alpn 是 http/1.1 → 按官方要求入站要声明 ["http/1.1"]
  # （带 h2 的形态在 [7] 的生成器用例里断言过 ["h2","http/1.1"]）
  [[ "$_ta" == '["http/1.1"]' ]] && pass "入站 TLS 自动声明 alpn=$_ta（回落的 alpn 才有机会命中）" \
                                 || fail "入站 TLS 的 alpn=$_ta（期望 [\"http/1.1\"]）"
  if [[ "$GOT" == "$FB3" ]]; then
    pass "数组顺序/键值逐字相符：$GOT"
  else
    fail "数组不符：期望 $FB3 / 实际 $GOT"
  fi
  if command -v xray >/dev/null 2>&1; then
    if xray run -test -c "$GEN" >/dev/null 2>&1; then
      pass 'xray run -test（3 条 fallback）'
    else
      fail "xray run -test 不通过：$(xray run -test -c "$GEN" 2>&1 | tail -2 | tr '\n' ' ')"
    fi
  else
    skip 'xray run -test（本机没有 xray 二进制）'
  fi
else
  skip '3 条 fallback 的内核校验（本机没有 openssl，造不出证书）'
fi

printf '\n[7] 生成器：非法/互斥用例必须被拦下\n'
python3 - "$HERE" "$CERT" "$KEY" <<'PY'
import contextlib, io, json, os, sys
here, cert, key = sys.argv[1:4]
sys.path.insert(0, os.path.join(here, "conf", "lib"))
import node_build as NB

base = {"listen": "127.0.0.1", "port": 36500,
        "uuid": "11111111-1111-1111-1111-111111111111", "sni": "example.com"}
if cert and key:
    base.update({"cert_file": cert, "key_file": key})
good = [{"dest": 80}]

bad = 0
def case(label, want_field, fn):
    global bad
    try:
        fn()
    except Exception as e:
        got = getattr(e, "field", None)
        if got == want_field:
            print("  ok    %s（NodeError.field=%s）" % (label, got))
        else:
            print("  FAIL  %s（field=%r，期望 %r）: %s"
                  % (label, got, want_field, str(e).splitlines()[0][:90]))
            bad += 1
        return
    print("  FAIL  %s（没有被拦下）" % label)
    bad += 1

# ① REALITY 有自己的 realitySettings.target，两套不许混用
case("REALITY + fallbacks", "fallbacks", lambda: NB.build(
    "vless", "tcp", "reality",
    dict(base, fallbacks=good, private_key="A" * 43, public_key="B" * 43,
         short_id="ab", dest="example.com:443")))
# ② alpn 只收 h2 / http/1.1（内核**不**校验这个值, 只能适配层拦）
case("alpn=quic", "fallbacks[1].alpn", lambda: NB.build(
    "vless", "tcp", "tls",
    dict(base, fallbacks=[{"dest": 80}, {"alpn": "quic", "dest": 8080}])))
# ③ 缺 dest
case("缺 dest", "fallbacks[1].dest", lambda: NB.build(
    "vless", "tcp", "tls",
    dict(base, fallbacks=[{"dest": 80}, {"path": "/x"}])))
# ④ 协议不支持（内核只对 vless/trojan 实现了 fallbacks）
case("hysteria2 + fallbacks", "fallbacks", lambda: NB.build(
    "hysteria2", "hysteria", "tls",
    dict(base, password="pw", fallbacks=good)))

# ⑤ decryption≠none 与 fallbacks 内核级互斥：不抛错（不能把整条 create 拒掉），
#    但**绝不能**写进片段，而且 stderr 上必须有警告。
err = io.StringIO()
with contextlib.redirect_stderr(err):
    spec = NB.build("vless", "tcp", "tls",
                    dict(base, fallbacks=good,
                         encryption="mlkem768x25519plus.native.0rtt.AAAA"))
st = spec["inbounds"][0]["settings"]
if "fallbacks" not in st:
    print("  ok    decryption≠none：片段里没有 fallbacks")
else:
    print("  FAIL  decryption≠none：片段里居然有 fallbacks %s"
          % json.dumps(st.get("fallbacks"), ensure_ascii=False))
    bad += 1
if "互斥" in err.getvalue() and "fallbacks" in err.getvalue():
    print("  ok    decryption≠none：stderr 有互斥警告（回执由 kctl 侧再报一次）")
else:
    print("  FAIL  decryption≠none：stderr 没有互斥警告: %r" % err.getvalue()[:120])
    bad += 1
sys.exit(1 if bad else 0)
PY
if (( $? == 0 )); then
  pass '生成器 4 类非法/互斥用例全部按预期'
else
  fail '生成器有非法用例没被拦下（见上面 FAIL 行）'
fi

printf '\n[8] kctl --params：3 条 fallback（数组 + JSON 字符串两种形态）\n'
P_OK="$FB3"
if [[ -s "$CERT" && -s "$KEY" ]]; then
  CRED=",\"cert\":\"$CERT\",\"key\":\"$KEY\""
else
  CRED=""
fi
call server node create --params "{\"proto\":\"vless\",\"port\":36500,\"preset\":1,\"tier\":\"cdn\",\"domain\":\"example.com\",\"tag\":\"x-fb3\",\"fallbacks\":$P_OK$CRED}" --no-reload --json
if (( RC == 0 )); then
  _n="$(_json_expr 'data["fallbacks"]["applied"]')"
  _src="$(_json_probe fallbacks_source)"
  _ent="$(_json_expr 'json.dumps(data["fallbacks"]["entries"], ensure_ascii=False, separators=(",", ":"))')"
  _cfg="$(_json_probe config)"
  [[ "$_n" == "3" ]] && pass "data.fallbacks.applied=3" \
                     || fail "data.fallbacks.applied=$_n（期望 3）"
  [[ "$_src" == "fallbacks" ]] && pass "data.fallbacks_source=fallbacks" \
                               || fail "data.fallbacks_source=$_src（期望 fallbacks）"
  [[ "$_ent" == "$FB3" ]] && pass "回执 entries 与请求逐字相符" \
                          || fail "回执 entries 不符：$_ent"
  if [[ -n "$_cfg" && -f "$_cfg" ]] && command -v xray >/dev/null 2>&1 \
     && xray run -test -c "$_cfg" >/dev/null 2>&1; then
    pass 'kctl 建出来的片段 xray run -test 通过'
  else
    fail "kctl 建出来的片段过不了 xray run -test：$_cfg"
  fi
else
  fail "kctl --params 3 条 fallback（rc=$RC: $OUT）"
fi

# PCC 的 json 字段可能把内容当**字符串**提交（契约 §4.1：str 必须是合法 JSON）
call server node create --params "{\"proto\":\"vless\",\"port\":36501,\"preset\":1,\"tier\":\"cdn\",\"domain\":\"example.com\",\"tag\":\"x-fb3s\",\"fallbacks\":$(python3 -c 'import json,sys;print(json.dumps(sys.argv[1]))' "$P_OK")$CRED}" --no-reload --json
if (( RC == 0 )) && [[ "$(_json_expr 'data["fallbacks"]["applied"]')" == "3" ]]; then
  pass 'fallbacks 以 JSON 字符串提交也能落成 3 条'
else
  fail "fallbacks 字符串形态（rc=$RC: $OUT）"
fi

printf '\n[9] kctl --params：4 个非法用例的 code / data.field\n'
check_reject() { # <label> <want_field> <want_reason> <params-json>
  local label="$1" wf="$2" wr="$3" pj="$4"
  call server node create --params "$pj" --no-reload --json
  if (( RC != 2 )); then
    fail "$label（期望 rc=2，实得 rc=$RC: $OUT）"
    return
  fi
  local code field reason
  code="$(printf '%s' "$OUT" | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("code") or "", end="")
except Exception: pass' 2>/dev/null)"
  field="$(_json_probe field)"
  reason="$(_json_probe reason)"
  # 元素级错误只带 data.field（契约 §3.2 只要求"参数错 + 指名"）；
  # 预置级错误（security/protocol）另带 data.reason。
  if [[ -z "$wr" && -n "$reason" ]]; then
    fail "$label（data.reason=$reason，本用例不该有 reason）"
    return
  fi
  if [[ "$code" == "INVALID_ARGUMENT" && "$field" == "$wf" && ( -z "$wr" || "$reason" == "$wr" ) ]]; then
    pass "$label（code=$code field=$field${reason:+ reason=$reason}）"
  else
    fail "$label（code=$code field=$field reason=$reason，期望 INVALID_ARGUMENT/$wf/$wr）"
  fi
}
check_reject 'REALITY 预置 + fallbacks'  fallbacks 'security_not_tls' \
  '{"proto":"vless","port":36502,"preset":3,"tier":"cdn","domain":"example.com","tag":"x-fb-reality","fallbacks":[{"dest":80}]}'
check_reject 'alpn=quic'                'fallbacks[1].alpn' '' \
  '{"proto":"vless","port":36503,"preset":1,"tier":"cdn","domain":"example.com","tag":"x-fb-alpn","fallbacks":[{"dest":80},{"alpn":"quic","dest":8080}]}'
check_reject '缺 dest'                  'fallbacks[1].dest' '' \
  '{"proto":"vless","port":36504,"preset":1,"tier":"cdn","domain":"example.com","tag":"x-fb-nodest","fallbacks":[{"dest":80},{"path":"/x"}]}'
check_reject 'unknown key'              'fallbacks[0].foo' '' \
  '{"proto":"vless","port":36505,"preset":1,"tier":"cdn","domain":"example.com","tag":"x-fb-unk","fallbacks":[{"dest":80,"foo":1}]}'
check_reject 'path 不以 / 开头'          'fallbacks[0].path' '' \
  '{"proto":"vless","port":36506,"preset":1,"tier":"cdn","domain":"example.com","tag":"x-fb-path","fallbacks":[{"dest":80,"path":"vl"}]}'
check_reject '数组里有远端目标'           'fallbacks[1].dest' '' \
  '{"proto":"vless","port":36507,"preset":1,"tier":"cdn","domain":"example.com","tag":"x-fb-rmt","fallbacks":[{"dest":80},{"dest":"198.51.100.10:443"}]}'
check_reject '协议不支持（hysteria2）'    fallbacks 'protocol_not_supported' \
  '{"proto":"hysteria2","port":36508,"preset":1,"tier":"cdn","domain":"example.com","tag":"x-fb-hy2","fallbacks":[{"dest":80}]}'

# decryption≠none：契约 §3.2 要的是"警告 + 不写 fallbacks"，**不是** exit 2
printf '\n[9b] decryption≠none（互斥降级）→ 回执 data.warnings，片段里没有 fallbacks\n'
call server node create --params '{"proto":"vless","port":36509,"preset":4,"tier":"cdn","domain":"example.com","tag":"x-fb-mlkem","fallbacks":[{"dest":80},{"name":"example.com","dest":9090}]}' --no-reload --json
if (( RC != 0 )); then
  fail "decryption 互斥用例（期望 rc=0 + 回执告警，实得 rc=$RC: $OUT）"
else
  _app="$(_json_expr 'data["fallbacks"]["applied"]')"
  _req="$(_json_expr 'data["fallbacks"]["requested"]')"
  _drop="$(_json_expr 'data["fallbacks"]["dropped"] or ""')"
  _wfield="$(_json_expr '(data.get("warnings") or [{}])[0].get("field") or ""')"
  _wreason="$(_json_expr '(data.get("warnings") or [{}])[0].get("reason") or ""')"
  _wn="$(printf '%s' "$OUT" | python3 -c 'import json,sys
try: print(len((json.load(sys.stdin).get("data") or {}).get("warnings") or []), end="")
except Exception: print(0, end="")' 2>/dev/null)"
  [[ "$_app" == "0" && "$_req" == "2" ]] && pass "applied=0 / requested=2（没写进配置）" \
                                        || fail "applied=$_app requested=$_req（期望 0/2）"
  [[ "$_drop" == "decryption_conflict" ]] && pass "dropped=decryption_conflict" \
                                          || fail "dropped=$_drop（期望 decryption_conflict）"
  [[ -n "$_wn" && "$_wn" != "0" && "$_wfield" == "fallbacks" && "$_wreason" == "decryption_conflict" ]] \
    && pass "data.warnings[$_wn] field=fallbacks reason=decryption_conflict" \
    || fail "data.warnings 不对：n=$_wn field=$_wfield reason=$_wreason"
  _cfg="$(_json_probe config)"
  if [[ -n "$_cfg" && -f "$_cfg" ]] && ! grep -q '"fallbacks"' "$_cfg"; then
    pass '片段里确实没有 fallbacks'
  else
    fail "片段里居然有 fallbacks：$_cfg"
  fi
fi

printf '\n[9c] (name,alpn) 组缺 path 默认 → 回执 data.warnings reason=no_group_default（仍 success）\n'
# 契约 §3.2 修订版（2026-12-12）：内核按 (name, alpn, path) 三级精确匹配，不是按数组
# 顺序；某组有带 path 的条目却无同组 path 空的默认 → 该组其它请求 000
# （failed to find the default "path" config）。**告警而不是拒绝**：配置本身合法、
# 全局默认可用，但要能被机器读到，且文案要给出可照做的补法（含建议的 dest）。
call server node create --params '{"proto":"vless","port":36513,"preset":1,"tier":"cdn","domain":"example.com","tag":"x-fb-group","fallbacks":[{"name":"example.com","alpn":"http/1.1","path":"/vl","dest":"127.0.0.1:10001"},{"dest":80}]}' --no-reload --json
_w0="$(printf '%s' "$OUT" | python3 -c '
import json,sys
try:
    w=((json.load(sys.stdin).get("data") or {}).get("warnings") or [])
except Exception:
    w=[]
if not w:
    print("none"); sys.exit(0)
print("%s|%s|%s|%s" % (w[0].get("field"), w[0].get("reason"), w[0].get("name"),
                       ((w[0].get("suggested") or {}).get("dest"))))' 2>/dev/null)"
if (( RC == 0 )) && [[ "$_w0" == "fallbacks|no_group_default|example.com|127.0.0.1:10001" ]]; then
  pass "缺组默认：仍 success，data.warnings[0]=field|reason|name|suggested.dest=$_w0"
else
  fail "缺组默认的告警不对（rc=$RC, warnings[0]=$_w0）"
fi
# 告警文案要能照做（必须出现"补一条不带 path"的建议与建议 dest）
if printf '%s' "$OUT" | python3 -c 'import json,sys
d=json.load(sys.stdin)
m=((d.get("data") or {}).get("warnings") or [{}])[0].get("message") or ""
sys.exit(0 if ("不带 path" in m and "127.0.0.1:10001" in m) else 1)'; then
  pass '告警 message 含可照做的补法（同组补一条不带 path + 建议 dest）'
else
  fail "告警文案不可照做：$(printf '%s' "$OUT" | cut -c1-200)"
fi
# 正例：补上同组组默认后 → 不再告警，且那条组默认**真的在数组里**
call server node create --params '{"proto":"vless","port":36514,"preset":1,"tier":"cdn","domain":"example.com","tag":"x-fb-group2","fallbacks":[{"name":"example.com","alpn":"http/1.1","path":"/vl","dest":"127.0.0.1:10001"},{"name":"example.com","alpn":"http/1.1","dest":"127.0.0.1:10002"},{"dest":80}]}' --no-reload --json
_wn2="$(_json_expr 'len(data.get("warnings") or [])')"
_ent2="$(_json_expr 'json.dumps(data["fallbacks"]["entries"], ensure_ascii=False, separators=(",", ":"))')"
if (( RC == 0 )) && [[ "$_wn2" == "0" ]] \
   && [[ "$_ent2" == '[{"name":"example.com","alpn":"http/1.1","path":"/vl","dest":"127.0.0.1:10001"},{"name":"example.com","alpn":"http/1.1","dest":"127.0.0.1:10002"},{"dest":80}]' ]]; then
  pass '补上同组组默认：无告警，且组默认条目逐字在数组里'
else
  fail "补上同组默认后仍不对（rc=$RC warnings=$_wn2 entries=$_ent2）"
fi
# 正例（生成器层）：同一份数组 → 片段可过 xray run -test，且组默认条目在配置里
if [[ -s "$CERT" && -s "$KEY" ]] && command -v xray >/dev/null 2>&1; then
  GEN2="$TMP/gen-group.json"
  python3 - "$HERE" "$CERT" "$KEY" "$GEN2" <<'PY'
import os, sys
here, cert, key, out = sys.argv[1:5]
sys.path.insert(0, os.path.join(here, "conf", "lib"))
import node_build as NB
fb = [{"name": "example.com", "alpn": "http/1.1", "path": "/vl",
       "dest": "127.0.0.1:10001"},
      {"name": "example.com", "alpn": "http/1.1", "dest": "127.0.0.1:10002"},
      {"dest": 80}]
NB.write(out, NB.build("vless", "tcp", "tls",
                       {"listen": "127.0.0.1", "port": 36515,
                        "uuid": "11111111-1111-1111-1111-111111111111",
                        "cert_file": cert, "key_file": key, "sni": "example.com",
                        "fallbacks": fb}))
PY
  if xray run -test -c "$GEN2" >/dev/null 2>&1; then
    pass '含同组组默认的数组：xray run -test 通过'
  else
    fail "含同组组默认的数组过不了 -test：$(xray run -test -c "$GEN2" 2>&1 | tail -2 | tr '\n' ' ')"
  fi
fi

printf '\n[10] 兼容性：fallbacks + fallback_dest（末尾追加）/ 只给 fallback_dest\n'

call server node create --params '{"proto":"vless","port":36510,"preset":1,"tier":"cdn","domain":"example.com","tag":"x-fb-mix","fallbacks":[{"dest":80},{"path":"/ws","dest":"127.0.0.1:10002"}],"fallback_dest":"18080"}' --no-reload --json
if (( RC == 0 )); then
  _ent="$(_json_expr 'json.dumps(data["fallbacks"]["entries"], ensure_ascii=False, separators=(",", ":"))')"
  _src="$(_json_probe fallbacks_source)"
  _wn="$(_json_expr 'data["fallbacks"]["applied"]')"
  [[ "$_wn" == "3" ]] && pass '老字段被追加到末尾（3 条）' || fail "applied=$_wn（期望 3）"
  [[ "$_ent" == '[{"dest":80},{"path":"/ws","dest":"127.0.0.1:10002"},{"dest":18080,"xver":0}]' ]] \
    && pass '末尾那条的形状与生成器一致 {dest,xver}' || fail "entries 不符：$_ent"
  [[ "$_src" == "fallbacks+fallback_dest" ]] && pass "data.fallbacks_source=fallbacks+fallback_dest" \
                                            || fail "fallbacks_source=$_src"
else
  fail "fallbacks + fallback_dest（rc=$RC: $OUT）"
fi
call server node create --params '{"proto":"vless","port":36511,"preset":1,"tier":"cdn","domain":"example.com","tag":"x-fb-old","fallback_dest":"18080"}' --no-reload --json
if (( RC == 0 )) && [[ "$(_json_probe fallbacks_source)" == "fallback_dest" ]] \
   && [[ "$(_json_expr 'json.dumps(data["fallbacks"]["entries"], ensure_ascii=False, separators=(",", ":"))')" == '[{"dest":18080,"xver":0}]' ]]; then
  pass '只给 fallback_dest：source=fallback_dest，片段里 [{dest:18080,xver:0}]'
else
  fail "只给 fallback_dest（rc=$RC: $OUT）"
fi
# 老字段照样受本机硬闸（数组 + 远端老字段 = 仍要拒）
check_reject '老字段远端目标仍被拒'  fallback_dest 'remote_dest' \
  '{"proto":"vless","port":36512,"preset":1,"tier":"cdn","domain":"example.com","tag":"x-fb-mixrmt","fallbacks":[{"dest":80}],"fallback_dest":"example.net:8080"}'

printf '\n'
if (( FAIL == 0 )); then
  printf '全部通过（%s）\n' "$(basename "$0")"
  exit 0
fi
printf '失败 %d 项\n' "$FAIL"
exit 1
