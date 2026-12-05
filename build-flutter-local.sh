#!/usr/bin/env bash
# Linux 侧静态检查（本地 Flutter 3.0/Dart 2.17 太老，不编 iOS，只做能做的检查）。
# iOS 编译唯一权威是 CI（macos-latest + Flutter 3.44.2，R29 起）。
set -u

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

echo "=== [1/4] cat_host.js 真抄逐字节校验 ==="
if [ -f tools/baseline/cat_host.js ]; then
  shasum -a 256 tools/baseline/cat_host.js assets/engine/cat_host.js
  cmp tools/baseline/cat_host.js assets/engine/cat_host.js && echo "OK: cat_host.js 逐字节一致" || {
    echo "FAIL: cat_host.js 被修改"; exit 1; }
else
  echo "WARN: 无校验基线，跳过"
fi

echo "=== [2/4] cat_host.js / engine-boot.js 语法 ==="
node --check assets/engine/cat_host.js && echo "OK: cat_host.js"
node --check assets/engine/engine-boot.js && echo "OK: engine-boot.js"

echo "=== [3/4] Python 引擎语法 ==="
python3 -m py_compile assets/engine/python/main.py assets/engine/python/runner.py \
  assets/engine/python/base/spider.py assets/engine/python/base/localProxy.py && echo "OK: python"

echo "=== [4/4] Dart 静态分析（本地 SDK 可能过老，结果仅供参考） ==="
if command -v flutter >/dev/null 2>&1; then
  flutter analyze 2>&1 | head -80 || echo "WARN: flutter analyze 因 SDK 版本/依赖问题未通过（CI 为准）"
else
  echo "WARN: flutter 未安装，跳过"
fi

echo "=== 版本号 v64 同步检查 ==="
grep -n "CFBundleVersion" -A1 ios/Runner/Info.plist | head -2
grep -n "version:" pubspec.yaml | head -1
grep -n "PRODUCT_BUNDLE_IDENTIFIER" ios/Runner.xcodeproj/project.pbxproj | head -2
echo "DONE"
