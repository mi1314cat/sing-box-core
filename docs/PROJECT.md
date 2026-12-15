# PROJECT — sing-box-core 项目定位与仓库地图

> 本文件是「这个仓库是什么、东西放在哪、怎么装、怎么发版」的事实清单。
> 与它并列的还有两份：`docs/PCC-INTEGRATION.md`（kctl 命令面对接 PCC）、`docs/MAINTAINER.md`（改动配方与已知坑）。
> 三者都以**代码实际行为**为准，写之前请回读对应脚本，不要凭印象补。

---

## 1. 定位

SB-Panel —— 个人 sing-box 的**服务端节点面板 + 客户端配置生成 + 分享链接分发**。

- **单内核、单 systemd 服务**（`sing-box.service`），绝不为协议开独立服务。
- 多协议节点 = `config/` 目录下的**多文件**，由内核 `-C <dir>` 合并加载；
  每个协议模块写自己那一份分片（`vless-01.json`、`hysteria2-02.json` …）。
- 协议模块是一个个独立 bash 文件（`src/conf/<proto>.sh`），全部 `source lib.sh`；
  共享提问/写盘/校验逻辑集中在 `src/conf/lib.sh`。
- 服务端与客户端是**两套安装形态**：服务端落 `/root/catmi/sing-box`，客户端落 `/opt/sb-client`。
- `kctl.sh`（仓库根）是给 PCC 用的**薄适配层**：不实现协议逻辑，只做「参数校验 → 调本项目已有脚本/读已有产物 → 输出 JSON」，删掉它面板照常工作。

## 2. 目录结构（仓库）

| 路径 | 是什么 | 备注 |
|---|---|---|
| `install.sh` | 一键入口：取码 → 环境 → 交接给面板 | 800 行，自带 `open_port`/`put_atomic`/`kctl_land` |
| `kctl.sh` | PCC Core CLI 适配层（`--json` 契约） | 960 行；**不在 `src/` 下**，安装时单独落地 |
| `src/sing-box.sh` | 服务端面板主入口 + CLI 分派 | `init\|check\|reload\|restart\|status\|list\|node\|batch\|artifacts\|menu` |
| `src/conf/lib.sh` | 共享库（3886 行）：提问、端口、写盘、校验、`SB_ARG_*`、批量 | 一切协议的公共地基 |
| `src/conf/<proto>.sh` | 11 个协议模块：`vless vmess trojan shadowsocks hysteria2 tuic anytls shadowtls naive snell reality` | 每个都有 `add\|list\|del` |
| `src/conf/batch.sh` | 全协议一键生成 + `wipe`（清空节点） | `PROTOS` 白名单是「什么算节点」的口径来源 |
| `src/conf/core.sh` | 内核安装/更新/卸载 | `bash conf/core.sh install` 是唯一的非交互内核入口 |
| `src/conf/share.sh` | 分享链接（Server 侧） | 存储与生命周期归**公共** `proxy-share-service` |
| `src/conf/share_client.py` | 公共分享服务的适配层（纯标准库） | `provider=sing-box` 固定写死 |
| `src/conf/artifacts.sh` | 客户端产物查看器（JSON/YAML/链接/合并） | 只读 |
| `src/conf/cdn*.sh / cdn_*.py` | CDN / nginx 前置 | 与 Reality 互斥 |
| `src/conf/uninstall.sh` | 服务端卸载 | `--force` 只赋值不读，四问仍要喂答案 |
| `src/client/client.sh` | 客户端面板（独立脚本，**不 source lib.sh**） | 2731 行，自带 `print_*` |
| `src/client/to_sb.py` | 分享链接/订阅 → sing-box 配置 | |
| `src/client/sub_server.py` | 局域网配置分发服务 | 客户端菜单 19 |
| `src/conf/*.py` | `addr_family` / `outbound_uri` / `to_mihomo` / `cdn_apply` … | 全部纯标准库 |
| `tools/gen_version.sh` | 生成 `VERSION` | `src/` 全文件内容 sha1 前 12 位 |
| `tools/check_share_links.sh` | **唯一可重复跑的真回归** | 见 §6 |
| `design/` | 架构设计稿 | 历史文档，可能滞后 |
| `docs/` | 本目录 | |

**两个不存在的东西**（写文档/提需求时容易想当然）：

- **没有顶层 `share/` 目录**。分享相关代码在 `src/conf/share.sh` + `share_client.py`；
  运行期数据在 `$SB_ROOT/share/shares/`。别去找 `share/` 顶层目录。
