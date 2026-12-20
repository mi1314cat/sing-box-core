# sing-box-core 生态位与协作说明

> 本文描述 `sing-box-core`（SB-Panel）在 PCC 生态中的角色、目录边界、与 PCC 的关系，以及可被其他组件复用的公共能力。
> 事实以仓库代码为准；更细的接口/维护细节见 [PCC-INTEGRATION.md](../PCC-INTEGRATION.md)、[PROJECT.md](../PROJECT.md)、[MAINTAINER.md](../MAINTAINER.md)。

## 1. 角色定位

`sing-box-core` 是 sing-box 内核的**服务端节点面板 + 客户端配置生成 + 分享链接分发**实现，供人工面板与 PCC 自动化共用同一套落地代码。

- **单内核、单 systemd 服务**：`sing-box.service`，不为协议单独开服务。
- **多协议多文件合并**：节点配置落在 `$SRV_ROOT/config/`，由 `sing-box -D $SRV_ROOT -C $SRV_ROOT/config run` 合并加载。
- **协议模块化**：11 个协议模块（vless/vmess/trojan/shadowsocks/hysteria2/tuic/anytls/shadowtls/naive/snell/reality）各自独立在 `src/conf/<proto>.sh`，共享逻辑在 `src/conf/lib.sh`。
- **两种安装形态**：服务端（默认 `$SRV_ROOT=/root/catmi/sing-box`）与客户端（默认 `$CLI_ROOT=/opt/sb-client`）。
- **PCC 适配层是薄层**：`kctl.sh` 只做参数校验 → 调已有脚本/读已有产物 → 输出 JSON，不实现协议生成/配置合并/证书逻辑。

## 2. 目录 / 子模块地图

| 路径 | 职责 |
|---|---|
| `install.sh` | 一键入口：取码/环境/安装/更新/卸载交接；自带最小端口放行封装（可联动 catSafety）。 |
| `install-preset.sh` | 无交互按预设/`--profile` 安装入口（PCC 与面板共用）。 |
| `kctl.sh` | PCC Core CLI 适配层（`--json` 契约），仓库根单独落地。 |
| `src/sing-box.sh` | 服务端面板主入口与 CLI 分派（`init/check/reload/restart/status/list/node/batch/artifacts/menu`）。 |
| `src/conf/lib.sh` | 共享库：参数提问、端口、写盘、校验、`SB_ARG_*`、批量能力。 |
| `src/conf/<proto>.sh` | 11 个协议模块，每个提供 `add/list/del`。 |
| `src/conf/batch.sh` | 全协议一键生成与 `wipe`。 |
| `src/conf/core.sh` | sing-box 内核安装/更新/卸载。 |
| `src/conf/share.sh` / `src/conf/share_client.py` | 分享链接适配层；存储与生命周期归公共 `proxy-share-service`（provider=`sing-box`）。 |
| `src/conf/artifacts.sh` | 客户端产物查看（JSON/YAML/链接/合并），只读。 |
| `src/conf/cdn*.sh` / `src/conf/cdn_*.py` | CDN / Nginx 前置辅助。 |
| `src/conf/uninstall.sh` | 服务端卸载。 |
| `src/client/client.sh` | 客户端面板（独立脚本，不 source 服务端 lib）。 |
| `src/client/to_sb.py` / `src/client/sub_server.py` | 订阅/分享链接转 sing-box 配置、局域网配置分发。 |
| `presets/*.conf` | 默认值与 profile 组合（`defaults.conf`、`profiles.conf`）。 |
| `tools/` | 版本生成与离线自检脚本（如 `gen_version.sh`、`check_preset_*.sh`、`check_share_links.sh`）。 |
| `docs/` | 项目/维护/PCC 集成文档。 |

安装落地时 `src/conf/*` **平铺**到 `$SRV_ROOT/conf/`（不是 `conf/src/conf/`）；运行态配置目录是 `$SRV_ROOT/config/`（`conf`=脚本，`config`=节点 JSON）。

## 3. 与 PCC 的关系

- PCC 通过 `kctl.sh` 调用 SB 能力，按 `--json` 信封与退出码/`code` 判断结果；`supported` 由运行时前置条件判定，不是静态声明。
- 节点创建/删除、状态/校验/导出等能力由 SB 原生脚本执行，PCC 不复制协议生成逻辑。
- 预设安装由 `install-preset.sh --profile ... --json` 提供机器可读回执，供 PCC/自动化编排。
- 分享能力不在 SB 内自建存储：`share_client.py` 以 `provider=sing-box` 对接公共 `proxy-share-service`；PCC/面板只消费统一分享服务。
- 端口/防火墙不应由各项目各写一套：SB 安装器在需要放行/关闭端口时优先联动 catSafety（owner=`sing-box`），无 catSafety 时回退本机防火墙命令并给出非阻断提示。

## 4. 可复用的公共能力

| 能力 | 入口 | 说明 |
|---|---|---|
| 无交互安装/更新/卸载 | `install.sh server --non-interactive ...` / `install.sh update --non-interactive` / `install.sh uninstall --force [--purge]` | 参数化执行，退出码可用于自动化。 |
| 预设批量安装 | `install-preset.sh --profile <name> [--dry-run] [--json]` | 组合来自 `presets/profiles.conf`，JSON 回执可被编排器解析。 |
| PCC CLI 契约 | `kctl.sh --json ...` | 统一信封 `{ok,code,message,data,meta}`；见 `docs/PCC-INTEGRATION.md`。 |
| 协议模块扩展点 | `src/conf/<proto>.sh` + `src/conf/lib.sh` | 新协议按模块约定接入；批量/预置/参数层复用 lib。 |
| 分享服务适配 | `src/conf/share_client.py` | 纯标准库，固定 `provider=sing-box`，对接公共分享服务。 |
| 端口放行封装（安装器） | `install.sh` 的 `open_port`/`close_port` | 检测 catSafety：`command -v catSafety` 或 `/opt/catSafety/api.sh`；有则 `catSafety port open/close sing-box <port>/tcp`（owner=`sing-box`）；无则回退原有本地防火墙逻辑并一次性提示；catSafety 已安装但调用失败会明确告警，不静默吞错。 |

## 5. 边界与约束

- SB 不实现 PCC 业务编排，不持有 PCC 数据库；PCC 不复制 SB 协议细节。
- 分享存储/生命周期归公共分享服务，不回退到 SB 本地独立分享端口模型。
- 防火墙统一账本/后端归 catSafety；SB 只声明自己需要的端口（owner=`sing-box`），不承担系统级防火墙策略。
- 不在脚本/文档中写死真实域名、IP、token、SSH 端口或主机私密信息。
