#!/usr/bin/env python3
"""Checks that the guidance for coding agents still matches the code.

Reads docs/MediaServers.md, docs/Performance.md and every Markdown file under .claude/rules, .claude/agents and
.claude/skills, and fails (exit 1) when one of them:
- names in backticks a file, folder, Swift type, `Type.member` or `function()` that does not exist;
- names a skill or an agent that does not exist, or a section docs/MediaServers.md does not have;
- links to a file that does not exist, or runs one in a code block;
- has a `paths:` glob that matches no file;
- is a skill or agent whose frontmatter `name` is not its folder or file name, or that has no
  `description`;
- uses an em dash.

A name that belongs to Apple, another tool or a server goes in OUTSIDE below. A fact about the
Android or Roku app is written without backticks, since nothing here can check it.

Usage: check_guidance.py [--self-test] [repo root]
Python standard library only; runs on Windows and macOS.
"""
import os
import re
import sys

# Names that are right but are not declared in this repo.
OUTSIDE = {
    # Apple's frameworks and Swift itself
    "AnyView", "AVPlayer", "AVURLAsset", "AVURLAssetHTTPHeaderFieldsKey", "BGTaskScheduler", "Button", "CodingKeys",
    "CustomStringConvertible", "Dictionary", "EquatableView", "FocusState", "focusSection()", "ForEach", "Foundation",
    "Hashable", "Keychain", "LazyVGrid", "LazyVStack", "MainActor", "NavigationStack", "ObservableObject",
    "ObservedObject", "Published", "Sendable", "State", "StateObject", "SwiftUI", "Task", "Task.detached",
    "Task.isCancelled", "UserDefaults", "URLSession", "URLSession.shared", "View",
    # Claude Code's own tools
    "Bash", "Glob", "Grep", "Read",
    # headers, fields and values of the servers
    "Authorization", "BoxSets", "Chapters", "DateCreated", "Latest", "NextUp", "PlayMethod", "ProductionYear",
    "ProviderIds", "Resume", "UserDataLastPlayedDate", "UserDataPlayCount",
}
# Hyphenated words in backticks that are neither a skill, an agent nor a file.
OUTSIDE_WORDS = {"merge-base", "no-answer", "swift-version"}

SKIP_DIRS = {".git", "build", "DerivedData", "Pods", "node_modules", "worktrees", "__pycache__"}
FILE_ENDINGS = (".swift", ".py", ".sh", ".md", ".json", ".plist", ".yml")
DECLARES = r"(?:func|var|let|enum|struct|class|actor|protocol|typealias|associatedtype)"


