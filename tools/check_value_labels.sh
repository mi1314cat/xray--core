#!/usr/bin/env bash
# ============================================================
# tools/check_value_labels.sh — schema 的枚举**显示标签**（R6）
#
# 为什么要有这个自测
#   用户看到的下拉里只有 `cdn` / `nginx` / `loopback` 三个词，看不出"哪个是直连、
#   哪个过 nginx、哪个只给本机"。口径是 **值不变、只改显示**：面板显示
#   `0.0.0.0（直连 / CDN 回源）` / `127.0.0.1（经 nginx 转发）` /
#   `127.0.0.1（仅本机；可经 nginx 转发）`，提交给内核的仍是原值。
#   这种"多一层显示"最容易悄悄改坏两件事，所以逐条钉住：
#     ① 契约不变：`tier.values` 必须还是 ["cdn","nginx","loopback"]；
#        default 按协议分（socks/http = loopback，其余 = cdn）；
#        标签文本绝不许被当成可选值（value_labels 的键必须 ⊆ values）；
#     ② 向后兼容：**没有** value_labels 的枚举字段，JSON 形状与以前一致
#        （不凭空多一个键，UI 读不到就显示原值 —— 不许报错、不许白屏）；
#     ③ 回落字段（`fallback_dest`）真的**看得见**：它的 show_if 只能引用非派生
#        字段。xray 的 security/transport 是 derived，PCC 前后端都不把派生字段
#        放进联动求值 —— 写 `{"security":["tls"]}` 等于这个字段永远不显示
#        （R6-A 的「用伪装页」按钮就挂在这个字段上，看不见=功能不存在）。
#
#   schema 命令是只读的（不写配置、不重启服务、不需要 root），所以直接在仓库根
#   跑真命令：仓库根有 conf/ 就是"安装根"，读的是真实的预置表与 mknode 旗标。
#
# 用法：bash tools/check_value_labels.sh
# 退出码：0 全过 / 1 有失败
# ============================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
KCTL="$HERE/kctl.sh"
[[ -f "$KCTL" ]] || { echo "找不到 kctl.sh: $KCTL" >&2; exit 1; }

TMP="$(mktemp -d -t kctl-vlabels.XXXXXX)" || exit 1
trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); printf '  ok    %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$*"; }
group() { printf '\n-- %s\n' "$*"; }

# ---------------------------------------------------------------- schema 落盘
# 一个协议调用一次（只读）：先拿 vless 的 protocols 清单，再逐个查。
if ! bash "$KCTL" server node schema --proto vless --json \
     >"$TMP/schema-vless.json" 2>"$TMP/schema-vless.err"; then
  fail "schema 命令跑不起来（vless）：$(head -3 "$TMP/schema-vless.err" | tr '\n' ' ')"
  printf '\n  失败 %d 项\n' "$FAIL"; exit 1
fi

