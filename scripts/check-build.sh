#!/usr/bin/env bash
#
# 查某個 kernel 版本在 GitHub Actions 上「已經 build 好 / 正在 build / 還沒有」。
#
# 用法:
#   ./scripts/check-build.sh 6.12.113              # 查單一版本
#   ./scripts/check-build.sh 6.12.113 6.18.57      # 查多個，輸出表格
#   ./scripts/check-build.sh --arch arm64 6.12.113
#   ./scripts/check-build.sh --refresh 6.12.113    # 忽略快取
#   ./scripts/check-build.sh --quiet 6.12.113      # 只回傳 exit code，給腳本用
#
# 單一版本時的 exit code（給 trigger-build.sh 判斷用）:
#   0   BUILT     三個變體的 artifact 都在且未過期
#   10  BUILDING  有排隊中/進行中的 run 正在 build 這一版
#   20  MISSING   查不到
#   30  PARTIAL   有 artifact 但不齊（或部分已過期）
#   40  UNKNOWN   有進行中的 run 但看不出版本（舊 run 沒有 run-name）→ 不敢斷言
#
# 版本比對會自動忽略開頭的 v（6.12.113 與 v6.12.113 視為同一版）。
# 需求: 已登入的 gh CLI、jq。
set -euo pipefail

WORKFLOW="${WORKFLOW:-build-kernel.yml}"
ARCH="${ARCH:-x86_64}"
LIMIT="${LIMIT:-60}"
TTL="${TTL:-600}"
CACHE_DIR="${CACHE_DIR:-./downloads/.cache}"
VARIANTS=(kasan nokasan symbol)
REFRESH=0
QUIET=0

usage() { grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
norm()  { echo "${1#v}" | tr 'A-Z' 'a-z'; }   # 去掉開頭的 v、轉小寫

VERSIONS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --arch)    ARCH="$2"; shift 2 ;;
    --limit)   LIMIT="$2"; shift 2 ;;
    --ttl)     TTL="$2"; shift 2 ;;
    --refresh) REFRESH=1; shift ;;
    --quiet|-q) QUIET=1; shift ;;
    -h|--help) usage 0 ;;
    -*) echo "未知參數: $1" >&2; usage 1 ;;
    *) VERSIONS+=("$1"); shift ;;
  esac
done
[ "${#VERSIONS[@]}" -gt 0 ] || { echo "請至少指定一個版本，例如 6.12.113" >&2; usage 1; }

command -v gh >/dev/null || { echo "缺少 gh CLI，請先安裝並 gh auth login" >&2; exit 2; }
command -v jq >/dev/null || { echo "缺少 jq，請先安裝" >&2; exit 2; }

mkdir -p "$CACHE_DIR"
CACHE="$CACHE_DIR/checkbuild-${WORKFLOW%.yml}-l${LIMIT}.json"

cache_fresh() {
  [ -f "$CACHE" ] || return 1
  local age=$(( $(date +%s) - $(stat -c %Y "$CACHE" 2>/dev/null || echo 0) ))
  [ "$age" -lt "$TTL" ]
}

if [ "$REFRESH" != "1" ] && cache_fresh; then
  [ "$QUIET" = 1 ] || echo "== 使用本機快取（${TTL}s 內有效；--refresh 可強制更新）==" >&2
else
  [ "$QUIET" = 1 ] || echo "== 向 GitHub 查詢 runs 與 artifacts... ==" >&2
  runs="$(gh run list --workflow "$WORKFLOW" --limit "$LIMIT" \
    --json databaseId,displayTitle,status,conclusion,createdAt)"
  # 只有已完成的 run 才需要撈 artifact；進行中的靠 displayTitle(run-name) 辨識
  out="$(echo "$runs" | jq -c '.[]' | while read -r run; do
    id="$(echo "$run"  | jq -r '.databaseId')"
    st="$(echo "$run"  | jq -r '.status')"
    if [ "$st" = "completed" ]; then
      arts="$(gh api "repos/{owner}/{repo}/actions/runs/$id/artifacts" \
        --jq '[.artifacts[] | {name, expired}]' 2>/dev/null || echo '[]')"
    else
      arts='[]'
    fi
    echo "$run" | jq --argjson arts "$arts" '. + {artifacts: $arts}'
  done | jq -s '.')"
  tmp="$(mktemp)"; printf '%s\n' "$out" > "$tmp"; mv "$tmp" "$CACHE"
