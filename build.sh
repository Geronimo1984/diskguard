#!/bin/zsh
# Сборка build/STOROZH.app (универсальная: Apple Silicon + Intel) и build/STOROZH-mac.zip для релиза.
set -e
cd "$(dirname "$0")"

APP=build/STOROZH.app
rm -rf build && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -target arm64-apple-macos13.3 DiskGuard.swift -o build/DiskGuard-arm64
swiftc -O -target x86_64-apple-macos13.3 DiskGuard.swift -o build/DiskGuard-x86_64
lipo -create build/DiskGuard-arm64 build/DiskGuard-x86_64 -output "$APP/Contents/MacOS/DiskGuard"
rm build/DiskGuard-arm64 build/DiskGuard-x86_64
cp Info.plist "$APP/Contents/Info.plist"
cp assets/icon.icns "$APP/Contents/Resources/icon.icns"
cp -R ui "$APP/Contents/Resources/ui"
codesign --force --sign - "$APP"

# архив релиза: приложение + установщик + удаление
mkdir -p build/STOROZH
cp -R "$APP" build/STOROZH/
cp install.sh uninstall.sh build/STOROZH/
(cd build && ditto -c -k --sequesterRsrc --keepParent STOROZH STOROZH-mac.zip)
rm -rf build/STOROZH
echo "готово: $APP, build/STOROZH-mac.zip"
