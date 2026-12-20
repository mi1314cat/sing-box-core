#!/bin/bash
# ==============================================================
# install.sh — SB-Panel 一键入口
#   bash <(curl -Ls https://github.com/mi1314cat/sing-box-core/raw/refs/heads/main/install.sh)
# 职责: 获取项目 → 初始化 → 立即进入 sing-box.sh 管理面板
#       (所有交互/错误处理都在面板里, 本脚本只做"取码 + 环境 + 交接")
# 交互风格自 mi1314cat/xary-core xray-panel.sh (颜色/回车返回/编号菜单)
# ==============================================================
set -u
REPO="https://github.com/mi1314cat/sing-box-core"
SRV_ROOT="${SRV_ROOT:-/root/catmi/sing-box}"
CLI_ROOT="${CLI_ROOT:-/opt/sb-client}"
SRC_DIR="${SRC_DIR:-$SRV_ROOT/src-upstream}"
ROLLBACK_ARMED=0
ROLLBACK_DIR=""
NONINTERACTIVE=0
NO_PANEL=0
NO_SHARE=0
SKIP_DEPS=0
RED='\033[31m'; GREEN='\033[32m'; YELLOW='\033[33m'; BLUE='\033[36m'; PLAIN='\033[0m'
info(){ printf "${BLUE}[INFO] %s${PLAIN}\n" "$*"; }
ok(){   printf "${GREEN}[OK]   %s${PLAIN}\n" "$*"; }
warn(){ printf "${YELLOW}[WARN] %s${PLAIN}\n" "$*"; }
err(){  printf "${RED}[ERROR] %s${PLAIN}\n" "$*" >&2; }
die(){  err "$*"
    if [[ "${ROLLBACK_ARMED:-0}" == "1" && -n "${ROLLBACK_DIR:-}" ]]; then
        ewarn "安装失败，正在从备份回滚: $ROLLBACK_DIR"
        if restore_scripts "$ROLLBACK_DIR"; then
            ok "已回滚到安装前状态"
        else
            err "回滚不完整，请手工用备份覆盖: $ROLLBACK_DIR"
        fi
    fi
    printf "${RED}请根据上面的原因检查后重试。安装没有完成。${PLAIN}\n" >&2; exit 1; }

# 端口开关: 优先联动 catSafety(owner=sing-box); 无 catSafety 时走原有本地防火墙逻辑。
# install.sh 不依赖 lib.sh, 故自带一份。
# 注意：当前调用点仅用于 share-service TCP 端口；proto 默认 tcp，可按需传入 tcp|udp。
_FW_HINT_SHOWN=0
_FW_CS_SOURCED=0
_fw_catsafety_available() {
    command -v catSafety >/dev/null 2>&1 || [[ -f /opt/catSafety/api.sh ]]
}
_fw_catsafety_call() { # <open|close> <port> [proto]
    local action="$1" port="$2" proto="${3:-tcp}"
    if command -v catSafety >/dev/null 2>&1; then
        # v2 CLI：owner 在前
        catSafety port "$action" sing-box "$port" --proto "$proto"
        return $?
    fi
    if [[ -f /opt/catSafety/api.sh ]]; then
        if [[ "${_FW_CS_SOURCED:-0}" != "1" ]]; then
            # api.sh 是 source 型函数库（无 CLI 分发）
            # shellcheck disable=SC1091
            . /opt/catSafety/api.sh >/dev/null 2>&1 || return 1
            _FW_CS_SOURCED=1
        fi
        case "$action" in
            open)  catsafety_open  sing-box "${proto}:${port}" ;;
            close) catsafety_close sing-box "${proto}:${port}" ;;
            *) return 1 ;;
        esac
        return $?
    fi
    return 127
}
_fw_no_catsafety_hint() {
    if [[ "${_FW_HINT_SHOWN:-0}" != "1" ]]; then
        warn "未检测到 catSafety，已回退到本机防火墙命令（建议安装 catSafety 统一管理端口）"
        _FW_HINT_SHOWN=1
    fi
}

_open_port_local() { # <port> [proto]
    local port="$1" proto="${2:-tcp}"
    if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw allow "$port/$proto" >/dev/null 2>&1 || return 1
    elif command -v firewall-cmd >/dev/null && firewall-cmd --state 2>/dev/null | grep -q running; then
        firewall-cmd --zone=public --add-port="$port/$proto" --permanent >/dev/null 2>&1 || return 1
        firewall-cmd --reload >/dev/null 2>&1
    elif command -v iptables >/dev/null; then
        iptables -C INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null \
            || iptables -I INPUT -p "$proto" --dport "$port" -j ACCEPT
    else
        return 1   # 没有防火墙工具: 不算失败, 但也无法保证对外
    fi
    return 0
}
_close_port_local() { # <port> [proto]
    local port="$1" proto="${2:-tcp}"
    if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw delete allow "$port/$proto" >/dev/null 2>&1 || return 1
    elif command -v firewall-cmd >/dev/null && firewall-cmd --state 2>/dev/null | grep -q running; then
        firewall-cmd --zone=public --remove-port="$port/$proto" --permanent >/dev/null 2>&1 || return 1
        firewall-cmd --reload >/dev/null 2>&1
    elif command -v iptables >/dev/null; then
        iptables -D INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null || return 1
    else
        return 1
    fi
    return 0
}

open_port() { # <port> [proto]
    local port="$1" proto="${2:-tcp}"
    # 登记到 .fw-ports, 供卸载时按清单清理 (不扫全表, 避免误删系统规则)
    if [[ -n "${SRV_ROOT:-}" ]]; then
        mkdir -p "$SRV_ROOT" 2>/dev/null
        grep -qxF "$port" "$SRV_ROOT/.fw-ports" 2>/dev/null || echo "$port" >> "$SRV_ROOT/.fw-ports" 2>/dev/null || true
    fi
    if _fw_catsafety_available; then
        if _fw_catsafety_call open "$port" "$proto"; then
            return 0
        fi
        warn "catSafety 放行端口失败: ${port}/${proto} (owner=sing-box)；请检查 catSafety 状态后重试"
        return 1
    fi
    _fw_no_catsafety_hint
    _open_port_local "$port" "$proto"
}
close_port() { # <port> [proto]
    local port="$1" proto="${2:-tcp}"
    if _fw_catsafety_available; then
        if _fw_catsafety_call close "$port" "$proto"; then
            return 0
        fi
        warn "catSafety 关闭端口失败: ${port}/${proto} (owner=sing-box)；请检查 catSafety 状态后重试"
        return 1
    fi
    _fw_no_catsafety_hint
    _close_port_local "$port" "$proto"
}


# ---------- 客户端下载代理 ----------
# curl 本身支持 http_proxy/https_proxy, 但很多机器把代理只写在
# /etc/profile.d/ 下, 而非登录 shell (ssh host 'cmd'、面板内执行、定时任务)
# 不加载该文件 —— 结果本机明明开着代理, 内核/UI 下载却走直连直到超时。
#
# 处理原则:
#   1. 用户显式设过 http_proxy/https_proxy -> 原样用, 不干预
#   2. 否则探测本机常见代理端口, 列出可用的让用户选
#   3. 默认是直连; 没探测到任何代理时不打扰用户
#   4. 非交互 (无 TTY, 管道/cron) 不提问, 静默直连
# 只用于客户端安装路径; 服务端不需要, 故不放在 lib.sh。
SB_PROXY_CANDS=()

sb_proxy_scan() { # 探测本机可用 HTTP 代理, 结果放进 SB_PROXY_CANDS
    SB_PROXY_CANDS=()
    [[ -n "${https_proxy:-}${http_proxy:-}" ]] && return 0
    local host port code
    for host in 127.0.0.1 localhost; do
        for port in 7890 7891 7897 10808 10809 8080 8118 1080 1081 20171 33211; do
            (exec 3<>"/dev/tcp/$host/$port") 2>/dev/null || continue
            exec 3<&- 2>/dev/null; exec 3>&- 2>/dev/null
            code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 \
                   --proxy "http://$host:$port" https://github.com/ 2>/dev/null)
            # 1xx~4xx 都算可用 (GitHub 会 3xx 重定向); 000 才是不可用
            [[ "$code" =~ ^[1-4] ]] || continue
            SB_PROXY_CANDS+=("http://$host:$port")
        done
    done
    return 0
}

