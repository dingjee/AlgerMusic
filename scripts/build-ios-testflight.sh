#!/usr/bin/env bash
# TestFlight（App Store Connect 内测）打包脚本：archive → 导出 .ipa →（可选）上传。
#
# 用法：
#   sh scripts/build-ios-testflight.sh              # archive + 导出 .ipa
#   sh scripts/build-ios-testflight.sh --upload     # 导出后自动上传到 App Store Connect
#   sh scripts/build-ios-testflight.sh --no-sign    # 只 archive 且 **不签名**（本地验证用，不可上传）
#   BUILD_NUMBER=42 sh scripts/build-ios-testflight.sh --upload   # 指定构建号
#   ALGER_MINI_PROFILE_UUID=<uuid> sh scripts/build-ios-testflight.sh
#
# --upload 从 ~/.config/alger-music/asc/config.plist 读取 KeyID、IssuerID、KeyPath。
# ALGER_ASC_CONFIG 可指定另一份 plist；以下环境变量可覆盖本机配置：
#   ASC_KEY_ID      密钥 ID（10 位）
#   ASC_ISSUER_ID   Issuer ID（UUID）
#   ASC_KEY_PATH    .p8 文件路径
# 没有 API Key 时，产物 .ipa 可用 Transporter.app / Xcode Organizer 手动上传。
#
# 产物：
#   .artifacts/ios-archive/AlgerMusicMinimal.xcarchive   归档
#   .artifacts/ios-export/AlgerMusicMinimal.ipa           可上传的包
#
# 依赖：完整 Xcode、xcodegen、Mini 团队 MFMGY838LG 的分发签名。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$ROOT"

UPLOAD=0
NO_SIGN=0
for arg in "$@"; do
  [ "$arg" = "--upload" ] && UPLOAD=1
  [ "$arg" = "--no-sign" ] && NO_SIGN=1
done

if [ "$UPLOAD" -eq 1 ]; then
  if [ "$NO_SIGN" -eq 1 ]; then
    echo "错误：--upload 和 --no-sign 不能同时使用。" >&2
    exit 2
  fi
  ASC_CONFIG="${ALGER_ASC_CONFIG:-$HOME/.config/alger-music/asc/config.plist}"
  if [ -r "$ASC_CONFIG" ]; then
    ASC_KEY_ID="${ASC_KEY_ID:-$(plutil -extract KeyID raw -o - "$ASC_CONFIG" 2>/dev/null || true)}"
    ASC_ISSUER_ID="${ASC_ISSUER_ID:-$(plutil -extract IssuerID raw -o - "$ASC_CONFIG" 2>/dev/null || true)}"
    ASC_KEY_PATH="${ASC_KEY_PATH:-$(plutil -extract KeyPath raw -o - "$ASC_CONFIG" 2>/dev/null || true)}"
  fi
  if [ -z "${ASC_KEY_ID:-}" ] || [ -z "${ASC_ISSUER_ID:-}" ] || [ ! -r "${ASC_KEY_PATH:-}" ]; then
    echo "错误：--upload 需要本机 ASC 配置（${ASC_CONFIG}），或 ASC_KEY_ID / ASC_ISSUER_ID / ASC_KEY_PATH 环境变量。" >&2
    exit 2
  fi
fi

FULL_XCODE="/Applications/Xcode.app/Contents/Developer"
[ -x "$FULL_XCODE/usr/bin/xcodebuild" ] || {
  echo "错误：找不到完整 Xcode（${FULL_XCODE}）" >&2
  exit 1
}
export DEVELOPER_DIR="$FULL_XCODE"

command -v xcodegen >/dev/null 2>&1 || {
  echo "错误：需要 xcodegen（brew install xcodegen）" >&2
  exit 1
}

# 构建号：App Store Connect 要求递增；默认用时间戳（合法整数）。
BUILD_NUMBER="${BUILD_NUMBER:-$(date +%y%m%d%H%M)}"
# 签名团队：与 project.yml 的 DEVELOPMENT_TEAM 一致（导出选项要用）。
TEAM_ID="${TEAM_ID:-MFMGY838LG}"
MINI_BUNDLE_ID="com.alger.music.ios.minimal"
MINI_CONTAINER="iCloud.com.alger.music.ios.minimal"
PROFILE_UUID="${ALGER_MINI_PROFILE_UUID:-}"
APP_DIR="$ROOT/native/ios/App"
PROJECT="$APP_DIR/AlgerMusicMinimal.xcodeproj"
ARCHIVE_DIR="$ROOT/.artifacts/ios-archive"
EXPORT_DIR="$ROOT/.artifacts/ios-export"
DERIVED_DIR="$ROOT/.artifacts/ios-testflight-derived"
LOG="$ROOT/.artifacts/ios-testflight.log"
mkdir -p "$ARCHIVE_DIR" "$EXPORT_DIR"

