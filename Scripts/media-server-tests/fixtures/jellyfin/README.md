# Jellyfin fixtures

Real answers of **Jellyfin 12.4.0** (the official `jellyfin/jellyfin` image, December 2026), recorded
from the library `scripts/media-server-contract/` builds, except `media-segments.json` (below). Ids,
names, addresses and tokens are made up (`token-secret`, `192.168.1.20`; ids keep their 32 digits),
and long blocks the app never reads (policies, blur hashes, stream lists) are left out. Field names,
nesting, casing and types are the server's own.

`core/media/live/JellyfinLiveContractTest` runs the app's own client against 10.11 (the oldest
version the app supports) and the newest, and `compare.py` checks every file against both.

| File | Call |
|---|---|
| `system-info-public.json` | `GET /System/Info/Public`, no token |
| `users-public.json` | `GET /Users/Public`, no token: a bare array of the users the server shows |
| `authenticate.json` | `POST /Users/AuthenticateByName` `{"Username","Pw"}`; `POST /Users/AuthenticateWithQuickConnect` `{"Secret"}` answers the same record |
| `quickconnect-initiate.json` | `POST /QuickConnect/Initiate`, no token |
| `quickconnect-waiting.json`, `quickconnect-approved.json` | `GET /QuickConnect/Connect?secret=` before and after approval |
| `user.json` | `GET /Users/{id}` |
| `views.json` | `GET /UserViews?userId=` |
| `movies-page-1.json`, `movies-page-2.json`, `series-page.json` | `GET /Items` paged with `startIndex` and `limit` |
| `item-movie.json` | `GET /Items/{id}?userId=` |
| `episodes.json` | `GET /Shows/{id}/Episodes?userId=` |
| `resume.json` | `GET /UserItems/Resume?userId=&includeItemTypes=Episode` |
| `nextup.json` | `GET /Shows/NextUp?userId=` |
| `latest-movies.json`, `latest-episodes.json` | `GET /Items/Latest`: a bare array |
| `favorites.json` | `GET /Items?filters=IsFavorite` |
| `favorite.json`, `played.json` | `POST` or `DELETE /UserFavoriteItems/{id}`, `/UserPlayedItems/{id}` |
| `media-segments.json` | `GET /MediaSegments/{id}?includeSegmentTypes=Intro` |
| `discovery-reply.json` | one UDP reply to "Who is JellyfinServer?" on port 7359 |

Positions and lengths are ticks, 10,000 to a millisecond. Dates are ISO 8601.

## What the real servers settled

1. **One sign-in header.** 12 takes the token only in `Authorization: MediaBrowser Token="..."` or an
   `ApiKey` in the address (which the app never uses). It refuses every form Emby uses, which 10.11
   still takes.
2. **One sign-in per user and device.** A user signing in again with the same `DeviceId` ends that
   device's earlier sign-in at once. A sign-in from another `DeviceId` does not, and a token works
   whatever `DeviceId` it is sent with. So the app makes every sign-in as a new device
   (`JellyfinClient`), and copies on other profiles and devices keep working.
3. **Hidden users.** New accounts are hidden, so `/Users/Public` is often an empty list.
4. **Quick Connect.** A code signs in the device that asked for it. Starting it is a `POST` (12 answers 405 to `GET`). An unapproved code answers 404
   to the sign-in, and an unknown secret 404 to the check.
5. **Streaming.** `master.m3u8` needs `mediaSourceId` (400 without it). The addresses the server writes
   into the playlists carry no token, and each needs the header: a segment without it is a 401. A
   direct file streams with or without one.
6. **Lists** carry `PlayCount`, `LastPlayedDate` and `ProductionYear` without being asked.
7. **Next Up** with `enableResumable=false` leaves out a show whose next episode is part way, which
   Resume lists.
8. **A stop with no start** is accepted and keeps the position, but 10.11 sets no `LastPlayedDate`, so
   the app opens a play session first.
9. **Discovery** answers only to Jellyfin's name, not Emby's.
10. **10.11 joins episodes to a show found in the same scan only on the next scan.** Until then the
    show has no episodes in any app.

## Not yet confirmed

- `media-segments.json`: the shape is the server's own API description (`MediaSegmentDto`). A plain
  server marks no intros (a plugin does), so the call was only ever answered with an empty list.
