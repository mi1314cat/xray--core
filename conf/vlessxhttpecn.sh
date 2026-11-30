#!/bin/bash

# ---- 共用那一层 (打印/读输入/编号/端口) ----
#
# 这几个函数以前在本文件里各抄了一份, 而且**已经开始漂移**:
# Reality.sh 的 safe_read 带 batch 守卫, 另外两个不带 —— 只从菜单进时
# 看不出来, 但只要哪天有人非交互地调用后两个, 它就会永远卡在 read 上。
# 抽成一份之后就不可能再各走各的了。详见 conf/lib/proto_ui.sh。
_PUI="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)/lib/proto_ui.sh"
if [[ -r "$_PUI" ]]; then
    # shellcheck source=/dev/null
    source "$_PUI"
elif [[ "${X_BATCH:-0}" == "1" ]]; then
    echo "缺少 conf/lib/proto_ui.sh, 且是批处理调用 —— 拒绝继续" >&2
    exit 1
fi

# ================================
# VLESS-XHTTP/WS + ECH + ML-KEM 管理脚本 (Xray 内核版)
# 特性: WS/XHTTP 二选一 | CDN直连/Nginx转发二选一 | ECH (CDN-ECH 或 直连原生) | ML-KEM PQ
# 服务端: 生成独立 json -> include 合并入 xrayls config.json
# ================================

# ================================
# 彩色定义
# ================================
RED="\e[31m"
GREEN="\e[32m"
YELLOW="\e[33m"
BLUE="\e[34m"
MAGENTA="\e[35m"
CYAN="\e[36m"
WHITE="\e[97m"
BOLD="\e[1m"
RESET="\e[0m"

# ================================
# 打印函数（全部输出到 stderr，避免污染变量）
# ================================


# ================================
# 本脚本不调用 Cloudflare API。证书签发 / zone ECH / DNS 绑定都由独立的
# Cloudflare 管理工具负责；这里只负责检测已有证书、生成自签证书，
# 并在需要用户动手时把要填的记录打印出来。
# 基础变量
# ================================
PROTO="vless-xhttp"                     # 用于文件名/tag
PROTO_NAME="VLESS-XHTTP/WS-ECH-MLKEM"
# 目录与内核路径: 生产默认 /root/catmi/xray; 可用 XRAY_BASE_DIR / XRAY_INSTALL_DIR
# 指到别处 —— 与 conf/ 下其余协议脚本同一套约定。没有这条, 这个脚本只能写生产
# 目录, 于是"生成一次看看产物对不对"这件事在沙箱里做不了 (而它正是产出分享
# 链接/客户端配置的那条路径, 恰恰最需要能单独验)。
# ★ 变量名是 XRAY_BASE_DIR, **不是** XRAY_BASE
#
#   之前写成 `XRAY_BASE="${XRAY_BASE_DIR:-/root/catmi/xray}"` —— 于是外面
#   `XRAY_BASE=/tmp/sandbox bash conf/batch.sh` 会被**这一行原样覆盖掉**,
#   紧接着的 CONF_DIR 指向生产目录。测试在生产上跑, 而屏幕上一切正常。
#   我 10-12 那次 E2E 就是这么把批量生成跑到了 /root/catmi/xray/conf 上,
#   只因为"节点已存在, 全部跳过"才没写坏东西 —— 属于运气, 不是设计。
#
#   两个都收, 并且把"设错了却被忽略"这件事**说出来**: 静默忽略最贵, 因为
#   它让你以为自己测的是沙箱。
# ★ 三个变量都要收, 而且**互相不能顶掉**:
#     XRAY_BASE_DIR  安装器/老脚本用的名字
#     XRAY_BASE      面板与 install.sh 用的名字
#     XRAY_CONF_DIR  只指配置目录时的覆盖 (mknode / node.sh / share.sh 都认它)
#
#   只认前两个的后果是**静默写生产**: 有人(包括我自己的门禁)写
#       XRAY_CONF_DIR=/tmp/x/conf bash conf/Reality.sh add
#   以为在沙箱里, 而这一行把它原样丢掉、CONF_DIR 仍指 /root/catmi/xray/conf,
#   于是在生产上凭空多出一个节点。实测踩到过: 跑一遍门禁, 生产 conf 里
#   多出一个 reality-03.json。
#
#   静默忽略环境变量比报错危险得多 —— 它让你以为自己测的是沙箱。
XRAY_BASE="${XRAY_BASE_DIR:-${XRAY_BASE:-/root/catmi/xray}}"
_XRAY_CONF_OVERRIDE="${XRAY_CONF_DIR:-}"
_XRAY_OUT_OVERRIDE="${XRAY_OUT_DIR:-}"
CONF_DIR="${_XRAY_CONF_OVERRIDE:-$XRAY_BASE/conf}"
# ★ 判定要跟着**真正生效的那个目录**走: 只给 XRAY_CONF_DIR 时 XRAY_BASE 仍是
#   生产值, 但写的已经不是生产目录了 —— 那种情况必须也算沙箱, 否则会变成
#   "配置写到别处、systemd 照样重启生产服务"。
X_IS_SANDBOX=false
if [[ "$XRAY_BASE" != /root/catmi/xray || "$CONF_DIR" != /root/catmi/xray/conf ]]; then
    X_IS_SANDBOX=true
fi
OUT_DIR="${_XRAY_OUT_OVERRIDE:-$XRAY_BASE/out}"
XRAY_CLIENT_SOCKS_PORT=10831   # Xray 客户端 JSON 的 socks inbound 起始端口 (每次递增)
MAIN_CONF="$XRAY_BASE/config.json"
XRAYLS_BIN="${XRAY_INSTALL_DIR:-$XRAY_BASE}/xrayls"

mkdir -p "$CONF_DIR" "$OUT_DIR"

# ================================
# 随机生成函数
# ================================
# 端口分配: 统一从 conf/lib/ports.sh 取, 本脚本不再自带副本。
# 副本时代改一处漏一处 —— 批量区间分配只进了 4 个脚本, 另外 5 个的批量
# 生成仍在用随机端口, 同一批节点端口散落在 10000-60000。
_x_lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
_x_lib_base="${XRAY_RAW:-https://github.com/mi1314cat/xray--core/raw/refs/heads/main}/conf/lib"
if [[ -r "$_x_lib_dir/lib/cert.sh" ]]; then
    source "$_x_lib_dir/lib/cert.sh"
else
    source <(curl -fsSL "$_x_lib_base/cert.sh") || { print_error "证书库加载失败"; exit 1; }
fi
if [[ -r "$_x_lib_dir/lib/ports.sh" ]]; then
    source "$_x_lib_dir/lib/ports.sh"
else
    source <(curl -fsSL "$_x_lib_base/ports.sh") \
        || { print_error "端口库加载失败"; exit 1; }
fi

# 随机值库: random_path / random_pass / random_user
# random_path 只定义在 conf/fd/legacy/server-reverse.sh, 这里调到的是空 —— XHTTP 路径退化成 "/"。
if [[ -r "$_x_lib_dir/lib/random.sh" ]]; then
    source "$_x_lib_dir/lib/random.sh"
else
    source <(curl -fsSL "${XRAY_RAW:-https://github.com/mi1314cat/xray--core/raw/refs/heads/main}/conf/lib/random.sh") \
        || { print_error "随机值库加载失败"; exit 1; }
fi

# 对外地址探测库 (单一实现) —— 分享链接里的地址一律从这里取。
# 见 conf/lib/addr.sh 顶部: 为什么不能问外部"我的 IP"、为什么要排除隧道网卡。
if [[ -r "$_x_lib_dir/lib/addr.sh" ]]; then
    source "$_x_lib_dir/lib/addr.sh"
else
    source <(curl -fsSL "$_x_lib_base/addr.sh") \
        || { print_error "地址库加载失败"; exit 1; }
fi
# ================================
# 安全输入（过滤控制字符）
# ================================

