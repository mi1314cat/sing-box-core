#!/bin/bash
# ==============================================================
# vmess.sh — VMess 节点模块（transport 可选: ws / grpc / http / tcp裸）
# TLS 可选（真证书/自签 pin 或 no-tls）；Reality 由 reality.sh 全权处理
# CLI: bash vmess.sh [add|list|del]
# ==============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)/lib.sh"

PROTO="vmess"
CERT_DIR="$SB_ROOT/cert"
random_domain() { reality_random_domain; }

extract_cert_domain() {
    local crt="$1" dom=""
    command -v openssl >/dev/null && [[ -f "$crt" ]] && dom=$(openssl x509 -in "$crt" -noout -ext subjectAltName 2>/dev/null | grep -oE "DNS:[^,]+" | head -1 | cut -d: -f2)
    [[ -z "$dom" ]] && dom=$(basename "$crt" | sed -E 's/\.(crt|pem)$//; s/_cert$//; s/^cert-//')
    echo "$dom"
}

ask_cert() { # 输出: CERT_MODE|cert_file|key_file|cert_domain 到 stdout
    # ---- 非交互层 (SB_ARG_CERT) ----
    # kctl server node create --params 用: 有值就直接定证书方案, 不打印菜单、
    # 不读 stdin。值域与 schema 的 cert 枚举同源: none|self|real|reality。
    if sb_arg CERT >/dev/null; then
        local _m _dom _sd _cf _kf
        _m=$(sb_arg CERT); _dom=$(sb_arg DOMAIN || true)
        case "$_m" in
            none)
                echo "none|||" ;;
            reality)
                echo "reality|||${_dom:-}" ;;
            self)
                _sd="${_dom:-$(random_domain)}"
                [[ -n "$_sd" ]] || { print_error "无法生成自签域名"; return 1; }
                mkdir -p "$CERT_DIR"
                CERT_FILE="$CERT_DIR/cert-$_sd.crt"; KEY_FILE="$CERT_DIR/key-$_sd.key"
                if [[ ! -f "$CERT_FILE" ]]; then
                    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
                        -keyout "$KEY_FILE" -out "$CERT_FILE" -days 3650 \
                        -subj "/CN=$_sd" -addext "subjectAltName=DNS:$_sd" >/dev/null 2>&1
                fi
                [[ -s "$CERT_FILE" && -s "$KEY_FILE" ]] || {
                    print_error "自签证书生成失败: $CERT_FILE"; return 1; }
                echo "selfsign|$CERT_FILE|$KEY_FILE|$_sd" ;;
            real)
                _cf=$(sb_arg CERT_FILE || true); _kf=$(sb_arg KEY_FILE || true)
                [[ -f "$_cf" && -f "$_kf" ]] || {
                    print_error "SB_ARG_CERT=real 需要 SB_ARG_CERT_FILE / SB_ARG_KEY_FILE 指向已存在的文件"
                    return 1; }
                echo "real|$_cf|$_kf|${_dom:-$(extract_cert_domain "$_cf")}" ;;
            *)
                print_error "SB_ARG_CERT 非法: $_m (none|self|real|reality)"; return 1 ;;
        esac
        return 0
    fi
    # 批量 CDN: 必须真证书 (自签 Cloudflare 不接受; no-TLS 裸 ws 也走不了 CDN)
    if [[ "${SB_BATCH:-}" == "1" && "${SB_BATCH_CDN:-0}" == "1" ]]; then
        if sb_batch_cdn_pick_cert; then
            echo "real|$CERT_FILE|$KEY_FILE|$CERT_DOMAIN"
            return 0
        fi
        print_warn "批量 CDN: 未找到可用真证书, 退回 no-TLS (该节点只能直连)"
    fi
    echo "TLS 选项: 1) no-TLS(裸 ws) 2) 真证书 3) 自签(pin) 4) Reality (回车=1 no-TLS)" >&2
    # 批量生成 Reality 变体时由 batch 显式指定 (依赖应答串会因 safe_read 不消费
    # 队列而整体错位, 见 batch.sh 注释)。只替换交互输入, 复用下方原有分支。
    local c
    # 预置方案指定 Reality 时默认落在 4, 一路回车才是真正的一键生成。
    local def=1 def_hint=""
    case "${SB_PRESET_CERT:-}" in
        reality)  def=4; def_hint=" (预置方案指定 Reality)" ;;
        selfsign) def=3; def_hint=" (预置方案指定自签)" ;;
        # CDN 方案必须有真证书 (Cloudflare 不接受自签回源), 见 vless.sh 同处注释
        真证书|real) def=2; def_hint=" (CDN 方案必须有真证书, 请填 crt/key 路径)" ;;
    esac
    if [[ "${SB_FORCE_TLS_REALTY:-}" == "1" ]]; then c=4
    else
        echo -e "    ${MAGENTA}${def_hint}${RESET}" >&2
        read -r -p "选择 (回车=${def}): " c
        sb_batch_tls_override 2 c
        c=$(clean_input "$c"); [[ -z "$c" ]] && c=$def
    fi
    case "$c" in
        1) echo "none|||" ;;
        3)
            local d; d=$(safe_read "自签冒充域名" "$(random_domain)")
            mkdir -p "$CERT_DIR"
            CERT_FILE="$CERT_DIR/cert-$d.crt"; KEY_FILE="$CERT_DIR/key-$d.key"
            [[ -f "$CERT_FILE" ]] || openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
                -keyout "$KEY_FILE" -out "$CERT_FILE" -days 3650 -subj "/CN=$d" -addext "subjectAltName=DNS:$d" >/dev/null 2>&1
            echo "selfsign|$CERT_FILE|$KEY_FILE|$d"
            ;;
        4) echo "reality|||" ;;
        2)
            # 批量用 batch 入口选好的证书; 交互模式列出本机证书让你选
            if [[ -n "${SB_BATCH:-}" ]]; then
                sb_apply_batch_cert
            else
                pick_trusted_cert_verbose || { echo "none|||"; return 0; }
            fi
            echo "real|$CERT_FILE|$KEY_FILE|$CERT_DOMAIN"
            ;;
        *) echo "none|||" ;;
    esac
}

