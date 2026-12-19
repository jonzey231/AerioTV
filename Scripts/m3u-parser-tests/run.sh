#!/bin/bash
# Equivalence + timing for the M3U #EXTINF attribute scanner (Networking/PlaylistParsers.swift).
# No unit-test target exists, so this extracts the shipping `M3UAttributeScanner` block between its
# BEGIN/END markers, compiles it with main.swift and runs it. main.swift holds the ORIGINAL
# NSRegularExpression implementation as the reference and checks the scanner returns identical
# dictionaries on edge cases and a large randomized corpus.
#   ./run.sh            correctness (fast)
#   ./run.sh --bench    also times old vs new at 5k and 292k rows
# Works on macOS (xcrun swiftc) and Linux (swiftc on PATH, or SWIFTC=/path/to/swiftc).
set -e
cd "$(dirname "$0")"
OUT=$(mktemp -d)
{ echo "import Foundation"; awk '/^\/\/ BEGIN M3UAttributeScanner/{f=1} f{print} /^\/\/ END M3UAttributeScanner/{f=0}' ../../Networking/PlaylistParsers.swift; } > "$OUT/Scanner.swift"
grep -q "enum M3UAttributeScanner" "$OUT/Scanner.swift" || { echo "scanner block not found"; exit 1; }
# An array, so the command splits the same under bash and zsh (CI runs `zsh run.sh`).
if [ -n "$SWIFTC" ]; then CC=("$SWIFTC"); elif command -v xcrun >/dev/null; then CC=(xcrun swiftc); else CC=(swiftc); fi
"${CC[@]}" -swift-version 6 -O -o "$OUT/m3u_tests" main.swift "$OUT/Scanner.swift"
"$OUT/m3u_tests" "$@"
