#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把各种"别人家的订阅格式"转成 sing-box outbound 配置。

客户端面板的 `add` 现在只认自家 share 服务返回的 sing-box JSON, 但用户
手上��订阅五花八门。这个脚本负责先认出来, 再转:

  1. base64 订阅      整份 base64, 解开是一堆 vmess:// vless:// ...
  2. 明文 share URI   一行一个 vmess:// vless:// trojan:// ss:// ...
  3. mihomo YAML 片段 形如
                          - name: "Browser-Dialer"
                            type: socks5
                            server: 10.0.0.5
                            port: 1080
                            udp: true
  4. sing-box JSON     自家 share, 原样透传
  5. mihomo 整份 YAML   proxies: 段 (取 proxies, 忽略 rules 等其他段)

识别顺序即上面的顺序: 从最结构化的往回退, 因为 YAML 和 JSON 都有可靠的
解析器, 而 base64/URI 只能靠特征猜。

用法:
    to_sb.py <输入文件>  --prefix <前缀>
    to_sb.py <输入文件>  --prefix <前缀> --format json|text
输出是 sing-box 的 {"outbounds":[...]}。

设计约束:
  - 只用标准库 + PyYAML (可选)。PyYAML 缺失时降级成一个只认
    "key: value" 的极简 YAML 解析器 —— 用户贴的片段本来就是平铺的,
    足够用。
  - 不联网, 不写文件。识别不了的直接跳过并计数, 绝不猜。
  - **不静默降级**（2026-10 修 / 2026-12 补）: 传输写不出来（xhttp / mkcp / 未知名）
    就明确拒绝并说明, 绝不"不认识就当成 tcp"; 只要写出 tls 段就一定带
    enabled: true; ECH 写不成内核要的 PEM 就**声明不可用**, 绝不塞个内核会 FATAL
    的值。能力判定仍然只由 compat 出（见 _keep 的两道闸门）。
  - **能写的一律真写**（2026-12, V-12/V-74）: httpupgrade 现在按内核 schema 生成
    transport; REALITY 一律补 tls.utls（缺 fp 用 chrome）—— 只补 reality 不补 utls
    会被内核 `FATAL uTLS is required by reality client` 整份拒收。
  - **认得出但不导出的协议显式跳过并说明原因**（2026-12, V-13）: naive+https /
    shadowtls 以前落在 URI_RE 之外, 整份被判"格式未知 共=0", 用户完全看不出为什么
    （见 _SKIP_SCHEMES）。现在会计入"跳过"并给出具体原因, 退出码语义不变。
