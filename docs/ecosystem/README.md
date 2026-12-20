# Xray-core 生态位置与共用能力（PCC 体系）

> 本文描述 `xray--core` 在 PCC 生态中的角色、目录边界与可复用能力。
> 事实以仓库代码与 `kctl.sh` 实际契约为准；示例统一使用 `example.com` / `198.51.100.10` 等占位值。

## 1. 角色定位

`xray--core` 是 PCC 生态里的 **Xray 内核服务端/客户端封装仓库**，负责：

- 服务端节点配置生成与管理（Xray JSON 片段，`conf/*.json` / `conf/` 目录合并模型）。
- 终端面板与非交互安装入口（`xray-panel.sh`、`install.sh`、`install-preset.sh`）。
- 面向 PCC 的机器接口（`kctl.sh`，JSON 信封契约）。
- 客户端安装/运行封装（`Client/`，独立于服务端节点生成）。
- 订阅/分享产物、证书预检/同步、Argo/Nginx/CDN 辅助脚本等运维能力。

它**不是** PCC 控制面本身，也不承载用户/订单/面板数据库；PCC 通过 `kctl.sh` 与受管安装根交互。

## 2. 目录 / 子模块速览

| 路径 | 职责 |
|---|---|
| `kctl.sh` | PCC 机器接口薄适配层（stdout 单行 JSON，stderr 输出人类日志）。 |
| `xray-panel.sh` | 服务端终端面板入口。 |
| `install.sh` / `bin/xray_install.sh` | 安装/更新/卸载引导与内核落盘；支持非交互参数。 |
| `install-preset.sh` / `presets/` | 无交互预设安装（profile/preset/cdn 组合）。 |
| `conf/` | 协议/节点/证书/分享/隧道/日志等业务脚本（服务端面板实际执行层）。 |
| `conf/lib/` | 共用库：节点构建/命名/端口/地址/证书/分享元数据/预设/服务/Nginx 应用等。 |
| `conf/mknode.sh` / `conf/node.sh` | 建节点与删节点的核心入口（`kctl` 复用）。 |
| `conf/verify.sh` | 配置校验与重载（旧安装可能缺失，`kctl` 按能力探测）。 |
| `Client/` | 客户端子系统（`xbd`/Web UI/安装脚本），与服务端安装根分离。 |
| `scripts/` | 辅助脚本（当前以仓库内工具为准）。 |
| `tools/` | 离线检查/门禁/自检（`check_libs.sh`、`check_wiring.py`、`prepush_check.sh` 等）。 |
| `docs/` | 项目文档：定位、PCC 集成、维护、协议/审计/已知问题等。 |
| `docs/ecosystem/` | 本文：生态位置与共用能力梳理。 |

## 3. 与 PCC 的关系

调用链（以代码为准）：

```text
PCC (kernelcli)
  └─ $INSTALL_ROOT/kctl.sh <命令...> --json
       ├─ conf/mknode.sh --json --yes --proto …   # 建节点
       ├─ conf/node.sh delete <tag>                # 删节点
       ├─ conf/verify.sh restart                   # 校验并重载（若存在）
       ├─ conf/lib/nodes.py ... json               # 节点列表
       ├─ conf/lib/deploy.py kernel_check()        # 片段级校验归属
       └─ systemctl ... xrayls.service / xray-client.service
```

边界约束：

- `kctl.sh` 只做参数校验、调用已有入口、输出 JSON；不实现协议生成/配置合并。
- `--json` 时 stdout 仅一行 JSON 信封：`{ok,code,message,data,meta:{schema:1,project:"xray"}}`。
- 人类可读进度/警告走 stderr，避免污染 PCC 解析。
- PCC 不读取本项目内部配置目录结构，只依赖 JSON 契约。
- 能力表必须反映本机真实能力（`capabilities.data.commands[*].supported` 不得虚报）。

详见：[`docs/PCC-INTEGRATION.md`](../PCC-INTEGRATION.md)。

## 4. 共用功能（可被 PCC/运维流程复用）

### 4.1 节点 schema / 构建

