import SwiftUI

/// Corner radii. Capsules and circles stay shapes.
enum Radius {
    /// Thumbnails, chips, row highlights, small buttons.
    static let chip: CGFloat = 7
    /// Buttons, tabs, title-bar buttons, wells.
    static let control: CGFloat = 8
    /// Composer, menus, panels, bubbles, toolbars.
    static let panel: CGFloat = 12
    /// Approval cards.
    static let card: CGFloat = 14
    /// The drawn `/` box (an icon detail).
    static let glyph: CGFloat = 3
}

/// The spacing scale for every gap and padding: 2 · 4 · 6 · 8 · 10 · 12 · 14 · 16.
enum Space {
    static let xxs: CGFloat = 2
    static let xs: CGFloat = 4
    static let sm: CGFloat = 6
    static let md: CGFloat = 8
    static let lg: CGFloat = 10
    static let xl: CGFloat = 12
    static let xxl: CGFloat = 14
    static let xxxl: CGFloat = 16
}

/// Padding pairs that repeat.
enum Inset {
    static let card = EdgeInsets(top: 14, leading: 14, bottom: 14, trailing: 14)
    static let bubble = EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14)
    static let block = EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12)
    static let well = EdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10)
    static let row = EdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10)
    static let control = EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12)
    static let field = EdgeInsets(top: 12, leading: 14, bottom: 10, trailing: 14)
    static let composerBar = EdgeInsets(top: 7, leading: 12, bottom: 9, trailing: 12)
    static let floatingBar = EdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 8)
    static let search = EdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 10)
}

/// Fixed layout numbers (not spacing steps).
enum Layout {
    /// Transcript vertical padding and the gap between entries.
    static let transcriptPadding: CGFloat = 20
    static let entryGap: CGFloat = 14
    /// The composer grows with its text to this many lines, then scrolls: as tall as it was as a
    /// text field, so a long paste leaves the transcript in view at any window size.
    static let composerLines: CGFloat = 10

    enum Welcome {
        static let width: CGFloat = 480
        static let contentWidth: CGFloat = 380
        static let minHeight: CGFloat = 360
        /// Recent folders shown before the list scrolls, and one row with its gap.
        static let recentsShown = 5
        static let recentPitch: CGFloat = 32
        static func recentsHeight(_ count: Int) -> CGFloat {
            let rows = min(count, recentsShown)
            return CGFloat(rows) * recentPitch - Space.xs
        }
        static let paddingV: CGFloat = 48
        static let paddingH: CGFloat = 40
        static let sectionGap: CGFloat = 28
        static let markHeight: CGFloat = 56
    }

    enum Viewer {
        static let canvasTop: CGFloat = 44
        static let canvasBottom: CGFloat = 68
        static let canvasSide: CGFloat = 24
        static let toolbarBottom: CGFloat = 16
        static let closeInset: CGFloat = 10
    }

    enum Window {
        static let defaultWidth: CGFloat = 880
        static let defaultHeight: CGFloat = 760
        static let minWidth: CGFloat = 360
        static let minHeight: CGFloat = 300
        static let historyMaxWidth: CGFloat = 380
        /// The history panel keeps this much window on either side.
        static let historyMargin: CGFloat = 16
    }
}

