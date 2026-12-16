#!/usr/bin/env python3
"""通用节点生成 —— 声明式描述 → Xray inbound JSON。

## 为什么要有这层

现有 9 个协议脚本各自用一段 bash heredoc 拼 inbound JSON, 每加一个
"协议 × 传输 × 加密"的组合就要复制一份。缺口就是这么攒起来的:

    Trojan+WS        缺
    gRPC+REALITY     缺
    Trojan/SS 的 CDN 档位  缺

与其再写三个一次性脚本, 这里把 inbound 的组成拆成"协议 / 传输 / 加密"
三段, 组合出来。加新组合是加一行规格, 不是加一个脚本。

## 不改现有脚本

现有 9 个协议脚本是能用的, 本层不替换它们 —— 那属于"为了统一代码而重写
能跑的东西"。本层只负责新组合, 并且输出的片段格式与现有脚本完全一致,
所以下游 (节点注册表 / 分享 / nginx / Client) 一个都不用改。
"""

import json
import os
import sys
import tempfile
import uuid as _uuid

# 传输方式 → streamSettings 片段
TRANSPORTS = {
    "tcp": {},                       # Xray 里 network:"tcp" 本身就是裸 TCP
    "raw": {},
    "ws": {"network": "ws"},
    "xhttp": {"network": "xhttp"},
    "grpc": {"network": "grpc"},
    "httpupgrade": {"network": "httpupgrade"},
}

# 加密方式 → 可用传输。
#
# ★ REALITY 的传输白名单照**内核源码**, 不照直觉 (2026-10-12 实测校正):
#
#   这里原来写的是 {"tcp","raw"}, 注释还写着"REALITY 只能跑在裸 TCP 上,
#   任何一层封装 (WS/gRPC/XHTTP) 都会破坏握手"。那是错的, 而且错的方向是
#   "挡掉合法组合":
#
#     内核 infra/conf/transport_internet.go 的报错原文:
#       "REALITY only supports RAW, XHTTP and gRPC for now."
#     并实测 `reality + xhttp` 的配置 xray run -test 通过。
#
#   官方恰恰主推 REALITY + XHTTP (最强安全层 + 官方主推传输), 把它挡掉等于
#   挡掉用户最想要的组合。conf/lib/preset.sh 的白名单也是这四个, 两边必须一致
#   (tools/check_libs.sh 有一条门禁专门盯这个漂移)。
#
#   真正非法的是 ws / httpupgrade —— 那两个不在内核白名单里, 建出来必然握手失败。
#
#   注: Vision flow 另有限制, 只在裸 TCP 上给 (见 mknode.sh)。
SECURITY_TRANSPORTS = {
    "none":   None,                  # 不限制
    "tls":    None,
    "reality": {"raw", "tcp", "xhttp", "grpc"},
}


class NodeError(ValueError):
    """规格不合法。消息直接面向用户, 不需要再包装。

    `field` 是**机器可读**的出错位置（如 "fallbacks[1].alpn" / "fallback_dest"），
    没有就是 None。适配层（kctl）要拿它填信封的 data.field —— 否则调用方只能
    从中文消息里正则猜字段名。
    """

    def __init__(self, msg, field=None):
        super().__init__(msg)
        self.field = field


# flow=xtls-rprx-vision (XTLS) 只在**裸 TCP 直接承载**时成立。
#
# ★ 这条不是推测, 是实测出来的 —— 而且是最阴的那一类:
#
#   `xray run -test` **放行** `reality + xhttp + flow=xtls-rprx-vision`
#   (它只校验 flow 这个名字合不合法), 但真跑起来立刻挂, 客户端日志:
#
#       proxy/vless/outbound: XTLS only supports TLS and REALITY directly for now.
#
#   端到端实测 (真内核 + 真 REALITY + 公网伪装目标):
#       REALITY + 裸TCP  + Vision   → 下载 http=200  ✓
#       REALITY + xHTTP  无 flow     → 下载 http=200  ✓
#       REALITY + xHTTP  + Vision   → 下载 http=000  ✗
#
#   不在这里拦住, 用户拿到的就是一个"配好了、校验通过、就是连不上"的节点。
#   内核自己也知道这条规矩, 报错原文就是 "directly" —— 中间隔了一层 HTTP
#   传输就不是"直接"了。
_XTLS_TRANSPORTS = ("raw", "tcp")


# xhttpSettings.mode 的合法值 (内核只认这四个, 别的直接拒)
#   照内核 infra/conf/xhttp 的解析逻辑, 见 _check_combo 里的说明。
_XHTTP_MODES = ("auto", "stream-up", "packet-up", "stream-one")


def _check_combo(protocol, transport, security, opts=None):
    opts = opts or {}
    allowed = SECURITY_TRANSPORTS.get(security)
    if allowed is not None and transport not in allowed:
        raise NodeError(
            f"{security} 不能与 {transport} 组合 "
            f"(只支持 {'/'.join(sorted(allowed))})。\n"
            f"  REALITY 的传输白名单照内核源码: "
            f"\"REALITY only supports RAW, XHTTP and gRPC for now.\""
        )

    # ---- flow(XTLS) 只能在裸 TCP 上 ----
    # 见 _XTLS_TRANSPORTS 处的实测记录: xray run -test 放行、真连失败,
    # 是最阴的一类"看着配好了其实连不上"。必须在生成前拦。
    flow = opts.get("flow") or ""
    if flow and flow != "none" and transport not in _XTLS_TRANSPORTS:
        raise NodeError(
            f"flow={flow} (XTLS) 只能在裸 TCP 上用, 不能配 {transport} 传输。\n"
            f"  内核原文: \"XTLS only supports TLS and REALITY directly for now.\"\n"
            f"  ⚠ xray run -test **不会**拦这个组合 —— 配置能校验通过, 真连起来立刻失败。\n"
            f"  要么去掉 flow (推荐), 要么换成 tcp/raw 传输。"
        )

    # ---- xhttp 的 mode ----
    # 内核对非法值是硬报错, 但那要等到 xray run -test 才看得到;
    # 这里提前拦, 报的是"你填错了什么"。
    mode = opts.get("xhttp_mode")
    if mode and mode not in _XHTTP_MODES:
        raise NodeError(
            f"xhttp 模式 {mode!r} 不合法, 只能是: "
            f"{' / '.join(_XHTTP_MODES)}。\n"
            f"  提醒: auto 在 **REALITY 下会退化成 stream-one (上下行合流)** —— "
            f"要上下行分离得显式选 stream-up。"
        )

    # ---- 上下行分离 (downloadSettings) ----
    if (opts.get("dl_address") or "").strip():
        # ① 内核明确禁止, 但**只在运行期**才报 —— `-test` 根本不执行这段检查
        #    (`infra/conf/transport_internet.go:439-441`), 实测 6 种组合全部
        #    "Configuration OK"。不拦就是"看着配好了、连上就断"。
        if (mode or "auto") == "stream-one":
            raise NodeError(
                "stream-one 是上下行**合流**模式, 不能配 downloadSettings。\n"
                f"  内核原文: Can not use \"downloadSettings\" in \"stream-one\" mode.\n"
                f"  ⚠ 这条检查在 xray run -test 阶段不会执行, 配置能校验通过、"
                f"真连起来立刻失败。要分离请选 stream-up 或 packet-up。"
            )
        # ② **直连**下行时端口必须与本 inbound 相同 (会话表 per-inbound)。
        #    ★ 经 CDN 的下行例外: 客户端连的是**边缘** (443), 源站仍然是
        #      同一个 inbound —— 端口不同是正常的。以前这里一刀切, 于是
        #      cdn-cdn 这种"两段都走 CDN"的组合直接建不出来。
        dport = opts.get("dl_port")
        # ★ front_reality: 下行连的是 REALITY 前置端口 (另一个监听), 它 fallback
        #   进同一个 xhttp 入站 —— 会话表仍是一份, 端口不同是正确形态。
        if dport and not opts.get("dl_cdn") and not opts.get("front_reality") \
                and int(dport) != int(opts.get("port") or 0):
            raise NodeError(
                f"下行端口 {dport} 与本节点端口 {opts.get('port')} 不一致 —— 连不上。\n"
                f"  原因: xHTTP 的会话表挂在**每个 inbound 自己**上 (hub.go:39/464), "
                f"上行 POST 建好的会话, 下行 GET 到另一个端口就找不到, 连接直接断。\n"
                f"  实测: 同一 inbound 同端口下行 http=200; 两个 inbound 下行 http=000。\n"
                f"  CDN 与直连的差别只能体现在**网络路径**上 —— 两段 nginx "
                f"都要 proxy_pass 到同一个 xray 端口。"
            )
        # ③ 服务端**钉死** mode 时也一样: 上面的判断看的是客户端选的
        #    xhttp_mode, 而服务端还能用 xhttp_server_mode 单独钉死。
        #    内核 SplitHTTPConfig.Build() 对 "stream-one + downloadSettings"
        #    是硬报错 (transport_method.go:510-513), 以前这一层没看它 ——
        #    于是"手工把片段改成 stream-one"这条最像运维操作的路径会
        #    让整个 confdir 起不来。
        if (opts.get("xhttp_server_mode") or "").strip() == "stream-one":
            raise NodeError(
                "服务端 mode=stream-one 不能与 downloadSettings 同时存在。\n"
                f"  内核原文: Can not use \"downloadSettings\" in \"stream-one\" mode.\n"
                f"  去掉 xhttp_server_mode (让服务端接受三种), 或改用 stream-up。"
            )


