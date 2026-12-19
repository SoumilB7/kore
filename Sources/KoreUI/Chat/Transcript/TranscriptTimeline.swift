import KoreCore
import SwiftUI

struct TranscriptTimeline: View, Equatable {
    let store: TranscriptStore
    var actions: TranscriptActions
    @Environment(\.chatColumn) private var column
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.hiddenTab) private var hidden
    @Environment(\.pinnedBand) private var band
    @StateObject private var frozen = Frozen<[TranscriptStore.SectionModel]>()
    @StateObject private var following = Local(true)
    @StateObject private var followTaken = Held(0)
    @StateObject private var wasFollowing = Held(true)
    @StateObject private var inputsSeen = Held(0)
    @StateObject private var movesSeen = Held(0)
    @StateObject private var openMessages = Held((count: 0, followed: false))
    @StateObject private var zoomFollowing = Held(Bool?.none)
    @StateObject private var zoomRejoining = Held(false)
    @StateObject private var zoomBegan = Held(CGPoint.zero)
    @StateObject private var position = Held(ScrollPosition(edge: .bottom))
    @StateObject private var nudge = Local(0)
    @StateObject private var gesturing = Held(false)
    @StateObject private var animatingSince = Held<Date?>(nil)
    private static let animationsEnd: TimeInterval = 3
    @StateObject private var endAfterGesture = Held(Date?.none)
    private static let afterGesture: TimeInterval = 1
    @StateObject private var geometry = Held((height: CGFloat(0), offset: CGFloat(0)))
    @StateObject private var lastSend = Held(Date?.none)
    @StateObject private var glidingUntil = Held(Date?.none)
    @StateObject private var glideCut = Held(Date?.none)
    @StateObject private var restore = Held(TranscriptStore.SavedScroll?.none)
    @StateObject private var restoreInRow = Held(CGFloat?.none)
    @StateObject private var rowTops = Held([String: CGFloat]())
    @StateObject private var widthHold = WidthHold()
    @StateObject private var landingUntil = Held(Date.distantPast)
    // The lazy stack re-estimates heights above as rows go in, so neither offset nor height change finds a row.
    @StateObject private var pageKeep = Held((id: String, top: CGFloat, sought: Bool, until: Date)?.none)
    @StateObject private var rebuildKeep = Held((id: String, top: CGFloat, height: CGFloat?)?.none)
    @StateObject private var fetching = Held(false)
    @StateObject private var shift = ScrollShift()
    @StateObject private var visibleHeight = Held(CGFloat(0))
    @StateObject private var insetTop = Held(CGFloat(0))
    @StateObject private var insetSettling = Held(false)
    @StateObject private var sticky = StickyTracker()
    @StateObject private var reading = Held(MessageReading())
    @StateObject private var built = Held((rows: TranscriptActions, reveal: TranscriptActions)?.none)
    @StateObject private var seen = Held([CGFloat]())
    @StateObject private var seenShown = Held([CGFloat]())
    @StateObject private var textScale = Held(CGFloat?.none)
    @StateObject private var zoomPlace = Held((text: TextPoint, y: CGFloat, size: CGSize, offset: CGFloat, top: CGFloat, inputs: Int, until: Date, held: CGFloat?)?.none)
    @StateObject private var renewing = Held(Date?.none)
    @StateObject private var blankCheck = Held((task: Task<Void, Never>?.none, due: Date.distantPast, soon: false))
    @StateObject private var remounts = Held(0)
    @StateObject private var hiddenAtEnd = Held(Int?.none)
    @StateObject private var remountedAt = Held([Date]())
    @StateObject private var settling = Held((offset: CGFloat?, until: Date, limit: Date)?.none)
    @StateObject private var mount = Local(0)
    @StateObject private var pinFlips = Held(PinFlips())
    @StateObject private var pinRenewedAt = Held(Date.distantPast)
    @StateObject private var pinRest = Held(Date.distantPast)
    @StateObject private var endPinned = Held(false)
    @StateObject private var shown = Held(false)
    @StateObject private var counted = Held(TranscriptStore?.none)
    @StateObject private var storyAsks = Held((id: String, count: Int)(id: "", count: 0))

    private static let end = "transcript-end"
    private static let loadRow = "transcript-load-row"
    private static let atBottom: CGFloat = 50
    private static let leftEnd: CGFloat = 150
    private static let glide: TimeInterval = 2

    private static func stuck(_ since: Date?) -> Bool { since.map { Date().timeIntervalSince($0) > animationsEnd } ?? false }
    private static let landing: TimeInterval = 0.5
    private static let settle: TimeInterval = 0.5
    private static let settleLimit: TimeInterval = 1.5

    var body: some View {
        let sections = frozen(hidden, epoch: store.unloads) { store.sections }
        return ScrollViewReader { proxy in
            let (rowActions, reveal) = builtActions(proxy)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    if store.hiddenTurns > 0 {
                        LoadEarlierRow(label: "Load earlier turns") { loadEarlier(proxy) }
                            .storyID(StoryID.Transcript.earlier)
                    } else if store.earlierAvailable {
                        LoadEarlierRow(
                            label: "Load earlier conversation",
                            loading: store.loadingEarlier ? "Loading earlier conversation…" : nil
                        ) { loadEarlierConversation() }
                            .storyID(StoryID.Transcript.earlier)
                            .id(Self.loadRow)
                    }
                    ForEach(sections) { section in
                        TimelineSection(section: section, actions: rowActions, reveal: reveal, sticky: sticky)
                            .id(section.id)
                    }
                    Color.clear.frame(height: Layout.Transcript.bottom).id(Self.end)
                }
                .padding(.horizontal, column.padding)
                .padding(.top, Layout.Transcript.top)
                .frame(maxWidth: column.maxWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
                .background(alignment: .topLeading) {
                    SelectionResponder(selection: store.selection, hidden: hidden, openLink: actions.openLink, folder: actions.folder)
                        .frame(width: Stroke.hairline, height: Stroke.hairline)
                    ScrollShift.Finder(shift).frame(width: Stroke.hairline, height: Stroke.hairline)
                }
                .coordinateSpace(.named(TranscriptSelection.space))
                .environment(\.transcriptSelection, store.selection)
                .environment(\.openURL, OpenURLAction { [selection = store.selection] url in
                    selection.open(url)
                    return .handled
                })
            }
            .id(mount.value)
            .overlay(alignment: .trailing) {
                if !hidden, !band {
                    MessageRail(store: store, tracker: sticky, reading: reading.value, atEnd: following.value, actions: actions,
                        readerInputs: { shift.readerInputs }
                    ) { id in
                        following.value = false
                        letGo()
                        pageKeep.value = nil
                        restore.value = nil
                        restoreInRow.value = nil
                        landingUntil.value = Date().addingTimeInterval(Self.landing)
                        glidingUntil.value = nil
                        glideCut.value = store.sentAt
                        var instant = Transaction()
                        instant.disablesAnimations = true
                        ScrollLog.write("move", "why=rail id=\(id)")
                        shift.aim()
                        withTransaction(instant) { proxy.scrollTo(id, anchor: .top) }
                    }
                }
            }
            .overlay(alignment: .bottom) {
                LinearGradient(colors: [Theme.background.opacity(0), Theme.background], startPoint: .top, endPoint: .bottom)
                    .frame(height: Size.tabFade)
                    .opacity(following.value ? 0 : 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .modifier(BandInset(band: band, sections: sections, reveal: reveal, tracker: sticky))
            .accessibilityAction(named: Text("Copy Selection")) { store.selection.copy() }
            .scrollPosition(binding)
            .defaultScrollAnchor(.bottom, for: .alignment)
            .onReceive(NotificationCenter.default.publisher(for: Zoom.willChange)) { _ in keepPlaceAcrossZoom() }
            .onScrollPhaseChange { old, new, context in
                ScrollLog.write("phase", "\(old)->\(new) off=\(ScrollLog.n(context.geometry.contentOffset.y)) follow=\(following.value) in=\(shift.readerInputs)")
                gesturing.value = new != .idle
                if new == .animating { if old != .animating { animatingSince.value = Date() } } else { animatingSince.value = nil }
                if new == .idle { checkBlank() }
                guard !shift.zoomAdjusting else { return }
                if new == .interacting {
                    zoomRejoining.value = false
                    following.value = false
                    letGo()
                    rebuildKeep.value = nil
                    if pageKeep.value?.sought == true { pageKeep.value = nil }
                    restore.value = nil
                    settling.value = nil
                    restoreInRow.value = nil
                } else if new == .idle, old == .interacting || old == .decelerating {
                    let g = context.geometry
                    following.value = g.contentOffset.y + g.containerSize.height >= g.contentSize.height - Self.atBottom
                    endAfterGesture.value = following.value ? nil : Date() + Self.afterGesture
                }
                if new != .idle { endAfterGesture.value = nil }
            }
            .onScrollGeometryChange(for: [CGFloat].self) {
                [$0.contentSize.height, $0.contentOffset.y, $0.containerSize.height, $0.contentInsets.top, $0.containerSize.width]
            } action: { old, new in
                let followedBefore = following.value
                if ScrollLog.on {
                    let was = geometry.value
                    let top = new[1] + new[3]
                    let anchor = widthHold.anchor(at: top).map { "\($0.id.prefix(8))@\(ScrollLog.n($0.y))" } ?? "-"  // not a short id
                    ScrollLog.write(
                        "geo",
                        "h=\(ScrollLog.n(new[0])) dh=\(ScrollLog.d(new[0] - was.height)) off=\(ScrollLog.n(new[1])) doff=\(ScrollLog.d(new[1] - was.offset)) "
                            + "vis=\(ScrollLog.n(new[2])) w=\(ScrollLog.n(new[4])) in=\(shift.readerInputs) follow=\(following.value ? 1 : 0) "
                            + "gest=\(gesturing.value ? 1 : 0) hidden=\(hidden ? 1 : 0) anchor=\(anchor) turnsHidden=\(store.hiddenTurns)")
                }
                defer {
                    if following.value != followedBefore { ScrollLog.write("follow", "\(followedBefore ? 1 : 0)->\(following.value ? 1 : 0)") }
                }
                shift.laidOut(at: new[1])
                seen.value = new
                holdZoomPlace()
                if !shift.keep(), !widthHold.holding, old.count == new.count, new[4] == old[4] {
                    let grew = following.value && new[0] > old[0]
                    let pinned = following.value && !Self.readerLeft(inputs: shift.readerInputs, taken: followTaken.value)
                    widthHold.rest = (new[1], grew || pinned || (new[1] + new[2] >= new[0] - Self.atBottom
                        && (following.value || widthHold.rowsEnd(above: new[1] + new[3] + new[2] + Self.atBottom))))
                }
                let insetMoved = new[3] != insetTop.value
                insetTop.value = new[3]
                let (height, offset) = (new[0], new[1])
                let visibleMoved = new[2] != visibleHeight.value
                visibleHeight.value = new[2]
                var renewed = false
                if let until = renewing.value {
                    if Date() >= until || Self.readerLeft(inputs: shift.readerInputs, taken: followTaken.value) {
                        renewing.value = nil
                    } else if following.value {
                        renewed = true
                        if abs(offset + new[2] - height) > 1 {
                            ScrollLog.write("move", "why=renew-pin")
                            var instant = Transaction()
                            instant.disablesAnimations = true
                            shift.aim()
                            withTransaction(instant) { proxy.scrollTo(Self.end, anchor: .bottom) }
                        }
                    }
                }
                if hidden {
                    geometry.value = (height, offset)
                    return
                }
                let shownBefore = seenShown.value
                seenShown.value = new
                let scale = Zoom.shared.scale
                if let was = textScale.value, was != scale, !following.value, !shift.zoomAdjusting,
                    shownBefore.count == 5, shownBefore[1] + shownBefore[2] >= shownBefore[0] - Self.atBottom
                {
                    ScrollLog.write("follow", "zoom-at-end")
                    following.value = true
                    followTaken.value = shift.readerInputs
                }
                textScale.value = scale
                let atEnd = offset + new[2] >= height - Self.atBottom
                if Self.takesEnd(following: following.value, was: wasFollowing.value, atEnd: atEnd, movedUp: offset < geometry.value.offset - 1) {
                    followTaken.value = inputsSeen.value
                }
                let readerMovedNow = shift.readerMoves != movesSeen.value && shift.lastMoveReaders
                movesSeen.value = shift.readerMoves
                inputsSeen.value = shift.readerInputs
                wasFollowing.value = following.value
                let readerLeft = Self.readerLeft(inputs: shift.readerInputs, taken: followTaken.value)
                if old.count == new.count, old[4] > 0, new[4] != old[4] {
                    widthHold.resized()
                    let held: CGFloat? = if widthHold.holding, case .offset(let y) = shift.held?.place {
                        y
                    } else if !widthHold.holding, !following.value, let rest = widthHold.rest, !rest.atEnd {
                        rest.offset
                    } else {
                        nil
                    }
                    if let y = held, !shift.zoomAdjusting,
                        position.value.isPositionedByUser || position.value.point.map({ abs($0.y - y - insetTop.value) > 0.5 }) ?? true
                    {
                        scroll(position, to: y, why: "width-held")
                        nudge.value &+= 1
                    }
                    checkBlank(soon: true)
                }
                if !gesturing.value, offset != geometry.value.offset { checkBlank(soon: abs(offset - geometry.value.offset) > 2 * new[2]) }
                if shift.zoomAdjusting {
                    geometry.value = (height, offset)
                    return
                }
                if insetMoved, following.value { insetSettling.value = true }
                if following.value, old.count == new.count, old[4] > 0, new[4] != old[4] {
                    if widthHold.rest?.atEnd ?? true || !readerLeft {
                        glidingUntil.value = nil
                        glideCut.value = store.sentAt
                        shift.hold(.end, until: Date() + WidthHold.lasts)
                    } else {
                        following.value = false
                    }
                }
                let widthHeld = shift.keep() || widthHold.holding
                if let id = widthHold.seeking, widthHold.holding {
                    ScrollLog.write("move", "why=width-seek id=\(id)")
                    var instant = Transaction()
                    instant.disablesAnimations = true
                    shift.aim()
                    withTransaction(instant) { proxy.scrollTo(id, anchor: .top) }
                }
                if zoomRejoining.value {
                    geometry.value = (height, offset)
                    if offset + new[2] >= height - Self.atBottom { zoomRejoining.value = false }
                    return
                }
                if let inRow = restoreInRow.value, height > 0 {
                    restoreInRow.value = nil
                    let target = min(max(offset + inRow, -insetTop.value), max(0, height - new[2]))
                    scroll(position, to: target, why: "restore-in-row")
                    geometry.value = (height, target)
                    nudge.value &+= 1
                    return
                }
                if let saved = restore.value, height > 0 {
                    restore.value = nil
                    if !saved.atEnd {
                        following.value = false
                        glidingUntil.value = nil
                        glideCut.value = store.sentAt
                        settle(at: nil)
                        if let row = saved.row {
                            ScrollLog.write("move", "why=restore-row id=\(row)")
                            shift.aim()
                            proxy.scrollTo(row, anchor: .top)
                            restoreInRow.value = saved.inRow
                        } else {
                            let target = min(saved.offset, max(0, height - new[2]))
                            scroll(position, to: target, why: "restore-offset")
                            geometry.value = (height, target)
                            nudge.value &+= 1
                        }
                        return
                    }
                }
                if let place = settling.value, height > 0 {
                    let now = Date()
                    if height != geometry.value.height { settling.value?.until = min(now + Self.settle, place.limit) }
                    if let until = settling.value?.until, now < until {
                        let target = min(max(place.offset ?? offset, -insetTop.value), max(0, height - new[2]))
                        if abs(offset - target) > 0.5 {
                            scroll(position, to: target, why: "settling")
                            nudge.value &+= 1
                            geometry.value = (height, target)
                            return
                        }
                        if place.offset != nil {
                            geometry.value = (height, target)
                            return
                        }
                    } else {
                        settling.value = nil
                    }
                }
                if let kept = rebuildKeep.value, height > 0 {
                    rebuildKeep.value = nil
                    pageKeep.value = (kept.id, kept.top, true, Date() + Self.settleLimit)
                    ScrollLog.write("move", "why=rebuild-seek id=\(kept.id) top=\(ScrollLog.n(kept.top))")
                    seek(proxy, (kept.id, kept.top, kept.height))
                    geometry.value = (height, offset)
                    return
                }
                if let kept = pageKeep.value {
                    if Date() >= kept.until {
                        pageKeep.value = nil
                    } else if !kept.sought, offset != geometry.value.offset, let row = widthHold.anchor(at: offset + new[3]) {
                        pageKeep.value = (row.id, row.y, false, kept.until)
                    }
                }
                if insetSettling.value, !following.value || gesturing.value || offset + new[2] >= height - Self.atBottom {
                    insetSettling.value = false
                }
                if !shift.zoomAdjusting, following.value, !widthHeld, !renewed, !insetSettling.value,
                    Self.leavesEnd(readerLeft: readerLeft, height: height, visible: new[2], offset: offset, was: geometry.value.offset)
                {
                    following.value = false
                }
                if let until = endAfterGesture.value, Date() >= until { endAfterGesture.value = nil }
                if endAfterGesture.value != nil, !gesturing.value, height == geometry.value.height {
                    endAfterGesture.value = nil
                    if !shift.zoomAdjusting, !following.value, offset + new[2] >= height - Self.atBottom { following.value = true }
                }
                if !shift.zoomAdjusting, !following.value, !widthHeld, !gesturing.value || Self.stuck(animatingSince.value), readerMovedNow,
                    Self.movesToEnd(settling: settling.value != nil, height: height, visible: new[2], offset: offset, was: geometry.value.offset)
                {
                    following.value = true
                }
                if !shift.zoomAdjusting, following.value, !widthHeld,
                    Self.pinsEnd(grew: height != geometry.value.height, insetSettling: insetSettling.value, visibleMoved: visibleMoved, magnified: shift.isMagnified),
                    glidingUntil.value.map({ Date() >= $0 }) ?? true, Date() >= pinRest.value
                {
                    let now = Date()
                    if pinFlips.value.pinning(height, at: now) {
                        pinFlips.value = PinFlips()
                        if now.timeIntervalSince(pinRenewedAt.value) < PinFlips.renewedLately {
                            ScrollLog.write("move", "why=pin-flips-rest h=\(ScrollLog.n(height))")
                            pinRest.value = now + PinFlips.rest
                        } else {
                            ScrollLog.write("move", "why=pin-flips-renew h=\(ScrollLog.n(height))")
                            pinRenewedAt.value = now
                            renewAtEnd()
                        }
                    } else {
                        ScrollLog.write("move", "why=pin-end grew=\(height != geometry.value.height) inset=\(insetSettling.value) vis=\(visibleMoved)")
                        pinEnd(proxy)
                    }
                }
                if !following.value, restore.value == nil, restoreInRow.value == nil, pageKeep.value == nil,
                    !fetching.value, !widthHeld, offset < geometry.value.offset - 1, offset + insetTop.value < new[2], Date() >= landingUntil.value
                {
                    if let now = widthHold.anchor(at: offset + insetTop.value), now.y < new[2] - insetTop.value {
                        geometry.value = (height, offset)
                    }
                    if store.hiddenTurns > 0 {
                        loadEarlier(proxy)
                    } else if store.earlierAvailable, !store.loadingEarlier {
                        loadEarlierConversation()
                    }
                }
                geometry.value = (height, offset)
            }
            .onChange(of: ObjectIdentifier(store), initial: true) {
                reading.value.isFollowing = { [following] in following.value }
                store.readerAtEnd = { [following, gesturing, animatingSince, restore, restoreInRow, shift, seenShown] in
                    let seen = seenShown.value
                    let atEnd = following.value || (seen.count == 5 && seen[1] + seen[2] >= seen[0] - Self.atBottom)
                    let moving = gesturing.value && !Self.stuck(animatingSince.value)
                    return atEnd && !moving && restore.value == nil && restoreInRow.value == nil && !shift.zoomAdjusting
                }
                store.storyEndWhy = { [following, gesturing, restore, restoreInRow, shift, seenShown] in
                    "following \(following.value), gesturing \(gesturing.value), restore \(restore.value != nil), in row \(restoreInRow.value != nil), zoom \(shift.zoomAdjusting), seen \(seenShown.value)"
                }
                store.backAtEnd = { [following, glidingUntil, glideCut, weak store = store] in
                    following.value = true
                    glidingUntil.value = nil
                    glideCut.value = store?.sentAt
                    ScrollLog.write("move", "why=back-at-end")
                    var instant = Transaction()
                    instant.disablesAnimations = true
                    shift.aim()
                    withTransaction(instant) { proxy.scrollTo(Self.end, anchor: .bottom) }
                }
                store.readerView = ObjectIdentifier(following)
                countOnScreen()
            }
            .onChange(of: hidden) { _, hidden in
                countOnScreen()
                guard hidden else { return }
                let seen = seenShown.value
                let atEnd = following.value || (seen.count == 5 && seen[1] + seen[2] >= seen[0] - Self.atBottom)
                hiddenAtEnd.value = atEnd ? shift.readerInputs : nil
                actions.unloadOld()
            }
            .onChange(of: store.unloads) { renewOutOfSight() }
            .onChange(of: sections.isEmpty) { _, empty in if !empty { landHistory(sections.count) } }
            .onChange(of: store.folded?.seq) {
                ScrollLog.write("fold", "following=\(following.value)")
                letGo()
                let kept = widthHold.anchor(at: geometry.value.offset + insetTop.value)
                switch FoldMove(following: following.value, kept: kept) {
                case .checkEnd:
                    endPinned.value = false
                    if glidingUntil.value.map({ Date() < $0 }) ?? false, geometry.value.height > visibleHeight.value {
                        ScrollLog.write("move", "why=fold-cuts-glide")
                        glidingUntil.value = nil
                        glideCut.value = store.sentAt
                        pinEnd(proxy)
                    }
                    checkBlank(soon: true)
                case .keep(let id, let top):
                    pageKeep.value = (id, top, true, Date() + Self.landing)
                case .stay:
                    break
                }
            }
            .onChange(of: store.loadingEarlier) { _, loading in
                if !loading, fetching.value {
                    ScrollLog.write("earlier-in", "height=\(ScrollLog.n(geometry.value.height))")
                    fetching.value = false
                    seekKept(proxy)
                }
            }
            .background {
                TailWatch(store: store, hidden: hidden) { old, new in
                    shown.value = new[1] == 0
                    checkBlank()
                    guard new[1] == 0 else { return }
                    let showing = old[1] == 1
                    if showing {
                        if Self.backAtEndOnShow(hiddenAtEnd: hiddenAtEnd.value, inputs: shift.readerInputs, following: following.value) {
                            ScrollLog.write("follow", "hidden-at-end")
                            following.value = true
                            followTaken.value = shift.readerInputs
                        }
                        hiddenAtEnd.value = nil
                    }
                    if showing, old[0] == new[0], glidingUntil.value.map({ Date() >= $0 }) ?? true { return }
                    if Self.renewsOnShow(showing: showing, grew: old[0] != new[0], following: following.value, magnified: shift.isMagnified) {
                        renewAtEnd()
                        return
                    }
                    follow(proxy, showing: showing)
                }
            }
            .onAppear {
                shift.readerKeeps = { [following] by in !following.value || by < -Self.leftEnd }
                shift.onReaderMoved = { [pageKeep] by in
                    if pageKeep.value?.sought == true { pageKeep.value?.top -= by }
                }
                shift.onMagnified = { [sticky] in sticky.magnified.set($0) }
                shift.onZoomBegin = { [glidingUntil, glideCut, store, position, nudge, geometry, insetTop, following, zoomFollowing, zoomRejoining, zoomBegan, shift] native in
                    zoomFollowing.value = following.value
                    zoomBegan.value = native
                    shift.release()
                    zoomRejoining.value = false
                    glidingUntil.value = nil
                    glideCut.value = store.sentAt
                    var instant = Transaction()
                    instant.disablesAnimations = true
                    withTransaction(instant) {
                        // ScrollPosition counts from SwiftUI's content origin; the native clip origin uses a different inset.
                        shift.aim()
                        position.value.scrollTo(y: geometry.value.offset + insetTop.value)
                        nudge.value &+= 1
                    }
                }
                shift.onZoomEnd = { [following, zoomFollowing, zoomRejoining, zoomBegan, position, glidingUntil, glideCut, store, shift] resume in
                    guard let previous = zoomFollowing.value else { return }
                    zoomFollowing.value = nil
                    if let frames = shift.frames,
                        hypot(frames.visible.minX - zoomBegan.value.x, frames.visible.minY - zoomBegan.value.y) > 0.5
                    {
                        following.value = previous && frames.visible.maxY >= frames.content.maxY - Self.atBottom
                        zoomRejoining.value = false
                        position.value = ScrollPosition()
                        return
                    }
                    following.value = previous
                    guard resume, previous, !hidden else { zoomRejoining.value = false; return }
                    zoomRejoining.value = true
                    glidingUntil.value = nil
                    glideCut.value = store.sentAt
                    var instant = Transaction()
                    instant.disablesAnimations = true
                    withTransaction(instant) {
                        if shift.isMagnified {
                            position.value = ScrollPosition()
                            shift.hold(.end, until: Date() + Self.landing)
                        } else {
                            position.value = ScrollPosition(edge: .bottom)
                            shift.aim()
                            proxy.scrollTo(Self.end, anchor: .bottom)
                        }
                    }
                }
                shift.onZoomInput = { [zoomRejoining] in
                    if zoomRejoining.value { zoomRejoining.value = false }
                }
                shift.onLetGo = { [widthHold] in widthHold.drop() }
                widthHold.order = { [weak store = store] in store?.sections.flatMap { $0.items.map(\.id) } ?? [] }
                shift.onReturn = { [shown] in if shown.value { checkBlank() } }
                store.findScroll = { [following, restore, restoreInRow, settling, landingUntil] id, anchor in
                    ScrollLog.write("move", "why=find id=\(id)")
                    following.value = false
                    landingUntil.value = Date().addingTimeInterval(Self.landing)
                    restore.value = nil
                    restoreInRow.value = nil
                    settling.value = nil
                    var instant = Transaction()
                    instant.disablesAnimations = true
                    shift.aim()
                    withTransaction(instant) { proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: anchor)) }
                }
                store.findScrollView = { shift.current }
                store.findReaderInputs = { shift.readerInputs }
                store.findHold = { [following] in
                    ScrollLog.write("move", "why=find-load")
                    following.value = false
                }
                if StoryHost.installed {
                    store.storyScroll = { id in
                        ScrollLog.write("move", "why=story id=\(id)")
                        following.value = false
                        // SwiftUI may keep a row's pre-fold place and land every scrollTo there; rebuilding once re-measures it.
                        storyAsks.value = storyAsks.value.id == id ? (id, storyAsks.value.count + 1) : (id, 1)
                        if storyAsks.value.count == 60 {
                            ScrollLog.write("move", "why=story-rebuild id=\(id)")
                            remounts.value = 0
                            rebuild(geometry.value.offset)
                            return
                        }
                        shift.aim()
                        proxy.scrollTo(id, anchor: .center)
                    }
                    store.storyRebuild = {
                        remounts.value = 0
                        rebuild(geometry.value.offset)
                    }
                    store.storyScrollView = { shift.current }
                }
                store.selection.draggedScroll = { [following, restore, restoreInRow, settling] in
                    following.value = false
                    restore.value = nil
                    restoreInRow.value = nil
                    settling.value = nil
                }
                restore.value = store.savedScroll
                lastSend.value = store.sentAt
                DevSnapshot.earlier { load in
                    following.value = false
                    position.value.scrollTo(edge: .top)
                    nudge.value &+= 1
                    let env = ProcessInfo.processInfo.environment
                    let times = Int(env["KORE_EARLIER_TIMES"] ?? "") ?? 1
                    if let show = env["KORE_EARLIER_SHOW"] {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2 + 2 * Double(load ? times : 0)) {
                            let divider = store.sections.lazy.flatMap(\.items).first {
                                if case .entry(let e) = $0.row { return e.kind == .divider }
                                return false
                            }
                            if show == "divider", let divider {
                                shift.aim()
                                proxy.scrollTo(divider.id, anchor: .center)
                            } else {
                                shift.aim()
                                proxy.scrollTo(Self.loadRow, anchor: .top)
                            }
                        }
                    }
                    for press in 0..<(load ? times : 0) {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1 + 2 * Double(press)) {
                            if store.hiddenTurns > 0 {
                                loadEarlier(proxy)
                            } else if store.earlierAvailable {
                                loadEarlierConversation()
                            }
                        }
                    }
                }
            }
            .onDisappear {
                shift.readerKeeps = nil
                shift.onReaderMoved = nil
                shift.onMagnified = nil
                shift.onZoomBegin = nil
                shift.onZoomEnd = nil
                shift.onZoomInput = nil
                shift.onLetGo = nil
                store.savedScroll = place(atEnd: following.value)
                if store.readerView == ObjectIdentifier(following) {
                    store.readerAtEnd = nil
                    store.backAtEnd = nil
                }
                counted.value?.viewsOnScreen -= 1
                counted.value = nil
                actions.unloadOld()
            }
        }
    }

    private static let blankSoon: TimeInterval = 0.3

    // Skip while the window is covered: macOS may drop its drawn layers until it shows again.
    private func checkBlank(soon: Bool = false) {
        guard shown.value else {
            blankCheck.value.task?.cancel()
            blankCheck.value.task = nil
            blankCheck.value.soon = false
            return
        }
        if soon {
            blankCheck.value.task?.cancel()
            blankCheck.value.task = nil
            blankCheck.value.due = Date().addingTimeInterval(Self.blankSoon)
            blankCheck.value.soon = true
        } else if !blankCheck.value.soon {
            blankCheck.value.due = Date().addingTimeInterval(2)
        }
        guard blankCheck.value.task == nil else { return }
        let (store, seen, tops, remounts, remountedAt, shift, following, blankCheck) = (store, seen, rowTops, remounts, remountedAt, shift, following, blankCheck)
        let endPinned = endPinned
        let rebuild = rebuild
        blankCheck.value.task = Task { @MainActor in
            while blankCheck.value.due.timeIntervalSinceNow > 0 {
                try? await Task.sleep(for: .seconds(blankCheck.value.due.timeIntervalSinceNow))
                if Task.isCancelled { return }
            }
            blankCheck.value.task = nil
            blankCheck.value.soon = false
            guard !store.sections.isEmpty, seen.value.count == 5, shift.windowShows else { return }
            let (height, offset, visible) = (seen.value[0], seen.value[1], seen.value[2])
            let frames = shift.frames
            let drawn = shift.drawn
            let unseen = (frames.map { $0.content.height < 1 || !$0.content.intersects($0.visible) } ?? false) || drawn == 0
            let past = !unseen && shift.past(end: height, slack: Self.atBottom)
            guard unseen || past else {
                endPinned.value = false
                if remounts.value > 0 {
                    KoreLog.named("sessions").write("blank-recovered", ["cli": store.providerName])
                    remounts.value = 0
                }
                return
            }
            if past, !endPinned.value {
                KoreLog.named("sessions").write(
                    "blank-end",
                    [
                        "cli": store.providerName, "end": String(Int(height)), "following": following.value ? "yes" : "no",
                        "ak_height": frames.map { String(Int($0.content.height)) }, "ak_bottom": frames.map { String(Int($0.visible.maxY)) },
                    ])
                ScrollLog.write("blank-end", "end=\(ScrollLog.n(height)) ak=\(frames.map { ScrollLog.n($0.content.height) } ?? "-")")
                endPinned.value = shift.pinEnd(at: height)
                checkBlank(soon: true)
                return
            }
            endPinned.value = false
            ScrollLog.write("blank", "height=\(ScrollLog.n(height)) offset=\(ScrollLog.n(offset)) drawn=\(drawn.map(String.init) ?? "-") unseen=\(unseen)")
            KoreLog.named("sessions").write(
                "blank",
                [
                    "cli": store.providerName, "chat": store.chatID?(), "sections": String(store.sections.count), "rows": String(store.entries.count),
                    "height": String(Int(height)), "offset": String(Int(offset)), "visible": String(Int(visible)),
                    "tops": String(tops.value.count), "first_top": tops.value.values.min().map { String(Int($0)) },
                    "following": following.value ? "yes" : "no", "remounts": String(remounts.value),
                    "ak_height": frames.map { String(Int($0.content.height)) }, "ak_y": frames.map { String(Int($0.visible.minY)) },
                    "ak_visible": frames.map { String(Int($0.visible.height)) }, "drawn": drawn.map { String($0) },
                ])
            remountedAt.value.removeAll { $0.timeIntervalSinceNow < -60 }
            guard remounts.value < 2, remountedAt.value.count < 4 else { return }
            remountedAt.value.append(Date())
            rebuild(offset)
            checkBlank()
        }
    }

    private func rebuild(_ offset: CGFloat) {
        if !following.value {
            if remounts.value == 0, let row = widthHold.anchor(at: offset + insetTop.value) {
                rebuildKeep.value = (row.id, row.y, widthHold.height(of: row.id))
            } else {
                settle(at: offset)
            }
        } else {
            following.value = true
            glidingUntil.value = nil
            glideCut.value = store.sentAt
            position.value = ScrollPosition(edge: .bottom)
        }
        ScrollLog.write("rebuild", "offset=\(ScrollLog.n(offset)) following=\(following.value) remounts=\(remounts.value)")
        remounts.value += 1
        reading.value.rowsGone()
        widthHold.reset()
        shift.release()
        mount.value &+= 1
    }

    private func renewOutOfSight() {
        guard !store.isOnScreen else { return }
        renewAtEnd()
    }

    private func renewAtEnd() {
        ScrollLog.write("renew-at-end")
        following.value = true
        inputsSeen.value = shift.readerInputs
        movesSeen.value = shift.readerMoves
        followTaken.value = shift.readerInputs
        glidingUntil.value = nil
        glideCut.value = store.sentAt
        position.value = ScrollPosition(edge: .bottom)
        rowTops.value = [:]
        reading.value.rowsGone()
        widthHold.reset()
        shift.release()
        settle(at: nil)
        renewing.value = Date() + Self.settleLimit
        mount.value &+= 1
    }

    private func landHistory(_ sections: Int) {
        guard sections > 1, following.value, store.sentAt == nil else { return }
        checkBlank(soon: true)
    }

    private func countOnScreen() {
        let now = hidden ? nil : store
        guard counted.value !== now else { return }
        counted.value?.viewsOnScreen -= 1
        now?.viewsOnScreen += 1
        counted.value = now
    }

    private func letGo() {
        widthHold.drop()
        shift.release()
    }

    private func settle(at offset: CGFloat?) {
        let now = Date()
        settling.value = (offset, now + Self.settle, now + Self.settleLimit)
    }

    private func place(atEnd: Bool) -> TranscriptStore.SavedScroll {
        let place = rowTops.value.min { abs($0.value) < abs($1.value) }.map { (key: $0.key, value: -$0.value) }
        return TranscriptStore.SavedScroll(row: place?.key, inRow: place?.value ?? 0, offset: geometry.value.offset, atEnd: atEnd)
    }

    private func follow(_ proxy: ScrollViewProxy, showing: Bool = false) {
        guard !shift.zoomAdjusting else { return }
        if let sent = store.sentAt, sent != lastSend.value {
            lastSend.value = sent
            following.value = true
            followTaken.value = shift.readerInputs
        }
        guard following.value else { return }
        if shift.isMagnified {
            glidingUntil.value = nil
            glideCut.value = store.sentAt
            ScrollLog.write("move", "why=follow-magnified")
            pinEnd(proxy)
            return
        }
        let glideEnd = store.sentAt.map { $0.addingTimeInterval(Self.glide) }
        if !showing, !reduceMotion, store.sentAt != glideCut.value, let glideEnd, Date() < glideEnd {
            if glidingUntil.value != glideEnd { landGlide(proxy, at: glideEnd) }
            glidingUntil.value = glideEnd
            ScrollLog.write("move", "why=glide")
            shift.aim()
            withAnimation(Motion.glide) { proxy.scrollTo(Self.end, anchor: .bottom) }
        } else if showing {
            glidingUntil.value = nil
            glideCut.value = store.sentAt
            ScrollLog.write("move", "why=follow-showing")
            var instant = Transaction()
            instant.disablesAnimations = true
            shift.aim()
            withTransaction(instant) { proxy.scrollTo(Self.end, anchor: .bottom) }
        } else {
            ScrollLog.write("move", "why=follow")
            shift.aim()
            proxy.scrollTo(Self.end, anchor: .bottom)
        }
    }

    private func landGlide(_ proxy: ScrollViewProxy, at end: Date) {
        let (following, glidingUntil, shift, taken) = (following, glidingUntil, shift, followTaken)
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, end.timeIntervalSinceNow) + 0.05) { [weak store] in
            guard glidingUntil.value == end else { return }
            glidingUntil.value = nil
            guard following.value, store?.hidden == false, !shift.zoomAdjusting, !shift.isMagnified,
                !Self.readerLeft(inputs: shift.readerInputs, taken: taken.value)
            else { return }
            ScrollLog.write("move", "why=land-glide")
            var instant = Transaction()
            instant.disablesAnimations = true
            shift.aim()
            withTransaction(instant) { proxy.scrollTo(Self.end, anchor: .bottom) }
        }
    }

    static func readerLeft(inputs: Int, taken: Int) -> Bool { inputs != taken }

    static func takesEnd(following: Bool, was: Bool, atEnd: Bool, movedUp: Bool) -> Bool {
        following && (!was || atEnd && !movedUp)
    }

    static func leavesEnd(readerLeft: Bool, height: CGFloat, visible: CGFloat, offset: CGFloat, was: CGFloat) -> Bool {
        readerLeft && height > visible + atBottom && offset < was - 1 && offset + visible < height - leftEnd
    }

    static func movesToEnd(settling: Bool, height: CGFloat, visible: CGFloat, offset: CGFloat, was: CGFloat) -> Bool {
        !settling && offset > was + 1 && offset + visible >= height - atBottom
    }

    static func backAtEndOnShow(hiddenAtEnd: Int?, inputs: Int, following: Bool) -> Bool {
        !following && hiddenAtEnd == inputs
    }

    static func renewsOnShow(showing: Bool, grew: Bool, following: Bool, magnified: Bool) -> Bool {
        showing && grew && following && !magnified
    }

    static func pinsEnd(grew: Bool, insetSettling: Bool, visibleMoved: Bool, magnified: @autoclosure () -> Bool) -> Bool {
        grew || insetSettling || visibleMoved && !magnified()
    }

    // scrollTo(.bottom) centres a magnified page; SwiftUI's scroll ignores the magnification.
    private func pinEnd(_ proxy: ScrollViewProxy) {
        if shift.isMagnified {
            shift.hold(.end, until: Date() + Self.landing)
        } else {
            var instant = Transaction()
            instant.disablesAnimations = true
            shift.aim()
            withTransaction(instant) { proxy.scrollTo(Self.end, anchor: .bottom) }
        }
    }

    private func keepPlaceAcrossZoom() {
        let g = seen.value
        zoomPlace.value = nil
        guard !hidden, !following.value, !shift.zoomAdjusting, g.count == 5, g[1] + g[2] < g[0] - Self.atBottom,
            let top = viewTop(), let place = store.selection.place(at: CGPoint(x: g[4] / 3, y: g[1] + g[2] / 2))
        else { return }
        ScrollLog.write("zoom-place", "text=\(place.text) y=\(ScrollLog.n(place.y)) mid=\(ScrollLog.n(g[1] + g[2] / 2)) top=\(ScrollLog.n(top))")
        zoomPlace.value = (place.text, place.y, place.size, g[1], top, shift.readerInputs, Date() + WidthHold.lasts, nil)
        store.selection.placeLaidOut = { [self] in holdZoomPlace() }
        DispatchQueue.main.asyncAfter(deadline: .now() + WidthHold.lasts) { [weak selection = store.selection] in selection?.placeLaidOut = nil }
    }

    private func holdZoomPlace() {
        guard let kept = zoomPlace.value else { return }
        guard Date() < kept.until, shift.readerInputs == kept.inputs, !following.value, !shift.zoomAdjusting else {
            zoomPlace.value = nil
            return
        }
        guard let y = store.selection.y(of: kept.text, laidOutFrom: kept.size), let top = viewTop() else { return }
        let offset = kept.offset + y - kept.y + kept.top - top
        guard kept.held.map({ abs($0 - offset) > 0.5 }) ?? true else { return }
        zoomPlace.value?.held = offset
        geometry.value.offset = offset
        widthHold.rest = (offset, false)
        ScrollLog.write("hold", "why=zoom place=\(ScrollLog.n(offset)) y=\(ScrollLog.n(y)) top=\(ScrollLog.n(top))")
        shift.hold(.offset(offset), until: Date() + WidthHold.lasts)
    }

    private func viewTop() -> CGFloat? {
        guard let clip = store.selection.responder?.enclosingScrollView?.contentView else { return nil }
        return clip.convert(CGPoint(x: 0, y: clip.bounds.minY), to: nil).y
    }

    private func scroll(_ position: Held<ScrollPosition>, to offset: CGFloat, why: String) {
        ScrollLog.write("move", "why=\(why) to=\(ScrollLog.n(offset)) from=\(ScrollLog.n(geometry.value.offset))")
        shift.aim()
        position.value.scrollTo(y: offset + insetTop.value)
    }

    private func loadEarlier(_ proxy: ScrollViewProxy) {
        ScrollLog.write("load-earlier", "hidden=\(store.hiddenTurns) height=\(ScrollLog.n(geometry.value.height))")
        keepPlace(until: Date() + Self.landing)
        store.loadEarlier()
        seekKept(proxy)
    }

    private func loadEarlierConversation() {
        ScrollLog.write("load-earlier-conversation", "height=\(ScrollLog.n(geometry.value.height))")
        keepPlace(until: .distantFuture)
        fetching.value = true
        actions.loadEarlierConversation()
    }

    private func keepPlace(until: Date) {
        following.value = false
        letGo()
        pageKeep.value = widthHold.anchor(at: geometry.value.offset + insetTop.value).map { ($0.id, $0.y, false, until) }
    }

    private func fixKept(_ id: String, _ frame: CGRect) {
        guard let kept = pageKeep.value, kept.id == id, kept.sought, !shift.zoomAdjusting else { return }
        guard Date() < kept.until else {
            pageKeep.value = nil
            return
        }
        guard let clip = shift.frames?.visible.minY else { return }
        let dy = frame.minY - kept.top - insetTop.value - clip
        guard abs(dy) > 0.5 else { return }
        ScrollLog.write("move", "why=page-keep id=\(id) by=\(ScrollLog.d(dy))")
        _ = shift(dy)
        geometry.value.offset = clip + dy
    }

    private func seekKept(_ proxy: ScrollViewProxy) {
        guard let kept = pageKeep.value else { return }
        pageKeep.value = (kept.id, kept.top, true, Date() + Self.landing)
        ScrollLog.write("move", "why=page-seek id=\(kept.id) top=\(ScrollLog.n(kept.top))")
        seek(proxy, (kept.id, kept.top, widthHold.height(of: kept.id)))
    }

    // SwiftUI reapplies a scrollTo's row and anchor at every later layout, so the anchor must encode the place.
    private func seek(_ proxy: ScrollViewProxy, _ kept: (id: String, top: CGFloat, height: CGFloat?)) {
        let visible = visibleHeight.value - insetTop.value
        var anchor = UnitPoint.top
        if let height = kept.height, abs(visible - height) > 1 { anchor = UnitPoint(x: 0, y: kept.top / (visible - height)) }
        var instant = Transaction()
        instant.disablesAnimations = true
        shift.aim()
        withTransaction(instant) { proxy.scrollTo(kept.id, anchor: anchor) }
    }

    private var binding: Binding<ScrollPosition> {
        _ = nudge.value
        ScrollLog.write("body", "nudge=\(nudge.value) position=\(position.value)")
        return Binding(get: { position.value }, set: { new in
            ScrollLog.write("bind-set", "\(new)")
            position.value = new
        })
    }

    private func builtActions(_ proxy: ScrollViewProxy) -> (rows: TranscriptActions, reveal: TranscriptActions) {
        if let built = built.value { return built }
        let made = (rows: rowActions(proxy), reveal: reveal(proxy))
        built.value = made
        return made
    }

    private func rowActions(_ proxy: ScrollViewProxy) -> TranscriptActions {
        var actions = reveal(proxy)
        let sticky = sticky
        let (tops, hold) = (rowTops, widthHold)
        let (geometry, shift, visible) = (geometry, shift, visibleHeight)
        let fixKept = fixKept
        let (following, opened, taken) = (following, openMessages, followTaken)
        let put = { (put: WidthHold.Put?) in
            guard let put, !shift.zoomAdjusting else { return }
            switch put {
            case .hold(let place):
                if case .offset(let offset) = place {
                    geometry.value.offset = offset
                    hold.rest = (offset, false)
                    if Self.readerLeft(inputs: shift.readerInputs, taken: taken.value) { following.value = false }
                } else {
                    hold.rest?.atEnd = true
                }
                ScrollLog.write("hold", "why=width place=\(place)")
                shift.hold(place, until: hold.until)
            case .seek(let id):
                ScrollLog.write("move", "why=width-put-seek id=\(id)")
                shift.release()
                var instant = Transaction()
                instant.disablesAnimations = true
                shift.aim()
                withTransaction(instant) { proxy.scrollTo(id, anchor: .top) }
            }
        }
        let moved = { (id: String, top: CGFloat?) in
            tops.value[id] = top
            if top == nil { put(hold.left(id)) }
        }
        let inset = insetTop
        actions.rowPlaced = { id, frame in
            fixKept(id, frame)
            put(hold.placed(id, frame, offset: shift.frames?.visible.minY, inset: inset.value, visible: visible.value, following: following.value))
        }
        actions.messageMoved = { [reading] id, frame in
            sticky.row(id, frame?.maxY)
            reading.value.moved(id, frame?.minY)
            moved(id, frame?.minY)
        }
        actions.messageOpened = { open in
            if open {
                if opened.value.count == 0 { opened.value.followed = following.value }
                opened.value.count += 1
                if following.value { following.value = false }
            } else if opened.value.count > 0 {
                opened.value.count -= 1
                if opened.value.count == 0, opened.value.followed { following.value = true }
            }
        }
        actions.answerMoved = { id, top in
            moved(id, top)
        }
        return actions
    }

    private func reveal(_ proxy: ScrollViewProxy) -> TranscriptActions {
        var actions = actions
        actions.reveal = { id in
            ScrollLog.write("move", "why=reveal id=\(id)")
            following.value = false
            shift.aim()
            withAnimation(Motion.fade) { proxy.scrollTo(id, anchor: .top) }
        }
        return actions
    }
}

