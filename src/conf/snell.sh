#!/bin/bash
# ==============================================================
# snell.sh — Snell 节点模块 (sing-box 原生 inbound, 不依赖外部服务端)
#
# 官方字段基线: sing-box 1.14.x (本机内核 1.14.2 实测)
#   服务端 inbound: type/tag/listen/listen_port/version/psk/users/obfs_mode|mode
#   客户端 outbound: type/tag/server/server_port/version/psk/userkey/
#                    reuse/network/obfs_mode/obfs_host|mode
#   版本配对: 服务端 5 ↔ 客户端 4 (v5 的线上格式与 v4 相同, 官方说明),
#             服务端 6 ↔ 客户端 6 (psk 必须 12-255 字节)
#
# 本模块只做"生成 sing-box 原生配置", 不下载/不守护任何 snell-server:
# 与项目其它协议一样, 单内核 + 单 systemd service + config/ 多文件。
# CLI: bash snell.sh [add|list|edit|del|check]
# ==============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)/lib.sh"

PROTO="snell"
SNELL_OBFS_HOST_DEFAULT="bing.com"

# PSK 默认值: 24 位字母数字 (v5/v6 都满足; v6 要求 12-255 字节)
snell_rand_psk() {
    openssl rand -base64 32 2>/dev/null | tr -dc 'A-Za-z0-9' | head -c 24
}

# 字节长度 (不是字符数; 中文/多字节按 UTF-8 计)
snell_byte_len() { printf '%s' "${1:-}" | wc -c | tr -d ' '; }

# 校验 PSK: v5 = 1..255 字节, v6 = 12..255 字节 (官方约束)
snell_psk_ok() { # <version> <psk>
    local ver="$1" psk="$2" n
    n=$(snell_byte_len "$psk")
    if (( n < 1 || n > 255 )); then
        print_error "PSK 长度必须是 1-255 字节 (当前 ${n} 字节)"
        return 1
    fi
    if [[ "$ver" == "6" ]] && (( n < 12 )); then
        print_error "Snell v6 要求 PSK 至少 12 字节 (当前 ${n} 字节); 继续用当前值会生成内核拒绝的配置"
        return 1
    fi
    return 0
}

# tag 是否已被任何 inbound 占用 (跳过 $2 指定的文件, 供改名时排除自己)
snell_tag_used() { # <tag> [skip_file]
    local t="$1" skip="${2:-}" f
    case "$t" in PROXY|AUTO|direct|block|dns) return 0 ;; esac
    for f in "$SB_CONFIG_DIR"/*.json; do
        [[ -f "$f" ]] || continue
        [[ -n "$skip" && "$f" == "$skip" ]] && continue
        jq -e --arg t "$t" 'any(.inbounds[]?; .tag == $t)' "$f" >/dev/null 2>&1 && return 0
    done
    return 1
}

snell_sanitize_tag() {
    printf '%s' "${1:-}" | tr -c 'A-Za-z0-9._-' '-' | sed 's/^-*//;s/-*$//' | cut -c1-48
}

# 生成服务端 inbound JSON 到 stdout
snell_inbound_json() { # <tag> <listen> <port> <ver> <psk> <obfs_mode> <mode> <users_json>
    local tag="$1" listen="$2" port="$3" ver="$4" psk="$5" obfs="$6" mode="$7" users="$8"
    jq -n --arg tag "$tag" --arg listen "$listen" --argjson port "$port" \
          --argjson ver "$ver" --arg psk "$psk" --arg obfs "$obfs" --arg mode "$mode" \
          --argjson users "$users" '
      {inbounds: [
        ({type: "snell", tag: $tag, listen: $listen, listen_port: $port,
          version: $ver, psk: $psk}
         + (if $ver == 5 then {obfs_mode: $obfs} else {mode: $mode} end)
         + (if ($users | length) > 0 then {users: $users} else {} end))
      ]}'
}