def _stream_settings(transport, security, opts):
    ss = dict(TRANSPORTS.get(transport, {}))
    if not ss:
        ss["network"] = transport if transport in ("tcp", "raw") else transport

    if security == "tls":
        tls = {"serverName": opts.get("sni") or opts.get("domain", "")}
        if opts.get("cert_file"):
            _cert = {
                "certificateFile": opts["cert_file"],
                "keyFile": opts["key_file"],
            }
            # TLS 入站的 OCSP stapling 加固；它不改变协议，只让
            # 客户端少一次单独的 OCSP 查询（省 RTT，也少一个隐私泄漏面）。
            if opts.get("ocsp_stapling"):
                try:
                    _cert["ocspStapling"] = int(opts["ocsp_stapling"])
                except (TypeError, ValueError):
                    pass
            tls["certificates"] = [_cert]
        # rejectUnknownSni 加固：只有 serverName 明确时才开，
        # 否则会把所有不带 SNI 的客户端拒掉。
        if opts.get("reject_unknown_sni") and tls.get("serverName"):
            tls["rejectUnknownSni"] = True
        if opts.get("tls_min_version"):
            tls["minVersion"] = str(opts["tls_min_version"])
        if opts.get("alpn"):
            tls["alpn"] = opts["alpn"]
        # 回落按 alpn 分流时由 _fallbacks 推出来的候选列表（调用方没显式给才走这里）。
        # 顺序照官方文档: 带 h2 就写 ["h2","http/1.1"]，否则只声明 http/1.1。
        elif opts.get("_fallback_alpns"):
            tls["alpn"] = (["h2", "http/1.1"]
                           if "h2" in opts["_fallback_alpns"] else ["http/1.1"])
        # hysteria2 走 QUIC, ALPN 必须是 h3。不设的话内核不报配置错,
        # 但握手一定失败 —— 客户端 TCP 连上了却等不到 QUIC 回应。这种
        # "配置全对但连不上"最难查, 所以直接补上。
        elif transport == "hysteria":
            tls["alpn"] = ["h3"]
        # ★ 这里原来有一句 `if opts.get("allow_insecure"): tls["allowInsecure"] = True`。
        #
        #   现在没有任何调用方传 allow_insecure, 所以它一直是死代码 —— 但它是
        #   一颗**哑雷**: 谁哪天给向导加个"跳过证书校验"选项接上来, 生成的配置
        #   就会**直接启动失败**, 而且报错是内核级的:
        #       The feature "allowInsecure" has been removed and migrated to
        #       "pinnedPeerCertSha256".
        #
        #   官方替代方案是证书钉扎。自签证书要连通, 唯一正确的做法是钉扎,
        #   不是跳过校验 —— 跳过校验等于把中间人攻击的门打开。
        if opts.get("pinned_cert_sha256"):
            tls["pinnedPeerCertSha256"] = opts["pinned_cert_sha256"]
        # ★ ECH 服务端公钥 (X 特有)。
        #   字段名服务端是 echServerKeys, 客户端才是 echConfigList —— 用错内核
        #   直接拒收整份配置。值由 `xray tls ech` 生成, **成对**: 一次输出的
        #   ECH config list 给客户端、ECH server keys 留服务端。
        #   注意内核**不在加载期校验这个值** (实测塞垃圾串也能过 -test), 所以
        #   面板必须自己保证它来自 xray tls ech, 不能让用户手打。
        if opts.get("ech_server_keys"):
            tls["echServerKeys"] = opts["ech_server_keys"]
        ss["security"] = "tls"
        ss["tlsSettings"] = tls

    elif security == "reality":
        # ★ 伪装目标 (dest/sni) 是 REALITY 的**一等公民**, 不能是可空的。
        #
        #   以前这里在 sni/domain 都空时写 `"target": ""` —— 而空串不是
        #   "回退到 :443", 是内核的硬错误 (infra/conf/transport_security.go:88-90):
        #       please fill in a valid value for "target"
        #   更糟的是它挂在**共享 confdir** 里 (xrayls -confdir conf/): 一个
        #   坏片段会让整个内核一个 inbound 都起不来。实测复现见审计 X-01。
        #   所以这里当场合计出目标; 三个来源都空就直接拒绝生成, 绝不落空串。
        _dest = (opts.get("dest") or "").strip()
        _sni = (opts.get("sni") or opts.get("domain") or "").strip()
        if not _dest:
            if _sni:
                _dest = f"{_sni}:443"
            else:
                raise NodeError(
                    "REALITY 需要伪装目标 (dest 或 sni/domain), 例如 www.cloudflare.com。\n"
                    "  原因: 内核把空的 realitySettings.target 当成硬错误 ——\n"
                    "        please fill in a valid value for \"target\"\n"
                    "        而片段属于**共享 confdir**, 一个坏片段会让整机的节点全部起不来。\n"
                    "  给法: opts['dest']='www.cloudflare.com:443' 或 opts['sni']='www.cloudflare.com'。\n"
                    "        菜单 13 会用 domains.sh 现场优选一个 (与菜单 7 的 Reality.sh 同一套)。"
                )
        rs = {
            "target": _dest,
            "serverNames": [_sni or _dest.rsplit(":", 1)[0]],
            "privateKey": opts["private_key"],
            "shortIds": [opts.get("short_id", "")],
        }
        if opts.get("spider_x"):
            rs["spiderX"] = opts["spider_x"]
        # ★ ML-DSA-65 后量子签名 (X 特有, sing-box 没有)。
        #   `xray mldsa65` 输出 Seed / Verify 两个值, 对应下面这两个字段
        #   (从内核二进制 JSON tag 提取并实测 -test 通过)。
        #   注意它与 VLESS 的 ML-KEM-768 encryption 是**两个独立机制**:
        #     · mldsa65*  = REALITY 握手签名的抗量子
        #     · mlkem*    = VLESS 会话密钥交换的抗量子
        #   两者可以同时上。
        if opts.get("mldsa65_seed"):
            rs["mldsa65Seed"] = opts["mldsa65_seed"]
        if opts.get("mldsa65_verify"):
            rs["mldsa65Verify"] = opts["mldsa65_verify"]
        ss["security"] = "reality"
        ss["realitySettings"] = rs

    else:
        ss["security"] = "none"

    # 传输细节
    if transport == "ws":
        ws = {}
        if opts.get("path"):
            ws["path"] = opts["path"]
        if opts.get("host"):
            ws["headers"] = {"Host": opts["host"]}
        if opts.get("early_data"):
            ws["maxEarlyData"] = int(opts["early_data"])
        if ws:
            ss["wsSettings"] = ws

    elif transport == "xhttp":
        # ★ 服务端**不写 mode**。
        #
        #   官方文档 (XHTTP: Beyond REALITY, 快速上手 + STREAM-UP/ONE 两节) 原文:
        #     「服务端：默认同时接受三种模式，若设为具体的模式就是仅接受它」
        #   也就是说 mode 是**客户端**的选择; 服务端一写就把自己限死了。
        #   以前这里默认写 "auto"、nginx 档还会被改成 "packet-up", 于是:
        #     · 服务端只认那一种;
        #     · 客户端用别的模式 (比如浏览器拨号, 它的 HTTP 版本与 mode 由浏览器
        #       决定) 一律连不上, 而服务端日志里什么都看不出来。
        #   实测 (RN+CC 三模式矩阵):
        #     服务端不写 mode + nginx 用 grpc_pass → packet-up/stream-up/stream-one 全部 204
        #     服务端写 packet-up  + nginx 用 grpc_pass → 只有 packet-up 204, 另两个 000
        #   想**故意**只接受某一种时, 显式传 xhttp_server_mode。
        xh = {}
        if opts.get("xhttp_server_mode"):
            xh["mode"] = opts["xhttp_server_mode"]
        if opts.get("path"):
            xh["path"] = opts["path"]
        if opts.get("host"):
            xh["host"] = opts["host"]
        dl = _xhttp_download_settings(transport, security, opts)
        if dl:
            # ★ downloadSettings 是 **client only** (官方文档在 extra 的示例里
            #   明确标注为 client only)。这里仍然写进片段, 但要说清楚这是**本
            #   项目的内部载体**, 不是服务端配置的一部分:
            #     · 内核侧: 入站不读它 (只有客户端的 xhttpSettings 用它);
            #     · 本项目: conf/<tag>.json 是"这个节点是什么"的唯一真相,
            #       分享元数据、客户端产物、面板展示都从它extract 出来
            #       (nodes.py 的 dl_* 优先读片段, 元数据兜底);
            #     · 它**不会**把 mode 之类带进服务端 —— 服务端的 mode 由上面
            #       那句单独控制, 两者互不影响。
            #   想彻底不要它, 传 strip_download_settings=True。
            if not opts.get("strip_download_settings"):
                xh["downloadSettings"] = dl
        ss["xhttpSettings"] = xh

    elif transport == "grpc":
        gs = {"serviceName": opts.get("grpc_service", "GunService")}
        if opts.get("multi_mode"):
            gs["multiMode"] = True
        ss["grpcSettings"] = gs

    # ---- Hysteria2 混淆 (salamander) ----
    #
    # ★ 内核 26.3.27 把混淆搬进了新的 **finalmask** 体系:
    #     streamSettings.finalmask.udp = [{type:"salamander", settings:{password:"…"}}]
    #   注意字段名是**全小写** `finalmask` (不是 finalMask) —— 大小写写错
    #   内核不报错、也不生效, 直接静默失效。
    #
    #   HysteriaConfig 里那些 congestion/up/down/udphop 是**旧字段**,
    #   内核会打一行 "move to finalmask/quicParams" 的告警后继续接受,
    #   真正的新位置是这里。
    #
    #   实测 (RN, 同一份配置只差这一个字段):
    #     无混淆                  -> http=200
    #     finalmask.salamander    -> http=200
    #   两端密码必须一致, 且**必须**一起开 —— 一端开一端不开, 握手直接失败。
    if transport == "hysteria" and opts.get("hy2_obfs_password"):
        ss.setdefault("finalmask", {})["udp"] = [{
            "type": "salamander",
            "settings": {"password": opts["hy2_obfs_password"]},
        }]

    elif transport == "httpupgrade":
        hu = {}
        if opts.get("path"):
            hu["path"] = opts["path"]
        if opts.get("host"):
            hu["host"] = opts["host"]
        if hu:
            ss["httpupgradeSettings"] = hu

    return ss


