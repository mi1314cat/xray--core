# PCC 集成（PCC-INTEGRATION）

> 读者：写 PCC（proxy-control-center）侧的人、要在机器上验收的人。
> 本文只描述**本仓库 `kctl.sh` 现在真实具备**的能力；能力表以
> `bash kctl.sh capabilities --json` 为准，文档与它冲突时以实跑为准。
> 定位/目录/测试见 [PROJECT.md](PROJECT.md)；改代码的步骤见
> [MAINTAINER.md](MAINTAINER.md)。

示例地址统一用文档占位：服务器 `198.51.100.10`、域名 `example.com`。

## 1. 调用链

```
PCC (kernelcli)
  └─ 运行 $INSTALL_ROOT/kctl.sh <命令...> --json       # 薄适配层
       ├─ conf/mknode.sh --json --yes --proto …        # 建节点（唯一生成实现）
       ├─ conf/node.sh delete <tag>                    # 删节点
       ├─ conf/verify.sh restart                       # 校验并重载（老安装可能没有）
       ├─ conf/lib/nodes.py … json                     # 节点列表（原生 JSON）
       ├─ conf/lib/deploy.py kernel_check()            # xray run -test 逐片段归属
       └─ systemctl … xrayls.service / xray-client.service
```

硬约束（来自 `kctl.sh` 头注释）：

- **不实现任何协议生成 / 配置合并**，只做"参数校验 → 调本项目已有入口 → 输出 JSON"。
- 既有脚本一行未改，`kctl.sh` 可随时删除。
- **stdout 只有一行 JSON**（`--json` 时可被放在任意位置，脚本会先摘出来）；
  人类进度/警告一律走 stderr。
- PCC 侧**不读**本项目的配置目录结构，只认这份 JSON 契约。

## 2. JSON 信封

```json
{"ok": true, "code": "OK", "message": "valid",
 "data": {…}, "meta": {"schema": 1, "project": "xray"}}
```

| 字段 | 说明 |
|---|---|
| `ok` | `true` = 命令成功；`false` = 失败，**同时**体现在退出码上 |
| `code` | 稳定语义码：`OK` / `INVALID_ARGUMENT` / `UNSUPPORTED` / `NOT_FOUND` / `CONFLICT` / `INTERNAL` / `INVALID_CONFIG` / `DEPENDENCY_MISSING` / `TIMEOUT`（可能出现的集合，见 §4） |
| `message` | 给人看的一句话，**保留内核/子脚本原文**（不翻译、不改写） |
| `data` | 命令相关载荷；失败时也可以是现场（如 `validate` 的 `output_tail`、`fragments[]`） |
| `meta.schema` | 契约版本，当前 `1` |
| `meta.project` | 固定 `xray` |

不带 `--json` 时输出 `key: value` 的人类格式，错误打到 stderr ——
**PCC 必须始终传 `--json`**，否则 `ok:false` 的行不保证可解析。

## 3. 命令面

| 命令 | 作用 | `data` 关键字段 |
|---|---|---|
| `kctl.sh version --json` | 项目版本 + 内核版本 | `project_version`、`core_version` |
| `kctl.sh status [--role server\|client] --json` | 角色/安装根/已装/节点数/单元状态 | `role`、`root`、`installed`、`node_count`、`units{}` |
| `kctl.sh capabilities --json` | **能力表（本机实况）** | `role`、`client_prefix`、`commands{}`、`prefix{}` |
| `kctl.sh server nodes --json` | 节点列表 | `nodes[]`、`node_count`、`source`、`degraded` |
| `kctl.sh server node create --proto … --port … [--domain …] --json` | 非交互建节点 | `node`、`protocol`、`port`、`config`、`service` |
| `kctl.sh server node remove --id\|--name <tag> --json` | 删节点 | `id`、`deleted`、`log_tail` |
| `kctl.sh server node export [--name <tag>] --json` | 导出节点骨架（**不含凭据**） | `nodes[{name,protocol,port,config}]`、`unreadable[]`、`secrets_included:false` |
| `kctl.sh server config validate --json` | 只读校验（`xray run -test`） | `valid`、`config`、`kernel_bin`、`output_tail`、`fragments[]`、`file` |
| `kctl.sh server stats enable\|disable\|status --json` | 用量接入开关（**默认关闭**）；写/删 `conf/90-api.json` + 冷校验 + 重启 + 复查端口 | `enabled`、`endpoint`、`granularity`、`format`、`secret_file`、`config_ref`、`reason`（见 §13） |
| `kctl.sh service [status\|start\|stop\|restart] --json` | 本项目单元控制 | `unit`、`active`/`enabled` 或 `action`、`done` |
| `kctl.sh client list / import / remove / check / apply --json` | 客户端侧（需真实客户端前缀） | 见 `COMMAND` 头注释；`import` 支持 `--url --name --prefix --source-id --dry-run` |

路径发现（不传 `XRAY_ROOT` 时）：`$XRAY_ROOT` → `kctl.sh 同目录/Client` →
`kctl.sh 同目录` → `/root/catmi/xray` → `/opt/xray-browser-dialer` → `/usr/local/xray`。
`_is_root()` 判据是"有 `conf/` 或 `nodes/` 或 `xray-panel.sh` 或 `Client/bin/xbd` 或
`Client/lib/actions.sh`"，**不要求 `bin/`**（有的安装把二进制放 `/usr/local/bin`）。

