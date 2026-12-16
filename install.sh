#!/usr/bin/env bash
# =============================================================
# xray--core 安装引导
#
#   bash <(curl -fsSL <仓库>/install.sh)              # 选择 服务端 / 客户端
#   bash <(curl -fsSL <仓库>/install.sh) server       # 直接进服务端面板
#   bash <(curl -fsSL <仓库>/install.sh) client       # 直接装/进客户端
#   bash <(curl -fsSL <仓库>/install.sh) uninstall    # 卸载(服务端 / 客户端 二选一)
#   bash <(curl -fsSL <仓库>/install.sh) --status     # 只报告状态
#   bash <(curl -fsSL <仓库>/install.sh) server update   # 更新服务端(内核按需+面板/脚本)再进
#
#   ---- 非交互 / 自动化 ----
#   bash install.sh --mode install   [--role server|client] [--yes|--non-interactive]
#   bash install.sh --mode update    [--role server|client] [--yes|--non-interactive]
#   bash install.sh --mode uninstall [--role server|client] --yes [--keep-data] [--dry-run]
#   (--yes / --non-interactive 都跳过确认、不进入交互面板；失败返回非零)
#
#   ---- 面板自身 (更新 / 回退) ----
#   bash <(curl -fsSL <仓库>/install.sh) update-panel     # 手动更新面板脚本
#   bash <(curl -fsSL <仓库>/install.sh) panel-rollback   # 回退到上一个版本
#   bash <(curl -fsSL <仓库>/install.sh) panel-status     # 看当前版本与备份
#
#   进服务端面板时会**自动**比对一次远端 (可用 XRAY_NO_UPDATE=1 跳过,
#   时限 XRAY_UPDATE_BUDGET 默认 20 秒; 连不上就用本机这份继续进)。
#   面板自身的更新/回退入口在 install.sh（update-panel / panel-rollback /
#   panel-status），面板菜单是 kctl 薄壳、不含自更新项。
#
# ★ 为什么要有这个入口 (借鉴 mihomo--core / sing-box-core):
#
#   X 原来有两个入口, 互不知道对方存在:
#       服务端   xray-panel.sh
#       客户端   Client/l.sh
#   用户拿到一个仓库地址, 得先知道"我要装哪个、该跑哪个脚本"。两个内核
#   都是**一个引导脚本 + 角色参数**, 这里对齐。
#
# =============================================================
# ★ 取文件的策略 —— 分两种, 别混:
#
#   A) 面板之外的脚本 (客户端 l.sh / 卸载脚本 ...): **本地优先, 远端兜底**。
#      原来的写法是"只走远端": 4 个镜像 × 每源重试 2 次 × 25 秒 = 最坏 **200 秒**
#      停在那儿不动, 失败就直接 die。用户的要求是:
#
#          「如果连接不上, GitHub 更新不了的时候, 它应该就用自己的,
#            不应该停在那边」
#
#      所以三条规矩:
#        1. 本机已经有能用的那份 → 直接用它, **一次网络都不发**。
#        2. 本地没有才去下载; 远端挂了且本地有 → 退回本地, 明确告诉用户
#           "这是本地那份, 更新没成功", 但**照常继续**。
#        3. 远端拿到的文件先验一下是不是真脚本 —— 404 的 HTML 页存成 .sh,
#           后面报的是语法错误, 跟网络八竿子打不着, 极难查。
#
#   B) **面板脚本本身 (xray-panel.sh): 先比对, 再决定用哪份**。
#      "本地优先"对它在**事实上是错的** —— 本机躺着的那份正是"上次装的那份",
#      用它等于永远不更新。2026-10-15 线上事故就是这么来的: 10-10 的旧面板
#      被优先采用, 旧面板里一个已修掉的缓存 bug 让整个子菜单点不动, 而
#      用户看到的现象是"GitHub 上是好的, 我这里坏"。
#      详见下面「面板自身」那一段。
#
#   C) **kctl.sh 既不属 A 也不属 B** —— 它是 PCC (kernelcli) 的 Core CLI 适配层,
#      必须**留在安装根**让别的进程按路径找到: 服务端 $SRV_ROOT/kctl.sh,
#      客户端 $CLI_PREFIX/kctl.sh。面板跑完就没了, 所以不能像面板那样只缓存。
#      原来它压根不在分发里 (V-00), 生产机上 PCC 的 CLI 通道整条不可用。
#      落地规矩: 失败只 warn、绝不删旧文件、绝不让安装失败。见「kctl 落地」。
# =============================================================

set -uo pipefail

# 颜色
RED=$'\033[31m'; GRN=$'\033[32m'; YEL=$'\033[33m'; CYN=$'\033[36m'
DIM=$'\033[2m'; RST=$'\033[0m'
[[ -t 1 ]] || { RED=""; GRN=""; YEL=""; CYN=""; DIM=""; RST=""; }

say()  { printf "  ${CYN}[--]${RST} %s\n" "$*"; }
tty_dim() { printf '%s' "$DIM"; }
tty_off() { printf '%s' "$RST"; }
ok()   { printf "  ${GRN}[OK]${RST} %s\n" "$*"; }
warn() { printf "  ${YEL}[!]${RST} %s\n" "$*"; }
err()  { printf "  ${RED}[X]${RST} %s\n" "$*"; }
die()  { err "$*"; exit 1; }

REPO_RAW_DEFAULT="${XRAY_RAW:-https://raw.githubusercontent.com/mi1314cat/xray--core/main}"
SRV_ROOT="${XRAY_BASE:-/root/catmi/xray}"
CLI_PREFIX="${XBD_PREFIX:-/opt/xray-browser-dialer}"

# 整条镜像链的总时限(秒)。到点就放弃去本地 —— "停在那边"比"慢一点"糟得多。
FETCH_BUDGET="${XRAY_FETCH_BUDGET:-75}"
FORCE_REMOTE=0

# ---- CLI / 非交互状态（由底部参数解析设置；函数里只读） ----
MODE=""                 # install | update | uninstall
ROLE=""                 # server | client
NONINTERACTIVE="${XRAY_NONINTERACTIVE:-0}"
YES="${XRAY_YES:-0}"
[[ "$NONINTERACTIVE" == "1" ]] && YES=1
KEEP_DATA=0
DRY_RUN=0
PURGE_BACKUPS=0
SERVER_UPDATE=0
INSTALL_LOG=""

TMP=""
cleanup() { [[ -n "$TMP" && -d "$TMP" ]] && rm -rf "$TMP"; }
trap cleanup EXIT

# ---------------------------------------------------------------- 本地副本
# 从仓库检出跑 (bash install.sh) 时, 脚本旁边就是全套 —— 这种情况下根本
# 不该联网。生产上装好的那份在 /root/xray-panel.sh 与 $SRV_ROOT 下。
# 存成**变量**而不是函数 —— 函数名当变量引用, 在 set -u 下是 unbound variable。
# 从仓库检出跑时它就是仓库根, 于是 xray-panel.sh / conf/ 全都在本地。
_SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)" \
    || _SELF_DIR="$(dirname "${BASH_SOURCE[0]:-$0}")"

# 本地副本在哪: 越靠前越权威。
# 生产上装好的面板落在 **/root/xray-panel.sh** —— 那是 SRV_ROOT (/root/catmi/xray)
# 的**祖父**目录, 只取一层 dirname 会落到 /root/catmi, 找不到它 (第一版就错在这)。
_local_roots() {
    local p1 p2 r seen=" "
    p1=$(dirname "$SRV_ROOT"); p2=$(dirname "$p1")
    for r in "$_SELF_DIR" "$SRV_ROOT" "$p1" "$p2" /root "$CLI_PREFIX"; do
        [[ -n "$r" && "$r" == "/" ]] && continue
        # 去重: 默认布局下这��目录会重合
        [[ "$seen" == *" $r "* ]] && continue
        seen="$seen$r "
        printf '%s\n' "$r"
    done
}

# <仓库相对路径> -> 打印本地绝对路径; 没有就返回 1
_local_find() {
    local rel="$1" r
    while IFS= read -r r; do
        [[ -n "$r" ]] || continue
        [[ -s "$r/$rel" ]] && { printf '%s' "$r/$rel"; return 0; }
    done < <(_local_roots)
    return 1
}

# 下回来的东西是不是真脚本。GitHub 的 404 / 反代拦截页都是 HTML,
# 存成 .sh 之后报的是 "syntax error near unexpected token", 看着像代码坏了。
_looks_like_script() {
    local f="$1" h
    [[ -s "$f" ]] || return 1
    h=$(head -c 200 "$f" 2>/dev/null)
    # 网页 / 404 / 反代拦截页。
    # ★ GitHub 的 404 返回的是纯文本 "404: Not Found" **不是 HTML** (实测),
    #   只挡 HTML 挡不住它 —— 存下一个 11 字节的 .sh, 后面报语法错误,
    #   跟网络八竿子打不着, 极难查。
    printf '%s' "$h" | grep -qiE '^[[:space:]]*(<!doctype|<html)' && return 1
    printf '%s' "$h" | grep -qiE '^[[:space:]]*(404:|403:|502:|error:|proxy error)' && return 1
    # 整个文件没有换行 —— 正常脚本不可能
    [[ "$(wc -l < "$f" 2>/dev/null)" -eq 0 ]] && return 1
    return 0
}

