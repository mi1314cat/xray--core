#!/usr/bin/env bash
# 自测：kctl.sh 能力表（capabilities）不撒谎 —— 2026-12-10。
#
# 背景（handoff/verify-2026-12-10/XRAY-PANEL.md §F-1）：
#   cmd_capabilities 调 python 时传的是 `role, has_client, remove_ok, SCHEMA...`，
#   解包却按 `role, hc, hs, schema...` → `hs` 拿到的是 remove_ok，`has_server`
#   从来没被传进去；server.nodes 于是被错绑在"有没有 conf/node.sh"上。
#   本测试就是钉住这条回归：**没有 node.sh 也必须能列节点**。
#
# 三种安装根（全部在 mktemp 目录里，不碰 /root/catmi、不重启任何服务）：
#   1) 完整          → server.nodes / server.node.remove / server.node.create 全 true
#   2) 缺 conf/node.sh → nodes=true, remove=false, create=true
#   3) 缺 conf/mknode.sh → nodes=true, remove=true, create=false
#
# 不只对 JSON 断言：对每种根再跑一次**真实命令**，确认
# "supported=true 就是真能跑，false 就是真会拒"：
#   nodes  → `server nodes --json`（只读）
#   remove → `server node remove --id ...`（根里的 node.sh 是桩，只回显不删）
#   create → `server node create --proto vless --port ... --no-reload`（mknode 是桩）
#
# 用法：bash tools/check_capability_truth.sh
# 退出码：0 全通过 / 1 有失败
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KCTL="$HERE/kctl.sh"
[[ -f "$KCTL" ]] || { echo "找不到 kctl.sh: $KCTL" >&2; exit 1; }

TMP="$(mktemp -d -t kctl-captruth.XXXXXX)" || exit 1
trap 'rm -rf "$TMP"' EXIT

FAIL=0
pass() { printf '  ok    %s\n' "$1"; }
fail() { printf '  FAIL  %s\n' "$1"; FAIL=$((FAIL + 1)); }
eq() { # <label> <expected> <actual>
  if [[ "$2" == "$3" ]]; then pass "$1 = $3"; else fail "$1 期望 $2，实际 $3"; fi
}

# ---------------------------------------------------------------- 造安装根
# 只造 kctl 能力判定与这三条命令真正读的文件：
#   conf/*.json（nodes 的数据源）
#   conf/node.sh + conf/lib/{print.sh,nodes.py}（remove 的三个硬前提）
#   conf/mknode.sh + conf/lib/{preset.sh,ports.sh}（create 的三个硬前提）
make_root() { # <dir>
  local r="$1"
  mkdir -p "$r/conf/lib" "$r/bin"
  printf '9.9.9-selftest\n' > "$r/VERSION"
  cat > "$r/conf/10-selftest.json" <<'EOS'
{"inbounds":[{"tag":"x-selftest","protocol":"vless","port":30001}]}
EOS

  # node.sh：入口只认 delete/list；调用方在 argv 里点名，桩不删任何东西。
  cat > "$r/conf/node.sh" <<'EOS'
#!/usr/bin/env bash
set -uo pipefail
case "${1:-}" in
  delete) printf '  非交互调用, 已跳过确认 (%s)\n' "${2:-}" >&2
          printf '节点已删除: %s\n' "${2:-}" >&2; exit 0 ;;
  list)   printf 'x-selftest\n'; exit 0 ;;
  *)      printf '用法: node.sh [menu|list|show <tag>|delete <tag>]\n' >&2; exit 1 ;;
esac
EOS
  chmod +x "$r/conf/node.sh"

  # node.sh 入口真的会 source 这两个；缺了它连第一行都过不去。
  printf '# selftest: print.sh\n' > "$r/conf/lib/print.sh"
  printf '# selftest: nodes.py\n' > "$r/conf/lib/nodes.py"

  # mknode.sh：带 --proto / --json 标记（能力表认的前端证据），能回一行 JSON。
  cat > "$r/conf/mknode.sh" <<'EOS'
#!/usr/bin/env bash
# 桩：--proto <p> --port <n> [--tag <t>] --json --yes
set -uo pipefail
proto=vless; port=30002; tag=x-new
while [[ $# -gt 0 ]]; do
  case "$1" in
    --proto|--protocol) proto="${2:-vless}"; shift 2 ;;
    --port)             port="${2:-30002}"; shift 2 ;;
    --tag)              tag="${2:-x-new}"; shift 2 ;;
    *) shift ;;
  esac
done
cfg="$PWD/conf/$tag.json"
printf '{"inbounds":[{"tag":"%s","protocol":"%s","port":%s}]}\n' \
  "$tag" "$proto" "$port" > "$cfg"