/// Element sizes. The `@MainActor` ones hold text and follow the window's zoom (`Zoom.pt`);
/// the `let`s stay put.
enum Size {
    /// The title row: 40, grown by what the zoom adds to its tabs (`Zoom.titleRow`).
    @MainActor static var titleRow: CGFloat { Zoom.titleRow(bar: 40, scale: Zoom.shared.scale) }
    @MainActor static var titleRowMin: CGFloat { Zoom.pt(28) }
    static let trafficLights: CGFloat = 82
    static let trafficLightsFullScreen: CGFloat = 10
    @MainActor static var tab: CGFloat { Zoom.pt(Zoom.tabBase) }
    /// A tab at its narrowest: its mark and its ×.
    @MainActor static var tabMinWidth: CGFloat { Zoom.pt(48) }
    @MainActor static var tabMaxWidth: CGFloat { Zoom.pt(220) }
    /// The least room a tab's title gets in the strip: four or five characters at 13pt, a cut
    /// name's ellipsis among them (`TabTitle.room`).
    @MainActor static var tabTitleMin: CGFloat { Zoom.pt(44) }
    /// Narrower than this, tabs show their names' first letters, clipped, and the active one's
    /// name shows before them, at most `tabNameMax` wide (and a quarter of the room). Here the
    /// active tab's name, ended before its ×, has `tabTitleMin`.
    @MainActor static var tabNamed: CGFloat { Zoom.pt(106) }
    /// The narrowest a tab with its first letters gets, `tabTitleMin` for them: past it the strip
    /// scrolls, and only a strip too narrow for one such tab shows marks alone.
    @MainActor static var tabLetters: CGFloat { Zoom.pt(80) }
    /// An × shown over a title's end (on hover, or on a tab showing letters): the title fades
    /// out before it, clear for its last `tabTitleClear`.
    @MainActor static var tabTitleFade: CGFloat { Zoom.pt(10) }
    @MainActor static var tabTitleClear: CGFloat { Zoom.pt(14) }
    @MainActor static var tabNameMax: CGFloat { Zoom.pt(160) }
    /// `»N` after a strip that scrolls.
    @MainActor static var tabOverflow: CGFloat { Zoom.pt(36) }
    /// The soft edge of the strip on a side with tabs past it.
    static let tabFade: CGFloat = 20
    /// A tab asking before its close stops a turn: the question and its Yes and No.
    @MainActor static var tabAsking: CGFloat { Zoom.pt(200) }
    static let tabGap: CGFloat = 4
    /// A tab drag starts after this much movement, so clicks and double clicks stay clicks.
    static let tabDragStart: CGFloat = 4
    /// The least a control takes clicks across, however small it's drawn (WCAG 2.5.8).
    static let hitTarget: CGFloat = 24
    @MainActor static var iconButton: CGFloat { Zoom.pt(28) }
    @MainActor static var iconButtonSmall: CGFloat { Zoom.pt(26) }
    /// `SubtleButtonStyle(small:)`: a capsule button inside a row.
    @MainActor static var smallButton: CGFloat { Zoom.pt(20) }
    @MainActor static var closeGlyph: CGFloat { Zoom.pt(18) }
    @MainActor static var slashGlyph: CGFloat { Zoom.pt(16) }
    static let slashStroke: CGFloat = 1.2
    /// The / menu's drawn / and $ boxes, the optical size of its rows' 12pt glyphs.
    @MainActor static var sigilBox: CGFloat { Zoom.pt(12) }
    static let slashLine: CGFloat = 1.4
    @MainActor static var thumb: CGFloat { Zoom.pt(44) }
    @MainActor static var chip: CGFloat { Zoom.pt(30) }
    @MainActor static var chipNameMax: CGFloat { Zoom.pt(180) }
    @MainActor static var logoTab: CGFloat { Zoom.pt(14) }
    @MainActor static var logoRow: CGFloat { Zoom.pt(13) }
    static let logoPicker: CGFloat = 16
    @MainActor static var spinner: CGFloat { Zoom.pt(14) }
    /// The amber point on a background-only chat's ">_" mark while an approval waits.
    static let backgroundPromptPoint: CGFloat = 6
    /// The ground's ring round that point, so it reads apart from an orange ">_".
    static let backgroundPromptRing: CGFloat = 1.5
    /// The empty chat's "Import a chat" line, the picker's search line, and its rows (as high as
    /// a usage reset's), seven of them before the list scrolls; a row's running spinner.
    @MainActor static var importLine: CGFloat { Zoom.pt(22) }
    @MainActor static var importRow: CGFloat { Zoom.pt(26) }
    static let importRowsShown = 7
    @MainActor static var importSpinner: CGFloat { Zoom.pt(10) }
    static let dot: CGFloat = 6

