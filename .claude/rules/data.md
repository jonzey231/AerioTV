---
paths:
  - "Networking/**"
  - "Models/**"
  - "App/AerioApp.swift"
  - "App/DebugLogger.swift"
  - "Shared/KeychainHelper.swift"
---
# Data, network and credentials

- A new stored property on a SwiftData model needs a default on its own line, or be optional. The app stops
  at launch when the store cannot open. Never remove a property: old unused ones stay for that reason.
- Copy what you need from a model before the first `await`, and check `isGone` after it. Reading a stored
  property of a deleted row crashes.
- Guide, library and sync files go under `AppCacheDirectory`. On tvOS that is Caches, which the system may
  empty, even while the app runs. Keep nothing there that cannot be fetched or built again.
- Secrets live in the Keychain through `KeychainHelper`. Nil means absent or not readable. Clear the copy in
  memory only after the local save worked. `effectiveApiKey` can be the active profile's key: when saving
  the playlist's own key use `baseApiKey`.
- Dispatcharr calls go through the request gate (`DispatcharrRequestGate`). It holds a refused key and waits
  out a 429. Going around it can lock out the whole home: 10 bad keys a minute block the address.
- Do not lean on `DebugLogger` to clean a line: it only hides what it recognises. Log counts and kinds, never a whole URL, a key, or a response body.
- Playlist text is untrusted: URLs may be broken, use other schemes, or carry sign-ins. No forced unwrap.
- Keep the status code in errors. A 2xx with an empty body is an error, not an empty playlist.
