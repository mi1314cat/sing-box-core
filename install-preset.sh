#!/usr/bin/env bash
# ==============================================================
# install-preset.sh —— 无交互「按预设装节点」（契约 CONTRACT-install-preset.md §1-§10）
#
# 定位：**只做默认值 / 参数解析 / 编排 / 回执**。配置生成仍然只有一个真源:
#   kctl.sh server node create  →  conf/<proto>.sh 的 add_config（内核 SB_ARG_* 参数层）
#   --cdn nginx 落地也只有一个真源（内核既有链路）:
#     生成 cdn_gen_nginx_conf（conf/cdn.sh）
#     插入 conf/cdn_apply.py（标记块 + .sbpanel-bak 备份 + nginx -t + 失败回滚）
#     定位 cdn_find_site_file / 重载 cdn_nginx_reload（conf/cdn_nginx.sh）
# 本脚本**不拼内核 JSON、不生成 nginx location、不自己写 nginx 配置**。
# 预设 id 与它覆盖的字段全部现读 `kctl.sh server node schema`（schema.presets
# ← lib.sh 的 SB_PRESETS），解析在内核的 sb_preset_apply 里只有一份。
#
# 用法:
#   install-preset.sh [-f FILE] [--preset NAME] [--proto P] [--port N] [--domain D]
#                     [--tag-prefix S] [--tier loopback|public] [--count N]
#                     [--cdn off|argo|nginx] [--on-exist reuse|recreate]
#                     [--cdn-remove DOMAIN] [--dry-run] [--json] [--force] [-h]
#   install-preset.sh --profile minimal|recommended|full|<自定义> [同上非冲突项]
#   install-preset.sh --list-profiles
#
# §10 `--profile` = 一次装一整套（契约 §10）。组合写在 presets/profiles.conf，
# 本脚本只读不写（PCC 也只读）。实现方式是**逐档串行调用自己**（--preset 单档
# 路径），所以"建节点的逻辑"仍然只有一份 —— profile 层不解析预置、不拼 JSON。
# 与 --preset 互斥；同时给两者 → 退 2。
#
# 优先级（契约 §2）: 命令行 > -f FILE > presets/defaults.conf > 脚本内建默认。
#
# 退出码（契约 §5，与 kctl 同一套）:
#   0 成功 ｜ 2 参数错 ｜ 3 不支持（缺依赖/内核未装/本机没有 nginx）
#   4 冲突（端口/重名）｜ 6 需要人工介入（缺证书/域名/nginx 里没有该站点）
#
# 真证书（CDN 档预置 / --cdn nginx）用环境变量传入，与内核 SB_ARG_* 同一套接口:
#   SB_ARG_CERT_FILE=<crt>  SB_ARG_KEY_FILE=<key>
# ==============================================================
set -u
set -o pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
SELF_SCRIPT="$SELF_DIR/$(basename "${BASH_SOURCE[0]:-$0}")"   # profile 逐档串行时自己调自己
ROOT="$SELF_DIR"
KC="$ROOT/kctl.sh"
PROJECT="sing-box"
SCHEMA=1
JSON=0

# ---- 内建默认（契约 §2 的出厂档；presets/defaults.conf 可覆盖）----
DEF_PRESET="tcp-vision"
DEF_PROTO="vless"
DEF_TIER="loopback"
DEF_PORT=""
DEF_DOMAIN=""
DEF_TAG_PREFIX="pcc"
DEF_COUNT="1"
DEF_CDN="off"
DEF_ON_EXIST="reuse"

PRESET="$DEF_PRESET"; PROTO="$DEF_PROTO"; TIER="$DEF_TIER"; PORT="$DEF_PORT"
DOMAIN="$DEF_DOMAIN"; TAG_PREFIX="$DEF_TAG_PREFIX"; COUNT="$DEF_COUNT"
CDN_MODE="$DEF_CDN"; ON_EXIST="$DEF_ON_EXIST"
CDN_FALLBACK="fail"
CERT_PATH=""
KEY_PATH=""
CDN_REQUESTED=""

CDN_REMOVE=""
DRY_RUN=0

# ---- §10 --profile ----
PROFILE=""                       # --profile 的名字（空 = 单档模式）
LIST_PROFILES=0                  # --list-profiles
INCLUDE_INTERNAL=0               # --include-internal
PROFILES_FILE="$ROOT/presets/profiles.conf"
PROFILES_KEYS="PROFILE_MINIMAL PROFILE_RECOMMENDED PROFILE_FULL PROFILE_INTERNAL PROFILE_TERMINAL_ONLY"
PROFILE_MINIMAL=""; PROFILE_RECOMMENDED=""; PROFILE_FULL=""
PROFILE_INTERNAL=""; PROFILE_TERMINAL_ONLY=""
CLI_PRESET_EXPLICIT=0            # --preset 是否由命令行显式给出（与 --profile 互斥用）

W="$(mktemp -d "${TMPDIR:-/tmp}/pcc-preset.XXXXXX")" || { echo "无法创建临时目录" >&2; exit 1; }
trap 'rm -rf "$W"' EXIT
: > "$W/nodes.ndjson"

log()     { printf '%s\n' "$*" >&2; }
logok()   { printf '[OK] %s\n' "$*" >&2; }
logwarn() { printf '[Warn] %s\n' "$*" >&2; }

usage() {
    cat <<'EOF'
install-preset.sh —— 无交互「按预设装节点」

用法:
  install-preset.sh [-f FILE] [--preset NAME] [--proto P] [--port N] [--domain D]
                    [--tag-prefix S] [--tier loopback|public] [--count N]
                    [--cdn none|auto|nginx|argo] [--cdn-fallback fail|skip]
                    [--cert-path FILE --key-path FILE] [--on-exist reuse|recreate]
                    [--cdn-remove DOMAIN] [--dry-run] [--json] [--force] [-h]
  install-preset.sh --profile minimal|recommended|full [--domain D] [--tier T]
                    [--count N] [--cdn off|argo|nginx] [--on-exist M]
                    [--include-internal] [--dry-run] [--json] [-f FILE]
  install-preset.sh --list-profiles [--json]

选项:
  -f FILE            额外默认值文件（覆盖 presets/defaults.conf）
  --preset NAME      预置 id（= kctl server node schema 的 presets[].id）
  --profile NAME     一整套（minimal | recommended | full | 自定义；内容见
                     presets/profiles.conf）。与 --preset 互斥（同时给退 2）；
                     组合里的条目可写 `<proto>/<preset-id>`，也可只写 id。
  --list-profiles    列出每档的组合与条数，然后退出（不建任何东西）
  --include-internal 把 profiles.conf 的 INTERNAL 内部档也并进本次 --profile
  --proto P          协议 id（须与预置所属协议一致；留空自动反查）
  --port N           监听端口（留空 = 内核自挑空闲端口；--profile 时不可用）
  --domain D         SNI / 证书域名（--cdn nginx 必填）
  --tag-prefix S     节点名前缀（写进节点 tag，同时用于分享链接显示名）
  --tier T           loopback（只听 127.0.0.1，默认）| public（听 0.0.0.0）
  --count N          一次建几个（1-20，默认 1；--profile 时**每档**建 N 个）
  --cdn M            none（旧 off，默认）| auto（只读探测：有 nginx+域名+受信证书才选
                     nginx，否则 none；绝不装 nginx/Argo）| argo（只摆回源形态 +
                     回执 upstream，不起隧道/不登录）| nginx（复用内核 cdn_apply.py
                     把 location 插进已有站点并 reload）
  --cdn-fallback F   fail（默认）| skip（只跳过 CDN 入口，保留已建节点并在回执标
                     applied=false/degraded=true）
  --cert-path FILE   显式证书；映射到 SB_ARG_CERT_FILE（配合 --key-path）
  --key-path FILE    显式私钥；映射到 SB_ARG_KEY_FILE
  --on-exist M       reuse（默认，复用已有节点不换凭据）| recreate（备份片段后重建）
  --cdn-remove D     从 nginx 站点里移除内核生成的 CDN location 块（按域名）
  --dry-run          只打印计划与最终参数，不建、不改、不重启
  --json             stdout 只输出一个 JSON 信封（人类日志走 stderr）
  --force            等价 --on-exist recreate
  -h, --help         本帮助（退出码 0）

真证书（CDN 档 / --cdn nginx）: 用环境变量 SB_ARG_CERT_FILE / SB_ARG_KEY_FILE
（与 kctl 的字段名一致）指一对已存在的 crt/key —— 内核与 nginx 共用同一张证书。
--profile 时缺证书的档进回执 skipped[]（带原因），不算失败（契约 §10.1）。

退出码: 0 成功 / 2 参数错 / 3 不支持 / 4 冲突 / 6 需要人工介入。
EOF
}

# ------------------------------------------------------------------ 输出
# 单行 JSON 信封（ok/code/message/data/meta）—— 与 kctl 完全一致
emit_json() { # <ok:0|1> <code> <message> [data-json]
    python3 - "$1" "$2" "$3" "${4:-null}" "$PROJECT" "$SCHEMA" <<'PY'
import json, sys
oks, code, msg, data, project, schema = sys.argv[1:7]
try:
    d = json.loads(data) if data and data != "null" else None
except Exception:
    d = None
sys.stdout.write(json.dumps({"ok": oks == "1", "code": code, "message": msg,
                             "data": d, "meta": {"schema": int(schema), "project": project}},
                            ensure_ascii=False) + "\n")
PY
}

die() { # <exit-code> <code-string> <message> [data-json]
    local rc="$1" code="$2" msg="$3" data="${4:-null}"
    log "错误: $msg"
    [[ "$JSON" == "1" ]] && emit_json 0 "$code" "$msg" "$data"
    exit "$rc"
}

# ------------------------------------------------------------------ 默认值文件
# 契约 §2: 只允许大写 KV 与注释，**不许出现命令**。这个文件可能被 PCC 用临时
# 文件替换，所以不能当脚本执行 —— 先逐行校验，再只 eval 通过校验的赋值行。
DEFAULTS_KEYS="PRESET PROTO TIER PORT DOMAIN TAG_PREFIX COUNT CDN_MODE ON_EXIST"
load_defaults() { # <file> <required:0|1>
    local f="$1" req="${2:-0}" line n=0 key
    if [[ ! -f "$f" ]]; then
        (( req )) && die 2 INVALID_ARGUMENT "默认值文件不存在: $f"
        return 0
    fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        n=$((n + 1))
        line="${line%$'\r'}"
        [[ "$line" =~ ^[[:space:]]*$ || "$line" =~ ^[[:space:]]*# ]] && continue
        if [[ ! "$line" =~ ^[[:space:]]*([A-Z][A-Z0-9_]*)= ]]; then
            die 2 INVALID_ARGUMENT "默认值文件 $f 第 $n 行不是大写变量赋值: $line"
        fi
        key="${BASH_REMATCH[1]}"
        case " $DEFAULTS_KEYS " in
            *" $key "*) ;;
            *) die 2 INVALID_ARGUMENT "默认值文件 $f 第 $n 行是未知键: $key（允许: $DEFAULTS_KEYS）" ;;
        esac
        # 值里出现命令特征一律拒绝（契约 §2 "不许出现命令"）
        case "$line" in
            *'$('*|*'`'*|*';'*|*'|'*|*'&'*|*'>'*|*'<'*)
                die 2 INVALID_ARGUMENT "默认值文件 $f 第 $n 行含命令字符: $line" ;;
        esac
        eval "$line" || die 2 INVALID_ARGUMENT "默认值文件 $f 第 $n 行赋值失败: $line"
    done < "$f"
    return 0
}

