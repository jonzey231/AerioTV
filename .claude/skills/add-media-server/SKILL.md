---
name: add-media-server
description: Checklist for adding another kind of media server beside Plex, Emby and Jellyfin, or for adding a missing capability to one of them (favorites, intro markers, sign-in by code). Use when asked to support a new server type in this app. Not for a second server of a kind that is already supported.
---
# Adding a server type

Read `docs/MediaServers.md` sections 2, 3, 6 and 8 first, then how Jellyfin was added: its files are
the smallest complete example. `git log --oneline --grep=Jellyfin` shows the order it went in.

The goal: with the new kind signed in, every screen works through `MediaServerSession`, and nothing
changes for a home without it.

## 0. Before writing code

- Get the server's own API documentation and real answers, from an official test image or its
  source. Write down the versions. Do not build from another client's code alone.
- Answer: how does it sign in, on a TV too? Does a second sign-in end the first? Which header takes
  the token, for files, playlists, segments and images as well? What are its units of time? Does a
  start and stop make a session? How is a conversion started and ended? Does it give TMDB ids?
- Agree with the maintainer on the settings wording and the setup step (mockup), and on what the
  Android and Roku apps do: the stored names below must be the same in all three.

## 1. The kind

- [ ] A case in `ServerKind` with its label and stored `id`. The id is permanent: it is in keys, Keychain
      names, config fields and sync parts. Then follow every `switch` and every use of `userKinds`.
- [ ] With users on the server itself, it belongs in `ServerKind.userKinds`. `MediaServerSecretKey`, `SharedSetup`
      parts, config fields and names then follow from the id.
- [ ] The three bodies that name kinds directly in `MediaServerManager`: `signInModel(_:)`, `reach(_:)`,
      `userSession(_:tag:)`. The sign-in views below
      and `SeerrConnector` name kinds too. Search the repo for `.jellyfin` to find every place.

## 2. Talking to it

- [ ] Fixtures first, in a folder of their own beside `Scripts/media-server-tests/fixtures/jellyfin`, with a README:
      each file's call, the server version, and what is not confirmed. Made-up ids and tokens.
- [ ] A client in `Networking/MediaServer/` over `MediaTransport`, conforming to `UserServerClient`. Token
      in headers only. Paging. A short timeout for the reachability question.
- [ ] A parser beside the others. Nil for an unreadable body, bad rows skipped, units converted here.
      Reuse `MediaBrowserParser` only for a server that really shares that format.
- [ ] A session type that conforms to `MediaServerSession`, and to `PlaySessionServer` if it wants a
      start, progress and stop.
- [ ] `fixFor`, `transcodeURL` and the end of a conversion. Next Up and Resume without doubles.
- [ ] New secret headers or fields in `DebugLogger.sanitize(_:)`.
- [ ] New files in `Aerio.xcodeproj/project.pbxproj`, for both app targets.

## 3. Signing in

- [ ] A model that extends `ServerSignInModel`, with its words in a copy enum. Password sent once, never kept.
      Codes stop being polled when the page closes.
- [ ] `MediaServerSettingsView`, `ServerSignInRows` and `MediaServerSetupStepView` show it, on iOS and tvOS.
- [ ] Sign out: only this server's titles go, its request server connection goes, other profiles keep
      theirs.

## 4. Sharing

- [ ] A setup part with no secrets and an account part in the accounts category, from `SharedSetup.part(_:)`
      and `SharedSetup.accountPart(_:)`. Existing parts unchanged.
- [ ] iCloud Keychain key from the label (`iCloudKey`). Sign-ins only with credential sync on.
- [ ] An older app ignores all of it: cases in `sync-cases.json`, in all three repos.
- [ ] `docs/DispatcharrSyncSchema.md` sections 4.14 and 4.15.

## 5. What people see

- [ ] Badges and play buttons need no new code if names come from `ServerNaming` and `ServerRef.label(of:)`.
      Check `BadgeKind.of(_:)` still finds the new name.
- [ ] No new rows, tabs or pages. media-server-screens skill.
- [ ] The request server: can it sign in with this kind's account? If so `SeerrConnector`, and
      `config` `seerrKind`.

## 6. Tests

- [ ] Client, parser, session and sign-in tests, as `Scripts/media-server-tests/JellyfinTests.swift` and
      `Scripts/media-server-tests/JellyfinSignInTests.swift` do. Every new source and test file in
      `Scripts/media-server-tests/run.sh`.
- [ ] `Scripts/media-server-tests/ServerMixTests.swift` picks up a new `ServerKind` by itself; its count of mixes
      changes, and must.
- [ ] Coverage stays above the bar without adding to `NOT_BUILT`.
- [ ] Two servers side by side with the same title, one of them off.
- [ ] One refresh of the new server makes no more requests than Jellyfin's.

## 7. Finish

- [ ] A section like 7b in `docs/MediaServers.md`, the map, and known limits.
- [ ] Tried against a real server of the oldest and newest supported version, or the pull request
      says it was not.
- [ ] Follow the media-server-change skill for checks, review agents and the pull request.
