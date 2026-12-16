# PCC 集成 — `kctl.sh` 契约、真实能力与部署陷阱

> 面向：写 PCC 侧代码、写内核侧 `kctl.sh`、以及被「界面说支持、真机报错」坑过的人。
> 所有"能力是否可用"的结论都来自 `kctl.sh capabilities` 的**运行时判定**，不是常量声明。

`kctl.sh` 是 PCC Core CLI v1.0 的薄适配层，仓库根，约 960 行。三条硬约束写在文件头：
**不实现协议生成/配置合并/证书逻辑**；只做「校验参数 → 调本项目已有脚本或读已有产物 → 输出 JSON」；
随时可删而不影响面板。

---

## 1. 调用约定

```bash
# 服务端建节点（机器可读）
/root/catmi/sing-box/kctl.sh server node create --proto vless --port 23456 \
  --domain example.com --server-addr 198.51.100.10 --json
echo $?
```

- `--json` **在脚本最前面就被摘掉**（早于任何可能失败的逻辑）。原因：找不到安装目录这类早期错误
  也必须输出 JSON，否则调用方只能拿到人类可读的 stderr。
- 不带 `--json` → 人类可读表格（同一份 data 打印成 `k:v`），错误走 stderr。
- 安装根发现顺序：`$SINGBOX_ROOT` → 脚本自身目录 → `/root/catmi/sing-box` → `/opt/sb-client` → `/usr/local/sing-box`。
  显式给了 `SINGBOX_ROOT` 却不像安装根，**直接报错退出，不静默回退**（防止"以为用了 A 实际用了 B"）。
- 角色判定：`$KCTL_ROLE` 优先；`$CLIENT_ROOT/nodes` 存在或 `client.sh + nodes/` → client；`sing-box.sh` → server；否则 `unknown`。
- 其他有用环境变量：`CLIENT_ROOT`（客户端根，沙箱测试用）。

### 1.1 JSON 信封

成功：

```json
{"ok": true, "code": "OK", "message": "created",
 "data": {...}, "meta": {"schema": 1, "project": "sing-box"}}
```

失败：

```json
{"ok": false, "code": "CONFLICT", "message": "端口 23456 已被占用",
 "data": {"port": 23456}, "meta": {"schema": 1, "project": "sing-box"}}
```

`code` 取值固定为：`OK`、`INVALID_ARGUMENT`、`UNSUPPORTED`、`NOT_FOUND`、`CONFLICT`、
`DEPENDENCY_MISSING`、`INVALID_CONFIG`、`TIMEOUT`、`INTERNAL`。

### 1.2 退出码 —— 以 `code` 为准，别只信数字

文件头的旧码表写的是 `0/2/3/4不存在/5冲突/6权限/7缺依赖/8超时/1`，但**代码实际用的是后加的那套契约**，
两者不一致，这是真坑：

| code | 实际退出码 | 含义 | 调用方该怎么处理 |
|---|---|---|---|
| `OK` | 0 | 成功 | 读 `data` |
| `INTERNAL` | 1 | 内部错误 / 校验不通过 | 展示 `message`，不要重试到天荒地老 |
| `INVALID_ARGUMENT` | 2 | 参数缺失或非法（含"选项后面没值"） | 修参数 |
| `UNSUPPORTED` | 3 | 本机/本版本不支持 | **换路或如实报不支持**，不要当失败重试 |
| `NOT_FOUND` | 4 | 指定的节点/文件不存在 | 提示重建 |
| `CONFLICT` | 4 | 端口被占用 / 与已有节点冲突 | **换端口重试**，不是错误 |
| `TIMEOUT` | 6 | 超时（create 为 120 s），新增分片已回滚 | 可重试一次 |
| `DEPENDENCY_MISSING` | 7 | 找不到安装目录等前置缺失 | 先修环境 |
| `INVALID_CONFIG` | 1 | `sing-box check` 未通过 | 把 `data.failures[]` 交给用户 |

即：**`NOT_FOUND` 与 `CONFLICT` 共用 4，`TIMEOUT` 是 6 不是 8**。PCC 侧请按 `code` 分派。

## 2. 命令面

