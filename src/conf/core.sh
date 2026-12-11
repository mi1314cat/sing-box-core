#!/bin/bash
# ==============================================================
# core.sh — sing-box 内核管理模块
#   bash core.sh install          安装最新 stable（默认）
#   bash core.sh install <ver>    安装指定版本（如 1.14.1）
#   bash core.sh install <ver> pre 安装 pre-release（如 1.15.0-alpha.6）
#   bash core.sh update           更新（已最新则跳过）
#   bash core.sh status           当前/最新版本
#   bash core.sh stats status     clash_api 用量片段是否开启（只读）
#   bash core.sh stats enable     写 config/00-clash-api.json（127.0.0.1:19003，幂等）
#   bash core.sh stats disable    删该片段（幂等，不动任何节点片段）
#   bash core.sh uninstall        卸载
# 所有操作事务化：备份 → 下载校验 → 新内核对现有配置 check → 替换 → 失败回滚
# ==============================================================
set -o pipefail

SB_ROOT="${SB_ROOT:-/root/catmi/sing-box}"
SB_CONFIG_DIR="${SB_CONFIG_DIR:-$SB_ROOT/config}"
SB_BIN="${SB_BIN:-$SB_ROOT/sing-box}"
SB_SERVICE="${SB_SERVICE:-sing-box}"
SB_OUT_DIR="${SB_OUT_DIR:-$SB_ROOT/out}"
SB_REPO_API="${SB_REPO_API:-https://api.github.com/repos/SagerNet/sing-box}"

RED="\e[31m"; GREEN="\e[32m"; YELLOW="\e[33m"; CYAN="\e[96m"; MAGENTA="\e[95m"; BOLD="\e[1m"; RESET="\e[0m" # shellcheck disable=SC2034
print_info()  { printf "${CYAN}[Info]${RESET} %s\n" "$1" >&2; }
print_ok()    { printf "${GREEN}[OK]${RESET} %s\n" "$1" >&2; }
print_warn()  { printf "${YELLOW}[Warn]${RESET} %s\n" "$1" >&2; }
print_error() { printf "${RED}[Error]${RESET} %s\n" "$1" >&2; }

# ---- 平台检测 ----
sb_arch() {
    case "$(uname -m)" in
        x86_64|amd64)  echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        *) echo "" ;;
    esac
}

# ---- 版本工具 ----
sb_current_version() { "$SB_BIN" version 2>/dev/null | awk 'NR==1' | awk '{print $3}'; }

