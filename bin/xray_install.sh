#!/bin/bash
# =========================================================
# xray--core · bin/xray_install.sh
#
# 职责（仅此而已）：
#   1. 系统环境检查
#   2. 创建 Xray 基础目录
#   3. 安装 / 更新 Xray 内核 (xrayls)
#   4. 创建基础配置 00-base.json（零节点可运行）
#   5. 创建并维护 xrayls.service
#   6. 安装终端面板 / 命令层 / 节点脚本（安装清单，见 SCRIPTS_MANIFEST）
#   7. 验证并启动
#
# Reality / XHTTP / WS / Nginx / Caddy / TLS 反代等
# 全部属于后续独立节点脚本职责，本脚本不做、不碰；
# 但它**必须把入口脚本放到安装根**（第 6 步）—— 否则用户装完内核后
# 既没有终端面板，也没有 conf/node.sh 让 kctl 能删节点。
#
# 幂等性约定：
#   - 只管理自己的文件：00-base.json、xrayls.service、xrayls 内核
#   - 绝不删除 / 覆盖 conf/ 中的其他文件（10-*.json 等节点文件）
#   - 内核已安装且为最新版本时跳过下载，可直接当更新脚本执行
# =========================================================

RED="\033[31m"
GREEN="\033[32m"
YELLOW="\033[33m"
PLAIN="\033[0m"

print_info()  { echo -e "${GREEN}[Info]${PLAIN} $1"; }
print_warn()  { echo -e "${YELLOW}[Warn]${PLAIN} $1"; }
print_error() { echo -e "${RED}[Error]${PLAIN} $1"; }

# ---------------------------------------------------------
# 固定路径（与项目全部脚本保持兼容，不得随意修改）
# ---------------------------------------------------------
INSTALL_DIR="${XRAY_INSTALL_DIR:-/root/catmi/xray}"
CONF_DIR="$INSTALL_DIR/conf"
LOG_DIR="$INSTALL_DIR/log"
OUT_DIR="$INSTALL_DIR/out"
BIN="$INSTALL_DIR/xrayls"
# 内核备份 —— 更新失败时能退回去。放 INSTALL_DIR 下, 跟着面板一起备份/删除。
CORE_BACKUP_DIR="$INSTALL_DIR/backup/core"
SERVICE_NAME="xrayls"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
XRAY_REPO_API="https://api.github.com/repos/XTLS/Xray-core/releases/latest"
XRAY_INSTALLER="https://github.com/XTLS/Xray-install/raw/main/install-release.sh"
BASE_CONF="$CONF_DIR/00-base.json"
STEP_TOTAL=7
TMP="${TMPDIR:-/tmp}/xray_install.$$"

# ---------------------------------------------------------
# 内核备份 / 回退
#
# ★ 为什么必须有: 更新内核是**不可逆**操作里最容易出事的一个 —— 新版可能
#   改了配置语义 (本项目已经踩过 allowInsecure / proxySettings / 旧版 reverse
#   被移除), 更新完服务起不来, 而原来的二进制已经被覆盖了。
#   官方安装脚本不留备份, 所以备份必须由我们自己做。
#
#   备份按版本号命名, 同一个版本只留一份; 只保留最近 5 个 —— 一个 xray
#   二进制约 30-40 MB, 无限留会把小磁盘的机器占满。
#
# ★ 这一整块**放在主流程之前**, 而且不依赖后面定义的函数:
#   原来放在 current_version() 定义之后, 于是 `rollback` 会先打印
#   "[1/7] 检查系统 / [2/7] 创建目录 / [3/7] 安装 Xray 内核" 再执行回退 ——
#   看起来像"它正在安装内核", 用户根本不敢按。
# ---------------------------------------------------------
CORE_BACKUP_KEEP=5
# 更新过程中失败时用来回退的"更新前内核"备份（只在本次真的换了内核时才设置）。
PREV_CORE_BACKUP=""
CORE_ROLLBACK_ARMED=0

# 内核版本 —— 直接问二进制, 不依赖脚本后面定义的 current_version()
_core_version_of() { # <二进制路径>
    local b="${1:-}" v=""
    [[ -x "$b" ]] || { printf 'unknown'; return; }
    v=$("$b" version 2>/dev/null | head -1 | awk '{print $2}')
    printf '%s' "${v:-unknown}"
}

