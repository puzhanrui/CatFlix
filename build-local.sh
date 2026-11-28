#!/usr/bin/env bash
# 本地 Mac 一键构建（无 Mac 可忽略此文件，走 GitHub Actions）
set -euo pipefail

if ! command -v xcodegen >/dev/null 2>&1; then
  brew install xcodegen
fi

xcodegen generate --spec project.yml

xcodebuild \
  -project CatFlix.xcodeproj \
  -scheme CatFlix \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath "$PWD/build/CatFlix.xcarchive" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  ENTITLEMENTS_REQUIRED=NO \
  clean archive

APP="build/CatFlix.xcarchive/Products/Applications/CatFlix.app"
test -d "$APP" || { echo "ERROR: app bundle not found"; exit 1; }

mkdir -p build/Payload
cp -R "$APP" build/Payload/
cd build
zip -qry CatFlix.ipa Payload
ls -lh CatFlix.ipa
echo "IPA ready: $PWD/build/CatFlix.ipa"