# ================================
# URL 编码 (分享链接 ech= 参数用)
# ================================
urlencode() {
    local s="$1" i c out=""
    for ((i=0; i<${#s}; i++)); do
        c="${s:i:1}"
        case "$c" in
            [a-zA-Z0-9_.~-]) out+="$c" ;;
            *) printf -v hex '%%%02X' "'$c"; out+="$hex" ;;
        esac
    done
    printf '%s' "$out"
}



# ================================
# 获取下一个可用编号
# ================================

# ================================
# IPv4 / IPv6 自动检测
# ================================

# ================================
# 公网 IP 交互检测 (stdout 返回 IP, print_* 走 stderr)
# ================================
detect_public_ip() {
    local ip user_ip
    # ★ 先读网卡 (排除 warp/tun/docker, 默认路由网卡优先), 网卡上没有才问外部服务。
    #   原来一上来就问 api.ipify.org —— 那答的是**出站出口**: 套了 WARP 的机器上
    #   拿到的是 WARP 地址 (实测 RN: 192.0.2.13), 客户端照着连必然不通。
    #   见 conf/lib/addr.sh 顶部。
    ip=$(x_iface_public_addr 2>/dev/null || true)
    # Bug4 fix: 保留 IPv6 自动检测 (原版 -s6 api64 兜底)
    if [[ -z "$ip" ]]; then
        ip=$(curl -s --max-time 8 https://api.ipify.org || curl -s --max-time 8 https://ifconfig.me \
             || curl -s6 --max-time 8 https://api64.ipify.org || true)
    fi
    if [[ -z "$ip" ]]; then
        print_error "获取公网 IP 失败"
        read -r -p "请输入公网IP: " ip
        echo "$(clean_input "$ip")"
        return
    fi
    # XBD_PUBLIC_IP 直通: 双端验证要固定 IP, 否则每次生成都依赖外网探测结果,
    # 复现不了。
    if [ -n "${XBD_PUBLIC_IP:-}" ]; then
        print_info "使用指定 IP: $XBD_PUBLIC_IP"
        echo "$XBD_PUBLIC_IP"
        return
    fi
    print_info "检测到 IP: $ip"
    read -r -p "使用此IP？(回车默认): " user_ip
    user_ip=$(clean_input "$user_ip")
    echo "${user_ip:-$ip}"
}

# ================================
# ML-KEM-768 (VLESS Encryption, PQ 后量子) 生成
# ================================
generate_mlkem() {
    print_info "正在生成 ML-KEM-768（后量子加密 PQ）参数..."

    if [ ! -x "$XRAYLS_BIN" ]; then
        print_error "未找到 xrayls 可执行文件：$XRAYLS_BIN"
        return 1
    fi

    VLESSENC_OUTPUT=$("$XRAYLS_BIN" vlessenc 2>/dev/null || true)

    if [ -z "$VLESSENC_OUTPUT" ]; then
        print_error "xrayls vlessenc 无输出，无法生成 ML-KEM PQ 加密串"
        return 1
    fi

    CLEAN_OUTPUT=$(echo "$VLESSENC_OUTPUT" | tr '\n' ' ')

    # 取 ML-KEM-768 (Post-Quantum) 那组 (最后一组 decryption/encryption)
    SERVER_DEC=$(echo "$CLEAN_OUTPUT" | grep -oP '"decryption"\s*:\s*"\K[^"]+' | tail -n 1)
    CLIENT_ENC=$(echo "$CLEAN_OUTPUT" | grep -oP '"encryption"\s*:\s*"\K[^"]+' | tail -n 1)

    if [[ -z "$SERVER_DEC" || -z "$CLIENT_ENC" ]]; then
        print_error "无法解析 ML-KEM-768 加密串"
        return 1
    fi

    print_info "ML-KEM 服务端 decryption: ${SERVER_DEC:0:40}..."
    print_info "ML-KEM 客户端 encryption: ${CLIENT_ENC:0:40}..."
}

# ================================
# ECH 生成 (Xray 原生, 仅直连 ECH 模式需要)
# 输入: ECH_DOMAIN (生成的 ECHConfigs 里的 serverName)
# 输出: ECH_SERVER_KEYS (服务端 tlsSettings.echServerKeys)
#       ECH_CONFIG_LIST (客户端可 pin 的 ECHConfigList, 也可不配自动发现)
# ================================
generate_ech() {
    local domain="$1"
    ECH_SERVER_KEYS=""
    ECH_CONFIG_LIST=""

    print_info "正在生成 ECH (Encrypted Client Hello) 密钥对..."

    local out
    out=$("$XRAYLS_BIN" tls ech --serverName "$domain" 2>/dev/null || true)

    ECH_CONFIG_LIST=$(echo "$out" | grep -A1 "ECH config list:" | tail -1 | tr -d ' ')
    ECH_SERVER_KEYS=$(echo "$out" | grep -A1 "ECH server keys:" | tail -1 | tr -d ' ')

    if [[ -z "$ECH_SERVER_KEYS" || -z "$ECH_CONFIG_LIST" ]]; then
        print_error "xray tls ech 输出解析失败"
        return 1
    fi

    print_ok "ECH 密钥生成成功 (serverName: $domain)"
}


extract_cert_domain() {
    local crt="$1"
    if [[ -z "$crt" ]]; then echo ""; return 0; fi
    x_cert_domain "$crt"
}

# ================================
# 证书选择
# 输出: CERT_FILE (PEM路径), KEY_FILE, CERT_DOMAIN (证书序列号/域名)
# ================================
ask_cert() {
    CERT_FILE=""
    KEY_FILE=""
    CERT_DOMAIN=""

    local yn domain

    echo "  证书来源:" >&2
    echo "  1) 已有证书 (自动检测: /root/catmi/cloudflare/certs / /root/catmi / Nginx 容器)" >&2
    echo "  2) 手动输入证书路径" >&2
    echo "  3) 自签证书 (内测/无域名兜底)" >&2
    # XBD_CERT 指向 crt 路径时直接用它, 跳过整个选择菜单。
    if [ -n "${XBD_CERT:-}" ] && [ -f "${XBD_CERT}" ]; then
        print_info "使用指定证书: $XBD_CERT"
        CERT_FILE="$XBD_CERT"
        KEY_FILE="${XBD_CERT_KEY:-${XBD_CERT%.crt}.key}"
        if [ -f "$KEY_FILE" ]; then
            CERT_DOMAIN=$(extract_cert_domain "$CERT_FILE")
            print_ok "使用证书: $CERT_DOMAIN"
            return 0
        fi
        print_warn "指定的证书没有对应密钥: $KEY_FILE, 回到选择菜单"
    fi
    printf "  选择 (默认1): " >&2
    read -r yn
    case "$(clean_input "$yn")" in
        2)
            # 手动输入证书路径
            printf "  证书 crt 路径: " >&2; read -r domain
            CERT_FILE=$(clean_input "$domain")
            printf "  证书 key 路径: " >&2; read -r domain
            KEY_FILE=$(clean_input "$domain")
            if [[ -f "$CERT_FILE" && -f "$KEY_FILE" ]]; then
                CERT_DOMAIN=$(extract_cert_domain "$CERT_FILE")
                print_ok "使用证书: $CERT_DOMAIN"
                return 0
            fi
            print_error "证书路径无效, 退回自签"
            generate_cert
            ;;
        3)
            generate_cert
            ;;
        *)
            # 默认1: 已有证书 (多路径检测)
            local found=() i=1 choice f key
            shopt -s nullglob
            # 路径1: 独立 Cloudflare 管理工具签发的证书 (若它输出到这里)
            for f in /root/catmi/cloudflare/certs/*.crt; do [[ -f "$f" ]] && found+=("$f"); done
            # 路径2: /root/catmi 根目录
            for f in /root/catmi/*.crt; do [[ -f "$f" ]] && found+=("$f"); done
            # 路径3: Nginx 容器证书 (docker nginx) 或宿主机 nginx certs
            local nginx_cd=""
            if command -v docker >/dev/null 2>&1; then
                local cid
                cid=$(docker ps --format '{{.Names}}' 2>/dev/null | grep -iE '^nginx$|nginx' | head -1)
                [[ -n "$cid" ]] && nginx_cd=$(docker inspect "$cid" --format '{{range .Mounts}}{{if eq .Destination "/etc/nginx/certs"}}{{.Source}}{{end}}{{end}}' 2>/dev/null)
            fi
            [[ -z "$nginx_cd" && -d /etc/nginx/certs ]] && nginx_cd="/etc/nginx/certs"
            if [[ -n "$nginx_cd" && -d "$nginx_cd" ]]; then
                for f in "$nginx_cd"/*.pem; do
                    [[ -f "$f" ]] || continue
                    local k="${f%_cert.pem}_key.pem"
                    [[ -f "$k" ]] || k="${f%.pem}.key"
                    [[ -f "$k" ]] && found+=("$f|$k")
                done
            fi

            if ((${#found[@]} > 0)); then
                echo "  检测到已有证书:" >&2
                local first_ok=0
                for f in "${found[@]}"; do
                    local crt="${f%%|*}" key_file
                    key_file="${f##*|}"
                    # 未显式配对时取同名 key
                    if [[ "$f" == *"|"* ]]; then
                        key_file="${f##*|}"
                    else
                        key_file="${crt%.crt}.key"
                    fi
                    local dom
                    dom=$(basename "$crt" .crt | sed 's/cert-//')
                    if [[ -f "$key_file" ]]; then
                        echo "    $i) $dom (有密钥)" >&2
                        [[ "$first_ok" -eq 0 ]] && first_ok="$i"
                        found[$((i-1))]="$crt|$key_file"
                    else
                        echo "    $i) $dom (无密钥, 忽略)" >&2
                        found[$((i-1))]="$crt|"
                    fi
                    ((i++))
                done
                echo "    $i) 手动输入路径" >&2
                echo "    $((i+1))) 生成自签证书" >&2
                printf "  选择证书 (默认 $first_ok): " >&2
                read -r choice
                choice=$(clean_input "$choice")

                # 回车 → 默认第一个有密钥的证书; 无效 → 同退第一可用
                if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice < i )); then
                    :
                elif [[ "$first_ok" -ge 1 ]] && (( first_ok < i )); then
                    choice="$first_ok"
                fi
                if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice < i )); then
                    local pair="${found[$((choice-1))]}"
                    local crt="${pair%%|*}"
                    local key="${pair##*|}"
                    if [[ -f "$crt" && -f "$key" ]]; then
                        CERT_FILE="$crt"
                        KEY_FILE="$key"
                        CERT_DOMAIN=$(extract_cert_domain "$crt")
                        print_ok "使用证书: $CERT_DOMAIN"
                        return 0
                    fi
                fi
                # 用户选了手动输入路径
                if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice == i )); then
                    printf "  证书 crt 路径: " >&2; read -r domain
                    CERT_FILE=$(clean_input "$domain")
                    printf "  证书 key 路径: " >&2; read -r domain
                    KEY_FILE=$(clean_input "$domain")
                    if [[ -f "$CERT_FILE" && -f "$KEY_FILE" ]]; then
                        CERT_DOMAIN=$(extract_cert_domain "$CERT_FILE")
                        print_ok "使用证书: $CERT_DOMAIN"
                        return 0
                    fi
                    print_error "证书路径无效, 退回自签"
                    generate_cert
                    return 0
                fi
                # 选自签时顺带说明证书该放哪: 用户若打算用独立的 Cloudflare
                # 管理工具签证书, 放到 cloudflare/certs/ 下能被上面的自动检测
                # 找到, 否则下次还得再手输一遍路径。
                if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= i+1 )); then
                    print_info "若要用独立 Cloudflare 管理工具签发的证书, 放到:"
                    print_info "  /root/catmi/cloudflare/certs/<域名>.crt 和 <域名>.key"
                    print_info "放好后重新运行本脚本, 自动检测会直接认到。"
                fi
            fi

            # 走到这里说明没有可用证书 —— 兜底自签
            generate_cert
            return 0
            ;;
    esac
}

# ================================
# 生成自签证书 (当无可用证书时)
# ================================
generate_cert() {
    print_info "生成自签证书..."
    local dom
    dom=$(safe_read "证书域名" "cloudflare.com")

    CERT_DOMAIN="$dom"
    CERT_FILE="/root/catmi/cert-$dom.crt"
    KEY_FILE="/root/catmi/cert-$dom.key"

    if [[ -f "$CERT_FILE" && -f "$KEY_FILE" ]]; then
        print_ok "已有证书: $dom"
        return 0
    fi

    # SAN 是必须的, 不是可选的。
    #
    # `openssl req -subj "/CN=$dom"` 出来的证书只有 legacy Common Name,
    # 没有 Subject Alternative Name。现代 Xray 直接拒:
    #     tls: failed to verify certificate:
    #         x509: certificate relies on legacy Common Name field
    #         use SANs instead
    #
    # 而自签证书的默认路径恰恰是"直接交给客户端用"(客户端要 pin 这张
    # 证书, 不走公网 CA), 所以缺 SAN 等于这条节点必然连不通 —— 而且
    # 服务端一切正常, run -test 也过, 只有真连才暴露。
    #
    # DNS.1 之外补一个 IP:1, 是为了让内网/直连 IP 访问的场景也能过校验。
    openssl req -x509 -newkey rsa:2048 -nodes -keyout "$KEY_FILE" -out "$CERT_FILE" \
        -days 3650 -subj "/CN=$dom" \
        -addext "subjectAltName=DNS:$dom,DNS:localhost,IP:127.0.0.1,IP:0.0.0.0" \
        >/dev/null 2>&1
    # 老 openssl 不认 -addext (1.1.1 以下), 用 config 兜一次
    if ! openssl x509 -in "$CERT_FILE" -noout -text 2>/dev/null | grep -q "Subject Alternative Name"; then
        openssl req -x509 -newkey rsa:2048 -nodes -keyout "$KEY_FILE" -out "$CERT_FILE" \
            -days 3650 -subj "/CN=$dom" -extensions v3_req -config <(printf \
            '[req]\ndistinguished_name=dn\n[dn]\n[v3_req]\nsubjectAltName=DNS:%s,DNS:localhost,IP:127.0.0.1,IP:0.0.0.0\n' "$dom") \
            >/dev/null 2>&1
    fi

    if [[ -f "$CERT_FILE" && -f "$KEY_FILE" ]]; then
        print_ok "自签证书已生成: $dom (有效期 10 年)"
    else
        print_error "证书生成失败"
        exit 1
    fi
}

  # ================================
  # 证书复核
  #
  # 上面选证书时已经检查过路径存不存在, 这里再查一遍"是不是真能用的证书":
  # 过期 / crt 与 key 不配对 / 证书域名和实际要用的域名对不上 —— 这三类
  # 配置校验 (xray run -test) 都可能放过去, 现场表现是"节点配好了但连不上",
  # 而用户要等到客户端握手失败才发现。
  # ================================
  check_cert_final() {
      # REALITY 不挂证书文件 (走 dest server), 不适用
      [[ "$CERT_FILE" && "$CERT_FILE" != *"-selfsigned"* ]] || return 0
      [[ -f "$CERT_FILE" && -f "$KEY_FILE" ]] || return 0
      if x_cert_check "$CERT_FILE" "$KEY_FILE" "$CERT_DOMAIN"; then
          return 0
      fi
      print_error "证书不可用, 已停止生成"
      print_info "修好之后重新运行本脚本; 或改用自签证书兜底"
      return 1
  }
  check_cert_final || exit 1

# ================================
# 特性询问: 传输 / 接入 / ECH 形态
# ================================
ask_features() {
    local yn
    VLESS_TRANSPORT=""        # ws | xhttp
    ACCESS_MODE="cdn"         # cdn(0.0.0.0) | nginx(127.0.0.1)
    ECH_MODE="cdn"            # cdn(Cloudflare ECH) | direct(xray 原生 ECH)
    MLKEM_ENABLED=true

    # 环境变量直通, 让这一段可以脚本化。
    #
    # 为什么需要: 双端验证要求"服务端生成 → 客户端连接 → 抓包"整条链可重复。
    # 纯交互的话, 每次生成节点都得人工按键, 而且没法在验证脚本里断言
    # "这个组合被覆盖了"。变量没设时行为完全不变, 交互用户不受影响。
    #
    #   XBD_FEAT_TRANSPORT=ws|xhttp
    #   XBD_FEAT_ACCESS=cdn|nginx
    #   XBD_FEAT_MLKEM=1|0
    #   XBD_FEAT_ECH=cdn|direct
    if [ -n "${XBD_FEAT_TRANSPORT:-}" ]; then
        VLESS_TRANSPORT="$XBD_FEAT_TRANSPORT"
        echo "  传输: $VLESS_TRANSPORT (来自 XBD_FEAT_TRANSPORT)" >&2
    else
        echo "  传输方式 (二选一):" >&2
        echo "  1) WS (WebSocket, CDN 最兼容, 推荐)" >&2
        echo "  2) XHTTP (XHTTP+CDN, 抗识别更强)" >&2
        printf "  选择 (默认1): " >&2
        read -r yn
        case "$(clean_input "$yn")" in
            2) VLESS_TRANSPORT="xhttp" ;;
            *) VLESS_TRANSPORT="ws" ;;
        esac
    fi

    if [ -n "${XBD_FEAT_ACCESS:-}" ]; then
        ACCESS_MODE="$XBD_FEAT_ACCESS"
        echo "  接入: $ACCESS_MODE (来自 XBD_FEAT_ACCESS)" >&2
    else
        echo "  接入方式:" >&2
        echo "  1) CDN 直连 (监听 0.0.0.0, Cloudflare 回源到端口, 最直接)" >&2
        echo "  2) Nginx 转发 (监听 127.0.0.1, 走 nginx 路径匹配统一入口)" >&2
        printf "  选择 (默认1): " >&2
        read -r yn
        case "$(clean_input "$yn")" in
            2) ACCESS_MODE="nginx" ;;
            *) ACCESS_MODE="cdn" ;;
        esac
    fi

    if [ -n "${XBD_FEAT_MLKEM:-}" ]; then
        [ "$XBD_FEAT_MLKEM" = "0" ] && MLKEM_ENABLED=false || MLKEM_ENABLED=true
        echo "  ML-KEM: $MLKEM_ENABLED (来自 XBD_FEAT_MLKEM)" >&2
    else
        printf "启用 ML-KEM-768 后量子加密 (vlessenc)? (Y/n): " >&2
        read -r yn
        case "$(clean_input "$yn")" in
            n|N) MLKEM_ENABLED=false ;;
            *) MLKEM_ENABLED=true ;;
        esac
    fi

    if [ -n "${XBD_FEAT_ECH:-}" ]; then
        ECH_MODE="$XBD_FEAT_ECH"
        echo "  ECH: $ECH_MODE (来自 XBD_FEAT_ECH)" >&2
    else
        echo "  ECH 形态:" >&2
        echo "  1) CDN-ECH (Cloudflare 边缘处理 ECH, 无需服务器密钥, 推荐)" >&2
        echo "  2) 直连 ECH (Xray 原生 echServerKeys, 需 TLS1.3)" >&2
        printf "  选择 (默认1): " >&2
        read -r yn
        case "$(clean_input "$yn")" in
            2) ECH_MODE="direct" ;;
            *) ECH_MODE="cdn" ;;
        esac
    fi
}

# ================================
# 渲染 Nginx location 转发片段 (两种接入方式都生成, 存文件供复制)
# ================================
render_nginx_conf() {
    local path idx
    idx="${index:-$num2}"
    NGINX_FILE="$OUT_DIR/${PROTO}_nginx-$idx.conf"
    if [[ "$VLESS_TRANSPORT" = "xhttp" ]]; then
        path="$XHTTP_PATH"
        # ★ XHTTP 过 nginx 必须 grpc_pass —— 不能用 proxy_pass。
        #
        #   这一条不是偏好, 是本仓库自己量出来的 (conf/lib/nginx_apply.py:
        #   633-651, 707-717):
        #       proxy_pass → packet-up 204 / stream-up 000 / stream-one 000
        #       grpc_pass  → packet-up 204 / stream-up 204 / stream-one 204
        #   原因: nginx 会把上行那条长连接 POST 缓冲住, 而 XHTTP 的流式上行
        #   靠它穿透。以前这里打印的是 proxy_pass + proxy_http_version 1.1,
        #   照着粘的人只有 packet-up 能用, 另外两种模式"看着配好了、就是 000"。
        #   回源是 TLS (本入站自己带证书) → grpcs:// + SNI。
        cat > "$NGINX_FILE" <<EOF
# ${PROTO}-$idx (XHTTP, 端口 $VLESS_PORT)
# 放入 nginx conf.d 站点 server{} 块内即可 (回源走 TLS)
#
# ★ 必须 grpc_pass, 不要 proxy_pass: XHTTP 的流式上行 (stream-up /
#   stream-one) 会被 nginx 的请求缓冲吃掉, 实测 proxy_pass 下这两种
#   模式全是 000。本仓库 conf/lib/nginx_apply.py 用同一份写法。
location $path {
    grpc_pass grpcs://127.0.0.1:$VLESS_PORT;  # grpcs:// -> 回源 TLS (本入站自带证书)
    grpc_ssl_server_name on;                  # 回源时 TLS SNI
    grpc_ssl_name \$host;
    grpc_set_header Host \$host;
    grpc_set_header X-Real-IP \$remote_addr;
    grpc_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    grpc_set_header X-Forwarded-Proto \$scheme;
    grpc_read_timeout 300s;
    grpc_send_timeout 300s;
}
EOF
    else
        path="$WS_PATH"
        cat > "$NGINX_FILE" <<EOF
# ${PROTO}-$idx (WS, 端口 $VLESS_PORT)
# 放入 nginx conf.d 站点 server{} 块内即可 (回源走 TLS + WebSocket 升级)
location $path {
    proxy_ssl_server_name on;                 # 回源时 TLS SNI
    proxy_pass https://127.0.0.1:$VLESS_PORT; # https:// -> nginx 做 TLS 回源
    proxy_http_version 1.1;
    proxy_set_header Upgrade \$http_upgrade;      # WebSocket 升级 (map.conf 已备)
    proxy_set_header Connection \$connection_upgrade;
}
EOF
    fi
    print_ok "Nginx 转发片段: $NGINX_FILE"
    echo -e "${CYAN}  ----- Nginx 配置片段 -----${RESET}" >&2
    cat "$NGINX_FILE" >&2
}

# ================================
# 显示所有配置
# ================================
list_configs() {
    print_title "当前 ${PROTO_NAME} 配置列表"

    local found=false
    shopt -s nullglob
    for f in "$CONF_DIR"/$PROTO-*.json; do
        [[ -f "$f" ]] || continue
        found=true

        num=$(basename "$f" .json | sed "s/^$PROTO-//")
        lport=$(jq -r '.inbounds[0].port' "$f")
        listen=$(jq -r '.inbounds[0].listen' "$f")
        tag=$(jq -r '.inbounds[0].tag' "$f")
        uuid=$(jq -r '.inbounds[0].settings.clients[0].id' "$f")

        # transport 判断
        net=$(jq -r '.inbounds[0].streamSettings.network' "$f")
        if [[ "$net" = "xhttp" ]]; then
            path=$(jq -r '.inbounds[0].streamSettings.xhttpSettings.path' "$f")
        else
            path=$(jq -r '.inbounds[0].streamSettings.wsSettings.path' "$f")
        fi
        # ECH 判断 (echServerKeys 存在 = 直连 ECH)
        ech=$(jq -r 'if .inbounds[0].streamSettings.tlsSettings.echServerKeys then "直连ECH" else "CDN-ECH" end' "$f" 2>/dev/null)
        [[ "$ech" = "null" ]] && ech="CDN-ECH"

        echo -e "${GREEN}$num${RESET}) ${YELLOW}$listen${RESET}:${CYAN}$lport${RESET} | ${MAGENTA}$uuid${RESET} | ${BLUE}$net $path${RESET} | $ech | Tag: ${WHITE}$tag${RESET}" >&2
    done

    if ! $found; then
        print_warn "暂无 ${PROTO_NAME} 配置"
    fi
}

# ================================
# 新增配置
# ================================
add_config() {
    print_title "新增 ${PROTO_NAME} 配置"

    # 1. 传输/接入/ECH 询问
    ask_features

    # 2. 端口
    default_port=$(random_free_port)
    VLESS_PORT=$(safe_read_port "监听端口" "$default_port")

    # 3. 公网 IP (分享链接用) — 交互确认
    print_info "检测服务器公网 IP..."
    PUBLIC_IP=$(detect_public_ip)
    PUBLIC_IP_V4=""
    PUBLIC_IP_V6=""
    if [[ "$PUBLIC_IP" == *:* ]]; then
        PUBLIC_IP_V6="$PUBLIC_IP"
    else
        PUBLIC_IP_V4="$PUBLIC_IP"
    fi

    if [ -z "$PUBLIC_IP_V4" ] && [ -z "$PUBLIC_IP_V6" ]; then
        print_error "无法获取公网 IP（检测失败且未填写）"
        exit 1
    fi
    if [[ "$PUBLIC_IP" =~ : ]]; then
        link_ip="[$PUBLIC_IP]"
    else
        link_ip="$PUBLIC_IP"
    fi

    # 4. UUID + 路径
    UUID=$(cat /proc/sys/kernel/random/uuid)
    next=$(get_next_index)
    index="$next"

    # 路径默认随机, 避免与其他协议/节点路径冲突 (nginx 按路径路由)
    default_path=$(random_path)
    if [[ "$VLESS_TRANSPORT" = "xhttp" ]]; then
        XHTTP_PATH=$(safe_read "请输入 XHTTP 路径 (带尾斜杠)" "$default_path")
        XHTTP_PATH=$(clean_input "$XHTTP_PATH")
        [[ "$XHTTP_PATH" != /* ]] && XHTTP_PATH="/$XHTTP_PATH"
        [[ "$XHTTP_PATH" != */ ]] && XHTTP_PATH="$XHTTP_PATH/"
        XHTTP_MODE="auto"
        WS_PATH=""
        print_info "XHTTP 路径: $XHTTP_PATH (mode: auto)"
    else
        WS_PATH=$(safe_read "请输入 WS 路径" "$default_path")
        WS_PATH=$(clean_input "$WS_PATH")
        [[ "$WS_PATH" != /* ]] && WS_PATH="/$WS_PATH"
        XHTTP_PATH=""
        print_info "WS 路径: $WS_PATH"
    fi

    # 5. ML-KEM PQ 加密 (可选)
    SERVER_DEC="none"
    CLIENT_ENC=""
    if $MLKEM_ENABLED; then
        if ! generate_mlkem; then
            print_warn "ML-KEM 生成失败, 降级为无加密"
            SERVER_DEC="none"
            CLIENT_ENC=""
        fi
    else
        print_info "ML-KEM 已关闭 (decryption: none, 兼容所有 vless 客户端)"
    fi

    # 6. 证书
    ask_cert

    # 6.5 接入域名确认 (v2 fix: 在选定证书之后询问, 持久化 _serverName)
    printf "请输入访问域名 (客户端 server/sni 使用, 默认: %s): " "$CERT_DOMAIN" >&2
    read -r front_domain
    front_domain=$(clean_input "$front_domain" | tr '[:upper:]' '[:lower:]')
    FRONT_DOMAIN=${front_domain:-$CERT_DOMAIN}
    [[ -z "$FRONT_DOMAIN" ]] && FRONT_DOMAIN=$(extract_cert_domain "$CERT_FILE")
    CERT_DOMAIN="$FRONT_DOMAIN"

    # 7. ECH
    ECH_SERVER_KEYS=""
    ECH_CONFIG_LIST=""
    if [[ "$ECH_MODE" = "direct" ]]; then
        if ! generate_ech "$CERT_DOMAIN"; then
            print_warn "ECH 生成失败, 继续但不启用服务端 ECH"
        fi
    else
        # CDN-ECH: Cloudflare 边缘处理, 需 zone 侧已开启 ECH。
        # 这里不再调 Cloudflare API —— ECH 由独立的 CF 管理工具负责。
        # 本脚本只负责生成带 ech= 参数的节点; zone 没开的话表现是
        # "CDN 节点连不上", 而且不会在这里报错, 所以显式提醒一次。
        print_info "CDN-ECH 模式: 请确认 Cloudflare zone 已为 $CERT_DOMAIN 开启 ECH"
        print_info "  (用独立的 Cloudflare 管理工具开启; 本脚本不再调 CF API)"
    fi

    # 7.5 DNS 绑定提示 (不再调 CF API, 只输出需要添加的记录)
    #     橙云 = CDN 代理回源; 灰云 = 直连端口
    if [[ -n "$CERT_DOMAIN" ]] && [[ "$ACCESS_MODE" = "cdn" ]]; then
        echo "  是否将域名 $CERT_DOMAIN 的 DNS 绑定到本机 IP ($PUBLIC_IP)？（y/N）" >&2
        local yn=""
        read -r yn
        case "$(clean_input "$yn")" in
            y|Y)
                local yn2=""
                local proxy_flag="on"
                # 本脚本不再调 Cloudflare API, 只把需要做的事写清楚。
                # 橙云/灰云填错的表现是"CDN 节点连不上", 没有任何报错,
                # 所以这里把两条记录和含义都列出来。
                printf "  代理模式: 1) 橙云 (CDN, 推荐, 默认)  2) 灰云 (直连): " >&2
                read -r yn2
                case "$(clean_input "$yn2")" in
                    2) proxy_flag="off" ;;
                esac
                print_ok "请在 Cloudflare 管理工具里添加以下记录:"
                print_ok "  A     $CERT_DOMAIN  ->  $PUBLIC_IP"
                print_ok "  AAAA  $CERT_DOMAIN  ->  $PUBLIC_IP   (本机有 IPv6 时)"
                if [[ "$proxy_flag" == "on" ]]; then
                    print_ok "  代理状态: 橙云 (CDN 回源)"
                else
                    print_ok "  代理状态: 灰云 (直连, 不走 CDN)"
                fi
                print_info "加完后确认 DNS 已生效再继续"
                ;;
        esac
    fi

    # 8. 监听地址
    LISTEN_ADDR="0.0.0.0"
    [[ "$ACCESS_MODE" = "nginx" ]] && LISTEN_ADDR="127.0.0.1"

    # 9. 写入服务端 json (独立文件, include 合并)
    file="$CONF_DIR/$PROTO-$next.json"
    tag_name="${PROTO}${next}"

    if [[ "$VLESS_TRANSPORT" = "xhttp" ]]; then
cat <<EOF > "$file"
{
  "inbounds": [
    {
      "listen": "$LISTEN_ADDR",
      "port": $VLESS_PORT,
      "tag": "$tag_name",
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "$UUID"
          }
        ],
        "decryption": "$SERVER_DEC"
      },
      "streamSettings": {
        "network": "xhttp",
        "security": "tls",
        "tlsSettings": {
          "certificates": [
            {
              "certificateFile": "$CERT_FILE",
              "keyFile": "$KEY_FILE"
            }
          ],
          "minVersion": "1.3",
          "echServerKeys": "$ECH_SERVER_KEYS"
        },
        "xhttpSettings": {
          "path": "$XHTTP_PATH",
          "mode": "$XHTTP_MODE"
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"]
      }
    }
  ]
}
EOF
    else
cat <<EOF > "$file"
{
  "inbounds": [
    {
      "listen": "$LISTEN_ADDR",
      "port": $VLESS_PORT,
      "tag": "$tag_name",
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "$UUID"
          }
        ],
        "decryption": "$SERVER_DEC"
      },
      "streamSettings": {
        "network": "ws",
        "security": "tls",
        "tlsSettings": {
          "certificates": [
            {
              "certificateFile": "$CERT_FILE",
              "keyFile": "$KEY_FILE"
            }
          ],
          "minVersion": "1.3",
          "echServerKeys": "$ECH_SERVER_KEYS"
        },
        "wsSettings": {
          "path": "$WS_PATH"
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"]
      }
    }
  ]
}
EOF
    fi

    # 清除空 echServerKeys (CDN-ECH 模式) + 持久化客户端 ML-KEM encryption (重建用)
    python3 - "$file" "$CLIENT_ENC" "$CERT_DOMAIN" <<'PY'
import json, sys
p, enc, srv = sys.argv[1], sys.argv[2], sys.argv[3]
d = json.load(open(p))
ts = d["inbounds"][0]["streamSettings"]["tlsSettings"]
# 仅清除空值 (CDN-ECH 模式); direct-ECH 模式的 echServerKeys 必须保留
if not ts.get("echServerKeys"):
    ts.pop("echServerKeys", None)
if enc:
    d["_clientEncryption"] = enc
elif "_clientEncryption" in d:
    del d["_clientEncryption"]
if "_serverName" not in d:
    d["_serverName"] = srv
json.dump(d, open(p, "w"), indent=2)
PY

    # 10. 确保 include 存在
    ensure_include

    # 11. 渲染客户端 + nginx
    render_client
    render_nginx_conf

    
    # ---- 12. 补发布: 分享元数据 + (CDN 档位) nginx ----
    #
    # ★ 这个脚本是自己拿 heredoc 拼片段的, 所以一直**绕过了** plan()/
    #   apply_plan()。后果是建出来的节点:
    #     · 没有分享元数据 → **没有分享链接、不进订阅**
    #     · 没有 nginx 段  → CDN 档位下回源直接 502, 而面板上一片正常
    # 这里在写完片段之后补上这一步, 让菜单 6 出来的节点和新预置
    # 体系的节点**待遇一致**。不动它建节点的逻辑 —— 那是它自己的交互流程,
    # 重写风险大得多。
    _ad="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)/lib/deploy.py"
    if [[ -r "$_ad" ]]; then
        if ! python3 "$_ad" --adopt ""$file"" --domain ""$FRONT_DOMAIN"" >&2; then
            print_warn "  分享元数据没补上 —— 这个节点暂时没有分享链接"
            print_warn "  面板的其它功能正常; 需要链接时用菜单 13 (预置档位) 重建一个"
        fi
    else
        print_warn "  找不到 lib/deploy.py, 跳过补发布 (本节点无分享链接)"
    fi

print_ok "VLESS 配置生成成功"
    echo -e "编号: $next\n传输: $VLESS_TRANSPORT\n接入: $ACCESS_MODE\nECH: $ECH_MODE\n监听: $LISTEN_ADDR:$VLESS_PORT\nUUID: $UUID\nTag: $tag_name" >&2
    if [[ "$VLESS_TRANSPORT" = "xhttp" ]]; then
        echo "XHTTP 路径: $XHTTP_PATH (mode: $XHTTP_MODE)" >&2
    else
        echo "WS 路径: $WS_PATH" >&2
    fi
    echo >&2

    # 12. 提示重启
    print_warn "请重启 xrayls 使配置生效: systemctl restart xrayls"
}

# ================================
# 确保 config.json 含 include 指向 conf 目录
# ================================
ensure_include() {
    python3 - "$MAIN_CONF" "$CONF_DIR" <<'PY'
import json, sys, os
p, cdir = sys.argv[1], sys.argv[2]
pattern = os.path.join(cdir, "vless-xhttp-*.json")
d = {}
if os.path.isfile(p):
    try:
        d = json.load(open(p))
    except Exception:
        d = {}
    if not isinstance(d, dict):
        d = {}
else:
    # 主配置不存在 (新服务器首次部署): 创建最小骨架, 避免 FileNotFoundError
    d = {"log": {"loglevel": "warning"}, "inbounds": [], "outbounds": [], "include": [pattern]}
    print(f"[OK] 主配置不存在, 已创建最小骨架: {p}")
inc = d.get("include", [])
if isinstance(inc, str):
    inc = [inc]
if pattern not in inc:
    inc.append(pattern)
    d["include"] = inc
json.dump(d, open(p, "w"), indent=2)
print(f"[OK] include 已确保: {pattern}")
PY
}

# ================================
# v2 fix: 从证书提取真实域名 (openssl 解析 SAN/CN, 不再依赖文件名!)
# ================================
extract_cert_domain() {
    local crt="$1"
    if [[ -z "$crt" ]]; then echo ""; return 0; fi
    x_cert_domain "$crt"
}

# ================================
# 渲染客户端 YAML + 分享链接
# ================================
render_client() {
    local num2="${index:-$num2}"
    OUT_FILE="$OUT_DIR/${PROTO}_client-$num2.yaml"
    SHARE_FILE="$OUT_DIR/${PROTO}_share-$num2.txt"

    # 客户端连接目标。**必须同时看接入方式与 ECH 模式** —— 只看 ECH 模式
    # 曾经产出过三条死链 (生产 vless-xhttp-01/02/03):
    #
    #   当时是"cdn 直连 + direct-ECH", 链接写成 `公网IP:节点端口` (25333);
    #   后来节点改成 nginx 档 (只绑 127.0.0.1, 端口也换了 45630), 而这里
    #   重算出来的仍然是 `公网IP:节点端口` —— 那个地址外部没人听。
    #   nginx 档的对外入口是 **nginx 的域名:443**, 不是 Xray 自己的端口。
    #
    #   direct-ECH 还有个前提: 它要求客户端"直连 Xray 端口"才能验 pin 的
    #   ECHConfig。绑了回环就不可能直连 —— 这时 direct-ECH 与 nginx 档互斥,
    #   必须显式说出来, 而不是生成一条必然连不上的链接。
    CLIENT_SNI="$CERT_DOMAIN"
    if [[ "$ACCESS_MODE" = "nginx" ]]; then
        LINK_HOST="$CERT_DOMAIN"
        # nginx 前端的端口: 环境变量 NPORT > install_info.env 里的 NPORT > 443。
        # 不能写死 443 —— nginx 换了端口就又会生成一条连不上的链接,
        # 而这次修的就是同一类问题 (链接里的端口与真实入口不符)。
        LINK_PORT="${NPORT:-}"
        if [[ -z "$LINK_PORT" && -r "$XRAY_BASE/install_info.env" ]]; then
            LINK_PORT=$(sed -n 's/^NPORT=["'"'"']*\([0-9]\{1,5\}\)["'"'"']*.*/\1/p' \
                        "$XRAY_BASE/install_info.env" | tail -1)
        fi
        LINK_PORT="${LINK_PORT:-443}"
        if [[ "$ECH_MODE" = "direct" ]]; then
            print_warn "接入=nginx(只绑 127.0.0.1) 与 direct-ECH 互斥: direct-ECH 要求客户端直连 Xray 端口,"
            print_warn "  而回环端口外部不可达。链接按 nginx 入口生成(域名:${LINK_PORT}), ECH 请改用 cdn 模式。"
        fi
    elif [[ "$ECH_MODE" = "direct" ]]; then
        # direct ECH = 必须直连 xray 端口 (TLS 终止于 xray), 否则 pin 的 ECHConfig 会被 CF 拒绝
        # 优先 IPv4, 无则 IPv6 (IPv6 加方括号)
        if [[ -n "$PUBLIC_IP_V4" ]]; then
            LINK_HOST="$PUBLIC_IP_V4"
        elif [[ -n "$PUBLIC_IP_V6" ]]; then
            LINK_HOST="[$PUBLIC_IP_V6]"
        else
            LINK_HOST="$CERT_DOMAIN"
        fi
        LINK_PORT="$VLESS_PORT"
    else
        # CDN-ECH = 连 CDN:443, 自动发现
        LINK_HOST="$CERT_DOMAIN"
        LINK_PORT="443"
    fi

    local ech_block=""
    local ech_comment=""
    if [[ "$ECH_MODE" = "direct" ]]; then
        # 目标客户端为 mihomo: ech-opts.config 填入标准 ECHConfigList (跨核心通用)
        # 若使用 Xray/v2ray 客户端, 请改用同值的 echConfigList 字段
        ech_comment="# ECH: 直连 Xray ECH (pin 标准 ECHConfigList). 直连服务器端口, TLS 终止于 Xray"
        ech_block="    ech-opts:
      enable: true
      config: $ECH_CONFIG_LIST"
    else
        ech_comment="# ECH: Cloudflare 边缘处理 (CDN-ECH), 客户端自动 HTTPS 发现"
        ech_block="    ech-opts:
      enable: true"
    fi

    if [[ "$VLESS_TRANSPORT" = "xhttp" ]]; then
        network_block="    network: xhttp
    xhttp-opts:
      mode: $XHTTP_MODE
      path: $XHTTP_PATH"
        linktype="type=xhttp&mode=$XHTTP_MODE&path=$XHTTP_PATH"
        mux_comment="# 不要开 smux / mux.cool：XHTTP 自带多路复用，官方明确不建议两者同开
# （实测同机同配置只差 mux：关 204 / 开 000）。"
    else
        network_block="    network: ws
    ws-opts:
      path: $WS_PATH
      headers:
        Host: $CERT_DOMAIN"
        linktype="type=ws&path=$WS_PATH&host=$CERT_DOMAIN"
        mux_comment="# 本节点未声明 mux：Xray 出站默认不开 mux.cool；确有需要再自行开启。"
    fi

    # ---- 客户端证书校验策略 (mihomo YAML / xray JSON 共用同一份判断) ----
    #
    # ★ 这里原来是一句无条件的 `skip-cert-verify: true` (审计 HIGH): 哪怕
    #   证书是 Let's Encrypt 签的、TLS 由 Cloudflare 边缘终结的, 也把校验
    #   关掉 —— 等于主动放弃中间人防护, 而正常校验本来就能过。
    #   正确判据与 xray 客户端那份**完全一样**, 就是 conf/lib/cert.sh 的
    #   x_cert_client_pin: 只有"TLS 终止于本节点 且 证书不是公网 CA 签的"
    #   才需要钉扎; 其余一律正常校验。
    #
    #   mihomo 侧钉扎的字段是 `fingerprint`(证书 DER 的 hex sha256,
    #   component/ca/fingerprint.go), 不是 `certificate`(那是 mTLS 客户端证书)。
    #   只有"自签但算不出 pin"才退到 skip-cert-verify, 并且必须说出来。
    local CLIENT_PIN_FIELD=""
    local _pin_here=0
    [[ "${ACCESS_MODE:-}" != "nginx" && "${ECH_MODE:-}" != "cdn" ]] && _pin_here=1
    local _pin_hex
    _pin_hex=$(x_cert_client_pin "$CERT_FILE" "$_pin_here" "${XRAY_PIN_CERT:-0}")
    local mihomo_tls_block=""
    if [[ -n "$_pin_hex" ]]; then
        CLIENT_PIN_FIELD=",
          \"pinnedPeerCertSha256\": \"$_pin_hex\""
        mihomo_tls_block="    fingerprint: $_pin_hex"
        print_info "客户端 pin 证书 SHA256: ${_pin_hex:0:16}..."
    elif [[ "$_pin_here" == "1" && -n "$CERT_FILE" ]] && ! x_cert_trusted "$CERT_FILE"; then
        mihomo_tls_block="    skip-cert-verify: true"
        print_warn "自签证书但算不出 pin —— mihomo 侧退到 skip-cert-verify: true (不推荐)"
    elif [[ -n "$CERT_FILE" ]]; then
        print_info "客户端不写 pin: 证书由公网 CA 签发, 或 TLS 不由本节点终结 (正常校验即可)"
    fi

    cat > "$OUT_FILE" <<EOF
# $PROTO_NAME #$num2 ($VLESS_TRANSPORT, $ECH_MODE)
$mux_comment
$ech_comment
proxies:
  - name: $PROTO-$num2
    type: vless
    server: $LINK_HOST
    port: $LINK_PORT
    uuid: $UUID
    encryption: ${CLIENT_ENC:-none}
    udp: true
    tls: true
    sni: $CLIENT_SNI
$mihomo_tls_block
$network_block
EOF

    if [[ -n "$ech_block" ]]; then
        printf "%b\n" "$ech_block" >> "$OUT_FILE"
    fi

    # =========================================================
    # Xray 客户端 JSON 输出 (out/${PROTO}_client-${num2}.json)
    # 目标: Xray/v2ray 内核客户端可用
    #   CDN-ECH: tlsSettings.echConfigList 自动注入 Cloudflare 发布的 ECHConfigList
    #            (dig 域名 HTTPS 记录 ech= ; 失败则回退 "cloudflare-ech.com+DoH" DNS 查询串)
    #            → 外层 SNI=cloudflare-ech.com, 真实域名隐藏 (抓包验证)
    #   direct-ECH: 用源站自生成 ECH_CONFIG_LIST (xray tls ech 输出)
    # =========================================================
    local xray_out="$OUT_DIR/${PROTO}_client-$num2.json"
    local xray_ech=""
    if [[ "$ECH_MODE" = "cdn" ]]; then
        # 取 Cloudflare 发布的 ECHConfigList (dig HTTPS 记录 ech=), 完整保留尾 = 填充
        xray_ech=$(dig +short "$CERT_DOMAIN" HTTPS @1.1.1.1 2>/dev/null \
            | grep -oE 'ech=[^ ]*' | head -1 | sed 's/^ech=//' | tr -d ' \t')
        if [[ -n "$xray_ech" ]]; then
            print_info "CDN-ECH: 自动获取 Cloudflare ECHConfigList (${#xray_ech} 字符)"
        else
            print_warn "CDN-ECH: dig HTTPS 记录未获取到 ech=, 回退 DNS 查询串 (cloudflare-ech.com+DoH)"
            xray_ech="cloudflare-ech.com+https://dns.alidns.com/dns-query"
        fi
    elif [[ "$ECH_MODE" = "direct" && -n "$ECH_CONFIG_LIST" ]]; then
        xray_ech="$ECH_CONFIG_LIST"
    fi

    # Bug: xrayls 26.3.27 要求 VLESS users 必含 encryption 字段 (无 ML-KEM 时须为 none, 否则拒启)
    local xray_enc_conf=", \"encryption\": \"${CLIENT_ENC:-none}\""

    # ★ 自签证书的 pin / xray JSON 的 CLIENT_PIN_FIELD 已在**写 YAML 之前**
    #   算好 (mihomo 那段也要用同一份判断, 见上面的 mihomo_tls_block)。
    #   这里不再重复计算 —— 重复算一份就一定会有一份漂移。

    if [[ "$VLESS_TRANSPORT" = "xhttp" ]]; then
        xray_net_conf="\"xhttpSettings\": {
              \"path\": \"$XHTTP_PATH\",
              \"mode\": \"$XHTTP_MODE\"
            }"
        xray_linktype="xhttp"
        # ★ XHTTP 必须**显式**声明 `mux: false`。
        #
        #   官方文档明确"使用 XHTTP 时不要启用 mux.cool"（XHTTP 自带
        #   xhttpSettings.extra.xmux 多路复用）。而客户端那边曾经**默认**给
        #   每个出站开 mux.cool —— 于是"服务端生成的这条节点"到了客户端就变成
        #   "XHTTP + mux.cool 同开"，实测（CC 回环，同机同配置只差 mux）
        #   mux 关 204 / mux 开 000：链接导入正常，永远连不上。
        #
        #   不能靠"客户端自己知道别开"：这个字段是**节点**对客户端的声明，
        #   服务端生成的节点就得把话说清楚（v2rayN / sing-box / 各家客户端
        #   对 mux 的默认值并不一致）。Xray 出站的 mux 默认是关，写 false
        #   与不写在本内核上等价，写出来是为了让别的客户端也照做。
        xray_mux_conf=",
      \"mux\": { \"enabled\": false }"
    else
        xray_net_conf="\"wsSettings\": {
              \"path\": \"$WS_PATH\",
              \"headers\": {
                \"Host\": \"$CERT_DOMAIN\"
              }
            }"
        xray_linktype="ws"
        xray_mux_conf=""
    fi

    cat > "$xray_out" <<EOF
{
  "log": { "loglevel": "debug" },
  "inbounds": [
    {
      "listen": "127.0.0.1",
      "port": $XRAY_CLIENT_SOCKS_PORT,
      "protocol": "socks",
      "settings": { "auth": "noauth", "udp": true },
      "tag": "socks-in"
    }
  ],
  "outbounds": [
    {
      "protocol": "vless",
      "settings": {
        "vnext": [
          {
            "address": "$LINK_HOST",
            "port": $LINK_PORT,
            "users": [
              { "id": "$UUID"$xray_enc_conf }
            ]
          }
        ]
      },
      "streamSettings": {
        "network": "$xray_linktype",
        "security": "tls",
        "tlsSettings": {
          "serverName": "$CLIENT_SNI",
          "minVersion": "1.3",
          "echConfigList": "$xray_ech",
          "encryptedClientHelloEnabled": true$CLIENT_PIN_FIELD
        },
        $xray_net_conf
      }$xray_mux_conf
    }
  ]
}
EOF
    # socks 端口自动递增, 避免与已有冲突
    XRAY_CLIENT_SOCKS_PORT=$((XRAY_CLIENT_SOCKS_PORT + 1))
    print_ok "客户端 JSON (xray): $xray_out"

    # 分享链接 ech= 参数: cdn 用 DNS 查询形式, direct 用 pin 的 ECHConfigList
    local ech_param=""
    if [[ "$ECH_MODE" = "direct" && -n "$ECH_CONFIG_LIST" ]]; then
        ech_param="&ech=$(urlencode "$ECH_CONFIG_LIST")"
    elif [[ "$ECH_MODE" = "cdn" ]]; then
        ech_param="&ech=$(urlencode "cloudflare-ech.com+https://dns.alidns.com/dns-query")"
    fi
    # ★ 链接必须带 mode (审计 XHTTP-06): 以前这里是从零拼的查询串, 上面那个
    #   已经拼好的 $linktype 从来没被用过 —— 于是链接里没有 mode, 客户端一律
    #   退回 auto。而本仓库的载荷↔产物一致性闸门把 mode 当关键字段之后,
    #   "产物有 mode、链接没有"会直接拒发。xhttp 还补 host 与 alpn=h2
    #   (NekoBox/v2rayN 某些版本会丢 ALPN / HTTP Host)。
    local link_qs
    if [[ "$VLESS_TRANSPORT" = "xhttp" ]]; then
        link_qs="encryption=${CLIENT_ENC:-none}&security=tls&sni=${CLIENT_SNI}&type=xhttp&path=${XHTTP_PATH}&mode=${XHTTP_MODE}&host=${CERT_DOMAIN}&alpn=h2"
    else
        link_qs="encryption=${CLIENT_ENC:-none}&security=tls&sni=${CLIENT_SNI}&type=ws&path=${WS_PATH}&host=${CERT_DOMAIN}"
    fi
    echo "vless://${UUID}@${LINK_HOST}:${LINK_PORT}?${link_qs}${ech_param}#${PROTO}-${num2}" > "$SHARE_FILE"

    print_ok "客户端 YAML: $OUT_FILE"
    print_ok "分享链接: $SHARE_FILE"
}