extension TranscriptTimeline {
    nonisolated static func == (a: Self, b: Self) -> Bool { a.store === b.store }
}

// Lazy-stack measure/re-estimate can flip pins forever inside one display cycle, and AppKit then kills the app.
struct PinFlips: Equatable {
    private var height: CGFloat?
    private var last = Date.distantPast
    private var low: CGFloat?
    private var falls = 0

    static let apart: TimeInterval = 0.25
    static let falls = 12
    static let renewedLately: TimeInterval = 3
    static let rest: TimeInterval = 1

    mutating func pinning(_ height: CGFloat, at now: Date) -> Bool {
        if now.timeIntervalSince(last) > Self.apart {
            falls = 0
            low = nil
        } else if let before = self.height, height < before - 1 {
            falls = low.map { abs(height - $0) <= 1 } == true ? falls + 1 : 1
            low = height
        }
        self.height = height
        last = now
        return falls >= Self.falls
    }
}

enum FoldMove: Equatable {
    case checkEnd
    case keep(id: String, top: CGFloat)
    case stay

    init(following: Bool, kept: (id: String, y: CGFloat)?) {
        if following {
            self = .checkEnd
        } else if let kept {
            self = .keep(id: kept.id, top: kept.y)
        } else {
            self = .stay
        }
    }
}