# 生成客户端 outbound JSON (项目既有产物格式)
snell_outbound_json() { # <tag> <server> <port> <client_ver> <psk> <obfs_mode> <obfs_host> <mode> <reuse> <userkey>
    local tag="$1" srv="$2" port="$3" cver="$4" psk="$5" obfs="$6" obfshost="$7" mode="$8" reuse="$9" ukey="${10}"
    jq -n --arg tag "$tag" --arg srv "$srv" --argjson port "$port" --argjson ver "$cver" \
          --arg psk "$psk" --arg obfs "$obfs" --arg obfshost "$obfshost" \
          --arg mode "$mode" --argjson reuse "$reuse" --arg ukey "$ukey" '
      {outbounds: [
        ({type: "snell", tag: $tag, server: $srv, server_port: $port,
          version: $ver, psk: $psk}
         + (if $reuse then {reuse: true} else {} end)
         + (if $ver == 4 and $obfs == "http" then
              {obfs_mode: "http", obfs_host: ($obfshost | if . == "" then "bing.com" else . end)}
            else {} end)
         + (if $ver == 6 then {mode: $mode} else {} end)
         + (if $ukey != "" then {userkey: $ukey} else {} end))
      ]}'
}

# snell://<psk>@host:port?version=<client_ver>&obfs_mode=..&obfs_host=..&mode=..&reuse=1&userkey=..#<name>
snell_make_link() { # <tag> <server> <port> <client_ver> <psk> <obfs_mode> <obfs_host> <mode> <reuse> <userkey>
    local tag="$1" srv="$2" port="$3" cver="$4" psk="$5" obfs="$6" obfshost="$7" mode="$8" reuse="$9" ukey="${10}"
    local hostport link
    if [[ "$srv" == *:* ]]; then hostport="[$srv]:$port"; else hostport="$srv:$port"; fi
    link="snell://$(sb_urlencode "$psk")@$hostport?version=$cver"
    if [[ "$cver" == "4" && "$obfs" == "http" ]]; then
        link+="&obfs_mode=http&obfs_host=$(sb_urlencode "${obfshost:-$SNELL_OBFS_HOST_DEFAULT}")"
    fi
    [[ "$cver" == "6" ]] && link+="&mode=${mode:-default}"
    [[ "$reuse" == "true" ]] && link+="&reuse=1"
    [[ -n "$ukey" ]] && link+="&userkey=$(sb_urlencode "$ukey")"
    link+="#$(sb_tag_display "$tag")"
    printf '%s' "$link"
}

# 落盘客户端产物 + 分享 URI + 聚合 + mihomo YAML + 防火墙
snell_publish() { # <tag> <server> <port> <client_ver> <psk> <obfs_mode> <obfs_host> <mode> <reuse> <userkey>
    local tag="$1" srv="$2" port="$3" cver="$4" psk="$5" obfs="$6" obfshost="$7" mode="$8" reuse="$9" ukey="${10}"
    local json link
    json=$(snell_outbound_json "$tag" "$srv" "$port" "$cver" "$psk" "$obfs" "$obfshost" "$mode" "$reuse" "$ukey") \
        || return 1
    write_config "$SB_OUT_DIR/sb_client-$tag.json" "$json" || return 1
    link=$(snell_make_link "$tag" "$srv" "$port" "$cver" "$psk" "$obfs" "$obfshost" "$mode" "$reuse" "$ukey")
    echo "$link" > "$SB_OUT_DIR/sb_share-$tag.txt"
    print_info "分享 URI: $(printf '%s' "$link" | sed 's/snell:\/\/[^@]*@/snell:\/\/***@/')"
    grep -vF "$link" "$SB_OUT_DIR/sb_links-all.txt" 2>/dev/null > /tmp/.snell-l.$$ && mv /tmp/.snell-l.$$ "$SB_OUT_DIR/sb_links-all.txt"
    echo "$link" >> "$SB_OUT_DIR/sb_links-all.txt"
    open_port "$port"
    declare -F sb_regen_aggregate >/dev/null 2>&1 && sb_regen_aggregate
    declare -F gen_mihomo_yaml >/dev/null 2>&1 && gen_mihomo_yaml "$tag"
    return 0
}