| 命令 | data 形状（字段名即契约） |
|---|---|
| `version` | `{project, project_version, core_version, schema}` |
| `capabilities` | `{schema, role, commands{<cmd>:{supported, since, reason, …}}, prefix{client:"SB_SUBS_PREFIX", server:"SB_SERVER_NAME"}, client_root}` |
| `status [--role server\|client]` | `{role, installed, node_count, units{<unit>:{active, enabled}}, core_version, root}` |
| `client list` | `{node_count, subscriptions[{source_id,name,prefix,url_set,nodes_declared,nodes_found,added_at}], nodes[{tag,source,imported_at}]}`（nodes 最多 200） |
| `client import --url U \| --file F [--prefix P] [--source-id ID] [--dry-run]` | `{source_id, node_count_before, node_count_after, log_tail}`；`--dry-run` 返回 `{dry_run:true, source, prefix, node_count_before, would_call}` |
| `client remove --source-id ID` | `{source_id, removed, nodes_deleted, files_deleted}`；未知来源是**幂等**的：`{removed:false, reason:"source not found (idempotent)"}` 且退出 0 |
| `client check` / `client apply` | `{action, ok, log_tail}` / `{action:"apply", steps:["check","restart"], check_log, restart_log}` |
| `server nodes` | `{node_count, nodes[{id,protocol,port,file}], unreadable_shards?}` |
| `server config validate` | `{kernel, config, valid, cmd:"sing-box check -c <file>", output_tail}`；失败时追加 `failures[{file,output_tail}]`、`checked`、`failed` |
| `server node export [--name TAG]` | `{kernel, secrets_included:false, nodes[{name,protocol,port,config}], skipped_unreadable?}` |
| `server node schema --proto <id>` | `{kernel, proto, protocol_label, fields[], presets[], excluded_args[], meta}`（只读、无需内核二进制） |
| `server node create --proto --port [--domain] [--prefix] [--cert] [--flow] [--server-addr]` | `{kernel, node, protocol, port, config}` |
| `server node create --proto <id> --params JSON` | 同上 + `used_defaults[] / effective{} / overridden_by_flags[] / warnings[]` |
| `server node remove --name <tag>` | `{id, deleted, config, port, port_closed, files_removed, service, log_tail}`；tag 不含时 `NOT_FOUND(4)` |
| `service status\|start\|stop\|restart` | status: `{unit, active, enabled}`；动作: `{unit, action, done}` |

任何未实现的子命令都落到 `*)` 分支：`{"ok":false,"code":"UNSUPPORTED",...}`，退出 **3**。

## 3. 真实能力（读 `kctl.sh capabilities`）

`supported` 是**运行时判定**的，判据就是"前置文件在不在、二进制可不可执行"：

| capability | supported 的条件 | 其它字段 |
|---|---|---|
| `version` / `status` / `capabilities` / `service.control` | 恒 `true` | `since: 1` |
| `client.list` / `client.import` / `client.remove` / `client.check` / `client.apply` | `src/client/client.sh` 存在于安装根 | 缺失时 `reason:"未安装客户端组件"`、退出 3 |
| `server.nodes` | `sing-box.sh` 存在 | 缺失 → `"未安装服务端组件"` |
| `server.config.validate` | `sing-box.sh` 存在 **且** `config/` 是目录 **且** 内核二进制可执行 | `mode:"per-file"`、`argv:["--json"]`；缺内核时 `reason:"未找到可执行的 sing-box 内核二进制"` |
| `server.node.export` | `sing-box.sh` 存在 **且** `config/` 是目录（**不需要内核**，它只读文件名/端口） | `secrets_included:false`、`argv:["--name","--json"]` |
| `server.node.schema` | 服务端组件 **且** 至少一个协议模块 + 同目录 `lib.sh` **且** python3 | `protocols` 只列本机真实存在的模块；不需要内核二进制/root |
| `server.node.create` | 服务端组件 **且** 内核可执行 **且** 协议模块+lib 齐备 **且** `config/` **且** jq/python3 | `protocols` 只列可建协议（`CREATE_PROTOS` 交集本机模块）、`auto`、`argv` |
| `server.node.create.params` | 跟随 `server.node.create` | 未知 key → `INVALID_ARGUMENT(2)`；回执含 `effective/warnings` |
| `server.node.remove` | 服务端组件 **且** `config/` **且** 内核可执行 **且** lib/jq/python3/ss | 幂等：tag 不存在返回 `NOT_FOUND(4)` |

三者行为细节：