- **没有 `tests/` 目录**，也没有测试框架。可执行的验证手段见 §6。

## 3. 安装与更新（重点：`src/conf/*` 是**平铺**到 `conf/` 的）

默认路径（可用环境变量覆盖）：

```
SRV_ROOT=${SRV_ROOT:-/root/catmi/sing-box}     # 服务端安装根
CLI_ROOT=${CLI_ROOT:-/opt/sb-client}           # 客户端安装根
SRC_DIR=${SRC_DIR:-$SRV_ROOT/src-upstream}     # 源码缓存（git 工作树）
```

落地映射（`install.sh do_server` / `rsync_files` / `sync_client` / `kctl_land`）：

| 仓库里的文件 | 装到哪 |
|---|---|
| `src/conf/*`（全部） | **`$SRV_ROOT/conf/` 平铺** ← 注意：没有 `conf/src/conf/`，也不保留 `src/` 这一层 |
| `src/sing-box.sh` | `$SRV_ROOT/sing-box.sh` |
| `src/client/client.sh` | `/usr/local/bin/sb-client` |
| `src/client/to_sb.py`、`sub_server.py` | `$CLI_ROOT/share-state/{to_sb,sub_server}.py` |
| `kctl.sh`（仓库根） | `$SRV_ROOT/kctl.sh`（服务端）/ `$CLI_ROOT/kctl.sh`（客户端侧由 PCC 分发） |
| `install-preset.sh`（仓库根） | `$SRV_ROOT/install-preset.sh` —— 无交互按预设/`--profile` 安装入口，面板主菜单 11 也调它 |
| `presets/*.conf`（`defaults.conf`、`profiles.conf`） | `$SRV_ROOT/presets/` —— 默认值与 `--profile` 三档组合（`DIST_ROOT_FILES`，安装/更新/回滚同一份清单） |
| `tools/check_preset_install.sh`、`tools/check_preset_cli.sh` | `$SRV_ROOT/tools/` —— 预设安装/CLI 自测；随安装器落地，不是 `src/` 的一部分 |
| `VERSION` | `$SRV_ROOT/VERSION` —— **最后写**，原子 rename + 回读校验 |

推论（写代码/文档时必须遵守）：

1. 安装后的脚本里一律写 **`conf/lib.sh`**，不要写 `src/conf/lib.sh`；
   同时兼容两种布局的地方参考 `kctl.sh` 的写法：先试 `$ROOT/conf/x.sh`，再退 `$ROOT/src/conf/x.sh`。
2. `src/conf/` 下的相对引用（`source .../lib.sh`）用的是 `dirname $BASH_SOURCE`，因此平铺后依然成立 —— 这是它敢平铺的原因。
3. 运行时与仓库的目录名是两套：`$SRV_ROOT/conf/`（脚本）vs `$SRV_ROOT/config/`（节点 JSON）。
   **`conf` = 脚本，`config` = 配置**，差一个字母，混了就是灾难。
4. `install.sh` 的 `do_server` 会 `mkdir -p {conf,config,out,backup,share/shares}`，装完的运行态还包含
   `sing-box`（内核二进制）、`cert/`、`.fw-ports`（放行过的端口清单）、`nodes/`（客户端角色才有）。

**更新方式**：`install.sh` **没有 `update` 子命令**（`MODE` 只认 `1|server`、`2|client`、`0`）。
重复执行 `install.sh` 会走 `existing()`：

1. 打印服务状态/版本/节点数；
2. `auto_update` —— **只比对 `VERSION` 一个文件**（先 `curl raw/refs/heads/main/VERSION`，相同就 `return 10` 一个字节都不下）；
3. 有变化才 `git fetch` 到 `$SRC_DIR` + `reset --hard` + `rsync_files`；
4. 落地失败即**中止且不写 VERSION**（回滚语义），最后再进面板。

面板里的「更新管理脚本」（`sing-box.sh` 的 `update_scripts`）是**另一套实现**，别混：

- 它自己 `git fetch/reset $SRV_ROOT/src-upstream`，然后只 `cp src/sing-box.sh` + `cp -rf src/conf/.`；
- **不写 `VERSION`、不落 `kctl.sh`**；落地后跑一次 `sing-box.sh check` 判成功。
- 因此 kctl 要靠 `install.sh` 退出面板后的 `kctl_refresh()` 补一次（只读本地缓存，不联网）。