    /// A come reminder's dot at the top of the chat's right side, and the room its click takes.
    enum Reminder {
        static let dot: CGFloat = 8
        static let target: CGFloat = 24
        /// The hourglass beside the composer (hourglass-and-resume.html §1): its target `iconButton`
        /// square, this far off the composer's edge, with this much room to the window's edge.
        static let gap: CGFloat = 8
        static let edge: CGFloat = 4
        /// A time left's room either side in the square, so "10m" widens it to the left.
        static let labelInset: CGFloat = 3
        /// Its dot once come, on the square's top-right corner, ringed in the background.
        static let dueDot: CGFloat = 6
        static let dueRing: CGFloat = 1.5
        static let dueOffset: CGFloat = 4
        /// Its popups open this far above the composer's top.
        static let popupGap: CGFloat = 8
        /// Outside the composer when the side room takes the target, the gap and the edge; else
        /// inside the bar, before +.
        @MainActor static func outside(_ column: ChatColumn) -> Bool { column.composerSide >= iconButton + gap + edge }
    }
    static let swatch: CGFloat = 12
    static let swatchButton = CGSize(width: 24, height: 28)
    static let swatchRing: CGFloat = 1.5
    static let swatchRingInset: CGFloat = 3
    @MainActor static var zoomLabel: CGSize { Zoom.pt(CGSize(width: 44, height: 28)) }
    @MainActor static var divider: CGSize { Zoom.pt(CGSize(width: 1, height: 18)) }
    static let dropZone: CGFloat = 56
    static let dropDash: [CGFloat] = [4, 3]
    @MainActor static var menuMax: CGFloat { Zoom.pt(260) }
    /// `»N`'s list: eight 28pt rows and half of the next, under `menuMax`, so it shows there are
    /// more to scroll to.
    @MainActor static var hiddenTabsMax: CGFloat { Zoom.pt(244) }
    /// The / menu: five 28pt rows and half of the next, so it shows there are more to scroll to.
    @MainActor static var slashMenuMax: CGFloat { Zoom.pt(158) }
    /// A message waiting for the limit's reset, quoted in its notice: at most this wide.
    @MainActor static var sendsQuote: CGFloat { Zoom.pt(240) }
    /// The ring of dots around the send-at-reset arrow (the wait, a dot a twelfth of it).
    @MainActor static var resetRing: CGFloat { Zoom.pt(20) }
    @MainActor static var resetRingDot: CGFloat { Zoom.pt(2.4) }
    static let resetRingDots = 12
    /// Each arm of a corner mark, from the outer corner along either edge: at most this…
    static let cornerMark: CGFloat = 20
    /// …else this share of the panel's shorter side (a 42pt card gets about 14)…
    static let cornerMarkShare: CGFloat = 0.3
    /// …and at least the corner's arc plus this much straight edge.
    static let cornerMarkMinStraight: CGFloat = 2
    @MainActor static var planScrollMax: CGFloat { Zoom.pt(320) }
    static let chipBadge = CGSize(width: 5, height: -5)
    /// The remove badge (15 across, 5 past its chip's corner) takes clicks 24 across: back over
    /// its own chip, and 3 short of the next one, `Space.md` on.
    static let chipBadgeReach = EdgeInsets(top: 4, leading: 6, bottom: 5, trailing: 3)
    /// The command chip is a line of body text, 16 tall at 100%.
    static let commandChipReach = HitTarget.reach(height: 16)
}

enum Stroke {
    /// Borders and dividers.
    static let hairline: CGFloat = 1
    /// An outline that has to read as active (the composer while a file is dragged over it).
    static let emphasis: CGFloat = 1.5
    /// The rule at a quote's left (a compaction's summary).
    static let quote: CGFloat = 2
    /// A background agent's ring: dashes (on, off) where another agent's is solid.
    static let backgroundDash: [CGFloat] = [2.5, 2]
    /// Corner marks (corner-marks-before-after.html): heavier than the hairline they sit on.
    static let cornerMark: CGFloat = 1.5
}

