# 维护者手册（MAINTAINER）

> 给要动这个仓库的人：每个常见改动"改哪 / 跑什么 / 怎么验"，以及那些
> **已经踩过、别再踩**的坑。所有命令都在仓库根执行。
> 背景见 [PROJECT.md](PROJECT.md)、[PCC-INTEGRATION.md](PCC-INTEGRATION.md)。

## 0. 动手前的三条纪律

1. **先做沙箱，再上真机**：`export XRAY_BASE=/tmp/xr-lab`（服务端根）、
   `X_NO_SHARE_SUBSCRIBE=1`（测试不碰生产分享服务）、`KCTL_SANDBOX=1`
   （让 `kctl.sh` 判定为沙箱，绝不重启生产单元）。
2. **改完必须跑闸门**：`bash tools/prepush_check.sh <候选目录> [被测目录]`，
   退出码 0 才推。它串了语法、shellcheck、SIGPIPE 早退管道、泄漏、候选==被测、
   发布包一致性、routing 唯一性（`check_routing_single.sh`，confdir 是 Override
   语义，见 §8.5）、`check_libs.sh`、`ui_probe.py`。
3. **示例只用占位**：服务器 `198.51.100.10`、域名 `example.com`、RFC 5737 网段。
   真实 IP/域名/凭据一律不许进仓库（历史上有过，后来专门清洗过多轮）。

## 1. 场景清单

| 场景 | 改哪（主） | 跑什么 | 怎么验 |
|---|---|---|---|
| 新增协议 | `conf/lib/preset.sh`、`node_build.py`、`nodes.py`、`to_mihomo.py`、菜单/文档 | `check_libs.sh`、`check_wiring.py`、`e2e_protocols.sh` | 沙箱建一个节点 → `xray run -test` → 分享链接/客户端投影都对 |
| 改 REALITY 密钥生成 | `conf/mknode.sh`、`conf/batch.sh`、`node_build.py`、`deploy.py` | `check_libs.sh`、mknode 非交互 | `x25519 -i` 公私钥一致、链接 `pbk` 对、环回真连 |
| 加 kctl 能力 | `kctl.sh`（`cmd_*` + dispatch + `capabilities`） | `bash -n`、沙箱/真机各跑 capabilities | 没装时报 `supported:false` + 原因；装了必须真能用 |
| 改菜单 | `xray-panel.sh`、`conf/lib/ui.sh`、子脚本、README | `ui_probe.py`、`pty_journey.py` | 每屏渲染、stderr 无报错、误操作不崩 |
| 发版 | `VERSION` / `Client/VERSION`、客户端发布包 | `prepush_check.sh`、客户端 selftest | 包内版本/内容与源码一致，只推 `main` |
| 改安装/落地 | `install.sh`（`kctl_land` / `run_server` / `run_client`） | 空安装 + 已装升级 + 断网三路 | `kctl.sh version --json` 能跑，失败不影响安装 |

---

## 2. 新增协议

**改哪**

- `conf/lib/preset.sh`：`x_preset_protocols`（约 540 行）加协议 id；
  `x_preset_count`/`x_preset_list`（约 408/430）补预置行；显示名/用途注解。
- `conf/lib/node_build.py`：`build()`（约 676）的协议分支；传输/安全白名单
  （REALITY 只允许 raw/xhttp/grpc，见文件头 48/102；`_check_reality` 约 419）；
  `flow` 只能在裸 TCP。
- `conf/lib/nodes.py`：`build_share_link()`（约 847）—— scheme 与 query 字段
  （`socks`→`socks5://`、`hysteria2://` 等映射就在这附近）。
- `conf/lib/to_mihomo.py`：mihomo 客户端投影。**漏这里 = 服务端自测通、客户端不通。**
- 需要客户端产物时：`conf/lib/products.py` / `hy2_products.py`。
- 菜单与文案：`conf/mknode.sh` 的 `_mk_proto_hint`、`conf/batch.sh` 档位、
  `xray-panel.sh` 分组说明、README 的面板表格。
- **`kctl.sh` 不用改**：协议清单与白名单都从 `conf/lib/preset.sh` 现取，
  在适配层再抄一份必然漂移。

**跑什么**

```bash
for f in conf/mknode.sh conf/batch.sh; do bash -n "$f" || exit 1; done
bash tools/check_libs.sh          # 语法门禁 + 预置矩阵 + 分享/投影契约
python3 tools/check_wiring.py     # 新函数是否真的从入口可达（别造幽灵）
bash tools/e2e_protocols.sh       # 要真内核；两进程真链路
```

**怎么验**（沙箱）

