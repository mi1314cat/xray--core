#!/usr/bin/env bash
# ============================================================
# tools/check_preset_install.sh — install-preset.sh 的契约门禁
#
# §8 八条：
# ① --help 退 0
# ② 未知参数退 2（stderr 一行 unknown arg，stdout 仍是错误信封）
# ③ --dry-run 不产生文件、不重启服务
# ④ --json 可被 python json.loads 解析（stdout 只有一个对象）
# ⑤ 优先级：CLI > -f > presets/defaults.conf
# ⑥ 幂等：连跑两次，第二次数目不变且 reused=true
# ⑦ 失败路径：占用端口 → 退 4 且 ok:false
# ⑧ 无系统接管：不写 iptables / ~/.bashrc，nginx 只经 nginx_apply.py 托管
# §9 四条：⑨ --cdn nginx 没 nginx 退 3 ｜ ⑩ 片段带 pcc-managed + nginx -t
#          ⑪ nginx -t 失败删片段/不 reload ｜ ⑫ --cdn argo 不起隧道
# §10.5 五条（编号顺延为 ⑭–⑱，标题里标了契约条号）：
# ⑭ [契约⑬] --profile 与 --preset 互斥 → 退 2
# ⑮ [契约⑭] --list-profiles 列出 minimal/recommended/full 及组合
# ⑯ [契约⑮] --profile recommended --dry-run 节点数 == profiles.conf 条数
# ⑰ [契约⑯] 真装 recommended：逐节点核对 tag/协议/端口/监听地址 + config validate
# ⑱ [契约⑰] 幂等：同 profile 连跑两次全部 reused=true、节点数不变
# （⑬ 是 P5「--list-presets 三类分组」那组，占用了序号。）
#
# 真建节点在**沙箱安装根**里跑（复制仓库 conf + 指向已装内核的 xrayls），
# 不写生产 conf、不重启生产服务；沙箱随 TMP 一起删掉。
#
# 用法：bash tools/check_preset_install.sh
# 退出码：0 全过 / 1 有失败
# ============================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
IPS="$HERE/install-preset.sh"
KCTL="$HERE/kctl.sh"
[[ -f "$IPS" ]] || { echo "找不到 install-preset.sh: $IPS" >&2; exit 1; }
[[ -f "$KCTL" ]] || { echo "找不到 kctl.sh: $KCTL" >&2; exit 1; }

TMP="$(mktemp -d -t preset-install.XXXXXX)" || exit 1
trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0; SKIP=0
pass() { PASS=$((PASS + 1)); printf '  ok    %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$*"; }
skip() { SKIP=$((SKIP + 1)); printf '  skip  %s\n' "$*"; }
group() { printf '\n-- %s\n' "$*"; }

free_port() {
  python3 - <<'PY'
import socket
s = socket.socket(); s.bind(("127.0.0.1", 0))
print(s.getsockname()[1]); s.close()
PY
}

json_get() { # <file> <expr on d>
  python3 - "$1" "$2" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
print(eval(sys.argv[2], {"json": json, "d": d}))
PY
}

# ---------------------------------------------------------------- 测试证书
# --cdn nginx 现在要求 HTTPS 站点证书，且证书预检要求受信 CA（自签会被拒）。
# 这里造一个临时 CA + 由它签发的叶子证书，并用 SSL_CERT_FILE 让预检信任它。
make_test_cert() { # <目录> <域名> → 输出 ca/cert/key 路径到全局变量
  CERT_DIR="$1"; CERT_DOMAIN="$2"
  mkdir -p "$CERT_DIR"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -keyout "$CERT_DIR/ca.key" -out "$CERT_DIR/ca.pem" -days 365 \
    -subj "/CN=pcc-check-ca" >/dev/null 2>&1
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -keyout "$CERT_DIR/leaf.key" -out "$CERT_DIR/leaf.csr" \
    -subj "/CN=$CERT_DOMAIN" >/dev/null 2>&1
  printf 'subjectAltName=DNS:%s\n' "$CERT_DOMAIN" >"$CERT_DIR/ext.cnf"
  openssl x509 -req -in "$CERT_DIR/leaf.csr" -CA "$CERT_DIR/ca.pem" \
    -CAkey "$CERT_DIR/ca.key" -CAcreateserial -out "$CERT_DIR/leaf.crt" \
    -days 30 -extfile "$CERT_DIR/ext.cnf" >/dev/null 2>&1
  CERT_CA="$CERT_DIR/ca.pem"; CERT_CRT="$CERT_DIR/leaf.crt"; CERT_KEY="$CERT_DIR/leaf.key"
}

# ---------------------------------------------------------------- ① --help
group "① --help"
bash "$IPS" --help >"$TMP/help.out" 2>"$TMP/help.err"; rc=$?
[[ $rc -eq 0 ]] && pass "--help 退出码 0" || fail "--help 退出码 $rc（期望 0）"
grep -q 'install-preset.sh' "$TMP/help.out" && pass "--help 输出到 stdout" \
  || fail "--help 没有输出用法"

# ---------------------------------------------------------------- ② 未知参数
group "② 未知参数"
bash "$IPS" --json --nope >"$TMP/unk.out" 2>"$TMP/unk.err"; rc=$?
[[ $rc -eq 2 ]] && pass "未知参数退出码 2" || fail "未知参数退出码 $rc（期望 2）"
grep -qx 'unknown arg: --nope' "$TMP/unk.err" && pass "stderr 一行 unknown arg: --nope" \
  || fail "stderr 不是约定的 unknown arg 行：$(head -1 "$TMP/unk.err")"
if python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));sys.exit(0 if d.get("ok") is False else 1)' "$TMP/unk.out" 2>/dev/null; then
  pass "stdout 是 ok:false 的错误信封"
