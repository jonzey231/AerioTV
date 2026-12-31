<img src="logo.png" width="128" alt="AerioTV">

# AerioTV

AerioTV is a native IPTV streaming application for iOS, iPadOS, tvOS, and macOS (using the iPad app). It connects to Dispatcharr via API Key, Xtream Codes, and M3U playlist servers to deliver live TV, movies, and series with a full electronic program guide (EPG) when supplied by the user.

[Download via Apple App Store](https://apps.apple.com/us/app/aeriotv/id6760727974) 
- This will usually lag behind the TestFlight version.

[Download via Apple TestFlight](https://testflight.apple.com/join/JfszBGQP) 
- This version may have bugs but will always be the latest.

Sideload using your preferred method using the .ipa from [Releases](https://github.com/jonzey231/AerioTV/releases).
- This version will occasionally be ahead of the Apple Testflight version.

## The AerioTV Family

| App | Devices | Repository |
| --- | --- | --- |
| **AerioTV for Apple** (this repo) | iPhone, iPad, Apple TV, and Mac (iPad app) | [jonzey231/AerioTV](https://github.com/jonzey231/AerioTV) |
| **AerioTV for Android** | Phones, tablets, Google TV, and Android TV | [jonzey231/AerioTV-Android](https://github.com/jonzey231/AerioTV-Android) |
| **AerioTV for Roku** | Roku players and Roku TVs (community port) | [EndofLineTech/AerioTV-Roku](https://github.com/EndofLineTech/AerioTV-Roku) |
| **AerioTV Presets** | Dispatcharr plugin: admins preconfigure AerioTV settings, favorites, and profiles for their users | [jonzey231/AerioTVPresets](https://github.com/jonzey231/AerioTVPresets) |

The Apple and Android apps share one design and feature set. They also work together: cast from an iPhone to AerioTV on Android TV, or AirPlay to an Apple TV.

## Screenshots

<details>
<summary><strong>iPhone</strong></summary>
<br>
<img src="docs/screenshots/iphone/01.png" width="200" />
<img src="docs/screenshots/iphone/02.png" width="200" />
<img src="docs/screenshots/iphone/03.png" width="200" />
<img src="docs/screenshots/iphone/04.png" width="200" />
<img src="docs/screenshots/iphone/05.png" width="200" />
<img src="docs/screenshots/iphone/06.png" width="200" />
<img src="docs/screenshots/iphone/07.png" width="200" />
</details>

<details>
<summary><strong>iPad</strong></summary>
<br>
<img src="docs/screenshots/ipad/01.png" width="320" />
<img src="docs/screenshots/ipad/02.png" width="320" />
<img src="docs/screenshots/ipad/03.png" width="320" />
<img src="docs/screenshots/ipad/04.png" width="320" />
<img src="docs/screenshots/ipad/05.png" width="320" />
<img src="docs/screenshots/ipad/06.png" width="320" />
<img src="docs/screenshots/ipad/07.png" width="320" />
</details>

<details>
<summary><strong>Apple TV</strong></summary>
<br>
<img src="docs/screenshots/appletv/01.png" width="420" />
<img src="docs/screenshots/appletv/02.png" width="420" />
<img src="docs/screenshots/appletv/03.png" width="420" />
<img src="docs/screenshots/appletv/04.png" width="420" />
<img src="docs/screenshots/appletv/05.png" width="420" />
<img src="docs/screenshots/appletv/06.png" width="420" />
<img src="docs/screenshots/appletv/07.png" width="420" />
</details>

## Features

A native Apple-platform IPTV client. Stream live TV with full EPG,
browse on-demand movies and series, schedule recordings to a
Dispatcharr server or to your device, and watch up to 9 channels
at once with Multiview, across iPhone, iPad, Apple TV, and macOS
(running the iPad app), with iCloud sync stitching it all
together.

Click each section for the full list:

<details>
<summary><strong>Live TV & Guide</strong>: MPV-powered playback, list + grid views, EPG, reminders.</summary>

- MPV-powered, GPU-accelerated playback
- List view + full EPG guide (grid on iPad/tvOS, list on iPhone)
- Program titles, descriptions, and time slots
- Channel info banner identifies the channel + program when a stream starts
- Sort channels by number, name, or favorites
- Tap to play, long-press for favorites
- Long-press an upcoming program to set a reminder or schedule a recording
- EPG reminders fire 5 minutes before the program starts; sync via iCloud
- EPG window configurable from 6 hours up to the full available window
- Channels without guide data still selectable from the grid

</details>

<details>
<summary><strong>Multiview</strong> <em>(v1.6.0)</em>: up to 9 streams at once.</summary>

- Watch up to 9 live channels at once in a dynamically-sized grid
- Enter from any playing channel: tap the grid button (iPad) or
  Options → Enter Multiview (tvOS)
- Layouts adapt to tile count: 1, 2, 3 asymmetric, 2×2, 5
  asymmetric, 3×2, 7 centered, 3×3 with center gap, full 3×3
- Only the most recently added stream plays audio; tap any tile
  (iPad) or Select (Siri Remote) to move audio focus
- Long-press menu on every tile: Make Audio / Full-Screen in
  Grid / Audio Track / Subtitle Track / Move Tile / Remove
- Move Mode for rearranging tiles (long-press → "Move Tile")
- Picture-in-Picture from multiview on iPad, only the audio
  tile continues; other tiles pause to conserve resources
- Performance warning at the 5th tile (2-hour throttle); hard
  cap at 9 tiles; thermal watchdog stops new tiles at
  `.critical` device temp

</details>

<details>
<summary><strong>DVR Recording</strong> <em>(v1.5.0)</em>: server-side on Dispatcharr, local on every server type.</summary>

- Schedule live or upcoming programs from the Live TV guide
- **Dispatcharr server-side recording**, continues even when
  AerioTV is closed (the server runs the recording); ideal for
  unattended recordings
- **Local recording on this device**, records to
  `Documents/Recordings` (or a user-chosen folder on iOS).
  Available for Dispatcharr, Xtream Codes, and M3U
- Per-recording pre-roll (start early) and post-roll (end late)
  buffers: None / 5 / 10 / 15 / 30 / 60 min or custom
- **Remove Commercials (Comskip)**, server-side processing on
  Dispatcharr; toggle at schedule time or run post-recording
- DVR tab appears automatically when there's at least one
  recording, with Scheduled / Recording / Completed segments
- Auto-discovery of recordings scheduled outside the app
  (Dispatcharr web UI), they show up in AerioTV within ~2 min
- Download completed server recordings to local storage
- Local storage quota with live usage bar (1–200 GB,
  default 10 GB) and low-storage warnings
- iOS Files app access ("On My iPhone → AerioTV")
- Keep-device-awake toggle so a local recording isn't
  interrupted by display sleep

</details>

<details>
<summary><strong>Movies & TV Shows</strong> <em>(Dispatcharr & Xtream Codes)</em>: VOD library, Continue Watching, TMDB-rich metadata.</summary>

- Browse and filter on-demand content by category
- TMDB-rich metadata on Dispatcharr (backdrop, plot, cast,
  director, year, rating, runtime; per-episode air dates,
  ratings, IMDB IDs, and per-episode artwork)
- Provider-supplied metadata on Xtream Codes (poster, title,
  one-line plot)
- Continue Watching, resume movies and episodes; progress
  syncs across devices via iCloud
- Long-press to remove items from Continue Watching
- Per-playlist VOD toggle in Settings → Edit Playlist
- Series and movie detail caches make second-opens instant

</details>

<details>
<summary><strong>Player</strong>: chrome, Stream Info, Sleep Timer, AirPlay, PiP, swipe channel-flip.</summary>

- Tap to summon chrome; auto-fade after 5s of inactivity
- Single overflow menu (iOS) / Options panel (tvOS) for all
  secondary controls
- Audio track + subtitle track selection
- Playback speed (0.5×, 0.75×, 1×, 1.25×, 1.5×, 2×) for VOD,
  not available on live streams
- Sleep Timer (30 / 60 / 90 / 120 min), with a countdown in the
  overflow menu
- Audio Only mode
- AirPlay
- Picture-in-Picture on iOS, swipe home during playback and
  the stream continues in a floating window
- **Stream Info overlay**, codec, resolution, FPS, pixel
  format, hardware decode status, audio codec + sample rate +
  channel count, cache duration, bitrate, A/V sync, and
  dropped-frame count. Sourced from mpv on every server type
  (Dispatcharr, Xtream Codes, M3U) so you see what the device
  is actually decoding, not what the upstream server reports
- **Channel-flip gestures**, Up/Down on the Siri Remote
  (Apple TV) or swipe up/down with chrome visible (iPhone /
  iPad) to flip channels in single-stream playback

</details>

<details>
<summary><strong>Casting</strong> Google Cast from iPhone, with native hand-off to AerioTV on Android TV.</summary>

- Cast live channels from the iPhone to Google Cast receivers on
  your network. AirPlay remains available from the system picker
- **Android TV / Google TV with AerioTV installed**: the cast
  hands off to the AerioTV app on the TV, which tunes the channel
  itself. No phone-side processing, original audio (including
  AC-3 surround) passes through, full frame rate
- **Other Cast receivers** (Chromecast, Chromecast Ultra,
  Cast-enabled TVs without the app): the phone serves the live
  stream to AerioTV's web receiver, repackaged as HLS with
  separate video and audio renditions
- Audio is never transcoded: AAC passes through, and AC-3 or
  E-AC-3 pass through when the receiver reports it can decode
  them. If it cannot, AerioTV declines to cast that channel and
  tells you why. Video is passed through as-is (H.264 is what
  Cast receivers decode)
- No Dispatcharr output profile or other server-side
  configuration is needed. Earlier guidance about a dedicated
  cast profile is obsolete
- When casting to the web receiver the phone is the media source,
  so it has to stay on the same network as the receiver. Weak
  Wi-Fi on the receiver (for example 2.4 GHz on a Chromecast
  Ultra) can cause buffering on high-bitrate channels; 5 GHz is
  recommended
- The cast card at the bottom of the app controls playback; the X
  stops the TV and closes the card. On Android TV, pressing stop
  or exit on the remote ends the cast session and returns to
  Live TV

</details>

<details>
<summary><strong>iCloud Sync</strong>: granular categories, scoped delete, set-up-once.</summary>

- Server configurations, preferences, VOD watch progress, EPG
  reminders, and per-playlist sort order sync across all your
  Apple devices
- Uses iCloud Key-Value Storage
- Granular per-category sync controls in Settings *(v1.6.17+)*;
  opt out of any category individually
- Per-category "Delete from iCloud" actions for scrubbing stale
  state without affecting local data
- Set up once on one device and your other devices pick up the
  same data on launch

</details>

<details>
<summary><strong>Apple TV</strong>: Siri Remote, Top Shelf, floating player, LAN detection.</summary>

- Full Siri Remote support with d-pad navigation
- Options panel for audio, subtitles, speed, sleep timer, and
  stream info
- Up/down on the Siri Remote changes channels during
  single-stream live playback
- Press Menu to minimize live TV to a floating corner player;
  press Menu again to stop
- Channels and logos sized for living-room viewing
- LAN detection probes local server URLs automatically; no
  SSID configuration needed
- **Top Shelf**, your 6 most-watched channels (with the
  current program), plus a Continue Watching row of movie and
  episode posters. Populates as soon as AerioTV is on the top
  row of the Apple TV Home screen, no setup

</details>

<details>
<summary><strong>iPhone & iPad polish</strong>: gestures, layouts, mini-player, multiview safe-area carve-outs.</summary>

- Mini-player (iPhone bottom bar / iPad top-right corner) keeps
  the stream alive while you browse the guide, settings, or
  on-demand library
- Pinch-to-zoom-out shrinks the iPad player to the corner mini
  *(v1.6.13+)*
- Swipe down to dismiss / minimize the player on iPhone
- iPhone multiview respects the notch and Dynamic Island,
  tiles render inside the safe area, black background fills
  the corners around the cutout *(v1.6.17+)*
- iPad / Mac Catalyst use the iPad app as-is; macOS gets the
  full iPad experience including multiview

</details>

## Contributing

Bug reports and feature requests are welcome as GitHub issues.

Before opening a pull request, discuss the change first, in a GitHub issue or on Discord, and wait for a go-ahead. Pull requests that were not discussed first may be closed without review.

- One change per pull request.
- AerioTV for Apple and AerioTV for Android stay at parity, so a change to one app needs a plan for the other.
- Files that configure coding agents (such as CLAUDE.md) and CI workflow changes are not accepted in pull requests.

## Supported Server Types

AerioTV connects to three different playlist types. Each unlocks a
different set of features. If you're choosing between them, the
short version is:

Click each type for the full breakdown:

<details>
<summary><strong>Dispatcharr Direct Connect</strong> <em>(Recommended)</em>: Dispatcharr Admin Username & Password or API with API key authentication. Supports Admin and Standard Dispatcharr users only. <em>Most full-featured option.</em></summary>

[Dispatcharr](https://github.com/Dispatcharr/Dispatcharr) is a
self-hosted IPTV middleware that gives users control over their IPTV services.
See the linked GitHub.

**Benefits Dispatcharr is uniquely good at**

- **Server-side DVR**, schedule recordings that continue running
  even when AerioTV is closed or the device is asleep. (Local
  recording to the device works on every server type, but Dispatcharr
  is the only one where the server itself can run the recording.)
- **Comskip (commercial-skip)**, toggle when scheduling a server-side
  recording or run it post-recording from the DVR tab. Comskip runs
  on the Dispatcharr server, so it's only available for server-side
  recordings.
- **Server-side recording playback**, stream completed server
  recordings directly with HTTP Range support, no auth headers
  needed.
- **Server-side stream failover via channel UUID**, when a primary
  stream dies mid-playback, Dispatcharr swaps to a backup provider
  transparently. The player doesn't even hiccup. (Xtream Codes has
  client-side URL fallback, AerioTV tries `.m3u8` then `.ts`, but
  the server can't swap to a different provider on its own.)
- **TMDB-enriched VOD metadata**, backdrops, plots, cast, director,
  year, rating, runtime, plus per-episode air dates, TMDB ratings,
  IMDB IDs, and per-episode artwork. Pulled in by Dispatcharr's
  TMDB scraper. (Xtream Codes also has VOD, but its metadata is
  whatever the provider supplies, usually poster + title +
  one-line plot, not TMDB-grade.)
- **Bulk EPG fetch**, one network call returns -1h to +24h for
  every channel via `/api/epg/grid/`. Xtream Codes uses per-stream
  EPG calls; M3U pulls XMLTV from a separate URL.
- **Per-server custom User-Agent override**, set in Settings →
  Edit Playlist. Sent on every Dispatcharr API request and to mpv
  on playback so the value shows up in Dispatcharr's admin Stats
  panel. Not currently exposed for XC or M3U.
- **External XMLTV URL override** *(advanced)*, point the EPG at
  a third-party XMLTV source while keeping channels from
  Dispatcharr's API. (M3U has its own EPG URL field, it's the
  primary EPG source there, not an override.)
- **Auto-discovery of recordings scheduled outside the app**,
  recordings you scheduled from the Dispatcharr web UI appear in
  AerioTV's DVR tab within ~2 minutes. XC / M3U don't have a
  server-side scheduler to discover from.

On an iPhone or iPad you can sign in by scanning the API key QR code that Dispatcharr shows for a user on its Users page (Scan QR code), by picking a saved image of that code (Choose from Photos), or by opening the code saved as a file (Import file).

</details>

<details>
<summary><strong>Xtream Codes</strong>: IPTV Source URL + username & password authentication. <em>No self-hosting required.</em></summary>

The Xtream Codes API is what most IPTV providers natively expose.
You log in with the username / password your provider gave you and
AerioTV pulls live TV, movies, and series.

**Benefits**

- **No self-hosting.** Most IPTV providers expose an Xtream Codes
  endpoint by default: paste the URL, type your credentials, done.
- **Live TV + VOD library.** Movies and series come from the same
  login as live channels, no separate EPG / VOD URLs to manage.
- **Per-playlist VOD toggle.** Settings → Edit Playlist exposes
  the same "Fetch VOD from this playlist" switch Dispatcharr does,
  so you can keep a sandbox / secondary playlist's Live TV
  without loading its VOD library every launch.
- **Local DVR with pre-roll / post-roll.** Recordings on this
  device, with the same buffer pickers (None / 5 / 10 / 15 / 30 /
  60 min or custom) Dispatcharr server-side recordings get.
  Recordings continue while the app stays running.
- **EPG via TVG ID matching**, most provider EPGs key to
  Xtream's `tvg_id` field automatically.
- **Client-side stream URL fallback**, Aerio tries `.m3u8` first,
  then `.ts`, so a transient HLS hiccup doesn't kill playback
  outright.
- **Familiar auth model**, single username and password.

**Drawbacks**

- **VOD metadata is provider-supplied, not TMDB-enriched.** You
  typically get the poster, title, and one-line plot. Per-episode
  air dates, TMDB ratings, and per-episode artwork are not
  available.
- **No server-side DVR.** Recordings are local-only, must keep
  AerioTV running for the recording duration. No comskip
  (Dispatcharr-only).
- **EPG depth varies by provider**, some give you a few days,
  some give you a few hours.

</details>

<details>
<summary><strong>M3U Playlist</strong>: Direct URL + optional XMLTV EPG. <em>Universal compatibility, simplest setup.</em></summary>

A plain M3U playlist is just a list of stream URLs in a text file.
Works with literally any IPTV provider that gives you a playlist
URL, including providers that don't support the Xtream Codes API.

**Benefits**

- **Universal compatibility.** If a provider hands you any URL
  ending in `.m3u` / `.m3u8`, AerioTV can play it.
- **Fastest setup.** Paste the URL → done. No credentials, no
  server, no scrape time.
- **No self-hosting.**
- **Local DVR with pre-roll / post-roll.** Recordings on this
  device, with the same buffer pickers Xtream and Dispatcharr
  recordings get. Recordings continue while the app stays
  running.
- **Optional separate XMLTV URL** for EPG. Bring your own EPG
  source if your provider doesn't include one.
- **Compressed `.xml.gz` EPG**, *coming in a future release*.

**Drawbacks**

- **No VOD library.** M3U is live TV only, no movies or series.
  If your provider has VOD, you'll need their Xtream Codes
  endpoint (or a Dispatcharr instance pointed at them) to access
  it.
- **No server-side DVR.** Recordings are local-only, AerioTV
  has to be running for the recording to capture. No comskip
  (Dispatcharr-only).
- **EPG depends on a separate XMLTV source.** You set the URL
  yourself, and EPG quality is whatever that source provides.
- **No stream failover at all.** When a stream URL stops working,
  the provider has to fix the playlist; there's no `.m3u8`/`.ts`
  client fallback like XC has, and no server-side swap like
  Dispatcharr has.
- **Large M3U files can be slow to parse** on first launch, a
  20,000-channel playlist takes a noticeable beat to ingest.

</details>

## Networking

AerioTV talks to your server directly from the device. If the server sits
behind a reverse proxy with single sign-on (SSO), the app's requests have no
browser session, so the paths it uses need to pass through to the server's
own authentication instead. Each bypassed path is still guarded by the
server: the Dispatcharr API by an API key or token, the Xtream Codes paths
by the account's username and password, and the stream proxy by the stream
UUID in the URL.

Set up a TV from your phone uses no server path, so the tables below are
unchanged: while the TV's setup screen is open it listens on a random LAN
port and advertises `_aeriotv-setup._tcp`, and the phone sends the
encrypted playlist straight to it (see docs/DeviceSetupHandoff.md).

<details>
<summary><strong>Pangolin access rules for Dispatcharr</strong> (click to expand)</summary>

Add these rules to the Dispatcharr resource in this order. The three
"Pass to Auth" rules keep the API documentation behind SSO; the rest let
AerioTV reach the server. Rules 6 through 11 are only needed when a
Dispatcharr user connects through an Xtream Codes playlist instead of
Direct Connect. Direct Connect never touches `/output/`, so there is no
rule for it; see the note below the table.

| # | Action | Match | Path | Needed for |
|---|--------|-------|------|------------|
| 1 | Pass to Auth | Path | `/api/swagger/*` | keeps the API docs behind SSO |
| 2 | Pass to Auth | Path | `/api/redoc/*` | keeps the API docs behind SSO |
| 3 | Pass to Auth | Path | `/api/schema/*` | keeps the API docs behind SSO |
| 4 | Bypass Auth | Path | `/api/*` | channels, EPG (including the now-airing programs search, `/api/epg/programs/search/`), VOD, recordings, logos, native Catch-Up sessions, Mark as Radio Channel (admin only: `PATCH /api/channels/channels/<id>/`), Dispatcharr Sync (`/api/accounts/users/me/app-data/` and `/api/accounts/users/me/app-data/<key>/`), Enable API access for a profile (admin only: `POST /api/accounts/api-keys/generate/` and `/api/accounts/api-keys/revoke/`), Channel Profiles for a profile (admin only: `PATCH /api/accounts/users/<id>/`) |
| 5 | Bypass Auth | Path | `/proxy/*` | live streams, VOD streams, Catch-Up playback, stream switching |
| 6 | Bypass Auth | Path | `/player_api.php` | Xtream Codes only |
| 7 | Bypass Auth | Path | `/xmltv.php` | Xtream Codes only |
| 8 | Bypass Auth | Path | `/get.php` | Xtream Codes only |
| 9 | Bypass Auth | Path | `/live/*` | Xtream Codes only |
| 10 | Bypass Auth | Path | `/movie/*` | Xtream Codes only |
| 11 | Bypass Auth | Path | `/series/*` | Xtream Codes only |
| 12 | Bypass Auth | Path | `/timeshift/*` | Xtream Codes Catch-Up; also the Direct Connect Catch-Up fallback on Dispatcharr builds without native catch-up sessions |

Anyone who knows a stream UUID can play that stream through rule 5, which
is how Dispatcharr's proxy works with or without a reverse proxy. A geo or
IP rule on the resource narrows that further if you want it.

`/output/*` (the M3U playlist and XMLTV export) is deliberately not in the
list. Direct Connect reads channels and the guide through `/api/*`, so
bypassing SSO there would only publish an unauthenticated playlist. Add a
`/output/*` bypass only if you point an M3U playlist at Dispatcharr, and
then limit it with Dispatcharr's own network access settings.

</details>

<details>
<summary><strong>Every Dispatcharr API path AerioTV uses</strong> (for a narrower set of rules than <code>/api/*</code>)</summary>

If you would rather not bypass SSO for all of `/api/*`, these are the paths
the app requests, taken from the code of both platforms. `<id>` is a
numeric id or session token; reverse proxies usually need a wildcard there.

| # | Area | Path | Used for |
|---|------|------|----------|
| 1 | Login and account | `/api/accounts/token/` | username and password login, returns the JWT pair |
| 2 | Login and account | `/api/accounts/token/refresh/` | renews the access token so you stay signed in |
| 3 | Login and account | `/api/accounts/users/me/` | your user record, including the API key and the Catch-Up (XC) password |
| 4 | Login and account | `/api/accounts/users/` | admin check; a 2xx here proves the account is an admin (unlocks Switch Stream and server-side features); the user list for Add Profile (admin only) |
| 5 | Login and account | `/api/accounts/users/me/app-data/` | Lists AerioTV's synced data keys and sizes for the signed-in profile (Dispatcharr Sync) |
| 6 | Login and account | `/api/accounts/users/me/app-data/<key>/` | Reads, saves, and clears one Dispatcharr Sync category (the key is `<username>.aeriotv`) |
| 7 | Login and account | `/api/accounts/api-keys/generate/` | `POST` with `user_id` to mint an API key for a user from Enable API access in Add Profile (admin only) |
| 8 | Login and account | `/api/accounts/api-keys/revoke/` | `POST` with `user_id` to revoke that key when Enable API access is turned back off (admin only) |
| 9 | Login and account | `/api/accounts/users/<id>/` | `PATCH` with `channel_profiles` to assign a profile's Channel Profiles (admin only) |
| 10 | Server | `/api/core/version/` | server version, also the connectivity and auth test at setup (older Dispatcharr builds: `/api/version/`) |
| 11 | Server | `/api/core/settings/` | server-wide switches such as whether Catch-Up is enabled |
| 12 | Channels and guide | `/api/channels/channels/` | the channel list for the playlist |
| 13 | Channels and guide | `/api/channels/channels/<id>/` | one channel's details and stream order (Switch Stream reorder); PATCH `is_radio` for Mark as Radio Channel (admin only) |
| 14 | Channels and guide | `/api/channels/channels/<id>/streams/` | a channel's member streams for Switch Stream |
| 15 | Channels and guide | `/api/channels/groups/` | channel groups for the group pills and sidebar |
| 16 | Channels and guide | `/api/channels/profiles/` | channel profiles for the Edit Playlist picker |
| 17 | Channels and guide | `/api/channels/profiles/<id>/` | the channels inside the chosen profile |
| 18 | Channels and guide | `/api/channels/logos/<id>/cache/` | channel logo images |
| 19 | Channels and guide | `/api/channels/summary/` | lightweight counts used to verify the connection (last resort: the `/api/channels/` index) |
| 20 | Channels and guide | `/api/epg/grid/` | the bulk EPG window (about -1 h to +24 h) that fills the guide |
| 21 | Channels and guide | `/api/epg/programs/` | program search and per-channel program lists beyond the grid window |
| 22 | Channels and guide | `/api/epg/programs/search/` | every program airing now, with categories, in pages of up to 500 (`airing_at`, `fields`, `page_size`, `page`), for tinted guide cards |
| 23 | Channels and guide | `/api/epg/programs/<id>/` | one program's full detail (categories, rating) for tinted cards and the info sheet |
| 24 | Channels and guide | `/api/epg/current-programs/` | what is airing now on a set of channels (Live TV cards, Top Shelf) |
| 25 | Channels and guide | `/api/epg/epgdata/` | the EPG channel rows that map tvg ids to EPG sources (one row, `/api/epg/epgdata/<id>/`, to find a program again after an EPG refresh changed its id) |
| 26 | Channels and guide | `/api/epg/sources/` | the server's EPG sources, layered onto the guide |
| 27 | Channels and guide | `/api/m3u/accounts/` | source account names shown next to streams and in the VOD version picker |
| 28 | DVR | `/api/channels/recordings/` | list and schedule recordings |
| 29 | DVR | `/api/channels/recordings/<id>/` | one recording's details, edit and delete |
| 30 | DVR | `/api/channels/recordings/<id>/file/` | plays a completed or interrupted recording |
| 31 | DVR | `/api/channels/recordings/<id>/stop/` | stops a recording in progress |
| 32 | DVR | `/api/channels/recordings/<id>/comskip/` | runs commercial removal on a recording |
| 33 | DVR | `/api/channels/series-rules/` | series recording rules |
| 34 | DVR | `/api/channels/series-rules/evaluate/` | schedules the episodes a new series rule matches |
| 35 | VOD | `/api/vod/categories/` | movie and series categories |
| 36 | VOD | `/api/vod/movies/` | movie library pages, search and Recently Added |
| 37 | VOD | `/api/vod/movies/<id>/providers/` | the copies of a movie across source accounts (version picker) |
| 38 | VOD | `/api/vod/movies/<id>/provider-info/` | TMDB-enriched detail for a movie |
| 39 | VOD | `/api/vod/series/` | series library pages, search and Recently Added |
| 40 | VOD | `/api/vod/series/<id>/` | one series by id, for Continue Watching and Watchlist rows |
| 41 | VOD | `/api/vod/series/<id>/providers/` | the copies of a series across source accounts |
| 42 | VOD | `/api/vod/series/<id>/provider-info/` | TMDB-enriched detail for a series |
| 43 | VOD | `/api/vod/episodes/` | the episodes of a series |
| 44 | Playback sessions | `/api/proxy/hls/sessions/` | opens a Force HLS session for a channel |
| 45 | Playback sessions | `/api/proxy/hls/sessions/<token>/` | closes that session when playback stops |
| 46 | Playback sessions | `/api/catchup/sessions/` | opens a native Catch-Up session for a past program |
| 47 | Playback sessions | `/api/catchup/sessions/<id>/` | closes the Catch-Up session |
| 48 | Playback sessions | `/api/catchup/sessions/<id>/position/` | reports the playback position so the session can be resumed |

**Collapsed to prefixes (10 rules cover all 44 paths):**
`/api/accounts/*`, `/api/core/*`, `/api/channels/*`, `/api/epg/*`, `/api/m3u/*`,
`/api/vod/*`, `/api/proxy/*`, `/api/catchup/*`, plus `/proxy/*` and
`/timeshift/*`.

New Dispatcharr features will add paths over time, which is the trade against
the single `/api/*` rule.

</details>

## When does AerioTV refresh?

AerioTV always opens from the cache on your device first and refreshes in the background. The spinner only appears when there is nothing cached yet or when you refresh by hand.

| Data | On launch | While open | While closed |
|---|---|---|---|
| Channels and guide | Painted from the cache, then refreshed quietly after the guide appears | Refreshed again when you return and the data is more than 30 minutes old | Background Refresh interval in Settings, General (1 to 48 hours, or a time of day; the About Refreshing note there summarizes this table) |
| Movies and TV Shows | Library restored from the cache | Re-scanned in the background on the Refresh Library schedule in Settings, Movies and TV Shows (every launch, daily, or weekly), or when the server reports a change | Same background job |
| DVR recordings | Restored from the cache | Updated every 30 seconds while the app is in the foreground | Not polled |
| Favorites, progress, reminders, settings (sync) | Pulled on launch and on profile switch | Pulled again after 5 minutes away and every 15 minutes; your changes are sent a few seconds after you make them | Not synced |

Switching profiles on a Dispatcharr playlist keeps the server's guide and library on screen; only your channel visibility and personal data change. Pull down (phone) or press Refresh (TV) to force an update at any time.

## Deep links

A link of the form `aeriotv://channel/<id>` opens AerioTV and plays a channel. The id is matched against the channels of the active playlist:

| Form | Example | Matches |
|---|---|---|
| `m3u:<tvg-id>` | `aeriotv://channel/m3u:101` | An M3U channel by its `tvg-id` |
| `disp:<uuid>` | `aeriotv://channel/disp:123e4567-e89b-12d3-a456-426614174000` | A Dispatcharr channel by its UUID |
| `<uuid>` | `aeriotv://channel/123e4567-e89b-12d3-a456-426614174000` | A Dispatcharr channel by its UUID, without the prefix |
| `dispatcharr:<channel id>` | `aeriotv://channel/dispatcharr:42` | A Dispatcharr channel by its numeric channel ID |
| `number:<channel number>` | `aeriotv://channel/number:5` | The channel number shown in the guide; decimals work too, as in `number:5.1` |

An M3U channel without a `tvg-id` is matched by its stream URL instead, as `m3u:<url>` with the URL percent-encoded.

A link whose id matches no channel in the active playlist is ignored.

Older links of the form `aerio://channel/<id>`, as the Apple TV Top Shelf writes them, keep working.

To try a link on a Mac with a booted simulator:

```
xcrun simctl openurl booted "aeriotv://channel/number:5"
```

## OTA / HDHomeRun Channels (MPEG-2)

Over-the-air broadcast channels (ATSC tuners such as HDHomeRun) carry
MPEG-2 video. Apple devices have no MPEG-2 decoder, so these channels
cannot play natively and AerioTV will show a "Channel Not Supported"
message naming MPEG-2 as the reason.

For Dispatcharr users the fix is a one-time server-side transcode:
create an ffmpeg [Stream Profile](https://dispatcharr.github.io/Dispatcharr-Docs/system/?h=stream+profiles#stream-profiles)
and assign it to your OTA channels. Command: `ffmpeg`. Parameters
(paste exactly this, and do NOT include the word `ffmpeg` at the start
of the parameters field):

```
-fflags +discardcorrupt+genpts -user_agent {userAgent} -i {streamUrl} -map 0:v:0 -map 0:a? -vf yadif -c:v libx264 -preset veryfast -tune zerolatency -crf 21 -maxrate 12M -bufsize 24M -g 60 -keyint_min 60 -sc_threshold 0 -c:a ac3 -mpegts_flags +pat_pmt_at_frames+resend_headers+initial_discontinuity -f mpegts pipe:1
```

This deinterlaces the broadcast and re-encodes it to H.264 with AC-3
audio, which every Apple device plays natively. Expect roughly one CPU
core per concurrently watched OTA channel; if your server has a
hardware encoder, substitute `-c:v h264_qsv` or `-c:v h264_nvenc` for
`-c:v libx264 -crf 21`. Remember to assign the profile to the OTA
channels themselves: editing a profile does not move any channel onto
it.

If your HDHomeRun is a transcode-capable model (EXTEND class), enabling
its built-in H.264 transcoder is an alternative that needs no server
CPU at all.

## Requirements for Development

- Xcode 15 or later
- iOS 18.0+, iPadOS 18.0+, tvOS 18.0+, macOS 15.0+ (using the iPad app)
- Swift Package Manager for dependency management

## Getting Started

Clone the repository and install dependencies:

```
git clone https://github.com/jonzey231/AerioTV.git
cd AerioTV
pod install
```

Open the workspace (not the project file) in Xcode:

```
open Aerio.xcworkspace
```

Select either the `Aerio_iOS` or `Aerio_tvOS` scheme and build to a simulator or device.

## Dependencies

- Swift Package Manager for dependency management
- The `Pods/` directory (if present from legacy builds) is excluded from version control

## Project Structure

```
App/                    Application entry point, player, splash screen, Now Playing integration
Design/                 Colors, typography, shared UI components
Features/
    Home/               Main tab view, VOD store, Now Playing manager
    LiveTV/             Channel list, EPG guide, channel store
    Movies/             Movie browsing and detail views
    Series/             TV series browsing and detail views
    Settings/           App settings, network settings, appearance
    Onboarding/         Welcome flow, server setup, iCloud sync
Models/                 SwiftData models for servers, channels, EPG programs
Networking/             Dispatcharr API, Xtream Codes API, M3U/XMLTV parsing
Shared/                 Keychain helper, sync manager, reminder manager
SupportingFiles/        Info.plist, entitlements, asset catalogs
TopShelfExtension/      Apple TV Top Shelf content provider
```

## Configuration

- On first launch the app presents an onboarding flow where you add your server
- Server configurations can be imported from another device through iCloud sync
- EPG data is downloaded once and cached locally
- Default EPG window is 36 hours ahead (configurable in Settings > Network)
- Fresh install shows a loading screen until the initial EPG download completes

## Sideloading

- Pre-built .ipa files for iOS and tvOS are available on the [Releases](https://github.com/jonzey231/AerioTV/releases) page
- Download the .ipa for your platform
- Install using your preferred sideloading method (AltStore, Sideloadly, etc.)

## Building for Release

- Import this repository into Xcode
- Select the appropriate scheme (`Aerio_iOS` or `Aerio_tvOS`)
- Set the destination to your preferred device
- Build and/or run, or generate a .ipa via Product > Archive

## License

Copyright (C) 2026 Logan Jones and contributors

AerioTV for iOS, iPadOS, and tvOS is free software: you can redistribute it
and/or modify it under the terms of the GNU Affero General Public License as
published by the Free Software Foundation, either version 3 of the License, or
(at your option) any later version. See [LICENSE](LICENSE).

This program is distributed in the hope that it will be useful, but WITHOUT ANY
WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A
PARTICULAR PURPOSE. See the GNU Affero General Public License for more details.

An additional permission under AGPL section 7 covers linking with the
proprietary Google Cast SDK. See [LICENSE-EXCEPTIONS.md](LICENSE-EXCEPTIONS.md).
Contributions received while the project was MIT licensed keep their MIT notice
there as well.

Releases published before the relicensing commit were under the MIT License.
That grant is not revoked: any copy obtained under MIT keeps its MIT rights to
that snapshot in perpetuity. Releases 1.8.26 through 1.8.44 were
under GPL-3.0-or-later, and that grant is likewise not revoked for those
versions. Everything from the AGPL relicensing commit forward is
AGPL-3.0-or-later.

### Third-party components

AerioTV links MPVKit (mpv v0.41.0 and FFmpeg 8.x, LGPL-3.0-or-later as
bundled), which also bundles libass (ISC), FreeType (FTL), HarfBuzz (MIT),
FriBidi (LGPL-2.1-or-later), libunibreak (zlib), OpenSSL (Apache-2.0), GnuTLS,
GMP, Nettle and Hogweed (LGPL), libplacebo (LGPL-2.1-or-later), shaderc and
MoltenVK (Apache-2.0), Little CMS (MIT), libdovi (MIT), dav1d (BSD-2-Clause),
libuavs3d (BSD-3-Clause), libbluray (LGPL-2.1-or-later) and libuchardet
(MPL-1.1 / GPL-2.0 / LGPL-2.1); the proprietary Google Cast SDK; SwiftDraw
(zlib); and Protocol Buffers (BSD-3-Clause). Protobuf here is Google's
Objective-C Protocol Buffers 3.29.6, BSD-3-Clause, pulled in transitively by
the Cast SDK, not `apple/swift-protobuf`. See
[THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md) for the full list, exact
build configuration, and where to obtain corresponding source. The same
information is in the app under Settings > About > Open Source Licenses.

MPVKit is linked as a dynamic XCFramework and can be replaced with a modified
build, as section 4 of the LGPL requires. To receive the corresponding MPVKit,
mpv, or FFmpeg source directly, open an issue at
[github.com/jonzey231/AerioTV/issues](https://github.com/jonzey231/AerioTV/issues).

The Google Cast SDK for iOS is proprietary and is used under the Google APIs
Terms of Service and the Google Cast SDK Additional Developer Terms of Service.
Linking it with this AGPL-licensed program is permitted by an additional
permission under AGPL section 7; see
[LICENSE-EXCEPTIONS.md](LICENSE-EXCEPTIONS.md).

This product includes software developed by the OpenSSL Project for use in the
OpenSSL Toolkit (https://www.openssl.org/). OpenSSL 3.3.5 is used under the
Apache License, Version 2.0. MoltenVK (The Brenwill Workshop Ltd. and the
Khronos Group) and shaderc (The Khronos Group) are used under the Apache
License, Version 2.0. Full text:
https://www.apache.org/licenses/LICENSE-2.0

### Patents

AerioTV includes independent implementations of audio and video codecs through
FFmpeg that may be covered by patents in some countries. AerioTV is free
software under AGPL-3.0-or-later and grants no patent license; users are
responsible for compliance with any patent or licensing requirements where they
live.

AerioTV also encodes video on the device for casting, in H.264/AVC (High
profile) and HEVC/H.265 (Main profile). This encoding, like hardware and
platform decoding of these formats, uses only the codecs provided by the
operating system: VideoToolbox on Apple devices and MediaCodec on Android
devices. AerioTV does not bundle any third-party video encoder. These operating
system codecs are licensed by Apple, and by Google or the device manufacturer, respectively for use on those
devices; AerioTV grants no additional patent license for H.264/AVC or HEVC/H.265
encoding or decoding.

Dolby, Dolby Digital, Dolby Digital Plus, Dolby TrueHD, DTS, DTS-HD and other
codec and format names are trademarks of their respective owners. AerioTV is
not affiliated with, endorsed by, or certified by any of them, and codec names
are used only to describe the formats the app can play.

### TMDB attribution

This product uses the TMDB API but is not endorsed or certified by TMDB.

Artwork and metadata come from [TMDB](https://www.themoviedb.org) under the
TMDB API Terms of Use. The TMDB logo is used per
[TMDB's logo and attribution guidance](https://www.themoviedb.org/about/logos-attribution).

## Support

To report bugs or request features, open an issue at [github.com/jonzey231/AerioTV/issues](https://github.com/jonzey231/AerioTV/issues).
