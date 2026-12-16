#!/usr/bin/env bash
# =============================================================
# mknode.sh — 用预置创建节点 (Xray 内核版)
#
# 为什么有这一条路径:
#   现有 7 个协议脚本各自问一堆参数, 每个都默认"最高配置"。但"最高配置"
#   不一定对当前场景 —— 要走 Cloudflare 就得用 WS, 局域网内用 SS+none 就
#   够了, 为此去读某个脚本的源码找参数名不现实。
#
#   这里反过来: 先挑一个预置 (传输 + 加密 + 为什么选它), 再问最少的问题。
#
# 落地三样产物, 且保证互相指向正确 —— 由 conf/lib/deploy.py 保证:
#   conf/<tag>.json        Xray 真正加载的
#   分享元数据             对外地址/端口/公钥
#   nginx 站点 (nginx 档)  让 CDN 回源打到正确的端口
# =============================================================

_MK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"

# 本脚本可能经 curl 执行 (临时文件, 同目录没有 lib/), 所以逐个按需取。
_mk_lib() {
    local name="$1" dest
    dest="$(mktemp -t "${name}.XXXXXX")"
    if ! curl -fsSL "${XRAY_RAW:-https://github.com/mi1314cat/xray--core/raw/refs/heads/main}/conf/lib/$name" \
         -o "$dest"; then
        printf '\033[31m[错误] 获取 %s 失败\033[0m\n' "$name" >&2
        rm -f "$dest"
        return 1
    fi
    printf '%s' "$dest"
}

# 找面板自己的内核二进制。后量子那三个子命令 (vlessenc / mlkem768 / mldsa65)
# 要用它来生成密钥对, 所以找不到可执行文件时要**说清楚为什么降级**,
# 而不是让用户以为"最高配置档"已经生效了。
_mk_xray_bin() {
    local c
    for c in "${XRAY_BIN:-}" \
             "$CONF_DIR/../xrayls" \
             "$XRAY_BASE/xrayls" \
             "$XRAY_BASE/bin/xray" \
             /usr/local/bin/xray \
             /usr/bin/xray; do
        [[ -n "$c" && -x "$c" ]] && { printf '%s' "$c"; return 0; }
    done
    return 1
}

# ============================================================ REALITY 密钥对
#
# ★ 为什么改成自动生成 (PCC「非交互建节点」的硬要求):
#   原来 mk_run 在这一步要用户把 `xray x25519` 的两行输出**手抄**进终端
#   (旧 :883-886)。手抄一个字符就是"配置校验通过、握手永远失败"的节点 ——
#   而屏幕上一切正常。内核自己就在手边, 没理由让人抄。
#   实现照 batch.sh:875-905 (含 26.x 把公钥打成 "Password (PublicKey):" 的兼容)。
#
# 取值顺序:
#   1) 调用方显式给 (--reality-key/--reality-pub → MK_ARG_RKEY/MK_ARG_RPUB,
#      或 MK_REALITY_PRIVATE_KEY/PUBLIC_KEY, 或 batch 用的 X_BATCH_REALITY_*)
#   2) 只给私钥 → 用 `x25519 -i <私钥>` 推公钥 (deploy.py 也是这么干的)
#   3) 内核现生成一对
#   4) 都拿不到 → 返回 1, 由调用点决定是"回退手抄"(交互) 还是报错(非交互)
_mk_reality_pubkey() { # <私钥> -> 公钥
    local pk="${1:-}" _xb
    [[ -n "$pk" ]] || return 1
    _xb=$(_mk_xray_bin) || return 1
    "$_xb" x25519 -i "$pk" 2>/dev/null \
        | awk -F': *' '/^(Password|Public ?[Kk]ey)/{print $2; exit}'
}

_mk_reality_keypair() { # -> stdout "私钥<TAB>公钥"
    local pk pb _xb _kp
    pk="${MK_ARG_RKEY:-${MK_REALITY_PRIVATE_KEY:-${X_BATCH_REALITY_PRIVATE_KEY:-}}}"
    pb="${MK_ARG_RPUB:-${MK_REALITY_PUBLIC_KEY:-${X_BATCH_REALITY_PUBLIC_KEY:-}}}"
    # 私钥既可以是一段密钥, 也可以是一个文件路径 (交互提示一直是这么写的)
    [[ -n "$pk" && -f "$pk" ]] && pk=$(tr -d '\r\n' < "$pk")
    [[ -n "$pb" && -f "$pb" ]] && pb=$(tr -d '\r\n' < "$pb")
    if [[ -n "$pk" && -z "$pb" ]]; then
        pb=$(_mk_reality_pubkey "$pk") || pb=""
    fi
    if [[ -n "$pk" && -n "$pb" ]]; then
        printf '%s\t%s' "$pk" "$pb"; return 0
    fi
    _xb=$(_mk_xray_bin) || return 1
    _kp=$("$_xb" x25519 2>/dev/null || true)
    # 不用 `| head -1`: 管道里 head 会让产出方吃 SIGPIPE
    pk=$(printf '%s\n' "$_kp" | awk -F': *' '/^Private ?[Kk]ey:/{print $2; exit}')
    pb=$(printf '%s\n' "$_kp" | awk -F': *' '/^(Password|Public ?[Kk]ey)/{print $2; exit}')
    # 只收 base64url 且长度够的 —— 免得把 "not supported" 之类的提示当密钥
    [[ "$pk" =~ ^[A-Za-z0-9_-]{40,}$ ]] || return 1
    [[ "$pb" =~ ^[A-Za-z0-9_-]{40,}$ ]] || return 1
    printf '%s\t%s' "$pk" "$pb"
}

_mk_source() {
    local name="$1" f
    if [[ -r "$_MK_DIR/lib/$name" ]]; then
        source "$_MK_DIR/lib/$name"
        return 0
    fi
    f="$(_mk_lib "$name")" || return 1
    source "$f"
    _MK_TMP+=("$f")
}
_MK_TMP=()

# ============================================================ REALITY 伪装域名
#
# ★ 为什么这一条必须有 (审计 X-01, CRITICAL):
#   预置向导以前**只在 sec==tls 时**问域名/证书, REALITY 档什么都不问,
#   于是 node_build 写出 `"target": ""` —— 那不是"回退到 :443", 是内核硬错误:
#       please fill in a valid value for "target"
#   而片段属于**共享 confdir** (`xrayls -confdir conf/`): 一个坏片段会让内核
#   一个 inbound 都起不来, 整机节点全灭。
#
# ★ 伪装域名**不自造域名池**: 项目本来就有专职维护脚本 domains.sh
#   (https://github.com/mi1314cat/One-click-script/raw/refs/heads/main/domains.sh),
#   它现场探测 TLS1.3+h2 候选、把优选结果持久化成 dest_server。菜单 7 的
#   Reality.sh 一直是这么做的 (prepare_env → domains.sh)。这里复用同一套:
#     1. 显式给: MK_REALITY_DEST / MK_REALITY_SNI / X_BATCH_REALITY_SNI
#     2. 读取 domains.sh 已经持久化的 dest_server (install_info.env / catmi.env)
#     3. 现跑 domains.sh (离线时跳过, 不阻断)
#     4. 仍为空 → 交互问一次; 非交互**直接报错**, 绝不落空 target
_mk_env_dest() {
    local f d=""
    for f in "$XRAY_BASE/install_info.env" /root/catmi/catmi.env; do
        [[ -r "$f" ]] || continue
        d=$(sed -n 's/^dest_server=["'"'"']*\?\([^"'"'"']*\)["'"'"']*.*/\1/p' "$f" | tail -1)
        d="${d%%:*}"
        if [[ -n "$d" ]]; then printf '%s' "$d"; return 0; fi
    done
    return 1
}

# ============================================================ 本机对外地址
#
# ★ 与上面的"伪装域名"是两个**语义相反**的字段, 必须分两个函数:
#     dest_server / --dest = 伪装目标 (grafana.com 这类**别人的**站点)
#     link_ip / PUBLIC_IP  = 客户端真正要连的**本机**地址
#   以前 mknode 只把 dest 交给 deploy.py, 而没有把本机地址交出去 —— 于是
#   REALITY 档的分享元数据里 host 落成了伪装域名, 客户端全部连到
#   grafana.com (端到端报告 §7 F-4)。所以这里单独探一个地址传下去。
_mk_env_addr() {
    local f k v
    for f in "$XRAY_BASE/install_info.env" /root/catmi/catmi.env; do
        [[ -r "$f" ]] || continue
        for k in link_ip PUBLIC_IP; do
            v=$(sed -n "s/^${k}=[\"']*\([^\"'[:space:]]*\).*/\1/p" "$f" | tail -1)
            if [[ -n "$v" ]]; then printf '%s' "$v"; return 0; fi
        done
    done
    return 1
}

# 本机对外地址: 1) XRAY_PUBLIC_IP 显式指定 2) install_info.env 记录的地址
# (交给 addr.sh 做"客户端连得上"自检) 3) 本机网卡 (排除隧道/私网/保留段)。
# 取不到就返回空 —— 由调用方决定"报错还是提示", **绝不**拿伪装域名顶替。
_mk_server_addr() {
    local a="${XRAY_PUBLIC_IP:-}"
    [[ -n "$a" ]] && { printf '%s' "$a"; return 0; }
    local saved
    saved=$(_mk_env_addr 2>/dev/null || true)
    if declare -F x_public_addr >/dev/null 2>&1; then
        # ★ 不吞 addr.sh 的 stderr: 它在 NAT/只找到私网地址时会直接告诉用户
        #   "用 XRAY_PUBLIC_IP 指定" —— 那正是本条缺陷里最该看到的一句话。
        a=$(x_public_addr "" "$saved" || true)
    else
        a="$saved"
    fi
    [[ -n "$a" ]] || return 1
    printf '%s' "$a"
}

_mk_reality_dest() {
    # 优先级: --dest/--sni > --domain (调用方显式给的) > MK_REALITY_* > 本机
    # dest_server > domains.sh > 交互问。argv 永远优先于环境与探测结果。
    local d="${MK_ARG_DEST:-${MK_REALITY_DEST:-${MK_REALITY_SNI:-${X_BATCH_REALITY_SNI:-}}}}"
    d="${d#https://}"; d="${d#http://}"; d="${d%%:*}"
    if [[ -z "$d" && -n "${MK_ARG_DOMAIN:-}" ]]; then
        d="${MK_ARG_DOMAIN#https://}"; d="${d#http://}"; d="${d%%:*}"
    fi
    [[ -z "$d" ]] && d=$(_mk_env_dest 2>/dev/null || true)

    # 非交互**不跑 domains.sh**: 它会 curl 一个远程脚本并最多跑 180 秒。
    # 调用方 (PCC) 有超时预算, 而"建一个节点卡两分钟然后超时"比"明确要求
    # 给 --dest"更难排查。要跑就显式 MK_ALLOW_DOMAINS_SH=1。
    local _allow_domains_sh=1
    if (( MK_NI )) && [[ "${MK_ALLOW_DOMAINS_SH:-0}" != "1" ]]; then
        _allow_domains_sh=0
    fi

    if [[ -z "$d" && "$_allow_domains_sh" == "1" && "${X_DOMAINS_SH_SKIP:-0}" != "1" ]]; then
        _y "  正在检测/更新 REALITY 伪装域名 (domains.sh —— 与菜单 7 的 Reality.sh 同一套)..."
        local _url _tmp
        _url="${X_DOMAINS_SH_URL:-https://github.com/mi1314cat/One-click-script/raw/refs/heads/main/domains.sh}"
        _tmp=$(mktemp -t domains.XXXXXX) || _tmp=""
        if [[ -n "$_tmp" ]] && curl -fsSL --max-time 60 "$_url" -o "$_tmp" 2>/dev/null; then
            timeout 180 bash "$_tmp" >/dev/null 2>&1 \
                || _y "  domains.sh 没跑通, 继续用本地已有的 dest_server"
        else
            _y "  domains.sh 取不到 (离线/网络受限), 继续用本地已有的 dest_server"
        fi
        [[ -n "$_tmp" ]] && rm -f "$_tmp"
        d=$(_mk_env_dest 2>/dev/null || true)
    fi

    if [[ -z "$d" ]]; then
        if [[ "${X_BATCH:-0}" == "1" || ! -t 0 ]] || (( MK_NI )); then
            _e "  REALITY 需要伪装域名 (dest/sni), 但 --dest/--domain、MK_REALITY_DEST、"
            _e "  domains.sh 与 install_info.env 都没给出。"
            _o "    非交互模式不会替你编一个 —— 空 target 会让整机节点起不来。"
            _o "    给法: --dest www.cloudflare.com (或 --domain <域名>)。"
            mk_err "REALITY 需要伪装域名: 给 --dest 或 --domain (空 target 会让整机节点起不来)"
            return 1
        fi
        _y "  REALITY 需要一个伪装域名 (回源/SNI 目标, 必须是真的在跑的 TLS 站点):"
        _o "    客户端握手时借它的证书, 主动探测的人看到的是它, 而不是你的服务器。"
        _o "    实测建议: www.cloudflare.com (握手稳定); golang.org / microsoft.com 已实测不可用。"
        read -rp "  伪装域名: " d || d=""
        d="${d// /}"
        d="${d#https://}"; d="${d#http://}"; d="${d%%:*}"
    fi

    if [[ -z "$d" ]]; then
        _e "  没有伪装域名, 已中止 (没有创建任何文件)"
        return 1
    fi
    if ! [[ "$d" =~ ^[A-Za-z0-9.-]+$ ]]; then
        _e "  伪装域名不合法: $d (只要主机名, 不要端口/路径)"
        return 1
    fi
    printf '%s' "$d"
}

# ================================================================ 证书方案
#
# 照 sing-box-core 的 sb_ask_cert 的形状设计 (学交互与流程, 不抄配置):
#
#     证书方案：
#       1) 扫描本机已有证书 (certbot/acme/nginx; CA 可信)
#       2) 手动输入路径
#       3) 生成自签 (200 天, 客户端经 pin 锁定)
#
# 三条路都通往"能建出节点", 且每条都把**代价**写在屏幕上:
# 真证书=任何客户端都能连; 自签=只有支持 pin 的客户端能连。
#
# 为什么必须这样: 原来 X 只有"找到就带、找不到就拒绝", 于是**没有证书的
# 机器完全建不出 TLS 节点**。SB 的设计是每一条失败路径都有下一步。
#
# 输出 (全局): MK_CERT_FILE / MK_CERT_KEY / MK_CERT_DOMAIN / MK_CERT_TRUSTED
MK_CERT_FILE=""; MK_CERT_KEY=""; MK_CERT_DOMAIN=""; MK_CERT_TRUSTED=""

_mk_ask_cert_scheme() {
    MK_CERT_FILE=""; MK_CERT_KEY=""; MK_CERT_DOMAIN=""; MK_CERT_TRUSTED=""

    # 非交互守卫: --cert/--key 显式给就用, 只给 --domain 就按它自签, 什么都不给
    # 就按本机 dest_server / 随机大站名自签 —— 全程不问。
    # ★ 必须放在 XRAY_NODE_CERT 分支**之前**: argv 是调用方这一次的明确意图,
    #   优先级高于环境里遗留的变量。
    if (( MK_NI )); then
        mk_ni_cert; return $?
    fi

    # 环境变量直给 (脚本化 / 复用已有证书)
    if [[ -n "${XRAY_NODE_CERT:-}" ]]; then
        local k="${XRAY_NODE_CERT_KEY:-}"
        [[ -n "$k" ]] || k=$(x_cert_key_for "$XRAY_NODE_CERT" 2>/dev/null) || k=""
        if [[ -f "$k" ]]; then
            MK_CERT_FILE="$XRAY_NODE_CERT"; MK_CERT_KEY="$k"
            MK_CERT_DOMAIN=$(x_cert_domain "$XRAY_NODE_CERT" 2>/dev/null)
            x_cert_trusted "$XRAY_NODE_CERT" && MK_CERT_TRUSTED="yes" || MK_CERT_TRUSTED="no"
            _g "  证书 (来自 XRAY_NODE_CERT): $MK_CERT_FILE"
            return 0
        fi
        _e "  XRAY_NODE_CERT 没有可用私钥: ${XRAY_NODE_CERT}"
        return 1
    fi

    local ncert=0
    declare -F x_cert_list_domains >/dev/null 2>&1 && \
        ncert=$(x_cert_list_domains 2>/dev/null | grep -c . )
    echo >&2
    _y "  证书方案 —— 这个节点用什么证书对外服务:"
    if (( ncert > 0 )); then
        printf "    %s 1) 扫描本机已有证书%s (检测到 %s 张 CA 可信证书)\n" "$_CYN" "$_RST" "$ncert" >&2
    else
        printf "    %s 1) 扫描本机已有证书%s  —— 本机没检测到任何证书\n" "$_CYN" "$_RST" >&2
    fi
    printf "    %s 2) 手动输入路径%s (crt / key)\n" "$_CYN" "$_RST" >&2
    printf "    %s 3) 生成自签证书%s (200 天; 客户端用 pin 锁定)\n" "$_CYN" "$_RST" >&2
    printf "    真证书 = 任何客户端都能连; 自签 = 只有支持 pin 的客户端能连\n" >&2

    local c=""
    if [[ "${X_BATCH:-0}" == "1" || ! -t 0 ]]; then
        c=$(( ncert > 0 )) && c=1 || c=3
        _o "  非交互: 证书方案 = $c"
    else
        read -rp "  选择 [1-3, 回车=1]: " c || c=""
        c="${c:-1}"
    fi
    case "$c" in
        2) _mk_ask_cert_manual ;;
        3) _mk_ask_cert_selfgen ;;
        *) _mk_ask_cert_scan ;;
    esac
}