@MainActor
final class WidthHold: ObservableObject {
    enum Put {
        case hold(ScrollShift.Place)
        case seek(String)
    }

    static let lasts: TimeInterval = 1
    private(set) var until = Date.distantPast
    var rest: (offset: CGFloat, atEnd: Bool)?
    private var width: CGFloat?
    private var places: [String: CGRect] = [:]
    private var row: (id: String, place: CGRect, share: CGFloat, offset: CGFloat)?

    private var unplaced = false
    static let waitsAtMost: TimeInterval = 10
    private var endSince: Date?

    var holding: Bool {
        guard row != nil else { return false }
        let now = Date()
        return now < until || (unplaced && now < until + Self.waitsAtMost)
    }
    private(set) var seeking: String?
    private var witnesses: [String: CGRect] = [:]

    func left(_ id: String) -> Put? {
        places[id] = nil
        guard holding, let row, row.id == id else { return nil }
        until = Date() + Self.lasts
        let moved = witnesses.compactMap { key, was in
            places[key].flatMap { now in abs(now.width - (width ?? now.width)) <= 0.5 ? (abs(was.minY - row.place.minY), now.minY - was.minY) : nil }
        }.min { $0.0 < $1.0 }
        if let moved { return .hold(.offset(row.offset + moved.1)) }
        guard !unplaced else { return nil }
        seeking = id
        return .seek(id)
    }

