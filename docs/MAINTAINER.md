# MAINTAINER — 改动配方与已知坑

> 面向：要往这个仓库加协议、加参数、加能力、发版的人。
> 每个配方都写成「按顺序做这几件事」，因为漏一步的后果都在 §5 有记录。

---

## 1. 场景：新增一个协议

以新增 `hysteria3`（示例）为例。**不要从零写**，复制结构最接近的现有模块
（QUIC → `hysteria2.sh`；TCP+TLS → `trojan.sh`；WS → `vless.sh`）。

### 1.1 协议模块本身：`src/conf/<proto>.sh`

必须提供 `add|list|del` 三个入口（文件末尾 `case "$1"` 分派，无参数 → 交互菜单），
并 `source .../lib.sh`。`add_config()` 里的**提问顺序**不能乱（它决定了后续默认值和互斥判定）：

```
ask_server_addr                 # 对外地址（客户端产物里写哪个 IP）
sb_ask_server_name_hook         # 节点名前缀；SB_NO_NAME_PROMPT=1 时直接跳过
safe_read_port                  # 端口；SB_ARG_PORT 优先
sb_ask_preset <proto>           # 预置方案；它决定传输/流控/证书的默认值 → 必须最先
sb_ask_transport                # ws/grpc/http/httpupgrade/tcp；写 TR_TYPE/TR_*
ask_cert                        # ← 本协议自己那份（见 §3）
ask_access_mode <TR> <trusted>  # direct/cdn/cdn-nginx；结果写全局 ACCESS_MODE，**不吃 stdout**
sb_ask_flow <CERT_MODE> <TR>    # vision/none，与 multiplex 互斥 → 必须排在 mux 之前
sb_ask_multiplex <proto> server # 读 FLOW 决定是否放行
ask_listen_addr                 # 仅 direct 时问；cdn→0.0.0.0，cdn-nginx→127.0.0.1
sb_ask_ech <域名> <ACCESS_MODE> # 只有 CDN 模式才有意义
sb_resolve_tag / tag_form_suffix # 名称必须在 ECH/接入方式确定**之后**才算
```

客户端产物那侧还有 `sb_ask_fragment`、`ask_utls_fingerprint`、`sb_ask_multiplex <proto> client`。

### 1.2 注册点（漏一个就等于"看不见"）

| 文件 | 要改什么 |
|---|---|
| `src/conf/batch.sh` 的 `PROTOS` | 「什么算一个节点」的白名单，`wipe_all_nodes` 也用它 |
| `src/conf/batch.sh` 的变体/预置表 | 要参与全协议批量生成才加 |
| `src/sing-box.sh` 的 `add_node_menu` | 编号菜单（当前 1–12，13 是清空全部） |
| `kctl.sh` 的 `SERVER_NODE_PROTOS` | `server nodes`/`status`/`export` 的节点口径 |
| `kctl.sh` 的 `CREATE_PROTOS` | 只有在**实测通过**后才加（见 §4） |
| `manifests/projects/sing-box.json`（PCC 仓库） | `project.roles.*.protocols`、`node.create.*.params` 的 enum |
| 根 `README.md` 协议矩阵 | 用户向文档，别只改代码 |

## 2. 场景：加一个 `SB_ARG_*`（非交互参数）

1. 在 `lib.sh` 的共享 ask 函数里，**在提问之前**加一段：

   ```bash
   if v=$(sb_arg MYNAME); then           # 有值 → 当作用户答案，不打印菜单、不读 stdin
       MY_VAR="$v"; return 0
   fi
   # ↓ 以下原路径一个字都不改（含 SB_BATCH 分支）
   ```

   多值域用 `sb_arg_any MYNAME 0 off false no ""`。
2. **空值必须走原路径。** `sb_arg` 对空串 `return 1`，所以"没给"= "走交互"；不要写
   `${SB_ARG_X:-默认}` 直接取值，那会覆盖掉交互默认值和 `SB_BATCH` 的语义。