backup_current_core() {
    [[ -x "$BIN" ]] || return 0
    local v; v="$(_core_version_of "$BIN")"
    mkdir -p "$CORE_BACKUP_DIR" 2>/dev/null || return 0
    local dest="$CORE_BACKUP_DIR/xray-$v"
    if [[ -f "$dest" ]]; then
        print_info "已有 ${v} 的内核备份，不重复备份"
        PREV_CORE_BACKUP="$dest"
    elif cp -f "$BIN" "$dest" 2>/dev/null; then
        chmod +x "$dest"
        print_info "已备份当前内核：${v}"
        PREV_CORE_BACKUP="$dest"
    else
        print_warn "内核备份失败（$dest），本次更新将无法回退"
    fi
    local olds
    olds="$(ls -1t "$CORE_BACKUP_DIR"/xray-* 2>/dev/null | tail -n +$((CORE_BACKUP_KEEP + 1)))"
    [[ -n "$olds" ]] && printf '%s\n' "$olds" | xargs -r rm -f
    return 0
}

list_core_backups() {
    local f found=0
    for f in "$CORE_BACKUP_DIR"/xray-*; do
        [[ -f "$f" ]] || continue
        found=1
        printf '  %-16s %-6s %s\n' "$(basename "$f" | sed 's/^xray-//')" \
            "$(du -h "$f" 2>/dev/null | cut -f1)" \
            "$(date -r "$f" '+%Y-%m-%d %H:%M' 2>/dev/null)"
    done
    [[ $found -eq 1 ]] || print_info "还没有内核备份（第一次更新时才会创建）"
}

# 更新失败时自动恢复"更新前内核"。只在本次确实备份过旧内核、且新内核替换
# 之后才武装；没有旧内核的全新安装没有可回滚的对象，不假装回滚。
_auto_rollback_core() {
    local bak="${PREV_CORE_BACKUP:-}" oldver
    [[ -n "$bak" && -f "$bak" ]] || return 0
    oldver="$(basename "$bak" | sed 's/^xray-//')"
    print_warn "安装/更新失败，自动回滚内核到 ${oldver} ..."
    if cp -f "$bak" "$BIN" 2>/dev/null && chmod +x "$BIN" 2>/dev/null; then
        print_info "内核已回滚：$(_core_version_of "$BIN")"
        if [[ "$INSTALL_DIR" == "/root/catmi/xray" ]]; then
            if systemctl restart "$SERVICE_NAME" >/dev/null 2>&1; then
                sleep 1
                if systemctl is-active --quiet "$SERVICE_NAME"; then
                    print_info "旧内核服务已恢复运行"
                else
                    print_warn "旧内核已恢复，但服务未保持运行，请检查 journalctl -u ${SERVICE_NAME}"
                fi
            else
                print_warn "旧内核已恢复，但 systemd 重启失败，请检查 journalctl -u ${SERVICE_NAME}"
            fi
        fi
    else
        print_warn "内核自动回滚失败（写不进 ${BIN}）；备份在 ${bak}，可手动执行：bash ${BASH_SOURCE[0]:-$0} rollback ${oldver}"
    fi
    return 0
}

