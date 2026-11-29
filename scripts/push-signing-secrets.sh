#!/usr/bin/env bash
# 把签名材料编码并写入 GitHub 仓库 Secrets（先跑一致性校验，不通过就停）。
#
# 用法：
#   scripts/push-signing-secrets.sh \
#     --p12 ~/Downloads/CloudPanDirect.p12 --p12-password 'pass' \
#     --app-profile ~/Downloads/App.mobileprovision \
#     --ext-profile ~/Downloads/Tunnel.mobileprovision \
#     --team A1B2C3D4E5 --repo yeluoc/CloudPanDirect
#
# 需要 gh 已登录（gh auth status 有 workflow/repo 权限）。加 --dry-run 只看动作不写。
set -euo pipefail

P12=""; P12_PASSWORD=""; APP_PROFILE=""; EXT_PROFILE=""; TEAM=""; REPO=""
KEYCHAIN_PASSWORD=""; DRY_RUN="false"

usage() { sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

while [ $# -gt 0 ]; do
  case "$1" in
    --p12) P12="$2"; shift 2 ;;
    --p12-password) P12_PASSWORD="$2"; shift 2 ;;
    --app-profile) APP_PROFILE="$2"; shift 2 ;;
    --ext-profile) EXT_PROFILE="$2"; shift 2 ;;
    --team) TEAM="$2"; shift 2 ;;
    --repo) REPO="$2"; shift 2 ;;
    --keychain-password) KEYCHAIN_PASSWORD="$2"; shift 2 ;;
    --dry-run) DRY_RUN="true"; shift ;;
    -h|--help) usage ;;
    *) echo "未知参数：$1" >&2; usage ;;
  esac
done

[ -n "$P12" ] && [ -n "$P12_PASSWORD" ] || { echo "必须给 --p12 与 --p12-password" >&2; exit 1; }
[ -n "$APP_PROFILE" ] && [ -n "$EXT_PROFILE" ] || { echo "必须给 --app-profile 与 --ext-profile" >&2; exit 1; }
[ -n "$TEAM" ] || { echo "必须给 --team（Team ID）" >&2; exit 1; }

if [ "$DRY_RUN" != "true" ]; then
  command -v gh >/dev/null 2>&1 || { echo "没装 gh：brew install gh，然后 gh auth login" >&2; exit 1; }
  gh auth status >/dev/null 2>&1 || { echo "gh 未登录：先 gh auth login" >&2; exit 1; }
fi

HERE=$(cd "$(dirname "$0")" && pwd)

echo "== 1/3 一致性校验"
bash "$HERE/check-signing-assets.sh" \
  --p12 "$P12" --p12-password "$P12_PASSWORD" \
  --app-profile "$APP_PROFILE" --ext-profile "$EXT_PROFILE" \
  --team "$TEAM" --method development

echo
echo "== 2/3 编码"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
base64_of() { openssl base64 -A -in "$1"; }
CERT_B64=$(base64_of "$P12")
APP_B64=$(base64_of "$APP_PROFILE")
EXT_B64=$(base64_of "$EXT_PROFILE")
printf '  证书 base64：%s 字符\n  宿主 profile：%s 字符\n  扩展 profile：%s 字符\n' \
  "${#CERT_B64}" "${#APP_B64}" "${#EXT_B64}"

echo
echo "== 3/3 写入 Secrets"
set_secret() {
  local name="$1" value="$2"
  if [ "$DRY_RUN" = "true" ]; then
    echo "  [dry-run] ${name}（${#value} 字符）"
  else
    if [ -n "$REPO" ]; then
      printf '%s' "$value" | gh secret set "$name" -R "$REPO"
    else
      printf '%s' "$value" | gh secret set "$name"
    fi
    echo "  已写入 $name"
  fi
}

set_secret BUILD_CERTIFICATE_BASE64 "$CERT_B64"
set_secret P12_PASSWORD "$P12_PASSWORD"
set_secret PROVISIONING_PROFILE_APP_BASE64 "$APP_B64"
set_secret PROVISIONING_PROFILE_EXT_BASE64 "$EXT_B64"
set_secret DEVELOPMENT_TEAM "$TEAM"
[ -n "$KEYCHAIN_PASSWORD" ] && set_secret KEYCHAIN_PASSWORD "$KEYCHAIN_PASSWORD"

echo
echo "完成。到仓库 Actions → Build IPA → Run workflow，export_method 选 development。"