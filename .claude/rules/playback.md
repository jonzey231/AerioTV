---
paths:
  - "App/TSHLS*.swift"
  - "App/MKVFMP4Remuxer.swift"
  - "App/Playback*.swift"
  - "App/Player*.swift"
  - "App/NowPlayingBridge.swift"
  - "App/HeadlessPlaybackController.swift"
  - "Features/Multiview/**"
  - "Shared/PlayerSession.swift"
  - "Shared/AudioSessionRefCount.swift"
  - "Networking/StreamingAPIs.swift"
  - "Networking/PlayerRelayPolicy.swift"
---
# Playback

- `PlayerSession` owns what plays. One live channel is one tile in the same container as Multiview, so test
  one stream and several. The engine is AVPlayer. mpv needs `PlaybackFeatureFlags.mpvEngineEnabled`, off by
  default; some older header comments still call it the fallback.
- A server counts every open GET. Before opening the same channel again, wait for the old one with
  `LiveConnectionRegistry` `waitForRelease` or `waitForClosing`, never on the main thread. No extra probes.
- Teardown uses the session's own saved values, not the view's current URL or item: the view may already
  show the next channel. Closures made in a view struct hold old values.
- Read a 503 body before acting. A limit (`LiveStopNotice`) stops and waits for Retry. "Stopping" retries
  the same URL. Only other explained 503s may change stream, and that moves everyone watching the channel.
- Never give AVPlayer sign-in headers for another host: it sends them on after a redirect. Go through
  `PlayerRelay`. `RedirectAuthPolicy` allows the sign-in on the same host and port only.
- On screen: only `PlaybackFailure` text. Raw errors, addresses and server HTML go to the log.
  `displayableServerReason(_:)` decides which server words may be shown.
- In the background the local servers stop with the app. Only a `BackgroundKeepalive` holder (AirPlay, Cast,
  CarPlay) keeps them. Change the audio session through `AudioSessionRefCount` only.
- Kept Live channels hold real connections. Release them on every path that needs the server's last slot.