def read(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read()


def code_only(text):
    """Swift without comments and string contents, so braces and names in them do not count."""
    text = re.sub(r'"""[\s\S]*?"""', '""', text)
    text = re.sub(r'"(?:\\.|[^"\\\n])*"', '""', text)
    text = re.sub(r"/\*[\s\S]*?\*/", "", text)
    return re.sub(r"//[^\n]*", "", text)


def body_at(text, start):
    """The text between the first { after `start` and its matching }."""
    open_at = text.find("{", start)
    if open_at < 0:
        return ""
    depth = 0
    for m in re.compile(r"[{}]").finditer(text, open_at):
        depth += 1 if m.group() == "{" else -1
        if depth == 0:
            return text[open_at + 1:m.start()]
    return text[open_at + 1:]


class Repo:
    def __init__(self, root):
        self.root = root
        self.files, self.dirs = set(), set()
        for at, dirs, files in os.walk(root):
            dirs[:] = [d for d in dirs if d not in SKIP_DIRS]
            rel = os.path.relpath(at, root).replace("\\", "/")
            prefix = "" if rel == "." else rel + "/"
            self.dirs.update(prefix + d for d in dirs)
            self.files.update(prefix + f for f in files)
        self.names = {f.rsplit("/", 1)[-1] for f in self.files}
        self.top = {d for d in self.dirs if "/" not in d}
        self.bodies, self.functions, self.script_names = {}, set(), set()
        for f in self.files:
            if f.endswith(".swift"):
                self.index_swift(code_only(read(os.path.join(root, f))))
            elif f.startswith("Scripts/") and f.endswith((".py", ".sh")) and "/guidance-tests/" not in f:
                self.script_names.update(re.findall(r"\b[A-Za-z_]\w+", read(os.path.join(root, f))))
        self.skills = {f.split("/")[2] for f in self.files if re.fullmatch(r"\.claude/skills/[^/]+/SKILL\.md", f)}
        self.agents = {f.split("/")[2][:-3] for f in self.files if re.fullmatch(r"\.claude/agents/[^/]+\.md", f)}
        doc = os.path.join(root, "docs/MediaServers.md")
        self.sections = set(re.findall(r"^## (\d+[a-z]?)\.", read(doc), re.M)) if os.path.exists(doc) else set()

    def index_swift(self, text):
        for m in re.finditer(r"\b(?:enum|struct|class|actor|protocol|extension)\s+((?:\w+\.)*)(\w+)", text):
            if m.group(2) not in ("func", "var", "let"):
                self.bodies.setdefault(m.group(2), []).append((text, m.end()))
        for m in re.finditer(r"\btypealias\s+(\w+)", text):
            self.bodies.setdefault(m.group(1), [])
        self.functions.update(re.findall(r"\bfunc\s+(\w+)", text))

    def has_path(self, path):
        path = path.rstrip("/")
        if "*" in path or "{" in path:
            return bool(self.matching(path))
        if path in self.files or path in self.dirs:
            return True
        # Named from a folder further down ("MediaServer/PlexClient.swift").
        return any(f.endswith("/" + path) for f in self.files) or any(d.endswith("/" + path) for d in self.dirs)

    def matching(self, glob):
        parts = re.split(r"(\*\*/|\*\*|\*|\?|\{[^}]*\})", glob)
        out = ""
        for p in parts:
            if p == "**/":
                out += "(?:.*/)?"
            elif p == "**":
                out += ".*"
            elif p == "*":
                out += "[^/]*"
            elif p == "?":
                out += "[^/]"
            elif p.startswith("{"):
                out += "(?:" + "|".join(re.escape(x) for x in p[1:-1].split(",")) + ")"
            else:
                out += re.escape(p)
        pattern = re.compile(out)
        return [f for f in self.files if pattern.fullmatch(f)]

    def has_member(self, type_name, member):
        case = re.compile(r"\bcase\s+(?:\w+(?:\([^)]*\))?(?:\s*=\s*[^,\n]+)?\s*,\s*)*" + re.escape(member) + r"\b")
        declared = re.compile(r"\b" + DECLARES + r"\s+`?" + re.escape(member) + r"\b")
        for text, at in self.bodies.get(type_name, []):
            body = body_at(text, at)
            if declared.search(body) or case.search(body) or (member == "init" and "init(" in body):
                return True
        return False


def check_name(repo, span):
    """What is wrong with one backticked name, or None."""
    text = span.strip()
    if not text or text in OUTSIDE or text in OUTSIDE_WORDS:
        return None
    if re.search(r"\s", text) and not re.fullmatch(r"[\w.]+\(.*\)", text):
        return None  # code or a sentence, not one name
    if text.startswith(("/", "http", "$", "-", "@", "<", "\"", "&", "?")):
        return None
    if "/" in text and "(" not in text:
        if text.split("/")[0] in repo.top or text.endswith(FILE_ENDINGS):
            return None if repo.has_path(text) else "no such file or folder"
        return None
    if text.endswith(FILE_ENDINGS):
        found = repo.matching("**/" + text) if "*" in text else text in repo.names
        return None if found else "no such file"
    if re.fullmatch(r"[a-z0-9]+(-[a-z0-9]+)+", text):
        known = repo.skills | repo.agents | {d.rsplit("/", 1)[-1] for d in repo.dirs}
        return None if text in known else "no such skill, agent or folder"
    name = re.match(r"[A-Za-z_]\w*(?:\.\w+)*", text)
    if not name or not re.fullmatch(r"[\w.]+(\(.*\))?", text):
        return None
    parts = name.group().split(".")
    if parts[0][0].isupper():
        if parts[0] in OUTSIDE:
            return None
        if len(parts) == 1 and re.fullmatch(r"[A-Z][A-Z0-9_]+", parts[0]) and parts[0] in repo.script_names:
            return None
        if parts[0] not in repo.bodies:
            return "no such Swift type"
        owner = parts[0]
        for i, member in enumerate(parts[1:]):
            if not repo.has_member(owner, member):
                return f"{owner} has no member {member}"
            if member not in repo.bodies:
                break  # a value: what follows belongs to its type
            owner = member
        return None
    if "(" in text and len(parts) == 1:
        return None if parts[0] in repo.functions or parts[0] in repo.script_names else "no such function"
    return None


def frontmatter(text):
    m = re.match(r"---\r?\n([\s\S]*?)\r?\n---\r?\n", text)
    if not m:
        return None
    fields, key = {}, None
    for line in m.group(1).splitlines():
        item = re.match(r"\s+-\s+(.*)", line)
        pair = re.match(r"([\w-]+):\s*(.*)", line)
        if item and key:
            fields.setdefault(key + "[]", []).append(item.group(1).strip().strip("\"'"))
        elif pair:
            key = pair.group(1)
            fields[key] = pair.group(2).strip().strip("\"'")
    return fields


def check_file(repo, path, text):
    problems = []

    def bad(at, what):
        problems.append(f"{path}:{text.count(chr(10), 0, at) + 1}: {what}")

    if "\u2014" in text:
        bad(text.index("\u2014"), "an em dash; use a comma, a colon or a new sentence")

    # Code blocks: every repo path in them must exist.
    for block in re.finditer(r"^```[^\n]*\n([\s\S]*?)^```", text, re.M):
        for word in re.finditer(r"[\w.*-]+(?:/[\w.*-]+)+", block.group(1)):
            if word.group().split("/")[0] in repo.top and not repo.has_path(word.group()):
                bad(block.start(1) + word.start(), f"the code block uses {word.group()}: no such file or folder")
    prose = re.sub(r"^```[\s\S]*?^```", lambda m: re.sub(r"[^\n]", " ", m.group()), text, flags=re.M)

    for span in re.finditer(r"`([^`\n]+)`", prose):
        wrong = check_name(repo, span.group(1))
        if wrong:
            bad(span.start(), f"`{span.group(1)}`: {wrong}")
    for m in re.finditer(r"\b([a-z]+(?:-[a-z]+)+)`? (skill|agent)\b", prose):
        if m.group(1) not in repo.skills | repo.agents and m.group(1) not in ("read-only", "sub-agent"):
            bad(m.start(), f"no {m.group(2)} named {m.group(1)}")
    for m in re.finditer(r"\]\(([^)#\s]+)[^)]*\)", prose):
        target = os.path.normpath(os.path.join(os.path.dirname(path), m.group(1))).replace("\\", "/")
        if "://" not in m.group(1) and target not in repo.files and target not in repo.dirs:
            bad(m.start(), f"a link to {m.group(1)}: no such file")
    sections = r"sections?\s+(\d+[a-z]?(?:(?:,\s+(?:and\s+)?|\s+and\s+)\d+[a-z]?)*)"
    inside = path == "docs/MediaServers.md"
    for m in re.finditer(sections if inside else r"MediaServers\.md`?,?\s+(?:\(?)" + sections, prose):
        # In the doc itself, "section 4.14 of the sync schema" is another document's.
        if inside and re.match(r"\.\d", prose[m.end():]):
            continue
        for number in re.findall(r"\d+[a-z]?", m.group(1)):
            if number not in repo.sections:
                bad(m.start(), f"docs/MediaServers.md has no section {number}")

    meta = frontmatter(text)
    if path.startswith((".claude/skills/", ".claude/agents/")):
        parts = path.split("/")
        want = parts[2] if parts[1] == "skills" else parts[2][:-3]
        if parts[1] == "skills" and parts[-1] != "SKILL.md":
            return problems
        if not meta:
            bad(0, "no frontmatter")
        else:
            if meta.get("name") != want:
                bad(0, f"the frontmatter name is {meta.get('name')!r}, not {want!r}")
            if not meta.get("description"):
                bad(0, "no description in the frontmatter")
    if path.startswith(".claude/rules/") and meta:
        globs = meta.get("paths[]", []) or [g for g in [meta.get("paths")] if g]
        for glob in globs:
            if not repo.matching(glob):
                bad(0, f"paths: {glob} matches no file")
    return problems


def guidance(repo):
    wanted = re.compile(r"\.claude/(rules|agents|skills)/.*\.md")
    return sorted(f for f in repo.files if f in ("docs/MediaServers.md", "docs/Performance.md") or wanted.fullmatch(f))


def self_test(repo):
    """Planted mistakes must be found, and right names left alone."""
    skill = "---\nname: {}\ndescription: {}\n---\n{}"
    at = ".claude/skills/media-server-change/SKILL.md"
    good = skill.format("media-server-change", "x", "`ServerRef.global(tag:_:)` in `Shared/MediaServer/ServerRef.swift`, `MediaTransport`")
    bad = {
        "a missing type": skill.format("media-server-change", "x", "`NoSuchServerThing`"),
        "a missing member": skill.format("media-server-change", "x", "`ServerRef.noSuchMember`"),
        "a missing function": skill.format("media-server-change", "x", "`noSuchFunctionHere()`"),
        "a missing file": skill.format("media-server-change", "x", "`Shared/MediaServer/NoSuchFile.swift`"),
        "a missing script in a code block": skill.format("media-server-change", "x", "```\npython Scripts/no-such/x.py\n```\n"),
        "a missing skill": skill.format("media-server-change", "x", "use the no-such-thing skill"),
        "a missing section": skill.format("media-server-change", "x", "`docs/MediaServers.md` section 99"),
        "a wrong name": skill.format("other-name", "x", ""),
        "no description": skill.format("media-server-change", "", ""),
        "an em dash": skill.format("media-server-change", "x", "a \u2014 b"),
    }
    failed = [f"right names were refused: {p}" for p in check_file(repo, at, good)]
    failed += [f"not noticed: {what}" for what, text in bad.items() if len(check_file(repo, at, text)) != 1]
    rule = "---\npaths:\n  - \"No/Such/**\"\n---\n"
    if len(check_file(repo, ".claude/rules/media-server.md", rule)) != 1:
        failed.append("not noticed: a paths glob that matches nothing")
    return failed


def main():
    args = [a for a in sys.argv[1:] if a != "--self-test"]
    root = os.path.abspath(args[0]) if args else os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
    repo = Repo(root)
    if "--self-test" in sys.argv:
        failed = self_test(repo)
        for f in failed:
            print(f"FAIL self-test: {f}")
        print("Guidance check self-test: " + (f"{len(failed)} problems" if failed else "passed"))
        return 1 if failed else 0
    files = guidance(repo)
    if not files:
        print("FAIL: no guidance files found")
        return 1
    problems = []
    for f in files:
        problems += check_file(repo, f, read(os.path.join(root, f)))
    for p in problems:
        print(f"FAIL {p}")
    if problems:
        print(f"{len(problems)} problems. Correct the guidance, or add a name from outside this repo to OUTSIDE in check_guidance.py.")
        return 1
    print(f"GUIDANCE OK: {len(files)} files name nothing that does not exist")
    return 0


if __name__ == "__main__":
    sys.exit(main())