rollback_core() {
    local want="${1:-}" picks=() f cur
    mapfile -t picks < <(ls -1t "$CORE_BACKUP_DIR"/xray-* 2>/dev/null)
    if ((${#picks[@]} == 0)); then
        print_error "没有可回退的内核备份：$CORE_BACKUP_DIR"
        return 1
    fi
    if [[ -z "$want" ]]; then
        print_info "可回退的内核版本："
        list_core_backups
        printf '  要回退到哪个版本？（直接回车取消）: '
        read -r want || return 1
        [[ -n "$want" ]] || { print_info "已取消"; return 0; }
    fi
    f="$CORE_BACKUP_DIR/xray-$want"
    [[ -f "$f" ]] || f="$want"
    [[ -f "$f" ]] || { print_error "找不到备份：$want"; list_core_backups; return 1; }

    cur="$(_core_version_of "$BIN")"
    print_warn "将把内核换成 $(basename "$f" | sed 's/^xray-//')（当前 ${cur}）"
    # 回退前把**当前**的也备份一份 —— 回退本身也可能选错版本
    backup_current_core >/dev/null 2>&1 || true
    if ! cp -f "$f" "$BIN"; then
        print_error "回退失败：写不进 $BIN"; return 1
    fi
    chmod +x "$BIN"
    print_info "内核已替换为：$(_core_version_of "$BIN")"
    # 换完必须校验: 旧配置未必被旧内核接受。只做语法校验, **不自动重启** ——
    # 让用户自己决定什么时候切。
    if "$BIN" run -test -c "$INSTALL_DIR/config.json" >/dev/null 2>&1; then
        print_info "配置校验通过"
    else
        print_warn "配置校验未通过 —— 当前配置可能不被这个版本接受，先别重启服务"
    fi
    print_info "确认无误后再重启：systemctl restart $SERVICE_NAME"
    return 0
}

# =========================================================
# 终端面板 / 命令层 / 节点脚本 —— **安装清单**
#
# ★ 为什么必须在这里（2026-12-10 真机验证结论）：
#   本脚本原来是**纯内核安装器**：只装 xrayls、conf/00-base.json、systemd 单元。
#   而"用户真正看得见的东西"不在任何安装器的清单里 ——
#       xray-panel.sh   终端面板
#       kctl.sh         命令层（面板与 PCC 的唯一数据来源）
#       conf/node.sh    节点管理 + **删除**入口（kctl server node remove 的真前提）
#       conf/mknode.sh  建节点入口（kctl server node create 的真前提）
#       conf/batch.sh   批量节点入口
#       conf/lib/*      上面这些脚本共用的库
#   后果不是"少个文件"，而是**功能成片消失**：RN 真机实测内核在跑、kctl 在，
#   但 `ls /root/catmi/xray/xray-panel.sh` → 不存在（用户原话："xray 明明有
#   终端面板，是没安装还是什么原因？"），同时 conf/node.sh 缺失让 kctl 的
#   server.node.remove 自报 UNSUPPORTED，删除功能整条不可用。
#
# ★ 源从哪来：优先**本脚本旁边的仓库树**（从检出里跑 bin/xray_install.sh 时，
#   上级目录就是仓库根）。**默认不联网** —— 内核安装器不该顺带分发面板；
#   机器上只有 bin/xray_install.sh 一份文件时如实报"没有源、跳过"，不假装装过。
#   要补齐请用 install.sh（它才是分发面板的入口），或用
#   XRAY_SCRIPTS_SRC=<仓库根> 指定源。
# ★ 幂等：内容相同就一个字节都不写；覆盖前把旧文件备份到
#   $INSTALL_DIR/backup/scripts/<时间戳>/（按相对路径保留）。
# ★ 失败绝不阻断内核安装：这些是锦上添花，内核起不来才是事故。
# =========================================================
SCRIPTS_SRC_DIR="${XRAY_SCRIPTS_SRC:-}"
SCRIPTS_BACKUP_DIR=""
SCRIPTS_MANIFEST=(
    "xray-panel.sh"
    "kctl.sh"
    "install-preset.sh"
    "bin/xray_install.sh"
    "uninstall_xray.sh"
    "VERSION"
    "tools/check_preset_install.sh"
    "conf/node.sh"
    "conf/mknode.sh"
    "conf/batch.sh"
)
# 目录型条目：整棵复制 —— conf/lib 少一个 nodes.py / print.sh，node.sh 就起不来
# presets/ = 无交互预设安装的默认值/档位组合真源（install-preset.sh 按它读）。
SCRIPTS_DIR_MANIFEST=("conf/lib" "presets")

_scripts_src_root() {  # 打印仓库根（同时有 xray-panel.sh 与 kctl.sh）
    local self c
    self="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd -P)" || self="."
    for c in "$SCRIPTS_SRC_DIR" "$(dirname "$self")" "$self" "$INSTALL_DIR/.src"; do
        [[ -n "$c" && -d "$c" ]] || continue
        if [[ -f "$c/xray-panel.sh" && -f "$c/kctl.sh" ]]; then
            printf '%s' "$c"
            return 0
        fi
    done
    return 1
}

# 落一个文件：0 = 写入, 1 = 内容一致跳过, 2 = 失败
_scripts_install_one() { # <源> <目标> <权限>
    local src="$1" dest="$2" mode="${3:-0755}" rel
    if [[ -f "$dest" ]] && cmp -s "$src" "$dest" 2>/dev/null; then
        return 1
    fi
    mkdir -p "$(dirname "$dest")" 2>/dev/null || return 2
    if [[ -f "$dest" ]]; then
        rel="${dest#"$INSTALL_DIR"/}"
        mkdir -p "$SCRIPTS_BACKUP_DIR/$(dirname "$rel")" 2>/dev/null
        cp -a "$dest" "$SCRIPTS_BACKUP_DIR/$rel" 2>/dev/null || true
    fi
    cp -f "$src" "$dest.tmp" 2>/dev/null || { rm -f "$dest.tmp"; return 2; }
    chmod "$mode" "$dest.tmp" 2>/dev/null
    if ! mv -f "$dest.tmp" "$dest" 2>/dev/null; then
        rm -f "$dest.tmp"
        return 2
    fi
    return 0
}

scripts_deploy() {  # [--dry-run]
    local dry=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run|-n) dry=1; shift ;;
            *) print_error "scripts-deploy 不认的参数：$1（可用：--dry-run）"; return 2 ;;
        esac
    done

    local src rel f rc existed
    local n_new=0 n_upd=0 n_same=0 n_fail=0
    local -a files=()

    if ! src="$(_scripts_src_root)"; then
        print_warn "本机没有仓库脚本源（只找到 bin/xray_install.sh 这一份）—— 面板/命令层本次跳过"
        print_warn "  补齐办法：跑一次 install.sh，或从仓库把 xray-panel.sh / kctl.sh / conf/ 放到 $INSTALL_DIR"
        return 0
    fi
    print_info "脚本源：$src"

    for rel in "${SCRIPTS_MANIFEST[@]}"; do
        [[ -f "$src/$rel" ]] && files+=("$rel")
    done
    for rel in "${SCRIPTS_DIR_MANIFEST[@]}"; do
        [[ -d "$src/$rel" ]] || continue
        while IFS= read -r f; do
            files+=("${f#"$src"/}")
        done < <(find "$src/$rel" -type f -not -path '*/__pycache__/*' 2>/dev/null | sort)
    done

    if [[ ${#files[@]} -eq 0 ]]; then
        print_warn "源里没有可装的脚本（$src）—— 跳过"
        return 0
    fi

    SCRIPTS_BACKUP_DIR="$INSTALL_DIR/backup/scripts/$(date +%Y%m%d-%H%M%S)"

    for rel in "${files[@]}"; do
        local s="$src/$rel" d="$INSTALL_DIR/$rel" mode=0755
        case "$rel" in
            *.py) mode=0644 ;;
            *.conf|*.md|VERSION) mode=0644 ;;
        esac
        existed=0
        [[ -f "$d" ]] && existed=1

        if [[ "$dry" == "1" ]]; then
            if (( existed )) && cmp -s "$s" "$d" 2>/dev/null; then
                printf '  [dry-run] 不变   %s\n' "$rel"
                n_same=$((n_same + 1))
            elif (( existed )); then
                printf '  [dry-run] 更新   %s\n' "$rel"
                n_upd=$((n_upd + 1))
            else
                printf '  [dry-run] 新增   %s\n' "$rel"
                n_new=$((n_new + 1))
            fi
            continue
        fi

        _scripts_install_one "$s" "$d" "$mode"
        rc=$?
        if [[ $rc -eq 0 ]]; then
            if (( existed )); then
                n_upd=$((n_upd + 1))
                printf '  [更新] %s\n' "$rel"
            else
                n_new=$((n_new + 1))
                printf '  [新增] %s\n' "$rel"
            fi
        elif [[ $rc -eq 1 ]]; then
            n_same=$((n_same + 1))
        else
            n_fail=$((n_fail + 1))
            print_warn "写入失败：$rel → $d"
        fi
    done

    if [[ "$dry" == "1" ]]; then
        print_info "预演结果：新增 $n_new / 更新 $n_upd / 不变 $n_same（未写任何文件）"
        return 0
    fi

    print_info "面板/脚本层：新增 $n_new / 更新 $n_upd / 不变 $n_same / 失败 $n_fail"

    # 装完自检：三件"缺了就让功能整片消失"的文件必须在位且语法过得去
    local miss="" need
    for need in xray-panel.sh kctl.sh conf/node.sh; do
        [[ -f "$INSTALL_DIR/$need" ]] || miss+=" $need"
    done
    if [[ -n "$miss" ]]; then
        print_warn "仍缺:$miss —— 终端面板/删节点会不完整"
    else
        print_info "面板与命令层已就位：xray-panel.sh + kctl.sh + conf/node.sh"
        print_info "  进面板：bash $INSTALL_DIR/xray-panel.sh"
    fi
    for need in xray-panel.sh kctl.sh conf/node.sh install-preset.sh; do
        [[ -f "$INSTALL_DIR/$need" ]] || continue
        bash -n "$INSTALL_DIR/$need" 2>/dev/null || print_warn "语法检查不过（bash -n）：$need"
    done
    # 无交互预设安装：入口 + 默认值/档位组合缺了，PCC 的按预设安装就落不了地。
    # 源里没有（旧镜像/老检出）只 warn，不挡内核安装。
    for need in install-preset.sh presets/defaults.conf presets/profiles.conf; do
        [[ -f "$INSTALL_DIR/$need" ]] || print_warn "缺少 $need —— 无交互预设安装不可用"
    done
    [[ -d "$SCRIPTS_BACKUP_DIR" ]] && print_info "被覆盖文件的备份：$SCRIPTS_BACKUP_DIR"
    return 0
}

# ---------------------------------------------------------
# 带参数 -> 只做这一件事就退出; 不带参数 -> 走完整安装流程。
# 放在这里(主流程之前、路径定义之后)是为了让 rollback **不打印安装步骤**。
# ---------------------------------------------------------
case "${1:-}" in
    rollback)       rollback_core "${2:-}"; exit $? ;;
    list-backups)   list_core_backups;      exit $? ;;
    # 只装面板/命令层/节点脚本（不动内核、不重启服务）
    scripts-deploy) shift; scripts_deploy "$@"; exit $? ;;
    "")             : ;;
    *) print_error "未知参数：$1（可用：rollback [版本] | list-backups | scripts-deploy [--dry-run]）"; exit 2 ;;
