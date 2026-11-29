#!/usr/bin/env bash
# 在 macOS 上一键出已签名 IPA：导入 p12 与两份描述文件，归档、导出并校验产物。
#
# 用法：
#   ./scripts/build-ipa.sh --p12 cert.p12 --p12-password '***' \
#       --app-profile app.mobileprovision --ext-profile ext.mobileprovision \
#       --team-id ABCDE12345 [--method development] [--output dist]
#
# 参数说明见 ./scripts/build-ipa.sh --help

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PROJECT_DIR=$(cd "$SCRIPT_DIR/.." && pwd)

PROJECT="$PROJECT_DIR/CloudPanDirect.xcodeproj"
SCHEME="CloudPanDirect"
CONFIGURATION="Release"
METHOD="development"
IDENTITY="Apple Development"
OUTPUT_DIR="$PROJECT_DIR/dist"
APP_BUNDLE_ID="com.zaka.baidudirect"
EXT_BUNDLE_ID="com.zaka.baidudirect.tunnel"

P12=""
P12_PASSWORD=""
APP_PROFILE=""
EXT_PROFILE=""
TEAM_ID=""
UNSIGNED=false

usage() {
  cat <<'EOF'
用法：build-ipa.sh [选项]

必填（签名模式）：
  --p12 <路径>            导出的 .p12 证书（含私钥）
  --p12-password <密码>   p12 密码
  --app-profile <路径>    宿主 App 的 .mobileprovision
  --ext-profile <路径>    网络扩展的 .mobileprovision
  --team-id <TeamID>      10 位开发者 Team ID

可选：
  --method <方式>         development | ad-hoc | app-store-connect | enterprise，默认 development
  --identity <名称>       代码签名标识，默认 "Apple Development"
  --configuration <配置>  Release | Debug，默认 Release
  --output <目录>         IPA 输出目录，默认 ./dist
  --app-bundle-id <ID>    宿主 Bundle ID，默认 com.zaka.baidudirect
  --ext-bundle-id <ID>    扩展 Bundle ID，默认 com.zaka.baidudirect.tunnel
  --unsigned              跳过签名，只产未签名 IPA（安装前需自签）
  -h, --help              显示本帮助

注意：method 必须与描述文件类型匹配。development 描述文件配 development，
ad-hoc 描述文件配 ad-hoc，混用会在导出阶段报 profile 类型不匹配。
EOF
}

die() {
  echo "错误：$*" >&2
  exit 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --p12) P12="$2"; shift 2 ;;
    --p12-password) P12_PASSWORD="$2"; shift 2 ;;
    --app-profile) APP_PROFILE="$2"; shift 2 ;;
    --ext-profile) EXT_PROFILE="$2"; shift 2 ;;
    --team-id) TEAM_ID="$2"; shift 2 ;;
    --method) METHOD="$2"; shift 2 ;;
    --identity) IDENTITY="$2"; shift 2 ;;
    --configuration) CONFIGURATION="$2"; shift 2 ;;
    --output) OUTPUT_DIR="$2"; shift 2 ;;
    --app-bundle-id) APP_BUNDLE_ID="$2"; shift 2 ;;
    --ext-bundle-id) EXT_BUNDLE_ID="$2"; shift 2 ;;
    --unsigned) UNSIGNED=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数：$1" >&2; usage >&2; exit 2 ;;
  esac
done

[ -d "$PROJECT" ] || die "工程不存在：$PROJECT"

if [ "$UNSIGNED" = false ]; then
  [ -n "$P12" ] || die "缺少 --p12（或用 --unsigned 出未签名包）"
  [ -n "$APP_PROFILE" ] || die "缺少 --app-profile：宿主 App 的描述文件"
  [ -n "$EXT_PROFILE" ] || die "缺少 --ext-profile：网络扩展的描述文件"
  [ -n "$TEAM_ID" ] || die "缺少 --team-id"
  [ -n "$P12_PASSWORD" ] || die "缺少 --p12-password"
  [ -f "$P12" ] || die "p12 不存在：$P12"
  [ -f "$APP_PROFILE" ] || die "宿主描述文件不存在：$APP_PROFILE"
  [ -f "$EXT_PROFILE" ] || die "扩展描述文件不存在：$EXT_PROFILE"
fi

for bin in xcodebuild security openssl; do
  command -v "$bin" >/dev/null 2>&1 || die "缺少 ${bin}：本脚本必须在 macOS + Xcode 环境运行"
done
[ -x /usr/libexec/PlistBuddy ] || die "缺少 /usr/libexec/PlistBuddy：请在 macOS 上运行"