# ---------------------------------------------------------------- 取文件
_fetch() { # <仓库相对路径> <本地路径> [总时限秒]
    local rel="$1" dest="$2" budget="${3:-$FETCH_BUDGET}" base i start now left
    mkdir -p "$(dirname "$dest")" 2>/dev/null || return 1
    start=$(date +%s)
    for base in "$REPO_RAW_DEFAULT" \
                "https://ghproxy.net/$REPO_RAW_DEFAULT" \
                "https://gh-proxy.com/$REPO_RAW_DEFAULT" \
                "https://cdn.jsdelivr.net/gh/mi1314cat/xray--core@main" ; do
        # 整条链的总时限。到点立刻收手, 不再往下试。
        now=$(date +%s); left=$((budget - (now - start)))
        (( left <= 0 )) && break
        # 主站值得多试一次 (12 秒会把"首包慢但其实能通"的镜像误判成不通);
        # 镜像只试一次, 而且越靠后给的时间越短。
        local tries=1 to=12
        [[ "$base" == "$REPO_RAW_DEFAULT" ]] && tries=2
        (( $(echo "$base" | grep -c 'ghproxy\|gh-proxy\|jsdelivr') )) && to=8
        (( left < to )) && to=$left
        for (( i = 0; i < tries; i++ )); do
            if curl -fsSL --max-time "$to" "$base/$rel" -o "$dest.tmp" 2>/dev/null \
               && _looks_like_script "$dest.tmp"; then
                mv -f "$dest.tmp" "$dest"
                [[ "$base" == "$REPO_RAW_DEFAULT" ]] \
                    || say "主站不通, 用了镜像 $(printf '%s' "$base" | cut -d/ -f3)"
                return 0
            fi
        done
    done
    rm -f "$dest.tmp"
    return 1
}

# 取一份来用: 本地优先 → 远端 → 再退回本地。**任何情况下都不静默卡住。**
_get() { # <仓库相对路径> <目标路径>
    local rel="$1" dest="$2" src
    if [[ "$FORCE_REMOTE" == "0" ]] && src=$(_local_find "$rel"); then
        cp -f "$src" "$dest" 2>/dev/null && return 0
    fi
    if _fetch "$rel" "$dest"; then
        return 0
    fi
    # 远端没成 —— 回本地, 并明说这次没更新上
    if src=$(_local_find "$rel"); then
        cp -f "$src" "$dest" 2>/dev/null && {
            warn "远端取不到, 改用本机已有的那份: $src"
            return 0
        }
    fi
    return 1
}

# ---------------------------------------------------------------- 状态
# 装了没有的判据 —— 看**内核二进制在不在**, 而不是看某个具体文件名或 conf/ 是否非空。
#
# ★ 原来判的是 "$SRV_ROOT/config.json"（老安装器文件）→ 刚装完也报未安装；
#   后来退一步看 conf/ 非空 → 用户先放了节点片段但内核没装时，会被误判成
#   "已安装"从而跳过内核安装。真正代表服务端就绪的是 xrayls 可执行文件。
srv_installed() {
    [[ -x "$SRV_ROOT/xrayls" ]] && return 0
    [[ -x "$SRV_ROOT/bin/xray" ]] && return 0
    return 1
}
# 卸载/修复场景：目录里有它自己的任何标志就说明是我们这份安装（哪怕内核没装齐）
srv_present() {
    [[ -d "$SRV_ROOT" ]] || return 1
    [[ -x "$SRV_ROOT/xrayls" || -d "$SRV_ROOT/conf" || -f "$SRV_ROOT/config.json" || -d "$SRV_ROOT/.panel" ]]
}
cli_installed() { [[ -d "$CLI_PREFIX" ]]; }
srv_service()   { systemctl is-active xrayls 2>/dev/null || echo "inactive"; }

# ★ 远端版本**只在用户显式要看时**去问。
#   原来它在主菜单每一轮重画都跑一遍 —— 那就是 4×2×25 秒的挂起,
#   用户表现为"菜单打出来就卡住, 什么都点不动"。菜单必须能离线用。
_remote_version() {
    local f; f=$(mktemp) || return 1
    _fetch "VERSION" "$f" >/dev/null 2>&1 || { rm -f "$f"; return 1; }
    head -1 "$f" 2>/dev/null | tr -d '[:space:]'
    rm -f "$f"
}

check_update() {
    local rv
    printf '\n'
    if rv=$(_remote_version) && [[ -n "$rv" ]]; then
        ok "远端面板版本: $rv"
    else
        warn "查不到远端版本 (镜像链不通或超时) —— 本机已有的功能不受影响"
    fi
}

show_status() {
    printf '\n%s\n' "════ 当前状态 ════"
    if srv_installed; then
        ok "服务端已安装: $SRV_ROOT (xrayls: $(srv_service))"
    else
        say "服务端未安装"
    fi
    if cli_installed; then
        ok "客户端已安装: $CLI_PREFIX"
        [[ -x "$CLI_PREFIX/l.sh" ]] && say "  入口: $CLI_PREFIX/l.sh"
    else
        say "客户端未安装"
    fi
}

# =============================================================
# 面板自身: 进入前自动比对 + 备份 + 回退
#
# ★ 为什么必须有 (线上真实故障, 2026-10-15):
#
#   用户的机器上躺着一份 10-10 的 `/root/xray-panel.sh`, 而这次进来时面板
#   **没有自动更新** —— 因为原来 run_server 走的是 `_get`, 而 `_get` 的
#   第一条规矩是"本地优先": 它会先在 _local_roots (/root 就在里面) 里找到
#   那份旧面板, 复制过来就用, **一次网络都不发**。
#   于是:
#       · 面板永远是第一次装的那份, 后面推的功能一个都收不到;
#       · 旧面板里有个已经修掉的 bug (`f=$(xray_fetch ...)` 是子 shell,
#         `_XRAY_CACHE` 出了子 shell 就没了 → `$CACHE/lib/` 从来没铺过),
#         表现为一进子菜单就
#             [X] 取不到 /tmp/.xray-panel.XXXXXX/lib/print.sh —— 提示函数不可用
#         而用户看到的现象是"面板坏了, 但明明 GitHub 上是好的"。
#   更糟的是: 取下来的面板落在 `$TMP/xray-panel.sh`, 退出即删 ——
#   **什么都不会留下**, 所以下次进来还是那份旧的。手动 `server update`
#   只有那一次有效。
#
#   SB 在同一位置的做法是 auto_update: 进门先 fetch_soft → 有新版就换,
#   换之前 backup_scripts, 换完 scripts_sane 不过就 restore_scripts 回滚,
#   而且**任何一步失败都不许把人挡在面板外面**。这里照它的形状来, 只把
#   "git repo" 换成"托管副本 + 按内容比对"(X 不依赖 git)。
#
# ★ 与"本地优先"的关系:
#   本地优先的初衷是「GitHub 连不上时也能进面板」—— 那条继续成立, 只是
#   从"优先用本地"改成"先用本地兜底, 但照样花几秒问一次远端":
#       远端有新版 → 换新的 (备份旧的)
#       远端没响应 → 用本地这份, 明说"这次没更新上"
#   两边都不牺牲。
# =============================================================

PANEL_DIR="$SRV_ROOT/.panel"
PANEL_MANAGED="$PANEL_DIR/xray-panel.sh"
PANEL_PREV="$PANEL_DIR/prev"
# 进门那次检查的时限。**不能**用 FETCH_BUDGET (75 秒) —— 那是个安装预算,
# 而这里是"进面板前顺手看一眼", 让人对着黑屏等一分多钟是不能接受的。
PANEL_BUDGET="${XRAY_UPDATE_BUDGET:-20}"
PANEL_KEEP_PREV=5

panel_hash() { # 文件身份 (前 12 位)。比"版本号"可靠: 忘了改版本号也认得出来。
    local h
    h=$(md5sum "$1" 2>/dev/null | cut -d' ' -f1)
    [[ -n "$h" ]] || h=$(cksum "$1" 2>/dev/null | cut -d' ' -f1)
    printf '%s' "${h:0:12}"
}

panel_sane() { # 语法不过的面板会直接起不来 —— 而用户此刻正要进面板
    [[ -s "$1" ]] || return 1
    bash -n "$1" 2>/dev/null || return 1
    return 0
}

# 某个目录下的版本号 (取不到就打空 —— **不要**去别处兜底, 见 panel_label_of)
panel_ver_dir() {
    local f="$1/VERSION"
    [[ -s "$f" ]] || return 0
    head -1 "$f" 2>/dev/null | tr -d '[:space:]'
}

# ★ 这里以前会"到处找 VERSION": 先看托管目录, 再看脚本自己所在目录。
#   后果是**报出来的版本和实际跑的版本不是一回事** —— 实测: 从仓库检出跑
#   `install.sh panel-update`, 远端还是旧面板 (仓库刚加的 VERSION 还没推上去),
#   它却打了 "已更新面板脚本 → v3.0.0", 因为它在**本地仓库目录**里找到了
#   VERSION。给人看的版本号报错, 比不报更糟。
#   现在只有一个来源: **托管副本旁边那份 VERSION** (更新成功才会写)。
#   没有就报内容身份 (md5 前 12 位) —— 不好看, 但它一定是对的。
panel_ver() {
    local v; v=$(panel_ver_dir "$PANEL_DIR")
    [[ -n "$v" ]] && { printf '%s' "$v"; return 0; }
    [[ -s "$PANEL_MANAGED" ]] && { printf '身份 %s' "$(panel_hash "$PANEL_MANAGED")"; return 0; }
    return 0
}

