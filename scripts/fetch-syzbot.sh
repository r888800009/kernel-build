#!/usr/bin/env bash
#
# 從 syzbot (syzkaller.appspot.com) 抓某個 bug 的現成資產，直接重現、免自己 build。
#
# 用法:
#   ./scripts/fetch-syzbot.sh --bug <extid>
#   ./scripts/fetch-syzbot.sh --bug "https://syzkaller.appspot.com/bug?extid=<id>"
#   ./scripts/fetch-syzbot.sh --bug <id> --with-vmlinux   # 連 vmlinux 一起抓（檔大）
#   ./scripts/fetch-syzbot.sh --bug <id> --force          # 忽略快取重抓
#
# 會下載（存在就重用）：bzImage、disk.raw（rootfs）、config、repro.c、info.txt。
# 下載目錄：downloads/syzbot/<extid>/，最後一行印出該目錄。
# 需求: curl、xz。
set -euo pipefail

BASE="https://syzkaller.appspot.com"
BUG=""
DEST_ROOT="${DEST_ROOT:-./downloads/syzbot}"
FORCE=0
WITH_VMLINUX=0

usage() { grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --bug)          BUG="$2"; shift 2 ;;
    --dest-root)    DEST_ROOT="$2"; shift 2 ;;
    --with-vmlinux) WITH_VMLINUX=1; shift ;;
    --force)        FORCE=1; shift ;;
    -h|--help)      usage 0 ;;
    *) echo "未知參數: $1" >&2; usage 1 ;;
  esac
done

[ -n "$BUG" ] || { echo "需要 --bug <extid 或 bug URL>" >&2; usage 1; }
command -v curl >/dev/null || { echo "缺少 curl" >&2; exit 1; }
command -v xz   >/dev/null || { echo "缺少 xz" >&2; exit 1; }

# 由輸入取出 extid 與 bug URL
if printf '%s' "$BUG" | grep -q '://'; then
  BUG_URL="$BUG"
  EXTID="$(printf '%s' "$BUG" | sed -n 's/.*[?&]extid=\([0-9a-f]\+\).*/\1/p')"
else
  EXTID="$BUG"
  BUG_URL="$BASE/bug?extid=$EXTID"
fi
[ -n "$EXTID" ] || { echo "無法從輸入解析 extid" >&2; exit 1; }
# syzbot 的 extid 通常是 20 碼十六進位；長度不符多半是貼錯（會 404）
printf '%s' "$EXTID" | grep -qE '^[0-9a-f]{20}$' || \
  echo "!! 注意：'$EXTID' 不像標準的 20 碼 syzbot extid，若 404 請改用 bug 頁網址列的完整 extid" >&2

DEST="$DEST_ROOT/$EXTID"
# 快取完整（bzImage + disk.raw + config 都在）才短路重用；缺小檔時只補小檔，不重抓大檔。
if [ "$FORCE" != "1" ] && [ -f "$DEST/bzImage" ] && [ -f "$DEST/disk.raw" ] && [ -f "$DEST/config" ]; then
  echo "==> 已有完整本機快取，直接重用（--force 可重抓）: $DEST" >&2
  ls -lh "$DEST" >&2
  echo "$DEST"
  exit 0
fi

mkdir -p "$DEST"
echo "==> 讀取 bug 頁面: $BUG_URL" >&2
HTML="$(curl -fsSL "$BUG_URL")" || { echo "無法取得 bug 頁面" >&2; exit 1; }

# 把 HTML 的 &amp; 還原成 &，方便抓 /text?tag=...&x=... 連結。
# 用 sed 而非 bash 的 ${//}：bash 5.2+ 的 patsub_replacement 會讓替換字串中的 & 另有含義，容易出錯。
HTML="$(printf '%s' "$HTML" | sed 's/&amp;/\&/g')"

# 擷取第一個符合的資產 URL。用 grep -m1（自身停在第一筆，不經 head，避免
# SIGPIPE）並 || true，確保「找不到」不會在 set -e 下把腳本無聲殺掉。
pick() { printf '%s' "$HTML" | grep -oE -m1 "$1" || true; }

