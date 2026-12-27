#!/usr/bin/env bash
# PR の最新コミットに Verrou のレビューが付くまで待ち、付いたら状況をまとめて出す。
#
# 使い方: watch-verrou.sh <PR番号> [-R owner/repo]
#   リポジトリを省くとカレントディレクトリのものを使う。
#   間隔と打ち切りは環境変数 VERROU_INTERVAL / VERROU_TIMEOUT（秒）で変えられる。
#
# 終了コード: 0=最新コミットへのレビューあり / 2=打ち切り / 3=PR が閉じた / 1=その他のエラー
#
# Verrou の login は REST では "verrou-ds-hermes-agent[bot]"、gh pr view（GraphQL）では
# "verrou-ds-hermes-agent" になる。表記の違いで取りこぼさないよう前方一致で比べる。
# レビュー中に push されると新しいコミットに付くことがあるので、push 直後から見る。
set -euo pipefail

INTERVAL="${VERROU_INTERVAL:-180}"
TIMEOUT="${VERROU_TIMEOUT:-3600}"
BOT_PREFIX="verrou"

usage() { echo "使い方: $(basename "$0") <PR番号> [-R owner/repo]" >&2; exit 1; }

[[ $# -ge 1 ]] || usage
PR="$1"; shift
REPO_ARGS=()
if [[ $# -gt 0 ]]; then
  [[ "$1" == "-R" && $# -eq 2 ]] || usage
  REPO_ARGS=(-R "$2")
fi

log() { echo "[$(date '+%H:%M:%S')] $*"; }

# 最新コミットに付いた Verrou のレビューのうち、一番新しいものの本文を返す（なければ空）
latest_review_on_head() {
  gh pr view "$PR" ${REPO_ARGS[@]+"${REPO_ARGS[@]}"} --json headRefOid,reviews --jq "
    .headRefOid as \$h
    | [.reviews[] | select((.author.login | startswith(\"$BOT_PREFIX\")) and .commit.oid == \$h)]
    | sort_by(.submittedAt) | last // empty
    | .submittedAt + \"\n\" + .body"
}

# バッジ（P0: 1 など）から指摘の件数を読む
count_badge() {
  local level="$1" body="$2" n
  n=$(grep -oE "${level}: [0-9]+" <<<"$body" | head -1 | sed 's/.*: //' || true)
  echo "${n:-?}"
}

summary() {
  local body="$1" url owner name
  url=$(gh pr view "$PR" ${REPO_ARGS[@]+"${REPO_ARGS[@]}"} --json url --jq .url)
  owner=$(cut -d/ -f4 <<<"$url"); name=$(cut -d/ -f5 <<<"$url")

  echo "== Verrou の指摘"
  echo "P0: $(count_badge P0 "$body") / P1: $(count_badge P1 "$body") / P2: $(count_badge P2 "$body")"

  echo "== CI"
  gh pr checks "$PR" ${REPO_ARGS[@]+"${REPO_ARGS[@]}"} --json bucket,name \
    --jq '(group_by(.bucket) | map("\(.[0].bucket): \(length)") | join(" / ")),
          (.[] | select(.bucket == "fail" or .bucket == "pending") | "  \(.bucket): \(.name)")' || true

  echo "== 未resolve のスレッド"
  gh api graphql -F owner="$owner" -F name="$name" -F num="$PR" -f query='
    query($owner:String!, $name:String!, $num:Int!) {
      repository(owner:$owner, name:$name) { pullRequest(number:$num) {
        reviewThreads(first:100) { nodes { isResolved } } } } }' \
    --jq '[.data.repository.pullRequest.reviewThreads.nodes[] | select(.isResolved | not)] | length'

  echo "== 承認・マージ可否"
  gh pr view "$PR" ${REPO_ARGS[@]+"${REPO_ARGS[@]}"} --json reviewDecision,mergeStateStatus \
    --jq '"reviewDecision: \(.reviewDecision) / mergeStateStatus: \(.mergeStateStatus)"'
}

start=$(date +%s)
log "PR #$PR の監視を開始（${INTERVAL}秒おき、${TIMEOUT}秒で打ち切り）"
while :; do
  state=$(gh pr view "$PR" ${REPO_ARGS[@]+"${REPO_ARGS[@]}"} --json state,headRefOid --jq '"\(.state) \(.headRefOid[0:7])"')
  if [[ "${state%% *}" != "OPEN" ]]; then
    log "PR が ${state%% *} になったので終了"; exit 3
  fi

  found=$(latest_review_on_head)
  if [[ -n "$found" ]]; then
    log "最新コミット ${state#* } に Verrou のレビューあり（$(head -1 <<<"$found")）"
    summary "$(tail -n +2 <<<"$found")"
    exit 0
  fi

  elapsed=$(( $(date +%s) - start ))
  if (( elapsed >= TIMEOUT )); then
    log "$(( elapsed / 60 ))分待ったが、最新コミット ${state#* } に Verrou のレビューは付かなかった"
    exit 2
  fi
  log "最新コミット ${state#* } へのレビューはまだない（経過 $(( elapsed / 60 ))分）"
  sleep "$INTERVAL"
done