add_config() {
    print_title "新增 Snell 节点 ($PROTO-NN.json · sing-box 原生)"
    local listen_ip listen_port ver choice psk obfs mode
    local multi uname ukey users_json
    local idx file tag def_tag custom server_ip reuse cver obfs_host

    listen_ip=$(ask_listen_addr)
    listen_port=$(safe_read_port)

    # 非交互 (SB_ARG_VERSION): 5|6; 交互菜单仍用 1/2
    choice=$(sb_arg VERSION || safe_read "Snell 协议版本 [1=v5 (HTTP obfs; 客户端 version=4) 2=v6 (流量整形)]" "1")
    case "$(clean_input "$choice")" in
        2|6) ver=6 ;;
        1|5|"") ver=5 ;;
        *) print_error "Snell 协议版本只接受 5|6"; return 1 ;;
    esac

    psk=$(sb_arg PSK || safe_read "PSK 预共享密钥 (回车=随机 24 位; v6 需 12-255 字节)" "$(snell_rand_psk)")
    psk=$(clean_input "$psk")
    [[ -n "$psk" ]] || psk=$(snell_rand_psk)
    snell_psk_ok "$ver" "$psk" || return 1

    obfs="none"; mode="default"; obfs_host="$SNELL_OBFS_HOST_DEFAULT"
    if [[ "$ver" == "5" ]]; then
        # 非交互 (SB_ARG_OBFS_MODE): none|http
        choice=$(sb_arg OBFS_MODE || safe_read "obfs 混淆 [1=none 2=http (伪装成 HTTP 流量)]" "1")
        case "$(clean_input "$choice")" in
            2|http) obfs="http" ;;
            1|none|"") obfs="none" ;;
            *) print_error "obfs_mode 只接受 none|http"; return 1 ;;
        esac
        if [[ "$obfs" == "http" ]]; then
            obfs_host=$(sb_arg OBFS_HOST || safe_read "客户端 obfs Host 头 (服务端不校验, 建议常见大站)" "$SNELL_OBFS_HOST_DEFAULT")
            obfs_host=$(clean_input "$obfs_host")
            [[ -n "$obfs_host" ]] || obfs_host="$SNELL_OBFS_HOST_DEFAULT"
        fi
    else
        # 非交互 (SB_ARG_MODE): default|unshaped|unsafe-raw
        choice=$(sb_arg MODE || safe_read "v6 流量整形 mode [1=default 2=unshaped 3=unsafe-raw]" "1")
        case "$(clean_input "$choice")" in
            2|unshaped) mode="unshaped" ;;
            3|unsafe-raw) mode="unsafe-raw" ;;
            1|default|"") mode="default" ;;
            *) print_error "mode 只接受 default|unshaped|unsafe-raw"; return 1 ;;
        esac
    fi

    if [[ -n "${SB_NO_NAME_PROMPT:-}" ]]; then
        multi="n"
    else
        multi=$(safe_read "启用多用户 users[] (每个客户端一个 userkey)? [y/N]" "n")
    fi
    uname=""; ukey=""; users_json='[]'
    if [[ "$(clean_input "$multi")" =~ ^[yY] ]]; then
        uname=$(safe_read "用户名称 (日志里显示, 可空)" "user")
        ukey=$(safe_read "userkey (客户端认证用; 回车=随机)" "$(snell_rand_psk)")
        uname=$(clean_input "$uname"); ukey=$(clean_input "$ukey")
        [[ -n "$ukey" ]] || ukey=$(snell_rand_psk)
        users_json=$(jq -n --arg n "$uname" --arg k "$ukey" '[{name: $n, userkey: $k}]')
    fi

    # 节点名前缀: 必须在 tag 写进配置之前拿到
    sb_ask_server_name_hook
    idx=$(get_next_index "$PROTO"); file="$SB_CONFIG_DIR/$PROTO-$idx.json"
    def_tag="${PROTO}${idx}$(tag_form_suffix plain "${SB_PRESET_TAG:-}")"
    def_tag=$(sb_tag_prefixed "$def_tag")
    if [[ -n "${SB_NO_NAME_PROMPT:-}" ]]; then
        custom="$def_tag"
    else
        custom=$(safe_read "节点名称 (回车=自动 $def_tag)" "$def_tag")
    fi
    custom=$(clean_input "$custom"); [[ -n "$custom" ]] || custom="$def_tag"
    tag=$(snell_sanitize_tag "$custom")
    # 用户自定义名称也要带服务器前缀 (已带同一前缀不重复)
    tag=$(sb_tag_prefixed "$tag")
    [[ -n "$tag" ]] || { print_error "节点名称无效 (只允许 A-Za-z0-9._-)"; return 1; }
    if snell_tag_used "$tag"; then
        print_error "节点名称 $tag 已被其它节点占用, 请换一个"
        return 1
    fi

    reuse=$(sb_arg REUSE || safe_read "客户端启用连接复用 reuse? [y/N]" "n")
    case "$(clean_input "$reuse")" in
        1|y|Y|yes|true|on) reuse=true ;;
        *) reuse=false ;;
    esac

    local json
    json=$(snell_inbound_json "$tag" "$listen_ip" "$listen_port" "$ver" "$psk" "$obfs" "$mode" "$users_json") || return 1
    backup_config config
    write_config "$file" "$json" || return 1
    if ! sb_check; then rm -f "$file"; print_error "已删除非法配置文件（现网未受影响）"; return 1; fi
    cleanup_node_shares "$tag"
    sb_reload || print_warn "请确认服务状态"

    server_ip=$(ask_server_addr)
    sb_ask_server_name_hook
    [[ -n "$server_ip" ]] || { print_error "读不到对外地址"; return 1; }
    [[ "$ver" == "5" ]] && cver=4 || cver=6

    snell_publish "$tag" "$server_ip" "$listen_port" "$cver" "$psk" "$obfs" "$obfs_host" "$mode" "$reuse" "$ukey" || {
        print_error "客户端产物生成失败"; return 1; }

    print_ok "Snell 节点添加完成: $file"
    print_info "服务端: version=$ver psk=$(printf '%s' "$psk" | cut -c1-4)… 监听 $listen_ip:$listen_port"
    if [[ "$cver" == "4" ]]; then
        if [[ "$obfs" == "http" ]]; then
            print_info "客户端: version=4 obfs=http host=$obfshost${ukey:+ 多用户 userkey=***}"
        else
            print_info "客户端: version=4 obfs=none${ukey:+ 多用户 userkey=***}"
        fi
    else
        print_info "客户端: version=6 mode=$mode${ukey:+ 多用户 userkey=***}"
    fi
    print_info "分享链接请到主菜单 3 (分享链接管理) 生成, 或: bash conf/share.sh create $tag"
}

