#!/bin/bash
# ==============================================================
# hysteria2.sh — Hysteria2 节点模块
# 职责：添加/删除/列出 config/hysteria2-NN.json + out/ 客户端产物
# 真证书扫描（xary-core 证书清单）或自签（ECDSA P-256）+ SPKI pin 分享
# CLI: bash hysteria2.sh [add|list|delerkenen]   无参数=交互菜单
# ==============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)/lib.sh"

PROTO="hysteria2"
CERT_DIR="$SB_ROOT/cert"
random_domain() { reality_random_domain; }          # 自签证书目录（本模块所有）
# 自签伪装域名统一走 domains.sh (reality_random_domain)

# ---------- 证书工具（对齐 xary-core hysteria2.sh）----------
extract_cert_domain() {
    local crt="$1" dom=""
    if command -v openssl >/dev/null && [[ -f "$crt" ]]; then
        dom=$(openssl x509 -in "$crt" -noout -ext subjectAltName 2>/dev/null |
            grep -oE "DNS:[^,]+" | head -1 | cut -d: -f2 | tr -d '"' | tr '[:upper:]' '[:lower:]')
        [[ -z "$dom" ]] && dom=$(openssl x509 -in "$crt" -noout -subject 2>/dev/null |
            grep -oE "CN *= *[^,]+" | head -1 | sed 's/.*CN *= *//' | tr -d '"' | tr '[:upper:]' '[:lower:]')
    fi
    [[ -z "$dom" ]] && dom=$(basename "$crt" | sed -E 's/\.(crt|pem)$//; s/_cert$//; s/^cert-//')
    echo "$dom"
}

cert_not_expired() { [[ -f "$1" ]] && openssl x509 -in "$1" -noout -checkend 86400 >/dev/null 2>&1; }

find_key_for_cert() {
    local crt="$1" k
    k="${crt%.crt}.key";  [[ -f "$k" ]] && { echo "$k"; return; }
    k="${crt%.pem}.key";  [[ -f "$k" ]] && { echo "$k"; return; }
    k="${crt%_cert.pem}_key.pem"; [[ -f "$k" ]] && { echo "$k"; return; }
    echo "$(dirname "$crt")/server.key"
}

