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
#   kctl.sh server node create --proto <id> --port <N> [--domain D] [--json]
#                                 [--cert reality|self] [--prefix P] [--flow vision|none]
#                                 [--server-addr <ADDR|auto>]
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
  # 只能报 supported=false, 否则调用方会拿到一个必然失败的命令)
  local cr="false" crr="未安装服务端组件" crp="[]" _bin _mod
  if [[ "$srv" == "true" ]]; then
    crr="未安装 sing-box 内核或协议模块"
    _bin="$(bin_path)" || _bin="$ROOT/sing-box"
    _mod="$ROOT/conf/vless.sh"; [[ -f "$_mod" ]] || _mod="$ROOT/src/conf/vless.sh"
    if [[ -x "$_bin" && -f "$_mod" ]]; then cr="true"; crr=""; crp='["vless"]'; fi
  fi
  # server.config.validate: 需要服务端组件 + config/ 目录 + 可执行内核（单文件 check）
  # server.node.export:   只需要 config/ 目录（纯读文件名/端口，不跑内核）
  local vok="false" eok="false" vrr="未安装服务端组件" err="未安装服务端组件"
  if [[ "$srv" == "true" && -d "$ROOT/config" ]]; then
    eok="true"; err=""
    _bin="$(bin_path)" || _bin="$ROOT/sing-box"
    if [[ -x "$_bin" ]]; then vok="true"; vrr=""
    else vrr="未找到可执行的 sing-box 内核二进制"; fi
  fi
  emit "$(python3 - "$role" "$imp" "$list" "$rem" "$srv" "$SCHEMA" "$CLIENT_ROOT_DIR" \
            "$cr" "$crr" "$crp" "$vok" "$vrr" "$eok" "$err" <<'PY'
import json, sys
(role, imp, lst, rem, srv, schema, croot, cr, crr, crp,
 vok, vrr, eok, err) = sys.argv[1:15]
b = (lambda s: s == "true")
crp = json.loads(crp) if crp else []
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

# ------------------------------------------------------------------ server node create
# 非交互建节点。这里只做四件事:
#   1) 校验参数 (proto / port / domain / prefix / cert)
#   2) 把每个问题的答案塞进 SB_ARG_* 环境变量, 调本项目**已有**的
#      conf/<proto>.sh add_config (stdin 接 /dev/null) —— 不重写任何协议逻辑,
#      写后校验 (backup → write_config → sb_check → 失败 rm -f) 也原样走它
#   3) 从**落盘产物**里读回 tag / port / 路径 (不猜文件名, 不解析脚本输出)
#   4) 输出单行 JSON
# 退出码按 PCC 契约: 0 OK / 2 参数 / 3 不支持 / 4 冲突 / 1 内部 / 6 超时
# (注意: 本命令的 CONFLICT=4、TIMEOUT=6 与文件头那份旧码表不同 —— 契约优先)
CREATE_PROTOS=(vless)                # 当前实测通过的协议; 其它一律 UNSUPPORTED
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

