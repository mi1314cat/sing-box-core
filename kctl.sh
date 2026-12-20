#!/usr/bin/env bash
# kctl.sh —— sing-box-core 的统一 CLI 薄适配层（PCC Core CLI v1.0）
#
# 设计约束（严格遵守）：
#   * 本文件**不实现**任何协议生成 / 配置合并 / 证书逻辑；
#   * 只做三件事：参数校验 → 调用本项目已有脚本/读本项目已有产物 → 输出 JSON；
#   * 原有面板与脚本保持原样，本文件可随时删除而不影响项目。
#
# 用法：
#   kctl.sh version [--json]
#   kctl.sh capabilities [--json]
#   kctl.sh status [--json] [--role server|client]
#   kctl.sh client list [--json]
#   kctl.sh client import --url <URL> | --file <PATH> [--prefix P] [--source-id ID] [--dry-run] [--json]
#   kctl.sh client remove --source-id <ID> [--json]
#   kctl.sh client check|apply [--json]
#   kctl.sh server nodes [--json]
#   kctl.sh server config validate [--json]
#   kctl.sh server node export [--name <tag>] [--json]
#   kctl.sh server node set-endpoint --name <片段名> --server <域名> [--sni <域名>] [--port N] [--json]
#   kctl.sh server node create --proto <id> --port <N> [--domain D] [--json]
#                                 [--cert reality|self] [--prefix P] [--flow vision|none]
#                                 [--server-addr <ADDR|auto>] [--params '<json>']
#   kctl.sh server node schema --proto <id> [--json]
#                                 内核自报字段表（字段/枚举/默认值/预置/show_if，只读无副作用）
#                                 create --params 的键 = fields[].name，未知键 INVALID_ARGUMENT(2)
#                                 --proto ∈ vless|trojan|shadowsocks|hysteria2|tuic|anytls（按协议各一张表）
#   kctl.sh server node remove --name <tag> [--json]
#                                 按 tag 删节点（非交互）；tag 不存在 → NOT_FOUND(4)
#   kctl.sh server stats enable|disable|status [--json]
#                                 用量统计开关（R3 契约 §2.1）：默认关闭；enable 写
#                                 config/00-clash-api.json（127.0.0.1:19003，仅回环）
#                                 + sing-box check + 重启 + 复查端口；disable 只删该片段。
#                                 内核事实：本构建未编译 with_v2ray_api，因此
#                                 granularity=aggregate（clash_api 只有整机聚合，
#                                 /traffic 给速率、/connections 给整机累计）。
#   kctl.sh server upgrade [--to <ver>] [--dry-run] [--status] [--json]
#                                 （备份 → 升级 → 验证 → 失败自动回滚 → 日志）
#   kctl.sh service status|start|stop|restart [--json]
#
# 退出码：0 OK / 2 参数 / 3 不支持 / 4 不存在 / 5 冲突 / 6 权限 / 7 缺依赖 / 8 超时 / 1 内部

set -u
set -o pipefail

SCHEMA=1
PROJECT="sing-box"

# ★ --json 必须在任何可能失败的逻辑**之前**解析：
#   否则"找不到安装目录"这类早期错误会走人类可读分支，调用方拿不到 JSON。
JSON=0
_args=()
for _a in "$@"; do
  if [[ "$_a" == "--json" ]]; then JSON=1; else _args+=("$_a"); fi
done
set -- ${_args[@]+"${_args[@]}"}

# ------------------------------------------------------------------ 输出
_json_fail() {  # $1=code(字符串) $2=message $3=data(json 或空) $4=exit
  local code="$1" msg="$2" data="${3:-null}" rc="${4:-1}"
  python3 - "$code" "$msg" "$data" "$PROJECT" "$SCHEMA" <<'PY'
import json, sys
code, msg, data, project, schema = sys.argv[1:6]
try:
    d = json.loads(data) if data and data != "null" else None
except Exception:
    d = None
sys.stdout.write(json.dumps({
    "ok": False, "code": code, "message": msg, "data": d,
    "meta": {"schema": int(schema), "project": project},
}, ensure_ascii=False) + "\n")
PY
  exit "$rc"
}

# "键后必须有值"的参数统一守卫。缺值（含值为空）一律 INVALID_ARGUMENT(2)。
# 旧写法 `--url) url="${2:-}"; shift 2 ;;` 的坑：当 `--url` 是**最后一个**参数时
# shift 2 越界（本脚本没有 set -e，越界只返回非 0），$1 仍是 "--url"、$# 仍是 1
# → while 条件永远成立 → **死循环**。所有取值分支必须先过这道闸门。
_need_value() {  # $1=选项名 $2=$#（当前剩余参数个数） $3=值
  if [[ ${2:-0} -lt 2 || -z "${3:-}" ]]; then
    _json_fail INVALID_ARGUMENT "参数 $1 缺少值（用法: $1 <VALUE>）" "null" 2
  fi
}

# 域名校验（server node set-endpoint 用）：只收**域名形态**。
# 拒绝 scheme / 路径 / 端口 / 空白 / 下划线 / IPv4 字面量 —— Argo 传的是隧道域名，
# 把 IP 也放进来会让"过 CDN"和"直连"两种意图混在一起，事后无从分辨。
# 正则只允许字母数字、连字符与点，且首尾标签必须是字母数字。
_kctl_domain_ok() {  # <域名>
  local d="${1:-}" lbl
  [[ -n "$d" && ${#d} -le 253 ]] || return 1
  [[ "$d" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]] || return 1
  [[ "$d" =~ ^[0-9.]+$ ]] && return 1        # IPv4 字面量
  local IFS=.
  for lbl in $d; do
    [[ -n "$lbl" && ${#lbl} -le 63 ]] || return 1
  done
  return 0
}

_json_ok() {  # $1=data(json) $2=message
  python3 - "$1" "${2:-}" "$PROJECT" "$SCHEMA" <<'PY'
import json, sys
data, msg, project, schema = sys.argv[1:5]
try:
    d = json.loads(data)
except Exception:
    d = None
sys.stdout.write(json.dumps({
    "ok": True, "code": "OK", "message": msg, "data": d,
    "meta": {"schema": int(schema), "project": project},
}, ensure_ascii=False) + "\n")
PY
}

# 人类可读模式（无 --json）：把 JSON 里的 data 打成表格
_human() {
  python3 - "$1" <<'PY'
import json, sys
doc = json.loads(sys.argv[1])
d = doc.get("data")
if not doc.get("ok"):
    print(f"错误[{doc['code']}]: {doc.get('message','')}", file=sys.stderr)
    sys.exit(0)
if isinstance(d, dict):
    for k, v in d.items():
        if isinstance(v, (dict, list)):
            print(f"{k}:")
            print(json.dumps(v, ensure_ascii=False, indent=2))
        else:
            print(f"{k}: {v}")
elif isinstance(d, list):
    for it in d:
        print(json.dumps(it, ensure_ascii=False) if not isinstance(it, str) else it)
PY
}

emit() {  # $1=json-string $2=message
  if [[ "$JSON" == "1" ]]; then _json_ok "$1" "${2:-}"; else _human "$(_json_ok "$1" "${2:-}")"; fi
}

# ------------------------------------------------------------------ 路径发现
_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_is_root() {  # $1=dir
  [[ -n "$1" && -d "$1" ]] || return 1
  [[ -f "$1/sing-box.sh" || -f "$1/src/client/client.sh" || -d "$1/conf" ]]
}

find_root() {
  # 显式指定就必须尊重：指定错了一律报错，**不静默回退**到别的目录
  # （否则调用方以为用的是 A，实际用了 B，这种错最难查）。
  if [[ -n "${SINGBOX_ROOT:-}" ]]; then
    _is_root "$SINGBOX_ROOT" && { printf '%s' "$SINGBOX_ROOT"; return 0; }
    return 1
  fi
  local c
  for c in "$_script_dir" /root/catmi/sing-box /opt/sb-client /usr/local/sing-box; do
    _is_root "$c" && { printf '%s' "$c"; return 0; }
  done
  return 1
}

ROOT="$(find_root)" || {
  [[ "$JSON" == "1" ]] && _json_fail DEPENDENCY_MISSING "找不到 sing-box 安装目录（可用 SINGBOX_ROOT 指定）" "null" 7
  echo "错误: 找不到 sing-box 安装目录" >&2; exit 7
}

CLIENT_SH="$ROOT/src/client/client.sh"
SERVER_SH="$ROOT/sing-box.sh"
CLIENT_ROOT_DIR="${CLIENT_ROOT:-$ROOT}"
[[ -d "$ROOT/core" && -d "$ROOT/conf" && -d "$ROOT/nodes" ]] && CLIENT_ROOT_DIR="$ROOT"

detect_role() {
  if [[ -n "${KCTL_ROLE:-}" ]]; then printf '%s' "$KCTL_ROLE"; return; fi
  # 显式给了 CLIENT_ROOT 且里面有 nodes/ → 就是客户端（沙箱测试/自定义安装路径都用它）
  if [[ -n "${CLIENT_ROOT:-}" && -d "${CLIENT_ROOT}/nodes" ]]; then printf 'client'; return; fi
  if [[ -f "$CLIENT_SH" && -d "$CLIENT_ROOT_DIR/nodes" ]]; then printf 'client'; return; fi
  if [[ -f "$SERVER_SH" ]]; then printf 'server'; return; fi
  printf 'unknown'
}

bin_path() {
  local c
  for c in "${ROOT}/sing-box" "${CLIENT_ROOT_DIR}/core/sing-box"; do
    [[ -x "$c" ]] && { printf '%s' "$c"; return 0; }
  done
  return 1
}

# ------------------------------------------------------------------ version
cmd_version() {
  local ver="unknown" core="unknown"
  [[ -f "$ROOT/VERSION" ]] && ver="$(head -1 "$ROOT/VERSION" 2>/dev/null)"
  if b="$(bin_path)"; then core="$("$b" version 2>/dev/null | head -1)"; fi
  emit "$(python3 - "$PROJECT" "$ver" "$core" "$SCHEMA" <<'PY'
import json, sys
p, v, c, s = sys.argv[1:5]
print(json.dumps({"project": p, "project_version": v, "core_version": c, "schema": int(s)}))
PY
)" "ok"
}

# ------------------------------------------------------------------ capabilities
cmd_capabilities() {
  local role; role="$(detect_role)"
  local imp="false" list="false" rem="false" srv="false"
  if [[ -f "$CLIENT_SH" ]]; then imp="true"; list="true"; rem="true"; fi
  if [[ -f "$SERVER_SH" ]]; then srv="true"; fi
  # server.node.create 的运行时支持度: 内核二进制 + 协议模块都要在 (缺一个就
  # 只能报 supported=false, 否则调用方会拿到一个必然失败的命令)。
  # protocols 逐个按"该协议模块真的在本机"筛 —— 只报装得出来、也真的建过的协议。
  local cr="false" crr="未安装服务端组件" crp="[]" _bin _mod _p _pv="" _lib=""
  # 协议模块真源清单: 必须与 _node_conf_dir 的门槛一致 (同目录下同时有
  # <proto>.sh 与 lib.sh)。schema/create 都只报这份清单里的协议。
  local _pymissing=""
  command -v python3 >/dev/null 2>&1 || _pymissing="缺少 python3 依赖"
  if [[ "$srv" == "true" ]]; then
    for _p in "${CREATE_PROTOS[@]}"; do
      local _d
      for _d in "$ROOT/conf" "$ROOT/src/conf"; do
        if [[ -f "$_d/$_p.sh" && -f "$_d/lib.sh" ]]; then
          _pv="$_pv${_pv:+,}\"$_p\""; break
        fi
      done
    done
  fi
  if [[ "$srv" == "true" ]]; then
    crr="未安装 sing-box 内核或协议模块"
    _bin="$(bin_path)" || _bin="$ROOT/sing-box"
    if [[ ! -x "$_bin" ]]; then crr="未找到可执行的 sing-box 内核二进制"
    elif [[ -z "$_pv" ]]; then crr="未找到协议模块或参数层 lib.sh"
    elif [[ ! -d "$ROOT/config" ]]; then crr="未安装服务端组件（缺少 config/）"
    elif ! command -v jq >/dev/null 2>&1; then crr="缺少 jq 依赖"
    elif [[ -n "$_pymissing" ]]; then crr="$_pymissing"
    else cr="true"; crr=""; crp="[$_pv]"
    fi
  fi
  # server.node.schema 只读脚本里的守卫表: 不需要内核二进制、不需要 root,
  # 但需要协议模块 + lib.sh + python3 (与 schema 实现一致)。
  local sc="false" scr="未安装服务端组件" scp="[]"
  if [[ "$srv" == "true" ]]; then
    scr="未找到协议模块或参数层 lib.sh"
    if [[ -z "$_pv" ]]; then
      :
    elif [[ -n "$_pymissing" ]]; then scr="$_pymissing"
    else sc="true"; scr=""; scp="[$_pv]"; fi
  fi
  # server.node.remove: 需要服务端组件 + config/ + 可执行内核 + lib.sh
  # (清理逻辑在 lib.sh 的 sb_delete_node_by_tag; 没有 lib 就删不干净 —— 那种
  #  情况宁可按 supported=false 报出来, 也不许报 true 然后只删一半。)
  local rmok="false" rmrr="未安装服务端组件"
  if [[ "$srv" == "true" ]]; then
    rmrr="未安装服务端组件（缺少 config/）"
    if [[ -d "$ROOT/config" ]]; then
      rmrr="未找到可执行的 sing-box 内核二进制"
      _bin="$(bin_path)" || _bin="$ROOT/sing-box"
      if [[ -x "$_bin" ]]; then
        _lib="$ROOT/conf/lib.sh"; [[ -f "$_lib" ]] || _lib="$ROOT/src/conf/lib.sh"
        if [[ ! -f "$_lib" ]]; then
          rmrr="未找到参数层 lib.sh（清理逻辑 sb_delete_node_by_tag 在里面）"
        elif ! command -v jq >/dev/null 2>&1; then rmrr="缺少 jq 依赖"
        elif [[ -n "$_pymissing" ]]; then rmrr="$_pymissing"
        elif ! command -v ss >/dev/null 2>&1; then
          rmrr="缺少 ss 依赖（删除后无法验证端口已关闭）"
        else rmok="true"; rmrr=""
        fi
      fi
    fi
  fi
  # server.config.validate: 需要服务端组件 + config/ 目录 + 可执行内核（单文件 check）
  # server.node.export:   只需要 config/ 目录（纯读文件名/端口，不跑内核）
  # server.upgrade:       额外要求"非交互升级入口" conf/core.sh（没有它就只能 UNSUPPORTED）
  local vok="false" eok="false" vrr="未安装服务端组件" err="未安装服务端组件"
  if [[ "$srv" == "true" && -d "$ROOT/config" ]]; then
    eok="true"; err=""
    _bin="$(bin_path)" || _bin="$ROOT/sing-box"
    if [[ -x "$_bin" ]]; then vok="true"; vrr=""
    else vrr="未找到可执行的 sing-box 内核二进制"; fi
  fi
  local upok="false" uprr="未安装服务端组件"
  if [[ "$srv" == "true" && -d "$ROOT/config" ]]; then
    uprr="未找到可执行的 sing-box 内核二进制"
    _bin="$(bin_path)" || _bin="$ROOT/sing-box"
    if [[ -x "$_bin" ]]; then
      if [[ -n "$(_core_sh)" ]]; then upok="true"; uprr=""
      else uprr="未找到 conf/core.sh（没有可用的非交互内核升级入口）"; fi
    fi
  fi
  # server.stats（用量接入 R3-B3）: 需要 服务端组件 + config/ + 可执行内核 + conf/core.sh
  # （片段写在 core.sh 的 stats_write_fragment 里）。缺一个就 supported=false ——
  # 否则面板会拿到一个必然失败的命令。
  # granularity/format 是**内核事实**，与是否开启无关：本构建未编译 with_v2ray_api，
  # clash_api 只能给整机聚合，per-inbound 计数不存在。
  local stok="false" strr="未安装服务端组件"
  if [[ "$srv" == "true" && -d "$ROOT/config" ]]; then
    strr="未找到可执行的 sing-box 内核二进制"
    _bin="$(bin_path)" || _bin="$ROOT/sing-box"
    if [[ -x "$_bin" ]]; then
      if [[ -n "$(_core_sh)" ]]; then stok="true"; strr=""
      else strr="未找到 conf/core.sh（clash_api 片段的读写在里面）"; fi
    fi
  fi
  emit "$(python3 - "$role" "$imp" "$list" "$rem" "$srv" "$SCHEMA" "$CLIENT_ROOT_DIR" \
            "$cr" "$crr" "$crp" "$scp" "$vok" "$vrr" "$eok" "$err" "$upok" "$uprr" "$sc" "$scr" \
            "$rmok" "$rmrr" "$stok" "$strr" <<'PY'
import json, sys
(role, imp, lst, rem, srv, schema, croot, cr, crr, crp, scp,
 vok, vrr, eok, err, upok, uprr, sc, scr, rmok, rmrr, stok, strr) = sys.argv[1:24]
b = (lambda s: s == "true")
crp = json.loads(crp) if crp else []
scp = json.loads(scp) if scp else []
print(json.dumps({
  "schema": int(schema),
  "role": role,
  "commands": {
    "version":            {"supported": True, "since": 1},
    "status":             {"supported": True, "since": 1},
    "capabilities":       {"supported": True, "since": 1},
    "client.list":        {"supported": b(lst), "since": 1 if b(lst) else None,
                           "reason": None if b(lst) else "未安装客户端组件"},
    "client.import":      {"supported": b(imp), "since": 1 if b(imp) else None,
                           "modes": ["url", "file"] if b(imp) else [],
                           "reason": None if b(imp) else "未安装客户端组件",
                           # V-02: 导入时给**全部**节点 tag 施加同一个显式前缀
                           # (原生 sing-box JSON 与需转换的外部订阅同一套), 并把该
                           # 前缀原样写进台账 (不再从 tag 首段反推)。前缀不同 ->
                           # 文件名不同 -> 不同来源互不覆盖, 且 client remove
                           # --source-id 只删该前缀下的 node-<prefix>-*。
                           "isolated": True if b(imp) else False,
                           "isolation": (
                               "每个导入来源在导入时把本次前缀 (SB_SUBS_PREFIX / --prefix, "
                               "必填) 施加到全部节点 tag 上: 原生 sing-box JSON 与需要转换的"
                               "外部订阅同一套, 且对 tag 的引用面 (outbounds[].detour、"
                               "selector/urltest 的 outbounds[]、selector.default、"
                               "route.final、route.rules[].outbound、dns.servers[].detour) "
                               "同步改名; 已带该前缀的 tag 原样保留 (幂等, 重复导入不会出现"
                               " prefix-prefix-x)。节点落盘为 nodes/node-<prefix>-<tag>.json, "
                               "subscriptions.json 记录的 prefix 就是这个前缀本身, 因此 "
                               "kctl.sh client remove --source-id 只删该来源的节点、不波及其它"
                               "来源。route.default_domain_resolver / dns.final / rule_set "
                               "指向 dns 与规则集命名空间, 与 outbound tag 不同源, 不改名。"
                           ) if b(imp) else None},
    "client.remove":      {"supported": b(rem), "since": 1 if b(rem) else None,
                           "reason": None if b(rem) else "未安装客户端组件"},
    "client.check":       {"supported": b(rem), "since": 1 if b(rem) else None,
                           "reason": None if b(rem) else "未安装客户端组件"},
    # apply = 既有 check + restart 的编排（V-15：client.sh 没有 apply 子命令，
    # 这里只在 kctl 侧编排已有入口，因此支持度跟随客户端组件是否安装）。
    "client.apply":       {"supported": b(rem), "since": 1 if b(rem) else None,
                           "reason": None if b(rem) else "未安装客户端组件"},
    "server.nodes":       {"supported": b(srv), "since": 1 if b(srv) else None,
                           "reason": None if b(srv) else "未安装服务端组件"},
    # 非交互建节点: supported 取决于"服务端组件 + 内核二进制 + 协议模块"是否齐备,
    # 不再是无条件 False。protocols 列出**实测通过**的协议 (其它协议明确不报支持)。
    "server.node.create": {"supported": b(cr), "since": 1 if b(cr) else None,
                           "protocols": crp,
                           "auto": ["uuid", "reality_keypair", "selfsigned_cert", "port"] if b(cr) else [],
                           "argv": ["--proto", "--port", "--domain"] if b(cr) else [],
                           "reason": None if b(cr) else crr},
    # 自定义建节点试点（契约 handoff/design-2026-12-09/NODE-SCHEMA-CONTRACT.md）:
    #   schema = 把内核已有的 SB_ARG_* 守卫表结构化导出（枚举/默认值只有内核一份）,
    #   create --params = 把字段原路送回 SB_ARG_*。supported 只看"服务端组件 + 协议模块",
    #   schema 本身不需要内核二进制、不需要 root、无副作用。
    "server.node.schema": {"supported": b(sc), "since": 2,
                           "readonly": True, "side_effects": False, "root_required": False,
                           "argv": ["--proto", "--json"] if b(sc) else [],
                           "protocols": scp,
                           "field_keys": "fields[].name, 未知 key 一律拒绝",
                           "reason": None if b(sc) else scr},
    "server.node.create.params": {"supported": b(cr), "since": 2,
                           "protocols": crp,
                           "argv": ["--params", "--json"] if b(cr) else [],
                           "unknown_key": "INVALID_ARGUMENT(2)",
                           "receipt": ["used_defaults", "effective",
                                       "overridden_by_flags", "warnings"],
                           "reason": None if b(cr) else crr},
    # server.node.remove: 按 tag 删节点（非交互）。清理面与交互菜单完全一致
    # (配置片段 / out 前缀通配 / 端口 / 聚合 / nginx), tag 不存在 → NOT_FOUND(4)。
    "server.node.remove": {"supported": b(rmok), "since": 1 if b(rmok) else None,
                           "argv": ["--name", "--json"] if b(rmok) else [],
                           "idempotent": "NOT_FOUND(4)",
                           "cleans": ["config/<proto>-NN.json", "out/sb_client-*",
                                      "out/sb_share-*", "out/sb_meta-*",
                                      "防火墙端口", "聚合产物", "nginx 片段"] if b(rmok) else [],
                           "reason": None if b(rmok) else rmrr},
    # 单文件校验: 本版内核只有 `sing-box check -c <file>`, 没有目录合并语义;
    # 支持度要求"服务端组件 + config/ + 可执行内核"三者齐备。
    "server.config.validate": {"supported": b(vok), "since": 1 if b(vok) else None,
                           "mode": "per-file",
                           "argv": ["--json"] if b(vok) else [],
                           "reason": None if b(vok) else vrr},
    # 元数据导出: 只读文件名/协议前缀/端口, 输出永不包含密钥字段。
    "server.node.export": {"supported": b(eok), "since": 1 if b(eok) else None,
                           "secrets_included": False,
                           "argv": ["--name", "--json"] if b(eok) else [],
                           "reason": None if b(eok) else err},
    # 内核升级: 备份 → 升级(conf/core.sh install) → 验证 → 失败自动回滚 → upgrade-history.jsonl。
    # 支持度要求 "服务端组件 + config/ + 可执行内核 + conf/core.sh" 四者齐备; 缺升级入口
    # 就如实报 UNSUPPORTED, 不假装能升。
    "server.upgrade":     {"supported": b(upok), "since": 1 if b(upok) else None,
                           "mode": "backup+verify+rollback",
                           "entry": "conf/core.sh install <ver>" if b(upok) else None,
                           "argv": ["--to", "--dry-run", "--status", "--json"] if b(upok) else [],
                           "journal": "upgrade-history.jsonl",
                           "codes": ["OK", "ROLLED_BACK", "ROLLBACK_FAILED", "UNSUPPORTED",
                                     "DEPENDENCY_MISSING"],
                           "reason": None if b(upok) else uprr},
    # set-endpoint：把节点"客户端可见地址"改到给定域名/端口（Argo 挂隧道用）。
    # 只写 out/ 下的客户端产物与分享链接（含 sb_client-all.* / sb_links-all.txt 里
    # **本节点那一条**，按 tag 精确匹配），**绝不写 config/<proto>-NN.json**
    # （inbound / 监听端口 / 证书 / 私钥 / REALITY handshake）。前置 = config/ 存在。
    "server.node.set-endpoint": ({"supported": b(eok), "since": 2, "json": True,
                                  "writes": ["share_link", "client_config"],
                                  "aggregate": ["sb_client-all.json", "sb_client-all.yaml",
                                                "sb_links-all.txt"],
                                  "never_writes": ["config/<proto>-NN.json（inbound/端口/证书/私钥/REALITY handshake）"],
                                  "backup": "<file>.bak-<ts>", "read_back_verify": True,
                                  "idempotent": "changed:false"}
                                 if b(eok) else
                                 {"supported": False,
                                  "reason": err or "未安装服务端组件（缺少 config/）"}),
    # 用量接入（R3-CONTRACT §2.1 / §2.4）: 默认关闭；enable 才写 config/00-clash-api.json。
    # granularity/format 是内核事实（本构建未编译 with_v2ray_api），与是否开启无关，
    # 所以即使 supported=false 也照实给出——前端不需要猜。
    "server.stats": ({"supported": True, "since": 3,
                      "modes": ["enable", "disable", "status"],
                      "default": "disabled",
                      "endpoint": "http://127.0.0.1:19003",
                      "bind": "127.0.0.1（仅回环；clash_api 无强鉴权）",
                      "granularity": "aggregate",
                      "format": "clash-api",
                      "secret_file": None,
                      "config_ref": "config/00-clash-api.json",
                      "reads": ["GET /traffic（整机瞬时速率, 字节/秒）",
                                "GET /connections（整机累计 uploadTotal/downloadTotal, 字节）"],
                      "per_inbound": False,
                      "note": "本构建未编译 with_v2ray_api，clash_api 只能给整机聚合（拿不到分入口/单节点计数）",
                      "argv": ["--json"]}
                     if b(stok) else
                     {"supported": False,
                      "granularity": "aggregate", "format": "clash-api",
                      "reason": strr}),
    # 防火墙状态探测/计划（Phase 1 只读）：只探测/计算，不改规则、不重启服务。
    # plan 只输出将执行动作与风险；apply 仍 UNSUPPORTED（由 dispatch 返回）。
    "server.firewall.status": {"supported": True, "since": 1,
                           "readonly": True, "side_effects": False,
                           "root_required": False,
                           "argv": ["--name", "--json"],
                           "probes": ["catSafety", "ufw", "nft", "iptables", "firewalld"],
                           "fields": ["backend", "writable", "reason", "notes"],
                           "reason": None},
    "server.firewall.plan": {"supported": True, "since": 1,
                           "readonly": True, "side_effects": False,
                           "root_required": False,
                           "argv": ["--op", "--port", "--proto", "--name", "--json"],
                           "probes": ["catSafety", "ufw", "nft", "iptables", "firewalld"],
                           "fields": ["op", "port", "proto", "backend", "would_execute", "risks", "blocked", "notes"],
                           "reason": None},
    "service.control":    {"supported": True, "since": 1},
  },
  "prefix": {"client": "SB_SUBS_PREFIX", "server": "SB_SERVER_NAME"},
  "client_root": croot,
}, ensure_ascii=False))
PY
)" "ok"
}

# ------------------------------------------------------------------ 服务端节点分片口径
# 「什么算一个节点」的唯一口径（status 与 server nodes 共用，避免两处算法漂移）：
#   * 只认 <proto>-*.json，proto ∈ 下面的白名单 —— 与 src/conf/batch.sh:29 的 PROTOS 一致
#     （batch.sh 的 wipe_all_nodes 用的就是这份白名单）。
#   * 固定骨架分片不算节点：00-log / 00-direct / 00-http / 00-route / 01-dns /
#     02-rule-set / 03-route。它们是 log / outbounds / dns / route 段，由基础配置、DNS、
#     规则、路由模块写入，没有可分享的节点语义。
#   * portforward-NN.json、outbound-NN.json 里**有** inbounds，但那是端口转发 / 出站，
#     不是协议节点，同样不算。
#   * 为什么不用 "排除 00-*" 的黑名单：见 src/conf/batch.sh:92-96 —— 只挡 00-* 会把
#     01-dns.json 当成协议配置（那次直接删出了 default domain resolver not found）。
SERVER_NODE_PROTOS=(reality hysteria2 anytls vless shadowsocks tuic vmess trojan naive shadowtls snell)

server_node_files() {  # 打印真正的节点分片（每行一个绝对路径，按文件名排序）
  local p proto
  local -a found=()
  for proto in "${SERVER_NODE_PROTOS[@]}"; do
    for p in "$ROOT"/config/"$proto"-*.json; do
      [[ -f "$p" ]] && found+=("$p")
    done
  done
  (( ${#found[@]} )) || return 0
  printf '%s\n' "${found[@]}" | LC_ALL=C sort
}

# ------------------------------------------------------------------ status
cmd_status() {
  local role="${1:-$(detect_role)}" nodes=0 units='{}' installed="false"
  if [[ "$role" == "client" && -d "$CLIENT_ROOT_DIR/nodes" ]]; then
    nodes="$(ls "$CLIENT_ROOT_DIR"/nodes/node-*.json 2>/dev/null | wc -l)"
    installed="true"
  elif [[ "$role" == "server" ]]; then
    # V-19: 旧实现 `ls config/*.json | wc -l` 把固定骨架分片（00-log/00-direct/00-http/
    # 01-dns/02-rule-set/03-route …）全算成节点。改为只数节点分片（口径见上）。
    nodes="$(server_node_files | wc -l)"
    [[ -f "$SERVER_SH" ]] && installed="true"
  fi
  units="$(python3 - "$role" <<'PY'
import json, subprocess, sys
role = sys.argv[1]
names = {"client": ["sb-client.service"], "server": ["sing-box.service"]}.get(role, [])
out = {}
for n in names:
    try:
        st = subprocess.run(["systemctl", "is-active", n], capture_output=True, text=True, timeout=5).stdout.strip()
    except Exception:
        st = "unknown"
    try:
        en = subprocess.run(["systemctl", "is-enabled", n], capture_output=True, text=True, timeout=5).stdout.strip()
    except Exception:
        en = "unknown"
    out[n] = {"active": st, "enabled": en}
print(json.dumps(out))
PY
)"
  local core=""; b="$(bin_path)" && core="$("$b" version 2>/dev/null | head -1)"
  emit "$(python3 - "$role" "$installed" "$nodes" "$units" "$core" "$CLIENT_ROOT_DIR" <<'PY'
import json, sys
role, installed, nodes, units, core, croot = sys.argv[1:7]
print(json.dumps({
  "role": role, "installed": installed == "true",
  "node_count": int(nodes or 0), "units": json.loads(units),
  "core_version": core, "root": croot,
}, ensure_ascii=False))
PY
)" "ok"
}

# ------------------------------------------------------------------ client list
cmd_client_list() {
  [[ -f "$CLIENT_SH" ]] || _json_fail UNSUPPORTED "未安装客户端组件" "null" 3
  python3 - "$CLIENT_ROOT_DIR" <<'PY' > /tmp/.kctl-list.$$
import json, os, sys, glob
croot = sys.argv[1]
subs = []
f = os.path.join(croot, "subscriptions.json")
if os.path.isfile(f):
    try:
        doc = json.load(open(f, encoding="utf-8"))
        subs = doc.get("subs") or doc.get("subscriptions") or []
    except Exception:
        subs = []
nodes, by_prefix = [], {}
for p in sorted(glob.glob(os.path.join(croot, "nodes", "node-*.json"))):
    tag = os.path.basename(p)[len("node-"):-len(".json")]
    meta = {}
    mp = p[:-5] + ".meta"
    if os.path.isfile(mp):
        try: meta = json.load(open(mp, encoding="utf-8"))
        except Exception: meta = {}
    nodes.append({"tag": tag, "source": meta.get("source", ""), "imported_at": meta.get("imported_at", "")})
    for s in subs:
        pre = (s.get("prefix") or "").strip()
        if pre and tag.startswith(pre + "-"):
            by_prefix.setdefault(pre, []).append(tag)
print(json.dumps({
    "node_count": len(nodes),
    "subscriptions": [{
        "source_id": s.get("prefix") or s.get("id") or "",
        "name": s.get("name") or s.get("prefix") or "",
        "prefix": s.get("prefix") or "",
        "url_set": bool(s.get("url")),
        "nodes_declared": s.get("nodes"),
        "nodes_found": len(by_prefix.get(s.get("prefix") or "", [])),
        "added_at": s.get("added_at", ""),
    } for s in subs],
    "nodes": nodes[:200],
}, ensure_ascii=False))
PY
  local out; out="$(cat /tmp/.kctl-list.$$)"; rm -f /tmp/.kctl-list.$$
  emit "$out" "ok"
}

# ------------------------------------------------------------------ client import
cmd_client_import() {
  [[ -f "$CLIENT_SH" ]] || _json_fail UNSUPPORTED "未安装客户端组件" "null" 3
  local url="" file="" prefix="" sid="" dry=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --url)       _need_value --url "$#" "${2:-}";       url="$2";       shift 2 ;;
      --file)      _need_value --file "$#" "${2:-}";      file="$2";      shift 2 ;;
      --prefix)    _need_value --prefix "$#" "${2:-}";    prefix="$2";    shift 2 ;;
      --source-id) _need_value --source-id "$#" "${2:-}"; sid="$2";       shift 2 ;;
      --dry-run) dry=1; shift ;;
      --json) shift ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2 ;;
    esac
  done
  [[ -n "$url" || -n "$file" ]] || _json_fail INVALID_ARGUMENT "必须给 --url 或 --file" "null" 2
  # --file 与 --url 现在走同一条隔离路径（V-02）：client.sh 的 add_node 对**所有**
  # 来源都施加同一个显式前缀，并把该前缀原样登记进 subscriptions.json
  # （本地来源 kind="file"，url 记来源路径，便于「更新」按同一路径重导）。
  # 因此不再拒绝本地文件，只要求前缀非空（PCC 调用方总是显式传 --prefix/--source-id）。
  local src="${url:-$file}"
  # source-id 即前缀（本项目以 prefix 作为来源命名空间）
  [[ -z "$prefix" && -n "$sid" ]] && prefix="$sid"
  if [[ -z "$prefix" && -n "$file" ]]; then
    # 本地文件没有 URL 可猜前缀 → 用文件名(去扩展名)当默认值。
    prefix="$(basename "$file")"
    prefix="${prefix%.*}"
    prefix="$(printf '%s' "$prefix" | sed -E 's#[^A-Za-z0-9._-]#-#g' | cut -c1-24)"
  fi
  [[ -z "$prefix" ]] && prefix="$(printf '%s' "$src" | sed -E 's#^https?://##; s#[/:?&=].*$##; s#[^A-Za-z0-9._-]#-#g' | cut -c1-24)"
  [[ -n "$prefix" ]] || _json_fail INVALID_ARGUMENT "无法推导前缀，请用 --prefix 指定" "null" 2

  local before after
  before="$(ls "$CLIENT_ROOT_DIR"/nodes/node-*.json 2>/dev/null | wc -l)"
  if [[ "$dry" == "1" ]]; then
    emit "$(python3 - "$src" "$prefix" "$before" <<'PY'
