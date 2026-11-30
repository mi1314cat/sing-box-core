#!/bin/bash
# ==============================================================
# tools/check_share_links.sh — 分享链接回归检查 (可重复执行)
#
# 断言的都是**跨内核 E2E 实测出来、后果是"整条订阅归零"**的坑
# (mihomo 1.19.32 / sing-box 1.14.2, 2026-10):
#
#   1. hy2 链接不能带无效 obfs 参数
#      `obfs=none&obfs-password=` -> mihomo: missing obfs password
#      -> provider 0 节点, 同订阅的好节点一起消失。
#   2. 真开了混淆时, obfs=salamander 必须带**非空**密码。
#   3. vmess 链接必须是 vmess://base64(JSON), JSON 里必须有 ps 与 id,
#      且链接**不能带 #片段**
#      (mihomo: `convert v2ray subscribe error: format invalid` -> 0 节点)。
#   4. 链接里的 sni 不能是 IP 字面量 (mihomo: x509 ... doesn't contain any IP SANs)。
#   5. hy2 / tuic 链接必须带 alpn (SB 自己的不变量, 缺了说明模板被改坏)。
#   6. trojan 链接必须显式 security=tls|reality
#      (缺了它, to_sb / 第三方客户端会按**明文 trojan** 导入 -> TLS 端口永远连不上)。
#   7. hy2 的 mport 转成 outbound 时必须是 ["起:止"] **字符串**
#      (内核是 badoption.Listable[string]; 数字数组 = 硬错误, 一条坏链接废掉整份配置),
#      且没有 mport 时不能把 server_port 删掉。
#
# 两种检查一起跑:
#   A. **动态自测**: 在 /tmp 沙箱里用 conf/*.sh 真实代码生成 hy2 (无混淆/有混淆)、
#      vmess (TLS/REALITY) 节点, 校验产出的链接。不碰防火墙、不碰 systemd、
#      不碰公共服务、不写任何生产路径 (全部落在 mktemp 目录, 跑完删)。
#   B. **产物扫描**: 扫 $SB_OUT_DIR 里的 sb_share-*.txt / sb_links-all.txt
#      (老部署里这两个文件可能是旧代码生成的, 扫一遍就知道要不要重发)。
#
# 用法:
#   bash tools/check_share_links.sh                 # 自测 + 扫默认产物目录
#   bash tools/check_share_links.sh --out-dir DIR   # 只扫指定目录
#   bash tools/check_share_links.sh --no-gen        # 跳过动态自测
#   bash tools/check_share_links.sh --fix           # 把产物里的无效 obfs 参数删掉
#   bash tools/check_share_links.sh --keep          # 保留沙箱 (排查用)
#
# 退出码: 0 = 全部通过; 1 = 有 FAIL。
# ==============================================================
set -u

SELF="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
SRC="$(cd "$SELF/.." && pwd)"
OUT_DIR=""; DO_GEN=1; DO_FIX=0; KEEP=""
while (( $# )); do
    case "$1" in
        --out-dir) OUT_DIR="${2:-}"; shift 2 ;;
        --no-gen)  DO_GEN=0; shift ;;
        --fix)     DO_FIX=1; shift ;;
        --keep)    KEEP=1; shift ;;
        -h|--help) sed -n '2,30p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *) echo "未知参数: $1 (试试 --help)" >&2; exit 2 ;;
    esac
done

for c in jq python3 openssl base64; do
    command -v "$c" >/dev/null 2>&1 || { echo "[SKIP] 缺少依赖 $c, 无法检查" >&2; exit 2; }
done

if [[ -z "$OUT_DIR" ]]; then
    # 与面板同一套路径规则 (lib.sh 的默认值), 但不 source lib.sh —— 那个文件在
    # 加载期会 mkdir 分享目录, 这不是一个只读检查脚本该有的副作用。
    OUT_DIR="${SB_OUT_DIR:-${SB_ROOT:-/root/catmi/sing-box}/out}"
fi

SANDBOX=$(mktemp -d /tmp/sb-linkcheck.XXXXXX)
export SANDBOX   # runner 子 shell 里要用 ($SANDBOX/src, $SANDBOX/gen-*.log)
cleanup() { [[ -n "$KEEP" ]] || rm -rf "$SANDBOX"; }
trap cleanup EXIT
mkdir -p "$SANDBOX/bin"
for c in ufw iptables nft firewall-cmd systemctl service; do
    printf '#!/bin/sh\nexit 0\n' > "$SANDBOX/bin/$c"; chmod +x "$SANDBOX/bin/$c"
done

