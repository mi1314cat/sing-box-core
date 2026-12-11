#!/bin/bash
# ==============================================================
# tools/check_server_stats.sh — `kctl.sh server stats` 回归自测（R3-B3）
#
# 断言的是 R3 契约 §2.1/§2.4/§2.5 在 sing-box 这一侧的形状与安全边界：
#   1. 默认关闭：未 enable 时 config/ 逐字节不变（status 只读，不写不重启）；
#   2. enable：写出**独立片段** config/00-clash-api.json，内容只绑 127.0.0.1:19003；
#      写完必须过 `sing-box check -D <root> -C <config>`；失败要删片段回滚；
#   3. 节点片段一个字节都不动（逐文件 sha256 对比）；
#   4. 幂等：enable 两次不重写、不报错；disable 两次不报错；
#   5. disable：只删自己那一个文件，端口关闭、check 仍 rc=0；
#   6. 回执形状：enabled/endpoint/granularity("aggregate")/format("clash-api")/
#      secret_file(null)/config_ref/reason 七键齐备，且说明里明写
#      "未编译 with_v2ray_api → 只能整机聚合"；
#   7. capabilities.server.stats 按真实依赖门控（有内核 + core.sh 才 supported）。
#
# 全部在 mktemp 沙箱里跑：不碰生产路径、不碰 systemd、不碰防火墙、不装内核。
# 为了让"重启 + 端口复查"在无 systemd 的机器上也走完整分支，沙箱里放一个
# **桩 systemctl**（is-active/show/restart/start 固定应答）与一个**桩内核**
# （check 用 jq 校验每个 *.json；STUB_FAIL_FRAGMENT=1 时只要看到片段就报错，
#  专门用来验证"check 失败必须回滚"）。有真内核时用 --bin 指定，行为更接近真机。
#
# 用法:
#   bash tools/check_server_stats.sh                 # 桩内核
#   bash tools/check_server_stats.sh --bin /root/catmi/sing-box/sing-box
#   bash tools/check_server_stats.sh --keep          # 保留沙箱（排查用）
#
# 退出码: 0 = 全部通过; 1 = 有 FAIL; 2 = 缺依赖/参数错。
# ==============================================================
set -u

SELF="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
SRC="$(cd "$SELF/.." && pwd)"
REAL_BIN=""; KEEP=""
while (( $# )); do
    case "$1" in
        --bin)  REAL_BIN="${2:-}"; shift 2 ;;
        --keep) KEEP=1; shift ;;
        -h|--help) sed -n '2,40p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *) echo "未知参数: $1 (试试 --help)" >&2; exit 2 ;;
    esac
done
for c in jq python3 sha256sum mktemp; do
    command -v "$c" >/dev/null 2>&1 || { echo "[SKIP] 缺少依赖 $c" >&2; exit 2; }
done
[[ -f "$SRC/kctl.sh" && -f "$SRC/src/conf/core.sh" ]] \
    || { echo "[SKIP] 找不到 $SRC/kctl.sh 或 src/conf/core.sh" >&2; exit 2; }
[[ -z "$REAL_BIN" || -x "$REAL_BIN" ]] \
    || { echo "[SKIP] --bin 不是可执行文件: $REAL_BIN" >&2; exit 2; }