# ------------------------------------------------------------------ 参数解析
# --json 必须在任何可能失败的逻辑之前确定（否则早期错误走人类分支，调用方拿不到 JSON）。
for _a in "$@"; do
    [[ "$_a" == "--json" ]] && JSON=1
done

declare -A CLI=()          # 命令行显式值（最后应用 → 优先级最高）
declare -a EXPLICIT_FILES=()
# 统一支持 --name=value 与 --name value（--cdn=argo 不再 unknown arg）
_pa=()
for _a in "$@"; do
    if [[ "$_a" == --*=* ]]; then _pa+=("${_a%%=*}" "${_a#*=}"); else _pa+=("$_a"); fi
done
set -- ${_pa[@]+"${_pa[@]}"}
while (( $# )); do
    case "$1" in
        -f)             [[ -n "${2:-}" ]] || die 2 INVALID_ARGUMENT "参数 -f 缺少值"
                        EXPLICIT_FILES+=("$2"); shift 2 ;;
        --preset)       [[ -n "${2:-}" ]] || die 2 INVALID_ARGUMENT "参数 --preset 缺少值"
                        CLI[PRESET]="$2"; CLI_PRESET_EXPLICIT=1; shift 2 ;;
        --profile)      [[ -n "${2:-}" ]] || die 2 INVALID_ARGUMENT "参数 --profile 缺少值"
                        PROFILE="$2"; shift 2 ;;
        --list-profiles) LIST_PROFILES=1; shift ;;
        --include-internal) INCLUDE_INTERNAL=1; shift ;;
        --proto)        [[ -n "${2:-}" ]] || die 2 INVALID_ARGUMENT "参数 --proto 缺少值"
                        CLI[PROTO]="$2"; PROTO_EXPLICIT=1; shift 2 ;;
        --port)         [[ -n "${2:-}" ]] || die 2 INVALID_ARGUMENT "参数 --port 缺少值"
                        CLI[PORT]="$2"; shift 2 ;;
        --domain)       [[ -n "${2:-}" ]] || die 2 INVALID_ARGUMENT "参数 --domain 缺少值"
                        CLI[DOMAIN]="$2"; shift 2 ;;
        --tag-prefix)   [[ -n "${2:-}" ]] || die 2 INVALID_ARGUMENT "参数 --tag-prefix 缺少值"
                        CLI[TAG_PREFIX]="$2"; shift 2 ;;
        --tier)         [[ -n "${2:-}" ]] || die 2 INVALID_ARGUMENT "参数 --tier 缺少值"
                        CLI[TIER]="$2"; shift 2 ;;
        --count)        [[ -n "${2:-}" ]] || die 2 INVALID_ARGUMENT "参数 --count 缺少值"
                        CLI[COUNT]="$2"; shift 2 ;;
        --cdn)          [[ -n "${2:-}" ]] || die 2 INVALID_ARGUMENT "参数 --cdn 缺少值"
                        CLI[CDN_MODE]="$2"; shift 2 ;;
        --cdn-fallback) [[ -n "${2:-}" ]] || die 2 INVALID_ARGUMENT "参数 --cdn-fallback 缺少值"
                        CDN_FALLBACK="$2"; shift 2 ;;
        --cert-path)    [[ -n "${2:-}" ]] || die 2 INVALID_ARGUMENT "参数 --cert-path 缺少值"
                        CERT_PATH="$2"; shift 2 ;;
        --key-path)     [[ -n "${2:-}" ]] || die 2 INVALID_ARGUMENT "参数 --key-path 缺少值"
                        KEY_PATH="$2"; shift 2 ;;
        --on-exist)     [[ -n "${2:-}" ]] || die 2 INVALID_ARGUMENT "参数 --on-exist 缺少值"
                        CLI[ON_EXIST]="$2"; shift 2 ;;
        --cdn-remove)   [[ -n "${2:-}" ]] || die 2 INVALID_ARGUMENT "参数 --cdn-remove 缺少值"
                        CDN_REMOVE="$2"; shift 2 ;;
        --force)        CLI[ON_EXIST]="recreate"; shift ;;
        --dry-run)      DRY_RUN=1; shift ;;
        --json)         JSON=1; shift ;;
        -h|--help)      usage; exit 0 ;;
        *)
            log "unknown arg: $1"
            [[ "$JSON" == "1" ]] && emit_json 0 INVALID_ARGUMENT "unknown arg: $1" "null"
            exit 2 ;;
    esac
done

# 默认值：出厂文件 → -f（按给出的顺序，后者覆盖前者）→ 命令行
load_defaults "$ROOT/presets/defaults.conf" 0
for _f in ${EXPLICIT_FILES[@]+"${EXPLICIT_FILES[@]}"}; do
    load_defaults "$_f" 1
done
for _k in "${!CLI[@]}"; do
    case "$_k" in
        PRESET) PRESET="${CLI[$_k]}" ;;
        PROTO) PROTO="${CLI[$_k]}" ;;
        PORT) PORT="${CLI[$_k]}" ;;
        DOMAIN) DOMAIN="${CLI[$_k]}" ;;
        TAG_PREFIX) TAG_PREFIX="${CLI[$_k]}" ;;
        TIER) TIER="${CLI[$_k]}" ;;
        COUNT) COUNT="${CLI[$_k]}" ;;
        CDN_MODE) CDN_MODE="${CLI[$_k]}" ;;
        ON_EXIST) ON_EXIST="${CLI[$_k]}" ;;
    esac
done

# ------------------------------------------------------------------ 参数校验
# §10.2: --profile 与 --preset 互斥。只认**命令行显式**的 --preset ——
# presets/defaults.conf 出厂就带着 PRESET=tcp-vision，那不该把人挡在 --profile 外面。
if [[ -n "$PROFILE" ]]; then
    (( CLI_PRESET_EXPLICIT )) && die 2 INVALID_ARGUMENT \
        "--profile 与 --preset 互斥：要么装一整套（--profile），要么装单档（--preset）"
    [[ -n "${CLI[PORT]:-}" ]] && die 2 INVALID_ARGUMENT \
        "--profile 不接受 --port（一整套里每档端口由内核各挑一个空闲的，写死会撞端口）"
    [[ "${PROTO_EXPLICIT:-0}" == "1" ]] && die 2 INVALID_ARGUMENT \
        "--profile 不接受 --proto（每档自带协议，见 --list-profiles）"
    # 出厂默认值 PRESET 在这里被忽略 —— 明确说一声，别让人以为它生效了
    if [[ -n "$PRESET" && "$PRESET" != "$DEF_PRESET" ]]; then
        logwarn "--profile 模式忽略 PRESET=$PRESET（来自默认值文件；组合以 presets/profiles.conf 为准）"
    fi
    PRESET=""
fi
case "$TIER" in loopback|public) ;; *) die 2 INVALID_ARGUMENT "--tier 只支持 loopback|public: $TIER" ;; esac
CDN_MODE="$(printf '%s' "$CDN_MODE" | tr 'A-Z' 'a-z')"
CDN_REQUESTED="$CDN_MODE"
case "$CDN_MODE" in
  off|none) CDN_MODE="off" ;;
esac
case "$CDN_MODE" in off|auto|argo|nginx) ;; *) die 2 INVALID_ARGUMENT "--cdn 只支持 none|auto|nginx|argo（off 兼容）: $CDN_REQUESTED" ;; esac
case "$CDN_FALLBACK" in fail|skip) ;; *) die 2 INVALID_ARGUMENT "--cdn-fallback 只支持 fail|skip: $CDN_FALLBACK" ;; esac
if [[ -n "$CERT_PATH" || -n "$KEY_PATH" ]]; then
    [[ -n "$CERT_PATH" && -n "$KEY_PATH" ]] || die 2 INVALID_ARGUMENT "--cert-path 与 --key-path 必须成对给出"
    [[ -f "$CERT_PATH" ]] || die 6 NEEDS_APPROVAL "证书不存在: $CERT_PATH"
    [[ -f "$KEY_PATH" ]] || die 6 NEEDS_APPROVAL "私钥不存在: $KEY_PATH"
    # 映射到内核原生接口（SB_ARG_CERT_FILE / SB_ARG_KEY_FILE）
    SB_ARG_CERT_FILE="$CERT_PATH"
    SB_ARG_KEY_FILE="$KEY_PATH"
    export SB_ARG_CERT_FILE SB_ARG_KEY_FILE
fi
case "$ON_EXIST" in reuse|recreate) ;; *) die 2 INVALID_ARGUMENT "--on-exist 只支持 reuse|recreate: $ON_EXIST" ;; esac
[[ "$COUNT" =~ ^[0-9]+$ ]] || die 2 INVALID_ARGUMENT "--count 必须是正整数: $COUNT"
COUNT=$(( 10#$COUNT ))
(( COUNT >= 1 && COUNT <= 20 )) || die 2 INVALID_ARGUMENT "--count 范围 1-20: $COUNT"
if [[ -n "$PORT" ]]; then
    [[ "$PORT" =~ ^[0-9]+$ ]] || die 2 INVALID_ARGUMENT "--port 必须是数字: $PORT"
    PORT=$(( 10#$PORT ))
    (( PORT >= 1024 && PORT <= 65535 )) || die 2 INVALID_ARGUMENT "--port 范围 1024-65535: $PORT"
fi
if [[ -n "$DOMAIN" ]]; then
    [[ "$DOMAIN" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && "$DOMAIN" == *.* ]] \
        || die 2 INVALID_ARGUMENT "--domain 不合法: $DOMAIN"
fi
[[ -z "$TAG_PREFIX" || "$TAG_PREFIX" =~ ^[A-Za-z0-9._-]+$ ]] \
    || die 2 INVALID_ARGUMENT "--tag-prefix 只允许字母/数字/._-: $TAG_PREFIX"

# ------------------------------------------------------------------ kctl 依赖
command -v python3 >/dev/null 2>&1 || die 3 DEPENDENCY_MISSING "缺少 python3（JSON 回执需要）"
command -v jq >/dev/null 2>&1      || die 3 DEPENDENCY_MISSING "缺少 jq（kctl 参数层需要）"
[[ -f "$KC" ]] || die 3 UNSUPPORTED "找不到 kctl.sh（预期在 $KC）: 这不是内核安装根目录"
bash "$KC" version --json >/dev/null 2>&1 || die 3 UNSUPPORTED "内核未安装或不完整（kctl.sh version 失败）: $ROOT"

kctl_json() { bash "$KC" "$@" --json; }

map_rc() { # <kctl-rc> <code-string> → 本脚本退出码（契约 §5）
    case "$2" in
        INVALID_ARGUMENT) echo 2 ;;
        UNSUPPORTED|DEPENDENCY_MISSING) echo 3 ;;
        CONFLICT|NOT_FOUND) echo 4 ;;
        TIMEOUT) echo 6 ;;
        *) case "$1" in 2) echo 2 ;; 3) echo 3 ;; 4) echo 4 ;; 6) echo 6 ;; 7) echo 3 ;; *) echo 1 ;; esac ;;
    esac
}