mapfile -t PROTOS < <(python3 - "$TMP/schema-vless.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
for p in ((doc.get("data") or {}).get("protocols") or []):
    print(p)
PY
)
[[ ${#PROTOS[@]} -gt 0 ]] || { fail "schema 没给出 protocols 清单"; printf '\n  失败 %d 项\n' "$FAIL"; exit 1; }

# ---------------------------------------------------------------- 逐协议断言
check_proto() { # <proto>
  local p="$1" f="$TMP/schema-$1.json" out="$TMP/out-$1"
  if [[ ! -s "$f" ]]; then
    if ! bash "$KCTL" server node schema --proto "$p" --json >"$f" 2>"$TMP/err-$p"; then
      fail "$p: schema 失败：$(head -2 "$TMP/err-$p" 2>/dev/null | tr '\n' ' ')"
      return
    fi
  fi
  python3 - "$f" "$p" >"$out" 2>&1 <<'PY'
import json, sys

path, proto = sys.argv[1:3]
doc = json.load(open(path, encoding="utf-8"))


def say(ok, msg):
    print(("ok|" if ok else "FAIL|") + msg)


data = doc.get("data") or {}
fields = [f for f in (data.get("fields") or []) if isinstance(f, dict)]
by = {str(f.get("name")): f for f in fields}

say(bool(doc.get("ok")) and isinstance(doc.get("meta"), dict),
    "信封是 {ok:true, data, meta:{schema}}")
say(True, "protocols = %s" % ",".join(data.get("protocols") or []))
if not fields:
    say(False, "字段表为空（后面的断言无从谈起）")
    print("DONE|")
    raise SystemExit(0)

# ---- ① tier：值约定 + 按协议分的默认值，标签只加显示
tier = by.get("tier") or {}
say(tier.get("type") == "enum", "tier 仍是 enum（type=%r）" % tier.get("type"))
say(tier.get("values") == ["cdn", "nginx", "loopback"],
    "tier.values 是 [cdn, nginx, loopback]（实际 %r）" % (tier.get("values"),))
_want_def = "loopback" if proto in ("socks", "http") else "cdn"
say(tier.get("default") == _want_def,
    "tier.default = %s（实际 %r）" % (_want_def, tier.get("default")))
vl = tier.get("value_labels")
say(isinstance(vl, dict) and set(vl) == {"cdn", "nginx", "loopback"},
    "tier.value_labels 三个键都在（实际 %r）" % (sorted(vl) if isinstance(vl, dict) else vl,))
if isinstance(vl, dict):
    say("0.0.0.0" in str(vl.get("cdn", "")),
        "labels.cdn 含 0.0.0.0：%r" % (vl.get("cdn"),))
    say("127.0.0.1" in str(vl.get("nginx", "")),
        "labels.nginx 含 127.0.0.1：%r" % (vl.get("nginx"),))
    # loopback 不是 nginx 专用档：socks/http 不走 nginx 也用它，文案必须中性
    say("127.0.0.1" in str(vl.get("loopback", ""))
        and "仅本机" in str(vl.get("loopback", "")),
        "labels.loopback 中性（含 127.0.0.1 + 仅本机）：%r" % (vl.get("loopback"),))
    say(all(str(v).strip() for v in vl.values()), "标签文本都非空")

# ---- ② 标签的键必须 ⊆ values（标签不许变成"选不了的值"）
bad = [n for n, f in by.items()
       if isinstance(f.get("value_labels"), dict)
       and not set(f["value_labels"]).issubset({str(v) for v in (f.get("values") or [])})]
say(not bad, "所有 value_labels 的键都在 values 里（越界：%r）" % (bad,))

# ---- ③ 只在 enum 上生效：非 enum 字段不许带这个键
bad = [n for n, f in by.items()
       if f.get("type") != "enum" and "value_labels" in f]
say(not bad, "非 enum 字段没有 value_labels（命中：%r）" % (bad,))

# ---- ④ 向后兼容：没写标签的枚举保持原样（不能凭空多一个键）
plain = [n for n, f in by.items()
         if f.get("type") == "enum" and "value_labels" not in f]
say(len(plain) >= 2,
    "仍有不带标签的枚举字段，形状与以前一致：%s" % (",".join(plain) or "（无）"))
say("value_labels" not in (by.get("security") or {}),
    "security（没写标签的枚举）没有 value_labels 键")

# ---- ⑤ 既有消费方不回归：preset 的标签还在
pre = by.get("preset") or {}
pvl = pre.get("value_labels")
say(isinstance(pvl, dict) and set(pvl).issubset(
        {str(v) for v in (pre.get("values") or [])}),
    "preset.value_labels 仍在且只覆盖 values（%d 个）"
    % (len(pvl) if isinstance(pvl, dict) else 0))

# ---- ⑥ 派生枚举清单（PCC 的另一条读路径）与 tier.values 同口径
say(data["derived_enums"].get("tier_access") == ["cdn", "nginx", "loopback"],
    "derived_enums.tier_access 是 [cdn, nginx, loopback]")

# ---- ⑦ show_if 只许引用**非派生**字段（否则下拉永远不显示）
derived = {n for n, f in by.items() if f.get("derived")}
bad = sorted({k for f in fields for k in (f.get("show_if") or {})
              if k in derived})
say(not bad, "show_if 没有引用派生字段（命中：%r）" % (bad,))

# ---- ⑧ 回落字段看得见、且只在 TLS 档出现（preset 是普通枚举，总有值）
if "fallback_dest" in by:
    cond = by["fallback_dest"].get("show_if") or {}
    ids_ = [str(x) for x in (cond.get("preset") or [])]
    sec = {str(p.get("id")): (p.get("params") or {}).get("security")
           for p in (data.get("presets") or [])}
    say(list(cond) == ["preset"] and bool(ids_),
        "fallback_dest 的 show_if 按 preset 判（实际 %r）" % (cond,))
    say(all(sec.get(i) == "tls" for i in ids_),
        "fallback_dest 只在 TLS 预置档出现（%r）" % (ids_,))
print("DONE|")
PY
  if ! grep -q '^DONE|' "$out"; then
    fail "$p: 断言程序没跑完：$(tail -3 "$out" | tr '\n' ' ')"
    return
  fi
  local st msg
  while IFS='|' read -r st msg; do
    case "$st" in
      ok)   pass "$p: $msg" ;;
      FAIL) fail "$p: $msg" ;;
    esac
  done < <(grep -E '^(ok|FAIL)\|' "$out" || true)
}

group "schema: 枚举显示标签（value_labels）"
for _p in "${PROTOS[@]}"; do
  check_proto "$_p"
done

# ---------------------------------------------------------------- 收尾
printf '\n  通过 %d 项，失败 %d 项\n' "$PASS" "$FAIL"
if [[ $FAIL -eq 0 ]]; then
  echo "  value_labels 自测全绿"
  exit 0
fi
echo "  value_labels 自测有失败" >&2
exit 1
