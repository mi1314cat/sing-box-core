#!/usr/bin/env python3
# ==============================================================
# tools/check_node_create.py — 「非交互建节点」端到端自检 (版本化, 一条命令跑完)
#
# 对**一个安装根**逐个协议跑一遍完整回路:
#     schema → create --params → 校验落盘/端口/内核 check/客户端产物
#            → remove --name → 校验清理干净 → 再删一次必须 NOT_FOUND(4)
#
# 用法:
#   python3 tools/check_node_create.py                 # 自动找安装根(脚本父目录/ /root/catmi/sing-box)
#   python3 tools/check_node_create.py --root /root/catmi/sing-box
#   python3 tools/check_node_create.py --root DIR --ports 30500-30505 --kernel service
#   python3 tools/check_node_create.py --protos vless,trojan --verbose
#
# 内核监听两种验证方式 (--kernel):
#   service(默认 auto 时: 该根的 systemd 单元 active 就用它)  单元自己重启, 真在听
#   child                                                   自己起 `sing-box run -D <root> -C <root>/config`,
#                                                            验完就杀 —— 适合没有单元的临时根
#   auto                                                    先看单元, 否则落回 child
#
# 断言之外还会做一次**静态对照**: schema.fields[].name 必须真的在协议模块/lib.sh 里
# 有对应的 SB_ARG_ / sb_arg 守卫 —— 防止"schema 卖了一个内核根本不读的字段"。
#
# 退出码: 0 = 全绿(N/N pass); 1 = 有失败(逐条打印哪一项); 2 = 环境不满足(缺安装根/内核/jq)
# ==============================================================
import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

C_OK = "\033[32m"
C_BAD = "\033[31m"
C_DIM = "\033[2m"
C_END = "\033[0m"

# 契约 §1.2 钉死的清单与顺序 (vless 必须在第 0 位; 与 PCC 项目清单/终端菜单一致)
EXPECTED_PROTOS = ["vless", "vmess", "trojan", "shadowsocks", "hysteria2",
                   "tuic", "anytls", "shadowtls", "naive", "snell", "reality"]
TEST_ADDR = "198.51.100.10"        # 报告/回执里一律用文档地址, 不写真实 IP
TEST_DOMAIN = "check.example.com"
# 由协议模块自己读的字段(其余字段属于 lib.sh 的公共问答)
PROTO_LOCAL_FIELDS = {
    "cert", "domain", "cert_file", "key_file",
    "method", "key", "congestion", "obfs", "obfs_password", "hop",
    "up_mbps", "down_mbps", "masquerade_type", "masquerade_url",
    "masquerade_dir", "masquerade_content", "masquerade_status",
    "padding", "idle_check", "idle_timeout", "min_idle",
    "version", "psk", "obfs_mode", "obfs_host", "mode", "reuse",
    "dest", "dest_port",
}
# flow 的守卫在 lib.sh 的 sb_ask_flow 里(不在协议模块), 所以不列进上面这张表。


def color(txt, c, on=True):
    return "%s%s%s" % (c, txt, C_END) if on else txt


class Fail(Exception):
    pass


def run(cmd, timeout=180, env=None):
    e = dict(os.environ)
    if env:
        e.update(env)
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, env=e)
        return p.returncode, p.stdout, p.stderr
    except FileNotFoundError as exc:
        raise Fail("命令不存在: %s (%s)" % (cmd[0], exc))
    except subprocess.TimeoutExpired:
        raise Fail("命令超时: %s" % " ".join(cmd))


def sh(cmd):
    p = subprocess.run(cmd, capture_output=True, text=True)
    return p.stdout


def _ss_lines(flag):
    """`ss <flag>` 里**真正的 inet 监听行**。

    两种输出布局都要认(取决于 ss 版本/是否带 Netid 列):
        Netid 布局:  tcp   LISTEN 0 4096  *:22        *:*
        State 布局:  LISTEN 0 4096        0.0.0.0:22  0.0.0.0:*
    只认 inet 的 LISTEN(-ln)/UNCONN(-lnu) 行: netlink 与 unix socket 也会出现
    LISTEN/UNCONN(第一列 nl / u_str), 把它们算进来会得到"端口在听"的假结论。
    """
    out = sh(["ss", flag])
    want = "LISTEN" if flag == "-ln" else "UNCONN"
    keep = []
    for line in out.splitlines():
        tok = line.split()
        if not tok or line.startswith("Cannot open netlink"):
            continue
        if tok[0] in ("Netid", "State"):        # 表头
            continue
        if tok[0] in ("tcp", "tcp6", "udp", "udp6"):   # Netid 布局的 inet 行
            keep.append(line)
            continue
        if tok[0] == want:                      # State 布局
            keep.append(line)
    return keep


