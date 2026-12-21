# Emby fixtures

Emby answers in the shapes its API reference documents, checked against a real server. The
files were built from the documented schemas, with made-up ids, names, addresses and tokens
(`token-secret`, `user-1`, `192.168.1.20`); titles and TMDB ids are real films and shows.

**Checked against Emby Server 4.10.3.0** (the official `emby/embyserver` image) and Jellyseerr
(`fallenbagel/jellyseerr`) by the live contract tests (`core/media/live/`, see the
media-server-mocks skill): every file except the Emby Connect ones has the field names, nesting and
types of the real answer, and the app's own client passed every check against that server. A
newer server version should be checked the same way.

Sources:

- R: the REST API reference, `https://dev.emby.media/reference/RestAPI/<Service>/<op>.html`
- D: the API guide, `https://dev.emby.media/doc/restapi/<Page>.html`
- The Emby.SDK OpenAPI 2.0 file (`openapi_v2_noversion.json`)
- The official clients: `MediaBrowser/Emby.ApiClient.Javascript` (`apiclient.js`,
  `connectionmanager.js`) and `MediaBrowser/Emby.ApiClient.Java`

The reference states no server version (its schemas carry 4.8-era fields). Where 4.10.3.0 differs
from it, the files follow 4.10.3.0:

- `system-info-public.json`: `LocalAddresses` and `RemoteAddresses` lists; no `LocalAddress` or
  `WanAddress` (the parser still reads an older server's `LocalAddress`).
- `users-public.json`: no `EnableAutoLogin`.
- `resume.json`: only episodes (the app asks for episodes only), and a next-up episode at position
  0, which 4.10 also lists in Resume.
- Lists leave out `ProductionYear`, `UserData.PlayCount` and `UserData.LastPlayedDate` unless asked
  for by name (`Fields=ProductionYear,UserDataPlayCount,UserDataLastPlayedDate`); the client asks.

| File | Call | Shape from |
|---|---|---|
| `system-info-public.json` | `GET /System/Info/Public` | R SystemService/getSystemInfoPublic (`PublicSystemInfo`) |
| `users-public.json` | `GET /Users/Public`: a bare `UserDto[]` | R UserService/getUsersPublic |
| `authenticate.json` | `POST /Users/AuthenticateByName` with `{"Username","Pw"}` | R UserService/postUsersAuthenticatebyname (`AuthenticationResult`) |
| `views.json` | `GET /Users/{userId}/Views` | R UserViewsService/getUsersByUseridViews; D Browsing-the-Library |
| `movies-page-1.json`, `movies-page-2.json` | `GET /Users/{userId}/Items` paged with `StartIndex`/`Limit` | R ItemsService/getUsersByUseridItems (`QueryResult`, `BaseItemDto`, `UserItemDataDto`) |
| `series-page.json` | the same, `IncludeItemTypes=Series` | same |
| `item-movie.json` | `GET /Users/{userId}/Items/{id}` with `MediaSources` and `Chapters` | R UserLibraryService/getUsersByUseridItemsById; `MediaSourceInfo`, `ChapterInfo` from R postItemsByIdPlaybackinfo |
| `episodes.json` | `GET /Shows/{seriesId}/Episodes?UserId=` | Java client `GetEpisodesAsync` (`ItemsResult`); the reference says "response content unknown" |
| `resume.json` | `GET /Users/{userId}/Items/Resume` | R ItemsService/getUsersByUseridItemsResume |
| `nextup.json` | `GET /Shows/NextUp?UserId=` | R TvShowsService/getShowsNextup |
| `latest-movies.json`, `latest-episodes.json` | `GET /Users/{userId}/Items/Latest`: a bare `BaseItemDto[]` | R UserLibraryService/getUsersByUseridItemsLatest; D Latest-Items |
| `played.json` | `POST /Users/{userId}/PlayedItems/{id}` (`UserItemDataDto`) | R PlaystateService/postUsersByUseridPlayeditemsById |
| `favorite.json` | `POST`/`DELETE /Users/{userId}/FavoriteItems/{id}` (`UserItemDataDto`) | R UserLibraryService/postUsersByUseridFavoriteitemsById |
| `favorites.json` | `GET /Users/{userId}/Items?Filters=IsFavorite&IncludeItemTypes=Movie,Series` | R ItemsService/getUsersByUseridItems (`Filters`) |
| `user.json` | `GET /Users/{userId}` (`UserDto`) | R UserService/getUsersById |
| `discovery-reply.json` | one UDP reply to "who is EmbyServer?" on port 7359 | Java client `ServerLocator` (`ServerDiscoveryInfo`) |
| `connect-pin-*.json` | Emby Connect `POST /service/pin`, `GET /service/pin?deviceId=&pin=` | Java client `ConnectService` (`PinCreationResult`, `PinStatusResult`); JS `connectionmanager.js` |
| `connect-pin-authenticate.json` | Emby Connect `POST /service/pin/authenticate` | Java client `ConnectService` (`PinExchangeResult`) |
| `connect-servers.json` | Emby Connect `GET /service/servers?userId=`: a bare array | Java client `ConnectService` (`ConnectUserServer`) |
| `connect-exchange.json` | `GET /Connect/Exchange?format=json&ConnectUserId=` on the server | Java client `ApiClient.ExchangeToken` (`ConnectAuthenticationExchangeResult`) |

Units: positions and lengths are ticks, 10,000 to a millisecond. Dates are ISO 8601.

## Confirmed against Emby 4.10.3.0

The questions this file used to list, as the contract check answered them:

1. `/System/Info/Public`, `/Users/Public` and images answer without a token. A file stream does
   not (401); an HLS segment does (its address carries the play session).
2. Direct files, `master.m3u8`, its variant and segments all play with `X-Emby-Token` in a header;
   the variant address Emby writes carries no token.
3. `AuthenticationResult` reads as built (`User.Id`, `AccessToken`, `ServerId`).
4. Both `MediaBrowser` (what the client sends) and `Emby` are accepted as the scheme word.
5. `/Shows/{id}/Episodes` answers `{Items, TotalRecordCount}`.
6. `MediaSourceId` on `stream` and `PlaySessionId` with the bitrate on `master.m3u8` are accepted.
7. `ProviderIds` keys are `Tmdb`, `Imdb`, `Tvdb`.
8. Checked on 4.10.3.0.
9. `IncludeExternalContent` made no difference to `/Views` with local libraries only.
12. `Filters=IsFavorite` lists exactly the favorites.
13. Jellyseerr set up for Emby reports `mediaServerType` 3 and signs in with
    `POST /api/v1/auth/jellyfin` `{username, password}`, answering a `connect.sid` cookie; a wrong
    password is refused.
14. Progress reports in ticks come back as the same position (a stop a minute into a six-minute
    title kept its resume point). Last-played date: see the list above.
15. After an episode is marked watched, Next Up lists the next one (and Resume does too, at 0).

UDP discovery on 7359 answered from the Docker container.

## Not yet confirmed

- Emby Connect (`connect-*.json`): how often the code may be checked (the app asks every 5 seconds),
  how long a code lives, and that the server list's `SystemId` is the id `/System/Info/Public`
  gives. These need a real Emby Connect account; the shapes come from the official clients.