# 某一份面板文件"是什么版本" —— 只认它**自己旁边**的 VERSION, 不跨目录借
panel_label_of() {
    local v; v=$(panel_ver_dir "$(dirname "$1")")
    [[ -n "$v" ]] && { printf 'v%s' "$v"; return 0; }
    printf '身份 %s' "$(panel_hash "$1")"
}

# 备份当前托管副本, 供回退。打印备份路径; 建不出来就打印空。
panel_backup() {
    [[ -s "$PANEL_MANAGED" ]] || { printf ''; return 1; }
    mkdir -p "$PANEL_PREV" 2>/dev/null || { printf ''; return 1; }
    local b="$PANEL_PREV/xray-panel.sh.$(date +%Y%m%d-%H%M%S)"
    cp -f "$PANEL_MANAGED" "$b" 2>/dev/null || { printf ''; return 1; }
    # 只留最近 N 份 —— 面板自己才 30KB, 但没上限的目录终会变成垃圾场
    ls -1t "$PANEL_PREV"/xray-panel.sh.* 2>/dev/null \
        | tail -n +$((PANEL_KEEP_PREV + 1)) | while IFS= read -r old; do
            rm -f "$old" 2>/dev/null
        done
    printf '%s' "$b"
}

# 自动比对并更新。返回 0=已更新  10=已是最新  2=取不到(网络/仓库)  3=没通过检查
# ★ **任何情况下都不 die** —— 更新失败只是"这次没更新成", 用本地版本继续才对。
panel_autoupdate() {
    local tmp="$TMP/panel.new" msg
    _fetch "VERSION" "$TMP/VERSION" "$PANEL_BUDGET" >/dev/null 2>&1 || true
    if ! _fetch "xray-panel.sh" "$tmp" "$PANEL_BUDGET"; then
        return 2
    fi
    _looks_like_script "$tmp" || return 2
    if ! panel_sane "$tmp"; then
        warn "新版面板没通过语法检查 (bash -n) —— 保留本机这份, 没有覆盖"
        return 3
    fi
    if [[ -s "$PANEL_MANAGED" ]] && cmp -s "$PANEL_MANAGED" "$tmp"; then
        return 10
    fi

    local bak=""
    if [[ -s "$PANEL_MANAGED" ]]; then
        bak=$(panel_backup)
        [[ -n "$bak" ]] || warn "备份失败 —— 仍要更新 (出问题就没法自动回退了)"
    fi
    mkdir -p "$PANEL_DIR" 2>/dev/null
    if ! cp -f "$tmp" "$PANEL_MANAGED" 2>/dev/null; then
        warn "新版面板落地失败, 继续用本机这份"
        return 3
    fi
    chmod +x "$PANEL_MANAGED" 2>/dev/null
    # 版本号是给人看的, 落了才有得看; 取不到不影响更新本身。
    # ★ 取不到时必须**把旧的删掉** —— 否则下一次会拿上一版的版本号来报当前
    #   这一份, 屏幕上就成了"版本没变, 其实内容变了"。
    if [[ -s "$TMP/VERSION" ]]; then
        cp -f "$TMP/VERSION" "$PANEL_DIR/VERSION" 2>/dev/null
    else
        rm -f "$PANEL_DIR/VERSION" 2>/dev/null
    fi
    if ! panel_sane "$PANEL_MANAGED"; then
        warn "落地后的面板没通过语法检查, 已回滚"
        [[ -n "$bak" ]] && cp -f "$bak" "$PANEL_MANAGED" 2>/dev/null \
            && ok "已回滚到更新前的版本"
        return 3
    fi
    # ★ 顺手把 install.sh 也存一份到托管目录。
    #   面板里的「回退到上一版」走的就是 install.sh —— 如果每次都现从 GitHub
    #   取, 那么"新版面板有问题想退回去"的时刻恰好也常常是"网络/仓库不太顺"
    #   的时刻, 最需要回退的人反而用不了回退。存一份本地的最稳。
    #   取不到不算失败 (面板本身已经更新好了), 只是回退要多走一次网络。
    _fetch "install.sh" "$PANEL_DIR/install.sh.new" "$PANEL_BUDGET" >/dev/null 2>&1 \
      && bash -n "$PANEL_DIR/install.sh.new" 2>/dev/null \
      && mv -f "$PANEL_DIR/install.sh.new" "$PANEL_DIR/install.sh" 2>/dev/null
    rm -f "$PANEL_DIR/install.sh.new" 2>/dev/null

    msg="已更新面板脚本 → $(panel_label_of "$PANEL_MANAGED")"
    [[ -n "$bak" ]] && msg="$msg   ${DIM}(旧版备份: $bak)${RST}"
    ok "$msg"
    return 0
}

# 非托管的历史副本 —— 用户手工 curl 到 /root 的那种。
# ★ 它的危害不是"占地方", 是**会被 _local_find 找到并当成正式版本跑**。
#   一旦托管副本存在, 它就该退休了; 这里只提醒, 不擅自删用户的东西。
panel_warn_stray() {
    local r f
    [[ -s "$PANEL_MANAGED" ]] || return 0
    while IFS= read -r r; do
        [[ -n "$r" ]] || continue
        f="$r/xray-panel.sh"
        [[ -s "$f" ]] || continue
        [[ "$f" == "$PANEL_MANAGED" ]] && continue
        # 安装根那份是本安装器自己落的兼容副本 (见 panel_land_root), 不是野副本
        [[ "$f" == "$PANEL_ROOT_COPY" ]] && continue
        # 从仓库检出跑的目录不算"历史副本" —— 那是你自己在跑的那份代码
        [[ "$(cd "$(dirname "$f")" 2>/dev/null && pwd)" == "$_SELF_DIR" ]] && continue
        # 与托管副本同内容的不算
        cmp -s "$f" "$PANEL_MANAGED" 2>/dev/null && continue
        warn "发现一份旧的手工副本: $f (不会再用它; 可自行删除)"
    done < <(_local_roots)
}

# 面板落点之二：$SRV_ROOT/xray-panel.sh（**安装根**，用户第一眼会找的地方）。
#
# ★ 为什么要有这一份（§F-2）：旧行为只把面板放 $SRV_ROOT/.panel/ 或 /tmp，
#   用户 `ls $SRV_ROOT` 看不到它，于是以为"没装"。现在两份都留：
#     · .panel/      托管/自动更新/回退继续用它（行为完全不变）
#     · $SRV_ROOT/   兼容副本，给人看、给人直接 `bash xray-panel.sh`
#   只增不删：写失败只 warn，绝不让"进面板"这件事失败。
PANEL_ROOT_COPY="$SRV_ROOT/xray-panel.sh"
panel_land_root() { # <源面板文件>
    local src="${1:-}" dst="$PANEL_ROOT_COPY" tmp b
    [[ -n "$src" && -s "$src" ]] || return 1
    # 语法不过的面板不往安装根落 —— 那会让人在安装根拿到一个起不来的文件
    panel_sane "$src" || { warn "面板源没通过语法检查, 不落安装根 ($src)"; return 1; }
    # 内容相同 → 一个字节都不写 (幂等；自动更新后这里会自然刷新)
    if [[ -s "$dst" ]] && cmp -s "$src" "$dst" 2>/dev/null; then
        return 0
    fi
    mkdir -p "$SRV_ROOT" 2>/dev/null \
        || { warn "安装根建不出来, 面板没落到 $dst"; return 1; }
    # 覆盖前留备份：安装根这份可能是用户手改过的
    if [[ -s "$dst" ]]; then
        b="$dst.bak-$(date +%Y%m%d-%H%M%S)"
        cp -f "$dst" "$b" 2>/dev/null && warn "安装根旧面板已备份: $b" || true
    fi
    tmp="$dst.kctl-tmp.$$"
    if cp -f "$src" "$tmp" 2>/dev/null && chmod 0755 "$tmp" 2>/dev/null \
       && mv -f "$tmp" "$dst" 2>/dev/null; then
        ok "面板已落到安装根: $dst"
        return 0
    fi
    rm -f "$tmp" 2>/dev/null
    warn "面板未能落到安装根 ($dst 写不进去) —— ${PANEL_MANAGED} 那份仍可用"
    return 1
}

run_panel_update() {   # 手动: 强制取远端最新版
    local rc=0
    say "正在取远端最新版面板..."
    panel_autoupdate || rc=$?
    case $rc in
        0)  ;;
        10) ok "已是最新版本 ($(panel_ver))" ;;
        2)  warn "暂时连不上 GitHub —— 保留本机这份 (不影响使用)" ;;
        *)  warn "这次没更新成, 保留本机这份" ;;
    esac
    # 安装根那份兼容副本跟着刷新（托管副本是自动更新/回退的落脚点，它不变）
    [[ -s "$PANEL_MANAGED" ]] && { panel_land_root "$PANEL_MANAGED" || true; }
    # ★ kctl 与面板是同一个仓库、同一次发布 —— 用户明说"更新面板"的时候
    #   顺手把它一并刷到远端最新版 (强制远端, 不吃"本地优先")。
    #   这样老机器 (根本还没有 kctl) 走 update-panel 也能补上;
    #   panel-rollback 只管面板, kctl 不回退 —— 它不参与面板渲染, 新版对它无害。
    kctl_land "$SRV_ROOT" 1 || true
    case $rc in
        0|10) return 0 ;;
        *)    return 1 ;;
    esac
}