# 协议必填项 → (选项名, 界面文案)
REQUIRED = {
    "vless":       [],
    "vmess":       [],
    "trojan":      [("password", "密码")],
    "shadowsocks": [("method", "加密方式"), ("password", "密码")],
    "hysteria2":   [("password", "密码")],
    "socks":       [],
    "http":        [],
}


# Shadowsocks 2022 的密码必须是精确长度的 base64。生成时随手截断出来的长度
# 几乎一定不合法, 而内核要等到 run -test 才报错 —— 那时候用户已经填完一堆
# 参数、部署完 nginx 了。这里提前拦。
#   16 字节 → base64 24 字符 (aes-128-gcm)
#   32 字节 → base64 44 字符 (aes-256-gcm / chacha20-poly1305)
SS2022_LENGTH = {
    "2022-blake3-aes-128-gcm": 24,
    "2022-blake3-aes-256-gcm": 44,
    "2022-blake3-chacha20-poly1305": 44,
}
# 非 2022 的传统加密对密码长度没有硬性要求 (任意长度经 KDF 派生), 但要拦
# 未知的 method —— 写错了内核会当成不支持的协议, 报错难懂。
SS_LEGACY_METHODS = ("aes-128-gcm", "aes-256-gcm", "chacha20-ietf-poly1305",
                     "aes-128-cfb", "aes-192-cfb", "aes-256-cfb",
                     "chacha20-ietf", "xchacha20-ietf-poly1305",
                     "none", "plain")