# ================================
# 重建所有客户端文件 (适配 conflicts)
# ================================
rebuild_client() {
    print_title "重建客户端文件"

    local f num2
    shopt -s nullglob
    for f in "$CONF_DIR"/$PROTO-*.json; do
        [[ -f "$f" ]] || continue
        num2=$(basename "$f" .json | sed "s/^$PROTO-//")
        rebuild_one "$num2"
    done
}

rebuild_one() {
    local num2="$1"
    local file="$CONF_DIR/$PROTO-$num2.json"

    [[ -f "$file" ]] || return 0

    VLESS_PORT=$(jq -r '.inbounds[0].port' "$file")
    UUID=$(jq -r '.inbounds[0].settings.clients[0].id' "$file")
    VLESS_TRANSPORT=$(jq -r '.inbounds[0].streamSettings.network' "$file")
    CERT_FILE=$(jq -r '.inbounds[0].streamSettings.tlsSettings.certificates[0].certificateFile' "$file")
    KEY_FILE=$(jq -r '.inbounds[0].streamSettings.tlsSettings.certificates[0].keyFile' "$file")
    CERT_DOMAIN=$(extract_cert_domain "$CERT_FILE")
    sn=$(jq -r '._serverName // ""' "$file" 2>/dev/null)
    [[ -n "$sn" && "$sn" != "null" ]] && CERT_DOMAIN="$sn"
    CLIENT_ENC=$(grep -oP '"decryption"\s*:\s*"\K[^"]+' "$file" | head -1)
    CLIENT_ENC=""
    ECH_SERVER_KEYS=$(jq -r '.inbounds[0].streamSettings.tlsSettings.echServerKeys // ""' "$file")

    if [[ "$VLESS_TRANSPORT" = "xhttp" ]]; then
        XHTTP_PATH=$(jq -r '.inbounds[0].streamSettings.xhttpSettings.path' "$file")
        XHTTP_MODE=$(jq -r '.inbounds[0].streamSettings.xhttpSettings.mode // "auto"' "$file")
    else
        WS_PATH=$(jq -r '.inbounds[0].streamSettings.wsSettings.path' "$file")
    fi

    ECH_MODE="cdn"
    [[ -n "$ECH_SERVER_KEYS" ]] && ECH_MODE="direct"

    # 接入方式**从片段本身的监听地址推**，不靠"上次生成时选的是什么"。
    #
    # ★ 这条是 vless-xhttp-01/02/03 三条死链的直接教训: 片段是绑 127.0.0.1 的
    #   (nginx 档), 而 out/ 下的客户端文件是"上一次以 cdn 档生成"留下的 ——
    #   链接里写着 `公网IP:25333`, 片段却只在 127.0.0.1:45630 上听。
    #   重建时若还按旧状态猜, 就会再造一条同样连不上的链接。
    #   listen 是片段里的**事实**, 只有它能决定对外入口该写什么。
    case "$(jq -r '.inbounds[0].listen // ""' "$file")" in
        127.0.0.1|::1|localhost) ACCESS_MODE="nginx" ;;
        *)                       ACCESS_MODE="cdn" ;;
    esac

    ECH_CONFIG_LIST=""
    if [[ "$ECH_MODE" = "direct" ]]; then
        # 从 server keys 还原 ECHConfigList
        ECH_CONFIG_LIST=$("$XRAYLS_BIN" tls ech -i "$ECH_SERVER_KEYS" 2>/dev/null | grep -A1 "ECH config list:" | tail -1 | tr -d ' ')
    fi

    # ML-KEM: 客户端 encryption 从 json 的 _clientEncryption 字段读 (生成时保存)
    CLIENT_ENC=$(jq -r '._clientEncryption // ""' "$file")
    [[ -n "$CLIENT_ENC" ]] && print_info "ML-KEM 客户端串已恢复" || print_info "无 ML-KEM (decryption none)"

    index="$num2"
    render_client
    render_nginx_conf
}

