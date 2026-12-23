#!/bin/zsh
# Pure-logic tests for what a person reads when a playlist fails to load,
# refresh or test (Shared/PlaylistErrorCopy.swift): a fixed sentence by kind
# of failure, never the error's own text. Same cases as the Android
# PlaylistErrorCopyTest. Must end with ALL TESTS PASSED.
set -e
cd "$(dirname "$0")"
OUT=$(mktemp -d)
xcrun swiftc -swift-version 6 -O -o "$OUT/playlist_error_tests" \
    main.swift \
    ../../Shared/PlaylistErrorCopy.swift
"$OUT/playlist_error_tests"