## 4. VERSION 与分支约定

- `VERSION` = `src/` 下**全部文件**（排除 `*.pyc`/`__pycache__`）内容拼接后的 sha1 前 12 位，
  由 `bash tools/gen_version.sh` 生成。当前值形如 `d431bca4d7ff`。
- 它**只覆盖 `src/`**。因此：
  - 只改 `README.md` / `docs/` / `install.sh` / `kctl.sh` → VERSION 不变 → 已装机器**不会**认为「有更新」。
  - 要让 kctl.sh 的修复到达已装机器，必须让 VERSION 变化（顺带改了 `src/` 里任何文件），
    否则只能靠 PCC 的 `vendor/kctl` 分发链（见 `PCC-INTEGRATION.md` §6）。这是已知设计缺口，别以为是缓存问题。
- 发版分支是 **`main`**：`install.sh` 里写死 `origin main` 与 `raw/refs/heads/main/...`。
  特性分支（例如 `pcc/2.1-min-fixes`）合到 `main` 才算发布；**`main` 落后于远端时以 `origin/main` 为准**（当前 HEAD `b793bcc` 已在 `origin/main`）。
- 提交顺序固定：改代码 → `bash tools/gen_version.sh` → `git add VERSION` → 连同改动一起提交。
  VERSION 忘提交 = 用户永远收不到这次更新（代码在仓库里，但版本探针说「已最新」）。

## 5. 服务端运行形态

```
$SRV_ROOT/sing-box -D $SRV_ROOT -C $SRV_ROOT/config run
```

- `-D` 是工作目录（证书/规则集相对路径的基准），`-C` 是配置目录（多文件合并）。
- 校验有两套口径，别混：
  - **整体**（安装器、面板、`kctl server node create`）：`sing-box check -D $ROOT -C $ROOT/config`；
  - **逐文件**（`kctl server config validate`）：`sing-box check -c <file>`。本版内核不保证目录模式的合并语义。
- 重启即生效：sing-box 不支持 SIGHUP 热重载，`reload` 实际上是 restart。

## 6. `tests/` 能跑什么 —— 现状与替代方案

仓库**没有** `tests/`、没有 CI 测试任务、没有单元测试。真正能跑的检查只有下面这些，
按「能不能发现问题」排序：

| 手段 | 命令 | 能查出什么 |
|---|---|---|
| 分享链接回归 | `bash tools/check_share_links.sh` | 在 `/tmp` 沙箱里用真实 `conf/*.sh` 生成 hy2/vmess 节点并断言链接格式（obfs、alpn、security、mport 字符串化…），再扫 `$SB_OUT_DIR` 的旧产物。退出码 `0`/`1`。**沙箱内带断言的回归** |
| 预设安装契约 | `bash tools/check_preset_install.sh --root DIR [--cert-dir DIR]` | `install-preset.sh` 契约 §8/§9.4/§10.5：`--profile` 一整套（⑬–⑰）、幂等等；⑩⑪ 需可信证书目录，否则 SKIP；只清理自己建的 tag |
| 预设 CLI 回归 | `bash tools/check_preset_cli.sh [--root DIR] [--no-kernel]` | 内核解析器 ↔ `schema.presets` 逐条对照 + 真机 `create` 回路 |
| 语法 | `bash -n kctl.sh install.sh src/sing-box.sh src/conf/*.sh src/client/client.sh` | 拼接错误、未闭合引号。安装器落地前也会对 kctl 跑同样的 `bash -n` |
| 配置合法性 | `sing-box check -D <root> -C <root>/config` | 字段拼错、证书路径不存在、DNS/route 引用缺失 |
| 接口契约 | `SINGBOX_ROOT=/tmp/fake ./kctl.sh <cmd> --json; echo $?` | JSON 结构、`ok/code` 与退出码是否如文档所述 |
| 版本一致性 | `bash tools/gen_version.sh`（看输出是否与 `VERSION` 同值） | 忘了提交 VERSION |

无服务本地验证的具体做法见 `docs/MAINTAINER.md` §6。

## 7. 相关
- 仓库：<https://github.com/mi1314cat/sing-box-core>
- 协议/预置/传输/TLS 的用户向说明在根 `README.md`（60 KB，按主题分节）。
- 示例地址统一用 RFC 5737 文档段：服务端 `198.51.100.10`，域名 `example.com`。