run_panel_rollback() {
    local list=() b
    while IFS= read -r b; do [[ -n "$b" ]] && list+=("$b"); done \
        < <(ls -1t "$PANEL_PREV"/xray-panel.sh.* 2>/dev/null)
    if (( ${#list[@]} == 0 )); then
        warn "没有可回退的备份 (还没更新过, 或备份被清理了)"
        say "备份目录: $PANEL_PREV"
        return 0
    fi
    printf '\n  可回退的版本 (新 → 旧):\n'
    local i
    for (( i = 0; i < ${#list[@]}; i++ )); do
        printf '    %d) %s  %s(%s 行 · %s)%s\n' \
            "$((i + 1))" "$(basename "${list[$i]}")" "$DIM" \
            "$(wc -l < "${list[$i]}" 2>/dev/null | tr -d ' ')" \
            "$(panel_hash "${list[$i]}")" "$RST"
    done
    printf '    0) 取消\n  选择: '
    local c; read -r c || return 0
    [[ "$c" =~ ^[0-9]+$ ]] && (( c >= 1 && c <= ${#list[@]} )) || { say "已取消"; return 0; }
    b="${list[$((c - 1))]}"
    panel_sane "$b" || { err "这份备份语法就不对, 不能回退到它"; return 1; }
    local cur=""
    [[ -s "$PANEL_MANAGED" ]] && cur=$(panel_backup)
    cp -f "$b" "$PANEL_MANAGED" 2>/dev/null || { err "回退写入失败"; return 1; }
    chmod +x "$PANEL_MANAGED" 2>/dev/null
    ok "已回退到 $(basename "$b")"
    [[ -n "$cur" ]] && say "回退前的版本也备份了: $cur"
    # 安装根兼容副本跟着回退，别让两处跑不同版本
    panel_land_root "$PANEL_MANAGED" || true
    say "**重新进入面板后生效** (当前这份还在内存里跑)"
}

show_panel_status() {
    printf '\n%s\n' "════ 面板自身 ════"
    say "托管副本: ${PANEL_MANAGED:-未设置}"
    if [[ -s "$PANEL_MANAGED" ]]; then
        ok "当前版本: $(panel_ver)  ($(wc -l < "$PANEL_MANAGED" | tr -d ' ') 行 · $(panel_hash "$PANEL_MANAGED"))"
    else
        warn "本机还没有托管副本 (第一次进来会自动建)"
    fi
    local n; n=$(ls -1 "$PANEL_PREV"/xray-panel.sh.* 2>/dev/null | grep -c .)
    say "可回退备份: ${n:-0} 份  ($PANEL_PREV)"
    if [[ -s "$PANEL_ROOT_COPY" ]]; then
        if [[ -s "$PANEL_MANAGED" ]] && cmp -s "$PANEL_ROOT_COPY" "$PANEL_MANAGED" 2>/dev/null; then
            ok "安装根副本: $PANEL_ROOT_COPY (与托管副本同内容)"
        else
            warn "安装根副本: $PANEL_ROOT_COPY (与托管副本不同内容，下次进面板会刷新)"
        fi
    else
        say "安装根副本: 尚未落盘 ($PANEL_ROOT_COPY)"
    fi
    [[ -s "$PANEL_DIR/VERSION" ]] && say "版本文件: $(head -1 "$PANEL_DIR/VERSION")"
}

# ---------------------------------------------------------------- kctl 落地
# ★ V-00 审计结论: **kctl.sh 根本不在任何安装器里**。
#   面板由 xray-panel.sh 自己取到 /tmp 缓存、conf/ 也由它铺, 客户端走发布包
#   (Client/xbd-client.tar.*), 而 install.sh 只 _get 三个脚本 —— xray-panel.sh
#   (run_server) / Client/l.sh (run_client) / uninstall*.sh。于是生产机上
#   `kctl.sh` 压根不存在, PCC 的 kernelcli 找不到它, Core CLI 通道整条不可用,
#   只能退回 native-cli / 片段模式。
#
#   这里把它当成"要落到**安装根**的文件" —— 和面板同一套取自/校验/回滚规矩,
#   但有一条根本区别: 面板是在 /tmp 里跑一次就走的, kctl **必须留在盘上**,
#   因为它是被别的进程 (kernelcli) 按路径找的。
#
#   落点由 kctl.sh:79-96 自己决定, 不用猜:
#     _script_dir = 文件所在目录
#     _is_root(): 有 conf/ | nodes/ | xray-panel.sh | Client/bin/xbd 才算安装根
#   所以:
#     · 服务端 $SRV_ROOT/kctl.sh   → 安装后有 conf/ → ROOT 自己, role=server
#     · 客户端 $CLI_PREFIX/kctl.sh → 前缀里有 nodes/ → CLIENT_PREFIX 也是它,
#       bin/xbd 在 → client.* 能力全开, role=client
#   两处都**不需要** XRAY_ROOT。反之, 把 kctl.sh 跟面板一样丢在 /tmp 或
#   放在 SRV_ROOT 的父目录, 它就会 DEPENDENCY_MISSING 退出 —— 等于没装。
KCTL_NAME="kctl.sh"

# <安装根> [0=本地优先 1=强制远端]  → 0 已就位(含"本来就有且同内容") / 1 没落成
#
# ★ **绝不让安装失败**: kctl 是可选能力, 面板与内核不受影响。
# ★ **绝不删旧文件**: 取不到就保留本机那份。唯一被删的是本次的 *.tmp。
# ★ 升级必须能拿到新版: 走 remote=1 时用 _fetch 绕开"本地优先" ——
#   _get 的第一条规矩是"本机那份赢", 而本机躺着的 kctl 正是上次装的那份,
#   用它等于装过一次就永远旧版 (面板 2026-10-15 就是这么坏的, 见上面那段)。
kctl_land() { # <安装根> [0|1]
    local root="${1:-}" remote="${2:-0}" dest tmp had=0 why=""
    [[ -n "$root" && "$root" != "/" ]] || return 1
    dest="$root/$KCTL_NAME"
    tmp="$dest.tmp"          # 先落 .tmp 再 mv: 不留半截文件
    [[ -s "$dest" ]] && had=1
    mkdir -p "$root" 2>/dev/null || {
        warn "kctl 未能落地 ($root 建不出来) —— PCC 的 CLI 通道不可用"
        return 1
    }

    if [[ "$remote" == "1" ]]; then
        _fetch "$KCTL_NAME" "$tmp" "${PANEL_BUDGET:-20}" || true
    else
        _get "$KCTL_NAME" "$tmp" || true
    fi

    if [[ ! -s "$tmp" ]]; then
        why="取不到 (镜像链不通 / 源里没有)"
    elif ! _looks_like_script "$tmp"; then
        why="取回的不是脚本 (404 页 / 反代拦截页)"
    elif ! bash -n "$tmp" 2>/dev/null; then
        why="取回的 kctl.sh 语法不过 (bash -n)"
    elif (( had )) && cmp -s "$dest" "$tmp" 2>/dev/null; then
        rm -f "$tmp"
        # 权限被改坏时顺手修回来: 600 的 kctl 用 `bash kctl.sh` 还能跑, 但
        # `./kctl.sh` / 直接 exec 会 permission denied —— 那种"只坏一半"最难查。
        [[ -x "$dest" ]] || { chmod 0755 "$dest" 2>/dev/null && say "kctl 可执行位已修复: $dest"; }
        return 0
    fi

    if [[ -n "$why" ]]; then
        rm -f "$tmp"
        if (( had )); then
            # 老机器: 旧的那份一个字节都不动
            warn "kctl.sh 这次没更新上 ($why) —— 保留本机已有那份, 不影响使用"
        else
            warn "kctl 未能落地 —— PCC 的 CLI 通道不可用 ($why)"
        fi
        return 1
    fi

    # chmod 在 mv 之前: mv 保留权限, 落地那一刻就是可执行的, 不存在"文件在但跑不了"的窗口
    chmod 0755 "$tmp" 2>/dev/null || { rm -f "$tmp"; warn "kctl 未能落地 —— 设权限失败"; return 1; }
    if ! mv -f "$tmp" "$dest" 2>/dev/null; then
        rm -f "$tmp"
        if (( had )); then
            warn "kctl.sh 落地失败 ($dest 写不进去) —— 保留本机已有那份"
        else
            warn "kctl 未能落地 —— PCC 的 CLI 通道不可用 (写不进 $root)"
        fi
        return 1
    fi
    chmod 0755 "$dest" 2>/dev/null
    ok "kctl 已就位: $dest  ${DIM}(bash kctl.sh version --json)${RST}"
    return 0
}

# ---------------------------------------------------------------- 生命周期日志 / 安装源
# 这些只在真正安装/更新/卸载时用：日志落在安装根 log/ 下，失败时把路径打出来。
_log() {
    [[ -n "${INSTALL_LOG:-}" ]] || return 0
    printf '%s\n' "$*" >>"$INSTALL_LOG" 2>/dev/null || true
}
_log_hint() {
    [[ -n "${INSTALL_LOG:-}" ]] && say "日志: $INSTALL_LOG"
    return 0
}
_lifecycle_log_start() { # <install|update|uninstall>
    local name="${1:-install}" dir
    INSTALL_LOG=""
    if [[ "$name" == "uninstall" ]]; then
        # 卸载可能连安装根一起删，日志放它的父目录里才留得住
        dir="$(dirname "$SRV_ROOT")"
        INSTALL_LOG="$dir/xray-uninstall-$(date +%Y%m%d-%H%M%S).log"
    else
        dir="$SRV_ROOT/log"
        mkdir -p "$dir" 2>/dev/null || return 1
        INSTALL_LOG="$dir/${name}-$(date +%Y%m%d-%H%M%S).log"
    fi
    : > "$INSTALL_LOG" 2>/dev/null || { INSTALL_LOG=""; return 1; }
    _log "== xray ${name} @ $(date '+%Y-%m-%d %H:%M:%S %z') role=${ROLE:-auto} source=${_SELF_DIR:-?} =="
    return 0
}
_run_logged() {
    local rc
    if [[ -n "${INSTALL_LOG:-}" ]]; then
        "$@" 2>&1 | tee -a "$INSTALL_LOG"
        rc=${PIPESTATUS[0]}
    else
        "$@" 2>&1
        rc=$?
    fi
    return "$rc"
}

# 一份"完整仓库树"应具备的最小文件集合。只用于区别于半截安装根。
_full_src_root() {
    local r="${1:-}"
    [[ -n "$r" && -d "$r" ]] || return 1
    [[ -f "$r/bin/xray_install.sh" && -f "$r/xray-panel.sh" && -f "$r/kctl.sh" \
       && -f "$r/install-preset.sh" && -d "$r/conf/lib" && -d "$r/presets" ]]
}

# 本机已有源码（显式 XRAY_SCRIPTS_SRC，或从仓库检出跑时脚本旁边那棵树）。
# ★ 不把已安装根 $SRV_ROOT 当"源码"：否则 update 会拿旧安装根覆盖自己，
#   永远取不到远端新版。远端失败时再把它作为离线兜底（见 _server_src_get）。
_server_src_local() {
    if [[ -n "${XRAY_SCRIPTS_SRC:-}" ]] && _full_src_root "$XRAY_SCRIPTS_SRC"; then
        printf '%s' "$XRAY_SCRIPTS_SRC"; return 0
    fi
    if _full_src_root "$_SELF_DIR"; then
        printf '%s' "$_SELF_DIR"; return 0
    fi
    return 1
}

_archive_urls() {
    local ref="${XRAY_REF:-main}"
    if [[ -n "${XRAY_ARCHIVE_URL:-}" ]]; then
        printf '%s\n' "$XRAY_ARCHIVE_URL"
        return 0
    fi
    printf '%s\n' \
        "https://codeload.github.com/mi1314cat/xray--core/tar.gz/refs/heads/${ref}" \
        "https://ghproxy.net/https://github.com/mi1314cat/xray--core/archive/refs/heads/${ref}.tar.gz" \
        "https://gh-proxy.com/https://github.com/mi1314cat/xray--core/archive/refs/heads/${ref}.tar.gz" \
        "https://github.com/mi1314cat/xray--core/archive/refs/heads/${ref}.tar.gz"
}

# 取一份仓库树（含 bin/xray_install.sh、conf/lib、presets）。支持 XRAY_ARCHIVE_URL
# 覆盖为本地 tar.gz 或 file://，便于离线/沙箱验证一键安装路径。
_server_src_fetch() {
    local dst archive url root
    TMP="${TMP:-$(mktemp -d)}"
    [[ -n "$TMP" ]] || return 1
    dst="$TMP/xray-src"; archive="$TMP/xray-src.tar.gz"
    mkdir -p "$TMP" 2>/dev/null || return 1
    rm -f "$archive" "$archive.tmp"
    while IFS= read -r url; do
        [[ -n "$url" ]] || continue
        rm -f "$archive.tmp"
        case "$url" in
            file://*) cp -f "${url#file://}" "$archive.tmp" 2>/dev/null ;;
            /*)       cp -f "$url" "$archive.tmp" 2>/dev/null ;;
            *)        curl -fsSL --connect-timeout 8 \
                            --max-time "${XRAY_ARCHIVE_BUDGET:-90}" \
                            "$url" -o "$archive.tmp" 2>/dev/null ;;
        esac
        if [[ -s "$archive.tmp" ]] && tar -tzf "$archive.tmp" >/dev/null 2>&1; then
            mv -f "$archive.tmp" "$archive"
            _log "archive: $url"
            say "已取到仓库归档: $url" >&2
            break
        fi
        rm -f "$archive.tmp"
    done < <(_archive_urls)
    [[ -s "$archive" ]] || return 1
    rm -rf "$dst"; mkdir -p "$dst" 2>/dev/null || return 1
    tar -xzf "$archive" -C "$dst" 2>/dev/null || return 1
    root=""
    for root in "$dst"/*/; do root="${root%/}"; break; done
    _full_src_root "$root" || return 1
    printf '%s' "$root"
}

_server_src_get() {
    local src
    if src=$(_server_src_local); then
        _log "source: local $src"
        printf '%s' "$src"; return 0
    fi
    if src=$(_server_src_fetch); then
        printf '%s' "$src"; return 0
    fi
    if _full_src_root "$SRV_ROOT"; then
        warn "远端安装源取不到，离线使用本机安装根作为脚本源: $SRV_ROOT" >&2
        _log "source: offline installed root $SRV_ROOT"
        printf '%s' "$SRV_ROOT"; return 0
    fi
    return 1
}

# 调用仓库唯一的内核/脚本安装器。XRAY_SCRIPTS_SRC 指给完整仓库树，安装根
# 强制用本脚本的 $SRV_ROOT（XRAY_BASE 可覆盖；测试/自定义路径不会串到默认根）。
_server_installer_run() { # <源码树> [xray_install 参数...]
    local src="$1"; shift
    [[ -f "$src/bin/xray_install.sh" ]] || { err "安装源里没有 bin/xray_install.sh: $src"; return 1; }
    _log "installer: $src/bin/xray_install.sh $*"
    _run_logged env XRAY_SCRIPTS_SRC="$src" XRAY_INSTALL_DIR="$SRV_ROOT" \
        bash "$src/bin/xray_install.sh" "$@"
    local rc=$?
    _log "installer rc=$rc"
    return "$rc"
}

_server_components_complete() {
    local f
    for f in xrayls xray-panel.sh kctl.sh install-preset.sh bin/xray_install.sh \
             uninstall_xray.sh conf/node.sh conf/mknode.sh conf/lib/preset.sh \
             conf/lib/deploy.py presets/defaults.conf presets/profiles.conf; do
        [[ -e "$SRV_ROOT/$f" ]] || return 1
    done
    [[ -x "$SRV_ROOT/xrayls" ]] || return 1
    return 0
}

_server_verify_components() {
    local miss="" f
    for f in xrayls conf/00-base.json xray-panel.sh kctl.sh install-preset.sh \
             bin/xray_install.sh uninstall_xray.sh conf/node.sh conf/mknode.sh \
             conf/lib/preset.sh conf/lib/deploy.py conf/lib/node_build.py \
             presets/defaults.conf presets/profiles.conf; do
        [[ -e "$SRV_ROOT/$f" ]] || miss+="$f "
    done
    [[ -x "$SRV_ROOT/xrayls" ]] || miss+="xrayls(可执行) "
    if [[ -n "$miss" ]]; then
        err "安装后仍缺组件: $miss"
        _log "missing components: $miss"
        return 1
    fi
    return 0
}

# 用刚安装/更新到安装根的 xray-panel.sh 建立托管副本（.panel/）——
# 不是现从远端拉，幂等、先备份、语法不过不覆盖。
panel_seed_from_root() {
    local src="$SRV_ROOT/xray-panel.sh" b="" tmp
    [[ -s "$src" ]] || { warn "安装根没有可用的面板: $src"; return 1; }
    panel_sane "$src" || { warn "安装根面板未通过语法检查，不建托管副本: $src"; return 1; }
    mkdir -p "$PANEL_DIR" 2>/dev/null || { warn "托管面板目录建不出来: $PANEL_DIR"; return 1; }
    if [[ -s "$PANEL_MANAGED" ]] && cmp -s "$src" "$PANEL_MANAGED" 2>/dev/null; then
        [[ -s "$SRV_ROOT/VERSION" ]] && cp -f "$SRV_ROOT/VERSION" "$PANEL_DIR/VERSION" 2>/dev/null || true
        return 0
    fi
    [[ -s "$PANEL_MANAGED" ]] && b=$(panel_backup)
    tmp="$PANEL_MANAGED.tmp.$$"
    if ! { cp -f "$src" "$tmp" 2>/dev/null && chmod 0755 "$tmp" 2>/dev/null \
           && mv -f "$tmp" "$PANEL_MANAGED" 2>/dev/null; }; then
        rm -f "$tmp" 2>/dev/null
        warn "托管面板落地失败: $PANEL_MANAGED"
        return 1
    fi
    if ! panel_sane "$PANEL_MANAGED"; then
        warn "落地的托管面板未通过语法检查，正在回滚"
        [[ -n "$b" ]] && cp -f "$b" "$PANEL_MANAGED" 2>/dev/null && ok "已回滚托管面板"
        return 1
    fi
    if [[ -s "$SRV_ROOT/VERSION" ]]; then
        cp -f "$SRV_ROOT/VERSION" "$PANEL_DIR/VERSION" 2>/dev/null || true
    else
        rm -f "$PANEL_DIR/VERSION" 2>/dev/null || true
    fi
    [[ -n "$b" ]] && { _log "panel managed backup: $b"; say "旧托管面板已备份: $b"; }
    return 0
}

# 全新安装：内核 + unit + conf/lib + presets + install-preset + bin/xray_install.sh
# + 面板 + kctl + conf/node.sh 全走 bin/xray_install.sh 这一份实现。
_server_install_fresh() {
    local src
    _lifecycle_log_start install || true
    say "安装服务端：内核 / systemd / conf/lib / presets / 面板 / kctl"
    if ! src=$(_server_src_get); then
        err "取不到完整安装源（仓库检出或 GitHub 归档都不可用）"
        _log "no source"
        _log_hint
        return 1
    fi
    _log "source=$src"
    if ! _server_installer_run "$src"; then
        err "服务端安装失败（内核安装器返回非零；已保留现有配置）"
        _log "install failed"
        _log_hint
        return 1
    fi
    if ! _server_verify_components; then
        _log "component verification failed"
        _log_hint
        return 1
    fi
    panel_seed_from_root || warn "托管面板未建好；安装根副本仍可直接用"
    _log "install ok"
    _log_hint
    return 0
}

# 已安装的机器：不重新装内核/不碰配置，只把脚本层幂等补齐（覆盖前备份）。
_server_ensure_scripts() {
    local src
    _lifecycle_log_start install || true
    say "已安装服务端: $SRV_ROOT (xrayls: $(srv_service)) —— 校验并补齐脚本层"
    if src=$(_server_src_get); then
        if ! _server_installer_run "$src" scripts-deploy; then
            err "脚本层补齐失败"
            _log "scripts-deploy failed"
            _log_hint
            return 1
        fi
    else
        warn "取不到仓库脚本源；只校验本机已有组件"
    fi
    if ! _server_verify_components; then
        _log_hint
        return 1
    fi
    panel_seed_from_root || true
    panel_land_root "$PANEL_MANAGED" || true
    _log "ensure ok"
    _log_hint
    return 0
}

# 更新已安装的服务端：内核（有新版本才换）+ systemd + 脚本层 + 面板。
_server_full_update() {
    local src
    srv_installed || { err "服务端未安装: $SRV_ROOT（先执行 --mode install --role server）"; return 1; }
    _lifecycle_log_start update || true
    say "更新服务端: $SRV_ROOT"
    if ! src=$(_server_src_get); then
        err "取不到完整安装源（仓库检出或 GitHub 归档都不可用）"
        _log "no source"
        _log_hint
        return 1
    fi
    _log "source=$src"
    if ! _server_installer_run "$src"; then
        err "服务端更新失败（内核安装器返回非零；若换过内核会自动回滚）"
        _log "update failed"
        _log_hint
        return 1
    fi
    if ! _server_verify_components; then
        _log_hint
        return 1
    fi
    panel_seed_from_root || warn "托管面板未更新；安装根副本已更新"
    panel_land_root "$PANEL_MANAGED" || true
    _log "update ok"
    _log_hint
    return 0
}

# ---------------------------------------------------------------- 服务端
run_server() {
    local just_installed=0
    if srv_installed; then
        if [[ "${SERVER_UPDATE:-0}" == "1" ]]; then
            say "已安装: $SRV_ROOT (xrayls: $(srv_service)) —— 按要求更新服务端"
            _server_full_update || die "服务端更新失败（见上方日志）"
            just_installed=1
        else
            say "已安装: $SRV_ROOT (xrayls: $(srv_service))"
            if ! _server_components_complete; then
                # 老安装根缺 bin/xray_install.sh 等新增分发件 —— 只补脚本层，
                # 不重装内核、不碰 conf/ 下的节点片段（覆盖前有备份）。
                say "检测到脚本层缺组件（如 bin/xray_install.sh）—— 幂等补齐（不重装内核/不改配置）"
                if ! _server_ensure_scripts; then
                    if [[ "${NONINTERACTIVE:-0}" == "1" || -n "${MODE:-}" ]]; then
                        err "脚本层补齐失败（见上方日志）"
                        return 1
                    fi
                    warn "脚本层未补齐，继续用现有组件进入面板"
                fi
            fi
        fi
    else
        # ★ 旧提示让人进面板选 7) —— 面板已改为 kctl 薄壳，没有"安装内核"项；
        #   冷启动必须由这里真正调安装器，不能只落面板。
        say "服务端未安装 —— 安装内核与面板/脚本层"
        if _server_install_fresh; then
            just_installed=1
        else
            die "服务端安装失败（见上方日志）"
        fi
    fi

    TMP="${TMP:-$(mktemp -d)}"
    local rc=0 upd=0
    if (( just_installed == 1 )); then
        say "已从本次安装源落好组件，跳过额外的远端面板比对"
    elif [[ "${XRAY_NO_UPDATE:-0}" == "1" || "${XRAY_UPDATE_BUDGET:-20}" == "0" ]]; then
        say "已跳过更新检查 (XRAY_NO_UPDATE=1 / 时限为 0)"
    else
        # ★ 进门先看一眼远端 —— 但**绝不为它停下**。
        # ★ 每次进门都查 —— **不要**加"是不是终端"这类条件。
        upd=1
        printf '  %s[--]%s 检查面板更新...' "$CYN" "$RST"
        panel_autoupdate || rc=$?
        printf '\r                                          \r'
        case $rc in
            0)  ;;
            10) ok "面板已是最新 ($(panel_ver))" ;;
            2)  warn "连不上 GitHub —— 用本机这份继续 (没更新成, 不影响使用)" ;;
            *)  warn "更新检查没过, 用本机这份继续" ;;
        esac
    fi

    # 用**托管副本** —— 它是"最后一次成功取到的最新版", 而不是某个
    # 躺在 /root 下的历史遗留。托管副本没有才退回去找任意本地副本。
    local p=""
    if [[ -s "$PANEL_MANAGED" ]] && panel_sane "$PANEL_MANAGED"; then
        p="$PANEL_MANAGED"
    else
        if [[ -s "$PANEL_MANAGED" ]]; then
            warn "托管副本语法有问题, 不用它"
        fi
        if [[ -s "$SRV_ROOT/xray-panel.sh" ]] && panel_sane "$SRV_ROOT/xray-panel.sh"; then
            p="$SRV_ROOT/xray-panel.sh"
            warn "改用安装根面板副本: $p"
        else
            p=$(_local_find "xray-panel.sh") || p=""
            [[ -n "$p" ]] && warn "改用找到的本地副本: $p (它可能不是最新版)"
        fi
    fi
    if [[ -z "$p" ]]; then
        p="$TMP/xray-panel.sh"
        _get "xray-panel.sh" "$p" \
            || die "本机没有面板、远端也取不到 (镜像链全不通?)。网络恢复后重跑, 或手动放置 xray-panel.sh"
    else
        panel_warn_stray
    fi

    # ★ kctl 必须在 exec 进面板**之前**落地: exec 之后这个进程就变成面板了,
    #   面板装完内核不会回头调 install.sh —— 在这儿不落, 生产机上就永远没有。
    local kremote=0
    (( upd == 1 && rc == 0 )) && kremote=1
    kctl_land "$SRV_ROOT" "$kremote" || true

    # ★ 面板本身也往安装根落一份（§F-2）：$SRV_ROOT/xray-panel.sh。
    panel_land_root "$p" || true

    # 批处理 / 非交互（--yes / --non-interactive / --mode）不 exec 进交互面板。
    if [[ "${NONINTERACTIVE:-0}" == "1" || -n "${MODE:-}" ]]; then
        return 0
    fi
    exec bash "$p"
}

# ---------------------------------------------------------------- 客户端
#
# ★ 已经装过的机器上, `client` **直接进面板**, 不再重装。
#
#   原来的行为是"每次进来都跑一遍安装器": 用户想看一眼客户端, 却看到
#   "检测到已安装 → 将执行更新 → 下载发布包 → 校验 → 安装" 一整套 ——
#   既慢又吓人（看起来像要覆盖掉他的配置）。M / SB 那边进来就是面板,
#   这里对齐。
#
#   要更新得**明说**: `install.sh client update`（或 --update / -u）。
#   面板里也有「更新脚本」入口。
run_client() {
    local force=0 a
    for a in "$@"; do
        case "$a" in update|--update|-u|upgrade) force=1 ;; esac
    done
    [[ "$force" == "1" ]] && { FORCE_REMOTE=1; say "按要求取远端最新版（不进入面板）"; }

    # 客户端侧也吃同一份 kctl (client.list / import / remove / apply / check) ——
    [[ -d "$CLI_PREFIX" ]] && { kctl_land "$CLI_PREFIX" 0 || true; }

    if [[ "$force" == "0" ]] && cli_installed && [[ -x "$CLI_PREFIX/bin/xbd" ]]; then
        if [[ "${NONINTERACTIVE:-0}" == "1" || -n "${MODE:-}" ]]; then
            say "客户端已安装: $CLI_PREFIX（非交互入口不进入面板；要更新用 --mode update / client update）"
            return 0
        fi
        # 已经是客户端了 —— 直接进面板
        exec "$CLI_PREFIX/bin/xbd" menu
    fi
    if [[ "$force" == "0" ]] && cli_installed; then
        say "检测到客户端目录 $CLI_PREFIX, 但没有可用的 xbd —— 走安装器修复"
    fi
    # 面板不认 update 这个参数, 传下去会被 l.sh 当成未知参数
    local pass=()
    for a in "$@"; do
        case "$a" in update|--update|-u|upgrade) ;; *) pass+=("$a") ;; esac
    done
    if [[ "${NONINTERACTIVE:-0}" == "1" || -n "${MODE:-}" ]]; then
        # l.sh 的 --yes 全自动：装完退出、不进角色菜单
        local has_yes=0; for a in "${pass[@]+"${pass[@]}"}"; do [[ "$a" == "--yes" || "$a" == "-y" ]] && has_yes=1; done
        (( has_yes )) || pass+=(--yes)
        # 客户端 l.sh 自带部署日志（/tmp/xbd-deploy-*.log）并打印路径；
        # 这里不再另建服务端日志目录，避免在纯客户端机器上凭空造出服务端安装根。
    fi
    TMP="${TMP:-$(mktemp -d)}"
    local l="$TMP/l.sh"
    _get "Client/l.sh" "$l" \
        || die "本机没有客户端安装器、远端也取不到 (镜像链全不通?)"
    if [[ "${NONINTERACTIVE:-0}" == "1" || -n "${MODE:-}" ]]; then
        local rc
        bash "$l" ${pass[@]+"${pass[@]}"}; rc=$?
        return "$rc"
    fi
    exec bash "$l" ${pass[@]+"${pass[@]}"}
}

# ---------------------------------------------------------------- 更新
#
# 「更新」= 走安装器把脚本与内核同步到最新（等价于在客户端面板里选更新）。
# 单独拎出来是因为它和"进入面板"现在是两件事: 进面板不联网, 更新才下载。
run_update() {
    printf '\n  更新哪一个?\n'
    printf '    1) 服务端 (面板 + 脚本层 + 内核按需更新)\n'
    printf '    2) 客户端 (xbd 全套 + 面板 + Web UI)\n'
    printf '    0) 返回\n'
    printf '  选择: '
    local c; read -r c || return 0
    case "$c" in
        1) FORCE_REMOTE=1; SERVER_UPDATE=1; run_server ;;
        2) run_client update ;;
        0|"") return 0 ;;
        *) warn "无效选择" ;;
    esac
}