esac
mkdir -p "$TMP"
REL_TMP="$TMP/install-release.log"
UNZIP_OK=0
trap 'rm -rf "$TMP"' EXIT

die() {
    print_error "$1"
    print_error "失败命令：$2"
    if [[ "${CORE_ROLLBACK_ARMED:-0}" == "1" ]]; then
        CORE_ROLLBACK_ARMED=0
        _auto_rollback_core
    fi
    print_error "建议排查：journalctl -u ${SERVICE_NAME} -b --no-pager"
    exit 1
}

# =========================================================
# [1/7] 系统环境检查
# =========================================================
S=0
section() {
    S=$((S + 1))
    echo -e "${GREEN}[$S/$STEP_TOTAL]${PLAIN} $1"
}

section "检查系统"

[[ $EUID -ne 0 ]] && { print_error "必须使用 root 用户运行此脚本。"; exit 1; }

if [[ "$(uname -s)" != "Linux" ]]; then
    print_error "仅支持 Linux 系统，当前为 $(uname -s)。"
    exit 1
fi

CPU_ARCH="$(uname -m)"
case "$CPU_ARCH" in
    x86_64|amd64|aarch64|arm64|s390x|ppc64le) ;;
    *) print_error "不支持的 CPU 架构：$CPU_ARCH（支持 x86_64 / aarch64 / s390x / ppc64le）"; exit 1 ;;
