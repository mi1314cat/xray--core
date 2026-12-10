#!/usr/bin/env bash
# 自测：fallback_dest 的"只许本机"硬闸（2026-12-10）。
#
# 背景（用户明确要求）：
#   "dest 指向远端真站 → 服务器变免费中转，这个一定要制止"
#
# 本脚本在**临时安装根**上跑真 kctl.sh（假 mknode / 假预置表），只验证适配层
# 的参数闸门，不碰本机内核、不重启任何服务、不写 /root/catmi：
#
#   接受：纯端口(8080) / 127.0.0.1:8080 / [::1]:8080 / 本机网卡地址
#   拒绝：域名(example.com:80) / 公网 IP(198.51.100.10:443) /
#         端口非法 / 缺端口 / 非 host:port 形态 → INVALID_ARGUMENT(2) + data.field=fallback_dest
#
# 用法：bash tools/check_fallback_local.sh
# 退出码：0 全通过 / 1 有失败
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KCTL="$HERE/kctl.sh"
[[ -f "$KCTL" ]] || { echo "找不到 kctl.sh: $KCTL" >&2; exit 1; }

TMP="$(mktemp -d -t kctl-fbcheck.XXXXXX)" || exit 1
trap 'rm -rf "$TMP"' EXIT
ROOT="$TMP/root"
mkdir -p "$ROOT/conf/lib"
printf 'selftest\n' > "$ROOT/VERSION"

# ---- 假预置表：只提供适配层要读的那几项（vless 预置 1 = tcp + tls）----------
cat > "$ROOT/conf/lib/preset.sh" <<'EOS'
x_preset_protocols() { printf 'vless trojan\n'; }
x_preset_count() { printf '2\n'; }
X_PRESETS=("vless|tcp|tls|||" "vless|xhttp|tls|||" "trojan|tcp|tls|||")
EOS

# ---- 假 mknode：把 fallback 写进片段并回单行 JSON（kctl 会复核片段里有没有 fallbacks）
cat > "$ROOT/conf/mknode.sh" <<'EOS'
#!/usr/bin/env bash
set -uo pipefail
proto=vless; port=30443; tag=x-selftest
while [[ $# -gt 0 ]]; do
  case "$1" in
    --proto|--protocol) proto="${2:-vless}"; shift 2 ;;
    --port)             port="${2:-30443}"; shift 2 ;;
    --tag)              tag="${2:-x-selftest}"; shift 2 ;;
    *) shift ;;
  esac
done
fb=""
if [[ -n "${MK_FALLBACK_PORT:-}" ]]; then
  if [[ "$MK_FALLBACK_PORT" =~ ^[0-9]+$ ]]; then
    dest="$MK_FALLBACK_PORT"
  else
    dest="\"$MK_FALLBACK_PORT\""
  fi
  fb=",\"fallbacks\":[{\"dest\":$dest,\"xver\":0}]"
fi
cfg="$PWD/conf/$tag.json"
printf '{"inbounds":[{"tag":"%s","protocol":"%s","port":%s%s}]}\n' \
  "$tag" "$proto" "$port" "$fb" > "$cfg"
printf '{"ok":true,"code":"OK","message":"fake mknode","data":{"node":"%s","config":"%s","protocol":"%s","port":%s},"meta":{"schema":1,"project":"xray"}}\n' \
  "$tag" "$cfg" "$proto" "$port"
EOS
chmod +x "$ROOT/conf/mknode.sh"

OUT=""; RC=0
call() { # <args...>
  OUT="$(XRAY_ROOT="$ROOT" bash "$KCTL" "$@" 2>/dev/null)"
  RC=$?
}

FAIL=0
pass() { printf '  ok    %s\n' "$1"; }
fail() { printf '  FAIL  %s\n' "$1"; FAIL=$((FAIL + 1)); }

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

printf '\n[1] 本机目标必须通过\n'
expect_ok '纯端口 18080'            --fallback-dest 18080
expect_ok '127.0.0.1:18080'         --fallback-dest 127.0.0.1:18080
expect_ok '[::1]:18080'             --fallback-dest '[::1]:18080'
LOCAL4="$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.' | head -1)"
if [[ -n "$LOCAL4" ]]; then
  expect_ok "本机网卡地址 $LOCAL4:18080" --fallback-dest "$LOCAL4:18080"
else
  printf '  skip  本机网卡地址（本机读不到 IPv4 地址）\n'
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
call server node create --params '{"proto":"vless","port":30443,"preset":1,"tier":"cdn","domain":"example.com","tag":"x-params-ok","fallback_dest":"18080"}' --no-reload
(( RC == 0 )) && pass '--params fallback_dest=18080' \
              || fail "--params fallback_dest=18080（rc=$RC: $OUT）"
call server node create --params '{"proto":"vless","port":30443,"preset":1,"tier":"cdn","domain":"example.com","tag":"x-params-bad","fallback_dest":"example.net:8080"}' --no-reload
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

printf '\n'
if (( FAIL == 0 )); then
  printf '全部通过（%s）\n' "$(basename "$0")"
  exit 0
fi
printf '失败 %d 项\n' "$FAIL"
exit 1
