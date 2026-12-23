import Foundation

// Drawing rules of the Live TV guide that are plain arithmetic, kept apart
// from the views so the logic tests can run them (Scripts/guide-look-tests).
// Foundation only: nothing here may import SwiftUI or UIKit.

/// What the guide draws for a focused program cell that is too narrow to
/// hold its title: a five minute filler between two shows, or a program
/// with a few minutes left. Below the text floor a cell draws no text, so
/// the focused one said nothing about what Select would play (2026-12-22,
/// same fault as Android).
///
/// The focused cell alone is drawn as a label tile wide enough for its
/// title, laid over its neighbors. It is a drawing rule only: which cell
/// has focus and what the remote does are untouched, and every other narrow
/// cell still omits its text. Same numbers as Android's FocusedSliver (its
/// 220 dp cap is 440 points on a 1080p Apple TV).
enum FocusedSliver {
    /// The widest the tile grows for a long title, in points.
    static let maxWidth: CGFloat = 440
    /// Space left and right of the title, the cell's own.
    static let padding: CGFloat = 8

    /// True when a focused cell `cellWidth` wide is below the text floor.
    static func needsLabel(focused: Bool, cellWidth: CGFloat, textFloor: CGFloat) -> Bool {
        focused && cellWidth < textFloor
    }

    /// The narrowest the tile is: never narrower than the cell or the floor.
    static func minWidth(cellWidth: CGFloat, textFloor: CGFloat) -> CGFloat {
        min(max(cellWidth, textFloor), maxWidth)
    }

    /// The tile's width: the title plus its padding on both sides, never
    /// narrower than the cell or the text floor, never wider than
    /// `maxWidth` or the strip.
    static func width(titleWidth: CGFloat, padding: CGFloat, cellWidth: CGFloat, textFloor: CGFloat,
                      maxWidth: CGFloat, stripWidth: CGFloat) -> CGFloat {
        let wanted = max(titleWidth + 2 * padding, cellWidth, textFloor)
        return max(0, min(wanted, maxWidth, stripWidth))
    }

    /// The tile's left edge: the cell's own, so the title starts where the
    /// program does, pulled left only as far as needed to end inside the
    /// strip.
    static func left(cellLeft: CGFloat, width: CGFloat, stripWidth: CGFloat) -> CGFloat {
        max(0, min(cellLeft, stripWidth - width))
    }
}

/// The one shape of a program flag (LIVE, NEW, PREMIERE, FINALE, REPEAT)
/// wherever it is drawn: a solid chip in the flag's color with 3 point
/// corners and bold white capitals. `EPGFlagBadge` builds it in SwiftUI (the
/// Apple TV cells, the preview banner, the lists and the sheets) and the
/// iPhone and iPad guide draws the same chip on its canvas from these
/// numbers.
///
/// Until 2026-12-22 the same flag was drawn more than one way: a 3 point
/// chip in the guide cells, a 4 point chip in the banner and the sheets, and
/// the canvas with padding of its own. Do not give a surface its own radius
/// or padding: change them here. The lettering size still differs by place,
/// because the room does.
enum EpgBadgeStyle {
    /// Corner radius of every flag chip, and of the season and episode pill
    /// beside it.
    static let corner: CGFloat = 3

    /// Space left and right of the lettering. `compact` is a guide cell;
    /// the rest is the banner, a list row or a sheet. `tv` is Apple TV,
    /// where everything is larger.
    static func padH(compact: Bool, tv: Bool) -> CGFloat {
        tv ? (compact ? 4 : 8) : (compact ? 3 : 6)
    }

    /// Space above and below the lettering.
    static func padV(compact: Bool, tv: Bool) -> CGFloat {
        tv ? (compact ? 1 : 3) : (compact ? 0.5 : 2)
    }

    /// A canvas chip's width for lettering `textWidth` wide.
    static func chipWidth(textWidth: CGFloat, padH: CGFloat) -> CGFloat { textWidth + 2 * padH }

    /// A canvas chip's height for lettering `textHeight` tall.
    static func chipHeight(textHeight: CGFloat, padV: CGFloat) -> CGFloat { textHeight + 2 * padV }
}

/// The side inset of the Apple TV guide's remote hint strip.
///
/// The strip is one centered line in the band between the tab bar and the
/// guide. With the corner mini player up it was always inset by the mini's
/// reserve on both sides, so that a strip sharing the mini's band stays
/// centered instead of running under it. But with Channel Preview on, the
/// mini rides the banner's art and sits BELOW the strip, not beside it, and
/// the mini adds hint pairs: the inset then cut the line off with half the
/// row empty (2026-12-22, same fault as Android). The reserve now applies
/// only while the mini really shares the strip's band.
enum GuideHintStripInset {
    /// Clear space kept at each end of the row.
    static let clear: CGFloat = 40
    /// The corner mini (410 wide, 40 from the trailing edge, 12 of air),
    /// reserved on both sides so the strip stays centered.
    static let besideMini: CGFloat = 462
    /// The corner mini's height; its top is the banner art's bottom less this.
    static let miniHeight: CGFloat = 231

    /// - Parameters:
    ///   - miniTop: the mini's top edge when it is known to follow the
    ///     Channel Preview banner's art; nil when it is not (no banner),
    ///     which is when the mini rises to the tab bar and shares the band.
    ///   - stripBottom: the bottom edge of the strip's line in the same
    ///     space; 0 while it is not measured yet.
    static func sideInset(miniActive: Bool, miniTop: CGFloat?, stripBottom: CGFloat) -> CGFloat {
        guard miniActive else { return clear }
        guard let miniTop, stripBottom > 0 else { return besideMini }
        return miniTop < stripBottom ? besideMini : clear
    }
}