list_configs() {
    print_title "$PROTO 配置列表"
    local f idx tag port ver psk obfs users
    for f in "$SB_CONFIG_DIR"/$PROTO-*.json; do
        [[ -f "$f" ]] || continue
        idx=$(basename "$f" .json | cut -d'-' -f2)
        tag=$(jq -r '.inbounds[0].tag // "-"' "$f")
        port=$(jq -r '.inbounds[0].listen_port // "-"' "$f")
        ver=$(jq -r '.inbounds[0].version // "-"' "$f")
        psk=$(jq -r '.inbounds[0].psk // ""' "$f")
        if [[ "$ver" == "6" ]]; then
            obfs=$(jq -r '.inbounds[0].mode // "default"' "$f")
            obfs="mode=$obfs"
        else
            obfs=$(jq -r '.inbounds[0].obfs_mode // "none"' "$f")
            obfs="obfs=$obfs"
        fi
        users=$(jq -r '(.inbounds[0].users // []) | length' "$f" 2>/dev/null)
        printf "%s) tag=%s  端口:%s  v%s  %s  psk:%.4s…  用户:%s\n" \
            "$idx" "$tag" "$port" "$ver" "$obfs" "$psk" "${users:-0}" >&2
    done
}

# 修改节点: 端口 / PSK / 版本 / 混淆·整形 / 多用户 / 名称 / reuse
edit_config() {
    list_configs
    local num idx file tag old_tag
    read -r -p "输入要修改的编号: " num || { echo; return 0; }
    num=$(clean_input "$num"); [[ "$num" =~ ^[0-9]+$ ]] || { print_error "编号必须数字"; return 1; }
    idx=$(printf "%02d" "$num"); file="$SB_CONFIG_DIR/$PROTO-$idx.json"
    [[ -f "$file" ]] || { print_error "编号不存在"; return 1; }

    local listen_ip port ver psk obfs mode users_json uname ukey
    local reuse obfs_host cver tag_display server_ip old_json old_port
    listen_ip=$(jq -r '.inbounds[0].listen // "::"' "$file")
    port=$(jq -r '.inbounds[0].listen_port' "$file")
    old_port="$port"
    ver=$(jq -r '.inbounds[0].version // 5' "$file")
    psk=$(jq -r '.inbounds[0].psk // ""' "$file")
    users_json=$(jq -c '.inbounds[0].users // []' "$file")
    if [[ "$ver" == "6" ]]; then obfs="none"; mode=$(jq -r '.inbounds[0].mode // "default"' "$file")
    else obfs=$(jq -r '.inbounds[0].obfs_mode // "none"' "$file"); mode="default"; fi
    tag=$(jq -r '.inbounds[0].tag' "$file"); old_tag="$tag"
    reuse=$(jq -r '.outbounds[0].reuse // false' "$SB_OUT_DIR/sb_client-$tag.json" 2>/dev/null)
    [[ "$reuse" == "true" ]] || reuse=false
    obfs_host=$(jq -r '.outbounds[0].obfs_host // ""' "$SB_OUT_DIR/sb_client-$tag.json" 2>/dev/null)
    [[ -n "$obfs_host" ]] || obfs_host="$SNELL_OBFS_HOST_DEFAULT"
    uname=$(printf '%s' "$users_json" | jq -r '.[0].name // "user"')
    ukey=$(printf '%s' "$users_json" | jq -r '.[0].userkey // ""')
    server_ip=$(jq -r '.outbounds[0].server // empty' "$SB_OUT_DIR/sb_client-$tag.json" 2>/dev/null)

    print_info "当前: tag=$tag  端口=$port  v$ver  psk:$(printf '%s' "$psk" | cut -c1-4)…  用户=$(printf '%s' "$users_json" | jq 'length')  reuse=$reuse"

    local c x
    while true; do
        echo >&2
        echo -e "${CYAN}1)${RESET} 端口        ${CYAN}2)${RESET} PSK" >&2
        echo -e "${CYAN}3)${RESET} 协议版本    ${CYAN}4)${RESET} 混淆/整形" >&2
        echo -e "${CYAN}5)${RESET} 多用户      ${CYAN}6)${RESET} 节点名称" >&2
        echo -e "${CYAN}7)${RESET} reuse       ${GREEN}0)${RESET} 保存并应用" >&2
        read -r -p "请选择: " c || { echo; return 0; }
        case "$(clean_input "$c")" in
            1) read -r -p "  新端口 (回车保留 $port): " x; x=$(clean_input "$x")
               if [[ -n "$x" ]]; then
                   if ! [[ "$x" =~ ^[0-9]+$ ]] || (( 10#$x < 1024 || 10#$x > 65535 )); then
                       print_error "端口必须是 1024-65535"
                   elif [[ "$x" != "$port" ]] && port_in_use "$x"; then
                       print_error "端口 $x 已被占用"
                   else port="$x"; print_ok "端口 -> $port"; fi
               fi ;;
            2) read -r -p "  新 PSK (回车保留当前): " x; x=$(clean_input "$x")
               if [[ -n "$x" ]]; then psk="$x"; print_ok "PSK 已更新"; fi ;;
            3) read -r -p "  协议版本 [1=v5 2=v6] (当前 $ver): " x; x=$(clean_input "$x")
               case "$x" in 1) ver=5;; 2) ver=6;; esac
               [[ "$ver" == "6" ]] && { obfs="none"; [[ -n "$mode" ]] || mode=default; }
               [[ "$ver" == "5" ]] && mode="default"
               print_ok "版本 -> v$ver" ;;
            4) if [[ "$ver" == "5" ]]; then
                   read -r -p "  obfs [1=none 2=http] (当前 $obfs): " x; x=$(clean_input "$x")
                   case "$x" in 1) obfs="none";; 2) obfs="http";; esac
                   if [[ "$obfs" == "http" ]]; then
                       read -r -p "  obfs Host (当前 $obfs_host): " x; x=$(clean_input "$x")
                       [[ -n "$x" ]] && obfs_host="$x"
                   fi
                   print_ok "obfs -> $obfs (host=$obfs_host)"
               else
                   read -r -p "  v6 mode [1=default 2=unshaped 3=unsafe-raw] (当前 $mode): " x; x=$(clean_input "$x")
                   case "$x" in 2) mode="unshaped";; 3) mode="unsafe-raw";; 1|"") mode="default";; esac
                   print_ok "mode -> $mode"
               fi ;;
            5) if [[ "$(printf '%s' "$users_json" | jq 'length')" == "0" ]]; then
                   read -r -p "  启用多用户? [y/N]: " x
                   if [[ "$(clean_input "$x")" =~ ^[yY] ]]; then
                       uname=$(safe_read "用户名称" "user")
                       ukey=$(safe_read "userkey (回车=随机)" "$(snell_rand_psk)")
                       uname=$(clean_input "$uname"); ukey=$(clean_input "$ukey")
                       [[ -n "$ukey" ]] || ukey=$(snell_rand_psk)
                       users_json=$(jq -n --arg n "$uname" --arg k "$ukey" '[{name:$n,userkey:$k}]')
                       print_ok "已启用多用户 ($uname)"
                   else print_info "保持单 PSK 模式"; fi
               else
                   read -r -p "  关闭多用户? [y/N]: " x
                   if [[ "$(clean_input "$x")" =~ ^[yY] ]]; then
                       users_json='[]'; ukey=""; print_ok "已关闭多用户"
                   fi
               fi ;;
            6) read -r -p "  新节点名称 (回车保留 $tag): " x; x=$(clean_input "$x")
               if [[ -n "$x" ]]; then
                   local nt; nt=$(snell_sanitize_tag "$x")
                   if [[ -z "$nt" ]]; then print_error "名称无效"
                   elif snell_tag_used "$nt" "$file"; then print_error "名称 $nt 已被占用"
                   else tag="$nt"; print_ok "名称 -> $tag"; fi
               fi ;;
            7) read -r -p "  启用连接复用 reuse? [y/N] (当前 $reuse): " x
               case "$(clean_input "$x")" in y|Y) reuse=true;; n|N) reuse=false;; esac
               print_ok "reuse -> $reuse" ;;
            0|"") break ;;
            *) print_error "无效选项" ;;
        esac
    done

    snell_psk_ok "$ver" "$psk" || { print_error "未保存 (PSK 不满足 v$ver 要求)"; return 1; }
    snell_tag_used "$tag" "$file" && { print_error "未保存 (tag $tag 已被占用)"; return 1; }

    local json new_port_changed=0
    json=$(snell_inbound_json "$tag" "$listen_ip" "$port" "$ver" "$psk" "$obfs" "$mode" "$users_json") || return 1
    old_json=$(cat "$file")
    write_config "$file" "$json" || return 1
    if ! sb_check; then
        printf '%s\n' "$old_json" > "$file"
        print_error "新配置未通过 sing-box check, 已还原原配置"
        return 1
    fi
    [[ "$port" != "$old_port" ]] && new_port_changed=1
    [[ "$tag" != "$old_tag" ]] && {
        cleanup_node_shares "$old_tag"
        rm -f "$SB_OUT_DIR/sb_client-$old_tag".* "$SB_OUT_DIR/sb_share-$old_tag".* \
              "$SB_OUT_DIR/share_tag-$old_tag.txt" "$SB_OUT_DIR/sb_meta-$old_tag".* 2>/dev/null
        [[ -n "$server_ip" ]] || server_ip=$(sb_addr_current)
    }
    cleanup_node_shares "$tag"
    sb_reload || print_warn "请确认服务状态"
    [[ "$ver" == "5" ]] && cver=4 || cver=6
    [[ -n "$server_ip" ]] || server_ip=$(sb_addr_current)
    snell_publish "$tag" "$server_ip" "$port" "$cver" "$psk" "$obfs" "$obfs_host" "$mode" "$reuse" "$ukey" || {
        print_error "客户端产物更新失败"; return 1; }
    (( new_port_changed )) && close_node_port "$old_port" "$old_tag"
    print_ok "节点已更新: $file (tag=$tag 端口=$port v$ver)"
    print_info "分享链接请到主菜单 3 重新生成, 或: bash conf/share.sh create $tag"
}