"""
import base64
import json
import os
import re
import sys
import urllib.parse as up

# --------------------------------------------------------------------------
# PyYAML 可选
# --------------------------------------------------------------------------
try:
    import yaml  # noqa
    HAVE_YAML = True
except Exception:
    HAVE_YAML = False


def parse_yaml_min(text):
    """没有 PyYAML 时的极简兜底: 只支持平铺的 "key: value" 和 "- key: value"。

    用户手贴的 mihomo 片段就是这个形状:
        - name: "Browser-Dialer"
          type: socks5
          server: 10.0.0.5
          port: 1080
          udp: true
    不支持嵌套/多行/锚点 —— 遇到就当没这条, 让上层报告"识别失败",
    总比解析出半吊子数据生成一份坏配置要强。
    """
    out, cur = [], None
    for raw in text.splitlines():
        line = raw.split("#", 1)[0].rstrip() if not raw.strip().startswith("#") else ""
        if not line.strip():
            continue
        m = re.match(r"^\s*-\s*(\w[\w-]*)\s*:\s*(.*)$", line)
        if m:
            cur = {}
            out.append(cur)
            _kv(cur, m.group(1), m.group(2))
            continue
        m = re.match(r"^\s+(\w[\w-]*)\s*:\s*(.*)$", line)
        if m and cur is not None:
            _kv(cur, m.group(1), m.group(2))
    return out


def _kv(d, k, v):
    v = v.strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
        v = v[1:-1]
    d[k] = v


def load_yaml(text):
    if HAVE_YAML:
        return yaml.safe_load(text)
    return parse_yaml_min(text)


# --------------------------------------------------------------------------
# 字段映射
# --------------------------------------------------------------------------
# mihomo/clash 的 type -> sing-box 的 outbound type。值是 (singbox_type, 需要哪些字段)
CLASH_TYPE = {
    "socks5": "socks",
    "socks": "socks",
    "http": "http",
    "ss": "shadowsocks",
    "ssr": "shadowsocksr",
    "vmess": "vmess",
    "vless": "vless",
    "trojan": "trojan",
    "hysteria2": "hysteria2",
    "hy2": "hysteria2",
    "tuic": "tuic",
    "anytls": "anytls",
    "snell": "snell",
    "wireguard": "wireguard",
}

# mihomo 字段名和 sing-box 不一致的, 在这里翻。
# 左边是 mihomo/clash 的键, 右边是 (目标键, 取值函数)
# ★ 本表**当前没有被引用**（真转换在 clash_to_outbound 里逐字段做）, 留着是历史
#   记录。注意 "fingerprint" **不是** uTLS 指纹而是证书 DER 的 sha256 hex, 别照
#   这张表把它映射成 utls —— 会得到 `FATAL unknown uTLS fingerprint`（V-14）。
CLASH_RENAME = {
    "servername": "server_name",
    "sni": "server_name",
    "skip-cert-verify": "insecure",
    "allowInsecure": "insecure",
    "alpn": "alpn",
    "client-fingerprint": "utls",
    "reality-opts": "reality",
    "public-key": "public_key",
    "short-id": "short_id",
}


def _to_bool(v):
    if isinstance(v, bool):
        return v
    return str(v).strip().lower() in ("1", "true", "yes", "on")


def _as_list(v):
    if v is None:
        return []
    if isinstance(v, list):
        return v
    return [x.strip() for x in str(v).split(",") if x.strip()]


def _parse_server_ports(raw):
    """端口跳跃 -> 内核要的 ["起:止"] **字符串**数组 (本文件唯一实现)。

    ★ 镜像: 服务端面板的 src/conf/outbound_uri.py::parse_server_ports 是
      同一套语义的第二份实现 (两套面板各自独立部署, 不能互相 import)。
      两边不许漂移 —— tools/check_share_links.sh 的 D4/D6 用同一条链接跑两个
      导入器比对结果。

    内核侧: option/hysteria2.go:210 ServerPorts badoption.Listable[string],
    元素形态 "start:end" (上游 test/hysteria2_test.go:49 = F.ToString(port,":",port))。
      * 数字数组 -> `cannot unmarshal number into Go ... type string` -> 整份
        客户端配置作废 (一条坏链接废掉全部节点);
      * 只有 server_ports 没有 server_port 是完全合法的 (实测 check 通过)。
    写法都收: "起-止" (本仓库 hysteria2.sh 的 mport / mihomo 的 ports)、
    "起:止"、裸端口 ("30000" -> "30000:30000")。
    解析不出的片段**跳过**, 不抛异常 (一条脏字段不该拖垮整条链接)。
    """
    if isinstance(raw, (list, tuple)):
        raw = ",".join(str(x) for x in raw)
    out = []
    for chunk in str(raw or "").split(","):
        chunk = chunk.strip()
        if not chunk:
            continue
        lo, sep, hi = chunk.partition("-")
        if not sep:
            lo, sep, hi = chunk.partition(":")
        lo, hi = lo.strip(), (hi.strip() if sep else "")
        if not lo.isdigit() or (sep and hi and not hi.isdigit()):
            continue
        if sep and not hi:
            continue
        out.append("%s:%s" % (lo, hi or lo))
    return out


# --------------------------------------------------------------------------
# 转换器的"表达能力"（**不是**内核能力 —— 内核能力只由 compat 出结论）
# --------------------------------------------------------------------------
# 显式 tcp/raw/空: 不写 transport 段就是内核默认 tcp, 语义完全一致。
_TCP_NET = ("", "tcp", "raw", "none")
# to_sb 只会**忠实写出**这几个传输（ws / httpupgrade / grpc / h2-http, 字段映射在
# 本文件里写全、且实测内核接受这种写法）。别的传输一律进闸门: 要么 compat 判内核
# 不可用（xhttp / mkcp）, 要么明确拒绝 —— 绝不再"不认识就当成 tcp"（内核不报错,
# 节点却永远连不上; 本仓库的老毛病, 见 _keep 的两道闸门）。
# httpupgrade 是 2026-12 补的（V-12）: 服务端 lib.sh 早就在发 `type=httpupgrade`
# 链接, 而这里一直把它归进"写不出"闸门 —— 自家节点经链接导入 = 0 节点。
# 内核 schema（实测 1.14.1, host / headers.Host / 两者都写 三种形态 check 全过）:
#   {"type":"httpupgrade","path":"/x","host":"example.com"}
# 写 host 字符串与 lib.sh 的 sb_transport_json_client 产物同形, to_mihomo.py 也是
# 按 tr["host"] 反解成 ws + v2ray-http-upgrade, 两端能对上。
# 内部标记: 只在本文件里流转, 进配置前一定被 _keep 取走（main() 另有一道兜底剥离）。
_TR_KEY = "_sb_unwritable_transport"     # 链接里的传输 to_sb 写不出 -> 传输名
_ECH_KEY = "_sb_ech_not_carried"         # 链接里有 ECH, 但写不成 sing-box 的 PEM 形态
_LOSS_KEY = "_sb_conversion_losses"      # 能力没搬过去但节点保留 -> 声明清单
_REFUSE_KEY = "_sb_refuse_reason"        # 这条出站**不能**进配置 -> 原因（勉强写=整份 FATAL）

_ECH_PEM_BEGIN = "-----BEGIN ECH CONFIGS-----"


def _is_ech_pem(v):
    """sing-box 的 tls.ech.config 只认 PEM（-----BEGIN ECH CONFIGS-----）。

    实测（sing-box 1.14.2 linux/amd64）: 喂 base64 →
    `FATAL initialize outbound[0]: invalid ECH configs pem`, **整份配置作废**。
    所以这里只放行 PEM 原文; 别的形态一律"不写 + 标不可用", 绝不猜。
    """
    return isinstance(v, str) and _ECH_PEM_BEGIN in v


def _raw_query_param(q, key):
    """从**原始** query 串里取参数值。

    不能用 parse_qs/parse_qsl: 它们按 form-encoding 把 '+' 解成空格, 而
    `ech=` / base64 这类取值里 '+' 是字面量（compat 的 uri.py 出于同一原因自己
    写了解析器）。这里只为 ECH 取值服务, 语义与 compat 对齐。
    """
    for chunk in (q or "").split("&"):
        if not chunk:
            continue
        k, _, v = chunk.partition("=")
        if up.unquote(k) == key:
            return up.unquote(v)
    return ""


def _ech_ref(kind, query=None, raw=None):
    """给报告与判定用的"这条链接的 ECH 长什么样"。"""
    return {"kind": kind, "query": query or "", "raw": (raw or "")[:80]}


def _ech_loss_note(ref):
    """ECH 没写进配置时的**显式**声明（绝不静默丢能力）。"""
    ref = ref or {}
    q = ref.get("query") or ""
    raw = ref.get("raw") or ""
    what = ("分享里的 ECH（%s%s）写不成 sing-box 的 tls.ech.config —— 内核只认 PEM"
            "（-----BEGIN ECH CONFIGS-----）, 给的是 %s; 转换器不联网、不能现场取 "
            "ECHConfig, 也绝不写 base64（实测喂 base64 = FATAL invalid ECH configs "
            "pem, 整份配置作废）。**这条节点的 ECH 没有启用**; 若它必须靠 ECH 才能"
            "连通, 表现就是连不上。"
            % (ref.get("kind") or "ECH", ("/" + q) if q else "",
               raw if raw else "运行时查 DNS(HTTPS/SVCB) 的形态"))
    return {"feature": "standard:ech", "source": "to_sb", "what": what}


def _unwritable_reason(name, r=None):
    """转换器写不出这个传输 → 明确拒绝（并说清这不是"内核不支持"的判定）。"""
    return ("本转换器不会写 transport '%s' —— 明确拒绝, 不静默降级成 tcp"
            "（内核侧不会报错, 只会永远连不上）" % (name,))


# --------------------------------------------------------------------------
# uTLS 指纹 / REALITY / 证书钉扎 —— 三件事都"写错就整份配置作废", 所以集中在这里
# --------------------------------------------------------------------------
# 内核 uTLS 认的名字（lib.sh:3058 的 SB_UTLS_FINGERPRINTS 是同一张表）。
# 实测 1.14.1: 名字不认识 -> `FATAL initialize outbound[0]: unknown uTLS
# fingerprint: xxx`, **整份客户端配置作废**（不是单节点失效）。
_UTLS_FPS = ("chrome", "firefox", "edge", "safari", "360", "qq",
             "ios", "android", "random", "randomized")
# 这两个是"每次连接随机挑一个"，语义上等于不固定伪装 —— 非 REALITY 分支保持
# 老行为（不写 utls），REALITY 分支必须给一个（内核要求）。
_RANDOM_FPS = ("random", "randomized")
_DEFAULT_UTLS_FP = "chrome"       # 与 lib.sh:3059 SB_DEFAULT_UTLS_FP 一致

# 链接里证书钉扎的别名。大小写、连字符/下划线、短名长名都收:
#   pinSHA256（本仓库 vless/trojan/hy2/anytls/naive 的写法） / pinsha256
#   certificate_public_key_sha256（内核字段名，第三方客户端也用它）
_PIN_ALIASES = ("pinSHA256", "pinsha256", "pin-sha256", "pin_sha256",
                "certificate_public_key_sha256", "certificate-public-key-sha256",
                "certificatePublicKeySha256")


def _norm_utls_fp(fp):
    """链接/配置里的指纹名 -> 内核 uTLS 认的名字；认不出返回 ""。

    为什么必须白名单: mihomo 的 `fingerprint` 字段是**证书 DER 的 sha256**（64 位
    hex），大量订阅把它和 uTLS 的 `client-fingerprint` 混着写。原样搬进
    tls.utls.fingerprint 得到 `FATAL unknown uTLS fingerprint: <hex>`, 整份配置
    作废、全部节点一起消失（实测 1.14.1）。宁可用默认 chrome。
    """
    f = str(fp or "").strip().lower()
    return f if f in _UTLS_FPS else ""


def _raw_query_param_ci(q, *keys):
    """按**原始** query 串、**大小写不敏感**取参数（pin 专用）。

    不能用 parse_qs: 它按 form-encoding 把 '+' 解成空格, 而 SPKI pin 是标准
    base64, 取值里恰恰会出现 '+'（cert_spki_pin_base64 的输出不保证没有）。
    真机上这就等于"pin 随证书不同而随机损坏"。与 _raw_query_param 同一套写法,
    只是多了大小写不敏感（pinSHA256 / pinsha256 / certificate_public_key_sha256）。
    """
    lows = set(str(k).lower() for k in keys)
    for chunk in (q or "").split("&"):
        if not chunk:
            continue
        k, _, v = chunk.partition("=")
        if up.unquote(k).lower() in lows:
            return up.unquote(v)
    return ""


def _dict_ci(d, *names):
    """在 JSON 对象里按名字取键（大小写不敏感；vmess JSON 的键名不统一）。"""
    low = {str(k).lower(): v for k, v in (d or {}).items()}
    for n in names:
        v = low.get(str(n).lower())
        if v not in (None, ""):
            return str(v)
    return ""


def _valid_pin(pin):
    """校验并归一化证书钉扎值；不可用返回 ""。

    sing-box 的 tls.certificate_public_key_sha256 是 **base64 的 SPKI SHA256**
    （cert_spki_pin_base64 就是 `openssl x509 -pubkey | pkey -pubin -outform der |
    sha256 | base64`）。实测 1.14.1:
        * 非法 base64 -> `FATAL decode config ...: illegal base64 data at input
          byte 3 | cannot unmarshal string into Go value of type [][]uint8`
          —— **整份客户端配置作废**, 一条坏链接拖掉全部节点;
        * 合法 base64 但长度不对（如 6 字节）check 能过, 运行时永远匹配不上,
          就是"看着成功、其实连不上"。
    所以这里只放行"能 base64 解出 32 字节"的值, 其余一律不写并显式声明。
    """
    s = str(pin or "").strip()
    if not s:
        return ""
    # base64url 形态也收（-/_ -> +/），标准形态里没有 - 和 _, 不会误伤
    s = s.replace("-", "+").replace("_", "/")
    try:
        raw = base64.b64decode(s + "=" * (-len(s) % 4), validate=True)
    except Exception:
        return ""
    return s if len(raw) == 32 else ""


def _pin_loss_note(raw):
    """pin 写得进去但形态不对时的**显式声明**（节点保留, 能力说清楚）。"""
    return {"feature": "standard:certificate_public_key_sha256", "source": "to_sb",
            "what": ("链接里的证书钉扎（%s）不是 sing-box 要的形态 —— 内核要 base64 的 "
                     "SPKI SHA256（32 字节）, 给的是 %s; 写进去实测会 FATAL 整份配置"
                     "（illegal base64 data）或永远匹配不上, 所以**没有写** "
                     "tls.certificate_public_key_sha256。这条节点退回常规证书校验: "
                     "服务端若是自签证书, 表现就是连不上。"
                     % (str(raw)[:64], str(raw)[:32]))}


def _utls_loss_note(raw, reality):
    """指纹名不认识 -> 显式声明（REALITY 必须给一个, 回落 chrome）。"""
    return {"feature": "standard:utls", "source": "to_sb",
            "what": ("链接里的 uTLS 指纹 fp=%s 不是内核认的名字（认的只有 %s）, 没有写进 "
                     "tls.utls; %s" % (str(raw)[:32], "/".join(_UTLS_FPS),
                                       ("REALITY 客户端必须带 uTLS, 已回落 %s"
                                        % _DEFAULT_UTLS_FP) if reality
                                       else "该节点没有 ClientHello 伪装"))}


def _ensure_reality_utls(tls, fp):
    """REALITY 客户端**必须**带 uTLS，否则内核直接 FATAL（V-74 的前提）。

    实测 1.14.1, 只补 tls.reality 不补 tls.utls:
        FATAL initialize outbound[0]: uTLS is required by reality client
    —— 整份客户端配置作废, 不只是这个节点连不上。链接缺 fp 时默认 chrome。
    """
    if not (tls.get("reality") or {}).get("enabled"):
        return
    tls["utls"] = {"enabled": True,
                   "fingerprint": _norm_utls_fp(fp) or _DEFAULT_UTLS_FP}


def _reality_refusal(pbk):
    """REALITY 缺公钥 = 写出来就整份 FATAL，必须拒绝这条（而不是写成纯 TLS）。

    实测 1.14.1: `tls.reality` 里 public_key 为空/不是 32 字节 X25519 →
        FATAL initialize outbound[0]: invalid public_key
    这条链接本身是坏的（pbk 丢了）, 降级成纯 TLS 又正是 V-11 那个"导入成功、
    永远连不上"的老坑, 所以只能明确拒绝并说清原因。
    """
    raw = str(pbk or "").strip()
    if raw:
        try:
            dec = base64.urlsafe_b64decode(raw.replace("-", "+").replace("_", "/")
                                           + "=" * (-len(raw) % 4))
        except Exception:
            dec = b""
        if len(dec) == 32:
            return ""
        return ("这条 REALITY 的 pbk 不是 32 字节 X25519 公钥（base64url, 实测内核 "
                "`invalid public_key` = 整份客户端配置 FATAL）, 这条无法导入: "
                "请让服务端重新生成分享链接")
    return ("这条 REALITY 缺 pbk（公钥）—— 没有公钥的 reality 出站实测内核 "
            "`FATAL invalid public_key`, 整份客户端配置作废; 也不能降级成纯 TLS"
            "（那正是「导入成功、永远连不上」的老坑）, 所以这条明确拒绝")


def _apply_insecure(tls, q):
    """insecure 的**既有**语义: 只在链接显式要的时候写 true（'0' 不算）。

    收这几种写法（大小写不敏感）: insecure / allowInsecure / allow_insecure /
    skip-cert-verify。其中 `allow_insecure` 是 tuic.sh:120 自己发的（自签时
    `&allow_insecure=1`）—— 旧实现只认 `insecure`, 于是自家 tuic 自签节点导入后
    严格校验证书, 永远连不上（与 V-14 同一类"链接里有、转换器丢了"）。
    """
    if str(_raw_query_param_ci(q, "insecure", "allowInsecure", "allow_insecure",
                              "skip-cert-verify")
           or "").strip().lower() in ("1", "true"):
        tls["insecure"] = True


def _apply_tls_pin(tls, q, losses):
    """证书钉扎 —— 两条 TLS 分支的**唯一实现**。

    语义（2026-12, V-14）:
      * pin 优先: 链接给了可用的 pinSHA256 就写 tls.certificate_public_key_sha256,
        并**不再写 insecure** —— 两个一起写等于把公钥钉扎的强度拉回"什么都不校验",
        纯属自废武功。
      * 没有 pin（或 pin 形态不可用）时, insecure 原样照旧, 语义不变。
    """
    raw = _raw_query_param_ci(q, *_PIN_ALIASES)
    pin = _valid_pin(raw) if raw else ""
    if pin:
        tls.pop("insecure", None)        # pin 优先, 不与 insecure 叠加
        tls["certificate_public_key_sha256"] = pin
    elif raw:
        # 形态不对: 不写（写了要么 FATAL 要么永远匹配不上）, 但必须说出来
        (losses if losses is not None else []).append(_pin_loss_note(raw))


# --------------------------------------------------------------------------
# 认得出、但**故意不导出**的 scheme —— 显式跳过 + 具体原因（V-13）
# --------------------------------------------------------------------------
# 这两个原来落在 URI_RE 之外: 整份文件被判"格式未知 共=0", 连"跳过 1 条"都没有,
# 用户看不出是"不支持"还是"文件坏了"。现在: 计入 total/skip, 原因进
# --compat-report 与 stderr; 退出码语义不变（没有其它成功节点就是 1）。
_SKIP_SCHEMES = {
    "naive": ("显式跳过: naive:// —— naive 出站要 cronet 库, 官方 1.14.1 实测 "
              "`cronet: library not found` 且整份配置作废; 不生成跑不起来的节点, "
              "请用支持 NaiveProxy 的客户端导入 out/sb_client-<tag>.json"),
    "naive+https": ("显式跳过: naive+https（NaiveProxy）—— 内核 naive 出站依赖 cronet "
                    "库, 官方 1.14.1 实测 FATAL `cronet: library not found`（整份配置"
                    "作废, 不只是这个节点）; 本转换器不生成跑不起来的节点, 该节点请用"
                    "支持 NaiveProxy 的客户端导入 out/sb_client-<tag>.json"),
    "naive+quic": ("显式跳过: naive+quic（NaiveProxy over QUIC）—— 与 naive+https 同因: "
                   "内核 naive 出站依赖 cronet 库, 官方 1.14.1 实测 FATAL "
                   "`cronet: library not found`; 显式跳过并说明, 不假装成功"),
    "shadowtls": ("显式跳过: shadowtls:// —— ShadowTLS v3 是「外壳 + 内层 Shadowsocks」"
                  "两个出站（双 inbound + detour）, 链接里只有外壳 password/sni, "
                  "没有内层 SS 的 method/password, 构造不出可用的 detour 对; 请导入 "
                  "JSON 产物 out/sb_client-<tag>.json（内含成对的两条出站）"),
}


def _skip_scheme_reason(line):
    """这一行的 scheme 是不是"认得出但不导出"; 是则返回具体原因。"""
    s = str(line or "").strip()
    if "://" not in s:
        return ""
    return _SKIP_SCHEMES.get(s.split("://", 1)[0].lower(), "")


def _accept_unique(o, used_tags, seen_sig, rep):
    """同一次导入内去重 + 保证 tag 唯一。返回 False = 这条不要（重复）。

    ★ 内核后果是硬的: `FATAL decode config at ...: duplicate outbound/endpoint
      tag: X` —— 整份客户端配置作废（实测 1.14.1）。而 client.sh 是**按 tag 分文件**
      落盘的（node-<tag>.json 用 `select(.tag == $t)` 收集）, 同一份转换结果里两个
      同名出站会一起进同一个节点文件, 合并进 90-outbounds.json 就是这个 FATAL。
      订阅里重复行是常态（同一条链接发两遍 / 两台机器同名）, 所以:
        * 内容完全相同 -> 丢掉后一条, 计"跳过"并说明（不是静默少一个节点）;
        * 内容不同但重名 -> 改名 <tag>-2 / -3, 两个都保留, 改名记进报告。
    """
    sig = json.dumps({k: v for k, v in o.items() if k != "tag"},
                     sort_keys=True, ensure_ascii=False, default=str)
    if sig in seen_sig:
        _skip_note(rep, "重复节点已去重: 本次导入里有内容完全相同的出站"
                        "（同名重复出站会让内核 `duplicate outbound tag` 整份拒收）")
        return False
    seen_sig.add(sig)
    base = str(o.get("tag") or "node")
    if base in used_tags:
        n = 2
        while "%s-%d" % (base, n) in used_tags:
            n += 1
        o["tag"] = "%s-%d" % (base, n)
        rep.setdefault("renamed_tags", []).append({"from": base, "to": o["tag"]})
    used_tags.add(str(o.get("tag")))
    return True


# --------------------------------------------------------------------------
# 传输层
# --------------------------------------------------------------------------
def _strip_early_data(path):
    """httpupgrade 的 path 去掉 `?ed=2048`（早期数据）。

    sing-box 的 httpupgrade **不支持 early data**, 且服务端按 path 精确匹配 ——
    带着 `?ed=` 过去就是 404（lib.sh:933、:1002 两处注释都写明了）。别的 query
    参数一律不动: 只在"整段 query 全是 ed"时才裁, 不做猜。
    """
    p, sep, q = str(path or "").partition("?")
    if not sep:
        return str(path or "/") or "/"
    chunks = [c for c in q.split("&") if c]
    if chunks and all(c.split("=", 1)[0].lower() == "ed" for c in chunks):
        return p or "/"
    return str(path)


def transport_from_clash(d):
    """mihomo 的 network/ws-opts/grpc-opts/h2-opts -> (transport, 写不出的传输名)。

    ★ 三种返回, 语义必须分清（历史缺陷就是在这里"不认识 → 当成 tcp"）:
        (dict, None)  能忠实写出
        (None, None)  显式 tcp/raw/空 —— 内核默认就是 tcp, 语义一致, 不写 transport 段
        (None, name)  写不出（xhttp / mkcp / 任何没见过的名字）
    """
    net = (d.get("network") or "").strip().lower()
    if net in _TCP_NET:
        return None, None
    t = {}
    if net in ("ws", "websocket"):
        ws = d.get("ws-opts") or {}
        # mihomo **没有** network: httpupgrade —— 它把 httpupgrade 写成
        # `network: ws` + `ws-opts.v2ray-http-upgrade: true`（本仓库 to_mihomo.py
        # 也这么发）。内核有独立的 transport type "httpupgrade"（发 HTTP/1.1
        # Upgrade 头, 不是 WebSocket 升级）, 当成 ws 是"看着对、连不上"。
        # 原文识别这里原来直接 (None, "httpupgrade") 拒收 —— 2026-12 起真写（V-12）。
        path = ws.get("path") or d.get("ws-path") or "/"
        hdrs = (ws.get("headers") or {})
        host = hdrs.get("Host") or d.get("ws-headers", {}).get("Host")
        if _to_bool(ws.get("v2ray-http-upgrade")) or _to_bool(d.get("v2ray-http-upgrade")) \
                or _to_bool(d.get("http-upgrade")):
            t["type"] = "httpupgrade"
            t["path"] = _strip_early_data(path)
            if host:
                t["host"] = host
            return t, None
        t["type"] = "ws"
        t["path"] = path or "/"
        if host:
            t["headers"] = {"Host": host}
    elif net == "grpc":
        g = d.get("grpc-opts") or {}
        t["type"] = "grpc"
        t["service_name"] = g.get("grpc-service-name") or d.get("serviceName") or ""
    elif net == "h2":
        h2 = d.get("h2-opts") or {}
        t["type"] = "http"
        paths = h2.get("path")
        t["path"] = paths if isinstance(paths, str) else (paths or "/")
        host = h2.get("host")
        if isinstance(host, list):
            host = host[0] if host else None
        if host:
            t["host"] = [host]
    else:
        return None, net
    return t, None


# --------------------------------------------------------------------------
# 单个 mihomo proxy -> sing-box outbound
# --------------------------------------------------------------------------
def clash_to_outbound(d, prefix=""):
    if not isinstance(d, dict):
        return None
    ctype = (d.get("type") or "").strip().lower()
    sbtype = CLASH_TYPE.get(ctype)
    if not sbtype:
        return None
    name = str(d.get("name") or d.get("server") or sbtype)
    ob = {"type": sbtype, "tag": _prefixed(prefix, name),
          "server": d.get("server"), "server_port": int(d.get("port") or 0)}
    if not ob["server"] or not ob["server_port"]:
        return None

    # 认证 (socks / http 支持)
    if d.get("username"):
        ob["username"] = str(d["username"])
    if d.get("password"):
        ob["password"] = str(d["password"])

    # TLS
    tls_on = _to_bool(d.get("tls")) or ctype in ("trojan", "hysteria2", "hy2", "tuic", "anytls")
    tls = {}
    if tls_on:
        # ★ 只要写出 tls 段, 就必须显式带 enabled: true。
        #   sing-box 的 TLS 选项默认关; 缺了它:
        #     * anytls / tuic / hy2 → 整份配置 FATAL `initialize outbound[0]: TLS required`
        #       （内核连 check 都过不去, 一条就废掉整批节点）
        #     * vless / trojan     → tls 段被**无声忽略**, 明文去连, 永远 502/超时
        #   实测 M 分享 18 个节点真连 0/18, 精确归因就是这一行。
        tls["enabled"] = True
        if d.get("sni") or d.get("servername"):
            tls["server_name"] = d["servername"] if d.get("servername") else d["sni"]
        elif d.get("server"):
            tls["server_name"] = d["server"]
        if _to_bool(d.get("skip-cert-verify")):
            tls["insecure"] = True
        if d.get("alpn"):
            tls["alpn"] = _as_list(d["alpn"])
        # ★ 只有 client-fingerprint 才是 uTLS 指纹。mihomo 的 `fingerprint` 是
        #   **证书 DER 的 sha256**（64 位 hex）, 原样搬进 tls.utls.fingerprint
        #   实测 `FATAL unknown uTLS fingerprint`, 整份配置作废。它是 sing-box
        #   的 certificate_public_key_sha256 的"近亲", 但算法/编码都不同
        #   （SPKI vs 证书 DER、base64 vs hex）, 没有证书文件就转不了 ——
        #   显式声明损失, 绝不猜。
        fp_raw = d.get("client-fingerprint")
        fp = _norm_utls_fp(fp_raw)
        if fp and fp not in _RANDOM_FPS:
            tls["utls"] = {"enabled": True, "fingerprint": fp}
        elif fp_raw:
            ob.setdefault(_LOSS_KEY, []).append(_utls_loss_note(fp_raw, False))
        if d.get("fingerprint"):
            ob.setdefault(_LOSS_KEY, []).append(
                {"feature": "standard:certificate_public_key_sha256", "source": "to_sb",
                 "what": ("mihomo 的 fingerprint（证书 DER 的 sha256 hex）无法离线转成 "
                          "sing-box 的 tls.certificate_public_key_sha256（base64 的 "
                          "SPKI sha256, 需要证书文件现算）, 没有写 pin; 这条节点走常规"
                          "证书校验 —— 服务端若是自签证书, 表现就是连不上")})
        ro = d.get("reality-opts") or {}
        if ro:
            # REALITY 缺公钥 = 内核 `FATAL invalid public_key`（整份配置作废）
            bad = _reality_refusal(ro.get("public-key") or ro.get("public_key"))
            if bad:
                ob[_REFUSE_KEY] = bad
                return ob
            r = {"enabled": True, "public_key": ro.get("public-key") or ro.get("public_key")}
            if ro.get("short-id"):
                r["short_id"] = ro["short-id"]
            tls["reality"] = r
            # REALITY 必须带 uTLS（内核 FATAL: uTLS is required by reality client）
            _ensure_reality_utls(tls, fp)

    # ECH（mihomo 的 ech-opts）: 语义是"运行时按域名去查 DNS(HTTPS/SVCB 记录)拿
    # ECHConfig"。sing-box 的 tls.ech.config 只吃**静态 PEM** —— 转换器不联网, 取不到;
    # 也绝不把域名/base64 塞进去（内核 FATAL, 整份配置作废）。
    eo = d.get("ech-opts")
    if isinstance(eo, dict) and _to_bool(eo.get("enable")):
        ecfg = eo.get("config") or eo.get("config-path")
        if tls_on and _is_ech_pem(ecfg):
            tls["ech"] = {"enabled": True, "config": str(ecfg)}
        else:
            ob[_ECH_KEY] = _ech_ref("mihomo ech-opts",
                                    query=eo.get("query-server-name"))

    if tls:
        ob["tls"] = tls

    tr, refused_net = transport_from_clash(d)
    if tr:
        ob["transport"] = tr
    if refused_net:
        # 写不出的传输: 绝不静默当 tcp, 交给 _keep 的转换闸门明确处理。
        ob[_TR_KEY] = refused_net

    # 各协议自己的必填字段
    if sbtype in ("shadowsocks", "shadowsocksr"):
        ob["method"] = d.get("cipher") or d.get("method") or "aes-128-gcm"
        ob["password"] = str(d.get("password") or "")
    elif sbtype == "vmess":
        ob["uuid"] = str(d.get("uuid") or "")
        ob["security"] = d.get("cipher") or "auto"
        ob["alter_id"] = int(d.get("alterId") or 0)
    elif sbtype == "vless":
        ob["uuid"] = str(d.get("uuid") or "")
        fl = (d.get("flow") or "").strip()
        if fl:
            ob["flow"] = fl
    elif sbtype == "hysteria2":
        ob["password"] = str(d.get("password") or "")
        up_mb = d.get("up") or d.get("upmbps")
        if up_mb:
            ob["up_mbps"] = int(up_mb)
        ob["obfs"] = {"type": "salamander", "password": d.get("obfs-password") or ""} \
            if d.get("obfs-password") else None
        if ob.get("obfs") is None:
            ob.pop("obfs", None)
        # 端口跳跃: mihomo 写 `ports` (字符串 "起-止", 多个用逗号), sing-box 要
        # server_ports (["起:止"] 字符串)。原来这里**整个丢掉** —— M→SB 转换后
        # 跳跃静默消失: 节点还能连, 但抗封锁能力没了, 而且不报任何东西。
        hop = d.get("ports") or d.get("mport")
        if hop:
            sp = _parse_server_ports(hop)
            if sp:
                ob["server_ports"] = sp
                ob.pop("server_port", None)
    elif sbtype == "tuic":
        ob["uuid"] = str(d.get("uuid") or "")
        ob["password"] = str(d.get("password") or "")
        ob["congestion_control"] = d.get("congestion-controller") or "bbr"
    elif sbtype == "snell":
        # mihomo: psk / version / obfs-opts / reuse / udp
        # sing-box outbound 字段名是 **psk**, 不是 password; version 是数字。
        # 旧实现写 password + 字符串 version, 内核直接 unknown field -> 整份
        # 客户端配置 check 失败 (一条 Snell 拖垮全部节点)。
        ob.pop("password", None)
        ob["psk"] = str(d.get("psk") or d.get("password") or "")
        try:
            ob["version"] = 6 if int(d.get("version") or 4) == 6 else 4
        except (TypeError, ValueError):
            ob["version"] = 4
        oo = d.get("obfs-opts") or {}
        if ob["version"] == 4 and (oo.get("mode") or d.get("obfs")) in ("http", "tls"):
            ob["obfs_mode"] = "http"
            ob["obfs_host"] = str(oo.get("host") or d.get("obfs-host") or "bing.com")
        if _to_bool(d.get("reuse")):
            ob["reuse"] = True
        if d.get("udp") is False:
            ob["network"] = "tcp"
    elif sbtype == "wireguard":
        ob["private_key"] = d.get("private-key") or d.get("privateKey") or ""
        ob["peer_public_key"] = d.get("public-key") or d.get("publicKey") or ""
        ob["local_address"] = _as_list(d.get("ip") or d.get("local-address"))
        ob["mtu"] = int(d.get("mtu") or 1408)

    if sbtype == "anytls":
        ob["password"] = str(d.get("password") or "")

    return ob


# --------------------------------------------------------------------------
# share URI
# --------------------------------------------------------------------------
def _prefixed(prefix, name):
    """给节点名加订阅前缀 —— **幂等**。

    服务端生成的节点名已经带内核标识（SB-…）时，再拼一次前缀会变成
    SB-SB-…；客户端按前缀登记订阅、按名字存节点，重复前缀不会报错，
    只会在列表里堆一串看不出区别的名字。所以已经带前缀就原样返回。
    """
    if not prefix:
        return name
    if name.startswith(prefix):
        return name
    return prefix + name


def uri_to_outbound(line, prefix=""):
    s = line.strip()
    if "://" not in s:
        return None
    scheme = s.split("://", 1)[0].lower()
    rest = s.split("://", 1)[1]

    frag = ""
    if "#" in rest:
        rest, frag = rest.rsplit("#", 1)
    frag = up.unquote(frag)

    if scheme == "vmess":
        return _vmess_uri(rest, frag, prefix)
    # ★ 这个分派必须与 `URI_RE` 认的 scheme **逐个对齐**, 也要与 `_std_uri` 真实现了的
    # 分支对齐。三份清单各写一次、又没有门禁比对, 就是漂移的入口 —— 真机上已经漂了
    # 两处, 形状一模一样（URI_RE 认 → 计入 total → 这里 return None → 节点无声消失）:
    #   · `anytls` : URI_RE 里有, `_std_uri` 里有分支(于是那段是跑不到的死代码),
    #                只有这个分派表漏了。实测 M 分享 19 条里 3 条、SB 自己的普通话
    #                产品 13 条里 2 条 anytls, 全部无声消失。
    #   · `socks5` : URI_RE 写的是 `socks5?`（socks / socks5 都认）, `_URI_TYPE`
    #                也两张都映射到 socks, 而这里只有 "socks"。
    # 门禁 8f 段按 URI_RE 的模式**逐个展开**做一致性断言, 以后再加 scheme 漏在这
    # 里就会红。
    if scheme == "socks5":
        scheme = "socks"
    # 认得出、但故意不导出（naive / shadowtls）: 返回 None 让上层记"跳过 + 原因"
    # —— 具体原因在 _SKIP_SCHEMES, 由 convert() 的逐行循环取。
    if scheme in _SKIP_SCHEMES:
        return None
    if scheme in ("vless", "trojan", "ss", "socks", "http", "hysteria2", "hy2",
                  "tuic", "anytls", "snell"):
        return _std_uri(scheme, rest, frag, prefix)
    return None


def _decode_vmess_payload(rest):
    """vmess:// 是 base64 的整段 JSON (老格式)。"""
    try:
        raw = base64.b64decode(rest + "=" * (-len(rest) % 4))
        return json.loads(raw.decode("utf-8", "replace"))
    except Exception:
        return None


