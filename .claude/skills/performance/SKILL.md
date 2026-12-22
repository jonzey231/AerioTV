---
name: performance
description: Measure, limit and protect performance - exact request counts, growth checks, and the before/after table for a PR. Use for any change to start-up, a screen, scrolling, a title page, playback start or a refresh, when a performance test fails, or when adding a limit.
---
# Performance

Background and rules: `docs/Performance.md`. This skill is how to work with it.

## Before you change anything
Run the checks on the untouched code and keep what they print. These are your "before" numbers:
```bash
zsh Scripts/performance-tests/run.sh
zsh Scripts/media-server-tests/run.sh
```
Both need macOS with Xcode. With no Mac at hand, say in the pull request that they were not run, or
run them on a Mac in CI.

## After
Run the same commands. Then:
- **A request count failed**: the message shows what was expected and what was sent. Reuse, batch or
  move the extra requests off the path. Change the number only when the extra work is the point of the
  change, and say why in the pull request.
- **Growth failed**: four times the data took more than eight times as long. Look for a loop inside a
  loop, or a search through an array where a set or dictionary would do. The test times a near miss
  again by itself, so a failure is seldom noise.
- **"Too quick to measure"**: the job did nothing, or its list is too short. Fix the case.
- **Guidance failed** (`python Scripts/guidance-tests/check_guidance.py`, no Mac needed): a doc, rule,
  skill or agent names something that moved. Fix the guidance.

## Adding protection for a new path
1. **Requests to a media server**: add a case to `Scripts/media-server-tests/PerformanceBudgetTests.swift`
   and compare the exact counts. Test a second read with nothing changed.
2. **Work on a long list**: add a case to `Scripts/performance-tests/main.swift`, and its source file to
   `Scripts/performance-tests/run.sh`. Build the list outside the job and check the job's answer.
   Logic that needs the app's singletons is moved into a file that does not, then tested.
3. **Prove it**: break the code on purpose (ask twice, search an array in the loop), see the test fail,
   and put the code back.

## What a person feels
Start-up, frames and memory need Instruments on a device or a simulator, comparing two builds in turns
on one machine. Never use someone's own Apple TV unless they say so.

## PR table
| Path | Before | After |
|---|---:|---:|
| case | number | number |

Say what was not measured, such as frame times on a device, rather than leaving it out.
