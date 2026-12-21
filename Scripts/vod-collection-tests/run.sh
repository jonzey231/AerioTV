#!/bin/zsh
# Unit tests for the saved holiday collections (Shared/VODCatalogStore.swift) on a real SQLite
# file: used again at the next launch, never for a database file made anew. The repo has no
# unit-test target, so this compiles the shipping sources with swiftc and runs them on macOS.
# ../vod-catalog-tests/Stubs.swift stands in for the app types they use.
# (N): a file only some branches have is left out where it is missing.
set -e
cd "$(dirname "$0")"
OUT=$(mktemp -d)
xcrun swiftc -swift-version 6 -O -o "$OUT/vod_collection_tests" \
    main.swift \
    ../vod-catalog-tests/Stubs.swift \
    ../../Shared/VODCatalogStore.swift \
    ../../Models/VODCatalogModels.swift \
    ../../Models/SeasonalCollection.swift \
    ../../Shared/MediaServer/SweepLaneMark.swift \
    ../../Shared/MediaServer/CollectionSpeed.swift \
    ../../Shared/MediaServer/ServerModels.swift \
    ../../Shared/MediaServer/PlaybackQuality.swift \
    ../../Shared/MediaServer/MediaServerSession.swift \
    ../../Shared/MediaServer/ServerRef.swift(N)
"$OUT/vod_collection_tests"
