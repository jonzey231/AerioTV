# M3U `#EXTINF` attribute scanner

## What changed

`M3UParser.parseExtINF` ran an `NSRegularExpression` over every `#EXTINF` line: it bridged the
line to `NSString`, then allocated an `NSTextCheckingResult` and two substrings per attribute.
A 292,000-row Xtream panel playlist (53k live + 194k VOD + 45k series) pays that 292,000 times.
`M3UAttributeScanner` (same file, between `BEGIN`/`END M3UAttributeScanner` markers) reads the
line's UTF-8 bytes once and builds the same dictionary.

## It returns exactly what the regex returned

`([\w-]+)="([^"]*)"` is ICU `\w` (Unicode letters and digits) and `String.lastIndex(of: ",")` is
Character-based, so a naive byte scan would differ on non-ASCII text. The scanner therefore hands
a line back to the original regex path when:

- a key sits next to non-ASCII (`é="x"`, `😀abc="x"`, CJK keys), because only ICU knows which
  of those characters are `\w`; or
- the comma is followed by a non-ASCII byte, because it may fuse with a combining mark into one
  Character.

Everything else (ASCII keys, any non-ASCII inside values or names) takes the fast path; names are
still trimmed with `trimmingCharacters(in: .whitespaces)`, so NBSP padding behaves as before.

`Scripts/m3u-parser-tests` compiles the shipping scanner block together with the ORIGINAL regex
implementation (kept in `main.swift` as the reference) and asserts identical dictionaries on 31
hand-written edge cases and 300,000 randomized lines (seeded; ASCII, accents, CJK, emoji,
NBSP, combining marks, unterminated quotes, duplicate keys):

```bash
Scripts/m3u-parser-tests/run.sh           # correctness, ~seconds
Scripts/m3u-parser-tests/run.sh --bench   # also times old vs new
```

## Measured

Attribute parsing only (the scanner replaces nothing else), median of 5, Swift 6.0.3 on Linux,
`-O`, x86-64 container. swift-corelibs Foundation's regex is slower than Apple's, so the gain on
an Apple TV is likely smaller; run `--bench` on a Mac for the real figure.

| fixture | regex | scanner |
|---|---:|---:|
| 5,000-channel playlist | 93 ms | 12 ms (-87%) |
| Xtream panel, 292,000 rows | 4,103 ms | 799 ms (-81%) |

## Not changed

The rest of `parseFile` (the per-byte line loop, a `String` per line, a dictionary and an
`M3UChannel` per row) is the next-largest cost and was left alone.

## Not verified here

There is no macOS or Xcode in this environment, so the project itself was not built. The scanner
block was compiled and run standalone under Swift 6 language mode; `PlaylistParsers.swift` was
edited in one place (`parseExtINF` now forwards to the scanner) and no file was added, so
`project.pbxproj` is untouched.