# ------------------------------------------------------------------ 预置查询
# 一遍把 6 个协议的 schema.presets 摊成 plan.jsonl（每行一个预置 + 它属于哪个
# 协议）。早先是"每查一个 id 就把 6 个协议的 schema 全跑一遍" —— profile 逐档
# 校验时那是 O(条目数 × 协议数) 次 kctl 调用，纯浪费。
PROTO_LIST=""
PLAN_FILE=""

probe_protos() {
    [[ -n "$PROTO_LIST" ]] && return 0
    PROTO_LIST="$(kctl_json capabilities | python3 -c '
import json, sys
try:
    print(" ".join(json.load(sys.stdin)["data"]["commands"]["server.node.create.params"]["protocols"]))
except Exception:
    print("")
')"
    [[ -n "$PROTO_LIST" ]] || die 3 UNSUPPORTED "kctl capabilities 没给出可建节点的协议清单（内核未装好?）"
    return 0
}

build_plan() {
    [[ -n "$PLAN_FILE" && -s "$PLAN_FILE" ]] && return 0
    probe_protos
    PLAN_FILE="$W/plan.jsonl"
    : > "$PLAN_FILE"
    local p
    for p in $PROTO_LIST; do
        kctl_json server node schema --proto "$p" 2>/dev/null | python3 -c '
import json, sys
proto = sys.argv[1]
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)
for it in (d.get("data") or {}).get("presets") or []:
    it = dict(it)
    it["proto"] = proto
    print(json.dumps(it, ensure_ascii=False))
' "$p" >> "$PLAN_FILE" || true
    done
    return 0
}

preset_probe() { # <id | proto/id> → P_PROTO / P_ENTRY
    local want="$1" hit
    build_plan
    hit="$(python3 - "$PLAN_FILE" "$want" <<'PY'
import json, sys
path, want = sys.argv[1], sys.argv[2]
rows = []
for line in open(path, encoding="utf-8"):
    line = line.strip()
    if line:
        try:
            rows.append(json.loads(line))
        except Exception:
            pass
if "/" in want:                       # 显式协议：零歧义
    proto, pid = want.split("/", 1)
    for r in rows:
        if r.get("proto") == proto and r.get("id") == pid:
            print(json.dumps(r, ensure_ascii=False)); raise SystemExit(0)
    raise SystemExit(1)
for r in rows:                        # 省略协议：按 capabilities 的协议顺序取第一个
    if r.get("id") == want:
        print(json.dumps(r, ensure_ascii=False)); raise SystemExit(0)
raise SystemExit(1)
PY
)" || return 1
    [[ -n "$hit" ]] || return 1
    P_PROTO="$(printf '%s' "$hit" | python3 -c 'import json,sys; print(json.load(sys.stdin)["proto"])')"
    P_ENTRY="$hit"
    return 0
}

proto_preset_ids() { # <proto> → 空格分隔 id
    build_plan
    python3 - "$PLAN_FILE" "$1" <<'PY'
import json, sys
path, proto = sys.argv[1], sys.argv[2]
ids = []
for line in open(path, encoding="utf-8"):
    line = line.strip()
    if not line:
        continue
    try:
        r = json.loads(line)
    except Exception:
        continue
    if r.get("proto") == proto:
        ids.append(r.get("id") or "")
print(" ".join(i for i in ids if i))
PY
}

# ------------------------------------------------------------------ 节点状态（幂等）
STATE_DIR="$ROOT/presets/.state"
STATE_FILE=""

state_slug() { printf '%s' "${TAG_PREFIX:-sb}-${PRESET}-${TIER}" | tr -c 'A-Za-z0-9._-' '-'; }

state_add() { # <tag> <port> <transport> <security> <enc> <config>
    local sf="$STATE_FILE"
    [[ -n "$sf" ]] || return 0
    mkdir -p "$(dirname "$sf")" 2>/dev/null || return 0
    python3 - "$sf" "$1" "$2" "$3" "$4" "$5" "$6" <<'PY'
import json, os, sys
sf, tag, port, tr, sec, enc, cfg = sys.argv[1:8]
try:
    doc = json.load(open(sf, encoding="utf-8"))
except Exception:
    doc = {"nodes": []}
doc["nodes"] = [n for n in doc.get("nodes") or [] if n.get("tag") != tag]
doc["nodes"].append({"tag": tag, "port": int(port) if str(port).isdigit() else port,
                     "transport": tr, "security": sec, "enc": enc, "config": cfg})
tmp = sf + ".tmp"
with open(tmp, "w", encoding="utf-8") as fh:
    json.dump(doc, fh, ensure_ascii=False)
os.replace(tmp, sf)
PY
}

live_nodes() { # → jsonl {id,protocol,port,file}
    kctl_json server nodes 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)
for n in (d.get("data") or {}).get("nodes") or []:
    print(json.dumps(n, ensure_ascii=False))
'
}

node_exists() { # <tag>
    python3 - "$W/live.ndjson" "$1" <<'PY'
import json, sys
try:
    lines = [l for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
except OSError:
    raise SystemExit(1)
for l in lines:
    try:
        if json.loads(l).get("id") == sys.argv[2]:
            raise SystemExit(0)
    except Exception:
        continue
raise SystemExit(1)
PY
}

# 从 state 里挑出"现在还活着、而且确实是本脚本建的那一个"。
# 为什么不是 `head -1`：state_add 是**追加**语义（同一个 state 可以记着 COUNT 个
# 节点，也可能攒着以前几轮的记录），head -1 拿的是最老那条 —— 那条早被删了就
# 永远 node_exists=false，于是每次跑都"新建"，幂等直接失效（⑰ 就是这么红的）。
# 这里一次过读 state + 现况，取**最后一条**既活着、落盘文件又对得上的记录。
state_pick() { # → 命中的那一行 JSON（没有则输出空行）
    python3 - "$W/state.ndjson" "$W/live.ndjson" <<'PY'
import json, os, sys
statef, livef = sys.argv[1], sys.argv[2]
try:
    live = [json.loads(l) for l in open(livef, encoding="utf-8") if l.strip()]
except OSError:
    live = []
cur_by_id = {r.get("id"): r for r in live}
pick = ""
try:
    lines = [l for l in open(statef, encoding="utf-8") if l.strip()]
except OSError:
    lines = []
for line in lines:
    try:
        n = json.loads(line)
    except Exception:
        continue
    tag = n.get("tag") or ""
    cur = cur_by_id.get(tag)
    if not cur:
        continue
    stored = (n.get("config") or "").strip()
    if stored == "-":                       # 老 state（回执没给 config）: 按 tag 认
        pick = line.strip(); continue
    if not stored:                          # state 坏了: 不认
        continue
    if os.path.basename(stored) == os.path.basename(cur.get("file") or ""):
        pick = line.strip()
print(pick)
PY
}

# ------------------------------------------------------------------ 回执节点行
node_line() { # 由 N_* 环境变量驱动
    python3 - <<'PY' >> "$W/nodes.ndjson"
import json, os
def b(k):
    v = os.environ.get(k)
    return None if v in (None, "") else v
if os.environ.get("N_OK") == "1":
    port = os.environ.get("N_PORT") or ""
    d = {"tag": b("N_TAG"), "proto": b("N_PROTO"),
         "port": int(port) if port.isdigit() else None,
         "transport": b("N_TR"), "security": b("N_SEC"),
         "enc": os.environ.get("N_ENC") == "1",
         "reused": os.environ.get("N_REUSED") == "1",
         "config": b("N_CFG"), "ok": True}
else:
    d = {"ok": False, "proto": b("N_PROTO"), "code": b("N_CODE") or "INTERNAL",
         "message": b("N_MSG") or "create failed"}
print(json.dumps(d, ensure_ascii=False))
PY
}

# ------------------------------------------------------------------ 预置 → create --params
# 只放"显式值"；预置本身由内核解析（这里不映射预设字段）。
build_params() {
    python3 - "$PRESET" "$PORT" "$DOMAIN" "$TAG_PREFIX" "$TIER" "$CDN_MODE" \
             "${SB_ARG_CERT_FILE:-}" "${SB_ARG_KEY_FILE:-}" <<'PY'
import json, sys
preset, port, domain, prefix, tier, cdn, crt, key = sys.argv[1:9]
p = {"preset": preset, "server_addr": "auto"}
if port:
    p["port"] = int(port)
if domain:
    p["domain"] = domain
if prefix:
    p["server_name"] = prefix
# 入口是"回源形态"时必须只听 127.0.0.1（契约 §9.2）。内核里 CDN 节点的回源
# 形态就是 access_mode=cdn-nginx（名字如此；argo 用起来不需要 nginx ——
# cloudflared 直接回源 127.0.0.1）。
if cdn in ("nginx", "argo"):
    p["listen_addr"] = "127.0.0.1"
    p["access_mode"] = "cdn-nginx"
else:
    p["listen_addr"] = "127.0.0.1" if tier == "loopback" else "0.0.0.0"
if crt and key:
    p["cert_file"] = crt
    p["key_file"] = key
print(json.dumps(p, ensure_ascii=False))
PY
}

# ------------------------------------------------------------------ CDN / nginx：复用内核既有链路
PCC_LIB_OK=0
kernel_lib_load() {
    (( PCC_LIB_OK )) && return 0
    [[ -f "$ROOT/conf/lib.sh" ]] || die 3 UNSUPPORTED "找不到 $ROOT/conf/lib.sh（内核未安装完整）"
    export SB_ROOT="$ROOT" SB_CONFIG_DIR="$ROOT/config" SB_OUT_DIR="$ROOT/out" \
           SB_BACKUP_DIR="$ROOT/backup" SB_BIN="$ROOT/sing-box" SB_SERVICE="sing-box"
    SELF_DIR="$ROOT"
    # shellcheck source=/dev/null
    source "$ROOT/conf/lib.sh" >/dev/null 2>&1 || die 3 UNSUPPORTED "conf/lib.sh 载入失败: $ROOT"
    # shellcheck source=/dev/null
    [[ -f "$ROOT/conf/cdn.sh" ]] && source "$ROOT/conf/cdn.sh" >/dev/null 2>&1
    PCC_LIB_OK=1
}

nginx_mode_str() { cdn_nginx_mode; }          # docker:<name> | systemd | none

nginx_syntax_ok() { # 仅用于 reload 失败回滚后的复查（与 cdn_apply.py 同一套命令）
    case "$1" in
        docker:*) docker exec "${1#docker:}" nginx -t >/dev/null 2>&1 ;;
        systemd)  nginx -t >/dev/null 2>&1 ;;
        *)        return 0 ;;
    esac
}

