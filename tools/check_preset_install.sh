#!/bin/bash
# ==============================================================
# tools/check_preset_install.sh —— install-preset.sh 的契约自测
# 契约: handoff/_tasks/20261214-pcc-presets/output/CONTRACT-install-preset.md
#
# §8 的 8 条 + §9.4 的 4 条:
#   ① --help 退 0                    ② 未知参数退 2（不许静默忽略）
#   ③ --dry-run 不产生文件/不重启      ④ --json 可被 python json.loads 解析
#   ⑤ 优先级 CLI > -f > defaults.conf ⑥ 幂等：连跑两次第二次数目不变且 reused=true
#   ⑦ 失败路径：占用端口 → 退 4 且 ok:false
#   ⑧ 无系统接管（不写 iptables/ufw、不装 nginx、不写 ~/.bashrc；
#      nginx 落地只能走内核既有 conf/cdn_apply.py，不许第二份实现）
#   ⑨ --cdn nginx 在"没有 nginx"的机器上退 3
#   ⑩ --cdn nginx 的 location 块带内核托管标记，且 nginx -t 被调用、reload 被调用
#   ⑪ nginx -t 失败：站点文件逐字节恢复、备份在、**绝不 reload**
#   ⑫ --cdn argo 不起任何进程（pgrep cloudflared 前后一致），applied=false 且给 upstream
#
# §10.5 的 5 条（--profile 一整套）:
#   ⑬ --profile 与 --preset 同时给 → 退 2（且一个节点都不许建）
#   ⑭ --list-profiles 列出 minimal/recommended/full 及各自组合（与 presets/profiles.conf 对账）
#   ⑮ --profile recommended --dry-run：节点数 == profiles.conf 里的条数（内部档不在其中）
#   ⑯ 真装 recommended：逐节点核对 tag/协议/端口/监听地址；失败节点进 skipped/err，不许报成功
#   ⑰ 幂等：同一 profile 连跑两次，第二次全部 reused=true 且节点数不变
#
# ⑨~⑪ 用 **stub docker + 一次性 conf.d** 在沙箱里跑（不碰宿主/线上 nginx）；
# ⑩⑪ 需要一个"真实签发"的证书让节点被判成 CDN 节点，用 --cert-dir 指证书目录
# （找不到就 SKIP 这两条）。
#
# 用法:
#   bash tools/check_preset_install.sh                      # 自动找安装根
#   bash tools/check_preset_install.sh --root DIR --cert-dir /path/to/certs
#   bash tools/check_preset_install.sh --keep               # 保留沙箱（排查用）
#
# 退出码: 0 全绿 / 1 有 FAIL / 2 环境不满足（缺安装根/脚本）
# ==============================================================
set -u
set -o pipefail

SELF="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
SRC="$(cd "$SELF/.." && pwd)"
ROOT=""; CERT_DIR=""; KEEP=0
while (( $# )); do
    case "$1" in
        --root)     ROOT="${2:-}"; shift 2 ;;
        --cert-dir) CERT_DIR="${2:-}"; shift 2 ;;
        --keep)     KEEP=1; shift ;;
        -h|--help)  sed -n '2,32p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *)          echo "未知参数: $1 (试试 --help)" >&2; exit 2 ;;
    esac
done
if [[ -z "$ROOT" ]]; then
    for c in "$SRC" /root/catmi/sing-box; do
        [[ -f "$c/kctl.sh" && -d "$c/conf" && -f "$c/install-preset.sh" ]] && { ROOT="$c"; break; }
    done
fi
[[ -n "$ROOT" && -d "$ROOT" ]] || { echo "环境不满足: 找不到安装根（--root）" >&2; exit 2; }
IPS="$ROOT/install-preset.sh"
KCTL="$ROOT/kctl.sh"
[[ -f "$IPS" ]] || { echo "环境不满足: 找不到 $IPS" >&2; exit 2; }
[[ -f "$KCTL" ]] || { echo "环境不满足: 找不到 $KCTL" >&2; exit 2; }
command -v python3 >/dev/null || { echo "环境不满足: 缺 python3" >&2; exit 2; }
command -v jq >/dev/null      || { echo "环境不满足: 缺 jq" >&2; exit 2; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/chk-preset-install.XXXXXX")
BASELINE_NODES=0
CREATED=()
BASE_TAGS="$TMP/base_tags.txt"

# 只删**本脚本自己建的** tag。
# 早先这里按"基线之后多出来的节点"批量 reap —— 同一台机器上并行跑别人的
# 测试时会把人家的节点删掉（2026-12-14 真踩过）。现在改成两种**有界**来源：
#   ① CREATED[]（回执里读到的 tag）
#   ② 每次调用前后 `server nodes` 的差集（只覆盖"这一次调用"的窗口，不会把
#      几分钟后别人的节点算进来）—— ⑪ 那种失败回执里没有 tag 的用例靠它。
reap_own_nodes() {
    local -a uniq=()
    local t
    for t in ${CREATED[@]+"${CREATED[@]}"}; do uniq+=("$t"); done
    CREATED=()
    for t in ${uniq[@]+"${uniq[@]}"}; do
        [[ -n "$t" ]] || continue
        bash "$KCTL" server node remove --name "$t" --json >/dev/null 2>&1 || true
    done
}

tag_snapshot() { # <out-file>：当前节点 id，排序
    kctl_j server nodes 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)
for n in sorted((d.get("data") or {}).get("nodes") or [], key=lambda x: x.get("id") or ""):
    print(n.get("id") or "")
' > "$1" 2>/dev/null || : > "$1"
}

track_new() { # <before-snapshot>：只把"这一次调用"之后新出现的节点记进 CREATED
    local before="$1" after="$TMP/after.tags" t
    tag_snapshot "$after"
    while IFS= read -r t; do
        [[ -n "$t" ]] || continue
        CREATED+=("$t")
    done < <(comm -13 <(sort -u "$before" 2>/dev/null) <(sort -u "$after" 2>/dev/null) | sed '/^$/d')
}