printf '{"ok":true,"code":"OK","message":"fake mknode","data":{"node":"%s","config":"%s","protocol":"%s","port":%s},"meta":{"schema":1,"project":"xray"}}\n' \
  "$tag" "$cfg" "$proto" "$port"
EOS
  chmod +x "$r/conf/mknode.sh"

  cat > "$r/conf/lib/preset.sh" <<'EOS'
# 桩：能力表只从这里取协议清单
x_preset_protocols() { printf 'vless trojan\n'; }
EOS
  printf '# selftest: ports.sh\n' > "$r/conf/lib/ports.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$r/bin/xray_install.sh"
  chmod +x "$r/bin/xray_install.sh"
}

# ---------------------------------------------------------------- 取能力值
cap_supported() { # <root> <command>
  XRAY_ROOT="$1" bash "$KCTL" capabilities --json 2>/dev/null \
    | python3 -c 'import json,sys
d=json.load(sys.stdin)["data"]["commands"][sys.argv[1]]
print("true" if d.get("supported") else "false")' "$2"
}

# ---------------------------------------------------------------- 跑只读命令
# 返回 "<exit_code> <ok>"
run_json() { # <root> <args...>
  local root="$1"; shift
  local out rc
  out="$(XRAY_ROOT="$root" bash "$KCTL" "$@" --json 2>/dev/null)"; rc=$?
  printf '%s %s' "$rc" "$(printf '%s' "$out" | python3 -c 'import json,sys
try: print("true" if json.load(sys.stdin).get("ok") else "false")
except Exception: print("false")' 2>/dev/null)"
}

echo "== kctl 能力表真值自测（三种安装根） =="
FULL="$TMP/full"; NO_NODE="$TMP/no-node"; NO_MK="$TMP/no-mknode"
make_root "$FULL"
make_root "$NO_NODE";  rm -f "$NO_NODE/conf/node.sh"
make_root "$NO_MK";    rm -f "$NO_MK/conf/mknode.sh"

echo "-- 1) 完整安装根"
eq "full server.nodes"              true  "$(cap_supported "$FULL" server.nodes)"
eq "full server.node.remove"        true  "$(cap_supported "$FULL" server.node.remove)"
eq "full server.node.create"        true  "$(cap_supported "$FULL" server.node.create)"
read -r rc ok < <(run_json "$FULL" server nodes)
eq "full nodes 命令退出码"          0     "$rc"
eq "full nodes 命令 ok"             true  "$ok"
read -r rc ok < <(run_json "$FULL" server node remove --id x-selftest)
eq "full remove 命令退出码"         0     "$rc"
eq "full remove 命令 ok"            true  "$ok"
read -r rc ok < <(run_json "$FULL" server node create --proto vless --port 30009 --tag x-new --no-reload)
eq "full create 命令退出码"         0     "$rc"
eq "full create 命令 ok"            true  "$ok"

echo "-- 2) 缺 conf/node.sh（原 bug 现场：补 node.sh 之前）"
eq "no-node server.nodes"           true  "$(cap_supported "$NO_NODE" server.nodes)"
eq "no-node server.node.remove"     false "$(cap_supported "$NO_NODE" server.node.remove)"
eq "no-node server.node.create"     true  "$(cap_supported "$NO_NODE" server.node.create)"
read -r rc ok < <(run_json "$NO_NODE" server nodes)
eq "no-node nodes 命令退出码"       0     "$rc"
eq "no-node nodes 命令 ok"          true  "$ok"
read -r rc ok < <(run_json "$NO_NODE" server node remove --id x-selftest)
eq "no-node remove 命令退出码(3)"   3     "$rc"
eq "no-node remove 命令 ok"         false "$ok"

echo "-- 3) 缺 conf/mknode.sh"
eq "no-mk server.nodes"             true  "$(cap_supported "$NO_MK" server.nodes)"
eq "no-mk server.node.remove"       true  "$(cap_supported "$NO_MK" server.node.remove)"
eq "no-mk server.node.create"       false "$(cap_supported "$NO_MK" server.node.create)"
read -r rc ok < <(run_json "$NO_MK" server nodes)
eq "no-mk nodes 命令退出码"         0     "$rc"
eq "no-mk nodes 命令 ok"            true  "$ok"
read -r rc ok < <(run_json "$NO_MK" server node create --proto vless --port 30009 --tag x-new --no-reload)
eq "no-mk create 命令退出码(3)"     3     "$rc"
eq "no-mk create 命令 ok"           false "$ok"

echo
if (( FAIL == 0 )); then
  echo "全部通过（能力表 supported 与该功能实际可跑一致）"
  exit 0
fi
echo "失败 $FAIL 项" >&2
exit 1
