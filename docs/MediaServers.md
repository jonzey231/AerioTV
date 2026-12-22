# Media servers

How the app works with a person's own servers: a media server that holds their library (Plex, Emby,
Jellyfin) and a request server (Overseerr, Jellyseerr or Seerr) that adds titles to it. This is the
reference for anyone, person or coding agent, who changes this code. Read the section you need.

Two things hold everywhere:

- It costs nothing until someone signs in. With nothing connected there is no network call, no
  background task and no extra row, badge or tab, and the app looks as it did before this feature.
- Any mix must work: a playlist or none, with no server, one, or several at once.

This is not the older Live TV support for the same brands. `Networking/MediaServerAPIs.swift`
(`EmbyAPI`, `JellyfinAPI`, `PlexAPI`) reads live channels from such servers added as a playlist and
puts keys in addresses. Do not copy from it, extend it for this feature, or share types with it.

The Android app has the same feature and most rules here were ported from it. Comments that name a
Kotlin file mean that repo.

## 1. Map

| Where | What |
|---|---|
| `Shared/MediaServer/MediaServerManager.swift` | The owner of all state: sign-ins, sessions, library, requests, sync in and out. About 2,000 lines |
| `Shared/MediaServer/MediaServerSession.swift` | The contract every server type implements |
| `Shared/MediaServer/ServerRef.swift` | `ServerKind`, global keys (`ServerRef`), names (`ServerNaming`), `TaggedSession` |
| `Shared/MediaServer/UserServer.swift` | What Emby and Jellyfin share: addresses, play sessions, sign-in contract |
| `Shared/MediaServer/MultiServerLibrary.swift` | Joining several servers' libraries, reading them side by side, Continue Watching |
| `Shared/MediaServer/ServerWatch.swift` | Telling every server what is watched, in order, and holding what one did not take |
| `Shared/MediaServer/MediaPlaylistWatch.swift` | Pairing a playlist title with its server copy, both directions |
| `Shared/MediaServer/MediaState.swift` | Pure rules: watched, hidden, held reports, badges, title page words, `ServerOnlyMarks` |
| `Shared/MediaServer/ServerShowSource.swift` | Pure rules for a server-only title on the full page: its id, seasons, marks, resume |
| `Shared/MediaServer/PlexPlaybackRules.swift` | Next episode, playlist copy place, playback error rules |
| `Shared/MediaServer/TitleMatcher.swift`, `Shared/MediaServer/TitleNames.swift` | Matching by TMDB id, then name and year |
| `Shared/MediaServer/MediaServerConfig.swift` | Stored setup, `MediaScope`, `MediaServerSecretKey` |
| `Shared/MediaServer/SharedSetup.swift`, `Shared/MediaServer/MediaSharedStore.swift` | The document devices share, and its merge |
| `Shared/MediaServer/RequestRules.swift`, `Shared/MediaServer/MediaGates.swift` | Request states, who may request, when polling stops |
| `Networking/MediaServer/` | `PlexClient`, `EmbyClient`, `JellyfinClient`, `SeerrClient` over one `MediaTransport` |
| `Features/MediaServer/` | Settings, sign-in, For You, Browse, the request page, the player |
| `Features/MediaServer/ServerTitlePage.swift` | Opens a server title on `VODDetailView` (`ServerTitleItems`, `ServerTitlePage`) |
| `Features/Onboarding/MediaServerSetupStepView.swift` | The optional setup step |
| `Features/VOD/MoviesView.swift`, `Features/VOD/VODDetailView.swift` | The grid and the one title page, for playlist and server titles |
| `Scripts/media-server-tests/` | Tests, fixtures, coverage gate, sync guard |

Search these rather than reading them whole: `Features/VOD/MoviesView.swift` (about 5,900 lines),
`Features/VOD/VODDetailView.swift` (3,400), `Shared/MediaServer/MediaServerManager.swift` (2,000),
`Shared/Dsync/DispatcharrSyncManager.swift` (2,300), `Shared/Dsync/DsyncSchema.swift` (1,300),
`Shared/Dsync/CloudSnapshotSync.swift` (1,300), `Shared/VODCatalogStore.swift` (1,300),
`Models/VODModels.swift` (2,100), `Shared/SyncManager.swift` (2,600), `docs/DispatcharrSyncSchema.md` (1,500).

