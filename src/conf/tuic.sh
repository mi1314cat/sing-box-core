#!/bin/bash
# ==============================================================
# tuic.sh — TUIC v5 节点模块 (quic, 需证书)
# 真证书/自签均可；uuid + password 混合认证
# CLI: bash tuic.sh [add|list|del]
# ==============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)/lib.sh"

PROTO="tuic"
CERT_DIR="$SB_ROOT/cert"
random_domain() { reality_random_domain; }

extract_cert_domain() {
    local crt="$1" dom=""
    command -v openssl >/dev/null && [[ -f "$crt" ]] && dom=$(openssl x509 -in "$crt" -noout -ext subjectAltName 2>/dev/null | grep -oE "DNS:[^,]+" | head -1 | cut -d: -f2)
    [[ -z "$dom" ]] && dom=$(basename "$crt" | sed -E 's/\.(crt|pem)$//; s/_cert$//; s/^cert-//')
    echo "$dom"
}

ask_cert() {
    local c=""
    # ---- 非交互层 (SB_ARG_CERT) ----
    # kctl.sh server node create 用: 有值就直接定证书方案, 不打印菜单也不读 stdin;
    # 未设置时下面的交互路径逐字不变。TUIC **没有 Reality** 可选, 只有:
    #   self -> 自签 (SB_ARG_DOMAIN 可指定 CN, 否则随机域名)
    #   real -> 复用已有真证书 (SB_ARG_CERT_FILE / SB_ARG_KEY_FILE 必填)
    if sb_arg CERT >/dev/null; then
        case "$(sb_arg CERT)" in
            self) c=2 ;;
            real) c=1 ;;
            # 本协议没有 Reality 可选(内核有 reality 字段也不算"能建"), 明确拒绝而不是降级
            *) print_error "SB_ARG_CERT 非法: $(sb_arg CERT) (本协议只支持 self|real)"; return 1 ;;
        esac
    else
        echo "TLS 证书：" >&2
        echo "  1) 手动输入 crt/key 路径" >&2
        echo "  2) 生成自签证书" >&2
        # 预置方案点名要真证书时, 默认值落到 1 (手动输入 crt/key); 否则默认 2=自签
        local tdef=2 thint=""
        case "${SB_PRESET_CERT:-}" in
            真证书|real) tdef=1; thint=" (预置方案指定真证书, 请填 crt/key 路径)" ;;
            selfsign)    thint=" (预置方案指定自签)" ;;
        esac
        [[ -n "$thint" ]] && echo -e "    ${MAGENTA}${thint}${RESET}" >&2
        read -r -p "  选择 (默认 ${tdef}): " c; c=$(clean_input "$c")
        [[ -z "$c" ]] && c=$tdef
        # 批量选了真证书就改判到真证书分支, 否则这里默认 2=自签 会把 ③ 的选择架空
        sb_batch_tls_override 1 c
    fi
    if [[ "$c" == "1" ]] && sb_arg CERT_FILE >/dev/null; then
        # 非交互真证书: 直接用调用方给的一对文件, 不问也不扫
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
    if [[ "$c" == "2" ]]; then
        local dom
        # 非交互只给 SB_ARG_DOMAIN 时也直接采用, 不再问
        if ! dom=$(sb_arg DOMAIN); then dom=$(safe_read "自签域名" "$(random_domain)"); fi
        CERT_FILE="$CERT_DIR/cert-$dom.crt"; KEY_FILE="$CERT_DIR/key-$dom.key"
        mkdir -p "$CERT_DIR"
        if [[ ! -f "$CERT_FILE" ]]; then
            openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
                -keyout "$KEY_FILE" -out "$CERT_FILE" -days 3650 \
                -subj "/CN=$dom" -addext "subjectAltName=DNS:$dom" >/dev/null 2>&1
        fi
        CERT_DOMAIN="$dom"; CERT_TRUSTED=false; return 0
    fi
    # 批量用 batch 入口选好的证书; 交互模式列出本机证书让你选
    [[ -n "${SB_BATCH:-}" ]] && { sb_apply_batch_cert; return $?; }
    pick_trusted_cert_verbose
}