# nginx 前置检查：**建节点之前**就 fail fast（契约 §9.1.1 探测宿主 → 无 nginx 退 3）。
# 顺序刻意是 nginx → 站点 → TLS → 证书: 没有 nginx 时不要求先给证书。
cdn_nginx_preflight() {
    local mode target
    [[ -n "$DOMAIN" ]] || die 6 NEEDS_APPROVAL "--cdn nginx 需要 --domain（Cloudflare 回源域名）"
    kernel_lib_load
    mode=$(nginx_mode_str)
    if [[ "$mode" == "none" ]]; then
        die 3 UNSUPPORTED "本机没有可用的 nginx（宿主与 docker 容器都没探测到），--cdn nginx 不做任何事"
    fi
    target=$(cdn_find_site_file "$DOMAIN") || target=""
    [[ -n "$target" ]] || die 6 NEEDS_APPROVAL \
        "nginx 里找不到 server_name $DOMAIN 的站点配置（只往已有 server{} 插 location，不新建 server 块）"
    cdn_site_has_tls "$target" || die 6 NEEDS_APPROVAL \
        "$DOMAIN 的站点没有 ssl_certificate（Cloudflare 回源需要 TLS）"
    [[ -n "${SB_ARG_CERT_FILE:-}" && -f "${SB_ARG_CERT_FILE:-}" && -n "${SB_ARG_KEY_FILE:-}" && -f "${SB_ARG_KEY_FILE:-}" ]] \
        || die 6 NEEDS_APPROVAL "--cdn nginx 需要真证书: 用 SB_ARG_CERT_FILE / SB_ARG_KEY_FILE 指一对 crt/key"
    # 证书不能只看"文件存在"：配对/有效期/域名/信任等级（CDN 回源默认 Full strict）
    cert_require_or_die nginx
}

# 统一证书预检（vendored cert_preflight.py，与 PCC/xray/mihomo 同一份规则）。
# 安装态：conf/ 是 src/conf/ 的落地目录；仓库态：脚本在仓库根、文件在 src/conf/。
CERT_PREFLIGHT_BIN=""
for _cp in "$ROOT/conf/cert_preflight.py" "$ROOT/src/conf/cert_preflight.py"; do
    [[ -f "$_cp" ]] && { CERT_PREFLIGHT_BIN="$_cp"; break; }
done
cert_preflight() { # <profile> <cert> <key>
    [[ -n "$CERT_PREFLIGHT_BIN" ]] || die 3 UNSUPPORTED \
        "找不到 cert_preflight.py（安装根 $ROOT/conf/ 与仓库 $ROOT/src/conf/ 都没有）"
    python3 "$CERT_PREFLIGHT_BIN" \
        --cert "$2" --key "$3" --domain "$DOMAIN" --profile "$1" 2>/dev/null
}

cert_require_or_die() { # <profile>
    local prof="$1" out code reason
    if [[ -z "${SB_ARG_CERT_FILE:-}" ]]; then
        if [[ "$prof" == "nginx" ]]; then
            die 6 NEEDS_APPROVAL "--cdn nginx 需要 --cert-path/--key-path（或 SB_ARG_CERT_FILE/KEY_FILE）"
        fi
        return 0
    fi
    [[ -f "${SB_ARG_CERT_FILE:-}" && -f "${SB_ARG_KEY_FILE:-}" ]] || \
        die 6 NEEDS_APPROVAL "证书/私钥文件不存在: ${SB_ARG_CERT_FILE:-} / ${SB_ARG_KEY_FILE:-}"
    if ! out="$(cert_preflight "$prof" "$SB_ARG_CERT_FILE" "$SB_ARG_KEY_FILE")"; then
        code="$(python3 -c 'import json,sys
try: print(json.loads(sys.argv[1]).get("code") or "CERT_INVALID")
except Exception: print("CERT_INVALID")' "${out:-{}}")"
        reason="$(python3 -c 'import json,sys
try: print(json.loads(sys.argv[1]).get("reason") or "证书预检失败")
except Exception: print("证书预检失败")' "${out:-{}}")"
        die 6 NEEDS_APPROVAL "证书预检失败 [$code]: $reason"
    fi
}

# 只读探测 --cdn nginx 是否真的可用（不写任何东西、不调 die）。
CDN_READY_REASON=""
cdn_nginx_ready_probe() {
    local mode target
    CDN_READY_REASON=""
    [[ -n "$DOMAIN" ]] || { CDN_READY_REASON="缺 --domain"; return 1; }
    [[ -n "${SB_ARG_CERT_FILE:-}" && -f "${SB_ARG_CERT_FILE:-}" \
       && -n "${SB_ARG_KEY_FILE:-}" && -f "${SB_ARG_KEY_FILE:-}" ]] \
        || { CDN_READY_REASON="缺证书（--cert-path/--key-path 或 SB_ARG_CERT_FILE/KEY_FILE）"; return 1; }
    kernel_lib_load
    mode=$(nginx_mode_str)
    if [[ "$mode" == "none" ]]; then
        CDN_READY_REASON="本机没有可用的 nginx"; return 1
    fi
    target=$(cdn_find_site_file "$DOMAIN") || target=""
    [[ -n "$target" ]] || { CDN_READY_REASON="nginx 里找不到 $DOMAIN 的站点"; return 1; }
    cdn_site_has_tls "$target" || { CDN_READY_REASON="$DOMAIN 站点没有 ssl_certificate"; return 1; }
    local out
    out="$(cert_preflight nginx "$SB_ARG_CERT_FILE" "$SB_ARG_KEY_FILE")" || {
        CDN_READY_REASON="证书预检未通过（nginx/CDN 需要受信证书）"; return 1; }
    return 0
}

cdn_nginx_apply() { # <nodes-json> → CDN_DATA
    local nodes="$1" mode target frag block rc http_code sites
    [[ -n "$DOMAIN" ]] || die 6 NEEDS_APPROVAL "--cdn nginx 需要 --domain（Cloudflare 回源域名）"
    [[ -n "${SB_ARG_CERT_FILE:-}" && -f "${SB_ARG_CERT_FILE:-}" && -n "${SB_ARG_KEY_FILE:-}" && -f "${SB_ARG_KEY_FILE:-}" ]] \
        || die 6 NEEDS_APPROVAL "--cdn nginx 需要真证书: 用 SB_ARG_CERT_FILE / SB_ARG_KEY_FILE 指一对 crt/key"
    kernel_lib_load
    mode=$(nginx_mode_str)
    [[ "$mode" != "none" ]] || die 3 UNSUPPORTED "本机没有可用的 nginx（宿主与 docker 容器都没探测到）"
    target=$(cdn_find_site_file "$DOMAIN") || target=""
    [[ -n "$target" ]] || die 6 NEEDS_APPROVAL \
        "nginx 里找不到 server_name $DOMAIN 的站点配置（只往已有 server{} 插 location，不新建 server 块）"
    cdn_site_has_tls "$target" || die 6 NEEDS_APPROVAL \
        "$DOMAIN 的站点没有 ssl_certificate（Cloudflare 回源需要 TLS）"
    frag="$ROOT/out/sb_cdn-nginx-location.conf"
    cdn_gen_nginx_conf "$frag" >/dev/null 2>>"$W/nginx.log" \
        || die 6 NEEDS_APPROVAL "生成 CDN location 片段失败（没有可走 CDN 的节点? 详见 $W/nginx.log）"
    # 只把**本域名**那一段交给 cdn_apply.py，避免把别人的 location 也插进来
    block="$W/cdn-block.conf"
    python3 - "$frag" "$block" "$DOMAIN" <<'PY'
import sys
frag, out, dom = sys.argv[1:4]
b = "# >>> SB-Panel CDN BEGIN %s >>>" % dom
e = "# <<< SB-Panel CDN END %s <<<" % dom
keep, on = [], False
for line in open(frag, encoding="utf-8", errors="replace"):
    if line.rstrip("\n") == b:
        on = True; continue
    if line.rstrip("\n") == e:
        on = False; continue
    if on:
        keep.append(line)
open(out, "w", encoding="utf-8").write("".join(keep))
PY
    [[ -s "$block" ]] || die 6 NEEDS_APPROVAL "片段里没有 $DOMAIN 的回源段落（节点没被判成 CDN 节点?）"
    rc=0
    python3 "$ROOT/conf/cdn_apply.py" --domain "$DOMAIN" --file "$target" \
        --block "$block" --nginx "$mode" >"$W/cdn_apply.log" 2>&1 || rc=$?
    sed -n '1,40p' "$W/cdn_apply.log" >&2
    case "$rc" in
        0) ;;
        1) die 6 NEEDS_APPROVAL "nginx -t 未通过：cdn_apply.py 已从 .sbpanel-bak 自动回滚，**没有 reload**" ;;
        3) die 6 NEEDS_APPROVAL "cdn_apply.py 拒绝写入（找不到 server 块或片段过期），未修改任何文件" ;;
        *) die 6 NEEDS_APPROVAL "cdn_apply.py 失败 (exit=$rc)，未修改任何文件" ;;
    esac
    if ! cdn_nginx_reload >>"$W/nginx.log" 2>&1; then
        # 契约 §9.1.d: reload 失败 → 恢复备份 + 再 nginx -t，绝不留半生效状态
        [[ -f "$target.sbpanel-bak" ]] && cp -a "$target.sbpanel-bak" "$target" 2>/dev/null
        nginx_syntax_ok "$mode" || logwarn "回滚后 nginx -t 仍失败，请人工检查 $target"
        die 6 NEEDS_APPROVAL "nginx reload 失败：已从 .sbpanel-bak 恢复备份"
    fi
    http_code=""
    if command -v curl >/dev/null 2>&1; then
        http_code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' -H "Host: $DOMAIN" http://127.0.0.1/ 2>/dev/null || true)
        [[ -z "$http_code" || "$http_code" == "000" ]] && logwarn "nginx 回读失败（配置已 reload，不影响回执）"
    fi
    sites=$(cdn_list_sites 2>/dev/null | cut -d'|' -f1 | sort -u | python3 -c 'import json,sys; print(json.dumps([l.strip() for l in sys.stdin if l.strip()], ensure_ascii=False))')
    CDN_DATA=$(python3 - "$mode" "$target" "$sites" "$http_code" "$nodes" "${SB_ARG_CERT_FILE:-}" <<'PY'
import json, sys
mode, target, sites, code, nodes, crt = sys.argv[1:7]
try:
    first = next(n for n in json.loads(nodes or "[]") if n.get("ok"))
except Exception:
    first = {}
print(json.dumps({
    "mode": "nginx", "applied": True,
    "host": "docker" if mode.startswith("docker:") else "host",
    "snippet": target,
    "existing_sites": json.loads(sites or "[]"),
    "ssl_certificate": crt or None,
    "upstream": ("127.0.0.1:%s" % first["port"]) if first.get("port") else None,
    "verify": {"http_code": int(code) if str(code).isdigit() else None},
    "reason": "",
}, ensure_ascii=False))
PY
)
}