**Names that mislead.** Plex came first, so `plexMovies`, `plexShows`, `plexItem`, `plexCopy`,
`plexPoster`, `PlexPlayerView` and `PlexCards` serve every server. In new code use
`ServerKind`, `ServerItem` and `ServerRef`.

**Where rules live.** There is no unit test target. The tests compile files that import Foundation
only, so a decision goes in such a file and the manager or view calls it. Code written inside
`MediaServerManager`, `MediaPlaylistWatch` or a view is not tested.

## 2. The contract a server type implements

`MediaServerSession` is one signed-in connection. The library, watch, playback and screen code knows
no server beyond it.

- A reading call returns nil for "no answer" and an empty list for "answered, has none". Never turn
  one into the other: nil keeps what is shown, empty clears it.
- Parsers never crash or throw. A body that cannot be read is nil, and a single bad row is skipped.
- `ServerItem` times: `viewOffsetMs` and `durationMs` are milliseconds, `lastViewedAt` and `addedAt`
  are Unix seconds.
- `timeline` takes the state "playing", "paused" or "stopped". "stopped" keeps the position.
- `playbackURL` and `transcodeURL` never carry the account's token. It goes in `playbackHeaders`, which the player
  sends with every request it makes for the title.
- `fixFor` says what to do when a title will not play: convert it (`ServerFix.useTranscode`), or
  explain (`ServerFix.explain`). Nil means the usual message.
- `favorites` and `setFavorite` have defaults for a server without them. Plex keeps its watchlist
  on the account at plex.tv instead.

Emby and Jellyfin also conform to `PlaySessionServer`, whose `timeline` opens a play session, reports
progress in it and closes it. The app asks for a new session object per call, so `ServerPlays`, held
by the manager per kind, remembers which title has which play session and whether it is being
converted. A stop with no start (one held while the server was away) opens a session first.

Get a session from the manager, never build one: `session(for:)` reaches the server first when
needed, `currentSession(for:)` answers only when it is already reached. Both give a `TaggedSession`,
which turns global keys into the server's own and back.

## 3. Ids and keys

Keys are stored on devices and in sync. They are permanent: a new form must still read every old one,
with a test.

| Key | Form |
|---|---|
| A title | `ServerRef.global(tag:_:)`: Plex keeps its bare rating key ("123"); others are "emby-serverid:123" |
| A server's tag | `ServerKind.tag(_:)`: "plex", or the kind's id and the server's id in lower case |
| Poster reference | `ServerRef.globalThumb(tag:_:)`: bare for Plex, else "ms-thumb:tag:path" |
| Hidden from Continue Watching | `ContinueHide.movieKey(_:)` "m:key", `ContinueHide.showKey(_:)` "s:key" |
| A request | `requestKey(tmdbId:isMovie:)`: "movie:603" or "tv:1396" |
| Grid tile of a server-only title | "plexlib:" and the global key (`PlexCards`) |
| Continue Watching stand-in | "plex:" and the entry's id |

Stand-ins for titles only a server has also carry `ServerOnlyMarks.standInServerID` as their playlist
id. `ServerKind.id` is a stored name too: it is part of tags, Keychain keys, config fields and sync parts.

UserDefaults keys all start with "mediaServer." and end in a version: config, hidden, pending, board,
onserver and requestNames belong to a sign-in and take the profile suffix (section 5); clientId,
perProfile, shared and unapplied belong to the device. Keychain names come only from
`MediaServerSecretKey`.

### Several servers

- One title on several servers is one entry. `MultiServerLibrary` joins by TMDB id only; a title
  without one is never joined with another server's.
- `library.copies(of:isMovie:)` gives a title's copy on each server, in the order servers are
  offered (by label). Every one gets its own play button, naming its server.
- A partial read never replaces an earlier full one, and one server's failure changes only its own
  titles (`ServerRows`, `MultiServerLibrary.take`). A first read that broke off before any title is no
  answer, not an empty library.
