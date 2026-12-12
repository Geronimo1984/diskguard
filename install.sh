#!/bin/zsh
# Установка DiskGuard: ~/Applications/DiskGuard.app + запуск при входе (LaunchAgent).
# Если рядом лежит готовый DiskGuard.app (из релиза) — ставится он; иначе собирается из исходников
# (нужны Xcode Command Line Tools: xcode-select --install).
set -e
cd "$(dirname "$0")"

APP="$HOME/Applications/DiskGuard.app"
PLIST="$HOME/Library/LaunchAgents/ru.diskguard.plist"
LABEL="ru.diskguard"

mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
rm -rf "$APP" "$HOME/Applications/STOROZH.app"   # прежнее имя приложения

if [ -d "./DiskGuard.app" ]; then
    cp -R ./DiskGuard.app "$APP"
    xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true
else
    ./build.sh
    cp -R build/DiskGuard.app "$APP"
fi

cat > "$PLIST" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key>
    <array><string>$APP/Contents/MacOS/DiskGuard</string></array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
    <key>LimitLoadToSessionType</key><string>Aqua</string>
    <key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
PLISTEOF

launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "DiskGuard установлен и запущен (значок диска в строке меню). Лог: ~/Library/Logs/DiskGuard.log"