BUILD_DIR="$PROJECT_DIR/build/cli"
ARCHIVE_PATH="$BUILD_DIR/CloudPanDirect.xcarchive"
mkdir -p "$BUILD_DIR" "$OUTPUT_DIR"

# ---------------------------------------------------------------- 描述文件解析
plist_buddy() {
  local plist="$1"
  local key="$2"
  /usr/libexec/PlistBuddy -c "Print :$key" "$plist" 2>/dev/null || printf ''
}

decode_profile() {
  local src="$1"
  local tag="$2"
  local decoded="$BUILD_DIR/$tag.profile.plist"
  security cms -D -i "$src" > "$decoded" || die "无法解析描述文件：$src"
  printf '%s' "$decoded"
}

check_profile() {
  local src="$1"
  local expected_id="$2"
  local need_network_extension="$3"
  local tag="$4"

  local decoded
  decoded=$(decode_profile "$src" "$tag")
  local uuid name app_id expiration
  uuid=$(plist_buddy "$decoded" "UUID")
  name=$(plist_buddy "$decoded" "Name")
  app_id=$(plist_buddy "$decoded" "Entitlements:application-identifier")
  expiration=$(plist_buddy "$decoded" "ExpirationDate")

  [ -n "$uuid" ] || die "$tag 描述文件缺少 UUID：$src"
  [ -n "$name" ] || die "$tag 描述文件缺少 Name：$src"

  case "$app_id" in
    *."$expected_id") ;;
    *) die "$tag 描述文件与 Bundle ID 不匹配：期望 ${expected_id}，实际 application-identifier=$app_id" ;;
  esac

  if [ "$need_network_extension" = true ]; then
    local ne
    ne=$(plist_buddy "$decoded" "Entitlements:com.apple.developer.networking.networkextension")
    [ -n "$ne" ] || die "扩展描述文件不含网络扩展能力，请在 App ID 上开启 Network Extensions 后重新下载 profile"
  fi

  echo "描述文件：${name}（${uuid}），到期 $expiration" >&2
  printf '%s' "$uuid"
}