3. **命名与提问一一对应**（`SB_ARG_PORT` ↔ 问端口），不要按顺序编号 —— 见 `lib.sh:54` 的说明。
4. 若参数属于"批量模式下的默认值"，仍然走 `SB_BATCH_*`，**别**塞进 `SB_ARG_*`（两条通道并存）。
5. 交叉校验放在 ask 函数里做（例如某个传输不支持某证书方案 → `print_warn` + 回落），
   别在 `kctl.sh` 里重复判断，否则两份规则必然分叉（`SB_ARG_ACCESS_MODE` 的回落就是这么写的）。
6. 同步更新 `docs/PCC-INTEGRATION.md` §4 的变量表；如果 `kctl` 要暴露它，加进
   `cmd_server_node_create` 的 `env_args`（**非空才追加**，保持"空值走原路径"）。

## 3. 场景：动 `ask_cert` —— 它是 5 份，不是 1 份

`ask_cert()` 在 5 个模块里各有一份，**语义不同，不要合并**：

| 模块 | 选项 | 特有点 |
|---|---|---|
| `vless.sh:55` | 1 真证书 / 2 自签 / 3 Reality | **唯一实现了 `SB_ARG_CERT=reality\|self\|real`** 的样板；`real` 需 `SB_ARG_CERT_FILE`/`SB_ARG_KEY_FILE` |
| `trojan.sh:20` | 同上 | Reality 走 `REALITY_ENV`（TLS `enabled:false`），支持 `SB_FORCE_TLS_REALTY=1` |
| `anytls.sh:53` | 同上 | 输出 `CERT_*` 或 `TLS_TYPE=reality + T_RE_*`；同样支持 `SB_FORCE_TLS_REALTY` |
| `hysteria2.sh:77` | 1 扫描已有 / 2 手动路径 / 3 自签 | 无 Reality；默认 3，`SB_PRESET_CERT=真证书` 时默认落到 2 |
| `tuic.sh:20` | 1 手动路径 / 2 自签 | 仅 TLS，无 Reality |

规则：

- 改"证书怎么找/怎么算 CN/怎么校验" → **5 份都要过一遍**，`grep -n '^ask_cert' src/conf/*.sh` 确认没漏。
- 加非交互支持 → 照 `vless.sh` 的 `SB_ARG_CERT` 样板，值域保持一致（`reality|self|real`；
  hy2/tuic 没有 reality，只能 `self|real`）。
- `SB_FORCE_TLS_REALTY` 的判定**必须排在 `SB_BATCH` 之前**，且独占分支。
  历史事故：写成 `if SB_FORCE_TLS_REALTY; then c=3` 后紧跟批量提示代码 → `c` 被覆盖，
  节点"生成成功"但 Reality 变体一个都没出来（`batch.sh` 的 variant 列表只剩 vmess/trojan）。
- 批量真证书统一走 `sb_batch_tls_override`（`lib.sh:787`），别各自实现。

## 4. 场景：加一个 kctl 能力

1. `cmd_capabilities` 里 `supported` **必须来自运行时事实**（文件在不在、二进制可不可执行、
   目录存不存在），不能写常量 `true`/`false`。`reason` 要是**可行动的中文**
   （"未安装服务端组件"、"未找到可执行的 sing-box 内核二进制"），`argv` 列真实参数名。
2. 实现函数里参数校验全部前置（`_need_value` 守卫，防 `shift 2` 越界死循环）；
   不确定就 `UNSUPPORTED`(3) + 退出码，不要用 `INTERNAL`(1) 表达"没这功能"。
3. 新协议只有在**实测通过**后才进 `CREATE_PROTOS` / `capabilities.protocols`；
   `create` 必须遵守四条纪律：前置校验、`timeout`、**从落盘产物读回结果**（不解析脚本输出、不猜文件名）、
   失败/超时**回滚新增分片**。
4. 只读类能力（如 `export`）不得输出任何密钥字段，加白名单 + 末尾 `grep` 二次防线。
5. 更新 `docs/PCC-INTEGRATION.md` §2/§3；若是"未实现"，就在文档里写明**未实现**，别留空。

## 5. 场景：发版与 vendor 同步

