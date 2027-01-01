#!/bin/bash
# Збірка SysPulse.app.
#
# SwiftPM робить лише бінарник; macOS для menu bar-додатка потрібен бандл
# з Info.plist (без нього немає ні LSUIElement, ні автозапуску).
set -euo pipefail
cd "$(dirname "$0")"

APP="build/SysPulse.app"
swift build -c release
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# SwiftPM записує в бінарник SDK 14.0, і macOS малює такій програмі старе сіре вікно без скла й великих заокруглень. Ставимо
# справжній SDK, з яким зібрано, - як це робить Xcode.
xcrun vtool -set-build-version macos 14.0 "$(xcrun --sdk macosx --show-sdk-version)" -replace \
  -output "$APP/Contents/MacOS/SysPulse" .build/release/SysPulse 2>/dev/null
# Іконку генерує ./icon.sh; у git лежить і скрипт, і готовий .icns.
cp SysPulse.icns "$APP/Contents/Resources/SysPulse.icns"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>SysPulse</string>
  <key>CFBundleDisplayName</key><string>SysPulse</string>
  <key>CFBundleIdentifier</key><string>com.zakharii.syspulse</string>
  <key>CFBundleVersion</key><string>2.0</string>
  <key>CFBundleShortVersionString</key><string>2.0</string>
  <key>CFBundleExecutable</key><string>SysPulse</string>
  <key>CFBundleIconFile</key><string>SysPulse</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <!-- Лише menu bar: без іконки в Dock і без пункту в перемикачі вікон. -->
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <!-- Без цих пояснень macOS мовчки відмовляє. -->
  <key>NSAppleEventsUsageDescription</key>
  <string>Щоб показувати список відкритих вкладок Chrome.</string>
  <key>NSDesktopFolderUsageDescription</key>
  <string>Проєкт AOA лежить на робочому столі: звідси видно хід рендеру відео й автовикладки, а ще скільки місця займають теки.</string>
  <key>NSDocumentsFolderUsageDescription</key>
  <string>Щоб порахувати, скільки місця займають документи.</string>
  <key>NSDownloadsFolderUsageDescription</key>
  <string>Щоб порахувати, скільки місця займають завантаження.</string>
</dict>
</plist>
PLIST

# Сталий підпис: дозволи macOS привʼязані до нього. Одноразовий (`--sign -`) змінюється з кожною збіркою, і вже
# наданий дозвіл перестає діяти, хоча в Системних налаштуваннях він увімкнений.
IDENTITY="${SYSPULSE_IDENTITY:-$(security find-identity -v -p codesigning | awk '/Developer ID Application|Apple Development/ { print $2; exit }')}"
codesign --force --sign "${IDENTITY:--}" "$APP"
[ -n "$IDENTITY" ] || echo "УВАГА: сертифіката немає, підпис одноразовий - дозволи macOS доведеться давати після кожної збірки"
echo "Готово: $APP"