# 方案 1: 扫描并挑选。一项都没有时**自动退到自签**, 不把用户堵在这里。
_mk_ask_cert_scan() {
    local rows
    rows=$(x_cert_list_domains 2>/dev/null)
    if [[ -z "$rows" ]]; then
        _y "  本机没检测到任何证书, 改用自签 (客户端用 pin 锁定)"
        _mk_ask_cert_selfgen
        return $?
    fi
    local -a doms=() crts=() keys=() marks=()
    local d f k m
    while IFS=$'\t' read -r d f k m; do
        doms+=("$d"); crts+=("$f"); keys+=("$k"); marks+=("$m")
    done <<< "$rows"
    echo >&2
    # ★ 逐行打印时**先把数组元素取进普通变量**再用。
    #   原来写的是 "${marks[$i]:+[$marks[$i]] }" —— ${var:+word} 里的
    #   `$marks[$i]` 没有花括号, bash 读成"$marks 的值"再接字面量 "[$i]",
    #   于是屏幕上出现的是 "[[2]]" 这种谁也不认识的东西, 而域名的列宽
    #   也被它挤歪。实测 (RN): 第三行渲染成 `localhost  [[2]] /home/web/...key`。
    local i _d _k _m
    for (( i=0; i<${#doms[@]}; i++ )); do
        _d="${doms[$i]}"; _k="${keys[$i]}"; _m="${marks[$i]}"
        [[ -n "$_k" ]] || _m="${_m:-缺私钥}"
        printf "    %2d) %-34s %s\n" "$((i+1))" "$_d" "${_m:+[$_m]}" >&2
    done
    printf "    %2d) 手动输入路径\n" "$(( ${#doms[@]}+1 ))" >&2
    printf "    %2d) 生成自签\n" "$(( ${#doms[@]}+2 ))" >&2
    echo >&2
    local pick=""
    read -rp "  选择 [1-$((${#doms[@]}+2)), 回车=1]: " pick || pick=""
    pick="${pick:-1}"
    if [[ "$pick" == "$(( ${#doms[@]}+1 ))" ]]; then
        _mk_ask_cert_manual; return $?
    fi
    if [[ "$pick" == "$(( ${#doms[@]}+2 ))" ]]; then
        _mk_ask_cert_selfgen; return $?
    fi
    if ! [[ "$pick" =~ ^[0-9]+$ ]] || (( pick < 1 || pick > ${#doms[@]} )); then
        _e "  选择无效"; return 1
    fi
    local idx=$((pick-1))
    if [[ -z "${keys[$idx]}" ]]; then
        _e "  ${crts[$idx]} 没有对应私钥 —— 换个证书, 或走方案 3 (自签)"
        return 1
    fi
    if ! x_cert_not_expired "${crts[$idx]}"; then
        _y "  ${crts[$idx]} 已过期 (或 24 小时内到期)"
        _mk_ask_cert_selfgen; return $?
    fi
    MK_CERT_FILE="${crts[$idx]}"; MK_CERT_KEY="${keys[$idx]}"
    MK_CERT_DOMAIN="${doms[$idx]}"
    _o "    证书: $MK_CERT_FILE"
    _o "    私钥: $MK_CERT_KEY"
    x_cert_trusted "$MK_CERT_FILE" && MK_CERT_TRUSTED="yes" || MK_CERT_TRUSTED="no"
    _g "  证书: $MK_CERT_DOMAIN ($MK_CERT_FILE)"
    [[ "$MK_CERT_TRUSTED" == "yes" ]] || _y "  这是自签证书 —— 客户端需要 pin 才能连"
    return 0
}

# 方案 2: 手动路径。路径无效时不直接失败, 退到自签 (SB 的做法)。
_mk_ask_cert_manual() {
    local f k
    read -rp "  crt 路径: " f || f=""
    read -rp "  key 路径: " k || k=""
    f="${f// /}"; k="${k// /}"
    if [[ ! -f "$f" ]]; then
        _y "  证书路径无效, 改用自签"
        _mk_ask_cert_selfgen; return $?
    fi
    [[ -n "$k" && -f "$k" ]] || k=$(x_cert_key_for "$f" 2>/dev/null) || k=""
    if [[ -z "$k" || ! -f "$k" ]]; then
        _y "  没找到对应私钥, 改用自签"
        _mk_ask_cert_selfgen; return $?
    fi
    if ! x_cert_not_expired "$f"; then
        _y "  证书已过期, 改用自签"
        _mk_ask_cert_selfgen; return $?
    fi
    MK_CERT_FILE="$f"; MK_CERT_KEY="$k"
    MK_CERT_DOMAIN=$(x_cert_domain "$f" 2>/dev/null)
    [[ -n "$MK_CERT_DOMAIN" ]] || MK_CERT_DOMAIN="$(basename "${f%.crt}")"
    x_cert_trusted "$f" && MK_CERT_TRUSTED="yes" || MK_CERT_TRUSTED="no"
    _g "  证书: $MK_CERT_DOMAIN ($MK_CERT_FILE)"
    return 0
}

# 方案 3: 自签。伪装域名向用户确认 —— 它会明文出现在握手与分享链接里。
_mk_ask_cert_selfgen() {
    local d=""
    declare -F x_cert_camo_domain >/dev/null 2>&1 && d=$(x_cert_camo_domain 2>/dev/null)
    [[ -z "$d" ]] && d="$(tr -dc 'a-z0-9' </dev/urandom 2>/dev/null | head -c 8).com"
    _y "  自签证书的伪装域名: $d"
    _o "    (它会明文出现在 TLS 握手与分享链接里, 所以借一个真实大站的域名)"
    local inp=""
    read -rp "  伪装域名 [回车=$d]: " inp || inp=""
    [[ -n "${inp// /}" ]] && d="${inp// /}"
    local pair
    pair=$(x_cert_selfgen "$d") || { _e "  自签证书生成失败 (openssl 在不在?)"; return 1; }
    MK_CERT_FILE="${pair%%$'\t'*}"
    MK_CERT_KEY="${pair#*$'\t'}"
    MK_CERT_DOMAIN="$d"
    MK_CERT_TRUSTED="no"
    _g "  自签证书已生成: $MK_CERT_FILE"
    _o "    客户端需要 pin (Xray 的 pinnedPeerCertSha256) 才能连 —— 已写进产物"
    return 0
}

# ★ 一律 >&2。
#   下面每个 mk_ask_* 都是 `local p; p=$(mk_ask_xxx)` 这样用的 ——
#   命令替换会吃掉 stdout, 界面写 stdout 等于**用户什么都看不见**,
#   而 read 照样在等输入 (表现为"面板卡住了, 光标在那闪")。
_o() { printf '\033[34m%s\033[0m\n' "$*" >&2; }
_g() { printf '\033[32m%s\033[0m\n' "$*" >&2; }
_y() { printf '\033[33m%s\033[0m\n' "$*" >&2; }
_e() { printf '\033[31m%s\033[0m\n' "$*" >&2; }

# ui.sh 拉不到时的兜底 —— 远程用户不该因为少一个库就建不出节点。
# 这里只补 ui.sh 的公共接口, 样式退化成朴素编号, 交互语义不变。
if ! declare -F ui_pick >/dev/null 2>&1; then
    ui_note() { printf '  %s\n' "$1" >&2; }
    ui_pad_w() { printf '%s' "$1"; }
    ui_rule2() { printf '  ---\n' >&2; }
    ui_ask_num() {
        local p="$1" lo="$2" hi="$3" a
        while :; do
            read -r -p "  $p [$lo-$hi, 0=取消]: " a || return 1
            [[ -z "$a" || "$a" == 0 ]] && return 1
            [[ "$a" =~ ^[0-9]+$ ]] && (( a >= lo && a <= hi )) && { printf '%s' "$a"; return 0; }
            printf '  \033[31m无效选项: %s —— 范围 %s-%s\033[0m\n' "$a" "$lo" "$hi" >&2
        done
    }
    ui_pick() {
        local title="$1" empty="${2:-没有可选项}" verb="${3:-选择}"
        local -a keys=() labels=(); local k v i idx
        while IFS=$'\t' read -r k v; do
            [[ -n "$k" ]] || continue; keys+=("$k"); labels+=("$v")
        done <<< "${UI_PICK_ROWS:-}"
        if (( ${#keys[@]} == 0 )); then printf '  %s\n' "$empty" >&2; return 2; fi
        printf '  %s\n' "$title" >&2
        for (( i = 0; i < ${#keys[@]}; i++ )); do
            printf '   %2d) %s\n' "$((i+1))" "${labels[$i]}" >&2
        done
        printf '    0) 返回\n\n' >&2
        read -r -p "  $verb [1-${#keys[@]}, 0=取消]: " idx || return 1
        [[ -z "$idx" || "$idx" == 0 ]] && return 1
        [[ "$idx" =~ ^[0-9]+$ ]] && (( idx >= 1 && idx <= ${#keys[@]} )) || { printf '  无效选项\n' >&2; return 1; }
        UI_PICK_KEY="${keys[$((idx-1))]}"; return 0
    }
fi

XRAY_BASE="${XRAY_BASE:-/root/catmi/xray}"
# ★ 路径口径必须与全项目一致 —— 这两行曾经是 $XRAY_BASE/configs 与
#   $XRAY_BASE/share/tokens, 而内核 -confdir 读的是 $XRAY_BASE/conf、
#   分享载荷读的是 $XRAY_BASE/out/share。后果是**菜单 13 建的节点内核
#   根本不加载、且拿不到分享链接**, 而屏幕上一路 [OK]。
#   口径的完整说明见 conf/lib/deploy.py 文件头的「路径口径」。
CONF_DIR="${XRAY_CONF_DIR:-${CONF_DIR:-$XRAY_BASE/conf}}"
SHARE_DIR="${XRAY_SHARE_DIR:-${SHARE_DIR:-$XRAY_BASE/out/share}}"

# ====================================================== 非交互 (argv) 前端
#
# PCC「server node create」走的入口。设计口径见
# handoff/design-2026-12-09/kernel-noninteractive.md §2, 三条纪律:
#
#   ① argv 只是**语法糖**: 解析结果全落到 MK_ARG_* 全局变量, 再由每个
#      mk_ask_* 顶部的守卫直接返回 —— 问句本身一行不动;
#   ② 没有 argv 时 (菜单 13 / 直接 `bash conf/mknode.sh`) 所有 MK_ARG_* 保持
#      空串, 守卫全部不命中, 交互路径与改动前**逐字节一致**;
#   ③ 失败原因写进 MK_ERR_MSG, 退出码用项目既有口径
#      (0 OK / 2 参数 / 3 不支持 / 4 冲突 / 6 超时 / 1 内部)。
#      --json 时 stdout 只留一行 JSON (见文件尾 mk_emit_json), 人类进度全走 stderr。
#
# ★ 为什么退出码要自己带: 调用方 (kctl.sh → PCC) 按它映射
#   INVALID_ARGUMENT / UNSUPPORTED / CONFLICT / INTERNAL / TIMEOUT,
#   把"端口被占"和"参数写错"都压成 1 会让调用方只能猜。
MK_NI=0                  # 1 = 非交互 (有 argv)
MK_JSON=0                # 1 = stdout 只留单行 JSON
MK_YES=0                 # 1 = 可退让项自动取默认 (非交互下等同于常开)
MK_ARG_PROTO=""; MK_ARG_PRESET=""; MK_ARG_PORT=""; MK_ARG_TIER=""
MK_ARG_DOMAIN=""; MK_ARG_CERT=""; MK_ARG_KEY=""; MK_ARG_TAG=""
MK_ARG_DEST=""; MK_ARG_XHTTP_MODE=""; MK_ARG_ECH=""
MK_ARG_UUID=""; MK_ARG_PASSWORD=""; MK_ARG_METHOD=""; MK_ARG_USER=""
MK_ARG_RKEY=""; MK_ARG_RPUB=""; MK_ARG_NOAUTH=0
MK_ARG_FINGERPRINT=""; MK_ARG_UP_MBPS=""; MK_ARG_DOWN_MBPS=""
MK_ARG_OBFS=""; MK_ARG_OBFS_PW=""; MK_ARG_MPORT=""
MK_ARG_MASQ_TYPE=""; MK_ARG_MASQ_VALUE=""
MK_ERR_MSG=""

# 结果 (成功时由 mk_run 末尾填, --json 前端读)
MK_OUT_TAG=""; MK_OUT_PROTO=""; MK_OUT_PORT=""; MK_OUT_CONFIG=""
MK_OUT_SHARE=""; MK_OUT_VERIFIED=0

# ★ 失败理由的**跨子 shell** 通道。
#   mk_ask_* 都是 `x=$(mk_ask_x)` 这样调的, 命令替换是子 shell —— 在子 shell 里
#   设的 MK_ERR_MSG 到父进程就没了 (实测: 端口冲突时调用方只看到一句
#   "创建失败 (exit 4)", 真正的原因"片段 x-vless01 已用这个端口"被吃掉)。
#   所以理由同时落一个临时文件, 父 shell 用 mk_err_sync 取回。
MK_ERR_FILE="${TMPDIR:-/tmp}/.mknode-err.$$"
: > "$MK_ERR_FILE" 2>/dev/null || MK_ERR_FILE=""
mk_err() {
    MK_ERR_MSG="$1"
    [[ -n "$MK_ERR_FILE" ]] && printf '%s' "$1" > "$MK_ERR_FILE" 2>/dev/null
    return 0
}
mk_err_sync() { # <rc>: 把子 shell 写下的理由搬回 MK_ERR_MSG, 返回同一个 rc
    local rc="$1"
    if [[ -z "$MK_ERR_MSG" && -n "$MK_ERR_FILE" && -s "$MK_ERR_FILE" ]]; then
        MK_ERR_MSG=$(head -c 500 "$MK_ERR_FILE" 2>/dev/null | tr '\n' ' ')
    fi
    return "$rc"
}

mk_arg_usage() {
    cat >&2 <<'USAGE'
用法: conf/mknode.sh [选项]

  无参数 = 原来的交互式向导 (菜单 13 就是这么调用的, 行为不变)。

非交互 (PCC / 脚本):
  --proto <id>      必填。vless / vmess / trojan / shadowsocks / hysteria2 / socks / http
  --preset <N>      预置序号, 默认 1 (vless:1 = 裸 TCP + REALITY + Vision + 后量子)
  --port <N>        监听端口 1-65535 (被占用 → 退出码 4)
  --tier cdn|nginx|loopback
                    接入方式, 默认: socks/http = loopback, 其余 = cdn
                    (cdn = 0.0.0.0 公网; nginx = 127.0.0.1 由 nginx 转发;
                     loopback = 127.0.0.1 仅本机, 不经 nginx)
  --no-auth         socks/http 建**无认证**节点 (默认自动生成账号密码)。
                    只在确实要本机/内网用时给; 公网档会得到 warnings 而不是拒绝。
  --domain <D>      TLS 档的域名; 没给证书就按这个域名自签
  --cert <F> / --key <F>  真证书 (可选)。缺证书/缺私钥 → 自签 (x_cert_selfgen)
  --tag <T>         节点 tag (默认 x-<协议><两位编号>-<安全>[-CDN]; 只有真能走
                    Cloudflare 橙云的 TLS+HTTP 传输才带 -CDN); 已存在 → 退出码 4
  --fingerprint <fp>  客户端 uTLS 指纹 (chrome/firefox/edge/safari/360/qq/
                    ios/android/random/randomized), 仅 vless/vmess/trojan 的
                    TLS/REALITY 有意义; 默认 chrome。hysteria2 不支持 (它的
                    fingerprint 在 Mihomo 里是证书 pin, 不是客户端指纹)
  --upmbps <N> / --downmbps <N>
                    仅 hysteria2: 逐节点 Brutal 上行/下行带宽 (Mbps, 1-100000)。
                    写进 share_meta 的 upmbps/downmbps, 优先于全局
                    .hy2-bandwidth; 留空 = 跟随全局 / 默认 60·200
  --obfs none|salamander / --obfs-password <pw>
                    仅 hysteria2: finalmask.udp 的 salamander 混淆。开启必须
                    同时给密码 (两者成对); 不用混淆就都不要给。
  --mport <start-end> / --hop <start-end>
                    仅 hysteria2: UDP 端口跳跃范围 (1024-65535)。服务端会加
                    iptables REDIRECT 规则；iptables 不可用/无权限会明确失败。
  --masquerade-type 404|string|file|proxy / --masquerade-value <v>
                    仅 hysteria2: 伪装 (非代理请求的响应)。string=content,
                    file=dir, proxy=url; 404 = 默认空响应。
  --dest <D>        REALITY 伪装目标 (sniff: 不给则取 --domain / dest_server / domains.sh)
  --xhttp-mode      stream-up|packet-up|stream-one|auto (默认 reality→stream-up, 其余 auto)
  --ech on|off      ECH, 默认 off (预置自带 ech 时强制 on)
  --reality-key/--reality-pub   显式给 REALITY 密钥对 (默认自动生成)
  --uuid/--password/--method    显式给凭据 (默认自动生成)
  --yes             可退让项自动继续 (非交互下默认就是 1)
  --json            stdout 只打一行 JSON (进度走 stderr)
  -h, --help        本帮助

自动生成 (不需要调用方填): UUID / 密码 / 自签证书 / 空闲端口 / REALITY 密钥对。
落盘后一律走 deploy.py 的 kernel_check (`xray run -test`), 失败删片段。
USAGE
}

_ni_need_value() { # <选项名> <参数个数> <值>
    [[ "${2:-0}" -ge 2 && -n "${3:-}" ]] && return 0
    _e "  $1 需要一个值"
    MK_ERR_MSG="$1 需要一个值"
    return 2
}

mk_parse_args() {
    MK_NI=1
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json)          MK_JSON=1 ;;
            --yes|-y)        MK_YES=1 ;;
            --no-auth)       MK_ARG_NOAUTH=1 ;;
            --proto|--protocol)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_PROTO="$2"; shift ;;
            --preset)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_PRESET="$2"; shift ;;
            --port)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_PORT="$2"; shift ;;
            --tier)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_TIER="$2"; shift ;;
            --domain)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_DOMAIN="$2"; shift ;;
            --cert)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_CERT="$2"; shift ;;
            --key)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_KEY="$2"; shift ;;
            --tag)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_TAG="$2"; shift ;;
            --dest|--sni|--reality-dest)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_DEST="$2"; shift ;;
            --xhttp-mode)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_XHTTP_MODE="$2"; shift ;;
            --ech)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_ECH="$2"; shift ;;
            --reality-key|--private-key)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_RKEY="$2"; shift ;;
            --reality-pub|--public-key)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_RPUB="$2"; shift ;;
            --uuid)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_UUID="$2"; shift ;;
            --password)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_PASSWORD="$2"; shift ;;
            --method)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_METHOD="$2"; shift ;;
            --user|--username)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_USER="$2"; shift ;;
            --fingerprint)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_FINGERPRINT="$2"; shift ;;
            --upmbps|--up)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_UP_MBPS="$2"; shift ;;
            --downmbps|--down)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_DOWN_MBPS="$2"; shift ;;
            --obfs)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_OBFS="$2"; shift ;;
            --obfs-password|--obfs-pw)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_OBFS_PW="$2"; shift ;;
            --mport|--hop)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_MPORT="$2"; shift ;;
            --masquerade-type|--masq-type)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_MASQ_TYPE="$2"; shift ;;
            --masquerade-value|--masq-value)
                _ni_need_value "$1" "$#" "${2:-}" || return 2
                MK_ARG_MASQ_VALUE="$2"; shift ;;
            *)
                _e "  未知参数: $1"
                _o "    见 conf/mknode.sh --help"
                MK_ERR_MSG="未知参数: $1"
                return 2 ;;
        esac
        shift
    done

    # 非交互下 --yes 等同常开: 这里**不能**留下任何 read, 否则 stdin 是管道时
    # read 立刻 EOF, 提示语句吃掉第一行输入 (这个坑在 MK_REALITY_DEST 上已经踩过)。
    MK_YES=1

    # ---- argv 自身的静态校验 (在 sourced 预置表之前能做的那部分) ----
    if [[ -n "$MK_ARG_PORT" ]]; then
        [[ "$MK_ARG_PORT" =~ ^[0-9]+$ ]] && \
            (( MK_ARG_PORT >= 1 && MK_ARG_PORT <= 65535 )) || {
            _e "  端口不合法: $MK_ARG_PORT (1-65535)"
            MK_ERR_MSG="端口不合法: $MK_ARG_PORT (1-65535)"
            return 2; }
    fi
    case "${MK_ARG_TIER:-cdn}" in
        cdn|nginx|loopback) ;;
        *) _e "  --tier 只能是 cdn / nginx / loopback: $MK_ARG_TIER"
           MK_ERR_MSG="--tier 只能是 cdn / nginx / loopback: $MK_ARG_TIER"; return 2 ;;
    esac
    if (( MK_ARG_NOAUTH )); then
        case "$MK_ARG_PROTO" in
            socks|http) ;;
            *) _e "  --no-auth 只对 socks/http 有意义: $MK_ARG_PROTO"
               MK_ERR_MSG="--no-auth 只对 socks/http 有意义: $MK_ARG_PROTO"; return 2 ;;
        esac
        if [[ -n "$MK_ARG_USER" || -n "$MK_ARG_PASSWORD" ]]; then
            _e "  --no-auth 与 --user/--password 不能同时给 (要么认证, 要么明确不认证)"
            MK_ERR_MSG="--no-auth 与 --user/--password 互斥"; return 2
        fi
    fi
    if [[ -n "$MK_ARG_DOMAIN" && ! "$MK_ARG_DOMAIN" =~ ^[A-Za-z0-9.-]+$ ]]; then
        _e "  域名不合法: $MK_ARG_DOMAIN (只要主机名, 不要端口/路径)"
        MK_ERR_MSG="域名不合法: $MK_ARG_DOMAIN (只要主机名, 不要端口/路径)"
        return 2
    fi
    # --cert / --key 必须成对出现, 且文件必须真的在 —— 少了就悄悄自签,
    # 调用方会以为用了真证书 (而节点在 CDN 回源上必然失败)。
    if [[ -n "$MK_ARG_CERT" && -z "$MK_ARG_KEY" ]]; then
        _e "  给了 --cert 就必须给 --key"
        MK_ERR_MSG="--cert 与 --key 必须成对给出 (缺私钥不会自动改自签)"; return 2
    fi
    if [[ -n "$MK_ARG_KEY" && -z "$MK_ARG_CERT" ]]; then
        _e "  给了 --key 就必须给 --cert"
        MK_ERR_MSG="--cert 与 --key 必须成对给出"; return 2
    fi
    if [[ -n "$MK_ARG_CERT" && ! -f "$MK_ARG_CERT" ]]; then
        _e "  证书不存在: $MK_ARG_CERT"
        MK_ERR_MSG="证书不存在: $MK_ARG_CERT"; return 2
    fi
    if [[ -n "$MK_ARG_KEY" && ! -f "$MK_ARG_KEY" ]]; then
        _e "  私钥不存在: $MK_ARG_KEY"
        MK_ERR_MSG="私钥不存在: $MK_ARG_KEY"; return 2
    fi
    if [[ -n "$MK_ARG_TAG" ]]; then
        if [[ ! "$MK_ARG_TAG" =~ ^[A-Za-z0-9._-]+$ ]]; then
            _e "  tag 不合法: $MK_ARG_TAG (只允许字母数字 . _ -)"
            MK_ERR_MSG="tag 不合法: $MK_ARG_TAG (只允许字母数字 . _ -)"; return 2
        fi
        # conf/00-*.json 是公共段 (日志/出站), nodes.py 与内核都特殊对待 ——
        # 取这个前缀等于建出一个"列表里看不见"的节点。
        if [[ "$MK_ARG_TAG" == 00-* ]]; then
            _e "  tag 不能以 00- 开头 (那是公共段的命名空间): $MK_ARG_TAG"
            MK_ERR_MSG="tag 不能以 00- 开头 (公共段命名空间): $MK_ARG_TAG"; return 2
        fi
    fi
    if [[ -n "$MK_ARG_PRESET" && ! "$MK_ARG_PRESET" =~ ^[0-9]+$ ]]; then
        _e "  --preset 必须是数字: $MK_ARG_PRESET"
        MK_ERR_MSG="--preset 必须是数字: $MK_ARG_PRESET"; return 2
    fi
    case "${MK_ARG_XHTTP_MODE:-}" in
        ""|stream-up|packet-up|stream-one|auto) ;;
        *) _e "  --xhttp-mode 取值非法: $MK_ARG_XHTTP_MODE"
           MK_ERR_MSG="--xhttp-mode 只能是 stream-up/packet-up/stream-one/auto"; return 2 ;;
    esac
    case "${MK_ARG_ECH:-}" in
        ""|on|off|1|0|yes|no) ;;
        *) _e "  --ech 取值非法: $MK_ARG_ECH (on|off)"
           MK_ERR_MSG="--ech 只能是 on 或 off"; return 2 ;;
    esac

    for _mk_bw in "${MK_ARG_UP_MBPS:-}" "${MK_ARG_DOWN_MBPS:-}"; do
        [[ -z "$_mk_bw" ]] && continue
        if [[ ! "$_mk_bw" =~ ^[0-9]+$ ]] || (( 10#$_mk_bw < 1 || 10#$_mk_bw > 100000 )); then
            _e "  --upmbps/--downmbps 必须是 1-100000 的整数 (Mbps): $_mk_bw"
            MK_ERR_MSG="--upmbps/--downmbps 必须是 1-100000 的整数: $_mk_bw"
            return 2
        fi
    done
    return 0
}

# 依赖预置表的校验 (mk_run 里 source 了 preset.sh 之后才调, 保证单一真相来源)
mk_ni_validate() {
    local avail
    if [[ -n "$MK_ARG_PROTO" ]]; then
        if ! x_preset_protocols | grep -qxF -- "$MK_ARG_PROTO"; then
            avail=$(x_preset_protocols | paste -sd' ' -)
            _e "  不支持的协议: $MK_ARG_PROTO"
            _o "    可用: $avail"
            MK_ERR_MSG="不支持的协议: $MK_ARG_PROTO (可用: $avail)"
            return 3
        fi
    else
        _e "  缺少 --proto"
        _o "    可用: $(x_preset_protocols | paste -sd' ' -)"
        MK_ERR_MSG="缺少 --proto"
        return 2
    fi
    if [[ -n "$MK_ARG_PRESET" ]]; then
        local n; n=$(x_preset_count "$MK_ARG_PROTO")
        if (( n <= 0 )); then
            MK_ERR_MSG="协议 $MK_ARG_PROTO 没有预置"; return 3
        fi
        if (( MK_ARG_PRESET < 1 || MK_ARG_PRESET > n )); then
            _e "  --preset 超出范围: $MK_ARG_PRESET ($MK_ARG_PROTO 只有 1-$n)"
            MK_ERR_MSG="--preset 超出范围: $MK_ARG_PRESET ($MK_ARG_PROTO 只有 1-$n)"
            return 2
        fi
    fi
    # 同 tag 已经建过 = 冲突。这一步放在最前, 免得把证书/密钥白生成一遍
    # 再失败 (mk_ask_* 之后才发现就更糟: 用户以为建好了)。
    if [[ -n "$MK_ARG_TAG" && -e "$CONF_DIR/$MK_ARG_TAG.json" ]]; then
        _e "  节点已存在: $CONF_DIR/$MK_ARG_TAG.json"
        MK_ERR_MSG="节点 $MK_ARG_TAG 已存在: $CONF_DIR/$MK_ARG_TAG.json"
        return 4
    fi
    return 0
}

# 非交互取预置: 与 x_preset_ask 的返回值同构 (5 行: 传输/加密/显示名/说明/增强)
mk_ni_preset() {
    local p="$1" i="$2" tr sec disp desc enh
    tr=$(x_preset_field "$p" "$i" 2)
    sec=$(x_preset_field "$p" "$i" 3)
    disp=$(x_preset_field "$p" "$i" 4)
    desc=$(x_preset_field "$p" "$i" 5)
    enh=$(x_preset_field "$p" "$i" 6); enh="${enh:-none}"
    if [[ -z "$tr" || -z "$sec" ]]; then
        mk_err "预置 $p:$i 不存在"; return 2
    fi
    if declare -F _preset_security_allows >/dev/null 2>&1 && \
       ! _preset_security_allows "$sec" "$tr"; then
        _e "  预置表组合非法: $p:$i ($sec + $tr)"
        mk_err "预置 $p:$i 组合非法 ($sec 不支持 $tr)"; return 3
    fi
    printf '%s\n%s\n%s\n%s\n%s\n' "$tr" "$sec" "$disp" "$desc" "$enh"
}

# 非交互取证书: --cert/--key 显式给就用; 否则自签 (x_cert_selfgen)。
# ★ 证书/私钥路径无效时**不退到自签**: 调用方明确要了真证书, 悄悄换自签
#   等于把"CDN 回源必失败"的节点当成功交付。
# 私钥与证书是否配对。★ 必须验: deploy.py 与内核 run -test 都**不**校验
# 这一对 (证书当私钥传入也能写出片段并通过 -test), 表现是"节点建好了、
# 服务在跑、握手永远失败"。比对两者的公钥, EC/RSA 都适用。
_mk_cert_key_match() { # <crt> <key>
    local a b
    a=$(openssl x509 -in "$1" -pubkey -noout 2>/dev/null)
    [[ -n "$a" ]] || return 1
    b=$(openssl pkey -in "$2" -pubout 2>/dev/null)
    [[ -n "$b" ]] || return 1
    [[ "$a" == "$b" ]]
}

mk_ni_cert() {
    MK_CERT_FILE=""; MK_CERT_KEY=""; MK_CERT_DOMAIN=""; MK_CERT_TRUSTED=""
    local cf="$MK_ARG_CERT" kf="$MK_ARG_KEY" d="$MK_ARG_DOMAIN" pair
    if [[ -n "$cf" ]]; then
        [[ -f "$cf" ]] || { MK_ERR_MSG="证书不存在: $cf"; return 2; }
        [[ -n "$kf" ]] || kf=$(x_cert_key_for "$cf" 2>/dev/null) || kf=""
        if [[ -z "$kf" || ! -f "$kf" ]]; then
            _e "  找不到 $cf 的私钥 (用 --key 指定)"
            MK_ERR_MSG="找不到证书 $cf 的私钥 (用 --key 指定)"; return 2
        fi
        if ! x_cert_not_expired "$cf"; then
            _e "  证书已过期: $cf"
            MK_ERR_MSG="证书已过期: $cf"; return 2
        fi
        if ! _mk_cert_key_match "$cf" "$kf"; then
            _e "  私钥与证书不配对: $kf -> $cf"
            _o "    (deploy.py 与 xray run -test 都不校验这一对, 只有真握手会失败)"
            MK_ERR_MSG="私钥与证书不配对: $kf -> $cf"; return 2
        fi
        MK_CERT_FILE="$cf"; MK_CERT_KEY="$kf"
        MK_CERT_DOMAIN=$(x_cert_domain "$cf" 2>/dev/null)
        [[ -n "$MK_CERT_DOMAIN" ]] || MK_CERT_DOMAIN="$d"
        [[ -n "$MK_CERT_DOMAIN" ]] || MK_CERT_DOMAIN="$(basename "${cf%.*}")"
        x_cert_trusted "$cf" && MK_CERT_TRUSTED="yes" || MK_CERT_TRUSTED="no"
        _g "  证书 (--cert/--key): $MK_CERT_DOMAIN ($MK_CERT_FILE)"
        return 0
    fi
    if [[ -z "$d" ]]; then
        declare -F x_cert_camo_domain >/dev/null 2>&1 && d=$(x_cert_camo_domain 2>/dev/null)
    fi
    if [[ -z "$d" ]]; then
        _e "  没有域名, 也算不出自签证书的伪装域名"
        MK_ERR_MSG="没有域名 (给 --domain) 且算不出自签伪装域名"; return 2
    fi
    pair=$(x_cert_selfgen "$d") || {
        _e "  自签证书生成失败 (openssl 在不在?)"
        MK_ERR_MSG="自签证书生成失败 (openssl 在不在?)"; return 1; }
    MK_CERT_FILE="${pair%%$'\t'*}"
    MK_CERT_KEY="${pair#*$'\t'}"
    MK_CERT_DOMAIN="$d"
    MK_CERT_TRUSTED="no"
    _g "  自签证书 (自动生成): $MK_CERT_FILE"
    _o "    客户端需要 pin (pinnedPeerCertSha256) 才能连 —— 已写进产物"
    return 0
}

# 端口占用判定 (非交互)。比 x_port_taken 多两条硬证据:
#   ① 现有片段里写过的端口 (服务没在跑也算占用 —— 两个片段撞端口 = 内核起不来);
#   ② 真 bind 一次。★ 这条是必须的: 本容器里 ss 报 "Cannot open netlink socket",
#      x_port_in_use 于是永远返回"空闲", 端口冲突会被当成成功建出来。
# 输出一行"占用理由"; 退出码 0 = 被占, 1 = 空闲。
_mk_port_conflict() { # <端口> <tcp|udp>
    MK_CONF_FOR_CHECK="$CONF_DIR" python3 - "$1" "${2:-tcp}" <<'PY'
import glob, json, os, socket, sys
port = int(sys.argv[1]); kind = sys.argv[2]
conf = os.environ.get("MK_CONF_FOR_CHECK", "")
for f in sorted(glob.glob(os.path.join(conf, "*.json"))):
    try:
        with open(f, encoding="utf-8") as fh:
            doc = json.load(fh)
    except Exception:                                    # noqa: BLE001
        continue
    for ib in (doc.get("inbounds") or []):
        try:
            if int(ib.get("port") or 0) == port:
                print("片段 %s 已用这个端口" % os.path.basename(f)); sys.exit(0)
        except Exception:                                # noqa: BLE001
            continue
t = socket.SOCK_DGRAM if kind == "udp" else socket.SOCK_STREAM
s = socket.socket(socket.AF_INET, t)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
try:
    s.bind(("0.0.0.0", port))
except OSError as e:
    print("bind %s/%d 失败: %s" % (kind, port, e)); sys.exit(0)
finally:
    s.close()
sys.exit(1)
PY
}

# 非交互取凭据: 全部自动生成 (调用方不必填)
mk_ni_credential() {
    local proto="$1" u pw m="" n=16
    case "$proto" in
        vless|vmess)
            u="${MK_ARG_UUID:-}"
            [[ -n "$u" ]] || u=$(python3 -c 'import uuid;print(uuid.uuid4())' 2>/dev/null)
            if [[ ! "$u" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; then
                _e "  UUID 不合法 (--uuid ?): $u"
                mk_err "UUID 不合法 (--uuid ?): $u"; return 2
            fi
            _g "  UUID (自动生成): $u"
            printf '%s' "$u" ;;
        trojan|hysteria2)
            pw="${MK_ARG_PASSWORD:-}"
            [[ -n "$pw" ]] || pw=$(head -c 18 /dev/urandom | base64 | tr -d '/+=' | head -c 20)
            _g "  密码 (自动生成): ${pw:0:4}…"
            printf '%s' "$pw" ;;
        shadowsocks)
            m="${MK_ARG_METHOD:-2022-blake3-aes-128-gcm}"
            case "$m" in
                2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305) n=32 ;;
                aes-256-*|chacha20-ietf-poly1305|xchacha20-ietf-poly1305) n=32 ;;
            esac
            pw="${MK_ARG_PASSWORD:-}"
            [[ -n "$pw" ]] || pw=$(head -c "$n" /dev/urandom | base64 -w0)
            _g "  Shadowsocks 加密方式 (默认): $m"
            printf '%s|%s' "$m" "$pw" ;;
        socks|http)
            # ★ 默认仍然自动生成认证 (建到公网口上就是开放代理)。但用户
            #   明确给 --no-auth 时**不拒绝** —— 安全默认档已经收窄到
            #   127.0.0.1 (loopback), 要公网还坚持无认证的人得到的是
            #   kctl 回执里的 warnings, 而不是一句"不行"。
            if (( MK_ARG_NOAUTH )); then
                _y "  按 --no-auth 建无认证 $proto (仅建议本机/可信内网使用)"
                printf '%s' ""; return 0
            fi
            u="${MK_ARG_USER:-}"; [[ -n "$u" ]] || u="u$(head -c 9 /dev/urandom | base64 | tr -d '/+=' | head -c 10)"
            pw="${MK_ARG_PASSWORD:-}"; [[ -n "$pw" ]] || pw=$(head -c 18 /dev/urandom | base64 | tr -d '/+=' | head -c 20)
            _g "  $proto 认证 (自动生成): $u / ****"
            printf '%s|%s' "$u" "$pw" ;;
        *)
            mk_err "协议 $proto 的凭据无法自动生成"; return 3 ;;
    esac
}

