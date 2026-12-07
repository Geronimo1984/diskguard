#!/bin/zsh
# Полное удаление STOROZH.
launchctl bootout "gui/$(id -u)/ru.diskguard" 2>/dev/null
rm -f "$HOME/Library/LaunchAgents/ru.diskguard.plist"
rm -rf "$HOME/Applications/STOROZH.app"
echo "STOROZH удалён."
