import Foundation

var failures = 0
@MainActor func check(_ ok: Bool, _ name: String) {
    if !ok { failures += 1; print("FAIL: \(name)") }
}
@MainActor func equal(_ got: String, _ want: String, _ name: String) {
    if got != want { failures += 1; print("FAIL: \(name): got \"\(got)\", want \"\(want)\"") }
}

// MARK: - ClockFormat: one time style

do {
    let us = Locale(identifier: "en_US_POSIX")
    let utc = TimeZone(identifier: "UTC")!
    // 2026-12-22 00:00:00 UTC.
    let midnight = Date(timeIntervalSince1970: 1_797_897_600)
    func at(_ hour: Int, _ minute: Int = 0) -> Date {
        midnight.addingTimeInterval(TimeInterval(hour * 3600 + minute * 60))
    }
    func range(_ a: Date, _ b: Date, _ use24: Bool = false) -> String {
        ClockFormat.timeRangeText(start: a, end: b, uses24Hour: use24, locale: us, timeZone: utc)
    }

    equal(ClockFormat.timePattern(uses24Hour: false), "h:mm a", "12-hour time: marker after a space")
    equal(ClockFormat.timePattern(uses24Hour: true), "HH:mm", "24-hour time")
    equal(ClockFormat.hourPattern(uses24Hour: false), "h a", "12-hour hour chip")
    equal(ClockFormat.hourPattern(uses24Hour: true), "HH:mm", "24-hour hour chip")

    equal(range(at(6), at(7)), "6:00 - 7:00 AM", "same half: the marker once")
    equal(range(at(18, 10), at(19, 40)), "6:10 - 7:40 PM", "same half in the evening")
    equal(range(at(11, 30), at(12, 30)), "11:30 AM - 12:30 PM", "across noon: both markers")
    equal(range(at(23, 30), at(24, 30)), "11:30 PM - 12:30 AM", "across midnight: both markers")
    equal(range(at(1), at(25)), "1:00 AM - 1:00 AM", "a day long: both markers")
    equal(range(at(1), at(14)), "1:00 AM - 2:00 PM", "over twelve hours: both markers")
    equal(range(at(7), at(6)), "7:00 AM - 6:00 AM", "end before start: both markers")
    equal(range(at(6), at(6)), "6:00 - 6:00 AM", "no length: the marker once")
    equal(range(at(18), at(19), true), "18:00 - 19:00", "24-hour range")
    equal(range(at(23, 30), at(24, 30), true), "23:30 - 00:30", "24-hour range across midnight")

    // The zone is the one passed in, not the machine's.
    let toronto = TimeZone(identifier: "America/Toronto")!
    equal(ClockFormat.timeRangeText(start: at(16, 30), end: at(17, 30), uses24Hour: false,
                                    locale: us, timeZone: toronto),
          "11:30 AM - 12:30 PM", "the zone passed in decides the half of the day")
}

// MARK: - FocusedSliver: the label tile of a focused narrow cell
// (Android FocusedSliverTest)

do {
    let floor: CGFloat = 96
    check(FocusedSliver.needsLabel(focused: true, cellWidth: 20, textFloor: floor), "focused and narrow: a label")
    check(!FocusedSliver.needsLabel(focused: false, cellWidth: 20, textFloor: floor), "narrow, not focused: no label")
    check(!FocusedSliver.needsLabel(focused: true, cellWidth: 96, textFloor: floor), "at the floor: the cell has its own text")
    check(!FocusedSliver.needsLabel(focused: true, cellWidth: 300, textFloor: floor), "wide: the cell has its own text")

    func width(_ title: CGFloat, cell: CGFloat = 20, strip: CGFloat = 1500) -> CGFloat {
        FocusedSliver.width(titleWidth: title, padding: FocusedSliver.padding, cellWidth: cell,
                            textFloor: floor, maxWidth: FocusedSliver.maxWidth, stripWidth: strip)
    }
    check(width(200) == 216, "the title plus padding on both sides")
    check(width(30) == 96, "a short title: never narrower than the text floor")
    check(width(900) == 440, "a long title: never wider than the cap")
    check(width(900, strip: 300) == 300, "never wider than the strip")
    check(width(10, cell: 90) == 96, "never narrower than the cell or the floor")
    check(FocusedSliver.minWidth(cellWidth: 20, textFloor: floor) == 96, "the tile's least width is the floor")
    check(FocusedSliver.minWidth(cellWidth: 20, textFloor: 600) == 440, "the least width never passes the cap")

    check(FocusedSliver.left(cellLeft: 100, width: 216, stripWidth: 1500) == 100, "the tile starts where the program does")
    check(FocusedSliver.left(cellLeft: 1400, width: 216, stripWidth: 1500) == 1284, "pulled left to end inside the strip")
    check(FocusedSliver.left(cellLeft: 10, width: 2000, stripWidth: 1500) == 0, "never left of the strip")
}

// MARK: - EpgBadgeStyle: one flag chip (Android EpgBadgeStyleTest)

do {
    check(EpgBadgeStyle.corner == 3, "every chip has 3 point corners")
    check(EpgBadgeStyle.padH(compact: true, tv: false) == 3, "a guide cell on iPhone and iPad")
    check(EpgBadgeStyle.padH(compact: false, tv: false) == 6, "a list row or a sheet on iPhone and iPad")
    check(EpgBadgeStyle.padH(compact: true, tv: true) == 4, "a guide cell on Apple TV")
    check(EpgBadgeStyle.padH(compact: false, tv: true) == 8, "the banner and the sheets on Apple TV")
    check(EpgBadgeStyle.padV(compact: true, tv: false) == 0.5 && EpgBadgeStyle.padV(compact: false, tv: true) == 3,
          "space above and below")
    check(EpgBadgeStyle.chipWidth(textWidth: 20, padH: 3) == 26, "canvas chip: lettering plus padding on both sides")
    check(EpgBadgeStyle.chipHeight(textHeight: 8, padV: 0.5) == 9, "canvas chip: lettering plus padding above and below")
    // A chip is never a full pill: the radius is below half of any chip's height.
    check(EpgBadgeStyle.corner < EpgBadgeStyle.chipHeight(textHeight: 8, padV: 0.5) / 2, "a chip, not a pill")
}

// MARK: - GuideHintStripInset: the hint strip beside or above the corner mini
// (Android GuideHintStripWidthTest)

do {
    func inset(mini: Bool, top: CGFloat?, bottom: CGFloat = 140) -> CGFloat {
        GuideHintStripInset.sideInset(miniActive: mini, miniTop: top, stripBottom: bottom)
    }
    check(inset(mini: false, top: nil) == 40, "no mini: the full row")
    check(inset(mini: false, top: 87) == 40, "no mini, whatever was measured: the full row")
    check(inset(mini: true, top: nil) == 462, "mini up, no banner: it shares the band, keep clear of it")
    check(inset(mini: true, top: 87) == 462, "mini top above the strip's bottom: beside it")
    check(inset(mini: true, top: 163) == 40, "mini below the strip (Channel Preview): the full row")
    check(inset(mini: true, top: 140) == 40, "mini starting exactly at the strip's bottom: below it")
    check(inset(mini: true, top: 163, bottom: 0) == 462, "strip not measured yet: keep clear")
    check(GuideHintStripInset.besideMini == 410 + 40 + 12, "the reserve is the mini, its margin and some air")
}

if failures == 0 { print("ALL TESTS PASSED") } else { print("\(failures) FAILED"); exit(1) }