delete_config() {
    list_configs
    local num idx file tag fw_port
    read -r -p "输入要删除的编号: " num || { echo; return 0; }
    num=$(clean_input "$num"); [[ "$num" =~ ^[0-9]+$ ]] || { print_error "编号必须数字"; return 1; }
    read -r -p "确认删除编号 $num ($PROTO) 的节点? [y/N]: " dconfirm
    [[ "$(clean_input "$dconfirm")" =~ ^[yY] ]] || { print_warn "已取消"; return 0; }
    idx=$(printf "%02d" "$num"); file="$SB_CONFIG_DIR/$PROTO-$idx.json"
    [[ -f "$file" ]] || { print_error "编号不存在"; return 1; }
    tag=$(jq -r '.inbounds[0].tag // empty' "$file")
    fw_port=$(jq -r '.inbounds[0].listen_port // empty' "$file" 2>/dev/null)
    rm -f "$file" "$SB_OUT_DIR/sb_share-$tag".* "$SB_OUT_DIR/sb_share-$tag"-* \
          "$SB_OUT_DIR/sb_client-$tag".* "$SB_OUT_DIR/sb_client-$tag"-* \
          "$SB_OUT_DIR/share_tag-$tag.txt" \
          "$SB_OUT_DIR/sb_meta-$tag".* "$SB_OUT_DIR/sb_meta-$tag"-* 2>/dev/null
    [[ -n "$tag" ]] && cleanup_node_shares "$tag"
    [[ -n "$fw_port" ]] && close_node_port "$fw_port" "$tag"
    sb_check && sb_reload || print_warn "请手动确认服务状态"
    declare -F sb_regen_aggregate >/dev/null 2>&1 && sb_regen_aggregate
    declare -F sb_resync_cdn >/dev/null 2>&1 && sb_resync_cdn
    print_ok "已删除 $tag"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    case "${1:-}" in
        add) add_config ;;
        list) list_configs ;;
        edit) edit_config ;;
        del) delete_config ;;
        check) sb_check ;;
        *)
            while true; do
                print_title "Snell 节点管理 (sing-box 原生)"
                echo -e "${CYAN}1)${RESET} 添加节点"
                echo -e "${CYAN}2)${RESET} 列出节点"
                echo -e "${CYAN}3)${RESET} 修改节点"
                echo -e "${CYAN}4)${RESET} 删除节点"
                echo -e "${CYAN}0)${RESET} 返回"
                read -r -p "请选择: " c || { echo; exit 0; }
                case "$c" in
                    1) add_config ;;
                    2) list_configs ;;
                    3) edit_config ;;
                    4) delete_config ;;
                    0) break ;;
                    *) print_error "无效选项 $c" ;;
                esac
                read -r -p "按回车继续..." _ || { echo; exit 0; }
            done ;;
    esac
fi