cdn_remove() { # <domain>
    local dom="$1" mode target rc
    kernel_lib_load
    mode=$(nginx_mode_str)
    [[ "$mode" != "none" ]] || die 3 UNSUPPORTED "本机没有可用的 nginx（宿主与 docker 容器都没探测到）"
    target=$(cdn_find_site_file "$dom") || target=""
    [[ -n "$target" ]] || die 4 NOT_FOUND "nginx 里找不到 server_name $dom 的站点配置"
    rc=0
    python3 "$ROOT/conf/cdn_apply.py" --domain "$dom" --file "$target" --remove \
        --nginx "$mode" >"$W/cdn_remove.log" 2>&1 || rc=$?
    sed -n '1,40p' "$W/cdn_remove.log" >&2
    if (( rc != 0 )); then
        die 6 NEEDS_APPROVAL "移除 CDN location 块失败 (exit=$rc)，站点文件未改动"
    fi
    cdn_nginx_reload >>"$W/nginx.log" 2>&1 || logwarn "nginx reload 失败（片段已移除，请手工 reload）"
    REMOVE_DATA=$(python3 - "$dom" "$target" <<'PY'
import json, sys
print(json.dumps({"removed": [sys.argv[2]], "domain": sys.argv[1]},
                 ensure_ascii=False))
PY
)
}

# ------------------------------------------------------------------ §10 --profile
# 「一次装一整套」。组合只从 presets/profiles.conf 读（PCC 也只读它），
# 本层**不解析预置、不拼内核 JSON**：逐档串行 fork 单档路径（--preset），
# 再把每档的 JSON 回执聚合成 §10.2 的信封。好处是"建节点"的实现只有一份，
# 单档修好了 profile 自动跟着好；代价是每档多一次进程启动（~1s，可接受）。
load_profiles() { # <file>
    local f="$1" line n=0 key
    [[ -f "$f" ]] || die 3 UNSUPPORTED "找不到 $f（--profile / --list-profiles 需要它）"
    while IFS= read -r line || [[ -n "$line" ]]; do
        n=$((n + 1))
        line="${line%$'\r'}"
        [[ "$line" =~ ^[[:space:]]*$ || "$line" =~ ^[[:space:]]*# ]] && continue
        if [[ ! "$line" =~ ^[[:space:]]*([A-Z][A-Z0-9_]*)= ]]; then
            die 2 INVALID_ARGUMENT "组合文件 $f 第 $n 行不是大写变量赋值: $line"
        fi
        key="${BASH_REMATCH[1]}"
        case " $PROFILES_KEYS " in
            *" $key "*) ;;
            *) die 2 INVALID_ARGUMENT "组合文件 $f 第 $n 行是未知键: $key（允许: $PROFILES_KEYS）" ;;
        esac
        case "$line" in
            *'$('*|*'`'*|*';'*|*'|'*|*'&'*|*'>'*|*'<'*)
                die 2 INVALID_ARGUMENT "组合文件 $f 第 $n 行含命令字符: $line" ;;
        esac
        eval "$line" || die 2 INVALID_ARGUMENT "组合文件 $f 第 $n 行赋值失败: $line"
    done < "$f"
    return 0
}

profile_set() { # <name> → 该档的条目串（空 = 该档为空）
    case "${1,,}" in
        minimal)     printf '%s' "${PROFILE_MINIMAL:-}" ;;
        recommended) printf '%s' "${PROFILE_RECOMMENDED:-}" ;;
        full)        printf '%s' "${PROFILE_FULL:-}" ;;
        internal)    printf '%s' "${PROFILE_INTERNAL:-}" ;;
        *) return 1 ;;
    esac
}

split_entries() { # <"a, b ,c"> → 每行一个（去空白/空项）
    printf '%s' "$1" | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -v '^$' || true
}

is_cdn_capable() { # <entry-json> → 0 = 传输 ws/grpc/http/httpupgrade 且真证书（能挂 CDN）
    printf '%s' "$1" | python3 -c '
import json, sys
try:
    p = (json.load(sys.stdin).get("params") or {})
except Exception:
    raise SystemExit(1)
tr = p.get("transport") or ""
raise SystemExit(0 if tr in ("ws", "grpc", "http", "httpupgrade") and p.get("cert") == "real" else 1)
' 2>/dev/null
}

needs_cert() { # <entry-json> → 0 = schema 的 requires 里要 cert_file/key_file
    printf '%s' "$1" | python3 -c '
import json, sys
try:
    req = json.load(sys.stdin).get("requires") or []
except Exception:
    raise SystemExit(1)
raise SystemExit(0 if ("cert_file" in req or "key_file" in req) else 1)
' 2>/dev/null
}

certs_given() { # 0 = 真给了一对存在的 crt/key
    [[ -n "${SB_ARG_CERT_FILE:-}" && -f "${SB_ARG_CERT_FILE:-}" \
       && -n "${SB_ARG_KEY_FILE:-}" && -f "${SB_ARG_KEY_FILE:-}" ]]
}

prof_skip_add() { # <spec> <reason>
    python3 - "$1" "$2" <<'PY' >> "$W/prof_skipped.ndjson"
import json, sys
print(json.dumps({"preset": sys.argv[1], "reason": sys.argv[2]}, ensure_ascii=False))
PY
}

prof_node_add() { # <child-json> <spec> → 把子回执的 nodes[] 补 preset/action/err 后追加
    python3 - "$1" "$2" <<'PY' >> "$W/prof_nodes.ndjson"
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    d = {}
for n in (d.get("data") or {}).get("nodes") or []:
    n = dict(n)
    n["preset"] = sys.argv[2]
    n["action"] = "reuse" if n.get("reused") else "create"
    n["err"] = "" if n.get("ok") else (n.get("message") or "create failed")
    print(json.dumps(n, ensure_ascii=False))
PY
}

prof_fail_add() { # <spec> <code> <message>
    python3 - "$1" "$2" "$3" <<'PY' >> "$W/prof_nodes.ndjson"
import json, sys
print(json.dumps({"tag": None, "preset": sys.argv[1], "proto": None, "port": None,
                  "ok": False, "reused": False, "action": "error",
                  "code": sys.argv[2] or "INTERNAL", "err": sys.argv[3] or "create failed"},
                 ensure_ascii=False))
PY
}

list_profiles_main() {
    load_profiles "$PROFILES_FILE"
    local -a names=(minimal recommended full internal)
    local name set cnt first=1 line e
    if [[ "$JSON" == "1" ]]; then
        : > "$W/prof_list.ndjson"
        for name in "${names[@]}"; do
            set="$(profile_set "$name")" || set=""
            python3 - "$W/prof_list.ndjson" "$name" "$set" <<'PY'
import json, sys
path, name, raw = sys.argv[1], sys.argv[2], sys.argv[3]
items = [x.strip() for x in raw.split(",") if x.strip()]
with open(path, "a", encoding="utf-8") as fh:
    fh.write(json.dumps({"name": name, "count": len(items), "presets": items}, ensure_ascii=False) + "\n")
PY
        done
        data=$(python3 - "$W/prof_list.ndjson" "$PROFILES_FILE" "${PROFILE_TERMINAL_ONLY:-}" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
terms = [x for x in (sys.argv[3] or "").split() if x]
names = [r["name"] for r in rows]
print(json.dumps({"profiles": [r for r in rows if r["name"] != "internal"],
                  "internal": next((r for r in rows if r["name"] == "internal"), {"name": "internal", "count": 0, "presets": []}),
                  "terminal_only": terms,
                  "profiles_file": sys.argv[2],
                  "names": names}, ensure_ascii=False))
PY
)
        emit_json 1 OK "listed" "$data"
        exit 0
    fi
    printf 'presets/profiles.conf: %s\n\n' "$PROFILES_FILE"
    printf '%-13s %-5s %s\n' "profile" "档数" "组合"
    for name in "${names[@]}"; do
        set="$(profile_set "$name")" || set=""
        cnt=$(split_entries "$set" | wc -l | tr -d ' ')
        if (( cnt == 0 )); then
            printf '%-13s %-5s %s\n' "$name" 0 '（空）'
        else
            line=""
            while IFS= read -r e; do
                [[ -n "$e" ]] || continue
                [[ -n "$line" ]] && line+=", "
                line+="$e"
            done < <(split_entries "$set")
            printf '%-13s %-5s %s\n' "$name" "$cnt" "$line"
        fi
    done
    printf '\n无预置方案（已在 CREATE_PROTOS 里，可用 kctl server node create --params 建；任何 profile 都不含）: %s\n' \
        "${PROFILE_TERMINAL_ONLY:-无}"
    exit 0
}

