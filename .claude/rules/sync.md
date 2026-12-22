---
paths:
  - "Shared/Sync*.swift"
  - "Shared/Dsync/**"
  - "Shared/Profiles/**"
  - "docs/DispatcharrSyncSchema.md"
---
# Sync

Start a change with the sync-change skill.

- Two clouds: iCloud key-value store (`SyncManager`, `CloudSnapshotSync`) and Dispatcharr Sync
  (`DispatcharrSyncManager`). For a Dispatcharr playlist, `ownsCategory(_:)` says which one applies.
- Newest change wins, per item. Use the time of the change, never the time of the push. A device that has
  not read since launch may not write.
- A missing row deletes only when this device saw that row in the cloud before (`LaneMerge`). iCloud lists
  also carry deletion times, kept 90 days. In Dispatcharr Sync only `profiles` has them.
- Dispatcharr Sync replaces the whole value: read first, then send back every part you do not know.
- Empty, unreadable and "not loaded yet" are three different things. None of them is "the user has none".
- Never add a password or key field to the key-value store: `KVSSecretRule`, iCloud Keychain. The one
  user secret in plain Dispatcharr Sync is the TMDB key.
- Key-value store writes run on the main dispatch queue, and "synchronize" is never called: it deadlocks.
- `docs/DispatcharrSyncSchema.md` must be the same file in the Android repo.
