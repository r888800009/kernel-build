# qemu-mcp

讓 AI agent（Claude Code 等）直接操作 QEMU guest 的 MCP server。純 Python 標準庫、零相依。

## 原理

用本專案 image 的 serial autologin（`console-autologin` / `login=<user>`），把 QEMU 的
serial 接到 server 行程的 stdin/stdout（`-serial stdio -display none`），再以 sentinel
協定在 guest shell 裡跑指令、精準擷取 stdout 與 exit code。指令以 base64 餵進去，
不怕引號/換行/特殊字元，支援多行 script。

> 需要 image 具備 serial 自動登入（`create-image.sh` 產出的 image 皆有）。
> exec 以登入帳號身分執行；要 root 請用 `login=root`（`vm_start` 預設）。

## 工具

| 工具 | 說明 |
|---|---|
| `vm_start` | 啟動一台 VM。必填 `kernel`（相對 repo 亦可）；`rootfs` 預設 `images/bookworm-x86_64.img`。另有 `smp`/`mem`/`login`/`slim`/`extra_append`。 |
| `vm_exec` | 在 guest 跑一段 shell（可多行），回 `{stdout, exit_code}`。 |
| `vm_write` | 寫檔進 guest（內容走 base64），可選 `mode`（如 `"0755"`）。 |
| `vm_read` | 讀 guest 檔案內容。 |
| `vm_console` | 送原始字串到 serial（panic 後互動、送 Ctrl 字元）。 |
| `vm_status` | VM 是否在跑 + 最近 console 輸出。 |
| `vm_stop` | 關機並結束 VM。 |

一次管理一台 VM（server 行程持有狀態）。

## 註冊

專案根目錄的 `.mcp.json` 已登記本 server；在 Claude Code 開啟本 repo 時會提示授權
`qemu` 這個 project MCP server，允許後即可用上述工具。

## 單獨自測（不透過 MCP）

```bash
python3 scripts/qemu-mcp/server.py --selftest \
  --kernel downloads/kernel-x86_64-7.2.9-kasan/bzImage \
  [--rootfs images/bookworm-x86_64.img]
```
會開機、跑 `uname -r` / `id` / 看 IP / ping gateway，再關機。

## 典型用法（agent 視角）

1. `vm_start(kernel="downloads/kernel-x86_64-7.2.9-kasan/bzImage")`
2. `vm_write(path="/root/poc.c", content="...")` → `vm_exec("cc -o /root/poc /root/poc.c && /root/poc")`
3. 看 `exit_code` / `stdout`；panic 的話 `vm_status` 讀 console 末段
4. `vm_stop()`

## 限制 / 備註

- 目前只支援 x86_64；serial 為單一 console，一次一台 VM。
- 跑太久的指令請調大 `vm_exec` 的 `timeout`。
- 若 kernel panic，shell 會沒反應：改用 `vm_status` / `vm_console` 觀察，再 `vm_stop`。
