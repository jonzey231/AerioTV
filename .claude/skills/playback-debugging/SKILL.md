---
name: playback-debugging
description: Finds the cause of a playback problem from what a person sees - no picture, a slow start, freezing or buffering, a stream limit message, a 503, a channel that changes for others, black after returning to the app, sound without picture, or a cast or AirPlay session that fails. Has the log tags and how to prove a cause. Use with a report or log about Live TV, movies, catch-up, Multiview, Cast or AirPlay playback, before changing code.
---
# Finding a playback problem

Name the cause and show it before you write a fix.

## Ask first

Live, movie or catch-up; which kind of playlist; iPhone, iPad or Apple TV; one stream or Multiview; Cast or
AirPlay; every channel or one; does it play in another app at the same time; were others watching; the time
it happened; the log. The log setting must be on before the problem happens.

## Symptoms

| Seen | Likely cause | Look at |
|---|---|---|
| Stream limit message | Our old connection still open, a Kept Live channel, another device, or a true limit | `LiveConnectionRegistry`, `LiveChannelRetention`, `DispatcharrConnectionLimit`, `LiveStopNotice` |
| 503 on a quick return to a channel | The server is still stopping it. Same URL again is right; changing stream is wrong | `failOrFallback` in `App/TSHLSRemuxer.swift` |
| Other viewers' picture changed | Our app asked the server to change stream | `handle503Unavailable` and the FAILOVER lines |
| 404 on a channel that was fine | Channel list is old, its id was replaced | channel refresh, `dispatcharrStreamURLs(base:uuid:)` |
| 401 or a key message | Key held as refused, or the profile is held | `StreamKeyGate`, `DispatcharrRequestGate`, `Shared/Profiles/ProfileHostHold.swift` |
| Slow start | Waiting for the old connection, server start, first key frame, or buffer gate | TUNE lines from `TuneTimeline`, `ResumeGatePolicy` |
| Freezes every few seconds | Feed comes in bursts, or is slower than real time. These need opposite answers | HOLDBACK lines |
| Freezes, then restarts | A watchdog ended it; or the clock ran with no new frames | `AVPStallWatchdog`, AVP-FREEZE lines |
| Black after returning to the app | Pipeline is ended in background and must be rebuilt | `quiesceForBackground` |
| Black after a channel change | Teardown acted on the new channel's values | saved session keys, `LiveChannelRetention` |
| Sound, no picture | HEVC or HDR format, or an audio-only stream | TS-REMUX lines, `LiveFMP4Remuxer`, `AudioOnlySampleClock` |
| No start with a system proxy or VPN | Local address sent through the proxy | `HLSDelivery`, `PlayerRelay` |
| Nothing plays at launch | The PIN screen is up, by design | `PlayerSession.refusedByLaunchLock(_:)` |
| AirPlay: receiver shows one frame or nothing | It was given a local address, or a format it does not take | `AirPlayTileDelivery`, `AirPlayMidPlayHold`, `AirPlayReceiverResolver` |
| Cast: refused with a codec name | Receiver cannot play it and no conversion exists | `CastFMP4Remuxer`, `CastAudioTranscoder`, `CastVideoTranscoder` |
| Cast or AirPlay stops with the phone locked | Keepalive not held, or phone left Wi-Fi | `BackgroundKeepalive`, `CastHLSProxySession` |
| No picture in Multiview, single is fine | One connection for each tile; server limit | `MultiviewStore`, SINGLE-CONN lines |
| Sentence on screen does not match the log | Reason put in the wrong class | `PlaybackFailure.classify` |

## Log tags

Tags are printed in square brackets. Search for the channel start, then read forward.

| Tag | Tells |
|---|---|
| TUNE | Time from press to first frame, split in steps |
| SINGLE-CONN | Connections opened, closing, and waits for them |
| AVP-MV, AVP-STREAM | Tile life, retries, first frame, player errors |
| TS-REMUX, MKV-VOD | Input from the server, formats found, segments |
| LIMIT, RATE | Stopped for a limit, or a 429 |
| FAILOVER | Stream change asked for, and the result |
| AVP-WATCHDOG, AVP-FREEZE, AVP-NUDGE | Stall found, picture stands still, restart after buffering |
| HOLDBACK, AVP-HOLDBACK | Distance kept from live, and why it grew |
| AVP-RETAIN | Kept Live channels held and let go |
| AVP-NO-MPV | Final failure: the raw reason behind the sentence on screen |
| AVP-AIRPLAY, Cast, CAST-HLS, MV-CAST | Receiver sessions; MV-CAST is Multiview sent to a receiver |
| RELAY, KEEPALIVE | Local relay for players, background holders |
| HANG, MEM | Main thread blocked, memory use |

AVP-NO-MPV is an old name and does not mean that mpv was tried. Read a log
through and remove private details before you share it.

## Proving it

1. Order the lines by time for one channel. The first wrong line matters, not the last error.
2. Count connections: each open must have a close before the same channel opens again.
3. Compare feed speed with real time over a long span. A short span of a feed that comes in bursts looks slow.
4. Test a rule in its pure file (see the verify skill): `ResumeGatePolicy`, `PlaybackFailure`, the playlist
   and remuxer files. Put the values from the log in the test.
5. For the parts with no script, say which log line would show that the fix works.

## Tried and rejected

- A fixed 12 second limit on a stall: ended slow 4K movies that were still loading. Look at arriving bytes.
- A probe request before playing: a second connection on servers that allow one. `HLSCapabilityStore` only
  probes when idle.
- Leaving a refused key off a stream request: gives a plain 401 and hides the reason.
- Ending an AirPlay session when the route changes: a buffering receiver lost its session.