fi

# 回傳: STATUS<TAB>說明
check_one() {
  local want; want="$(norm "$1")"
  local found_ok=0 found_exp=0 missing="" v aname

  for v in "${VARIANTS[@]}"; do
    # 比對 kernel-<arch>-<ref>-<variant>，ref 的開頭 v 忽略
    aname="$(jq -r --arg arch "$ARCH" --arg var "$v" --arg want "$want" '
      [ .[] | select(.conclusion=="success") | .artifacts[]
        | select(.expired==false)
        | select(.name | ascii_downcase
            | sub("^kernel-"+($arch|ascii_downcase)+"-";"")
            | sub("-"+$var+"$";"")
            | sub("^v";"")
            | . == $want) | .name ] | first // empty' "$CACHE")"
    if [ -n "$aname" ]; then found_ok=$((found_ok+1)); continue; fi

    # 沒有未過期的，看看是不是過期了
    aname="$(jq -r --arg arch "$ARCH" --arg var "$v" --arg want "$want" '
      [ .[] | .artifacts[] | select(.expired==true)
        | select(.name | ascii_downcase
            | sub("^kernel-"+($arch|ascii_downcase)+"-";"")
            | sub("-"+$var+"$";"")
            | sub("^v";"")
            | . == $want) | .name ] | first // empty' "$CACHE")"
    if [ -n "$aname" ]; then found_exp=$((found_exp+1)); fi
    missing="$missing $v"
  done

  if [ "$found_ok" -eq "${#VARIANTS[@]}" ]; then
    printf 'BUILT\t三個變體都在（kasan/nokasan/symbol）\n'; return 0
  fi

  # 正在 build？（靠 run-name 帶的版本字串）
  local inflight
  inflight="$(jq -r --arg want "$want" '
    [ .[] | select(.status!="completed")
      | select(.displayTitle | ascii_downcase | gsub("v"+$want; $want) | contains($want))
      | "run \(.databaseId) (\(.status))" ] | first // empty' "$CACHE")"
  if [ -n "$inflight" ]; then
    printf 'BUILDING\t%s\n' "$inflight"; return 0
  fi

  if [ "$found_ok" -gt 0 ] || [ "$found_exp" -gt 0 ]; then
    printf 'PARTIAL\t已有 %d/%d 個變體，缺:%s%s\n' "$found_ok" "${#VARIANTS[@]}" \
      "$missing" "$([ "$found_exp" -gt 0 ] && echo "（其中 $found_exp 個已過期）")"
    return 0
  fi

  # 有看不出版本的進行中 run → 不敢說「沒有」
  local unknown
  unknown="$(jq -r '
    [ .[] | select(.status!="completed")
      | select((.displayTitle|ascii_downcase|test("[0-9]+\\.[0-9]+"))|not)
      | "run \(.databaseId) (\(.status))" ] | first // empty' "$CACHE")"
  if [ -n "$unknown" ]; then
    printf 'UNKNOWN\t有進行中的 run 但無法得知版本: %s（舊 run 沒有 run-name）\n' "$unknown"
    return 0
  fi

  printf 'MISSING\t查無此版本的 artifact\n'
}

rc=0
if [ "${#VERSIONS[@]}" -eq 1 ]; then
  res="$(check_one "${VERSIONS[0]}")"
  st="${res%%$'\t'*}"; msg="${res#*$'\t'}"
  [ "$QUIET" = 1 ] || printf '%-10s %-12s %s\n' "${VERSIONS[0]}" "$st" "$msg"
  case "$st" in
    BUILT) rc=0 ;; BUILDING) rc=10 ;; MISSING) rc=20 ;;
    PARTIAL) rc=30 ;; UNKNOWN) rc=40 ;;
  esac
else
  printf '%-10s %-12s %s\n' "版本" "狀態" "說明"
  printf '%s\n' "─────────────────────────────────────────────────────────"
  for ver in "${VERSIONS[@]}"; do
    res="$(check_one "$ver")"
    printf '%-10s %-12s %s\n' "$ver" "${res%%$'\t'*}" "${res#*$'\t'}"
  done
fi
exit "$rc"
