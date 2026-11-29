#!/usr/bin/env bash
# 把本工程推到 GitHub，触发 Actions，等 macOS 运行器出包，并把 ipa 取回 dist/。
#
# 用法：
#   GITHUB_TOKEN=ghp_xxx REPO=owner/repo ./scripts/push-to-github.sh
#   GITHUB_TOKEN=ghp_xxx REPO=owner/repo CREATE=1 ./scripts/push-to-github.sh
#
# 令牌权限：classic PAT 勾 repo + workflow；fine-grained 勾 Contents、Workflows 读写。
# 令牌只作为环境变量使用，不写入文件、不写进 .git/config。
set -euo pipefail

: "${GITHUB_TOKEN:?需要 GITHUB_TOKEN（classic PAT：repo + workflow）}"
: "${REPO:?需要 REPO=owner/repo}"
OWNER="${REPO%%/*}"
NAME="${REPO##*/}"
BRANCH="${BRANCH:-main}"
WORKFLOW_FILE="build-ipa.yml"
API="https://api.github.com"

cd "$(dirname "$0")/.."
ROOT="$(pwd)"

api() {
  curl -sS -H "Authorization: Bearer $GITHUB_TOKEN" \
       -H "Accept: application/vnd.github+json" \
       -H "X-GitHub-Api-Version: 2022-11-28" "$@"
}

if [ "${CREATE:-0}" = "1" ]; then
  code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$API/user/repos" \
    -H "Authorization: Bearer $GITHUB_TOKEN" \
    -H "Accept: application/vnd.github+json" \
    -d "{\"name\":\"$NAME\",\"private\":false}")
  case "$code" in
    201) echo "已创建仓库 $OWNER/${NAME}（public）" ;;
    422) echo "仓库 $OWNER/$NAME 已存在，继续推送" ;;
    *)   echo "创建仓库失败（HTTP ${code}），用 CREATE=0 对已有仓库重试" >&2; exit 1 ;;
  esac
fi

if ! git remote get-url origin >/dev/null 2>&1; then
  git remote add origin "https://github.com/$OWNER/$NAME.git"
fi

echo "推送 $BRANCH 到 $OWNER/$NAME ..."
git push "https://x-access-token:$GITHUB_TOKEN@github.com/$OWNER/$NAME.git" "$BRANCH"

# 等这次推送触发的 run 出现
run_id=""
for _ in $(seq 1 30); do
  run_id=$(api "$API/repos/$OWNER/$NAME/actions/runs?branch=$BRANCH&per_page=1" \
    | python -c 'import json,sys; d=json.load(sys.stdin); r=d.get("workflow_runs") or []; print(r[0]["id"] if r else "")')
  [ -n "$run_id" ] && break
  sleep 5
done
[ -n "$run_id" ] || { echo "没等到 run 记录，去 Actions 页面看一眼" >&2; exit 1; }
echo "run: https://github.com/$OWNER/$NAME/actions/runs/$run_id"

status=""
for _ in $(seq 1 120); do
  read -r status conclusion < <(api "$API/repos/$OWNER/$NAME/actions/runs/$run_id" \
    | python -c 'import json,sys; d=json.load(sys.stdin); print(d.get("status"), d.get("conclusion") or "-")')
  echo "  $status / $conclusion"
  [ "$status" = "completed" ] && break
  sleep 15
done
[ "$status" = "completed" ] || { echo "超时未完成，去页面看日志" >&2; exit 1; }

if [ "$conclusion" != "success" ]; then
  echo "构建失败（${conclusion}），日志：https://github.com/$OWNER/$NAME/actions/runs/$run_id" >&2
  exit 1
fi

mkdir -p dist
art_id=$(api "$API/repos/$OWNER/$NAME/actions/runs/$run_id/artifacts" \
  | python -c 'import json,sys; d=json.load(sys.stdin); a=[x for x in d.get("artifacts",[]) if x["name"]=="CloudPanDirect-ipa"]; print(a[0]["archive_download_url"] if a else "")')
[ -n "$art_id" ] || { echo "没找到 CloudPanDirect-ipa 产物" >&2; exit 1; }

echo "下载产物 ..."
api -L "$art_id" -o dist/CloudPanDirect-ipa.zip
rm -rf dist/ipa && mkdir -p dist/ipa
unzip -qo dist/CloudPanDirect-ipa.zip -d dist/ipa
IPA=$(find dist/ipa -name '*.ipa' | head -n 1)
[ -n "$IPA" ] || { echo "压缩包里没有 ipa" >&2; exit 1; }
cp "$IPA" "dist/$(basename "$IPA")"
echo "完成：$ROOT/dist/$(basename "$IPA")"
echo "未签名包，安装前用 Sideloadly / 爱思助手 重签一次。"