esac

if ! command -v systemctl >/dev/null 2>&1; then
    print_error "未检测到 systemctl，需要 systemd 环境。"
    exit 1
fi

if ! systemctl is-system-running >/dev/null 2>&1; then
    # degraded（常见于 VPS）可以继续；其他异常仅提示
    if ! systemctl is-system-running 2>&1 | grep -q "degraded"; then
        print_warn "systemd 未处于 running/degraded 状态，服务操作可能失败。"
    fi
fi

# 缺少必要命令时尝试用包管理器补齐
ensure_cmds() {
    local missing=()
    local c
    for c in cat curl awk sed grep sort tr mv chmod mkdir; do
        command -v "$c" >/dev/null 2>&1 || missing+=("$c")
    done
    ((${#missing[@]} == 0)) && return 0

    print_warn "缺少命令：${missing[*]}，尝试自动安装..."
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update -y >/dev/null 2>&1 && apt-get install -y curl coreutils gawk sed grep >/dev/null 2>&1
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y curl coreutils gawk sed grep >/dev/null 2>&1
    elif command -v yum >/dev/null 2>&1; then
        yum install -y curl coreutils gawk sed grep >/dev/null 2>&1
    elif command -v pacman >/dev/null 2>&1; then
        pacman -Sy --noconfirm curl coreutils gawk sed grep >/dev/null 2>&1
    fi
    for c in "${missing[@]}"; do
        command -v "$c" >/dev/null 2>&1 || die "缺少必要命令 '$c' 且自动安装失败" "请手动安装后重跑（如：apt install curl coreutils gawk）"
    done
}
ensure_cmds

print_info "系统检查通过（架构：${CPU_ARCH}）"

# =========================================================
# [2/7] 创建 Xray 基础目录
# =========================================================
section "创建目录"

mkdir -p "$CONF_DIR" "$LOG_DIR" "$OUT_DIR" \
    || die "无法创建基础目录" "mkdir -p $CONF_DIR $LOG_DIR $OUT_DIR"
print_info "目录就绪：$CONF_DIR / $LOG_DIR / $OUT_DIR"

# =========================================================
# [3/7] 安装 / 更新 Xray 内核
#       幂等：已安装且为最新版本时跳过；旧版本才更新
# =========================================================
section "安装 Xray 内核"

current_version() {
    [[ -x "$BIN" ]] && "$BIN" -version 2>/dev/null | awk 'NR==1{print $2; exit}'
}

latest_version() {
    local tag=""
    # 优先：GitHub API
    tag="$(curl -fsSL --max-time 15 "$XRAY_REPO_API" 2>/dev/null | grep -m1 '"tag_name"' | cut -d'"' -f4)"
    # 备用：跟随 releases/latest 重定向获取 tag
    [[ -z "$tag" ]] && tag="$(basename "$(curl -fsSL -o /dev/null -w '%{url_effective}' --max-time 15 https://github.com/XTLS/Xray-core/releases/latest 2>/dev/null)")"
    echo "${tag#v}"
}

# arch -> Xray-core release 资产名映射
asset_arch() {
    case "$CPU_ARCH" in
        x86_64|amd64)  echo "Xray-linux-64.zip" ;;
        aarch64|arm64) echo "Xray-linux-arm64-v8a.zip" ;;
        s390x)         echo "Xray-linux-s390x.zip" ;;
        ppc64le)       echo "Xray-linux-ppc64le.zip" ;;
        *)             echo "" ;;
    esac
}

