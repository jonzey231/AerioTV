#!/bin/zsh
# Unit tests for what a movie does when it freezes on a part the server will
# not send (Shared/VodDeadSpot.swift). The repo has no unit-test target, so
# this compiles the shipping source with swiftc and runs on macOS. Must end
# with ALL TESTS PASSED.
set -e
cd "$(dirname "$0")"
OUT=$(mktemp -d)
xcrun swiftc -swift-version 6 -O -o "$OUT/vod_dead_spot_tests" \
    main.swift \
    ../../Shared/VodDeadSpot.swift
"$OUT/vod_dead_spot_tests"
