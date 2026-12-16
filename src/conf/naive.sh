#!/bin/bash
# ==============================================================
# naive.sh — NaiveProxy (HTTP/2 H2 CONNECT) inbound
# sing-box 新版: naive inbound; auth: user/password; 需 TLS 证书
# 自签用 200 天特有自签 + pin 分享（对齐 fscarmen cert_200.pem 思路）
# CLI: bash naive.sh [add|list|del]
# ==============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)/lib.sh"

PROTO="naive"
CERT_DIR="$SB_ROOT/cert"
random_domain() { reality_random_domain; }
extract_cert_domain() {
    local crt="$1" dom=""
    command -v openssl >/dev/null && [[ -f "$crt" ]] && dom=$(openssl x509 -in "$crt" -noout -ext subjectAltName 2>/dev/null | grep -oE "DNS:[^,]+" | head -1 | cut -d: -f2)
    [[ -z "$dom" ]] && dom=$(basename "$crt" | sed -E 's/\.(crt|pem)$//; s/_cert$//; s/^cert-//')
    echo "$dom"
}

ask_cert() { # 解析证书 -> 全局 CERT_FILE/KEY_FILE/CERT_DOMAIN/CERT_TRUSTED
    # 非交互层 (SB_ARG_CERT): self -> 自签; real -> 复用已有真证书
    if sb_arg CERT >/dev/null; then
        local _m _dom _sd _cf _kf
        _m=$(sb_arg CERT); _dom=$(sb_arg DOMAIN || true)
        case "$_m" in
            self)
                _sd="${_dom:-$(random_domain)}"
                [[ -n "$_sd" ]] || { print_error "无法生成自签域名"; return 1; }
                mkdir -p "$CERT_DIR"
                CERT_FILE="$CERT_DIR/cert200-$_sd.crt"; KEY_FILE="$CERT_DIR/key200-$_sd.key"
                if [[ ! -f "$CERT_FILE" ]]; then
                    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
                        -keyout "$KEY_FILE" -out "$CERT_FILE" -days 200 \
                        -subj "/CN=$_sd" -addext "subjectAltName=DNS:$_sd" >/dev/null 2>&1
                fi
                [[ -s "$CERT_FILE" && -s "$KEY_FILE" ]] || {
                    print_error "自签证书生成失败: $CERT_FILE"; return 1; }
                CERT_DOMAIN="$_sd"; CERT_TRUSTED=false
                ;;
            real)
                _cf=$(sb_arg CERT_FILE || true); _kf=$(sb_arg KEY_FILE || true)
                [[ -f "$_cf" && -f "$_kf" ]] || {
                    print_error "SB_ARG_CERT=real 需要 SB_ARG_CERT_FILE / SB_ARG_KEY_FILE 指向已存在的文件"
                    return 1; }
                CERT_FILE="$_cf"; KEY_FILE="$_kf"
                CERT_DOMAIN="${_dom:-$(extract_cert_domain "$_cf")}"
                CERT_TRUSTED=true
                ;;
            *)
                print_error "SB_ARG_CERT 非法: $_m (self|real)"; return 1 ;;
        esac
        return 0
    fi
    echo "TLS 证书: 1) 真证书 2) 自签(200天+pin)" >&2
    # 预置方案指定真证书时默认落在 1 (naive 走真证书客户端最省事, 不用 pin)
    local cdef=2 chint=""
    case "${SB_PRESET_CERT:-}" in
        真证书|real) cdef=1; chint=" (预置方案指定真证书)" ;;
        selfsign)    cdef=2; chint=" (预置方案指定自签 + 伪装域名)" ;;
    esac
    [[ -n "$chint" ]] && echo -e "    ${MAGENTA}${chint}${RESET}" >&2
    local c; read -r -p "选择 (回车=${cdef}): " c; c=$(clean_input "$c"); [[ -z "$c" ]] && c="$cdef"
    sb_batch_tls_override 1 c
    if [[ "$c" == "1" ]]; then
        # 批量时证书路径由 batch 的②统一选好了 (SB_BATCH_CERT_CRT/KEY/DOMAIN),
        # 必须从这里读 —— 下面那两行 read 在批量下读到的是空值, 于是必然
        # "[Error] 路径无效"。这个分支以前只调了 sb_batch_tls_override (把 c
        # 改成 1) 却没调 sb_apply_batch_cert, 于是"批量选真证书 -> naive 建不出
        # 来", 而其他协议 (vless/vmess/trojan/tuic/hysteria2/anytls) 都调了。
        # sb_apply_batch_cert 在指定证书不可用时会自己退回自签并填好 CERT_*。
        if [[ -n "${SB_BATCH:-}" ]]; then
            sb_apply_batch_cert || { print_error "证书不可用, naive 节点未创建"; return 1; }
            [[ -f "$CERT_FILE" && -f "$KEY_FILE" ]] || { print_error "证书不可用, naive 节点未创建"; return 1; }
        else
            read -r -p "crt: " CERT_FILE; read -r -p "KEY: " KEY_FILE
            CERT_FILE=$(clean_input "$CERT_FILE"); KEY_FILE=$(clean_input "$KEY_FILE")
            [[ -f "$CERT_FILE" && -f "$KEY_FILE" ]] || { print_error "路径无效"; return 1; }
            CERT_DOMAIN=$(extract_cert_domain "$CERT_FILE"); CERT_TRUSTED=true
        fi
    else
        local d; d=$(safe_read "自签伪装域名 (domains.sh)" "$(random_domain)")
        mkdir -p "$CERT_DIR"
        CERT_FILE="$CERT_DIR/cert200-$d.crt"; KEY_FILE="$CERT_DIR/key200-$d.key"
        [[ -f "$CERT_FILE" ]] || openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
            -keyout "$KEY_FILE" -out "$CERT_FILE" -days 200 -subj "/CN=$d" -addext "subjectAltName=DNS:$d" >/dev/null 2>&1
        CERT_DOMAIN="$d"; CERT_TRUSTED=false
    fi
    return 0
}