**`server.node.create` —— 11 个协议模块全量。**
`CREATE_PROTOS=(vless vmess trojan shadowsocks hysteria2 tuic anytls shadowtls naive snell reality)`，
每个协议都用同一份 `SB_PRESETS` 与协议模块自身的 `SB_ARG_*` 参数层；未知协议仍 `UNSUPPORTED`（退出 3），
`reason` 会列出本机实际支持的列表。流程：参数全量前置校验 → 端口占用检查（`ss -tuln` + 已有 `config/*.json` 的
`listen_port`）→ 把答案塞进 `SB_ARG_*` 调 `conf/<proto>.sh add`（stdin `/dev/null`，`timeout 120`）→
用 `comm` 比对前后分片集合发现"新增的那一个文件" → **再用内核整体复核** `sing-box check -D $ROOT -C $ROOT/config`，
不通过就删掉 → 从落盘 JSON 里读回 `tag`/`listen_port`。
硬保证：`rc=124`（超时）会把新增分片全部删除；"返回成功但没有新增文件"→ `INTERNAL`（拒绝假成功）；
一次产生多于一文件 → `INTERNAL`。

**`server.config.validate` —— 逐文件 `sing-box check -c`。**
本版内核只依赖单文件校验，**不使用** `-C <dir>` 的合并语义（目录模式是 1.12+ 的行为差异，不能当依赖）。
`config/*.json` 逐个跑，全部 `rc=0` 才 `valid:true`；每个文件只保留末尾 400 字节（`VALIDATE_TAIL_BYTES`）。
`config/` 下**没有 `*.json`** 时报 `UNSUPPORTED`（退出 3），而不是 `valid:true` —— 不许把"没校验任何东西"说成通过。

**`server.node.export` —— 只元数据，永不带密钥。**
输出字典只有 `name / protocol / port / config` 四个白名单键；实现上从不读 `users`、`password`、
`private_key`、`short_id`；末尾还有一道 `grep -Eq 'uuid|password|private_key|short_id'` 二次防线，
命中就 `INTERNAL` 拒绝输出（宁可失败也不带出去）。`port` 取 `inbounds[0].listen_port`。

**`remove` 已实现**：`kctl server node remove --name <tag>` 走 `lib.sh::sb_delete_node_by_tag`
（与交互菜单同一份清理逻辑：配置片段 / 客户端产物 / 分享 / 聚合 / 端口 / CDN）。tag 不存在返回 `NOT_FOUND(4)`，
幂等。删除前会按 inbound tag 精确匹配，带服务器前缀的 tag（如 `myserver-vless01-TLS`）也可以删。

## 4. `SB_ARG_*` 参数层：是什么、为什么

**是什么**：调用方不喂"应答串"，而是把**每个提问的答案**放进环境变量 `SB_ARG_<名字>`。
共享 ask 函数在**提问之前**先查一次（`lib.sh:63 sb_arg` / `sb_arg_any`）：有值就直接当用户答案，
不打印菜单、不读 stdin；没值（未设置**或空串**）就走原路径。

`kctl server node create` 实际注入的集合（`kctl.sh:841`）：

```
SB_ROOT SB_CONFIG_DIR SB_OUT_DIR SB_BACKUP_DIR SB_BIN SB_SERVICE      # 路径/服务定位
SB_ARG_CERT SB_ARG_TRANSPORT=tcp SB_ARG_ACCESS_MODE=direct            # 证书/传输/接入方式
SB_ARG_FLOW SB_ARG_MUX=0 SB_ARG_FRAGMENT=0 SB_ARG_ECH=0               # 流控/多路/分片/ECH
SB_ARG_UTLS_FP=chrome SB_ARG_PRESET=none SB_ARG_SERVER_ADDR            # uTLS 指纹/预置/对外地址
SB_ARG_SERVER_NAME SB_NO_NAME_PROMPT=1                                # 节点名前缀（写进节点 tag）+ 关掉前缀提问
SB_ARG_PORT SB_ARG_DOMAIN                                             # 仅在给了时才追加
```

`lib.sh` 还识别（当前 create 没用到，但协议脚本支持）：
`SB_ARG_LISTEN_ADDR`、`SB_ARG_CERT_FILE`/`SB_ARG_KEY_FILE`（复用真证书）、
`SB_ARG_TR_PATH`/`TR_HOST`/`TR_SVC`（传输细节）、`SB_ARG_MUX_MINSTR`/`MUX_MAXSTR`/`MUX_MAXCONN`、`SB_ARG_FRAG_DELAY`。

**为什么这样设计**（三条，别改）：

1. **不用应答串回放。** 菜单顺序会随预置方案/传输/证书分支变化（选 Reality 就不问接入方式、选 CDN 就多问 ECH），
   回放应答必然整体错位 —— `batch.sh` 注释里记着这次事故。命名变量与提问一一对应，错位在结构上不可能发生。
