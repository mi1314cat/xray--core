# AGENTS.md — xray 内核封装

> 项目级规矩。全局规矩（`~/.dsh/AGENTS.md`）优先。示例值一律 `example.com` / `198.51.100.10`。

## 这个仓库是什么
xray 内核的封装：节点生成（REALITY/TLS/xhttp/ws/grpc…）、终端面板、kctl 机器接口、routing 静态闸门。

## 机器接口（PCC 只认这个）
```
bash kctl.sh <命令> --json      # 单行 JSON 信封：{ok,code,message,data,meta:{schema:1}}
```
退出码：`0` 成功 / `1` 内部错 / `2` 参数错 / `3` 不支持 / `4` 未找到 / `6` 超时 / `7` 依赖缺失。
**能力表不许撒谎**：`capabilities.data.commands[X].supported` 必须等于"现在真的能用"，做不到就报 false + reason。

## 怎么测
- `bash tools/check_libs.sh`（库函数自检）
- `python3 tools/check_wiring.py`（幽灵函数/未定义调用）
- `bash tools/check_capability_truth.sh`（能力表真值）
- `bash tools/check_routing_single.sh <confdir>`（routing 唯一性硬闸门）
- `bash tools/check_fallback_local.sh`（fallbacks 多路，不联网）
- `bash tools/check_stats_switch.sh`（stats 开关）
- `bash tools/check_value_labels.sh`（schema 枚举的显示标签 `value_labels`，值不变）
- `bash tools/check_preset_install.sh`（`install-preset.sh` 契约：`--preset`/`--profile`/`--cdn`/`--json`）
提交前总闸门：`bash tools/prepush_check.sh <候选目录>`。

真机验证在**测试服务器**上做（`ssh <测试机>`），不要在开发工作站跑批量/长时间测试。

## 架构里不明显的地方
1. **confdir 是 Override 语义**：`xray -confdir` 合并多文件时，**后加载的片段只要带 routing 就把前面整份 routing 覆盖**。所有 routing 只许放一份。
2. `fallbacks` 只在 **TCP+TLS** 入站上有意义；REALITY 有自己的 `realitySettings.target`，两套不许混用。
3. VLESS 的 `decryption`（ML-KEM）与 `fallbacks` **内核级互斥**，同时给会起不来。
4. 节点 `node_key` 是**文件名**（`x.json`），对外的 `tag` 才是名字 —— PCC 侧要经归一化。

## 五个通用黄金规则
1. **验证后才说完成。** 改业务逻辑跑测试，改界面真打开看。
2. **跟随周围代码。** 模仿已有文件的命名与结构。
3. **最小改动。** 不做顺手重构，不新增未经同意的依赖。
4. **大错之前先问。** 改公共接口（kctl 命令/回执形状）、删数据、改安装器 —— 先出计划。
5. **每个绿灯就提交。** 完成一个可验证的小步就 commit。

## 红线
- `git commit -F 文件`（`-m` 里带反引号会被 shell 执行）。
- 提交前跑仓库自己的检查器；示例一律用占位符，**不许**真实 IP/域名/凭据。
- kctl 的`--json` 输出必须单行、可被 `jq` 解析；日志一律走 stderr。