```bash
export XRAY_BASE=/tmp/xr-lab X_NO_SHARE_SUBSCRIBE=1
bash conf/mknode.sh --proto <id> --tier cdn --port 30443 \
     --domain example.com --json --yes          # stdout 单行 JSON
# data 里：config / share（分享链接）/ verified（内核复验过没有）
xray run -test -confdir /tmp/xr-lab/conf        # 期望 Configuration OK.
python3 conf/lib/nodes.py /tmp/xr-lab/conf json # 节点表（链接看上面 data.share）
```

判据：退出码 0、`config` 文件真的在、内核 `Configuration OK.`、链接 scheme/
`pbk`/`sni` 正确、`to_mihomo` 产物能被 mihomo 解析。只过 `-test` 不算通 ——
真连一次（`e2e_protocols.sh` / `e2e_journey.sh`）。已知内核差异（hysteria2 的
inbound 是 `hysteria`+`settings.version=2`、SS2022 密码长度 24/44、
`allowInsecure` 已移除）见 `docs/e2e-rn.md`。

---

## 3. 改 REALITY 密钥生成

**改哪**

- `conf/mknode.sh`：`_mk_reality_keypair` / `_mk_reality_pubkey`（约 60-120）。
  取值顺序写死在那里：显式参数（`--reality-key/--reality-pub`、`MK_REALITY_*`、
  `X_BATCH_REALITY_*`）→ 只给私钥则 `x25519 -i` 推公钥 → 内核现生成 →
  都拿不到返回 1（交互回退手抄，非交互报错）。
- `conf/batch.sh`（约 875-905）：批量路径的同款实现。
- `conf/lib/node_build.py` `_check_reality`：私钥合法性/必须有 target 的护栏。
- `conf/lib/deploy.py`：`_xray_bin()` 的候选顺序、私钥→公钥推导。

**兼容点**（改解析必看）：26.x 把公钥打成 `Password (PublicKey):`，老版本是
`PublicKey:` —— awk 要同时认；私钥既可能是内容也可能是文件路径。

**跑什么 / 怎么验**

```bash
xray x25519 -i "$PK"                 # 与配置里 privateKey 推出的公钥应逐字一致
bash conf/mknode.sh --proto vless --preset 1 --port 30443 \
     --domain example.com --tier cdn --json --yes   # vless 预设 1 = 裸 TCP+REALITY+Vision
# 从分享链接里取 pbk，与实际公钥比对；再环回真连（e2e_journey / e2e_protocols）
```

已知坑：REALITY 的伪装站点 `target` **不是随便填**——同一份配置
`www.cloudflare.com:443` 环回 200，`www.microsoft.com:443` 握手不完成；
字段名是 `target` 不是 `dest`。详见 `docs/HANDOVER-known-issues.md`。

---

## 4. 加一个 kctl 能力

**改哪**（全在 `kctl.sh`）

1. 写 `cmd_xxx()`：参数用 `_need_val`（别写 `shift 2`，只剩一个参数时会原地死循环）；
   只读命令**拒绝多余参数**（静默忽略 = 调用方以为改了行为）。
2. 在文件末尾的 `case "$CMD"` 里挂上分发（`server node|config|service|client` 各一层）。
3. 在 `cmd_capabilities` 里加条目，并把 **`supported` 的真实判据**写在同一处
   （文件存在？命令能跑？内核在？）。没有判据就报 `true` 是禁止的。
4. 失败走 `_json_fail <CODE> <msg> <data> <exit>`；成功走 `emit`。退出码按
   PCC-INTEGRATION.md §4。

**跑什么 / 怎么验**

```bash
bash -n kctl.sh
XRAY_ROOT=/tmp/does-not-exist bash kctl.sh capabilities --json   # 未安装：别崩
XRAY_ROOT=$PWD            bash kctl.sh capabilities --json       # 已装/沙箱：判据对不对
XRAY_ROOT=$PWD            bash kctl.sh <新命令> --json
```

判据：`--json` 时 stdout 只有一行 JSON（人类输出全在 stderr）；未安装时
`supported:false` 且 `reason` 说人话；已安装时同一命令能真跑通；错误码能区分
参数/不支持/不存在。PCC 侧**不用改**就能看到（能力缓存 30s，可强制 refresh）。

---

## 5. 改菜单

**改哪**

- `xray-panel.sh` 主菜单（`main_menu()`，当前 **8 项**、提示符 `[0-8]`）。它是
  `kctl.sh` 的**薄壳**：节点/升级/服务/日志/能力都经 `kctl.sh --json`，建节点转
  `conf/mknode.sh`，第 8 项「按预设安装」转 `install-preset.sh --profile`。
  **编号连续**——历史上主菜单报 22、子菜单报 25，同机两个数对不上；删项时后面的
  整体前移。新增项必须同步提示符范围与 `case` 分支。
- 子菜单在同一个文件里：创建节点 `[0-3]`、服务与配置 `[0-5]`、升级 `[0-4]`、
  日志 `[0-3]`。