install_core() {
    command -v unzip >/dev/null 2>&1 && UNZIP_OK=1
    # 路径 A：官方 install-release.sh（首选）
    if bash -c "$(curl -fsSL "$XRAY_INSTALLER")" @ install >"$REL_TMP" 2>&1; then
        [[ -x /usr/local/bin/xray ]] || { print_error "官方安装脚本执行后 /usr/local/bin/xray 不存在"; return 1; }
        cp -f /usr/local/bin/xray "$BIN"
        chmod +x "$BIN"
        return 0
    fi
    tail -5 "$REL_TMP" 2>/dev/null

    # 路径 B（备用）：API 限流时直接下载 release zip 手工部署
    print_warn "官方安装脚本失败（可能为 GitHub API 限流），尝试直接下载 release 包 ..."
    local asset
    asset="$(asset_arch)"
    if [[ -z "$asset" ]]; then
        print_error "不支持的架构：$CPU_ARCH"; return 1
    fi
    if [[ "$UNZIP_OK" != "1" ]]; then
        print_error "缺少 unzip 且官方安装脚本失败，无法部署内核"; return 1
    fi
    local zip="$TMP/xray-core.zip"
    local ok=0 i
    for i in 1 2 3; do
        if curl -fL --max-time 300 -o "$zip" "https://github.com/XTLS/Xray-core/releases/download/v${LAT_VER}/${asset}" 2>>"$REL_TMP"; then
            ok=1; break
        fi
        sleep 2
    done
    if [[ $ok -ne 1 ]]; then
        print_error "release 包下载失败（版本 ${LAT_VER}，已重试 3 次），最近输出："
        tail -5 "$REL_TMP" 2>/dev/null
        return 1
    fi
    mkdir -p "$TMP/xray-pkg"
    unzip -o "$zip" xray geoip.dat geosite.dat -d "$TMP/xray-pkg" >>"$REL_TMP" 2>&1 \
        || { print_error "解压 release 包失败，详细输出：$REL_TMP"; return 1; }
    mv -f "$TMP/xray-pkg/xray" /usr/local/bin/xray
    chmod +x /usr/local/bin/xray
    cp -f /usr/local/bin/xray "$BIN"
    chmod +x "$BIN"
    return 0
}