cleanup() {
    reap_own_nodes
    # 测试自己造的 state 与 nginx 沙箱
    rm -f "$ROOT/presets/.state"/chk* "$ROOT/presets/.state"/sbgate-* 2>/dev/null || true
    [[ -d "$TMP/nginx" ]] && rm -rf "$TMP/nginx"
    if (( KEEP )); then echo "沙箱保留: $TMP" >&2; else rm -rf "$TMP"; fi
}
trap cleanup EXIT
mkdir -p "$TMP/nginx/conf.d"

PASS=0; FAIL=0; SKIP=0
ok()   { PASS=$((PASS+1)); printf '  [OK]   %s\n' "$*"; }
bad()  { FAIL=$((FAIL+1)); printf '  [FAIL] %s\n' "$*"; }
skip() { SKIP=$((SKIP+1)); printf '  [SKIP] %s\n' "$*"; }

kctl_j() { bash "$KCTL" "$@" --json; }
jget() { python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
cur = d
for k in sys.argv[2].split("."):
    if isinstance(cur, list):
        cur = cur[int(k)]
    elif isinstance(cur, dict):
        cur = cur.get(k)
    else:
        cur = None
    if cur is None:
        break
print("" if cur is None else (json.dumps(cur, ensure_ascii=False) if isinstance(cur, (dict, list, bool)) else cur))
' "$1" "$2" 2>/dev/null; }
free_port() {
    python3 - <<'PY'
import socket
s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()
PY
}
config_sig() { find "$ROOT/config" -maxdepth 1 -name '*.json' -print0 2>/dev/null \
    | sort -z | xargs -0 sha256sum 2>/dev/null | sha256sum | cut -d' ' -f1; }
node_count() { kctl_j server nodes 2>/dev/null | python3 -c '
import json, sys
try: print(len((json.load(sys.stdin).get("data") or {}).get("nodes") or []))
except Exception: print(-1)'; }
service_stamp() {
    local s
    s=$(systemctl show sing-box -p ActiveEnterTimestampMonotonic --value 2>/dev/null)
    [[ -n "$s" ]] && printf '%s' "$s" || printf 'no-systemd'
}

run_ips() { # 收集 stdout 的 JSON 到文件, 回显 rc
    local out="$1"; shift
    local rc=0
    bash "$IPS" "$@" --json > "$out" 2>"$TMP/err.log" || rc=$?
    printf '%s' "$rc"
}

echo "安装根: $ROOT"
echo "脚本:   $IPS"
echo
BASELINE_NODES=$(node_count)
kctl_j server nodes 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)
for n in (d.get("data") or {}).get("nodes") or []:
    print(n.get("id") or "")
' > "$BASE_TAGS" 2>/dev/null || : > "$BASE_TAGS"
echo "基线节点数: $BASELINE_NODES"
echo

# ---------------------------------------------------------------- ① --help
echo "== ① --help 退 0 =="
rc=0; bash "$IPS" -h >"$TMP/help.txt" 2>&1 || rc=$?
(( rc == 0 )) && grep -q "install-preset.sh" "$TMP/help.txt" && ok "--help rc=0 且打了用法" \
    || bad "--help rc=$rc"

# ---------------------------------------------------------------- ② 未知参数
echo "== ② 未知参数退 2（--json 时也给错误信封） =="
rc=0; bash "$IPS" --definitely-not-an-arg >"$TMP/u1.out" 2>"$TMP/u1.err" || rc=$?
(( rc == 2 )) && grep -q "unknown arg: --definitely-not-an-arg" "$TMP/u1.err" \
    && ok "未知参数 rc=2, stderr 有 unknown arg" || bad "未知参数 rc=$rc / $(head -1 "$TMP/u1.err")"
rc=$(run_ips "$TMP/u2.json" --json --definitely-not-an-arg)
if (( rc == 2 )) && python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
sys.exit(0 if d.get("ok") is False and d.get("code") == "INVALID_ARGUMENT" else 1)' "$TMP/u2.json" 2>/dev/null; then
    ok "--json 时 stdout 仍是错误信封 (ok:false / INVALID_ARGUMENT)"
else
    bad "--json 未知参数的 stdout 不是合法错误信封"
fi

# ---------------------------------------------------------------- ③ dry-run 无副作用
echo "== ③ --dry-run 不产生文件、不重启 =="
sig_before=$(config_sig); svc_before=$(service_stamp)
state_before=$(ls "$ROOT/presets/.state" 2>/dev/null | sort | tr '\n' ' ')
rc=$(run_ips "$TMP/dry.json" --dry-run)
sig_after=$(config_sig); svc_after=$(service_stamp)
state_after=$(ls "$ROOT/presets/.state" 2>/dev/null | sort | tr '\n' ' ')
if (( rc == 0 )) && [[ "$sig_before" == "$sig_after" && "$svc_before" == "$svc_after" && "$state_before" == "$state_after" ]]; then
    ok "config/ 逐字节不变、sing-box 未重启、state 未写"
else
    bad "dry-run 有副作用 (rc=$rc, config=$([[ $sig_before == $sig_after ]] && echo same || echo changed), svc=$([[ $svc_before == $svc_after ]] && echo same || echo changed))"
fi
[[ "$(jget "$TMP/dry.json" data.dry_run)" == "true" ]] && ok "回执 data.dry_run=true" || bad "回执没标 dry_run"

# ---------------------------------------------------------------- ④ --json 可解析
echo "== ④ --json 只有一行 JSON，可被 python json.loads =="
if python3 -c '
import json, sys
raw = open(sys.argv[1], encoding="utf-8").read()
lines = [l for l in raw.splitlines() if l.strip()]
assert len(lines) == 1, "stdout 行数 = %d" % len(lines)
d = json.loads(lines[0])
assert d.get("ok") is True, "ok != true"
assert (d.get("meta") or {}).get("schema") == 1, "meta.schema != 1"
assert (d.get("meta") or {}).get("project") == "sing-box", "meta.project"
' "$TMP/dry.json" 2>"$TMP/j.err"; then
    ok "单行 JSON + ok:true + meta.schema=1 + meta.project=sing-box"
else
    bad "JSON 不符合契约: $(head -1 "$TMP/j.err")"
fi

# ---------------------------------------------------------------- ⑤ 优先级
echo "== ⑤ 优先级: 命令行 > -f > presets/defaults.conf =="
P_CLI=$(free_port); P_FILE=$(free_port)
cat > "$TMP/override.conf" <<EOF
# 测试用默认值文件
TIER=public
PORT=$P_FILE
COUNT=1
EOF
rc=$(run_ips "$TMP/prio.json" -f "$TMP/override.conf" --port "$P_CLI" --dry-run)
got_port=$(jget "$TMP/prio.json" data.params.port)
got_listen=$(jget "$TMP/prio.json" data.params.listen_addr)
got_tier=$(jget "$TMP/prio.json" data.tier)
if (( rc == 0 )) && [[ "$got_port" == "$P_CLI" && "$got_listen" == "0.0.0.0" && "$got_tier" == "public" ]]; then
    ok "命令行 --port($P_CLI) 覆盖 -f 的 PORT($P_FILE)；-f 的 TIER=public 生效"
else
    bad "优先级不对 (rc=$rc port=$got_port listen=$got_listen tier=$got_tier)"
fi
rc=$(run_ips "$TMP/def.json" --dry-run)
got_listen=$(jget "$TMP/def.json" data.params.listen_addr)
got_port=$(jget "$TMP/def.json" data.params.port)
[[ "$got_listen" == "127.0.0.1" && -z "$got_port" ]] \
    && ok "不传参时走 presets/defaults.conf: TIER=loopback → 127.0.0.1, PORT 留空" \
    || bad "出厂默认值没生效 (listen=$got_listen port=$got_port)"
# -f 里出现命令 → 退 2（契约 §2 不许出现命令）
printf 'TIER=$(touch /tmp/pcc-should-not-exist)\n' > "$TMP/bad.conf"
rm -f /tmp/pcc-should-not-exist
rc=0; bash "$IPS" -f "$TMP/bad.conf" --dry-run >/dev/null 2>"$TMP/bad.err" || rc=$?
if (( rc == 2 )) && [[ ! -e /tmp/pcc-should-not-exist ]]; then
    ok "默认值文件里的 \$(...) 被拒绝（退 2，且没执行）"
else
    bad "默认值文件的命令注入没被拦住 (rc=$rc)"
fi

# ---------------------------------------------------------------- ⑥ 幂等
echo "== ⑥ 幂等: 连跑两次，节点数不变、第二次 reused=true =="
P1=$(free_port)
rc=$(run_ips "$TMP/run1.json" --preset tcp-vision --port "$P1" --tag-prefix chk --on-exist reuse)
tag1=$(jget "$TMP/run1.json" data.nodes.0.tag)
N1=$(node_count)
[[ -n "$tag1" ]] && CREATED+=("$tag1")
rc2=$(run_ips "$TMP/run2.json" --preset tcp-vision --port "$P1" --tag-prefix chk --on-exist reuse)
tag2=$(jget "$TMP/run2.json" data.nodes.0.tag)
reused2=$(jget "$TMP/run2.json" data.nodes.0.reused)
N2=$(node_count)
cnt1=$(jget "$TMP/run1.json" data.count); cnt2=$(jget "$TMP/run2.json" data.count)
if (( rc == 0 && rc2 == 0 )) && [[ "$N1" == "$N2" && "$reused2" == "true" && "$cnt1" == "1" && "$cnt2" == "1" && "$tag1" == "$tag2" ]]; then
    ok "两次 count 都是 1，节点数不变（$N1），第二次 reused=true，tag 相同（$tag1）"
else
    bad "幂等失败 (rc=$rc/$rc2 N=$N1/$N2 reused=$reused2 count=$cnt1/$cnt2 tag=$tag1/$tag2)"
fi
# 清理，后面用例要干净的端口状态
bash "$KCTL" server node remove --name "$tag1" --json >/dev/null 2>&1 && ok "清理 $tag1" || bad "清理 $tag1 失败"
CREATED=()

# ---------------------------------------------------------------- ⑥附 state 认亲
# 内核的节点 tag 是 <协议><序号>-<标签>，序号会被复用。旧实现只用 tag 认亲，
# 于是"别人/上一轮建的同序号节点"会被当成本脚本的节点复用了（回执 reused:true
# 但凭据对不上）；recreate 分支更糟，会直接删别人的节点。
# 这里造一个"tag 还在、但落盘文件对不上"的 state，断言：不复用 + 有 warning + 不误删。
echo "== ⑥附 state 认亲：tag 同但落盘文件不同 → 不复用（也不删别人的） =="
VICTIM=$(kctl_j server nodes 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)
for n in (d.get("data") or {}).get("nodes") or []:
    if n.get("protocol") == "shadowsocks":
        print("%s\t%s" % (n.get("id"), n.get("port")))
        break
')
if [[ -z "$VICTIM" ]]; then
    skip "机器上没有 shadowsocks 节点可以当诱饵，跳过 ⑥附"
else
    IFS=$'\t' read -r V_TAG V_PORT <<< "$VICTIM"
    mkdir -p "$ROOT/presets/.state"
    python3 - "$ROOT/presets/.state/chkown-ss-web-loopback.json" "$V_TAG" "$V_PORT" <<'PY'
import json, sys
path, tag, port = sys.argv[1], sys.argv[2], sys.argv[3]
json.dump({"nodes": [{"tag": tag, "port": int(port), "transport": "", "security": "",
                      "enc": 0, "config": "/nonexistent/shadowsocks-99.json"}]},
          open(path, "w", encoding="utf-8"), ensure_ascii=False)
PY
    : > "$TMP/b6b.tags"; tag_snapshot "$TMP/b6b.tags"
    rc=0
    bash "$IPS" --preset ss-web --tag-prefix chkown --json >"$TMP/p6b.json" 2>"$TMP/p6b.err" || rc=$?
    track_new "$TMP/b6b.tags"
    got_tag=$(jget "$TMP/p6b.json" data.nodes.0.tag)
    got_reused=$(jget "$TMP/p6b.json" data.nodes.0.reused)
    if (( rc == 0 )) && [[ "$got_reused" == "false" && -n "$got_tag" && "$got_tag" != "$V_TAG" ]] \
        && grep -qE "没有一条仍指向本脚本建的节点|现在指向另一个节点" "$TMP/p6b.err"; then
        ok "tag 相同但落盘文件对不上 → 不复用（新建 $got_tag，带 warning），没冒用别人的节点"
    else
        bad "state 认亲失败 (rc=$rc reused=$got_reused tag=$got_tag victim=$V_TAG): $(head -2 "$TMP/p6b.err")"
    fi
    if kctl_j server nodes 2>/dev/null | grep -q "\"$V_TAG\""; then
        ok "诱饵节点 $V_TAG 还在（没被误删）"
    else
        bad "诱饵节点 $V_TAG 被误删了"
    fi
    reap_own_nodes
    rm -f "$ROOT/presets/.state"/chkown-*
fi

# ---------------------------------------------------------------- ⑦ 失败路径
echo "== ⑦ 失败路径: 端口被占用 → 退 4 且 ok:false =="
BUSY=$(ss -lntu 2>/dev/null | awk 'NR>1{print $5}' | sed 's/.*://' | grep -E '^[0-9]+$' | awk '$1>=1024' | sort -un | head -1)
if [[ -n "$BUSY" ]]; then
    rc=$(run_ips "$TMP/busy.json" --preset ss-video --port "$BUSY" --tag-prefix chk)
    okv=$(jget "$TMP/busy.json" ok); code=$(jget "$TMP/busy.json" code)
    if (( rc == 4 )) && [[ "$okv" == "false" && "$code" == "CONFLICT" ]]; then
        ok "占用端口 $BUSY → rc=4, ok:false, code=CONFLICT"
    else
        bad "占用端口的失败回执不对 (rc=$rc ok=$okv code=$code)"
    fi
else
    skip "拿不到被占用的端口"
fi

# ---------------------------------------------------------------- ⑧ 无系统接管
echo "== ⑧ 无系统接管 =="
hit=""
grep -nE '\b(iptables|ip6tables|ufw|firewall-cmd|nft)\b[[:space:]]' "$IPS" >/dev/null 2>&1 && hit+=" iptables/ufw"
grep -nE '\b(apt-get|apt|yum|dnf|apk)[[:space:]]+install\b' "$IPS" >/dev/null 2>&1 && hit+=" 装包"
grep -nE 'bashrc|profile\.d' "$IPS" >/dev/null 2>&1 && hit+=" bashrc"
grep -q 'cdn_apply\.py' "$IPS" || hit+=" 没用既有 cdn_apply.py"
grep -qE 'conf\.d/pcc-|# pcc-managed' "$IPS" >/dev/null 2>&1 && hit+=" 自己写 nginx 片段"
if [[ -z "$hit" ]]; then
    ok "不碰 iptables/ufw、不装包、不写 bashrc；nginx 只经 conf/cdn_apply.py"
else
    bad "命中系统接管特征:$hit"
fi

# ---------------------------------------------------------------- nginx stubs
mkdir -p "$TMP/stub"
cat > "$TMP/stub/docker" <<'STUB'
#!/bin/bash
# 测试用 docker 桩：只模拟 nginx 容器探测 / nginx -t / nginx -s reload
log="${STUB_LOG:-/dev/null}"
if [[ "${1:-}" == "ps" ]]; then
    [[ -n "${STUB_DOCKER_NGINX:-}" ]] && printf 'nginx\tnnginx:alpine\n'
    exit 0
fi
if [[ "${1:-}" == "inspect" ]]; then
    if [[ "${2:-}" == "-f" ]]; then echo "${STUB_RUNNING:-true}"; exit 0; fi
    echo "${STUB_DOCKER_CONFD:-/nonexistent}"; exit 0
fi
if [[ "${1:-}" == "exec" ]]; then
    shift 2
    case "$*" in
        "nginx -t")
            echo "docker exec nginx nginx -t" >> "$log"
            if [[ "${STUB_NGINX_T_FAIL:-0}" == "1" ]]; then
                echo "nginx: [emerg] stub configuration test failed" >&2
                exit 1
            fi
            exit 0 ;;
        "nginx -s reload")
            echo "docker exec nginx nginx -s reload" >> "$log"
            exit 0 ;;
    esac
    exit 0