    func placed(_ id: String, _ frame: CGRect, offset: CGFloat?, inset: CGFloat, visible: CGFloat, following: Bool) -> Put? {
        let put = take(at: frame.width, offset: offset, inset: inset, visible: visible, following: following)
        places[id] = frame
        heights[id] = frame.height
        if case .none = put, let since = endSince, abs(frame.width - (width ?? frame.width)) <= 0.5 {
            let now = Date()
            guard following, now < since + Self.waitsAtMost else {
                endSince = nil
                return nil
            }
            until = max(until, now + Self.lasts / 4)
            return .hold(.end)
        }
        if let was = stale, row?.id == id {
            guard abs(frame.width - was) > 0.5 else { return put }
            stale = nil
        }
        guard holding, let row, abs(frame.width - (width ?? frame.width)) <= 0.5 else { return put }
        guard row.id == id else {
            guard unplaced, places[row.id] == nil, let was = witnesses[id] else { return put }
            until = max(until, Date() + Self.lasts / 4)
            return .hold(.offset(row.offset + frame.minY - was.minY))
        }
        unplaced = false
        seeking = nil
        until = max(until, Date() + Self.lasts / 4)
        let moved = (frame.minY + row.share * frame.height) - (row.place.minY + row.share * row.place.height)
        return .hold(.offset(row.offset + moved))
    }

