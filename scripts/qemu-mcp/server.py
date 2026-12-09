#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
qemu-mcp：讓 AI agent 直接操作 QEMU guest 的 MCP server（純標準庫、免相依）。

原理：用本專案 image 的 serial autologin（console-autologin / login=<user>），
把 QEMU 的 serial 接到本行程的 stdin/stdout（-serial stdio -display none），
再以「sentinel 協定」在 shell 裡跑指令、精準擷取輸出與 exit code。
指令以 base64 餵進 guest，避免引號/換行/特殊字元問題，支援多行 script。

MCP 工具：
  vm_start   啟動一台 VM（指定 kernel；rootfs 預設 images/bookworm-x86_64.img）
  vm_exec    在 guest 跑一段 shell，回傳 {stdout, exit_code}
  vm_write   寫檔進 guest（內容走 base64）
  vm_read    讀 guest 檔案內容
  vm_console 送原始位元組到 serial（面板互動/觀察 panic 用）
  vm_status  目前 VM 狀態 / 最近 console 輸出
  vm_stop    關機並結束 VM

也可單獨自測： python3 server.py --selftest --kernel <bzImage> [--rootfs img]
"""
import base64
import json
import os
import re
import secrets
import shutil
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))  # scripts/qemu-mcp -> repo root

# 與 run-qemu.sh 一致的預設開機參數：關掉 bake 進去的 panic_on_warn、裁掉廣譜裝置動物園
SLIM_APPEND = ("vivid.n_devs=1 vivid.multiplanar=1 dummy_hcd.num=1 "
               "netrom.nr_ndevs=1 rose.rose_ndevs=1 nbds_max=1 "
               "comedi.comedi_num_legacy_minors=0")


def log(*a):
    print(*a, file=sys.stderr, flush=True)


class QemuSession:
    """管理一台 QEMU VM，並透過 serial 以 sentinel 協定 exec。"""

    def __init__(self):
        self.proc = None
        self.buf = bytearray()
        self.buf_lock = threading.Lock()
        self.reader = None
        self.info = {}

    # ---- 底層 I/O ----
    def _drain(self):
        while self.proc and self.proc.stdout:
            chunk = self.proc.stdout.read(4096)
            if not chunk:
                break
            with self.buf_lock:
                self.buf.extend(chunk)
                # 避免無限增長：只留最後 1 MiB
                if len(self.buf) > (1 << 20):
                    del self.buf[:-(1 << 20)]

    def _send(self, data: bytes):
        if not (self.proc and self.proc.stdin):
            raise RuntimeError("VM 未啟動")
        self.proc.stdin.write(data)
        self.proc.stdin.flush()

    def _snapshot(self) -> bytes:
        with self.buf_lock:
            return bytes(self.buf)

    def _wait_for(self, pattern: re.Pattern, timeout: float):
        """等 buffer 出現符合 pattern 的內容；回傳 match 或 None。"""
        deadline = time.time() + timeout
        while time.time() < deadline:
            if self.proc and self.proc.poll() is not None:
                return None
            m = pattern.search(self._snapshot())
            if m:
                return m
            time.sleep(0.05)
        return None

    def is_running(self) -> bool:
        return bool(self.proc and self.proc.poll() is None)

    # ---- 生命週期 ----
    def start(self, kernel, rootfs=None, smp=2, mem="2G", login="root",
              slim=True, extra_append="", boot_timeout=180):
        if self.is_running():
            raise RuntimeError("已有 VM 在執行；先 vm_stop")
        kernel = os.path.join(REPO, kernel) if not os.path.isabs(kernel) else kernel
        if not os.path.isfile(kernel):
            raise RuntimeError(f"找不到 kernel: {kernel}")
        if rootfs is None:
            rootfs = os.path.join(REPO, "images", "bookworm-x86_64.img")
        elif not os.path.isabs(rootfs):
            rootfs = os.path.join(REPO, rootfs)
        if not os.path.isfile(rootfs):
            raise RuntimeError(f"找不到 rootfs: {rootfs}")

        qemu = shutil.which("qemu-system-x86_64")
        if not qemu:
            raise RuntimeError("缺 qemu-system-x86_64")
        accel = ["-cpu", "qemu64"]
        if os.access("/dev/kvm", os.R_OK | os.W_OK):
            accel = ["-enable-kvm", "-cpu", "host"]
        append = [
            "console=ttyS0", f"root=/dev/sda", "rw", f"login={login}",
            "net.ifnames=0", "panic_on_warn=0",
        ]
        if slim:
            append += SLIM_APPEND.split()
        if extra_append:
            append += extra_append.split()
        cmd = [qemu, *accel, "-m", str(mem), "-smp", str(smp),
               "-kernel", kernel, "-append", " ".join(append),
               "-drive", f"file={rootfs},format=raw,if=ide",
               "-netdev", "user,id=net0", "-device", "e1000,netdev=net0",
               "-display", "none", "-serial", "stdio", "-no-reboot"]
        self.info = {"kernel": kernel, "rootfs": rootfs, "smp": smp,
                     "mem": mem, "login": login, "slim": slim, "kvm": "host" in accel}
        with self.buf_lock:
            self.buf.clear()
        self.proc = subprocess.Popen(cmd, stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                     bufsize=0)
        self.reader = threading.Thread(target=self._drain, daemon=True)
        self.reader.start()
        # 等 shell 就緒：反覆用「真正的 exec」探測（其 <<E:m:digits>> 只會出現在輸出、
        # 不會出現在被 echo 的輸入行，故能分辨 shell 真的在執行、而非 tty 回顯）。
        deadline = time.time() + boot_timeout
        while time.time() < deadline:
            if not self.is_running():
                raise RuntimeError("QEMU 開機中就結束了；console 末段：\n" +
                                   self._snapshot()[-2000:].decode("utf-8", "replace"))
            try:
                if self.exec("true", timeout=4)["exit_code"] == 0:
                    return {"ok": True, **self.info}
            except Exception:
                pass
        raise RuntimeError("等 guest shell 逾時")

    def stop(self, timeout=20):
        if not self.proc:
            return {"ok": True, "note": "本來就沒在跑"}
        try:
            if self.is_running():
                self._send(b"\n(poweroff -f || poweroff) >/dev/null 2>&1 &\n")
                t = time.time() + timeout
                while time.time() < t and self.is_running():
                    time.sleep(0.2)
        except Exception:
            pass
        if self.is_running():
            self.proc.terminate()
            try:
                self.proc.wait(5)
            except Exception:
                self.proc.kill()
        rc = self.proc.poll()
        self.proc = None
        return {"ok": True, "exit": rc}

    # ---- guest 操作 ----
    def exec(self, command: str, timeout=60):
        if not self.is_running():
            raise RuntimeError("VM 未啟動")
        m = secrets.token_hex(8)
        b64 = base64.b64encode(command.encode()).decode()
        begin = f"<<B:{m}>>".encode()
        end_re = re.compile(rf"<<E:{m}:(-?\d+)>>".encode())
        # B 標記 -> base64 解碼後丟給 sh -> E 標記帶 exit code
        line = (f"\nprintf '\\n<<B:{m}>>\\n'; "
                f"printf %s '{b64}' | base64 -d | sh; "
                f"printf '\\n<<E:{m}:%d>>\\n' \"$?\"\n")
        with self.buf_lock:
            start_at = len(self.buf)
        self._send(line.encode())
        mend = self._wait_for(end_re, timeout)
        if not mend:
            tail = self._snapshot()[-1500:].decode("utf-8", "replace")
            raise RuntimeError(f"exec 逾時（{timeout}s）。console 末段：\n{tail}")
        data = self._snapshot()[start_at:]
        rc = int(end_re.search(data).group(1))
        # 取「最後一個」B 標記：輸入行會被 tty 回顯而含 <<B:m>>，真正的輸出標記在其後。
        bi = data.rfind(begin)
        out = data[bi + len(begin):end_re.search(data).start()] if bi >= 0 else data[:end_re.search(data).start()]
        text = out.decode("utf-8", "replace").replace("\r\n", "\n").strip("\n")
        return {"exit_code": rc, "stdout": text}

    def write_file(self, path: str, content: str, mode=None):
        b64 = base64.b64encode(content.encode()).decode()
        cmd = f"printf %s '{b64}' | base64 -d > {sh_quote(path)}"
        if mode:
            cmd += f" && chmod {mode} {sh_quote(path)}"
        r = self.exec(cmd, timeout=30)
        if r["exit_code"] != 0:
            raise RuntimeError(f"寫檔失敗: {r['stdout']}")
        return {"ok": True, "path": path, "bytes": len(content.encode())}

    def read_file(self, path: str, timeout=30):
        r = self.exec(f"base64 {sh_quote(path)}", timeout=timeout)
        if r["exit_code"] != 0:
            raise RuntimeError(f"讀檔失敗: {r['stdout']}")
        raw = base64.b64decode("".join(r["stdout"].split()))
        return {"path": path, "content": raw.decode("utf-8", "replace")}

    def console_send(self, data: str):
        self._send(data.encode())
        time.sleep(0.3)
        return {"ok": True, "recent": self._snapshot()[-1500:].decode("utf-8", "replace")}

    def status(self):
        return {"running": self.is_running(),
                "recent_console": self._snapshot()[-1500:].decode("utf-8", "replace"),
                **self.info}


def sh_quote(s: str) -> str:
    return "'" + s.replace("'", "'\\''") + "'"


# ============================ MCP (JSON-RPC over stdio) ============================
PROTOCOL_VERSION = "2024-11-05"

TOOLS = [
    {"name": "vm_start",
     "description": "啟動一台 QEMU VM（serial autologin）。指定 kernel 路徑（相對 repo 亦可）；rootfs 預設 images/bookworm-x86_64.img。回傳就緒狀態。",
     "inputSchema": {"type": "object", "properties": {
         "kernel": {"type": "string", "description": "bzImage 路徑，如 downloads/kernel-x86_64-7.2.9-kasan/bzImage"},
         "rootfs": {"type": "string"},
         "smp": {"type": "integer", "default": 2},
         "mem": {"type": "string", "default": "2G"},
         "login": {"type": "string", "default": "root"},
         "slim": {"type": "boolean", "default": True},
         "extra_append": {"type": "string"},
     }, "required": ["kernel"]}},
    {"name": "vm_exec",
     "description": "在 guest 跑一段 shell script（可多行），回傳 stdout 與 exit_code。",
     "inputSchema": {"type": "object", "properties": {
         "command": {"type": "string"},
         "timeout": {"type": "integer", "default": 60},
     }, "required": ["command"]}},
    {"name": "vm_write",
     "description": "把內容寫進 guest 的檔案（可選 chmod mode，如 \"0755\"）。",
     "inputSchema": {"type": "object", "properties": {
         "path": {"type": "string"}, "content": {"type": "string"},
         "mode": {"type": "string"},
     }, "required": ["path", "content"]}},
    {"name": "vm_read",
     "description": "讀 guest 檔案內容。",
     "inputSchema": {"type": "object", "properties": {
         "path": {"type": "string"}, "timeout": {"type": "integer", "default": 30},
     }, "required": ["path"]}},
    {"name": "vm_console",
     "description": "送原始字串到 serial（例如 panic 後面板互動、送 Ctrl 字元）。回傳最近 console 輸出。",
     "inputSchema": {"type": "object", "properties": {"data": {"type": "string"}}, "required": ["data"]}},
    {"name": "vm_status",
     "description": "回傳 VM 是否在跑與最近 console 輸出。",
     "inputSchema": {"type": "object", "properties": {}}},
    {"name": "vm_stop",
     "description": "關機並結束 VM。",
     "inputSchema": {"type": "object", "properties": {}}},
]

SESSION = QemuSession()


def call_tool(name, args):
    if name == "vm_start":
        return SESSION.start(**args)
    if name == "vm_exec":
        return SESSION.exec(args["command"], args.get("timeout", 60))
    if name == "vm_write":
        return SESSION.write_file(args["path"], args["content"], args.get("mode"))
    if name == "vm_read":
        return SESSION.read_file(args["path"], args.get("timeout", 30))
    if name == "vm_console":
        return SESSION.console_send(args["data"])
    if name == "vm_status":
        return SESSION.status()
    if name == "vm_stop":
        return SESSION.stop()
    raise RuntimeError(f"未知工具: {name}")


def send(msg):
    sys.stdout.write(json.dumps(msg) + "\n")
    sys.stdout.flush()


def serve():
    for raw in sys.stdin:
        raw = raw.strip()
        if not raw:
            continue
        try:
            req = json.loads(raw)
        except Exception:
            continue
        mid = req.get("id")
        method = req.get("method")
        if method == "initialize":
            send({"jsonrpc": "2.0", "id": mid, "result": {
                "protocolVersion": PROTOCOL_VERSION,
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "qemu-mcp", "version": "0.1.0"}}})
        elif method == "notifications/initialized":
            pass
        elif method == "ping":
            send({"jsonrpc": "2.0", "id": mid, "result": {}})
        elif method == "tools/list":
            send({"jsonrpc": "2.0", "id": mid, "result": {"tools": TOOLS}})
        elif method == "tools/call":
            params = req.get("params", {})
            name = params.get("name")
            args = params.get("arguments", {}) or {}
            try:
                result = call_tool(name, args)
                send({"jsonrpc": "2.0", "id": mid, "result": {
                    "content": [{"type": "text",
                                 "text": json.dumps(result, ensure_ascii=False, indent=2)}]}})
            except Exception as e:
                send({"jsonrpc": "2.0", "id": mid, "result": {
                    "isError": True,
                    "content": [{"type": "text", "text": f"{type(e).__name__}: {e}"}]}})
        elif mid is not None:
            send({"jsonrpc": "2.0", "id": mid,
                  "error": {"code": -32601, "message": f"method not found: {method}"}})


def selftest(kernel, rootfs=None):
    log("== selftest: start ==")
    log(SESSION.start(kernel, rootfs))
    for c in ["uname -r", "id", "ip -o -4 addr show | awk '{print $2,$4}'",
              "ping -c1 -W2 10.0.2.2 >/dev/null 2>&1 && echo GW_OK || echo GW_FAIL"]:
        r = SESSION.exec(c, timeout=30)
        log(f"$ {c}\n  rc={r['exit_code']}  out={r['stdout']!r}")
    log("== stop ==")
    log(SESSION.stop())


if __name__ == "__main__":
    if "--selftest" in sys.argv:
        k = sys.argv[sys.argv.index("--kernel") + 1]
        r = sys.argv[sys.argv.index("--rootfs") + 1] if "--rootfs" in sys.argv else None
        selftest(k, r)
    else:
        try:
            serve()
        finally:
            SESSION.stop()
