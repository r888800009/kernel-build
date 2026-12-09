#!/usr/bin/env bash
#
# 依 kernel.org 的 releases.json 找出目前的 kernel 版本，
# 交給 trigger-build.sh 去觸發 GitHub Actions build。
# 已經有 artifact（或正在 build）的版本會被 trigger-build.sh / check-build.sh 自動跳過。
#
# 用法:
#   ./scripts/sync-kernel.sh                      # stable + longterm（不含 EOL）
#   ./scripts/sync-kernel.sh --mainline           # 再加上 mainline（含 -rc）
#   ./scripts/sync-kernel.sh --only mainline      # 只追 mainline
#   ./scripts/sync-kernel.sh --only longterm      # 只追 LTS
#   ./scripts/sync-kernel.sh --series 6.12,6.18   # 只追這些 series（stable/longterm）
#   ./scripts/sync-kernel.sh --list               # 只列出 kernel.org 的版本與 build 狀態
#   ./scripts/sync-kernel.sh --dry-run            # 只印出會送哪些，不實際觸發
#   ./scripts/sync-kernel.sh --include-eol        # 連 EOL 的 series 也算
#   ./scripts/sync-kernel.sh --arch arm64 --force # 其餘參數原樣轉給 trigger-build.sh
#
# moniker 對應: mainline → torvalds/linux、stable / longterm → gregkh/linux
# 注意: kernel.org 公布新版後，GitHub mirror 可能晚幾分鐘才有 tag；
#       fetch 失敗時稍後重跑即可。
#
# 需求: curl、jq、已登入的 gh CLI。
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
URL="${RELEASES_URL:-https://www.kernel.org/releases.json}"
MONIKERS="stable,longterm"
SERIES=""
EOL=0
LIST=0
PASS=()

usage() { grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --mainline)    MONIKERS="$MONIKERS,mainline"; shift ;;
    --only)        MONIKERS="$2"; shift 2 ;;
    --series)      SERIES="$2"; shift 2 ;;
    --include-eol) EOL=1; shift ;;
    --list)        LIST=1; shift ;;
    -h|--help)     usage 0 ;;
    *)             PASS+=("$1"); shift ;;   # --dry-run/--force/--arch/--config... 轉給 trigger-build.sh
  esac
done

command -v curl >/dev/null || { echo "缺少 curl" >&2; exit 2; }
command -v jq   >/dev/null || { echo "缺少 jq" >&2; exit 2; }

JSON="$(curl -fsSL --max-time 30 "$URL")" || { echo "無法取得 $URL" >&2; exit 1; }

# 取出 "moniker<TAB>version"；過濾 moniker / EOL / series
mapfile -t ROWS < <(echo "$JSON" | jq -r \
  --arg mon "$MONIKERS" --arg series "$SERIES" --argjson eol "$EOL" '
  ($mon | split(",")) as $m
  | ($series | split(",") | map(select(length>0))) as $s
  | .releases[]
  | select(.moniker as $x | $m | index($x))
  | select($eol==1 or (.iseol|not))
  | select(($s|length)==0 or (.version as $v | $s | any(. as $p | $v | startswith($p+"."))
                                                  or ($v == ($s[]))))
  | "\(.moniker)\t\(.version)"')

[ "${#ROWS[@]}" -gt 0 ] || { echo "kernel.org 沒有符合條件的版本" >&2; exit 1; }

VERSIONS=()
echo "== kernel.org 目前的版本 =="
for r in "${ROWS[@]}"; do
  printf '  %-9s %s\n' "${r%%$'\t'*}" "${r#*$'\t'}"
  VERSIONS+=("${r#*$'\t'}")
done
echo ""

if [ "$LIST" = 1 ]; then
  "$HERE/check-build.sh" "${VERSIONS[@]}" || true
  exit 0
fi

# trigger-build.sh 會逐版先跑 check-build.sh，已 build / 正在 build 的直接跳過
exec "$HERE/trigger-build.sh" "${PASS[@]}" "${VERSIONS[@]}"
