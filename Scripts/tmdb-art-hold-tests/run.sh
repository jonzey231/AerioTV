#!/bin/zsh
# Unit tests for the TMDB art pass playback hold (Networking/TMDBArtPlaybackHold.swift).
# The repo has no unit-test target, so this compiles the shipping source
# directly with swiftc and runs it on macOS.
set -e
cd "$(dirname "$0")"
OUT=$(mktemp -d)
xcrun swiftc -swift-version 6 -O -o "$OUT/tmdb_art_hold_tests" \
    main.swift \
    ../../Networking/TMDBArtPlaybackHold.swift
"$OUT/tmdb_art_hold_tests"