# ---------------------------------------------------------------- 卸载
# 卸载脚本优先用本机安装根/仓库里那一份（新安装会把 uninstall_xray.sh 一起落地）；
# 老安装没有才退回远端取。这样"卸载"不再依赖 GitHub main 才能跑。
_find_uninstall_script() { # <相对路径>
    local rel="$1" p
    for p in "$SRV_ROOT/$rel" "$_SELF_DIR/$rel" "$(dirname "$SRV_ROOT")/$rel"; do
        [[ -s "$p" ]] && { printf '%s' "$p"; return 0; }
    done
    p=$(_local_find "$rel") && { printf '%s' "$p"; return 0; }
    return 1
}

_uninstall_server_call() {
    local u="" rc
    u=$(_find_uninstall_script uninstall_xray.sh) || true
    if [[ -z "$u" ]]; then
        TMP="${TMP:-$(mktemp -d)}"
        u="$TMP/uninstall_xray.sh"
        _get "uninstall_xray.sh" "$u" \
            || { err "本机没有卸载脚本、远端也取不到 (镜像链全不通?)"; return 1; }
    fi
    _log "uninstall server script=$u args=$*"
    # 批处理/非交互才把输出 tee 进日志；交互菜单直接跑，避免管道缓冲吃掉脚本的确认提示。
    if [[ -n "${INSTALL_LOG:-}" && ( "${NONINTERACTIVE:-0}" == "1" || -n "${MODE:-}" ) ]]; then
        _run_logged bash "$u" "$@"; rc=$?
    else
        bash "$u" "$@"; rc=$?
    fi
    _log "uninstall server rc=$rc"
    return "$rc"
}