# 落盘后用**内核本人**复验一次 (复用 deploy.py:525 kernel_check)。
# 输出 "ok|bad|skip<TAB>原因"。deploy.py 已经在校验失败时删片段, 这里复验是
# 为了给调用方一个**可引用的证据**, 并堵掉"本机没有内核 → deploy.py 只警告 →
# 调用方把没校验过的片段当成功"这条缝 (设计文档 §5.3 第 4 条)。
_mk_kernel_verify() { # <片段路径> <conf 目录> <deploy.py 路径>
    python3 - "$1" "$2" "$3" <<'PY'
import json, os, sys
frag_path, conf_dir, dep = sys.argv[1:4]
sys.path.insert(0, os.path.dirname(os.path.abspath(dep)))
try:
    import deploy
except Exception as e:                                   # noqa: BLE001
    print("bad\timport deploy 失败: %s" % e); raise SystemExit(0)
try:
    with open(frag_path, encoding="utf-8") as fh:
        frag = json.load(fh)
except Exception as e:                                   # noqa: BLE001
    print("bad\t读不了片段: %s" % e); raise SystemExit(0)
ok, out = deploy.kernel_check(frag, conf_dir)
out = (out or "").replace("\n", " ").strip()[:400]
if ok is True:
    print("ok\t")
elif ok is False:
    print("bad\t%s" % out)
else:
    print("skip\t%s" % out)
PY
}

