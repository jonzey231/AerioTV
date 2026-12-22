---
name: media-server-change
description: Takes any media server change or fix (Plex, Emby, Jellyfin, Seerr, server badges, play buttons, watch state, setup sync) from request to a pull request that is ready. Start here for every feature, fix or refactor in this area, before opening code; it points to the other media server skills and agents.
---
# Making a media server change

## 1. Understand it first

1. Read the matching section of `docs/MediaServers.md`. Section 1 is the map and lists the files to
   search instead of reading whole.
2. A report of something wrong: use the media-server-debugging skill to find the cause. Write
   down the concrete case (which servers, which profile, what was pressed, what was seen).
3. Look at why the code is as it is: `git log -L` on the function, or `git log --oneline -15 -- <file>`.
   Commit bodies here explain decisions.
4. Look at how the Android app does it, if you have it. Most rules here were ported; a difference is
   either on purpose or the bug.

Then answer these. Any "yes" adds work below:

| Question | If yes |
|---|---|
| Will people see something different? | media-server-screens skill, and a mockup and a yes first |
| Is it a new server type? | add-media-server skill |
| Does it change something stored or synced? | `docs/MediaServers.md` sections 3 and 6, and a test with the old form |
| Does it touch watched, resume or next episode? | Section 5, both directions |
| Does it run on a refresh, a poll or per card? | Count its requests before and after |

## 2. Choose the layer

| The change is about | It goes in |
|---|---|
| What a server is asked, or a header | `Networking/MediaServer/`, that server's client |
| Reading an answer | `PlexParser`, `EmbyParser`, `JellyfinParser`, `SeerrParser`, or `MediaBrowserParser` for both Emby and Jellyfin |
| A decision (what wins, what is offered, what it says) | A file in `Shared/MediaServer/` that imports Foundation only |
| When something is read, or state for an account | `MediaServerManager` |
| Telling servers what was watched | `ServerWatch`; pairing with the playlist is `MediaPlaylistWatch` |
| How it looks | `Features/MediaServer/`, or `Features/VOD/` for the playlist's screens |

If a view or the manager is about to hold an `if` that could be wrong, move the decision to a rule file
so it can be tested. Fix a wrong rule where it is, not at one of its callers: `grep` for the others.

## 3. Test first

Use the media-server-mocks skill. Write the case that fails today, then the change. Always include:
no server, one server, and two servers with the same title; the server not answering; and for account
data, a profile switch while the answer is on its way.

`MediaServerManager`, `MediaPlaylistWatch`, the player and views are not in the test build. For those,
trace the case by hand and write in the pull request what a person has to try.

## 4. Check

These run on any machine (use `python3` on a Mac):

```
python Scripts/media-server-tests/server_marks_guard.py .
python Scripts/guidance-tests/check_guidance.py
git diff --check
```

These need a Mac with Xcode:

```
zsh Scripts/media-server-tests/run.sh
zsh Scripts/dsync-tests/run.sh
zsh Scripts/sync-tests/run.sh
```

Run the last two when sync changed, and build the app for iOS and tvOS. Where CI is
set up it runs these too; `git ls-files .github/workflows` shows whether this checkout has any.

**Without a Mac nothing has been compiled.** Read your Swift again with that in mind: every call site
of a changed signature (`grep` for it), `switch` statements over an enum you extended, labels,
imports, `#if os(tvOS)` branches, actor isolation and `Sendable`. A new Swift file
must be listed in `Aerio.xcodeproj/project.pbxproj`: look at how a neighbor is, with one file
reference, one group entry and a build entry for each of the two app targets. Then say "not compiled"
and do not call it done until a Mac or CI has built it.

## 5. Review

1. Run the media-server-reviewer agent on the diff. Check each finding yourself, fix the real ones,
   and run it again after a large fix.
2. Run the media-server-parity agent when behavior, words, stored or synced data, or a shared cases file
   changed. Give it the paths of the Android and Roku checkouts.

## 6. Siblings and docs

- A shared cases file (`title-match-cases.json`, `sync-cases.json`) changes in all three repos.
- What Android or Roku still needs goes in the pull request, as a list.
- `docs/MediaServers.md` changes with the code; `docs/DispatcharrSyncSchema.md` too when synced data did.
  The rule and the skills only when a rule changed.

## 7. The pull request

Commit, push and open it only when asked to. Small and about one thing, in plain words:

- What was wrong or missing, as a person would see it, and what happens now.
- How it was checked: which scripts ran and their result, and what did not run ("not compiled here",
  "not tried on an Apple TV").
- Screenshots of a visible change, iPhone and Apple TV, or a line saying there are none yet.
- For a speed change, numbers before and after, or "not measured".
- What was left alone on purpose, and what the sibling apps need.
- No tokens, addresses, server names or personal details, in text, logs or screenshots.
