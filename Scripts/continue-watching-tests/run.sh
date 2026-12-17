#!/bin/zsh
# Unit tests for the Top Shelf row selection (Models/ContinueWatching.swift).
# The repo has no unit-test target, so this compiles the shipping source
# directly with swiftc and runs it on macOS.
set -e
cd "$(dirname "$0")"
OUT=$(mktemp -d)
xcrun swiftc -swift-version 6 -O -o "$OUT/continue_watching_tests" \
    main.swift \
    ../../Models/ContinueWatching.swift
"$OUT/continue_watching_tests"