# ================================
# 删除配置
# ================================
delete_config() {
    list_configs

    printf "请输入要删除的编号: " >&2
    read num
    num=$(clean_input "$num")
    num_fmt=$(printf "%02d" "$num")

    file="$CONF_DIR/$PROTO-$num_fmt.json"

    if [[ -f "$file" ]]; then
        rm -f "$file"
        rm -f "$OUT_DIR/${PROTO}_client-$num_fmt.yaml" "$OUT_DIR/${PROTO}_share-$num_fmt.txt" "$OUT_DIR/${PROTO}_nginx-$num_fmt.conf" 2>/dev/null
        print_ok "已删除编号 $num_fmt 的 ${PROTO_NAME} 配置"
        print_warn "请重启 xrayls: systemctl restart xrayls"
    else
        print_error "编号 $num_fmt 不存在"
    fi
}

# ================================
# 查看 Nginx 转发配置
# ================================
view_nginx_conf() {
    print_title "Nginx 转发配置"

    local found=false
    local f
    for f in "$OUT_DIR"/${PROTO}_nginx-*.conf; do
        [[ -f "$f" ]] || continue
        found=true
        echo -e "\n${CYAN}===== $(basename "$f") =====${RESET}" >&2
        cat "$f" >&2
    done

    if ! $found; then
        print_warn "暂无生成的 Nginx 配置片段 (请先新增配置)"
    fi
    echo -e "\n${YELLOW}提示: 将片段放入 nginx conf.d 里站点配置的 server{} 块中即可${RESET}" >&2
}

