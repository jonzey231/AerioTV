---
paths:
  - "App/**"
  - "Features/**"
  - "Models/**"
  - "Networking/**"
  - "Shared/**"
  - "Scripts/performance-tests/**"
---
# Performance

`docs/Performance.md` says how performance is held. The test scripts enforce it; these rules keep a
change from fighting them.

- Nothing gets slower. Fix the cause of a failed limit; never raise a number, loosen the growth limit
  or drop a case to make a change pass. An intended cost needs the number and the reason in the pull
  request.
- A path people wait on (start, opening a screen, scrolling, a title, Play, a refresh) gets an exact
  limit on its requests in the same change.
- Nothing is asked before sign-in or setup. A second open of a screen reuses what the first read.
- Work grows with the data in pages, never a request or a save per row; an unchanged refresh writes
  nothing.
- No disk, network, parsing or large sort on the main actor. Do it off the main actor and hand the
  result over once.
- A view's `body`, a row and a tile only read what is ready: no formatter, regular expression, sort,
  filter or image decode there. Large collections are not copied into view state per change.
- State is read as low in the tree as it can be, so one row changing does not redraw the screen.
- Use the performance-reviewer agent on any diff touching a path above, and put the before and after
  table in the pull request.