mk_emit_json() { # <mk_run 的退出码>; 同时把要用的**进程退出码**放进 MK_EXITC
    local rc="$1" code exitc
    case "$rc" in
        0) code=OK;              exitc=0 ;;
        2) code=INVALID_ARGUMENT; exitc=2 ;;
        3) code=UNSUPPORTED;     exitc=3 ;;
        4) code=CONFLICT;        exitc=4 ;;
        6) code=TIMEOUT;         exitc=6 ;;
        *) code=INTERNAL;        exitc=1 ;;
    esac
    python3 - "$code" "$exitc" "$MK_ERR_MSG" "$MK_OUT_TAG" "$MK_OUT_PROTO" \
              "$MK_OUT_PORT" "$MK_OUT_CONFIG" "$MK_OUT_SHARE" "$MK_OUT_VERIFIED" <<'PY'
import json, os, sys
code, exitc, err, tag, proto, port, cfg, share, verified = sys.argv[1:10]
ok = (code == "OK")
data = None
msg = "created"
if ok:
    # ---- 分享侧的两个"容易说错"的值, 如实回执 ----
    #   public_host: 客户端**实际要连**的地址 (来自 share_meta, 不是伪装域名)
    #   short_id   : REALITY 的 sid, 单用户建节点时是空串 —— 合法, 但要说清
    #                它只适用于单用户 (见 kctl.sh schema 的 short_id_policy)。
    _sm = {}
    if share and os.path.isfile(share):
        try:
            with open(share, encoding="utf-8") as _fh:
                _sm = json.load(_fh)
        except Exception:
            _sm = {}
    data = {"node": tag, "protocol": proto,
            "port": int(port) if port else None,
            "config": cfg,
            "share": share or None,
            "public_host": _sm.get("host") or None,
            "public_host_source": _sm.get("host_source") or None,
            "short_id": (_sm.get("short_id") if "short_id" in _sm else None),
            "exists": bool(cfg) and os.path.isfile(cfg),
            "verified": verified == "1",
            "kernel": "xray"}
    if "short_id" in _sm and _sm.get("short_id", "") == "":
        data["notes"] = [
            "REALITY shortId 为空串 (shortIds: [\"\"])：xray 合法 "
            "(hex 解码成全零 sid，仍校验 REALITY 公钥)，但只适用于单用户/单客户端；"
            "要多用户区分请用 8 位十六进制 sid 重建。"
        ]
    if not data["exists"]:
        # "退出码 0 但文件不在" 是本项目踩过的坑 —— 不拿退出码当成功
        ok = False; code = "INTERNAL"; exitc = "1"; data = None
        msg = "mknode 报了成功, 但片段不在: %s" % cfg
else:
    msg = err or ("创建失败 (exit %s)" % exitc)
sys.stdout.write(json.dumps({"ok": ok, "code": code, "message": msg,
                             "data": data,
                             "meta": {"schema": 1, "project": "xray"}},
                            ensure_ascii=False, separators=(",", ":")) + "\n")
PY
    # 进程退出码由 mk_main 返回 (这里只负责打 JSON 并把它记下来)
    MK_EXITC="$exitc"
    return 0
}

mk_main() {
    # 无参数 = 原来的交互式向导, 一行不改 (菜单 13 走这条)
    if (( $# == 0 )); then
        mk_run
        return $?
    fi
    case "${1:-}" in
        -h|--help) mk_arg_usage; return 0 ;;
    esac
    # --json 必须**先**看: 否则 "--bogus --json" 这种顺序下, 早期报错会走
    # 人类可读分支, 调用方拿到的是一行红字而不是 JSON。
    local _a
    for _a in "$@"; do [[ "$_a" == "--json" ]] && MK_JSON=1; done

    local rc
    mk_parse_args "$@"
    rc=$?
    if (( rc != 0 )); then
        if (( MK_JSON )); then
            mk_emit_json "$rc"
            return "$MK_EXITC"
        fi
        return "$rc"
    fi
    if (( MK_JSON )); then
        # ★ stdout 只留最后那一行 JSON: mk_run 的人类输出(含 deploy.py 的
        #   "[OK] 已写入片段")统统进 stderr。调用方按行 json.loads 才不会被
        #   半截进度文本打断 —— 这条纪律在 design 文档 §5.3 里写死了。
        mk_run >&2
        rc=$?
        mk_emit_json "$rc"
        # ★ 返回 mk_emit_json 算出来的那个码, **不是** mk_emit_json 自己的
        #   退出码 (它永远 0) —— 否则 ok:false + exit 0, 调用方只能猜。
        return "$MK_EXITC"
    fi
    mk_run
    return $?
}

mk_ask_protocol() {
    # 非交互守卫: --proto 直接给, 不问
    if [[ -n "${MK_ARG_PROTO:-}" ]]; then
        printf '%s' "$MK_ARG_PROTO"; return 0
    fi
    local p
    UI_PICK_COLS=(协议 预置档位 用途)
    UI_PICK_ROWS=""
    while read -r p; do
        [[ -n "$p" ]] || continue
        UI_PICK_ROWS+="$p"$'\t'"$p"$'\t'"$(x_preset_count "$p")"$'\t'"$(_mk_proto_hint "$p")"$'\n'
    done < <(x_preset_protocols)
    ui_pick "选择协议" "预置表是空的 —— 检查 conf/lib/preset.sh" "选择" || return 1
    printf '%s' "$UI_PICK_KEY"
}

# 协议行的"用途"注解 —— 让用户在编号之外还能一眼区分
_mk_proto_hint() {
    case "$1" in
        vless)   printf '抗 DPI 首选, 配 Reality' ;;
        vmess)   printf '兼容性最广, 老客户端可用' ;;
        trojan)  printf '像 TLS 一样隐蔽' ;;
        shadowsocks) printf '最简单, 性能损耗低' ;;
        hysteria2)  printf 'UDP, 弱网表现好' ;;
        tuic)    printf 'UDP + QUIC, 自带拥塞控制' ;;
        *)       printf '' ;;
    esac
}

mk_ask_port() {
    # 非交互守卫: --port 直接给。占用 → 退出码 4 (CONFLICT), 不替调用方换端口 ——
    # 换掉端口会让"我让你开 30001"和"实际开在 3xxxx"之间出现一个没人知道的差。
    # 没给 --port 就自动选一个空闲端口 (与交互路径"回车=自动"同义), 不读 stdin。
    if (( MK_NI )); then
        local p="${MK_ARG_PORT:-}"
        if [[ -z "$p" ]]; then
            p="$(x_random_free_port 2>/dev/null)"
            [[ -n "$p" ]] || { _e "  找不到空闲端口"; mk_err "找不到空闲端口"; return 1; }
            _o "    没给 --port, 自动分配到端口 $p"
        fi
        [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 )) || {
            _e "  端口不合法: $p"
            mk_err "端口不合法: $p (1-65535)"; return 2; }
        if x_port_taken "$p" 2>/dev/null; then
            local _h; _h=$(x_port_holder "$p" 2>/dev/null)
            _e "  端口 $p 已被占用: $_h"
            _o "    可用: $(x_port_suggest "$p" 3 2>/dev/null | paste -sd' ' -)"
            mk_err "端口 $p 已被占用${_h:+ ($_h)}"
            return 4
        fi
        # ss 不可用 / 片段里已配置但服务停了 —— 这两类 x_port_taken 都看不见
        local _why _kind="tcp"
        case "${MK_ARG_PROTO:-}" in hysteria2|tuic) _kind="udp" ;; esac
        if _why=$(_mk_port_conflict "$p" "$_kind"); then
            _e "  端口 $p 不可用: $_why"
            _o "    可用: $(x_port_suggest "$p" 3 2>/dev/null | paste -sd' ' -)"
            mk_err "端口 $p 已被占用 ($_why)"
            return 4
        fi
        printf '%s' "$p"; return 0
    fi
    local p
    read -rp "  监听端口 (回车=自动选空闲端口): " p
    if [[ -z "$p" ]]; then
        p="$(x_random_free_port 2>/dev/null)"
        [[ -z "$p" ]] && { _e "  找不到空闲端口"; return 1; }
        _o "    分配到端口 $p"
    fi
    [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 )) || {
        _e "  端口不合法"; return 1; }
    if x_port_taken "$p" 2>/dev/null; then
        _y "    端口 $p 已被占用: $(x_port_holder "$p" 2>/dev/null)"
        _y "    可用: $(x_port_suggest "$p" 3 2>/dev/null | paste -sd' ' -)"
        read -rp "  换一个端口 (回车=自动): " p
        [[ -z "$p" ]] && p="$(x_random_free_port)"
    fi
    printf '%s' "$p"
}