## 4. 退出码表

契约（`kctl.sh` 头注释，也是 PCC `kernelcli._EXIT_CODE` 的映射）：

| 退出码 | 语义码 | 何时出现 | 本版本是否真的发出 |
|---|---|---|---|
| 0 | `OK` | 成功 | ✅ |
| 1 | `INTERNAL` / `INVALID_CONFIG` | 内部失败；`validate` 判定配置无效 | ✅ |
| 2 | `INVALID_ARGUMENT` | 缺值/类型/白名单不通过/多个未知参数 | ✅ |
| 3 | `UNSUPPORTED` | 子命令未实现、缺组件（`conf/`、`mknode.sh`、`node.sh`、内核）、角色判不了 | ✅ |
| 4 | `NOT_FOUND` | `export --name` 找不到该片段 | ✅（**另见下方偏差**） |
| 5 | `CONFLICT` | 契约保留：端口/tag 冲突 | ✅ `server stats`：19001 已被别人占用 / `90-api.json` 是别人写的（不覆盖、不删除） |
| 6 | `PERMISSION_DENIED` | 契约保留：权限不足 | ❌ 本版本无路径发出（**另见偏差**） |
| 7 | `DEPENDENCY_MISSING` | 找不到安装根（`XRAY_ROOT` 也不对） | ✅ |
| 8 | `TIMEOUT` | 契约保留：超时 | ❌ 本版本无路径发出（**另见偏差**） |

**已知偏差（写调用方时按这个写，别按理想表写死）：** `server node create`
在把 `mknode.sh` 的错误码翻译成退出码时：

- `CONFLICT`（端口/tag 冲突）→ 退出码 **4**（不是 5）；
- `TIMEOUT` → 退出码 **6**（不是 8）；
- `mknode` 的 `rc=124` 兜底也归为 `TIMEOUT`/6；`rc=2/3/4` → 2/3/4。

`code` 字段本身仍是正确的（`CONFLICT`/`TIMEOUT`），所以**优先读 `code`，退出码只作兜底**。
（这是文档任务发现的契约与实现不一致；改 `kctl.sh` 属代码改动，不在本次范围。）

## 5. 本仓库真实能力（读自 `capabilities`）

| 能力 | `supported` 判据（代码位置） | 缺什么时怎样 |
|---|---|---|
| `server.node.create` | `conf/mknode.sh` 存在，且其中能 grep 到 `--proto` 与 `--json`（argv 前端） | 老脚本无 argv 前端 → `supported:false` + `reason` |
| `server.node.remove` | **`conf/node.sh` 存在** | 缺 → `supported:false` + `reason:"缺少 conf/node.sh（删除入口）"` |
| `server.config.validate` | `conf/` 存在 **且** 找到 `xray` 二进制（`XRAY_BIN` → `$XRAY_BASE/xrayls` → `$XRAY_BASE/bin/xray` → `$ROOT/bin/xray` → `/usr/local/bin/xray` → `/usr/bin/xray` → PATH） | 无内核 → `supported:false` + `reason`（不是"配置坏了"） |
| `server.node.export` | 只需 `conf/` 存在（纯读片段，不需要内核） | 缺 `conf/` → `supported:false` |
| `server.stats` | `conf/` 存在 **且** 找得到 `xray` 二进制（写入后要跑 `xray run -test`）；**不要求** systemd 单元 | 缺 `conf/` 或内核 → `supported:false` + `reason`（`default:"off"`） |
| `server.upgrade` | `conf/` 存在 **且** 本机有 `bin/xray_install.sh`（安装器现已随服务端安装落到安装根；也接受 kctl 同目录的 `_script_dir/bin`） | 缺 → `supported:false` + `reason`（缺升级入口）；只装 latest，`--to` 只能等于 latest |
| `service.control` | 恒 `true`（角色判不了时命令自身返回 3） | — |
| `server.nodes` | `conf/` 存在 | 无 `conf/lib/nodes.py` → 降级只读解析，`degraded:true` |
| `client.*` | `XBD_BIN` 可执行 **且** `CLIENT_PREFIX/nodes` 存在 | 缺任一 → 全部 `false` |

`server.node.create` 的 `protocols[]` **不是适配层硬编码**，而是现场
`source conf/lib/preset.sh; x_preset_protocols` 的结果（当前：`vless, trojan,
vmess, shadowsocks, hysteria2, socks, http`）。`conf/lib/preset.sh` 缺失时
`protocols:[]` 且协议白名单不生效 —— 由 `mknode.sh` 自己拒绝非法协议。

**"能力表不撒谎"是硬规矩**（commit `ff91968`）：能力表说支持，调用就必须能用；
做不到就报 `supported:false` + 原因。反例是 RN 实测：精简安装没有 `conf/node.sh`，
旧能力表按"`conf/` 目录在"推断 remove 支持，调用却回"缺少 conf/node.sh"——
比"不支持"更糟，调用方会以为删成功了。

## 6. `data` 形状（真实输出裁剪，已脱敏）