import json, sys
src, prefix, before = sys.argv[1:4]
print(json.dumps({"dry_run": True, "source": src, "prefix": prefix,
                  "node_count_before": int(before),
                  "would_call": "client.sh add <source>  (SB_SUBS_PREFIX=%s)" % prefix}))
PY
)" "dry-run"
    return 0
  fi

  local out rc
  out="$(CLIENT_ROOT="$CLIENT_ROOT_DIR" SB_SUBS_PREFIX="$prefix" \
         bash "$CLIENT_SH" add "$src" 2>&1 </dev/null)"
  rc=$?
  after="$(ls "$CLIENT_ROOT_DIR"/nodes/node-*.json 2>/dev/null | wc -l)"
  if [[ $rc -ne 0 ]]; then
    _json_fail INTERNAL "导入失败: $(printf '%s' "$out" | tail -2 | tr '\n' ' ')" \
      "$(python3 - "$prefix" "$before" "$after" <<'PY'
import json, sys
p, b, a = sys.argv[1:4]
print(json.dumps({"source_id": p, "node_count_before": int(b), "node_count_after": int(a)}))
PY
)" 1
  fi
  emit "$(python3 - "$prefix" "$before" "$after" "$(printf '%s' "$out" | tail -3 | tr '\n' ' ' | cut -c1-300)" <<'PY'
import json, sys
p, b, a, log = sys.argv[1:5]
print(json.dumps({"source_id": p, "node_count_before": int(b),
                  "node_count_after": int(a), "log_tail": log}, ensure_ascii=False))
PY
)" "imported"
}

# ------------------------------------------------------------------ client remove
cmd_client_remove() {
  [[ -f "$CLIENT_SH" ]] || _json_fail UNSUPPORTED "未安装客户端组件" "null" 3
  local sid=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --source-id) _need_value --source-id "$#" "${2:-}"; sid="$2"; shift 2 ;;
      --json) shift ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2 ;;
    esac
  done
  [[ -n "$sid" ]] || _json_fail INVALID_ARGUMENT "必须给 --source-id" "null" 2

  python3 - "$CLIENT_ROOT_DIR" "$sid" <<'PY' > /tmp/.kctl-rm.$$
import json, os, sys, glob
croot, sid = sys.argv[1:3]
subs_f = os.path.join(croot, "subscriptions.json")
doc = {"subs": []}
if os.path.isfile(subs_f):
    try: doc = json.load(open(subs_f, encoding="utf-8"))
    except Exception: doc = {"subs": []}
key = "subs" if "subs" in doc else "subscriptions"
subs = doc.get(key) or []
match = [s for s in subs if (s.get("prefix") == sid or s.get("id") == sid)]
if not match:
    print(json.dumps({"source_id": sid, "removed": False, "nodes_deleted": 0,
                      "reason": "source not found (idempotent)"}))
    sys.exit(0)
prefix = match[0].get("prefix") or sid
removed_files = []
for p in glob.glob(os.path.join(croot, "nodes", "node-%s-*" % prefix)) + \
         glob.glob(os.path.join(croot, "nodes", "node-%s.*" % prefix)):
    try:
        os.remove(p); removed_files.append(os.path.basename(p))
    except OSError:
        pass
doc[key] = [s for s in subs if not (s.get("prefix") == prefix or s.get("id") == sid)]
tmp = subs_f + ".kctl-tmp"
json.dump(doc, open(tmp, "w", encoding="utf-8"), ensure_ascii=False, indent=2)
os.replace(tmp, subs_f)
print(json.dumps({"source_id": prefix, "removed": True,
                  "nodes_deleted": len([f for f in removed_files if f.endswith(".json")]),
                  "files_deleted": len(removed_files)}, ensure_ascii=False))
PY
  local rc=$?; local out; out="$(cat /tmp/.kctl-rm.$$ 2>/dev/null)"; rm -f /tmp/.kctl-rm.$$
  if [[ $rc -ne 0 || -z "$out" ]]; then _json_fail INTERNAL "删除失败" "null" 1; fi
  emit "$out" "removed"
}

# ------------------------------------------------------------------ client check/apply
cmd_client_action() {  # $1=check（client.sh 真实存在的 CLI 子命令，见 client.sh:2411-2425）
  [[ -f "$CLIENT_SH" ]] || _json_fail UNSUPPORTED "未安装客户端组件" "null" 3
  local act="$1" out rc
  out="$(CLIENT_ROOT="$CLIENT_ROOT_DIR" bash "$CLIENT_SH" "$act" 2>&1 </dev/null)"; rc=$?
  local tail; tail="$(printf '%s' "$out" | tail -4 | tr '\n' ' ' | cut -c1-400)"
  if [[ $rc -ne 0 ]]; then
    _json_fail INTERNAL "$act 失败: $tail" "null" 1
  fi
  emit "$(python3 - "$act" "$tail" <<'PY'
import json, sys
print(json.dumps({"action": sys.argv[1], "ok": True, "log_tail": sys.argv[2]}, ensure_ascii=False))
PY
)" "ok"
}

# V-15: client.sh 的 CLI **没有 apply 分支** —— client.sh:2411-2425 的 case 只有
# install/init/add/list/del/update/check/start/stop/restart/reload/status/service/
# install-ui/info，`apply` 落到 `*)` 打印用法并 exit 1，所以旧派发
# `cmd_client_action apply` 恒失败（永远是 INTERNAL，而不是"不支持"）。
# 修复：不在 kctl 里新写任何配置逻辑，只编排本项目**已有**的两个入口：
#   check   → client.sh:2417 / client_check_cli()（配置校验，不通过就不动服务）
#   restart → client.sh:2420 / do_restart()（stop+start；未运行时 do_start 会拉起）
# 用 restart 而非 reload：do_reload() 在"进程没在跑"时直接 return 1
# （client.sh:1978「sing-box 未运行, 无需重载」），restart 两种状态都成立。
cmd_client_apply() {
  [[ -f "$CLIENT_SH" ]] || _json_fail UNSUPPORTED "未安装客户端组件" "null" 3
  local out rc chk_tail run_tail
  out="$(CLIENT_ROOT="$CLIENT_ROOT_DIR" bash "$CLIENT_SH" check 2>&1 </dev/null)"; rc=$?
  chk_tail="$(printf '%s' "$out" | tail -3 | tr '\n' ' ' | cut -c1-240)"
  if [[ $rc -ne 0 ]]; then
    _json_fail INTERNAL "apply 取消: 配置检查未通过 ($chk_tail)" \
      '{"step":"check","ok":false}' 1
  fi
  out="$(CLIENT_ROOT="$CLIENT_ROOT_DIR" bash "$CLIENT_SH" restart 2>&1 </dev/null)"; rc=$?
  run_tail="$(printf '%s' "$out" | tail -3 | tr '\n' ' ' | cut -c1-240)"
  if [[ $rc -ne 0 ]]; then
    _json_fail INTERNAL "apply 失败: 重启未成功 ($run_tail)" \
      '{"step":"restart","ok":false}' 1
  fi
  emit "$(python3 - "$chk_tail" "$run_tail" <<'PY'
import json, sys
print(json.dumps({"action": "apply", "ok": True, "steps": ["check", "restart"],
                  "check_log": sys.argv[1], "restart_log": sys.argv[2]}, ensure_ascii=False))
PY
)" "applied"
}

# ------------------------------------------------------------------ server nodes
cmd_server_nodes() {
  [[ -d "$ROOT/config" ]] || _json_fail UNSUPPORTED "未安装服务端组件" "null" 3
  # V-19: 旧实现自己 glob config/*.json、只跳过 "00-" 前缀 —— 01-dns/02-rule-set/03-route
  # 这类固定分片照样进解析，portforward-NN/outbound-NN 的 direct/mixed inbound 更会被
  # 当成节点列出来。现在统一由 server_node_files 给出节点分片清单（口径见其上方注释）。
  local listf="/tmp/.kctl-snf.$$"
  server_node_files > "$listf"
  python3 - "$ROOT/config" "$listf" <<'PY' > /tmp/.kctl-sn.$$
import json, os, sys
cdir, listf = sys.argv[1:3]
nodes = []
unreadable = 0
for line in open(listf, encoding="utf-8"):
    p = line.strip()
    if not p:
        continue
    name = os.path.basename(p)
    try:
        doc = json.load(open(p, encoding="utf-8"))
    except Exception:
        unreadable += 1      # 分片在、但读不出来: 不静默当成 0 节点, 显式报出来
        continue
    for ib in (doc.get("inbounds") or []):
        nodes.append({"id": ib.get("tag") or name, "protocol": ib.get("type", ""),
                      "port": ib.get("listen_port"), "file": name})
out = {"node_count": len(nodes), "nodes": nodes}
if unreadable:
    out["unreadable_shards"] = unreadable
print(json.dumps(out, ensure_ascii=False))
PY
  rm -f "$listf"
  local out; out="$(cat /tmp/.kctl-sn.$$)"; rm -f /tmp/.kctl-sn.$$
  emit "$out" "ok"
}

# ------------------------------------------------------------------ server config validate
# 本版内核**按单文件**校验：`sing-box check -c <file>`（没有 `-C <dir>` 的合并语义，
# 目录模式是 1.12+ 才有的行为差异，这里不依赖它）。因此对 config/*.json 逐个 check，
# **全部** rc=0 才 valid:true；只要有一个失败就 INVALID_CONFIG(1) 并带 failures[]。
VALIDATE_TAIL_BYTES=400   # output_tail 只保留末尾若干字节，防止把整份 stderr 灌进 JSON

cmd_server_config() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    validate) cmd_server_config_validate "$@" ;;
    "")       _json_fail INVALID_ARGUMENT "缺少 config 子命令 (validate)" "null" 2 ;;
    *)        _json_fail UNSUPPORTED "server config $sub 未实现" "null" 3 ;;
  esac
}