    private func take(at width: CGFloat, offset: CGFloat?, inset: CGFloat, visible: CGFloat, following: Bool) -> Put? {
        guard let old = self.width else {
            self.width = width
            return nil
        }
        guard abs(width - old) > 0.5 else { return nil }
        if holding, let before, abs(width - before) <= 0.5 { return nil }
        self.width = width
        if following, rest?.atEnd ?? true {
            until = Date() + Self.lasts
            row = nil
            endSince = Date()
            return .hold(.end)
        }
        endSince = nil
        if holding {
            until = Date() + Self.lasts
            unplaced = true
            return nil
        }
        until = Date() + Self.lasts
        guard let offset = rest?.offset ?? offset else { return nil }
        let top = offset + inset
        let built = places.filter { abs($0.value.width - old) <= 0.5 }
        row = built.filter { $0.value.minY - top < visible && $0.value.maxY > top }
            .min { abs($0.value.minY - top) < abs($1.value.minY - top) }
            .map { kept in (kept.key, kept.value, kept.value.minY < top && kept.value.height > 0 ? (top - kept.value.minY) / kept.value.height : 0, offset) }
        witnesses = row.map { kept in chained(to: kept).merging(built.filter { $0.key != kept.id }) { $1 } } ?? [:]
        unplaced = row != nil
        stale = row?.place.width
        return .hold(.offset(offset))
    }