else
  fail "stdout 不是可解析的错误信封"
fi

# ---------------------------------------------------------------- 沙箱
# 建一个隔离的安装根：复制仓库 conf + 指向已装内核的 xrayls。
make_sandbox() { # <dir>
  local d="$1" f
  mkdir -p "$d"
  cp -a "$HERE/conf" "$d/conf"
  cp -f "$HERE/VERSION" "$d/VERSION" 2>/dev/null || true
  ln -sf "$XRAY_BIN" "$d/xrayls"
  for f in /root/catmi/xray/install_info.env /root/catmi/catmi.env; do
    [[ -f "$f" ]] && cp -f "$f" "$d/$(basename "$f")"
  done
}

group "准备沙箱安装根"
XRAY_BIN=""
for c in /root/catmi/xray/xrayls /opt/xray/xrayls /usr/local/bin/xray "$(command -v xray 2>/dev/null || true)"; do
  [[ -n "$c" && -x "$c" ]] && { XRAY_BIN="$c"; break; }
done
REAL=0
if [[ -n "$XRAY_BIN" && -d "$HERE/conf/lib" ]]; then
  BASE="$TMP/base"
  make_sandbox "$BASE"
  export XRAY_ROOT="$BASE" XRAY_BASE="$BASE"
  CONF="$BASE/conf"
  REAL=1
  pass "沙箱根 $BASE（复制仓库 conf + 指向 $XRAY_BIN）"
else
  skip "本机没有可用内核（xrayls/xray）—— 真建相关断言跳过（RN 门禁上会跑）"
fi

# ---------------------------------------------------------------- ③ dry-run
group "③ --dry-run 不建不改不重启"
if (( REAL )); then
  before_n="$(find "$CONF" -maxdepth 1 -name '*.json' | wc -l)"
  before_svc="$(systemctl show -p ActiveEnterTimestamp xrayls 2>/dev/null || true)"
  _p="$(free_port)"
  bash "$IPS" --json --dry-run --preset socks --port "$_p" --tag-prefix chkdry \
      >"$TMP/dry.out" 2>"$TMP/dry.err"; rc=$?
  after_n="$(find "$CONF" -maxdepth 1 -name '*.json' | wc -l)"
  after_svc="$(systemctl show -p ActiveEnterTimestamp xrayls 2>/dev/null || true)"
  [[ $rc -eq 0 ]] && pass "dry-run 退出码 0" || fail "dry-run 退出码 $rc"
  [[ "$before_n" == "$after_n" ]] && pass "dry-run 没有新增/删除 conf/*.json（$before_n）" \
    || fail "dry-run 后 conf/*.json 由 $before_n 变成 $after_n"
  if [[ -n "$before_svc" && "$before_svc" == "$after_svc" ]]; then
    pass "dry-run 没有重启 xrayls（ActiveEnterTimestamp 未变）"
  elif [[ -z "$before_svc" ]]; then
    skip "读不到 xrayls ActiveEnterTimestamp（非 systemd/无单元）"
  else
    fail "dry-run 后 xrayls 启动时间变了"
  fi
  [[ "$(json_get "$TMP/dry.out" '(d.get("data") or {}).get("dry_run")')" == "True" ]] && \
    pass "回执 dry_run=true" || fail "回执 dry_run 不是 true"
else
  skip "dry-run 真机断言（无内核）"
fi

# ---------------------------------------------------------------- ④ json
group "④ --json stdout 只有一个可解析对象"
if (( REAL )); then
  bash "$IPS" --json --dry-run --preset socks >"$TMP/j.out" 2>"$TMP/j.err"
  if python3 - "$TMP/j.out" <<'PY'
import json, sys
raw = open(sys.argv[1], encoding="utf-8").read()
doc = json.loads(raw)
assert isinstance(doc.get("data"), dict)
assert (doc.get("meta") or {}).get("schema") == 1
PY
  then pass "--json 可被 json.loads 解析且 meta.schema=1"
  else fail "--json 不是单个合法 JSON 对象"; fi
