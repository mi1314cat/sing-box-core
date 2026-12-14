# AGENTS.md — sing-box 内核封装

> 项目级规矩。全局规矩（`~/.dsh/AGENTS.md`）优先。示例值一律 `example.com` / `198.51.100.10`。

## 这个仓库是什么
sing-box 内核的服务端封装：11 个协议模块、客户端产物规范、kctl 机器接口（含 6 协议非交互建节点与删节点）。

## 机器接口（PCC 只认这个）
```
bash kctl.sh <命令> --json      # 单行 JSON 信封：{ok,code,message,data,meta:{schema:1}}
```
退出码：`0` 成功 / `1` 内部错 / `2` 参数错 / `3` 不支持 / `4` 未找到 / `6` 超时 / `7` 依赖缺失。
**能力表不许撒谎**：`capabilities.data.commands[X].supported` 必须等于"现在真的能用"，做不到就报 false + reason。

## 怎么测
- `python3 tools/check_node_create.py --root <安装根>`（schema→create→校验→remove 全回路）
- `bash tools/check_share_links.sh`（分享链接产物）
- `bash tools/check_server_stats.sh`（stats/clash_api 开关）
- `bash tools/check_preset_cli.sh [--root DIR] [--no-kernel]`（preset 非交互生效回归：内核解析器 ↔ schema.presets 逐条对照 + 真机 create 回路）
- `bash tools/check_preset_install.sh --root DIR [--cert-dir DIR]`（install-preset.sh 契约 §8/§9.4/§10.5 自测：⑬–⑰ 是 `--profile` 一整套；⑩⑪ 需要可信证书目录，没有则 SKIP；清理只删本脚本自己建的 tag）
- `python3 tools/gen_version.sh`（版本号）

真机验证在**测试服务器**上做（`ssh <测试机>`），不要在开发工作站跑批量/长时间测试。

## 架构里不明显的地方
1. **schema 按协议生成**：字段 = 该协议真的会读的 `SB_ARG_*`，`default` 必须等于 create 实际发的值。
2. 删节点走 `lib.sh::sb_delete_node_by_tag`（唯一清理实现，交互菜单与非交互共用）。
3. 这个构建**未编译 `with_v2ray_api`**：拿不到 per-inbound 计数，`clash_api` 只能给整机聚合（不许美化）。
4. `out/out/` 是历史嵌套坑：恢复/摊平时要落到 `out/` 顶层。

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