/// The one shadow: the history panel floating over content (owner kept it, 2026-10-20).
enum Elevation {
    static let floating = (color: Color.black.opacity(0.35), radius: CGFloat(18), y: CGFloat(8))
}

/// The chat's columns for the space it has (phase 10 look §7): the transcript's, and the
/// composer's (with the approval cards and the empty-tab picker). A pure function of the
/// content width, set once by the folder window from the width it already measures.
struct ChatColumn: Equatable {
    /// The transcript.
    let maxWidth: CGFloat
    let padding: CGFloat
    /// The composer, approval cards and provider picker.
    let composerMaxWidth: CGFloat
    let composerPadding: CGFloat
    /// The room either side of the composer: max(p, (W − 760) / 2).
    let composerSide: CGFloat

    /// p(W) = clamp(24, 24 + (W − 800) × 0.04, 48), whole points; the transcript sits a
    /// further 12 in from each side, never less than the message rail takes at the right, and
    /// takes the rest (no cap: the sides are used at any size, full screen included); the
    /// composer is min(760, W − 2p), centred. Continuous, so a drag is one plain relayout per frame.
    static func fitting(_ width: CGFloat) -> ChatColumn {
        let padding = min(max(24 + (width - 800) * 0.04, 24), 48).rounded()
        let composer = min(760, max(width - 2 * padding, 0))
        return ChatColumn(
            maxWidth: .infinity, padding: max(padding + 12, Size.railWidth + Size.railInset),
            composerMaxWidth: composer + 2 * padding, composerPadding: padding, composerSide: min((width - composer) / 2, sideCap))
    }

    /// Past what `Size.Reminder.outside` asks at the largest zoom: a wider side changes nothing it reads.
    /// (28 × the largest zoom 1.8 + gap 8 + edge 4 = 62.4.)
    static let sideCap: CGFloat = 64

    /// Before the window has measured itself (galleries, previews).
    static let window = fitting(Layout.Window.defaultWidth)
}

private struct ChatColumnKey: EnvironmentKey {
    static let defaultValue = ChatColumn.window
}

extension EnvironmentValues {
    var chatColumn: ChatColumn {
        get { self[ChatColumnKey.self] }
        set { self[ChatColumnKey.self] = newValue }
    }
}

/// The model and mode pickers, and the Account card's in-card lists (model-picker.html's tokens).
extension Size {
    /// Kore's own hover tip (`KoreTip`).
    enum Tip {
        @MainActor static var maxWidth: CGFloat { Zoom.pt(280) }
        /// Below the pointer, past the cursor's arrow.
        @MainActor static var pointerGap: CGFloat { Zoom.pt(20) }
        static let lines = 4
    }

    /// Kore's own question over a window (`KoreAsk`).
    enum Ask {
        @MainActor static var width: CGFloat { Zoom.pt(340) }
        /// The page under it, dimmed.
        static let scrim: Double = 0.45
        /// A narrow window's room each side of the card.
        static let margin: CGFloat = 16
        /// A list's wider card (Resume after a close), its row, and how many rows show before it scrolls.
        @MainActor static var listWidth: CGFloat { Zoom.pt(400) }
        @MainActor static var row: CGFloat { Zoom.pt(28) }
        static let rowsShown = 6
    }

    enum Picker {
        /// A family row; a mode row.
        @MainActor static var row: CGFloat { Zoom.pt(28) }
        /// A version chip.
        @MainActor static var chip: CGFloat { Zoom.pt(24) }
        /// A sign-in method with its hint under it; a form picker's choice.
        @MainActor static var method: CGFloat { Zoom.pt(36) }
        /// A group's rows, under it.
        @MainActor static var indent: CGFloat { Zoom.pt(16) }
        /// The effort slider: its track, stops and thumb (ringed in the surface).
        static let track: CGFloat = 2
        static let stop: CGFloat = 5
        @MainActor static var thumb: CGFloat { Zoom.pt(14) }
        static let thumbRing: CGFloat = 2
        /// Narrower than this, the slider names the current level alone.
        @MainActor static var labelsMin: CGFloat { Zoom.pt(260) }
    }
}
