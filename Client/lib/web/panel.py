#!/usr/bin/env python3
"""Xray Client Web Manager — 面板后端。

设计要点：
    * **唯一一个 Xray 实例**，同时提供 SOCKS 与 HTTP 两个 LAN 入站，并始终带
      XRAY_BROWSER_DIALER —— 所以不存在"普通模式 / Browser Dialer 模式"的切换，
      也没有第二条 SOCKS 端口。节点是共享资产，换节点不改任何服务。
    * Browser Dialer 是**节点的属性**：当前节点是 xhttp/websocket 且非 REALITY 时
      Xray 把 TLS 交给 Chromium，否则自己完成 TLS。状态栏如实显示"这个节点走哪条路"。
    * Chromium 是 Browser Dialer 的运行时依赖，面板只控制它开/关：
      它是唯一实例的常驻依赖，停掉后依赖浏览器拨号的节点会失败，其余节点不受影响。

安全：只监听配置里的地址；可选访问令牌；动作走白名单，参数以 argv 传递。
"""
from __future__ import annotations

import hmac
import json
import os
import re
import secrets
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
from html import escape
from http.cookies import SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PREFIX = os.environ.get("XBD_PREFIX", "/opt/xray-browser-dialer")
DIST = os.path.join(PREFIX, "xbd-dist")
NODES = os.path.join(PREFIX, "nodes")
CONF = os.path.join(PREFIX, "config")
RUNTIME = os.path.join(PREFIX, "runtime")

U_XRAY = "xray-client.service"
U_CHROMIUM = "chromium-browser-dialer.service"
U_PANEL = "browser-dialer-panel.service"
U_TIMER = "browser-dialer-health.timer"
U_SHARE = "xbd-share.service"        # 局域网配置分发（xbd share / 面板「分享」页）

STATE_PY = os.path.join(DIST, "lib", "state.py")
COMPAT_PY = os.path.join(DIST, "lib", "compat.py")
NODE_PY = os.path.join(DIST, "lib", "node.py")
GENCONFIG_PY = os.path.join(DIST, "lib", "genconfig.py")

sys.path.insert(0, os.path.join(DIST, "lib"))
import subs as _subs          # noqa: E402
import xrayapi                 # noqa: E402

# 多出站模式下 balancer 的名字。与 genconfig.py 的 BALANCER 必须一致。
BALANCER = "xbd-bal"

BIND_HOST = "127.0.0.1"
BIND_PORT = 18090

# 登录会话：内存里保存随机 sid -> 过期时间。面板重启会要求重新登录，
# 这是有意的（不把长期凭据写到磁盘）。Cookie 只是 sid，不是密码。
SESSION_TTL = 7 * 24 * 3600
SESSIONS: dict[str, float] = {}
_SESS_LOCK = threading.Lock()
_LOGIN_FAILS: dict[str, list] = {}
_LOGIN_LOCK = threading.Lock()
LOGIN_MAX_FAILS = 8
LOGIN_LOCK_SECONDS = 60


# --------------------------------------------------------------------- 工具 ----
def sh(args, timeout=60, stdin=None):
    try:
        p = subprocess.run(args, capture_output=True, text=True, timeout=timeout, input=stdin)
        return p.returncode, p.stdout.strip(), p.stderr.strip()
    except (subprocess.TimeoutExpired, FileNotFoundError) as exc:
        return 124, "", str(exc)


def sh_bg(args):
    """后台执行，用于会重启自身所在单元的动作（否则会把自己的响应掐掉）。"""
    try:
        subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                         stdin=subprocess.DEVNULL, start_new_session=True)
        return True
    except OSError:
        return False


def cfg_get(path, key, default=""):
    try:
        for line in open(path):
            line = line.strip()
            if line.startswith(key + "="):
                return line.split("=", 1)[1]
    except OSError:
        pass
    return default


def cfg_set(path, key, value):
    lines, found = [], False
    try:
        lines = open(path).read().splitlines()
    except OSError:
        pass
    out = []
    for line in lines:
        if line.startswith(key + "="):
            out.append(f"{key}={value}")
            found = True
        else:
            out.append(line)
    if not found:
        out.append(f"{key}={value}")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as fh:
        fh.write("\n".join(out) + "\n")


def unit_state(unit):
    rc, out, _ = sh(["systemctl", "is-active", unit], timeout=10)
    rc2, en, _ = sh(["systemctl", "is-enabled", unit], timeout=10)
    return {"state": out or "unknown", "active": out == "active", "enabled": en == "enabled"}


# ---------------------------------------------------------------------- 状态 ----
def build_state():
    rc, out, err = sh(["python3", STATE_PY, "--json"], timeout=60)
    if rc != 0 or not out:
        return {"error": err or "state.py 执行失败", "services": {}, "nodes": []}
    try:
        state = json.loads(out)
    except ValueError:
        return {"error": "状态解析失败", "services": {}, "nodes": []}

    state["services_extra"] = {"panel": unit_state(U_PANEL), "timer": unit_state(U_TIMER)}
    # 面板登录凭据：只发给已登录会话，用于“配置 → 网页面板”里查看/复制。
    # 这是用户明确要求的：忘密码时不用去 panel.env 翻文件。
    state["panel_user"] = cfg_get(os.path.join(CONF, "panel.env"), "PANEL_USER", "admin")
    state["panel_password"] = cfg_get(os.path.join(CONF, "panel.env"), "PANEL_PASSWORD", "")
    state["doh"] = cfg_get(os.path.join(CONF, "chromium.env"), "XBD_DOH", "")
    _dm = cfg_get(os.path.join(CONF, "dns.env"), "DNS_MODE", "off")
    state["dns_mode"] = _dm if _dm in ("off", "standard", "strict") else "off"
    # 多出站状态要一起给出。开关和运行配置可能不一致（改了没 apply），
    # 所以两个都报，面板上才看得出"我开了但没生效"这种状态。
    state["multi_mode"] = multi_mode()
    state["addr_family"] = addr_family()
    # 实际生效的模式由 run-xray.sh 落盘。以它为准，而不是靠开关推断 ——
    # 开关和运行状态不一致是会出现的情况（改了没重启、降级过）。
    try:
        with open(os.path.join(RUNTIME, "multi.actual"), encoding="utf-8") as fh:
            state["multi_active"] = (fh.read().strip() == "multi")
    except OSError:
        # 落盘文件还没有（老版本升级上来的），退回看配置里有没有 balancer
        try:
            with open(os.path.join(RUNTIME, "xray-client.json"), encoding="utf-8") as fh:
                state["multi_active"] = ("\"balancerTag\"" in fh.read())
        except OSError:
            state["multi_active"] = state["multi_mode"] == "on"

    ports = os.path.join(CONF, "ports.env")
    state["ports_cfg"] = {
        "normal": cfg_get(ports, "PORT_NORMAL", "1080"),
        "http": cfg_get(ports, "PORT_HTTP", "10808"),
        "lan_http": cfg_get(ports, "PORT_LAN_HTTP", "10809"),
        "listen": cfg_get(ports, "LISTEN_ADDR", "127.0.0.1"),
        "channel": (cfg_get(ports, "DIALER_ADDR", "127.0.0.1:18081").rpartition(":")[2]),
        "api": cfg_get(os.path.join(CONF, "api.env"), "API_PORT", "18085"),
    }

    # 本机接管：不能只看 proxy.sh —— 接管点可能落在**别人**原有的配置里
    # （xbd proxy on 是"改配置而非新增"）。真相只有一个来源：xbd proxy json。
    rc, out, _ = sh([os.path.join(PREFIX, "bin", "xbd"), "proxy", "json"], timeout=30)
    try:
        local = json.loads((out or "").strip().splitlines()[-1])
    except (ValueError, IndexError):
        local = {}
    state["takeover_local"] = bool(local.get("enabled"))
    state["takeover_local_files"] = [f for f in (local.get("shell"), local.get("docker"),
                                                 local.get("environment")) if f]
    state["takeover_local_owners"] = int(local.get("owners") or 0)
    state["xray_ver"] = ""
    rc, out, _ = sh([os.path.join(PREFIX, "bin", "xray"), "version"], timeout=15)
    if rc == 0 and len(out.split()) > 1:
        state["xray_ver"] = out.split()[1]

    # 分组：订阅注册表 + 名字前缀推断。见 subs.group_nodes 的说明。
    # 节点上顺带带回 group_key / group_name，前端按它做折叠、筛选和高亮。
    try:
        state["groups"] = _subs.group_nodes(PREFIX, state.get("nodes") or [])
    except Exception as e:                      # noqa: BLE001
        # 分组只是展示层的便利。出问题时退回扁平列表，不能因此让面板打不开。
        state["groups"] = []
        state["group_error"] = str(e)

    # 运行时状态：balancer 选了谁 + 每节点流量。API 不可用时置 unavailable，
    # 前端据此隐藏"自动选"和流量列，而不是显示一堆 0。
    api = {"available": False}
    srv = api_server()
    try:
        if xrayapi.available(srv):
            api = {"available": True, "balancer": xrayapi.balancer_info(srv, BALANCER),
                   "traffic": xrayapi.node_stats(srv)}
    except xrayapi.ApiUnavailable as e:
        api = {"available": False, "error": str(e)}
    state["api"] = api
    return state


def node_path(ident):
    """把编号或文件名解析成绝对路径，并确保它落在 nodes/ 内。"""
    ident = str(ident)
    if ident.isdigit():
        import glob
        files = sorted(glob.glob(os.path.join(NODES, "node-*.json")))
        idx = int(ident) - 1
        if 0 <= idx < len(files):
            return files[idx]
        return None
    if "/" in ident or not ident.startswith("node-"):
        return None
    p = os.path.join(NODES, ident)
    return p if os.path.exists(p) else None


def compat_of(path):
    rc, out, _ = sh(["python3", COMPAT_PY, "json", path], timeout=30)
    if rc in (0, 1) and out:
        try:
            return json.loads(out)
        except ValueError:
            pass
    return {}


# ------------------------------------------------------------------- 动作 ----
def _existing_node_names():
    """节点目录里已有的显示名 —— 自动命名时用它避开重名。"""
    names = []
    try:
        for fn in os.listdir(NODES):
            if not (fn.startswith("node-") and fn.endswith(".json")):
                continue
            try:
                with open(os.path.join(NODES, fn), encoding="utf-8") as fh:
                    names.append(json.load(fh).get("name") or "")
            except (OSError, ValueError):
                continue
    except OSError:
        pass
    return names


def act_node_simple(p):
    """面板里添加简易 SOCKS5 / HTTP 出站（把本机或局域网里别的内核当上游）。

    实现复用命令行那一份（`xbd node simple`）—— 面板和命令行各写一套的话，
    "两个入口行为不一致"几乎是必然，而这类节点最容易出的错就是地址/端口填反。
    """
    proto = str(p.get("proto") or "socks").strip().lower()
    host = str(p.get("host") or "").strip()
    port = str(p.get("port") or "").strip()
    user = str(p.get("username") or "").strip()
    password = str(p.get("password") or "").strip()
    name = str(p.get("name") or "").strip()
    if proto not in ("socks", "http"):
        return False, "类型只能是 socks 或 http"
    if not host:
        return False, "请填目标地址（本机就是 127.0.0.1）"
    if not port.isdigit() or not (1 <= int(port) <= 65535):
        return False, "端口必须是 1-65535 的数字"
    if host in ("0.0.0.0", "::"):
        return False, ("%s 是监听地址，不能当连接目标 —— 本机请填 127.0.0.1" % host)
    xbd = os.path.join(PREFIX, "bin", "xbd")
    rc, out, err = sh([xbd, "node", "simple", proto, host, port, user, password, name],
                      timeout=180)
    # 命令行的输出里有能力卡片（多行），把最后几行当提示还回去
    tail = [ln for ln in (out or "").splitlines() if ln.strip()][-3:]
    return rc == 0, ("\n".join(tail) if tail else (err or "添加失败"))


def act_browser_install():
    """安装浏览器（Browser Dialer 的运行依赖）。

    面板上点按钮 = 用户明确同意下载几百 MB。命令行同一实现:
    `xbd browser install --yes`。
    """
    xbd = os.path.join(PREFIX, "bin", "xbd")
    rc, out, err = sh([xbd, "browser", "install", "--yes"], timeout=1800)
    return rc == 0, (out or err or "安装失败").strip()[-400:]


def act_panel_restart():
    """重启网页面板服务。令牌不变，本页刷新即可回来。"""
    rc, out, err = sh(["systemctl", "restart", U_PANEL], timeout=60)
    if rc != 0:
        return False, (err or out or "重启失败").strip()
    return True, "面板已重启（刷新本页即可，令牌不变）"


def act_apply_config():
    """重新生成运行配置并重启（= xbd apply）。改完端口/节点之后手动应用的入口。"""
    xbd = os.path.join(PREFIX, "bin", "xbd")
    rc, out, err = sh([xbd, "apply"], timeout=300)
    tail = [ln for ln in (out or err or "").splitlines() if ln.strip()][-3:]
    return rc == 0, ("\n".join(tail) or "完成")


def act_cert_fix():
    """批量补齐节点证书指纹（= xbd cert --missing）。

    自签证书节点在 Xray 26.x 上必须固定指纹，否则连不上；导入时被中断过的
    节点就会缺这一项，面板上"看着有节点、就是连不上"。
    """
    xbd = os.path.join(PREFIX, "bin", "xbd")
    rc, out, err = sh([xbd, "cert", "--missing"], timeout=1200)
    tail = [ln for ln in (out or err or "").splitlines() if ln.strip()][-4:]
    return rc == 0, ("\n".join(tail) or "完成")


def act_export_all():
    """导出连接配置到 generated/（= xbd export）。"""
    xbd = os.path.join(PREFIX, "bin", "xbd")
    rc, out, err = sh([xbd, "export"], timeout=180)
    gen = os.path.join(PREFIX, "generated")
    files = sorted(os.listdir(gen))[:6] if os.path.isdir(gen) else []
    msg = "已导出到 generated/：" + ("、".join(files) if files else "（目录为空）")
    return rc == 0, msg


def act_selftest():
    """内置自检（= xbd selftest）: 解析器 / 能力判定 / 配置生成。"""
    xbd = os.path.join(PREFIX, "bin", "xbd")
    rc, out, err = sh([xbd, "selftest"], timeout=300)
    txt = (out or "") + (("\n" + err) if err else "")
    return rc == 0, txt.strip()[-2000:]


def act_build_link(p):
    """手动添加表单 → 分享链接。

    只做拼装，不落盘：拼出来的链接立刻交给既有的 import 路径，走同一套解析与
    能力检查。这里一旦自己写节点，等于多出一条导入通道，两边字段行为不一致时
    排查成本极高。

    返回 (True, 链接)。走 DISPATCH 的两元组约定 —— 那套约定没法带第三个字段，
    硬塞 dict 会让调用处解包失败。链接当"消息"返回，前端从 message 取。
    """
    payload = {k: v for k, v in (p or {}).items() if k != "action"}
    missing = {"protocol", "address"} - {
        k for k, v in payload.items() if str(v or "").strip()}
    if missing:
        return False, "缺少字段: " + ", ".join(sorted(missing))
    try:
        payload["port"] = int(payload.get("port") or 443)
    except (TypeError, ValueError):
        return False, "端口不是数字"
    # 名字留空 = 自动生成一个（表单上就是这么写的）。
    # 以前真的留空，fragment 为空 → 客户端用域名当名字，同域名的节点
    # 在列表里全叫一个名。命名规则与服务端 conf/lib/naming.sh 对齐。
    if not str(payload.get("name") or "").strip():
        try:
            sys.path.insert(0, os.path.join(DIST, "lib"))
            import node as _node_mod
            payload["name"] = _node_mod.auto_name(
                payload.get("protocol", ""), payload.get("security", ""),
                _existing_node_names())
        except Exception:                                        # noqa: BLE001
            payload["name"] = payload.get("protocol") or "node"
    rc, out, err = sh([sys.executable, NODE_PY, "build", "-"], timeout=20,
                      stdin=json.dumps(payload))
    if rc != 0:
        return False, (err or out or "生成分享链接失败").strip()
    return True, out.strip()


def act_group_create(name):
    """新建一个自定义分组。

    用途是把手动加的节点归到一起，而不是每个手动节点自己一组 —— 后者会把
    组列表淹成几十行单节点条目（metacubexd 和 zashboard 都为此改过版式）。
    """
    if not name:
        return False, "分组名不能为空"
    if len(name) > 40:
        return False, "分组名太长（最多 40 字）"
    sys.path.insert(0, os.path.join(DIST, "lib"))
    import subs as _subs
    try:
        rec = _subs.add_sub(PREFIX, "local:" + str(time.time()), name, kind="local")
    except Exception as e:                       # noqa: BLE001
        return False, f"创建分组失败: {e}"
    return True, rec["id"]


def _subs_mod():
    """拿 subs 模块。每次重新 sys.path 一下，避免 import 顺序依赖。"""
    sys.path.insert(0, os.path.join(DIST, "lib"))
    import subs as _subs
    return _subs


def act_group_rename(key, name):
    """分组改名。

    补这个是因为原来**只能建和删**：名字打错唯一的办法是删掉重建，而删除会
    连带删掉组内节点（不可撤销）。为一个错字付几十个节点的代价，没人会做。
    """
    if not key or key == "__all__":
        return False, "「全部」不是分组，不能改名"
    name = (name or "").strip()
    if not name:
        return False, "分组名不能为空"
    if len(name) > 40:
        return False, "分组名太长（最多 40 字）"
    try:
        if _subs_mod().rename_group(PREFIX, key, name):
            return True, f"已改名为「{name}」"
        # 「其它」这类不是注册表记录的组，没有可改的地方 —— 说清楚而不是假装成功
        return False, "这个分组不是自定义/订阅分组，不能改名"
    except Exception as e:                       # noqa: BLE001
        return False, f"改名失败: {e}"


def act_group_reorder(key, delta):
    """分组上移/下移。顺序按注册表下标来。"""
    try:
        d = int(delta)
    except (TypeError, ValueError):
        return False, "方向不对"
    if d not in (-1, 1):
        return False, "方向只能是 -1 或 1"
    try:
        if _subs_mod().reorder_group(PREFIX, key, d):
            return True, "已调整顺序"
        return False, "已经到头了"
    except Exception as e:                       # noqa: BLE001
        return False, f"调整顺序失败: {e}"


def act_node_group_set(idents, key):
    """把一批节点挪到指定分组。

    前端负责收集 idents（勾选的，或没勾选时把当前可见的都给过来），这里只做
    落盘。返回搬了几个 —— 前端据此提示，比"操作成功"有用得多。
    """
    if not key:
        return False, "缺少目标分组"
    if isinstance(idents, str):
        idents = [idents]
    files = []
    for it in (idents or []):
        p = node_path(it)
        if p:
            files.append(os.path.basename(p))
    if not files:
        return False, "没有可移动的节点"
    try:
        n = _subs_mod().move_nodes_to_group(PREFIX, key, files)
    except Exception as e:                       # noqa: BLE001
        return False, f"移动失败: {e}"
    if not n:
        return False, "移动失败（节点文件可能已损坏）"
    return True, f"已移动 {n} 个节点"


def act_group_delete(key):
    """删除一个分组。

    不可撤销，所以前端已经把"连带删掉 N 个节点"写进确认框了。这里不再问一遍。
    删的是节点文件本体，不是只删分组记录 —— 只删记录的话，那些节点会变成
    无归属状态，下次分组靠名字猜到「其它」里去，用户以为删掉了其实还在。
    """
    if not key or key == "__all__":
        return False, "「全部」不是分组，不能删除"
    nodes_dir = os.path.join(PREFIX, "nodes")
    cur = os.path.realpath(os.path.join(nodes_dir, "current"))
    doomed, keep = [], []
    for f in sorted(os.listdir(nodes_dir)):
        if not f.endswith(".json"):
            continue
        p = os.path.join(nodes_dir, f)
        if os.path.islink(p):
            continue
        try:
            with open(p, encoding="utf-8") as fh:
                nd = json.load(fh)
        except (OSError, ValueError):
            keep.append(f)
            continue
        (doomed if nd.get("group") == key else keep).append(f)

    # 当前节点正要被删掉：先把 current 挪走，免得留下一个指向不存在文件的
    # 符号链接 —— 那样 xbd 之后的每一次读取都会失败，且报的是"找不到节点"。
    cur_link = os.path.join(nodes_dir, "current")
    if any(os.path.realpath(os.path.join(nodes_dir, f)) == cur for f in doomed) and keep:
        tmp = cur_link + ".new"
        os.symlink(keep[0], tmp)
        os.replace(tmp, cur_link)      # 换符号链接必须走 replace, unlink+symlink
                                          # 中间有个"链接不存在"的瞬间

    for f in doomed:
        try:
            os.remove(os.path.join(nodes_dir, f))
        except OSError:
            pass
    sys.path.insert(0, os.path.join(DIST, "lib"))
    import subs as _subs
    _subs.drop_sub(PREFIX, key, keep_nodes=False)
    return True, f"已删除分组及其 {len(doomed)} 个节点"


DNS_LABELS = {"off": "不接管（使用系统 DNS）",
              "standard": "标准（境外加密 DNS + 国内加密 DNS）",
              "strict": "严格防泄漏（全部加密 DNS 且强制经代理）"}


def act_dns_set(mode):
    """切换 DNS 模式。

    切换会改运行配置，所以要重启 Xray 才生效 —— 这一点必须说清楚。
    面板上改完看着像生效了、实际没生效，是这类开关最容易出的问题。
    """
    if mode not in DNS_LABELS:
        return False, f"未知 DNS 模式: {mode}"
    os.makedirs(CONF, exist_ok=True)
    cfg_set(os.path.join(CONF, "dns.env"), "DNS_MODE", mode)
    xbd = os.path.join(PREFIX, "bin", "xbd")
    rc, out, err = sh([xbd, "restart"], timeout=120)
    if rc != 0:
        # 配置已经写下去了，重启失败时要说清楚，否则用户改了却看不到变化，
        # 会以为按钮坏了。
        return False, (err or out or "重启失败").strip() + "（设置已保存，下次重启生效）"
    return True, f"DNS 已切换为「{DNS_LABELS[mode]}」并重启"


def addr_family():
    """读出站地址族。缺文件 / 认不出 = auto（与 core.sh 的 _xbd_family 同一套判据）。

    两边各判各的就会出现"面板显示 v6、实际是 auto"这种最难查的状态 ——
    所以白名单必须与 core.sh 保持一致，多一个值都要两边一起改。
    """
    v = cfg_get(os.path.join(CONF, "network.env"), "ADDR_FAMILY", "auto")
    return v if str(v).strip() in ("v4", "v6") else "auto"


FAMILY_LABELS = {"auto": "auto（直连走 IPv4，DNS 按连通性选）",
                 "v4": "强制 IPv4", "v6": "强制 IPv6"}


def act_family_set(family):
    """切换出站地址族。

    与 DNS / 多出站同一套：改完必须重启才生效，这里直接重启，不让用户自己记。
    双栈机器上某一边不通时才有人动它，属于低频开关。
    """
    if family not in FAMILY_LABELS:
        return False, f"未知取值: {family}（可用 auto / v4 / v6）"
    os.makedirs(CONF, exist_ok=True)
    cfg_set(os.path.join(CONF, "network.env"), "ADDR_FAMILY", family)
    xbd = os.path.join(PREFIX, "bin", "xbd")
    rc, out, err = sh([xbd, "restart"], timeout=180)
    label = FAMILY_LABELS[family]
    if rc != 0:
        return False, (err or out or "重启失败").strip() + f"（设置已保存为「{label}」，下次重启生效）"
    return True, f"出站地址族已切换为「{label}」并重启"


def multi_mode():
    """读多出站开关。缺文件 = 关（与 run-xray.sh 的默认一致）。"""
    f = os.path.join(CONF, "multi.env")
    v = cfg_get(f, "MULTI_OUTBOUND", "off")
    return "on" if str(v).strip().lower() in ("on", "1", "true") else "off"


def act_multi_set(mode):
    """切换多出站。

    和 DNS 开关一样：改完必须重启才生效，所以这里直接重启而不是让用户自己记。
    多出站开启后重启更久（要校验所有节点），超时给足。
    """
    if mode not in ("on", "off"):
        return False, f"未知取值: {mode}"
    os.makedirs(CONF, exist_ok=True)
    cfg_set(os.path.join(CONF, "multi.env"), "MULTI_OUTBOUND", mode)
    xbd = os.path.join(PREFIX, "bin", "xbd")
    rc, out, err = sh([xbd, "restart"], timeout=180)
    if rc != 0:
        return False, (err or out or "重启失败").strip() + f"（设置已保存，{'已开启' if mode=='on' else '已关闭'}）"
    if mode == "on":
        return True, "多出站已开启 · 切换节点不再需要重启"
    return True, "已回到单节点 · 切换节点会重启（连接断 1-2 秒）"


def act_import(uri, sub_name=""):
    # 超时给 300 秒：导入自签证书节点时会顺手编译证书探针（go build quic-go），
    # 冷构建实测 114 秒 —— 原来卡在 120 秒，首次导入经常被杀在半路。
    args = [os.path.join(PREFIX, "bin", "xbd"), "node", "add"]
    # 只在确实是订阅地址时才传组名。分享链接也传的话会被当成一条名为空的
    # 订阅登记，生成一个永远只有一个节点的组。
    if sub_name and uri.startswith(("http://", "https://")):
        args += [uri, sub_name]
    else:
        args += [uri]
    rc, out, err = sh(args, timeout=300)
    return rc == 0, (out or err)


def api_server():
    """Xray API 地址。端口以 config/api.env 为准 —— 面板上能改端口，改完必须
    真的生效，所以这里每次现读，不能用启动时的默认值。"""
    return "127.0.0.1:" + cfg_get(os.path.join(CONF, "api.env"), "API_PORT", "18085")


def multi_node_outbound(tag):
    """把节点文件名换算成多出站配置里的出站 tag。

    规则必须和 genconfig.py 里完全一致（剥掉文件名自带的 node- 前缀再补一个）。
    两边一旦不一致，切换就会报"balancer 里没有这个 tag"，而症状是"点了没反应"。
    """
    import re as _re
    base = os.path.basename(tag)
    if base.endswith(".json"):
        base = base[:-5]
    if base.startswith("node-"):
        base = base[len("node-"):]
    return "node-" + _re.sub(r"[^A-Za-z0-9._-]", "_", base)