def _vmess_uri(rest, frag, prefix):
    d = _decode_vmess_payload(rest)
    if not isinstance(d, dict):
        return None
    # 名字: vmess:// 的 v2rayN 约定是放在 JSON 的 "ps" 里, base64 串后面
    # **不带** #片段 —— mihomo 会把 #片段一起塞进 base64 解码, 解不开就
    # 把整条订阅判成 0 节点。老链接 (含本面板 2026-10 以前发的) 把名字放在
    # #片段, 两种都认。
    name = str(d.get("ps") or "").strip() or frag
    ob = {"type": "vmess", "tag": _prefixed(prefix, name),
          "server": d.get("add"), "server_port": int(d.get("port") or 0),
          # 标准字段名是 "id"; 本面板 2026-10 之前发出去的链接写的是 "uuid"
          "uuid": d.get("id") or d.get("uuid") or "",
          "security": d.get("scy") or d.get("security") or "auto",
          "alter_id": int(d.get("aid") or 0)}
    if not ob["server"] or not ob["server_port"]:
        return None
    tls = {}
    losses = []
    tlsmode = str(d.get("tls", "")).lower()
    if tlsmode in ("tls", "true", "1", "reality"):
        # ★ tls 段写出来就必须带 enabled（理由同 clash 侧: 缺了它, vless/trojan 会被
        #   内核无声当明文连, 永远连不上）。
        tls["enabled"] = True
        tls["server_name"] = d.get("sni") or d.get("host") or ob["server"]
        if tlsmode == "reality":
            # vmess/trojan + REALITY 的链接: tls 段只"借"目标站点的握手, 真正的
            # 身份校验在 pbk/sid 上。原来这里只认 tls/true/1, 于是 REALITY 链接
            # 被当**明文** vmess 导入 —— 内核不报错, 节点却永远连不通。
            # 缺 pbk / pbk 非法 -> 内核 `FATAL invalid public_key` 整份拒收, 只能拒绝这条。
            pbk = d.get("pbk") or d.get("public_key") or d.get("publicKey") or ""
            bad = _reality_refusal(pbk)
            if bad:
                ob[_REFUSE_KEY] = bad
                return ob
            r = {"enabled": True, "public_key": pbk}
            sid = d.get("sid") or d.get("short_id") or d.get("shortId") or ""
            if sid:
                r["short_id"] = sid
            tls["reality"] = r
        if d.get("alpn"):
            tls["alpn"] = str(d["alpn"]).split(",")
        fp_raw = d.get("fp")
        fp = _norm_utls_fp(fp_raw)
        if fp and fp not in _RANDOM_FPS:
            tls["utls"] = {"enabled": True, "fingerprint": fp}
        elif fp_raw and fp not in _RANDOM_FPS:
            losses.append(_utls_loss_note(fp_raw, bool(tls.get("reality"))))
        # REALITY 必须带 uTLS（内核 FATAL: uTLS is required by reality client）
        _ensure_reality_utls(tls, fp_raw)
        # 证书钉扎: vmess JSON 里可能带 pinSHA256 / certificate_public_key_sha256
        # （本面板 selfsign 的 JSON 产物就是这么写的; 链接里虽然不带, 但第三方
        # 客户端发的 vmess JSON 会带 → 同一个字段名就顺手认了）
        pin_raw = _dict_ci(d, *_PIN_ALIASES)
        pin = _valid_pin(pin_raw) if pin_raw else ""
        if pin:
            tls["certificate_public_key_sha256"] = pin
        elif pin_raw:
            losses.append(_pin_loss_note(pin_raw))
    ech = d.get("ech")
    if ech:
        if tls and _is_ech_pem(ech):
            tls["ech"] = {"enabled": True, "config": str(ech)}
        else:
            ob[_ECH_KEY] = _ech_ref("vmess JSON ech", raw=str(ech))
    if tls:
        ob["tls"] = tls
    if losses:
        ob.setdefault(_LOSS_KEY, []).extend(losses)
    net = (d.get("net") or "tcp").lower()
    if net in ("ws", "websocket"):
        ob["transport"] = {"type": "ws", "path": d.get("path") or "/",
                           "headers": {"Host": d.get("host") or ob["server"]}}
    elif net == "httpupgrade":
        # vmess 的 httpupgrade: JSON 里 net=httpupgrade + path/host。
        # 内核 schema 见文件头 _TCP_NET 那段注释（host 字符串与 headers 都认）。
        tr = {"type": "httpupgrade", "path": _strip_early_data(d.get("path") or "/")}
        hv = d.get("host") or d.get("sni")
        if hv:
            tr["host"] = hv
        ob["transport"] = tr
    elif net == "grpc":
        ob["transport"] = {"type": "grpc", "service_name": d.get("path") or ""}
    elif net == "h2":
        ob["transport"] = {"type": "http", "path": d.get("path") or "/",
                           "host": [d.get("host") or ob["server"]]}
    elif net not in _TCP_NET:
        ob[_TR_KEY] = net
    return ob


