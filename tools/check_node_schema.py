#!/usr/bin/env python3
# ==============================================================
# tools/check_node_schema.py — `server node schema` / `--params` 校验回归
#
# 只验证 schema 真源与参数层，**不启动服务、不安装节点、不碰防火墙**：
#   ① 每个 CREATE_PROTOS 的 schema：字段类型封闭集、enum 默认值、preset enum
#      由 presets[] 现生成（values[0] == "none"）、presets[].params 的键都在
#      fields[] 里（schema.presets 与 create 同一份 SB_PRESETS）；
#   ② Hysteria2 专项：hop/obfs/obfs_password/up_mbps/down_mbps/domain/
#      masquerade_* 全部在表里，默认值对齐 lib.sh 的数值默认，listen_addr
#      有明确默认，cert 只有 self|real；
#   ③ 参数层：用 KCTL_ROLE=client 让 create 在**解析参数之后、动手之前**
#      被角色检查挡下 —— 合法参数到达角色检查（UNSUPPORTED），非法参数在
#      解析阶段就被 INVALID_ARGUMENT(2) 拒绝并点名 data.field。
#      因此不需要内核二进制、不需要 config/、不会写任何节点。
#
# 用法：
#   python3 tools/check_node_schema.py
#   python3 tools/check_node_schema.py --keep      # 失败时保留临时根
# 退出码：0 全绿 / 1 有 FAIL / 2 环境不满足
# ==============================================================
import argparse
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile

SELF = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(SELF)
KCTL = os.path.join(REPO, "kctl.sh")
TYPES = {"port", "text", "enum", "bool", "path", "domain", "int"}
PASS = FAIL = 0


def ok(msg):
    global PASS
    PASS += 1
    print("  [OK]   %s" % msg)


def bad(msg):
    global FAIL
    FAIL += 1
    print("  [FAIL] %s" % msg)


def check(cond, msg):
    (ok if cond else bad)(msg)
    return bool(cond)


def run(cmd, env=None, timeout=60):
    e = os.environ.copy()
    if env:
        e.update(env)
    p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, env=e)
    return p.returncode, p.stdout, p.stderr


def kctl_json(args, env):
    rc, out, err = run(["bash", KCTL] + args + ["--json"], env)
    try:
        doc = json.loads(out.strip().splitlines()[-1]) if out.strip() else {}
    except Exception:
        doc = {"_raw": out, "_err": err}
    return rc, doc