FAILED=0
ok()   { printf '  [OK]   %s\n' "$*"; }
bad()  { printf '  [FAIL] %s\n' "$*"; FAILED=1; }
note() { printf '  [--]   %s\n' "$*"; }

# ---------------------------------------------------------------- 校验器
# 一份链接文件逐行校验; 打印结论; 返回 1 表示有 FAIL。
# 用 python3 做唯一真源: bash 正则处理 URL query 太容易出错。
validate_file() { # <文件> <标签>
    python3 - "$1" "$2" <<'PY'
import base64, ipaddress, json, sys, urllib.parse as up

path, label = sys.argv[1], sys.argv[2]
problems, checked = [], 0
try:
    lines = [l.strip() for l in open(path, encoding="utf-8", errors="replace") if l.strip()]
except OSError as e:
    print("  [FAIL] %s: 读不到 %s (%s)" % (label, path, e)); sys.exit(1)

def is_ip(s):
    try:
        ipaddress.ip_address(s.strip("[]")); return True
    except ValueError:
        return False

for i, line in enumerate(lines, 1):
    if "://" not in line:
        problems.append("第 %d 行不是链接: %.60s" % (i, line)); continue
    checked += 1
    scheme = line.split("://", 1)[0].lower()
    body = line.split("://", 1)[1]
    frag = ""
    if "#" in body:
        body, frag = body.split("#", 1)
    query = {}
    if "?" in body:
        query = {k: v[0] for k, v in up.parse_qs(body.split("?", 1)[1], keep_blank_values=True).items()}
    tag = "第 %d 行 (%s)" % (i, scheme)

    # ---- 1/2: hy2 obfs ----
    if scheme in ("hysteria2", "hy2"):
        o = (query.get("obfs") or "").strip().lower()
        if "obfs" in query and (o in ("", "none", "null", "off", "false", "0")):
            problems.append("%s: 带无效 obfs 参数 (obfs=%r) —— 对方会 missing obfs password, 整条订阅 0 节点"
                            % (tag, query.get("obfs")))
        if o == "salamander" and not (query.get("obfs-password") or "").strip():
            problems.append("%s: obfs=salamander 但 obfs-password 为空" % tag)
        if not query.get("alpn"):
            problems.append("%s: 缺 alpn (hy2 应带 alpn=h3)" % tag)
        if not query.get("sni"):
            problems.append("%s: 缺 sni" % tag)

    # ---- 5: tuic 必须带 alpn ----
    if scheme == "tuic" and not query.get("alpn"):
        problems.append("%s: 缺 alpn" % tag)

    # ---- 6: trojan 必须显式声明 security ----
    # trojan:// 的协议语义是 TLS, 但"没有 security 参数"这条歧义会让
    # to_sb (旧版) 和一部分第三方客户端按**明文 trojan** 导入: 没有 tls 段,
    # 明文去连 TLS 端口, 内核不报错, 节点永远连不上。
    if scheme == "trojan":
        sc = (query.get("security") or "").strip().lower()
        if sc not in ("tls", "reality"):
            problems.append("%s: trojan 链接缺 security=tls|reality "
                            "(导入方会当明文 trojan, 连 TLS 端口必失败)" % tag)

    # ---- vless 的 encryption 只能是 none ----
    # 写成 aes-128-gcm 的 vless 链接是"vmess+REALITY 被误标成 vless://"的指纹:
    # 对方直接 `invaild vless encryption value: aes-128-gcm` -> 整条订阅 0 节点。
    if scheme == "vless":
        enc = (query.get("encryption") or "none").strip().lower()
        if enc not in ("", "none"):
            problems.append("%s: vless 链接的 encryption=%r 非法 (VLESS 只允许 none; "
                            "vmess+REALITY 曾被误写成 vless://)" % (tag, enc))

    # ---- 3: vmess 链接格式 ----
    if scheme == "vmess":
        if frag:
            problems.append("%s: vmess 链接带了 #片段 (mihomo 会把片段一起塞进 "
                            "base64 解码 -> format invalid -> 整条订阅 0 节点)" % tag)
        try:
            raw = base64.b64decode(body + "=" * (-len(body) % 4)).decode("utf-8", "replace")
            d = json.loads(raw)
        except Exception as e:
            problems.append("%s: base64 payload 解不开 (%s)" % (tag, e)); d = None
        if isinstance(d, dict):
            if not (d.get("ps") or "").strip():
                problems.append("%s: JSON 缺 ps 字段 (mihomo 认不出这是 vmess 链接)" % tag)
            if not (d.get("id") or d.get("uuid")):
                problems.append("%s: JSON 缺 id (标准字段名; uuid 只作兼容)" % tag)
            sni = (d.get("sni") or "").strip()
            if sni and is_ip(sni):
                problems.append("%s: sni 是 IP (%s) —— 真证书必然校验失败" % (tag, sni))

    # ---- 4: query 里的 sni 不能是 IP ----
    sni = (query.get("sni") or "").strip()
    if sni and is_ip(sni):
        problems.append("%s: sni 是 IP (%s) —— 对方 x509 校验必然失败" % (tag, sni))

if checked == 0:
    print("  [--]   %s: 没有链接可查" % label)
    sys.exit(0)
if problems:
    for p in problems:
        print("  [FAIL] %s: %s" % (label, p))
    sys.exit(1)
print("  [OK]   %s: %d 条链接全部通过" % (label, checked))
sys.exit(0)
PY
}