cmd_server_config_validate() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --json) shift ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2 ;;
    esac
  done
  [[ -d "$ROOT/config" ]] || _json_fail UNSUPPORTED "未安装服务端组件（缺少 config/）" "null" 3
  local bin
  bin="$(bin_path)" || _json_fail UNSUPPORTED "未找到可执行的 sing-box 内核二进制（先安装内核）" "null" 3
  local cdir; cdir="$(cd "$ROOT/config" && pwd)"
  local -a files=(); local f
  for f in "$cdir"/*.json; do [[ -f "$f" ]] && files+=("$f"); done
  # 空集合不报 valid:true —— 那等于把"没校验任何东西"说成校验通过（假成功）。
  (( ${#files[@]} )) || _json_fail UNSUPPORTED "config/ 下没有 *.json 可校验" "null" 3

  local resf="/tmp/.kctl-validate.$$" msgf="/tmp/.kctl-vmsg.$$" out rc
  : > "$resf"
  for f in "${files[@]}"; do
    out="$("$bin" check -c "$f" 2>&1)"; rc=$?
    python3 -c 'import json, sys
print(json.dumps({"file": sys.argv[1], "rc": int(sys.argv[2]),
                  "output_tail": sys.argv[3].strip()[-int(sys.argv[4]):]}, ensure_ascii=False))' \
      "$f" "$rc" "$out" "$VALIDATE_TAIL_BYTES" >> "$resf"
  done
  out="$(python3 - "$cdir" "$resf" "$msgf" "$VALIDATE_TAIL_BYTES" <<'PY'
import json, sys
cdir, resf, msgf, tailn = sys.argv[1:5]
recs = [json.loads(l) for l in open(resf, encoding="utf-8") if l.strip()]
fails = [{"file": r["file"], "output_tail": r["output_tail"]}
         for r in recs if r["rc"] != 0]
doc = {"kernel": "sing-box", "config": cdir, "valid": not fails,
       "cmd": "sing-box check -c <file>", "output_tail": ""}
if fails:
    doc["failures"] = fails
    doc["checked"] = len(recs)
    doc["failed"] = len(fails)
open(msgf, "w", encoding="utf-8").write("%d/%d" % (len(fails), len(recs)))
print(json.dumps(doc, ensure_ascii=False))
PY
)"
  local nfail; nfail="$(cat "$msgf" 2>/dev/null)"
  rm -f "$resf" "$msgf"
  if [[ "${nfail%%/*}" == "0" ]]; then
    emit "$out" "valid"
    return 0
  fi
  _json_fail INVALID_CONFIG "配置校验失败: ${nfail} 个文件未通过 sing-box check" "$out" 1
}

# ------------------------------------------------------------------ server stats
# 契约：R3-CONTRACT.md §2.1 / §2.4（B3 sing-box）。
#
#   kctl.sh server stats enable  --json   幂等；写片段 + check + 重启 + 复查端口
#   kctl.sh server stats disable --json   幂等；删片段 + check + 重启 + 复查端口
#   kctl.sh server stats status  --json   只读（不写、不重启、不跑内核）
#
# 回执 data 固定 7 键（enabled/endpoint/granularity/format/secret_file/config_ref/reason），
# 外加**只增不改**的观测键（listening/unit/unit_state/units/notes）。
#
# 内核事实（不许美化）：本构建**未编译 with_v2ray_api** → 没有 per-inbound 计数，
# clash_api 只能给整机聚合。granularity 恒为 "aggregate"；endpoint 是 /traffic
# 与 /connections 的基址，不是"某个节点的读数"。
#
# 文件只有一份：config/00-clash-api.json。写/删都在 conf/core.sh 的 stats_*
# 函数里；本文件只做"参数校验 → 调 core.sh → check → 重启 → 复查 → 出 JSON"。
SB_STATS_FILE="00-clash-api.json"
SB_STATS_CONTROLLER="127.0.0.1:19003"
STATS_WAIT="${KCTL_STATS_WAIT:-10}"        # 重启后等端口变化的最大秒数
_AGG_NOTE='本构建未编译 with_v2ray_api，clash_api 只能给整机聚合（拿不到分入口/单节点计数）'

_stats_conf_dir() {  # 协议模块目录（与 _node_conf_dir 同口径：部署 conf/ 优先）
  local c
  for c in "$ROOT/conf" "$ROOT/src/conf"; do
    [[ -f "$c/lib.sh" ]] && { printf '%s' "$c"; return 0; }
  done
  printf '%s' "$ROOT/conf"
}

_stats_unit() {
  local u="${SB_SERVICE:-sing-box}"
  [[ "$u" == *.service ]] || u="$u.service"
  printf '%s' "$u"
}

# 本机有没有这个 systemd 单元。沙箱/非 systemd 布局下为 false：那时不做重启，
# 也不拿"端口必须在听"去判失败（否则纯文件级测试全是假红）。
_stats_unit_known() {
  command -v systemctl >/dev/null 2>&1 || return 1
  local st
  st="$(systemctl show -p LoadState "$(_stats_unit)" 2>/dev/null)"
  [[ "$st" == *"LoadState=loaded"* ]]
}

_stats_unit_state() {
  _stats_unit_known || { printf 'not_applicable'; return 0; }
  local s
  s="$(systemctl is-active "$(_stats_unit)" 2>/dev/null | head -1)"
  printf '%s' "${s:-unknown}"
}

# 端口是否真的在听：直接对 127.0.0.1:<port> 做 TCP 握手。
# （clash_api 是 TCP；connect 成功 = 有东西在听，比 grep ss 的列更少误判。）
_stats_port_open() {  # $1=port -> rc 0 = open
  python3 - "$1" <<'PY'
import socket, sys
try:
    port = int(sys.argv[1])
except Exception:
    sys.exit(2)
try:
    c = socket.create_connection(("127.0.0.1", port), timeout=1.0)
    c.close()
except Exception:
    sys.exit(1)
PY
}

# 重启：走 lib.sh 的 sb_reload（先 check 再 restart，与面板/删节点同一份逻辑）。
# 输出全部进日志再脱色，避免 ANSI 序列污染 JSON。
# rc: 0 成功 / 1 失败 / 2 本机无 systemd 单元（跳过）
_stats_reload() {  # $1=日志文件
  local log="$1" confdir bin
  _stats_unit_known || return 2
  confdir="$(_stats_conf_dir)"
  bin="$(bin_path)" || bin="$ROOT/sing-box"
  ( cd "$ROOT" && env -i PATH="$PATH" HOME="${HOME:-/root}" \
      SB_ROOT="$ROOT" SB_CONFIG_DIR="$ROOT/config" SB_OUT_DIR="$ROOT/out" \
      SB_BACKUP_DIR="$ROOT/backup" SB_BIN="$bin" SB_SERVICE="$(_stats_unit)" \
      bash -c 'source "$1/lib.sh" >/dev/null 2>&1 && sb_reload' _ "$confdir" ) \
    </dev/null >"$log" 2>&1
}

_stats_log_tail() {  # $1=日志文件
  sed -e 's/\x1b\[[0-9;]*m//g' "$1" 2>/dev/null | tr -d '\r' \
    | grep -v '^$' | tail -3 | tr '\n' ' ' | cut -c1-300
}

# 等端口变成期望状态（最多 $STATS_WAIT 秒）。$2 = open|closed
_stats_wait_port() {  # $1=port $2=open|closed
  local port="$1" want="$2" i=0
  while (( i <= STATS_WAIT )); do
    if _stats_port_open "$port"; then
      [[ "$want" == "open" ]] && return 0
    else
      [[ "$want" == "closed" ]] && return 0
    fi
    sleep 1; i=$(( i + 1 ))
  done
  [[ "$want" == "open" ]] && return 1
  # closed 的最终判定：再问一次，避免"刚好在这一秒关了"被算成失败
  _stats_port_open "$port" && return 1
  return 0
}

# config/*.json 的持有文件 sha 汇总（**排除**本工具的片段）。
# 用途：enable/disable 全程断言"一个节点片段都没被碰过"。
# 输出: "<n> 个文件 sha256:<总哈希>"
_stats_node_sha() {
  local f cdir="$ROOT/config"
  local -a files=()
  for f in "$cdir"/*.json; do
    [[ -f "$f" ]] || continue
    [[ "$(basename "$f")" == "$SB_STATS_FILE" ]] && continue
    files+=("$f")
  done
  (( ${#files[@]} )) || { printf '0 个文件 sha256:-'; return 0; }
  local sum
  sum="$(cd "$cdir" && LC_ALL=C ls -1 *.json 2>/dev/null | grep -vx "$SB_STATS_FILE" \
        | while read -r n; do printf '%s  %s\n' "$(sha256sum "$n" | awk '{print $1}')" "$n"; done \
        | sha256sum | awk '{print $1}')"
  printf '%s 个文件 sha256:%s' "${#files[@]}" "$sum"
}

_stats_config_ref() { printf '%s/config/%s' "$ROOT" "$SB_STATS_FILE"; }
_stats_endpoint() { printf 'http://%s' "$SB_STATS_CONTROLLER"; }

# 公共数据体。$1=enabled(true/false) $2=listening(true/false/null) $3=reason
_stats_data() {
  python3 - "$1" "$2" "${3:-}" "$(_stats_config_ref)" \
           "$(_stats_endpoint)" "$(_stats_unit)" "$(_stats_unit_state)" <<'PY'
import json, sys
enabled, listening, reason, cref, ep, unit, ustate = (list(sys.argv[1:8]) + [""]*7)[:7]
def tri(v):
    return True if v == "true" else (False if v == "false" else None)
print(json.dumps({
    "enabled": enabled == "true",
    "endpoint": ep if enabled == "true" else None,
    "granularity": "aggregate",
    "format": "clash-api",
    # clash_api 没有 secret 概念，本片段也没配 secret —— 如实给 null，
    # 不给一个假路径让调用方去读。
    "secret_file": None,
    "config_ref": cref,
    "reason": reason or None,
    # ---- 只增不改的观测键 ----
    "listening": tri(listening),
    "unit": unit,
    "unit_state": ustate,
    # 单位与口径写进回执，前端别猜
    "units": {
        "traffic": "bytes/second（GET /traffic 的 up/down 是整机瞬时速率）",
        "connections_total": "bytes（GET /connections 的 uploadTotal/downloadTotal 是整机自进程启动累计）",
    },
    "notes": [
        "本构建未编译 with_v2ray_api，clash_api 只能给整机聚合（拿不到分入口/单节点计数）",
        "取数: GET %s/traffic 与 GET %s/connections" % (ep, ep),
        "只绑回环 127.0.0.1:19003；clash_api 无强鉴权，不要暴露到 0.0.0.0",
    ],
}, ensure_ascii=False))
PY
}

cmd_server_stats() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    enable|disable|status) ;;
    "") _json_fail INVALID_ARGUMENT "缺少 server stats 子命令 (enable|disable|status)" "null" 2 ;;
    *)  _json_fail UNSUPPORTED "server stats $sub 未实现" "null" 3 ;;
  esac
  while (( $# )); do
    case "$1" in
      --json) shift ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1（用法: server stats $sub [--json]）" "null" 2 ;;
    esac
  done

  # ---- 依赖门控：与 capabilities.server.stats 用同一套判据 ----
  [[ -d "$ROOT/config" ]] || _json_fail UNSUPPORTED "未安装服务端组件（缺少 config/）" "null" 3
  local bin; bin="$(bin_path)" || bin="$ROOT/sing-box"
  local core_sh; core_sh="$(_core_sh)" || core_sh=""
  local cdir; cdir="$(cd "$ROOT/config" && pwd)"
  local frag="$cdir/$SB_STATS_FILE"
  local port="${SB_STATS_CONTROLLER##*:}"

  # ================= status（只读：不写文件、不重启、不跑内核）=================
  if [[ "$sub" == "status" ]]; then
    local enabled="false" listening="null" reason="" norm=""
    if [[ -f "$frag" ]]; then
      norm="$(tr -d '[:space:]' < "$frag" 2>/dev/null)"
      if [[ "$norm" == "{\"experimental\":{\"clash_api\":{\"external_controller\":\"$SB_STATS_CONTROLLER\"}}}" ]]; then
        enabled="true"
        if _stats_port_open "$port"; then listening="true"; else listening="false"; fi
      else
        reason="片段 $SB_STATS_FILE 存在但内容不是本工具写入的形态（缺 experimental.clash_api.external_controller=$SB_STATS_CONTROLLER），不计为已开启；执行 server stats enable 会先备份再重写"
      fi
    else
      reason="未开启（默认关闭）：config/$SB_STATS_FILE 不存在；执行 kctl.sh server stats enable 可开启（只绑 127.0.0.1:19003）"
    fi
    local smsg
    if [[ "$enabled" == "true" ]]; then smsg="已开启 → $(_stats_endpoint)"; else smsg="未开启"; fi
    emit "$(_stats_data "$enabled" "$listening" "$reason")" \
      "sing-box 用量统计: $smsg；$_AGG_NOTE"
    return 0
  fi

  [[ -x "$bin" ]] || _json_fail UNSUPPORTED "未找到可执行的 sing-box 内核二进制（先安装内核）: $bin" "null" 3
  [[ -n "$core_sh" ]] || _json_fail UNSUPPORTED "未找到 conf/core.sh（片段的读写在里面）" "null" 3

  local sha_before; sha_before="$(_stats_node_sha)"
  local tmph; tmph="$(mktemp)" || _json_fail INTERNAL "mktemp 失败" "null" 1

  # ================= disable =================
  if [[ "$sub" == "disable" ]]; then
    if [[ ! -f "$frag" ]]; then
      # 幂等：本来就没开 → 成功返回，且**不重启**（没动配置就不该断流）
      rm -f "$tmph"
      emit "$(_stats_data false null "")" \
        "sing-box 用量统计已是关闭状态（片段不存在：未重启、未改动任何配置）；$_AGG_NOTE"
      return 0
    fi
    env -i PATH="$PATH" HOME="${HOME:-/root}" SB_ROOT="$ROOT" SB_CONFIG_DIR="$cdir" \
      SB_STATS_FILE="$SB_STATS_FILE" SB_STATS_CONTROLLER="$SB_STATS_CONTROLLER" \
      bash "$core_sh" stats disable </dev/null >"$tmph" 2>&1
    local rc=$?
    if (( rc != 0 )); then
      local t; t="$(_stats_log_tail "$tmph")"; rm -f "$tmph"
      _json_fail INTERNAL "删除片段失败 (exit=$rc): $t" "{\"config_ref\":\"$(_stats_config_ref)\"}" 1
    fi
    rm -f "$tmph"

    # 删完仍须过整目录 check（片段删错了会让 check 红 → 立刻报出来）
    local cout crc=0
    cout="$("$bin" check -D "$ROOT" -C "$cdir" 2>&1)" || crc=$?
    if (( crc != 0 )); then
      _json_fail INVALID_CONFIG \
        "删除片段后 sing-box check 失败 (rc=$crc)：$(printf '%s' "$cout" | tail -5 | tr '\n' ' ')" \
        "{\"config_ref\":\"$(_stats_config_ref)\"}" 1
    fi

    local rlog; rlog="$(mktemp)"
    local rrc=0; _stats_reload "$rlog" || rrc=$?
    local rtail; rtail="$(_stats_log_tail "$rlog")"; rm -f "$rlog"
    local svc="restarted" listening="null" port_closed="false"
    if (( rrc == 2 )); then
      svc="not_applicable"
    elif (( rrc != 0 )); then
      _json_fail INTERNAL "片段已删除但重启失败 (exit=$rrc): $rtail" \
        "{\"config_ref\":\"$(_stats_config_ref)\"}" 1
    fi
    if _stats_wait_port "$port" closed; then
      port_closed="true"; listening="false"
    else
      listening="true"
    fi
    local sha_after; sha_after="$(_stats_node_sha)"
    local same="true"; [[ "$sha_before" == "$sha_after" ]] || same="false"
    local data
    data="$(python3 - "$(_stats_data false "$listening" "")" "$svc" "$port_closed" "$same" \
                    "$sha_before" "$sha_after" <<'PY'
import json, sys
base = json.loads(sys.argv[1])
base.update({"service": sys.argv[2], "port_closed": sys.argv[3] == "true",
             "node_fragments_unchanged": sys.argv[4] == "true",
             "node_fragments_sha_before": sys.argv[5],
             "node_fragments_sha_after": sys.argv[6]})
print(json.dumps(base, ensure_ascii=False))
PY
)"
    local msg="已关闭 sing-box 用量统计：片段已删除、sing-box check rc=0"
    (( rrc == 2 )) && msg="$msg（本机无 systemd 单元，跳过重启）"
    if [[ "$port_closed" == "true" ]]; then msg="$msg、端口 $port 已关闭"
    else msg="$msg、⚠ 端口 $port 仍在监听"; fi
    [[ "$same" == "true" ]] || msg="$msg、⚠ 节点片段发生了变化"
    emit "$data" "$msg；$_AGG_NOTE"
    return 0
  fi

  # ================= enable =================
  if [[ -f "$frag" ]]; then
    # 幂等：已是目标形态就不重写；但仍复查端口，避免"文件在、进程没起"
    local listening="null"
    if _stats_port_open "$port"; then listening="true"; else listening="false"; fi
    rm -f "$tmph"
    emit "$(_stats_data true "$listening" "")" \
      "sing-box 用量统计已开启（幂等：片段已存在且内容一致，本次未重写、未重启）→ $(_stats_endpoint)；$_AGG_NOTE"
    return 0
  fi

  # 1) 写片段（conf/core.sh 的 stats_write_fragment；只绑 127.0.0.1）
  env -i PATH="$PATH" HOME="${HOME:-/root}" SB_ROOT="$ROOT" SB_CONFIG_DIR="$cdir" \
    SB_STATS_FILE="$SB_STATS_FILE" SB_STATS_CONTROLLER="$SB_STATS_CONTROLLER" \
    bash "$core_sh" stats enable </dev/null >"$tmph" 2>&1
  local wrc=$?
  local wtail; wtail="$(_stats_log_tail "$tmph")"; rm -f "$tmph"
  if (( wrc != 0 )) || [[ ! -f "$frag" ]]; then
    [[ -f "$frag" ]] && rm -f "$frag"   # 半成品一律清掉，配置目录回到原样
    _json_fail INTERNAL "写入 clash_api 片段失败 (exit=$wrc): $wtail" \
      "{\"config_ref\":\"$(_stats_config_ref)\"}" 1
  fi

  # 2) sing-box check -D <root> -C <config>：不过就删片段回滚
  local cout crc=0
  cout="$("$bin" check -D "$ROOT" -C "$cdir" 2>&1)" || crc=$?
  if (( crc != 0 )); then
    rm -f "$frag"
    local rc2=0; "$bin" check -D "$ROOT" -C "$cdir" >/dev/null 2>&1 || rc2=$?
    local rb=""; (( rc2 == 0 )) && rb="（回滚后 check rc=0）"
    _json_fail INVALID_CONFIG \
      "clash_api 片段未通过 sing-box check (rc=$crc)，已删除片段回滚$rb：$(printf '%s' "$cout" | tail -5 | tr '\n' ' ')" \
      "$(python3 - "$(_stats_config_ref)" "$crc" "$rc2" <<'PY'
import json, sys
print(json.dumps({"config_ref": sys.argv[1], "check_rc": int(sys.argv[2]),
                  "rolled_back": True, "check_rc_after_rollback": int(sys.argv[3])}))
PY
)" 1
  fi

  # 3) 重启（sb_reload：check 通过才 restart）
  local rlog; rlog="$(mktemp)"
  local rrc=0; _stats_reload "$rlog" || rrc=$?
  local rtail; rtail="$(_stats_log_tail "$rlog")"; rm -f "$rlog"
  if (( rrc == 1 )); then
    # 重启失败 → 删片段 + 再重启，回到开启前的运行状态，然后如实报错
    rm -f "$frag"
    local rlog2; rlog2="$(mktemp)"; _stats_reload "$rlog2" >/dev/null 2>&1 || true; rm -f "$rlog2"
    _json_fail INTERNAL "重启内核失败，已删除片段并再次重启回滚: $rtail" \
      "$(python3 - "$(_stats_config_ref)" <<'PY'
import json, sys
print(json.dumps({"config_ref": sys.argv[1], "rolled_back": True, "check_rc": 0}))
PY
)" 1
  fi

  # 4) 复查端口在听（clash_api 是 TCP；connect 成功才算真的生效）
  local svc="restarted" listening="false"
  if (( rrc == 2 )); then
    svc="not_applicable"; listening="null"   # 无 systemd：无法证明端口，不编造 true
  elif _stats_wait_port "$port" open; then
    listening="true"
  else
    # 片段在、check 过、端口不听 → 本次开启**不算成功**：删片段回滚。
    # 绝不让调用方拿着 enabled:true 却一个数都取不到（那是最坏的一种假成功）。
    rm -f "$frag"
    local rlog3; rlog3="$(mktemp)"; _stats_reload "$rlog3" >/dev/null 2>&1 || true; rm -f "$rlog3"
    _json_fail INTERNAL \
      "clash_api 片段已写入且 sing-box check 通过，但重启后 $SB_STATS_CONTROLLER 不在听；已删除片段并重启回滚" \
      "$(python3 - "$(_stats_config_ref)" <<'PY'
import json, sys
print(json.dumps({"config_ref": sys.argv[1], "rolled_back": True,
                  "reason": "port_not_listening_after_restart"}))
PY
)" 1
  fi

  local sha_after; sha_after="$(_stats_node_sha)"
  local same="true"; [[ "$sha_before" == "$sha_after" ]] || same="false"
  local data
  data="$(python3 - "$(_stats_data true "$listening" "")" "$svc" "$same" \
                  "$sha_before" "$sha_after" <<'PY'
import json, sys
base = json.loads(sys.argv[1])
base.update({"service": sys.argv[2],
             "node_fragments_unchanged": sys.argv[3] == "true",
             "node_fragments_sha_before": sys.argv[4],
             "node_fragments_sha_after": sys.argv[5]})
print(json.dumps(base, ensure_ascii=False))
PY
)"
  local msg="已开启 sing-box 用量统计：写入 config/$SB_STATS_FILE（仅回环 127.0.0.1:19003）、sing-box check rc=0、内核已重启、端口在听"
  (( rrc == 2 )) && msg="已写入 config/$SB_STATS_FILE（仅回环 127.0.0.1:19003）、sing-box check rc=0（本机无 systemd 单元，未重启、端口未验证）"
  [[ "$same" == "true" ]] || msg="$msg、⚠ 节点片段发生了变化"
  emit "$data" "$msg；$_AGG_NOTE"
  return 0
}

# ------------------------------------------------------------------ server firewall
# 只读探测：不改规则、不重启服务、不写文件。
_firewall_probe() {  # $1=name(可选) -> stdout: JSON data
  python3 - "$1" "$(id -u 2>/dev/null || echo -1)" <<'PY'
import json, os, shutil, subprocess, sys

name = (sys.argv[1] if len(sys.argv) > 1 else "") or ""
try:
    uid = int(sys.argv[2])
except Exception:
    uid = -1

def has(cmd):
    return shutil.which(cmd) is not None

def run(cmd, timeout=3):
    try:
        r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           text=True, timeout=timeout)
        return r.returncode, (r.stdout or "").strip(), (r.stderr or "").strip()
    except Exception as e:
        return 127, "", str(e)

notes = []
backends = {}

# catSafety（按常见命令名探测；只读不执行）
catsafety_cmd = None
for c in ("catsafety", "cat-safety", "cat_safety", "catsafe"):
    if has(c):
        catsafety_cmd = c
        break
catsafety_present = catsafety_cmd is not None
backends["catSafety"] = {"present": catsafety_present, "command": catsafety_cmd}
if not catsafety_present:
    notes.append("catSafety: 未检测到命令（catsafety/cat-safety/cat_safety/catsafe）")

# ufw
ufw_present = has("ufw")
ufw_active = None
ufw_detail = None
if ufw_present:
    conf = "/etc/ufw/ufw.conf"
    if os.path.isfile(conf):
        try:
            txt = open(conf, "r", encoding="utf-8", errors="ignore").read()
            for line in txt.splitlines():
                line = line.strip()
                if line.upper().startswith("ENABLED="):
                    ufw_active = line.split("=", 1)[1].strip().lower() in ("yes", "true", "1")
                    ufw_detail = line
                    break
        except Exception as e:
            notes.append(f"ufw: 读取 {conf} 失败: {e}")
    if ufw_active is None:
        notes.append("ufw: 已安装，但无法仅凭文件确认是否启用（未读到 ENABLED=）")
else:
    notes.append("ufw: 未安装")
backends["ufw"] = {"present": ufw_present, "active": ufw_active, "detail": ufw_detail}

# firewalld
firewalld_present = has("firewall-cmd")
if firewalld_present:
    if has("systemctl"):
        rc, out, _ = run(["systemctl", "is-active", "firewalld"])
        firewalld_active = (out == "active")
        backends["firewalld"] = {"present": True, "active": firewalld_active, "service_state": out or "unknown"}
    else:
        backends["firewalld"] = {"present": True, "active": None, "service_state": "unknown(no-systemctl)"}
        notes.append("firewalld: firewall-cmd 存在但无 systemctl，无法确认 active 状态")
else:
    backends["firewalld"] = {"present": False, "active": False}

# nft
nft_present = has("nft")
if nft_present:
    rc, out, err = run(["nft", "list", "tables"])
    if rc == 0:
        tables = [l.strip() for l in out.splitlines() if l.strip().startswith("table ")]
        backends["nft"] = {"present": True, "ruleset_readable": True, "tables_count": len(tables)}
    else:
        backends["nft"] = {"present": True, "ruleset_readable": False}
        notes.append("nft: 已安装但无法读取规则集（可能需要 root 或 nftables 未启用）")
else:
    backends["nft"] = {"present": False, "ruleset_readable": False}

# iptables
iptables_present = has("iptables")
if iptables_present:
    rc, out, err = run(["iptables", "--version"])
    iptables_detail = out.splitlines()[0] if out else None
    backends["iptables"] = {"present": True, "version": iptables_detail}
else:
    backends["iptables"] = {"present": False}

# 选择主 backend（只读推断）
backend = "none"
reason = None
if catsafety_present:
    backend = "catSafety"
    reason = f"检测到 catSafety 命令: {catsafety_cmd}"
elif backends["firewalld"].get("active") is True:
    backend = "firewalld"
    reason = "firewalld service active"
elif ufw_active is True:
    backend = "ufw"
    reason = "ufw 已启用（/etc/ufw/ufw.conf ENABLED=yes）"
elif nft_present and backends["nft"].get("ruleset_readable") is True:
    backend = "nft"
    reason = "nft 已安装且可读取规则集"
elif iptables_present:
    backend = "iptables"
    reason = "检测到 iptables（未检测到更高优先级的活动后端）"
elif ufw_present:
    backend = "ufw"
    reason = "检测到 ufw（未确认启用）"
elif nft_present:
    backend = "nft"
    reason = "检测到 nft（未确认规则集可读）"
elif firewalld_present:
    backend = "firewalld"
    reason = "检测到 firewalld（未确认 active）"
else:
    backend = "none"
    reason = "未检测到受支持的防火墙后端"

if backend == "none":
    writable = False
    writable_reason = "无可用后端"
elif uid == 0:
    writable = True
    writable_reason = "当前为 root（具备修改权限）；本命令仅读取不修改"
else:
    writable = False
    writable_reason = f"当前 uid={uid} 非 root；本命令仅读取不修改"

data = {
    "name": name or None,
    "backend": backend,
    "writable": writable,
    "reason": reason,
    "notes": notes,
    "probe": {"uid": uid, "writable_reason": writable_reason, "readonly": True},
    "backends": backends,
}
print(json.dumps(data, ensure_ascii=False))
PY
}

cmd_server_firewall_status() {
  local name=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name) _need_value --name "$#" "${2:-}"; name="$2"; shift 2 ;;
      --json) shift ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1（用法: server firewall status [--name N] [--json]）" "null" 2 ;;
    esac
  done
  local data
  data="$(_firewall_probe "$name")" || _json_fail INTERNAL "防火墙状态探测失败" "null" 1
  local msg
  msg="$(python3 - "$data" "$name" <<'PY'
import json, sys
d = json.loads(sys.argv[1]); name = sys.argv[2] or "all"
print(f"防火墙状态（只读探测）: backend={d.get('backend','unknown')} writable={str(bool(d.get('writable'))).lower()} name={name}")
PY
)" || msg="防火墙状态（只读探测）"
  emit "$data" "$msg"
}

cmd_server_firewall_plan() {
  local op="" port="" proto="tcp" name=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --op)    _need_value --op "$#" "${2:-}"; op="$2"; shift 2 ;;
      --port)  _need_value --port "$#" "${2:-}"; port="$2"; shift 2 ;;
      --proto) _need_value --proto "$#" "${2:-}"; proto="$2"; shift 2 ;;
      --name)  _need_value --name "$#" "${2:-}"; name="$2"; shift 2 ;;
      --json)  shift ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1（用法: server firewall plan --op allow|deny --port P [--proto tcp|udp|both] [--name N] [--json]）" "null" 2 ;;
    esac
  done
  [[ -n "$op" ]] || _json_fail INVALID_ARGUMENT "缺少 --op（allow|deny）" "null" 2
  [[ "$op" == "allow" || "$op" == "deny" ]] || _json_fail INVALID_ARGUMENT "非法 --op: $op（仅支持 allow|deny）" "null" 2
  [[ -n "$port" ]] || _json_fail INVALID_ARGUMENT "缺少 --port（1-65535）" "null" 2
  [[ "$port" =~ ^[0-9]+$ ]] || _json_fail INVALID_ARGUMENT "非法 --port: $port（必须是 1-65535 的整数）" "null" 2
  if (( port < 1 || port > 65535 )); then
    _json_fail INVALID_ARGUMENT "非法 --port: $port（必须是 1-65535 的整数）" "null" 2
  fi
  [[ "$proto" == "tcp" || "$proto" == "udp" || "$proto" == "both" ]] || _json_fail INVALID_ARGUMENT "非法 --proto: $proto（仅支持 tcp|udp|both）" "null" 2

  local probe
  probe="$(_firewall_probe "$name")" || _json_fail INTERNAL "防火墙状态探测失败" "null" 1

  local data
  data="$(python3 - "$probe" "$op" "$port" "$proto" "$name" <<'PY'
import json, sys

probe = json.loads(sys.argv[1])
op, port, proto, name = sys.argv[2], int(sys.argv[3]), sys.argv[4], (sys.argv[5] or "")
backend = probe.get("backend") or "none"
writable = bool(probe.get("writable"))
protos = ["tcp", "udp"] if proto == "both" else [proto]

risks = []
notes = []
would_execute = []
blocked = False

# 复用探测结果，不写规则、不重启服务。
if backend == "none":
    blocked = True
    risks.append("未检测到受支持的防火墙后端；plan 仅为诊断结果，不会也不能执行任何规则变更")
elif not writable:
    blocked = True
    risks.append(f"后端 {backend} 当前不可写（{(probe.get('probe') or {}).get('writable_reason','non-root 或不可用')}）；需要 root/对应权限才能真正 apply")

# 计算“将执行”的动作（仅计划，不执行）。命令是代表性动作，实际 apply 需再做幂等检查。
if backend == "ufw":
    for pr in protos:
        would_execute.append({
            "backend": "ufw",
            "cmd": ["ufw", op, f"{port}/{pr}"],
            "note": f"ufw {op} {port}/{pr}（代表性动作；未检查现有规则是否已存在）",
        })
    risks.append("ufw 规则作用域默认按入站常见场景；未指定来源地址/网卡，apply 前需确认作用域")
    if op == "deny":
        risks.append("deny 可能阻断已有业务连接；请确认端口/协议与业务匹配")
elif backend == "firewalld":
    for pr in protos:
        if op == "allow":
            would_execute.append({
                "backend": "firewalld",
                "cmd": ["firewall-cmd", "--permanent", f"--add-port={port}/{pr}"],
                "note": "添加永久放行端口后通常还需 reload 才生效",
            })
            would_execute.append({
                "backend": "firewalld",
                "cmd": ["firewall-cmd", "--reload"],
                "note": "使永久规则生效（reload 有短暂影响风险）",
            })
        else:
            would_execute.append({
                "backend": "firewalld",
                "cmd": ["firewall-cmd", "--permanent", f"--remove-port={port}/{pr}"],
                "note": "deny 计划按“移除该端口放行规则”计算；若规则原本不存在则无实际效果",
            })
            would_execute.append({
                "backend": "firewalld",
                "cmd": ["firewall-cmd", "--reload"],
                "note": "使永久规则生效（reload 有短暂影响风险）",
            })
    risks.append("firewalld zone/target/富规则可能影响最终行为；plan 未展开 zone 级细节")
    if op == "deny":
        risks.append("deny 采用 remove-port 语义（移除放行），不等同于显式 DROP 富规则；若存在其他放行规则仍可能通行")
elif backend == "iptables":
    for pr in protos:
        action = "ACCEPT" if op == "allow" else "DROP"
        would_execute.append({
            "backend": "iptables",
            "cmd": ["iptables", "-I", "INPUT", "-p", pr, "--dport", str(port), "-j", action],
            "note": "代表性 INPUT 规则；未处理 IPv6/ip6tables、重复规则、规则顺序与持久化",
        })
    risks.append("iptables 规则未做幂等检查，重复 apply 可能产生重复规则")
    risks.append("未覆盖 ip6tables/IPv6；未处理持久化（重启后可能丢失，依系统而异）")
    risks.append("直接操作 INPUT 链有锁机/误拦截风险；apply 前必须人工确认")
    if op == "deny":
        risks.append("DROP 会静默丢包；请确认不会影响管理端口或关键业务")
elif backend == "nft":
    for pr in protos:
        action = "accept" if op == "allow" else "drop"
        would_execute.append({
            "backend": "nft",
            "cmd": ["nft", "add", "rule", "inet", "<table>", "<chain>", pr, "dport", str(port), action],
            "note": "占位模板：nft 实际 table/chain 因系统而异，plan 无法安全猜测真实名称",
        })
    blocked = True
    risks.append("nft 规则集结构（table/chain/hook/policy）因系统而异；plan 不生成可直接执行的真实命令")
    risks.append("需要人工确认目标 table/chain 与优先级后才能 apply")
elif backend == "catSafety":
    for pr in protos:
        would_execute.append({
            "backend": "catSafety",
            "cmd": None,
            "note": f"检测到 catSafety，但未探测到稳定的非交互 CLI 契约；无法计算 {op} {port}/{pr} 的具体命令",
        })
    blocked = True
    risks.append("catSafety 命令契约未知；apply 前必须先确认其支持的参数/非交互方式")
else:
    # 未知后端：保持只读诊断
    for pr in protos:
        would_execute.append({
            "backend": backend,
            "cmd": None,
            "note": f"后端 {backend} 无内置 plan 模板；不生成命令",
        })
    blocked = True
    risks.append(f"后端 {backend} 无内置 plan 模板；请先人工确认")

notes.append("本命令为只读 plan：未执行任何防火墙命令、未修改规则、未重启服务")
notes.extend(probe.get("notes") or [])

data = {
    "name": name or None,
    "op": op,
    "port": port,
    "proto": proto,
    "protos": protos,
    "backend": backend,
    "writable": writable,
    "readonly": True,
    "side_effects": False,
    "blocked": blocked,
    "would_execute": would_execute,
    "risks": risks,
    "notes": notes,
    "probe": {
        "uid": (probe.get("probe") or {}).get("uid"),
        "writable_reason": (probe.get("probe") or {}).get("writable_reason"),
        "backend_reason": probe.get("reason"),
        "backends": probe.get("backends") or {},
        "readonly": True,
    },
}
print(json.dumps(data, ensure_ascii=False))
PY
)" || _json_fail INTERNAL "防火墙 plan 计算失败" "null" 1

  local msg
  msg="$(python3 - "$data" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
print(f"防火墙计划（只读）: op={d.get('op')} port={d.get('port')} proto={d.get('proto')} backend={d.get('backend')} blocked={str(bool(d.get('blocked'))).lower()} actions={len(d.get('would_execute') or [])}")
PY
)" || msg="防火墙计划（只读）"
  emit "$data" "$msg"
}

cmd_server_firewall() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    status) cmd_server_firewall_status "$@" ;;
    plan)   cmd_server_firewall_plan "$@" ;;
    "") _json_fail INVALID_ARGUMENT "缺少 server firewall 子命令 (status|plan)" "null" 2 ;;
    *)  _json_fail UNSUPPORTED "server firewall $sub 未实现" "null" 3 ;;
  esac
}

# ------------------------------------------------------------------ server node export
# 只导出**元数据索引**：name / protocol / port / 绝对路径。实现上从不读取 users、
# password、private_key、short_id 等字段，输出字典也只有白名单四个键；
# 末尾再 grep 一遍做二次防线（发现敏感字段名就 INTERNAL，宁可失败也不带出去）。
cmd_server_node_export() {
  local name=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name) _need_value --name "$#" "${2:-}"; name="$2"; shift 2 ;;
      --json) shift ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2 ;;
    esac
  done
  [[ -d "$ROOT/config" ]] || _json_fail UNSUPPORTED "未安装服务端组件（缺少 config/）" "null" 3
  local cdir; cdir="$(cd "$ROOT/config" && pwd)"
  local listf="/tmp/.kctl-export.$$"
  server_node_files > "$listf"
  local out
  out="$(python3 - "$cdir" "$listf" "$name" <<'PY'
import json, os, sys
cdir, listf, want = sys.argv[1:4]
nodes, skipped = [], 0
for line in open(listf, encoding="utf-8"):
    p = line.strip()
    if not p:
        continue
    base = os.path.basename(p)
    stem = base[:-5] if base.endswith(".json") else base
    # 协议 = 文件名前缀（vless-01.json -> vless）；无 '-' 时退回整个 stem
    proto = stem.split("-", 1)[0]
    try:
        doc = json.load(open(p, encoding="utf-8"))
    except Exception:
        skipped += 1         # 读不出来的分片不当成节点导出（不猜端口、不报假节点）
        continue
    ibs = doc.get("inbounds") or []
    port = ibs[0].get("listen_port") if (ibs and isinstance(ibs[0], dict)) else None
    nodes.append({"name": stem, "protocol": proto, "port": port,
                  "config": os.path.join(cdir, base)})
if want:
    nodes = [n for n in nodes if n["name"] == want]
out = {"nodes": nodes}
if skipped:
    out["skipped_unreadable"] = skipped
print(json.dumps(out, ensure_ascii=False))
PY
)"
  rm -f "$listf"
  local cnt
  cnt="$(printf '%s' "$out" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["nodes"]))')"
  if [[ "$cnt" == "0" && -n "$name" ]]; then
    _json_fail NOT_FOUND "未找到节点: $name" \
      "$(python3 -c 'import json,sys; print(json.dumps({"name": sys.argv[1]}, ensure_ascii=False))' "$name")" 4
  fi
  # 二次防线：白名单结构本不该出现这些词；出现即视为缺陷，拒绝输出。
  if printf '%s' "$out" | grep -Eq 'uuid|password|private_key|short_id'; then
    _json_fail INTERNAL "导出结果含敏感字段名，已拒绝输出" "null" 1
  fi
  emit "$(python3 - "$out" <<'PY'
import json, sys
doc = json.loads(sys.argv[1])
data = {"kernel": "sing-box", "secrets_included": False, "nodes": doc["nodes"]}
if doc.get("skipped_unreadable"):
    data["skipped_unreadable"] = doc["skipped_unreadable"]
print(json.dumps(data, ensure_ascii=False))
PY
)" "exported"
}

# ------------------------------------------------------------------ service
# ------------------------------------------------- server node set-endpoint
# `kctl.sh server node set-endpoint --name <片段名> --server <域名> [--sni <域名>]
#                                  [--port <1024-65535|443>] --json`
#
# 调用方是 Argo（handoff/design-2026-12-09/ARGO-KERNEL-ATTACH.md §3）：它把节点的
# 对外地址改到自己的隧道域名上，但**不碰内核配置** —— 本命令改的是"客户端看到的东西"：
#   ① 客户端产物 out/sb_client-<tag>.json、.cdn.json、.yaml
#   ② 分享链接   out/sb_share-<tag>.txt
#   ③ 聚合文件   out/sb_client-all.json / sb_client-all.yaml / sb_links-all.txt
#      里**本节点那一条**（按 tag 精确匹配；别的节点一个字都不动）
#
# ★ 绝不写 config/<proto>-NN.json：那里是 inbound、监听端口、证书、私钥与 REALITY
#   handshake。改它 = 把正在跑的入站改坏。自测用 sha256 前后比对钉住这一条。
# ★ 每个被改的文件先落 <file>.bak-<ts>；写后**读回校验**（再跑一次改写必须 no-op
#   且能读出目标值），校验不过按备份整体还原并回 INTERNAL。
# ★ 幂等：新值与产物里的旧值一致 → 一个字节都不写，changed=false。
#
# 退出码：0 OK / 2 参数 / 3 不支持（UDP-QUIC、REALITY、无客户端产物）/
#         4 节点不存在（data.available 列出可用节点名）/ 1 内部
cmd_server_node_set_endpoint() {
  local name="" server="" sni="" port=""
  while (( $# )); do
    case "$1" in
      --name|--tag) _need_value --name   "$#" "${2:-}"; name="$2";   shift ;;
      --server)     _need_value --server "$#" "${2:-}"; server="$2"; shift ;;
      --sni)        _need_value --sni    "$#" "${2:-}"; sni="$2";    shift ;;
      --port)       _need_value --port   "$#" "${2:-}"; port="$2";   shift ;;
      --json)       shift ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1（set-endpoint 支持 --name/--server/--sni/--port）" "null" 2 ;;
    esac
    shift
  done
  [[ -n "$name" ]] || _json_fail INVALID_ARGUMENT "必须给 --name" "null" 2
  case "$name" in
    */*|.*) _json_fail INVALID_ARGUMENT "--name 不接受路径或隐藏文件: $name" "null" 2 ;;
  esac
  [[ -n "$server" ]] || _json_fail INVALID_ARGUMENT "必须给 --server" "null" 2
  _kctl_domain_ok "$server" || _json_fail INVALID_ARGUMENT \
    "--server 必须是域名形态（不含 scheme/路径/端口，也不是 IP）: $server" "null" 2
  server="$(printf '%s' "$server" | tr 'A-Z' 'a-z')"
  if [[ -n "$sni" ]]; then
    _kctl_domain_ok "$sni" || _json_fail INVALID_ARGUMENT \
      "--sni 必须是域名形态（不含 scheme/路径/端口，也不是 IP）: $sni" "null" 2
    sni="$(printf '%s' "$sni" | tr 'A-Z' 'a-z')"
  else
    sni="$server"      # 走 CDN 时 SNI 就是隧道域名；Argo 两个都传，缺省按 server 走
  fi
  if [[ -n "$port" ]]; then
    [[ "$port" =~ ^[0-9]+$ ]] || _json_fail INVALID_ARGUMENT "--port 必须是数字: $port" "null" 2
    port=$(( 10#$port ))
    # 端口范围 1024-65535；**443 是唯一例外** —— Argo 契约里的默认值就是
    # --port 443（ARGO-KERNEL-ATTACH.md §3），过 CDN 的客户端只连 HTTPS。
    if [[ "$port" -ne 443 ]] && (( port < 1024 || port > 65535 )); then
      _json_fail INVALID_ARGUMENT "--port 范围 1024-65535（CDN 例外 443）: $port" "null" 2
    fi
  fi
  [[ -d "$ROOT/config" ]] || _json_fail UNSUPPORTED "未安装服务端组件（缺少 config/）" "null" 3

  local st="" msg="" data=""
  # 引擎放在 heredoc 里：kctl.sh 是**单文件适配层**，不引入新的分发文件
  # （新增 src/conf/*.py 要走 install.sh 的清单/权限，漏一步就是"装好的机器上没有"）。
  IFS=$'\t' read -r st msg data < <(python3 - "$ROOT" "$ROOT/config" "$ROOT/out" "$ROOT/out" \
      "$name" "$server" "$sni" "${port:-0}" <<'PY'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""内核侧 set-endpoint 引擎（内嵌在 kctl.sh 的 heredoc 里执行）。

契约（Argo 调用方，见 handoff/design-2026-12-09/ARGO-KERNEL-ATTACH.md）：

    kctl.sh server node set-endpoint --name <节点> --server <域名> \
             [--sni <域名>] [--port 443] --json

本引擎只做**客户端可见地址**的一处变更：
  · 分享链接 out/*_share-*.txt / out/sb_share-*.txt 等；
  · 客户端配置产物 out/*_client* / out/<tag>.yaml / out/sb_client-*.json 等；
  · 节点元数据里的 host/sni/port（如 xray 的 out/share/<tag>.json）。
**绝不写服务端片段**：listener / 监听端口 / 证书 / 私钥 / reality 目标一个字都不碰。

安全与可验证性（不是口号，是下面代码在做的事）：
  1. 每个被改的文件先落 <file>.bak-<ts>；
  2. 写前先"演练"一遍（解析不了就一个字节都不写）；
  3. 写后**读回校验**：再跑一次同样的改写必须是 no-op，且能读出目标 server/port/sni；
  4. 校验失败按备份整体还原并回 INTERNAL —— 绝不让调用方以为改成功了。
  5. 幂等：新值与产物里的旧值一致 → 不写任何文件，changed=false。
"""

import base64
import binascii
import glob
import json
import os
import re
import shutil
import sys
import time

KERNEL = "sing-box"
ROOT, CONF, OUT, SHARE = sys.argv[1:5]
NAME, SERVER, SNI = sys.argv[5:8]
WANT_PORT = int(sys.argv[8] or 0)
TS = time.strftime("%Y%m%d-%H%M%S")

PORT = WANT_PORT              # 0 = 沿用产物里的旧端口（读不到才退 443）
OLD = {"host": None, "port": None, "sni": None}
FOLLOW = set()                # "跟随端点"的 Host 头白名单：旧 server / 旧 sni / 新 server
NOTES = []                    # 明确没动的东西（如上下行分离的下行腿）

# ================================================================== sing-box 适配层
def list_nodes():
    names = []
    for p in sorted(glob.glob(os.path.join(CONF, "*.json"))):
        b = os.path.basename(p)[:-5]
        if not b.startswith("00-"):
            names.append(b)
    return names


def fragment_path(name):
    p = os.path.join(CONF, name + ".json")
    return p if os.path.isfile(p) else None


def fragment_info(path, name):
    """读服务端分片只为两件事：能不能改 + config 路径。**永不写它**。"""
    cfg = os.path.abspath(path)
    try:
        doc = json.loads(read(path))
    except (OSError, ValueError) as e:
        done("internal", "节点片段读不出来: %s" % e,
             {"kernel": KERNEL, "node": name, "config": cfg})
    ibs = doc.get("inbounds") or []
    ib = ibs[0] if ibs and isinstance(ibs[0], dict) else {}
    proto = str(ib.get("type") or "").lower()
    tls = ib.get("tls") if isinstance(ib.get("tls"), dict) else {}
    reality = tls.get("reality") if isinstance(tls.get("reality"), dict) else {}
    data = {"protocol": proto, "config": cfg}
    if proto in ("hysteria", "hysteria2", "tuic", "wireguard"):
        data["reason"] = "UDP/QUIC 不能走 CDN（Argo 层已拒 hysteria2）"
        done("unsupported", "节点 %s 是 %s（UDP/QUIC），不能走 CDN —— 本命令不处理"
             % (name, proto), data)
    if reality.get("enabled"):
        data["reason"] = "REALITY 的 sni 是伪装站握手目标，改成 CDN 域名会让连接必坏"
        done("unsupported", "节点 %s 是 REALITY：那里的 sni 是握手目标，不能改成 CDN 域名" % name,
             data)
    return data


def _tag_of(path):
    """sb_client-<tag>.json / .cdn.json / .yaml → <tag>"""
    b = os.path.basename(path)
    for pre in ("sb_client-", "sb_share-"):
        if b.startswith(pre):
            b = b[len(pre):]
    for suf in (".cdn.json", ".json", ".cdn.yaml", ".yaml", ".cdn.txt", ".txt"):
        if b.endswith(suf):
            return b[:-len(suf)]
    return b


def artifacts(name):
    """节点 → [(kind, path, tag)]；聚合产物只改**本节点那一条**（按 tag 精确匹配）。"""
    found = []
    seen = set()

    def add(kind, path, tag=None):
        p = os.path.abspath(path)
        if p in seen or not os.path.isfile(p):
            return
        seen.add(p)
        found.append((kind, p, tag))

    proto, idx = (name.rsplit("-", 1) if "-" in name else (name, ""))
    base = ("%s%s" % (proto, idx)) if idx else name
    tags = []

    for pat, kind in (("sb_client-%s*.json" % base, "client_json"),
                      ("sb_client-%s*.yaml" % base, "client_yaml"),
                      ("sb_share-%s*.txt" % base, "link")):
        for p in sorted(glob.glob(os.path.join(OUT, pat))):
            t = _tag_of(p)
            if t not in tags:
                tags.append(t)
            add(kind, p)
    # 聚合产物（不按节点命名，只能按 tag 精确匹配其中一条）
    tag0 = tags[0] if tags else base
    add("agg_json", os.path.join(OUT, "sb_client-all.json"), tag0)
    add("agg_yaml", os.path.join(OUT, "sb_client-all.yaml"), tag0)
    add("agg_link", os.path.join(OUT, "sb_links-all.txt"), tag0)
    return found


# ================================================================== 通用工具
def done(status, message, data):
    """一行 TAB 分隔结果，交给 kctl.sh 翻译成 schema 1 信封与退出码。"""
    msg = re.sub(r"[\t\r\n]+", " ", str(message or ""))[:400]
    sys.stdout.write("\t".join([status, msg, json.dumps(data, ensure_ascii=False)]) + "\n")
    raise SystemExit(0)


def read(path):
    with open(path, "r", encoding="utf-8", errors="surrogateescape") as fh:
        return fh.read()


def port_val(v):
    if isinstance(v, bool) or v is None:
        return None
    if isinstance(v, int):
        return v
    s = str(v).strip()
    return int(s) if s.isdigit() else None


def indent_of(text, default=2):
    for line in text.splitlines():
        m = re.match(r"^(\s+)\S", line)
        if m:
            return len(m.group(1))
    return default


def b64_decode_tolerant(s):
    s = re.sub(r"\s+", "", s or "")
    s = s.replace("-", "+").replace("_", "/")
    s += "=" * (-len(s) % 4)
    try:
        return base64.b64decode(s)
    except (binascii.Error, ValueError):
        return b""


# ------------------------------------------------------------------ 地址/链接解析
def split_hostport(hp):
    """host:port → (host, port|None)；IPv6 带方括号与裸 IPv6 都认。"""
    hp = hp or ""
    if hp.startswith("["):
        j = hp.find("]")
        if j < 0:
            return hp, None
        h, rest = hp[1:j], hp[j + 1:]
        p = rest[1:] if rest.startswith(":") and rest[1:].isdigit() else ""
        return h, (int(p) if p else None)
    if hp.count(":") > 1:                      # 裸 IPv6（无端口）
        return hp, None
    h, sep, p = hp.rpartition(":")
    if sep and p.isdigit():
        return h, int(p)
    return hp, None


SCHEME_RE = re.compile(r"^([A-Za-z][A-Za-z0-9+.\-]*)://(.*)$", re.S)


def parse_link(line):
    s = (line or "").strip()
    m = SCHEME_RE.match(s)
    if not m:
        return None
    scheme, rest = m.group(1), m.group(2)
    body = rest.split("#", 1)[0]
    frag = rest[len(body):]
    if scheme.lower() == "vmess":
        try:
            obj = json.loads(b64_decode_tolerant(body))
        except (ValueError, UnicodeDecodeError):
            return None
        if not isinstance(obj, dict):
            return None
        return {"kind": "vmess", "scheme": scheme, "obj": obj, "frag": frag}
    base, qsep, query = body.partition("?")
    at = base.rfind("@")
    if at < 0:
        return None
    return {"kind": "uri", "scheme": scheme, "userinfo": base[:at + 1],
            "hostport": base[at + 1:], "query": query, "qsep": qsep, "frag": frag}


def link_parts(line):
    """→ (host, port, sni)，供旧值嗅探与读回校验。"""
    info = parse_link(line)
    if not info:
        return None, None, None
    if info["kind"] == "vmess":
        obj = info["obj"]
        return (obj.get("add") or None, port_val(obj.get("port")),
                obj.get("sni") or None)
    host, port = split_hostport(info["hostport"])
    sni = None
    for part in (info["query"] or "").split("&"):
        k, _, v = part.partition("=")
        if k.lower() in ("sni", "peer", "servername", "server_name") and v:
            sni = v
            break
    return host or None, port, sni


# ------------------------------------------------------------------ 读旧端点
Y_SERVER = re.compile(r"^(\s*)(server):\s*(\S+)\s*$")
Y_PORT = re.compile(r"^(\s*)port:\s*(\d+)\s*$")
Y_SNI = re.compile(r"^(\s*)(servername|sni):\s*(\S*)\s*$")
Y_HOST = re.compile(r"^(\s*)([Hh]ost):\s*(\S+)\s*$")


def _unquote(v):
    v = (v or "").strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
        return v[1:-1], v[0]
    return v, ""


def sniff_share_meta(text):
    doc = json.loads(text)
    if not isinstance(doc, dict):
        return None, None, None
    host = doc.get("host") if isinstance(doc.get("host"), str) else None
    return host or None, port_val(doc.get("port")), (doc.get("sni") or None)


def sniff_client_json(text, tag=None):
    doc = json.loads(text)
    host = port = sni = None
    obs = doc.get("outbounds") if isinstance(doc, dict) else None
    if not isinstance(obs, list):
        obs = [doc] if isinstance(doc, dict) else []
    for ob in obs:
        if not isinstance(ob, dict):
            continue
        if tag is not None and str(ob.get("tag") or "") != tag:
            continue
        st = ob.get("settings")
        if isinstance(st, dict):
            for key in ("vnext", "servers"):
                for v in st.get(key) or []:
                    if not isinstance(v, dict):
                        continue
                    if host is None and isinstance(v.get("address"), str):
                        host = v["address"]
                    if port is None:
                        port = port_val(v.get("port"))
        if host is None and isinstance(ob.get("server"), str):
            host = ob["server"]
        if port is None and "server_port" in ob:
            port = port_val(ob.get("server_port"))
        ss = ob.get("streamSettings")
        if isinstance(ss, dict):
            tl = ss.get("tlsSettings")
            if sni is None and isinstance(tl, dict) and isinstance(tl.get("serverName"), str):
                sni = tl["serverName"]
        tl2 = ob.get("tls")
        if isinstance(tl2, dict):
            if sni is None and isinstance(tl2.get("server_name"), str):
                sni = tl2["server_name"]
        tr = ob.get("transport")
        if sni is None and isinstance(tr, dict) and isinstance(tr.get("headers"), dict):
            hd = tr["headers"]
            for hk in hd:
                if str(hk).lower() == "host" and isinstance(hd[hk], str):
                    sni = hd[hk]
    return host, port, sni


def sniff_client_yaml(text, tag=None):
    host = port = sni = None
    inblk = tag is None
    base_indent = None
    name_re = re.compile(r"^(\s*)-\s+name:\s*(.+?)\s*$")
    plain_name_re = re.compile(r"^(\s*)name:\s*(.+?)\s*$")
    for line in text.splitlines():
        raw = line.rstrip("\r\n")
        if tag is not None:
            m = name_re.match(raw) or plain_name_re.match(raw)
            if m:
                base_indent = len(m.group(1))
                inblk = tag in m.group(2)
                continue
            if not inblk:
                continue
            if raw.strip():
                lead = len(raw) - len(raw.lstrip())
                if base_indent is not None and lead <= base_indent \
                        and not raw.lstrip().startswith("-"):
                    inblk = False
                    continue
        m = Y_SERVER.match(raw)
        if m and host is None:
            host = _unquote(m.group(3))[0] or None
            continue
        m = Y_PORT.match(raw)
        if m and port is None:
            port = int(m.group(2))
            continue
        m = Y_SNI.match(raw)
        if m and sni is None:
            sni = _unquote(m.group(3))[0] or None
            continue
    return host, port, sni


def sniff_link(text, tag=None):
    for line in text.splitlines():
        if tag is not None and tag not in line:
            continue
        h, p, s = link_parts(line)
        if h:
            return h, p, s
    return None, None, None


def sniff(kind, text, tag=None):
    try:
        if kind == "share_meta":
            return sniff_share_meta(text)
        if kind in ("client_json", "agg_json"):
            return sniff_client_json(text, tag)
        if kind in ("client_yaml", "agg_yaml"):
            return sniff_client_yaml(text, tag)
        if kind in ("link", "agg_link"):
            return sniff_link(text, tag)
    except Exception:                       # noqa: BLE001  产物坏 → 当作嗅不到
        return None, None, None
    return None, None, None


# ------------------------------------------------------------------ 改写：链接
def _hostport_str(host, port, had_port):
    h = "[%s]" % host if ":" in host else host
    if port is None:
        return h
    if not had_port and port == 443:
        return h                           # 原本没写端口且默认 443 → 不硬加
    return "%s:%d" % (h, port)


def patch_link(text, follow, tag=None):
    out = []
    ch = False
    for line in text.splitlines(keepends=True):
        if tag is not None and tag not in line:
            out.append(line)
            continue
        nl = "\n" if line.endswith("\n") else ""
        info = parse_link(line)
        if not info:
            out.append(line)
            continue
        if info["kind"] == "vmess":
            obj = info["obj"]
            if obj.get("add") != SERVER:
                obj["add"] = SERVER
                ch = True
            if "port" in obj and port_val(obj.get("port")) != PORT:
                obj["port"] = PORT if isinstance(obj.get("port"), int) else str(PORT)
                ch = True
            if isinstance(obj.get("sni"), str) and obj.get("sni") and obj["sni"] != SNI:
                obj["sni"] = SNI
                ch = True
            if isinstance(obj.get("host"), str) and obj["host"] in follow \
                    and obj["host"] != SERVER:
                obj["host"] = SERVER
                ch = True
            enc = base64.b64encode(
                json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
            ).decode("ascii")
            out.append("vmess://" + enc + info["frag"] + nl)
            continue
        host, port = split_hostport(info["hostport"])
        hp_new = _hostport_str(SERVER, PORT, port is not None)
        parts = []
        for part in (info["query"] or "").split("&"):
            k, sep, v = part.partition("=")
            kl = k.lower()
            if kl in ("sni", "peer", "servername", "server_name"):
                if v != SNI:
                    v = SNI
            elif kl == "host":
                if v in follow and v != SERVER:
                    v = SERVER
            parts.append(k + sep + v)
        query_new = "&".join(parts)
        qstr = ("?" + query_new) if info["qsep"] else ""
        newline = "%s://%s%s%s%s%s" % (info["scheme"], info["userinfo"], hp_new,
                                       qstr, info["frag"], nl)
        if newline != line:
            ch = True
        out.append(newline)
    return "".join(out), ch


# ------------------------------------------------------------------ 改写：JSON
def patch_share_meta(text, follow, tag=None):
    doc = json.loads(text)
    if not isinstance(doc, dict):
        return None, False
    ch = False
    if doc.get("host") != SERVER:
        doc["host"] = SERVER
        ch = True
    if port_val(doc.get("port")) != PORT:
        doc["port"] = PORT
        ch = True
    if doc.get("sni") != SNI:
        doc["sni"] = SNI
        ch = True
    # host_header 只在"跟着旧端点走"时改；故意写成别的域名的 Host 头不动。
    v = doc.get("host_header")
    if isinstance(v, str) and v in follow and v != SERVER:
        doc["host_header"] = SERVER
        ch = True
    for k in ("dl_sni", "dl_port", "dl_address", "dl_host"):
        if k in doc:
            NOTES.append("%s 字段（上下行分离的下行腿）按设计保持不变" % k)
    return json.dumps(doc, ensure_ascii=False, indent=indent_of(text, 2)) + "\n", ch


def patch_client_json_xray(text, follow, tag=None):
    doc = json.loads(text)
    ch = False
    obs = doc.get("outbounds") if isinstance(doc, dict) else None
    if not isinstance(obs, list):
        obs = [doc] if isinstance(doc, dict) else []
    for ob in obs:
        if not isinstance(ob, dict):
            continue
        st = ob.get("settings")
        if isinstance(st, dict):
            for key in ("vnext", "servers"):
                for v in st.get(key) or []:
                    if not isinstance(v, dict):
                        continue
                    if v.get("address") != SERVER:
                        v["address"] = SERVER
                        ch = True
                    if "port" in v and port_val(v.get("port")) != PORT:
                        v["port"] = PORT
                        ch = True
        ss = ob.get("streamSettings")
        if isinstance(ss, dict):
            tl = ss.get("tlsSettings")
            if isinstance(tl, dict) and "serverName" in tl and tl.get("serverName") != SNI:
                tl["serverName"] = SNI
                ch = True
            for nkey in ("wsSettings", "httpSettings", "xhttpSettings", "h2Settings"):
                blk = ss.get(nkey)
                if not isinstance(blk, dict):
                    continue
                if isinstance(blk.get("host"), str) and blk["host"] in follow \
                        and blk["host"] != SERVER:
                    blk["host"] = SERVER
                    ch = True
                hd = blk.get("headers")
                if isinstance(hd, dict):
                    for hk in list(hd):
                        if str(hk).lower() == "host" and isinstance(hd[hk], str) \
                                and hd[hk] in follow and hd[hk] != SERVER:
                            hd[hk] = SERVER
                            ch = True
    # realitySettings 一个字都不碰：那里的 serverName 是伪装站握手目标。
    return json.dumps(doc, ensure_ascii=False, indent=indent_of(text)) + "\n", ch


def patch_client_json_sb(text, follow, tag=None):
    doc = json.loads(text)
    ch = False
    obs = doc.get("outbounds") if isinstance(doc, dict) else None
    for ob in obs or []:
        if not isinstance(ob, dict):
            continue
        if tag is not None and str(ob.get("tag") or "") != tag:
            continue
        if isinstance(ob.get("server"), str) and ob["server"] != SERVER:
            ob["server"] = SERVER
            ch = True
        if "server_port" in ob and port_val(ob.get("server_port")) != PORT:
            ob["server_port"] = PORT
            ch = True
        tls = ob.get("tls")
        if isinstance(tls, dict):
            if isinstance(tls.get("server_name"), str) and tls["server_name"] != SNI:
                tls["server_name"] = SNI
                ch = True
            # reality 已在节点层拒掉；这里再兜一层，绝不动 handshake。
        tr = ob.get("transport")
        if isinstance(tr, dict):
            hd = tr.get("headers")
            if isinstance(hd, dict):
                for hk in list(hd):
                    if str(hk).lower() == "host" and isinstance(hd[hk], str) \
                            and hd[hk] in follow and hd[hk] != SERVER:
                        hd[hk] = SERVER
                        ch = True
            if isinstance(tr.get("host"), str) and tr["host"] in follow \
                    and tr["host"] != SERVER:
                tr["host"] = SERVER
                ch = True
    return json.dumps(doc, ensure_ascii=False, indent=indent_of(text)) + "\n", ch


# ------------------------------------------------------------------ 改写：YAML
def _patch_yaml_lines(lines, follow, i0=None):
    ch = False
    for i, line in enumerate(lines):
        if i0 is not None and i < i0:
            continue
        raw = line.rstrip("\r\n")
        m = Y_SERVER.match(raw)
        if m:
            val, q = _unquote(m.group(3))
            if val != SERVER:
                lines[i] = "%s%s: %s%s%s\n" % (m.group(1), m.group(2), q, SERVER, q)
                ch = True
            continue
        m = Y_PORT.match(raw)
        if m:
            if int(m.group(2)) != PORT:
                lines[i] = "%sport: %d\n" % (m.group(1), PORT)
                ch = True
            continue
        m = Y_SNI.match(raw)
        if m:
            val, q = _unquote(m.group(3))
            if val != SNI:
                lines[i] = "%s%s: %s%s%s\n" % (m.group(1), m.group(2), q, SNI, q)
                ch = True
            continue
        m = Y_HOST.match(raw)
        if m:
            val, q = _unquote(m.group(3))
            if val in follow and val != SERVER:
                lines[i] = "%s%s: %s%s%s\n" % (m.group(1), m.group(2), q, SERVER, q)
                ch = True
    return ch


def patch_client_yaml(text, follow, tag=None):
    """单节点 mihomo YAML：整个文件只有自己一个 proxy，直接全量改。"""
    if tag is None:
        lines = text.splitlines(keepends=True)
        ch = _patch_yaml_lines(lines, follow)
        return "".join(lines), ch
    # 合并 YAML：只改 name 里含 tag 的那个 proxy 块
    lines = text.splitlines(keepends=True)
    ch = False
    name_re = re.compile(r"^(\s*)-\s+name:\s*(.+?)\s*$")
    plain_name_re = re.compile(r"^(\s*)name:\s*(.+?)\s*$")
    inblk = False
    base_indent = None
    i = 0
    while i < len(lines):
        raw = lines[i].rstrip("\r\n")
        m = name_re.match(raw) or plain_name_re.match(raw)
        if m:
            base_indent = len(m.group(1))
            inblk = tag in m.group(2)
            i += 1
            continue
        if not inblk:
            i += 1
            continue
        if raw.strip():
            lead = len(raw) - len(raw.lstrip())
            if base_indent is not None and lead <= base_indent \
                    and not raw.lstrip().startswith("-"):
                inblk = False
                i += 1
                continue
        sub = [lines[i]]
        if _patch_yaml_lines(sub, follow):
            lines[i] = sub[0]
            ch = True
        i += 1
    return "".join(lines), ch


PATCHERS = {
    "share_meta": patch_share_meta,
    "client_json": None,        # 按内核在下面钉死（xray 形态 / sing-box 形态）
    "client_yaml": patch_client_yaml,
    "link": patch_link,
    "agg_json": patch_client_json_sb,
    "agg_yaml": patch_client_yaml,
    "agg_link": patch_link,
}
PATCHERS["client_json"] = patch_client_json_xray if KERNEL == "xray" else patch_client_json_sb

CATEGORY = {
    "share_meta": "share_meta",
    "client_json": "client_config",
    "client_yaml": "client_config",
    "agg_json": "client_config",
    "agg_yaml": "client_config",
    "link": "share_link",
    "agg_link": "share_link",
}
CAT_ORDER = ["client_config", "share_link", "share_meta"]


# ------------------------------------------------------------------ 备份 / 写盘
def backup(path):
    bak = "%s.bak-%s" % (path, TS)
    if not os.path.exists(bak):
        shutil.copy2(path, bak)
    return bak


def write(path, text):
    tmp = "%s.setep.tmp" % path
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(text)
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, path)


def restore(path, bak):
    try:
        shutil.copy2(bak, path)
        return True
    except OSError:
        return False


# ================================================================== 主流程
def main():
    global PORT
    frag = fragment_path(NAME)
    if not frag:
        names = list_nodes()
        done("not_found",
             "找不到节点 %s（%s 下没有同名片段）" % (NAME, CONF),
             {"kernel": KERNEL, "name": NAME, "searched": os.path.abspath(CONF),
              "available": names[:200], "available_count": len(names)})

    info = fragment_info(frag, NAME)          # 可能直接 done(unsupported/internal)
    protocol = info.get("protocol") or ""
    cfg = os.path.abspath(frag)

    arts = artifacts(NAME)
    if not arts:
        done("unsupported",
             "节点 %s 没有可回写的客户端产物（%s 下没有它的分享链接 / 客户端配置 / 分享元数据）"
             % (NAME, OUT),
             {"kernel": KERNEL, "node": NAME, "config": cfg, "protocol": protocol,
              "reason": "这个节点没有可回写的客户端产物"})

    # ---- ① 全部读进来；读不了就一个字节都不写
    texts = {}
    for kind, path, tag in arts:
        try:
            texts[path] = read(path)
        except OSError as e:
            done("internal", "客户端产物读不出来: %s" % e,
                 {"kernel": KERNEL, "node": NAME, "file": os.path.abspath(path)})

    # ---- ② 嗅旧端点（只信单节点产物；聚合文件里别的节点不能当成本节点的旧值）
    for kind, path, tag in arts:
        if kind.startswith("agg_"):
            continue
        h, p, s = sniff(kind, texts[path])
        if OLD["host"] is None and h:
            OLD["host"] = h
        if OLD["port"] is None and p:
            OLD["port"] = p
        if OLD["sni"] is None and s:
            OLD["sni"] = s
    if WANT_PORT == 0:
        PORT = OLD["port"] or 443
    if not OLD["host"] and OLD["port"] is None:
        done("unsupported",
             "节点 %s 的客户端产物里没有任何可回写的地址字段（server/port/sni）" % NAME,
             {"kernel": KERNEL, "node": NAME, "config": cfg, "protocol": protocol,
              "reason": "这个节点没有可回写的客户端产物"})
    FOLLOW.update(x for x in (OLD["host"], OLD["sni"], SERVER) if x)

    # ---- ③ 演练：解析不了的产品直接报 INTERNAL，不动任何文件
    planned = []
    for kind, path, tag in arts:
        fn = PATCHERS[kind]
        try:
            new, ch = fn(texts[path], FOLLOW, tag)
        except Exception as e:                 # noqa: BLE001
            done("internal", "客户端产物格式异常，拒绝改写: %s (%s)"
                 % (os.path.basename(path), e),
                 {"kernel": KERNEL, "node": NAME, "file": os.path.abspath(path)})
        if new is None:
            done("internal", "客户端产物格式异常，拒绝改写: %s" % os.path.basename(path),
                 {"kernel": KERNEL, "node": NAME, "file": os.path.abspath(path)})
        if ch:
            planned.append((kind, path, tag, new))

    if not planned:
        done("ok", "endpoint already set", {
            "kernel": KERNEL, "node": NAME, "server": SERVER, "sni": SNI,
            "port": PORT, "changed": False, "updated": [], "files": [],
            "backups": [], "config": cfg, "protocol": protocol,
            "notes": NOTES[:8] + ["新值与产物里的旧值一致，未写任何文件"],
        })

    # ---- ④ 备份 + 写 + 读回校验（失败整体还原）
    written = []
    for kind, path, tag, new in planned:
        try:
            bak = backup(path)
            write(path, new)
        except OSError as e:
            for p2, b2 in written:
                restore(p2, b2)
            done("internal", "写盘失败，已还原: %s (%s)" % (os.path.basename(path), e),
                 {"kernel": KERNEL, "node": NAME, "file": os.path.abspath(path)})
        written.append((path, bak))

    bad = []
    for kind, path, tag, _ in planned:
        try:
            cur = read(path)
            new2, ch2 = PATCHERS[kind](cur, FOLLOW, tag)
        except Exception as e:                 # noqa: BLE001
            bad.append("%s: 读回失败 %s" % (os.path.basename(path), e))
            continue
        if ch2:
            bad.append("%s: 读回后仍与目标值不一致" % os.path.basename(path))
            continue
        h, p, s = sniff(kind, cur, tag)
        if h != SERVER:
            bad.append("%s: 读回的 server=%r（期望 %r）" % (os.path.basename(path), h, SERVER))
        elif p is None and PORT != 443:
            bad.append("%s: 读不回端口（期望 %d）" % (os.path.basename(path), PORT))
        elif p is not None and p != PORT:
            bad.append("%s: 读回的 port=%r（期望 %d）" % (os.path.basename(path), p, PORT))
        elif s is not None and s != SNI:
            bad.append("%s: 读回的 sni=%r（期望 %r）" % (os.path.basename(path), s, SNI))
    if bad:
        for path, bak in written:
            restore(path, bak)
        done("internal", "读回校验失败，已按备份还原: " + "；".join(bad[:3]),
             {"kernel": KERNEL, "node": NAME, "errors": bad[:10],
              "restored": [os.path.abspath(p) for p, _ in written]})

    cats = []
    for c in CAT_ORDER:
        if any(CATEGORY[k] == c for k, _, _, _ in planned):
            cats.append(c)
    done("ok", "endpoint updated", {
        "kernel": KERNEL, "node": NAME, "server": SERVER, "sni": SNI,
        "port": PORT, "changed": True, "updated": cats,
        "files": [os.path.abspath(p) for _, p, _, _ in planned],
        "backups": [b for _, b in written],
        "config": cfg, "protocol": protocol, "notes": NOTES[:8],
    })


if __name__ == "__main__":
    main()
PY
)
  case "$st" in
    ok)          emit "$data" "${msg:-endpoint updated}" ;;
    unsupported) _json_fail UNSUPPORTED "$msg" "$data" 3 ;;
    not_found)   _json_fail NOT_FOUND "$msg" "$data" 4 ;;
    invalid)     _json_fail INVALID_ARGUMENT "$msg" "$data" 2 ;;
    *)           _json_fail INTERNAL "${msg:-回写失败}" "${data:-null}" 1 ;;
  esac
  return 0
}

cmd_service() {
  local op="${1:-status}"
  local role; role="$(detect_role)"
  local unit
  case "$role" in
    client) unit="sb-client.service" ;;
    server) unit="sing-box.service" ;;
    *) _json_fail UNSUPPORTED "无法判定角色" "null" 3 ;;
  esac
  if [[ "$op" == "status" ]]; then
    emit "$(python3 - "$unit" <<'PY'
import json, subprocess, sys
u = sys.argv[1]
def q(a):
    try: return subprocess.run(a, capture_output=True, text=True, timeout=8).stdout.strip()
    except Exception: return "unknown"
print(json.dumps({"unit": u, "active": q(["systemctl","is-active",u]),
                  "enabled": q(["systemctl","is-enabled",u])}))
PY
)" "ok"
    return 0
  fi
  case "$op" in start|stop|restart) ;; *) _json_fail INVALID_ARGUMENT "未知操作: $op" "null" 2 ;; esac
  local rc=0
  systemctl "$op" "$unit" >/dev/null 2>&1 || rc=$?
  if [[ $rc -ne 0 ]]; then _json_fail INTERNAL "systemctl $op $unit 失败" "{\"unit\":\"$unit\"}" 1; fi
  emit "$(python3 - "$unit" "$op" <<'PY'
import json, sys
print(json.dumps({"unit": sys.argv[1], "action": sys.argv[2], "done": True}))
PY
)" "ok"
}

# ------------------------------------------------------------------ 自定义建节点: 字段表/参数层
# 契约: handoff/design-2026-12-09/NODE-SCHEMA-CONTRACT.md §1、§2
#
# 试点范围 = 内核**已经有守卫**的 SB_ARG_* 参数层（lib.sh 的 sb_arg 守卫 +
# vless.sh 的 ask_cert 非交互分支）。字段名 = lower(SB_ARG_<NAME>)，因此
#     params 键  ──(转大写)──►  SB_ARG_<NAME>
# 只有这一条映射规则，没有第二张表可以漂移：schema 的 fields[] 与
# create --params 接受的键由同一份元数据生成（见 _node_py），
# handoff/kernel-adapters/sing-box-node-schema-selftest.sh 会逐项实测。
#
# **不**写进 schema 的四个 SB_ARG_*（如实留白，不装作支持）：
#   FRAG_DELAY / MUX_MAXCONN / MUX_MINSTR / MUX_MAXSTR
# 它们是"已开启功能"的子旋钮（fragment=1 / mux=1 之后才被 sb_arg 读到），
# 自己没有独立守卫与校验，传非法值内核也不拒绝 —— 给它们开表单键等于承诺
# 一件内核没保证的事。自检脚本把这份排除清单写死，内核将来增删 SB_ARG_*
# 会立刻报警（而不是悄悄多一个没人知道的参数）。

# 字段表/默认值只有一个真源: 下面的 _node_py 生成器(按协议各生成一份)。
# bash 侧不再手写第二份顺序表 —— create 用 `_node_py plan <proto>` 现读同一份数据:
#   order     = schema 的渲染顺序 = 发 SB_ARG_* 的顺序 = used_defaults 的顺序
#   defaults  = create 的非交互基线(与 schema 里每项的 default 逐字相同)
#   generated = 内核自己生成、永不回显的凭据名(如 uuid)
# 旧版这里写死的是 vless 形状的 SB_NODE_FIELD_ORDER + 一张 vless 字段表, 扩协议
# 必然漏改(而且会长出"shadowsocks 也有 cert 字段"这种谎), 所以整张表交给
# python 按协议生成, bash 只消费。tools/check_node_create.py 会做静态对照:
# fields[].name 必须逐个等于协议模块里真实存在的 sb_arg 守卫。

_node_conf_dir() {  # $1=proto -> 协议模块所在目录: 部署布局 conf/ 优先, 源码布局 src/conf/ 兜底
  local p="${1:-vless}"
  [[ -f "$ROOT/conf/$p.sh" && -f "$ROOT/conf/lib.sh" ]] && { printf '%s' "$ROOT/conf"; return 0; }
  [[ -f "$ROOT/src/conf/$p.sh" && -f "$ROOT/src/conf/lib.sh" ]] && { printf '%s' "$ROOT/src/conf"; return 0; }
  return 1
}

_node_kernel_version() {
  local b
  if b="$(bin_path)"; then "$b" version 2>/dev/null | head -1; else printf 'unknown'; fi
}

# 元数据/校验的唯一生成器。枚举与默认值**全部现读内核真源**，不手抄：
#   transport     ← lib.sh 的 SB_TRANSPORT_HTTP + sb_ask_transport 的裸 TCP 支
#   utls_fp       ← lib.sh 的 SB_UTLS_FINGERPRINTS / SB_DEFAULT_UTLS_FP
#   cert          ← 该协议模块 ask_cert 里 case ... in 的 reality/self/real 分支
#   access_mode   ← lib.sh ask_access_mode 里 case "$_am" 的各支
#   flow          ← lib.sh sb_ask_flow 里 case "$f" 的各支（"开"那一支在前）
#   congestion    ← tuic.sh add_config 里 case "$congestion" 的各支
#   method        ← shadowsocks.sh 里 method= 的赋值（SS2022 三件套）
#   listen_addr   ← lib.sh 的 SB_LISTEN_DEFAULT
#   presets       ← lib.sh 的 SB_PRESETS 表（按 proto 过滤）
# 真源一旦变形（数组/分支找不到）直接失败，绝不静默产出一张过期的表。
_node_py() { # $1=mode(schema|parse|plan) $2=proto [其余按模式]; 见 python 里的 argv 约定
  local mode="$1"; shift
  local dir; dir="$(_node_conf_dir "${1:-vless}")" || return 1
  local kv; kv="$(_node_kernel_version)"
  python3 - "$mode" "$dir" "$ROOT" "$kv" "${CREATE_PROTOS[*]}" "$PROJECT" "$SCHEMA" "$@" <<'PY'
import base64, json, os, re, sys

mode, confdir, root, kver, protos_s, project, schema_v = sys.argv[1:8]
extras = sys.argv[8:]
PROTOS = [p for p in protos_s.split() if p]
_raw = (extras[0] if extras else "").strip().lower()
# proto 初值只用于"读哪个模块的真源": 空 = 用清单首项(vless)兜底; 非空但不在清单里,
# 保留原值, 由 schema/plan/parse 各自报 UNSUPPORTED(3)(不能悄悄换成 vless)。
proto = _raw if _raw else (PROTOS[0] if PROTOS else "vless")


def die(msg):
    line = (str(msg).strip().splitlines() or ["unknown"])[0]
    sys.stderr.write(line + "\n")
    raise SystemExit(1)


def rd(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            return fh.read()
    except OSError:
        die("读不到内核真源: %s" % path)


LIBP = os.path.join(confdir, "lib.sh")
MODP = os.path.join(confdir, proto + ".sh")
LIB = rd(LIBP)


def emit_error(code, msg, data, rc):
    """错误行: code \t message \t data_json; 由 kctl.sh 交回 _json_fail 统一封装信封。"""
    sys.stdout.write("%s\t%s\t%s\n" % (
        code, msg.replace("\t", " ").replace("\n", " "), json.dumps(data, ensure_ascii=False)))
    raise SystemExit(rc)


_MOD = None
_MODP = None


def mod():
    """协议模块按需读: proto 不在白名单时应报 UNSUPPORTED, 而不是"读不到文件"。"""
    global _MOD, _MODP
    if _MODP != MODP or _MOD is None:
        _MOD = rd(MODP)
        _MODP = MODP
    return _MOD


def rel(path):
    try:
        return os.path.relpath(path, root)
    except Exception:
        return path


def func_body(name, src):
    m = re.search(r"^%s\(\)\s*\{" % re.escape(name), src, re.M)
    if not m:
        die("内核真源里找不到函数 %s()（问答流程变了, schema 需同步）" % name)
    rest = src[m.end():]
    end = re.search(r"^\}", rest, re.M)
    if not end:
        die("函数 %s() 没有闭合, 无法解析" % name)
    return rest[:end.start()]


def array(name, src):
    m = re.search(r"^%s=\(([^)]*)\)" % re.escape(name), src, re.M)
    if not m:
        die("内核真源里找不到数组 %s=（枚举必须从真源生成）" % name)
    vals = m.group(1).split()
    if not vals:
        die("内核真源数组 %s 为空" % name)
    return vals


def const(name, src):
    m = re.search(r'^%s="([^"]*)"' % re.escape(name), src, re.M)
    if not m:
        die("内核真源里找不到常量 %s=" % name)
    return m.group(1)


def env_number(name, src):
    """读 lib.sh 里形如 NAME="${NAME:-60}" 的数值默认（标量默认值的真源）。"""
    m = re.search(r'^%s="\$\{%s:-([0-9]+)\}"' % (re.escape(name), re.escape(name)),
                  src, re.M)
    if not m:
        die("内核真源里找不到 %s 的数值默认（形如 NAME=\"${NAME:-N}\"）" % name)
    return int(m.group(1))


def case_tokens(body, head):
    """case <head> in 的各分支取值（跳过 * / ? 兜底支）。"""
    m = re.search(r'case %s in\s*\n(.*?)\n\s*esac' % re.escape(head), body, re.S)
    if not m:
        die("函数里找不到 case %s in（真源变了）" % head)
    out = []
    for line in m.group(1).splitlines():
        mm = re.match(r"""^\s*([A-Za-z0-9_*?|.\"' -]+?)\)""", line)
        if not mm:
            continue
        pat = mm.group(1).strip()
        if pat in ("*", "?"):
            continue
        for tok in pat.split("|"):
            tok = tok.strip().strip('"')
            if not tok or tok in ("*", "?"):
                continue
            if tok not in out:
                out.append(tok)
    if not out:
        die("case %s in 里解析不出任何取值" % head)
    return out


def flow_values(body):
    """sb_ask_flow 的 case "$f" 各支: 先"开"支(写 FLOW=$SB_FLOW_DEFAULT), 后"关"支。"""
    m = re.search(r'case "\$f" in\s*\n(.*?)\n\s*esac', body, re.S)
    if not m:
        die('sb_ask_flow 里找不到 case "$f" in')
    on, off = [], []
    for line in m.group(1).splitlines():
        mm = re.match(r"""^\s*([A-Za-z0-9_|" -]+?)\)\s*(.*)$""", line)
        if not mm:
            continue
        pat, rest = mm.group(1).strip(), mm.group(2)
        if pat in ("*", "?"):
            continue
        first = pat.split("|")[0].strip().strip('"')
        if not first:
            continue
        if "SB_FLOW_DEFAULT" in rest:
            on.append(first)
        elif "return 0" in rest:
            off.append(first)
    vals = on + off
    if len(vals) < 2:
        die('sb_ask_flow 的 case 分支解析失败（开/关两支没找全）')
    return vals


# ---------------- 协议能力表: 每个协议允许哪些字段 ----------------
# 这张表是"能力表"的唯一真源: schema.fields[]、create 发哪些 SB_ARG_*、
# used_defaults 全从它生成。加一个协议 = 在模块里加 sb_arg 守卫 + 在这里加一行;
# 两处不同步会被 tools/check_node_create.py 的静态对照当场抓住。
SPECS = {
    "vless": dict(label="VLESS", cert=True, cert_default="reality", access=True,
                  transport=True, flow=True, mux=True, fragment=True, ech=True,
                  utls=True, generated=["uuid"]),
    "vmess": dict(label="VMess", cert=True, cert_default="none", access=True,
                  transport=True, flow=False, mux=True, fragment=True, ech=True,
                  utls=True, generated=["uuid"]),
    "trojan": dict(label="Trojan", cert=True, cert_default="reality", access=True,
                   transport=True, flow=False, mux=True, fragment=True, ech=True,
                   utls=True, generated=["password"]),
    "shadowsocks": dict(label="Shadowsocks-2022", cert=False, access=False,
                        transport=False, flow=False, mux=True, fragment=False,
                        ech=False, utls=False, generated=[]),
    "hysteria2": dict(label="Hysteria2", cert=True, cert_default="self", access=False,
                      transport=False, flow=False, mux=False, fragment=False,
                      ech=True, utls=False, generated=["password"],
                      extra=["up_mbps", "down_mbps", "obfs", "obfs_password", "hop",
                             "masquerade_type", "masquerade_url", "masquerade_dir",
                             "masquerade_content", "masquerade_status"]),
    "tuic": dict(label="TUIC v5", cert=True, cert_default="self", access=False,
                 transport=False, flow=False, mux=False, fragment=False, ech=True,
                 utls=False, generated=["uuid", "password"], extra=["congestion"]),
    "anytls": dict(label="AnyTLS", cert=True, cert_default="self", access=False,
                   transport=False, flow=False, mux=False, fragment=False, ech=True,
                   utls=True, generated=["password"],
                   extra=["padding", "idle_check", "idle_timeout", "min_idle"]),
    # 以下 4 个协议与 reality 原先是"终端专用": 协议模块一直存在, 但没有
    # SB_ARG_* 非交互入口 / schema。本轮补齐后它们与上面 6 个共用同一份
    # SB_PRESETS + 协议模块提问层 (见各模块的 sb_arg 守卫)。
    "shadowtls": dict(label="ShadowTLS v3", cert=False, cert_default=None, access=False,
                      transport=False, flow=False, mux=False, fragment=False,
                      ech=False, utls=True, generated=["password"]),
    "naive": dict(label="NaiveProxy", cert=True, cert_default="self", access=False,
                  transport=False, flow=False, mux=False, fragment=False,
                  ech=False, utls=False, generated=["username", "password"]),
    "snell": dict(label="Snell", cert=False, cert_default=None, access=False,
                  transport=False, flow=False, mux=False, fragment=False,
                  ech=False, utls=False, generated=["psk"]),
    "reality": dict(label="Reality (VLESS)", cert=False, cert_default=None, access=False,
                    transport=False, flow=False, mux=False, fragment=False,
                    ech=False, utls=True, generated=["uuid", "reality_keypair"]),
}
if set(SPECS) != set(PROTOS):
    die("协议清单与 SPECS 不一致: CREATE_PROTOS=%s / SPECS=%s"
        % (" ".join(PROTOS), " ".join(sorted(SPECS))))

# ---------------- 真源解析 ----------------
TR_HTTP = array("SB_TRANSPORT_HTTP", LIB)
TR_BODY = func_body("sb_ask_transport", LIB)
if "tcp" not in TR_BODY:
    die("sb_ask_transport 里已经没有裸 TCP 分支（schema 的 transport=tcp 会撒谎）")
TR_VALUES = ["tcp"] + [v for v in TR_HTTP if v != "tcp"]
UTLS_VALUES = array("SB_UTLS_FINGERPRINTS", LIB)
UTLS_DEFAULT = const("SB_DEFAULT_UTLS_FP", LIB)
if UTLS_DEFAULT not in UTLS_VALUES:
    die("SB_DEFAULT_UTLS_FP=%s 不在 SB_UTLS_FINGERPRINTS 里" % UTLS_DEFAULT)
LISTEN_DEFAULT = const("SB_LISTEN_DEFAULT", LIB)
HY2_UP_DEFAULT = env_number("SB_HY2_UP_MBPS", LIB)
HY2_DOWN_DEFAULT = env_number("SB_HY2_DOWN_MBPS", LIB)
FLOW_APPLIED = const("SB_FLOW_DEFAULT", LIB)
ACCESS_VALUES = case_tokens(func_body("ask_access_mode", LIB), '"$_am"')
FLOW_VALUES = flow_values(func_body("sb_ask_flow", LIB))

CERT_KNOWN = ("reality", "self", "real")


def cert_values():
    """该协议 ask_cert 里真正接受的证书档位 —— 从模块的 case 分支现读。"""
    body = func_body("ask_cert", mod())
    out = []
    for tok in re.findall(r"(?m)^\s*(reality|self|real|none)\s*\)", body):
        if tok not in out:
            out.append(tok)
    if not out:
        die("%s.sh 的 ask_cert 里找不到 reality/self/real/none 分支（证书枚举必须从真源生成）"
            % proto)
    return out


def method_values():
    """shadowsocks.sh 里 method= 的赋值（SS2022 三件套, 内核不存在的算法不许出现）。"""
    out = []
    for tok in re.findall(r'method="(2022-blake3-[a-z0-9-]+)"', mod()):
        if tok not in out:
            out.append(tok)
    if not out:
        die("shadowsocks.sh 里找不到 method= 赋值（方法枚举必须从真源生成）")
    return out


def congestion_values():
    """tuic.sh add_config 里 case "$congestion" 的各支, 归一化 new-reno → new_reno。"""
    toks = case_tokens(func_body("add_config", mod()), '"$congestion"')
    out = []
    for t in toks:
        t = "new_reno" if t == "new-reno" else t
        if t not in out:
            out.append(t)
    if not out:
        die("tuic.sh 里找不到 home 拥塞控制枚举")
    return out


def refresh():
    """按**当前** proto 重算协议相关的枚举/默认值。"""
    global SP, CERT_VALUES, METHOD_VALUES, CONG_VALUES, MODP, _MOD, _MODP
    SP = SPECS[proto]
    MODP = os.path.join(confdir, proto + ".sh")
    _MOD = None
    _MODP = None
    CERT_VALUES = cert_values() if SP["cert"] else []
    if SP["cert"] and SP["cert_default"] not in CERT_VALUES:
        die("默认证书档 %s 不在 %s.sh 的 ask_cert 取值里" % (SP["cert_default"], proto))
    METHOD_VALUES = method_values() if proto == "shadowsocks" else []
    CONG_VALUES = congestion_values() if proto == "tuic" else []


def set_proto(p):
    global proto
    proto = p
    refresh()


def prepare(p):
    """按最终协议准备字段表: create/schema/plan/parse 都必须先过它。

    preset 的 values 也在这里从 presets 现生成 —— 不另写一份 id 列表。
    `none` 放在第一项且 default=none，Web 端做下拉时默认落在"不用预置"，
    不会把 presets[0]（可能要求真证书）误当默认档。
    """
    global FIELDS, NAMES, PRESETS
    set_proto(p)
    FIELDS = build_fields()
    NAMES = [f["name"] for f in FIELDS]
    PRESETS = build_presets(set(NAMES))
    preset_values = ["none"] + [it["id"] for it in PRESETS]
    for _f in FIELDS:
        if _f["name"] == "preset":
            _f["values"] = preset_values
    return FIELDS


FIELDS = []
NAMES = []
PRESETS = []


def preset_rows():
    m = re.search(r"^SB_PRESETS=\(\n(.*?)^\)", LIB, re.S | re.M)
    if not m:
        die("lib.sh 里找不到 SB_PRESETS 表")
    rows = []
    for line in m.group(1).splitlines():
        s = line.strip()
        if not s.startswith('"'):
            continue
        s = s.split('"')[1] if s.count('"') >= 2 else s.strip('"')
        parts = s.split("|")
        if len(parts) < 9:
            continue
        rows.append(parts)
    return rows


# 预置表里的证书档是内核自己写的中文/英文词, 与 schema 的 cert 取值必须显式对齐;
# 对不上就直接失败 —— 内核新增一个证书档时不能让它悄悄漏过表单。
PRESET_CERT = {
    "reality": "reality",
    "真证书": "real",
    "real": "real",
    "自签": "self",
    "self": "self",
    "selfsign": "self",
}


def build_presets(names):
    out = []
    for parts in preset_rows():
        if parts[0] != proto:
            continue
        pid, label = parts[1], parts[2]
        tr, mux, flow, cert = parts[3], parts[4], parts[5], parts[6]
        desc, tag = parts[7], parts[8]
        extra = parts[9] if len(parts) > 9 else ""
        params = {}
        # 只映射该协议**真的有**的字段; "无" 是内核预置表里"该协议没这个维度"的占位符
        if tr and tr != "无" and "transport" in names:
            trv = "http" if tr == "h2" else tr
            if trv not in TR_VALUES:
                die("预置 %s 的传输 %r 不在内核传输白名单里" % (pid, tr))
            params["transport"] = trv
        if mux and mux != "无" and "mux" in names:
            params["mux"] = (mux != "off")
        if flow and flow != "无":
            if "flow" in names:
                fv = "vision" if "vision" in flow else flow
                if fv not in FLOW_VALUES:
                    die("预置 %s 的流控 %r 不在 flow 白名单里" % (pid, flow))
                params["flow"] = fv
            elif "padding" in names and "pad" in flow:
                # anytls 预置表的这一列放的是 padding 标记, 不是 flow
                params["padding"] = "explicit"
        if cert and cert != "无" and "cert" in names:
            if cert not in PRESET_CERT:
                die("预置 %s 的证书档 %r 没有映射（内核新增了证书档?）" % (pid, cert))
            cv = PRESET_CERT[cert]
            if cv in CERT_VALUES:
                params["cert"] = cv
        if extra:
            if "ech" in extra and "ech" in names:
                params["ech"] = True
            if "pad" in extra and "padding" in names:
                params["padding"] = "explicit"
            # hy2 的 h2-default/h2-ech 标签写着 Salamander，实际有没有开必须
            # 由同一个 extra 列决定（schema.presets 与内核解析器共用这一列）。
            if "obfs" in extra and "obfs" in names:
                params["obfs"] = True
        # CDN 预置 = 监听 0.0.0.0 供 Cloudflare 回源（内核的 access_mode=cdn）。
        # 必须放进 params: 前端预填、create 判断"预置覆盖了哪些字段"、回执校验
        # 都读这一份, 否则 create 会把基线的 access_mode=direct 一起发下去,
        # 把预置的 CDN 意图顶掉。
        if "CDN" in tag and "access_mode" in names:
            params["access_mode"] = "cdn"
        item = {"id": pid, "label": label, "params": params, "note": desc, "tag": tag}
        if params.get("cert") == "real":
            item["requires"] = ["cert_file", "key_file"]
        out.append(item)
    return out


# ---------------- 字段表（按协议各生成一份） ----------------
EXCLUDED = [
    {"name": "frag_delay",
     "reason": "只在前置 fragment=1 之后被 sb_arg FRAG_DELAY 读取的子旋钮, 无独立守卫"},
    {"name": "mux_maxconn",
     "reason": "只在 mux=1 之后被读的档位子参数, 无独立守卫/校验"},
    {"name": "mux_minstr",
     "reason": "只在 mux=1 之后被读的档位子参数, 无独立守卫/校验"},
    {"name": "mux_maxstr",
     "reason": "只在 mux=1 之后被读的档位子参数, 无独立守卫/校验"},
]


def build_fields():
    names = set()
    F = []

    def fld(name, label, typ, default, group, help, **kw):
        d = {"name": name, "label": label, "type": typ, "default": default,
             "required": False, "group": group, "help": help}
        d.update(kw)
        F.append(d)
        names.add(name)

    fld("port", "监听端口", "port", None, "basic",
        "留空=内核自挑一个空闲端口。写死时必须是本机未监听、也未被已有节点占用的端口，"
        "否则 CONFLICT(4)。范围 1024-65535（1-1023 是特权端口，内核自己也会拒）。",
        min=1024, max=65535)
    fld("server_name", "节点名前缀", "text", None, "basic",
        "服务器标识（等价简写 --prefix）。它**真的写进节点 tag**：实际 tag ="
        "<前缀>-<内核原名>（前缀按同一 slug 规则转成 ASCII）；分享链接 # 片段显示为"
        "「<前缀> <内核原名>」。留空=不加前缀（非交互建出来的 tag 就是内核原名）。"
        "只允许字母/数字/._-。不落盘 share-state，不会改掉面板/已有节点的机器名。")
    fld("server_addr", "对外地址", "text", "auto", "basic",
        "客户端产物里写哪个地址（等价简写 --server-addr）。auto=本机 IPv4、没有就查一次公网；"
        "也可以直接给 IPv4/IPv6 字面量。")
    if SP["access"]:
        fld("access_mode", "接入方式", "enum", "direct", "basic",
            "direct=监听对外地址；cdn=监听 0.0.0.0 供 Cloudflare 回源；cdn-nginx=监听 127.0.0.1 由 Nginx 转发。"
            "只有 ws/grpc/http/httpupgrade + 真证书才真能走 CDN，否则内核回落 direct 并告警"
            "（Reality 一律 direct：Cloudflare 在边缘就终止了 TLS）。",
            values=ACCESS_VALUES)
    if SP["cert"]:
        _cert_help = {
            "vless": "reality=Reality（无证书，密钥对/short_id 自动生成）；self=现场自签（客户端需 insecure/pin）；"
                     "real=复用已有真证书（必须同时给 cert_file/key_file）。",
            "trojan": "reality=Reality（无证书，密钥对/short_id 自动生成）；self=现场自签（客户端需 insecure/pin）；"
                      "real=复用已有真证书（必须同时给 cert_file/key_file）。Trojan 的 Reality 只在裸 TCP 下可用。",
            "hysteria2": "self=现场自签（客户端用 SPKI pin 校验）；real=复用已有真证书（必须同时给 cert_file/key_file）。"
                         "hysteria2 没有 Reality 选项。",
            "tuic": "self=现场自签（客户端 insecure）；real=复用已有真证书（必须同时给 cert_file/key_file）。"
                    "TUIC 没有 Reality 选项。",
            "anytls": "reality=AnyTLS+Reality（免证书，仅 sing-box 客户端可用，不产 mihomo YAML）；"
                      "self=现场自签（pin）；real=复用已有真证书（必须同时给 cert_file/key_file）。",
            "vmess": "none=不启用 TLS（裸 ws/grpc 等，只能直连）；reality=Reality（免证书）；"
                     "self=现场自签（客户端需 insecure/pin）；real=复用已有真证书（必须同时给 cert_file/key_file）。",
            "naive": "self=现场自签（200 天，客户端信任内嵌证书）；real=复用已有真证书"
                     "（必须同时给 cert_file/key_file）。NaiveProxy 没有无 TLS / Reality 选项。",
        }[proto]
        fld("cert", "证书模式", "enum", SP["cert_default"], "security", _cert_help,
            values=CERT_VALUES)
    if SP["cert"]:
        _dom_help = {
            "vless": "reality 时=握手目标站点（必须真实可解析，留空内核从域名池现取并回落 www.oracle.com 一类真实站点）；"
                     "self 时=自签 CN/SAN（留空随机域名）；real 时=覆盖从证书里解析出的 SNI。",
            "trojan": "reality 时=握手目标站点（必须真实可解析）；self 时=自签 CN/SAN（留空随机域名）；"
                      "real 时=覆盖从证书里解析出的 SNI。",
            "hysteria2": "self 时=自签证书的 CN/SAN（留空随机域名）；real 时=覆盖从证书里解析出的 SNI。",
            "tuic": "self 时=自签证书的 CN/SAN（留空随机域名）；real 时=覆盖从证书里解析出的 SNI。",
            "anytls": "reality 时=握手目标站点（必须真实可解析）；self 时=自签 CN/SAN（留空随机域名）；"
                      "real 时=覆盖从证书里解析出的 SNI。",
            "vmess": "reality 时=握手目标站点（必须真实可解析）；self 时=自签 CN/SAN（留空随机域名）；"
                     "real 时=覆盖从证书里解析出的 SNI；none 时忽略。",
            "naive": "self 时=自签证书的 CN/SAN（留空随机域名）；real 时=覆盖从证书里解析出的 SNI。",
        }[proto]
        fld("domain", "域名 / 证书名", "domain", None, "security", _dom_help)
    if SP["cert"]:
        fld("cert_file", "证书文件", "path", None, "cert",
            "cert=real 时必填，必须指向已存在的 .crt/.pem（适配层先查文件存在，避免把内核错误变成 INTERNAL）。",
            show_if={"cert": ["real"]}, required_if={"cert": ["real"]})
        fld("key_file", "私钥文件", "path", None, "cert",
            "cert=real 时必填，与 cert_file 成对。",
            show_if={"cert": ["real"]}, required_if={"cert": ["real"]})
    if SP["transport"]:
        fld("transport", "传输", "enum", "tcp", "transport",
            "tcp=裸 TCP（sing-box 里整个省略 transport 字段，不存在 \"tcp\" 类型）；"
            "ws/grpc/http/httpupgrade=HTTP 类传输。",
            values=TR_VALUES)
        fld("tr_path", "传输路径", "path", None, "transport",
            "ws/http/httpupgrade 的 path，必须以 / 开头。留空=内核随机生成 /<8 位 hex>。"
            "httpupgrade 是精确匹配，path 里不能带 ?ed=（会 404）。",
            show_if={"transport": ["ws", "http", "httpupgrade"]})
        fld("tr_svc", "gRPC service_name", "text", None, "transport",
            "grpc 的 service_name。留空=内核随机生成 grpc<6 位 hex> —— 每个节点必须不同，"
            "否则 CDN 片段里会出现重复 location，nginx 直接起不来。",
            show_if={"transport": ["grpc"]})
        fld("tr_host", "Host 头", "text", None, "transport",
            "HTTP 类传输的 Host（服务端用它做 Host 校验，客户端用它发 Host 头）。"
            "留空=取证书域名（Reality 时就是握手域名）。",
            show_if={"transport": ["ws", "grpc", "http", "httpupgrade"]})
    if proto == "shadowsocks":
        fld("method", "加密方法", "enum", None, "basic",
            "SS2022 只有内核真实支持的三种。留空=按 CPU 架构自动选（x86 用 aes-128-gcm，ARM 用 chacha20）。"
            "PSK 长度必须匹配: aes-128 需 16 字节 base64，其余需 32 字节。",
            values=METHOD_VALUES)
        fld("key", "预共享密钥 (PSK)", "text", None, "security",
            "base64 形式的 PSK。留空=内核按方法随机生成（16/32 字节）。给了 key 就必须同时给 method，"
            "否则长度无法校验（错长度会建出连不上的节点）。**密钥不回显**：回执里只报字段名。",
            secret=True)
    if proto == "hysteria2":
        fld("up_mbps", "上行速率提示 (Mbps)", "int", HY2_UP_DEFAULT, "advanced",
            "按**客户端视角**：客户端上传/服务端接收。hysteria2.sh 写服务端 down_mbps 时"
            "会自动对调（内核入站 up_mbps=服务端发送=客户端下载），客户端产物写回本值。"
            "这是链路速率提示不是限速，默认 %d，正整数 1-100000。" % HY2_UP_DEFAULT,
            min=1, max=100000, advanced=True)
        fld("down_mbps", "下行速率提示 (Mbps)", "int", HY2_DOWN_DEFAULT, "advanced",
            "按**客户端视角**：客户端下载/服务端发送。服务端 inbound 的 up_mbps 会写这个值"
            "（方向对调见 hysteria2.sh 注释），客户端产物写回本值。默认 %d，正整数 1-100000。"
            % HY2_DOWN_DEFAULT,
            min=1, max=100000, advanced=True)
        fld("obfs", "obfs 混淆 (salamander)", "bool", False, "advanced",
            "true=开启 salamander 混淆并写进服务端/客户端/分享链接。密码默认由内核随机生成；"
            "要固定密码给 obfs_password。false=不写 obfs 字段（旧版无条件吐空 obfs 参数会把"
            "mihomo 整个订阅打成 0 节点）。", advanced=True)
        fld("obfs_password", "obfs 密码", "text", None, "advanced",
            "obfs=salamander 的固定密码。留空=开启混淆时内核生成 24 位 hex。"
            "只允许 URL 安全字符 A-Za-z0-9._~-（1-128 字符）；给了密码即表示要开混淆，"
            "与 obfs=false 同时给会被拒绝。密码不回显（secret）。",
            secret=True, show_if={"obfs": [True]}, advanced=True)
        fld("hop", "端口跳跃范围", "text", None, "advanced",
            "服务端 iptables DNAT 把 UDP 起-止 重定向到真实监听端口，客户端写 server_ports。"
            "格式 起-止（如 30000-31000），端口 1-65535 且 起<=止。需要 root + iptables，"
            "装不上会拒绝创建（不会假成功）；留空=不开启。跳跃间隔固定 30s/最大 60s。"
            "删除节点时按 out/sb_meta-<tag>.json 记录的范围撤销 DNAT。")
        fld("masquerade_type", "伪装站类型 (masquerade)", "enum", "off", "advanced",
            "off=不写 masquerade（HTTP/3 探测得到 404，仍可用但更像代理）；"
            "proxy=反代一个真实站点（如 https://www.bing.com，注意第三方反代/带宽风险）；"
            "file=本地静态目录假站；string=返回固定文本。",
            values=["off", "proxy", "file", "string"], advanced=True)
        fld("masquerade_url", "伪装站 URL", "text", None, "advanced",
            "masquerade_type=proxy 时必填，http(s) URL；rewrite_host 固定写 true。",
            show_if={"masquerade_type": ["proxy"]}, advanced=True)
        fld("masquerade_dir", "伪装站静态目录", "path", None, "advanced",
            "masquerade_type=file 时必填，必须是已存在的目录。",
            show_if={"masquerade_type": ["file"]}, advanced=True)
        fld("masquerade_content", "伪装站文本", "text", None, "advanced",
            "masquerade_type=string 时必填，单行文本（由 jq 转义写入）。",
            show_if={"masquerade_type": ["string"]}, advanced=True)
        fld("masquerade_status", "伪装站状态码", "int", 200, "advanced",
            "masquerade_type=string 时的 HTTP 状态码（100-599），默认 200。",
            min=100, max=599, show_if={"masquerade_type": ["string"]}, advanced=True)
    if proto == "tuic":
        fld("congestion", "拥塞控制", "enum", "bbr", "advanced",
            "内核只认 bbr/cubic/new_reno 三个值（学术写法 new-reno 会在 initialize 阶段直接失败）。"
            "留空=内核默认 bbr。",
            values=CONG_VALUES, advanced=True)
    if proto == "anytls":
        fld("padding", "流量填充 (padding_scheme)", "text", None, "advanced",
            "default/none=不写该字段，交给内核自带方案；explicit=显式写入内核默认方案；"
            "其它值当作自定义方案正文（用字面 \\n 表示换行）。每行一条规则，如 stop=8 / 0=30-30。",
            advanced=True)
        fld("idle_check", "空闲会话检查间隔 (秒)", "int", None, "advanced",
            "客户端产物字段 idle_session_check_interval。留空/0 = 不写, 用 sing-box 默认 30s。",
            min=0, max=86400, advanced=True)
        fld("idle_timeout", "空闲会话超时 (秒)", "int", None, "advanced",
            "客户端产物字段 idle_session_timeout。留空/0 = 不写, 用 sing-box 默认 30s。",
            min=0, max=86400, advanced=True)
        fld("min_idle", "最少保留空闲会话数", "int", None, "advanced",
            "客户端产物字段 min_idle_session。留空/0 = 不写, 用 sing-box 默认 0。",
            min=0, max=86400, advanced=True)
    if proto == "snell":
        fld("version", "Snell 协议版本", "enum", "5", "basic",
            "服务端 version。5=默认（支持 obfs_mode: http；客户端产物 version=4，"
            "线上格式与 v4 相同）；6=需 PSK >= 12 字节（客户端 version=6，mihomo 需 >= 1.19.34）。",
            values=["5", "6"])
        fld("psk", "PSK 预共享密钥", "text", None, "security",
            "留空=内核随机生成 24 位；v6 要求 12-255 字节。**密钥不回显**。", secret=True)
        fld("obfs_mode", "obfs 混淆", "enum", "none", "advanced",
            "v5 专属：none / http（伪装成 HTTP 流量）。v6 忽略该字段。",
            values=["none", "http"], show_if={"version": ["5"]}, advanced=True)
        fld("obfs_host", "obfs Host 头", "text", "bing.com", "advanced",
            "v5 + obfs_mode=http 时客户端发送的 Host 头（服务端不校验）。",
            show_if={"version": ["5"], "obfs_mode": ["http"]}, advanced=True)
        fld("mode", "v6 流量整形 mode", "enum", "default", "advanced",
            "v6 专属：default / unshaped / unsafe-raw。v5 忽略该字段。",
            values=["default", "unshaped", "unsafe-raw"],
            show_if={"version": ["6"]}, advanced=True)
        fld("reuse", "客户端启用连接复用 (reuse)", "bool", False, "advanced",
            "true=客户端 outbound 写 reuse: true（仅影响客户端产物）。", advanced=True)
    if proto == "shadowtls":
        fld("domain", "伪装目标域名 (handshake)", "domain", None, "security",
            "ShadowTLS v3 的 handshake server / SNI。留空=内核从 domains.sh 随机取一个"
            "真实可解析站点（拉取失败回退 www.oracle.com）。")
    if proto == "reality":
        fld("dest", "Reality 握手目标 (dest)", "domain", None, "security",
            "Reality 的 handshake server / 客户端 SNI，必须是真实可解析的站点。"
            "留空=内核从 domains.sh 随机取一个（拉取失败回退 www.oracle.com）。")
        fld("dest_port", "Reality 握手端口", "int", 443, "security",
            "handshake server_port，默认 443，范围 1-65535。", min=1, max=65535)
        fld("transport", "Reality 传输", "enum", "vision", "transport",
            "vision=裸 TCP + XTLS Vision（默认，服务端 users[].flow=xtls-rprx-vision）；"
            "grpc=HTTP/2 gRPC；http=HTTP/2。",
            values=["vision", "grpc", "http"])
        fld("tr_svc", "gRPC service_name", "text", "grpcSvc", "transport",
            "transport=grpc 时的 service_name；其它传输忽略。",
            show_if={"transport": ["grpc"]})
    _listen_extra = ""
    if proto in ("hysteria2", "tuic"):
        _listen_extra = (" 该协议是 QUIC/UDP：落盘时会把 :: 展开成具体 IPv6 + 0.0.0.0"
                         "（避免回包源地址被路由表改写）；显式写 0.0.0.0 则只收 IPv4。")
    fld("listen_addr", "监听地址", "text", LISTEN_DEFAULT, "advanced",
        "服务端 bind 地址。默认 \"%s\"（IPv4+IPv6 双栈）；可以写 0.0.0.0（只收 IPv4）"
        "或 127.0.0.1（只听本机）。CDN 模式下实际值由 access_mode 决定，这里给了也会被覆盖。%s"
        % (LISTEN_DEFAULT, _listen_extra),
        advanced=True)
    if SP["flow"]:
        fld("flow", "流控 (XTLS Vision)", "enum", "vision", "advanced",
            "vision=落盘 flow=%s（Reality 的正路）；none=不开（留给 multiplex）。"
            "只在 cert=reality 且 transport=tcp 时真正生效，且与 mux 互斥（内核强制关 mux）。"
            % FLOW_APPLIED,
            values=FLOW_VALUES, advanced=True, show_if={"cert": ["reality"]})
    if SP["mux"]:
        fld("mux", "多路复用 (multiplex)", "bool", False, "advanced",
            "true=用内核默认档位（video: 2 连接/2 流起/单连接 16 流）开启。"
            "vless 下与 flow=vision 互斥（内核自动关闭）。", advanced=True)
    if SP["fragment"]:
        fld("fragment", "TLS 分片 (fragment)", "bool", False, "advanced",
            "true=切开 ClientHello 并插随机延时，抗按首包特征的 DPI。代价：每个 ClientHello 多 10~20ms，"
            "少数中间设备对分片 TLS 有 bug。只影响客户端产物；Reality/ECH 节点不需要。", advanced=True)
    if SP["ech"]:
        fld("ech", "ECH (加密 ClientHello)", "bool", False, "advanced",
            "true=真的开启 ECH：CDN 接入写客户端的 query_server_name（私钥在 Cloudflare）；"
            "直连（CAS 终结 TLS 的 anytls/hysteria2/tuic）现场生成 ECH 密钥对并写服务端 key_path。"
            "密钥生成失败时 create 直接失败，不会退回关闭。", advanced=True)
    if SP["utls"]:
        fld("utls_fp", "uTLS 指纹", "enum", UTLS_DEFAULT, "advanced",
            "客户端 ClientHello 指纹。白名单是内核逐个 sing-box check 实测通过的子集（%d 个）；"
            "不在表里的值适配层直接拒 —— 内核自己会静默回落 %s，机器调用方拿不到错就发现不了。"
            % (len(UTLS_VALUES), UTLS_DEFAULT),
            values=UTLS_VALUES, advanced=True)
    fld("preset", "预置方案", "enum", "none", "preset",
        "取 presets[].id（如 tcp-vision / grpc-video / ws-cdn / tuic-ech）。内核按"
        "「显式字段 > 预置 > 基线默认值」解析：预置只补你没显式给的维度，"
        "显式字段永远优先。none=不用预置（默认，且 values 里第一个就是 none）。"
        "可用值由 SB_PRESETS 现生成，与 presets[] 同源；需要真证书的预置（CDN 档）"
        "必须同时给 cert_file/key_file。",
        values=["none"], advanced=True)
    return F


def schema_data():
    return {
        "kernel": "sing-box",
        "proto": proto,
        "protocol_label": SP["label"],
        "fields": FIELDS,
        "presets": PRESETS,
        "params_only_keys": ["proto"],
        "generated": SP["generated"],
        "excluded_args": EXCLUDED,
        "meta": {
            "schema": int(schema_v),
            "kernel_version": kver,
            "source": {
                "params": "%s（sb_arg 守卫）+ %s 的 ask_cert 非交互分支" % (rel(LIBP), rel(MODP)),
                "protocol": rel(MODP),
                "presets": "%s 的 SB_PRESETS（按 proto 过滤）" % rel(LIBP),
            },
            "defaults": "create 的非交互基线（同一份生成器同时驱动 schema 与 create）；null = 内核自己决定",
            "enums": "transport/utls 取 lib.sh 数组, cert/access_mode/flow 取各自 case 分支, "
                     "method/congestion 取协议模块自身, 无手抄",
        },
    }


if mode == "schema":
    if proto not in PROTOS:
        emit_error("UNSUPPORTED",
                   "协议 %s 未实现自定义建站（内核参数层当前只有: %s）" % (proto, " ".join(PROTOS)),
                   {"field": "proto", "protocols": PROTOS}, 3)
    prepare(proto)
    print(json.dumps(schema_data(), ensure_ascii=False))
    raise SystemExit(0)

if mode == "plan":
    # create 消费的唯一一份元数据: 顺序 + 基线默认值 + 内核生成的凭据名 + 枚举
    if proto not in PROTOS:
        emit_error("UNSUPPORTED",
                   "协议 %s 尚未支持非交互创建（已支持: %s）" % (proto, " ".join(PROTOS)),
                   {"field": "proto", "protocols": PROTOS}, 3)
    prepare(proto)
    print(json.dumps({
        "proto": proto,
        "label": SP["label"],
        "order": NAMES,
        "defaults": {f["name"]: f["default"] for f in FIELDS},
        "secret": [f["name"] for f in FIELDS if f.get("secret")],
        "generated": SP["generated"],
        "cert_values": CERT_VALUES,
        "types": {f["name"]: f["type"] for f in FIELDS},
        # 与 schema.presets 同源（都走 build_presets ← lib.sh 的 SB_PRESETS）:
        # create 用它校验 --preset 的名字、并判断预置覆盖了哪些字段。
        "presets": PRESETS,
    }, ensure_ascii=False))
    raise SystemExit(0)

if mode == "parse":
    if len(extras) < 3:
        die("parse 模式需要 <proto-hint> <params-json> <out-tsv>")
    hint, raw, outfile = extras[0], extras[1], extras[2]
    hint = (hint or "").strip().lower()
    try:
        obj = json.loads(raw)
    except Exception as exc:
        emit_error("INVALID_ARGUMENT", "--params 不是合法 JSON: %s" % exc, {"field": None}, 2)
    if not isinstance(obj, dict):
        emit_error("INVALID_ARGUMENT",
                   "--params 必须是 JSON 对象（形如 {\"transport\":\"ws\",\"tr_path\":\"/pcc-x\"}）",
                   {"field": None}, 2)
    # proto 解析: --proto 旗标 > --params 里的 proto > 清单首项(vless)。
    # 必须先定协议, 再按"该协议的字段表"校验 —— 否则 vless 的字段表会把
    # shadowsocks 的 method 当成未知键。
    pobj = str(obj.get("proto") or "").strip().lower()
    proto = hint or pobj or (PROTOS[0] if PROTOS else "vless")
    if proto not in PROTOS:
        emit_error("UNSUPPORTED",
                   "协议 %s 尚未支持非交互创建（已支持: %s）" % (proto, " ".join(PROTOS)),
                   {"field": "proto", "protocols": PROTOS}, 3)
    # 切到最终协议并重算枚举/默认值(模块级只读了 hint 协议的真源)
    prepare(proto)
    by_name = {f["name"]: f for f in FIELDS}

    allowed = NAMES + ["proto"]
    unknown = [k for k in obj if k not in allowed]
    if unknown:
        emit_error("INVALID_ARGUMENT",
                   "未知参数: %s（--params 只接受 %s 的字段: %s）"
                   % (", ".join(unknown), proto, ", ".join(allowed)),
                   {"field": unknown[0], "allowed": allowed}, 2)

    out, errors = {}, []
    for key, val in obj.items():
        if key == "proto":
            out["proto"] = proto
            continue
        spec = by_name[key]
        typ = spec["type"]
        # 空字符串/null = "没填"（留空由内核生成），不是非法输入
        if val is None or (isinstance(val, str) and not val.strip()):
            continue
        if typ == "bool":
            if isinstance(val, bool):
                out[key] = "1" if val else "0"
                continue
            tok = str(val).strip().lower()
            if tok in ("1", "on", "true", "yes"):
                out[key] = "1"
            elif tok in ("0", "off", "false", "no"):
                out[key] = "0"
            else:
                errors.append((key, "布尔值只接受 true/false（或 1/0/on/off）"))
        elif typ == "enum":
            tok = str(val).strip().lower()
            if key == "congestion" and tok == "new-reno":
                tok = "new_reno"          # 学术写法 → 内核枚举值
            if tok in spec["values"]:
                out[key] = tok
            else:
                errors.append((key, "取值必须是 %s 之一" % "|".join(spec["values"])))
        elif typ in ("int", "port"):
            tok = str(val).strip()
            if not re.fullmatch(r"\d+", tok):
                errors.append((key, "必须是整数"))
            else:
                num = int(tok)
                lo, hi = spec.get("min", 1), spec.get("max", 65535)
                if not (lo <= num <= hi):
                    errors.append((key, "范围 %d-%d" % (lo, hi)))
                else:
                    out[key] = str(num)
        else:
            tok = str(val).strip()
            if key == "tr_path":
                if not tok.startswith("/"):
                    errors.append((key, "path 必须以 / 开头（内核按精确路径匹配）"))
                else:
                    out[key] = tok
            elif key in ("cert_file", "key_file"):
                if not os.path.isfile(tok):
                    errors.append((key, "文件不存在或不可读: %s" % tok))
                else:
                    out[key] = tok
            elif key == "domain":
                if not re.fullmatch(r"[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?", tok) or "." not in tok:
                    errors.append((key, "域名不合法（字母/数字/./-，且必须含点）"))
                else:
                    out[key] = tok
            elif key == "server_addr":
                if tok != "auto" and not re.fullmatch(r"[0-9A-Fa-f:.]+", tok):
                    errors.append((key, "只接受 auto / IPv4 / IPv6 字面量"))
                else:
                    out[key] = tok
            elif key == "server_name":
                if not re.fullmatch(r"[A-Za-z0-9._-]+", tok):
                    errors.append((key, "只允许字母/数字/._-"))
                else:
                    out[key] = tok
            elif key == "listen_addr":
                if not re.fullmatch(r"[0-9A-Fa-f:.]+", tok):
                    errors.append((key, "只接受 IPv4/IPv6 字面量（如 :: / 0.0.0.0 / 127.0.0.1）"))
                else:
                    out[key] = tok
            elif key == "obfs_password":
                if not re.fullmatch(r"[A-Za-z0-9._~-]{1,128}", tok):
                    errors.append((key, "只允许 URL 安全字符 A-Za-z0-9._~-（1-128 字符）"))
                else:
                    out[key] = tok
            elif key == "hop":
                m = re.fullmatch(r"([0-9]+)-([0-9]+)", tok)
                if not m:
                    errors.append((key, "格式 起-止（如 30000-31000）"))
                else:
                    hs, he = int(m.group(1)), int(m.group(2))
                    if not (1 <= hs <= 65535 and 1 <= he <= 65535 and hs <= he):
                        errors.append((key, "端口须在 1-65535 且 起<=止"))
                    else:
                        out[key] = "%d-%d" % (hs, he)
            elif key == "masquerade_url":
                if not re.fullmatch(r"https?://[^\s\"\\]+", tok):
                    errors.append((key, "只接受 http(s) URL（不能含空白/引号/反斜杠）"))
                else:
                    out[key] = tok
            elif key == "masquerade_dir":
                if not os.path.isdir(tok):
                    errors.append((key, "目录不存在: %s" % tok))
                else:
                    out[key] = tok
            elif key == "masquerade_content":
                if re.search(r"[\r\n]", tok):
                    errors.append((key, "只接受单行文本（不支持换行）"))
                else:
                    out[key] = tok
            elif key == "key":
                # SS2022 PSK: 必须是合法 base64, 且长度与算法匹配(错长度=建出来也连不上)
                try:
                    raw_k = base64.b64decode(tok, validate=True)
                except Exception:
                    errors.append((key, "必须是合法 base64（SS2022 PSK）"))
                else:
                    meth = str(obj.get("method") or "").strip()
                    if not meth:
                        errors.append(("method", "给了 key 就必须同时给 method（否则无法校验 PSK 长度）"))
                    else:
                        want = 16 if "aes-128" in meth else 32
                        if len(raw_k) != want:
                            errors.append((key, "%s 需要 %d 字节 PSK（实际 %d 字节）"
                                                % (meth, want, len(raw_k))))
                        else:
                            out[key] = tok
            else:
                out[key] = tok
    # ---- 协议内的联动/缺省推导（仍在这一层，内核脚本再做一次防御校验）----
    if proto == "hysteria2":
        if "obfs_password" in out:
            if out.get("obfs") == "0":
                errors.append(("obfs", "给了 obfs_password 时 obfs 不能为 false"))
            elif "obfs" not in out:
                out["obfs"] = "1"          # 密码即表示要开混淆
        _mt = out.get("masquerade_type")
        _url = out.get("masquerade_url")
        _dir = out.get("masquerade_dir")
        _content = out.get("masquerade_content")
        _status = out.get("masquerade_status")
        if _mt is None:
            if _url:
                _mt = out["masquerade_type"] = "proxy"
            elif _dir:
                _mt = out["masquerade_type"] = "file"
            elif _content or _status not in (None, "200"):
                _mt = out["masquerade_type"] = "string"
        if _mt == "off":
            if _url or _dir or _content or _status not in (None, "200"):
                errors.append(("masquerade_type", "masquerade_type=off 时不能给 masquerade_url/dir/content/非 200 的 status"))
        elif _mt == "proxy":
            if not _url:
                errors.append(("masquerade_url", "masquerade_type=proxy 需要 masquerade_url"))
            if _dir or _content:
                errors.append(("masquerade_type", "masquerade_type=proxy 不能同时给 dir/content"))
            if _status not in (None, "200"):
                errors.append(("masquerade_type", "masquerade_type=proxy 不支持 masquerade_status"))
        elif _mt == "file":
            if not _dir:
                errors.append(("masquerade_dir", "masquerade_type=file 需要 masquerade_dir"))
            if _url or _content:
                errors.append(("masquerade_type", "masquerade_type=file 不能同时给 url/content"))
            if _status not in (None, "200"):
                errors.append(("masquerade_type", "masquerade_type=file 不支持 masquerade_status"))
        elif _mt == "string":
            if not _content:
                errors.append(("masquerade_content", "masquerade_type=string 需要 masquerade_content"))
            if _url or _dir:
                errors.append(("masquerade_type", "masquerade_type=string 不能同时给 url/dir"))
    if errors:
        emit_error("INVALID_ARGUMENT",
                   "参数非法: %s（第一个出错字段: %s）" % ("; ".join("%s %s" % (k, m) for k, m in errors),
                                                 errors[0][0]),
                   {"field": errors[0][0],
                    "errors": [{"field": k, "message": m} for k, m in errors]}, 2)
    with open(outfile, "w", encoding="utf-8") as fh:
        # proto 行永远写: 调用方(--proto 为空时)靠它知道该用哪张字段表
        fh.write("proto\t%s\n" % proto)
        for key, val in out.items():
            if key == "proto":
                continue
            fh.write("%s\t%s\n" % (key, val))
    raise SystemExit(0)

die("未知模式: %s" % mode)
PY
}

cmd_server_node_schema() {
  local proto=""
  while (( $# )); do
    case "$1" in
      --proto) _need_value --proto "$#" "${2:-}"; proto="${2,,}"; shift 2 ;;
      --json)  shift ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1（用法: server node schema --proto <id> --json）" "null" 2 ;;
    esac
  done
  [[ -n "$proto" ]] || _json_fail INVALID_ARGUMENT "缺少 --proto（可用: ${CREATE_PROTOS[*]}）" '{"field":"proto"}' 2
  _node_conf_dir "$proto" >/dev/null || _json_fail UNSUPPORTED "未安装协议模块 $proto.sh / lib.sh" '{"field":"proto"}' 3
  case " ${CREATE_PROTOS[*]} " in
    *" $proto "*) ;;
    *) _json_fail UNSUPPORTED "协议 $proto 未实现自定义建站（内核参数层当前只有: ${CREATE_PROTOS[*]}）" \
         "{\"field\":\"proto\",\"protocols\":$(_protos_json)}" 3 ;;
  esac

  local out errf rc=0; errf=$(mktemp)
  out="$(_node_py schema "$proto" 2>"$errf")" || rc=$?
  if (( rc != 0 )); then
    local em; em="$(tail -1 "$errf" 2>/dev/null)"
    rm -f "$errf"
    _json_fail INTERNAL "字段表真源解析失败: ${em:-未知错误}" "null" 1
  fi
  rm -f "$errf"
  [[ -n "$out" ]] || _json_fail INTERNAL "字段表为空（拒绝输出空表）" "null" 1
  emit "$out" "ok"
}

# 11 个协议模块全量 (与 src/conf 和终端菜单一致, 顺序对齐 PCC 项目清单的
# roles.server.protocols); vless 必须留在第 0 位(PCC 用 ${CREATE_PROTOS[0]} 兜底)。
CREATE_PROTOS=(vless vmess trojan shadowsocks hysteria2 tuic anytls shadowtls naive snell reality)
CREATE_TIMEOUT=120

_create_port_busy() {  # $1=port -> 0 表示已被本机监听或被已有节点占用
  local p="$1" f
  if command -v ss >/dev/null 2>&1; then
    ss -tuln 2>/dev/null | awk '{print $5}' | sed 's/.*[:]]*//' | grep -qx "$p" && return 0
  fi
  for f in "$ROOT"/config/*.json; do
    [[ -f "$f" ]] || continue
    jq -r '.inbounds[]?.listen_port // empty' "$f" 2>/dev/null | grep -qx "$p" && return 0
  done
  return 1
}

_protos_json() {  # CREATE_PROTOS -> ["vless","trojan",...]（报错/能力表里的协议清单）
  local p out=""
  for p in "${CREATE_PROTOS[@]}"; do out="$out${out:+,}\"$p\""; done
  printf '[%s]' "$out"
}

cmd_server_node_create() {
  local proto="" port="" domain="" prefix="SB" cert="" flow="" saddr="auto"
  local params_raw="" has_params=0 h_port=0 h_domain=0 h_prefix=0 h_cert=0 h_flow=0 h_saddr=0
  while (( $# )); do
    case "$1" in
      --proto)       _need_value --proto "$#" "${2:-}";       proto="${2,,}"; shift 2 ;;
      --port)        _need_value --port "$#" "${2:-}";        port="$2";       h_port=1;  shift 2 ;;
      --domain)      _need_value --domain "$#" "${2:-}";      domain="$2";     h_domain=1; shift 2 ;;
      --prefix)      _need_value --prefix "$#" "${2:-}";      prefix="$2";     h_prefix=1; shift 2 ;;
      --cert)        _need_value --cert "$#" "${2:-}";        cert="${2,,}";   h_cert=1;  shift 2 ;;
      --flow)        _need_value --flow "$#" "${2:-}";        flow="${2,,}";   h_flow=1;  shift 2 ;;
      --server-addr) _need_value --server-addr "$#" "${2:-}"; saddr="$2";      h_saddr=1; shift 2 ;;
      --params)      _need_value --params "$#" "${2:-}";      params_raw="$2"; has_params=1; shift 2 ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2 ;;
    esac
  done

  # ---- 自定义参数 (--params): 按**该协议自己的字段表**校验 ----
  # 规则与契约 §1.3 一致:
  #   * 键必须是该协议 schema 的字段名（proto 例外: 它是选择器，等价 --proto），
  #     未知键 → INVALID_ARGUMENT(2) 且 data.field 指名;
  #   * 类型/枚举/范围在**调用内核之前**校验（内核里若干非法值会静默回落
  #     默认值，机器调用方拿不到错就等于假成功）;
  #   * 简写旗标覆盖 params 的同名字段（后写者赢），覆盖了谁回执在
  #     overridden_by_flags;
  #   * 空字符串/null = 没填（留空由内核生成），不算非法。
  local -A PV=()                       # 字段 → 规范化值
  local -a overridden=()               # params 里被简写旗标覆盖掉的键
  local _p_param=""
  if (( has_params )); then
    local _tsv _err rc=0 _c _m _d
    _tsv=$(mktemp)
    _err="$(_node_py parse "$proto" "$params_raw" "$_tsv" 2>/dev/null)" || rc=$?
    if (( rc != 0 )); then
      rm -f "$_tsv"
      _c=""; _m=""; _d=""
      IFS=$'\t' read -r _c _m _d <<<"$_err"
      [[ -n "$_c" ]] || _json_fail INTERNAL "参数解析失败（内部）" "null" 1
      _json_fail "$_c" "${_m:---params 解析失败}" "${_d:-null}" "$rc"
    fi
    local _k _v
    while IFS=$'\t' read -r _k _v; do
      [[ -n "$_k" ]] || continue
      if [[ "$_k" == "proto" ]]; then _p_param="$_v"; continue; fi
      PV["$_k"]="$_v"
    done < "$_tsv"
    rm -f "$_tsv"
    # 只给 params.proto 也算给了 proto（--proto 与它同时给时旗标赢）
    [[ -n "$proto" || -z "$_p_param" ]] || proto="$_p_param"
  fi

  [[ -n "$proto" ]] || _json_fail INVALID_ARGUMENT "缺少 --proto（或 --params 里的 proto）" "null" 2
  local ok_proto="false" p
  for p in "${CREATE_PROTOS[@]}"; do [[ "$p" == "$proto" ]] && ok_proto="true"; done
  if [[ "$ok_proto" != "true" ]]; then
    _json_fail UNSUPPORTED "协议 $proto 尚未支持非交互创建 (已支持: ${CREATE_PROTOS[*]})" \
      "{\"protocols\":$(_protos_json)}" 3
  fi
  [[ "$(detect_role)" != "client" ]] || _json_fail UNSUPPORTED "当前实例是客户端角色，不能建服务端节点" "null" 3

  # ---- 该协议的字段表/默认值: 与 schema 同一个生成器 (_node_py plan) ----
  # bash 侧没有第二张默认值表, 所以不可能出现"schema 说默认 A, create 实际发 B"。
  local plan planerr rc=0 em
  planerr=$(mktemp)
  plan="$(_node_py plan "$proto" 2>"$planerr")" || rc=$?
  if (( rc != 0 )); then
    em="$(tail -1 "$planerr" 2>/dev/null)"
    rm -f "$planerr"
    _json_fail INTERNAL "字段表真源解析失败: ${em:-未知错误}" "null" 1
  fi
  rm -f "$planerr"
  [[ -n "$plan" ]] || _json_fail INTERNAL "字段表为空（拒绝凭空建节点）" "null" 1

  # ---- 预置方案（D3）----
  # 预置表只有 lib.sh 的 SB_PRESETS 一份，解析也只有内核的 sb_preset_apply 一份；
  # 这里**不解析**预置行，只做两件适配层该做的事:
  #   ① 名字不认识 → INVALID_ARGUMENT(2)（拖到内核里报就是 INTERNAL，调用方分不清）；
  #   ② 预置覆盖的字段**不再下发 create 基线默认值** —— 否则 create 总会先把
  #      SB_ARG_TRANSPORT=tcp / SB_ARG_CERT=reality / SB_ARG_MUX=0 / SB_ARG_ECH=0
  #      这些基线塞进环境，内核"只补未显式给过的维度"的预置解析永远没机会生效。
  #      显式给了的同名字段照常下发（命令行 > 预置）。
  local preset_id="${PV[preset]:-}" preset_expected="{}" preset_ids_json="[]"
  local -a preset_cover=()
  case "$preset_id" in ""|none) preset_id="" ;; esac
  if [[ -n "$preset_id" ]]; then
    local _pj
    _pj=$(jq -c --arg id "$preset_id" '.presets[]? | select(.id == $id)' <<<"$plan")
    if [[ -z "$_pj" ]]; then
      preset_ids_json=$(jq -c '[.presets[]?.id]' <<<"$plan")
      _json_fail INVALID_ARGUMENT \
        "预置方案不存在: $preset_id（$proto 可用: $(jq -r '.presets[]?.id' <<<"$plan" | paste -sd, - | sed 's/,/, /g')）" \
        "{\"field\":\"preset\",\"presets\":$preset_ids_json}" 2
    fi
    preset_expected=$(jq -c '.params // {}' <<<"$_pj")
    while IFS= read -r _k; do [[ -n "$_k" ]] && preset_cover+=("$_k"); done \
      < <(jq -r '(.params // {}) | keys[]' <<<"$_pj")
    # 需要真证书的预置（CDN 那一档）必须同时给 cert_file/key_file:
    # 内核里会报"SB_ARG_CERT=real 需要 ..."但那是 INTERNAL(1)，调用方分不清
    # 是参数没给还是内核坏了。cert 被显式改成 self/reality 时不适用。
    if [[ "$(jq -r '.params.cert // ""' <<<"$_pj")" == "real" ]]; then
      case "${PV[cert]:-}" in
        ""|real)
          [[ -n "${PV[cert_file]:-}" && -n "${PV[key_file]:-}" ]] || _json_fail INVALID_ARGUMENT \
            "预置 $preset_id 需要真证书: 请同时给 cert_file / key_file（$(jq -r '.label' <<<"$_pj")）" \
            "{\"field\":\"cert_file\",\"preset\":\"$preset_id\"}" 2 ;;
      esac
    fi
  fi
  local -A PRESET_COVERED=()
  for _k in ${preset_cover[@]+"${preset_cover[@]}"}; do PRESET_COVERED["$_k"]=1; done

  local -a NS_ORDER=() NS_SECRET=() NS_GEN=()
  local -A V=()                       # 字段 → create 基线(plan.defaults)
  local _k _v
  while IFS=$'\t' read -r _k _v; do
    [[ -n "$_k" ]] || continue
    V["$_k"]="$_v"
    NS_ORDER+=("$_k")
  done < <(jq -r '.order[] as $k | [$k, (.defaults[$k] | if . == null then "" elif . == true then "1" elif . == false then "0" else tostring end)] | @tsv' <<<"$plan")
  while IFS= read -r p; do [[ -n "$p" ]] && NS_SECRET+=("$p"); done < <(jq -r '.secret[]?' <<<"$plan")
  while IFS= read -r p; do [[ -n "$p" ]] && NS_GEN+=("$p"); done < <(jq -r '.generated[]?' <<<"$plan")
  local cert_values cv_json has_flow="false"
  cert_values=$(jq -r '.cert_values | join("|")' <<<"$plan")
  cv_json=$(jq -c '.cert_values' <<<"$plan")
  printf '%s\n' "${NS_ORDER[@]}" | grep -qx 'flow' && has_flow="true"
  local order_s secret_s
  order_s="${NS_ORDER[*]}"
  secret_s="$(IFS=,; printf '%s' "${NS_SECRET[*]:-}")"

  # ---- 合并: 简写旗标 (后写者赢) > params > plan.defaults ----
  local -a _flagged=()
  (( h_port ))   && _flagged+=(port)
  (( h_domain )) && _flagged+=(domain)
  (( h_prefix )) && _flagged+=(server_name)
  (( h_cert ))   && _flagged+=(cert)
  (( h_flow ))   && _flagged+=(flow)
  (( h_saddr ))  && _flagged+=(server_addr)
  for _k in ${_flagged[@]+"${_flagged[@]}"}; do
    [[ -n "${PV[$_k]:-}" ]] && overridden+=("$_k")
  done
  (( h_port ))   && PV[port]="$port"
  (( h_domain )) && PV[domain]="$domain"
  (( h_prefix )) && PV[server_name]="$prefix"
  (( h_cert ))   && PV[cert]="$cert"
  (( h_flow ))   && PV[flow]="$flow"
  (( h_saddr ))  && PV[server_addr]="$saddr"
  port="${PV[port]:-}";     domain="${PV[domain]:-}"
  prefix="${PV[server_name]:-SB}"
  cert="${PV[cert]:-${V[cert]:-}}"
  flow="${PV[flow]:-${V[flow]:-}}"
  saddr="${PV[server_addr]:-auto}"

  # ---- 参数校验 (全部在动手之前) ----
  if [[ -n "$port" ]]; then
    [[ "$port" =~ ^[0-9]+$ ]] || _json_fail INVALID_ARGUMENT "端口必须是数字: $port" "null" 2
    (( 10#$port >= 1024 && 10#$port <= 65535 )) \
      || _json_fail INVALID_ARGUMENT "端口范围 1024-65535: $port" '{"field":"port"}' 2
    port=$(( 10#$port ))
    if _create_port_busy "$port"; then
      _json_fail CONFLICT "端口 $port 已被占用" "{\"port\":$port}" 4
    fi
  fi
  if [[ -n "$domain" ]]; then
    [[ "$domain" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && "$domain" == *.* ]] \
      || _json_fail INVALID_ARGUMENT "域名不合法: $domain" '{"field":"domain"}' 2
  fi
  [[ "$prefix" =~ ^[A-Za-z0-9._-]+$ ]] \
    || _json_fail INVALID_ARGUMENT "节点前缀只允许字母/数字/._-: $prefix" '{"field":"server_name"}' 2
  # 证书档位按协议校验: 只接受该协议 ask_cert 里真实存在的档位
  # (shadowsocks 根本没有 cert 字段; hysteria2/tuic 没有 reality)。
  if [[ -n "$cert" ]]; then
    [[ -n "$cert_values" ]] \
      || _json_fail INVALID_ARGUMENT "协议 $proto 没有证书选项, 不能给 cert" '{"field":"cert"}' 2
    case "|$cert_values|" in
      *"|$cert|"*) ;;
      *) _json_fail INVALID_ARGUMENT "证书模式只支持 ${cert_values}（$proto）: $cert" \
           "{\"field\":\"cert\",\"values\":$cv_json}" 2 ;;
    esac
  fi
  if [[ "$cert" == "real" ]]; then
    [[ -n "${PV[cert_file]:-}" ]] \
      || _json_fail INVALID_ARGUMENT "cert=real 需要 cert_file（复用已有真证书必须给证书与私钥路径）" \
           '{"field":"cert_file","required_if":{"cert":["real"]}}' 2
    [[ -n "${PV[key_file]:-}" ]] \
      || _json_fail INVALID_ARGUMENT "cert=real 需要 key_file" \
           '{"field":"key_file","required_if":{"cert":["real"]}}' 2
  fi
  if (( h_flow )) && [[ "$has_flow" != "true" ]]; then
    _json_fail INVALID_ARGUMENT "--flow 不适用: $proto 没有流控(flow)选项" '{"field":"flow"}' 2
  fi
  if [[ -n "$flow" && "$has_flow" == "true" ]]; then
    case "$flow" in
      vision|none) ;;
      *) _json_fail INVALID_ARGUMENT "--flow 只支持 vision|none: $flow" '{"field":"flow"}' 2 ;;
    esac
  fi
  if [[ "$saddr" != "auto" ]]; then
    [[ "$saddr" =~ ^[0-9A-Fa-f:.]+$ ]] || _json_fail INVALID_ARGUMENT "服务器地址不合法: $saddr" '{"field":"server_addr"}' 2
  fi

  # ---- 环境前置条件 ----
  local module="$ROOT/conf/$proto.sh"
  [[ -f "$module" ]] || module="$ROOT/src/conf/$proto.sh"
  [[ -f "$module" ]] || _json_fail UNSUPPORTED "未安装协议模块 $proto.sh" "null" 3
  local bin; bin="$(bin_path)" || bin="$ROOT/sing-box"
  [[ -x "$bin" ]] || _json_fail INTERNAL "未找到可执行的 sing-box 内核: $bin（先安装内核）" "null" 1
  [[ -d "$ROOT/config" ]] || _json_fail UNSUPPORTED "未安装服务端组件（缺少 config/）" "null" 3
  command -v jq >/dev/null 2>&1 || _json_fail INTERNAL "缺少 jq 依赖" "null" 1
  mkdir -p "$ROOT/out" "$ROOT/backup" 2>/dev/null

  # ---- 字段最终值: 调用方值 > 该协议的 create 基线 ----
  for _k in "${NS_ORDER[@]}"; do
    [[ -n "${PV[$_k]:-}" ]] && V["$_k"]="${PV[$_k]}"
  done

  # ---- 调已有 add_config (SB_ARG_* 参数层) ----
  local log before after newf tag port_out cfg
  log=$(mktemp); before=$(mktemp); after=$(mktemp)
  find "$ROOT/config" -maxdepth 1 -name "$proto-*.json" -printf '%f\n' 2>/dev/null | sort >"$before"

  local -a env_args=(
    "SB_ROOT=$ROOT" "SB_CONFIG_DIR=$ROOT/config" "SB_OUT_DIR=$ROOT/out"
    "SB_BACKUP_DIR=$ROOT/backup" "SB_BIN=$bin" "SB_SERVICE=sing-box"
  )
  # 字段 → SB_ARG_<NAME> 只差大小写。顺序固定成 plan.order（= schema 的渲染顺序）。
  # 预置覆盖的字段且调用方没显式给 → 不下发基线（见上方 D3 注释），由内核按预置填。
  for _k in "${NS_ORDER[@]}"; do
    local _fv="${V[$_k]:-}"
    if [[ -n "${PRESET_COVERED[$_k]:-}" && -z "${PV[$_k]:-}" ]]; then
      continue
    fi
    [[ -n "$_fv" ]] && env_args+=("SB_ARG_${_k^^}=$_fv")
  done
  env_args+=("SB_NO_NAME_PROMPT=1")

  local -a run=(bash "$module" add)
  command -v timeout >/dev/null 2>&1 && run=(timeout "$CREATE_TIMEOUT" "${run[@]}")
  ( cd "$ROOT" && exec env -i PATH="$PATH" HOME="${HOME:-/root}" "${env_args[@]}" "${run[@]}" ) \
    </dev/null >"$log" 2>&1 || rc=$?

  find "$ROOT/config" -maxdepth 1 -name "$proto-*.json" -printf '%f\n' 2>/dev/null | sort >"$after"
  local -a new_files=()
  while IFS= read -r p; do [[ -n "$p" ]] && new_files+=("$p"); done < <(comm -13 "$before" "$after")
  rm -f "$before" "$after"

  local tailmsg; tailmsg=$(grep -v '^\[.*\]$' "$log" 2>/dev/null | tail -3 | tr '\n' ' ')
  local -a news=()
  for p in ${new_files[@]+"${new_files[@]}"}; do news+=("$ROOT/config/$p"); done

  if (( rc == 124 )); then
    # 超时 = 本次创建没有完成 (客户端产物可能只写了一半), 新增分片一律回滚,
    # 不给调用方留一个"报失败了却真存在"的幽灵节点。
    for cfg in ${news[@]+"${news[@]}"}; do rm -f "$cfg"; done
    rm -f "$log"
    _json_fail TIMEOUT "创建节点超时 (>${CREATE_TIMEOUT}s)，已回滚新增配置" "null" 6
  fi
  if (( rc != 0 )); then
    if grep -q "已被占用" "$log" 2>/dev/null; then
      rm -f "$log"; _json_fail CONFLICT "端口被占用（协议脚本拒绝）" "null" 4
    fi
    rm -f "$log"
    _json_fail INTERNAL "创建失败 (exit=$rc): $(printf '%s' "$tailmsg" | cut -c1-300)" "null" 1
  fi
  if (( ${#news[@]} == 0 )); then
    rm -f "$log"
    _json_fail INTERNAL "协议脚本返回成功但没有新增配置文件（拒绝报告假成功）" "null" 1
  fi
  if (( ${#news[@]} > 1 )); then
    rm -f "$log"
    _json_fail INTERNAL "一次创建产生了 ${#news[@]} 个新配置文件: ${new_files[*]}" "null" 1
  fi
  cfg="${news[0]}"

  # ---- 独立复核: 落盘后的配置必须能被内核整体载入 ----
  if ! "$bin" check -D "$ROOT" -C "$ROOT/config" >/dev/null 2>&1; then
    rm -f "$cfg" "$log"
    _json_fail INTERNAL "新配置未通过 sing-box check，已删除 $cfg" "null" 1
  fi

  tag=$(jq -r '.inbounds[0].tag // empty' "$cfg" 2>/dev/null)
  port_out=$(jq -r '.inbounds[0].listen_port // empty' "$cfg" 2>/dev/null)
  if [[ -z "$tag" || ! "$port_out" =~ ^[0-9]+$ ]]; then
    rm -f "$log"
    _json_fail INTERNAL "无法从新配置读取 tag/端口: $cfg" "null" 1
  fi
  rm -f "$log"

  # ---- 回执: used_defaults (哪些是你没填、我替你定的) + effective (实际生效值) ----
  # used_defaults 只回字段名，不回值 —— uuid/password/PSK 这类凭据永远不出现在回执里。
  local -a used=()
  for p in ${NS_GEN[@]+"${NS_GEN[@]}"}; do used+=("$p"); done
  for _k in "${NS_ORDER[@]}"; do
    [[ -n "${PV[$_k]:-}" ]] && continue
    case "$_k" in
      cert_file|key_file) ;;                # cert=real 时是 required_if，不走默认
      tr_path) [[ "${V[transport]}" == ws || "${V[transport]}" == http \
                 || "${V[transport]}" == httpupgrade ]] && used+=("$_k") ;;
      tr_svc)  [[ "${V[transport]}" == grpc ]] && used+=("$_k") ;;
      tr_host) [[ "${V[transport]}" != tcp ]] && used+=("$_k") ;;
      # flow 只在 Reality + 裸 TCP 时才会落盘, 否则写进 used_defaults 就是谎报
      flow) [[ "${V[cert]}" == reality && "${V[transport]}" == tcp ]] && used+=("$_k") ;;
      # HY2 条件字段: 没开混淆/没选这个 masquerade 类型时, 不该谎报"用了默认"
      obfs_password) [[ "${V[obfs]}" == "1" ]] && used+=("$_k") ;;
      masquerade_url) [[ "${V[masquerade_type]}" == "proxy" ]] && used+=("$_k") ;;
      masquerade_dir) [[ "${V[masquerade_type]}" == "file" ]] && used+=("$_k") ;;
      masquerade_content|masquerade_status) [[ "${V[masquerade_type]}" == "string" ]] && used+=("$_k") ;;
      *) used+=("$_k") ;;
    esac
  done

  local _eff _usedf _overf _givenf
  _eff=$(mktemp); _usedf=$(mktemp); _overf=$(mktemp); _givenf=$(mktemp)
  for _k in "${NS_ORDER[@]}"; do
    # effective 覆盖**该协议的全部字段**（空值 → null），调用方可以拿它跟
    # schema.fields 逐项对齐; 别的协议的字段不会出现(不适用 ≠ 没生效)
    #
    # 预置覆盖且调用方没显式给的字段: 基线默认值**没有真的发给内核**, 所以
    # 不能拿它当 effective（否则 real 证书的 CDN 预置会回执成默认的
    # cert=reality，节点描述直接撒谎）。写空值，全部交给下面的"从落盘产物
    # 读回"按证据填充。
    if [[ -n "${PRESET_COVERED[$_k]:-}" && -z "${PV[$_k]:-}" ]]; then
      printf '%s\t\n' "$_k" >>"$_eff"
    else
      printf '%s\t%s\n' "$_k" "${V[$_k]:-}" >>"$_eff"
    fi
    [[ -n "${PV[$_k]:-}" ]] && printf '%s\n' "$_k" >>"$_givenf"
  done
  printf '%s\n' ${used[@]+"${used[@]}"} >"$_usedf"
  printf '%s\n' ${overridden[@]+"${overridden[@]}"} >"$_overf"
  local receipt; receipt="$(python3 - "$proto" "$tag" "$port_out" "$cfg" "$_eff" "$_usedf" "$_overf" "$_givenf" "$order_s" "$secret_s" "$preset_id" "$preset_expected" <<'PY'
import json, os, re, socket, sys
proto, tag, port, cfg, efff, usedf, overf, givenf, order_s, secret_s = sys.argv[1:11]
preset_id = sys.argv[11] or ""
try:
    preset_exp = json.loads(sys.argv[12] or "{}") or {}
except Exception:
    preset_exp = {}


def lines(path):
    try:
        with open(path, encoding="utf-8") as fh:
            return [l.rstrip("\n") for l in fh if l.strip()]
    except OSError:
        return []


order = [x for x in order_s.split() if x]
secrets = set(x for x in secret_s.split(",") if x)

# effective 只覆盖**该协议**的字段: 空值 → null（"内核没写这个东西"本身就是要告诉调用方的信息）
eff = {k: None for k in order}
for line in lines(efff):
    key, _, val = line.partition("\t")
    eff[key] = val if val != "" else None
for key in ("mux", "fragment", "ech"):
    if key in eff:
        eff[key] = None if eff[key] is None else (eff[key] == "1")
if eff.get("port") is not None:
    eff["port"] = int(eff["port"])
given = set(lines(givenf))

# ---- 从落盘产物读回"实际生效值"（不回声请求值）----
req = dict(eff)
try:
    doc = json.load(open(cfg, encoding="utf-8"))
    ib = (doc.get("inbounds") or [{}])[0]
    tr = ib.get("transport") or {}
    tls = ib.get("tls") or {}
    users = ib.get("users") or [{}]
    if ib.get("listen_port"):
        eff["port"] = int(ib["listen_port"])
    if ib.get("listen"):
        eff["listen_addr"] = ib["listen"]
    eff["transport"] = tr.get("type") or "tcp"
    if tr.get("path"):
        eff["tr_path"] = tr["path"]
    if tr.get("service_name"):
        eff["tr_svc"] = tr["service_name"]
    host = tr.get("host")
    if isinstance(host, list) and host:
        eff["tr_host"] = host[0]
    elif isinstance(host, str) and host:
        eff["tr_host"] = host
    if tls.get("server_name"):
        eff["domain"] = tls["server_name"]
    eff["flow"] = (users[0].get("flow") if users else None) or None
    if tls.get("certificate_path"):
        eff["cert_file"] = tls["certificate_path"]
    eff["mux"] = bool((ib.get("multiplex") or {}).get("enabled"))
    if (tls.get("reality") or {}).get("enabled"):
        eff["cert"] = "reality"
    elif not eff.get("cert") and tls.get("certificate_path"):
        # 预置覆盖了 cert（基线没真的发下去）: 有证书文件就说明是 TLS 档，
        # 具体 real/self 由预置请求值给出（内核就是按它做的）。
        eff["cert"] = preset_exp.get("cert") if preset_exp.get("cert") in ("real", "self") else "real"
    # ---- 协议专属字段的回读（不回声请求值）----
    if proto == "shadowsocks" and ib.get("method"):
        eff["method"] = ib["method"]
    if proto == "hysteria2":
        eff["obfs"] = bool((ib.get("obfs") or {}).get("type"))
        mq = ib.get("masquerade") if isinstance(ib.get("masquerade"), dict) else None
        eff["masquerade_type"] = (mq or {}).get("type") or "off"
        for _mk in ("masquerade_url", "masquerade_dir", "masquerade_content", "masquerade_status"):
            eff[_mk] = None
        if mq:
            if mq.get("type") == "proxy":
                eff["masquerade_url"] = mq.get("url")
            elif mq.get("type") == "file":
                eff["masquerade_dir"] = mq.get("directory")
            elif mq.get("type") == "string":
                eff["masquerade_content"] = mq.get("content")
                sc = mq.get("status_code")
                eff["masquerade_status"] = sc if isinstance(sc, int) else (int(sc) if sc else 200)
        # hop 只存在客户端产物（server 侧是 iptables DNAT，不在配置里）
        eff["hop"] = None
    if proto == "tuic" and ib.get("congestion_control"):
        eff["congestion"] = ib["congestion_control"]
    if proto == "anytls":
        pad = ib.get("padding_scheme")
        if isinstance(pad, list):
            eff["padding"] = "\n".join(pad) if pad else None
        elif isinstance(pad, str):
            eff["padding"] = pad or None
        else:
            eff["padding"] = None
    if proto == "shadowtls":
        _hs = ib.get("handshake") if isinstance(ib.get("handshake"), dict) else {}
        if _hs.get("server"):
            eff["domain"] = _hs["server"]
    if proto == "reality":
        # reality 的握手目标/端口在 tls.reality.handshake 里;
        # 传输类型 vision = 裸 TCP (配置里没有 transport 字段)。
        eff["dest"] = tls.get("server_name") or eff.get("dest")
        _r = tls.get("reality") if isinstance(tls.get("reality"), dict) else {}
        _rh = _r.get("handshake") if isinstance(_r.get("handshake"), dict) else {}
        if _rh.get("server_port"):
            eff["dest_port"] = int(_rh["server_port"])
        eff["transport"] = tr.get("type") or "vision"
    if proto == "snell":
        if ib.get("version") is not None:
            eff["version"] = str(ib.get("version"))
        eff["obfs_mode"] = ib.get("obfs_mode") or "none"
        eff["mode"] = ib.get("mode") or "default"
    # 接入方式只能"反推": 直连也可能监听 0.0.0.0, 所以有请求值/预置时才校正。
    # 预置覆盖 access_mode 时上面写的是空值，这里按端口+证书证据补回来。
    if eff.get("access_mode") in ("cdn", "cdn-nginx") or \
            (eff.get("access_mode") is None and eff.get("cert") in ("real", "self")):
        listen = str(eff.get("listen_addr") or "")
        httpish = (tr.get("type") in ("ws", "grpc", "http", "httpupgrade"))
        if eff.get("cert") in ("real", "self") and httpish and listen.startswith("127."):
            eff["access_mode"] = "cdn-nginx"
        elif eff.get("cert") in ("real", "self") and httpish and listen.startswith("0.0.0.0"):
            eff["access_mode"] = "cdn"
        else:
            eff["access_mode"] = "direct"
    # utls/fragment/ech 只在客户端产物里
    prod = os.path.join(os.path.dirname(os.path.dirname(cfg)), "out", "sb_client-%s.json" % tag)
    try:
        po = json.load(open(prod, encoding="utf-8"))["outbounds"][0]
        ptls = po.get("tls") or {}
        if po.get("server"):
            eff["server_addr"] = po["server"]     # auto 解析出的真实地址只能从这里读到
        if (ptls.get("utls") or {}).get("fingerprint"):
            eff["utls_fp"] = ptls["utls"]["fingerprint"]
        eff["fragment"] = bool(ptls.get("fragment"))
        ech = ptls.get("ech")
        eff["ech"] = bool(ech.get("enabled")) if isinstance(ech, dict) else bool(ech)
        if po.get("up_mbps") is not None:
            eff["up_mbps"] = po["up_mbps"]      # 客户端侧值(与服务端对调, 见 hysteria2.sh 注释)
        if po.get("down_mbps") is not None:
            eff["down_mbps"] = po["down_mbps"]
        if proto == "naive":
            _sn = ptls.get("server_name")
            if isinstance(_sn, str) and _sn:
                eff["domain"] = _sn
        if proto == "snell":
            eff["obfs_host"] = po.get("obfs_host") or "bing.com"
            eff["reuse"] = bool(po.get("reuse"))
        sp = po.get("server_ports")
        if isinstance(sp, list) and sp:
            eff["hop"] = str(sp[0]).replace(":", "-")
        elif isinstance(sp, str) and sp:
            eff["hop"] = sp.replace(":", "-")
        for k, key in (("idle_check", "idle_session_check_interval"),
                       ("idle_timeout", "idle_session_timeout"),
                       ("min_idle", "min_idle_session")):
            v = po.get(key)
            if isinstance(v, str) and v.endswith("s") and v[:-1].isdigit():
                eff[k] = int(v[:-1])
            elif isinstance(v, int):
                eff[k] = v
    except Exception:
        pass
except Exception:
    pass

# ---- warnings: 请求值没落到产物上的那几项必须明说（不许静默降级）----
# warnings: 只在**调用方明确要求过**的字段上比对"请求值 vs 落盘值"。
# 基线默认值不产生告警 —— 否则每个节点都会挂着一条与用户无关的噪音。
warn = []
# K-06: server_name 必须真的作用到节点 tag（不再只是分享链接的显示名）。
if req.get("server_name"):
    _sn = str(req["server_name"])
    _tp = re.sub(r"[^A-Za-z0-9._-]+", "-", _sn).strip("-")[:32]
    if not _tp:
        _tp = re.sub(r"[^A-Za-z0-9._-]+", "-", socket.gethostname().split(".")[0]).strip("-")[:32] or "server"
    if not tag.startswith(_tp + "-"):
        warn.append("server_name 未落到节点 tag: 期望前缀 %s-, 实际 tag %s" % (_tp, tag))
# 预置（D3）: 请求了就必须真的落到产物上。只比对调用方**没显式给**的键
# （显式字段本来就优先于预置）。padding 不比对: 预置的 "explicit" 会被
# 内核改写成等价的方案正文，两者语义相同。
if preset_id and preset_exp:
    for _pk, _want in preset_exp.items():
        if _pk in given or _pk in ("padding",) or _pk not in eff:
            continue
        _got = eff.get(_pk)
        # flow 的两种写法是同一个东西: schema/预置写 "vision"，落盘是内核真值
        # "xtls-rprx-vision" —— 不归一化就会给每个 Reality 节点挂一条假告警。
        if _pk == "flow":
            norm = lambda v: "vision" if v in ("vision", "xtls-rprx-vision") else v
            if norm(_got) != norm(_want):
                warn.append("preset=%s 期望 flow=%s, 实际 %s" % (preset_id, _want, _got))
            continue
        if isinstance(_want, bool) or _pk in ("mux", "ech", "fragment"):
            if bool(_got) != bool(_want):
                warn.append("preset=%s 期望 %s=%s, 实际 %s" % (preset_id, _pk, _want, _got))
        elif _pk == "access_mode":
            if _got not in ("cdn", "cdn-nginx"):
                warn.append("preset=%s 期望 access_mode=cdn, 实际 %s" % (preset_id, _got))
        elif str(_got) != str(_want):
            warn.append("preset=%s 期望 %s=%s, 实际 %s" % (preset_id, _pk, _want, _got))
if "ech" in given and req.get("ech") is True and eff.get("ech") is not True:
    warn.append("ech=true 未生效: 内核拒绝开启时 create 会失败；这里说明产物里没有 ECH")
if "access_mode" in given and req.get("access_mode") in ("cdn", "cdn-nginx") \
        and eff.get("access_mode") != req.get("access_mode"):
    warn.append("access_mode=%s 未生效: 该传输/证书走不了 CDN, 内核回落 %s"
                % (req.get("access_mode"), eff.get("access_mode")))
if "mux" in given and req.get("mux") is True and eff.get("mux") is not True:
    warn.append("mux=true 未生效: 与 flow=vision 互斥, 内核自动关闭 multiplex")
if "flow" in given and req.get("flow") == "vision" and not eff.get("flow"):
    warn.append("flow=vision 未落盘: 只有 cert=reality 且 transport=tcp 才有 XTLS Vision")
if "transport" in given and req.get("transport") not in (None, "tcp") \
        and req.get("cert") == "reality":
    warn.append("Reality + %s: 内核只告警, 但 Reality 要裸 TCP (transport=tcp) 才连得上"
                % req.get("transport"))
if "tr_path" in given and req.get("tr_path") and eff.get("transport") == "tcp":
    warn.append("tr_path 已忽略: transport=tcp 时 sing-box 没有 transport 字段")
# ---- 协议专属字段: 请求了却没落盘 → 明说（不许静默降级）----
for _k, _human in (("method", "加密方法"), ("congestion", "拥塞控制"),
                   ("obfs", "obfs"), ("up_mbps", "上行速率提示"),
                   ("down_mbps", "下行速率提示"), ("hop", "端口跳跃"),
                   ("masquerade_type", "masquerade 类型"), ("padding", "padding_scheme"),
                   ("idle_check", "空闲会话检查间隔"), ("idle_timeout", "空闲会话超时"),
                   ("min_idle", "最少保留空闲会话数")):
    if _k not in given:
        continue
    _rq = req.get(_k)
    _ef = eff.get(_k)
    if _rq in (None, "", False):
        continue
    if _k == "padding":
        # padding 允许内核改写成等价的默认方案, 只要求"落盘且非空"
        if not _ef:
            warn.append("padding_scheme 未落盘: 请求值没有写进配置")
        continue
    if _k == "obfs":
        # 请求值在 eff 里是 "1"/"0" 字符串, 回读后是 bool; 直接 str 比较
        # 会把正常的 true 报成 "请求 1, 实际 True" 的假告警。
        if bool(_ef) != (_rq in (True, "1", "true", "on", "yes")):
            warn.append("%s 未生效: 请求 %s, 实际 %s" % (_human, _rq, _ef))
        continue
    if isinstance(_rq, bool):
        if bool(_ef) != _rq:
            warn.append("%s 未生效: 请求 %s, 实际 %s" % (_human, _rq, _ef))
        continue
    if str(_ef) != str(_rq):
        warn.append("%s 未生效: 请求 %s, 实际 %s" % (_human, _rq, _ef))

# ---- effective 只保留本协议字段: 读回时顺手写的通用键(transport/flow/...)
# 对 shadowsocks 这类没有该维度的协议要丢掉 —— "不适用"不该长成"没生效" ----
eff = {k: eff.get(k) for k in order} if order else eff

# ---- 凭据字段永不回显: key(SS2022 PSK) 这类 secret 一律置 null ----
omitted = []
for _s in secrets:
    if _s in eff:
        eff[_s] = None
        omitted.append(_s)

data = {"kernel": "sing-box", "node": tag, "protocol": proto,
        "port": eff.get("port") or int(port), "config": cfg,
        "used_defaults": lines(usedf), "effective": eff}
if omitted:
    data["secrets_omitted"] = omitted
over = lines(overf)
if over:
    data["overridden_by_flags"] = over
if warn:
    data["warnings"] = warn
print(json.dumps(data, ensure_ascii=False))
PY
)"
  rm -f "$_eff" "$_usedf" "$_overf" "$_givenf"
  [[ -n "$receipt" ]] || _json_fail INTERNAL "回执生成失败（内部）" "null" 1
  emit "$receipt" "created"
}

# ------------------------------------------------------------------ server node remove
# 契约 §1.4。`--name` 只接受**节点 tag**（不是文件路径、不带 .json 后缀）：
#   * 收到 `<tag>.json` 会归一化掉后缀（面板/脚本常把文件名当 name 传来），
#     但含 `/` 的路径一律 INVALID_ARGUMENT —— 绝不许把它直接喂给文件系统；
#   * tag 不存在 → NOT_FOUND(4) + data.id（幂等：第二次删还是 4，不是 0）。
#
# 清理逻辑**不在这里重写**：调协议模块的 `delete_by_tag` → lib.sh 的
# `sb_delete_node_by_tag`（配置片段 / `sb_client-*` `sb_share-*` `sb_meta-*`
# 前缀通配 / close_node_port / sb_check && sb_reload / sb_regen_aggregate /
# sb_resync_cdn 全在里面，交互菜单走的是**同一份**）。
# 不在本轮 CREATE_PROTOS 里的协议模块（vmess/naive/shadowtls/snell）没有
# 非交互入口，这里直接调同一个 lib 函数 —— 仍然是那一份清理逻辑，不复制。
cmd_server_node_remove() {
  local name=""
  while (( $# )); do
    case "$1" in
      --name) _need_value --name "$#" "${2:-}"; name="$2"; shift 2 ;;
      --json) shift ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1（用法: server node remove --name <tag> --json）" "null" 2 ;;
    esac
  done
  [[ -n "$name" ]] || _json_fail INVALID_ARGUMENT "缺少 --name <tag>（节点 tag，不是文件路径）" '{"field":"name"}' 2
  # 归一化: 去 ./ 前缀与 .json 后缀; 路径与通配符一律拒绝
  name="${name#./}"
  if [[ "$name" == */* ]]; then
    _json_fail INVALID_ARGUMENT "--name 只接受节点 tag, 不接受路径: $name" '{"field":"name"}' 2
  fi
  [[ "$name" == *.json ]] && name="${name%.json}"
  [[ -n "$name" ]] || _json_fail INVALID_ARGUMENT "--name 归一化后为空" '{"field":"name"}' 2
  # tag 的合法性必须与 create 能产出的 tag **对称**: 预置标签会把中文写进节点名
  # (shadowsocks 的 ss-web → "-plain-网页"), 只允许 ASCII 会让这种节点建得出来
  # 却删不掉（"建完无法回收"）。所以这里只拒绝**危险字符**: 空白/控制符、
  # 路径分隔、shell 通配符与引号 —— 删除实现里 tag 会进 glob 与文件路径。
  case "$name" in
    *[[:space:]]*|*[[:cntrl:]]*|*/*|*\**|*\?*|*\[*|*\]*|*\\*|*\"*|*\'*|*\$*|*';'*|*'&'*|*'|'*|*'<'*|*'>'*|*'('*|*')'*)
      _json_fail INVALID_ARGUMENT \
        "--name 含危险字符（空白/控制符/路径/shell 通配符/引号都不行）: $name" \
        '{"field":"name"}' 2 ;;
  esac

  # ---- 定位节点: 按 inbound tag 精确匹配（tag 才是稳定标识, 文件名只是载体）----
  local cfg="" f iptag port="" itype="" confdir="" module="" bin="" deleted="false"
  for f in "$ROOT"/config/*.json; do
    [[ -f "$f" ]] || continue
    iptag=$(jq -r '.inbounds[0].tag // empty' "$f" 2>/dev/null)
    [[ "$iptag" == "$name" ]] && { cfg="$f"; break; }
  done
  if [[ -z "$cfg" ]]; then
    _json_fail NOT_FOUND "节点不存在: $name（用 server nodes 查 tag）" "{\"id\":\"$name\"}" 4
  fi
  port=$(jq -r '.inbounds[0].listen_port // empty' "$cfg" 2>/dev/null)
  itype=$(jq -r '.inbounds[0].type // empty' "$cfg" 2>/dev/null)
  [[ -n "$itype" ]] || itype="${name%%[0-9]*}"

  confdir="$(_node_conf_dir "$itype")" || confdir="$ROOT/conf"
  [[ -f "$confdir/$itype.sh" ]] && module="$confdir/$itype.sh"
  bin="$(bin_path)" || bin="$ROOT/sing-box"
  [[ -x "$bin" ]] || _json_fail INTERNAL "未找到可执行的 sing-box 内核: $bin（先安装内核）" "null" 1
  command -v jq >/dev/null 2>&1 || _json_fail INTERNAL "缺少 jq 依赖" "null" 1

  # ---- 删前记账: 属于该节点的产物（三种前缀形态，与 lib.sh 口径一致）----
  local -a before_files=()
  local pat
  for pat in "$cfg" \
             "$ROOT/out/sb_share-$name".*  "$ROOT/out/sb_share-$name"-* \
             "$ROOT/out/sb_client-$name".* "$ROOT/out/sb_client-$name"-* \
             "$ROOT/out/sb_meta-$name".*   "$ROOT/out/sb_meta-$name"-*; do
    for f in $pat; do [[ -f "$f" ]] && before_files+=("$f"); done
  done

  # ---- 执行删除: 优先走协议模块的非交互入口, 没有就用同一个 lib 函数 ----
  local log rc=0
  log=$(mktemp)
  local -a envs=(
    "SB_ROOT=$ROOT" "SB_CONFIG_DIR=$ROOT/config" "SB_OUT_DIR=$ROOT/out"
    "SB_BACKUP_DIR=$ROOT/backup" "SB_BIN=$bin" "SB_SERVICE=sing-box"
  )
  if [[ -n "$module" ]] && grep -q '^delete_by_tag()' "$module" 2>/dev/null; then
    ( cd "$ROOT" && env -i PATH="$PATH" HOME="${HOME:-/root}" "${envs[@]}" \
        bash "$module" rmtag "$name" ) </dev/null >"$log" 2>&1 || rc=$?
  else
    ( cd "$ROOT" && env -i PATH="$PATH" HOME="${HOME:-/root}" "${envs[@]}" \
        bash -c 'source "$1/lib.sh" && sb_delete_node_by_tag "$2"' _ "$confdir" "$name" ) \
      </dev/null >"$log" 2>&1 || rc=$?
  fi
  local log_tail svc="unchanged"
  grep -q "已重启生效\|服务已启动" "$log" 2>/dev/null && svc="restarted"
  # 去掉终端颜色转义: 回执是要被机器解析的, 不能塞 ANSI 序列
  log_tail=$(grep -v '^\[.*\]$' "$log" 2>/dev/null | sed -e 's/\x1b\[[0-9;]*m//g' \
             | tr -d '\r' | tail -3 | tr '\n' ' ' | cut -c1-300)
  rm -f "$log"

  if (( rc == 4 )); then
    _json_fail NOT_FOUND "节点不存在: $name（清理脚本报告 tag 不存在）" "{\"id\":\"$name\"}" 4
  fi
  if (( rc != 0 )); then
    _json_fail INTERNAL "删除失败 (exit=$rc): $(printf '%s' "$log_tail" | cut -c1-300)" "{\"id\":\"$name\"}" 1
  fi
  [[ ! -f "$cfg" ]] && deleted="true"

  # ---- 复核: 配置真的没了 / 端口真的不听了 / 整目录 check 仍 rc=0 ----
  local port_closed="true" check_rc=0
  if [[ -n "$port" ]]; then
    if ss -ln 2>/dev/null | awk '{print $4}' | sed 's/.*[:]]*//' | grep -qx "$port"; then port_closed="false"; fi
    if ss -lnu 2>/dev/null | awk '{print $4}' | sed 's/.*[:]]*//' | grep -qx "$port"; then port_closed="false"; fi
  fi
  "$bin" check -D "$ROOT" -C "$ROOT/config" >/dev/null 2>&1 || check_rc=$?

  # ---- 回执 ----
  local -a removed=()
  for f in ${before_files[@]+"${before_files[@]}"}; do [[ -f "$f" ]] || removed+=("$f"); done
  local data
  data=$(python3 - "$name" "$deleted" "$cfg" "${port:-}" "$port_closed" "$svc" "$log_tail" "$check_rc" \
              ${removed[@]+"${removed[@]}"} <<'PY'
import json, sys
name, deleted, cfg, port, port_closed, svc, log_tail, check_rc = sys.argv[1:9]
removed = sys.argv[9:]
data = {
    "id": name,
    "deleted": deleted == "true",
    "config": cfg,
    "port": int(port) if port.isdigit() else None,
    "port_closed": port_closed == "true",
    "files_removed": removed,
    "service": svc,
    "log_tail": log_tail,
}
print(json.dumps(data, ensure_ascii=False))
PY
)
  [[ -n "$data" ]] || _json_fail INTERNAL "回执生成失败（内部）" "null" 1
  # 复核不过就不许报成功（"假装删掉了"比删不掉更坏）
  if [[ "$deleted" != "true" || "$port_closed" != "true" ]]; then
    _json_fail INTERNAL "删除后复核未通过（配置仍在或端口仍在听）: $data" "$data" 1
  fi
  if (( check_rc != 0 )); then
    _json_fail INTERNAL "删除后 sing-box check 未通过 (rc=$check_rc): $data" "$data" 1
  fi
  emit "$data" "deleted"
}

