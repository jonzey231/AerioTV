---
name: media-server-debugging
description: Finds the cause of a media server problem from what a person sees - missing or duplicate titles, wrong titles in a collection, missing posters, the wrong resume episode, watched state not moving, a lost sign-in or another profile's data, setup not reaching another device, playback errors or a conversion that never ends, a wrong Request button, slow or empty rows. Use when given a bug report, log or screenshot about Plex, Emby, Jellyfin or requests, before changing code.
---
# Finding a media server problem

Do not start with a fix. Name the cause and show it, by a failing test or a traced case.

## Ask first

Which servers and how many; is there a playlist, and is the title in it; the default profile or
another, and are own accounts on (`perProfile`); iPhone or Apple TV; does it stay after a restart (then
it is stored) or go away (then it was in memory); is the server's own app right?

## Symptoms

| Seen | Likely cause | Look at |
|---|---|---|
| Titles of one server missing | Another server answered, so the library counts as loaded; a first read that broke off; silent server left alone 20 seconds; libraries not chosen; sign-in unreadable | `silentServers`, `libraryLoaded`, `ServerRows`, `reach(_:)`, `ServerLibraryReader.chosen(_:_:)`, `config` `libraryKeys` |
| All server titles missing from the grid | Playlist catalog not on screen yet, a genre filter is on, or hidden titles are shown | `ServerTiles.wanted(serverConnected:hasViews:catalog:)`, `ServerTiles.join(filtered:listed:catalog:)` |
| Same title twice | No TMDB id on one side; years differ; two titles share name and year (kept apart on purpose) | `TitleMatcher`, `PlaylistNameMatch`, `MultiServerLibrary` |
| Wrong titles in a holiday collection | A saved list of row ids used with another database file or another import | `catalogStamp`, `CollectionCacheKey`, `docs/MediaServers.md` section 4 |
| Badge wrong but page right, or the reverse | Different matching paths; `knownTitleDifferences` lists known ones | `PlexCopyIndex`, `plexCopy` |
| Posters missing | Headers not from the title's server; server not reached yet, so no address; wrong thumb form | `serverImageHeaders(_:)`, `plexPoster`, `ServerRef.thumb(_:)` |
| Wrong episode on Play | The playlist's next episode not passed; "last watched" missing from the answer; milliseconds compared with seconds | `PlexNextEpisode`, `tvSeriesTarget` in `VODDetailView`, the parser's `lastViewedAt` |
| Resumes at the wrong place | Copies of different length; the older side won | `WatchRules.sameLength`, `WatchRules.serverResume`, `PlaylistCopyRules` |
| Watched does not reach the server | Not the default profile; `playlistWatch` off; title not paired; report held | `enabled` in `MediaPlaylistWatch`, `PendingReports` |
| Watched on the server, not shown here | Episodes are read when the show's page opens; the local mark is newer | `noteSeries`, `ServerMarks.merge(local:server:)` |
| Signed out by itself | Keychain locked and read as gone; a sign-out from another device; Jellyfin signed in twice under one device id | `SharedSetup.takes`, `receiveSync`, `JellyfinClient` |
| Another profile's titles or marks | Data not cleared on a switch, or a late answer kept | `rescope()`, `scope` checks, `accountLeaves()` in `MediaPlaylistWatch`, `Account` in `ServerWatch` |
| What one person watched shows on the next person's account | A sign-in ended or was replaced without `accountEnds(_:)`, so an unsent update was kept | `accountEnds` in the manager, `accountEnded` in `ServerWatch` |
| Setup does not arrive on another device | Category off; sign-ins need their own category; change older than what is there; server could not be reached yet | `docs/DispatcharrSyncSchema.md` sections 4.14 and 4.15, `retryUnapplied()`, `SharedSetup.merge` |
| "Could not be played" | 401 or 403: account or Plex Pass; otherwise format, then the converted stream failed too | `ServerPlayback.fixFor`, `PlexPlayback.fixFor`, `failed` in `PlexPlaybackController` |
| Server goes on converting | A play that ended without "stopped", or a quality change that did not end the last stream | `stop()` and `endConversion()` in `PlexPlaybackController`, `ServerPlays`, `stopEncoding` |
| Request button wrong | Status is the request server's, for its own media server only; title matched to another id; a child's profile | `TitleActions.of(playable:status:download:)`, `mayRequest`, `PlaylistTitleSources` |
| Request never becomes ready | Library not read again; polling stopped after 20 looks | `RequestPolling`, `RequestRules` |
| Rows slow or empty | Too many requests; reads waiting for playback to end; one server slow | `mayWorkInBackground`, `ServerLibraryReader.each`, `requestTitles` |

`docs/MediaServers.md` has a list of known limits. Check it before calling something new.

## Proving it

1. **By a test.** Give the parser or rule the answer the server gave (media-server-mocks skill). Best proof.
2. **By the server's answer.** Compare it with `Scripts/media-server-tests/fixtures/`. Ask the person to
   run the call themselves and take out tokens, addresses and names before sharing it. Do not
   sign in to anyone's server, and never ask for a password or token.
3. **By a trace.** For the manager, player and views, which no test holds: follow the one case through the code and
   name the line where the state goes wrong.
4. **By history.** `git log -S'<text>' -- Shared/MediaServer` finds when it changed.

A cause that explains only part of what was seen is not the cause yet.

## Logs

People turn logging on in Settings, Developer, Debug Logging. Files start with "aerio_debug_logs".
Little is logged here on purpose:

| Tag | Says |
|---|---|
| [MEDIA] | The setup step: skipped, or a request server found among some number of addresses |
| [MEDIA-SYNC] | Setup sent to iCloud |
| [VOD-CAT] | The catalog, such as a collection warm-up paused for playback |

A missing line proves nothing: requests, failures and reports to servers are not logged. The
transport drops the error because its text holds the address.

To learn more, add a line with `debugLog(_:)` that has counts, a `ServerKind`, a status code or a
yes or no. Never a token, address, server or person's name, title, or a whole error or answer.
Take it out again unless it earns its place. When quoting a log someone gave you, quote only the
lines you need, and look for addresses first: `DebugLogger.sanitize(_:)` hides secrets it knows, not hosts.

## Then

Say what the cause is, the line, who is affected, and since when. Fix it with the media-server-change
skill, starting from the failing test. If it is a known limit, take it off the list.
