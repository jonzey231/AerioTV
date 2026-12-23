#!/bin/zsh
# Pure-logic tests for how the Live TV guide and the player look: one time
# style (Shared/ClockFormat.swift). Same cases as the Android ClockFormatTest.
# The repo has no unit-test target, so this compiles the shipping source with
# swiftc. Must end with ALL TESTS PASSED.
set -e
cd "$(dirname "$0")"
OUT=$(mktemp -d)
xcrun swiftc -swift-version 6 -O -o "$OUT/guide_look_tests" \
    main.swift \
    ../../Shared/ClockFormat.swift
"$OUT/guide_look_tests"