cmd_server_node() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    schema) cmd_server_node_schema "$@" ;;
    create) cmd_server_node_create "$@" ;;
    remove) cmd_server_node_remove "$@" ;;
    export) cmd_server_node_export "$@" ;;
    set-endpoint) cmd_server_node_set_endpoint "$@" ;;
    "")     _json_fail INVALID_ARGUMENT "缺少 node 子命令 (schema|create|remove|export)" "null" 2 ;;
    *)      _json_fail UNSUPPORTED "server node $sub 未实现" "null" 3 ;;
  esac
}

# ------------------------------------------------------------------ server upgrade
# 契约: handoff/design-2026-12-09/UPGRADE-CONTRACT.md
# 用户原话: "更新内核导致无法运行 → 自动回退 → 明确告诉我是更新导致的 → 有日志 → Web 能看到"
#
# 升级入口**复用本项目既有路径** `conf/core.sh install <ver>`（面板「安装/内核管理 →
# 2) 安装/重装内核」和「4) 版本管理 → 3) 安装指定版本」走的就是它，非交互、零提问）。
# 它自己只做到「新二进制能 check 现有配置 + 能 version」，**不重启服务** —— 所以
# 「重启 + 端到端验证」由本命令负责。VERSION 只哈希 src/，与本命令的 from/to（内核
# 版本，来自 `sing-box version`）无关，本轮不动那套机制。
#
# 三条红线（与契约一致）:
#   1) 先备份再动: 二进制 + config/ + conf/ + systemd 单元，任一失败就不升级(fail-closed);
#   2) 验证只认真实状态: unit 是否 active + config/*.json 逐文件 `check -c` + 配置里
#      声明的端口是否真的在听；任何一项不过 → 回滚 → 再验一次；
#   3) 归因明确: cause="upgrade"，message 里必须写清「已回滚到 <旧版本>」「本次故障由
#      升级导致」「哪一项没过」。
UPGRADE_KEEP=50                                    # 日志滚动保留条数
UPGRADE_STATUS_N=20                                # --status 返回的历史条数
UPGRADE_VERIFY_WAIT="${KCTL_VERIFY_WAIT:-10}"      # 验证等待窗口(秒): 单元/端口起得慢
UPGRADE_INSTALL_TIMEOUT="${KCTL_INSTALL_TIMEOUT:-600}"
UPGRADE_UNIT="${SB_SERVICE:-sing-box.service}"
[[ "$UPGRADE_UNIT" == *.service ]] || UPGRADE_UNIT="$UPGRADE_UNIT.service"
RESTORE_ERR=""
RV_ROK=1; RV_JSON=""; RV_VER=""