BZ_URL="$(pick 'https://storage.googleapis.com/syzbot-assets/[^"'"'"' ]*bzImage[^"'"'"' ]*\.xz')"
DISK_URL="$(pick 'https://storage.googleapis.com/syzbot-assets/[^"'"'"' ]*disk[^"'"'"' ]*\.raw\.xz')"
VMLINUX_URL="$(pick 'https://storage.googleapis.com/syzbot-assets/[^"'"'"' ]*vmlinux[^"'"'"' ]*\.xz')"
CFG_PATH="$(pick '/text\?tag=KernelConfig&x=[0-9a-f]+')"
REPRO_PATH="$(pick '/text\?tag=ReproC&x=[0-9a-f]+')"
# asset 檔名 bzImage-<短hash>.xz 的短 hash 即 kernel 建置 commit
COMMIT="$(printf '%s' "${BZ_URL:-$DISK_URL}" | sed -n 's/.*-\([0-9a-f]\{8,\}\)\.\(raw\.\)\?xz$/\1/p')"

echo "==> 解析到的資產：" >&2
echo "    bzImage : ${BZ_URL:-(無)}" >&2
echo "    disk    : ${DISK_URL:-(無)}" >&2
echo "    vmlinux : ${VMLINUX_URL:-(無)}" >&2
echo "    config  : ${CFG_PATH:-(無)}" >&2
echo "    reproC  : ${REPRO_PATH:-(無)}" >&2
echo "    commit  : ${COMMIT:-(未知)}" >&2
if [ -z "$BZ_URL" ] && [ -z "$DISK_URL" ]; then
  echo "!! 這個 bug 頁面沒有可下載的 kernel/disk 資產（可能已過期或無 crash 資產）。" >&2
  echo "   可改用自己 build：workflow 填 kernel_ref=${COMMIT:-<該 bug 的 commit>}。" >&2
  exit 1
fi

# 下載 + 解壓 helper（.xz -> 原檔）
dl_xz() {  # $1=url $2=輸出檔(未壓縮)
  local url="$1" out="$2"
  [ -n "$url" ] || return 1
  if [ "$FORCE" != "1" ] && [ -f "$out" ]; then echo "  (已存在) $out" >&2; return 0; fi
  echo "  下載 $url" >&2
  curl -# -fL "$url" -o "$out.xz" && xz -df "$out.xz"
}
dl_text() {  # $1=/text path $2=輸出檔
  local p="$1" out="$2"
  [ -n "$p" ] || return 1
  if [ "$FORCE" != "1" ] && [ -f "$out" ]; then echo "  (已存在) $out" >&2; return 0; fi
  echo "  下載 $BASE$p" >&2
  curl -# -fL "$BASE$p" -o "$out"
}

echo "==> 下載資產到 $DEST" >&2
[ -n "$BZ_URL" ]   && dl_xz "$BZ_URL"   "$DEST/bzImage"   || echo "!! 找不到 bzImage 資產（可能已過期）" >&2
[ -n "$DISK_URL" ] && dl_xz "$DISK_URL" "$DEST/disk.raw"  || echo "!! 找不到 disk image 資產（可能已過期）" >&2
[ "$WITH_VMLINUX" = "1" ] && [ -n "$VMLINUX_URL" ] && dl_xz "$VMLINUX_URL" "$DEST/vmlinux" || true
dl_text "$CFG_PATH"   "$DEST/config"  || echo "   (無 config)" >&2
dl_text "$REPRO_PATH" "$DEST/repro.c" || echo "   (無 C repro)" >&2

# 記錄來源資訊
{
  echo "bug_url=$BUG_URL"
  echo "extid=$EXTID"
  echo "commit=${COMMIT:-unknown}"
  echo "fetched_at=$(date -u +%FT%TZ)"
} > "$DEST/info.txt"

echo "==> 完成: $DEST" >&2
ls -lh "$DEST" >&2
echo "$DEST"