fi
exit 0
STUB
chmod +x "$TMP/stub/docker"

# ---------------------------------------------------------------- ⑨ 没有 nginx
echo "== ⑨ --cdn nginx 在没有 nginx 的机器上退 3 =="
sig_before=$(config_sig)
rc=0
PATH="$TMP/stub:$PATH" STUB_DOCKER_NGINX="" STUB_LOG="$TMP/stub9.log" \
    bash "$IPS" --preset ws-cdn --domain pcc-check.example.com --cdn nginx --json \
    >"$TMP/no9.json" 2>"$TMP/no9.err" || rc=$?
sig_after=$(config_sig)
okv=$(jget "$TMP/no9.json" ok)
if (( rc == 3 )) && [[ "$okv" == "false" && "$sig_before" == "$sig_after" ]]; then
    ok "无 nginx → rc=3, ok:false, 且没有建出任何节点"
else
    bad "无 nginx 时 rc=$rc ok=$okv（应在建节点之前就退出 3）"
fi

# ---------------------------------------------------------------- 证书（⑩⑪⑫）
REAL_CRT=""; REAL_KEY=""; REAL_DOM=""
if [[ -n "$CERT_DIR" && -d "$CERT_DIR" ]] && command -v openssl >/dev/null 2>&1; then
    for c in "$CERT_DIR"/*_cert.pem "$CERT_DIR"/*.crt "$CERT_DIR"/*.pem; do
        [[ -f "$c" ]] || continue
        k=""
        for cand in "${c%.crt}_key.pem" "${c%.crt}.key" "${c%_cert.pem}_key.pem" \
                    "${c%.pem}_key.pem" "${c%_cert.pem}.key"; do
            [[ -f "$cand" ]] && { k="$cand"; break; }
        done
        [[ -n "$k" ]] || continue
        subj=$(openssl x509 -in "$c" -noout -subject 2>/dev/null | sed 's/^subject=//')
        iss=$(openssl x509 -in "$c" -noout -issuer 2>/dev/null | sed 's/^issuer=//')
        [[ -z "$subj" || -z "$iss" || "$subj" == "$iss" ]] && continue
        dom=$(openssl x509 -in "$c" -noout -ext subjectAltName 2>/dev/null | grep -oE 'DNS:[^ ,]+' | head -1 | cut -d: -f2)
        [[ -n "$dom" ]] || continue
        REAL_CRT="$c"; REAL_KEY="$k"; REAL_DOM="$dom"; break
    done
fi

site_conf() { # <file> <domain> <crt>
    cat > "$1" <<EOF
server {
    listen 443 ssl http2;
    server_name $2;

    ssl_certificate $3;
    ssl_certificate_key $3;

    location / {
        return 404;
    }
}
EOF
}

# ---------------------------------------------------------------- ⑩ nginx 落地
echo "== ⑩ --cdn nginx: 托管标记 + nginx -t + reload（沙箱 conf.d） =="
if [[ -z "$REAL_CRT" ]]; then
    skip "没有可信证书（用 --cert-dir 指一个 letsencrypt/CA 证书目录），跳过 ⑩⑪"
else
    ND="$TMP/nginx/conf.d"
    SITE="$ND/$REAL_DOM.conf"
    site_conf "$SITE" "$REAL_DOM" "$REAL_CRT"
    before=$(sha256sum "$SITE" | cut -d' ' -f1)
    : > "$TMP/stub10.log"
    rc=0
    PATH="$TMP/stub:$PATH" STUB_DOCKER_NGINX=1 STUB_DOCKER_CONFD="$ND" STUB_RUNNING=true \
        STUB_LOG="$TMP/stub10.log" \
        SB_ARG_CERT_FILE="$REAL_CRT" SB_ARG_KEY_FILE="$REAL_KEY" \
        bash "$IPS" --preset ws-cdn --domain "$REAL_DOM" --cdn nginx --tag-prefix chk --json \
        >"$TMP/ng10.json" 2>"$TMP/ng10.err" || rc=$?
    tag10=$(jget "$TMP/ng10.json" data.nodes.0.tag)
    [[ -n "$tag10" ]] && CREATED+=("$tag10")
    if (( rc == 0 )) \
        && grep -q "SB-Panel CDN 开始" "$SITE" \
        && grep -q "127.0.0.1:" "$SITE" \
        && grep -q "docker exec nginx nginx -t" "$TMP/stub10.log" \
        && grep -q "nginx -s reload" "$TMP/stub10.log" \
        && [[ "$(jget "$TMP/ng10.json" data.cdn.applied)" == "true" ]] \
        && [[ "$(jget "$TMP/ng10.json" data.cdn.mode)" == "nginx" ]]; then
        ok "location 块已插入（内核托管标记 + 回源 127.0.0.1:port），nginx -t 与 reload 都跑过，回执 applied=true"
    else
        bad "nginx 落地失败 (rc=$rc): $(head -3 "$TMP/ng10.err")"
    fi
    # 卸载：只经内核既有 cdn_apply.py --remove
    rc=0
    PATH="$TMP/stub:$PATH" STUB_DOCKER_NGINX=1 STUB_DOCKER_CONFD="$ND" STUB_RUNNING=true \
        STUB_LOG="$TMP/stub10.log" \
        bash "$IPS" --cdn-remove "$REAL_DOM" --json >"$TMP/rm10.json" 2>"$TMP/rm10.err" || rc=$?
    after=$(sha256sum "$SITE" | cut -d' ' -f1)
    if (( rc == 0 )) && ! grep -q "SB-Panel CDN 开始" "$SITE" && [[ "$before" == "$after" ]]; then
        ok "--cdn-remove 移除了托管块，站点文件逐字节恢复"
    else
        bad "--cdn-remove 没恢复干净 (rc=$rc before=$before after=$after): $(head -2 "$TMP/rm10.err")"
    fi
    # 只删本用例自己建的（含差集兜住的），不碰别人
    reap_own_nodes

    # ------------------------------------------------------------ ⑪ nginx -t 失败
    echo "== ⑪ nginx -t 失败: 逐字节回滚 + 有备份 + 绝不 reload =="
    ND2="$TMP/nginx/conf.d2"; mkdir -p "$ND2"
    SITE2="$ND2/$REAL_DOM.conf"
    site_conf "$SITE2" "$REAL_DOM" "$REAL_CRT"
    before2=$(sha256sum "$SITE2" | cut -d' ' -f1)
    : > "$TMP/stub11.log"
    : > "$TMP/b11.tags"; tag_snapshot "$TMP/b11.tags"
    rc=0
    PATH="$TMP/stub:$PATH" STUB_DOCKER_NGINX=1 STUB_DOCKER_CONFD="$ND2" STUB_RUNNING=true \
        STUB_NGINX_T_FAIL=1 STUB_LOG="$TMP/stub11.log" \
        SB_ARG_CERT_FILE="$REAL_CRT" SB_ARG_KEY_FILE="$REAL_KEY" \
        bash "$IPS" --preset ws-cdn --domain "$REAL_DOM" --cdn nginx --tag-prefix chkf --json \
        >"$TMP/ng11.json" 2>"$TMP/ng11.err" || rc=$?
    tag11=$(jget "$TMP/ng11.json" data.nodes.0.tag)
    [[ -n "$tag11" ]] && CREATED+=("$tag11")   # 节点在 nginx 之前就建好了，要清
    # 失败信封里可能没有 data.nodes：用"这一次调用前后"的差集兜住这个节点
    track_new "$TMP/b11.tags"
    after2=$(sha256sum "$SITE2" | cut -d' ' -f1)
    if (( rc == 6 )) && [[ "$before2" == "$after2" ]] \
        && [[ -f "$SITE2.sbpanel-bak" ]] \
        && ! grep -q "nginx -s reload" "$TMP/stub11.log"; then
        ok "nginx -t 失败 → rc=6，站点逐字节恢复，.sbpanel-bak 备份在，reload 一次都没跑"
    else
        bad "nginx -t 失败路径不对 (rc=$rc same=$([[ $before2 == $after2 ]] && echo yes || echo no) reload=$(grep -c 'nginx -s reload' "$TMP/stub11.log"))"
    fi
    # 只删本用例自己建的（含差集兜住的），不碰别人
    reap_own_nodes
fi

# ---------------------------------------------------------------- ⑫ argo
echo "== ⑫ --cdn argo: 不起进程，applied=false 且给 upstream =="
CRT_A=""; KEY_A=""; DOM_A="pcc-argo.example.com"
if [[ -n "$REAL_CRT" ]]; then CRT_A="$REAL_CRT"; KEY_A="$REAL_KEY"; DOM_A="$REAL_DOM"; else
    # 没有真证书时用一张 30 天自签：argo 只要求"证书文件存在"，不要求可信
    CRT_A="$TMP/argo.crt"; KEY_A="$TMP/argo.key"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
        -keyout "$KEY_A" -out "$CRT_A" -days 30 -subj "/CN=$DOM_A" \
        -addext "subjectAltName=DNS:$DOM_A" >/dev/null 2>&1 || { CRT_A=""; }
fi
if [[ -z "$CRT_A" ]]; then
    skip "造不出测试证书，跳过 ⑫"
else
    cf_before=$(pgrep -c cloudflared 2>/dev/null || true); cf_before="${cf_before:-0}"
    rc=0
    SB_ARG_CERT_FILE="$CRT_A" SB_ARG_KEY_FILE="$KEY_A" \
        bash "$IPS" --preset grpc-cdn --domain "$DOM_A" --cdn argo --tag-prefix chka --json \
        >"$TMP/argo.json" 2>"$TMP/argo.err" || rc=$?
    cf_after=$(pgrep -c cloudflared 2>/dev/null || true); cf_after="${cf_after:-0}"
    tagA=$(jget "$TMP/argo.json" data.nodes.0.tag)
    [[ -n "$tagA" ]] && CREATED+=("$tagA")
    up=$(jget "$TMP/argo.json" data.cdn.upstream)
    if (( rc == 0 )) && [[ "$(jget "$TMP/argo.json" data.cdn.mode)" == "argo" ]] \
        && [[ "$(jget "$TMP/argo.json" data.cdn.applied)" == "false" ]] \
        && [[ "$up" == "127.0.0.1:"* ]] && [[ "$cf_before" == "$cf_after" ]]; then
        ok "argo: applied=false, upstream=$up, cloudflared 进程数不变 ($cf_before)"
    else
        bad "argo 回执/进程不对 (rc=$rc up=$up cf=$cf_before→$cf_after): $(head -2 "$TMP/argo.err")"
    fi
    # 只删本用例自己建的（含差集兜住的），不碰别人
    reap_own_nodes
fi

# ---------------------------------------------------------------- §10.5 --profile
PROF_CONF="$ROOT/presets/profiles.conf"

prof_var() { # <file> <KEY> → 值（去掉引号；与 install-preset.sh 的只读解析同一语义）
    sed -n "s/^[[:space:]]*$2=\"\{0,1\}\([^\"]*\)\"\{0,1\}[[:space:]]*$/\1/p" "$1" | head -1
}
prof_entries() { # <"a, b ,c"> → 每行一个
    printf '%s' "$1" | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -v '^$'
}

echo "== ⑬ --profile 与 --preset 同时给 → 退 2（且一个节点都不建） =="
sig_before=$(config_sig); svc_before=$(service_stamp); N_before=$(node_count)
rc=$(run_ips "$TMP/p13.json" --profile recommended --preset tcp-vision)
sig_after=$(config_sig); svc_after=$(service_stamp); N_after=$(node_count)
okv=$(jget "$TMP/p13.json" ok); code=$(jget "$TMP/p13.json" code)
if (( rc == 2 )) && [[ "$okv" == "false" && "$code" == "INVALID_ARGUMENT" \
                      && "$sig_before" == "$sig_after" && "$svc_before" == "$svc_after" \
                      && "$N_before" == "$N_after" ]]; then
    ok "--profile + --preset → rc=2 / INVALID_ARGUMENT，config 与节点数都没变"
else
    bad "互斥没生效 (rc=$rc ok=$okv code=$code N=$N_before→$N_after): $(head -1 "$TMP/err.log")"
fi

echo "== ⑭ --list-profiles：三档 + 各自组合（与 presets/profiles.conf 对账） =="
if [[ ! -f "$PROF_CONF" ]]; then
    bad "找不到 $PROF_CONF"
else
    rc=0; bash "$IPS" --list-profiles >"$TMP/lp.txt" 2>&1 || rc=$?
    rcj=0; bash "$IPS" --list-profiles --json >"$TMP/lp.json" 2>"$TMP/lp.err" || rcj=$?
    why=$(python3 - "$TMP/lp.json" "$PROF_CONF" <<'PY' 2>&1
import json, re, sys
lpf, conf = sys.argv[1], sys.argv[2]
try:
    d = json.load(open(lpf, encoding="utf-8"))
except Exception as e:
    print("--list-profiles --json 不是合法 JSON: %s" % e); raise SystemExit(1)
if not d.get("ok"):
    print("ok != true"); raise SystemExit(1)
data = d.get("data") or {}
rows = {r.get("name"): r for r in data.get("profiles") or []}
raw = open(conf, encoding="utf-8").read()
def var(key):
    m = re.search(r"^%s=\"?([^\"]*)\"?\s*$" % key, raw, re.M)
    return [x.strip() for x in (m.group(1).split(",") if m else []) if x.strip()]
for key, name in (("PROFILE_MINIMAL", "minimal"), ("PROFILE_RECOMMENDED", "recommended"), ("PROFILE_FULL", "full")):
    want = var(key)
    got = (rows.get(name) or {})
    if got.get("count") != len(want):
        print("%s: count=%s 与 profiles.conf %d 条不符" % (name, got.get("count"), len(want))); raise SystemExit(1)
    if got.get("presets") != want:
        print("%s: 组合与 profiles.conf 不一致 %s != %s" % (name, got.get("presets"), want)); raise SystemExit(1)
    if not want:
        print("%s: 组合为空" % name); raise SystemExit(1)
internal = data.get("internal") or {}
if internal.get("count"):
    print("internal 不该有内容: %s" % internal); raise SystemExit(1)
if not data.get("terminal_only"):
    print("缺 terminal_only（vmess/naive/shadowtls/snell 仅终端可用的标注）"); raise SystemExit(1)
raise SystemExit(0)
PY
) && prc=0 || prc=$?
    txt_miss=""
    for n in minimal recommended full; do grep -qE "^$n[[:space:]]" "$TMP/lp.txt" || txt_miss+=" $n"; done
    while IFS= read -r spec; do
        [[ -n "$spec" ]] || continue
        grep -qF -- "$spec" "$TMP/lp.txt" || txt_miss+=" $spec"
    done < <(prof_entries "$(prof_var "$PROF_CONF" PROFILE_RECOMMENDED)")
    if (( rc == 0 && rcj == 0 && prc == 0 )) && [[ -z "$txt_miss" ]]; then
        ok "--list-profiles 三档齐全，组合与 profiles.conf 逐条一致（human+json 两种输出都验了）"
    else
        bad "list-profiles 不对 (rc=$rc/$rcj, 缺:${txt_miss:-无}): ${why:-}"
    fi
fi

echo "== ⑮ --profile recommended --dry-run：节点数 == profiles.conf 条数 =="
if [[ ! -f "$PROF_CONF" ]]; then
    bad "找不到 $PROF_CONF"
else
    expect=$(prof_entries "$(prof_var "$PROF_CONF" PROFILE_RECOMMENDED)" | wc -l | tr -d ' ')
    internal_specs=$(prof_entries "$(prof_var "$PROF_CONF" PROFILE_INTERNAL)")
    sig_before=$(config_sig); svc_before=$(service_stamp); N_before=$(node_count)
    rc=$(run_ips "$TMP/p15.json" --profile recommended --dry-run)
    sig_after=$(config_sig); svc_after=$(service_stamp); N_after=$(node_count)
    why=$(python3 - "$TMP/p15.json" "$expect" "$internal_specs" <<'PY' 2>&1
import json, sys
f, expect, internal = sys.argv[1], int(sys.argv[2]), sys.argv[3].split()
try:
    d = json.load(open(f, encoding="utf-8"))
except Exception as e:
    print("回执不是合法 JSON: %s" % e); raise SystemExit(1)
data = d.get("data") or {}
if data.get("profile") != "recommended":
    print("data.profile != recommended: %s" % data.get("profile")); raise SystemExit(1)
if data.get("preset") is not None:
    print("data.preset 应为 null（一整套不是单档）: %s" % data.get("preset")); raise SystemExit(1)
nodes = data.get("nodes") or []
if len(nodes) != expect:
    print("dry-run 节点数 %d != profiles.conf 条数 %d" % (len(nodes), expect)); raise SystemExit(1)
if data.get("count") != expect:
    print("data.count=%s != %d" % (data.get("count"), expect)); raise SystemExit(1)
bad = [n.get("preset") for n in nodes if (n.get("preset") or "") in internal]
if bad:
    print("内部档混进来了: %s" % bad); raise SystemExit(1)
raise SystemExit(0)
PY
) && prc=0 || prc=$?
    if (( rc == 0 && prc == 0 )) && [[ "$sig_before" == "$sig_after" && "$svc_before" == "$svc_after" && "$N_before" == "$N_after" ]]; then
        ok "dry-run 档数 $expect == profiles.conf 条数，内部档不在其中，config/节点数/service 全没动"
    else
        bad "profile dry-run 不对 (rc=$rc N=$N_before→$N_after sig=$([[ $sig_before == $sig_after ]] && echo same || echo changed) svc=$([[ $svc_before == $svc_after ]] && echo same || echo changed)): ${why:-}"
    fi
fi

# ⑯⑰ 用 recommended 真装（有真证书就 4/4，没有就 2 装 2 skip）
PROF_CRT_ENV=()
if [[ -n "$REAL_CRT" ]]; then
    PROF_CRT_ENV=(SB_ARG_CERT_FILE="$REAL_CRT" SB_ARG_KEY_FILE="$REAL_KEY")
    PROF_DOM_ARGS=(--domain "$REAL_DOM")
else
    PROF_DOM_ARGS=()
fi

echo "== ⑯ 真装 --profile recommended：逐节点核对（tag/协议/端口/监听地址） =="
if [[ ! -f "$PROF_CONF" ]]; then
    bad "找不到 $PROF_CONF"
else
    expect=$(prof_entries "$(prof_var "$PROF_CONF" PROFILE_RECOMMENDED)" | wc -l | tr -d ' ')
    rc=0
    env ${PROF_CRT_ENV[@]+"${PROF_CRT_ENV[@]}"} bash "$IPS" --profile recommended \
        ${PROF_DOM_ARGS[@]+"${PROF_DOM_ARGS[@]}"} --tag-prefix sbgate --json \
        >"$TMP/p16.json" 2>"$TMP/p16.err" || rc=$?
    kctl_j server nodes >"$TMP/live16.json" 2>/dev/null || true
    why=$(python3 - "$TMP/p16.json" "$TMP/live16.json" "$ROOT" "$expect" <<'PY' 2>&1
import json, os, sys
f, livef, root, expect = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
try:
    d = json.load(open(f, encoding="utf-8"))
except Exception as e:
    print("回执不是合法 JSON: %s" % e); raise SystemExit(1)
data = d.get("data") or {}
if data.get("profile") != "recommended":
    print("data.profile != recommended"); raise SystemExit(1)
nodes = data.get("nodes") or []
skipped = data.get("skipped") or []
if len(nodes) + len(skipped) != expect:
    print("ok+fail+skip = %d + %d != %d 档（有档被静默丢掉）" % (len(nodes), len(skipped), expect))
    raise SystemExit(1)
if data.get("ok_count") != sum(1 for n in nodes if n.get("ok")):
    print("ok_count 与 nodes[] 不符"); raise SystemExit(1)
if data.get("fail_count") != sum(1 for n in nodes if not n.get("ok")):
    print("fail_count 与 nodes[] 不符"); raise SystemExit(1)
if data.get("count") != len(nodes):
    print("count 与 nodes[] 不符"); raise SystemExit(1)
for s in skipped:
    if not s.get("preset") or not s.get("reason"):
        print("skipped 缺 preset/reason: %s" % s); raise SystemExit(1)
try:
    live = {n.get("id"): n for n in ((json.load(open(livef, encoding="utf-8")).get("data") or {}).get("nodes") or [])}
except Exception:
    live = {}
for n in nodes:
    if not n.get("ok"):
        if not n.get("err"):
            print("失败节点没有 err: %s" % n); raise SystemExit(1)
        continue
    tag, proto, port = n.get("tag"), n.get("proto"), n.get("port")
    if not tag or not proto or not isinstance(port, int):
        print("节点缺 tag/proto/port: %s" % n); raise SystemExit(1)
    if tag not in live:
        print("回执说建好了，但 server nodes 里没有 %s（假成功）" % tag); raise SystemExit(1)
    if live[tag].get("protocol") != proto or int(live[tag].get("port") or 0) != port:
        print("%s 的协议/端口与实况不符: 回执 %s/%s 实况 %s/%s" %
              (tag, proto, port, live[tag].get("protocol"), live[tag].get("port")))
        raise SystemExit(1)
    cfg = os.path.join(root, "config", live[tag].get("file") or "")
    try:
        doc = json.load(open(cfg, encoding="utf-8"))
        listen = (doc.get("inbounds") or [{}])[0].get("listen")
    except Exception:
        print("%s 读不到配置 %s" % (tag, cfg)); raise SystemExit(1)
    if listen not in ("127.0.0.1", "0.0.0.0"):
        print("%s 的 listen=%r 不是 loopback/public" % (tag, listen)); raise SystemExit(1)
    # tier=loopback 的期望值要按"这个档能不能挂 CDN"分开看：
    #   能挂 CDN 的档（ws/grpc/http + 真证书）预置里带 access_mode=cdn，
    #   内核按 CDN 直连回源给它 0.0.0.0 —— 这是对的，不是监听错；
    #   其余档（REALITY/UDP/自签）必须只听 127.0.0.1。
    httpish = (n.get("transport") or "") in ("ws", "grpc", "http", "httpupgrade")
    cdn_ok = httpish and (n.get("security") or "") == "tls"
    if listen != "127.0.0.1" and not cdn_ok:
        print("%s 期望 tier=loopback 只听 127.0.0.1，实际 %s（transport=%s security=%s）" %
              (tag, listen, n.get("transport"), n.get("security")))
        raise SystemExit(1)
raise SystemExit(0)
PY
) && prc=0 || prc=$?
    # 回执里的 tag 全部登记，收尾只删这些
    while IFS= read -r t; do [[ -n "$t" ]] && CREATED+=("$t"); done < <(python3 -c '
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    raise SystemExit(0)
for n in (d.get("data") or {}).get("nodes") or []:
    if n.get("tag"):
        print(n["tag"])
' "$TMP/p16.json" 2>/dev/null)
    n16=$(node_count)
    if (( rc == 0 && prc == 0 )); then
        ok "逐节点核对通过（tag/协议/端口/监听地址都对；skip 带 reason；失败节点带 err）"
    else
        bad "真装 recommended 不对 (rc=$rc): ${why:-}: $(head -3 "$TMP/p16.err")"
    fi
fi

echo "== ⑰ 幂等：同 profile 连跑两次，第二次全部 reused=true 且节点数不变 =="
if [[ ! -f "$PROF_CONF" ]]; then
    bad "找不到 $PROF_CONF"
else
    N_before=$(node_count)
    rc=0
    env ${PROF_CRT_ENV[@]+"${PROF_CRT_ENV[@]}"} bash "$IPS" --profile recommended \
        ${PROF_DOM_ARGS[@]+"${PROF_DOM_ARGS[@]}"} --tag-prefix sbgate --json \
        >"$TMP/p17.json" 2>"$TMP/p17.err" || rc=$?
    N_after=$(node_count)
    while IFS= read -r t; do [[ -n "$t" ]] && CREATED+=("$t"); done < <(python3 -c '
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    raise SystemExit(0)
for n in (d.get("data") or {}).get("nodes") or []:
    if n.get("tag"):
        print(n["tag"])
' "$TMP/p17.json" 2>/dev/null)
    why=$(python3 - "$TMP/p17.json" <<'PY' 2>&1
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception as e:
    print("回执不是合法 JSON: %s" % e); raise SystemExit(1)
data = d.get("data") or {}
nodes = data.get("nodes") or []
okn = [n for n in nodes if n.get("ok")]
if not okn and not data.get("skipped"):
    print("第二次既没建也没跳过"); raise SystemExit(1)
fresh = [n.get("tag") for n in okn if not n.get("reused")]
if fresh:
    print("第二次仍有新节点（不幂等）: %s" % fresh); raise SystemExit(1)
reused = sum(1 for n in okn if n.get("reused"))
if okn and reused != len(okn):
    print("reused 数不对: %d/%d" % (reused, len(okn))); raise SystemExit(1)
raise SystemExit(0)
PY
) && prc=0 || prc=$?
    if (( rc == 0 && prc == 0 && N_before == N_after )) && [[ "${n16:-0}" == "$N_after" ]]; then
        ok "第二次跑完 reused 全 true，节点数不变（$N_before → $N_after）"
    else
        bad "profile 幂等失败 (rc=$rc N=$N_before→$N_after, ⑯后=$n16): ${why:-}"
    fi
fi

# ---------------------------------------------------------------- 收尾对账
echo
reap_own_nodes
svc=$(systemctl is-active sing-box 2>/dev/null || echo "no-systemd")
[[ "$svc" == "active" ]] && ok "sing-box.service 仍 active" || bad "sing-box.service=$svc"
N_END=$(node_count)
[[ "$N_END" == "$BASELINE_NODES" ]] && ok "节点数已回到基线 ($BASELINE_NODES)" \
    || bad "节点数没有回到基线: 现在 $N_END, 基线 $BASELINE_NODES"

echo
echo "结果: $PASS 通过 / $FAIL 失败 / $SKIP 跳过"
(( FAIL == 0 )) && exit 0
exit 1
