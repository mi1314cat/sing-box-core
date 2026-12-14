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

# 失败信封里可能没有 data.nodes（例如 nginx 落地失败），所以清理不能只靠
# 记录 tag —— 直接对"基线之后的节点"做差集，保证测试结束机器回到基线。
reap_extra_nodes() {
    local t
    for t in ${CREATED[@]+"${CREATED[@]}"}; do
        bash "$KCTL" server node remove --name "$t" --json >/dev/null 2>&1 || true
    done
    CREATED=()
    [[ -s "$BASE_TAGS" ]] || return 0
    kctl_j server nodes 2>/dev/null | python3 -c '
import json, sys
base = set(open(sys.argv[1], encoding="utf-8").read().split())
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)
for n in (d.get("data") or {}).get("nodes") or []:
    if (n.get("id") or "") not in base:
        print(n["id"])
' "$BASE_TAGS" 2>/dev/null | while IFS= read -r t; do
        [[ -n "$t" ]] || continue
        bash "$KCTL" server node remove --name "$t" --json >/dev/null 2>&1 || true
    done
}

cleanup() {
    reap_extra_nodes
    # 测试自己造的 state 与 nginx 沙箱
    rm -f "$ROOT/presets/.state"/chk-* 2>/dev/null || true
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
    [[ -n "$tag10" ]] && bash "$KCTL" server node remove --name "$tag10" --json >/dev/null 2>&1
    CREATED=()

    # ------------------------------------------------------------ ⑪ nginx -t 失败
    echo "== ⑪ nginx -t 失败: 逐字节回滚 + 有备份 + 绝不 reload =="
    ND2="$TMP/nginx/conf.d2"; mkdir -p "$ND2"
    SITE2="$ND2/$REAL_DOM.conf"
    site_conf "$SITE2" "$REAL_DOM" "$REAL_CRT"
    before2=$(sha256sum "$SITE2" | cut -d' ' -f1)
    : > "$TMP/stub11.log"
    rc=0
    PATH="$TMP/stub:$PATH" STUB_DOCKER_NGINX=1 STUB_DOCKER_CONFD="$ND2" STUB_RUNNING=true \
        STUB_NGINX_T_FAIL=1 STUB_LOG="$TMP/stub11.log" \
        SB_ARG_CERT_FILE="$REAL_CRT" SB_ARG_KEY_FILE="$REAL_KEY" \
        bash "$IPS" --preset ws-cdn --domain "$REAL_DOM" --cdn nginx --tag-prefix chkf --json \
        >"$TMP/ng11.json" 2>"$TMP/ng11.err" || rc=$?
    tag11=$(jget "$TMP/ng11.json" data.nodes.0.tag)
    [[ -n "$tag11" ]] && CREATED+=("$tag11")   # 节点在 nginx 之前就建好了，要清
    after2=$(sha256sum "$SITE2" | cut -d' ' -f1)
    if (( rc == 6 )) && [[ "$before2" == "$after2" ]] \
        && [[ -f "$SITE2.sbpanel-bak" ]] \
        && ! grep -q "nginx -s reload" "$TMP/stub11.log"; then
        ok "nginx -t 失败 → rc=6，站点逐字节恢复，.sbpanel-bak 备份在，reload 一次都没跑"
    else
        bad "nginx -t 失败路径不对 (rc=$rc same=$([[ $before2 == $after2 ]] && echo yes || echo no) reload=$(grep -c 'nginx -s reload' "$TMP/stub11.log"))"
    fi
    [[ -n "$tag11" ]] && bash "$KCTL" server node remove --name "$tag11" --json >/dev/null 2>&1
    CREATED=()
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
    [[ -n "$tagA" ]] && bash "$KCTL" server node remove --name "$tagA" --json >/dev/null 2>&1
    CREATED=()
fi

# ---------------------------------------------------------------- 收尾对账
echo
reap_extra_nodes
svc=$(systemctl is-active sing-box 2>/dev/null || echo "no-systemd")
[[ "$svc" == "active" ]] && ok "sing-box.service 仍 active" || bad "sing-box.service=$svc"
N_END=$(node_count)
[[ "$N_END" == "$BASELINE_NODES" ]] && ok "节点数已回到基线 ($BASELINE_NODES)" \
    || bad "节点数没有回到基线: 现在 $N_END, 基线 $BASELINE_NODES"

echo
echo "结果: $PASS 通过 / $FAIL 失败 / $SKIP 跳过"
(( FAIL == 0 )) && exit 0
exit 1