_uninstall_client_call() {
    local u="" p rc
    for p in "$CLI_PREFIX/uninstall-xray-client.sh" "$_SELF_DIR/Client/uninstall-xray-client.sh"; do
        [[ -s "$p" ]] && { u="$p"; break; }
    done
    if [[ -z "$u" ]]; then
        u=$(_local_find "Client/uninstall-xray-client.sh") || u=""
    fi
    if [[ -z "$u" ]]; then
        TMP="${TMP:-$(mktemp -d)}"
        u="$TMP/uninstall-client.sh"
        _get "Client/uninstall-xray-client.sh" "$u" \
            || { err "本机没有客户端卸载脚本、远端也取不到 (镜像链全不通?)"; return 1; }
    fi
    _log "uninstall client script=$u args=$*"
    if [[ -n "${INSTALL_LOG:-}" && ( "${NONINTERACTIVE:-0}" == "1" || -n "${MODE:-}" ) ]]; then
        _run_logged bash "$u" "$@"; rc=$?
    else
        bash "$u" "$@"; rc=$?
    fi
    _log "uninstall client rc=$rc"
    return "$rc"
}

# 非交互卸载（--mode uninstall / --role / --yes / --non-interactive / --dry-run）。
# 角色默认按"只装了一端"自动判定；两端都在且没给 --role 时拒绝猜，返回非零。
_mode_uninstall() {
    local role="${1:-}" has_s=0 has_c=0 rc=0 a
    if [[ "$role" == "server" ]]; then
        srv_present || { err "服务端未安装: $SRV_ROOT"; return 1; }
    elif [[ "$role" == "client" ]]; then
        cli_installed || { err "客户端未安装: $CLI_PREFIX"; return 1; }
    elif [[ -z "$role" ]]; then
        srv_present && has_s=1
        cli_installed && has_c=1
        if (( has_s && has_c )); then
            err "服务端与客户端都已安装，请用 --role server|client 指定卸载哪一个"
            return 1
        elif (( has_s )); then role="server"
        elif (( has_c )); then role="client"
        else err "未检测到已安装的服务端/客户端"; return 1
        fi
    else
        err "无效 --role: $role（可用 server | client）"; return 2
    fi

    # dry-run 不破坏任何东西，不需要确认；真正卸载必须 --yes / --non-interactive
    # （仅在交互终端且用户显式回车确认时放行）。
    local child_yes=0
    [[ "${YES:-0}" == "1" ]] && child_yes=1
    if (( DRY_RUN == 0 )) && [[ "${YES:-0}" != "1" ]]; then
        if [[ -t 0 && -t 1 && "${NONINTERACTIVE:-0}" != "1" ]]; then
            local okans=""
            printf '  确认卸载 %s? 输入 yes: ' "$role"
            read -r okans || true
            [[ "$okans" == "yes" ]] || { say "已取消，未修改任何文件"; return 0; }
            child_yes=1
        else
            err "非交互卸载需要 --yes（或 --non-interactive）；可先加 --dry-run 预演"
            return 2
        fi
    fi

    _lifecycle_log_start uninstall || true
    local args=()
    (( child_yes )) && args+=(--yes)
    (( KEEP_DATA )) && args+=(--keep-data)
    (( DRY_RUN )) && args+=(--dry-run)
    (( PURGE_BACKUPS )) && args+=(--purge-backups)
    _log "uninstall role=$role args=${args[*]}"

    if [[ "$role" == "server" ]]; then
        _uninstall_server_call ${args[@]+"${args[@]}"}; rc=$?
    else
        _uninstall_client_call ${args[@]+"${args[@]}"}; rc=$?
    fi
    _log "uninstall rc=$rc"
    if (( rc == 0 )); then
        ok "卸载流程完成 ($role)"
    else
        err "卸载失败 (退出码 $rc)"
    fi
    _log_hint
    return "$rc"
}