mk_ask_tier() { # <协议>
    # 非交互守卫: --tier 直接给; 不给时 socks/http 默认 loopback, 其余 cdn。
    #
    # ★ 为什么按协议分默认值: socks/http 的预置是**无认证/弱认证的本地
    #   代理**, 以前默认 cdn (=0.0.0.0) 等于两步就在公网开出一个开放代理。
    #   现在默认只绑 127.0.0.1, 要公网必须显式 --tier cdn —— 自由度还在,
    #   但不再是"不选就中招"。
    local proto="${1:-}"
    if (( MK_NI )); then
        if [[ -n "${MK_ARG_TIER:-}" ]]; then printf '%s' "$MK_ARG_TIER"
        elif [[ "$proto" == "socks" || "$proto" == "http" ]]; then printf 'loopback'
        else printf 'cdn'; fi
        return 0
    fi
    # ★ 原来 `*) printf 'cdn'` —— 敲错 / 敲 9 / 直接回车, 一律当"CDN"。
    #   用 ui_ask_num: 越界会重画列表问一遍, 回车才走默认。
    local def_i=1
    [[ "$proto" == "socks" || "$proto" == "http" ]] && def_i=3
    ui_note "  1) CDN 直连    Xray 监听 0.0.0.0, Cloudflare 回源到端口"
    ui_note "  2) Nginx 转发   Xray 监听 127.0.0.1, 由 nginx 统一入口转发"
    ui_note "  3) 仅本机       Xray 监听 127.0.0.1, 不配 nginx (本地代理推荐)"
    local c; c=$(ui_ask_num "接入方式" 1 3 "$def_i") || { printf 'cdn'; return 0; }
    case "$c" in
        2) printf 'nginx' ;;
        3) printf 'loopback' ;;
        *) printf 'cdn' ;;
    esac
}

mk_ask_credential() {
    # 非交互守卫: 凭据一律自动生成 (UUID / 密码 / SS 加密方式 / socks 认证)
    if (( MK_NI )); then
        mk_ni_credential "$1"; return $?
    fi
    local proto="$1" v1 v2
    case "$proto" in
        vless|vmess)
            read -rp "  UUID (回车=自动生成): " v1
            [[ -z "$v1" ]] && v1="$(python3 -c 'import uuid;print(uuid.uuid4())')"
            printf '%s' "$v1" ;;
        trojan|hysteria2)
            read -rp "  密码 (回车=自动生成): " v1
            [[ -z "$v1" ]] && v1="$(head -c 18 /dev/urandom | base64 | tr -d '/+=' | head -c 20)"
            printf '%s' "$v1" ;;
        shadowsocks)
            # 原来把 5 个算法用顿号串成一行让用户手打 —— 敲错一个字要到
            # 内核启动失败才看得出来。编号选择, 顺带说明各自动态。
            UI_PICK_COLS=(加密方式 说明)
            UI_PICK_ROWS=""
            UI_PICK_ROWS+=$'2022-blake3-aes-128-gcm\t推荐 · SS2022, 抗探测最好, 密码需 16 字节原文\n'
            UI_PICK_ROWS+=$'2022-blake3-aes-256-gcm\tSS2022 强版, 密码需 32 字节原文\n'
            UI_PICK_ROWS+=$'aes-128-gcm\t通用, 任何客户端都支持\n'
            UI_PICK_ROWS+=$'aes-256-gcm\t通用, 更强但略慢\n'
            UI_PICK_ROWS+=$'chacha20-ietf-poly1305\t移动端 CPU 友好\n'
            ui_pick "Shadowsocks 加密方式" "" "选择" || return 1
            # ui_pick 的界面重画一次即可; 选中结果在 UI_PICK_KEY
            [[ -n "$UI_PICK_KEY" ]] && v1="$UI_PICK_KEY"
            [[ -z "$v1" ]] && v1="2022-blake3-aes-128-gcm"
            read -rp "  密码 (回车=自动生成): " v2
            # SS2022 要精确长度: aes-128 → 16 字节原文 (base64 24 字符),
            # aes-256/chacha → 32 字节 (44 字符)。截断 tr -d '/+=' 会破坏长度,
            # 内核报 illegal base64 时完全看不出是这里。
            local n=16
            case "$v1" in
                2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305) n=32 ;;
                aes-256-*|chacha20-ietf-poly1305|xchacha20-ietf-poly1305) n=32 ;;
            esac
            [[ -z "$v2" ]] && v2="$(head -c "$n" /dev/urandom | base64 -w0)"
            printf '%s|%s' "$v1" "$v2" ;;
        socks|http)
            _y "    注意: 无认证的本地代理暴露到公网等于开放代理"
            read -rp "  认证用户名 (回车=不认证): " v1
            if [[ -z "${v1// /}" ]]; then
                printf '%s' ""
            else
                # ★ 用户名和密码都要收: 内核的认证表是 accounts[{user,pass}],
                #   只收用户名等于建出一个"认证表为空"的节点 —— 谁连都失败,
                #   而 -test 完全放行 (audit X-05)。"user|pass" 的传法与
                #   shadowsocks 的 "method|pass" 同一种形状。
                local v2=""
                read -rp "  认证密码: " v2
                printf '%s|%s' "${v1// /}" "$v2"
            fi ;;
    esac
}

