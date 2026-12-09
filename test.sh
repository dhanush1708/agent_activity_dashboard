#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
python3 -B -m unittest discover -s Tests -p 'test_*.py'
python3 -B -m unittest discover -s windows -p 'test_*.py'
compile() {
    swiftc -swift-version 5 -D AGENT_ACTIVITY_TEST_BUILD Models.swift Configuration.swift "$@" -lsqlite3 -o "$out/probe"
}
compile MacReader.swift Tests/MacReaderProbe.swift
python3 Tests/mac_status.py "$out/probe"
compile WindowsReader.swift Tests/WindowsReaderTests.swift
"$out/probe"
compile OpenCodeReader.swift Tests/OpenCodeProbe.swift
"$out/probe" --fixtures
compile ClaudeReader.swift Tests/ClaudeProbe.swift
CLAUDE_CONFIG_DIR="$out/empty" "$out/probe"
compile WindowsReader.swift CustomReader.swift Tests/CustomProbe.swift
"$out/probe"
compile ActivityApp.swift ActivityView.swift SettingsView.swift CustomReader.swift WindowsReader.swift Tests/StaleProbe.swift
"$out/probe"
