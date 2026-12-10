#!/usr/bin/env bash
# =============================================================
# xray--core 安装引导
#
#   bash <(curl -fsSL <仓库>/install.sh)              # 选择 服务端 / 客户端
#   bash <(curl -fsSL <仓库>/install.sh) server       # 直接进服务端面板
#   bash <(curl -fsSL <仓库>/install.sh) client       # 直接装/进客户端
#   bash <(curl -fsSL <仓库>/install.sh) uninstall    # 卸载(服务端 / 客户端 二选一)
#   bash <(curl -fsSL <仓库>/install.sh) --status     # 只报告状态
#   bash <(curl -fsSL <仓库>/install.sh) server update   # 强制取远端最新版再进
#
#   ---- 面板自身 (更新 / 回退) ----
#   bash <(curl -fsSL <仓库>/install.sh) update-panel     # 手动更新面板脚本
#   bash <(curl -fsSL <仓库>/install.sh) panel-rollback   # 回退到上一个版本
#   bash <(curl -fsSL <仓库>/install.sh) panel-status     # 看当前版本与备份
#
#   进服务端面板时会**自动**比对一次远端 (可用 XRAY_NO_UPDATE=1 跳过,
#   时限 XRAY_UPDATE_BUDGET 默认 20 秒; 连不上就用本机这份继续进)。
#   面板里也有同一组入口: 主菜单 12) 更新面板脚本。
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
# 装了没有的判据 —— 看**内核在不在**, 而不是看某个具体文件名。
#
# ★ 原来判的是 "$SRV_ROOT/config.json"。那是老安装器才会写的文件, 现在的
#   bin/xray_install.sh 写的是 conf/00-base.json —— 于是**刚装完也报"未安装"**,
#   用户以为没装上, 又去装一遍。这类"判据盯错了东西"比不判更糟:
#   它给出的结论是反的, 而且看起来很确定。
srv_installed() {
    [[ -x "$SRV_ROOT/xrayls" ]] && return 0
    [[ -d "$SRV_ROOT/conf" && -n "$(ls -A "$SRV_ROOT/conf" 2>/dev/null)" ]] && return 0
    return 1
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
    return 0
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

# ---------------------------------------------------------------- 服务端
run_server() {
    if srv_installed; then
        say "已安装: $SRV_ROOT (xrayls: $(srv_service))"
    else
        # ★ 这里原来写的是"选第 1 项" —— 而面板主菜单 1) 是「添加节点」,
        #   装内核在 7) 安装/更新内核 → 1)。照着提示点会进建节点向导,
        #   然后在没有内核的情况下迷路。
        say "服务端未安装 —— 进入面板后选 7) 安装 / 更新内核 → 1) 安装 / 更新"
    fi

    TMP="${TMP:-$(mktemp -d)}"
    local rc=0 upd=0
    # ★ 进门先看一眼远端 —— 但**绝不为它停下**。
    # ★ 每次进门都查 —— **不要**加"是不是终端"这类条件。
    #   第一版加过, 结果是"交互式进来会更新、管道/脚本进来永远不更新",
    #   同一台机器两种行为。而进门检查的全部代价就是一个有时限的网络请求
    #   (PANEL_BUDGET, 默认 20 秒), 失败了也照常进面板。
    if [[ "${XRAY_NO_UPDATE:-0}" == "1" || "${XRAY_UPDATE_BUDGET:-20}" == "0" ]]; then
        say "已跳过更新检查 (XRAY_NO_UPDATE=1 / 时限为 0)"
    else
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
        p=$(_local_find "xray-panel.sh") || p=""
        [[ -n "$p" ]] && warn "改用找到的本地副本: $p (它可能不是最新版)"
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
    #   落点 $SRV_ROOT 在安装/升级途中只被 mkdir -p 触碰, bin/xray_install.sh
    #   不删安装根, 所以先落的文件能活到装完。
    #
    #   什么时候强制走远端 (升级路径):
    #     · 面板刚被换成新版 (rc=0) —— kctl 与面板同仓库、同一次发布, 一起刷。
    #   本机**还没有** kctl 时不强制远端: 走 _get 的"本地优先" ——
    #   从仓库检出跑 (bash install.sh) 的话, 旁边那份就是这个版本的 kctl,
    #   一次网络都不该发; 老机器 (没有本地那份) 才会真去远端取, 于是也补得上。
    local kremote=0
    (( upd == 1 && rc == 0 )) && kremote=1
    kctl_land "$SRV_ROOT" "$kremote" || true

    # ★ 面板本身也往安装根落一份（§F-2）：$SRV_ROOT/xray-panel.sh。
    #   .panel/ 托管副本照旧（自动更新/回退走它），安装根这份是"用户找得到"
    #   的兼容入口。失败只 warn，绝不挡住 exec 进面板。
    panel_land_root "$p" || true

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
    # 这些命令就是 kernelcli 在**客户端机器**上要的那几个。
    # 落点 $CLI_PREFIX 满足 kctl.sh:85 的 _is_root (前缀里有 nodes/), 且
    # bin/xbd 就在旁边 → role=client, XBD_BIN 也能自己找到。
    # ★ 只在安装根**已经存在**时落: 不拿 kctl 去预先创建前缀 ——
    #   否则 cli_installed() (只判 -d) 会把一个半截目录报成"客户端已安装"。
    #   代价: 全新客户端那一次 (前缀还不存在) 落不了, 装完再进一次
    #   `install.sh client` 或 `client update` 就会落。要"首次就带上"得把
    #   kctl.sh 打进发布包 (Client/RUN.sh 的拷贝清单), 属发布流程, 见交付说明。
    [[ -d "$CLI_PREFIX" ]] && { kctl_land "$CLI_PREFIX" 0 || true; }

    if [[ "$force" == "0" ]] && cli_installed && [[ -x "$CLI_PREFIX/bin/xbd" ]]; then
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
    TMP="${TMP:-$(mktemp -d)}"
    local l="$TMP/l.sh"
    _get "Client/l.sh" "$l" \
        || die "本机没有客户端安装器、远端也取不到 (镜像链全不通?)"
    exec bash "$l" ${pass[@]+"${pass[@]}"}
}

# ---------------------------------------------------------------- 更新
#
# 「更新」= 走安装器把脚本与内核同步到最新（等价于在客户端面板里选更新）。
# 单独拎出来是因为它和"进入面板"现在是两件事: 进面板不联网, 更新才下载。
run_update() {
    printf '\n  更新哪一个?\n'
    printf '    1) 服务端 (xray-panel.sh + conf/ + 内核不动)\n'
    printf '    2) 客户端 (xbd 全套 + 面板 + Web UI)\n'
    printf '    0) 返回\n'
    printf '  选择: '
    local c; read -r c || return 0
    case "$c" in
        1) FORCE_REMOTE=1; run_server ;;
        2) run_client update ;;
        0|"") return 0 ;;
        *) warn "无效选择" ;;
    esac
}