# actor 只影响日志里"谁干的"(面板/CLI)，不影响任何判定
_upgrade_actor() { printf '%s' "${KCTL_ACTOR:-${PCC_ACTOR:-cli}}"; }

# 非交互升级入口: 安装根下 conf/core.sh（仓库 checkout 里是 src/conf/core.sh）
_core_sh() {
  local c
  for c in "$ROOT/conf/core.sh" "$ROOT/src/conf/core.sh"; do
    [[ -f "$c" ]] && { printf '%s' "$c"; return 0; }
  done
  return 1
}

# systemd 单元文件路径: 备份/回滚的对象。SB_UNIT_FILE 是显式覆盖（非 systemd 布局 /
# 沙箱测试用），默认按单元名在标准位置找，找不到就退到约定路径。
_upgrade_unit_file() {
  if [[ -n "${SB_UNIT_FILE:-}" ]]; then printf '%s' "$SB_UNIT_FILE"; return 0; fi
  local n="$UPGRADE_UNIT" p
  for p in "/etc/systemd/system/$n" "/lib/systemd/system/$n" "/usr/lib/systemd/system/$n"; do
    [[ -f "$p" ]] && { printf '%s' "$p"; return 0; }
  done
  if command -v systemctl >/dev/null 2>&1; then
    local -a _q=(systemctl show -p FragmentPath "$n")
    command -v timeout >/dev/null 2>&1 && _q=(timeout 5 "${_q[@]}")
    p="$("${_q[@]}" 2>/dev/null | sed -n 's/^FragmentPath=//p' | head -1)"
    [[ -n "$p" && -f "$p" ]] && { printf '%s' "$p"; return 0; }
  fi
  printf '/etc/systemd/system/%s' "$n"
}

