#!/bin/zsh
# Pure-logic tests for the Catch-up History limit (Shared/CatchupHistoryLimit.swift).
set -e
cd "$(dirname "$0")"
OUT=$(mktemp -d)
xcrun swiftc -swift-version 6 -O -o "$OUT/history_tests" main.swift ../../Shared/CatchupHistoryLimit.swift
"$OUT/history_tests"
