#!/bin/zsh
# Pure-logic tests for the Dispatcharr filler rules (Shared/StandardFiller.swift).
set -e
cd "$(dirname "$0")"
OUT=$(mktemp -d)
xcrun swiftc -swift-version 6 -O -o "$OUT/filler_tests" main.swift ../../Shared/StandardFiller.swift
"$OUT/filler_tests"