add_config() {
    print_title "新增 TUIC v5 节点 ($PROTO-NN.json)"
    local listen_ip listen_port uuid password idx file tag json
    listen_ip=$(ask_listen_addr)
    listen_port=$(safe_read_port "8443")
    uuid=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen)
    password=$(openssl rand -hex 16)
    sb_ask_preset tuic "推荐配置"
    ask_cert || return 1

    # ECH (可选): 这三个协议没有 Reality 可选, 内核 ECH 是它们唯一的
    # SNI 隐藏手段。默认关闭; 开启后仅 sing-box 客户端可用 (需内联
    # ECHConfigList, mihomo/Clash 不支持) —— 实测 anytls/hysteria2/tuic
    # 端到端 3/3, 服务端无 "server rejected ECH"。
    # 这三个协议只走直连, 没有 CDN 在中间终结 TLS, 所以固定 direct。
    sb_ask_ech "$CERT_DOMAIN" direct || return 1
    # 内核枚举只有 cubic / new_reno / bbr (option/tuic.go:8), 真正的校验在
    # sing-quic/tuic/service.go: 未知值直接 `unknown congestion control algorithm`
    # -> 建节点/启动 FATAL (实测 1.14.2 与 1.14.6 的 `sing-box check` 都失败)。
    # 菜单里继续叫 "new-reno" (大家都这么写), 但**发出去的值必须是 new_reno**。
    local congestion
    # ---- 非交互层 (SB_ARG_CONGESTION) ----
    # 有值就直接用, 不打印菜单也不读 stdin; 未设置时下面的交互路径逐字不变。
    # 非法值直接拒: 交互路径的"回落 bbr"只适合人, 机器调用方拿不到错就是假成功。
    if congestion=$(sb_arg CONGESTION); then
        congestion="${congestion,,}"
        case "$congestion" in
            bbr|cubic) ;;
            new-reno|new_reno) congestion="new_reno" ;;
            *) print_error "SB_ARG_CONGESTION 非法: $congestion (bbr|cubic|new-reno)"; return 1 ;;
        esac
    else
        congestion=$(safe_read "拥塞控制 (bbr/cubic/new-reno)" "bbr")
        congestion="${congestion,,}"
        case "$congestion" in
            bbr|cubic) ;;
            new-reno|new_reno) congestion="new_reno" ;;
            *) congestion="bbr"; print_warn "未知算法, 已回落 bbr" ;;
        esac
    fi

    # 取序号与文件路径 (这两行之前被改 tag 时误删了 —— 结果 write_config 收到
    # 空的路径, 报 "lib.sh: line 1965: : No such file or directory")
    # 节点名前缀: 必须在 tag 写进配置之前拿到
    sb_ask_server_name_hook
    idx=$(get_next_index "$PROTO"); file="$SB_CONFIG_DIR/$PROTO-$idx.json"
    # 名称要在 ECH 定了之后再算 (见 sb_resolve_tag)
    SB_TAG_FORM="tls"; sb_resolve_tag tls
    tag=$(sb_tag_prefixed "${PROTO}${idx}$(tag_form_suffix tls "$SB_TAG_EXTRA")")   # 名字体现方案
    # 内核 ECH: 我们自己终结 TLS, 解密 inner ClientHello 靠的就是这把私钥
    local ech_srv; ech_srv=$(sb_ech_json_server)
    local ech_sep=""; [[ -n "$ech_srv" ]] && ech_sep=", $ech_srv"
    json=$(cat <<EOF
{
  "inbounds": [
    {
      "type": "tuic",
      "tag": "$tag",
      "listen": "$listen_ip",
      "listen_port": $listen_port,
      "users": [ { "uuid": "$uuid", "password": "$password" } ],
      "congestion_control": "$congestion",
      "tls": { "enabled": true, "alpn": ["h3"], "certificate_path": "$CERT_FILE", "key_path": "$KEY_FILE"$ech_sep }
    }
  ]
}
EOF
)
    # TUIC 是 QUIC/UDP 协议: 监听 "::" 时回包源地址由路由表决定, 多 IPv6 地址的
    # 机器上握手必超时。这里按 sb_quic_listen_plan 展开成
    # "具体 IPv6 inbound" + 同端口 "0.0.0.0 inbound(-v4)" (线上取证就是这个形状,
    # SB-09); 没有可用 IPv6 的机器仍然是单条 0.0.0.0。
    json=$(sb_quic_expand_inbounds "$json" "$listen_ip" "$tag" "${server_ip:-}")
    backup_config config
    write_config "$file" "$json" || return 1
    if ! sb_check; then rm -f "$file"; print_error "已删除非法配置文件（现网未受影响）"; return 1; fi
    cleanup_node_shares "$tag"
    sb_reload || print_warn "请确认服务状态"

    local server_ip; server_ip=$(ask_server_addr)
    # 节点名前缀: 紧跟地址选择问一次, 全部协议统一入口
    sb_ask_server_name_hook
    local link="tuic://$uuid:$password@$server_ip:$listen_port?sni=$CERT_DOMAIN&congestion_control=$congestion&alpn=h3$( [[ "$CERT_TRUSTED" == "false" ]] && echo "&allow_insecure=1" )#$(sb_tag_display "$tag")"$(sb_ech_link_params)
    # 客户端 ech 片段 (内联完整 ECHCONFIGS PEM; 只有 sing-box 客户端认)。
    # 必须在本 heredoc **之前**算好 —— heredoc 展开时变量若还没赋值就是空的。
    local ech_cli; ech_cli=$(sb_ech_json_client)
    local ech_cli_field=""; [[ -n "$ech_cli" ]] && ech_cli_field=", $ech_cli"
    cat > "$SB_OUT_DIR/sb_client-$tag.json" <<EOF
{
  "outbounds": [
    { "type": "tuic", "tag": "$tag", "server": "$server_ip", "server_port": $listen_port,
      "uuid": "$uuid", "password": "$password", "congestion_control": "$congestion",
      "tls": { "enabled": true, "server_name": "$CERT_DOMAIN", "alpn": ["h3"], "insecure": $( [[ "$CERT_TRUSTED" == "true" ]] && echo false || echo true )$ech_cli_field } }
  ]
}
EOF
        gen_mihomo_yaml "$tag"
    [[ "$CERT_TRUSTED" == "false" ]] && echo "# 自签: mihomo 侧需 skip-cert-verify: true" >> "$SB_OUT_DIR/sb_client-$tag.yaml"
    echo "$link" | tee "$SB_OUT_DIR/sb_share-$tag.txt" | tail -1 >&2
    grep -vF "$link" "$SB_OUT_DIR/sb_links-all.txt" 2>/dev/null > /tmp/l.$$ && mv /tmp/l.$$ "$SB_OUT_DIR/sb_links-all.txt"
    echo "$link" >> "$SB_OUT_DIR/sb_links-all.txt"
    open_port "$listen_port"
    print_ok "TUIC 节点添加完成: $file"
    # 重建聚合: 新节点不在 sb_client-all.json 里的话, 分享链接
    # (菜单3 / all-share URL) 下发的还是旧节点列表。
    declare -F sb_regen_aggregate >/dev/null 2>&1 && sb_regen_aggregate
}

