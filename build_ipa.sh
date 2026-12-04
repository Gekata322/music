#!/bin/bash
#
# Сборка неподписанного .ipa для установки через Sideloadly / AltStore / TrollStore.
#
# Требования: macOS с Xcode 16+.
# Запуск из корня репозитория:  bash build_ipa.sh
# Результат: build/Music-unsigned.ipa
#

set -euo pipefail
cd "$(dirname "$0")"

echo "==> Очистка build/"
rm -rf build
mkdir -p build

echo "==> Компиляция (Release, iphoneos, без подписи)"
xcodebuild \
  -project Music.xcodeproj \
  -target Music \
  -configuration Release \
  -sdk iphoneos \
  -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGN_IDENTITY="" \
  CODE_SIGN_ENTITLEMENTS="" \
  build

APP_PATH=$(find build/DerivedData/Build/Products/Release-iphoneos -maxdepth 1 -type d -name "Music.app" | head -n 1)
if [ -z "$APP_PATH" ]; then
  echo "ОШИБКА: Music.app не найден — сборка не удалась."
  exit 1
fi

echo "==> Упаковка в .ipa"
mkdir -p build/Payload
cp -R "$APP_PATH" build/Payload/
( cd build && zip -qry Music-unsigned.ipa Payload )
rm -rf build/Payload

echo ""
echo "Готово: build/Music-unsigned.ipa"
echo "Дальше: Sideloadly или AltStore подпишут этот файл твоим Apple ID и установят на iPhone."
echo "Инструкция — в README.md (раздел «Способ 2»)."
