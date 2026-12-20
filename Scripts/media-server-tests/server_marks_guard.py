#!/usr/bin/env python3
"""Server-only marks never leave this device.

A title only the media server has (a stand-in with ServerOnlyMarks.standInServerID, id "plexlib:..."
or "plex:...") can carry a watchlist or hidden mark. Apps without the media server feature read the
watchlist and hidden-title rows of iCloud, cloud snapshots and Dispatcharr Sync and would show such a
title as a blank tile, and applying an older device's list must never delete it here. So every sync
function that reads or writes the watchlist or hidden titles must go through ServerOnlyMarks
(Shared/MediaServer/MediaState.swift), directly or through a helper that does.

Fails (exit 1) when a sync function touches the raw stores without that checkpoint. Run from
Scripts/media-server-tests (run.sh does); pass a repo root to check another tree.
"""
import re
import sys
from pathlib import Path

CHECKPOINT = "ServerOnlyMarks."
# Reading or writing the watchlist or hidden-title stores directly.
RAW = [re.compile(p) for p in (
    r"\bFetchDescriptor<WatchlistEntry>",
    r"\bWatchlistEntry\(",
    r"\bHiddenVODStore\.shared\.entries\b",
    r"\bHiddenVODStore\.shared\.setHidden\(",
)]
# The stores' own sync entry points, each of which must take the checkpoint itself.
STORE_SYNC = {"syncBlob": 2, "mergeSyncBlob": 1, "mergeRemote": 1, "replaceWithRemote": 1}


def strip(text):
    """Code only: comments and string literal contents removed, so braces and names in them do not count."""
    text = re.sub(r'"""[\s\S]*?"""', '""', text)
    text = re.sub(r'"(?:\\.|[^"\\\n])*"', '""', text)
    text = re.sub(r"/\*[\s\S]*?\*/", "", text)
    return re.sub(r"//[^\n]*", "", text)


def functions(text):
    """(name, body) for every func, nested ones included, by brace matching."""
    out = []
    for m in re.finditer(r"\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)", text):
        start = text.find("{", m.end())
        if start < 0:
            continue
        depth = 0
        for i in range(start, len(text)):
            if text[i] == "{":
                depth += 1
            elif text[i] == "}":
                depth -= 1
                if depth == 0:
                    out.append((m.group(1), text[start:i + 1]))
                    break
    return out


def check_sync_file(path, gaps):
    funcs = functions(strip(path.read_text(encoding="utf-8")))
    guarded = {name for name, body in funcs if CHECKPOINT in body}
    for name, body in funcs:
        if not any(raw.search(body) for raw in RAW) or CHECKPOINT in body:
            continue
        if any(re.search(r"\b" + re.escape(g) + r"\s*\(", body) for g in guarded if g != name):
            continue
        gaps.append(f"{path}: {name} reads or writes the watchlist or hidden titles without ServerOnlyMarks")
    return len(funcs)


def check_stores(path, gaps):
    funcs = functions(strip(path.read_text(encoding="utf-8")))
    for name, count in STORE_SYNC.items():
        bodies = [body for n, body in funcs if n == name]
        if len(bodies) != count:
            gaps.append(f"{path}: expected {count} {name} function(s), found {len(bodies)}; update the guard")
        for body in bodies:
            if CHECKPOINT not in body:
                gaps.append(f"{path}: {name} syncs the watchlist or hidden titles without ServerOnlyMarks")


def self_test():
    gaps = []
    sample = strip('func a() { let r = ctx.fetch(FetchDescriptor<WatchlistEntry>()) } // FetchDescriptor<WatchlistEntry>\n'
                   'func b() { let r = ServerOnlyMarks.shareable(x) ; WatchlistEntry(vodID: "{") }\n'
                   'func c() { for e in b() { HiddenVODStore.shared.setHidden(true) } }\n'
                   'func d() { let s = "FetchDescriptor<WatchlistEntry>" }\n')
    names = dict(functions(sample))
    assert set(names) == {"a", "b", "c", "d"}, names
    tmp = Path(__file__).with_name(".server_marks_guard_selftest.swift")
    tmp.write_text(sample, encoding="utf-8")
    try:
        check_sync_file(tmp, gaps)
    finally:
        tmp.unlink()
    assert [g.split(": ")[1] for g in gaps] == ["a reads or writes the watchlist or hidden titles without ServerOnlyMarks"], gaps


def main():
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path("../..")
    self_test()
    gaps = []
    sync_files = [root / "Shared/SyncManager.swift", *sorted((root / "Shared/Dsync").glob("*.swift"))]
    missing = [str(p) for p in sync_files if not p.exists()]
    if missing or len(sync_files) < 10:
        gaps.append(f"sync files not found where expected: {missing or len(sync_files)}")
    total = sum(check_sync_file(p, gaps) for p in sync_files if p.exists())
    check_stores(root / "Models/VODModels.swift", gaps)
    standins = [p for p in root.rglob("*.swift") if "Scripts" not in p.parts and "00000000F1E7" in p.read_text(encoding="utf-8", errors="ignore")]
    if [p.name for p in standins] != ["MediaState.swift"]:
        gaps.append(f"the stand-in serverID must be spelled only in ServerOnlyMarks: {[str(p) for p in standins]}")
    print(f"Server-only mark guard: {len(sync_files)} sync files, {total} functions checked.")
    for gap in gaps:
        print(f"  {gap}", file=sys.stderr)
    if gaps:
        print(f"Server-only mark guard failed: {len(gaps)} gap(s).", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