scan_certs() {
    FOUND_CERTS=()
    local d f k lbl dir dirs=() labels=()
    dirs=(/root/catmi/cloudflare/certs /root/catmi /etc/v2ray-agent/tls /root/.acme.sh /etc/nginx/certs /etc/nginx/ssl /home/web/certs)
    labels=(catmi-cloudflare catmi-root v2ray-agent acme nginx-certs nginx-ssl web-certs)
    local i
    for ((i=0; i<${#dirs[@]}; i++)); do
        d="${dirs[$i]}"
        [[ -d "$d" ]] || continue
        for f in "$d"/*.pem "$d"/*.crt; do
            [[ -f "$f" ]] || continue
            [[ "$f" == *key* ]] && continue
            case "$(basename "$f")" in ca.cer|fullchain.cer|*.issuer.cer|chain.cer|key.pem) continue ;; esac
            openssl x509 -in "$f" -noout -text 2>/dev/null | grep -q "CA:TRUE" && continue
            k=$(find_key_for_cert "$f")
            [[ -f "$k" ]] && cert_not_expired "$f" && FOUND_CERTS+=("$f|$k|${labels[$i]}")
        done
    done
}

generate_cert() {
    local dom
    # 非交互只给 SB_ARG_DOMAIN 时也直接采用, 不再问
    if ! dom=$(sb_arg DOMAIN); then dom=$(safe_read "自签伪装域名" "$(random_domain)"); fi
    [[ -z "$dom" || "$dom" == " " ]] && dom=$(random_domain)
    CERT_FILE="$CERT_DIR/cert-$dom.crt"
    KEY_FILE="$CERT_DIR/key-$dom.key"
    mkdir -p "$CERT_DIR"
    if [[ -f "$CERT_FILE" && -f "$KEY_FILE" ]]; then
        print_ok "复用自签证书: $dom"
        CERT_DOMAIN="$dom"; CERT_TRUSTED=false
        return 0
    fi
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 \
        -pkeyopt ec_param_enc:named_curve -nodes \
        -keyout "$KEY_FILE" -out "$CERT_FILE" -days 3650 \
        -subj "/CN=$dom" -addext "subjectAltName=DNS:$dom" >/dev/null 2>&1
    if [[ -f "$CERT_FILE" ]]; then CERT_DOMAIN="$dom"; CERT_TRUSTED=false; print_ok "自签证书已生成: $dom"; return 0; fi
    print_error "自签失败"; return 1
}

ask_cert() {
    local c f k
    # ---- 非交互层 (SB_ARG_CERT) ----
    # kctl.sh server node create 用: 有值就直接定证书方案, 不打印菜单也不读 stdin;
    # 未设置时下面的交互路径逐字不变。hysteria2 **没有 Reality** 可选, 只有:
    #   self -> 自签 (SB_ARG_DOMAIN 可指定 CN, 否则随机域名, 客户端用 pin 校验)
    #   real -> 复用已有真证书 (SB_ARG_CERT_FILE / SB_ARG_KEY_FILE 必填)
    if sb_arg CERT >/dev/null; then
        case "$(sb_arg CERT)" in
            self) c=3 ;;
            real) c=2 ;;
            # 本协议没有 Reality 可选(内核有 reality 字段也不算"能建"), 明确拒绝而不是降级
            *) print_error "SB_ARG_CERT 非法: $(sb_arg CERT) (本协议只支持 self|real)"; return 1 ;;
        esac
    else
        echo "证书方案：" >&2
        echo "  1) 扫描本机已有证书 (CA可信)" >&2
        echo "  2) 手动输入路径" >&2
        echo "  3) 生成自签证书 (无需域名, 用 pin 校验)" >&2
        # 预置方案点名要真证书时, 默认值落到 2 (手动输入路径)
        local hdef=3 hhint=""
        case "${SB_PRESET_CERT:-}" in
            真证书|real) hdef=2; hhint=" (预置方案指定真证书, 请填 crt/key 路径)" ;;
            selfsign)    hhint=" (预置方案指定自签)" ;;
        esac
        [[ -n "$hhint" ]] && echo -e "    ${MAGENTA}${hhint}${RESET}" >&2
        read -r -p "  选择 (默认 ${hdef}): " c
        c=$(clean_input "$c"); [[ -z "$c" ]] && c=$hdef
        sb_batch_tls_override 2 c
    fi
    # 非交互真证书 (SB_ARG_CERT=real): 直接用调用方给的一对文件, 不问也不扫。
    if [[ "$c" == "2" ]] && sb_arg CERT_FILE >/dev/null; then
        local _cf _kf _cd
        _cf=$(sb_arg CERT_FILE); _kf=$(sb_arg KEY_FILE || true)
        [[ -f "$_cf" && -f "$_kf" ]] || {
            print_error "SB_ARG_CERT=real 需要 SB_ARG_CERT_FILE / SB_ARG_KEY_FILE 指向已存在的文件"; return 1; }
        cert_not_expired "$_cf" || { print_error "证书已过期或无法读取: $_cf"; return 1; }
        CERT_FILE="$_cf"; KEY_FILE="$_kf"; CERT_TRUSTED=true
        _cd=$(sb_arg DOMAIN || true)
        [[ -n "$_cd" ]] || _cd=$(extract_cert_domain "$_cf")
        CERT_DOMAIN="$_cd"; return 0
    fi
    case "$c" in
        2)
            # 批量用 batch 入口选好的证书; 交互模式列出本机证书让你选
            [[ -n "${SB_BATCH:-}" ]] && { sb_apply_batch_cert; return $?; }
            pick_trusted_cert_verbose
            ;;
    esac
    if [[ "$c" == "1" ]]; then
        scan_certs
        if ((${#FOUND_CERTS[@]} > 0)); then
            local i=1 pair
            for pair in "${FOUND_CERTS[@]}"; do
                f="${pair%%|*}"; k="${pair#*|}"; k="${k%%|*}"
                echo "  $i) $(extract_cert_domain "$f")" >&2
                ((i++))
            done
            read -r -p "  选择 (默认 1): " pick
            pick=$(clean_input "$pick"); [[ -z "$pick" ]] && pick=1
            pair="${FOUND_CERTS[$((pick-1))]}"
            CERT_FILE="${pair%%|*}"; KEY_FILE="${pair#*|}"; KEY_FILE="${KEY_FILE%%|*}"
            CERT_DOMAIN=$(extract_cert_domain "$CERT_FILE"); CERT_TRUSTED=true
            print_ok "使用证书: $CERT_DOMAIN (crt=$CERT_FILE key=$KEY_FILE)"
            return 0
        fi
        print_warn "未扫描到可用证书，改用自签"
    fi
    generate_cert
}


# ---------- add ----------
add_config() {
    print_title "新增 Hysteria2 节点 ($PROTO-NN.json)"
    local server_ip listen_ip listen_port idx
    server_ip=$(ask_server_addr)
    # 节点名前缀: 紧跟地址选择问一次, 全部协议统一入口
    sb_ask_server_name_hook
    listen_ip=$(ask_listen_addr)
    listen_port=$(safe_read_port)
    # 端口跳跃: 交互问, 批量读 SB_BATCH_HOP (空=不开)。
    # 之前这两问 (跳跃 + obfs) 只在交互路径存在, 批量生成 (stdin 是 /dev/null)
    # 永远拿到空值 -> 等于恒定关闭, 用户在批量里根本选不到。
    local yn hop="" _hop_ni=0
    # ---- 非交互层 (SB_ARG_HOP) ----
    # 格式 `起-止`（与分享链接 mport 相同；客户端产物里再转成 `起:止`）。
    # 与批量入口 SB_BATCH_HOP 并存，但 SB_ARG_* 优先（机器接口是显式调用方）。
    if sb_arg HOP >/dev/null; then
        _hop_ni=1
        hop=$(clean_input "$(sb_arg HOP)")
        case "$hop" in
            ""|none|off|0) hop=""; yn=n ;;
            *) yn=y ;;
        esac
    elif [[ -n "${SB_BATCH:-}" ]]; then
        hop="${SB_BATCH_HOP:-}"
        [[ -n "$hop" ]] && yn=y || yn=n
    else
        read -r -p "是否开启 UDP 端口跳跃? [y/N]: " yn
    fi
    if [[ "$(clean_input "${yn:-}")" =~ ^[yY] ]]; then
        # 批量下 SB_BATCH_HOP 已经在上面赋过值, 这里不能再走 safe_read ——
        # SB_BATCH 模式下 safe_read 直接返回默认值且不消费输入, 会把用户
        # 选的跳跃范围覆盖成 30000-31000。
        if (( _hop_ni )); then
            hop=$(clean_input "$hop")
            [[ -n "$hop" ]] || hop="30000-31000"
        elif [[ -n "${SB_BATCH:-}" ]]; then
            hop=$(clean_input "$hop")
            [[ -z "$hop" ]] && hop="30000-31000"
        else
            hop=$(clean_input "$(safe_read "跳跃范围 (如 30000-31000)" "30000-31000")")
        fi
        if [[ ! "$hop" =~ ^[0-9]+-[0-9]+$ ]]; then
            if (( _hop_ni )); then
                print_error "SB_ARG_HOP 非法: $hop（格式 起-止，如 30000-31000）"; return 1
            fi
            print_warn "范围格式错误，未开启跳跃"; hop=""
        else
            local s="${hop%-*}" e="${hop#*-}"
            if (( 10#$s < 1 || 10#$e > 65535 || 10#$s > 10#$e )); then
                if (( _hop_ni )); then
                    print_error "SB_ARG_HOP 非法: $hop（起止端口须在 1-65535 且 起<=止）"; return 1
                fi
                print_warn "范围非法（起止端口须在 1-65535 且 起<=止），未开启跳跃"; hop=""
            else
                # 端口跳跃依赖 iptables；缺了直接失败（交互/机器接口一致），
                # 不再产出一个"客户端在跳、服务端没规则"的假成功节点。
                if ! command -v iptables >/dev/null 2>&1; then
                    print_error "端口跳跃需要 iptables，本机未找到"; return 1
                fi
                # 建节点前先清掉**同跳跃范围的旧 DNAT 规则**。
                # 否则每建一个节点就多一条指向不同 --to-ports 的规则, 而它们匹配
                # 的是同一个 dport 范围 —— 客户端往跳跃端口发包时 netfilter 取第一
                # 条匹配的规则改道, 包被送到**上一个**节点的真实端口。表现是: 配置
                # 全对、服务端在监听、日志里一条连接都没有, 只有开了跳跃的 HY2
                # 100% 连不通 (实测踩过: 连开 4 个节点后其他节点都正常)。
                while iptables -t nat -C PREROUTING -p udp --dport "$s:$e" -j REDIRECT 2>/dev/null; do
                    local _l1
                    _l1=$(iptables -t nat -S PREROUTING 2>/dev/null | grep -- "--dport $s:$e -j REDIRECT" | head -1 | sed 's/^-A //')
                    [[ -z "$_l1" ]] && break
                    iptables -t nat -D $_l1 2>/dev/null || break
                done
                while iptables -t nat -C OUTPUT -p udp --dport "$s:$e" -j REDIRECT 2>/dev/null; do
                    local _l2
                    _l2=$(iptables -t nat -S OUTPUT 2>/dev/null | grep -- "--dport $s:$e -j REDIRECT" | head -1 | sed 's/^-A //')
                    [[ -z "$_l2" ]] && break
                    iptables -t nat -D $_l2 2>/dev/null || break
                done
                # 吸附到 DNAT。旧写法把这一整段包在 `! iptables -C INPUT ...`
                # 里面 —— 只要 INPUT 已放行就跳过 PREROUTING 规则，属于假成功；
                # 这里独立判断 NAT 表本身。
                if iptables -t nat -C PREROUTING -p udp --dport "$s:$e" -j REDIRECT --to-ports "$listen_port" 2>/dev/null; then
                    print_warn "范围已存在规则"
                else
                    iptables -t nat -A PREROUTING -p udp --dport "$s:$e" -j REDIRECT --to-ports "$listen_port"
                    iptables -C OUTPUT -p udp --dport "$s:$e" -j REDIRECT --to-ports "$listen_port" 2>/dev/null || \
                        iptables -t nat -A OUTPUT -p udp --dport "$s:$e" -j REDIRECT --to-ports "$listen_port" 2>/dev/null
                    print_ok "端口跳跃 DNAT 已添加: $hop -> $listen_port"
                fi
                # 防火墙放行整个跳跃范围。ufw 开着 INPUT DROP 时, DNAT 规则
                # 装上了但端口没放行 = 客户端照样连不上 —— 实测踩过: 规则齐全、
                # 服务端监听正常, 客户端就是 timeout, 因为 ufw 把包丢了。
                # 这里只**增加**跳跃范围的放行规则, 不动其他规则。
                if command -v ufw >/dev/null 2>&1 && [[ "$(ufw status 2>/dev/null | head -1)" == "Status: active" ]]; then
                    # ufw 支持 "起始:终止" 一条规则覆盖整个范围
                    ufw allow "$s:$e/udp" >/dev/null 2>&1 \
                        && print_ok "防火墙已放行 UDP $s:$e" \
                        || print_warn "防火墙放行失败 ($s:$e), 需手动: ufw allow $s:$e/udp"
                else
                    print_info "ufw 未启用, 无需放行跳跃端口"
                fi
                if (( _hop_ni )) && ! iptables -t nat -C PREROUTING -p udp --dport "$s:$e" -j REDIRECT --to-ports "$listen_port" 2>/dev/null; then
                    print_error "SB_ARG_HOP 的 DNAT 规则未能生效（检查 root/iptables 权限）"; return 1
                fi
            fi
        fi
    fi

    sb_ask_preset hysteria2 "推荐配置"
    ask_cert || return 1

    # ECH (可选): 这三个协议没有 Reality 可选, 内核 ECH 是它们唯一的
    # SNI 隐藏手段。默认关闭; 开启后仅 sing-box 客户端可用 (需内联
    # ECHConfigList, mihomo/Clash 不支持) —— 实测 anytls/hysteria2/tuic
    # 端到端 3/3, 服务端无 "server rejected ECH"。
    # 这三个协议只走直连, 没有 CDN 在中间终结 TLS, 所以固定 direct。
    sb_ask_ech "$CERT_DOMAIN" direct || return 1
    local password="" mask="none"
    local oyn obfs_pw_given=""
    # ---- 非交互层 (SB_ARG_OBFS_PASSWORD) ----
    # 用户想固定密码时给这个；不给但开了混淆 = 内核随机生成 24 位 hex（原行为）。
    # 只收 URL 安全字符：密码会原样写进 JSON 与分享链接的 query，含 &/#/" 会
    # 破坏链接或配置。字符集收窄是有意的，宁可拒绝也不生成坏产物。
    if obfs_pw_given=$(sb_arg OBFS_PASSWORD); then
        obfs_pw_given=$(clean_input "$obfs_pw_given")
        [[ -n "$obfs_pw_given" ]] || { print_error "SB_ARG_OBFS_PASSWORD 为空"; return 1; }
        [[ "$obfs_pw_given" =~ ^[A-Za-z0-9._~-]{1,128}$ ]] || {
            print_error "SB_ARG_OBFS_PASSWORD 只允许 URL 安全字符 A-Za-z0-9._~-（1-128 字符）"; return 1; }
    fi
    # ---- 非交互层 (SB_ARG_OBFS) ----
    # 有值就直接定, 不打印菜单也不读 stdin; 未设置时下面的交互路径逐字不变。
    if [[ -n "$obfs_pw_given" ]]; then
        # 密码就是"要开混淆"的意图；显式给 OBFS=0 是冲突，直接拒而不是静默丢密码。
        if sb_arg OBFS >/dev/null; then
            case "$(sb_arg OBFS)" in
                0|off|false|no) print_error "SB_ARG_OBFS_PASSWORD 与 SB_ARG_OBFS=0 冲突"; return 1 ;;
                1|on|true|yes) ;;
                *) print_error "SB_ARG_OBFS 非法: $(sb_arg OBFS) (布尔: 1/0)"; return 1 ;;
            esac
        fi
        oyn=y
    elif sb_arg OBFS >/dev/null; then
        case "$(sb_arg OBFS)" in
            1|on|true|yes) oyn=y ;;
            0|off|false|no) oyn=n ;;
            *) print_error "SB_ARG_OBFS 非法: $(sb_arg OBFS) (布尔: 1/0)"; return 1 ;;
        esac
    elif [[ -n "${SB_BATCH:-}" ]]; then
        oyn=$(clean_input "${SB_BATCH_OBFS:-}")
        [[ -n "$oyn" ]] && oyn=y || oyn=n
    else
        read -r -p "是否启用 obfs 混淆? [y/N]: " oyn
    fi
    if [[ "$(clean_input "${oyn:-}")" =~ ^[yY] ]]; then
        if [[ -n "$obfs_pw_given" ]]; then
            mask="$obfs_pw_given"
            print_ok "obfs password: (调用方已指定，不回显)"
        else
            mask=$(openssl rand -hex 12)
            print_ok "obfs password: $mask"
        fi
    fi

    # ---- masquerade (可选伪装站) ----
    # 内核 1.14 的 masquerade 是**扁平对象**（实测 check 过的形状）:
    #   proxy : {"type":"proxy","url":"https://...","rewrite_host":true}
    #   file  : {"type":"file","directory":"/path"}
    #   string: {"type":"string","content":"...","status_code":200}
    # 只在非交互层暴露（SB_ARG_MASQUERADE_*），不新增终端提问，避免打乱既有问答顺序。
    local masq_type="" masq_url="" masq_dir="" masq_content="" masq_status="200"
    if sb_arg MASQUERADE_TYPE >/dev/null; then
        masq_type=$(clean_input "$(sb_arg MASQUERADE_TYPE)")
        case "$masq_type" in
            ""|off|none|0) masq_type="" ;;
            proxy|file|string) ;;
            *) print_error "SB_ARG_MASQUERADE_TYPE 非法: $masq_type (off|proxy|file|string)"; return 1 ;;
        esac
    fi
    sb_arg MASQUERADE_URL     >/dev/null && masq_url=$(clean_input "$(sb_arg MASQUERADE_URL)")
    sb_arg MASQUERADE_DIR     >/dev/null && masq_dir=$(clean_input "$(sb_arg MASQUERADE_DIR)")
    sb_arg MASQUERADE_CONTENT >/dev/null && masq_content=$(clean_input "$(sb_arg MASQUERADE_CONTENT)")
    sb_arg MASQUERADE_STATUS  >/dev/null && masq_status=$(clean_input "$(sb_arg MASQUERADE_STATUS)")
    if [[ -z "$masq_type" ]]; then
        if [[ -n "$masq_url" ]]; then
            masq_type=proxy
        elif [[ -n "$masq_dir" ]]; then
            masq_type=file
        elif [[ -n "$masq_content" || "$masq_status" != "200" ]]; then
            masq_type=string
        fi
    fi
    case "$masq_type" in
        proxy)
            [[ -n "$masq_url" ]] || { print_error "masquerade_type=proxy 需要 masquerade_url"; return 1; }
            [[ "$masq_url" =~ ^https?://[^[:space:]\"\\]+$ ]] || {
                print_error "SB_ARG_MASQUERADE_URL 只接受 http(s) URL"; return 1; }
            [[ -z "$masq_dir$masq_content" ]] || {
                print_error "masquerade_type=proxy 不能同时给 file/string 字段"; return 1; }
            ;;
        file)
            [[ -n "$masq_dir" ]] || { print_error "masquerade_type=file 需要 masquerade_dir"; return 1; }
            [[ -d "$masq_dir" ]] || { print_error "SB_ARG_MASQUERADE_DIR 不是目录: $masq_dir"; return 1; }
            [[ -z "$masq_url$masq_content" ]] || {
                print_error "masquerade_type=file 不能同时给 proxy/string 字段"; return 1; }
            ;;
        string)
            [[ -n "$masq_content" ]] || { print_error "masquerade_type=string 需要 masquerade_content"; return 1; }
            [[ "$masq_status" =~ ^[0-9]+$ ]] || { print_error "SB_ARG_MASQUERADE_STATUS 必须是整数"; return 1; }
            (( 10#$masq_status >= 100 && 10#$masq_status <= 599 )) || {
                print_error "SB_ARG_MASQUERADE_STATUS 范围 100-599: $masq_status"; return 1; }
            masq_status="$((10#$masq_status))"
            [[ -z "$masq_url$masq_dir" ]] || {
                print_error "masquerade_type=string 不能同时给 proxy/file 字段"; return 1; }
            ;;
        "")
            if [[ -n "$masq_url$masq_dir$masq_content" || "$masq_status" != "200" ]]; then
                print_error "masquerade_type=off 但给了 masquerade 子字段"; return 1
            fi
            ;;
    esac
    local auth; auth=$(openssl rand -hex 16)

    # ---- 带宽提示 (Mbps): 默认 60 / 200 (用户偏好: 上行 60, 下行 150~200) ----
    #
    # 这两个字段**不是限速**, 是给内核的链路速率提示; 内核字段名 up_mbps /
    # down_mbps (mihomo 那边是裸数字 up / down, 由 to_mihomo.py 转换)。
    # 值取环境变量 (批量/非交互) 或交互输入, 都只在**显式给出**时才生效 ——
    # 回车即用默认, 不会覆盖用户已经设好的偏好。
    local hy2_up="${SB_HY2_UP_MBPS:-60}" hy2_dn="${SB_HY2_DOWN_MBPS:-200}"
    [[ "$hy2_up" =~ ^[0-9]+$ && "$hy2_up" -gt 0 ]] || hy2_up=60
    [[ "$hy2_dn" =~ ^[0-9]+$ && "$hy2_dn" -gt 0 ]] || hy2_dn=200
    # ---- 非交互层 (SB_ARG_UP_MBPS / SB_ARG_DOWN_MBPS) ----
    # 单位 Mbps, 正整数; 非法值直接拒(内核会静默接受 0/负数并按默认处理 -> 假成功)。
    local _au _ad
    if _au=$(sb_arg UP_MBPS); then
        [[ "$_au" =~ ^[0-9]+$ && "$_au" -gt 0 ]] || { print_error "SB_ARG_UP_MBPS 非法: $_au (正整数 Mbps)"; return 1; }
        hy2_up="$_au"
    fi
    if _ad=$(sb_arg DOWN_MBPS); then
        [[ "$_ad" =~ ^[0-9]+$ && "$_ad" -gt 0 ]] || { print_error "SB_ARG_DOWN_MBPS 非法: $_ad (正整数 Mbps)"; return 1; }
        hy2_dn="$_ad"
    fi
    if [[ -n "${SB_ARG_UP_MBPS:-}${SB_ARG_DOWN_MBPS:-}" ]]; then
        print_info "HY2 带宽(非交互): up=${hy2_up} / down=${hy2_dn} Mbps"
    elif [[ -z "${SB_BATCH:-}" ]]; then
        local _u _d
        _u=$(clean_input "$(safe_read "上行 Mbps (仅速率提示, 不是限速)" "$hy2_up")")
        _d=$(clean_input "$(safe_read "下行 Mbps" "$hy2_dn")")
        [[ "$_u" =~ ^[0-9]+$ && "$_u" -gt 0 ]] && hy2_up="$_u"
        [[ "$_d" =~ ^[0-9]+$ && "$_d" -gt 0 ]] && hy2_dn="$_d"
    else
        print_info "HY2 带宽: up=${hy2_up} / down=${hy2_dn} Mbps (SB_HY2_UP_MBPS / SB_HY2_DOWN_MBPS 可改)"
    fi

    # 端口跳跃的客户端侧字段: 开了跳跃就要让客户端知道往哪个范围发, 否则
    # 客户端一直打真实端口, 服务端 iptables 的 DNAT 规则形同虚设。
    # sing-box hysteria2 出站用 server_ports (数组, "起:止"), mihomo 用 ports。
    local hop_field=""
    if [[ -n "$hop" && "$hop" =~ ^[0-9]+-[0-9]+$ ]]; then
        # 内核要 "起:止", 不是 "起-止" —— 写成后者直接
        # "initialize outbound[0]: bad port range" (实测)。
        # 用户输入和分享链接的 mport 都用 "起-止", 这里转换一下。
        # 跳跃间隔也写进去。参考 fscarmen/sing-box 的做法: 只给 server_ports
        # 而不给间隔时, sing-box 用内核默认值; 显式给 30s/60s 与分享链接的
        # mport&hop_interval=30s 保持一致, 也让两端行为可预期。
        hop_field=", \"server_ports\": [\"${hop%-*}:${hop#*-}\"], \"hop_interval\": \"30s\", \"hop_interval_max\": \"60s\""
    fi

    local idx file tag json
    idx=$(get_next_index "$PROTO")
    file="$SB_CONFIG_DIR/$PROTO-$idx.json"
    # 名称要在 ECH 定了之后再算 (见 sb_resolve_tag)
    SB_TAG_FORM="tls"; sb_resolve_tag tls
    tag=$(sb_tag_prefixed "${PROTO}${idx}$(tag_form_suffix tls "$SB_TAG_EXTRA")")   # 名字体现方案

    local cert_paths_line
    cert_paths_line="\"certificate_path\": \"$CERT_FILE\", \"key_path\": \"$KEY_FILE\""
    # 内核 ECH: 我们自己终结 TLS, 解密 inner ClientHello 靠的就是这把私钥
    local ech_srv; ech_srv=$(sb_ech_json_server)
    local ech_sep=""; [[ -n "$ech_srv" ]] && ech_sep=", $ech_srv"

    local json
    # ---- 服务端 up_mbps / down_mbps 的方向 ----
    # 这两个键在**入站**上是"服务端发送 / 服务端接收", 不是"客户端上行/下行":
    #   protocol/hysteria2/inbound.go:187-188
    #     SendBPS:    options.UpMbps   -> 服务端发出 = **客户端下载**
    #     ReceiveBPS: options.DownMbps -> 服务端接收 = **客户端上传**
    # 所以两侧写同一对数字时, 用户选的"下行 200"实际被服务端发送速率 60 卡死。
    # 本仓库 mux 的 brutal 早就踩过同一个坑并做对了 (lib.sh 的 sb_mux_json_server
    # 注释: "服务端的 up/down 要与客户端对调"), 这里与它保持一致:
    #   服务端 up_mbps   = 客户端 down (用户选的下行)
    #   服务端 down_mbps = 客户端 up   (用户选的上行)
    # 客户端产物不动 —— 客户端仍然声明用户选的那两个数字 (protocol/hysteria2/
    # outbound.go:144-145 的方向才是"客户端发送=up / 客户端接收=down")。
    json=$(cat <<EOF
{
  "inbounds": [
    {
      "type": "hysteria2",
      "tag": "$tag",
      "listen": "$listen_ip",
      "listen_port": $listen_port,
      "users": [ { "name": "user", "password": "$auth" } ],
      "up_mbps": $hy2_dn,
      "down_mbps": $hy2_up,
      "obfs": { "type": "salamander", "password": "$mask" },
      "tls": { "enabled": true, "alpn": ["h3"], $cert_paths_line$ech_sep }
    }
  ]
}
EOF
)
    # mask="none" 时去掉 obfs 一行与逗号
    if [[ "$mask" == "none" ]]; then
        json=$(echo "$json" | jq 'del(.inbounds[0].obfs)')
    fi
    # masquerade: 用 jq 构造，内容里的引号/换行由 jq 转义（不拼字符串）。
    case "$masq_type" in
        proxy)
            json=$(echo "$json" | jq --arg u "$masq_url" \
                '.inbounds[0].masquerade = {type:"proxy", url:$u, rewrite_host:true}') ;;
        file)
            json=$(echo "$json" | jq --arg d "$masq_dir" \
                '.inbounds[0].masquerade = {type:"file", directory:$d}') ;;
        string)
            json=$(echo "$json" | jq --arg c "$masq_content" --argjson st "$masq_status" \
                '.inbounds[0].masquerade = {type:"string", content:$c, status_code:$st}') ;;
    esac
    # hysteria2 是 QUIC/UDP 协议: 监听 "::" 时回包源地址由路由表决定, 多 IPv6
    # 地址的机器上握手必超时 (TCP 不受影响)。按 sb_quic_listen_plan 展开成
    # "具体 IPv6 inbound" + 同端口 "0.0.0.0 inbound(-v4)" —— 线上 hysteria2-01.json
    # 就是这个形状 (SB-09); 没有可用 IPv6 的机器仍是单条 0.0.0.0。
    json=$(sb_quic_expand_inbounds "$json" "$listen_ip" "$tag" "${server_ip:-}")

    backup_config config
    write_config "$file" "$json" || return 1
    if ! sb_check; then
        rm -f "$file"
        print_error "已删除非法配置文件（现网未受影响，请检查错误信息）"
        return 1
    fi
    sb_reload || print_warn "请确认服务状态"

    # ---- 客户端产物 ----
    local pin="" pin_q=""
    local pin="" pin_field=""
    # 真证书 (CERT_TRUSTED=true) 时 pin 是空的, 而 pin_field 也必须**整个省略**:
    # 写成 "certificate_public_key_sha256": "" 会让 sing-box 拿一个空 pin 去比对,
    # 报 "unrecognized remote public key" —— 真证书节点直接连不上。
    if [[ "$CERT_TRUSTED" == "false" ]]; then
        pin=$(cert_spki_pin_base64 "$CERT_FILE")
        pin_field=",
        \"certificate_public_key_sha256\": \"$pin\""
    fi
    # obfs 参数**只在真正启用混淆时**写进链接。
    #
    # 旧写法无条件吐 `&obfs=none&obfs-password=`，是一条会连累**整条订阅**的
    # 脏参数：mihomo 解析到 obfs 非空却拿不到密码，直接
    #   `initial proxy provider t error: proxy 0 error: missing obfs password`
    # 并把 provider 判成 **0 节点** —— 同一订阅里其它 8 条好好的链接一起消失
    # （跨内核 E2E 实测，M / SB 两家同现象；这是生态共有问题，X 侧已先修）。
    # 不写 obfs 就是"无混淆"，这是所有客户端的默认语义，也是唯一安全的写法。
    local obfs_q=""
    [[ -n "$mask" && "$mask" != "none" ]] && obfs_q="&obfs=salamander&obfs-password=$mask"
    local link="hysteria2://$auth@$server_ip:$listen_port?${hop:+mport=$hop&}sni=$CERT_DOMAIN${obfs_q}&alpn=h3"
    [[ "$CERT_TRUSTED" == "false" ]] && link="$link&pinSHA256=$pin"
    link="$link$(sb_ech_link_params)#$(sb_tag_display "$tag")"
    # 简化: 对标准客户端, 自签统一用 insecure=1 提示, 或者 pin=hex (v2rayN 等)
    # 客户端 ech 片段 (内联完整 ECHCONFIGS PEM; 只有 sing-box 客户端认)。
    # 必须在本 heredoc **之前**算好 —— heredoc 展开时变量若还没赋值就是空的。
    local ech_cli; ech_cli=$(sb_ech_json_client)
    local ech_cli_field=""; [[ -n "$ech_cli" ]] && ech_cli_field=", $ech_cli"

    cat > "$SB_OUT_DIR/sb_client-$tag.json" <<EOF
{
  "outbounds": [
    {
      "type": "hysteria2",
      "tag": "$tag",
      "server": "$server_ip",
      "server_port": $listen_port${hop_field},
      "password": "$auth",
      "up_mbps": $hy2_up,
      "down_mbps": $hy2_dn,
      "obfs": { "type": "salamander", "password": "$mask" },
      "tls": {
        "enabled": true,
        "server_name": "$CERT_DOMAIN",
        "alpn": ["h3"]$pin_field$ech_cli_field
      }
    }
  ]
}
EOF

    [[ "$mask" == "none" ]] && { jq 'del(.outbounds[0].obfs)' "$SB_OUT_DIR/sb_client-$tag.json" > /tmp/hyc.$$ && mv /tmp/hyc.$$ "$SB_OUT_DIR/sb_client-$tag.json" ; }
    mkdir -p "$SB_OUT_DIR"
    echo "{\"tag\":\"$tag\",\"port\":$listen_port,\"hop\":\"$hop\",\"cert\":\"$CERT_FILE\",\"cert_trusted\":$CERT_TRUSTED,\"auth\":\"$auth\",\"mask\":\"$mask\"}" | jq . > "$SB_OUT_DIR/sb_meta-$tag.json"
    echo "$link" > "$SB_OUT_DIR/sb_share-$tag.txt"
    grep -vF "$link" "$SB_OUT_DIR/sb_links-all.txt" 2>/dev/null > /tmp/l.$$ && mv /tmp/l.$$ "$SB_OUT_DIR/sb_links-all.txt"
    echo "$link" >> "$SB_OUT_DIR/sb_links-all.txt"
    echo "$link" >&2
    open_port "$listen_port"
    print_ok "Hysteria2 节点添加完成: $file"
    # 重建聚合: 新节点不在 sb_client-all.json 里的话, 分享链接
    # (菜单3 / all-share URL) 下发的还是旧节点列表。
    declare -F sb_regen_aggregate >/dev/null 2>&1 && sb_regen_aggregate
    gen_mihomo_yaml "$tag"
}

# ---------- list / del ----------
list_configs() {
    print_title "$PROTO 配置列表"
    for f in "$SB_CONFIG_DIR"/$PROTO-*.json; do
        [[ -f "$f" ]] || continue
        local idx tag port auth cert
        idx=$(basename "$f" .json | cut -d'-' -f2); tag="${PROTO}${idx}"
        port=$(jq -r '.inbounds[0].listen_port' "$f")
        auth=$(jq -r '.inbounds[0].users[0].password' "$f")
        printf "%s) 端口:%s  auth:%s\n" "$idx" "$port" "$auth" >&2
    done
}

# 非交互删除 (kctl.sh server node remove --name 走这条)。
# 清理逻辑全部在 lib.sh 的 sb_delete_node_by_tag 里 —— 交互菜单与非交互共用
# 同一份, 不复制第二遍(复制必然分叉, 少删一样东西就留下幽灵节点)。
# 返回: 0 已删 / 4 tag 不存在 (幂等, 第二次删 = 4)。
delete_by_tag() {
    local tag="${1:-}" hop="" f
    # 端口跳跃的 DNAT 规则必须在产物被删**之前**撤销 —— hop 范围只记在 sb_meta 里。
    # (tag 可能带形态后缀, 所以按前缀通配找那一份 meta; 否则交互路径永远撤销不掉规则)
    for f in "$SB_OUT_DIR"/sb_meta-"$tag"*.json; do
        [[ -f "$f" ]] || continue
        hop=$(jq -r '.hop // empty' "$f" 2>/dev/null)
        [[ -n "$hop" ]] && break
    done
    if [[ -n "$hop" && "$hop" =~ ^[0-9]+-[0-9]+$ ]]; then
        local s="${hop%-*}" e="${hop#*-}" _p
        _p=$(jq -r '.port // empty' "$f" 2>/dev/null)
        iptables -t nat -D PREROUTING -p udp --dport "$s:$e" -j REDIRECT --to-ports "$_p" 2>/dev/null || true
        iptables -t nat -D OUTPUT -p udp --dport "$s:$e" -j REDIRECT --to-ports "$_p" 2>/dev/null || true
        echo "端口跳跃 DNAT 已撤销: $hop" >&2
    fi
    sb_delete_node_by_tag "${1:-}"
}

delete_config() {
    list_configs
    read -r -p "输入要删除的编号: " num
    num=$(clean_input "$num")
    [[ "$num" =~ ^[0-9]+$ ]] || { print_error "编号必须数字"; return 1; }
    read -r -p "确认删除编号 $num ($PROTO) 的节点? [y/N]: " dconfirm
    [[ "$(clean_input "$dconfirm")" =~ ^[yY] ]] || { print_warn "已取消"; return 0; }
    local idx file tag hop port
    idx=$(printf "%02d" "$num")
    file="$SB_CONFIG_DIR/$PROTO-$idx.json"; tag="${PROTO}${idx}"
    [[ -f "$file" ]] || { print_error "编号不存在"; return 1; }
    tag=$(jq -r '.inbounds[0].tag // empty' "$file" 2>/dev/null); [[ -n "$tag" ]] || tag="${PROTO}${idx}"
    delete_by_tag "$tag"
}

# ---- CLI / 菜单 ----
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    case "${1:-}" in
        add)   add_config ;;
        list)  list_configs ;;
        del)   delete_config ;;
        rmtag) delete_by_tag "${2:-}" ;;
        check) sb_check ;;
        *)
            while true; do
                print_title "Hysteria2 节点管理"
                echo -e "${CYAN}1)${RESET} 添加节点"
                echo -e "${CYAN}2)${RESET} 列出节点"
                echo -e "${CYAN}3)${RESET} 删除节点"
                echo -e "${CYAN}0)${RESET} 返回"
                read -r -p "请选择: " c
                case "$c" in
                    1) add_config ;;
                    2) list_configs ;;
                    3) delete_config ;;
                    0) break ;;
                    *) ;;
                esac
                read -r -p "按回车继续..." _ || { echo; exit 0; }
            done
            ;;
    esac
fi