def act_node_use(ident):
    path = node_path(ident)
    if not path:
        return False, "找不到该节点"
    # 先看能不能用普通模式；不能用就没必要切
    caps = compat_of(path)
    if not caps.get("can_use_xray"):
        return False, "该节点连普通 Xray 模式都不支持，拒绝切换"
    rc, out, err = sh([os.path.join(PREFIX, "bin", "xbd"), "node", "use", os.path.basename(path)], timeout=60)
    if rc != 0:
        return False, out or err

    # 快路径：常驻实例已经是多出站配置时，换节点就是改 balancer 的选择，
    # 不必重启 —— 重启会断掉所有正在跑的连接。
    # 浏览器拨号的节点不能走这条路：那个 env 是进程级的，要换进程才行。
    node = {}
    try:
        with open(path) as fh:
            node = json.load(fh)
    except (OSError, ValueError):
        pass
    if not node.get("use_browser"):
        srv = api_server()
        try:
            if xrayapi.available(srv):
                tag = multi_node_outbound(path)
                live = set(xrayapi.outbounds(srv))
                if tag in live:
                    xrayapi.switch_node(srv, BALANCER, tag)
                    return True, f"已切换到 {node.get('name') or tag}（未重启，连接不断）"
        except xrayapi.ApiUnavailable as e:
            # 走不通不是致命错误，退回重启那条路，但要让用户知道为什么慢了
            return _restart_to_node(path, caps, f"API 切换未生效（{e}），已改为重启")

    return _restart_to_node(path, caps)


def _restart_to_node(path, caps, prefix_note=""):
    sh_bg(["bash", "-c", "sleep 1; systemctl restart " + U_XRAY])
    time.sleep(4)
    msg = "已切换节点，Xray 正在重启"
    if prefix_note:
        msg = prefix_note + "。" + msg
    if caps.get("can_use_dialer") and not unit_state(U_CHROMIUM)["active"]:
        started, note = ensure_chromium()
        msg += f"；{note}" if started else f"；⚠ {note}（该节点需要浏览器拨号，请手动执行 xbd dialer on）"
    return True, msg


def act_node_browser(ident, value):
    """单个节点的"是否用浏览器完成 TLS"开关。

    协议不支持时后端会拒绝打开；**支持的节点后端会拒绝关闭** ——
    因为 xhttp/websocket 出站只要浏览器在线就被无条件接管（见 Xray 源码
    splithttp/dialer.go:50、websocket/dialer.go:114），关掉只会让该节点不可用。
    """
    path = node_path(ident)
    if not path:
        return False, "找不到该节点"
    rc, out, err = sh([os.path.join(PREFIX, "bin", "xbd"), "node", "browser",
                       os.path.basename(path), str(value)], timeout=300)
    return rc == 0, ((out or err or "").strip() or "已保存")


def act_node_use_as(ident, mode):
    """切到某个节点，并明确指定用普通连接还是 BD 连接。

    这是把"用哪个节点"和"用哪种 TLS"合成一个动作 —— 用户点「BD 连接」时，
    期望的是"切过去并且用浏览器"，而不是切过去之后还得再找开关。
    """
    path = node_path(ident)
    if not path:
        return False, "找不到该节点"
    caps = compat_of(path) or {}
    if mode == "bd" and not caps.get("protocol_may_dialer"):
        return False, "该节点不走浏览器转发（只对 vless 的 ws/xhttp 生效）"
    rc, out, err = sh([os.path.join(PREFIX, "bin", "xbd"), "node", "use-as",
                       os.path.basename(path), mode], timeout=300)
    if rc != 0:
        return False, (out or err or "切换失败")
    # 节点切换与 TLS 方式变化都会让旧进程的环境变量失效，统一重启一次
    sh(["systemctl", "restart", U_XRAY], timeout=90)
    time.sleep(5)
    if not unit_state(U_XRAY)["active"]:
        return False, "Xray 重启失败，请查看 xbd status"
    # 用浏览器时确保 Chromium 在线；不用时确保停掉（省内存）
    if mode == "bd":
        okc, notec = ensure_chromium()
        if not okc:
            return True, "已切到 %s，但 %s" % (os.path.basename(path), notec)
        return True, "已切到 BD 连接（浏览器 TLS），%s" % notec
    if unit_state(U_CHROMIUM)["active"]:
        sh([os.path.join(PREFIX, "bin", "xbd"), "dialer", "off"], timeout=180)
    return True, "已切到普通连接（Xray 自带 TLS），Chromium 已关闭以释放内存"


def act_node_probe(ident):
    """真实探测一个节点的浏览器路径（临时起 Xray + Chromium，不动生产服务）。"""
    path = node_path(ident)
    if not path:
        return False, "找不到该节点"
    rc, out, err = sh(["python3", os.path.join(PREFIX, "tools", "browserprobe.py"),
                       path, "--save", "--json"], timeout=180)
    try:
        d = json.loads(out or "{}")
    except ValueError:
        d = {}
    if d.get("not_applicable"):
        return True, "该节点不走浏览器转发：" + str(d.get("reason", ""))
    if d.get("ok"):
        return True, "实测可用（出口 %s）" % (d.get("exit_ip") or "已通")
    return True, "实测不可用：" + str(d.get("reason") or err or "未知原因")


def ensure_chromium():
    """确保 Browser Dialer 的运行时在线。节点依赖它却没跑时，代理会静默失败。"""
    if unit_state(U_CHROMIUM)["active"]:
        return True, "Chromium 已在线"
    rc, out, err = sh([os.path.join(PREFIX, "bin", "xbd"), "dialer", "on"], timeout=300)
    return rc == 0, ("已自动启动 Chromium" if rc == 0 else (out or err or "Chromium 启动失败"))


def act_node_remove(ident):
    path = node_path(ident)
    if not path:
        return False, "找不到该节点"
    rc, out, err = sh([os.path.join(PREFIX, "bin", "xbd"), "node", "remove", os.path.basename(path)], timeout=60)
    return rc == 0, (out or err)


def act_node_latency(ident, fast=False):
    """真实请求测延时。走临时 Xray 实例，不占用常驻服务。

    fast=True 用于“一键测速全部”：每个节点少一次重试、不查出口 IP，
    再由前端并发跑多个节点；单测仍保留完整口径。
    """
    path = node_path(ident)
    if not path:
        return False, "找不到该节点"
    args = ["python3", os.path.join(DIST, "lib", "latency.py"),
            path, "--json", "--timeout", "8" if fast else "12"]
    if fast:
        args.append("--fast")
    rc, out, err = sh(args, timeout=120 if fast else 120)
    if rc != 0 and not out:
        return False, f"测速失败: {err or '未知错误'}"
    try:
        data = json.loads(out)
    except ValueError:
        return False, "测速结果解析失败"
    res = next(iter(data.values()), {})
    if res.get("ok"):
        return True, f"延时 {res['latency_ms']} ms（出口 {res.get('exit_ip') or '未知'}）"
    labels = {"timeout": "超时", "tls": "TLS 握手失败", "dns": "域名解析失败",
              "refused": "连接被拒绝", "unreachable": "无法连接", "no_response": "服务端无响应",
              "proxy_error": "代理错误", "config_failed": "配置生成失败",
              "xray_not_up": "临时实例未启动",
              "need_browser": "需浏览器完成 TLS（请直接切换验证）"}
    return False, f"测速失败：{labels.get(res.get('error'), res.get('error') or '未知')}"


def act_xray_version():
    rc, out, err = sh(["python3", os.path.join(DIST, "lib", "xrayup.py"), "check", "--json"], timeout=60)
    try:
        d = json.loads(out)
    except ValueError:
        return False, f"版本检查失败: {err or out}"
    if d.get("error"):
        return False, f'{d["error"]}（已安装 {d.get("installed") or "无"}）'
    cur, latest = d.get("installed") or "无", (d.get("latest") or "").lstrip("v")
    if d.get("updatable"):
        return True, f"已安装 {cur}，可更新到 {latest}。点「更新内核」开始。"
    return True, f"已是最新版本 {cur}"


def act_xray_upgrade():
    rc, out, err = sh(["python3", os.path.join(DIST, "lib", "xrayup.py"), "update", "--json"], timeout=600)
    try:
        d = json.loads(out)
    except ValueError:
        return False, f"更新失败: {err or out}"
    if not d.get("ok"):
        return False, f'更新失败: {d.get("error", "未知错误")}'
    if not d.get("updated"):
        return True, f'已是最新版本 {d.get("version")}'
    note = "（SHA256 已校验）" if d.get("sha256_verified") else "（未取得官方 .dgst）"
    # 换二进制后必须重启，否则还在跑旧内核
    sh(["systemctl", "restart", U_XRAY], timeout=60)
    if unit_state(U_CHROMIUM)["active"]:
        sh(["systemctl", "restart", U_CHROMIUM], timeout=60)
    return True, f'内核已更新 {d.get("from") or "无"} → {d.get("to")} {note}，服务已重启'


def _px_note(out):
    """把 xbd proxy on 的关键决策行带回界面：改了谁家的配置，或新建了什么。"""
    keep = [l.strip() for l in (out or "").splitlines()
            if ("接管" in l or "已写" in l or "已移除" in l or l.lstrip().startswith("["))
            and "本机没有别的" not in l]
    return ("\n" + "\n".join(keep)) if keep else ""


def act_takeover(mode):
    """接管已下线，这里只保留"清理旧配置"这一个动作。

    原来有「不接管 / 接管本机」两种模式，另有已移除的「接管局域网」。
    接管会往 /etc/profile.d、docker.service.d 写系统级代理配置，理由有两个：

    一是风险：改一次影响全机，出问题极难定位。
    二是耦合：为了写 docker 的代理，systemd 单元的 ReadWritePaths 里就得开
    /etc/systemd/system/docker.service.d —— 而没装 Docker 的机器上该目录不存在，
    systemd 会放弃整个单元，面板根本起不来（226/NAMESPACE）。为了一个可选
    功能把主功能绑架了。

    端口本身不动（PORT_HTTP / PORT_LAN_HTTP 仍是正常入口），只是不再自动往
    系统里写。需要的人自己指定，或在客户端里填。
    """
    xbd = os.path.join(PREFIX, "bin", "xbd")
    if mode == "none":
        return (True, "本客户端不再修改系统代理配置。代理入口照常提供："
                "SOCKS5 / HTTP 按需在客户端或 shell 里指定即可。")
    if mode == "clean":
        rc, out, err = sh([xbd, "proxy", "clean"], timeout=180)
        return rc == 0, (out or err or "").strip() or "已清理"
    return False, "未知模式"


def act_node_check(ident):
    path = node_path(ident)
    if not path:
        return False, "找不到该节点"
    rc, out, _ = sh(["python3", COMPAT_PY, "json", path], timeout=30)
    try:
        caps = json.loads(out)
    except ValueError:
        return False, "能力检查失败"
    lines = []
    x = caps.get("xray", {}).get("overall", "?")
    # ECH 节点协议层面支持浏览器 TLS，但实际必须走 Xray。
    b = "SUPPORTED" if caps.get("can_use_dialer") else "NOT_SUPPORTED"
    labels = {"SUPPORTED": "✓ 支持", "SUPPORTED_WITH_WARNING": "⚠ 支持（有注意项）",
              "NOT_SUPPORTED": "✗ 不支持", "UNKNOWN": "? 未知"}
    lines.append(f"Xray：{labels.get(x, x)}")
    lines.append(f"Browser Dialer：{labels.get(b, b)}")
    if caps.get("tags"):
        lines.append("能力标签：" + "  ".join(f"[{t}]" for t in caps["tags"]))
    for note in (caps.get("dialer", {}).get("notes") or [])[:4]:
        lines.append(f"  · {note}")
    return True, "\n".join(lines)


def act_mode(mode):
    """Browser Dialer 运行时的开关。

    注意：这里**没有**"切换到普通模式"这回事 —— 唯一 Xray 实例始终同时服务
    SOCKS 与 HTTP，并始终带 XRAY_BROWSER_DIALER。停掉 Chromium 不会中断任何
    不需要浏览器拨号的节点，只是让依赖它的那些节点暂时不可用。
    """
    xbd = os.path.join(PREFIX, "bin", "xbd")
    if mode in ("browser_dialer", "on"):
        rc, out, err = sh([xbd, "dialer", "on"], timeout=300)
        if rc != 0:
            return False, (out or err or "启动失败")
        # 只回报结果，不回放整段脚本输出（页面上那样很难读）
        ws = (build_state() or {}).get("ws_connections", 0)
        return True, (f"Chromium 已启动，浏览器已接上（{ws} 条 WS）" if ws
                      else "Chromium 已启动，浏览器还在连接（health timer 会在 30 秒内自愈）")
    if mode in ("normal", "off"):
        rc, out, err = sh([xbd, "dialer", "off"], timeout=180)
        if rc != 0:
            return False, (out or err or "关闭失败")
        needs = False
        try:
            rc2, o2, _ = sh(["python3", COMPAT_PY, "json",
                             os.path.realpath(os.path.join(NODES, "current"))], timeout=30)
            needs = rc2 == 0 and json.loads(o2 or "{}").get("can_use_dialer") is True
        except (OSError, ValueError, subprocess.SubprocessError):
            pass
        warn = "⚠ 当前节点依赖浏览器拨号，它现在会拨号失败" if needs else "当前节点不需要浏览器拨号，不受影响"
        return True, f"Chromium 已停止，Xray 继续运行；{warn}"
    return False, "未知操作"


def act_service(op):
    xbd = os.path.join(PREFIX, "bin", "xbd")
    if op == "start":
        # 面板会重启到自己所在的单元，放到后台执行，避免响应被掐断
        sh_bg([xbd, "start"])
        return True, "正在启动常驻 Xray…"
    if op in ("stop", "restart", "stop-all"):
        if op == "stop-all":
            sh_bg([xbd, "stop", "--all"])
            return True, "正在全部停止…"
        sh_bg([xbd, op])
        return True, f"正在{ {'stop': '停止', 'restart': '重启'}[op] }常驻 Xray…"
    return False, "未知操作"


def _validate_port(v):
    v = str(v).strip()
    if not re.fullmatch(r"\d{1,5}", v) or not (1 <= int(v) <= 65535):
        return None
    return v


def act_port_set(kind, value):
    """统一端口修改。kind: normal/dialer/http/lan-http/channel/panel/api"""
    value = _validate_port(value)
    if value is None:
        return False, "端口必须是 1-65535 的数字"
    xbd = os.path.join(PREFIX, "bin", "xbd")
    rc, out, err = sh([xbd, "port", kind, value], timeout=120)
    if rc != 0:
        return False, out or err or "修改失败"
    # 面板端口改的是自己，响应可能被掐断，所以后台重启
    if kind in ("panel",):
        return True, out or f"面板端口已改为 {value}，请用新地址访问"
    # 其余端口需要重新生成配置并重启对应服务
    rc2, o2, e2 = sh([xbd, "apply"], timeout=120)
    if rc2 != 0:
        return False, f"端口已改，但配置生成失败: {o2 or e2}"
    if kind == "channel":
        # 内部通道两端都要重启，否则 Chromium 还在连旧端口
        sh(["systemctl", "restart", U_XRAY, U_CHROMIUM], timeout=120)
        if unit_state(U_CHROMIUM)["active"]:
            return True, f"内部通道已改为 {value}，Xray 与 Chromium 已重启"
        return True, f"内部通道已改为 {value}（Chromium 未运行，下次启动时生效）"
    sh_bg(["bash", "-c", "sleep 1; systemctl restart " + U_XRAY])
    time.sleep(3)
    return True, f"{kind} 端口已改为 {value}"


def act_conninfo():
    """生成可直接复制的连接配置。

    为什么要后端生成：端口随时会改，前端拼字符串一定会和真实配置脱节。
    """
    ports = os.path.join(CONF, "ports.env")
    listen = cfg_get(ports, "LISTEN_ADDR", "127.0.0.1")
    p_socks = cfg_get(ports, "PORT_NORMAL", "1080")
    p_lan_http = cfg_get(ports, "PORT_LAN_HTTP", "10809")
    p_http = cfg_get(ports, "PORT_HTTP", "10808")

    node_name = "LAN"
    node_path = os.path.join(NODES, "current")
    try:
        node_name = json.load(open(os.path.realpath(node_path))).get("name") or "LAN"
    except (OSError, ValueError):
        pass

    safe = "".join(ch for ch in node_name if ch.isalnum() or ch in "-_") or "LAN"

    yaml_text = f"""# 由 Xray Client Manager 生成 —— 复制到需要代理的机器上使用
# 本机地址: {listen}
# 两个入口都由同一个 Xray 实例服务，所有节点通用；节点是否需要浏览器拨号由服务器决定。
proxies:
  - name: "{safe}-SOCKS5"
    type: socks5
    server: {listen}
    port: {p_socks}
    udp: true
  - name: "{safe}-HTTP"
    type: http
    server: {listen}
    port: {p_lan_http}
"""

    links = [
        {"label": "SOCKS5（推荐，支持 UDP）", "env": "socks5", "url": f"socks5://{listen}:{p_socks}"},
        {"label": "HTTP 代理", "env": "http", "url": f"http://{listen}:{p_lan_http}"},
    ]

    return True, json.dumps({
        "listen": listen,
        "yaml": yaml_text,
        "links": links,
        "env_example": (f'export http_proxy="http://{listen}:{p_lan_http}"\n'
                        f'export https_proxy="http://{listen}:{p_lan_http}"\n'
                        f'export all_proxy="socks5://{listen}:{p_socks}"'),
        "local_note": (f'本机进程（docker/apt/curl）请用 127.0.0.1:{p_http}，'
                       f'它只监听回环，不对外暴露。'),
    }, ensure_ascii=False)


def act_ports_check():
    rc, out, err = sh(["python3", os.path.join(DIST, "lib", "ports.py"), "check"], timeout=120)
    return rc == 0, (out or err)


def act_ports_fix():
    xbd = os.path.join(PREFIX, "bin", "xbd")
    rc, out, err = sh([xbd, "ports", "fix"], timeout=300)
    return rc == 0, (out or err)


def act_port(kind, value):
    value = _validate_port(value)
    if value is None:
        return False, "端口必须是 1-65535 的数字"
    xbd = os.path.join(PREFIX, "bin", "xbd")
    rc, out, err = sh([xbd, "port", kind, value], timeout=60)
    if rc != 0:
        return False, out or err
    rc2, out2, err2 = sh([xbd, "apply"], timeout=120)
    if rc2 != 0:
        return False, f"端口已改但配置生成失败: {out2 or err2}"
    if kind == "channel":
        sh(["systemctl", "restart", U_XRAY, U_CHROMIUM], timeout=120)
        return True, f"内部通道已改为 {value}，两端已重启"
    sh_bg(["bash", "-c", "sleep 1; systemctl restart " + U_XRAY])
    time.sleep(4)
    return True, f"端口已改为 {value}，Xray 已重启"


def act_config_update():
    xbd = os.path.join(PREFIX, "bin", "xbd")
    rc, out, err = sh([xbd, "apply"], timeout=120)
    return rc == 0, (out or err)


def act_diagnose():
    rc, out, err = sh([os.path.join(PREFIX, "bin", "xbd"), "diagnose"], timeout=240)
    return rc == 0, (out or err)


def act_ech():
    # --quick 只查 DNS 就返回，永远到不了 netlog 的 ECH 判据；面板既然提供
    # 「验证 ECH」按钮，就必须跑完整诊断（会临时起 Chromium，耗时约 20-40s）。
    rc, out, err = sh(["python3", os.path.join(PREFIX, "lib", "echcli.py")], timeout=180)
    return rc == 0, (out or err)


# ------------------------------------------------------------------ 添加节点 ----
# 「按预设添加」——对齐服务端面板 conf/*.sh 的建节点菜单（Reality / xHTTP-TLS /
# Trojan-REALITY / Shadowsocks-2022 / Hysteria2 / VLESS-ECN）。
#
# 为什么要预设：手动表单有 5 个协议 × 若干传输 × 三种安全层，组合里有一部分是
# **必然起不来**的（比如 ws + reality —— 内核实测报 "REALITY only supports RAW,
# XHTTP and gRPC"）。让人从空白表单里自己拼，等于让他去踩这些坑；
# 预设把"服务端实际会生成的那几种形状"直接摆出来，只需要填凭据。
#
# ★ 预设不是随便写的常量：selftest 里会用 compat.check_xray() 逐个验，
#   和导入一条真实节点走的是**同一套判定**。写错一个组合，门禁会红。
ADD_PRESETS = [
    {"id": "reality", "label": "Reality", "sub": "vision + ML-KEM-768",
     "proto": "vless", "transport": "tcp", "security": "reality",
     "flow": "xtls-rprx-vision", "fingerprint": "chrome", "sni": "@addr",
     "need": "地址、端口、UUID、公钥(pbk)；开了后量子的再填 encryption"},
    {"id": "xhttp", "label": "VLESS-xHTTP", "sub": "TLS / 可走 CDN",
     "proto": "vless", "transport": "xhttp", "security": "tls",
     "path": "/", "mode": "auto", "fingerprint": "chrome", "sni": "@addr",
     "need": "地址、端口、UUID、路径；CDN 场景把 Host/SNI 填成证书域名"},
    {"id": "trojan-reality", "label": "Trojan", "sub": "REALITY 安全层",
     "proto": "trojan", "transport": "tcp", "security": "reality",
     "fingerprint": "chrome", "sni": "@addr",
     "need": "地址、端口、密码、公钥(pbk)"},
    {"id": "ss2022", "label": "Shadowsocks-2022", "sub": "aes-256-gcm",
     "proto": "shadowsocks", "method": "2022-blake3-aes-256-gcm",
     "transport": "tcp", "security": "none",
     "need": "地址、端口、密码（服务端 conf/Shadowsocks.sh 生成的最高配置）"},
    {"id": "hysteria2", "label": "Hysteria2", "sub": "QUIC / 抗丢包",
     "proto": "hysteria2", "transport": "quic", "security": "tls", "sni": "@addr",
     "need": "地址、端口、密码；自签证书要固定服务端证书指纹"},
    {"id": "vless-ecn", "label": "VLESS-ECN", "sub": "tcp + ML-KEM-768",
     "proto": "vless", "transport": "tcp", "security": "none",
     "fingerprint": "chrome",
     "need": "地址、端口、UUID，以及服务端给的 encryption（后量子加密串）"},
]


def act_add_meta():
    """预设列表 + uTLS 指纹白名单，给「添加节点」的三个下拉用。

    指纹白名单必须由后端给：内核遇到不认识的 fingerprint 会**整份配置构建失败**，
    前端自己写一份"常见值"迟早和服务端的表漂移 —— 那就等于把必然起不来的
    节点当合法值发给用户。
    """
    try:
        sys.path.insert(0, os.path.join(DIST, "lib"))
        import compat as _compat
        fps = sorted(_compat.FP_VALUES)
        hint = _compat.FP_HINT
    except Exception:                                            # noqa: BLE001
        fps, hint = ["chrome", "firefox", "safari", "ios", "android", "edge",
                     "random", "randomized"], ""
    return True, json.dumps({"presets": ADD_PRESETS, "fingerprints": fps,
                             "fingerprint_hint": hint}, ensure_ascii=False)


# ------------------------------------------------------------------ 局域网分享 ----
# 「配置分发」：局域网里的手机/笔记本用一个 URL 就能拉走本客户端的全部节点。
# 这件事本来只有命令行（`xbd share ...`）能做，面板里看不见 —— 于是"有这个功能"
# 和"用户知道有这个功能"是两回事。这里把它接到界面上。
#
# 复用 share_server 的 Store（token 的生成/落盘/计数规则只有一份），
# 端口与监听地址沿用 share.env，服务生命周期交给 systemd 单元。
SHARE_ENV = os.path.join(CONF, "share.env")


def _share_store():
    import share_server as S          # DIST/lib 已在 sys.path 上
    return S


def _share_cfg():
    return (cfg_get(SHARE_ENV, "SHARE_HOST", ""), cfg_get(SHARE_ENV, "SHARE_PORT", ""))


def _unit_active(unit):
    rc, out, _err = sh(["systemctl", "is-active", unit])
    return out.strip() == "active"


def _tcp_listening(host, port):
    try:
        with socket.create_connection((host or "127.0.0.1", int(port)), timeout=2):
            return True
    except (OSError, ValueError):
        return False


def _share_url(token):
    host, port = _share_cfg()
    if not host or not port:
        return ""
    return f"http://{host}:{port}/share/{token}"


def _share_rows():
    S = _share_store()
    rows = []
    for m in S.Store.list_all():
        tok = m.get("_token", "")
        rows.append({
            "token": tok,
            "enabled": bool(m.get("enabled")),
            "used": int(m.get("used_count", 0) or 0),
            "max_uses": int(m.get("max_uses", 0) or 0),
            "created_at": int(m.get("created_at", 0) or 0),
            "url": _share_url(tok),
        })
    rows.sort(key=lambda r: r["created_at"], reverse=True)
    return rows


def _share_coverage():
    """节点目录 ↔ 分享内容：哪个节点没能进订阅、为什么。

    这是用户那句"还有其他节点呢？"的直接答案：面板列 10 个、手机导入 9 个，
    中间的差就是这里 —— 以前它只发生在分享服务的 `except: continue` 里，
    面板和日志都不说，用户只能自己数。
    """
    try:
        sys.path.insert(0, os.path.join(DIST, "lib"))
        import node as _node
    except Exception as exc:                                     # noqa: BLE001
        return {"total": 0, "ok": 0, "skipped": [], "error": str(exc)}
    total = ok = 0
    skipped = []
    try:
        names = sorted(os.listdir(NODES))
    except OSError:
        names = []
    for name in names:
        if not (name.startswith("node-") and name.endswith(".json")):
            continue
        total += 1
        try:
            with open(os.path.join(NODES, name), encoding="utf-8") as fh:
                node = json.load(fh)
        except (OSError, ValueError) as exc:
            skipped.append({"file": name, "name": name, "why": "文件读不了：%s" % exc})
            continue
        label = (node.get("name") or "").strip() or name
        try:
            link = _node.build_link(node)
        except Exception as exc:                                 # noqa: BLE001
            skipped.append({"file": name, "name": label, "why": str(exc)})
            continue
        if link:
            ok += 1
        else:
            skipped.append({"file": name, "name": label, "why": "生成结果为空"})
    return {"total": total, "ok": ok, "skipped": skipped}


