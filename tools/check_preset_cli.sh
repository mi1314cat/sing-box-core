#!/bin/bash
# ==============================================================
# tools/check_preset_cli.sh —— D3 回归: `preset` 在**非交互路径**必须真的生效
#
# 盘点的 D3 是: sb_ask_preset 里一句 `if sb_arg PRESET; then return 0; fi`
# 把非交互路径的预置整个跳过 —— 契约里挂着 --preset, 传了却什么都不改。
# 这个脚本钉住三件事:
#   ① 内核解析器（sb_preset_apply/sb_preset_fill_args）对**每一个**预置 id
#      的结果, 必须与 kctl schema 导出的 presets[].params 一致
#      （同一份 SB_PRESETS 表, 两种出口不许分叉）;
#   ② 显式参数永远优先于预置（transport/cert/flow 三种都验）;
#   ③ 真机回路: kctl create --params '{"preset":...}' 落盘后 effective 必须
#      体现预置（transport/mux/cert）, 且回执里不再出现"preset 被忽略"类告警。
#
# 用法:
#   bash tools/check_preset_cli.sh                  # 自动找安装根 /root/catmi/sing-box
#   bash tools/check_preset_cli.sh --root DIR       # 指定安装根
#   bash tools/check_preset_cli.sh --no-kernel      # 只跑 ① ② ③（不建节点）
#   bash tools/check_preset_cli.sh --keep           # 失败时保留临时目录
#
# 退出码: 0 全部通过 / 1 有 FAIL / 2 环境不满足（缺安装根/kctl）
# ==============================================================
set -u
set -o pipefail

SELF="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
SRC="$(cd "$SELF/.." && pwd)"
ROOT=""
NO_KERNEL=0
KEEP=0
while (( $# )); do
    case "$1" in
        --root)      ROOT="${2:-}"; shift 2 ;;
        --no-kernel) NO_KERNEL=1; shift ;;
        --keep)      KEEP=1; shift ;;
        -h|--help)   sed -n '2,26p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *)           echo "未知参数: $1 (试试 --help)" >&2; exit 2 ;;
    esac
done
if [[ -z "$ROOT" ]]; then
    for c in "$SRC" /root/catmi/sing-box; do
        [[ -f "$c/kctl.sh" && -d "$c/conf" ]] && { ROOT="$c"; break; }
    done
