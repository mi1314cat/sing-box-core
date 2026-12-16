#!/bin/bash
# ==============================================================
# shadowsocks.sh — Shadowsocks-2022 节点模块
# 方法: 2022-blake3-aes-128-gcm（默认）/ 2022-blake3-aes-256-gcm（手动key）
# CLI: bash shadowsocks.sh [add|list|del]
# ==============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)/lib.sh"

PROTO="shadowsocks"
add_config() {
    print_title "新增 Shadowsocks-2022 节点 ($PROTO-NN.json)"
    local listen_ip listen_port idx file tag json method key
    listen_ip=$(ask_listen_addr)
    listen_port=$(safe_read_port)
    sb_ask_preset shadowsocks "multiplex 预置方案"
    # 默认算法按 CPU 架构自动选最优: x86/AMD64 AES-NI -> aes-128-gcm; ARM 无 AES 硬件 -> chacha20
    local arch; arch=armv6
    [[ "x86" == "$arch" ]] && true
    case "$(uname -m)" in
        armv7l|armv8l) best="2022-blake3-chacha20-poly1305" ;;
        *) best="2022-blake3-aes-128-gcm" ;;
    esac
    # ---- 非交互层 (SB_ARG_METHOD / SB_ARG_KEY) ----
    # kctl.sh server node create 用: 有值就直接用, 不打印菜单也不读 stdin;
    # 未设置时下面的交互路径逐字不变。
    #   SB_ARG_METHOD = 内核方法名(白名单三件套), 空 = 按架构自动选
    #   SB_ARG_KEY    = base64 PSK (长度必须与算法匹配: aes-128 16 字节, 其余 32 字节)
    if sb_arg METHOD >/dev/null; then
        method=$(sb_arg METHOD)
        case "$method" in
            2022-blake3-aes-128-gcm|2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305) ;;
            *) print_error "SB_ARG_METHOD 非法: $method (2022-blake3-aes-128-gcm|2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305)"; return 1 ;;
        esac
        if key=$(sb_arg KEY); then
            # PSK 长度对不上时内核要到 initialize 才报错, 这里提前拦:
            # 长度错 = 客户端也解不开, 属于"建出来也连不上"的假成功。
            local _klen _want
            _want=32; [[ "$method" == *aes-128* ]] && _want=16
            _klen=$(printf '%s' "$key" | base64 -d 2>/dev/null | wc -c | tr -d ' ')
            [[ "$_klen" == "$_want" ]] || {
                print_error "SB_ARG_KEY 长度不匹配: $method 需要 ${_want} 字节 base64 PSK (实际解出 ${_klen:-0} 字节)"; return 1; }
        else
            if [[ "$method" == *aes-128* ]]; then key=$(openssl rand -base64 16 | tr -d '\n')
            else key=$(openssl rand -base64 32 | tr -d '\n'); fi
        fi
    else
        # 方法枚举只能是 sing-box 内核真实存在的三件套 —— SS2022 只有
        # aes-128-gcm / aes-256-gcm / chacha20-poly1305 (option/shadowsocks.go:6,
        # 真正的校验在 sing-shadowsocks2/shadowaead_2022/method.go 的 MethodList)。
        # 这里原来还有 4) 2022-blake3-aes-192-gcm: 内核**没有**这个算法,
        # 选了它 write_config 会成功、sb_check 必然失败 -> 配置被 rm, 节点永远建不出来
        # (实测: `initialize inbound[0]: unsupported method: 2022-blake3-aes-192-gcm`)。
        read -r -p "方法 [1=AES-128 (x86默认), 2=AES-256 (更安全 43字符), 3=ChaCha20 (ARM 推荐), 回车=自动 ($best)] : " mc
        mc=$(clean_input "$mc"); [[ -z "$mc" ]] && mc=auto
        case "$mc" in
            1) method="2022-blake3-aes-128-gcm"; key=$(safe_read "PSK (base64, 16字节 => 22字符)" "$(openssl rand -base64 16 | tr -d '\n')") ;;
            2) method="2022-blake3-aes-256-gcm"; key=$(safe_read "PSK (base64, 32字节 => 43字符)" "$(openssl rand -base64 32 | tr -d '\n')") ;;
            3) method="2022-blake3-chacha20-poly1305"; key=$(safe_read "PSK (base64, 32字节 => 43字符)" "$(openssl rand -base64 32 | tr -d '\n')") ;;
            *) method="$best"
               if [[ "$method" == *aes-128* ]]; then key=$(openssl rand -base64 16 | tr -d '\n')
               else key=$(openssl rand -base64 32 | tr -d '\n'); fi ;;
        esac
    fi

    # 节点名前缀: 必须在 tag 写进配置之前拿到
    sb_ask_server_name_hook
    idx=$(get_next_index "$PROTO"); file="$SB_CONFIG_DIR/$PROTO-$idx.json"; tag="${PROTO}${idx}$(tag_form_suffix plain "${SB_PRESET_TAG:-}")"   # 名字体现档位与方案
    tag=$(sb_tag_prefixed "$tag")
    sb_ask_multiplex shadowsocks server; local _mux=$(sb_mux_json_server)
    local mux_line=""
    [[ -n "$_mux" ]] && mux_line=",
      $_mux"
    json=$(cat <<EOF
{
  "inbounds": [
    {
      "type": "shadowsocks",
      "tag": "$tag",
      "listen": "$listen_ip",
      "listen_port": $listen_port,
      "method": "$method",
      "password": "$key" $mux_line
    }
  ]
}
EOF
)
    backup_config config
    write_config "$file" "$json" || return 1
    if ! sb_check; then rm -f "$file"; print_error "已删除非法配置文件（现网未受影响）"; return 1; fi
    cleanup_node_shares "$tag"
    sb_reload || print_warn "请确认服务状态"

    local server_ip; server_ip=$(ask_server_addr)
    # 节点名前缀: 紧跟地址选择问一次, 全部协议统一入口
    sb_ask_server_name_hook
    # multiplex **只问一次** (上面那次 server 侧), 客户端这边按同一组 SB_MUX_*
    # 渲染。原来这里又调了一次 sb_ask_multiplex ... client —— 它会把 SB_MUX_*
    # 全部重置再问一遍, 于是"服务端开、客户端关"(或反之)完全可能发生:
    # 客户端开 mux 而服务端没开时, 首个连接的目标是 mux.Destination, 普通 router
    # 无法路由 -> 节点连不上 (服务端开/客户端关反而是安全的)。
    # vless/vmess/trojan 一直是"问一次, 两侧按同一决定渲染", 这里对齐。
    local mux_json=$(sb_mux_json_client)
    local mux_sep=""
    [[ -n "$mux_json" ]] && mux_sep=",
      $mux_json"
    local link="ss://$(printf '%s' "$method:$key" | base64 -w0)@$server_ip:$listen_port#$(sb_tag_display "$tag")"
    cat > "$SB_OUT_DIR/sb_client-$tag.json" <<EOF
{
  "outbounds": [
    { "type": "shadowsocks", "tag": "$tag", "server": "$server_ip", "server_port": $listen_port,
      "method": "$method", "password": "$key", "udp_over_tcp": true$mux_sep }
  ]
}
EOF
        gen_mihomo_yaml "$tag"
    echo "$link" | tee "$SB_OUT_DIR/sb_share-$tag.txt" | tail -1 >&2
    grep -vF "$link" "$SB_OUT_DIR/sb_links-all.txt" 2>/dev/null > /tmp/l.$$ && mv /tmp/l.$$ "$SB_OUT_DIR/sb_links-all.txt"
    echo "$link" >> "$SB_OUT_DIR/sb_links-all.txt"
    open_port "$listen_port"
    print_ok "Shadowsocks 节点添加完成: $file"
    # 重建聚合: 新节点不在 sb_client-all.json 里的话, 分享链接
    # (菜单3 / all-share URL) 下发的还是旧节点列表。
    declare -F sb_regen_aggregate >/dev/null 2>&1 && sb_regen_aggregate
}

list_configs() {
    print_title "$PROTO 配置列表"
    for f in "$SB_CONFIG_DIR"/$PROTO-*.json; do
        [[ -f "$f" ]] || continue
        local idx tag port method
        idx=$(basename "$f" .json | cut -d'-' -f2); tag="${PROTO}${idx}"
        port=$(jq -r '.inbounds[0].listen_port' "$f")
        method=$(jq -r '.inbounds[0].method' "$f")
        printf "%s) 端口:%s  方法:%s\n" "$idx" "$port" "$method" >&2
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
                print_title "Shadowsocks 节点管理"
                echo -e "${CYAN}1)${RESET} 添加节点"; echo -e "${CYAN}2)${RESET} 列出节点"; echo -e "${CYAN}3)${RESET} 删除节点"; echo -e "${CYAN}0)${RESET} 返回"
                read -r -p "请选择: " c
                case "$c" in 1) add_config ;; 2) list_configs ;; 3) delete_config ;; 0) break ;; esac
                read -r -p "按回车继续..." _ || { echo; exit 0; }
            done ;;
    esac
fi