cmd_server_node_create() {
  local proto="" port="" domain="" prefix="SB" cert="reality" flow="vision" saddr="auto"
  while (( $# )); do
    case "$1" in
      --proto)       _need_value --proto "$#" "${2:-}";       proto="${2,,}"; shift 2 ;;
      --port)        _need_value --port "$#" "${2:-}";        port="$2";       shift 2 ;;
      --domain)      _need_value --domain "$#" "${2:-}";      domain="$2";     shift 2 ;;
      --prefix)      _need_value --prefix "$#" "${2:-}";      prefix="$2";     shift 2 ;;
      --cert)        _need_value --cert "$#" "${2:-}";        cert="${2,,}";   shift 2 ;;
      --flow)        _need_value --flow "$#" "${2:-}";        flow="${2,,}";   shift 2 ;;
      --server-addr) _need_value --server-addr "$#" "${2:-}"; saddr="$2";      shift 2 ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2 ;;
    esac
  done

  # ---- 参数校验 (全部在动手之前) ----
  [[ -n "$proto" ]] || _json_fail INVALID_ARGUMENT "缺少 --proto" "null" 2
  local ok_proto="false" p
  for p in "${CREATE_PROTOS[@]}"; do [[ "$p" == "$proto" ]] && ok_proto="true"; done
  if [[ "$ok_proto" != "true" ]]; then
    _json_fail UNSUPPORTED "协议 $proto 尚未支持非交互创建 (已支持: ${CREATE_PROTOS[*]})" \
      "{\"protocols\":[\"${CREATE_PROTOS[0]}\"]}" 3
  fi
  [[ "$(detect_role)" != "client" ]] || _json_fail UNSUPPORTED "当前实例是客户端角色，不能建服务端节点" "null" 3

  if [[ -n "$port" ]]; then
    [[ "$port" =~ ^[0-9]+$ ]] || _json_fail INVALID_ARGUMENT "端口必须是数字: $port" "null" 2
    (( 10#$port >= 1024 && 10#$port <= 65535 )) \
      || _json_fail INVALID_ARGUMENT "端口范围 1024-65535: $port" "null" 2
    port=$(( 10#$port ))
    if _create_port_busy "$port"; then
      _json_fail CONFLICT "端口 $port 已被占用" "{\"port\":$port}" 4
    fi
  fi
  if [[ -n "$domain" ]]; then
    [[ "$domain" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && "$domain" == *.* ]] \
      || _json_fail INVALID_ARGUMENT "域名不合法: $domain" "null" 2
  fi
  [[ "$prefix" =~ ^[A-Za-z0-9._-]+$ ]] \
    || _json_fail INVALID_ARGUMENT "节点前缀只允许字母/数字/._-: $prefix" "null" 2
  case "$cert" in reality|self) ;; *) _json_fail INVALID_ARGUMENT "--cert 只支持 reality|self: $cert" "null" 2 ;; esac
  case "$flow" in vision|none) ;; *) _json_fail INVALID_ARGUMENT "--flow 只支持 vision|none: $flow" "null" 2 ;; esac
  if [[ "$saddr" != "auto" ]]; then
    [[ "$saddr" =~ ^[0-9A-Fa-f:.]+$ ]] || _json_fail INVALID_ARGUMENT "服务器地址不合法: $saddr" "null" 2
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

  # ---- 调已有 add_config (SB_ARG_* 参数层) ----
  local log before after rc=0 newf tag port_out cfg
  log=$(mktemp); before=$(mktemp); after=$(mktemp)
  find "$ROOT/config" -maxdepth 1 -name "$proto-*.json" -printf '%f\n' 2>/dev/null | sort >"$before"

  local -a env_args=(
    "SB_ROOT=$ROOT" "SB_CONFIG_DIR=$ROOT/config" "SB_OUT_DIR=$ROOT/out"
    "SB_BACKUP_DIR=$ROOT/backup" "SB_BIN=$bin" "SB_SERVICE=sing-box"
    "SB_ARG_CERT=$cert" "SB_ARG_TRANSPORT=tcp" "SB_ARG_ACCESS_MODE=direct"
    "SB_ARG_FLOW=$flow" "SB_ARG_MUX=0" "SB_ARG_FRAGMENT=0" "SB_ARG_ECH=0"
    "SB_ARG_UTLS_FP=chrome" "SB_ARG_PRESET=none" "SB_ARG_SERVER_ADDR=$saddr"
    "SB_ARG_SERVER_NAME=$prefix" "SB_NO_NAME_PROMPT=1"
  )
  [[ -n "$port" ]]   && env_args+=("SB_ARG_PORT=$port")
  [[ -n "$domain" ]] && env_args+=("SB_ARG_DOMAIN=$domain")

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
  for p in "${new_files[@]}"; do news+=("$ROOT/config/$p"); done

  if (( rc == 124 )); then
    # 超时 = 本次创建没有完成 (客户端产物可能只写了一半), 新增分片一律回滚,
    # 不给调用方留一个"报失败了却真存在"的幽灵节点。
    for cfg in "${news[@]}"; do rm -f "$cfg"; done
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
  emit "$(python3 - "$proto" "$tag" "$port_out" "$cfg" <<'PY'
import json, sys
proto, tag, port, path = sys.argv[1:5]
print(json.dumps({"kernel": "sing-box", "node": tag, "protocol": proto,
                  "port": int(port), "config": path}, ensure_ascii=False))
PY
)" "created"
}

cmd_server_node() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    create) cmd_server_node_create "$@" ;;
    export) cmd_server_node_export "$@" ;;
    "")     _json_fail INVALID_ARGUMENT "缺少 node 子命令 (create|export)" "null" 2 ;;
    *)      _json_fail UNSUPPORTED "server node $sub 未实现" "null" 3 ;;
  esac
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
      "")     _json_fail INVALID_ARGUMENT "缺少 server 子命令" "null" 2 ;;
      *)      _json_fail UNSUPPORTED "server $sub 未实现" "null" 3 ;;
    esac ;;
  service) cmd_service "${1:-status}" ;;
  ""|"-h"|"--help") echo "用法: kctl.sh {version|capabilities|status|client|server|service} ..." >&2
                    [[ "$JSON" == "1" ]] && _json_fail INVALID_ARGUMENT "缺少命令" "null" 2
                    exit 2 ;;
  *) _json_fail UNSUPPORTED "未知命令: $CMD" "null" 3 ;;
esac
