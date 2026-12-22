#!/bin/zsh
# Pure-logic tests for reminders that follow a moved program
# (Shared/MovedReminders.swift), same cases as the Android MovedRemindersTest.
set -e
cd "$(dirname "$0")"
OUT=$(mktemp -d)
xcrun swiftc -swift-version 6 -O -o "$OUT/reminder_tests" main.swift ../../Shared/MovedReminders.swift
"$OUT/reminder_tests"
