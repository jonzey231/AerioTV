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