mk_run() {
    # print.sh 要先来 —— ui.sh 的 ui_box/ui_pick 会调它的 ui_title / ui_pause
    _mk_source print.sh 2>/dev/null || true
    _mk_source ui.sh    2>/dev/null || true
    _mk_source preset.sh || return 1
    _mk_source ports.sh  || return 1
    _mk_source naming.sh 2>/dev/null || true   # 显示名（旗帜 + 前缀）
    # cert.sh = 证书查找 (x_cert_find_for_domain / x_cert_search_dirs)。
    # ★ TLS 档必须加载它: 建 TLS 节点时要给入站配一对证书, 否则内核启动成功
    #   但每次握手都失败 (tls: no certificates configured)。加载不到时
    #   x_cert_find_for_domain 会是未定义命令 —— 所以下面的调用点必须
    #   先 declare -F 判存在, 不能直接调。
    _mk_source cert.sh  2>/dev/null || true
    _mk_source deploy.sh 2>/dev/null || true   # 无 shell 版, 走 python
    # addr.sh = 对外地址探测的**单一实现** (x_public_addr: 排除隧道/私网/
    # 保留段, 默认路由网卡优先)。加载不到就退回"只认 install_info.env" ——
    # 少了它不等于要建不出节点, 但地址来源会窄一层。
    _mk_source addr.sh  2>/dev/null || true

    # 非交互: 校验 --proto/--preset/--tag 是否存在/可用。
    # ★ 放在这里 (source 了 preset.sh 之后、任何副作用之前): 协议是否存在只有
    #   预置表说了算, 复制一份清单到适配层必然漂移; 而"建到一半才发现 tag 撞了"
    #   会留下一个没人认领的半成品。
    if (( MK_NI )); then
        mk_ni_validate || return $?
    fi

    _o "════════ 用预置创建节点 ════════"

    # ★ 这里**不**问服务器标识。
    #   原来这里"面板问过一遍, 这里是第二道口子" —— 面板那一处早已删掉,
    #   于是每次建节点都要为一个程序本来就知道的值按一次回车; 更糟的是它会
    #   吃掉管道/PTY 的第一个输入, 后面的选择整个错位 (协议选了"1", 实际是标识)。
    #   默认值 (自动探测的旗帜 + X) 由 naming.py 生成, 想改去「节点管理 → 6)。
    #   原则: 能让程序自动获取的信息, 不要让用户手动输入。
    local proto; proto=$(mk_ask_protocol) || return 1
    echo

    # 选预置, 输出 传输/加密/显示名/说明 四行
    # 非交互: --preset 直接取 (mk_ni_preset 的返回值与 x_preset_ask 同构),
    # 没给就用 1 —— 非交互下**不能**掉回 x_preset_ask 的编号菜单 (stdin 一 EOF
    # 就变成"已取消", 而调用方明明给了完整参数)。
    local picked
    if (( MK_NI )); then
        picked=$(mk_ni_preset "$proto" "${MK_ARG_PRESET:-1}"); _prc=$?
        (( _prc == 0 )) || { mk_err_sync "$_prc"; return "$_prc"; }
    else
        picked=$(x_preset_ask "$proto") || { _y "已取消"; return 1; }
    fi
    local IFS=$'\n'
    local tr sec disp desc enh
    # 第 6 行是"加密增强"标记 (见 preset.sh)。老表没有这列时 x_preset_ask
    # 也会补一行 none, 所以这里不会少读。
    { read -r tr; read -r sec; read -r disp; read -r desc; read -r enh; } <<< "$picked"
    unset IFS
    enh="${enh:-none}"

    _g "  已选: $disp"
    _y "        $desc"
    echo

    local port
    port=$(mk_ask_port); _prc=$?
    (( _prc == 0 )) || { mk_err_sync "$_prc"; return "$_prc"; }
    local tier; tier=$(mk_ask_tier "$proto")
    echo

    local cred
    cred=$(mk_ask_credential "$proto"); _prc=$?
    (( _prc == 0 )) || { mk_err_sync "$_prc"; return "$_prc"; }

    # ---- 交互: 客户端指纹 / Hysteria2 专用字段 ----
    # ★ 非交互走上面 argv; 交互模式下每一项都可以**直接回车跳过** (用默认/
    #   跟随全局), 不强制用户重填。默认值写在提示里, 用户看得见。
    if (( ! MK_NI )); then
        if [[ "$proto" =~ ^(vless|vmess|trojan)$ && ( "$sec" == "tls" || "$sec" == "reality" ) ]]; then
            local _fp_in=""
            while :; do
                printf '  客户端 uTLS 指纹（ClientHello 伪装，仅 TLS/REALITY 有意义）\n' >&2
                printf '    %s\n' "${X_UTLS_FINGERPRINTS[*]}" >&2
                read -rp "  选择指纹 [回车=默认 chrome]: " _fp_in || _fp_in=""
                _fp_in="${_fp_in// /}"
                [[ -z "$_fp_in" ]] && break
                case " ${X_UTLS_FINGERPRINTS[*]} " in
                    *" $_fp_in "*) MK_ARG_FINGERPRINT="$_fp_in"; break ;;
                    *) _e "  不支持的指纹: $_fp_in" ;;
                esac
            done
        fi
        if [[ "$proto" == "hysteria2" ]]; then
            local _in_up="" _in_dn="" _in_ob="" _in_obp="" _in_hop="" _in_mt="" _in_mv=""
            while :; do
                read -rp "  上行带宽 Mbps [回车=跟随全局/默认 60]: " _in_up || _in_up=""
                [[ -z "$_in_up" ]] && break
                if [[ "$_in_up" =~ ^[0-9]+$ ]] && (( 10#$_in_up >= 1 && 10#$_in_up <= 100000 )); then
                    MK_ARG_UP_MBPS="$_in_up"; break
                fi
                _e "  上行带宽必须是 1-100000 的整数"
            done
            while :; do
                read -rp "  下行带宽 Mbps [回车=跟随全局/默认 200]: " _in_dn || _in_dn=""
                [[ -z "$_in_dn" ]] && break
                if [[ "$_in_dn" =~ ^[0-9]+$ ]] && (( 10#$_in_dn >= 1 && 10#$_in_dn <= 100000 )); then
                    MK_ARG_DOWN_MBPS="$_in_dn"; break
                fi
                _e "  下行带宽必须是 1-100000 的整数"
            done
            read -rp "  开启 salamander 混淆? [y/N]: " _in_ob || _in_ob=""
            case "${_in_ob,,}" in
                y|yes)
                    MK_ARG_OBFS="salamander"
                    read -rp "  混淆密码 [回车=自动生成]: " _in_obp || _in_obp=""
                    if [[ -z "$_in_obp" ]]; then
                        _in_obp=$(head -c 18 /dev/urandom | base64 | tr -d '/+=' | head -c 20)
                    fi
                    MK_ARG_OBFS_PW="$_in_obp"
                    _g "  混淆密码: $MK_ARG_OBFS_PW"
                    ;;
                *) MK_ARG_OBFS="none" ;;
            esac
            while :; do
                read -rp "  UDP 端口跳跃范围（如 30000-31000）[回车=不开]: " _in_hop || _in_hop=""
                [[ -z "$_in_hop" ]] && break
                if [[ "$_in_hop" =~ ^([0-9]+)-([0-9]+)$ ]]; then
                    local _ha="${BASH_REMATCH[1]}" _hb="${BASH_REMATCH[2]}"
                    if (( 10#_ha >= 1024 && 10#_hb <= 65535 && 10#_ha <= 10#_hb )); then
                        MK_ARG_MPORT="$_in_hop"; break
                    fi
                fi
                _e "  范围要写成 起始-结束（1024-65535），例如 30000-31000"
            done
            printf '  伪装（非代理请求返回什么）: 404 / string / file / proxy\n' >&2
            read -rp "  伪装类型 [回车=404]: " _in_mt || _in_mt=""
            case "${_in_mt,,}" in
                ""|404) MK_ARG_MASQ_TYPE="404" ;;
                string|file|proxy)
                    MK_ARG_MASQ_TYPE="${_in_mt,,}"
                    read -rp "  伪装内容/目录/URL: " _in_mv || _in_mv=""
                    MK_ARG_MASQ_VALUE="$_in_mv"
                    ;;
                *) _e "  不支持的伪装类型: $_in_mt"; return 2 ;;
            esac
        fi
    fi

    # ---- 客户端指纹 / Hysteria2 专用字段: 适用性校验 ----
    # ★ 只在**对应协议/安全层**上生效。用户给了却不适用时直接拒绝,
    #   不能悄悄丢掉 —— 否则回执看着有值、客户端配置里却没有。
    if [[ -n "${MK_ARG_FINGERPRINT:-}" ]]; then
        local _fpok="" _f
        for _f in "${X_UTLS_FINGERPRINTS[@]}"; do
            [[ "$_f" == "$MK_ARG_FINGERPRINT" ]] && { _fpok=1; break; }
        done
        if [[ -z "$_fpok" ]]; then
            _e "  --fingerprint 不支持: $MK_ARG_FINGERPRINT"
            _o "    可用: ${X_UTLS_FINGERPRINTS[*]}"
            MK_ERR_MSG="--fingerprint 不支持: $MK_ARG_FINGERPRINT (可用: ${X_UTLS_FINGERPRINTS[*]})"
            return 2
        fi
        case "$proto" in vless|vmess|trojan) ;; *)
            _e "  $proto 不支持客户端 uTLS 指纹 (--fingerprint)"
            _o "    只有 vless/vmess/trojan 的 TLS 或 REALITY 节点有 ClientHello 伪装"
            MK_ERR_MSG="$proto 不支持 --fingerprint (只有 vless/vmess/trojan 的 TLS/REALITY)"
            return 2 ;;
        esac
        if [[ "$sec" != "tls" && "$sec" != "reality" ]]; then
            _e "  预置安全层是 $sec, 客户端指纹只在 TLS / REALITY 上生效"
            MK_ERR_MSG="--fingerprint 需要 TLS/REALITY 预置 (当前 $sec)"
            return 2
        fi
        _g "  客户端 uTLS 指纹: $MK_ARG_FINGERPRINT"
    fi

    if [[ -n "${MK_ARG_UP_MBPS:-}" || -n "${MK_ARG_DOWN_MBPS:-}" || \
          -n "${MK_ARG_OBFS:-}" || -n "${MK_ARG_OBFS_PW:-}" || \
          -n "${MK_ARG_MPORT:-}" || -n "${MK_ARG_MASQ_TYPE:-}" || -n "${MK_ARG_MASQ_VALUE:-}" ]]; then
        if [[ "$proto" != "hysteria2" ]]; then
            _e "  带宽/混淆/端口跳跃/伪装 只对 hysteria2 有意义 (当前协议: $proto)"
            MK_ERR_MSG="hysteria2 专用字段 (upmbps/downmbps/obfs/mport/masquerade) 不能用于 $proto"
            return 2
        fi
    fi

    if [[ -n "${MK_ARG_UP_MBPS:-}" ]]; then
        if [[ ! "$MK_ARG_UP_MBPS" =~ ^[0-9]+$ ]] || (( 10#$MK_ARG_UP_MBPS < 1 || 10#$MK_ARG_UP_MBPS > 100000 )); then
            _e "  --upmbps 必须是 1-100000 的整数: $MK_ARG_UP_MBPS"
            MK_ERR_MSG="--upmbps 必须是 1-100000 的整数: $MK_ARG_UP_MBPS"; return 2
        fi
        _g "  Hysteria2 上行带宽: ${MK_ARG_UP_MBPS} Mbps"
    fi
    if [[ -n "${MK_ARG_DOWN_MBPS:-}" ]]; then
        if [[ ! "$MK_ARG_DOWN_MBPS" =~ ^[0-9]+$ ]] || (( 10#$MK_ARG_DOWN_MBPS < 1 || 10#$MK_ARG_DOWN_MBPS > 100000 )); then
            _e "  --downmbps 必须是 1-100000 的整数: $MK_ARG_DOWN_MBPS"
            MK_ERR_MSG="--downmbps 必须是 1-100000 的整数: $MK_ARG_DOWN_MBPS"; return 2
        fi
        _g "  Hysteria2 下行带宽: ${MK_ARG_DOWN_MBPS} Mbps"
    fi

    MK_ARG_OBFS="${MK_ARG_OBFS,,}"
    if [[ -n "${MK_ARG_OBFS:-}" ]]; then
        case "$MK_ARG_OBFS" in
            none)
                if [[ -n "${MK_ARG_OBFS_PW:-}" ]]; then
                    _e "  给了 --obfs-password 但 --obfs none —— 两者矛盾"
                    MK_ERR_MSG="--obfs none 与 --obfs-password 不能同时给"; return 2
                fi ;;
            salamander)
                if [[ -z "${MK_ARG_OBFS_PW:-}" ]]; then
                    _e "  --obfs salamander 必须同时给 --obfs-password"
                    MK_ERR_MSG="--obfs salamander 缺 --obfs-password"; return 2
                fi
                _g "  Hysteria2 混淆: salamander (finalmask.udp)" ;;
            *)
                _e "  --obfs 只支持 none / salamander: $MK_ARG_OBFS"
                _o "    (Xray 26.x 的 finalmask.udp.salamander; 旧的 settings.obfs 会被忽略)"
                MK_ERR_MSG="--obfs 只支持 none / salamander: $MK_ARG_OBFS"; return 2 ;;
        esac
    elif [[ -n "${MK_ARG_OBFS_PW:-}" ]]; then
        _e "  给了 --obfs-password 但没开 --obfs salamander"
        MK_ERR_MSG="--obfs-password 需要 --obfs salamander"; return 2
    fi

    if [[ -n "${MK_ARG_MPORT:-}" ]]; then
        if [[ ! "$MK_ARG_MPORT" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            _e "  --mport 必须是 起始-结束, 例如 30000-31000: $MK_ARG_MPORT"
            MK_ERR_MSG="--mport 必须是 起始-结束: $MK_ARG_MPORT"; return 2
        fi
        local _mp_a="${BASH_REMATCH[1]}" _mp_b="${BASH_REMATCH[2]}"
        if (( 10#_mp_a < 1024 || 10#_mp_b > 65535 || 10#_mp_a > 10#_mp_b )); then
            _e "  --mport 范围不合法: $MK_ARG_MPORT (1024 ≤ 起始 ≤ 结束 ≤ 65535)"
            MK_ERR_MSG="--mport 范围不合法: $MK_ARG_MPORT"; return 2
        fi
        if [[ -n "${port:-}" && "$port" =~ ^[0-9]+$ ]] && \
           (( port >= 10#_mp_a && port <= 10#_mp_b )); then
            _e "  --mport 范围 $MK_ARG_MPORT 包含节点自身端口 $port (REDIRECT 回自身会空转)"
            MK_ERR_MSG="--mport 包含节点自身端口 $port"; return 2
        fi
    fi

    MK_ARG_MASQ_TYPE="${MK_ARG_MASQ_TYPE,,}"
    case "${MK_ARG_MASQ_TYPE:-}" in
        ""|404) ;;
        string|file|proxy) ;;
        *)
            _e "  --masquerade-type 只支持 404 / string / file / proxy: $MK_ARG_MASQ_TYPE"
            MK_ERR_MSG="--masquerade-type 只支持 404 / string / file / proxy"; return 2 ;;
    esac
    if [[ -n "${MK_ARG_MASQ_VALUE:-}" && ( -z "${MK_ARG_MASQ_TYPE:-}" || "$MK_ARG_MASQ_TYPE" == "404" ) ]]; then
        _e "  给了 --masquerade-value 但类型是 404 —— 值不会被用到"
        MK_ERR_MSG="--masquerade-value 需要 --masquerade-type string|file|proxy"; return 2
    fi
    if [[ "${MK_ARG_MASQ_TYPE:-}" == "string" || "${MK_ARG_MASQ_TYPE:-}" == "file" || "${MK_ARG_MASQ_TYPE:-}" == "proxy" ]] \
       && [[ -z "${MK_ARG_MASQ_VALUE:-}" ]]; then
        _e "  --masquerade-type $MK_ARG_MASQ_TYPE 需要 --masquerade-value"
        MK_ERR_MSG="--masquerade-type $MK_ARG_MASQ_TYPE 缺 --masquerade-value"; return 2
    fi

    # ---- XHTTP 的上下行模式 (mode) ----
    #
    # ★ 这是 XHTTP 最容易被误解的一个旋钮, 所以必须让用户看见:
    #
    #   内核 dialer.go 的解析顺序:
    #       auto + 非 REALITY        -> packet-up  (上下行分开)
    #       auto + REALITY           -> stream-one  (**合流**, 不分!)
    #       stream-up                -> 上下行分开 (下行独立 GET / 上行独立 POST)
    #       packet-up                -> 上下行分开 (每个上行包一个 POST)
    #
    #   也就是说: 选了 REALITY 又不管 mode, 得到的**恰恰是不分离**的那一种。
    #   用户以为"我用了 XHTTP 所以上下行分开了", 实际上没有。
    local xhttp_mode=""
    if [[ "$tr" == "xhttp" ]]; then
        # 默认档换成**编号** —— ui_ask_num 只认数字, 提示里也就不能再写
        # "回车=auto" (那是与真实行为相反的说明), 见下面的注释。
        local def_m="auto" def_i=4
        # REALITY + auto = 合流, 这不是用户以为的那回事 —— 默认改成 stream-up
        [[ "$sec" == "reality" ]] && { def_m="stream-up"; def_i=1; }
        # (nginx 档以前会把默认值钉到 packet-up —— 现在不必了: nginx 片段用的是
        #  grpc_pass, 三种 mode 都能过。实测矩阵见 conf/lib/node_build.py 的注释。)
        echo
        _y "  XHTTP 的上下行模式:"
        printf "    %s 1) stream-up    上下行分开: 下行独立 GET, 上行独立 POST (推荐, 上行也流式)%s\n" "$_CYN" "$_RST"
        printf "    %s 2) packet-up    上下行分开, 每个上行包一个 POST (兼容性最好)%s\n" "$_CYN" "$_RST"
        printf "    %s 3) stream-one   合流: 双向都走同一条 POST%s\n" "$_CYN" "$_RST"
        printf "    %s 4) auto         让内核决定 (TLS 下 stream-up / 否则 packet-up)%s\n" "$_CYN" "$_RST"
        # ★ 这一条是内核侧的真实限制, 不是我们的偏好:
        #   Browser Dialer 的 XHTTP 只实现了 packet-up —— stream-up / stream-one
        #   会得到 "bidirectional streaming for browser dialer not implemented yet"。
        #   用户选了后两种, 这条节点在客户端里就点不了"浏览器拨号"(仍可用普通模式)。
        #   不写出来, 用户只会看到客户端的"不支持"然后以为是面板配错了。
        _y "        注意: 选 1) 或 3) 之后, 客户端那边的「浏览器拨号」(Browser Dialer)"
        _y "              对这条节点不可用 —— 内核的 BD 只实现了 packet-up。"
        _y "              节点本身照常能用 (普通 Xray 模式); 要 BD 就选 2) 或 4)。"
        if [[ "$sec" == "reality" ]]; then
            _y "        注意: REALITY 下 auto 会退化成 stream-one (合流), 所以这里默认不是 auto"
        fi
        if [[ "$tier" == *nginx* ]]; then
            _y "        注意: 这条会挂到 nginx 后面。本工具的 nginx 片段对 xhttp 用的是"
            _y "              grpc_pass (官方推荐的穿透方式), 三种模式都能过 —— 随意选。"
            _y "              只有你自己换成别的反代、且它只吃 HTTP/1.1 时, 才需要 packet-up。"
        fi
        # ★ 这里原来是:
        #      mc=$(ui_ask_num "上下行模式 [1-4, 回车=$def_m]" 1 4) || return 0
        #   两个缺陷叠在一起:
        #   ① 提示写「回车=$def_m」(auto), 而 ui_ask_num 回车一律 return 1
        #      (= 取消) —— 提示与真实行为**相反**;
        #   ② `|| return 0` 让 mknode 以**成功**退出, 于是节点没建成、一句错都
        #      不报就回到菜单。用户只会以为自己点错了。
        #   现在默认值交给 ui_ask_num 的第 4 个参数, 回车就是真的取默认值。
        if (( MK_NI )); then
            # 非交互: --xhttp-mode 优先, 否则取上面算好的默认档 (reality→stream-up)。
            # 不再问 —— 一提问就意味着 stdin 被吃, 而 stdin 是管道时 read 立刻 EOF。
            xhttp_mode="${MK_ARG_XHTTP_MODE:-$def_m}"
            _g "    上下行模式: $xhttp_mode (非交互: --xhttp-mode 默认 $def_m)"
        else
            local mc
            mc=$(ui_ask_num "上下行模式" 1 4 "$def_i") || { _y "  已取消, 没有创建任何文件"; return 1; }
            case "$mc" in
                1) xhttp_mode="stream-up" ;;
                2) xhttp_mode="packet-up" ;;
                3) xhttp_mode="stream-one" ;;
                *) xhttp_mode="auto" ;;
            esac
            _g "    上下行模式: $xhttp_mode"
        fi
    fi

    # ---- ECH: 独立可选项 ----
    #
    # ★ 为什么独立问, 而不是跟着预置⑤走:
    #   预置⑤ 把 "ECH" 和 "后量子 (ML-KEM)" 绑在一起。而实测 mihomo v1.19.32
    #   直接拒绝 Xray 的 VLESS 会话加密串 (invaild vless encryption value,
    #   整份配置都不加载) —— 于是"想用 ECH"的 mihomo 用户点⑤ 反而什么都拿不到。
    #   ECH 和会话加密是**两层**, 本来就该分开选。
    #
    # ★ 只在 TLS 档问: ECH 是 TLS 层的东西, REALITY 有自己的机制(不需要也不兼容)。
    local mk_ech=""
    if [[ "$sec" == "tls" && "$tr" =~ ^(xhttp|ws|httpupgrade|h2|grpc)$ ]]; then
        echo >&2
        _y "  ECH (加密 ClientHello, 真实 SNI 不外泄):"
        _o "    作用: 链路上看不到你连的是哪个域名, 只看到 CDN 的对外名字。"
        _o "    前提: 这条节点**经 Cloudflare 橙云** —— ECH 由 CDN 边缘终结,"
        _o "          源站不需要、也不该有那份私钥。"
        _o "    取值: 从域名的 HTTPS RR 自动取, 取不到会明确告警(并让节点先能用)。"
        local _ec=""
        if (( MK_NI )); then
            # 非交互默认 **关**: ECH 要求域名的 HTTPS RR 里真有 ech= 记录,
            # 编不出来就会让这条节点在 CDN 边缘被拒。预置自带 ech (⑤) 时
            # 下面 python 侧会强制打开, 不受这里影响。
            case "${MK_ARG_ECH:-off}" in
                on|1|yes) mk_ech="1" ;;
                *) mk_ech="" ;;
            esac
            _g "    ECH: $([[ -n "$mk_ech" ]] && printf '开' || printf '不开') (非交互: --ech ${MK_ARG_ECH:-off})"
        else
            read -rp "  选择 [1-2, 回车=2 开]: " _ec || _ec=""
            case "${_ec:-2}" in
                1) mk_ech="" ;;
                *) mk_ech="1" ;;
            esac
            [[ -n "$mk_ech" ]] && _g "    ECH: 开" || _g "    ECH: 不开"
        fi
    fi

    # ---- 组装规格 ----
    #
    # ★ 命名统一走 conf/lib/naming.sh, 不再各处随手拼。
    #   原来这里是 `proto-tr-sec-port` (如 vless-xhttp-tls-45630), 而协议脚本
    #   各写各的, 于是同一台机器上并存 VLESS-WS_01 / vless-xhttp01 /
    #   hysteria-01 三种形态 —— 大小写混用、`_` 与 `-` 混用、编号位数不一。
    #   后果: 按前缀筛节点写不准, 分享链接的 fragment 跟着乱, 客户端列表里
    #   认不出谁是谁; 三个内核共用一个服务器时也看不出节点归属。
    #
    #   新约定: x-<协议><两位编号>-<安全>[-CDN]  (x 前缀表明是 Xray 建的)
    #   -CDN 只加在 x_cdn_capable() 为真的节点上 (TLS + xhttp/ws/httpupgrade/grpc);
    #   hysteria2 / REALITY / 裸 TCP / 无加密 / Shadowsocks 一律不加。
    #
    # 非交互: --tag 直接落 opts["tag"] (语法/前缀/重复在 mk_ni_validate 与
    # mk_parse_args 里已经验过, 这里只负责赋值)。
    local tag
    if [[ -n "${MK_ARG_TAG:-}" ]]; then
        tag="$MK_ARG_TAG"
        _g "  节点 tag (--tag): $tag"
    else
        local _n; _n=$(x_next_index "$proto" "$CONF_DIR" 2>/dev/null || echo 1)
        tag=$(x_node_tag "$proto" "$_n" "$sec" "$([[ "$tier" == *cdn* ]] && echo cdn)" "$tr")
    fi
    # 域名与证书 —— 证书方案是一等公民 (照 sing-box-core 的 sb_ask_cert 形状)
    #
    # ★ 原来这里只收一个域名, 从不给 cert_file/key_file → 生成的 TLS 入站
    #   **没有 certificates**。内核的表现最难查:
    #     xray run -test → Configuration OK; 真启动 → "started";
    #     而每次握手都失败: tls: no certificates configured
    #   实测 openssl s_client → no peer certificate available, curl https → 000。
    #   每一项面板做的检查都过, 节点永远连不上, 而屏幕上看不出缺什么。
    #
    # ★ 也不能只是"找不到就拒绝" —— 那会让没有证书的机器完全建不出 TLS 节点。
    #   SB 在这一层的设计是「永远有出路」: 扫描 → 手动 → 自签。
    #   三条路都通, 且每条都把**代价**说清楚 (自签=只有支持 pin 的客户端能连)。
    local domain="" cert_file="" key_file="" cert_trusted="" cert_pin=""
    if [[ "$sec" == "tls" ]]; then
        _mk_ask_cert_scheme || return $?
        domain="$MK_CERT_DOMAIN"
        cert_file="$MK_CERT_FILE"
        key_file="$MK_CERT_KEY"
        cert_trusted="$MK_CERT_TRUSTED"
        # 自签证书必须带 pin —— 否则客户端做正常校验必然失败 (自签不被信任),
        # 而表现是"配置全对、服务在跑、就是连不上"。
        if [[ "$cert_trusted" != "yes" ]]; then
            cert_pin=$(x_cert_client_pin "$cert_file" 1 1 2>/dev/null)
            if [[ -z "$cert_pin" ]]; then
                _e "  算不出自签证书的 pin —— 客户端将无法连接, 已中止"
                return 1
            fi
            _g "  客户端 pin (pinnedPeerCertSha256): ${cert_pin:0:16}…"
        fi

        # ★ CDN 档 + 自签 = 走不通。Cloudflare 回源时校验源站证书,
        #   自签会被拒 (与 SB 的 cdn_menu.sh 同一条判据)。
        #   在这里说清楚, 而不是等用户配完 nginx 发现 526。
        if [[ "$tier" == *cdn* && "$cert_trusted" != "yes" ]]; then
            echo >&2
            _e "  接入方式选了 CDN, 但证书是自签的 —— Cloudflare 不接受自签证书"
            _o "    CDN 回源要求源站证书由受信任 CA 签发 (Let's Encrypt 或 CF Origin)"
            _o "    可选:"
            _o "      ① 先在 菜单 5) 证书管理 里申请一张 $domain 的真证书, 再来建"
            _o "      ② 改用直连档 (自签 + 客户端 pin 是可行的, 只有 CDN 不行)"
            _o "      ③ 改用 REALITY 档 (不需要证书)"
            if (( MK_NI )); then
                # 非交互不能停在问句上 (stdin 是管道 → read 立刻 EOF → 会被当成
                # "拒绝"而建不出节点)。--yes 的语义就是"接受代价继续",
                # 代价已经写在上面几行了。
                _y "  非交互: 按 --yes 继续 —— 这条节点 CDN 回源大概率不通"
            else
                local _go=""
                read -rp "  仍要按自签继续 (CDN 回源会失败)? [y/N]: " _go || _go=""
                case "$_go" in
                    y|Y|yes|YES) _y "  已按你的要求继续 —— 这条节点 CDN 回源大概率不通" ;;
                    *) _o "  已取消, 没有创建任何文件"; return 1 ;;
                esac
            fi
        fi
    fi

    # 非 TLS 协议也可能需要域名：nginx 档的 deploy.plan 要用它挂站点。
    # 以前 domain 只在 sec=tls 分支里赋值，于是 socks/http 这类 sec=none 的
    # 节点一选 --tier nginx 就报"缺少域名"，而 --domain 明明已经给了。
    if [[ -z "$domain" && -n "${MK_ARG_DOMAIN:-}" && "$tier" == "nginx" ]]; then
        domain="$MK_ARG_DOMAIN"
    fi


    # ---- 加密增强: 现调内核生成成对密钥 ----
    #
    # ★ 密钥必须**在这一刻生成**, 不能预置进表里。
    #   每台服务器的密钥必须独一无二; 预置等于把一把所有用户共用的私钥
    #   写进公开仓库。
    local XBIN; XBIN=$(_mk_xray_bin)
    local mk_dec="" mk_cli_enc="" mldsa_seed="" mldsa_verify=""
    if [[ ",$enh," == *",mlkem,"* || "$enh" == "mlkem" ]]; then
        local _ve=""
        [[ -n "$XBIN" ]] && _ve=$("$XBIN" vlessenc 2>/dev/null)
        # ★ 这两行是**一对**, 必须来自同一次生成, 而且**不能混用**:
        #
        #     "decryption": "mlkem768x25519plus.native.600s.<服务端私钥>"  → 服务端用
        #     "encryption": "mlkem768x25519plus.native.0rtt.<客户端公钥>"  → 客户端用
        #
        #   以前只取了 decryption, 然后把**同一个串**写进客户端产物 ——
        #   客户端拿服务端私钥去握手, 必然连不上。客户端那一侧的两种表现:
        #       mihomo:  proxy 0: invaild vless encryption value: …600s.…
        #                (它只认 0rtt 那种客户端形态)
        #       Xray  :  握手失败
        #   而服务端片段是对的, 面板上也一片正常 —— 典型"配好了就是连不上"。
        #   取的时候两个都取, 谁用谁的那一份。
        if [[ -n "$_ve" ]]; then
            mk_dec=$(printf '%s\n' "$_ve" \
                     | grep -o '"decryption"[[:space:]]*:[[:space:]]*"[^"]*"' | tail -1 | cut -d'"' -f4)
            mk_cli_enc=$(printf '%s\n' "$_ve" \
                     | grep -o '"encryption"[[:space:]]*:[[:space:]]*"[^"]*"' | tail -1 | cut -d'"' -f4)
        fi
        if [[ -n "$mk_dec" && -n "$mk_cli_enc" ]]; then
            _g "  已生成 ML-KEM-768 会话密钥对 (服务端 decryption + 客户端 encryption, 一次生成)"
        else
            _e "  要 ML-KEM-768 但取不到密钥对 —— 降级为普通 VLESS"
            _y "        vlessenc 需要内核 >= 26.3.27; 面板的 xrayls 太旧就没有这个子命令"
            mk_dec=""; mk_cli_enc=""
        fi
    fi
    # ★ mldsa65 **只调一次**。它每次都生成一整套新密钥 —— 分两次调 Seed 和
    #   Verify 会拿到两对**不同**的密钥, 而它们必须出自同一次生成。
    #   第一版就是这么写的, 配置能过 -test, 握手时签名对不上, 节点静默失效。
    if [[ ",$enh," == *",mldsa65,"* || "$enh" == "mldsa65" ]]; then
        local _ml=""
        [[ -n "$XBIN" ]] && _ml=$("$XBIN" mldsa65 2>/dev/null)
        mldsa_seed=$(printf '%s\n' "$_ml"   | sed -n 's/^Seed:[[:space:]]*//p'   | head -1)
        mldsa_verify=$(printf '%s\n' "$_ml" | sed -n 's/^Verify:[[:space:]]*//p' | head -1)
        if [[ -n "$mldsa_seed" && -n "$mldsa_verify" ]]; then
            _g "  已生成 ML-DSA-65 签名密钥对 (xray mldsa65)"
        else
            _e "  要 ML-DSA-65 但取不到密钥对 —— 降级为普通 REALITY"
            mldsa_seed=""; mldsa_verify=""
        fi
    fi

    # ---- 回落 (fallbacks) ----
    #
    # ★ 只在 **TLS** 入站上有意义, 所以 REALITY 档不问 —— REALITY 有自己的
    #   回落机制 (realitySettings.target), 两套混用没有意义。
    #
    # ★ 屏幕上的说明必须写清"它到底解决什么": 开了回落之后, **任何**能过
    #   TLS 握手的连接都会被看成一个正常访客 —— 长得像 VLESS 的走代理,
    #   不像的 (浏览器、扫描器) 转去你的网站。所以那个网站**必须真的在跑**,
    #   否则探测者会拿到一个 502 的"网站", 比不开还显眼。
    local fallback_port=""
    [[ "$sec" == "tls" && -n "$mk_dec" ]] && \
        _o "    (已启用 ML-KEM 会话加密 —— 内核不允许它与回落同时存在, 本次跳过回落选项)"
    # Nginx 档位下 TLS 由 nginx 终结，Xray 入站是明文 127.0.0.1；
    # 此时问 Xray fallback 毫无意义（没有 TLS 可回落），抗探测由 nginx
    # 站点自己承担。只有 CDN 直连、Xray 自己终结 TLS 时才问。
    # ★ 会话加密 (ML-KEM) 命中时**不问**: 内核里
    #     VLESS settings: "fallbacks" can not be used together with "decryption"
    #   是硬互斥, 让用户选一个注定被丢掉/打挂整机 confdir 的开关没有意义。
    if [[ "$sec" == "tls" && "$tier" != "nginx" && -z "$mk_dec" \
          && ( "$proto" == "vless" || "$proto" == "trojan" ) ]]; then
        echo >&2
        _y "  回落 (fallbacks) —— 不像本协议的流量转到哪?"
        _o "    效果: 普通浏览器/扫描器打这个端口, 看到的是你的**真实网站**;"
        _o "          只有真客户端才走代理。抗主动探测最有效的一招。"
        _o "    前提: 那个网站必须真的在跑, 否则探测者会拿到 502 —— 比不开还显眼。"
        printf "    %s 1) 不回落%s (默认, 最省事)\n" "$_CYN" "$_RST" >&2
        printf "    %s 2) 转到一个本机端口%s (例如网站跑在 8080)\n" "$_CYN" "$_RST" >&2
        local _fbc=""
        if [[ "${X_BATCH:-0}" == "1" || ! -t 0 ]]; then
            _fbc="${MK_FALLBACK_PORT:+2}"
        else
            read -rp "  选择 [1-2, 回车=1]: " _fbc || _fbc=""
        fi
        case "${_fbc:-1}" in
            2)
                if [[ -n "${MK_FALLBACK_PORT:-}" ]]; then
                    fallback_port="$MK_FALLBACK_PORT"
                else
                    read -rp "  回落端口 (如 8080): " fallback_port || fallback_port=""
                    fallback_port="${fallback_port// /}"
                fi
                if [[ -n "$fallback_port" ]]; then
                    if [[ "$fallback_port" =~ ^[0-9]+$ ]] && \
                       ! ss -lnt 2>/dev/null | grep -qE "[:.]${fallback_port}[[:space:]]"; then
                        _y "  注意: 本机 127.0.0.1:$fallback_port 上**现在没有服务在听**"
                        _o "        (如果网站用 systemd/docker 跑在别的命名空间, 这条可能误报)"
                        read -rp "  仍然使用这个端口? [y/N]: " _go || _go=""
                        case "$_go" in y|Y|yes|YES) ;; *) fallback_port=""; _o "  已改为不回落";; esac
                    fi
                    _g "  回落: 非本协议流量 → 127.0.0.1:$fallback_port"
                fi
                ;;
        esac
    fi

    # ---- REALITY 的伪装目标 (dest/sni) ----
    #
    # ★ 与密钥同等重要, 而且必须在拼 opts **之前**取好 (下面 python 会读
    #   MK_DEST)。空 target 是内核硬错误, 还会拖垮整份 confdir —— 见
    #   _mk_reality_dest 顶部的说明 (审计 X-01)。
    MK_DEST=""
    if [[ "$sec" == "reality" ]]; then
        if ! MK_DEST=$(_mk_reality_dest); then
            # ★ _mk_reality_dest 跑在命令替换里 (子 shell): 它在里面设的
            #   MK_ERR_MSG 传不回来, 所以失败理由必须**在这里**再写一次。
            #[ -n "${MK_ERR_MSG}" ] || MK_ERR_MSG=...
            [[ -n "$MK_ERR_MSG" ]] || MK_ERR_MSG="REALITY 需要伪装域名: 给 --dest 或 --domain"
            # 非交互下"没有伪装目标"是调用方输入缺项 (--dest/--domain),
            # 用 2 而不是 1: 调用方要能区分"参数没给全"和"我们内部崩了"。
            (( MK_NI )) && return 2
            return 1
        fi
        _g "  伪装域名 (target/SNI): $MK_DEST"
        _o "    REALITY 会把非本协议的握手转发到 $MK_DEST:443, 借它的证书伪装。"
    fi

    # ---- 本机对外地址 (客户端要连的地址) ----
    #
    # ★ 这是**另一个**字段, 不是上面的 MK_DEST。dest 是伪装目标 (别人的
    #   站点), 对外地址是客户端真正要连的本机地址。以前只把 dest 交给
    #   deploy.py, REALITY 档又没有 domain 可用, 于是分享元数据里的 host
    #   落成了伪装域名 —— 客户端全部连到 grafana.com (报告 §7 F-4)。
    #   取不到就空着交给下游: deploy.py 对 REALITY**明确报错**, 其它档位
    #   由发送侧拒发并说明原因。绝不拿伪装域名顶替。
    MK_SERVER_ADDR=$(_mk_server_addr || true)
    if [[ -n "$MK_SERVER_ADDR" ]]; then
        _g "  本机对外地址 (客户端要连的): $MK_SERVER_ADDR"
    elif [[ "$sec" == "reality" ]]; then
        _y "  取不到本机对外地址 —— REALITY 会因此拒绝生成 (伪装域名不能顶替它)"
        _o "    给法: XRAY_PUBLIC_IP=<公网地址>, 或在 install_info.env 写 link_ip=<公网地址>"
    fi

    # python 侧拼 opts, 避免在 bash 里拼 JSON (引号地狱)
    local opts_json
    [[ ",$enh," == *",ech,"* ]] && mk_ech="1"   # 预置自带 (如预置⑤) 也算
    opts_json=$(MK_PROTOCOL="$proto" MK_TRANSPORT="$tr" MK_SECURITY="$sec" \
                MK_TAG="$tag" MK_PORT="$port" MK_CRED="$cred" \
                MK_DOMAIN="$domain" MK_TIER="$tier" \
                MK_CERT_FILE="$cert_file" MK_KEY_FILE="$key_file" MK_CERT_PIN="$cert_pin" \
                MK_FALLBACK_PORT="$fallback_port" MK_ENH="$enh" \
                MK_FALLBACKS="${MK_FALLBACKS:-}" \
                MK_CERT_TRUSTED="$cert_trusted" \
                MK_DECRYPTION="$mk_dec" MK_CLIENT_ENC="$mk_cli_enc" \
                MK_MLDSA_SEED="$mldsa_seed" MK_MLDSA_VERIFY="$mldsa_verify" \
                MK_XHTTP_MODE="$xhttp_mode" MK_ECH="$mk_ech" \
                MK_DEST="${MK_DEST:-}" MK_SERVER_ADDR="${MK_SERVER_ADDR:-}" \
                MK_FINGERPRINT="${MK_ARG_FINGERPRINT:-}" \
                MK_UP_MBPS="${MK_ARG_UP_MBPS:-}" MK_DOWN_MBPS="${MK_ARG_DOWN_MBPS:-}" \
                MK_OBFS="${MK_ARG_OBFS:-}" MK_OBFS_PW="${MK_ARG_OBFS_PW:-}" \
                MK_MPORT="${MK_ARG_MPORT:-}" \
                MK_MASQ_TYPE="${MK_ARG_MASQ_TYPE:-}" MK_MASQ_VALUE="${MK_ARG_MASQ_VALUE:-}" \
                python3 - <<'PY'
import json, os, sys
proto = os.environ["MK_PROTOCOL"]; cred = os.environ.get("MK_CRED", "")
opts = {"protocol": proto, "transport": os.environ["MK_TRANSPORT"],
        "security": os.environ["MK_SECURITY"], "tag": os.environ["MK_TAG"],
        "port": int(os.environ["MK_PORT"]), "tier": os.environ["MK_TIER"]}
d = os.environ.get("MK_DOMAIN", "")
if d: opts["domain"] = d
# ★ TLS 入站的证书必须一起传下去。只给域名不给证书 = 入站没有 certificates,
#   内核启动成功但每次握手都失败 (tls: no certificates configured)。
#   没有这两个字段时 node_build 不会写 tlsSettings.certificates。
_cf = os.environ.get("MK_CERT_FILE", ""); _kf = os.environ.get("MK_KEY_FILE", "")
if _cf and _kf:
    opts["cert_file"] = _cf; opts["key_file"] = _kf
    # TLS 加固：只在 Xray 自己终结 TLS 时加。
    if os.environ["MK_SECURITY"] == "tls" and os.environ.get("MK_TIER") != "nginx":
        opts["reject_unknown_sni"] = True
        opts["ocsp_stapling"] = 3600
# 自签: pin 只发给**客户端** (分享链接 / mihomo YAML), 不写进服务端片段的
# tlsSettings —— 那里没有这个语义, 写了是噪音。
_fb = os.environ.get("MK_FALLBACK_PORT", "").strip()
if _fb:
    opts["fallback_port"] = _fb
# ★ 多路回落 (契约 R2-3 §3.2): MK_FALLBACKS = **JSON 数组文本**, 每条
#   {dest,name,alpn,path,xver}。数组顺序**原样**透传（内核按 (name,alpn,path)
#   三级精确匹配, 不是按顺序 —— 见 docs/PCC-INTEGRATION.md §12.5）——
#   校验/归一化只有一份真源 (conf/lib/node_build.py:_fallbacks), 不在 bash
#   里再写第二份口径。上面那个 MK_FALLBACK_PORT 是老字段, 生成器会把它
#   等价**追加到数组末尾** (不覆盖)。
#   解析失败必须当场说清楚: 否则 opts 里就悄悄少了一个字段, 调用方以为
#   "写了 3 条回落"而片段里一条都没有 (本项目最难查的那类缺陷)。
_fbs = os.environ.get("MK_FALLBACKS", "").strip()
if _fbs:
    try:
        _parsed = json.loads(_fbs)
    except Exception as _e:
        sys.stderr.write("MK_FALLBACKS 不是合法 JSON: %s\n" % _e)
        raise SystemExit(1)
    if not isinstance(_parsed, list):
        sys.stderr.write("MK_FALLBACKS 必须是 JSON 数组, 得到 %s\n"
                         % type(_parsed).__name__)
        raise SystemExit(1)
    opts["fallbacks"] = _parsed
_pin = os.environ.get("MK_CERT_PIN", "")
if _pin:
    opts["cert_pin"] = _pin
    opts["self_signed"] = (os.environ.get("MK_CERT_TRUSTED", "") != "yes")
# 后量子/签名密钥对 (由 mknode 在建节点那一刻用 xray vlessenc / mldsa65 生成)
# 服务端用 decryption, 客户端用 encryption —— 一对, 不能混
_d = os.environ.get("MK_DECRYPTION", "")
if _d: opts["encryption"] = _d
_ce = os.environ.get("MK_CLIENT_ENC", "")
if _ce: opts["client_encryption"] = _ce
_ms = os.environ.get("MK_MLDSA_SEED", "")
if _ms: opts["mldsa65_seed"] = _ms
_mv = os.environ.get("MK_MLDSA_VERIFY", "")
if _mv: opts["mldsa65_verify"] = _mv
_xm = os.environ.get("MK_XHTTP_MODE", "")
if _xm: opts["xhttp_mode"] = _xm
# ECH 标记 (预置⑤)。注意它**不是**"给服务端生成一对 ECH 密钥" ——
# 走橙云时 ECH 由 Cloudflare 边缘终结, 源站不该有那份私钥。
# 这个标记的作用是: 让客户端产物带上可用的 ECHConfigList (见 deploy.plan)。
if os.environ.get("MK_ECH", "") == "1":
    opts["ech"] = True
if proto in ("vless", "vmess"):
    opts["uuid"] = cred
    # ★ flow 只在**裸 TCP** 上加。
    #   原来是对任何 security==reality 的档位一律塞 xtls-rprx-vision,
    #   于是 reality+xhttp / reality+grpc 也带上了它。而 Vision 的意义在于
    #   "TCP 全流量直接透传", 套在 HTTP 类传输上自相矛盾 —— 内核 -test **不拦**
    #   (它只查 flow 这个名字合不合法), 于是用户拿到一个"配好了、校验通过、
    #   就是慢/连不上"的节点。sing-box 面板专门写了 sb_flow_conflict() 拦这个
    #   组合, 这里对齐。
    # 预置表第 6 列 enh=vision：VLESS TCP/TLS+Vision 也要 flow。
    # 仍然只在裸 TCP 上加（XHTTP/gRPC 上 Vision 自相矛盾）。
    _enh = os.environ.get("MK_ENH", "")
    if (proto == "vless" and opts["transport"] in ("raw", "tcp")
            and (opts["security"] == "reality" or "vision" in _enh)):
        opts["flow"] = "xtls-rprx-vision"
elif proto in ("trojan", "hysteria2"):
    opts["password"] = cred
elif proto == "shadowsocks":
    m, _, pw = cred.partition("|")
    opts["method"] = m; opts["password"] = pw
elif proto in ("socks", "http"):
    # ★ 只传"要认证"这一位是不够的: 内核的认证表来自
    #   settings.accounts[{user,pass}] (socks.go:30-59 / http.go:25-47),
    #   只写 auth:"password" 会得到一张**空**认证表 —— 谁认证都失败, 而
    #   `-test` 完全放行 (没账号不是配置错误)。见审计 X-05。
    if cred:
        opts["auth"] = "password"
        _u, _sep, _p = cred.partition("|")
        opts["username"] = _u
        opts["password"] = _p
# REALITY 的伪装目标 (dest/sni)。由 mknode 用 domains.sh 取好传进来 ——
# 这里只负责落进规格, 空值会让内核拒绝整份 confdir (见 _mk_reality_dest)。
_dst = os.environ.get("MK_DEST", "").strip()
if _dst:
    opts["dest"] = _dst if ":" in _dst else _dst + ":443"
    if not opts.get("sni"):
        opts["sni"] = _dst
# ★ 本机对外地址 (客户端要连的地址) —— 与上面的 dest/sni (伪装目标) 无关。
#   deploy.py 用它写分享元数据里的 host; REALITY 档没有 domain 可用, 少了
#   这个字段 host 就会落成伪装域名 (报告 §7 F-4)。空值不写, 让 deploy 自己
#   按 install_info.env 兜底 / 报错 —— 在这里编一个地址比不写更糟。
_sa = os.environ.get("MK_SERVER_ADDR", "").strip()
if _sa:
    opts["server_addr"] = _sa
# 客户端 uTLS 指纹 (仅 TLS/REALITY 的 vless/vmess/trojan; 上面已校验适用性)
_fp = os.environ.get("MK_FINGERPRINT", "").strip()
if _fp:
    opts["fingerprint"] = _fp
# 逐节点 Hysteria2 带宽 (Mbps) —— 写进分享元数据, 客户端 YAML 优先用它
for _k, _e in (("upmbps", "MK_UP_MBPS"), ("downmbps", "MK_DOWN_MBPS")):
    _v = os.environ.get(_e, "").strip()
    if _v:
        try:
            opts[_k] = int(_v)
        except ValueError:
            sys.stderr.write("%s 不是整数: %s\n" % (_k, _v))
            raise SystemExit(1)
# Hysteria2 混淆 (finalmask.udp.salamander) / 端口跳跃 / 伪装
_obfs = os.environ.get("MK_OBFS", "").strip().lower()
if _obfs == "salamander":
    _pw = os.environ.get("MK_OBFS_PW", "").strip()
    if _pw:
        opts["hy2_obfs"] = "salamander"
        opts["hy2_obfs_password"] = _pw
_mport = os.environ.get("MK_MPORT", "").strip()
if _mport:
    opts["mport"] = _mport
_mt = os.environ.get("MK_MASQ_TYPE", "").strip().lower()
_mv = os.environ.get("MK_MASQ_VALUE", "").strip()
if _mt:
    opts["masquerade_type"] = _mt
    if _mt in ("string", "file", "proxy"):
        opts["masquerade_value"] = _mv
print(json.dumps(opts, ensure_ascii=False))
PY
    ) || { _e "  组装规格失败"; return 1; }

    # ---- REALITY 需要的公钥/私钥 ----
    #
    # ★ 自动生成 (照 batch.sh:875-905), 不再逼用户手抄 `xray x25519` 的两行输出。
    #   取值顺序见 _mk_reality_keypair: 显式给(--reality-key/--reality-pub 或
    #   MK_REALITY_* / X_BATCH_REALITY_*) → 内核现生成 → 都没有才回退手抄。
    #   非交互下"都没有"直接报 3 (UNSUPPORTED): 让调用方知道该给什么, 而不是
    #   卡在一个不会有人回答的 read 上 (stdin 是管道时 read 立刻 EOF)。
    if [[ "$sec" == "reality" ]]; then
        local pk="" pb="" kp
        kp=$(_mk_reality_keypair)
        if [[ -n "$kp" ]]; then
            pk="${kp%%$'\t'*}"
            pb="${kp#*$'\t'}"
            _g "  已自动生成 REALITY 密钥对 (xray x25519), 不需要手抄"
        elif (( MK_NI )); then
            _e "  REALITY 需要密钥对, 但本机内核给不出 x25519"
            _o "    给法: --reality-key <私钥> --reality-pub <公钥>"
            _o "          (或 MK_REALITY_PRIVATE_KEY / MK_REALITY_PUBLIC_KEY)"
            MK_ERR_MSG="REALITY 密钥对生成失败: 内核没有 x25519 子命令, 请给 --reality-key/--reality-pub"
            return 3
        else
            _y "  REALITY 需要密钥对。公钥必须与私钥配对, 且会写进分享链接。"
            _o "    (本机内核给不出 x25519, 只能手抄: xray x25519)"
            read -rp "  私钥 (私钥文件路径或直接粘贴): " pk
            [[ -z "$pk" ]] && { _e "  REALITY 需要私钥"; return 1; }
            read -rp "  公钥 (对应公钥, 分享链接要用): " pb
            [[ -z "$pb" ]] && { _e "  REALITY 需要公钥, 否则分享链接会被客户端静默丢弃"; return 1; }
        fi
        # ★ 这里原来写的是 `import json,sys`, 下一行却用了 os.environ ——
        #   NameError, python 非零退出, 命令替换拿到**空串**, 于是 opts_json
        #   被静默清空。接着 deploy.py 报的却是:
        #       缺少必填参数: --protocol, --transport, --security
        #   看着像规格拼错了, 实际是少一个 import。而这条路径是"用预置创建
        #   REALITY 节点", 也就是说**从预置向导建 REALITY 节点从来没成功过**
        #   (面板菜单 7 的 Reality.sh 是另一条路, 所以一直没被发现)。
        local _new_opts
        _new_opts=$(MK_PK="$pk" MK_PB="$pb" python3 -c "
import json,sys,os
o=json.loads(sys.argv[1]); o['private_key']=os.environ['MK_PK']; o['public_key']=os.environ['MK_PB']
print(json.dumps(o,ensure_ascii=False))" "$opts_json") || _new_opts=""
        # 非空校验: 同理, 这类"重写整份规格"的步骤失败时必须显式报错,
        # 不能拿着空串往下走 —— 那样报错信息会指向完全无关的地方。
        if [[ -z "$_new_opts" ]]; then
            _e "  拼装 REALITY 密钥对时出错, 已中止 (没有创建任何文件)"
            MK_ERR_MSG="REALITY 密钥对拼装失败 (内部错误)"
            return 1
        fi
        opts_json="$_new_opts"
    fi

    # ---- 落盘 ----
    #
    # ★ `--apply` 必须给。这一段原来挂着"落盘"的注释, 实际**没有 --apply** ——
    #   于是 deploy.py 走的是 `_print_plan()` 预演分支: 把片段打印到屏幕上,
    #   退出码 0, mknode 接着打印「完成。菜单 6 重启服务后生效。」
    #   **而磁盘上一个文件都没写。**
    #
    #   现象最难查: 屏幕上有完整的 JSON、有"完成"、没有任何报错, 用户回到菜单
    #   却发现节点不存在 —— 只会以为是自己哪一步点错了, 再走一遍。
    #   (接手审计时用 pty 真按键走到最后一步才发现: 沙箱产物 0 个。)
    local plan_py
    if [[ -r "$_MK_DIR/lib/deploy.py" ]]; then plan_py="$_MK_DIR/lib/deploy.py"
    else plan_py="$(_mk_lib deploy.py)" || return 1
              _MK_TMP+=("$plan_py"); fi

    # ★ 输出先落一份到临时文件再转 stderr, 为的是失败时能把**deploy.py 的原文**
    #   带进 MK_ERR_MSG (--json 时调用方只能看到一行 JSON; 让它看到"CDN 档位下
    #   裸 TCP + 无加密不可用"这种具体理由, 而不是一句"创建失败")。
    local _dlog rc
    _dlog=$(mktemp -t mknode-deploy.XXXXXX 2>/dev/null) || _dlog=""
    if [[ -n "$_dlog" ]]; then
        python3 "$plan_py" --config-json "$opts_json" \
                --conf-dir "$CONF_DIR" --share-dir "$SHARE_DIR" --apply >"$_dlog" 2>&1
        rc=$?
        sed 's/^/  /' "$_dlog" >&2
    else
        python3 "$plan_py" --config-json "$opts_json" \
                --conf-dir "$CONF_DIR" --share-dir "$SHARE_DIR" --apply 2>&1 | sed 's/^/  /' >&2
        rc=${PIPESTATUS[0]}
    fi
    if (( rc != 0 )); then
        # 规划阶段就不可行 (端口/域名/传输组合) 属于**调用方参数问题** → 2;
        # 落盘/校验/nginx 阶段的失败是内部问题 → 1。
        local _why=""
        if [[ -n "$_dlog" ]]; then
            # "不可行" 后面还有几行 "  - 理由" (理由本身是多行的), 一起带上,
            # 否则调用方只拿到一个冒号。
            _why=$(awk '/不可行/{f=1;n=0} f&&n<5{print;n++}' "$_dlog" 2>/dev/null \
                   | tr '\n' ' ' | tr -s ' ' | cut -c1-400)
            [[ -n "$_why" ]] || _why=$(grep -v '^[[:space:]]*$' "$_dlog" 2>/dev/null \
                                       | tail -3 | tr '\n' ' ' | cut -c1-400)
        fi
        [[ -n "$_dlog" ]] && rm -f "$_dlog"
        _e "  未创建"
        MK_ERR_MSG="未创建: ${_why:-deploy.py 退出码 $rc}"
        # 只有非交互才把"规划不可行"改判成 2 (调用方要能区分参数问题);
        # 交互路径保持原样返回 deploy.py 的退出码 —— 不改变菜单的手感。
        if (( MK_NI )) && [[ "$_why" == *不可行* ]]; then
            MK_ERR_MSG="组合不可行: ${_why}"
            return 2
        fi
        return "$rc"
    fi
    [[ -n "$_dlog" ]] && rm -f "$_dlog"

    # ★ 落盘之后**回头看一眼文件在不在** —— 不拿退出码当成功。
    #   "退出码 0 但什么都没写"正是上面那个缺陷的形态, 而它骗过了所有人。
    #   片段写没写成, 只有 stat 说了算。
    local _tag _frag
    _tag=$(printf '%s' "$opts_json" | python3 -c \
           'import json,sys; print(json.load(sys.stdin).get("tag",""))' 2>/dev/null)
    _frag="$CONF_DIR/${_tag:-?}.json"
    if [[ -n "$_tag" && -f "$_frag" ]]; then
        # ---- 写后复验: 用内核本人再过一遍 (deploy.py 已经跑过一次, 这里再跑
        #      一次是为了拿到**可引用的证据**, 并堵掉"本机没有内核 → deploy.py
        #      只警告 → 调用方把没校验过的片段当成功"这条缝) ----
        local _vres _vst _vwhy
        _vres=$(_mk_kernel_verify "$_frag" "$CONF_DIR" "$plan_py")
        _vst="${_vres%%$'\t'*}"
        _vwhy="${_vres#*$'\t'}"
        case "$_vst" in
            ok)
                MK_OUT_VERIFIED=1
                (( MK_NI )) && _g "  已用内核复验 (xray run -test): 通过" ;;
            bad)
                _e "  片段过不了内核校验 (xray run -test):"
                _e "    $_vwhy"
                MK_ERR_MSG="片段过不了内核 run -test: $_vwhy"
                return 1 ;;
            *)
                _y "  无法用内核复验 (找不到可用的 xray 二进制): $_vwhy"
                if (( MK_NI )); then
                    # 跳过 ≠ 成功: 没校验过的片段不能当"创建成功"交付给调用方。
                    _e "  非交互: 无内核可校验 = 不视为创建成功 (片段留在 $_frag)"
                    MK_ERR_MSG="片段已写入但无法用内核校验 (找不到 xray): $_vwhy"
                    return 1
                fi ;;
        esac
        MK_OUT_TAG="$_tag"
        MK_OUT_PROTO="$proto"
        MK_OUT_PORT="$port"
        MK_OUT_CONFIG="$(cd "$(dirname "$_frag")" && pwd)/$(basename "$_frag")"
        MK_OUT_SHARE="$SHARE_DIR/$_tag.json"
        _g "  完成。片段: $_frag"
        _g "  重启服务后生效: 菜单 8) 服务与配置 → 2) 校验配置并重载"
    else
        _e "  deploy.py 报了成功, 但片段不在: $_frag"
        _e "  没有创建成功 —— 请把上面几行完整贴出来"
        MK_ERR_MSG="deploy.py 报了成功, 但片段不在: $_frag"
        return 1
    fi
    return 0
}

cleanup() {
    [[ ${#_MK_TMP[@]} -gt 0 ]] && rm -f "${_MK_TMP[@]}"
    [[ -n "${MK_ERR_FILE:-}" ]] && rm -f "$MK_ERR_FILE"
}
trap cleanup EXIT

# 无参数 → mk_run (原交互菜单, 与改动前完全一致);
# 有参数 → 非交互前端 (PCC server node create 走这条)。
[[ "${BASH_SOURCE[0]:-$0}" == "$0" ]] && mk_main "$@"