`version`：

```json
{"ok":true,"code":"OK","message":"ok","data":{
  "project":"xray","project_version":"3.0.1",
  "core_version":"Xray 26.11.9 (Xray, Penetrates Everything.) …","schema":1},
 "meta":{"schema":1,"project":"xray"}}
```

`status`（服务端，未装单元时 `active/enabled` 为空串，不是 `unknown`）：

```json
{"ok":true,"code":"OK","message":"ok","data":{
  "role":"server","root":"/root/catmi/xray","client_prefix":"",
  "installed":true,"node_count":0,
  "units":{"xrayls.service":{"active":"","enabled":""}}}}
```

`server node export`：

```json
{"ok":true,"code":"OK","message":"exported","data":{
  "kernel":"xray","secrets_included":false,
  "nodes":[{"name":"x-vless01-REALITY","protocol":"vless","port":30443,
            "config":"/root/catmi/xray/conf/x-vless01-REALITY.json"}],
  "unreadable":[]}}
```

`export` 是**白名单重建**：只从片段里取 `inbounds[0].protocol` 与
`inbounds[0].port`，`settings/clients/streamSettings`（uuid、密码、私钥、REALITY
privateKey、证书私钥）从头到尾没被读，所以结构上不可能泄出；`00-base.json`
永远排除。`--name <tag>` 找不到 → `NOT_FOUND`/4；文件在但读不出来 → `INTERNAL`/1
（**不谎报 NOT_FOUND**）。

`server node create`（成功）：

```json
{"ok":true,"code":"OK","message":"created","data":{
  "kernel":"xray","node":"x-vless01-REALITY","protocol":"vless","port":30443,
  "config":"/root/catmi/xray/conf/x-vless01-REALITY.json",
  "service":"restarted"}}
```

`service` 取值：`restarted`（真安装：重载 + 端口复核通过）/ `not-managed`
（沙箱、无单元、单元非 active、`--no-reload` → **没碰任何服务**，以
`xray run -test` 为准）。create 成功后还会复核产物：退出码 0 但 `config` 不在
→ `INTERNAL`/1（"退出码 0 但文件不在"是本项目踩过的坑）。

`server config validate` 成功：

```json
{"ok":true,"code":"OK","message":"valid","data":{
  "kernel":"xray","config":"/root/catmi/xray/conf",
  "valid":true,"cmd":"xray run -test -confdir /root/catmi/xray/conf",
  "kernel_bin":"/usr/local/bin/xray","output_tail":"Configuration OK.",
  "files":["00-base.json","x-vless01-REALITY.json"]}}
```

失败分两档：

- 内核拒了 → `ok:false`、`code:"INVALID_CONFIG"`、退出码 1，
  `data.file` 指向**第一个**被内核拒的片段，`data.fragments[]` 给每个片段
  `{file, ok, output_tail}`；`output_tail` 保留**整目录**的内核原文（引用真实
  conf 路径，好读）。若各片段单验都过、合并后被拒 → `file:null`，
  `message` 明说"疑似跨片段冲突"。
- 没装/没内核/没片段 → `UNSUPPORTED`/3，`data.installed:false` 或
  `output_tail` 写原因。**空 `conf/` 不报"配置无效"**，否则调用方会以为自己
  写错了配置。

`server stats`（契约 §2.1 的形状，**只有这 7 个键**）：

```json
{"ok":true,"code":"OK","message":"已开启并重启 xrayls：…","data":{
  "enabled":true,"endpoint":"http://127.0.0.1:19001",
  "granularity":"per-inbound","format":"xray-debug-vars",
  "secret_file":null,"config_ref":"/root/catmi/xray/conf/90-api.json",
  "reason":""}}
```

`enabled:false` 时 `endpoint:null`，`reason` 说明原因（没开 / 片段不是本开关写的 /
端口没在听）。详细口径见 §13。

## 7. PCC 怎么调

PCC 侧只有一条路：`kernelcli.call(project, *args, timeout=…)`
（`server/pcc/kernelcli.py`），它只负责跑 `kctl.sh <args> --json`、校验 JSON 与
退出码；找不到/未实现就抛 `CliError` 让上层回退到 manifest 动作或 PTY，
**绝不假装支持**。

| PCC 动作 | 实际命令 | 备注 |
|---|---|---|
| `node.create.machine`（`builtins.py`） | `server node create --proto <id> --port <n> --domain <d> --json` | PCC 侧端口范围 1024–65535；**不传 `--port` 时由内核自动分配**（`mknode.sh` 会选空闲端口）；超时 300s |
| `node.delete.machine` | 先读 `capabilities.commands["server.node.remove"]`，`supported` 为假就报错；真删走 `server node remove --name <tag> --json` | `--id`/`--name`/`--tag` 是同一参数（节点 tag） |
| `config.validate`（manifest 动作） | 对 xray **直接**跑 `xray run -test -confdir <conf>`（`builtins.py`，不经 kctl） | 与 `kctl server config validate` 同一判据；后者多了 JSON 归属与 `fragments[]` |
| 手工/新接口导出节点 | `server node export --json` | 无凭据，可用于 PCC 侧节点表格/跨机迁移（迁移凭据不走这里） |
| 启停/重启 | `service start\|stop\|restart --json` | 服务端 `xrayls.service`，客户端 `xray-client.service` |