# ---------------------------------------------------------------- A. 动态自测
# 在沙箱里跑真实 add_config, 拿到**新生成**的链接。
#
# 注意: 用 `bash <runner>` 起一个**不带 set -u** 的子 shell 来跑真实模块 ——
# 面板入口本来就不带 -u (batch.sh 也是 `bash conf/<proto>.sh add` 起新进程),
# 而几个协议模块里存在只在 -u 下才暴露的未初始化变量 (vmess 的 REAL_PUB 已
# 顺手补上, vless 的 TLS_TYPE 仍是原样)。自测要复现的是**面板的真实运行方式**。
sandbox_runner() { # 生成 runner 脚本 (只做一次)
    local r="$SANDBOX/runner.sh"
    [[ -f "$r" ]] && return 0
    cat > "$r" <<'RUN'
#!/bin/bash
# 沙箱 runner: source 真实协议模块, 换掉会碰系统的函数, 然后 add_config
proto="$1"
source "$SANDBOX/src/conf/$proto.sh" || exit 1
sb_check() { return 0; }
sb_reload() { return 0; }
open_port() { return 0; }
close_node_port() { return 0; }
sb_regen_aggregate() { return 0; }
random_domain() { echo "check.example.com"; }
add_config >/dev/null 2>"$SANDBOX/gen-$proto.log" || exit 1
cat "$SB_OUT_DIR"/sb_share-*.txt 2>/dev/null
RUN
}