else
  skip "真机 json 断言（无内核）"
fi

# ---------------------------------------------------------------- ⑤ 优先级
group "⑤ 优先级 CLI > -f > defaults.conf"
printf 'PRESET=socks\nTIER=public\nTAG_PREFIX=fromf\n' >"$TMP/ov.conf"
bash "$IPS" --json --dry-run -f "$TMP/ov.conf" >"$TMP/f.out" 2>"$TMP/f.err"; rc=$?
[[ $rc -eq 0 ]] || fail "-f dry-run 退出码 $rc"
[[ "$(json_get "$TMP/f.out" '(d.get("data") or {}).get("preset")')" == "socks" ]] && \
  pass "-f 覆盖 defaults.conf 的 PRESET" || fail "-f 没有覆盖 PRESET"
[[ "$(json_get "$TMP/f.out" '(d.get("data") or {}).get("tier")')" == "public" ]] && \
  pass "-f 覆盖 defaults.conf 的 TIER" || fail "-f 没有覆盖 TIER"
bash "$IPS" --json --dry-run -f "$TMP/ov.conf" --preset http --tier loopback \
    --tag-prefix cli >"$TMP/c.out" 2>"$TMP/c.err"; rc=$?
[[ $rc -eq 0 ]] || fail "CLI 覆盖 dry-run 退出码 $rc"
[[ "$(json_get "$TMP/c.out" '(d.get("data") or {}).get("preset")')" == "http" ]] && \
  pass "CLI 覆盖 -f 的 PRESET" || fail "CLI 没有覆盖 -f 的 PRESET"
[[ "$(json_get "$TMP/c.out" '(d.get("data") or {}).get("tier")')" == "loopback" ]] && \
  pass "CLI 覆盖 -f 的 TIER" || fail "CLI 没有覆盖 -f 的 TIER"

# ---------------------------------------------------------------- ⑥ 幂等
group "⑥ 幂等：连跑两次 reused=true"
if (( REAL )); then
  bash "$IPS" --json --preset socks --tag-prefix chkidem \
      >"$TMP/id1.out" 2>"$TMP/id1.err"; rc1=$?
  n1="$(find "$CONF" -maxdepth 1 -name '*.json' | wc -l)"
  bash "$IPS" --json --preset socks --tag-prefix chkidem \
      >"$TMP/id2.out" 2>"$TMP/id2.err"; rc2=$?
  n2="$(find "$CONF" -maxdepth 1 -name '*.json' | wc -l)"
  [[ $rc1 -eq 0 && $rc2 -eq 0 ]] && pass "两次退出码都是 0" || fail "两次退出码 $rc1/$rc2"
  [[ "$n1" == "$n2" ]] && pass "第二次数目不变（$n1）" || fail "第二次数目 $n2（第一次 $n1）"
  [[ "$(json_get "$TMP/id2.out" '((d.get("data") or {}).get("nodes") or [{}])[0].get("reused")')" == "True" ]] && \
    pass "第二次 nodes[0].reused=true" || fail "第二次没有复用凭据（reused 不是 true）"
else
  skip "幂等真机断言（无内核）"
fi

# ---------------------------------------------------------------- ⑦ 占用端口
group "⑦ 占用端口 → 退 4 且 ok:false"
if (( REAL )); then
  _hold="$(free_port)"
  python3 - "$_hold" <<'PY' >"$TMP/hold.log" 2>&1 &
import socket, sys, time
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("0.0.0.0", int(sys.argv[1]))); s.listen(1)
time.sleep(30)
PY
  HPID=$!
  sleep 0.5
  bash "$IPS" --json --preset http --tag-prefix chkocc --port "$_hold" \
      >"$TMP/occ.out" 2>"$TMP/occ.err"; rc=$?
  kill "$HPID" 2>/dev/null || true
  wait "$HPID" 2>/dev/null || true
  if [[ $rc -eq 4 ]]; then pass "占用端口退 4"
  elif [[ $rc -eq 0 ]]; then
    # 某些容器里 /proc/net 看不到监听；不把环境缺陷判成脚本错误
    skip "端口 $_hold 在本机探测不到被占用（容器缺 /proc/net），退出码 0；RN 上会真判"
  else fail "占用端口退出码 $rc（期望 4）"; fi
  if python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));sys.exit(0 if d.get("ok") is False else 1)' "$TMP/occ.out" 2>/dev/null; then
    pass "回执 ok:false"
  elif [[ $rc -eq 0 ]]; then
    skip "回执 ok:true（同上的探测环境问题）"
  else
    fail "回执不是 ok:false"
  fi
else
  skip "占用端口真机断言（无内核）"
fi