注意：

- `client.*` 是**客户端机器**的能力，服务端机器上恒为 `false`；PCC 不要因为
  `client.list:false` 就判定"内核坏了"。
- `capabilities` 会被 PCC 缓存（默认 30s）。装/更新 `kctl.sh` 后想立刻看到新
  能力，用 `refresh` 或等 TTL，别把"旧能力"当 bug。
- 服务端 `server nodes` 有两条路径，字段厚度不同且**都会自报**：
  `source:"conf/lib/nodes.py"`（`degraded:false, rich:true`，含 sni/path/凭据/
  分享链接）与 `source:"conf/*.json (fallback)"`（`degraded:true, rich:false`）。
  两路都跳过 `*-front` 入站（REALITY 前置不是节点），计数口径一致。

## 8. PCC 侧对应物

### 8.1 `manifests/projects/xray.json`

PCC 仓库（proxy-control-center）对本项目的静态描述
`manifests/projects/xray.json`，
关键字段：

- `project.id="xray"`、`repository`、`script_roots`（`{_install_dir}` 等模板变量）。
- `roles.server`：`install_dir=/root/catmi/xray`、`config_path=…/conf`、
  `service_name=xrayls.service`、`protocols[]`。
- `roles.client`：`/opt/xray-browser-dialer`、`…/nodes`、`xray-client.service`。
- `capabilities.*`：`node_create` / `node_delete` / `config_validate` 等原生入口
  与状态（`supported` / `experimental`）。
- `actions[]`：`service.*`、`config.validate`、`core.install.*`、`node.create`
  （pty 交互）、`node.create.machine`（kctl）、`node.delete.machine`、
  `core.update_project` 等。**pty 动作是逃生门，不删**；能机器化的走 kctl。

改 `kctl.sh` 的命令面/能力时，要一起看这里：`actions[].exec.name` 里引用的
`node.create.machine` / `node.delete.machine` 实现就在 PCC 的 `builtins.py`。

### 8.2 `readers.PROBES`

PCC 的清单探测（`server/pcc/readers.py`）：

```python
PROBES = {
    ("xray", "server"): probe_xray_server,
    ("xray", "client"): probe_xray_client,
    …
}
```

- `probe_xray_server`：`installed` = **配置目录/文件在 且 内核二进制在**
  （旧口径只看 `conf/`，RN 上卸载把二进制删了仍显示"已安装"，半成品被当正常
  → 已改）。`project_version` 读 `$install/.panel/VERSION`；节点从
  `conf/*.json` 的 `inbounds[]` 读，`00-*` 公共片段不算节点；`enabled` 由
  `detect_all` 统一补 `systemctl is-enabled`。
- `probe_xray_client`：`installed` = `nodes/` 或 `config/` 或 `bin/` 在；
  特殊布局（只有 `/usr/local/etc/xray/config.json` + `xray-client.service`）
  也认。
- 这套读取与 `kctl.sh server nodes` **不是同一份实现**：PCC 的清单用于展示
  （服务端只读探测），kctl 的 JSON 用于动作。两边计数口径已对齐到"跳过
  `*-front`"，改动节点识别时要**两处一起改**，否则 PCC 显示 N 个、kctl 报 N±1。

## 9. 部署链路（谁把文件放到哪）

1. **`kctl.sh` 走 vendor 分发**：`install.sh` 的 `kctl_land`（服务端在
   `run_server`、客户端在 `run_client`）把 `kctl.sh` 落到 `$SRV_ROOT` /
   `$CLI_PREFIX`。规则：
   - 落点必须让 `kctl.sh` 自己按路径找到根（服务端有 `conf/`；客户端前缀有
     `nodes/` 且 `bin/xbd` 在旁边）。
   - 升级路径（面板刚换新版）强制走远端；老机器本机没有时也去远端补。
   - 取回后 `bash -n` 验语法、非脚本内容（404 页面）拒绝、`chmod 0755`；
     失败**只 warn**，保留本机旧文件，不让安装失败。
