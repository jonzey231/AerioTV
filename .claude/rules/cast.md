---
paths:
  - "App/AerioCastController.swift"
  - "App/AirPlay*.swift"
  - "App/Cast*.swift"
  - "App/TSLAN*.swift"
  - "App/LiveFMP4Remuxer.swift"
  - "App/MultiviewComposit*.swift"
  - "App/RemoteSessionNowPlaying.swift"
  - "Networking/CastHLSProxy/**"
---
# Cast and AirPlay

- In AirPlay video the receiver fetches the URL itself. A 127.0.0.1 address can never work: it needs the LAN
  address. `AirPlayMidPlayHold` keeps external playback off until the LAN item is in.
- Only external playback on the player proves that the receiver has the stream. A route change does not. A
  buffering receiver drops it for a while, so check whether it still fetches before ending the session.
- LAN addresses carry a session token (`LANStreamToken`); without it the answer is 404. Keep it that way.
- Receivers differ. Apple takes HEVC in fMP4 and AC-3. A Roku failed on fMP4 and on AC-3 in this app's
  tests, so it gets TS with AAC stereo. A receiver not identified yet starts on the Apple HEVC form, and
  `replanIfNeeded` corrects it later. The working HEVC form is remembered per model.
- `CastFMP4Remuxer` and `LiveFMP4Remuxer` are kept apart on purpose. The first must match the Android app.
- A pick under Google Cast is a plain cast. Only "AerioTV on TV" starts the TV app. The words in
  `CastLaunchIntent` are shared with Android and must not change.
- The phone stays the server for a cast or AirPlay stream: hold `BackgroundKeepalive`, and release it on
  every way a session can end. Local freeze checks stand down while a receiver plays.
- Pure files here are compiled alone by the test scripts: no singletons or app types in them.