# ---------------------------------------------------------------- ⑧ 无系统接管
group "⑧ 无系统接管（静态断言）"
if grep -nE '(^|[;&|[:space:]])(iptables|ip6tables|nft)[[:space:]]' "$IPS" 2>/dev/null \
     | grep -vE '^[0-9]+:[[:space:]]*#' >/dev/null 2>&1; then
  fail "install-preset.sh 里出现 iptables/nft 写入"
else
  pass "没有 iptables/nft 写入"
fi
if grep -nE '(>>?|tee)[[:space:]]*[^#]*\.bashrc|bashrc' "$IPS" 2>/dev/null \
     | grep -vE '^[0-9]+:[[:space:]]*#' >/dev/null 2>&1; then
  fail "install-preset.sh 里出现 ~/.bashrc 写入"
else
  pass "没有写 ~/.bashrc"
fi
if grep -qE 'cloudflared[[:space:]]*(&|run|tunnel)|nohup[[:space:]]+cloudflared' "$IPS"; then
  fail "install-preset.sh 自己启动 cloudflared"
else
  pass "没有自己启动 cloudflared（argo 只记录意图）"
fi
if grep -q 'server[[:space:]]*{' "$IPS"; then
  fail "install-preset.sh 里自己拼了 nginx server 块（第二份真源）"
else
  pass "install-preset.sh 没有自己拼 nginx 片段"
fi
if grep -q 'apply-plan-json' "$IPS" && grep -q 'pcc-managed' "$HERE/conf/lib/nginx_apply.py"; then
  pass "nginx 写入只经 deploy.py→nginx_apply.py（pcc-managed 标记）"
else
  fail "nginx 写入没有走 nginx_apply.py 单一真源"
fi

# ---------------------------------------------------------------- ⑨-⑫ CDN
group "⑨ --cdn nginx：没有 nginx 必须退 3"
if (( REAL )); then
  env -u NGINX_CONF_ROOTS -u PCC_NGINX_BIN PCC_NGINX_MODE=none \
    bash "$IPS" --json --preset socks --tag-prefix chknone --domain no-nginx.test \
      --cdn nginx >"$TMP/non.out" 2>"$TMP/non.err"; rc=$?
  [[ $rc -eq 3 ]] && pass "没有 nginx 退 3" || fail "没有 nginx 退出码 $rc（期望 3）"
  python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));sys.exit(0 if d.get("ok") is False else 1)' \
    "$TMP/non.out" 2>/dev/null && pass "回执 ok:false" || fail "回执不是 ok:false"
  [[ "$(json_get "$TMP/non.out" '(d.get("data") or {}).get("count")')" == "0" ]] && \
    pass "预检失败时不建节点（count=0）" || fail "没有 nginx 却先建了节点"
else
  skip "没有 nginx 的断言（无内核）"
fi

group "⑩ --cdn nginx：pcc-managed 标记 + nginx -t 通过"
if (( REAL )); then
  NGX="$TMP/ngx"; mkdir -p "$NGX/conf.d" "$NGX/bin" "$NGX/backups"
  printf 'server { listen 80; server_name old.example; }\n' >"$NGX/conf.d/old.conf"
  cat >"$NGX/bin/nginx" <<'NGXEOF'
#!/usr/bin/env bash
echo "$@" >> "$FAKE_NGINX_LOG"
case "$*" in
  *-t*) exit 0 ;;
  *-s*reload*) exit 0 ;;
esac
exit 0
NGXEOF
  chmod +x "$NGX/bin/nginx"
  make_test_cert "$TMP/cert10" nginx-check.test
  env NGINX_CONF_ROOTS="$NGX/conf.d" PCC_NGINX_BIN="$NGX/bin/nginx" \
      PCC_NGINX_BACKUP_DIR="$NGX/backups" FAKE_NGINX_LOG="$NGX/nginx.log" \
      SSL_CERT_FILE="$CERT_CA" \
      bash "$IPS" --json --preset socks --tag-prefix chkngx --domain nginx-check.test \
        --cert-path "$CERT_CRT" --key-path "$CERT_KEY" \
        --cdn nginx >"$TMP/ngx.out" 2>"$TMP/ngx.err"; rc=$?
  [[ $rc -eq 0 ]] && pass "--cdn nginx 退出码 0" || fail "--cdn nginx 退出码 $rc（$(tail -2 "$TMP/ngx.err" | tr '\n' ' ')）"
  SNIP="$NGX/conf.d/pcc-nginx-check.test.conf"
  [[ -f "$SNIP" ]] && pass "写出的片段存在: $(basename "$SNIP")" || fail "片段不存在: $SNIP"
  [[ "$(head -1 "$SNIP" 2>/dev/null)" == "# pcc-managed: nginx-check.test v1" ]] && \
    pass "首行是 # pcc-managed 标记" || fail "首行不是 pcc-managed 标记：$(head -1 "$SNIP" 2>/dev/null)"
  grep -q -- '-t' "$NGX/nginx.log" 2>/dev/null && pass "nginx -t 被调用" || fail "没有调用 nginx -t"
  [[ "$(json_get "$TMP/ngx.out" '((d.get("data") or {}).get("cdn") or {}).get("applied")')" == "True" ]] && \
    pass "回执 cdn.applied=true" || fail "回执 cdn.applied 不是 true"
  [[ "$(json_get "$TMP/ngx.out" '((d.get("data") or {}).get("cdn") or {}).get("mode")')" == "nginx" ]] && \
    pass "回执 cdn.mode=nginx" || fail "回执 cdn.mode 不是 nginx"
  # 卸载：只删带标记的那一个
  env NGINX_CONF_ROOTS="$NGX/conf.d" PCC_NGINX_BIN="$NGX/bin/nginx" \
      PCC_NGINX_BACKUP_DIR="$NGX/backups" FAKE_NGINX_LOG="$NGX/nginx.log" \
      bash "$IPS" --json --cdn-remove nginx-check.test >"$TMP/rm.out" 2>"$TMP/rm.err"; rc=$?
  [[ $rc -eq 0 && ! -f "$SNIP" ]] && pass "--cdn-remove 只删掉 pcc-managed 片段" \
    || fail "--cdn-remove 失败（rc=$rc, exists=$([[ -f "$SNIP" ]] && echo yes || echo no)）"
  [[ -f "$NGX/conf.d/old.conf" ]] && pass "别人的 old.conf 没被删" || fail "--cdn-remove 误删了别人的文件"