- Servers are asked side by side through `ServerLibraryReader.each`. Never loop over them in turn.
- One of each kind at a time: signing in to a second Emby server replaces the first.

### Known single-server assumptions

Do not add to these.

- The config has separate Plex fields, and `ServerAccount` fields for the other kinds.
- `plexItem(tmdbId:isMovie:)` and `plexCopy` return one copy (the first server's in label order); ask
  `copies(of:)` for the rest.
- The request server is one, signed in to with one kind of account, and says "available" for its own
  media server only.
- `MediaPlaylistWatch` pairs a playlist title with one copy. `ServerWatch` finds the others when it reports.

## 3a. A server that is off, and an account that changes

- `reach(_:)` asks who is at an address (id at System/Info/Public) before the token is sent there.
  Callers share one question, and `AwayMemory` leaves a silent server alone for 20 seconds, so a
  screen of posters does not wait out a timeout each. Retry and Reconnect ask at once
  (`retryServer(of:)`, `reconnect(_:)`).
- Plex: `ensureLink()` tries the stored addresses, then asks plex.tv for new ones. One search is
  shared by everyone waiting.
- No answer clears nothing on screen, and a failed screen offers Retry. The library screens name the
  servers that did not answer (`silentServers`, `MediaServerCopy.noAnswer`) above what the others gave, and
  ask those again while they are open (`askSilentServers()`).
- After every `await`, check that the answer still belongs here. In the manager: take
  `let profile = scope` before, and compare after; for one server's answer also compare
  `serverTurns`, which moves when that server is signed out of, replaced, or the profile changes.
  A view compares `profileSwitches` or the item it asked for.
- `rescope()` runs on a profile switch. New in-memory data about an account must be cleared there.
  `MediaPlaylistWatch.accountLeaves()` first files the stops it was waiting with under the old
  account, which gets them when its profile is back.
- A report belongs to the account in use when it was made (`Account` in `ServerWatch`). If the profile changes
  before it is sent, a stop or a mark is held for the old account and "playing" is dropped.
- When a sign-in ends, everything unsent for it is let go, on its way or held, and never reaches the
  next person on the same server. The same person signing in again starts clean too. Every place that
  ends or replaces a sign-in calls `accountEnds(_:)` in the manager before it changes anything. A renewed
  token for the same Emby or Jellyfin user, or a server that is only away, ends nothing. The player of a
  server's title reports as `watchAccount`, taken when it opened. A playlist title still playing is looked
  up again and told to whoever is signed in from then on.
- A locked Keychain reads as no secret. It is not a sign-out: never delete or overwrite because a
  secret could not be read (`applyToAllProfiles`, `SharedSetup.signOutPart`).
- Emby and Jellyfin are not told of a sign-out: other profiles and devices may hold a copy of the
  same token. Signing out also disconnects a request server signed in to with that account.

## 4. Library data

- Server titles live in memory only, read again after launch. The one stored piece is the index of
  request keys to last-watched times ("mediaServer.onserver.v1"), for background checks.
- `reloadLibrary(changed:)` reads 200 titles a page and always finishes, also when the page that asked
  goes away (`ServerLibraryReader.toTheEnd`). `reloadLibraryIfStale()` reads again after a minute and
  never while something plays (`mayWorkInBackground`).
- `libraryLoaded` means at least one server answered, not all of them: `silentServers` holds the rest. Do
  not read it as "nothing is missing". `libraryTurn` moves when what was read changes, and what was found on no server is
  only believed until then (`ServerMisses`).
- The playlist's catalog is on disk: a database, and beside it saved holiday collections that hold its row
  ids (`VODCatalogStore`). On Apple TV both are in Caches, where the system may delete either one alone
  (`AppCacheDirectory`), and a new database gives out the same row ids again. So anything saved with row
  ids carries the identity of its database file, as `catalogStamp` does. The collection tests are
  `Scripts/vod-collection-tests/run.sh`.
- Matching to the playlist: by TMDB id, else by cleaned title and year when exactly one title fits.
  An unclear match stays apart. A wrong pair would move someone's place in another film.
- There are three matching paths: `TitleMatcher` (whole lists), `PlaylistServerLink` (one playlist
  title) and `PlexCopyIndex` (badges on cards). `PlaylistLookup` goes from a server title to the
  playlist's. A change to one needs the same thought for the others; the shared cases run through
  the first three.
- A card's badge uses `plexCopyIndex(isMovie:)`, built once per library. Never search the library
  per card. For a screenful of titles use the batched catalog reads `itemsByTMDBID` and
  `allByNormalizedTitle`.
- Titles only a server has join the playlist's grid (`PlexCards`, `ServerTiles`) only once the
  playlist's own list for the current catalog is on screen. Before that every title looks server-only.
- Libraries a person chose are `libraryKeys`; nil means all, now and later (`LibraryChoice`).

## 5. Profiles and watch state

**Profiles.** By default every profile uses the default profile's sign-in, but only the default
profile reports watching or resumes from the server (`reportsForCurrentProfile`). With "own accounts" on
(`perProfile`), each other profile has its own under keys ending "@prof:" and its token
(`MediaScope.suffix`). Always go through the manager's scoped keys.

**One place in a title.** A title on a server and in the playlist stays at one place. The setting
`playlistWatch` turns this off, per device.

- Playing the playlist copy: `WatchProgressManager.save` keeps the local row and calls
  `MediaPlaylistWatch.saved(_:)`, which reports to the servers every 10 seconds. A save is the only
  signal the player gives, so 15 quiet seconds count as stopped. A title played without its page
  opened first (Continue Watching) is looked up then.
- Playing a server copy: `PlexPlaybackController` reports to the server, and
  `WatchProgressManager.moveAlong` moves the playlist copy's row every 30 seconds and on pause and
  stop. It never writes a row under the server's id. It starts from the playlist's place when that is newer.
- Every other server with the title is told too (`ServerWatch`). A copy of another length is told only
  "watched", never a position. `WatchRules.sameLength` allows two minutes or 5%.
- Watched means 90% (`WatchRules.isWatched`), on both sides.
- One title's reports go out in order, and a late "playing" never follows a "stopped".
- A stop or mark a server did not take is held (`PendingReports`: 500, 30 days) and sent later unless
  the server has seen the title since.
- A whole season goes through `markSeason` in the manager, then `ServerWatch`: each server's episodes are read
  once and only those that differ are sent.

**One episode.** `PlexNextEpisode.pick(_:playlist:)` decides which episode the play buttons of a show
name. The playlist's next episode wins unless a server saw something newer. Pass the playlist's next
episode wherever there is a playlist copy.

**Continue Watching.** `ServerContinue` makes one entry per title across servers; `MoviesView` joins
them with this device's rows, newest first. A server entry replaces a local one only when it is more
than two minutes newer. Removing one hides it on this device until it is watched again.

**Watchlist.** Adding a playlist title puts it on the account's watchlist at plex.tv and makes it a
favorite on each other server that has it (`ServerWatchlist`). Titles on those lists that the
playlist has are taken in, by TMDB id only (`adoptPlexWatchlist`), and leave again only once every
account has answered without them.

## 5a. Title pages

**The rule:** a title looks and works the same wherever it was opened from. As on Android
(`ServerShowSource`), playlist and server titles share one page:

| Page | For | Opened |
|---|---|---|
| `VODDetailView` | Playlist titles, and titles only on a server | Pushed, or a sheet through `ServerTitlePage` |
| `SeerrTitleView` | Titles from the request server that no server and no playlist has | Sheet |

- A server-only title is a stand-in `VODDisplayItem`: id `ms:<global key>`
  (`ServerShowSource.pageID`), server id `ServerOnlyMarks.standInServerID`. Make one with
  `ServerTitleItems.item(_:)`; `ServerShowSource.key(id:serverID:)` reads it back. Grid cards
  (`plexlib:` ids) open the same way.
- On it, seasons, episodes and progress come from the server session (`episodes(of:)`,
  `ServerShowSource.seasons` and `marks`), plays go to that server, and marking watched calls
  `markWatched` only: never `WatchProgressManager`, never sync. Watchlist and hidden use the stand-in
  server id, which sync leaves out. An episode list the server did not answer shows a Retry; a show
  the request server knows offers Request Missing Seasons.
- `ServerTitlePage` shows the playlist's copy when there is one (`PlaylistLookup`), else the server
  stand-in. Sheets (For You, Browse, requests) use it; pushes in `MoviesView` and the "Episodes on"
  button on a playlist title push the stand-in directly. Deep links accept `ms:` ids.
- They share the top part, `Features/MediaServer/TitleDetailHeader.swift` (`DetailHeader`,
  `DetailPlay`, `DetailAction`, `DetailBadgeRow`) and the words (`DetailCopy`). Change those there, once.
- Before opening a page, look for a better one: the playlist's copy, then the server's
  (`plexItem(tmdbId:isMovie:)`), then the request page. `MediaForYouView` and `gridPoster` in
  `MoviesView` show how.
- Do not add another page. A part a server title needs goes into `VODDetailView` behind `serverKey`.

## 6. Sync, sharing and old apps

A household runs different versions on different platforms. An app without this feature must ignore
everything here and keep working. The wire format is `docs/DispatcharrSyncSchema.md` sections 4.14
(setup) and 4.15 (sign-ins).

- Setup is a document of parts (`SharedSetup`), each with the time it changed. The newest of each
  part wins. Unknown parts and fields are kept and sent back.
- Setup parts hold no secrets. The Plex account travels as its own part in a profile's own row; an
  Emby or Jellyfin sign-in as "embyAccount" or "jellyfinAccount" in the separate
  `DsyncKey.mediaServerAccounts` category. The saved copy on the device keeps only digests of the secrets.
  Passwords never travel.
- iCloud: the setup in the key-value store, sign-ins in iCloud Keychain and only with credential sync
  on. The default profile only.
- A change that came from another device keeps that device's time. Inside the manager this is
  `record: false` or `shared: true`. A change made here is stamped by `SharedSetup.stamp(after:now:)`, later than what
  it replaces even with a wrong clock.
- What could not be applied (server off, no sign-in yet) is kept in "mediaServer.unapplied.v1" and
  tried again. Never count it as read.
- Sign-outs travel too, as a removed part, and `SharedSetup.takes` decides whether one is newer.
- `notifyReady`, `playlistWatch` and the request server's home address stay on the device.
- Marks on server-only titles never leave the device. Every function that reads or writes the
  watchlist or hidden titles for sync goes through `ServerOnlyMarks`, and
  `Scripts/media-server-tests/server_marks_guard.py` checks that.

To add shared data: a new part, or a new field in a part, that old apps skip. Never change what an
existing one means, never add to another category, update the schema doc, and add a case to
`Scripts/media-server-tests/fixtures/sync-cases.json`, which the Android and Roku repos hold too.

## 7. Copy, badges and play buttons

- The app's name for "the server" is `ServerNaming.name`: the one set up ("Plex", "Emby",
  "Jellyfin"), or "Media Server" with several. Request wording uses `ServerNaming.requests`.
