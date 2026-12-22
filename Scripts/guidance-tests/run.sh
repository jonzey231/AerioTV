#!/bin/zsh
# The guidance for coding agents (docs/MediaServers.md, docs/Performance.md, .claude/rules, .claude/agents,
# .claude/skills) names files, types and members of this app. This fails when one of them no longer
# exists, so a rename updates the guidance in the same change. Python only: it also runs on a
# machine without a Mac, as `python check_guidance.py` from this folder.
set -e
cd "$(dirname "$0")"
python3 check_guidance.py --self-test
python3 check_guidance.py