2. **`conf/mknode.sh`、`conf/lib/*` 必须由内核安装器/面板落地**，`kctl.sh`
   只是按绝对路径读它们。RN 实测缺过 `conf/lib`：`conf/lib/deploy.py:33`
   顶层 `import node_build`，于是任何走 deploy 的路径都直接
   `ModuleNotFoundError: No module named 'node_build'` —— 报错在 Python 层，
  看起来像"内核坏了"，其实是**安装没铺全**。
   `conf/batch.sh:194-212` 的注释把这条踩坑写死了（按需 fetch 的清单里必须
   带 `deploy.py node_build.py to_mihomo.py nodes.py share_meta.py …`）。
   修法与判据见 [MAINTAINER.md](MAINTAINER.md#8-已知坑)。
3. **客户端发布包不含 `kctl.sh`**（`Client/xbd-client.tar.gz` 里没有；
   `Client/RUN.sh` 的拷贝清单也没有）。所以全新客户端第一次装完还没有 kctl，
   要再进一次 `install.sh client`（或 `client update`）才落 —— 这是已知的
   "首次不带上"，不是安装失败。
4. **PCC 自己更新 kctl**：`core.update_project` 只 `git fetch` 到源码缓存，
   不改本项目的脚本；`kctl.sh` 的刷新靠 `install.sh update-panel`/`client`，
   落地后 `capabilities` 才能看到新命令。

## 10. 受管安装判定（为什么沙箱不能 restart 生产单元）

判据：`kctl.sh` 的 `_kctl_is_managed_install()`，按顺序：

1. **先排除显式覆盖**：设了 `XRAY_BASE` 或 `KCTL_SANDBOX` → 直接判定**非受管**
   （沙箱），不碰任何服务；
2. `$ROOT` 的 realpath 是标准安装位置之一：`/root/catmi/xray`、`/opt/xray`、
   `/usr/local/xray`、`/opt/xray-core` → **受管**；
3. 否则看单元：`xrayls.service` 的 `ExecStart` 里的 `-confdir` 与 `$ROOT/conf`
   是同一目录 → 受管（自定义安装位置靠这条认），取不到或对不上 → 非受管。

为什么不能拿"写入目录 == `$ROOT/conf`"当判据：`XRAY_BASE=/tmp/xr-verify` 时
`$ROOT` 跟着变成 `/tmp/xr-verify`，这个等式**恒成立**，沙箱会被误判成真安装。
RN 实测的假失败就是这样：沙箱里建节点 → 照样 `systemctl restart xrayls` →
生产单元被重启（`ActiveEnterTimestamp` 被刷）、生产 `conf/` 里并没有这个新节点
→ "端口未监听" → 一次成功被判成 `INTERNAL`。

create 的重载决策（顺序，命中即止）：

| 情况 | 行为 | `service` |
|---|---|---|
| `--no-reload` | 只写片段，提示"生效需 service restart" | `not-managed` |
| 没有 `xrayls.service` 文件 | 不重启（容器/CI/纯沙箱），以 `xray run -test` 为准 | `not-managed` |
| 单元在但 `is-active != active` | 不替操作员拉起 | `not-managed` |
| 非受管安装 | 不重启，stderr 说明判定 | `not-managed` |
| 受管 + **有** `conf/verify.sh` | `bash conf/verify.sh restart`，再复核端口 | `restarted` |
| 受管 + **没有** `conf/verify.sh` | 直接 `systemctl restart xrayls`，再复核端口 | `restarted` |

端口复核是**三态**（`_kctl_port_probe`）：0=在听 / 1=确认不在听 / 2=本机测不了
（无 netlink、`/proc/net` 空）。只有 1 才判失败；2 打警告并如实说明
"测不了"，不凭空判死。批量建多个节点请用 `--no-reload`，最后统一
`service restart` 一次。

## 11. 手工验收清单

在目标机（示例：服务器 `198.51.100.10`，域名 `example.com`）上：

```bash
# 0) 先确认角色与根目录对不对
bash /root/catmi/xray/kctl.sh status --json
bash /root/catmi/xray/kctl.sh version --json

# 1) 能力表：create/remove/validate/export 各自 supported 与 reason
bash /root/catmi/xray/kctl.sh capabilities --json | python3 -m json.tool

# 2) 只读校验（不重启服务）
bash /root/catmi/xray/kctl.sh server config validate --json

# 3) 导出骨架（确认不含凭据）
bash /root/catmi/xray/kctl.sh server node export --json | grep -Ei 'uuid|privatekey|pem' && echo "泄漏!" || echo "干净"

# 4) 非交互建节点（沙箱先试；真机注意会重载服务）
XRAY_BASE=/tmp/xr-verify bash /root/catmi/xray/kctl.sh server node create \
  --proto vless --port 30443 --domain example.com --json

# 5) 删节点（精简安装会如实回 UNSUPPORTED/3 + 缺 conf/node.sh）
bash /root/catmi/xray/kctl.sh server node remove --name x-vless01-REALITY --json

# 6) 用量接入（默认关闭；开了会写 conf/90-api.json 并重启 xrayls 一次）
bash /root/catmi/xray/kctl.sh server stats status --json
bash /root/catmi/xray/kctl.sh server stats enable --json
ss -lnt | grep 19001                       # 必须在听，且只能是 127.0.0.1
curl -s http://127.0.0.1:19001/debug/vars | python3 -c \
  'import json,sys;print(json.load(sys.stdin)["stats"]["inbound"])'
bash /root/catmi/xray/kctl.sh server stats disable --json
```

若 `kctl.sh` 不存在（老机器）：先 `bash install.sh update-panel` 让它落地。
通过标准：`ok:true` 且 `message` 与现场一致；失败时 `code` 能区分"参数错 / 未
支持 / 不存在 / 内部"，而不是一律 1。**任何"退出码 0 但产物不在"都按失败处理**
（create 已内置该复核）。

## 12. 已知约束（回落目标 / 伪装页）

这一节是 2026-12-10 新增的**硬约束**，由用户明确要求：

> "dest 指向远端真站 → 服务器变免费中转，这个一定要制止。"

### 12.1 `fallback_dest` 只能是本机（INVALID_ARGUMENT(2)）

`server node create`（含 `--params` 通道）在调 `conf/mknode.sh` **之前**校验
`fallback_dest`，只接受：

| 写法 | 例子 | 说明 |
|---|---|---|
| 纯端口 | `18080` | 等价 `127.0.0.1:18080`（内核侧 dest 直接写端口号） |
| 回环地址 + 端口 | `127.0.0.1:18080`、`127.0.0.2:8080`、`[::1]:8080` | `127.0.0.0/8` 整段都算回环 |
| 本机网卡地址 + 端口 | `192.0.2.20:18080` | 由 `ip -o addr` / `hostname -I` 现算，不是硬编码 |
| 本机别名 | `localhost:18080` | 只放行这一个名字 |

**明确拒绝**（`INVALID_ARGUMENT(2)` + `data.field=fallback_dest`）：

- 任何域名：`example.com:8080`、`www.example.org:443` → `data.reason=remote_dest`；
- 任何公网 IP（含 IPv4/IPv6 字面量）：`198.51.100.10:8080`、`[2001:db8::1]:443`
  → `data.reason=remote_dest`；
- 形态错误：`0`、`70000`、`127.0.0.1`（没端口）、`/var/www/html`（路径）、
  unix socket → `data.reason=bad_dest`。

人话原文（PCC / UI 应原样转述）：

> 回落目标必须是本机端口，不能指向外部站点，否则这台机器会变成别人的免费中转。

为什么必须拦：Xray 的 fallback 是"**非本协议流量原样转发到 dest**"。dest 指向
远端真站 = 这台机器成了那个站点的公开中转（别人把域名解析到你这里，流量经你
出去），既违背"伪装页"的本意，也把资源与责任一起转嫁给了部署者。

自测：`bash tools/check_fallback_local.sh`（临时安装根 + 假 mknode，不碰真实内核）。

### 12.2 三个 "dest" 不是一回事（最容易混错的地方）

| 名字 | 指向 | 谁提供 | 能不能用本地静态页 |
|---|---|---|---|
| Reality `dest` / `serverName` | **外部真实 TLS 站点**（握手伪装目标） | Reality 域名池（一键脚本 `domains.sh` 的 `random_website()`；mihomo 侧落成 `reality_dest_cache.tsv` / `ALL_REALITY_DEST`） | ❌ 必须外部真站 |
| fallback `dest` | **本机端口**（静态页 / 本机反代） | PCC landing（默认 `127.0.0.1:18080`） | ✅ 就是给它的 |
| Argo ingress `service` | 本机端口或静态页 | Argo 配置 | ✅ 通常指 `127.0.0.1:18080` |

注：本仓库（xray）的 REALITY `--dest` 由调用方 / 批量脚本给，适配层只校验"是主机名"，
不维护域名池；域名池的实现在一键脚本 `domains.sh` 与 mihomo 侧（同一个站点的两种落法）。

**约束（明确写死）**：Reality **不能**用本地静态页做 fallback/目标。Reality 的
握手要拿外部真站做"像真的"证书与响应；把 `dest`/`target` 指到本地静态页，
握手直接失败（客户端看到的就是"连不上"，比没有伪装更糟）。UI 上两者必须分开：

- Reality 档（`security=reality`）只显示 `--dest`（外部伪装域名），**不显示** fallback 字段；
- TLS 档（`security=tls`）才显示 `fallback_dest`（本机端口）；
- 想同时要"CDN + 回落伪装页"，用 TLS 入站 + `fallback_dest=18080`，不要动 Reality 的 `dest`。

### 12.3 回落必须在**建节点时**写入（事后改不了）

`fallbacks` 是由 `conf/lib/node_build.py:_fallbacks()` 按 `fallback_port` 生成后
写进 `conf/<tag>.json` 的。节点创建完再改只有两条路：改 `conf/`（危险，等于
改正在跑的入站）或重建。PCC 的 `POST /api/landing/use-for-node` 因此对**已存在
节点**如实返回 `409 recreate_required`（"需要重建"），而不是假装改成功。
`server node set-endpoint` **不**处理回落：它只改分享链接 / 客户端产物 / 分享
元数据，从不写 `conf/<tag>.json`（这条在它自己的帮助里也写着）。

### 12.4 与 Argo / PCC 内置静态服务的接法（**不依赖 nginx**）

用户明确说"如果是 Nginx 的话就算了，我本来就有 Nginx"，所以 CDN 拓扑下的伪装
页由 PCC 自带的静态服务提供（单例、只听回环）：

```
公网域名 ──CDN──> Argo 隧道 ──ingress──> http://127.0.0.1:18080
                                             │
                                 PCC landing（单例）
                                   Host: a.example → a.html
                                   Host: b.example → b.html
                                   未匹配        → 内置默认页
```

- Argo 的 ingress 把 `/` 指向 `http://127.0.0.1:18080`，代理流量走**秘密路径**；
  静态页按 `Host` 头或**路径前缀**（如 `/promo`）选页面，因此多个域名/多个节点共用
  **同一个** 18080，不按域名各起一个服务；
- 页面"资源库"在 PCC 的 `<data_dir>/landing/`：内置两个模板（来自用户自己的
  1.HTML / 2.HTML）、面板上手写的页面、以及 `POST /api/landing/pages/fetch`
  从 https 公网 URL 抓下来的页面（SSRF：只许公网、最多 3 次重定向、10s、≤512KiB）；
- Xray 节点：`--fallback-dest 18080`（或 `18080` 纯端口）；
- 顺序很重要：先让静态服务在 18080 上跑起来再建节点 —— `mknode` 的回落守卫在
  "目标端口没人听"时会**静默丢弃**回落（退出码仍是 0），kctl 会复核片段里有没有
  `"fallbacks"` 并如实报错，但最好的做法是根本别让它发生。

### 12.5 多路回落 `fallbacks`（R2-3，契约 §3.2/§3.3）

一条默认回落不够用了：想让**同一个 443** 同时跑「代理 + ws + 网页」，就得按
`name`(SNI) / `alpn` / `path` 分流。本轮把生成器、kctl、schema 一起扩成数组，
**键名钉死，不自创**：

```json
"fallbacks": [
  {"name": "example.com", "alpn": "h2", "path": "/vl",
   "dest": "127.0.0.1:10001", "xver": 1},
  {"path": "/ws", "dest": "127.0.0.1:10002"},
  {"dest": 18080}
]
```

| 键 | 必填 | 规则 |
|---|---|---|
| `dest` | ✅ | 纯端口（整数/数字串，等价 `127.0.0.1:<port>`）/ `host:port` / `/unix/path` / `@abstract`；**主机部分必须本机**（12.1 的硬闸，数组里每条都判） |
| `name` | ❌ | TLS SNI 匹配；空 = 任意 |
| `alpn` | ❌ | 只收 `h2` / `http/1.1`（匹配**协商结果**；空串也算错，不要就整条键不写） |
| `path` | ❌ | 必须以 `/` 开头；内核只窥探首包前 **55 字节**，更长的 path 永远匹配不上（生成器会警告） |
| `xver` | ❌ | `0/1/2`，缺省 0 |

- **数组顺序原样写进 `settings.fallbacks`**（契约要求）。★ 但**别把它当优先级**：
  xray 是按 `map[name][alpn][path]` **三级精确匹配**的（官方文档："It will match the
  most precise child element, regardless of the order of child elements"；源码
  `proxy/vless/inbound/inbound.go` 的 `New()`/`Process()`）。RN 实测（26.11.9）：把条目
  换个顺序，命中结果完全一样；而某个 `(name, alpn)` 组里**只有带 path 的条目、没有同组
  `path` 为空的默认回落**时，该组其它请求会被内核直接断开
  （`failed to find the default "path" config`）—— 这种配置我们会在 `create` 回执里告警
  （`data.warnings[{field:"fallbacks",reason:"no_group_default"}]`），生成器同时打 stderr。
  所以：要给某个 `(name, alpn)` 组按 path 分流，**同组一定要再补一条不带 path 的默认回落**；
  全局默认（`name/alpn/path` 全空）只继承到 `(name="", alpn="")` 组。
- **老字段兼容**：`fallback_dest` 保留，等价于 `{"dest": <port>, "xver": 0}`
  追加到数组**末尾**（不覆盖）。两者同时给 = 数组 + 末尾追加，顺序原样保留；
  回执 `data.fallbacks_source` = `fallbacks` / `fallback_dest` /
  `fallbacks+fallback_dest` 说明来源。
- **硬拦（没有放宽）**：
  - `security != tls`（含 REALITY）→ `INVALID_ARGUMENT(2)`，`data.field=fallbacks`，
    `data.reason=security_not_tls`；
  - 协议 ∉ {vless, trojan} → `INVALID_ARGUMENT(2)`，`data.reason=protocol_not_supported`；
  - `--tier nginx`（Xray 入站退化成明文）→ `INVALID_ARGUMENT(2)`，`data.reason=tier_nginx`；
  - 数组里任一条不合法 → `INVALID_ARGUMENT(2)` + `data.field=fallbacks[i].<键>`
    （`alpn=quic`、`path` 不以 `/` 开头、缺 `dest`、未知键、远端 `dest` 都在此列）。
- **与 ML-KEM 互斥**：VLESS `decryption` 与 `fallbacks` 在内核里是硬互斥
  （`VLESS settings: "fallbacks" can not be used together with "decryption"`）。
  这时**不是** `exit 2`，而是按契约"警告 + 不写 fallbacks"：片段里没有
  `fallbacks`，回执带

  ```json
  "fallbacks": {"source": "...", "requested": 2, "applied": 0,
                "entries": [], "dropped": "decryption_conflict"},
  "warnings": [{"field": "fallbacks", "reason": "decryption_conflict",
                "requested": 2, "applied": 0, "message": "…人话…"}]
  ```

  这样"降级"进得了回执，不用去翻 stderr。
- **回执里的值都来自落盘片段**，不是"想要值"：`data.fallbacks.entries` 是 kctl
  从 `conf/<tag>.json` 里读回来并与请求**逐条对拍**的结果，不一致就
  `INVALID_ARGUMENT(2)` + `data.field=fallbacks`（老通道是 `fallback_dest`）。
  老键 `data.fallback`（单条语义）保留，`dest` 仍是字符串。
- **与 `alpn` 的硬前提**：回落里用了 `alpn` 时，节点 `tlsSettings.alpn` 必须声明它
  （带 `h2` → `["h2","http/1.1"]`，否则 `["http/1.1"]`；官方文档原文："When this item has
  child elements, Inbound TLS must set `alpn:["http/1.1"]`"）。生成器现在会在调用方
  **没有显式给** `alpn` 时自动补上，否则协商结果不可控（RN 实测：不声明时协商出 h2，
  `alpn=http/1.1` 那条永远命不中）。
- **通道**：`MK_FALLBACKS`（JSON 数组文本）→ `conf/mknode.sh` 的 python 桥 →
  `conf/lib/deploy.py` → `node_build._fallbacks()`。老通道仍是
  `MK_FALLBACK_PORT`。两者的校验/归一化只有生成器一份。

自测：`bash tools/check_fallback_local.sh`（不联网：真生成器 + 临时安装根 +
本机 `xray run -test`，覆盖 3 条合法数组与 6 类非法/互斥用例）。

## 13. 用量接入：`server stats`（R3-B1，**默认关闭**）

面板对 xray 显示「未接入：xray 未开 api/stats（需追加 api+stats 配置并重启一次）」
是**事实**，但过去没人替用户做那一步。现在它变成一个开关：

```bash
kctl.sh server stats status  --json   # 只读
kctl.sh server stats enable  --json   # 写片段 + 冷校验 + 重启 + 复查端口（失败删文件回滚）
kctl.sh server stats disable --json   # 只删自己写的 conf/90-api.json + 重启校验（幂等）
```

读数：`GET http://127.0.0.1:19001/debug/vars` → `.stats.inbound["<tag>"]
["uplink"|"downlink"]`（累计字节，per-inbound = 每个入站/节点一份）。
单位是**字节**，不是速率。

### 13.1 写什么、写在哪

只写一个独立片段 `conf/90-api.json`（**不改** `00-base.json`，不碰任何节点片段）：

| 键 | 值 | 为什么 |
|---|---|---|
| `api` | `tag:"api"`, `services:["StatsService","HandlerService"]` | 统计服务 + 控制面 |
| `stats` | `{}` | 启用量化 |
| `policy.system` | `statsInboundUplink/Downlink:true` | 按入站记上下行 |
| `policy.levels."0"` | `statsUserUplink/Downlink/Online:true` | 按用户记（限制见 13.4） |
| `metrics` | `listen:"127.0.0.1:19001"` | 提供 `GET /debug/vars`，**PCC 读这个** |
| `inbounds[0]` | `dokodemo-door`, `tag:"api"`, `127.0.0.1:19011` | gRPC 控制面（`xray api …`） |

**没有 `routing` 键**：confdir 是 Override 语义，`tools/check_routing_single.sh`
是硬闸门 —— 本片段一旦带 routing，会把整机分流规则**整份替换**掉。

### 13.2 为什么 19001 和 19011 是两个端口（RN 实测，不是设计洁癖）

`dokodemo-door` 只把 TCP 转给内核内部 API，**它本身不是 HTTP 服务**：

```text
$ curl -s -m 3 -o /dev/null -w '%{http_code}\n' http://127.0.0.1:19001/debug/vars
000                                  # api 入站只认 gRPC
$ tail -1 xray.log
… accepted tcp:127.0.0.1:19001       # 是"转发"，不是"响应"
```

`/debug/vars` 由 `metrics.listen` 提供，所以**读数端口 = metrics = 19001**
（= 回执里的 `endpoint`），gRPC 控制面（`xray api statsquery/statsonline/…`）
放 19011。两个 listener 抢同一个端口时 `xray run -test` 仍回
`Configuration OK.`（测试不 bind），到运行时必有一个起不来 —— 所以 `enable`
在重启后**必须**真的复核 `127.0.0.1:19001` 在听，不能只信 `-test`。

> 与 R3 契约 §2.2 的字面差异：契约把 dokodemo 入站也写在 19001。上面这条实测
> 说明两者不可能同端口，故取舍是「PCC 真正读的口径优先」——19001 给 metrics
> （走 HTTP，读 `/debug/vars`），19011 给 gRPC。

### 13.3 默认关闭的证明

不 enable 时 conf 目录**逐字节不变**：
`bash tools/check_stats_switch.sh` 在假安装根里用 sha256 前后对比（`status`、
两次 `disable`、以及失败回滚后都必须与基线完全一致）。RN 真机的 sha256 对比
原文见 `handoff/verify-2026-12-12/R3-B1-xray-stats.md`。

### 13.4 已知限制（不许包装）

- `xray api statsonline`（在线用户数）**在回环来源下恒 0**：内核忽略
  `127.0.0.1` 来源（`user>>>email>>>online not found`）。在线判定建议用
  `inbound>>>tag>>>traffic>>>uplink` 的**增量** + 其它内核的连接列表。
- 粒度是 **per-inbound**，不是 per-client：同一入站里多个 `clients[]` 共享一份
  计数（要分用户得给 client 配 email，且仍受上一条限制）。
- 片段是**开关态**：它不会被 `kctl` 的建节点流程重写/覆盖（两者写不同文件），
  但手工删掉它等于关掉统计。