_kernel_version() { "$1" version 2>/dev/null | head -1 | awk '{print $3}'; }

# 最新 stable: 复用 core.sh 自己的 sb_latest_version（API + releases/latest 重定向兜底），
# 不在这里重写一份。source 在子 shell 里做，不污染本进程。
_latest_kernel_version() {
  local core_sh; core_sh="$(_core_sh)" || return 0
  (
    export SB_ROOT="$ROOT" SB_CONFIG_DIR="$ROOT/config" SB_OUT_DIR="$ROOT/out" \
           SB_BIN="$ROOT/sing-box" SB_SERVICE="$UPGRADE_UNIT"
    # shellcheck disable=SC1090
    source "$core_sh" >/dev/null 2>&1 || exit 0
    sb_latest_version 2>/dev/null
  ) | head -1 | tr -d '[:space:]' | sed 's/^v//'
}

_upgrade_tag() { printf '%s' "${1:-unknown}" | sed -E 's#[^A-Za-z0-9._-]#_#g' | cut -c1-32; }
_upgrade_backup_dir() {
  printf '%s/backup/upgrade-%s-from-%s-to-%s' "$ROOT" "$(date +%Y%m%d-%H%M%S)" \
    "$(_upgrade_tag "$1")" "$(_upgrade_tag "$2")"
}