# 兼容既有调用名; 交互与非交互共用 ask_cert 一份实现。
ask_tls() { ask_cert; }

add_config() {
    print_title "新增 VMess 节点 ($PROTO-NN.json)"
    local listen_ip listen_port svc_if
    listen_port=$(safe_read_port)
    # 统一走 lib.sh 的传输抽象 (ws/grpc/http/httpupgrade/裸TCP), 与 VLESS、
    # Trojan 共用同一份实现 —— 之前 vmess 自带一套菜单, 少 httpupgrade,
    # 而且 4) tcp裸 靠 ttype="" 隐式表达, 新人很容易读成"应该写 type:tcp"。
    local ttype tpath svc
    # 预置方案: 同时决定传输层/流控/证书, 排在传输提问之前,
    # 后面的默认值和互斥拦截才拿得到决定权。
    sb_ask_preset vmess "Reality 预置方案"
    SB_PRESET_TR_HINT=$(sb_preset_transport_hint)
    sb_ask_transport
    sb_warn_reality_transport "$TR_TYPE"
    ttype="$TR_TYPE"; tpath="$TR_PATH"; svc="$TR_SVC"

    # 不用 read 解析: batch 模式会重定义 read 并无视 herestring (旧写法导致
    # Reality 变体静默退化成无 TLS)。这里用纯参数展开, 对 read 覆盖免疫。
    local _tls; _tls=$(ask_tls)
    CERT_MODE="${_tls%%|*}"; _tls="${_tls#*|}"
    CERT_FILE="${_tls%%|*}"; _tls="${_tls#*|}"
    KEY_FILE="${_tls%%|*}";  CERT_DOMAIN="${_tls#*|}"
    sb_warn_reality_transport "$TR_TYPE" "$CERT_MODE"
    # http 传输的 host 用证书域名 —— sing-box 用它做 Host 校验,
    # 不设会退化成 Host: www.example.com 并被自己的服务端拒掉 (bad host)
    [[ -z "$TR_HOST" ]] && TR_HOST="$CERT_DOMAIN"
      
    # 接入方式必须在证书与传输都定下来之后问:
    #   - 自签证书 Cloudflare 一定拒绝回源, 问 CDN 没有意义
    #   - 传输不是 ws/grpc/http 时也没有 CDN 可用
    # 而监听地址由它决定 (CDN+Nginx 必须只听 127.0.0.1), 所以放在这里。
    #
    # 以前 vmess 根本没有这一步: 开头就直接问监听地址, ACCESS_MODE 恒为空。
    # 而 sb_cdn_finalize 里 ${ACCESS_MODE:-cdn-nginx} 会默认按 CDN+Nginx 处理,
    # 于是任何 ws + 真证书的 vmess 节点都被悄悄改成只听 127.0.0.1、客户端连
    # CDN 域名 —— 但 nginx 里并没有对应的 location, 节点彻底连不上,
    # 界面上也看不出任何异常。比直接报错更难排查。
    # 值必须是 "yes"/"no": ask_access_mode 内部判断的是 [[ "$trusted" == "yes" ]]。
    # 传 "true" 永远匹配不上, 于是 CDN 选项根本不出现, ACCESS_MODE 恒为空 ——
    # 而 sb_cdn_finalize 里 ${ACCESS_MODE:-cdn-nginx} 会默认按 CDN+Nginx 处理,
    # 结果节点只听 127.0.0.1、客户端连 CDN 域名, 而 nginx 里什么都没有。
    local _trusted="no"
    [[ "${CERT_MODE:-}" == "real" && -n "$CERT_FILE" ]] && _trusted="yes"
    ACCESS_MODE=""
    ask_access_mode "$ttype" "$_trusted"
    # multiplex 仅 VMess/Trojan/VLESS/SS 支持; 服务端侧无 protocol 字段
    # flow (XTLS Vision) 是 VLESS 独有: sing-box 的 Trojan/VMess
    # outbound 选项里没有 flow 字段, 写了内核会直接报 unknown field。
    # 预置方案是按 Reality 场景设计的, 这里必须把 vision 剥掉, 否则
    # 用户选 ① 预置会得到一个连不上的节点。
    if [[ -n "${FLOW:-}" ]]; then
        print_warn "flow=xtls-rprx-vision 仅 VLESS 支持, 本协议已忽略"
        FLOW=""
    fi
    sb_ask_multiplex vmess server; local _mux=$(sb_mux_json_server)
    case "$ACCESS_MODE" in
        cdn)        listen_ip="0.0.0.0" ;;
        cdn-nginx)  listen_ip="127.0.0.1" ;;
        *)          listen_ip=$(ask_listen_addr) ;;
    esac
      
    local uuid; uuid=$(cat /proc/sys/kernel/random/uuid)
    # 赋空初值而不是只声明: 非 reality 形态下这两个变量不会走到赋值分支,
    # 而 PYGEN 的位置参数里要传 $REAL_PUB —— 只声明不赋值时, 任何以
    # `set -u` 跑的调用方 (批量脚本、自测脚本) 都会在这里
    # "REAL_PUB: unbound variable" 直接中断。
    local REAL_PRIV="" REAL_PUB=""
    if [[ "$CERT_MODE" == "reality" ]]; then
        . "$SB_OUT_DIR/reality-keys.json" 2>/dev/null || true
        [[ -f "$SB_OUT_DIR/reality-keys.json" ]] && REAL_PRIV=$(jq -r .private_key "$SB_OUT_DIR/reality-keys.json") && REAL_PUB=$(jq -r .public_key "$SB_OUT_DIR/reality-keys.json")
        [[ -z "$REAL_PRIV" ]] && { kp=$("$SB_BIN" generate reality-keypair); REAL_PRIV=$(echo "$kp"|grep -oP '^PrivateKey: \K.*'); REAL_PUB=$(echo "$kp"|grep -oP '^PublicKey: \K.*'); echo "{\"private_key\":\"$REAL_PRIV\",\"public_key\":\"$REAL_PUB\"}"|jq .>"$SB_OUT_DIR/reality-keys.json"; }
        local rnd; rnd="${CERT_DOMAIN:-}"; [[ -n "$rnd" ]] || rnd=$(reality_random_domain)
        local sid; sid=$(openssl rand -hex 8)
    fi
    local sid="${sid:-}"  # 保证 PYGEN 位置参数在非 reality 模式下也定义为空

    local idx file tag json
    # 节点名前缀: 必须在 tag 拼进 base 之前拿到 (否则前缀落不进配置 tag)
    sb_ask_server_name_hook
    idx=$(get_next_index "$PROTO"); file="$SB_CONFIG_DIR/$PROTO-$idx.json"; tag="${PROTO}${idx}"
    # 名字体现传输方式: ask_tls 决定 reality / selfsign / real / none
    case "${CERT_MODE:-none}" in
        reality)       SB_TAG_FORM="reality" ;;   # 名字延后到 ECH 之后再定
        selfsign|real) SB_TAG_FORM="tls" ;;
        *)             SB_TAG_FORM="plain" ;;
    esac

    local base
    # tag 必须在 base 展开**之前**算完: base 里的 "tag": "$tag" 是 heredoc
    # 展开时就固化的, 之后再改 $tag 不会反映到配置里。
    # (vless/trojan/hysteria2/tuic 都是"先算 tag, 后拼 base", 只有这里反了 ——
    #  症状是 CDN/ECH 节点的形态后缀写不进去, 名字停在 vmess01 看不出形态。)
    sb_resolve_tag "${SB_TAG_FORM:-plain}"
    tag=$(sb_tag_prefixed "$tag$(tag_form_suffix "${SB_TAG_FORM:-plain}" "$SB_TAG_EXTRA")")

    base=$(cat <<EOF
{
  "inbounds": [
    {
      "type": "vmess",
      "tag": "$tag",
      "listen": "$listen_ip",
      "listen_port": $listen_port,
      "users": [ { "name": "user", "uuid": "$uuid", "alterId": 0 } ]
    }
  ]
}
EOF
)
    # http 传输必须带 host: sing-box 用它做 Host 校验, 不设会退化成
    # Host: www.example.com, 被自己的服务端拒掉 (实测 bad host)
    local _trj; _trj=$(sb_transport_json_server "$ttype" "$tpath" "$svc" "$TR_HOST")
    # 裸 TCP: sing-box 里没有 "type":"tcp", 必须整个省略 transport 字段
    [[ -n "$_trj" ]] && base=$(echo "$base" | jq --argjson tr "$_trj" '.inbounds[0].transport=$tr')
    # sb_mux_json_server 返回的是**片段** ("multiplex": {...}), jq --argjson
    # 要求完整 JSON 值, 所以外面补一层 {} 再拆回去。
    [[ -n "$_mux" ]] && base=$(echo "$base" | jq --argjson mx "{$_mux}" '.inbounds[0] += $mx')
    # ECH 只在 CDN 模式问; 服务端把 ech 片段并进已有的 tls 对象

    case "$CERT_MODE" in
        real)
            base=$(echo "$base" | jq --arg c "$CERT_FILE" --arg k "$KEY_FILE" --arg d "$CERT_DOMAIN" --argjson a "$(sb_transport_alpn "$ttype")" '.inbounds[0].tls={"enabled":true,"server_name":$d,"alpn":$a,"certificate_path":$c,"key_path":$k}')
            ;;
        selfsign)
            base=$(echo "$base" | jq --arg c "$CERT_FILE" --arg k "$KEY_FILE" --argjson a "$(sb_transport_alpn "$ttype")" '.inbounds[0].tls={"enabled":true,"alpn":$a,"certificate_path":$c,"key_path":$k}')
            ;;
        reality)
            base=$(echo "$base" | jq --arg d "$rnd" --arg pk "$REAL_PRIV" --arg sid "$sid" '.inbounds[0].tls={"enabled":true,"server_name":$d,"reality":{"enabled":true,"handshake":{"server":$d,"server_port":443},"private_key":$pk,"short_id":[$sid]}}')
            ;;
    esac

    # ECH 必须放在 CERT_MODE 的 case **之后**: 那个分支是用 jq 整体替换
    # .inbounds[0].tls 的, 放前面会被冲掉。
    sb_ask_ech "$CERT_DOMAIN" "${ACCESS_MODE:-direct}" || return 1
    local _ech=$(sb_ech_json_server)
    [[ -n "$_ech" ]] && base=$(echo "$base" | jq --argjson ec "{$_ech}" '.inbounds[0].tls += $ec')
    backup_config config
    write_config "$file" "$base" || return 1
    if ! sb_check; then rm -f "$file"; print_error "已删除非法配置（现网未受影响）"; return 1; fi
    cleanup_node_shares "$tag"
    sb_reload || true

    # server对外IP / 客户端
    local server_ip; server_ip=$(ask_server_addr)
    # 节点名前缀: 紧跟地址选择问一次, 全部协议统一入口
    sb_ask_server_name_hook

    local DOM="$CERT_DOMAIN"; [[ "${CERT_MODE:-}" == "reality" ]] && DOM="$rnd"
    local pbk sidq urlsec secpin=""
    # CDN 节点只监听 127.0.0.1, 客户端连证书域名而非服务器 IP
    server_ip=$(sb_cdn_finalize "$file" "$server_ip")
    # CDN 只在 443 上提供服务; 沿用源站端口会得到连不通的 域名:源站端口
    sb_node_is_cdn "$file" && listen_port=443
    # ---- 分享链接: vmess:// 一律 base64(JSON), 且**末尾不追 #片段** ----
    #
    # 三条实测结论 (mihomo 1.19.32, 2026-10; 每一条的后果都是"整条订阅归零",
    # 而不是单条节点失效 —— 客户端把 provider 判成 0 节点, 好节点一起消失):
    #   ① 少了 "ps" 字段: mihomo 不把这一行当 vmess 链接,
    #      `convert v2ray subscribe error: format invalid`;
    #   ② 末尾追 "`#名字`": mihomo 把 #片段一起塞进 base64 解码 -> 解码失败
    #      -> 同样 0 节点。vless / trojan / hy2 等链接的 #片段是正常写法,
    #      **只有 vmess:// 特殊** (它的名字在 JSON 的 "ps" 里);
    #   ③ reality 形态原来写成 `vless://…encryption=aes-128-gcm…`:
    #      协议名本身就错 (服务端是 vmess inbound), 且 mihomo 直接
    #      `invaild vless encryption value: aes-128-gcm` -> 0 节点。
    # 所以这里: UUID 用标准字段 "id" (同时保留 "uuid", 老读法不受影响),
    #           名字进 "ps", 其余按 v2rayN 约定补齐, 链接**不加任何后缀**。
    local ps_name; ps_name=$(sb_tag_display "$tag")
    # grpc 的"路径"就是 service_name: v2ray/v2rayN 的 vmess JSON 约定把
    # service name 放在 path 字段里, 而 grpc 的 TR_PATH 是**空的** (服务名在
    # TR_SVC)。这里原来一律写 $tpath, 于是 vmess+gRPC 节点分享出去
    # service_name 为空 —— 客户端拿到必然连不上 (三个 grpc 预置方案全中)。
    local vpath="$tpath"; [[ "$ttype" == "grpc" ]] && vpath="$svc"
    local vjson
    if [[ "$CERT_MODE" == "reality" ]]; then
        pbk="$REAL_PUB"
        vjson=$(jq -c -n --arg ps "$ps_name" --arg add "$server_ip" --arg port "$listen_port" \
            --arg id "$uuid" --arg net "${ttype:-tcp}" --arg path "$vpath" \
            --arg host "${TR_HOST:-$DOM}" --arg sni "$rnd" --arg pbk "$pbk" --arg sid "$sid" \
            '{v:"2",ps:$ps,add:$add,port:$port,id:$id,uuid:$id,aid:"0",scy:"auto",security:"auto",
              net:$net,type:"none",host:$host,path:$path,tls:"reality",sni:$sni,fp:"chrome",
              pbk:$pbk,sid:$sid}')
    else
        # vmess:// 是 **base64 编码的 JSON payload**, 不像 vless:// 那样用
        # &query 明文。之前这里把 security/tls 硬编码成 "none"/"" ,
        # 再往 base64 串后面追加 &SNI=&pinSHA256= —— 那些字符落在 base64
        # 之外, 客户端解码 payload 时根本读不到: 选真证书的节点, 分享出来
        # 看上去仍是"裸 ws"。TLS 信息必须编进 JSON 本身。
        local vtls="" vsni=""
        case "$CERT_MODE" in
            real|selfsign)    vtls="tls" ;;
        esac
        [[ "$vtls" == "tls" ]] && vsni="$CERT_DOMAIN"
        vjson=$(jq -c -n --arg ps "$ps_name" --arg add "$server_ip" --arg port "$listen_port" \
            --arg id "$uuid" --arg net "${ttype:-tcp}" --arg path "$vpath" \
            --arg host "${TR_HOST:-$CERT_DOMAIN}" --arg tls "$vtls" --arg sni "$vsni" \
            --arg alpn "$(sb_transport_alpn "$ttype" | tr -d '[]\"' | cut -d, -f1)" \
            '{v:"2",ps:$ps,add:$add,port:$port,id:$id,uuid:$id,aid:"0",scy:"auto",security:"auto",
              net:$net,type:"none",host:$host,path:$path,tls:$tls,sni:$sni,alpn:$alpn}')
    fi
    url="vmess://$(printf '%s' "$vjson" | base64 -w0)"
    if [[ "$CERT_MODE" == "selfsign" ]]; then
        secpin=$(cert_spki_pin_base64 "$CERT_FILE")
    fi
    # 注意: **不要**在这里追加 "#$(sb_tag_display "$tag")" —— 见上面 ②。
    local utls_fp; utls_fp=$(ask_utls_fingerprint)
    export SB_UTLS_FP="$utls_fp"
    # 公共参数已在服务端那一步问过, 这里只渲染, 不重复提问。
    export SB_MUX_JSON=$(sb_mux_json_client)
    export SB_ECH_JSON=$(sb_ech_json_client)
    sb_ask_fragment "$CERT_MODE"; export SB_FRAG_JSON=$(sb_fragment_json_client)
    local fr_link; fr_link=$(sb_fragment_link_params)
    python3 - "$SB_OUT_DIR/sb_client-$tag.json" "$tag" "$server_ip" "$listen_port" "$uuid" "$CERT_MODE" "$CERT_DOMAIN" "$ttype" "$tpath" "$svc" "$secpin" "$REAL_PUB" "$sid" "$CERT_FILE" "$DOM" <<'PYGEN'