def act_share_status():
    """分享状态 + 链接列表。

    为什么要把"服务活着"和"端口在听"分开报：单元 active 但 bind 失败是真实
    存在过的故障（端口被别的 share_server 抢走）。只报 active 会让用户拿到一个
    打不开的链接，还以为是手机的问题。
    """
    host, port = _share_cfg()
    active = _unit_active(U_SHARE)
    listening = _tcp_listening(host, port) if port else False
    rows = _share_rows()
    # 本机代理入口一并带出去：分享出去的不只是"配置文件"，这两个入口也是
    # 局域网设备能直接用的东西，用户不用再去状态页翻一遍。
    p_env = os.path.join(CONF, "ports.env")
    listen = cfg_get(p_env, "LISTEN_ADDR", "127.0.0.1")
    socks = f"{listen}:{cfg_get(p_env, 'PORT_NORMAL', '1080')}"
    http_in = f"{listen}:{cfg_get(p_env, 'PORT_LAN_HTTP', '10809')}"
    data = {
        "host": host, "port": port,
        "unit": U_SHARE, "active": active, "listening": listening,
        "enabled": active and listening,
        "tokens": rows,
        "socks": socks,
        "http": http_in,
        "clients": len(rows),
        # 分享覆盖：手机能拿到几个节点、哪个没进去、为什么
        "coverage": _share_coverage(),
    }
    return True, json.dumps(data, ensure_ascii=False)


def act_share_new():
    """新建一条分享链接（必要时把服务拉起来）。"""
    import ports as _ports
    S = _share_store()
    host = ""
    rc, out, _err = sh(["python3", "-c",
                        "import sys; sys.path.insert(0, %r); import ports; "
                        "print(ports.detect_lan())" % os.path.join(DIST, "lib")])
    if rc == 0 and out.strip():
        host = out.strip().splitlines()[-1].strip()
    if not host:
        host = cfg_get(os.path.join(CONF, "ports.env"), "LISTEN_ADDR", "127.0.0.1")
    # 端口：**先沿用旧的**。
    # 每次新建都换端口看着"更稳"，实际是把已经发给别人的链接弄死 —— 手机里
    # 存的是 http://ip:旧端口/share/<token>，端口一变就打不开了，而面板上一切正常。
    # 只有当旧端口被别人占了（本机其他 share_server 是常事）才另找一个。
    old_host, old_port = _share_cfg()
    port = 0
    if old_port.isdigit():
        holder = _ports.in_use(int(old_port))
        if not holder or "share_server" in holder:
            port = int(old_port)
    if not port:
        for cand in range(18190, 18290):
            if not _ports.in_use(cand):
                port = cand
                break
    if not port:
        return False, "18190-18290 没有可用端口（本机可能起了太多分享服务）"
    os.makedirs(CONF, exist_ok=True)
    with open(SHARE_ENV, "w", encoding="utf-8") as fh:
        fh.write("# 配置分发服务。局域网设备用这个 URL 拉本客户端的完整节点配置。\n")
        fh.write(f"SHARE_HOST={host}\nSHARE_PORT={port}\nSHARE_HEALTH_UNIT={U_XRAY}\n")
    token = S.Store.new_token()
    S.Store.save(token, {"enabled": True, "created_at": int(time.time()),
                         "max_uses": 0, "used_count": 0})
    # 旧实例先清干净：脱离 unit 直接起的残留进程不跟着 systemctl 停，
    # 于是新实例起在别的端口、用户却连到旧的（写成新端口 → 链接打不开）。
    sh(["systemctl", "stop", U_SHARE])
    sh(["pkill", "-f", os.path.join(DIST, "lib", "share_server.py")])
    time.sleep(1)
    rc, _out, err = sh(["systemctl", "enable", "--now", U_SHARE], timeout=60)
    if rc != 0:
        rc, _out, err = sh(["systemctl", "restart", U_SHARE], timeout=60)
    time.sleep(1)
    if not _tcp_listening(host, port):
        return False, (f"链接已生成，但服务没有在 {host}:{port} 上监听 —— "
                       f"端口可能被别的服务抢了。{err or ''}").strip()
    return True, f"局域网分享已开启\n{_share_url(token)}"


def act_share_toggle(token, enabled):
    token = str(token or "").strip()
    if len(token) < 16 or not token.isalnum():
        return False, "token 不合法"
    S = _share_store()
    meta = S.Store.load(token)
    if meta is None:
        return False, "找不到这条分享链接"
    meta["enabled"] = bool(enabled)
    S.Store.save(token, meta)
    if enabled:
        # 启用时把服务一并拉起来：否则用户点"启用"看着成功了，链接依然是死的。
        sh(["systemctl", "enable", "--now", U_SHARE], timeout=60)
        host, port = _share_cfg()
        if not _tcp_listening(host, port):
            sh(["systemctl", "restart", U_SHARE], timeout=60)
            time.sleep(1)
        if not _tcp_listening(host, port):
            return False, "链接已启用，但分享服务没能起来（看 journalctl -u " + U_SHARE + "）"
    return True, ("已启用" if enabled else "已停用") + "：" + _share_url(token)


def act_share_remove(token):
    token = str(token or "").strip()
    if len(token) < 16 or not token.isalnum():
        return False, "token 不合法"
    S = _share_store()
    path = S.Store._path(token)
    if not os.path.isfile(path):
        return False, "找不到这条分享链接"
    os.remove(path)
    return True, "已删除这条分享链接（已拿到链接的设备再也拉不到配置）"


def act_share_preview(token=""):
    """面板自己去把分享地址拉一遍，把"手机看到的内容"显示出来。

    为什么不在浏览器里 fetch：分享服务是**另一个端口**，跨源会被 CORS 挡掉，
    而给它加 CORS 头等于让任意网页都能读走节点凭据 —— 那是拿安全换方便。
    面板后端本来就在同一台机器上，直接走 HTTP 拉一次最干净。
    """
    import base64
    import urllib.request
    token = str(token or "").strip()
    if not token:
        rows = [r for r in _share_rows() if r["enabled"]]
        if not rows:
            return False, "还没有启用的分享链接，先点「新建分享链接」"
        token = rows[0]["token"]
    url = _share_url(token)
    if not url:
        return False, "分享服务还没配置地址（先新建一条链接）"
    try:
        with urllib.request.urlopen(url, timeout=10) as resp:
            raw = resp.read(200000)
    except Exception as exc:                                    # noqa: BLE001
        return False, f"拉取失败：{exc}"
    text = raw.decode("utf-8", "replace")
    # 载荷是 base64 订阅（也可能已经是明文链接）。两种都要能看。
    plain = text
    if "://" not in text[:200]:
        try:
            plain = base64.b64decode(text + "=" * (-len(text) % 4)).decode("utf-8", "replace")
        except Exception:                                       # noqa: BLE001
            plain = ""
    lines = [ln.strip() for ln in plain.splitlines() if ln.strip()]
    names = []
    for ln in lines:
        if "#" in ln:
            # 订阅里的节点名是**百分号编码**的（emoji 机场名尤其明显）。
            # 不解码的话，"拉一次看看"给出的是一串 %F0%9F%87%BA，看着像坏了。
            names.append(urllib.parse.unquote(ln.rsplit("#", 1)[1])[:40])
    note = (f"{len(lines)} 个节点" + ("：" + "、".join(names[:8]) + ("…" if len(names) > 8 else "")
                                      if names else "")) if lines else "内容解不开（可能不是订阅格式）"
    body = plain[:4000] if plain else text[:2000]
    return True, json.dumps({"url": url, "bytes": len(raw), "count": len(lines),
                             "note": note, "body": body}, ensure_ascii=False)


DISPATCH = {
        "import": lambda p: act_import(str(p.get("uri", "")).strip(),
                                        str(p.get("sub_name", "")).strip()),
    "build_link": lambda p: act_build_link(p),
    "node_simple": lambda p: act_node_simple(p),
    "browser_install": lambda p: act_browser_install(),
    "apply_config": lambda p: act_apply_config(),
    "cert_fix": lambda p: act_cert_fix(),
    "export_all": lambda p: act_export_all(),
    "selftest": lambda p: act_selftest(),
    "panel_restart": lambda p: act_panel_restart(),
    "group_create": lambda p: act_group_create(str(p.get("name", "")).strip()),
    "group_delete": lambda p: act_group_delete(str(p.get("key", "")).strip()),
    "group_rename": lambda p: act_group_rename(str(p.get("key", "")).strip(),
                                               str(p.get("name", ""))),
    "group_reorder": lambda p: act_group_reorder(str(p.get("key", "")).strip(),
                                                 p.get("delta", 0)),
    "node_group_set": lambda p: act_node_group_set(p.get("idents") or [], str(p.get("key", "")).strip()),
    "dns_set": lambda p: act_dns_set(str(p.get("mode", "")).strip()),
    "multi_set": lambda p: act_multi_set(str(p.get("mode", "")).strip()),
    "family_set": lambda p: act_family_set(str(p.get("mode", "")).strip()),
    "node_use": lambda p: act_node_use(p.get("ident", "")),
    "node_browser": lambda p: act_node_browser(p.get("ident", ""), p.get("value", "auto")),
    "node_probe": lambda p: act_node_probe(p.get("ident", "")),
    "node_use_as": lambda p: act_node_use_as(p.get("ident", ""), p.get("mode", "normal")),
    "node_remove": lambda p: act_node_remove(p.get("ident", "")),
    "node_check": lambda p: act_node_check(p.get("ident", "")),
    "node_latency": lambda p: act_node_latency(p.get("ident", ""), bool(p.get("fast"))),
    "xray_version": lambda p: act_xray_version(),
    "xray_upgrade": lambda p: act_xray_upgrade(),
    "takeover": lambda p: act_takeover(str(p.get("mode", ""))),
    "mode": lambda p: act_mode(str(p.get("mode", ""))),
    "service": lambda p: act_service(str(p.get("op", ""))),
    "port": lambda p: act_port(str(p.get("kind", "normal")), p.get("value", "")),
    "port_set": lambda p: act_port_set(str(p.get("kind", "")), p.get("value", "")),
    "conninfo": lambda p: act_conninfo(),
    "ports_check": lambda p: act_ports_check(),
    "ports_fix": lambda p: act_ports_fix(),
    "config_update": lambda p: act_config_update(),
    "diagnose": lambda p: act_diagnose(),
    "ech": lambda p: act_ech(),
    # 局域网分享（配置分发）
    "share_status": lambda p: act_share_status(),
    "share_new": lambda p: act_share_new(),
    "share_toggle": lambda p: act_share_toggle(p.get("token", ""), p.get("enabled", False)),
    "share_remove": lambda p: act_share_remove(p.get("token", "")),
    "share_preview": lambda p: act_share_preview(p.get("token", "")),
    "add_meta": lambda p: act_add_meta(),
}


# ---------------------------------------------------------------------- 页面 ----
LOGIN_PAGE_TMPL = r"""<!DOCTYPE html><html lang="zh-CN"><head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>登录 · Xray Client</title>
<style>
:root{--bg:#0f1115;--card:#171b22;--line:#2a303b;--fg:#e7ebf0;--dim:#8b95a5;--acc:#4c8dff;--bad:#ff6b6b}
*{box-sizing:border-box}
body{margin:0;min-height:100vh;display:grid;place-items:center;background:radial-gradient(1000px 500px at 50% -10%,#1b2638,var(--bg));color:var(--fg);
font:15px/1.6 -apple-system,"Segoe UI",Roboto,"Noto Sans SC",sans-serif}
.card{width:min(92vw,380px);background:var(--card);border:1px solid var(--line);border-radius:16px;padding:28px 26px 24px;box-shadow:0 24px 80px rgba(0,0,0,.45)}
.logo{width:40px;height:40px;border-radius:12px;background:var(--acc);display:grid;place-items:center;font-weight:800;font-size:20px;color:#fff;margin-bottom:16px}
h1{font-size:19px;margin:0 0 4px}p.sub{color:var(--dim);font-size:12.5px;margin:0 0 20px}
label{display:block;font-size:12px;color:var(--dim);margin:12px 0 6px}
input{width:100%;padding:10px 12px;border-radius:9px;border:1px solid var(--line);background:#0f131a;color:var(--fg);font:inherit;outline:none}
input:focus{border-color:var(--acc);box-shadow:0 0 0 3px rgba(76,141,255,.16)}
button{width:100%;margin-top:20px;padding:11px;border:0;border-radius:9px;background:var(--acc);color:#fff;font:600 14px inherit;cursor:pointer}
button:hover{filter:brightness(1.06)}
.err{margin:0 0 14px;padding:9px 11px;border:1px solid rgba(255,107,107,.45);background:rgba(255,107,107,.10);color:#ffb3b3;border-radius:8px;font-size:12.5px}
.foot{margin-top:16px;color:var(--dim);font-size:11.5px;text-align:center}
</style></head><body>
<form class="card" method="post" action="/login">
  <div class="logo">X</div>
  <h1>Xray Client</h1>
  <p class="sub">登录后即可管理节点与代理服务</p>
  __ERROR__
  <label for="u">用户名</label>
  <input id="u" name="username" autocomplete="username" autofocus required>
  <label for="p">密码</label>
  <input id="p" name="password" type="password" autocomplete="current-password" required>
  <button type="submit">登录</button>
  <div class="foot">直接访问本机端口即可，无需再记令牌路径</div>
</form></body></html>"""


def login_page(error: str = "") -> str:
    block = f'<div class="err">{escape(error)}</div>' if error else ""
    return LOGIN_PAGE_TMPL.replace("__ERROR__", block)