def _check_ss(method, password):
    """校验 Shadowsocks 的 method 与密码是否匹配。"""
    import base64 as _b64
    if method in SS2022_LENGTH:
        need = SS2022_LENGTH[method]
        got = len(password or "")
        if got != need:
            raise NodeError(
                f"Shadowsocks 2022 的 {method} 要求 {need} 个字符的 base64 密码"
                f" (原文 16/32 字节经 base64), 当前 {got} 个。"
            )
        try:
            _b64.b64decode(password, validate=True)
        except Exception:
            raise NodeError(
                "Shadowsocks 2022 的密码必须是合法 base64 (A-Za-z0-9+/=), "
                "当前含非法字符。"
            )
    elif method not in SS_LEGACY_METHODS:
        raise NodeError(
            f"未知的 Shadowsocks 加密方式: {method}。常用: "
            f"{', '.join(list(SS2022_LENGTH)[:2])} 或 aes-256-gcm"
        )


def _check_reality(opts):
    """REALITY 密钥必须是 x25519 生成的 base64url。

    只检查"有没有"不够: 非交互场景下 read 可能把脚本自己的输入读成密钥
    (实测拿到过 `echo "  ═══ 校验 ═══"` 这种内容), 原样写进配置后内核才报
    invalid privateKey —— 而配置里躺着的是一句 shell 片段, 排查时很难看出
    根因。按形状提前拦。
    """
    import re as _re
    pat = _re.compile(r"^[A-Za-z0-9_-]{43,44}$")
    pk = opts.get("private_key") or ""
    pb = opts.get("public_key") or ""
    if not pk:
        raise NodeError("REALITY 需要私钥 (opts['private_key'])。生成: xray x25519")
    if not pat.match(pk):
        raise NodeError(
            f"REALITY 私钥格式不对: {pk[:40]!r}。x25519 私钥是 43-44 个字符的 "
            f"base64url (A-Za-z0-9_-)。生成: xray x25519"
        )
    if not pb:
        raise NodeError("REALITY 需要公钥 (opts['public_key'])。分享链接要用 —— "
                        "缺了客户端会静默丢弃这个节点, 零报错。")
    if not pat.match(pb):
        raise NodeError(f"REALITY 公钥格式不对: {pb[:40]!r}。与私钥同格式。")


def _xhttp_download_settings(transport, security, opts):
    """上下行分离 —— 下行那一套独立的目的地与 TLS/REALITY。

    内核对上/下行是分开建连接的 (`dialer.go:403-440`): 只要 `downloadSettings`
    非空, 就用**另一套** StreamConfig 重建一个 client, 连**另一个地址**。
    所以下行可以换 IP / 端口 / 证书 / REALITY 密钥 / SNI / path。

    ★ 端口必须与本 inbound 相同 —— 这不是风格问题, 是硬约束:
      会话表 `h.sessions` 是挂在**每个 inbound 自己**的 requestHandler 上的
      (`hub.go:39` / `hub.go:464`)。上行 POST 在 A 端口建会话, 下行 GET 到
      B 端口就查不到, 连接直接断。

      实测 (同一台机、同一套证书, 只改上下行是否同端口):
        同一 inbound 同端口        -> 下行 http=200  ✓
        同一 inbound 下行指死端口   -> 下行 http=000  (证明 downloadSettings 真在用)
        两个 inbound (TLS上/REALITY下) -> 下行 http=000  ✗ 会话不共享
        两个 inbound (TLS上/TLS下)     -> 下行 http=000  ✗

      所以 CDN 与直连的差别只能体现在**网络路径**上, 不能体现在端口上:
      两段 nginx 都要 proxy_pass 到**同一个** xray 端口。
    """
    addr = (opts.get("dl_address") or "").strip()
    if not addr:
        return None

    # 端口默认跟本 inbound 一样; 用户显式给了不同的, 在 _check_combo 里报。
    port = int(opts.get("dl_port") or opts.get("port") or 0)

    dl = {"address": addr, "port": port, "network": transport}

    # 下行的加密层: 默认与上行一致, 可以单独换 (最常见的用法是上行走 CDN 的
    # TLS、下行走直连的 REALITY, 或者反过来)。
    dsec = opts.get("dl_security") or security
    if dsec == "none":
        dl["security"] = "none"
    elif dsec == "reality":
        # ★ 下行 REALITY 是**服务端扮演客户端**去连出去, 所以这是一份**客户端**
        #   配置, 字段名与服务端入站那边不同: 内核要的是 `password`。
        #   原来这里写的是 `publicKey`, 于是 -test 直接:
        #       Failed to build REALITY config. > empty "password"
        #   —— 报错里只提 password, 一个字没提 publicKey, 照着报错查会绕远路。
        _rpw = (opts.get("dl_public_key") or opts.get("public_key") or "").strip()
        _rsni = (opts.get("dl_sni") or opts.get("sni") or "").strip()
        _rsid = (opts.get("dl_short_id") or opts.get("short_id") or "").strip()
        # ★ 缺凭据要**当场说清楚缺哪个**, 而不是让内核报 empty "password"。
        #   上下行分离 + 下行 REALITY 意味着要额外给一组 REALITY 参数,
        #   而这三个字段一个都不能空 (serverName 也不例外, 空的话 REALITY
        #   握手拿不到有效的 SNI)。
        _miss = [n for n, v in (("serverName", _rsni), ("password", _rpw),
                                ("shortId", _rsid)) if not v]
        if _miss:
            raise ValueError(
                "下行 REALITY 缺少参数: " + ", ".join(_miss) + "\n"
                "  原因: 下行 REALITY 是服务端扮演客户端连出去, 字段名是 "
                "password (不是 publicKey), 且三者都不能空。\n"
                "  给法 (conf/vlessxhttpecn.sh 或 preset_batch.sh):\n"
                "    dl_sni         = 伪装用的域名 (SNI, 不必解析到本机)\n"
                "    dl_public_key  = REALITY 公钥 (xray x25519 输出的 Password)\n"
                "    dl_short_id    = 短 ID (十六进制, 长度 <= 16, 偶数位)")
        dl["security"] = "reality"
        dl["realitySettings"] = {
            "serverName": _rsni,
            "fingerprint": opts.get("dl_fingerprint") or opts.get("fingerprint") or "chrome",
            "password": _rpw,
            "shortId": _rsid,
            "spiderX": opts.get("spider_x") or "/",
        }
    else:
        dl["security"] = "tls"
        dl["tlsSettings"] = {"serverName": opts.get("dl_sni") or opts.get("sni") or ""}

    # ★ 下行 path 必须与上行**完全相同**, 不是"可以不同"。
    #   实测 (RN, 真连): 把下行 path 设成另一个值, 服务端直接拒:
    #       [Info] transport/internet/splithttp: failed to validate path,
    #              request:/downlink-path-3k2/<sessionId>, config:/uplink-path-7x9/
    #   原因在源码 hub.go:461 —— 入站的请求处理器只认**顶层**
    #   xhttpSettings.path (l.config.GetNormalizedPath()), 入站那份
    #   downloadSettings 只用来建第二个 dialer, **不参与 path 校验**。
    #   所以下行请求带的路径必须与上行 path 一致, 服务端才认。
    #   于是: 服务端这里不该下发 dl_path (它会被忽略), 客户端也必须与上行一致。
    if (opts.get("dl_path") or "").strip() and \
            (opts["dl_path"].strip() != (opts.get("path") or "/").strip()):
        raise ValueError(
            "下行 path 与上行不一致 —— 这是连不上的, 内核不接受。\n"
            "  实测: 服务端只用顶层 xhttpSettings.path 校验下行请求\n"
            "        (hub.go:461), 入站的 downloadSettings.path 根本不参与。\n"
            f"  下行 {opts['dl_path']} vs 上行 {opts.get('path') or '/'}\n"
            "  上下行共用同一个 path 才对 —— 差异要体现在域名/CDN 那一侧。")
    xh = {"path": opts.get("path") or "/",
          "mode": opts.get("dl_mode") or opts.get("xhttp_mode") or "auto"}
    # ★ 绝不用 `extra`: 内核里 `extra` 非空会**整体替换**整个 xhttpSettings
    #   (`infra/conf/transport_internet.go:269-278`), 只保留 host/path/mode,
    #   其余字段静默回默认值 —— 而且 `-test` 不会报任何错。
    dl["xhttpSettings"] = xh
    return dl


