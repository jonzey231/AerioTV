#!/bin/zsh
# Unit tests for the Settings pure logic: Recommended Settings rules
# (Shared/DeviceRecommendations.swift) and Settings search
# (Features/Settings/SettingsSearchIndex.swift). The repo has no unit-test
# target, so this compiles the shipping sources directly with swiftc and
# runs them on macOS. DispatcharrRequestGate.swift brings DVRStorageCapRules.
set -e
cd "$(dirname "$0")"
OUT=$(mktemp -d)
xcrun swiftc -swift-version 6 -O -o "$OUT/settings_tests" \
    main.swift \
    ../../Shared/DeviceRecommendations.swift \
    ../../Features/Settings/SettingsSearchIndex.swift \
    ../../Features/Settings/SettingsDestination.swift \
    ../../Networking/DispatcharrRequestGate.swift \
    ../../Networking/DispatcharrRateLimitRetry.swift \
    ../../Networking/RedirectAuthPolicy.swift
"$OUT/settings_tests"
