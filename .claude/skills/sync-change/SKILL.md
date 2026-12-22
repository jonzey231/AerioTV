---
name: sync-change
description: Steps for changing anything that syncs between devices - a new synced setting, a new field or category, merge or deletion rules, iCloud, Dispatcharr Sync, playlists or sign-ins - so that older apps, other devices and the Android app keep working. Use before editing sync code, a synced setting's name or values, or the sync schema document.
---
# Changing something that syncs

Read the parts of `docs/DispatcharrSyncSchema.md` you touch: section 3 for the envelope, 4 for each category,
6 for merging, 10a for iCloud and Dispatcharr Sync together.

## Decide first

1. Should it sync at all? Things of one device do not: buffer, network, display, storage, debug settings,
   Guide Days. Section 2 has the list with reasons.
2. Which way? Dispatcharr Sync serves Dispatcharr playlists. iCloud serves the rest, and playlists and
   sign-ins always. Most settings need both.
3. What does an app that is one version older do with it? And one that is newer?

## Where it goes

| Change | Edit |
|---|---|
| A plain setting, iCloud | Its key in `SyncItemCatalog` in `Shared/SyncFlags.swift`. Comments that name "syncBoolKeys" are old |
| The same, Dispatcharr Sync | Section 4.9, `DsyncSettingsMap`, `DsyncSettingsValidator`. Unmapped names still travel untouched |
| A playlist field | `serializeRecord` and `deserialize` in `SyncManager`, `SyncedServer`, `mergeRemoteServers` in `App/AerioApp.swift` |
| A password or key | Keychain only: `saveCredentialsSynced(for:)`, `CredentialSyncRule`, `CredentialPushRule` |
| A list of rows | Row format and merge in `DsyncSchema.swift`, iCloud merge in `SyncRules.swift`, store access in `DsyncLocal` |
| A decision (when, who wins) | `DsyncManagerRules.swift` or `SyncRules.swift`, not the manager, so that a test can run it |

A new playlist field needs a value for "the sender did not say", as `vodEnabled` in `SyncedServer` has. A
plain default there overwrites the receiver's own choice when an older app sends the record.

## Rules for the format

- Add only. An optional field, or a new place at the end of a row, keeps the version. A changed meaning or
  type raises `schemaVersion`, and then older apps skip the whole key: avoid it.
- Unknown fields, settings and categories go back as they came. Numbers keep the text they came with
  (`DsyncJSON`). Whole numbers only, except in settings.
- Stored names and values never change. Need a new one? Write the new, still read the old.
- Limits: 128 KiB a key and 32 KiB on older servers, depth 8. On a 413 only the lists named in section 8
  are cut. Raw copies are files, since tvOS limits UserDefaults, and may vanish: then read again.
- Log counts and names, never values.

## Cases that went wrong before

- Data saved now, used later under other conditions: another profile, another server address, sync turned
  off, catalog not loaded, a clear on another device. Say for each what happens. A change of address drops
  the saved server copy; local data stays.
- An empty server copy at the first read must not erase what the device has: the device seeds it.
- A list whose ids cannot be translated yet is not sent as empty. It waits (`DsyncReadiness`), or rows are
  held (`DsyncHeldStore`).
- Two devices with different rows must settle. A push that starts another push on the other side is a loop:
  equal data must send nothing.
- Applying a pulled value triggers the same observers as a user's change. Do not stamp it as a new change.
- A change waiting to be sent must not be overwritten by a pull, and a stale device must not win by pushing
  late. The change time decides.
- After Credentials are cleared, a restart must not upload the sign-ins again (`CredentialLaunchCopyRule`).
- An older app deletes a row by leaving it out, and ignores deletion times. `LaneMerge` handles both.

## Finish

1. Write the document first: field, type, who writes, what a reader does without it. Copy the same bytes to
   the Android repo, or name that as open work. Say if the Android code does not do it yet.
2. Tests: sync-tests for iCloud rules, dsync-tests for the shared format. Cover an older sender, a newer
   sender, a deletion, equal times, a second run that changes nothing, and a first read of an empty copy.
3. Settings text and the README row, if the person sees a difference.
4. Two real devices are the only full proof. Without them say that it was not tried between devices.
