---
name: guide-debugging
description: Finds the cause of a Live TV guide or channel list problem from what a person sees - missing, wrong or old programmes, channels missing, doubled or in the wrong order, a slow first screen, a guide that empties or freezes, or focus that jumps on Apple TV. Has the log tags and how to prove a cause. Use with a report or log about the guide, before changing code.
---
# Finding a guide problem

Name the cause and show it before you write a fix.

## Ask first

Kind of playlist (Dispatcharr, Xtream, M3U); number of channels; Guide or List view; every channel, some, or
one; past, now or later days; Guide Days setting; does it stay after a restart (then it is stored); is it
right in the server's own guide; Apple TV or iPhone; the log from the start of the app.

## Symptoms

| Seen | Likely cause | Look at |
|---|---|---|
| No programmes on some channels | No match: id differs, only a number, or EPG linked by the server to another id | `channelMatchKeys`, `mergeGridPrograms`, `fetchXMLTVFromURL` |
| Right in Guide, missing in List | Other matching code in the channel load: by tvg-id only, not by number | `fetchM3U` in `Features/Home/HomeView.swift` |
| No artwork from an M3U or Xtream guide | The XMLTV reader does not read `icon`; only Dispatcharr's own guide gives it | `ParsedEPGProgram`, `posterURL` |
| Another channel's programmes | Two channels with one tvg-id or number; Xtream id used without its server | `ChannelDisplayItem`, `serverID` on `EPGProgram` |
| Programmes of the last playlist | Late answer kept after a switch | `displayedServerID`, `commitPrograms` |
| Empty hours in the past or far ahead | Outside the days in memory, outside Guide Days, or a history limit for large lists | `ensureResidentRange`, `epgRetentionDays`, `largePlaylistChannels` |
| A day stays empty | Marked read, but its rows are gone or were never stored | `EPGGridCoverage`, `invalidateCache()` |
| Old title or time stays | A duplicate slot keeps the stored title and times; only missing details are filled | `mergeProgramInto`, `replaceExisting` |
| Old guide after hours | Refresh held by playback or by a low-memory Apple TV; age looks fresh | `isEPGStale(olderThan:)`, `AppSettleGate` |
| Same fetch at each launch | Result of a background fetch not stored, or saved ids no longer in the channel list | `saveToCache`, `runChannelServerTaskBody` |
| No guide until restart | Fallback given up for this run after a refusal | `xmltvRefused`, `xtreamFallbackExhausted`, `resetEPGRefusalLatches` |
| Wrong channel order | Playlist order against numbers; Dispatcharr behind Xtream renumbers decimals | `sortChannels`, `dispatcharrXCNumbering` |
| Channels missing | Hidden group, profile limits, exact double removed | `sortChannels`, `rowKey`, `fetchDispatcharr` |
| Favorites lost after a playlist change | New stream URL makes a new id | `stableChannelID(forStreamURL:)` |
| Slow first screen | Cache load, large publish, or channels still loading | `loadFromCache`, `commitPrograms`, PUBLISH and HANG lines |
| App killed with a big list | Whole text or whole guide held in memory | `M3UParser.parseFile(at:)`, `saveToCache` batches |
| Thin unreadable cells | Programmes under 30 seconds or with end before start | `drawableOnly(_:)` |
| No colours | The Dispatcharr grid has no categories; they come later from another call | EPG-ENRICH lines, `reapplyEnrichedCategories` |
| Focus jumps or is lost on Apple TV | Two writers, a redraw per move, or a jump that ignores a new press | see Focus |

## Log tags

Tags are in square brackets, except lines that begin with an icon and the word GuideStore or EPG.

| Tag | Tells |
|---|---|
| Orchestrator | Launch steps with times: channels, cache, guide fetch |
| STARTUP, SETTLE | Refresh planned, skipped or held, and why |
| PUBLISH | Size and time of guide updates and writes |
| GuideStore lines | Cache age, rows saved or loaded, "DISCARDED" and "REJECTED" results |
| EPG-ENRICH | Categories fetched after the guide |
| PULL, REFRESH | Pull to refresh; refresh after a long time away |
| GuideFocus, FOCUS, PRESS | Where focus was sent, and the remote presses |
| HANG, SLOW, MEM | Main thread blocked, slow blocks, memory |

## Focus on Apple TV

- After the player closes, `NowPlayingManager.beginGuideRefocusHold()` and the `forceGuideFocus` notice send
  focus back to `lastPlayedChannelID`. Guide and List each have their own handler: check both.
- A jump must be the only writer. It stops when the person presses an arrow (`jumpYieldsToUser`,
  `assertJumpFocus`). A second fix that also sets focus later makes it worse.
- A press handler runs after the system has moved focus. Only `GuideArrowFocusVeto` can refuse the move.
- A State write on each move redrew the whole grid: over 1.2 seconds blocked for two presses. Use
  `GuideFocusScratch` for values that only handlers read.

## Proving it

1. Follow one channel: its keys, the programme's channel id as the server sent it, the row in the store.
2. Find where it is lost: server answer, match, store, load from cache, days in memory, or drawing.
3. Decide if it is stored. Clearing data hides the cause, so read first.
4. Test the pure part when there is one (verify skill). Matching in `GuideStore` has no script: move
   the rule to its own file with a test, or say that it was only read.
5. For speed, give PUBLISH and HANG times before and after, on the same device and list.

## Tried and rejected

- Dispatcharr's XMLTV output as a source: closed outside the local network by default, answers 403.
- One request per channel as an endless fallback: 5,374 requests in one session. It now gives up.
- Clearing the guide before a refresh: a failed refresh then leaves nothing. Keep the old one.
- Letting an empty server day erase a stored day.