import json,sys,os
_,ofile,tag,srv,port,uuid,mode,domain,ttype,tpath,svc,pin,pbk,xsid,crt,dom2=sys.argv
ob={"type":"vmess","tag":tag,"server":srv,"server_port":int(port),"uuid":uuid,"alter_id":0}
# 裸 TCP 不写 transport —— sing-box 里没有 "tcp" 这个类型
if ttype=="ws": ob["transport"]={"type":"ws","path":tpath,"headers":{"Host":dom2,"User-Agent":os.environ.get("SB_UA","Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")}}
if ttype=="grpc": ob["transport"]={"type":"grpc","service_name":svc}
if ttype=="http": ob["transport"]={"type":"http","path":tpath,"host":[dom2]}
if ttype=="httpupgrade": ob["transport"]={"type":"httpupgrade","path":tpath,"host":dom2}
if mode=="real":
    sn = os.popen(f'openssl x509 -in {crt} -noout -ext subjectAltName 2>/dev/null | grep -oE "DNS:[^,]+" | head -1 | cut -d: -f2').read().strip()
    # ★ 这里原来是写死的 "insecure":True —— **真证书**分支也照写。
    #   后果: 拿着有效的 Let's Encrypt 证书, 客户端仍然不校验证书身份,
    #   中间人可以用自己签的证书冒充服务端。其余 6 个协议 (anytls/trojan/
    #   hysteria2/tuic/vless/naive) 都是条件化的, 只有 vmess 漏了。
    #   真证书 => 正常校验 (insecure 不写, sing-box 默认 false)。
    ob["tls"]={"enabled":True,"server_name": sn or domain,"utls":{"enabled":True,"fingerprint":os.environ.get("SB_UTLS_FP","chrome")}}