CUR_VER="$(current_version)"
if [[ -x "$BIN" ]]; then
    print_info "已检测到内核：$BIN（版本 ${CUR_VER:-未知}）"
else
    print_info "未检测到内核，将执行全新安装"
fi

LAT_VER="$(latest_version)"
if [[ -z "$LAT_VER" ]]; then
    if [[ -x "$BIN" ]]; then
        print_warn "无法获取最新版本号（网络受限？），保留现有内核 ${CUR_VER}"
    else
        die "无法获取 Xray 最新版本号" "curl $XRAY_REPO_API"
    fi
else
    if [[ -n "$CUR_VER" && "$(printf '%s\n%s\n' "$LAT_VER" "$CUR_VER" | sort -V | tail -1)" == "$CUR_VER" ]]; then
        print_info "当前内核 ${CUR_VER} 已是最新版本（最新：${LAT_VER}），跳过下载"
    else
        print_info "开始安装/更新内核 ${CUR_VER:-无} -> ${LAT_VER}"
        # 更新前留一份 —— 官方安装脚本会直接覆盖, 不留备份就真的退不回去了
        backup_current_core
        # 本次确实有旧内核备份才武装自动回滚（全新安装没有可退的版本）
        [[ -n "$PREV_CORE_BACKUP" && -f "$PREV_CORE_BACKUP" ]] && CORE_ROLLBACK_ARMED=1
        if ! install_core; then
            die "Xray 内核安装/更新失败" "bash <(curl $XRAY_INSTALLER) @ install"
        fi
        print_info "内核已安装/更新至：$(current_version)"
    fi
fi

[[ -x "$BIN" ]] || die "内核二进制不存在：$BIN" "检查步骤 [3/7] 的输出"

# geo 数据由官方安装在 /usr/local/share/xray，供 geosite / geoip 路由使用
[[ -d /usr/local/share/xray ]] && export XRAY_LOCATION_ASSET=/usr/local/share/xray

# =========================================================
# [4/7] 创建基础配置（仅管理 00-base.json，绝不触碰节点文件）
# =========================================================
section "创建基础配置"

write_base_conf() {
    # 只含所有节点共同需要的基础内容：
    #   - 日志（access/error -> 项目日志目录，不硬编码其他位置）
    #   - 基础 outbound（tag "direct" / "block"，与现有节点脚本兼容）
    # 不含任何 inbound / UUID / Reality / WS / XHTTP / 端口 / 节点参数
    cat > "$BASE_CONF" <<EOF
{
  "log": {
    "access": "${LOG_DIR}/access.log",
    "error": "${LOG_DIR}/error.log",
    "loglevel": "warning"
  },
  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom",
      "settings": {
        "domainStrategy": "UseIP"
      }
    },
    {
      "tag": "block",
      "protocol": "blackhole"
    }
  ]
}
EOF
}

if [[ -f "$BASE_CONF" ]]; then
    # 幂等：基础配置已存在则原样保留，仅校验 JSON 合法性
    if "$BIN" -test -config "$BASE_CONF" >/dev/null 2>&1; then
        print_info "基础配置已存在且合法，保持不变：$BASE_CONF"
    else
        print_warn "基础配置无法被当前内核解析，详细原因："
        "$BIN" -test -config "$BASE_CONF" 2>&1 | tail -5
        die "基础配置 $BASE_CONF 非法且拒绝自动覆盖（请手动修复或删除后重装）" "$BIN -test -config $BASE_CONF"
    fi
else
    write_base_conf
    print_info "已生成基础配置：$BASE_CONF（零节点即可运行）"
fi

# 未来节点脚本在自己的文件中声明 inbound / 路由：
#   e.g. 10-reality.json / 20-xhttp.json —— 本次绝不创建。

# =========================================================
# [5/7] 安装并维护 xrayls.service
#       幂等：内容一致不重写；否则写入并 daemon-reload + enable
# =========================================================
section "安装 systemd 服务"

gen_unit() {
    cat <<EOF
[Unit]
Description=${SERVICE_NAME} Service
After=network.target

[Service]
ExecStart=${BIN} -confdir ${CONF_DIR}
WorkingDirectory=${INSTALL_DIR}
Restart=on-failure
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
}

if [[ "$INSTALL_DIR" != "/root/catmi/xray" ]]; then
    # 测试模式：不允许污染真实服务
    print_warn "检测到 XRAY_INSTALL_DIR=$INSTALL_DIR（测试模式），跳过 systemd 安装与启动"