PAGE = r"""<!DOCTYPE html>
<html lang="zh"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Xray Client Manager</title>
<style>
:root{
  /* 语义色 */
  /* --dim 比"看着够灰"要再亮/暗一档：它会落在**选中的行**上
     （tr.cur/.nrow.cur/.srow.on 都带 --acc-bg/--acc-bg2 底色），
     底色一叠上去对比度就掉。远端探针实测深色 3.75:1、浅色 3.85:1，
     都低于 AA 的 4.5 —— 所以这两个值是算出来的，不是随手挑的。
     改这两个值等于改可读性门槛，改完必须重跑 selftest-panel-css.py [8]。 */
  --bg:#0f1115;--card:#171a21;--line:#252a34;--fg:#e7ebf0;--dim:#a0aab8;
  --ok:#3ddc84;--warn:#ffb44d;--bad:#ff5c5c;--acc:#4c9aff;--acc2:#5aa0ff;
  --ov0:rgba(255,255,255,.03);--ov1:rgba(255,255,255,.045);--ov2:rgba(255,255,255,.055);
  --ov3:rgba(255,255,255,.08);--ov-strong:rgba(255,255,255,.85);
  --btn:#222834;--input:#11141a;--dot-idle:#4a5262;--on-acc:#fff;
  --acc-bg:rgba(76,154,255,.10);--acc-bg2:rgba(90,160,255,.16);--acc-line:rgba(76,154,255,.55);
  --ok-bg:rgba(61,220,132,.13);--ok-line:rgba(61,220,132,.55);
  --warn-bg:rgba(255,180,77,.13);--warn-line:rgba(255,180,77,.55);
  --bad-bg:rgba(255,92,92,.13);--bad-line:rgba(255,92,92,.55);--bad-glow:rgba(255,92,92,.25);
  --ok-text:#8ff0b8;--warn-text:#ffd08a;--bad-text:#ff9b9b;
  --shadow:0 1px 2px rgba(0,0,0,.35),0 8px 24px rgba(0,0,0,.18);
  --shadow-sm:0 1px 2px rgba(0,0,0,.3);
  --code-bg:#0b0d11;--modal-bg:#12161c;--modal-shadow:0 18px 60px rgba(0,0,0,.55);--acc-tag-text:#9cc8ff;--acc-tag-bg:rgba(76,154,255,.13);
  --acc-btn:#2f6fd0;--bad-btn:#c0392b;--acc-fg-dim:rgba(255,255,255,.85);
}
/* 浅色主题。两处入口：系统偏好（未手动指定时生效）与手动切换（data-theme）。
   手动指定的优先级更高 —— 用 :not([data-theme]) 把系统偏好限制住，
   否则用户手动选了深色、系统是浅色时会被系统覆盖回去。 */
@media (prefers-color-scheme: light){
  :root:not([data-theme]){
    --bg:#f6f7f9;--card:#fff;--line:#e3e6ea;--fg:#1b1f24;--dim:#59626d;
    --ok:#0f9d58;--warn:#b26a00;--bad:#d93025;--acc:#1a73e8;--acc2:#1a73e8;
    --ov0:rgba(0,0,0,.02);--ov1:rgba(0,0,0,.035);--ov2:rgba(0,0,0,.05);
    --ov3:rgba(0,0,0,.07);--ov-strong:rgba(0,0,0,.8);
    --btn:#fff;--input:#fff;--dot-idle:#c2c8d0;--on-acc:#fff;
    --acc-bg:rgba(26,115,232,.08);--acc-bg2:rgba(26,115,232,.13);--acc-line:rgba(26,115,232,.5);
    --ok-bg:rgba(15,157,88,.10);--ok-line:rgba(15,157,88,.5);
    --warn-bg:rgba(178,106,0,.10);--warn-line:rgba(178,106,0,.5);
    --bad-bg:rgba(217,48,37,.09);--bad-line:rgba(217,48,37,.5);--bad-glow:rgba(217,48,37,.18);
    --ok-text:#096e3c;--warn-text:#8a5200;--bad-text:#b3261e;
    --shadow:0 1px 2px rgba(16,24,40,.06),0 6px 20px rgba(16,24,40,.08);
    --shadow-sm:0 1px 2px rgba(16,24,40,.06);
    --code-bg:#f4f6f9;--modal-bg:#fff;--modal-shadow:0 18px 60px rgba(16,24,40,.18);--acc-tag-text:#0b4fa8;--acc-tag-bg:rgba(26,115,232,.10);
    --acc-btn:#1a6fdd;--bad-btn:#d93025;--acc-fg-dim:rgba(255,255,255,.85);
  }
}
:root[data-theme="light"]{
--bg:#f6f7f9;--card:#fff;--line:#e3e6ea;--fg:#1b1f24;--dim:#59626d;
  --ok:#0f9d58;--warn:#b26a00;--bad:#d93025;--acc:#1a73e8;--acc2:#1a73e8;
  --ov0:rgba(0,0,0,.02);--ov1:rgba(0,0,0,.035);--ov2:rgba(0,0,0,.05);
  --ov3:rgba(0,0,0,.07);--ov-strong:rgba(0,0,0,.8);
  --btn:#fff;--input:#fff;--dot-idle:#c2c8d0;--on-acc:#fff;
  --acc-bg:rgba(26,115,232,.08);--acc-bg2:rgba(26,115,232,.13);--acc-line:rgba(26,115,232,.5);
  --ok-bg:rgba(15,157,88,.10);--ok-line:rgba(15,157,88,.5);
  --warn-bg:rgba(178,106,0,.10);--warn-line:rgba(178,106,0,.5);
  --bad-bg:rgba(217,48,37,.09);--bad-line:rgba(217,48,37,.5);--bad-glow:rgba(217,48,37,.18);
  --ok-text:#096e3c;--warn-text:#8a5200;--bad-text:#b3261e;
  --shadow:0 1px 2px rgba(16,24,40,.06),0 6px 20px rgba(16,24,40,.08);
  --shadow-sm:0 1px 2px rgba(16,24,40,.06);
  --code-bg:#f4f6f9;--modal-bg:#fff;--modal-shadow:0 18px 60px rgba(16,24,40,.18);--acc-tag-text:#0b4fa8;--acc-tag-bg:rgba(26,115,232,.10);
  --acc-btn:#1a6fdd;--bad-btn:#d93025;--acc-fg-dim:rgba(255,255,255,.85);
}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--fg);
font:14px/1.55 -apple-system,"Segoe UI",Roboto,"Noto Sans SC",sans-serif}
/* =============================================================
   应用外壳（Dashboard 版式）
   -------------------------------------------------------------
   原来是 `.wrap{max-width:1100px;margin:0 auto}` + 9 个 card 纵向堆叠 ——
   那是文章/文档的版式，不是管理面板。这里换成标准应用外壳：
   左侧常驻导航 + 顶部状态栏 + 占满宽度的主工作区。

   ★ 刻意**不设窄 max-width**。桌面端（1440/1920/2560）上要占满屏幕，
     只在超宽屏给一个很大的上限，否则表格行会被拉成一条细线。
   ============================================================= */
.app{display:grid;grid-template-columns:212px minmax(0,1fr);
 min-height:100vh;align-items:start}

/* ---- 左侧导航 ---- */
.side{position:sticky;top:0;height:100vh;display:flex;flex-direction:column;
 gap:3px;padding:14px 10px 12px;border-right:1px solid var(--line);
 background:var(--ov0);overflow:auto}
.brand{display:flex;align-items:center;gap:9px;padding:4px 8px 14px;
 font-size:13.5px;font-weight:600;letter-spacing:.01em}
.brand .logo{width:24px;height:24px;border-radius:7px;flex:0 0 auto;
 background:var(--acc-btn);color:var(--on-acc);display:grid;place-items:center;
 font-size:13px;font-weight:700}
.nav{display:flex;flex-direction:column;gap:2px}
.nav button{display:flex;align-items:center;gap:9px;width:100%;text-align:left;
 border:0;background:transparent;color:var(--dim);border-radius:8px;
 padding:8px 10px;font-size:13px;font-family:inherit;cursor:pointer;line-height:1.4}
.nav button:hover{background:var(--ov2);color:var(--fg)}
.nav button.on{background:var(--acc-bg2);color:var(--fg);font-weight:600}
.nav button.on .ico{color:var(--acc)}
.nav .ico{width:15px;text-align:center;font-size:12px;flex:0 0 auto;opacity:.9}
.nav .n{color:var(--dim);font-size:11px;font-weight:400}
.side .grp{padding:12px 10px 4px;font-size:10.5px;color:var(--dim);
 text-transform:uppercase;letter-spacing:.06em}
.side-foot{margin-top:auto;display:flex;flex-direction:column;gap:6px;
 padding-top:12px;border-top:1px solid var(--line)}
.side-foot .ver{font-size:11px;color:var(--dim);padding:0 10px;
 font-variant-numeric:tabular-nums}

/* ---- 主工作区 ---- */
.main{display:flex;flex-direction:column;min-width:0;padding:0 22px 26px}
/* 只有成段的文字限宽 —— 拿整个应用去迁就 <pre> 是可读性倒挂。
   2560 宽屏上配置块拉成一行 200 字符，谁也不会去读它。 */
.card pre,.card .hint{max-width:1100px}
.topbar{position:sticky;top:0;z-index:20;display:flex;align-items:center;
 gap:10px;flex-wrap:wrap;padding:12px 0;margin-bottom:14px;
 background:var(--bg);border-bottom:1px solid var(--line)}
.topbar h1{font-size:15.5px;margin:0;font-weight:600;white-space:nowrap}
.topbar .sp{flex:1 1 auto}
.chips{display:flex;gap:6px;flex-wrap:wrap;align-items:center}
.chip{display:inline-flex;align-items:center;gap:6px;padding:3px 9px;
 border-radius:20px;border:1px solid var(--line);background:var(--ov0);
 font-size:11.5px;color:var(--dim);white-space:nowrap;line-height:1.6}
.chip b{color:var(--fg);font-weight:600;font-variant-numeric:tabular-nums}
.chip .dot{margin:0;width:6px;height:6px}

/* 视图切换：同一时刻只显示一个，替代原来的长滚动 */
.view{display:none}
.view.on{display:block}
/* 节点视图是主角：让它至少占满一屏，避免底下露出大片空白 */
#view-nodes.on{display:flex;flex-direction:column;gap:12px;
 min-height:calc(100vh - 110px)}
/* 其余视图的卡片之间也要有间距（原来靠卡片自带的 margin-top 堆叠） */
.view.on > .card + .card{margin-top:12px}

/* ---- 消息条（原来是紧跟 header 的一段，现在贴在顶栏下） ---- */
#msg{margin:0 0 12px}

/* ---- 卡片变"面板"：紧凑一档，去掉文章式的大留白 ---- */
.card{padding:12px 14px}
.card h2{font-size:11.5px;margin:0 0 9px;letter-spacing:.04em}
.nodes-card{padding:0}
/* 面板标题行：标题 + 右侧操作，横向排开而不是各占一行 */
.phead{display:flex;align-items:center;gap:10px;flex-wrap:wrap;margin-bottom:10px}
.phead h2{margin:0}
.phead .sp{flex:1 1 auto}
header{display:flex;align-items:baseline;gap:12px;margin-bottom:18px;flex-wrap:wrap}
h1{font-size:19px;margin:0;font-weight:600}
.sub{color:var(--dim);font-size:12px}
.grid{display:grid;gap:14px;grid-template-columns:repeat(auto-fit,minmax(260px,1fr))}
.card{background:var(--card);border:1px solid var(--line);border-radius:10px;padding:16px}
.card h2{margin:0 0 12px;font-size:12px;color:var(--dim);font-weight:600;
text-transform:uppercase;letter-spacing:.05em}
.row{display:flex;justify-content:space-between;align-items:center;padding:5px 0;
border-bottom:1px solid var(--ov1);gap:10px}
.row:last-child{border:0}
/* 状态行里的下拉：按内容宽度，别撑满整行 —— 全局 input/select 是 100%，
   那是给表单用的，放状态行里会把下拉拉成一条横贯整行的长条。 */
.row .v{display:flex;align-items:center;gap:8px;flex-wrap:wrap;justify-content:flex-end}
.row select{width:auto;max-width:100%;padding:5px 8px;font-size:12px}
.k{color:var(--dim);white-space:nowrap}
.v{font-variant-numeric:tabular-nums;text-align:right}
/* 圆点：背景色只加在 .dot 上。
   之前 .ok/.bad 是独立类且带实心背景，凡是同时写 class="tag ok"
   的元素都会被涂成绿底绿字 —— 文字完全看不见。 */
.dot{display:inline-block;width:8px;height:8px;border-radius:50%;margin-right:7px;vertical-align:middle;background:var(--dot-idle)}
.dot.ok{background:var(--ok);box-shadow:0 0 8px rgba(61,220,132,.5)}
.dot.bad{background:var(--bad);box-shadow:0 0 8px rgba(255,92,92,.5)}
.dot.warn{background:var(--warn)}
.dim2{background:var(--dot-idle)}
button{background:var(--btn);color:var(--fg);border:1px solid var(--line);
border-radius:7px;padding:7px 13px;cursor:pointer;font-size:13px;transition:.12s}
button:hover:not(:disabled){border-color:var(--acc);color:var(--acc)}
button.pri{background:var(--acc-btn);border-color:var(--acc-btn);color:var(--on-acc);font-weight:600}
button.danger{background:var(--bad-btn);border-color:var(--bad-btn);color:var(--on-acc);font-weight:600}
button.sm{padding:5px 10px;font-size:12px}
button:disabled{opacity:.4;cursor:not-allowed}
input,select,textarea{background:var(--input);color:var(--fg);border:1px solid var(--line);
border-radius:7px;padding:7px 10px;font-size:13px;width:100%;font-family:inherit;box-sizing:border-box}
textarea{resize:vertical;line-height:1.5}
input:focus,select:focus{outline:none;border-color:var(--acc)}
.bar{display:flex;gap:8px;margin-top:10px;flex-wrap:wrap;align-items:center}
.bar>*{flex:0 0 auto}.bar input{flex:1 1 200px;min-width:120px}
table{width:100%;border-collapse:collapse;font-size:13px}
th{text-align:left;color:var(--dim);font-weight:600;padding:7px 8px;
border-bottom:1px solid var(--line);font-size:11px;text-transform:uppercase}
td{padding:7px 8px;border-bottom:1px solid var(--ov1);vertical-align:middle}
tr.cur{background:var(--acc-bg)}
tr.cur td:first-child{box-shadow:inset 3px 0 0 var(--acc)}
.tag{display:inline-block;padding:2px 7px;border-radius:5px;font-size:11px;
border:1px solid var(--line);color:var(--dim);background:var(--ov0);
margin:1px 3px 1px 0;white-space:nowrap}
.tag.ok{color:var(--ok-text);border-color:var(--ok-line);background:var(--ok-bg)}
.tag.warn{color:var(--warn-text);border-color:var(--warn-line);background:var(--warn-bg)}
.tag.bad{color:var(--bad-text);border-color:var(--bad-line);background:var(--bad-bg)}

/* ---- 节点列表：分组 / 密度 ----
   密度不是"把字调小"，而是每屏能塞下多少个**节点**。三十个节点时，
   表格一行要一行、卡片一行两行，紧凑列表能一行三个 —— 一屏能对比的节点
   数量差三倍，这才是真正决定"节点多了好不好用"的东西。 */
/* 「快速添加」：常驻在节点页上的一行导入框。
   上一版把粘贴入口整个搬进弹窗，用户就找不到"添加节点的地方"了 ——
   所以这一行不折叠、不隐藏，贴进去回车即可。 */
.quickadd{display:flex;gap:6px;flex-wrap:wrap}
.quickadd input{flex:1 1 320px;min-width:0}
.quickadd button{flex:0 0 auto}
.nlt{display:flex;gap:6px;flex-wrap:wrap;align-items:center}
.nli{background:var(--ov2);border:1px solid var(--line);color:var(--fg);
 border-radius:7px;padding:6px 9px;font-size:12px;font-family:inherit}
.nli#nq{flex:1 1 220px;min-width:160px}
.nm{display:flex;align-items:center;gap:7px;flex-wrap:wrap}
.nm .sel{width:13px;height:13px;accent-color:var(--acc)}
.nm .cur-dot{width:7px;height:7px;border-radius:50%;background:var(--acc);flex:0 0 auto}
.tr{color:var(--dim);font-size:11px;white-space:nowrap}
/* 卡片视图：一行两个，信息密度靠并排而不是靠缩小字号 */
.view-grid .gridwrap{display:grid;grid-template-columns:repeat(auto-fill,minmax(320px,1fr));gap:8px}
.ncard{border:1px solid var(--line);border-radius:9px;padding:10px;background:var(--ov0)}
.ncard.cur{border-color:var(--acc);background:var(--acc-bg)}
/* 紧凑列表：一行一个，只留"名字 + 状态 + 操作"，延迟和流量合并成一行小字 */
.view-list .grp-body{padding:0}
.view-list .listwrap{display:flex;flex-direction:column}
.view-list .nrow{display:flex;align-items:center;gap:8px;padding:6px 9px;
 border-bottom:1px solid var(--ov1);flex-wrap:wrap}
.view-list .nrow:hover{background:var(--ov1)}
.view-list .nrow.cur{background:var(--acc-bg)}
/* min-width:0 而不是 140px。
   flex 子项默认 min-width:auto, 内容多宽就多宽, 永远不肯收缩 ——
   节点名一长就把后面的按钮推出容器边界, 这正是"字出框"的第二个来源。
   归零之后 .grow 里的 ellipsis 截断才真正生效。 */
.view-list .nrow .grow{flex:1 1 auto;min-width:0;overflow:hidden;
  text-overflow:ellipsis;white-space:nowrap}
.empty{color:var(--dim);font-size:12px;padding:14px 6px}
/* ---- 节点区: 左订阅栏 + 右节点表 ----
   两栏而不是一棵可嵌套的树。调研下来 (metacubexd / zashboard / v2rayN) 分组
   关系都很浅, 嵌套一深就没人用。zashboard 在组数 > 20 时才退化成左树, 说明
   右边的"选中一个组、看它的节点"更好用, 只是需要给组留个固定的位置。
   固定在左边的好处: 组永远看得见, 不会因为展开/折叠而从视野里消失。 */
.nodes-card{padding:0}
/* 头部三行：① 标题+添加按钮 ② 快速添加 ③ 搜索/排序/密度/批量。
   上一版是 flex-wrap 横排 —— 快速添加被挤成 349px 宽，落在标题行右边，
   看起来像"一个莫名其妙的输入框"。竖排之后每行各司其职，宽度也吃满。 */
.nodes-head{display:flex;flex-direction:column;gap:9px;padding:11px 13px;
 border-bottom:1px solid var(--line)}
.nh-l{display:flex;align-items:center;gap:8px}
.badge{background:var(--ov3);border-radius:20px;padding:1px 8px;
 font-size:11px;color:var(--dim)}
.chipbar{display:flex;gap:8px;margin-left:4px}
.chk{display:flex;align-items:center;gap:4px;font-size:11px;color:var(--dim);cursor:pointer}
.nodes-body{display:flex;align-items:stretch;min-height:220px}
.subs-rail{width:212px;flex:0 0 212px;border-right:1px solid var(--line);
 padding:10px;display:flex;flex-direction:column;gap:7px;background:var(--ov0)}
.subs-rail .wide{width:100%}
#subs-list{flex:1 1 auto;overflow:auto;max-height:420px}
.srow{display:flex;align-items:center;gap:6px;padding:6px 7px;border-radius:7px;
 cursor:pointer;font-size:12px;line-height:1.3}
.srow:hover{background:var(--ov2)}
.srow.on{background:var(--acc-bg2);box-shadow:inset 2px 0 0 var(--acc2)}
.srow .sn{flex:1 1 auto;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.srow .sc{color:var(--dim);font-size:10px;flex:0 0 auto}
.srow .sd{opacity:0;flex:0 0 auto;font-size:11px;padding:0 3px;border-radius:4px}
.srow:hover .sd{opacity:.75}
.srow .sd:hover{opacity:1;background:rgba(255,90,90,.25)}
.sempty{color:var(--dim);font-size:11px;padding:10px 6px;text-align:center}
.nodes-main{flex:1 1 auto;min-width:0;padding:11px 13px}

/* ---- 添加节点 ---- */
.modal{display:none;position:fixed;inset:0;background:rgba(0,0,0,.62);z-index:50;
 align-items:flex-start;justify-content:center;padding:40px 12px;overflow:auto}
.modal.show{display:flex}
.mbox{background:var(--modal-bg);border:1px solid var(--line);border-radius:13px;max-width:640px;
 width:100%;box-shadow:var(--modal-shadow)}
.mhead{display:flex;align-items:center;padding:13px 16px;border-bottom:1px solid var(--line);
 font-weight:600;font-size:14px}
.mhead button{margin-left:auto}
.mbody{padding:16px}
/* 预设按钮：弹窗第一屏的六个"形状"。点一下把协议/传输/安全层/流控/指纹
   全部填好，用户只补地址与凭据 —— 对应服务端面板 conf/*.sh 的建节点菜单。 */
.presets{display:grid;grid-template-columns:repeat(auto-fill,minmax(150px,1fr));gap:7px;margin:4px 0 10px}
.preset{display:flex;flex-direction:column;gap:2px;align-items:flex-start;text-align:left;
  background:var(--ov0);border:1px solid var(--line);border-radius:9px;padding:8px 10px;
  color:var(--fg);cursor:pointer;font-family:inherit}
.preset:hover{border-color:var(--acc-line);background:var(--acc-bg)}
.preset b{font-size:12.5px;font-weight:600}
.preset span{font-size:11px;color:var(--dim)}
.mgroup{color:var(--dim);font-size:11px;text-transform:uppercase;margin:14px 0 7px}
.mgroup:first-child{margin-top:0}
.mitem{display:block;width:100%;text-align:left;margin:0 0 5px;padding:9px 12px}
.mrow{display:flex;align-items:center;gap:10px;margin-bottom:9px}
.mrow label{width:72px;flex:0 0 auto;color:var(--dim);font-size:12px}
.mrow input,.mrow select{flex:1 1 auto;background:var(--ov2);border:1px solid var(--line);
 color:var(--fg);border-radius:7px;padding:7px 9px;font-size:12px;font-family:inherit}
.mfoot{display:flex;gap:8px;justify-content:flex-end;margin-top:16px;
 padding-top:13px;border-top:1px solid var(--line)}
.tag.acc{color:var(--acc-tag-text);border-color:var(--acc-line);background:var(--acc-tag-bg)}
pre{background:var(--code-bg);border:1px solid var(--line);border-radius:8px;padding:12px;
overflow:auto;max-height:380px;font-size:12px;margin:0;white-space:pre-wrap}
#msg{margin:12px 0;padding:10px 13px;border-radius:8px;border:1px solid var(--line);
display:none;font-size:13px;white-space:pre-wrap}
#msg.on{display:block}
#msg.good{border-color:var(--ok-line)}
#msg.err{border-color:var(--bad-line)}
.hint{color:var(--dim);font-size:11.5px;margin-top:6px;line-height:1.45;
 max-width:1100px}
.mono{font-family:ui-monospace,Menlo,Consolas,monospace;font-size:12px}
.mode-pick{display:flex;gap:8px;margin-top:6px}
.mode-pick button{flex:1}
.mode-pick button.sel{background:var(--acc-btn);border-color:var(--acc-btn);color:var(--on-acc);font-weight:600}
.stopped{color:var(--dim)}
.modes{display:grid;grid-template-columns:repeat(2,1fr);gap:8px}
.modes button{display:flex;flex-direction:column;align-items:flex-start;gap:4px;
  text-align:left;padding:11px 12px;line-height:1.35}
.modes button b{font-size:13px}
.modes button span{font-size:11px;color:var(--dim);font-weight:400}
.modes button.sel{background:var(--acc-btn);border-color:var(--acc-btn)}
.modes button.sel span{color:var(--acc-fg-dim)}
/* ---- 防溢出: 全局兜底 ----
   之前只有 620px 一个断点, 而 table 视图七列并排, 每列 min-width 加起来
   远超窄屏宽度; 节点名又是 inline 元素, 不换行也不截断。结果就是文字直接
   顶出容器边界 —— 用户报的"字出框"。

   三层兜底, 缺一层都会在某种内容下复现:
     1) min-width:0  —— grid/flex 子项默认 min-width:auto, 内容多宽就多宽,
        永远不肯收缩。必须显式归零, overflow 才能生效。
     2) overflow-wrap —— 允许在任意字符间断行, 长域名/长路径不会顶出一行。
     3) .nowrap       —— 只给数字列/按钮区这类"断行反而难看"的元素, 而不是
        像原来那样整张表到处 nowrap。
   断点从 1 个加到 4 个, 因为节点表在 640-900px 之间就已经开始难看了。 */
.nowrap{white-space:nowrap}
.card{min-width:0}
.grid>*{min-width:0}
.grow{min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
td, th{overflow-wrap:anywhere}
table{table-layout:auto;max-width:100%}
.listwrap, .gridwrap{min-width:0;max-width:100%}

@media(max-width:900px){
  /* 侧栏收成顶部横向条：窄屏上左侧导航会把内容挤没 */
  .app{grid-template-columns:1fr}
  .side{position:static;height:auto;flex-direction:row;align-items:center;
   gap:4px;padding:8px 10px;border-right:0;border-bottom:1px solid var(--line);
   overflow-x:auto}
  .brand{padding:0 10px 0 2px;flex:0 0 auto}
  .nav{flex-direction:row;gap:2px}
  .nav button{width:auto;padding:6px 10px;white-space:nowrap}
  .side .grp,.side-foot{display:none}
  .main{max-width:none}
  #view-nodes.on{min-height:0}
  .subs-rail{width:auto;flex:0 0 auto;border-right:none;
    border-bottom:1px solid var(--line)}
  .nodes-body{flex-direction:column}
}
@media(max-width:760px){
  .main{padding:0 12px 20px}
  .card{padding:13px}
  header{gap:8px}
  h1{font-size:17px}
}
@media(max-width:620px){.modes{grid-template-columns:1fr}}
@media(max-width:520px){
  .row{flex-wrap:wrap;gap:2px}
  .k{white-space:normal}
  button{padding:6px 10px;font-size:12px}
}

/* ---- 节点区重做（对标开源 Clash 面板） ----
   三条原则：
     1) 连接方式是**节点的属性**，用分段控件表达当前走哪条路、还能走哪条路；
     2) 延迟是**状态**，用带色点的 pill，扫一眼能分快慢；
     3) 分组行要能**承载操作**（重命名/排序/删除）并作为拖放目标。 */

/* 分段控件：原生 | 浏览器 */
.seg{display:inline-flex;border:1px solid var(--line);border-radius:7px;
 overflow:hidden;background:var(--ov0);flex:0 0 auto}
.seg button{border:0;border-radius:0;background:transparent;color:var(--dim);
 padding:4px 9px;font-size:11px;font-family:inherit;cursor:pointer;
 white-space:nowrap;line-height:1.5}
.seg button+button{border-left:1px solid var(--line)}
.seg button:hover:not(:disabled){background:var(--ov2);color:var(--fg)}
.seg button.on{background:var(--acc-btn);color:var(--on-acc);font-weight:600}
.seg button.on:hover{background:var(--acc-btn);color:var(--on-acc)}
.seg button:disabled{opacity:.4;cursor:not-allowed}
/* 不可用的那一侧不参与"选中"视觉，但仍保留位置 —— 让用户看到能力边界 */
.seg.na button[data-side="bd"]{text-decoration:line-through;
 text-decoration-color:var(--dim)}

/* 延迟 pill */
.lat{display:inline-flex;align-items:center;gap:5px;padding:2px 8px;border-radius:20px;
 font-size:11px;font-variant-numeric:tabular-nums;white-space:nowrap;
 border:1px solid var(--line);background:var(--ov0);color:var(--dim)}
.lat .d{width:6px;height:6px;border-radius:50%;background:var(--dot-idle);flex:0 0 auto}
.lat.ok{color:var(--ok-text);border-color:var(--ok-line);background:var(--ok-bg)}
.lat.ok .d{background:var(--ok)}
.lat.warn{color:var(--warn-text);border-color:var(--warn-line);background:var(--warn-bg)}
.lat.warn .d{background:var(--warn)}
.lat.bad{color:var(--bad-text);border-color:var(--bad-line);background:var(--bad-bg)}
.lat.bad .d{background:var(--bad)}
.lat.busy .d{animation:pulse 1s ease-in-out infinite}
@keyframes pulse{0%,100%{opacity:.35}50%{opacity:1}}

/* 分组行：圆点 + 名字 + 计数 + 操作菜单 + 拖放目标 */
.srow{gap:8px;padding:7px 8px}
.srow .gd{width:7px;height:7px;border-radius:50%;flex:0 0 auto;background:var(--dot-idle)}
.srow[data-origin="registry"] .gd{background:var(--acc)}
.srow[data-origin="local"] .gd{background:var(--ok)}
.srow[data-origin="other"]{color:var(--dim)}
.srow .sn{font-size:12.5px}
.srow .sc{min-width:22px;text-align:center;padding:1px 6px;border-radius:20px;
 /* --ov2 而不是 --ov3：深 4.97:1 / 浅 4.56:1。--ov3 在浅色下只有 4.35:1，
    刚过不了 AA（这个徽标是 10.5px 小字，不该拿"大字"那档放宽）。 */
 background:var(--ov2);font-size:10.5px;color:var(--dim)}
.srow.on .sc{background:var(--acc-bg2);color:var(--fg)}
.srow .sa{opacity:0;flex:0 0 auto;font-size:13px;line-height:1;padding:2px 5px;
 border-radius:5px;background:transparent;border:0;color:var(--dim);cursor:pointer}
.srow:hover .sa,.srow.on .sa{opacity:.8}
.srow .sa:hover{opacity:1;background:var(--ov3);color:var(--fg)}
/* 拖放目标高亮 —— 拖节点到组上时整行亮起，用户才知道能放 */
.srow.dragover{background:var(--acc-bg2);box-shadow:inset 0 0 0 1px var(--acc-line)}
/* ---- 拖拽的可发现性 ----
   只写 draggable="true" 是不够的：鼠标形状不变、行上没有任何标记，
   用户不可能知道"这一行能拖进左边的分组"。所以三件事一起做：
     1. 常显抓手（.grip），悬停/按住时变亮 —— 看得见的"这里可以拖"
     2. 行光标 grab / 按住 grabbing —— 摸得到的反馈
     3. 一旦开始拖，**所有**分组行同时亮起虚线框 —— "可以放这里"，
        而不是等鼠标正好压上去才知道。 */
.grip{flex:0 0 auto;cursor:grab;color:var(--dim);font-size:12px;line-height:1;
  letter-spacing:-1.5px;padding:0 2px 0 0;user-select:none;opacity:.45}
.nrow:hover .grip,.ncard:hover .grip,tbody tr:hover .grip{opacity:1;color:var(--fg)}
.grip:active{cursor:grabbing;opacity:1}
.listwrap .nrow,.gridwrap .ncard,tbody tr{cursor:grab}
.listwrap .nrow:active,.gridwrap .ncard:active,tbody tr:active{cursor:grabbing}
body.dragging{cursor:grabbing}
body.dragging .srow{background:var(--ov2);box-shadow:inset 0 0 0 1px var(--acc-line)}
body.dragging .srow .gd{box-shadow:0 0 0 3px var(--acc-bg2)}
body.dragging .subs-rail{border-right-color:var(--acc-line)}
.srow.renaming{background:var(--ov2)}
.srow input.grename{flex:1 1 auto;min-width:0;background:var(--input);color:var(--fg);
 border:1px solid var(--acc);border-radius:5px;padding:3px 6px;font-size:12px;
 font-family:inherit}

/* 分组操作菜单（点 ⋯ 弹出） */
.gpop{position:absolute;z-index:60;min-width:130px;background:var(--modal-bg);
 border:1px solid var(--line);border-radius:9px;padding:4px;
 box-shadow:var(--modal-shadow)}
.gpop button{display:block;width:100%;text-align:left;border:0;background:transparent;
 border-radius:6px;padding:6px 10px;font-size:12px;color:var(--fg);cursor:pointer}
.gpop button:hover{background:var(--ov2)}
.gpop button.danger{color:var(--bad-text)}
.gpop button.danger:hover{background:var(--bad-bg)}
.gpop hr{border:0;border-top:1px solid var(--line);margin:4px 2px}

/* 节点行：主操作常驻、次要操作悬停出现，减少视觉噪音 */
.acts{display:inline-flex;gap:5px;align-items:center;opacity:.35;transition:opacity .12s}
.nrow:hover .acts,tr:hover .acts,.ncard:hover .acts{opacity:1}

/* 批量操作条：勾选后才出现，只在需要时占位置 */
.bulkbar{display:none;align-items:center;gap:8px;flex-wrap:wrap;
 padding:7px 10px;margin:0 0 8px;border-radius:8px;
 background:var(--acc-bg);border:1px solid var(--acc-line);font-size:12px}
.bulkbar.on{display:flex}
.bulkbar b{font-variant-numeric:tabular-nums}

/* ---- 打磨层 ----
   这一层不动布局，只处理"精致感"的三个来源：
   1) 一致的状态过渡 —— 元素变色要有 120ms 过渡，否则界面会"跳"；
   2) 可感知的层次 —— 卡片靠极淡的阴影浮起来，而不是靠更粗的边框；
   3) 键盘可达 —— :focus-visible 只在键盘操作时显形，鼠标点击不留焦点环。 */
button,.nli,.tag,.nrow,.ncard,.mbox,.srow{transition:background-color .12s ease,
 border-color .12s ease,color .12s ease,box-shadow .12s ease}
.card{box-shadow:var(--shadow)}
thead th{position:sticky;top:0;z-index:2;background:var(--card)}
button:focus-visible,.nli:focus-visible,input:focus-visible,
select:focus-visible,textarea:focus-visible{outline:2px solid var(--acc);
 outline-offset:2px}
/* 滚动条跟随主题。不处理的话，浅色模式里会突兀地出现一条深色滚动条。 */
*{scrollbar-color:var(--line) transparent}
::-webkit-scrollbar{width:10px;height:10px}
::-webkit-scrollbar-track{background:transparent}
::-webkit-scrollbar-thumb{background:var(--line);border-radius:5px;
 border:2px solid var(--card)}
::-webkit-scrollbar-thumb:hover{background:var(--dim)}
/* 换肤瞬间关掉所有过渡。
   深色↔浅色时 color 与 background 会同时渐变，两条曲线在中点相交 ——
   文字和底色亮度相等，界面会糊大约 60ms。探针在切换后立刻采样量到过
   1.03:1 的对比度，就是这么来的。悬停/选中的过渡照旧，只是换肤时不走。 */
:root.theme-switching *,:root.theme-switching *::before,
:root.theme-switching *::after{transition:none !important}

/* 尊重系统的"减少动态效果"。对晕动症用户，过渡本身就是不适来源。 */
@media (prefers-reduced-motion: reduce){
  *,*::before,*::after{transition-duration:.01ms !important;
   animation-duration:.01ms !important;animation-iteration-count:1 !important}
}
</style>
<script>
/* 主题切换。三态循环：跟随系统 → 浅色 → 深色 → 跟随系统。
   状态写在 <html data-theme> 上而不是 class 上，因为 CSS 里
   :root[data-theme="light"] 与 @media(prefers-color-scheme:light) 下的
   :root:not([data-theme]) 是两套优先级不同的入口 —— 属性才能让"手动选择"
   稳定压过"系统偏好"。
   这段必须放在 <head> 里、在页面主体之前执行：放在文档末尾的话，浅色
   用户每次刷新都会先按深色画一帧再翻白。
   注释里刻意不写字面的开始/结束标签名 —— 它们会被任何按标签做字符串
   插入的处理命中，把这段脚本从中间劈开（踩过一次）。 */
(function(){
  var KEY='xray-panel-theme';
  function saved(){try{return localStorage.getItem(KEY)||''}catch(e){return''}}
  function apply(v){
    var r=document.documentElement;
    /* 先关过渡，改完强制重排，再放过渡回来。顺序不能反：反了就还是会渐变。 */
    r.classList.add('theme-switching');
    if(v){r.setAttribute('data-theme',v)}else{r.removeAttribute('data-theme')}
    void r.offsetHeight;
    r.classList.remove('theme-switching');
    try{v?localStorage.setItem(KEY,v):localStorage.removeItem(KEY)}catch(e){}
    var b=document.getElementById('btn-theme');
    if(b){
      b.textContent=(v==='light')?'☀':((v==='dark')?'☾':'◐');
      b.title='主题：'+(v==='light'?'浅色':((v==='dark')?'深色':'跟随系统'));
    }
  }
  window.themeCycle=function(){
    var v=saved();
    apply(v===''?'light':((v==='light')?'dark':''));
  };
  apply(saved());
  /* 首次 apply 时按钮还没解析出来，DOM 就绪后再刷一次图标。 */
  document.addEventListener('DOMContentLoaded',function(){apply(saved())});
})();
</script></head><body>
<div class="app">
  <aside class="side">
    <div class="brand"><span class="logo">X</span><span>Xray Client</span></div>
    <nav class="nav" id="nav">
      <button data-view="nodes" class="on" onclick="go('nodes')">
        <span class="ico">▤</span>节点<span style="flex:1"></span><span class="n" id="nav-nodes">0</span></button>
      <button data-view="status" onclick="go('status')">
        <span class="ico">◉</span>状态</button>
      <button data-view="share" onclick="go('share')">
        <span class="ico">⇪</span>分享</button>
      <button data-view="config" onclick="go('config')">
        <span class="ico">⚙</span>配置</button>
      <button data-view="core" onclick="go('core')">
        <span class="ico">◆</span>内核</button>
    </nav>
    <div class="side-foot"><span class="ver" id="side-ver">—</span></div>
  </aside>
  <main class="main">
    <div class="topbar">
      <h1 id="view-title">节点</h1>
      <div class="chips" id="top-chips"></div>
      <span class="sp"></span>
      <span class="sub" id="stamp">加载中…</span>
      <button id="btn-theme" class="sm" onclick="themeCycle()" title="主题">◐</button>
      <button class="sm" onclick="load()">刷新</button>
      <button class="sm" onclick="location.href='/logout'" title="退出登录">退出</button>
    </div>
    <div id="msg"></div>


    <section class="view on" id="view-nodes">
<div class="card nodes-card">
  <div class="nodes-head">
    <div class="nh-l">
      <button class="pri sm" onclick="openAdd()" title="按预设 / 手动填 / 粘贴 / 扫码 / Server Pull">＋ 添加节点</button>
      <b>节点</b><span class="badge" id="side-count">0</span>
      <span class="chipbar">
        <label class="chk"><input type="checkbox" id="onlyavail" onchange="renderNodes()">仅可用</label>
      </span>
    </div>
    <div class="quickadd">
      <input id="quick-in" placeholder="把分享链接 / 订阅地址 / Xray JSON / Mihomo YAML 贴在这里，回车导入"
             onkeydown="quickKey(event)">
      <button class="pri" onclick="quickAdd(this)">导入</button>
      <button onclick="openAdd()" title="预设 / 手动 / 扫码 / Server Pull">更多方式…</button>
    </div>
    <div class="nlt">
      <input id="nq" class="nli wide" placeholder="搜索名称 / 地址 / 协议…" oninput="renderNodes()">
      <select id="ns" class="nli" onchange="renderNodes()">
        <option value="default">默认排序</option>
        <option value="name">按名称</option><option value="lat">按延迟</option>
        <option value="traffic">按流量</option><option value="proto">按协议</option>
      </select>
      <select id="nd" class="nli" onchange="setDensity(this.value)">
        <option value="table">表格</option><option value="grid">卡片</option>
        <option value="list">紧凑</option>
      </select>
      <button class="sm" onclick="batchAll(this)">全选</button>
      <button class="sm" onclick="batchTest(this)" title="未勾选时测当前分组全部节点；4 路并发">一键测速</button>
      <button class="sm" onclick="batchDelete()">删除</button>
    </div>
  </div>
    <div class="bulkbar" id="bulkbar">
    <span>已选 <b id="bulk-n">0</b> 个节点</span>
    <select id="bulk-move" class="nli" style="flex:0 0 auto" onchange="pickMoveTarget(this)">
      <option value="">移动到分组…</option>
    </select>
    <button class="sm" onclick="batchTest(this)">一键测速</button>
    <button class="sm" onclick="batchDelete()">批量删除</button>
    <button class="sm" onclick="batchClear()">取消选择</button>
  </div>
  <div class="nodes-body">
    <aside class="subs-rail">
      <input id="gq" class="nli" placeholder="筛选分组…" oninput="renderSubs()">
      <div id="subs-list"></div>
      <button class="sm wide" onclick="newGroup()">＋ 新建分组</button>
    </aside>
    <div class="nodes-main">
      <div id="node-list"></div>
      <div class="hint" id="node-count"></div>
    </div>
  </div>
  <div class="hint">「普通连接」与「Browser Dialer」只是同一节点的两种用法，切换不会修改节点本身。</div>
</div>
<div class="card"><h2>Browser Dialer（按节点自动生效）</h2>
    <div class="row"><span class="k">当前节点走哪条路</span><span class="v" id="s-dialer">—</span></div>
    <div class="row"><span class="k">Chromium 运行时</span><span class="v" id="s-chromium">—</span></div>
    <div class="row"><span class="k">浏览器连接数</span><span class="v" id="s-ws">—</span></div>
    <div class="row"><span class="k">Chromium 进程</span><span class="v" id="s-chromium-procs">—</span></div>
    <div class="row"><span class="k">浏览器</span><span class="v mono" id="s-browser">—</span></div>
    <div class="mode-pick">
      <button id="m-dialer" onclick="setMode('browser_dialer')">启动 Chromium</button>
      <button id="m-normal" onclick="setMode('normal')"
              title="会把当前节点切到普通连接（Xray 自带 TLS）并停掉 Chromium，释放约 890MB">停掉 Chromium</button>
      <button id="m-browser-install" onclick="installBrowser(this)"
              title="Browser Dialer 需要浏览器；默认不自动装（几百 MB，且 Debian 上可能是 snap 壳）">安装浏览器</button>
    </div>
    <div class="hint" id="hint-dialer"></div>
  </div>
<div class="card" id="out-card" style="display:none"><h2>输出</h2><pre id="out">—</pre></div>
    </section>

    <section class="view" id="view-status">
<div class="card"><h2>运行状态</h2>
    <div class="row"><span class="k">Xray（常驻）</span><span class="v" id="s-xray">—</span></div>
    <div class="row"><span class="k">连接模式</span><span class="v" id="s-mode">—</span></div>
    <div class="row"><span class="k">当前节点</span><span class="v" id="s-node">—</span></div>
    <div class="row"><span class="k">出口 IP</span><span class="v mono" id="s-ip">—</span></div>
    <div class="bar">
      <button class="pri" id="btn-toggle" onclick="toggleMain()">启动</button>
      <button onclick="svc('restart')">重启 Xray</button>
    </div>
    <div class="hint" id="hint-main">Xray 常驻运行；Browser Dialer 按需启用，两者互不影响。</div>
  </div>
<div class="card"><h2>运行概况</h2>
    <div class="row"><span class="k">SOCKS5 入口</span><span class="v mono" id="s-nport">—</span></div>
    <div class="row"><span class="k">HTTP 入口</span><span class="v mono" id="s-hport">—</span></div>
    <div class="row"><span class="k">代理连通</span><span class="v" id="s-proxy">—</span></div>
    <div class="row"><span class="k">DNS</span><span class="v">
        <select id="dns-mode" onchange="setDns(this.value)">
          <option value="off">不接管（系统 DNS）</option>
          <option value="standard">标准：加密 DNS</option>
          <option value="strict">严格防泄漏</option>
        </select></span></div>
    <div class="row"><span class="k">多出站</span><span class="v">
        <select id="family-mode" onchange="setFamily(this.value)">
          <option value="auto">auto：直连走 IPv4，DNS 按连通性选</option>
          <option value="v4">强制 IPv4</option>
          <option value="v6">强制 IPv6</option>
        </select>
        <select id="multi-mode" onchange="setMulti(this.value)">
          <option value="off">关：单节点（切换需重启）</option>
          <option value="on">开：全部常驻（切换不断线）</option>
        </select></span></div>
    <div class="row"><span class="k">出口 IP</span><span class="v mono" id="s-ip2">—</span></div>
    <div class="hint" id="hint-multi"></div>
    <div class="hint">端口统一在下面的「端口设置」里改，这里只做显示 ——
      之前两处都能改，容易改重。</div>
  </div>
<div class="card"><h2>代理入口</h2>
  <div class="hint" style="margin:0 0 10px">本客户端<strong>不修改系统代理配置</strong>。
    下面这些入口照常提供，需要时在客户端或 shell 里指定即可。</div>
  <div class="row"><span class="k">代理入口</span>
    <span class="v mono" id="entries">—</span></div>
  <div class="hint" id="hint-takeover"></div>
  <div class="row" style="margin-top:6px"><span class="k">旧版接管残留</span>
    <span class="v"><button id="tk-clean" onclick="cleanTakeover()">清理系统代理配置</button>
    <span class="hint" id="clean-note"></span></span></div>
</div>
    </section>

    <section class="view" id="view-share">
<div class="card"><h2>局域网分享（配置分发）</h2>
  <div class="hint" style="margin:0 0 10px">把本客户端的<strong>全部节点</strong>做成一个地址，
    局域网里的手机 / 笔记本在客户端里填这个地址就能整份拉走 ——
    换设备时不用一个一个重新导入。</div>
  <div class="row"><span class="k">分享服务</span><span class="v" id="sh-state">—</span></div>
  <div class="row"><span class="k">服务地址</span><span class="v mono" id="sh-addr">—</span></div>
  <div class="row"><span class="k">链接数量</span><span class="v" id="sh-count">—</span></div>
  <div class="row"><span class="k">分享内容</span><span class="v" id="sh-cover">—</span></div>
  <div class="row"><span class="k">代理入口（也可直接用）</span>
    <span class="v mono" id="sh-proxy">—</span></div>
  <div class="bar">
    <button class="pri" onclick="shareNew(this)">新建分享链接</button>
    <button onclick="loadShare(this)">刷新</button>
  </div>
  <div class="hint" id="sh-note"></div>

  <div style="margin-top:12px"><div class="k" style="margin-bottom:5px">已有链接</div>
    <table><thead><tr><th>链接</th><th style="width:1%">已用</th>
      <th style="width:1%">状态</th><th style="width:1%">操作</th></tr></thead>
      <tbody id="tb-share"></tbody></table></div>
  <div class="hint">停用或删除后链接立刻失效（已经拉到配置的设备不受影响，它们手里是副本）。</div>
</div>
<div class="card"><h2>分享出去的节点长什么样</h2>
  <div class="hint" style="margin:0 0 10px">下面就是那条地址返回的内容（base64 订阅，v2rayN / Shadowrocket / Clash 系都能读）。
    节点增删后自动跟着变，不用重新生成链接。</div>
  <div class="bar"><button onclick="sharePreview(this)">拉一次看看</button>
    <button onclick="copyText($('sh-preview').textContent, this)">复制</button></div>
  <pre id="sh-preview">点「拉一次看看」…</pre>
  <div class="hint" id="sh-preview-note"></div>
</div>
    </section>

    <section class="view" id="view-config">
<div class="card"><h2>端口设置</h2>
  <div class="hint" style="margin:0 0 10px">所有端口都可以改。改完会自动重新生成配置并重启对应服务。
    第一次安装时会自动挑没被占用的端口。</div>
  <table><tbody id="tb-ports"></tbody></table>
  <div class="bar" style="margin-top:10px">
    <input id="in-addr" placeholder="绑定地址（当前值见下表）" style="flex:1 1 160px">
    <button onclick="setAddr(this)">改绑定地址</button>
  </div>
  <div class="bar">
    <button onclick="portsCheck(this)">检查冲突</button>
    <button class="pri" onclick="portsFix(this)">自动重新分配</button>
  </div>
  <div class="hint">「自动重新分配」只改被别的服务占用的那些端口，不会动正常的。</div>
</div>
<div class="card"><h2>维护操作</h2>
  <div class="hint" style="margin:0 0 10px">这三件事命令行里分别是
    <code>xbd apply</code> / <code>xbd cert --missing</code> / <code>xbd export</code>，
    这里给同样的入口 —— 命令行能做的，面板上不该找不到。</div>
  <div class="bar">
    <button onclick="applyConfig(this)">重新生成配置并重启</button>
    <button onclick="certFix(this)">批量补齐证书指纹</button>
    <button onclick="doExport(this)">导出连接配置</button>
  </div>
  <div class="hint" id="ops-note">「导出」写在 <code>generated/</code> 下（Mihomo YAML / 链接 / 环境变量），
    方便直接拷走。</div>
</div>
<div class="card"><h2>网页面板（就是本页）</h2>
  <div class="hint" style="margin:0 0 10px">这是自研面板，不需要另外下载 Web UI。
    面板由 <code>xray-client</code> 旁边的独立服务提供；改端口去「端口设置」。</div>
  <div class="row"><span class="k">访问地址</span><span class="v mono" id="p-url">—</span></div>
  <div class="row"><span class="k">登录用户名</span><span class="v mono" id="p-user">—</span></div>
  <div class="row"><span class="k">登录密码</span><span class="v mono" id="p-pass">—</span>
    <button class="sm" onclick="copyText($('p-pass').textContent, this)">复制密码</button></div>
  <div class="row"><span class="k">服务状态</span><span class="v" id="p-state">—</span></div>
  <div class="bar">
    <button onclick="panelRestart(this)">重启面板服务</button>
    <button onclick="load()">刷新状态</button>
  </div>
  <div class="hint">重启期间本页会断开几秒，刷新即可回来（令牌不变）。</div>
</div>
<div class="card"><h2>连接配置（可直接复制）</h2>
  <div class="hint" style="margin:0 0 10px">在需要代理的设备上使用。所有内容按当前端口实时生成，改端口后点「刷新配置」即可。</div>
  <div class="bar">
    <button onclick="loadConn(this)">刷新配置</button>
    <button onclick="copyText(document.getElementById('conn-yaml').textContent, this)">复制 YAML</button>
    <button onclick="copyText(document.getElementById('conn-env').textContent, this)">复制环境变量</button>
  </div>

  <div style="margin-top:12px"><div class="k" style="margin-bottom:5px">Mihomo / Clash 配置</div>
    <pre id="conn-yaml">点「刷新配置」生成…</pre></div>

  <div style="margin-top:12px"><div class="k" style="margin-bottom:5px">代理链接（点右侧按钮复制）</div>
    <table><tbody id="tb-links"></tbody></table></div>

  <div style="margin-top:12px"><div class="k" style="margin-bottom:5px">环境变量（Linux / macOS）</div>
    <pre id="conn-env">—</pre></div>

  <div class="hint" id="conn-note"></div>
</div>
    </section>

    <section class="view" id="view-core">
<div class="card"><h2>Xray 内核</h2>
  <div class="row"><span class="k">已安装版本</span><span class="v mono" id="xver">—</span></div>
  <div class="bar">
    <button onclick="xrayCheck(this)">检查更新</button>
    <button class="pri" onclick="xrayUpgrade(this)">更新内核</button>
  </div>
  <div class="hint">只更新本项目自己的副本（$PREFIX/bin/xray），不碰系统 Xray。下载后会校验官方 SHA256。</div>
  <div class="bar">
    <button onclick="runSelftest(this)">运行内置自检</button>
    <button onclick="updateScripts(this)">重新应用配置</button>
  </div>
  <div class="hint">自检覆盖解析器 / 能力判定 / 配置生成（命令行等价写法: <code>xbd selftest</code>）；
    版本更新请重跑 GitHub 一键安装；这里只重新生成运行配置。</div>
  <pre id="selftest-out" style="display:none"></pre>
</div>
    </section>
  </main>


<div id="add-modal" class="modal">
 <div class="mbox">
  <div class="mhead">添加节点<button class="sm" onclick="closeAdd()">关闭</button></div>
  <div class="mbody">
   <div id="add-menu">
     <div class="mgroup">按预设添加（对齐服务端面板的建节点菜单）</div>
     <div id="preset-list" class="presets"><span class="hint">正在读取预设…</span></div>
     <div class="mgroup">手动添加</div>
     <button class="mitem" onclick="pickProto('vless')">VLESS</button>
     <button class="mitem" onclick="pickProto('vmess')">VMess</button>
     <button class="mitem" onclick="pickProto('trojan')">Trojan</button>
     <button class="mitem" onclick="pickProto('shadowsocks')">Shadowsocks</button>
     <button class="mitem" onclick="pickProto('hysteria2')">Hysteria2</button>
     <div class="mgroup">简易出站（把本机 / 局域网里别的内核当上游）</div>
     <button class="mitem" onclick="pickSimple('socks')">SOCKS5 <span class="tr">把本机/局域网里的 socks5 口当上游</span></button>
     <button class="mitem" onclick="pickSimple('http')">HTTP <span class="tr">上游只提供 HTTP 代理时用</span></button>
     <div class="mgroup">直接粘贴</div>
     <button class="mitem" onclick="pickPaste()">分享链接</button>
     <button class="mitem" onclick="pickPaste()">订阅地址</button>
     <button class="mitem" onclick="pickPaste()">Xray JSON / Mihomo YAML</button>
     <div class="mgroup">其它</div>
     <button class="mitem" onclick="pickQR()">扫码（二维码）</button>
     <button class="mitem" onclick="pickPull()">Server Pull</button>
   </div>
   <div id="add-form" style="display:none">
     <div class="mrow"><label>协议</label><span id="f-proto" class="mono"></span></div>
     <div class="hint" id="add-preset-tip" style="margin:0 0 6px"></div>
     <div class="mrow"><label>名称</label><input id="f-name" placeholder="留空自动生成"></div>
     <div class="mrow"><label>地址</label><input id="f-address" placeholder="域名或 IP（浏览器拨号要求域名）"></div>
     <div class="mrow"><label>端口</label><input id="f-port" value="443" inputmode="numeric"></div>
     <div id="f-cred"></div>
     <div class="mrow"><label>传输</label><select id="f-transport" onchange="onTransport()"></select></div>
     <div id="f-transport-fields"></div>
     <div class="mrow"><label>安全</label><select id="f-security" onchange="renderFields()">
        <option value="none">无</option><option value="tls">TLS</option><option value="reality">REALITY</option>
     </select></div>
     <div id="f-security-fields"></div>
     <div class="mrow"><label>流控</label><select id="f-flow">
        <option value="">无</option><option value="xtls-rprx-vision">xtls-rprx-vision</option>
     </select></div>
     <div class="mrow"><label>指纹</label>
       <input id="f-fingerprint" list="fp-list" placeholder="uTLS 指纹，留空=不用；列表来自内核白名单">
       <datalist id="fp-list"></datalist></div>
     <div class="mrow"><label>ECH</label>
       <input id="f-ech" placeholder="客户端 ECH 配置（服务端分享链接里的 ech=…，留空=不用）"></div>
     <div class="mfoot"><button class="sm" onclick="openAdd()">返回</button>
       <button class="pri" onclick="submitNode()">生成并导入</button></div>
   </div>
   <div id="add-simple" style="display:none">
     <div class="mrow"><label>类型</label><span id="s-proto" class="mono"></span></div>
     <div class="mrow"><label>地址</label><input id="s-host" value="127.0.0.1"
        placeholder="本机 127.0.0.1；局域网里别的设备填它的 IP"></div>
     <div class="mrow"><label>端口</label><input id="s-port" inputmode="numeric"
        placeholder="socks5 常见 1080；http 常见 7890 / 8080"></div>
     <div class="mrow"><label>用户名</label><input id="s-user" placeholder="留空 = 不认证"></div>
     <div class="mrow"><label>密码</label><input id="s-pass" placeholder="留空 = 不认证"></div>
     <div class="mrow"><label>名称</label><input id="s-name" placeholder="留空自动生成，如 SOCKS5-127.0.0.1-1080"></div>
     <div class="hint" id="s-note"></div>
     <div class="mfoot"><button class="sm" onclick="openAdd()">返回</button>
       <button class="pri" onclick="submitSimple()">添加</button></div>
   </div>
   <div id="add-paste" style="display:none">
     <div class="mgroup">把链接、订阅地址、Xray JSON 或 Mihomo YAML 整段贴进来</div>
     <textarea id="add-text" rows="7"></textarea>
     <div class="hint" id="add-sub-name-row" style="display:none">
       订阅地址请填名称，导入后它就是一个分组，可以整组管理：<br>
       <input id="add-sub-name" placeholder="例如：我的机场 / 公司专线" style="width:260px;margin-top:5px">
     </div>
     <div class="mfoot"><button class="sm" onclick="openAdd()">返回</button>
       <button class="pri" onclick="submitPaste()">导入</button></div>
   </div>
   <div id="add-qr" style="display:none">
     <div class="mgroup">从图片里识别分享链接</div>
     <input type="file" id="add-qr-file" accept="image/*">
     <div class="hint">需要系统里有 zbarimg 或 python3 的二维码库；都没有会明确告诉你，不会静默失败。</div>
     <div class="mfoot"><button class="sm" onclick="openAdd()">返回</button></div>
   </div>
   <div id="add-pull" style="display:none">
     <div class="mgroup">从 Server 拉取分享链接</div>
     <div class="mrow"><label>地址</label><input id="pull-addr" placeholder="https://…"></div>
     <div class="mrow"><label>路径</label><input id="pull-path" placeholder="/share/xxx"></div>
     <div class="mfoot"><button class="sm" onclick="openAdd()">返回</button>
       <button class="pri" onclick="submitPull()">拉取并导入</button></div>
   </div>
  </div>
 </div>
</div>

<script>
const $ = id => document.getElementById(id);

// 复制到剪贴板。面板走的是 http（非安全上下文），
// navigator.clipboard 会被浏览器禁用，所以必须回退到 execCommand。
async function copyText(text, btn){
  if (!text || text.startsWith('点「刷新')) return say('还没有内容可复制', 'err');
  let ok = false;
  try {
    if (navigator.clipboard && window.isSecureContext) {
      await navigator.clipboard.writeText(text);
      ok = true;
    }
  } catch (e) { /* 继续走回退 */ }
  if (!ok) {
    try {
      const ta = document.createElement('textarea');
      ta.value = text;
      ta.style.position = 'fixed';
      ta.style.left = '-9999px';
      ta.setAttribute('readonly', '');
      document.body.appendChild(ta);
      ta.select();
      ta.setSelectionRange(0, ta.value.length);
      ok = document.execCommand('copy');
      document.body.removeChild(ta);
    } catch (e) { ok = false; }
  }
  if (ok) {
    const old = btn ? btn.textContent : '';
    if (btn) { btn.textContent = '已复制 ✓'; setTimeout(() => btn.textContent = old, 1400); }
    say('已复制到剪贴板');
  } else {
    say('自动复制被浏览器拦了，请手动选中下面的内容复制', 'err');
  }
}
const ESC = s => String(s ?? '').replace(/[&<>"]/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));
// 属性值里的引号必须转义, 否则组名里一个 " 就能把 onclick 整段打断 ——
// 后果是页面还能开, 但点哪个组都不对。
const escAttr = s => String(s ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
let ST = {};
// 延时结果缓存在前端：测速较慢，不放进 5 秒轮询里
const LAT = {};
// 延迟是**状态**不是一列文字。原来测完就是 "123 ms" 纯文本，三十个节点
// 扫下来分不出快慢；改成带色点的 pill，沿用既有的 300/800 两档阈值
// （不另立一套标准 —— 同一份数据在两处用不同阈值是最难解释的那种不一致）。
function latText(file){
  const v = LAT[file];
  if (!v) return '<span class="lat"><span class="d"></span>未测</span>';
  if (v.loading) return '<span class="lat busy"><span class="d"></span>测试中</span>';
  if (v.bd) return `<span class="lat warn" title="${escAttr(v.msg||'需 Browser Dialer')}"><span class="d"></span>需BD</span>`;
  if (!v.ok) return `<span class="lat bad" title="${escAttr(v.msg||'失败')}"><span class="d"></span>失败</span>`;
  const ms = v.ms;
  const cls = ms < 300 ? 'ok' : ms < 800 ? 'warn' : 'bad';
  return `<span class="lat ${cls}"><span class="d"></span>${ms} ms</span>`;
}

// 只刷新一个延时单元格；批量测速时不整块 renderNodes()，否则每完成一个节点
// 都重画整个列表，节点多时比测速本身还慢。
function paintLat(file){
  const c = document.getElementById('lat-'+file);
  if (c) c.innerHTML = latText(file);
}
function setLatResult(file, j){
  if (j && j.ok){
    const m = /(\d+)\s*ms/.exec(j.message||'');
    LAT[file] = {ok:true, ms:m ? parseInt(m[1],10) : 0, echo:(j.message||'').trim()};
  } else if (/浏览器|需BD|Browser Dialer/.test((j&&j.message)||'')){
    // 不是节点坏了：BD 节点的 TLS 在 Chromium 里，临时 Xray 探测不适用。
    LAT[file] = {ok:false, bd:true, msg:((j&&j.message)||'需浏览器完成 TLS').replace(/^✗\s*/,'')};
  } else {
    LAT[file] = {ok:false, msg:(((j&&j.message)||'测速失败')).replace(/^✗\s*/,'')};
  }
  paintLat(file);
}

function dot(on, text){ return `<span class="dot ${on?'ok':'bad'}"></span>${ESC(text)}`; }
const CN = {active:'正在运行',inactive:'已停止',failed:'启动失败',activating:'正在启动',deactivating:'正在停止',unknown:'未知'};
const cn = s => CN[s] || s;
function vtag(v, kind){
  const m = {SUPPORTED:'ok',SUPPORTED_WITH_WARNING:'warn',NOT_SUPPORTED:'bad'};
  const label = kind === 'dialer'
    ? {SUPPORTED:'✓ 支持',SUPPORTED_WITH_WARNING:'⚠ 支持',NOT_SUPPORTED:'✗ 不支持'}[v]
    : {SUPPORTED:'✓ 支持',SUPPORTED_WITH_WARNING:'⚠ 支持',NOT_SUPPORTED:'✗ 不支持'}[v];
  return `<span class="tag ${m[v]||''}">${ESC(label||v||'?')}</span>`;
}
// 每节点的"浏览器"开关。
//   协议不支持 -> 置灰不可点（它本来就走 Xray 自带 TLS，开了也没用）
//   协议支持   -> 显示为"始终使用"并锁住：xhttp/websocket 出站只要浏览器在线就被
//                Xray 无条件接管，关掉不是退回 Xray TLS，而是让该节点直接不可用。
// 每节点的"浏览器"开关。
//   协议不支持（非 vless 的 ws/xhttp、或 REALITY）-> 置灰，写了也没用
//   协议支持 -> 可切换：默认（用浏览器）/ 强制用 / 强制不用（走 Xray 自带 TLS）
// 切换会重启 Xray：是否带 XRAY_BROWSER_DIALER 是进程启动时决定的，不重启不生效。
function browserToggle(n){
  const c = n.compat || {};
  const dialer = c.dialer || {};
  const overall = dialer.overall || '';
  const can = overall === 'SUPPORTED' || overall === 'SUPPORTED_WITH_WARNING';
  const mayProto = !!c.protocol_may_dialer;      // 协议层面是否可能走浏览器
  const probe = n.probe_ok;                       // true / false / undefined

  // 协议层面就不可能 -> 真置灰。写了也没用：hysteria2 会走它自己的原生 QUIC，
  // 浏览器根本不在路径上（实测过：代理能通，但那是原生 QUIC 通的）。
  if (!mayProto) {
    const why = (dialer.notes||[])[0] || '该协议不走浏览器转发（只对 vless 的 ws/xhttp 生效，且不支持 REALITY）';
    return `<span class="tag" title="${ESC(why)}">— 不需要</span>`;
  }

  // 协议可能但实测失败 -> 给个可点的「重测」。
  // 不能做成死灰：服务器那边的配置问题修好之后，用户得有办法恢复。
  if (probe === false) {
    const why = (dialer.notes||[]).join(' ') || '实测未通过';
    return `<span class="tag warn" style="cursor:pointer" title="${ESC('实测未通过：' + why + ' — 点此重新探测（服务器修好后可恢复）')}"`
         + ` onclick="reprobe('${ESC(n.file)}', this)">重测</span>`;
  }
  // 协议可能、还没测过
  if ((probe === undefined || probe === null) && !can) {
    const why = (dialer.notes||[]).join(' ') || '判定未通过';
    return `<span class="tag warn" style="cursor:pointer" title="${ESC(why + ' — 点此实测一次')}"`
         + ` onclick="reprobe('${ESC(n.file)}', this)">未实测</span>`;
  }

  // 可用：在 默认 / 浏览器 / 原生 之间切换
  const ub = n.use_browser;
  let label, cls, title;
  if (ub === false)     { label = '原生 TLS';     cls = '';    title = '已强制不用浏览器，Xray 自己完成 TLS（点一下改为默认）'; }
  else if (ub === true) { label = '浏览器';       cls = 'acc'; title = '已强制使用浏览器（点一下改为原生）'; }
  else                  { label = '浏览器(默认)'; cls = 'acc'; title = '默认：协议支持就用浏览器（点一下改为原生 TLS）'; }
  return `<span class="tag ${cls}" style="cursor:pointer" title="${ESC(title)}"`
       + ` onclick="toggleBrowser('${ESC(n.file)}', this)">${ESC(label)}</span>`;
}
// 「普通连接」与「BD 连接」两个独立按钮 —— 这是同一个节点的两种用法：
//   普通连接 = 用 Xray 自带 TLS（同时会把浏览器关掉，省下 Chromium 的显存/内存）
//   BD 连接  = 用浏览器完成 TLS（真实浏览器指纹）
// 当前节点上也各留一个**可点**的按钮，用来在两种用法之间切换 ——
// 以前当前节点什么都不显示，用户就没有入口去切换，看起来像"关不掉"。
function useButtons(n){
  const c = n.compat || {};
  const mayProto = !!c.protocol_may_dialer;      // 协议层面能否走浏览器
  const probe = n.probe_ok;                       // true / false / undefined
  const canBD = mayProto && probe !== false;      // 协议可能 + 实测没失败
  const ub = n.use_browser;
  const bdOn = canBD && ub !== false;             // 当前是否在用浏览器
  const cur = !!n.current;
  const f = ESC(n.file);

  // ★ 连接方式是**节点的属性**，不是一个"动作按钮"。
  //
  //   原来这里是并排两个按钮（普通连接 / BD 连接），用户看到的是"两个能点的
  //   东西"，而不是"这个节点现在走哪条路、还能走哪条路"。改成分段控件：
  //   当前节点高亮实际走的那一侧，非当前节点两侧都可点（点了就切过去）。
  //
  //   浏览器拨号是三内核里只有 X 有的能力，值得一个专门的控件；挤在一排
  //   按钮里既表达不了状态，也显不出它的分量。
  const normalOn = cur && !bdOn;
  const bdActive = cur && bdOn;

  let why = '';
  if (!canBD) {
    why = probe === false
      ? '实测未通过 —— 服务器修好后点「重测」可恢复'
      : (((c.dialer || {}).notes || [])[0]
         || '该协议不走浏览器转发（只对 vless 的 ws/xhttp 生效）');
  }

  let h = `<span class="seg${canBD ? '' : ' na'}">`
        + `<button data-side="normal" class="${normalOn ? 'on' : ''}" `
        +   `onclick="useNodeAs('${f}','normal', this)" `
        +   `title="用 Xray 自带 TLS（不启动 Chromium，省内存）">原生</button>`
        + `<button data-side="bd" class="${bdActive ? 'on' : ''}" `
        +   (canBD
              ? `onclick="useNodeAs('${f}','bd', this)" `
                + `title="用真实 Chromium 完成 TLS —— 真浏览器指纹，抗识别更强"`
              : `disabled title="${escAttr(why)}"`)
        +   `>浏览器</button>`
        + `</span>`;

  // 实测失败但协议支持：给「重测」而不是把用户堵死
  if (mayProto && probe === false) {
    h += ` <button class="sm" title="${escAttr('实测未通过，点此重新探测（服务器修好后可恢复）')}" `
       + `onclick="reprobe('${f}', this)">重测</button>`;
  }
  return h;
}

async function useNodeAs(file, mode, btn){
  const label = (mode === 'bd')
    ? '正在切到 BD 连接（启用浏览器）…'
    : '正在切到普通连接（关闭浏览器）…';
  await post('node_use_as', {ident:file, mode:mode}, label, btn);
}
async function reprobe(file, btn){
  await post('node_probe', {ident:file}, '正在实测浏览器路径（约 30-60 秒）…', btn);
}
async function toggleBrowser(file, btn){
  // 在 默认 -> 原生 -> 浏览器 -> 默认 之间循环
  const row = (ST.nodes||[]).find(x => x.file === file) || {};
  const cur = row.use_browser;
  const next = (cur === null || cur === undefined) ? 'off' : (cur === false ? 'on' : 'auto');
  const label = {off:'正在改为原生 TLS（重启 Xray）…', on:'正在改为浏览器 TLS（重启 Xray）…',
                 auto:'正在改为默认…'}[next];
  await post('node_browser', {ident:file, value:next}, label, btn);
}
function say(t, cls){ const m=$('msg'); m.textContent=t; m.className='on '+(cls||''); }
function clearMsg(){ $('msg').className=''; }
function out(t){ $('out-card').style.display='block'; $('out').textContent=t; }

// ================================================================
// 应用外壳：视图切换 / 顶栏状态
//
// 原来 9 个 card 从上往下堆成一条长滚动 —— 那是文章的结构，用户既看不出
// "这个应用有哪几块"，也找不到"当前在哪"。现在收成 4 个视图，侧栏常驻。
// 视图状态存 localStorage：刷新后停在原来那一屏，而不是每次都弹回节点页。
// ================================================================
const VIEWS = {nodes:'节点', status:'状态', share:'分享', config:'配置', core:'内核'};
const VIEW_KEY = 'xray-panel-view';

function go(v){
  if(!VIEWS[v]) v = 'nodes';
  document.querySelectorAll('.view').forEach(el =>
    el.classList.toggle('on', el.id === 'view-' + v));
  document.querySelectorAll('#nav button').forEach(b =>
    b.classList.toggle('on', b.dataset.view === v));
  const t = $('view-title'); if(t) t.textContent = VIEWS[v];
  renderRuntime();
  try { localStorage.setItem(VIEW_KEY, v); } catch(e){}
  renderTop();
  // 分享页的数据要现查（systemctl is-active + 端口探测），不进 5 秒轮询；
  // 切过去时拉一次就够，其余靠页面上的「刷新」。
  if(v === 'share' && typeof loadShare === 'function') loadShare();
}

// 顶栏状态条：Xray / 当前节点 / 出口 IP。
// 这些值本来在「运行状态」card 里占了一整屏第一位置 —— 但它们是**状态**，
// 属于应用级信息，应该常驻在顶栏；节点列表才是这一屏的主角。
// 运行时信息（浏览器 / 面板）—— 放在顶栏渲染里顺带更新，
// 这样 5 秒轮询会自动把它们刷新，不需要额外的定时器。
function renderRuntime(){
  const b = $('s-browser');
  if (b) {
    b.textContent = ST.browser_path
      ? (ST.browser_path + (ST.browser_ver ? '  ' + ST.browser_ver : ''))
      : '未安装（依赖浏览器拨号的节点会不可用）';
    b.style.color = ST.browser_path ? '' : 'var(--warn-text)';
  }
  const p = document.getElementById('p-url');
  if (p) p.textContent = location.origin + '/';
  const pu = $('p-user'), pp = $('p-pass');
  if (pu) pu.textContent = ST.panel_user || '—';
  if (pp) pp.textContent = ST.panel_password || '（未设置，运行 xbd panel passwd）';
  const ps = $('p-state');
  if (ps) ps.innerHTML = (ST.services && ST.services.panel && ST.services.panel.active)
    ? '<span class="dot ok"></span>运行中' : '<span class="dot idle"></span>未运行';
}

function renderTop(){
  const box = $('top-chips'); if(!box) return;
  const svc = (ST.services||{}).xray || {};
  const on = !!svc.active;
  const chromOn = ((ST.services||{}).chromium || {}).active;
  const bdInUse = !!ST.can_use_dialer && ST.use_browser !== false;
  const cur = ST.node || (ST.nodes||[]).find(n => n.current);
  const c = [];
  c.push(`<span class="chip"><span class="dot ${on?'ok':'bad'}"></span>Xray <b>${on?'运行中':'已停止'}</b></span>`);
  if(on){
    c.push(`<span class="chip">链路 <b>${ESC(ST.mode_detail || (bdInUse ? '浏览器 TLS' : 'Xray 自带 TLS'))}</b>`
         + (bdInUse ? `<span class="dot ${chromOn?'ok':'bad'}"></span>` : '') + `</span>`);
  }
  c.push(`<span class="chip">当前 <b>${cur ? ESC(cur.name) : '未选择'}</b></span>`);
  if(ST.exit_ip) c.push(`<span class="chip">出口 <b class="mono">${ESC(ST.exit_ip)}</b></span>`);
  box.innerHTML = c.join('');

  const nn = $('nav-nodes');
  if(nn) nn.textContent = (ST.nodes||[]).length;
  const sv = $('side-ver');
  if(sv) sv.textContent = ST.xray_ver ? ('Xray ' + ST.xray_ver) : '';
  const sc = $('side-count');
  if(sc && !sc.textContent) sc.textContent = (ST.nodes||[]).length;
}

let LOAD_INFLIGHT = false;
async function load(){
  // 5 秒轮询 + 后端偶尔 3-10 秒：没有单飞 guard 时会叠出多个请求，
  // 旧请求被 abort 后就把页面刷成“无法连接面板后端”。
  if (LOAD_INFLIGHT) return;
  LOAD_INFLIGHT = true;
  let tm = null;
  try{
    const ctl = new AbortController();
    tm = setTimeout(() => ctl.abort(), 60000);
    const r = await fetch('/api/state', {signal: ctl.signal, cache: 'no-store'});
    if (r.status === 401) { location.href = '/login'; return; }
    ST = await r.json();
  }catch(e){
    if (e && (e.name === 'AbortError' || /aborted/i.test(String(e.message || '')))) {
      // 浏览器/代理主动中断不是“后端没起来”；下一次轮询会重试。
      // 尤其不能在登录跳转、页面切后台时把错误红条留在屏幕上。
      say('面板后端响应较慢，正在重试…', '');
      setTimeout(load, 1500);
      return;
    }
    say('无法连接面板后端：' + (e.message || e) + '（正在重试）', 'err');
    setTimeout(load, 3000);
    return;
  }finally{
    if (tm) clearTimeout(tm);
    LOAD_INFLIGHT = false;
  }
  if (ST.error){ say('状态异常：'+ST.error,'err'); return; }

  $('stamp').textContent = '更新于 ' + ST.time;

  const svc = ST.services||{}, ports = ST.ports||{}, extra = ST.services_extra||{};
  const xrayOn = svc.xray && svc.xray.active;
  const chromOn = svc.chromium && svc.chromium.active;
  const canBD = !!ST.can_use_dialer;

  $('s-xray').innerHTML = dot(xrayOn, cn(svc.xray ? svc.xray.state : 'unknown'));
  // 状态栏要说清"这个节点实际走哪条路"，而不是笼统的 Running
  // 连接模式也要说"当前实际走哪条路"。以前只看 can_use_dialer（协议能力），
  // 于是用户主动选了「普通连接」之后，界面还在报红"需要浏览器 TLS，但 Chromium 已停" ——
  // 明明能正常用，纯属误报，看着让人以为坏了。
  // 现在优先用后端给的 mode_detail（把"在跑什么"和"走哪条路"合成一句话），
  // 拿不到时退回本地判断。
  const bdInUse = canBD && ST.use_browser !== false;
  const detail = ST.mode_detail || '';
  $('s-mode').innerHTML = !xrayOn
    ? '<span class="tag">已停止</span>'
    : (bdInUse && !chromOn
        ? '<span class="tag bad">需要浏览器 TLS，但 Chromium 已停</span>'
        : `<span class="tag ${bdInUse ? 'acc' : 'ok'}">${ESC(detail || (bdInUse ? '浏览器 TLS' : 'Xray 自带 TLS'))}</span>`);
  $('s-node').textContent = ST.node ? ST.node.name : '（未选择）';
  $('s-ip').textContent = ST.exit_ip || '—';
  if ($('s-ip2')) $('s-ip2').textContent = ST.exit_ip || '—';
  $('s-proxy').innerHTML = ST.proxy_ok ? dot(true,'正常') : dot(false,'未连通');

  const nodePath = !ST.node ? '（未选择节点）'
    : (canBD ? (chromOn ? '经浏览器（Chromium 完成 TLS）' : '需要浏览器，但 Chromium 未运行')
             : '经 Xray（自带 TLS，不需要浏览器）');
  $('s-dialer').innerHTML = !ST.node ? ESC(nodePath)
    : (canBD ? `<span class="tag ${chromOn?'acc':'bad'}">${ESC(nodePath)}</span>`
             : `<span class="tag ok">${ESC(nodePath)}</span>`);
  $('s-chromium').innerHTML = dot(chromOn, chromOn ? `正在运行 (${ST.chromium_procs||0} 进程)` : '已停止');
  $('s-ws').textContent = ST.ws_connections ?? 0;
  $('s-nport').innerHTML = `${ESC((ports.listen||'')+':'+(ports.normal||''))} ${ports.normal_up?'<span class="tag ok">监听中</span>':'<span class="tag bad">未监听</span>'}`;
  if ($('s-hport')) $('s-hport').innerHTML = `${ESC((ports.listen||'')+':'+(ports.lan_http||''))} ${ports.lan_http_up?'<span class="tag ok">监听中</span>':'<span class="tag bad">未监听</span>'}`;

  // 主按钮：跟着 Xray 状态切换
  const bt = $('btn-toggle');
  bt.textContent = xrayOn ? '停止 Xray' : '启动 Xray';
  bt.className = xrayOn ? 'danger' : 'pri';
  bt.disabled = false;

  // 运行时按钮：控制 Chromium 在不在线。
  //
  // 这里刻意**不**用"节点是否支持 BD"来禁用「停掉 Chromium」——
  // 以前那样写，当前节点一旦支持 BD 这个按钮就永远点不动，用户以为坏了（实测反馈）。
  // 现在的语义是：
  //   启动 Chromium  -> 当前节点走浏览器（等价于点「BD 连接」）
  //   停掉 Chromium  -> 先把当前节点切到普通连接（Xray 自带 TLS），再停浏览器
  // 也就是说这两个按钮和操作列的两个按钮是**同一套动作**，不会再互相矛盾。
  const nodeUsesBrowser = !!ST.can_use_dialer && ST.use_browser !== false;
  $('m-normal').className = chromOn ? '' : 'sel';
  $('m-dialer').className = chromOn ? 'sel' : '';
  $('m-dialer').disabled = !xrayOn || chromOn;
  $('m-normal').disabled = !xrayOn || !chromOn;
  if ($('s-chromium-procs')) {
    $('s-chromium-procs').textContent = chromOn
      ? `${ST.chromium_procs || 0} 个进程（约 890MB）` : '未运行';
  }
  $('hint-dialer').textContent = !ST.node
    ? '还没有节点。'
    : (nodeUsesBrowser
        ? (chromOn
            ? '当前节点由 Chromium 完成 TLS。点「停掉 Chromium」会先把它切到普通连接（Xray 自带 TLS）再关闭浏览器 —— 节点不会断，只是不再走浏览器。'
            : '⚠ 当前节点设置为走浏览器，但 Chromium 没在运行 —— 点「启动 Chromium」恢复。')
        : '当前节点走 Xray 自带 TLS，Chromium 关着即可（省约 890MB）。想改用浏览器指纹：在下面节点表点「BD 连接」。');
    // 代理入口照常展示（本客户端不再自动改系统配置）
    const pc = ST.ports_cfg || {};
    const L = pc.listen || '';
    $('entries').innerHTML =
      `本机 <span class="mono">127.0.0.1:${pc.http}</span><br>` +
      `LAN HTTP <span class="mono">${L}:${pc.lan_http}</span><br>` +
      `LAN SOCKS <span class="mono">${L}:${pc.normal}</span><br>` +
      `<span class="hint">三个入口都是全部节点通用，服务器按节点自动决定走哪条。</span>`;
    $('hint-takeover').textContent = ST.takeover_local
      ? '⚠ 检测到本机还有旧版「接管本机」留下的配置（'+ (ST.takeover_local_files||[]).join('、')
        + '）。不影响代理本身，但新开的 shell 会带着这些变量 —— 需要的话点右边清理。'
      : '本机没有旧版接管残留，系统环境干净。';

  $('xver').textContent = ST.xray_ver || '未知';

  // 端口设置表
  const PORT_ROWS = [
    ['normal',  'LAN SOCKS5（全部节点）',   pc.normal],
    ['http',    '本机 HTTP 代理（docker 等）', pc.http],
    ['lan-http','局域网 HTTP 代理（WiFi）',  pc.lan_http],
    ['channel', 'Xray↔Chromium 内部通道',   pc.channel],
    ['panel',   '面板',                     ST.panel_port || pc.panel],
    ['api',     'Xray 统计 API',            pc.api],
  ];
  // 绑定地址单独一行（只读展示 + 单独按钮改）
  if ($('in-addr')) $('in-addr').placeholder = '绑定地址（当前 ' + (pc.listen || '') + '）';
  $('tb-ports').innerHTML = PORT_ROWS.map(([k, label, val]) =>
    `<tr><td style="white-space:nowrap">${ESC(label)}</td>
      <td class="mono" style="width:90px">${ESC(val || '—')}</td>
      <td style="width:1%"><input id="pk-${k}" placeholder="新端口" inputmode="numeric" style="width:90px"></td>
      <td style="width:1%"><button class="sm" onclick="setPortOne('${k}', this)">改</button></td>
    </tr>`).join('');


  const dm = $('dns-mode');
  if (dm && ST.dns_mode) dm.value = ST.dns_mode;
  const fm = $('family-mode');
  if (fm && ST.addr_family) fm.value = ST.addr_family;
  renderSubs();
  renderNodes();
  renderRuntime();
  renderTop();
}

async function setFamily(v){
  await post('family_set', {mode: v}, '正在切换出站地址族并重启 Xray…');
}
async function setMulti(v){
  if(!confirm(v==='on'
     ? '开启多出站？所有节点会常驻一份配置，切换节点不再需要重启。\n\n代价：所有节点共享一份配置，任何一个节点构建失败，整份配置都通不过校验。'
     : '关闭多出站？回到单节点模式，切换节点需要重启 Xray（连接断 1-2 秒）。\n\n好处是出问题只有那一个节点，不影响其余。')) return;
  act('multi_set', {mode:v}, ()=>{
    toast(v==='on' ? '已开启多出站，正在重启…' : '已回到单节点，正在重启…');
    poll();
  });
}

function setDns(mode){
  // 切换 DNS 要重启 Xray 才生效 —— 这一点要说在前面, 否则用户改完看着没反应。
  if(!confirm('切换 DNS 模式会重启 Xray（约 3 秒），期间连接会断一次。继续？')){
    $('dns-mode').value = (ST.dns_mode || 'off');
    if ($('multi-mode')) {
      $('multi-mode').value = (ST.multi_mode || 'off');
      // 开关和运行配置可能不一致：面板上开着、运行配置里却没有 balancer。
      // 这种情况必须说出来，否则用户会以为"开关坏了"。
      const off = ST.multi_mode === 'on' && !ST.multi_active;
      $('hint-multi').innerHTML = off
        ? '<b style="color:var(--warn)">开关已打开但还没生效</b>，需要重启一次服务。'
        : (ST.multi_mode === 'on'
            ? '所有节点常驻一份配置，切换不需要重启。代价：所有节点共享一份配置，一个节点构建失败整份都过不了校验。'
            : '只有当前节点进配置。切换节点需要重启（连接断 1-2 秒），但出问题的只有那一个节点。');
    }
    return;
  }
  post('dns_set', {mode:mode}, '正在切换 DNS 并重启…');
}

/* ============================ 节点列表：分组 / 搜索 / 筛选 / 排序 ============================
   以前这里是一个扁平表格：所有节点平铺，行数等于节点数。三十个节点就要滚半天，
   而且看不出哪个来自哪条订阅。现在按订阅/分组折叠，密度可切，搜索/筛选/排序在前端
   做 —— 不重新请求，输一个字就出结果。

   状态存在 VIEW 里而不是散在 DOM 上：轮询会整块重画节点区，靠 DOM 属性保存
   勾选/展开状态每次都会被冲掉。 */
// 默认 list 而不是 table。
// table 把「节点 / 能力标签 / Xray / Browser Dialer / 延时 / 流量 / 操作」
// 七列并排, 节点名稍长就撑破容器, 而且每列都窄得看不清。
// list 一行一个节点, 信息竖排, 手机和窄窗口都不用横向滚动。
const VIEW = { density: 'list', open: {}, sel: new Set() };

function nodeGroups(){
  // 后端已经算好分组；拿不到时退回"全部塞进一个组"，保证列表还能显示
  if (ST.groups && ST.groups.length) return ST.groups;
  return [{key:'__all__', name:'全部节点', origin:'other', order:0, nodes: ST.nodes||[]}];
}

function trafficOf(f){
  const t = (ST.api && ST.api.traffic) || {};
  return t[f] || null;
}
function trafficText(f){
  const t = trafficOf(f); if (!t) return '—';
  const sum = (t.uplink||0) + (t.downlink||0);
  return fmtBytes(sum);
}
function fmtBytes(n){
  if (!n) return '0 B';
  const u = ['B','KB','MB','GB','TB'];
  let i = 0; while (n >= 1024 && i < u.length-1){ n /= 1024; i++; }
  return (i ? n.toFixed(1) : n) + ' ' + u[i];
}

function passFilter(n, q, f){
  const c = n.compat || {};
  if (q){
    const hay = [n.name, n.address, n.protocol, n.transport, n.file,
                 (c.tags||[]).join(' ')].join(' ').toLowerCase();
    if (!hay.includes(q)) return false;
  }
  // 左栏选中的组。放在这里而不是 renderNodes 里单独过滤, 是为了让"计数"和
  // "实际渲染出来的行数"永远一致 —— 两处各算一次, 迟早对不上, 而对不上时
  // 用户看到的是"写着 20 个, 列了 3 行"。
  if (f && f !== '__all__' && n.group_key !== f) return false;
  if (f === '__dialer__' && !c.can_use_dialer) return false;
  if (f === '__unsup__' && c.can_use_xray) return false;
  if (f === '__noprobe__' && n.probe_ok !== null && n.probe_ok !== undefined) return false;
  if ($('onlyavail') && $('onlyavail').checked && !(c.can_use_xray || c.can_use_dialer)) return false;
  return true;
}

function sortNodes(a, b, key){
  const la = LAT[a.file], lb = LAT[b.file];
  const va = (la && typeof la.ms === 'number') ? la.ms : null;
  const vb = (lb && typeof lb.ms === 'number') ? lb.ms : null;
  const ta = trafficOf(a.file), tb = trafficOf(b.file);
  const sa = ta ? ta.uplink+ta.downlink : -1, sb = tb ? tb.uplink+tb.downlink : -1;
  switch(key){
    case 'name':    return String(a.name).localeCompare(String(b.name), 'zh');
    // 延迟升序。没测过的排最后 —— 按 0 排会让"没测"看起来像"最快"。
    case 'lat':     return (va===null)-(vb===null) || ((va??1e9)-(vb??1e9));
    case 'traffic': return sb-sa;
    case 'proto':   return String(a.protocol).localeCompare(String(b.protocol)) ||
                           String(a.name).localeCompare(String(b.name), 'zh');
    default:        return 0;   // 默认保持后端顺序：当前节点排最前，其余按文件名
  }
}

/* 右边只渲染**当前选中组**的节点，不再是可折叠的树。

这是这次布局简化的核心：分组关系很浅（一层），套一层折叠树只增加两级点击
和一层状态要维护，没换来任何东西。组固定在左边，选中即看，折叠与否都不存在
"我刚才展开的那个组"这种要记住的状态。 */
function renderNodes(){
  const box = $('node-list'); if(!box) return;
  const q  = ($('nq').value || '').trim().toLowerCase();
  const sk = $('ns').value;
  const gk = SUBUI.group || '__all__';
  const all = ST.nodes || [];

  let ns = all.filter(n => passFilter(n, q, gk));
  ns = ns.slice().sort((a,b) => sk==='default' ? 0 : sortNodes(a,b,sk));

  box.className = 'view-' + VIEW.density;
  box.innerHTML = ns.length ? renderBody(ns, sk)
    : '<div class="empty">这个分组里没有匹配的节点。<br>换个关键字，或把分组切回「全部」。</div>';

  const g = groupNodesNow().find(x => x.key === gk);
  const gname = (gk === '__all__') ? '全部' : (g ? g.name : '');
  $('node-count').textContent = `${gname} · 显示 ${ns.length} / ${all.length} 个节点`
    + (VIEW.sel.size ? ` · 已选 ${VIEW.sel.size}` : '')
    + ((ST.api && ST.api.available) ? ' · API 在线（切换不重启）'
                                    : ' · API 不可用（切换会重启 Xray）');

  // 轮询重画后把已测延迟补回去，否则测速结果每次刷新都被冲掉。
  Object.keys(LAT).forEach(f => {
    const c = document.getElementById('lat-'+f);
    if (c) c.innerHTML = latText(f);
  });
  renderBulkbar();
}

function renderBody(ns, sk){
  const sel = n => `<input type="checkbox" class="sel" ${VIEW.sel.has(n.file)?'checked':''}
      onchange="toggleSel('${ESC(n.file)}', this)">`;
  // 抓手：三种密度共用同一个标记，改一处三处都在。
  // 少了它，"能不能拖"就只能靠试 —— 而用户明确要求"一眼知道这里可以拖"。
  const GRIP = `<span class="grip" title="按住拖到左侧分组" aria-hidden="true">⠿</span>`;  if (VIEW.density === 'grid'){
    return `<div class="gridwrap">` + ns.map(n => {
      const c = n.compat || {};
      return `<div class="ncard ${n.current?'cur':''}" draggable="true" ondragstart="nodeDragStart(event,'${ESC(n.file)}')" ondragend="nodeDragEnd()" >
        <div class="nm">${GRIP}${sel(n)}${n.current?'<span class="cur-dot" title="当前节点"></span>':''}
          <span>${ESC(n.name)}</span></div>
        <div class="hint mono">${ESC(n.address)}:${ESC(n.port)}</div>
        <div style="margin:6px 0">${(c.tags||[]).map(tagHtml).join('')}</div>
        <div class="tr">延迟 <span id="lat-${ESC(n.file)}">${latText(n.file)}</span> · 流量 ${trafficText(n.file)}</div>
        <div style="margin-top:7px;display:flex;gap:5px;flex-wrap:wrap">
          ${useButtons(n)}
          <span class="acts">
            <button class="sm" onclick="testLatency('${ESC(n.file)}', this)">测速</button>
            <button class="sm" onclick="checkNode('${ESC(n.file)}', this)">检查</button>
            ${n.current?'':`<button class="sm" onclick="rmNode('${ESC(n.file)}')">删除</button>`}
          </span>
        </div></div>`;
    }).join('') + `</div>`;
  }
  if (VIEW.density === 'list'){
    // 列表视图刻意做减法: 只留勾选、名称+地址、延迟、主操作。
    // Xray / Dialer 能力标记和流量统计都不在这里 —— 它们在 table 视图里有,
    // 想看细节的人可以切过去。默认视图服务于"扫一眼、切一个", 不是"查资料"。
    return `<div class="listwrap">` + ns.map(n => {
      return `<div class="nrow ${n.current?'cur':''}" draggable="true" ondragstart="nodeDragStart(event,'${ESC(n.file)}')" ondragend="nodeDragEnd()" >
        ${GRIP}${sel(n)}
        <span class="grow">${ESC(n.name)}
          <span class="dim2 mono">${ESC(n.address)}:${ESC(n.port)}</span></span>
        <span class="tr mono nowrap" id="lat-${ESC(n.file)}">${latText(n.file)}</span>
        ${useButtons(n)}
        <span class="acts">
          <button class="sm" onclick="testLatency('${ESC(n.file)}', this)">测速</button>
          <button class="sm" onclick="checkNode('${ESC(n.file)}', this)">检查</button>
          ${n.current?'':`<button class="sm" onclick="rmNode('${ESC(n.file)}')">删除</button>`}
        </span>
      </div>`;
    }).join('') + `</div>`;
  }
  return `<table><thead><tr>
      <th class="rowsel"></th><th>节点</th><th>能力标签</th><th>Xray</th>
      <th>Browser Dialer</th><th>延时</th><th>流量</th><th style="text-align:right">操作</th>
    </tr></thead><tbody>` + ns.map(n => {
    const c = n.compat || {};
    return `<tr class="${n.current?'cur':''}" draggable="true" ondragstart="nodeDragStart(event,'${ESC(n.file)}')" ondragend="nodeDragEnd()" >
      <td class="rowsel">${GRIP}${sel(n)}</td>
      <td>${n.current?'<span class="tag ok">当前</span> ':''}${ESC(n.name)}
        <div class="hint mono">${ESC(n.address)}:${ESC(n.port)}</div></td>
      <td>${(c.tags||[]).map(tagHtml).join('')}</td>
      <td>${vtag((c.xray||{}).overall,'xray')}</td>
      <td>${vtag((c.dialer||{}).overall,'dialer')}</td>
      <td class="mono nowrap" id="lat-${ESC(n.file)}">${latText(n.file)}</td>
      <td class="mono tr">${trafficText(n.file)}</td>
      <td class="nowrap" style="text-align:right">
        ${useButtons(n)}
        <button class="sm" onclick="testLatency('${ESC(n.file)}', this)">测速</button>
        <button class="sm" onclick="checkNode('${ESC(n.file)}', this)">检查</button>
        ${n.current?'':`<button class="sm" onclick="rmNode('${ESC(n.file)}')">删除</button>`}
      </td></tr>`;
  }).join('') + `</tbody></table>`;
}

function tagHtml(t){
  const cls = t.includes('不可用') ? 'bad' : (t==='Browser Dialer'||t==='Xray' ? 'acc' : '');
  return `<span class="tag ${cls}">${ESC(t)}</span>`;
}

function setDensity(d){ VIEW.density = d; renderNodes(); }
function toggleSel(file, el){ el.checked ? VIEW.sel.add(file) : VIEW.sel.delete(file); renderNodes(); }

function batchAll(btn){
  const vis = visibleFiles();
  const all = vis.every(f => VIEW.sel.has(f));
  vis.forEach(f => all ? VIEW.sel.delete(f) : VIEW.sel.add(f));
  renderNodes();
}
function visibleFiles(){
  const out = [];
  document.querySelectorAll('#node-list .sel').forEach(c => {
    const m = /toggleSel\('([^']+)'/.exec(c.getAttribute('onchange')||'');
    if (m) out.push(m[1]);
  });
  return out;
}
async function batchTest(btn){
  let files = selectedOrVisible();
  if (!files.length){
    // 首次进入页面时点击“一键测速”：节点状态可能还没拉到。这里主动
    // 等一次 load() 再取，而不是直接报“没有节点”让用户以为按钮坏了。
    say('节点还在加载，稍等…');
    try { await load(); } catch(e) { /* 下面统一报错 */ }
    files = selectedOrVisible();
  }
  if (!files.length) return say('当前分组确实没有节点；先选分组或勾选节点', 'err');
  const total = files.length;
  files.forEach(f => { LAT[f] = {loading:true}; });
  renderNodes();
  const old = btn ? btn.textContent : '';
  if (btn){ btn.disabled = true; btn.textContent = `测速 0/${total}`; }
  say(`一键测速：0/${total}（并发 4 路）…`);
  let done = 0, ok = 0, bd = 0, bad = 0;
  const queue = files.slice();
  const worker = async () => {
    while (queue.length){
      const f = queue.shift();
      const j = await actionQuiet('node_latency', {ident:f, fast:true});
      setLatResult(f, j);
      done++;
      if (j && j.ok) ok++;
      else if (LAT[f] && LAT[f].bd) bd++;
      else bad++;
      if (btn) btn.textContent = `测速 ${done}/${total}`;
      say(`一键测速：${done}/${total} · 成功 ${ok}` + (bd?` · 需BD ${bd}`:'') + (bad?` · 失败 ${bad}`:''));
    }
  };
  // 4 路并发：每个节点都要起一个临时 Xray，开太多反而抢 CPU。
  // 7 个直连节点大约两轮就能测完，BD 节点会立即返回“需BD”，不再拖住整批。
  try {
    await Promise.all(Array.from({length: Math.min(4, total)}, worker));
  } finally {
    // 即使某个请求/重画抛异常，按钮也必须恢复；否则用户看到的就是
    // “点了一次测速后按钮永远灰着、页面没反应”。
    renderNodes();
    if (btn){ btn.disabled = false; btn.textContent = old; }
  }
  const tail = (bd?`，${bd} 个由浏览器完成 TLS（需BD）`:'') + (bad?`，${bad} 个失败`:'');
  say(`测速完成：成功 ${ok}/${total}${tail}`, bad ? 'err' : 'good');
}
async function batchDelete(){
  const files = selectedOrVisible();
  if (!files.length) return say('先用勾选挑节点，或先点「全选」');
  if (!confirm(`确定删除选中的 ${files.length} 个节点？\n当前节点不会被删除。`)) return;
  let ok = 0, bad = [];
  for (const f of files){
    const cur = (ST.nodes||[]).find(n => n.file === f);
    if (cur && cur.current) continue;      // 当前节点不删, 删了代理就没出口了
    if (await postQuiet('node_remove', {ident:f})) ok++; else bad.push(f);
  }
  VIEW.sel.clear();
  await load();
  say(bad.length ? `已删除 ${ok} 个，${bad.length} 个失败` : `已删除 ${ok} 个节点`,
      bad.length ? 'err' : 'good');
}
// 批量操作条：勾选之后才出现。
// 只在需要时占位置 —— 常驻的话工具栏会变成一排按钮，反而看不出重点。
function renderBulkbar(){
  const bar = $('bulkbar'); if(!bar) return;
  const n = VIEW.sel.size;
  bar.classList.toggle('on', n > 0);
  if(!n) return;
  const bn = $('bulk-n'); if(bn) bn.textContent = n;
  const mv = $('bulk-move'); if(!mv) return;
  const keep = mv.value;
  mv.innerHTML = '<option value="">移动到分组…</option>'
    + groupNodesNow().filter(g => g.key !== 'other' || true)
        .map(g => `<option value="${escAttr(g.key)}">${ESC(g.name)}</option>`).join('');
  mv.value = keep;
}

function batchClear(){ VIEW.sel.clear(); renderNodes(); }

function selectedOrVisible(){
  if (VIEW.sel.size) return [...VIEW.sel];
  const vis = visibleFiles();
  if (vis.length) return vis;
  // 页面刚加载/轮询重画时 DOM 可能短暂为空，此时点“一键测速”会误报
  // “没有节点”（用户感受就是点了没反应）。回退到状态里的当前分组节点。
  const q = (($('nq') && $('nq').value) || '').trim().toLowerCase();
  const gk = (typeof SUBUI !== 'undefined' && SUBUI.group) ? SUBUI.group : '__all__';
  return (ST.nodes || []).filter(n => passFilter(n, q, gk)).map(n => n.file);
}

// 只禁用"被点的那个按钮"并显示进度 —— 以前是全局禁用所有按钮，
// 一旦异常或状态残留，整个面板就再也点不动了（看起来像黑掉）。
async function post(action, payload, label, btn){
  if (label) say(label);
  let oldText = '';
  if (btn) { oldText = btn.textContent; btn.disabled = true; btn.dataset.busy = '1'; }
  try{
    const r = await fetch('/api/action', {method:'POST', headers:{'Content-Type':'application/json'},
      body: JSON.stringify(Object.assign({action}, payload||{}))});
    if (r.status === 401) { location.href = '/login'; return {ok:false, message:'登录已失效'}; }
    const j = await r.json();
    say((j.ok?'✓ ':'✗ ') + (j.message||''), j.ok?'good':'err');
    return j;
  }catch(e){ say('请求失败：'+e,'err'); return {ok:false}; }
  finally{
    if (btn) { btn.disabled = false; btn.dataset.busy = ''; btn.textContent = oldText; }
    try { await load(); } catch(e) { /* 刷新失败不影响按钮恢复 */ }
  }
}

// 批量操作专用：不刷新面板状态，只回报成败。
// post() 每次调用都会 load() 整个状态，批量三十个节点就是三十次全量重拉。
async function postQuiet(action, payload){
  // 成功返回整个响应对象（调用方既能 `if (await ...)` 也能取 message），
  // 失败返回 false。返回对象而不是 true，是因为有些动作的 message 里带数据。
  try{
    const r = await fetch('/api/action', {method:'POST', headers:{'Content-Type':'application/json'},
      body: JSON.stringify(Object.assign({action}, payload||{}))});
    if (r.status === 401) { location.href = '/login'; return false; }
    const j = await r.json();
    if (!j.ok) { say(j.message || '操作失败', 'err'); return false; }
    return j;
  }catch(e){ say('请求失败：'+e, 'err'); return false; }
}
// 测速专用：不吞掉失败原因（要区分“需浏览器”和真正的失败），也不 load()
// 整个面板。批量测速时由前端并发调度，返回原始 JSON。
async function actionQuiet(action, payload){
  try{
    const r = await fetch('/api/action', {method:'POST', headers:{'Content-Type':'application/json'},
      body: JSON.stringify(Object.assign({action}, payload||{}))});
    if (r.status === 401) { location.href = '/login'; return {ok:false, message:'登录已失效'}; }
    return await r.json();
  }catch(e){ return {ok:false, message:'请求失败：'+e}; }
}

async function toggleMain(){
  const on = ST.services && ST.services.xray && ST.services.xray.active;
  await post('service', {op: on?'stop':'start'}, on?'正在停止 Xray…':'正在启动 Xray…');
}
const svc = op => post('service', {op}, '正在执行…');
async function setMode(m){
  // 「停掉 Chromium」不能只是停进程：若当前节点设置为走浏览器，停掉会让它永久挂住
  // （dialTask 没有超时）。所以先把当前节点切成普通连接，再停浏览器 —— 一步到位。
  if (m === 'normal' && ST.node) {
    return post('node_use_as', {ident: ST.node.file, mode: 'normal'},
                '正在切到普通连接并关闭浏览器…');
  }
  if (m === 'browser_dialer' && ST.node && ST.can_use_dialer) {
    return post('node_use_as', {ident: ST.node.file, mode: 'bd'},
                '正在切到 BD 连接并启动浏览器…');
  }
  return post('mode', {mode:m},
    m==='browser_dialer' ? '正在启动 Chromium（约需 15 秒）…' : '正在停掉 Chromium…');
}
const useNode = (f, btn) => post('node_use', {ident:f}, '正在切换节点…', btn);
const rmNode = f => { if(confirm('确认删除该节点？')) post('node_remove', {ident:f}); };
async function cleanTakeover(){
  if(!confirm('清理旧版「接管本机」写进系统的代理配置？\n'
         + '会处理 /etc/profile.d/proxy.sh、docker 的代理覆盖、/etc/environment。\n'
         + '不属于本客户端写的会跳过。\n\n继续？')) return;
  const el = document.getElementById('tk-clean');
  await post('takeover', {mode:'clean'}, '正在清理旧配置…', el);
}

async function xrayCheck(btn){ await post('xray_version', {}, '正在检查版本…', btn); }

async function xrayUpgrade(btn){
  if (!confirm('确认更新 Xray 内核？更新后本项目服务会重启（局域网代理会短暂中断几秒）。')) return;
  await post('xray_upgrade', {}, '正在下载并更新内核，可能需要 1-2 分钟…', btn);
}

async function setPortOne(kind, btn){
  const el = document.getElementById('pk-'+kind);
  const v = (el && el.value || '').trim();
  if (!v) return say('请先在「'+kind+'」这一行填入新端口', 'err');
  const warn = {channel:'内部通道改动会重启 Xray 与 Chromium', panel:'面板端口改动后需用新地址访问'}[kind];
  if (warn && !confirm(warn + '，确认继续？')) return;
  const j = await post('port_set', {kind, value:v}, `正在修改 ${kind} 端口…`, btn);
  if (j.ok && el) el.value = '';
}

// ---- 局域网分享（配置分发）----
// 这块本来只有命令行（xbd share）能做。面板里能看到"服务活没活、地址是什么、
// 有哪几条链接、手机拉到的到底是什么"，用户才敢把地址发给别人。
async function loadShare(btn){
  if (btn) btn.disabled = true;
  const j = await postQuiet('share_status', {});
  if (btn) btn.disabled = false;
  if (!j || !j.ok) return;
  let d; try { d = JSON.parse(j.message); } catch (e) { return; }
  const el = $('sh-state');
  if (el) el.innerHTML = d.enabled
    ? '<span class="dot ok"></span>运行中'
    : (d.active ? '<span class="dot warn"></span>服务在跑但端口没在听'
                : '<span class="dot idle"></span>已停止');
  if ($('sh-addr')) $('sh-addr').textContent = (d.host && d.port)
    ? d.host + ':' + d.port : '（还没有配置，点「新建分享链接」）';
  if ($('sh-count')) $('sh-count').textContent = d.clients + ' 条';
  if ($('sh-proxy')) $('sh-proxy').textContent = 'SOCKS5 ' + d.socks + ' · HTTP ' + d.http;
  // 覆盖：面板列几个、分享里进几个。少了就必须点名 —— "还有其他节点呢？"
  // 这个问题以前只能靠用户自己数。
  // ★ 这段必须整体算完再写 DOM：上一版先写了告警、后面那行通用的
  //   `note.textContent = …` 又把它盖掉了 —— 页面上看着一切正常。
  const cov = d.coverage || {}, miss = cov.skipped || [];
  if ($('sh-cover')) {
    $('sh-cover').innerHTML = cov.total
      ? cov.ok + ' / ' + cov.total + ' 个节点'
        + (miss.length ? ' <span class="tag bad">少 ' + miss.length + ' 个</span>' : '')
      : '—';
  }
  const note = $('sh-note');
  if (note) {
    if (miss.length) {
      note.innerHTML = '<b>有 ' + miss.length + ' 个节点没能进分享：</b>'
        + miss.map(m => ESC(m.name) + '（' + ESC(m.why) + '）').join('；')
        + ' —— 这些节点手机那边拿不到，多出站/订阅里都会少一个。';
    } else {
      note.textContent = d.enabled
        ? '只监听上面这个局域网地址，没有绑 0.0.0.0 —— 公网访问不到。'
        : '要给别人用，点「新建分享链接」把服务拉起来。';
    }
  }
  const tb = $('tb-share');
  if (tb) {
    tb.innerHTML = (d.tokens || []).map(t => `<tr>
      <td class="mono" style="word-break:break-all">${ESC(t.url || '—')}</td>
      <td class="nowrap">${t.used}${t.max_uses ? ' / ' + t.max_uses : ''}</td>
      <td class="nowrap">${t.enabled ? '<span class="tag ok">启用</span>'
                                     : '<span class="tag">已停用</span>'}</td>
      <td class="nowrap"><button class="sm" onclick="copyText('${ESC(t.url)}', this)">复制</button>
        <button class="sm" onclick="shareToggle('${ESC(t.token)}',${t.enabled ? 'false' : 'true'},this)"
          >${t.enabled ? '停用' : '启用'}</button>
        <button class="sm danger" onclick="shareRemove('${ESC(t.token)}',this)">删除</button></td>
    </tr>`).join('') || '<tr><td colspan="4" class="hint">还没有链接。点「新建分享链接」。</td></tr>';
  }
}

async function shareNew(btn){
  const j = await post('share_new', {}, '正在开启局域网分享…', btn);
  if (j.ok) { say(j.message.replace('\n', '　'), 'good'); loadShare(); }
}

async function shareToggle(token, on, btn){
  const j = await post('share_toggle', {token, enabled: on}, on ? '正在启用…' : '正在停用…', btn);
  if (j.ok) loadShare();
}

async function shareRemove(token, btn){
  if (!confirm('删除这条分享链接？已经拿到链接的设备将再也拉不到配置（它们手里的副本不受影响）。')) return;
  const j = await post('share_remove', {token}, '正在删除…', btn);
  if (j.ok) loadShare();
}

async function sharePreview(btn){
  const j = await post('share_preview', {}, '正在拉取分享内容…', btn);
  if (!j.ok) return;
  let d; try { d = JSON.parse(j.message); } catch (e) { return say('内容解析失败', 'err'); }
  $('sh-preview').textContent = d.body || '（空）';
  $('sh-preview-note').textContent = d.url + ' → ' + d.bytes + ' 字节，' + d.note;
}

// 浏览器运行时：面板只显示状态 + 给一个"装"的按钮。
// 为什么不自动装：几百 MB，而且 Debian 的 chromium 包可能是 snap 壳
// （装完也起不来）—— 用户点了才算明确同意。
function installBrowser(btn){
  if (!confirm('将用系统包管理器安装 Chromium（几百 MB）。继续？')) return;
  post('browser_install', {}, '正在安装浏览器（可能要几分钟）…', btn);
}

function panelRestart(btn){
  if (!confirm('重启面板服务？本页会断开几秒，刷新即可回来。')) return;
  post('panel_restart', {}, '正在重启面板…', btn);
}

// ---- 维护操作：命令行能做的，面板上也要能找到 ----
// 每个函数都只是转调同一个 xbd 子命令 —— 面板另写一套逻辑的话，
// "面板和命令行行为不一致"几乎必然发生。
async function applyConfig(btn){
  if (!confirm('重新生成运行配置并重启 Xray？期间连接会短暂中断（约 3 秒）。')) return;
  post('apply_config', {}, '正在生成配置并重启…', btn);
}

async function certFix(btn){
  const j = await post('cert_fix', {}, '正在补齐证书指纹…', btn);
  if (j.ok) load();
}

async function doExport(btn){
  post('export_all', {}, '正在导出到 generated/ …', btn);
}

async function runSelftest(btn){
  const j = await post('selftest', {}, '正在自检…', btn);
  const el = $('selftest-out');
  if (!el) return;
  el.style.display = '';
  el.textContent = j.message || '';
}

async function updateScripts(btn){
  if (!confirm('重新生成运行配置并重启？节点与配置目录不动。')) return;
  post('config_update', {}, '正在重新应用配置…', btn);
}

async function loadConn(btn){
  // ★ 这里**不能**用 post(): 它会把返回的 message 原样显示在页面顶部。
  //   conninfo 的 message 是整份配置的 JSON（好几百字符），于是每次打开面板
  //   —— 页面加载时就会调这个函数 —— 顶部都会顶出一大段 JSON，
  //   把真正的界面挤到下面去。用户看到的"点配置是白板、东西都在下面"
  //   有一半是它。用 postQuiet: 成功不吭声，失败才说话。
  if (btn) btn.disabled = true;
  const j = await postQuiet('conninfo', {});
  if (btn) btn.disabled = false;
  if (!j || !j.ok) return say('连接配置生成失败', 'err');
  let d;
  try { d = JSON.parse(j.message); } catch (e) { return say('配置生成失败', 'err'); }
  $('conn-yaml').textContent = d.yaml;
  $('conn-env').textContent = d.env_example;
  $('conn-note').textContent = d.local_note || '';
  $('tb-links').innerHTML = (d.links || []).map(l =>
    `<tr><td style="white-space:nowrap">${ESC(l.label)}</td>
      <td class="mono">${ESC(l.url)}</td>
      <td style="width:1%"><button class="sm" onclick="copyText('${ESC(l.url)}', this)">复制</button></td>
    </tr>`).join('');
}

async function setAddr(btn){
  const el = $('in-addr');
  const v = (el && el.value || '').trim();
  if (!v) return say('请输入绑定地址（如 127.0.0.1 或 192.0.2.178）', 'err');
  if (v === '0.0.0.0') {
    if (!confirm('0.0.0.0 会让代理对你的整个网络（含公网，若端口转发）开放。确认？')) return;
  }
  const j = await post('port_set', {kind:'addr', value:v}, '正在修改绑定地址…', btn);
  if (j.ok && el) el.value = '';
}

async function portsCheck(btn){ await post('ports_check', {}, '正在检查端口冲突…', btn); }
async function portsFix(btn){
  if (!confirm('自动重新分配被占用的端口？只改冲突的那些，正常的端口不动。')) return;
  await post('ports_fix', {}, '正在重新分配…', btn);
}

/* ============================ 添加节点 ============================
   以前只有一个粘贴框，把链接/订阅/JSON/YAML 混在一起。现在按来源分开，
   手动添加则先选协议 —— 只有选了协议才知道该问哪些字段。

   表单最后拼成分享链接交给既有解析器导入（node.py build → parse）。
   不另外写一套结构化导入：那样就多一个解析器，字段行为一旦不一致，
   用户看到的是"手动建的能用、粘贴的不能用"，那是最难查的一类问题。 */
/* ===================== 订阅栏（左） =====================
   组固定在左边，不做可嵌套的树。理由见 CSS 注释。
   手动节点进常驻的「手动」组 —— 而不是每个手动节点自己生成一组：
   那样组列表会被单节点淹没，正是 zashboard/metacubexd 都踩过的坑。 */
const SUBUI = {group:'__all__'};

function groupNodesNow(){
  return (ST.groups && ST.groups.length) ? ST.groups
       : [{key:'__all__', name:'全部', origin:'fallback', order:0, nodes:(ST.nodes||[])}];
}

function renderSubs(){
  const box = $('subs-list');
  if(!box) return;
  const q = ($('gq').value||'').trim().toLowerCase();
  const gs = groupNodesNow().filter(g => !q || g.name.toLowerCase().includes(q));
  const total = (ST.nodes||[]).length;

  // 分组行同时是：筛选入口（点击）、操作入口（⋯ 菜单）、**拖放目标**（拖节点进来）。
  // 拖放是"组与组之间"最自然的交互 —— 比"勾选 → 找菜单 → 选目标组"少三步。
  const row = (key, name, n, origin, acts, dropTip) =>
      `<div class="srow${SUBUI.group===key?' on':''}" data-key="${escAttr(key)}"`
    + ` data-origin="${escAttr(origin)}" onclick="pickGroup('${escAttr(key)}')"`
    + ` ondragover="groupDragOver(event,this)" ondragleave="groupDragLeave(event,this)"`
    + ` ondrop="groupDrop(event,'${escAttr(key)}')" title="${escAttr(dropTip || name)}">`
    + `<span class="gd"></span><span class="sn">${ESC(name)}</span>`
    + `<span class="sc">${n}</span>${acts||''}</div>`;

  let h = row('__all__', '全部', total, 'all', '', '全部节点（不能作为拖放目标）');
  h += gs.map(g => {
    const n = (g.nodes||[]).length;
    const acts = `<button class="sa" title="分组操作" onclick="event.stopPropagation();`
      + `groupMenu(event,'${escAttr(g.key)}','${escAttr(g.name)}',${n})">⋯</button>`;
    return row(g.key, g.name, n, g.origin, acts,
               g.name + ' · ' + n + ' 个节点（可把节点拖到这里）');
  }).join('');
  if(!gs.length) h += '<div class="sempty">没有匹配的分组</div>';
  box.innerHTML = h;
  const sc = $('side-count'); if(sc) sc.textContent = total;
}

// 分组操作菜单。原来是悬停才出现的 ✕，删除还不可撤销 —— 既难发现又危险。
// 改成显式的 ⋯ 菜单：重命名 / 上移 / 下移 / 删除，让用户看得见有哪些操作。
function groupMenu(ev, key, name, n){
  closeGroupMenu();
  const pop = document.createElement('div');
  pop.className = 'gpop'; pop.id = 'gpop';
  pop.innerHTML =
      `<button onclick="renameGroup('${escAttr(key)}','${escAttr(name)}')">重命名</button>`
    + `<button onclick="reorderGroup('${escAttr(key)}',-1)">上移</button>`
    + `<button onclick="reorderGroup('${escAttr(key)}',1)">下移</button>`
    + `<hr><button class="danger" onclick="delGroup('${escAttr(key)}','${escAttr(name)}',${n})">删除分组</button>`;
  document.body.appendChild(pop);
  const r = ev.target.getBoundingClientRect();
  pop.style.left = Math.min(r.left, window.innerWidth - 150) + 'px';
  pop.style.top = (r.bottom + 4) + 'px';
  // 点别处 / 按 Esc 关掉。capture 阶段监听，避免被行的 onclick 吃掉。
  setTimeout(() => {
    document.addEventListener('click', closeGroupMenu, {once:true, capture:true});
    document.addEventListener('keydown', escGroupMenu, {once:true});
  }, 0);
}
function escGroupMenu(e){ if(e.key === 'Escape') closeGroupMenu(); }
function closeGroupMenu(){
  const p = document.getElementById('gpop'); if(p) p.remove();
}

// 就地重命名：双击组名也行。改一个字不该逼用户删掉重建（那会连带删掉组内节点）。
function renameGroup(key, name){
  closeGroupMenu();
  const row = document.querySelector(`.srow[data-key="${CSS.escape(key)}"]`);
  if(!row) return;
  const sn = row.querySelector('.sn');
  const old = sn.innerHTML;
  row.classList.add('renaming');
  sn.innerHTML = `<input class="grename" value="${escAttr(name)}">`;
  const inp = sn.querySelector('input');
  inp.focus(); inp.select();
  const done = (save) => {
    const v = (inp.value||'').trim();
    row.classList.remove('renaming'); sn.innerHTML = old;
    if(!save || !v || v === name) return;
    post('group_rename', {key:key, name:v}, `正在把分组改名为「${v}」…`);
  };
  inp.onclick = e => e.stopPropagation();
  inp.onkeydown = e => {
    e.stopPropagation();
    if(e.key === 'Enter') done(true);
    if(e.key === 'Escape') done(false);
  };
  inp.onblur = () => done(true);
}

async function reorderGroup(key, delta){
  closeGroupMenu();
  await post('group_reorder', {key:key, delta:delta}, '正在调整分组顺序…');
}

// ---- 拖放：把节点拖到分组上 ----
// 拖的是"选中的那些"（有勾选时），否则是拖动的这一行本身。
let DRAG = null;
function nodeDragStart(ev, file){
  DRAG = VIEW.sel.size && VIEW.sel.has(file) ? [...VIEW.sel] : [file];
  ev.dataTransfer.effectAllowed = 'move';
  ev.dataTransfer.setData('text/plain', DRAG.join(','));
  // 一开拖就让所有分组行亮起来（CSS 里 body.dragging .srow）：
  // "能放到哪"要在拖动开始时就说清楚，而不是等鼠标压上去才反馈。
  document.body.classList.add('dragging');
}
function nodeDragEnd(){ DRAG = null; document.body.classList.remove('dragging');
  document.querySelectorAll('.srow.dragover')
  .forEach(el => el.classList.remove('dragover')); }
function groupDragOver(ev, el){
  if(!DRAG) return;                    // 不拖节点时不亮，避免误以为能放
  ev.preventDefault();
  ev.dataTransfer.dropEffect = 'move';
  el.classList.add('dragover');
}
function groupDragLeave(ev, el){ el.classList.remove('dragover'); }
function groupDrop(ev, key){
  ev.preventDefault();
  document.querySelectorAll('.srow.dragover').forEach(el => el.classList.remove('dragover'));
  const files = DRAG || String(ev.dataTransfer.getData('text/plain')||'').split(',').filter(Boolean);
  DRAG = null;
  if(!files.length || key === '__all__') return;
  moveNodesTo(files, key);
}

// 把一批节点移到分组。勾选状态在这里是**有用的**：移完就清掉，
// 否则用户会以为还没移（选择还在）。
async function moveNodesTo(files, key){
  const j = await post('node_group_set', {idents:files, key:key},
                       `正在移动 ${files.length} 个节点…`);
  if(j && j.ok) VIEW.sel.clear();
}

// 批量移动：从下拉里选目标组
function pickMoveTarget(sel){
  const k = sel.value; sel.value = '';
  if(!k) return;
  const files = selectedOrVisible();
  if(!files.length) return say('先用勾选挑节点，或先点「全选」');
  moveNodesTo(files, k);
}


function pickGroup(k){ SUBUI.group = k; renderSubs(); renderNodes(); }

// 删组是不可撤销的，所以确认框必须写清"连带删掉 N 个节点"。
// 只问一句"确定吗"的话，用户根本不知道这一下会带走多少东西。
function delGroup(key, name, n){
  if(key === '__all__') return say('「全部」不是分组，不能删除','err');
  const extra = (ST.nodes||[]).length - n;
  const tail = extra > 0 ? `，该组以外的 ${extra} 个节点会保留` : '';
  if(!confirm(`删除分组「${name}」？\n\n会同时移除它的 ${n} 个节点，此操作不可撤销。${tail}\n\n节点本身删除后无法从面板恢复。`)) return;
  post('group_delete', {key:key}, `正在删除分组「${name}」…`);
}

async function newGroup(){
  const name = (prompt('新分组名称：','')||'').trim();
  if(!name) return;
  const r = await post('group_create', {name:name}, '正在创建分组…');
  if(r.ok) { SUBUI.group = r.message || SUBUI.group; load(); }
}

const ADD = {proto:''};

function openAdd(){
  $('add-modal').classList.add('show');
  ['add-menu','add-form','add-simple','add-paste','add-qr','add-pull'].forEach(i=>$(i).style.display = (i==='add-menu')?'':'none');
}
function closeAdd(){ $('add-modal').classList.remove('show'); }

// 各协议支持哪些传输。hysteria2 是 QUIC 内建的, Xray 里没有 streamSettings,
// 所以不给传输选项 —— 让用户在传输下拉里选 tcp+quic 只会配出一个连不上的节点。
const TRANS = {
  vless:        [['tcp','TCP'],['ws','WebSocket'],['grpc','gRPC'],['xhttp','XHTTP'],['httpupgrade','HTTPUpgrade'],['kcp','mKCP']],
  vmess:        [['tcp','TCP'],['ws','WebSocket'],['grpc','gRPC'],['httpupgrade','HTTPUpgrade'],['kcp','mKCP']],
  trojan:       [['tcp','TCP'],['ws','WebSocket'],['grpc','gRPC'],['xhttp','XHTTP'],['httpupgrade','HTTPUpgrade']],
  shadowsocks:  [['tcp','TCP']],
  hysteria2:    [],
};
const NSEC = {shadowsocks:['none'], hysteria2:['none'], vless:['none','tls','reality'],
              vmess:['none','tls'], trojan:['none','tls','reality']};

// 预设与指纹白名单都由后端给（见 act_add_meta）。前端不再自己写一份
// "常见指纹" —— 内核遇到不认识的值会整份配置构建失败，两份表迟早漂移。
let ADD_META = {presets: [], fingerprints: []};

async function loadAddMeta(){
  const j = await postQuiet('add_meta', {});
  if (!j || !j.ok) return;
  try { ADD_META = JSON.parse(j.message); } catch(e){ return; }
  const box = $('preset-list');
  if (box) box.innerHTML = (ADD_META.presets || []).map(p =>
    `<button class="preset" onclick="pickPreset('${escAttr(p.id)}')" title="${escAttr(p.need || '')}">
       <b>${ESC(p.label)}</b><span>${ESC(p.sub || '')}</span></button>`).join('')
    || '<span class="hint">后端没有给出预设</span>';
  const dl = $('fp-list');
  if (dl) dl.innerHTML = (ADD_META.fingerprints || [])
    .map(v => `<option value="${escAttr(v)}"></option>`).join('');
}

// 预设入口：把协议/传输/安全层/流控/指纹/路径一次填好，只留凭据给用户填。
// 表单里能改的都能改 —— 预设是"起点"，不是"锁死的模板"。
function pickPreset(id){
  const p = (ADD_META.presets || []).find(x => x.id === id);
  if (!p) return;
  pickProto(p.proto);                      // 先把字段按协议重建
  const set = (eid, v) => { const e = $(eid); if (e && v != null) e.value = v; };
  if (p.transport) set('f-transport', p.transport);
  if (p.security)  set('f-security', p.security);
  onTransport();                            // 传输/安全变了要重建后面的字段
  set('f-flow', p.flow || '');
  set('f-method', p.method || '');
  set('f-fingerprint', p.fingerprint || '');
  set('f-path', p.path || '');
  set('f-encryption', '');
  if (p.sni === '@addr') {
    // SNI 默认等于地址：地址还没填时留空，导入时会自己回填
    const a = $('f-address');
    if (a && a.value.trim()) set('f-sni', a.value.trim());
  }
  ADD.preset = id;
  const tip = $('add-preset-tip');
  if (tip) tip.textContent = '预设「' + p.label + '」：' + (p.need || '') ;
}

function pickProto(p){
  ADD.proto = p;
  ['add-menu','add-form','add-simple','add-paste','add-qr','add-pull'].forEach(i=>$(i).style.display = (i==='add-form')?'':'none');
  $('f-proto').textContent = p;
  $('f-cred').innerHTML = (p==='vless'||p==='vmess')
    ? row('UUID', `<input id="f-uuid" placeholder="${p==='vmess'?'VMess UUID':'VLESS UUID'}">`)
      + (p==='vless' ? row('加密', `<input id="f-encryption" placeholder="留空=none；服务端开了 ML-KEM 会给一串 mlkem768x25519plus…">`) : '')
    : (p==='shadowsocks'
        ? row('加密', `<select id="f-method"><option>aes-128-gcm</option><option>aes-256-gcm</option>
             <option>chacha20-ietf-poly1305</option><option>2022-blake3-aes-128-gcm</option>
             <option>2022-blake3-aes-256-gcm</option><option>2022-blake3-chacha20-poly1305</option></select>`)
             + row('密码', '<input id="f-password">')
        : row('密码', '<input id="f-password">'));
  const tr=$('f-transport');
  tr.innerHTML = (TRANS[p]||[]).map(([v,t])=>`<option value="${v}">${t}</option>`).join('');
  tr.disabled = !(TRANS[p]||[]).length;
  const se=$('f-security');
  se.innerHTML = (NSEC[p]||['none']).map(v=>`<option value="${v}">${v.toUpperCase()}</option>`).join('');
  // flow 只在 vless + tcp + reality 下有意义, 其余时候置灰并说明为什么
  const fl=$('f-flow'); fl.value=''; fl.disabled = true;
  onTransport();
}
const row = (label, inner) => `<div class="mrow"><label>${label}</label>${inner}</div>`;

function onTransport(){
  const t = $('f-transport').value, sec = $('f-security').value;
  const fl = $('f-flow');
  const needFlow = ADD.proto==='vless' && (t==='tcp') && sec==='reality';
  fl.disabled = !needFlow;
  fl.title = needFlow ? '' : 'xtls-rprx-vision 仅适用于 VLESS + TCP + REALITY';
  if (!needFlow) fl.value='';
  renderFields();
}

function renderFields(){
  const t = $('f-transport').value, sec = $('f-security').value;
  let h = '';
  const hostPath = ['ws','xhttp','httpupgrade'].includes(t);
  if (hostPath) h += row('路径', `<input id="f-path" placeholder="/">`);
  if (t === 'xhttp') h += row('模式', `<select id="f-mode">
      <option value="">默认（auto）</option><option value="auto">auto</option>
      <option value="packet-up">packet-up</option><option value="stream-up">stream-up</option>
    </select>`);
  if (['ws','xhttp','httpupgrade','grpc'].includes(t)) h += row('Host', '<input id="f-host">');
  if (t==='grpc') h += row('服务名', '<input id="f-service_name" placeholder="GunService">');
  if (sec==='tls'||sec==='reality'){
    h += row('SNI', '<input id="f-sni" placeholder="留空则与地址相同">');
  }
  if (sec==='reality'){
    h += row('公钥', '<input id="f-reality_public_key" placeholder="REALITY public key">');
    h += row('ShortID', '<input id="f-reality_short_id" placeholder="十六进制, 可留空">');
    h += row('爬虫', '<input id="f-reality_spider_x" placeholder="spiderX, 可留空">');
  }
  $('f-transport-fields').innerHTML = h;
  $('f-security-fields').innerHTML = '';
}

// 简易出站：把本机/局域网里别的内核当上游。
// 与 M/SB 同一功能；提示里把两个最常见的坑写清楚（监听地址不是连接目标、
// 别指向本机自己的入口）。
function pickSimple(proto){
  ADD.simple = proto;
  show1('add-simple');
  const P = $('s-proto'); if (P) P.textContent = (proto === 'http' ? 'HTTP' : 'SOCKS5');
  const port = $('s-port');
  if (port) port.placeholder = proto === 'http' ? '常见 7890 / 8080' : '常见 1080';
  const note = $('s-note');
  if (note) note.textContent = '方向是"本客户端连出去"：把另一个内核的代理口当上游用。'
    + '注意 0.0.0.0 是监听地址，不能当目标；也别填本客户端自己的入口端口（会死循环）。';
}

async function submitSimple(btn){
  const v = id => { const e = $(id); return e ? e.value.trim() : ''; };
  const j = await post('node_simple', {
    proto: ADD.simple || 'socks', host: v('s-host') || '127.0.0.1',
    port: v('s-port'), username: v('s-user'), password: v('s-pass'), name: v('s-name')
  }, '正在添加简易出站…', btn);
  if (j.ok) { closeAdd(); load(); }
}

function pickPaste(){ show1('add-paste'); $('add-sub-name-row').style.display=''; }
function pickQR(){ show1('add-qr'); }
function pickPull(){ show1('add-pull'); }
function show1(id){ ['add-menu','add-form','add-simple','add-paste','add-qr','add-pull'].forEach(i=>$(i).style.display = (i===id)?'':'none'); }

function collect(){
  const v = id => { const e=$(id); return e ? e.value.trim() : ''; };
  const n = {
    name: v('f-name'), protocol: ADD.proto, address: v('f-address'),
    port: parseInt(v('f-port')||'443',10),
    transport: v('f-transport') || 'tcp',
    security: v('f-security') || 'none',
  };
  if (v('f-uuid'))    n.uuid = v('f-uuid');
  if (v('f-password')) n.password = v('f-password');
  if (v('f-method'))   n.method = v('f-method');
  if (v('f-encryption'))  n.encryption = v('f-encryption');
  if (v('f-fingerprint')) n.fingerprint = v('f-fingerprint');
  if (v('f-ech'))         n.ech = v('f-ech');
  // 这些字段以前表单里根本没有，拼链接时也就无从谈起 —— 补齐的前提是
  // 后端 build_link 也得写回去（node.py 的往返自检盯着这件事）。
  for (const k of ['sni','host','path','service_name','flow','alpn','mode',
                   'reality_public_key','reality_short_id','reality_spider_x']){
    if (v('f-'+k)) n[k] = v('f-'+k);
  }
  // Browser Dialer 官方说明：SNI == host == address，自定义项会被忽略。
  // 这里如实告诉用户，免得填完 sni 却发现"浏览器拨号连不上"。
  if (n.transport==='ws'||n.transport==='xhttp'){
    n.sni = n.sni || n.address;
    n.host = n.host || n.address;
  }
  return n;
}

async function submitNode(){
  const n = collect();
  if(!n.address) return say('请填地址','err');
  if((n.protocol==='vless'||n.protocol==='vmess') && !n.uuid)
    return say('请填 UUID','err');
  if(!['vless','vmess','trojan','shadowsocks','hysteria2'].includes(n.protocol))
    return say('该协议不支持，请换一个','err');
  const r = await fetch('/api/action', {method:'POST',
    headers:{'Content-Type':'application/json'},
    body: JSON.stringify(Object.assign({action:'build_link'}, n))});
  const j = await r.json();
  if(!j.ok) return say(j.message||'生成分享链接失败','err');
  closeAdd();
  // 链接由后端当"消息"返回（DISPATCH 是两元组约定，带不了第三个字段）
  post('import', {uri: j.message}, '正在导入并做能力检查…');
}

// 「快速添加」：节点页上常驻的一行输入框。
// 上一版把粘贴框整个搬进弹窗，结果用户找不到原来那个"添加节点的地方"了 ——
// 能导入不等于看得见能导入。这里保留一行：贴进去回车即可，其余方式在弹窗里。
function quickKey(ev){ if (ev.key === 'Enter') quickAdd(); }

async function quickAdd(btn){
  const el = $('quick-in');
  const v = (el && el.value || '').trim();
  if (!v) return say('请先粘贴内容', 'err');
  const j = await post('import', {uri: v}, '正在导入并做能力检查…', btn);
  if (j.ok && el) el.value = '';
}

async function submitPaste(){
  const v = $('add-text').value.trim();
  if(!v) return say('请先粘贴内容','err');
  const name = $('add-sub-name').value.trim();
  closeAdd();
  post('import', {uri:v, sub_name:name}, name ? '正在导入并归入分组…' : '正在导入并做能力检查…');
}

function submitPull(){
  const addr = $('pull-addr').value.trim(), p = $('pull-path').value.trim();
  if(!addr) return say('请填 Server 地址','err');
  closeAdd();
  post('import', {uri: (addr.replace(/\/+$/,'') + '/' + p.replace(/^\/+/,''))},
       '正在从 Server 拉取…');
}

// 原来这里有个 addNode()，从「添加节点」card 的 textarea 取内容。
// 那张 card 已并入工具栏的「＋ 添加节点」按钮（弹窗里本来就有粘贴入口），
// 元素不存在了，函数留着只会在将来某次调用时炸成 null.value。
async function testLatency(file, btn){
  LAT[file] = {loading:true};
  paintLat(file);
  let old = '';
  if (btn){ old = btn.textContent; btn.disabled = true; btn.textContent = '测速中…'; }
  say('正在测速（真实请求，约 3-10 秒）…');
  try {
    const j = await actionQuiet('node_latency', {ident:file});
    setLatResult(file, j);
    const needBD = !j.ok && /浏览器|需BD|Browser Dialer/.test((j&&j.message)||'');
    say(j.ok ? ('✓ ' + (j.message||'测速完成'))
             : (needBD ? '该节点由浏览器完成 TLS，已标记为需BD；请直接切换验证'
                       : (j.message||'测速失败')),
        j.ok ? 'good' : (needBD ? '' : 'err'));
  } finally {
    if (btn){ btn.disabled = false; btn.textContent = old; }
  }
}

async function checkNode(f, btn){
  const j = await post('node_check', {ident:f}, '正在检查能力…', btn);
  if (j.ok) out(j.message);
  else say((j.message||'检查失败'), 'err');
}

// 恢复上次停留的视图（默认节点），再拉数据
try { go(localStorage.getItem(VIEW_KEY) || 'nodes'); } catch(e){ go('nodes'); }
load();
loadConn();
loadAddMeta();     // 预设与指纹白名单：缺失时「添加节点」只剩手动一项
setInterval(load, 5000);
</script></body></html>
"""


