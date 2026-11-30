#!/bin/bash
# ============================================================
#  xrayls - Argo + VLESS-WS + ML-KEM PQ 自动生成器（专业优化版）
# ============================================================

# ★ 基础目录必须收 XRAY_BASE —— **不能**写死 /root/catmi/xray。
#
#   这一条是 2026-10-16 在生产上踩出来的, 不是洁癖:
#   测试/沙箱用 XRAY_BASE=/tmp/... 跑批量, 批量脚本自己是认 XRAY_BASE 的,
#   但子进程调用本脚本时本脚本只认 XRAY_BASE_DIR (始终没设) → 回落到
#   /root/catmi/xray → **节点直接写进了生产目录**。
#   屏幕上一切正常, 沙箱里空空如也, 生产上多了三个节点。
#
#   静默忽略最贵: 它让你以为自己测的是沙箱。
#   (同一条结论在 Reality.sh / Trojan.sh / Shadowsocks.sh / batch.sh 里
#    都写过一遍, 那几个已经收了; 本脚本是漏网的那个。)
XRAY_BASE="${XRAY_BASE_DIR:-${XRAY_BASE:-/root/catmi/xray}}"
BASE_DIR="$XRAY_BASE"
CONF_DIR="$BASE_DIR/conf"
OUT_DIR="$BASE_DIR/out"
STATE_DIR="$BASE_DIR/state"
mkdir -p "$CONF_DIR" "$OUT_DIR" "$STATE_DIR"

xrayls_DTR="$BASE_DIR/xrayls"
XRAY_CONF="$CONF_DIR/argo.json"
STATE_FILE="$STATE_DIR/argo_state.env"

# -----------------------------
# 生成随机 WS path / UUID
# -----------------------------
gen_path() { echo "/$(tr -dc 'a-z0-9' </dev/urandom | head -c 10)"; }
gen_uuid() { cat /proc/sys/kernel/random/uuid; }

WS_PATH9970=$(gen_path)
UUID9970=$(gen_uuid)

# -----------------------------
# 生成 ML-KEM PQ 加密串（最终稳定版）
# -----------------------------
if [ ! -x "$xrayls_DTR" ]; then
    echo "错误：未找到 xrayls 可执行文件：$xrayls_DTR"
    exit 1
fi

VLESSENC_OUTPUT=$("$xrayls_DTR" vlessenc 2>/dev/null || true)

if [ -z "$VLESSENC_OUTPUT" ]; then
    echo "错误：xrayls vlessenc 无输出，无法生成 ML-KEM PQ 加密串"
    exit 1
fi

# 换行 → 空格（避免串黏连）
CLEAN_OUTPUT=$(echo "$VLESSENC_OUTPUT" | tr '\n' ' ')

# 取最后一个 decryption（ML-KEM-768）
SERVER_DEC=$(echo "$CLEAN_OUTPUT" | grep -oP '"decryption"\s*:\s*"\K[^"]+' | tail -n 1)

# 取最后一个 encryption（ML-KEM-768）
CLIENT_ENC=$(echo "$CLEAN_OUTPUT" | grep -oP '"encryption"\s*:\s*"\K[^"]+' | tail -n 1)

if [[ -z "$SERVER_DEC" || -z "$CLIENT_ENC" ]]; then
    echo "错误：无法解析 ML-KEM-768 加密串"
    echo "$VLESSENC_OUTPUT"
    exit 1
fi

echo "[Info] ML-KEM 服务端 decryption: $SERVER_DEC"
echo "[Info] ML-KEM 客户端 encryption: $CLIENT_ENC"

# -----------------------------
# 写入 Xray 配置（WS + ML-KEM）
#
# ★ 这里原来给 clients[].flow 写了 xtls-rprx-vision —— 而本入站是 **ws 且
#   没有 security**（TLS 在 cloudflared 那一侧终结）。内核在 VLESS 解包阶段
#   就拒绝:
#       XTLS only supports TLS and REALITY directly for now.
#   而 `xray -test` **放行**（它只校验 flow 名字合不合法），表现是"配好了、
#   校验通过、就是连不上"。Vision 只在裸 TCP 直接承载 TLS/REALITY 时成立；
#   同一仓库的 node_build._check_combo 与 mknode.sh 都只在 raw/tcp 上加 flow。
# -----------------------------
cat > "$XRAY_CONF" <<EOF
{
  "inbounds": [
    {
      "listen": "127.0.0.1",
      "port": 9970,
      "tag": "vless-GDargo",
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${UUID9970}"
          }
        ],
        "decryption": "${SERVER_DEC}"
      },
      "streamSettings": {
        "network": "ws",
        "wsSettings": {
          "path": "${WS_PATH9970}"
        }
      }
    }
  ]
}
EOF

# -----------------------------
# 加载环境模块
# -----------------------------
DINSTALL_CATMI="/root/catmi"
CATMIENV_FILE="$DINSTALL_CATMI/catmi.env"

source <(curl -fsSL "https://github.com/mi1314cat/One-click-script/raw/refs/heads/main/A/update_env.sh")
source <(curl -fsSL "https://github.com/mi1314cat/One-click-script/raw/refs/heads/main/A/load_env.sh")

update_env "$CATMIENV_FILE" mode xray

# -----------------------------
# Argo 域名（你目前注释掉）
# -----------------------------
 bash <(curl -fsSL https://github.com/mi1314cat/One-click-script/raw/refs/heads/main/argo/url_argo.sh)
 load_env "$CATMIENV_FILE"
 if [[ -z "$uargo_domain" ]]; then
     echo "错误：未获取到 Argo 域名"
     exit 1
 fi

# -----------------------------
# 生成分享链接（带 ML-KEM PQ）
#
# ★ 不带 flow=: 服务端入站是 ws(明文)，flow 会让客户端同样在 VLESS 阶段
#   被拒（XTLS only supports TLS and REALITY directly）。链接的 TLS 是
#   Argo/cloudflared 那一侧的，不是 xray 的。
# -----------------------------
SHARE="vless://${UUID9970}@${uargo_domain}:443?security=tls&sni=${uargo_domain}&type=ws&host=${uargo_domain}&path=${WS_PATH9970}&encryption=${CLIENT_ENC}#vless-ws-argo-mlkem"

echo "$SHARE" > "$OUT_DIR/GDargo.txt"

# -----------------------------
# 写入状态文件（可追踪）
# -----------------------------
cat > "$STATE_FILE" <<EOF
UUID="${UUID9970}"
WS_PATH="${WS_PATH9970}"
ARGO_DOMAIN="${uargo_domain}"
SERVER_DEC="${SERVER_DEC}"
CLIENT_ENC="${CLIENT_ENC}"
XRAY_CONF="${XRAY_CONF}"
EOF

echo "Argo + Xray ML-KEM PQ 节点生成完成"
echo "配置文件：$XRAY_CONF"
echo "分享链接：$OUT_DIR/GDargo.txt"
echo "状态文件：$STATE_FILE"