def _std_uri(scheme, rest, frag, prefix):
    # 拆 user@host:port
    if "@" in rest:
        userinfo, hostpart = rest.rsplit("@", 1)
    else:
        userinfo, hostpart = "", rest
    q = ""
    if "?" in hostpart:
        hostpart, q = hostpart.split("?", 1)
    qd = {k: v[0] for k, v in up.parse_qs(q, keep_blank_values=True).items()}

    # host:port
    if hostpart.startswith("["):           # [v6]:port
        h, _, p = hostpart.rpartition("]:")
        host = h.lstrip("["); port = p
    elif ":" in hostpart:
        host, _, port = hostpart.rpartition(":")
    else:
        host, port = hostpart, ""
    try:
        port = int(port)
    except ValueError:
        port = 0
    if not host or not port:
        return None
    userinfo = up.unquote(userinfo)
    if ":" in userinfo:
        user, pwd = userinfo.split(":", 1)
    else:
        user, pwd = userinfo, ""

    sbtype = CLASH_TYPE.get(scheme, scheme)
    ob = {"type": sbtype, "tag": _prefixed(prefix, frag),
          "server": host, "server_port": port}

    sec = (qd.get("security") or "").lower()
    # trojan:// 的协议语义**就是** TLS (mihomo / v2rayN / Xray 的链接里
    # security=tls 只是可选冗余)。原来这里只认显式 security, 于是本仓库
    # trojan.sh 漏写 security 的链接被当成**明文 trojan** 导入: 没有 tls 段,
    # 明文去连 TLS 端口, 永远连不上 (内核不报错, 只是不通)。
    # 缺省按 tls 处理; 显式写 security=none 时仍然尊重。
    if not sec and scheme == "trojan":
        sec = "tls"
    net = (qd.get("type") or qd.get("network") or "").lower()

    if scheme == "snell":
        # snell://<psk>@host:port?version=4|6&obfs_mode=http&obfs_host=..#<name>
        # 非官方 URI 方案, 本项目服务端 snell.sh 按这个形状生成; 与本文件
        # to_sb 的解析保持同一套字段名 (单双引号都认, 便于手写)。
        if not user:
            return None
        try:
            cver = int(qd.get("version") or 4)
        except ValueError:
            cver = 4
        ver = 6 if cver == 6 else 4
        ob["version"] = ver
        ob["psk"] = user                      # 内核字段是 psk, 不是 password
        if ver == 4:
            om = (qd.get("obfs_mode") or qd.get("obfs") or "none").lower()
            if om in ("http", "tls"):
                ob["obfs_mode"] = "http"
                ob["obfs_host"] = qd.get("obfs_host") or qd.get("obfs-host") or "bing.com"
        else:
            md = (qd.get("mode") or "default").lower()
            if md in ("default", "unshaped", "unsafe-raw"):
                ob["mode"] = md
        if qd.get("userkey"):
            ob["userkey"] = qd["userkey"]
        if (qd.get("reuse") or "").lower() in ("1", "true", "yes", "on"):
            ob["reuse"] = True
        nm = (qd.get("network") or "").lower()
        if nm in ("tcp", "udp"):
            ob["network"] = nm
        return ob

    if scheme in ("socks", "http"):
        if user:
            ob["username"] = user
        if pwd:
            ob["password"] = pwd
        return ob

    if scheme == "ss":
        # ss://base64(method:pass)@host:port  或  ss://method:pass@host:port
        if ":" not in user:
            try:
                user = base64.b64decode(user + "=" * (-len(user) % 4)).decode("utf-8", "replace")
            except Exception:
                pass
        if ":" in user:
            m, _, pw = user.partition(":")
            ob["method"], ob["password"] = m, pw
        else:
            ob["method"], ob["password"] = "aes-128-gcm", user
        return ob

    if scheme == "vless":
        ob["uuid"] = user
        if qd.get("flow"):
            ob["flow"] = qd["flow"]
    elif scheme == "trojan":
        ob["password"] = user
    elif scheme in ("hysteria2", "hy2"):
        ob["password"] = user
        # 只在**真有密码**时才写 obfs。别人家的链接可能带
        # `obfs=none&obfs-password=` (M / 老版 X 都这么发过):
        #   * 写进 obfs 会得到一个内核 check 不过的 outbound -> 整份客户端配置
        #     失效, 一条坏链接拖掉全部节点;
        #   * mihomo 更直接: "missing obfs password" -> 整条订阅 0 节点。
        # 不写 obfs 就是"无混淆", 语义与 obfs=none 完全一致。
        if qd.get("obfs") == "salamander" and qd.get("obfs-password"):
            ob["obfs"] = {"type": "salamander", "password": qd["obfs-password"]}
        # 端口跳跃 (mport): 内核要 `badoption.Listable[string]`, 元素形如
        # "起:止" (option/hysteria2.go:210; 上游自己的测试就是
        # []string{F.ToString(port, ":", port)}, test/hysteria2_test.go:49)。
        # 本仓库自己的链接写的是 "起-止" (hysteria2.sh 的 mport), 必须换成 ":"
        # 且**保持字符串**: 写成数字数组会得到内核硬错误
        #   outbounds[0].server_ports: json: cannot unmarshal number into Go
        #   value of type string
        # 一条坏链接直接废掉整份客户端配置。另外只有**真的解析出范围**时才
        # pop server_port, 否则出站会既没有 server_port 也没有 server_ports,
        # 变成没有地址的节点 (旧代码就是这样: 链接写 30000-31000 -> 参数为空
        # 数组 + server_port 被删)。
        if qd.get("mport"):
            ports = _parse_server_ports(qd["mport"])
            if ports:
                ob["server_ports"] = ports
                ob.pop("server_port", None)
        if qd.get("upmbps"):
            ob["up_mbps"] = int(qd["upmbps"])
    elif scheme == "tuic":
        ob["uuid"], ob["password"] = user, pwd
        ob["congestion_control"] = "bbr"
    elif scheme == "anytls":
        ob["password"] = user

    # TLS / Reality
    # ★ 这一段的顺序与"谁优先"是硬约束, 别随手调:
    #     reality → 强制补 utls（否则内核 FATAL "uTLS is required by reality client"）,
    #     pin      → 优先于 insecure（两个一起写等于什么都校验都放弃）,
    #     insecure → 没有 pin 时保持既有语义（只有显式 1/true 才算）。
    tls = {}
    losses = []
    if sec in ("tls", "reality", "xtls"):
        tls["enabled"] = True
        sni = qd.get("sni") or qd.get("host") or qd.get("peer") or host
        tls["server_name"] = sni
        if sec == "reality":
            pbk = qd.get("pbk") or qd.get("public_key") or qd.get("publicKey") or ""
            bad = _reality_refusal(pbk)
            if bad:
                ob[_REFUSE_KEY] = bad
                return ob
            r = {"enabled": True, "public_key": pbk}
            sid = qd.get("sid") or qd.get("short_id") or qd.get("shortId") or ""
            if sid:
                r["short_id"] = sid
            tls["reality"] = r
        if qd.get("alpn"):
            tls["alpn"] = qd["alpn"].split(",")
        fp_raw = qd.get("fp")
        fp = _norm_utls_fp(fp_raw)
        if fp and fp not in _RANDOM_FPS:
            tls["utls"] = {"enabled": True, "fingerprint": fp}
        elif fp_raw and fp not in _RANDOM_FPS:
            # 名字不认识: 写进去 = FATAL unknown uTLS fingerprint（实测）, 不写
            losses.append(_utls_loss_note(fp_raw, bool(tls.get("reality"))))
        _ensure_reality_utls(tls, fp_raw)
        _apply_insecure(tls, q)
        _apply_tls_pin(tls, q, losses)
    elif scheme in ("hysteria2", "hy2", "tuic", "anytls"):
        tls = {"enabled": True, "server_name": qd.get("sni") or qd.get("peer") or host}
        # ★ AnyTLS + REALITY（V-11）: anytls.sh:288 的链接是
        #     anytls://pw@ip:port?sni=..&insecure=0&pbk=..&sid=..
        #   它**不带 security 参数**（anytls 没有这个概念）, 所以只认 security
        #   的旧实现把 pbk/sid 整对丢掉 → 导入成纯 TLS, 报告还是"成功=1",
        #   节点必然连不上（KB §5.1 / §11-2）。这里按 pbk 是否存在判定。
        #   无 pbk 时**保持纯 TLS 行为完全不变**（不写 reality / 不写 utls）。
        if scheme == "anytls" and qd.get("pbk"):
            pbk = qd["pbk"]
            bad = _reality_refusal(pbk)
            if bad:
                ob[_REFUSE_KEY] = bad
                return ob
            r = {"enabled": True, "public_key": pbk}
            if qd.get("sid"):
                r["short_id"] = qd["sid"]
            tls["reality"] = r
            # 只补 reality 不补 utls 会被内核整份拒收（V-74 前提）
            _ensure_reality_utls(tls, qd.get("fp"))
        _apply_insecure(tls, q)
        _apply_tls_pin(tls, q, losses)
    # ECH: sing-box 只认 PEM。X 侧链接写的是 "域名+DoH"（运行时去查该域名的
    # HTTPS/SVCB 记录拿 ECHConfig）, mihomo 是 ech-opts（同一种 DNS 形态）。
    # 转换器不联网 → 取不到; 也绝不把域名/base64 写进 tls.ech.config
    # （内核 FATAL: invalid ECH configs pem, 整份配置作废）。
    ech_raw = _raw_query_param(q, "ech") or _raw_query_param(q, "pcs") \
        or _raw_query_param(q, "vcn")
    if ech_raw:
        if tls and _is_ech_pem(ech_raw):
            tls["ech"] = {"enabled": True, "config": ech_raw}
        else:
            ob[_ECH_KEY] = _ech_ref("链接 ech 参数", raw=ech_raw)
    if tls:
        ob["tls"] = tls
    if losses:
        ob.setdefault(_LOSS_KEY, []).extend(losses)

    # 传输
    if net in ("ws", "websocket"):
        tr = {"type": "ws", "path": up.unquote(qd.get("path", "/")) or "/"}
        if qd.get("host"):
            tr["headers"] = {"Host": qd["host"]}
        elif qd.get("sni"):
            tr["headers"] = {"Host": qd["sni"]}
        ob["transport"] = tr
    elif net == "httpupgrade":
        # V-12: 服务端 lib.sh:1008 一直在发 `type=httpupgrade` 的链接, 这里一直
        # 归进"写不出"闸门 → 自家节点经链接导入 = 0 节点。内核 1.14.1 对
        #   {"type":"httpupgrade","path":..,"host":..}
        # 实测 check 通过（host 字符串 / headers.Host / 两者都有 三种形态都过）。
        # 用 host 字符串: 与 lib.sh sb_transport_json_client 的产物同形,
        # to_mihomo.py:300-304 也按 tr["host"] 反解成 ws + v2ray-http-upgrade。
        tr = {"type": "httpupgrade",
              "path": _strip_early_data(up.unquote(qd.get("path") or "/"))}
        hv = qd.get("host") or qd.get("sni")
        if hv:
            tr["host"] = hv
        ob["transport"] = tr
    elif net == "grpc":
        ob["transport"] = {"type": "grpc",
                           "service_name": up.unquote(qd.get("serviceName") or qd.get("path") or "")}
    elif net in ("h2", "http"):
        ob["transport"] = {"type": "http",
                           "path": up.unquote(qd.get("path") or "/"),
                           "host": [qd.get("host") or qd.get("sni") or host]}
    elif net not in _TCP_NET:
        # xhttp / mkcp / 任何没见过的传输: 绝不静默当 tcp。
        ob[_TR_KEY] = net
    return ob