PASS=0; FAIL=0; SKIP=0
ok()   { PASS=$((PASS+1)); printf '  [OK]   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  [FAIL] %s\n' "$1"; }
skip() { SKIP=$((SKIP+1)); printf '  [--]   %s\n' "$1"; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/sb-stats-test.XXXXXX")"
LISTENER_PID=""
cleanup() {
    [[ -n "$LISTENER_PID" ]] && kill "$LISTENER_PID" 2>/dev/null
    if [[ -n "$KEEP" ]]; then
        echo "沙箱保留在: $TMP" >&2
    else
        rm -rf "$TMP"
    fi
}
trap cleanup EXIT

R="$TMP/root"
mkdir -p "$R" "$TMP/bin"
cp -a "$SRC/kctl.sh" "$R/kctl.sh" || exit 2
mkdir -p "$R/conf"
cp -a "$SRC/src/conf/." "$R/conf/" 2>/dev/null
cp -a "$SRC/src/sing-box.sh" "$R/sing-box.sh" 2>/dev/null
mkdir -p "$R/config" "$R/out" "$R/cert"

# ---- 内核: 真二进制 > 桩 ----
if [[ -n "$REAL_BIN" ]]; then
    cp -a "$REAL_BIN" "$R/sing-box"
    KERNEL_DESC="真内核 $("$REAL_BIN" version 2>/dev/null | head -1)"
else
    cat > "$R/sing-box" <<'STUB'
#!/bin/bash
# 桩内核: check -D <root> -C <dir> -> jq 校验每个 *.json；STUB_FAIL_FRAGMENT=1 时
# 只要配置目录里出现 clash_api 片段就失败（用来验证 kctl 的"失败必回滚"分支）。
cmd="${1:-}"; shift || true
case "$cmd" in
  version) echo "sing-box version 0.0.0-stub"; exit 0 ;;
  check)
    cdir=""
    while (( $# )); do
      case "$1" in
        -C) cdir="${2:-}"; shift 2 ;;
        -c) jq empty "${2:-}" >/dev/null 2>&1 || { echo "FATAL decode config: ${2:-}"; exit 1; }
            shift 2; exit 0 ;;
        *) shift ;;
      esac
    done
    [[ -n "$cdir" && -d "$cdir" ]] || { echo "FATAL no config dir"; exit 1; }
    if [[ "${STUB_FAIL_FRAGMENT:-}" == "1" && -f "$cdir/00-clash-api.json" ]]; then
      echo "FATAL decode config at $cdir/00-clash-api.json: simulate merge failure"
      exit 1
    fi
    for f in "$cdir"/*.json; do
      [[ -f "$f" ]] || continue
      jq empty "$f" >/dev/null 2>&1 || { echo "FATAL decode config at $f"; exit 1; }
    done
    exit 0 ;;
  *) exit 0 ;;
esac
STUB
    chmod +x "$R/sing-box"
    KERNEL_DESC="桩内核（check 用 jq 校验；STUB_FAIL_FRAGMENT 触发失败分支）"
fi

# ---- 桩 systemctl: 让"重启 + 单元复查"在没有 systemd 的机器上也走完整分支 ----
cat > "$TMP/bin/systemctl" <<'STUB'
#!/bin/bash
sub="${1:-}"; shift || true
case "$sub" in
  show)     echo "LoadState=loaded" ;;
  is-active) echo "active"; exit 0 ;;
  restart|start|stop|daemon-reload|enable|disable) exit 0 ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$TMP/bin/systemctl"
export PATH="$TMP/bin:$PATH"

# ---- 沙箱里的配置：3 个节点片段 + 1 个骨架片段（都不含任何真实凭据）----
cat > "$R/config/00-log.json" <<'J'
{"log":{"level":"info","timestamp":true}}
J
cat > "$R/config/vless-01.json" <<'J'
{"inbounds":[{"type":"vless","tag":"vless-01","listen":"0.0.0.0","listen_port":30029,
  "users":[{"uuid":"00000000-0000-0000-0000-000000000000"}]}]}
J
# 带 TLS 的节点更能代表真网（真内核 check 会真的去解析 x509）。有 openssl 就自签
# 一张测试证书；没有就把 TLS 段去掉（sing-box 允许，check 仍走真实分支）。
if command -v openssl >/dev/null 2>&1; then
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 \
        -subj "/CN=example.com" -keyout "$TMP/t.key" -out "$TMP/t.pem" >/dev/null 2>&1 \
        && TLS_JSON="\"tls\":{\"enabled\":true,\"server_name\":\"example.com\",
         \"certificate_path\":\"$TMP/t.pem\",\"key_path\":\"$TMP/t.key\"},"
fi
if [[ -z "${TLS_JSON:-}" ]]; then
    TLS_JSON=""      # 没 openssl: 不写 TLS 段（不引外部依赖）
    skip "G0 无 openssl，trojan 夹具不带 TLS（check 仍走真内核）"
fi
cat > "$R/config/trojan-01.json" <<J
{"inbounds":[{"type":"trojan","tag":"trojan-01","listen":"0.0.0.0","listen_port":30030,
  "users":[{"password":"test-only-not-a-real-secret"}],
  $TLS_JSON "multiplex":{"enabled":true}}]}
J
cat > "$R/config/shadowtls-01.json" <<'J'
{"inbounds":[{"type":"shadowtls","tag":"shadowtls-01","listen":"::","listen_port":30031,
  "version":3,"users":[{"name":"u","password":"test-only"}],
  "handshake":{"server":"example.com","server_port":443}}]}
J

KCTL=(env SINGBOX_ROOT="$R" KCTL_STATS_WAIT=2 bash "$R/kctl.sh")
cfg_sha_all() {  # 整个 config/ 的逐文件 sha（含片段）
    ( cd "$R/config" && LC_ALL=C ls -1 *.json 2>/dev/null \
        | while read -r n; do printf '%s  %s\n' "$(sha256sum "$n" | awk '{print $1}')" "$n"; done )
}
cfg_sha_nodes() {  # 只算节点/骨架片段的 sha（排除 00-clash-api.json）
    cfg_sha_all | grep -v '00-clash-api.json' | sha256sum | awk '{print $1}'
}
frag="$R/config/00-clash-api.json"
jget() {  # $1=json $2=点路径 -> 打印值（对象/数组按 JSON 打）
    python3 - "$1" "$2" <<'PY'
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception:
    print("<unparsable>"); sys.exit(0)
cur = d
# 分隔符: 默认 '.'；键名本身带 '.' 的（server.stats）用 '|'
sep = "|" if "|" in sys.argv[2] else "."
for p in sys.argv[2].split(sep):
    if isinstance(cur, dict) and p in cur:
        cur = cur[p]
    else:
        cur = None
        break
if isinstance(cur, (dict, list, bool)) or cur is None:
    print(json.dumps(cur, ensure_ascii=False))   # true/false/null 用 JSON 字面量
else:
    print(str(cur))
PY
}

echo "SB server stats 自测 (源码: $SRC)"
echo "沙箱: $TMP   内核: $KERNEL_DESC"
echo "== A. 默认关闭 / 只读 =="

SHA0="$(cfg_sha_all)"
out="$("${KCTL[@]}" server stats status --json 2>/dev/null)"
[[ "$(jget "$out" data.enabled)" == "false" ]] \
    && ok "A1 未 enable 时 status 的 enabled=false" \
    || bad "A1 enabled 应为 false，实际: $(jget "$out" data.enabled)"
[[ "$(jget "$out" data.endpoint)" == "null" ]] \
    && ok "A2 未 enable 时 endpoint=null（不给假地址）" \
    || bad "A2 endpoint 应为 null，实际: $(jget "$out" data.endpoint)"
[[ -n "$(jget "$out" data.reason)" && "$(jget "$out" data.reason)" != "null" ]] \
    && ok "A3 未 enable 时 reason 非空" \
    || bad "A3 reason 为空"
[[ "$(jget "$out" data.granularity)" == "aggregate" ]] \
    && ok "A4 granularity=aggregate（内核事实，不美化）" \
    || bad "A4 granularity 应为 aggregate，实际: $(jget "$out" data.granularity)"
[[ "$(jget "$out" data.format)" == "clash-api" ]] \
    && ok "A5 format=clash-api" \
    || bad "A5 format 应为 clash-api，实际: $(jget "$out" data.format)"
[[ "$(jget "$out" data.secret_file)" == "null" ]] \
    && ok "A6 secret_file=null（clash_api 无 secret）" \
    || bad "A6 secret_file 应为 null，实际: $(jget "$out" data.secret_file)"
case "$(jget "$out" data.config_ref)" in
    */config/00-clash-api.json) ok "A7 config_ref 指向 config/00-clash-api.json" ;;
    *) bad "A7 config_ref 不对: $(jget "$out" data.config_ref)" ;;
