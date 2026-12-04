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
  emit "$(python3 - "$role" "$imp" "$list" "$rem" "$srv" "$SCHEMA" "$CLIENT_ROOT_DIR" <<'PY'
import json, sys
role, imp, lst, rem, srv, schema, croot = sys.argv[1:8]
b = (lambda s: s == "true")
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
                           "reason": None if b(imp) else "未安装客户端组件"},
    "client.remove":      {"supported": b(rem), "since": 1 if b(rem) else None,
                           "reason": None if b(rem) else "未安装客户端组件"},
    "server.nodes":       {"supported": b(srv), "since": 1 if b(srv) else None,
                           "reason": None if b(srv) else "未安装服务端组件"},
    "server.node.create": {"supported": False,
                           "reason": "协议模块为交互式菜单，需上游增加 add --json 参数"},
    "service.control":    {"supported": True, "since": 1},
  },
  "prefix": {"client": "SB_SUBS_PREFIX", "server": "SB_SERVER_NAME"},
  "client_root": croot,
}, ensure_ascii=False))
PY
)" "ok"
}

# ------------------------------------------------------------------ status
cmd_status() {
  local role="${1:-$(detect_role)}" nodes=0 units='{}' installed="false"
  if [[ "$role" == "client" && -d "$CLIENT_ROOT_DIR/nodes" ]]; then
    nodes="$(ls "$CLIENT_ROOT_DIR"/nodes/node-*.json 2>/dev/null | wc -l)"
    installed="true"
  elif [[ "$role" == "server" ]]; then
    nodes="$(ls "$ROOT"/config/*.json 2>/dev/null | wc -l)"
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
      --url) url="${2:-}"; shift 2 ;;
      --file) file="${2:-}"; shift 2 ;;
      --prefix) prefix="${2:-}"; shift 2 ;;
      --source-id) sid="${2:-}"; shift 2 ;;
      --dry-run) dry=1; shift ;;
      --json) shift ;;
      *) _json_fail INVALID_ARGUMENT "未知参数: $1" "null" 2 ;;
    esac
  done
  [[ -n "$url" || -n "$file" ]] || _json_fail INVALID_ARGUMENT "必须给 --url 或 --file" "null" 2
  # 本项目的前缀隔离与订阅登记**只对 http(s) 来源生效**（client.sh:1177 起，
  # 前缀逻辑在 `if [[ "$src" =~ ^https?:// ]]` 分支内）。
  # 本地文件导入既不前缀也不登记台账 → 会产生"无法按来源删除"的节点，
  # 且可能与其他来源重名。这里如实拒绝，而不是假装支持。
  if [[ -n "$file" && -z "$url" ]]; then
    _json_fail UNSUPPORTED \
      "sing-box 的本地文件导入不做前缀隔离、也不登记订阅台账，会产生无法按来源删除的节点；请改用 --url（PCC 可先自行落盘再起本地 HTTP 供给，或直接传订阅地址）" \
      "{\"hint\": \"use --url\"}" 3
  fi
  local src="${url:-$file}"
  # source-id 即前缀（本项目以 prefix 作为来源命名空间）
  [[ -z "$prefix" && -n "$sid" ]] && prefix="$sid"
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
      --source-id) sid="${2:-}"; shift 2 ;;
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
cmd_client_action() {  # $1=check|apply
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

# ------------------------------------------------------------------ server nodes
cmd_server_nodes() {
  [[ -d "$ROOT/config" ]] || _json_fail UNSUPPORTED "未安装服务端组件" "null" 3
  python3 - "$ROOT/config" <<'PY' > /tmp/.kctl-sn.$$
import json, os, sys, glob
cdir = sys.argv[1]
nodes = []
for p in sorted(glob.glob(os.path.join(cdir, "*.json"))):
    name = os.path.basename(p)
    if name.startswith("00-") or name.endswith(".precertpath"):
        continue
    try:
        doc = json.load(open(p, encoding="utf-8"))
    except Exception:
        continue
    for ib in (doc.get("inbounds") or []):
        nodes.append({"id": ib.get("tag") or name, "protocol": ib.get("type", ""),
                      "port": ib.get("listen_port"), "file": name})
print(json.dumps({"node_count": len(nodes), "nodes": nodes}, ensure_ascii=False))
PY
  local out; out="$(cat /tmp/.kctl-sn.$$)"; rm -f /tmp/.kctl-sn.$$
  emit "$out" "ok"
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

# ------------------------------------------------------------------ 分发
CMD="${1:-}"; shift || true

case "$CMD" in
  version)      cmd_version ;;
  capabilities) cmd_capabilities ;;
  status)
    role=""
    if [[ ${1:-} == "--role" ]]; then role="${2:-}"; shift 2 || true; fi
    cmd_status "${role:-}" ;;
  client)
    sub="${1:-}"; shift || true
    case "$sub" in
      list)    cmd_client_list ;;
      import)  cmd_client_import "$@" ;;
      remove)  cmd_client_remove "$@" ;;
      check)   cmd_client_action check ;;
      apply)   cmd_client_action apply ;;
      "")      _json_fail INVALID_ARGUMENT "缺少 client 子命令" "null" 2 ;;
      *)       _json_fail UNSUPPORTED "client $sub 未实现" "null" 3 ;;
    esac ;;
  server)
    sub="${1:-}"; shift || true
    case "$sub" in
      nodes)  cmd_server_nodes ;;
      node)   _json_fail UNSUPPORTED "server node create/remove 需要上游协议脚本参数化（见设计报告 P6）" "null" 3 ;;
      "")     _json_fail INVALID_ARGUMENT "缺少 server 子命令" "null" 2 ;;
      *)      _json_fail UNSUPPORTED "server $sub 未实现" "null" 3 ;;
    esac ;;
  service) cmd_service "${1:-status}" ;;
  ""|"-h"|"--help") echo "用法: kctl.sh {version|capabilities|status|client|server|service} ..." >&2
                    [[ "$JSON" == "1" ]] && _json_fail INVALID_ARGUMENT "缺少命令" "null" 2
                    exit 2 ;;
  *) _json_fail UNSUPPORTED "未知命令: $CMD" "null" 3 ;;
esac