else
    TMP_UNIT=$(mktemp)
    gen_unit > "$TMP_UNIT"
    if [[ -f "$SERVICE_FILE" ]] && diff -q "$TMP_UNIT" "$SERVICE_FILE" >/dev/null 2>&1; then
        print_info "服务文件已是最新，无需修改"
    else
        gen_unit > "$SERVICE_FILE" || die "无法写入服务文件" "gen unit -> $SERVICE_FILE"
        systemctl daemon-reload || die "systemd daemon-reload 失败" "systemctl daemon-reload"
        print_info "服务文件已写入：$SERVICE_FILE"
    fi
    rm -f "$TMP_UNIT"

    if ! systemctl enable "$SERVICE_NAME" >/dev/null 2>&1; then
        print_warn "enable 失败（systemd 可能未完全可用），继续执行"
    fi
    print_info "服务已就绪并开机自启：${SERVICE_NAME}.service"
fi

# =========================================================
# [6/7] 安装终端面板 / 命令层 / 节点脚本
#
# 用户装完内核的第一件事就是"面板在哪"。这一步把 xray-panel.sh（kctl 薄壳）、
# kctl.sh 与 conf/{node,mknode,batch}.sh + conf/lib 落到安装根 —— 否则内核在跑，
# 终端却既没有面板、也删不了节点（kctl server node remove 缺 conf/node.sh）。
# 失败只告警，不阻断内核启动。
# =========================================================
section "安装终端面板与脚本层"
scripts_deploy || print_warn "面板/脚本层没装全 —— 内核不受影响，但终端面板可能点不动（原因见上面每条）"

# =========================================================
# [7/7] 配置验证并启动
# =========================================================
section "验证并启动"

# 1) 内核可执行
"$BIN" -version >/dev/null 2>&1 || die "内核无法执行：$BIN" "$BIN -version"

# 2) 基础配置存在且 JSON 合法
[[ -f "$BASE_CONF" ]] || die "缺少基础配置 $BASE_CONF" "检查步骤 [4/7]"
if ! "$BIN" -test -config "$BASE_CONF" >/dev/null 2>&1; then
    print_error "基础配置 $BASE_CONF 验证失败，原因："
    "$BIN" -test -config "$BASE_CONF" 2>&1 | tail -5
    die "基础配置验证失败" "$BIN -test -config $BASE_CONF"
fi

# 3) -confdir 整体测试（验证合并结果；旧节点文件语法错误会在此暴露）
if ! "$BIN" -confdir "$CONF_DIR" -test >/dev/null 2>&1; then
    print_error "confdir 整体配置测试失败（可能是某个具体配置文件语法问题）："
    "$BIN" -confdir "$CONF_DIR" -test 2>&1 | tail -8
    die "confdir 整体配置测试失败" "$BIN -confdir $CONF_DIR -test"
fi

# 4) 启动 / 重启 systemd 服务，并确认不会立即退出
if [[ "$INSTALL_DIR" == "/root/catmi/xray" ]]; then
    if ! systemctl restart "$SERVICE_NAME"; then
        systemctl status "$SERVICE_NAME" --no-pager 2>/dev/null | tail -15
        die "systemd 启动 ${SERVICE_NAME}.service 失败" "systemctl restart $SERVICE_NAME"
    fi
    sleep 3
    if ! systemctl is-active --quiet "$SERVICE_NAME"; then
        systemctl status "$SERVICE_NAME" --no-pager 2>/dev/null | tail -15
        print_error "服务启动后立即退出或未运行，请检查：journalctl -u ${SERVICE_NAME} -b --no-pager"
        die "服务未能保持运行" "systemctl status $SERVICE_NAME"
    fi
    print_info "服务运行中：systemctl status $SERVICE_NAME"
fi
CORE_ROLLBACK_ARMED=0

echo -e "${GREEN}------------------------------${PLAIN}"
echo -e "${GREEN}Xray 内核安装完成${PLAIN}"
echo -e "配置目录：${CONF_DIR}"
echo -e "日志目录：${LOG_DIR}"
echo -e "服务：${SERVICE_NAME}.service"
echo -e "${GREEN}------------------------------${PLAIN}"
echo "提示：Reality / XHTTP / WS 等节点配置请使用对应独立节点脚本（写入 ${CONF_DIR}/ 下自己的文件，例如 10-*.json）。"
