#!/bin/zsh
# Unit tests for the TMDB art cache capacity rules (Networking/TMDBArtCapacity.swift).
# The repo has no unit-test target, so this compiles the shipping source
# directly with swiftc and runs it on macOS.
set -e
cd "$(dirname "$0")"
OUT=$(mktemp -d)
xcrun swiftc -swift-version 6 -O -o "$OUT/tmdb_art_capacity_tests" \
    main.swift \
    ../../Networking/TMDBArtCapacity.swift
"$OUT/tmdb_art_capacity_tests"