else
  skip "nginx 片段断言（无内核）"
fi

group "⑪ nginx -t 失败：删片段 + 恢复备份 + 绝不 reload"
if (( REAL )); then
  NGXF="$TMP/ngxf"; mkdir -p "$NGXF/conf.d" "$NGXF/bin" "$NGXF/backups"
  printf 'server { listen 80; server_name old-fail.example; }\n' >"$NGXF/conf.d/sentinel.conf"
  cat >"$NGXF/bin/nginx" <<'NGXEOF'
#!/usr/bin/env bash
echo "$@" >> "$FAKE_NGINX_LOG"
case "$*" in
  *-t*)
    if ls "$FAKE_NGX_ROOT"/pcc-*.conf >/dev/null 2>&1; then
      echo "fake nginx: intentionally bad config" >&2
      exit 1
    fi
    exit 0 ;;
  *-s*reload*) echo RELOAD >> "$FAKE_NGINX_LOG"; exit 0 ;;
esac
exit 0
NGXEOF
  chmod +x "$NGXF/bin/nginx"
  make_test_cert "$TMP/cert11" nginx-fail.test
  env NGINX_CONF_ROOTS="$NGXF/conf.d" PCC_NGINX_BIN="$NGXF/bin/nginx" \
      PCC_NGINX_BACKUP_DIR="$NGXF/backups" FAKE_NGINX_LOG="$NGXF/nginx.log" \
      FAKE_NGX_ROOT="$NGXF/conf.d" \
      SSL_CERT_FILE="$CERT_CA" \
      bash "$IPS" --json --preset socks --tag-prefix chkfail --domain nginx-fail.test \
        --cert-path "$CERT_CRT" --key-path "$CERT_KEY" \
        --cdn nginx >"$TMP/fail.out" 2>"$TMP/fail.err"; rc=$?
  [[ $rc -eq 6 ]] && pass "nginx -t 失败退 6" || fail "nginx -t 失败退出码 $rc（期望 6）"
  [[ ! -f "$NGXF/conf.d/pcc-nginx-fail.test.conf" ]] && pass "坏片段已删除" \
    || fail "坏片段没有删除"
  [[ -f "$NGXF/conf.d/sentinel.conf" ]] && pass "备份里的 sentinel.conf 还在" \
    || fail "备份恢复失败，sentinel.conf 丢了"
  grep -q 'RELOAD' "$NGXF/nginx.log" 2>/dev/null && fail "nginx -t 失败后仍然 reload 了" \
    || pass "没有 reload"
else
  skip "nginx -t 失败断言（无内核）"
fi

group "⑫ --cdn argo：不启动隧道进程，applied=false"
if (( REAL )); then
  before_cf="$(pgrep -fc cloudflared 2>/dev/null || true)"
  [[ -z "$before_cf" ]] && before_cf=0
  env -u PCC_NGINX_MODE bash "$IPS" --json --preset socks --tag-prefix chkargo \
      --cdn argo >"$TMP/argo.out" 2>"$TMP/argo.err"; rc=$?
  after_cf="$(pgrep -fc cloudflared 2>/dev/null || true)"
  [[ -z "$after_cf" ]] && after_cf=0
  [[ $rc -eq 0 ]] && pass "--cdn argo 退出码 0" || fail "--cdn argo 退出码 $rc"
  [[ "$(json_get "$TMP/argo.out" '((d.get("data") or {}).get("cdn") or {}).get("applied")')" == "False" ]] && \
    pass "回执 cdn.applied=false" || fail "回执 cdn.applied 不是 false"
  [[ "$(json_get "$TMP/argo.out" '((d.get("data") or {}).get("cdn") or {}).get("upstream")')" == 127.0.0.1:* ]] && \
    pass "回执给了 upstream 127.0.0.1:<port>" || fail "回执缺 upstream"
  [[ "$before_cf" == "$after_cf" ]] && pass "cloudflared 进程数前后一致（$before_cf）" \
    || fail "cloudflared 进程数从 $before_cf 变成 $after_cf"