sb_proxy_apply() { # $1 = 代理地址; 空 = 直连
    if [[ -n "$1" ]]; then
        export http_proxy="$1" https_proxy="$1" all_proxy="$1"
        export no_proxy="127.0.0.1,localhost,::1${no_proxy:+,$no_proxy}"
    fi
}

sb_pick_proxy() { # 安装时让用户选下载通道; 默认直连
    # 非交互模式绝不提问 (也不能被 TTY 探测绕进去)
    if (( ${NONINTERACTIVE:-0} )); then return 0; fi
    # 已显式配置: 不打扰
    if [[ -n "${https_proxy:-}${http_proxy:-}" ]]; then
        info "下载通道: 环境变量 ${https_proxy:-$http_proxy}"
        return 0
    fi
    sb_proxy_scan
    (( ${#SB_PROXY_CANDS[@]} == 0 )) && return 0   # 没代理 -> 静默直连
    # 非交互: 静默直连
    [[ -t 0 ]] || return 0
    warn "检测到本机可用代理 (内核/UI 将从 GitHub 下载):"
    local i c
    for i in "${!SB_PROXY_CANDS[@]}"; do
        printf "  %d) 使用 %s\n" "$((i+1))" "${SB_PROXY_CANDS[$i]}" >&2
    done
    printf "  0) 不使用代理, 直连 (默认)\n" >&2
    local c=""
    read -r -p "请选择下载通道 [0-${#SB_PROXY_CANDS[@]}, 默认 0]: " c || c=""
    c="${c// /}"
    if [[ "$c" =~ ^[1-9][0-9]*$ ]] && (( c >= 1 && c <= ${#SB_PROXY_CANDS[@]} )); then
        sb_proxy_apply "${SB_PROXY_CANDS[$((c-1))]}"
        ok "下载通道: ${SB_PROXY_CANDS[$((c-1))]}"
    else
        ok "下载通道: 直连"
    fi
    return 0
}

deps_check() {
    local miss=() b
    for b in curl git jq openssl python3 tar; do command -v "$b" >/dev/null 2>&1 || miss+=("$b"); done
    (( ${#miss[@]} > 0 )) || return 0
    info "安装依赖: ${miss[*]}"
    if command -v apt-get >/dev/null; then apt-get update -qq >/dev/null 2>&1; apt-get install -y --no-install-recommends "${miss[@]}" >/dev/null 2>&1
    elif command -v dnf >/dev/null; then dnf install -y "${miss[@]}" >/dev/null 2>&1
    elif command -v apk >/dev/null; then apk add --no-cache "${miss[@]}" >/dev/null 2>&1
    else err "未识别包管理器, 手动安装: ${miss[*]}"; return 1; fi
    ok "依赖就绪"
}

# 静默拉取源码; 失败保留简短真实错误; 返回 10 = "已最新"
fetch() {
    if [[ -d "$SRC_DIR/.git" ]]; then
        info "更新管理脚本"
        if git -C "$SRC_DIR" fetch -q origin main 2>/dev/null; then
            if [[ "$(git -C "$SRC_DIR" rev-parse HEAD)" == "$(git -C "$SRC_DIR" rev-parse FETCH_HEAD)" ]]; then
                ok "当前已是最新版本"; return 10
            fi
            git -C "$SRC_DIR" reset -q --hard FETCH_HEAD || die "更新失败"
            ok "管理脚本已更新 ($(git -C "$SRC_DIR" rev-parse --short HEAD))"
            return 0
        else
            die "无法从 GitHub 获取最新脚本 (检查网络)"
        fi
    else
        info "获取 Sing-box 管理脚本"
        git clone -q --depth 1 "$REPO" "$SRC_DIR" 2>/dev/null || {
            curl -fsSL --max-time 120 "https://github.com/mi1314cat/sing-box-core/archive/refs/heads/main.tar.gz" -o /tmp/sbcore.tar.gz 2>/dev/null \
                && mkdir -p "$SRC_DIR" \
                && tar -xzf /tmp/sbcore.tar.gz -C "$SRC_DIR" --strip-components=1 2>/dev/null \
                || die "无法从 GitHub 获取脚本 (请检查网络连接后重试)"
        }
        ok "Sing-box 管理脚本"
    fi
}

server_ver() { "$SRV_ROOT/sing-box" version 2>/dev/null | head -1 | awk '{print $3}'; }

config_ok() { SB_ROOT="$SRV_ROOT" bash "$SRV_ROOT/sing-box.sh" check >/dev/null 2>&1; }

status_block() {
    local srvSta=$( [[ -d /run/systemd/system ]] && systemctl is-active sing-box 2>/dev/null|| echo inactive)
    local st="未运行"; [[ "$srvSta" == "active" ]] && st="运行"
    local ver; ver=$(server_ver); [[ -z "$ver" && -f "$CLI_ROOT/core/sing-box" ]] && ver=$("$CLI_ROOT/core/sing-box" version 2>/dev/null|head -1|awk '{print $3}')
    local cn; cn=$(ls "$SRV_ROOT"/config/*.json 2>/dev/null | grep -cv '^-')
    local sver; sver=$(cat "$SRV_ROOT/VERSION" 2>/dev/null | tr -d '[:space:]')
    printf "Sing-box 状态: %s%s%s   内核: %s%s%s   面板: %s%s%s   配置目录: %s   节点数: %s%s\n" \
        "$([[ $st == 运行 ]] && echo "$GREEN" || echo "$RED")" "$st" "$PLAIN" "$GREEN" "${ver:--}" "$PLAIN" \
        "$BLUE" "${sver:--}" "$PLAIN" "$SRV_ROOT" "$GREEN" "${cn:-0}"
    # service 状态行 (参考 xray 风格)
    [[ -d /run/systemd/system ]] && printf "服务(systemd): %s%s%s\n" "$([[ $(systemctl is-enabled sing-box 2>/dev/null) == enabled ]] && echo $GREEN已启用 || echo $YELLOW未启用)" "$PLAIN" ""
}

# 提示走 stderr 的版本: 供 stdout 被 $(...) 捕获的函数 (backup_scripts 返回
# 备份目录路径) 内部使用 —— 往 stdout 打提示会被当成路径的一部分吞掉。
ewarn(){ printf "${YELLOW}[WARN] %s${PLAIN}\n" "$*" >&2; }

# 原子替换一个可执行脚本: 先写同目录临时文件, 再 rename。
# bash 是边执行边读脚本文件的, 原地 cp 覆盖一个**正在运行**的脚本会让它读到
# 半截内容 ("unexpected end of file")。rename 原子, 读者要么看到旧的整个文件,
# 要么看到新的整个文件。临时文件必须与目标同目录 (同一文件系统) 才能 rename。
put_atomic() { # $1=源  $2=目标
    local s="$1" d="$2" t
    t="$(dirname "$d")/.$(basename "$d").new.$$"
    cp -f "$s" "$t" 2>/dev/null || { rm -f "$t" 2>/dev/null; return 1; }
    chmod +x "$t" 2>/dev/null
    mv -f "$t" "$d" 2>/dev/null   || { rm -f "$t" 2>/dev/null; return 1; }
    return 0
}

# ---------- kctl.sh: 仓库根的分发文件, 装在**安装根**而不是 src 下 (V-00) ----------
#
# 独立复核结论 (Beam Contributor): mihomo (b17a14c) 与 xray (9ae8e8f) 都已经把
# 仓库根的 kctl.sh 纳入安装/升级链, **只有 sing-box 没有** —— rsync_files 只发
# src/conf/.、src/sing-box.sh、VERSION, 仓库根的 kctl.sh 从不落到 $SRV_ROOT。
# 后果不是"少个文件": PCC 的 kernelcli 在这台机器上找不到 kctl, Core CLI 通道
# 整条不可用 (V-00 对 sing-box 一直没关)。
#
# kctl.sh 不能照抄其它文件的落地方式, 三条是硬约束:
#   1) 不能原地 `cp -f` 覆盖: 它可能**正被 PCC 调用** (bash 边读边执行), 覆盖
#      一半就等于给对面一个截断的脚本 —— 必须同目录临时文件 + rename(2)。
#   2) 失败绝不能让安装/更新失败: kctl 是可选通道, 面板和内核都不依赖它。
#   3) 失败绝不删已存在的旧 kctl: 装不上新的就留着旧的, 不能"新旧都没有"。
# 落地前过两道闸: bash -n (语法) + shebang (内容), 挡住 HTML 错误页/半截包。
KCTL_FILE="kctl.sh"
KCTL_MODE="0755"

kctl_land(){ # $1=源文件 $2=安装根 -> 0 落地成功 / 1 没落成 (调用方只 warn)
    local src="${1:-}" root="${2:-}" dest tmp
    [[ -n "${root:-}" && -f "$src" ]] || return 1
    bash -n "$src" 2>/dev/null \
        || { warn "$KCTL_FILE 语法检查未通过, 保留已安装的旧版本"; return 1; }
    [[ "$(head -c 64 "$src" 2>/dev/null | head -1)" == "#!"* ]] \
        || { warn "$KCTL_FILE 内容不像脚本 (缺 shebang), 保留已安装的旧版本"; return 1; }
    mkdir -p "$root" 2>/dev/null \
        || { warn "$KCTL_FILE 安装失败 ($root 建不出来), 保留已安装的旧版本"; return 1; }
    dest="$root/$KCTL_FILE"
    # 已经一模一样就别再落一遍 (每次进面板/每次热更新都会走到这里, 白白刷一行
    # "已就位" 只会让真正发生的变化被淹掉)。顺手把权限修回 0755。
    if [[ -f "$dest" ]] && cmp -s "$src" "$dest" 2>/dev/null; then
        [[ -x "$dest" ]] || chmod "$KCTL_MODE" "$dest" 2>/dev/null
        return 0
    fi
    tmp="$root/.$KCTL_FILE.new.$$"
    cp -f "$src" "$tmp" 2>/dev/null \
        || { rm -f "$tmp" 2>/dev/null; warn "$KCTL_FILE 写入失败, 保留已安装的旧版本"; return 1; }
    chmod "$KCTL_MODE" "$tmp" 2>/dev/null \
        || { rm -f "$tmp" 2>/dev/null; warn "$KCTL_FILE 设权限失败, 保留已安装的旧版本"; return 1; }
    mv -f "$tmp" "$dest" 2>/dev/null \
        || { rm -f "$tmp" 2>/dev/null; warn "$KCTL_FILE 落地失败, 保留已安装的旧版本"; return 1; }
    ok "kctl 已就位: $dest  (bash kctl.sh version --json)"
    return 0
}

# 把 kctl.sh 落到安装根。源优先级与其它文件一致:
#   1) 本地源码缓存 $SRC_DIR/kctl.sh —— 三条取码路径 (git clone / git reset /
#      tarball 整包解压) 都是整仓落地, 所以这一份就是"整包/逐文件都覆盖"的落点;
#   2) 缓存里没有 (老镜像的整包没带这个文件) 时, 按仓库根裸文件再拉一次。
# 无论如何都只用退出码告诉调用方, 不 die。
kctl_sync(){ # $1=安装根 -> 0 落地成功 / 1 没落成
    local root="${1:-}" tmp
    if [[ -f "$SRC_DIR/$KCTL_FILE" ]]; then
        kctl_land "$SRC_DIR/$KCTL_FILE" "$root"
        return $?
    fi
    tmp="$(mktemp)" || return 1
    # 超时压到 30s: 这条回退只在"老镜像整包里没带 kctl"时才会走, 不能因为它
    # 让每次进面板都干等满 60 秒。
    if curl -fsSL --connect-timeout 8 --max-time 30 -H 'Cache-Control: no-cache' \
         "$REPO/raw/refs/heads/main/$KCTL_FILE" -o "$tmp" 2>/dev/null && [[ -s "$tmp" ]]; then
        kctl_land "$tmp" "$root"
        local rc=$?
        rm -f "$tmp" 2>/dev/null
        return $rc
    fi
    rm -f "$tmp" 2>/dev/null
    warn "$KCTL_FILE 拉取失败, 本次跳过 (已安装的旧版本原样保留)"
    return 1
}

# 只用本地缓存刷新 (不联网)。面板里的「更新管理脚本」会把 $SRC_DIR reset 到最新,
# 但面板是独立进程、只拷 src/**, 碰不到仓库根的 kctl.sh —— 所以退出面板后由
# 这里补一次。面板没更新过时 $SRC_DIR 与已装版本一致, 这次 reload 是幂等的空转。
kctl_refresh(){ # 0=已刷新或本来就一致 / 1=刷新失败(只 warn, 不返回给调用方)
    [[ -f "$SRC_DIR/$KCTL_FILE" ]] || return 0
    kctl_land "$SRC_DIR/$KCTL_FILE" "$SRV_ROOT"
}

# ---------- 无交互预设安装产物 (install-preset.sh / presets/ / tools/) ----------
#
# 它们和 kctl.sh 一样不在 src/ 下, rsync_files/do_server 的 cp 覆盖不到。
# 全新安装与自动更新都必须把它们落到安装根, 否则重装后 install-preset.sh
# 不存在, PCC 的"按预设安装"落不了地。文件清单只在这里维护一份:
#   安装(do_server) / 更新(rsync_files) / 备份(backup_scripts) / 回滚(restore_scripts)
# 都读它, 避免四处漂移。
DIST_ROOT_FILES=(
    "install-preset.sh"
    "presets/defaults.conf"
    "presets/profiles.conf"
    "tools/check_preset_install.sh"
    "tools/check_preset_cli.sh"
)

# 从 $SRC_DIR 落一份到安装根。0=全部成功; 1=有缺文件或写入失败 (调用方决定 die/回滚)
dist_root_sync(){ # $1=安装根
    local root="${1:-}" rel src dst mode tmp rc=0
    [[ -n "$root" ]] || return 1
    for rel in "${DIST_ROOT_FILES[@]}"; do
        src="$SRC_DIR/$rel"
        dst="$root/$rel"
        if [[ ! -f "$src" ]]; then
            warn "更新源缺少 $rel (无交互预设安装不完整)"
            rc=1; continue
        fi
        case "$rel" in *.sh) mode=0755 ;; *) mode=0644 ;; esac
        if [[ -f "$dst" ]] && cmp -s "$src" "$dst" 2>/dev/null; then
            [[ "$mode" == "0755" ]] && { [[ -x "$dst" ]] || chmod 0755 "$dst" 2>/dev/null; }
            continue
        fi
        mkdir -p "$(dirname "$dst")" 2>/dev/null || { rc=1; continue; }
        tmp="$(dirname "$dst")/.$(basename "$dst").new.$$"
        if cp -f "$src" "$tmp" 2>/dev/null \
           && chmod "$mode" "$tmp" 2>/dev/null \
           && mv -f "$tmp" "$dst" 2>/dev/null; then
            :
        else
            rm -f "$tmp" 2>/dev/null
            warn "落地失败: $rel"
            rc=1
        fi
    done
    return $rc
}

# ---------- 客户端文件 (V-79) ----------
# `VERSION` 是 src/ 全部文件的内容哈希, 其中包含 src/client/*。所以
# "哈希里有的文件" 必须能随热更新落地 —— 否则客户端侧的修复永远送不到
# 已装机器 (/usr/local/bin/sb-client 一直是旧版), 而版本号坚称"已是最新"。
#
# 客户端落点跟服务端完全不同, 按安装布局 (do_client) 分别处理:
#   src/client/client.sh     -> /usr/local/bin/sb-client
#   src/client/to_sb.py      -> $CLI_ROOT/share-state/to_sb.py
#   src/client/sub_server.py -> $CLI_ROOT/share-state/sub_server.py
# 这两个落点只在"装过客户端"的机器上存在; 纯服务端机器上什么都不做, 也不报错
# (只有客户端装了才热更客户端 —— 不凭空在服务端机器上创建 /opt/sb-client)。
sync_client() {
    local have=0 f
    SB_CLIENT_HOT=""
    [[ -f /usr/local/bin/sb-client ]] && have=1
    [[ -d "$CLI_ROOT/share-state" ]]  && have=1
    (( have )) || return 0            # 没装客户端: 正常跳过, 不是失败

    [[ -d "$SRC_DIR/src/client" ]] \
        || { warn "本机装过客户端, 但更新源缺少 src/client, 已中止本次更新"; return 1; }

    if [[ -f /usr/local/bin/sb-client ]]; then
        [[ -f "$SRC_DIR/src/client/client.sh" ]] \
            || { warn "更新源缺少 src/client/client.sh, 已中止本次更新"; return 1; }
        put_atomic "$SRC_DIR/src/client/client.sh" /usr/local/bin/sb-client \
            || { warn "客户端面板 sb-client 落地失败 (/usr/local/bin 不可写?), 已中止本次更新"; return 1; }
    fi

    if [[ -d "$CLI_ROOT/share-state" ]]; then
        for f in to_sb.py sub_server.py; do
            [[ -f "$SRC_DIR/src/client/$f" ]] \
                || { warn "更新源缺少 src/client/$f, 已中止本次更新"; return 1; }
            cp -f "$SRC_DIR/src/client/$f" "$CLI_ROOT/share-state/$f" \
                || { warn "客户端 $f 落地失败 ($CLI_ROOT/share-state 不可写?), 已中止本次更新"; return 1; }
        done
        chmod +x "$CLI_ROOT/share-state/sub_server.py" 2>/dev/null || true
    fi
    # 只置标记, 不在这里报成功: 后面 VERSION 还可能写失败, 那时这次更新就是
    # 失败的, 不能先给用户看一行 "已热更新"。
    SB_CLIENT_HOT=1
    return 0
}

# ---------- 落地: 源码缓存 -> 运行目录 ----------
# 返回 0 = 每个文件都真正落到了位; 非 0 = 有文件没落地, 调用方**必须**回滚。
#
# V-78: 以前每个 cp 都带 2>/dev/null 且完全不看退出码, 而 VERSION 又是最后写的。
#   conf 复制失败但 VERSION 写成功 -> 机器记住新哈希、脚本还是旧的 -> 下次进门
#   判"已是最新" -> 永久不重试, 而且看起来一切正常。所以现在:
#     1. 逐个检查 cp 退出码, 任何一个失败立刻中止 (返回非 0, 由调用方回滚);
#     2. VERSION 最后写, 且只有前面全部成功之后才写 —— 它是"这批文件已完整
#        落地"的承诺, 不是"更新开始了"的通知;
#     3. VERSION 写临时文件再 rename (原子), 且写后回读校验, 不会出现
#        "截断的哈希" 或 "新哈希 + 旧文件"。
rsync_files() {
    [[ -d "$SRC_DIR/src/conf" ]] \
        || { warn "更新源缺少 src/conf, 已中止本次更新"; return 1; }
    cp -rf "$SRC_DIR/src/conf/." "$SRV_ROOT/conf/" \
        || { warn "服务端 conf/ 落地失败 (磁盘满? 权限?), 已中止本次更新"; return 1; }

    [[ -f "$SRC_DIR/src/sing-box.sh" ]] \
        || { warn "更新源缺少 src/sing-box.sh, 已中止本次更新"; return 1; }
    cp -f "$SRC_DIR/src/sing-box.sh" "$SRV_ROOT/sing-box.sh" \
        || { warn "面板脚本 sing-box.sh 落地失败, 已中止本次更新"; return 1; }
    chmod +x "$SRV_ROOT/sing-box.sh" "$SRV_ROOT/conf/"*.sh 2>/dev/null || true
    [[ -x "$SRV_ROOT/sing-box.sh" ]] \
        || warn "sing-box.sh 缺少可执行位 (内容已更新, 不影响 bash 调用)"

    # 客户端文件 (哈希里有, 就必须能落地)
    sync_client || return 1

    # 无交互预设安装的根分发文件 (不在 src/ 下, 上面的 cp 覆盖不到) —— 缺了
    # 同样算这次更新不完整, 由调用方回滚。
    dist_root_sync "$SRV_ROOT" \
        || { warn "无交互预设安装文件落地失败, 已中止本次更新"; return 1; }

    # kctl.sh (V-00): 它不在 src/ 下, 上面的 cp 一个都覆盖不到 —— 必须单独原子
    # 落地。**失败只 warn**: kctl 是可选通道, 不能因为它让整次热更新回滚;
    # 落地失败时旧 kctl 原样保留 (kctl_land 从不先删旧文件)。
    kctl_sync "$SRV_ROOT" || true

    # ★ VERSION 最后写
    [[ -f "$SRC_DIR/VERSION" ]] \
        || { warn "更新源缺少 VERSION, 已中止本次更新"; return 1; }
    rm -f "$SRV_ROOT"/.VERSION.new.* 2>/dev/null   # 清掉上次被 kill 留下的临时文件
    local vt="$SRV_ROOT/.VERSION.new.$$"
    cp -f "$SRC_DIR/VERSION" "$vt" 2>/dev/null \
        || { rm -f "$vt" 2>/dev/null; warn "VERSION 写入失败 ($SRV_ROOT 不可写?), 已中止本次更新"; return 1; }
    mv -f "$vt" "$SRV_ROOT/VERSION" 2>/dev/null \
        || { rm -f "$vt" 2>/dev/null; warn "VERSION 替换失败, 已中止本次更新"; return 1; }

    # 回读校验: 版本号必须等于本次下发的源码版本, 否则不承认这次更新
    local vs vd
    vs=$(tr -d '[:space:]' < "$SRC_DIR/VERSION" 2>/dev/null)
    vd=$(tr -d '[:space:]' < "$SRV_ROOT/VERSION" 2>/dev/null)
    if [[ -z "$vd" || "$vs" != "$vd" ]]; then
        warn "VERSION 落地后校验不一致 (源 '${vs}' / 本地 '${vd}'), 已中止本次更新"
        return 1
    fi

    ok "服务端脚本已热更新"
    [[ -n "${SB_CLIENT_HOT:-}" ]] && ok "客户端脚本已热更新"
    return 0
}

# ==================== 进入面板前的自动更新 ====================
#
# 目标: 每次用 `bash <(curl -Ls .../install.sh)` 进面板时自动比对 GitHub,
#       有新版就静默更新, 不用再手动输 u。
#
# 铁律: **任何情况下都不能把人挡在面板外面**。
#   fetch() 网络失败会 die 直接退出整个脚本 —— 自动更新绝不能走那条路:
#   GitHub 连不上只是"这次没更新成", 用本地版本继续才是对的。所以这里用
#   fetch_soft, 它只返回状态码, 从不退出。
#   状态码: 0=已更新  10=已是最新  2=取不到(网络/仓库)  3=取到了但落地失败
#
fetch_soft() {
    local cur new
    # ---- 版本探针 (VERSION 文件, 内容哈希) ----
    # 老用户 (tarball/无 .git) 以前每次都整包重下, 而且没有"是不是最新"的判据。
    # 现在先取一个几字节的 VERSION 比一下: 相同就 10 (已是最新), 一个文件都不用下。
    local v_cur v_rem
    v_cur=$(cat "$SRV_ROOT/VERSION" 2>/dev/null | tr -d '[:space:]')
    if [[ -n "$v_cur" ]]; then
        v_rem=$(curl -fsSL --max-time 8 "$REPO/raw/refs/heads/main/VERSION" 2>/dev/null | tr -d '[:space:]')
        if [[ -n "$v_rem" && "$v_cur" == "$v_rem" ]]; then
            return 10
        fi
    fi
    if [[ -d "$SRC_DIR/.git" ]]; then
        git -C "$SRC_DIR" fetch -q --depth 1 origin main 2>/dev/null || return 2
        cur=$(git -C "$SRC_DIR" rev-parse HEAD 2>/dev/null)
        new=$(git -C "$SRC_DIR" rev-parse FETCH_HEAD 2>/dev/null)
        [[ -z "$cur" || -z "$new" ]] && return 2
        [[ "$cur" == "$new" ]] && return 10
        git -C "$SRC_DIR" reset -q --hard "$new" 2>/dev/null || return 3
        return 0
    fi
    # 没有源码缓存 (tarball 装的老用户): 重新取一份
    git clone -q --depth 1 "$REPO" "$SRC_DIR" 2>/dev/null \
      || { curl -fsSL --max-time 90 "$REPO/archive/refs/heads/main.tar.gz" -o /tmp/sbcore.tar.gz 2>/dev/null \
           && mkdir -p "$SRC_DIR" \
           && tar -xzf /tmp/sbcore.tar.gz -C "$SRC_DIR" --strip-components=1 2>/dev/null; } \
      || return 2
    [[ -f "$SRC_DIR/src/conf/lib.sh" ]] || return 2
    return 0
}

# 备份当前脚本, 供更新失败时回滚。静默更新必须留退路 —— 自动改自己的代码,
# 万一新版有问题, 没有备份就只能靠用户手工抢救了。
#
# V-77: VERSION 必须一起备份。rsync_files 会把新 VERSION 写进 $SRV_ROOT, 若
#   回滚时只还原脚本不还原版本号, 就得到"脚本是旧的 + 版本号是新的" -> 下次
#   进门判"已是最新" -> 这次没装成功的更新**永不重试**。回滚必须整份回滚。
# 输出: stdout 只打印备份目录 (供 bak=$(backup_scripts) 捕获), 提示一律走 stderr。
backup_scripts() {
    local b="$SRV_ROOT/backup/scripts-$(date +%Y%m%d-%H%M%S)" rc=0 f
    mkdir -p "$b" 2>/dev/null || { printf ''; return 1; }
    cp -rf "$SRV_ROOT/conf" "$b/"       2>/dev/null || { ewarn "备份 conf/ 失败";        rc=1; }
    cp -f  "$SRV_ROOT/sing-box.sh" "$b/" 2>/dev/null || { ewarn "备份 sing-box.sh 失败"; rc=1; }
    # 版本号 (没有 VERSION 的老机器就不备份, 回滚时会删掉新写入的)
    if [[ -f "$SRV_ROOT/VERSION" ]]; then
        cp -f "$SRV_ROOT/VERSION" "$b/VERSION" 2>/dev/null || { ewarn "备份 VERSION 失败"; rc=1; }
    fi
    # kctl.sh 也不在 src/ 下 —— 只备份 src 就等于"它永远不会被回滚"。
    # ★ 它失败**不**计入 rc: kctl 是可选通道, 不能因为备份不了它就不更新面板。
    if [[ -f "$SRV_ROOT/$KCTL_FILE" ]]; then
        cp -f "$SRV_ROOT/$KCTL_FILE" "$b/$KCTL_FILE" 2>/dev/null \
            || ewarn "备份 $KCTL_FILE 失败 (回滚时它将保持更新后的版本)"
    fi
    # 无交互预设安装的根分发文件同样不在 src/ 下; 同 kctl, 备份失败不计入
    # rc (不能因为它挡住面板更新), 回滚时备份里有的才还原。
    for f in "${DIST_ROOT_FILES[@]}"; do
        [[ -f "$SRV_ROOT/$f" ]] || continue
        mkdir -p "$b/$(dirname "$f")" 2>/dev/null
        cp -f "$SRV_ROOT/$f" "$b/$(dirname "$f")/" 2>/dev/null \
            || ewarn "备份 $f 失败 (回滚时它将保持更新后的版本)"
    done
    # 客户端文件 (只有装过客户端的机器才有; 与 sync_client 的落点一一对应)
    if [[ -f /usr/local/bin/sb-client ]]; then
        cp -f /usr/local/bin/sb-client "$b/sb-client" 2>/dev/null || { ewarn "备份 sb-client 失败"; rc=1; }
    fi
    if [[ -d "$CLI_ROOT/share-state" ]]; then
        mkdir -p "$b/share-state" 2>/dev/null
        for f in to_sb.py sub_server.py; do
            [[ -f "$CLI_ROOT/share-state/$f" ]] || continue
            cp -f "$CLI_ROOT/share-state/$f" "$b/share-state/$f" 2>/dev/null \
                || { ewarn "备份 $f 失败"; rc=1; }
        done
    fi
    if (( rc != 0 )); then
        # 备份不全 = 回滚不全 = 可能留下"半新"状态。宁可这次不更新。
        ewarn "备份不完整 ($b), 本次不做热更新"
        printf ''
        return 1
    fi
    printf '%s' "$b"
    return 0
}

restore_scripts() {
    local b="$1" rc=0 f m
    [[ -n "$b" && -d "$b" ]] || return 1
    [[ -n "${SRV_ROOT:-}" && -d "$SRV_ROOT/conf" ]] || return 1
    # 顺序有讲究, 先清理再还原:
    #   1) 回滚必须整份 —— 这次更新**新增**的 conf 文件要删掉。cp -rf 只覆盖
    #      不删除, 残留一个新版才有的坏文件, 下一次更新还是同一个语法检查失败,
    #      而版本号已经回滚 -> 永远重试、永远失败。只删"备份里没有的", 更新前
    #      就在 conf/ 里的 (含用户手改过的) 一个都不碰。
    #   2) 先删后拷, 才腾得出空间: 落地失败很可能就是磁盘满, 那时直接往回拷
    #      老文件同样会 ENOSPC, 回滚就卡在半路了。
    local name
    for f in "$SRV_ROOT"/conf/* "$SRV_ROOT"/conf/.[!.]*; do
        [[ -e "$f" || -L "$f" ]] || continue
        name="$(basename "$f")"
        [[ -e "$b/conf/$name" || -L "$b/conf/$name" ]] && continue
        rm -rf "$f" 2>/dev/null || { ewarn "清理本次新增的 $name 失败"; rc=1; }
    done
    cp -rf "$b/conf/." "$SRV_ROOT/conf/" 2>/dev/null || { ewarn "还原 conf/ 失败";        rc=1; }
    cp -f  "$b/sing-box.sh" "$SRV_ROOT/" 2>/dev/null || { ewarn "还原 sing-box.sh 失败"; rc=1; }
    chmod +x "$SRV_ROOT/sing-box.sh" "$SRV_ROOT/conf/"*.sh 2>/dev/null || true
    # V-77: 版本号跟着脚本一起回滚, 否则"旧脚本 + 新版本号"会让这台机器
    # 永远判定"已是最新", 这次失败的更新再也不会重试。
    if [[ -f "$b/VERSION" ]]; then
        cp -f "$b/VERSION" "$SRV_ROOT/VERSION" 2>/dev/null \
            || { ewarn "还原 VERSION 失败 (这台机器会一直判'已是最新', 请手工写回)"; rc=1; }
    else
        # 更新前本来就没有 VERSION (1d5c2d4 之前装的老用户), 那就把它删掉,
        # 让下次进门继续走完整更新路径 —— 绝不能留下一个"新的"版本号。
        rm -f "$SRV_ROOT/VERSION" 2>/dev/null || { ewarn "删除新写入的 VERSION 失败"; rc=1; }
    fi
    # kctl.sh 跟着一起回滚: 新版 kctl 配旧版面板会出现"调用了旧面板没有的子命令"。
    # 更新前本来就没有 kctl (本 commit 之前装的老机器) 时**不清掉**刚装上的那份 ——
    # 它是这个功能唯一的入口, 删掉等于把 CLI 通道又关回去。
    if [[ -f "$b/$KCTL_FILE" ]]; then
        kctl_land "$b/$KCTL_FILE" "$SRV_ROOT" >/dev/null 2>&1 \
            || ewarn "还原 $KCTL_FILE 失败 (旧版本可直接用: $b/$KCTL_FILE)"
    fi
    # 无交互预设安装的根分发文件跟着回滚 (更新前没有的就不动, 避免删掉新装的
    # 能力入口 —— 与 kctl 的取舍一致)。
    for f in "${DIST_ROOT_FILES[@]}"; do
        [[ -f "$b/$f" ]] || continue
        mkdir -p "$SRV_ROOT/$(dirname "$f")" 2>/dev/null
        case "$f" in *.sh) m=0755 ;; *) m=0644 ;; esac
        cp -f "$b/$f" "$SRV_ROOT/$f" 2>/dev/null \
            || { ewarn "还原 $f 失败"; continue; }
        chmod "$m" "$SRV_ROOT/$f" 2>/dev/null || true
    done
    # 客户端文件同样回滚
    if [[ -f "$b/sb-client" ]]; then
        put_atomic "$b/sb-client" /usr/local/bin/sb-client \
            || { ewarn "还原 sb-client 失败"; rc=1; }
    fi
    if [[ -d "$b/share-state" ]]; then
        for f in to_sb.py sub_server.py; do
            [[ -f "$b/share-state/$f" ]] || continue
            cp -f "$b/share-state/$f" "$CLI_ROOT/share-state/$f" 2>/dev/null \
                || { ewarn "还原 $f 失败"; rc=1; }
        done
    fi
    (( rc == 0 )) || ewarn "回滚不完整, 请按 $b 手工恢复"
    return $rc
}

# 更新后的脚本必须全部能通过语法检查, 否则立刻回滚。
# 语法错误的面板会直接起不来, 而用户此刻正要进面板 —— 那就等于把门锁死了。
# 检查范围必须覆盖 rsync_files 实际会改的**每一个**文件, 否则会漏放一个坏文件。
scripts_sane() {
    local f p
    for f in "$SRV_ROOT"/sing-box.sh "$SRV_ROOT"/conf/*.sh; do
        [[ -f "$f" ]] || continue
        bash -n "$f" 2>/dev/null || return 1
    done
    # 无交互预设安装的根脚本也在 dist_root_sync 的落地范围里
    for f in "$SRV_ROOT/install-preset.sh" \
             "$SRV_ROOT/tools/check_preset_install.sh" \
             "$SRV_ROOT/tools/check_preset_cli.sh"; do
        [[ -f "$f" ]] || continue
        bash -n "$f" 2>/dev/null || return 1
    done
    for p in "$SRV_ROOT/conf/share_client.py" \
             "$CLI_ROOT/share-state/to_sb.py" \
             "$CLI_ROOT/share-state/sub_server.py"; do
        [[ -f "$p" ]] || continue
        python3 -c "import ast,sys; ast.parse(open(sys.argv[1]).read())" \
            "$p" 2>/dev/null || return 1
    done
    # 客户端面板也在热更新范围内 (V-79), 语法坏了同样要回滚
    if [[ -f /usr/local/bin/sb-client ]]; then
        bash -n /usr/local/bin/sb-client 2>/dev/null || return 1
    fi
    return 0
}

# 自动更新。返回 0=更新了  10=已是最新  其它=没更新成(调用方照常进面板)
auto_update() {
    local rc=0 t0=$SECONDS
    fetch_soft || rc=$?
    case $rc in
        10) # 老机器 (本功能之前装的) 根本没有 kctl —— 它的版本号早就等于远端,
            # 永远等不到"有更新"那一天, CLI 通道也就永远是断的。所以"已是最新"
            # 这条路径必须单独补一次, 而且失败只 warn。
            [[ -f "$SRV_ROOT/$KCTL_FILE" ]] || kctl_sync "$SRV_ROOT" || true
            return 10 ;;
        2)  warn "暂时连不上 GitHub, 这次跳过更新 (不影响使用)"; return 2 ;;
        3)  warn "获取新版时出错, 已保留本地版本"; return 1 ;;
    esac

    local ver; ver=$(git -C "$SRC_DIR" rev-parse --short HEAD 2>/dev/null)
    local bak; bak=$(backup_scripts)
    if [[ -z "$bak" ]]; then
        # 没有备份就没有退路, 那就不自动改自己的代码 (只跳过更新, 不挡面板)
        warn "无法创建完整回滚备份, 本次跳过更新 (不影响使用; 可稍后手动重装)"
        return 1
    fi

    # 注意: 不重定向到 /dev/null —— rsync_files 的失败原因 (哪个文件没落地)
    # 必须让用户看见, 否则又是一次"看起来成功、实际半坏" (V-78)。
    if ! rsync_files; then
        warn "新版脚本落地失败, 已自动回滚"
        if restore_scripts "$bak"; then
            ok "已回滚到更新前的版本 (版本号一并还原, 下次进门会重试)"
        else
            err "回滚未能完整执行, 请手工用备份覆盖: $bak"
        fi
        return 1
    fi

    if ! scripts_sane; then
        warn "新版脚本没通过语法检查, 已自动回滚"
        if restore_scripts "$bak"; then
            ok "已回滚到更新前的版本 (版本号一并还原, 下次进门会重试)"
        else
            err "回滚未能完整执行, 请手工用备份覆盖: $bak"
        fi
        return 1
    fi

    # 配置检查失败只警告不阻断: 脚本本身没问题, 多半是用户自己的配置需要调整,
    # 进面板后按提示处理即可, 不该为此拦住更新。
    config_ok || warn "配置检查未通过, 脚本已更新; 进面板后按提示排查即可"
    ok "已自动更新到最新版本 (${ver:-未知})  [$((SECONDS - t0))s]"
    [[ -n "$bak" ]] && info "旧版本备份: $bak"
    return 0
}

# server 安装(非交互走一键): 每一步真实验证, 任一失败即停
do_server() {
    info "正在初始化 Sing-box 服务端..."
    # 已有安装: 先做完整脚本备份, 之后任一步失败由 die() 自动回滚。
    # 不备份用户配置/证书/节点 (本函数也不修改它们), 只备份会被覆盖的脚本。
    if [[ -f "$SRV_ROOT/sing-box.sh" ]]; then
        info "检测到已有安装，备份当前脚本以便失败回滚..."
        ROLLBACK_DIR=$(backup_scripts) || ROLLBACK_DIR=""
        [[ -n "$ROLLBACK_DIR" ]] || die "无法创建完整回滚备份，已中止安装"
        ROLLBACK_ARMED=1
    fi
    mkdir -p "$SRV_ROOT"/{conf,config,out,backup,share/shares} || die "目录创建失败"
    cp -rf "$SRC_DIR/src/conf/." "$SRV_ROOT/conf/" || die "模块复制失败"
    cp -f "$SRC_DIR/src/sing-box.sh" "$SRV_ROOT/" || die "面板复制失败"
    chmod +x "$SRV_ROOT/sing-box.sh" "$SRV_ROOT/conf/"*.sh 2>/dev/null
    # 首次安装: 仓库根的 kctl.sh (V-00)。失败只 warn —— 不能因为一个可选通道
    # 让整套安装失败; 它也不在 src/ 下, 上面的 cp 覆盖不到。
    kctl_sync "$SRV_ROOT" || true
    # 无交互预设安装产物: 同样不在 src/ 下, 新装必须落到安装根 (缺了就等于
    # 重装后 install-preset.sh 不存在)。这是配置分发的一部分, 失败就停。
    dist_root_sync "$SRV_ROOT" || die "无交互预设安装文件复制失败"
    ok "项目文件"
    if [[ ! -x "$SRV_ROOT/sing-box" ]]; then
        info "正在安装 Sing-box 内核..."
        ( cd "$SRV_ROOT" && SB_ROOT="$SRV_ROOT" bash conf/core.sh install >/dev/null 2>&1 ) || die "Sing-box 内核下载失败"
        ok "Sing-box 核心 ($("$SRV_ROOT"/sing-box version 2>/dev/null | head -1))"
    fi
    if [[ -d /run/systemd/system ]]; then
        cat > /etc/systemd/system/sing-box.service <<EOF
[Unit]
Description=sing-box unified service (sb-panel)
After=network-online.target
[Service]
Type=simple
ExecStart=$SRV_ROOT/sing-box -D $SRV_ROOT -C $SRV_ROOT/config run
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=3
[Install]
WantedBy=multi-user.target
EOF
        # ★ 不再创建 sing-box-share.service ——
        #   分享的存储与生命周期归**公共基础服务** proxy-share-service
        #   (独立项目), M / SB / X 共用; SB 自己不再跑一个分享端口。
        #
        #   这里只做"检查 → 不存在才装 → 启动"。安装器本身是幂等的:
        #   第一个装的内核把它建好, 后装的探测到健康就直接复用 ——
        #   不会重复安装、不会重新占端口、不会覆盖已有的分享数据。
        #
        #   失败**不能**让安装失败: 分享不是内核的核心功能。
        if (( ! NO_SHARE )) && [[ -f "$SRV_ROOT/conf/share_client.py" ]]; then
            # 前缀必须是**字面量**, 不能是变量: 脚本第 9 行是 set -u, 而这条路上
            # 一个未定义的装饰符号会让整次安装以 `ARROW: unbound variable` 中断,
            # 留下半装状态。历史上就是这么踩的 (4dc865c 删掉了头部的 ARROW='→'
            # 定义, 这一行却留着) —— 纯装饰前缀不值得拥有让安装失败的能力。
            printf '  → 公共分享服务: '
            _pss_port=$(SHARE_PROVIDER=sing-box python3 "$SRV_ROOT/conf/share_client.py" ensure 2>/dev/null)
            if [[ -n "$_pss_port" ]]; then
                ok "已就绪 (端口 $_pss_port)"
            else
                warn "未就绪 (不影响使用; 面板「分享链接管理」里可重试)"
            fi
        fi
        systemctl daemon-reload
        systemctl enable -q sing-box
        ok "systemd 服务"
    fi
    # 全新安装: 先种下基础配置 (00-log/direct), 保证 check 有内容
    if [[ -z "$(ls "$SRV_ROOT"/config/*.json 2>/dev/null | head -1)" ]]; then
        SB_ROOT="$SRV_ROOT" bash "$SRV_ROOT/sing-box.sh" init >/dev/null 2>&1 || die "基础配置生成失败"
        ok "基础配置"
    fi
    info "正在检查配置..."
    if SB_ROOT="$SRV_ROOT" bash "$SRV_ROOT/sing-box.sh" check >/dev/null 2>&1; then
        ok "配置检查"
    else
        err "Sing-box 配置检查失败, 安装未完成。"
        echo "  原因: $(SB_ROOT="$SRV_ROOT" bash "$SRV_ROOT/sing-box.sh" check 2>&1 | tail -3 | sed 's/^/  /')"
        echo "  请检查: $SRV_ROOT/config/*.json (证书路径/字段), 修复后重新执行本命令"
        exit 1
    fi
    if [[ -d /run/systemd/system ]]; then
        info "正在启动服务..."
        # 用 restart 而不是 start: 老机器上可能已有一个 sing-box 在跑
        # (比如更早的安装指向 /etc/sing-box)。此时 start 是空操作,
        # is-active 依旧为 true, 安装器会误报"服务启动", 但实际运行的
        # 还是旧进程 + 旧配置 —— 新配置里的端口一个都没监听。
        if systemctl restart sing-box && sleep 1 && systemctl is-active sing-box >/dev/null; then
            ok "服务启动"
        else die "sing-box.service 启动失败"; fi
        # ---- 分享服务: 已迁到公共基础服务, 不再有 SB 自己的端口 ----
        #
        # 旧单元 sing-box-share.service (9292) 已废弃: 它的分享服务端把内容
        # 存在本地并自己下发, 现在存储与生命周期归 proxy-share-service。
        # 顺手停用并删掉旧单元, 免得留一个没人用还在跑的端口。
        if [[ -f /etc/systemd/system/sing-box-share.service ]]; then
            systemctl disable -q --now sing-box-share >/dev/null 2>&1
            rm -f /etc/systemd/system/sing-box-share.service
            systemctl daemon-reload >/dev/null 2>&1
            close_port 9292 >/dev/null 2>&1
            ok "已停用旧的 sing-box-share.service (分享已迁到公共服务)"
        fi
        if (( ! NO_SHARE )) && _pss_port=$(SHARE_PROVIDER=sing-box python3 "$SRV_ROOT/conf/share_client.py" ensure 2>/dev/null) \
           && [[ -n "$_pss_port" ]]; then
            # 公共服务的端口由它自己决定(可能因端口回避不是 9443), 防火墙要放行的是它
            if open_port "$_pss_port" >/dev/null 2>&1; then
                ok "公共分享服务 (端口 $_pss_port, 防火墙已放行)"
            else
                warn "公共分享服务在 $_pss_port, 但防火墙放行失败"
                warn "  分享链接仅本机可用；请手动放行端口 ${_pss_port}/tcp 后重试"
            fi
        else
            warn "公共分享服务未就绪, 分享链接暂不可用 (不影响主面板)"
            warn "  面板「分享链接管理」里可以重试"
        fi
    fi
    echo
    echo "--------------------------------"
    ok "Sing-box 安装完成"
    echo "  版本: $(server_ver)  路径: $SRV_ROOT"
    echo "--------------------------------"
    if (( NONINTERACTIVE || NO_PANEL )); then
        ok "非交互模式: 跳过管理面板"
    else
        read -r -p "按回车进入管理面板..." _
        SB_ROOT="$SRV_ROOT" bash "$SRV_ROOT/sing-box.sh"
        # 面板里的「更新管理脚本」只会拷 src/**, 碰不到仓库根的 kctl.sh。面板退出后
        # 用它的源码缓存补一次 (不联网), 让 kctl 与刚更新的面板同版本。
        kctl_refresh || true
    fi
    ROLLBACK_ARMED=0
}

do_client() {
    # 已装机器: 只更新脚本, 绝不碰用户配置 (端口/监听/节点都是用户自己设的)
    local already=0
    [[ -f "$CLI_ROOT/conf/00-mixed.json" ]] && already=1
    if (( already )); then info "更新客户端脚本"; else info "正在初始化 Sing-box 客户端..."; fi
    mkdir -p "$CLI_ROOT"/{conf,core,nodes,share-state,ui} /usr/local/bin || die "目录创建失败"
    cp -f "$SRC_DIR/src/client/client.sh" /usr/local/bin/sb-client || die "复制失败"
    chmod +x /usr/local/bin/sb-client
    # 订阅格式转换器 (base64 / vless:// / mihomo YAML -> sing-box JSON)。
    # 与 client.sh 分开存: 它是给用户机器上的 python3 跑的, 塞进 sb-client
    # 会让那个文件凭空多几百行, 而且没法单独更新。
    mkdir -p "$CLI_ROOT/share-state"
    cp -f "$SRC_DIR/src/client/to_sb.py" "$CLI_ROOT/share-state/to_sb.py" 2>/dev/null || true
    # 配置分发服务: 让局域网其他设备通过 URL 拉取本客户端的完整配置。
    # 缺了它菜单 19 会起不来 —— 单独抽成文件而不是塞进 client.sh, 就是
    # 为了它只有几十行、但需要能单独读单独改。
    cp -f "$SRC_DIR/src/client/sub_server.py" "$CLI_ROOT/share-state/sub_server.py" 2>/dev/null || true
    chmod +x "$CLI_ROOT/share-state/sub_server.py" 2>/dev/null || true
    ok "项目文件"
    if [[ ! -x "$CLI_ROOT/core/sing-box" ]]; then
        info "正在安装 Sing-box 内核..."
        sb_pick_proxy
        CLIENT_ROOT="$CLI_ROOT" bash /usr/local/bin/sb-client install >/dev/null 2>&1 || die "Sing-box 内核下载失败"
        ok "Sing-box 核心 ($("$CLI_ROOT/core/sing-box" version 2>/dev/null | head -1))"
    fi
    if (( already )); then
        # 已有配置: 只做 systemd 服务补齐 + 配置校验, 不重新生成 00-mixed/01-clash
        CLIENT_ROOT="$CLI_ROOT" bash /usr/local/bin/sb-client service >/dev/null 2>&1 || true
        if CLIENT_ROOT="$CLI_ROOT" bash /usr/local/bin/sb-client check >/dev/null 2>&1; then
            ok "配置检查"
        else
            warn "配置检查未通过 (未做任何修改), 请运行客户端面板 12 查看详情"
        fi
    else
        CLIENT_ROOT="$CLI_ROOT" bash /usr/local/bin/sb-client init >/dev/null 2>&1 || die "客户端初始化失败"
        ok "基础配置 + 服务已就绪"
    fi
    if [[ -f "$CLI_ROOT/ui/index.html" ]]; then
        ok "Web UI 已存在 (如需更新请用面板: 客户端设置 → Web UI → 重新下载)"
    else
        CLIENT_ROOT="$CLI_ROOT" bash /usr/local/bin/sb-client install-ui >/dev/null 2>&1 && ok "Web UI (metacubexd)" || warn "UI 下载失败, 可稍后 bash sb-client install-ui"
    fi
    echo
    # 端口从实际配置读取, 不用硬编码 —— 用户可能已经改过端口/监听地址
    local mport mlisten cctrl cport chost mhost lanip
    mport=$(jq -r '.inbounds[]?|select(.type=="mixed")|.listen_port // 2080' "$CLI_ROOT/conf/00-mixed.json" 2>/dev/null); mport="${mport:-2080}"
    mlisten=$(jq -r '.inbounds[]?|select(.type=="mixed")|.listen // "0.0.0.0"' "$CLI_ROOT/conf/00-mixed.json" 2>/dev/null); mlisten="${mlisten:-0.0.0.0}"
    cctrl=$(jq -r '.experimental.clash_api.external_controller // "0.0.0.0:19090"' "$CLI_ROOT/conf/01-clash.json" 2>/dev/null); cctrl="${cctrl:-0.0.0.0:19090}"
    cport="${cctrl##*:}"; chost="${cctrl%:*}"
    lanip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
    # 监听 0.0.0.0 时局域网可达, 显示真实 LAN IP; 监听 127.0.0.1 时只有本机可用
    case "$mlisten" in 0.0.0.0|"::"|"") mhost="${lanip:-127.0.0.1}" ;; *) mhost="127.0.0.1" ;; esac
    case "$chost"  in 0.0.0.0|"::"|"") chost="${lanip:-127.0.0.1}" ;; *) chost="127.0.0.1" ;; esac
    printf "  HTTP/SOCKS: http://%s:%s\n" "$mhost" "$mport"
    printf "  Clash API:  http://%s:%s\n" "$chost" "$cport"
    [[ -f "$CLI_ROOT/ui/index.html" ]] && printf "  Web UI:     http://%s:%s/ui/  (密钥见面板 11 项)\n" "$chost" "$cport"
    echo "--------------------------------"
    ok "客户端安装完成"
    if (( NONINTERACTIVE || NO_PANEL )); then
        ok "非交互模式: 跳过管理面板"
    else
        read -r -p "按回车进入管理面板..." _
        CLIENT_ROOT="$CLI_ROOT" bash /usr/local/bin/sb-client
    fi
}

# 已装机器重复运行: 不覆盖配置, 交给面板
existing() {
    printf "${GREEN}Sing-box 管理脚本${PLAIN}\n"
    echo "----------------------"
    local srvSta=$(systemctl is-active sing-box 2>/dev/null || echo inactive)
    local col="$RED"; [[ $srvSta == active ]] && col="$GREEN"
    printf "服务状态: %b%s%b\n" "$col" "$srvSta" "$PLAIN"
    printf "版本:     %s\n" "$(server_ver)"
    printf "节点数:   %s\n" "$(ls "$SRV_ROOT"/config/*.json 2>/dev/null | grep -cv '^-')"
    echo "----------------------"
    # 自动比对 GitHub: 有新版就静默更新, 没新版直接进面板。
    # 原来是问 "输入 u 为更新脚本" —— 但更新这件事本来就不该要人记得去做,
    # 你往往就是忘了才连不上某个新功能, 还得专门进一次菜单补更新。
    # 这里不再询问; 失败也不阻断进面板 (见 auto_update 的注释)。
    local rc=0
    auto_update || rc=$?
    [[ $rc -eq 10 ]] && ok "当前已是最新版本"
    echo
    if (( NONINTERACTIVE || NO_PANEL )); then
        ok "已跳过管理面板 (更新退出码=$rc)"
    else
        SB_ROOT="$SRV_ROOT" bash "$SRV_ROOT/sing-box.sh"
        # 同 do_server 结尾: 面板内「更新管理脚本」之后, kctl 在这里跟上 (不联网)。
        kctl_refresh || true
    fi
}

setup_inst_log() {
    local lf="${1:-}"
    [[ -n "$lf" ]] || return 0
    LOG_FILE="$lf"
    mkdir -p "$(dirname "$lf")" 2>/dev/null || true
    if command -v tee >/dev/null 2>&1; then
        exec > >(tee -a "$lf") 2>&1
        trap 'rc=$?; printf "[exit=%s] %s\n" "$rc" "$(date +%Y-%m-%dT%H:%M:%S)" >>"$LOG_FILE"' EXIT
        info "安装日志: $lf"
    fi
    return 0
}

usage() {
    cat >&2 <<'EOF'
用法: install.sh [server|client|update|uninstall] [选项]
  server        安装/修复服务端 (默认交互选模式)
  client        安装/修复客户端
  update        比对并自动更新管理脚本 (server 已安装时)
  uninstall     转发给 conf/uninstall.sh (可继续传 --force/--purge 等)
选项:
  --non-interactive | --yes | -y   真正非交互: 不提问、不进面板、不删用户数据
  --no-panel                       装完不进入管理面板 (仍可交互回答安装问题)
  --no-share                       不自动调用 share_client.py ensure 装公共分享服务
  --skip-deps                      跳过依赖安装
  --log-file FILE                  日志文件 (默认 <安装根>/install.log 或 <客户端根>/install.log)
  -h | --help                      本帮助
退出码: 0=成功 / 1=失败 / 2=参数错误
EOF
}

# uninstall 直接转发, 不联网、不装依赖、不进入安装流程
if [[ "${1:-}" == "uninstall" ]]; then
    shift
    for _u in "$SRV_ROOT/conf/uninstall.sh" "$PWD/src/conf/uninstall.sh" \
              "$(dirname "$0")/src/conf/uninstall.sh"; do
        [[ -f "$_u" ]] && exec bash "$_u" "$@"
    done
    err "找不到 uninstall.sh (先安装或在本仓库根运行)"; exit 1
fi

MODE=""
LOG_FILE=""
while (( $# )); do
    case "$1" in
        --non-interactive|--yes|-y) NONINTERACTIVE=1; shift ;;
        --no-panel)   NO_PANEL=1; shift ;;
        --no-share)   NO_SHARE=1; shift ;;
        --skip-deps)  SKIP_DEPS=1; shift ;;
        --log-file)
            [[ -n "${2:-}" ]] || { err "--log-file 缺少值"; exit 2; }
            LOG_FILE="$2"; shift 2 ;;
        -h|--help)    usage; exit 0 ;;
        server|client|update|1|2|0) MODE="$1"; shift ;;
        *) err "未知参数: $1"; usage; exit 2 ;;
    esac
done

[[ "$MODE" == "0" ]] && exit 0

if [[ -z "$MODE" ]]; then
    if (( NONINTERACTIVE )); then
        err "非交互模式必须显式指定 server|client|update (或 uninstall)"
        exit 2
    fi
    if [[ -d /run/systemd/system ]] && systemctl is-active sing-box >/dev/null 2>&1 \
       && [[ -x "$SRV_ROOT/sing-box.sh" ]]; then
        [[ -n "$LOG_FILE" ]] || LOG_FILE="$SRV_ROOT/install.log"
        setup_inst_log "$LOG_FILE"
        existing; exit $?
    fi
    clear
    echo -e "${GREEN}sing-box 一键管理${PLAIN}"
    echo "----------------------"
    echo -e "${GREEN}1.${PLAIN} 服务端 (Sing-box 面板 + 内核 + 分享服务)"
    echo -e "${GREEN}2.${PLAIN} 客户端 (LAN HTTP/SOCKS + Web UI)"
    echo -e "${GREEN}0.${PLAIN} 退出"
    echo "----------------------"
    read -r -p "请输入选项 [0-2]: " MODE || MODE="0"
fi
case "$MODE" in
    1) MODE=server ;;
    2) MODE=client ;;
esac
case "$MODE" in
    server|client|update) ;;
    *) err "无效选项 $MODE"; exit 2 ;;
esac

if [[ -z "$LOG_FILE" ]]; then
    case "$MODE" in
        client) LOG_FILE="$CLI_ROOT/install.log" ;;
        *)      LOG_FILE="$SRV_ROOT/install.log" ;;
    esac
fi
setup_inst_log "$LOG_FILE"

if [[ "$MODE" == "update" ]]; then
    [[ -f "$SRV_ROOT/sing-box.sh" ]] || { err "未安装服务端，无法更新: $SRV_ROOT"; exit 1; }
    if (( ! SKIP_DEPS )); then deps_check || exit 1; fi
    rc=0
    auto_update || rc=$?
    case "$rc" in
        0)  ok "更新完成"; exit 0 ;;
        10) ok "当前已是最新版本"; exit 0 ;;
        *)  err "更新失败 (exit=$rc)"; exit 1 ;;
    esac
fi

if (( ! SKIP_DEPS )); then deps_check || exit 1; fi
fetch
frc=$?
if [[ $frc -ne 0 && $frc -ne 10 ]]; then exit 1; fi

case "$MODE" in
    server) do_server ;;
    client) do_client ;;
    *) err "无效选项 $MODE"; exit 2 ;;
esac
