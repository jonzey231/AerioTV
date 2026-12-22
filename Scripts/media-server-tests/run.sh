#!/bin/zsh
# Unit tests for the media server code (Shared/MediaServer, Networking/MediaServer): the cases
# ported from the Android app, the title and sync fixtures shared with Android and Roku
# (fixtures/), every Plex, Emby, Jellyfin and Seerr call over a fake network, the real transport against a local
# server, and parser robustness. The repo has no unit-test target, so this compiles the shipping
# sources directly with swiftc and runs them on macOS: once optimized, as the app ships, then
# instrumented for the coverage gate (coverage_gate.py; MIN_COVERAGE overrides the bar).
set -e
cd "$(dirname "$0")"
OUT=$(mktemp -d)
SRC=../../Shared/MediaServer
NET=../../Networking/MediaServer

SOURCES=(
    "$SRC/ServerModels.swift"
    "$SRC/PlaybackQuality.swift"
    "$SRC/MediaDiscovery.swift"
    "$SRC/PlexModels.swift"
    "$SRC/PlexParser.swift"
    "$SRC/PlexPlaybackRules.swift"
    "$SRC/PlexMediaSession.swift"
    "$SRC/MediaServerSession.swift"
    "$SRC/ServerRef.swift"
    "$SRC/UserServer.swift"
    "$SRC/MediaBrowserParser.swift"
    "$SRC/EmbyModels.swift"
    "$SRC/EmbyParser.swift"
    "$SRC/ServerSignInModel.swift"
    "$SRC/EmbySignInModel.swift"
    "$SRC/JellyfinModels.swift"
    "$SRC/JellyfinParser.swift"
    "$SRC/JellyfinSignInModel.swift"
    "$SRC/SeerrConnector.swift"
    "$SRC/ServerWatchlist.swift"
    "$SRC/MultiServerLibrary.swift"
    "$SRC/ServerWatch.swift"
    "$SRC/SeerrModels.swift"
    "$SRC/SeerrParser.swift"
    "$SRC/SeerrAddress.swift"
    "$SRC/MediaSetupStep.swift"
    "$SRC/CollectionSpeed.swift"
    "$SRC/SweepLaneMark.swift"
    "$SRC/BrowseArt.swift"
    "$SRC/MediaState.swift"
    "$SRC/ServerShowSource.swift"
    "$SRC/MediaCopyText.swift"
    "$SRC/RequestRules.swift"
    "$SRC/MediaGates.swift"
    "$SRC/TitleMatcher.swift"
    "$SRC/TitleNames.swift"
    "$SRC/SharedSetup.swift"
    "$SRC/MediaSyncWire.swift"
    "$SRC/MediaServerConfig.swift"
    "$SRC/MediaSharedStore.swift"
    "$NET/MediaTransport.swift"
    "$NET/PlexClient.swift"
    "$NET/SeerrClient.swift"
    "$NET/EmbyClient.swift"
    "$NET/JellyfinClient.swift"
    ../../Models/SeasonalCollection.swift
    ../../Shared/Dsync/DsyncJSON.swift
)
TESTS=(
    main.swift
    Harness.swift
    PlexClientTests.swift
    SeerrClientTests.swift
    SessionTests.swift
    MultiServerTests.swift
    EmbyShareTests.swift
    EmbyTests.swift
    EmbySignInTests.swift
    JellyfinTests.swift
    JellyfinSignInTests.swift
    ServerMixTests.swift
    PerformanceBudgetTests.swift
    ServerWatchTests.swift
    TransportTests.swift
    ParserTests.swift
    SharedFixtureTests.swift
    SyncTests.swift
    LogicTests.swift
    ReviewFixTests.swift
    WatchEverywhereTests.swift
    ServerShowSourceTests.swift
)

# Titles only the media server has never reach a sync row: every sync path takes ServerOnlyMarks.
python3 server_marks_guard.py

echo "Media server tests (optimized build)"
xcrun swiftc -swift-version 6 -O -o "$OUT/media_server_tests" "${TESTS[@]}" "${SOURCES[@]}"
"$OUT/media_server_tests"

echo "Media server tests (coverage build)"
xcrun swiftc -swift-version 6 -Onone -profile-generate -profile-coverage-mapping \
    -o "$OUT/media_server_cov" "${TESTS[@]}" "${SOURCES[@]}"
if ! LLVM_PROFILE_FILE="$OUT/cov.profraw" "$OUT/media_server_cov" > "$OUT/cov-run.log"; then
    cat "$OUT/cov-run.log"
    exit 1
fi
tail -1 "$OUT/cov-run.log"
xcrun llvm-profdata merge -sparse "$OUT/cov.profraw" -o "$OUT/cov.profdata"
python3 coverage_gate.py "$OUT/media_server_cov" "$OUT/cov.profdata" "${MIN_COVERAGE:-98.5}" "${SOURCES[@]}"