# --------------------------------------------------------------------------
# 三家互通的 compat 判定层（compat2.py + vendored proxy_node_compat）已随互通一起移除。
# 注意: **转换闸门**（本转换器写不写得出的传输 / ECH）不是互通带来的, 它留在这里 ——
# 见下面 _keep()。


# --------------------------------------------------------------------------
# 输入分类
# --------------------------------------------------------------------------
# ★ 这张表必须同时满足两件事, 加 scheme 前先想清楚要哪一种:
#   1. "能导出的" -> 这里要有, uri_to_outbound 的分派要有, _std_uri 要有分支;
#   2. "认得出但故意不导出的" -> 这里要有（否则整份文件判"格式未知 共=0",
#      连一条跳过记录都没有 —— V-13）, 由 _SKIP_SCHEMES 给出具体原因。
# 2026-12 补的 naive+https / naive+quic / shadowtls 属于第 2 类。
URI_RE = re.compile(
    r"^(vmess|vless|trojan|ss|socks5?|http|hysteria2|hy2|tuic|anytls|snell"
    r"|naive\+https|naive\+quic|naive|shadowtls)://", re.I)


def looks_base64_sub(text):
    """整份是 base64 且解开后有明显的 share URI。"""
    t = text.strip()
    if not t or "\n" in t:
        return False
    if URI_RE.match(t):
        return False
    if not re.fullmatch(r"[A-Za-z0-9+/=\s]+", t):
        return False
    try:
        dec = base64.b64decode(t + "=" * (-len(t) % 4)).decode("utf-8", "replace")
    except Exception:
        return False
    return bool(URI_RE.search(dec))