# ---------------------------------------------------------------------- HTTP ----
class Handler(BaseHTTPRequestHandler):
    server_version = "XBD-Panel"
    token = ""
    username = "admin"
    password = ""
    cookie_name = "xbd_token"
    session_cookie = "xbd_session"

    def log_message(self, *a):
        pass

    def handle_one_request(self):
        try:
            BaseHTTPRequestHandler.handle_one_request(self)
        except Exception:
            import traceback
            traceback.print_exc()

    # ---------------------------------------------------------- auth ----
    def _cookies(self):
        raw = self.headers.get("Cookie", "")
        if not raw:
            return {}
        try:
            jar = SimpleCookie()
            jar.load(raw)
            return {k: m.value for k, m in jar.items()}
        except Exception:
            return {}

    def _session_ok(self):
        sid = self._cookies().get(self.session_cookie, "")
        if not sid:
            return False
        now = time.time()
        with _SESS_LOCK:
            exp = SESSIONS.get(sid)
            if not exp or exp < now:
                SESSIONS.pop(sid, None)
                return False
            # 滑动续期：每天用就一直在，七天不用才失效。
            SESSIONS[sid] = now + SESSION_TTL
        return True

    def _authed(self):
        # 什么都没配 = 老行为：不拦（首次安装/纯本机场景）。
        if not self.password and not self.token:
            return True
        if self._session_ok():
            return True
        if self.token:
            if hmac.compare_digest(self.headers.get("X-Panel-Token", ""), self.token):
                return True
            if hmac.compare_digest(self._cookies().get(self.cookie_name, ""), self.token):
                return True
            given = urllib.parse.parse_qs(
                urllib.parse.urlparse(self.path).query).get("token", [""])[0]
            if given and hmac.compare_digest(given, self.token):
                self._set_cookie = True
                return True
        return False

    def _send(self, code, body, ctype="application/json", cookies=None, headers=None):
        data = body.encode() if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype + "; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        for k, v in (headers or []):
            self.send_header(k, v)
        for c in (cookies or []):
            self.send_header("Set-Cookie", c)
        if getattr(self, "_set_cookie", False):
            self.send_header("Set-Cookie",
                             f"{self.cookie_name}={self.token}; Path=/; HttpOnly; SameSite=Strict")
            self._set_cookie = False
        self.end_headers()
        self.wfile.write(data)

    def _redirect(self, location, cookies=None):
        self._send(303, b"", "text/plain", cookies=cookies,
                   headers=[("Location", location)])

    def _deny(self):
        if urllib.parse.urlparse(self.path).path.startswith("/api/"):
            return self._send(401, json.dumps(
                {"ok": False, "message": "登录已失效，请重新登录"}, ensure_ascii=False))
        return self._send(401, login_page("请先登录"))

    def _check_login(self, user, password, ip):
        now = time.time()
        with _LOGIN_LOCK:
            rec = _LOGIN_FAILS.get(ip)
            if rec and rec[1] > now:
                return False, f"尝试次数过多，请 {int(rec[1] - now)} 秒后再试"
            if rec and rec[1] and rec[1] <= now:
                _LOGIN_FAILS.pop(ip, None)
        ok = hmac.compare_digest(str(user), str(self.username)) and \
             hmac.compare_digest(str(password), str(self.password))
        if ok:
            with _LOGIN_LOCK:
                _LOGIN_FAILS.pop(ip, None)
            return True, ""
        with _LOGIN_LOCK:
            rec = _LOGIN_FAILS.get(ip, [0, 0])
            rec[0] += 1
            if rec[0] >= LOGIN_MAX_FAILS:
                rec = [0, now + LOGIN_LOCK_SECONDS]
            _LOGIN_FAILS[ip] = rec
        return False, "用户名或密码不正确"

    def _handle_login(self):
        if not self.password:
            return self._redirect("/")
        n = int(self.headers.get("Content-Length") or 0)
        if n <= 0 or n > 8192:
            return self._send(400, login_page("请求不合法"))
        raw = self.rfile.read(n).decode("utf-8", "replace")
        ctype = (self.headers.get("Content-Type") or "").lower()
        if "application/json" in ctype:
            try:
                data = json.loads(raw or "{}")
            except ValueError:
                data = {}
        else:
            data = {k: v[0] for k, v in urllib.parse.parse_qs(raw).items()}
        user = str(data.get("username", ""))
        password = str(data.get("password", ""))
        ok, why = self._check_login(user, password, self.client_address[0])
        if not ok:
            return self._send(401, login_page(why))
        sid = secrets.token_urlsafe(32)
        with _SESS_LOCK:
            SESSIONS[sid] = time.time() + SESSION_TTL
        cookie = (f"{self.session_cookie}={sid}; Path=/; HttpOnly; "
                  f"SameSite=Strict; Max-Age={SESSION_TTL}")
        wants_json = ("application/json" in ctype
                      or "application/json" in (self.headers.get("Accept") or ""))
        if wants_json:
            return self._send(200, json.dumps({"ok": True}, ensure_ascii=False),
                              cookies=[cookie])
        return self._redirect("/", cookies=[cookie])

    def _handle_logout(self):
        sid = self._cookies().get(self.session_cookie, "")
        if sid:
            with _SESS_LOCK:
                SESSIONS.pop(sid, None)
        cookie = f"{self.session_cookie}=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0"
        wants_json = "application/json" in (self.headers.get("Accept") or "")
        if wants_json:
            return self._send(200, json.dumps({"ok": True}), cookies=[cookie])
        return self._redirect("/login", cookies=[cookie])

    # ---------------------------------------------------------- routes ----
    def do_GET(self):
        path = urllib.parse.urlparse(self.path).path or "/"
        if path == "/login":
            if self._authed():
                return self._redirect("/")
            return self._send(200, login_page(), "text/html")
        if path in ("/", "/index.html"):
            if not self._authed():
                return self._send(200, login_page(), "text/html")
            return self._send(200, PAGE, "text/html")
        if path == "/logout":
            return self._handle_logout()
        if path == "/api/state":
            if not self._authed():
                return self._deny()
            state = build_state()
            state["panel_host"] = cfg_get(os.path.join(CONF, "panel.env"), "PANEL_HOST", "")
            state["panel_port"] = cfg_get(os.path.join(CONF, "panel.env"), "PANEL_PORT", "")
            return self._send(200, json.dumps(state, ensure_ascii=False))
        return self._send(404, "<!DOCTYPE html><meta charset=utf-8><h3>404</h3>", "text/html")

    def do_POST(self):
        path = urllib.parse.urlparse(self.path).path or "/"
        if path == "/login":
            return self._handle_login()
        if path == "/logout":
            return self._handle_logout()
        if not self._authed():
            return self._deny()
        if path != "/api/action":
            return self._send(404, json.dumps({"ok": False, "message": "not found"}))
        try:
            n = int(self.headers.get("Content-Length") or 0)
            payload = json.loads(self.rfile.read(n) or b"{}")
        except (ValueError, TypeError):
            return self._send(400, json.dumps({"ok": False, "message": "bad request"}))
        action = str(payload.get("action", ""))
        fn = DISPATCH.get(action)
        if not fn:
            return self._send(200, json.dumps({"ok": False, "message": f"未知操作: {action}"}, ensure_ascii=False))
        try:
            ok, message = fn(payload)
        except Exception as exc:
            ok, message = False, f"执行异常: {exc}"
        return self._send(200, json.dumps({"ok": bool(ok), "message": message}, ensure_ascii=False))