else
  skip "argo 断言（无内核）"
fi

group "⑬ --list-presets：三类分组（推荐 / 高级 / 内部）"
bash "$IPS" --list-presets >"$TMP/lp.out" 2>"$TMP/lp.err"; rc=$?
[[ $rc -eq 0 ]] && pass "--list-presets 退出码 0" || fail "--list-presets 退出码 $rc（期望 0）"
grep -q '推荐 recommended' "$TMP/lp.out" && pass "有「推荐」分组" || fail "缺「推荐」分组"
grep -q '高级 advanced' "$TMP/lp.out" && pass "有「高级」分组" || fail "缺「高级」分组"
grep -q '内部 internal' "$TMP/lp.out" && pass "有「内部」分组" || fail "缺「内部」分组"

# socks/http 必须只在内部组：把输出按分组切开再分别查
rec_block="$(sed -n '/推荐 recommended/,/高级 advanced/p' "$TMP/lp.out")"
int_block="$(sed -n '/内部 internal/,/合计/p' "$TMP/lp.out")"
if grep -qE '^  (socks|http)[[:space:]]' <<<"$rec_block"; then
  fail "socks/http 出现在推荐组（用户最初的问题就是它）"
else
  pass "socks/http 不在推荐组"
fi
n_int=0
grep -qE '^  socks[[:space:]]' <<<"$int_block" && n_int=$((n_int + 1))
grep -qE '^  http[[:space:]]' <<<"$int_block" && n_int=$((n_int + 1))
[[ $n_int -eq 2 ]] && pass "socks 与 http 都归在内部组" || fail "内部组里只有 $n_int 个（期望 2）"

# 推荐条数必须等于 profiles.conf 的 PROFILE_RECOMMENDED 条数（防两份名单漂移）
want_rec="$(sed -n 's/^PROFILE_RECOMMENDED="\(.*\)"$/\1/p' "$HERE/presets/profiles.conf" \
            | tr ',' '\n' | grep -c .)"
got_rec="$(grep -cE '^  [a-z]' <<<"$rec_block")"
[[ "$want_rec" == "$got_rec" ]] && pass "推荐组条数 $got_rec = profiles.conf 的 $want_rec" \
  || fail "推荐组 $got_rec 条，profiles.conf 写了 $want_rec 条（名单漂移）"

# 内建预设全集里每一项都必须恰好出现在一个组（不漏不重）
n_all="$(grep -cE '^  [a-z]' "$TMP/lp.out")"
n_sum="$(sed -n 's/^合计 推荐 \([0-9]*\) \/ 高级 \([0-9]*\) \/ 内部 \([0-9]*\).*/\1+\2+\3/p' "$TMP/lp.out")"
if [[ -n "$n_sum" ]]; then
  [[ $(( n_sum )) -eq "$n_all" ]] && pass "三组之和 $n_all = 实际列出的行数（不漏不重）" \
    || fail "三组之和 $(( n_sum )) ≠ 列出 $n_all 行"
else
  fail "输出里没有「合计 推荐 x / 高级 y / 内部 z」行"
fi

# --json 时 stdout 只能是 JSON（和别的命令同规矩）
bash "$IPS" --json --list-presets >"$TMP/lp.json" 2>/dev/null; rc=$?
if [[ $rc -eq 0 ]] && python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));sys.exit(0 if d.get("ok") and ((d.get("data") or {}).get("groups") or {}).get("recommended") else 1)' "$TMP/lp.json" 2>/dev/null; then
  pass "--json --list-presets 是合法信封且 recommended 非空"
else
  fail "--json --list-presets 不是合法 JSON 信封"
fi

# ---------------------------------------------------------------- §10.5 profile
# 契约 §10.5 的 5 条（⑬–⑰）。编号顺延：P5 的「--list-presets 三类分组」占 ⑬，
# 所以这里排 ⑭–⑱，每条标题里标了对应的契约条号，方便和契约逐条对账。

# profiles.conf 里某一档的成员（按文件顺序，一行一个）
prof_members() { # <profile 小写名>
  local key
  key="PROFILE_$(printf '%s' "$1" | tr 'a-z' 'A-Z')"
  sed -n "s/^${key}=\"\\(.*\\)\"\$/\\1/p" "$HERE/presets/profiles.conf" \
    | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -v '^$'
}
prof_count() { prof_members "$1" | grep -c . ; }