def convert(data, prefix=""):
    """返回 (outbounds, 报告 dict)。"""
    rep = {"total": 0, "ok": 0, "skip": 0, "reasons": {}}

    def _note(r):
        rep["skip"] += 1
        rep["reasons"][r] = rep["reasons"].get(r, 0) + 1

    def _keep(ob, uri=None, tag=None):
        """闸门。返回 True = 这条出站可以进配置。

        **转换闸门**（本转换器写不写得出 —— 不是内核能力）:
        链接里的传输 / ECH, to_sb 写不出就**明确拒绝**, 绝不静默降级成 tcp、
        也绝不静默丢 ECH。标记由 uri_to_outbound / clash_to_outbound 挂在出站
        dict 上（_TR_KEY / _ECH_KEY）, 这里第一件事就是取走 —— 保证内部键绝不
        会落进配置文件。

        为什么必须"写不出就拒": 静默成 tcp 的出站内核不报错, 只是永远连不上
        （M 分享的 xhttp 节点就是这样被"导入成功"的）。

        （互通期的第二道 compat 闸门已随互通移除; 上面这道是转换器自身的表达
          能力闸门, 与互通无关, 保留。ECH 的损失**照旧显式声明**, 不静默丢。）
        """
        tr_ref = ob.pop(_TR_KEY, None)
        ech_ref = ob.pop(_ECH_KEY, None)
        loss_ref = ob.pop(_LOSS_KEY, None) or []
        refuse = ob.pop(_REFUSE_KEY, None)
        if tr_ref:
            _note(_unwritable_reason(tr_ref, None))
            return False
        if refuse:
            _note(refuse)
            return False
        if ech_ref:
            rep.setdefault("conversion_losses", []).append(_ech_loss_note(ech_ref))
        # pin / uTLS 这类"节点保留、能力没搬过去"的损失: 逐条显式声明
        for d in loss_ref:
            rep.setdefault("conversion_losses", []).append(d)
        return True

    text = data.decode("utf-8", "replace") if isinstance(data, bytes) else data

    # 1) sing-box JSON
    try:
        j = json.loads(text)
        if isinstance(j, dict) and isinstance(j.get("outbounds"), list):
            obs = [o for o in j["outbounds"] if isinstance(o, dict)
                   and o.get("type") not in ("selector", "urltest", "direct", "block", "dns")]
            rep["format"] = "sing-box-json"
            rep["total"] = len(obs)
            keep = []
            for o in obs:
                if prefix and o.get("tag"):
                    o["tag"] = _prefixed(prefix, o["tag"])
                if _keep(o, tag=o.get("tag")):
                    keep.append(o)
            rep["ok"] = len(keep)
            return keep, rep
        if isinstance(j, list):
            rep["format"] = "mihomo-json"
            return _from_clash_list(j, prefix, rep, _keep)
    except Exception:
        pass

    # 2) YAML (mihomo 片段 / 整份)
    if re.search(r"^\s*(-\s+)?(name|proxies|proxy-groups)\s*:", text, re.M):
        try:
            y = load_yaml(text)
        except Exception:
            y = None
        if isinstance(y, dict):
            lst = y.get("proxies") or []
            rep["format"] = "mihomo-yaml"
            return _from_clash_list(lst, prefix, rep, _keep)
        if isinstance(y, list):
            rep["format"] = "mihomo-yaml-list"
            return _from_clash_list(y, prefix, rep, _keep)

    # 3) base64 订阅
    if looks_base64_sub(text):
        try:
            text = base64.b64decode(text.strip() + "=" * (-len(text.strip()) % 4)).decode("utf-8", "replace")
        except Exception:
            pass

    # 4) 明文 share URI, 一行一个
    lines = [l for l in text.splitlines() if l.strip()]
    if lines and sum(1 for l in lines if URI_RE.match(l.strip())) >= max(1, len(lines) // 2):
        rep["format"] = "share-uri"
        obs = []
        used_tags, seen_sig = set(), set()
        for l in lines:
            l = l.strip()
            if not l:
                continue
            # ★ 不匹配 URI_RE 的行**也要报出来**。原来这里是裸 `continue` —— 连
            #   `rep["total"]` 都不加, 于是这些行在 to_sb 自己的报告里也**完全不存在**
            #   （不是"跳过 1 条", 是根本不计数）。真机实测: SB 自己的普通话产品有
            #   13 行, 而 to_sb 报 `共=11` —— naive+https 与 shadowtls 这两行就是
            #   这样消失的; M 那边同理。注释行(`#`)是有意不算的, 走下面那支。
            if l.startswith("#"):
                continue
            # ★ "认得出但故意不导出"的协议（naive / shadowtls）: 先记"跳过 + 具体
            #   原因"再 continue。它们的 scheme 现在也在 URI_RE 里（否则整份文件
            #   会落到"格式未知 共=0", 一条解释都没有 —— V-13）。
            sk = _skip_scheme_reason(l)
            if sk:
                rep["total"] += 1
                # 机器可读的计数（--compat-report 里能直接看出跳了哪几类）
                _sch = l.split("://", 1)[0].lower()
                _ss = rep.setdefault("skip_schemes", {})
                _ss[_sch] = _ss.get(_sch, 0) + 1
                _note(sk)
                continue
            if not URI_RE.match(l):
                rep["total"] += 1
                _note("URI 协议未收录: %s" % (l.split("://", 1)[0] if "://" in l else l[:24]))
                continue
            rep["total"] += 1
            try:
                o = uri_to_outbound(l, prefix)
            except Exception as e:
                o = None
                _note("解析异常: %s" % type(e).__name__)
            if not o:
                _note("不支持的 URI: %s" % l.split("://", 1)[0])
                continue
            # 原文链接一并交给 compat: 它是"节点是什么"的唯一可信来源
            # （to_sb 遇到没写的传输是静默降级, 只看出站看不出问题）
            if not _keep(o, uri=l, tag=o.get("tag")):
                continue
            if not _accept_unique(o, used_tags, seen_sig, rep):
                continue
            obs.append(o)
            rep["ok"] += 1
        return obs, rep

    rep["format"] = "未知"
    return [], rep


def _skip_note(rep, msg):
    """记一条"跳过 + 原因"。

    ★ 必须是**模块级**函数: `_note` 是 convert() 内部的闭包, 模块级函数里根本
      调不到它。原来 `_from_clash_list` 直接调 `_note` —— 于是**任何一条**不能
      转换的代理 (不认识的 type / 值非法触发异常) 都会抛 NameError, 把整批
      转换炸掉: 实测 M 分享的 19 节点订阅喂进来 -> 0 导入; 把唯一那条脏值
      剔掉之后 18/18 通过。这就是"一条坏条目毁掉整批"。
    纪律: 单条异常只跳过那一条并记录原因, 绝不影响同批其它节点。
    """
    rep["skip"] = rep.get("skip", 0) + 1
    reasons = rep.setdefault("reasons", {})
    reasons[msg] = reasons.get(msg, 0) + 1


def _from_clash_list(lst, prefix, rep, _keep=None):
    rep["total"] = len(lst)
    obs = []
    used_tags, seen_sig = set(), set()
    for d in lst:
        try:
            o = clash_to_outbound(d, prefix)
        except Exception:
            o = None
        if not o:
            _skip_note(rep, "不支持的 clash type: %s" % (d.get("type") if isinstance(d, dict) else "?"))
            continue
        # mihomo 的 proxies 里没有分享原文（除了 yaml 片段本身）, 所以只能用出站判;
        # 原始片段由 compat 的 raw_fields 保真（不变式 I1）。
        if _keep is not None and not _keep(o, tag=o.get("tag")):
            continue
        # 重名/重复: mihomo 的 proxies 里重名很常见（同一份订阅里的多台机器同名）
        if not _accept_unique(o, used_tags, seen_sig, rep):
            continue
        obs.append(o)
        rep["ok"] += 1
    return obs, rep


def main():
    args = sys.argv[1:]
    if not args:
        print("用法: to_sb.py <输入文件> [--prefix P] [--compat-report R]", file=sys.stderr)
        return 2
    path = args[0]
    prefix = ""
    if "--prefix" in args:
        prefix = args[args.index("--prefix") + 1] + "-"
    elif "--prefix" in args[:-1]:
        prefix = ""
    report = ""
    if "--compat-report" in args:
        report = args[args.index("--compat-report") + 1]
    try:
        data = open(path, "rb").read()
    except OSError as e:
        print("读不到 %s: %s" % (path, e), file=sys.stderr)
        return 1
    obs, rep = convert(data, prefix)
    # 兜底: 内部标记（_sb_*）绝不会进配置 —— 内核 DisallowUnknownFields/解码是严格的,
    # 一个内部键就能让整份配置作废。_keep 已经取走过它们, 这里再兜一道。
    obs = [{k: v for k, v in o.items() if not str(k).startswith("_sb_")} for o in obs]
    json.dump({"outbounds": obs}, sys.stdout, ensure_ascii=False, indent=1)
    sys.stderr.write("[to_sb] 格式=%s 共=%d 成功=%d 跳过=%d %s\n" % (
        rep.get("format"), rep["total"], rep["ok"], rep["skip"],
        ("跳过原因=" + json.dumps(rep["reasons"], ensure_ascii=False)) if rep["reasons"] else ""))
    if rep.get("conversion_losses"):
        sys.stderr.write("[to_sb] 转换损失 %d 条（能力没搬过去, 已保留节点并显式声明）: %s\n"
                         % (len(rep["conversion_losses"]),
                            "；".join(d["what"][:90] for d in rep["conversion_losses"][:3])))
    if rep.get("renamed_tags"):
        sys.stderr.write("[to_sb] 重名出站已改名 %d 条（内核 duplicate tag = 整份配置 FATAL）: %s\n"
                         % (len(rep["renamed_tags"]),
                            ", ".join("%s->%s" % (d["from"], d["to"])
                                      for d in rep["renamed_tags"][:5])))
    # compat 全量结果（losses / unknowns / extensions / raw_uri 都在里面）落盘一份,
    # 给 client.sh 打印与事后核对用 —— 节点文件里**绝不能**塞这些键, 内核会拒绝。
    if report:
        try:
            with open(report, "w", encoding="utf-8") as fh:
                json.dump(rep, fh, ensure_ascii=False, indent=1)
        except OSError as e:
            sys.stderr.write("[to_sb] compat 报告写不进去: %s\n" % e)
    return 0 if obs else 1


if __name__ == "__main__":
    sys.exit(main())