# ---------------------------------------------------------------- 卸载
run_uninstall() {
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
            TMP="${TMP:-$(mktemp -d)}"
            local u="$TMP/uninstall_xray.sh"
            _get "uninstall_xray.sh" "$u" \
                || die "本机没有卸载脚本、远端也取不到 (镜像链全不通?)"
            case "$keep" in
                n|N|no|NO) bash "$u" ;;
                *)         bash "$u" --keep-data ;;
            esac
            ;;
        2)
            if [[ -x "$CLI_PREFIX/uninstall-xray-client.sh" ]]; then
                bash "$CLI_PREFIX/uninstall-xray-client.sh"
            else
                TMP="${TMP:-$(mktemp -d)}"
                local u="$TMP/uninstall-client.sh"
                _get "Client/uninstall-xray-client.sh" "$u" \
                    || die "本机没有客户端卸载脚本、远端也取不到 (镜像链全不通?)"
                bash "$u"
            fi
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
case "${1:-}" in
    server)
        shift || true
        for a in "$@"; do
            case "$a" in update|--update|-u|upgrade) FORCE_REMOTE=1; XRAY_FORCE_UPDATE=1 ;; esac
        done
        run_server ;;
    update-panel|panel-update)
        # 面板里「更新面板脚本」也走这一条 —— 面板自己不能给自己做手术,
        # 落地/备份/语法检查/回滚只有一份实现, 就在这个脚本里。
        TMP="${TMP:-$(mktemp -d)}"
        run_panel_update ;;
    panel-rollback|rollback-panel)
        TMP="${TMP:-$(mktemp -d)}"
        run_panel_rollback ;;
    panel-status|--panel-status)
        show_panel_status ;;
    client)          shift; run_client "$@" ;;
    uninstall)       run_uninstall ;;
    --status|status) show_status; check_update ;;
    --check-update)  check_update ;;
    -h|--help)
        sed -n '2,21p' "${BASH_SOURCE[0]:-$0}" | sed 's/^# \{0,1\}//'
        ;;
    "")              main_menu ;;
    *)               die "未知参数: $1 (可用: server | client | uninstall | update-panel | panel-rollback | panel-status | --status | --check-update)" ;;
esac