echo ">> 1/4 构建 FFI xcframework"
sh "$ROOT/scripts/build-ios-ffi.sh" all

echo ">> 2/4 生成 Xcode 工程"
xcodegen generate --spec "$APP_DIR/project.yml" --project "$APP_DIR"

echo ">> 3/4 archive（Release，build ${BUILD_NUMBER}）"
rm -rf "$ARCHIVE_DIR/AlgerMusicMinimal.xcarchive"
if [ "$NO_SIGN" -eq 1 ]; then
  # 未签名：只验证 Release 构建能过（**不可上传**）。
  set +e
  xcodebuild archive \
    -project "$PROJECT" \
    -scheme AlgerMusicMinimal \
    -configuration Release \
    -destination 'generic/platform=iOS' \
    -archivePath "$ARCHIVE_DIR/AlgerMusicMinimal.xcarchive" \
    -derivedDataPath "$DERIVED_DIR" \
    CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
    DEVELOPMENT_TEAM="$TEAM_ID" \
    CODE_SIGNING_ALLOWED=NO \
    > "$LOG" 2>&1
  code=$?
  set -e
  if [ "$code" -ne 0 ]; then
    echo "archive 失败（退出码 ${code}）：" >&2
    grep -E "error:" "$LOG" | sort -u | head -12 >&2
    echo "完整日志：${LOG}" >&2
    exit "$code"
  fi
  echo ">> 未签名归档就绪：${ARCHIVE_DIR}/AlgerMusicMinimal.xcarchive"
  echo ">> （未签名包不可上传；登录 Team 账号后重跑不带 --no-sign 即可导出 .ipa）"
  exit 0
fi
SIGNING_ARGS=(CODE_SIGN_STYLE=Automatic)
if [ -n "$PROFILE_UUID" ]; then
  SIGNING_ARGS=(CODE_SIGN_STYLE=Manual "CODE_SIGN_IDENTITY=Apple Distribution" "PROVISIONING_PROFILE_SPECIFIER=$PROFILE_UUID")
fi
set +e
xcodebuild archive \
  -project "$PROJECT" \
  -scheme AlgerMusicMinimal \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath "$ARCHIVE_DIR/AlgerMusicMinimal.xcarchive" \
  -derivedDataPath "$DERIVED_DIR" \
  -allowProvisioningUpdates \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  "${SIGNING_ARGS[@]}" \
  > "$LOG" 2>&1
code=$?
set -e
if [ "$code" -ne 0 ]; then
  echo "archive 失败（退出码 ${code}）：" >&2
  grep -E "error:|Provisioning|Signing|requires a development team|No profiles" "$LOG" | sort -u | head -12 >&2
  echo "完整日志：${LOG}" >&2
  exit "$code"
fi

APP_PLIST="$ARCHIVE_DIR/AlgerMusicMinimal.xcarchive/Products/Applications/AlgerMusicMinimal.app/Info.plist"
ARCHIVED_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_PLIST")"
if [ "$ARCHIVED_BUNDLE_ID" != "$MINI_BUNDLE_ID" ]; then
  echo "错误：归档 Bundle ID 为 ${ARCHIVED_BUNDLE_ID}，拒绝导出或上传。" >&2
  exit 1
fi

echo ">> 4/4 导出 .ipa（app-store-connect）"
EXPORT_PLIST="$EXPORT_DIR/ExportOptions.plist"
cat > "$EXPORT_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>app-store-connect</string>
    <key>teamID</key>
    <string>${TEAM_ID}</string>
    <key>signingStyle</key>
    <string>automatic</string>
    <key>iCloudContainerEnvironment</key>
    <string>Production</string>
    <key>stripSwiftSymbols</key>
    <true/>
    <key>uploadSymbols</key>
    <true/>
</dict>
</plist>
EOF
if [ -n "$PROFILE_UUID" ]; then
  plutil -replace signingStyle -string manual "$EXPORT_PLIST"
  plutil -insert signingCertificate -string "Apple Distribution" "$EXPORT_PLIST"
  /usr/libexec/PlistBuddy -c 'Add :provisioningProfiles dict' "$EXPORT_PLIST"
  /usr/libexec/PlistBuddy -c "Add :provisioningProfiles:$MINI_BUNDLE_ID string $PROFILE_UUID" "$EXPORT_PLIST"