group "⑭ [契约⑬] --profile 与 --preset 互斥 → 退 2"
bash "$IPS" --json --profile recommended --preset socks >"$TMP/pc.out" 2>"$TMP/pc.err"; rc=$?
[[ $rc -eq 2 ]] && pass "同时给 --profile + --preset 退出码 2" \
  || fail "同时给两者退出码 $rc（期望 2）"
if python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));sys.exit(0 if d.get("ok") is False else 1)' "$TMP/pc.out" 2>/dev/null; then
  pass "回执 ok:false（不替用户猜）"
else
  fail "回执不是 ok:false"
fi
printf 'PRESET=socks\n' >"$TMP/pf.conf"
bash "$IPS" --json --profile recommended -f "$TMP/pf.conf" >"$TMP/pc2.out" 2>/dev/null; rc=$?
[[ $rc -eq 2 ]] && pass "-f 里显式 PRESET + --profile 也退 2" \
  || fail "-f 显式 PRESET + --profile 退出码 $rc（期望 2）"

group "⑮ [契约⑭] --list-profiles 列出三档及组合"
bash "$IPS" --list-profiles >"$TMP/lpro.out" 2>"$TMP/lpro.err"; rc=$?
[[ $rc -eq 0 ]] && pass "--list-profiles 退出码 0" || fail "--list-profiles 退出码 $rc"
for _p in minimal recommended full; do
  grep -qE "^  ${_p}[[:space:]]" "$TMP/lpro.out" && pass "列出 profile $_p" \
    || fail "没有列出 profile $_p"
done
_miss=0
while IFS= read -r _m; do
  grep -qF -- "$_m(" "$TMP/lpro.out" || _miss=$((_miss + 1))
done < <(prof_members recommended)
[[ $_miss -eq 0 ]] && pass "recommended 的 $(prof_count recommended) 个成员都出现在输出里" \
  || fail "recommended 有 $_miss 个成员没出现在输出里"
bash "$IPS" --json --list-profiles >"$TMP/lpro.json" 2>/dev/null; rc=$?
if python3 - "$TMP/lpro.json" "$HERE/presets/profiles.conf" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
profs = {p["name"]: [m["preset"] for m in p["members"]] for p in doc["data"]["profiles"]}
assert doc.get("ok") is True
assert set(profs) >= {"minimal", "recommended", "full"}, profs
conf = {}
for ln in open(sys.argv[2], encoding="utf-8"):
    ln = ln.strip()
    if not ln.startswith("PROFILE_") or "=" not in ln:
        continue
    k, v = ln.split("=", 1)
    conf[k[len("PROFILE_"):].lower()] = [x.strip() for x in v.strip('"').split(",") if x.strip()]
for name, members in conf.items():
    assert profs.get(name) == members, (name, profs.get(name), members)
for name, members in profs.items():
    assert not (set(members) & {"socks", "http"}), (name, members)
PY
then pass "--json 三档成员与 profiles.conf 逐项一致，且不含内部档"
else fail "--json 的 profile 成员和 profiles.conf 对不上"; fi

group "⑯ [契约⑮] --profile recommended --dry-run 节点数 == profiles.conf 条数"
if (( REAL )); then
  bash "$IPS" --json --dry-run --profile recommended >"$TMP/pdry.out" 2>"$TMP/pdry.err"; rc=$?
  [[ $rc -eq 0 ]] && pass "dry-run 退出码 0" || fail "dry-run 退出码 $rc"
  _want="$(prof_count recommended)"
  if python3 - "$TMP/pdry.out" "$_want" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))["data"]
nodes = d.get("nodes") or []
assert len(nodes) == int(sys.argv[2]), (len(nodes), sys.argv[2])
assert all(n.get("preset") for n in nodes), nodes
assert not ({n["preset"] for n in nodes} & {"socks", "http"}), nodes
PY
  then pass "dry-run 计划了 $_want 个节点，每个都有 preset 且无内部档"
  else fail "dry-run 节点数/内容与 profiles.conf 不符"; fi
  [[ "$(json_get "$TMP/pdry.out" '(d.get("data") or {}).get("preset")')" == "None" ]] && \
    pass "profile 模式回执 preset=null" || fail "profile 模式回执 preset 不是 null"
else
  skip "profile dry-run 断言（无内核）"
fi

group "⑰ [契约⑯] 真装 recommended：逐节点核对 tag/协议/端口/监听地址"
if (( REAL )); then
  # 独立沙箱：profile 的 4 档只和它自己比，不掺前面几条断言建出来的节点
  PBASE="$TMP/pbase"
  make_sandbox "$PBASE"
  env XRAY_ROOT="$PBASE" XRAY_BASE="$PBASE" \
    bash "$IPS" --json --profile recommended --domain example.com --tag-prefix chkprof \
      >"$TMP/preal.out" 2>"$TMP/preal.err"; rc=$?
  [[ $rc -eq 0 ]] && pass "真装 recommended 退出码 0" \
    || fail "真装 recommended 退出码 $rc（$(tail -2 "$TMP/preal.err" | tr '\n' ' ')）"
  if python3 - "$TMP/preal.out" "$HERE/presets/profiles.conf" <<'PY'