esac
[[ "$out" == *"with_v2ray_api"* ]] \
    && ok "A8 说明里明写 with_v2ray_api 未编译（不许包装成 per-node）" \
    || bad "A8 说明里没有 with_v2ray_api 事实"
[[ "$(cfg_sha_all)" == "$SHA0" ]] \
    && ok "A9 status 只读：config/ 逐字节不变" \
    || bad "A9 status 竟改动了 config/"

echo "== B. enable =="
# 19003 上放一个假 listener，模拟"重启后端口真的在听"；端口被占就跳过端口相关断言
python3 - <<'PY' >"$TMP/listener.log" 2>&1 &
import socket
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 19003))
s.listen(5)
while True:
    try:
        c, _ = s.accept()
        c.recv(1024)
        c.sendall(b'{"up":0,"down":0}')
        c.close()
    except Exception:
        break
PY
LISTENER_PID=$!
sleep 0.4
PORT_FREE=1
if ! kill -0 "$LISTENER_PID" 2>/dev/null; then
    PORT_FREE=0; LISTENER_PID=""
    skip "B0 本机 19003 已被占用，端口相关断言跳过（文件/幂等断言照跑）"
fi

NODES0="$(cfg_sha_nodes)"
out="$("${KCTL[@]}" server stats enable --json 2>/dev/null)"; rc=$?
if (( rc == 0 )) && [[ "$(jget "$out" data.enabled)" == "true" ]]; then
    ok "B1 enable 成功且 enabled=true"