fi

rm -f "$EXPORT_DIR/AlgerMusicMinimal.ipa"
set +e
xcodebuild -exportArchive \
  -archivePath "$ARCHIVE_DIR/AlgerMusicMinimal.xcarchive" \
  -exportPath "$EXPORT_DIR" \
  -exportOptionsPlist "$EXPORT_PLIST" \
  -allowProvisioningUpdates \
  > "$LOG.export" 2>&1
code=$?
set -e
if [ "$code" -ne 0 ]; then
  echo "导出失败（退出码 ${code}）：" >&2
  tail -n 20 "$LOG.export" >&2
  exit "$code"
fi

IPA="$EXPORT_DIR/AlgerMusicMinimal.ipa"
[ -f "$IPA" ] || { echo "产物缺失：${IPA}" >&2; exit 1; }

VERIFY_DIR="$(mktemp -d "$EXPORT_DIR/verify.XXXXXX")"
trap 'rm -rf -- "$VERIFY_DIR"' EXIT
unzip -q "$IPA" -d "$VERIFY_DIR"
MINI_APP="$VERIFY_DIR/Payload/AlgerMusicMinimal.app"
codesign --verify --strict "$MINI_APP"
codesign -d --entitlements - --xml "$MINI_APP" > "$VERIFY_DIR/signed.plist"
security cms -D -i "$MINI_APP/embedded.mobileprovision" > "$VERIFY_DIR/profile.plist"

require_plist_value() {
  local plist="$1" key="$2" expected="$3" actual
  actual="$(/usr/libexec/PlistBuddy -c "Print $key" "$plist" 2>/dev/null || true)"
  if [ "$actual" != "$expected" ]; then
    echo "IPA verification failed for $key in $(basename "$plist") (expected $expected)." >&2
    exit 1
  fi
}
require_plist_value "$MINI_APP/Info.plist" :CFBundleIdentifier "$MINI_BUNDLE_ID"
require_plist_value "$MINI_APP/Info.plist" :CFBundleVersion "$BUILD_NUMBER"
require_plist_value "$MINI_APP/Info.plist" :CFBundleShortVersionString \
  "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_PLIST")"
for source in signed profile; do
  entitlement_prefix=:
  [ "$source" != profile ] || entitlement_prefix=:Entitlements:
  entitlement_file="$VERIFY_DIR/$source.plist"
  require_plist_value "$entitlement_file" "${entitlement_prefix}application-identifier" "$TEAM_ID.$MINI_BUNDLE_ID"
  require_plist_value "$entitlement_file" "${entitlement_prefix}aps-environment" production
  require_plist_value "$entitlement_file" "${entitlement_prefix}get-task-allow" false
  require_plist_value "$entitlement_file" "${entitlement_prefix}com.apple.developer.icloud-container-identifiers:0" "$MINI_CONTAINER"
  require_plist_value "$entitlement_file" "${entitlement_prefix}com.apple.developer.networking.wifi-info" true
  if /usr/libexec/PlistBuddy -c "Print ${entitlement_prefix}com.apple.developer.icloud-container-identifiers:1" "$entitlement_file" >/dev/null 2>&1; then
    echo "IPA verification found an additional iCloud container in $source entitlements." >&2
    exit 1
  fi
done
require_plist_value "$VERIFY_DIR/signed.plist" :com.apple.developer.icloud-services:0 CloudKit
require_plist_value "$VERIFY_DIR/signed.plist" :com.apple.developer.icloud-container-environment Production
echo ">> .ipa 就绪：${IPA}（构建号 ${BUILD_NUMBER}）"

if [ "$UPLOAD" -eq 1 ]; then
  echo ">> 上传到 App Store Connect…"
  set +e
  xcrun altool --upload-app \
    -f "$IPA" \
    -t ios \
    --apiKey "$ASC_KEY_ID" \
    --apiIssuer "$ASC_ISSUER_ID" \
    --p8-file-path "$ASC_KEY_PATH" \
    > "$LOG.upload" 2>&1
  code=$?
  set -e
  if [ "$code" -ne 0 ]; then
    echo "上传失败（退出码 ${code}）：" >&2
    tail -n 20 "$LOG.upload" >&2
    exit "$code"
  fi
  echo ">> 上传成功（到对应的 App Store Connect 应用 → TestFlight 查看）"
else
  echo ">> 未上传：用 Transporter.app 打开 ${IPA}，或加 --upload 并提供 ASC API Key"
fi
