#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

bundle="$PWD/build/Agent Activity Dashboard.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp integrations/pi/agent-activity.ts "$bundle/Contents/Resources/"
python3 configure.py "$bundle/Contents/Info.plist"

icon="$bundle/Contents/Resources/AppIcon.icns"
if [[ ! -f "$icon" || AppIcon.swift -nt "$icon" ]]; then
    icon_dir=$(mktemp -d)
    trap 'rm -r "$icon_dir"' EXIT
    mkdir "$icon_dir/AppIcon.iconset"
    swift AppIcon.swift "$icon_dir/AppIcon.iconset"
    iconutil --convert icns --output "$icon" "$icon_dir/AppIcon.iconset"
fi

arch=$(uname -m)
swiftc -swift-version 5 -target "$arch-apple-macos14.0" -O \
    ActivityApp.swift ActivityView.swift SettingsView.swift Models.swift Configuration.swift *Reader.swift WindowsSSH.swift \
    -lsqlite3 -o "$bundle/Contents/MacOS/AgentActivityDashboard"

codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
printf '%s\n' "$bundle"
