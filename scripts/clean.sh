#!/usr/bin/env bash
#
# 列出並清理本地快取（下載的 kernel/artifact、syzbot 資產、rootfs image、
# 本機 build 目錄、查詢快取），依大小決定刪哪個。
#
# 用法:
#   ./scripts/clean.sh              # 只列出所有快取 + 大小 + 總計
#   ./scripts/clean.sh -i           # 互動模式：逐項問要不要刪
#   ./scripts/clean.sh <項目>...    # 刪除指定項目（用列表顯示的「編號」或「路徑」）
#   ./scripts/clean.sh --all        # 刪除全部（需確認）
#   ./scripts/clean.sh --yes ...    # 不詢問、直接刪（配合項目或 --all）
#
# 刪除 root 擁有的檔案（如 images/chroot.*）時會自動改用 sudo。
set -euo pipefail
shopt -s nullglob   # 無匹配的 glob 展開成空，而非字面字串

cd "$(dirname "${BASH_SOURCE[0]}")/.."   # repo 根目錄

ASSUME_YES=0
INTERACTIVE=0
ALL=0
TARGETS=()

usage() { grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

while [ $# -gt 0 ]; do
  case "$1" in
    -i|--interactive) INTERACTIVE=1; shift ;;
    --all) ALL=1; shift ;;
    -y|--yes) ASSUME_YES=1; shift ;;
    -h|--help) usage 0 ;;
    -*) echo "未知參數: $1" >&2; usage 1 ;;
    *) TARGETS+=("$1"); shift ;;
  esac
done

# --- 蒐集候選快取項目（存在才列入）---
PATHS=()
DESCS=()
add() { if [ -e "$1" ]; then PATHS+=("$1"); DESCS+=("$2"); fi; return 0; }

# gh artifact（各別 kernel-<arch>-<ref>-<variant>）
for d in downloads/kernel-*; do add "$d" "gh artifact"; done
# syzbot 資產（各別 extid）
for d in downloads/syzbot/*; do add "$d" "syzbot 資產"; done
# 查詢快取
add downloads/.cache "list-builds 查詢快取"
# rootfs image / 金鑰 / 殘留 chroot
for f in images/*.img images/*.id_rsa images/*.id_rsa.pub; do add "$f" "rootfs image/金鑰"; done
for d in images/chroot.*; do add "$d" "殘留 chroot（root 擁有）"; done
# 本機 build 目錄
add linux "kernel 原始碼 clone"
add out   "本機 build 產物"
add build "本機 build 目錄"

N=${#PATHS[@]}
if [ "$N" -eq 0 ]; then
  echo "沒有可清理的本地快取。"
  exit 0
fi

# 大小計算
size_of() { du -sh "$1" 2>/dev/null | cut -f1; }

print_list() {
  printf '%-4s %-8s %-26s %s\n' "#" "大小" "說明" "路徑"
  printf '%-4s %-8s %-26s %s\n' "---" "------" "------------------------" "----------------------------"
  local i
  for i in "${!PATHS[@]}"; do
    printf '%-4s %-8s %-26s %s\n' "$((i+1))" "$(size_of "${PATHS[$i]}")" "${DESCS[$i]}" "${PATHS[$i]}"
  done
  echo "---"
  echo "總計: $(du -sch "${PATHS[@]}" 2>/dev/null | tail -1 | cut -f1)"
}

# 刪除（必要時用 sudo）
remove_path() {
  local p="$1"
  if rm -rf "$p" 2>/dev/null; then
    echo "  已刪除: $p"
  else
    echo "  需要 sudo 刪除: $p"
    sudo rm -rf "$p" && echo "  已刪除(sudo): $p"
  fi
}

# 把使用者給的「編號或路徑」解析成實際路徑
# 把「編號或路徑」解析成實際路徑；找不到則印空字串（一律 return 0，避免 set -e 中止）
resolve_target() {
  local t="$1"
  if printf '%s' "$t" | grep -qE '^[0-9]+$'; then
    local idx=$((t-1))
    if [ "$idx" -ge 0 ] && [ "$idx" -lt "$N" ]; then echo "${PATHS[$idx]}"; fi
    return 0
  fi
  local i
  for i in "${!PATHS[@]}"; do
    if [ "${PATHS[$i]}" = "$t" ] || [ "${PATHS[$i]}" = "${t%/}" ] || \
       [ "$(basename "${PATHS[$i]}")" = "$t" ]; then
      echo "${PATHS[$i]}"; return 0
    fi
  done
  return 0
}

confirm() {  # $1 = 提示
  [ "$ASSUME_YES" = "1" ] && return 0
  local ans
  read -r -p "$1 [y/N] " ans || true
  [ "$ans" = "y" ] || [ "$ans" = "Y" ]
}

# ---- 模式分派 ----
print_list

# 純列出
if [ "$ALL" = "0" ] && [ "$INTERACTIVE" = "0" ] && [ "${#TARGETS[@]}" -eq 0 ]; then
  echo ""
  echo "要刪除：clean.sh <編號或路徑>…  |  互動：clean.sh -i  |  全刪：clean.sh --all"
  exit 0
fi

echo ""
if [ "$ALL" = "1" ]; then
  confirm "確定刪除上列【全部】快取？" || { echo "取消。"; exit 0; }
  for p in "${PATHS[@]}"; do remove_path "$p"; done
  exit 0
fi

if [ "$INTERACTIVE" = "1" ]; then
  for i in "${!PATHS[@]}"; do
    if confirm "刪除 [$(size_of "${PATHS[$i]}")] ${PATHS[$i]} ？"; then
      remove_path "${PATHS[$i]}"
    fi
  done
  exit 0
fi

# 指定項目
for t in "${TARGETS[@]}"; do
  p="$(resolve_target "$t")"
  if [ -z "$p" ]; then echo "找不到項目: $t（用編號或列表中的路徑）" >&2; continue; fi
  if confirm "刪除 [$(size_of "$p")] $p ？"; then remove_path "$p"; fi
done