# ================================
# 主菜单
# ================================
config_menu() {
    while true; do
        print_title "${PROTO_NAME} 配置管理"

        echo "1) 查看所有配置" >&2
        echo "2) 新增配置" >&2
        echo "3) 删除配置" >&2
        echo "4) 重建客户端文件" >&2
        echo "5) 查看 Nginx 转发配置" >&2
        echo "6) 校验配置并重启 xrayls" >&2
        echo "0) 退出" >&2

        printf "请选择: " >&2
        # ★ stdin 关闭时必须退出, 否则菜单空转。
        #
        #   read 在 EOF 上返回非 0 **且不修改** $c —— 于是 case 落到 *) 打印
        #   "无效选项", 回到循环顶再读一次, 读到的还是一样, 永远出不去。
        #   stdin 关闭是常态: `</dev/null`、Ctrl-D、管道/here-doc 喂完、
        #   cron/CI 里非交互跑。实测修前:
        #     timeout 10 bash conf/vlessxhttpecn.sh </dev/null → rc=124,
        #     10 秒内刷了 662 行菜单。
        #   EOF 等同"用户退出", 干净返回 (本行在 config_menu 函数内, 所以用
        #   return 0 而不是 exit 0; 返回后脚本自然结束, 不留半截状态)。
        read c || return 0
        c=$(clean_input "$c")

        case $c in
            1)
                list_configs
            ;;
            2)
                add_config
            ;;
            3)
                delete_config
            ;;
            4)
                rebuild_client
            ;;
            5)
                view_nginx_conf
            ;;
            6)
                if "$XRAYLS_BIN" run -test -config "$MAIN_CONF" >/dev/null 2>&1; then
                    print_ok "配置校验通过"
                    systemctl restart xrayls
                    sleep 1
                    print_ok "xrayls 已重启"
                else
                    print_error "配置校验失败:"
                    "$XRAYLS_BIN" run -test -config "$MAIN_CONF" 2>&1 | tail -5 >&2
                fi
            ;;
            0)
                return
            ;;
            *)
                print_error "无效选项"
            ;;
        esac

        printf "按回车继续..." >&2
        # 同上: 这一处 EOF 也会空转 —— 回到循环顶后由 read c 兜住, 但直接
        # 在这里退出语义更清楚: 没人在敲键盘了, 收工。
        read || return 0
    done
}
config_menu