    private var stale: CGFloat?

    var order: (() -> [String])?
    private var heights: [String: CGFloat] = [:]
    private var before: CGFloat?

    private func chained(to kept: (id: String, place: CGRect, share: CGFloat, offset: CGFloat)) -> [String: CGRect] {
        guard let ids = order?(), let at = ids.firstIndex(of: kept.id) else { return [:] }
        var found: [String: CGRect] = [:]
        var y = kept.place.maxY
        for id in ids[(at + 1)...] {
            guard let height = heights[id] else { break }
            found[id] = CGRect(x: kept.place.minX, y: y, width: kept.place.width, height: height)
            y += height
        }
        y = kept.place.minY
        for id in ids[..<at].reversed() {
            guard let height = heights[id] else { break }
            y -= height
            found[id] = CGRect(x: kept.place.minX, y: y, width: kept.place.width, height: height)
        }
        return found
    }

    func resized() {
        before = width
        guard holding, let row, let place = places[row.id] else { return }
        stale = place.width
        until = max(until, Date() + Self.lasts)
    }

    func height(of id: String) -> CGFloat? { places[id]?.height }

    func anchor(at y: CGFloat) -> (id: String, y: CGFloat)? {
        let row = places.first { $0.value.minY <= y && $0.value.maxY > y } ?? places.filter { $0.value.minY > y }.min { $0.value.minY < $1.value.minY }
        return row.map { ($0.key, $0.value.minY - y) }
    }