def ss_usable():
    return bool(_ss_lines("-ln") or _ss_lines("-lnu"))


def listening_ports():
    """返回当前 TCP+UDP 监听端口集合 (只读, 不改任何东西)。"""
    ports = set()
    for line in _ss_lines("-ln") + _ss_lines("-lnu"):
        for tok in line.split():
            m = re.search(r":(\d+)$", tok)
            if m:
                ports.add(int(m.group(1)))
                break
    return ports


def port_busy_by_config(root, port):
    for name in sorted(os.listdir(os.path.join(root, "config"))):
        if not name.endswith(".json"):
            continue
        try:
            doc = json.load(open(os.path.join(root, "config", name), encoding="utf-8"))
        except Exception:
            continue
        for ib in doc.get("inbounds") or []:
            if ib.get("listen_port") == port:
                return True
    return False


def resolve_root(arg, script_dir):
    cands = []
    if arg:
        cands.append(arg)
    parent = os.path.dirname(script_dir)
    if os.path.isfile(os.path.join(parent, "sing-box.sh")) or os.path.isdir(os.path.join(parent, "config")):
        cands.append(parent)
    if os.environ.get("SINGBOX_ROOT"):
        cands.append(os.environ["SINGBOX_ROOT"])
    cands.append("/root/catmi/sing-box")
    for c in cands:
        c = os.path.abspath(c)
        if os.path.isdir(os.path.join(c, "config")) and os.path.isfile(os.path.join(c, "sing-box.sh")):
            return c
    return None


def conf_dir(root, proto):
    for d in (os.path.join(root, "conf"), os.path.join(root, "src", "conf")):
        if os.path.isfile(os.path.join(d, proto + ".sh")):
            return d
    return None


def kctl_json(kctl, args, timeout=300):
    rc, out, err = run(["bash", kctl] + args + ["--json"], timeout=timeout)
    try:
        doc = json.loads(out.strip().splitlines()[-1]) if out.strip() else {}
    except Exception:
        doc = {"_raw": out, "_err": err}
    return rc, doc, err