- A movie button that starts part way says "Resume", on every page (`PlaySourceLabel.resume`).
- A play button names the title's own server: `ServerRef.label(of:)`, "Play from Emby", "Resume S1 E2
  from Plex". With no server set up nothing is named.
- Badges come from `SourceBadge`: "On Plex", "In Playlist", "Plex + Playlist", "Partly on Plex".
  Two functions give a badge its color: `BadgeKind.of(_:)` on posters and the private one in
  `BadgeTone` on title pages. A new badge text goes in both, with a test for the first.
- Request wording: `DetailCopy` on pages, `MSRequestCopy` in rows, `DiscoverBadge` on posters.
  Setup: `MediaSetupCopy`, `ServerSignInCopy`, `EmbyCopy`, `JellyfinCopy`. Settings: `MediaServerCopy`.
- `mayRequest` is the one gate for anything about requests. A child's profile never sees any.
- The same words appear in the Android and Roku apps. Changing one is a change to three.

## 7a. Emby specifics

- The API root is the address plus "/emby" (`EmbyClient.base(_:)`). Headers: X-Emby-Authorization
  and X-Emby-Token.
- Lists leave out fields unless asked: `ProviderIds`, `DateCreated`, `ProductionYear`,
  `UserDataPlayCount`, `UserDataLastPlayedDate`. A missing one shows as no year or a lost watch time.
