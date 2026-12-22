---
name: verify
description: How to check a change to this app - which test script covers which file, what needs a Mac and what runs anywhere, how to add a Swift file to the Xcode project, and how to report what was not checked. Use before saying a change is done.
---
# Checking a change

There is no unit test target. `AerioTVUITests` only drives the screen. Rules sit in files that need nothing
from the app, and a script per area compiles those files with `swiftc` and runs them.

## What runs where

| Where | What |
|---|---|
| Any computer with Python | `Scripts/audio-only-ts-check/tscheck.py` (reads TS files you give it) |
| Mac with Xcode | Every `run.sh`, any app build, simulators |
| A real device | HDR, AirPlay, Cast, memory limits, tvOS remote focus, real stream servers |

Run `zsh Scripts/<name>/run.sh`. Read the last lines: most must end with ALL TESTS PASSED.

## Which tests

| Changed | Scripts |
|---|---|
| `Shared/SyncRules.swift` | sync-tests |
| `Shared/Dsync/`, `Shared/Profiles/`, Settings links | dsync-tests, profile-host-tests |
| `Networking/DispatcharrRequestGate.swift`, rate limits | dispatcharr-gate-tests, dsync-tests |
| `Networking/RedirectAuthPolicy.swift`, `Networking/PlayerRelayPolicy.swift` | player-relay-tests, cast-hls-proxy-tests, dispatcharr-gate-tests |
| `Networking/CastHLSProxy/`, `App/TSLAN*`, `App/LiveFMP4Remuxer.swift`, `App/TSHLSPlaylist.swift` | cast-hls-proxy-tests |
| `App/ResumeGatePolicy.swift`, `App/PlaybackFailureCategory.swift`, `App/RewindDiskPolicy.swift` | cast-hls-proxy-tests |
| `App/AirPlayMidPlayHold.swift` | airplay-midplay-tests |
| `App/CastLaunchIntent.swift` | cast-launch-tests |
| `Shared/EPGDayDiff.swift` | epg-diff-tests |
| `Shared/LiveSearchMatcher.swift` | search-tests |
| `Shared/Setup/SetupProtocol.swift` | setup-tests |

To be sure, search the Scripts folder for the file's name: each `run.sh` lists what it compiles. The remuxer
itself, the player tiles, `GuideStore`, `ChannelStore` and the views have no script. For those say so, and
give the steps for a person to try.

A new rule belongs in its own file that imports Foundation only, with a script that compiles it. A new
dependency in such a file breaks its script even when the app builds, so run the script again.

## Adding a Swift file

`Aerio.xcodeproj/project.pbxproj` is the truth. `project.yml` is only information. Files are listed one by
one; a file that is only on disk is not built. Copy how `SyncRules.swift` is listed there:

1. One PBXFileReference, with a new id of 24 hex digits that is nowhere else in the file.
2. One line in the `children` of the group for its folder.
3. One PBXBuildFile for each app target, so two, with two more ids.
4. Each of those in the Sources phase of its own target: Aerio_iOS and Aerio_tvOS.

Check with a search for the file's name: six lines for a file in both targets. The path in the file reference
is relative to the group. Code for one system still needs `#if os(iOS)` or `#if os(tvOS)` when the file is in
both targets. Build both: a change that builds for iPhone can fail for Apple TV.

## Saying what was checked

- No Mac means nothing was compiled. Say that; never write that it builds or that tests pass.
- Name the scripts you ran and their last line. Name those you could not run.
- Reading code is not proof. Call a cause "likely" until a test, a log or a device shows it.
- For a claim about speed or memory give before and after from the same device, or say it was not measured.
- The simulator does not show Apple TV memory limits, HDR output or how a receiver behaves.