    func rowsEnd(above y: CGFloat) -> Bool { places.values.allSatisfy { $0.maxY <= y } }

    func drop() {
        stale = nil
        before = nil
        row = nil
        endSince = nil
        unplaced = false
        seeking = nil
        witnesses = [:]
    }

    func reset() {
        stale = nil
        before = nil
        heights = [:]
        row = nil
        endSince = nil
        unplaced = false
        seeking = nil
        witnesses = [:]
        width = nil
        rest = nil
        places = [:]
    }
}

private struct TailWatch: View {
    let store: TranscriptStore
    let hidden: Bool
    let changed: (_ old: [Int], _ new: [Int]) -> Void
    @StateObject private var frozen = Frozen<Int>()

    var body: some View {
        let tail = frozen(hidden) { store.tail }
        Color.clear.onChange(of: [tail, hidden ? 1 : 0], initial: true) { changed($0, $1) }
    }
}

private struct BandInset: ViewModifier {
    let band: Bool
    let sections: [TranscriptStore.SectionModel]
    let reveal: TranscriptActions
    let tracker: StickyTracker

    func body(content: Content) -> some View {
        if band {
            content.safeAreaInset(edge: .top, spacing: 0) {
                Band(sections: sections, reveal: reveal, tracker: tracker)
            }
        } else {
            content.overlay(alignment: .top) {
                MagnifiedBand(magnified: tracker.magnified, sections: sections, reveal: reveal, tracker: tracker)
            }
        }
    }

