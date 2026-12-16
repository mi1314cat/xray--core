# 项目说明（PROJECT）

> 面向第一次接手的人：这个仓库是什么、东西在哪、怎么装、怎么更新、怎么验。
> 只写**本仓库实测成立**的事实；拿不准的地方写"判据在哪"，不写猜测。
> 相关文档：[PCC-INTEGRATION.md](PCC-INTEGRATION.md)（kctl 契约 / PCC 集成）、
> [MAINTAINER.md](MAINTAINER.md)（改哪、跑什么、怎么验）。

## 1. 定位

X-Panel 是一套 **Xray 核心的服务端管理面板 + 客户端工具链**，两端内核都是
[XTLS/Xray-core](https://github.com/XTLS/Xray-core)：

| 角色 | 入口 | 形态 |
|---|---|---|
| 服务端 | `xray-panel.sh`（8 项 kctl 薄壳菜单） | 节点 / 升级 / 服务与配置 / 日志 / 能力自检 / 按预设安装 |
| 客户端 | `Client/bin/xbd`（argv 子命令 + 菜单 + Web 面板） | 拉订阅、选节点、起内核、浏览器拨号 |
| 引导 | `install.sh` | **一个脚本 + 角色参数**（server / client / uninstall） |
| 外部调用 | `kctl.sh` | PCC（kernelcli）用的 Core CLI 适配层，**不实现协议生成** |

服务端配置不是单个 `config.json`，而是 **`conf/` 目录下的 JSON 片段**，由内核
`-confdir` 合并加载（`00-base.json` 是公共段，其余一个文件一个节点）。
客户端节点是 `nodes/node-*.json`，`current` 是指向当前节点的软链。

## 2. 目录结构

```
.
├── install.sh              # 唯一引导入口：server / client / uninstall / update-panel / panel-rollback / --status
├── xray-panel.sh           # 服务端面板（install.sh 会另存托管副本到 $SRV_ROOT/.panel/）
├── kctl.sh                 # Core CLI 适配层（JSON 单行输出；见 PCC-INTEGRATION.md）
├── VERSION                 # 服务端/面板版本（当前 3.0.1）
├── bin/
│   └── xray_install.sh     # 内核安装器：6 步、幂等、带内核备份/回退；写 conf/00-base.json 与 xrayls.service
├── conf/                   # 服务端"代码 + 片段"目录
│   ├── <协议>.sh           # 各协议交互入口（Reality.sh / Trojan.sh / ...）
│   ├── mknode.sh           # 预置建节点（无参数=交互；带 argv=非交互，kctl 用它）
│   ├── node.sh             # 节点管理（list/show/rename/delete/menu）
│   ├── verify.sh           # 校验并重载（restart_xrayls）
│   ├── batch.sh            # 全协议/批量生成
│   └── lib/                # 共享库：node_build.py / deploy.py / nodes.py / preset.sh / ui.sh ...
├── Client/                 # 客户端整棵树（xbd + lib + service + tools + 发布包）
│   ├── bin/xbd             # 客户端 CLI 主入口
│   ├── lib/                # actions/node/genconfig/subs/panel 等
│   ├── tools/              # 客户端自检、发布打包
│   └── xbd-client.tar.{gz,xz}  # 发布包 + .sha256
├── tools/                  # 服务端验证与运维工具（见第 6 节）
├── docs/                   # 本目录：交接、审计、协议矩阵、E2E 记录
├── scripts/                # 空目录（git 不跟踪空目录），当前没有内容
├── unused/                 # 预留占位（仅 .gitkeep）
└── xargo.sh, uninstall_xray.sh
```

要点：

- **服务端脚本层由安装器落到安装根。** `install.sh server` / `--mode install`
  会经 `bin/xray_install.sh` 落齐内核、unit、`conf/00-base.json`、`conf/lib`、
  `conf/{node,mknode,batch}.sh`、`presets/`、`install-preset.sh`、
  `bin/xray_install.sh`、`uninstall_xray.sh` 与 `xray-panel.sh`/`kctl.sh`；
  已有安装只幂等补齐/更新脚本层（覆盖前备份），不碰节点片段。单独运行
  `bin/xray_install.sh` 时若旁边没有完整仓库树，脚本层会明确 warn 跳过
  （可用 `XRAY_SCRIPTS_SRC=<仓库根>` 指定）。
  `kctl.sh` 按绝对路径读 `$ROOT/conf/`：缺 `conf/lib/preset.sh` 时
  `capabilities` 的 `protocols` 为空，缺 `conf/lib/` 时 deploy 直接导入失败
  （`ModuleNotFoundError: node_build`）。
- `scripts/` 是空目录，**不要**往里放需要分发的东西。
- `kctl.sh` 不是面板的缓存物：它必须留在安装根（`$SRV_ROOT/kctl.sh`、
  `$CLI_PREFIX/kctl.sh`），由别的进程按路径找。

## 3. 安装与更新

### 3.1 一键入口

```bash
# 服务端（装/进面板，抛角色选择）
bash <(curl -fsSL https://raw.githubusercontent.com/mi1314cat/xray--core/main/install.sh)

# 直接进某个角色
bash install.sh server          # 服务端（首次会装内核/依赖/面板；已装只进面板）
bash install.sh client          # 客户端（已装过则直接进 xbd 菜单）
bash install.sh client update   # 强制走远端更新客户端
bash install.sh uninstall       # 卸载（服务端/客户端二选一）

# 非交互 / 自动化（--yes 与 --non-interactive 等价）
bash install.sh --mode install --role server --yes
bash install.sh --mode update --role server --yes
bash install.sh --mode uninstall --role server --yes   # 两端都装时必须指定 --role
bash install.sh server --yes                             # 位置参数兼容写法
bash install.sh --mode uninstall --role server --dry-run # 只预演，不删除

# 面板自身
bash install.sh --status        # 只报告状态（不写任何文件）
bash install.sh update-panel    # 手动更新面板脚本（会连 kctl 一起补）
bash install.sh panel-rollback  # 回退到上一个面板版本

# 路径覆盖
XRAY_BASE=/root/catmi/xray      # 服务端安装根（默认）
XBD_PREFIX=/opt/xray-browser-dialer  # 客户端前缀（默认）
```

取文件策略（决定"网络挂了会怎样"）：

- 面板外的脚本：**本地优先 → 远端 → 退回本地**，链路总预算 `XRAY_FETCH_BUDGET`（默认 75s），
  绝不静默卡住。
- 面板自身：**先比版本再决定用哪份**（本机旧副本不会被优先采用，2026-10-15 踩过）。
- `kctl.sh`：既不走"本地优先"也不进面板缓存，安装时 `kctl_land` 落到安装根；
  失败只 `warn`，**绝不让安装失败**，也绝不删旧文件。

### 3.2 安装根布局（服务端）

```
/root/catmi/xray/
├── xrayls                  # 内核二进制（生产名；deploy.py 优先找它）
├── conf/                   # 片段目录：00-base.json + 每节点一个 <tag>.json
├── log/  out/  backup/core/
├── share-state/            # 服务器标识/旗帜缓存等
├── install_info.env
├── xray-panel.sh           # 安装根面板副本（.panel/ 是托管副本）
├── kctl.sh                 # PCC 的 CLI 通道入口
├── install-preset.sh       # 无交互按档安装（--preset / --profile / --cdn）
├── bin/xray_install.sh     # 内核/脚本安装器（server upgrade 的唯一入口）
├── uninstall_xray.sh       # 本机卸载脚本（不再必须联网取）
├── VERSION                 # 版本文件
├── presets/                # defaults.conf / profiles.conf（整档组合名单）
└── tools/check_preset_install.sh   # install-preset 契约门禁
```

- 单元：`xrayls.service`，`ExecStart` 带 `-confdir <安装根>/conf`。
- 客户端前缀：`/opt/xray-browser-dialer`，单元 `xray-client.service`，
  节点在 `nodes/`，订阅台账 `runtime/subs.json`。
- 面板托管副本：`$SRV_ROOT/.panel/xray-panel.sh`（同目录 `VERSION`，
  回退备份在 `.panel/prev/`），
  客户端发布包由 `Client/RUN.sh` 解到前缀，不改用户的 `nodes/`。

### 3.3 更新

| 目标 | 命令 |
|---|---|
| 面板脚本 | `bash install.sh update-panel`（面板已改为 kctl 薄壳，不再自带更新入口） |
| 内核 | 面板 4 → 3（执行升级），或 `bash bin/xray_install.sh`（幂等，已最新则跳过下载，可直接当更新用） |
| 客户端 | `bash install.sh client update`，或 `bash Client/l.sh` |
| 客户端发布包 | 开发机跑 `bash Client/tools/make-release.sh`（重打 tar.gz/tar.xz + sha256，必须提交） |

`bin/xray_install.sh` 的 6 步与边界：只管理 `00-base.json` / `xrayls.service` /
`xrayls` 内核；不删不改 `conf/` 里其它片段；更新前自动备份内核到
`backup/core/`（同版本只留一份，最多 5 个）。

## 4. VERSION 与分支约定

- **两份版本号，互相独立，别混：**
  - 根 `VERSION` = 服务端 / 面板版本（当前 `3.0.1`）。
  - `Client/VERSION` = 客户端版本（当前 `2.8.17`）。
- 版本号**只有一个读取来源**：托管副本旁边的 `VERSION`（`install.sh` 的
  `panel_ver`）。跨目录"借"版本号会报出错误版本，比不报更糟。
- `install.sh client` / `bin/xray_install.sh` 报的是各自安装根的真实状态；
  `kctl.sh version` 依次看 `$ROOT/VERSION` → `$ROOT/Client/VERSION` →
  仓库旁 `VERSION`，再报内核 `xray version` 的首行。
- **发布分支只有 `main`。** 所有 raw 地址、`REPO_RAW_DEFAULT`、CDN 镜像都指向
  `main`；`pcc/2.1-min-fixes` 是历史分支，不作为发布源。
- 提交信息风格：`type(scope): 中文摘要`（`feat(kctl):` / `fix(kctl):` /
  `test(e2e):` / `chore(sanitize):`），正文写"为什么"与实测结论。
- 改版本号的时机：功能/修复随当次提交改 `VERSION`（服务端）或
  `Client/VERSION`（客户端）；**客户端改了代码就必须重打发布包**，否则
  安装器发的是旧包（`tools/prepush_check.sh` 4b 会抓）。

## 5. 谁能跑、跑在哪种机器上

- Linux + systemd 是"完整能力"的前提；容器/CI 里没有单元，`kctl.sh` 只是
  不重启服务、不以端口监听判成功（写 `service:"not-managed"`），不是故障。
- 服务端脚本默认根 `/root/catmi/xray`，可用 `XRAY_BASE` 覆盖到沙箱
  （如 `XRAY_BASE=/tmp/xr-verify`）。**沙箱里绝不碰生产单元**——判据见
  PCC-INTEGRATION.md §10。
- 测试/实验请显式设 `X_NO_SHARE_SUBSCRIBE=1`：批量生成会去"确保一条覆盖全部
  节点的订阅"，分享服务是远端服务，它不知道你在沙箱里（2026-10-16 生产分享
  服务被测试堆了 20 条无效记录，就是这么来的）。

## 6. 测试与验证（**本仓库没有 `tests/` 目录**）

先纠正一个常见误解：本仓库的 `tests/` **不存在**（`ls tests` 无此目录，git 里
也没有；`mihomo--core/tests/` 才有）。这里没有 `pytest`/`run-all` 入口，
能跑的东西全在 `tools/`（服务端）与 `Client/tools/`（客户端），组合闸门是
`tools/prepush_check.sh`。

| 命令 | 验什么 | 依赖 | 备注 |
|---|---|---|---|
| `bash tools/check_libs.sh` | 主力套件：`conf/lib/*` 契约、协议生成、证书/命名/分享/卸载/文档断言 | bash ≥4、`python3`、`jq`、`openssl`、可选 `xray`（无内核时相关组跳过/说明） | 单次数分钟；内部已 `export X_NO_SHARE_SUBSCRIBE=1`，不碰生产 |
| `python3 tools/check_wiring.py` | 幽灵函数：从用户入口出发的 source/调用可达性 | `python3` | 秒级；退出码 0 = 无幽灵 |
| `python3 tools/ui_probe.py --repo .` | 真 pty 跑面板：每屏是否渲染、stderr 有无报错、非法输入是否崩 | `python3`（pty） | 不联网；抓到过 unbound variable 类问题 |
| `python3 tools/pty_journey.py` | 菜单旅程（按键序列走完整流程） | `python3` | 依赖 `ui_probe` 同套判定 |
| `bash tools/e2e_protocols.sh [--keep]` | 两进程真链路：源站 ← 客户端 socks ← 服务端入站，`curl` 拿到 token 才算过 | `xray` 二进制、回环、高位空闲端口、`curl` | 配置由 `tools/e2e_configs.py` 生成 |
| `bash tools/e2e_journey.sh` | 用户真实路径：建节点 → 分享链接 → 客户端配置，两条投影交叉核对 | `xray`、`openssl`（脚本自签证书）、可写 `/tmp` | 覆盖"服务端自测通、客户端投影漂移" |
| `bash tools/port-check.sh` | 全局端口体检：冲突 / 悬空转发 / 缺失监听 / 被非代理进程占用 | `ss` 或 `/proc/net/*` | 只读 |
| `bash tools/server-interactive-test.sh` | 服务端脚本交互回归 | `python3`/pty | — |
| `bash tools/check_preset_install.sh` | `install-preset.sh` 契约：`--preset` / `--profile` / `--cdn` / `--json` / 幂等 / 无系统接管 | `bash`、`python3`、可选 `xray`（沙箱真建节点） | 真建节点在临时沙箱；本机只读可跑 `--help` / `--list-profiles` |
| `bash tools/prepush_check.sh <候选目录> [测试目录]` | **组合闸门**：bash/python 语法、shellcheck -S error、SIGPIPE 早退管道、`__pycache__`/私钥/凭据泄漏、候选==被测、客户端发布包与源码一致、`check_libs.sh`、`ui_probe.py`、本机 `xray` | 上述全部 + 可选 `shellcheck` | 退出码 0 才允许推；非 0 **不要推** |
| `bash Client/tools/selftest-*.sh` / `selftest-*.py` | 客户端：架构、兼容、分组、面板 DOM/CSS/鉴权、代理链路 | `python3`、`bash`、部分需 `xray`/浏览器 | 见 `Client/tools/` 文件名 |

环境依赖清单（缺了就只跑能跑的部分，别硬造"全绿"）：

- 必需：`bash` 4+、`python3` 3.8+、`curl`、`timeout`、`grep/sed/awk`、`jq`（`check_libs`）。
- 有条件：`xray` 内核（E2E、配置校验、REALITY 密钥生成）、`openssl`、
  `nginx`（站点相关断言）、`shellcheck`（prepush 静态检查）、`ss`（端口体检）、
  `systemd`（服务控制类断言）、root（改单元/写 `/etc`）。
- 无内核时 `kctl.sh server config validate` 会如实返回 `supported:false` +
  原因，不当成"配置坏了"。

> 如果以后要引入 `tests/`：保持 `prepush_check.sh` 的入口不变（它现在只认
> `tools/check_libs.sh` 与 `tools/ui_probe.py`），或同步改 prepush，否则闸门
> 会静默漏测。
