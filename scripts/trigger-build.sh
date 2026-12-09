#!/usr/bin/env bash
#
# 觸發 "Build Linux Kernel" workflow 去 build 指定的 kernel 版本。
# 預設會先用 check-build.sh 查，只有「還沒 build 且沒在 build」才送出。
# 一律 build 三個變體（kasan / nokasan / symbol）——這是 workflow 的預設。
#
# 用法:
#   ./scripts/trigger-build.sh 6.12.113                 # 查過再決定要不要送
#   ./scripts/trigger-build.sh 6.12.113 6.18.57 7.2.11  # 一次多版
#   ./scripts/trigger-build.sh --dry-run 6.12.113       # 只印出會做什麼
#   ./scripts/trigger-build.sh --force 6.12.113         # 跳過檢查，直接送
#   ./scripts/trigger-build.sh --arch arm64 6.12.113
#   ./scripts/trigger-build.sh --source mainline 7.3-rc7
#
# kernel_source 預設自動判斷：
#   X.Y.Z（三段，如 6.12.113）→ stable（gregkh/linux）
#   X.Y 或 X.Y-rcN           → mainline（torvalds/linux）
#   用 --source 可覆寫。
#
# 需求: 已登入的 gh CLI、jq。
set -euo pipefail

WORKFLOW="${WORKFLOW:-build-kernel.yml}"
ARCH="${ARCH:-x86_64}"
CONFIG_BASE="${CONFIG_BASE:-syzbot}"
SOURCE=""
FORCE=0
DRY=0
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() { grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

VERSIONS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --arch)     ARCH="$2"; shift 2 ;;
    --source)   SOURCE="$2"; shift 2 ;;
    --config)   CONFIG_BASE="$2"; shift 2 ;;
    --force|-f) FORCE=1; shift ;;
    --dry-run|-n) DRY=1; shift ;;
    -h|--help)  usage 0 ;;
    -*) echo "未知參數: $1" >&2; usage 1 ;;
    *) VERSIONS+=("$1"); shift ;;
  esac
done
[ "${#VERSIONS[@]}" -gt 0 ] || { echo "請至少指定一個版本，例如 6.12.113" >&2; usage 1; }

command -v gh >/dev/null || { echo "缺少 gh CLI，請先安裝並 gh auth login" >&2; exit 2; }

# run-name 是 check-build.sh 判斷「正在 build 哪一版」的唯一依據；
# 改了還沒 push 的話，新 run 仍然查不出版本。
if git -C "$HERE/.." status --porcelain .github/workflows/build-kernel.yml 2>/dev/null | grep -q .; then
  echo "⚠  .github/workflows/build-kernel.yml 有未 commit 的變更。" >&2
  echo "   workflow 是從 GitHub 上的版本執行的，請先 commit + push，" >&2
  echo "   否則新 run 不會帶 run-name，check-build.sh 就看不出它在 build 哪一版。" >&2
  echo "" >&2
fi

infer_source() {
  local v="${1#v}"
  if [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then echo stable; else echo mainline; fi
}

dispatched=0 skipped=0
for ver in "${VERSIONS[@]}"; do
  src="${SOURCE:-$(infer_source "$ver")}"

  if [ "$FORCE" != "1" ]; then
    set +e
    msg="$("$HERE/check-build.sh" --arch "$ARCH" "$ver" 2>/dev/null)"
    st=$?
    set -e
    case "$st" in
      0)  echo "⏭  $ver 已經 build 過（三個變體齊全）→ 跳過"; skipped=$((skipped+1)); continue ;;
      10) echo "⏭  $ver 正在 build → 跳過"; skipped=$((skipped+1)); continue ;;
      40) echo "⏭  $ver 無法判斷：$(echo "$msg" | awk '{$1="";$2="";print}' | sed 's/^ *//')"
          echo "    目前有查不出版本的進行中 run，不確定是不是正在 build 這一版。"
          echo "    確定要送的話加 --force。"; skipped=$((skipped+1)); continue ;;
      30) echo "↻  $ver 已有部分變體但不齊 → 重新 build" ;;
      20) : ;;  # 沒有，正常往下送
      *)  echo "⚠  $ver 檢查失敗（exit $st），保守起見跳過。要強制請加 --force"; skipped=$((skipped+1)); continue ;;
    esac
  fi

  echo "▶  觸發 build: ref=$ver  source=$src  arch=$ARCH  config=$CONFIG_BASE  variants=kasan,nokasan,symbol"
  if [ "$DRY" = "1" ]; then
    echo "   (--dry-run，未實際送出)"
    continue
  fi

  gh workflow run "$WORKFLOW" \
    -f kernel_source="$src" \
    -f kernel_ref="$ver" \
    -f arch="$ARCH" \
    -f config_base="$CONFIG_BASE" \
    -f build_kasan=true \
    -f build_nokasan=true \
    -f build_symbol=true
  dispatched=$((dispatched+1))
  sleep 4
done

echo ""
echo "送出 $dispatched 個、跳過 $skipped 個。"
if [ "$dispatched" -gt 0 ] && [ "$DRY" != "1" ]; then
  echo "最近的 runs："
  gh run list --workflow "$WORKFLOW" --limit "$dispatched" \
    --json databaseId,displayTitle,status,createdAt \
    --jq '.[] | "  run \(.databaseId)  [\(.status)]  \(.displayTitle)"' 2>/dev/null || true
  echo ""
  echo "之後可用：./scripts/check-build.sh ${VERSIONS[*]}"
  echo "build 完成後：./scripts/run-qemu.sh --variant kasan"
fi