# 备份: 二进制 + config/ + conf/ + 单元文件。**任一失败 = 返回 1 = 本次不升级**。
# 成功时 stdout 只打印备份目录（提示一律走 stderr/丢弃），失败时 stdout 必须为空。
_upgrade_backup() {  # $1=bin $2=from $3=to $4=unit 文件 $5=actor
  local bin="$1" from="$2" to="$3" unitf="$4" actor="$5" bdir
  bdir="$(_upgrade_backup_dir "$from" "$to")"
  # 备份里有节点密钥: 目录 0700（-m 只对最深一级生效，所以分两步建）
  mkdir -p "$(dirname "$bdir")" 2>/dev/null || return 1
  [[ -d "$bdir" ]] || mkdir -m 700 "$bdir" 2>/dev/null || return 1
  [[ -d "$bdir" && -f "$bin" ]] || { rm -rf "$bdir" 2>/dev/null; return 1; }
  cp -a "$bin" "$bdir/sing-box" 2>/dev/null || { rm -rf "$bdir" 2>/dev/null; return 1; }
  cp -a "$ROOT/config" "$bdir/config" 2>/dev/null || { rm -rf "$bdir" 2>/dev/null; return 1; }
  cp -a "$ROOT/conf" "$bdir/conf" 2>/dev/null || { rm -rf "$bdir" 2>/dev/null; return 1; }
  if [[ -n "$unitf" && -f "$unitf" ]]; then
    cp -a "$unitf" "$bdir/unit.service" 2>/dev/null || { rm -rf "$bdir" 2>/dev/null; return 1; }
  fi
  # 复核: 三件关键备份真的在盘上，缺一个就当备份失败（宁可这次不升）
  [[ -s "$bdir/sing-box" && -d "$bdir/config" && -d "$bdir/conf" ]] \
    || { rm -rf "$bdir" 2>/dev/null; return 1; }
  python3 - "$bdir" "$bin" "$from" "$to" "$unitf" "$actor" <<'PY' 2>/dev/null || true
import json, os, sys, time
bdir, binp, frm, to, unitf, actor = (list(sys.argv[1:7]) + [""]*6)[:6]
json.dump({"ts": int(time.time()), "from": frm, "to": to, "binary": binp,
           "unit_file": unitf or None, "actor": actor or None},
          open(os.path.join(bdir, "manifest.json"), "w", encoding="utf-8"),
          ensure_ascii=False, indent=2)
PY
  printf '%s' "$bdir"
}