elif mode=="selfsign":
    ob["tls"]={"enabled":True,"insecure":True,"server_name":dom2,
               "certificate_public_key_sha256":pin,
               "utls":{"enabled":True,"fingerprint":os.environ.get("SB_UTLS_FP","chrome")}}
elif mode=="reality":
    ob["tls"]={"enabled":True,"server_name":dom2,"utls":{"enabled":True,"fingerprint":os.environ.get("SB_UTLS_FP","chrome")},
               "reality":{"enabled":True,"public_key":pbk,"short_id":xsid}}
# ECH 片段补 {} 才是完整 JSON 值
ej = os.environ.get("SB_ECH_JSON","")
if ej: ob["tls"].update(json.loads("{"+ej+"}"))
fj = os.environ.get("SB_FRAG_JSON","")
if fj: ob["tls"].update(json.loads("{"+fj+"}"))
# multiplex: 出站才有 protocol / 连接数 / 流数
mj = os.environ.get("SB_MUX_JSON","")
# 片段要补 {} 才是完整 JSON 值, 否则 json.loads 报 "Extra data"
if mj: ob.update(json.loads("{"+mj+"}"))
json.dump({"outbounds":[ob]},open(ofile,"w"),indent=2)
PYGEN
    echo "$url" | tee "$SB_OUT_DIR/sb_share-$tag.txt" | tail -1 >&2
    if [[ -n "$url" ]]; then
        grep -vF "$url" "$SB_OUT_DIR/sb_links-all.txt" 2>/dev/null > /tmp/l.$$ && mv /tmp/l.$$ "$SB_OUT_DIR/sb_links-all.txt"
        echo "$url" >> "$SB_OUT_DIR/sb_links-all.txt"
    fi
    echo "{\"tag\":\"$tag\",\"port\":$listen_port,\"mode\":\"$CERT_MODE\",\"path\":\"$tpath\",\"svc\":\"$svc\"}" | jq . > "$SB_OUT_DIR/sb_meta-$tag.json"
    # CDN 节点只监听 127.0.0.1, 源站端口不对外暴露, **不需要放行防火墙**;
    # 而且此时 listen_port 已被改成 443 (客户端侧端口), 直接拿去 open_port
    # 会给 443 加放行规则 —— 那是用户 nginx 的端口, 与节点无关。
    # 所以这里一律放行源站真实端口, 且 CDN 模式跳过。
    local _fw_port
    _fw_port=$(jq -r '.inbounds[0].listen_port // empty' "$file" 2>/dev/null)
    sb_node_is_cdn "$file" || open_port "$_fw_port"
    print_ok "VMess 节点添加完成: $file"
    # 重建聚合: 新节点不在 sb_client-all.json 里的话, 分享链接
    # (菜单3 / all-share URL) 下发的还是旧节点列表。
    declare -F sb_regen_aggregate >/dev/null 2>&1 && sb_regen_aggregate
      # 走 CDN 的节点, 客户端连的是域名:443, nginx 里必须有对应的 location。
      # 之前单协议路径**什么都不提示**, 节点看着生成成功, 却因为 nginx 没配而
      # 连不上, 用户完全无从查起。这里直接自动配好。
      [[ "${ACCESS_MODE:-}" == cdn* ]] && sb_cdn_autosetup
    gen_mihomo_yaml "$tag"

    # CDN 节点额外产出 .cdn 版产物 (连域名走 Cloudflare), 与直连版并存
    if sb_cdn_enabled "$file"; then
        cdn_node_gen_all "$tag" >/dev/null 2>&1 || true
    fi
}

list_configs() {
    print_title "$PROTO 配置"
    for f in "$SB_CONFIG_DIR"/$PROTO-*.json; do
        [[ -f "$f" ]] || continue
        local idx tag port uuid
        idx=$(basename "$f" .json | cut -d'-' -f2); tag="${PROTO}${idx}"
        port=$(jq -r '.inbounds[0].listen_port' "$f")
        uuid=$(jq -r '.inbounds[0].users[0].uuid' "$f")
        printf "%s) 端口:%s UUID:%s\n" "$idx" "$port" "$uuid" >&2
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
            print_title "VMess 节点管理"
            echo -e "${CYAN}1)${RESET} 添加\n${CYAN}2)${RESET} 列出\n${CYAN}3)${RESET} 删除\n${CYAN}0)${RESET} 返回"
            read -r -p "请选择: " c
            case "$(clean_input "$c")" in 1) add_config ;; 2) list_configs ;; 3) delete_config ;; 0) break ;; esac
            read -r -p "按回车继续..." _ || { echo; exit 0; }
        done ;;
    esac
fi
