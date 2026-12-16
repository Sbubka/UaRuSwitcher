#!/bin/bash
# Проверки логики трёх раскладок. XCTest требует полного Xcode, поэтому собираем исходники
# приложения (без main.swift) вместе с checks/main.swift обычным swiftc.
# Раскладку системы проверки не меняют; нужны включённые английская, русская и украинская.
set -e
cd "$(dirname "$0")/.."
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
swiftc -O -swift-version 6 -suppress-warnings -o "$OUT/rs-checks" \
    $(ls Sources/RuSwitcher/*.swift | grep -v '/main.swift$') Tests/checks/main.swift
"$OUT/rs-checks" "$PWD/Resources"
