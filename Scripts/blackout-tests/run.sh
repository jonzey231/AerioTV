#!/bin/zsh
# Unit tests for the blackout check's pure rules (Shared/BlackoutLogic.swift):
# the still-picture and notice-text judge, the feed walk, the marks and the
# single-feed URL. The repo has no unit-test target, so this compiles the
# shipping source with swiftc and runs on macOS. Must end with ALL TESTS PASSED.
set -e
cd "$(dirname "$0")"
OUT=$(mktemp -d)
xcrun swiftc -swift-version 6 -O -o "$OUT/blackout_tests" \
    main.swift \
    ../../Shared/BlackoutLogic.swift
"$OUT/blackout_tests"
