---
paths:
  - "Features/LiveTV/**"
  - "Features/Home/HomeView.swift"
  - "Networking/PlaylistParsers.swift"
  - "Shared/EPG*.swift"
  - "Shared/AppSettleGate.swift"
---
# Live TV guide and channels

- `ChannelDisplayItem` `id` is not unique across playlists (Xtream ids are "1", "2"), and for M3U it is a hash
  of the stream URL, so a changed URL is a new channel. Store it with the server id. Do not change how
  `stableChannelID(forStreamURL:)` works: saved and synced favorites hold its results. `rowKey` is for rows.
- Channels can share a tvg-id, a number, or a group name. Map a key to a list, and never build a Dictionary
  with unique keys from server data.
- The guide and the List view compare ids in lower case. `channelMatchKeys`, the merge code and `fetchM3U`
  must accept the same keys; `EPGCache` keys for M3U are made only by `m3uKey`.
- `mergeProgramInto` rebuilds a programme field by field. A new field of `GuideProgram` must be merged there
  and in `needsUpdate`, or a duplicate loses it: artwork was lost this way.
- All bulk changes to `GuideStore` programmes go through `commitPrograms`. It refuses an empty result over a
  full guide and results for another server. Build off the main thread, then publish as seldom as possible:
  one whole-map publish of 90,000 programmes held an Apple TV for about 3 seconds.
- Memory holds only a window of days. "Not in memory" is not "no programme": use `ensureResidentRange`.
- The programme store and `EPGGridCoverage` must be cleared together, or days are marked read but are empty.
  Writes to the store go through `EPGCacheWriteGate`: two writers once made duplicate rows.
- Playlists and XMLTV are read as streams from a file. `M3UParser.parse(content:)` holds the whole text: for
  small text only. A 538 MB playlist exists, and holding one in memory gets the app killed.
- Focus on tvOS: keep per-move values in `GuideFocusScratch`, not in State. Each State write redraws the grid.
- Background refresh waits for `AppSettleGate`, and holds while a channel is starting.