sb_latest_version() {
    local v
    v=$(curl -s --max-time 10 "$SB_REPO_API/releases/latest" | jq -r '.tag_name // empty' | sed 's/^v//')
    # fallback: GitHub API rate-limited (403) -> resolve tag from releases/latest redirect target
    if [[ -z "$v" ]]; then
        v=$(curl -sIL --max-time 15 -o /dev/null -w '%{url_effective}' https://github.com/SagerNet/sing-box/releases/latest 2>/dev/null | sed -E -n 's|.*/tag/v([0-9][^/]*)$|\1|p')
    fi
    echo "$v"
}

sb_latest_pre() { # 最新（含 pre-release）—— 仅 --pre 用
    curl -s --max-time 10 "$SB_REPO_API/releases?per_page=15" | jq -r '.[].tag_name' | sed 's/^v//' | awk 'NR==1'
}

core_status() {
    print_info "当前版本:   $(sb_current_version 2>/dev/null || echo 未安装)"
    print_info "最新 stable: $(sb_latest_version 2>/dev/null || echo 查询失败)"
    if [[ "$(sb_current_version 2>/dev/null)" == "$(sb_latest_version 2>/dev/null)" ]]; then
        print_ok "已与最新 stable 一致"
    else
        print_warn "有新稳定版可用（core.sh update 手动更新）"
    fi
}

# ---- 下载 + 校验 + 安装（事务）----
download_singbox() { # download_singbox <version> <tmpdir>
    local ver="$1" tmp="$2" arch
    arch=$(sb_arch)
    if [[ -z "$arch" ]]; then print_error "不支持的架构: $(uname -m)"; return 1; fi
    local url="https://github.com/SagerNet/sing-box/releases/download/v${ver}/sing-box-${ver}-linux-${arch}.tar.gz"
    print_info "下载: $url"
    curl -fL --max-time 300 -o "$tmp/sb.tar.gz" "$url" || { print_error "下载失败"; return 1; }
    tar -xzf "$tmp/sb.tar.gz" -C "$tmp" || { print_error "解压失败"; return 1; }
    [[ -x "$tmp/sing-box-${ver}-linux-${arch}/sing-box" ]] || { print_error "包内未找到 sing-box 二进制"; return 1; }
    mv "$tmp/sing-box-${ver}-linux-${arch}/sing-box" "$tmp/sing-box-new"
    return 0
}

do_install() { # do_install <version>
    local ver="$1" tmp bak
    [[ -n "$ver" ]] || { print_error "缺少版本号"; return 1; }
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' RETURN
    download_singbox "$ver" "$tmp" || return 1

    mkdir -p "$SB_ROOT" "$SB_CONFIG_DIR" "$SB_OUT_DIR"
    chmod +x "$tmp/sing-box-new"

    # 新内核对现有配置 check（若已有配置）
    if ls "$SB_CONFIG_DIR"/*.json >/dev/null 2>&1; then
        local out
        out=$("$tmp/sing-box-new" check -D "$SB_ROOT" -C "$SB_CONFIG_DIR" 2>&1) || {
            print_error "新内核无法加载现有配置，已取消安装 $ver："
            echo "$out" | tail -10 >&2
            return 1
        }
        print_ok "新内核 $ver 可正常加载现有配置"
    fi

    if [[ -f "$SB_BIN" ]]; then
        bak="$SB_ROOT/.sing-box.$(date +%s).bak"
        mv "$SB_BIN" "$bak"
    fi
    mv "$tmp/sing-box-new" "$SB_BIN"
    chmod 755 "$SB_BIN"
    if ! "$SB_BIN" version >/dev/null 2>&1; then
        [[ -n "$bak" ]] && mv "$bak" "$SB_BIN"
        print_error "新二进制无法执行，已回滚"
        return 1
    fi
    [[ -n "$bak" ]] && rm -f "$bak"
    print_ok "sing-box $ver 安装完成 → $SB_BIN"
    if [[ -z "$(ls "$SB_CONFIG_DIR"/*.json 2>/dev/null)" ]]; then
        print_warn "首次安装：回到主菜单执行『初始化基础配置』生成 00-log.json 等"
    fi
}

# ---- service 安装（仅一次骨架）----
install_service() {
    cat > /etc/systemd/system/sing-box.service <<EOF
[Unit]
Description=sing-box unified service (sb-panel)
After=network.target

[Service]
ExecStart=$SB_BIN -D $SB_ROOT -C $SB_CONFIG_DIR run
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=3
LimitNOFILE=65536
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable sing-box >/dev/null 2>&1
    print_ok "systemd 服务已安装: /etc/systemd/system/sing-box.service (单 service 管理整个配置目录)"
}

# ---- 更新（检测最新，已是最新则跳过）----
do_update() {
    local cur latest
    cur=$(sb_current_version 2>/dev/null)
    latest=$(sb_latest_version)
    if [[ -z "$latest" ]]; then print_error "无法查询最新版本（网络/API）"; return 1; fi
    if [[ "$cur" == "$latest" ]]; then
        print_ok "当前已是最新 stable ($cur)，无需更新"
        return 0
    fi
    print_info "当前 $cur → 最新 $latest，开始更新"
    local tmp
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' RETURN
    download_singbox "$latest" "$tmp" || return 1
    chmod +x "$tmp/sing-box-new"

    # 备份
    if [[ -f "$SB_BIN" ]]; then cp -a "$SB_BIN" "$tmp/sing-box-old"; fi

    # 新内核配置检查
    if ls "$SB_CONFIG_DIR"/*.json >/dev/null 2>&1; then
        local out
        out=$("$tmp/sing-box-new" check -D "$SB_ROOT" -C "$SB_CONFIG_DIR" 2>&1) || {
            print_error "新内核无法加载当前配置，已取消更新（现网未动）:"
            echo "$out" | tail -10 >&2
            return 1
        }
        print_ok "预检通过：新内核可加载现有配置"
    fi

    systemctl stop "$SB_SERVICE" 2>/dev/null || true
    mv "$SB_BIN" "$SB_BIN.old.$$" 2>/dev/null || true
    mv "$tmp/sing-box-new" "$SB_BIN"; chmod 755 "$SB_BIN"
    systemctl start "$SB_SERVICE" 2>/dev/null || true
    sleep 1
    if systemctl is-active "$SB_SERVICE" >/dev/null 2>&1; then
        rm -f "$SB_BIN.old.$$"
        print_ok "更新完成: $cur → $latest"
    else
        print_error "新版本启动失败，回滚到 $cur"
        journalctl -u "$SB_SERVICE" -n 10 --no-pager | tail -10 >&2
        systemctl stop "$SB_SERVICE" 2>/dev/null || true
        mv "$SB_BIN.old.$$" "$SB_BIN" 2>/dev/null || true
        systemctl start "$SB_SERVICE" 2>/dev/null || true
        sleep 1
        systemctl is-active "$SB_SERVICE" >/dev/null 2>&1 \
            && print_ok "已回滚，服务恢复运行 (旧版本 $cur)" \
            || print_error "回滚后服务仍异常，请手工检查 journalctl -u $SB_SERVICE"
        return 1
    fi
}

# ==============================================================
# clash_api 统计片段（用量接入 · 默认关闭）
# --------------------------------------------------------------
# 事实（实测，不许美化）：
#   * 本构建**没有编译** `with_v2ray_api`，`experimental.v2ray_api` 一开就 FATAL，
#     所以**拿不到 per-inbound / 单节点计数**；
#   * 能给的只有 `experimental.clash_api`：`GET /traffic`（整机瞬时速率）与
#     `GET /connections`（整机累计 uploadTotal/downloadTotal），粒度 = aggregate。
#
# 因此这里只做一件事：往配置目录写一个**独立片段** 00-clash-api.json，
#   {"experimental":{"clash_api":{"external_controller":"127.0.0.1:19003"}}}
#   * 只绑回环 —— clash_api 没有强鉴权（拿到端口=能控制内核），绝不允许 0.0.0.0；
#   * 独立文件 = disable 只删它一个，**不需要**碰任何节点片段；
#   * 固定高位端口 19003，与节点端口不冲突（xray 19001 / hy2 19002 是别家的）。
#
# 片段是"工具产物"：面板/节点脚本从不写 config/00-*.json 的 experimental，
# 所以它不会被节点重生成覆盖；但 `batch.sh` 的全量重生成会清空 config/*.json，
# 那种情况下重跑 `kctl.sh server stats enable` 即可（幂等）。
# ==============================================================
SB_STATS_FILE="${SB_STATS_FILE:-00-clash-api.json}"
SB_STATS_CONTROLLER="${SB_STATS_CONTROLLER:-127.0.0.1:19003}"

stats_fragment_path() { printf '%s/%s' "$SB_CONFIG_DIR" "$SB_STATS_FILE"; }

# 只接受 127.0.0.1:<1-65535>。写成函数而不是内联正则，是为了让
# "绑定地址"这条红线只有一处判定（kctl 侧也调它）。
stats_controller_ok() { # <host:port>
    [[ "${1:-}" =~ ^127\.0\.0\.1:([0-9]{1,5})$ ]] || return 1
    local port="${BASH_REMATCH[1]}"
    (( 10#${port} >= 1 && 10#${port} <= 65535 )) || return 1
    return 0
}

stats_controller_port() { printf '%s' "${SB_STATS_CONTROLLER##*:}"; }

stats_fragment_json() {
    printf '{"experimental":{"clash_api":{"external_controller":"%s"}}}' "$SB_STATS_CONTROLLER"
}

stats_enabled() { [[ -f "$(stats_fragment_path)" ]]; }

# 片段内容是否就是本工具写的那一份（用于 status 的"真的是我们的开关吗"判定）
stats_fragment_matches() {
    local f; f="$(stats_fragment_path)"
    [[ -f "$f" ]] || return 1
    [[ "$(tr -d '[:space:]' < "$f" 2>/dev/null)" == "$(stats_fragment_json)" ]]
}

stats_write_fragment() { # 幂等；写临时文件 + rename，不留半截 JSON
    stats_controller_ok "$SB_STATS_CONTROLLER" || {
        print_error "拒绝非回环地址: $SB_STATS_CONTROLLER（只允许 127.0.0.1:<port>）"
        return 1
    }
    local f want tmp; f="$(stats_fragment_path)"; want="$(stats_fragment_json)"
    if stats_fragment_matches; then
        print_info "clash_api 片段已存在且内容一致，保持不动: $f"
        return 0
    fi
    mkdir -p "$SB_CONFIG_DIR" 2>/dev/null || { print_error "配置目录不存在: $SB_CONFIG_DIR"; return 1; }
    # 同名但不是我们写的形态: 先留一份旁站备份（.json.bak.* 不参与 -C 合并），
    # 再覆盖 —— 不静默毁掉别人手写的文件。
    if [[ -f "$f" ]]; then
        local bak="$f.bak.$(date +%s)"
        cp -a "$f" "$bak" 2>/dev/null || { print_error "备份既有片段失败: $f"; return 1; }
        print_warn "既有片段内容与本工具口径不同，已备份到 $bak 后重写"
    fi
    tmp="$f.tmp.$$"
    printf '%s\n' "$want" > "$tmp" || { rm -f "$tmp"; print_error "写片段失败: $tmp"; return 1; }
    chmod 644 "$tmp" 2>/dev/null
    mv -f "$tmp" "$f" || { rm -f "$tmp"; print_error "落盘片段失败: $f"; return 1; }
    print_ok "已写入 clash_api 片段: $f（$SB_STATS_CONTROLLER，仅回环）"
}

stats_remove_fragment() { # 幂等；只删本工具那一个文件
    local f; f="$(stats_fragment_path)"
    [[ -f "$f" ]] || { print_info "clash_api 片段不存在（已处于关闭状态）: $f"; return 0; }
    rm -f "$f" || { print_error "删除片段失败: $f"; return 1; }
    print_ok "已删除 clash_api 片段: $f"
}

stats_show() { # 人类可读（kctl 有 --json，面板不用看这个）
    if stats_fragment_matches; then
        print_info "用量统计: 已开启 → http://$SB_STATS_CONTROLLER （片段 $(stats_fragment_path)）"
    elif stats_enabled; then
        print_warn "用量统计: 片段存在但内容不是本工具口径 → $(stats_fragment_path)"
    else
        print_info "用量统计: 未开启（默认关闭），片段 $(stats_fragment_path) 不存在"
    fi
    print_info "粒度: aggregate（本构建未编译 with_v2ray_api，拿不到分入口/单节点计数）"
    print_info "取数: GET /traffic（整机速率）、GET /connections（整机累计）"
}

do_uninstall() {
    print_warn "将停止并卸载 sing-box 内核与 service（保留配置目录）"
      # 明确说清这一步**不**做什么 —— 之前只提示"保留配置", 用户容易以为
      # 已经卸载干净, 结果留下: 分享服务仍在跑 (且指向已删的内核, 成悬空服务)、
      # 全部节点/分享链接/产物都还在, 端口还占着。
      echo "" >&2
      print_info "本步骤**不会**删除:"
      print_info "  - $SB_ROOT/config  (全部节点配置)"
      print_info "  - $SB_ROOT/out     (客户端产物 / 分享链接)"
      print_info "  - $SB_ROOT/cert    (自签证书)"
      print_info "  - 公共分享服务 proxy-share-service (M/SB/X 共用, 本步骤不动它)"
      print_info "    —— 但内核已删, 已有分享链接会失效, 需要另行在面板里吊销"
      echo "" >&2
      print_info "要彻底清空请回到本菜单选 7) 完整卸载面板"
    read -r -p "确认? [y/N]: " yn
    [[ "$yn" =~ ^[yY] ]] || return 0
    systemctl stop "$SB_SERVICE" 2>/dev/null || true
    systemctl disable "$SB_SERVICE" 2>/dev/null || true
    rm -f /etc/systemd/system/sing-box.service
    systemctl daemon-reload
    rm -f "$SB_BIN"
    print_ok "已卸载内核与 service。配置保留于 $SB_ROOT/config（手动确认后可删除）"
}

# ---- CLI 入口 ----
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    cmd="${1:-status}"
    case "$cmd" in
        install)
            ver="${2:-$(sb_latest_version)}"
            ver="${ver#v}"
            if [[ -z "$ver" ]]; then print_error "无法查询最新版本 (API/网络), 请稍后重试或手动指定: core.sh install 1.12.0"; exit 1; fi
            if [[ -n "$ver" ]]; then
                do_install "$ver"
                if [[ ! -f /etc/systemd/system/sing-box.service ]]; then
                    install_service
                fi
            fi
            ;;
        install-pre) ver="$(sb_latest_pre)"; [[ -n "$ver" ]] && { do_install "$ver"; [[ -f /etc/systemd/system/sing-box.service ]] || install_service; } ;;
        update)      do_update ;;
        status)      core_status ;;
        service)     install_service ;;
        uninstall)   do_uninstall ;;
        # 用量统计（clash_api 片段）: 只碰 config/00-clash-api.json 一个文件。
        # 校验/重启/端口复查由 kctl.sh server stats 负责编排（这里只管文件）。
        stats)
            _stats_rc=0
            case "${2:-status}" in
                enable)  stats_write_fragment || _stats_rc=$? ;;
                disable) stats_remove_fragment || _stats_rc=$? ;;
                status)  stats_show ;;
                *)       print_error "用法: core.sh stats {enable|disable|status}"; _stats_rc=2 ;;
            esac
            exit "$_stats_rc"
            ;;
        *)           core_status ;;
    esac
fi
