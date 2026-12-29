#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
swiftc -swift-version 5 Localization.swift Preferences.swift ScreenshotSaver.swift \
    Shortcuts.swift SingleInstance.swift Updater.swift Tests/main.swift -o "$work/check"
"$work/check" "$work"