else
    bad "B1 enable 失败 (rc=$rc): $(jget "$out" message)"
fi
[[ -f "$frag" ]] && ok "B2 片段 config/00-clash-api.json 已写出" \
    || bad "B2 片段不存在"
want='{"experimental":{"clash_api":{"external_controller":"127.0.0.1:19003"}}}'
got="$(tr -d '[:space:]' < "$frag" 2>/dev/null)"
[[ "$got" == "$want" ]] && ok "B3 片段内容与契约逐字一致（只绑 127.0.0.1:19003）" \
    || bad "B3 片段内容不符: $got"
[[ "$got" == *"0.0.0.0"* ]] && bad "B4 片段出现 0.0.0.0（红线）" \
    || ok "B4 片段未绑定 0.0.0.0"
[[ "$(jget "$out" data.endpoint)" == "http://127.0.0.1:19003" ]] \
    && ok "B5 endpoint=http://127.0.0.1:19003" \
    || bad "B5 endpoint 不符: $(jget "$out" data.endpoint)"
[[ "$(cfg_sha_nodes)" == "$NODES0" ]] \
    && ok "B6 节点片段一个字节都没动（逐文件 sha 相同）" \
    || bad "B6 节点片段被改动了"
if (( PORT_FREE )); then
    [[ "$(jget "$out" data.listening)" == "true" ]] \
        && ok "B7 端口复查: 19003 在听（listening=true）" \
        || bad "B7 listening 应为 true，实际: $(jget "$out" data.listening)"
fi
"$R/sing-box" check -D "$R" -C "$R/config" >/dev/null 2>&1 \
    && ok "B8 写入后 sing-box check rc=0" || bad "B8 写入后 check 失败"

echo "== C. 幂等 =="
mt_before="$(stat -c %Y "$frag" 2>/dev/null)"
sha_frag="$(sha256sum "$frag" | awk '{print $1}')"
out="$("${KCTL[@]}" server stats enable --json 2>/dev/null)"; rc=$?
(( rc == 0 )) && ok "C1 第二次 enable rc=0" || bad "C1 第二次 enable rc=$rc"
[[ "$out" == *"幂等"* ]] && ok "C2 回执明说幂等（未重写/未重启）" \
    || bad "C2 回执没说幂等: $(jget "$out" message)"
[[ "$(sha256sum "$frag" | awk '{print $1}')" == "$sha_frag" && "$(stat -c %Y "$frag")" == "$mt_before" ]] \
    && ok "C3 片段未被重写（内容与 mtime 均未变）" || bad "C3 片段被重写了"
[[ "$(jget "$("${KCTL[@]}" server stats status --json 2>/dev/null)" data.enabled)" == "true" ]] \
    && ok "C4 enable 后 status 报 enabled=true" || bad "C4 status 未报 enabled=true"

echo "== D. disable =="
# 关掉假 listener：disable 之后 19003 必须真的没人听
if [[ -n "$LISTENER_PID" ]]; then kill "$LISTENER_PID" 2>/dev/null; wait "$LISTENER_PID" 2>/dev/null; LISTENER_PID=""; fi
sleep 0.3
out="$("${KCTL[@]}" server stats disable --json 2>/dev/null)"; rc=$?
(( rc == 0 )) && ok "D1 disable rc=0" || bad "D1 disable rc=$rc"
[[ -f "$frag" ]] && bad "D2 片段仍在（disable 没删掉）" || ok "D2 片段已删除"
[[ "$(jget "$out" data.enabled)" == "false" ]] && ok "D3 回执 enabled=false" \
    || bad "D3 回执 enabled 应为 false: $(jget "$out" data.enabled)"