```
1) bash tools/gen_version.sh          # 只算 src/；改完 src/ 必跑
2) git add VERSION && git commit      # VERSION 与代码同一个提交
3) 推到 main（install.sh 只认 main）
4) cd <pcc>/proxy-control-center && bash scripts/sync_vendor_kctl.sh
   - 内核工作树脏 → 直接拒绝（发布产物不能来自脏树）
   - 只复制 kctl.sh 到 vendor/kctl/<project>/ 并重写 sources.json（sha256/commit/bytes）
5) 手工更新 vendor/kctl/README.md 第 2 节的表（脚本不自动改）
```

**kctl.sh 的版本陷阱**：`VERSION` 只哈希 `src/`，所以**只改 `kctl.sh` 不会触发已装机器的更新**
（`install.sh` 只比 `VERSION`，相同就 `return 10`，一个字节都不下）。让修复到达用户的唯一干净途径是
PCC 的 `vendor/kctl` 分发链；或者让这次提交同时带上 `src/` 的改动（VERSION 自然变化）。

## 6. 场景：本地无服务验证（不动真机）

```bash
# 1) 语法闸（安装器对 kctl 也是这么卡）
bash -n kctl.sh install.sh src/sing-box.sh src/conf/*.sh src/client/client.sh

# 2) 造一个假安装根，让 kctl 认路（不碰 systemd / 防火墙 / 真服务）
T=$(mktemp -d); mkdir -p "$T"/{conf,config,out,backup}
cp src/conf/*.sh src/conf/*.py "$T/conf/"; cp src/sing-box.sh VERSION kctl.sh "$T/"
touch "$T/config/00-log.json"          # 骨架分片，不算节点

SINGBOX_ROOT="$T" ./kctl.sh capabilities --json | jq .      # 看 supported/reason
SINGBOX_ROOT="$T" ./kctl.sh server nodes --json; echo $?     # 期望 0
SINGBOX_ROOT="$T" ./kctl.sh server node create --proto nosuch --port 23456 --json; echo $?  # 期望 3
SINGBOX_ROOT=/nonexistent ./kctl.sh status --json; echo $?   # 期望 7（DEPENDENCY_MISSING）

# 3) 客户端侧（角色判定靠 nodes/）
C=$(mktemp -d); mkdir -p "$C/nodes"; cp src/client/client.sh "$C/"
CLIENT_ROOT="$C" ./kctl.sh status --role client --json | jq .role   # "client"
CLIENT_ROOT="$C" ./kctl.sh client list --json                        # 空清单，不报错

# 4) 唯一带断言的真回归
bash tools/check_share_links.sh          # /tmp 沙箱动态生成 + 产物扫描，退出码 0/1
```

判定一类改动是否"真的成了"，看这三条而不是看日志：`--json` 的 `ok`/`code` 对不对、
**退出码**对不对、落盘产物（`config/*.json`）里字段对不对。

## 7. 已知坑

1. **Reality `public_key` 恒空（上游 bug，已修）。** 原实现
   `awk '/PrivateKey/{print $2}'` 只取了 PrivateKey 那行，于是 `REAL_PUB` 永远为空：
   服务端只用私钥，`sing-box check` 照样通过，而**客户端产物里 `public_key=""` 让任何客户端都连不上** ——
   静默的假成功。现修在 `vless.sh` 的 `vless_reality_material()`：两条 key 分别取
   （`/^PrivateKey:/`、`/^PublicKey:/`），**两个都拿到才算成功**，否则 `print_error` 直接失败。
   回改这段时务必保持"缺一即失败"，别退回取单行。
2. **`print_err` 拼写。** `src/client/client.sh` 自带一套 UI 函数：
   `print_msg/print_ok/print_warn/print_err`（第 332–335 行，`[ERR]` 格式），
   而 `src/conf/lib.sh` 用的是 `print_error`（`[Error]` 格式）。client.sh **不 source lib.sh**，
   所以在 client.sh 里写 `print_error`、或在 `conf/*.sh` 里写 `print_err` 都是 `command not found`。
   另注意：client.sh 里 `print_err` 的调用出现在第 193/218/227 行，**早于**它的定义（335 行）——
   这不炸只是因为那些调用都在函数体内、运行时才执行。别把调用搬到顶层。
