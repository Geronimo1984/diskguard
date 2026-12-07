#!/bin/zsh
# Полное удаление DiskGuard.
launchctl bootout "gui/$(id -u)/ru.diskguard" 2>/dev/null
rm -f "$HOME/Library/LaunchAgents/ru.diskguard.plist"
rm -rf "$HOME/Applications/DiskGuard.app"
echo "DiskGuard удалён."