[[ "$(jget "$out" data.port_closed)" == "true" ]] \
    && ok "D4 复查: 19003 已关闭（port_closed=true）" \
    || bad "D4 port_closed 应为 true: $(jget "$out" data.port_closed)"
"$R/sing-box" check -D "$R" -C "$R/config" >/dev/null 2>&1 \
    && ok "D5 删除后 sing-box check 仍 rc=0" || bad "D5 删除后 check 失败"
[[ "$(cfg_sha_all)" == "$SHA0" ]] \
    && ok "D6 收尾: config/ 与测试开始时逐字节一致（逐文件 sha）" \
    || bad "D6 收尾 config/ 与开始时不一致"
out="$("${KCTL[@]}" server stats disable --json 2>/dev/null)"; rc=$?
(( rc == 0 )) && ok "D7 第二次 disable 幂等 rc=0" || bad "D7 第二次 disable rc=$rc"
[[ "$out" == *"已是关闭状态"* ]] && ok "D8 幂等回执明说『已是关闭状态』" \
    || bad "D8 幂等回执文案: $(jget "$out" message)"

echo "== E. check 失败必须回滚 =="
out="$(STUB_FAIL_FRAGMENT=1 "${KCTL[@]}" server stats enable --json 2>/dev/null)"; rc=$?
(( rc != 0 )) && ok "E1 片段过不了 check 时 enable 返回非 0 (rc=$rc)" \
    || bad "E1 竟然返回成功"
[[ -f "$frag" ]] && bad "E2 失败后片段残留（应删除回滚）" || ok "E2 失败后片段已删除"
[[ "$(cfg_sha_all)" == "$SHA0" ]] && ok "E3 回滚后 config/ 与基线逐字节一致" \
    || bad "E3 回滚后 config/ 与基线不一致"
"$R/sing-box" check -D "$R" -C "$R/config" >/dev/null 2>&1 \
    && ok "E4 回滚后 check rc=0" || bad "E4 回滚后 check 仍失败"
[[ "$out" == *"已删除片段回滚"* || "$out" == *"回滚"* ]] \
    && ok "E5 回执明说已回滚（不谎报成功）" || bad "E5 回执没说回滚"

echo "== F. capabilities 门控 =="
out="$("${KCTL[@]}" capabilities --json 2>/dev/null)"
[[ "$(jget "$out" "data|commands|server.stats|supported")" == "true" ]] \
    && ok "F1 有内核 + core.sh 时 server.stats supported=true" \
    || bad "F1 supported 应为 true: $(jget "$out" "data|commands|server.stats")"
[[ "$(jget "$out" "data|commands|server.stats|granularity")" == "aggregate" ]] \
    && ok "F2 capabilities 里 granularity=aggregate" \
    || bad "F2 capabilities granularity 不对"
[[ "$(jget "$out" "data|commands|server.stats|format")" == "clash-api" ]] \
    && ok "F3 capabilities 里 format=clash-api" || bad "F3 capabilities format 不对"
[[ "$(jget "$out" "data|commands|server.stats|per_inbound")" == "false" ]] \
    && ok "F4 capabilities.per_inbound=false（不许美化）" || bad "F4 per_inbound 应为 false"
# 缺内核 → supported 必须翻 false（按真实依赖门控，不是写死）
mv "$R/sing-box" "$R/sing-box.hidden"
out="$("${KCTL[@]}" capabilities --json 2>/dev/null)"
[[ "$(jget "$out" "data|commands|server.stats|supported")" == "false" ]] \
    && ok "F5 缺内核二进制时 supported=false" || bad "F5 缺内核仍报 supported=true"
[[ -n "$(jget "$out" "data|commands|server.stats|reason")" && "$(jget "$out" "data|commands|server.stats|reason")" != "null" ]] \
    && ok "F6 缺依赖时给 reason" || bad "F6 缺依赖没有 reason"
mv "$R/sing-box.hidden" "$R/sing-box"

echo
echo "结果: $PASS 通过 / $FAIL 失败 / $SKIP 跳过"
(( FAIL == 0 )) || exit 1
exit 0