# 还原: 二进制 / config/ / conf/ / 单元文件。
#   * config/ **只覆盖不删除** —— 里面是用户的节点，回滚不许删用户数据；
#   * conf/ 整份回滚（删掉本次新增的、再拷回旧的），与 install.sh restore_scripts 同口径，
#     否则"新版才有的坏文件"会留在旧版 conf 里，下次升级重复同一个失败；
#   * 二进制先写同目录临时文件再 rename，不留下半截文件。
# 失败不抛错，写进 RESTORE_ERR，由调用方决定 ROLLED_BACK / ROLLBACK_FAILED。
_upgrade_restore() {  # $1=备份目录 $2=单元文件 $3=bin
  local bdir="$1" unitf="$2" bin="$3" err=""
  # 运行中的进程握着旧 inode，直接覆盖文件对已跑的进程无效 —— 必须先停
  systemctl stop "$UPGRADE_UNIT" >/dev/null 2>&1 || true
  if [[ -f "$bdir/sing-box" ]]; then
    local t; t="$(dirname "$bin")/.sing-box.restore.$$"
    if cp -a "$bdir/sing-box" "$t" 2>/dev/null && chmod 755 "$t" 2>/dev/null \
       && mv -f "$t" "$bin" 2>/dev/null; then
      :
    else
      rm -f "$t" 2>/dev/null; err+="二进制还原失败; "
    fi
  else
    err+="备份中缺少二进制; "
  fi
  if [[ -d "$bdir/config" ]]; then
    cp -a "$bdir/config/." "$ROOT/config/" 2>/dev/null || err+="config/ 还原失败; "
  else
    err+="备份中缺少 config/; "
  fi
  if [[ -d "$bdir/conf" ]]; then
    local f name
    for f in "$ROOT"/conf/* "$ROOT"/conf/.[!.]*; do
      [[ -e "$f" || -L "$f" ]] || continue
      name="$(basename "$f")"
      [[ -e "$bdir/conf/$name" || -L "$bdir/conf/$name" ]] && continue
      rm -rf "$f" 2>/dev/null || err+="清理本次新增的 conf/$name 失败; "
    done
    cp -a "$bdir/conf/." "$ROOT/conf/" 2>/dev/null || err+="conf/ 还原失败; "
    chmod +x "$ROOT/conf/"*.sh 2>/dev/null || true
  else
    err+="备份中缺少 conf/; "
  fi
  if [[ -f "$bdir/unit.service" && -n "$unitf" ]]; then
    cp -f "$bdir/unit.service" "$unitf" 2>/dev/null || err+="systemd 单元还原失败; "
    systemctl daemon-reload >/dev/null 2>&1 || true
  fi
  RESTORE_ERR="$err"
  [[ -z "$err" ]]
}

_restart_unit() { systemctl restart "$UPGRADE_UNIT" >/dev/null 2>&1; }

# 一次"真实状态"快照。三项判据各自独立取证:
#   unit_active    ← systemctl is-active <unit>（真实 systemd 状态）
#   config_valid   ← 当前二进制逐个 `check -c <file>`（全部 rc=0 才算过）
#   port_listening ← 配置 inbounds[].listen_port 是否真的在监听。/proc/net/{tcp,tcp6,
#                    udp,udp6} 为主（内核状态的唯一真源），ss 兜底，最后才用 TCP
#                    connect 探测（某些容器里 netlink 与 procfs 都被裁掉）。
#                    UDP 在 connect 模式下无法证明，一律记 ports_unprobed，**不据此判失败**。
# 等待窗口内轮询（单元/端口起来需要时间），超时后仍按当前真实状态判。
_verify_snapshot() {  # $1=bin $2=config 目录 $3=unit $4=等待秒数 $5=unit 文件是否存在(1/0)
  python3 - "$1" "$2" "$3" "$4" "${5:-1}" <<'PY'
import glob, json, os, re, shutil, socket, subprocess, sys, time

binp, cdir, unit, wait, has_unit = sys.argv[1:6]
try:
    wait = max(0, int(wait or 0))
except Exception:
    wait = 0                          # KCTL_VERIFY_WAIT 写错不许把验证脚本搞崩（崩=假失败）
QUIC = ("hysteria2", "tuic")          # 这两个 inbounds 是 UDP/QUIC 监听

def run(a, t=15):
    try:
        p = subprocess.run(a, capture_output=True, text=True, timeout=t)
        return p.returncode, ((p.stdout or "") + (p.stderr or ""))
    except Exception as exc:
        return 127, "{}: {}".format(type(exc).__name__, exc)

def declared():
    """[(port, {family}, [probe 地址])]，family ∈ tcp|udp"""
    out, seen = [], {}
    for f in sorted(glob.glob(os.path.join(cdir, "*.json"))):
        try:
            doc = json.load(open(f, encoding="utf-8"))
        except Exception:
            continue
        for ib in (doc.get("inbounds") or []):
            if not isinstance(ib, dict):
                continue
            port = ib.get("listen_port")
            if not isinstance(port, int) or not (0 < port < 65536):
                continue
            fam = "udp" if str(ib.get("type", "")) in QUIC else "tcp"
            listen = str(ib.get("listen") or "").strip()
            addrs = [listen] if listen and listen not in ("0.0.0.0", "::", "[::]") \
                    else ["127.0.0.1", "::1"]
            if port in seen:
                seen[port]["families"].add(fam)
                seen[port]["addrs"].extend(a for a in addrs if a not in seen[port]["addrs"])
                continue
            rec = {"families": {fam}, "addrs": list(addrs)}
            seen[port] = rec
            out.append((port, rec["families"], rec["addrs"]))
    return out

def proc_ports():
    found, readable = set(), False
    for name in ("tcp", "tcp6", "udp", "udp6"):
        try:
            data = open("/proc/net/" + name, encoding="ascii", errors="ignore").read()
        except Exception:
            continue
        readable = True
        if not data.strip():
            continue
        udp = name.startswith("udp")
        for ln in data.splitlines()[1:]:
            f = ln.split()
            if len(f) < 4:
                continue
            if not udp and f[3] != "0A":        # TCP 只认 LISTEN
                continue
            try:
                port = int(f[1].rsplit(":", 1)[1], 16)
            except Exception:
                continue
            if port:
                found.add(port)
    # 真实内核的 /proc/net/tcp 至少有表头；全空说明这份 procfs 不可信（容器/沙箱）
    return found if (readable and found) else None

def ss_ports():
    if not shutil.which("ss"):
        return None
    rc, out = run(["ss", "-tulnH"], 8)
    if rc != 0 or not out.strip():
        return None
    ports = set()
    for ln in out.splitlines():
        # 本地地址是**第一个带数字端口的 token**（Netid/State/队列列都不带 ":"，
        # peer 列的端口是 "*"），不写死列号，跨 ss 版本更稳。
        for tok in ln.split():
            m = re.search(r":(\d+)$", tok)
            if m:
                ports.add(int(m.group(1)))
                break
    return ports or None

def connect_ports(wanted):
    """最后兜底: 对 TCP 端口做真实握手。refused=明确没在听, 超时=无法判定。"""
    listening, dead, unknown = set(), set(), set()
    for port, fams, addrs in wanted:
        if "tcp" not in fams:
            unknown.add(port)                  # UDP 无法用 connect 证明
            continue
        verdict = "unknown"
        for a in addrs:
            try:
                c = socket.create_connection((a.strip("[]"), port), timeout=0.5)
                c.close()
                verdict = "open"
                break
            except ConnectionRefusedError:
                if verdict != "open":
                    verdict = "refused"
            except OSError:
                continue                       # 不可达/超时: 不下结论
        if verdict == "open":
            listening.add(port)
        elif verdict == "refused":
            dead.add(port)
        else:
            unknown.add(port)
    return listening, dead, unknown

wanted = declared()

def snapshot_ports():
    proc = proc_ports()
    if proc is not None:
        return proc, [p for p, _f, _a in wanted if p not in proc], [], "proc"
    ss = ss_ports()
    if ss is not None:
        return ss, [p for p, _f, _a in wanted if p not in ss], [], "ss"
    listening, dead, unknown = connect_ports(wanted)
    return (listening,
            [p for p, _f, _a in wanted if p in dead],
            [p for p, _f, _a in wanted if p in unknown],
            "connect")

checked, fails = 0, []
files = sorted(glob.glob(os.path.join(cdir, "*.json")))
if not (os.path.isfile(binp) and os.access(binp, os.X_OK)):
    checked = len(files)
    fails = [{"file": "sing-box", "output_tail": "内核二进制缺失或不可执行: " + binp}]
else:
    for f in files:
        checked += 1
        rc, out = run([binp, "check", "-c", f], 30)
        if rc != 0:
            fails.append({"file": os.path.basename(f), "output_tail": out.strip()[-400:]})

def is_active():
    rc, out = run(["systemctl", "is-active", unit], 8)
    st = (out.strip().splitlines() or ["unknown"])[0].strip() or "unknown"
    return st, (rc == 0 and st == "active")

status, active = is_active()
listening, missing, unprobed, psrc = snapshot_ports()
if wait:
    deadline = time.time() + wait
    while (not active or missing) and time.time() < deadline:
        time.sleep(1)
        status, active = is_active()
        listening, missing, unprobed, psrc = snapshot_ports()

unit_ok, note = active, ""
if not has_unit or has_unit == "0":
    # 非 systemd 安装（没有单元文件）: 单元这项不适用，但必须显式标出来，不冒充"验过"
    unit_ok, note = True, "no systemd unit file: unit check not applicable"

doc = {
    "unit": unit, "unit_active": bool(unit_ok), "unit_status": status,
    "port_listening": not missing,
    "ports_declared": [p for p, _f, _a in wanted],
    "ports_missing": missing, "ports_probe": psrc,
    "config_valid": not fails, "config_checked": checked,
    "cmd": "sing-box check -c <file>",
}
if unprobed:
    doc["ports_unprobed"] = unprobed
    doc["ports_unprobed_reason"] = "本机拿不到 /proc/net 与 ss，UDP 端口无法判定（未据此判失败）"
if fails:
    doc["config_failures"] = fails
if note:
    doc["unit_check"] = "not_applicable"
print(json.dumps(doc, ensure_ascii=False))
PY
}

_verify_ok() {  # $1=verify JSON -> 0 = 三项全过
  python3 -c 'import json,sys
try: d = json.loads(sys.argv[1])
except Exception: sys.exit(1)
sys.exit(0 if (d.get("unit_active") is True and d.get("port_listening") is True
               and d.get("config_valid") is True) else 1)' "${1:-}"
}

# 把 verify JSON 翻成人话（失败判据），message 里必须能看出"哪项没过"。
# 三项全过时输出空串 —— 调用方据此不该再报"回滚失败"。
_verify_cause() {
  python3 - "${1:-{\}}" <<'PY'
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception:
    print("验证结果不可解析")
    sys.exit(0)
if d.get("unit_active") is True and d.get("port_listening") is True \
        and d.get("config_valid") is True:
    print("")
    sys.exit(0)
parts = []
if not d.get("config_valid"):
    fl = d.get("config_failures") or []
    names = ",".join(str(x.get("file")) for x in fl[:3])
    parts.append("配置 check 未通过 %d/%d%s"
                 % (len(fl), d.get("config_checked", 0), (" (" + names + ")") if names else ""))
if not d.get("unit_active"):
    parts.append("systemd 单元 %s 未 active (状态: %s)" % (d.get("unit"), d.get("unit_status")))
miss = d.get("ports_missing") or []
if miss:
    parts.append("配置声明的端口未在监听: %s" % ",".join(str(p) for p in miss))
un = d.get("ports_unprobed") or []
if un and parts:
    parts.append("(另有端口无法判定: %s)" % ",".join(str(p) for p in un))
print("; ".join(parts) or "未知原因")
PY
}

# 日志: <安装根>/upgrade-history.jsonl，每次尝试一行，滚动保留最近 50 条。
# 写临时文件再 rename，避免并发追加写出半行；坏行跳过（`永不清空` 指不主动清历史，
# 不是把解析不了的行也供起来）。
_journal_append() {  # $1=日志路径 $2=记录 JSON
  python3 - "$1" "$2" "$UPGRADE_KEEP" <<'PY'
import json, os, sys
path, rec, keep = sys.argv[1], sys.argv[2], int(sys.argv[3])
try:
    obj = json.loads(rec)
except Exception:
    sys.exit(3)
lines = []
if os.path.isfile(path):
    for ln in open(path, encoding="utf-8", errors="replace"):
        ln = ln.strip()
        if not ln:
            continue
        try:
            json.loads(ln)
            lines.append(ln)
        except Exception:
            continue
lines.append(json.dumps(obj, ensure_ascii=False, separators=(",", ":")))
lines = lines[-keep:]
tmp = os.path.join(os.path.dirname(path) or ".", ".upgrade-history.new.%d" % os.getpid())
with open(tmp, "w", encoding="utf-8") as f:
    f.write("\n".join(lines) + "\n")
os.replace(tmp, path)
PY
}

# 小工具: 由 k/v 拼一个 JSON 对象。v 前缀 j:=JSON literal，s:=字符串，无前缀=自动。
_kv_json() {
  python3 - "$@" <<'PY'
import json, sys
a = sys.argv[1:]
out = {}
for i in range(0, len(a) - 1, 2):
    k, v = a[i], a[i + 1]
    if v.startswith("j:"):
        try: out[k] = json.loads(v[2:])
        except Exception: out[k] = None
    elif v.startswith("s:"):
        out[k] = v[2:]
    else:
        try: out[k] = json.loads(v)
        except Exception: out[k] = v
print(json.dumps(out, ensure_ascii=False))
PY
}

_upgrade_record() {  # ts from to state cause actor backup verify extra
  python3 - "$@" <<'PY'
import json, sys
ts, frm, to, state, cause, actor, backup, verify, extra = \
    (list(sys.argv[1:10]) + [""] * 9)[:9]
def j(s):
    if not s:
        return None
    try:
        return json.loads(s)
    except Exception:
        return None
rec = {}
e = j(extra)
if isinstance(e, dict):
    rec.update(e)          # 附加字段（rolled_back_to / verify_after_rollback / restored …）
# 契约字段最后写入: extra 里同名的键不许覆盖它们（cause 必须保留完整判据）
rec.update({"ts": int(ts or 0), "from": frm or None, "to": to or None,
            "state": state or "failed", "cause": cause or "",
            "verify": j(verify), "backup": backup or None, "actor": actor or "cli"})
print(json.dumps(rec, ensure_ascii=False, separators=(",", ":")))
PY
}

_upgrade_data() {  # kernel from to state backup steps verify extra journal entry unit
  python3 - "$@" <<'PY'
import json, sys
(kernel, frm, to, state, backup, steps, verify, extra, journal, entry, unit) = \
    (list(sys.argv[1:12]) + [""] * 11)[:11]
def j(s):
    if not s:
        return None
    try:
        return json.loads(s)
    except Exception:
        return None
d = {"kernel": kernel or "sing-box", "from": frm or None, "to": to or None,
     "state": state or "failed", "backup": backup or None,
     "steps": j(steps) or [], "verify": j(verify), "journal": journal or None,
     "unit": unit or None, "entry": entry or None}
e = j(extra)
if isinstance(e, dict):
    d.update(e)
print(json.dumps(d, ensure_ascii=False, separators=(",", ":")))
PY
}

_upgrade_status_doc() {  # $1=journal $2=current $3=unit $4=历史条数
  python3 - "$@" <<'PY'
import json, os, sys
path, cur, unit, n = (list(sys.argv[1:5]) + [""] * 4)[:4]
n = int(n or 20)
recs = []
if path and os.path.isfile(path):
    for ln in open(path, encoding="utf-8", errors="replace"):
        ln = ln.strip()
        if not ln:
            continue
        try:
            recs.append(json.loads(ln))
        except Exception:
            continue
print(json.dumps({"kernel": "sing-box", "current": cur or None,
                  "unit": unit or None, "last": recs[-1] if recs else None,
                  "history": recs[-n:], "journal": path or None}, ensure_ascii=False))
PY
}

_upgrade_dryrun_data() {  # from to unit plan core_sh journal source reason
  python3 - "$@" <<'PY'
import json, sys
frm, to, unit, plan, core_sh, journal, source, reason = \
    (list(sys.argv[1:9]) + [""] * 8)[:8]
print(json.dumps({
    "kernel": "sing-box", "from": frm or None, "to": to or None,
    "state": "dry_run", "can_upgrade": bool(to) and frm != to, "noop": frm == to,
    "would_restart": [unit] if unit else [], "backup_dir": plan or None,
    "entry": core_sh or None, "journal": journal or None,
    "source": source or None, "reason": reason or "",
    "steps": ["backup", "install", "restart", "verify"],
}, ensure_ascii=False))
PY
}

# 回滚 + 重启 + 再验一次，结果放全局 RV_*（供两条失败分支共用）
# RV_ROK = 1 表示"还原动作本身没有出错"（_upgrade_restore 成功时返回 0，这里翻成正向标记）
_upgrade_rollback_try() {  # $1=bdir $2=unitf $3=bin $4=cdir $5=hasunit
  if _upgrade_restore "$1" "$2" "$3"; then RV_ROK=1; else RV_ROK=0; fi
  _restart_unit
  RV_JSON="$(_verify_snapshot "$3" "$4" "$UPGRADE_UNIT" "$UPGRADE_VERIFY_WAIT" "$5")"
  RV_VER="$(_kernel_version "$3")"
  return 0
}

cmd_server_upgrade() {
  local to="" dry=0 st=0
  while (( $# )); do
    case "$1" in
      --to)      _need_value --to "$#" "${2:-}"; to="$2"; shift 2 ;;
      --dry-run) dry=1; shift ;;
      --status)  st=1; shift ;;
      --json)    shift ;;
      *) _json_fail INVALID_ARGUMENT \
           "未知参数: $1（用法: server upgrade [--to <ver>] [--dry-run] [--status] [--json]）" "null" 2 ;;
    esac
  done

  [[ "$(detect_role)" == "client" ]] \
    && _json_fail UNSUPPORTED "客户端角色不支持内核升级（server upgrade 只用于服务端）" "null" 3
  # 动内核 = 动 systemd + 覆盖安装根，非 root 只会把机器留在半新状态；
  # 与其"失败→回滚→回滚也失败"，不如在动手之前就拒绝（什么都不碰）。
  (( ${EUID:-0} == 0 )) || _json_fail INTERNAL \
    "内核升级需要 root 权限（当前 uid=${EUID:-?}），未做任何改动" \
    '{"need":"root","changed":false}' 1

  local journal="$ROOT/upgrade-history.jsonl"
  local unit="$UPGRADE_UNIT"
  local unitf; unitf="$(_upgrade_unit_file)"
  local hasunit=0; [[ -f "$unitf" ]] && hasunit=1
  local bin="" cur=""
  bin="$(bin_path)" || bin=""
  [[ -n "$bin" ]] && cur="$(_kernel_version "$bin")"

  # ---- --status: 只读日志，不执行任何动作 ----
  if (( st )); then
    (( dry )) && _json_fail INVALID_ARGUMENT "--status 只读升级日志，不能与 --dry-run 同时使用" "null" 2
    [[ -n "$to" ]] && _json_fail INVALID_ARGUMENT "--status 只读升级日志，不能与 --to 同时使用" "null" 2
    emit "$(_upgrade_status_doc "$journal" "$cur" "$unit" "$UPGRADE_STATUS_N")" "ok"
    return 0
  fi

  [[ -d "$ROOT/config" ]] || _json_fail UNSUPPORTED "未安装服务端组件（缺少 config/）" "null" 3
  [[ -n "$bin" && -x "$bin" ]] || _json_fail DEPENDENCY_MISSING \
    "未找到可执行的 sing-box 内核二进制（先安装内核再升级）" '{"missing":"sing-box"}' 7
  local core_sh=""; core_sh="$(_core_sh)" || core_sh=""
  [[ -n "$core_sh" ]] || _json_fail UNSUPPORTED \
    "本机没有可用的非交互内核升级入口（缺 conf/core.sh）" \
    '{"missing":"conf/core.sh","expected_entry":"bash conf/core.sh install <ver>"}' 3

  local from; from="$(_kernel_version "$bin")"
  [[ -n "$from" ]] || _json_fail DEPENDENCY_MISSING \
    "无法读取当前内核版本（$bin version 无输出），拒绝在不知道现状时升级" "null" 7

  # ---- 目标版本: --to 指定 / 否则查最新 stable ----
  local source="argv"
  if [[ -n "$to" ]]; then
    to="${to#v}"; to="${to//[[:space:]]/}"
    [[ "$to" =~ ^[0-9][0-9A-Za-z.+_-]*$ ]] \
      || _json_fail INVALID_ARGUMENT "版本号不合法: $to（例: 1.14.1）" "null" 2
  else
    source="latest"
    to="$(_latest_kernel_version)"
    if [[ -z "$to" ]]; then
      if (( dry )); then
        emit "$(_upgrade_dryrun_data "$from" "" "$unit" "" "$core_sh" "$journal" "$source" \
                "无法查询最新稳定版（网络/curl/jq 不可用），请用 --to 指定版本")" "dry-run"
        return 0
      fi
      _json_fail DEPENDENCY_MISSING \
        "无法查询最新稳定版内核（网络/curl/jq 不可用），请用 --to 指定版本" "null" 7
    fi
  fi
  local cdir; cdir="$(cd "$ROOT/config" && pwd)"

  # ---- --dry-run: 只报告能不能升、当前/目标、会重启什么，不动任何东西 ----
  if (( dry )); then
    local plan reason=""
    plan="$(_upgrade_backup_dir "$from" "$to")"
    [[ "$from" == "$to" ]] && reason="当前已是 $to"
    emit "$(_upgrade_dryrun_data "$from" "$to" "$unit" "$plan" "$core_sh" "$journal" "$source" "$reason")" \
      "dry-run"
    return 0
  fi

  if [[ "$from" == "$to" ]]; then
    emit "$(_upgrade_data sing-box "$from" "$to" "ok" "" '[]' "" \
            "$(_kv_json noop j:true reason "s:当前已是目标版本 $to")" \
            "$journal" "$core_sh" "$unit")" \
      "当前已是 $to，无需升级"
    return 0
  fi

  local actor ts bdir
  actor="$(_upgrade_actor)"; ts="$(date +%s)"

  # ---- 1) 备份（fail-closed: 备份不全就不升级）----
  if ! bdir="$(_upgrade_backup "$bin" "$from" "$to" "$unitf" "$actor")" || [[ -z "$bdir" ]]; then
    bdir=""
    _journal_append "$journal" \
      "$(_upgrade_record "$ts" "$from" "$to" "failed" \
          "backup failed: 备份不完整, 已放弃升级(fail-closed)" "$actor" "" "" "")"
    _json_fail INTERNAL "备份失败，未执行升级（fail-closed：没有完整备份就不动内核）" \
      "$(_upgrade_data sing-box "$from" "$to" "failed" "" '["backup"]' "" \
          "$(_kv_json cause s:backup)" "$journal" "$core_sh" "$unit")" 1
  fi

  # ---- 2) 升级（复用 core.sh install，非交互）----
  local ilog="$ROOT/.upgrade-install.$$.log" irc=0
  local -a icmd=(env SB_ROOT="$ROOT" SB_CONFIG_DIR="$ROOT/config" SB_OUT_DIR="$ROOT/out" \
                 SB_BIN="$bin" SB_SERVICE="$unit" bash "$core_sh" install "$to")
  command -v timeout >/dev/null 2>&1 && icmd=(timeout "$UPGRADE_INSTALL_TIMEOUT" "${icmd[@]}")
  ( cd "$ROOT" && exec "${icmd[@]}" ) </dev/null >"$ilog" 2>&1 || irc=$?
  local itail; itail="$(tail -c 600 "$ilog" 2>/dev/null | tr '\n' ' ' | tr -s ' ' | cut -c1-400)"
  rm -f "$ilog"
  (( irc == 124 )) && itail="安装超时(>${UPGRADE_INSTALL_TIMEOUT}s) $itail"
  local now; now="$(_kernel_version "$bin")"

  # ---- 升级没落地 / 中途失败：现场恢复 + 验证，绝不把"没升成"说成"升成了" ----
  if (( irc != 0 )) || [[ "$now" != "$to" ]]; then
    local icause="core.sh install 未完成 (rc=$irc, 当前版本=${now:-未知}, 目标 $to)"
    [[ -n "$itail" ]] && icause="$icause: $itail"
    _upgrade_rollback_try "$bdir" "$unitf" "$bin" "$cdir" "$hasunit"
    local rvj="${RV_JSON:-null}" rver="${RV_VER:-}"
    if (( RV_ROK )) && _verify_ok "$rvj"; then
      _journal_append "$journal" \
        "$(_upgrade_record "$ts" "$from" "$to" "failed" "$icause; 现场已恢复" \
            "$actor" "$bdir" "$rvj" "$(_kv_json cause s:install restored j:true)")"
      _json_fail DEPENDENCY_MISSING \
        "升级未完成（下载/安装失败：$icause），现场已恢复：${rver:-$from} 仍在运行，本次没有升成" \
        "$(_upgrade_data sing-box "$from" "$to" "failed" "$bdir" \
            '["backup","install","restore","verify"]' "$rvj" \
            "$(_kv_json cause s:install restored j:true)" "$journal" "$core_sh" "$unit")" 7
    fi
    local rcause; rcause="$(_verify_cause "$rvj")"
    [[ -n "${RESTORE_ERR:-}" ]] && rcause="${rcause:+$rcause; }还原错误: ${RESTORE_ERR%; }"
    [[ -z "$rcause" ]] && rcause="还原动作未完整执行"
    _journal_append "$journal" \
      "$(_upgrade_record "$ts" "$from" "$to" "failed" "$icause; 恢复失败: $rcause" \
          "$actor" "$bdir" "$rvj" "$(_kv_json cause s:upgrade restored j:false restore_errors "s:${RESTORE_ERR%; }")")"
    _json_fail ROLLBACK_FAILED \
      "升级失败且现场未能恢复（$rcause），需要人工介入：备份在 $bdir，可手工拷回后 systemctl restart $unit。本次故障由升级导致" \
      "$(_upgrade_data sing-box "$from" "$to" "failed" "$bdir" \
          '["backup","install","restore","verify"]' "$rvj" \
          "$(_kv_json cause s:upgrade restored j:false restore_errors "s:${RESTORE_ERR%; }")" "$journal" "$core_sh" "$unit")" 1
  fi

  # ---- 3) 重启 + 验证（真实状态）----
  _restart_unit
  local vj; vj="$(_verify_snapshot "$bin" "$cdir" "$unit" "$UPGRADE_VERIFY_WAIT" "$hasunit")"
  if _verify_ok "$vj"; then
    _journal_append "$journal" \
      "$(_upgrade_record "$ts" "$from" "$to" "ok" "" "$actor" "$bdir" "$vj" "")"
    # 没有 systemd 单元时不能顺口说"单元 active"（N 场景）—— 按 verify 的实际口径写
    local ucheck okmsg
    ucheck="$(python3 -c 'import json,sys
try: print(json.loads(sys.argv[1]).get("unit_check","") or "")
except Exception: print("")' "$vj")"
    okmsg="已升级到 $to（$from → $to）：systemd 单元 active、配置声明的端口在听、配置 check 通过"
    if [[ "$ucheck" == "not_applicable" ]]; then
      okmsg="已升级到 $to（$from → $to）：本机无 systemd 单元（跳过单元检查）、配置声明的端口在听、配置 check 通过"
    fi
    emit "$(_upgrade_data sing-box "$from" "$to" "ok" "$bdir" \
            '["backup","install","restart","verify"]' "$vj" \
            "$(_kv_json cause j:null)" "$journal" "$core_sh" "$unit")" "$okmsg"
    return 0
  fi

  # ---- 4) 验证不过 → 回滚 → 再验一次 ----
  local upcause; upcause="$(_verify_cause "$vj")"
  _upgrade_rollback_try "$bdir" "$unitf" "$bin" "$cdir" "$hasunit"
  local rvj="${RV_JSON:-null}" rver="${RV_VER:-}"
  if (( RV_ROK )) && _verify_ok "$rvj"; then
    _journal_append "$journal" \
      "$(_upgrade_record "$ts" "$from" "$to" "rolled_back" "upgrade: $upcause" \
          "$actor" "$bdir" "$vj" \
          "$(_kv_json cause s:upgrade rolled_back_to "s:${rver:-$from}" \
              verify_after_rollback "j:$rvj")")"
    # message 三件事: ①已回滚到 <旧版本> ②本次故障由升级导致 ③哪项没过
    _json_fail ROLLED_BACK \
      "升级到 $to 后服务未通过验证，已回滚到 ${rver:-$from}；本次故障由升级导致（升级后 $upcause）" \
      "$(_upgrade_data sing-box "$from" "$to" "rolled_back" "$bdir" \
          '["backup","install","restart","verify","rollback","restart_after_rollback","verify_after_rollback"]' \
          "$vj" \
          "$(_kv_json cause s:upgrade rolled_back_to "s:${rver:-$from}" \
              verify_after_rollback "j:$rvj")" \
          "$journal" "$core_sh" "$unit")" 1
  fi
  local rcause; rcause="$(_verify_cause "$rvj")"
  [[ -n "${RESTORE_ERR:-}" ]] && rcause="${rcause:+$rcause; }还原错误: ${RESTORE_ERR%; }"
  [[ -z "$rcause" ]] && rcause="还原动作未完整执行（详见升级日志）"
  _journal_append "$journal" \
    "$(_upgrade_record "$ts" "$from" "$to" "failed" \
        "upgrade: $upcause; rollback failed: $rcause" "$actor" "$bdir" "$rvj" \
        "$(_kv_json cause s:upgrade rollback_ok j:false \
            verify_after_rollback "j:$rvj")")"
  _json_fail ROLLBACK_FAILED \
    "回滚后服务仍不可用（$rcause），需要人工介入：已还原备份 $bdir 仍未恢复，请手工检查 journalctl -u $unit。本次故障由升级导致" \
    "$(_upgrade_data sing-box "$from" "$to" "failed" "$bdir" \
        '["backup","install","restart","verify","rollback","restart_after_rollback","verify_after_rollback"]' \
        "$vj" \
        "$(_kv_json cause s:upgrade rollback_ok j:false version_after_rollback "s:${rver:-}" \
            restore_errors "s:${RESTORE_ERR%; }" verify_after_rollback "j:$rvj")" \
        "$journal" "$core_sh" "$unit")" 1
}

# ------------------------------------------------------------------ 分发
CMD="${1:-}"; shift || true

case "$CMD" in
  version)      cmd_version ;;
  capabilities) cmd_capabilities ;;
  status)
    role=""
    if [[ ${1:-} == "--role" ]]; then
      _need_value --role "$#" "${2:-}"
      role="$2"; shift 2
    fi
    cmd_status "${role:-}" ;;
  client)
    sub="${1:-}"; shift || true
    case "$sub" in
      list)    cmd_client_list ;;
      import)  cmd_client_import "$@" ;;
      remove)  cmd_client_remove "$@" ;;
      check)   cmd_client_action check ;;
      apply)   cmd_client_apply ;;
      "")      _json_fail INVALID_ARGUMENT "缺少 client 子命令" "null" 2 ;;
      *)       _json_fail UNSUPPORTED "client $sub 未实现" "null" 3 ;;
    esac ;;
  server)
    sub="${1:-}"; shift || true
    case "$sub" in
      nodes)  cmd_server_nodes ;;
      config) cmd_server_config "$@" ;;
      node)   cmd_server_node "$@" ;;
      stats)  cmd_server_stats "$@" ;;
      upgrade) cmd_server_upgrade "$@" ;;
      firewall) cmd_server_firewall "$@" ;;
      "")     _json_fail INVALID_ARGUMENT "缺少 server 子命令" "null" 2 ;;
      *)      _json_fail UNSUPPORTED "server $sub 未实现" "null" 3 ;;
    esac ;;
  service) cmd_service "${1:-status}" ;;
  ""|"-h"|"--help") echo "用法: kctl.sh {version|capabilities|status|client|server|service} ..." >&2
                    [[ "$JSON" == "1" ]] && _json_fail INVALID_ARGUMENT "缺少命令" "null" 2
                    exit 2 ;;
  *) _json_fail UNSUPPORTED "未知命令: $CMD" "null" 3 ;;
esac