- `conf/lib/ui.sh`（`ui_pick`/`ui_menu`/`ui_table_print`）、`conf/lib/print.sh`。
- 对应子脚本 `conf/*.sh` 的 `menu` 分支；同步 README 的面板表格。

**跑什么 / 怎么验**

```bash
python3 tools/ui_probe.py --repo .      # 真 pty：每屏渲染 / stderr 无报错 / 误操作不崩
python3 tools/pty_journey.py            # 按键序列走完整流程
```

红线：**不要写裸早退管道**（`cmd | head -1`）—— stdout 是数据通道（分享链接/
订阅内容），SIGPIPE 141 会把输出截成半截；所有 UI 提示走 `>&2`。
`prepush_check.sh` 第 2 步专门抓这个。

---

## 6. 发版

**改哪**

- 服务端/面板：根 `VERSION`（当前 `3.0.1`）。
- 客户端：`Client/VERSION`（当前 `2.8.17`），并且**只要改了 `Client/` 下会被
  打进包的文件，就必须重打发布包**：

```bash
bash Client/tools/make-release.sh   # 重打 xbd-client.tar.gz / .tar.xz + 两个 .sha256
```

**跑什么**

```bash
bash tools/prepush_check.sh /tmp/clean-clone .    # 候选=干净 clone，被测=当前工作树
```

**怎么验**

- 发布包内 `VERSION` == `Client/VERSION`；包内每个文件与源码逐字节一致；
  源码里该进包的文件一个没漏（prepush 4b）。
- 推 `main` 后：`curl -fsSL <raw>/VERSION` 与仓库一致；
  `bash install.sh update-panel` 后 `bash /root/catmi/xray/kctl.sh version --json`
  报新版本；`bash install.sh panel-status` 显示当前版本与备份。
- 版本号只认**自己旁边**的 `VERSION`：`install.sh` 的 `panel_ver` 只看托管副本
  同目录那份；跨目录"借"会报错版本。

---

## 7. 改安装/落地

**改哪**：`install.sh` 的 `kctl_land`（约 503）、`run_server` 里的调用（约 626）、
`run_client` 里的调用（约 658）、`_get/_fetch/_local_find` 的取文件策略。

规矩：`kctl_land` 必须在 `exec` 进面板**之前**（exec 之后进程变成面板，不会
回头调 install.sh）；失败只 `warn`、绝不删旧文件、绝不让安装失败；取回内容要
`bash -n` 且拒绝 404 页面（GitHub 的 404 是纯文本 `404: Not Found`，只挡 HTML
挡不住）。

**怎么验**：三路都走一遍——空前缀全新安装、已装机器 `install.sh update-panel`、
`install.sh client update`；断网时确认"退回本地 + 明确提示"，不卡住。判据：
`$SRV_ROOT/kctl.sh` 在且可执行、`kctl.sh version --json` 能跑、退出码 0。

---

## 8. 已知坑

### 8.1 老安装没有 `conf/verify.sh` → create 直接 restart

`kctl.sh server node create` 的受管安装分支有两种收尾：有 `verify.sh` 走
`bash conf/verify.sh restart`，**没有就 `systemctl restart xrayls`** 再复核端口
（commit `5fa8c80`）。日志会打 `[提示] 没有 conf/verify.sh：直接 systemctl restart xrayls`。
这不是 bug：只写片段不重启 = "建了但没生效"。重启失败或端口确认不在听 →
`INTERNAL`/1；判定不了（无 netlink）→ 打警告、如实说测不了，**不凭空判死**。

### 8.2 `node.sh` 缺失 → remove 不可用（且能力表必须承认）

`server node remove` 的真实前提是 **`conf/node.sh` 存在**（删除动作全在它里面），
判据在 `cmd_capabilities`：`[[ -f "$ROOT/conf/node.sh" ]]`。RN 精简安装
（`install.sh` 不铺 `conf/`）就没有它 → 能力表 `supported:false` +
`reason:"缺少 conf/node.sh（删除入口）"`，调用回 `UNSUPPORTED`/3。
**禁止**用"`conf/` 目录存在"推断 remove 可用（commit `ff91968`：能力表撒谎比
不支持更糟，PCC 会以为删成功了）。

### 8.3 `conf/lib` 缺失 → `ModuleNotFoundError: node_build`

按设计 `conf/mknode.sh` 与 `conf/lib/*` 必须由**内核安装器**落到
`$ROOT/conf/`；面板自己把 `conf/lib` 取到 `/tmp` 缓存只够面板菜单跑，
`kctl.sh` 是按绝对路径读安装根的，**缓存救不了它**。

RN 实测缺过 `conf/lib`。`conf/lib/deploy.py:33` 顶层 `import node_build`，
`mknode.sh`/`batch.sh` 任何走 deploy 的路径都会直接炸：

```
ModuleNotFoundError: No module named 'node_build'
```