2. **空值 = 走原路径。** `sb_arg` 对空串 `return 1`，所以"没给"和"给了空"是同一件事：
   交互行为逐字不变。`kctl` 侧也照此实现 —— `SB_ARG_PORT`/`SB_ARG_DOMAIN` 只在非空时才追加进 env。
3. **`SB_BATCH` 机制一行不动。** `safe_read` 里 `[[ -n "${SB_BATCH:-}" ]]` 时"打印提示 + 返回默认值"的分支
   原样保留，批量生成（`SB_BATCH=1` + `SB_BATCH_*` 族）与 `SB_ARG_*` 是**两条并存**的通道，互不覆盖。
   新增参数走 `SB_ARG_*`；只要涉及"批量模式下的默认值"仍归 `SB_BATCH_*`。

## 5. PCC 侧对应物

| PCC 侧 | 路径 | 与内核的关系 |
|---|---|---|
| 项目清单/动作 | `manifests/projects/sing-box.json` | `project.roles.server.install_dir=/root/catmi/sing-box`、`service_name=sing-box.service`；`actions[]` 里 `node.create.machine` 调 `kctl server node create`，`node.delete.machine` 调并不存在的 `remove` |
| 探测 | `server/pcc/readers.py` 的 `PROBES[("sing-box", "server"/"client")]` → `probe_singbox()` | 只读，产出 `CoreReport`；`detect_all()` 统一补 `systemctl is-enabled` |
| 分发 | `server/pcc/kctldist.py`（`dist` / `status`） | 把 `vendor/kctl/<project>/kctl.sh` 投到 manifest 的 `install_dir`；同 sha 不覆盖，不同则留 `.bak-<epoch>` 再原子替换；**任何失败只 warn，不让安装失败** |
| 发布产物 | `vendor/kctl/sing-box/kctl.sh` + `vendor/kctl/sources.json` | 原样复制自内核仓库（`sync_vendor_kctl.sh` 只复制与算 sha，**绝不改内容**），`sources.json` 记 commit/sha256/bytes |
| 同步脚本 | `scripts/sync_vendor_kctl.sh` | 内核仓库工作树**脏就拒发**；产物改动一律回内核仓库再重跑；配套人读表在 `vendor/kctl/README.md` 第 2 节 |

## 6. 部署陷阱（都踩过）

1. **`src/conf/*` 不走 vendor。**
   vendor 只发 `kctl.sh`（附件机制目前只给 hysteria2 的 `hy2-panel-b.sh` 用）。
   于是会出现这种机器：`kctl.sh` 在、`conf/vless.sh` 不在 → `capabilities` 里
   `server.node.create.supported=false`，`reason:"未安装服务端组件"`（更准确说是"缺协议模块+内核"）。
   修法：跑内核自己的安装器（`install.sh server`）把 `conf/` 平铺到位，或走 PCC 的 `core.repair_install`。
   **不要试图把 `src/conf/` 塞进 vendor** —— 那等于让 PCC 承担内核的安装布局。
2. **RN 精简安装缺 `sing-box.sh` → 能力表显示"未安装服务端组件"。**
   `srv=false` 时 `server.nodes` / `server.node.create` / `server.config.validate` / `server.node.export` 全部
   `supported:false`，`reason` 是 `"未安装服务端组件"`。这是**如实反映**，不是探测 bug：
   没有面板入口脚本就确实没有这套能力。排查顺序：`ls $INSTALL_DIR/{sing-box.sh,conf/,config/,sing-box}`。
3. **kctl 必须落在安装根，不是 `src/` 下。**
   内核安装器落的是 `$SRV_ROOT/kctl.sh`（`kctl_land`：`bash -n` + shebang 两道闸、原子 rename、失败保留旧版）；
   PCC 的 `kctldist` 也只认 manifest 的 `install_dir`。放错目录 = PCC 找不到、整条 Core CLI 通道不可用。
4. **`CONFLICT`/4 不是失败。** 建节点撞端口时应换端口重试（`auto` 里 `port` 表示内核可自动分配）。
5. **`server config validate` 依赖可执行内核。** 只装了脚本没装内核 → 退出 3 而不是"配置错误"；
   而 `server.node.export` 不需要内核（纯读文件名/端口），两者能力不同步是正常的。
6. **`capabilities` 的 `since` 不是版本号**，是 schema 序号（当前恒 1）；别拿它做特性开关，
   用 `supported` + `reason`。