run_uninstall() {
    # 带 --yes/--non-interactive/--role/--dry-run/--keep-data 等机器参数，或 --mode
    # uninstall 时走非交互实现；完全裸的 `install.sh uninstall` 仍保留原生菜单。
    if [[ -n "${ROLE:-}" || "${YES:-0}" == "1" || "${NONINTERACTIVE:-0}" == "1" \
          || "${DRY_RUN:-0}" == "1" || "${PURGE_BACKUPS:-0}" == "1" \
          || "${KEEP_DATA:-0}" == "1" || -n "${MODE:-}" ]]; then
        _mode_uninstall "${ROLE:-}"
        return $?
    fi
    printf '\n  卸载哪一个?\n'
    printf '    1) 服务端面板 (停 xrayls；默认备份后删除，选项里可保留节点)\n'
    printf '    2) 客户端\n'
    printf '    0) 返回\n'
    printf '  选择: '
    local c; read -r c || return 0
    case "$c" in
        1)
            printf '  确认卸载服务端? 输入 yes: '
            local a; read -r a || true
            [[ "$a" == "yes" ]] || { say "已取消"; return 0; }
            local keep=""
            printf '  保留节点配置 conf/ 与产物 out/? [Y/n]: '
            read -r keep || true
            _lifecycle_log_start uninstall || true
            case "$keep" in
                n|N|no|NO) _uninstall_server_call --yes ;;
                *)         _uninstall_server_call --yes --keep-data ;;
            esac
            return $?
            ;;
        2)
            _lifecycle_log_start uninstall || true
            _uninstall_client_call
            return $?
            ;;
        0|"") return 0 ;;
        *) warn "无效选择" ;;
    esac
}