# ================================================================ 回落 (fallbacks)
#
# 「不是本协议的流量转到哪」。
#
#   入站是 VLESS/Trojan + TLS 时, 内核先做 TLS 握手 —— 握手成功的**任何人都
#   连得上 TLS 层**。接下来:
#     · 报文长得像 VLESS/Trojan  → 走代理
#     · 不像 (普通浏览器、扫描器) → 转到 fallbacks.dest
#
#   所以它解决的是"**这个端口看起来必须像个真网站**"这件事: 主动探测的人
#   拿到的是一张真证书 + 一个真网站, 而不是一个连上就断的怪端口。
#
# 内核实测 (RN, v26.3.27):
#   普通 HTTPS 打 VLESS 端口  -> 拿到回落目标的网页 ("I-AM-THE-REAL-WEBSITE")
#   真 VLESS 客户端           -> http=200 (回落没影响真客户端)
#
# ★ 只在 **TLS** 上有意义:
#   · REALITY 有自己的回落 (realitySettings.target), 两套不要混;
#   · 无加密的入站连"是不是本协议"都判不了, 没有回落可言。
#
# ★ dest 收**端口数字**或 "host:port" 字符串。写数字 = 127.0.0.1:<端口>,
#   这是最常见的用法 (网站就跑在同一台机器上)。
#   xver 是 PROXY protocol 版本: 0 = 不发 (普通网站要这个),
#   1/2 = 发 v1/v2 (目标站要能解析 PROXY protocol 才行, 否则会把
#   PROXY 头当成 HTTP 请求 → 400)。
#
# ★ 2026-12-12 (R2-3): 从"一条默认回落 + 纯端口"扩成**多条**, 每条可按
#   name(SNI) / alpn / path 分流。形状与键名**钉死**在
#   handoff/design-2026-12-12/R2-CONTRACT.md §3.2, 不许自创键名:
#
#       "fallbacks": [
#         {"dest": 80},
#         {"name": "example.com", "alpn": "h2", "path": "/vl",
#          "dest": "127.0.0.1:10001", "xver": 1}
#       ]
#
#   · 数组顺序**原样**写进配置 (契约 §3.2 的硬要求)。
#     ★ 但别把它当"优先级": 内核是按 `map[name][alpn][path]` **三级精确匹配**的
#       (官方文档: "It will match the most precise child element, regardless of
#       the order of child elements"; 源码 proxy/vless/inbound/inbound.go 的 New()
#       + Process())。RN 实测 (26.11.9): 顺序换一下, 命中结果完全一样;
#       而"某组只有带 path 的条目、没有同组 path 为空的默认"会让该组其它请求
#       直接 failed to find the default "path" config 被断开 —— 见
#       _fb_warn_group_default()。
#   · 老字段 `fallback_port` / `fallback_xver` 保留, 等价于
#     [{"dest": <port>, "xver": <xver>}] 且**追加到数组末尾** (不覆盖已有的);
#     两者同时给 = 数组 + 末尾追加。
#   · 只在 **TLS** 入站上成立 (REALITY 有自己的 realitySettings.target, 两套
#     不许混用); 内核也只对 VLESS/Trojan 实现了它 —— 两条都还是硬拦。
#   · VLESS 的 decryption (ML-KEM 会话加密) 与 fallbacks 是内核级互斥:
#     这里保持"警告 + 不写 fallbacks" (见 _settings), 绝不写出一个内核会拒绝
#     整份 confdir 的组合。
_FB_KEYS = ("dest", "name", "alpn", "path", "xver")
# 内核对 alpn 的匹配值只有这两个 (匹配的是**协商结果**, 不是 inbound 的候选列表)。
# 所以回落用了 alpn 时, 入站 TLS 也必须声明它 —— 这件事由 build() 自动完成
# (见前面的 _fallback_alpns 推导), 不留给调用方踩坑。
_FB_ALPN = ("h2", "http/1.1")
# 内核窥探首包 HTTP 报文时只看前 55 字节 (fallback 不做完整 HTTP 解析):
# 更长的 path 永远匹配不上, 而内核**一句错都不报** —— 属"配了不生效", 所以警告。
_FB_PATH_PEEK = 55


def _fb_dest_value(v, field):
    """dest 归一化: 纯端口 → int (内核视为 127.0.0.1:<port>); 其余原样字符串。

    契约 §3.2 允许四种形态: 纯端口 / host:port / /unix/path / @abstract。
    """
    whynot = (f"{field} 必须是端口 (如 80)、host:port (如 127.0.0.1:10001)、"
              f"unix 路径 (/run/xray.sock) 或 abstract (@xray-fb)")
    if v is None or isinstance(v, bool):
        raise NodeError(whynot + f"; 得到 {v!r}", field=field)
    if isinstance(v, float) and v.is_integer():
        v = int(v)
    if isinstance(v, int):
        if not 1 <= v <= 65535:
            raise NodeError(f"{field} 端口必须在 1-65535: {v}", field=field)
        return v
    if not isinstance(v, str):
        raise NodeError(whynot + f"; 得到 {type(v).__name__}", field=field)
    s = v.strip()
    if not s:
        raise NodeError(whynot + "; 得到空串", field=field)
    if s.isdigit():
        port = int(s)
        if not 1 <= port <= 65535:
            raise NodeError(f"{field} 端口必须在 1-65535: {port}", field=field)
        return port
    if s[0] in ("/", "@"):
        if len(s) < 2:
            raise NodeError(f"{field} 的 unix/abstract 目标不能只有前缀: {s!r}",
                            field=field)
        return s
    host, sep, port = s.rpartition(":")
    if not sep or not host or not port.isdigit():
        raise NodeError(whynot + f"; 得到 {s!r}", field=field)
    p = int(port)
    if not 1 <= p <= 65535:
        raise NodeError(f"{field} 端口必须在 1-65535: {p}", field=field)
    return s


