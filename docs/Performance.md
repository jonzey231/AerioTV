# Performance

AerioTV must feel instant on an older Apple TV, and it must not get slower over time. The checks below
catch what a test can count or compare; the rest is for the reviewer.

Read this before changing anything on a path people wait on: app start, opening a tab or a screen,
scrolling a grid or the guide, opening a title, pressing Play, a playlist or library refresh.

## 1. The layers

| Layer | What it catches | Where | Same on any machine |
|---|---|---|---|
| Request limits | More server requests for the same action | `Scripts/media-server-tests/run.sh` | Yes |
| Growth checks | Work that grows faster than the data | `Scripts/performance-tests/run.sh` | Yes, within its limit |
| Guidance check | Docs, rules, skills or agents that no longer match the code | `Scripts/guidance-tests/run.sh` | Yes |
| Instruments | Start-up, frames, memory | By hand | No |

The app has no unit-test target, so these scripts compile the shipping sources on a Mac. Nothing runs
them when the app is built: run them before a pull request.

Prefer an exact count over a timing whenever a count can express the rule: it gives the same answer
everywhere.

## 2. Request limits

A limit is an exact number of requests, counted by a fake network under the real client.

| Path | Requests |
|---|---:|
| Library refresh, any one server | 1, and 1 for each 200 titles in a library |
| The same refresh with nothing changed | the same, and nothing is redrawn or written |
| Library refresh, three servers | each costs what it costs alone |
| Continue Watching, Plex | 1 |
| Continue Watching, Emby or Jellyfin | 2 |

Plex and all three together are in `Scripts/media-server-tests/PerformanceBudgetTests.swift`; Emby and
Jellyfin alone are in `EmbyTests.swift` and `JellyfinTests.swift` beside it. Live TV loading has no
request limit yet: its code cannot be compiled apart from the app.

Rules every feature keeps:

- Nothing is asked before sign-in or setup.
- A screen opened twice reads what the first open already has.
- Work grows with the data in pages, never per row.
- An unchanged refresh writes nothing.

When a limit must change, change the number in the same pull request and say why.

## 3. Growth checks

`Scripts/performance-tests/main.swift` times a job on a list, then on one four times as long, a moment
apart on the same machine. Four times the data takes about four times as long, or a little more once it
no longer fits the processor's cache; a loop inside a loop takes sixteen. More than eight fails, so no
stored times are needed and a slow machine changes nothing. A near miss is timed again, and a job too
quick to measure fails instead of passing.

It covers reading an M3U (from text and from a file) and an XMLTV guide, comparing a day of the guide,
indexing and searching Live TV, and matching server titles to the playlist.

What it cannot see: code that is slower by the same amount for every item. For that, compare the
printed times of two builds on one quiet Mac.

## 4. When you add or change a path people wait on

1. Add or extend its limit.
2. If it works through a long list, add a growth case.
3. Break the code on purpose once, to see the test fail.
4. Run the performance-reviewer agent, and put before and after numbers in the pull request.