- Times are ticks, 10,000 to a millisecond.
- Continue Watching is its Resume list joined with Next Up. Intros come from the item's chapters.
- Sign-in: address, then a listed user or a typed name and password; or Emby Connect
  (`EmbyConnect`), a code entered at emby.media/pin. The Connect account is not kept.

## 7b. Jellyfin specifics

- Checked on 10.11 and 12. The API root is the address itself.
- One header only: Authorization with the MediaBrowser scheme. Version 12 refuses Emby's forms.
- Signing in again with the same device id ends the earlier sign-in, so each sign-in uses a new one.
- Quick Connect shows a code to approve in another Jellyfin app. Its secret is never shown or
  logged. After three codes, or when the server has it off, the password is asked for.
- Converting needs mediaSourceId. Every playlist and segment needs the header.
- Next Up is asked to leave out part-watched episodes, which Resume lists. Intros come from media
  segments, which only a server plugin provides.

Neither kind is looked for on the home network: iOS allows such a broadcast only with an entitlement
the app does not have. `Scripts/media-server-tests/fixtures/emby/README.md` and
`Scripts/media-server-tests/fixtures/jellyfin/README.md` say what was checked against real servers.

## 8. Security

- Secrets go in headers, never in an address, a stored key, a log or a message on screen.
- `URLSessionMediaTransport` follows no redirects (one would carry the token elsewhere), keeps no
  cookies or cache, and does not log errors, because they contain the address. New calls use it.