def _fb_entry(ent, idx):
    """校验并归一一条 fallback; 键的**输出顺序**照契约示例: name/alpn/path/dest/xver。"""
    where = "fallbacks[%d]" % idx
    if not isinstance(ent, dict):
        raise NodeError(
            f"{where} 必须是对象, 形如 {{\"dest\": 80}}; 得到 {type(ent).__name__}",
            field=where)
    unknown = [k for k in ent if k not in _FB_KEYS]
    if unknown:
        raise NodeError(
            "%s 里有未知键: %s —— 只认 %s (键名钉死, 不要自创)"
            % (where, ", ".join(str(k) for k in unknown), " / ".join(_FB_KEYS)),
            field="%s.%s" % (where, unknown[0]))
    if "dest" not in ent or ent.get("dest") in (None, ""):
        raise NodeError(
            f"{where} 缺少 dest —— 每条回落都必须给出转到哪里 "
            f"(端口 / host:port / unix 路径 / @abstract)",
            field=where + ".dest")
    item = {}
    name = ent.get("name")
    if name is not None:
        if not isinstance(name, str):
            raise NodeError(f"{where}.name 必须是字符串 (TLS SNI 匹配), 得到 "
                            f"{type(name).__name__}", field=where + ".name")
        name = name.strip()
        if any(c in name for c in " \t\r\n"):
            raise NodeError(f"{where}.name 不能含空白: {name!r}",
                            field=where + ".name")
        if name:            # 空串 = 任意 SNI (契约: 空 = 任意), 不写进配置
            item["name"] = name
    alpn = ent.get("alpn")
    if alpn is not None:
        if not isinstance(alpn, str) or alpn not in _FB_ALPN:
            raise NodeError(
                f"{where}.alpn 只收 {' / '.join(_FB_ALPN)} (匹配的是 TLS 协商结果, "
                f"不是 inbound 的候选列表); 得到 {alpn!r}。不需要按 ALPN 分流就"
                f"**整条键不写**, 空串也算错。",
                field=where + ".alpn")
        item["alpn"] = alpn
    path = ent.get("path")
    if path is not None:
        if not isinstance(path, str) or not path.startswith("/"):
            raise NodeError(f"{where}.path 必须以 / 开头: {path!r}",
                            field=where + ".path")
        item["path"] = path
        if len(path.encode("utf-8")) > _FB_PATH_PEEK:
            print("[警告] %s.path 是 %d 字节, 超过内核窥探的 %d 字节 —— "
                  "这条回落**不会命中** (fallback 不做完整 HTTP 解析), 但内核不报错。"
                  % (where, len(path.encode("utf-8")), _FB_PATH_PEEK),
                  file=sys.stderr)
    item["dest"] = _fb_dest_value(ent["dest"], where + ".dest")
    xver = ent.get("xver")
    if xver is not None:
        if isinstance(xver, bool):
            raise NodeError(f"{where}.xver 只能是 0/1/2, 得到 {xver!r}",
                            field=where + ".xver")
        try:
            xver = int(xver)
        except (TypeError, ValueError):
            raise NodeError(f"{where}.xver 只能是 0/1/2, 得到 {xver!r}",
                            field=where + ".xver")
        if xver not in (0, 1, 2):
            raise NodeError(f"{where}.xver 只能是 0/1/2, 得到 {xver}",
                            field=where + ".xver")
        item["xver"] = xver
    return item


def _fb_legacy(opts, port):
    """老字段 fallback_port / fallback_xver → 一条默认回落 (形状与旧版逐字节一致)。"""
    if not port.isdigit() and ":" not in port:
        raise NodeError(f"回落目标 {port!r} 既不是端口也不是 host:port",
                        field="fallback_dest")
    dest = _fb_dest_value(port, "fallback_dest")
    try:
        xver = int(opts.get("fallback_xver") or 0)
    except (TypeError, ValueError):
        xver = 0
    if xver not in (0, 1, 2):
        raise NodeError(f"fallback xver 只能是 0/1/2, 得到 {xver}",
                        field="fallback_xver")
    return {"dest": dest, "xver": xver}


def _fallbacks(opts, security, protocol):
    """返回 settings.fallbacks 数组 (或 None)。

    `opts["fallbacks"]` = 新形状 (数组，顺序原样落盘)；
    `opts["fallback_port"]/["fallback_xver"]` = 老形状, 等价追加到数组**末尾**。
    """
    raw = opts.get("fallbacks")
    port = str(opts.get("fallback_port") or "").strip()
    if isinstance(raw, str):
        # 便利入口: 调用方把 JSON 文本直接塞进来的情况 (kctl 的 --params 也可能
        # 收到字符串形式的 json 字段, 见契约 §4.1)。解析失败要指名, 不要静默。
        txt = raw.strip()
        if not txt:
            raw = []
        else:
            try:
                raw = json.loads(txt)
            except Exception as e:
                raise NodeError(f"fallbacks 不是合法 JSON: {e}", field="fallbacks")
    if raw is None:
        raw = []
    if not isinstance(raw, (list, tuple)):
        raise NodeError(
            "fallbacks 必须是**数组**, 形如 [{\"dest\": 80}, "
            "{\"name\": \"example.com\", \"dest\": 8080}]; 得到 %s"
            % type(raw).__name__, field="fallbacks")
    if not raw and not port:
        return None
    # ① 硬拦: 只在 TLS 入站上有意义
    if security != "tls":
        raise NodeError(
            "回落 (fallbacks) 只在 TLS 入站上有意义。\n"
            "  · REALITY 有自己的回落机制 (realitySettings.target), 不要两套混用;\n"
            "  · 无加密入站连'是不是本协议'都判不了。",
            field="fallbacks")
    # ② 硬拦: 内核只对 VLESS/Trojan 实现了 fallbacks
    if protocol not in ("vless", "trojan"):
        raise NodeError(
            f"{protocol} 不支持 fallbacks (内核只对 VLESS/Trojan 实现了它)",
            field="fallbacks")
    out = [_fb_entry(ent, i) for i, ent in enumerate(raw)]
    if port:
        out.append(_fb_legacy(opts, port))
    _fb_warn_group_default(out)
    return out or None


def _fb_warn_group_default(items):
    """内核实测语义 (RN, xray 26.11.9)：**按组匹配, 不是按数组顺序**。

    内核把 fallbacks 建成 `map[name][alpn][path]`，并按 "most precise" 挑一条
    （proxy/vless/inbound/inbound.go 的 New() 里的三段继承 + Process() 里的
    name → alpn → path 逐级回退）。这带来一条**文档没写清**的坑：

        某个 (name, alpn) 组里只要有一条带了 path，就必须**再有一条 path 为空**
        的同组回落当"组默认"；否则该组里其它 path 的请求会直接
        `failed to find the default "path" config` 被断开（实测复现，
        RN 上 curl 拿 000，debug 日志就是这句）。

    全局默认（name/alpn/path 全空）只继承到 (name="", alpn="") 这一组，
    **不会**补进 (name="example.com", alpn="http/1.1") 这种具体组。
    所以这里静态查一遍并告警 —— 这种"配置能过 -test、请求进来直接断"的
    半残状态正是本项目最难查的一类。
    """
    groups = {}
    for idx, ent in enumerate(items):
        groups.setdefault((ent.get("name", ""), ent.get("alpn", "")), []).append(
            (idx, ent.get("path", "")))
    for (name, alpn), rows in groups.items():
        if not any(p for _, p in rows):
            continue
        if any(not p for _, p in rows):
            continue
        paths = ", ".join("fallbacks[%d]" % i for i, p in rows if p)
        # 建议补法必须**可照做**：dest 取同组第一条的 dest，直接抄进 fallbacks 即可。
        sug = {"dest": items[rows[0][0]].get("dest")}
        if name:
            sug = {"name": name, **sug}
        if alpn:
            sug = {**sug, "alpn": alpn}
        print("[警告] 回落分组 (name=%r, alpn=%r) 里有带 path 的条目（%s），"
              "却没有同组 path 为空的默认回落。\n"
              "        内核是按 (name, alpn, path) 三级精确匹配的（不是按数组顺序），"
              "该组其它 path 的请求会被直接断开：\n"
              "        failed to find the default \"path\" config\n"
              "        修法: 同组再补一条不带 path 的回落，例如 %s "
              "（dest 换成你真正想落的地方）。"
              % (name, alpn, paths, json.dumps(sug, ensure_ascii=False)),
              file=sys.stderr)