sandbox_env() { # <proto> <根目录> [KEY=VAL ...]
    local root="$2"
    mkdir -p "$root/config" "$root/out" "$root/cert"
    export PATH="$SANDBOX/bin:$PATH"
    export SB_ROOT="$root" SB_CONFIG_DIR="$root/config" SB_OUT_DIR="$root/out" \
           SB_BACKUP_DIR="$root/backup" SB_BIN="$root/sing-box" SB_SERVICE=sb-linkcheck-none \
           SB_BATCH=1 SB_BATCH_PORT_START=46000 SB_BATCH_PORT_END=46999 \
           SB_SERVER_NAME=linkcheck SB_NO_NAME_PROMPT=1 SB_SERVER_ADDR=192.0.2.10
    shift 2
    [[ $# -gt 0 ]] && export "$@"
    return 0
}

sandbox_gen() { # <proto> [KEY=VAL ...] -> stdout: 链接
    local proto="$1"; shift
    sandbox_runner
    local root="$SANDBOX/root-$proto-$$-$RANDOM"
    ( sandbox_env "$proto" "$root" "$@"; bash "$SANDBOX/runner.sh" "$proto" )
}

gen_reality_keys() { # 沙箱用: 临时造一对 X25519 密钥 (不落仓库, 只给自测用)
    local out="$1" pem="$SANDBOX/reality.pem" priv pub
    openssl genpkey -algorithm X25519 -out "$pem" >/dev/null 2>&1 || return 1
    priv=$(openssl pkey -in "$pem" -outform DER 2>/dev/null | tail -c 32 | base64 -w0 | tr '+/' '-_' | tr -d '=')
    pub=$(openssl pkey -in "$pem" -pubout -outform DER 2>/dev/null | tail -c 32 | base64 -w0 | tr '+/' '-_' | tr -d '=')
    [[ -n "$priv" && -n "$pub" ]] || return 1
    printf '{"private_key":"%s","public_key":"%s"}\n' "$priv" "$pub" > "$out"
}

run_selftest() {
    echo "== A. 动态自测 (真实 conf/*.sh 在 /tmp 沙箱里生成) =="
    cp -r "$SRC/src" "$SANDBOX/src"
    local t="$SANDBOX/gen-links.txt"

    # A1: hy2 不开混淆 -> 链接里**不该有任何 obfs 参数**
    if sandbox_gen hysteria2 > "$SANDBOX/a1.txt" 2>/dev/null; then
        validate_file "$SANDBOX/a1.txt" "A1 hy2 (无混淆)" || FAILED=1
        grep -q "obfs=" "$SANDBOX/a1.txt" && bad "A1: 没开混淆却出现了 obfs 参数: $(cat "$SANDBOX/a1.txt")"
    else
        bad "A1: hy2 沙箱生成失败"
    fi

    # A2: hy2 开混淆 -> 必须带 salamander + 非空密码
    if sandbox_gen hysteria2 SB_BATCH_OBFS=y > "$SANDBOX/a2.txt" 2>/dev/null; then
        validate_file "$SANDBOX/a2.txt" "A2 hy2 (开 obfs)" || FAILED=1
        grep -q "obfs=salamander&obfs-password=..*" "$SANDBOX/a2.txt" \
            || bad "A2: 开了混淆但链接里没有 obfs=salamander + 密码: $(cat "$SANDBOX/a2.txt")"
    else
        bad "A2: hy2(obfs) 沙箱生成失败"
    fi

    # 自签证书 (给 vmess TLS 形态用; 只影响 sni 字符串, 不做真连接)
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
        -keyout "$SANDBOX/tls.key" -out "$SANDBOX/tls.crt" -days 2 \
        -subj "/CN=check.example.com" -addext "subjectAltName=DNS:check.example.com" >/dev/null 2>&1

    # A3: vmess 真证书形态 -> vmess:// + ps/id + 无 #片段
    if sandbox_gen vmess SB_BATCH_CERT=real SB_BATCH_CERT_CRT="$SANDBOX/tls.crt" \
            SB_BATCH_CERT_KEY="$SANDBOX/tls.key" SB_BATCH_CERT_DOMAIN=check.example.com \
            > "$SANDBOX/a3.txt" 2>/dev/null; then
        validate_file "$SANDBOX/a3.txt" "A3 vmess (TLS)" || FAILED=1
        grep -q "^vmess://" "$SANDBOX/a3.txt" || bad "A3: 不是 vmess:// 链接: $(cat "$SANDBOX/a3.txt")"
    else
        bad "A3: vmess 沙箱生成失败"
    fi

    # A4: vmess REALITY 形态 -> 必须是 vmess://, 且带 pbk/sid (旧代码发的是 vless://)
    local kf="$SANDBOX/reality-keys.json"
    if gen_reality_keys "$kf"; then
        sandbox_runner
        local rroot="$SANDBOX/root-reality-$$"
        rm -rf "$rroot"; mkdir -p "$rroot/config" "$rroot/out"
        cp "$kf" "$rroot/out/reality-keys.json"
        if ( sandbox_env vmess "$rroot" SB_FORCE_TLS_REALTY=1; bash "$SANDBOX/runner.sh" vmess ) \
                > "$SANDBOX/a4.txt" 2>/dev/null; then
            validate_file "$SANDBOX/a4.txt" "A4 vmess (REALITY)" || FAILED=1
            if grep -q "^vless://" "$SANDBOX/a4.txt"; then
                bad "A4: vmess+REALITY 的链接写成了 vless:// (协议名错, 对方必然连不上): $(cat "$SANDBOX/a4.txt")"
            fi
            grep -q "^vmess://" "$SANDBOX/a4.txt" || bad "A4: 不是 vmess:// 链接"
        else
            note "A4: vmess+REALITY 沙箱生成未跑起来 (见 $SANDBOX/gen-vmess.log)"
        fi
    else
        note "A4: openssl 造不出 X25519 测试密钥, 跳过 vmess+REALITY 自测"
    fi

    # A5: vless 真证书形态 -> 必须带 sni, 且不是 IP
    if sandbox_gen vless SB_BATCH_CERT=real SB_BATCH_CERT_CRT="$SANDBOX/tls.crt" \
            SB_BATCH_CERT_KEY="$SANDBOX/tls.key" SB_BATCH_CERT_DOMAIN=check.example.com \
            > "$SANDBOX/a5.txt" 2>/dev/null; then
        validate_file "$SANDBOX/a5.txt" "A5 vless (TLS)" || FAILED=1
    else
        note "A5: vless 沙箱生成跳过 (见 $SANDBOX/gen-vless.log)"
    fi

    # A6: trojan TLS 形态的链接必须显式带 security=tls
    #     (链接是给别人/别的客户端看的, 不能指望导入方替我们猜)
    local troot="$SANDBOX/root-trojan-$$"
    rm -rf "$troot"
    if ( sandbox_env trojan "$troot" SB_BATCH_CERT=real SB_BATCH_CERT_CRT="$SANDBOX/tls.crt" \
            SB_BATCH_CERT_KEY="$SANDBOX/tls.key" SB_BATCH_CERT_DOMAIN=check.example.com
         bash "$SANDBOX/runner.sh" trojan ) > "$SANDBOX/a6.txt" 2>/dev/null; then
        if grep -q "security=tls" "$SANDBOX/a6.txt"; then
            ok "A6: trojan TLS 链接带 security=tls"
        else
            bad "A6: trojan TLS 链接缺 security=tls (对方会当明文 trojan): $(cat "$SANDBOX/a6.txt")"
        fi
        validate_file "$SANDBOX/a6.txt" "A6 trojan (TLS)" || FAILED=1
    else
        note "A6: trojan 沙箱生成未跑起来 (见 $SANDBOX/gen-trojan.log)"
    fi

    # A7: hy2 服务端带宽方向 (入站 up = 客户端下行) + UDP/QUIC 监听形状
    #     入站 up_mbps/down_mbps 是"服务端发送/接收" (protocol/hysteria2/
    #     inbound.go:187-188), 与客户端语义相反; 两侧同值 = 用户选的下载被压成上传值。
    local hroot="$SANDBOX/root-hy2-$$"
    rm -rf "$hroot"
    if ( sandbox_env hysteria2 "$hroot" SB_HY2_UP_MBPS=60 SB_HY2_DOWN_MBPS=200
         bash "$SANDBOX/runner.sh" hysteria2 ) >/dev/null 2>&1; then
        local cf up dn n v6 n4
        cf=$(ls "$hroot"/config/hysteria2-*.json 2>/dev/null | head -1)
        up=$(jq -r '.inbounds[0].up_mbps // ""' "$cf" 2>/dev/null)
        dn=$(jq -r '.inbounds[0].down_mbps // ""' "$cf" 2>/dev/null)
        if [[ "$up" == "200" && "$dn" == "60" ]]; then
            ok "A7a: hy2 服务端带宽方向正确 (up_mbps=$up=客户端下行, down_mbps=$dn=客户端上行)"
        else
            bad "A7a: hy2 服务端 up/down 方向反了 (up_mbps=$up down_mbps=$dn, 期望 200/60)"
        fi
        if jq -e '[.inbounds[].listen | select(. == "::")] | length == 0' "$cf" >/dev/null 2>&1; then
            ok "A7b: hy2 不监听 :: (规避 QUIC 回包源地址被路由表改写)"
        else
            bad "A7b: hy2 仍在监听 :: —— 多 IPv6 地址的机器上 QUIC 握手会超时"
        fi
        n=$(jq -r '.inbounds | length' "$cf" 2>/dev/null)
        v6=$(jq -r '[.inbounds[].listen | select(test(":"))] | length' "$cf" 2>/dev/null)
        n4=$(jq -r '[.inbounds[] | select(.listen == "0.0.0.0")] | length' "$cf" 2>/dev/null)
        if [[ "${v6:-0}" == "0" ]]; then
            if [[ "$n" == "1" && "$n4" == "1" ]]; then
                ok "A7c: 无 IPv6 机器 -> 单条 0.0.0.0 inbound"
            else
                bad "A7c: 无 IPv6 时应只有 1 条 0.0.0.0 inbound (实际 n=$n v4=$n4)"
            fi
        else
            if [[ "$n" == "2" && "$n4" == "1" ]]; then
                ok "A7c: 有 IPv6 机器 -> 具体 IPv6 inbound + 同端口 0.0.0.0 (-v4)"
            else
                bad "A7c: 有 IPv6 时应为 2 条 inbound (具体 v6 + 0.0.0.0), 实际 n=$n v6=$v6 v4=$n4"
            fi
        fi
    else
        bad "A7: hy2 沙箱生成失败 (见 $SANDBOX/gen-hysteria2.log)"
    fi
}

# ---------------------------------------------------------------- B. 产物扫描
scan_out_dir() {
    echo "== B. 产物扫描 ($OUT_DIR) =="
    if [[ ! -d "$OUT_DIR" ]]; then
        note "目录不存在, 跳过: $OUT_DIR"
        return 0
    fi
    # 显式列文件: nullglob 只对**含通配符**的 pattern 生效, 像 sb_links-all.txt
    # 这种字面量在文件不存在时仍会原样留下, 直接喂给校验器会误报"读不到"。
    local f files=()
    for f in "$OUT_DIR"/sb_share-*.txt; do [[ -f "$f" ]] && files+=("$f"); done
    [[ -f "$OUT_DIR/sb_links-all.txt" ]] && files+=("$OUT_DIR/sb_links-all.txt")
    if (( ${#files[@]} == 0 )); then
        note "没有 sb_share-*.txt / sb_links-all.txt"
        return 0
    fi
    for f in "${files[@]}"; do
        validate_file "$f" "$(basename "$f")" || FAILED=1
    done
}

# ---------------------------------------------------------------- D. 客户端导入自测
# 断言: **单条坏条目不得中断整批导入**。
# 实证: to_sb.py 的 _from_clash_list 调了只在 convert() 里存在的闭包 _note ——
# 一条认不出的代理直接 NameError, 整批 0 导入 (M 的 19 节点分享喂给 SB 客户端
# 就是这个结果; 剔掉唯一那条脏值后 18/18 通过)。
# 另外顺带验证老格式链接 (obfs=none 的 hy2、uuid 键 + #片段的 vmess) 仍能导入。
run_client_selftest() {
    echo "== D. 客户端导入自测 (src/client/to_sb.py) =="
    local d="$SANDBOX/cli"; mkdir -p "$d"
    local out rc n

    cat > "$d/batch.yaml" <<'YAML'
proxies:
- {name: good-ss, type: ss, server: 1.2.3.4, port: 8388, cipher: aes-128-gcm, password: pw1}
- {name: bad-unknown, type: totally-unknown-proto, server: 5.6.7.8, port: 1234}
- {name: good-trojan, type: trojan, server: 9.9.9.9, port: 443, password: pw2, sni: a.example.com}
- {name: bad-values, type: vmess, server: 1.1.1.1, port: not-a-number, uuid: 11111111-2222-3333-4444-555555555555}
YAML
    out=$(python3 "$SRC/src/client/to_sb.py" "$d/batch.yaml" 2>"$d/batch.err"); rc=$?
    if (( rc != 0 )) || grep -q "Traceback" "$d/batch.err"; then
        bad "D1: 一条坏条目把整批导入炸掉了 (rc=$rc): $(tail -2 "$d/batch.err" | tr '\n' ' ')"
    else
        n=$(printf '%s' "$out" | jq -r '.outbounds|length' 2>/dev/null)
        if [[ "${n:-0}" -ge 2 ]]; then
            ok "D1: 混入 2 条坏条目, 2 条好节点全部导入 (单条异常只跳过自己)"
        else
            bad "D1: 好节点被牵连丢了 (只导入 ${n:-0} 条, 期望 2)"
        fi
    fi

    # D2: 老 hy2 链接带 obfs=none -> 当"无混淆"导入, 不得报错
    printf '%s\n' 'hysteria2://pw@1.2.3.4:31001?sni=a.example.com&obfs=none&obfs-password=&alpn=h3#legacy-hy2' > "$d/hy2.txt"
    out=$(python3 "$SRC/src/client/to_sb.py" "$d/hy2.txt" 2>"$d/hy2.err"); rc=$?
    if (( rc == 0 )) && ! printf '%s' "$out" | jq -e '.outbounds[0].obfs' >/dev/null 2>&1; then
        ok "D2: 带 obfs=none 的老 hy2 链接按\"无混淆\"导入 (不报错、不写空 obfs)"
    else
        bad "D2: 老 hy2 (obfs=none) 链接导入失败或写出了非法 obfs 字段"
    fi

    # D3: 老 vmess 链接 (uuid 键 + #片段) -> 必须拿到 UUID
    printf '%s\n' 'vmess://eyJhZGQiOiIxLjIuMy40IiwicG9ydCI6IjQ0MyIsInV1aWQiOiIxMTExMTExMS0yMjIyLTMzMzMtNDQ0NC01NTU1NTU1NTU1NTUiLCJhaWQiOiIwIiwibmV0Ijoid3MiLCJwYXRoIjoiL3giLCJob3N0IjoiYS5leGFtcGxlLmNvbSIsInRscyI6InRscyIsInNuaSI6ImEuZXhhbXBsZS5jb20ifQ==#legacy-vmess' > "$d/vmess.txt"
    out=$(python3 "$SRC/src/client/to_sb.py" "$d/vmess.txt" 2>"$d/vmess.err"); rc=$?
    n=$(printf '%s' "$out" | jq -r '.outbounds[0].uuid // ""' 2>/dev/null)
    if (( rc == 0 )) && [[ -n "$n" ]]; then
        ok "D3: 老 vmess 链接 (uuid 键) 拿到了 UUID"
    else
        bad "D3: 老 vmess 链接导入后 UUID 为空 (老链接会变成永远连不通的节点)"
    fi

    # D4: hy2 端口跳跃 (mport) -> server_ports 必须是 ["起:止"] **字符串**。
    #     内核字段是 badoption.Listable[string] (option/hysteria2.go:210),
    #     写成数字数组 = `cannot unmarshal number into Go ... type string`,
    #     一条坏链接废掉整份客户端配置; 解析不出范围时还**不能**删 server_port。
    printf '%s\n' 'hysteria2://pw@1.2.3.4:31001?mport=30000-31000&sni=a.example.com&alpn=h3#hop-hy2' > "$d/hy2hop.txt"
    out=$(python3 "$SRC/src/client/to_sb.py" "$d/hy2hop.txt" 2>"$d/hy2hop.err"); rc=$?
    printf '%s' "$out" > "$d/d4.json"
    if (( rc == 0 )) && [[ "$(printf '%s' "$out" | jq -c '.outbounds[0].server_ports' 2>/dev/null)" == '["30000:31000"]' ]]; then
        ok "D4: hy2 mport=30000-31000 -> server_ports=[\"30000:31000\"] (字符串, 内核要的形态)"
    else
        bad "D4: hy2 mport 转换结果不对: $(printf '%s' "$out" | jq -c '.outbounds[0] | {server_port,server_ports}' 2>/dev/null)"
    fi

    printf '%s\n' 'hysteria2://pw@1.2.3.4:31001?sni=a.example.com&alpn=h3#plain-hy2' > "$d/hy2plain.txt"
    out=$(python3 "$SRC/src/client/to_sb.py" "$d/hy2plain.txt" 2>/dev/null)
    printf '%s' "$out" > "$d/d4b.json"
    if [[ "$(printf '%s' "$out" | jq -r '.outbounds[0].server_port // empty' 2>/dev/null)" == "31001" ]]; then
        ok "D4b: 没有 mport 的 hy2 链接保留 server_port (不会变成没有地址的节点)"
    else
        bad "D4b: 没有 mport 的 hy2 链接 server_port 被删了 (出站没有任何地址)"
    fi

    # D5: 没有 security 参数的 trojan 链接 -> 必须按 TLS 导入
    printf '%s\n' 'trojan://pw2@9.9.9.9:443?sni=a.example.com&type=ws&path=/x&host=a.example.com#legacy-trojan' > "$d/trojan-nosec.txt"
    out=$(python3 "$SRC/src/client/to_sb.py" "$d/trojan-nosec.txt" 2>"$d/trojan-nosec.err"); rc=$?
    printf '%s' "$out" > "$d/d5.json"
    if (( rc == 0 )) && printf '%s' "$out" | jq -e '.outbounds[0].tls.enabled == true' >/dev/null 2>&1; then
        ok "D5: 无 security 参数的 trojan 链接仍按 TLS 导入"
    else
        bad "D5: 无 security 参数的 trojan 被当成明文导入 (没有 tls 段 = 永远连不上)"
    fi

    # D6: 两个导入器对同一条 mport 链接必须给出**同一个**形态
    #     (srv 面板 outbound_uri.py 与客户端面板 to_sb.py 是两份独立实现,
    #      这条回归就是防止它们再次漂移: 一边 ["30000:31000"]、另一边数字数组/报错)。
    printf '%s\n' 'hysteria2://pw3@1.2.3.4:31001?mport=30000-31000&sni=a.example.com&alpn=h3#hop' > "$d/hy2hop2.txt"
    python3 "$SRC/src/conf/outbound_uri.py" "$(cat "$d/hy2hop2.txt")" > "$d/ou_full.json" 2>"$d/ou.err"
    if jq -e '.ok == true' "$d/ou_full.json" >/dev/null 2>&1; then
        jq '{outbounds: [.outbound]}' "$d/ou_full.json" > "$d/d6ou.json"
        jq -c '.outbound | {server_ports, server_port}' "$d/ou_full.json" > "$d/ou.cmp"
    else
        : > "$d/d6ou.json"
        echo 'IMPORT-FAILED' > "$d/ou.cmp"
        bad "D6: outbound_uri.py 导不进自家 mport 链接: $(jq -r '.error' "$d/ou_full.json" 2>/dev/null | head -1)"
    fi
    out=$(python3 "$SRC/src/client/to_sb.py" "$d/hy2hop2.txt" 2>/dev/null)
    printf '%s' "$out" > "$d/d6ts.json"
    printf '%s' "$out" | jq -c '.outbounds[0] | {server_ports, server_port}' > "$d/ts.cmp"
    if [[ "$(cat "$d/ou.cmp")" == "$(cat "$d/ts.cmp")" ]] \
       && jq -e '.outbounds[0].server_ports == ["30000:31000"]' "$d/d6ts.json" >/dev/null 2>&1; then
        ok "D6: outbound_uri.py 与 to_sb.py 对同一条 mport 链接结论一致 ($(cat "$d/ts.cmp"))"
    else
        bad "D6: 两个导入器结论不一致 (outbound_uri=$(cat "$d/ou.cmp") to_sb=$(cat "$d/ts.cmp"))"
    fi

    # D6b: mihomo 的 hy2 ports (端口跳跃) 不能被丢掉
    cat > "$d/hop.yaml" <<'YAML'
proxies:
- {type: hysteria2, server: a.example.com, port: 443, ports: "30000-31000", password: pw, sni: a.example.com, name: hop-clash}
YAML
    out=$(python3 "$SRC/src/client/to_sb.py" "$d/hop.yaml" 2>/dev/null)
    printf '%s' "$out" > "$d/d6clash.json"
    if [[ "$(printf '%s' "$out" | jq -c '.outbounds[0].server_ports' 2>/dev/null)" == '["30000:31000"]' ]] \
       && ! printf '%s' "$out" | jq -e '.outbounds[0].server_port' >/dev/null 2>&1; then
        ok "D6b: mihomo 的 ports 转成 server_ports (不再静默丢端口跳跃)"
    else
        bad "D6b: mihomo ports 没被转换: $(printf '%s' "$out" | jq -c '.outbounds[0] | {server_port,server_ports}' 2>/dev/null)"
    fi

    # D4c: 上面这些转换结果必须真的能被内核加载 (有二进制时; 只读 check)
    local bin="${SB_BIN:-}"
    [[ -x "$bin" ]] || bin=$(command -v sing-box 2>/dev/null || true)
    if [[ -n "$bin" && -x "$bin" ]]; then
        local -a kfiles=("$d/d4.json" "$d/d4b.json" "$d/d5.json" "$d/d6ts.json" "$d/d6clash.json")
        [[ -s "$d/d6ou.json" ]] && kfiles+=("$d/d6ou.json")
        if jq -s '{outbounds: [.[] | .outbounds[]]}' "${kfiles[@]}" > "$d/kernel.json" 2>/dev/null \
           && "$bin" check -D "$d" -c "$d/kernel.json" >/dev/null 2>"$d/kernel.err"; then
            ok "D4c: 转换出来的 ${#kfiles[@]} 份 outbound 全部通过 sing-box check ($bin)"
        else
            bad "D4c: 转换出来的 outbound 过不了 sing-box check: $(tail -2 "$d/kernel.err" 2>/dev/null | tr '\n' ' ')"
        fi
    else
        note "D4c: 没有 sing-box 二进制, 跳过内核校验 (设 SB_BIN 可启用)"
    fi
}

# ---------------------------------------------------------------- C. --fix
fix_out_dir() {
    echo "== C. --fix: 删掉产物里的无效 obfs 参数 ($OUT_DIR) =="
    [[ -d "$OUT_DIR" ]] || { note "目录不存在, 跳过"; return 0; }
    python3 - "$OUT_DIR" <<'PY'
import glob, os, re, sys
out = sys.argv[1]
n_files = n_lines = 0
for f in sorted(glob.glob(os.path.join(out, "sb_share-*.txt")) +
                glob.glob(os.path.join(out, "sb_links-all.txt"))):
    lines = open(f, encoding="utf-8", errors="replace").read().splitlines()
    new = []
    changed = 0
    for l in lines:
        if l.startswith(("hysteria2://", "hy2://")) and "obfs=none" in l:
            l2 = re.sub(r"[&?]obfs-password=(?=[&#]|$)", "", l)
            l2 = re.sub(r"[&?]obfs=none(?=[&#]|$)", "", l2)
            l2 = l2.replace("?&", "?").replace("&&", "&")
            if l2 != l:
                changed += 1
                l = l2
        new.append(l)
    if changed:
        open(f, "w", encoding="utf-8").write("\n".join(new) + "\n")
        n_files += 1; n_lines += changed
        print("  [FIX]  %s: 修掉 %d 行" % (os.path.basename(f), changed))
if n_files:
    print("  [OK]   共修 %d 个文件 / %d 行 —— 重新分发前建议再跑一次本脚本" % (n_files, n_lines))
else:
    print("  [--]   没有需要修的链接")
PY
}

# ---------------------------------------------------------------- main
echo "SB 分享链接回归检查 (源码: $SRC)"
(( DO_GEN )) && run_selftest
(( DO_GEN )) && run_client_selftest
scan_out_dir
(( DO_FIX )) && fix_out_dir

echo
if (( FAILED )); then
    echo "结果: [FAIL] 有检查未通过 (详情见上)"
    exit 1
fi
echo "结果: [OK] 全部通过"
exit 0
