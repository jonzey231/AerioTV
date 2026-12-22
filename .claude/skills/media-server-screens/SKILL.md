---
name: media-server-screens
description: The rules for anything people see of media servers - title pages, badges, play and request buttons, server names, settings and setup steps, loading, empty and error states, focus on Apple TV, and wording shared with the Android and Roku apps. Use before adding or changing any screen, row, button, badge or text about Plex, Emby, Jellyfin or requests, on iPhone, iPad or Apple TV.
---
# Media server screens

Facts and names are in `docs/MediaServers.md` sections 5a and 7. This is how to work with them.

## Before you change what people see

1. Make a mockup: the screen now and as proposed, iPhone and Apple TV, with one server and with
   several, and the exact words. Show the maintainer and wait for a yes. No answer is not a yes.
2. A fix that brings a screen back to what these rules say needs no mockup. Say that it is one.
3. Do not add, move or restyle rows, tabs or buttons that were not part of the ask. A new server type
   adds badges, play buttons and settings rows, nothing else.

## Title pages

- One title, one look. Playlist and server-only titles share `VODDetailView`; a server title opens
  as `ServerTitleItems.item(_:)` (pushed) or in `ServerTitlePage` (a sheet). Only request-server
  titles have their own page, `SeerrTitleView`. Do not add another, and do not copy a part from one
  to the other. Server-only marks go to the server, never to local progress or sync.
- Change the shared top in `Features/MediaServer/TitleDetailHeader.swift`; `DetailPlay` and
  `DetailAction` are how a page fills it in.
- A new way to open a title tries the playlist's copy, then the server's, then the request page.
- A page opened from a sheet closes it before the next one opens (`PlaylistLookup.closing(_:)`), and an
  action that follows a closing sheet or menu waits for it, as the shared parts do.
- After playback the page reads the server again, so the next episode and progress move.

## Names, badges and buttons

| Set up | "The server" is called | Play buttons |
|---|---|---|
| Nothing | Not mentioned. No badge | "Play", "Resume" |
| One server | Its name: "On Plex" | "Play from Plex" beside the playlist's own |
| Several | "Media Server" in badges and shared text | One per server, each with its own name, in label order |

- Take words from `ServerNaming`, `SourceBadge`, `DetailCopy`, `ContinueLabels`, `PlaySourceLabel`
  and `ServerRef.label(of:)`. Do not write a server's name in a view.
- "Resume" only when it continues part way, and then with the time left. A show's button names the
  episode, and every button names the same one.
- A new badge text needs a color in `BadgeKind.of(_:)` and in `BadgeTone`, or it is grey.
- Request buttons, rows and search results only behind `mayRequest`. "Request" becomes "Get on Plex"
  when the title already plays from somewhere.

## States

Design each one, for one server and for a server among several:

| State | What to show |
|---|---|
| Nothing connected | Exactly what the app showed without this feature |
| Loading, nothing yet | A spinner, and on TV something that can hold focus |
| Loading again | What was there. Never clear first |
| Has none | A row disappears; a page says so (`MediaServerCopy.nothingHere`) |
| No answer | What was there, or a sentence that names the server and a Retry |
| Sign-in needed again | A sentence and a way to do it, in Settings |
| Still working | The button says so and does not fire twice |

`VODDetailView` shows the pattern for server titles: `serverEpisodesFailed` and its Retry
(`serverEpisodesRetry`), which calls `retryServer(of:)` first so the server is asked at once.

A failed action says so where it was pressed. Do not hide it.

## iPhone and iPad

- Round action buttons, at most four, then More (`DetailLayout.phoneSlots`). Long names must wrap or shorten.
- Check large text, light and dark theme, and the widths of iPad.

## Apple TV

- Something can always take focus, in every state above. With nothing to press, the status line takes it, as
  `SeerrTitleView` does.
- A button that goes away while focused takes focus with it. Move focus first, or keep the button and
  change what it says, as `SeasonShortcut` does.
- Rows of buttons use `focusSection()`, so Up and Down reach them. The first focus is a play
  button. More goes in the More menu.
- Menu goes back one step. Test the way back from the player and from each sheet.
- Little typing: codes and links are entered on a phone.
- No hover text, no long press as the only way to something.

## Speed

Per card only read what is already in memory: `libraryBadge(_:)` through `plexCopyIndex(isMovie:)`. No
request, library search or sort in a `body`. Sort once per change, off the main thread, as
`PlexBrowseView` does.

## Words

Plain, short, sentence case for messages and title case for buttons, as the screens around it.
Say what happened and what to do. Words for this feature live in the copy enums, not in views, so
tests can hold them and the Android and Roku apps can match. A changed word is a change in three
apps: run the media-server-parity agent and list it in the pull request.

## Showing it

Screenshots in the pull request: iPhone and Apple TV, before and after, with made-up servers and
titles. Without a Mac you cannot take them. Say so, and list what to look at. Never describe how it
looks as if you had seen it.
