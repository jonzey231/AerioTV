#!/usr/bin/env python3
"""Line coverage of the media server code (Shared/MediaServer, Networking/MediaServer) from the
instrumented test build. Prints a per-file table and the code no test runs, and fails below the
bar. Every Swift file in those folders must either be in the test build or be listed in
NOT_BUILT with the reason, so a new file cannot drop out of the measure unnoticed.

Usage: coverage_gate.py <instrumented binary> <profdata> <minimum percent> <built sources...>
"""
import json
import os
import subprocess
import sys

FOLDERS = ("Shared/MediaServer/", "Networking/MediaServer/")

# Files the test build cannot hold, and why. Their decisions live in files that are measured.
NOT_BUILT = {
    "Shared/MediaServer/MediaServerManager.swift":
        "the app's observable state: SwiftUI, UIKit, Keychain and app lifecycle",
    "Shared/MediaServer/MediaPlaylistWatch.swift":
        "@MainActor glue over MediaServerManager; its rules are PlaylistServerLink (TitleNames.swift) and PlaylistCopyRules (PlexPlaybackRules.swift)",
    "Shared/MediaServer/MediaRequestBackground.swift":
        "BackgroundTasks and UserNotifications scheduling",
    "Shared/MediaServer/MediaServerGates.swift":
        "extensions on MediaServerManager, PlayerSession and the player; the rules are MediaGates.swift",
}


def repo_path(name):
    name = name.replace("\\", "/")
    for folder in FOLDERS:
        at = name.find(folder)
        if at >= 0:
            return name[at:]
    return None


def llvm_cov(*args):
    return subprocess.run(["xcrun", "llvm-cov", *args], check=True, capture_output=True, text=True).stdout


def unrun_lines(functions):
    """Per file, the lines of code regions that never ran in any copy of their function (a
    region that ran in one specialization counts as run)."""
    best = {}
    for fn in functions:
        names = fn.get("filenames", [])
        for ls, cs, le, ce, count, file_id, _expanded, kind in fn.get("regions", []):
            if kind != 0 or file_id >= len(names):
                continue
            path = repo_path(names[file_id])
            if path:
                key = (path, ls, cs, le, ce)
                best[key] = max(best.get(key, 0), count)
    out = {}
    for (path, ls, _cs, le, _ce), count in best.items():
        if count == 0:
            out.setdefault(path, set()).update(range(ls, le + 1))
    return {path: sorted(lines) for path, lines in out.items()}


def as_ranges(lines):
    ranges = []
    for n in lines:
        if ranges and n == ranges[-1][1] + 1:
            ranges[-1][1] = n
        else:
            ranges.append([n, n])
    return ", ".join(str(a) if a == b else f"{a}-{b}" for a, b in ranges)


def main():
    binary, profdata, minimum = sys.argv[1], sys.argv[2], float(sys.argv[3])
    built = {repo_path(s) for s in sys.argv[4:]} - {None}
    data = json.loads(llvm_cov("export", "-instr-profile", profdata, binary))
    rows = {}
    for f in data["data"][0]["files"]:
        path = repo_path(f["filename"])
        if path:
            lines = f["summary"]["lines"]
            rows[path] = (lines["covered"], lines["count"])
    # A built file with nothing to run (a protocol) has no coverage record.
    no_code = sorted(p for p in built if p not in rows)

    here = os.path.dirname(os.path.abspath(__file__))
    root = os.path.normpath(os.path.join(here, "..", ".."))
    on_disk = sorted(
        f"{folder}{name}"
        for folder in FOLDERS
        for name in os.listdir(os.path.join(root, folder))
        if name.endswith(".swift")
    )
    missing = [p for p in on_disk if p not in rows and p not in no_code and p not in NOT_BUILT]

    width = max(len(p) for p in on_disk) + 2
    print()
    print("Media server line coverage")
    print(f"{'File':<{width}}{'Lines':>12}{'Cover':>9}")
    total_covered = total_count = 0
    for path in sorted(rows):
        covered, count = rows[path]
        total_covered += covered
        total_count += count
        pct = 100.0 * covered / count if count else 100.0
        print(f"{path:<{width}}{f'{covered}/{count}':>12}{pct:>8.1f}%")
    total = 100.0 * total_covered / total_count if total_count else 0.0
    for path in no_code:
        print(f"{path:<{width}}{'no code':>12}{'':>9}")
    print(f"{'TOTAL':<{width}}{f'{total_covered}/{total_count}':>12}{total:>8.1f}%")

    print()
    print("Code no test runs, by line (from the coverage regions):")
    unrun = unrun_lines(data["data"][0].get("functions", []))
    for path in sorted(unrun):
        print(f"  {path}: {as_ranges(unrun[path])}")

    print()
    print("Not in the test build:")
    for path, why in sorted(NOT_BUILT.items()):
        print(f"  {path}: {why}")

    ok = True
    if missing:
        ok = False
        print()
        print("FAIL: these files are in neither the test build nor the list of files it cannot hold:")
        for path in missing:
            print(f"  {path}")
    if total < minimum:
        ok = False
        print()
        print(f"FAIL: media server line coverage {total:.1f}% is below the {minimum:g}% bar")
    if ok:
        print()
        print(f"COVERAGE OK: {total:.1f}% (bar {minimum:g}%)")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