def load_panel_env():
    env = os.path.join(CONF, "panel.env")
    return (cfg_get(env, "PANEL_HOST", BIND_HOST),
            int(cfg_get(env, "PANEL_PORT", str(BIND_PORT)) or BIND_PORT),
            cfg_get(env, "PANEL_TOKEN", ""),
            cfg_get(env, "PANEL_USER", "admin"),
            cfg_get(env, "PANEL_PASSWORD", ""))


def main():
    host, port, token, user, password = load_panel_env()
    args = sys.argv[1:]
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--host" and i + 1 < len(args):
            host = args[i + 1]; i += 2; continue
        if a == "--port" and i + 1 < len(args):
            port = int(args[i + 1]); i += 2; continue
        if a == "--token" and i + 1 < len(args):
            token = args[i + 1]; i += 2; continue
        if a == "--user" and i + 1 < len(args):
            user = args[i + 1]; i += 2; continue
        if a == "--password" and i + 1 < len(args):
            password = args[i + 1]; i += 2; continue
        i += 1
    Handler.token = token
    Handler.username = user or "admin"
    Handler.password = password
    srv = ThreadingHTTPServer((host, port), Handler)
    scope = "仅本机" if host in ("127.0.0.1", "localhost") else f"局域网可达 {host}"
    auth = "用户名密码登录" if password else ("需要令牌" if token else "未设登录（建议设置密码）")
    print(f"面板 http://{host}:{port} ({scope})，{auth}", flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