profile_main() {
    load_profiles "$PROFILES_FILE"
    local -a specs=()
    local set spec name
    if ! set="$(profile_set "$PROFILE")"; then
        die 2 INVALID_ARGUMENT "未知的 profile: $PROFILE（可用: minimal recommended full internal）"
    fi
    while IFS= read -r spec; do [[ -n "$spec" ]] && specs+=("$spec"); done < <(split_entries "$set")
    if (( INCLUDE_INTERNAL )); then
        while IFS= read -r spec; do
            [[ -n "$spec" ]] || continue
            case " ${specs[*]-} " in *" $spec "*) continue ;; esac
            specs+=("$spec")
        done < <(split_entries "${PROFILE_INTERNAL:-}")
    fi
    (( ${#specs[@]} )) || die 3 UNSUPPORTED \
        "profile ${PROFILE} 在本内核是空的：组合里没有非交互可建的预置（见 --list-profiles）"

    # ---- 先把整档校验完：条目不存在要在动手之前就退 2，不留半套 ----
    local -a S_PROTO=() S_ID=() S_ENTRY=()
    local i=0
    for spec in "${specs[@]}"; do
        if ! preset_probe "$spec"; then
            allids=""
            for p in $PROTO_LIST; do allids+=" $(proto_preset_ids "$p")"; done
            die 2 INVALID_ARGUMENT "profile ${PROFILE} 里的条目不存在: $spec（可用:${allids:- 无}）"
        fi
        S_PROTO+=("$P_PROTO"); S_ENTRY+=("$P_ENTRY")
        S_ID+=("$(printf '%s' "$P_ENTRY" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("id") or "")')")
        i=$((i + 1))
    done

    # ---- dry-run：只算计划（契约 §10.5 ⑮ 就是数这个）----
    if (( DRY_RUN )); then
        : > "$W/prof_nodes.ndjson"; : > "$W/prof_skipped.ndjson"
        i=0
        for spec in "${specs[@]}"; do
            python3 - "$W/prof_nodes.ndjson" "$spec" "${S_ID[$i]}" "${S_PROTO[$i]}" \
                      "${S_ENTRY[$i]}" "$COUNT" "$TIER" "$CDN_MODE" <<'PY'
import json, sys
path, spec, pid, proto, entry, count, tier, cdn = sys.argv[1:9]
pp = (json.loads(entry).get("params") or {})
for _ in range(int(count)):
    print(json.dumps({"tag": None, "preset": spec, "proto": proto, "port": None,
                      "transport": pp.get("transport") or None,
                      "security": pp.get("cert") or "none",
                      "enc": bool(pp.get("ech")), "reused": False, "config": None,
                      "ok": True, "action": "plan", "err": "", "dry_run": True,
                      "tier": tier}, ensure_ascii=False),
          file=open(path, "a", encoding="utf-8"))
PY
            i=$((i + 1))
        done
        data=$(python3 - "$W/prof_nodes.ndjson" "$PROJECT" "$PROFILE" "$TIER" "$CDN_MODE" <<'PY'
import json, sys
nodes = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
print(json.dumps({"project": sys.argv[2], "profile": sys.argv[3], "preset": None,
                  "tier": sys.argv[4], "dry_run": True,
                  "params": {"tier": sys.argv[4], "count": None},
                  "nodes": nodes, "count": len(nodes), "ok_count": len(nodes),
                  "fail_count": 0, "skipped": [], "skipped_count": 0,
                  "service": "unchanged",
                  "cdn": {"mode": sys.argv[5], "applied": False,
                          "reason": "dry-run: 未落地" if sys.argv[5] != "off" else ""}},
                 ensure_ascii=False))
PY
)
        if [[ "$JSON" == "1" ]]; then
            emit_json 1 OK "dry-run" "$data"
        else
            printf 'dry-run: profile=%s tier=%s 档数=%d（每档 %s 个）\n' \
                "$PROFILE" "$TIER" "${#specs[@]}" "$COUNT"
            for spec in "${specs[@]}"; do
                printf '  %s\n' "$spec"
            done
        fi
        exit 0
    fi

    # ---- 真装：入口是 nginx 时先整体 preflight（缺 nginx/站点/证书 → 一台都不建）----
    [[ "$CDN_MODE" == "nginx" ]] && cdn_nginx_preflight

    : > "$W/prof_nodes.ndjson"; : > "$W/prof_skipped.ndjson"
    # 给子进程的"清空 PORT"覆盖文件（见下面 cargs 里为什么需要）
    printf 'PORT=\n' > "$W/profile-child.conf"
    FAIL_RC=0; FAIL_CODE=""; FAIL_MSG=""
    local rc=0 child_out errf code msg
    i=0
    for spec in "${specs[@]}"; do
        i=$((i + 1))
        # 需要真证书而没给 → 进 skipped[]，不整单失败（契约 §10.1 最后一条）
        if needs_cert "${S_ENTRY[$i-1]}" && ! certs_given; then
            logwarn "跳过 $spec: 需要真证书"
            prof_skip_add "$spec" "缺可信证书（没给 SB_ARG_CERT_FILE / SB_ARG_KEY_FILE）"
            continue
        fi
        # CDN 档没有域名 → 建出来也接不上（客户端要连域名），同样记 skipped
        if is_cdn_capable "${S_ENTRY[$i-1]}" && [[ -z "$DOMAIN" ]]; then
            logwarn "跳过 $spec: CDN 档需要 --domain"
            prof_skip_add "$spec" "缺域名（--domain）：CDN 档的 SNI/回源要靠它"
            continue
        fi
        local -a cargs=(--preset "${S_ID[$i-1]}" --proto "${S_PROTO[$i-1]}" \
                        --tier "$TIER" --count "$COUNT" --on-exist "$ON_EXIST" --json)
        # 子进程会**再读一遍** presets/defaults.conf：那里若写了 PORT，每一档都会
        # 去抢同一个端口（第 2 档必 CONFLICT）。用一张只写 PORT= 的 -f 把它清空
        # （-f 覆盖 defaults.conf，命令行又覆盖 -f，所以不会影响任何显式值）。
        cargs+=(-f "$W/profile-child.conf")
        [[ -n "$DOMAIN" ]]     && cargs+=(--domain "$DOMAIN")
        [[ -n "$TAG_PREFIX" ]] && cargs+=(--tag-prefix "$TAG_PREFIX")
        # --cdn 只交给**能挂 CDN 的档**：UDP/REALITY/自签档被 --cdn 改写只会
        # 变成"监听 127.0.0.1 却没人回源"的废节点。
        if [[ "$CDN_MODE" != "off" ]] && is_cdn_capable "${S_ENTRY[$i-1]}"; then
            cargs+=(--cdn "$CDN_MODE")
        else
            cargs+=(--cdn off)
        fi
        child_out="$W/prof.$i.json"; errf="$W/prof.$i.err"
        rc=0
        bash "$SELF_SCRIPT" "${cargs[@]}" >"$child_out" 2>"$errf" || rc=$?
        [[ -s "$errf" ]] && sed 's/^/    /' "$errf" >&2
        if (( rc == 0 )) && python3 -c '
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    raise SystemExit(1)
raise SystemExit(0 if d.get("ok") else 1)' "$child_out" 2>/dev/null; then
            prof_node_add "$child_out" "$spec"
            continue
        fi
        code=$(python3 -c '
import json, sys
try: print(json.load(open(sys.argv[1], encoding="utf-8")).get("code") or "INTERNAL")
except Exception: print("INTERNAL")' "$child_out" 2>/dev/null)
        msg=$(python3 -c '
import json, sys
try: print(json.load(open(sys.argv[1], encoding="utf-8")).get("message") or "create failed")
except Exception: print("create failed")' "$child_out" 2>/dev/null)
        if (( rc == 6 )); then
            # 需要人工介入 = 缺先决条件，不是"装失败"：如实记 skipped 并带原因
            logwarn "跳过 $spec: ${msg:-需要人工介入}"
            prof_skip_add "$spec" "${msg:-需要人工介入}"
            continue
        fi
        log "档 $spec 失败: ${code:-INTERNAL} ${msg:-}"
        prof_fail_add "$spec" "$code" "$msg"
        if (( FAIL_RC == 0 )); then FAIL_RC="$rc"; FAIL_CODE="$code"; FAIL_MSG="$msg"; fi
    done

    # ---- 聚合回执（契约 §10.2）----
    local okcount failcount skipcount
    okcount=$(python3 -c '
import json, sys
print(sum(1 for l in open(sys.argv[1], encoding="utf-8") if l.strip() and json.loads(l).get("ok")))' "$W/prof_nodes.ndjson")
    failcount=$(python3 -c '
import json, sys
print(sum(1 for l in open(sys.argv[1], encoding="utf-8") if l.strip() and not json.loads(l).get("ok")))' "$W/prof_nodes.ndjson")
    skipcount=$(wc -l < "$W/prof_skipped.ndjson" | tr -d ' ')
    # 全跳过 / 一台没成：不许报成功（契约 §5 "不许失败但退 0"）
    if (( okcount == 0 )) && (( failcount == 0 )); then
        local why
        why=$(python3 -c '
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
print("; ".join("%s: %s" % (r.get("preset"), r.get("reason")) for r in rows) or "没有可建的档")' "$W/prof_skipped.ndjson")
        die 6 NEEDS_APPROVAL "profile ${PROFILE} 一档都没建成（全部跳过）: $why" \
            "{\"profile\":\"$PROFILE\",\"step\":\"create\",\"skipped\":$skipcount}"
    fi

    CDN_DATA=$(python3 - "$W/prof_nodes.ndjson" "$CDN_MODE" "$W/prof.$i.json" <<'PY'
import json, sys, glob, os
nodesf, mode = sys.argv[1], sys.argv[2]
nodes = [json.loads(l) for l in open(nodesf, encoding="utf-8") if l.strip()]
okn = [n for n in nodes if n.get("ok")]
if mode == "off":
    print(json.dumps({"mode": "off", "applied": False, "reason": ""}, ensure_ascii=False)); raise SystemExit(0)
best = None
for f in sorted(glob.glob(os.path.join(os.path.dirname(nodesf), "prof.*.json"))):
    try:
        c = (json.load(open(f, encoding="utf-8")).get("data") or {}).get("cdn") or {}
    except Exception:
        continue
    if c.get("applied"):
        best = c
if best:
    print(json.dumps(best, ensure_ascii=False))
elif mode == "argo":
    port = next((n.get("port") for n in okn if n.get("port")), None)
    print(json.dumps({"mode": "argo", "applied": False,
                      "upstream": ("127.0.0.1:%s" % port) if port else None,
                      "reason": "隧道与域名回写由 PCC 负责（本脚本不起 cloudflared）"},
                     ensure_ascii=False))
else:
    print(json.dumps({"mode": mode, "applied": False, "reason": "未落地"}, ensure_ascii=False))
PY
)

    okv=1; (( FAIL_RC != 0 )) && okv=0
    msg="installed"; (( okv )) || msg="failed (部分档失败)"
    data=$(python3 - "$W/prof_nodes.ndjson" "$W/prof_skipped.ndjson" "$PROJECT" \
                  "$PROFILE" "$TIER" "$CDN_DATA" "$msg" <<'PY'
import json, sys
nodesf, skipf, project, profile, tier, cdn, msg = sys.argv[1:8]
nodes = [json.loads(l) for l in open(nodesf, encoding="utf-8") if l.strip()]
skipped = [json.loads(l) for l in open(skipf, encoding="utf-8") if l.strip()]
okn = sum(1 for n in nodes if n.get("ok"))
bad = len(nodes) - okn
print(json.dumps({"project": project, "profile": profile, "preset": None,
                  "tier": tier, "dry_run": False,
                  "nodes": nodes, "count": len(nodes), "ok_count": okn,
                  "fail_count": bad, "skipped": skipped, "skipped_count": len(skipped),
                  "service": "reloaded", "cdn": json.loads(cdn or "{}")},
                 ensure_ascii=False))
PY
)
    if [[ "$JSON" == "1" ]]; then
        emit_json "$okv" "$([[ $okv == 1 ]] && echo OK || echo PARTIAL)" "$msg" "$data"
    else
        printf '%s\n' "$data" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print("profile=%s tier=%s 档数=%d ok=%d fail=%d skipped=%d" % (
    d["profile"], d["tier"], d["count"], d["ok_count"], d["fail_count"], d["skipped_count"]))
for n in d["nodes"]:
    if n.get("ok"):
        print("  %-8s %-28s %-26s port=%-6s %-7s %-8s%s" % (
            "OK", n.get("preset"), n.get("tag"), n.get("port"),
            n.get("transport") or "-", n.get("security") or "-",
            "  (reused)" if n.get("reused") else ""))
    else:
        print("  %-8s %-28s %s %s" % ("FAILED", n.get("preset"), n.get("code"), n.get("err")))
for s in d["skipped"]:
    print("  %-8s %-28s %s" % ("SKIP", s.get("preset"), s.get("reason")))
print("cdn: %s" % json.dumps(d.get("cdn"), ensure_ascii=False))
'
    fi
    (( FAIL_RC == 0 )) && exit 0
    exit "$FAIL_RC"
}

# ------------------------------------------------------------------ 主流程
if (( LIST_PROFILES )); then
    list_profiles_main
fi
if [[ -n "$PROFILE" ]]; then
    profile_main
fi

if [[ -n "$CDN_REMOVE" ]]; then
    cdn_remove "$CDN_REMOVE"
    [[ "$JSON" == "1" ]] && emit_json 1 OK "removed" "$REMOVE_DATA"
    exit 0
fi

[[ -n "$PRESET" ]] || die 2 INVALID_ARGUMENT "PRESET 为空且没有内建默认（--preset 必填）"

# 预置 id → proto（--proto 给错时明确冲突，不静默换协议）
if ! preset_probe "$PRESET"; then
    allids=""
    for p in $PROTO_LIST; do allids+=" $(proto_preset_ids "$p")"; done
    die 2 INVALID_ARGUMENT "预置方案不存在: $PRESET（可用:${allids:- 无}）"
fi
if [[ -n "$PROTO" && "$PROTO" != "$P_PROTO" ]]; then
    # --proto 是命令行显式给的 → 真冲突，拒绝（预置不能跨协议复用）。
    # 只来自 presets/defaults.conf 的 PROTO 是"出厂配对"，用户用 --preset
    # 换协议时它会过期 —— 这种情况下按预置反查结果走，并明确告警。
    if [[ "${PROTO_EXPLICIT:-0}" == "1" ]]; then
        die 2 INVALID_ARGUMENT "--proto $PROTO 与预置 $PRESET 所属协议 $P_PROTO 不一致（预置不能跨协议复用）"
    fi
    logwarn "presets/defaults.conf 里的 PROTO=$PROTO 与预置 $PRESET 不匹配，按预置改用 $P_PROTO"
fi
PROTO="$P_PROTO"

PRESET_PARAMS="$(printf '%s' "$P_ENTRY" | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin).get("params") or {}, ensure_ascii=False))')"
PRESET_LABEL="$(printf '%s' "$P_ENTRY" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("label") or "")')"
PRESET_TAGID="$(printf '%s' "$P_ENTRY" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("tag") or "")')"

CDN_SKIP_REASON=""
CDN_DEGRADED=0
# --cdn auto：只读探测；有 nginx + 域名 + 真证书 + 站点 TLS 才选 nginx，否则 none。
# 不安装 nginx、不登录/创建/启动 Argo。
if [[ "$CDN_MODE" == "auto" ]]; then
    _acert=$(printf '%s' "$PRESET_PARAMS" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("cert") or "")')
    if [[ "$_acert" == "real" ]] && cdn_nginx_ready_probe; then
        CDN_MODE="nginx"
    else
        CDN_MODE="off"
        [[ -n "$CDN_READY_REASON" ]] || CDN_READY_REASON="预置证书档不是 real"
    fi
fi
# 显式证书必须过预检；没有证书的直连/Argo 不要求证书。
case "$CDN_MODE" in
    nginx) : ;;                       # 由 cdn_nginx_preflight 在探完 nginx 后校验（保 3 优先）
    argo)  cert_require_or_die argo ;;
    *)     cert_require_or_die direct ;;
esac

if [[ "$CDN_MODE" == "nginx" ]]; then
    _cert=$(printf '%s' "$PRESET_PARAMS" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("cert") or "")')
    [[ "$_cert" == "real" ]] || die 6 NEEDS_APPROVAL \
        "--cdn nginx 需要真证书预置（如 ws-cdn / grpc-cdn / ws-cdn-ech）: 预置 $PRESET 的证书档是 ${_cert:-无}"
fi
if [[ "$CDN_MODE" == "argo" ]]; then
    # argo 不做 nginx 探测，证书要求在这里直接给出；nginx 模式交给
    # cdn_nginx_preflight（它先探 nginx 再要证书 —— 没 nginx 时按 §9.1.1 退 3，
    # 不该先拿"缺证书"把人拦住）。
    _need=$(printf '%s' "$P_ENTRY" | python3 -c 'import json,sys; print("1" if json.load(sys.stdin).get("requires") else "")')
    if [[ -n "$_need" ]]; then
        [[ -n "${SB_ARG_CERT_FILE:-}" && -f "${SB_ARG_CERT_FILE:-}" && -n "${SB_ARG_KEY_FILE:-}" && -f "${SB_ARG_KEY_FILE:-}" ]] \
            || die 6 NEEDS_APPROVAL "预置 $PRESET 需要真证书: 用 SB_ARG_CERT_FILE / SB_ARG_KEY_FILE 指一对 crt/key"
    fi
fi

PARAMS="$(build_params)"

STATE_FILE="$STATE_DIR/$(state_slug).json"
live_nodes > "$W/live.ndjson" || true
python3 - "$STATE_FILE" 2>/dev/null <<'PY' > "$W/state.ndjson" || : > "$W/state.ndjson"
import json, sys
try:
    doc = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    raise SystemExit(0)
for n in doc.get("nodes") or []:
    print(json.dumps(n, ensure_ascii=False))
PY

# ---- dry-run：只打印计划，不建不改不重启 ----
if (( DRY_RUN )); then
    plan_nodes=$(python3 - "$PARAMS" "$PRESET" "$PROTO" "$COUNT" "$PRESET_PARAMS" <<'PY'
import json, sys
params, preset, proto, count, pparams = json.loads(sys.argv[1] or "{}"), sys.argv[2], sys.argv[3], int(sys.argv[4]), json.loads(sys.argv[5] or "{}")
nodes = []
for _ in range(count):
    nodes.append({"tag": None, "proto": proto, "preset": preset, "port": params.get("port"),
                  "transport": pparams.get("transport") or None,
                  "security": pparams.get("cert") or "none",
                  "enc": bool(pparams.get("ech")), "reused": False,
                  "config": None, "dry_run": True})
print(json.dumps(nodes, ensure_ascii=False))
PY
)
    data=$(python3 - "$PROJECT" "$PROTO" "$PRESET" "$PRESET_LABEL" "$TIER" "$plan_nodes" "$PARAMS" "$CDN_MODE" <<'PY'
import json, sys
project, proto, preset, label, tier, nodes, params, cdn = sys.argv[1:9]
print(json.dumps({"project": project, "proto": proto, "preset": preset, "preset_label": label,
                  "tier": tier, "dry_run": True, "params": json.loads(params),
                  "nodes": json.loads(nodes), "count": len(json.loads(nodes)),
                  "service": "unchanged",
                  "cdn": {"mode": cdn, "applied": False,
                          "reason": "dry-run: 未落地" if cdn != "off" else ""}},
                 ensure_ascii=False))
PY
)
    if [[ "$JSON" == "1" ]]; then emit_json 1 OK "dry-run" "$data"; else
        printf 'dry-run: preset=%s (%s) proto=%s tier=%s count=%s port=%s\n' \
            "$PRESET" "$PRESET_LABEL" "$PROTO" "$TIER" "$COUNT" "${PORT:-<auto>}"
        printf 'params: %s\n' "$PARAMS"
    fi
    exit 0
fi

# ---- 真建 ----
# 入口是 nginx 时先在**建节点之前**把 nginx 侧条件全部验完：没有 nginx /
# 没有该域名的站点 / 站点没 TLS / 没有真证书 → 直接按契约退出码收尾，
# 不留下一个"建好了却接不上入口"的孤儿节点（§9.1.1）。
if [[ "$CDN_MODE" == "nginx" ]]; then
    if cdn_nginx_ready_probe; then
        cdn_nginx_preflight
    elif [[ "$CDN_FALLBACK" == "skip" ]]; then
        logwarn "--cdn nginx 预检失败，按 --cdn-fallback=skip 跳过 CDN 入口: $CDN_READY_REASON"
        CDN_SKIP_REASON="$CDN_READY_REASON"
        CDN_DEGRADED=1
        CDN_MODE="off"
    else
        cdn_nginx_preflight   # 给出与原来一致的退出码/原因（无 nginx=3，缺证书=6）
    fi
fi

FAIL_RC=0; FAIL_NODE=0; FAIL_CODE=""; FAIL_MSG=""
for (( i = 1; i <= COUNT; i++ )); do
    reused=0; tag=""; port=""; cfg=""; tr=""; sec=""; enc=0
    # 1) 本脚本上次建的（state 里有、现存活）→ reuse（不换凭据）
    # COUNT>1 时只让第 1 个复用；其余必须真建，否则回执会拿同一个 tag 冒充多个节点。
    if [[ "$ON_EXIST" != "recreate" ]] && (( i == 1 )) && [[ -s "$W/state.ndjson" ]]; then
        sline=$(state_pick)
        if [[ -z "$sline" ]]; then
            logwarn "state 里有记录，但没有一条仍指向本脚本建的节点（tag 被别的节点复用、或节点已删），按新建处理"
        fi
        stag=$(printf '%s' "$sline" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("tag") or "")' 2>/dev/null)
        if [[ -n "$stag" ]]; then
            reused=1; tag="$stag"
            port=$(printf '%s' "$sline" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("port") or "")' 2>/dev/null)
            cfg=$(printf '%s' "$sline" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("config") or "")' 2>/dev/null)
            tr=$(printf '%s' "$sline" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("transport") or "")' 2>/dev/null)
            sec=$(printf '%s' "$sline" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("security") or "")' 2>/dev/null)
            enc=$(printf '%s' "$sline" | python3 -c 'import json,sys; print(1 if json.load(sys.stdin).get("enc") else 0)' 2>/dev/null)
        fi
    fi
    # 2) 外部已存在的同端口节点（显式 --port）→ 也 reuse，不重复占端口
    if (( ! reused )) && [[ -n "$PORT" ]]; then
        adopt=$(python3 - "$W/live.ndjson" "$PORT" "$PROTO" <<'PY'
import json, sys
try:
    lines = [l for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
except OSError:
    raise SystemExit(0)
for l in lines:
    try:
        n = json.loads(l)
    except Exception:
        continue
    if str(n.get("port")) == str(sys.argv[2]) and n.get("protocol") == sys.argv[3]:
        print("%s\t%s\t%s" % (n.get("id"), n.get("port"), n.get("file") or ""))
        break
PY
)
        if [[ -n "$adopt" ]]; then
            IFS=$'\t' read -r tag port cfgf <<< "$adopt"
            reused=1; tr=""; sec=""; enc=0
            cfg="${cfgf:+$ROOT/config/$cfgf}"
        fi
    fi
    if (( reused )); then
        logok "复用已有节点: $tag (端口 $port)"
        N_OK=1 N_TAG="$tag" N_PROTO="$PROTO" N_PORT="$port" N_TR="$tr" N_SEC="$sec" \
            N_ENC="$enc" N_REUSED=1 N_CFG="$cfg" node_line
        continue
    fi
    # 3) recreate：删前先备份片段（可回滚）
    if [[ "$ON_EXIST" == "recreate" ]] && [[ -s "$W/state.ndjson" ]]; then
        # 认错了就是**删别人的节点**：只有"state 记的落盘文件与现况一致"才允许删
        sline=$(state_pick)
        stag=$(printf '%s' "$sline" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("tag") or "")' 2>/dev/null)
        if [[ -n "$stag" ]] && node_exists "$stag"; then
            bdir="$ROOT/backup/preset-recreate-$(date -u +%Y%m%dT%H%M%SZ)"
            mkdir -p "$bdir" 2>/dev/null || die 6 NEEDS_APPROVAL "无法创建回滚备份目录: $bdir"
            cfgf=$(python3 - "$W/live.ndjson" "$stag" <<'PY'
import json, sys
for l in open(sys.argv[1], encoding="utf-8"):
    try:
        n = json.loads(l)
    except Exception:
        continue
    if n.get("id") == sys.argv[2]:
        print(n.get("file") or ""); break
PY
)
            [[ -n "$cfgf" && -f "$ROOT/config/$cfgf" ]] && cp -a "$ROOT/config/$cfgf" "$bdir/" 2>/dev/null
            for a in "$ROOT"/out/sb_client-"$stag"* "$ROOT"/out/sb_share-"$stag"*; do
                [[ -e "$a" ]] && cp -a "$a" "$bdir/" 2>/dev/null
            done
            logwarn "recreate: 已备份 $stag 的片段到 $bdir，删除后重建"
            bash "$KC" server node remove --name "$stag" --json >/dev/null 2>&1 \
                || logwarn "recreate: 删除 $stag 失败，继续尝试新建"
            : > "$W/state.ndjson"
        fi
    fi

    # 4) create
    out="$W/create.$i.json"
    rc=0
    # --proto 必须显式传: kctl 不会从 preset 反查协议（预置 id 在不同协议下
    # 可以重名），不传就会落到它的默认协议上，预置最多个把协议悄悄换掉。
    kctl_json server node create --proto "$PROTO" --params "$PARAMS" > "$out" 2>>"$W/kctl.log" || rc=$?
    if (( rc != 0 )) || ! python3 -c '
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    raise SystemExit(1)
raise SystemExit(0 if d.get("ok") else 1)' "$out" 2>/dev/null; then
        code=$(python3 -c '
import json, sys
try: print(json.load(open(sys.argv[1])).get("code") or "INTERNAL")
except Exception: print("INTERNAL")' "$out" 2>/dev/null)
        msg=$(python3 -c '
import json, sys
try: print(json.load(open(sys.argv[1])).get("message") or "create failed")
except Exception: print("create failed")' "$out" 2>/dev/null)
        derc=$(map_rc "$rc" "$code")
        log "节点 $i 创建失败: ${code:-INTERNAL} ${msg:-}"
        N_OK=0 N_PROTO="$PROTO" N_CODE="$code" N_MSG="$msg" node_line
        if (( FAIL_RC == 0 )); then
            FAIL_RC="$derc"; FAIL_NODE="$i"; FAIL_CODE="$code"; FAIL_MSG="$msg"
        fi
        continue
    fi
    # 5) 回执 → 节点描述
    tag=""; port=""; tr=""; sec=""; enc=""; cfg=""
    read -r tag port tr sec enc cfg < <(python3 - "$out" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
data = d.get("data") or {}
eff = data.get("effective") or {}
cert = eff.get("cert") or ""
sec = "reality" if cert == "reality" else ("tls" if cert in ("self", "real") else "none")
print(data.get("node") or "-", data.get("port") or "-",
      eff.get("transport") or "tcp", sec,
      "1" if eff.get("ech") else "0", data.get("config") or "-")
PY
)
    if [[ -z "$tag" || "$tag" == "-" ]]; then
        log "节点 $i 回执缺少 data.node（拒绝报告假成功）"
        N_OK=0 N_PROTO="$PROTO" N_CODE=INTERNAL N_MSG="回执缺少 data.node" node_line
        (( FAIL_RC == 0 )) && FAIL_RC=1
        continue
    fi
    enc="${enc:-0}"; sec="${sec:-none}"
    logok "已创建 $tag (端口 $port, $tr, $sec$([[ "$enc" == "1" ]] && echo ', ECH'))"
    state_add "$tag" "$port" "$tr" "$sec" "$enc" "$cfg"
    N_OK=1 N_TAG="$tag" N_PROTO="$PROTO" N_PORT="$port" N_TR="$tr" N_SEC="$sec" \
        N_ENC="$enc" N_REUSED=0 N_CFG="$cfg" node_line
done

[[ -s "$W/kctl.log" ]] && sed -n '1,40p' "$W/kctl.log" >&2
okcount=$(python3 -c '
import json, sys
n = 0
for l in open(sys.argv[1], encoding="utf-8"):
    if l.strip() and json.loads(l).get("ok"):
        n += 1
print(n)' "$W/nodes.ndjson")
(( okcount > 0 )) || die "${FAIL_RC:-1}" "${FAIL_CODE:-INTERNAL}" \
    "${FAIL_MSG:-没有任何节点创建成功（拒绝报告成功）}" \
    "{\"step\":\"create\",\"failed\":true$( [[ -n "$PORT" ]] && printf ',\"port\":%s' "$PORT" )}"

# ---- CDN 落地 ----
CDN_DATA=$(python3 - "$CDN_MODE" <<'PY'
import json, sys
m = sys.argv[1]
print(json.dumps({"mode": m, "applied": False,
                  "reason": "" if m == "off" else "未落地"}, ensure_ascii=False))
PY
)
case "$CDN_MODE" in
    off) ;;
    argo)
        upstream_port=$(python3 -c '
import json, sys
for l in open(sys.argv[1], encoding="utf-8"):
    if not l.strip():
        continue
    n = json.loads(l)
    if n.get("ok") and n.get("port"):
        print(n["port"]); break' "$W/nodes.ndjson")
        CDN_DATA=$(python3 - "$upstream_port" <<'PY'
import json, sys
port = sys.argv[1] if len(sys.argv) > 1 else ""
print(json.dumps({"mode": "argo", "applied": False,
                  "deployed": False, "tunnel_required": True,
                  "upstream": ("127.0.0.1:%s" % port) if port else None,
                  "reason": "内核不自动登录/创建/启动 Argo 隧道，也不写域名；需要 PCC "
                            "用已有授权隧道调用 tunnel attach（--argo-tunnel/--argo-host"
                            " + landing 登记）。本脚本只把节点摆成回源形态，不起 cloudflared"},
                 ensure_ascii=False))
PY
)
        ;;
    nginx)
        nodes_json=$(python3 - "$W/nodes.ndjson" <<'PY'
import json, sys
out = []
for l in open(sys.argv[1], encoding="utf-8"):
    if l.strip():
        n = json.loads(l)
        if n.get("ok"):
            out.append(n)
print(json.dumps(out, ensure_ascii=False))
PY
)
        cdn_nginx_apply "$nodes_json"
        ;;
esac

# 统一回执字段：requested/fallback/degraded/skipped（applied=true 只来自真实成功）
CDN_DATA=$(python3 - "$CDN_DATA" "$CDN_REQUESTED" "$CDN_FALLBACK" \
                   "$CDN_DEGRADED" "$CDN_SKIP_REASON" "${CDN_READY_REASON:-}" <<'PY'
import json, sys
raw, requested, fallback, degraded, skip, ready_reason = sys.argv[1:7]
try:
    d = json.loads(raw or "{}")
except Exception:
    d = {}
d["requested"] = requested or d.get("mode", "off")
d["fallback"] = fallback
d["degraded"] = bool(degraded == "1" or d.get("degraded") is True)
if skip:
    d["skipped"] = list(d.get("skipped") or []) + [skip]
    if not d.get("reason"):
        d["reason"] = skip
if d.get("requested") == "auto":
    d["auto_selected"] = "nginx" if d.get("mode") == "nginx" else "none"
    if d.get("mode") != "nginx" and not d.get("reason") and ready_reason:
        d["reason"] = ready_reason
print(json.dumps(d, ensure_ascii=False))
PY
)

# ---- 信封 ----
okv=1
(( FAIL_RC != 0 )) && okv=0
msg="installed"; (( okv )) || msg="failed"
data=$(python3 - "$W/nodes.ndjson" "$PROJECT" "$PROTO" "$PRESET" "$PRESET_LABEL" "$TIER" \
              "$CDN_DATA" "$msg" "$FAIL_NODE" <<'PY'
import json, sys
nodesf, project, proto, preset, label, tier, cdn, msg, failn = sys.argv[1:10]
nodes, nok, nbad = [], 0, 0
for line in open(nodesf, encoding="utf-8"):
    if not line.strip():
        continue
    n = json.loads(line)
    if n.get("ok"):
        nok += 1
    else:
        nbad += 1
    nodes.append(n)
d = {"project": project, "proto": proto, "preset": preset, "preset_label": label,
     "tier": tier, "dry_run": False, "nodes": nodes, "count": nok,
     "service": "reloaded", "cdn": json.loads(cdn or "{}")}
if nbad:
    d["failed"] = nbad
    d["failed_node"] = int(failn or 0)
print(json.dumps(d, ensure_ascii=False))
PY
)

if [[ "$JSON" == "1" ]]; then
    emit_json "$okv" "$([[ $okv == 1 ]] && echo OK || echo PARTIAL)" "$msg" "$data"
else
    printf '%s\n' "$data" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print("preset=%s (%s) proto=%s tier=%s count=%d" % (d["preset"], d.get("preset_label") or "",
      d.get("proto"), d["tier"], d["count"]))
for n in d["nodes"]:
    if n.get("ok"):
        print("  %-30s port=%-6s %-7s %-8s%s" % (n.get("tag"), n.get("port"),
              n.get("transport") or "-", n.get("security") or "-",
              "  (reused)" if n.get("reused") else ""))
    else:
        print("  FAILED %s: %s %s" % (n.get("proto"), n.get("code"), n.get("message")))
print("cdn: %s" % json.dumps(d.get("cdn"), ensure_ascii=False))
'
fi

(( FAIL_RC == 0 )) && exit 0
exit "$FAIL_RC"
