---
name: media-server-mocks
description: How the media server tests work in this repo - the swiftc runner, the fake network and fake server, fixtures, the coverage gate and the cases files shared with Android and Roku - and how to add to them. Use when writing or changing a test for Plex, Emby, Jellyfin, Seerr, matching, watch state or setup sync, when adding a source file to Shared/MediaServer or Networking/MediaServer, or when the media server test run or its coverage gate fails.
---
# Media server tests

No test needs a real server, account or network. There is no Xcode test target:
`Scripts/media-server-tests/run.sh` compiles the app's own files together with the tests and runs the result. It needs
a Mac with Xcode, your own or a CI one. On another machine you can write tests but not run them. Say so.

## What is there

| File in Scripts/media-server-tests | For |
|---|---|
| `Harness.swift` | `check`, `eq`, `FakeTransport`, `Counter`, `fixtureText(_:)`, `res200(_:)`, `res(_:_:)`, `pathOf(_:)`, `queryOf(_:_:)`, `bodyObject(_:)` |
| `main.swift` | The first tests, then a call to each other file's test function |
| `PlexClientTests.swift`, `SeerrClientTests.swift`, `EmbyTests.swift`, `JellyfinTests.swift` | Each request and answer |
| `EmbySignInTests.swift`, `JellyfinSignInTests.swift` | Sign-in step by step |
| `ParserTests.swift` | Broken and odd bodies |
| `MultiServerTests.swift` | `FakeServer`, `aMovie`, `aShow`, `anEpisode`, joining several servers |
| `ServerMixTests.swift` | Every mix of a playlist and the server kinds |
| `ServerWatchTests.swift`, `WatchEverywhereTests.swift` | Reports in order, held reports, one place in a title |
| `SyncTests.swift`, `EmbyShareTests.swift`, `SharedFixtureTests.swift` | Setup merge, sign-in parts, shared cases |
| `TransportTests.swift` | The real transport against a local server: redirects, cookies, timeouts |
| `LogicTests.swift`, `ReviewFixTests.swift`, `SessionTests.swift` | Rules, past bugs, the Plex session |

## Two fakes

**`FakeTransport`** stands in for the network. Give it a closure that answers each request, then look at
`requests`: method, address, headers, body. Use it for a client.

```swift
let net = FakeTransport { r in
    pathOf(r.url) == "/System/Info/Public" ? res200(fixtureText("jellyfin/system-info-public.json")) : res(404)
}
let client = JellyfinClient(transport: net, deviceId: "device-1", version: "1.0")
```

Look at a test in the same file for the client's exact parameters. Check that the token is in a header and
not in the address, and return nil from the closure for "no answer".

**`FakeServer`** stands in for a whole signed-in server. It keeps a log of `calls`, and
`setSilent(_:)` turns it off. Wrap it in a `TaggedSession`. Use it for the library, watching and several servers. Counting
its calls is how "no more requests than needed" is held.

For time, pass a clock or a date in; do not sleep. For something that must happen in a certain
order, let the fake wait until the test releases it, as `ServerWatchTests.swift` does. A watchdog ends a
run that hangs.

## Add a test

1. Put it in the file for that part, inside its test function, named for what it holds. For a bug,
   write the case so that it fails without the fix.
2. A new test file: add it to `TESTS` in `run.sh`, and call its function from `main.swift`.
3. A new source file in either media server folder: add it to `SOURCES`. It must import Foundation
   only (Combine too, as `ServerSignInModel` does). One that cannot goes in `NOT_BUILT` in `coverage_gate.py` with the
   reason, and its decisions go in a file that is measured.
4. The app code is compiled as Swift 6: `Sendable` and actor errors stop the run.

## Fixtures

- One real answer per file, in `fixtures/emby`, `fixtures/jellyfin`, or the top folder for Plex and
  the request server. Cut long parts the app never reads; keep names, nesting and types.
- Replace every id, name, address and token with made-up ones, such as "token-secret" and
  192.168.1.20. Search the file for the real ones before you save it.
- Do not add a field because the code would like it. If it was not seen from a real server, the
  folder's README says so under "Not yet confirmed".
- The READMEs mention live checks against real servers. Those are in the Android repo, not here.

## Shared cases

`Scripts/media-server-tests/fixtures/title-match-cases.json` and
`Scripts/media-server-tests/fixtures/sync-cases.json` are the same in the three apps.

- Add a case there when a rule must be the same everywhere. Copy the file to the Android and Roku repos in
  their own pull requests, and say so in yours.
- `SharedFixtureTests.swift` runs title cases through three matching paths. When one path cannot agree, list the
  case in `knownTitleDifferences` with the reason. A listed case that starts to agree fails the run.
- Never change an expected result only to make this app pass.

## When the run fails

| Message | Do |
|---|---|
| "in neither the test build nor the list" | Add the new file to `SOURCES`, or to `NOT_BUILT` with a reason |
| "below the bar" | Test the lines it lists. Do not lower `MIN_COVERAGE` |
| Server-only mark guard | A sync function reads the watchlist or hidden titles directly. Go through `ServerOnlyMarks` |
| "now agrees" | Take the case off the known differences |
| "did not finish within" | A test waits for something that never comes |

The guard runs without a Mac:

```
python Scripts/media-server-tests/server_marks_guard.py .
```
