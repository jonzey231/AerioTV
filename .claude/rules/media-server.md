---
paths:
  - "Shared/MediaServer/**"
  - "Networking/MediaServer/**"
  - "Features/MediaServer/**"
  - "Features/VOD/**"
  - "Features/Onboarding/MediaServerSetupStepView.swift"
  - "Shared/Dsync/**"
  - "Shared/SyncManager.swift"
  - "Shared/VODCatalogStore.swift"
  - "Models/VODModels.swift"
  - "App/DebugLogger.swift"
  - "Scripts/media-server-tests/**"
---
# Media servers (Plex, Emby, Jellyfin, Seerr)

`docs/MediaServers.md` explains how this works. Read the section you need before changing it, and
start any change with the media-server-change skill. `Networking/MediaServerAPIs.swift` is another,
older feature: do not copy from it.

- Screens, library, watch and playback talk to a server only through `MediaServerSession`, taken from
  `MediaServerManager`. What is special to a server stays in its own client, parser and session files.
- A title can be on several servers and in the playlist at once. Never assume one server or one copy.
  A key always keeps its server (`ServerRef`). Do not add to the single-server assumptions in
  `docs/MediaServers.md` section 3.
- Stored keys are forever: UserDefaults and Keychain names, `ServerRef` forms, "plexlib:", "plex:",
  "ms-thumb:". A new form still reads every old one, with a test.
- Nil means "no answer", an empty list means "has none". No answer never clears what is shown.
  A failed screen says so and offers Retry.
- After every `await`, check the profile and server are still the same (`scope`, `serverTurns`,
  `profileSwitches`). New in-memory account data is cleared in `rescope()`. Another profile's data
  must never show, and never be reported to this one's account.
- Code that ends or replaces a sign-in calls `accountEnds(_:)` first, so an unsent watch update never
  goes to the next person on that server.
- An unreadable Keychain is not a sign-out. Never delete because a secret could not be read.
- Watching either copy moves both, and every play button of a show names one episode: pass the
  playlist's next episode to `PlexNextEpisode.pick(_:playlist:)`. Never write a progress row under a
  server's id. Every way a play ends must end its session and conversion.
- One title should look the same wherever it opens. Playlist and server-only titles both use
  `VODDetailView` (server ones through `ServerTitleItems` / `ServerTitlePage`, docs section 5a). Do
  not add another title page, and change shared parts in `Features/MediaServer/TitleDetailHeader.swift`.
- Secrets go in headers only, never in an address, a stored key, a log or a message. New calls go
  through `MediaTransport`. A new secret shape goes into `DebugLogger.sanitize(_:)` in the same change.
- Old apps must keep working. New shared data is a new part or field that they skip, never a changed
  meaning. A change from another device keeps its own time. Sync code reads the watchlist and hidden
  titles only through `ServerOnlyMarks`.
- Anything about requests is behind `mayRequest`. A child's profile sees none of it.
- Nothing runs before a sign-in, and background reads wait while something plays
  (`mayWorkInBackground`).
- No request or library search per card or row. Badges use `plexCopyIndex(isMovie:)`; catalog reads
  for many titles are one batched query. Servers are asked side by side.
- Decisions go in a file that imports Foundation only, listed in `Scripts/media-server-tests/run.sh`,
  with a test. Every server answer in a test has the real API's shape. Do not invent fields.
- `title-match-cases.json` and `sync-cases.json` change in the Android and Roku repos too, and so do
  words people see.
- A visible change needs a mockup and the maintainer's yes first.
- No Mac means nothing was compiled. Say that; never write that it builds or that tests pass.