def _settings(protocol, opts):
    """协议级 settings。

    ★ flow 与传输的相容性在 build() 里查 (那里才知道 transport) ——
      原来误放在这里, 于是引用了一个本函数没有的名字, 直接 NameError。
    """
    if protocol == "vless":
        client = {"id": opts.get("uuid") or str(_uuid.uuid4())}
        if opts.get("flow"):
            client["flow"] = opts["flow"]
        if opts.get("encryption"):
            out = {"clients": [client], "decryption": opts["encryption"]}
        else:
            out = {"clients": [client], "decryption": "none"}
        # ★ VLESS 会话加密 (decryption=mlkem…) 与 fallbacks **互斥**。
        #
        #   内核 infra/conf/vless.go:155-157 是硬判断:
        #       VLESS settings: "fallbacks" can not be used together with "decryption"
        #   而这两个开关在菜单上是**两个独立的"安全加固"**, 叠起来就 100% 命中
        #   (预置⑤ mlkem + 回落), 结果是整个 confdir 起不来 —— 整机节点全灭。
        #   这里按"互斥"落: 有 decryption 就不发 fallbacks, 并把被丢掉的那一半
        #   明说 (静默丢弃就是本项目最难查的那类缺陷)。
        #
        #   ★ R2-3 契约 §3.2 要求这条**不只**出现在 stderr: `create` 的调用方
        #     (kctl) 必须把同样的说明写进回执 `data.warnings`。生成器这边保持
        #     "警告 + 不写 fallbacks"（不抛错 —— 拒绝整条 create 会让调用方连
        #     节点都建不出来, 而这条互斥只需要"不写回落"）。
        fb = _fallbacks(opts, opts.get("_security") or "none", "vless")
        if fb:
            if out["decryption"] != "none":
                print("[警告] VLESS 会话加密 (decryption) 与回落 (fallbacks) 互斥 —— 已不写 fallbacks"
                      "（本次请求了 %d 条）。\n"
                      "        内核原文: VLESS settings: \"fallbacks\" can not be used together with \"decryption\"\n"
                      "        要回落就把会话加密关掉 (预置里选不带 ML-KEM 的档), 两者只能取一个。"
                      % len(fb),
                      file=sys.stderr)
            else:
                out["fallbacks"] = fb
        return out

    if protocol == "vmess":
        return {"clients": [{"id": opts.get("uuid") or str(_uuid.uuid4()),
                             "alterId": 0}]}

    if protocol == "trojan":
        out = {"clients": [{"password": opts["password"]}]}
        fb = _fallbacks(opts, opts.get("_security") or "none", "trojan")
        if fb:
            out["fallbacks"] = fb
        return out

    if protocol == "shadowsocks":
        return {"method": opts["method"], "password": opts["password"]}

    if protocol == "hysteria2":
        # Xray 的 hysteria2 inbound 用的是 protocol="hysteria" + version=2,
        # 不是 protocol="hysteria2"。写成 "hysteria2" 内核报
        # unknown config id: hysteria2 —— 它根本不认识这个名字。
        # 凭据字段也是 clients[].auth, 不是 clients[].password。
        out = {"version": 2, "clients": [{"auth": opts["password"]}]}
        # 伪装 (非代理请求的响应)。内核 infra/conf/transport_method.go 的
        # Masquerade 支持 type = ""(404) / 404 / string / file / proxy：
        #   string → content；file → dir；proxy → url。
        # 旧脚本与之前的面板都没有这一项, 所以默认不写 (内核按 404 处理);
        # 用户显式选了才落盘。类型/值不配对时生成器直接报错, 不写一个会被
        # 内核忽略或拒收的半截配置。
        _mt = str(opts.get("masquerade_type") or "").strip().lower()
        _mv = str(opts.get("masquerade_value") or "").strip()
        if _mt:
            if _mt not in ("404", "string", "file", "proxy"):
                raise ValueError(f"不支持的 masquerade type: {_mt}")
            if _mt == "404":
                if _mv:
                    raise ValueError("masquerade_type=404 不接受 masquerade_value")
                out["masquerade"] = {"type": "404"}
            else:
                if not _mv:
                    raise ValueError(f"masquerade_type={_mt} 需要 masquerade_value")
                mq = {"type": _mt}
                if _mt == "string":
                    mq["content"] = _mv
                elif _mt == "file":
                    mq["dir"] = _mv
                else:
                    mq["url"] = _mv
                out["masquerade"] = mq
        return out

    if protocol in ("socks", "http"):
        # ★ `auth:"password"` 只把 AuthType 设成 PASSWORD, 真正可用的凭据来自
        #   `accounts:[{user,pass}]` (内核 infra/conf/socks.go:30-59 与
        #   http.go:24-48 —— 两边都是 accounts/users + user/pass;
        #   **HTTP 没有 auth 这个"认证方式"字段**, socks 才有)。
        #   以前这里只写 auth, 于是预置路径建出来的 SOCKS5/HTTP 节点
        #   **认证表是空的** —— 谁认证都失败, 而 `-test` 完全放行
        #   (没账号不是配置错误)。菜单 3 的 conf/sock5.sh 与菜单 4 的
        #   conf/http.sh 才是正确形状, 三条路必须一致:
        #       socks → {"auth":"password","accounts":[{"user","pass"}]}
        #       http  → {"accounts":[{"user","pass"}]}   (没有 auth)
        #   ★ 认证表按**凭据是否存在**决定, 不再看 auth 这个位: http 侧
        #     内核根本不读 auth, 把"要不要写 accounts"挂在它上面, 换个调用方
        #     少传一个 auth 就会静默丢掉用户填的账号密码。
        out = {}
        if protocol == "socks":
            out["auth"] = opts.get("auth", "noauth")
        _u = (opts.get("username") or "").strip()
        _need_pw = (opts.get("auth") == "password") or \
                   (protocol == "http" and bool(_u))
        if _need_pw and _u:
            out["accounts"] = [{"user": _u, "pass": opts.get("password") or ""}]
        elif _need_pw:
            print("[警告] 这条 %s 节点要认证, 但没给用户名 —— "
                  "认证表为空, 客户端一律连不上。" % protocol, file=sys.stderr)
        return out

    raise NodeError(f"未知协议: {protocol}")