判据（一条命令）：

```bash
python3 -c 'import sys; sys.path.insert(0, "conf/lib"); import deploy; print("lib ok")'
```

修法：把**整份** `conf/lib/` 补齐到 `$ROOT/conf/lib/`（至少要 `deploy.py
node_build.py to_mihomo.py nodes.py share_meta.py preset.sh` 等，按需 fetch 的
完整清单见 `conf/batch.sh:194-212` 的注释），或让安装器按设计铺全。别只手补
`deploy.py` —— 下一个 import 还会缺。**这是安装链问题，不是配置问题。**

### 8.4 pre-push 钩子与 `main` 的规矩

- 本仓库**没有** pre-push 钩子（`.git/hooks/` 只有 `*.sample`，`core.hooksPath`
  未设置）。"推上去自动会验"是假的 —— 闸门是**手动**的：
  `bash tools/prepush_check.sh <候选> [被测]`，**退出码 0 才推**。
- 候选目录必须与"跑过测试的那份"逐字一致（第 4 步 diff）。唯一显式豁免是
  `conf/share_client.py`（实验桩，每次打 warn），别扩大豁免范围。
- 只推 `main`。`pcc/2.1-min-fixes` 是历史分支，不作为 raw/发布源。
- 发布包忘重打、`__pycache__`/私钥/凭据被带进树、裸早退管道 —— prepush 都会红，
  红就是不要推，不是"先推了再说"。

### 8.5 只能有一份 routing 文件（confdir 是 Override 语义）

`xray -confdir` 合并多个片段时，**`routing` 是整份替换**：按文件名顺序，后面加载的
片段只要带顶层 `"routing"`，就把前面整份 routing 覆盖掉 —— 不是把 `rules` 合并。
上游报告：[XTLS/Xray-core#4593](https://github.com/XTLS/Xray-core/issues/4593)
（原文 "overwrites the whole array by the last file where routing rules mentioned"）；
任务背景引用的 [#1381](https://github.com/XTLS/Xray-core/issues/1381) 是同族的
"配置热控制"讨论，相关还有 [#6642](https://github.com/XTLS/Xray-core/issues/6642)。

后果：一条新片段带了 `routing` → `conf/out-routing.json` 的整机分流被**静默替换** →
节点看着在跑、`xray run -test` 依然 `Configuration OK.`、分流/绕过全错。这是
"静默灾难"，不是"多写了点配置"。

规矩：

- routing 只放 `conf/out-routing.json` **一份**；别的片段用的规则必须并进它。
- 别写空 `"routing": {}` / `{"rules":[]}` 的片段：实测它**同样**触发 Override，
  只要文件名排在持有规则的那份之后，就会把 `rules` 整份清空（合并后 = 0 条）。
- `conf/fd/xrayserver-reverse.sh` 也只写 `conf/out-routing.json`，找不到就报错退出
  （以前"找最后一个带 routing 的文件"是错的：那份不一定最后加载，写进去会被覆盖）。
- `-confdir` 只读**顶层** `*.json`，不递归子目录（本机 26.11.9 实测）；放进
  `conf/fd/*.json` 的 routing 等于没写。

验证（不依赖网络，可在 check 阶段跑）：

```bash
bash tools/check_routing_single.sh                          # 仓库 conf/
bash tools/check_routing_single.sh /root/catmi/xray/conf    # 真机 confdir
```

判据：非空 routing 文件 > 1 → 红；空 routing 排在 owner 之后 → 红；本机有内核时用
`xray run -dump -confdir` 把合并后的 `routing.rules` 条数与唯一那份 routing 文件的
条数比对，不一致 → 红。没有内核（或 conf 顶层没有 JSON）时只做静态计数，并**明确
注明"未做 dump 校验"**，不假装验过。已挂进 `tools/prepush_check.sh` 第 4d 步，
**阻断**。

### 8.6 其它

- `scripts/` 是空目录，git 不跟踪空目录：放进去的东西**不会被提交/分发**。
- `server node create` 的退出码与契约有偏差：`CONFLICT`→4、`TIMEOUT`→6；
  调用方优先读 `code` 字段（见 PCC-INTEGRATION.md §4）。要修改 `kctl.sh`，
  属于代码改动，需单独评审。
- 版本号双源：根 `VERSION`（服务端 3.0.1）/ `Client/VERSION`（客户端 2.8.17），
  改错文件的表现是"更新检查永远显示旧版本"。
- 沙箱纪律：`XRAY_BASE` 必须显式设；测试绝不碰生产分享服务
  （`X_NO_SHARE_SUBSCRIBE=1`）。2026-10-16 生产分享服务被测试堆了 20 条无效
  订阅，时间戳正对测试轮次。
- `conf/lib/__pycache__` 存在是正常的，但**不要提交**（`.gitignore` 已挡；
  prepush 也会抓）。