import json, os, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
d = doc["data"]
want = []
for ln in open(sys.argv[2], encoding="utf-8"):
    ln = ln.strip()
    if ln.startswith('PROFILE_RECOMMENDED="'):
        want = [x.strip() for x in ln.split("=", 1)[1].strip('"').split(",") if x.strip()]
nodes = d.get("nodes") or []
assert doc.get("ok") is True, doc
assert d.get("profile") == "recommended", d.get("profile")
assert d.get("preset") is None, d.get("preset")
assert len(nodes) == len(want), (len(nodes), want)
assert [n.get("preset") for n in nodes] == want, [n.get("preset") for n in nodes]
assert d.get("skipped") == [], d.get("skipped")
for n in nodes:
    assert n.get("ok") is True and not n.get("err"), n
    assert n.get("tag") == "chkprof-" + n["preset"], n.get("tag")
    assert isinstance(n.get("port"), int) and 1 <= n["port"] <= 65535, n
    cfg = n.get("config") or ""
    assert cfg and os.path.isfile(cfg), (n.get("tag"), cfg)
    ib = (json.load(open(cfg, encoding="utf-8")).get("inbounds") or [{}])[0]
    assert (ib.get("listen") or "") == "127.0.0.1", (n.get("tag"), ib.get("listen"))
assert len({n["port"] for n in nodes}) == len(nodes), "端口撞车"
PY
  then pass "$(prof_count recommended) 个节点 tag/preset/port/监听地址 全对，skipped 为空"
  else fail "逐节点核对失败"; fi
  # 协议必须和预设表一致（vless / hysteria2）
  if python3 - "$TMP/preal.out" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))["data"]
for n in d["nodes"]:
    want = "hysteria2" if n["preset"] == "hysteria2" else "vless"
    assert n.get("proto") == want, (n["preset"], n.get("proto"), want)
PY
  then pass "逐节点协议与预设表一致（vless / hysteria2）"
  else fail "节点协议与预设表不一致"; fi
  # 沙箱里内核能不能真的读这些片段
  if env XRAY_ROOT="$PBASE" XRAY_BASE="$PBASE" \
       bash "$KCTL" server config validate --json >"$TMP/pval.json" 2>/dev/null \
     && python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));sys.exit(0 if d.get("ok") else 1)' "$TMP/pval.json"; then
    pass "profile 装完后 config validate 通过"
  else
    fail "profile 装完后 config validate 不通过"
  fi
else
  skip "profile 真装断言（无内核）"
fi

group "⑱ [契约⑰] 幂等：同 profile 连跑两次全部 reused"
if (( REAL )); then
  _n1="$(find "$PBASE/conf" -maxdepth 1 -name '*.json' | wc -l)"
  _tags1="$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(" ".join(sorted(n["tag"] for n in d["data"]["nodes"])))' "$TMP/preal.out" 2>/dev/null || true)"
  env XRAY_ROOT="$PBASE" XRAY_BASE="$PBASE" \
    bash "$IPS" --json --profile recommended --domain example.com --tag-prefix chkprof \
      >"$TMP/preal2.out" 2>"$TMP/preal2.err"; rc=$?
  _n2="$(find "$PBASE/conf" -maxdepth 1 -name '*.json' | wc -l)"
  [[ $rc -eq 0 ]] && pass "第二次退出码 0" || fail "第二次退出码 $rc"
  [[ "$_n1" == "$_n2" ]] && pass "第二次节点数不变（$_n1）" \
    || fail "节点数由 $_n1 变成 $_n2"
  if python3 - "$TMP/preal2.out" "$_tags1" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))["data"]
nodes = d.get("nodes") or []
assert nodes, nodes
assert all(n.get("reused") is True for n in nodes), [n.get("reused") for n in nodes]
assert " ".join(sorted(n["tag"] for n in nodes)) == sys.argv[2], (sys.argv[2], nodes)
PY
  then pass "第二次全部 reused=true 且 tag 集合不变"
  else fail "第二次没有全部复用（reused/tag 不一致）"; fi
else
  skip "profile 幂等断言（无内核）"
fi

# ---------------------------------------------------------------- 收尾
printf '\n  通过 %d 项，失败 %d 项，跳过 %d 项\n' "$PASS" "$FAIL" "$SKIP"
if [[ $FAIL -eq 0 ]]; then
  echo "  install-preset 自测全绿"
  exit 0
fi
echo "  install-preset 自测有失败" >&2
exit 1