add_config() {
    print_title "新增 NaiveProxy 节点 ($PROTO-NN.json)"
    local listen_ip listen_port idx file tag
    listen_ip=$(ask_listen_addr)
    listen_port=$(safe_read_port)
    sb_ask_preset naive "证书预置方案"
    local user pass
    user=$(openssl rand -hex 6)
    pass=$(openssl rand -hex 6)
    # 预置方案指定真证书时默认落在 1 (naive 走真证书客户端最省事, 不用 pin)
    local cdef=2 chint=""
    case "${SB_PRESET_CERT:-}" in
        真证书|real) cdef=1; chint=" (预置方案指定真证书)" ;;
        selfsign)    cdef=2; chint=" (预置方案指定自签 + 伪装域名)" ;;
    esac
    [[ -n "$chint" ]] && echo -e "    ${MAGENTA}${chint}${RESET}" >&2
    ask_cert || return 1

    # 节点名前缀: 必须在 tag 写进配置之前拿到
    sb_ask_server_name_hook
    idx=$(get_next_index "$PROTO"); file="$SB_CONFIG_DIR/$PROTO-$idx.json"
    local cform=real; [[ "$cdef" == "2" ]] && cform=tls
    tag=$(sb_tag_prefixed "${PROTO}${idx}$(tag_form_suffix "$cform" "${SB_PRESET_TAG:-}")")   # 名字体现证书方案
    local json
    json=$(cat <<EOF
{
  "inbounds": [
    {
      "type": "naive",
      "tag": "$tag",
      "listen": "$listen_ip",
      "listen_port": $listen_port,
      "users": [ { "username": "$user", "password": "$pass" } ],
      "tls": { "enabled": true, "certificate_path": "$CERT_FILE", "key_path": "$KEY_FILE" }
    }
  ]
}
EOF
)
    backup_config config
    write_config "$file" "$json" || return 1
    if ! sb_check; then rm -f "$file"; print_error "已删除非法配置（现网未受影响）"; return 1; fi
    cleanup_node_shares "$tag"
    sb_reload || true

    server_ip=$(ask_server_addr)
    # 节点名前缀: 紧跟地址选择问一次, 全部协议统一入口
    sb_ask_server_name_hook
    local pin=""
    [[ "$CERT_TRUSTED" == "false" ]] && pin=$(cert_spki_pin_base64 "$CERT_FILE")
    local link="naive+https://$user:$pass@$server_ip:$listen_port?sni=$CERT_DOMAIN${pin:+&pinSHA256=$pin}#$(sb_tag_display "$tag")"
    local pin_json="" cert_json_jq=""
    if [[ "$CERT_TRUSTED" == "false" ]]; then
        # sing-box naive 出站走 Chrome cronet, 不接受 SPKI pin; 自签证书通过 tls.certificate (PEM) 信任
        cert_json_jq=$(jq -Rs . < "$CERT_FILE")  # 产出合法 JSON 字符串(含转义)
        pin_json=",\"certificate\": $cert_json_jq"
    fi
    cat > "$SB_OUT_DIR/sb_client-$tag.json" <<EOF
{
  "outbounds": [ {
      "type": "naive", "tag": "$tag",
      "server": "$server_ip", "server_port": $listen_port,
      "username": "$user", "password": "$pass",
      "tls": { "enabled": true, "server_name": "$CERT_DOMAIN"$pin_json }
    }
  ]
}
EOF
    echo "$link" | tee "$SB_OUT_DIR/sb_share-$tag.txt" | tail -1 >&2
    grep -vF "$link" "$SB_OUT_DIR/sb_links-all.txt" 2>/dev/null > /tmp/l.$$ && mv /tmp/l.$$ "$SB_OUT_DIR/sb_links-all.txt"
    echo "$link" >> "$SB_OUT_DIR/sb_links-all.txt"
    open_port "$listen_port"
    print_ok "NaiveProxy 节点添加完成: $file"
    # 重建聚合: 新节点不在 sb_client-all.json 里的话, 分享链接
    # (菜单3 / all-share URL) 下发的还是旧节点列表。
    declare -F sb_regen_aggregate >/dev/null 2>&1 && sb_regen_aggregate
    gen_mihomo_yaml "$tag"
    # 实测 (sing-box 1.14.2 官方发布版): naive 出站初始化直接失败
    #   FATAL initialize outbound[0]: cronet: library not found
    # 构建标签里只有 with_naive_outbound, 没有 with_cronet —— naive 依赖的
    # Cronet 库不在官方发布版中。服务端入站可正常启动, 但 sb_client-<tag>.json
    # 产物用任何 sing-box 客户端都连不上。配置 check 通过不代表客户端可用。
    print_warn "注意: 本机内核无 with_cronet 构建标签, naive 客户端产物不可用"
    print_warn "      (实测: initialize outbound: cronet: library not found)"
    print_warn "      服务端节点正常; 客户端需自行使用带 cronet 的 sing-box 构建"
}

