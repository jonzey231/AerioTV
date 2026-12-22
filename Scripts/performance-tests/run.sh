#!/bin/zsh
# Work on a long list grows with the list and no faster (docs/Performance.md). No unit-test target
# exists, so this compiles the shipping sources with swiftc, optimized as the app ships, and runs them
# on macOS.
set -e
cd "$(dirname "$0")"
OUT=$(mktemp -d)
xcrun swiftc -swift-version 6 -O -o "$OUT/performance_tests" main.swift Stubs.swift \
    ../../Networking/PlaylistParsers.swift \
    ../../Shared/EPGDayDiff.swift \
    ../../Shared/LiveSearchMatcher.swift \
    ../../Shared/MediaServer/TitleMatcher.swift
"$OUT/performance_tests"