    private struct MagnifiedBand: View {
        let magnified: PageMagnified
        let sections: [TranscriptStore.SectionModel]
        let reveal: TranscriptActions
        let tracker: StickyTracker

        var body: some View {
            if magnified.on { Band(sections: sections, reveal: reveal, tracker: tracker) }
        }
    }

    private struct Band: View {
        let sections: [TranscriptStore.SectionModel]
        let reveal: TranscriptActions
        @ObservedObject var tracker: StickyTracker

        var body: some View {
            if let section = sections.last(where: { $0.header.map { tracker.stuck.contains($0.id.uuidString) } == true }),
                let header = section.header, header.isOwners
            {
                PinnedBand(entry: header, open: section.headerOpen, actions: reveal, tracker: tracker)
            }
        }
    }
}

private struct TimelineSection: View, Equatable {
    let section: TranscriptStore.SectionModel
    let actions: TranscriptActions
    let reveal: TranscriptActions
    let sticky: StickyTracker
    @Environment(\.hiddenTab) private var hidden
    @StateObject private var frozen = Frozen<(items: [TranscriptStore.Item], header: TranscriptStore.Entry?, open: Bool)>()

    nonisolated static func == (a: Self, b: Self) -> Bool { a.section === b.section && a.sticky === b.sticky }

    var body: some View {
        let (items, header, open) = frozen(hidden) { (section.items, section.header, section.headerOpen) }
        return Section {
            ForEach(items) { item in
                TimelineRow(item: item, actions: actions).equatable()
            }
        } header: {
            if let header, header.isOwners {
                StickyMessage(entry: header, open: open, actions: reveal, tracker: sticky, magnified: sticky.magnified).equatable()
            }
        }
    }
}