def number_default(lib, name):
    m = re.search(r'^%s="\$\{%s:-([0-9]+)\}"' % (re.escape(name), re.escape(name)),
                  lib, re.M)
    return int(m.group(1)) if m else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--keep", action="store_true")
    a = ap.parse_args()

    kctl_src = open(KCTL, encoding="utf-8").read()
    m = re.search(r"^CREATE_PROTOS=\(([^)]*)\)", kctl_src, re.M)
    if not m:
        print("环境不满足: kctl.sh 里找不到 CREATE_PROTOS=()")
        return 2
    protos = m.group(1).split()
    conf = os.path.join(REPO, "src", "conf")
    for p in ("lib.sh", "hysteria2.sh"):
        if not os.path.isfile(os.path.join(conf, p)):
            print("环境不满足: 找不到 src/conf/%s" % p)
            return 2
    lib = open(os.path.join(conf, "lib.sh"), encoding="utf-8").read()
    hy2 = open(os.path.join(conf, "hysteria2.sh"), encoding="utf-8").read()

    tmp = tempfile.mkdtemp(prefix="chk-node-schema.",
                           dir=os.environ.get("TMPDIR") or None)
    root = os.path.join(tmp, "root")
    os.makedirs(root)
    for sub in ("config", "out", "backup"):
        os.makedirs(os.path.join(root, sub), exist_ok=True)
    os.symlink(conf, os.path.join(root, "conf"))
    os.symlink(os.path.join(REPO, "src", "sing-box.sh"),
               os.path.join(root, "sing-box.sh"))
    bad_dir = os.path.join(tmp, "no-such-dir")
    env = {"SINGBOX_ROOT": root}

    schemas = {}
    try:
        print("安装根: %s (临时 fixture，只读 schema/参数层)" % root)
        print()
        print("== A. 每个协议的 schema 与 presets 一致性 ==")
        for p in protos:
            rc, doc = kctl_json(["server", "node", "schema", "--proto", p], env)
            if rc != 0 or not doc.get("ok"):
                bad("%s schema 失败 rc=%s %s" % (p, rc, doc.get("message")))
                continue
            data = doc["data"]
            schemas[p] = data
            fields = data.get("fields") or []
            names = [f.get("name") for f in fields]
            if not check(len(names) == len(set(names)) and bool(names),
                         "%s schema 字段非空且不重名 (%d)" % (p, len(names))):
                continue
            good = True
            for f in fields:
                if f.get("type") not in TYPES:
                    bad("%s.%s 类型 %r 不在封闭集" % (p, f.get("name"), f.get("type")))
                    good = False
                if f.get("type") == "enum" and f.get("values"):
                    if f.get("default") not in (None,) + tuple(f["values"]):
                        bad("%s.%s default=%r 不在 values" % (p, f.get("name"), f.get("default")))
                        good = False
            presets = data.get("presets") or []
            ids = [it.get("id") for it in presets]
            if not check(len(ids) == len(set(ids)), "%s presets[] id 不重复" % p):
                good = False
            unknown = []
            for it in presets:
                for k in (it.get("params") or {}):
                    if k not in names:
                        unknown.append("%s.%s" % (it.get("id"), k))
                for k in (it.get("requires") or []):
                    if k not in names:
                        unknown.append("%s.requires.%s" % (it.get("id"), k))
            if not check(not unknown, "%s presets[].params 键都在 fields 里%s"
                         % (p, " (多: %s)" % unknown if unknown else "")):
                good = False
            pf = next((f for f in fields if f.get("name") == "preset"), None)
            if pf:
                want = ["none"] + ids
                if not check(pf.get("type") == "enum" and pf.get("default") == "none"
                             and pf.get("values") == want,
                             "%s preset 是 enum，default=none，values=none+presets[].id（首项 none）" % p):
                    good = False
            if good:
                ok("%s schema 字段/presets 自洽 (%d 字段 / %d 预置)"
                   % (p, len(fields), len(presets)))

        print()
        print("== B. Hysteria2 字段/默认值 ==")
        s = schemas.get("hysteria2")
        if not s:
            bad("拿不到 hysteria2 schema，后续跳过")
        else:
            fmap = {f["name"]: f for f in s["fields"]}
            need = ["hop", "obfs", "obfs_password", "up_mbps", "down_mbps",
                    "listen_addr", "cert", "domain", "masquerade_type",
                    "masquerade_url", "masquerade_dir", "masquerade_content",
                    "masquerade_status"]
            missing = [x for x in need if x not in fmap]
            check(not missing, "HY2 字段齐全%s" % (" (缺: %s)" % missing if missing else ""))
            if not missing:
                check(fmap["hop"]["type"] == "text" and fmap["hop"]["default"] is None,
                      "hop text/null（可选端口跳跃）")
                check(fmap["obfs"]["type"] == "bool" and fmap["obfs"]["default"] is False,
                      "obfs bool/false")
                check(fmap["obfs_password"]["type"] == "text"
                      and fmap["obfs_password"]["default"] is None
                      and fmap["obfs_password"].get("secret") is True,
                      "obfs_password text/null/secret")
                up = number_default(lib, "SB_HY2_UP_MBPS")
                dn = number_default(lib, "SB_HY2_DOWN_MBPS")
                check(fmap["up_mbps"]["default"] == up and up is not None,
                      "up_mbps 默认 == lib.sh SB_HY2_UP_MBPS (%s)" % up)
                check(fmap["down_mbps"]["default"] == dn and dn is not None,
                      "down_mbps 默认 == lib.sh SB_HY2_DOWN_MBPS (%s)" % dn)
                check(fmap["listen_addr"]["default"] in ("::", "0.0.0.0"),
                      "listen_addr 有明确默认 (%r)" % fmap["listen_addr"]["default"])
                check(fmap["cert"]["values"] == ["self", "real"]
                      and fmap["cert"]["default"] == "self",
                      "cert 只有 self|real，默认 self")
                check(fmap["domain"]["type"] == "domain",
                      "domain（SNI/证书名）字段在表里")
                check(fmap["masquerade_type"]["type"] == "enum"
                      and fmap["masquerade_type"]["default"] == "off"
                      and fmap["masquerade_type"]["values"] == ["off", "proxy", "file", "string"],
                      "masquerade_type enum off 默认")
                check(fmap["masquerade_status"]["default"] == 200,
                      "masquerade_status 默认 200")
            ids = [x["id"] for x in s.get("presets") or []]
            check("hop" not in [e["name"] for e in s.get("excluded_args") or []],
                  "hop 不再在 excluded_args 里")
            pm = {x["id"]: x.get("params") or {} for x in s.get("presets") or []}
            check("h2-default" in pm and pm["h2-default"].get("obfs") is True,
                  "h2-default 真的把 obfs 写进 params（标签 Salamander 不再空口）")
            check("h2-ech" in pm and pm["h2-ech"].get("obfs") is True
                  and pm["h2-ech"].get("ech") is True,
                  "h2-ech 同时带 obfs+ech")
            # 静态守卫: 新字段必须真的被协议模块读
            for n in ("hop", "obfs_password", "masquerade_type", "masquerade_url",
                      "masquerade_dir", "masquerade_content", "masquerade_status"):
                check(("SB_ARG_%s" % n.upper()) in hy2 or re.search(
                    r"sb_arg\s+%s\b" % n.upper(), hy2) is not None,
                    "HY2 模块有 %s 的 SB_ARG_* 守卫" % n)
            # 预置解析器（sb_preset_fill_args）与 schema.presets 同源: h2 两档必须
            # 真的把 SB_ARG_OBFS 打开; none/别的协议不能注入 obfs。
            def resolved_obfs(proto, preset, extra=""):
                sh = (
                    "export SB_ROOT=%s SB_CONFIG_DIR=%s SB_OUT_DIR=%s SB_BACKUP_DIR=%s "
                    "SB_BIN=/bin/false; source %s >/dev/null 2>&1 || exit 90; "
                    "export SB_ARG_PRESET=%s %s; "
                    "sb_ask_preset %s >/dev/null 2>&1; printf '%%s' \"${SB_ARG_OBFS:-}\""
                    % (shlex.quote(root), shlex.quote(os.path.join(root, "config")),
                       shlex.quote(os.path.join(root, "out")),
                       shlex.quote(os.path.join(root, "backup")),
                       shlex.quote(os.path.join(conf, "lib.sh")),
                       shlex.quote(preset), extra, proto))
                rc, out, _ = run(["bash", "-c", sh], env)
                return rc, out.strip()
            check(resolved_obfs("hysteria2", "h2-default") == (0, "1"),
                  "预设解析器 h2-default → SB_ARG_OBFS=1")
            check(resolved_obfs("hysteria2", "h2-ech") == (0, "1"),
                  "预设解析器 h2-ech → SB_ARG_OBFS=1")
            check(resolved_obfs("hysteria2", "none") == (0, ""),
                  "预设解析器 preset=none 不注入 OBFS")
            check(resolved_obfs("vless", "tcp-vision") == (0, ""),
                  "预设解析器 vless/tcp-vision 不注入 OBFS")

        print()
        print("== C. 参数层校验（KCTL_ROLE=client 短路，不建节点） ==")
        cenv = {"SINGBOX_ROOT": root, "KCTL_ROLE": "client"}

        def accept(params, label):
            rc, doc = kctl_json(["server", "node", "create", "--proto", "hysteria2",
                                 "--params", json.dumps(params, ensure_ascii=False)], cenv)
            check(rc == 3 and doc.get("code") == "UNSUPPORTED"
                  and "客户端角色" in (doc.get("message") or ""),
                  "%s 参数通过校验后到达角色检查 rc=%s code=%s"
                  % (label, rc, doc.get("code")))

        def reject(params, field, label):
            rc, doc = kctl_json(["server", "node", "create", "--proto", "hysteria2",
                                 "--params", json.dumps(params, ensure_ascii=False)], cenv)
            got = (doc.get("data") or {}).get("field")
            check(rc == 2 and doc.get("code") == "INVALID_ARGUMENT" and got == field,
                  "%s → rc=2 field=%s (实际 rc=%s field=%s)" % (label, field, rc, got))

        accept({"up_mbps": 80, "down_mbps": 150, "obfs": True,
                "obfs_password": "S3cret_pw-1", "hop": "30000-31000",
                "listen_addr": "127.0.0.1", "domain": "example.com",
                "cert": "self", "masquerade_type": "proxy",
                "masquerade_url": "https://example.com"}, "HY2 全字段")
        accept({"masquerade_type": "string", "masquerade_content": "hello",
                "masquerade_status": 418}, "HY2 masquerade string")
        accept({"masquerade_dir": tmp}, "HY2 仅目录推断 masquerade_type=file")
        accept({"masquerade_url": "https://example.com"}, "HY2 仅 URL 推断 proxy")
        accept({"obfs_password": "abc_123"}, "HY2 仅密码推断 obfs=true")
        accept({"preset": "h2-default"}, "preset=h2-default 通过 enum 校验")
        reject({"preset": "no-such"}, "preset", "未知 preset")
        reject({"hop": "30000"}, "hop", "hop 缺下界")
        reject({"hop": "31000-30000"}, "hop", "hop 起>止")
        reject({"hop": "0-100"}, "hop", "hop 端口 0")
        reject({"hop": "30000-70000"}, "hop", "hop 端口 >65535")
        reject({"obfs": True, "obfs_password": "bad pw"}, "obfs_password", "obfs_password 空格")
        reject({"obfs": False, "obfs_password": "abc123"}, "obfs", "obfs=false 与密码冲突")
        reject({"masquerade_url": "ftp://example.com"}, "masquerade_url", "masquerade_url 非 http(s)")
        reject({"masquerade_type": "off", "masquerade_url": "https://example.com"},
               "masquerade_type", "masquerade_type=off 带 URL")
        reject({"masquerade_type": "proxy"}, "masquerade_url", "proxy 缺 URL")
        reject({"masquerade_type": "file"}, "masquerade_dir", "file 缺目录")
        reject({"masquerade_type": "file", "masquerade_dir": bad_dir},
               "masquerade_dir", "file 目录不存在")
        reject({"masquerade_type": "string"}, "masquerade_content", "string 缺文本")
        reject({"masquerade_type": "string", "masquerade_content": "hi",
                "masquerade_status": 99}, "masquerade_status", "status 越界")
        reject({"masquerade_type": "string", "masquerade_content": "a\nb"},
               "masquerade_content", "string 多行")
        print()

        print("== D. 能力表真实性（未安装态不假 supported）+ 新增协议 schema ==")
        rc, caps = kctl_json(["capabilities"], env)
        cmds = ((caps.get("data") or {}).get("commands") or {})
        sche = cmds.get("server.node.schema") or {}
        cre = cmds.get("server.node.create") or {}
        cpa = cmds.get("server.node.create.params") or {}
        rem = cmds.get("server.node.remove") or {}
        check(rc == 0 and sche.get("supported") is True,
              "schema: 无内核二进制但模块+lib 齐备 → supported=true")
        check(sche.get("protocols") == protos,
              "schema.protocols == CREATE_PROTOS (%d 个)" % len(protos))
        check(cre.get("supported") is False and "内核二进制" in (cre.get("reason") or ""),
              "create: 没有可执行内核 → supported=false + 原因指到内核二进制")
        check(cpa.get("supported") is False,
              "create.params: 跟随 create 的运行时门槛 → false")
        check(rem.get("supported") is False and "内核二进制" in (rem.get("reason") or ""),
              "remove: 没有可执行内核 → supported=false")
        # 新协议字段/默认值必须来自各自协议模块的真源
        vm = {f["name"]: f for f in schemas["vmess"]["fields"]}
        check(vm.get("cert", {}).get("default") == "none"
              and {"none", "reality", "self", "real"} <= set(vm.get("cert", {}).get("values") or []),
              "vmess cert 默认 none，取值含 none/reality/self/real")
        check(vm.get("transport", {}).get("default") == "tcp" and "tr_path" in vm,
              "vmess transport 字段齐全")
        nv = {f["name"]: f for f in schemas["naive"]["fields"]}
        check(nv.get("cert", {}).get("default") == "self"
              and nv.get("cert", {}).get("values") == ["self", "real"],
              "naive cert 默认 self，取值 self|real")
        check("domain" in nv and "cert_file" in nv and "key_file" in nv,
              "naive domain/cert_file/key_file 字段齐全")
        st = {f["name"]: f for f in schemas["shadowtls"]["fields"]}
        check("domain" in st and "utls_fp" in st and "cert" not in st,
              "shadowtls 有 domain/utls_fp、没有 cert")
        sn = {f["name"]: f for f in schemas["snell"]["fields"]}
        check(sn.get("version", {}).get("default") == "5"
              and sn.get("version", {}).get("values") == ["5", "6"]
              and sn.get("obfs_mode", {}).get("default") == "none"
              and sn.get("mode", {}).get("default") == "default"
              and sn.get("psk", {}).get("secret") is True
              and sn.get("reuse", {}).get("default") is False,
              "snell version/psk/obfs_mode/obfs_host/mode/reuse 默认与真源一致")
        rl = {f["name"]: f for f in schemas["reality"]["fields"]}
        check(rl.get("dest_port", {}).get("default") == 443
              and rl.get("transport", {}).get("values") == ["vision", "grpc", "http"]
              and rl.get("transport", {}).get("default") == "vision"
              and "tr_svc" in rl,
              "reality dest/dest_port/transport/tr_svc 字段齐全")

        print()
        print("== E. server_name 参数对所有协议都走同一校验（角色短路，不建节点） ==")
        cen = {"SINGBOX_ROOT": root, "KCTL_ROLE": "client"}
        for p in protos:
            rc, doc = kctl_json(["server", "node", "create", "--proto", p,
                                 "--params", json.dumps({"server_name": "verify-sb"})], cen)
            check(rc == 3 and (doc.get("code") == "UNSUPPORTED")
                  and "客户端角色" in (doc.get("message") or ""),
                  "%s server_name=verify-sb 通过参数校验 → 角色检查 rc=3" % p)
            rc, doc = kctl_json(["server", "node", "create", "--proto", p,
                                 "--params", json.dumps({"server_name": "bad prefix!"})], cen)
            got = (doc.get("data") or {}).get("field")
            check(rc == 2 and doc.get("code") == "INVALID_ARGUMENT" and got == "server_name",
                  "%s server_name 非法字符 → rc=2 field=server_name" % p)
        print()

        if FAIL:
            print("%d passed / %d FAILED" % (PASS, FAIL))
            if a.keep:
                print("临时目录保留: %s" % tmp, file=sys.stderr)
                return 1
            return 1
        print("%d passed / 0 failed" % PASS)
        return 0
    finally:
        if not (a.keep and FAIL):
            shutil.rmtree(tmp, ignore_errors=True)
        else:
            print("临时目录保留: %s" % tmp, file=sys.stderr)


if __name__ == "__main__":
    sys.exit(main())