list_configs() {
    print_title "$PROTO 配置列表"
    for f in "$SB_CONFIG_DIR"/$PROTO-*.json; do
        [[ -f "$f" ]] || continue
        local idx tag port uuid
        idx=$(basename "$f" .json | cut -d'-' -f2); tag="${PROTO}${idx}"
        port=$(jq -r '.inbounds[0].listen_port' "$f")
        uuid=$(jq -r '.inbounds[0].users[0].uuid' "$f")
        printf "%s) 端口:%s  UUID:%s\n" "$idx" "$port" "$uuid" >&2
    done
}

# 非交互删除 (kctl.sh server node remove --name 走这条)。
# 清理逻辑全部在 lib.sh 的 sb_delete_node_by_tag 里 —— 交互菜单与非交互共用
# 同一份, 不复制第二遍(复制必然分叉, 少删一样东西就留下幽灵节点)。
# 返回: 0 已删 / 4 tag 不存在 (幂等, 第二次删 = 4)。
delete_by_tag() {
    sb_delete_node_by_tag "${1:-}"
}

delete_config() {
    list_configs
    read -r -p "输入要删除的编号: " num
    num=$(clean_input "$num"); [[ "$num" =~ ^[0-9]+$ ]] || { print_error "编号必须数字"; return 1; }
    read -r -p "确认删除编号 $num ($PROTO) 的节点? [y/N]: " dconfirm
    [[ "$(clean_input "$dconfirm")" =~ ^[yY] ]] || { print_warn "已取消"; return 0; }
    local idx file tag
    idx=$(printf "%02d" "$num"); file="$SB_CONFIG_DIR/$PROTO-$idx.json"; tag="${PROTO}${idx}"
    [[ -f "$file" ]] || { print_error "编号不存在"; return 1; }
    tag=$(jq -r '.inbounds[0].tag // empty' "$file" 2>/dev/null); [[ -n "$tag" ]] || tag="${PROTO}${idx}"
    delete_by_tag "$tag"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    case "${1:-}" in
        add) add_config ;; list) list_configs ;; del) delete_config ;; rmtag) delete_by_tag "${2:-}" ;; check) sb_check ;;
        *)
            while true; do
                print_title "TUIC 节点管理"
                echo -e "${CYAN}1)${RESET} 添加节点"; echo -e "${CYAN}2)${RESET} 列出节点"; echo -e "${CYAN}3)${RESET} 删除节点"; echo -e "${CYAN}0)${RESET} 返回"
                read -r -p "请选择: " c
                case "$c" in 1) add_config ;; 2) list_configs ;; 3) delete_config ;; 0) break ;; esac
                read -r -p "按回车继续..." _ || { echo; exit 0; }
            done ;;
    esac
fi
