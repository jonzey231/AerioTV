#!/bin/zsh
# Unit tests for the launch guide's batch plan and load queue
# (Shared/GuideLaunchBatches.swift).
# The repo has no unit-test target, so this compiles the shipping source with swiftc
# and runs on macOS. Must end with ALL TESTS PASSED.
set -e
cd "$(dirname "$0")"
OUT=$(mktemp -d)
xcrun swiftc -swift-version 6 -O -o "$OUT/guide_batch_tests" \
    main.swift \
    ../../Shared/GuideLaunchBatches.swift
"$OUT/guide_batch_tests"