3. **`SB_ARG_ECH=1` 未实现。** `lib.sh:1325` 的非交互 ECH 分支只接受 `0/off/false/no/空`；
   给 `1` 会 `print_warn "SB_ARG_ECH=1 暂未在非交互路径实现 … 本次按关闭处理"` 然后**按关闭生成**。
   原因：ECH 需要两套密钥材料（按 `ACCESS_MODE` 分 direct/cdn 两种走法），目前只有交互菜单能备齐。
   所以：能力表里不要承诺 ECH；要真正支持，得先把"密钥材料从哪来"参数化（`SB_ARG_ECH_*`），再改这里。
4. **`install.sh` 的 `$ARROW`（已修，见下条教训）。** 原为分享那一行的装饰箭头，`ARROW='→'`
   定义在头部；`4dc865c` 重排头部时把定义删了、第 616 行的用法留着，于是"首次装服务端 +
   有 systemd + 有 `conf/share_client.py`"这条路在 `set -u` 下停在
   `line 616: ARROW: unbound variable`，留下半装状态（PCC 侧记为 `core.repair_install` 的成因）。
   现改为字面量 `printf '  → 公共分享服务: '`：**单个纯装饰前缀不要引入变量**，
   它的唯一收益是"换个符号"，代价却能让整次安装失败。
5. **`shellcheck` 查不出这类问题（重要）。** 它对**全大写**名字默认按"外部环境变量"处理，
   不报 SC2154：`set -u` + `echo "$FOO_BAR"` 静默通过，写成 `"$foo_bar"` 才会报。
   所以别指望 `shellcheck -S warning` 兜住未定义变量，交叉核对要另做（列出引用 → 与赋值定义求差集）：
   ```bash
   bash --version >/dev/null # 语法闸: bash -n install.sh（查不出未定义变量）
   grep -nE '\$\{?[A-Z_]+' install.sh   # 人工过一遍大写引用，逐个确认有赋值
   ```
   本仓库实测差集只有两处：`ARROW`（已修）与 `MAINPID` —— 后者是 systemd 单元 heredoc 里的
   `\$MAINPID`，由 systemd 展开，**不是** bug。
   另外 `install.sh:660` 的 `close_port 9292` 是**未定义函数**（脚本只定义了 `open_port`），
   又因为紧跟着 `>/dev/null 2>&1` 而静默失败 —— 旧单元清理时端口并不会被关掉；
   修它要另写关端口逻辑，目前只记录、未改。
6. **`VERSION` 只哈希 `src/`，`kctl.sh` 不在里面**（与 §5 的"kctl 版本陷阱"同一件事）。
   影响面：读 `VERSION` 的只有四处 —— `install.sh` 的 `fetch_soft`（相同就 `return 10`，
   一个文件都不下）、`rsync_files`（**最后**写、原子 rename、回读校验，代表"这批文件已完整落地"）、
   回滚（备份/还原它）、`status_block` 与 `kctl.sh:163` 的 `project_version`（PCC 只做显示，
   截 80 字符，不拿它做更新判据）。
   因此把 `kctl.sh` 直接并入哈希**不能只改 `tools/gen_version.sh`**：`rsync_files` 里
   `kctl_sync "$SRV_ROOT" || true` 是 best-effort（落地失败只 warn），并入哈希就会造出
   "版本说已最新、kctl 还是旧的、且到下次 `src/` 变更前永不重试"的静默假成功 ——
   正是 V-78/V-79 修掉的那类 bug。要改就成对改：要么哈希里带 `kctl.sh` + 让 kctl 落地失败也回滚，
   要么 `VERSION` 写两行（第 1 行仍是 src 哈希，`kctl.sh`/PCC 的 `head -1` 显示不受影响；
   第 2 行放 kctl 哈希供 `install.sh` 按行比较），后者不动落地承诺、能自愈重试，
   代价是 `install.sh` 里三处整文件 `tr -d '[:space:]'` 比较改为按行比较。
   **在没人跑过这两条回归之前，别只改 `gen_version.sh`。**
7. **`batch.sh` 永远 `exit 0`。** 成功与否必须看 `sing-box.sh check` 或落盘产物，
   别用退出码判断批量生成结果。
8. **`uninstall.sh --force` 只赋值不读**（`--wipe` 根本没实现）。四问仍要喂答案，
   自动化卸载请按 PCC 的既有代填序列走。
