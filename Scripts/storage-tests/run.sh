#!/bin/zsh
# Pure-logic tests for the Guide Days size estimate (Shared/GuideStorage.swift).
set -e
cd "$(dirname "$0")"
OUT=$(mktemp -d)
xcrun swiftc -swift-version 6 -O -o "$OUT/storage_tests" main.swift ../../Shared/GuideStorage.swift
"$OUT/storage_tests"