- 节点构建与字段归一化：`conf/lib/node_build.py`、`conf/lib/products.py`、`conf/lib/naming.py`。
- 非交互建节点入口：`conf/mknode.sh`（`kctl server node create` 复用）。
- 节点列表/读取：`conf/lib/nodes.py`。
- 配置目录采用 Xray `-confdir` 多片段合并模型；routing 只能有单一权威来源（见维护文档与门禁）。

### 4.2 kctl（机器契约）

- 统一入口：`kctl.sh`。
- 典型命令：`version`、`status`、`capabilities`、`server nodes`、`server node create/remove/export`、`server config validate`、`service ...`、客户端子命令等。
- 退出码语义稳定（0 成功；2 参数错；3 不支持；4 未找到；5 冲突；6 权限拒绝；7 依赖缺失；8 超时；1 内部/配置错误等），以实际实现/契约为准。

### 4.3 证书（cert）

- 证书申请/预检/复用：`conf/cert.sh`、`conf/lib/cert.sh`、`conf/lib/cert_preflight.py`。
- 证书同步/守护相关脚本：`scripts/cert-sync.sh`、`scripts/cert_guard.sh`（按部署形态使用）。
- 证书类操作应先做本地校验与可用性检查，避免把无效证书写入生效配置。

### 4.4 分享 / 订阅 / 客户端产物

- 分享链接与客户端产物：`conf/share.sh`、`conf/share_client.py`、`conf/lib/share_meta.py`、`conf/lib/share_payload.py`。
- 订阅/分享服务辅助：`conf/share_service.sh`（包含端口占用检查与防火墙放行提示）。
- 出站/客户端格式转换辅助：`conf/outbound.sh`、`conf/lib/to_mihomo.py` 等。

### 4.5 Argo / Nginx / CDN

- Argo：`conf/lsargo.sh`（本地/查看类）、`conf/GDargo.sh`（固定隧道/对接类脚本）。
- Nginx 站点/应用：`conf/nginx_site.sh`、`conf/lib/nginx_apply.py`。
- CDN 自动化：`scripts/cdn_auto.sh`；预设安装 `--cdn` 支持 `off|nginx|argo`（入口编排，不等同于 PCC 全量 CDN 控制面）。

### 4.6 端口与防火墙（含 catSafety 联动）

- 端口分配/校验：`conf/lib/ports.sh`（随机可用端口、范围解析/校验等）。
- Hysteria2 传统管理脚本：`conf/hysteria2.sh`。
  - 新增最小封装：`xray_fw_open` / `xray_fw_close`（默认按 UDP 端口处理，也支持显式协议参数）。
  - 实际调用点：新增/删除 Hysteria2 配置时放行/撤销监听端口（`open_udp_port` / `close_udp_port`）。
  - catSafety 检测：`command -v catSafety >/dev/null 2>&1 || [ -f /opt/catSafety/api.sh ]`。
  - 有 catSafety 时：优先调用 `catSafety port open/close ... --owner xray`（兼容 `catsafety_open/close` 函数形态）；owner 固定为 `xray`。
  - catSafety 已安装但调用失败：输出明确告警，不静默吞错。
  - 无 catSafety 时：回退原有本地防火墙逻辑（ufw/firewalld/iptables 自动探测），并给一次不阻断的小提示；关闭动作不盲目删除通用规则以避免误伤其它服务。
- 端口跳跃（Hysteria2 mport）仍按原实现使用 iptables NAT REDIRECT 规则；这是独立于“放行监听端口”的防火墙行为。

## 5. 安全与运维边界（与本仓库相关）

- 不写死 SSH 端口；防火墙联动仅处理明确的业务端口。
- 不在文档/脚本中写入真实凭据、真实域名、真实 IP、私钥或对话内容。
- 配置变更应先备份、先校验（`xray run -test` / 离线门禁），再重载。
- 生产环境服务重启/重载需由维护者按窗口执行；本仓库脚本默认提供可验证的离线检查入口。

## 6. 关联文档

- 项目定位与安装：[`docs/PROJECT.md`](../PROJECT.md)
- PCC 机器契约：[`docs/PCC-INTEGRATION.md`](../PCC-INTEGRATION.md)
- 维护与门禁：[`docs/MAINTAINER.md`](../MAINTAINER.md)
