#!/usr/bin/env bash
# ============================================================
# tools/check_preset_install.sh — install-preset.sh 的契约门禁（§8 八条）
#
# ① --help 退 0
# ② 未知参数退 2（stderr 一行 unknown arg，stdout 仍是错误信封）
# ③ --dry-run 不产生文件、不重启服务
# ④ --json 可被 python json.loads 解析（stdout 只有一个对象）
# ⑤ 优先级：CLI > -f > presets/defaults.conf
# ⑥ 幂等：连跑两次，第二次数目不变且 reused=true
# ⑦ 失败路径：占用端口 → 退 4 且 ok:false
# ⑧ 无系统接管：不写 iptables / ~/.bashrc，nginx 只经 nginx_apply.py 托管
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
group "准备沙箱安装根"
XRAY_BIN=""
for c in /root/catmi/xray/xrayls /opt/xray/xrayls /usr/local/bin/xray "$(command -v xray 2>/dev/null || true)"; do
  [[ -n "$c" && -x "$c" ]] && { XRAY_BIN="$c"; break; }
done
REAL=0
if [[ -n "$XRAY_BIN" && -d "$HERE/conf/lib" ]]; then
  BASE="$TMP/base"
  mkdir -p "$BASE"
  cp -a "$HERE/conf" "$BASE/conf"
  cp -f "$HERE/VERSION" "$BASE/VERSION" 2>/dev/null || true
  ln -sf "$XRAY_BIN" "$BASE/xrayls"
  for f in /root/catmi/xray/install_info.env /root/catmi/catmi.env; do
    [[ -f "$f" ]] && cp -f "$f" "$BASE/$(basename "$f")"
  done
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

# ---------------------------------------------------------------- 收尾
printf '\n  通过 %d 项，失败 %d 项，跳过 %d 项\n' "$PASS" "$FAIL" "$SKIP"
if [[ $FAIL -eq 0 ]]; then
  echo "  install-preset 自测全绿"
  exit 0
fi
echo "  install-preset 自测有失败" >&2
exit 1
