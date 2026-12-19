#!/bin/zsh
# Unit tests for the XMLTV timestamp fast path (Shared/XMLTVDateFastPath.swift):
# pins it to the DateFormatter code it sits in front of (PlaylistParsers
# parseXMLTVDate) on fixed, swept and random inputs. The repo has no unit-test
# target, so this compiles the shipping source with swiftc and runs on macOS.
# Must end with ALL TESTS PASSED.
set -e
cd "$(dirname "$0")"
OUT=$(mktemp -d)
xcrun swiftc -swift-version 6 -O -o "$OUT/xmltv_date_tests" \
    main.swift \
    ../../Shared/XMLTVDateFastPath.swift
"$OUT/xmltv_date_tests"