- Posters load outside it, through `msFetchImageData` and `AuthPosterImage`. Take their headers from
  `serverImageHeaders(_:)`, which gives a token only for an address on that server.
- Tokens, and Emby and Jellyfin addresses, are in the Keychain. Plex connection addresses and the
  request server's address are in the config in UserDefaults.
- A password is used once and never stored. A person's address without a scheme becomes https unless
  it is on the home network (`LocalHost`); a request server on plain http away from home is refused.
- A type that holds a secret hides it in `description`.
- `DebugLogger.sanitize(_:)` runs on everything written to the log file. A new secret header, query
  name or JSON field is added there in the same change. It does not know the request server's session
  cookie, so never log that.

## 9. Tests

`Scripts/media-server-tests/run.sh` compiles the real sources with the tests and needs a Mac with
Xcode. It builds twice, once optimized and once for coverage. The media-server-mocks skill explains
how to add to it.

| Runs anywhere with Python | What it holds |
|---|---|
| `Scripts/media-server-tests/server_marks_guard.py` | Server-only marks stay out of sync |
| `Scripts/guidance-tests/check_guidance.py` | This file and the agent guidance name things that exist |

- `Scripts/media-server-tests/coverage_gate.py` wants 98.5% of lines and fails when a file in either
  folder is in neither the build nor its `NOT_BUILT` list. Raise the bar, never lower it.
- `Scripts/media-server-tests/ServerMixTests.swift` runs every mix of a playlist and the server kinds.
- `Scripts/media-server-tests/fixtures/title-match-cases.json` and
  `Scripts/media-server-tests/fixtures/sync-cases.json` are the same files in the Android and Roku repos.
- Not tested: `MediaServerManager`, `MediaPlaylistWatch`, `MediaRequestBackground`, the player and
  every view. Say so in a pull request that changes them.

## Known limits

- A title only on the request server still has its own page, `SeerrTitleView` (section 5a).
- The player for server titles is Apple's `AVPlayer`, not the app's own. It has no subtitle or audio
  settings of this app, and formats Apple cannot play are converted by the server.
- Plex is not told when a converted stream is no longer wanted; it ends one by itself once nothing reads it.
- `MediaPlaylistWatch` keeps its pairs and episode marks when the same profile signs in with another account,
  until the show is opened again.

## Keeping this current

Change this file with the code: a new file in the map, key, stored value, shared part, limit or
server fact. Take a limit off the list when it is fixed. `Scripts/guidance-tests/check_guidance.py`
fails when something named here is gone.