class Kernel:
    """监听验证的执行者: systemd 单元(service) 或自己起的 `sing-box run`(child)。"""

    def __init__(self, root, binpath, mode, verbose=False):
        self.root = root
        self.bin = binpath
        self.mode = mode
        self.verbose = verbose
        self.proc = None

    def start(self):
        if self.mode == "service":
            return
        self.stop()
        self.proc = subprocess.Popen(
            [self.bin, "run", "-D", self.root, "-C", os.path.join(self.root, "config")],
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        time.sleep(1.0)

    def stop(self):
        if self.proc is not None:
            try:
                self.proc.terminate()
                self.proc.wait(timeout=10)
            except Exception:
                try:
                    self.proc.kill()
                except Exception:
                    pass
            self.proc = None

    def wait_listen(self, port, want=True, timeout=8.0):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if (port in listening_ports()) == want:
                return True
            time.sleep(0.3)
        return (port in listening_ports()) == want


def schema_fields(root, kctl, proto):
    rc, doc, err = kctl_json(kctl, ["server", "node", "schema", "--proto", proto])
    if rc != 0 or not doc.get("ok"):
        raise Fail("schema 失败 rc=%s %s" % (rc, doc.get("message") or err))
    fields = (doc.get("data") or {}).get("fields") or []
    if not fields:
        raise Fail("schema.fields 为空")
    names = [f.get("name") for f in fields]
    if len(set(names)) != len(names):
        raise Fail("schema.fields 有重名字段: %s" % names)

    # ---- 静态对照: 每个字段必须真的有 SB_ARG_/sb_arg 守卫 ----
    d = conf_dir(root, proto)
    if not d:
        raise Fail("找不到协议模块 %s.sh" % proto)
    mod = open(os.path.join(d, proto + ".sh"), encoding="utf-8", errors="replace").read()
    lib = open(os.path.join(d, "lib.sh"), encoding="utf-8", errors="replace").read()

    def guarded(name, src):
        up = name.upper()
        return ("SB_ARG_%s" % up) in src or re.search(r"sb_arg\s+%s\b" % re.escape(up), src) is not None

    missing = []
    for n in names:
        src = mod if n in PROTO_LOCAL_FIELDS else (mod + "\n" + lib)
        if not guarded(n, src):
            missing.append(n)
    if missing:
        raise Fail("schema 里有字段在协议模块/参数层里找不到守卫: %s" % ", ".join(missing))

    # 每个字段的 default 必须能被执行器原样发出去(布尔/枚举/文本/null)
    for f in fields:
        if f.get("type") not in ("port", "text", "enum", "bool", "path", "domain", "int"):
            raise Fail("字段 %s 的类型 %r 不在封闭集里" % (f.get("name"), f.get("type")))
        if f.get("type") == "enum" and f.get("values") and f.get("default") not in (None,) + tuple(f["values"]):
            raise Fail("字段 %s 的 default=%r 不在 values 里" % (f.get("name"), f.get("default")))
    return [f.get("name") for f in fields]


def make_params(names):
    p = {"server_addr": TEST_ADDR}
    if "cert" in names:
        p["cert"] = "self"
    if "domain" in names:
        p["domain"] = TEST_DOMAIN
    return p


def artifacts(root, tag):
    outdir = os.path.join(root, "out")
    found = []
    if not os.path.isdir(outdir):
        return found
    for n in sorted(os.listdir(outdir)):
        if (n.startswith("sb_client-%s." % tag) or n.startswith("sb_client-%s-" % tag)
                or n.startswith("sb_share-%s." % tag) or n.startswith("sb_share-%s-" % tag)
                or n.startswith("sb_meta-%s." % tag) or n.startswith("sb_meta-%s-" % tag)):
            found.append(n)
    return found


def check_proto(root, kctl, binpath, proto, port, kt, verbose, color_on, held):
    steps = []

    def ok(name, detail=""):
        steps.append((name, True, detail))

    def bad(name, detail):
        steps.append((name, False, detail))
        raise Fail("%s: %s" % (name, detail))

    # 1) schema
    names = schema_fields(root, kctl, proto)
    ok("schema", "%d 字段" % len(names))

    # 2) create
    params = make_params(names)
    rc, doc, err = kctl_json(kctl, ["server", "node", "create", "--proto", proto,
                                    "--port", str(port), "--params", json.dumps(params)])
    if rc != 0 or not doc.get("ok"):
        bad("create", "rc=%s %s %s" % (rc, doc.get("message") or "", (doc.get("data") or {})))
    data = doc.get("data") or {}
    tag = data.get("node") or ""
    cfg = data.get("config") or ""
    if not tag:
        bad("create", "回执没有 data.node")
    held.append(tag)
    ok("create", "%s (port %s)" % (tag, data.get("port")))

    # 3) 落盘与回执一致
    if not os.path.isfile(cfg):
        bad("config", "回执里的配置不存在: %s" % cfg)
    try:
        ib = (json.load(open(cfg, encoding="utf-8")).get("inbounds") or [{}])[0]
    except Exception as exc:
        bad("config", "配置不是合法 JSON: %s" % exc)
    if ib.get("tag") != tag:
        bad("config", "配置里的 tag(%r) 与回执(%r) 不一致" % (ib.get("tag"), tag))
    if ib.get("listen_port") != port:
        bad("config", "配置里的 listen_port(%r) 不是请求的 %s" % (ib.get("listen_port"), port))
    ok("config", "tag/端口与回执一致")

    # 4) 默认值/字段表一致性: effective 的键集合 = schema 字段集合(不含 required_if)
    eff = data.get("effective") or {}
    extra = [k for k in eff if k not in names]
    lack = [k for k in names if k not in eff and k not in ("cert_file", "key_file")]
    if extra or lack:
        bad("effective", "与 schema 字段表不一致: 多 %s / 缺 %s" % (extra, lack))
    used = data.get("used_defaults") or []
    generated = {"uuid", "password", "username", "psk", "reality_keypair"}
    unknown_used = [k for k in used if k not in names and k not in generated]
    if unknown_used:
        bad("used_defaults", "出现非字段名: %s" % unknown_used)
    ok("effective", "字段集合与 used_defaults 自洽")

    # 5) 内核整体 check
    rc, out, err = run([binpath, "check", "-D", root, "-C", os.path.join(root, "config")], timeout=120)
    if rc != 0:
        bad("sing-box check", "rc=%s %s" % (rc, (err or out).strip()[:400]))
    ok("sing-box check", "rc=0")

    # 6) 真在听 (TCP + UDP 都看: hy2/tuic 是 QUIC/UDP)
    kt.start()
    if not kt.wait_listen(port, True):
        bad("listen", "端口 %s 没有在监听 (kernel=%s)" % (port, kt.mode))
    ok("listen", "ss -ln/-lnu 有 :%s" % port)

    # 7) 客户端产物
    arts = artifacts(root, tag)
    if not any(a.startswith("sb_client-") and a.endswith(".json") for a in arts):
        bad("out", "缺少 sb_client-<tag>.json 客户端产物 (有的: %s)" % arts)
    if not any(a.startswith("sb_share-") for a in arts):
        bad("out", "缺少 sb_share-<tag>.txt 分享链接")
    ok("out", "%d 个产物" % len(arts))

    # 8) remove
    kt.stop()
    rc, doc, err = kctl_json(kctl, ["server", "node", "remove", "--name", tag])
    if rc != 0 or not doc.get("ok"):
        bad("remove", "rc=%s %s" % (rc, doc.get("message") or ""))
    rdata = doc.get("data") or {}
    for key, want in (("deleted", True), ("port_closed", True)):
        if rdata.get(key) is not want:
            bad("remove", "回执 %s=%r (期望 %r)" % (key, rdata.get(key), want))
    if rdata.get("id") != tag:
        bad("remove", "回执 id=%r 与 tag 不一致" % rdata.get("id"))
    ok("remove", "deleted/port_closed")

    # 9) 清理复核: 配置没了 / 产物没了 / 端口不听了 / check 仍 rc=0
    if os.path.isfile(cfg):
        bad("cleanup", "配置文件仍在: %s" % cfg)
    left = artifacts(root, tag)
    if left:
        bad("cleanup", "产物残留: %s" % left)
    kt.start()
    if not kt.wait_listen(port, False, timeout=5.0):
        bad("cleanup", "删完端口 %s 仍在监听" % port)
    kt.stop()
    rc, out, err = run([binpath, "check", "-D", root, "-C", os.path.join(root, "config")], timeout=120)
    if rc != 0:
        bad("cleanup", "删除后 sing-box check rc=%s %s" % (rc, (err or out).strip()[:400]))
    ok("cleanup", "配置/产物/端口/check 都干净")

    # 10) 幂等: 第二次删必须 NOT_FOUND(4)
    rc, doc, err = kctl_json(kctl, ["server", "node", "remove", "--name", tag])
    if rc != 4 or doc.get("code") != "NOT_FOUND":
        bad("idempotent", "第二次删 rc=%s code=%r (期望 4/NOT_FOUND)" % (rc, doc.get("code")))
    ok("idempotent", "NOT_FOUND(4)")

    return tag, steps


def main():
    ap = argparse.ArgumentParser(add_help=True)
    ap.add_argument("--root", default="")
    ap.add_argument("--kctl", default="")
    ap.add_argument("--ports", default="30500-30520")
    ap.add_argument("--protos", default="")
    ap.add_argument("--kernel", default="auto", choices=["auto", "service", "child"])
    ap.add_argument("--keep", action="store_true",
                    help="失败时保留现场(默认就保留, 便于排查; 这里显式声明一下)")
    ap.add_argument("--verbose", action="store_true")
    ap.add_argument("--no-color", action="store_true")
    a = ap.parse_args()
    color_on = (not a.no_color) and sys.stdout.isatty()

    script_dir = os.path.dirname(os.path.abspath(__file__))
    root = resolve_root(a.root, script_dir)
    if not root:
        print(color("环境不满足: 找不到 sing-box 安装根", C_BAD, color_on))
        print("  用 --root <DIR> 指定(该目录要有 sing-box.sh + config/ + sing-box 二进制)", file=sys.stderr)
        return 2
    kctl = a.kctl or os.path.join(root, "kctl.sh")
    if not os.path.isfile(kctl):
        print(color("环境不满足: 找不到 kctl.sh: %s" % kctl, C_BAD, color_on))
        return 2
    binpath = os.path.join(root, "sing-box")
    if not (os.path.isfile(binpath) and os.access(binpath, os.X_OK)):
        print(color("环境不满足: 找不到可执行的 %s" % binpath, C_BAD, color_on))
        return 2
    for c in ("ss", "jq"):
        if shutil.which(c) is None:
            print(color("环境不满足: 缺少依赖 %s" % c, C_BAD, color_on))
            return 2
    # ss 读不到 inet 监听表(容器/沙箱缺 netlink)时, "端口是否真的在听"就没有可信
    # 判据 —— 这种环境下不许出 pass/fail 结论, 直接按环境不满足退出, 免得报假成功。
    if not ss_usable():
        print(color("环境不满足: ss 读不到 inet 监听表(缺 netlink?)", C_BAD, color_on))
        print("  本机连 `ss -ln` 都没有 LISTEN 行, 无法验证端口; 请在真机上跑本脚本。",
              file=sys.stderr)
        return 2

    # ---- 协议清单: 以 kctl.sh 里的 CREATE_PROTOS 为真源, 再与能力表对照 ----
    kctl_src = open(kctl, encoding="utf-8", errors="replace").read()
    m = re.search(r"^CREATE_PROTOS=\(([^)]*)\)", kctl_src, re.M)
    if not m:
        print(color("kctl.sh 里找不到 CREATE_PROTOS=()", C_BAD, color_on))
        return 2
    declared = m.group(1).split()
    rc, caps, _ = kctl_json(kctl, ["capabilities"])
    cap_protos = ((caps.get("data") or {}).get("commands", {})
                  .get("server.node.create", {}).get("protocols") or [])
    removok = bool(((caps.get("data") or {}).get("commands", {})
                    .get("server.node.remove", {}).get("supported")))

    if a.protos:
        protos = [p.strip() for p in a.protos.split(",") if p.strip()]
    else:
        protos = declared

    lo, hi = (a.ports.split("-") + [""])[:2]
    if not lo.isdigit():
        print(color("--ports 需要形如 30500-30505", C_BAD, color_on))
        return 2
    base = int(lo)
    limit = int(hi) if str(hi).isdigit() else base + 99

    mode = a.kernel
    if mode == "auto":
        active = sh(["systemctl", "is-active", "sing-box"]).strip() == "active"
        mode = "service" if (active and os.path.abspath(root) == "/root/catmi/sing-box") else "child"

    print("安装根: %s" % root)
    print("内核:   %s  (监听验证: %s)" % (sh([binpath, "version"]).split("\n")[0], mode))
    print("协议:   %s" % " ".join(protos))
    print("")

    kt = Kernel(root, binpath, mode, a.verbose)
    total = len(protos)
    passed = 0
    failed = []
    ordering_ok = (declared == EXPECTED_PROTOS)
    if not ordering_ok:
        failed.append(("CREATE_PROTOS", "kctl.sh 的 CREATE_PROTOS=%s 与契约 %s 不一致"
                       % (declared, EXPECTED_PROTOS)))
    if protos == declared and cap_protos and cap_protos != declared:
        failed.append(("capabilities", "能力表 protocols=%s 与 CREATE_PROTOS=%s 不一致"
                       % (cap_protos, declared)))
    if not removok:
        failed.append(("capabilities", "server.node.remove.supported=false"))

    port = base
    try:
        for i, proto in enumerate(protos, 1):
            while port <= limit and (port in listening_ports() or port_busy_by_config(root, port)):
                port += 1
            if port > limit:
                failed.append((proto, "端口区间 %s 用尽" % a.ports))
                break
            held = []
            try:
                tag, steps = check_proto(root, kctl, binpath, proto, port, kt, a.verbose,
                                         color_on, held)
                passed += 1
                summary = "  ".join("%s=%s" % (n, "ok" if good else "FAIL")
                                    for n, good, _ in steps)
                print("[%d/%d] %-12s port=%-6s %s" % (i, total, proto, port, summary))
                mark = color("pass", C_OK, color_on)
                print("        %s %s" % (mark, tag))
                if a.verbose:
                    for n, good, detail in steps:
                        print("          - %-16s %s" % (n, detail))
            except Fail as exc:
                failed.append((proto, str(exc)))
                print("[%d/%d] %-12s port=%-6s %s" % (i, total, proto, port,
                                                      color("FAIL", C_BAD, color_on)))
                print("        %s" % exc)
                # 失败时**不自动删**现场(那正是你要看的), 但要把怎么收拾说清楚
                for t in held:
                    print("        现场保留: %s  → 手工清理: bash %s server node remove --name %s --json"
                          % (t, kctl, t))
            port += 1
    finally:
        kt.stop()

    print("")
    if failed:
        print(color("%d/%d pass" % (passed, total), C_BAD, color_on))
        for name, why in failed:
            print("  FAIL %-14s %s" % (name, why))
        return 1
    print(color("%d/%d pass" % (passed, total), C_OK, color_on))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
