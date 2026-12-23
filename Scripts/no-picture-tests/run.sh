#!/bin/zsh
# Unit tests for NoPictureLadder (App/NoPictureLadder.swift): what a live
# tile does when a stream has sound and no picture. The repo has no
# unit-test target, so this compiles the shipping source with swiftc. Must
# end with ALL TESTS PASSED.
set -e
cd "$(dirname "$0")"
OUT=$(mktemp -d)
xcrun swiftc -swift-version 6 -O -o "$OUT/no_picture_tests" \
    main.swift \
    ../../App/NoPictureLadder.swift
"$OUT/no_picture_tests"
