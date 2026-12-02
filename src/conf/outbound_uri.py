#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
outbound_uri.py — 代理分享链接 -> sing-box outbound

schema 基线: sing-box v1.14.1 (SagerNet/sing-box@v1.14.1 option/*.go)
已按该版本实际结构实现, 不使用任何记忆/臆测字段:
  socks        server, server_port, version(4/4a/5), username, password
  http         server, server_port, username, password, tls, path, headers
  shadowsocks  server, server_port, method(必填), password(必填), plugin, plugin_opts
  vmess        server, server_port, uuid(必填), security, alter_id, tls, transport, packet_encoding
  vless        server, server_port, uuid(必填), flow, tls, transport
  trojan       server, server_port, password(必填), tls, transport
  hysteria2    server, server_port, password, up_mbps, down_mbps, obfs, tls
  tuic         server, server_port, uuid(必填), password, congestion_control, udp_relay_mode, tls
  anytls       server, server_port, password, tls
  shadowtls    server, server_port, version, password, tls
  naive        server, server_port, username, password, tls   (需内核带 cronet)
  snell        server, server_port, version(4/6), psk(必填), userkey, reuse,
                network, obfs_mode/obfs_host (v4) 或 mode (v6)

设计约束(对应需求 十二/十三):
  * 每种 scheme 一个独立 parser, 不做"万能 URL 解析器"
  * 任何必填项缺失/非法 -> 直接失败并说明原因, 绝不产出半残配置
  * 敏感值只在 preview 中以掩码出现, 由本脚本负责掩码后再交给面板显示

输出 (stdout, 单个 JSON 对象):
  {"ok":true,"scheme":..,"type":..,"name":..,"outbound":{..},"preview":[[标签,值],..]}
  {"ok":false,"error":"原因"}
"""

import base64
import binascii
import json
import re
import sys
import urllib.parse as up

# sing-box v1.14.1 ShadowsocksOutboundOptions.Method 枚举
SS_METHODS = [
    "none", "aes-128-gcm", "aes-192-gcm", "aes-256-gcm",
    "chacha20-ietf-poly1305", "xchacha20-ietf-poly1305",
    "2022-blake3-aes-128-gcm", "2022-blake3-aes-256-gcm",
    "2022-blake3-chacha20-poly1305",
    "aes-128-ctr", "aes-192-ctr", "aes-256-ctr",
    "aes-128-cfb", "aes-192-cfb", "aes-256-cfb",
    "rc4-md5", "chacha20-ietf", "xchacha20",
]
VMESS_SECURITY = ["auto", "none", "zero", "aes-128-cfb", "aes-128-gcm", "chacha20-poly1305"]
UUID_RE = re.compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
HOST_RE = re.compile(r"^[A-Za-z0-9._\-一-鿿]+$|^[0-9A-Fa-f:]+$")


class UriError(Exception):
    """分享链接无法解析 —— 消息即给用户看的原因"""


# ----------------------------------------------------------------- 基础工具
def b64d(s):
    """base64 解码, 容忍 URL-safe / 缺 padding"""
    s = s.strip().replace("\n", "").replace("\r", "")
    s = s.replace("-", "+").replace("_", "/")
    s = up.unquote(s)
    s += "=" * (-len(s) % 4)
    try:
        return base64.b64decode(s, validate=False).decode("utf-8", "strict")
    except (binascii.Error, UnicodeDecodeError, ValueError) as e:
        raise UriError("base64 解码失败 (%s)" % e)


def mask_uuid(u):
    """UUID 脱敏: 与密码同一口径。保留首尾各 4 位便于人工核对, 中间一律掩码。
    面板对"列出出站"也只显示"认证=已配置", 这里保持一致。"""
    u = str(u)
    if len(u) <= 8:
        return "******** (已配置)"
    return "%s****%s (已配置)" % (u[:4], u[-4:])


def mask(v):
    """凭据脱敏: 固定长度掩码, 不回显原文也不回显长度
    (回显长度会缩小暴力破解空间, 且与"从远程配置导入"的预览口径不一致)"""
    return "******** (已配置)" if str(v) else "(空)"


def check_host(h, ctx):
    h = (h or "").strip()
    if not h:
        raise UriError("%s: 服务器地址为空" % ctx)
    if any(c.isspace() for c in h):
        raise UriError("%s: 服务器地址含空格" % ctx)
    if h.startswith("[") and h.endswith("]"):
        h = h[1:-1]
    if not re.match(r"^[A-Za-z0-9._\-]+$", h) and not re.match(r"^[0-9A-Fa-f:]+$", h):
        raise UriError("%s: 服务器地址非法: %r" % (ctx, h))
    return h


def check_port(p, ctx, default=None):
    p = (p or "").strip()
    if not p:
        if default is not None:
            return default
        raise UriError("%s: 缺少端口" % ctx)
    if not p.isdigit():
        raise UriError("%s: 端口不是数字: %r" % (ctx, p))
    p = int(p)
    if not (1 <= p <= 65535):
        raise UriError("%s: 端口超出范围 1-65535: %d" % (ctx, p))
    return p


def check_uuid(u, ctx):
    u = (u or "").strip()
    if not u:
        raise UriError("%s: 缺少 UUID" % ctx)
    if not UUID_RE.match(u):
        raise UriError("%s: UUID 格式非法: %r" % (ctx, u))
    return u.lower()


def parse_server_ports(raw):
    """端口跳跃列表 -> 内核要的 ["起:止"] 字符串数组。

    ★ 这是 hysteria2 端口跳跃的**唯一实现**, 客户端侧
      src/client/to_sb.py 里的 _parse_server_ports 是它的镜像 (两套面板各自
      独立部署, 不能互相 import), 两边语义必须一致:
      test/check_share_links.sh 的 D4/D6 会用同一条链接跑两个导入器比对。
    内核侧: option/hysteria2.go:210 ServerPorts badoption.Listable[string],
    元素是 "start:end" (上游 test/hysteria2_test.go:49 = F.ToString(port, ":", port))。
    写成数字数组 = `cannot unmarshal number into Go value of type string`,
    一条坏链接直接废掉整份客户端配置。
    链接里的三种写法都收: "30000-31000" (本仓库 hysteria2.sh 的 mport)、
    "30000:31000"、"30000,31001" (裸端口 -> "30000:30000")。
    非法项 -> UriError (绝不产出半残配置)。
    """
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
            raise UriError("server_ports 端口范围非法: %r (要 \"起-止\" / \"起:止\" / 单端口)" % chunk)
        if sep and not hi:
            raise UriError("server_ports 端口范围非法: %r (缺少结束端口)" % chunk)
        lo_n, hi_n = int(lo), int(hi or lo)
        if not (1 <= lo_n <= 65535 and 1 <= hi_n <= 65535):
            raise UriError("server_ports 端口超出范围 1-65535: %r" % chunk)
        out.append("%s:%s" % (lo_n, hi_n))
    return out


def split_hostport(s, ctx):
    """拆 host:port, 支持 [IPv6]:port / 裸 IPv6 / host:port / host
    注意: SIP002 会在端口后带路径 (host:443/?plugin=..), 在这里一并丢弃"""
    s = (s or "").strip()
    if not s:
        raise UriError("%s: 地址为空" % ctx)
    if s.startswith("["):
        end = s.find("]")
        if end < 0:
            raise UriError("%s: IPv6 地址缺少 ']'" % ctx)
        host = s[1:end]
        rest = s[end + 1:].split("/", 1)[0]      # 丢弃 ']:443/xxx' 中的路径
        if rest.startswith(":"):
            return host, rest[1:]
        if rest:
            raise UriError("%s: IPv6 地址后有多余内容 %r" % (ctx, rest))
        return host, ""
    if s.count(":") > 1:                          # 裸 IPv6, 无端口
        return s.split("/", 1)[0], ""
    base = s.partition("/")[0]
    if ":" in base:
        host, _, port = base.rpartition(":")
        return host, port
    return base, ""                               # 无端口: 交由调用方按协议默认值处理
    if s.startswith("["):
        end = s.find("]")
        if end < 0:
            raise UriError("%s: IPv6 地址缺少 ']'" % ctx)
        host = s[1:end]
        rest = s[end + 1:]
        if rest.startswith(":"):
            return host, rest[1:]
        if rest:
            raise UriError("%s: IPv6 地址后有多余内容 %r" % (ctx, rest))
        return host, ""
    if s.count(":") > 1:                      # 裸 IPv6, 无端口
        return s, ""
    if ":" in s:
        host, _, port = s.rpartition(":")
        return host, port
    return s, ""


def q1(qs, key, default=""):
    """取 query 单值 (大小写不敏感, 兼容 fp/client-fingerprint 等别名)"""
    if not qs:
        return default
    for k, v in qs.items():
        if k.lower() == key.lower():
            return v[0] if v else default
    return default


def truthy(v):
    return str(v).strip().lower() in ("1", "true", "yes", "on")


def build_tls(sni="", insecure=False, alpn="", fp="", reality_pbk="", reality_sid=""):
    """构造 OutboundTLSOptions (v1.14 字段名: enabled/server_name/insecure/alpn/utls/reality)"""
    tls = {"enabled": True}
    if sni:
        tls["server_name"] = sni
    if insecure:
        tls["insecure"] = True
    if alpn:
        tls["alpn"] = [x for x in alpn.split(",") if x]
    if fp:
        tls["utls"] = {"enabled": True, "fingerprint": fp}
    if reality_pbk:
        r = {"enabled": True, "public_key": reality_pbk}
        if reality_sid:
            r["short_id"] = reality_sid
        tls["reality"] = r
    return tls


def build_transport(net, host, path, service_name, ctx):
    """V2RayTransportOptions: http / ws / grpc / httpupgrade (1.14 枚举)"""
    net = (net or "").strip().lower()
    if not net or net in ("tcp", "none", ""):
        return None
    if net == "ws":
        t = {"type": "ws"}
        if path:
            t["path"] = path
        if host:
            t["headers"] = {"Host": host}
        return t
    if net == "grpc":
        # gRPC 的 service_name 是**独立参数**, 不是 Host 头:
        #   * 链接里叫 serviceName / service_name (v2rayN / Xray 约定);
        #   * 老链接、以及一些客户端把服务名塞在 path 里 —— 只作兜底。
        # host 在 gRPC 里没有位置 (Host 头只属于 ws/http), 原来拿 host 当
        # service_name, 于是 `host=example.com&serviceName=my-svc` 的链接会
        # 生成 service_name=example.com: 服务端匹配不到 handler, 必然断开,
        # 而客户端不报错。查询串里又带 host 又带 serviceName 是最常见的形态。
        t = {"type": "grpc"}
        sn = str(service_name or "").strip()
        if not sn:
            sn = str(path or "").strip()
        if sn:
            t["service_name"] = sn
        return t
    if net == "http":
        t = {"type": "http"}
        if host:
            t["host"] = [x for x in host.split(",") if x]
        t["path"] = path or "/"
        return t
    if net == "httpupgrade":
        # 绝不带 early_data: sing-box 的 httpupgrade 不支持, 且路径精确匹配,
        # 多余的 ?ed= 参数直接 404。
        t = {"type": "httpupgrade"}
        if host:
            t["host"] = host
        t["path"] = path or "/"
        return t
    raise UriError("%s: 不支持的传输方式 type=%r (本面板支持 tcp/ws/grpc/http/httpupgrade)" % (ctx, net))


# ----------------------------------------------------------------- ss://
def parse_ss(uri, name):
    """ss://  SIP002: ss://BASE64(method:password)@host:port/?plugin=..#name
              legacy:  ss://BASE64(method:password@host:port)#name"""
    ctx = "ss://"
    body = uri[5:]
    body = body.split("?", 1)
    query = up.parse_qs(body[1]) if len(body) > 1 else {}
    core = body[0]

    if "@" in core:
        userinfo, _, tail = core.rpartition("@")
        hostport = tail.split("/", 1)[0]
        if ":" in userinfo and not re.match(r"^[A-Za-z0-9+/=_-]+$", userinfo):
            userinfo = up.unquote(userinfo)
        else:
            userinfo = b64d(userinfo)
    else:
        dec = b64d(core.split("/", 1)[0])
        if "@" not in dec:
            raise UriError("无法解析: base64 内容不是 method:password@host:port")
        userinfo, _, hostport = dec.rpartition("@")

    if ":" not in userinfo:
        raise UriError("无法解析: 缺少 method:password")
    method, _, password = userinfo.partition(":")
    method = method.strip()
    if not method:
        raise UriError("无法解析: 缺少加密方式 method")
    if method not in SS_METHODS:
        raise UriError("加密方式不在 sing-box 支持列表: %r" % method)
    if password == "":
        raise UriError("无法解析: 密码为空")

    host, port = split_hostport(hostport, ctx)
    host = check_host(host, ctx)
    port = check_port(port, ctx)

    ob = {"type": "shadowsocks", "server": host, "server_port": port,
          "method": method, "password": password}

    plugin = q1(query, "plugin")
    if plugin:
        pname, _, popts = plugin.partition(";")
        pname = pname.strip()
        if pname not in ("obfs-local", "v2ray-plugin"):
            raise UriError("不支持的 plugin: %r (仅 obfs-local / v2ray-plugin)" % pname)
        ob["plugin"] = pname
        if popts:
            ob["plugin_opts"] = popts
        plugin_line = "%s (%s)" % (pname, popts or "无参数")
    else:
        plugin_line = "无"

    preview = [
        ["加密方式", method],
        ["密码", mask(password)],
        ["插件", plugin_line],
    ]
    return "ss", "shadowsocks", name, ob, preview


# ----------------------------------------------------------------- vmess://
def parse_vmess(uri, name):
    """vmess://BASE64(JSON)  (v2rayN 格式)"""
    ctx = "vmess://"
    payload = uri[8:]
    payload = payload.split("#", 1)[0]
    try:
        d = json.loads(b64d(payload))
    except (json.JSONDecodeError, UriError) as e:
        raise UriError("vmess 链接不是合法的 base64 JSON (%s)" % (e if isinstance(e, UriError) else "JSON 解析失败"))

    host = check_host(d.get("add", ""), ctx)
    port = check_port(d.get("port", ""), ctx)
    # 标准字段名是 "id"; 本面板 2026-10 之前发出去的链接写的是 "uuid"
    uuid = check_uuid(d.get("id") or d.get("uuid") or "", ctx)

    ob = {"type": "vmess", "server": host, "server_port": port, "uuid": uuid}

    sec = (d.get("scy") or d.get("security") or "auto").strip() or "auto"
    if sec not in VMESS_SECURITY:
        raise UriError("vmess 加密方式非法: %r (支持 %s)" % (sec, "/".join(VMESS_SECURITY)))
    ob["security"] = sec

    try:
        aid = int(d.get("aid") or 0)
    except (TypeError, ValueError):
        raise UriError("alterId 不是数字: %r" % d.get("aid"))
    if aid:
        ob["alter_id"] = aid

    tlsmode = str(d.get("tls", "")).strip().lower()
    tls_on = tlsmode in ("tls", "true", "1", "reality")
    sni = (d.get("sni") or d.get("host") or "").strip()
    alpn = (d.get("alpn") or "").strip()
    fp = (d.get("fp") or "").strip()
    if tls_on:
        if tlsmode == "reality":
            # vmess+REALITY: 只给 sni 是不够的 —— 少了 pbk/sid 会被当成
            # 普通 TLS 节点导入 (看着成功, 实际永远连不通)。
            pbk = str(d.get("pbk") or "").strip()
            sid = str(d.get("sid") or "").strip()
            if not pbk:
                raise UriError("reality 需要 pbk (公钥) 参数")
            ob["tls"] = build_tls(sni, False, alpn, fp, pbk, sid)
        else:
            ob["tls"] = build_tls(sni, False, alpn, fp)

    net = (d.get("net") or "").strip()
    host_hdr = (d.get("host") or "").strip()
    path = (d.get("path") or "").strip()
    # service_name 独立取: serviceName / service_name (JSON 形态两种都有人写),
    # path 只在两者都没有时兜底 (老链接把服务名写在 path 里)。
    sn = d.get("serviceName") or d.get("service_name") or ""
    t = build_transport(net, host_hdr, path, sn, ctx)
    if t:
        ob["transport"] = t

    name = (d.get("ps") or "").strip() or name
    preview = [
        ["UUID", mask_uuid(uuid)],
        ["加密方式", sec],
        ["alterId", str(aid)],
        ["TLS", "启用 (SNI=%s)" % (sni or "跟随服务器") if tls_on else "未启用"],
        ["传输", net or "tcp"],
    ]
    return "vmess", "vmess", name, ob, preview


# ----------------------------------------------------------------- vless://
def parse_vless(uri, name):
    """vless://uuid@host:port?encryption=none&security=tls&sni=&type=ws&flow=#name"""
    ctx = "vless://"
    body = uri[8:]
    body, _, query_s = body.partition("?")
    query = up.parse_qs(query_s) if query_s else {}
    if "@" not in body:
        raise UriError("无法解析: 缺少 uuid@host:port")
    uuid_s, _, hostport = body.rpartition("@")
    uuid = check_uuid(uuid_s, ctx)
    host, port = split_hostport(hostport, ctx)
    host = check_host(host, ctx)
    port = check_port(port, ctx, default=443)

    enc = q1(query, "encryption", "none")
    if enc and enc.lower() != "none":
        raise UriError("vless 暂只支持 encryption=none, 收到: %r" % enc)

    ob = {"type": "vless", "server": host, "server_port": port, "uuid": uuid}

    sec = (q1(query, "security") or "none").strip().lower()
    sni = q1(query, "sni") or q1(query, "host")
    alpn = q1(query, "alpn")
    fp = q1(query, "fp") or q1(query, "fingerprint") or q1(query, "client-fingerprint")
    tls_line = "未启用"
    if sec in ("tls", "reality"):
        pbk = q1(query, "pbk") or q1(query, "public-key")
        sid = q1(query, "sid") or q1(query, "short-id")
        if sec == "reality":
            if not pbk:
                raise UriError("reality 需要 pbk (公钥) 参数")
            ob["tls"] = build_tls(sni, False, alpn, fp, pbk, sid)
            tls_line = "REALITY (SNI=%s)" % (sni or host)
        else:
            ob["tls"] = build_tls(sni, truthy(q1(query, "allowInsecure")) or truthy(q1(query, "insecure")), alpn, fp)
            tls_line = "TLS (SNI=%s)" % (sni or "跟随服务器")
    elif sec not in ("none", ""):
        raise UriError("vless 不支持的安全类型: %r" % sec)

    flow = q1(query, "flow").strip()
    if flow:
        if not ob.get("tls"):
            raise UriError("flow=%s 需要同时启用 TLS/REALITY" % flow)
        ob["flow"] = flow

    # service_name 优先取 serviceName/service_name, path 仅兜底 ——
    # 绝不拿 host 当服务名 (host 只用于 ws/http 的 Host 头)。
    t = build_transport(q1(query, "type"), q1(query, "host"), q1(query, "path"),
                        q1(query, "serviceName") or q1(query, "service_name"), ctx)
    if t:
        ob["transport"] = t

    preview = [
        ["UUID", mask_uuid(uuid)],
        ["TLS", tls_line],
        ["flow", flow or "无"],
        ["传输", (q1(query, "type") or "tcp")],
    ]
    return "vless", "vless", name, ob, preview


# ----------------------------------------------------------------- trojan://
def parse_trojan(uri, name):
    """trojan://password@host:port?sni=&type=&path=#name"""
    ctx = "trojan://"
    body = uri[9:]
    body, _, query_s = body.partition("?")
    query = up.parse_qs(query_s) if query_s else {}
    if "@" not in body:
        raise UriError("无法解析: 缺少 password@host:port")
    pw, _, hostport = body.rpartition("@")
    if not pw:
        raise UriError("无法解析: 密码为空")
    password = up.unquote(pw)
    host, port = split_hostport(hostport, ctx)
    host = check_host(host, ctx)
    port = check_port(port, ctx, default=443)

    ob = {"type": "trojan", "server": host, "server_port": port, "password": password}
    sni = q1(query, "sni") or q1(query, "host")
    alpn = q1(query, "alpn")
    fp = q1(query, "fp") or q1(query, "fingerprint")
    ob["tls"] = build_tls(sni, truthy(q1(query, "allowInsecure")) or truthy(q1(query, "insecure")), alpn, fp)
    # service_name 优先取 serviceName/service_name, path 仅兜底 ——
    # 绝不拿 host 当服务名 (host 只用于 ws/http 的 Host 头)。
    t = build_transport(q1(query, "type"), q1(query, "host"), q1(query, "path"),
                        q1(query, "serviceName") or q1(query, "service_name"), ctx)
    if t:
        ob["transport"] = t

    preview = [
        ["密码", mask(password)],
        ["TLS", "启用 (SNI=%s)" % (sni or "跟随服务器")],
        ["传输", (q1(query, "type") or "tcp")],
    ]
    return "trojan", "trojan", name, ob, preview


# ----------------------------------------------------------------- hysteria2://
def parse_hysteria2(uri, name):
    """hysteria2://auth@host:port?sni=&insecure=&obfs=&obfs-password=#name
       hy2:// 为官方简写, 语义相同"""
    ctx = "hysteria2://"
    body = uri.split("://", 1)[1]
    body, _, query_s = body.partition("?")
    query = up.parse_qs(query_s) if query_s else {}
    if "@" not in body:
        raise UriError("无法解析: 缺少 auth@host:port")
    auth, _, hostport = body.rpartition("@")
    if not auth:
        raise UriError("无法解析: 密码(auth)为空")
    password = up.unquote(auth)
    host, port = split_hostport(hostport, ctx)
    host = check_host(host, ctx)
    port = check_port(port, ctx, default=443)

    ob = {"type": "hysteria2", "server": host, "server_port": port, "password": password}

    sni = q1(query, "sni") or q1(query, "peer")
    alpn = q1(query, "alpn")
    insecure = truthy(q1(query, "insecure")) or truthy(q1(query, "allowInsecure")) or truthy(q1(query, "skip-cert-verify"))
    pin = q1(query, "pinSHA256") or q1(query, "pinsha256")
    tls = build_tls(sni, insecure, alpn)
    if pin:
        # v1.14: certificate_public_key_sha256
        try:
            tls["certificate_public_key_sha256"] = [pin] if isinstance(pin, str) else list(pin)
        except Exception:
            raise UriError("pinSHA256 格式非法: %r" % pin)
    ob["tls"] = tls

    obfs_type = q1(query, "obfs").strip().lower()
    obfs_line = "无"
    # obfs=none / 空值 一律当"无混淆"。
    # 原因: 带 `obfs=none&obfs-password=` 的链接在 mihomo 里会报
    # `proxy 0 error: missing obfs password` 并把**整条订阅**判成 0 节点
    # (跨内核 E2E 实测)。别人家的面板 (M / 老版 X) 确实这么发过, 我们这边
    # 不该因为对方多了一个无效参数就整条拒绝导入。
    if obfs_type in ("none", "null", "off", "false", "0"):
        obfs_type = ""
    if obfs_type:
        if obfs_type != "salamander":
            raise UriError("不支持的 obfs: %r (仅 salamander)" % obfs_type)
        obfs_pw = q1(query, "obfs-password") or q1(query, "obfs_param")
        if not obfs_pw:
            raise UriError("obfs=salamander 需要 obfs-password 参数")
        ob["obfs"] = {"type": "salamander", "password": obfs_pw}
        obfs_line = "salamander (%s)" % mask(obfs_pw)

    up_mbps = q1(query, "upmbps") or q1(query, "up_mbps")
    down_mbps = q1(query, "downmbps") or q1(query, "down_mbps")
    for label, val in (("up_mbps", up_mbps), ("down_mbps", down_mbps)):
        if val:
            if not val.isdigit():
                raise UriError("%s 不是数字: %r" % (label, val))
            ob[label] = int(val)

    # 端口跳跃 (mport / server_ports): 链接里写 "起-止", 内核要 ["起:止"] 字符串。
    # 原来这里是 "按逗号切 + check_port(每一项)" —— 本仓库自己的
    # mport=30000-31000 直接被判 "端口不是数字: '30000-31000'" 拒收 (整条链接导
    # 不进来), 而逗号列表会留下数字形态的字符串并保留 server_port。
    # 与客户端侧 to_sb.py 对齐: 解析出真范围 -> 只留 server_ports, 丢掉 server_port
    # (两者并存时以跳跃表为准; 没有范围时保持原来的单一端口)。
    ports = q1(query, "mport") or q1(query, "server_ports")
    if ports:
        sp = parse_server_ports(ports)
        if sp:
            ob["server_ports"] = sp
            ob.pop("server_port", None)

    preview = [
        ["密码", mask(password)],
        ["SNI", sni or "跟随服务器"],
        ["TLS", "启用%s" % (" (跳过证书校验)" if insecure else "")],
        ["混淆", obfs_line],
        ["带宽", "up=%s Mbps / down=%s Mbps" % (ob.get("up_mbps", "未指定"), ob.get("down_mbps", "未指定"))],
    ]
    if "server_ports" in ob:
        preview.append(["端口跳跃", ", ".join(ob["server_ports"])])
    return "hysteria2", "hysteria2", name, ob, preview


# ----------------------------------------------------------------- tuic://
def parse_tuic(uri, name):
    """tuic://uuid:password@host:port?congestion_control=&udp_relay_mode=&alpn=&sni=#name"""
    ctx = "tuic://"
    body = uri[7:]
    body, _, query_s = body.partition("?")
    query = up.parse_qs(query_s) if query_s else {}
    if "@" not in body:
        raise UriError("无法解析: 缺少 uuid:password@host:port")
    userinfo, _, hostport = body.rpartition("@")
    if ":" not in userinfo:
        raise UriError("无法解析: 缺少 uuid:password (sing-box 1.14 TUIC 需要两者)")
    uuid_s, _, pw_s = userinfo.partition(":")
    uuid = check_uuid(up.unquote(uuid_s), ctx)
    password = up.unquote(pw_s)
    if not password:
        raise UriError("无法解析: 密码为空")
    host, port = split_hostport(hostport, ctx)
    host = check_host(host, ctx)
    port = check_port(port, ctx, default=443)

    ob = {"type": "tuic", "server": host, "server_port": port, "uuid": uuid, "password": password}

    cc = q1(query, "congestion_control").strip().lower()
    if cc:
        if cc not in ("cubic", "new_reno", "bbr"):
            raise UriError("congestion_control 非法: %r (支持 cubic/new_reno/bbr)" % cc)
        ob["congestion_control"] = cc

    urm = q1(query, "udp_relay_mode").strip().lower()
    if urm:
        if urm not in ("native", "quic"):
            raise UriError("udp_relay_mode 非法: %r (支持 native/quic)" % urm)
        ob["udp_relay_mode"] = urm

    sni = q1(query, "sni") or q1(query, "host")
    alpn = q1(query, "alpn") or "h3"
    fp = q1(query, "fp") or q1(query, "fingerprint")
    ob["tls"] = build_tls(sni, truthy(q1(query, "allowInsecure")) or truthy(q1(query, "insecure")), alpn, fp)

    if truthy(q1(query, "zero_rtt_handshake")):
        ob["zero_rtt_handshake"] = True

    preview = [
        ["UUID", mask_uuid(uuid)],
        ["密码", mask(password)],
        ["拥塞控制", ob.get("congestion_control", "内核默认")],
        ["UDP 转发", ob.get("udp_relay_mode", "内核默认")],
        ["SNI", sni or "跟随服务器"],
        ["ALPN", ", ".join(ob["tls"].get("alpn", [])) or "h3"],
    ]
    return "tuic", "tuic", name, ob, preview


def parse_snell(uri, name):
    """snell://psk@host:port?version=4|6&obfs_mode=http&obfs_host=&mode=&reuse=1&userkey=#name

    Snell 的分享 URI 没有官方标准, 这里认的是**本面板 snell.sh 生成的形状**
    (字段名与 sing-box outbound 完全一致)。内核字段是 psk, 不是 password;
    version 是数字: 服务端 v5 ↔ 客户端 4 (线上格式相同), 服务端 v6 ↔ 客户端 6。
    """
    ctx = "snell://"
    body = uri[len("snell://"):]
    body, _, query_s = body.partition("?")
    query = up.parse_qs(query_s) if query_s else {}
    if "@" not in body:
        raise UriError("无法解析: 缺少 psk@host:port")
    userinfo, _, hostport = body.rpartition("@")
    psk = up.unquote(userinfo)
    if not psk:
        raise UriError("无法解析: PSK 为空")
    host, port = split_hostport(hostport, ctx)
    host = check_host(host, ctx)
    port = check_port(port, ctx, default=443)

    vs = (q1(query, "version") or "4").strip()
    try:
        ver = int(vs)
    except ValueError:
        raise UriError("version 非法: %r (支持 4/6)" % vs)
    ver = 6 if ver == 6 else 4
    if ver == 6 and len(psk.encode("utf-8")) < 12:
        raise UriError("Snell v6 要求 PSK 至少 12 字节 (当前 %d)" % len(psk.encode("utf-8")))

    ob = {"type": "snell", "server": host, "server_port": port,
          "version": ver, "psk": psk}
    if ver == 4:
        om = (q1(query, "obfs_mode") or q1(query, "obfs") or "none").strip().lower()
        if om in ("http", "tls"):
            ob["obfs_mode"] = "http"
            ob["obfs_host"] = q1(query, "obfs_host") or q1(query, "obfs-host") or "bing.com"
        elif om not in ("", "none"):
            raise UriError("obfs_mode 非法: %r (支持 none/http)" % om)
    else:
        md = (q1(query, "mode") or "default").strip().lower()
        if md not in ("default", "unshaped", "unsafe-raw"):
            raise UriError("mode 非法: %r (支持 default/unshaped/unsafe-raw)" % md)
        ob["mode"] = md
    uk = q1(query, "userkey")
    if uk:
        ob["userkey"] = uk
    if truthy(q1(query, "reuse")):
        ob["reuse"] = True
    nm = (q1(query, "network") or "").strip().lower()
    if nm in ("tcp", "udp"):
        ob["network"] = nm

    preview = [
        ["协议", "Snell v%s (sing-box 原生)" % ("5→4" if ver == 4 else "6")],
        ["PSK", mask(psk)],
        ["服务端版本", "5 (线上 v4)" if ver == 4 else "6"],
    ]
    if ver == 4 and ob.get("obfs_mode") == "http":
        preview.append(["obfs", "http / Host=%s" % ob.get("obfs_host")])
    if ver == 6:
        preview.append(["mode", ob.get("mode", "default")])
    if ob.get("userkey"):
        preview.append(["多用户 userkey", mask(ob["userkey"])])
    preview.append(["reuse", "开" if ob.get("reuse") else "关"])
    return "snell", "snell", name, ob, preview


# ----------------------------------------------------------------- 派发
PARSERS = {
    "ss": parse_ss,
    "vmess": parse_vmess,
    "vless": parse_vless,
    "trojan": parse_trojan,
    "hysteria2": parse_hysteria2,
    "hy2": parse_hysteria2,
    "tuic": parse_tuic,
    "snell": parse_snell,
}

SUPPORTED_SCHEMES = ["ss", "vmess", "vless", "trojan", "hysteria2", "hy2", "tuic", "snell"]


def main():
    if len(sys.argv) == 2 and sys.argv[1] in ("--schemes", "-s"):
        print(json.dumps(SUPPORTED_SCHEMES))
        return 0
    if len(sys.argv) != 2:
        print(json.dumps({"ok": False, "error": "用法: outbound_uri.py <分享链接>"}, ensure_ascii=False))
        return 2

    uri = sys.argv[1].strip().strip("'\"")
    if not uri:
        print(json.dumps({"ok": False, "error": "分享链接为空"}, ensure_ascii=False))
        return 2

    if "://" not in uri:
        print(json.dumps({"ok": False, "error": "不是合法的分享链接 (缺少 scheme://)"}, ensure_ascii=False))
        return 2

    scheme = uri.split("://", 1)[0].lower()
    parser = PARSERS.get(scheme)
    if parser is None:
        print(json.dumps({
            "ok": False,
            "error": "不支持的协议 %r; 本面板支持: %s" % (scheme, ", ".join(SUPPORTED_SCHEMES)),
        }, ensure_ascii=False))
        return 2

    name = ""
    if "#" in uri:
        uri, frag = uri.split("#", 1)
        name = up.unquote(frag).strip()
    uri = uri.strip()

    try:
        s, t, pname, ob, preview = parser(uri, name)
        name = pname or name
    except UriError as e:
        print(json.dumps({"ok": False, "error": "无法解析该分享链接\n原因: %s" % e}, ensure_ascii=False))
        return 2
    except Exception as e:                     # 任何意外都不得写盘
        print(json.dumps({"ok": False, "error": "无法解析该分享链接\n原因: 解析器异常 %s: %s" % (type(e).__name__, e)}, ensure_ascii=False))
        return 2

    print(json.dumps({
        "ok": True, "scheme": s, "type": t, "name": name,
        "outbound": ob, "preview": preview,
    }, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