fi
[[ -n "$ROOT" && -d "$ROOT/conf" ]] || { echo "环境不满足: 找不到安装根（--root）" >&2; exit 2; }
LIB="$ROOT/conf/lib.sh"
KCTL="$ROOT/kctl.sh"
[[ -f "$LIB" ]] || { echo "环境不满足: 找不到 $LIB" >&2; exit 2; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/chk-preset-cli.XXXXXX")
cleanup() {
    if (( KEEP )); then echo "临时目录保留: $TMP" >&2; else rm -rf "$TMP"; fi
}
trap cleanup EXIT
mkdir -p "$TMP/root"
PASS=0; FAIL=0; SKIP=0
ok()   { PASS=$((PASS+1)); printf '  [OK]   %s\n' "$*"; }
bad()  { FAIL=$((FAIL+1)); printf '  [FAIL] %s\n' "$*"; }
skip() { SKIP=$((SKIP+1)); printf '  [SKIP] %s\n' "$*"; }

kctl_j() { bash "$KCTL" "$@" --json; }
free_port() {
    python3 - <<'PY'
import socket
s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()
PY
}

# 在干净子 shell 里跑内核解析器, 输出 KV
resolve() { # <preset> <proto> [EXTRA_ENV=V ...]
    local preset="$1" proto="$2"; shift 2
    (
        export SB_ROOT="$TMP/root" SB_CONFIG_DIR="$TMP/root/config" SB_OUT_DIR="$TMP/root/out" \
               SB_BACKUP_DIR="$TMP/root/backup" SB_BIN=/bin/false
        # shellcheck source=/dev/null
        source "$LIB" >/dev/null 2>&1 || exit 90
        export SB_ARG_PRESET="$preset"
        for kv in "$@"; do export "$kv"; done
        sb_ask_preset "$proto" >/dev/null 2>"$TMP/err.txt" || exit 1
        printf 'TR=%s\nCERT=%s\nFLOW=%s\nMUX=%s\nECH=%s\nPAD=%s\nAM=%s\nMUXT=%s\n' \
            "${SB_ARG_TRANSPORT:-}" "${SB_ARG_CERT:-}" "${SB_PRESET_FLOW:-}" \
            "${SB_ARG_MUX:-}" "${SB_ARG_ECH:-}" "${SB_ARG_PADDING:-}" \
            "${SB_ARG_ACCESS_MODE:-}" \
            "${SB_ARG_MUX_MAXCONN:-}/${SB_ARG_MUX_MINSTR:-}/${SB_ARG_MUX_MAXSTR:-}"
    )
}
kv() { printf '%s\n' "$1" | sed -n "s/^$2=//p"; }

echo "安装根: $ROOT"
echo
echo "== A. 解析器 vs schema.presets（同一份 SB_PRESETS 的两个出口） =="
CAPS=$(kctl_j capabilities 2>/dev/null) || true
PROTOS=$(printf '%s' "$CAPS" | python3 -c '
import json, sys
try:
    print(" ".join(json.load(sys.stdin)["data"]["commands"]["server.node.create.params"]["protocols"]))
except Exception:
    print("")
')
[[ -n "$PROTOS" ]] || { echo "环境不满足: kctl capabilities 没有协议清单" >&2; exit 2; }
PAIRS="$TMP/pairs.tsv"
: > "$PAIRS"
for p in $PROTOS; do
    SCHEMA=$(kctl_j server node schema --proto "$p" 2>/dev/null) || continue
    printf '%s' "$SCHEMA" > "$TMP/schema.json"
    python3 - "$p" "$TMP/schema.json" >> "$PAIRS" <<'PY'
import json, sys
proto, path = sys.argv[1], sys.argv[2]
try:
    d = json.load(open(path, encoding="utf-8"))
except Exception:
    raise SystemExit(0)
data = d.get("data") or {}
names = [f.get("name") for f in data.get("fields") or []]
for it in data.get("presets") or []:
    params = it.get("params") or {}
    def s(v):
        return "" if v in (None, False) else ("1" if v is True else str(v))
    flow = "xtls-rprx-vision" if params.get("flow") == "vision" else ""
    if "flow" not in names:
        flow = ""
    print("|".join([proto, it.get("id"), s(params.get("transport")), s(params.get("cert")),
                     flow, s(params.get("mux")), s(params.get("ech")),
                     "explicit" if params.get("padding") else "",
                     s(params.get("access_mode"))]))
PY
done
[[ -s "$PAIRS" ]] || { bad "schema.presets 一条都没读到"; }
while IFS='|' read -r proto pid exp_tr exp_cert exp_flow exp_mux exp_ech exp_pad exp_am; do
    [[ -n "${pid:-}" ]] || continue
    if ! out=$(resolve "$pid" "$proto"); then
        bad "$proto/$pid 解析失败: $(head -1 "$TMP/err.txt" 2>/dev/null)"
        continue
    fi
    got_tr=$(kv "$out" TR); got_cert=$(kv "$out" CERT); got_flow=$(kv "$out" FLOW)
    got_mux=$(kv "$out" MUX); got_ech=$(kv "$out" ECH); got_pad=$(kv "$out" PAD)
    got_am=$(kv "$out" AM)
    msg=""
    [[ "$got_tr" == "$exp_tr" ]] || msg+=" transport=[$got_tr≠$exp_tr]"
    [[ "$got_cert" == "$exp_cert" ]] || msg+=" cert=[$got_cert≠$exp_cert]"
    [[ "$got_flow" == "$exp_flow" ]] || msg+=" flow=[$got_flow≠$exp_flow]"
    [[ "$got_mux" == "$exp_mux" ]] || msg+=" mux=[$got_mux≠$exp_mux]"
    [[ "$got_ech" == "$exp_ech" ]] || msg+=" ech=[$got_ech≠$exp_ech]"
    [[ "$got_pad" == "$exp_pad" ]] || msg+=" padding=[$got_pad≠$exp_pad]"
    [[ "$got_am" == "$exp_am" ]] || msg+=" access_mode=[$got_am≠$exp_am]"
    if [[ -z "$msg" ]]; then ok "$proto/$pid → 与 schema.presets 一致"; else bad "$proto/$pid 分叉:$msg"; fi
done < "$PAIRS"

echo
echo "== B. 显式参数优先于预置 =="
out=$(resolve tcp-vision vless SB_ARG_TRANSPORT=ws) || out=""
g=$(kv "$out" TR)
[[ "$g" == "ws" ]] && ok "显式 SB_ARG_TRANSPORT=ws 覆盖预置 tcp" || bad "显式 transport 被预置覆盖: [$g]"
out=$(resolve tcp-vision vless SB_ARG_CERT=self) || out=""
g=$(kv "$out" CERT)
[[ "$g" == "self" ]] && ok "显式 SB_ARG_CERT=self 覆盖预置 reality" || bad "显式 cert 被预置覆盖: [$g]"
out=$(resolve tcp-vision vless SB_ARG_FLOW=none) || out=""
g=$(kv "$out" FLOW)
[[ -z "$g" ]] && ok "显式 SB_ARG_FLOW=none 让预置的 vision 让位" || bad "显式 flow 没生效: [$g]"

echo
echo "== C. 无预置 / 非法预置 =="
out=$(resolve none vless) || out=""
[[ -z "$(kv "$out" TR)$(kv "$out" CERT)$(kv "$out" FLOW)$(kv "$out" MUX)$(kv "$out" ECH)" ]] \
    && ok "preset=none 不注入任何维度" || bad "preset=none 仍有注入: $out"
if resolve no-such-preset vless >/dev/null 2>&1; then
    bad "未知预置 id 竟然解析成功（应报错）"
else
    grep -q "预置方案不存在" "$TMP/err.txt" && ok "未知预置 id 报错: $(head -1 "$TMP/err.txt")" \
        || bad "未知预置 id 报错信息不对: $(head -1 "$TMP/err.txt")"
fi
# ECH 预置必须把 SB_ARG_ECH 打开（D4 的 CLI 可用性前提）
if out=$(resolve tuic-ech tuic); then
    g=$(kv "$out" ECH)
    [[ "$g" == "1" ]] && ok "tuic-ech → SB_ARG_ECH=1（ECH 预置能落到非交互参数层）" \
        || bad "tuic-ech 没打开 ECH: [$g]"
else
    bad "tuic-ech 解析失败"
fi

echo
echo "== D. 真机回路: create --params preset → effective 体现预置 =="
if (( NO_KERNEL )) || [[ ! -x "$ROOT/sing-box" || ! -d "$ROOT/config" ]]; then
    skip "没有内核/服务端组件，跳过 create 回路"
else
    P=$(free_port)
    OUTJ="$TMP/create.json"
    rc=0
    kctl_j server node create --params \
        "{\"preset\":\"grpc-video\",\"port\":$P,\"listen_addr\":\"127.0.0.1\",\"server_addr\":\"198.51.100.10\"}" \
        > "$OUTJ" 2>"$TMP/create.err" || rc=$?
    if (( rc != 0 )); then
        bad "create --preset grpc-video 失败 (rc=$rc): $(head -2 "$TMP/create.err")"
    else
        tag=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print((d.get("data") or {}).get("node") or "")' "$OUTJ")
        read -r e_tr e_mux e_cert e_warn < <(python3 - "$OUTJ" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
e = (d.get("data") or {}).get("effective") or {}
w = "|".join((d.get("data") or {}).get("warnings") or [])
print(e.get("transport") or "-", "1" if e.get("mux") else "0", e.get("cert") or "-", w or "-")
PY
)
        [[ "$e_tr" == "grpc" ]] && ok "effective.transport=grpc（预置生效）" \
            || bad "effective.transport=$e_tr（预置未生效）"
        [[ "$e_mux" == "1" ]] && ok "effective.mux=true（预置的 mux 档位生效）" \
            || bad "effective.mux=$e_mux（预置的 mux 未生效）"
        [[ "$e_cert" == "reality" ]] && ok "effective.cert=reality（预置的证书档生效）" \
            || bad "effective.cert=$e_cert"
        [[ "$e_warn" == "-" ]] && ok "回执无 warnings（不再有'preset 被忽略'）" \
            || bad "回执仍有 warnings: $e_warn"
        if [[ -n "$tag" ]]; then
            bash "$KCTL" server node remove --name "$tag" --json >/dev/null 2>&1 \
                && ok "清理测试节点 $tag" || bad "清理测试节点 $tag 失败"
        fi
    fi
    # 预置标签会把中文写进 tag（shadowsocks 的 ss-web → "-plain-网页"）。
    # create 能产出就必须能按同一个 tag 删掉 —— 否则"建得出来删不掉"。
    P3=$(free_port)
    OUTJ3="$TMP/create_ss.json"
    rc=0
    kctl_j server node create --proto shadowsocks --params \
        "{\"preset\":\"ss-web\",\"port\":$P3,\"listen_addr\":\"127.0.0.1\",\"server_addr\":\"198.51.100.10\"}" \
        > "$OUTJ3" 2>"$TMP/create_ss.err" || rc=$?
    tag3=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print((d.get("data") or {}).get("node") or "")' "$OUTJ3" 2>/dev/null)
    if (( rc == 0 )) && [[ -n "$tag3" ]]; then
        rc3=0
        kctl_j server node remove --name "$tag3" >"$TMP/rm_ss.json" 2>"$TMP/rm_ss.err" || rc3=$?
        if (( rc3 == 0 )) && python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
sys.exit(0 if (d.get("ok") and (d.get("data") or {}).get("deleted")) else 1)' "$TMP/rm_ss.json" 2>/dev/null; then
            ok "非 ASCII 预置 tag 能删回来（create $tag3 → remove OK）"
        else
            bad "非 ASCII 预置 tag 删不掉 (rc=$rc3 tag=$tag3): $(head -1 "$TMP/rm_ss.err")"
        fi
    else
        bad "创建 shadowsocks ss-web 失败 (rc=$rc): $(head -2 "$TMP/create_ss.err")"
    fi

    # 未知预置在适配层就该 2（不该拖到内核里变成 INTERNAL 1）
    P2=$(free_port)
    rc=0; kctl_j server node create --params "{\"preset\":\"nope-preset\",\"port\":$P2}" >"$TMP/u.json" 2>/dev/null || rc=$?
    if (( rc == 2 )) && python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
sys.exit(0 if d.get("code") == "INVALID_ARGUMENT" else 1)' "$TMP/u.json" 2>/dev/null; then
        ok "未知预置 → INVALID_ARGUMENT(2)"
    else
        bad "未知预置的退出码/错误码不对 (rc=$rc)"
    fi
fi

echo
echo "结果: $PASS 通过 / $FAIL 失败 / $SKIP 跳过"
(( FAIL == 0 )) && exit 0
exit 1