# ---------------------------------------------------------------- 菜单
banner() {
    cat <<'EOF'

                       |\__/,|   (\
                     _.|o o  |_   ) )
       -------------(((---(((-------------------
                   catmi.xray-core
       -----------------------------------------

EOF
}

main_menu() {
    while :; do
        banner
        show_status
        # 菜单本身先说清"进去是面板还是安装" —— 这一行差别就是用户
        # 上一次的困惑:"我明明装过了, 为什么又装一遍"。
        if srv_installed; then
            printf '\n  1) 服务端面板   %s(已安装 · 直接进入 · 不联网)%s\n' "$(tty_dim)" "$(tty_off)"
        else
            printf '\n  1) 服务端面板   %s(安装 + 进面板)%s\n' "$(tty_dim)" "$(tty_off)"
        fi
        if cli_installed; then
            printf '  2) 客户端面板   %s(已安装 · 直接进入)%s\n' "$(tty_dim)" "$(tty_off)"
        else
            printf '  2) 客户端       %s(装内核 + 面板 + Web UI)%s\n' "$(tty_dim)" "$(tty_off)"
        fi
        printf '  3) 更新到最新版本\n'
        printf '  4) 检查是否有新版本\n'
        printf '  5) 卸载\n'
        printf '  0) 退出\n'
        printf '  选择: '
        local c; read -r c || return 0
        case "$c" in
            1) run_server ;;
            2) run_client ;;
            3) run_update ;;
            4) check_update ;;
            5) run_uninstall ;;
            0|"") return 0 ;;
            *) warn "无效选择" ;;
        esac
        printf '\n  回车继续...'
        read -r _ || return 0
    done
}

# ---------------------------------------------------------------- 入口
usage() {
    cat <<'EOF'
xray--core 安装引导

  bash install.sh                        交互菜单（原生）
  bash install.sh server                 安装/进入服务端面板
  bash install.sh server update          更新服务端（内核按需 + 面板/脚本层）后进入面板
  bash install.sh client                 ／客户端面板（已装直接进；首次安装）
  bash install.sh client update          更新客户端
  bash install.sh uninstall              交互卸载（服务端 / 客户端 二选一）
  bash install.sh update-panel           更新面板脚本（含 kctl）
  bash install.sh panel-rollback         回退面板到上一版本
  bash install.sh panel-status           查看面板版本与备份
  bash install.sh --status               只报告安装状态
  bash install.sh --check-update         检查面板是否有新版本

非交互 / 自动化：
  bash install.sh --mode install [--role server|client] [--yes|--non-interactive]
  bash install.sh --mode update  [--role server|client] [--yes|--non-interactive]
  bash install.sh --mode uninstall [--role server|client] --yes
      [--keep-data] [--dry-run] [--purge-backups]
  bash install.sh server|client --yes    等价于非交互调用（不进入交互面板）

说明：
  · --mode install 默认装服务端；--mode update 未指定角色时更新所有已装角色；
    两端都装时 --mode uninstall 必须显式 --role（拒绝猜）。
  · --non-interactive / --yes 都会跳过确认并禁止进入交互面板；失败返回非零。
  · 安装日志：<安装根>/log/install-*.log；卸载日志：<安装根父目录>/xray-uninstall-*.log
  · 环境变量：XRAY_BASE（服务端根）、XBD_PREFIX（客户端前缀）、
    XRAY_SCRIPTS_SRC（本地仓库树）、XRAY_ARCHIVE_URL（归档地址/本地 tar.gz）
EOF
}

_dispatch_mode() {
    local m="${MODE:-}" r="${ROLE:-}" rc=0
    case "$m" in
        install)
            if [[ "$r" == "client" ]]; then
                run_client; exit $?
            fi
            # 默认服务端；已安装则只幂等补齐脚本层，不重装内核、不碰配置
            if srv_installed; then
                _server_ensure_scripts; exit $?
            else
                _server_install_fresh; exit $?
            fi
            ;;
        update)
            if [[ "$r" == "server" ]]; then
                _server_full_update; exit $?
            elif [[ "$r" == "client" ]]; then
                cli_installed || { err "客户端未安装: $CLI_PREFIX（先执行 --mode install --role client）"; exit 1; }
                run_client update; exit $?
            fi
            local s=0 c=0
            srv_installed && s=1
            cli_installed && c=1
            if (( ! s && ! c )); then
                err "没有已安装的服务端/客户端可更新（先执行 --mode install）"
                exit 1
            fi
            if (( s )); then _server_full_update || rc=1; fi
            if (( c )); then run_client update || rc=1; fi
            exit "$rc"
            ;;
        uninstall)
            _mode_uninstall "$r"; exit $?
            ;;
        *)
            err "无效 --mode: $m（可用: install | update | uninstall）"
            exit 2
            ;;
    esac
}

_ORIG_ARGS=$#
REST=()
while (( $# > 0 )); do
    case "$1" in
        --mode)
            [[ $# -ge 2 ]] || { err "--mode 需要一个值（install|update|uninstall）"; exit 2; }
            MODE="$2"; shift 2 ;;
        --mode=*)  MODE="${1#*=}"; shift ;;
        --role)
            [[ $# -ge 2 ]] || { err "--role 需要一个值（server|client）"; exit 2; }
            ROLE="$2"; shift 2 ;;
        --role=*)  ROLE="${1#*=}"; shift ;;
        --yes|-y)   YES=1; NONINTERACTIVE=1; shift ;;
        --non-interactive|--no-interactive) NONINTERACTIVE=1; YES=1; shift ;;
        --keep-data)     KEEP_DATA=1; shift ;;
        --dry-run|-n)    DRY_RUN=1; shift ;;
        --purge-backups) PURGE_BACKUPS=1; shift ;;
        -h|--help)  HELP=1; shift ;;
        *)          REST+=("$1"); shift ;;
    esac
done

if [[ "${HELP:-0}" == "1" ]]; then usage; exit 0; fi
case "$MODE" in ""|install|update|uninstall) ;; *) err "--mode 无效: $MODE（可用: install | update | uninstall）"; exit 2 ;; esac
case "$ROLE" in ""|server|client) ;; *) err "--role 无效: $ROLE（可用: server | client）"; exit 2 ;; esac

# 卸载专用开关不许被误当成安装/更新开关（否则 --dry-run 会真的动手）
if (( DRY_RUN || KEEP_DATA || PURGE_BACKUPS )) \
   && [[ "$MODE" != "uninstall" && "${REST[0]:-}" != "uninstall" ]]; then
    err "--dry-run / --keep-data / --purge-backups 只能用于卸载（uninstall / --mode uninstall）"
    exit 2
fi

# 兼容 "server update" / "client update" / "uninstall [server|client]" 位置写法
if [[ -n "$MODE" ]]; then
    # 允许 --mode install server 这种把角色写在后面的写法
    if [[ -z "$ROLE" && ${#REST[@]} -gt 0 ]]; then
        case "${REST[0]}" in
            server|client) ROLE="${REST[0]}"; REST=("${REST[@]:1}") ;;
        esac
    fi
    if [[ ${#REST[@]} -gt 0 ]]; then
        # install/update/uninstall 的机器入口不再接受其余位置参数（client 例外）
        if [[ "$ROLE" != "client" ]]; then
            err "未知的额外参数: ${REST[*]}"
            exit 2
        fi
        # 客户端参数（如 --vless/--prefix）原样转给 run_client
        if [[ "$MODE" == "install" ]]; then run_client "${REST[@]}"; exit $?; fi
        if [[ "$MODE" == "update" ]]; then run_client update "${REST[@]}"; exit $?; fi
        err "uninstall 不接受额外参数: ${REST[*]}"; exit 2
    fi
    _dispatch_mode
fi

if (( ${#REST[@]} == 0 )); then
    if (( _ORIG_ARGS == 0 )); then
        main_menu
        exit $?
    fi
    usage >&2
    exit 2
fi

case "${REST[0]}" in
    server)
        shift_rest=("${REST[@]:1}")
        for a in "${shift_rest[@]+"${shift_rest[@]}"}"; do
            case "$a" in update|--update|-u|upgrade) FORCE_REMOTE=1; SERVER_UPDATE=1 ;; esac
        done
        run_server; exit $? ;;
    update)
        # `install.sh update [server|client]`
        MODE=update
        if [[ ${#REST[@]} -gt 1 ]]; then
            case "${REST[1]}" in
                server|client) ROLE="${REST[1]}"; REST=("${REST[@]:2}") ;;
                *) err "未知的额外参数: ${REST[*]}"; exit 2 ;;
            esac
        else
            REST=()
        fi
        if [[ ${#REST[@]} -gt 0 ]]; then err "未知的额外参数: ${REST[*]}"; exit 2; fi
        _dispatch_mode ;;
    install)
        MODE=install
        if [[ ${#REST[@]} -gt 1 ]]; then
            case "${REST[1]}" in
                server|client) ROLE="${REST[1]}"; REST=("${REST[@]:2}") ;;
                *) err "未知的额外参数: ${REST[*]}"; exit 2 ;;
            esac
        fi
        if [[ ${#REST[@]} -gt 0 ]]; then err "未知的额外参数: ${REST[*]}"; exit 2; fi
        _dispatch_mode ;;
    update-panel|panel-update)
        TMP="${TMP:-$(mktemp -d)}"
        run_panel_update; exit $? ;;
    panel-rollback|rollback-panel)
        TMP="${TMP:-$(mktemp -d)}"
        run_panel_rollback; exit $? ;;
    panel-status|--panel-status)
        show_panel_status; exit $? ;;
    client)
        rest=("${REST[@]:1}")
        run_client ${rest[@]+"${rest[@]}"}; exit $? ;;
    uninstall)
        rest=("${REST[@]:1}")
        for a in "${rest[@]+"${rest[@]}"}"; do
            case "$a" in
                server|client) ROLE="$a" ;;
                *) err "未知的额外参数: $a"; exit 2 ;;
            esac
        done
        run_uninstall; exit $? ;;
    --status|status)
        show_status; check_update; exit $? ;;
    --check-update)
        check_update; exit $? ;;
    *)
        err "未知参数: ${REST[0]}（运行 bash install.sh --help 查看用法）"
        exit 2 ;;
esac