list_configs() {
    print_title "$PROTO 配置"
    for f in "$SB_CONFIG_DIR"/$PROTO-*.json; do
        [[ -f "$f" ]] || continue
        local idx tag port u
        idx=$(basename "$f" .json | cut -d'-' -f2); tag="${PROTO}${idx}"
        port=$(jq -r '.inbounds[0].listen_port' "$f")
        u=$(jq -r '.inbounds[0].users[0].username' "$f")
        printf "%s) 端口:%s user:%s\n" "$idx" "$port" "$u" >&2
    done
}

delete_config() {
    list_configs
    read -r -p "输入要删除的编号: " num; num=$(clean_input "$num")
    [[ "$num" =~ ^[0-9]+$ ]] || { print_error "编号必须数字"; return 1; }
    read -r -p "确认删除编号 $num ($PROTO) 的节点? [y/N]: " dconfirm
    [[ "$(clean_input "$dconfirm")" =~ ^[yY] ]] || { print_warn "已取消"; return 0; }
    local idx file tag
    idx=$(printf "%02d" "$num"); file="$SB_CONFIG_DIR/$PROTO-$idx.json"; tag="${PROTO}${idx}"
    [[ -f "$file" ]] || { print_error "编号不存在"; return 1; }
    tag=$(jq -r '.inbounds[0].tag // empty' "$file" 2>/dev/null); [[ -n "$tag" ]] || tag="${PROTO}${idx}"
    # 先取端口再删文件 —— 文件没了就再也证明不了这个端口属于本节点。
    # 交给 close_node_port 按"归属已确认"的口径关闭, 它只认 .fw-ports 登记过的
    # 端口, 且 sshd 在听的 / 系统常用端口一律不碰。
    local fw_port; fw_port=$(jq -r '.inbounds[0].listen_port // empty' "$file" 2>/dev/null)
    # 产物文件名带形态后缀(如 sb_client-trojan03-TLS.json), 而这里的 $tag
    # 不带后缀, 所以按字面删的是 sb_client-trojan03.json —— 永远删不到,
    # 于是已删节点的产物长期残留, 还会被 gen_full_profile 读进聚合配置,
    # 分享链接一直下发连不上的假节点。改按前缀通配删。
    # 两种后缀都要匹配: 形态后缀是 "-TLS"/"-REALITY"(sb_client-tuic02-TLS.json),
    # 而 "tuic02.*" 只匹配点号开头的后缀, 匹配不到带形态后缀的那个文件。
    rm -f "$file" "$SB_OUT_DIR/sb_share-$tag".* "$SB_OUT_DIR/sb_share-$tag"-* \
          "$SB_OUT_DIR/sb_client-$tag".* "$SB_OUT_DIR/sb_client-$tag"-* \
          "$SB_OUT_DIR/sb_meta-$tag".* "$SB_OUT_DIR/sb_meta-$tag"-* 2>/dev/null
    [[ -n "$fw_port" ]] && close_node_port "$fw_port" "$tag"
    sb_check && sb_reload || print_warn "请手动确认服务状态"
    # 重建聚合产物, 并同步 nginx ——
    # 少了前者, sb_client-all.json 里会一直留着已删节点的 outbound, 分享链接
    # 下发连不上的假节点; 少了后者, 站点配置里留着指向已删端口的 location,
    # Cloudflare 回源直接 502。
    declare -F sb_regen_aggregate >/dev/null 2>&1 && sb_regen_aggregate
    declare -F sb_resync_cdn >/dev/null 2>&1 && sb_resync_cdn
    print_ok "已删除 $tag"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    case "${1:-}" in
        add) add_config ;; list) list_configs ;; del) delete_config ;; check) sb_check ;;
        *) while true; do
            print_title "NaiveProxy 节点管理"
            echo -e "${CYAN}1)${RESET} 添加\n${CYAN}2)${RESET} 列出\n${CYAN}3)${RESET} 删除\n${CYAN}0)${RESET} 返回"
            read -r -p "请选择: " c
            case "$(clean_input "$c")" in 1) add_config ;; 2) list_configs ;; 3) delete_config ;; 0) break ;; esac
            read -r -p "按回车继续..." _ || { echo; exit 0; }
        done ;;
    esac
fi