def build(protocol, transport, security, opts=None):
    """按规格生成 inbound dict。

    返回 {"inbounds": [ ... ]}, 可直接写成片段文件。
    """
    opts = dict(opts or {})
    # listen 与 tag 可以有默认值, port 不行 —— 默认 443 会让"忘了填端口"
    # 悄悄绑到 443, 而 443 通常已经被 nginx 或别的节点占着, 于是报出的
    # 错误是"端口被占用", 与真正的原因无关。
    opts.setdefault("listen", "0.0.0.0")
    opts.setdefault("tag", f"{protocol}-{transport}-{security}")

    _check_combo(protocol, transport, security, opts)

    # 必填校验放在生成之前。直接让 _settings 取 opts["password"] 的话, 缺参数
    # 抛的是 KeyError: 'password' —— 用户看到的是 Python 内部错误, 不知道
    # 该去补什么。
    if not opts.get("port"):
        raise NodeError("缺少端口")
    if protocol not in REQUIRED:
        raise NodeError(f"未知协议: {protocol}")
    for key, label in REQUIRED[protocol]:
        if not opts.get(key):
            raise NodeError(f"{protocol} 需要{label} (opts['{key}'])")
    # ★ 回落只对 VLESS/Trojan 成立（内核只对这两种实现了 fallbacks）。这条必须
    #   放在这里而不是各 _settings 分支里：别的协议（vmess/hysteria2/ss/…）的
    #   settings 根本不调 _fallbacks()，给了 fallbacks 会被**静默忽略** ——
    #   那正是"回执说有、配置里没有"的假成功。宁可当场报错。
    if protocol not in ("vless", "trojan") and \
            (opts.get("fallbacks") not in (None, "", [], ()) or
             str(opts.get("fallback_port") or "").strip()):
        raise NodeError(
            f"{protocol} 不支持 fallbacks (内核只对 VLESS/Trojan 实现了它); "
            f"给了也不会生效，所以这里直接拒绝。",
            field="fallbacks")
    if security == "reality":
        _check_reality(opts)
    if protocol == "shadowsocks":
        _check_ss(opts.get("method"), opts.get("password"))

    # settings 里要判"回落能不能用" (只 TLS 上有意义), 所以把 security 也带进去
    _opts = dict(opts)
    _opts["_security"] = security
    _settings_out = _settings(protocol, _opts)
    # ★ 回落里用了 alpn，就必须让**入站 TLS 也声明**这些 alpn —— 内核匹配的是
    #   **协商结果**，官方文档原文: "When this item has child elements, Inbound
    #   TLS must set \"alpn\":[\"http/1.1\"]"；带 h2 时要 ["h2","http/1.1"]。
    #   实测 (RN, 26.11.9)：入站不写 alpn 时协商出 h2，alpn=http/1.1 的那条回落
    #   永远命不中；反过来只写 ["h2"] 又会让 http/1.1 客户端没有 ALPN。
    #   这里只在调用方**没有显式给** alpn 时补（显式给的优先，绝不覆盖）。
    _fb_alpns = []
    for _e in (_settings_out.get("fallbacks") or []):
        _a = _e.get("alpn")
        if _a and _a not in _fb_alpns:
            _fb_alpns.append(_a)
    _so = dict(opts)
    if _fb_alpns and not _so.get("alpn"):
        _so["_fallback_alpns"] = _fb_alpns
    inbound = {
        "listen": opts["listen"],
        "port": int(opts["port"]),
        # hysteria2 是协议族名, 内核侧的 inbound id 是 "hysteria" + version=2
        "protocol": ("hysteria" if protocol == "hysteria2" else protocol),
        "settings": _settings_out,
        "streamSettings": _stream_settings(transport, security, _so),
    }
    if opts.get("tag"):
        inbound["tag"] = opts["tag"]
    spec = {"inbounds": [inbound]}

    # ---- REALITY 前置 (#4118) ----
    #  0.0.0.0:<front>  vless+reality  --fallbacks--> 127.0.0.1:<xhttp>
    #  nginx:443        grpc_pass      -------------> 127.0.0.1:<xhttp>
    # 两条来路落到同一个 xhttp 入站, 会话表只有一份; 前置只做握手。
    if opts.get("front_reality"):
        fp = opts.get("front_port")
        if not fp:
            raise NodeError("需要 REALITY 前置, 但没给 front_port")
        fo = dict(opts)
        fo["listen"] = "0.0.0.0"
        fo["port"] = int(fp)
        fo["tag"] = (opts.get("tag") or "") + "-front"
        fo["sni"] = opts.get("front_sni") or opts.get("sni") or opts.get("domain") or ""
        fo["private_key"] = opts.get("front_private_key") or opts.get("private_key") or ""
        fo["short_id"] = opts.get("front_short_id") or opts.get("short_id") or ""
        fo["dest"] = opts.get("front_dest") or ((fo["sni"] + ":443") if fo["sni"] else "")
        if not fo["private_key"]:
            raise NodeError("REALITY 前置缺私钥 (front_private_key)")
        front = {
            "listen": fo["listen"],
            "port": fo["port"],
            "protocol": "vless",
            "settings": {
                "clients": [{"id": opts.get("front_uuid") or opts.get("uuid") or ""}],
                "decryption": "none",
                "fallbacks": [{"dest": "127.0.0.1:%d" % int(opts["port"]), "xver": 0}],
            },
            "streamSettings": _stream_settings("raw", "reality", fo),
            "sniffing": {"enabled": True, "destOverride": ["http", "tls", "quic"],
                         "routeOnly": True},
            "tag": fo["tag"],
        }
        # reality-cdn 的上行就是前置 → 放第一个 (分享链接/产物按 inbounds[0] 取)
        if opts.get("front_first"):
            spec["inbounds"].insert(0, front)
        else:
            spec["inbounds"].append(front)
    return spec


def write(path, spec, indent=2):
    """生成并原子写入片段文件。

    原子写的原因: 片段文件正被 xray 加载着, 写到一半中断会留下半个 JSON,
    之后每次读都失败 —— 表现是"所有节点管理功能全挂了"。

    临时文件名用 mkstemp 而不是拼 "{path}.tmp.{pid}": 拼的名字在同一进程的
    多线程里会撞 —— 两个线程算出同一个临时名, 互相 os.replace 对方的文件,
    后一个拿到 FileNotFoundError。mkstemp 保证唯一, 且落在同目录 (跨目录
    rename 不保证原子)。
    """
    data = json.dumps(spec, ensure_ascii=False, indent=indent)
    d = os.path.dirname(path) or "."
    fd, tmp = tempfile.mkstemp(dir=d, prefix=".frag-", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(data + "\n")
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    return data
def describe(protocol, transport, security):
    """一行说明, 给菜单和日志用。"""
    sec = {"none": "无", "tls": "TLS", "reality": "REALITY"}.get(security, security)
    tr = {"tcp": "TCP", "raw": "TCP", "ws": "WebSocket", "xhttp": "XHTTP",
          "grpc": "gRPC", "httpupgrade": "HTTPUpgrade"}.get(transport, transport)
    return f"{protocol.upper()} + {tr} + {sec}"