# ---------------------------------------------------------------- 签名准备
KEYCHAIN_PATH=""
cleanup() {
  if [ -n "$KEYCHAIN_PATH" ] && [ -f "$KEYCHAIN_PATH" ]; then
    security delete-keychain "$KEYCHAIN_PATH" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

PROFILE_APP_SPECIFIER=""
PROFILE_EXT_SPECIFIER=""

if [ "$UNSIGNED" = false ]; then
  PROFILE_APP_SPECIFIER=$(check_profile "$APP_PROFILE" "$APP_BUNDLE_ID" false "app")
  PROFILE_EXT_SPECIFIER=$(check_profile "$EXT_PROFILE" "$EXT_BUNDLE_ID" true "ext")

  KEYCHAIN_PATH="$BUILD_DIR/signing-$$.keychain-db"
  KEYCHAIN_PASS=$(openssl rand -base64 24)
  security create-keychain -p "$KEYCHAIN_PASS" "$KEYCHAIN_PATH"
  security set-keychain-settings -lut 21600 "$KEYCHAIN_PATH"
  security unlock-keychain -p "$KEYCHAIN_PASS" "$KEYCHAIN_PATH"
  security import "$P12" -P "$P12_PASSWORD" -A -t cert -f pkcs12 -k "$KEYCHAIN_PATH" \
    || die "导入 p12 失败：检查密码是否正确、文件是否含私钥"
  security set-key-partition-list -S apple-tool:,apple: -k "$KEYCHAIN_PASS" "$KEYCHAIN_PATH" >/dev/null
  security list-keychain -d user -s "$KEYCHAIN_PATH"
  echo "证书已导入临时钥匙串"

  PROFILE_DIR="$HOME/Library/MobileDevice/Provisioning Profiles"
  mkdir -p "$PROFILE_DIR"
  cp "$APP_PROFILE" "$PROFILE_DIR/$PROFILE_APP_SPECIFIER.mobileprovision"
  cp "$EXT_PROFILE" "$PROFILE_DIR/$PROFILE_EXT_SPECIFIER.mobileprovision"
  echo "两份描述文件已安装"
fi

# ---------------------------------------------------------------- 归档
echo "开始归档（${CONFIGURATION}）"
rm -rf "$ARCHIVE_PATH"

archive_args=(
  archive
  -project "$PROJECT"
  -scheme "$SCHEME"
  -configuration "$CONFIGURATION"
  -sdk iphoneos
  -destination "generic/platform=iOS"
  -archivePath "$ARCHIVE_PATH"
  -derivedDataPath "$BUILD_DIR/DerivedData"
)

if [ "$UNSIGNED" = false ]; then
  archive_args+=(
    CODE_SIGN_STYLE=Manual
    CODE_SIGN_IDENTITY="$IDENTITY"
    DEVELOPMENT_TEAM="$TEAM_ID"
    PROFILE_APP="$PROFILE_APP_SPECIFIER"
    PROFILE_EXT="$PROFILE_EXT_SPECIFIER"
  )
else
  archive_args+=(
    CODE_SIGNING_ALLOWED=NO
    CODE_SIGNING_REQUIRED=NO
    CODE_SIGN_IDENTITY=""
    PROVISIONING_PROFILE_SPECIFIER=""
    ENABLE_BITCODE=NO
  )
fi

xcodebuild "${archive_args[@]}"
[ -d "$ARCHIVE_PATH" ] || die "归档目录未生成：$ARCHIVE_PATH"

# ---------------------------------------------------------------- 导出
rm -rf "$OUTPUT_DIR/export"
mkdir -p "$OUTPUT_DIR/export"
EXPORT_OPTIONS="$BUILD_DIR/ExportOptions.plist"

if [ "$UNSIGNED" = false ]; then
  cat > "$EXPORT_OPTIONS" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key>
  <string>$METHOD</string>
  <key>signingStyle</key>
  <string>manual</string>
  <key>teamID</key>
  <string>$TEAM_ID</string>
  <key>destination</key>
  <string>export</string>
  <key>compileBitcode</key>
  <false/>
  <key>stripSwiftSymbols</key>
  <true/>
  <key>provisioningProfiles</key>
  <dict>
    <key>$APP_BUNDLE_ID</key>
    <string>$PROFILE_APP_SPECIFIER</string>
    <key>$EXT_BUNDLE_ID</key>
    <string>$PROFILE_EXT_SPECIFIER</string>
  </dict>
</dict>
</plist>
PLIST
  xcodebuild -exportArchive \
    -archivePath "$ARCHIVE_PATH" \
    -exportPath "$OUTPUT_DIR/export" \
    -exportOptionsPlist "$EXPORT_OPTIONS"
else
  APP_PATH=$(find "$ARCHIVE_PATH/Products/Applications" -maxdepth 1 -name "*.app" | head -n 1)
  [ -n "$APP_PATH" ] || die "归档里没有 .app"
  PACK_DIR="$BUILD_DIR/payload"
  rm -rf "$PACK_DIR"
  mkdir -p "$PACK_DIR/Payload"
  cp -R "$APP_PATH" "$PACK_DIR/Payload/"
  (cd "$PACK_DIR" && /usr/bin/zip -qry "$OUTPUT_DIR/export/CloudPanDirect-unsigned.ipa" Payload)
fi

# ---------------------------------------------------------------- 校验
IPA_PATH=$(find "$OUTPUT_DIR/export" -maxdepth 1 -name "*.ipa" | head -n 1)
[ -n "$IPA_PATH" ] || die "导出目录里没有 ipa"

unzip -l "$IPA_PATH" | grep -q "Payload/.*\.app/" || die "IPA 结构不正确：缺少 Payload/*.app"
unzip -l "$IPA_PATH" | grep -q "Payload/.*\.app/PlugIns/.*\.appex/" || die "IPA 结构不正确：网络扩展未嵌入"

if [ "$UNSIGNED" = false ]; then
  CHECK_DIR="$BUILD_DIR/ipa-check"
  rm -rf "$CHECK_DIR"
  mkdir -p "$CHECK_DIR"
  unzip -q "$IPA_PATH" -d "$CHECK_DIR"
  APP_IN_IPA=$(find "$CHECK_DIR/Payload" -maxdepth 1 -name "*.app" | head -n 1)
  codesign -dv --verbose=2 "$APP_IN_IPA" 2>&1 | sed -n '1,12p'
  for appex in "$APP_IN_IPA"/PlugIns/*.appex; do
    codesign -dv --verbose=2 "$appex" 2>&1 | sed -n '1,6p'
  done
  codesign --verify --deep --strict "$APP_IN_IPA" || die "签名校验失败"
  echo "签名校验通过"
fi

echo "完成：$IPA_PATH"
echo "安装：用 Xcode Devices and Simulators 拖入，或用侧载工具签名后安装（--unsigned 产物需自签）"